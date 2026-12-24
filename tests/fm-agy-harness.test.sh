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
JQ_BIN=$(command -v jq) || fail "test needs jq"
JQ_DIR=$(dirname "$JQ_BIN")
BASE_PATH=${FM_TEST_BASE_PATH:-$JQ_DIR:/usr/bin:/bin:/usr/sbin:/sbin}

make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CALL_LOG"
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "$FM_FAKE_PANE_PATH"; exit 0 ;;
  *"#{pane_current_command}"*)
    if [ -f "$FM_FAKE_AGY_CASE/exited" ]; then printf 'bash\n'; else printf '%s\n' "${FM_FAKE_PANE_COMMAND:-agy}"; fi
    exit 0
    ;;
  *"#{cursor_y}"*) printf '%s\n' "${FM_FAKE_CY:-0}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -f "$FM_FAKE_AGY_CASE/window" ] || cat "$FM_FAKE_AGY_CASE/window"; exit 0 ;;
  new-window)
    printf 'fm-%s\n' "$FM_FAKE_SPAWN_ID" > "$FM_FAKE_AGY_CASE/window"
    printf '@1\n'
    exit 0
    ;;
  kill-window)
    [ "${FM_FAKE_AGY_KEEP_WINDOW:-0}" = 1 ] || rm -f "$FM_FAKE_AGY_CASE/window"
    exit 0
    ;;
  has-session|new-session) exit 0 ;;
  capture-pane)
    if [ -f "$FM_FAKE_AGY_CASE/exited" ]; then
      printf '> \n'
    elif [ -n "${FM_FAKE_COMPOSER:-}" ]; then
      cat "$FM_FAKE_COMPOSER"
    fi
    exit 0
    ;;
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
      *.fm-launch-*) printf '%s\n' "$literal" > "$FM_FAKE_AGY_CASE/typed-launch" ;;
      /exit) touch "$FM_FAKE_AGY_CASE/typed-exit" ;;
    esac
    if [ -z "$literal" ] && [ "${!#}" = Enter ] && [ -f "$FM_FAKE_AGY_CASE/typed-exit" ]; then
      rm -f "$FM_FAKE_AGY_CASE/typed-exit"
      if [ "${FM_FAKE_STOP_ON_EXIT:-0}" = 1 ]; then touch "$FM_FAKE_AGY_CASE/exited"; fi
    fi
    if [ "${!#}" = Enter ] && [ -f "$FM_FAKE_AGY_CASE/typed-launch" ]; then
      literal=$(cat "$FM_FAKE_AGY_CASE/typed-launch")
      rm -f "$FM_FAKE_AGY_CASE/typed-launch"
      cd "$FM_FAKE_PANE_PATH" || exit 1
      CLAUDECODE=1 PI_CODING_AGENT=1 GROK_AGENT=1 FM_PI_HARNESS=pi bash -c "$literal" > "$FM_FAKE_AGY_CASE/launch-stdout"
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = --print ]; then
  # agy 1.5.22 validates the selection before reading any stream turns.
  [ "$2" = '' ] && [ "$3 $4 $5 $6" = '--input-format stream-json --output-format stream-json' ] || exit 2
  if IFS= read -r _; then exit 2; fi
  case "${*:7}" in
    '--model gemini-4-neon --effort max')
      printf '%s\n' 'invalid model selection: gemini-4-neon has no "max" effort' >&2
      exit 1
      ;;
  esac
  exit 0
fi
jq -cn '$ARGS.positional' --args -- "$@" > "$FM_FAKE_AGY_CASE/argv.json"
printf '%s\n' "${CLAUDECODE+x}${PI_CODING_AGENT+x}${GROK_AGENT+x}${FM_PI_HARNESS+x}" > "$FM_FAKE_AGY_CASE/markers"
while [ "$#" -gt 1 ]; do
  if [ "$1" = --settings ]; then
    title=$(jq -er '.title.command' "$2")
    break
  fi
  shift
done
case "${FM_FAKE_AGY_TURN:-working}" in
  none) exit 0 ;;
  fast) states=(working idle) ;;
  *) states=("${FM_FAKE_AGY_TURN:-working}") ;;
esac
for state in "${states[@]}"; do
  printf '{"agent_state":"%s","conversation_id":"conv-1"}' "$state" | sh -c "$title" > /dev/null
done
SH
  chmod +x "$fakebin/agy"
  fm_fake_exit0 "$fakebin" treehouse gh-axi gh
  printf '%s\n' "$fakebin"
}

make_spawn_case() {  # <name> <id>
  local name=$1 id=$2
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  FAKEBIN_DIR=$(make_spawn_fakebin "$CASE_DIR/fake")
  mkdir -p "$HOME_DIR/data/$id" "$HOME_DIR/projects" "$HOME_DIR/state" "$HOME_DIR/config"
  printf 'brief for agy\n' > "$HOME_DIR/data/$id/brief.md"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  touch "$HOME_DIR/state/.last-watcher-beat"
  : > "$CASE_DIR/tmux-calls.log"
  FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$id")
}

