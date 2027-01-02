#!/usr/bin/env python3
"""Exercise Compose publication against a disposable, loopback-only registry."""

import argparse
import base64
from contextlib import contextmanager
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import ssl
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from urllib.parse import parse_qs, urlsplit
from uuid import uuid4

MANIFEST = "application/vnd.oci.image.manifest.v1+json"
INDEX = "application/vnd.oci.image.index.v1+json"
DOCKER_MANIFEST_LIST = "application/vnd.docker.distribution.manifest.list.v2+json"
PROJECT = "application/vnd.docker.compose.project"
LEGACY_CONFIG = "application/vnd.docker.compose.config.empty.v1+json"
EMPTY_CONFIG = "application/vnd.oci.empty.v1+json"
FIXTURE_USER = "fixture"
FIXTURE_TOKEN = "loopback-only"
FIXTURE_AUTH = base64.b64encode(f"{FIXTURE_USER}:{FIXTURE_TOKEN}".encode()).decode()


def digest(content):
    return "sha256:" + hashlib.sha256(content).hexdigest()


def json_bytes(value):
    return json.dumps(value, separators=(",", ":")).encode()


class Registry(ThreadingHTTPServer):
    def __init__(self, *, tls=None, require_auth=False, handler=None):
        super().__init__(("127.0.0.1", 0), Handler if handler is None else handler)
        self.host = f"127.0.0.1:{self.server_port}"
        self.tls = tls
        self.tls_attempts = 0
        self.require_auth = require_auth
        self.auth_requests = []
        self.manifests = {}
        self.blobs = {}
        self.uploads = {}
        self.attempts = []
        self.manifest_rejections = {}
        self.manifest_writes = []
        self.challenges = []
        self.lookups = []
        self.token_status = None
        self.token_requests = 0

    def get_request(self):
        request, address = super().get_request()
        if self.tls is not None:
            self.tls_attempts += 1
            request.settimeout(5)
            try:
                request = self.tls.wrap_socket(request, server_side=True)
            except OSError:
                request.close()
                raise
        return request, address

    def store_manifest(self, repository, reference, media_type, content):
        descriptor = self.descriptor(media_type, content)
        self.manifests[repository, descriptor["digest"]] = (descriptor, content)
        self.manifests[repository, reference] = (descriptor, content)
        return descriptor

    @staticmethod
    def descriptor(media_type, content):
        return {"mediaType": media_type, "digest": digest(content), "size": len(content)}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def respond(self, status, content=b"", *, chunked=False, **headers):
        if chunked:
            self.protocol_version = "HTTP/1.1"
        self.send_response(status)
        self.send_header("Docker-Distribution-API-Version", "registry/2.0")
        if chunked:
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
        else:
            self.send_header("Content-Length", str(len(content)))
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        if self.command == "HEAD":
            return
        if not chunked:
            return self.wfile.write(content)
        chunk_size = 64 * 1024
        for offset in range(0, len(content), chunk_size):
            chunk = content[offset:offset + chunk_size]
            self.wfile.write(f"{len(chunk):x}\r\n".encode() + chunk + b"\r\n")
        self.wfile.write(b"0\r\n\r\n")

    def body(self):
        return self.rfile.read(int(self.headers.get("Content-Length", 0)))

    def handle_registry(self):
        url = urlsplit(self.path)
        if url.path == "/token" and self.server.token_status is not None:
            self.server.token_requests += 1
            return self.respond(self.server.token_status)
        if self.server.require_auth and url.path.startswith("/v2/"):
            authorization = self.headers.get("Authorization")
            self.server.auth_requests.append((self.command, url.path, authorization is not None))
            if authorization != "Basic " + FIXTURE_AUTH:
                return self.respond(401, WWW_Authenticate='Basic realm="fixture"')
        if url.path == "/_ping":
            return self.respond(200, b"OK", API_Version="1.54")
        # Docker Compose asks its engine to resolve the service image for --app.
        if url.path.split("/", 2)[-1] == f"distribution/{self.server.host}/seed:image/json":
            descriptor, _ = self.server.manifests["seed", "image"]
            return self.respond(
                200, json_bytes({"Descriptor": descriptor}), Content_Type="application/json",
            )
        if url.path == "/v2/":
            return self.respond(200)
        parts = url.path.split("/", 4)
        if len(parts) != 5 or parts[1] != "v2":
            return self.respond(404)
        _, _, repository, resource, reference = parts
        if resource == "manifests":
            return self.manifest(repository, reference)
        if resource != "blobs":
            return self.respond(404)
        if not reference.startswith("uploads/"):
            blob = self.server.blobs.get((repository, reference))
            if blob is None:
                return self.respond(404)
            return self.respond(
                200, blob, chunked=self.command == "GET" and repository == "large-chunked",
                Docker_Content_Digest=reference,
            )
        return self.upload(repository, reference, parse_qs(url.query))

    def manifest(self, repository, reference):
        policy = repository.split("-", 1)[0]
        authorization = self.headers.get("Authorization")
        if policy == "basic" and self.command == "HEAD":
            self.server.challenges.append((repository, authorization is not None))
            if authorization != "Basic " + FIXTURE_AUTH:
                return self.respond(401, WWW_Authenticate='Basic realm="fixture"')
        if self.command in ("HEAD", "GET"):
            self.server.lookups.append((repository, reference))
            saved = self.server.manifests.get((repository, reference))
            if saved is None:
                return self.respond(404)
            descriptor, content = saved
            media_type = descriptor["mediaType"]
            if policy == "parameterized":
                media_type += "; charset=utf-8"
            return self.respond(
                200, content, Content_Type=media_type,
                Docker_Content_Digest=descriptor["digest"],
            )

        content = self.body()
        value = json.loads(content)
        artifact_type = value.get("artifactType")
        self.server.attempts.append((repository, artifact_type, authorization is not None))
        rejection = self.server.manifest_rejections.get((repository, reference, artifact_type))
        if rejection is not None:
            status, headers = rejection
            return self.respond(status, **headers)
        if policy == "forbidden":
            return self.respond(403)
        if policy == "legacy" and artifact_type == PROJECT:
            return self.respond(415)
        media_type = self.headers["Content-Type"]
        for descriptor in value.get("manifests", []):
            if (repository, descriptor["digest"]) not in self.server.manifests:
                return self.respond(400)
        descriptors = [value["config"], *value["layers"]] if media_type == MANIFEST else []
        if any((repository, desc["digest"]) not in self.server.blobs for desc in descriptors):
            return self.respond(400)
        result = self.server.store_manifest(repository, reference, media_type, content)
        self.server.manifest_writes.append((repository, reference))
        return self.respond(201, Docker_Content_Digest=result["digest"],
                            Location=f"/v2/{repository}/manifests/{reference}")

    def upload(self, repository, reference, query):
        if self.command == "POST":
            reference = f"uploads/{uuid4().hex}"
            self.server.uploads[repository, reference] = b""
            return self.respond(202, Location=f"/v2/{repository}/blobs/{reference}", Range="0-0")

        key = repository, reference
        if key not in self.server.uploads:
            return self.respond(404)
        data = self.server.uploads[key] + self.body()
        if self.command == "PATCH":
            self.server.uploads[key] = data
            return self.respond(202, Location=self.path, Range=f"0-{len(data) - 1}")
        reference = query.get("digest", [""])[0]
        if digest(data) != reference:
            return self.respond(400)
        del self.server.uploads[key]
        self.server.blobs[repository, reference] = data
        return self.respond(201, Docker_Content_Digest=reference,
                            Location=f"/v2/{repository}/blobs/{reference}")

    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = handle_registry


