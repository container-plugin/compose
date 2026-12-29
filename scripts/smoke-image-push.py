#!/usr/bin/env python3
"""Exercise Compose image push with a synthetic Apple content store."""

import argparse
from dataclasses import dataclass
import gzip
import hashlib
from http.client import HTTPSConnection
import io
import json
import os
from pathlib import Path
import runpy
import shlex
import signal
import ssl
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
from threading import Condition
from time import monotonic

transport = runpy.run_path(str(Path(__file__).with_name("smoke-oci-transport.py")))
INDEX, MANIFEST = transport["INDEX"], transport["MANIFEST"]
DOCKER_INDEX = transport["DOCKER_MANIFEST_LIST"]
DOCKER_MANIFEST = "application/vnd.docker.distribution.manifest.v2+json"
digest = transport["digest"]
serving = transport["serving"]

CONFIG = "application/vnd.oci.image.config.v1+json"
LAYER = "application/vnd.oci.image.layer.v1.tar"
ATTESTATION = "application/vnd.in-toto+json"
APPLE_PIN = "762220b3d13518565d5388996175ecc41b05d2f7"
TAG = "latest"
REPOSITORY = "partial-index"
API = f"/v2/{REPOSITORY}/"
INDEX_TYPES = (INDEX, DOCKER_INDEX)
MANIFEST_TYPES = (MANIFEST, DOCKER_MANIFEST)
IMAGE_TYPES = (*INDEX_TYPES, *MANIFEST_TYPES)
PARALLEL_CASE = "parallel-refill"
MISSING_ALIAS_CASE = "missing-alias-serial"
BUILD_PUSH_CASE = "build-push"
PARALLEL_WAIT = 20


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def encode(document):
    return (json.dumps(document, indent=2) + "\n").encode()


def children(document, media_type):
    return document["manifests"] if media_type in INDEX_TYPES else [document["config"], *document["layers"]]


def endpoint(descriptor):
    return "manifests" if descriptor["mediaType"] in IMAGE_TYPES else "blobs"


class Graph:
    def __init__(self, suffix=""):
        self.objects = {}
        self.arm = self.image("arm64", "native image" + suffix)
        self.amd = self.image("amd64", "foreign image" + suffix)
        foreign = self.image("riscv64", "second foreign image")
        attestation_layer = self.add(ATTESTATION, {
            "_type": "https://in-toto.io/Statement/v1",
            "subject": [{"name": "fixture", "digest": {"sha256": self.amd["digest"][7:]}}],
            "predicateType": "https://slsa.dev/provenance/v1",
            "predicate": {},
        })
        attestation_layer["annotations"] = {"in-toto.io/predicate-type": "https://slsa.dev/provenance/v1"}
        self.attestation = self.manifest(
            {"os": "unknown", "architecture": "unknown"}, attestation_layer, [],
            {"vnd.docker.reference.type": "attestation-manifest",
             "vnd.docker.reference.digest": self.amd["digest"]},
        )
        self.root = self.index([self.amd, self.arm, self.attestation])
        self.foreign_root = self.index([self.amd, foreign, self.attestation])
        self.nested = self.index([self.arm])
        self.nested_root = self.index([self.amd, self.nested, self.attestation])
        self.indirect = self.index([self.arm], annotations={
            "com.apple.containerization.index.indirect": "true",
        })
        self.prior = self.image("arm64", "previous tag")
        self.arm_config, self.arm_layer = self.deps(self.arm)
        _, self.amd_layer = self.deps(self.amd)
        _, self.attestation_layer = self.deps(self.attestation)

    def add(self, media_type, content):
        data = content if isinstance(content, bytes) else encode(content)
        descriptor = transport["Registry"].descriptor(media_type, data)
        self.objects[descriptor["digest"]] = data
        return descriptor

    def index(self, manifests, *, annotations=None):
        return self.add(INDEX, {
            "schemaVersion": 2, "mediaType": INDEX, "manifests": manifests,
            "annotations": annotations or {"org.opencontainers.image.description": "original index bytes"},
        })

    def image(self, arch, title):
        contents = (title + "\n").encode()
        stream = io.BytesIO()
        with tarfile.open(fileobj=stream, mode="w", format=tarfile.USTAR_FORMAT) as archive:
            entry = tarfile.TarInfo("fixture.txt")
            entry.size = len(contents)
            archive.addfile(entry, io.BytesIO(contents))
        layer = self.add(LAYER, stream.getvalue())
        return self.manifest({"os": "linux", "architecture": arch}, layer, [layer["digest"]])

    def manifest(self, platform, layer, diff_ids, annotations=None):
        config = self.add(CONFIG, {
            **platform, "config": {}, "rootfs": {"type": "layers", "diff_ids": diff_ids},
        })
        descriptor = self.add(MANIFEST, {
            "schemaVersion": 2, "mediaType": MANIFEST, "config": config, "layers": [layer],
        })
        descriptor["platform"] = platform
        if annotations is not None:
            descriptor["annotations"] = annotations
        return descriptor

    def data(self, descriptor):
        return self.objects[descriptor["digest"]]

    def deps(self, descriptor):
        media_type = descriptor["mediaType"]
        return children(json.loads(self.data(descriptor)), media_type) if media_type in IMAGE_TYPES else []

    def closure(self, descriptor):
        for child in self.deps(descriptor):
            yield from self.closure(child)
        yield descriptor


