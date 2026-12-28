import contextlib
import ctypes
import errno
import os
from pathlib import Path
import select
import signal
import struct
import subprocess
import sys
import tempfile
import time


PROC_RUID_ONLY = 5
PROC_PIDUNIQIDENTIFIERINFO = 17
# The PID version field of Darwin's proc_uniqidentifierinfo.
PID_VERSION = struct.Struct("=32xI20x")
if sys.platform != "darwin":
    sys.exit("Fixture cleanup requires macOS")
libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
try:
    signal_token = libproc.proc_signal_with_audittoken
except AttributeError:
    sys.exit("Fixture cleanup requires libproc.proc_signal_with_audittoken")
libproc.proc_pidinfo.argtypes = (
    ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int,
)
cancelled = False


def cancel(*_):
    global cancelled
    cancelled = True


def user_pids():
    uid = os.getuid()
    size = libproc.proc_listpids(PROC_RUID_ONLY, uid, None, 0)
    while size > 0:
        buffer = (ctypes.c_int * (size // ctypes.sizeof(ctypes.c_int)))()
        count = libproc.proc_listpids(PROC_RUID_ONLY, uid, buffer, size)
        if 0 < count < size:
            return set(buffer[:count // ctypes.sizeof(ctypes.c_int)])
        if count <= 0:
            break
        size *= 2
    error = ctypes.get_errno()
    raise OSError(error, f"Cannot list fixture process candidates: {os.strerror(error)}")


def in_session(pid, sid):
    try:
        return pid > 0 and os.getsid(pid) == sid
    except ProcessLookupError:
        return False


def kill_member(pid, sid):
    identity = ctypes.create_string_buffer(PID_VERSION.size)
    count = libproc.proc_pidinfo(
        pid, PROC_PIDUNIQIDENTIFIERINFO, 0, identity, len(identity),
    )
    if (not count and ctypes.get_errno() == errno.ESRCH) or not in_session(pid, sid):
        return
    if count != len(identity):
        raise RuntimeError(f"Cannot identify fixture process {pid}")
    version, = PID_VERSION.unpack(identity)
    # Darwin's audit token makes the kernel reject a PID reused after discovery.
    token = (ctypes.c_uint32 * 8)(0, 0, 0, 0, 0, pid, 0, version)
    error = signal_token(ctypes.byref(token), signal.SIGKILL)
    if error not in (0, errno.ESRCH):
        raise OSError(error, f"Cannot stop fixture process {pid}: {os.strerror(error)}")


def clean_session(leader, events):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        pids = user_pids()
        members = [pid for pid in pids if in_session(pid, leader)]
        for pid in members:
            kill_member(pid, leader)
        if not members and not any(in_session(pid, leader) for pid in user_pids()):
            return
        events.control(None, 1, 0.02)
    raise RuntimeError(f"Fixture session {leader} still has live processes")


def run_swift(command, **options):
    if cancelled:
        return 1
    with contextlib.closing(select.kqueue()) as events:
        try:
            swift = subprocess.Popen(command, start_new_session=True, **options)
        except (FileNotFoundError, PermissionError) as error:
            print(error, file=sys.stderr)
            return 127 if isinstance(error, FileNotFoundError) else 126
        leader_exited = False
        try:
            try:
                events.control([select.kevent(
                    swift.pid, filter=select.KQ_FILTER_PROC,
                    flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                    fflags=select.KQ_NOTE_EXIT,
                )], 0, 0)
            except ProcessLookupError:
                leader_exited = True
            while not leader_exited and not cancelled:
                leader_exited = bool(events.control(None, 1, 0.05))
        finally:
            # Keep the leader PID reserved through cleanup, even after Swift exits.
            if not leader_exited:
                with contextlib.suppress(ProcessLookupError):
                    os.kill(swift.pid, signal.SIGKILL)
            clean_session(swift.pid, events)
        status = swift.wait()
        if cancelled:
            return 1
        return status if status >= 0 else 128 - status


def inventory(products, output):
    with output.open("wb") as stream:
        subprocess.run(
            ["find", "-H", "-s", products, "(", "-type", "f", "-o", "-type", "l", ")",
             "-exec", "stat", "-f", "%N %HT %z %Y", "{}", "+"], stdout=stream, check=True,
        )


def verify(swift, test_filter, root):
    lookup_scratch = root / "lookup"
    lookup_scratch.mkdir()
    lookup = root / "products"
    with lookup.open("wb") as output:
        status = run_swift(
            [swift, "build", "--show-bin-path"],
            env=dict(os.environ, TMPDIR=str(lookup_scratch)), stdout=output,
        )
    if status:
        return status
    products = os.fsdecode(lookup.read_bytes().rstrip(b"\n"))
    if not products or not os.access(Path(products) / "compose", os.X_OK):
        return 1
    before, after, results = (root / name for name in ("before", "after", "results"))
    inventory(products, before)
    if before.stat().st_size == 0:
        return 1

    for run in range(1, 4):
        scratch = root / f"run-{run}"
        scratch.mkdir()
        with results.open("wb") as output:
            status = run_swift(
                [swift, "test", "--skip-build", "--filter", test_filter],
                env=dict(os.environ, TMPDIR=str(scratch)),
                stdout=output, stderr=subprocess.STDOUT,
            )
        if status:
            sys.stderr.buffer.write(results.read_bytes())
            return 1
        for suite in test_filter.split("|"):
            if subprocess.run(["grep", "-q", f"{suite}.*passed", results]).returncode:
                sys.stderr.buffer.write(results.read_bytes())
                print(f"Missing {suite} fixture cleanup test", file=sys.stderr)
                return 1

        # SwiftPM leaves empty lock files and directory markers in TMPDIR.
        for depth, kind, name in (
            ("2", "f", ".keep-directory"),
            ("1", "d", "TemporaryDirectory.*"),
            ("1", "f", "*.lock"),
        ):
            subprocess.run([
                "find", scratch, "-mindepth", depth, "-maxdepth", depth,
                "-type", kind, "-name", name, "-empty", "-delete",
            ], check=True)
        try:
            scratch.rmdir()
        except OSError:
            subprocess.run(["find", scratch, "-print"], stdout=sys.stderr, check=True)
            return 1
        inventory(products, after)
        subprocess.run(["diff", "-u", before, after], check=True)
        print(f"Fixture cleanup run {run} passed with empty scratch and unchanged build products")
    return int(cancelled)


def main():
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, cancel)
    try:
        with tempfile.TemporaryDirectory(
            prefix="compose-fixtures.", dir=os.environ.get("TMPDIR") or "/tmp",
        ) as root:
            return verify(*sys.argv[1:], Path(root))
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
