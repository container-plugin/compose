#!/bin/sh
set -eu

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
cd "$work"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME

container image list --format json | jq -er 'map(.configuration.name)' >local.json
for tag in 3.21 3.20 3.19 3.18; do
    candidate="docker.io/library/alpine:$tag"
    if jq -e --arg name "$candidate" 'index($name) == null' local.json >/dev/null; then
        image=$candidate
        break
    fi
done
if [ -z "${image:-}" ]; then
    echo 'The test needs one uncached Alpine tag from 3.18 through 3.21' >&2
    exit 1
fi

digest=$(docker buildx imagetools inspect "$image" --format '{{json .Manifest}}' | jq -er '.digest')
cat >compose.yaml <<YAML
services:
  app:
    image: $image
    pre_start: [{image: $image, command: [setup]}]
    volumes: [{type: image, source: $image, target: /assets}]
jobs:
  task: {image: $image, triggers: {manual: true}}
YAML
container compose config --resolve-image-digests --format json >resolved.json
container compose config --lock-image-digests --format json -o lock.json
jq -e --arg pin "$image@$digest" '
    .services.app.image == $pin and .services.app.pre_start[0].image == $pin and
    .services.app.volumes[0].source == $pin and .jobs.task.image == $pin' resolved.json >/dev/null
jq -e --arg pin "$image@$digest" '
    .services.app.image == $pin and (.services.app | has("pre_start") | not) and
    .services.app.volumes[0].source == $pin and .jobs.task.image == $pin' lock.json >/dev/null
container image list --format json | jq -e --arg name "$image" \
    'all(.[]; .configuration.name != $name)' >/dev/null
echo "Resolved and locked $image without pulling it. The digest matched Docker Buildx."