@dataclass(frozen=True)
class Case:
    name: str
    expected: dict
    missing: tuple = ()
    remote: tuple = ()
    initial_tag: dict = None
    local_root: dict = None
    reject: tuple = ()
    success: bool = True
    requested_platform: str = "linux/arm64"
    json_progress: bool = False
    insecure_option: bool = False
    head_only: bool = False
    token_not_found: bool = False
    no_uploads: bool = False
    skipped_layers: tuple = ()


def cases(graph):
    missing_arm = (graph.arm,)
    return (
        Case("complete", graph.root),
        Case("quiet-json", graph.root, json_progress=True),
        Case("insecure-option-stays-tls", graph.root, insecure_option=True),
        Case("missing-layer", graph.prior, missing=(graph.arm_layer,), success=False),
        Case("missing-config", graph.prior, missing=(graph.arm_config,), success=False),
        Case("remote-leaves", graph.root, missing=(graph.arm_layer, graph.arm_config),
             remote=(graph.arm_layer, graph.arm_config)),
        Case("remote-head-only", graph.root, missing=(graph.arm_layer,),
             remote=(graph.arm_layer,), head_only=True),
        Case("missing-token-route", graph.prior, missing=(graph.arm_layer,),
             token_not_found=True, success=False),
        Case("attestation-only", graph.prior, missing=(graph.arm_layer, graph.amd_layer),
             success=False),
        Case("denied-blob", graph.prior, reject=("blob", graph.arm_layer["digest"], 403),
             success=False),
        Case("rejected-index", graph.prior, reject=("tag", graph.root["digest"], 400),
             success=False),
        Case("missing-manifest", graph.prior, missing=missing_arm, success=False),
        Case("missing-manifest-remote-root", graph.root, missing=missing_arm, initial_tag=graph.root),
        Case("incomplete-remote-index", graph.prior, missing=missing_arm, remote=(graph.root,),
             success=False),
        Case("missing-nested-index", graph.nested_root, local_root=graph.nested_root,
             missing=(graph.nested,), remote=(graph.nested,)),
        Case("complete-equal", graph.root, initial_tag=graph.root),
        Case("missing-attestation", graph.prior, missing=(graph.attestation_layer,), success=False),
        Case("single-platform", graph.arm, local_root=graph.indirect),
        *media_type_cases(graph),
        *nondistributable_cases(graph),
        *repeated_descriptor_cases(graph),
    )


def repeated_descriptor_cases(graph):
    shared = graph.index([graph.arm, {**graph.arm, "annotations": {"org.example.ref": "second"}}])
    wrong_size = graph.index([graph.arm, {**graph.arm, "size": graph.arm["size"] + 1}])
    wrong_type = graph.index([graph.arm, {**graph.arm, "mediaType": DOCKER_MANIFEST}])
    opaque = {**graph.arm, "mediaType": CONFIG}
    wrong_blob_type = graph.index([graph.arm, opaque])
    wrong_blob_type_first = graph.index([opaque, graph.arm])
    return (
        Case("repeated-descriptor", shared, local_root=shared),
        Case("repeated-descriptor-wrong-size", graph.prior, local_root=wrong_size, success=False),
        Case("repeated-descriptor-wrong-type", graph.prior, local_root=wrong_type, success=False),
        Case("repeated-descriptor-as-blob", graph.prior, local_root=wrong_blob_type, success=False),
        Case("repeated-descriptor-as-blob-first", graph.prior, local_root=wrong_blob_type_first, success=False),
    )


def media_type_cases(graph):
    def with_declaration(descriptor, declaration):
        document = json.loads(graph.data(descriptor))
        document.pop("mediaType")
        return {**descriptor, **graph.add(descriptor["mediaType"], {**document, **declaration})}

    omitted_manifest = with_declaration(graph.arm, {})
    omitted_root = with_declaration(graph.index([omitted_manifest]), {})
    docker_config = graph.add("application/vnd.docker.container.image.v1+json", graph.data(graph.arm_config))
    docker_layer = graph.add("application/vnd.docker.image.rootfs.diff.tar.gzip",
                             gzip.compress(graph.data(graph.arm_layer), mtime=0))
    docker_manifest = graph.add(DOCKER_MANIFEST, {
        "schemaVersion": 2, "mediaType": DOCKER_MANIFEST, "config": docker_config,
        "layers": [docker_layer],
    }) | {"platform": graph.arm["platform"]}
    docker_root = graph.add(DOCKER_INDEX, {
        "schemaVersion": 2, "mediaType": DOCKER_INDEX, "manifests": [docker_manifest],
    })

    invalid_roots = {
        "wrong-index-media-type": with_declaration(graph.root, {"mediaType": MANIFEST}),
        "wrong-manifest-media-type": graph.index([with_declaration(graph.arm, {"mediaType": INDEX})]),
        "empty-media-type": with_declaration(graph.root, {"mediaType": ""}),
        "null-media-type": graph.index([with_declaration(graph.arm, {"mediaType": None})]),
    }
    return (
        *(Case(name, graph.prior, local_root=root, success=False, no_uploads=True)
          for name, root in invalid_roots.items()),
        Case("omitted-media-type", omitted_root, local_root=omitted_root),
        Case("docker-media-types", docker_root, local_root=docker_root),
    )


