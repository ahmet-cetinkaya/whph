#!/bin/sh
# Link the repo's commit-msg hook into this clone's hooks directory. Existing hooks stay.
set -eu
root=$(git rev-parse --show-toplevel)
hook=$(git rev-parse --git-path hooks)/commit-msg
if [ "$hook" -ef "$root/.githooks/commit-msg" ]; then
  echo "core.hooksPath already points at .githooks; nothing to install"
  exit 0
fi
mkdir -p "$(dirname "$hook")"
ln -sf "$root/.githooks/commit-msg" "$hook"
echo "installed $hook"
