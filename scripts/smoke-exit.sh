#!/bin/sh
set -eu

binary=${1-}
work=$(mktemp -d)
project="cc-exit-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
export COMPOSE_DISABLE_ENV_FILE=1
compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
cleanup() {
    compose down --remove-orphans -t 2 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat >"$work/compose.yaml" <<'YAML'
services:
  quick:
    image: alpine:3.22
    network_mode: none
    command: [sh, -ec, 'echo exit-proof; exit 37']
  worker:
    image: alpine:3.22
    network_mode: none
    command: [sh, -ec, 'echo reused; mkfifo /tmp/go; read -r status </tmp/go; echo finished; exit "$$status"']
  peer:
    image: alpine:3.22
    network_mode: none
    command: [sh, -ec, 'echo hidden; exec tail -f /dev/null']
    depends_on: [worker]
YAML

for option in --abort-on-container-exit --abort-on-container-failure; do
    result=0
    compose up --force-recreate --no-log-prefix "$option" quick >"$work/log" || result=$?
    [ "$result" = 37 ]
    grep -qx exit-proof "$work/log"
done
compose up -d worker
created=$(container inspect "$project-worker-1" | jq -er '.[0].configuration.creationDate')
trigger() {
    deadline=$(( $(date +%s) + 60 ))
    until container inspect "$project-peer-1" 2>/dev/null | jq -e '.[0].status.state == "running"' >/dev/null; do
        [ "$(date +%s)" -lt "$deadline" ] || return 1
    done
    compose exec -T worker sh -ec 'echo 41 >/tmp/go'
}
trigger &
signal=$!
result=0
compose up -t 2 --exit-code-from worker --no-attach peer --no-log-prefix --timestamps worker peer >"$work/log" || result=$?
wait "$signal"
[ "$result" = 41 ] || { cat "$work/log"; exit 1; }
grep -Eq '^[0-9-]+T[0-9:.]+Z finished$' "$work/log"
if grep -q hidden "$work/log"; then exit 1; fi
[ "$created" = "$(container inspect "$project-worker-1" | jq -er '.[0].configuration.creationDate')" ]
[ -z "$(compose ps -q)" ]
compose ps -a --format json worker | jq -e '.ExitCode == 41' >/dev/null
echo "Native foreground exit, filtered logs and service reuse passed for $project"