def nondistributable_cases(graph):
    url = "https://example.invalid/layer.tar"
    platform = graph.arm["platform"]
    tar = graph.arm_layer
    compressed = gzip.compress(graph.data(tar), mtime=0)
    settings = (
        ("nondistributable-external", "application/vnd.oci.image.layer.nondistributable.v1.tar",
         graph.data(tar), True, True),
        ("nondistributable-missing", "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip",
         compressed, False, True),
        ("docker-foreign-external", "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip",
         compressed, True, True),
        ("ordinary-layer-with-url", LAYER, graph.data(tar), True, False),
    )
    for name, media_type, data, has_url, skip in settings:
        layer = graph.add(media_type, data)
        if has_url:
            layer["urls"] = [url]
        root = graph.index([graph.manifest(platform, layer, [tar["digest"]])])
        yield Case(name, root if has_url else graph.prior, local_root=root, success=has_url,
                   skipped_layers=(layer["digest"],) if skip else ())


class PushHandler(transport["Handler"]):
    def read_resource(self):
        if self.path.startswith("/token?"):
            self.server.token_requests += 1
            return self.respond(404)
        if self.server.checking_push and self.path == API + "blobs/" + self.server.arm_layer:
            if self.server.case.token_not_found:
                realm = f"https://{self.server.host}/token"
                return self.respond(401, WWW_Authenticate=f'Bearer realm="{realm}",service="fixture",scope="repository:{REPOSITORY}:pull"')
            if self.command == "GET" and self.server.case.head_only:
                return self.respond(405)
        return self.handle_registry()

    do_HEAD = do_GET = read_resource

    def manifest(self, repository, reference):
        if self.command != "PUT":
            return super().manifest(repository, reference)
        content = self.body()
        key = digest(content)
        if reference == TAG:
            self.server.tag_attempts.append(key)
        elif reference != key:
            return self.respond(400)

        media_type = self.headers.get("Content-Type")
        if media_type not in IMAGE_TYPES:
            return self.respond(415)
        document = json.loads(content)
        if document.get("schemaVersion") != 2 or document.get("mediaType", media_type) != media_type:
            return self.respond(400)
        for descriptor in children(document, media_type):
            ref = (repository, descriptor["digest"])
            if descriptor["mediaType"] in IMAGE_TYPES:
                _, saved = self.server.manifests.get(ref, (None, None))
            else:
                saved = self.server.blobs.get(ref)
            if saved is None and descriptor.get("urls") and ref[1] in self.server.case.skipped_layers:
                continue
            if saved is None or len(saved) != descriptor["size"]:
                return self.respond(400)
        if reference == TAG and self.inject(("tag", key, 400)):
            return self.respond(400)
        return self.publish_manifest(repository, reference, media_type, content, key)

    def publish_manifest(self, repository, reference, media_type, content, key):
        self.server.store_manifest(repository, reference, media_type, content)
        if reference == TAG:
            self.server.tag_writes.append(key)
        return self.respond(201, Docker_Content_Digest=key)

    def upload(self, repository, reference, query):
        if self.command == "PUT" and (repository, reference) in self.server.uploads:
            key = query.get("digest", [None])[0]
            if self.inject(("blob", key, 403)):
                self.body()
                return self.respond(403)
        return super().upload(repository, reference, query)

    def inject(self, error):
        if self.server.reject != error:
            return False
        self.server.rejections.append(error)
        return True


class Registry(transport["Registry"]):
    def __init__(self, tls, graph, case, *, handler=PushHandler):
        super().__init__(tls=tls, require_auth=True, handler=handler)
        self.case = case
        self.arm_layer = graph.arm_layer["digest"]
        self.checking_push = False
        self.token_requests = 0
        self.reject = case.reject
        self.rejections = []
        self.tag_attempts = []
        self.tag_writes = []
        self.initial_tag = case.initial_tag or graph.prior
        for descriptor in (*graph.closure(self.initial_tag), *case.remote):
            key = descriptor["digest"]
            if descriptor["mediaType"] in IMAGE_TYPES:
                self.store_manifest(REPOSITORY, key, descriptor["mediaType"], graph.data(descriptor))
            else:
                self.blobs[REPOSITORY, key] = graph.data(descriptor)
        self.store_manifest(REPOSITORY, TAG, self.initial_tag["mediaType"], graph.data(self.initial_tag))