def seed_image(registry):
    def blob(media_type, content):
        descriptor = registry.descriptor(media_type, content)
        registry.blobs["seed", descriptor["digest"]] = content
        return descriptor

    def manifest(media_type, **fields):
        content = json_bytes({"schemaVersion": 2, "mediaType": media_type, **fields})
        return registry.store_manifest("seed", digest(content), media_type, content)

    layer = blob("application/vnd.oci.image.layer.v1.tar", bytes(1024))
    images = []
    for architecture in ("arm64", "amd64"):
        config = blob(
            "application/vnd.oci.image.config.v1+json",
            json_bytes({
                "architecture": architecture, "os": "linux",
                "rootfs": {"type": "layers", "diff_ids": [layer["digest"]]},
            }),
        )
        image = manifest(MANIFEST, config=config, layers=[layer])
        images.append(dict(image, platform={"os": "linux", "architecture": architecture}))
    nested = manifest(INDEX, manifests=[images[1]])
    root = manifest(INDEX, manifests=[images[0], nested])
    registry.manifests["seed", "image"] = registry.manifests["seed", root["digest"]]
    return root


def exercise_publish_version_policy(registry, publish):
    cases = (
        (422, (), [PROJECT, None]),
        (401, (), [PROJECT]),
        (407, (), [PROJECT]),
        (429, ("--oci-version", "1.1"), [PROJECT]),
        (429, ("--oci-version", "1.0"), [None]),
        (429, (), [PROJECT, None]),
    )
    for status, flags, expected in cases:
        repository = f"manifest-http-{status}-{flags[-1] if flags else 'auto'}"
        registry.manifest_rejections[repository, "test", PROJECT] = (status, {})
        succeeds = expected[-1] is None
        publish(repository, *flags, succeeds=succeeds)
        attempts = [kind for repo, kind, _ in registry.attempts if repo == repository]
        assert attempts == expected, (repository, attempts)
        if succeeds:
            _, content = registry.manifests[repository, "test"]
            manifest = json.loads(content)
            assert "artifactType" not in manifest
            assert manifest["config"]["mediaType"] == LEGACY_CONFIG
        else:
            assert (repository, "test") not in registry.manifests
    print("swift: manifest HTTP 422 and 429 fell back, HTTP 401 and 407 failed, explicit versions were honored")


