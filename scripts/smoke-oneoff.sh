#!/bin/sh
set -eu

binary=${1:-}
project="cc-oneoff-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
id="$project-task"
work=$(mktemp -d)
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
export COMPOSE_DISABLE_ENV_FILE=1
export TEST_ONEOFF_TOKEN=oneoff-secret-proof

compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then set -- "$binary" "$@"; else set -- container compose "$@"; fi
    if [ -n "${compose_timeout:-}" ]; then
        timeout -k 2s "$compose_timeout" "$@"
    else
        "$@"
    fi
}

cleanup() {
    compose down -v --remove-orphans -t 2 || echo "Cleanup failed for $project" >&2
    if container volume inspect "$project-run" >/dev/null 2>&1; then
        container volume delete -- "$project-run"
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat >"$work/compose.yaml" <<'YAML'
services:
  task:
    image: alpine:3.22
    network_mode: none
    restart: always
    healthcheck:
      test: [CMD, test, -e, /tmp/healthy]
      start_period: 5s
      start_interval: 1s
      interval: 1s
      retries: 1
    volumes:
      - type: volume
        target: /cache
        volume: {labels: [purpose=one-off, expression=a=b]}
    configs: [settings]
    secrets: [token]
    command: [sh, -ec, 'mkfifo /tmp/exit-status; read -r code </tmp/exit-status; exit "$$code"']
    post_start:
      - command: [sh, -ec, 'printf hook-ran >/tmp/hook-result']
  foreground:
    image: alpine:3.22
    network_mode: none
    command: [sh, -ec, 'mkfifo /tmp/foreground-release; read -r proof </tmp/foreground-release; test "$$proof" = foreground-hook']
    post_start:
      - command: [sh, -ec, 'while ! test -p /tmp/foreground-release; do :; done; echo foreground-hook >/tmp/foreground-release']
  quick:
    image: alpine:3.22
    network_mode: none
    configs: [settings]
    secrets: [token]
configs:
  settings: {content: oneoff-config-proof}
secrets:
  token: {environment: TEST_ONEOFF_TOKEN}
YAML

key() { printf '%s' "$1" | shasum -a 256 | cut -d ' ' -f 1; }
staging="${CFFIXED_USER_HOME:-$HOME}/Library/Application Support/container-compose/files/$(key "$project")/$(key "$id")"
await_removal() {
    deadline=$(( $(date +%s) + 20 ))
    while [ -e "$staging" ] || container inspect "$id" >/dev/null 2>&1; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "Guest or staged files still exist for $id" >&2
            return 1
        fi
    done
}

await_health() {
    expected=$1
    deadline=$(( $(date +%s) + 20 ))
    until compose ps -a --format json task | jq -se --arg id "$id" --arg expected "$expected" \
        'any(.[]; .Name == $id and .Health == $expected)' >/dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "Guest $id did not reach health state $expected" >&2
            return 1
        fi
    done
}

test "$(compose run -d --rm --name "$id" task)" = "$id"
await_health starting
test -d "$staging"
anonymous=$(container inspect "$id" | jq -er '.[0].configuration.mounts[] |
    select(.destination == "/cache") | .type.volume.name')
container volume inspect "$anonymous" | jq -e '.[0].configuration.labels |
    .purpose == "one-off" and .expression == "a=b" and has("com.apple.container.resource.anonymous")' >/dev/null
test "$(container exec "$id" cat /settings)" = oneoff-config-proof
test "$(container exec "$id" cat /run/secrets/token)" = "$TEST_ONEOFF_TOKEN"
test "$(container exec "$id" cat /tmp/hook-result)" = hook-ran
if compose run -d --rm --name "$id" quick true >"$work/duplicate.log" 2>&1; then
    echo "The running guest name was accepted twice" >&2
    exit 1
fi
await_health unhealthy
container exec "$id" touch /tmp/healthy
await_health healthy
container exec "$id" sh -ec 'echo 29 >/tmp/exit-status'
await_removal
container volume list --format json | jq -e --arg id "$anonymous" 'all(.[]; .id != $id)' >/dev/null

mkdir "$work/invocation"
(
    cd "$work/invocation"
    status=0
    compose --dry-run run --rm -T -v ./out:/out -v "$project-run:/cache" quick true \
        2>"$work/preview" || status=$?
    test "$status" -eq 1
    grep -q 'interactive run is not supported in dry-run mode' "$work/preview"
    test ! -e out
    compose run --rm -T -v ./out:/out -v "$project-run:/cache" quick sh -ec \
        'echo disk >/cache/value; echo bind >/out/value'
    test "$(cat out/value)" = bind
    compose run --rm -T -v "$project-run:/cache:ro" quick sh -ec \
        'test "$(cat /cache/value)" = disk; ! touch /cache/read-only 2>/dev/null'
)
container volume delete -- "$project-run"

test "$(compose run -d --rm --name "$id" quick sh -ec 'exit 37')" = "$id"
await_removal
if compose run -d --rm --name "$id" --entrypoint /absent-oneoff-entrypoint quick >"$work/failure.out" 2>"$work/failure.err"; then
    echo "Guest startup unexpectedly succeeded" >&2
    exit 1
fi
test ! -s "$work/failure.out"
test -s "$work/failure.err"
await_removal

compose run --rm -T --name "$id" foreground
test ! -e "$staging"
container list --all --format json | jq -e --arg id "$id" 'all(.[]; .id != $id)' >/dev/null
status=0
compose run --rm -T --name "$id" -v /scratch quick sh -ec '
    mountpoint -q /scratch
    cp /settings /scratch/proof
    cat /scratch/proof
    exit 23
' >"$work/attached" || status=$?
test "$status" -eq 23
test "$(cat "$work/attached")" = oneoff-config-proof
container volume list --format json | jq -e --arg project "$project" '
    all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null
test ! -e "$staging"
container list --all --format json | jq -e --arg id "$id" 'all(.[]; .id != $id)' >/dev/null

(
    compose_timeout=30s
    test "$(compose run -d --rm -T --name "$id" quick \
        busybox timeout 30 sh -ec '
            IFS= read -r payload
            test "$payload" = "$(printf "hello\020\021world")"
            printf "pipe-ready\n"
            IFS= read -r reply
            test "$reply" = acknowledged
            busybox timeout 5 cat >/tmp/attach-extra
            test ! -s /tmp/attach-extra
            printf "pipe-stdout-after-eof"
            printf "pipe-stderr-after-eof" >&2
            exit 37
        ' </dev/null)" = "$id"
    test -d "$staging"
    if compose attach --sig-proxy=false --detach-keys=ctrl-x,,ctrl-y quick \
        </dev/null >/dev/null 2>"$work/invalid-detach.err"; then
        echo "An invalid detach sequence was accepted for $id" >&2
        exit 1
    fi
    grep -Fq "invalid detach keys (ctrl-x,,ctrl-y): Unknown character: ''" "$work/invalid-detach.err"
    feed_pipe_attach() {
        printf 'hello\020\021world\n'
        deadline=$(( $(date +%s) + 10 ))
        until grep -qx pipe-ready "$work/pipe.out"; do
            test "$(date +%s)" -lt "$deadline" || exit 1
        done
        printf 'acknowledged\n'
    }
    : >"$work/pipe.out"
    status=0
    feed_pipe_attach |
        compose attach --sig-proxy=false --detach-keys=ctrl-p,ctrl-q quick \
            >"$work/pipe.out" 2>"$work/pipe.err" || status=$?
    test "$status" -eq 37
    printf 'pipe-ready\npipe-stdout-after-eof' | cmp - "$work/pipe.out"
    printf 'pipe-stderr-after-eof' | cmp - "$work/pipe.err"
    await_removal

    test "$(compose run -d --rm -T --interactive=false --name "$id" quick \
        busybox timeout 30 sh -ec '
            : 3<&0
            if IFS= read -r unexpected || test -n "$unexpected"; then
                printf "Unexpected input: %s\n" "$unexpected" >&2
                exit 79
            fi
            mkfifo /tmp/attach-output
            exec 3<>/tmp/attach-output
            while IFS= read -r frame <&3; do
                printf "%s\n" "$frame"
                if [ "$frame" = closed-stdin-final ]; then
                    printf "closed-stdin-stderr" >&2
                    exit 0
                fi
            done
        ' </dev/null)" = "$id"
    test -d "$staging"
    closed_frame() {
        timeout -k 2s 4s container exec "$id" busybox timeout 2 sh -ec '
            test -p /tmp/attach-output
            printf "%s\n" "$1" >/tmp/attach-output
        ' sh "$1"
    }
    feed_closed_attach() {
        printf 'ignored\n'
        deadline=$(( $(date +%s) + 20 ))
        until grep -qx closed-stdin-eof "$work/closed.out"; do
            test "$(date +%s)" -lt "$deadline" || exit 1
            closed_frame closed-stdin-eof >/dev/null 2>&1 || :
        done
        closed_frame closed-stdin-final >/dev/null
    }
    : >"$work/closed.out"
    feed_closed_attach | compose attach --sig-proxy=false --no-stdin=false quick \
        >"$work/closed.out" 2>"$work/closed.err"
    grep -qx closed-stdin-eof "$work/closed.out"
    test "$(tail -n 1 "$work/closed.out")" = closed-stdin-final
    printf 'closed-stdin-stderr' | cmp - "$work/closed.err"
    await_removal
)

test "$(compose run -d --name "$id" quick sh -ec 'echo retained-output; exit 43')" = "$id"
result=0
compose wait quick || result=$?
test "$result" = 43
compose ps -a --format json quick | jq -e --arg id "$id" '.Name == $id and .ExitCode == 43' >/dev/null
test "$(container logs "$id")" = retained-output
compose down --remove-orphans -t 2
await_removal
echo "Native detached output, attached streams, health, hooks, exit status, name reuse and staged cleanup passed for $project"
