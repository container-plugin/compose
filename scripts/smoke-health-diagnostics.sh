#!/bin/sh
set -eu

one_off=
if [ "${1:-}" = --one-off ]; then
    one_off=1
    shift
fi
binary=${1:-}
project="cc-health-diag-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
id="$project-probe-1"
credential=compose-health-smoke-credential
started=
compose_timeout=40s
work=$(mktemp -d)
cff_home="$work/home"

unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME
unset COMPOSE_REMOVE_ORPHANS COMPOSE_IGNORE_ORPHANS COMPOSE_STATUS_STDOUT
export COMPOSE_DISABLE_ENV_FILE=1

compose() {
    set -- --ansi never -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then
        set -- "$binary" "$@"
    else
        set -- container compose "$@"
    fi
    CFFIXED_USER_HOME="$cff_home" timeout -k 2s "$compose_timeout" "$@"
}

cleanup() {
    status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ -n "$started" ] && ! compose down --remove-orphans --timeout 2; then
        echo "Cleanup failed for $project. Runtime state and diagnostics are in $work" >&2
        exit 1
    fi
    if [ -n "$one_off" ] && [ -n "$started" ]; then
        if ! oneoff_native list --all --format json >"$work/cleanup.json" ||
            ! jq -e --arg project "$project" '
                type == "array" and all(.[]; .configuration.labels["com.docker.compose.project"] != $project)
            ' "$work/cleanup.json" >/dev/null; then
            echo "Could not verify cleanup for $project. Diagnostics are in $work" >&2
            exit 1
        fi
    fi
    rm -rf "$work"
    if [ "$status" = 0 ]; then
        if [ -n "$one_off" ]; then
            echo "Native detached one-off health, disabled probe, no restart and --rm passed for $project"
        else
            echo "Native health diagnostics, timeout, recovery and event replay passed for $project"
        fi
    fi
    exit "$status"
}

fail() {
    echo "$*" >&2
    exit 1
}

oneoff_native() {
    timeout -k 2s 6s container "$@"
}

oneoff_identity() {
    oneoff_native inspect "$1" >"$work/inspect.json" || return
    jq -ce --arg id "$1" --arg service "$2" --arg project "$project" '
        select(length == 1) | .[0] | select(.id == $id) |
        .configuration.labels as $labels |
        select($labels["com.docker.compose.project"] == $project and
            $labels["com.docker.compose.service"] == $service and
            $labels["com.docker.compose.oneoff"] == "True") |
        [$labels["com.docker.compose.run-id"], .configuration.creationDate, .status.startedDate] |
        select(all(.[]; type == "string" and length > 0))
    ' "$work/inspect.json"
}

await_oneoff() (
    target=$1 service=$2 state=$3 health=$4 code=${5:-0}
    deadline=$(( $(date +%s) + 20 ))
    while :; do
        compose_timeout=5s compose ps -a --format json "$service" >"$work/$target.ps"
        if jq -ces --arg id "$target" --arg service "$service" --arg project "$project" \
            --arg state "$state" --arg health "$health" --argjson code "$code" '
            map(select(.Name == $id and .Service == $service and .Project == $project)) |
            select(length == 1) | .[0] |
            select(.State == $state and .Health == $health and .ExitCode == $code) |
            {Name, State, Health, ExitCode}
        ' "$work/$target.ps"; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            cat "$work/$target.ps" >&2
            fail "Expected $target to report $state, health '$health', exit code $code."
        fi
    done
)

