#!/bin/sh
set -eu

binary=${1:-}
project="cc-img-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
assets="docker.io/library/$project:assets"
alpine=docker.io/library/alpine:3.22
pull_fixture=docker.io/library/busybox@sha256:2f00809d318560dc1f14d7c10fffd18bfd4dd133b56b04f60fda7f45719b3950
remove_pull=
export COMPOSE_DISABLE_ENV_FILE=1 COPYFILE_DISABLE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

invoke() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}

cleanup() {
    status=$?
    if [ -f "$work/valid.yaml" ]; then
        cp "$work/valid.yaml" "$work/compose.yaml"
        invoke down --remove-orphans --timeout 2 || status=1
    fi
    for ref in "$assets" "$remove_pull"; do
        if [ -n "$ref" ] && container image inspect "$ref" >/dev/null 2>&1; then
            container image delete "$ref" || status=1
        fi
    done
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

key() { printf '%s' "$1" | shasum -a 256 | cut -d ' ' -f 1; }
staging="${CFFIXED_USER_HOME:-$HOME}/Library/Application Support/container-compose/files/$(key "$project")"

container image inspect "$alpine" >/dev/null
if ! container image inspect "$pull_fixture" >/dev/null 2>&1; then
    remove_pull=$pull_fixture
fi
cat >"$work/compose.yaml" <<YAML
services:
  pullcheck:
    image: $alpine
    pull_policy: never
    volumes:
      - {type: image, source: "$pull_fixture", target: /asset}
YAML
invoke pull --quiet
if [ -n "$remove_pull" ] && container image inspect "$pull_fixture" >/dev/null 2>&1; then
    echo "Pull ignored the never policy" >&2
    exit 1
fi
invoke pull --quiet --policy missing
container image inspect "$pull_fixture" | jq -e '.[0].variants[] |
    select(.platform.os == "linux" and .platform.architecture == "arm64")' >/dev/null
test ! -e "$staging"
echo "Pull honors the image mount source and the service policy"

mkdir -p "$work/lower/assets" "$work/upper/assets" "$work/oci/blobs/sha256"
printf omitted >"$work/lower/assets/removed"
printf private >"$work/lower/outside-selection"
printf hardlinked >"$work/lower/hard-source"
ln "$work/lower/hard-source" "$work/lower/assets/alias"
ln "$work/lower/hard-source" "$work/lower/assets/alias-two"
ln -s assets "$work/lower/content"
ln -s ../content/version "$work/lower/assets/selector"
ln -s /guest-absolute "$work/lower/assets/absolute"
ln -s ../../outside-selection "$work/lower/assets/escape"
ln -s cycle "$work/lower/assets/cycle"
tar --format pax -C "$work/lower" -cf "$work/lower.tar" hard-source outside-selection assets content
: >"$work/upper/assets/.wh.removed"
printf '{"imageLayoutVersion":"1.0.0"}\n' >"$work/oci/oci-layout"

blob() (
    hash=$(shasum -a 256 "$1" | cut -d ' ' -f 1)
    cp "$1" "$work/oci/blobs/sha256/$hash"
    jq -nc --arg digest "sha256:$hash" --arg mediaType "$2" \
        --argjson size "$(wc -c < "$1")" '{$digest, $mediaType, $size}'
)
load_assets() {
    printf '%s' "$1" >"$work/upper/assets/version"
    tar --format pax -C "$work/upper" -cf "$work/upper.tar" assets
    type=application/vnd.oci.image
    lower=$(blob "$work/lower.tar" "$type.layer.v1.tar")
    upper=$(blob "$work/upper.tar" "$type.layer.v1.tar")
    jq -nc --argjson lower "$lower" --argjson upper "$upper" \
        '{architecture:"arm64", os:"linux", config:{},
          rootfs:{type:"layers", diff_ids:[$lower.digest,$upper.digest]}}' >"$work/config.json"
    config=$(blob "$work/config.json" "$type.config.v1+json")
    jq -nc --argjson config "$config" --argjson lower "$lower" --argjson upper "$upper" \
        '{schemaVersion:2, mediaType:"application/vnd.oci.image.manifest.v1+json",
          $config, layers:[$lower,$upper]}' >"$work/manifest.json"
    manifest=$(blob "$work/manifest.json" "$type.manifest.v1+json")
    jq -nc --argjson manifest "$manifest" --arg ref "$assets" \
        '{schemaVersion:2, mediaType:"application/vnd.oci.image.index.v1+json",
          manifests:[$manifest + {platform:{os:"linux",architecture:"arm64"},
            annotations:{"org.opencontainers.image.ref.name":$ref,
              "com.apple.containerization.image.name":$ref,"io.containerd.image.name":$ref}}]}' \
        >"$work/oci/index.json"
    tar -C "$work/oci" -cf "$work/image.tar" oci-layout index.json blobs
    container image load --input "$work/image.tar"
}
load_assets first

