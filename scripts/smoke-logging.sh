#!/bin/sh
set -eu

binary=${1:-}
project="cc-log-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
work=$(mktemp -d)
pid=
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
export COMPOSE_DISABLE_ENV_FILE=1
compose() (
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then exec "$binary" "$@"; else exec container compose "$@"; fi
)
cleanup() {
    status=$?
    if [ -n "$pid" ]; then
        kill -TERM "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    compose down -t 2 || status=1
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat >"$work/compose.yaml" <<'YAML'
services:
  json:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    logging: {driver: json-file, options: {max-size: 1, max-file: 6, compress: "true", mode: blocking}}
    command: &producer
      - sh
      - -ec
      - |
        rm -f /tmp/log-commands
        mkfifo /tmp/log-commands
        exec 3<>/tmp/log-commands
        echo seed
        while read -r action <&3; do
          case "$$action" in
            out) printf 'out-1\nout-2\nout-3\n' ;;
            err) printf 'err-1\nerr-2\nerr-3\n' >&2 ;;
            finish) exit 0 ;;
          esac
        done
  local:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    logging: {driver: local, options: {max-size: 1, max-file: 6}}
    command: *producer
  disabled:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    logging: {driver: none}
    command: [sh, -ec, 'echo live-out; echo live-err >&2']
  every-line:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    logging: {driver: local, options: {max-size: 0, max-file: 2, mode: blocking}}
    command: [seq, "12"]
YAML

wait_for_line() {
    deadline=$(( $(date +%s) + 25 ))
    while [ "$(grep -cx "$1" "$work/follow" || :)" -lt "${2:-1}" ]; do
        if ! kill -0 "$pid" 2>/dev/null || [ "$(date +%s)" -ge "$deadline" ]; then
            cat "$work/follow" "$work/follow-error" >&2
            return 1
        fi
        container inspect "$project-$service-1" >/dev/null
    done
}
send() {
    compose exec -T "$service" sh -c 'printf "%s\n" "$1" >/tmp/log-commands' sh "$1"
}
for service in json local; do
    compose up -d "$service"
    compose logs --follow --until=-40s --tail 1 --no-log-prefix "$service" >"$work/follow" 2>"$work/follow-error" &
    pid=$!
    wait_for_line seed
    send out
    wait_for_line out-3
    send err
    wait_for_line err-3
    send finish
    wait "$pid"
    pid=
    printf 'seed\nout-1\nout-2\nout-3\nerr-1\nerr-2\nerr-3\n' | cmp - "$work/follow"
    test ! -s "$work/follow-error"
    compose logs --no-log-prefix "$service" >"$work/history"
    printf 'out-1\nout-2\nout-3\nerr-1\nerr-2\nerr-3\n' | cmp - "$work/history"
    compose logs --tail 4 --no-log-prefix "$service" >"$work/tail"
    printf 'out-3\nerr-1\nerr-2\nerr-3\n' | cmp - "$work/tail"
    project_hash=$(printf %s "$project" | shasum -a 256 | cut -d' ' -f1)
    container_hash=$(printf %s "$project-$service-1" | shasum -a 256 | cut -d' ' -f1)
    runtime="$HOME/Library/Application Support/container-compose/files/$project_hash/$container_hash"
    gzip -t <"$runtime/output.jsonl.1"
    echo "$service retained six records and followed seven records exactly once"
done

service=json
compose logs --follow --until=-40s --tail 1 --no-log-prefix "$service" >"$work/follow" 2>"$work/follow-error" &
pid=$!
wait_for_line err-3
compose start "$service"
wait_for_line seed
for count in 2 3 4; do
    compose restart -t 1 "$service"
    wait_for_line seed "$count"
done
compose stop -t 1 "$service"
wait "$pid"
pid=
printf 'err-3\nseed\nseed\nseed\nseed\n' | cmp - "$work/follow"
test ! -s "$work/follow-error"
echo "The follower tracked a stopped service across three restarts and exited on stop"

compose rm -f local
compose create local
compose start json
compose logs --follow --until=-90s --tail 1 --no-log-prefix json local >"$work/follow" 2>"$work/follow-error" &
pid=$!
wait_for_line seed
compose start local
wait_for_line seed 2
compose up -d --scale local=2 local
wait_for_line seed 3
compose stop -t 1 local
compose start local
wait_for_line seed 5
compose up -d --scale local=1 local
compose up -d --scale local=2 local
wait_for_line seed 6
compose stop -t 1 json local
wait "$pid"
pid=
printf 'seed\nseed\nseed\nseed\nseed\nseed\n' | cmp - "$work/follow"
test ! -s "$work/follow-error"
echo "The follower discovered new replicas, tracked restarts, and skipped old output"

compose up -d every-line
compose wait every-line
compose logs --no-log-prefix every-line >"$work/history"
printf '11\n12\n' | cmp - "$work/history"

compose up --no-log-prefix disabled >"$work/out" 2>"$work/err"
printf 'live-out\n' | cmp - "$work/out"
grep -qx live-err "$work/err"
compose logs --no-log-prefix disabled >"$work/no-history" 2>"$work/no-history-error"
test ! -s "$work/no-history"
grep -q 'configured logging driver does not support reading' "$work/no-history-error"
echo "Disabled logging separated the attached streams and retained no history for $project"
