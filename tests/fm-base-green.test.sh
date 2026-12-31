#!/usr/bin/env bash
# Tests for bin/fm-base-green.sh: the read-only base-branch CI verdict
# firstmate takes at every ship intake and the session-start digest lists.
# Each case runs the real script against a fake `gh` that replays recorded
# `gh run list` and `gh run view` output, so the verdict is pinned without a
# network.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

BASE_GREEN="$ROOT/bin/fm-base-green.sh"
TMP_ROOT=$(fm_test_tmproot fm-base-green-tests)

# make_case <name> builds a home with one project clone whose origin HEAD is
# `dev`, plus a fakebin dir. Echoes the case dir.
make_case() {
  local case_dir="$TMP_ROOT/$1"
  mkdir -p "$case_dir/home/projects" "$case_dir/fakebin"
  fm_git_init_commit "$case_dir/home/projects/demo" >/dev/null
  git -C "$case_dir/home/projects/demo" update-ref refs/remotes/origin/dev HEAD
  git -C "$case_dir/home/projects/demo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/dev
  printf '%s\n' "$case_dir"
}

# write_run_list <case_dir> installs the fake `gh run list` backend: it serves
# the runs file given as its first argument the way the forge does, filtering by
# --branch (runs with no headBranch are on every branch), --status success,
# --event, --commit and --workflow and applying --limit after those filters,
# newest first.
write_run_list() {
  cat > "$1/run-list.sh" <<'EOF'
#!/usr/bin/env bash
file=$1
shift
event=
commit=
workflow=
limit=30
branch=
status=
while [ $# -gt 0 ]; do
  case "$1" in
    --branch) branch=$2; shift ;;
    --status) status=$2; shift ;;
    --event) event=$2; shift ;;
    --commit) commit=$2; shift ;;
    --workflow) workflow=$2; shift ;;
    --limit) limit=$2; shift ;;
  esac
  shift
done
jq -c --arg event "$event" --arg commit "$commit" --arg workflow "$workflow" --argjson limit "$limit" \
  --arg branch "$branch" --arg status "$status" \
  '[.[] | select((.headBranch // $branch) == $branch) | select($status != "success" or .conclusion == "success")
     | select($event == "" or .event == $event) | select($commit == "" or .headSha == $commit)
     | select($workflow == "" or (.workflowDatabaseId | tostring) == $workflow)]
   | sort_by(.createdAt) | reverse | .[:$limit]' "$file"
EOF
}

# write_gh <case_dir> installs a fake gh that answers `run list` from
# runs.json, `run view <id>` from jobs-<id>.json, the branch-head `api`
# read from the head file (default h0), and the compare `api` from the
# "<base>...<head> <status>" lines of the compare file (default diverged), and
# records its argv.
write_gh() {
  write_run_list "$1"
  cat > "$1/fakebin/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$1/gh.argv"
if [ "\$1" = api ]; then
  case "\$2" in
    */compare/*) range=\${2##*/compare/}; range=\${range%%\\?*}
      awk -v r="\$range" '\$1 == r { s = \$2 } END { print s ? s : "diverged" }' "$1/compare" 2>/dev/null || echo diverged ;;
    *) cat "$1/head" 2>/dev/null || echo h0 ;;
  esac
  exit 0
fi
case "\$1 \$2" in
  'run list') shift 2; bash "$1/run-list.sh" "$1/runs.json" "\$@" ;;
  'run view') cat "$1/jobs-\$3.json" ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$1/fakebin/gh"
}

run_check() {  # <case_dir> [args...]
  local case_dir=$1
  shift
  FM_HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
    bash "$BASE_GREEN" "$@" 2>"$case_dir/stderr"
}

