#!/bin/sh
set -eu

work=$(mktemp -d)
project="cc-pause-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() { container compose -p "$project" -f "$work/compose.yaml" "$@"; }
cleanup() {
    compose down --remove-orphans -t 1 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat >"$work/compose.yaml" <<'YAML'
services:
  worker:
    image: alpine:3.22
    network_mode: none
    command:
      - sh
      - -ec
      - |
        trap 'exit 0' TERM
        while :; do echo worker >> /tmp/child; busybox usleep 50000; done &
        while :; do echo parent >> /tmp/parent; busybox usleep 50000; done
    healthcheck:
      test: ["CMD-SHELL", "echo probe >> /tmp/health && test -s /tmp/child"]
      interval: 250ms
      retries: 3
      timeout: 2s
  peer:
    image: alpine:3.22
    network_mode: none
    command: [tail, -f, /dev/null]
YAML
compose up --wait --wait-timeout 30 --scale worker=2
compose run -d --name "$project-once" worker tail -f /dev/null
compose --dry-run pause worker
test -z "$(compose ps -q --status paused)"
started=$(container inspect "$project-worker-1" | jq -er '.[0].status.startedDate')
compose pause worker
compose pause worker
test "$(compose ps -q --status paused | wc -l | tr -d ' ')" = 2
compose ps --format json worker | jq -es 'length == 2 and all(.State == "paused" and .Health == "healthy")' >/dev/null
compose exec -T peer true
container exec "$project-once" true
if compose exec -T worker true; then echo 'Exec ran on a paused replica' >&2; exit 1; fi
counts() { container exec "$project-worker-$1" wc -l /tmp/parent /tmp/child /tmp/health; }
before=$(counts 1)
other=$(counts 2)
container compose -p "$project" ls --format json | jq -e --arg project "$project" \
    'any(.[]; .Name == $project and (.Status | contains("paused(2)")))' >/dev/null
test "$before" = "$(counts 1)"
test "$other" = "$(counts 2)"
container compose -p "$project" unpause worker
test "$before" != "$(counts 1)"
test "$other" != "$(counts 2)"
test "$started" = "$(container inspect "$project-worker-1" | jq -er '.[0].status.startedDate')"
compose exec -T worker true
container exec --user 0 "$project-worker-2" mkdir /sys/fs/cgroup/other
if compose pause worker; then echo 'Paused a guest with nested cgroups' >&2; exit 1; fi
test -z "$(compose ps --status paused -q)"
compose exec -T worker true
container exec --user 0 "$project-worker-2" rmdir /sys/fs/cgroup/other
compose pause
compose stop -t 1 worker
test "$(compose ps --status paused -q)" = "$project-peer-1"
compose down -t 1 --remove-orphans
test -z "$(compose ps -aq)"
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native pause, resume and paused teardown passed for $project"
