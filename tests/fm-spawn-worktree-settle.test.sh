#!/usr/bin/env bash
# Regression test for the fm-spawn.sh treehouse-get worktree-detection settle
# loop (bin/fm-spawn.sh, the `for _ in $(seq 1 60)` loop after `treehouse get`).
#
# On some tmux/WSL setups a brand-new window's pane_current_path transiently
# reports a stale, unrelated-but-real path on the very first poll, before the
# pane actually settles into the worktree treehouse get moved it to. That stale
# path still passes the loop's "differs from the project" check and
# validate_spawn_worktree's "is a real, distinct worktree" check (it IS a real
# git checkout, just the wrong one), so a naive single-read loop silently
# records the wrong worktree= in state/<id>.meta. This test simulates that
# transient-then-settled pane_current_path sequence with a fake tmux and
# asserts the recorded worktree resolves to the real, settled worktree, never
# the stale first read.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-settle)

# make_settle_fakebin <dir> builds a fake tmux whose `#{pane_current_path}`
# query returns FM_FAKE_PANE_STALE for the first FM_FAKE_PANE_STALE_READS
# calls, then FM_FAKE_PANE_PATH forever after - reproducing a pane that
# transiently reports a stale cwd before settling into the real worktree.
make_settle_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *pane_current_path*)
    countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    n=$((n + 1))
    printf '%s\n' "$n" > "$countfile"
    if [ "$n" -le "${FM_FAKE_PANE_STALE_READS:-0}" ]; then
      printf '%s\n' "${FM_FAKE_PANE_STALE:-}"
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
  *pane_current_command*)
    if [ "${FM_FAKE_TMUX_ACTIVE:-0}" = 1 ]; then printf 'codex\n'; else printf 'bash\n'; fi
    exit 0
    ;;
esac
case "${1:-}" in
  display-message)
    case "$*" in
      *pane_current_path*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}" ;;
      *pane_pid*) printf '4242\n' ;;
      *) printf 'firstmate\n' ;;
    esac
    exit 0 ;;
  list-windows) [ -n "${FM_FAKE_LIST_WINDOWS:-}" ] && printf '%s\n' "$FM_FAKE_LIST_WINDOWS"; exit 0 ;;
  has-session|new-session|new-window|kill-window)
    if [ -n "${FM_FAKE_ENDPOINT_LOG:-}" ]; then printf '%s\n' "$1" >> "$FM_FAKE_ENDPOINT_LOG"; fi
    exit 0 ;;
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
      for a in "$@"; do
        case "$a" in
          *.fm-launch-*)
            script=${a#/bin/bash }
            marker=$script
            marker=${marker#\'}
            script=${marker%\'}
            [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_SEND_LOG"
            ;;
        esac
      done
      printf '%s\n' "$*" >> "$FM_FAKE_SEND_LOG"
    fi
    if [ -n "${FM_FAKE_READY_PATH:-}" ]; then
      for arg in "$@"; do
        case "$arg" in
          *'--ready-file '*)
            ready_file=${arg##*--ready-file }
            ready_file=${ready_file%% *}
            printf '%s\n' "$FM_FAKE_READY_PATH" > "$ready_file"
            break
            ;;
        esac
      done
    fi
    if [ -n "${FM_FAKE_READY_FAILED:-}" ]; then
      for arg in "$@"; do
        case "$arg" in
          *'--ready-file '*)
            ready_file=${arg##*--ready-file }
            ready_file=${ready_file%% *}
            printf 'marker refusal\n' > "${ready_file}.failed"
            break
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
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"-o tpgid="*) printf '4242\n' ;;
  *"-p 4242 -o comm="*)
    if [ "${FM_FAKE_TMUX_ACTIVE:-0}" = 1 ]; then printf 'codex\n'; else printf 'bash\n'; fi
    ;;
  *"-p 4242 -o args="*)
    if [ "${FM_FAKE_TMUX_ACTIVE:-0}" = 1 ]; then printf 'codex --task\n'; else printf 'bash\n'; fi
    ;;
  *"-axo pid=,pgid=,ppid="*) printf '4242 4242 1\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  get)
    [ -z "${FM_TREEHOUSE_GUARD_COMPLETE_FILE:-}" ] || : > "$FM_TREEHOUSE_GUARD_COMPLETE_FILE"
    printf '%s\n' "${FM_FAKE_TREEHOUSE_PATH:?FM_FAKE_TREEHOUSE_PATH unset}" ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$fakebin/treehouse"
  printf '%s\n' "$fakebin"
}

