#!/bin/sh
set -eu

binary=${1-}
image=alpine:3.22
token=$(uuidgen)
project="cc-reconcile-$(printf '%s' "$token" | tr '[:upper:]' '[:lower:]')"
app="$project-app-1"
peer="$project-peer-1"
disk="${project}_disk"
network="${project}_lan"
renamed_network="${project}_lan_v2"
conflicting_network="${project}_conflict"
binding="${project}_binding"

fail() { printf '%s\n' "$*" >&2; exit 1; }

container image inspect "$image" >/dev/null || fail "The smoke test requires a local $image image"
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
compose_file="$work/compose.yaml"
started=false
conflict_created=false
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

invoke() {
    if [ -n "$binary" ]; then "$binary" "$@"; else container compose "$@"; fi
}
compose() {
    invoke --ansi never --progress plain -p "$project" -f "$compose_file" "$@"
}
up() { compose up --wait --wait-timeout 30 --timeout 2 "$@" </dev/null; }
guest() { compose exec -T app "$@"; }

render() {
    cat >"$work/compose.next" <<YAML
services:
  app:
    image: $image
    pull_policy: never
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    networks: [lan]
    volumes: [disk:/data, binding:/host]
YAML
    if [ "$#" -eq 5 ]; then
        cat >>"$work/compose.next" <<YAML
  peer:
    image: $image
    pull_policy: never
    mem_limit: 256m
    command: [tail, -f, /dev/null]
    networks: [lan]
YAML
    fi
    cat >>"$work/compose.next" <<YAML
volumes:
  disk:
    driver_opts: {size: 64m}
    labels: {smoke.generation: '$1'}
    x-disposable: $2
  binding:
    driver: local
    driver_opts: {type: none, o: bind, device: './$3'}
networks:
  lan:
    name: '${5-$network}'
    labels: {smoke.generation: '$4'}
    driver_opts: {com.docker.network.driver.mtu: '$4'}
YAML
    mv "$work/compose.next" "$work/compose.yaml"
}

