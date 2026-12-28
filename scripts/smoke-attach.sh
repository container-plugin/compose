#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
work=$(mktemp -d)
project="cc-attach-$(uuidgen | cut -c1-10 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() { timeout -k 1s 30s container compose -p "$project" -f "$work/compose.yaml" "$@"; }
pid=
cleanup() {
    if [ -n "$pid" ]; then
        kill -KILL "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    compose down -t 1 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat > "$work/compose.yaml" <<'YML'
services:
  app:
    image: alpine:3.22
    network_mode: none
    command: &follower
      - sh
      - -c
      - |
        trap 'echo relayed' USR1
        trap 'exit 0' TERM
        mkfifo /tmp/commands
        exec 3<>/tmp/commands
        echo existing
        while :; do
          if read -r value <&3; then echo "$$value"; fi
        done
  closed-tty:
    image: alpine:3.22
    network_mode: none
    tty: true
    stdin_open: false
    command: *follower
  rotating:
    image: alpine:3.22
    network_mode: none
    stdin_open: true
    environment: {POLICY: rotating}
    logging: {driver: json-file, options: {max-size: 1, max-file: 1}}
    command: &log-policy-producer
      - sh
      - -ec
      - |
        mkfifo /tmp/attach-gate
        exec 3<>/tmp/attach-gate
        read -r action
        test "$$action" = ready
        printf 'attached\n'
        read -r action <&3
        test "$$action" = emit
        printf 'out-first\nout-second\n'
        if [ "$$POLICY" = buffered ]; then
          printf '\000\377'
          head -c 32768 /dev/zero | tr '\000' x
        else
          printf 'out-last\n'
        fi
        read -r action
        test "$$action" = diagnose
        printf 'diagnostic\n' >&2
        read -r action
        test "$$action" = finish
        if [ "$$POLICY" = buffered ]; then printf '\nout-last\n'; fi
        exit 43
  buffered:
    image: alpine:3.22
    network_mode: none
    stdin_open: true
    environment: {POLICY: buffered}
    logging: {driver: json-file, options: {mode: non-blocking, max-buffer-size: 64}}
    command: *log-policy-producer
YML
compose up -d app
deadline=$(( $(date +%s) + 30 ))
until compose logs --no-log-prefix app | grep -qx existing; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo 'The guest did not produce its startup message' >&2
        exit 1
    fi
done
check() {
    if ! kill -0 "$pid" 2>/dev/null || [ "$(date +%s)" -ge "$deadline" ]; then
        cat "$work/attach.log" "$work/attach.err" >&2
        compose logs "$service" >&2; exit 1
    fi
}
follow() {
    service=$1
    deadline=$(( $(date +%s) + 15 ))
    container compose -p "$project" -f "$work/compose.yaml" attach --no-stdin --sig-proxy="$2" "$service" >"$work/attach.log" 2>"$work/attach.err" &
    pid=$!
    until tr -d '\r' <"$work/attach.log" | grep -qx streaming; do
        check
        compose exec -T "$service" sh -c 'echo streaming >/tmp/commands'
    done
    if grep -q existing "$work/attach.log"; then echo 'Unexpected replay' >&2; exit 1; fi
}
await_follower() {
    expected=$1
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then echo 'Follower did not quit'; cat "$work/attach.err"; exit 1; fi
        container list --format json >/dev/null
    done
    result=0
    wait "$pid" || result=$?
    pid=
    if [ "$result" != "$expected" ]; then
        echo "Follower for $service returned $result, expected $expected" >&2
        cat "$work/attach.log" "$work/attach.err" >&2
        exit 1
    fi
}
for mode in true false; do
    follow app "$mode"
    if [ "$mode" = true ]; then
        kill -USR1 "$pid"
        until grep -qx relayed "$work/attach.log"; do check; container inspect "$project-app-1" >/dev/null; done
        kill -TERM "$pid"
        await_follower 143
        deadline=$(( $(date +%s) + 15 ))
        while [ -n "$(compose ps -q app)" ]; do
            if [ "$(date +%s)" -ge "$deadline" ]; then
                echo 'Guest did not stop after the forwarded SIGTERM' >&2
                exit 1
            fi
        done
        compose up -d --force-recreate app
        until compose logs --no-log-prefix app | grep -qx existing; do
            if [ "$(date +%s)" -ge "$deadline" ]; then exit 1; fi
        done
    else
        kill -INT "$pid"
        await_follower 130
        [ -n "$(compose ps -q app)" ]
    fi
done
compose up -d closed-tty
if timeout -k 1s 15s container compose -p "$project" -f "$work/compose.yaml" attach closed-tty </dev/null >"$work/tty.out" 2>"$work/tty.err"; then
    echo 'TTY attachment accepted redirected input with guest stdin closed' >&2
    exit 1
fi
grep -q 'cannot attach stdin to a TTY-enabled container' "$work/tty.err"
follow closed-tty true </dev/null
kill -TERM "$pid"
await_follower 143
timeout -k 1s 15s container compose -p "$project" -f "$work/compose.yaml" \
    exec -T closed-tty sh -c 'echo survived >/tmp/commands'
deadline=$(( $(date +%s) + 15 ))
until compose logs --no-log-prefix closed-tty | tr -d '\r' | grep -qx survived; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo 'The closed-stdin TTY guest did not respond after the follower stopped' >&2
        exit 1
    fi
done

for service in rotating buffered; do
    compose up -d "$service"
    timeout -k 2s 35s python3 - "$project" "$work/compose.yaml" "$service" <<'PY'
import os
import select
import signal
import subprocess
import sys
from time import monotonic

project, path, service = sys.argv[1:]
command = ["container", "compose", "-p", project, "-f", path]
deadline = monotonic() + 30


def remaining():
    seconds = deadline - monotonic()
    if seconds <= 0:
        raise SystemExit(f"{service}: timed out waiting for attachment or logs")
    return seconds


def kill_group(child):
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def compose(*arguments):
    seconds = remaining()
    with subprocess.Popen(
        [*command, *arguments], stdout=subprocess.PIPE, start_new_session=True,
    ) as control:
        try:
            output, _ = control.communicate(timeout=seconds)
        except BaseException:
            kill_group(control)
            raise
        return subprocess.CompletedProcess(control.args, control.returncode, output)


def send(child, action):
    child.stdin.write(action + b"\n")
    child.stdin.flush()


def expect_bytes(stream, expected, label):
    received = bytearray()
    while len(received) < len(expected):
        if not select.select([stream], [], [], remaining())[0]:
            raise SystemExit(f"{service}: timed out reading {label} after {len(received)} bytes")
        chunk = os.read(stream.fileno(), len(expected) - len(received))
        if not chunk:
            raise SystemExit(f"{service}: {label} ended after {len(received)} bytes")
        received.extend(chunk)
        if not expected.startswith(received):
            raise SystemExit(f"{service}: unexpected {label} bytes {received[:80]!r}")


def cancel(number, frame):
    raise SystemExit(128 + number)


for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(number, cancel)

with subprocess.Popen(
    [*command, "attach", "--sig-proxy=false", service],
    stdin=subprocess.PIPE,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    start_new_session=True,
) as child:
    try:
        send(child, b"ready")
        expect_bytes(child.stdout, b"attached\n", "stdout handshake")
        if service == "rotating":
            os.killpg(child.pid, signal.SIGSTOP)
            _, status = os.waitpid(child.pid, os.WUNTRACED)
            if not os.WIFSTOPPED(status):
                raise SystemExit(f"{service}: attachment exited before rotation")

        compose("exec", "-T", service, "sh", "-ec", "echo emit >/tmp/attach-gate").check_returncode()
        payload = b"out-first\nout-second\n"
        if service == "rotating":
            # Resume only after the public history has discarded the earlier records.
            while True:
                history = compose("logs", "--no-log-prefix", service)
                history.check_returncode()
                if history.stdout == b"out-last\n":
                    break
            os.killpg(child.pid, signal.SIGCONT)
            payload += b"out-last\n"
        else:
            payload += b"\x00\xff" + b"x" * 32768

        expect_bytes(child.stdout, payload, "live stdout")
        send(child, b"diagnose")
        expect_bytes(child.stderr, b"diagnostic\n", "live stderr")
        if child.poll() is not None:
            raise SystemExit(f"{service}: attachment ended before the guest received finish")

        out, err = child.communicate(b"finish\n", timeout=remaining())
        tail = b"\nout-last\n" if service == "buffered" else b""
        if child.returncode != 43 or out != tail or err:
            raise SystemExit(
                f"{service}: attach returned {child.returncode}, stdout {out[:80]!r}, stderr {err[:80]!r}"
            )
    except BaseException:
        kill_group(child)
        raise

result = compose("wait", service)
if result.returncode != 43:
    raise SystemExit(f"{service}: wait returned {result.returncode}, expected 43")
if service == "buffered":
    history = compose("logs", "--no-log-prefix", service)
    history.check_returncode()
    retained = [b"attached", b"diagnostic", b"out-first", b"out-last", b"out-second"]
    if sorted(history.stdout.splitlines()) != retained:
        raise SystemExit(f"{service}: unexpected persisted history {history.stdout[:120]!r}")
PY
    compose rm -f "$service"
done
compose down -t 1
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native attach test passed for $project"