def exercise_publish_application_failures(registry, compose_file, publish):
    root, _ = registry.manifests["seed", "image"]
    repository = "app-copy-rejected"
    registry.manifest_rejections[repository, root["digest"], None] = (422, {})
    publish(repository, "--app", succeeds=False)
    assert (repository, root["digest"]) not in registry.manifests
    _, content = registry.manifests[repository, "test"]
    assert json.loads(content)["artifactType"] == PROJECT
    attempts = [kind for repo, kind, _ in registry.attempts if repo == repository]
    assert attempts[0] == PROJECT and attempts.count(PROJECT) == 1, attempts
    assert all("subject" not in json.loads(content)
               for (repo, _), (_, content) in registry.manifests.items() if repo == repository)
    print("swift: a failed application image copy kept the published Compose tag and failed the command")

    compose_file.write_text(
        f"services: {{app: {{image: '{registry.host}/seed:missing'}}}}\n"
    )
    for flag in ("--app", "--resolve-image-digests"):
        repository = f"missing-{flag[2:]}"
        before = len(registry.lookups)
        publish(repository, flag, succeeds=False)
        assert ("seed", "missing") in registry.lookups[before:]
        assert all(repo != repository for repo, _, _ in registry.attempts)
        assert (repository, "test") not in registry.manifests
    print("swift: an unresolved source digest failed before publication")


