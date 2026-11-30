#!/usr/bin/env bash
# Behavior tests for the shipped bearings board renderer
# (.agents/skills/bearings/assets/board-template.html), exercised through a real
# `fm-bearings-board.sh build` and then executed under the minimal DOM shim in
# tests/assets/board-render-harness.mjs. The assertions are on what the page
# renders - row badges, the stat strip, the empty state - never on the
# template's source text.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BOARD="$ROOT/bin/fm-bearings-board.sh"
HARNESS="$ROOT/tests/assets/board-render-harness.mjs"
TMP_ROOT=$(fm_test_tmproot fm-bearings-board-render)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  # A build starts a listener for the board it publishes. Registered with
  # tests/lib.sh, not with a shell array: make_home runs inside a command
  # substitution, where an array append never reaches the caller.
  fm_test_track_procevent_home "$home" "$home/procevent-claims"
  mkdir -p "$home/state" "$home/data" "$home/lavish-state"
  fakebin=$(fm_fakebin "$home")
  # The build proves the board session is live before it arms anything, so the
  # stub reports the opened shape the real lavish-axi emits, and records that
  # session in this home's own store. The listener resolves its server from that
  # store; the machine-wide default has no session for this board.
  cat > "$fakebin/lavish-axi" <<'SH'
#!/usr/bin/env bash
case "${1-}" in
  --version) printf '0.1.80\n' ;;
  '')
    printf 'sessions[1]{file,status,url,pending_prompts}:\n'
    [ ! -s "$FM_HOME/lavish-open" ] \
      || printf '  %s,open,"http://127.0.0.1:4387/session/0123456789abcdef",0\n' "$(cat "$FM_HOME/lavish-open")"
    ;;
  poll)
    # The build's listening sample can land before this process resolves a
    # session. Recording entry makes that gap observable: a claim that dies
    # without reaching poll is not a listener.
    printf 'entered\n' > "$FM_HOME/stub-poll"
    # Bounded, so a listener that escapes its test stops on its own.
    while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done
    exit 75
    ;;
  *)
    real=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
    printf '%s\n' "$real" > "$FM_HOME/lavish-open"
    jq -n --arg file "$real" \
      '{sessions:{"0123456789abcdef":{file:$file,url:"http://127.0.0.1:4387/session/0123456789abcdef"}}}' \
      > "$LAVISH_AXI_STATE_DIR/state.json"
    printf 'session:\n  status: opened\n'
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/lavish-axi"
  printf '%s\n' "$home"
}

# The build treats a claimed runner as listening before that runner resolves a
# Lavish session. Wait until the stub poll is entered or the source is no longer
# live, and require both: a claim that dies in the gap is the flake.
require_listener_reached_poll() {  # <home>
  local home=$1 i=0 owner=''
  while [ "$i" -lt 40 ]; do
    i=$((i + 1))
    owner=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
      LAVISH_AXI_STATE_DIR="$home/lavish-state" \
      "$ROOT/bin/fm-procevent.sh" list 2>/dev/null \
      | awk 'NR > 1 { print $3; exit }')
    if [ -s "$home/stub-poll" ] && [ "$owner" = live ]; then
      return 0
    fi
    case "$owner" in
      none|orphaned)
        if [ -s "$home/stub-poll" ]; then
          fail "the board listener reached the Lavish poll and then exited (owner: $owner)"
        fi
        fail "the board listener exited before it reached the Lavish poll (owner: $owner)"
        ;;
    esac
    sleep 0.05
  done
  fail "the board listener did not reach the Lavish poll (owner: ${owner:-none})"
}

# Build the board from <underway-json> plus <charted-json> and return what the
# renderer produced.
render_board() {  # <home> <underway-json> <charted-json> [charted_more] [charted_warning_more] [calls-json]
  local home=$1 underway=$2 charted=$3 more=${4:-0} warning_more=${5:-0} data="$1/payload.json"
  jq -n --argjson underway "$underway" --argjson charted "$charted" \
    --argjson more "$more" --argjson warning_more "$warning_more" --argjson calls "${6:-[]}" '{
    schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-26T00:00Z",
    prs_live:false, captains_call:$calls, underway:$underway, landed:[],
    charted:$charted, charted_more:$more, charted_warning_more:$warning_more}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/data/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Build a board carrying <pools-json> and return what the renderer produced.
