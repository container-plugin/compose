#!/bin/sh
set -eu

binary=${1-}
project="cc-declared-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
work=$(mktemp -d)
image="$project:demo"
original=
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
cleanup() {
    result=$?
    compose down -v --remove-orphans -t 2 || result=1
    if [ -n "$original" ] && container volume inspect "$original" 2>/dev/null |
        jq -e --arg owner "$project" '.[0].configuration.labels["com.docker.compose.project"] == $owner' >/dev/null; then
        container volume delete -- "$original" || result=1
    fi
    if container image inspect "$image" >/dev/null 2>&1; then container image delete "$image" || result=1; fi
    rm -rf "$work"
    exit "$result"
}
volume() {
    container inspect "$project-worker-1" |
        jq -er '.[0].configuration.mounts | map(select(.destination == "/data")) | select(length == 1) | .[0].type.volume.name'
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/replacement"
echo from-host >"$work/replacement/file"
cat >"$work/Dockerfile" <<'FILE'
FROM docker.io/library/alpine:3.22
ENV HOSTNAME=from-image
RUN mkdir -p /data/sub && echo seed >/data/sub/original && ln -s sub/original /data/ref && ln /data/sub/original /data/hard && chown -Rh 73:81 /data && chmod 2750 /data && chmod 640 /data/sub/original
VOLUME ["/data"]
CMD ["tail", "-f", "/dev/null"]
FILE
cat >"$work/compose.yaml" <<YAML
services:
  worker: &base
    image: $image
    network_mode: none
    pull_policy: never
  explicit:
    <<: *base
    volumes: [./replacement:/data:ro]
  prepared:
    <<: *base
    pre_start:
      - image: alpine:3.22
        command: [sh, -ec, 'test -L /data/ref && echo initialized >>/data/marker']
        per_replica: true
  temporary:
    image: alpine:3.22
    network_mode: none
    command: [tail, -f, /dev/null]
    pre_start:
      - image: $image
        command: [sh, -ec, 'grep -q " /data " /proc/self/mountinfo && test -L /data/ref']
YAML
container build --progress plain -t "$image" "$work"
helper=docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
if ! container image inspect "$helper" >/dev/null 2>&1; then
    container image pull --platform linux/arm64 --progress none "$helper"
fi
compose up -d worker
original=$(volume)
compose exec -T worker sh -ec '
    test "$(printenv HOSTNAME)" = from-image
    test "$(cat /data/ref)" = seed
    test "$(stat -c %a:%u:%g /data)" = 2750:73:81
    test "$(stat -c %a:%u:%g /data/ref)" = 777:73:81
    test "$(stat -c %a:%u:%g /data/sub/original)" = 640:73:81
    test "$(stat -c %i /data/hard)" = "$(stat -c %i /data/sub/original)"
    echo changed >/data/hard
'
compose up --force-recreate -d worker
test "$(volume)" = "$original"
test "$(compose exec -T worker cat /data/ref)" = changed
compose up -d -V worker
test "$(volume)" != "$original"
test "$(compose exec -T worker cat /data/ref)" = seed
container volume inspect "$original" >/dev/null
compose run --rm -T --no-deps explicit sh -ec 'test "$(cat /data/file)" = from-host && test ! -e /data/ref'
compose run --rm -T --no-deps worker sh -ec 'grep -q " /data " /proc/self/mountinfo && test -L /data/ref'
compose run --rm -T --no-deps -v "$work/replacement:/data:ro" worker cat /data/file | grep -qx from-host
compose up -d prepared temporary
test "$(compose exec -T prepared cat /data/marker)" = initialized
compose down -v -t 2
mkdir "$work/output"
cat >"$work/compose.yaml" <<YAML
jobs:
  check:
    image: $image
    network_mode: none
    pull_policy: never
    volumes: [./output:/output]
    command: [sh, -ec, 'grep -q " /data " /proc/self/mountinfo && test -L /data/ref && cat /data/ref >/output/seed']
    triggers:
      manual: false
      schedule: ["* * * * *"]
YAML
compose up -d
if ! swift "$(dirname "$0")/wait-for-job-output.swift" "$work/output" seed; then
    compose ps -a
    exit 1
fi
deadline=$(( $(date +%s) + 15 ))
while container list --all --format json | jq -e --arg owner "$project" \
    'any(.[]; .configuration.labels["com.docker.compose.project"] == $owner)' >/dev/null; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
        compose ps -a
        exit 1
    fi
done
test "$(cat "$work/output/seed")" = seed
compose down -v -t 2
container volume list --format json | jq -e --arg owner "$project" --arg kept "$original" '
    [.[] | select(.configuration.labels["com.docker.compose.project"] == $owner) | .configuration.name] == [$kept]
' >/dev/null
echo "Native image volumes, metadata, renewal, overrides, one-offs, init steps and schedules passed for $project"
