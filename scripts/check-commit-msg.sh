#!/bin/sh
# Refuse commit messages, PR titles and PR bodies that name internal tooling identifiers:
# ticket keys, internal tool and folder names, agent ids and Co-authored-by trailers.
#
#   check-commit-msg.sh [--strip-comments] FILE...  check each text file (the commit-msg hook strips # lines)
#   check-commit-msg.sh --range BASE HEAD [FILE...] check every non-merge commit message in BASE..HEAD, then the files
#
# Exit 0 when clean, 1 when a banned term is found, 2 on a usage error or a commit range
# that cannot be resolved (missing base, shallow clone). An unresolved range never passes.
#
# Only specific identifiers are listed, matched whole-word and case-insensitively, so common
# words stay allowed. This is the only place the terms live; the tests use this script.
set -eu
export LC_ALL=C.UTF-8

AGENT_NAMES='arzu|ata|ayg-?n|celal|deniz|ece|efe|ethem|k-?lot|meredith|pelin'
AGENT_ID="($AGENT_NAMES)-m[a-z0-9]{7}"
WORKER_ID="worker-($AGENT_NAMES|god|feat|medioss|oh|policy|ui|whph)-[a-z0-9-]+"
BANNED="ACF-[0-9]+|Munder[ -]?Difflin|ACOffice|mem-?palace|hive/agents|hive-node|inbox/\.done|$AGENT_ID|$WORKER_ID"
TRAILER='^[[:space:]]*Co-authored-by:'

EXIT_BANNED=1
EXIT_UNRESOLVED=2

failures=0
strip_comments=false
message_file=$(mktemp)
trap 'rm -f "$message_file"' EXIT

fail_unresolved() {
  printf 'error: %s; fetch the full history (fetch-depth: 0) and retry\n' "$1" >&2
  exit "$EXIT_UNRESOLVED"
}

scan() { # $1 label, $2 file
  if [ "$strip_comments" = true ]; then
    text=$(sed '/^# -* >8 -*$/,$d; /^#/d' "$2")
  else
    text=$(cat "$2")
  fi
  hits=$( {
    printf '%s\n' "$text" | grep -niowE "$BANNED" || true
    printf '%s\n' "$text" | grep -niE "$TRAILER" | sed 's/:.*/: Co-authored-by trailer/' || true
  } | sort -u)
  if [ -n "$hits" ]; then
    printf 'refused: %s contains a banned term:\n%s\n' "$1" "$hits" >&2
    failures=$((failures + 1))
  fi
}

scan_range() { # $1 base, $2 head
  git rev-parse --verify --quiet "$1^{commit}" > /dev/null || fail_unresolved "cannot resolve base '$1'"
  git rev-parse --verify --quiet "$2^{commit}" > /dev/null || fail_unresolved "cannot resolve head '$2'"
  git merge-base "$1" "$2" > /dev/null 2>&1 || fail_unresolved "no common history between '$1' and '$2'"
  shas=$(git rev-list --no-merges "$1..$2") || fail_unresolved "cannot list commits in '$1..$2'"
  for sha in $shas; do
    git log -1 --format=%B "$sha" > "$message_file"
    scan "commit $(printf '%.9s' "$sha")" "$message_file"
  done
}

case "${1:-}" in
  --range)
    [ "$#" -ge 3 ] || { echo "usage: $0 --range BASE HEAD [FILE...]" >&2; exit "$EXIT_UNRESOLVED"; }
    scan_range "$2" "$3"
    shift 3
    ;;
  --strip-comments)
    strip_comments=true
    shift
    ;;
esac
for file in "$@"; do scan "$file" "$file"; done

if [ "$failures" -gt 0 ]; then
  echo "Reword the message without those terms." >&2
  exit "$EXIT_BANNED"
fi
