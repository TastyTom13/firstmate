#!/usr/bin/env bash
# fm-ask.sh - the captain's asks, each one a record that only proof can finish.
#
# docs/ask-record.md owns the record contract: the file, its members, what each
# state means, and what counts as proof. This header owns the commands and the
# writer mechanics.
#
# Usage:
#   fm-ask.sh add --source chat|card [--key <key>]
#       Save the words on stdin, unchanged, as a new ask and print its id.
#       --key names the delivery (a prompt id, a card note id): the same words
#       from the same source under the same key are saved once.
#   fm-ask.sh link <ask> <job>...
#       Name the jobs that answer the ask. Each must exist in this home's
#       task list or records. Also reopens a stopped or question-only ask. A
#       job the captain already answered "not what I asked" about is refused.
#   fm-ask.sh question-only <ask>
#       The ask needed an answer, not a job. Refused once it has a job.
#   fm-ask.sh stop <ask> --reason <text>
#       The ask will not be done, and why.
#   fm-ask.sh list [--open | --no-job] [--max-bytes <n>]
#       Print the asks. --open keeps the unfinished ones, asks with no job
#       first, then oldest first. --max-bytes bounds that output, shortening
#       the words and then counting the asks it leaves out. --no-job prints
#       "<ask><TAB><words, shortened to one line>" for each open ask with no
#       job. Prints nothing in a home that has no ask record.
#   fm-ask.sh refresh [--if-older <seconds>]
#       Derive every linked ask's state again and append what changed. With
#       --if-older, do nothing when the last refresh started more recently.
#
# There is deliberately no command that sets started, merged, or live: only
# refresh writes those, from the task list, GitHub, and done checks, and a
# state written into the file by hand is corrected by the next refresh.
#
# WRITES. Every write appends one line, under state/.asks.lock, and no line is
# ever changed or removed, so another writer's lines and members survive. A
# last line that another writer left unfinished is closed first.
#
# REFRESH. One runs at a time. Network reads happen without the asks lock, each
# bounded by FM_ASK_READ_TIMEOUT seconds (default 20), and the result is applied
# only to jobs that were read. A merge or an opened proof is remembered in
# state/.ask-proofs and not asked for again. A source that cannot be read never
# moves an ask: an unreadable task list fails the refresh, and GitHub not
# answering leaves that ask as it was.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_DATA_OVERRIDE resolve the home
# as in the other bin/ scripts.
#
# Exit status: 0 on success, 2 on a usage error, 1 when the command was refused
# or could not read or write a record.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
ASKS="$DATA/asks.jsonl"
LOCK="$STATE/.asks.lock"
REFRESH_LOCK="$STATE/.ask-refresh.lock"
REFRESHED="$STATE/.ask-refreshed"
PROOFS="$STATE/.ask-proofs"
READ_TIMEOUT=${FM_ASK_READ_TIMEOUT:-20}
case "$READ_TIMEOUT" in ''|0|*[!0-9]*) READ_TIMEOUT=20 ;; esac
US=$'\x1f'
WORK=
HELD=()