test_green() {
  local c out rc
  c=$(make_case green)
  write_gh "$c"
  cat > "$c/runs.json" <<'EOF'
[{"databaseId":3,"createdAt":"2026-10-03T00:00:00Z","conclusion":"success","url":"https://github.com/o/r/actions/runs/3","workflowName":"CI","event":"push"},
 {"databaseId":2,"createdAt":"2026-10-02T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/2","workflowName":"CI","event":"push"},
 {"databaseId":1,"createdAt":"2026-10-01T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/1","workflowName":"CI retry","event":"workflow_run"}]
EOF
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "green: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/3" ] || fail "green: got '$out'"
  grep -q -- '--branch dev' "$c/gh.argv" || fail "green: did not ask gh for the origin HEAD branch dev"
  pass "latest completed run per workflow green reads green; an older red and a workflow_run helper are ignored"
}

test_red() {
  local c out rc
  c=$(make_case red)
  write_gh "$c"
  cat > "$c/runs.json" <<'EOF'
[{"databaseId":9,"createdAt":"2026-10-09T00:00:00Z","conclusion":"skipped","url":"https://github.com/o/r/actions/runs/9","workflowName":"CI","event":"push"},
 {"databaseId":8,"createdAt":"2026-10-08T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/8","workflowName":"CI","event":"push"},
 {"databaseId":7,"createdAt":"2026-10-07T00:00:00Z","conclusion":"success","url":"https://github.com/o/r/actions/runs/7","workflowName":"Lint","event":"push"}]
EOF
  cat > "$c/jobs-8.json" <<'EOF'
{"jobs":[{"name":"e2e shard 1","conclusion":"failure"},{"name":"unit","conclusion":"success"},{"name":"e2e shard 3","conclusion":"timed_out"}]}
EOF
  out=$(run_check "$c" demo main); rc=$?
  [ "$rc" -eq 1 ] || fail "red: exit $rc, want 1 ($out)"
  [ "$out" = "red main https://github.com/o/r/actions/runs/8 (e2e shard 1, e2e shard 3)" ] || fail "red: got '$out'"
  grep -q -- '--branch main' "$c/gh.argv" || fail "red: an explicit branch argument was not used"
  pass "a failed latest run reads red with its run URL and failing job names; a skipped run is ignored"
}

test_only_gating_events_decide() {
  local c out rc
  c=$(make_case gating)
  write_gh "$c"
  cat > "$c/runs.json" <<'EOF'
[{"databaseId":6,"createdAt":"2026-10-06T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/6","workflowName":"Nightly e2e","event":"schedule"},
 {"databaseId":5,"createdAt":"2026-10-05T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/5","workflowName":"Manual deploy","event":"workflow_dispatch"},
 {"databaseId":4,"createdAt":"2026-10-04T00:00:00Z","conclusion":"success","url":"https://github.com/o/r/actions/runs/4","workflowName":"CI","event":"push"}]
EOF
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "gating: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/4" ] || fail "gating: got '$out'"

  cat > "$c/runs.json" <<'EOF'
[{"databaseId":7,"createdAt":"2026-10-07T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/7","workflowName":"Nightly e2e","event":"schedule"}]
EOF
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 2 ] || fail "gating only schedule: exit $rc, want 2 ($out)"

  cat > "$c/runs.json" <<'EOF'
[{"databaseId":8,"createdAt":"2026-10-08T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/8","workflowName":"Nightly e2e","event":"schedule"},
 {"databaseId":9,"createdAt":"2026-10-09T00:00:00Z","conclusion":"failure","url":"https://github.com/o/r/actions/runs/9","workflowName":"CI","event":"pull_request"}]
EOF
  printf '%s\n' '{"jobs":[{"name":"unit","conclusion":"failure"}]}' > "$c/jobs-9.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "gating pull_request: exit $rc, want 1 ($out)"
  [ "$out" = "red dev https://github.com/o/r/actions/runs/9 (unit)" ] || fail "gating pull_request: got '$out'"
  pass "failed schedule and workflow_dispatch runs are ignored; push and pull_request runs decide"
}

