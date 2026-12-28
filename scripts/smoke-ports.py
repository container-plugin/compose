#!/usr/bin/env python3
import contextlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import uuid


def free_triplet():
    for first in range(31000, 49000, 3):
        try:
            with contextlib.ExitStack() as stack:
                for port in range(first, first + 3):
                    probe = stack.enter_context(socket.socket())
                    probe.bind(("127.0.0.1", port))
                return first
        except OSError:
            continue
    raise RuntimeError("The test needs three consecutive free TCP ports")


def service(published, completes=False):
    return {
        "image": "alpine:3.23",
        "command": ["true"] if completes else ["tail", "-f", "/dev/null"],
        "mem_limit": "256m",
        "ports": [f"127.0.0.1:{published}:80"],
    }


def main():
    command = [str(Path(sys.argv[1]).resolve())] if len(sys.argv) > 1 else ["container", "compose"]
    project = "cc-ports-" + uuid.uuid4().hex[:10]
    env = {key: os.environ[key] for key in (
        "HOME", "PATH", "CFFIXED_USER_HOME", "TMPDIR", "CONTAINER_APP_ROOT",
        "CONTAINER_INSTALL_ROOT", "CONTAINER_LOG_ROOT",
    ) if key in os.environ}
    env["COMPOSE_DISABLE_ENV_FILE"] = "1"
    first = free_triplet()
    middle = first + 1
    last = first + 2
    narrow = f"{first}-{middle}"

    with tempfile.TemporaryDirectory(prefix=project) as directory:
        path = Path(directory) / "compose.yaml"

        def compose(*args, reject=False):
            result = subprocess.run(
                [*command, "-p", project, "-f", path, *args],
                env=env, capture_output=True, text=True, timeout=120,
            )
            if reject:
                if result.returncode != 1 or "claimed by both" not in result.stderr:
                    raise RuntimeError(f"Expected a preflight port conflict for {args}: {result.stderr}")
            elif result.returncode:
                raise RuntimeError(f"{args} exited {result.returncode}: {result.stderr}")
            return result.stdout.strip()

        def inspect(name, expected):
            data = subprocess.check_output(["container", "inspect", f"{project}-{name}-1"], env=env)
            record = json.loads(data)[0]
            binding, = record["configuration"]["publishedPorts"]
            if binding["hostPort"] != expected or binding["hostAddress"] != "127.0.0.1":
                raise RuntimeError(f"{name} expected 127.0.0.1:{expected}, got {binding}")
            if name in ("a", "e"):
                endpoint = compose("port", name, "80")
                if endpoint != f"127.0.0.1:{expected}" or record["status"]["state"] != "running":
                    raise RuntimeError(f"{name} is not running on the expected port: {endpoint}")
            elif record["status"]["state"] != "stopped":
                raise RuntimeError(f"Dependency {name} did not complete")
            return record["status"]["startedDate"]

        services = {
            "a": service(f"{first}-{last}"),
            "b": service(middle, True),
            "c": service(narrow, True),
            "d": service(narrow, True),
            "e": service(last),
        }
        services["e"]["depends_on"] = {
            name: {"condition": "service_completed_successfully"} for name in "bcd"
        }
        path.write_text(json.dumps({"services": services}))
        try:
            compose("up", "-d")
            for name, port in zip("abcde", [first, middle, middle, middle, last]):
                inspect(name, port)
            compose("down", "--timeout", "1")

            services = {"b": service(narrow, True), "e": service(first)}
            services["e"]["depends_on"] = {"b": {"condition": "service_completed_successfully"}}
            path.write_text(json.dumps({"services": services}))
            compose("up", "-d")
            started = inspect("e", first)
            inspect("b", middle)
            compose("up", "-d", "--no-recreate")
            if inspect("e", first) != started:
                raise RuntimeError("Repeated up interrupted the running consumer")

            services["b"] = service(first, True)
            path.write_text(json.dumps({"services": services}))
            compose("up", "-d", reject=True)
            if inspect("e", first) != started:
                raise RuntimeError("The conflict interrupted the running consumer")
            compose("up", "-d", "--force-recreate", "--timeout", "1")
            inspect("b", first)
            inspect("e", first)
        finally:
            compose("down", "--remove-orphans", "--timeout", "1")

    print(f"Port allocation, completion, recreation, and conflict checks passed for {project}")


if __name__ == "__main__":
    main()
