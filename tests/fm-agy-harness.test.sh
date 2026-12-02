#!/usr/bin/env bash
# Behavior tests for the verified agy (Antigravity CLI) crewmate/scout adapter:
# the launch template and its session-only settings, the lifecycle gate, the
# kind refusals, the agy-title lifecycle bridge (bin/fm-agy-state.sh) under the
# busy-state contract, ancestry detection, and agy's framed composer on tmux.
# The live counterpart is tests/fm-agy-live-e2e.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
BRIDGE="$ROOT/bin/fm-agy-state.sh"
BUSY_EVENT="$ROOT/bin/fm-busy-event.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-harness)
AGY_RUNTIME_TASK_TMPS=()
JQ_BIN=$(command -v jq) || fail "test needs jq"
JQ_DIR=$(dirname "$JQ_BIN")
BASE_PATH=${FM_TEST_BASE_PATH:-$JQ_DIR:/usr/bin:/bin:/usr/sbin:/sbin}

cleanup_agy_harness() {
  local dir
  for dir in "${AGY_RUNTIME_TASK_TMPS[@]}"; do
    rm -rf "$dir"
  done
  rm -rf "$TMP_ROOT"
}
trap cleanup_agy_harness EXIT

# Fake tmux for the spawn path. The typed launch is resolved through its staged
# script and logged; when FM_FAKE_AGY_TURN=yes it then does what agy 1.5.21
# does on its first turn: runs the settings file's title command with a
# working session-state payload on stdin.
make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CALL_LOG"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "$FM_FAKE_PANE_PATH"; exit 0 ;;
  *"#{cursor_y}"*) printf '0\n'; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows|has-session|new-session|new-window|kill-window|capture-pane) exit 0 ;;
  send-keys)
    for a in "$@"; do
      case "$a" in
        touch\ */.fm-launch-probe.*)
          marker=${a#touch }
          marker=${marker#\'}
          marker=${marker%\'}
          : > "$marker"
          ;;
      esac
    done
    prev= literal=
    for arg in "$@"; do
      if [ "$prev" = -l ]; then literal=$arg; break; fi
      prev=$arg
    done
    case "$literal" in
      *.fm-launch-*)
        script=${literal#/bin/bash }
        script=${script#\'}
        script=${script%\'}
        [ -f "$script" ] || exit 0
        launch=$(cat "$script")
        printf '%s\n' "$launch" >> "$FM_FAKE_LAUNCH_LOG"
        case "$launch" in
          *' --prompt-interactive '*)
            if [ "${FM_FAKE_AGY_TURN:-yes}" = yes ]; then
              settings=${launch#*--settings \'}
              settings=${settings%%\'*}
              title=$(jq -r '.title.command' "$settings")
              printf '{"agent_state":"working","conversation_id":"conv-1"}' | sh -c "$title" > /dev/null
            fi
            ;;
        esac
        ;;
    esac
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse gh-axi gh agy
  printf '%s\n' "$fakebin"
}

make_spawn_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  printf 'brief for agy\n' > "$home/data/$id/brief.md"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  : > "$case_dir/launch.log"
  : > "$case_dir/tmux-calls.log"
  AGY_RUNTIME_TASK_TMPS+=("/tmp/fm-$id")
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_spawn_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

run_spawn() {  # [--via <launcher>] <id> <path> <spawn args...>
  local via=() id path
  if [ "${1:-}" = --via ]; then
    # shellcheck disable=SC2016 # the launcher's own shell expands its arguments
    via=("$2" -c '"$0" "$@"; exit $?')
    shift 2
  fi
  id=$1 path=$2
  shift 2
  env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS \
    -u FM_OMP_BUN -u FM_OMP_BIN \
    HOME="$HOME_DIR" FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" \
    FM_FAKE_TMUX_CALL_LOG="$CASE_DIR/tmux-calls.log" \
    FM_AGY_READY_POLLS=3 FM_AGY_POLL_INTERVAL=0 \
    PATH="$path" \
    "${via[@]}" "$SPAWN" "$id" "$@" 2>&1
}

test_agy_launch_carries_autonomy_model_effort_and_session_settings() {
  local id rec out rc launch state settings gen
  id="agy-launch-a1-$$"
  rec=$(make_spawn_case launch "$id")
  read_spawn_record "$rec"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off --model gemini-4-neon --effort xhigh)
  rc=$?
  expect_code 0 "$rc" "a verified agy launch whose bridge reports a turn should succeed: $out"
  assert_contains "$out" "spawned $id harness=agy" "agy spawn did not report success"

  state=$(cd "$HOME_DIR/state" && pwd -P)
  settings="$state/$id.agy-settings.json"
  launch=$(cat "$CASE_DIR/launch.log")
  assert_contains "$launch" "exec env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS '$FAKEBIN_DIR/agy' --dangerously-skip-permissions --settings '$settings' --model 'gemini-4-neon' --effort 'xhigh' --prompt-interactive " \
    "agy launch lost its cleared markers, absolute binary, autonomy, session settings, model, or effort: $launch"

  gen=$(sed -n 's/^busy_gen=//p' "$HOME_DIR/state/$id.meta")
  [ -n "$gen" ] || fail "agy spawn did not record its armed busy generation"
  jq -e --arg wt "$WT_DIR" --arg gen "$gen" '
    (.trustedWorkspaces | index($wt)) != null
    and (.title.command | contains("fm-agy-state.sh") and contains($gen))
    and .showFeedbackSurvey == false
    and .artifactReviewPolicy == "always-proceed"
  ' "$settings" >/dev/null \
    || fail "agy session settings lost the worktree trust, the generation-bound bridge, or the unattended settings: $(cat "$settings")"
  assert_grep "state=busy source=agy-title event=agent-state-working" "$HOME_DIR/state/$id.busy-state" \
    "agy spawn succeeded without the bridge's own turn record"
  pass "fm-spawn: agy launches autonomously with model, effort, and generation-bound session settings"
}

test_agy_launch_without_a_bridge_turn_fails_and_stops_the_endpoint() {
  local id rec out rc
  id="agy-noturn-a2-$$"
  rec=$(make_spawn_case noturn "$id")
  read_spawn_record "$rec"
  out=$(FM_FAKE_AGY_TURN=no run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off)
  rc=$?
  [ "$rc" -ne 0 ] || fail "agy spawn reported success although agy never opened a turn: $out"
  assert_contains "$out" "agy never reported a started turn" "agy gate failure did not name its cause: $out"
  assert_grep 'failed: agy never reported a started turn' "$HOME_DIR/state/$id.status" \
    "agy gate failure was not recorded in the task status"
  assert_grep 'kill-window' "$CASE_DIR/tmux-calls.log" \
    "agy gate failure left a possibly running agent outside task control"
  assert_absent "$HOME_DIR/state/$id.agy-settings.json" "agy gate failure left its session settings behind"
  pass "fm-spawn: an agy launch with no bridge-reported turn fails by name and stops its endpoint"
}

test_agy_missing_binary_refuses_before_pane_creation() {
  local id rec out rc
  id="agy-nobin-a3-$$"
  rec=$(make_spawn_case nobin "$id")
  read_spawn_record "$rec"
  rm -f "$FAKEBIN_DIR/agy"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off)
  rc=$?
  [ "$rc" -ne 0 ] || fail "agy spawn succeeded without an agy executable: $out"
  assert_contains "$out" "agy executable not found on PATH" "missing agy was not named: $out"
  assert_no_grep 'new-window' "$CASE_DIR/tmux-calls.log" "agy spawn created a pane before refusing a missing binary"
  pass "fm-spawn: a missing agy executable refuses before any pane exists"
}

test_agy_is_refused_for_secondmates_and_from_an_agy_primary() {
  local id rec out rc agy_shell
  id="agy-sm-a4-$$"
  rec=$(make_spawn_case secondmate "$id")
  read_spawn_record "$rec"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" --harness agy --secondmate)
  rc=$?
  [ "$rc" -ne 0 ] || fail "agy was accepted as a secondmate harness: $out"
  assert_contains "$out" "harness=agy is verified for crewmates and scouts only" \
    "agy secondmate refusal did not name the crew-only boundary: $out"

  id="agy-primary-a5-$$"
  rec=$(make_spawn_case primary "$id")
  read_spawn_record "$rec"
  agy_shell="$CASE_DIR/agy-primary/agy"
  mkdir -p "${agy_shell%/*}"
  cp "$(command -v bash)" "$agy_shell"
  out=$(run_spawn --via "$agy_shell" "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an agy primary dispatched an agy crewmate: $out"
  assert_contains "$out" "agy primary cannot launch agy crewmates" \
    "agy primary refusal did not name its boundary: $out"
  assert_no_grep 'new-window' "$CASE_DIR/tmux-calls.log" "agy primary refusal happened after pane creation"
  pass "fm-spawn: agy is refused for secondmates and from an agy primary"
}

# The bridge is driven exactly as agy drives its title command: one payload on
# stdin per state change, the same state repeated across redraws.
bridge_send() {  # <state> <id> <gen> <spawn-gen> <agent-state> [task-count]
  printf '{"agent_state":"%s","conversation_id":"conv-7","task_count":%s}' "$5" "${6:-0}" \
    | "$BRIDGE" "$1" "$2" "$3" "$4" >/dev/null
}

classify() {  # <state> <id> [harness]
  (
    # shellcheck source=bin/fm-busy-lib.sh
    . "$ROOT/bin/fm-busy-lib.sh"
    fm_busy_classify tmux fake:0 "${3:-agy}" "$2" "$1"
  )
}

test_agy_bridge_reports_agy_lifecycle_and_keeps_unverified_states_unknown() {
  local state id=agy-bridge gen seq_after_working
  state="$TMP_ROOT/bridge-state"
  mkdir -p "$state"
  gen=$("$BUSY_EVENT" arm "$state" "$id") || fail "could not arm the busy contract"

  bridge_send "$state" "$id" "$gen" sg1 authenticating
  bridge_send "$state" "$id" "$gen" sg1 idle
  assert_equals "busy fm-spawn" "$(classify "$state" "$id")" \
    "agy's startup idle before the launch prompt's turn replaced the seeded busy record"
  assert_absent "$state/$id.turn-ended.sg1" "agy's startup idle published a turn end"

  bridge_send "$state" "$id" "$gen" sg1 working
  seq_after_working=$(sed -n 's/.* seq=\([0-9]*\) .*/\1/p' "$state/$id.busy-state")
  bridge_send "$state" "$id" "$gen" sg1 working
  bridge_send "$state" "$id" "$gen" sg1 tool_use
  assert_equals "busy agy-title" "$(classify "$state" "$id")" "agy's working state did not classify busy"
  assert_grep " seq=$seq_after_working " "$state/$id.busy-state" \
    "repeated busy redraws rewrote the record instead of deduplicating"

  # agy ends the model turn while its own background task still runs, then
  # resumes the agent when the task finishes.
  bridge_send "$state" "$id" "$gen" sg1 idle 1
  assert_equals "busy agy-title" "$(classify "$state" "$id")" \
    "an idle agy still running its own background task classified as finished"
  assert_absent "$state/$id.turn-ended.sg1" "a background-task pause published a turn end"

  bridge_send "$state" "$id" "$gen" sg1 idle
  assert_equals "idle agy-title" "$(classify "$state" "$id")" "agy's idle after a turn did not classify idle"
  assert_present "$state/$id.turn-ended.sg1" "agy's turn end did not publish the generation-bound notification"
  assert_equals conv-7 "$(cat "$state/$id.agy-conversation")" "the resumable conversation id was not kept"

  bridge_send "$state" "$id" "$gen" sg1 reviewing
  assert_equals "unknown agy-title" "$(classify "$state" "$id")" "an unverified agy state did not stay unknown"
  bridge_send "$state" "$id" "$gen" sg1 initializing
  assert_equals "unknown agy-title" "$(classify "$state" "$id")" "a startup state after the first turn did not stay unknown"

  bridge_send "$state" "$id" "g-stale-incarnation" sg1 working
  assert_equals "unknown agy-title" "$(classify "$state" "$id")" "a stale incarnation's bridge overwrote the live record"

  assert_equals "unknown source-mismatch" "$(classify "$state" "$id" claude)" \
    "an agy-title record classified a task of another harness"
  pass "fm-agy-state.sh: agy's own state drives busy, idle, turn end, and unknown under the busy contract"
}

test_agy_ancestry_is_detected_by_its_exact_process_name() {
  local dir home out name
  dir="$TMP_ROOT/ancestry"
  home="$dir/home"
  mkdir -p "$home/config"
  for name in agy agyx; do
    mkdir -p "$dir/$name"
    cp "$(command -v bash)" "$dir/$name/$name"
    # shellcheck disable=SC2016 # the copied launcher shell expands its own $0
    out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS \
      -u FM_OMP_BUN -u FM_OMP_BIN FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" \
      "$dir/$name/$name" -c '"$0"; exit $?' "$ROOT/bin/fm-harness.sh")
    case "$name:$out" in
      agy:agy) ;;
      agy:*) fail "a process named agy did not detect as agy: $out" ;;
      agyx:agy) fail "a process merely containing agy was misread as agy" ;;
    esac
  done
  printf 'agy\n' > "$home/config/crew-harness"
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS -u FM_OMP_HARNESS \
    -u FM_OMP_BUN -u FM_OMP_BIN FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-harness.sh" secondmate)
  [ "$out" != agy ] || fail "a crew-only agy crew harness leaked into implicit secondmate resolution"
  pass "fm-harness.sh: agy is detected by its anchored process name and stays crew-only"
}

# Fake tmux returning one styled visible pane and a cursor row, for the shared
# tmux composer reader.
make_composer_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%s\n' "${FM_FAKE_CY:-0}"; exit 0 ;;
  capture-pane)
    start= end= prev=
    for arg in "$@"; do
      case "$prev" in -S) start=$arg ;; -E) end=$arg ;; esac
      prev=$arg
    done
    if [ "$start" = 0 ]; then cat "$FM_FAKE_STYLED"; else sed -n "$((start + 1))p" "$FM_FAKE_STYLED"; fi
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

