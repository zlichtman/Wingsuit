#!/bin/zsh
# Runs every check with `swift test`. The build goes to this copy's own folder outside iCloud,
# the one Scripts/build-app.sh uses, never to .build inside the project. Any arguments go to
# `swift test`, for example `--filter Control`.
#
#   Scripts/test.sh
#   WINGSUIT_BUILD=<folder> Scripts/test.sh                        build somewhere else
set -euo pipefail

ROOT="${0:A:h:h}"
# The copy's folder name and a hash of its full path, as in Scripts/build-app.sh.
COPY="$(basename "$ROOT")-$(print -rn -- "$ROOT" | shasum | cut -c1-8)"
BUILD="${WINGSUIT_BUILD:-$HOME/Library/Developer/Wingsuit/builds/$COPY}"

exec swift test --package-path "$ROOT" --scratch-path "$BUILD" "$@"
