#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-jobs-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
work=$(mktemp -d)
export COMPOSE_DISABLE_ENV_FILE=1 JOB_MESSAGE="$project"
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
registered() { container compose -p "$project" "$@"; }
compose() { registered -f "$work/compose.yaml" "$@"; }
fail() { echo "$*" >&2; exit 1; }
cleanup() {
    timeout -k 1s 20s container compose -p "$project" -f "$work/compose.yaml" down -v -t 2 ||
        timeout -k 1s 20s container compose -p "$project" down -v -t 2 ||
        echo "Cleanup failed for $project" >&2
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/output"
cp Tests/Fixtures/Smoke/jobs.yaml "$work/compose.yaml"
printf 'EXPECTED=%s\n' "$JOB_MESSAGE" >"$work/job.env"
if compose run --rm -T success 2>"$work/denied"; then
    echo 'A scheduled-only job accepted a manual trigger' >&2
    exit 1
fi
grep -q 'manual: false' "$work/denied"
compose --dry-run up -d
compose create
compose up -d
rm "$work/job.env"
if ! swift scripts/wait-for-job-output.swift "$work/output" listening failure-running failure-disabled-running; then
    compose ps -a
    fail "Expected the scheduled listener and both logging jobs to start for $project"
fi
endpoint=$(registered port success 8080) || fail "Missing published TCP port for $project"
case "$endpoint" in
    127.0.0.1:*) port=${endpoint#127.0.0.1:} ;;
    *) fail "Expected an IPv4 loopback port, got $endpoint" ;;
esac
case "$port" in
    ''|0|*[!0-9]*) fail "Expected a nonzero host port, got $endpoint" ;;
esac
id=$(registered ps -a -q success)
started_at() {
    timeout -k 1s 5s container inspect "$id" | jq -er '.[0].status.startedDate | fromdateiso8601'
}
started=$(started_at) || fail "Could not identify the scheduled guest for $project"
next_fire=$(( (started / 60 + 1) * 60 ))
health_deadline=$(( started + 25 < next_fire ? started + 25 : next_fire ))
await_health() {
    while remaining=$(( health_deadline - $(date +%s) )) && [ "$remaining" -gt 0 ]; do
        if timeout -k 1s "$remaining"s container compose -p "$project" ps -a --format json success \
            >"$work/ps-health" && jq -ces --arg id "$id" --arg health "$1" '
                select(length == 1) | .[0] |
                select(.Name == $id and .State == "running" and .Health == $health) |
                {Name, State, Health}
            ' "$work/ps-health"; then
            return
        fi
    done
    cat "$work/ps-health" >&2
    fail "Expected scheduled guest $id to report $1"
}
: >"$work/ps-health"
await_health unhealthy
registered exec -T success touch /tmp/healthy
await_health healthy
[ "$started" = "$(started_at)" ] || fail "Scheduled guest $id changed during health checks"
body=$(curl -q --noproxy '*' -fsS --connect-timeout 2 --max-time 4 \
    --retry 3 --retry-connrefused --retry-delay 1 "http://$endpoint/") ||
    fail "Could not reach the scheduled guest at $endpoint"
[ "$body" = "$JOB_MESSAGE" ] || fail "Unexpected scheduled guest response at $endpoint"
registered exec -T success busybox timeout 5 sh -ec 'printf "%s\n" "$1" >/tmp/release' sh "$JOB_MESSAGE"
check_job_logs() {
    state=$1
    {
        printf '%s\n' 'job-log failure running stderr' 'job-log failure running stdout'
        if [ "$state" = exited ]; then
            printf '%s\n' 'job-log failure exiting stderr' 'job-log failure exiting stdout'
        fi
    } | LC_ALL=C sort >"$work/job-logs.expected"
    log_deadline=$(( $(date +%s) + 15 ))
    [ "$log_deadline" -le "$next_fire" ] || log_deadline=$next_fire
    while remaining=$(( log_deadline - $(date +%s) )) && [ "$remaining" -gt 0 ]; do
        if timeout -k 1s "${remaining}s" container compose -p "$project" ps -a --format json >"$work/job-ps" &&
            disabled_id=$(jq -ers --arg state "$state" '
                select($state == "running" or (map(.Service) | sort) == ["failure", "failure-disabled", "peer"])
                | map(select(.Service == "failure" or .Service == "failure-disabled"))
                | select((map(.Service) | sort) == ["failure", "failure-disabled"])
                | select(all(.[]; .State == $state and ($state == "running" or .ExitCode == 19)))
                | .[] | select(.Service == "failure-disabled") | .Name
            ' "$work/job-ps") &&
            remaining=$(( log_deadline - $(date +%s) )) &&
            [ "$remaining" -gt 0 ] &&
            timeout -k 1s "${remaining}s" container compose -p "$project" --progress plain \
                logs --no-log-prefix failure failure-disabled >"$work/job-logs" 2>"$work/job-logs.err" &&
            LC_ALL=C sort "$work/job-logs" | cmp -s - "$work/job-logs.expected" &&
            grep -Fq "Can't retrieve logs for $disabled_id: configured logging driver does not support reading" \
                "$work/job-logs.err" &&
            ! grep -Fq 'job-log ' "$work/job-logs.err" &&
            [ "$(date +%s)" -lt "$log_deadline" ]; then
            return
        fi
    done
    cat "$work/job-ps" "$work/job-logs" "$work/job-logs.err" >&2
    fail "Expected local logs and suppressed none logs for $state scheduled jobs in $project"
}
for capture in job-ps job-logs job-logs.err; do
    : >"$work/$capture"
done
check_job_logs running
for service in failure failure-disabled; do
    timeout -k 1s 8s container compose -p "$project" exec -T "$service" \
        busybox timeout 5 sh -ec 'printf "release\n" >/tmp/log-release'
done
check_job_logs exited
[ "$(cat "$work/output/success")" = success ]
[ "$(cat "$work/output/failure")" = failed ]
[ "$(cat "$work/output/failure-disabled")" = failed ]
echo "Scheduled jobs with local logging retained both streams. Jobs with logging disabled exposed neither."
python3 - "$port" <<'PYTHON' || fail "Could not reuse $endpoint after the scheduled job exited"
import socket
import sys

with socket.create_server(("127.0.0.1", int(sys.argv[1])), family=socket.AF_INET):
    pass
PYTHON
[ "$(date +%s)" -lt "$next_fire" ] || fail "Did not verify port release before the next scheduled fire"
echo "Scheduled guest returned its token at $endpoint and released the port"
compose down -v -t 2
registered down -v
container list --all --format json | jq -e --arg project "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null

cat >"$work/output/check-stdio.sh" <<'GUEST'
mode=$1
report() {
    printf '%s\n' "$1" >"/output/$mode.tmp"
    mv "/output/$mode.tmp" "/output/$mode"
}
case "$mode" in
    pipe-*)
        test ! -t 0 && test -p "/proc/$$/fd/1" && test -p "/proc/$$/fd/2" ||
            { report 'expected pipes'; exit 1; }
        ;;
    tty-*)
        test -t 0 && test -t 1 && test -t 2 ||
            { report 'expected a terminal on all three descriptors'; exit 1; }
        ;;