test_non_gating_runs_do_not_crowd_out_gating_runs() {
  local c out rc
  c=$(make_case crowd)
  write_gh "$c"
  jq -n '[range(60) | {databaseId: (100 + .), conclusion: "success", url: "https://github.com/o/r/actions/runs/\(100 + .)",
      workflowName: "Retry", event: (if . % 2 == 0 then "schedule" else "workflow_run" end), createdAt: "2026-10-05T12:00:00Z"}]
    + [{databaseId: 5, conclusion: "failure", url: "https://github.com/o/r/actions/runs/5", workflowName: "CI", event: "push", createdAt: "2026-10-03T00:00:00Z"}]' \
    > "$c/runs.json"
  printf '%s\n' '{"jobs":[{"name":"e2e shard 2","conclusion":"failure"}]}' > "$c/jobs-5.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "crowd: exit $rc, want 1 ($out)"
  [ "$out" = "red dev https://github.com/o/r/actions/runs/5 (e2e shard 2)" ] || fail "crowd: got '$out'"
  grep -q -- '--event push' "$c/gh.argv" || fail "crowd: push runs were not requested by event"
  grep -q -- '--event pull_request' "$c/gh.argv" || fail "crowd: pull_request runs were not requested by event"
  pass "60 newer non-gating runs do not hide a failing push run from the verdict"
}

test_no_workflow() {
  local c out rc
  c=$(make_case none)
  write_gh "$c"
  printf '[]\n' > "$c/runs.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 2 ] || fail "no workflow: exit $rc, want 2 ($out)"
  [ "$out" = "unknown dev no completed CI runs" ] || fail "no workflow: got '$out'"
  pass "a project with no completed CI runs reads unknown"
}

test_gh_unavailable() {
  local c out rc
  c=$(make_case nogh)
  # A PATH holding only the tools the script needs, and no gh.
  local tool
  for tool in bash git jq dirname cat sed basename; do
    ln -s "$(command -v "$tool")" "$c/fakebin/$tool"
  done
  out=$(FM_HOME="$c/home" PATH="$c/fakebin" bash "$BASE_GREEN" demo 2>"$c/stderr"); rc=$?
  [ "$rc" -eq 2 ] || fail "gh unavailable: exit $rc, want 2 ($out)"
  [ "$out" = "unknown dev gh unavailable" ] || fail "gh unavailable: got '$out'"
  pass "a missing gh reads unknown, never green"
}

test_gh_error() {
  local c out rc
  c=$(make_case gherr)
  printf '#!/usr/bin/env bash\necho "HTTP 401: Bad credentials" >&2\nexit 1\n' > "$c/fakebin/gh"
  chmod +x "$c/fakebin/gh"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 2 ] || fail "gh error: exit $rc, want 2 ($out)"
  [ "$out" = "unknown dev gh run list failed: HTTP 401: Bad credentials" ] || fail "gh error: got '$out'"
  pass "a failing gh call reads unknown with its reason"
}

test_missing_clone() {
  local c out rc
  c=$(make_case noclone)
  write_gh "$c"
  out=$(run_check "$c" absent); rc=$?
  [ "$rc" -eq 2 ] || fail "missing clone: exit $rc, want 2 ($out)"
  [ "$out" = "unknown - no clone at $c/home/projects/absent" ] || fail "missing clone: got '$out'"
  pass "an unknown project reads unknown and names the missing clone"
}