run_spawn() {  # [--via <launcher>] <id> <path> <spawn args...>
  local via=() id path
  if [ "${1:-}" = --via ]; then
    # shellcheck disable=SC2016 # the launcher's own shell expands its arguments
    via=(env CLAUDECODE=1 PI_CODING_AGENT=true "$2" -c '"$0" "$@"; exit $?')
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
    FM_FAKE_AGY_CASE="$CASE_DIR" FM_FAKE_SPAWN_ID="$id" \
    FM_FAKE_TMUX_CALL_LOG="$CASE_DIR/tmux-calls.log" \
    FM_AGY_READY_POLLS=3 FM_AGY_POLL_INTERVAL=0 \
    PATH="$path" \
    "${via[@]}" "${AGY_TEST_COMMAND:-$SPAWN}" "$id" "$@" 2>&1
}

test_agy_launch_carries_autonomy_model_effort_and_session_settings() {
  local id out rc state settings prompt brief
  id="agy-launch-a1-$$"
  make_spawn_case launch "$id"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off --model gemini-4-neon --effort xhigh)
  rc=$?
  expect_code 0 "$rc" "a verified agy launch whose bridge reports a turn should succeed: $out"
  assert_contains "$out" "spawned $id harness=agy" "agy spawn did not report success"

  state=$(cd "$HOME_DIR/state" && pwd -P)
  settings="$state/$id.agy-settings.json"
  brief="$state/$id.agy-brief.md"
  prompt=$'\xe2\x81\xa3FIRSTMATE_OP: v1 launch-brief: '"Read the brief at $brief and follow it exactly."
  jq -e --arg settings "$settings" --arg prompt "$prompt" '
    . == ["--dangerously-skip-permissions", "--settings", $settings,
          "--model", "gemini-4-neon", "--effort", "xhigh", "--prompt-interactive", $prompt]
  ' "$CASE_DIR/argv.json" >/dev/null || fail "agy received the wrong flags or fixture brief"
  assert_no_grep 'brief for agy' "$CASE_DIR/argv.json" "agy received the private brief body in its arguments"
  cmp -s "$HOME_DIR/data/$id/brief.md" "$brief" || fail "agy's private brief differs from the task brief"
  assert_equals "$brief" "$(find "$brief" -prune -type f -perm 0600 -print)" "agy's brief copy was not private"
  assert_present "$CASE_DIR/markers" "agy did not record its inherited identity markers"
  assert_equals "" "$(cat "$CASE_DIR/markers")" "agy inherited another harness's markers"
  jq -e --arg wt "$WT_DIR" '
    (.trustedWorkspaces | index($wt)) != null
    and .showFeedbackSurvey == false
    and .artifactReviewPolicy == "always-proceed"
  ' "$settings" >/dev/null || fail "agy received incorrect session settings"
  assert_grep "state=busy source=agy-title event=agent-state-working" "$HOME_DIR/state/$id.busy-state" \
    "agy spawn succeeded without the bridge's own turn record"
  pass "fm-spawn: agy launches autonomously with model, effort, and generation-bound session settings"
}

test_agy_rejects_unsupported_effort_before_launch() {
  local id="agy-invalid-effort-$$" out rc=0
  make_spawn_case invalid-effort "$id"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy --scout \
    --model gemini-4-neon --effort max) || rc=$?
  expect_code 1 "$rc" "spawn accepted an effort that interactive agy silently falls back from: $out"
  assert_contains "$out" 'gemini-4-neon has no "max" effort' "spawn did not surface the vendor rejection"
  assert_absent "$CASE_DIR/argv.json" "spawn started interactive agy with an unsupported effort"
  assert_no_grep 'new-window' "$CASE_DIR/tmux-calls.log" "spawn opened a pane for the rejected selection"
  pass "fm-spawn: agy rejects unsupported effort before the brief starts"
}

test_raw_launch_preserves_agy_template_tokens() {
  local id="agy-raw-$$" out
  make_spawn_case raw "$id"
  rm -f "$FAKEBIN_DIR/agy"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" \
    '/usr/bin/printf %s:%s __AGYBIN__ __AGYSETTINGS__' --scout) || fail "raw launch failed: $out"
  assert_equals '__AGYBIN__:__AGYSETTINGS__' "$(cat "$CASE_DIR/launch-stdout")" "raw launch expanded agy's template tokens"
  pass "fm-spawn: raw launch preserves literal agy template tokens"
}

test_agy_teardown_preserves_dotted_sibling() {
  local id="agy-cleanup-$$" out state gen sibling suffix
  make_spawn_case teardown "$id"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy --scout) || fail "scout launch failed: $out"
  state="$HOME_DIR/state"
  gen=$(cat "$state/$id.busy-gen")
  assert_present "$state/$id.agy-conversation.$gen" "the scout published no conversation pointer"
  sibling="$id.agy-conversation.audit"
  for suffix in meta status busy-gen; do
    printf 'sibling %s\n' "$suffix" > "$state/$sibling.$suffix"
  done
  printf 'discard %s' "$id" | FM_DATA_OVERRIDE="$HOME_DIR/data" "$ROOT/bin/fm-captain-words.sh" record \
    --channel terminal --author captain >/dev/null || fail "could not record the captain's discard words"
  out=$(FM_TEARDOWN_GUARD_DONE=1 AGY_TEST_COMMAND="$ROOT/bin/fm-teardown.sh" \
    run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" --force --captain-instruction "discard $id") || fail "scout teardown failed: $out"
  assert_absent "$state/$id.agy-conversation.$gen" "teardown left the scout's conversation pointer"
  assert_absent "$state/$id.agy-brief.md" "teardown left the scout's private brief"
  for suffix in meta status busy-gen; do
    assert_equals "sibling $suffix" "$(cat "$state/$sibling.$suffix")" "teardown removed or changed a dotted sibling record"
  done
  pass "fm-teardown: the agy pointer cleanup preserves dotted sibling records"
}

