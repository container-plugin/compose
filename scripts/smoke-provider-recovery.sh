#!/bin/sh
set -eu

project="cc-recovery-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1 COMPOSE_PROVIDER_EXECUTABLES
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROJECT_NAME COMPOSE_PROFILES COMPOSE_REMOVE_ORPHANS
COMPOSE_PROVIDER_EXECUTABLES=$(jq -cn --arg file "$work/provider" '{fixture:$file}')
cd "$work"

compose() {
    container compose -p "$project" -f definition.yaml "$@"
}

cleanup() {
    status=$?
    if [ -f registered ]; then
        compose down || status=1
    fi
    cd /
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat >provider <<'PROVIDER'
#!/bin/sh
set -eu
cd "$(dirname "$0")"
[ "$1" = compose ]
if [ "$2" = metadata ]; then
    printf '%s\n' '{"up":{},"down":{}}'
    exit 0
fi
[ "$4" = database ]
printf '%s\n' "$3" >>actions
case "$3" in
    up)
        touch registered
        if [ -f truncate ]; then
            printf '%s' '{"type":"debug"'
            exec 1>&-
            IFS= read -r reply || touch continued
        else
            printf '%s\n' '{"type":"get-service-config"}'
            IFS= read -r reply
            printf '%s\n' "$reply" >config.json
        fi
        ;;
    down) rm -f registered ;;
    *) exit 1 ;;
esac
PROVIDER
chmod 700 provider
printf '%s\n' 'services: {database: {provider: {type: fixture}}}' >definition.yaml
compose --progress json --dry-run up -d >output 2>progress
[ ! -s output ]
jq -es 'length > 0 and all(.[]; type == "object")' progress >/dev/null
[ ! -e actions ]
touch truncate
if compose create >output 2>diagnostic; then
    echo "Accepted a truncated provider message" >&2
    exit 1
fi
grep -q 'invalid provider JSON message' diagnostic
[ -e registered ]
[ ! -e continued ]
compose down
[ ! -e registered ]
rm truncate
compose up -d
[ -e registered ]
jq -e '.provider.type == "fixture"' config.json >/dev/null
container compose -p "$project" down
[ ! -e registered ]
printf 'up\ndown\nup\ndown\n' | cmp - actions
container list --all --format json | jq -e --arg p "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $p)' >/dev/null
container network list --format json | jq -e --arg p "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $p)' >/dev/null
echo "Provider dry run, malformed stream recovery, and inventory teardown passed for $project"