# The session-start digest's deferred network stage lists every registered
# project's base-branch verdict on one line. A red base makes the line
# actionable (BASE_BRANCHES:); an all-clear line is a BOOTSTRAP_INFO fact, so
# it never wakes firstmate on its own. local-only projects run no CI and are
# skipped, and a project with no clone is not listed.
test_session_start_lists_base_branches() {
  local c out p
  c=$(make_case digest)
  for p in alpha bravo solo; do
    fm_git_init_commit "$c/home/projects/$p" >/dev/null
    git -C "$c/home/projects/$p" update-ref refs/remotes/origin/main HEAD
    git -C "$c/home/projects/$p" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  done
  mkdir -p "$c/home/data"
  printf '%s\n' '# Projects' '' \
    '- alpha [direct-PR +yolo] - green project (added 2026-10-05)' \
    '- bravo [no-mistakes] - red project (added 2026-10-05)' \
    '- solo [local-only] - no CI (added 2026-10-05)' \
    '- ghost [direct-PR] - registered but not cloned (added 2026-10-05)' \
    > "$c/home/data/projects.md"
  write_run_list "$c"
  cat > "$c/fakebin/gh" <<EOF
#!/usr/bin/env bash
case "\$1 \$2" in
  'auth status') exit 0 ;;
  api\ *) echo h0 ;;
  'run list') shift 2; bash "$c/run-list.sh" "$c/runs-\$(basename "\$PWD").json" "\$@" ;;
  'run view') printf '%s\n' '{"jobs":[{"name":"e2e","conclusion":"failure"}]}' ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$c/fakebin/gh"
  printf '%s\n' '[{"databaseId":1,"createdAt":"2026-10-01T00:00:00Z","conclusion":"success","url":"https://x/runs/1","workflowName":"CI","event":"push"}]' > "$c/runs-alpha.json"
  printf '%s\n' '[{"databaseId":2,"createdAt":"2026-10-02T00:00:00Z","conclusion":"failure","url":"https://x/runs/2","workflowName":"CI","event":"push"}]' > "$c/runs-bravo.json"

  out=$(FM_HOME="$c/home" PATH="$c/fakebin:$PATH" FM_BOOTSTRAP_NETWORK=only FM_BOOTSTRAP_DETECT_ONLY=1 \
    bash "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  [ "$out" = "BASE_BRANCHES: red base branch blocks CI-dependent ships until fixed: bravo red main https://x/runs/2 (e2e); alpha green main https://x/runs/1" ] \
    || fail "digest red: got '$out'"

  cp "$c/runs-alpha.json" "$c/runs-bravo.json"
  out=$(FM_HOME="$c/home" PATH="$c/fakebin:$PATH" FM_BOOTSTRAP_NETWORK=only FM_BOOTSTRAP_DETECT_ONLY=1 \
    bash "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)
  [ "$out" = "BOOTSTRAP_INFO: base branches: alpha green main https://x/runs/1; bravo green main https://x/runs/1" ] \
    || fail "digest green: got '$out'"
  pass "the session-start network stage lists each registered project's base-branch verdict, actionable only when red"
}

# write_stale_case <case_dir> <gating conclusion> <head run event> <head run
# conclusion> records a May push run on an old commit and a November run of the
# same workflow on the branch head, whose jobs all succeed unless overwritten.
write_stale_case() {
  write_gh "$1"
  echo 2d54f643 > "$1/head"
  cat > "$1/runs.json" <<EOF
[{"databaseId":2,"createdAt":"2026-11-26T00:00:00Z","conclusion":"$4","url":"https://github.com/o/r/actions/runs/2","workflowName":"CI","workflowDatabaseId":11,"event":"$3","headSha":"2d54f643"},
 {"databaseId":1,"createdAt":"2026-05-23T00:00:00Z","conclusion":"$2","url":"https://github.com/o/r/actions/runs/1","workflowName":"CI","workflowDatabaseId":11,"event":"push","headSha":"f48e92b4"}]
EOF
  printf '%s\n' '{"jobs":[{"name":"unit","conclusion":"failure"},{"name":"e2e (chrome, 1)","conclusion":"timed_out"},{"name":"lint","conclusion":"success"}]}' > "$1/jobs-1.json"
  printf '%s\n' '{"jobs":[{"name":"unit","conclusion":"success"},{"name":"e2e (chrome, 1)","conclusion":"success"}]}' > "$1/jobs-2.json"
}

STALE_RED='red dev https://github.com/o/r/actions/runs/1 (unit, e2e (chrome, 1))'

test_stale_red_push_run_green_head_run() {
  local c out rc
  c=$(make_case stale-red)
  write_stale_case "$c" failure schedule success
  jq '. + [range(60) | {databaseId: (100 + .), createdAt: "2026-11-26T12:00:00Z", conclusion: "success",
      url: "https://github.com/o/r/actions/runs/\(100 + .)", workflowName: "Ping", workflowDatabaseId: 22,
      event: "schedule", headSha: "2d54f643"}]' "$c/runs.json" > "$c/runs.crowded" && mv "$c/runs.crowded" "$c/runs.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "stale red: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/2" ] || fail "stale red: got '$out'"
  pass "a stale red push run yields to a newer green scheduled run on the branch head, however many other workflows ran there"
}

