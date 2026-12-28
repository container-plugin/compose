#!/usr/bin/env python3
import contextlib
import http.server
import json
import os
from pathlib import Path
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = self.server.body if self.server.body is not None else self.path.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class IPv6Server(http.server.HTTPServer):
    address_family = socket.AF_INET6


@contextlib.contextmanager
def fixture(ip, body):
    server_type = IPv6Server if ":" in ip else http.server.HTTPServer
    with server_type((ip, 0), Handler) as server:
        server.body = body
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server.server_port
        finally:
            server.shutdown()
            thread.join()


def run(args, env, timeout=40, check=True):
    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=timeout)
    if check and result.returncode:
        raise RuntimeError(f"{args[0]} {args[1]} exited {result.returncode}\n{result.stderr}")
    return result


def wait_missing(paths):
    timer = threading.Event()
    deadline = time.monotonic() + 5
    while any(p.exists() for p in paths):
        if time.monotonic() >= deadline:
            raise RuntimeError("provider relay left Unix sockets after its guest stopped")
        timer.wait(0.05)


def relay_sockets(record):
    return {
        Path(m["source"])
        for m in record["configuration"]["mounts"]
        if m["destination"].startswith("/run/compose-relay-")
    }


def model_smoke(command, tr):
    project = f"cc-model-{uuid.uuid4().hex[:10]}"
    with tempfile.TemporaryDirectory(prefix=project + ".", dir="/tmp") as temporary, \
            fixture("127.0.0.1", None) as ipv4, fixture("::1", None) as ipv6:
        folder = Path(temporary).resolve()
        home = folder / "home"
        home.mkdir()
        config = folder / "compose.yaml"
        runner = folder / "docker-model"
        runner.write_text("""#!/bin/sh
set -eu
case "$1" in
    status) printf '{"running":true,"endpoint":"http://model-runner.docker.internal/v1/","endpointHost":"http://localhost:%s/v1/models?fmt=gguf"}\\n' "$PORT" ;;
    ls) echo '[{"tags":["ai/demo"]}]' ;;
    configure) ;;
    *) exit 9 ;;
esac
""")
        runner.chmod(0o700)
        config.write_text("""services:
  app:
    image: alpine:3.22
    mem_limit: 256m
    pull_policy: never
    command: [tail, -f, /dev/null]
    models: [assistant]
  peer:
    image: alpine:3.22
    mem_limit: 256m
    pull_policy: never
    command: [tail, -f, /dev/null]
models:
  assistant:
    model: ai/demo
""")
        env = tr | {"COMPOSE_DISABLE_ENV_FILE": "1", "COMPOSE_MODEL_RUNNER": str(runner),
                    "PORT": str(ipv4), "TMPDIR": str(folder), "CFFIXED_USER_HOME": str(home)}

        def compose(*args, inventory=False, check=True):
            files = [] if inventory else ["-f", str(config)]
            return run([*command, "-p", project, *files, *args], env, timeout=180, check=check)

        def inspect(name):
            return json.loads(run(["container", "inspect", name], tr).stdout)[0]

        def networks(record):
            return {item["network"] for item in record["configuration"]["networks"]}

        def fetch(*args):
            return compose(*args, "sh", "-ec",
                           'test "$ASSISTANT_MODEL" = ai/demo; wget -T 5 -qO- "$ASSISTANT_URL"').stdout

        client = project + "-app-1"
        peer = project + "-peer-1"
        links = set()
        sockets = set()
        try:
            compose("create")
            before = inspect(client)
            difference = networks(before) - networks(inspect(peer))
            assert len(difference) == 1, difference
            relay = next(iter(difference))
            links.add(relay)
            assert run(["container", "inspect", relay], tr, check=False).returncode != 0
            compose("start")
            assert fetch("exec", "-T", "app") == "/v1/models?fmt=gguf"
            first = inspect(relay)
            sockets |= relay_sockets(first)
            assert len(sockets) == 1 and networks(first) == {relay}
            assert not first["configuration"].get("publishedPorts", [])
            assert not relay_sockets(inspect(client))
            assert set(compose("ps", "-q").stdout.splitlines()) == {client, peer}
            compose("up", "-d")
            assert inspect(client)["configuration"]["creationDate"] == before["configuration"]["creationDate"]
            assert relay_sockets(inspect(relay)) == sockets
            print("model runner status selected Mac loopback, preserved the URL and isolated the relay")

            compose("stop", "app", "-t", "1")
            wait_missing(sockets)
            compose("start", "app", inventory=True)
            assert fetch("exec", "-T", "app") == "/v1/models?fmt=gguf"
            sockets |= relay_sockets(inspect(relay))
            del env["COMPOSE_MODEL_RUNNER"]
            env["COMPOSE_MODEL_ENDPOINT"] = f"http://[::1]:{ipv6}/v2/explicit"
            assert compose("restart", "app", check=False).returncode != 0
            compose("up", "-d", "app")
            assert fetch("exec", "-T", "app") == "/v2/explicit"
            links.update(networks(inspect(client)) - networks(inspect(peer)))
            wait_missing(sockets)
            assert fetch("run", "--rm", "-T", "app") == "/v2/explicit"
            print("inventory start, IPv6 endpoint replacement and a one-off model client passed")
        finally:
            compose("down", "-t", "1", "--remove-orphans", inventory=True)
            wait_missing(sockets)
        assert all(not path.parent.exists() for path in sockets)
        assert not any(path.is_socket() for path in folder.rglob("*"))
        for args in (["list", "-a"], ["network", "list"]):
            records = json.loads(run(["container", *args, "--format", "json"], tr).stdout)
            assert not any(r["id"].startswith(project) or r["id"] in links for r in records)
        print("model runner teardown removed its containers, networks and sockets")