render_pools() {  # <home> <pools-json|->
  local home=$1 pools=$2 data="$1/pools-payload.json"
  if [ "$pools" = "-" ]; then
    jq -n '{schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-31T00:00Z",
      prs_live:false, captains_call:[], underway:[], landed:[], charted:[]}' > "$data"
  else
    jq -n --argjson pools "$pools" '{schema:"fm-bearings-board.v1", home:"render-home",
      generated:"2026-08-31T00:00Z", prs_live:false, captains_call:[], underway:[],
      landed:[], charted:[], pools:$pools}' > "$data"
  fi
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  node "$HARNESS" "$home/data/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Build a board carrying one answerable decision card and one dispatchable row,
# then answer the card and press Dispatch, and return what the board did.
render_submits() {  # <home>
  local home=$1 data="$1/submits-payload.json"
  jq -n '{schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-31T00:00Z",
    prs_live:false,
    captains_call:[{key:"decide-vendor", type:"decision", repo:"sample",
                    title:"Pick a vendor", about:"two quotes are in",
                    options:[{value:"acme", label:"Acme"}], allow_freeform:true}],
    underway:[], landed:[],
    charted:[{id:"queued-a", repo:"sample", title:"Queued work", reason:"",
              dispatchable:true}]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    LAVISH_AXI_STATE_DIR="$home/lavish-state" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  require_listener_reached_poll "$home"
  FM_BOARD_DRIVE_SUBMITS=1 node "$HARNESS" "$home/data/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

# Build the board from <charted-json> alone and return what the renderer produced.
render() {  # <home> <charted-json> [charted_more] [charted_warning_more]
  render_board "$1" '[]' "$2" "${3:-0}" "${4:-0}"
}

charted_next_count() {  # <render-json>
  printf '%s' "$1" | jq -r '.stats[] | select(.label == "charted next") | .n'
}

test_a_warning_row_reads_as_a_repair_not_as_queued_work() {
  local home out
  home=$(make_home warning-badge)
  out=$(render "$home" '[
    {"id":"real-queued","repo":"sample","title":"Queued work","reason":"queued behind the cutover","dispatchable":true},
    {"id":"main-inventory","repo":"sample","title":"Main inventory integrity","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    (.charted | length) == 2
      and (.charted[0] | .title == "Queued work"
        and [.badges[] | .text] == ["waiting"] and .pickable == true)
      and (.charted[1] | .title == "Main inventory integrity"
        and [.badges[] | .text] == ["needs repair"]
        and [.badges[] | .tone] == ["danger"]
        and .pickable == false)
  ' >/dev/null || fail "a warning row did not read differently from queued work: $out"
  pass "a warning row badges needs repair while queued work keeps waiting"
}

test_warnings_are_excluded_from_the_charted_next_count() {
  local home out
  home=$(make_home warning-count)
  out=$(render "$home" '[
    {"id":"queued-one","repo":"sample","title":"One","reason":"gated","dispatchable":true},
    {"id":"warn-one","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"},
    {"id":"warn-two","repo":"sample","title":"Inventory mismatch","reason":"main inventory","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 1 ] \
    || fail "the charted next tally counted alarms as queued work: $out"
  printf '%s' "$out" | jq -e '(.charted | length) == 3' >/dev/null \
    || fail "excluding warnings from the count also dropped their rows: $out"
  pass "the charted next count counts queued work only, and still renders warnings"
}

test_a_board_of_only_warnings_still_reports_nothing_queued() {
  local home out
  home=$(make_home warning-only)
  out=$(render "$home" '[
    {"id":"warn-only","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]')
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "a warning-only board claimed queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.charted | length) == 1
  ' >/dev/null || fail "a warning-only board hid the warning or the empty state: $out"
  pass "a warning-only board reports nothing queued and still shows the warning"
}

test_omitted_warnings_never_count_as_more_queued() {
  local home out
  home=$(make_home warning-more)
  out=$(render "$home" '[
    {"id":"warn-visible","repo":"sample","title":"Home unreadable","reason":"current home state unavailable","dispatchable":false,"kind":"warning"}
  ]' 0 1)
  [ "$(charted_next_count "$out")" = 0 ] \
    || fail "an omitted warning was counted as queued work: $out"
  printf '%s' "$out" | jq -e '
    (.empty | length) == 1 and (.empty[0] | test("Nothing is queued"))
      and (.more == ["+1 more repair warning - ask firstmate for the full chart"])
      and ([.more[] | select(test("more queued"))] | length) == 0
  ' >/dev/null || fail "an omitted warning was labeled as more queued: $out"
  pass "omitted warnings remain separate from omitted queued work"
}

test_an_omitted_kind_keeps_the_existing_queued_rendering() {
  local home out
  home=$(make_home default-kind)
  out=$(render "$home" '[
    {"id":"with-reason","repo":"sample","title":"With reason","reason":"blocked on prep","dispatchable":true},
    {"id":"no-reason","repo":"sample","title":"No reason","reason":"","dispatchable":true}
  ]' 2)
  [ "$(charted_next_count "$out")" = 4 ] \
    || fail "an omitted kind changed the charted next tally: $out"
  printf '%s' "$out" | jq -e '
    ([.charted[0].badges[] | .text] == ["waiting"])
      and (.charted[1].badges == [])
  ' >/dev/null || fail "an omitted kind changed the existing queued badges: $out"
  pass "an omitted kind renders exactly as queued work always did"
}


test_a_readable_pool_shows_how_much_is_left_and_when_it_resets() {
  local home out
  home=$(make_home fuel-readable)
  out=$(render_pools "$home" '[
    {"provider":"claude","label":"Claude","percent_remaining":70,"window":"week",
     "resets_at":"2026-09-07T03:59:59Z","estimate":false,"note":null},
    {"provider":"openai-codex","label":"ChatGPT","percent_remaining":94,"window":"30 day",
     "resets_at":"2026-09-30T21:37:52Z","estimate":false,"note":null}
  ]')
  printf '%s' "$out" | jq -e '.error == ""' >/dev/null \
    || fail "the board rendered its fail-closed error instead of the fleet: $out"
  printf '%s' "$out" | jq -e '
    .fuel.hidden == false and (.fuel.cells | length) == 2
    and (.fuel.cells[0] | .name == "Claude" and .pct == "70% left" and .tone == "ok"
      and (.meta | test("week window")) and (.meta | test("resets 7 Sep")))
    and (.fuel.cells[1] | .name == "ChatGPT" and .pct == "94% left"
      and (.meta | test("30 day window")))
  ' >/dev/null || fail "the gauge did not show both pools: $out"
  pass "a readable pool shows how much is left, its window, and when it resets"
}

# Build a board carrying <usage-json> and return what the renderer produced.
render_usage() {  # <home> <usage-json|->
  local home=$1 usage=$2 data="$1/usage-payload.json"
  if [ "$usage" = "-" ]; then
    jq -n '{schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-09-02T00:00Z",
      prs_live:false, captains_call:[], underway:[], landed:[], charted:[]}' > "$data"
  else
    jq -n --argjson usage "$usage" '{schema:"fm-bearings-board.v1", home:"render-home",
      generated:"2026-09-02T00:00Z", prs_live:false, captains_call:[], underway:[],
      landed:[], charted:[], usage:$usage}' > "$data"
  fi
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  node "$HARNESS" "$home/data/.lavish/bearings-board.html" \
    || fail "the built board could not be rendered"
}

test_a_board_without_pools_shows_no_gauge_at_all() {
  local home out
  home=$(make_home fuel-absent)
  out=$(render_pools "$home" -)
  printf '%s' "$out" | jq -e '.error == "" and .fuel.hidden == true and (.fuel.cells | length) == 0' \
    >/dev/null || fail "a board with no pools still rendered a gauge: $out"
  pass "a board built without pools renders no gauge instead of an empty one"
}

test_an_unreadable_pool_says_so_instead_of_showing_a_bar() {
  local home out
  home=$(make_home fuel-unreadable)
  out=$(render_pools "$home" '[
    {"provider":"openai-codex","label":"ChatGPT","percent_remaining":null,"window":"",
     "resets_at":null,"estimate":false,"note":"no credential file at /nowhere"}
  ]')
  printf '%s' "$out" | jq -e '
    .error == "" and (.fuel.cells | length) == 1
    and (.fuel.cells[0] | .pct == "unreadable" and .tone == "unknown"
      and (.fill | test("width: 0%"))
      and (.meta | test("no credential file at /nowhere")))
  ' >/dev/null || fail "an unreadable pool did not say why: $out"
  pass "an unreadable pool reads as unreadable with its reason, not as an empty bar"
}

test_a_nearly_spent_pool_reads_differently_from_a_healthy_one() {
  local home out
  home=$(make_home fuel-tone)
  out=$(render_pools "$home" '[
    {"provider":"a","label":"Healthy","percent_remaining":80,"window":"week"},
    {"provider":"b","label":"Tight","percent_remaining":35,"window":"week"},
    {"provider":"c","label":"Nearly gone","percent_remaining":4,"window":"week"}
  ]')
  printf '%s' "$out" | jq -e '
    [.fuel.cells[] | .tone] == ["ok", "mid", "low"]
    and [.fuel.cells[] | .fill] == ["width: 80%", "width: 35%", "width: 4%"]
  ' >/dev/null || fail "the gauge did not separate a healthy pool from a spent one: $out"
  pass "a nearly spent pool reads differently from a healthy one"
}

test_an_estimated_reading_says_it_is_an_estimate() {
  local home out
  home=$(make_home fuel-estimate)
  out=$(render_pools "$home" '[
    {"provider":"openai-codex","label":"ChatGPT","percent_remaining":80,"window":"30 day",
     "resets_at":null,"estimate":true,"note":null}
  ]')
  printf '%s' "$out" | jq -e '.fuel.cells[0].meta | test("estimate")' >/dev/null \
    || fail "an estimated reading did not say so on the board: $out"
  pass "an estimated reading is labelled an estimate on the gauge"
}

# Build a board carrying <parked-ideas-json|-> and return what the renderer produced.
render_ideas() {  # <home> <parked-ideas-json|-> [idea-typed-into-the-box...]
  local home=$1 ideas=$2 data="$1/ideas-payload.json"
  shift 2
  if [ "$ideas" = "-" ]; then
    jq -n '{schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-31T00:00Z",
      prs_live:false, captains_call:[], underway:[], landed:[], charted:[]}' > "$data"
  else
    jq -n --argjson ideas "$ideas" '{schema:"fm-bearings-board.v1", home:"render-home",
      generated:"2026-08-31T00:00Z", prs_live:false, captains_call:[], underway:[],
      landed:[], charted:[], parked_ideas:$ideas}' > "$data"
  fi
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  node "$HARNESS" "$home/data/.lavish/bearings-board.html" "$@" \
    || fail "the built board could not be rendered"
}

test_a_board_without_parked_ideas_shows_the_empty_state() {
  local home out
  home=$(make_home ideas-absent)
  out=$(render_ideas "$home" -)
  printf '%s' "$out" | jq -e '
    .error == "" and (.parkedIdeas | length) == 0
      and (.parkedIdeasEmpty | length) == 1
      and (.parkedIdeasEmpty[0] | test("No ideas parked yet"))
  ' >/dev/null || fail "a board with no parked ideas did not render the empty state: $out"
  pass "a board built without parked ideas shows the parked-ideas empty state"
}

test_parked_ideas_render_title_and_repo() {
  local home out
  home=$(make_home ideas-present)
  out=$(render_ideas "$home" '[
    {"id":"idea-a","title":"Try a dark theme","repo":"sample"},
    {"id":"idea-b","title":"General fleet idea","repo":null}
  ]')
  printf '%s' "$out" | jq -e '
    .error == "" and (.parkedIdeas | length) == 2
      and (.parkedIdeasEmpty | length) == 0
      and (.parkedIdeas[0].title == "Try a dark theme" and .parkedIdeas[0].sub == "sample")
      and (.parkedIdeas[1].title == "General fleet idea" and .parkedIdeas[1].sub == "")
  ' >/dev/null || fail "the built board did not render both parked ideas correctly: $out"
  pass "parked ideas render their title, and their repo only when known"
}

test_an_unmarked_row_keeps_the_title_its_backlog_row_has() {
  local home out data
  home=$(make_home ideas-unmarked); data="$home/unmarked-payload.json"
  jq -n '{schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-31T00:00Z",
    prs_live:false, captains_call:[],
    underway:[{id:"ship-b", name:"Idea: capture box for the board", state:"working",
               doing:"Idea: capture box for the board",
               kind:"ship", repo:"sample"}],
    landed:[{id:"ship-c", what:"Idea: capture box shipped", owner:"(main)", repo:"sample"}],
    charted:[{id:"ship-a", title:"Idea: capture box for the board", repo:"sample",
              reason:"waiting on review", dispatchable:true}]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  out=$(node "$HARNESS" "$home/data/.lavish/bearings-board.html") \
    || fail "the built board could not be rendered"
  printf '%s' "$out" | jq -e '
    .error == "" and .charted[0].title == "Idea: capture box for the board"
      and (.underway | map(.title)) == ["Idea: capture box for the board"]
      and .landed == ["Idea: capture box shipped"]
  ' >/dev/null || fail "an ordinary task lost the title its backlog row has: $out"
  pass "a row not marked as an idea keeps its exact stored title"
}

test_tag_shaped_text_cannot_be_smuggled_into_a_parked_idea() {
  local home out
  home=$(make_home ideas-tags)
  out=$(render_ideas "$home" - \
    "use (hold-kind: captain) (hold: pick one) for the parser" \
    "blocked-by: vendor and more words here" \
    "park it (since 2026-01-01) please")
  printf '%s' "$out" | jq -e '
    .error == "" and (.ideaCapture.queued | length) == 3
      and ([.ideaCapture.queued[].answer] | map(test("\\((hold-kind|hold-until|hold|kind|repo|priority):")) | any | not)
      and ([.ideaCapture.queued[].answer] | map(test("blocked-by:")) | any | not)
      and ([.ideaCapture.queued[].answer] | map(test("\\((since|merged|reported|done)[ ]")) | any | not)
      and (.ideaCapture.queued[0].answer | test("hold-kind") and test("for the parser"))
      and (.ideaCapture.queued[1].answer | test("vendor and more words here"))
      and (.ideaCapture.queued[2].answer | test("2026-01-01") and test("please"))
  ' >/dev/null || fail "a queued idea still carried backlog metadata shapes: $out"
  pass "a captured idea cannot smuggle backlog metadata tags or a blocker into its title"
}

# The backlog reader treats a comma plus ANY Unicode whitespace as a tag anchor,
# so a cleaner that matches only some space characters would let a pasted one
# carry a real tag straight through.
test_unicode_whitespace_cannot_hide_a_metadata_tag() {
  local home out sp tag
  # U+00A0 (no-break space) and U+0085 (next line) both carry the Unicode
  # White_Space property, so the backlog reader's [[:space:]] accepts either in
  # front of a metadata key even though neither is an ASCII space.
  for tag in a0 85; do
    if [ "$tag" = a0 ]; then
      sp=$(printf '%b' '\0302\0240')
    else
      sp=$(printf '%b' '\0302\0205')
    fi
    home=$(make_home "ideas-uws-$tag")
    out=$(render_ideas "$home" - \
      "parser rethink,${sp}hold-kind: captain,${sp}hold: pick one" \
      "park it (since${sp}2026-01-01) please")
    printf '%s' "$out" | jq -e '
      .error == "" and (.ideaCapture.queued | length) == 2
        and ([.ideaCapture.queued[].answer] | map(test("(hold-kind|hold):")) | any | not)
        and (.ideaCapture.queued[1].answer | test("\\(since[[:space:]]") | not)
        and (.ideaCapture.queued[0].answer | test("pick one"))
        and (.ideaCapture.queued[1].answer | test("2026-01-01"))
    ' >/dev/null || fail "unicode whitespace U+00$tag carried a metadata tag through: $out"
  done
  pass "unicode whitespace before a key cannot hide a backlog metadata tag"
}

# The full round trip: type an idea into the real capture box, file it with the
# real tasks-axi the way the skill prescribes, read the stored row back, and
# render it as a parked idea. The captain's words must come back unshortened.
test_a_captured_idea_survives_the_round_trip_word_for_word() {
  local home out typed queued backlog id stored ideas
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; return 0; }
  home=$(make_home ideas-roundtrip)
  backlog="$home/data/backlog.md"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$backlog"
  ideas='[]'
  for typed in \
    "try lavish (https://ht-ml.app) for the review page" \
    "check the plan in data/ship-a/report.md" \
    "stop testing on local main"; do
    out=$(render_ideas "$home" - "$typed")
    queued=$(printf '%s' "$out" | jq -r '.ideaCapture.queued[-1].answer')
    [ "$queued" = "$typed" ] || fail "the capture box changed ordinary text: $queued"
    id=$(tasks-axi add "Idea: $queued" --kind idea --mint --queue --file "$backlog" \
      | sed -n 's/^ok: added \([^ ]*\) .*/\1/p')
    [ -n "$id" ] || fail "tasks-axi did not file the idea"
    stored=$(tasks-axi show "$id" --file "$backlog" | sed -n 's/^  title: "\(.*\)"$/\1/p')
    ideas=$(jq -c --arg id "$id" --arg title "$stored" '. + [{id:$id, title:$title, repo:null}]' <<<"$ideas")
  done
  out=$(render_ideas "$home" "$ideas")
  printf '%s' "$out" | jq -e '
    .error == "" and [.parkedIdeas[].title] == [
      "try lavish (https://ht-ml.app) for the review page",
      "check the plan in data/ship-a/report.md",
      "stop testing on local main"
    ]
  ' >/dev/null || fail "a parked idea came back shortened: $out"
  pass "a captured idea comes back on the board word for word"
}

test_ordinary_idea_text_reaches_the_queue_untouched() {
  local home out
  home=$(make_home ideas-plain)
  out=$(render_ideas "$home" - "try lavish (https://ht-ml.app) for the review page")
  printf '%s' "$out" | jq -e '
    .error == "" and (.ideaCapture.queued | length) == 1
      and .ideaCapture.queued[0].answer == "try lavish (https://ht-ml.app) for the review page"
  ' >/dev/null || fail "ordinary idea text was rewritten: $out"
  pass "ordinary idea text, including a parenthesised URL, is queued verbatim"
}

test_an_answer_and_a_dispatch_queue_when_the_bridge_is_live() {
  local home out
  home=$(make_home submits-live)
  out=$(render_submits "$home")
  printf '%s' "$out" | jq -e '
    .error == ""
      and (.submits.decision.queued | length) == 1
      and .submits.decision.queued[0].key == "decide-vendor"
      and .submits.decision.queuedTick == true
      and .submits.decision.limitText == ""
      and (.submits.dispatch.queued | length) == 1
      and .submits.dispatch.queued[0].key == "dispatch.charted"
      and .submits.dispatch.queuedTick == true
  ' >/dev/null || fail "a live board did not queue the answer and the dispatch: $out"
  pass "with a live connection an answer and a dispatch both queue and confirm"
}

test_a_board_with_no_live_connection_refuses_answers_and_dispatch() {
  local home out
  home=$(make_home submits-nobridge)
  out=$(FM_BOARD_NO_LAVISH=1 render_submits "$home")
  printf '%s' "$out" | jq -e '
    .error == ""
      and (.submits.decision.queued | length) == 0
      and .submits.decision.queuedTick == false
      and (.submits.decision.limitText | test("no live connection"))
      and .submits.decision.keptNote == "hold until the vendor replies"
      and (.submits.dispatch.queued | length) == 0
      and .submits.dispatch.queuedTick == false
      and (.submits.dispatch.barText | test("no live connection"))
      and .submits.dispatch.stillPicked == true
  ' >/dev/null || fail "an unqueueable answer or dispatch was falsely confirmed: $out"
  pass "with no live connection an answer and a dispatch are refused, not faked"
}

test_a_board_with_no_live_connection_keeps_the_idea_and_says_so() {
  local home out
  home=$(make_home ideas-nobridge)
  out=$(FM_BOARD_NO_LAVISH=1 render_ideas "$home" - "Buy a bigger anchor")
  printf '%s' "$out" | jq -e '
    .error == "" and (.ideaCapture.queued | length) == 0
      and .ideaCapture.kept == "Buy a bigger anchor"
      and .ideaCapture.queuedTick == false
      and (.ideaCapture.limitText | test("no live connection"))
  ' >/dev/null || fail "an unqueueable idea was lost or falsely confirmed: $out"
  pass "with no live connection the idea stays in the box and the board says why"
}

test_the_stored_idea_prefix_never_reaches_the_captain() {
  local home out
  home=$(make_home ideas-prefix)
  out=$(render_ideas "$home" '[{"id":"idea-a","title":"Idea: batch the merges","repo":"sample"}]')
  printf '%s' "$out" | jq -e '
    .error == "" and .parkedIdeas[0].title == "batch the merges"
  ' >/dev/null || fail "the parked idea still showed its plumbing prefix: $out"
  pass "a parked idea renders without the stored Idea: prefix"
}

test_a_promoted_idea_row_drops_the_prefix_too() {
  local home out data
  home=$(make_home ideas-promoted); data="$home/promoted-payload.json"
  jq -n '{schema:"fm-bearings-board.v1", home:"render-home", generated:"2026-08-31T00:00Z",
    prs_live:false, captains_call:[],
    underway:[{id:"idea-b", name:"Idea: repaint the hull", state:"working",
               doing:"Idea: repaint the hull",
               kind:"ship", repo:"sample", idea:true}],
    landed:[{id:"idea-c", what:"Idea: scrub the deck", owner:"(main)", repo:"sample",
             idea:true}],
    charted:[{id:"idea-a", title:"Idea: batch the merges", repo:"sample",
              reason:"waiting on review", dispatchable:true, idea:true}]}' > "$data"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$BOARD" build "$data" >/dev/null || fail "the board did not build"
  out=$(node "$HARNESS" "$home/data/.lavish/bearings-board.html") \
    || fail "the built board could not be rendered"
  printf '%s' "$out" | jq -e '
    .error == "" and .charted[0].title == "batch the merges" and .charted[0].pickable == true
      and (.underway | map(.title)) == ["repaint the hull"] and .landed == ["scrub the deck"]
  ' >/dev/null || fail "a promoted idea kept its plumbing prefix on the board: $out"
  pass "a promoted idea drops the stored Idea: prefix in charted, underway, and landed"
}

test_two_captured_ideas_queue_two_distinct_answers() {
  local home out
  home=$(make_home ideas-capture)
  out=$(render_ideas "$home" - "Buy a bigger anchor" "Repaint the hull")
  printf '%s' "$out" | jq -e '
    .error == "" and .ideaCapture.submitted == 2 and .ideaCapture.cleared == true
      and (.ideaCapture.queued | length) == 2
      and (.ideaCapture.queued | map(.key) | all(startswith("idea.")))
      and (.ideaCapture.queued | map(.key) | unique | length) == 2
      and .ideaCapture.queued[0].answer == "Buy a bigger anchor"
      and .ideaCapture.queued[1].answer == "Repaint the hull"
  ' >/dev/null || fail "two submitted ideas did not queue two distinct idea answers: $out"
  pass "two captured ideas queue two distinct idea.* answers"
}

test_an_over_long_idea_is_refused_instead_of_queued() {
  local home out long
  home=$(make_home ideas-toolong)
  long=$(printf 'x%.0s' $(seq 1 600))
  out=$(render_ideas "$home" - "$long")
  printf '%s' "$out" | jq -e '
    .error == "" and (.ideaCapture.queued | length) == 0
      and (.ideaCapture.limitText | test("too long"))
  ' >/dev/null || fail "an over-long idea was not refused: $out"
  pass "an idea over the answer-size limit is refused instead of queued"
}

test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status() {
  local home out
  home=$(make_home underway-name)
  out=$(render_board "$home" '[
    {"id":"fm-board-name-r1","repo":"firstmate","name":"Show task names on the board",
     "state":"working","kind":"ship","doing":"no-mistakes: review round 2"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "Show task names on the board"
          and (.sub | test("no-mistakes: review round 2"))
          and (.sub | test("ship")) and (.sub | test("firstmate"))
          and [.badges[] | .text] == ["working"])
  ' >/dev/null || fail "an underway row did not lead with the task name: $out"
  pass "an underway row leads with the task name and still reports its run status"
}

test_an_underway_identifier_label_is_not_replaced_by_run_status() {
  local home out
  home=$(make_home underway-identifier)
  out=$(render_board "$home" '[
    {"id":"mate/child-1","repo":null,"name":"mate/child-1",
     "state":"working","kind":"secondmate","doing":"fixing the failing check"}
  ]' '[]')
  printf '%s' "$out" | jq -e '
    (.underway | length) == 1
      and (.underway[0]
        | .title == "mate/child-1"
          and (.sub | startswith("fixing the failing check · "))
          and (.title != "fixing the failing check"))
  ' >/dev/null || fail "an identifier-labelled underway row rendered as status-only: $out"
  pass "an underway identifier label is not replaced by run status"
}

test_charted_next_reads_newest_filed_first() {
  local home out
  home=$(make_home charted-order)
  out=$(render_board "$home" '[]' '[
    {"id":"oldest","repo":"sample","title":"Filed in June","reason":"queued","dispatchable":true,"filed":"2026-06-01"},
    {"id":"newest","repo":"sample","title":"Filed in August","reason":"queued","dispatchable":true,"filed":"2026-08-14T09:30:00Z"},
    {"id":"middle","repo":"sample","title":"Filed in July","reason":"queued","dispatchable":true,"filed":"2026-07-22"}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Filed in August", "Filed in July", "Filed in June"]
  ' >/dev/null || fail "charted next was not ordered newest filed first: $out"
  pass "charted next renders the most recently filed work first"
}

test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order() {
  local home out
  home=$(make_home charted-undated)
  out=$(render_board "$home" '[]' '[
    {"id":"undated-first","repo":"sample","title":"Undated one","reason":"queued","dispatchable":true},
    {"id":"dated","repo":"sample","title":"Dated","reason":"queued","dispatchable":true,"filed":"2026-07-22"},
    {"id":"undated-second","repo":"sample","title":"Undated two","reason":"queued","dispatchable":true,"filed":null}
  ]')
  printf '%s' "$out" | jq -e '
    [.charted[] | .title] == ["Dated", "Undated one", "Undated two"]
  ' >/dev/null || fail "undated charted rows did not keep a stable trailing order: $out"
  pass "charted rows with no filed date follow the dated rows in payload order"
}

test_full_snapshot_question_reaches_the_rendered_decision() {
  local home a b reason snapshot calls out
  home=$(make_home full-decision-question)
  a='A: retain the existing workflow through the complete staged verification and preserve all current integrations until each dependency has reported its result.'
  b='B: defer the independent migration until the remaining review has finished, keeping the full fallback route and the final café / 東京 approval.'
  reason="Which route should proceed? $a $b"
  cat > "$home/data/backlog.md" <<EOF
## In flight

## Queued
- [ ] scope-call - Choose rollout scope (repo: sample) (kind: captain) (hold: $reason) (hold-kind: captain)

## Done
EOF
  snapshot=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-bearings-snapshot.sh" --json) \
    || fail "the decision snapshot failed"
  # Composition consumes the complete recorded question directly. Options are
  # authored explicitly here, never inferred by parsing the stored prose.
  calls=$(printf '%s' "$snapshot" | jq '[.decisions_open[] | {
    key:.key,type:"decision",repo:"sample",title:"Rollout scope",decide:.question,
    options:[{value:"a",label:"Retain the workflow"},{value:"b",label:"Defer the migration"}]}]')
  out=$(render_board "$home" '[]' '[]' 0 0 "$calls")
  printf '%s' "$out" | jq -e --arg question "Choose rollout scope: $reason" --arg a "$a" --arg b "$b" '
    .error == "" and (.captains_call | length) == 1
      and (.captains_call[0] | contains($question) and contains($a) and contains($b))
  ' >/dev/null || fail "the rendered call lost its full question or final option: $out"
  pass "the complete snapshot question and options reach rendered decision text"
}

test_full_snapshot_question_reaches_the_rendered_decision
LONG_TITLE="Make the 'Already packed with serial' pack-screen warning readable on the smallest handheld scanner we support"
LONG_REASON="Queued, nothing blocking, waiting on the scanner vendor to confirm which firmware ships next quarter"
long_charted() {
  jq -cn --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '[
    {id:"long-gate",repo:"packsmith-app",title:$title,reason:$reason,dispatchable:true},
    {id:"long-warning",repo:"packsmith-app",title:("Repair: " + $title),reason:$reason,dispatchable:false,kind:"warning"}
  ]'
}

test_a_long_charted_row_renders_its_full_title_and_reason() {
  local home out
  home=$(make_home charted-long)
  out=$(render "$home" "$(long_charted)")
  printf '%s' "$out" | jq -e --arg title "$LONG_TITLE" --arg reason "$LONG_REASON" '
    (.charted | length) == 2
      and (.charted[0] | .title == $title and .sub == ($reason + " · packsmith-app")
        and [.badges[] | .text] == ["waiting"])
      and (.charted[1] | .title == ("Repair: " + $title)
        and .sub == ($reason + " · packsmith-app"))
  ' >/dev/null || fail "a long charted row did not render its full title and reason: $out"
  pass "a long charted row renders its full title and reason text"
}

find_chrome() {
  local c
  for c in "${FM_TEST_CHROME:-}" google-chrome google-chrome-stable chromium chromium-browser \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"; do
    [ -n "$c" ] || continue
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

# Lay the built board out in a real browser at phone and desktop widths and
# measure every Charted Next title and reason line: none may clip its text, and
# the long ones must wrap rather than stay on one line.
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser() {
  local home chrome probe width dom measured
  if ! chrome=$(find_chrome); then
    echo "skip: no Chrome or Chromium found for the Charted Next layout check (set FM_TEST_CHROME)"
    return 0
  fi
  home=$(make_home charted-layout)
  render "$home" "$(long_charted)" >/dev/null
  probe="$home/probe.html"
  awk '{ sub(/<\/body>/, "<script>window.addEventListener(\"load\", function () { var rows = []; document.querySelectorAll(\"#bb-charted .bb-row\").forEach(function (r) { var line = function (c) { var n = r.querySelector(c); return {clipped: n.scrollWidth > n.clientWidth, height: n.getBoundingClientRect().height, lineHeight: parseFloat(getComputedStyle(n).lineHeight)}; }; rows.push({title: line(\".bb-row__title\"), sub: line(\".bb-row__sub\"), right: r.getBoundingClientRect().right}); }); var p = document.createElement(\"pre\"); p.id = \"layout-probe\"; p.textContent = JSON.stringify({rows: rows, viewport: document.documentElement.clientWidth, pageWidth: document.documentElement.scrollWidth}); document.body.appendChild(p); });</script></body>"); print }' \
    "$home/data/.lavish/bearings-board.html" > "$probe"
  for width in 500 1280; do
    dom=$("$chrome" --headless=new --no-sandbox --disable-gpu --hide-scrollbars \
      --virtual-time-budget=5000 --window-size="$width,1200" --dump-dom "file://$probe" 2>/dev/null) \
      || fail "Chrome could not lay out the board at width $width"
    measured=$(printf '%s' "$dom" | node -e '
      let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
        const m = s.match(/<pre id="layout-probe">([\s\S]*?)<\/pre>/);
        const unescape = (t) => t.replace(/&quot;/g, "\"").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&amp;/g, "&");
        process.stdout.write(m ? unescape(m[1]) : "");
      });')
    [ -n "$measured" ] || fail "the layout probe did not report at width $width"
    printf '%s' "$measured" | jq -e '
      (.rows | length) == 2
        and all(.rows[]; (.title.clipped | not) and (.sub.clipped | not))
        and all(.rows[]; .title.height > (.title.lineHeight * 1.5))
        and all(.rows[]; .right <= $vw) and .pageWidth <= .viewport
    ' --argjson vw "$width" >/dev/null \
      || fail "a long charted row clipped or failed to wrap at width $width: $measured"
  done
  pass "a long charted row wraps its full text at phone and desktop widths in a browser"
}