test_red_head_run_leaves_stale_green() {
  local c out rc
  c=$(make_case stale-green)
  write_stale_case "$c" success schedule failure
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "stale green: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/1" ] || fail "stale green: got '$out'"
  pass "a red scheduled run on the branch head never turns a green push verdict red"
}

test_dispatch_head_run_clears_stale_red() {
  local c out rc
  c=$(make_case dispatch)
  write_stale_case "$c" failure workflow_dispatch success
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "dispatch: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/2" ] || fail "dispatch: got '$out'"
  printf '%s\n' '{"jobs":[{"name":"unit","conclusion":"success"},{"name":"e2e (chrome, 1)","conclusion":"skipped"}]}' > "$c/jobs-2.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "dispatch unproven job: exit $rc, want 1 ($out)"
  [ "$out" = "$STALE_RED" ] || fail "dispatch unproven job: got '$out'"
  pass "a green workflow_dispatch run on the branch head replaces a stale red only when every once-failed job passed"
}

test_unproven_job_keeps_stale_red() {
  local c out rc jobs
  c=$(make_case unproven-job)
  write_stale_case "$c" failure schedule success
  for jobs in \
    '{"jobs":[{"name":"unit","conclusion":"success"},{"name":"e2e (chrome, 1)","conclusion":"skipped"}]}' \
    '{"jobs":[{"name":"unit","conclusion":"success"},{"name":"e2e (chrome, 1)","conclusion":"failure"}]}'; do
    printf '%s\n' "$jobs" > "$c/jobs-2.json"
    out=$(run_check "$c" demo); rc=$?
    [ "$rc" -eq 1 ] || fail "unproven job: exit $rc, want 1 ($out) for $jobs"
    [ "$out" = "$STALE_RED" ] || fail "unproven job: got '$out' for $jobs"
  done
  rm "$c/jobs-2.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "unread head jobs: exit $rc, want 1 ($out)"
  [ "$out" = "$STALE_RED" ] || fail "unread head jobs: got '$out'"
  pass "a stale red stands unless every job that failed in it succeeded in the head scheduled run"
}

test_no_head_run_keeps_gating_verdict() {
  local c out rc
  c=$(make_case no-head-run)
  write_stale_case "$c" failure schedule success
  echo h3 > "$c/head"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "no head run: exit $rc, want 1 ($out)"
  [ "$out" = "$STALE_RED" ] || fail "no head run: got '$out'"
  pass "with no run on the branch head, a green run outside the failed commit's history cannot override it"
}

test_job_gone_from_green_head_run() {
  local c out rc
  c=$(make_case job-gone)
  write_stale_case "$c" failure schedule success
  printf '%s\n' '{"jobs":[{"name":"full","conclusion":"success"},{"name":"deploy","conclusion":"skipped"}]}' > "$c/jobs-2.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "job gone: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/2" ] || fail "job gone: got '$out'"
  pass "failed jobs that no longer exist are replaced by a green run on the branch head"
}

test_job_gone_but_head_run_unproven() {
  local c out rc jobs
  c=$(make_case job-gone-unproven)
  write_stale_case "$c" failure schedule success
  for jobs in \
    '{"jobs":[{"name":"full","conclusion":"success"},{"name":"other","conclusion":"failure"}]}' \
    '{"jobs":[{"name":"full","conclusion":"success"},{"name":"other","conclusion":"cancelled"}]}' \
    '{"jobs":[{"name":"full","conclusion":"skipped"}]}' \
    '{"jobs":[]}'; do
    printf '%s\n' "$jobs" > "$c/jobs-2.json"
    out=$(run_check "$c" demo); rc=$?
    [ "$rc" -eq 1 ] || fail "job gone unproven: exit $rc, want 1 ($out) for $jobs"
    [ "$out" = "$STALE_RED" ] || fail "job gone unproven: got '$out' for $jobs"
  done
  pass "a vanished job stays red when the head run has a job that did not pass or ran no job"
}

