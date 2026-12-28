#!/bin/sh
set -eu

binary=${1:-}
project="cc-proxy-$(uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]')"
created="$project-created-1"
attached="$project-attached"
detached="$project-detached"
selector=unix:///compose-proxy-smoke.invalid/docker.sock
ftp='http://fixture:proxy-canary@ftp.proxy.invalid:2121/a?x=y%20z'
selected_ftp='http://selected.proxy.invalid:2121'
work=$(mktemp -d)
started=

unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_COMPATIBILITY
unset COMPOSE_REMOVE_ORPHANS COMPOSE_IGNORE_ORPHANS COMPOSE_STATUS_STDOUT
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS DOCKER_TLS_VERIFY CONTAINER_DEFAULT_PLATFORM
unset HTTP_PROXY http_proxy HTTPS_PROXY https_proxy FTP_PROXY ftp_proxy ALL_PROXY all_proxy NO_PROXY no_proxy
export COMPOSE_DISABLE_ENV_FILE=1 DOCKER_CONFIG="$work/docker"

compose() {
    set -- --ansi never --progress quiet -p "$project" -f "$work/compose.yaml" "$@"
    if [ -n "$binary" ]; then set -- "$binary" "$@"; else set -- container compose "$@"; fi
    CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp" timeout -k 2s 45s "$@" </dev/null
}

native() { timeout -k 2s 10s container "$@" </dev/null; }

inventory() { native list --all --format json >"$work/inventory.json"; }

guests_absent() {
    jq -e --arg project "$project" --arg created "$created" --arg attached "$attached" \
        --arg detached "$detached" 'type == "array" and all(.[];
            .configuration.labels["com.docker.compose.project"] != $project and
            .id != $created and .id != $attached and .id != $detached)' "$work/inventory.json" >/dev/null
}

cleanup() {
    status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ -n "$started" ]; then
        compose down --remove-orphans --timeout 2 || status=1
        if ! inventory; then
            echo "Could not read cleanup inventory for $project" >&2
            status=1
        elif ! guests_absent; then
            for guest in "$created" "$attached" "$detached"; do
                if jq -e --arg project "$project" --arg guest "$guest" 'any(.[];
                    .id == $guest and .configuration.labels["com.docker.compose.project"] == $project)' \
                    "$work/inventory.json" >/dev/null; then
                    native delete --force "$guest" >/dev/null || status=1
                fi
            done
            if ! inventory || ! guests_absent; then
                echo "Could not verify cleanup for $project" >&2
                status=1
            fi
        fi
    fi
    rm -rf -- "$work" || status=1
    if [ "$status" -eq 0 ]; then
        echo 'Created and detached guest proxy defaults, attached output bytes, exit status, and cleanup passed.'
    fi
    exit "$status"
}

fail() { echo "$*" >&2; exit 1; }

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
umask 077
mkdir "$DOCKER_CONFIG" "$work/home" "$work/tmp"
cat >"$DOCKER_CONFIG/config.json" <<JSON
{"proxies":{
  "default":{"httpProxy":"http://default.proxy.invalid:8080","httpsProxy":"https://default.proxy.invalid:8443",
             "noProxy":".default.proxy.invalid","ftpProxy":"$ftp","allProxy":"socks5://default.proxy.invalid:1080"},
  "$selector":{"ftpProxy":"$selected_ftp"}
}}
JSON
printf 'https_proxy=https://env-file.proxy.invalid:8443\n' >"$work/probe.env"
cat >"$work/compose.yaml" <<'YAML'
services:
  created: &probe
    image: alpine:3.22
    pull_policy: never
    network_mode: none
    mem_limit: 256m
    env_file: probe.env
    environment: {HTTP_PROXY: 'http://service.proxy.invalid:8080', NO_PROXY: ''}
    command:
      - /bin/sh
      - -ec
      - |
        printf '%s\n' "$$HTTP_PROXY" "$${http_proxy-unset}" "$${HTTPS_PROXY-unset}" "$$https_proxy"
        printf '%s\n' "$${NO_PROXY-unset}" "$${no_proxy-unset}" "$${FTP_PROXY-unset}" "$${ftp_proxy-unset}"
        printf '%s\n' "$${ALL_PROXY-unset}" "$${all_proxy-unset}"
  attached: *probe
  detached: *probe
YAML

native image inspect alpine:3.22 >/dev/null 2>&1 || fail 'This smoke test requires the cached alpine:3.22 image.'
if ! inventory || ! guests_absent; then fail "Could not reserve unique guest names for $project"; fi
started=1

compose create created
(DOCKER_HOST=$selector compose start created)
compose wait created >"$work/created.wait"
native logs "$created" >"$work/created.out"
printf '%s\n' http://service.proxy.invalid:8080 http://default.proxy.invalid:8080 \
    https://default.proxy.invalid:8443 https://env-file.proxy.invalid:8443 \
    '' .default.proxy.invalid "$ftp" "$ftp" \
    socks5://default.proxy.invalid:1080 socks5://default.proxy.invalid:1080 |
    cmp -s - "$work/created.out" || fail 'Created guest proxy environment differs.'

result=0
compose run --no-deps -T --interactive=false --name "$attached" attached /bin/sh -ec '
    printf "\000\377%s\n" "${ftp_proxy-}"
    printf "\377\000%s\r" "${FTP_PROXY-}" >&2
    exit 47
' >"$work/attached.out" 2>"$work/attached.err" || result=$?
[ "$result" -eq 47 ] || fail "Attached guest exited with $result, expected 47."
printf '\000\377%s\n' "$ftp" | cmp -s - "$work/attached.out" || fail 'Attached guest stdout bytes differ.'
printf '\377\000%s\r' "$ftp" | cmp -s - "$work/attached.err" || fail 'Attached guest stderr bytes differ.'

id=$(DOCKER_HOST=$selector compose run --no-deps -d -T --interactive=false --name "$detached" \
    -e HTTP_PROXY=http://run.proxy.invalid:8080 detached)
[ "$id" = "$detached" ] || fail 'Detached run did not return the requested name.'
compose wait detached >"$work/detached.wait"
native logs "$detached" >"$work/detached.out"
printf '%s\n' http://run.proxy.invalid:8080 unset unset https://env-file.proxy.invalid:8443 \
    '' unset "$selected_ftp" "$selected_ftp" unset unset |
    cmp -s - "$work/detached.out" || fail 'Detached guest proxy environment differs.'
