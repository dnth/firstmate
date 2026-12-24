#!/usr/bin/env bash
# Behavior tests for bin/fm-budget.sh: the live-ops deadline wrapper and the
# watcher's over-budget backstop (bin/fm-watch.sh liveops_budget_tick).
#
# The contract these protect: a live-ops step that runs past its declared
# budget stops through its declared safe stop action and comes to the captain
# as a keyed decision, even while it is still progressing; a budget with no
# stop action is refused unless the captain approved escalate-only; the
# watcher escalates an over-budget in-flight step the wrapper did not, and a
# resolved key ends that escalation.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-budget)
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
mkdir -p "$HOME_DIR/data/live1" "$STATE" "$HOME_DIR/config" "$HOME_DIR/projects"
cat > "$HOME_DIR/data/live1/brief.md" <<'EOF'
# Task
Live-ops fixture.

Budget: sig 2s stop-signal TERM
Budget: cmd 2s stop-command touch "$STOP_MARK"; kill -TERM -- -"$FM_BUDGET_STEP_PID"
Budget: slow 2s stop-command printf '%s\n' 'blocked [key=budget-slow]: slow over budget 2s; supervisor backstop' 'resolved [key=budget-slow]: answered: captain says stand down' >> "$STOP_STATUS"; kill -TERM -- -"$FM_BUDGET_STEP_PID"
Budget: esc 2s escalate-only 2026-12-11 captain: "let it finish"
EOF
STATUS="$STATE/live1.status"

run_budget() {  # <step> <command...>
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-budget.sh" run live1 "$@"
}

line_count() {  # <file> <fixed-string>
  grep -cF -- "$2" "$1" 2>/dev/null || true
}

# A progressing step past a stop-signal budget: no line before the budget,
# then the signal stops the step and the keyed blocked line lands.
test_signal_stop_at_deadline_not_before() {
  local ticks="$TMP_ROOT/sig.ticks" pid rc before after
  : > "$STATUS"
  run_budget sig -- bash -c "while :; do echo tick >> '$ticks'; sleep 0.2; done" &
  pid=$!
  sleep 1
  assert_equals 0 "$(line_count "$STATUS" 'budget-sig')" "the over-budget line landed before the budget"
  before=$(wc -l < "$ticks")
  sleep 0.5
  after=$(wc -l < "$ticks")
  [ "$after" -gt "$before" ] || fail "the fixture step was not progressing before its budget"
  rc=0
  wait "$pid" || rc=$?
  expect_code 124 "$rc" "a budget that fired its stop action"
  assert_grep 'blocked [key=budget-sig]: sig over budget 2s; stop-signal TERM sent, step exited 143' "$STATUS" \
    "the wrapper did not append the keyed over-budget line after stopping the step"
  before=$(wc -l < "$ticks")
  sleep 0.6
  assert_equals "$before" "$(wc -l < "$ticks")" "the step kept progressing after its stop signal"
  assert_absent "$STATE/live1.budget/sig" "a stopped step's run record must be removed"
  pass "stop-signal: no line before the budget; at it the step stops and the keyed blocked line lands"
}

test_stop_command_runs_the_declared_action() {
  local mark="$TMP_ROOT/stop-command.ran" rc=0
  : > "$STATUS"
  STOP_MARK="$mark" run_budget cmd -- sleep 30 || rc=$?
  expect_code 124 "$rc" "a budget that fired its stop command"
  assert_present "$mark" "the declared stop command did not run"
  assert_grep 'blocked [key=budget-cmd]: cmd over budget 2s; stop-command exited 0, step exited 143' "$STATUS" \
    "the over-budget line must report the stop command and the step's exit"
  pass "stop-command: the declared command stops the step and the outcome is reported"
}

# A stop action that outlasts the backstop's grace: the backstop escalates and
# the captain resolves the key while the stop runs. The stop command writes
# those two lines itself, standing in for the backstop and firstmate.
test_late_wrapper_outcome_keeps_resolved_key_closed() {
  local rc=0
  : > "$STATUS"
  STOP_STATUS="$STATUS" run_budget slow -- sleep 30 || rc=$?
  expect_code 124 "$rc" "a budget that fired its stop command"
  assert_equals 1 "$(line_count "$STATUS" 'blocked [key=budget-slow]')" "the wrapper escalated a key that was already escalated"
  assert_not_contains "$(open_decisions)" "budget-slow" "the wrapper's late outcome reopened a resolved key"
  assert_grep 'working: budget-slow slow over budget 2s; stop-command exited 0, step exited 143' "$STATUS" \
    "the wrapper must still record the stop outcome"
  pass "stop-command: a key resolved while the stop runs stays resolved after the wrapper reports"
}