class ParallelPushHandler(PushHandler):
    def handle_registry(self):
        registry = self.server
        parts = self.path.split("/", 4)
        if (len(parts) == 5 and parts[1] == "v2"
                and self.headers.get("Authorization") == "Basic " + transport["FIXTURE_AUTH"]):
            # Count the transfer from its first registry request through the tag response.
            repository = parts[2]
            with registry.changed:
                if repository not in registry.finished:
                    registry.active.add(repository)
                    registry.peak = max(registry.peak, len(registry.active))
                    registry.changed.notify_all()
        return super().handle_registry()

    do_POST = do_PUT = do_PATCH = handle_registry

    def publish_manifest(self, repository, reference, media_type, content, key):
        if reference != TAG:
            return super().publish_manifest(repository, reference, media_type, content, key)
        registry = self.server
        with registry.changed:
            registry.waiting.add(repository)
            registry.changed.notify_all()
            try:
                ready = registry.changed.wait_for(
                    lambda: registry.stopping or repository not in registry.blocked,
                    timeout=PARALLEL_WAIT,
                )
                if not ready or registry.stopping:
                    return
                response = super().publish_manifest(repository, reference, media_type, content, key)
                registry.active.discard(repository)
                registry.finished.add(repository)
                return response
            finally:
                registry.waiting.discard(repository)
                registry.changed.notify_all()


class ParallelRegistry(Registry):
    daemon_threads = False

    def __init__(self, tls, graph, case, blocked):
        super().__init__(tls, graph, case, handler=ParallelPushHandler)
        self.changed = Condition()
        self.blocked = set(blocked)
        self.active = set()
        self.waiting = set()
        self.finished = set()
        self.peak = 0
        self.stopping = False


class RegistryReader:
    def __init__(self, registry, ca, repository=REPOSITORY):
        self.port = registry.server_port
        self.api = f"/v2/{repository}/"
        self.context = ssl.create_default_context(cafile=str(ca))

    def request(self, method, path, data=None, media_type=None):
        headers = {"Authorization": "Basic " + transport["FIXTURE_AUTH"]}
        if media_type:
            headers["Content-Type"] = media_type
        connection = HTTPSConnection("127.0.0.1", self.port, context=self.context, timeout=5)
        try:
            connection.request(method, self.api + path, body=data, headers=headers)
            response = connection.getresponse()
            return response.status, response.headers, response.read()
        finally:
            connection.close()

    def verify(self, graph, root, skipped_layers=()):
        for descriptor, ref in [(root, TAG), *((desc, desc["digest"]) for desc in graph.closure(root))]:
            path = f"{endpoint(descriptor)}/{ref}"
            status, headers, data = self.request("GET", path)
            if descriptor["digest"] in skipped_layers:
                require(status == 404, f"unexpected upload of layer {descriptor['digest']}")
                continue
            require(status == 200, f"GET {path} returned HTTP {status}")
            require(headers.get("Docker-Content-Digest") == descriptor["digest"] and data == graph.data(descriptor),
                    f"GET {path} expected {descriptor['digest']}, got {digest(data)}")
            if descriptor["mediaType"] in IMAGE_TYPES:
                require(headers.get("Content-Type") == descriptor["mediaType"], f"wrong media type for {path}")

    def publish(self, graph, descriptor, tag=None):
        key = descriptor["digest"]
        data = graph.data(descriptor)
        if endpoint(descriptor) == "manifests":
            return self.request("PUT", f"manifests/{tag or key}", data, descriptor["mediaType"])[0]
        status, headers, _ = self.request("POST", "blobs/uploads/")
        require(status == 202, "fixture refused to start blob upload")
        location = headers["Location"]
        require(location.startswith(self.api), f"unexpected fixture upload location {location}")
        return self.request("PUT", location[len(self.api):] + "?digest=" + key, data)[0]


APPLE_STUB = """import hashlib
import json
from pathlib import Path
import sys
import tarfile

built = Path('built-images')

def image_list():
    return json.loads(Path('images.json').read_text()) + [
        json.loads(record.read_text()) for record in sorted(built.glob('*.json'))
    ]

def store_image(name, descriptor):
    built.mkdir(exist_ok=True)
    record = built / (hashlib.sha256(name.encode()).hexdigest() + '.json')
    record.write_text(json.dumps({
        'configuration': {'name': name, 'descriptor': descriptor}, 'variants': [],
    }))

args = sys.argv[1:]
with Path('apple-calls.jsonl').open('a') as calls:
    print(json.dumps(args), file=calls)
if len(args) == 3 and args[:2] == ['image', 'inspect']:
    images = [image for image in image_list() if image['configuration']['name'] == args[2]]
    if not images:
        sys.exit(97)
    print(json.dumps(images))
elif args == ['image', 'list', '--format', 'json']:
    print(json.dumps(image_list()))
elif args == ['system', 'status', '--format', 'json']:
    sys.stdout.write(Path('status.json').read_text())
elif args[:1] == ['build']:
    outputs = json.loads(Path('build-outputs.json').read_text())
    for flag, tag in zip(args, args[1:]):
        if flag == '--tag':
            store_image(tag, outputs[tag])
elif args[:3] == ['image', 'load', '--input']:
    with tarfile.open(args[3]) as archive:
        with archive.extractfile('index.json') as index:
            [root] = json.load(index)['manifests']
            name = root.pop('annotations')['org.opencontainers.image.ref.name']
            store_image(name, root)
elif args[:3] == ['image', 'tag', '--']:
    source = next(image['configuration'] for image in image_list()
                  if image['configuration']['name'] == args[3])
    store_image(args[4], source['descriptor'])
else:
    print('unexpected synthetic Apple CLI command: ' + repr(args), file=sys.stderr)
    sys.exit(97)
"""

