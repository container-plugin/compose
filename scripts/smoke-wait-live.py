from contextlib import contextmanager, suppress
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
from threading import Event
from time import monotonic
from uuid import uuid4


PROJECT = """
services:
  app:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    volumes: [./gate:/gate]
    command:
      - sh
      - -ec
      - |
        test -p /tmp/tick || mkfifo /tmp/tick
        exec 3<>/tmp/tick
        : >/gate/ready
        for attempt in $$(seq 90); do
          if [ -s /gate/release ]; then
            echo native-exit-marker
            exit "$$(cat /gate/release)"
          fi
          if read -r -t 1 tick <&3; then echo "$$tick"; fi
        done
        exit 125
  history:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: [sh, -ec, 'exit 23']
  witness:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    depends_on: [app]
  consumer:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    depends_on:
      app: {condition: service_completed_successfully}
"""

TICK = Event()


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def until(check, timeout):
    deadline = monotonic() + timeout
    while not (result := check()):
        remaining = deadline - monotonic()
        if remaining <= 0:
            return None
        TICK.wait(min(remaining, 0.05))
    return result


@contextmanager
def launch(args):
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        child = subprocess.Popen(
            args, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
            start_new_session=True,
        )
        try:
            yield child, stdout, stderr
        finally:
            if child.poll() is None:
                with suppress(ProcessLookupError):
                    os.killpg(child.pid, signal.SIGKILL)
                child.wait(timeout=5)


def finish(job, timeout):
    child, stdout, stderr = job
    code = child.wait(timeout=timeout)
    stdout.seek(0)
    stderr.seek(0)
    return code, stdout.read().decode(errors="replace"), stderr.read().decode(errors="replace")


def call(*args, expected=0, timeout=15):
    with launch(args) as job:
        code, stdout, stderr = finish(job, timeout)
        require(code == expected, f"{args!r} returned {code}, expected {expected}\n{stdout}{stderr}")
        return stdout


def interrupt(number, _frame):
    raise SystemExit(128 + number)


