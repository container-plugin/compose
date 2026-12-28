#!/bin/sh
set -eu

binary=
if [ "$#" -gt 0 ]; then binary=$1; fi
project="cc-minimal-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
image="$project:copy"
plain="$project-plain-1"
tools="$project-tools-1"
export COMPOSE_DISABLE_ENV_FILE=1 COPYFILE_DISABLE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

compose() {
    set -- -f "$work/compose.yaml" -p "$project" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}

cleanup() {
    result=$?
    compose down --volumes --remove-orphans -t 1 || result=1
    if container image inspect "$image" >/dev/null 2>&1; then
        container image delete "$image" || result=1
    fi
    rm -rf "$work"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/build" "$work/shared" "$work/bundle"
cat >"$work/build/Dockerfile" <<'FILE'
FROM docker.io/library/alpine:3.22 AS base
RUN mkdir -p /sample/dir && echo before >/sample/existing && chmod 644 /sample/existing && ln -s existing /sample/link && ln -s dir /sample/alias
FROM scratch
COPY --from=base /lib/ /lib/
COPY --from=base /bin/busybox /tail
COPY --from=base /bin/busybox /tools/busybox
COPY --from=base /sample /sample
ENTRYPOINT ["/tail"]
CMD ["-f","/dev/null"]
FILE
cat >"$work/compose.yaml" <<YAML
services:
  plain: &base
    image: $image
    network_mode: none
    pull_policy: never
    mem_limit: 256m
    volumes: [./shared:/mounted:ro]
  tools:
    <<: *base
    entrypoint: ["/tools/busybox"]
    command: [tail, -f, /dev/null]
YAML
container build --progress plain -t "$image" "$work/build"
printf 'mounted data\n' >"$work/shared/file"
printf 'payload\000\377\n' >"$work/payload"
chmod 644 "$work/payload"
ln -s payload "$work/source"
cp "$work/payload" "$work/bundle/a"
chmod 751 "$work/bundle/a"
ln "$work/bundle/a" "$work/bundle/hard"
ln -s a "$work/bundle/link"
compose up -d

compose top tools >"$work/top"
awk 'NR == 2 && $1 == "tools" && $2 == 1 && $4 == 1 && /tail -f \/dev\/null/ { found = 1 }
    END { exit !(found && NR == 2) }' "$work/top"

compose cp "$work/payload" plain:/sample/dir/
compose cp -L "$work/source" plain:/sample/existing
for path in /sample/dir/payload /sample/existing; do
    compose cp "plain:$path" "$work/from-guest"
    cmp "$work/payload" "$work/from-guest"
    test "$(container exec "$plain" /tools/busybox stat -c '%u:%g:%a' "$path")" = 0:0:644
done
for path in /sample/link /sample/alias/nested /missing/child /mounted/file /proc/self; do
    if compose cp "$work/payload" "plain:$path"; then
        echo "Unsafe destination accepted at $path" >&2
        exit 1
    fi
done
compose cp "$work/bundle/a" plain:/sample/executable
test "$(container exec "$plain" /tools/busybox stat -c '%u:%g:%a' /sample/executable)" = 0:0:751
chmod 600 "$work/payload"
compose cp "$work/payload" plain:/sample/private:a,b=c
test "$(container exec "$plain" /tools/busybox stat -c '%u:%g:%a' /sample/private:a,b=c)" = 0:0:600
compose cp plain:/sample/private:a,b=c "$work/from-guest"
cmp "$work/payload" "$work/from-guest"
chmod 666 "$work/payload"
if compose cp "$work/payload" plain:/sample/masked; then exit 1; fi
chmod 644 "$work/payload"
if compose cp -a "$work/payload" plain:/sample/owned; then exit 1; fi
container exec "$plain" /tools/busybox test ! -e /sample/dir/nested
container exec "$plain" /tools/busybox test ! -e /missing
container exec "$plain" /tools/busybox test ! -e /sample/masked
container exec "$plain" /tools/busybox test ! -e /sample/owned
test "$(cat "$work/shared/file")" = "mounted data"

compose cp -a "$work/bundle" tools:/sample/dir
test "$(container exec "$tools" /tools/busybox stat -c '%u:%g:%a' /sample/dir/bundle/a)" = "$(stat -f '%u:%g' "$work/bundle/a"):751"
test "$(container exec "$tools" /tools/busybox readlink /sample/dir/bundle/link)" = a
test "$(container exec "$tools" /tools/busybox stat -c %h /sample/dir/bundle/a)" = 2
tar -cf - -C "$work" payload | compose cp - tools:/sample
compose cp tools:/sample/payload "$work/from-guest"
cmp "$work/payload" "$work/from-guest"
test -z "$(container exec "$tools" /tools/busybox find / -maxdepth 1 -name 'compose-cp-*')"
echo "Minimal guest process listing, uploads, BusyBox archives, metadata, and destination checks passed for $project"