BUILDX_STUB = """import io
import json
from pathlib import Path
import sys
import tarfile

args = sys.argv[1:]
assert args[:4] == ['buildx', 'bake', '--builder', 'remote'], args
plan = json.loads(Path(args[args.index('--file') + 1]).read_text())
outputs = json.loads(Path('build-outputs.json').read_text())
for target in plan['group']['default']['targets']:
    fields = plan['target'][target]
    [name] = fields['tags']
    [output] = fields['output']
    assert output['type'] == 'oci', output
    root = {**outputs[name], 'annotations': {'org.opencontainers.image.ref.name': name}}
    index = json.dumps({'schemaVersion': 2, 'manifests': [root]}).encode()
    with tarfile.open(output['dest'], 'w') as archive:
        for path, data in [
            ('oci-layout', b'{"imageLayoutVersion":"1.0.0"}'),
            ('index.json', index),
            # The synthetic Apple store already holds the requested root's descendants.
            ('blobs/sha256/' + root['digest'][7:],
             Path('store/content/blobs/sha256', root['digest'][7:]).read_bytes()),
        ]:
            entry = tarfile.TarInfo(path)
            entry.size = len(data)
            archive.addfile(entry, io.BytesIO(data))
"""


def setup_case(workspace, graph, case, host, ca, targets=None):
    store = workspace / "store"
    blobs = store / "content" / "blobs" / "sha256"
    blobs.mkdir(parents=True)
    if targets is None:
        targets = {"app": (REPOSITORY, case.local_root or graph.root)}
    missing = {descriptor["digest"] for descriptor in case.missing}
    images = []
    refs = {}
    for service, (repository, root) in targets.items():
        for descriptor in graph.closure(root):
            key = descriptor["digest"]
            path = blobs / key[7:]
            if key not in missing and not path.exists():
                path.write_bytes(graph.data(descriptor))
                path.chmod(0o400)

        # Apple variants can describe an image even when its layers are missing.
        variants = []
        for descriptor in graph.closure(root):
            if descriptor["mediaType"] not in MANIFEST_TYPES:
                continue
            config, layer = graph.deps(descriptor)
            if not {descriptor["digest"], config["digest"]} & missing:
                variants.append({
                    "platform": descriptor["platform"], "digest": descriptor["digest"],
                    "size": descriptor["size"] + config["size"] + layer["size"],
                    "config": json.loads(graph.data(config)),
                })
        ref = f"{host}/{repository}:{TAG}"
        refs[service] = ref
        images.append({
            "id": root["digest"][7:], "displayReference": ref, "variants": variants,
            "configuration": {"name": ref, "descriptor": root, "creationDate": "1970-01-01T00:00:00Z"},
        })
    (store / "state.json").write_bytes(encode({
        image["configuration"]["name"]: image["configuration"]["descriptor"] for image in images
    }))
    for directory in (blobs, blobs.parent, blobs.parent.parent, store):
        directory.chmod(0o500)
    (workspace / "images.json").write_bytes(encode(images))
    (workspace / "status.json").write_bytes(encode({
        "status": "running",
        "client": {"version": "1.8.0", "build": "fixture", "commit": APPLE_PIN, "appName": "container"},
        "server": {"version": "1.8.0", "build": "fixture", "commit": APPLE_PIN,
                   "appName": "container-apiserver"},
        "host": {"architecture": "arm64", "operatingSystem": "macOS", "cpus": 1},
        "paths": {"appRoot": str(store), "installRoot": str(workspace / "install"),
                  "logRoot": str(workspace / "logs")},
    }))
    (workspace / "apple-calls.jsonl").touch()
    (workspace / "compose.yaml").write_text(
        "services:\n" + "".join(
            f"  {service}:\n    build: .\n    image: '{ref}'\n    platform: {case.requested_platform}\n"
            for service, ref in refs.items()
        )
    )
    home = workspace / "home"
    temp = workspace / "tmp"
    home.mkdir()
    temp.mkdir()
    helper = workspace / "container"
    (workspace / "apple-stub.py").write_text(APPLE_STUB)
    helper.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} apple-stub.py "$@"\n')
    helper.chmod(0o700)
    env = {
        "PATH": str(workspace), "HOME": str(home), "CFFIXED_USER_HOME": str(home),
        "TMPDIR": str(temp), "COMPOSE_DISABLE_ENV_FILE": "1", "NO_PROXY": "127.0.0.1",
        "LC_ALL": "C", "CONTAINER_DEFAULT_PLATFORM": case.requested_platform,
        "DOCKER_DEFAULT_PLATFORM": case.requested_platform, "SSL_CERT_FILE": str(ca),
        "CONTAINER_REGISTRY_HOST": host, "CONTAINER_REGISTRY_USER": transport["FIXTURE_USER"],
        "CONTAINER_REGISTRY_TOKEN": transport["FIXTURE_TOKEN"],
    }
    return helper, refs, env


