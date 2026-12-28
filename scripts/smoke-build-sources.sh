#!/bin/sh
set -eu

if [ "$#" -gt 1 ]; then
    echo "Usage: $0 [compose-binary]" >&2
    exit 2
fi
compose_binary=${1-}
case "$compose_binary" in
    ''|/*) ;;
    *) compose_binary="$PWD/$compose_binary" ;;
esac
project="cc-sources-$(uuidgen | tr '[:upper:]' '[:lower:]')"
temporary_directory=$(cd "${TMPDIR:-/tmp}" && pwd -P)
work=$(mktemp -d "$temporary_directory/compose-build-sources.XXXXXXXX")
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_BAKE BUILDX_BUILDER
server=
builder=
docker_host=
docker_id=
native_services='archive recipe text gitpin stdinarchive stdindockerfile stdincontext named'
docker_services='archive text gitpin stdinarchive stdindockerfile stdincontext'

compose() {
    if [ -n "$compose_binary" ]; then
        "$compose_binary" -f compose.yaml -p "$project" "$@"
    else
        container compose -f compose.yaml -p "$project" "$@"
    fi
}

check_docker_engine() {
    if ! current=$(docker --host "$docker_host" info --format '{{.ID}}' </dev/null) ||
        [ -z "$current" ] || [ "$current" != "$docker_id" ]; then
        echo "Docker engine changed during the build source check" >&2
        return 1
    fi
}

local_docker() {
    check_docker_engine && docker --host "$docker_host" "$@"
}

cleanup() {
    status=$?
    if [ -n "$server" ]; then
        kill "$server" 2>/dev/null || :
        wait "$server" 2>/dev/null || :
    fi
    if [ -n "$builder" ]; then
        local_docker buildx rm "$builder" || status=1
    fi
    if [ -n "$docker_id" ]; then
        local_docker version >/dev/null || status=1
        for service in $docker_services; do
            tag="$project/$service:test"
            if local_docker image inspect "$tag" >/dev/null 2>&1; then
                local_docker image rm "$tag" || status=1
            fi
        done
    fi
    for service in $native_services; do
        tag="$project/$service:test"
        if container image inspect "$tag" >/dev/null 2>&1; then
            container image delete "$tag" || status=1
        fi
    done
    cd /
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cd "$work"
mkdir -p www context repo/component local named
printf 'FROM scratch\nCOPY payload /payload\n' >context/Dockerfile
printf 'http-archive\n' >context/payload
tar -czf www/context.tar.gz -C context .
printf 'stdin-archive\n' >context/payload
tar -cf stdin.tar -C context .
cp context/Dockerfile www/RemoteRecipe
printf 'remote-recipe\n' >local/payload
printf 'FROM scratch\nLABEL smoke.source="http-text"\n' >www/Sourcefile
printf 'FROM scratch\nLABEL smoke.source="stdin-context"\n' >stdin.Dockerfile

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
git init -q -b main repo
cp context/Dockerfile repo/component/Dockerfile
printf 'pinned-commit\n' >repo/component/payload
printf 'FROM scratch\nLABEL smoke.source="wrong-directory"\n' >repo/Dockerfile
commit() {
    git -C repo add .
    git -C repo -c user.name=fixture -c user.email=fixture@example.invalid \
        -c commit.gpgSign=false -c core.hooksPath=/dev/null commit --quiet -m "$1"
}
commit pin
pin=$(git -C repo rev-parse HEAD)
printf 'wrong-commit\n' >repo/component/payload
commit head
git clone -q --bare repo www/repo.git

cat >server.py <<'PYTHON'
import http.server
import os
from pathlib import Path
import subprocess

root = str(Path("www").resolve())

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=root, **kwargs)

    def do_GET(self):
        if self.path.startswith("/repo.git/"):
            self.git()
        else:
            super().do_GET()

    def do_POST(self):
        if self.path == "/repo.git/git-upload-pack":
            self.git()
        else:
            self.send_error(404)

    def git(self):
        path, _, query = self.path.partition("?")
        length = self.headers.get("Content-Length", "0")
        response = subprocess.run(
            ["git", "http-backend"],
            input=self.rfile.read(int(length)),
            stdout=subprocess.PIPE,
            check=True,
            env=dict(
                os.environ,
                CONTENT_LENGTH=length,
                CONTENT_TYPE=self.headers.get("Content-Type", ""),
                GIT_HTTP_EXPORT_ALL="1",
                GIT_PROJECT_ROOT=root,
                HTTP_GIT_PROTOCOL=self.headers.get("Git-Protocol", ""),
                PATH_INFO=path,
                QUERY_STRING=query,
                REQUEST_METHOD=self.command,
            ),
        ).stdout
        headers, _, body = response.partition(b"\r\n\r\n")
        fields = [line.decode("ascii").split(": ", 1) for line in headers.splitlines()]
        status = next((int(value.split()[0]) for name, value in fields if name == "Status"), 200)
        self.send_response(status)
        for name, value in fields:
            if name != "Status":
                self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
PYTHON
mkfifo http-port
python3 server.py >http-port &
server=$!
read -r port <http-port
url="http://127.0.0.1:$port"
export NO_PROXY="${NO_PROXY:+$NO_PROXY,}127.0.0.1,host.docker.internal"
export no_proxy="${no_proxy:+$no_proxy,}127.0.0.1,host.docker.internal"

printf 'named-context\n' >named/payload
cat >compose.yaml <<YAML
services:
  archive:
    image: $project/archive:test
    build: "$url/context.tar.gz"
  recipe:
    image: $project/recipe:test
    build: {context: ./local, dockerfile: "$url/RemoteRecipe"}
  text:
    image: $project/text:test
    build: "$url/Sourcefile"
  gitpin:
    image: $project/gitpin:test
    build: "$url/repo.git#$pin:component"
  stdinarchive:
    image: $project/stdinarchive:test
    build: "-"
  stdindockerfile:
    image: $project/stdindockerfile:test
    build: {context: ./local, dockerfile: "-"}
  stdincontext:
    image: $project/stdincontext:test
    build: "-"
  named:
    image: $project/named:test
    build:
      context: ./local
      additional_contexts: {input: ./named}
      dockerfile_inline: |
        FROM scratch
        COPY --from=input payload /payload
YAML

cat >assert-image.py <<'PYTHON'
import json
import sys
import tarfile

archive, source, expected = sys.argv[1:]
with tarfile.open(archive) as outer:
    def read_json(path):
        return json.load(outer.extractfile(path))

    def read_blob(descriptor):
        return "blobs/" + descriptor["digest"].replace(":", "/", 1)

    if "manifest.json" in outer.getnames():
        image, = read_json("manifest.json")
        config = image["Config"]
        layers = image["Layers"]
    else:
        index, = read_json("index.json")["manifests"]
        image = read_json(read_blob(index))
        while "manifests" in image:
            manifest, = image["manifests"]
            image = read_json(read_blob(manifest))
        config = read_blob(image["config"])
        layers = [read_blob(layer) for layer in image["layers"]]

    if source == "label":
        actual = read_json(config)["config"]["Labels"]["smoke.source"]
    else:
        layer, = layers
        with tarfile.open(fileobj=outer.extractfile(layer), mode="r:*") as files:
            member, = [member for member in files if member.name in ("payload", "./payload")]
            actual = files.extractfile(member).read().decode("utf-8")
        expected += "\n"
    if actual != expected:
        sys.exit(f"{archive}: expected {expected!r}, received {actual!r}")
PYTHON

assert_apple_image() {
    container image save -o apple.tar "$project/$1:test"
    python3 assert-image.py apple.tar "$2" "$3"
    rm apple.tar
}

compose build --quiet archive recipe text gitpin
compose build --quiet stdinarchive <stdin.tar
compose build --quiet stdindockerfile <www/RemoteRecipe
compose build --quiet stdincontext <stdin.Dockerfile
assert_apple_image archive payload http-archive
assert_apple_image recipe payload remote-recipe
assert_apple_image text label http-text
assert_apple_image gitpin payload pinned-commit
assert_apple_image stdinarchive payload stdin-archive
assert_apple_image stdindockerfile payload remote-recipe
assert_apple_image stdincontext label stdin-context
echo "Apple built and exported the HTTP, Git and stdin fixtures"

if ! command -v docker >/dev/null 2>&1; then
    echo "Skipped Docker parity and named Buildx smoke because the Docker CLI is unavailable"
    exit 0
fi

docker_host=${DOCKER_HOST:-}
if [ -z "$docker_host" ]; then
    if [ -n "${DOCKER_CONTEXT:-}" ]; then
        docker_host=$(docker context inspect --format '{{.Endpoints.docker.Host}}' -- "$DOCKER_CONTEXT" </dev/null 2>/dev/null) || docker_host=
    else
        docker_host="unix://$HOME/.docker/run/docker.sock"
    fi
fi
case "$docker_host" in
    unix:///*) ;;
    *) echo "Skipped Docker parity and named Buildx smoke because the selected Docker endpoint is not local"; exit 0 ;;
esac
if [ ! -S "${docker_host#unix://}" ] && [ ! -L "${docker_host#unix://}" ]; then
    echo "Skipped Docker parity and named Buildx smoke because the selected Docker socket is unavailable"
    exit 0
fi
unset DOCKER_CONTEXT
export DOCKER_HOST="$docker_host" BUILDX_CONFIG="$work/buildx"
if [ -n "${COMPOSE_SMOKE_DOCKER_ID:-}" ]; then
    check_id=$COMPOSE_SMOKE_DOCKER_ID
    current=$(docker --host "$docker_host" info --format '{{.ID}}' </dev/null)
    if [ "$current" != "$check_id" ]; then
        echo "Docker engine differs from the approved build source endpoint" >&2
        exit 1
    fi
    docker_id=$check_id
elif ! docker_id=$(docker --host "$docker_host" info --format '{{.ID}}' </dev/null 2>/dev/null) || [ -z "$docker_id" ]; then
    echo "Skipped Docker parity and named Buildx smoke because the selected engine is unavailable"
    exit 0
fi
if ! inspect=$(local_docker buildx inspect -- default </dev/null 2>/dev/null) ||
    ! printf '%s\n' "$inspect" | awk '
        /^Driver:/ { driver=$2 }
        /^Status:/ { running=($2 == "running") }
        END { exit !(driver == "docker" && running) }
    '; then
    docker_id=
    echo "Skipped Docker parity and named Buildx smoke because the selected engine needs a running Docker Buildx context builder"
    exit 0
fi
docker_url="$url"
docker_os=$(local_docker info --format '{{.OperatingSystem}}')
if [ "$docker_os" = "Docker Desktop" ]; then
    docker_url="http://host.docker.internal:$port"
fi
docker_build() {
    service=$1
    kind=$2
    expected=$3
    shift 3
    local_docker buildx build --builder default --load --provenance=false --tag "$project/$service:test" "$@"
    local_docker image save -o docker.tar "$project/$service:test"
    python3 assert-image.py docker.tar "$kind" "$expected"
    rm docker.tar
}
docker_build archive payload http-archive "$docker_url/context.tar.gz"
docker_build text label http-text "$docker_url/Sourcefile"
docker_build gitpin payload pinned-commit "$docker_url/repo.git#$pin:component"
docker_build stdinarchive payload stdin-archive - <stdin.tar
docker_build stdindockerfile payload remote-recipe --file - ./local <www/RemoteRecipe
docker_build stdincontext label stdin-context - <stdin.Dockerfile
echo "Docker Buildx produced the same HTTP, Git and stdin contents"

local_docker buildx create --name "$project" --driver docker-container "$docker_host"
builder=$project
local_docker buildx inspect "$builder" --bootstrap
check_docker_engine
compose build --builder "$builder" --check named
if container image inspect "$project/named:test" >/dev/null 2>&1; then
    echo "Buildx check imported an image" >&2
    exit 1
fi
check_docker_engine
compose build --builder "$builder" --quiet named
assert_apple_image named payload named-context
echo "Compose built a named context with the isolated Buildx builder and loaded it into Apple container"