test_escalate_only_escalates_and_lets_the_step_finish() {
  local done_mark="$TMP_ROOT/esc.done" release="$TMP_ROOT/esc.release" pid rc=0
  : > "$STATUS"
  # The step runs until the test releases it, so the escalation is observed
  # while it is still running regardless of host load.
  run_budget esc -- bash -c "while [ ! -e '$release' ]; do sleep 0.1; done; touch '$done_mark'" &
  pid=$!
  for _ in $(seq 1 300); do
    [ "$(line_count "$STATUS" 'budget-esc')" -eq 0 ] || break
    sleep 0.1
  done
  assert_grep 'blocked [key=budget-esc]: esc over budget 2s; escalate-only (captain-approved), step still running' "$STATUS" \
    "escalate-only must escalate at the budget while the step runs on"
  assert_absent "$done_mark" "the fixture step finished before the escalation was checked"
  : > "$release"
  wait "$pid" || rc=$?
  expect_code 0 "$rc" "an escalate-only step that finished on its own"
  assert_present "$done_mark" "escalate-only must not stop the step"
  pass "escalate-only: the step is escalated at the budget and never stopped"
}

test_budget_without_stop_action_is_refused() {
  local home="$TMP_ROOT/refuse-home" mark="$TMP_ROOT/refused.ran" out rc=0
  mkdir -p "$home/data/live2" "$home/state"
  printf '%s\n' 'Budget: redis 30m' > "$home/data/live2/brief.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-budget.sh" run live2 redis -- touch "$mark" 2>&1) || rc=$?
  expect_code 2 "$rc" "running a step of a brief whose budget names no stop action"
  assert_contains "$out" "names no stop action" "the refusal must say the stop action is missing"
  assert_absent "$mark" "a refused step must not run"
  out=$(printf '%s\n' 'Budget: redis 30m escalate-only' | "$ROOT/bin/fm-budget.sh" parse - 2>&1) && fail "escalate-only without the captain's approval must be refused"
  assert_contains "$out" "escalate-only needs the captain's approval" "the refusal must ask for the captain's approval"
  out=$(printf '%s\n' 'Budget: redis 30m stop-signal SIGTERM' | "$ROOT/bin/fm-budget.sh" parse - 2>&1) && fail "a SIG-prefixed signal name must be refused"
  assert_contains "$out" "stop-signal needs one signal name such as TERM" "the refusal must ask for a plain signal name"
  rc=0
  out=$(run_budget sig touch "$mark" 2>&1) || rc=$?
  expect_code 2 "$rc" "running a step without the -- separator"
  assert_absent "$mark" "a step run without the -- separator must not run"
  pass "a budget with no stop action, escalate-only with no approval, a SIG-prefixed signal, or a run without -- is refused"
}

# A step that ended inside its budget after its wrapper was killed: the
# backstop drops its record and never escalates it.
test_watcher_drops_step_that_ended_in_budget() {
  local gone_step gone_wrapper now
  : > "$STATUS"
  fm_write_meta "$STATE/live1.meta" "kind=ship" "mode=no-mistakes"
  mkdir -p "$STATE/live1.budget"
  bash -c 'exit 0' &
  gone_step=$!
  wait "$gone_step"
  bash -c 'exit 0' &
  gone_wrapper=$!
  wait "$gone_wrapper"
  now=$(date +%s)
  printf 'task=live1\nstep=redis\nseconds=60\nstarted=%s\noffset=0\npid=%s\nwrapper=%s\nstop=signal\n' \
    "$((now - 30))" "$gone_step" "$gone_wrapper" > "$STATE/live1.budget/redis"
  run_watch_tick >/dev/null
  assert_absent "$STATE/live1.budget/redis" "the record of a step that ended inside its budget must be removed"
  assert_equals 0 "$(line_count "$STATUS" 'budget-redis')" "a step that ended inside its budget was escalated"
  rm -f "$STATE/live1.meta"
  rm -rf "$STATE/live1.budget"
  pass "watcher: a step that ended inside its budget with its wrapper gone is not escalated"
}

# Source the watcher with this home's state, run its budget tick once, and
# print "surfaced" when its signal scan then classifies the status file as
# actionable, the path that brings a blocked line to firstmate.
run_watch_tick() {
  # shellcheck disable=SC2016  # the script runs in the child bash
  FM_HOME="$HOME_DIR" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$STATE" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    bash -c '. "$1/bin/fm-watch.sh"; liveops_budget_tick; if signal_files_actionable "$2"; then echo surfaced; fi' \
    _ "$ROOT" "$STATUS"
}

open_decisions() {
  # shellcheck disable=SC2016  # the script runs in the child bash
  bash -c '. "$1/bin/fm-classify-lib.sh"; status_open_decisions "$2"' _ "$ROOT" "$STATUS"
}

