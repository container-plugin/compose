#!/bin/sh
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
exec "${SWIFT:-swift}" run --quiet --package-path "$script_dir/.." compose-compare "$@"