def exercise(registry, workspace, swift, docker, env):
    compose_file = workspace / "compose.yaml"

    def invoke(cli, arguments, succeeds=True):
        result = subprocess.run(
            cli + arguments, cwd=workspace, env=env, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=45,
        )
        if (result.returncode == 0) != succeeds:
            raise AssertionError(f"{cli[0]} {' '.join(arguments)}\n{result.stdout}{result.stderr}")
        return result

    def publish(cli, repository, *flags, succeeds=True):
        return invoke(cli, [
            "-f", str(compose_file), "publish", "-y", "--insecure-registry", *flags,
            f"{registry.host}/{repository}:test",
        ], succeeds)

    def publish_swift(repository, *flags, succeeds=True):
        return publish(swift, repository, *flags, succeeds=succeeds)

    def read_model(cli, repository, reference=":test", *, succeeds=True):
        result = invoke(cli, [
            "--insecure-registry", registry.host, "-f", f"oci://{registry.host}/{repository}{reference}",
            "config", "--format", "json",
        ], succeeds)
        if succeeds:
            return json.loads(result.stdout)

    def attempts(repository):
        return [(artifact_type, authorized) for repo, artifact_type, authorized
                in registry.attempts if repo == repository]

    four_mib = 4 * 1024 * 1024
    for framing in ("content-length", "chunked"):
        repository = f"large-{framing}"
        compose_file.write_text(
            f"name: {repository}\n"
            "services:\n"
            "  app: {image: scratch}\n"
            "  padding:\n"
            "    image: scratch\n"
            "    profiles: [disabled]\n"
            f"    x-padding: {'p' * four_mib}\n"
        )
        publish(swift, repository)
        _, manifest = registry.manifests[repository, "test"]
        layer, = json.loads(manifest)["layers"]
        assert layer["mediaType"] == "application/vnd.docker.compose.file+yaml", layer
        key = repository, layer["digest"]
        blob = registry.blobs[key]
        assert four_mib < layer["size"] == len(blob) < four_mib + 1024, layer
        assert digest(blob) == layer["digest"], layer

        corrupted = blob.replace(b"p" * 32, b"q" + b"p" * 31, 1)
        assert len(corrupted) == len(blob) and digest(corrupted) != layer["digest"]
        registry.blobs[key] = corrupted
        read_model(swift, repository, succeeds=False)
        registry.blobs[key] = blob
        model = read_model(swift, repository)
        assert model["name"] == repository and set(model["services"]) == {"app"}, model
        assert model["services"]["app"]["image"] == "scratch", model
        print(f"swift: loaded a {len(blob)}-byte Compose layer with {framing} and rejected a digest mismatch")

    compose_file.write_text("services: {app: {image: scratch}}\n")
    for name, cli in (("swift", swift), ("docker", docker)):
        for policy, types in (("current", [PROJECT]), ("legacy", [PROJECT, None])):
            repository = f"{policy}-{name}"
            publish(cli, repository)
            assert attempts(repository) == [(media_type, False) for media_type in types]
            _, content = registry.manifests[repository, "test"]
            value = json.loads(content)
            assert value.get("artifactType") == types[-1]
            assert value["config"]["mediaType"] == (LEGACY_CONFIG if policy == "legacy" else EMPTY_CONFIG)
            for reader in (swift, docker):
                assert read_model(reader, repository)["services"]["app"]["image"] == "scratch"
        repository = f"legacy-{name}-explicit"
        publish(cli, repository, "--oci-version", "1.1", succeeds=False)
        assert attempts(repository) == [(PROJECT, False)]
        assert (repository, "test") not in registry.manifests
        repository = f"forbidden-{name}"
        publish(cli, repository, succeeds=False)
        assert attempts(repository) == [(PROJECT, False)]
        assert (repository, "test") not in registry.manifests
        print(f"{name}: OCI 1.1 success, OCI 1.0 fallback, 1.1-only rejection and HTTP 403 refusal")
    exercise_publish_version_policy(registry, publish_swift)

    denied = publish(swift, "basic-swift", succeeds=False)
    assert "refusing insecure credential exchange" in denied.stderr
    assert registry.challenges == [("basic-swift", False)]
    assert not attempts("basic-swift")
    assert ("basic-swift", "test") not in registry.manifests
    publish(docker, "basic-docker")
    assert registry.challenges[-2:] == [("basic-docker", False), ("basic-docker", True)]
    assert attempts("basic-docker") == [(PROJECT, True)]
    print("swift: refused an HTTP Basic challenge; docker: used only configured fixture credentials")

    publish(swift, "parameterized")
    for reader in (swift, docker):
        assert read_model(reader, "parameterized")["services"]["app"]["image"] == "scratch"
    print("swift and docker: loaded a Compose manifest with a Content-Type parameter")

    child = workspace / "child"
    child.mkdir()
    (child / ".env").write_text("INCLUDED_VALUE=never-publish-this-default\n")
    (child / "compose.yaml").write_text(
        "services: {worker: {image: scratch, environment: {VALUE: '${INCLUDED_VALUE:-empty}'}}}\n"
    )
    (workspace / "selected.env").write_text("INCLUDED_VALUE=selected\n")
    for name, files in (("empty", "/dev/null"), ("selected", "[/dev/null, selected.env]")):
        compose_file.write_text(
            f"include: [{{path: child/compose.yaml, env_file: {files}}}]\n"
            "services: {app: {image: scratch}}\n"
        )
        for with_env in (False, True):
            repository = f"include-{name}-{'with' if with_env else 'without'}"
            publish(swift, repository, *(["--with-env"] if with_env else []))
            layers = [data for (repo, _), data in registry.blobs.items() if repo == repository]
            assert all(b"never-publish-this-default" not in data for data in layers)
            assert any(b"INCLUDED_VALUE=selected" in data for data in layers) == (
                with_env and name == "selected"
            )
            model = read_model(swift, repository)
            assert model["services"]["worker"]["environment"]["VALUE"] == (
                name if with_env else "empty"
            )
    print("swift: /dev/null suppressed the included .env and preserved explicit environment files")

    root = seed_image(registry)
    compose_file.write_text(f"services: {{app: {{image: '{registry.host}/seed:image'}}}}\n")
    stale = workspace / "stale"
    stale.mkdir()
    cached = stale / "container"
    cached.write_text(
        "#!/bin/sh\n"
        "test \"$1 $2\" = 'image inspect' || exit 90\n"
        "echo '" + json.dumps([{
            "configuration": {
                "name": f"{registry.host}/seed:image",
                "descriptor": {"digest": digest(b"stale local tag")},
            },
            "variants": [],
        }]) + "'\n"
    )
    cached.chmod(0o700)
    source = f"{registry.host}/seed:image"
    compose_file.write_text(
        f"services: {{app: {{image: '{source}'}}, worker: {{image: '{source}'}}}}\n"
    )
    for option in ("--resolve-image-digests", "--lock-image-digests"):
        flags = ["--insecure-registry", registry.host, "config", "--format", "json", option]
        reference = json.loads(invoke(docker, flags).stdout)
        before = len(registry.lookups)
        actual = json.loads(invoke(["env", f"PATH={stale}:{env['PATH']}", *swift], flags).stdout)
        for service in ("app", "worker"):
            expected = reference["services"][service]["image"]
            assert expected == f"{source}@{root['digest']}", expected
            assert actual["services"][service]["image"] == expected, actual
        assert registry.lookups[before:] == [("seed", "image")], registry.lookups[before:]
    print("swift: both digest modes matched Docker with a stale local tag and one registry lookup")
    compose_file.write_text(f"services: {{app: {{image: '{source}'}}}}\n")
    for name, cli in (("swift", swift), ("docker", docker)):
        repository = f"app-{name}"
        publish(cli, repository, "--app")
        expected_manifests = {
            ref: record for (repo, ref), record in registry.manifests.items()
            if repo == "seed" and ref.startswith("sha256:")
        }
        for ref, record in expected_manifests.items():
            assert registry.manifests[repository, ref] == record
            assert registry.manifest_writes.index((repository, "test")) < (
                registry.manifest_writes.index((repository, ref))
            )
        for (repo, ref), data in list(registry.blobs.items()):
            if repo == "seed":
                assert registry.blobs[repository, ref] == data

        subject, _ = registry.manifests[repository, "test"]
        applications = []
        for (repo, ref), (descriptor, content) in registry.manifests.items():
            if repo == repository and ref == descriptor["digest"] and descriptor["mediaType"] == INDEX:
                index = json.loads(content)
                if index.get("subject", {}).get("digest") == subject["digest"]:
                    applications.append((descriptor, index))
        (descriptor, index), = applications
        assert [image["digest"] for image in index["manifests"]] == [root["digest"]]
        # Apple Container resolves a tag before a digest when both are present.
        image_name = "seed" if name == "swift" else "seed:image"
        expected_image = f"{registry.host}/{image_name}@{root['digest']}"
        for reader in (swift, docker):
            actual_image = read_model(reader, repository)["services"]["app"]["image"]
            assert actual_image == expected_image, (name, actual_image, expected_image)
        model = read_model(swift, repository, "@" + descriptor["digest"])
        assert model["services"]["app"]["image"] == expected_image
        if name == "swift":
            tag = subject["digest"].replace(":", "-")
            _, listing = registry.manifests[repository, tag]
            assert json.loads(listing)["manifests"] == [{
                **descriptor, "artifactType": PROJECT, "annotations": index["annotations"],
            }]
            print("swift: published the application index with the referrers tag fallback")
        print(f"{name}: copied a nested multi-platform index, both manifests and every layer by digest")
    exercise_publish_application_failures(registry, compose_file, publish_swift)