test_a_long_charted_row_renders_its_full_title_and_reason
test_a_long_charted_row_wraps_instead_of_clipping_in_a_browser
test_an_underway_row_leads_with_the_task_name_and_keeps_its_run_status
test_an_underway_identifier_label_is_not_replaced_by_run_status
test_charted_next_reads_newest_filed_first
test_charted_rows_without_a_filed_date_follow_the_dated_rows_in_payload_order
test_a_warning_row_reads_as_a_repair_not_as_queued_work
test_warnings_are_excluded_from_the_charted_next_count
test_a_board_of_only_warnings_still_reports_nothing_queued
test_omitted_warnings_never_count_as_more_queued
test_an_omitted_kind_keeps_the_existing_queued_rendering
test_a_readable_pool_shows_how_much_is_left_and_when_it_resets
test_a_board_without_usage_shows_no_history_panel() {
  local home out
  home=$(make_home usage-absent)
  out=$(render_usage "$home" -)
  printf '%s' "$out" | jq -e '.usage.hidden == true and (.usage.curves | length) == 0' \
    >/dev/null || fail "a board with no burn history still rendered the panel: $out"
  pass "a board built without burn history renders no history panel"
}

test_the_history_panel_draws_one_mark_per_sample_and_flags_each_reset() {
  local home out
  home=$(make_home usage-curve)
  out=$(render_usage "$home" '{
    "samples": 3, "since": "2026-09-02T10:00:00Z",
    "curves": [{"pool":"openai-codex","window":"primary","label":"ChatGPT 5 hour",
      "points":[{"ts":"2026-09-02T10:00:00Z","percent_remaining":80},
                {"ts":"2026-09-02T11:00:00Z","percent_remaining":20},
                {"ts":"2026-09-02T12:00:00Z","percent_remaining":100}],
      "resets":["2026-09-02T12:00:00Z"]}],
    "daily": [], "review": {"available": true, "note": null, "daily": [], "runs": []},
    "notes": []}')
  printf '%s' "$out" | jq -e '
    .usage.hidden == false
    and (.usage.curves | length) == 1
    and (.usage.curves[0].now | test("100% left"))
    and (.usage.curves[0].bars | length) == 3
    and ([.usage.curves[0].bars[] | select(.reset)] | length) == 1
    and (.usage.curves[0].bars[2].reset == true)
    and (.usage.curves[0].meta | test("1 reset"))
  ' >/dev/null || fail "the curve did not mark its reset: $out"
  pass "the history panel draws one mark per sample and flags the reset"
}