esac
if [ "$mode" = tty-closed ]; then
    report tty
    exit 0
fi
if [ "$mode" = pipe-open ] && ! test -p "/proc/$$/fd/0"; then
    report 'expected an input pipe'
    exit 1
fi
test -e "/proc/$$/fd/0" || { report 'missing stdin'; exit 1; }
status=0
busybox timeout 4 cat >/tmp/stdin || status=$?
test ! -s /tmp/stdin || { report 'unexpected input'; exit 1; }
case "$status" in
    0) result=eof ;;
    143) result=blocked ;;
    *) report "read failed with status $status"; exit 1 ;;
esac
report "$result"
case "$mode:$result" in
    pipe-eof:eof|pipe-open:blocked|tty-open:blocked) ;;
    *) exit 1 ;;
esac

if [ "$mode" = tty-open ]; then
    busybox timeout 40 cat >/tmp/stdin || :
    : >/output/tty-open-read-ended
    exit 1
fi
GUEST

cat >"$work/compose.yaml" <<'COMPOSE'
x-stdio: &stdio
  image: busybox:1.37.0
  network_mode: none
  volumes: [./output:/output]
  triggers: {manual: true}
jobs:
  pipe-eof:
    <<: *stdio
    tty: false
    stdin_open: false
    command: [sh, -ec, '. /output/check-stdio.sh', sh, pipe-eof]
  tty-closed:
    <<: *stdio
    tty: true
    stdin_open: false
    depends_on:
      pipe-eof: {condition: service_completed_successfully}
    command: [sh, -ec, '. /output/check-stdio.sh', sh, tty-closed]
  pipe-open:
    <<: *stdio
    tty: false
    stdin_open: true
    depends_on:
      tty-closed: {condition: service_completed_successfully}
    command: [sh, -ec, '. /output/check-stdio.sh', sh, pipe-open]
  tty-open:
    <<: *stdio
    tty: true
    stdin_open: true
    depends_on:
      pipe-open: {condition: service_completed_successfully}
    command: [sh, -ec, '. /output/check-stdio.sh', sh, tty-open]
    triggers:
      manual: false
      schedule:
        - cron: "* * * * *"
          timezone: UTC
          missed_fires: skip
          concurrency: forbid
COMPOSE

timeout -k 1s 30s container compose -p "$project" -f "$work/compose.yaml" up -d
for check in pipe-eof:eof tty-closed:tty pipe-open:blocked tty-open:blocked; do
    name=${check%:*}
    expected=${check#*:}
    if ! timeout -k 1s 90s swift scripts/wait-for-job-output.swift "$work/output" "$name"; then
        timeout -k 1s 5s container compose -p "$project" ps -a || :
        fail "Scheduled guest $name did not report its stream behavior"
    fi
    actual=$(cat "$work/output/$name")
    [ "$actual" = "$expected" ] || fail "Scheduled guest $name reported '$actual', expected '$expected'"
done
timeout -k 1s 5s container compose -p "$project" ps -a --format json |
    jq -es 'length == 1 and .[0].Service == "tty-open" and .[0].State == "running"' >/dev/null ||
    fail "Expected only the scheduled TTY guest to be running before cancellation"
[ ! -e "$work/output/tty-open-read-ended" ] || fail "Scheduled TTY read ended before cancellation"
timeout -k 1s 20s container compose -p "$project" -f "$work/compose.yaml" down -v -t 2
[ ! -e "$work/output/tty-open-read-ended" ] || fail "Scheduled TTY read ended during cancellation"
timeout -k 1s 5s container list --all --format json | jq -e --arg project "$project" \
    'all(.[]; .configuration.labels["com.docker.compose.project"] != $project)' >/dev/null ||
    fail "Scheduled stream guests remained after down for $project"
echo "Scheduled guests reported EOF or blocked reads with pipes or a TTY"
trap - EXIT HUP INT TERM
rm -rf "$work"
echo "Native scheduled jobs passed for $project"