@contextmanager
def serving(registry):
    with registry:
        server = Thread(target=registry.serve_forever, daemon=True)
        server.start()
        try:
            yield registry
        finally:
            registry.shutdown()
            server.join()


def registry_tls(workspace):
    def openssl(*args):
        subprocess.run(
            ["/usr/bin/openssl", *args], cwd=workspace, env={"PATH": "/usr/bin:/bin"},
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
            check=True, timeout=15,
        )

    (workspace / "openssl.cnf").write_text(
        "[req]\ndistinguished_name=dn\n[dn]\n"
        "[authority]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n"
        "subjectKeyIdentifier=hash\n"
        "[server]\nbasicConstraints=critical,CA:FALSE\nsubjectAltName=IP:127.0.0.1\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n"
        "authorityKeyIdentifier=keyid,issuer\n"
    )
    request = ("req", "-new", "-newkey", "rsa:2048", "-nodes", "-batch", "-sha256",
               "-config", "openssl.cnf")
    for name in ("authority", "unrelated"):
        openssl(*request, "-x509", "-days", "1", "-subj", f"/CN={name}", "-extensions",
                "authority", "-keyout", f"{name}.key", "-out", f"{name}.pem")
    openssl(*request, "-subj", "/CN=127.0.0.1", "-keyout", "server.key", "-out", "server.csr")
    openssl("x509", "-req", "-in", "server.csr", "-CA", "authority.pem", "-CAkey", "authority.key",
            "-set_serial", "2", "-days", "1", "-sha256", "-extfile", "openssl.cnf",
            "-extensions", "server", "-out", "server.pem")
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(workspace / "server.pem", workspace / "server.key")
    for name in ("server", "authority", "unrelated"):
        (workspace / f"{name}.key").unlink()
    return tls, workspace / "authority.pem", workspace / "unrelated.pem"


def exercise_referrers_fallback(workspace, swift, env):
    annotations = {"org.example.metadata": "preserve"}
    cases = {
        "subject": {"subject": True},
        "wrong-type": {"mediaType": MANIFEST},
        "duplicate-subject": {"subject": True},
        "duplicate-wrong-type": {"mediaType": MANIFEST},
        "empty-type": {"mediaType": ""},
        "duplicate-empty-type": {"mediaType": ""},
        "null-type": {"mediaType": None},
        "duplicate-null-type": {"mediaType": None},
        "valid-duplicate": {},
        "omitted-type": {},
    }

    class ReferrersRegistry(Registry):
        def store_manifest(self, repository, reference, media_type, content):
            descriptor = super().store_manifest(repository, reference, media_type, content)
            case = cases.get(repository)
            document = json.loads(content)
            if case is not None and "subject" in document:
                subject = document["subject"]
                published = dict(descriptor, annotations=document["annotations"],
                                 artifactType=document["artifactType"])
                entry = published if "duplicate" in repository else root
                existing = {"schemaVersion": 2, "mediaType": INDEX,
                            "manifests": [entry], "annotations": annotations, **case}
                if "subject" in case:
                    existing["subject"] = subject
                if repository == "omitted-type":
                    del existing["mediaType"]
                tag = subject["digest"].replace(":", "-")
                original = json_bytes(existing)
                super().store_manifest(repository, tag, INDEX, original)
                snapshots[repository] = (tag, original, published)
            return descriptor

    snapshots = {}
    with serving(ReferrersRegistry()) as registry:
        root = seed_image(registry)
        _, root_bytes = registry.manifests["seed", "image"]
        root = dict(root, data=base64.b64encode(root_bytes).decode("ascii"))
        compose_file = workspace / "referrers.yaml"
        compose_file.write_text(f"services: {{app: {{image: '{registry.host}/seed:image'}}}}\n")
        for repository in cases:
            arguments = ["-f", str(compose_file), "publish", "-y", "--insecure-registry",
                         "--app", f"{registry.host}/{repository}:test"]
            result = subprocess.run(
                swift + arguments, cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                capture_output=True, text=True, timeout=45,
            )
            succeeds = repository in ("valid-duplicate", "omitted-type")
            assert (result.returncode == 0) == succeeds, (repository, result.stdout, result.stderr)
            tag, original, published = snapshots[repository]
            _, content = registry.manifests[repository, tag]
            if repository == "omitted-type":
                updated = json.loads(content)
                assert updated["mediaType"] == INDEX
                assert updated["manifests"] == [root, published]
                assert updated["annotations"] == annotations
            else:
                assert content == original, repository
                assert (repository, tag) not in registry.manifest_writes
    print("swift: validated fallback referrers indexes and preserved existing descriptors")


