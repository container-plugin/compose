#!/bin/sh
set -eu

binary=${1:-}
work=$(mktemp -d "${TMPDIR:-/tmp}/compose-copy-smoke.XXXXXXXX")
work=$(cd "$work" && pwd -P)
project="cc-copy-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
export COMPOSE_DISABLE_ENV_FILE=1 COPYFILE_DISABLE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() {
    if [ -n "$binary" ]; then
        "$binary" -f "$work/compose.yaml" -p "$project" "$@"
    else
        container compose -f "$work/compose.yaml" -p "$project" "$@"
    fi
}
cleanup() {
    compose down --volumes --remove-orphans -t 2 || echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/bind" "$work/flat"
printf 'mounted data\n' >"$work/flat/alpine-release"
mkdir "$work/bind/sub"
mkdir -p "$work/writable/nested"
ln -s ../flat "$work/writable/escape"
printf 'nested bind\n' >"$work/bind/sub/bound"
ln "$work/bind/sub/bound" "$work/bind/sub/other"
ln -s sub/bound "$work/bind/local"
ln -s /shared/sub/bound "$work/bind/absolute"
ln -s ../config.txt "$work/bind/escape"
ln -s /etc/alpine-release "$work/bind/outside"
mkfifo "$work/bind/special"
printf 'deployed config\n' >"$work/config.txt"
cat >"$work/compose.yaml" <<'YAML'
services:
  worker:
    image: alpine:3.22
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes:
      - ./flat/alpine-release:/etc/alpine-release:ro
      - ./bind:/shared:ro
      - ./writable:/writable
      - data:/var/lib/copy-volume:ro
    configs:
      - source: settings
        target: /copy-config
        mode: "0444"
  seed:
    image: alpine:3.22
    profiles: [seed]
    network_mode: none
    command:
      - sh
      - -ec
      - |
        mkdir /data/nested
        echo volume-content >/data/nested/file
        ln /data/nested/file /data/nested/hard
        ln -s /var/lib/copy-volume/nested/file /data/internal
        ln -s /etc/alpine-release /data/outside
    volumes:
      - data:/data
  writer:
    image: alpine:3.22
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes:
      - data:/data
      - /private
volumes:
  data:
configs:
  settings:
    file: ./config.txt
YAML
compose run --rm -T seed
compose up -d writer
compose stop -t 2 writer
compose up -d --scale worker=2 worker
compose run -d -T --name "$project-once" worker
guest_directory="/tmp/copy space;\$(exit 123)"
for guest in "$project-worker-1" "$project-worker-2" "$project-once"; do
    container exec "$guest" mkdir "$guest_directory"
done

mkdir -p "$work/source/bundle" "$work/spool" "$work/download"
dd if=/dev/zero of="$work/source/bundle/-payload" bs=1048576 count=8 2>/dev/null
printf '\000\377\012\127' >>"$work/source/bundle/-payload"
ln -s -- -payload "$work/source/bundle/payload-link"
tar -C "$work/source" -cf "$work/source.tar" bundle

TMPDIR="$work/spool" compose cp - "worker:$guest_directory" <"$work/source.tar"
test -z "$(ls -A "$work/spool")"
container exec "$project-once" test ! -e "$guest_directory/bundle"
compose cp "worker:$guest_directory/bundle" - >"$work/first.tar"
compose cp --index 2 "worker:$guest_directory/bundle" - >"$work/second.tar"
for archive in "$work/first.tar" "$work/second.tar"; do
    tar -xOf "$archive" bundle/-payload >"$work/download/-payload"
    cmp "$work/source/bundle/-payload" "$work/download/-payload"
    tar -tvf "$archive" | grep -F 'bundle/payload-link -> -payload'
done

cat "$work/source.tar" | compose cp --all - "worker:$guest_directory"
container exec "$project-once" test -f "$guest_directory/bundle/-payload"
compose cp --index 2 "worker:$guest_directory/bundle/-payload" - >"$work/file.tar"
tar -xOf "$work/file.tar" -- -payload >"$work/download/-payload"
cmp "$work/source/bundle/-payload" "$work/download/-payload"

compose cp -L --index 2 "$work/source/bundle/payload-link" "worker:$guest_directory"
container exec "$project-worker-2" test ! -L "$guest_directory/payload-link"
compose cp --follow-link --index 2 "worker:$guest_directory/bundle/payload-link" "$work/download"
test ! -L "$work/download/payload-link"
cmp "$work/source/bundle/-payload" "$work/download/payload-link"
compose cp -L "worker:$guest_directory/bundle/payload-link" - >"$work/followed.tar"
tar -xOf "$work/followed.tar" payload-link >"$work/download/followed"
cmp "$work/source/bundle/-payload" "$work/download/followed"

printf 'owned\n' >"$work/source/owned"
source_owner=$(stat -f '%u:%g' "$work/source/owned")
tar --uid 123 --gid 456 --numeric-owner -C "$work/source" -cf "$work/owned.tar" owned
compose cp --archive --index 1 - "worker:$guest_directory" <"$work/owned.tar"
test "$(container exec "$project-worker-1" stat -c %u:%g "$guest_directory/owned")" = 123:456
compose cp -a --index 1 "worker:$guest_directory/owned" - >"$work/preserved.tar"
tar --numeric-owner -tvf "$work/preserved.tar" | grep -E ' 123 +456 '

compose cp -a --index 2 "$work/source/owned" "worker:$guest_directory/renamed"
test "$(container exec "$project-worker-2" stat -c %u:%g "$guest_directory/renamed")" = "$source_owner"
container exec "$project-worker-2" cat "$guest_directory/renamed" | cmp - "$work/source/owned"
compose cp -a --index 2 "worker:$guest_directory/renamed" "$work/download/renamed"
test "$(stat -f '%u:%g' "$work/download/renamed")" = "$source_owner"
cmp "$work/source/owned" "$work/download/renamed"

ln -s bundle "$work/source/bundle-link"
compose cp -a -L --index 2 "$work/source/bundle-link" "worker:$guest_directory/renamed-bundle"
container exec "$project-worker-2" test -L "$guest_directory/renamed-bundle/payload-link"
container exec "$project-worker-2" ln -s renamed-bundle "$guest_directory/remote-link"
compose cp -L --index 2 "worker:$guest_directory/remote-link" "$work/download/remote-directory"
test -L "$work/download/remote-directory/payload-link"
cmp "$work/source/bundle/-payload" "$work/download/remote-directory/-payload"

compose cp --index 2 "$work/source/bundle/payload-link" "worker:$guest_directory/preserved-upload"
test "$(container exec "$project-worker-2" readlink "$guest_directory/preserved-upload")" = -payload
compose cp --index 2 "worker:$guest_directory/remote-link" "$work/download/preserved-download"
test "$(readlink "$work/download/preserved-download")" = renamed-bundle

if TMPDIR="$work/spool" compose cp - worker:/not-a-directory <"$work/source.tar"; then
    echo 'Archive copy accepted a missing destination' >&2
    exit 1
fi
test -z "$(ls -A "$work/spool")"
for guest in "$project-worker-1" "$project-worker-2" "$project-once"; do
    container exec "$guest" sh -ec 'set -- /tmp/compose-cp-*; test ! -e "$1"'
done
container exec "$project-worker-2" ln -s /var/lib/copy-volume "$guest_directory/mounted-link"
container exec "$project-worker-2" ln "$guest_directory/bundle/-payload" "$guest_directory/alias-hard"
container exec "$project-worker-2" ln -s "$guest_directory/alias-hard" "$guest_directory/absolute-link"
container exec "$project-worker-2" cat /etc/alpine-release | cmp - "$work/flat/alpine-release"
container exec "$project-worker-2" cat /shared/sub/bound | cmp - "$work/bind/sub/bound"
compose stop -t 2 worker
before=$(container inspect "$project-worker-2" | jq -e -rc '.[0].status | select(.state == "stopped")')

compose cp --index 2 "$work/source/owned" worker:/writable/nested/
cmp "$work/source/owned" "$work/writable/nested/owned"
test "$(stat -f '%u:%g:%Lp' "$work/writable/nested/owned")" = \
    "$(stat -f '%u:%g:%Lp' "$work/source/owned")"
for destination in /writable/nested/owned /writable/escape/new /shared/new; do
    if compose cp --index 2 "$work/source/owned" "worker:$destination" 2>"$work/refused.log"; then
        echo "Stopped copy accepted unsafe destination $destination" >&2
        exit 1
    fi
done
test ! -e "$work/flat/new"
test ! -e "$work/bind/new"

if compose cp -a --index 2 - worker:/writable/ <"$work/owned.tar" 2>"$work/refused.log"; then
    echo 'Stopped bind upload accepted an owner the guest cannot preserve' >&2
    exit 1
fi
grep -F 'guest ownership 0:0' "$work/refused.log"
test ! -e "$work/writable/owned"
tar --uid 0 --gid 0 --numeric-owner -C "$work/source" -cf "$work/root.tar" owned
compose cp -a --index 2 - worker:/writable/ <"$work/root.tar"
cmp "$work/source/owned" "$work/writable/owned"
test "$(container exec "$project-once" stat -c %u:%g /writable/owned)" = 0:0
compose cp -a --index 2 worker:/writable/owned - >"$work/bind-owner.tar"
tar --numeric-owner -tvf "$work/bind-owner.tar" | grep -E ' 0 +0 '

compose cp --index 2 "$work/source/bundle" worker:/writable/renamed
compose cp --index 2 - worker:/writable/nested/ <"$work/source.tar"
for tree in "$work/writable/renamed" "$work/writable/nested/bundle"; do
    cmp "$work/source/bundle/-payload" "$tree/-payload"
    test "$(readlink "$tree/payload-link")" = -payload
done
mkdir -p "$work/source/implicit/late"
chmod 711 "$work/source/implicit/late"
printf 'nested payload\n' >"$work/source/implicit/late/file"
tar --no-recursion -cf "$work/implicit.tar" --no-mac-metadata --no-xattrs \
    -C "$work/source" implicit/late/file implicit/late
TMPDIR="$work/spool" compose cp --index 2 - worker:/writable/nested/ <"$work/implicit.tar"
cmp "$work/source/implicit/late/file" "$work/writable/nested/implicit/late/file"
test "$(stat -f %Lp "$work/writable/nested/implicit")" = 755
test "$(stat -f '%Lp:%m' "$work/writable/nested/implicit/late")" = \
    "$(stat -f '%Lp:%m' "$work/source/implicit/late")"
test -z "$(ls -A "$work/spool")"

mkdir "$work/conflicts"
cp "$work/source/owned" "$work/conflicts/fresh"
printf 'would overwrite\n' >"$work/conflicts/owned"
tar -cf "$work/conflicts.tar" --no-mac-metadata --no-xattrs -C "$work/conflicts" fresh owned
if compose cp --index 2 - worker:/writable/nested/ <"$work/conflicts.tar"; then
    echo 'Stopped bind upload accepted a tar member collision' >&2
    exit 1
fi
test ! -e "$work/writable/nested/fresh"
cmp "$work/source/owned" "$work/writable/nested/owned"

compose cp --index 2 "worker:$guest_directory/absolute-link" "$work/download/stopped-link"
test "$(readlink "$work/download/stopped-link")" = "$guest_directory/alias-hard"
compose cp --index 2 -L "worker:$guest_directory/absolute-link" "$work/download/stopped-file"
cmp "$work/source/bundle/-payload" "$work/download/stopped-file"
compose cp --index 2 "worker:$guest_directory/bundle" - >"$work/stopped.tar"
tar -xOf "$work/stopped.tar" bundle/-payload >"$work/download/stopped-stream"
cmp "$work/source/bundle/-payload" "$work/download/stopped-stream"
tar -tvf "$work/stopped.tar" | grep -F 'bundle/payload-link -> -payload'
compose cp "worker:$guest_directory/bundle/-payload" "$work/download/default-stopped"
cmp "$work/source/bundle/-payload" "$work/download/default-stopped"
compose cp -a --index 1 "worker:$guest_directory/owned" - >"$work/stopped-owner.tar"
tar --numeric-owner -tvf "$work/stopped-owner.tar" | grep -E ' 123 +456 '

if compose cp --index 2 worker:/var/lib/copy-volume/nested/file - >"$work/refused.tar" 2>"$work/refused.log"; then
    echo 'Stopped copy accepted a volume attached to a live guest' >&2
    exit 1
fi
test ! -s "$work/refused.tar"
grep -F 'attached to an active container' "$work/refused.log"
if compose cp "$work/source/owned" writer:/data/blocked 2>"$work/refused.log"; then
    echo 'Stopped upload accepted a volume with a running reader' >&2
    exit 1
fi
grep -F 'attached to an active container' "$work/refused.log"
container stop "$project-once"
volume_image=$(container volume inspect "${project}_data" | jq -er '.[0].configuration.source')
volume_before=$(stat -f '%i:%m:%c:%z' "$volume_image")
compose cp --index 2 "worker:$guest_directory/mounted-link/nested" "$work/download/volume"
grep -Fx volume-content "$work/download/volume/file"
test "$(stat -f %i "$work/download/volume/file")" = "$(stat -f %i "$work/download/volume/hard")"
compose cp --index 2 -L worker:/var/lib/copy-volume/internal "$work/download/volume-link"
cmp "$work/download/volume/file" "$work/download/volume-link"
compose cp --index 2 worker:/var/lib/copy-volume - >"$work/stopped-volume.tar"
tar -xOf "$work/stopped-volume.tar" copy-volume/nested/file | cmp - "$work/download/volume/file"
tar -tvf "$work/stopped-volume.tar" | grep -F 'copy-volume/outside -> /etc/alpine-release'
if compose cp --index 2 -L worker:/var/lib/copy-volume/outside - >"$work/refused.tar" 2>"$work/refused.log"; then
    echo 'Stopped copy followed a link outside the mounted volume' >&2
    exit 1
fi
test ! -s "$work/refused.tar"
grep -F 'symbolic link leaves the stopped mount' "$work/refused.log"
printf 'later file contents\n' >"$work/config.txt"
compose cp --index 2 worker:/copy-config "$work/download/config"
grep -Fx 'deployed config' "$work/download/config"
test "$(stat -f %Lp "$work/download/config")" = 444

printf 'updated in place\n' >"$work/flat/alpine-release"
compose cp --index 2 worker:/etc/alpine-release "$work/download/file-bind"
cmp "$work/flat/alpine-release" "$work/download/file-bind"
compose cp --index 2 worker:/shared/sub "$work/download/tree-bind"
cmp "$work/download/tree-bind/other" "$work/bind/sub/bound"
test "$(stat -f %i "$work/download/tree-bind/other")" = "$(stat -f %i "$work/download/tree-bind/bound")"
compose cp --index 2 worker:/shared/local "$work/download/kept-link"
test "$(readlink "$work/download/kept-link")" = sub/bound
compose cp --index 2 -L worker:/shared/absolute - >"$work/bind.tar"
tar -xOf "$work/bind.tar" absolute | cmp - "$work/bind/sub/bound"
for source in /shared/escape /shared/outside /shared/special /shared/../../config.txt; do
    if compose cp --index 2 -L "worker:$source" - >"$work/refused.tar" 2>"$work/refused.log"; then
        echo "Stopped copy followed unsafe bind path $source" >&2
        exit 1
    fi
    test ! -s "$work/refused.tar"
done
mv "$work/flat/alpine-release" "$work/original"
echo 'different inode' >"$work/flat/alpine-release"
if compose cp --index 2 worker:/etc/alpine-release - >"$work/refused.tar" 2>"$work/refused.log"; then
    echo 'Stopped copy accepted a replacement file' >&2
    exit 1
fi
test ! -s "$work/refused.tar"
mv "$work/bind" "$work/original-directory"
ln -s "$work/source" "$work/bind"
if compose cp --index 2 worker:/shared/owned - >"$work/refused.tar" 2>"$work/refused.log"; then
    echo 'Stopped copy accepted a replacement bind directory' >&2
    exit 1
fi
test ! -s "$work/refused.tar"
for source in /etc /proc/self; do
    if compose cp --index 2 "worker:$source" - >"$work/refused.tar" 2>"$work/refused.log"; then
        echo "Stopped copy accepted mounted path $source" >&2
        exit 1
    fi
    test ! -s "$work/refused.tar"
    grep -F 'Apple export omits mounted path' "$work/refused.log"
done
if compose cp --index 2 "$work/source/owned" "worker:$guest_directory/stopped-upload" 2>"$work/refused.log"; then
    echo 'Upload unexpectedly succeeded on a stopped guest' >&2
    exit 1
fi
grep -F 'requires a running container' "$work/refused.log"
after=$(container inspect "$project-worker-2" | jq -e -rc '.[0].status | select(.state == "stopped")')
test "$before" = "$after"
test "$volume_before" = "$(stat -f '%i:%m:%c:%z' "$volume_image")"

writer_before=$(container inspect "$project-writer-1" | jq -e -rc '.[0].status | select(.state == "stopped")')
for destination in worker:/var/lib/copy-volume/refused writer:/data/outside/file \
    writer:/data/nested/hard writer:/data/../escape writer:/data/absent/child; do
    if compose cp --index 1 "$work/source/owned" "$destination" 2>"$work/refused.log"; then
        echo "Stopped upload accepted unsafe volume destination $destination" >&2
        exit 1
    fi
done
compose cp -a "$work/source/owned" writer:/data/nested/renamed
compose cp "$work/source/bundle" writer:/private/
compose cp -a - writer:/data/ <"$work/owned.tar"
compose cp - writer:/data/nested/ <"$work/source.tar"
compose cp writer:/data/nested/renamed "$work/download/disk-upload"
cmp "$work/source/owned" "$work/download/disk-upload"
writer_after=$(container inspect "$project-writer-1" | jq -e -rc '.[0].status | select(.state == "stopped")')
test "$writer_before" = "$writer_after"
container list --all --format json | jq -e --arg disk "$project"'_data' '
    all(.[]; ((.id | startswith("compose-volume-")) and
        any(.configuration.mounts[]?; .type.volume.name == $disk)) | not)
' >/dev/null
compose start writer
compose exec -T writer sh -ec '
    test ! -e /data/blocked
    test ! -e /data/refused
    test "$(cat /data/nested/hard)" = volume-content
    test "$(stat -c %u:%g /data/owned)" = 123:456
    test "$(stat -c %u:%g /data/nested/renamed)" = "$1"
    test "$(stat -c %u:%g /private/bundle/-payload)" = 0:0
    test "$(readlink /private/bundle/payload-link)" = -payload
    cmp /private/bundle/-payload /data/nested/bundle/-payload
' check "$source_owner"
compose exec -T writer cat /private/bundle/-payload | cmp - "$work/source/bundle/-payload"
compose down --volumes --remove-orphans -t 2
container list --all --format json | jq -e --arg project "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native copy streams, links, stopped downloads, bind and disk uploads passed for $project"