# make_settle_case <name> <id> <stale_reads> builds a home, a primary project
# with a real worktree (the eventual settled path), and a separate real git
# repo standing in for the stale path (a real checkout of something else
# entirely, distinct from both the project and the worktree - mirroring the
# live incident where the stale read was another real firstmate home).
make_settle_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home proj wt stale fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  stale="$case_dir/stale-other-checkout"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_git_init_commit "$stale"
  mkdir -p "$home/data/$id"
  printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$stale|$fakebin|$countfile|$stale_reads"
}

read_settle_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR STALE_DIR FAKEBIN_DIR COUNTFILE STALE_READS <<EOF
$1
EOF
}

# run_spawn_bin <spawn-script> <id> <args...>: run one spawn against the
# current settle case's fakes.
run_spawn_bin() {
  local bin=$1 id=$2
  shift 2
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_STALE="$STALE_DIR" \
    FM_FAKE_PANE_STALE_READS="$STALE_READS" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    FM_FAKE_TREEHOUSE_PATH="$WT_DIR" \
    FM_TREEHOUSE_LOCAL_ROOT="${FM_TREEHOUSE_LOCAL_ROOT_VALUE:-}" \
    FM_FAKE_READY_PATH="${FM_FAKE_READY_PATH_VALUE:-}" FM_FAKE_READY_FAILED="${FM_FAKE_READY_FAILED_VALUE:-}" FM_FAKE_ENDPOINT_LOG="$CASE_DIR/endpoint.log" IS_SANDBOX="${IS_SANDBOX_VALUE:-}" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$bin" "$id" "$@" 2>&1
}

run_settle_spawn() {
  run_spawn_bin "$SPAWN" "$1" "$PROJ_DIR" --mode no-mistakes --yolo off
}

# A relaunched RunPod pane can still expose the prior launch's isolated cwd
# while the new network-volume copy is arriving. The fresh launch's ready file
# is authoritative because only that invocation can publish it.
test_sandbox_relaunch_records_fresh_ready_path() {
  local rec id out status
  id=settle-sandbox-relaunch-z3
  rec=$(make_settle_case settle-sandbox-relaunch "$id" 999)
  read_settle_record "$rec"

  IS_SANDBOX_VALUE=1 FM_FAKE_READY_PATH_VALUE="$WT_DIR" out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "sandbox relaunch should accept its fresh acquisition marker"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "sandbox relaunch did not record the fresh isolated copy"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "sandbox relaunch recorded the prior launch's stale isolated copy"
  pass "a sandbox relaunch records the isolated copy published by its own acquisition"
}

test_ship_relaunch_reuses_recorded_worktree_without_project_positional() {
  local rec id out status marker
  id=ship-relaunch-recorded-z4
  rec=$(make_settle_case ship-relaunch-recorded "$id" 0)
  read_settle_record "$rec"
  marker="$WT_DIR/uncommitted-wip.txt"
  printf 'preserve this WIP\n' > "$marker"
  mkdir -p "$HOME_DIR/data/$id"
  printf 'Delivery contract: mode=no-mistakes\nresume recorded worktree\n' > "$HOME_DIR/data/$id/brief.md"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$WT_DIR"
    printf 'project=%s\n' "$PROJ_DIR"
    printf 'harness=codex\nkind=ship\nmode=no-mistakes\nyolo=off\n'
    printf 'tasktmp=\nmodel=-\neffort=-\n'
  } > "$HOME_DIR/state/$id.meta"

  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    FM_FAKE_LIST_WINDOWS="fm-$id" \
    PATH="$FAKEBIN_DIR:$PATH" "$SPAWN" "$id" --relaunch --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 0 "$status" "bare ship relaunch should succeed"
  assert_contains "$out" "spawned $id" "ship relaunch did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "ship relaunch did not preserve the recorded worktree"
  [ -f "$marker" ] || fail "ship relaunch discarded uncommitted WIP"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "ship relaunch allocated a second worktree"
  pass "a bare ship relaunch resumes the recorded worktree and preserves WIP"
}

