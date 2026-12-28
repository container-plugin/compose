#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-build-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
work=$(mktemp -d)
cp -R Tests/Fixtures/Smoke/build "$work/context"
cd "$work/context"
compose() { container compose -f compose.yaml -p "$project" "$@"; }
watcher=
cleanup() {
    if [ -n "$watcher" ]; then
        kill -TERM "$watcher" 2>/dev/null || :
        wait "$watcher" 2>/dev/null || :
    fi
    compose down --remove-orphans -v -t 2 || echo "Cleanup failed for $project" >&2
    if container image inspect "$project-sample" >/dev/null 2>&1; then
        container image delete "$project-sample"
    fi
    cd /
    rm -rf "$work"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
echo first > message
compose build --print | jq -e --arg tag "$project-sample" \
    '.target.sample.tags == [$tag] and .group.default.targets == ["sample"]' >/dev/null
compose build --quiet >"$work/build.log" 2>&1 || { cat "$work/build.log" >&2; exit 1; }
[ ! -s "$work/build.log" ]
compose up -d --no-build
[ "$(compose exec -T sample cat /message)" = first ]
container compose -f compose.yaml -p "$project" watch --no-up --prune sample >"$work/watch.log" 2>&1 &
watcher=$!
deadline=$(( $(date +%s) + 120 ))
check_watch() {
    if ! kill -0 "$watcher" 2>/dev/null || [ "$(date +%s)" -ge "$deadline" ]; then
        cat "$work/watch.log" >&2
        echo "Timed out or lost watcher for $project" >&2
        exit 1
    fi
}
until grep -q 'Watch enabled' "$work/watch.log"; do
    check_watch
    container inspect "$project-sample-1" >/dev/null
done
echo second > message
until [ "$(compose exec -T sample cat /message 2>/dev/null || true)" = second ]; do
    check_watch
done
kill -TERM "$watcher"
wait "$watcher"
watcher=
if grep -E 'watch (could not retain|image cleanup .* failed|.*temporary watch image)' "$work/watch.log"; then
    exit 1
fi
namespace="compose-watch.invalid/$(printf '%s' "$project" | shasum -a 256 | awk '{print $1}'):"
container image list --format json | jq -e --arg prefix "$namespace" \
    'all(.[]; (.configuration.name | startswith($prefix)) | not)' >/dev/null
compose --dry-run down --rmi local -t 2
container image inspect "$project-sample" >/dev/null
compose down --rmi local -t 2
if container image inspect "$project-sample" >/dev/null 2>&1; then
    echo "down --rmi local left the project image behind" >&2
    exit 1
fi
compose down --rmi local -t 2
cleanup
trap - EXIT HUP INT TERM
echo "Native build, watch rebuild and image cleanup passed for $project"
