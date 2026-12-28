#!/bin/sh
set -eu

binary=${1-}
work=$(mktemp -d)
project="cc-provider-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-10)"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
export COMPOSE_PROVIDER_EXECUTABLES DEBUG_PROVIDER_DIR="$work" UPSTREAM="$project-upstream"
COMPOSE_PROVIDER_EXECUTABLES=$(jq -cn --arg file "$work/provider" '{fixture:$file}')

invoke() {
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
compose() { invoke -p "$project" -f "$work/compose.yaml" "$@"; }
cleanup() {
    compose down --remove-orphans -t 2 || :
    if container inspect "$UPSTREAM" >/dev/null 2>&1; then
        container delete -f "$UPSTREAM" || :
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat > "$work/provider" <<'PROVIDER'
#!/bin/sh
set -eu
[ "$1" = compose ]
if [ "$2" = metadata ]; then
    echo '{"up":{},"down":{}}'
    exit 0
fi
[ "$4" = database ]
printf '%s\n' "$3" >>"$DEBUG_PROVIDER_DIR/actions"
case "$3" in
    up)
        echo '{"type":"get-relay-info"}'
        IFS= read -r reply
        network=$(printf '%s\n' "$reply" | jq -er '.networks[0].name')
        printf '%s\n' "$network" >"$DEBUG_PROVIDER_DIR/network"
        if ! container inspect "$UPSTREAM" >/dev/null 2>&1; then
            container run -d --name "$UPSTREAM" --network "$network" --memory 256M busybox:1.37.0 \
                sh -ec 'mkdir /www; echo reached-provider >/www/index.html; exec busybox httpd -f -h /www -p 8090' >&2
        fi
        address=$(container inspect "$UPSTREAM" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
        printf '{"type":"publish-endpoint","message":"8080=%s:8090"}\n' "$address"
        echo '{"type":"setenv","message":"URL=http://database:8080/"}'
        echo '{"type":"rawsetenv","message":"ZONE=west"}'
        ;;
    down)
        if container inspect "$UPSTREAM" >/dev/null 2>&1; then
            container delete -f "$UPSTREAM" >&2
        fi
        ;;
    *) exit 2 ;;
esac
PROVIDER
chmod 700 "$work/provider"
cat > "$work/compose.yaml" <<'YAML'
services:
  database:
    provider: {type: fixture}
  client:
    image: alpine:3.22
    command: [tail, -f, /dev/null]
    mem_limit: 256m
    depends_on: [database]
YAML

compose config -q
compose --dry-run up -d client
[ ! -f "$work/actions" ]
compose up -d client
[ "$(compose exec -T client sh -ec 'test "$ZONE" = west; wget -T 10 -qO- "$DATABASE_URL"')" = reached-provider ]
created=$(container inspect "$project-database-1" | jq -er '.[0].configuration.creationDate')
compose up -d client
[ "$created" = "$(container inspect "$project-database-1" | jq -er '.[0].configuration.creationDate')" ]
[ "$(compose exec -T client wget -T 10 -qO- http://database:8080/)" = reached-provider ]
invoke -p "$project" down -t 2
[ "$(cat "$work/actions")" = "$(printf 'up\nup\ndown')" ]
container list -a --format json | jq -e --arg p "$project-" 'all(.[]; .id | startswith($p) | not)' >/dev/null
container network list --format json | jq -e --arg n "$(cat "$work/network")" --arg p "$project" \
    'all(.[]; .id != $n and .configuration.labels["com.docker.compose.project"] != $p)' >/dev/null
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native provider relay, environment and inventory teardown passed for $project"