def model_completion_smoke(command, tr):
    project = f"cc-finish-{uuid.uuid4().hex[:10]}"
    with tempfile.TemporaryDirectory(prefix=project + ".", dir="/tmp") as temporary, \
            fixture("127.0.0.1", None) as port:
        folder = Path(temporary).resolve()
        home = folder / "home"
        home.mkdir()
        config = folder / "compose.yaml"
        config.write_text("""services:
  retry: &request
    image: alpine:3.22
    mem_limit: 256m
    network_mode: bridge
    pull_policy: never
    models: [assistant]
    command: [sh, -ec, 'wget -T 5 -qO- "$$ASSISTANT_URL"; echo; exit 23']
    restart: "on-failure:1"
  blocked:
    <<: *request
    pre_start:
      - command: [sh, -ec, 'exit 17']
jobs:
  report:
    image: alpine:3.22
    mem_limit: 256m
    network_mode: bridge
    pull_policy: never
    models: [assistant]
    command: [sh, -ec, 'test "$$(wget -T 5 -qO- "$$ASSISTANT_URL")" = /ready; exit 19']
    triggers: {schedule: ["* * * * *"]}
models:
  assistant: {model: ai/demo}
""")
        env = tr | {"COMPOSE_DISABLE_ENV_FILE": "1", "CFFIXED_USER_HOME": str(home),
                    "TMPDIR": str(folder), "COMPOSE_MODEL_ENDPOINT": f"http://127.0.0.1:{port}/ready"}
        links = set()

        def compose(*args, check=True):
            return run([*command, "-p", project, "-f", str(config), *args], env, 180, check)

        def records():
            return {r["id"]: r for r in json.loads(
                run(["container", "list", "-a", "--format", "json"], tr).stdout)}

        def verify_released(name):
            deadline = time.monotonic() + 20
            while True:
                rows = records()
                client = rows[name]
                worker = client["configuration"]["labels"]["com.docker.compose.apple.model-relay"]
                links.add(worker)
                if client["status"]["state"] == "stopped" and worker not in rows:
                    return
                if time.monotonic() >= deadline:
                    raise AssertionError(f"relay remained active after {name} stopped")
                threading.Event().wait(0.2)

        try:
            compose("up", "-d", "retry")
            waited = compose("wait", "retry", check=False)
            assert waited.returncode == 23, (waited.stdout, waited.stderr)
            assert compose("logs", "--no-log-prefix", "retry").stdout.splitlines() == ["/ready"] * 2
            verify_released(project + "-retry-1")
            print("the model relay served both attempts and stopped after the final retry")

            kept = project + "-once"
            task = compose("run", "-d", "-T", "--name", kept, "retry")
            assert task.stdout.strip() == kept, task.stdout
            verify_released(kept)
            assert run(["container", "logs", kept], tr).stdout.strip() == "/ready"
            print("detached model request returned the expected response and released its relay")

            deadline = time.monotonic() + 85
            while True:
                rows = [json.loads(line) for line in compose("ps", "-a", "--format", "json").stdout.splitlines()]
                job = next((row for row in rows if row["Service"] == "report" and row["ExitCode"] == 19), None)
                if job:
                    verify_released(job["Name"])
                    break
                if time.monotonic() >= deadline:
                    raise AssertionError("scheduled model request did not exit with status 19")
                threading.Event().wait(0.5)
            print("the failed scheduled job retained status 19 and released its relay")

            blocked = compose("up", "-d", "blocked", check=False)
            assert blocked.returncode == 17, blocked.stderr
            verify_released(project + "-blocked-1")
            print("a failed init step left no active model relay")
        finally:
            compose("down", "-t", "1", "--remove-orphans")
        assert not any(key.startswith(project) or key in links for key in records())
        nets = json.loads(run(["container", "network", "list", "--format", "json"], tr).stdout)
        assert not any(net["id"] in links for net in nets)
        assert not any(p.is_socket() for p in folder.rglob("*"))


