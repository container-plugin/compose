#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-foreground-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
work=$(mktemp -d)
file="$work/compose.yaml"
cat > "$file" <<'YAML'
services:
  sample:
    image: alpine:3.22
    network_mode: none
    command: [sh, -ec, 'echo attached; exec tail -f /dev/null']
  stubborn:
    image: alpine:3.22
    network_mode: none
    stop_signal: SIGUSR1
    stop_grace_period: 2m
    command:
      - sh
      - -ec
      - |
        trap 'echo received' USR1
        mkfifo /tmp/block
        exec 3<>/tmp/block
        echo attached
        while :; do read -r line <&3 || :; done
YAML
compose() { container compose -f "$file" -p "$project" "$@"; }
pid=
cleanup() {
    if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null || :; fi
    compose down -t 2
    rm -f "$file" "$work/output"
    rmdir "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
check_deadline() {
    if [ "$(date +%s)" -ge "$deadline" ]; then
        cat "$work/output" >&2
        echo "Timed out waiting for foreground up" >&2
        exit 1
    fi
    container list --all --format json >/dev/null
}
await_log() {
    until grep -Fq "$1" "$work/output"; do
        if ! kill -0 "$pid" 2>/dev/null; then cat "$work/output" >&2; exit 1; fi
        check_deadline
    done
}
interrupt() {
    service=$1
    shift
    container compose -f "$file" -p "$project" --progress plain up --no-color "$@" "$service" >"$work/output" 2>&1 &
    pid=$!
    deadline=$(( $(date +%s) + 60 ))
    await_log "$service-1  | attached"
    kill -INT "$pid"
    if [ "$service" = stubborn ]; then
        await_log 'stubborn-1  | received'
        kill -INT "$pid"
        await_log 'Forcefully Stopping'
    fi
    while kill -0 "$pid" 2>/dev/null; do check_deadline; done
    result=0
    wait "$pid" || result=$?
    pid=
    [ "$result" -eq 130 ] || { cat "$work/output" >&2; exit 1; }
    [ -z "$(compose ps --quiet)" ]
}
interrupt sample -t 2
interrupt stubborn
cleanup
trap - EXIT HUP INT TERM
echo "Native foreground logs, graceful stop and forced interruption passed for $project"
