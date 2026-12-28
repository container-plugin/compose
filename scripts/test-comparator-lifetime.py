#!/usr/bin/env python3
"""Exercise compose-compare's real Docker version launcher with local helpers."""

from __future__ import annotations

import argparse
import errno
import fcntl
import os
from pathlib import Path
import shlex
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from typing import NamedTuple


SCRIPT = Path(__file__).resolve()
HELPER_FLAG = "--lifetime-helper"
ROLES = ("docker", "child", "grandchild")
HANDSHAKE_TIMEOUT = 8
COMPARATOR_TIMEOUT = 30
TEARDOWN_TIMEOUT = 2
TICK = threading.Event()
interrupt = None


class Case(NamedTuple):
    name: str
    docker_exit: int | None
    cancel: signal.Signals | None = None


CASES = (
    Case("normal", 0),
    Case("normal-repeat", 0),
    Case("nonzero", 37),
    Case("sigint", None, signal.SIGINT),
    Case("sigterm", None, signal.SIGTERM),
    Case("timeout", None),
)


class CheckFailed(Exception):
    pass


def wait_for(predicate, timeout, *, check_interrupt=True):
    deadline = time.monotonic() + timeout
    while True:
        if check_interrupt and interrupt is not None:
            raise KeyboardInterrupt
        if predicate():
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        TICK.wait(min(0.025, remaining))


def locked(path):
    with path.open("rb") as fd:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        return False


def publish(path, value):
    work = path.with_suffix(".writing")
    work.write_text(str(value), encoding="utf-8")
    work.replace(path)


def helper_command(root, role, *args):
    return [sys.executable, "-EB", str(SCRIPT), HELPER_FLAG, str(root), role, *args]


def launch_helper(root, role, *, new_session=False):
    return subprocess.Popen(
        helper_command(root, role),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=new_session,
    )


def fixture(root, role, args):
    lease = root / "lease"
    with (root / f"{role}.lock").open("rb") as fd:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not locked(lease):
            return 125
        publish(root / f"{role}.pid", os.getpid())
        if role == "compose":
            if args != ["version", "--short"]:
                return 125
            print("lifetime probe stopped after Docker version", file=sys.stderr)
            return 38
        if role == "control":
            wait_for(lambda: not locked(lease), COMPARATOR_TIMEOUT + 20)
            return 0
        if role == "grandchild":
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
                listener.bind(("127.0.0.1", 0))
                listener.listen()
                publish(root / "port", listener.getsockname()[1])
                wait_for(lambda: not locked(lease), COMPARATOR_TIMEOUT + 20)
            return 0
        if role == "child":
            worker = launch_helper(root, "grandchild")
            wait_for(lambda: not locked(lease), COMPARATOR_TIMEOUT + 20)
            worker.wait(timeout=TEARDOWN_TIMEOUT)
            return 0

        status, *docker_args = args
        if docker_args != ["compose", "version", "--short"]:
            return 125
        if temp := os.environ.get("TMPDIR"):
            publish(root / "docker-tmpdir", temp)
        child = launch_helper(root, "child")
        wait_for(
            lambda: not locked(lease) or (root / "proceed").exists(),
            COMPARATOR_TIMEOUT + 20,
        )
        if not locked(lease):
            child.wait(timeout=TEARDOWN_TIMEOUT)
            return 125
        if status == "0":
            print("99.0.0", flush=True)
        else:
            print("lifetime probe Docker version failure", file=sys.stderr)
        return int(status)


def write_stub(path, command):
    path.write_text(f'#!/bin/sh\nexec {shlex.join(command)} "$@"\n', encoding="utf-8")
    path.chmod(0o700)


