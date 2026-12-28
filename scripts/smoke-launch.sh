#!/bin/sh
set -eu

binary=${1-}
container list --all --format json >/dev/null
export COMPOSE_DISABLE_ENV_FILE=1 CC_LAUNCH_TOKEN=mount-proof
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
project="cc-launch-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
work=$(mktemp -d)
invoke() {
    set -- -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
cleanup() {
    invoke down --remove-orphans -v --timeout 2 || echo "Cleanup failed for $project" >&2
    container image delete "$project:probe" >/dev/null 2>&1 || :
    rm -rf "$work"
}
cat > "$work/Dockerfile" <<'DOCKERFILE'
FROM docker.io/library/alpine:3.22
ENTRYPOINT ["/bin/sh", "-ec", "test \"$#\" = 1; test \"$1\" = 'two words'; test \"$(stat -c %a /run/secrets/token)\" = 444; test \"$(cat /run/secrets/token)\" = mount-proof; test \"$(cat /run/secrets/local)\" = file-proof; test \"$(stat -c %a /run/secrets/local)\" = 440; case \" $(id -G) \" in *' 7654 '*) echo launch-proof ;; *) exit 8 ;; esac", "fixed", "two words"]
CMD ["discard-me"]
DOCKERFILE
printf 'file-proof' > "$work/local"
chmod 600 "$work/local"
cat > "$work/compose.yaml" <<YAML
services:
  proof:
    image: '$project:probe'
    build: .
    pull_policy: never
    group_add: ["7654"]
    command: []
    network_mode: none
    secrets:
      - token
      - {source: local, mode: '0640'}
secrets:
  token:
    environment: CC_LAUNCH_TOKEN
  local:
    file: ./local
YAML
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
invoke build
invoke run --rm -T proof > "$work/output"
grep -x launch-proof "$work/output"

cat > "$work/compose.yaml" <<'YAML'
services:
  source:
    image: docker.io/library/alpine:3.22
    network_mode: none
    volumes: [{type: volume, target: /scratch, read_only: true}]
  relay:
    image: docker.io/library/alpine:3.22
    network_mode: none
    volumes_from: [source:ro]
  consumer:
    image: docker.io/library/alpine:3.22
    network_mode: none
    volumes_from: [relay:rw]
YAML
invoke create
volume_name() {
    container inspect "$project-$1-1" | jq -er '.[0].configuration.mounts[] |
        select(.destination == "/scratch" and (.options | index("ro"))) | .type.volume.name'
}
shared=$(volume_name source)
[ "$(volume_name relay)" = "$shared" ]
[ "$(volume_name consumer)" = "$shared" ]
invoke down -v
container volume list --format json | jq -e --arg shared "$shared" 'all(.[]; .id != $shared)' >/dev/null
