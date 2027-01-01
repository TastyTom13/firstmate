#!/usr/bin/env bash
# Record a live ship or scout task's side bug, or that it has no follow-ups.
# A task's follow-ups are work its worker found but did not do. The worker
# writes them one per line to data/<task-id>/follow-ups.md, and
# bin/fm-teardown.sh keeps each line in data/follow-ups-inbox.md before cleanup
# and refuses until that record or this explicit escape exists. Either the worker
# or firstmate runs this command; it appends `followups=none` to the task's own
# state/<task-id>.meta under that record's lock, so the escape lives in the task
# record teardown reads, not in a file that could be mistaken for a list.
# Titles written to follow-ups.md after this command are still kept: the
# escape only stands while the record has no titles.
# --bug is for a bug outside the task's own job, filed the moment the worker
# proves it: it appends one line to data/follow-ups-inbox.md at once, as
#   - <YYYY-MM-DD> <task-id> (<repo>): Bug: <title> [proof: <proof>]
# under the inbox lock bin/fm-teardown.sh also takes. The proof is the command
# run and the output line that shows the bug; line breaks become spaces, and a
# missing or blank title or proof is refused. The same line is never kept twice
# for one task. Filing a bug does not replace the end-of-task follow-ups record
# or --none.
# It never creates a task record: a task with no meta is refused.
# Usage: fm-followups.sh <task-id> --none
#        fm-followups.sh <task-id> --bug <title> --proof <command and output line>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

refuse_usage() {
  echo "usage: fm-followups.sh <task-id> --none | --bug <title> --proof <command and output line>" >&2
  exit 2
}
# One inbox line per entry: fold line breaks and tabs, then trim.
one_line() {
  printf '%s' "$1" | tr '\r\n\t' '   ' | sed -e 's/^ *//' -e 's/ *$//'
}

ID=${1:-}
fm_task_id_path_safe "$ID" || refuse_usage
BUG=
PROOF=
case "${2:-}" in
  --none) [ "$#" -eq 2 ] || refuse_usage ;;
  --bug)
    [ "$#" -ge 3 ] || refuse_usage
    BUG=$(one_line "$3")
    [ "$#" -ne 5 ] || [ "$4" != --proof ] || PROOF=$(one_line "$5")
    [ -n "$BUG" ] && [ -n "$PROOF" ] || {
      echo "error: a side bug needs a title and a proof: --bug <title> --proof <command and output line>" >&2
      exit 2
    }
    ;;
  *) refuse_usage ;;
esac
META="$STATE/$ID.meta"
[ -f "$META" ] && [ ! -L "$META" ] || {
  echo "error: task $ID has no task record at $META; follow-ups apply only to a live task" >&2
  exit 1
}

if [ -n "$BUG" ]; then
  project=$(sed -n 's/^project=//p' "$META" | tail -n 1)
  entry="$ID ($(basename "${project:-$ID}")): Bug: $BUG [proof: $PROOF]"
  mkdir -p "$DATA"
  fm_followups_inbox_append "$DATA/follow-ups-inbox.md" "$entry" || {
    echo "error: could not keep the side bug in $DATA/follow-ups-inbox.md" >&2
    exit 1
  }
  echo "filed: side bug from $ID is in $DATA/follow-ups-inbox.md"
  exit 0
fi

META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK"
trap 'fm_lock_release "$META_LOCK" || true' EXIT
[ -f "$META" ] && [ ! -L "$META" ] || {
  echo "error: task $ID's record disappeared before --none could be recorded" >&2
  exit 1
}
if [ -s "$META" ] && [ -n "$(tail -c 1 -- "$META")" ]; then
  printf '\n' >> "$META"
fi
printf 'followups=none\n' >> "$META"
echo "recorded: task $ID has no follow-ups"
