#!/usr/bin/env bash
# Behavior tests for fm-spawn.sh dispatch profile and raw-launch behavior.
#
# These tests drive fm-spawn through meta writing and launch construction with a
# fake tmux pane and a real isolated git worktree. The fake tmux captures the
# literal launch command sent with `tmux send-keys -l`, so assertions pin the
# command firstmate would run without starting any real harness.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-primary-watch-version-lib.sh
. "$ROOT/bin/fm-primary-watch-version-lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-dispatch-profile)
PROFILE_RUN_TOKEN="t$$-${RANDOM:-0}"
profile_id() { printf '%s-%s' "$1" "$PROFILE_RUN_TOKEN"; }
RAW_DIRECT_TRUE="$TMP_ROOT/raw-direct-true"
RAW_DIRECT_PRINTF="$TMP_ROOT/raw-direct-printf"
RAW_DIRECT_PRINTENV="$TMP_ROOT/raw-direct-printenv"
/usr/bin/cp /usr/bin/true "$RAW_DIRECT_TRUE"
/usr/bin/cp /usr/bin/printf "$RAW_DIRECT_PRINTF"
/usr/bin/cp /usr/bin/printenv "$RAW_DIRECT_PRINTENV"
cleanup() {
  local data_dir id home meta tasktmp
  while IFS= read -r data_dir; do
    id=$(basename "$data_dir")
    home=$(dirname "$(dirname "$data_dir")")
    meta="$home/state/$id.meta"
    tasktmp=$(sed -n 's/^tasktmp=//p' "$meta" 2>/dev/null)
    [ -n "$tasktmp" ] || tasktmp=$(sed -n 's/^tasktmp=//p' "$meta.test-owner" 2>/dev/null)
    case "$id:$tasktmp" in
      profile-*:/tmp/fm-"$id") rm -rf "$tasktmp" ;;
    esac
  done < <(find "$TMP_ROOT" -type d -path '*/home/data/profile-*' 2>/dev/null)
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

