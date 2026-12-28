#!/bin/sh
set -eu

binary=${1-}
project="cc-initvol-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
helper=docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
cleanup() {
    compose down -v -t 2 --remove-orphans || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cat >"$work/compose.yaml" <<'YAML'
services:
  app:
    image: alpine:3.22
    network_mode: none
    command: [tail, -f, /dev/null]
    tmpfs:
      - /cache:noatime,nodiratime,sync,dirsync
      - /cache-reset:noatime,atime,nodiratime,diratime,strictatime,nostrictatime,relatime,norelatime,sync,async
      - /cache-strict:strictatime,nr_inodes=64,nr_blocks=32
      - /cache-control
    volumes:
      - ssl:/etc/ssl
      - type: volume
        source: packages
        target: /etc/apk
        volume: {nocopy: true}
      - type: volume
        source: names
        target: /data/a,b=c
        volume: {nocopy: true}
      - type: tmpfs
        target: /scratch:rw
        tmpfs: {size: 2m, mode: '0700'}
      - type: tmpfs
        target: /scratch:ro
        tmpfs: {mode: '0555'}
        read_only: true
  once:
    image: alpine:3.22
    network_mode: none
    volumes:
      - type: volume
        target: /etc/ssl
        read_only: true
volumes:
  ssl: {}
  packages: {}
  names: {}
YAML
compose --dry-run create app
if container volume inspect "${project}_ssl" >/dev/null 2>&1; then exit 1; fi
if ! container image inspect "$helper" >/dev/null 2>&1; then
    container image pull --platform linux/arm64 --progress none "$helper"
fi
compose create --pull never app
if container inspect "$project-app-1" | jq -e '.[0].status.startedDate != null' >/dev/null; then
    echo "create started the service" >&2
    exit 1
fi
container run --rm --network none --no-dns --progress none \
    --volume "${project}_ssl:/ssl:ro" --volume "${project}_packages:/packages:ro" \
    alpine:3.22 sh -ec '
        cmp /ssl/openssl.cnf /etc/ssl/openssl.cnf
        test "$(stat -c %u:%g:%a /ssl)" = "$(stat -c %u:%g:%a /etc/ssl)"
        test "$(stat -c %u:%g:%a /ssl/openssl.cnf)" = "$(stat -c %u:%g:%a /etc/ssl/openssl.cnf)"
        test "$(readlink /ssl/cert.pem)" = certs/ca-certificates.crt
        test -s /ssl/cert.pem
        test ! -e /packages/repositories
    '
compose up -d app
mount_check=$(cat <<'AWK'
    function has(options, flag) { return index("," options ",", "," flag ",") > 0 }
    $5 ~ /^\/cache(-reset|-strict|-control)?$/ {
        for (i = 7; i <= NF && $i != "-"; i++) {}
        if ($(i + 1) != "tmpfs") next
        super = $(i + 3)
        print
        if ($5 == "/cache")
            flags = has($6, "noatime") && has($6, "nodiratime") &&
                has(super, "sync") && has(super, "dirsync")
        if ($5 == "/cache-reset")
            reset = has($6, "relatime") && !has($6, "noatime") &&
                !has($6, "nodiratime") && !has(super, "sync")
        if ($5 == "/cache-strict")
            strict = !has($6, "relatime") && !has($6, "noatime") &&
                has(super, "nr_inodes=64") && super ~ /(^|,)size=(128|512|2048)k(,|$)/
        if ($5 == "/cache-control")
            control = has($6, "relatime") && !has($6, "noatime")
    }
    END { exit !(flags && reset && strict && control) }
AWK
)
compose exec -T app awk "$mount_check" /proc/self/mountinfo
compose exec -T app sh -ec '
    echo retained > /data/a,b=c/marker
    test "$(stat -c %a /scratch:rw)" = 700
    test "$(stat -c %a /scratch:ro)" = 555
    grep -q "^tmpfs /scratch:rw tmpfs .*size=2048k" /proc/mounts
    touch /scratch:rw/marker
    if touch /scratch:ro/marker 2>/dev/null; then exit 1; fi
'
compose exec -T app sh -ec 'echo custom >/etc/ssl/openssl.cnf; rm /etc/ssl/cert.pem'
compose up --force-recreate -d app
compose exec -T app sh -ec 'test "$(cat /data/a,b=c/marker)" = retained; test ! -e /scratch:rw/marker'
compose exec -T app sh -ec 'test "$(cat /etc/ssl/openssl.cnf)" = custom; test ! -e /etc/ssl/cert.pem'
compose run --rm --no-deps -T once sh -ec '
    test -s /etc/ssl/cert.pem
    test -L /etc/ssl/cert.pem
    if touch /etc/ssl/not-writable 2>/dev/null; then exit 1; fi
'
compose down -v -t 2
container volume list --format json | jq -e --arg project "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native empty-volume initialization, nocopy, recreation and read-only one-off passed for $project"
