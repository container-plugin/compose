#!/bin/sh
set -eu

repo=${DOCKER_COMPOSE_CHECKOUT:-"$HOME/Projects/github.com/docker/compose"}
here=$(CDPATH='' cd "$(dirname "$0")" && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/compose-reference.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
work=$(CDPATH='' cd "$work" && pwd -P)
mkdir "$work/source" "$work/cli-plugins" "$work/tmp"
export TMPDIR="$work/tmp" COMPOSE_COMPARE_JOBS="${COMPOSE_COMPARE_JOBS:-2}"
revision=$("$here/compare.sh" --docker-revision)
version=$(git -C "$repo" describe --tags --match 'v[0-9]*' "$revision")
git -C "$repo" archive --format=tar --output="$work/source.tar" "$revision"
tar -xf "$work/source.tar" -C "$work/source"
(
    cd "$work/source"
    go build -mod=readonly -p "$COMPOSE_COMPARE_JOBS" \
        -ldflags "-s -w -X github.com/docker/compose/v5/internal.Version=$version" \
        -o "$work/cli-plugins/docker-compose" ./cmd
)
plugins=${DOCKER_PLUGIN_DIR:-"${DOCKER_CONFIG:-"$HOME/.docker"}/cli-plugins"}
if [ -x "$plugins/docker-buildx" ]; then
    ln -s "$(CDPATH='' cd "$plugins" && pwd -P)/docker-buildx" "$work/cli-plugins/docker-buildx"
fi
export DOCKER_CONFIG="$work"
test "$(docker compose version --short)" = "${version#v}"
docker buildx version
printf 'Comparing Docker Compose %s at %s\n' "$version" "$revision"
"$@"
