#!/bin/sh
set -eu

binary=${1-}
project="cc-native-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS CC_GONE

compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}

cleanup() {
    result=$?
    compose down -v --remove-orphans --timeout 1 || result=1
    rm -rf "$work"
    exit "$result"
}

mkdir "$work/dir:one,two=three" "$work/other"
printf greeting > "$work/dir:one,two=three/source"
printf single > "$work/other/src:one,two=three"
cat > "$work/compose.yaml" <<'YAML'
services:
  web:
    image: alpine:3.22
    mem_limit: 256m
    cpu_count: 2
    cpus: 1
    hostname: chosen
    labels: {test.rule: '=left=right='}
    user: '1000:1001'
    group_add: [audio, dialout, '33', '18']
    environment: {CC_GONE: present, TEST_VALUE: service}
    command: [tail, -f, /dev/null]
    post_start:
      - command: [sh, -ec, 'test "$$TEST_VALUE" = hook; test -z "$${CC_GONE+x}"; touch /tmp/hook']
        environment: [TEST_VALUE=hook, CC_GONE]
  paths:
    image: alpine:3.22
    network_mode: none
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    volumes:
      - {type: bind, source: './dir:one,two=three', target: '/dir:1,2=3', read_only: true}
      - {type: bind, source: './other/src:one,two=three', target: '/file:1,2=3', read_only: true}
      - {type: volume, source: data, target: '/data:1,2=3', volume: {nocopy: true}}
      - {type: tmpfs, target: '/scratch:1,2=3', tmpfs: {size: 64k, mode: '0700'}}
    configs:
      - {source: hello, target: '/config:1,2=3'}
    secrets:
      - {source: token, target: '/secret:1,2=3'}
configs: {hello: {content: 'hi'}}
secrets: {token: {file: './other/src:one,two=three'}}
volumes: {data: {}}
YAML

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
compose up -d --wait
container inspect "$project-web-1" | jq -e '.[0].configuration |
    .labels["test.rule"] == "=left=right=" and .initProcess.supplementalGroups == [18,20,33]' >/dev/null
compose exec -T web sh -ec '
    test "$(id -u):$(id -g)" = 1000:1001
    test "$(hostname)" = chosen
    test "$(cat /sys/devices/system/cpu/online)" = 0-1
    test "$(cat /sys/fs/cgroup/cpu.max)" = "100000 100000"
    test -f /tmp/hook
    for group in 18 20 33; do case " $(id -G) " in *" $group "*) ;; *) exit 1 ;; esac; done'
compose exec -T -e TEST_VALUE=exec -e CC_GONE web sh -ec '
    test "$TEST_VALUE" = exec; test -z "${CC_GONE+x}"'
compose exec -T web sh -ec 'test "$TEST_VALUE" = service; test "$CC_GONE" = present'

compose exec -T paths sh -ec '
    test "$(printenv HOSTNAME)" = "$(hostname)"
    test "$(cat /dir:1,2=3/source)" = greeting
    test "$(cat /file:1,2=3)" = single
    test "$(cat /config:1,2=3)" = hi
    test "$(cat /secret:1,2=3)" = single
    test "$(stat -c %a /scratch:1,2=3)" = 700
    test "$(df -Pk /scratch:1,2=3 | tail -1 | tr -s " " | cut -d " " -f2)" = 64
    echo working >/data:1,2=3/marker
    touch /scratch:1,2=3/gone'
compose restart -t 1 paths
compose exec -T paths sh -ec '
    test "$(cat /data:1,2=3/marker)" = working; test ! -f /scratch:1,2=3/gone'
echo "Native launch, exec and mounts passed"