def exercise_project_media_types(workspace, registry, manifest, invoke):
    missing = object()
    wrong = {
        MANIFEST: INDEX,
        INDEX: MANIFEST,
        DOCKER_MANIFEST_LIST: INDEX,
    }
    for name, media_type in (("manifest", MANIFEST), ("index", INDEX),
                             ("docker-list", DOCKER_MANIFEST_LIST)):
        for case, declaration in (("matching", media_type), ("omitted", missing),
                                  ("mismatch", wrong[media_type]), ("empty", ""), ("null", None)):
            repository = f"{name}-{case}"
            for layer in manifest["layers"]:
                key = layer["digest"]
                registry.blobs[repository, key] = registry.blobs["private", key]
            document = dict(manifest)
            if media_type != MANIFEST:
                descriptor = registry.store_manifest(repository, "child", MANIFEST, json_bytes(manifest))
                document = {"schemaVersion": 2, "manifests": [dict(descriptor, artifactType=PROJECT)]}
            if declaration is missing:
                document.pop("mediaType", None)
            else:
                document["mediaType"] = declaration
            registry.store_manifest(repository, "test", media_type, json_bytes(document))
            cache = workspace / "media-type-cache" / repository
            registry.auth_requests.clear()
            succeeds = case in ("matching", "omitted")
            result = invoke(["-f", f"oci://{registry.host}/{repository}:test",
                             "config", "--format", "json"], cache, succeeds)
            if succeeds:
                assert json.loads(result.stdout)["services"]["app"]["image"] == "scratch"
                assert list(cache.rglob("compose.yaml")), repository
            else:
                authorized_gets = [path for method, path, authorized in registry.auth_requests
                                   if method == "GET" and authorized and path.startswith(f"/v2/{repository}/")]
                assert len(authorized_gets) == 1 and "/manifests/" in authorized_gets[0], authorized_gets
                assert not cache.exists(), repository
    print("swift: rejected conflicting Compose project media types before loading children")


def exercise_https(workspace, swift):
    compose_file = workspace / "compose.yaml"
    compose_file.write_text("services: {app: {image: scratch}}\n")
    env = {
        "PATH": "/usr/bin:/bin", "HOME": str(workspace), "TMPDIR": str(workspace),
        "XDG_CACHE_HOME": str(workspace / "cache"), "COMPOSE_DISABLE_ENV_FILE": "1",
        "CONTAINER_REGISTRY_USER": FIXTURE_USER, "CONTAINER_REGISTRY_TOKEN": FIXTURE_TOKEN,
    }

    def invoke(registry, arguments, *, trust, succeeds, cache=None):
        environment = dict(env, CONTAINER_REGISTRY_HOST=registry.host, SSL_CERT_FILE=str(trust))
        if cache is not None:
            environment["XDG_CACHE_HOME"] = str(cache)
        result = subprocess.run(
            swift + arguments, cwd=workspace, stdin=subprocess.DEVNULL,
            env=environment,
            capture_output=True, text=True, timeout=45,
        )
        if (result.returncode == 0) != succeeds:
            raise AssertionError(f"{swift[0]} {' '.join(arguments)}\n{result.stdout}{result.stderr}")
        return result

    tls, certificate, unrelated = registry_tls(workspace)
    with serving(Registry(tls=tls, require_auth=True)) as registry:
        reference = f"{registry.host}/private:test"
        publish = ["-f", str(compose_file), "publish", "-y", reference]
        load = ["-f", f"oci://{reference}", "config", "--format", "json"]
        invoke(registry, publish, trust=certificate, succeeds=True)
        _, content = registry.manifests["private", "test"]
        assert json.loads(content)["artifactType"] == PROJECT
        assert ("PUT", "/v2/private/manifests/test", True) in registry.auth_requests

        registry.auth_requests.clear()
        result = invoke(registry, load, trust=certificate, succeeds=True)
        assert json.loads(result.stdout)["services"]["app"]["image"] == "scratch"
        assert ("HEAD", "/v2/private/manifests/test", True) in registry.auth_requests
        assert any(method == "GET" and path.startswith("/v2/private/blobs/") and authorized
                   for method, path, authorized in registry.auth_requests)

        registry.auth_requests.clear()
        for arguments in (publish, load):
            attempts = registry.tls_attempts
            invoke(registry, arguments, trust=unrelated, succeeds=False)
            assert registry.tls_attempts > attempts, "missing-trust control did not reach the TLS listener"
            assert not registry.auth_requests, "missing-trust control reached HTTP"
        exercise_project_media_types(
            workspace, registry, json.loads(content),
            lambda arguments, cache, succeeds: invoke(
                registry, arguments, trust=certificate, succeeds=succeeds, cache=cache),
        )
    print("swift: published and loaded an authenticated HTTPS artifact and rejected an unrelated root")

    with serving(Registry(tls=tls)) as registry:
        repository = "token-denied"
        registry.token_status = 422
        challenge = f'Bearer realm="https://{registry.host}/token",service="fixture"'
        registry.manifest_rejections[repository, "test", PROJECT] = (
            401, {"WWW_Authenticate": challenge},
        )
        invoke(registry, ["-f", str(compose_file), "publish", "-y",
                          f"{registry.host}/{repository}:test"],
               trust=certificate, succeeds=False)
        assert registry.token_requests == 1
        assert registry.attempts == [(repository, PROJECT, False)]
        assert (repository, "test") not in registry.manifests
    print("swift: token HTTP 422 failed without retrying the manifest as OCI 1.0")

    with serving(Registry(require_auth=True)) as registry:
        reference = f"{registry.host}/private:test"
        publish = ["-f", str(compose_file), "publish", "-y", "--insecure-registry", reference]
        load = ["--insecure-registry", registry.host, "-f", f"oci://{reference}", "config"]
        for arguments in (publish, load):
            registry.auth_requests.clear()
            result = invoke(registry, arguments, trust=certificate, succeeds=False)
            assert "refusing insecure credential exchange" in result.stderr
            assert registry.auth_requests, "HTTP control did not reach the registry"
            assert all(not authorized for _, _, authorized in registry.auth_requests)
        assert not registry.manifests and not registry.blobs and not registry.uploads
    print("swift: sent no credentials when challenged over HTTP during publish or load")

    exercise_referrers_fallback(workspace, swift, env)