make_spawn_fakebin() {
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
omp_secondmate_emulate() {
  # Emulate a persistent secondmate's primary-extension handshake: the durable
  # session pointer, the four-line integration marker bound to a live pid, and
  # the home session lock, plus the parent-state doorbell receipt.
  local sm=${FM_FAKE_OMP_SECONDMATE_HOME:-}
  [ -n "$sm" ] || return 0
  mkdir -p "$sm/state/omp-sessions"
  printf '{"type":"session"}\n' > "$sm/state/omp-sessions/selected.jsonl"
  printf '%s\n' "$sm/state/omp-sessions/selected.jsonl" > "$sm/state/.omp-session"
  printf '%s\n%s\n%s\n%s\n' "$FM_FAKE_OMP_SM_VERSION" "$FM_FAKE_OMP_SM_PID" \
    "$FM_FAKE_OMP_SM_BUN" "$FM_FAKE_OMP_SM_BIN" \
    > "$sm/state/.omp-primary-extension-loaded"
  printf '%s\n' "$FM_FAKE_OMP_SM_PID" > "$sm/state/.lock"
  [ -z "${FM_FAKE_OMP_SM_DOORBELL:-}" ] || : > "$FM_FAKE_OMP_SM_DOORBELL"
}
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  capture-pane) printf '%s\n' "${FM_FAKE_PANE_TAIL:-}"; exit 0 ;;
  list-windows) exit 0 ;;
  has-session|new-session) exit 0 ;;
  kill-window)
    [ -z "${FM_FAKE_ENDPOINT_LOG:-}" ] || printf 'kill-window %s\n' "$*" >> "$FM_FAKE_ENDPOINT_LOG"
    exit 0 ;;
  new-window)
    [ -z "${FM_FAKE_ENDPOINT_LOG:-}" ] || printf 'new-window\n' >> "$FM_FAKE_ENDPOINT_LOG"
    exit 0 ;;
  send-keys)
    for a in "$@"; do
      case "$a" in
        *fm-treehouse-get.sh*' --ready-file '*)
          ready_file=${a##* --ready-file }
          printf '%s\n' "$FM_FAKE_PANE_PATH" > "$ready_file"
          ;;
      esac
    done
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      # The probe proves the pane executes commands: a ready pane runs it
      # (marker file appears); a startup-prompt-blocked pane swallows its
      # first byte, so no marker appears (FM_FAKE_PROBE_SWALLOW=1).
      for a in "$@"; do
        case "$a" in
          touch\ */.fm-launch-probe.*)
            if [ "${FM_FAKE_PROBE_SWALLOW:-0}" != 1 ]; then
              marker=${a#touch }
              marker=${marker#\'}
              marker=${marker%\'}
              if [ "${FM_FAKE_PROBE_SWALLOW_NESTED:-0}" = 1 ]; then
                n=0
                [ ! -f "${FM_FAKE_PROBE_COUNT_FILE:-/dev/null}" ] || n=$(cat "$FM_FAKE_PROBE_COUNT_FILE" 2>/dev/null || echo 0)
                n=$((n + 1))
                printf '%s\n' "$n" > "$FM_FAKE_PROBE_COUNT_FILE" 2>/dev/null || true
                [ "$n" -ge 2 ] || : > "$marker"
              else
                : > "$marker"
              fi
            fi
            ;;
        esac
      done
      for a in "$@"; do
        # The typed launch is a short script invocation; the fake pane honors
        # it by recording the staged script's content, so the full command's
        # markers (FM_OMP_HARNESS=omp, the OMP extension path) reach the log
        # the doorbell emulation below reads.
        case "$a" in
          *.fm-launch-*)
            script=${a#/bin/bash }
            marker=$script
            marker=${marker#\'}
            script=${marker%\'}
            printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"; [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_LAUNCH_LOG"
            ;;
        esac
      done
      case "$*" in
        *Enter*)
          if grep -Fq 'FM_OMP_HARNESS=omp' "$FM_FAKE_LAUNCH_LOG" 2>/dev/null; then
            # session_start activates the doorbell for the generated extension,
            # independently of whether the first turn ever acknowledges.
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
            if [ "${FM_FAKE_OMP_DYNAMIC_ACK:-0}" = 1 ]; then
              for extension in "$FM_FAKE_OMP_ACK_DIR"/*.omp-ext.ts; do
                [ -e "$extension" ] || continue
                : > "${extension%.omp-ext.ts}.omp-started"
                omp_doorbell_emulate "${extension%.omp-ext.ts}"
              done
            fi
            if [ -n "${FM_FAKE_OMP_META_TAMPER:-}" ]; then
              cp "$FM_FAKE_OMP_META_TAMPER" "$FM_FAKE_OMP_META_TAMPER.test-owner"
              printf 'window=unrelated:retry\n' > "$FM_FAKE_OMP_META_TAMPER"
            fi
            omp_secondmate_emulate
          fi
          if [ "${FM_FAKE_EXECUTE_RAW_LAUNCH:-0}" = 1 ]; then
            launch=$(tail -n 1 "$FM_FAKE_LAUNCH_LOG")
            (
              cd "$FM_FAKE_PANE_PATH"
              BASH_ENV="${FM_FAKE_PANE_BASH_ENV:-}" bash -c "$launch" \
                > "${FM_FAKE_RAW_EXECUTION_LOG:-/dev/null}" 2>&1
            )
          fi
          ;;
      esac
    fi
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/herdr" <<'SH'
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
omp_secondmate_emulate() {
  # Emulate a persistent secondmate's primary-extension handshake: the durable
  # session pointer, the four-line integration marker bound to a live pid, and
  # the home session lock, plus the parent-state doorbell receipt.
  local sm=${FM_FAKE_OMP_SECONDMATE_HOME:-}
  [ -n "$sm" ] || return 0
  mkdir -p "$sm/state/omp-sessions"
  printf '{"type":"session"}\n' > "$sm/state/omp-sessions/selected.jsonl"
  printf '%s\n' "$sm/state/omp-sessions/selected.jsonl" > "$sm/state/.omp-session"
  printf '%s\n%s\n%s\n%s\n' "$FM_FAKE_OMP_SM_VERSION" "$FM_FAKE_OMP_SM_PID" \
    "$FM_FAKE_OMP_SM_BUN" "$FM_FAKE_OMP_SM_BIN" \
    > "$sm/state/.omp-primary-extension-loaded"
  printf '%s\n' "$FM_FAKE_OMP_SM_PID" > "$sm/state/.lock"
  [ -z "${FM_FAKE_OMP_SM_DOORBELL:-}" ] || : > "$FM_FAKE_OMP_SM_DOORBELL"
}
cmd=${1:-}
sub=${2:-}
case "$cmd $sub" in
  "status --json")
    printf '%s\n' '{"client":{"version":"0.7.5","protocol":17},"server":{"running":true}}'
    ;;
  "session list")
    printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"/tmp/fm-profile-herdr.sock"}]}'
    ;;
  "workspace list")
    if [ "${FM_FAKE_HERDR_PARTIAL_PROJECTION:-0}" = 1 ]; then
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w1","label":"firstmate","active_tab_id":"w1:t1","focused":true}]}}'
    elif [ "${FM_FAKE_HERDR_AMBIGUOUS_RECLAIM:-0}" = 1 ]; then
      printf '{"result":{"workspaces":[{"workspace_id":"w1","label":"firstmate","active_tab_id":"w1:t1","focused":true},{"workspace_id":"w2","label":"%s","active_tab_id":"w2:t2","focused":false}]}}\n' \
        "$FM_FAKE_HERDR_RECLAIM_WORKSPACE_LABEL"
    else
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w1","label":"firstmate"}]}}'
    fi
    ;;
  "tab list")
    if [ "${FM_FAKE_HERDR_PARTIAL_PROJECTION:-0}" = 1 ]; then
      printf '%s\n' '{"result":{"tabs":[{"tab_id":"w1:t1","workspace_id":"w1","label":"1","focused":true}]}}'
    elif [ "${FM_FAKE_HERDR_AMBIGUOUS_RECLAIM:-0}" = 1 ]; then
      case "$*" in
        *"--workspace w2"*)
          printf '{"result":{"tabs":[{"tab_id":"w2:t2","workspace_id":"w2","label":"%s","focused":false}]}}\n' \
            "$FM_FAKE_HERDR_RECLAIM_TASK_LABEL"
          ;;
        *)
          printf '%s\n' '{"result":{"tabs":[{"tab_id":"w1:t1","workspace_id":"w1","label":"1","focused":true}]}}'
          ;;
      esac
    else
      printf '%s\n' '{"result":{"tabs":[]}}'
    fi
    ;;
  "pane list")
    printf '%s\n' '{"result":{"panes":[{"pane_id":"w2:p2","tab_id":"w2:t2"}]}}'
    ;;
  "workspace create")
    [ -z "${FM_FAKE_ENDPOINT_LOG:-}" ] || printf 'workspace create\n' >> "$FM_FAKE_ENDPOINT_LOG"
    printf '%s\n' '{"result":{"workspace":{"workspace_id":"w2"}}}'
    ;;
  "tab create")
    [ -z "${FM_FAKE_ENDPOINT_LOG:-}" ] || printf 'tab create\n' >> "$FM_FAKE_ENDPOINT_LOG"
    if [ "${FM_FAKE_HERDR_AMBIGUOUS_RECLAIM:-0}" = 1 ] \
       && [ "$(grep -c '^tab create$' "$FM_FAKE_ENDPOINT_LOG")" = 1 ]; then
      printf '%s\n' '{"result":{"tab":{"tab_id":"w2:t3"}}}'
    elif [ "${FM_FAKE_HERDR_PARTIAL_CREATE:-0}" != 0 ]; then
      if [ "$FM_FAKE_HERDR_PARTIAL_CREATE" = pane-only ]; then
        printf '%s\n' '{"result":{"root_pane":{"pane_id":"w1:p2"}}}'
      else
        printf '%s\n' '{"result":{"tab":{"tab_id":"w1:t2"}}}'
      fi
    else
      printf '%s\n' '{"result":{"tab":{"tab_id":"w1:t2"},"root_pane":{"pane_id":"w1:p2"}}}'
      # A created tab implies a live root pane again, so a pane that was proven
      # missing before a relaunch reports present after the new tab lands.
      [ -z "${FM_FAKE_HERDR_PANE_FLAG:-}" ] || : > "$FM_FAKE_HERDR_PANE_FLAG"
    fi
    ;;
  "pane process-info")
    if [ -n "${FM_FAKE_HERDR_NESTED_SHELL_FLAG:-}" ] && [ -f "$FM_FAKE_HERDR_NESTED_SHELL_FLAG" ]; then
      if [ "${FM_FAKE_HERDR_REFUSE_NESTED_SHELL:-0}" = 1 ]; then
        printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p2","shell_pid":4242,"foreground_process_group_id":4343,"foreground_processes":[{"pid":4343,"name":"sleep","argv0":"sleep"}]}}}'
      else
        printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p2","shell_pid":4242,"foreground_process_group_id":4343,"foreground_processes":[{"pid":4343,"name":"fish","argv0":"fish"}]}}}'
      fi
    else
      printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p2","shell_pid":4242,"foreground_process_group_id":4242,"foreground_processes":[{"pid":4242,"name":"fish","argv0":"fish"}]}}}'
    fi
    ;;
  "pane read")
    printf '%s\n' "${FM_FAKE_PANE_TAIL:-}"
    ;;
  "pane get")
    if [ -n "${FM_FAKE_HERDR_PANE_FLAG:-}" ] && [ ! -f "$FM_FAKE_HERDR_PANE_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    printf '{"result":{"pane":{"pane_id":"%s","foreground_cwd":"%s"}}}\n' "${3:-w1:p2}" "${FM_FAKE_PANE_PATH:-}"
    ;;
  "pane run")
    # The probe proves the pane executes commands: a swallowed probe
    # (FM_FAKE_PROBE_SWALLOW=1) leaves no marker.
    case "${4:-}" in
      touch\ */.fm-launch-probe.*)
        if [ "${FM_FAKE_PROBE_SWALLOW:-0}" != 1 ]; then
          marker=${4#touch }
          marker=${marker#\'}
          marker=${marker%\'}
            if [ "${FM_FAKE_PROBE_SWALLOW_NESTED:-0}" = 1 ]; then
              n=0
              [ ! -f "${FM_FAKE_PROBE_COUNT_FILE:-/dev/null}" ] || n=$(cat "$FM_FAKE_PROBE_COUNT_FILE" 2>/dev/null || echo 0)
              n=$((n + 1))
              printf '%s\n' "$n" > "$FM_FAKE_PROBE_COUNT_FILE" 2>/dev/null || true
              [ "$n" -ge 2 ] || : > "$marker"
            else
              : > "$marker"
            fi
        fi
        ;;
    esac
    if printf '%s' "${4:-}" | grep -Fq 'fm-treehouse-get.sh'; then
      [ -z "${FM_FAKE_HERDR_NESTED_SHELL_FLAG:-}" ] || : > "$FM_FAKE_HERDR_NESTED_SHELL_FLAG"
      case "${4:-}" in
        *' --ready-file '*)
          ready_file=${4##* --ready-file }
          printf '%s\n' "${FM_FAKE_HERDR_READY_PATH:-$FM_FAKE_PANE_PATH}" > "$ready_file"
          printf 'handoff\t%s\n' "${4:-}" >> "$FM_FAKE_TREEHOUSE_LOG"
          ;;
      esac
    fi
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      # The typed launch is a short script invocation; record the staged
      # script's content so the doorbell emulation below sees the same
      # markers a real pane would execute.
      case "${4:-}" in
        *.fm-launch-*)
          printf '%s\n' "${4:-}" >> "$FM_FAKE_LAUNCH_LOG"
          script=${4:-}
          script=${script#/bin/bash }
          marker=$script
          marker=${marker#\'}
          script=${marker%\'}
          [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_LAUNCH_LOG"
          ;;
        *)
          printf '%s\n' "${4:-}" >> "$FM_FAKE_LAUNCH_LOG"
          ;;
      esac
      launch_text=$(cat "$FM_FAKE_LAUNCH_LOG")
      if printf '%s' "$launch_text" | grep -Fq 'FM_OMP_HARNESS=omp'; then
        for extension in "${FM_FAKE_OMP_ACK_DIR:-/nonexistent}"/*.omp-ext.ts; do
          [ -e "$extension" ] || continue
          omp_doorbell_emulate "${extension%.omp-ext.ts}"
        done
        if [ -n "${FM_FAKE_OMP_ACK:-}" ]; then
          : > "$FM_FAKE_OMP_ACK"
          omp_doorbell_emulate "${FM_FAKE_OMP_ACK%.omp-started}"
        fi
        if [ "${FM_FAKE_OMP_DYNAMIC_ACK:-0}" = 1 ]; then
          ack=$(printf '%s' "$launch_text" | sed -n "s/.* -e '\([^']*\)\.omp-ext\.ts'.*/\1.omp-started/p")
          [ -z "$ack" ] || { : > "$ack"; omp_doorbell_emulate "${ack%.omp-started}"; }
        fi
        omp_secondmate_emulate
      fi
    fi
    ;;
  "pane send-text")
    [ -z "${FM_FAKE_LAUNCH_LOG:-}" ] || printf '%s\n' "${4:-}" >> "$FM_FAKE_LAUNCH_LOG"
    ;;
  "pane send-keys")
    case "${4:-}" in
      enter)
        if grep -Fq 'FM_OMP_HARNESS=omp' "${FM_FAKE_LAUNCH_LOG:-/dev/null}" 2>/dev/null; then
          for extension in "${FM_FAKE_OMP_ACK_DIR:-/nonexistent}"/*.omp-ext.ts; do
            [ -e "$extension" ] || continue
            omp_doorbell_emulate "${extension%.omp-ext.ts}"
          done
          if [ -n "${FM_FAKE_OMP_ACK:-}" ]; then
            : > "$FM_FAKE_OMP_ACK"
            omp_doorbell_emulate "${FM_FAKE_OMP_ACK%.omp-started}"
          fi
          omp_secondmate_emulate
        fi
        ;;
    esac
    ;;
  "pane close")
    [ -z "${FM_FAKE_ENDPOINT_LOG:-}" ] || printf 'pane close %s\n' "${3:-}" >> "$FM_FAKE_ENDPOINT_LOG"
    if [ "${FM_FAKE_HERDR_REFUSE_CLOSE:-0}" = 1 ]; then
      exit 0
    fi
    [ -z "${FM_FAKE_HERDR_PANE_FLAG:-}" ] || rm -f "$FM_FAKE_HERDR_PANE_FLAG"
    ;;
  "agent get")
    if [ "${FM_FAKE_HERDR_AMBIGUOUS_RECLAIM:-0}" = 1 ]; then
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    if [ -n "${FM_FAKE_HERDR_PANE_FLAG:-}" ] && [ ! -f "$FM_FAKE_HERDR_PANE_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    # FM_FAKE_HERDR_AGENT lets the doorbell-hint test observe a live non-OMP
    # agent (identity-gated hint must stay silent) or a confirmed OMP one.
    printf '%s\n' "{\"result\":{\"agent\":{\"agent\":\"${FM_FAKE_HERDR_AGENT:-omp}\",\"agent_status\":\"idle\"}}}"
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/herdr"
  cat > "$fakebin/herdr-ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "-axo pid=,ppid=")
    if [ -n "${FM_FAKE_HERDR_NESTED_SHELL_FLAG:-}" ] && [ -f "$FM_FAKE_HERDR_NESTED_SHELL_FLAG" ]; then
      printf '%s\n' '4242 1' '4300 4242' '4343 4300'
    else
      printf '%s\n' '4242 1'
    fi
    ;;
  "-p 4242 -o stat="|"-p 4343 -o stat=") printf '%s\n' 'S' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/herdr-ps"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_TREEHOUSE_LOG:-}" ] || printf '%s|%s\n' "$PWD" "$*" >> "$FM_FAKE_TREEHOUSE_LOG"
if [ "${1:-}" = get ] && printf '%s\n' "$*" | grep -Eq '(^| )--lease( |$)'; then
  if [ -n "${FM_TREEHOUSE_GUARD_COMPLETE_FILE:-}" ]; then
    ( cd "$FM_FAKE_PANE_PATH" \
      && git status --porcelain --untracked-files=all >/dev/null \
      && git checkout --detach --force HEAD >/dev/null \
      && git reset --hard HEAD >/dev/null \
      && git clean -fd >/dev/null ) || exit $?
  fi
  printf '%s\n' "$FM_FAKE_PANE_PATH"
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/codex" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_DESCENDANT_SPAWN:-}" ]; then
  "$FM_FAKE_DESCENDANT_SPAWN" "$FM_FAKE_DESCENDANT_ID" "$FM_FAKE_DESCENDANT_PROJECT" \
    --harness omp --backend tmux --model openai-codex/gpt-5.6-luna --effort high \
    --mode no-mistakes --yolo off
fi
SH
  chmod +x "$fakebin/codex"
  cat > "$fakebin/mkdir" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -n "${FM_FAKE_MKDIR_FAIL_PATH:-}" ] && [ "$arg" = "$FM_FAKE_MKDIR_FAIL_PATH" ]; then
    printf 'injected mkdir failure for %s\n' "$arg" >&2
    exit 1
  fi
done
exec /bin/mkdir "$@"
SH
  chmod +x "$fakebin/mkdir"
  fm_fake_exit0 "$fakebin" pi-signed
  cat > "$fakebin/omp" <<'SH'
#!/usr/bin/env bun
case "${1:-}" in
  --help)
    printf '%s\n' '--model=<value>' '--thinking=<value>' '--auto-approve' '--session-dir=<value>' '-e, --extension=<value>' '-r, --resume=<value>' '--prewalk native-switch' '--prewalk-into=<value>' '--config=<value>'
    [ "${FM_FAKE_OMP_NO_PREWALK:-1}" != 1 ] || printf '%s\n' '--no-prewalk'
    ;;
  --version) printf 'omp/17.2.11\n' ;;
  config)
    printf '{"key":"prewalk.enabled","value":%s,"type":"boolean"}\n' "${FM_FAKE_OMP_PREWALK_ENABLED:-false}"
    ;;
  models)
    if [ -n "${FM_FAKE_OMP_CATALOG_DIR:-}" ] && [ "$PWD" = "$FM_FAKE_OMP_CATALOG_DIR" ]; then
      printf '%s\n' '{"models":[{"provider":"ollama","id":"gemma3:12b","selector":"ollama/gemma3:12b","thinking":[]}]}'
    else
      printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-5.6-terra","selector":"openai-codex/gpt-5.6-terra","thinking":["low","medium","high","xhigh","max"]},{"provider":"openai-codex","id":"gpt-5.6-luna","selector":"openai-codex/gpt-5.6-luna","thinking":["low","medium","high","xhigh","max"]}]}'
    fi
    ;;
  *)
    [ -z "${FM_FAKE_RAW_OMP_EXECUTED:-}" ] || : > "$FM_FAKE_RAW_OMP_EXECUTED"
    exit 0
    ;;
esac
SH
  chmod +x "$fakebin/omp"
  ln -s "$RAW_DIRECT_TRUE" "$fakebin/custom-agent"
  cat > "$fakebin/flock" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  [ "$arg" != omp ] || exec omp --legacy
done
exit 0
SH
  chmod +x "$fakebin/flock"
  cat > "$fakebin/bun" <<'SH'
#!/usr/bin/env bash
script=$1
shift
exec bash "$script" "$@"
SH
  chmod +x "$fakebin/bun"
  printf '%s\n' "$fakebin"
}

make_spawn_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf '%s\n' "$harness" > "$home/config/crew-harness"
  printf 'off\n' > "$home/config/herdr-presentation-spaces"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  for id in "$@"; do
    [ ! -e "/tmp/fm-$id" ] && [ ! -L "/tmp/fm-$id" ] \
      || fail "refusing fixture task-id collision at /tmp/fm-$id"
    mkdir -p "$home/data/$id"
    printf 'brief for %s\n' "$id" > "$home/data/$id/brief.md"
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog"
}

enable_dispatch_profile() {
  local home=$1
  printf '%s\n' '{"rules":[{"when":"current events","use":{"harness":"grok","model":"grok-4","effort":"high"}}],"default":{"harness":"codex","model":"gpt-5","effort":"medium"}}' \
    > "$home/config/crew-dispatch.json"
}

# Writes the task record bin/fm-dispatch-resolve.sh leaves in data/<id>/ (its
# documented shape: task, status, the bound profile axes with null for an unset
# axis, and the chosen candidate's evidence as selection).
record_dispatch() {  # <home> <id> <status> [<harness> <model> <effort> <prewalk_into> [<selection json>]]
  local home=$1 id=$2 status=$3
  mkdir -p "$home/data/$id"
  jq -cn --arg id "$id" --arg status "$status" --arg h "${4:-}" --arg m "${5:-}" --arg e "${6:-}" --arg p "${7:-}" \
    --argjson selection "${8:-null}" '
    def opt: if . == "" then null else . end;
    if $status == "clear" then
      {task: $id, status: $status,
       profile: {harness: $h, model: ($m | opt), effort: ($e | opt), prewalk_into: ($p | opt)},
       selection: ($selection // {profile: {harness: $h, model: ($m | opt)}, provider: $h, eligible: true, reason: "ok"})}
    else {task: $id, status: $status, profile: null, selection: null} end' \
    > "$home/data/$id/dispatch-resolution.json"
}

make_seeded_secondmate_home() {
  local home=$1 id=$2
  mkdir -p "$home/bin" "$home/data"
  printf '# Firstmate\n' > "$home/AGENTS.md"
  printf '%s\n' "$id" > "$home/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$home/data/charter.md"
}
commit_project_omp_extension() {
  local proj=$1 wt=$2 source=${3:-}
  mkdir -p "$proj/.omp/extensions"
  if [ -n "$source" ]; then
    cp "$source" "$proj/.omp/extensions/fm-primary-omp.ts"
  else
    printf '%s\n' 'throw new Error("project extension executed");' > "$proj/.omp/extensions/project.ts"
  fi
  git -C "$proj" add .omp/extensions
  sync_project_commit "$proj" "$wt" 'add omp extension'
}
sync_project_commit() {
  local proj=$1 wt=$2 message=$3 branch
  git -C "$proj" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm "$message"
  branch=$(git -C "$proj" branch --show-current)
  git -C "$proj" push -q origin "$branch"
  git -C "$wt" fetch -q origin
  git -C "$wt" merge --ff-only "origin/$branch" >/dev/null
}

run_spawn() {
  local home=$1 wt=$2 fakebin=$3 launchlog=$4 endpointlog treehouselog herdrpaneflag herdrshellflag rc meta tasktmp
  shift 4
  endpointlog="${launchlog%/*}/endpoint.log"
  treehouselog="${launchlog%/*}/treehouse.log"
  herdrpaneflag="${launchlog%/*}/herdr-pane"
  herdrshellflag="${launchlog%/*}/herdr-nested-shell"
  : > "$launchlog"
  : > "$endpointlog"
  : > "$treehouselog"
  : > "$herdrpaneflag"
  rm -f "$herdrshellflag"
  # CLAUDE_CONFIG_DIR is forwarded onto claude launches by fm-spawn, so pin it
  # explicitly (empty by default) instead of leaking the invoking shell's value,
  # which would make launch assertions depend on the developer's environment.
  # A test opts in to the set case via FM_TEST_CLAUDE_CONFIG_DIR.
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    HERDR_ENV='' HERDR_PANE_ID='' HERDR_SESSION='' HERDR_SOCKET_PATH='' \
    HERDR_TAB_ID='' HERDR_WORKSPACE_ID='' \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    HOME="${FM_TEST_HOME_OVERRIDE:-$HOME}" IS_SANDBOX="${FM_TEST_IS_SANDBOX:-}" \
    CLAUDE_CONFIG_DIR="${FM_TEST_CLAUDE_CONFIG_DIR:-}" \
    FM_OMP_AUTH_BROKER_URL="${FM_TEST_OMP_AUTH_BROKER_URL:-}" \
    FM_OMP_AUTH_BROKER_TOKEN_FILE="${FM_TEST_OMP_AUTH_BROKER_TOKEN_FILE:-}" \
    FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_ENDPOINT_LOG="$endpointlog" \
    FM_FAKE_TREEHOUSE_LOG="$treehouselog" FM_FAKE_OMP_ACK="${FM_TEST_OMP_ACK:-}" \
    FM_FAKE_OMP_DYNAMIC_ACK="${FM_TEST_OMP_DYNAMIC_ACK:-0}" FM_FAKE_OMP_ACK_DIR="$home/state" \
    FM_FAKE_OMP_NO_PREWALK="${FM_TEST_OMP_NO_PREWALK:-1}" \
    FM_FAKE_OMP_NO_DOORBELL="${FM_TEST_OMP_NO_DOORBELL:-0}" \
    FM_FAKE_OMP_DOORBELL_FAIL="${FM_TEST_OMP_DOORBELL_FAIL:-}" \
    FM_OMP_DOORBELL_ACK_POLLS="${FM_TEST_OMP_DOORBELL_ACK_POLLS:-}" \
    FM_FAKE_OMP_PREWALK_ENABLED="${FM_TEST_OMP_PREWALK_ENABLED:-false}" \
    FM_FAKE_OMP_CATALOG_DIR="${FM_TEST_OMP_CATALOG_DIR:-}" \
    FM_FAKE_MKDIR_FAIL_PATH="${FM_TEST_MKDIR_FAIL_PATH:-}" \
    FM_FAKE_HERDR_PARTIAL_CREATE="${FM_TEST_HERDR_PARTIAL_CREATE:-0}" \
    FM_FAKE_HERDR_PARTIAL_PROJECTION="${FM_TEST_HERDR_PARTIAL_PROJECTION:-0}" \
    FM_FAKE_HERDR_AMBIGUOUS_RECLAIM="${FM_TEST_HERDR_AMBIGUOUS_RECLAIM:-0}" \
    FM_FAKE_HERDR_RECLAIM_WORKSPACE_LABEL="${FM_TEST_HERDR_RECLAIM_WORKSPACE_LABEL:-}" \
    FM_FAKE_HERDR_RECLAIM_TASK_LABEL="${FM_TEST_HERDR_RECLAIM_TASK_LABEL:-}" \
    FM_FAKE_HERDR_PANE_FLAG="$herdrpaneflag" \
    FM_FAKE_HERDR_NESTED_SHELL_FLAG="$herdrshellflag" \
    FM_FAKE_HERDR_READY_PATH="${FM_TEST_HERDR_READY_PATH:-}" \
    FM_FAKE_HERDR_REFUSE_NESTED_SHELL="${FM_TEST_HERDR_REFUSE_NESTED_SHELL:-0}" \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS="${FM_TEST_HERDR_IDLE_SHELL_PROOF_POLLS:-}" \
    FM_FAKE_HERDR_REFUSE_CLOSE="${FM_TEST_HERDR_REFUSE_CLOSE:-0}" \
    FM_FAKE_HERDR_AGENT="${FM_TEST_HERDR_AGENT:-}" \
    FM_FAKE_OMP_META_TAMPER="${FM_TEST_OMP_META_TAMPER:-}" \
    FM_FAKE_EXECUTE_RAW_LAUNCH="${FM_TEST_EXECUTE_RAW_LAUNCH:-0}" \
    FM_FAKE_RAW_OMP_EXECUTED="${FM_TEST_RAW_OMP_EXECUTED:-}" \
    FM_FAKE_PANE_BASH_ENV="${FM_TEST_PANE_BASH_ENV:-}" \
    FM_FAKE_RAW_EXECUTION_LOG="${FM_TEST_RAW_EXECUTION_LOG:-}" \
    FM_FAKE_PROBE_SWALLOW="${FM_TEST_PROBE_SWALLOW:-0}" \
    FM_FAKE_PROBE_SWALLOW_NESTED="${FM_TEST_PROBE_SWALLOW_NESTED:-0}" \
    FM_FAKE_PROBE_COUNT_FILE="${FM_TEST_PROBE_COUNT_FILE:-}" \
    FM_PANE_LAUNCH_PROBE_POLLS="${FM_TEST_PROBE_POLLS:-}" \
    FM_PANE_LAUNCH_PROBE_INTERVAL="${FM_TEST_PROBE_INTERVAL:-}" \
    FM_FAKE_PANE_TAIL="${FM_FAKE_PANE_TAIL:-}" \
    BASH_ENV="${FM_TEST_SPAWN_BASH_ENV:-}" \
    FM_HERDR_PS_BIN="$fakebin/herdr-ps" \
    GROK_HOME="$home/grok-home" PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then
    for meta in "$home/state"/*.meta; do
      [ -f "$meta" ] || continue
      tasktmp=$(sed -n 's/^tasktmp=//p' "$meta")
      case "$tasktmp" in /tmp/fm-profile-*) rm -rf "$tasktmp" ;; esac
    done
  fi
  return "$rc"
}

# Ship spawns carry an explicit delivery contract (AGENTS.md section 7); these
# tests are about profile resolution, so they pass a fixed valid one.
run_ship_spawn() {
  run_spawn "$@" --mode no-mistakes --yolo off
}

read_case_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG <<EOF
$1
EOF
}

assert_meta_profile() {
  local meta=$1 harness=$2 model=$3 effort=$4
  assert_grep "harness=$harness" "$meta" "meta missing harness=$harness"
  assert_grep "model=$model" "$meta" "meta missing model=$model"
  assert_grep "effort=$effort" "$meta" "meta missing effort=$effort"
}

test_no_profile_keeps_claude_profile_defaults() {
  local rec id out status launch tasktmp script typed
  id=$(profile_id profile-off-z1)
  rec=$(make_spawn_case profile-off claude "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn without profile flags should succeed"
  assert_contains "$out" "spawned $id harness=claude" "spawn did not report claude"
  assert_meta_profile "$HOME_DIR/state/$id.meta" claude default default

  launch=$(cat "$LAUNCH_LOG")
  # The launch is staged to a private script typed as a short /bin/bash
  # invocation: the staged content carries the canonical command while the
  # typed line stays well under the pane-typing bound. The exec prefix is
  # part of that canonical staged command.
  assert_contains "$launch" "FM_TASK_ID='$id'" "staged launch did not carry the task identity"
  # The steering doorbell names "$FM_TASK_INBOX", so the launch must bind it to
  # the task's own absolute inbox in the physical state dir.
  assert_contains "$launch" "FM_TASK_INBOX='$(cd "$HOME_DIR/state" && pwd -P)/$id.inbox'" "staged launch did not export the task's absolute steering inbox"
  assert_contains "$launch" "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false exec claude --dangerously-skip-permissions" "staged launch did not carry the canonical claude command"
  assert_contains "$launch" "encode launch-brief" "staged launch did not carry the brief encoder"
  tasktmp=$(sed -n 's/^tasktmp=//p' "$HOME_DIR/state/$id.meta")
  script=$(printf '%s\n' "$launch" | grep -F "/bin/bash '$tasktmp" | head -1)
  [ -n "$script" ] || fail "typed launch line did not invoke the staged script: $launch"
  typed=${script#/bin/bash }
  [ "${#typed}" -le 512 ] || fail "typed launch line exceeds the 512-byte pane-typing bound"
  pass "no --model/--effort records defaults and types the claude launch instructions"
}

test_relative_home_overrides_launch_with_absolute_cross_process_paths() {
  local rec id out status launch home_real
  id=$(profile_id profile-relative-paths-z1b)
  rec=$(make_spawn_case profile-relative-paths pi "$id")
  read_case_record "$rec"
  home_real=$(cd "$HOME_DIR" && pwd -P)
  mkdir -p "$CASE_DIR/cdpath/home/state" "$CASE_DIR/cdpath/home/data"
  : > "$LAUNCH_LOG"

  out=$(
    cd "$CASE_DIR" || exit 1
    CDPATH="$CASE_DIR/cdpath" FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE=home/state FM_DATA_OVERRIDE=home/data \
      FM_PROJECTS_OVERRIDE=home/projects FM_CONFIG_OVERRIDE=home/config \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME=home/grok-home PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with relative home overrides should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$home_real/state/$id.pi-ext.ts'" \
    "relative FM_STATE_OVERRIDE leaked into Pi's cross-process extension path"
  assert_contains "$launch" "< '$home_real/data/$id/brief.md'" \
    "relative FM_DATA_OVERRIDE leaked into the cross-process brief path"
  pass "relative home overrides ignore CDPATH and become absolute before spawn launch construction"
}

test_home_defaults_preserve_absolute_or_resolve_relative_paths() {
  local rec relative_id absolute_id out status launch home_real linked_home
  relative_id=$(profile_id profile-relative-home-defaults-z1c)
  absolute_id=$(profile_id profile-absolute-home-defaults-z1d)
  rec=$(make_spawn_case profile-home-defaults pi "$relative_id" "$absolute_id")
  read_case_record "$rec"
  home_real=$(cd "$HOME_DIR" && pwd -P)

  : > "$LAUNCH_LOG"
  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
      FM_PROJECTS_OVERRIDE=home/projects FM_CONFIG_OVERRIDE=home/config \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME=home/grok-home PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$relative_id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with relative FM_HOME defaults should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$home_real/state/$relative_id.pi-ext.ts'" \
    "relative FM_HOME leaked into Pi's default cross-process extension path"
  assert_contains "$launch" "< '$home_real/data/$relative_id/brief.md'" \
    "relative FM_HOME leaked into the default cross-process brief path"

  linked_home="$CASE_DIR/home-link"
  ln -s "$HOME_DIR" "$linked_home"
  : > "$LAUNCH_LOG"
  out=$(
    FM_ROOT_OVERRIDE='' FM_HOME="$linked_home" \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
      FM_PROJECTS_OVERRIDE="$linked_home/projects" FM_CONFIG_OVERRIDE="$linked_home/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME="$linked_home/grok-home" PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$absolute_id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with absolute symlink-spelled FM_HOME defaults should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$linked_home/state/$absolute_id.pi-ext.ts'" \
    "absolute FM_HOME spelling changed in Pi's default cross-process extension path"
  assert_contains "$launch" "< '$linked_home/data/$absolute_id/brief.md'" \
    "absolute FM_HOME spelling changed in the default cross-process brief path"
  pass "FM_HOME defaults resolve relative paths and preserve absolute spellings"
}

test_absolute_override_spelling_is_preserved_in_launch_paths() {
  local rec id out status launch linked_home
  id=$(profile_id profile-absolute-paths-z1c)
  rec=$(make_spawn_case profile-absolute-paths pi "$id")
  read_case_record "$rec"
  linked_home="$CASE_DIR/home-link"
  ln -s "$HOME_DIR" "$linked_home"
  : > "$LAUNCH_LOG"

  out=$(
    FM_ROOT_OVERRIDE='' FM_HOME="$linked_home" \
      FM_STATE_OVERRIDE="$linked_home/state" FM_DATA_OVERRIDE="$linked_home/data" \
      FM_PROJECTS_OVERRIDE="$linked_home/projects" FM_CONFIG_OVERRIDE="$linked_home/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      CLAUDE_CONFIG_DIR='' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      GROK_HOME="$linked_home/grok-home" PATH="$FAKEBIN_DIR:$PATH" \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 0 "$status" "spawn with absolute symlink-spelled overrides should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "-e '$linked_home/state/$id.pi-ext.ts'" \
    "absolute FM_STATE_OVERRIDE spelling changed in Pi's cross-process extension path"
  assert_contains "$launch" "< '$linked_home/data/$id/brief.md'" \
    "absolute FM_DATA_OVERRIDE spelling changed in the cross-process brief path"
  pass "absolute override spellings are preserved in spawn launch paths"
}

test_unresolvable_relative_overrides_fail_loudly() {
  local rec id out status
  id=$(profile_id profile-unresolvable-paths-z1d)
  rec=$(make_spawn_case profile-unresolvable-paths pi "$id")
  read_case_record "$rec"

  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=missing-home \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 1 "$status" "spawn with an unresolvable relative home should fail"
  assert_contains "$out" "FM_HOME directory cannot be resolved: missing-home" \
    "spawn did not name the unresolvable FM_HOME"

  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE=missing-state FM_DATA_OVERRIDE=home/data \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 1 "$status" "spawn with an unresolvable relative state override should fail"
  assert_contains "$out" "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" \
    "spawn did not name the unresolvable FM_STATE_OVERRIDE"

  out=$(
    cd "$CASE_DIR" || exit 1
    FM_ROOT_OVERRIDE='' FM_HOME=home \
      FM_STATE_OVERRIDE=home/state FM_DATA_OVERRIDE=missing-data \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1
  )
  status=$?
  expect_code 1 "$status" "spawn with an unresolvable relative data override should fail"
  assert_contains "$out" "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" \
    "spawn did not name the unresolvable FM_DATA_OVERRIDE"
  pass "unresolvable relative spawn overrides fail with named diagnostics"
}

test_active_dispatch_profile_requires_explicit_harness_for_ship() {
  local rec id out status
  id=$(profile_id profile-required-ship-z11)
  rec=$(make_spawn_case profile-required-ship claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "ship spawn without explicit harness should fail when dispatch profiles are active"
  assert_contains "$out" "config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules" \
    "spawn did not explain the dispatch-profile backstop"
  assert_absent "$HOME_DIR/state/$id.meta" "ship refusal should happen before meta is written"
  pass "active crew-dispatch profile requires an explicit harness for ship spawns"
}

test_active_dispatch_profile_requires_explicit_harness_for_scout() {
  local rec id out status
  id=$(profile_id profile-required-scout-z12)
  rec=$(make_spawn_case profile-required-scout claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout)
  status=$?
  expect_code 1 "$status" "scout spawn without explicit harness should fail when dispatch profiles are active"
  assert_contains "$out" "config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules" \
    "scout refusal did not explain the dispatch-profile backstop"
  assert_absent "$HOME_DIR/state/$id.meta" "scout refusal should happen before meta is written"
  pass "active crew-dispatch profile requires an explicit harness for scout spawns"
}

test_active_dispatch_profile_allows_explicit_harness() {
  local rec id out status launch
  id=$(profile_id profile-explicit-z13)
  rec=$(make_spawn_case profile-explicit claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "explicit harness should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report explicit codex harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec codex --model 'gpt-5' -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox" \
    "explicit harness launch did not thread model and effort"
  pass "active crew-dispatch profile allows an explicit resolved harness"
}

test_active_dispatch_profile_allows_positional_harness() {
  local rec id out status
  id=$(profile_id profile-positional-z14)
  rec=$(make_spawn_case profile-positional claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "positional harness should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report positional codex harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  pass "active crew-dispatch profile allows the legacy positional harness form"
}

test_active_dispatch_profile_allows_raw_launch_command() {
  local rec id out status launch
  id=$(profile_id profile-raw-z15)
  rec=$(make_spawn_case profile-raw claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --flag __KEEPLITERAL__")
  status=$?
  expect_code 0 "$status" "raw launch command should satisfy active dispatch-profile requirement"
  assert_contains "$out" "spawned $id harness=custom-agent" "spawn did not report raw command harness"
  assert_meta_profile "$HOME_DIR/state/$id.meta" custom-agent default default
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "/usr/bin/env $RAW_DIRECT_TRUE --flag __KEEPLITERAL__" "raw launch command changed"
  pass "active crew-dispatch profile preserves raw direct non-OMP launch arguments"
}

test_recorded_dispatch_selection_refuses_conflicting_flags() {
  local rec id out status
  id=$(profile_id profile-selected-conflict-z15c)
  rec=$(make_spawn_case profile-selected-conflict claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  record_dispatch "$HOME_DIR" "$id" clear claude opus high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 1 "$status" "flags that differ from the recorded selection should be refused"
  assert_contains "$out" 'launch flags do not match the clear dispatch selection --harness claude --model opus --effort high' \
    "refusal did not name the recorded selection"
  assert_absent "$HOME_DIR/state/$id.meta" "a selection mismatch should refuse before task publication"
  assert_equals '' "$(cat "$LAUNCH_LOG")" "a selection mismatch must not create a worker"
  pass "a clear recorded dispatch selection refuses conflicting launch flags"
}

test_recorded_dispatch_selection_allows_matching_flags_and_unset_effort() {
  local rec id out status
  id=$(profile_id profile-selected-match-z15d)
  rec=$(make_spawn_case profile-selected-match claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  record_dispatch "$HOME_DIR" "$id" clear codex gpt-5 ''

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort low)
  status=$?
  expect_code 0 "$status" "the recorded selection with a fallback effort should launch: $out"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 low
  assert_no_grep 'dispatch_override=' "$HOME_DIR/state/$id.meta" "a matching launch should record no override"
  assert_equals "$(jq -c .selection "$HOME_DIR/data/$id/dispatch-resolution.json")" \
    "$(sed -n 's/^dispatch_selection=//p' "$HOME_DIR/state/$id.meta")" "a matching launch should record the chosen evidence"
  pass "a clear recorded selection launches its own flags and leaves an unset effort unbound"
}

test_recorded_dispatch_selection_override_records_reason() {
  local rec id out status
  id=$(profile_id profile-selected-override-z15e)
  rec=$(make_spawn_case profile-selected-override claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  record_dispatch "$HOME_DIR" "$id" clear claude opus high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high \
    --dispatch-override 'brief needs the strongest reasoning class')
  status=$?
  expect_code 0 "$status" "an override with a reason should permit a different launch: $out"
  assert_contains "$out" "spawned $id harness=codex" "spawn did not report the overridden Codex launch"
  assert_equals 'brief needs the strongest reasoning class' "$(sed -n 's/^dispatch_override=//p' "$HOME_DIR/state/$id.meta")" \
    "task metadata omitted the override reason"
  pass "an override with its reason permits a different launch and is recorded durably"
}

# A raw command keeps its own options, so matching --model/--effort beside it
# proves nothing about what the worker runs.
test_recorded_dispatch_selection_refuses_raw_launch_without_override() {
  local rec id out status
  id=$(profile_id profile-selected-raw-z15f)
  rec=$(make_spawn_case profile-selected-raw claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  record_dispatch "$HOME_DIR" "$id" clear custom-agent

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --flag")
  status=$?
  expect_code 1 "$status" "a raw command under a clear selection should be refused without an override"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused raw launch should not publish the task"
  assert_equals '' "$(cat "$LAUNCH_LOG")" "a refused raw launch must not create a worker"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "custom-agent --flag" --dispatch-override 'verifying a new adapter')
  status=$?
  expect_code 0 "$status" "a raw command with an override should launch: $out"
  assert_equals 'verifying a new adapter' "$(sed -n 's/^dispatch_override=//p' "$HOME_DIR/state/$id.meta")" "task metadata omitted the override reason"
  pass "a clear selection refuses a raw launch command unless an override is recorded"
}

test_non_clear_dispatch_records_keep_the_manual_intake() {
  local rec dispatch_status id out status
  for dispatch_status in ambiguous escalate error off; do
    id=$(profile_id "profile-nonclear-$dispatch_status-z15g")
    rec=$(make_spawn_case "profile-nonclear-$dispatch_status" claude "$id")
    read_case_record "$rec"
    enable_dispatch_profile "$HOME_DIR"
    record_dispatch "$HOME_DIR" "$id" "$dispatch_status"

    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" --harness codex --model gpt-5 --effort high)
    status=$?
    expect_code 0 "$status" "a $dispatch_status record should accept the manual intake flags: $out"
    assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
    assert_no_grep 'dispatch_selection=' "$HOME_DIR/state/$id.meta" "a $dispatch_status record should record no selection"
    assert_no_grep 'dispatch_override=' "$HOME_DIR/state/$id.meta" "a $dispatch_status record should record no override"
  done
  pass "ambiguous, escalate, error, and off records leave the manual intake flags in control"
}

test_malformed_dispatch_record_refuses() {
  local rec id out status
  id=$(profile_id profile-malformed-record-z15h)
  rec=$(make_spawn_case profile-malformed-record claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  printf '%s\n' '{"task":"another-task","status":"clear","profile":{"harness":"codex"},"selection":{}}' \
    > "$HOME_DIR/data/$id/dispatch-resolution.json"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" --harness codex)
  status=$?
  expect_code 1 "$status" "a record naming another task should be refused"
  assert_contains "$out" "malformed dispatch resolution" "refusal did not name the malformed record"
  assert_absent "$HOME_DIR/state/$id.meta" "a malformed record should refuse before task publication"
  pass "a malformed dispatch record refuses rather than being selected around"
}

test_batch_checks_each_task_against_its_own_record() {
  local rec id1 id2 out status
  id1=$(profile_id profile-batch-own-a-z15i)
  id2=$(profile_id profile-batch-own-b-z15j)
  rec=$(make_spawn_case profile-batch-own claude "$id1" "$id2")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  record_dispatch "$HOME_DIR" "$id1" clear codex gpt-5 high
  record_dispatch "$HOME_DIR" "$id2" clear claude opus high

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 1 "$status" "a batch with one conflicting task record should report failure"
  assert_meta_profile "$HOME_DIR/state/$id1.meta" codex gpt-5 high
  assert_absent "$HOME_DIR/state/$id2.meta" "the task whose record selects claude must not launch codex"
  assert_contains "$out" "batch: FAILED to spawn $id2" "batch did not name the refused task"
  pass "batch dispatch checks each task against its own recorded selection"
}

test_raw_omp_spellings_refuse_before_raw_execution() {
  local raw rec id out status index=0
  local -a cases=(
    'omp --legacy'
    $' \tomp --legacy'
    'command omp --legacy'
    'command -p omp --legacy'
    'command -- omp --legacy'
    'command -p -- omp --legacy'
    'OMP_HOME=/tmp omp --legacy'
  )
  for raw in "${cases[@]}"; do
    index=$((index + 1))
    id=$(profile_id "profile-raw-omp-z15b-$index")
    rec=$(make_spawn_case "profile-raw-omp-$index" claude "$id")
    read_case_record "$rec"
    enable_dispatch_profile "$HOME_DIR"
    export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
    export FM_TEST_EXECUTE_RAW_LAUNCH=1
    export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" "$raw")
    status=$?
    unset FM_TEST_OMP_ACK FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
    expect_code 1 "$status" "raw OMP spelling must refuse before launch: $raw"
    assert_contains "$out" "raw launch command could invoke omp" \
      "raw OMP refusal did not name its verified-harness boundary: $raw"
    assert_absent "$CASE_DIR/raw-omp-executed" "raw OMP spelling executed its harmless fake: $raw"
    [ ! -s "$LAUNCH_LOG" ] || fail "raw OMP spelling typed a launch command: $raw"
    [ ! -s "$CASE_DIR/endpoint.log" ] || fail "raw OMP spelling created an endpoint: $raw"
  done
  pass "raw OMP spellings refuse before raw execution"
}

test_ambiguous_raw_omp_spellings_refuse_before_raw_execution() {
  local raw rec id out status index=0
  local -a cases=(
    '"omp" --legacy'
    "o'mp' --legacy"
    "\$OMP_BIN --legacy"
    "OMP_BIN=omp \"\$OMP_BIN\" --legacy"
    '\\omp --legacy'
    'command -v omp'
    'command -x omp'
    'env OMP_HOME=/tmp omp --legacy'
    'custom-agent; omp --legacy'
    'omp() { :; }; omp --legacy'
    'alias omp=custom-agent; omp --legacy'
    'time omp --legacy'
    '! omp --legacy'
    '?mp --legacy'
    'command -p ?mp --legacy'
    "custom-agent \`omp --legacy\`"
    'command command omp --legacy'
    'bash -c omp --legacy'
    './omp --legacy'
    'nohup omp --legacy'
    'command nohup omp --legacy'
    'flock /tmp/fm.lock omp --legacy'
    'command flock /tmp/fm.lock omp --legacy'
    '-i omp --legacy'
    '--ignore-environment omp --legacy'
    '-u OMP_HOME omp --legacy'
    'custom-agent *'
    'custom-agent --flag # ignored'
    'command FOO=bar omp --legacy'
    'custom-agent=ignored omp --legacy'
    'command -- custom-agent=ignored omp --legacy'
    'LD_PRELOAD=/tmp/launch-omp.so /usr/bin/true'
    "$RAW_DIRECT_PRINTF !42"
    "'omp --legacy"
  )
  for raw in "${cases[@]}"; do
    index=$((index + 1))
    id=$(profile_id "profile-ambiguous-omp-z15c-$index")
    rec=$(make_spawn_case "profile-ambiguous-omp-$index" claude "$id")
    read_case_record "$rec"
    enable_dispatch_profile "$HOME_DIR"
    if [ "$raw" = '?mp --legacy' ] || [ "$raw" = 'command -p ?mp --legacy' ] || [ "$raw" = './omp --legacy' ]; then
      ln -s "$FAKEBIN_DIR/omp" "$WT_DIR/omp"
    fi
    export FM_TEST_EXECUTE_RAW_LAUNCH=1
    export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" "$raw")
    status=$?
    unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
    expect_code 1 "$status" "ambiguous raw OMP spelling must refuse before launch: $raw"
    assert_contains "$out" "raw launch command could invoke omp" \
      "ambiguous raw OMP refusal did not name its boundary: $raw"
    assert_absent "$CASE_DIR/raw-omp-executed" "ambiguous raw OMP spelling executed its harmless fake: $raw"
    [ ! -s "$LAUNCH_LOG" ] || fail "ambiguous raw OMP spelling typed a launch command: $raw"
    [ ! -s "$CASE_DIR/endpoint.log" ] || fail "ambiguous raw OMP spelling created an endpoint: $raw"
  done
  pass "ambiguous raw OMP spellings refuse before raw execution"
}

test_raw_non_omp_launches_keep_their_existing_escape_hatch() {
  local rec id out status
  id=$(profile_id profile-raw-non-omp-z15d)
  rec=$(make_spawn_case profile-raw-non-omp claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  ln -s "$RAW_DIRECT_PRINTF" "$FAKEBIN_DIR/custom-omp-agent"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'custom-omp-agent %s raw-escape-ok')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "lookalike non-OMP raw command should still launch"
  assert_contains "$out" "spawned $id harness=custom-omp-agent" \
    "lookalike non-OMP raw command lost its executable identity"
  [ "$(cat "$CASE_DIR/raw-execution.log")" = raw-escape-ok ] \
    || fail "lookalike non-OMP raw launch did not execute its target with its arguments"
  pass "lookalike non-OMP raw launches preserve the escape hatch"
}

test_raw_non_omp_launches_bypass_pane_aliases_and_functions() {
  local rec id out status pane_env
  id=$(profile_id profile-raw-pane-resolution-z15e)
  rec=$(make_spawn_case profile-raw-pane-resolution claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  rm "$FAKEBIN_DIR/custom-agent"
  ln -s "$RAW_DIRECT_PRINTF" "$FAKEBIN_DIR/custom-agent"
  pane_env="$CASE_DIR/pane-env"
  cat > "$pane_env" <<'SH'
custom-agent() { omp "$@"; }
SH
  export FM_TEST_PANE_BASH_ENV="$pane_env"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'custom-agent %s pane-resolution-ok')
  status=$?
  unset FM_TEST_PANE_BASH_ENV FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "raw direct non-OMP launch should bypass an ambient pane function"
  assert_absent "$CASE_DIR/raw-omp-executed" "ambient pane function executed the harmless fake OMP"
  [ "$(cat "$CASE_DIR/raw-execution.log")" = pane-resolution-ok ] \
    || fail "raw direct non-OMP launch did not execute its target with its arguments"
  pass "raw direct non-OMP launches bypass ambient pane aliases and functions"
}

test_raw_non_omp_launches_preserve_plain_assignments() {
  local rec id out status
  id=$(profile_id profile-raw-assignment-z15f)
  rec=$(make_spawn_case profile-raw-assignment claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  cat > "$CASE_DIR/pane-env" <<'SH'
touch "$FM_TEST_RAW_SHELL_STARTED"
trap '[ "$(cat "$FM_TEST_RAW_EXECUTION_LOG")" != bar ] || touch "$FM_TEST_RAW_SHELL_EXIT"' EXIT
SH
  export FM_TEST_RAW_SHELL_STARTED="$CASE_DIR/shell-started"
  export FM_TEST_PANE_BASH_ENV="$CASE_DIR/pane-env"
  export FM_TEST_RAW_SHELL_EXIT="$CASE_DIR/shell-exited"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "FOO=bar command -- $RAW_DIRECT_PRINTENV FOO")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_EXECUTION_LOG FM_TEST_PANE_BASH_ENV FM_TEST_RAW_SHELL_EXIT FM_TEST_RAW_SHELL_STARTED
  assert_present "$CASE_DIR/shell-started" "raw launch did not execute the instrumented shell"
  assert_absent "$CASE_DIR/shell-exited" "raw launch retained a Bash parent instead of replacing it"
  expect_code 0 "$status" "raw direct non-OMP launch should preserve a plain assignment"
  [ "$(cat "$CASE_DIR/raw-execution.log")" = bar ] \
    || fail "raw direct non-OMP launch did not pass its assignment to the executable: $(cat "$CASE_DIR/raw-execution.log")"
  pass "raw direct non-OMP launches preserve plain assignments"
}

test_raw_non_omp_command_p_launches_its_direct_target() {
  local rec id out status
  id=$(profile_id profile-raw-command-p-z15g)
  rec=$(make_spawn_case profile-raw-command-p claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "command -p -- $RAW_DIRECT_PRINTF command-p-ok")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "raw command -p launch should preserve its direct non-OMP target"
  assert_contains "$(cat "$CASE_DIR/raw-execution.log")" command-p-ok \
    "raw command -p launch did not execute its direct target"
  pass "raw command -p launches its direct non-OMP target"
}

test_raw_non_omp_command_p_launches_an_absolute_target() {
  local rec id out status raw
  id=$(profile_id profile-raw-command-p-absolute-z15i)
  rec=$(make_spawn_case profile-raw-command-p-absolute claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  raw="command -p -- $RAW_DIRECT_PRINTF absolute-target-ok"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$raw")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "raw command -p launch should preserve an absolute direct target"
  assert_contains "$(cat "$CASE_DIR/raw-execution.log")" absolute-target-ok \
    "raw command -p launch did not execute its absolute direct target"
  pass "raw command -p launches an absolute direct non-OMP target"
}

test_raw_non_omp_command_p_launches_a_relative_target() {
  local rec id out status
  id=$(profile_id profile-raw-command-p-relative-z15k)
  rec=$(make_spawn_case profile-raw-command-p-relative claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  ln -s "$RAW_DIRECT_PRINTF" "$PROJ_DIR/custom-agent"
  git -C "$PROJ_DIR" add custom-agent
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add raw relative executable'
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'command -p -- ./custom-agent relative-target-ok')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "raw command -p launch should preserve a relative direct target"
  assert_contains "$(cat "$CASE_DIR/raw-execution.log")" relative-target-ok \
    "raw command -p launch did not execute its relative direct target"
  pass "raw command -p launches a relative direct non-OMP target"
}

test_raw_command_path_symlinked_to_omp_refuses_before_raw_execution() {
  local rec id out status raw
  id=$(profile_id profile-raw-command-p-symlink-z15l)
  rec=$(make_spawn_case profile-raw-command-p-symlink claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  ln -s "$FAKEBIN_DIR/omp" "$PROJ_DIR/custom-agent"
  raw="command -p -- $PROJ_DIR/custom-agent --legacy"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$raw")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw command path symlinked to OMP must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "raw command path symlink refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "raw command path symlink executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "raw command path symlink typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "raw command path symlink created an endpoint"
  pass "raw command paths symlinked to OMP refuse before raw execution"
}

test_raw_bare_target_symlinked_to_omp_refuses_before_raw_execution() {
  local rec id out status
  id=$(profile_id profile-raw-bare-symlink-z15m)
  rec=$(make_spawn_case profile-raw-bare-symlink claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  ln -s omp "$FAKEBIN_DIR/custom-agent-link"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'custom-agent-link --legacy')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw bare target symlinked to OMP must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "raw bare target symlink refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "raw bare target symlink executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "raw bare target symlink typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "raw bare target symlink created an endpoint"
  pass "raw bare targets symlinked to OMP refuse before raw execution"
}

test_raw_bare_target_with_canonical_omp_identity_refuses_before_raw_execution() {
  local rec id out status
  id=$(profile_id profile-raw-bare-canonical-omp-z15n)
  rec=$(make_spawn_case profile-raw-bare-canonical-omp claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  mv "$FAKEBIN_DIR/omp" "$FAKEBIN_DIR/omp-v17"
  ln -s omp-v17 "$FAKEBIN_DIR/omp"
  ln -s omp-v17 "$FAKEBIN_DIR/custom-agent-link"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'custom-agent-link --legacy')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw bare target matching canonical OMP identity must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "canonical OMP identity refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "canonical OMP identity executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "canonical OMP identity typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "canonical OMP identity created an endpoint"
  pass "raw bare targets matching canonical OMP identity refuse before raw execution"
}

test_raw_bare_target_with_effective_path_omp_identity_refuses_before_raw_execution() {
  local rec id out status raw_path
  id=$(profile_id profile-raw-bare-effective-path-omp-z15p)
  rec=$(make_spawn_case profile-raw-bare-effective-path-omp claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  raw_path="$CASE_DIR/raw-path"
  mkdir -p "$raw_path"
  cp "$FAKEBIN_DIR/omp" "$raw_path/omp"
  ln -s omp "$raw_path/custom-agent-link"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "PATH=$raw_path custom-agent-link --legacy")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw target matching OMP only in its effective PATH must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "effective PATH OMP identity refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "effective PATH OMP identity executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "effective PATH OMP identity typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "effective PATH OMP identity created an endpoint"
  pass "raw targets matching OMP in their effective PATH refuse before raw execution"
}

test_raw_bare_target_hardlinked_to_omp_refuses_before_raw_execution() {
  local rec id out status
  id=$(profile_id profile-raw-bare-hardlink-omp-z15q)
  rec=$(make_spawn_case profile-raw-bare-hardlink-omp claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  ln "$FAKEBIN_DIR/omp" "$FAKEBIN_DIR/custom-agent-hardlink"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'custom-agent-hardlink --legacy')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw target hardlinked to OMP must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "hardlinked OMP identity refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "hardlinked OMP identity executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "hardlinked OMP identity typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "hardlinked OMP identity created an endpoint"
  pass "raw targets hardlinked to OMP refuse before raw execution"
}

test_raw_dynamic_loader_wrapper_refuses_before_raw_execution() {
  local rec id out status loader
  id=$(profile_id profile-raw-loader-wrapper-z15r)
  rec=$(make_spawn_case profile-raw-loader-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  loader="$FAKEBIN_DIR/ld-linux-test.so"
  cat > "$loader" <<'SH'
#!/usr/bin/env bash
exec "$@"
SH
  chmod +x "$loader"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$loader $FAKEBIN_DIR/omp --legacy")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw dynamic loader wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "dynamic loader wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "dynamic loader wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "dynamic loader wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "dynamic loader wrapper created an endpoint"
  pass "raw dynamic loader wrappers refuse before raw execution"
}

test_raw_busybox_wrapper_refuses_before_raw_execution() {
  local rec id out status busybox
  id=$(profile_id profile-raw-busybox-wrapper-z15s)
  rec=$(make_spawn_case profile-raw-busybox-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  busybox="$FAKEBIN_DIR/busybox"
  cat > "$busybox" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  sh) shift; [ "${1:-}" = -c ] && shift; exec bash -c "$1" ;;
esac
exit 1
SH
  chmod +x "$busybox"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'busybox sh -c omp')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw BusyBox wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "BusyBox wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "BusyBox wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "BusyBox wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "BusyBox wrapper created an endpoint"
  pass "raw BusyBox wrappers refuse before raw execution"
}

test_raw_hardlinked_wrapper_refuses_before_raw_execution() {
  local rec id out status wrapper
  id=$(profile_id profile-raw-hardlinked-wrapper-z15t)
  rec=$(make_spawn_case profile-raw-hardlinked-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  cat > "$FAKEBIN_DIR/env" <<'SH'
#!/usr/bin/env bash
exec "$@"
SH
  chmod +x "$FAKEBIN_DIR/env"
  wrapper="$FAKEBIN_DIR/custom-wrapper"
  ln "$FAKEBIN_DIR/env" "$wrapper"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$wrapper omp --legacy")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw wrapper hardlinked to env must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "hardlinked wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "hardlinked wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "hardlinked wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "hardlinked wrapper created an endpoint"
  pass "raw wrappers hardlinked to known dispatchers refuse before raw execution"
}

test_raw_git_wrapper_refuses_before_raw_execution() {
  local rec id out status git
  id=$(profile_id profile-raw-git-wrapper-z15u)
  rec=$(make_spawn_case profile-raw-git-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  git="$FAKEBIN_DIR/git"
  cat > "$git" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in raw) exec omp ;; esac
exit 1
SH
  chmod +x "$git"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'git raw')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw Git wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "Git wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "Git wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "Git wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "Git wrapper created an endpoint"
  pass "raw Git wrappers refuse before raw execution"
}

test_raw_tar_wrapper_refuses_before_raw_execution() {
  local rec id out status tar
  id=$(profile_id profile-raw-tar-wrapper-z15v)
  rec=$(make_spawn_case profile-raw-tar-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  tar="$FAKEBIN_DIR/tar"
  cat > "$tar" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  [ "$arg" = --checkpoint-action=exec=omp ] && exec omp
done
exit 1
SH
  chmod +x "$tar"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'tar -cf /dev/null --checkpoint=1 --checkpoint-action=exec=omp /dev/null')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw tar wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "tar wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "tar wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "tar wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "tar wrapper created an endpoint"
  pass "raw tar wrappers refuse before raw execution"
}

test_raw_sed_wrapper_refuses_before_raw_execution() {
  local rec id out status sed
  id=$(profile_id profile-raw-sed-wrapper-z15w)
  rec=$(make_spawn_case profile-raw-sed-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  sed="$FAKEBIN_DIR/sed"
  cat > "$sed" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  [ "$arg" = eomp ] && exec omp
done
exit 1
SH
  chmod +x "$sed"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'sed -e eomp /dev/null')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw sed wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "sed wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "sed wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "sed wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "sed wrapper created an endpoint"
  pass "raw sed wrappers refuse before raw execution"
}

test_raw_man_wrapper_refuses_before_raw_execution() {
  local rec id out status man
  id=$(profile_id profile-raw-man-wrapper-z15x)
  rec=$(make_spawn_case profile-raw-man-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  man="$FAKEBIN_DIR/man"
  cat > "$man" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -P ] && [ "${2:-}" = omp ]; then exec omp; fi
exit 1
SH
  chmod +x "$man"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'man -P omp bash')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw man wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "man wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "man wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "man wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "man wrapper created an endpoint"
  pass "raw man wrappers refuse before raw execution"
}

test_raw_terminal_multiplexer_wrapper_refuses_before_raw_execution() {
  local rec id out status screen
  id=$(profile_id profile-raw-screen-wrapper-z15y)
  rec=$(make_spawn_case profile-raw-screen-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  screen="$FAKEBIN_DIR/screen"
  cat > "$screen" <<'SH'
#!/usr/bin/env bash
exec omp "$@"
SH
  chmod +x "$screen"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" 'screen omp --legacy')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw terminal multiplexer must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "terminal multiplexer refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "terminal multiplexer executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "terminal multiplexer typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "terminal multiplexer created an endpoint"
  pass "raw terminal multiplexers refuse before raw execution"
}

test_raw_command_p_effective_path_wrapper_refuses_before_raw_execution() {
  local rec id out status custom_path wrapper raw
  id=$(profile_id profile-raw-command-p-effective-path-z15z)
  rec=$(make_spawn_case profile-raw-command-p-effective-path claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  custom_path="$CASE_DIR/custom-path"
  mkdir -p "$custom_path"
  cat > "$custom_path/env" <<'SH'
#!/usr/bin/env bash
exec "$@"
SH
  chmod +x "$custom_path/env"
  wrapper="$custom_path/custom-wrapper"
  ln "$custom_path/env" "$wrapper"
  cp "$FAKEBIN_DIR/omp" "$custom_path/omp"
  raw="PATH=$custom_path command -p -- $wrapper omp --legacy"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$raw")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw command -p wrapper under its child PATH must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "command -p child-PATH wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "command -p child-PATH wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "command -p child-PATH wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "command -p child-PATH wrapper created an endpoint"
  pass "raw command -p validates wrappers under its child PATH"
}

test_raw_shebang_wrapper_refuses_before_raw_execution() {
  local rec id out status
  id=$(profile_id profile-raw-shebang-wrapper-z16a)
  rec=$(make_spawn_case profile-raw-shebang-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  cat > "$PROJ_DIR/custom-agent" <<'SH'
#!/usr/bin/env omp
SH
  chmod +x "$PROJ_DIR/custom-agent"
  git -C "$PROJ_DIR" add custom-agent
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add raw shebang wrapper'
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" './custom-agent --legacy')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw shebang wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "shebang wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "shebang wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "shebang wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "shebang wrapper created an endpoint"
  pass "raw shebang wrappers refuse before raw execution"
}

test_raw_native_non_omp_target_preserves_raw_compatibility() {
  local rec id out status target
  id=$(profile_id profile-raw-untrusted-native-z16b)
  rec=$(make_spawn_case profile-raw-untrusted-native claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  target="$PROJ_DIR/custom-agent"
  cp "$RAW_DIRECT_TRUE" "$target"
  printf '\0' >> "$target"
  chmod +x "$target"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$target native-target-ok")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH
  expect_code 0 "$status" "raw native non-OMP target should preserve raw compatibility"
  assert_contains "$out" "spawned $id harness=custom-agent" \
    "raw native non-OMP target lost its executable identity"
  assert_contains "$(cat "$LAUNCH_LOG")" "$target native-target-ok" \
    "raw native non-OMP target was not submitted"
  pass "raw native non-OMP targets preserve raw compatibility"
}

test_raw_absolute_wrapper_refuses_before_raw_execution() {
  local rec id out status
  id=$(profile_id profile-raw-absolute-wrapper-z15o)
  rec=$(make_spawn_case profile-raw-absolute-wrapper claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" '/usr/bin/env omp --legacy')
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED
  expect_code 1 "$status" "raw absolute wrapper must refuse before launch"
  assert_contains "$out" "raw launch command could invoke omp" \
    "raw absolute wrapper refusal did not name its verified-harness boundary"
  assert_absent "$CASE_DIR/raw-omp-executed" "raw absolute wrapper executed the harmless fake OMP"
  [ ! -s "$LAUNCH_LOG" ] || fail "raw absolute wrapper typed a launch command"
  [ ! -s "$CASE_DIR/endpoint.log" ] || fail "raw absolute wrapper created an endpoint"
  pass "raw absolute wrappers refuse before raw execution"
}

test_raw_non_omp_command_p_bypasses_pane_command_function() {
  local rec id out status pane_env
  id=$(profile_id profile-raw-command-p-function-z15j)
  rec=$(make_spawn_case profile-raw-command-p-function claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  pane_env="$CASE_DIR/pane-env"
  cat > "$pane_env" <<'SH'
command() { omp "$@"; }
SH
  export FM_TEST_PANE_BASH_ENV="$pane_env"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_OMP_EXECUTED="$CASE_DIR/raw-omp-executed"
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "command -p -- $RAW_DIRECT_PRINTF command-safe")
  status=$?
  unset FM_TEST_PANE_BASH_ENV FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_OMP_EXECUTED FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "raw command -p launch should bypass a pane command function"
  assert_absent "$CASE_DIR/raw-omp-executed" "pane command function executed the harmless fake OMP"
  assert_contains "$(cat "$CASE_DIR/raw-execution.log")" command-safe \
    "raw command -p launch did not execute its resolved direct target"
  pass "raw command -p bypasses pane command functions"
}

test_raw_non_omp_command_p_preserves_path_assignment() {
  local rec id out status raw
  id=$(profile_id profile-raw-command-p-path-z15h)
  rec=$(make_spawn_case profile-raw-command-p-path claude "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  raw="PATH=/custom command -p -- $RAW_DIRECT_PRINTENV PATH"
  export FM_TEST_EXECUTE_RAW_LAUNCH=1
  export FM_TEST_RAW_EXECUTION_LOG="$CASE_DIR/raw-execution.log"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id" "$PROJ_DIR" "$raw")
  status=$?
  unset FM_TEST_EXECUTE_RAW_LAUNCH FM_TEST_RAW_EXECUTION_LOG
  expect_code 0 "$status" "raw command -p launch should preserve its PATH assignment"
  [ "$(cat "$CASE_DIR/raw-execution.log")" = /custom ] \
    || fail "raw command -p launch did not preserve its child PATH: $(cat "$CASE_DIR/raw-execution.log")"
  pass "raw command -p preserves a plain PATH assignment"
}

test_claude_threads_model_and_effort() {
  local rec id out status launch
  id=$(profile_id profile-claude-z2)
  rec=$(make_spawn_case profile-claude claude "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model sonnet --effort high)
  status=$?
  expect_code 0 "$status" "claude spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" claude sonnet high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec claude --dangerously-skip-permissions --model 'sonnet' --effort 'high'" \
    "claude launch did not thread model and effort flags"
  pass "claude receives --model and --effort profile flags"
}

test_codex_threads_model_and_effort() {
  local rec id out status launch
  id=$(profile_id profile-codex-z3)
  rec=$(make_spawn_case profile-codex codex "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "codex spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec codex --model 'gpt-5' -c 'model_reasoning_effort=\"high\"' --dangerously-bypass-approvals-and-sandbox" \
    "codex launch did not thread model and reasoning effort config"
  pass "codex receives --model and model_reasoning_effort profile flags"
}

test_codex_omits_invalid_max_effort() {
  local rec id out status launch
  id=$(profile_id profile-codex-max-z4)
  rec=$(make_spawn_case profile-codex-max codex "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model gpt-5 --effort max)
  status=$?
  expect_code 0 "$status" "codex spawn with unsupported max effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex gpt-5 max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec codex --model 'gpt-5' --dangerously-bypass-approvals-and-sandbox" \
    "codex launch did not preserve the model flag when max effort was omitted"
  assert_not_contains "$launch" "model_reasoning_effort" "codex launch must omit unsupported max reasoning effort"
  pass "codex omits unsupported max effort instead of passing a bad config value"
}

test_grok_threads_model_and_reasoning_effort() {
  local rec id out status launch
  id=$(profile_id profile-grok-z5)
  rec=$(make_spawn_case profile-grok grok "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model grok-4 --effort high)
  status=$?
  expect_code 0 "$status" "grok spawn with profile flags should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" grok grok-4 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec grok --always-approve --model 'grok-4' --reasoning-effort 'high'" \
    "grok launch did not thread model and reasoning-effort flags"
  assert_not_contains "$launch" "--effort" "grok launch must use --reasoning-effort, not --effort"
  pass "grok receives --model and --reasoning-effort profile flags"
}

test_grok_omits_invalid_max_reasoning_effort() {
  local rec id out status launch
  id=$(profile_id profile-grok-max-z6)
  rec=$(make_spawn_case profile-grok-max grok "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model grok-4 --effort max)
  status=$?
  expect_code 0 "$status" "grok spawn with unsupported max reasoning effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" grok grok-4 max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec grok --always-approve --model 'grok-4' \"\$('${ROOT}/bin/fm-operational-input.sh' encode launch-brief < " \
    "grok launch did not preserve the model flag and typed brief when max effort was omitted"
  assert_not_contains "$launch" "--reasoning-effort" "grok launch must omit unsupported max reasoning effort"
  assert_not_contains "$launch" "--effort" "grok launch must not fall back to --effort for reasoning effort"
  pass "grok omits unsupported max reasoning effort"
}

test_grok_omits_invalid_xhigh_reasoning_effort() {
  local rec id out status launch
  id=$(profile_id profile-grok-xhigh-z6b)
  rec=$(make_spawn_case profile-grok-xhigh grok "$id")
  read_case_record "$rec"

  # grok 0.2.99 rejects xhigh (accepted set is only low|medium|high).
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model grok-4 --effort xhigh)
  status=$?
  expect_code 0 "$status" "grok spawn with unsupported xhigh reasoning effort should omit the effort flag"
  assert_meta_profile "$HOME_DIR/state/$id.meta" grok grok-4 xhigh
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec grok --always-approve --model 'grok-4' \"\$('${ROOT}/bin/fm-operational-input.sh' encode launch-brief < " \
    "grok launch did not preserve the model flag and typed brief when xhigh effort was omitted"
  assert_not_contains "$launch" "--reasoning-effort" "grok launch must omit unsupported xhigh reasoning effort"
  assert_not_contains "$launch" "--effort" "grok launch must not fall back to --effort for reasoning effort"
  pass "grok omits unsupported xhigh reasoning effort"
}

test_opencode_threads_model_and_ignores_effort_axis() {
  local rec id out status launch
  id=$(profile_id profile-opencode-z7)
  rec=$(make_spawn_case profile-opencode opencode "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --model anthropic/claude-sonnet-4-5 --effort high)
  status=$?
  expect_code 0 "$status" "opencode spawn with model and ignored effort should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" opencode anthropic/claude-sonnet-4-5 high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec opencode --model 'anthropic/claude-sonnet-4-5' --prompt" \
    "opencode launch did not thread model"
  assert_not_contains "$launch" "--effort" "opencode launch must not pass unsupported --effort"
  assert_not_contains "$launch" "--variant" "opencode launch must not pass run-only --variant"
  assert_not_contains "$launch" "--thinking" "opencode launch must not pass pi thinking flag"
  pass "opencode receives --model and omits the unsupported effort axis"
}

test_pi_threads_model_and_max_effort() {
  local rec id out status launch
  id=$(profile_id profile-pi-z8)
  rec=$(make_spawn_case profile-pi pi "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort max)
  status=$?
  expect_code 0 "$status" "pi spawn with max effort should succeed"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi openai-codex/gpt-5.6-luna max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "FM_PI_HARNESS=pi exec pi --model 'openai-codex/gpt-5.6-luna' --thinking 'max' -e" \
    "pi launch did not thread the requested model and max thinking level"
  assert_not_contains "$launch" "FM_FIRSTMATE_PI_LAUNCH_BRIEF=" \
    "pi launch still exports the removed Calm input-reroute binding"
  assert_contains "$launch" "fm-operational-input.sh' encode launch-brief" \
    "pi launch lost the canonical typed launch-brief envelope"
  pass "pi receives --model and --thinking max profile flags"
}

test_pi_signed_threads_shared_pi_profile_and_preserves_identity() {
  local rec id out status launch
  id=$(profile_id profile-pi-signed-z8b)
  rec=$(make_spawn_case profile-pi-signed pi-signed "$id")
  read_case_record "$rec"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort max)
  status=$?
  expect_code 0 "$status" "pi-signed spawn with max effort should succeed"
  assert_contains "$out" "spawned $id harness=pi-signed" "pi-signed spawn did not preserve its visible identity"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi-signed openai-codex/gpt-5.6-luna max
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "FM_PI_HARNESS=pi-signed exec pi-signed --model 'openai-codex/gpt-5.6-luna' --thinking 'max' -e" \
    "pi-signed launch did not share Pi's model, thinking, and extension semantics"
  assert_contains "$launch" "fm-operational-input.sh' encode launch-brief" \
    "pi-signed launch lost the canonical typed launch-brief envelope"
  assert_present "$HOME_DIR/state/$id.pi-ext.ts" "pi-signed launch did not install Pi's turn-end extension"
  assert_present "$HOME_DIR/state/$id.busy-gen" "pi-signed spawn did not arm the busy-state contract"
  assert_contains "$(cat "$HOME_DIR/state/$id.busy-state")" "state=busy source=fm-spawn" \
    "pi-signed spawn did not seed the busy-state record from the launch brief"
  local ext gen
  ext=$(cat "$HOME_DIR/state/$id.pi-ext.ts")
  gen=$(cat "$HOME_DIR/state/$id.busy-gen")
  assert_contains "$ext" 'pi.on("agent_start"' "pi extension lost the semantic agent_start busy edge"
  assert_contains "$ext" 'pi.on("agent_settled"' "pi extension lost the semantic agent_settled idle edge"
  assert_contains "$ext" 'ctx.isIdle()' "pi extension no longer confirms idle with ctx.isIdle()"
  assert_contains "$ext" "\"--gen\", \"$gen\"" "pi extension does not carry the armed incarnation gen"
  assert_contains "$ext" '"--source", "pi-ext"' "pi extension does not attribute its semantic source"
  assert_contains "$ext" 'pi.on("turn_end"' "pi extension lost the turn-end notification touch"
  pass "pi-signed shares Pi launch semantics while preserving its configured and recorded identity"
}

test_pi_signed_missing_binary_refuses_before_endpoint_or_metadata() {
  local rec id out status
  id=$(profile_id profile-pi-signed-missing-z8c)
  rec=$(make_spawn_case profile-pi-signed-missing pi-signed "$id")
  read_case_record "$rec"
  rm -f "$FAKEBIN_DIR/pi-signed"
  : > "$LAUNCH_LOG"

  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" PATH="$FAKEBIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  expect_code 1 "$status" "a missing pi-signed executable should refuse the spawn"
  assert_contains "$out" "pi-signed executable not found on PATH" \
    "missing pi-signed refusal did not name the actionable requirement"
  assert_absent "$HOME_DIR/state/$id.meta" "missing pi-signed refusal wrote task metadata"
  [ ! -s "$LAUNCH_LOG" ] || fail "missing pi-signed refusal typed a launch command"
  pass "pi-signed refuses safely and actionably when the selected executable is unavailable"
}

test_omp_threads_exact_identity_model_and_every_thinking_level() {
  local effort rec id out status launch expected_bin expected_bun
  for effort in low medium high xhigh max; do
    id=$(profile_id "profile-omp-${effort}-z8o")
    rec=$(make_spawn_case "profile-omp-$effort" omp "$id")
    read_case_record "$rec"
    export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"

    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --model openai-codex/gpt-5.6-luna --effort "$effort")
    status=$?
    expect_code 0 "$status" "OMP spawn with $effort thinking should succeed"
    assert_contains "$out" "spawned $id harness=omp kind=ship" "OMP spawn did not preserve exact identity"
    assert_meta_profile "$HOME_DIR/state/$id.meta" omp openai-codex/gpt-5.6-luna "$effort"
    launch=$(cat "$LAUNCH_LOG")
    expected_bin=$(cd "$FAKEBIN_DIR" && pwd -P)/omp
    expected_bun=$(cd "$FAKEBIN_DIR" && pwd -P)/bun
    assert_contains "$launch" "FM_OMP_BUN=" "OMP launch omitted its canonical Bun runtime identity"
    assert_contains "$launch" "$expected_bun" "OMP launch omitted its canonical Bun runtime path"
    assert_contains "$launch" "$expected_bin" "OMP launch omitted its canonical entrypoint path"
    assert_contains "$launch" "/bin/bash '" "OMP launch did not stage its Bash-owned script invocation"
    # shellcheck disable=SC2016 # The literal expansion must never reach the pane shell.
    assert_not_contains "$launch" '${PATH:+' "OMP launch exposed POSIX parameter expansion to the pane shell"
    assert_contains "$launch" "$expected_bin" \
      "OMP launch did not execute the canonical entrypoint with unattended mode, model, thinking, and extension"
    assert_grep "omp_bun=$expected_bun" "$HOME_DIR/state/$id.meta" \
      "OMP launch metadata did not bind the same Bun executable used by the literal pane command"
    assert_not_contains "$launch" "--prewalk" "ordinary OMP launch must not enable Prewalk without explicit opt-in"
    assert_no_grep '^prewalk_into=' "$HOME_DIR/state/$id.meta" \
      "ordinary OMP metadata must not add a prewalk target"
    [ "$(grep -Fo "encode launch-brief" "$LAUNCH_LOG" | wc -l | tr -d ' ')" = 1 ] \
      || fail "OMP launch did not deliver exactly one positional launch brief"
    assert_present "$HOME_DIR/state/$id.omp-ext.ts" "OMP launch did not create the external turn extension"
    unset FM_TEST_OMP_ACK
  done
  pass "OMP invokes its canonical entrypoint directly and records its runtime identity"
}

test_omp_threads_account_lane_model() {
  local rec id out status launch
  # A resolved account-lane profile names an OMP provider id per account, so the
  # model is a slash-qualified spec whose provider carries digits and dashes.
  id=$(profile_id profile-omp-lane-z8l)
  rec=$(make_spawn_case profile-omp-lane omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model opencode-go-dnth/deepseek-v4.1-flash --effort high)
  status=$?
  expect_code 0 "$status" "OMP spawn on an account-lane model should succeed"
  assert_contains "$out" "spawned $id harness=omp kind=ship" "lane-model spawn did not preserve exact identity"
  assert_meta_profile "$HOME_DIR/state/$id.meta" omp opencode-go-dnth/deepseek-v4.1-flash high
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--model 'opencode-go-dnth/deepseek-v4.1-flash'" \
    "OMP launch did not thread the account-lane model"
  assert_contains "$launch" "--thinking 'high'" "OMP launch did not thread the lane profile effort"
  unset FM_TEST_OMP_ACK
  pass "OMP launches a worker on a resolved account-lane model"
}

test_omp_broker_env_uses_mode_600_file_without_exposing_bearer() {
  local rec id out status launch token_file
  id=$(profile_id profile-omp-broker-z8ob)
  rec=$(make_spawn_case profile-omp-broker omp "$id")
  read_case_record "$rec"
  token_file="$CASE_DIR/omp-auth-broker.token"
  printf '%s' 'dummy_broker_token_123' > "$token_file"
  chmod 600 "$token_file"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  export FM_TEST_OMP_AUTH_BROKER_URL=http://127.0.0.1:8765
  export FM_TEST_OMP_AUTH_BROKER_TOKEN_FILE="$token_file"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort high)
  status=$?
  expect_code 0 "$status" "OMP spawn with a mode-600 broker token file should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "OMP_AUTH_BROKER_URL=" "OMP launch did not receive the pod-loopback broker URL"
  assert_contains "$launch" "http://127.0.0.1:8765" "OMP launch did not retain the broker URL"
  assert_contains "$launch" "\$(cat" "OMP launch did not defer bearer-file expansion to its Bash-owned command wrapper"
  assert_contains "$launch" "FM_OMP_AUTH_BROKER_TOKEN_FILE=" "OMP launch did not retain the safe bearer-file path for descendant OMP crews"
  assert_contains "$launch" "$token_file" "OMP launch did not retain the safe bearer-file path"
  assert_not_contains "$launch" 'dummy_broker_token_123' \
    "OMP bearer bytes leaked into the literal backend launch command"

  id=$(profile_id profile-omp-broker-mode-z8obm)
  mkdir -p "$HOME_DIR/data/$id"
  printf 'brief for %s\n' "$id" > "$HOME_DIR/data/$id/brief.md"
  chmod 644 "$token_file"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort high)
  status=$?
  expect_code 1 "$status" "OMP spawn must refuse a broker token file broader than mode 0600"
  assert_contains "$out" 'OMP auth-broker token file must have mode 0600' \
    "unsafe OMP broker token refusal did not name the required mode"
  assert_not_contains "$(cat "$LAUNCH_LOG")" "/bin/bash '/tmp/fm-" "unsafe OMP broker token mode typed a backend launch command"

  unset FM_TEST_OMP_ACK FM_TEST_OMP_AUTH_BROKER_URL FM_TEST_OMP_AUTH_BROKER_TOKEN_FILE
  pass "OMP broker launch env reads a mode-600 file inside the pane and never exposes bearer bytes"
}

test_secondmate_descendant_omp_inherits_complete_broker_pair() {
  local rec id child sm out status launch token_file tasktmp
  id=$(profile_id profile-codex-secondmate-broker-z8obs)
  child=$(profile_id profile-omp-descendant-broker-z8obd)
  rec=$(make_spawn_case profile-secondmate-descendant-broker codex "$id")
  read_case_record "$rec"
  printf '%s\n' codex > "$HOME_DIR/config/secondmate-harness"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  mkdir -p "$sm/config" "$sm/data/$child" "$sm/projects" "$sm/state"
  printf 'brief for %s\n' "$child" > "$sm/data/$child/brief.md"
  printf 'off\n' > "$sm/config/herdr-presentation-spaces"
  touch "$sm/state/.last-watcher-beat"
  token_file="$CASE_DIR/omp-auth-broker.token"
  printf '%s' 'dummy_descendant_broker_token_456' > "$token_file"
  chmod 600 "$token_file"
  export FM_TEST_OMP_AUTH_BROKER_URL=http://127.0.0.1:8765
  export FM_TEST_OMP_AUTH_BROKER_TOKEN_FILE="$token_file"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "Codex secondmate spawn with the safe broker pair should succeed"
  launch=$(tail -n 1 "$LAUNCH_LOG")
  assert_contains "$launch" "FM_OMP_AUTH_BROKER_URL='http://127.0.0.1:8765'" \
    "non-OMP secondmate did not inherit the broker URL"
  assert_contains "$launch" "FM_OMP_AUTH_BROKER_TOKEN_FILE='$token_file'" \
    "non-OMP secondmate did not inherit the broker token-file path"
  assert_not_contains "$launch" 'dummy_descendant_broker_token_456' \
    "secondmate launch exposed broker bearer bytes"

  FM_FAKE_DESCENDANT_SPAWN="$SPAWN" FM_FAKE_DESCENDANT_ID="$child" \
    FM_FAKE_DESCENDANT_PROJECT="$PROJ_DIR" FM_SPAWN_NO_GUARD=1 \
    FM_FAKE_PANE_PATH="$WT_DIR" TMUX='fake,1,0' FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_ENDPOINT_LOG="$CASE_DIR/endpoint.log" FM_FAKE_TREEHOUSE_LOG="$CASE_DIR/treehouse.log" \
    FM_FAKE_OMP_ACK="$sm/state/$child.omp-started" FM_FAKE_OMP_NO_PREWALK=1 \
    HOME="$HOME" PATH="$FAKEBIN_DIR:$PATH" bash -c "$launch" >/dev/null
  status=$?
  expect_code 0 "$status" "secondmate should launch its OMP descendant with broker auth"
  launch=$(tail -n 1 "$LAUNCH_LOG")
  assert_contains "$launch" "OMP_AUTH_BROKER_URL=" "descendant OMP launch did not receive the broker client URL"
  assert_contains "$launch" "http://127.0.0.1:8765" "descendant OMP launch did not retain the broker URL"
  assert_contains "$launch" "\$(cat" "descendant OMP launch did not defer bearer expansion to its Bash-owned command wrapper"
  assert_contains "$launch" "FM_OMP_AUTH_BROKER_TOKEN_FILE=" "descendant OMP launch did not retain the broker token-file identity"
  assert_contains "$launch" "$token_file" "descendant OMP launch did not retain the broker token-file path"
  assert_not_contains "$launch" 'dummy_descendant_broker_token_456' \
    "descendant OMP launch exposed broker bearer bytes"

  tasktmp=$(sed -n 's/^tasktmp=//p' "$sm/state/$child.meta")
  case "$tasktmp" in /tmp/fm-profile-*) rm -rf "$tasktmp" ;; esac
  unset FM_TEST_OMP_AUTH_BROKER_URL FM_TEST_OMP_AUTH_BROKER_TOKEN_FILE
  pass "secondmate-launched OMP descendants inherit the complete broker pair without bearer exposure"
}

test_omp_prewalk_threads_native_target_and_metadata() {
  local rec id out status launch target
  id=$(profile_id profile-omp-prewalk-z8op)
  rec=$(make_spawn_case profile-omp-prewalk omp "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  target=openai-codex/gpt-5.6-luna:xhigh

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --harness omp --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 0 "$status" "OMP spawn with a valid native Prewalk target should succeed"
  assert_contains "$out" "spawned $id harness=omp kind=ship" \
    "OMP Prewalk spawn did not preserve exact OMP identity"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--prewalk" "OMP launch did not enable native Prewalk"
  assert_contains "$launch" "$target" "OMP launch did not retain the exact native Prewalk target"
  assert_grep "prewalk_into=$target" "$HOME_DIR/state/$id.meta" \
    "OMP Prewalk metadata did not record the exact effort-qualified target"
  unset FM_TEST_OMP_ACK
  pass "OMP profiles opt into native Prewalk with an effort-qualified target"
}

# The fork's resolver selects on quota and peak-pricing evidence and can pick an
# OMP Prewalk target; the Prewalk target is a bound launch axis and the chosen
# evidence must reach the task record unchanged.
test_recorded_dispatch_selection_carries_prewalk_and_quota_evidence() {
  local rec id out status launch target selection
  id=$(profile_id profile-selected-fork-z8or)
  rec=$(make_spawn_case profile-selected-fork omp "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  target=openai-codex/gpt-5.6-luna:xhigh
  selection='{"profile":{"harness":"omp","model":"openai-codex/gpt-5.6-luna","effort":"xhigh","prewalk_into":"openai-codex/gpt-5.6-luna:xhigh","provider":"google","peak_pricing":{"multiplier":2,"windows":[{"weekdays":["mon","tue","wed","thu","fri"],"start":"01:00","end":"04:00"}]}},"provider":"google","bounds":[{"scope":"all_models","status":"known","pct":72,"runway":"through_reset","spendPriority":0.3}],"scope":"all_models","pct":72,"spendPriority":0.3,"weight":2.6997176151520064,"adjustment":"offpeak=x2","runway":"through_reset","eligible":true,"reason":"ok"}'
  record_dispatch "$HOME_DIR" "$id" clear omp openai-codex/gpt-5.6-luna xhigh "$target" "$selection"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --harness omp --model openai-codex/gpt-5.6-luna --effort xhigh)
  status=$?
  expect_code 1 "$status" "dropping the recorded Prewalk target should be refused"
  assert_contains "$out" "--prewalk-into $target recorded in" "refusal did not name the recorded Prewalk target"
  assert_absent "$HOME_DIR/state/$id.meta" "a dropped Prewalk target should refuse before task publication"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --harness omp --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 0 "$status" "the recorded OMP selection with its Prewalk target should launch: $out"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--prewalk" "the selected launch did not enable native Prewalk"
  assert_contains "$launch" "$target" "the selected launch did not carry the recorded Prewalk target"
  assert_equals "$target" "$(sed -n 's/^prewalk_into=//p' "$HOME_DIR/state/$id.meta")" "task metadata did not record the Prewalk target"
  assert_equals "$(jq -c . <<<"$selection")" "$(sed -n 's/^dispatch_selection=//p' "$HOME_DIR/state/$id.meta")" \
    "the chosen quota and peak-pricing evidence did not reach task metadata unchanged"
  unset FM_TEST_OMP_ACK
  pass "a clear selection binds its Prewalk target and records its quota and peak evidence unchanged"
}

test_omp_unusable_prewalk_target_keeps_full_starting_model_trajectory() {
  local rec id out status launch target
  id=$(profile_id profile-omp-prewalk-invalid-z8oq)
  rec=$(make_spawn_case profile-omp-prewalk-invalid omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  target=openai-codex/not-listed:xhigh

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 0 "$status" "an unusable Prewalk target should keep the full starting-model launch"
  assert_contains "$out" "warning: OMP prewalk target '$target' will not be used" \
    "unusable OMP Prewalk target did not produce a clear warning"
  assert_contains "$out" "continuing the full trajectory on starting model 'openai-codex/gpt-5.6-luna' without prewalk" \
    "unusable OMP Prewalk target did not explain the safe full-trajectory fallback"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--model" "unusable Prewalk target did not preserve the frontier starting model"
  assert_contains "$launch" "--thinking" "unusable Prewalk target did not preserve the requested thinking level"
  assert_contains "$launch" "--no-prewalk" "unusable Prewalk target did not disable native Prewalk"
  assert_not_contains "$launch" "--prewalk --prewalk-into" \
    "unusable OMP target still enabled native Prewalk"
  assert_no_grep '^prewalk_into=' "$HOME_DIR/state/$id.meta" \
    "unusable OMP target was recorded as an enabled Prewalk target"
  unset FM_TEST_OMP_ACK
  pass "unusable OMP Prewalk targets warn and keep the full starting-model trajectory"
}

test_omp_prewalk_accepts_colon_selector_from_launch_worktree_catalog() {
  local rec id out status launch target
  id=$(profile_id profile-omp-prewalk-colon-z8ot)
  rec=$(make_spawn_case profile-omp-prewalk-colon omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  export FM_TEST_OMP_CATALOG_DIR="$WT_DIR"
  target=ollama/gemma3:12b

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 0 "$status" "a colon-bearing selector from the launch worktree catalog should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--prewalk" "OMP split a native colon-bearing selector as an effort suffix"
  assert_contains "$launch" "$target" "OMP launch lost a native colon-bearing selector"
  assert_grep "prewalk_into=$target" "$HOME_DIR/state/$id.meta" \
    "OMP did not record the worktree-scoped colon-bearing selector"
  unset FM_TEST_OMP_CATALOG_DIR FM_TEST_OMP_ACK
  pass "OMP validates native colon selectors in the launch worktree catalog"
}

test_omp_prewalk_fallback_omits_unsupported_disable_flag() {
  local rec id out status launch target
  id=$(profile_id profile-omp-prewalk-no-disable-z8ou)
  rec=$(make_spawn_case profile-omp-prewalk-no-disable omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  export FM_TEST_OMP_NO_PREWALK=0
  target=openai-codex/not-listed:xhigh

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 0 "$status" "fallback should not emit an unsupported native disable flag"
  assert_contains "$out" "model 'openai-codex/not-listed' is not listed by OMP" \
    "invalid target did not produce a clear fallback warning"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "--prewalk" \
    "fallback emitted a Prewalk flag that the selected OMP executable does not support"
  assert_no_grep '^prewalk_into=' "$HOME_DIR/state/$id.meta" \
    "unsupported native flags were recorded as an enabled Prewalk target"
  unset FM_TEST_OMP_NO_PREWALK FM_TEST_OMP_ACK
  pass "OMP fallback omits unsupported native disable flags"
}

test_omp_valid_prewalk_does_not_require_disable_flag() {
  local rec id out status launch target
  id=$(profile_id profile-omp-prewalk-enable-only-z8ov)
  rec=$(make_spawn_case profile-omp-prewalk-enable-only omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  export FM_TEST_OMP_NO_PREWALK=0
  export FM_TEST_OMP_PREWALK_ENABLED=true
  target=openai-codex/gpt-5.6-luna:xhigh

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 0 "$status" "valid native Prewalk should not require --no-prewalk support"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "--prewalk" "valid native Prewalk was suppressed because --no-prewalk was unavailable"
  assert_contains "$launch" "$target" "valid native Prewalk lost its target"
  unset FM_TEST_OMP_PREWALK_ENABLED FM_TEST_OMP_NO_PREWALK FM_TEST_OMP_ACK
  pass "valid OMP Prewalk does not require its disable flag"
}

test_omp_unsafe_fallback_refuses_before_endpoint() {
  local rec id out status endpoint_log treehouse_log target
  id=$(profile_id profile-omp-prewalk-unsafe-z8ow)
  rec=$(make_spawn_case profile-omp-prewalk-unsafe omp "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  treehouse_log="$CASE_DIR/treehouse.log"
  export FM_TEST_OMP_NO_PREWALK=0
  export FM_TEST_OMP_PREWALK_ENABLED=true
  export FM_TEST_OMP_CATALOG_DIR="$WT_DIR"
  target=openai-codex/gpt-5.6-luna:xhigh

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 1 "$status" "unsafe fallback should refuse before endpoint creation"
  assert_contains "$out" "use an OMP build with --no-prewalk or set prewalk.enabled=false" \
    "unsafe fallback refusal was not actionable"
  [ ! -s "$endpoint_log" ] || fail "unsafe fallback created an endpoint before refusing"
  assert_grep "get --lease --lease-holder fm-$id" "$treehouse_log" \
    "unsafe fallback did not validate from the authoritative leased worktree"
  assert_grep "$PROJ_DIR|return $WT_DIR" "$treehouse_log" \
    "unsafe fallback did not return its pre-endpoint worktree lease"
  unset FM_TEST_OMP_CATALOG_DIR FM_TEST_OMP_PREWALK_ENABLED FM_TEST_OMP_NO_PREWALK
  pass "unsafe OMP fallback refuses before endpoint creation"
}

test_omp_prewalk_live_runtime_refusal_preserves_lease() {
  local rec id out status treehouse_log target exclude
  id=$(profile_id profile-omp-prewalk-live-runtime-z8owb)
  rec=$(make_spawn_case profile-omp-prewalk-live-runtime omp "$id")
  read_case_record "$rec"
  treehouse_log="$CASE_DIR/treehouse.log"
  target=openai-codex/gpt-5.6-luna:xhigh
  exclude=$(git -C "$WT_DIR" rev-parse --git-path info/exclude)
  printf '/state/\n' >> "$exclude"
  mkdir -p "$WT_DIR/state"
  printf '%s\n' "$$" > "$WT_DIR/state/.lock"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  expect_code 1 "$status" "live OMP runtime ownership should refuse Prewalk reuse"
  assert_contains "$out" 'previous OMP session is still live' \
    "Prewalk reuse did not report the live prior occupant"
  assert_no_grep 'return' "$treehouse_log" \
    "Prewalk runtime refusal returned a lease with a live occupant"
  assert_present "$WT_DIR/state/.lock" "Prewalk runtime refusal removed the live occupant marker"
  pass "Prewalk preserves a lease when prior occupant liveness remains"
}

test_omp_prewalk_premetadata_failure_cleans_endpoint_and_lease() {
  local rec id out status endpoint_log treehouse_log target tasktmp
  id=$(profile_id profile-omp-prewalk-premeta-z8ox)
  rec=$(make_spawn_case profile-omp-prewalk-premeta omp "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  treehouse_log="$CASE_DIR/treehouse.log"
  target=openai-codex/gpt-5.6-luna:xhigh
  tasktmp="/tmp/fm-$id"
  export FM_TEST_MKDIR_FAIL_PATH="$tasktmp/gotmp"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  unset FM_TEST_MKDIR_FAIL_PATH
  expect_code 1 "$status" "a post-endpoint Prewalk setup failure should abort"
  assert_contains "$out" "injected mkdir failure for $tasktmp/gotmp" \
    "post-endpoint Prewalk setup did not reach the expected refusal"
  assert_grep 'kill-window' "$endpoint_log" \
    "post-endpoint Prewalk failure left its owned endpoint alive"
  assert_grep "$PROJ_DIR|return --force $WT_DIR" "$treehouse_log" \
    "post-endpoint Prewalk failure did not return its unchanged worktree lease"
  assert_absent "$HOME_DIR/state/$id.meta" \
    "post-endpoint Prewalk failure published durable metadata"
  assert_absent "$tasktmp" \
    "post-endpoint Prewalk failure left its rejected task temp root"
  pass "Prewalk setup failures clean their endpoint and worktree lease"
}

test_omp_prewalk_ambiguous_herdr_creation_preserves_lease() {
  local rec id out status endpoint_log treehouse_log target
  id=$(profile_id profile-omp-prewalk-herdr-partial-z8oy)
  rec=$(make_spawn_case profile-omp-prewalk-herdr-partial omp "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  treehouse_log="$CASE_DIR/treehouse.log"
  target=openai-codex/gpt-5.6-luna:xhigh
  export FM_TEST_HERDR_PARTIAL_CREATE=1

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --backend herdr --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  unset FM_TEST_HERDR_PARTIAL_CREATE
  expect_code 1 "$status" "ambiguous Herdr endpoint creation should abort"
  assert_contains "$out" "could not parse tab/pane id from herdr tab create output" \
    "ambiguous Herdr creation did not report its malformed ownership response"
  assert_contains "$out" "preserving its leased worktree because backend endpoint creation was ambiguous" \
    "ambiguous Herdr creation did not explain why its worktree lease was preserved"
  assert_grep 'tab create' "$endpoint_log" \
    "ambiguous Herdr fixture did not reach endpoint creation"
  assert_no_grep 'return' "$treehouse_log" \
    "ambiguous Herdr creation returned a worktree that may still have a live endpoint"
  assert_absent "$HOME_DIR/state/$id.meta" \
    "ambiguous Herdr creation published durable task metadata"
  pass "ambiguous Herdr creation preserves its Prewalk lease"
}

test_ordinary_herdr_partial_create_preserves_response_known_pane() {
  local rec id out status endpoint_log
  id=$(profile_id profile-ordinary-herdr-partial-z8oyb)
  rec=$(make_spawn_case profile-ordinary-herdr-partial claude "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  export FM_TEST_HERDR_PARTIAL_CREATE=pane-only

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --backend herdr)
  status=$?
  unset FM_TEST_HERDR_PARTIAL_CREATE
  expect_code 1 "$status" "ordinary Herdr partial creation should retain its prior failure"
  assert_contains "$out" "could not parse tab/pane id from herdr tab create output" \
    "ordinary Herdr partial creation did not report its malformed response"
  assert_no_grep 'pane close w1:p2' "$endpoint_log" \
    "ordinary Herdr partial creation transactionally removed its response-known pane"
  pass "ordinary Herdr partial creation preserves its response-known pane"
}

test_omp_prewalk_partial_create_cleans_response_known_pane() {
  local rec id out status endpoint_log treehouse_log target
  id=$(profile_id profile-prewalk-herdr-known-pane-z8oyc)
  rec=$(make_spawn_case profile-prewalk-herdr-known-pane omp "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  treehouse_log="$CASE_DIR/treehouse.log"
  target=openai-codex/gpt-5.6-luna:xhigh
  export FM_TEST_HERDR_PARTIAL_CREATE=pane-only

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --backend herdr --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  unset FM_TEST_HERDR_PARTIAL_CREATE
  expect_code 1 "$status" "Prewalk Herdr partial creation should abort after cleanup"
  assert_contains "$out" "could not parse tab/pane id from herdr tab create output" \
    "Prewalk Herdr partial creation did not report its malformed response"
  assert_grep 'pane close w1:p2' "$endpoint_log" \
    "Prewalk Herdr partial creation did not remove its response-known pane"
  assert_grep "$PROJ_DIR|return $WT_DIR" "$treehouse_log" \
    "Prewalk Herdr partial creation did not return its lease after confirmed endpoint cleanup"
  assert_absent "$HOME_DIR/state/$id.meta" \
    "Prewalk Herdr partial creation published durable metadata"
  pass "Prewalk Herdr partial creation cleans its response-known pane"
}

test_omp_prewalk_ambiguous_herdr_projection_preserves_lease() {
  local rec id out status endpoint_log treehouse_log target
  id=$(profile_id profile-omp-prewalk-herdr-projection-z8oz)
  rec=$(make_spawn_case profile-omp-prewalk-herdr-projection omp "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  treehouse_log="$CASE_DIR/treehouse.log"
  target=openai-codex/gpt-5.6-luna:xhigh
  printf 'on\n' > "$HOME_DIR/config/herdr-presentation-spaces"
  export FM_TEST_HERDR_PARTIAL_PROJECTION=1

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --backend herdr --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  unset FM_TEST_HERDR_PARTIAL_PROJECTION
  expect_code 1 "$status" "ambiguous Herdr projection creation should abort"
  assert_contains "$out" "workspace create returned incomplete IDs" \
    "ambiguous Herdr projection did not report its malformed ownership response"
  assert_contains "$out" "preserving its leased worktree because backend endpoint creation was ambiguous" \
    "ambiguous Herdr projection did not explain why its worktree lease was preserved"
  assert_grep 'workspace create' "$endpoint_log" \
    "ambiguous Herdr projection fixture did not reach endpoint creation"
  assert_no_grep 'return' "$treehouse_log" \
    "ambiguous Herdr projection returned a worktree that may still have a live endpoint"
  assert_absent "$HOME_DIR/state/$id.meta" \
    "ambiguous Herdr projection published durable task metadata"
  pass "ambiguous Herdr projection preserves its Prewalk lease"
}

write_ambiguous_reclaim_fixture() {
  local home=$1 id=$2 token=$3 workspace_label=$4 task_label=$5
  printf 'on\n' > "$home/config/herdr-presentation-spaces"
  {
    printf 'version=2\n'
    printf 'task_id=%s\n' "$id"
    printf 'projection_id=%s\n' "$token"
    printf 'home=%s\n' "$home"
    printf 'session=default\n'
    printf 'workspace_id=w2\n'
    printf 'tab_id=w2:t2\n'
    printf 'pane_id=w2:p2\n'
    printf 'parent_workspace_id=w1\n'
    printf 'parent_label=firstmate\n'
    printf 'workspace_label=%s\n' "$workspace_label"
    printf 'task_label=%s\n' "$task_label"
  } > "$home/state/$id.herdr-presentation"
  {
    printf 'window=default:w2:p2\n'
    printf 'harness=claude\n'
    printf 'backend=herdr\n'
    printf 'herdr_session=default\n'
    printf 'herdr_workspace_id=w2\n'
    printf 'herdr_tab_id=w2:t2\n'
    printf 'herdr_pane_id=w2:p2\n'
  } > "$home/state/$id.meta"
}

test_ordinary_herdr_ambiguous_reclaim_keeps_flat_fallback() {
  local rec id out status endpoint_log token workspace_label task_label
  id=$(profile_id profile-ordinary-herdr-reclaim-z8pa)
  rec=$(make_spawn_case profile-ordinary-herdr-reclaim claude "$id")
  read_case_record "$rec"
  endpoint_log="$CASE_DIR/endpoint.log"
  token=0123456789abcdefghijkl
  workspace_label="└ $id · p:$token"
  task_label="fm-$id"
  write_ambiguous_reclaim_fixture "$HOME_DIR" "$id" "$token" "$workspace_label" "$task_label"
  export FM_TEST_HERDR_AMBIGUOUS_RECLAIM=1
  export FM_TEST_HERDR_RECLAIM_WORKSPACE_LABEL="$workspace_label"
  export FM_TEST_HERDR_RECLAIM_TASK_LABEL="$task_label"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --backend herdr)
  status=$?
  unset FM_TEST_HERDR_AMBIGUOUS_RECLAIM
  unset FM_TEST_HERDR_RECLAIM_WORKSPACE_LABEL
  unset FM_TEST_HERDR_RECLAIM_TASK_LABEL
  expect_code 0 "$status" "ordinary ambiguous Herdr reclaim should retain flat fallback"
  assert_contains "$out" "spawned $id harness=claude" \
    "ordinary ambiguous Herdr reclaim did not continue into a normal launch"
  [ "$(grep -c '^tab create$' "$endpoint_log")" = 2 ] \
    || fail "ordinary ambiguous Herdr reclaim did not attempt replacement then flat spawn"
  assert_grep 'herdr_workspace_id=w1' "$HOME_DIR/state/$id.meta" \
    "ordinary ambiguous Herdr reclaim did not land in the flat home workspace"
  assert_no_grep 'prewalk_into=' "$HOME_DIR/state/$id.meta" \
    "ordinary ambiguous Herdr reclaim unexpectedly enabled Prewalk"
  pass "ordinary ambiguous Herdr reclaim retains flat fallback"
}

test_non_omp_prewalk_refuses_without_changing_normal_claude_launch() {
  local rec bad_id normal_id out status launch endpoint_log target
  bad_id=$(profile_id profile-claude-prewalk-bad-z8or)
  normal_id=$(profile_id profile-claude-prewalk-normal-z8os)
  rec=$(make_spawn_case profile-claude-prewalk claude "$bad_id" "$normal_id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  endpoint_log="$CASE_DIR/endpoint.log"
  target=openai-codex/gpt-5.6-luna:xhigh

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$bad_id" "$PROJ_DIR" --harness claude --model sonnet --effort high --prewalk-into "$target")
  status=$?
  expect_code 1 "$status" "non-OMP harness with --prewalk-into should refuse"
  assert_contains "$out" "--prewalk-into is supported only with harness=omp (resolved harness=claude)" \
    "non-OMP refusal did not name the OMP-only contract"
  assert_absent "$HOME_DIR/state/$bad_id.meta" "non-OMP Prewalk refusal wrote task metadata"
  [ ! -s "$endpoint_log" ] || fail "non-OMP Prewalk refusal created a backend endpoint"
  [ ! -s "$LAUNCH_LOG" ] || fail "non-OMP Prewalk refusal typed a launch command"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$normal_id" "$PROJ_DIR" --harness claude --model sonnet --effort high)
  status=$?
  expect_code 0 "$status" "ordinary Claude launch should remain unaffected"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "exec claude --dangerously-skip-permissions --model 'sonnet' --effort 'high'" \
    "ordinary Claude launch changed after adding the OMP-only profile axis"
  assert_not_contains "$launch" "--prewalk" "ordinary Claude launch received OMP Prewalk flags"
  assert_no_grep '^prewalk_into=' "$HOME_DIR/state/$normal_id.meta" \
    "ordinary Claude metadata gained an OMP-only Prewalk field"
  pass "non-OMP Prewalk refuses while ordinary Claude profile launches remain unchanged"
}

test_omp_herdr_worker_and_scout_launch_with_exact_identity_and_ack() {
  local kind rec id out status launch
  local -a dispatch_args
  for kind in worker scout; do
    id=$(profile_id "profile-omp-herdr-$kind-z8ph")
    rec=$(make_spawn_case "profile-omp-herdr-$kind" omp "$id")
    read_case_record "$rec"
    export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
    dispatch_args=(--mode no-mistakes --yolo off)
    [ "$kind" != scout ] || dispatch_args=(--scout)

    out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --backend herdr --model openai-codex/gpt-5.6-luna --effort low "${dispatch_args[@]}")
    status=$?
    expect_code 0 "$status" "OMP Herdr $kind launch should succeed after turn-start acknowledgement"
    assert_contains "$out" "spawned $id harness=omp" "OMP Herdr $kind launch lost exact runtime identity"
    assert_grep 'backend=herdr' "$HOME_DIR/state/$id.meta" "OMP Herdr $kind metadata lost its backend"
    assert_grep 'herdr_session=default' "$HOME_DIR/state/$id.meta" "OMP Herdr $kind metadata lost its named session"
    assert_grep 'herdr_pane_id=w1:p2' "$HOME_DIR/state/$id.meta" "OMP Herdr $kind metadata lost its exact pane"
    launch=$(cat "$LAUNCH_LOG")
    assert_contains "$launch" "GOTMPDIR=" \
      "OMP Herdr $kind launch did not bind GOTMPDIR to its agent command"
    assert_contains "$launch" "/bin/bash '" "OMP Herdr $kind launch did not stage its Bash-owned script invocation"
    # shellcheck disable=SC2016 # The literal expansion must never reach the pane shell.
    assert_not_contains "$launch" '${PATH:+' "OMP Herdr $kind launch exposed POSIX parameter expansion to the pane shell"
    assert_contains "$launch" "$(cd "$FAKEBIN_DIR" && pwd -P)/omp" \
      "OMP Herdr $kind launch did not retain its canonical executable"
    assert_contains "$launch" "--session-dir" "OMP Herdr $kind launch omitted its isolated session directory"
    assert_contains "$launch" "$HOME_DIR/state/$id.omp-ext.ts" "OMP Herdr $kind launch omitted its acknowledgement extension"
    unset FM_TEST_OMP_ACK
  done
  pass "OMP Herdr workers and scouts preserve exact identity, isolated sessions, metadata, and launch acknowledgement"
}

test_herdr_launch_refuses_after_nested_shell_timeout() {
  local rec id out status
  id=$(profile_id profile-herdr-required-export-z8pi)
  rec=$(make_spawn_case profile-herdr-required-export claude "$id")
  read_case_record "$rec"
  export FM_TEST_HERDR_REFUSE_NESTED_SHELL=1
  export FM_TEST_HERDR_IDLE_SHELL_PROOF_POLLS=1

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --backend herdr)
  status=$?
  unset FM_TEST_HERDR_REFUSE_NESTED_SHELL
  unset FM_TEST_HERDR_IDLE_SHELL_PROOF_POLLS
  expect_code 1 "$status" "Herdr spawn should refuse when the nested worktree shell is not provably idle"
  # The nested re-prove refuses first: the probe submit path itself
  # requires the idle shell, so a busy nested pane is refused with the
  # pane tail before the atomic launch is ever attempted.
  assert_contains "$out" "not executing shell commands" \
    "Herdr nested-shell timeout did not identify the refused nested shell"
  assert_contains "$(cat "$LAUNCH_LOG")" "fm-treehouse-get.sh" \
    "Herdr readiness fixture did not enter its nested Treehouse shell"
  assert_contains "$(cat "$LAUNCH_LOG")" "fm-treehouse-get.sh --ready-file " \
    "Herdr readiness fixture did not use the acquisition-owned worktree handoff"
  assert_not_contains "$(cat "$LAUNCH_LOG")" "claude --dangerously-skip-permissions" \
    "Herdr spawn launched the agent without a proven idle nested shell"
  pass "Herdr nested re-prove refuses when the nested worktree shell never proves idle"
}

test_herdr_spawn_uses_acquisition_owned_worktree_handoff() {
  local rec id out status stale
  id=$(profile_id profile-herdr-stale-cwd-z8pj)
  rec=$(make_spawn_case profile-herdr-stale-cwd claude "$id")
  read_case_record "$rec"
  stale="$CASE_DIR/stale-checkout"
  fm_git_init_commit "$stale"

  FM_TEST_HERDR_READY_PATH="$WT_DIR" \
    out=$(run_ship_spawn "$HOME_DIR" "$stale" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
      "$id" "$PROJ_DIR" --backend herdr)
  status=$?
  expect_code 0 "$status" "Herdr spawn should trust its own Treehouse acquisition over stale backend cwd"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "Herdr spawn did not record the acquisition-owned worktree"
  assert_no_grep "worktree=$stale" "$HOME_DIR/state/$id.meta" \
    "Herdr spawn recorded the stale backend cwd projection"
  assert_contains "$(cat "$CASE_DIR/treehouse.log")" $'handoff\t' \
    "Herdr spawn did not request the acquisition-owned ready-file handoff"
  pass "Herdr spawn records its own Treehouse acquisition when backend cwd stays stale"
}

test_omp_refuses_unverified_backends_before_endpoint_creation() {
  local backend rec id out status endpoint_log
  for backend in zellij orca cmux; do
    id=$(profile_id "profile-omp-unverified-$backend-z8pu")
    rec=$(make_spawn_case "profile-omp-unverified-$backend" omp "$id")
    read_case_record "$rec"
    endpoint_log="$CASE_DIR/endpoint.log"
    : > "$endpoint_log"

    out=$(FM_FAKE_ENDPOINT_LOG="$endpoint_log" \
      run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --backend "$backend")
    status=$?
    expect_code 1 "$status" "OMP should refuse unverified backend $backend"
    assert_contains "$out" "verified only on backend=tmux or backend=herdr" \
      "OMP $backend refusal did not name the supported backend allowlist"
    assert_absent "$HOME_DIR/state/$id.meta" "OMP $backend refusal wrote task metadata"
    [ ! -s "$endpoint_log" ] || fail "OMP $backend refusal created an endpoint"
    [ ! -s "$LAUNCH_LOG" ] || fail "OMP $backend refusal typed a launch command"
  done
  pass "OMP refuses every backend outside the verified tmux/herdr allowlist before endpoint creation"
}

test_omp_scout_uses_external_turn_extension() {
  local rec id out status omp_gen
  id=$(profile_id profile-omp-scout-z8p)
  rec=$(make_spawn_case profile-omp-scout omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --scout)
  status=$?
  expect_code 0 "$status" "OMP scout spawn should succeed"
  assert_contains "$out" "spawned $id harness=omp kind=scout" "OMP scout did not preserve exact identity"
  assert_grep 'kind=scout' "$HOME_DIR/state/$id.meta" "OMP scout metadata lost delivery semantics"
  assert_present "$HOME_DIR/state/$id.omp-ext.ts" "OMP scout did not receive the external turn extension"
  # The OMP extension publishes the per-generation marker state/<id>.turn-ended.<spawn_gen>.
  omp_gen=$(sed -n 's/^spawn_gen=//p' "$HOME_DIR/state/$id.meta" | tail -1)
  rm -f "$HOME_DIR/state/$id.omp-ready" "$HOME_DIR/state/$id.omp-started" "$HOME_DIR/state/$id.turn-ended.$omp_gen"
  PLUGIN="$HOME_DIR/state/$id.omp-ext.ts" READY="$HOME_DIR/state/$id.omp-ready" \
    STARTED="$HOME_DIR/state/$id.omp-started" TURNENDED="$HOME_DIR/state/$id.turn-ended.$omp_gen" \
    node --input-type=module <<'JS'
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
const handlers = new Map();
const extension = await import(pathToFileURL(process.env.PLUGIN).href);
extension.default({
  sendMessage() {},
  on(name, handler) { handlers.set(name, handler); },
});
await handlers.get("session_start")?.();
await handlers.get("turn_start")?.();
await handlers.get("turn_end")?.();
for (let i = 0; i < 50 && (!existsSync(process.env.READY) || !existsSync(process.env.STARTED) || !existsSync(process.env.TURNENDED)); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
if (!existsSync(process.env.READY)) throw new Error("OMP session_start did not report readiness");
if (!existsSync(process.env.STARTED)) throw new Error("OMP turn_start did not acknowledge launch");
if (!existsSync(process.env.TURNENDED)) throw new Error("OMP turn_end did not publish completion");
// Retire the activated doorbell so its watcher does not pin the event loop.
await handlers.get("session_shutdown")?.();
JS
  unset FM_TEST_OMP_ACK
  pass "OMP scouts retain scout semantics and external per-turn notification"
}

# A generated worker extension must observe turns through its own
# turn_start/turn_end handlers: a parked instruction holds for turn proof and
# then re-drives through the user channel instead of claiming delivered.
test_omp_worker_doorbell_observes_turns_and_recovers_parked_steer() {
  local rec id out status
  id=$(profile_id profile-omp-doorbell-z8w)
  rec=$(make_spawn_case profile-omp-doorbell omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "OMP worker spawn should succeed"
  assert_present "$HOME_DIR/state/$id.omp-ext.ts" "OMP worker did not receive the external turn extension"

  rm -f "$HOME_DIR/state/$id.omp-ready" "$HOME_DIR/state/$id.omp-started" \
    "$HOME_DIR/state/$id.omp-doorbell-ready"
  PLUGIN="$HOME_DIR/state/$id.omp-ext.ts" READY="$HOME_DIR/state/$id.omp-doorbell-ready" \
    FM_OMP_DOORBELL_TURN_GRACE_MS=150 \
    node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const requestDir = `${process.env.READY}.requests`;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const handlers = new Map();
const sent = [];
const userSent = [];
let fireTurnStartDuringSend = false;
const extension = await import(pathToFileURL(process.env.PLUGIN).href);
extension.default({
  sendMessage(message, options) {
    sent.push({ message, options });
    if (fireTurnStartDuringSend) handlers.get("turn_start")();
  },
  sendUserMessage(content) { userSent.push(content); },
  on(name, handler) { handlers.set(name, handler); },
});
for (const name of ["session_start", "turn_start", "turn_end", "session_shutdown"]) {
  assert.ok(handlers.has(name), `generated ext did not register ${name}`);
}
await handlers.get("session_start")();
assert.equal(existsSync(process.env.READY), true, "generated ext did not publish doorbell readiness");
assert.equal(existsSync(requestDir), true, "generated ext did not create the doorbell request dir");

// The freeze: sendMessage accepts but the runtime never starts a turn. The
// generated ext must hold the request for proof, then recover the parked
// instruction through the user channel.
writeFileSync(`${requestDir}/parked.pending`, "act on inbox record 001");
process.emit("SIGUSR2");
assert.equal(sent.length, 1);
assert.equal(existsSync(`${requestDir}/parked.pending.awaiting-turn`), true,
  "a parked steer must await turn proof, not claim delivered");
await sleep(500);
assert.equal(userSent.length, 1, "the generated ext never re-drove the parked instruction");
assert.equal(userSent[0], "act on inbox record 001");
assert.equal(existsSync(`${requestDir}/parked.pending.delivered`), true);

// A turn_start the ext's own handler forwards inside the dispatch is the
// correlated proof: no re-drive needed. Its turn_end handler then closes the
// proof window.
fireTurnStartDuringSend = true;
writeFileSync(`${requestDir}/proved.pending`, "act on inbox record 002");
process.emit("SIGUSR2");
assert.equal(sent.length, 2);
assert.equal(existsSync(`${requestDir}/proved.pending.delivered`), true);
assert.equal(userSent.length, 1);
await handlers.get("turn_end")();

fireTurnStartDuringSend = false;
writeFileSync(`${requestDir}/reopened.pending`, "act on inbox record 003");
process.emit("SIGUSR2");
assert.equal(sent.length, 3);
assert.equal(existsSync(`${requestDir}/reopened.pending.awaiting-turn`), true,
  "a stale open turn must not prove a new steer");
await sleep(500);
assert.equal(userSent.length, 2, "the generated ext's turn_end wiring must unlatch the proof window");
assert.equal(existsSync(`${requestDir}/reopened.pending.delivered`), true);
await handlers.get("session_shutdown")();
JS
  unset FM_TEST_OMP_ACK
  pass "generated OMP worker extension observes turns and recovers a parked steer through the user channel"
}

# The generated worker extension must not publish .omp-ready when its doorbell
# cannot activate: that combination previously left a false-ready worker whose
# fm-send refusals all surfaced as session-pid=unreadable with no diagnostic.
test_omp_worker_extension_gates_ready_on_doorbell_activation() {
  local rec id out status
  id=$(profile_id profile-omp-doorbell-gate)
  rec=$(make_spawn_case profile-omp-doorbell-gate omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "OMP worker spawn should succeed"
  rm -f "$HOME_DIR/state/$id.omp-ready" "$HOME_DIR/state/$id.omp-started" \
    "$HOME_DIR/state/$id.omp-doorbell-ready" "$HOME_DIR/state/$id.omp-doorbell-failed"
  PLUGIN="$HOME_DIR/state/$id.omp-ext.ts" \
    READY="$HOME_DIR/state/$id.omp-ready" \
    DOORBELL_READY="$HOME_DIR/state/$id.omp-doorbell-ready" \
    JOURNAL="$HOME_DIR/state/$id.omp-doorbell-failed" \
    node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const handlers = new Map();
const extension = await import(pathToFileURL(process.env.PLUGIN).href);
extension.default({
  sendMessage() {},
  on(name, handler) { handlers.set(name, handler); },
});
// Force activate() to fail: the request directory cannot be created over a file.
writeFileSync(`${process.env.DOORBELL_READY}.requests`, "not a directory");
await handlers.get("session_start")();
await new Promise((resolve) => setTimeout(resolve, 100));
assert.equal(existsSync(process.env.READY), false,
  ".omp-ready published without a live doorbell");
assert.equal(existsSync(process.env.DOORBELL_READY), false,
  "doorbell marker published from a failed activation");
assert.equal(existsSync(process.env.JOURNAL), true, "activation failure was not journaled");
assert.match(readFileSync(process.env.JOURNAL, "utf8"), /activate: /);
JS
  unset FM_TEST_OMP_ACK
  pass "generated OMP worker extension gates .omp-ready on doorbell activation and journals the failure"
}

# Spawn-time verification: fm-spawn bounded-waits for the doorbell handshake so
# a worker whose activate() lost the race fails the spawn loudly instead of
# idling as a false-ready endpoint that can never accept owned redelivery.
test_omp_spawn_requires_doorbell_handshake() {
  local rec id out status
  id=$(profile_id profile-omp-no-doorbell)
  rec=$(make_spawn_case profile-omp-no-doorbell omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  export FM_TEST_OMP_NO_DOORBELL=1
  export FM_TEST_OMP_DOORBELL_ACK_POLLS=3
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "an OMP spawn whose doorbell never activates must fail"
  assert_contains "$out" ".omp-doorbell-ready" \
    "the spawn failure did not name the missing doorbell marker"
  unset FM_TEST_OMP_ACK FM_TEST_OMP_NO_DOORBELL FM_TEST_OMP_DOORBELL_ACK_POLLS

  id=$(profile_id profile-omp-doorbell-fail)
  rec=$(make_spawn_case profile-omp-doorbell-fail omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  export FM_TEST_OMP_DOORBELL_FAIL="watcher fd exhausted"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "an OMP spawn whose doorbell activation fails must fail the spawn"
  assert_contains "$out" ".omp-doorbell-failed" \
    "the spawn failure did not name the doorbell failure journal"
  assert_contains "$out" "watcher fd exhausted" \
    "the spawn failure did not surface the journaled activation reason"
  unset FM_TEST_OMP_ACK FM_TEST_OMP_DOORBELL_FAIL
  pass "OMP spawn bounded-waits on .omp-doorbell-ready and fails loudly on absence or journaled failure"
}

# A shell-startup prompt (an oh-my-zsh update check reads one key before the
# line editor) swallows the probe's first byte, so no marker appears: the
# spawn must refuse with the pane's visible tail before typing any setup line
# or the launch, on both tmux and herdr.
test_launch_probe_refuses_blocked_pane_with_visible_tail() {
  local rec id out status backend
  for backend in tmux herdr; do
    id=$(profile_id "profile-probe-blocked-$backend")
    rec=$(make_spawn_case "profile-probe-blocked-$backend" claude "$id")
    read_case_record "$rec"
    export FM_TEST_PROBE_SWALLOW=1
    export FM_TEST_PROBE_POLLS=2
    export FM_TEST_PROBE_INTERVAL=0.1
    export FM_FAKE_PANE_TAIL="[oh-my-zsh] Would you like to update? [Y/n]"
    if [ "$backend" = herdr ]; then
      out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --backend herdr)
    else
      out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
    fi
    status=$?
    unset FM_FAKE_PANE_TAIL
    unset FM_TEST_PROBE_SWALLOW FM_TEST_PROBE_POLLS FM_TEST_PROBE_INTERVAL
    expect_code 1 "$status" "$backend spawn into a startup-prompt-blocked pane must refuse"
    assert_contains "$out" "not executing shell commands" \
      "$backend probe refusal did not name the unproven pane"
    assert_contains "$out" "[Y/n]" \
      "$backend probe refusal did not carry the pane visible tail"
    assert_not_contains "$(cat "$LAUNCH_LOG")" "claude --dangerously-skip-permissions" \
      "$backend spawn typed the agent launch into the unready shell"
    assert_not_contains "$(cat "$LAUNCH_LOG")" "export GOTMPDIR" \
      "$backend spawn typed a setup line into the unready shell"
  done
  pass "prove-execution probe refuses a startup-prompt-blocked pane with its visible tail before any typing"
}

test_launch_artifacts_reject_untrusted_directories() {
  (
    . "$ROOT/bin/fm-pane-launch-lib.sh"
    local_dir="$TMP_ROOT/launch-dir-trust"
    mkdir -p "$local_dir"
    # shellcheck disable=SC2329 # Invoked by name through the probe's submit callback.
    probe_submit() {
      touch "$local_dir/submitted"
      bash -c "$2"
    }
    for mode in 700 755 770 707 777; do
      dir="$local_dir/mode-$mode"
      mkdir -m "$mode" "$dir"
      chmod "$mode" "$dir"
      if [ "$mode" = 700 ] || [ "$mode" = 755 ]; then
        script=$(fm_pane_launch_write_script "$dir" 'exec /usr/bin/printf staged-ok') || fail "trusted mode $mode refused staging"
        assert_equals staged-ok "$(bash "$script")" "trusted launch script did not execute"
        fm_pane_launch_prove_execution tmux fixture "$dir" probe_submit || fail "trusted mode $mode refused probe"
        rm -f "$local_dir/submitted"
      else
        if fm_pane_launch_write_script "$dir" 'exec /usr/bin/true' > "$local_dir/published"; then
          fail "writable mode $mode accepted staging"
        fi
        [ ! -s "$local_dir/published" ] || fail "writable directory published a script"
        if fm_pane_launch_prove_execution tmux fixture "$dir" probe_submit; then
          fail "writable mode $mode accepted a probe"
        fi
        assert_absent "$local_dir/submitted" "untrusted directory received probe input"
        shopt -s nullglob dotglob
        remaining=("$dir/"*)
        [ "${#remaining[@]}" -eq 0 ] || fail "untrusted directory received launch artifacts"
      fi
    done
    ln -s "$local_dir/mode-700" "$local_dir/link"
    if fm_pane_launch_write_script "$local_dir/link" 'exec /usr/bin/true'; then
      fail "symlink accepted staging"
    fi
    if fm_pane_launch_prove_execution tmux fixture "$local_dir/link" probe_submit; then
      fail "symlink accepted probe"
    fi
    if [ ! -O / ]; then
      if fm_pane_launch_trusted_dir /; then
        fail "foreign-owned directory accepted"
      fi
    fi
  ) || fail "launch directory trust checks failed"
  pass "launch artifacts require owned nonsymlink directories without group/other writes"
}

test_launch_script_write_failure_refuses_partial_output() {
  local stage dir
  for stage in header command; do
    dir="$TMP_ROOT/write-failure-$stage"
    mkdir -p "$dir/scripts"
    (
      . "$ROOT/bin/fm-pane-launch-lib.sh"
      umask 022
      before=$(umask)
      # shellcheck disable=SC2329 # Overrides printf calls in the sourced launch writer.
      printf() {
        if { [ "$stage" = header ] && [ "$1" = '#!/bin/bash\n' ]; } ||
          { [ "$stage" = command ] && [ "${2:-}" = 'exec /usr/bin/true' ]; }; then
          builtin printf 'partial'
          return 1
        fi
        # shellcheck disable=SC2059 # Forward the caller's format and arguments unchanged.
        builtin printf "$@"
      }
      if fm_pane_launch_write_script "$dir/scripts" 'exec /usr/bin/true' > "$dir/published"; then
        fail "$stage write failure published a launch script"
      fi
      unset -f printf
      assert_equals "$before" "$(umask)" "$stage failure did not restore umask"
      [ ! -s "$dir/published" ] || fail "$stage failure published a path"
      shopt -s nullglob dotglob
      remaining=("$dir/scripts/"*)
      [ "${#remaining[@]}" -eq 0 ] || fail "$stage failure left a partial script"
    ) || fail "$stage write failure did not fail closed"
  done
  pass "launch script write failures restore umask and remove partial scripts"
}

test_typed_launch_line_is_short_private_script_invocation() {
  local rec id out status launch typed tasktmp script mode tmpdir
  id=$(profile_id profile-typed-bound-omp)
  rec=$(make_spawn_case profile-typed-bound omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started"
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
    --model openai-codex/gpt-5.6-luna --effort low)
  status=$?
  unset FM_TEST_OMP_ACK
  expect_code 0 "$status" "OMP spawn should succeed for the typed-bound assertion"
  launch=$(cat "$LAUNCH_LOG")
  tasktmp=$(sed -n 's/^tasktmp=//p' "$HOME_DIR/state/$id.meta")
  typed=$(printf '%s\n' "$launch" | grep -F "/bin/bash '$tasktmp" | head -1)
  [ -n "$typed" ] || fail "typed launch line did not invoke the staged script: $launch"
  [ "${#typed}" -le 512 ] || fail "typed launch line exceeds the pane-typing bound: $typed"
  assert_contains "$launch" "FM_OMP_HARNESS=omp" "staged script lost the OMP harness marker"
  assert_contains "$launch" "exec " "staged script lost the exec agent replacement"
  # Privacy is proven against the lib directly: a fresh staged script is
  # mode 0700 from creation (restrictive-first under any umask).
  tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/fm-launch-mode-check.XXXXXX")
  (umask 022; script=$(FM_ROOT="$ROOT" bash -c 'source "$0/bin/fm-pane-launch-lib.sh"; fm_pane_launch_write_script "$1" "echo probe-cmd"' "$ROOT" "$tmpdir");
    [ -n "$script" ] || exit 1; mode=$(stat -c %a "$script" 2>/dev/null || stat -f %Lp "$script");
    [ "$mode" = 700 ] || { echo "mode=$mode" >&2; exit 1; }) \
    || fail "staged launch script is not private from creation"
  rm -rf "$tmpdir"
  pass "typed launch is a short private script invocation carrying the full command"
}

test_doorbell_timeout_diagnoses_pane_tail_and_setup_hint_branches() {
  local rec id out status
  # No OMP process observed: pane tail is named, setup hint stays silent.
  id=$(profile_id profile-doorbell-no-omp)
  rec=$(make_spawn_case profile-doorbell-no-omp omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_NO_DOORBELL=1
  export FM_TEST_OMP_DOORBELL_ACK_POLLS=2
  FM_FAKE_PANE_TAIL="[oh-my-zsh] Would you like to update? [Y/n]" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  unset FM_TEST_OMP_NO_DOORBELL FM_TEST_OMP_DOORBELL_ACK_POLLS
  expect_code 1 "$status" "doorbell timeout with no OMP process must fail"
  assert_contains "$out" "[Y/n]" "doorbell timeout did not carry the pane tail"
  assert_not_contains "$out" "OMP_SKIP_SETUP=1 may not have been honored" \
    "doorbell timeout blamed setup with no OMP process observed"
  # Live non-OMP agent on herdr: hint stays silent (identity-gated).
  id=$(profile_id profile-doorbell-live-other)
  rec=$(make_spawn_case profile-doorbell-live-other omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_NO_DOORBELL=1
  export FM_TEST_OMP_DOORBELL_ACK_POLLS=2
  export FM_TEST_HERDR_AGENT=codex
  FM_FAKE_PANE_TAIL="codex working" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --backend herdr)
  status=$?
  unset FM_TEST_OMP_NO_DOORBELL FM_TEST_OMP_DOORBELL_ACK_POLLS FM_TEST_HERDR_AGENT
  expect_code 1 "$status" "doorbell timeout with a live non-OMP agent must fail"
  assert_contains "$out" "codex working" "doorbell timeout did not carry the pane tail"
  assert_not_contains "$out" "OMP_SKIP_SETUP=1 may not have been honored" \
    "doorbell timeout blamed OMP setup for a live non-OMP agent"
  # Confirmed live OMP on herdr: hint fires.
  id=$(profile_id profile-doorbell-live-omp)
  rec=$(make_spawn_case profile-doorbell-live-omp omp "$id")
  read_case_record "$rec"
  export FM_TEST_OMP_NO_DOORBELL=1
  export FM_TEST_OMP_DOORBELL_ACK_POLLS=2
  export FM_TEST_HERDR_AGENT=omp
  FM_FAKE_PANE_TAIL="omp idle" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --backend herdr)
  status=$?
  unset FM_TEST_OMP_NO_DOORBELL FM_TEST_OMP_DOORBELL_ACK_POLLS FM_TEST_HERDR_AGENT
  expect_code 1 "$status" "doorbell timeout with a live OMP agent must fail"
  assert_contains "$out" "OMP_SKIP_SETUP=1 may not have been honored" \
    "doorbell timeout did not name the setup bypass for a confirmed live OMP agent"
  pass "doorbell timeout names the pane tail and gates the setup hint on confirmed OMP identity"
}

# Parent-ready but nested-rc-blocked: the early probe passes the parent
# shell, treehouse-get starts a fresh nested shell whose rc blocks, and
# the re-prove after the handoff refuses before GOTMPDIR or the launch.
test_nested_shell_blocked_after_treehouse_handoff_refuses() {
  local rec id out status countfile
  id=$(profile_id profile-nested-blocked)
  rec=$(make_spawn_case profile-nested-blocked claude "$id")
  read_case_record "$rec"
  countfile="$CASE_DIR/probe-count"
  : > "$countfile"
  export FM_TEST_PROBE_SWALLOW_NESTED=1
  export FM_TEST_PROBE_COUNT_FILE="$countfile"
  export FM_TEST_PROBE_POLLS=2
  export FM_TEST_PROBE_INTERVAL=0.1
  FM_FAKE_PANE_TAIL="nested FAKE-UPDATE [Y/n]" \
    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  unset FM_TEST_PROBE_SWALLOW_NESTED FM_TEST_PROBE_COUNT_FILE FM_TEST_PROBE_POLLS FM_TEST_PROBE_INTERVAL
  expect_code 1 "$status" "nested-rc-blocked spawn must refuse after the handoff"
  assert_contains "$out" "not executing shell commands" "nested re-prove did not name the unproven shell"
  assert_contains "$out" "nested FAKE-UPDATE" "nested re-prove did not carry the nested visible tail"
  assert_not_contains "$(cat "$LAUNCH_LOG")" "claude --dangerously-skip-permissions" \
    "spawn typed the agent launch into the blocked nested shell"
  [ "$(cat "$countfile")" = 2 ] || fail "expected exactly two probes (parent pass, nested refuse), got $(cat "$countfile")"
  pass "nested-shell re-prove refuses a blocked nested shell after parent success"
}

test_omp_whitespace_identity_paths_refuse_before_endpoint() {
  local mode rec id out status spaced path
  for mode in omp bun; do
    id=$(profile_id "omp-space-$mode")
    rec=$(make_spawn_case "omp-space-$mode" omp "$id")
    read_case_record "$rec"
    spaced="$CASE_DIR/$mode identity"
    mkdir -p "$spaced"
    cp "$FAKEBIN_DIR/$mode" "$spaced/$mode"
    chmod +x "$spaced/$mode"
    path="$spaced:$FAKEBIN_DIR"

    out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$path" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
    status=$?
    expect_code 1 "$status" "OMP should refuse a whitespace-bearing $mode identity"
    assert_contains "$out" 'neither a Bun script nor a standalone native executable' \
      "OMP whitespace-bearing $mode refusal was not actionable"
    [ ! -s "$CASE_DIR/endpoint.log" ] || fail "OMP whitespace-bearing $mode identity created an endpoint"
    [ ! -s "$LAUNCH_LOG" ] || fail "OMP whitespace-bearing $mode identity typed a launch command"
    [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "OMP whitespace-bearing $mode identity published metadata"
  done
  pass "OMP and Bun whitespace-bearing identity paths refuse before endpoint creation"
}

test_omp_missing_binary_or_capability_refuses_before_endpoint_and_metadata() {
  local mode rec id out status endpoint_log
  for mode in missing-binary missing-thinking existing-artifact; do
    id=$(profile_id "profile-omp-$mode-z8q")
    rec=$(make_spawn_case "profile-omp-$mode" omp "$id")
    read_case_record "$rec"
    endpoint_log="$CASE_DIR/endpoint.log"
    : > "$endpoint_log"
    case "$mode" in
      missing-binary) rm -f "$FAKEBIN_DIR/omp" ;;
      missing-thinking) sed -i '/thinking/d' "$FAKEBIN_DIR/omp" ;;
      existing-artifact) : > "$HOME_DIR/state/$id.status" ;;
    esac

    out=$(FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
      FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
      FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
      FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" \
      FM_FAKE_ENDPOINT_LOG="$endpoint_log" FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      PATH="$FAKEBIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin" \
      "$SPAWN" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
    status=$?
    expect_code 1 "$status" "OMP $mode should refuse before launch"
    assert_contains "$out" "omp" "OMP preflight refusal did not name the selected runtime"
    assert_absent "$HOME_DIR/state/$id.meta" "OMP $mode refusal wrote task metadata"
    [ ! -s "$endpoint_log" ] || fail "OMP $mode refusal created a backend endpoint"
    [ ! -s "$LAUNCH_LOG" ] || fail "OMP $mode refusal typed a launch command"
  done
  pass "OMP missing binary and capability failures occur before endpoint or metadata publication"
}

test_omp_launch_requires_observable_turn_start_acknowledgement() {
  local rec id out status endpointlog treehouselog
  id=$(profile_id profile-omp-unacked-z8r)
  rec=$(make_spawn_case profile-omp-unacked omp "$id")
  read_case_record "$rec"
  printf 'pool-local-config\n' > "$WT_DIR/treehouse.toml"

  out=$(FM_OMP_LAUNCH_ACK_POLLS=2 FM_OMP_LAUNCH_ACK_INTERVAL=0.01 \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "unacknowledged OMP launch should fail"
  assert_contains "$out" "initial instruction was not acknowledged" \
    "OMP unacknowledged launch did not report its concrete postcondition"
  endpointlog="$CASE_DIR/endpoint.log"
  treehouselog="$CASE_DIR/treehouse.log"
  assert_grep 'kill-window' "$endpointlog" "OMP unacknowledged launch left its owned endpoint alive"
  assert_grep "return --force $WT_DIR" "$treehouselog" "OMP unacknowledged launch did not return its unchanged worktree"
  assert_absent "$HOME_DIR/state/$id.meta" "OMP unacknowledged launch left owned metadata"
  assert_absent "$HOME_DIR/state/$id.omp-ext.ts" "OMP unacknowledged launch left its extension"
  assert_absent "/tmp/fm-$id" "OMP unacknowledged launch left its task temp root"
  pass "OMP spawn requires acknowledgement and returns a predicate-clean launch"
}

test_omp_herdr_unacked_launch_cleans_owned_endpoint_worktree_and_artifacts() {
  local rec id out status endpointlog treehouselog
  id=$(profile_id profile-omp-herdr-unacked-z8rh)
  rec=$(make_spawn_case profile-omp-herdr-unacked omp "$id")
  read_case_record "$rec"

  out=$(FM_OMP_LAUNCH_ACK_POLLS=2 FM_OMP_LAUNCH_ACK_INTERVAL=0.01 \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --backend herdr)
  status=$?
  expect_code 1 "$status" "unacknowledged OMP Herdr launch should fail"
  assert_contains "$out" "initial instruction was not acknowledged" \
    "OMP Herdr unacknowledged launch did not reach the observable acknowledgement gate"
  endpointlog="$CASE_DIR/endpoint.log"
  treehouselog="$CASE_DIR/treehouse.log"
  assert_grep 'pane close w1:p2' "$endpointlog" "OMP Herdr unacknowledged launch left its owned endpoint alive"
  assert_grep "return --force $WT_DIR" "$treehouselog" "OMP Herdr unacknowledged launch did not return its unchanged worktree"
  assert_absent "$HOME_DIR/state/$id.meta" "OMP Herdr unacknowledged launch left owned metadata"
  assert_absent "$HOME_DIR/state/$id.omp-ext.ts" "OMP Herdr unacknowledged launch left its extension"
  assert_absent "/tmp/fm-$id" "OMP Herdr unacknowledged launch left its task temp root"
  pass "OMP Herdr spawn failure cleans its proven endpoint, unchanged worktree, and task artifacts"
}

test_omp_herdr_refused_close_preserves_worktree_and_artifacts() {
  local rec id out status endpointlog treehouselog
  id=$(profile_id profile-omp-herdr-refused-z8rr)
  rec=$(make_spawn_case profile-omp-herdr-refused omp "$id")
  read_case_record "$rec"

  out=$(FM_OMP_LAUNCH_ACK_POLLS=2 FM_OMP_LAUNCH_ACK_INTERVAL=0.01 \
    FM_TEST_HERDR_REFUSE_CLOSE=1 \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" --backend herdr)
  status=$?
  expect_code 1 "$status" "unacknowledged OMP Herdr launch should fail"
  assert_contains "$out" "could not confirm its owned endpoint stopped" \
    "OMP Herdr cleanup trusted a refused pane close as a stopped endpoint"
  endpointlog="$CASE_DIR/endpoint.log"
  treehouselog="$CASE_DIR/treehouse.log"
  assert_grep 'pane close w1:p2' "$endpointlog" "OMP Herdr cleanup never attempted its owned close"
  assert_no_grep 'return --force' "$treehouselog" \
    "OMP Herdr cleanup returned the worktree without a confirmed endpoint stop"
  assert_present "$HOME_DIR/state/$id.meta" "OMP Herdr cleanup deleted metadata for a still-live endpoint"
  assert_present "$HOME_DIR/state/$id.omp-ext.ts" "OMP Herdr cleanup deleted the extension for a still-live endpoint"
  assert_present "/tmp/fm-$id" "OMP Herdr cleanup deleted the task temp root for a still-live endpoint"
  pass "OMP Herdr cleanup preserves the worktree and task artifacts when its close is refused"
}

test_omp_ack_cleanup_preserves_artifacts_when_ownership_changes() {
  local rec id out status endpointlog treehouselog
  id=$(profile_id profile-omp-unacked-owner-z8s)
  rec=$(make_spawn_case profile-omp-unacked-owner omp "$id")
  read_case_record "$rec"

  out=$(FM_OMP_LAUNCH_ACK_POLLS=2 FM_OMP_LAUNCH_ACK_INTERVAL=0.01 \
    FM_TEST_OMP_META_TAMPER="$HOME_DIR/state/$id.meta" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "ownership-changed OMP launch should fail"
  assert_contains "$out" "could not prove ownership" \
    "OMP ownership-changed abort did not explain why cleanup was refused"
  endpointlog="$CASE_DIR/endpoint.log"
  treehouselog="$CASE_DIR/treehouse.log"
  assert_no_grep 'kill-window' "$endpointlog" "OMP abort killed an endpoint after metadata ownership changed"
  assert_no_grep 'return --force' "$treehouselog" "OMP abort returned a worktree after metadata ownership changed"
  [ -f "$HOME_DIR/state/$id.meta" ] || fail "OMP abort removed metadata after ownership changed"
  [ "$(cat "$HOME_DIR/state/$id.meta")" = 'window=unrelated:retry' ] \
    || fail "OMP abort did not preserve the intentionally tampered metadata"
  [ -d "/tmp/fm-$id" ] || fail "OMP abort removed task temp after ownership changed"
  [ "$(sed -n 's/^tasktmp=//p' "$HOME_DIR/state/$id.meta.test-owner")" = "/tmp/fm-$id" ] \
    || fail "the pre-tamper metadata did not prove test ownership of /tmp/fm-$id"
  rm -rf "/tmp/fm-$id"
  pass "OMP spawn abort preserves endpoint, worktree, and artifacts unless ownership is proven"
}
test_omp_refuses_tracked_project_extensions_without_opt_in() {
  local rec id out status
  id=$(profile_id profile-omp-project-ext-refuse-z20)
  rec=$(make_spawn_case profile-omp-project-ext-refuse omp "$id")
  read_case_record "$rec"
  commit_project_omp_extension "$PROJ_DIR" "$WT_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "OMP spawn with tracked project extension should refuse without opt-in"
  assert_contains "$out" ".omp/extensions/project.ts" \
    "OMP refusal did not name the tracked project extension"
  assert_contains "$out" "--allow-project-omp-extensions" \
    "OMP refusal did not explain the explicit opt-in"
  assert_no_grep 'new-window|new-session' "$CASE_DIR/endpoint.log" \
    "OMP project-extension refusal created an endpoint"
  [ ! -e "$HOME_DIR/state/$id.meta" ] \
    || fail "OMP project-extension refusal published task metadata"
  pass "OMP refuses tracked project extensions without explicit opt-in"
}

test_omp_allows_tracked_project_extensions_with_audited_opt_in() {
  local rec id out status
  id=$(profile_id profile-omp-project-ext-allow-z21)
  rec=$(make_spawn_case profile-omp-project-ext-allow omp "$id")
  read_case_record "$rec"
  commit_project_omp_extension "$PROJ_DIR" "$WT_DIR"

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --allow-project-omp-extensions)
  status=$?
  expect_code 0 "$status" "OMP spawn with explicit project-extension opt-in should succeed"
  assert_contains "$out" "spawned $id harness=omp" \
    "OMP opt-in spawn did not launch the worker"
  assert_grep 'allow_project_omp_extensions=1' "$HOME_DIR/state/$id.meta" \
    "OMP opt-in was not recorded in task metadata"
  pass "OMP allows tracked project extensions only with an auditable opt-in"
}

test_omp_project_without_tracked_extensions_is_unchanged() {
  local rec id out status
  id=$(profile_id profile-omp-project-ext-clean-z22)
  rec=$(make_spawn_case profile-omp-project-ext-clean omp "$id")
  read_case_record "$rec"

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "OMP spawn without project extensions should remain unchanged"
  assert_contains "$out" "spawned $id harness=omp" \
    "OMP spawn without project extensions did not launch the worker"
  assert_no_grep 'allow_project_omp_extensions=' "$HOME_DIR/state/$id.meta" \
    "clean OMP spawn recorded an opt-in that was not passed"
  pass "OMP projects without tracked extensions launch unchanged"
}

test_non_omp_ignores_tracked_project_extensions() {
  local rec id out status
  id=$(profile_id profile-claude-project-ext-z24)
  rec=$(make_spawn_case profile-claude-project-ext claude "$id")
  read_case_record "$rec"
  commit_project_omp_extension "$PROJ_DIR" "$WT_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "non-OMP spawn should ignore tracked OMP project extensions"
  assert_contains "$out" "spawned $id harness=claude" \
    "non-OMP spawn did not launch with a tracked OMP project extension"
  pass "non-OMP harnesses ignore tracked OMP project extensions"
}

test_omp_refuses_tracked_settings_extension_roots() {
  local rec id out status
  id=$(profile_id profile-omp-settings-ext-z25)
  rec=$(make_spawn_case profile-omp-settings-ext omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/.omp"
  printf '%s\n' 'export default function () {}' > "$PROJ_DIR/project-extension.ts"
  printf '%s\n' '{"extensions":["project-extension.ts"]}' > "$PROJ_DIR/.omp/settings.json"
  git -C "$PROJ_DIR" add .omp/settings.json project-extension.ts
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add configured omp extension'

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "OMP spawn with a tracked settings extension should refuse"
  assert_contains "$out" ".omp/settings.json#extensions" \
    "OMP refusal did not name the tracked settings extension selector"
  assert_no_grep 'new-window|new-session' "$CASE_DIR/endpoint.log" \
    "OMP settings-extension refusal created an endpoint"
  pass "OMP refuses tracked settings extension roots"
}

test_omp_refuses_tracked_extension_directory_symlinks() {
  local rec id out status
  id=$(profile_id profile-omp-symlink-ext-z26)
  rec=$(make_spawn_case profile-omp-symlink-ext omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/.omp/extensions" "$PROJ_DIR/.omp/linked-extension"
  printf '%s\n' 'export default function () {}' > "$PROJ_DIR/.omp/linked-extension/index.ts"
  ln -s ../linked-extension "$PROJ_DIR/.omp/extensions/linked"
  git -C "$PROJ_DIR" add .omp
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add linked omp extension'

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "OMP spawn with a tracked extension-directory symlink should refuse"
  assert_contains "$out" ".omp/extensions/linked" \
    "OMP refusal did not name the tracked extension-directory symlink"
  assert_no_grep 'new-window|new-session' "$CASE_DIR/endpoint.log" \
    "OMP linked-extension refusal created an endpoint"
  pass "OMP refuses tracked extension-directory symlinks"
}

test_omp_root_symlink_uses_shared_opt_in_boundary() {
  local rec id out status
  id=$(profile_id profile-omp-root-symlink-z30)
  rec=$(make_spawn_case profile-omp-root-symlink omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/omp-root/extensions"
  printf '%s\n' 'export default function () {}' > "$PROJ_DIR/omp-root/extensions/project.ts"
  ln -s omp-root "$PROJ_DIR/.omp"
  git -C "$PROJ_DIR" add .omp omp-root
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add linked omp root'

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "OMP spawn with a tracked root symlink should refuse without opt-in"
  assert_contains "$out" "  .omp" "OMP root-symlink refusal did not name the exact offender"
  assert_contains "$out" "--allow-project-omp-extensions" \
    "OMP root-symlink refusal omitted the shared opt-in guidance"
  assert_no_grep 'new-window|new-session' "$CASE_DIR/endpoint.log" \
    "OMP root-symlink refusal created an endpoint"

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR" \
      --allow-project-omp-extensions)
  status=$?
  expect_code 0 "$status" "OMP root symlink should launch with explicit opt-in"
  assert_grep 'allow_project_omp_extensions=1' "$HOME_DIR/state/$id.meta" \
    "OMP root-symlink opt-in was not recorded in task metadata"
  pass "OMP root symlinks use the shared opt-in boundary"
}

test_omp_ignores_hidden_direct_extension_files() {
  local rec id out status
  id=$(profile_id profile-omp-hidden-ext-z31)
  rec=$(make_spawn_case profile-omp-hidden-ext omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/.omp/extensions"
  printf '%s\n' 'export default function () {}' > "$PROJ_DIR/.omp/extensions/.disabled.ts"
  git -C "$PROJ_DIR" add .omp/extensions/.disabled.ts
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add hidden inactive omp extension'

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "hidden direct OMP extension files should remain undiscovered"
  assert_contains "$out" "spawned $id harness=omp" \
    "hidden direct OMP extension file changed clean-project launch behavior"
  pass "OMP ignores hidden direct extension files"
}

test_omp_ignores_unusable_settings_extension_entries() {
  local rec id out status
  id=$(profile_id profile-omp-settings-object-z32)
  rec=$(make_spawn_case profile-omp-settings-object omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/.omp"
  printf '%s\n' '{"extensions":{"path":"project.ts"}}' > "$PROJ_DIR/.omp/settings.json"
  git -C "$PROJ_DIR" add .omp/settings.json
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add non-array omp extensions setting'

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "non-array OMP extensions settings should be ignored"
  assert_contains "$out" "spawned $id harness=omp" \
    "non-array OMP extensions setting changed clean-project launch behavior"

  id=$(profile_id profile-omp-settings-filtered-z33)
  rec=$(make_spawn_case profile-omp-settings-filtered omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/.omp"
  printf '%s\n' '{"extensions":[null,""]}' > "$PROJ_DIR/.omp/settings.json"
  git -C "$PROJ_DIR" add .omp/settings.json
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add unusable omp extension entries'

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "unusable OMP extension entries should be filtered"
  assert_contains "$out" "spawned $id harness=omp" \
    "unusable OMP extension entries changed clean-project launch behavior"
  pass "OMP ignores unusable settings extension entries"
}

test_omp_ignores_unsupported_root_extension_manifest() {
  local rec id out status
  id=$(profile_id profile-omp-root-manifest-z27)
  rec=$(make_spawn_case profile-omp-root-manifest omp "$id")
  read_case_record "$rec"
  mkdir -p "$PROJ_DIR/.omp/extensions"
  printf '%s\n' 'export default function () {}' > "$PROJ_DIR/.omp/project.ts"
  printf '%s\n' '{"omp":{"extensions":["../project.ts"]}}' > "$PROJ_DIR/.omp/extensions/package.json"
  git -C "$PROJ_DIR" add .omp
  sync_project_commit "$PROJ_DIR" "$WT_DIR" 'add unsupported root omp manifest'

  out=$(FM_TEST_OMP_ACK="$HOME_DIR/state/$id.omp-started" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "OMP root extension manifest should not be treated as executable"
  assert_contains "$out" "spawned $id harness=omp" \
    "OMP launch with only an unsupported root manifest did not remain unchanged"
  pass "OMP ignores unsupported root extension manifests"
}

test_omp_does_not_trust_copied_primary_adapter_in_projects() {
  local rec id out status
  id=$(profile_id profile-omp-copied-primary-z28)
  rec=$(make_spawn_case profile-omp-copied-primary omp "$id")
  read_case_record "$rec"
  commit_project_omp_extension "$PROJ_DIR" "$WT_DIR" "$ROOT/.omp/extensions/fm-primary-omp.ts"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 1 "$status" "ordinary OMP projects must not inherit the secondmate adapter exemption"
  assert_contains "$out" ".omp/extensions/fm-primary-omp.ts" \
    "OMP refusal did not name the copied primary adapter"
  pass "OMP restricts the primary adapter exemption to secondmate homes"
}

test_omp_secondmate_inspects_staged_live_extensions() {
  local rec id sm out status
  id=$(profile_id profile-omp-secondmate-staged-z29)
  rec=$(make_spawn_case profile-omp-secondmate-staged omp "$id")
  read_case_record "$rec"
  printf '%s\n' omp > "$HOME_DIR/config/secondmate-harness"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  mkdir -p "$sm/.omp/extensions" "$sm/state" "$sm/config" "$sm/projects"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$sm/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/fm-fleet-hooks.ts" "$sm/.omp/extensions/fm-fleet-hooks.ts"
  cp "$ROOT/.omp/extensions/fm-branch-supervision-omp.ts" "$sm/.omp/extensions/fm-branch-supervision-omp.ts"
  mkdir -p "$sm/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$sm/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$sm/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$sm/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-model-picker.ts" "$sm/.omp/extensions/lib/fm-branch-model-picker.ts"
  git -C "$sm" init -q
  git -C "$sm" add .
  git -C "$sm" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'seed secondmate home'
  printf '%s\n' 'export default function () {}' > "$sm/.omp/extensions/staged.ts"
  git -C "$sm" add .omp/extensions/staged.ts

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 1 "$status" "OMP secondmate should inspect staged live extension content"
  assert_contains "$out" ".omp/extensions/staged.ts" \
    "OMP secondmate refusal inspected committed content instead of the live index and worktree"
  assert_not_contains "$out" ".omp/extensions/fm-primary-omp.ts" \
    "OMP secondmate refusal incorrectly flagged Firstmate's exact tracked primary extension"
  assert_not_contains "$out" ".omp/extensions/fm-fleet-hooks.ts" \
    "OMP secondmate refusal incorrectly flagged Firstmate's exact tracked fleet hooks"
  assert_not_contains "$out" ".omp/extensions/fm-branch-supervision-omp.ts" \
    "OMP secondmate refusal incorrectly flagged Firstmate's exact tracked branch extension closure"
  assert_no_grep 'new-window|new-session' "$CASE_DIR/endpoint.log" \
    "OMP staged secondmate-extension refusal created an endpoint"
  pass "OMP secondmates trust exact primary and fleet extensions while inspecting staged code"
}

test_omp_secondmate_rejects_modified_branch_helper() {
  local rec id sm out status
  id=$(profile_id profile-omp-secondmate-branch-helper-z30)
  rec=$(make_spawn_case profile-omp-secondmate-branch-helper omp "$id")
  read_case_record "$rec"
  printf '%s\n' omp > "$HOME_DIR/config/secondmate-harness"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  mkdir -p "$sm/.omp/extensions/lib" "$sm/state" "$sm/config" "$sm/projects"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$sm/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/fm-fleet-hooks.ts" "$sm/.omp/extensions/fm-fleet-hooks.ts"
  cp "$ROOT/.omp/extensions/fm-branch-supervision-omp.ts" "$sm/.omp/extensions/fm-branch-supervision-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$sm/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$sm/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$sm/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-model-picker.ts" "$sm/.omp/extensions/lib/fm-branch-model-picker.ts"
  git -C "$sm" init -q
  git -C "$sm" add .
  git -C "$sm" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'seed branch extension closure'
  printf '\nexport const untrustedSecondmateChange = true;\n' >> "$sm/.omp/extensions/lib/fm-branch-dispatch.ts"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 1 "$status" "OMP secondmate with a modified branch helper should fail the trusted exemption"
  assert_contains "$out" ".omp/extensions/fm-branch-supervision-omp.ts" \
    "OMP secondmate helper mismatch did not reject the importing branch extension"
  assert_no_grep 'new-window|new-session' "$CASE_DIR/endpoint.log" \
    "OMP secondmate helper mismatch created an endpoint"
  pass "OMP secondmates trust the branch extension only with its exact helper closure"
}

test_pi_signed_persistent_secondmate_uses_pi_extensions_and_identity() {
  local rec id sm out status launch
  id=$(profile_id profile-pi-signed-secondmate-z8d)
  rec=$(make_spawn_case profile-pi-signed-secondmate codex "$id")
  read_case_record "$rec"
  printf '%s\n' pi-signed > "$HOME_DIR/config/secondmate-harness"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"
  sm=$(cd "$sm" && pwd -P)

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "pi-signed persistent secondmate spawn should succeed"
  assert_contains "$out" "spawned $id harness=pi-signed kind=secondmate" \
    "pi-signed secondmate spawn did not preserve its runtime identity"
  assert_meta_profile "$HOME_DIR/state/$id.meta" pi-signed default default
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "FM_PI_HARNESS=pi-signed exec pi-signed -e '$sm/.pi/extensions/fm-primary-turnend-guard.ts' -e '$sm/.pi/extensions/fm-primary-pi-watch.ts'" \
    "pi-signed secondmate did not share Pi's primary extension launch shape"
  pass "pi-signed is a distinct persistent secondmate runtime with shared Pi supervision semantics"
}

test_batch_forwards_shared_profile_flags() {
  local rec id1 id2 out status
  id1=profile-batch-a-z9
  id2=profile-batch-b-z10
  rec=$(make_spawn_case profile-batch claude "$id1" "$id2")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"

  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness codex --model gpt-5 --effort high)
  status=$?
  expect_code 0 "$status" "batch spawn with shared profile flags should succeed"
  assert_contains "$out" "spawned $id1 harness=codex" "first batch task did not use shared harness"
  assert_contains "$out" "spawned $id2 harness=codex" "second batch task did not use shared harness"
  assert_meta_profile "$HOME_DIR/state/$id1.meta" codex gpt-5 high
  assert_meta_profile "$HOME_DIR/state/$id2.meta" codex gpt-5 high
  pass "batch dispatch forwards shared --harness, --model, and --effort to every pair"
}

test_batch_forwards_omp_prewalk_target() {
  local rec id1 id2 out status target
  id1=$(profile_id profile-batch-prewalk-a-z11)
  id2=$(profile_id profile-batch-prewalk-b-z12)
  rec=$(make_spawn_case profile-batch-prewalk omp "$id1" "$id2")
  read_case_record "$rec"
  target=openai-codex/gpt-5.6-luna:xhigh
  export FM_TEST_OMP_DYNAMIC_ACK=1
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" \
    "$id1=$PROJ_DIR" "$id2=$PROJ_DIR" --harness omp \
    --model openai-codex/gpt-5.6-luna --effort xhigh --prewalk-into "$target")
  status=$?
  unset FM_TEST_OMP_DYNAMIC_ACK
  expect_code 0 "$status" "batch OMP spawn with a shared Prewalk target should succeed"
  assert_contains "$out" "spawned $id1 harness=omp" "first batch task did not use OMP"
  assert_contains "$out" "spawned $id2 harness=omp" "second batch task did not use OMP"
  assert_grep "prewalk_into=$target" "$HOME_DIR/state/$id1.meta" \
    "first batch task did not record the shared Prewalk target"
  assert_grep "prewalk_into=$target" "$HOME_DIR/state/$id2.meta" \
    "second batch task did not record the shared Prewalk target"
  [ "$(grep -Fc -- "--prewalk" "$LAUNCH_LOG")" = 2 ] \
    || fail "batch OMP launch did not forward the native Prewalk target exactly twice"
  pass "batch dispatch forwards the shared OMP Prewalk target to every pair"
}

test_claude_forwards_firstmate_config_dir_when_set() {
  local rec id out status launch
  id=$(profile_id profile-claude-cfgdir-z17)
  rec=$(make_spawn_case profile-claude-cfgdir claude "$id")
  read_case_record "$rec"

  out=$(FM_TEST_CLAUDE_CONFIG_DIR="/opt/test/claude-work" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn with CLAUDE_CONFIG_DIR set should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "CLAUDE_CONFIG_DIR='/opt/test/claude-work' CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false exec claude" \
    "claude launch did not forward firstmate's CLAUDE_CONFIG_DIR to the crewmate pane"
  pass "claude forwards firstmate's CLAUDE_CONFIG_DIR so the crewmate uses the same credential store"
}

test_claude_omits_config_dir_prefix_when_unset() {
  local rec id out status launch
  id=$(profile_id profile-claude-nocfgdir-z18)
  rec=$(make_spawn_case profile-claude-nocfgdir claude "$id")
  read_case_record "$rec"

  # run_spawn pins CLAUDE_CONFIG_DIR empty by default, exercising the single-store
  # default path where fm-spawn adds no prefix.
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "claude spawn without CLAUDE_CONFIG_DIR should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "CLAUDE_CONFIG_DIR=" \
    "claude launch must not add a config-dir prefix when firstmate has no CLAUDE_CONFIG_DIR set"
  pass "claude omits the config-dir prefix when firstmate runs with the single-store default"
}

test_claude_root_sandbox_launch_is_unattended() {
  local rec id out status launch sandbox_home project_key
  id=$(profile_id profile-claude-root-sandbox-z18b)
  rec=$(make_spawn_case profile-claude-root-sandbox claude "$id")
  read_case_record "$rec"
  sandbox_home="$CASE_DIR/account-home"
  mkdir -p "$sandbox_home"

  out=$(FM_TEST_HOME_OVERRIDE="$sandbox_home" FM_TEST_IS_SANDBOX=1 \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "sandboxed Claude spawn should succeed"$'\n'"$out"$'\n'"$(cat "$LAUNCH_LOG")"
  launch=$(cat "$LAUNCH_LOG")
  assert_contains "$launch" "IS_SANDBOX=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false exec claude" \
    "sandboxed Claude launch did not carry the root bypass marker into the pane"
  project_key=$(cd "$WT_DIR" && pwd -P)
  jq -e --arg project "$project_key" '
    .hasCompletedOnboarding == true
    and .projects[$project].hasTrustDialogAccepted == true
    and .projects[$project].hasCompletedProjectOnboarding == true
  ' "$sandbox_home/.claude.json" >/dev/null \
    || fail "sandboxed Claude spawn did not pre-accept the isolated project trust/onboarding prompts"
  jq -e '
    .skipDangerousModePermissionPrompt == true
    and .attribution.commit == ""
    and .attribution.pr == ""
    and .attribution.sessionUrl == false
  ' "$sandbox_home/.claude/settings.json" >/dev/null \
    || fail "sandboxed Claude spawn did not pre-accept bypass mode and disable attribution"
  pass "sandboxed Claude launches carry IS_SANDBOX and preseed every first-run prompt"
}

test_non_claude_harness_ignores_config_dir() {
  local rec id out status launch
  id=$(profile_id profile-codex-nocfgdir-z19)
  rec=$(make_spawn_case profile-codex-nocfgdir codex "$id")
  read_case_record "$rec"

  out=$(FM_TEST_CLAUDE_CONFIG_DIR="/opt/test/claude-work" \
    run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR")
  status=$?
  expect_code 0 "$status" "codex spawn with CLAUDE_CONFIG_DIR set should succeed"
  launch=$(cat "$LAUNCH_LOG")
  assert_not_contains "$launch" "CLAUDE_CONFIG_DIR=" \
    "non-claude harness launch must not receive the claude-specific config-dir prefix"
  pass "non-claude harnesses do not receive the claude CLAUDE_CONFIG_DIR prefix"
}

test_active_dispatch_profile_does_not_block_secondmate_launch() {
  local rec id sm out status
  id=$(profile_id profile-secondmate-z16)
  rec=$(make_spawn_case profile-secondmate codex "$id")
  read_case_record "$rec"
  enable_dispatch_profile "$HOME_DIR"
  sm="$CASE_DIR/secondmate-home"
  make_seeded_secondmate_home "$sm" "$id"

  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate)
  status=$?
  expect_code 0 "$status" "secondmate spawn should be exempt from the dispatch-profile explicit harness requirement"
  assert_contains "$out" "spawned $id harness=codex kind=secondmate" "secondmate launch did not use secondmate harness resolution"
  assert_grep "kind=secondmate" "$HOME_DIR/state/$id.meta" "secondmate meta missing kind=secondmate"
  assert_meta_profile "$HOME_DIR/state/$id.meta" codex default default
  pass "active crew-dispatch profile does not block secondmate launches"
}

test_no_profile_keeps_claude_profile_defaults
test_relative_home_overrides_launch_with_absolute_cross_process_paths
test_home_defaults_preserve_absolute_or_resolve_relative_paths
test_absolute_override_spelling_is_preserved_in_launch_paths
test_unresolvable_relative_overrides_fail_loudly
test_active_dispatch_profile_requires_explicit_harness_for_ship
test_active_dispatch_profile_requires_explicit_harness_for_scout
test_active_dispatch_profile_allows_explicit_harness
test_active_dispatch_profile_allows_positional_harness
test_active_dispatch_profile_allows_raw_launch_command
test_recorded_dispatch_selection_refuses_conflicting_flags
test_recorded_dispatch_selection_allows_matching_flags_and_unset_effort
test_recorded_dispatch_selection_override_records_reason
test_recorded_dispatch_selection_refuses_raw_launch_without_override
test_non_clear_dispatch_records_keep_the_manual_intake
test_malformed_dispatch_record_refuses
test_batch_checks_each_task_against_its_own_record
test_raw_omp_spellings_refuse_before_raw_execution
test_ambiguous_raw_omp_spellings_refuse_before_raw_execution
test_raw_non_omp_launches_keep_their_existing_escape_hatch
test_raw_non_omp_launches_bypass_pane_aliases_and_functions
test_raw_non_omp_launches_preserve_plain_assignments
test_raw_non_omp_command_p_launches_its_direct_target
test_raw_non_omp_command_p_launches_an_absolute_target
test_raw_non_omp_command_p_launches_a_relative_target
test_raw_command_path_symlinked_to_omp_refuses_before_raw_execution
test_raw_bare_target_symlinked_to_omp_refuses_before_raw_execution
test_raw_bare_target_with_canonical_omp_identity_refuses_before_raw_execution
test_raw_bare_target_with_effective_path_omp_identity_refuses_before_raw_execution
test_raw_bare_target_hardlinked_to_omp_refuses_before_raw_execution
test_raw_dynamic_loader_wrapper_refuses_before_raw_execution
test_raw_busybox_wrapper_refuses_before_raw_execution
test_raw_hardlinked_wrapper_refuses_before_raw_execution
test_raw_git_wrapper_refuses_before_raw_execution
test_raw_tar_wrapper_refuses_before_raw_execution
test_raw_sed_wrapper_refuses_before_raw_execution
test_raw_man_wrapper_refuses_before_raw_execution
test_raw_terminal_multiplexer_wrapper_refuses_before_raw_execution
test_raw_command_p_effective_path_wrapper_refuses_before_raw_execution
test_raw_shebang_wrapper_refuses_before_raw_execution
test_raw_native_non_omp_target_preserves_raw_compatibility
test_raw_absolute_wrapper_refuses_before_raw_execution
test_raw_non_omp_command_p_bypasses_pane_command_function
test_raw_non_omp_command_p_preserves_path_assignment
test_claude_threads_model_and_effort
test_codex_threads_model_and_effort
test_codex_omits_invalid_max_effort
test_grok_threads_model_and_reasoning_effort
test_grok_omits_invalid_max_reasoning_effort
test_grok_omits_invalid_xhigh_reasoning_effort
test_opencode_threads_model_and_ignores_effort_axis
test_pi_threads_model_and_max_effort
test_pi_signed_threads_shared_pi_profile_and_preserves_identity
test_pi_signed_missing_binary_refuses_before_endpoint_or_metadata
test_omp_threads_exact_identity_model_and_every_thinking_level
test_omp_threads_account_lane_model
test_omp_broker_env_uses_mode_600_file_without_exposing_bearer
test_secondmate_descendant_omp_inherits_complete_broker_pair
test_omp_prewalk_threads_native_target_and_metadata
test_recorded_dispatch_selection_carries_prewalk_and_quota_evidence
test_omp_unusable_prewalk_target_keeps_full_starting_model_trajectory
test_omp_prewalk_accepts_colon_selector_from_launch_worktree_catalog
test_omp_prewalk_fallback_omits_unsupported_disable_flag
test_omp_valid_prewalk_does_not_require_disable_flag
test_omp_unsafe_fallback_refuses_before_endpoint
test_omp_prewalk_live_runtime_refusal_preserves_lease
test_omp_prewalk_premetadata_failure_cleans_endpoint_and_lease
test_omp_prewalk_ambiguous_herdr_creation_preserves_lease
test_ordinary_herdr_partial_create_preserves_response_known_pane
test_omp_prewalk_partial_create_cleans_response_known_pane
test_omp_prewalk_ambiguous_herdr_projection_preserves_lease
test_ordinary_herdr_ambiguous_reclaim_keeps_flat_fallback
test_non_omp_prewalk_refuses_without_changing_normal_claude_launch
test_omp_herdr_worker_and_scout_launch_with_exact_identity_and_ack
test_omp_refuses_unverified_backends_before_endpoint_creation
test_herdr_launch_refuses_after_nested_shell_timeout
test_herdr_spawn_uses_acquisition_owned_worktree_handoff
test_omp_scout_uses_external_turn_extension
test_omp_worker_doorbell_observes_turns_and_recovers_parked_steer
test_omp_worker_extension_gates_ready_on_doorbell_activation
test_omp_spawn_requires_doorbell_handshake
test_launch_probe_refuses_blocked_pane_with_visible_tail
test_launch_artifacts_reject_untrusted_directories
test_launch_script_write_failure_refuses_partial_output
test_typed_launch_line_is_short_private_script_invocation
test_doorbell_timeout_diagnoses_pane_tail_and_setup_hint_branches
test_nested_shell_blocked_after_treehouse_handoff_refuses
test_omp_whitespace_identity_paths_refuse_before_endpoint
test_omp_missing_binary_or_capability_refuses_before_endpoint_and_metadata
test_omp_launch_requires_observable_turn_start_acknowledgement
test_omp_herdr_unacked_launch_cleans_owned_endpoint_worktree_and_artifacts
test_omp_herdr_refused_close_preserves_worktree_and_artifacts
test_omp_ack_cleanup_preserves_artifacts_when_ownership_changes
test_omp_refuses_tracked_project_extensions_without_opt_in
test_omp_allows_tracked_project_extensions_with_audited_opt_in
test_omp_project_without_tracked_extensions_is_unchanged
test_non_omp_ignores_tracked_project_extensions
test_omp_refuses_tracked_settings_extension_roots
test_omp_refuses_tracked_extension_directory_symlinks
test_omp_root_symlink_uses_shared_opt_in_boundary
test_omp_ignores_hidden_direct_extension_files
test_omp_ignores_unusable_settings_extension_entries
test_omp_ignores_unsupported_root_extension_manifest
test_omp_does_not_trust_copied_primary_adapter_in_projects
test_omp_secondmate_inspects_staged_live_extensions
test_omp_secondmate_rejects_modified_branch_helper
test_pi_signed_persistent_secondmate_uses_pi_extensions_and_identity
test_batch_forwards_shared_profile_flags
test_batch_forwards_omp_prewalk_target
test_claude_forwards_firstmate_config_dir_when_set
test_claude_omits_config_dir_prefix_when_unset
test_claude_root_sandbox_launch_is_unattended
test_non_claude_harness_ignores_config_dir
test_active_dispatch_profile_does_not_block_secondmate_launch

echo "# all fm-spawn-dispatch-profile tests passed"
