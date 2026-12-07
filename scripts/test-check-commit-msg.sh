#!/bin/sh
# Tests for check-commit-msg.sh: commit ranges in a scratch repo, unresolved bases, banned
# identifiers and common words that must stay allowed. Run: sh scripts/test-check-commit-msg.sh
set -eu
export LC_ALL=C.UTF-8

check="$(cd "$(dirname "$0")" && pwd)/check-commit-msg.sh"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

# Hermetic git: no user or system config, fixed identity.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

failed=0

expect() { # $1 expected exit code, $2 description, rest: check-commit-msg.sh arguments
  expected=$1 description=$2
  shift 2
  if sh "$check" "$@" > "$scratch/out" 2>&1; then actual=0; else actual=$?; fi
  if [ "$actual" -eq "$expected" ]; then
    echo "ok   $description"
  else
    echo "FAIL $description: expected exit $expected, got $actual"
    sed 's/^/     /' "$scratch/out"
    failed=$((failed + 1))
  fi
}

expect_text() { # $1 expected exit code, $2 message text
  printf '%s\n' "$2" > "$scratch/message"
  expect "$1" "text: $2" "$scratch/message"
}

commit() { # $1 message; commit-tree runs no hooks, so the scratch repo needs none
  tree=$(git -C "$scratch/repo" write-tree)
  parent=$(git -C "$scratch/repo" rev-parse --verify --quiet HEAD) || true
  sha=$(printf '%s\n' "$1" | git -C "$scratch/repo" commit-tree "$tree" ${parent:+-p "$parent"})
  git -C "$scratch/repo" update-ref HEAD "$sha"
}

git init -q "$scratch/repo"
commit "chore: initial commit"
base=$(git -C "$scratch/repo" rev-parse HEAD)
commit "feat: add a clean change"
clean_head=$(git -C "$scratch/repo" rev-parse HEAD)
commit "fix: route messages for ACF-12"
banned_head=$(git -C "$scratch/repo" rev-parse HEAD)

cd "$scratch/repo"
expect 0 "range: clean commits pass" --range "$base" "$clean_head"
expect 1 "range: a banned commit fails" --range "$base" "$banned_head"
expect 1 "range: a clean PR title does not hide a banned commit" --range "$base" "$banned_head" "$check"
expect 2 "range: an unknown base fails closed" --range deadbeefdeadbeefdeadbeefdeadbeefdeadbeef "$clean_head"
expect 2 "range: an unknown head fails closed" --range "$base" deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
expect 2 "range: missing arguments fail closed" --range "$base"

GIT_ALLOW_PROTOCOL=file git clone -q --depth 1 "file://$scratch/repo" "$scratch/shallow"
cd "$scratch/shallow"
expect 2 "range: a base outside a shallow clone fails closed" --range "$base" HEAD
cd "$scratch"

expect_text 1 "fix: close ACF-118"
expect_text 1 "docs: mention Munder Difflin"
expect_text 1 "docs: mention munder-difflin"
expect_text 1 "chore: sync ACOffice"
expect_text 1 "chore: clean hive/agents"
expect_text 1 "chore: empty inbox/.done"
expect_text 1 "chore: run mempalace"
expect_text 1 "fix: address efe-mv2l1f7m review"
expect_text 1 "fix: address worker-medioss-gate review"
expect_text 1 "fix: address worker-deniz-x review"
expect_text 1 "Co-authored-by: Someone <someone@example.com>"
expect_text 1 "#ACF-12 starts a markdown heading"

expect_text 0 "feat(tasks): sort the Inbox group"
expect_text 0 "feat: add an inbox to notifications"
expect_text 0 "refactor: split the God object"
expect_text 0 "feat: store settings in Hive"
expect_text 0 "docs: Deniz manzarası ekle"
expect_text 0 "fix: Efe, Celal and Pelin asked for this"
expect_text 0 "fix: archive old rows"
expect_text 0 "feat: efe-like"
expect_text 0 "perf: start a worker-thread pool"
expect_text 0 "fix: close ACF-ticket wording"

printf '%s\n' "fix: tidy" "# On branch worker-deniz-x" "# ------------------------ >8 ------------------------" "ACF-1" > "$scratch/hook"
expect 0 "hook: git comment lines and scissors are ignored" --strip-comments "$scratch/hook"
expect 1 "file: comment lines are checked outside the hook" "$scratch/hook"

if [ "$failed" -gt 0 ]; then
  echo "$failed test(s) failed"
  exit 1
fi
echo "all tests passed"