def run_cli(binary, workspace, env, case, *, services=("app",), parallel=None, observe=None, flags=(),
            command="push"):
    args = [binary, "--file", "compose.yaml", "--progress=json" if case.json_progress else "--progress=plain"]
    if case.insecure_option:
        args += ["--insecure-registry", env["CONTAINER_REGISTRY_HOST"]]
    if parallel is not None:
        args += ["--parallel", str(parallel)]
    args += [command, *flags, *services]
    if case.json_progress:
        args.append("--quiet")
    process = subprocess.Popen(args, cwd=workspace, env=env, stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                               start_new_session=True)
    try:
        if observe is not None:
            observe()
        output, _ = process.communicate(timeout=45)
    except BaseException:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except PermissionError:
            # Darwin can report EPERM for a group containing only its exited leader.
            if process.poll() is None:
                raise
        finally:
            process.wait(timeout=5)
        raise
    finally:
        process.stdout.close()
    return process.returncode, output


def controls(workspace, tls, ca, graph):
    scenarios = cases(graph)
    complete = scenarios[0]
    with serving(Registry(tls, graph, complete)) as registry:
        helper, refs, env = setup_case(workspace, graph, complete, registry.host, ca)
        ref = refs["app"]
        for command in (["image", "inspect", ref], ["image", "list", "--format", "json"]):
            images = subprocess.check_output([helper, *command], cwd=workspace, env=env, timeout=5)
            require(json.loads(images)[0]["configuration"]["descriptor"] == graph.root, "wrong Apple root")
        state = subprocess.check_output([helper, "system", "status", "--format", "json"],
                                        cwd=workspace, env=env, timeout=5)
        store = Path(json.loads(state)["paths"]["appRoot"]) / "content" / "blobs" / "sha256"
        for descriptor in graph.closure(graph.root):
            key = descriptor["digest"]
            require(digest((store / key[7:]).read_bytes()) == key, f"bad local content {key}")

        client = RegistryReader(registry, ca)
        client.verify(graph, graph.prior)
        require(client.publish(graph, graph.root, TAG) == 400, "registry accepted an index without its children")
        for descriptor in graph.closure(graph.root):
            tag = TAG if descriptor == graph.root else None
            require(client.publish(graph, descriptor, tag) == 201, f"fixture publication failed for {descriptor}")
        client.verify(graph, graph.root)
        require(registry.tag_writes == [graph.root["digest"]], "fixture lost the successful tag PUT")

    for case in scenarios:
        if case.reject:
            local = Case(case.name, graph.prior, remote=tuple(graph.closure(graph.root))[:-1],
                         reject=case.reject)
            with serving(Registry(tls, graph, local)) as registry:
                client = RegistryReader(registry, ca)
                kind, _, status = case.reject
                descriptor, tag = (graph.root, TAG) if kind == "tag" else (graph.arm_layer, None)
                require(client.publish(graph, descriptor, tag) == status, f"fixture missed {case.reject}")
                require(registry.rejections == [case.reject] and not registry.tag_writes,
                        f"fixture lost rejection {case.reject}")
                client.verify(graph, graph.prior)


def exercise(binary, workspace, tls, ca, graph, case):
    with serving(Registry(tls, graph, case)) as registry:
        _, refs, env = setup_case(workspace, graph, case, registry.host, ca)
        ref = refs["app"]
        client = RegistryReader(registry, ca)
        remote_keys = {desc["digest"] for desc in (*graph.closure(registry.initial_tag), *case.remote)}
        for missing in case.missing:
            key = missing["digest"]
            status, headers, data = client.request("HEAD", f"{endpoint(missing)}/{key}")
            require(status == (200 if key in remote_keys else 404) and not data,
                    f"wrong initial registry availability for {key}")
            if key in remote_keys:
                require(headers.get("Content-Length") == str(missing["size"]),
                        f"wrong initial content size for {key}")
            require(not (workspace / "store/content/blobs/sha256" / key[7:]).exists(),
                    f"unexpectedly available local content {key}")

        start = len(registry.auth_requests)
        registry.checking_push = True
        code, output = run_cli(binary, workspace, env, case)
        registry.checking_push = False
        apple_calls = [json.loads(line) for line in (workspace / "apple-calls.jsonl").read_text().splitlines()]
        discovery = [["image", "inspect", ref], ["image", "list", "--format", "json"]]
        status = ["system", "status", "--format", "json"]
        try:
            require(any(call in discovery for call in apple_calls) and status in apple_calls
                    and all(call in [*discovery, status] for call in apple_calls),
                    f"unexpected Apple CLI interaction: {apple_calls}")
            require((code == 0 if case.success else code > 0), f"unexpected Compose exit {code}")
            require(bool(registry.token_requests) == case.token_not_found,
                    f"unexpected token route count {registry.token_requests}")
            require(registry.rejections == ([case.reject] if case.reject else []),
                    f"unexpected injected registry errors: {registry.rejections}")
            if case.success or case.reject:
                require(any(authorized for _, _, authorized in registry.auth_requests[start:]),
                        "Compose did not authenticate to the fixture registry")
            if case.no_uploads:
                upload = next(((method, path) for method, path, _ in registry.auth_requests[start:]
                               if method not in ("GET", "HEAD")), None)
                require(upload is None, f"Compose attempted a registry write for an invalid image: {upload}")
            if case.json_progress:
                try:
                    events = [json.loads(line) for line in output.splitlines()]
                except ValueError as error:
                    raise AssertionError("quiet JSON push emitted a non-JSON progress line") from error
                require(all(isinstance(row, dict) for row in events), "JSON progress rows must be objects")
                tag_rows = [(row.get("status"), row.get("text")) for row in events if row.get("id") == ref]
                expected_rows = [("Working", "Pushing"), ("Done", "Pushed")]
                require(tag_rows == expected_rows,
                        f"unexpected progress for {ref}: {tag_rows}")
            expected = case.expected["digest"]
            writes = [expected] if case.success and case.expected != registry.initial_tag else []
            require(registry.tag_writes == writes, f"tag writes {registry.tag_writes}, expected {writes}")
            attempts = [case.reject[1]] if case.reject and case.reject[0] == "tag" else writes
            require(registry.tag_attempts == attempts, f"tag PUTs {registry.tag_attempts}, expected {attempts}")
            for layer in case.skipped_layers:
                require((REPOSITORY, layer) not in registry.blobs,
                        f"Compose uploaded nondistributable layer {layer}")
            client.verify(graph, case.expected, case.skipped_layers)
        except AssertionError as error:
            raise AssertionError(f"{error}\nCompose exit {code}; output: {output.strip()}") from error