test_review_spend_on_the_costly_pool_is_marked_as_costly() {
  local home out
  home=$(make_home usage-spend)
  out=$(render_usage "$home" '{
    "samples": 0, "since": null, "curves": [], "daily": [],
    "review": {"available": true, "note": null,
      "daily": [{"date":"2026-09-02","pool":"openai-codex","model":"gpt-5.6-sol",
                 "runs":1,"calls":3,"fresh_input":345121,"output":23718,"cache_read":4280704},
                {"date":"2026-09-02","pool":"claude","model":"claude-opus-5",
                 "runs":3,"calls":85,"fresh_input":8882,"output":27356,"cache_read":1062129271}],
      "runs": [{"run_id":"R1","date":"2026-09-02","pool":"openai-codex","model":"gpt-5.6-sol",
                "rounds":2,"calls":3,"fresh_input":345121,"output":23718,"cache_read":4280704}]},
    "notes": []}')
  printf '%s' "$out" | jq -e '
    (.usage.spend | length) == 2
    and (.usage.spend | map(select(.key | test("gpt-5.6-sol"))) | first
         | .costly == true and (.value | test("345.1k fresh")) and (.value | test("4.28M re-sent")))
    and (.usage.spend | map(select(.key | test("claude-opus-5"))) | first
         | .costly == false and (.value | test("1.06B re-sent")))
    and (.usage.runs | first | .key | test("2 rounds"))
  ' >/dev/null || fail "the costly pool was not marked apart: $out"
  pass "review spend on the expensive pool is marked apart from the cheap pool"
}