test_agy_launch_requires_first_turn_and_proven_stop() {
  local id out rc turn keep
  for turn in none error fast; do
    for keep in 0 1; do
      if [ "$keep" = 1 ] && [ "$turn" != error ]; then continue; fi
      id="agy-$turn-$keep-$$"
      make_spawn_case "$turn-$keep" "$id"
      out=$(FM_FAKE_AGY_TURN="$turn" FM_FAKE_AGY_KEEP_WINDOW="$keep" \
        run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy --mode no-mistakes --yolo off)
      rc=$?
      if [ "$turn" = fast ]; then
        expect_code 0 "$rc" "a fast first turn should satisfy the launch gate: $out"
        assert_grep 'state=idle source=agy-title' "$HOME_DIR/state/$id.busy-state" \
          "the fast turn was not idle before the spawn gate"
        continue
      fi
      [ "$rc" -ne 0 ] || fail "spawn accepted $turn as first-turn proof: $out"
      assert_contains "$out" "agy never reported a started turn" "launch failure did not name its cause"
      assert_grep 'failed: agy never reported a started turn' "$HOME_DIR/state/$id.status" \
        "launch failure was not recorded in task status"
      assert_grep 'kill-window' "$CASE_DIR/tmux-calls.log" "launch failure did not attempt to stop its endpoint"
      if [ "$keep" = 1 ]; then
        assert_contains "$out" "termination is unconfirmed" "launch failure claimed an unproven stop"
        assert_grep 'termination is unconfirmed' "$HOME_DIR/state/$id.status" "task status claimed an unproven stop"
        assert_present "$HOME_DIR/state/$id.meta" "launch failure discarded the live task binding"
        assert_present "$HOME_DIR/state/$id.agy-settings.json" "launch failure discarded the live settings"
      else
        assert_contains "$out" "stopped its endpoint" "launch failure did not report the confirmed stop"
        assert_absent "$CASE_DIR/window" "launch failure left its endpoint running"
        assert_absent "$HOME_DIR/state/$id.agy-settings.json" "confirmed cleanup left its settings behind"
      fi
    done
  done
  pass "fm-spawn: agy requires first-turn proof and preserves bindings after an unconfirmed stop"
}

test_agy_missing_binary_refuses_before_pane_creation() {
  local id out rc
  id="agy-nobin-a3-$$"
  make_spawn_case nobin "$id"
  rm -f "$FAKEBIN_DIR/agy"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off)
  rc=$?
  [ "$rc" -ne 0 ] || fail "agy spawn succeeded without an agy executable: $out"
  assert_contains "$out" "agy executable not found on PATH" "missing agy was not named: $out"
  assert_no_grep 'new-window' "$CASE_DIR/tmux-calls.log" "agy spawn created a pane before refusing a missing binary"
  pass "fm-spawn: a missing agy executable refuses before any pane exists"
}

test_agy_relaunch_missing_binary_preserves_current_worker() {
  local id out
  id="agy-relaunch-$$"
  make_spawn_case relaunch "$id"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy \
    --mode no-mistakes --yolo off) || fail "could not launch the original worker: $out"
  rm -f "$FAKEBIN_DIR/agy"
  : > "$CASE_DIR/tmux-calls.log"
  if out=$(AGY_TEST_COMMAND="$ROOT/bin/fm-control.sh" run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" \
    relaunch --harness agy --note 'Continue the existing work'); then
    fail "relaunch without agy succeeded: $out"
  fi
  assert_contains "$out" "agy executable not found on PATH" "relaunch did not explain its refusal"
  assert_no_grep 'send-keys' "$CASE_DIR/tmux-calls.log" "relaunch typed into the current worker's pane"
  assert_no_grep 'kill-window' "$CASE_DIR/tmux-calls.log" "relaunch attempted to kill the current worker"
  assert_present "$CASE_DIR/window" "relaunch stopped the current endpoint"
  pass "fm-control: missing agy refuses before stopping the current worker"
}

