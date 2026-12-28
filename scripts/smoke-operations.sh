#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project="cc-ops-$(uuidgen | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS
file=Tests/Fixtures/Smoke/operations.yaml
work=$(mktemp -d)
compose() { container compose -f "$file" -p "$project" "$@"; }
cleanup() {
    compose --profile '*' down -v --remove-orphans -t 2
    rm -rf "$work"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM
compose up -d --scale app=2
container inspect "$project-app-1" | jq -e '.[0].configuration.labels["com.docker.compose.depends_on"] == ""' >/dev/null
(
    export DOCKER_CONFIG="$work/docker"
    mkdir "$DOCKER_CONFIG"
    printf '%s\n' '{"psFormat":"ps {{.Name}}","statsFormat":"stats {{.Name}}"}' >"$DOCKER_CONFIG/config.json"
    compose ps app >"$work/ps"
    compose stats --no-stream app >"$work/stats"
    for command in ps stats; do
        printf '%s %s-app-1\n%s %s-app-2\n' "$command" "$project" "$command" "$project" >"$work/expected"
        sort "$work/$command" | cmp - "$work/expected"
    done
    compose stats --no-stream --format '{{.Name}}' app >"$work/stats"
    printf '%s-app-1\n%s-app-2\n' "$project" "$project" >"$work/expected"
    sort "$work/stats" | cmp - "$work/expected"
    compose ps --format json app >"$work/ps"
    jq -se --arg first "$project-app-1" --arg second "$project-app-2" '
        (map(.Name) | sort) == [$first, $second] and all(.[]; .Service == "app")
    ' "$work/ps" >/dev/null
    echo "Native ps and stats honored Docker CLI format preferences for $project"
)
compose stats --aggregate --no-stream --format json | jq -e --arg project "$project" \
    '.Project == $project and .Containers == 2 and .PIDs > 0' >/dev/null
container compose stats --all-projects --no-stream --format json | jq -se --arg project "$project" \
    'map(select(.Project == $project)) | length == 2' >/dev/null
compose top | grep -F 'tail -f /dev/null'
compose images --format json | jq -e 'length == 2 and all(.[]; .Repository == "alpine")' >/dev/null
compose cp --index 2 "$file" app:/tmp/fixture.yaml
compose cp --index 2 app:/tmp/fixture.yaml "$work/copy.yaml"
cmp "$file" "$work/copy.yaml"

live="$project-live"
done_id="$project-done"
compose run -T --name "$done_id" app true
compose --profile jobs run -d -T --no-deps --name "$live" app
container inspect "$live" | jq -e '.[0].configuration.labels["com.docker.compose.depends_on"] == ""' >/dev/null
compose events --since 1h --until "$(date +%s)" --json app >"$work/history"
jq -se --arg project "$project" '
    (map(.action) | sort) == ["create", "create", "start", "start"] and
    (map(.id) | unique) == [($project + "-app-1"), ($project + "-app-2")] and
    all(.[]; .service == "app" and .type == "container" and .attributes.name == .id)
' "$work/history" >/dev/null
compose up -d --scale app=2 --remove-orphans
container inspect "$live" | jq -e '.[0].status.state == "running"' >/dev/null
container list --all --format json | jq -e --arg name "$done_id" \
    'all(.[]; .id != $name)' >/dev/null
compose stop -t 2 app
compose run -T --rm --use-aliases app true
compose down --timeout 2
container inspect "$live" | jq -e '.[0].status.state == "running"' >/dev/null
compose down --remove-orphans -t 2
container list --all --format json | jq -e --arg name "$live" 'all(.[]; .id != $name)' >/dev/null

compose up --no-start --no-deps app task
container inspect "$project-app-1" | jq -e '.[0].configuration.labels["com.docker.compose.depends_on"] == "task:service_started:true"' >/dev/null
compose --profile jobs down --timeout 2

result=0
compose up --exit-code-from task task || result=$?
[ "$result" = 33 ]
compose ps -a --format json task | jq -e '.State == "exited" and .ExitCode == 33' >/dev/null
result=0
compose wait task || result=$?
[ "$result" = 33 ]
cleanup
trap - EXIT HUP INT TERM
echo "Native operations and one-off cleanup passed for $project"