def verify(compose, inventory, project, gate):
    app = f"{project}-app-1"
    history = f"{project}-history-1"
    create = "create", "--pull", "never"
    call(*compose, *create, "app", "history", timeout=45)
    created = inventory()
    require(set(created) == {app, history}, f"Unexpected project inventory: {created}")
    for container, status in created.items():
        require(status["state"] == "stopped" and status.get("startedDate") is None,
                f"{container} was started by compose create: {status}")

    call("container", "start", "--attach", history, expected=23, timeout=30)
    require(until(lambda: inventory()[history]["state"] == "stopped", 10),
            f"{history} never stopped")
    output = call(*compose, "wait", "history")
    require(output.strip() == f'container "{history}" stopped', output)
    summary = json.loads(call(*compose, "ps", "--all", "--format", "json", "history"))
    require(summary["State"] == "exited" and summary["ExitCode"] is None, str(summary))
    print("Already stopped guest reports unknown exit status", flush=True)

    call("container", "start", app, timeout=30)
    require(until((gate / "ready").is_file, 15), f"{app} never reached its exit gate")
    start = inventory()[app]
    require(start["state"] == "running" and start.get("startedDate"), str(start))
    release = gate / "release"

    def check_gate(child, command="wait"):
        try:
            child.wait(timeout=1.5)
        except subprocess.TimeoutExpired:
            pass
        else:
            raise RuntimeError(f"compose {command} exited before the guest was released")
        require(inventory()[app] == start and not release.exists(),
                f"{app} no longer holds at its exit gate")
        require(child.poll() is None, f"compose {command} exited while the guest was running")

    def no_live_group_members(group):
        rows = call("/bin/ps", "-axo", "pgid=,stat=", timeout=3).splitlines()
        return all(int(pgid) != group or state.startswith("Z")
                   for pgid, state in (row.split() for row in rows))

    with launch([*compose, "wait", "--down-project", "app"]) as job:
        child = job[0]
        check_gate(child)
        os.kill(child.pid, signal.SIGINT)
        code, stdout, stderr = finish(job, 5)
        require(code in (130, -signal.SIGINT),
                f"compose wait cancellation returned {code}\n{stdout}{stderr}")
        require(until(lambda: no_live_group_members(child.pid), 3),
                "Cancelled compose wait left a live process in its process group")
    require(inventory()[app] == start and not release.exists(),
            "Cancelling compose wait changed the running guest")
    call("container", "exec", app, "test", "-p", "/tmp/tick")
    print(f"SIGINT cancelled compose wait with status {code}; the same guest is running", flush=True)

    for number in (signal.SIGINT, signal.SIGTERM):
        with launch([*compose, "attach", "--no-stdin", "--sig-proxy=false", "app"]) as job:
            child, output, _ = job
            marker = number.name

            def attached():
                require(child.poll() is None, "Attach ended before guest output")
                call("container", "exec", app, "sh", "-c", f"echo {marker} >/tmp/tick", timeout=3)
                return marker.encode() in os.pread(output.fileno(), 65536, 0)

            require(until(attached, 10), f"No live output from {app}")
            child.send_signal(number)
            code, stdout, stderr = finish(job, 5)
            require(code == 128 + number, f"{marker} returned {code}\n{stdout}{stderr}")
            require(inventory()[app] == start, f"{marker} changed the attached guest")
            print(f"{marker} cancelled attach with status {code}; the same guest is running", flush=True)

    with launch([*compose, "wait", "app"]) as job:
        check_gate(job[0])
        release.write_text("37\n")
        code, stdout, stderr = finish(job, 15)
        require(code == 37 and stdout.strip() == f'container "{app}" exited with status code 37',
                f"compose wait returned {code}, expected the live exit status 37\n{stdout}{stderr}")
    require(until(lambda: inventory()[app]["state"] == "stopped", 10), f"{app} never stopped")
    summary = json.loads(call(*compose, "ps", "--all", "--format", "json", "app"))
    require(summary["State"] == "exited" and summary["ExitCode"] == 37, str(summary))
    output = call(*compose, "wait", "app", expected=37)
    require(output.strip() == f'container "{app}" exited with status code 37', output)
    print("A fresh ps and wait recovered the exit status 37", flush=True)

    (gate / "ready").unlink()
    release.unlink()
    call("container", "start", app, timeout=30)
    require(until((gate / "ready").is_file, 15), f"{app} never reached its exit gate")
    start = inventory()[app]
    with launch([*compose, "attach", "--no-stdin", "--sig-proxy=false", "app"]) as attached:
        check_gate(attached[0], "attach")
        release.write_text("43\n")
        code, stdout, stderr = finish(attached, 15)
        require(code == 43 and "native-exit-marker" in stdout,
                f"compose attach returned {code}, expected guest output and status 43\n{stdout}{stderr}")
    require(until(lambda: inventory()[app]["state"] == "stopped", 10), f"{app} never stopped")
    summary = json.loads(call(*compose, "ps", "--all", "--format", "json", "app"))
    require(summary["State"] == "exited" and summary["ExitCode"] is None, str(summary))
    output = call(*compose, "wait", "app")
    require(output.strip() == f'container "{app}" stopped', output)
    print("Attach returned 43 on the restarted guest. Later commands ignored the previous exit",
          flush=True)