test_ship_relaunch_restores_recorded_profile_without_flags() {
  local rec id out status send_log
  id=ship-relaunch-profile-z4b
  rec=$(make_settle_case ship-relaunch-profile "$id" 0)
  read_settle_record "$rec"
  send_log="$(dirname "$HOME_DIR")/send-keys.log"
  mkdir -p "$HOME_DIR/data/$id"
  printf 'Delivery contract: mode=no-mistakes\nrestore recorded profile\n' > "$HOME_DIR/data/$id/brief.md"
  printf 'claude\n' > "$HOME_DIR/config/crew-harness"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$WT_DIR"
    printf 'project=%s\n' "$PROJ_DIR"
    printf 'harness=codex\nkind=ship\nmode=no-mistakes\nyolo=off\n'
    printf 'tasktmp=\nmodel=recorded-model\neffort=high\n'
  } > "$HOME_DIR/state/$id.meta"

  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    FM_FAKE_LIST_WINDOWS="fm-$id" FM_FAKE_SEND_LOG="$send_log" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 0 "$status" "bare ship relaunch with recorded profile should succeed"
  assert_contains "$(cat "$send_log")" "codex --model 'recorded-model'" \
    "ship relaunch did not restore the recorded model"
  assert_contains "$(cat "$send_log")" "model_reasoning_effort=\"high\"" \
    "ship relaunch did not restore the recorded effort"
  pass "a bare ship relaunch restores recorded harness, model, and effort"
}

test_ship_relaunch_refuses_raw_worktree_command() {
  local rec id out status
  id=ship-relaunch-raw-z5
  rec=$(make_settle_case ship-relaunch-raw "$id" 0)
  read_settle_record "$rec"
  mkdir -p "$HOME_DIR/data/$id"
  printf 'Delivery contract: mode=no-mistakes\nrefuse raw relaunch\n' > "$HOME_DIR/data/$id/brief.md"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$WT_DIR"
    printf 'project=%s\n' "$PROJ_DIR"
    printf 'harness=codex\nkind=ship\nmode=no-mistakes\nyolo=off\n'
    printf 'tasktmp=\nmodel=-\neffort=-\n'
  } > "$HOME_DIR/state/$id.meta"

  set +e
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    PATH="$FAKEBIN_DIR:$PATH" "$SPAWN" "$id" "$PROJ_DIR" \
    --harness './worker --resume' --relaunch --mode no-mistakes --yolo off 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "raw ship relaunch unexpectedly succeeded"
  assert_contains "$out" "raw relaunch commands that require a worktree are refused" \
    "raw ship relaunch did not explain the refusal"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "raw ship relaunch changed the recorded worktree"
  pass "a raw ship relaunch requiring a worktree is refused"
}

test_ship_relaunch_refuses_active_tmux_endpoint() {
  local rec id out status
  id=ship-relaunch-active-tmux-z6
  rec=$(make_settle_case ship-relaunch-active-tmux "$id" 0)
  read_settle_record "$rec"
  mkdir -p "$HOME_DIR/data/$id"
  printf 'Delivery contract: mode=no-mistakes\nrefuse active tmux\n' > "$HOME_DIR/data/$id/brief.md"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$WT_DIR"
    printf 'project=%s\n' "$PROJ_DIR"
    printf 'harness=codex\nkind=ship\nmode=no-mistakes\nyolo=off\n'
    printf 'tasktmp=\nmodel=-\neffort=-\n'
  } > "$HOME_DIR/state/$id.meta"

  set +e
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    FM_FAKE_LIST_WINDOWS="fm-$id" FM_FAKE_TMUX_ACTIVE=1 \
    PATH="$FAKEBIN_DIR:$PATH" "$SPAWN" "$id" \
    --relaunch --mode no-mistakes --yolo off 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "active tmux relaunch unexpectedly succeeded"
  assert_contains "$out" "live agent" \
    "active tmux relaunch did not explain the refusal"
  pass "a ship relaunch refuses an active tmux endpoint before sending input"
}


