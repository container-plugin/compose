#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-init-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
export COMPOSE_DISABLE_ENV_FILE=1
unset VALUE
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
compose() {
    container compose -p "$project" -f Tests/Fixtures/Smoke/init.yaml "$@"
}

trap 'compose down --remove-orphans -v -t 2' EXIT
trap 'exit 1' HUP INT TERM
compose config -q
compose create
result=0
diagnostic=$(compose --progress plain start 2>&1) || result=$?
printf '%s\n' "$diagnostic"
[ "$result" = 28 ]
case "$diagnostic" in
    *'services.app.pre_start[1] launcher exited with status 28 (runner cc-init-'*'setup needs a retry'*) ;;
    *) exit 1 ;;
esac
case "$diagnostic" in *'unrelated setup output'*) exit 1 ;; esac
[ -z "$(compose ps -q)" ]
compose up -d
compose exec -T app sh -ec 'test -e /sys/class/net/eth0; test ! -e /sys/class/net/eth1'
[ "$(compose exec -T app printenv INHERITED)" = "\$VALUE" ]
[ "$(compose exec -T app cat /settings)" = service ]
[ "$(compose exec -T app cat /run/secrets/token)" = setup ]
[ "$(compose exec -T app cat /scratch/seen)" = good ]
compose config --resolve-image-digests --format json | jq -e '
    (.services.app.image | contains("@sha256:")) and
    (.services.app.pre_start[1].image | startswith("docker.io/library/busybox:1.37.0@sha256:"))
' >/dev/null
compose up -d
compose stop -t 2
compose start
[ "$(compose exec -T app cat /www/messages)" = good ]
compose up --force-recreate -d -t 2
[ "$(compose exec -T app cat /scratch/seen)" = "$(printf 'good\ngood')" ]
compose down --remove-orphans -v -t 2
trap - EXIT HUP INT TERM
echo "Native init steps passed for $project"