def exercise_parallel(binary, workspace, tls, ca, graph):
    targets = {
        service: (f"parallel-{service}", graph.index([graph.image("arm64", f"parallel {service}")]))
        for service in ("a", "b", "c")
    }
    a, b, c = (repository for repository, _ in targets.values())
    case = Case(PARALLEL_CASE, graph.prior)
    with serving(ParallelRegistry(tls, graph, case, (a, b))) as registry:
        _, _, env = setup_case(workspace, graph, case, registry.host, ca, targets)

        def observe():
            deadline = monotonic() + PARALLEL_WAIT
            with registry.changed:
                registry.changed.wait_for(
                    lambda: {a, b} <= registry.waiting or c in registry.active | registry.finished,
                    timeout=PARALLEL_WAIT,
                )
                require(registry.waiting == registry.active == {a, b} and not registry.finished,
                        f"expected a and b to reach their tag gates first; "
                        f"active {sorted(registry.active)}, waiting {sorted(registry.waiting)}, "
                        f"finished {sorted(registry.finished)}")
                registry.blocked.remove(b)
                registry.changed.notify_all()
                registry.changed.wait_for(
                    lambda: c in registry.finished,
                    timeout=max(0, deadline - monotonic()),
                )
                require(registry.waiting == registry.active == {a} and registry.finished == {b, c},
                        f"expected b and c to finish while a was blocked; "
                        f"active {sorted(registry.active)}, waiting {sorted(registry.waiting)}, "
                        f"finished {sorted(registry.finished)}")
                registry.blocked.remove(a)
                registry.changed.notify_all()

        try:
            code, output = run_cli(
                binary, workspace, env, case, services=targets, parallel=2, observe=observe,
            )
            require(code == 0, f"Compose exit {code}; output: {output.strip()}")
            expected = [targets[service][1]["digest"] for service in ("b", "c", "a")]
            with registry.changed:
                require(registry.peak == 2 and not registry.active,
                        f"expected peak two active pushes; peak {registry.peak}, active {sorted(registry.active)}")
                require(sorted(registry.tag_attempts) == sorted(expected) and registry.tag_writes == expected,
                        f"expected tag PUTs {expected}; attempts {registry.tag_attempts}, "
                        f"published {registry.tag_writes}")
            for repository, root in targets.values():
                RegistryReader(registry, ca, repository).verify(graph, root)
        finally:
            with registry.changed:
                registry.stopping = True
                registry.changed.notify_all()


def exercise_missing_alias(binary, workspace, tls, ca, graph):
    case = Case(MISSING_ALIAS_CASE, graph.root)
    for flag in (None, "--ignore-missing"):
        directory = workspace / (flag or "standard")
        directory.mkdir()
        with serving(Registry(tls, graph, case)) as registry:
            _, refs, env = setup_case(directory, graph, case, registry.host, ca)
            missing = f"{registry.host}/missing-alias:release"
            service_only = f"{registry.host}/service-only:release"
            (directory / "compose.yaml").write_text(
                "services:\n"
                f"  app: {{image: '{refs['app']}', build: {{context: ., tags: ['{missing}']}}}}\n"
                f"  external: {{image: '{service_only}'}}\n"
            )
            start = len(registry.auth_requests)
            code, output = run_cli(
                binary, directory, env, case, services=(), parallel=1, flags=(flag,) if flag else (),
            )
            require(code == (0 if flag else 1), f"unexpected Compose exit {code}: {output.strip()}")
            require(registry.tag_writes == [graph.root["digest"]],
                    f"primary image publication was omitted: {output.strip()}")
            require("external Skipped" in output, f"image-only service was not skipped: {output.strip()}")
            require(missing in output, f"missing build alias was not reported: {output.strip()}")
            for _, path, _ in registry.auth_requests[start:]:
                require(path.startswith(API), f"unexpected registry request {path}")
            RegistryReader(registry, ca).verify(graph, graph.root)


