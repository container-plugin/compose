#!/bin/sh
set -eu

project="cc-cache-$(uuidgen | tr '[:upper:]' '[:lower:]')"
registry="$project-registry"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME
unset DOCKER_DEFAULT_PLATFORM CONTAINER_DEFAULT_PLATFORM

owned_registry() {
    container inspect "$registry" | jq -e --arg id "$registry" --arg owner "$project" '
        length == 1 and .[0].id == $id and .[0].configuration.labels["org.compose.cache-test"] == $owner
    ' >/dev/null
}
cleanup() {
    status=$?
    trap - EXIT
    for image in "$project:single" "$project:multi"; do
        if container image inspect "$image" | jq -e 'length == 1' >/dev/null; then
            container image delete "$image" || status=1
        fi
    done
    if owned_registry; then
        container delete --force "$registry" || status=1
    fi
    cd /
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cd "$work"
container run -d --name "$registry" --label "org.compose.cache-test=$project" -m 256m registry:3
owned_registry
ip=$(container inspect "$registry" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
host="$ip:5000"
request() {
    curl --noproxy '*' --connect-timeout 3 --max-time 15 --retry 3 --retry-connrefused -fsS "$@"
}
request "http://$host/v2/" >/dev/null
mkdir context
printf '%s\n' "$project" >context/payload
printf 'FROM scratch\nCOPY payload /sample\n' >context/Dockerfile
cat >compose.yaml <<YAML
services:
  single:
    image: $project:single
    build:
      context: ./context
      platforms: [linux/arm64]
      cache_to:
        - type=inline
        - type=registry,ref=$host/cache:one,mode=max,registry.insecure=true
        - type=registry,ref=$host/cache:two,registry.insecure=true
  multi:
    image: $project:multi
    build:
      context: ./context
      platforms: [linux/arm64, linux/amd64]
      args: {BUILDKIT_INLINE_CACHE: "1"}
YAML
container compose -p "$project" -f compose.yaml --parallel 1 build --builder default single multi
for tag in one two; do
    request -H 'Accept: application/vnd.oci.image.manifest.v1+json' \
        "http://$host/v2/cache/manifests/$tag" >manifest.json
    jq -e '.config.mediaType == "application/vnd.buildkit.cacheconfig.v0" and (.layers | length) == 1' \
        manifest.json >/dev/null
    layer=$(jq -er '.layers[0].digest' manifest.json)
    request "http://$host/v2/cache/blobs/$layer" >layer.tar
    test "$(tar -xOf layer.tar sample)" = "$project"
done
for variant in single multi; do
    container image save --output "$variant.tar" "$project:$variant"
done
python3 - <<'PY'
import base64
import json
import tarfile

for name, expected in [("single", ["arm64"]), ("multi", ["amd64", "arm64"])]:
    with tarfile.open(name + ".tar") as archive:
        def blob(descriptor):
            return json.load(archive.extractfile("blobs/" + descriptor["digest"].replace(":", "/")))

        index = json.load(archive.extractfile("index.json"))
        images = [index]
        architectures = []
        while images:
            image = images.pop()
            if "manifests" in image:
                images.extend(blob(entry) for entry in image["manifests"])
                continue
            config = blob(image["config"])
            records = json.loads(base64.b64decode(config["moby.buildkit.cache.v0"], validate=True))
            assert any(record.get("layers") for record in records)
            architectures.append(config["architecture"])
        assert sorted(architectures) == expected, architectures
PY
echo "Verified two registry caches and inline cache records on both platforms"
