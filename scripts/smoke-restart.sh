#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-restart-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1 RECOVER_REVISION=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
file=Tests/Fixtures/Smoke/restart.yaml
events=$(mktemp)
watcher=
compose() { container compose -p "$project" -f "$file" "$@"; }
stop_events() {
    if [ -n "$watcher" ]; then
        kill "$watcher" 2>/dev/null || :
        wait "$watcher" 2>/dev/null || :
        watcher=
    fi
}
cleanup() {
    stop_events
    rm -f "$events"
    compose down --remove-orphans -v -t 2
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

compose up -d fail
result=0
compose wait fail || result=$?
[ "$result" = 27 ]
[ "$(compose logs --no-log-prefix fail | tr -d ' ')" = "$(printf '1\n2\n3')" ]
[ "$(compose logs --no-log-prefix --tail 1 fail | tr -d ' ')" = 3 ]
compose ps -a --format json fail | jq -e '.State == "exited" and .ExitCode == 27' >/dev/null

compose up -d --no-deps client
compose up --wait --wait-timeout 30 recover
compose ps --format json recover | jq -e '.Health == "healthy"' >/dev/null
[ "$(compose exec -T recover cat /tmp/count)" = "$(printf 'attempt\nattempt')" ]
compose exec -T client ping -c 1 -W 3 origin
container compose -p "$project" -f "$file" events --json --since 10m --until=-90s recover >"$events" &
watcher=$!
await_event() {
    deadline=$(( $(date +%s) + 30 ))
    until jq -es --arg action "$1" --arg id "$project-recover-1" \
        'any(.[]; .id == $id and .action == $action and
            (.time | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2})$")))' "$events" >/dev/null; do
        if ! kill -0 "$watcher" 2>/dev/null || [ "$(date +%s)" -ge "$deadline" ]; then
            cat "$events" >&2
            echo "Expected event $1" >&2
            exit 1
        fi
        container inspect "$project-recover-1" >/dev/null
    done
}
await_event start
await_health() {
    deadline=$(( $(date +%s) + 30 ))
    until container compose -p "$project" ps --format json recover |
        jq -es --arg health "$1" 'length == 1 and .[0].Health == $health' >/dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            echo "Expected health status $1" >&2
            exit 1
        fi
    done
}
compose exec -T recover rm /tmp/ready
await_health unhealthy
await_event 'health_status: unhealthy'
compose exec -T recover touch /tmp/ready
await_health healthy
await_event 'health_status: healthy'
stop_events
client_created=$(container inspect "$project-client-1" | jq -er '.[0].configuration.creationDate')
export RECOVER_REVISION=2
compose up --wait --wait-timeout 30 -t 2 client
[ "$(compose exec -T client cat /tmp/stops)" = stopped ]
[ "$(container inspect "$project-client-1" | jq -er '.[0].configuration.creationDate')" = "$client_created" ]
compose exec -T client ping -c 1 -W 3 origin
compose stop -t 2 recover
compose ps -a --format json recover | jq -e '.State == "exited"' >/dev/null
compose up -d delayed
compose up -d delayed
compose ps --status restarting --format json delayed | jq -es \
    'length == 1 and .[0].State == "restarting"' >/dev/null
container compose -p "$project" stop delayed
compose ps -a --format json delayed | jq -e '.State == "exited"' >/dev/null
cleanup
trap - EXIT HUP INT TERM
echo "Native restart policies and final exit status passed for $project"