app_created() { container inspect "$app" | jq -er '.[0].configuration.creationDate | strings | select(length > 0)'; }
network_guest() {
    id="$project-$1-1"
    identity=$(container inspect "$id" | jq -cer --arg id "$id" --arg network "$2" '
        .[0]
        | select(.id == $id and .status.state == "running")
        | select([.configuration.networks[].network] == [$network])
        | select([.status.networks[].network] == [$network])
        | select(.configuration.creationDate | strings | length > 0)
        | [.id, .configuration.creationDate, .status.startedDate]') ||
        fail "Could not verify that $id is running on $2"
    compose exec -T "$1" sh -ec '
        test "$(cat /sys/class/net/eth0/mtu)" = "$1"
        test "$(cat /tmp/marker)" = "$2"
    ' sh "$3" "$4" || fail "Unexpected MTU or marker in $id"
    printf '%s\n' "$identity"
}
resource_identity() {
    container "$1" inspect "$2" | jq -cer --arg id "$2" --arg generation "$3" '
        .[0]
        | (.id // .configuration.name) as $actual
        | select($actual == $id)
        | .configuration
        | select(.labels["smoke.generation"] == $generation)
        | select(.creationDate | strings | length > 0)
        | [$actual, .creationDate, .labels["smoke.generation"]]'
}
binding_source() {
    rows=$(compose volumes --format json) || return 1
    source=$(printf '%s\n' "$rows" | jq -ers --arg name "$binding" '
        map(select(.Name == $name)) | select(length == 1) | .[0].Mountpoint') || return 1
    (CDPATH='' cd "$source" && pwd -P)
}

native_absent() {
    jq -e --arg project "$project" '
        type == "array" and all(.[];
            (.id // .configuration.name) as $id |
            ($ARGS.positional | index($id)) == null and
            .configuration.labels["com.docker.compose.project"] != $project)' --args "$@" >/dev/null
}
network_absent() {
    networks=$(container network list --format json) || return 1
    printf '%s\n' "$networks" | jq -e --arg name "$1" '
        type == "array" and all(.[]; (.id // .configuration.name) != $name)' >/dev/null
}
empty_project() {
    containers=$(container list --all --format json) || return 1
    networks=$(container network list --format json) || return 1
    volumes=$(container volume list --format json) || return 1
    registered=$(compose volumes -q) || return 1
    printf '%s\n' "$containers" | native_absent "$app" "$peer" &&
        printf '%s\n' "$networks" | native_absent "$network" "$renamed_network" "$conflicting_network" &&
        printf '%s\n' "$volumes" | native_absent "$disk" && [ -z "$registered" ]
}
bind_data_intact() {
    [ "$(cat "$work/first/marker")" = first ] && [ "$(cat "$work/second/marker")" = second ]
}
cleanup() {
    status=$?
    if [ "$started" = true ]; then
        cleanup_failed=false
        if [ "$conflict_created" = true ]; then
            container network delete "$conflicting_network" || cleanup_failed=true
        fi
        compose down --remove-orphans -v --timeout 2 </dev/null || cleanup_failed=true
        if [ -f "$work/before-rename.yaml" ] && ! network_absent "$network"; then
            compose_file="$work/before-rename.yaml"
            compose down --remove-orphans -v --timeout 2 </dev/null || cleanup_failed=true
        fi
        if [ "$cleanup_failed" = true ] || ! empty_project || ! bind_data_intact; then
            printf 'Cleanup verification failed for %s. Kept files at %s\n' "$project" "$work" >&2
            exit 1
        fi
    fi
    rm -rf -- "$work" || status=1
    if [ "$status" = 0 ]; then
        printf 'Native volume, bind and network reconciliation passed for %s\n' "$project"
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/first" "$work/second"
printf 'first\n' >"$work/first/marker"
printf 'second\n' >"$work/second/marker"
render initial false first 1400
empty_project || fail "Could not verify an empty project $project"
started=true
up
initial_app=$(app_created)
initial_disk=$(resource_identity volume "$disk" initial)
initial_network=$(resource_identity network "$network" 1400)
guest sh -ec 'echo retained >/data/marker; echo initial >/tmp/marker'
[ "$(guest cat /host/marker)" = first ] || fail "First bind source was not mounted"
[ "$(guest cat /sys/class/net/eth0/mtu)" = 1400 ] || fail "Incorrect initial MTU"

render updated false first 1400
up
[ "$(resource_identity volume "$disk" initial)" = "$initial_disk" ] || fail "Volume changed without consent"
[ "$(app_created)" = "$initial_app" ] || fail "Container changed without consent"
guest sh -ec 'test "$(cat /data/marker)" = retained; test "$(cat /tmp/marker)" = initial'

render updated true first 1400
up
updated_disk=$(resource_identity volume "$disk" updated)
[ "$updated_disk" != "$initial_disk" ] || fail "Disposable volume identity did not change"
guest sh -ec '
    test ! -e /data/marker
    test ! -e /tmp/marker
    echo fresh >/data/marker
    echo updated >/tmp/marker'
updated_app=$(app_created)
up
[ "$(resource_identity volume "$disk" updated)" = "$updated_disk" ] || fail "Unchanged disposable volume was recreated"
[ "$(app_created)" = "$updated_app" ] || fail "Unchanged container was recreated"
[ "$(guest cat /data/marker)" = fresh ] || fail "Unchanged disposable volume lost its marker"
[ "$(guest cat /tmp/marker)" = updated ] || fail "Unchanged container lost its marker"

render updated true second 1400
if diagnostic=$(up 2>&1); then fail "Bind registration changed without consent"; fi
case "$diagnostic" in
    *"$binding"*"different mount configuration"*) ;;
    *) fail "Expected a bind registration conflict, got $diagnostic" ;;
esac
[ "$(app_created)" = "$updated_app" ] || fail "Bind conflict replaced the container"
[ "$(binding_source)" = "$work/first" ] || fail "Bind conflict changed the registered source"
[ "$(guest cat /host/marker)" = first ] || fail "Bind conflict changed the live mount"
up --yes
[ "$(binding_source)" = "$work/second" ] || fail "Confirmed source was not registered"
[ "$(guest cat /host/marker)" = second ] || fail "Confirmed source was not mounted"
bind_data_intact || fail "Bind reconciliation altered host data"
bound_app=$(app_created)
guest sh -ec 'test ! -e /tmp/marker; echo bound >/tmp/marker'

render updated true second 1400 "$network"
up --no-deps peer
compose exec -T peer sh -ec 'echo peer >/tmp/marker'
bound_peer=$(network_guest peer "$network" 1400 peer)
original_app=$(network_guest app "$network" 1400 bound)
[ "$(app_created)" = "$bound_app" ] || fail "Starting peer replaced app"

render updated true second 1450 "$network"
diagnostic=$(up --no-deps app 2>&1) || fail "Partial network reconciliation failed. $diagnostic"
case "$diagnostic" in
    *"$network"*"$peer"*"outside the current selection"*) printf '%s\n' "$diagnostic" ;;
    *) fail "Expected the shared network warning, got $diagnostic" ;;
esac
[ "$(resource_identity network "$network" 1400)" = "$initial_network" ] || fail "Partial selection changed the network"
[ "$(network_guest app "$network" 1400 bound)" = "$original_app" ] || fail "Partial selection changed app"
[ "$(network_guest peer "$network" 1400 peer)" = "$bound_peer" ] || fail "Partial selection changed peer"

if diagnostic=$(up app peer 2>&1); then fail "Network changed without --force-recreate"; fi
case "$diagnostic" in
    *"$network"*"--force-recreate"*) printf '%s\n' "$diagnostic" ;;
    *) fail "Expected a network conflict, got $diagnostic" ;;
esac
[ "$(resource_identity network "$network" 1400)" = "$initial_network" ] || fail "Network changed on refusal"
[ "$(network_guest app "$network" 1400 bound)" = "$original_app" ] || fail "Network conflict changed app"
[ "$(network_guest peer "$network" 1400 peer)" = "$bound_peer" ] || fail "Network conflict changed peer"

container network create "$conflicting_network"
conflict_created=true
conflicting_subnet=$(container network inspect "$conflicting_network" |
    jq -er '.[0].status.ipv4Subnet | strings | select(length > 0)')
peer_ip=$(container inspect "$peer" |
    jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
guest ping -c 1 -W 3 "$peer_ip"
printf '    ipam: {config: [{subnet: "%s"}]}\n' "$conflicting_subnet" >>"$compose_file"
if up --force-recreate app peer; then fail "Forced replacement accepted an occupied subnet"; fi
[ "$(resource_identity network "$network" 1400)" = "$initial_network" ] || fail "Subnet conflict removed the live network"
[ "$(network_guest app "$network" 1400 bound)" = "$original_app" ] || fail "Subnet conflict changed app"
[ "$(network_guest peer "$network" 1400 peer)" = "$bound_peer" ] || fail "Subnet conflict changed peer"
guest ping -c 1 -W 3 "$peer_ip"
container network delete "$conflicting_network"
conflict_created=false

up --force-recreate app peer
actual_subnet=$(container network inspect "$network" | jq -er '.[0].status.ipv4Subnet')
[ "$actual_subnet" = "$conflicting_subnet" ] || fail "Retry did not apply the requested subnet"
updated_network=$(resource_identity network "$network" 1450)
[ "$updated_network" != "$initial_network" ] || fail "Network identity did not change"
guest sh -ec '
    test ! -e /tmp/marker
    echo network >/tmp/marker'
compose exec -T peer sh -ec 'test ! -e /tmp/marker; echo network >/tmp/marker'
network_app=$(network_guest app "$network" 1450 network)
network_peer=$(network_guest peer "$network" 1450 network)
[ "$network_app" != "$original_app" ] || fail "Forced replacement reused app"
[ "$network_peer" != "$bound_peer" ] || fail "Forced replacement reused peer"

cp "$compose_file" "$work/before-rename.yaml"
render updated true second 1450 "$renamed_network"
up --no-deps app
guest sh -ec 'test ! -e /tmp/marker; echo migrated >/tmp/marker'
migrated_app=$(network_guest app "$renamed_network" 1450 migrated)
[ "$migrated_app" != "$network_app" ] || fail "Network rename reused app"
[ "$(network_guest peer "$network" 1450 network)" = "$network_peer" ] || fail "Migrating app changed peer"
[ "$(resource_identity network "$network" 1450)" = "$updated_network" ] || fail "Migrating app changed the old network"
migrated_network=$(resource_identity network "$renamed_network" 1450)

up --no-deps peer
compose exec -T peer sh -ec 'test ! -e /tmp/marker; echo migrated >/tmp/marker'
migrated_peer=$(network_guest peer "$renamed_network" 1450 migrated)
[ "$migrated_peer" != "$network_peer" ] || fail "Network rename reused peer"
[ "$(network_guest app "$renamed_network" 1450 migrated)" = "$migrated_app" ] || fail "Migrating peer changed app"
[ "$(resource_identity network "$renamed_network" 1450)" = "$migrated_network" ] || fail "Migrating peer changed the new network"
network_absent "$network" || fail "Could not verify removal of the old network after the last migration"

up
[ "$(resource_identity network "$renamed_network" 1450)" = "$migrated_network" ] || fail "Unchanged network was recreated"
[ "$(network_guest app "$renamed_network" 1450 migrated)" = "$migrated_app" ] || fail "Converged app changed on repeat up"
[ "$(network_guest peer "$renamed_network" 1450 migrated)" = "$migrated_peer" ] || fail "Converged peer changed on repeat up"
network_absent "$network" || fail "Could not verify the old network stayed absent"
[ "$(resource_identity volume "$disk" updated)" = "$updated_disk" ] || fail "Later reconciliation replaced the disk"
[ "$(guest cat /data/marker)" = fresh ] || fail "Later reconciliation lost disk data"
[ "$(binding_source)" = "$work/second" ] || fail "Later reconciliation changed the bind registration"
[ "$(guest cat /host/marker)" = second ] || fail "Later reconciliation changed the bind mount"
