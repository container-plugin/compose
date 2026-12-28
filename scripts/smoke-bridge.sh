#!/bin/sh
set -eu

work=$(mktemp -d)
image="cc-transform-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME
cleanup() {
    if container image inspect "$image" >/dev/null 2>&1; then
        container image delete "$image"
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/src"
cat > "$work/src/Dockerfile" <<'DOCKERFILE'
FROM alpine:3.22
LABEL com.docker.compose.bridge=transformation
COPY example /templates/example
COPY transform /transform
ENTRYPOINT ["/bin/sh", "/transform"]
DOCKERFILE
printf 'original\n' > "$work/src/example"
cat > "$work/src/transform" <<'SCRIPT'
set -eu
test -r /in/compose.yaml
if touch /in/write-probe 2>/dev/null; then
    echo 'The model mount is writable' >&2
    exit 30
fi
if [ -f /templates/mount-probe ] && touch /templates/write-probe 2>/dev/null; then
    echo 'The templates mount is writable' >&2
    exit 31
fi
cp /in/compose.yaml /out/model.yaml
cat /templates/example >> /out/generated
if [ -f /templates/fail ]; then exit 29; fi
SCRIPT
container build -t "$image" "$work/src"
container compose bridge transformations ls -q | grep -Fqx "docker.io/library/$image:latest"
container compose bridge transformations list --format json | jq -e --arg image "$image" \
    'any(.[]; .RepoTags[0] == ("docker.io/library/" + $image + ":latest"))' >/dev/null
container compose bridge transformations list --format '{{json.}}' | jq -es --arg image "$image" \
    'any(.[]; .RepoTags[0] == ("docker.io/library/" + $image + ":latest"))' >/dev/null
container compose bridge transformations list --format PRETTY | awk -v name="$image" \
    '$2 == name && $3 == "latest" { found = 1 } END { exit !found }'
punctuation=": comma, equals= \"double\" 'single'"
create_cwd="$work/cwd$punctuation"
create_tmp="$work/tmp$punctuation"
create_parent="destination$punctuation"
mkdir "$create_cwd" "$create_tmp"
(
    cd "$create_cwd"
    TMPDIR="$create_tmp" container compose bridge transformations create --from "$image" "$create_parent/custom"
)
custom="$create_cwd/$create_parent/custom"
cmp "$work/src/example" "$custom/templates/example"
grep -qx 'COPY templates /templates' "$custom/Dockerfile"
cat > "$work/compose.yaml" <<'YAML'
services:
  web:
    image: alpine:3.22
    ports: ["12345:8080"]
    environment: {LITERAL: "test$$value"}
    configs: [message]
configs:
  message: {file: message.txt}
YAML
echo 'file-content' > "$work/message.txt"
output="$work/result"
convert() {
    container compose -p "$image" -f "$work/compose.yaml" bridge convert \
        --output "$output" -t "$image" "$@"
}
convert
cmp "$work/src/example" "$output/generated"
grep -Fq 'file-content' "$output/model.yaml"
grep -Fq "test\$value" "$output/model.yaml"
grep -Fq 'expose:' "$output/model.yaml"
if convert </dev/null; then echo 'Replaced nonempty output without approval' >&2; exit 1; fi
templates="$work/templates: override"
mv "$custom/templates" "$templates"
echo 'updated' > "$templates/example"
touch "$templates/mount-probe" "$templates/fail"
status=0
convert --templates "$templates" -y || status=$?
if [ "$status" -ne 29 ]; then
    echo "Expected transformer exit 29, got $status" >&2
    exit 1
fi
cmp "$work/src/example" "$output/generated"
unlink "$templates/fail"
mv "$templates" "$work/templates$punctuation"
templates="$work/templates$punctuation"
output="$work/output$punctuation/result"
convert --templates "$templates" -y -t "$image"
printf 'updated\nupdated\n' > "$work/expected"
cmp "$work/expected" "$output/generated"
test -z "$(find "$work" -name '.compose-bridge-*' -print -quit)"
echo "Native bridge conversion, extraction and output recovery passed for $image"
