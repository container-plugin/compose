#!/bin/sh
set -eu

binary=
image=alpine:3.22
endpoint=
usage() {
    printf 'Usage: %s [--endpoint LOCAL_URL] [/path/to/compose [local-shell-image]]\n' "$0" >&2
    exit 2
}
if [ "${1-}" = --endpoint ]; then
    [ "$#" -ge 2 ] && [ -n "$2" ] || usage
    endpoint=$2
    shift 2
fi
[ "$#" -le 2 ] || usage
if [ "$#" -gt 0 ]; then
    binary=$1
    image=${2:-$image}
    case "$binary" in
        /*) ;;
        *) binary="$PWD/$binary" ;;
    esac
    [ -x "$binary" ] || usage
fi
directory=$(mktemp -d "${TMPDIR:-/tmp}/compose-models.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
trap 'exit 1' HUP INT TERM
project="cc-models-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"

export COMPOSE_MODEL_RUNNER="$directory/docker-model"
export COMPOSE_MODEL_SMOKE_LOG="$directory/model.log"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_MODEL_ENDPOINT COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

cat > "$COMPOSE_MODEL_RUNNER" <<'RUNNER'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$COMPOSE_MODEL_SMOKE_LOG"
case "$1" in
    status) printf '%s\n' '{"endpoint":"https://models.example.test/v1"}' ;;
    ls) printf '%s\n' '[]' ;;
    docker-cli-plugin-metadata) printf '%s\n' '{"Version":"v1.0.6"}' ;;
    pull | configure) ;;
    *) exit 1 ;;
esac
RUNNER
chmod 700 "$COMPOSE_MODEL_RUNNER"

cat > "$directory/compose.yaml" <<YAML
services:
  app:
    image: "$image"
    network_mode: none
    models:
      assistant:
        endpoint_var: INFERENCE_URL
models:
  assistant:
    model: ai/model-smoke
    context_size: 1024
    runtime_flags: [--threads, "2"]
YAML

compose() {
    if [ -n "$binary" ]; then
        "$binary" -p "$project" -f "$directory/compose.yaml" "$@"
    else
        container compose -p "$project" -f "$directory/compose.yaml" "$@"
    fi
}
[ "$(compose config --models)" = ai/model-smoke ]
compose --dry-run run --detach --rm --pull never -T app true
[ ! -e "$COMPOSE_MODEL_SMOKE_LOG" ]
observed=$(compose run --rm --pull never -T app sh -c '
    printf "%s\n" "$ASSISTANT_MODEL" "$INFERENCE_URL"
')
[ "$observed" = "$(printf 'ai/model-smoke\nhttps://models.example.test/v1')" ]
expected=$(printf '%s\n' 'status --json' 'ls --json' docker-cli-plugin-metadata \
    'pull -- ai/model-smoke' 'configure --context-size 1024 ai/model-smoke -- --threads 2')
[ "$(cat "$COMPOSE_MODEL_SMOKE_LOG")" = "$expected" ]
printf 'Native model environment passed for %s\n' "$project"

if [ -n "$endpoint" ]; then
    sed 's/network_mode: none/network_mode: bridge/' "$directory/compose.yaml" > "$directory/connected.yaml"
    mv "$directory/connected.yaml" "$directory/compose.yaml"
    unset COMPOSE_MODEL_RUNNER
    export COMPOSE_MODEL_ENDPOINT="$endpoint"
    compose run --rm --pull never -T app sh -ec '
        test "$ASSISTANT_MODEL" = ai/model-smoke
        wget -q -T 5 -O /dev/null "${INFERENCE_URL%/}/models"
    '
    [ "$(cat "$COMPOSE_MODEL_SMOKE_LOG")" = "$expected" ]
    printf 'Native guest reached the local model endpoint for %s\n' "$project"
fi