def verify_live_consumers(compose, inventory, project, gate):
    app = f"{project}-app-1"
    witness = f"{project}-witness-1"
    consumer = f"{project}-consumer-1"
    ready = gate / "ready"
    release = gate / "release"

    def start_app():
        ready.unlink()
        release.unlink()
        call("container", "start", app, timeout=30)
        require(until(ready.is_file, 15), f"{app} never reached its exit gate")
        status = inventory()[app]
        require(status["state"] == "running" and status.get("startedDate"), str(status))
        return status

    for flags, expected in (
        (["--exit-code-from", "app"], 37),
        (["--abort-on-container-failure"], 43),
        (["--abort-on-container-exit"], 47),
    ):
        initial = start_app()
        foreground = [*compose, "up", "--no-recreate", *flags,
                      "--no-attach", "app", "--no-attach", "witness", "witness"]
        with launch(foreground) as job:
            require(until(lambda: inventory().get(witness, {}).get("state") == "running", 20),
                    f"{witness} never started")
            require(job[0].poll() is None and inventory()[app] == initial,
                    "Foreground up did not reuse the independent start")
            release.write_text(f"{expected}\n")
            code, stdout, stderr = finish(job, 15)
            require(code == expected,
                    f"up {flags[0]} returned {code}, expected {expected}\n{stdout}{stderr}")
            require(until(lambda: inventory()[witness]["state"] == "stopped", 10),
                    "Foreground up did not stop the witness service")
        print(f"Foreground up {flags[0]} returned {code} and stopped the witness", flush=True)

    call(*compose, "create", "--no-recreate", "consumer", timeout=30)
    plain = list(compose)
    plain[plain.index("--progress") + 1] = "plain"
    for dependency_exit, final_wait in ((53, False), (0, False), (0, True)):
        if final_wait:
            call(*compose, "stop", "-t", "1", "consumer")
        previous = inventory()[consumer]
        require(previous["state"] == "stopped", str(previous))
        if not final_wait:
            require(previous.get("startedDate") is None, str(previous))
        initial = start_app()
        targets = ["--wait", "app", "consumer"] if final_wait else ["consumer"]
        with launch([*plain, "start", "--wait-timeout", "20", *targets]) as job:
            require(until(lambda: f"{app} Waiting".encode() in os.pread(
                job[2].fileno(), 65536, 0), 12), "Compose never waited for the live dependency")
            snapshot = inventory()
            require(job[0].poll() is None and snapshot[app] == initial
                    and snapshot[consumer] == previous,
                    f"The consumer stopped waiting before the dependency was released: {snapshot}")
            release.write_text(f"{dependency_exit}\n")
            code, stdout, stderr = finish(job, 15)
            if dependency_exit:
                require(code != 0 and f"exit {dependency_exit}" in stderr
                        and inventory()[consumer] == snapshot[consumer],
                        f"start did not report the dependency's failure\n{stdout}{stderr}")
            else:
                require(code == 0 and inventory()[consumer]["state"] == "running",
                        f"start rejected the dependency's successful exit\n{stdout}{stderr}")
                if final_wait:
                    require(stderr.count(f"{app} Waiting") == 2,
                            f"Expected a second readiness check for {app}\n{stderr}")
                    status = json.loads(call(*compose, "ps", "--all", "--format", "json", "app"))
                    require(status["State"] == "exited" and status["ExitCode"] is None, str(status))
    print("The live dependency blocked its consumer on exit 53 and released it on exit 0", flush=True)
    print("start --wait verified the same completion without recording historical status", flush=True)


def main():
    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, interrupt)
    for key in list(os.environ):
        if key.startswith("COMPOSE_"):
            del os.environ[key]
    os.environ["COMPOSE_DISABLE_ENV_FILE"] = "1"

    project = f"cc-wait-live-{uuid4().hex}"

    def inventory():
        items = json.loads(call(
            "container", "list", "--all", "--format", "json",
            "--label", f"com.docker.compose.project={project}",
        ))
        return {item["id"]: item["status"] for item in items}

    with tempfile.TemporaryDirectory(prefix="compose-wait-live-") as work:
        root = Path(work).resolve()
        gate = root / "gate"
        gate.mkdir()
        manifest = root / "compose.yaml"
        manifest.write_text(PROJECT)
        compose = ["container", "compose", "--ansi", "never", "--progress", "quiet",
                   "-p", project, "-f", str(manifest)]
        require(not inventory(), f"Project already exists: {project}")
        print(f"Native compose wait check for {project}", flush=True)
        try:
            verify(compose, inventory, project, gate)
            verify_live_consumers(compose, inventory, project, gate)
        finally:
            call(*compose, "down", "-t", "1", timeout=30)
            require(not inventory(), f"Cleanup left containers in {project}")
        print(f"Removed {project} and verified empty inventory", flush=True)


if __name__ == "__main__":
    main()
