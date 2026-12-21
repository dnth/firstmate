#!/usr/bin/env bash
# tests/fm-spawn-fm-home-export.test.sh - behavior tests for the operational
# home a worker receives from fm-spawn.sh.
#
# A pane-owning backend does not inherit the spawner's environment, and a
# shared tmux session may carry another home's FM_HOME. Every ship and scout
# launch and pane must therefore carry the launching home, and a secondmate
# must receive its own home, never the parent's. The fake tmux records the
# pre-launch exports and the staged launch script, and both are executed in a
# synthetic pane environment so the assertions cover the environment the worker
# and its agent really start with, not only the emitted text.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-fm-home)
# A home no spawn here owns: the synthetic pane carries it to prove the explicit
# export overrides an inherited value instead of merely filling an empty one.
FOREIGN_HOME="$TMP_ROOT/foreign-main-home"
mkdir -p "$FOREIGN_HOME"

make_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  # Fake tmux: answers the pane-path query, honors the launch probe, appends the
  # staged script's content after its typed line, and logs every text payload
  # (the GOTMPDIR and FM_HOME exports and the typed launch) in send order.
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session|new-window|kill-window) exit 0 ;;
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
    if [ -n "${FM_FAKE_SEND_LOG:-}" ]; then
      shift
      skip_next=
      for a in "$@"; do
        if [ -n "$skip_next" ]; then skip_next=; continue; fi
        case "$a" in
          -t) skip_next=1; continue ;;
          -l) continue ;;
          Enter|C-m) continue ;;
          *)
            printf '%s\n' "$a" >> "$FM_FAKE_SEND_LOG"
            case "$a" in
              /bin/bash\ */*.fm-launch-*)
                script=${a#/bin/bash }
                script=${script#\'}
                script=${script%\'}
                [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_SEND_LOG"
                ;;
            esac
            ;;
        esac
      done
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  # A probe agent: reports the FM_HOME its own process really received. The one
  # exec'd by the staged launch replaces the pane process, exactly as in a pane.
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FM_HOME-unset}" > "${FM_FAKE_AGENT_HOME_LOG:?}"
SH
  chmod +x "$fakebin/claude"
  printf '%s\n' "$fakebin"
}

# make_case <name> <harness> <id>: echoes
# "<case-dir>|<home>|<project>|<worktree>|<fakebin>|<send-log>|<id>".
make_case() {
  local name=$1 harness=$2 id=$3 case_dir home proj wt fakebin sendlog
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  sendlog="$case_dir/pane.log"
  fakebin=$(make_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  printf '%s\n' "$$" > "$home/state/.lock"
  printf '%s off\n' "$$" > "$home/state/.trace-context-effective"
  touch "$home/state/.last-watcher-beat"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$sendlog|$id"
}

# make_secondmate_home <dir> <id>: a secondmate home validated like a real one.
make_secondmate_home() {
  local sm=$1 id=$2
  mkdir -p "$sm/bin" "$sm/data" "$sm/state" "$sm/config" "$sm/projects"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
}

# run_spawn <home> <wt> <fakebin> <sendlog> <args...>
run_spawn() {
  local home=$1 wt=$2 fakebin=$3 sendlog=$4
  shift 4
  : > "$sendlog"
  env FM_BACKEND=tmux FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    HERDR_ENV='' HERDR_PANE_ID='' HERDR_SESSION='' HERDR_SOCKET_PATH='' \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    CLAUDE_CONFIG_DIR='' FM_FAKE_SEND_LOG="$sendlog" PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR SEND_LOG CASE_ID <<EOF
$1
EOF
}

# The pane's pre-launch exports, exactly as the pane shell received them: the
# typed launch line and the staged script's own content are excluded.
pane_exports() { sed -n '/^\/bin\/bash /q;p' "$1" | grep '^export '; }

# The staged launch script path from the typed short invocation.
launch_script() {
  local typed
  typed=$(grep -m1 '^/bin/bash ' "$1")
  [ -n "$typed" ] || fail "no typed launch line was sent to the pane: $(cat "$1")"
  typed=${typed#/bin/bash }
  printf '%s' "${typed#\'}" | sed "s/'$//"
}

# Run a command in a synthetic pane that already carries another home.
run_in_pane() {  # <command> <agent-log>
  local command=$1 agent_log=$2
  env -i HOME="$TMP_ROOT/pane-home" PATH="$FAKEBIN_DIR:$PATH" TERM=xterm \
    TMUX=synthetic-pane FM_HOME="$FOREIGN_HOME" \
    FM_FAKE_AGENT_HOME_LOG="$agent_log" \
    /bin/sh -c "$command"
}

# A ship and a scout work for the home that launched them: the staged launch
# starts its agent with that home even when the pane carries another one.
test_ship_and_scout_launch_carry_the_active_home() {
  local kind rec out status want seen launch script agent_log
  for kind in ship scout; do
    rec=$(make_case "active-$kind" claude "home-$kind-a1")
    read_case "$rec"
    want=$(cd "$HOME_DIR" && pwd -P)
    case "$kind" in
    ship) out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SEND_LOG" "$CASE_ID" "$PROJ_DIR" --mode no-mistakes --yolo off) ;;
    scout) out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SEND_LOG" "$CASE_ID" "$PROJ_DIR" --scout) ;;
    esac
    status=$?
    expect_code 0 "$status" "$kind spawn should succeed: $out"
    assert_contains "$out" "spawned $CASE_ID" "$kind spawn did not report success"
    launch=$(cat "$SEND_LOG")
    case "$launch" in
      *"export FM_HOME='$want';"*) ;;
      *) fail "$kind staged launch does not lead with its own home: $launch" ;;
    esac
    [ "$want" != "$ROOT" ] || fail "$kind: the launching home must differ from the code root"
    script=$(launch_script "$SEND_LOG")
    agent_log="$CASE_DIR/agent-home"
    seen=$(run_in_pane "/bin/bash '$script'" "$agent_log") \
      || fail "$kind: the emitted launch failed to run"
    [ -s "$agent_log" ] || fail "$kind: the agent probe did not run"
    assert_equals "$want" "$(cat "$agent_log")" \
      "a $kind agent must start with the launching home, overriding the pane's inherited home"
  done
  pass "ship and scout launches give their agent the launching home, not the inherited one"
}

# The pane shell itself carries that home, so a helper the worker runs before
# or outside its agent resolves the launching home too.
test_worker_pane_carries_the_active_home() {
  local kind rec out status want exports seen launch
  for kind in ship scout; do
    rec=$(make_case "pane-$kind" claude "pane-$kind-a1")
    read_case "$rec"
    want=$(cd "$HOME_DIR" && pwd -P)
    case "$kind" in
    ship) out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SEND_LOG" "$CASE_ID" "$PROJ_DIR" --mode no-mistakes --yolo off) ;;
    scout) out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SEND_LOG" "$CASE_ID" "$PROJ_DIR" --scout) ;;
    esac
    status=$?
    expect_code 0 "$status" "$kind spawn should succeed: $out"
    assert_grep "export FM_HOME='$want'" "$SEND_LOG" "$kind pane did not receive an explicit FM_HOME export"
    # The FM_HOME export rides the same pre-launch site as GOTMPDIR and lands
    # before the launch itself.
    local gotmp_line fmhome_line launch_line
    gotmp_line=$(grep -n '^export GOTMPDIR=' "$SEND_LOG" | tail -1 | cut -d: -f1)
    fmhome_line=$(grep -n '^export FM_HOME=' "$SEND_LOG" | head -1 | cut -d: -f1)
    launch_line=$(grep -n '^/bin/bash ' "$SEND_LOG" | tail -1 | cut -d: -f1)
    [ -n "$gotmp_line" ] && [ -n "$fmhome_line" ] || fail "$kind pane log is missing a pre-launch export"
    [ "$fmhome_line" -gt "$gotmp_line" ] || fail "$kind: FM_HOME export must ride the GOTMPDIR pre-launch site"
    [ "$fmhome_line" -lt "$launch_line" ] || fail "$kind: FM_HOME export must precede the launch"
    exports=$(pane_exports "$SEND_LOG")
    seen=$(run_in_pane "$exports
printf '%s\n' \"\${FM_HOME-unset}\"" "$CASE_DIR/pane-agent")
    assert_equals "$want" "$seen" \
      "a $kind pane shell must override an inherited foreign FM_HOME before launch"
  done
  pass "ship and scout pane shells export the launching home over any inherited value"
}

# A secondmate is its own home: neither its launch nor its pane may receive the
# parent's home, even though the parent is the process that spawned it.
test_secondmate_keeps_its_own_home() {
  local rec sm out status parent want exports seen script agent_log launch
  rec=$(make_case secondmate-home claude sm-home-a1)
  read_case "$rec"
  parent=$(cd "$HOME_DIR" && pwd -P)
  sm="$CASE_DIR/secondmate-home"
  make_secondmate_home "$sm" "$CASE_ID"
  want=$(cd "$sm" && pwd -P)
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SEND_LOG" "$CASE_ID" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate spawn should succeed: $out"
  assert_contains "$out" "spawned $CASE_ID" "secondmate spawn did not report success"
  launch=$(cat "$SEND_LOG")
  case "$launch" in
    *"FM_HOME='$want'"*) ;;
    *) fail "secondmate launch does not carry its own home: $launch" ;;
  esac
  case "$launch" in
    *"FM_HOME='$parent'"*) fail "secondmate launch carried the parent home" ;;
  esac
  script=$(launch_script "$SEND_LOG")
  agent_log="$CASE_DIR/agent-home"
  seen=$(run_in_pane "/bin/bash '$script'" "$agent_log") \
    || fail "secondmate: the emitted launch failed to run"
  assert_equals "$want" "$(cat "$agent_log")" "a secondmate agent must start with its own home"
  exports=$(pane_exports "$SEND_LOG")
  seen=$(run_in_pane "$exports
printf '%s\n' \"\${FM_HOME-unset}\"" "$CASE_DIR/pane-agent")
  assert_equals "$want" "$seen" "a secondmate pane shell must carry its own home, never the parent's"
  pass "a secondmate launch and pane carry their own home, never the parent's"
}

# A fresh spawn over a park record a failed teardown left behind must not start
# its new agent parked: docs/agent-control.md says any spawn drops the record.
test_fresh_spawn_drops_a_leftover_park_record() {
  local rec out status park
  rec=$(make_case fresh-unpark claude "unpark-a1")
  read_case "$rec"
  park="$HOME_DIR/state/$CASE_ID.control-parked"
  printf 'parked_at=1 outcome=stopped\n' > "$park"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$SEND_LOG" "$CASE_ID" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "fresh spawn should succeed: $out"
  assert_contains "$out" "spawned $CASE_ID" "fresh spawn did not report success"
  [ ! -e "$park" ] || fail "a freshly spawned worker kept a leftover control-park record"
  pass "a fresh spawn drops a leftover control-park record"
}

test_ship_and_scout_launch_carry_the_active_home
test_worker_pane_carries_the_active_home
test_fresh_spawn_drops_a_leftover_park_record
test_secondmate_keeps_its_own_home

echo "# all fm-spawn-fm-home-export tests passed"
