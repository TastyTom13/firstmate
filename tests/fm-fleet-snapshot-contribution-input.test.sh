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

test_contribution_input_renders_only_rows_the_poll_uses() {
  local home out full id
  home=$(make_home large-backlog)
  write_large_backlog "$home" 400
  out=$(FM_HOME="$home" "$SNAPSHOT" --contribution-input) || fail "contribution-input failed on a large backlog"
  # 800 filler rows must not be rendered: only the linked, held and blocker rows remain.
  printf '%s' "$out" | jq -e '.backlog.present == true and (.backlog.records | map(.id) | sort)
    == ["blocked-held","held-task","linked-task","open-blocker","starred-link"]' >/dev/null \
    || fail "contribution-input rendered rows the poll cannot use: $(printf '%s' "$out" | jq -c '.backlog.records | length')"
  full=$(FM_HOME="$home" "$SNAPSHOT" --json) || fail "full snapshot failed on the large backlog"
  for id in linked-task held-task blocked-held starred-link; do
    [ "$(printf '%s' "$out" | jq -cS --arg id "$id" '.backlog.records[] | select(.id == $id) | del(.order)')" \
      = "$(printf '%s' "$full" | jq -cS --arg id "$id" '.backlog.records[] | select(.id == $id) | del(.order)')" ] \
      || fail "contribution-input row $id differs from the full snapshot's row"
  done
  printf '%s' "$out" | jq -e '.backlog.records[] | select(.id == "held-task")
    | .hold_bucket != null and .hold_set == "2026-12-02" and (.body_lines | length) == 2' >/dev/null \
    || fail "a kept hold row lost its body lines"
  printf '%s' "$out" | jq -e '.backlog.records[] | select(.id == "blocked-held")
    | .hold_bucket == "blocked" and .unresolved_blocker_ids == ["open-blocker"]' >/dev/null \
    || fail "a blocker row was dropped, so the blocked hold would read as live"
  pass "contribution-input renders only the rows the poll uses, each identical to the full snapshot's row"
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

test_contribution_input_propagates_jq_failure
test_contribution_input_renders_only_rows_the_poll_uses
test_contribution_input_runs_a_bounded_number_of_processes