oneoff_health() {
    retained="$project-retained"
    disabled="$project-disabled"
    removed="$project-removed"
    cat >"$work/compose.yaml" <<'YAML'
x-oneoff: &oneoff
  image: alpine:3.22
  pull_policy: never
  network_mode: none
  mem_limit: 256m
  command: [sh, -ec, 'mkfifo /tmp/finish; read -r code </tmp/finish; exit "$$code"']
  healthcheck: &probe
    test: [CMD-SHELL, 'touch /tmp/probe-ran; test -f /tmp/probe-ready']
    start_period: 8s
    start_interval: 500ms
    interval: 500ms
    timeout: 3s
    retries: 1
services:
  task:
    <<: *oneoff
    restart: always
    configs: [cleanup-proof]
  disabled:
    <<: *oneoff
    healthcheck:
      <<: *probe
      disable: true
configs:
  cleanup-proof: {content: oneoff-health-cleanup}
YAML

    started=1
    [ "$(compose run -d --name "$retained" task)" = "$retained" ] ||
        fail "Detached run did not return $retained."
    await_oneoff "$retained" task running starting
    instance=$(oneoff_identity "$retained" task)

    [ "$(compose run -d --name "$disabled" disabled)" = "$disabled" ] ||
        fail "Detached run did not return $disabled."
    disabled_instance=$(oneoff_identity "$disabled" disabled)
    oneoff_native exec "$disabled" touch /tmp/probe-ready

    await_oneoff "$retained" task running unhealthy
    oneoff_native exec "$retained" test -f /tmp/probe-ran
    oneoff_native exec "$retained" touch /tmp/probe-ready
    await_oneoff "$retained" task running healthy
    [ "$(oneoff_identity "$retained" task)" = "$instance" ] ||
        fail "The health transitions came from more than one start of $retained."

    oneoff_native exec "$retained" sh -ec 'echo 37 >/tmp/finish'
    result=0
    compose wait task >"$work/retained.wait" || result=$?
    if [ "$result" != 37 ] || ! grep -Fx "container \"$retained\" exited with status code 37" "$work/retained.wait"; then
        fail "Expected exit status 37 from $retained."
    fi
    deadline=$(( $(date +%s) + 4 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        [ "$(oneoff_identity "$retained" task)" = "$instance" ] ||
            fail "Restart policy started a new instance of $retained."
    done
    await_oneoff "$retained" task exited '' 37
    [ "$(oneoff_identity "$retained" task)" = "$instance" ] ||
        fail "Restart policy started a new instance of $retained."

    await_oneoff "$disabled" disabled running ''
    [ "$(oneoff_identity "$disabled" disabled)" = "$disabled_instance" ] ||
        fail "The disabled health control changed instance."
    [ "$(oneoff_native exec "$disabled" sh -ec 'test ! -e /tmp/probe-ran; echo probe-disabled')" = probe-disabled ] ||
        fail "The disabled health check executed in $disabled."

    [ "$(compose run -d --rm --name "$removed" task)" = "$removed" ] ||
        fail "Detached run did not return $removed."
    removed_instance=$(oneoff_identity "$removed" task)
    [ "$(oneoff_native exec "$removed" cat /cleanup-proof)" = oneoff-health-cleanup ] ||
        fail "The automatic-removal guest did not receive its staged config."
    oneoff_native exec "$removed" touch /tmp/probe-ready
    await_oneoff "$removed" task running healthy
    [ "$(oneoff_identity "$removed" task)" = "$removed_instance" ] ||
        fail "The automatic-removal health result came from a different instance."

    project_key=$(printf '%s' "$project" | shasum -a 256 | cut -d ' ' -f 1)
    removed_key=$(printf '%s' "$removed" | shasum -a 256 | cut -d ' ' -f 1)
    staging="$cff_home/Library/Application Support/container-compose/files/$project_key/$removed_key"
    [ -d "$staging" ] || fail "Expected staged files before $removed exited."
    oneoff_native exec "$removed" sh -ec 'echo 0 >/tmp/finish'
    deadline=$(( $(date +%s) + 20 ))
    while :; do
        oneoff_native list --all --format json >"$work/removal.json"
        if [ ! -e "$staging" ] && jq -e --arg id "$removed" '
            type == "array" and all(.[]; .id != $id)
        ' "$work/removal.json" >/dev/null; then
            break
        fi
        [ "$(date +%s)" -lt "$deadline" ] || fail "Guest or staged files still exist for $removed."
    done
    compose ps -a --format json task >"$work/removed.ps"
    jq -es --arg id "$removed" 'all(.[]; .Name != $id)' "$work/removed.ps" >/dev/null ||
        fail "Compose still lists $removed after automatic removal."
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

timeout -k 2s 10s container image inspect alpine:3.22 >/dev/null 2>&1 ||
    fail 'This smoke test requires the cached alpine:3.22 image.'
mkdir "$cff_home"
umask 022
if [ -n "$one_off" ]; then
    oneoff_health
    exit
fi
cat >"$work/compose.yaml" <<'YAML'
services:
  probe:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    mem_limit: 256m
    environment:
      DB_PASSWORD: compose-health-smoke-credential
    command:
      - sh
      - -ec
      - |
        mkfifo /tmp/health-gate
        echo service-output
        exec tail -f /dev/null
    healthcheck:
      test:
        - CMD-SHELL
        - |
          if [ -f /tmp/probe-ready ]; then
            echo probe-success-output
            exit 0
          fi
          if [ -f /tmp/probe-timeout ]; then
            echo probe-timeout-output >&2
            exec busybox timeout 6 cat /tmp/health-gate
          fi
          printf 'probe-stdout\n'
          printf 'probe-stderr %s\033\n' "$$DB_PASSWORD" >&2
          exit 23
      interval: 500ms
      retries: 1
      timeout: 3s
YAML

wait_diagnostic() {
    result=0
    compose --progress json "$@" >"$work/wait.out" 2>"$work/wait.err" || result=$?
    [ "$result" = 1 ] &&
        jq -ers 'last(.[] | select(.error == true) | .message)' "$work/wait.err" >"$work/diagnostic"
}

started=1
wait_diagnostic up --wait --wait-timeout 20 probe || fail 'Expected up --wait to report a failed probe.'
[ "$(cat "$work/wait.out")" = "probe-1  | service-output" ] ||
    fail 'Expected up --wait to stream the service output exactly once.'
jq -eRs --arg prefix "container $id is unhealthy: health check exited with status 23: " '
    rtrimstr("\n") | startswith($prefix) and
    (ltrimstr($prefix) | split("\n") | sort == ["probe-stderr [redacted]", "probe-stdout"])
' "$work/diagnostic" >/dev/null ||
    fail 'Expected status 23, probe stdout and redacted stderr without the control character.'
compose ps --format json probe >"$work/ps-failed"
jq -es --arg id "$id" 'length == 1 and .[0].Name == $id and .[0].Health == "unhealthy"' "$work/ps-failed" >/dev/null ||
    fail 'Expected ps to report the probe as unhealthy.'

health=$(find "$cff_home" -name health.json -type f)
[ -f "$health" ] || fail 'Expected a health state file in the isolated home.'
[ "$(stat -f '%Lp' "$health")" = 600 ] ||
    fail 'Expected a mode-600 health state file in the isolated home.'
jq -e '.state == "unhealthy" and (.failure | contains("probe-stderr [redacted]"))' "$health" >/dev/null ||
    fail 'Expected the persisted health state to contain the redacted failure.'
if grep -Fq "$credential" "$work/wait.err" "$health"; then
    fail 'The credential leaked into readiness progress or persisted health state.'
fi

# The guest-side timeout also bounds the blocked FIFO read if the exec client disconnects.
compose exec -T probe touch /tmp/probe-timeout
deadline=$(( $(date +%s) + 20 ))
until wait_diagnostic start --wait --wait-timeout 1 probe &&
    grep -Fq "container $id is unhealthy: health check exceeded timeout" "$work/diagnostic"; do
    [ "$(date +%s)" -lt "$deadline" ] || fail 'Expected start --wait to report the probe timeout.'
done
[ ! -s "$work/wait.out" ] || fail 'Expected start --wait to omit service output.'
if grep -Fq -e 'health check exited with status' -e probe-stdout -e probe-timeout-output "$work/diagnostic"; then
    fail 'The timeout diagnostic included probe output or an exit code.'
fi

compose exec -T probe touch /tmp/probe-ready
deadline=$(( $(date +%s) + 20 ))
until compose ps --format json probe >"$work/ps-ready" &&
    jq -es --arg id "$id" 'length == 1 and .[0].Name == $id and .[0].Health == "healthy"' "$work/ps-ready" >/dev/null; do
    [ "$(date +%s)" -lt "$deadline" ] || fail 'Expected the probe to recover to healthy.'
done
compose start --wait --wait-timeout 20 probe >"$work/ready.out" 2>"$work/ready.err"
[ "$(stat -f '%Lp' "$health")" = 600 ] || fail 'Expected the health state file to keep mode 600.'
jq -e '.state == "healthy" and .failure == null' "$health" >/dev/null ||
    fail 'Expected recovery to clear the persisted failure.'

compose logs --no-log-prefix probe >"$work/logs" 2>"$work/logs.err"
[ "$(cat "$work/logs")" = service-output ] || fail 'Expected logs to show only the service output.'
compose events --json --since 10m --until=-1s probe >"$work/events"
jq -es --arg id "$id" '
    all(.[]; .id == $id and .service == "probe") and
    ([.[] | select(.action == "start")] | length == 1) and
    [.[] | .action | select(startswith("health_status:"))] ==
      ["health_status: starting", "health_status: unhealthy", "health_status: healthy"]
' "$work/events" >/dev/null || fail 'Expected one run and one event for each health transition.'

if grep -Fq -e "$credential" -e probe-stdout -e probe-stderr -e probe-timeout-output -e probe-success-output \
    "$work/ps-failed" "$work/ps-ready" "$work/ready.out" "$work/ready.err" "$work/logs.err" "$work/events"; then
    fail 'Probe output leaked into ps, successful readiness, service logs, or replayed events.'
fi