def exercise_oci_plugin_preflight(workspace, swift, plugin, legacy_plugin):
    compose_file = workspace / "preflight.yaml"
    bin_dir = workspace / "bin"
    bin_dir.mkdir()
    native_log = workspace / "native.log"
    container = bin_dir / "container"
    container.write_text(
        "#!/bin/sh\n"
        f"printf '%s\\n' \"$*\" >> '{native_log}'\n"
        "case \"$1 $2\" in\n"
        "  'system status') printf '{\"paths\":{\"appRoot\":\"%s\"}}\\n' \"$PWD\" ;;\n"
        "  'image list') exec cat images.json ;;\n"
        "  *) exit 97 ;;\n"
        "esac\n")
    container.chmod(0o700)
    env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": str(workspace), "COMPOSE_DISABLE_ENV_FILE": "1"}
    with serving(Registry()) as registry:
        source = f"{registry.host}/native:release"
        compose_file.write_text(f"services: {{app: {{image: '{source}', build: .}}}}\n")
        config = b"{}"
        config_descriptor = registry.descriptor("application/vnd.oci.image.config.v1+json", config)
        manifest = json_bytes({"schemaVersion": 2, "mediaType": MANIFEST,
                               "config": config_descriptor, "layers": []})
        store = workspace / "content/blobs/sha256"
        store.mkdir(parents=True)
        for data in (config, manifest):
            (store / digest(data).split(":")[1]).write_bytes(data)
        (workspace / "images.json").write_bytes(json_bytes([{
            "configuration": {"name": source, "descriptor": registry.descriptor(MANIFEST, manifest)},
            "variants": [],
        }]))
        args = swift + ["-f", str(compose_file), "publish", "--yes", "--insecure-registry"]
        destination = f"{registry.host}/project:latest"
        version = subprocess.run([str(legacy_plugin), "--version"], env=env,
                                 capture_output=True, text=True, timeout=5, check=True)
        assert json.loads(version.stdout)["contractVersion"] == 2
        legacy = subprocess.run(args + ["--oci-plugin", str(legacy_plugin), destination],
                                cwd=workspace, env=env, capture_output=True, text=True, timeout=45)
        assert legacy.returncode != 0
        assert not registry.manifest_writes and not registry.blobs and not registry.uploads
        assert not native_log.exists()
        supported = subprocess.run(args + ["--oci-plugin", str(plugin), destination],
                                   cwd=workspace, env=env, capture_output=True, text=True, timeout=45)
        assert supported.returncode == 0, (supported.stdout, supported.stderr)
        assert ("native", "release") in registry.manifests
        assert ("project", "latest") in registry.manifests