def main():
    command = [str(Path(sys.argv[1]).resolve())] if len(sys.argv) > 1 else ["container", "compose"]
    project = f"cc-relay-{uuid.uuid4().hex[:10]}"
    tr = {key: os.environ[key] for key in (
        "HOME", "PATH", "CFFIXED_USER_HOME", "TMPDIR", "CONTAINER_APP_ROOT",
        "CONTAINER_INSTALL_ROOT", "CONTAINER_LOG_ROOT",
    ) if key in os.environ}
    pinned = "sha256:25a0ee122bb000ec1286aa01f6dd34c8e01fb1a2c730e723398c513093cdc2c8"

    def apple(*args, check=True, timeout=40):
        return run(["container", *args], tr, check=check, timeout=timeout)

    def inspect(name):
        return json.loads(apple("inspect", name).stdout)[0]

    for name in ("alpine:3.22", "busybox:1.37.0"):
        if apple("image", "inspect", name, check=False).returncode:
            apple("image", "pull", name, timeout=180)

    model_smoke(command, tr)
    model_completion_smoke(command, tr)

    with tempfile.TemporaryDirectory(prefix=project + ".", dir="/tmp") as temporary:
        folder = Path(temporary).resolve()
        home = folder / "home"
        home.mkdir()
        provider = folder / "provider"
        config = folder / "compose.yaml"
        port = folder / "port"
        upstream = project + "-upstream"
        relay = project + "-server-1"
        client = project + "-client-1"
        env = tr | {"COMPOSE_DISABLE_ENV_FILE": "1", "COMPOSE_PROVIDER_EXECUTABLES":
                    json.dumps({"fixture": str(provider)}), "PORT_FILE": str(port),
                    "CFFIXED_USER_HOME": str(home), "TMPDIR": str(folder),
                    "UPSTREAM": upstream}

        def compose(*args, check=True, inventory=False):
            files = [] if inventory else ["-f", str(config)]
            return run([*command, "-p", project, *files, *args], env, timeout=180, check=check)

        provider.write_text(r"""#!/bin/sh
set -eu
if [ "$2" = metadata ]; then echo '{"up":{},"down":{},"stop":{}}'; exit 0; fi
if [ "$3" = down ]; then
    if container inspect "$UPSTREAM" >/dev/null 2>&1; then container delete -f "$UPSTREAM" >&2; fi
    exit 0
fi
[ "$3" = up ] || exit 0
printf '%s\n' '{"type":"get-relay-info"}'
IFS= read -r reply
network=$(printf '%s\n' "$reply" | jq -er '.networks[0].name')
if ! container inspect "$UPSTREAM" >/dev/null 2>&1; then
    container run -d --name "$UPSTREAM" --network "$network" --memory 256M busybox:1.37.0 \
        sh -ec 'mkdir /www; echo guest-side-fixture >/www/index.html; exec busybox httpd -f -h /www -p 8090' >&2
fi
address=$(container inspect "$UPSTREAM" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
. "$PORT_FILE"
printf '{"type":"publish-endpoint","message":"8080=127.0.0.1:%s"}\n' "$v4"
printf '{"type":"publish-endpoint","message":"8081=[::1]:%s"}\n' "$v6"
printf '{"type":"publish-endpoint","message":"8082=%s:8090"}\n' "$address"
printf '{"type":"publish-endpoint","message":"8083=[::ffff:127.0.0.1]:%s"}\n' "$v4"
printf '{"type":"publish-endpoint","message":"8084=localhost.:%s"}\n' "$v6"
""")
        provider.chmod(0o700)
        config.write_text("""services:
  server:
    provider: {type: fixture}
  client:
    image: alpine:3.22
    pull_policy: never
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    depends_on: [server]
networks:
  default:
    internal: true
""")
        sockets = set()
        with fixture("127.0.0.1", b"loopback-v4\n") as p4, \
                fixture("::1", b"loopback-v6\n") as p6, \
                fixture("127.0.0.1", b"changed-v4\n") as changed:
            port.write_text(f"v4={p4}\nv6={p6}\n")
            try:
                up = compose("up", "-d", "client")
                assert up.stdout == "", up.stdout
                before = inspect(relay)
                sockets |= relay_sockets(before)
                assert len(sockets) == 4
                assert all(path.resolve(strict=True).is_relative_to(folder) for path in sockets), sockets
                assert all(stat.S_IMODE(path.stat().st_mode) == 0o600 for path in sockets)
                assert all(stat.S_IMODE(path.parent.stat().st_mode) == 0o700 for path in sockets)
                assert not before["configuration"].get("publishedPorts", [])
                assert before["configuration"]["image"]["descriptor"]["digest"] == pinned
                labels = before["configuration"]["labels"]
                worker = "com.docker.compose.apple.relay-worker"
                assert len(labels[worker]) == 64
                assert not relay_sockets(inspect(client))

                def expect(port_number, body):
                    result = compose("exec", "-T", "client", "wget", "-T", "5", "-qO-",
                                     f"http://server:{port_number}/", check=False)
                    if result.returncode:
                        detail = apple("logs", relay, check=False)
                        raise RuntimeError(f"route {port_number} failed\n{result.stderr}\n{detail.stdout}{detail.stderr}")
                    assert result.stdout == body + "\n", result.stdout

                for port_number, body in ((8080, "loopback-v4"), (8081, "loopback-v6"),
                                          (8082, "guest-side-fixture"), (8083, "loopback-v4"),
                                          (8084, "loopback-v6")):
                    expect(port_number, body)
                print("guest reached private IPv4, IPv6, mapped IPv4, localhost fallback and guest upstream")

                retry = compose("up", "-d", "client")
                assert retry.stdout == ""
                retained = inspect(relay)
                assert retained["configuration"]["creationDate"] == before["configuration"]["creationDate"]
                assert retained["configuration"]["labels"][worker] == labels[worker]
                assert relay_sockets(retained) == sockets
                print("up retry retained the guest, worker and socket paths")

                compose("stop", "server", "-t", "1")
                wait_missing(sockets)
                blocked = max(sockets)
                marker = b"unowned relay path\n"
                blocked.write_bytes(marker)
                try:
                    refused = compose("start", "server", check=False)
                    assert refused.returncode != 0, refused.stdout
                    assert blocked.read_bytes() == marker
                    assert not any(path.exists() for path in sockets - {blocked})
                finally:
                    if blocked.is_file():
                        blocked.unlink()
                restarted = compose("start", "server")
                assert restarted.stdout == ""
                expect(8080, "loopback-v4")
                print("stop released the sockets and start restored the exact routes")

                port.write_text(f"v4={changed}\nv6={p6}\n")
                compose("up", "-d", "client")
                after = inspect(relay)
                assert after["configuration"]["labels"][worker] != labels[worker]
                assert sockets.isdisjoint(relay_sockets(after))
                wait_missing(sockets)
                sockets |= relay_sockets(after)
                expect(8080, "changed-v4")
                expect(8082, "guest-side-fixture")
                print("changed endpoint replaced its worker and preserved the mixed guest route")
            finally:
                down = compose("down", "-t", "1", inventory=True, check=False)
                if down.returncode:
                    print(down.stderr)
                    for name in (client, relay, upstream):
                        if apple("inspect", name, check=False).returncode == 0:
                            apple("delete", "-f", name)
                    for network in json.loads(apple("network", "list", "--format", "json").stdout):
                        if network["configuration"].get("labels", {}).get("com.docker.compose.project") == project:
                            apple("network", "delete", network["id"])
                    raise RuntimeError("inventory teardown failed")
                wait_missing(sockets)
                assert all(not path.parent.exists() for path in sockets)

        assert all(not r["id"].startswith(project)
                   for r in json.loads(apple("list", "-a", "--format", "json").stdout))
        assert all(r["configuration"].get("labels", {}).get("com.docker.compose.project") != project
                   for r in json.loads(apple("network", "list", "--format", "json").stdout))
        print("inventory down released all worker sockets, containers and networks")


if __name__ == "__main__":
    main()
