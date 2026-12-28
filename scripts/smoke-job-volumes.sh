#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-job-volumes-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1 SOURCE_DIR=initial
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
registered() { timeout -k 1s 30s container compose -p "$project" "$@"; }
compose() { registered -f "$work/compose.yaml" "$@"; }
fail() { echo "$*" >&2; exit 1; }
cleanup() {
    compose down -v -t 2 || registered down -v -t 2 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/initial" "$work/replacement" "$work/output"
printf '%s\n' initial >"$work/initial/marker"
printf '%s\n' replacement >"$work/replacement/marker"
write_model() {
    {
        cat <<'YAML'
services:
  source:
    image: busybox:1.37.0
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes: ["./${SOURCE_DIR}:/shared"]
jobs:
  copy:
    image: busybox:1.37.0
    network_mode: none
    volumes: [./output:/output]
YAML
        printf '    volumes_from: [%s]\n' "$1"
        cat <<'YAML'
    command:
      - sh
      - -ec
      - |
        if touch /shared/unexpected-write; then exit 1; fi
        cp /shared/marker /output/result.tmp
        mv /output/result.tmp /output/result
    triggers:
      manual: false
      schedule:
        - cron: "* * * * *"
          timezone: UTC
YAML
    } >"$work/compose.yaml"
}

write_model "source:ro, source:rw"
if compose create >"$work/conflict" 2>&1; then
    fail "Expected overlapping inherited mounts to be rejected"
fi
grep -F "more than one volumes_from mount targets '/shared'" "$work/conflict"
containers=$(registered ps -a -q)
[ -z "$containers" ] || fail "Expected mount conflicts to be rejected before creating $project"

write_model "source:ro"
compose --dry-run up -d
compose create
compose ps -a --format json source |
    jq -es 'length == 1 and .[0].Service == "source" and .[0].State == "created"' >/dev/null ||
    fail "Expected the first create to register the job and create a stopped source"
SOURCE_DIR=replacement compose up -d --force-recreate source
if ! timeout -k 1s 90s swift scripts/wait-for-job-output.swift "$work/output" result; then
    registered ps -a || :
    fail "Expected the scheduled job to read the replaced source for $project"
fi
[ "$(cat "$work/output/result")" = replacement ] || fail "Scheduled job read the original mount"
[ ! -e "$work/initial/unexpected-write" ] && [ ! -e "$work/replacement/unexpected-write" ] ||
    fail "Inherited mount was writable"

compose down -v -t 2
containers=$(registered ps -a -q)
[ -z "$containers" ] || fail "Expected down to remove the containers for $project"
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Scheduled job inherited the replacement service mount read-only for $project"
