#!/bin/sh
set -eu

id="cc-apple-$(uuidgen | tr '[:upper:]' '[:lower:]')"
network="$id-network"
web="$id-web"
ipv6="$id-ipv6"
registry="$id-registry"
label="$id-label"
share="$id-share"
work=$(mktemp -d)
tag=
unset CONTAINER_DEFAULT_PLATFORM

cleanup() {
    status=$?
    if [ -n "$tag" ] && container image inspect "$tag" >/dev/null 2>&1; then
        container image delete "$tag" || status=1
    fi
    for name in "$web" "$ipv6" "$label" "$registry" "$share"; do
        if container inspect "$name" >/dev/null 2>&1; then
            container delete --force "$name" || status=1
        fi
    done
    if container network inspect "$network" >/dev/null 2>&1; then
        container network delete "$network" || status=1
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

free_port() {
    python3 - "$1" <<'PY'
import socket
import sys

host = sys.argv[1]
with socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET) as probe:
    probe.bind((host, 0))
    print(probe.getsockname()[1])
PY
}

guest_ip() {
    container inspect "$1" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]'
}

http() {
    curl -g --noproxy '*' --max-time 5 -fsS "http://$1"
}

probe() {
    if body=$(http "$2/") && [ "$body" = "$id" ]; then
        echo "$1 returned the guest's test value"
    else
        echo "$1 failed to return the guest's test value" >&2
        return 1
    fi
}

start_server() {
    container run -d --name "$1" --network "$network" -p "$2:8080" -m 256M \
        busybox:1.37.0 sh -ec 'echo "$1" >/tmp/index.html; exec busybox httpd -f -h /tmp -p 8080' sh "$id" || return 1
    [ "$(container exec "$1" wget -qO- http://127.0.0.1:8080/)" = "$id" ]
}

arm_digest() {
    container image inspect "$1" | jq -er '
        .[0].variants[] | select(.platform.os == "linux" and .platform.architecture == "arm64") | .digest'
}

container system version
digest=$(arm_digest alpine:3.22)
container image inspect busybox:1.37.0 >/dev/null
container image inspect registry:3 >/dev/null
container network create "$network"
endpoint="127.0.0.1:$(free_port 127.0.0.1)"
start_server "$web" "$endpoint"
address=$(guest_ip "$web")
reachable=0
probe 'IPv4 loopback' "$endpoint" && reachable=1
probe 'Direct guest IPv4' "$address:8080" && reachable=1
probe 'IPv4 loopback after the direct request' "$endpoint" && reachable=1
echo "Guest IPv6 addresses"
container exec "$web" ip -6 addr show
if port=$(free_port ::1) && start_server "$ipv6" "[::1]:$port"; then
    probe 'IPv6 loopback' "[::1]:$port" || :
else
    echo 'Could not start an IPv6 loopback forwarder' >&2
fi
if container create --name "$label" --network none -l probe=left=right alpine:3.22 true; then
    container inspect "$label" | jq -e '.[0].configuration.labels.probe == "left=right"'
    echo 'Apple retained the embedded equals sign in the label'
else
    echo 'Apple rejected a label with an embedded equals sign' >&2
fi

echo one >"$work/token"
container run -d --name "$share" --network none -m 256M \
    --volume "$work/token:/token:ro" alpine:3.22 tail -f /dev/null
test "$(container exec "$share" cat /token)" = one
echo second-value >"$work/token"
first=$(container exec "$share" cat /token)
size=$(container exec "$share" stat -c %s /token)
latest=$(container exec "$share" cat /token)
printf 'File bind grew to 13 bytes. First read [%s], stat %s, next read [%s]\n' "$first" "$size" "$latest"
if [ "$first" != second-value ]; then
    echo "The first guest read did not see the complete host update" >&2
fi
test "$size" = 13 && test "$latest" = second-value || {
    echo "The guest still saw stale file contents after stat" >&2
    exit 1
}

host="127.0.0.1:$(free_port 127.0.0.1)"
container run -d --name "$registry" --network "$network" -p "$host:5000" registry:3
if ! http "$host/v2/" >/dev/null; then
    host="$(guest_ip "$registry"):5000"
    http "$host/v2/" >/dev/null
fi
tag="$host/$id:probe"
container image tag alpine:3.22 "$tag"
container image push --scheme http --platform linux/arm64 "$tag"
container image delete "$tag"
if container image inspect "$tag" >/dev/null 2>&1; then exit 1; fi
container image pull --scheme http --platform linux/arm64 "$tag"
[ "$(arm_digest "$tag")" = "$digest" ]
echo "Apple pushed and pulled the same arm64 manifest through $host"
[ "$reachable" = 1 ]
