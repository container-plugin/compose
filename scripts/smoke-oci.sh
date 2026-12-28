#!/bin/sh
set -eu

work=$(mktemp -d)
id="cc-oci-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1 DOCKER_HOST="unix:///tmp/$id.sock" XDG_CACHE_HOME="$work/cache"
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_EXPERIMENTAL_OCI_REMOTE
registry="$id-registry"
network="$id-network"
local_tag=
multi_tag=
extra_tag=
cleanup() {
    status=$?
    container compose -p "$id" down -t 1 --remove-orphans || status=1
    for tag in "$local_tag" "$multi_tag" "$extra_tag"; do
        if [ -n "$tag" ] && container image inspect "$tag" >/dev/null 2>&1; then
            container image delete "$tag" || status=1
        fi
    done
    if container inspect "$registry" >/dev/null 2>&1; then
        container delete --force "$registry" || status=1
    fi
    if container network inspect "$network" >/dev/null 2>&1; then
        container network delete "$network" || status=1
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
cd "$work"
container network create "$network"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
container run -d --name "$registry" --network "$network" -p "127.0.0.1:$port:5000" registry:3
ip=127.0.0.1
host=$ip:$port
if ! curl --noproxy '*' -fsS --retry 2 --retry-connrefused --max-time 5 "http://$host/v2/" >/dev/null; then
    ip=$(container inspect "$registry" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
    host=$ip:5000
fi
echo "Testing the disposable registry at $host"
api=http://$host/v2
export NO_PROXY="${NO_PROXY:+$NO_PROXY,}$ip" no_proxy="${no_proxy:+$no_proxy,}$ip"
curl -fsS --retry 10 --retry-connrefused --retry-max-time 30 --max-time 15 "$api/" >/dev/null
manifest=application/vnd.oci.image.manifest.v1+json
index=application/vnd.oci.image.index.v1+json
artifact=application/vnd.docker.compose.project
get_manifest() { curl -fsS -H "Accept: $manifest, $index" "$api/$1/manifests/$2"; }
put_manifest() { curl -fsS -X PUT -H "Content-Type: $3" --data-binary "@$4" "$api/$1/manifests/$2"; }
sha256() { shasum -a 256 "$1" | awk '{print "sha256:" $1}'; }
put_blob() (
    location=$(curl -fsS -D - -o /dev/null -X POST "$api/$1/blobs/uploads/" |
        awk 'tolower($1) == "location:" {sub(/\r$/, "", $2); print $2}')
    case "$location" in
        "http://$host/"*) ;;
        /*) location=http://$host$location ;;
        *) echo 'Unexpected upload endpoint' >&2; exit 1 ;;
    esac
    case "$location" in *\?*) separator='&' ;; *) separator='?' ;; esac
    curl -fsS -X PUT -H 'Content-Type: application/octet-stream' --data-binary "@$2" \
        "$location${separator}digest=$(sha256 "$2")"
)
remote() {
    ref=$1
    shift
    container compose --insecure-registry "$host" -f "oci://$host/$ref" "$@"
}
compare() {
    resource=$1
    shift
    docker compose --insecure-registry "$host" -f "oci://$host/$resource" "$@" config --format json >docker.json
    remote "$resource" "$@" config --format json >apple.json
    jq -eS . docker.json >expected
    jq -eS . apple.json >actual
    diff -u expected actual
    echo "Matched Docker Compose for $resource"
}
reject() {
    reason=$1
    shift
    if "$@" </dev/null >stdout 2>stderr; then
        echo "Unexpected success for $*" >&2
        exit 1
    fi
    test ! -s stdout
    grep -Fq "$reason" stderr || { cat stderr >&2; exit 1; }
}

cat >base.yaml <<'YAML'
services:
  parent:
    image: alpine:3.22
    command: [tail, -f, /dev/null]
YAML
cat >compose.yaml <<'YAML'
services:
  app:
    extends: {file: base.yaml, service: parent}
    environment: {TITLE: "${CC_TITLE:-default}"}
    env_file: private.env
YAML
printf 'VALUE=from-file\n' >private.env
printf 'services: {app: {environment: {EXTRA: override}}}\n' >override.yaml
# Docker Compose v5.8.1 truncates an inline extends mapping when it rewrites the file.
awk '/^    extends:/ {print "    extends:\n      file: base.yaml\n      service: parent"; next} {print}' \
    compose.yaml >reference.yaml
export CC_TITLE=publish-time
for version in 1.0 1.1; do
    container compose -f compose.yaml -f override.yaml publish --insecure-registry \
        --oci-version "$version" -y --with-env "$host/example:$version"
    docker compose -f reference.yaml -f override.yaml publish --insecure-registry \
        --oci-version "$version" -y --with-env "$host/reference:$version"
done
container compose publish --insecure-registry -y "$host/example:omit"
get_manifest example omit >omit.json
jq -e 'all(.layers[]; .mediaType == "application/vnd.docker.compose.file+yaml")' omit.json >/dev/null
first=$(jq -er '.layers[0].digest' omit.json)
curl -fsS "$api/example/blobs/$first" >source.yaml
grep -Fq "\${CC_TITLE:-default}" source.yaml
if grep -Eq 'publish-time|private.env|from-file' source.yaml; then
    echo 'Publication exposed a host value or local env_file path' >&2
    exit 1
fi
reject 'not found' remote example:omit config
get_manifest example 1.0 | jq -e '(.artifactType == null) and (.config.mediaType == "application/vnd.docker.compose.config.empty.v1+json")' >/dev/null
get_manifest example 1.1 >manifest.json
jq -e --arg type "$artifact" '.artifactType == $type and (.layers | length == 4)' manifest.json >/dev/null
pin=$(sha256 manifest.json)
export CC_TITLE=read-time
for ref in example:1.0 example:1.1 reference:1.0 reference:1.1 "example@$pin"; do
    compare "$ref"
    jq -e '.services.app.environment == {TITLE:"read-time", VALUE:"from-file", EXTRA:"override"}' apple.json >/dev/null
done
printf 'COMPOSE_FILE=oci://%s/example:1.1\n' "$host" >remote.env
container compose --insecure-registry "$host" --env-file remote.env config --format json >from-env.json
jq -eS . from-env.json >actual
diff -u expected actual
reject 'operation cancelled' remote example:1.1 up -d
remote example:1.1 -p "$id" up -y --wait --wait-timeout 45
test "$(container compose -p "$id" exec -T app printenv TITLE)" = read-time
test "$(container compose -p "$id" exec -T app printenv VALUE)" = from-file
container inspect "$id-app-1" | jq -e --arg ref "oci://$host/example:1.1" \
    '.[0].configuration.labels["com.docker.compose.project.config_files"] == $ref' >/dev/null
container compose -p "$id" down -t 1

reject 'HTTP 404' remote unknown:absent config -q
jq '.layers[-1].annotations["com.docker.compose.envfile"] = "../escape.env"' manifest.json >unsafe.json
put_manifest example unsafe "$manifest" unsafe.json
reject 'invalid or repeated' remote example:unsafe config -q
jq '.layers += [.layers[-1]]' manifest.json >duplicate.json
put_manifest example duplicate "$manifest" duplicate.json
reject 'invalid or repeated' remote example:duplicate config -q
cat >outside.yaml <<'YAML'
services: !override
  app: {image: alpine, env_file: !override [../private.env]}
YAML
put_blob example outside.yaml
jq --arg hash "$(sha256 outside.yaml)" --argjson size "$(wc -c <outside.yaml)" \
    '.layers = [.layers[0]] | .layers[0].digest = $hash | .layers[0].size = $size' manifest.json >outside.json
put_manifest example outside "$manifest" outside.json
reject 'inside the Compose artifact' remote example:outside config -q
cat >outside.yaml <<'YAML'
services:
  app:
    image: alpine
    pre_start: !override
      - command: [setup]
        label_file: ../private.env
YAML
put_blob example outside.yaml
jq --arg hash "$(sha256 outside.yaml)" --argjson size "$(wc -c <outside.yaml)" \
    '.layers[0].digest = $hash | .layers[0].size = $size' outside.json >outside-init.json
put_manifest example outside-init "$manifest" outside-init.json
reject 'inside the Compose artifact' remote example:outside-init config -q
cat >init.yaml <<'YAML'
services:
  app:
    image: alpine
    pre_start:
      - command: [setup]
        env_file: private.env
YAML
container compose -f init.yaml publish --insecure-registry --with-env -y "$host/example:init"
remote example:init config --format json | jq -e \
    '.services.app.pre_start[0].environment.VALUE == "from-file" and (.services.app.environment == null)' >/dev/null
test -z "$(find "$XDG_CACHE_HOME" -name escape.env -print -quit)"

mkdir -p component/definitions component/scope
cat >component/compose.yaml <<'YAML'
services: {root: {image: alpine:3.22}}
include:
  - path: [definitions/base.yaml, definitions/override.yaml]
    project_directory: scope
    env_file: defaults.env
YAML
cat >component/definitions/base.yaml <<'YAML'
include: [nested.yaml]
services:
  app:
    extends: {file: shared.yaml, service: parent}
    environment: {SCOPED: "${OCI_SCOPED:-consumer-default}"}
YAML
cat >component/definitions/override.yaml <<'YAML'
services:
  app:
    labels: {override: from-override}
YAML
cat >component/scope/nested.yaml <<'YAML'
services:
  sidecar:
    image: alpine:3.22
    label_file: private.labels
    labels: {overlap: explicit}
    environment: {NESTED: "${OCI_NESTED:-consumer-default}"}
YAML
printf 'services: {parent: {image: alpine:3.22}}\n' >component/scope/shared.yaml
printf 'overlap=ignored\nfrom-file=label-value\n' >component/scope/private.labels
printf 'OCI_SCOPED=publish-scope\n' >component/defaults.env
printf 'OCI_NESTED=nested-scope\n' >component/scope/.env
reject 'publication cancelled' container compose -f component/compose.yaml publish \
    --insecure-registry --with-env "$host/includes:unconfirmed"
for selection in full omit; do
    case "$selection" in full) set -- --with-env ;; omit) set -- ;; esac
    container compose -f component/compose.yaml publish --insecure-registry -y "$@" \
        "$host/includes:$selection"
    get_manifest includes "$selection" >includes.json
    jq -er '.layers[] | select(.mediaType == "application/vnd.docker.compose.file+yaml") | .digest' \
        includes.json >include-layers
    while IFS= read -r layer; do
        curl -fsS "$api/includes/blobs/$layer" >included-source.yaml
        if grep -Eq 'definitions/|scope/|defaults[.]env|private[.]labels|nested[.]yaml|shared[.]yaml|publish-scope|nested-scope' included-source.yaml; then
            echo 'Publication exposed a local include path or interpolation value' >&2
            exit 1
        fi
    done <include-layers
    if [ "$selection" = full ]; then
        expected_env_layers=3
    else
        expected_env_layers=1
    fi
    jq -e --argjson count "$expected_env_layers" \
        '[.layers[] | select(.mediaType == "application/vnd.docker.compose.envfile")] | length == $count' \
        includes.json >/dev/null
done
container compose -p "$id" -f component/compose.yaml config --format json >include-local.json
mv component component-offline
project_fields='del(.services.sidecar.label_file)'
jq -eS "$project_fields" include-local.json >include-expected.json
remote includes:full -p "$id" config --format json | jq -eS "$project_fields" >include-actual.json
diff -u include-expected.json include-actual.json
docker compose --insecure-registry "$host" -p "$id" -f "oci://$host/includes:full" config --format json |
    jq -eS "$project_fields" >include-docker.json
diff -u include-expected.json include-docker.json
remote includes:omit config --format json | jq -e \
    '.services.app.environment.SCOPED == "consumer-default"
     and .services.sidecar.environment.NESTED == "consumer-default"
     and .services.sidecar.labels == {"from-file":"label-value", overlap:"explicit"}' >/dev/null

parent_layer=$(jq -er '.layers[] | select(.annotations["com.docker.compose.extends"] == "true") | .annotations["com.docker.compose.file"]' manifest.json)
for declaration in \
    'include: [../private.env]' \
    'include: [{path: child.yaml, project_directory: ..}]' \
    "include: [{path: $parent_layer, env_file: ../private.env}]"; do
    printf '%s\n' "$declaration" >outside.yaml
    put_blob example outside.yaml
    jq --arg hash "$(sha256 outside.yaml)" --argjson size "$(wc -c <outside.yaml)" \
        '.layers = [.layers[0], .layers[2]] | .layers[0].digest = $hash | .layers[0].size = $size' \
        manifest.json >outside-include.json
    put_manifest example outside-include "$manifest" outside-include.json
    reject 'inside the Compose artifact' remote example:outside-include config -q
done

seed_tag="$host/seed:$id"
container image tag alpine:3.22 "$seed_tag"
local_tag=$seed_tag
container image save --platform linux/arm64 -o seed.tar "$seed_tag"
container image load -i seed.tar
mkdir seed
tar -C seed -xf seed.tar
blob_file() { printf 'seed/blobs/sha256/%s' "${1#sha256:}"; }
exported_index=$(jq -er '.manifests[0].digest' seed/index.json)
image_manifest=$(jq -er '.manifests[0].digest' "$(blob_file "$exported_index")")
jq -r '.config.digest, .layers[].digest' "$(blob_file "$image_manifest")" >blobs
cat >images.yaml <<YAML
services: {app: {image: "$seed_tag", build: ., platform: linux/arm64}}
jobs: {task: {image: "$seed_tag", triggers: {manual: true}}}
YAML
container compose -f images.yaml publish --resolve-image-digests -y --insecure-registry "$host/pinned:test"
get_manifest seed "$id" >seed-index.json
image_index=$(sha256 seed-index.json)
test "$image_index" = "$exported_index"
cmp "$(blob_file "$exported_index")" seed-index.json
get_manifest pinned test >pinned.json
project_digest=$(sha256 pinned.json)
docker compose --insecure-registry "$host" -f "oci://$host/pinned:test" config --format json >docker-paths.json
remote pinned:test config --format json >apple-paths.json
for engine in docker apple; do
    case "$engine" in docker) cache=docker-compose ;; apple) cache=container-compose ;; esac
    jq -e --arg expected "$XDG_CACHE_HOME/$cache/oci/${project_digest#sha256:}" \
        '.services.app.build.context == $expected' "$engine-paths.json" >/dev/null
done
compare pinned:test --project-directory "$work"
jq -e --arg image "$host/seed@$image_index" '.services.app.image == $image and .jobs.task.image == $image' apple.json >/dev/null
printf 'include: [images.yaml]\n' >image-include.yaml
container compose -f image-include.yaml publish --resolve-image-digests -y \
    --insecure-registry "$host/pinned:include"
get_manifest seed "$id" >republished.json
cmp seed-index.json republished.json
remote pinned:include config --format json | jq -e --arg image "$host/seed@$image_index" \
    '.services.app.image == $image and .jobs.task.image == $image' >/dev/null
container compose -f images.yaml publish --app -y --insecure-registry "$host/application:test"
compare application:test --project-directory "$work"
jq -e --arg image "$host/seed@$image_index" '.services.app.image == $image and .jobs.task.image == $image' apple.json >/dev/null
get_manifest application test >app.json
subject=$(sha256 app.json)
status=$(curl -sS -w '%{http_code}' -o referrers.json -H "Accept: $index" "$api/application/referrers/$subject")
case "$status" in
    404) get_manifest application "sha256-${subject#sha256:}" >referrers.json ;;
    200) ;;
    *) echo "Unexpected referrers HTTP status $status" >&2; exit 1 ;;
esac
app_index=$(jq -er --arg type "$artifact" '.manifests[] | select(.artifactType == $type) | .digest' referrers.json)
get_manifest application "$app_index" >index.json
jq -e --arg subject "$subject" --arg image "$image_index" \
    '.subject.digest == $subject and (.manifests | length == 2) and all(.manifests[]; .digest == $image)' index.json >/dev/null
remote "application@$app_index" --project-directory "$work" config --format json >index-model.json
jq -eS . index-model.json >actual
diff -u expected actual
get_manifest application "$image_index" >copied
cmp seed-index.json copied
get_manifest application "$image_manifest" >copied
cmp "$(blob_file "$image_manifest")" copied
while IFS= read -r layer; do
    curl -fsS "$api/application/blobs/$layer" >copied
    cmp "$(blob_file "$layer")" copied
done <blobs

multi_tag="$host/multi:$id"
extra_tag="$host/extra:$id"
mkdir context
cat >context/Dockerfile <<'DOCKERFILE'
FROM scratch
ARG TARGETARCH
LABEL probe.arch=$TARGETARCH
COPY message /message
DOCKERFILE
printf 'Two architectures\n' >context/message
cat >multi.yaml <<YAML
services:
  test:
    image: "$multi_tag"
    platform: linux/arm64
    build: {context: ./context, platforms: [linux/arm64, linux/amd64], tags: ["$extra_tag"]}
YAML
container compose -f multi.yaml -p "$id" build -q
container image inspect "$multi_tag" | jq -e '.[0] |
    select((.variants | map(.platform.architecture) | sort) == ["amd64", "arm64"]) |
    select(all(.variants[]; .config.config.Labels["probe.arch"] == .platform.architecture)) |
    .configuration.descriptor.digest' >built-digest
container image inspect "$extra_tag" | jq -e '.[0].configuration.descriptor.digest' | cmp - built-digest
CONTAINER_DEFAULT_PLATFORM=linux/arm64 container compose -f multi.yaml -p "$id" publish \
    --insecure-registry --app -y "$host/bundle:multi"
get_manifest multi "$id" >multi-index.json
test "$(sha256 multi-index.json)" = "$(container image inspect "$multi_tag" | jq -er '.[0].configuration.descriptor.digest')"
jq -e '[.manifests[].platform | select(.os == "linux") | .architecture] | sort == ["amd64","arm64"]' \
    multi-index.json >/dev/null
get_manifest bundle "$(sha256 multi-index.json)" >copied
cmp multi-index.json copied
jq -r '.manifests[].digest' multi-index.json >manifests
while IFS= read -r digest; do
    get_manifest bundle "$digest" >copied
    test "$(sha256 copied)" = "$digest"
done <manifests
echo "Both architectures survived publication and application copying"
cat >context/Dockerfile <<'DOCKERFILE'
FROM scratch
ARG TARGETARCH
COPY $TARGETARCH /value
DOCKERFILE
echo first >context/arm64
if container compose -f multi.yaml -p "$id" build -q >failed-build.log 2>&1; then
    echo 'Expected the missing amd64 input to fail the build' >&2
    exit 1
fi
grep -q 'amd64' failed-build.log
for tag in "$multi_tag" "$extra_tag"; do
    container image inspect "$tag" | jq -e '.[0].configuration.descriptor.digest' | cmp - built-digest
done
echo "A failed second platform preserved both tags"
echo "OCI interoperability, environment isolation and application image copying passed for $id"