test_failed_run_on_head_commit_stands() {
  local c out rc
  c=$(make_case gating-on-head)
  write_stale_case "$c" failure schedule success
  echo f48e92b4 > "$c/head"
  jq 'map(if .databaseId == 2 then .headSha = "f48e92b4" else . end)' "$c/runs.json" > "$c/runs.new" && mv "$c/runs.new" "$c/runs.json"
  printf '%s\n' '{"jobs":[{"name":"full","conclusion":"success"}]}' > "$c/jobs-2.json"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "gating on head: exit $rc, want 1 ($out)"
  [ "$out" = "$STALE_RED" ] || fail "gating on head: got '$out'"
  pass "a failed gating run on the branch head is never replaced"
}

test_head_unreadable() {
  local c out rc
  c=$(make_case head-err)
  write_stale_case "$c" failure schedule success
  mv "$c/fakebin/gh" "$c/gh-ok"
  cat > "$c/fakebin/gh" <<EOF
#!/usr/bin/env bash
if [ "\$1" = api ]; then echo '{"message":"Branch not found"}'; exit 1; fi
exec "$c/gh-ok" "\$@"
EOF
  chmod +x "$c/fakebin/gh"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "head unreadable: exit $rc, want 1 ($out)"
  [ "$out" = "$STALE_RED" ] || fail "head unreadable: got '$out'"
  pass "an unreadable branch head leaves a red gating run standing, never green"
}

# write_ancestor_case <case_dir> is the stale case after one more merge: the
# green scheduled run sits on a commit between the failed one and the head h9.
write_ancestor_case() {
  write_stale_case "$1" failure schedule success
  echo h9 > "$1/head"
  printf '%s\n' 'f48e92b4...2d54f643 ahead' '2d54f643...h9 ahead' > "$1/compare"
}

assert_stale_red() {  # <case_dir> <label>
  local out rc
  out=$(run_check "$1" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "$2: exit $rc, want 1 ($out)"
  [ "$out" = "$STALE_RED" ] || fail "$2: got '$out'"
}

edit_runs() {  # <case_dir> <jq filter>
  jq "$2" "$1/runs.json" > "$1/runs.new" && mv "$1/runs.new" "$1/runs.json"
}

test_green_run_on_descendant_clears_stale_red() {
  local c out rc
  c=$(make_case ancestor)
  write_ancestor_case "$c"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "ancestor: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://github.com/o/r/actions/runs/2" ] || fail "ancestor: got '$out'"

  edit_runs "$c" 'map(if .databaseId == 2 then .headSha = "f48e92b4" else . end)'
  echo 'f48e92b4...h9 ahead' > "$c/compare"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "same commit: exit $rc, want 0 ($out)"
  pass "a green scheduled run on a descendant of the failed commit still clears it after the head moves"
}

test_failure_newer_than_the_green_run_reads_red() {
  local c out rc
  c=$(make_case ancestor-newer)
  write_ancestor_case "$c"
  edit_runs "$c" '. + [{databaseId: 3, createdAt: "2026-11-27T00:00:00Z", conclusion: "failure", url: "https://github.com/o/r/actions/runs/3",
      workflowName: "CI", workflowDatabaseId: 11, event: "push", headSha: "m5"}]'
  printf '%s\n' '{"jobs":[{"name":"unit","conclusion":"failure"}]}' > "$c/jobs-3.json"
  printf '%s\n' 'm5...2d54f643 ahead' >> "$c/compare"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 1 ] || fail "newer failure: exit $rc, want 1 ($out)"
  [ "$out" = "red dev https://github.com/o/r/actions/runs/3 (unit)" ] || fail "newer failure: got '$out'"
  pass "a push run that failed after the green run reads red"
}

