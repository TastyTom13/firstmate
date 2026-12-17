#!/usr/bin/env bash
# Behavior tests for the context-budget estimator and its once-per-step nudge.
#
# Two layers:
#   ESTIMATOR - bin/fm-context-budget.sh reading a synthetic Claude transcript:
#               the usage-record path, the byte fallback, the verdict bands, and
#               the once-per-20-percent-step throttle with its session reset and
#               post-compaction step-down.
#   HOOK      - bin/fm-turnend-guard.sh printing that line exactly once from its
#               idle allow path, and staying silent whenever the moment is not a
#               low-disruption one (docs/configuration.md "Context budget nudge").
# All hermetic over temp dirs; no real agent session is invoked.
set -u

unset FM_CONTEXT_WINDOW FM_CONTEXT_BUDGET FM_CONTEXT_NUDGE_SUGGEST FM_CONTEXT_NUDGE_NOW \
  CLAUDE_CODE_AUTO_COMPACT_WINDOW

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BUDGET="$ROOT/bin/fm-context-budget.sh"
TMP_ROOT=$(fm_test_tmproot fm-context-budget)
fm_git_identity fmtest fmtest@example.invalid

# A transcript whose newest usage record carries exactly <tokens> of context.
# The older record deliberately carries a different total so a test that reads
# the wrong record cannot accidentally agree with the right one.
write_transcript() {  # <path> <tokens>
  local path=$1 tokens=$2
  mkdir -p "$(dirname "$path")"
  {
    printf '{"type":"user","message":{"role":"user","content":"hello"}}\n'
    printf '{"type":"assistant","message":{"usage":{"input_tokens":7,"cache_read_input_tokens":11,"cache_creation_input_tokens":0,"output_tokens":0}}}\n'
    printf 'not json at all\n'
    printf '{"type":"assistant","message":{"usage":{"input_tokens":1,"cache_read_input_tokens":%s,"cache_creation_input_tokens":0,"output_tokens":0}}}\n' \
      "$((tokens - 1))"
  } > "$path"
}

make_state() {  # <name>
  local state="$TMP_ROOT/$1/state"
  mkdir -p "$state"
  printf '%s\n' "$state"
}

# --- ESTIMATOR ---------------------------------------------------------------

test_percent_comes_from_the_newest_usage_record() {
  local t percent
  t="$TMP_ROOT/usage/transcript.jsonl"
  write_transcript "$t" 50000
  percent=$("$BUDGET" --transcript "$t" --window 200000 --percent) \
    || fail "estimator exited non-zero on a readable transcript"
  [ "$percent" = 25 ] || fail "expected 25 percent of a 200000 window, got $percent"
  pass "estimator: percentage comes from the newest usage record, not the first"
}

test_newest_usage_record_survives_tail_window() {
  local t percent
  t="$TMP_ROOT/usage-outside-tail/transcript.jsonl"
  write_transcript "$t" 50000
  printf '%s\n' '{"type":"user","message":{"role":"user","content":"later"}}' \
    '{"type":"user","message":{"role":"user","content":"later"}}' \
    '{"type":"user","message":{"role":"user","content":"later"}}' \
    '{"type":"user","message":{"role":"user","content":"later"}}' >> "$t"
  percent=$(FM_CONTEXT_TAIL_LINES=3 "$BUDGET" --transcript "$t" --window 200000 --percent) \
    || fail "estimator failed when widening beyond the tail window"
  [ "$percent" = 25 ] || fail "expected the older usage record to produce 25 percent, got $percent"
  pass "estimator: widens past a usage-free tail to find the newest usage record"
}

test_auto_detection_empty_projects_is_silent() {
  local projects slug out status
  projects="$TMP_ROOT/empty-projects"
  slug=$(printf '%s' "$TMP_ROOT" | tr '/.' '--')
  mkdir -p "$projects/$slug"
  printf 'unrelated file\n' > "$TMP_ROOT/unrelated.jsonl"
  status=0
  out=$(cd "$TMP_ROOT" && HOME="$TMP_ROOT" CLAUDE_PROJECTS_DIR="$projects" \
    "$BUDGET" --percent) || status=$?
  expect_code 1 "$status" "auto-detection with no transcript"
  [ -z "$out" ] || fail "empty projects must not select an unrelated file, got: $out"
  pass "estimator: empty auto-detection projects stay silent"
}

