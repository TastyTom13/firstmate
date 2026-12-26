#!/usr/bin/env bash
# Regression coverage for bin/fm-fleet-snapshot.sh --contribution-input:
# a failing final jq assembly must exit non-zero instead of exiting 0 with
# empty output (issue #5349).
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-fleet-snapshot-contribution-input)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

make_home() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  printf '%s\n' "$home"
}

write_backlog() {  # <home>
  printf '%s\n' '## In flight' \
    '- [ ] task-1 - Test task (repo: alpha) (kind: ship) (priority: 2) (since 2026-07-07)' \
    > "$1/data/backlog.md"
}

# A fake jq that fails only for the final contribution-input assembly call
# (identified by the exact program text), passing every other invocation
# through to the real jq. Proves the script propagates that failure as a
# non-zero exit instead of the pre-fix behavior of exiting 0 with a broken
# result.
make_failing_assembly_jq_fakebin() {  # <dir>
  local fb real_jq
  fb=$(fm_fakebin "$1")
  real_jq=$(command -v jq) || fail "real jq not found to wrap"
  cat > "$fb/jq" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    *'backlog:\$backlog[0],tasks:\$tasks[0]'*)
      echo "jq: simulated contribution-input assembly failure" >&2
      exit 5
      ;;
  esac
done
exec "$real_jq" "\$@"
SH
  chmod +x "$fb/jq"
  printf '%s\n' "$fb"
}

test_contribution_input_propagates_jq_failure() {
  local home fakebin out status
  home=$(make_home jq-failure)
  write_backlog "$home"
  fakebin=$(make_failing_assembly_jq_fakebin "$home")

  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --contribution-input 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "contribution-input must not exit 0 when jq assembly fails: $out"
  assert_contains "$out" "fm-fleet-snapshot: contribution input assembly failed" "jq assembly failure must surface an fm-fleet-snapshot error"
  pass "contribution-input propagates a failing jq assembly as a non-zero exit"
}

# A backlog of thousands of rows, almost none of which carry a link or a captain
# hold. The poll must render only the rows it can use, never the whole backlog.
write_large_backlog() {  # <home> <filler-rows>
  local home=$1 filler=$2 i
  {
    printf '%s\n' '## In flight'
    printf '%s\n' '- [ ] linked-task - Linked work https://github.com/o/r/pull/7 (repo: alpha) (kind: ship) (since 2026-07-07)'
    printf '%s\n' '- [ ] held-task - Held work (repo: alpha) (kind: ship) (since 2026-12-01) (hold: Pick the scope) (hold-kind: captain)'
    printf '%s\n' '  Captain hold set: 2026-12-02' '  A second body line stays with its row.'
    printf '%s\n' '- [ ] blocked-held - Blocked hold (repo: alpha) (kind: ship) (since 2026-12-01) (hold: Wait on the base) (hold-kind: captain) blocked-by: open-blocker'
    printf '%s\n' '- [ ] open-blocker - Filler that blocks the held row (repo: alpha) (kind: ship) (since 2026-12-01)'
    printf '%s\n' '- **starred-link** - Starred row https://github.com/o/r/issues/9 (repo: alpha) (kind: ship)'
    printf '%s\n' '## Queued'
    printf '%s\n' 'A free-form line that is not a row' '  an indented line after free text belongs to nobody'
    for ((i = 1; i <= filler; i++)); do
      printf '%s\n' "- [ ] filler-$i - Filler item $i (repo: alpha) (kind: ship) (priority: 2) (since 2026-07-07)" "  body of filler $i"
    done
    printf '%s\n' '## Done'
    for ((i = 1; i <= filler; i++)); do
      printf '%s\n' "- [x] done-$i - Finished item $i (repo: alpha) (kind: ship) (done 2026-07-07)"
    done
  } > "$home/data/backlog.md"
}

test_contribution_input_runs_a_bounded_number_of_processes() {
  local home fakebin real_jq n log out
  home=$(make_home bounded-processes)
  write_large_backlog "$home" 200
  for n in $(seq 1 30); do
    printf 'worktree=%s/wt\nkind=ship\npr=https://github.com/o/r/pull/%s\npr_head=%s\n' \
      "$home" "$n" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa > "$home/state/task$n.meta"
  done
  fakebin=$(fm_fakebin "$home")
  real_jq=$(command -v jq) || fail "real jq not found to wrap"
  log=$home/jq-calls
  printf '#!/bin/sh\necho call >> "%s"\nexec "%s" "$@"\n' "$log" "$real_jq" > "$fakebin/jq"
  chmod +x "$fakebin/jq"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --contribution-input) || fail "contribution-input failed with thirty live tasks"
  printf '%s' "$out" | jq -e '(.tasks | length) == 30 and (.tasks[0].pr.url | startswith("https://"))' >/dev/null \
    || fail "the task list lost entries"
  # The count is the same for 30 tasks as for 1: backlog parse, task list, final assembly.
  [ "$(wc -l < "$log")" -le 4 ] || fail "contribution-input ran $(wc -l < "$log") jq processes, expected at most 4 however many tasks and rows exist"
  pass "contribution-input runs a bounded number of jq processes regardless of task and backlog size"
}

