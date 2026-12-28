#!/bin/sh
set -eu

binary=${1-}
project="cc-net-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
external="$project-shared"
foreign="$project-foreign"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1 SMOKE_SHARED_NETWORK="$external"
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

invoke() {
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
compose() { invoke -p "$project" -f "$work/compose.yaml" "$@"; }
other() { invoke -p "$foreign" -f "$work/foreign.yaml" "$@"; }
cleanup() {
    other down --remove-orphans --timeout 2 || :
    compose down --remove-orphans --timeout 2 || :
    container network delete "$external" || :
    rm -rf "$work"
}
addresses() {
    hosts=$(container exec "$project-$1-1" cat /etc/hosts) || return
    printf '%s\n' "$hosts" | awk -v name="$2" '
        { for (i=2; i<=NF; i++) if ($i == name) print $1 }
    ' | sort -u
}
count() { printf '%s\n' "$1" | awk 'NF { count++ } END { print count + 0 }'; }
fail() { echo "$*" >&2; exit 1; }
expect_addresses() {
    matches=$(addresses "$1" "$2") || fail "Could not read /etc/hosts from $1"
    actual=$(count "$matches")
    [ "$actual" = "$3" ] || fail "Expected $3 addresses for $2 in $1, got $actual"
}

await_addresses() {
    deadline=$(($(date +%s) + ${4:-10}))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        matches=$(addresses "$1" "$2") || fail "Could not read /etc/hosts from $1"
        [ "$(count "$matches")" = "$3" ] && return
    done
    fail "Timed out waiting for $3 addresses for $2 in $1"
}

cat >"$work/compose.yaml" <<'YAML'
services:
  db:
    image: busybox:1.37.0
    hostname: db-node
    domainname: internal.test
    mem_limit: 256m
    command: [sh, -ec, 'mkdir -p /www; echo ready >/www/index.html; exec busybox httpd -f -p 8080 -h /www']
    networks: {shared: {aliases: [schema]}}
  spare:
    image: alpine:3.23
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    networks: {shared: {aliases: [schema], use_service_name_alias: false}}
  client:
    image: alpine:3.23
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    links: [db:database]
    extra_hosts: {mac-host: host-gateway}
    networks: {shared: {gw_priority: 10}, private: {priority: 20}}
  isolated:
    image: alpine:3.23
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    links: [db:database]
    networks: [private]
networks:
  shared: {name: "${SMOKE_SHARED_NETWORK}", external: true}
  private: {internal: true}
YAML
cat >"$work/foreign.yaml" <<'YAML'
services:
  upstream:
    image: alpine:3.23
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    networks: {shared: {aliases: [upstream-alias]}}
networks:
  shared: {name: "${SMOKE_SHARED_NETWORK}", external: true}
YAML

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
container network create "$external"
compose up -d --scale db=2
for replica in 1 2; do
    compose exec -T --index "$replica" db sh -ec '
        test "$(hostname)" = db-node
        test "$(cat /etc/hostname)" = db-node
        test "$HOSTNAME" = db-node
        test "$(cat /proc/sys/kernel/domainname)" = internal.test
        test "$(hostname -f)" = db-node.internal.test'
done
expect_addresses client db-node 0
expect_addresses client db-node.internal.test 0
expect_addresses client schema 3
expect_addresses client database 2
expect_addresses client spare 0
expect_addresses isolated schema 0
expect_addresses isolated database 0
[ "$(compose exec -T client wget -qO- http://database:8080/)" = ready ] || fail "Link did not resolve"
gateway=$(compose exec -T client ip route show default | awk '$1 == "default" { print $3; exit }')
[ -n "$gateway" ] && [ "$(addresses client mac-host)" = "$gateway" ] || fail "Incorrect host-gateway"
[ "$(container inspect "$project-client-1" | jq -er '.[0].configuration.networks[0].network')" = "$external" ]     || fail "Incorrect default gateway attachment"

compose run -d -T --no-deps --use-aliases --name "$project-alias" db tail -f /dev/null
expect_addresses client schema 4
compose stop --timeout 2 db
expect_addresses client schema 2
expect_addresses client database 0
compose up -d --force-recreate --no-deps db
expect_addresses client database 1

other up -d upstream
await_addresses client upstream-alias 1
expect_addresses isolated upstream-alias 0
other stop --timeout 2 upstream
await_addresses client upstream-alias 0
other start upstream
await_addresses client upstream-alias 1
sed 's/upstream-alias/upstream-replacement/' "$work/foreign.yaml" >"$work/foreign-new.yaml"
mv "$work/foreign-new.yaml" "$work/foreign.yaml"
other up -d --force-recreate upstream
await_addresses client upstream-replacement 1
expect_addresses client upstream-alias 0
expect_addresses isolated upstream-replacement 0
other rm --force --stop upstream
await_addresses client upstream-replacement 0

status=0
{
    await_addresses client upstream-replacement 1 45
    expect_addresses isolated upstream-replacement 0
    printf 'observed\n'
} | other run -T --rm --no-deps --use-aliases --name "$foreign-task" upstream \
    busybox timeout 45 sh -ec 'read -r result; test "$result" = observed; exit 23' || status=$?
[ "$status" -eq 23 ] || fail "Expected attached one-off status 23, got $status"
inventory=$(container list --all --format json)
printf '%s\n' "$inventory" | jq -e --arg id "$foreign-task" '
    type == "array" and all(.[]; .id != $id)
' >/dev/null
await_addresses client upstream-replacement 0
echo "Native attached one-off alias disappeared after exit 23 for $project"

echo "Native shared aliases followed peer start, stop, replacement and removal for $project"
