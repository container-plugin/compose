#!/bin/sh
set -eu

binary=${1-}
project="cc-bind-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
invoke() {
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
compose() { invoke -p "$project" -f "$work/compose.yaml" "$@"; }
other() { invoke -p "$project-peer" -f "$work/other.yaml" "$@"; }
cleanup() {
    status=$?
    other down -v -t 2 || status=1
    compose down -v -t 2 || status=1
    rm -rf "$work"
    exit "$status"
}
cat >"$work/compose.yaml" <<'YAML'
services:
  seeded:
    image: alpine:3.22
    network_mode: none
    pull_policy: never
    command: [tail, -f, /dev/null]
    volumes:
      - {type: volume, source: generated, target: /etc/ssl, read_only: true, volume: {subpath: child}}
      - {type: volume, source: untouched, target: /etc/apk, volume: {nocopy: true}}
      - ./plain:/etc/terminfo
      - ./pair:/tree
      - ./pair/token:/standalone:ro
    configs: [settings]
  writer:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes: [shared:/data]
  consumer:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes_from: [writer:ro]
configs:
  settings: {file: ./pair/message}
volumes:
  generated: {driver: local, driver_opts: {type: none, o: bind, device: ./seed}}
  untouched: {driver: local, driver_opts: {type: none, o: bind, device: ./empty}}
  shared:
    driver: local
    driver_opts: {type: none, o: bind, device: ./files}
YAML
cat >"$work/other.yaml" <<YAML
services:
  reader:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes:
      - {type: volume, source: foreign, target: /shared, read_only: true, volume: {subpath: child}}
volumes:
  foreign: {external: true, name: ${project}_shared}
YAML
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$work/files/child" "$work/seed/child" "$work/empty" "$work/plain" "$work/pair"
echo first >"$work/pair/token"
echo config >"$work/pair/message"
compose --dry-run up -d
test "$(stat -f %l "$work/pair/token")" = 1
test -z "$(compose volumes -q)"
test -z "$(ls -A "$work/seed/child")"
compose create seeded
test -s "$work/seed/child/openssl.cnf"
test "$(readlink "$work/seed/child/cert.pem")" = certs/ca-certificates.crt
test -z "$(ls -A "$work/empty")"
test -z "$(ls -A "$work/plain")"
test ! -e "$work/seed/openssl.cnf"
compose start seeded
compose exec -T seeded sh -ec 'test -s /etc/ssl/cert.pem && ! touch /etc/ssl/check 2>/dev/null'
compose exec -T seeded sh -ec '
    test "$(cat /tree/token)" = first
    test "$(cat /standalone)" = first
    test "$(cat /settings)" = config
    ! touch /standalone 2>/dev/null
    echo second-longer-value >/tree/token'
test "$(cat "$work/pair/token")" = second-longer-value
compose exec -T seeded sh -ec '
    test "$(stat -c %s /standalone)" = "$(stat -c %s /tree/token)"
    cmp /tree/token /standalone'
echo live >"$work/pair/message"
compose exec -T seeded cat /settings | cmp - "$work/pair/message"
compose stop -t 2 seeded
compose cp seeded:/standalone "$work/from-stopped"
cmp "$work/pair/token" "$work/from-stopped"
echo replacement >"$work/replacement"
mv "$work/replacement" "$work/pair/token"
if compose cp seeded:/standalone - >"$work/wrong.tar" 2>"$work/wrong.log"; then exit 1; fi
test ! -s "$work/wrong.tar"
compose up -d seeded
compose exec -T seeded cat /standalone | cmp - "$work/pair/token"
echo user-content >"$work/seed/child/openssl.cnf"
rm "$work/seed/child/cert.pem"
compose create --force-recreate seeded
test "$(cat "$work/seed/child/openssl.cnf")" = user-content
test ! -L "$work/seed/child/cert.pem"
compose up -d --scale writer=2 writer consumer
compose exec -T --index 1 writer sh -ec 'echo first >/data/child/proof'
compose exec -T --index 2 writer sh -ec 'echo second >>/data/child/proof'
printf 'first\nsecond\n' | cmp - "$work/files/child/proof"
compose exec -T consumer cat /data/child/proof | cmp - "$work/files/child/proof"
if compose exec -T consumer touch /data/readonly 2>/dev/null; then exit 1; fi
test "$(compose volumes -q consumer)" = "${project}_shared"
container volume list --format json | jq -e --arg name "${project}_shared" \
    'all(.[]; .id != $name)' >/dev/null
other up -d
other exec -T reader cat /shared/proof | cmp - "$work/files/child/proof"
compose down -v -t 2
test "$(compose volumes -q)" = "${project}_shared"
other down -v -t 2
compose down -v -t 2
test -z "$(compose volumes -q)"
printf 'first\nsecond\n' | cmp - "$work/files/child/proof"
test "$(cat "$work/seed/child/openssl.cnf")" = user-content
test "$(stat -f %l "$work/pair/token")" = 1
test "$(stat -f %l "$work/pair/message")" = 1
echo "Named bind volumes, independent writers, read-only inheritance and external reuse passed for $project"
