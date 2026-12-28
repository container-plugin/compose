#!/bin/sh
set -eu

apple=$(command -v container)
project="cc-commit-$(uuidgen | cut -c1-12 | tr '[:upper:]' '[:lower:]')"
work=$(mktemp -d)
worker="$project-worker-1"
inspector="$project-inspector"
image="$project:snapshot"
paused_image="$project:paused"
recovered_image="$project:recovered"
metadata_image="$project:metadata"
generated_image=
export COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME COMPOSE_REMOVE_ORPHANS

compose() { "$apple" compose -p "$project" -f "$work/compose.yaml" "$@"; }
cleanup() {
    status=$?
    rm -f "$work/reject-resume"
    if ! compose down --remove-orphans -t 1; then
        "$apple" delete --force "$worker" || :
        status=1
    fi
    if "$apple" inspect "$inspector" >/dev/null 2>&1; then
        "$apple" delete --force "$inspector" || status=1
    fi
    for tag in "$image" "$paused_image" "$recovered_image" "$metadata_image" "$generated_image"; do
        [ -n "$tag" ] || continue
        if "$apple" image inspect "$tag" >/dev/null 2>&1; then
            "$apple" image delete "$tag" || status=1
        fi
    done
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cat >"$work/compose.yaml" <<'YAML'
services:
  worker:
    image: alpine:3.22
    entrypoint: [sh, -ec]
    command: ['echo commit-snapshot > /message; exec tail -f /dev/null']
    expose: ["8001-8002/udp"]
    ports: ["127.0.0.1::8901"]
    stop_signal: SIGQUIT
    healthcheck:
      test: [CMD-SHELL, test -s /message]
      interval: 100ms
      timeout: 2s
      retries: 10
YAML

mkdir "$work/bin"
cat >"$work/bin/container" <<'SH'
#!/bin/sh
set -eu
if [ "$*" = "kill --signal CONT -- $COMPOSE_COMMIT_SMOKE_WORKER" ] &&
    [ -f "$COMPOSE_COMMIT_SMOKE_DIR/reject-resume" ]; then
    exit 37
fi
exec "$COMPOSE_COMMIT_SMOKE_APPLE" "$@"
SH
chmod +x "$work/bin/container"

verify_image() {
    message=$("$apple" run --name "$inspector" --rm --network none --entrypoint cat "$1" /message)
    test "$message" = commit-snapshot
}

blob() {
    tar -xOf "$work/metadata.tar" "blobs/sha256/${1#sha256:}"
}

saved_config() {
    manifest=$("$apple" image inspect "$1" | jq -er '.[0].variants[0].digest')
    "$apple" image save --output "$work/metadata.tar" "$1" >/dev/null
    config=$(blob "$manifest" | jq -er '.config.digest')
    blob "$config"
    rm "$work/metadata.tar"
}

compose up --wait --wait-timeout 30
sed -e 's/entrypoint: .*/entrypoint: [sh]/' -e 's/retries: 10/retries: 99/' \
    -e 's/SIGQUIT/SIGUSR1/' -e 's/8001-8002/9000-9001/' "$work/compose.yaml" > "$work/edited"
mv "$work/edited" "$work/compose.yaml"
compose --progress json commit worker "$image" >"$work/commit.out" 2>"$work/commit.jsonl"
test ! -s "$work/commit.out"
digest=$("$apple" image inspect "$image" | jq -er '.[0].variants[0].digest')
jq -es --arg id "$worker" --arg digest "$digest" '
    . == [
        {"id":$id,"status":"Working","text":"Committing"},
        {"id":$id,"status":"Done","text":("Committed as " + $digest)}
    ]
' "$work/commit.jsonl" >/dev/null
saved_config "$image" | jq -e '
    .config |
    .Entrypoint == ["sh","-ec"] and
    .Cmd == ["echo commit-snapshot > /message; exec tail -f /dev/null"] and
    .StopSignal == "SIGQUIT" and
    .ExposedPorts == {"8001/udp":{},"8002/udp":{},"8901/tcp":{}} and
    .Healthcheck == {"Test":["CMD-SHELL","test -s /message"],"Interval":100000000,
        "Timeout":2000000000,"Retries":10} and
    all(.Env[]; startswith("HOSTNAME=") | not) and
    (.Labels | has("com.docker.compose.apple.generated-hostname") | not)
' >/dev/null
test -z "$(compose ps --status paused -q)"
test "$(compose exec -T worker cat /message)" = commit-snapshot
verify_image "$image"

generated_image=$(compose commit worker)
case "$generated_image" in
    */container-compose/commit:*) verify_image "$generated_image" ;;
    *) echo "Unexpected generated tag $generated_image" >&2; generated_image=; exit 1 ;;
esac

compose commit --author 'Compose Tests' -m 'snapshot with changes' \
    -c 'ENV SNAPSHOT="new value"' -c "LABEL snapshot=changed copy=\$SNAPSHOT" -c 'WORKDIR /tmp' \
    -c 'EXPOSE 8931-8932/udp' -c "ONBUILD RUN echo \$SNAPSHOT" \
    -c 'HEALTHCHECK --interval=2s CMD test -s /message' \
    -c 'ENTRYPOINT ["sh","-ec"]' -c 'CMD ["printenv SNAPSHOT; pwd; cat /message"]' \
    worker "$metadata_image"
"$apple" image inspect "$metadata_image" | jq -e '
    .[0].variants[0].config |
    .author == "Compose Tests" and .history[-1].comment == "snapshot with changes" and
    .config.Labels.snapshot == "changed" and .config.Labels.copy == "new value" and
    .config.WorkingDir == "/tmp"
' >/dev/null
saved_config "$metadata_image" | jq -e '
    .config |
    .Healthcheck == {"Test":["CMD-SHELL","test -s /message"],"Interval":2000000000,
        "Timeout":2000000000,"Retries":10} and
    .OnBuild == ["RUN echo $SNAPSHOT"] and
    (.ExposedPorts | has("8001/udp") and has("8901/tcp") and has("8931/udp") and has("8932/udp"))
' >/dev/null
test "$("$apple" run --rm --name "$inspector" --network none "$metadata_image")" = \
    "$(printf 'new value\n/tmp\ncommit-snapshot')"
compose exec -T worker sh -ec 'test -z "${SNAPSHOT:-}" && test "$PWD" = /'

compose pause worker
compose --progress quiet commit worker "$paused_image" >"$work/paused.out" 2>"$work/paused.err"
test ! -s "$work/paused.out"
test ! -s "$work/paused.err"
test "$(compose ps --status paused -q)" = "$worker"
compose unpause worker
verify_image "$paused_image"

if compose commit worker "$project:::invalid"; then
    echo 'Commit accepted an invalid image reference' >&2
    exit 1
fi
test -z "$(compose ps --status paused -q)"
compose exec -T worker true

touch "$work/reject-resume"
status=0
COMPOSE_COMMIT_SMOKE_APPLE="$apple" COMPOSE_COMMIT_SMOKE_DIR="$work" COMPOSE_COMMIT_SMOKE_WORKER="$worker" \
    PATH="$work/bin:$PATH" compose commit worker "$recovered_image" 2>"$work/resume.log" || status=$?
test "$status" = 37
grep -q 'unpause worker' "$work/resume.log"
test "$(compose ps --status paused -q)" = "$worker"
rm "$work/reject-resume"
compose unpause worker
test -z "$(compose ps --status paused -q)"
compose exec -T worker true
verify_image "$recovered_image"

echo "Native commit, pause preservation and resume recovery passed for $project"