# A progressing in-flight step whose wrapper is gone: the watcher escalates it
# at its budget, once, and a resolved key stops re-escalation.
test_watcher_escalates_progressing_step_until_resolved() {
  local ticks="$TMP_ROOT/watch.ticks" step_pid dead_wrapper now surfaced
  : > "$STATUS"
  fm_write_meta "$STATE/live1.meta" "kind=ship" "mode=no-mistakes"
  mkdir -p "$STATE/live1.budget"
  bash -c "while :; do echo tick >> '$ticks'; sleep 0.2; done" &
  step_pid=$!
  bash -c 'exit 0' &
  dead_wrapper=$!
  wait "$dead_wrapper"
  now=$(date +%s)
  printf 'task=live1\nstep=redis\nseconds=60\nstarted=%s\noffset=0\npid=%s\nwrapper=%s\nstop=signal\n' \
    "$((now - 30))" "$step_pid" "$dead_wrapper" > "$STATE/live1.budget/redis"

  run_watch_tick >/dev/null
  assert_equals 0 "$(line_count "$STATUS" 'budget-redis')" "the watcher escalated a step still inside its budget"

  printf 'task=live1\nstep=redis\nseconds=60\nstarted=%s\noffset=0\npid=%s\nwrapper=%s\nstop=signal\n' \
    "$((now - 90))" "$step_pid" "$dead_wrapper" > "$STATE/live1.budget/redis"
  surfaced=$(run_watch_tick)
  kill -0 "$step_pid" 2>/dev/null || fail "the fixture step must still be progressing"
  assert_grep "blocked [key=budget-redis]: redis over budget 60s; supervisor backstop: the deadline wrapper is gone, so no stop action ran; step pid $step_pid still running" "$STATUS" \
    "the watcher did not escalate the progressing over-budget step"
  assert_contains "$(open_decisions)" "budget-redis" "the over-budget line must open the keyed decision"
  assert_equals surfaced "$surfaced" "the watcher's signal scan must surface the over-budget line"

  run_watch_tick >/dev/null
  assert_equals 1 "$(line_count "$STATUS" 'budget-redis')" "an open over-budget decision was escalated twice"

  printf '%s\n' 'resolved [key=budget-redis]: answered: captain says let it run' >> "$STATUS"
  run_watch_tick >/dev/null
  assert_equals 1 "$(line_count "$STATUS" 'blocked [key=budget-redis]')" "a resolved over-budget key was escalated again"
  assert_not_contains "$(open_decisions)" "budget-redis" "the resolved key must close the decision"

  kill "$step_pid" 2>/dev/null || true
  wait "$step_pid" 2>/dev/null || true
  rm -f "$STATE/live1.meta"
  rm -rf "$STATE/live1.budget"
  pass "watcher: a progressing over-budget step is escalated once as a keyed decision, and resolving it ends that"
}

# The live-ops wrapper is firstmate's deploy helper, so a project registered
# no-deploys must not run any budgeted step: run refuses before the command
# starts, while a registered project without the switch runs as before.
test_no_deploys_project_refuses_budgeted_steps() {
  local mark="$TMP_ROOT/no-deploys.ran" out rc=0
  printf '%s\n' '- kcc-chatbot [no-mistakes-prod-only +no-deploys] - fixture (added 2026-01-01)' \
    '- plain-proj [direct-PR] - fixture (added 2026-01-01)' > "$HOME_DIR/data/projects.md"
  mkdir -p "$HOME_DIR/data/deploy1" "$HOME_DIR/data/plain1"
  printf '# Task\nDeploy fixture.\n\nBudget: release 30s stop-signal TERM\n' > "$HOME_DIR/data/deploy1/brief.md"
  printf '# Task\nPlain fixture.\n\nBudget: release 30s stop-signal TERM\n' > "$HOME_DIR/data/plain1/brief.md"
  printf 'kind=ship\nproject=%s\n' "$HOME_DIR/projects/kcc-chatbot" > "$STATE/deploy1.meta"
  printf 'kind=ship\nproject=%s\n' "$HOME_DIR/projects/plain-proj" > "$STATE/plain1.meta"

  out=$(FM_HOME="$HOME_DIR" "$ROOT/bin/fm-budget.sh" run deploy1 release -- touch "$mark" 2>&1) || rc=$?
  expect_code 2 "$rc" "a budgeted step for a no-deploys project"
  assert_contains "$out" "registered no-deploys" "the refusal did not name the switch"
  assert_absent "$mark" "the refused step still ran"
  assert_absent "$STATE/deploy1.budget/release" "a refused step left a run record"

  rc=0
  FM_HOME="$HOME_DIR" "$ROOT/bin/fm-budget.sh" run plain1 release -- touch "$mark" || rc=$?
  expect_code 0 "$rc" "a budgeted step for a project without the switch"
  assert_present "$mark" "a step for a project without the switch did not run"
  rm -f "$HOME_DIR/data/projects.md" "$STATE/deploy1.meta" "$STATE/plain1.meta"
  pass "no-deploys: run refuses every budgeted step for the project, and an unswitched project runs"
}

test_signal_stop_at_deadline_not_before
test_stop_command_runs_the_declared_action
test_no_deploys_project_refuses_budgeted_steps
test_late_wrapper_outcome_keeps_resolved_key_closed
test_escalate_only_escalates_and_lets_the_step_finish
test_budget_without_stop_action_is_refused
test_watcher_escalates_progressing_step_until_resolved
test_watcher_drops_step_that_ended_in_budget
