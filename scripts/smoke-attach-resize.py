import fcntl
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import tempfile
import termios
from time import monotonic
from uuid import uuid4

if not __debug__:
    raise SystemExit("Run this check without Python optimization")

PROJECT = r"""
services:
  app:
    image: alpine:3.22
    network_mode: none
    tty: true
    stdin_open: true
    command:
      - sh
      - -ec
      - |
        trap 'printf "guest-redraw\n"' WINCH
        while :; do
          if IFS= read -r request && [ "$$request" = probe ]; then
            printf 'guest-size %s\n' "$$(stty size)"
          fi
        done
"""


def resize(fd, height, width):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", height, width, 0, 0))


def expect_line(fd, expected, probe=None):
    deadline = monotonic() + 8
    next_probe = 0
    pending = b""
    while (now := monotonic()) < deadline:
        if probe is not None and now >= next_probe:
            try:
                os.write(fd, probe)
            except BlockingIOError:
                pass
            next_probe = now + 0.2
        wait = (min(deadline, next_probe) if probe is not None else deadline) - now
        if not select.select([fd], [], [], wait)[0]:
            continue
        pending += os.read(fd, 4096)
        lines = pending.replace(b"\r", b"").split(b"\n")
        if expected in lines[:-1]:
            return
        pending = lines[-1]
    raise AssertionError(f"guest did not output {expected!r}")


def expect_size(fd, height, width):
    expect_line(fd, f"guest-size {height} {width}".encode(), probe=b"probe\n")


def kill_owned(child):
    if child.poll() is None:
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        child.wait(timeout=5)


def compose(command, *arguments, stdin=subprocess.DEVNULL):
    with subprocess.Popen(
        [*command, *arguments], stdin=stdin, stdout=subprocess.PIPE,
        start_new_session=True,
    ) as child:
        try:
            output = child.communicate(timeout=30)[0]
        finally:
            kill_owned(child)
        if child.returncode:
            raise subprocess.CalledProcessError(child.returncode, child.args, output=output)
        return output


def guest_size(command, replica):
    return compose(command, "exec", "--index", str(replica), "-T", "app",
                   "stty", "-F", "/proc/1/fd/0", "size").strip()


def attach(command, replica, sizes, redraw=False):
    master, slave = pty.openpty()
    child = None
    try:
        os.set_blocking(master, False)
        modes = termios.ICANON | termios.ECHO | termios.ISIG
        initial = termios.tcgetattr(slave)[3] & modes
        resize(master, *sizes[0])
        child = subprocess.Popen(
            [*command, "attach", "--index", str(replica), "--detach-keys=~",
             "--sig-proxy=false", "app"],
            stdin=slave, stdout=slave, start_new_session=True,
        )
        if redraw:
            expect_line(master, b"guest-redraw")
        expect_size(master, *sizes[0])
        for dimensions in sizes[1:]:
            resize(master, *dimensions)
            os.kill(child.pid, signal.SIGWINCH)
            expect_size(master, *dimensions)
        os.write(master, b"~")
        # Darwin can wait for pending PTY output before allowing the client to exit.
        deadline = monotonic() + 8
        while child.poll() is None and monotonic() < deadline:
            if select.select([master], [], [], 0.1)[0] and not os.read(master, 4096):
                break
        assert child.wait(timeout=1) == 0, "attach did not detach cleanly"
        actual = termios.tcgetattr(slave)[3] & modes
        assert actual == initial, "attach did not restore the host PTY"
    finally:
        os.close(master)
        os.close(slave)
        if child is not None:
            kill_owned(child)


def interrupt(number, _frame):
    raise SystemExit(128 + number)


def main():
    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, interrupt)

    for key in (
        "COMPOSE_FILE", "COMPOSE_ENV_FILES", "COMPOSE_PROFILES", "COMPOSE_PROJECT_NAME",
        "COMPOSE_REMOVE_ORPHANS",
    ):
        os.environ.pop(key, None)
    os.environ["COMPOSE_DISABLE_ENV_FILE"] = "1"

    project = f"cc-attach-size-{uuid4().hex[:12]}"
    with tempfile.TemporaryDirectory() as work:
        path = Path(work) / "compose.yaml"
        path.write_text(PROJECT)
        command = ["container", "compose", "-p", project, "-f", str(path)]
        try:
            compose(command, "up", "-d", "--scale", "app=2")
            peer = guest_size(command, 1)
            attach(command, 2, [(31, 97), (48, 123), (19, 71)])
            assert guest_size(command, 2) == b"19 71"
            assert guest_size(command, 1) == peer, "attach resized its sibling"
            attach(command, 2, [(19, 71), (27, 103), (53, 132)], redraw=True)
            assert guest_size(command, 2) == b"53 132"
            assert guest_size(command, 1) == peer, "reattach resized its sibling"
        finally:
            compose(command, "down", "-t", "1")

        try:
            master, slave = pty.openpty()
            try:
                compose(command, "run", "-d", "--tty", "app", stdin=slave)
            finally:
                os.close(slave)
                os.close(master)
            attach(command, 0, [(28, 91), (39, 115)])
            assert guest_size(command, 0) == b"39 115"
            attach(command, 0, [(39, 115), (33, 89)], redraw=True)
            assert guest_size(command, 0) == b"33 89"
        finally:
            compose(command, "down", "--remove-orphans", "-t", "1")
    print(f"Native attach resized the selected replica and detached run in {project}")


if __name__ == "__main__":
    main()
