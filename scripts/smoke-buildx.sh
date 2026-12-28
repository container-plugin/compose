#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "$1" ] || [ "$1" = default ]; then
    echo "Usage: $0 named-builder [compose-binary]" >&2
    exit 2
fi
builder=$1
compose_binary=${2-}
case "$compose_binary" in
    ''|/*) ;;
    *) compose_binary="$PWD/$compose_binary" ;;
esac

command -v docker >/dev/null
command -v container >/dev/null
command -v jq >/dev/null
command -v python3 >/dev/null
docker buildx inspect -- "$builder"

project="cc-buildx-$(uuidgen | tr '[:upper:]' '[:lower:]')"
work=$(mktemp -d)
main="$project/app:main"
extra="$project/app:extra"
component="$project/component:fixture"
lint="$project/lint:fixture"
invalid="$project/invalid:fixture"
lifecycle="$project/app:lifecycle"
service_guest="$project-lifecycle-1"
run_guest="$project-lifecycle-run"
lifecycle_started=0
server=
export COMPOSE_DISABLE_ENV_FILE=1
export no_proxy=127.0.0.1
unset COMPOSE_ENV_FILES COMPOSE_PROFILES CONTAINER_DEFAULT_PLATFORM

cleanup() {
    status=$?
    trap - EXIT
    if [ -n "$server" ]; then
        kill "$server" 2>/dev/null || :
        wait "$server" 2>/dev/null || :
    fi
    if [ "$lifecycle_started" -eq 1 ]; then
        compose down --remove-orphans -t 2 || status=1
        for guest in "$service_guest" "$run_guest"; do
            if container inspect "$guest" >/dev/null 2>&1; then
                container delete --force "$guest" || status=1
            fi
        done
        container list --all --format json | jq -e --arg project "$project-" \
            'all(.[]; .id | startswith($project) | not)' >/dev/null || status=1
    fi
    for tag in "$main" "$extra" "$component" "$lint" "$invalid" "$lifecycle"; do
        if container image inspect "$tag" >/dev/null 2>&1; then
            container image delete "$tag" || status=1
            if container image inspect "$tag" >/dev/null 2>&1; then
                status=1
            fi
        fi
    done
    if ! container image list --quiet >"$work/image-refs" || grep -F "$project/" "$work/image-refs" >&2; then
        status=1
    fi
    rm -rf "$work" || status=1
    [ ! -e "$work" ] || status=1
    if [ "$status" -eq 0 ]; then
        echo "Removed the guests, Apple image references, HTTP fixture and workspace for $project"
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

compose() {
    if [ -n "$compose_binary" ]; then
        "$compose_binary" -f "$work/project/compose.yaml" -p "$project" "$@"
    else
        container compose -f "$work/project/compose.yaml" -p "$project" "$@"
    fi
}

mkdir -p "$work/project/component" "$work/project/lifecycle" "$work/assets" \
    "$work/lifecycle-assets" "$work/recipes" "$work/tmp"
export TMPDIR="$work/tmp"
printf 'FROM scratch\nCOPY component /component\n' >"$work/project/component/Dockerfile"
printf 'from service context\n' >"$work/project/component/component"
printf 'from local context\n' >"$work/assets/asset"
printf 'FROM component\nCOPY --from=assets asset /asset\n' >"$work/recipes/Buildfile"
mkfifo "$work/port"
python3 - "$work/recipes" >"$work/port" 2>"$work/http.log" <<'PY' &
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import sys

handler = partial(SimpleHTTPRequestHandler, directory=sys.argv[1])
with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
PY
server=$!
IFS= read -r port <"$work/port"
cat >"$work/project/compose.yaml" <<YAML
services:
  app:
    image: $main
    platform: linux/arm64
    build:
      context: .
      dockerfile: http://127.0.0.1:$port/Buildfile
      additional_contexts:
        component: service:build.component
        assets: ../assets
      platforms: [linux/amd64, linux/arm64]
      tags: [$extra]
  build.component:
    image: $component
    build:
      context: ./component
      platforms: [linux/amd64, linux/arm64]
    profiles: [internal]
  lint:
    image: $lint
    build:
      dockerfile_inline: |
        FROM scratch
        COPY --from=assets asset /asset
      additional_contexts:
        assets: ../assets
  invalid:
    image: $invalid
    build:
      context: .
      dockerfile_inline: |
        # check=error=true
        from scratch AS lint
  lifecycle:
    image: $lifecycle
    platform: linux/arm64
    network_mode: none
    pull_policy: never
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    build:
      context: ./lifecycle
      platforms: [linux/amd64, linux/arm64]
      dockerfile_inline: |
        FROM docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
        COPY --from=proof /marker /marker
        COPY --from=part /component /component
      additional_contexts:
        proof: ../lifecycle-assets
        part: service:build.component
YAML

compose build --builder "$builder" --check lint >"$work/check.log" 2>&1 || {
    cat "$work/check.log" >&2
    exit 1
}
grep -q 'Check complete, no warnings found' "$work/check.log" || { cat "$work/check.log" >&2; exit 1; }
if compose build --builder "$builder" --check invalid >"$work/rejected.log" 2>&1; then
    echo "Buildx accepted the failing lint fixture" >&2
    exit 1
fi
grep -q 'FromAsCasing' "$work/rejected.log" || { cat "$work/rejected.log" >&2; exit 1; }
for tag in "$lint" "$invalid"; do
    if container image inspect "$tag" >/dev/null 2>&1; then
        echo "Buildx check imported $tag" >&2
        exit 1
    fi
done
echo "Buildx lint accepted a local named context and rejected FromAsCasing without importing images"

compose build --builder "$builder" --provenance=mode=max --sbom=false app
compose build --builder "$builder" --provenance=mode=max --sbom=false app
main_id=$(container image inspect "$main" | jq -er '.[0].id')
for tag in "$main" "$extra" "$component"; do
    container image inspect "$tag" | jq -e '
        (.[0].variants | map(.platform | [.os, .architecture]) | sort)
        == [["linux", "amd64"], ["linux", "arm64"]]
    ' >/dev/null
done
[ "$main_id" = "$(container image inspect "$extra" | jq -er '.[0].id')" ]
echo "Rebuilt with cached blobs and imported both platform manifests for $main, $extra and $component"

archive="$work/image.tar"
container image save --output "$archive" "$main"
blob() {
    tar -xOf "$archive" "blobs/sha256/${1#sha256:}"
}
index_digest=$(tar -xOf "$archive" index.json | jq -er '.manifests[0].digest')
[ "sha256:$main_id" = "$index_digest" ]
blob "$index_digest" >"$work/index.json"
for arch in amd64 arm64; do
    digest=$(jq -er --arg arch "$arch" '
        .manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)
        | .digest
    ' "$work/index.json")
    blob "$digest" >"$work/manifest.json"
    for filename in component asset; do
        case "$filename" in
            component) number=0; expected='from service context' ;;
            asset) number=1; expected='from local context' ;;
        esac
        layer=$(jq -er --argjson number "$number" '.layers[$number].digest' "$work/manifest.json")
        blob "$layer" >"$work/layer.tar"
        [ "$(tar -xOf "$work/layer.tar" "$filename")" = "$expected" ]
    done
    attestation=$(jq -er --arg digest "$digest" '
        .manifests[] | select(.annotations["vnd.docker.reference.type"] == "attestation-manifest"
            and .annotations["vnd.docker.reference.digest"] == $digest) | .digest
    ' "$work/index.json")
    predicate=$(blob "$attestation" | jq -er '
        .layers | select(length == 1) | .[0].digest
    ')
    blob "$predicate" | jq -e '
        (.predicateType | startswith("https://slsa.dev/provenance/")) and
        (any(.subject[]; .digest.sha256 != null))
    ' >/dev/null
    echo "Verified linux/$arch context payloads and provenance in the saved Apple image"
done

export BUILDX_BUILDER="$builder"
lifecycle_started=1
component_id=$(container image inspect "$component" | jq -er '.[0].id')
printf 'updated linked context\n' >"$work/project/component/component"
up_marker="from up --build $project"
run_marker="from run --build $project"
printf '%s\n' "$up_marker" >"$work/lifecycle-assets/marker"
compose up -d --build lifecycle
container image inspect "$lifecycle" | jq -e '
    (.[0].variants | map(.platform | [.os, .architecture])) == [["linux", "arm64"]]
' >/dev/null
echo "Verified the lifecycle build selected the service platform from both build platforms"
[ "$(container exec "$service_guest" cat /marker)" = "$up_marker" ]
[ "$(container exec "$service_guest" cat /component)" = 'updated linked context' ]
[ "$(container image inspect "$component" | jq -er '.[0].id')" = "$component_id" ]
echo "Verified the linked context changed without replacing the existing component image"
up_id=$(container image inspect "$lifecycle" | jq -er '.[0].id')
created=$(container inspect "$service_guest" | jq -er '.[0].configuration.creationDate')

mv "$work/lifecycle-assets/marker" "$work/up-marker"
compose up -d lifecycle
[ "$(container image inspect "$lifecycle" | jq -er '.[0].id')" = "$up_id" ]
[ "$(container inspect "$service_guest" | jq -er '.[0].configuration.creationDate')" = "$created" ]
[ "$(container exec "$service_guest" cat /marker)" = "$up_marker" ]

printf '%s\n' "$run_marker" >"$work/lifecycle-assets/marker"
compose run --build --quiet-build --rm --no-deps -T --name "$run_guest" lifecycle cat /marker >"$work/run.log"
grep -Fx -- "$run_marker" "$work/run.log"
[ "$(container image inspect "$component" | jq -er '.[0].id')" = "$component_id" ]
run_id=$(container image inspect "$lifecycle" | jq -er '.[0].id')
[ "$run_id" != "$up_id" ]
container list --all --format json | jq -e --arg id "$run_guest" \
    'all(.[]; .id != $id)' >/dev/null
echo "Verified named Buildx lifecycle builds and local image and guest reuse for $lifecycle"
