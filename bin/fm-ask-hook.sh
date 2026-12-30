#!/usr/bin/env bash
# fm-ask-hook.sh - prompt-submit hook that saves each message the captain sends.
#
# docs/ask-record.md owns the setup snippet and the record. This hook reads one
# Claude UserPromptSubmit payload on stdin and passes its prompt, unchanged, to
# bin/fm-ask.sh add. It prints the new ask's id and the three ways to close it,
# which the harness puts in front of firstmate with the message itself, so the
# rule arrives with every ask instead of depending on memory.
#
# Not saved, because no captain wrote it: a <task-notification> (the harness's
# own wrapper around a turn it started), current or legacy operational input
# and its doorbell (bin/fm-operational-input.sh), a request routed from another
# firstmate, a steering-inbox doorbell (bin/fm-task-inbox-lib.sh), and anything
# in a worker, a gate agent, or a checkout that is not a primary. Claude strips
# the invisible mark from typed input, so both marks are also matched without
# it. A message that only quotes one of these is the captain's.
#
# A second session that does not hold the fleet lock still saves: the captain
# may type in either.
#
# Delivery key: a message the captain sends while a turn runs carries that
# turn's prompt_id, so the id alone names no message; fm-ask.sh add keys on the
# id and the words together.
#
# Always exits 0. A save that fails is printed as ASK NOT SAVED and never holds
# back the captain's message.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
ASK="$SCRIPT_DIR/fm-ask.sh"

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
# shellcheck source=bin/fm-operational-input.sh
. "$SCRIPT_DIR/fm-operational-input.sh"

fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
! fm_is_gate_agent "$FM_ROOT" || exit 0

not_saved() {
  printf 'ASK NOT SAVED (%s). Save the captain'"'"'s message by hand now: bin/fm-ask.sh add --source chat, with the words on stdin.\n' "$1"
  exit 0
}

machine_message() {  # <text>
  # shellcheck disable=SC2034 # filled by name below; only the verdict matters
  local text=$1 found
  text=${text#"${text%%[![:space:]]*}"}
  fm_operational_input_classify "$text" found && return 0
  fm_operational_doorbell_path "$text" found && return 0
  case "$text" in
    '<task-notification>'*|"$FM_FROMFIRST_LABEL"*|"${FM_OPERATIONAL_HEADER_PREFIX#"$FM_OPERATIONAL_MARK"}"*) return 0 ;;
    ': Firstmate instruction waiting: '*) return 0 ;;
  esac
  return 1
}

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0
command -v jq >/dev/null 2>&1 || not_saved "jq is not installed"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
PROMPT=$(printf '%s' "$PAYLOAD" | jq -j '
  select(type == "object" and (.hook_event_name // "UserPromptSubmit") == "UserPromptSubmit") | .prompt // "" | strings' 2>/dev/null) \
  || not_saved "the message could not be read"
case "$PROMPT" in *[![:space:]]*) ;; *) exit 0 ;; esac
machine_message "$PROMPT" && exit 0

KEY=$(printf '%s' "$PAYLOAD" | jq -r '.prompt_id // empty | strings' 2>/dev/null)
ID=$(printf '%s' "$PAYLOAD" | jq -j .prompt | "$ASK" add --source chat ${KEY:+--key "$KEY"} 2>&1) \
  || not_saved "$(printf '%s\n' "$ID" | tail -1)"
printf 'Saved as %s. Before this turn ends, give it a job (bin/fm-ask.sh link %s <job>), or mark it bin/fm-ask.sh question-only %s, or bin/fm-ask.sh stop %s --reason "<why>".\n' \
  "$ID" "$ID" "$ID" "$ID"
exit 0
