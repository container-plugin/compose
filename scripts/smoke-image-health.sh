#!/bin/sh
set -eu

binary=${1-}
project="cc-health-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
cleanup() {
    status=$?
    compose down --timeout 2 || status=1
    if container image inspect "$project:probe" >/dev/null 2>&1; then
        container image delete "$project:probe" || status=1
    fi
    rm -rf "$work"
    exit "$status"
}
cat >"$work/Dockerfile" <<'DOCKERFILE'
FROM docker.io/library/alpine:3.22
HEALTHCHECK --interval=1s --timeout=10s --retries=5 CMD printf probe-output >&2; test -f /tmp/ready
CMD ["sh", "-c", "touch /tmp/ready; printf 'complete\\npartial'; exec tail -f /dev/null"]
DOCKERFILE
cat >"$work/compose.yaml" <<YAML
services:
  db:
    image: $project:probe
    build: .
    pull_policy: never
    network_mode: none
    healthcheck: {interval: 250ms}
    logging: {driver: json-file, options: {max-size: "150", max-file: "5"}}
  web:
    image: $project:probe
    pull_policy: never
    network_mode: none
    healthcheck: {disable: true}
    depends_on: {db: {condition: service_healthy}}
YAML
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
compose build db
compose up --no-build --wait --wait-timeout 30
compose ps --format json db | jq -e '.Health == "healthy"' >/dev/null
compose ps --format json web | jq -e '.State == "running" and .Health == ""' >/dev/null
compose restart --timeout 2 db
compose up --no-build --wait --wait-timeout 30 db
compose stop -t 2
compose logs --no-log-prefix db >"$work/log" 2>"$work/diagnostics"
printf 'complete\npartial\ncomplete\npartial\n' | cmp - "$work/log"
if grep -q probe-output "$work/diagnostics"; then exit 1; fi
compose events --since 10m --until=-1s --json db >"$work/events"
jq -es '
    def count($name): map(select(.action == $name)) | length;
    count("start") == 2 and count("die") == 2 and count("health_status: healthy") == 2
' "$work/events" >/dev/null || { cat "$work/events" >&2; exit 1; }
echo "Inherited health checks, dependency readiness, log rotation and events passed for $project"