test_verdict_bands() {
  local t line
  t="$TMP_ROOT/bands/transcript.jsonl"

  write_transcript "$t" 78000   # 39 percent
  line=$("$BUDGET" --transcript "$t" --window 200000)
  assert_contains "$line" "39%" "39 percent line lost its percentage"
  assert_contains "$line" "quiet" "under 40 percent must read quiet"

  write_transcript "$t" 80000   # 40 percent
  line=$("$BUDGET" --transcript "$t" --window 200000)
  assert_contains "$line" "suggest /stow at the next quiet moment" \
    "40 percent must suggest /stow at the next quiet moment"

  write_transcript "$t" 120000  # 60 percent
  line=$("$BUDGET" --transcript "$t" --window 200000)
  assert_contains "$line" "suggest /stow at the next quiet moment" \
    "60 percent is still the next-quiet-moment band"

  write_transcript "$t" 122000  # 61 percent
  line=$("$BUDGET" --transcript "$t" --window 200000)
  assert_contains "$line" "suggest /stow now" "over 60 percent must suggest /stow now"

  pass "estimator: verdict bands are quiet under 40, next quiet moment to 60, now above 60"
}

test_byte_fallback_when_no_usage_record() {
  local t percent expected bytes
  t="$TMP_ROOT/fallback/transcript.jsonl"
  mkdir -p "$(dirname "$t")"
  : > "$t"
  # 40000 bytes with no usage record anywhere: bytes / 4 is the coarse estimate.
  head -c 40000 /dev/zero | tr '\0' 'x' > "$t"
  bytes=$(wc -c < "$t" | tr -d ' ')
  expected=$(( (bytes / 4) * 100 / 20000 ))
  percent=$("$BUDGET" --transcript "$t" --window 20000 --percent) \
    || fail "byte fallback exited non-zero"
  [ "$percent" = "$expected" ] || fail "byte fallback expected $expected percent, got $percent"
  pass "estimator: falls back to transcript bytes / 4 when no usage record is readable"
}

test_missing_transcript_is_silent() {
  local out status
  status=0
  out=$("$BUDGET" --transcript "$TMP_ROOT/absent/none.jsonl" 2>&1) || status=$?
  expect_code 1 "$status" "an unreadable transcript"
  [ -z "$out" ] || fail "an unreadable transcript must print nothing, got: $out"
  pass "estimator: an unreadable transcript prints nothing and exits 1"
}

test_window_source_precedence() {
  local t line
  t="$TMP_ROOT/window-source/transcript.jsonl"
  write_transcript "$t" 120000

  line=$(env -u FM_CONTEXT_WINDOW -u CLAUDE_CODE_AUTO_COMPACT_WINDOW "$BUDGET" --transcript "$t")
  assert_contains "$line" "60% of the 200k window (default)" "no setting must fall back to 200000"

  line=$(env -u FM_CONTEXT_WINDOW CLAUDE_CODE_AUTO_COMPACT_WINDOW=600000 "$BUDGET" --transcript "$t")
  assert_contains "$line" "20% of the 600k window (CLAUDE_CODE_AUTO_COMPACT_WINDOW)" \
    "the compaction window must be read when FM_CONTEXT_WINDOW is unset"

  line=$(env -u FM_CONTEXT_WINDOW CLAUDE_CODE_AUTO_COMPACT_WINDOW=lots "$BUDGET" --transcript "$t")
  assert_contains "$line" "(default)" "a non-numeric compaction window must be ignored"

  line=$(FM_CONTEXT_WINDOW=400000 CLAUDE_CODE_AUTO_COMPACT_WINDOW=600000 "$BUDGET" --transcript "$t")
  assert_contains "$line" "30% of the 400k window (FM_CONTEXT_WINDOW)" \
    "FM_CONTEXT_WINDOW must win over the compaction window"

  line=$(FM_CONTEXT_WINDOW=400000 "$BUDGET" --transcript "$t" --window 300000)
  assert_contains "$line" "40% of the 300k window (--window)" "--window must win over the environment"
  pass "estimator: window comes from --window, FM_CONTEXT_WINDOW, the compaction window, then 200000"
}