def port_is_bound(port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        try:
            probe.bind(("127.0.0.1", port))
        except OSError as error:
            if error.errno == errno.EADDRINUSE:
                return True
            raise
        return False


def stop(process):
    if process is not None:
        if process.poll() is None:
            process.kill()
        process.wait(timeout=TEARDOWN_TIMEOUT)


def run_case(case, comparator, run_dir):
    root = run_dir / case.name
    scratch = run_dir / "tmp"
    bin_dir = root / "bin"
    bin_dir.mkdir(parents=True)
    (root / "docker-config").mkdir()
    for role in (*ROLES, "control", "compose"):
        (root / f"{role}.lock").touch()
    docker = bin_dir / "docker"
    compose = bin_dir / "compose-test"
    write_stub(docker, helper_command(root, "docker", str(case.docker_exit)))
    write_stub(compose, helper_command(root, "compose"))
    env = {
        "PATH": str(bin_dir),
        "TMPDIR": str(scratch),
        "HOME": str(root),
        "DOCKER_CONFIG": str(root / "docker-config"),
        "COMPOSE_COMPARE_JOBS": "1",
        "LC_ALL": "C",
    }

    def live(roles=ROLES):
        return [role for role in roles if locked(root / f"{role}.lock")]

    def read_port():
        path = root / "port"
        return int(path.read_text(encoding="utf-8")) if path.exists() else None

    process = control = None
    port = None
    errors = []
    try:
        with (root / "lease").open("wb") as keep_helpers_alive:
            fcntl.flock(keep_helpers_alive, fcntl.LOCK_EX)
            control = launch_helper(root, "control", new_session=True)
            with (root / "stdout").open("wb") as out, (root / "stderr").open("wb") as err:
                process = subprocess.Popen(
                    [str(comparator), str(compose)],
                    cwd=root,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    stdout=out,
                    stderr=err,
                    start_new_session=True,
                )
            if not wait_for(
                lambda: process.poll() is not None
                or (read_port() is not None and live() == list(ROLES) and live(("control",))),
                HANDSHAKE_TIMEOUT,
            ) or process.poll() is not None:
                raise CheckFailed(f"version fixture did not become ready (exit {process.poll()})")
            port = read_port()
            if not port_is_bound(port):
                raise CheckFailed("grandchild did not hold its announced listener")
            owned = Path((root / "docker-tmpdir").read_text(encoding="utf-8")).resolve(strict=True)
            if owned.parent != scratch or not owned.is_dir() or list(scratch.iterdir()) != [owned]:
                raise CheckFailed(f"expected a single comparison directory in {scratch}, got {owned}")
            pids = {role: (root / f"{role}.pid").read_text(encoding="utf-8") for role in ROLES}
            print(
                f"{case.name} ready: {pids}, port={port}, "
                f"scratch={owned.name}",
                flush=True,
            )

            if case.cancel is not None:
                process.send_signal(case.cancel)
            elif case.docker_exit is not None:
                (root / "proceed").touch()
            if not wait_for(lambda: process.poll() is not None, COMPARATOR_TIMEOUT):
                raise CheckFailed("comparator never exited")
            stderr = (root / "stderr").read_text(encoding="utf-8", errors="replace")
            reached_compose = (root / "compose.pid").exists()
            expected = 128 + case.cancel if case.cancel else 1
            if process.returncode != expected:
                errors.append(f"expected exit {expected}, got {process.returncode}")
            if reached_compose != (case.docker_exit == 0):
                errors.append("comparator advanced past Docker version at the wrong time")
            if case.docker_exit == 0 and "lifetime probe stopped after Docker version" not in stderr:
                errors.append("comparator did not report the Compose stub failure")
            if case.docker_exit == 37 and "lifetime probe Docker version failure" not in stderr:
                errors.append("comparator did not report the Docker stub failure")
            if case.name == "timeout" and "timed out" not in stderr:
                errors.append("comparator did not report the version timeout as a failure")

            wait_for(lambda: not live() and not port_is_bound(port), TEARDOWN_TIMEOUT)
            survivors = live()
            bound = port_is_bound(port)
            leftovers = sorted(item.name for item in scratch.iterdir())
            control_alive = control.poll() is None and bool(live(("control",)))
            for failed, message in (
                (survivors, f"owned helpers still live: {', '.join(survivors)}"),
                (bound, "owned listener still bound"),
                (leftovers, f"scratch remains: {', '.join(leftovers)}"),
                (not control_alive, "unrelated helper exited"),
            ):
                if failed:
                    errors.append(message)
            print(
                f"{case.name} observed: exit={process.returncode}, "
                f"compose_version={reached_compose}, unrelated_alive={control_alive}, "
                f"live={survivors}, listener_bound={bound}, scratch={leftovers}",
                flush=True,
            )
    except (CheckFailed, OSError, subprocess.SubprocessError) as error:
        errors.append(str(error))
    finally:
        if process is not None:
            wait_for(lambda: process.poll() is not None, TEARDOWN_TIMEOUT, check_interrupt=False)
            stop(process)
        port = port or read_port()
        retired = wait_for(
            lambda: not live((*ROLES, "compose", "control")) and (port is None or not port_is_bound(port)),
            TEARDOWN_TIMEOUT,
            check_interrupt=False,
        )
        stop(control)
        print(f"{case.name} fixture retired: {retired}", flush=True)
        if not retired:
            errors.append("fixture lease release did not retire every helper and the listener")

    for error in errors:
        print(f"{case.name} FAIL: {error}", flush=True)
    return not errors


def note_interrupt(signum, _frame):
    global interrupt
    interrupt = signum


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compose_compare", type=Path)
    parser.add_argument("--work-dir", type=Path, help="parent for the private test directory")
    args = parser.parse_args()
    comparator = args.compose_compare.resolve()
    if not comparator.is_file() or not os.access(comparator, os.X_OK):
        parser.error(f"expected an executable file: {comparator}")
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, note_interrupt)

    results = []
    with tempfile.TemporaryDirectory(prefix="comparator-lifetime-", dir=args.work_dir) as path:
        run_dir = Path(path).resolve()
        scratch = run_dir / "tmp"
        scratch.mkdir()
        for case in CASES:
            results.append(run_case(case, comparator, run_dir))
            if interrupt is not None:
                raise KeyboardInterrupt
            if any(scratch.iterdir()):
                break
    print(f"private run directory retired: {not run_dir.exists()}", flush=True)
    passed = sum(results)
    print(f"{passed}/{len(CASES)} comparator lifetime cases passed", flush=True)
    return int(passed != len(CASES) or run_dir.exists())


if __name__ == "__main__":
    if sys.argv[1:2] == [HELPER_FLAG]:
        root, role, *args = sys.argv[2:]
        sys.exit(fixture(Path(root), role, args))
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(128 + (interrupt or signal.SIGINT))