test_an_unreadable_spend_source_shows_its_reason_in_place_of_the_rows() {
  local home out
  home=$(make_home usage-noreview)
  out=$(render_usage "$home" '{
    "samples": 1, "since": "2026-09-02T10:00:00Z",
    "curves": [{"pool":"claude","window":"five_hour","label":"Claude session",
      "points":[{"ts":"2026-09-02T10:00:00Z","percent_remaining":51}],"resets":[]}],
    "daily": [],
    "review": {"available": false, "note": "no pipeline database at /nowhere", "daily": [], "runs": []},
    "notes": ["no pipeline database at /nowhere"]}')
  printf '%s' "$out" | jq -e '
    (.usage.spend | length) == 0
    and (.usage.spendNote | join(" ") | test("no pipeline database"))
    and (.usage.dailyNote | join(" ") | test("no full day"))
    and (.usage.sub | test("no pipeline database"))
  ' >/dev/null || fail "an unreadable spend source rendered no reason: $out"
  pass "an unreadable spend source shows its reason instead of an empty table"
}

test_a_board_without_pools_shows_no_gauge_at_all
test_a_board_without_usage_shows_no_history_panel
test_the_history_panel_draws_one_mark_per_sample_and_flags_each_reset
test_review_spend_on_the_costly_pool_is_marked_as_costly
test_an_unreadable_spend_source_shows_its_reason_in_place_of_the_rows
test_an_unreadable_pool_says_so_instead_of_showing_a_bar
test_a_nearly_spent_pool_reads_differently_from_a_healthy_one
test_an_estimated_reading_says_it_is_an_estimate
test_a_board_without_parked_ideas_shows_the_empty_state
test_parked_ideas_render_title_and_repo
test_two_captured_ideas_queue_two_distinct_answers
test_an_over_long_idea_is_refused_instead_of_queued
test_the_stored_idea_prefix_never_reaches_the_captain
test_a_promoted_idea_row_drops_the_prefix_too
test_an_unmarked_row_keeps_the_title_its_backlog_row_has
test_tag_shaped_text_cannot_be_smuggled_into_a_parked_idea
test_ordinary_idea_text_reaches_the_queue_untouched
test_a_captured_idea_survives_the_round_trip_word_for_word
test_unicode_whitespace_cannot_hide_a_metadata_tag
test_a_board_with_no_live_connection_keeps_the_idea_and_says_so
test_an_answer_and_a_dispatch_queue_when_the_bridge_is_live
test_a_board_with_no_live_connection_refuses_answers_and_dispatch
