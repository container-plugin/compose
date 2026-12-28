#!/bin/sh
set -eu

binary=${1:-}
work=$(mktemp -d)
project="cc-observe-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
export COMPOSE_DISABLE_ENV_FILE=1
compose() {
    if [ -n "$binary" ]; then
        "$binary" -p "$project" -f "$work/compose.yaml" "$@"
    else
        container compose -p "$project" -f "$work/compose.yaml" "$@"
    fi
}
cleanup() {
    compose down --remove-orphans -t 2 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat >"$work/compose.yaml" <<'YAML'
services:
  batch:
    image: alpine:3.22
    network_mode: none
    command: [sh, -ec, 'echo first; echo second; exit 37']
  worker:
    image: alpine:3.22
    network_mode: none
    stdin_open: true
    command:
      - sh
      - -ec
      - |
        echo ready
        while read -r x; do
          echo "reply=$$x"
          if [ "$$x" = end ]; then echo diagnostic >&2; exit 43; fi
        done
  terminal:
    image: alpine:3.22
    network_mode: none
    stdin_open: true
    tty: true
    command:
      - sh
      - -ec
      - |
        test -t 0
        echo ready
        while read -r value; do
          echo "read=$$value"
          if [ "$$value" = world ]; then exit 47; fi
        done
YAML
compose up -d batch
result=0
compose wait batch || result=$?
test "$result" = 37
compose ps -a --format json batch | jq -e '.ExitCode == 37' >/dev/null
test "$(compose logs --no-log-prefix --tail 1 batch)" = second
test -z "$(compose logs --until 1h batch)"
test -z "$(compose logs --tail 0 batch)"
compose logs -t --since 1m --no-log-prefix batch >"$work/times"
test "$(wc -l <"$work/times" | tr -d ' ')" = 2
grep -Eq '^[0-9-]+T[0-9:.]+Z first$' "$work/times"
grep -Eq '^[0-9-]+T[0-9:.]+Z second$' "$work/times"

compose up -d worker terminal
python3 - "$binary" "$project" "$work/compose.yaml" <<'PY'
from contextlib import contextmanager
import os
import pty
import select
import subprocess
import sys
import termios
from time import monotonic

binary, project, path = sys.argv[1:]
command = [binary] if binary else ["container", "compose"]
command += ["-p", project, "-f", path, "attach"]
custom = "--detach-keys=ctrl-x,ctrl-y"


@contextmanager
def attach(service, *flags, stdin):
    with subprocess.Popen([*command, *flags, service], stdin=stdin, stdout=subprocess.PIPE) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.kill()


def expect_line(child, expected):
    output = b""
    deadline = monotonic() + 20
    while expected + b"\n" not in output.replace(b"\r\n", b"\n").splitlines(keepends=True):
        remaining = deadline - monotonic()
        if remaining <= 0 or not select.select([child.stdout], [], [], remaining)[0]:
            raise SystemExit(f"Attach timed out waiting for {expected!r}, got {output!r}")
        chunk = os.read(child.stdout.fileno(), 8192)
        if not chunk:
            raise SystemExit(f"Attach ended before {expected!r}, got {output!r}")
        output += chunk


def terminal_settings(fd):
    state = termios.tcgetattr(fd)
    # Darwin sets PENDIN when tcsetattr restores canonical input.
    state[3] &= ~getattr(termios, "PENDIN", 0)
    return state


with attach("worker", "--sig-proxy=false", stdin=subprocess.PIPE) as child:
    child.stdin.write(b"hello\n\x10\x11default\n")
    child.stdin.close()
    expect_line(child, b"reply=\x10\x11default")
    child.terminate()
    if child.wait(timeout=20) != 143:
        raise SystemExit(f"Pipe attachment returned {child.returncode} after SIGTERM")

result = subprocess.run(
    [*command, custom, "worker"], input=b"\x18\x19custom\nend\n",
    capture_output=True, timeout=20,
)
if (
    result.returncode != 43
    or result.stdout != b"reply=\x18\x19custom\nreply=end\n"
    or b"diagnostic" not in result.stderr.splitlines()
):
    raise SystemExit(f"Pipe reattachment failed: {result!r}")

result = subprocess.run([*command, "terminal"], stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
if result.returncode == 0 or b"cannot attach stdin to a TTY-enabled container" not in result.stderr:
    raise SystemExit(f"TTY attachment did not reject redirected input: {result!r}")

master, slave = pty.openpty()
try:
    original = terminal_settings(slave)
    os.write(master, b"before\n")
    with attach("terminal", custom, stdin=slave) as child:
        expect_line(child, b"read=before")
        if terminal_settings(slave)[3] & termios.ICANON:
            raise SystemExit("TTY attachment did not put the terminal in raw mode")
        os.write(master, b"prefix\x18X\n\x18")
        expect_line(child, b"read=prefix\x18X")
        os.write(master, b"\x19discarded\n")
        if child.wait(timeout=20) != 0:
            raise SystemExit(f"TTY detach returned {child.returncode}")
    if terminal_settings(slave) != original:
        raise SystemExit("TTY detach left terminal settings changed")

    os.write(master, b"world\n")
    with attach("terminal", stdin=slave) as child:
        expect_line(child, b"read=world")
        if child.wait(timeout=20) != 47:
            raise SystemExit(f"TTY reattachment returned {child.returncode}")
    if terminal_settings(slave) != original:
        raise SystemExit("TTY reattachment left terminal settings changed")
finally:
    os.close(slave)
    os.close(master)
PY
test "$(compose logs --no-log-prefix worker | grep '^reply=')" = \
    "$(printf 'reply=hello\nreply=\020\021default\nreply=\030\031custom\nreply=end')"
test "$(compose logs --no-log-prefix terminal | tr -d '\r' | grep '^read=')" = \
    "$(printf 'read=before\nread=prefix\030X\nread=world')"
compose down -t 2
# Relative event bounds round down to whole seconds.
compose events --json --since 5m --until=-1s worker >"$work/events"
jq -se 'map(.action) == ["create","start","die","destroy"] and
    .[2].attributes.exitCode == "43" and all(.[]; .service == "worker")' "$work/events" >/dev/null
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native managed output, input, exit and history checks passed for $project"
