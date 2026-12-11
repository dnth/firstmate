#!/usr/bin/env bash
# Regression tests for the same-task OMP ship/scout relaunch guard in fm-spawn.sh.
#
# These tests exercise the early artifact guard and the relaunch profile recovery
# with a fake tmux pane and a real isolated git worktree. No real OMP agent or
# tmux server is required: the fake tmux and ps classify the recorded endpoint,
# and the fake omp/bun satisfy the launch-template identity checks.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-omp-relaunch-guard)

make_relaunch_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
omp_doorbell_emulate() {  # <stem>: emulate the generated extension's session_start handshake
  [ -f "$1.omp-ext.ts" ] || return 0
  if [ -n "${FM_FAKE_OMP_DOORBELL_FAIL:-}" ]; then
    printf '%s\n' "$FM_FAKE_OMP_DOORBELL_FAIL" > "$1.omp-doorbell-failed"
    return 0
  fi
  [ "${FM_FAKE_OMP_NO_DOORBELL:-0}" = 1 ] || : > "$1.omp-doorbell-ready"
}
case "$*" in
  *"#{pane_current_path}"*)
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
  *"#{pane_current_command}"*)
    if [ "${FM_FAKE_TMUX_ACTIVE:-0}" = 1 ]; then
      printf '%s\n' 'codex'
    else
      printf '%s\n' 'bash'
    fi
    exit 0
    ;;
  *"#{pane_pid}"*)
    printf '4242\n'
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
  list-windows)
    [ -n "${FM_FAKE_LIST_WINDOWS:-}" ] && printf '%s\n' "$FM_FAKE_LIST_WINDOWS"
    exit 0 ;;
  has-session|new-session|new-window|kill-window|set-window-option) exit 0 ;;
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
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      prev=
      for a in "$@"; do
        if [ "$prev" = "-l" ]; then
          printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
          case "$a" in
            *.fm-launch-*)
              script=${a#/bin/bash }
              marker=$script
              marker=${marker#\'}
              script=${marker%\'}
              [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_LAUNCH_LOG"
              ;;
          esac
        fi
        prev=$a
      done
      if case "$*" in *Enter*) true ;; *) false ;; esac \
         && grep -Fq 'FM_OMP_HARNESS=omp' "$FM_FAKE_LAUNCH_LOG" 2>/dev/null; then
        for extension in "${FM_FAKE_OMP_ACK_DIR:-/nonexistent}"/*.omp-ext.ts; do
          [ -e "$extension" ] || continue
          omp_doorbell_emulate "${extension%.omp-ext.ts}"
        done
        if [ -n "${FM_FAKE_OMP_ACK:-}" ]; then
          while IFS= read -r ack; do
            [ -z "$ack" ] && continue
            : > "$ack"
            case "$ack" in *.omp-started) omp_doorbell_emulate "${ack%.omp-started}" ;; esac
          done <<EOF
$FM_FAKE_OMP_ACK
EOF
        fi
      fi
    fi
    exit 0 ;;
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
  *"-axo pid=,pgid=,ppid=") printf '4242 4242 1\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = get ] && printf '%s\n' "$*" | grep -Eq '(^| )--lease( |$)'; then
  printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"

  cat > "$fakebin/bun" <<'SH'
#!/usr/bin/env bash
set -u
script=$1
shift
exec bash "$script" "$@"
SH
  chmod +x "$fakebin/bun"

  cat > "$fakebin/omp" <<'SH'
#!/usr/bin/env bun
set -u
case "${1:-}" in
  --help)
    printf '%s\n' '--model=<value>' '--thinking=<value>' '--auto-approve' '--session-dir=<value>' '-e, --extension=<value>' '-r, --resume=<value>' '--prewalk native-switch' '--prewalk-into=<value>' '--config=<value>' '--no-prewalk'
    ;;
  --version) printf 'omp/18.1.14\n' ;;
  config)
    printf '{"key":"prewalk.enabled","value":%s,"type":"boolean"}\n' "${FM_FAKE_OMP_PREWALK_ENABLED:-false}"
    ;;
  models)
    printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-5.6-luna","selector":"openai-codex/gpt-5.6-luna","thinking":["low","medium","high","xhigh","max"]}]}'
    ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$fakebin/omp"

  printf '%s\n' "$fakebin"
}

make_relaunch_case() {
  local name=$1 id=$2
  local case_dir home proj wt fakebin launchlog
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_relaunch_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'omp\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  mkdir -p "$home/data/$id"
  printf 'Delivery contract: mode=no-mistakes\nomp relaunch brief\n' > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog"
}

read_relaunch_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

write_omp_meta() {
  local file=$1 id=$2 wt=$3 proj=$4 fakebin=$5
  shift 5
  local extra="$*"
  local omp_bin bun
  omp_bin=$(cd "$fakebin" && pwd)/omp
  bun=$(cd "$fakebin" && pwd)/bun
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$wt"
    printf 'project=%s\n' "$proj"
    printf 'harness=omp\n'
    printf 'kind=ship\n'
    printf 'mode=no-mistakes\n'
    printf 'yolo=off\n'
    printf 'tasktmp=\n'
    printf 'model=openai-codex/gpt-5.6-luna\n'
    printf 'effort=high\n'
    printf 'spawn_gen=gen1\n'
    printf 'omp_bin=%s\n' "$omp_bin"
    printf 'omp_bun=%s\n' "$bun"
    [ -z "$extra" ] || printf '%s\n' "$extra"
  } > "$file"
}

create_prior_artifacts() {
  local state=$1 id=$2 tasktmp=$3
  : > "$state/$id.status"
  : > "$state/$id.omp-ext.ts"
  : > "$state/$id.omp-ready"
  : > "$state/$id.omp-started"
  : > "$state/$id.omp-doorbell-ready"
  mkdir -p "$state/$id.omp-doorbell-ready.requests"
  if [ -n "$tasktmp" ]; then
    mkdir -p "$tasktmp"
    FM_TEST_CLEANUP_DIRS+=("$tasktmp")
  fi
}

case_id() {
  printf 'omp-relaunch-%s-%s' "$1" "${TMP_ROOT##*.}"
}

test_omp_ship_relaunch_accepts_existing_artifacts() {
  local rec id out status
  id=$(case_id accept)
  rec=$(make_relaunch_case relaunch-accept "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_LIST_WINDOWS="fm-$id" \
    FM_FAKE_OMP_ACK="$FM_TEST_OMP_ACK" \
    FM_FAKE_OMP_NO_PREWALK=1 \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  expect_code 0 "$status" "OMP ship relaunch with existing artifacts should succeed"
  assert_contains "$out" "spawned $id" "OMP relaunch did not report success"
  assert_grep "mode=no-mistakes" "$HOME_DIR/state/$id.meta" "relaunch did not preserve mode"
  assert_grep "yolo=off" "$HOME_DIR/state/$id.meta" "relaunch did not preserve yolo"
  assert_grep "model=openai-codex/gpt-5.6-luna" "$HOME_DIR/state/$id.meta" "relaunch did not preserve model"
  assert_grep "effort=high" "$HOME_DIR/state/$id.meta" "relaunch did not preserve effort"
  pass "OMP ship relaunch accepts existing task artifacts and preserves profile"
}

test_omp_ship_relaunch_preserves_prewalk_and_extension_opt_in() {
  local rec id out status
  id=$(case_id prewalk)
  rec=$(make_relaunch_case relaunch-prewalk "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR" \
    "prewalk_into=openai-codex/gpt-5.6-luna:xhigh" \
    "allow_project_omp_extensions=1"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_LIST_WINDOWS="fm-$id" \
    FM_FAKE_OMP_ACK="$FM_TEST_OMP_ACK" \
    FM_FAKE_OMP_NO_PREWALK=1 \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  expect_code 0 "$status" "OMP ship relaunch with prewalk and extension opt-in should succeed"
  assert_grep "prewalk_into=openai-codex/gpt-5.6-luna:xhigh" "$HOME_DIR/state/$id.meta" \
    "relaunch did not preserve prewalk target"
  assert_grep "allow_project_omp_extensions=1" "$HOME_DIR/state/$id.meta" \
    "relaunch did not preserve project extension opt-in"
  pass "OMP ship relaunch preserves explicit prewalk and extension opt-in"
}

test_omp_relaunch_refuses_symlinked_runtime_artifact() {
  local rec id out status sentinel
  id=$(case_id symlink)
  rec=$(make_relaunch_case relaunch-symlink "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"
  sentinel="$HOME_DIR/sentinel"
  printf 'keep\n' > "$sentinel"
  rm -f "$HOME_DIR/state/$id.omp-ext.ts"
  ln -s "$sentinel" "$HOME_DIR/state/$id.omp-ext.ts"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "symlinked OMP artifact relaunch unexpectedly succeeded"
  assert_contains "$out" "unsafe artifact path" \
    "symlinked OMP artifact relaunch did not refuse the unsafe path"
  assert_grep "keep" "$sentinel" \
    "symlinked OMP artifact relaunch modified the symlink target"
  pass "OMP relaunch refuses symlinked runtime artifacts"
}

test_omp_relaunch_refuses_symlinked_request_directory() {
  local rec id out status target_dir
  id=$(case_id request-symlink)
  rec=$(make_relaunch_case relaunch-request-symlink "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"
  rm -rf "$HOME_DIR/state/$id.omp-doorbell-ready.requests"
  target_dir="$HOME_DIR/request-target"
  mkdir -p "$target_dir"
  ln -s "$target_dir" "$HOME_DIR/state/$id.omp-doorbell-ready.requests"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "symlinked OMP request directory relaunch unexpectedly succeeded"
  assert_contains "$out" "unsafe artifact path" \
    "symlinked OMP request directory relaunch did not refuse the unsafe path"
  [ -z "$(find "$target_dir" -mindepth 1 -print -quit)" ] || \
    fail "symlinked OMP request directory relaunch wrote through the symlink"
  pass "OMP relaunch refuses symlinked request directories"
}

test_omp_relaunch_refuses_symlinked_request_entry() {
  local rec id out status target
  id=$(case_id request-entry)
  rec=$(make_relaunch_case relaunch-request-entry "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"
  target="$HOME_DIR/request-content"
  printf 'unsafe\n' > "$target"
  : > "$HOME_DIR/state/$id.omp-doorbell-ready.requests/request.001.pending"
  rm -f "$HOME_DIR/state/$id.omp-doorbell-ready.requests/request.001.pending"
  ln -s "$target" "$HOME_DIR/state/$id.omp-doorbell-ready.requests/request.001.pending"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "symlinked OMP request entry relaunch unexpectedly succeeded"
  assert_contains "$out" "unsafe request entry" \
    "symlinked OMP request entry relaunch did not refuse the unsafe path"
  pass "OMP relaunch refuses symlinked request entries"
}

test_omp_fresh_spawn_refuses_existing_artifacts() {
  local rec id out status
  id=$(case_id fresh-collision)
  rec=$(make_relaunch_case fresh-collision "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --harness omp --mode no-mistakes --yolo off 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "fresh OMP spawn with existing artifacts unexpectedly succeeded"
  assert_contains "$out" "already has artifacts" \
    "fresh OMP spawn did not refuse an artifact collision"
  pass "fresh OMP spawn refuses existing task artifacts"
}

test_omp_relaunch_refuses_active_tmux_endpoint() {
  local rec id out status
  id=$(case_id active)
  rec=$(make_relaunch_case relaunch-active "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_TMUX_ACTIVE=1 FM_FAKE_LIST_WINDOWS="fm-$id" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "active tmux OMP relaunch unexpectedly succeeded"
  assert_contains "$out" "still has a live agent" \
    "active tmux relaunch did not refuse a live endpoint"
  pass "OMP relaunch refuses an active tmux endpoint"
}

test_omp_relaunch_refuses_mismatched_endpoint_identity() {
  local rec id out status
  id=$(case_id identity)
  rec=$(make_relaunch_case relaunch-identity "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  sed -i 's/^endpoint_task_id=.*/endpoint_task_id=other-task/' "$HOME_DIR/state/$id.meta"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "mismatched-identity OMP relaunch unexpectedly succeeded"
  assert_contains "$out" "does not match this task" \
    "mismatched-identity relaunch did not refuse with a clear reason"
  pass "OMP relaunch refuses a recorded endpoint belonging to another task"
}

test_omp_relaunch_refuses_missing_worktree() {
  local rec id out status
  id=$(case_id missing-wt)
  rec=$(make_relaunch_case relaunch-missing-wt "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "/no/such/worktree" "$PROJ_DIR" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  set +e
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  [ "$status" -ne 0 ] || fail "missing-worktree OMP relaunch unexpectedly succeeded"
  assert_contains "$out" "recorded worktree is missing" \
    "missing-worktree relaunch did not refuse"
  pass "OMP relaunch refuses a recorded worktree that is missing"
}

# Existing cases cover missing paths, artifacts and endpoint identity, not a
# valid record restored onto a primary copy. This must refuse before launch.
test_omp_relaunch_isolation() {
  local shape=$1 rec id out status task_copy recorded_project git_dir='' git_work_tree=''
  id=$(case_id "isolation-$shape")
  rec=$(make_relaunch_case "isolation-$shape" "$id")
  read_relaunch_record "$rec"
  recorded_project=$PROJ_DIR
  case "$shape" in
    project) task_copy=$PROJ_DIR ;;
    home) task_copy=$HOME_DIR ;;
    code) task_copy=$ROOT ;;
    project-symlink)
      ln -s "$PROJ_DIR" "$HOME_DIR/project-link" || fail "symlink fixture failed"
      task_copy=$HOME_DIR/project-link
      ;;
    code-spoof)
      task_copy=$ROOT
      git_dir=$(git -C "$WT_DIR" rev-parse --absolute-git-dir)
      git_work_tree=$ROOT
      ;;
    project-spoof)
      task_copy=$PROJ_DIR
      git_dir=$(git -C "$WT_DIR" rev-parse --absolute-git-dir)
      git_work_tree=$PROJ_DIR
      ;;
    linked-project-spoof)
      task_copy=$PROJ_DIR
      recorded_project=$WT_DIR
      git_dir=$(git -C "$WT_DIR" rev-parse --absolute-git-dir)
      git_work_tree=$PROJ_DIR
      ;;
    standalone)
      task_copy="$HOME_DIR/isolated-clone"
      git clone --quiet "$PROJ_DIR" "$task_copy" || fail "isolated clone fixture failed"
      ;;
    *) fail "unknown isolation case: $shape" ;;
  esac
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$task_copy" "$recorded_project" "$FAKEBIN_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"
  chmod 700 "/tmp/fm-$id" || fail "task temp fixture permissions failed"

  set +e
  out=$(unset GIT_DIR GIT_WORK_TREE
    if [ -n "$git_dir" ]; then
      export GIT_DIR="$git_dir" GIT_WORK_TREE="$git_work_tree"
    fi
    FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$task_copy" FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_LIST_WINDOWS="fm-$id" FM_FAKE_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    PATH="$FAKEBIN_DIR:$PATH" "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  set -e
  if [ "$shape" = standalone ]; then
    expect_code 0 "$status" "isolated standalone clone relaunch failed: $out"
    assert_grep "worktree=$task_copy" "$HOME_DIR/state/$id.meta" \
      "standalone relaunch did not keep the isolated clone"
  else
    [ "$status" -ne 0 ] || fail "relaunch into primary $shape copy succeeded"
    assert_contains "$out" "not an isolated task worktree" "primary $shape refusal was unclear"
    [ ! -s "$LAUNCH_LOG" ] || fail "primary $shape copy received launch input"
  fi
  pass "OMP relaunch isolation: $shape"
}