# A single stale first read (the exact incident) must not be accepted: the
# loop should keep polling until two consecutive reads agree, landing on the
# real settled worktree instead.
test_single_stale_first_read_is_not_accepted() {
  local rec id out status
  id=settle-single-stale-z1
  rec=$(make_settle_case settle-single "$id" 1)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane settles"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the transient stale path as the worktree"
  pass "a single transient stale pane_current_path read is not accepted as the worktree"
}

# A pane that reports the real worktree from the very first read still only
# costs the loop's existing one-second inter-poll sleep to confirm - not an
# extra full cycle on top of that.
test_already_settled_pane_costs_one_confirm_sleep() {
  local rec id out status start end elapsed
  id=settle-already-settled-z2
  rec=$(make_settle_case settle-already-settled "$id" 0)
  read_settle_record "$rec"

  start=$(date +%s)
  out=$(run_settle_spawn "$id")
  status=$?
  end=$(date +%s)
  elapsed=$((end - start))
  expect_code 0 "$status" "spawn should succeed when the pane is already settled"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the already-settled worktree"
  [ "$elapsed" -le 10 ] || fail "already-settled pane took ${elapsed}s to complete"
  pass "an already-settled pane confirms its acquired worktree"
}

# A Treehouse pool slot can retain a retired secondmate's .fm-secondmate-home
# marker (gitignored, so the slot still reads clean). An ordinary task must
# never launch into it: the marker would let the worker read as a secondmate
# home to the shared primary-scope predicate.
test_spawn_refuses_secondmate_marked_worktree() {
  local rec id out status
  id=marked-slot-refusal-z7
  rec=$(make_settle_case marked-slot-refusal "$id" 0)
  read_settle_record "$rec"
  printf 'retired-mate\n' > "$WT_DIR/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=/nowhere\n' > "$WT_DIR/.fm-secondmate-parent"

  out=$(FM_TREEHOUSE_LOCAL_ROOT_VALUE="$CASE_DIR" run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched an ordinary task into a marked secondmate worktree"
  assert_contains "$out" ".fm-secondmate-home" "the refusal did not name the marker file"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refusal recorded durable task metadata"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "the refusal created a backend endpoint"
  pass "spawn refuses a worktree carrying a retired secondmate's marker"
}

test_sandbox_marker_refusal_removes_endpoint() {
  local rec id out status
  id=sandbox-marked-slot-refusal-z8
  rec=$(make_settle_case sandbox-marked-slot-refusal "$id" 0)
  read_settle_record "$rec"
  printf 'retired-mate\n' > "$WT_DIR/.fm-secondmate-home"
  # Leave the authoritative local-pool root unset so this exercises the
  # sandbox-only endpoint-guarded refusal path (the local-pool path refuses
  # before creating an endpoint and therefore has nothing to remove).
  # Keep test-only acquisition inputs from the preceding fixture from
  # redirecting this sandbox case into the pre-endpoint local-pool path.
  unset FM_TREEHOUSE_LOCAL_ROOT_VALUE FM_FAKE_READY_PATH_VALUE
  IS_SANDBOX_VALUE=1 FM_FAKE_READY_FAILED_VALUE=1 out=$(run_settle_spawn "$id")
  status=$?
  unset IS_SANDBOX_VALUE FM_TREEHOUSE_LOCAL_ROOT_VALUE FM_FAKE_READY_FAILED_VALUE
  [ "$status" -ne 0 ] || fail "sandbox spawn accepted a marked secondmate worktree"
  assert_grep 'kill-window' "$CASE_DIR/endpoint.log" \
    "sandbox marker refusal left its endpoint alive"
  pass "sandbox marker refusal removes the endpoint before agent launch"
}

# Spawn prints one fresh capacity line for its home right after the success
# line, and a hung or failing capacity read can neither block nor fail a spawn
# that has already committed. Driven at the real boundary: a df that never
# answers hangs bin/fm-capacity.sh, and a zero remote bound makes it refuse.
test_spawn_prints_bounded_capacity_line() {
  local rec id out status start elapsed line_after
  id=capacity-line-z9
  rec=$(make_settle_case capacity-line "$id" 0)
  read_settle_record "$rec"
  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn with a healthy capacity read"
  line_after=$(printf '%s\n' "$out" | awk -v want="spawned $id " 'found {print; exit} index($0, want) == 1 {found = 1}')
  assert_contains "$line_after" 'capacity: free_lanes=unknown reason=no-target lanes=1 target=none secondmates=0 ' \
    "spawn must follow its success line with this home's capacity line, counting the new lane"

  id=capacity-hung-z10
  rec=$(make_settle_case capacity-hung "$id" 0)
  read_settle_record "$rec"
  printf '#!/usr/bin/env bash\nexec sleep 30\n' > "$FAKEBIN_DIR/df"
  chmod +x "$FAKEBIN_DIR/df"
  start=$(date +%s)
  out=$(run_settle_spawn "$id")
  status=$?
  elapsed=$(( $(date +%s) - start ))
  expect_code 0 "$status" "a hung capacity read must not fail the spawn"
  assert_contains "$out" "spawned $id " "a hung capacity read must not hide the spawn's success"
  assert_contains "$out" 'capacity: unavailable (no answer within 3s)' "a hung capacity read must be reported"
  [ "$elapsed" -le 15 ] || fail "a hung capacity read held the spawn for ${elapsed}s"
  assert_present "$HOME_DIR/state/$id.meta" "a hung capacity read lost the spawn's record"

  id=capacity-failed-z11
  rec=$(make_settle_case capacity-failed "$id" 0)
  read_settle_record "$rec"
  export FM_CAPACITY_REMOTE_TIMEOUT=0
  out=$(run_settle_spawn "$id")
  status=$?
  unset FM_CAPACITY_REMOTE_TIMEOUT
  expect_code 0 "$status" "a failing capacity read must not fail the spawn"
  assert_contains "$out" 'capacity: unavailable (exit 2)' "a failing capacity read must be reported"
  assert_present "$HOME_DIR/state/$id.meta" "a failing capacity read lost the spawn's record"
  pass "spawn prints a bounded capacity line and never blocks or fails on it"
}

# Capacity dispatch gate. A copied root runs the real fm-spawn.sh against a
# stub fm-capacity.sh that prints canned readings, so no test reaches a real
# host. The stub logs every full (gate) reading to FM_FAKE_CAPACITY_LOG; the
# post-spawn --local line always answers.
GATE_ROOT="$TMP_ROOT/gate-root"
GATE_SPAWN="$GATE_ROOT/bin/fm-spawn.sh"
GATE_LOCAL='capacity: free_lanes=unknown reason=no-target lanes=3 target=none secondmates=1 load1=8.00 cores=16 mem_free_pct=21 disk_free_mb=9000 load5=8.00 load15=8.00 qa_stacks=1 at=2026-01-02T03:04:05Z'
GATE_REMOTE_IDLE='remote mac: capacity: free_lanes=unknown reason=no-target lanes=0 target=none secondmates=0 load1=1.20 cores=12 mem_free_pct=75 disk_free_mb=9000 load5=1.00 load15=1.00 qa_stacks=0 at=2026-01-02T03:04:04Z'
GATE_REMOTE_BUSY='remote mac: capacity: free_lanes=unknown reason=no-target lanes=2 target=none secondmates=0 load1=9.00 cores=12 mem_free_pct=30 disk_free_mb=9000 load5=9.00 load15=9.00 qa_stacks=0 at=2026-01-02T03:04:04Z'
GATE_REMOTE_STALE='remote mac: stale (its Firstmate code root has no fm-capacity.sh; run /updatefirstmate to advance it)'
mkdir -p "$GATE_ROOT"
cp -R "$ROOT/bin" "$GATE_ROOT/bin"
cat > "$GATE_ROOT/bin/fm-capacity.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --local ]; then
  echo 'capacity: free_lanes=unknown reason=no-target lanes=1 target=none secondmates=0 load1=0.10 cores=8 mem_free_pct=50 disk_free_mb=9000 load5=0.10 load15=0.10 qa_stacks=0 at=2026-01-02T03:04:05Z'
  exit 0
fi
printf 'gate\n' >> "${FM_FAKE_CAPACITY_LOG:?}"
[ -z "${FM_FAKE_CAPACITY_OUT:-}" ] || printf '%s\n' "$FM_FAKE_CAPACITY_OUT"
exit "${FM_FAKE_CAPACITY_RC:-0}"
SH
chmod +x "$GATE_ROOT/bin/fm-capacity.sh"

# make_gate_case <name> <id> [registry]: a settle case whose home registers one
# remote second mate unless the third argument is "none".
make_gate_case() {
  local rec
  rec=$(make_settle_case "$1" "$2" 0)
  read_settle_record "$rec"
  if [ "${3:-remote}" != none ]; then
    printf '%s\n' '- mac - Remote test second mate. (host: fakemac; root: /remote/root; home: /remote/home; scope: remote test scope; projects: alpha; added 2026-01-01)' \
      > "$HOME_DIR/data/secondmates.md"
  fi
  printf '%s\n' "$rec"
}

# Earlier tests in this file leave sandbox inputs set, so each gate spawn
# starts without them.
gate_spawn() {  # <id> <args...>
  unset IS_SANDBOX_VALUE FM_FAKE_READY_PATH_VALUE FM_FAKE_READY_FAILED_VALUE FM_TREEHOUSE_LOCAL_ROOT_VALUE
  FM_FAKE_CAPACITY_LOG="$CASE_DIR/capacity.log" run_spawn_bin "$GATE_SPAWN" "$@"
}

test_capacity_gate_refuses_when_remote_has_more_headroom() {
  local id out status
  set +e  # earlier tests in this file leave errexit on; gate refusals are expected exits
  id=gate-busy-remote-g1
  read_settle_record "$(make_gate_case gate-busy-remote "$id")"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_BUSY" \
    gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a remote without clearly more headroom must not block the local launch"
  assert_contains "$out" "spawned $id " "the ungated launch did not report success"
  assert_grep 'capacity_gate=local' "$HOME_DIR/state/$id.meta" "the compared local launch was not recorded"
  assert_grep 'capacity_reading=local load/core=0.50 mem=21% stacks=1; mac load/core=0.75 mem=30% stacks=0' \
    "$HOME_DIR/state/$id.meta" "the compared readings were not recorded"
  assert_not_contains "$out" "warning: capacity gate" "a full comparison must not warn"

  id=gate-ship-refused-g2
  read_settle_record "$(make_gate_case gate-ship-refused "$id")"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_IDLE" \
    gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a ship spawn launched locally while the remote had clearly more headroom"
  assert_contains "$out" "error: remote second mate mac has clearly more headroom than this host (local load/core=0.50 mem=21% stacks=1; mac load/core=0.10 mem=75% stacks=0)" \
    "the refusal must name the remote and both readings"
  assert_contains "$out" '--stay-local "<reason>"' "the refusal must name the override"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refusal recorded task metadata"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "the refusal created a backend endpoint"
  assert_grep 'gate' "$CASE_DIR/capacity.log" "the refusal did not take a fresh full reading"

  id=gate-scout-refused-g3
  read_settle_record "$(make_gate_case gate-scout-refused "$id")"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_IDLE" \
    gate_spawn "$id" "$PROJ_DIR" --scout)
  status=$?
  [ "$status" -ne 0 ] || fail "a scout spawn launched locally while the remote had clearly more headroom"
  assert_contains "$out" "error: remote second mate mac has clearly more headroom" "the scout refusal must name the remote"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the scout refusal recorded task metadata"
  pass "a fresh ship or scout spawn refuses when a remote second mate clearly has more headroom"
}

test_capacity_gate_stay_local_records_reason_and_relaunch_is_ungated() {
  local id out status meta
  set +e  # earlier tests in this file leave errexit on; gate refusals are expected exits
  id=gate-stay-local-g4
  read_settle_record "$(make_gate_case gate-stay-local "$id")"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_IDLE" \
    gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off --stay-local 'needs the prod VPN on this host')
  status=$?
  expect_code 0 "$status" "--stay-local must let the local launch proceed"
  assert_contains "$out" "notice: mac has clearly more headroom than this host" "the override must stay visible"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'stay_local=needs the prod VPN on this host' "$meta" "the stay-local reason was not persisted"
  assert_grep 'capacity_gate=stay-local' "$meta" "the overridden verdict was not persisted"
  assert_grep 'capacity_reading=local load/core=0.50 mem=21% stacks=1; mac load/core=0.10 mem=75% stacks=0' \
    "$meta" "the readings behind the override were not persisted"

  # A relaunch replaces the same task in place: it is never gated, even when a
  # remote now has more headroom, and it keeps the original placement audit.
  : > "$CASE_DIR/capacity.log"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_IDLE" FM_FAKE_LIST_WINDOWS="fm-$id" \
    gate_spawn "$id" --relaunch --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a relaunch must not be capacity-gated"
  [ ! -s "$CASE_DIR/capacity.log" ] || fail "a relaunch took a gate reading"
  assert_grep 'stay_local=needs the prod VPN on this host' "$meta" "the relaunch dropped the stay-local reason"
  assert_grep 'capacity_gate=stay-local' "$meta" "the relaunch dropped the dispatch verdict"

  out=$(gate_spawn "$id" --relaunch --mode no-mistakes --yolo off --stay-local 'again')
  status=$?
  [ "$status" -ne 0 ] || fail "--stay-local was accepted on a relaunch"
  assert_contains "$out" "--stay-local applies only to fresh ship and scout spawns" "the relaunch refusal must explain itself"
  out=$(gate_spawn "sm-gate-g4" "$HOME_DIR" --secondmate --stay-local 'x')
  status=$?
  [ "$status" -ne 0 ] || fail "--stay-local was accepted on a secondmate spawn"
  assert_contains "$out" "--stay-local applies only to fresh ship and scout spawns" "the secondmate refusal must explain itself"
  pass "--stay-local persists its reason and verdict, and a relaunch is not gated"
}

test_capacity_gate_unknown_reading_warns_and_proceeds() {
  local id out status meta
  set +e  # earlier tests in this file leave errexit on; gate refusals are expected exits
  id=gate-no-remote-g5
  read_settle_record "$(make_gate_case gate-no-remote "$id" none)"
  out=$(gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a home with no remote second mate must still launch"
  assert_contains "$out" "warning: capacity gate has no usable host comparison for $id (no remote second mate registered)" \
    "a home with no remote second mate must warn once"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'capacity_gate=unknown' "$meta" "the unknown verdict was not recorded"
  assert_grep 'capacity_reading=no remote second mate registered' "$meta" "the unknown reading was not recorded"
  [ ! -e "$CASE_DIR/capacity.log" ] || fail "with nothing to compare, the gate still probed hosts"

  id=gate-stale-remote-g6
  read_settle_record "$(make_gate_case gate-stale-remote "$id")"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_STALE" \
    gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "an unreadable remote must not stall the launch"
  assert_contains "$out" "warning: capacity gate has no usable host comparison for $id (no remote second mate answered: mac stale (its Firstmate code root has no fm-capacity.sh; run /updatefirstmate to advance it))" \
    "an unreadable remote must warn with its reason"
  assert_equals 1 "$(grep -c '^warning: capacity gate' <<<"$out")" "the unknown reading must warn exactly once"
  assert_grep 'capacity_gate=unknown' "$HOME_DIR/state/$id.meta" "the unknown verdict was not recorded"
  assert_grep 'capacity_reading=no remote second mate answered: mac stale ' "$HOME_DIR/state/$id.meta" \
    "the unreadable remote was not recorded"

  id=gate-failed-reading-g7
  read_settle_record "$(make_gate_case gate-failed-reading "$id")"
  out=$(FM_FAKE_CAPACITY_RC=1 gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a failed capacity reading must not stall the launch"
  assert_contains "$out" "warning: capacity gate has no usable host comparison for $id (capacity reading failed with exit 1)" \
    "a failed reading must warn with its exit status"
  assert_grep 'capacity_reading=capacity reading failed with exit 1' "$HOME_DIR/state/$id.meta" \
    "the failed reading was not recorded"
  pass "an absent or unreadable remote reading warns once, records unknown, and launches"
}

test_capacity_gate_skips_secondmate_homes_and_spawns() {
  local id out status sm sm_id
  set +e  # earlier tests in this file leave errexit on; gate refusals are expected exits
  id=gate-in-secondmate-home-g8
  read_settle_record "$(make_gate_case gate-in-secondmate-home "$id")"
  printf 'gate-mate\n' > "$HOME_DIR/.fm-secondmate-home"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_IDLE" \
    gate_spawn "$id" "$PROJ_DIR" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "a spawn inside a secondmate home must not be capacity-gated"
  [ ! -e "$CASE_DIR/capacity.log" ] || fail "a secondmate home's spawn took a gate reading"
  assert_no_grep 'capacity_gate=' "$HOME_DIR/state/$id.meta" "an ungated spawn recorded a gate verdict"

  sm_id=gate-sm-g9
  read_settle_record "$(make_gate_case gate-secondmate-spawn "$sm_id")"
  sm="$CASE_DIR/sm-home"
  mkdir -p "$sm/bin" "$sm/data"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$sm_id" > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  printf -- '- %s - Local test second mate. (home: %s; scope: local test scope; projects: ; added 2026-01-01)\n' "$sm_id" "$sm" \
    >> "$HOME_DIR/data/secondmates.md"
  out=$(FM_FAKE_CAPACITY_OUT="$GATE_LOCAL"$'\n'"$GATE_REMOTE_IDLE" FM_FAKE_PANE_PATH="$sm" \
    gate_spawn "$sm_id" "$sm" --secondmate)
  status=$?
  assert_not_contains "$out" "clearly more headroom" "a secondmate spawn was capacity-gated"
  [ ! -e "$CASE_DIR/capacity.log" ] || fail "a secondmate spawn took a gate reading"
  [ "$status" -eq 0 ] || fail "a secondmate spawn must launch without the capacity gate (exit $status): $out"
  pass "spawns inside a secondmate home and --secondmate spawns are not gated"
}

test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_sleep
test_spawn_refuses_secondmate_marked_worktree
test_sandbox_marker_refusal_removes_endpoint
test_sandbox_relaunch_records_fresh_ready_path
test_ship_relaunch_reuses_recorded_worktree_without_project_positional
test_ship_relaunch_restores_recorded_profile_without_flags
test_ship_relaunch_refuses_raw_worktree_command
test_ship_relaunch_refuses_active_tmux_endpoint
test_spawn_prints_bounded_capacity_line
test_capacity_gate_refuses_when_remote_has_more_headroom
test_capacity_gate_stay_local_records_reason_and_relaunch_is_ungated
test_capacity_gate_unknown_reading_warns_and_proceeds
test_capacity_gate_skips_secondmate_homes_and_spawns

echo "# all fm-spawn-worktree-settle tests passed"
