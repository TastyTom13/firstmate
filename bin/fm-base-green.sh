#!/usr/bin/env bash
# fm-base-green.sh - read-only CI verdict for a project's base branch.
#
# Usage: fm-base-green.sh <project> [<branch>]
#
# <project> is a clone under this home's projects dir ($FM_HOME/projects, or
# $FM_PROJECTS_OVERRIDE). <branch> defaults to the clone's origin HEAD branch
# (the forge's default branch); pass an integration branch to check that
# instead. The script never fetches, writes, or reruns anything.
#
# Prints exactly one line and exits with the matching status:
#   green <branch> <run-url>                                  exit 0
#   red <branch> <run-url> (<failing job>, ...)[; <run-url> (...)]  exit 1
#   unknown <branch|-> <reason>                               exit 2
#   usage error                                               exit 64
#
# The verdict: list the branch's completed runs (`gh run list --status
# completed`) once for event push and once for event pull_request, which is
# exactly what a PR rebased on the branch inherits, so other events never use up
# those two lists' run limit. Runs from schedule, workflow_dispatch, release, deploy,
# workflow_run (such as an automatic retry helper) and every other event never
# gate a PR, so none of them can turn the verdict red. Merge the two lists newest
# first, drop runs whose conclusion says nothing about the code (skipped,
# cancelled, neutral, stale), then take the newest remaining run of each
# workflow.
#
# Staleness: two cases let a schedule or workflow_dispatch run count. A
# successful gating run is never replaced, and neither is a failed one whose head
# commit is the branch head (`gh api .../branches`). Otherwise a workflow's
# failed gating run is replaced by a successful schedule or workflow_dispatch run
# of the same workflow on the same branch that was created after it, either:
#   - on the branch head, when it is the workflow's newest meaningful completed
#     schedule or workflow_dispatch run there; or
#   - on the failed commit or a descendant of it that is still in the branch's
#     history (`gh api .../compare`), so a merge after that run does not bring
#     the old red back. Only the newest ANCESTOR_LIMIT (3) successful runs that
#     prove the failed jobs are tried. A later failed schedule or
#     workflow_dispatch run does not cancel this.
# Either way that run must have at least one successful job and no job that is
# neither successful nor skipped, and every job that failed in the gating run
# either succeeded in it or, by name, does not appear in it at all (the job was
# renamed or removed). A push or pull_request run that failed after it is itself
# the newest gating run, so it reads red. When any of this cannot be read, the
# failed gating run stands.
#
# Red when any workflow's failed run (failure, timed_out, startup_failure, or
# action_required) was not replaced; green when every workflow's run succeeded or
# was replaced; unknown when no gating run remains (the project has no push or
# pull_request CI on that branch), gh is missing, or listing the gating runs
# fails. Unknown is never reported as green, and green always comes from a run
# that succeeded.
#
# Consumers: firstmate at ship intake (AGENTS.md section 7: a red base is a
# blocker fixed first), and bin/fm-bootstrap.sh's network phase, which lists
# every registered project's verdict in the session-start digest.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
RUN_LIMIT=${FM_BASE_GREEN_RUN_LIMIT:-50}
ANCESTOR_LIMIT=3

usage() {
  echo "usage: fm-base-green.sh <project> [<branch>]" >&2
  exit 64
}