die() { printf 'fm-ask: %s\n' "$*" >&2; exit 1; }
usage() {
  [ $# -eq 0 ] || printf 'fm-ask: %s\n' "$*" >&2
  echo "usage: fm-ask.sh add --source chat|card [--key <key>] | link <ask> <job>... | question-only <ask> | stop <ask> --reason <text> | list [--open | --no-job] [--max-bytes <n>] | refresh [--if-older <seconds>]" >&2
  exit 2
}

# Fold the file's lines into one row per ask, in first-seen order.
# shellcheck disable=SC2016 # a jq program
JQ_LIB='
  def load:
    reduce split("\n")[] as $line ({rows: [], at: {}, bad: 0, reset: {}};
      if ($line | test("\\S") | not) then . else
        (($line | fromjson?) // null) as $new
        | if ($new | type) != "object" or ($new.id | type) != "string" then .bad += 1
          else .at[$new.id] as $i
            | if $i != null then .rows[$i] += (
                if $new | has("reopen_at")
                then {question_only: false, state: "asked", stopped_reason: null, proof: null}
                else {} end) + $new
                # The file still says the old state until a line says otherwise.
                | .reset[$new.id] = (if $new | has("state") then false
                    elif $new | has("reopen_at") then true else .reset[$new.id] end)
              elif ($new.words | type) == "string" then
                .at[$new.id] = (.rows | length)
                | .rows += [{question_only: false, jobs: [], state: "asked", stopped_reason: null, proof: null} + $new]
              else .bad += 1 end
          end
      end);
  def active: (.jobs // []) - (.reopen_jobs // []);
  def open: (.question_only | not) and .state != "live" and .state != "stopped";
  def nojob: open and (active | length) == 0;
  # One line of at most $n characters. Without a regex, whose cost grows with
  # the square of a long message, and reading only as much text as it can show.
  def short($n): (.[:$n * 4] | explode | map(if . <= 32 then 32 else . end) | implode
      | split(" ") | map(select(. != "")) | join(" ")) as $line
    | if ($line | length) > $n or length > $n * 4 then $line[:$n] + " [cut]" else $line end;
'

read_asks() {  # <jq program> [jq args...]
  local program=$1 file=$ASKS
  shift
  [ -e "$file" ] || file=/dev/null
  jq -Rrs "$JQ_LIB load | $program" "$file" "$@"
}

cleanup() {
  local lock
  for lock in ${HELD[@]+"${HELD[@]}"}; do fm_lock_release "$lock"; done
  [ -z "$WORK" ] || rm -rf "$WORK"
}

prepare_write() {
  umask 077
  mkdir -p "$DATA" "$STATE" || die "cannot create this home's data and state directories"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  trap cleanup EXIT
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-ask.XXXXXX") || die "cannot create a temporary directory"
}

lock_asks() {
  fm_lock_acquire_wait "$LOCK" || die "cannot lock the ask record"
  HELD+=("$LOCK")
}

# Append the lines in $WORK/new. The caller holds the asks lock.
append_new() {
  [ -s "$WORK/new" ] || return 0
  if [ -s "$ASKS" ] && [ -n "$(tail -c 1 "$ASKS" | tr '\n' 'x' | tr -d x)" ]; then
    printf '\n' >> "$ASKS" || return 1
  fi
  cat "$WORK/new" >> "$ASKS"
}

digest() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi | cut -c1-12
}

job_exists() {  # <job>
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -f "$STATE/$1.meta" ] || [ -f "$DATA/$1/brief.md" ] \
    || grep -qE -- "^- \[.\] ${1//./\\.} " "$DATA/backlog.md" 2>/dev/null \
    || FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" show "$1" >/dev/null 2>&1
}

cmd_add() {
  local source='' key='' stamp hash id
  while [ $# -gt 0 ]; do
    case "$1" in
      --source) [ $# -ge 2 ] || usage; source=$2; shift 2 ;;
      --key) [ $# -ge 2 ] && [ -n "$2" ] || usage; key=$2; shift 2 ;;
      *) usage "add does not take $1" ;;
    esac
  done
  case "$source" in chat|card) ;; *) usage "add needs --source chat or --source card" ;; esac
  prepare_write
  cat > "$WORK/words" || die "cannot read the words"
  grep -q '[^[:space:]]' "$WORK/words" || usage "add needs the captain's words on stdin"
  [ -n "$key" ] && hash="key $key" || hash="$(date +%s) $$ $RANDOM$RANDOM$RANDOM"
  hash=$({ printf '%s\n%s\n' "$source" "$hash"; cat "$WORK/words"; } | digest)
  [ "${#hash}" -eq 12 ] || die "cannot compute an ask id"
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  lock_asks
  # shellcheck disable=SC2016 # a jq program
  id=$(read_asks 'first(.rows[] | select(.id | endswith("-" + $hash)) | .id) // empty' --arg hash "$hash") \
    || die "cannot read $ASKS"
  if [ -z "$id" ]; then
    id=$(printf 'ask-%s-%s' "${stamp:0:10}" "$hash")
    jq -Rcs --arg id "$id" --arg at "$stamp" --arg source "$source" '
      {id: $id, at: $at, source: $source, words: ., question_only: false, jobs: [],
       state: "asked", stopped_reason: null, proof: null}' "$WORK/words" > "$WORK/new" \
      || die "cannot write the new ask"
    append_new || die "cannot write $ASKS"
  fi
  printf '%s\n' "$id"
}

