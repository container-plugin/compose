#!/bin/sh
set -eu

binary=${1:-}
project="cc-copy-ro-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d "${TMPDIR:-/tmp}/compose-copy-read-only.XXXXXXXX")
export COMPOSE_DISABLE_ENV_FILE=1 COPYFILE_DISABLE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

compose() {
    set -- -f "$work/compose.yaml" -p "$project" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}

cleanup() {
    result=$?
    trap - EXIT
    compose down --volumes --remove-orphans -t 2 || result=1
    container list --all --format json | jq -e --arg project "$project" \
        'all(.[]; (.id | startswith($project) | not))' >/dev/null || result=1
    container volume list --format json | jq -e --arg volume "${project}_data" \
        'all(.[]; (.id // .name) != $volume)' >/dev/null || result=1
    rm -rf "$work"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$work/bind/real" "$work/bind/with:colon" "$work/readonly" "$work/source/bundle" "$work/temp"
ln -s real "$work/bind/alias"
printf 'guard\n' >"$work/bind/real/guard"
printf 'readonly\n' >"$work/readonly/guard"
dd if=/dev/zero of="$work/source/bundle/payload" bs=1048576 count=8 2>/dev/null
printf '\000\377\012\127' >>"$work/source/bundle/payload"
chmod 751 "$work/source/bundle/payload"
ln "$work/source/bundle/payload" "$work/source/bundle/hard"
ln -s payload "$work/source/bundle/link"
cp "$work/source/bundle/payload" "$work/source/regular"
tar --format ustar -cf "$work/source.tar" -C "$work/source" bundle

cat >"$work/compose.yaml" <<'YAML'
services:
  app:
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    mem_limit: 256m
    read_only: true
    command: [tail, -f, /dev/null]
    volumes:
      - data:/data
      - ./bind:/bind
      - ./readonly:/readonly:ro
      - ./temp:/tmp
    tmpfs: [/scratch]
volumes:
  data: {}
YAML

compose up -d
touch -t 202102030405 "$work/temp"
temp_mtime=$(stat -f %m "$work/temp")
guest="$project-app-1"
root() { container exec --user 0:0 "$guest" "$@"; }

compose cp "$work/source/regular" app:/bind/real/
cmp "$work/source/regular" "$work/bind/real/regular"
compose cp "$work/source/regular" app:/bind/with:colon/renamed
cmp "$work/source/regular" "$work/bind/with:colon/renamed"
root mkdir /data/stream
compose cp -a "$work/source/bundle" app:/data/renamed
compose cp - app:/data/stream <"$work/source.tar"
compose cp "$work/source/regular" app:/scratch/regular
root sh -ec '
    cmp /data/renamed/payload /data/stream/bundle/payload
    cmp /data/renamed/payload /scratch/regular
    test "$(stat -c %u:%g:%a /data/renamed/payload)" = "$1:751"
    test "$(stat -c %i /data/renamed/payload)" = "$(stat -c %i /data/renamed/hard)"
    test "$(readlink /data/renamed/link)" = payload
' check "$(stat -f '%u:%g' "$work/source/bundle/payload")"
root cat /data/renamed/payload | cmp - "$work/source/bundle/payload"

for destination in /readonly/guard /bind/alias/guard /missing/child /root-file; do
    if compose cp "$work/source/regular" "app:$destination"; then
        echo "Unexpected copy success for $destination" >&2
        exit 1
    fi
done
if printf 'invalid tar' | compose cp - app:/bind/real/; then
    echo 'Unexpected copy success for malformed archive' >&2
    exit 1
fi
if compose cp - app:/bind/alias/ <"$work/source.tar"; then
    echo 'Unexpected copy through symbolic link' >&2
    exit 1
fi
test "$(cat "$work/readonly/guard")" = readonly
test "$(cat "$work/bind/real/guard")" = guard
test ! -e "$work/bind/real/bundle"
test -z "$(ls -A "$work/temp")"
test "$(stat -f %m "$work/temp")" = "$temp_mtime"
test -z "$(root find / /data /scratch /bind -maxdepth 2 -name 'compose-cp-*')"
echo "Copy to writable bind, volume, and tmpfs mounts passed for $project"
