#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
binary=${1-}
project="cc-files-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
export COMPOSE_DISABLE_ENV_FILE=1 TEST_TOKEN=mount-proof
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS HOOK_UNSET INCLUDED_MESSAGE
work=$(mktemp -d)
watcher=
compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}

stop_watch() {
    if [ -n "$watcher" ]; then
        kill -TERM "$watcher" 2>/dev/null || :
        wait "$watcher" 2>/dev/null || :
        watcher=
    fi
}

cleanup() {
    stop_watch
    compose down --remove-orphans -v --timeout 2 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}

await_guest() {
    deadline=$(( $(date +%s) + 20 ))
    until container exec "$project-web-1" sh -ec "$1" >/dev/null 2>&1; do
        if ! kill -0 "$watcher" 2>/dev/null || [ "$(date +%s)" -ge "$deadline" ]; then
            cat "$work/watch.log" >&2
            echo "Watch did not satisfy guest check $1" >&2
            exit 1
        fi
    done
}

cp Tests/Fixtures/Smoke/files.yaml "$work/compose.yaml"
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$work/assets/subdir" "$work/component"
printf 'configs: {included: {environment: INCLUDED_MESSAGE}}\n' > "$work/component/compose.yaml"
printf 'INCLUDED_MESSAGE=from-component\n' > "$work/component/values.env"
echo first > "$work/assets/subdir/message.txt"
echo ignored > "$work/assets/token.private"
compose --env-file /dev/null config --quiet
compose config --format json | jq -e '
    .configs.included.environment == "INCLUDED_MESSAGE" and
    (.jobs.print.env_file[0].path | endswith("/manual.env")) and
    (.jobs.print.label_file[0] | endswith("/manual.labels"))
' >/dev/null
compose up -d
[ "$(compose exec -T web cat /scratch/started)" = welcome ]
[ "$(compose exec -T web cat /included)" = from-component ]
[ "$(compose exec -T -e HOOK_INHERITED=exec web printenv HOOK_INHERITED)" = exec ]
compose exec -T -e HOOK_UNSET web sh -ec 'test -z "${HOOK_UNSET+x}"'
[ "$(compose exec -T web printenv HOOK_INHERITED)" = original ]
[ "$(compose exec -T web cat /run/secrets/token)" = "$TEST_TOKEN" ]
compose exec -T web sh -ec 'echo preserved > /scratch/data'
export TEST_TOKEN=rotated
compose up -d --timeout 2
[ "$(compose exec -T web cat /run/secrets/token)" = "$TEST_TOKEN" ]
[ "$(compose exec -T web cat /scratch/stopped)" = stopped ]
[ "$(compose exec -T web cat /scratch/data)" = preserved ]
disk=$(container inspect "$project-web-1" | jq -er '.[0].configuration.mounts[] |
    select(.destination == "/scratch") | .type.volume.name')
if [ -n "$binary" ]; then set -- "$binary"; else set -- container compose; fi
"$@" -p "$project" -f "$work/compose.yaml" watch --no-up web >"$work/watch.log" 2>&1 &
watcher=$!
await_guest 'grep -qx first /app/subdir/message.txt && test ! -e /app/token.private'
echo second > "$work/assets/subdir/message.txt"
await_guest 'grep -qx second /app/subdir/message.txt && test -s /scratch/reloads'
rm "$work/assets/subdir/message.txt"
await_guest 'test ! -e /app/subdir/message.txt && sed -n 2p /scratch/reloads | grep -qx updated'
mkdir -p "$work/assets/unpopulated/nested" "$work/assets/preserve"
echo tracked > "$work/assets/preserve/tracked"
await_guest 'test -d /app/unpopulated/nested && grep -qx tracked /app/preserve/tracked'
compose exec -T web sh -ec 'echo guest-only >/app/preserve/local'
rm -r "$work/assets/unpopulated" "$work/assets/preserve"
await_guest 'test ! -e /app/unpopulated && test ! -e /app/preserve/tracked && grep -qx guest-only /app/preserve/local'
echo first > "$work/assets/transition"
await_guest 'grep -qx first /app/transition'
rm "$work/assets/transition"
mkdir -p "$work/assets/transition/empty"
await_guest 'test -d /app/transition/empty'
rm -r "$work/assets/transition"
await_guest 'test ! -e /app/transition'
echo last > "$work/assets/transition"
await_guest 'grep -qx last /app/transition'
stop_watch
printf 'JOB_SOURCE=manual\n' > "$work/manual.env"
printf 'example.source=job\n' > "$work/manual.labels"
result=0
compose run --rm -T print > "$work/job.log" || result=$?
[ "$result" = 31 ]
if grep -qx prepare "$work/job.log"; then
    echo 'Dependency output appeared in the job stream' >&2
    exit 1
fi
"$@" -p "$project" logs --no-log-prefix init | grep -x prepare
grep -x run-job "$work/job.log"
if compose --profile checks run --rm -T init >"$work/check.log" 2>&1; then
    echo "The enabled prerequisite ran without checks.env" >&2
    exit 1
fi
grep -q 'checks.env' "$work/check.log"
printf 'CHECK_SOURCE=enabled\n' > "$work/checks.env"
compose --profile checks run --rm -T init | grep -x prepare
"$@" -p "$project" logs --no-log-prefix check | grep -x checked
compose down --remove-orphans -v --timeout 2
container list --all --format json | jq -e --arg project "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null
container volume list --format json | jq -e --arg disk "$disk" 'all(.[]; .id != $disk)' >/dev/null
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native hooks, files, watch and jobs passed for $project"