test_agy_typed_paths_preserve_drafts() {
  local id="agy-typed-$$" out state frame rule verb script gen
  local -a args
  make_spawn_case typed "$id"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy --scout) || fail "scout launch failed: $out"
  state="$HOME_DIR/state"
  gen=$(cat "$state/$id.busy-gen")
  frame="$CASE_DIR/composer"
  rule='────────────────────────────────────────'
  printf '%s\n> unsent draft\n%s\n' "$rule" "$rule" > "$frame"
  : > "$CASE_DIR/tmux-calls.log"
  for verb in exit relaunch /no-mistakes; do
    args=("$verb")
    case "$verb" in
      /no-mistakes)
        script=fm-send.sh
        printf '%s\n> unsent draft\n%s\n>\n%s\n' "$rule" "$rule" "$rule" > "$frame"
        ;;
      relaunch)
        script=fm-control.sh
        args+=(--note 'continue')
        bridge_send "$state" "$id" "$gen" "$(sed -n 's/^spawn_gen=//p' "$state/$id.meta")" idle
        ;;
      *) script=fm-control.sh ;;
    esac
    if out=$(FM_FAKE_COMPOSER="$frame" FM_FAKE_CY=1 AGY_TEST_COMMAND="$ROOT/bin/$script" \
      run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "${args[@]}"); then
      fail "$script $verb accepted an agy draft: $out"
    fi
    assert_contains "$out" "agy composer is not proven empty" "$script $verb failed before exercising the composer: $out"
    assert_no_grep 'send-keys' "$CASE_DIR/tmux-calls.log" "$script $verb sent a keystroke into a draft"
  done
  printf '%s\n>\n%s\n' "$rule" "$rule" > "$frame"
  out=$(FM_FAKE_COMPOSER="$frame" FM_FAKE_CY=1 FM_FAKE_STOP_ON_EXIT=1 AGY_TEST_COMMAND="$ROOT/bin/fm-control.sh" \
    run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" exit) || fail "empty agy exit failed: $out"
  assert_absent "$state/$id.busy-gen" "managed exit left the agy generation armed"
  assert_grep "busy_gen=$gen" "$state/$id.meta" "managed exit lost relaunch provenance"
  rm -f "$CASE_DIR/exited"
  if out=$(FM_FAKE_COMPOSER="$frame" FM_FAKE_CY=1 FM_CONTROL_EXIT_WAIT=0 \
    AGY_TEST_COMMAND="$ROOT/bin/fm-send.sh" run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" /exit); then
    fail "typed agy /exit reported success while still alive"
  fi
  assert_contains "$out" "exit-unconfirmed" "typed agy /exit did not require proof of stop: $out"
  out=$(FM_FAKE_COMPOSER="$frame" FM_FAKE_CY=1 FM_FAKE_STOP_ON_EXIT=1 AGY_TEST_COMMAND="$ROOT/bin/fm-send.sh" \
    run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" /exit) || fail "typed agy /exit did not recognize its stopped pane: $out"
  assert_present "$CASE_DIR/exited" "typed agy /exit omitted Enter"
  rm -f "$FAKEBIN_DIR/agy"
  out=$(AGY_TEST_COMMAND="$ROOT/bin/fm-control.sh" run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" \
    relaunch --note 'continue') || true
  assert_contains "$out" "agy executable not found on PATH" "stopped managed agy was mistaken for a raw probe: $out"

  sed 's/^harness=agy$/harness=claude/' "$state/$id.meta" > "$state/$id.fixture"
  mv "$state/$id.fixture" "$state/$id.meta"
  rm -f "$CASE_DIR/exited"
  printf '❯ unsent draft\n' > "$frame"
  : > "$CASE_DIR/tmux-calls.log"
  FM_FAKE_PANE_COMMAND=claude FM_FAKE_COMPOSER="$frame" FM_FAKE_CY=0 AGY_TEST_COMMAND="$ROOT/bin/fm-send.sh" \
    run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" /no-mistakes >/dev/null || true
  assert_grep '/no-mistakes' "$CASE_DIR/tmux-calls.log" "agy-only guard changed typed sends to Claude"
  assert_grep 'Enter' "$CASE_DIR/tmux-calls.log" "Claude no longer submits typed commands"
  pass "agy exit, relaunch and typed sends protect drafts"
}

test_agy_backlog_commit_failure_cleans_up_only_after_stop() {
  local id keep out file gen
  for keep in 0 1; do
    id="agy-backlog-$keep-$$"
    make_spawn_case "backlog-$keep" "$id"
    printf '%s\n' 'backend = "markdown"' '[markdown]' 'path = "data/backlog.md"' > "$HOME_DIR/.tasks.toml"
    printf '# Backlog\n' > "$HOME_DIR/data/backlog.md"
    cat > "$FAKEBIN_DIR/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --version) echo 'tasks-axi 0.2.4' ;;
  update) echo '--archive-body' ;;
  mv) echo '[<id>...]' ;;
  show) printf '  state: queued\n  held: no\n  blocked: no\n' ;;
  start)
    printf '%s\n' start >> "$FM_FAKE_AGY_CASE/backlog-calls"
    cat "$FM_STATE_OVERRIDE/$FM_FAKE_SPAWN_ID.busy-gen" > "$FM_FAKE_AGY_CASE/failed-gen"
    echo 'error: backlog is unwritable' >&2
    exit 1
    ;;
  *) exit 1 ;;