# Append the override <jq program> builds from the ask row, or refuse.
change() {  # <ask> <jq program> [jq args...]
  local id=$1 program=$2 refused
  shift 2
  read_asks "([.rows[] | select(.id == \$id)] | first) as \$ask
    | if \$ask == null then \"!there is no ask \" + \$id else (\$ask | $program) end
    | if type == \"object\" then {id: \$id} + . | tojson else . end" --arg id "$id" "$@" > "$WORK/new" \
    || die "cannot read $ASKS"
  refused=$(sed -n '1s/^!//p' "$WORK/new")
  [ -z "$refused" ] || die "$refused"
  append_new || die "cannot write $ASKS"
}

cmd_link() {
  local id job
  [ $# -ge 2 ] || usage "link needs an ask and at least one job"
  id=$1
  shift
  for job in "$@"; do case "$job" in -*) usage "link does not take $job" ;; esac; done
  for job in "$@"; do job_exists "$job" || die "there is no job $job in this home's task list"; done
  prepare_write
  lock_asks
  # shellcheck disable=SC2016 # a jq program
  change "$id" '
    ($ARGS.positional - ($ARGS.positional - (.reopen_jobs // []))) as $rejected
    | (reduce $ARGS.positional[] as $job (.jobs // []; if index($job) then . else . + [$job] end)) as $jobs
    | if $rejected != [] then "!the captain already answered that \($rejected | join(", ")) is not what was asked; link a new job"
      elif $jobs == .jobs and .state != "stopped" and .state != "asked" and (.question_only | not) then empty
      else {jobs: $jobs, question_only: false, state: "job-made", stopped_reason: null, proof: null} end' \
    --args "$@"
}

cmd_question_only() {
  [ $# -eq 1 ] || usage "question-only needs one ask"
  prepare_write
  lock_asks
  change "$1" 'if active != [] then "!\(.id) has a job, so it was not only a question; stop it with a reason instead"
    elif .question_only then empty else {question_only: true} end'
}

cmd_stop() {
  local reason
  [ $# -eq 3 ] && [ "$2" = --reason ] || usage "stop needs one ask and --reason <text>"
  reason=$3
  case "$reason" in *[![:space:]]*) ;; *) usage "stop needs a reason" ;; esac
  prepare_write
  lock_asks
  # shellcheck disable=SC2016 # a jq program
  change "$1" '{state: "stopped", stopped_reason: $reason, proof: null}' --arg reason "$reason"
}

cmd_list() {
  local view=all max=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --open) view=open; shift ;;
      --no-job) view=nojob; shift ;;
      --max-bytes) [ $# -ge 2 ] || usage; max=$2; shift 2 ;;
      *) usage "list does not take $1" ;;
    esac
  done
  case "$max" in *[!0-9]*|'') usage "--max-bytes needs a number" ;; esac
  [ -e "$ASKS" ] || exit 0
  # shellcheck disable=SC2016 # a jq program
  read_asks '
    def word: {asked: "Asked, no job yet", "job-made": "Job made", started: "Started",
      merged: "Merged, not proven live", live: "Live", stopped: "Stopped"}[.state] // .state;
    def about: "- \(.id) [" + (if .question_only then "Question only" else word end) + "]"
      + (if active != [] then " jobs: " + (active | join(", ")) else "" end);
    def full: about + " \(.at // "") \(.source // "")"
      + (if .stopped_reason then " reason: \(.stopped_reason)" else "" end)
      + (if .proof then " proof: \(.proof)" else "" end)
      + "\n  " + (.words | sub("\\s+$"; "") | gsub("\n"; "\n  "));
    def entry($n): "- \(.id) [\(word)] " + (.words | short($n));
    def size: utf8bytelength + 1;
    .bad as $bad
    | (if $view == "open" then [.rows[] | select(open)] | sort_by([(nojob | not), .at])
       elif $view == "nojob" then [.rows[] | select(nojob)] else .rows end) as $rows
    | (if $bad == 0 then []
       else ["\($bad) line\(if $bad == 1 then "" else "s" end) cannot be read in data/asks.jsonl; repair the file, it may hold an ask."] end) as $warn
    | if $view == "nojob" then $rows[] | "\(.id)\t\(.words | short(100))"
      elif $view == "all" then ($warn + ($rows | map(full)))[]
      elif $rows == [] then (["OPEN ASKS: none"] + $warn)[]
      else
        (["OPEN ASKS: \($rows | length) open, \([$rows[] | select(nojob)] | length) with no job. The captain'"'"'s own words; no job first, then oldest first.",
          "Give each one with no job a job (bin/fm-ask.sh link), or mark it question-only, or stop it with the reason."] + $warn) as $head
        | if $max == 0 then ($head + ($rows | map(full)))[]
          else
            def left($n): "\($n) more open asks are not shown: bin/fm-ask.sh list --open";
            ($head | map(size) | add) as $used
            | (first((400, 200, 100) as $n | ($rows | map(entry($n))) | select((map(size) | add) + $used <= $max))
               // null) as $fit
            | if $fit then ($head + $fit)[]
              else
                ((reduce ($rows[] | entry(100)) as $line ({kept: [], used: ($used + 80), full: false};
                   if .full or .used + ($line | size) > $max then .full = true
                   else .kept += [$line] | .used += ($line | size) end)) | .kept) as $kept
                | ($head + $kept + [left(($rows | length) - ($kept | length))])[]
              end
          end
      end' --arg view "$view" --argjson max "$max" || die "cannot read $ASKS"
}

proven() {  # <kind> <job> <proof>
  grep -qxF -- "$1	$2	$3" "$PROOFS" 2>/dev/null
}
prove() {
  proven "$@" || printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$PROOFS"
}

# Print the page or file a done check names, when it opens; fail otherwise.
opened_proof() {  # <job> <evidence>
  local job=$1 token
  set -f
  # shellcheck disable=SC2086 # the evidence is read word by word
  set -- $2
  set +f
  for token in "$@"; do
    token=${token#[\(\<\"\']}
    while :; do case "$token" in *[.,\;:\)\>\"\']) token=${token%?} ;; *) break ;; esac; done
    case "$token" in
      # The change itself proves the merge, never that users have it.
      https://github.com/*/pull/*|https://github.com/*/commit/*) continue ;;
      http://?*|https://?*)
        proven live "$job" "$token" \
          || curl -fsSL -o /dev/null --max-time "$READ_TIMEOUT" -- "$token" >/dev/null 2>&1 || continue
        ;;
      /?*) [ -e "$token" ] || continue ;;
      data/?*|projects/?*) [ -e "$FM_HOME/$token" ] || continue ;;
      *) continue ;;
    esac
    prove live "$job" "$token"
    printf '%s\n' "$token"
    return 0
  done
  return 1
}

