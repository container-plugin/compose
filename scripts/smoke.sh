#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
case "${1-}" in
    ''|--forwarding|--direct) ;;
    *) echo "Usage: $0 [--forwarding|--direct]" >&2; exit 2 ;;
esac
project="cc-test-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
export COMPOSE_DISABLE_ENV_FILE=1 WEB_PORT=0 GREETING=initial
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

compose() {
    container compose -p "$project" -f examples/quickstart/compose.yaml \
        -f Tests/Fixtures/Smoke/override.yaml "$@"
}

cleanup() {
    compose --profile '*' down --remove-orphans -v --timeout 2
}

fail() {
    echo "$*" >&2
    exit 1
}

assert_empty() {
    for kind in container network volume; do
        if [ "$kind" = container ]; then
            data=$(container list --all --format json)
        else
            data=$(container "$kind" list --format json)
        fi
        printf '%s\n' "$data" | jq -e --arg project "$project" \
            'all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null \
            || fail "Unexpected $kind resources in project $project"
    done
}

created() {
    container inspect "$project-$1-1" | jq -er '.[0].configuration.creationDate'
}

check_status() {
    expected=$1
    shift
    actual=0
    compose "$@" || actual=$?
    [ "$actual" = "$expected" ] || fail "Expected exit $expected for $*, got $actual"
}

container compose version
compose config -q
assert_empty
trap 'cleanup || echo "Cleanup failed for $project" >&2' EXIT
trap 'exit 1' HUP INT TERM
compose --dry-run up -d
assert_empty
if diagnostic=$(compose up -d web writer 2>&1); then fail "Concurrent volume writers were accepted"; fi
case "$diagnostic" in
    *"site"*"write access"*) ;;
    *) fail "Expected a volume conflict, got $diagnostic" ;;
esac
assert_empty

compose up --wait --wait-timeout 45
web=$(created web)
client=$(created client)
endpoint=$(compose port web 8080)
case "$endpoint" in 127.0.0.1:*) ;; *) fail "Expected a loopback port, got $endpoint" ;; esac
address=$(container inspect "$project-web-1" | jq -er '.[0].status.networks[0].ipv4Address | split("/")[0]')
container inspect "$project-web-1" | jq -e --arg endpoint "$endpoint" \
    '.[0].configuration.publishedPorts[] | select(.containerPort == 8080 and .proto == "tcp") |
     (.hostAddress + ":" + (.hostPort|tostring)) == $endpoint and .hostPort > 0' >/dev/null
probe_http() {
    if body=$(curl --noproxy '*' -fsS --max-time 10 "http://$1/"); then
        [ "$body" = initial ] || fail "Unexpected response from $1"
        echo "HTTP passed at $1"
        return 0
    fi
    echo "Host could not reach $1" >&2
    return 1
}
direct=0
forwarded=0
probe_http "$address:8080" && direct=1
probe_http "$endpoint" && forwarded=1
[ "${1-}" != --forwarding ] || [ "$forwarded" = 1 ] || fail "Loopback forwarding failed at $endpoint"
[ "${1-}" != --direct ] || [ "$direct" = 1 ] || fail "Direct guest HTTP failed at $address"
[ "$direct" = 1 ] || [ "$forwarded" = 1 ] || fail "Both host routes failed. Check container system logs."
[ "$(compose exec -T client wget -qO- "http://$address:8080/")" = initial ]
[ "$(compose exec -T client wget -qO- http://origin:8080/)" = initial ]
compose exec -T client getent hosts documentation.test | grep -F '192.0.2.20'
compose exec -T web sh -ec 'echo persisted > /www/state'
compose logs --no-log-prefix web | grep -F 'Serving on port 8080'
compose ps --format json | jq -se \
    '(map(.Service) | sort == ["client","web"]) and any(.[]; .Service == "web" and .Health == "healthy")' >/dev/null
[ "$(compose ps --format '{{.Service}} health={{.Health}} exit={{.ExitCode}}' web)" = 'web health=healthy exit=0' ]
[ "$(compose ps --format '{{.Label "com.docker.compose.project"}}' web)" = "$project" ]
[ "$(compose volumes --format '{{.Name}}')" = "$project"_site ]
compose ps --format '{{json .Publishers}}' web | jq -e 'any(.[]; .TargetPort == 8080)' >/dev/null
compose up -d
[ "$(created web)" = "$web" ] && [ "$(created client)" = "$client" ] || fail "Unchanged services were recreated"
[ "$(compose port web 8080)" = "$endpoint" ]
export GREETING=replaced
compose up --wait --wait-timeout 45
[ "$(created web)" != "$web" ] && [ "$(created client)" = "$client" ] || fail "Expected only web to be recreated"
[ "$(compose exec -T client wget -qO- http://web:8080/)" = replaced ]
[ "$(compose exec -T web cat /www/state)" = persisted ]
check_status 23 exec -T client sh -c 'exit 23'
check_status 17 run --rm -T --no-deps client sh -c 'exit 17'

compose up -d isolated
if compose exec -T isolated grep -qw origin /etc/hosts; then fail "Alias crossed a network boundary"; fi
compose --profile isolation down isolated --timeout 2
compose scale --no-deps client=2
[ "$(compose exec -T --index 2 client wget -qO- http://origin:8080/)" = replaced ]
compose scale --no-deps client=1
compose stop --timeout 2
[ -z "$(compose ps -q)" ]
compose start --wait --wait-timeout 45
[ "$(compose exec -T client wget -qO- http://origin:8080/)" = replaced ]
compose down --timeout 2
container volume inspect "${project}_site" | jq -e --arg volume "${project}_site" '.[0].id == $volume' >/dev/null
compose up --wait --wait-timeout 45 web
[ "$(compose exec -T web cat /www/state)" = persisted ]
cleanup
cleanup
assert_empty
trap - EXIT HUP INT TERM
echo "Native smoke test passed for $project"