test_budget_bands_and_clamp() {
  local t line
  t="$TMP_ROOT/budget/transcript.jsonl"

  write_transcript "$t" 212000
  line=$(env -u FM_CONTEXT_BUDGET "$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "context 212k tokens, 35% of the 600k window (--window), 42% of the 500k budget - suggest /stow at the next quiet moment" \
    "the line must report tokens, window percent, budget percent, and the band"

  write_transcript "$t" 199999
  line=$("$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "- quiet" "one token under 40 percent of the budget must stay quiet"
  write_transcript "$t" 200000
  line=$("$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "at the next quiet moment" "40 percent of the budget must suggest"
  write_transcript "$t" 300000
  line=$("$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "at the next quiet moment" "60 percent of the budget is still the suggest band"
  write_transcript "$t" 300001
  line=$("$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "suggest /stow now" "past 60 percent of the budget must suggest now"

  write_transcript "$t" 150000
  line=$(FM_CONTEXT_NUDGE_SUGGEST=100000 FM_CONTEXT_NUDGE_NOW=140000 "$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "suggest /stow now" "token overrides must move the band thresholds"

  line=$(FM_CONTEXT_BUDGET=900000 "$BUDGET" --transcript "$t" --window 600000)
  assert_contains "$line" "25% of the 600k budget (budget 900k clamped to the window)" \
    "a budget above the window must clamp and say so"
  pass "estimator: budget bands sit at 40 and 60 percent of the budget, overridable, clamped to the window"
}

test_nudge_steps_follow_the_budget() {
  local state t out status
  state=$(make_state throttle-budget)
  t="$TMP_ROOT/throttle-budget/transcript.jsonl"
  write_transcript "$t" 212000
  out=$(FM_STATE_OVERRIDE="$state" "$BUDGET" --nudge --transcript "$t" --session s1 --window 600000) \
    || fail "42 percent of the budget must announce"
  assert_contains "$out" "suggest /stow at the next quiet moment" "budget nudge lost its verdict"
  assert_exact_line "$state/.context-budget-nudged" "s1 2 next" "the step must be budget percent / 20"
  status=0
  out=$(FM_STATE_OVERRIDE="$state" "$BUDGET" --nudge --transcript "$t" --session s1 --window 600000) || status=$?
  expect_code 1 "$status" "a repeated reading inside the same budget step"
  [ -z "$out" ] || fail "the same budget step must announce once, got: $out"
  pass "nudge: steps and the once-per-step throttle follow the budget"
}

# --- THROTTLE ----------------------------------------------------------------

nudge() {  # <state> <transcript> <session>
  FM_STATE_OVERRIDE="$1" "$BUDGET" --nudge --transcript "$2" --session "$3" --window 200000
}

test_nudge_is_quiet_below_forty_percent() {
  local state t out status
  state=$(make_state throttle-quiet)
  t="$TMP_ROOT/throttle-quiet/transcript.jsonl"
  write_transcript "$t" 78000
  status=0
  out=$(nudge "$state" "$t" s1) || status=$?
  expect_code 1 "$status" "a 39 percent session"
  [ -z "$out" ] || fail "under 40 percent must print nothing, got: $out"
  assert_absent "$state/.context-budget-nudged" "a quiet session must not record a step"
  pass "nudge: silent below 40 percent and records nothing"
}

test_nudge_announces_band_upgrade_at_sixty_one() {
  local state t out status
  state=$(make_state throttle-band)
  t="$TMP_ROOT/throttle-band/transcript.jsonl"

  write_transcript "$t" 120000
  out=$(nudge "$state" "$t" s1) || fail "60 percent must announce"
  assert_contains "$out" "at the next quiet moment" "60 percent lost its next-quiet verdict"
  assert_exact_line "$state/.context-budget-nudged" "s1 3 next" \
    "60 percent must record its verdict band"

  write_transcript "$t" 122000
  out=$(nudge "$state" "$t" s1) || fail "61 percent must announce its urgency upgrade"
  assert_contains "$out" "suggest /stow now" "61 percent lost its urgent verdict"

  status=0
  out=$(nudge "$state" "$t" s1) || status=$?
  expect_code 1 "$status" "a repeated 61 percent reading"
  [ -z "$out" ] || fail "the urgent band must announce only once, got: $out"
  pass "nudge: the 60-to-61 band upgrade is announced once"
}

test_nudge_reannounces_after_downward_band_change() {
  local state t out status
  state=$(make_state throttle-band-compaction)
  t="$TMP_ROOT/throttle-band-compaction/transcript.jsonl"

  write_transcript "$t" 130000
  nudge "$state" "$t" s1 >/dev/null || fail "65 percent must announce"
  write_transcript "$t" 120000
  status=0
  out=$(nudge "$state" "$t" s1) || status=$?
  expect_code 1 "$status" "a compaction to 60 percent"
  [ -z "$out" ] || fail "a downward band change must stay silent, got: $out"
  assert_exact_line "$state/.context-budget-nudged" "s1 3 next" \
    "compaction must record the lower urgency band"

  write_transcript "$t" 122000
  out=$(nudge "$state" "$t" s1) || fail "61 percent must reannounce after compaction"
  assert_contains "$out" "suggest /stow now" "the reannounced urgent verdict was lost"
  pass "nudge: a downward band change permits the next upward crossing"
}

test_nudge_announces_each_step_once() {
  local state t out status
  state=$(make_state throttle-steps)
  t="$TMP_ROOT/throttle-steps/transcript.jsonl"

  write_transcript "$t" 88000   # 44 percent, step 2
  out=$(nudge "$state" "$t" s1) || fail "the first crossing of step 2 must announce"
  assert_contains "$out" "suggest /stow at the next quiet moment" "step 2 line lost its verdict"

  write_transcript "$t" 100000  # 50 percent, still step 2
  status=0
  out=$(nudge "$state" "$t" s1) || status=$?
  expect_code 1 "$status" "a second turn inside the same step"
  [ -z "$out" ] || fail "the same step must announce at most once, got: $out"

  write_transcript "$t" 130000  # 65 percent, step 3
  out=$(nudge "$state" "$t" s1) || fail "crossing into step 3 must announce again"
  assert_contains "$out" "suggest /stow now" "step 3 line lost its verdict"

  pass "nudge: announces at most once per 20 percent step and again on the next step"
}

test_nudge_is_silent_when_state_cannot_be_written() {
  local state t out status
  state=$(make_state throttle-unwritable)
  t="$TMP_ROOT/throttle-unwritable/transcript.jsonl"
  write_transcript "$t" 88000
  chmod a-w "$state"
  status=0
  out=$(nudge "$state" "$t" s1) || status=$?
  chmod u+w "$state"
  expect_code 1 "$status" "a nudge with an unwritable state directory"
  [ -z "$out" ] || fail "an unwritable state directory must print nothing, got: $out"
  assert_absent "$state/.context-budget-nudged" \
    "an unwritable state directory must not record a step"
  pass "nudge: an unwritable state directory stays silent"
}

test_nudge_resets_for_a_new_session() {
  local state t out
  state=$(make_state throttle-session)
  t="$TMP_ROOT/throttle-session/transcript.jsonl"
  write_transcript "$t" 88000
  out=$(nudge "$state" "$t" s1) || fail "the first session must announce"
  [ -n "$out" ] || fail "the first session announced an empty line"
  out=$(nudge "$state" "$t" s2) || fail "a different session id must announce again"
  assert_contains "$out" "suggest /stow" "the new session's line lost its verdict"
  pass "nudge: a different session id starts its own step count"
}

test_nudge_steps_down_after_compaction() {
  local state t out status
  state=$(make_state throttle-compact)
  t="$TMP_ROOT/throttle-compact/transcript.jsonl"

  write_transcript "$t" 130000  # 65 percent, step 3
  nudge "$state" "$t" s1 >/dev/null || fail "step 3 must announce"

  write_transcript "$t" 40000   # 20 percent after compaction, step 1
  status=0
  out=$(nudge "$state" "$t" s1) || status=$?
  expect_code 1 "$status" "the turn right after compaction"
  [ -z "$out" ] || fail "a shrunken context must stay silent, got: $out"
  assert_exact_line "$state/.context-budget-nudged" "s1 1 quiet" \
    "compaction must rewrite the recorded step down"

  write_transcript "$t" 88000   # 44 percent again, step 2
  out=$(nudge "$state" "$t" s1) || fail "step 2 must announce again after a compaction reset"
  assert_contains "$out" "suggest /stow" "the post-compaction line lost its verdict"

  pass "nudge: compaction steps the record down and the next real crossing announces again"
}

# --- HOOK --------------------------------------------------------------------

install_guard_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin" "$dir/state"
  for f in fm-turnend-guard.sh fm-context-budget.sh fm-primary-scope-lib.sh \
           fm-supervision-lib.sh fm-wake-lib.sh fm-hook-host-lib.sh \
           fm-session-lock-lib.sh fm-cursor-lib.sh fm-path-lib.sh fm-omp-process-lib.sh \
           fm-agy-process-lib.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/$f"
  done
  chmod +x "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-context-budget.sh"
}

make_primary_dir() {  # <dir> <transcript-tokens>
  local dir=$1 tokens=$2
  mkdir -p "$dir"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  write_transcript "$dir/transcript.jsonl" "$tokens"
  printf '%s\n' "$dir"
}

run_claude_stop() {  # <dir>
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":false,"session_id":"hook-s1","transcript_path":"%s/transcript.jsonl"}' "$home" \
    | CLAUDECODE=1 FM_HOME="$home" FM_CONTEXT_WINDOW=200000 \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1
}

run_default_stop() {  # <dir>
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":false,"session_id":"hook-s1","transcript_path":"%s/transcript.jsonl"}' "$home" \
    | CLAUDECODE=1 FM_HOME="$home" FM_CONTEXT_WINDOW=200000 \
      bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

test_hook_prints_the_suggestion_once_on_an_idle_turn_end() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-idle" 130000)

  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 2 "$status" "an idle Claude turn end above the nudge threshold"
  assert_contains "$out" "suggest /stow now" "the turn-end nudge lost its verdict"

  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 0 "$status" "the next idle Claude turn end inside the same step"
  [ -z "$out" ] || fail "the guard must nudge at most once per step, got: $out"

  pass "hook: an idle Claude turn end prints the suggestion once per step"
}

test_hook_is_silent_below_the_threshold() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-below" 40000)
  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 0 "$status" "an idle Claude turn end at 20 percent"
  [ -z "$out" ] || fail "a 20 percent session must end its turn silently, got: $out"
  pass "hook: no suggestion below 40 percent of the context window"
}

test_hook_stays_silent_when_the_moment_is_not_quiet() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-busy" 130000)

  printf '1\t1\tcheck\tk\tpayload\n' > "$dir/state/.wake-queue"
  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 0 "$status" "a turn end with a wake in hand"
  [ -z "$out" ] || fail "a queued wake must suppress the nudge, got: $out"
  rm -f "$dir/state/.wake-queue"

  : > "$dir/state/task1.meta"
  printf 'working: on it\n' > "$dir/state/task1.status"
  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 2 "$status" "a turn end with a live task record"
  assert_not_contains "$out" "suggest /stow" "a task status record must suppress the nudge"
  rm -f "$dir/state/task1.meta" "$dir/state/task1.status"

  mkdir -p "$dir/state/inbox"
  printf 'captain note\n' > "$dir/state/inbox/n1.note"
  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 0 "$status" "a turn end with a captain note still waiting"
  [ -z "$out" ] || fail "an unhandled captain note must suppress the nudge, got: $out"
  rm -rf "$dir/state/inbox"

  : > "$dir/state/.afk"
  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 0 "$status" "a turn end while away mode is on"
  [ -z "$out" ] || fail "away mode must suppress the nudge, got: $out"
  rm -f "$dir/state/.afk"

  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 2 "$status" "the first genuinely quiet turn end afterwards"
  assert_contains "$out" "suggest /stow" "the deferred nudge lost its verdict"

  pass "hook: the nudge waits for a low-disruption moment and then lands"
}

test_hook_ignores_persistent_reply_log() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-reply-log" 130000)
  printf 'reply history\n' > "$dir/state/parent-replies.status"
  status=0
  out=$(run_claude_stop "$dir") || status=$?
  expect_code 2 "$status" "an idle turn end with only a persistent reply log"
  assert_contains "$out" "suggest /stow" "a persistent reply log must not suppress the nudge"
  pass "hook: persistent parent replies do not count as active task status"
}

test_hook_nudges_only_in_claude_mode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-other-harness" 130000)
  status=0
  out=$(run_default_stop "$dir") || status=$?
  expect_code 0 "$status" "an idle turn end on a non-Claude harness"
  [ -z "$out" ] || fail "only the Claude Stop hook prints the nudge, got: $out"
  assert_absent "$dir/state/.context-budget-nudged" \
    "a non-Claude turn end must not consume a step"
  pass "hook: only the Claude Stop path prints the suggestion"
}

test_percent_comes_from_the_newest_usage_record
test_newest_usage_record_survives_tail_window
test_auto_detection_empty_projects_is_silent
test_verdict_bands
test_byte_fallback_when_no_usage_record
test_missing_transcript_is_silent
test_window_source_precedence
test_budget_bands_and_clamp
test_nudge_steps_follow_the_budget
test_nudge_is_quiet_below_forty_percent
test_nudge_announces_band_upgrade_at_sixty_one
test_nudge_reannounces_after_downward_band_change
test_nudge_announces_each_step_once
test_nudge_resets_for_a_new_session
test_nudge_is_silent_when_state_cannot_be_written
test_nudge_steps_down_after_compaction
test_hook_prints_the_suggestion_once_on_an_idle_turn_end
test_hook_is_silent_below_the_threshold
test_hook_stays_silent_when_the_moment_is_not_quiet
test_hook_ignores_persistent_reply_log
test_hook_nudges_only_in_claude_mode