composer_state() {  # <fakebin> <styled-file> <cursor-y> <harness>
  (
    # shellcheck source=bin/fm-tmux-lib.sh
    . "$ROOT/bin/fm-tmux-lib.sh"
    PATH="$1:$PATH" FM_FAKE_STYLED="$2" FM_FAKE_CY="$3" fm_tmux_composer_state fakepane "$4"
  )
}

test_agy_framed_composer_reads_structurally_on_tmux() {
  local dir fb styled rule
  dir="$TMP_ROOT/composer"
  fb=$(make_composer_fakebin "$dir")
  styled="$dir/styled.txt"
  rule=$'\033[90m────────────────────────────────────────\033[39m'
  # agy 1.5.21's fresh composer: the mode placeholder in base bright black.
  printf '  DONE\n%s\n\033[94m>\033[39m \033[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\033[39m\n%s\n? for shortcuts\n' \
    "$rule" "$rule" > "$styled"
  assert_equals empty "$(composer_state "$fb" "$styled" 2 agy)" "agy's placeholder-only composer did not read empty"
  printf '  DONE\n%s\n\033[94m>\033[39m\n%s\n? for shortcuts\n' "$rule" "$rule" > "$styled"
  assert_equals empty "$(composer_state "$fb" "$styled" 2 agy)" "agy's framed bare prompt did not read empty"
  assert_equals unknown "$(composer_state "$fb" "$styled" 2 '')" \
    "a framed bare > outside an agy pane was trusted as an agent composer"
  printf '  DONE\n%s\n\033[94m>\033[39m deploy the thing\n%s\n? for shortcuts\n' "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "agy's typed draft did not read pending"
  printf '%s\n\033[94m>\033[39m a long draft that wraps\nonto a second composer row\n%s\n' "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "agy's wrapped draft continuation did not read pending"
  printf 'Resume with -c (or command below):\nagy --conversation=abc\n> \n' > "$styled"
  assert_equals unknown "$(composer_state "$fb" "$styled" 2 agy)" "an exited agy pane's shell prompt read as an empty composer"
  pass "fm_tmux_composer_state: agy's rule-framed composer is empty, pending, or unknown structurally"
}

test_agy_launch_carries_autonomy_model_effort_and_session_settings
test_agy_launch_without_a_bridge_turn_fails_and_stops_the_endpoint
test_agy_missing_binary_refuses_before_pane_creation
test_agy_is_refused_for_secondmates_and_from_an_agy_primary
test_agy_bridge_reports_agy_lifecycle_and_keeps_unverified_states_unknown
test_agy_ancestry_is_detected_by_its_exact_process_name
test_agy_framed_composer_reads_structurally_on_tmux