# Print "<stage><US><proof>" for one job, from the facts gathered below. The
# stage is unknown when GitHub did not answer.
job_stage() {  # <job> <row state> <row kind> <row pr> <dispatched> <kind> <project> <pr> <landed pr> <landed local> <check> <evidence>
  local job=$1 row=$2 kind=${3:-$6} dispatched=$5 project=$7 pr=${8:-$4} landed_pr=$9 local_landing=${10}
  local check=${11} evidence=${12} meta="$STATE/$1.meta" stage=job-made proof='' answer=''
  if [ -f "$meta" ]; then
    dispatched=1
    answer=$(sed -n 's/^pr=//p' "$meta" | tail -1)
    pr=${answer:-$pr}
    [ -n "$kind" ] || kind=$(sed -n 's/^kind=//p' "$meta" | tail -1)
  elif [ -z "$row" ] && [ -f "$DATA/$job/brief.md" ]; then
    dispatched=1
  fi
  case "$row" in in_flight|done) dispatched=1 ;; esac
  [ -z "$dispatched" ] || stage=started
  [ -n "$pr" ] || pr=$(awk -F '\t' -v job="$job" '$1 == "merged" && $2 == job { url = $3 } END { print url }' "$PROOFS" 2>/dev/null)
  if [ -n "$pr" ]; then
    case "$pr" in
      https://*/pull/*)
        if ! proven merged "$job" "$pr"; then
          answer=$(fm_run_timed "$READ_TIMEOUT" gh pr view "$pr" --json state --jq .state 2>/dev/null) \
            || { printf 'unknown%s\n' "$US"; return 0; }
          [ "$answer" = MERGED ] && prove merged "$job" "$pr"
        fi
        proven merged "$job" "$pr" && { stage=merged; proof=$pr; }
        ;;
      # Another forge: its recorded merge was proven when it was recorded.
      *) [ "$pr" = "$landed_pr" ] && { stage=merged; proof=$pr; } ;;
    esac
  elif [ -n "$local_landing" ]; then
    stage=merged
    proof="projects/$project"
  fi
  if [ "$check" = passed ] && { [ "$stage" = merged ] || { [ -z "$pr" ] && [ "$row" = "done" ]; }; } \
    && answer=$(opened_proof "$job" "$evidence"); then
    stage=live
    proof=$answer
  elif [ "$kind" = scout ] && [ -z "$pr" ] && [ -s "$DATA/$job/report.md" ] \
    && { [ "$row" = "done" ] || { [ -z "$row" ] && [ ! -f "$meta" ]; }; }; then
    stage=live
    proof="data/$job/report.md"
  fi
  printf '%s%s%s\n' "$stage" "$US" "$proof"
}

