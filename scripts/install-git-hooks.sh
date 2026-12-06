#!/bin/sh
# Link the repo's commit-msg hook into this clone's hooks directory. Existing hooks stay.
set -eu
root=$(git rev-parse --show-toplevel)
hook=$(git rev-parse --git-path hooks)/commit-msg
mkdir -p "$(dirname "$hook")"
ln -sf "$root/.githooks/commit-msg" "$hook"
echo "installed $hook"
