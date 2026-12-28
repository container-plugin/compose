#!/bin/sh
set -eu

if [ "$#" -eq 0 ]; then set -- container compose; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
export LC_ALL=C NO_COLOR=1 COMPOSE_DISABLE_ENV_FILE=1
unset COMPOSE_FILE COMPOSE_ENV_FILES COMPOSE_PROFILES COMPOSE_PROJECT_NAME

commands() {
    awk '/^(Management )?Commands:/ { commands=1; next }
         /^[^ ]/ { commands=0 }
         commands && /^  [a-z]/ { print $1 }' "$1" | sort -u
}

options() {
    awk '/^      --[a-z]/ { print $1 }
         /^  -., --[a-z]/ { print $2; print $1, $2 }' "$1" | sort -u
}

synopsis() {
    awk '/^Usage: / { sub(/^Usage: +/, ""); showing=1 }
         /^Aliases:$/ { showing=1 }
         /^$/ { showing=0 }
         showing { sub(/^[[:space:]]*/, ""); gsub(/(docker|container) compose/, "compose"); print }' "$1"
}

docker compose version
docker compose --help >"$work/reference"
"$@" --help >"$work/plugin"
commands "$work/reference" >"$work/docker-commands"
commands "$work/plugin" >"$work/apple-commands"
test -s "$work/docker-commands" && test -s "$work/apple-commands" || {
    echo 'Could not read command names from help' >&2
    exit 1
}
comm -23 "$work/docker-commands" "$work/apple-commands" >"$work/missing"
if [ -s "$work/missing" ]; then
    echo 'Docker Compose commands missing from the plugin:' >&2
    cat "$work/missing" >&2
    exit 1
fi
comm -12 "$work/docker-commands" "$work/apple-commands" >"$work/shared"
check_options() {
    synopsis "$work/reference" >"$work/docker-usage"
    synopsis "$work/plugin" >"$work/plugin-usage"
    if [ ! -s "$work/docker-usage" ] || ! diff -u "$work/docker-usage" "$work/plugin-usage"; then
        echo "Usage or aliases differ for $1" >&2
        exit 1
    fi
    awk '/^  (-., |    )--[a-z]/ && !/--[a-zA-Z0-9-]+( <[^>]+>)?  +[^ ]/ {
        print "Missing help text for " $0
        failed = 1
    }
    END { exit failed }' "$work/plugin" >&2 || exit 1
    options "$work/reference" >"$work/expected"
    options "$work/plugin" >"$work/actual"
    if [ ! -s "$work/expected" ] || [ ! -s "$work/actual" ]; then
        echo "Could not read $1 options from help" >&2
        exit 1
    fi
    comm -23 "$work/expected" "$work/actual" >"$work/difference"
    if [ -s "$work/difference" ]; then
        echo "Missing $1 options" >&2
        cat "$work/difference" >&2
        exit 1
    fi
}
check_options global
count=0
while IFS= read -r command; do
    docker compose "$command" --help </dev/null >"$work/reference"
    "$@" "$command" --help </dev/null >"$work/plugin"
    check_options "$command"
    count=$((count + 1))
done <"$work/shared"
for subcommand in convert transformations 'transformations list' 'transformations ls' 'transformations create'; do
    case "$subcommand" in
        convert|transformations)
            docker compose bridge "$subcommand" --help >"$work/reference"
            "$@" bridge "$subcommand" --help >"$work/plugin"
            ;;
        *)
            docker compose bridge transformations "${subcommand#* }" --help >"$work/reference"
            "$@" bridge transformations "${subcommand#* }" --help >"$work/plugin"
            ;;
    esac
    check_options "bridge $subcommand"
done
echo "Usage and aliases matched for the root, shared commands and nested Bridge commands"
echo "Global flags and option names on $count shared commands matched"