# Write one <US>-separated line of facts per linked job to $WORK/facts.
gather_facts() {
  local state pids='' pid ledger="$DATA/fleet-ledger.jsonl"
  for state in queued in_flight "done"; do
    FM_HOME="$FM_HOME" fm_run_timed "$((READ_TIMEOUT * 3))" "$SCRIPT_DIR/fm-tasks-axi.sh" \
      list --state "$state" --fields links --limit 100000 > "$WORK/rows-$state" 2> "$WORK/error-$state" &
    pids="$pids $!"
  done
  for pid in $pids; do wait "$pid" || state=failed; done
  [ "$state" != failed ] || die "cannot read the task list; every ask keeps its state"
  # A list row is "  <id>,<state>,<kind>,...,<links>"; its last pr: link is the recorded one.
  cat "$WORK/rows-queued" "$WORK/rows-in_flight" "$WORK/rows-done" | awk -v us="$US" '
    /^  [A-Za-z0-9._"-]+,(queued|in_flight|done),/ {
      line = $0; pr = ""
      while (match(line, /pr:https:\/\/[^",]+/)) {
        pr = substr(line, RSTART + 3, RLENGTH - 3); line = substr(line, RSTART + RLENGTH)
      }
      split($0, cell, ","); gsub(/[ "]/, "", cell[1])
      print cell[1] us cell[2] us cell[3] us pr
    }' > "$WORK/rows"
  [ -f "$ledger" ] || ledger="$STATE/fleet-ledger.jsonl"
  : > "$WORK/events"
  if [ -f "$ledger" ]; then
    sed 's/.*/"task":"&"/' "$WORK/jobs" > "$WORK/patterns"
    grep -F -f "$WORK/patterns" "$ledger" > "$WORK/events" || true
  fi
  # shellcheck disable=SC2016 # a jq program
  jq -Rnr --arg us "$US" --rawfile rows "$WORK/rows" --rawfile jobs "$WORK/jobs" '
    (reduce ($rows | split("\n")[] | select(. != "") | split($us)) as $r ({}; .[$r[0]] = $r)) as $row
    | (reduce (inputs | fromjson? | select(type == "object" and (.task | type) == "string")) as $e ({};
        .[$e.task] |= (. // {}
          | if $e.event == "task.dispatched" then .dispatched = "1" | .kind = $e.kind | .project = $e.project
            elif $e.event == "task.pr_ready" then .pr = $e.pr
            elif $e.event == "task.merged" or $e.event == "item.landed" then
              if $e.via == "local" then .local = "1" else .pr = $e.pr | .landed = $e.pr end
            elif $e.event == "item.live" or $e.event == "check.passed" then .check = "passed" | .evidence = $e.evidence
            elif $e.event == "check.failed" then .check = "failed"
            else . end))) as $event
    | $jobs | split("\n")[] | select(. != "") | . as $job
    | ($row[$job] // [$job, "", "", ""]) as $r | ($event[$job] // {}) as $e
    | [$job, $r[1], ($r[2] | if . == "-" then "" else . end), $r[3], $e.dispatched, $e.kind, $e.project, $e.pr, $e.landed,
       $e.local, $e.check, $e.evidence]
    | map(. // "" | tostring | gsub("[\\x00-\\x1f]"; " ")) | join($us)' "$WORK/events" > "$WORK/facts"
}

cmd_refresh() {
  local older=0
  local -a fact
  if [ $# -gt 0 ]; then
    [ $# -eq 2 ] && [ "$1" = --if-older ] || usage "refresh takes only --if-older <seconds>"
    older=$2
    case "$older" in ''|*[!0-9]*) usage "--if-older needs a number of seconds" ;; esac
  fi
  [ -e "$ASKS" ] || exit 0
  prepare_write
  [ "$older" -eq 0 ] || [ "$(fm_path_age "$REFRESHED")" -ge "$older" ] || exit 0
  fm_lock_try_acquire "$REFRESH_LOCK" || { echo "fm-ask: another refresh is running" >&2; exit 0; }
  HELD+=("$REFRESH_LOCK")
  : > "$REFRESHED"
  # Only a well-formed job name is read; any other leaves its ask unmoved.
  read_asks '[.rows[] | select((.question_only | not) and .state != "stopped") | active[]
    | select(type == "string" and test("^[A-Za-z0-9_-][A-Za-z0-9._-]*$"))] | unique[]' > "$WORK/jobs" \
    || die "cannot read $ASKS"
  : > "$WORK/stages"
  if [ -s "$WORK/jobs" ]; then
    gather_facts || die "cannot gather what is known about the jobs"
    while IFS="$US" read -r -a fact; do
      printf '%s%s%s\n' "${fact[0]}" "$US" "$(job_stage "${fact[@]:0:12}" '' '' '' '' '' '' '' '' '' '' '' </dev/null)"
    done < "$WORK/facts" > "$WORK/stages"
  fi
  lock_asks
  # shellcheck disable=SC2016 # a jq program
  read_asks '
    ["asked", "job-made", "started", "merged", "live"] as $order
    | (reduce ($stages | split("\n")[] | select(. != "") | split($us)) as $s ({}; .[$s[0]] = {state: $s[1], proof: $s[2]})) as $stage
    | .reset as $reset
    | .rows[] | select((.question_only | not) and .state != "stopped") | . as $ask
    | (if active == [] then {state: "asked", proof: null}
       else [active[] | $stage[tostring] // {state: "unknown"}]
         | if any(.state == "unknown") then empty
           else map(. as $s | . + {rank: ($order | index($s.state))}) | (map(.rank) | min) as $low
             | map(select(.rank == $low)) | last
             | {state, proof: (if .rank >= 3 and .proof != "" then .proof else null end)} end
       end) as $new
    | select($reset[$ask.id] or $new.state != $ask.state or $new.proof != $ask.proof)
    | ({id: $ask.id} + $new | tojson),
      "#\($ask.id): \($ask.state) -> \($new.state)\(if $new.proof then " (\($new.proof))" else "" end)"' \
    --rawfile stages "$WORK/stages" --arg us "$US" > "$WORK/out" || die "cannot read $ASKS"
  grep -v '^#' "$WORK/out" > "$WORK/new"
  append_new || die "cannot write $ASKS"
  sed -n 's/^#//p' "$WORK/out"
}

command=${1:-}
[ $# -eq 0 ] || shift
case "$command" in
  -h|--help) sed -n '2,/^set -u$/{/^set -u$/d;s/^# \{0,1\}//;p;}' "$0"; exit 0 ;;
  add|link|question-only|stop|list|refresh) ;;
  '') usage ;;
  *) usage "there is no command $command" ;;
esac
command -v jq >/dev/null 2>&1 || die "jq is not installed, so the ask record cannot be read or written"
case "$command" in
  add) cmd_add "$@" ;;
  link) cmd_link "$@" ;;
  question-only) cmd_question_only "$@" ;;
  stop) cmd_stop "$@" ;;
  list) cmd_list "$@" ;;
  refresh) cmd_refresh "$@" ;;
esac
