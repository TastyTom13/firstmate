#!/usr/bin/env bash
# Behavior tests for the ask record (docs/ask-record.md): bin/fm-ask.sh, which
# owns data/asks.jsonl, and bin/fm-ask-hook.sh, the prompt-submit hook that
# saves the captain's own messages. The turn-end report and the session-start
# list are covered in tests/fm-turnend-guard.test.sh and
# tests/fm-session-start.test.sh.
#
# Hermetic: the task list, GitHub, and web reads are fakes on PATH, and every
# home is a temp directory.
# shellcheck disable=SC2016 # single-quoted jq programs expand nothing in bash
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-ask)
trap fm_test_cleanup EXIT
FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
PR=https://github.com/acme/app/pull/7
PR2=https://github.com/acme/app/pull/8
PAGE=https://app.example/version

# tasks-axi prints the rows of $FAKE_DIR/rows-<state> in its own list shape.
cat > "$FAKEBIN/tasks-axi" <<'SH'
#!/usr/bin/env bash
[ ! -e "$FAKE_DIR/tasks-broken" ] || { echo 'error: cannot read' >&2; exit 1; }
[ "$1" = list ] || exit 1
state=
while [ $# -gt 0 ]; do [ "$1" = --state ] && state=$2; shift; done
printf 'count: 1\ntasks[1]{id,state,kind,repo,title,links}:\n'
cat "$FAKE_DIR/rows-$state" 2>/dev/null
exit 0
SH
# gh says MERGED for the pull requests listed in $FAKE_DIR/merged.
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >> "$FAKE_DIR/calls"
[ ! -e "$FAKE_DIR/gh-broken" ] || exit 1
if grep -qxF -- "$3" "$FAKE_DIR/merged" 2>/dev/null; then echo MERGED; else echo OPEN; fi
SH
# curl succeeds for the addresses listed in $FAKE_DIR/pages.
cat > "$FAKEBIN/curl" <<'SH'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$FAKE_DIR/calls"
for last; do :; done
grep -qxF -- "$last" "$FAKE_DIR/pages" 2>/dev/null
SH
chmod +x "$FAKEBIN"/*

make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/fake"
  printf '# Backlog\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

ask() {  # <home> <args...>
  local home=$1
  shift
  FAKE_DIR="$home/fake" FM_HOME="$home" PATH="$FAKEBIN:$PATH" "$ROOT/bin/fm-ask.sh" "$@"
}

field() {  # <home> <id> <jq path>
  jq -rs --arg id "$2" "map(select(.id == \$id)) | add | $3" "$1/data/asks.jsonl"
}

row() {  # <home> <state> <id> [<kind>] [<links>]
  printf '  %s,%s,%s,app,"A title",%s\n' "$3" "$2" "${4:-ship}" "${5:-none}" >> "$1/fake/rows-$2"
}

event() {  # <home> <json members>
  printf '{"v":1,%s}\n' "$2" >> "$1/data/fleet-ledger.jsonl"
}

# One ask linked to job-1, which the task list knows.
linked_ask() {  # <home>
  local id
  printf -- '- [ ] job-1 - A title\n' >> "$1/data/backlog.md"
  id=$(printf 'make it so' | ask "$1" add --source chat) || fail "add failed"
  ask "$1" link "$id" job-1 >/dev/null || fail "link failed"
  printf '%s\n' "$id"
}

test_add_keeps_the_words_unchanged() {
  local home id words
  home=$(make_home add)
  words=$'  Fix "this" \\ and\n\n\tthat, café 🎵  \n'
  id=$(printf '%s' "$words" | ask "$home" add --source chat) || fail "add failed"
  [ "$(wc -l < "$home/data/asks.jsonl" | tr -d ' ')" = 1 ] || fail "one ask must be one line"
  jq -e --arg id "$id" --arg words "$words" '
    .id == $id and .words == $words and .source == "chat" and .question_only == false
    and .jobs == [] and .state == "asked" and .stopped_reason == null and .proof == null
    and (.at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$"))
    and (keys | length) == 9' "$home/data/asks.jsonl" >/dev/null \
    || fail "the record is not the shared format: $(cat "$home/data/asks.jsonl")"
  [ "$(stat -c %a "$home/data/asks.jsonl" 2>/dev/null || stat -f %Lp "$home/data/asks.jsonl")" = 600 ] \
    || fail "the captain's words must be readable by their owner only"
  pass "add saves the captain's words unchanged, in the shared one-line format"
}

test_add_refuses_what_is_not_an_ask() {
  local home
  home=$(make_home add-refuse)
  printf ' \n\t' | ask "$home" add --source chat >/dev/null 2>&1; expect_code 2 "$?" "blank words"
  printf 'x' | ask "$home" add --source mail >/dev/null 2>&1; expect_code 2 "$?" "unknown source"
  printf 'x' | ask "$home" add >/dev/null 2>&1; expect_code 2 "$?" "missing source"
  [ ! -e "$home/data/asks.jsonl" ] || fail "a refused add wrote a record"
  pass "add refuses blank words and an unknown source"
}

test_add_key_saves_one_message_once() {
  local home a b c
  home=$(make_home add-key)
  a=$(printf 'first' | ask "$home" add --source chat --key turn-1)
  b=$(printf 'first' | ask "$home" add --source chat --key turn-1)
  c=$(printf 'second' | ask "$home" add --source chat --key turn-1)
  assert_equals "$a" "$b" "the same message under one key must return the same ask"
  assert_not_equals "$a" "$c" "a second message in one turn must be its own ask"
  printf 'yes' | ask "$home" add --source chat >/dev/null
  printf 'yes' | ask "$home" add --source chat >/dev/null
  [ "$(wc -l < "$home/data/asks.jsonl" | tr -d ' ')" = 4 ] || fail "expected four asks"
  pass "add saves one delivered message once, and never merges two messages"
}

test_parallel_adds_lose_nothing() {
  local home i pids=
  home=$(make_home parallel)
  for i in 1 2 3 4 5 6 7 8; do
    printf 'ask %s' "$i" | ask "$home" add --source card >/dev/null & pids="$pids $!"
  done
  for i in $pids; do wait "$i" || fail "a parallel add failed"; done
  assert_equals 8 "$(jq -r .words "$home/data/asks.jsonl" | sort -u | wc -l | tr -d ' ')" "parallel adds lost an ask"
  pass "asks saved at the same moment are all kept"
}

test_link_question_only_and_stop() {
  local home id
  home=$(make_home verbs)
  id=$(linked_ask "$home")
  assert_equals "job-made [\"job-1\"]" "$(field "$home" "$id" '"\(.state) \(.jobs | tojson)"')" "link must record the job"
  ask "$home" link "$id" job-1 >/dev/null || fail "relinking failed"
  assert_equals 1 "$(field "$home" "$id" '.jobs | length')" "a job must be linked once"
  ask "$home" link "$id" no-such-job >/dev/null 2>&1; expect_code 1 "$?" "a job that does not exist"
  ask "$home" link ask-nope job-1 >/dev/null 2>&1; expect_code 1 "$?" "an ask that does not exist"
  ask "$home" question-only "$id" >/dev/null 2>&1; expect_code 1 "$?" "question-only on an ask with a job"
  ask "$home" stop "$id" >/dev/null 2>&1; expect_code 2 "$?" "stop without a reason"
  ask "$home" stop "$id" --reason ' ' >/dev/null 2>&1; expect_code 2 "$?" "stop with a blank reason"
  ask "$home" stop "$id" --reason 'captain changed the plan' >/dev/null || fail "stop failed"
  assert_equals "stopped captain changed the plan" "$(field "$home" "$id" '"\(.state) \(.stopped_reason)"')" "stop must keep its reason"
  ask "$home" link "$id" job-1 >/dev/null || fail "link did not reopen a stopped ask"
  assert_equals "job-made null" "$(field "$home" "$id" '"\(.state) \(.stopped_reason)"')" "linking must reopen a stopped ask"
  id=$(printf 'why?' | ask "$home" add --source chat)
  ask "$home" question-only "$id" >/dev/null || fail "question-only failed"
  assert_equals true "$(field "$home" "$id" .question_only)" "question-only must be recorded"
  pass "link, question-only, and stop record firstmate's part and refuse what is not true"
}

test_no_command_sets_a_finished_state() {
  local home id before word
  home=$(make_home by-hand)
  id=$(linked_ask "$home")
  before=$(cat "$home/data/asks.jsonl")
  for word in merged live "done" started; do
    ask "$home" "$word" "$id" >/dev/null 2>&1; expect_code 2 "$?" "the $word command"
    ask "$home" link "$id" job-1 --state "$word" >/dev/null 2>&1; expect_code 2 "$?" "link --state $word"
    printf 'x' | ask "$home" add --source chat --state "$word" >/dev/null 2>&1; expect_code 2 "$?" "add --state $word"
  done
  assert_equals "$before" "$(cat "$home/data/asks.jsonl")" "a refused command changed the record"
  jq -c '.state = "live" | .proof = "https://made.up"' "$home/data/asks.jsonl" > "$home/x" && mv "$home/x" "$home/data/asks.jsonl"
  row "$home" queued job-1
  ask "$home" refresh >/dev/null || fail "refresh failed"
  assert_equals "job-made null" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "refresh must undo a hand-written finish"
  pass "no command sets merged, live, or done, and refresh undoes a hand-written one"
}

test_refresh_walks_the_states() {
  local home id out
  home=$(make_home walk)
  id=$(linked_ask "$home")
  row "$home" queued job-1
  ask "$home" refresh >/dev/null || fail "refresh failed"
  assert_equals job-made "$(field "$home" "$id" .state)" "a queued job"
  rm "$home/fake/rows-queued"; row "$home" in_flight job-1
  event "$home" "\"ts\":10,\"event\":\"task.dispatched\",\"task\":\"job-1\",\"kind\":\"ship\",\"project\":\"app\""
  ask "$home" refresh >/dev/null
  assert_equals started "$(field "$home" "$id" .state)" "a job under way"
  event "$home" "\"ts\":20,\"event\":\"task.pr_ready\",\"task\":\"job-1\",\"pr\":\"$PR\""
  event "$home" "\"ts\":30,\"event\":\"task.merged\",\"task\":\"job-1\",\"via\":\"pr\",\"pr\":\"$PR\""
  ask "$home" refresh >/dev/null
  assert_equals started "$(field "$home" "$id" .state)" "GitHub, not the local record, decides that a change merged"
  printf '%s\n' "$PR" > "$home/fake/merged"
  out=$(ask "$home" refresh)
  assert_contains "$out" "$id: started -> merged" "refresh must report what moved"
  assert_equals "merged $PR" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "a merged change"
  event "$home" "\"ts\":40,\"event\":\"item.live\",\"task\":\"job-1\",\"evidence\":\"rebuilt, all good\""
  ask "$home" refresh >/dev/null
  assert_equals merged "$(field "$home" "$id" .state)" "a claim without a page or file is not proof"
  event "$home" "\"ts\":41,\"event\":\"item.live\",\"task\":\"job-1\",\"evidence\":\"see $PR\""
  ask "$home" refresh >/dev/null
  assert_equals merged "$(field "$home" "$id" .state)" "the merged change itself does not prove live"
  event "$home" "\"ts\":42,\"event\":\"item.live\",\"task\":\"job-1\",\"evidence\":\"$PAGE reports build 9.\""
  ask "$home" refresh >/dev/null
  assert_equals merged "$(field "$home" "$id" .state)" "a page that does not open is not proof"
  printf '%s\n' "$PAGE" > "$home/fake/pages"
  ask "$home" refresh >/dev/null
  assert_equals "live $PAGE" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "a done check whose page opens"
  : > "$home/fake/calls"
  ask "$home" refresh >/dev/null
  [ ! -s "$home/fake/calls" ] || fail "proven work was asked for again: $(cat "$home/fake/calls")"
  event "$home" "\"ts\":50,\"event\":\"check.failed\",\"task\":\"job-1\",\"check\":\"c\",\"evidence\":\"broken\""
  ask "$home" refresh >/dev/null
  assert_equals merged "$(field "$home" "$id" .state)" "a later failed check takes live away"
  pass "refresh derives each state from the task list, GitHub, and an opened done check"
}

test_an_ask_is_only_as_far_as_its_slowest_job() {
  local home id
  home=$(make_home slowest)
  id=$(linked_ask "$home")
  printf -- '- [ ] job-2 - B title\n' >> "$home/data/backlog.md"
  ask "$home" link "$id" job-2 >/dev/null || fail "second link failed"
  row "$home" "done" job-1 ship "\"pr:$PR\""
  row "$home" queued job-2
  printf '%s\n%s\n' "$PR" "$PR2" > "$home/fake/merged"
  ask "$home" refresh >/dev/null
  assert_equals "job-made null" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "half done is not done"
  rm "$home/fake/rows-queued"; row "$home" "done" job-2 ship "\"pr:$PR2\""
  ask "$home" refresh >/dev/null
  assert_equals merged "$(field "$home" "$id" .state)" "both jobs merged"
  pass "an ask with two jobs is only as far as the slower one"
}

test_refresh_reads_reports_and_local_landings() {
  local home id
  home=$(make_home others)
  id=$(linked_ask "$home")
  mkdir -p "$home/data/job-1"; printf 'findings\n' > "$home/data/job-1/report.md"
  row "$home" in_flight job-1 scout
  ask "$home" refresh >/dev/null
  assert_equals started "$(field "$home" "$id" .state)" "a report still being written"
  rm "$home/fake/rows-in_flight"; row "$home" "done" job-1 scout '"report:data/job-1/report.md"'
  ask "$home" refresh >/dev/null
  assert_equals "live data/job-1/report.md" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "a delivered report"

  home=$(make_home closed); id=$(linked_ask "$home")
  row "$home" "done" job-1
  ask "$home" refresh >/dev/null
  assert_equals started "$(field "$home" "$id" .state)" "a job closed without proof is not finished"
  event "$home" "\"ts\":9,\"event\":\"task.dispatched\",\"task\":\"job-1\",\"kind\":\"ship\",\"project\":\"app\""
  event "$home" "\"ts\":10,\"event\":\"task.merged\",\"task\":\"job-1\",\"via\":\"local\""
  ask "$home" refresh >/dev/null
  assert_equals "merged projects/app" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "a local landing"
  pass "refresh finishes an investigation by its report and a local landing by its record"
}

test_refresh_never_guesses_on_a_failed_read() {
  local home id
  home=$(make_home failed-read)
  id=$(linked_ask "$home")
  row "$home" "done" job-1 ship "\"pr:$PR\""
  printf '%s\n' "$PR" > "$home/fake/merged"
  ask "$home" refresh >/dev/null
  assert_equals merged "$(field "$home" "$id" .state)" "setup"
  rm "$home/state/.ask-proofs"
  : > "$home/fake/gh-broken"
  ask "$home" refresh >/dev/null
  assert_equals "merged $PR" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "GitHub not answering must change nothing"
  : > "$home/fake/tasks-broken"
  ask "$home" refresh >/dev/null 2>&1; expect_code 1 "$?" "an unreadable task list"
  assert_equals merged "$(field "$home" "$id" .state)" "an unreadable task list must change nothing"
  pass "refresh keeps the last proven state when a source cannot be read"
}

test_other_writers_lines_and_members_survive() {
  local home id before out
  home=$(make_home others-lines)
  id=$(linked_ask "$home")
  {
    printf '{"id":"card-1","at":"2026-12-01T00:00:00Z","source":"card","words":"from a card","about":"Card title"}\n'
    printf '{"id":"card-1","someday":{"a":1}}\n'
    printf '{"kind":"a line this script does not know"}\n'
    printf '{"id":"broken'
  } >> "$home/data/asks.jsonl"
  before=$(cat "$home/data/asks.jsonl")
  row "$home" in_flight job-1
  printf 'second' | ask "$home" add --source card >/dev/null || fail "add failed on a damaged file"
  ask "$home" link card-1 job-1 >/dev/null || fail "a card ask with only the shared members must be linkable"
  ask "$home" refresh >/dev/null || fail "refresh failed on a damaged file"
  ask "$home" stop "$id" --reason x >/dev/null
  assert_equals "$before" "$(head -c "${#before}" "$home/data/asks.jsonl")" "a line that was already there was changed"
  assert_equals 'started Card title {"a":1}' "$(grep -v broken "$home/data/asks.jsonl" \
    | jq -rs 'map(select(.id == "card-1")) | add | "\(.state) \(.about) \(.someday | tojson)"')" "a later line must override and keep the rest"
  out=$(ask "$home" list --open)
  assert_contains "$out" "2 lines cannot be read" "the list must say that lines cannot be read"
  assert_contains "$out" "second" "an ask added after an unfinished line must be readable"
  pass "every line and member another writer put in the record survives"
}

test_not_what_i_asked_opens_the_ask_again() {
  local home id
  home=$(make_home reopen)
  id=$(linked_ask "$home")
  row "$home" "done" job-1 ship "\"pr:$PR\""
  printf '%s\n' "$PR" > "$home/fake/merged"; printf '%s\n' "$PAGE" > "$home/fake/pages"
  event "$home" "\"ts\":42,\"event\":\"item.live\",\"task\":\"job-1\",\"evidence\":\"$PAGE\""
  ask "$home" refresh >/dev/null
  assert_equals live "$(field "$home" "$id" .state)" "setup"
  jq -cn --arg id "$id" '{id: $id, reopen_at: "2026-12-30T10:00:00Z", reopen_jobs: ["job-1"]}' >> "$home/data/asks.jsonl"
  assert_equals "$id" "$(ask "$home" list --no-job | cut -f1)" "a reopened ask needs a new job at once"
  ask "$home" refresh >/dev/null
  assert_equals "asked null" "$(field "$home" "$id" '"\(.state) \(.proof)"')" "the rejected job must not finish the ask again"
  ask "$home" link "$id" job-1 >/dev/null 2>&1; expect_code 1 "$?" "linking the rejected job again"
  printf -- '- [ ] job-2 - B title\n' >> "$home/data/backlog.md"; row "$home" in_flight job-2
  ask "$home" link "$id" job-2 >/dev/null || fail "a new job must be linkable"
  ask "$home" refresh >/dev/null
  assert_equals "started" "$(field "$home" "$id" .state)" "only the new job counts"
  jq -cn --arg id "$id" '{id: $id, reopen_at: "2026-12-31T10:00:00Z", reopen_jobs: ["job-1", "job-2"]}' >> "$home/data/asks.jsonl"
  assert_equals "$id" "$(ask "$home" list --no-job | cut -f1)" "an ask can be reopened twice"
  pass "a reopen line opens the ask again until a new job answers it"
}

test_list_open_shows_words_and_order() {
  local home old id out q
  home=$(make_home list)
  out=$(ask "$home" list --open); assert_equals "" "$out" "a home with no record prints nothing"
  id=$(linked_ask "$home")
  old=$(printf 'line one\nline two' | ask "$home" add --source card)
  q=$(printf 'just asking' | ask "$home" add --source chat); ask "$home" question-only "$q" >/dev/null
  out=$(ask "$home" list --open)
  assert_contains "$out" "2 open, 1 with no job" "the counts must stand on top"
  assert_contains "$out" $'line one\n  line two' "the words must be shown as written"
  assert_not_contains "$out" "just asking" "a question is not an open ask"
  [ "$(printf '%s\n' "$out" | grep -n "$old" | cut -d: -f1)" -lt "$(printf '%s\n' "$out" | grep -n "$id" | cut -d: -f1)" ] \
    || fail "an ask with no job must stand above one that has a job"
  assert_equals "$old" "$(ask "$home" list --no-job | cut -f1)" "--no-job must name exactly the asks nobody picked up"
  assert_contains "$(ask "$home" list)" "just asking" "list without a filter shows every ask"
  ask "$home" stop "$id" --reason x >/dev/null; ask "$home" stop "$old" --reason x >/dev/null
  assert_equals "OPEN ASKS: none" "$(ask "$home" list --open)" "nothing open must be said"
  pass "list --open shows the captain's words, with unpicked asks on top"
}

test_list_max_bytes_is_a_hard_bound_that_counts_what_it_hides() {
  local home i out shown bytes
  home=$(make_home bound)
  for i in $(seq 1 60); do
    jq -cn --arg i "$i" '{id: "ask-\($i)", at: "2026-12-01T00:00:00Z", source: "chat", words: ("é\($i) " * 300),
      question_only: false, jobs: [], state: "asked", stopped_reason: null, proof: null}'
  done > "$home/data/asks.jsonl"
  for bytes in 1500 4000 9000; do
    out=$(ask "$home" list --open --max-bytes "$bytes")
    [ "$(printf '%s\n' "$out" | wc -c)" -le "$bytes" ] || fail "the list passed its $bytes byte bound"
    shown=$(printf '%s\n' "$out" | grep -c '^- ask-')
    [ "$shown" -gt 3 ] || fail "only $shown asks fit in $bytes bytes"
    assert_contains "$out" "$((60 - shown)) more open asks are not shown" "the hidden asks must be counted"
  done
  pass "list --max-bytes never passes its bound and counts what it leaves out"
}

test_refresh_if_older_and_single_flight() {
  local home
  home=$(make_home cadence)
  linked_ask "$home" >/dev/null
  row "$home" in_flight job-1 ship "\"pr:$PR\""
  ask "$home" refresh >/dev/null
  : > "$home/fake/calls"
  ask "$home" refresh --if-older 600 >/dev/null || fail "a refresh that is not due must succeed"
  [ ! -s "$home/fake/calls" ] || fail "a refresh that is not due asked GitHub"
  touch -t 202001010000 "$home/state/.ask-refreshed"
  ask "$home" refresh --if-older 600 >/dev/null
  assert_grep "gh pr view $PR" "$home/fake/calls" "a due refresh must ask GitHub"
  pass "refresh --if-older runs only when the last one is old enough"
}

# --- the prompt-submit hook ---------------------------------------------------

PRIMARY="$TMP_ROOT/primary"
mkdir -p "$PRIMARY"
git init -q "$PRIMARY"
: > "$PRIMARY/AGENTS.md"
ln -s "$ROOT/bin" "$PRIMARY/bin"

hook() {  # <home> <prompt> [<extra jq>]
  jq -cn --arg p "$2" "{hook_event_name: \"UserPromptSubmit\", prompt_id: \"turn-1\", prompt: \$p} ${3:-}" \
    | FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$1" "$ROOT/bin/fm-ask-hook.sh"
}

test_hook_saves_the_captains_messages() {
  local home out words
  home=$(make_home hook)
  words=$'Do this\nand that \n'
  out=$(hook "$home" "$words"); expect_code 0 "$?" "the hook"
  jq -e --arg w "$words" '.words == $w and .source == "chat"' "$home/data/asks.jsonl" >/dev/null \
    || fail "the hook changed the words"
  assert_contains "$out" "$(jq -r .id "$home/data/asks.jsonl")" "the hook must hand firstmate the ask's id"
  assert_contains "$out" "question-only" "the hook must say how to close a plain question"
  hook "$home" "$words" >/dev/null
  hook "$home" "a second message in the same turn" >/dev/null
  assert_equals 2 "$(wc -l < "$home/data/asks.jsonl" | tr -d ' ')" "one record per message, also when two share a turn"
  pass "the hook saves each captain message once, unchanged, and hands over its id"
}

test_hook_ignores_machine_messages() {
  local home bell text mark=$'\xE2\x81\xA3'
  home=$(make_home machine)
  bell=$(printf 'wake' | FM_HOME="$home" "$ROOT/bin/fm-operational-input.sh" record watcher)
  for text in "$bell" "${mark}FIRSTMATE_OP: v1 watcher: wake" "FIRSTMATE_OP: v1 watcher: wake" \
    "${mark}Supervisor escalate (1 item): x" "[fm-from-firstmate]${mark}please look" "[fm-from-firstmate]please look" \
    $'<task-notification>\n<task-id>x</task-id>\n</task-notification>' \
    ": Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 'mate.inbox' steering inbox, read and act." '  '; do
    assert_equals "" "$(hook "$home" "$text")" "the hook answered a machine message: $text"
  done
  hook "$home" "cursor copy" '+ {cursor_version: "1"}' >/dev/null
  hook "$home" "not a prompt" '+ {hook_event_name: "Stop"}' >/dev/null
  FM_TASK_ID=t hook "$home" "a worker's instructions" >/dev/null
  [ ! -e "$home/data/asks.jsonl" ] || fail "a machine message was saved: $(cat "$home/data/asks.jsonl")"
  hook "$home" "why did I get a <task-notification>?" >/dev/null
  assert_equals 1 "$(wc -l < "$home/data/asks.jsonl" | tr -d ' ')" "a message that only mentions a machine word is the captain's"
  pass "the hook drops notifications, operational input, and worker sessions"
}

test_hook_says_so_when_an_ask_is_not_saved() {
  local home out
  home=$(make_home unsaved)
  mkdir "$home/data/asks.jsonl"
  out=$(hook "$home" "do it" 2>/dev/null); expect_code 0 "$?" "a failed save must never block the captain's message"
  assert_contains "$out" "NOT SAVED" "a failed save must be said out loud"
  pass "the hook reports a failed save and never blocks the message"
}

test_documented_snippet_runs_the_hook() {
  local home command
  home=$(make_home snippet)
  command=$(awk '/^```json$/ { on = 1; next } /^```$/ { on = 0 } on' "$ROOT/docs/ask-record.md" \
    | jq -rs '[.[] | .hooks?.UserPromptSubmit[]?.hooks[]?.command] | first') || fail "the snippet is not valid JSON"
  jq -cn '{hook_event_name: "UserPromptSubmit", prompt: "from the snippet"}' \
    | env -u GROK_AGENT -u GROK_HOOK_EVENT FM_ROOT_OVERRIDE="$PRIMARY" FM_HOME="$home" CLAUDE_PROJECT_DIR="$PRIMARY" \
      sh -c "$command" >/dev/null || fail "the documented snippet failed"
  assert_equals "from the snippet" "$(jq -r .words "$home/data/asks.jsonl")" "the documented snippet must save the message"
  pass "the documented settings snippet saves a message"
}

test_add_keeps_the_words_unchanged
test_add_refuses_what_is_not_an_ask
test_add_key_saves_one_message_once
test_parallel_adds_lose_nothing
test_link_question_only_and_stop
test_no_command_sets_a_finished_state
test_refresh_walks_the_states
test_an_ask_is_only_as_far_as_its_slowest_job
test_refresh_reads_reports_and_local_landings
test_refresh_never_guesses_on_a_failed_read
test_other_writers_lines_and_members_survive
test_not_what_i_asked_opens_the_ask_again
test_list_open_shows_words_and_order
test_list_max_bytes_is_a_hard_bound_that_counts_what_it_hides
test_refresh_if_older_and_single_flight
test_hook_saves_the_captains_messages
test_hook_ignores_machine_messages
test_hook_says_so_when_an_ask_is_not_saved
test_documented_snippet_runs_the_hook