stage_worker_relaunch() {  # <case-tag> <kind> <harness>: relaunch one worker and set LAUNCH_SCRIPT
  local tag=$1 kind=$2 harness=$3 rec id out status invocation quote
  id=$(case_id "$tag")
  rec=$(make_relaunch_case "relaunch-$tag" "$id")
  read_relaunch_record "$rec"
  write_omp_meta "$HOME_DIR/state/$id.meta" "$id" "$WT_DIR" "$PROJ_DIR" "$FAKEBIN_DIR"
  sed -i -e "s/^kind=ship$/kind=$kind/" -e "s/^harness=omp$/harness=$harness/" "$HOME_DIR/state/$id.meta"
  create_prior_artifacts "$HOME_DIR/state" "$id" "/tmp/fm-$id"

  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_LIST_WINDOWS="fm-$id" \
    FM_FAKE_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    FM_FAKE_OMP_NO_PREWALK=1 \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" --relaunch 2>&1)
  status=$?
  expect_code 0 "$status" "$harness $kind relaunch for the launch-posture test should succeed: $out"

  invocation=$(grep -m1 '^/bin/bash .*\.fm-launch-' "$LAUNCH_LOG")
  quote=$(printf '\x27')
  LAUNCH_SCRIPT=${invocation#/bin/bash }
  LAUNCH_SCRIPT=${LAUNCH_SCRIPT#"$quote"}
  LAUNCH_SCRIPT=${LAUNCH_SCRIPT%"$quote"}
  [ -f "$LAUNCH_SCRIPT" ] || fail "staged $harness $kind launch script is missing"
}

test_omp_worker_launch_pins_predictions_and_adviser_off() {  # <kind>
  local kind=$1 launch overlay seen
  stage_worker_relaunch "posture-$kind" "$kind" omp
  launch=$(cat "$LAUNCH_SCRIPT")

  overlay="$ROOT/.omp/fm-worker-overlay.yml"
  [ -f "$overlay" ] || fail "tracked OMP worker overlay is missing"
  assert_contains "$launch" "--config '$overlay'" \
    "OMP $kind launch did not pass the worker posture overlay"
  python3 - "$overlay" <<'PY' || fail "OMP worker overlay does not pin composer.predictions to false"
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as stream:
    config = yaml.safe_load(stream)
composer = config.get("composer") if isinstance(config, dict) else None
if not isinstance(composer, dict) or composer.get("predictions") is not False:
    raise SystemExit(1)
PY
  assert_contains "$(cat "$LAUNCH_LOG")" "export COMPACT_ADVISER_DISABLE=1" \
    "OMP $kind pane did not receive the compact-adviser switch before launch"

  # Execute the launch the pane actually received, with the agent replaced by a
  # probe. A contrary ambient value proves the launch itself sets the kill
  # switch rather than inheriting it.
  cat > "$FAKEBIN_DIR/omp" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${COMPACT_ADVISER_DISABLE-unset}"
SH
  chmod +x "$FAKEBIN_DIR/omp"
  seen=$(env -i HOME="$TMP_ROOT/probe-home" PATH="$FAKEBIN_DIR:/usr/bin:/bin" \
    TERM=xterm COMPACT_ADVISER_DISABLE=0 /bin/bash "$LAUNCH_SCRIPT" 2>&1) \
    || fail "staged OMP $kind launch failed to run: $seen"
  assert_equals 1 "$seen" "OMP $kind launch did not disable the compact adviser"

  pass "OMP $kind launch pins composer predictions off and disables the compact adviser"
}

test_non_omp_worker_launch_keeps_omp_posture_off() {
  local seen
  stage_worker_relaunch posture-claude ship claude
  assert_not_contains "$(cat "$LAUNCH_LOG")" "--config" \
    "claude worker launch received the OMP worker overlay"
  assert_not_contains "$(cat "$LAUNCH_LOG")" "COMPACT_ADVISER_DISABLE" \
    "claude worker pane or launch received the OMP compact-adviser switch"

  cat > "$FAKEBIN_DIR/claude" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${COMPACT_ADVISER_DISABLE-unset}"
SH
  chmod +x "$FAKEBIN_DIR/claude"
  seen=$(env -i HOME="$TMP_ROOT/probe-home" PATH="$FAKEBIN_DIR:/usr/bin:/bin" \
    TERM=xterm /bin/bash "$LAUNCH_SCRIPT" 2>&1) \
    || fail "staged claude launch failed to run: $seen"
  assert_equals unset "$seen" "claude worker launch set the OMP compact-adviser switch"

  pass "non-OMP worker launch carries neither the OMP overlay nor the compact-adviser switch"
}

# Run tests in an order that lets each test own its isolated fixture.
test_omp_relaunch_isolation code-spoof
test_omp_relaunch_isolation project
test_omp_relaunch_isolation home
test_omp_relaunch_isolation code
test_omp_relaunch_isolation project-symlink
test_omp_relaunch_isolation project-spoof
test_omp_relaunch_isolation linked-project-spoof
test_omp_relaunch_isolation standalone
test_omp_ship_relaunch_accepts_existing_artifacts
test_omp_ship_relaunch_preserves_prewalk_and_extension_opt_in
test_omp_worker_launch_pins_predictions_and_adviser_off ship
test_omp_worker_launch_pins_predictions_and_adviser_off scout
test_non_omp_worker_launch_keeps_omp_posture_off
test_omp_relaunch_refuses_symlinked_runtime_artifact
test_omp_relaunch_refuses_symlinked_request_directory
test_omp_relaunch_refuses_symlinked_request_entry
test_omp_fresh_spawn_refuses_existing_artifacts
test_omp_relaunch_refuses_active_tmux_endpoint
test_omp_relaunch_refuses_mismatched_endpoint_identity
test_omp_relaunch_refuses_missing_worktree

pass "all OMP relaunch guard tests"