def exercise_build_push(binary, workspace, tls, ca, graph):
    case = Case(BUILD_PUSH_CASE, graph.root)
    targets = {
        "app": ("build-app", graph.root),
        "alias": ("build-alias", graph.root),
        "backup": ("build-backup", graph.foreign_root),
        "nameless": ("build-nameless", graph.root),
        "unselected": ("build-unselected", graph.root),
    }
    for builder in ("default", "remote"):
        directory = workspace / builder
        directory.mkdir()
        with serving(Registry(tls, graph, case)) as registry:
            _, refs, env = setup_case(directory, graph, case, registry.host, ca, targets)
            inventory = directory / "images.json"
            backup, unselected = [
                image for image in json.loads(inventory.read_bytes())
                if image["configuration"]["name"] in (refs["backup"], refs["unselected"])
            ]
            backup["configuration"]["descriptor"]["annotations"] = {
                "com.apple.containerization.image.name": refs["app"],
            }
            inventory.write_bytes(encode([backup, unselected]))
            (directory / "build-outputs.json").write_bytes(encode({
                refs["app"]: graph.root,
                refs["alias"]: graph.root,
                "build-push-nameless": graph.root,
                refs["nameless"]: graph.root,
            }))
            (directory / "compose.yaml").write_text(
                "name: build-push\n"
                "services:\n"
                f"  app: {{image: '{refs['app']}', build: {{tags: ['{refs['alias']}']}}}}\n"
                f"  nameless: {{build: {{tags: ['{refs['nameless']}']}}}}\n"
                f"  unselected: {{image: '{refs['unselected']}', build: .}}\n"
            )
            (directory / "Dockerfile").write_text("FROM scratch\n")
            (directory / "buildx-stub.py").write_text(BUILDX_STUB)
            docker = directory / "docker"
            docker.write_text(f'#!/bin/sh\nexec {shlex.quote(sys.executable)} buildx-stub.py "$@"\n')
            docker.chmod(0o700)

            code, output = run_cli(
                binary, directory, env, case, services=("app", "nameless"),
                command="build", flags=("--builder", builder, "--push"),
            )
            require(code == 0, f"{builder} build --push exit {code}: {output.strip()}")
            require(registry.tag_writes == [graph.root["digest"]] * 2,
                    f"{builder} pushed unexpected digests: {registry.tag_writes}")
            repositories = (targets["app"][0], targets["alias"][0])
            for _, path, _ in registry.auth_requests:
                require(path == "/v2/" or any(path.startswith(f"/v2/{repo}/") for repo in repositories),
                        f"{builder} requested an unexpected registry path: {path}")
            for repository in repositories:
                RegistryReader(registry, ca, repository).verify(graph, graph.root)
            calls = [json.loads(line) for line in (directory / "apple-calls.jsonl").read_text().splitlines()]
            require(not any(call[:2] == ["image", "push"] for call in calls),
                    f"{builder} invoked native image push")
            require(not any((directory / "tmp").iterdir()),
                    f"{builder} left build scratch files")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--self-test", action="store_true", help="check the synthetic inputs and registry")
    mode.add_argument("--compose", type=Path, help="path to an already-built Swift Compose executable")
    graph = Graph()
    scenarios = {case.name: case for case in cases(graph)}
    names = (*scenarios, PARALLEL_CASE, MISSING_ALIAS_CASE, BUILD_PUSH_CASE)
    parser.add_argument("--case", choices=names, help="run one Compose case")
    args = parser.parse_args()
    with TemporaryDirectory(prefix="compose-image-push-") as scratch:
        workspace = Path(scratch)
        tls, ca, _ = transport["registry_tls"](workspace)
        if args.self_test:
            controls(workspace, tls, ca, graph)
            print("PASS synthetic Apple CLI, local content, HTTPS registry, digest closure and tag guards")
            return 0

        binary = args.compose.resolve(strict=True)
        if not binary.is_file() or not os.access(binary, os.X_OK):
            parser.error("--compose must identify an executable file")
        binary_digest = hashlib.sha256()
        with binary.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                binary_digest.update(chunk)
        print(f"Compose binary {binary} SHA-256 {binary_digest.hexdigest()}", flush=True)
        failures = 0
        for name in names:
            if args.case and args.case != name:
                continue
            try:
                with TemporaryDirectory(prefix=f"{name}-", dir=workspace) as scenario:
                    if name == PARALLEL_CASE:
                        exercise_parallel(binary, Path(scenario), tls, ca, graph)
                    elif name == MISSING_ALIAS_CASE:
                        exercise_missing_alias(binary, Path(scenario), tls, ca, graph)
                    elif name == BUILD_PUSH_CASE:
                        exercise_build_push(binary, Path(scenario), tls, ca, graph)
                    else:
                        exercise(binary, Path(scenario), tls, ca, graph, scenarios[name])
            except (AssertionError, subprocess.TimeoutExpired) as error:
                print(f"FAIL {name} {error}", flush=True)
                failures += 1
            else:
                print(f"PASS {name}", flush=True)
        return int(failures > 0)


def interrupt(_signum, _frame):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt)
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