esac
SH
    chmod +x "$FAKEBIN_DIR/tasks-axi"
    printf 'unrelated caller data\n' > "$CASE_DIR/+"
    if out=$(cd "$CASE_DIR" && FM_FAKE_AGY_KEEP_WINDOW="$keep" run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" \
      --harness agy --mode no-mistakes --yolo off); then
      fail "spawn succeeded despite backlog commit failures: $out"
    fi
    assert_equals 'unrelated caller data' "$(cat "$CASE_DIR/+")" "rollback deleted the caller's + file"
    assert_present "$CASE_DIR/argv.json" "the backlog failure did not follow an actual agy launch: $out"
    assert_equals $'start\nstart' "$(cat "$CASE_DIR/backlog-calls")" "the two backlog writes were not attempted"
    assert_contains "$out" "backlog item could not be moved to In flight" "spawn lost the backlog failure"
    assert_grep 'kill-window' "$CASE_DIR/tmux-calls.log" "spawn did not try to stop agy after backlog failure"
    gen=$(cat "$CASE_DIR/failed-gen")
    [ -n "$gen" ] || fail "backlog attempt did not observe an armed generation"
    for file in "$CASE_DIR/window" "$HOME_DIR/state/$id.meta" "$HOME_DIR/state/$id.busy-state" \
      "$HOME_DIR/state/$id.agy-settings.json" "$HOME_DIR/state/$id.agy-brief.md" \
      "$HOME_DIR/state/$id.agy-state" "$HOME_DIR/state/$id.agy-conversation.$gen"; do
      if [ "$keep" = 1 ]; then
        assert_present "$file" "spawn removed live worker state after an unconfirmed stop"
      else
        assert_absent "$file" "spawn left worker state behind after a confirmed stop"
      fi
    done
  done
  pass "fm-spawn: backlog write failure retires agy bindings only after a confirmed stop"
}