[ $# -ge 1 ] && [ $# -le 2 ] && [ -n "$1" ] || usage
PROJECT=$1
CLONE="$PROJECTS/$PROJECT"
BRANCH=${2:-}

unknown() {  # <branch|-> <reason>
  printf 'unknown %s %s\n' "$1" "$2"
  exit 2
}

[ -d "$CLONE" ] || unknown "${BRANCH:--}" "no clone at $CLONE"
if [ -z "$BRANCH" ]; then
  BRANCH=$(git -C "$CLONE" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || BRANCH=
  BRANCH=${BRANCH#origin/}
  [ -n "$BRANCH" ] || unknown - "no origin HEAD in $CLONE; pass the branch"
fi
command -v gh >/dev/null 2>&1 || unknown "$BRANCH" "gh unavailable"
command -v jq >/dev/null 2>&1 || unknown "$BRANCH" "jq unavailable"

# gh resolves the repository from the clone's remotes, so run it there.
gh_in_clone() {
  (cd "$CLONE" && gh "$@")
}

err=$(mktemp "${TMPDIR:-/tmp}/fm-base-green.XXXXXX") || unknown "$BRANCH" "mktemp failed"
trap 'rm -f "$err"' EXIT

FIELDS=databaseId,conclusion,url,workflowName,workflowDatabaseId,createdAt,headSha
runs=
for event in push pull_request; do
  part=$(gh_in_clone run list --branch "$BRANCH" --event "$event" --status completed --limit "$RUN_LIMIT" \
    --json "$FIELDS" 2>"$err") \
    || unknown "$BRANCH" "gh run list failed: $(head -n 1 "$err")"
  runs="$runs$part"
done

# The newest meaningful run of each workflow, as a JSON object keyed by name.
# shellcheck disable=SC2016 # $c and $r are jq variables, not shell ones.
NEWEST='
  [ (add // [])
    | sort_by(.createdAt) | reverse | .[]
    | select(.conclusion as $c | ["skipped","cancelled","neutral","stale",""] | index($c) | not) ]
  | reduce .[] as $r ({}; if has($r.workflowName) then . else .[$r.workflowName] = $r end)'
gating=$(printf '%s' "$runs" | jq -cs "$NEWEST" 2>"$err") \
  || unknown "$BRANCH" "unreadable gh run list output: $(head -n 1 "$err")"
[ "$gating" != "{}" ] || unknown "$BRANCH" "no completed CI runs"

# shellcheck disable=SC2016 # $c is a jq variable, not a shell one.
FAILED_JOBS='[ .jobs[] | select(.conclusion as $c
  | ["failure","timed_out","startup_failure","action_required"] | index($c)) | .name ]'

# True when the run proves every job that failed in the gating run.
run_proves() {  # <run id> <failed job names JSON>
  local jobs
  jobs=$(gh_in_clone run view "$1" --json jobs 2>"$err") || return 1
  printf '%s' "$jobs" | jq -es --argjson failed "$2" '.[0].jobs as $jobs
    | any($jobs[]; .conclusion == "success")
      and all($jobs[]; .conclusion == "success" or .conclusion == "skipped")
      and all($failed[]; . as $name
        | all($jobs[] | select(.name == $name); .conclusion == "success"))' >/dev/null 2>&1
}

# True when <commit> is <base> or a descendant of it.
contains() {  # <base> <commit>
  local status
  [ "$1" != "$2" ] || return 0
  status=$(gh_in_clone api "repos/{owner}/{repo}/compare/$1...$2?per_page=1" --jq .status 2>"$err") || return 1
  [ "$status" = ahead ]
}

# Lists a workflow's schedule and workflow_dispatch runs on the branch.
full_runs() {  # <workflow id> <gh run list filters>...
  local event part workflow=$1
  shift
  for event in schedule workflow_dispatch; do
    part=$(gh_in_clone run list --branch "$BRANCH" --workflow "$workflow" --event "$event" "$@" \
      --limit "$RUN_LIMIT" --json "$FIELDS" 2>"$err") || return 1
    printf '%s' "$part"
  done
}

# Prints the URL of the schedule or workflow_dispatch run that replaces a failed gating run.
replacing_pass_url() {  # <gating run JSON> <its failed job names JSON>
  local head stale workflow sha since list run id url candidates
  [ "$2" != '[]' ] || return 1
  head=$(gh_in_clone api "repos/{owner}/{repo}/branches/$BRANCH" --jq .commit.sha 2>"$err") && [ -n "$head" ] || return 1
  stale=$(printf '%s' "$1" | jq -r --arg head "$head" \
    'select(.headSha != $head) | "\(.workflowDatabaseId) \(.headSha) \(.createdAt)"') && [ -n "$stale" ] || return 1
  read -r workflow sha since <<< "$stale"

  list=$(full_runs "$workflow" --commit "$head" --status completed) || return 1
  run=$(printf '%s' "$list" | jq -rs --arg since "$since" "($NEWEST)"' | .[]
    | select(.conclusion == "success" and .createdAt > $since) | "\(.databaseId) \(.url)"') || return 1
  if [ -n "$run" ] && run_proves "${run%% *}" "$2"; then
    printf '%s\n' "${run#* }"
    return 0
  fi

  list=$(full_runs "$workflow" --status success) || return 1
  candidates=$(printf '%s' "$list" | jq -rs --arg since "$since" '
    [ add[] | select(.conclusion == "success" and .createdAt > $since) ]
    | sort_by(.createdAt) | reverse | .[] | "\(.headSha) \(.databaseId) \(.url)"') || return 1
  local proving=0
  while read -r run id url; do
    if [ -n "$run" ] && run_proves "$id" "$2"; then
      proving=$((proving + 1))
      if contains "$sha" "$run" && contains "$run" "$head"; then
        printf '%s\n' "$url"
        return 0
      fi
      [ "$proving" -ge "$ANCESTOR_LIMIT" ] && break
    fi
  done <<< "$candidates"
  return 1
}

green_url=
red=
while IFS= read -r run; do
  IFS=$'\t' read -r conclusion id url <<< "$(printf '%s' "$run" | jq -r '[.conclusion, .databaseId, .url] | @tsv')"
  case "$conclusion" in
    success) ;;
    *)
      failed=$(gh_in_clone run view "$id" --json jobs 2>"$err" | jq -c "$FAILED_JOBS" 2>/dev/null) && [ -n "$failed" ] \
        || failed='[]'
      if pass_url=$(replacing_pass_url "$run" "$failed"); then
        url=$pass_url
      else
        names=$(printf '%s' "$failed" | jq -r 'join(", ")')
        red="${red:+$red; }$url (${names:-jobs unread})"
        continue
      fi
      ;;
  esac
  [ -n "$green_url" ] || green_url=$url
done <<< "$(printf '%s' "$gating" | jq -c '.[]')"

if [ -n "$red" ]; then
  printf 'red %s %s\n' "$BRANCH" "$red"
  exit 1
fi
printf 'green %s %s\n' "$BRANCH" "$green_url"
exit 0