# Prints the jq instructions one contribution-input read executes over <rows>
# backlog rows. jq's own trace is a work count, so machine load cannot move it.
contribution_input_jq_instructions() {  # <rows>
  local rows=$1 home fakebin real_jq i
  home=$(make_home "jq-work-$rows")
  {
    printf '## Queued\n'
    for ((i = 1; i <= rows; i++)); do
      printf '%s\n' "- [ ] filler-$i - Filler item with several words (repo: alpha) (kind: ship) (priority: 2) (since 2026-07-07)" "  body of filler $i"
    done
  } > "$home/data/backlog.md"
  fakebin=$(fm_fakebin "$home")
  real_jq=$(command -v jq) || return 1
  # The trace shares stdout with the result, so each call runs twice on one input.
  cat > "$fakebin/jq" <<SH
#!/bin/sh
cat > "$home/stdin.\$\$"
"$real_jq" --debug-trace "\$@" < "$home/stdin.\$\$" >> "$home/trace.\$\$" 2>&1
exec "$real_jq" "\$@" < "$home/stdin.\$\$"
SH
  chmod +x "$fakebin/jq"
  PATH="$fakebin:$PATH" FM_HOME="$home" "$SNAPSHOT" --contribution-input > "$home/out.json" < /dev/null || return 1
  jq -e --argjson rows "$rows" '(.backlog.records | length) == $rows' "$home/out.json" >/dev/null || return 1
  cat "$home"/trace.* | grep -c '^[0-9][0-9][0-9][0-9] '
}

test_contribution_input_work_per_backlog_row_is_bounded() {
  local small large per_row
  small=$(contribution_input_jq_instructions 20) || fail "traced contribution-input failed for 20 rows"
  large=$(contribution_input_jq_instructions 40) || fail "traced contribution-input failed for 40 rows"
  per_row=$(((large - small) / 20))
  [ "$per_row" -gt 0 ] || fail "jq traced no work, so the bound was not measured"
  # Oracle: the same 20/40-row fixture measured 14,116 instructions before
  # d4358271 and 4,836 after; 6,500 is below half the old cost with headroom.
  # This reads jq's trace, so jq implementation changes can move the measure.
  [ "$per_row" -le 6500 ] || fail "one plain backlog row costs $per_row jq instructions, expected at most 6500"
  pass "a plain backlog row costs a bounded amount of jq work ($per_row instructions)"
}

# Only the marked hold reasons may reach the pure-Perl JSON parser, never the
# backlog around them.
test_contribution_input_decodes_only_marked_reasons_in_perl() {
  local home out parsed
  home=$(make_home perl-work)
  write_large_backlog "$home" 200
  # "Pick (a) or (b)" in the stored form of bin/fm-hold-reason-lib.sh.
  printf '%s\n' '## Queued' \
    '- [ ] encoded-hold - Encoded hold (repo: alpha) (kind: ship) (since 2026-12-01) (hold: fm-hold-v1:UGljayAoYSkgb3IgKGIp) (hold-kind: captain)' \
    '- [ ] literal-hold - literal "hold_reason": "fm-hold-v1:UGljayI=" (repo: alpha) (kind: ship) (since 2026-12-01) (hold: fm-hold-v1:UGljayAoYSkgb3IgKGIp) (hold-kind: captain)' \
    '  body literal "hold_reason": "fm-hold-v1:UGljayI=" remains unchanged' \
    >> "$home/data/backlog.md"
  mkdir -p "$home/perl"
  cat > "$home/perl/FmCountJson.pm" <<'PM'
package FmCountJson;
use JSON::PP ();
no warnings 'redefine';
my $decode = \&JSON::PP::decode;
*JSON::PP::decode = sub {
  open my $log, '>>', $ENV{FM_TEST_JSON_LOG} or die $!;
  print $log length($_[1]), "\n";
  close $log;
  goto &$decode;
};
1;
PM
  out=$(PERL5LIB="$home/perl" PERL5OPT=-MFmCountJson FM_TEST_JSON_LOG="$home/json-lengths" \
    FM_HOME="$home" "$SNAPSHOT" --contribution-input) || fail "contribution-input failed with an encoded hold"
  printf '%s' "$out" | jq -e 'any(.backlog.records[]; .id == "encoded-hold" and .hold_reason == "Pick (a) or (b)")
    and any(.backlog.records[]; .id == "held-task" and .hold_reason == "Pick the scope")
    and any(.backlog.records[]; .id == "literal-hold"
      and .title == "literal \"hold_reason\": \"fm-hold-v1:UGljayI=\""
      and (.body_lines | index("body literal \"hold_reason\": \"fm-hold-v1:UGljayI=\" remains unchanged")))' >/dev/null \
    || fail "hold reasons or literal backlog text were changed incorrectly"
  [ -s "$home/json-lengths" ] || fail "the JSON counter saw no decode, so the bound was not measured"
  parsed=$(awk '{ n += $1 } END { print n }' "$home/json-lengths")
  # Oracle: the synthetic backlog measured 434,434 characters before
  # d4358271 and 66 after; 200 allows longer reasons without whole-backlog work.
  # This reads JSON::PP's decode input, so Perl changes can move the measure.
  [ "$parsed" -le 200 ] || fail "Perl parsed $parsed characters of JSON for one marked hold reason"
  pass "only marked hold reasons reach the Perl JSON parser"
}

test_contribution_input_propagates_jq_failure
test_contribution_input_runs_a_bounded_number_of_processes
test_contribution_input_work_per_backlog_row_is_bounded
test_contribution_input_decodes_only_marked_reasons_in_perl