def exercise_oci_plugin(workspace, swift, plugin):
    compose_file = workspace / "compose.yaml"
    compose_file.write_text("services: {app: {image: example.invalid/app}}\n")
    env = {"PATH": "/usr/bin:/bin", "HOME": str(workspace), "COMPOSE_DISABLE_ENV_FILE": "1"}
    with serving(Registry()) as registry:
        args = swift + ["-f", str(compose_file), "publish", "--yes", "--insecure-registry",
                        "--oci-plugin", str(plugin)]
        destination = f"{registry.host}/project:latest"
        registry.manifest_rejections["project", "latest", PROJECT] = (415, {})
        result = subprocess.run(args + [destination], cwd=workspace, env=env,
                                capture_output=True, text=True, timeout=45)
        assert result.returncode == 0, (result.stdout, result.stderr)
        descriptor, content = registry.manifests["project", "latest"]
        document = json.loads(content)
        assert document.get("artifactType") is None
        assert document["config"]["mediaType"] == LEGACY_CONFIG
        assert descriptor["digest"] == digest(content)
        for item in [document["config"], *document["layers"]]:
            blob = registry.blobs["project", item["digest"]]
            assert len(blob) == item["size"] and digest(blob) == item["digest"]
        registry.manifest_rejections["project", "blocked", PROJECT] = (403, {})
        blocked = subprocess.run(args + [f"{registry.host}/project:blocked"], cwd=workspace,
                                 env=env, capture_output=True, text=True, timeout=45)
        assert blocked.returncode != 0 and ("project", "blocked") not in registry.manifests
        before = list(registry.manifest_writes)
        unsupported = subprocess.run(args + ["--app", f"{registry.host}/project:app"], cwd=workspace,
                                     env=env, capture_output=True, text=True, timeout=45)
        assert unsupported.returncode != 0 and registry.manifest_writes == before
    tls, authority, _ = registry_tls(workspace)
    with serving(Registry(tls=tls, require_auth=True)) as registry:
        env.update({"CONTAINER_REGISTRY_HOST": registry.host,
                    "CONTAINER_REGISTRY_USER": FIXTURE_USER, "CONTAINER_REGISTRY_TOKEN": FIXTURE_TOKEN,
                    "SSL_CERT_FILE": str(authority)})
        result = subprocess.run(
            swift + ["-f", str(compose_file), "publish", "--yes", "--oci-plugin", str(plugin),
                     f"{registry.host}/project:secure"], cwd=workspace, env=env,
            capture_output=True, text=True, timeout=45)
        assert result.returncode == 0, (result.stdout, result.stderr)
        assert ("project", "secure") in registry.manifests
        assert registry.auth_requests[0][2] is False
        assert any(request[2] for request in registry.auth_requests)
        assert FIXTURE_TOKEN not in result.stdout + result.stderr


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("swift_compose", type=Path, help="path to a built Swift compose executable")
    parser.add_argument("--docker-plugin-dir", type=Path, help="additional Docker CLI plugin directory")
    parser.add_argument(
        "--https-only", action="store_true",
        help="test HTTPS with a Swift build that supports registry credentials and trust from the environment",
    )
    parser.add_argument("--oci-plugin", type=Path, help="test an explicitly selected OCI contract v2 executable")
    parser.add_argument("--legacy-oci-plugin", type=Path,
                        help="test rejection of an older contract v2 executable before image writes")
    args = parser.parse_args()
    if args.legacy_oci_plugin and not args.oci_plugin:
        parser.error("--legacy-oci-plugin requires --oci-plugin")
    swift = [str(args.swift_compose.resolve())]
    if args.oci_plugin:
        with TemporaryDirectory(prefix="compose-oci-plugin-") as temp:
            workspace = Path(temp)
            exercise_oci_plugin(workspace, swift, args.oci_plugin.resolve())
            if args.legacy_oci_plugin:
                exercise_oci_plugin_preflight(workspace, swift, args.oci_plugin.resolve(),
                                              args.legacy_oci_plugin.resolve())
        return
    if args.https_only:
        with TemporaryDirectory(prefix="compose-oci-https-") as temp:
            exercise_https(Path(temp), swift)
        return
    with TemporaryDirectory(prefix="compose-oci-") as temp, serving(Registry()) as registry:
        workspace = Path(temp)
        docker_config = workspace / "docker"
        docker_config.mkdir()
        config = {"auths": {registry.host: {"auth": FIXTURE_AUTH}}}
        plugin_dir = args.docker_plugin_dir
        if plugin_dir is None:
            user_config = Path(os.environ.get("DOCKER_CONFIG") or Path.home() / ".docker")
            for directory in (user_config / "cli-plugins", Path("/Applications/Docker.app/Contents/Resources/cli-plugins")):
                if os.access(directory / "docker-compose", os.X_OK):
                    plugin_dir = directory
                    break
        if plugin_dir:
            config["cliPluginsExtraDirs"] = [str(plugin_dir.resolve())]
        (docker_config / "config.json").write_text(json.dumps(config))

        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("COMPOSE_", "DOCKER_"))}
        env.update(
            HOME=str(workspace), XDG_CACHE_HOME=str(workspace / "cache"),
            DOCKER_CONFIG=str(docker_config), DOCKER_HOST=f"tcp://{registry.host}",
            COMPOSE_DISABLE_ENV_FILE="1", NO_PROXY="127.0.0.1", no_proxy="127.0.0.1",
        )
        exercise(registry, workspace, swift, ["docker", "compose"], env)


if __name__ == "__main__":
    main()