test_unrelated_success_does_not_clear() {
  local c compare
  c=$(make_case unrelated)
  write_ancestor_case "$c"
  cp "$c/runs.json" "$c/runs.ok"
  edit_runs "$c" 'map(if .databaseId == 2 then .headBranch = "other" else . end)'
  assert_stale_red "$c" "other branch"
  cp "$c/runs.ok" "$c/runs.json"
  edit_runs "$c" 'map(if .databaseId == 2 then .workflowDatabaseId = 22 | .workflowName = "Ping" else . end)'
  assert_stale_red "$c" "other workflow"
  cp "$c/runs.ok" "$c/runs.json"
  for compare in '2d54f643...h9 ahead' 'f48e92b4...2d54f643 ahead' ''; do
    printf '%s\n' "$compare" > "$c/compare"
    assert_stale_red "$c" "history '$compare'"
  done
  pass "a green run of another branch or workflow, or outside the branch history, clears nothing"
}

test_proving_run_survives_newer_off_lineage_proving_runs() {
  local c out rc id
  c=$(make_case proving-run)
  write_ancestor_case "$c"
  edit_runs "$c" '. + [range(4) | {databaseId: (100 + .), createdAt: (("2026-11-" + ((27 + .) | tostring)) + "T00:00:00Z"), conclusion: "success",
      url: "https://x/\(.)", workflowName: "CI", workflowDatabaseId: 11, event: "schedule", headSha: "x\(.)"}]'
  for id in 100 101 102 103; do
    printf '%s\n' '{"jobs":[{"name":"unit","conclusion":"success"},{"name":"e2e (chrome, 1)","conclusion":"success"}]}' > "$c/jobs-$id.json"
  done
  printf '%s\n' 'f48e92b4...x0 ahead' 'x0...h9 ahead' \
    'f48e92b4...x1 ahead' 'x1...h9 diverged' \
    'f48e92b4...x2 ahead' 'x2...h9 diverged' \
    'f48e92b4...x3 ahead' 'x3...h9 diverged' > "$c/compare"
  out=$(run_check "$c" demo); rc=$?
  [ "$rc" -eq 0 ] || fail "proving run: exit $rc, want 0 ($out)"
  [ "$out" = "green dev https://x/0" ] || fail "proving run: got '$out'"
  pass "a valid descendant run remains reachable after newer proving runs off the branch lineage"
}

test_compare_failure_and_bound() {
  local c
  c=$(make_case compare-bound)
  write_ancestor_case "$c"
  mv "$c/fakebin/gh" "$c/gh-ok"
  cat > "$c/fakebin/gh" <<EOF
#!/usr/bin/env bash
case "\$2" in */compare/*) echo 'HTTP 500' >&2; exit 1 ;; esac
exec "$c/gh-ok" "\$@"
EOF
  chmod +x "$c/fakebin/gh"
  assert_stale_red "$c" "compare unreadable"
  pass "ancestry checks are bounded, and an unreadable compare leaves the red standing"
}

test_green
test_red
test_only_gating_events_decide
test_non_gating_runs_do_not_crowd_out_gating_runs
test_no_workflow
test_gh_unavailable
test_gh_error
test_missing_clone
test_stale_red_push_run_green_head_run
test_red_head_run_leaves_stale_green
test_dispatch_head_run_clears_stale_red
test_unproven_job_keeps_stale_red
test_no_head_run_keeps_gating_verdict
test_head_unreadable
test_job_gone_from_green_head_run
test_job_gone_but_head_run_unproven
test_failed_run_on_head_commit_stands
test_green_run_on_descendant_clears_stale_red
test_failure_newer_than_the_green_run_reads_red
test_unrelated_success_does_not_clear
test_proving_run_survives_newer_off_lineage_proving_runs
test_compare_failure_and_bound
test_session_start_lists_base_branches