test_agy_is_refused_for_secondmates_and_from_an_agy_primary() {
  local id out rc agy_shell harness
  id="agy-sm-a4-$$"
  make_spawn_case secondmate "$id"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" --harness agy --secondmate)
  rc=$?
  [ "$rc" -ne 0 ] || fail "agy was accepted as a secondmate harness: $out"
  assert_contains "$out" "harness=agy is verified for crewmates and scouts only" \
    "agy secondmate refusal did not name the crew-only boundary: $out"

  id="agy-primary-a5-$$"
  make_spawn_case primary "$id"
  agy_shell="$CASE_DIR/agy-primary/agy"
  mkdir -p "${agy_shell%/*}"
  cp "$(command -v bash)" "$agy_shell"
  for harness in agy claude; do
    out=$(run_spawn --via "$agy_shell" "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness "$harness" \
      --mode no-mistakes --yolo off)
    rc=$?
    [ "$rc" -ne 0 ] || fail "an agy primary dispatched a $harness crewmate: $out"
    assert_contains "$out" "agy cannot run firstmate" "agy primary refusal did not name its boundary: $out"
  done
  assert_no_grep 'new-window' "$CASE_DIR/tmux-calls.log" "agy primary refusal happened after pane creation"
  pass "fm-spawn: agy is refused for secondmates and from an agy primary"
}

test_agy_cannot_claim_outer_primary_lock() {
  local dir outer inner command out rc
  dir="$TMP_ROOT/nested-agy"
  mkdir -p "$dir"
  outer="$dir/claude"
  inner="$dir/agy"
  cp "$(command -v bash)" "$outer"
  cp "$(command -v bash)" "$inner"
  for command in fm-lock.sh fm-session-start.sh; do
    rc=0
    # shellcheck disable=SC2016
    out=$(env -u FM_TASK_ID FM_ROOT_OVERRIDE='' FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" CLAUDECODE=1 \
      "$outer" -c '"$1" -c "$2" _ "$3"; exit $?' _ "$inner" '"$1"; exit $?' "$ROOT/bin/$command" 2>&1) || rc=$?
    expect_code 3 "$rc" "nested agy was not refused by $command: $out"
    assert_contains "$out" "agy cannot run firstmate" "$command omitted the agy refusal"
    assert_absent "$dir/state" "$command wrote state before refusing agy"
  done
  pass "agy cannot claim an outer harness's primary session lock"
}

test_agy_refuses_unverified_backends() {
  local backend id out rc
  for backend in zellij orca cmux; do
    id="agy-$backend-$$"
    make_spawn_case "$backend" "$id"
    out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" --harness agy --backend "$backend" \
      --mode no-mistakes --yolo off)
    rc=$?
    [ "$rc" -ne 0 ] || fail "agy accepted backend=$backend: $out"
    assert_contains "$out" "only on tmux and herdr; backend=$backend is refused" "refusal did not name the backend boundary"
    assert_absent "$CASE_DIR/argv.json" "an unsupported backend launched agy"
  done
  id="agy-raw-zellij-$$"
  make_spawn_case raw-zellij "$id"
  cp /usr/bin/printf "$FAKEBIN_DIR/agy"
  cat > "$FAKEBIN_DIR/zellij" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_AGY_CASE/zellij-calls"
exit 1
SH
  chmod +x "$FAKEBIN_DIR/zellij"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" 'agy %s raw-probe' --backend zellij --scout) || true
  assert_grep '--version' "$CASE_DIR/zellij-calls" "raw agy never reached the zellij preflight: $out"
  pass "fm-spawn: only managed agy launches require tmux or Herdr"
}

test_raw_agy_relaunch_requires_explicit_harness() {
  local id="agy-raw-relaunch-$$" out
  make_spawn_case raw-relaunch "$id"
  cp /usr/bin/printf "$FAKEBIN_DIR/agy"
  out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" "$PROJ_DIR" 'agy %s raw-probe' --scout) || fail "raw agy launch failed: $out"
  assert_absent "$HOME_DIR/state/$id.busy-gen" "raw agy unexpectedly armed a managed bridge"
  : > "$CASE_DIR/tmux-calls.log"
  if out=$(run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" --relaunch); then fail "raw agy was implicitly relaunched"; fi
  assert_contains "$out" "requires an explicit --harness" "fm-spawn lost the raw relaunch refusal: $out"
  if out=$(AGY_TEST_COMMAND="$ROOT/bin/fm-control.sh" run_spawn "$id" "$FAKEBIN_DIR:$BASE_PATH" \
    relaunch --note 'continue'); then fail "fm-control implicitly relaunched raw agy"; fi
  assert_contains "$out" "requires an explicit --harness" "fm-control lost the raw relaunch refusal: $out"
  assert_no_grep 'send-keys' "$CASE_DIR/tmux-calls.log" "raw agy relaunch typed into the pane before refusal"
  pass "both relaunch entry points require an explicit harness for raw agy"
}

# The bridge is driven exactly as agy drives its title command: one payload on
# stdin per state change, the same state repeated across redraws.
bridge_send() {  # <state> <id> <gen> <spawn-gen> <agent-state> [task-count] [conversation]
  printf '{"agent_state":"%s","conversation_id":"%s","task_count":%s}' "$5" "${7:-conv-7}" "${6:-0}" \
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
  local state id=agy-bridge gen seq_after_working file
  state="$TMP_ROOT/bridge-state"
  mkdir -p "$state"
  gen=$("$BUSY_EVENT" arm "$state" "$id") || fail "could not arm the busy contract"

  (umask 022; bridge_send "$state" "$id" "$gen" sg1 authenticating)
  bridge_send "$state" "$id" "$gen" sg1 idle
  assert_equals "busy fm-spawn" "$(classify "$state" "$id")" \
    "agy's startup idle before the launch prompt's turn replaced the seeded busy record"
  assert_absent "$state/$id.turn-ended.sg1" "agy's startup idle published a turn end"

  (umask 022; bridge_send "$state" "$id" "$gen" sg1 working)
  for file in "$state/$id.agy-conversation.$gen" "$state/$id.agy-state"; do
    assert_equals "$file" "$(find "$file" -prune -type f -perm 0600 -print)" "agy callback published a nonprivate sidecar"
  done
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
  assert_equals conv-7 "$(cat "$state/$id.agy-conversation.$gen")" "the resumable conversation id was not kept"

  bridge_send "$state" "$id" "$gen" sg1 reviewing
  assert_equals "unknown agy-title" "$(classify "$state" "$id")" "an unverified agy state did not stay unknown"
  bridge_send "$state" "$id" "$gen" sg1 initializing
  assert_equals "unknown agy-title" "$(classify "$state" "$id")" "a startup state after the first turn did not stay unknown"

  bridge_send "$state" "$id" "g-stale-incarnation" sg1 working 0 wrong-conversation
  assert_equals "unknown agy-title" "$(classify "$state" "$id")" "a stale incarnation's bridge overwrote the live record"
  assert_equals conv-7 "$(cat "$state/$id.agy-conversation.$gen")" "a stale callback overwrote the current conversation"
  assert_absent "$state/$id.agy-conversation.g-stale-incarnation" "a stale callback published a conversation"

  assert_equals "unknown source-mismatch" "$(classify "$state" "$id" claude)" \
    "an agy-title record classified a task of another harness"
  chmod 644 "$state/$id.agy-conversation.$gen" "$state/$id.agy-state"
  (umask 022; bridge_send "$state" "$id" "$gen" sg1 working 0 conv-replacement)
  assert_equals conv-replacement "$(cat "$state/$id.agy-conversation.$gen")" "agy did not replace the conversation"
  for file in "$state/$id.agy-conversation.$gen" "$state/$id.agy-state"; do
    assert_equals "$file" "$(find "$file" -prune -type f -perm 0600 -print)" "agy callback left a replacement sidecar public"
  done
  pass "fm-agy-state.sh: agy's own state drives busy, idle, turn end, and unknown under the busy contract"
}

test_agy_bridge_rejects_unverified_payload_fields() {
  local state="$TMP_ROOT/invalid-callback" id=agy-invalid gen count
  mkdir -p "$state"
  gen=$("$BUSY_EVENT" arm "$state" "$id") || fail "could not arm the busy contract"
  printf '%s\n' '{"agent_state":"idle-background-tasks","task_count":1}' | "$BRIDGE" "$state" "$id" "$gen" sg1 >/dev/null
  assert_equals 'unknown agy-title' "$(classify "$state" "$id")" "a raw background pseudo-state opened the first turn"
  assert_equals "$gen unknown 0" "$(cat "$state/$id.agy-state")" "the pseudo-state set the first-turn latch"
  assert_absent "$state/$id.turn-ended.sg1" "an unverified vendor state published a turn end"

  for count in '"unknown"' '-1' '1.5' 'null'; do
    bridge_send "$state" "$id" "$gen" sg1 working
    printf '{"agent_state":"idle","conversation_id":"wrong|selector","task_count":%s}\n' "$count" \
      | "$BRIDGE" "$state" "$id" "$gen" sg1 >/dev/null
    assert_equals 'unknown agy-title' "$(classify "$state" "$id")" "invalid count $count settled a turn"
    assert_absent "$state/$id.turn-ended.sg1" "invalid count $count published a turn end"
    assert_equals conv-7 "$(cat "$state/$id.agy-conversation.$gen")" "callback truncated the invalid conversation selector"
  done
  printf '%s\n' '{"agent_state":"idle"}' | "$BRIDGE" "$state" "$id" "$gen" sg1 >/dev/null
  assert_equals 'idle agy-title' "$(classify "$state" "$id")" "valid idle with omitted task count did not settle"
  assert_present "$state/$id.turn-ended.sg1" "valid idle failed to publish a turn end"
  pass "agy lifecycle rejects malformed callback fields before settling a turn"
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

herdr_composer_state() {  # <styled-file> <harness>
  (
    # shellcheck source=bin/backends/herdr.sh
    . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_capture_ansi() { cat "$capture"; }
    capture=$1
    fm_backend_herdr_composer_state "fake:w1:p2" "$2"
  )
}

test_agy_framed_composer_reads_structurally() {
  local dir fb styled rule
  dir="$TMP_ROOT/composer"
  fb=$(make_composer_fakebin "$dir")
  styled="$dir/styled.txt"
  rule=$'\033[90m────────────────────────────────────────\033[39m'
  # agy 1.5.21's fresh composer: the mode placeholder in base bright black.
  printf '  DONE\n%s\n\033[94m>\033[39m \033[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\033[39m\n%s\n? for shortcuts\n' \
    "$rule" "$rule" > "$styled"
  assert_equals empty "$(composer_state "$fb" "$styled" 2 agy)" "agy's placeholder-only composer did not read empty"
  assert_equals empty "$(herdr_composer_state "$styled" agy)" "Herdr did not recognize agy's framed placeholder"
  # Herdr 0.9.5 captures the same bright black foreground as indexed color 8.
  printf '%s\n\033[0m\033[38;5;12m>\033[0m \033[0m\033[38;5;8mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\033[0m\n%s\n' \
    "$rule" "$rule" > "$styled"
  assert_equals empty "$(herdr_composer_state "$styled" agy)" "Herdr refused agy's indexed bright-black placeholder"
  printf '  DONE\n%s\n> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\n%s\n' \
    "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "agy discarded an unstyled draft matching the placeholder text"
  assert_equals pending "$(herdr_composer_state "$styled" agy)" "Herdr discarded an agy draft matching the placeholder text"
  printf '  DONE\n%s\n> Type a message...\n%s\n' "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "tmux discarded an agy draft matching another adapter's placeholder"
  assert_equals pending "$(herdr_composer_state "$styled" agy)" "Herdr discarded an agy draft matching another adapter's placeholder"
  printf '❯ Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\n' > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 0 claude)" "tmux discarded another harness's draft"
  assert_equals pending "$(herdr_composer_state "$styled" claude)" "Herdr discarded another harness's draft"
  printf '  DONE\n%s\n\033[94m>\033[39m\n%s\n? for shortcuts\n' "$rule" "$rule" > "$styled"
  assert_equals empty "$(composer_state "$fb" "$styled" 2 agy)" "agy's framed bare prompt did not read empty"
  assert_equals unknown "$(composer_state "$fb" "$styled" 2 '')" \
    "a framed bare > outside an agy pane was trusted as an agent composer"
  printf '  DONE\n%s\n\033[94m>\033[39m deploy the thing\n%s\n? for shortcuts\n' "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "agy's typed draft did not read pending"
  printf '%s\n\033[94m>\033[39m a long draft that wraps\nonto a second composer row\n%s\n' "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "agy's wrapped draft continuation did not read pending"
  printf '%s\n> a draft that wraps\nType a message...\n%s\n' "$rule" "$rule" > "$styled"
  assert_equals pending "$(composer_state "$fb" "$styled" 2 agy)" "tmux discarded a wrapped draft on another adapter's placeholder"
  assert_equals pending "$(herdr_composer_state "$styled" agy)" "Herdr discarded a wrapped draft on another adapter's placeholder"
  printf 'Resume with -c (or command below):\nagy --conversation=abc\n> \n' > "$styled"
  assert_equals unknown "$(composer_state "$fb" "$styled" 2 agy)" "an exited agy pane's shell prompt read as an empty composer"
  pass "tmux and Herdr recognize only agy's styled placeholder as empty"
}

test_agy_outer_frame_keeps_multiline_drafts_pending() {
  local dir fb styled rule draft cursor scrollback
  dir="$TMP_ROOT/outer-frame"
  fb=$(make_composer_fakebin "$dir")
  styled="$dir/styled.txt"
  scrollback=$(printf '─%.0s' {1..100})
  rule=$(printf '─%.0s' {1..80})
  printf '%s\nEarlier output\n%s\n>\n%s\n? for shortcuts\n' "$scrollback" "$rule" "$rule" > "$styled"
  assert_equals empty "$(composer_state "$fb" "$styled" 3 agy)" "tmux used an earlier transcript rule as the composer width"
  assert_equals empty "$(herdr_composer_state "$styled" agy)" "Herdr used an earlier transcript rule as the composer width"
  printf '%s\n> first line\n%s\n>\n%s\n' "$scrollback" "$rule" "$rule" > "$styled"
  assert_equals unknown "$(composer_state "$fb" "$styled" 3 agy)" "tmux trusted a narrower frame inside an unfinished wider frame"
  assert_equals unknown "$(herdr_composer_state "$styled" agy)" "Herdr trusted a narrower frame inside an unfinished wider frame"
  rule='────────────────────────────────────────'
  for draft in $'> first line\n| task |' $'> first line\n──\n>\n──' $'> first line\n2\n3\n4\n5\n6\n7\n8\n9\n10'; do
    printf '%s\n%s\n%s\n? for shortcuts\n' "$rule" "$draft" "$rule" > "$styled"
    cursor=$(printf '%s\n' "$draft" | wc -l | tr -d ' ')
    assert_equals pending "$(composer_state "$fb" "$styled" "$cursor" agy)" "tmux did not protect the agy draft: $draft"
    assert_equals pending "$(herdr_composer_state "$styled" agy)" "Herdr did not protect the agy draft: $draft"
  done
  printf '%s\n> first line\n%s\n>\n%s\n? for shortcuts\n' "$rule" "$rule" "$rule" > "$styled"
  assert_equals unknown "$(composer_state "$fb" "$styled" 3 agy)" "tmux treated a full-width rule inside a draft as an empty frame"
  assert_equals unknown "$(herdr_composer_state "$styled" agy)" "Herdr treated a full-width rule inside a draft as an empty frame"
  printf '%s\n>\n%s\n\n%s\n>\n%s\n' "$rule" "$rule" "$rule" "$rule" > "$styled"
  assert_equals unknown "$(composer_state "$fb" "$styled" 5 agy)" "tmux trusted one of two candidate frames as empty"
  assert_equals unknown "$(herdr_composer_state "$styled" agy)" "Herdr trusted one of two candidate frames as empty"
  pass "agy's outer frame protects multiline drafts on tmux and Herdr"
}

test_agy_doorbell_requires_empty_composer() (
  local dir fb capture rule backend target rc rec draft
  dir="$TMP_ROOT/agy-doorbell"
  fb=$(make_composer_fakebin "$dir")
  capture="$dir/composer"
  rule='────────────────────────────────────────'
  # shellcheck source=bin/fm-backend.sh
  . "$ROOT/bin/fm-backend.sh"
  # shellcheck source=bin/fm-task-inbox-lib.sh
  . "$ROOT/bin/fm-task-inbox-lib.sh"
  export PATH="$fb:$PATH" FM_FAKE_STYLED="$capture"
  if ! fm_backend_source tmux || ! fm_backend_source herdr; then
    fail "could not load composer adapters"
  fi
  fm_backend_herdr_composer_state() { herdr_composer_state "$capture" "$2"; }
  fm_backend_agent_state() { printf alive; }
  fm_backend_send_text_submit() { printf '%s\n' "$1" >> "$dir/submits"; printf empty; }
  rec=$(fm_task_inbox_write "$dir" agy-inbox "Keep this instruction queued") || fail "could not queue fixture steer"
  for backend in tmux herdr; do
    case "$backend" in tmux) target=fake:fm-agy-inbox ;; herdr) target=fake:w1:p2 ;; esac
    for draft in "> draft" "$(printf '> draft\n%s\n>' "$rule")"; do
      printf '%s\n%s\n%s\n' "$rule" "$draft" "$rule" > "$capture"
      FM_FAKE_CY=$(printf '%s\n' "$draft" | wc -l | tr -d ' ')
      export FM_FAKE_CY
      rc=0
      fm_task_inbox_ring "$backend" "$target" "$rec" fm-agy-inbox agy || rc=$?
      expect_code 1 "$rc" "$backend agy doorbell should defer when empty input is unproven"
      assert_absent "$dir/submits" "$backend attempted to send keystrokes to an unproven agy composer"
      assert_equals "$rec" "$(fm_task_inbox_oldest_unhandled "$dir" agy-inbox)" "$backend lost the queued steer"
    done
  done
  printf '%s\n>\n%s\n' "$rule" "$rule" > "$capture"
  FM_FAKE_CY=1
  for backend in tmux herdr; do
    case "$backend" in tmux) target=fake:fm-agy-inbox ;; herdr) target=fake:w1:p2 ;; esac
    fm_task_inbox_ring "$backend" "$target" "$rec" fm-agy-inbox agy || fail "$backend could not ring an empty agy composer"
  done
  assert_equals $'tmux\nherdr' "$(cat "$dir/submits")" "empty agy composers did not reach the backend"
  pass "agy doorbells wait for a proven empty composer on tmux and Herdr"
)

test_agy_launch_carries_autonomy_model_effort_and_session_settings
test_agy_rejects_unsupported_effort_before_launch
test_raw_launch_preserves_agy_template_tokens
test_agy_teardown_preserves_dotted_sibling
test_agy_launch_requires_first_turn_and_proven_stop
test_agy_missing_binary_refuses_before_pane_creation
test_agy_relaunch_missing_binary_preserves_current_worker
test_agy_typed_paths_preserve_drafts
test_agy_backlog_commit_failure_cleans_up_only_after_stop
test_agy_is_refused_for_secondmates_and_from_an_agy_primary
test_agy_cannot_claim_outer_primary_lock
test_agy_refuses_unverified_backends
test_raw_agy_relaunch_requires_explicit_harness
test_agy_bridge_reports_agy_lifecycle_and_keeps_unverified_states_unknown
test_agy_bridge_rejects_unverified_payload_fields
test_agy_ancestry_is_detected_by_its_exact_process_name
test_agy_framed_composer_reads_structurally
test_agy_outer_frame_keeps_multiline_drafts_pending
test_agy_doorbell_requires_empty_composer
