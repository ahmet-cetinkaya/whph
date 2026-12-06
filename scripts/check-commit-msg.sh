#!/bin/sh
# Refuse commit messages, PR titles and PR bodies that name the internal tooling or its
# people: the agent office, its inboxes and workers, ticket ids and Co-authored-by trailers.
#
#   check-commit-msg.sh FILE...                    check each text file (commit-msg hook, PR title/body)
#   check-commit-msg.sh --range BASE HEAD [FILE...] check every non-merge commit message in BASE..HEAD, then the files
#
# Whole-word matches only. Exit 1 prints each offending line and the matched term.
set -eu
export LC_ALL=C.UTF-8

# Names and tooling words, matched whole-word and case-insensitively.
WORDS='hive|inbox|god|Munder[ -]?Difflin|ACF-[0-9]+|worker-(ayg|celal|deniz|ece|efe|ethem|god|k-?lot|pelin)-[A-Za-z0-9-]+'
# Agent first names, matched whole-word and case-sensitively (they are also common words).
NAMES='Efe|Ece|Celal|Deniz|Ayg[uü]n|Ethem|Pelin|K[uü]lot'
TRAILER='^[[:space:]]*Co-authored-by:'

failures=0

scan() { # $1 label, stdin text
  text=$(sed '/^# -* >8 -*$/,$d; /^#/d')
  hits=$( {
    printf '%s\n' "$text" | grep -niowE "$WORDS" || true
    printf '%s\n' "$text" | grep -nowE "$NAMES" || true
    printf '%s\n' "$text" | grep -niE "$TRAILER" | sed 's/:.*/: Co-authored-by trailer/' || true
  } | sort -u)
  if [ -n "$hits" ]; then
    printf 'refused: %s contains a banned term:\n%s\n' "$1" "$hits" >&2
    failures=$((failures + 1))
  fi
}

if [ "${1:-}" = "--range" ]; then
  base=$2; head=$3; shift 3
  for sha in $(git rev-list --no-merges "$base..$head"); do
    git log -1 --format=%B "$sha" | scan "commit $(printf '%.9s' "$sha")"
  done
fi
for file in "$@"; do scan "$file" < "$file"; done

if [ "$failures" -gt 0 ]; then
  echo "Reword the message without those terms." >&2
  exit 1
fi
