#!/bin/sh
set -eu

binary=${1-}
project="cc-share-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
old_volume=
export COMPOSE_DISABLE_ENV_FILE=1 CC_SHARE_TOKEN=secret-proof
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
invoke() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
delete_old_volume() {
    if [ -n "$old_volume" ] && container volume list --format json | jq -e --arg id "$old_volume" 'any(.[]; .id == $id)' >/dev/null; then
        container volume inspect "$old_volume" | jq -e --arg project "$project" \
            '.[0].configuration.labels["com.docker.compose.project"] == $project' >/dev/null
        container volume delete -- "$old_volume"
    fi
    old_volume=
}
cleanup() {
    if container inspect "$project-seed" >/dev/null 2>&1; then
        container delete --force -- "$project-seed"
    fi
    invoke down -v --timeout 2 || echo "Cleanup failed for $project" >&2
    delete_old_volume
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat >"$work/compose.yaml" <<'YAML'
services:
  source:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes: [{type: volume, target: /scratch, read_only: true}]
    secrets:
      - token
      - {source: local, mode: '0640'}
    configs: [settings]
  relay:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes_from: [source:ro]
  consumer:
    image: docker.io/library/alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes_from: [relay:rw]
secrets:
  token: {environment: CC_SHARE_TOKEN}
  local: {file: ./local}
configs:
  settings: {content: config-proof}
YAML
printf original >"$work/local"
chmod 600 "$work/local"
volume_name() {
    container inspect "$project-$1-1" | jq -er '.[0].configuration.mounts[] |
        select(.destination == "/scratch" and (.options | index("ro"))) | .type.volume.name'
}
file_source() {
    container inspect "$project-$1-1" | jq -er '.[0].configuration.mounts[] |
        select(.destination == "/run/secrets/local" and (.options | index("ro"))) | .source'
}
check_guest() {
    container exec "$project-$1-1" /bin/sh -ec '
        test "$(cat /run/secrets/token)" = secret-proof
        test "$(cat /run/secrets/local)" = "$1"
        test "$(stat -c %a /run/secrets/local)" = 440
        test "$(cat /settings)" = config-proof
        test -d /scratch
    ' proof "$2"
}

invoke create
old_volume=$(volume_name source)
container run --rm --name "$project-seed" --network none --no-dns \
    --mount "type=volume,target=/scratch,source=$old_volume" \
    docker.io/library/alpine:3.22 /bin/sh -ec 'printf old-volume >/scratch/marker'
invoke up -d
for service in relay consumer; do
    [ "$(volume_name "$service")" = "$old_volume" ]
    check_guest "$service" original
    [ "$(container exec "$project-$service-1" cat /scratch/marker)" = old-volume ]
done
[ "$(file_source source)" != "$(file_source relay)" ]
[ "$(file_source relay)" != "$(file_source consumer)" ]

for service in source relay consumer; do
    mount=$(file_source "$service")
    [ "$(find "$(dirname "$mount")" -type f -print)" = "$mount" ]
done

invoke --dry-run up -d -V
[ "$(volume_name source)" = "$old_volume" ]
if invoke up -d -V source >"$work/rejected" 2>&1; then
    echo "Expected partial renewal to fail" >&2
    exit 1
fi
rg -q 'would keep using it' "$work/rejected"
[ "$(volume_name source)" = "$old_volume" ]

printf changed >"$work/local"
invoke up -d source
check_guest source changed
check_guest relay original
check_guest consumer original
invoke up -d --no-deps --force-recreate relay
check_guest relay changed
invoke up -d --no-deps --force-recreate consumer
check_guest consumer changed

invoke up -d -V
fresh=$(volume_name source)
[ "$fresh" != "$old_volume" ]
for service in source relay consumer; do
    [ "$(volume_name "$service")" = "$fresh" ]
    check_guest "$service" changed
    container exec "$project-$service-1" test ! -e /scratch/marker
done
invoke down -v
container volume list --format json | jq -e --arg fresh "$fresh" --arg old "$old_volume" \
    'all(.[]; .id != $fresh) and any(.[]; .id == $old)' >/dev/null
delete_old_volume
printf '%s\n' "Shared volume renewal and staged file inheritance verified in Alpine 3.22"