cat >"$work/valid.yaml" <<YAML
services:
  source:
    image: $alpine
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes:
      - {type: image, source: "$assets", target: /data, image: {subpath: content}}
      - {type: image, source: "$assets", target: /file, image: {subpath: assets/selector}}
      - {type: image, source: "$assets", target: /hard, image: {subpath: assets/alias}}
  consumer:
    image: $alpine
    pull_policy: never
    network_mode: none
    command: [tail, -f, /dev/null]
    volumes_from: [source:rw]
YAML
cp "$work/valid.yaml" "$work/compose.yaml"
mount_source() {
    container inspect "$project-$1-1" | jq -er --arg target "$2" '.[0].configuration.mounts[] |
        select(.destination == $target and (.options | index("ro"))) | .source'
}
check_guest() {
    container exec "$project-$1-1" sh -ec '
        test "$(cat /data/version)" = "$1"
        test "$(cat /file)" = "$1"
        test "$(cat /hard)" = hardlinked
        test "$(cat /data/alias)" = hardlinked
        test /data/alias -ef /data/alias-two
        test "$(readlink /data/absolute)" = /guest-absolute
        test ! -e /data/outside-selection
        test ! -e /data/removed
        if (echo change >/data/version) 2>/dev/null; then exit 1; fi
    ' check "$2"
}

invoke up -d
check_guest source first
check_guest consumer first
test "$(mount_source source /data)" != "$(mount_source consumer /data)"
for service in source consumer; do
    for target in /file /hard; do
        source_path=$(mount_source "$service" "$target")
        test "$(find "$(dirname "$source_path")" -mindepth 1 -maxdepth 1 -print)" = "$source_path"
    done
done
echo "Directory and file subpaths, guest symlinks, hardlinks, whiteouts and read-only inheritance passed"

container image delete "$assets"
load_assets second
invoke up -d --no-deps --force-recreate consumer
check_guest consumer first
invoke up -d
check_guest source second
check_guest consumer second
echo "Observed inheritance kept the running source version and both guests converged after retag"

for invalid in assets/absolute assets/escape assets/cycle assets/missing; do
    sed "s|subpath: content|subpath: $invalid|" "$work/valid.yaml" >"$work/compose.yaml"
    if invoke up -d source >"$work/failure" 2>&1; then
        echo "Unexpected image subpath success for $invalid" >&2
        exit 1
    fi
    if ! rg -q 'volumes.image.subpath' "$work/failure"; then
        cat "$work/failure" >&2
        exit 1
    fi
    check_guest source second
done
cp "$work/valid.yaml" "$work/compose.yaml"
test "$(find "$staging" -type d -maxdepth 1 -mindepth 1 | wc -l | tr -d ' ')" = 2
echo "Invalid subpaths left the running mount and staged directories intact"

id="$project-finish"
test "$(invoke run -d --rm --name "$id" consumer sh -ec 'test "$(cat /file)" = second')" = "$id"
deadline=$(( $(date +%s) + 20 ))
one_off_stage="$staging/$(key "$id")"
while [ -e "$one_off_stage" ] || container inspect "$id" >/dev/null 2>&1; do
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "Guest or staged files still exist for $id" >&2
        exit 1
    fi
done
invoke down --timeout 2
test ! -e "$staging"
container list --all --format json | jq -e --arg prefix "$project-" \
    'all(.[]; .id | startswith($prefix) | not)' >/dev/null
echo "Native detached --rm and down removed guest mounts and stage files for $project"
