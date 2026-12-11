#!/usr/bin/env bash
# tests/fm-omp-secondmate.test.sh - persistent OMP secondmate launch, exact
# durable-session selection, duplicate-safe recovery, and abort preservation.
# shellcheck disable=SC2119,SC2120  # optional env arguments are fixture controls
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-primary-watch-version-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/../bin/fm-primary-watch-version-lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-$PATH}
TMP_ROOT=$(fm_test_tmproot fm-omp-secondmate)
TASK_ID="omp-sm-$$"
WINDOW_NAME="fm-$TASK_ID"
PIDS=()
cleanup() {
  local pid
  for pid in "${PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$TMP_ROOT" "/tmp/fm-$TASK_ID"
}
trap cleanup EXIT

resolve_staged_omp_launch() { # <typed invocation> -> prints staged script content
  local invocation=$1 script quote
  quote=$(printf '\x27')
  case "$invocation" in
    "/bin/bash "*"$quote") : ;;
    *) fail "expected a staged launch invocation" ;;
  esac
  script=${invocation#/bin/bash }
  script=${script#"$quote"}
  script=${script%"$quote"}
  [ -f "$script" ] || fail "staged launch script is missing"
  cat "$script"
}

setup_case() { # <name>
  rm -rf "/tmp/fm-$TASK_ID"
  CASE="$TMP_ROOT/$1"
  MAIN_STATE="$CASE/main-state"
  MAIN_DATA="$CASE/main-data"
  MAIN_CONFIG="$CASE/main-config"
  MAIN_PROJECTS="$CASE/main-projects"
  HOME_DIR="$CASE/secondmate-home"
  FAKEBIN="$CASE/fakebin"
  TMUX_LOG="$CASE/tmux.log"
  HERDR_LOG="$CASE/herdr.log"
  LAUNCH_LOG="$CASE/launch"
  WINDOW_FLAG="$CASE/window"
  RETIRED_FLAG="$CASE/retired"
  mkdir -p "$MAIN_STATE" "$MAIN_DATA/$TASK_ID" "$MAIN_CONFIG" "$MAIN_PROJECTS" \
    "$HOME_DIR/.omp/extensions/lib" "$HOME_DIR/state" "$HOME_DIR/config" "$HOME_DIR/data" "$HOME_DIR/projects" "$FAKEBIN" "$CASE/tmp"
  : > "$HERDR_LOG"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$HOME_DIR/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$HOME_DIR/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$HOME_DIR/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/AGENTS.md" "$HOME_DIR/AGENTS.md"
  ln -s "$ROOT/bin" "$HOME_DIR/bin"
  printf '%s\n' "$TASK_ID" > "$HOME_DIR/.fm-secondmate-home"
  printf 'OMP secondmate test charter.\n' > "$MAIN_DATA/$TASK_ID/brief.md"
  printf 'omp test/model low\n' > "$MAIN_CONFIG/secondmate-harness"
  printf 'pi\n' > "$MAIN_CONFIG/crew-harness"
  git -C "$HOME_DIR" init -q
  git -C "$HOME_DIR" config user.name fmtest
  git -C "$HOME_DIR" config user.email fmtest@example.com
  printf 'home\n' > "$HOME_DIR/README.md"
  git -C "$HOME_DIR" add README.md .omp/extensions/fm-primary-omp.ts \
    .omp/extensions/lib/fm-branch-dispatch.ts .omp/extensions/lib/fm-async-exec.ts .omp/extensions/lib/fm-task-inbox-doorbell.ts
  git -C "$HOME_DIR" commit -qm init

  cat > "$FAKEBIN/omp" <<'JS'
#!/usr/bin/env bun
if (process.argv.includes("--hold")) {
  setInterval(() => {}, 60_000);
} else if (process.argv[2] === "models" && process.argv.includes("--json")) {
  console.log(JSON.stringify({models: [
    {selector: "test/model", thinking: ["low", "medium", "high", "xhigh"]},
    {selector: "test/finish", thinking: ["low", "medium", "high", "xhigh"]}
  ]}));
} else if (process.env.FM_TEST_OMP_FIRST_TURN) {
  if (process.env.FM_TEST_REQUIRE_SETUP_BYPASS === "1" && process.env.OMP_SKIP_SETUP !== "1") {
    process.stderr.write("interactive setup wizard would block\n");
    process.exit(42);
  }
  require("node:fs").writeFileSync(process.env.FM_TEST_OMP_FIRST_TURN, "first-turn\n");
  if (process.env.FM_TEST_OMP_EXEC_LOG) require("node:fs").writeFileSync(process.env.FM_TEST_OMP_EXEC_LOG, `${process.argv[1]}\n${process.env.FM_OMP_BUN}\n${process.env.FM_OMP_BIN}\n`);
} else if (process.env.FM_TEST_OMP_EXEC_LOG && process.argv[2] !== "--help") {
  require("node:fs").writeFileSync(process.env.FM_TEST_OMP_EXEC_LOG, `${process.argv[1]}\n${process.env.FM_OMP_BUN}\n${process.env.FM_OMP_BIN}\n`);
} else console.log(`OMP 17.2.11
--model=provider/id
--thinking=level
--auto-approve
--approval-mode=mode
--extension=path
--session-dir=path
--resume=path
--config=path
--prewalk native switch
--prewalk-into=<value>
--no-prewalk`);
JS
  chmod +x "$FAKEBIN/omp"
  TEST_OMP_BIN=$(fm_test_realpath "$FAKEBIN/omp")
  # A Node symlink supplies the fixture's Bun launch boundary without making
  # the portable deterministic lane depend on a host OMP/Bun installation.
  TEST_OMP_BUN=$(fm_test_realpath "$(command -v node)")
  ln -sf "$TEST_OMP_BUN" "$FAKEBIN/bun"
  "$TEST_OMP_BUN" "$TEST_OMP_BIN" --hold &
  AGENT_PID=$!
  PIDS+=("$AGENT_PID")

  cat > "$FAKEBIN/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "-p 987654 -o stat=") printf '%s\n' S ;;
  "-axo pid=,ppid=") /usr/bin/ps "$@"; printf '%s\n' '987654 1' ;;
  *"tpgid="*"$FM_TEST_AGENT_PID"*) printf '%s\n' "$FM_TEST_AGENT_PID" ;;
  *"args="*"$FM_TEST_AGENT_PID"*) printf '%s %s --auto-approve\n' "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" ;;
  *) exec /usr/bin/ps "$@" ;;
esac
SH
  chmod +x "$FAKEBIN/ps"

  cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%q ' "$@" >> "$FM_TEST_TMUX_LOG"
printf '\n' >> "$FM_TEST_TMUX_LOG"
cmd=${1:-}
shift || true
case "$cmd" in
  has-session|new-session|set-window-option|select-window) exit 0 ;;
  list-windows)
    if [ "${FM_TEST_STATE_MODE:-}" = unreadable ]; then
      printf 'permission denied\n' >&2
      exit 1
    fi
    [ -f "$FM_TEST_WINDOW_FLAG" ] && printf '%s\n' "$FM_TEST_WINDOW_NAME"
    ;;
  new-window)
    : > "$FM_TEST_WINDOW_FLAG"
    printf '@1\n'
    ;;
  display-message)
    case "$*" in
      *pane_current_command*)
        case "${FM_TEST_STATE_MODE:-live}" in
          ambiguous) printf 'node\n' ;;
          dead) [ -f "$FM_TEST_RETIRED_FLAG" ] && printf 'omp\n' || printf 'bash\n' ;;
          *) printf 'omp\n' ;;
        esac
        ;;
      *pane_pid*) printf '%s\n' "$FM_TEST_AGENT_PID" ;;
      *pane_current_path*) printf '%s\n' "$FM_TEST_HOME" ;;
      *'#S'*) printf 'firstmate\n' ;;
      *) printf '%%1\n' ;;
    esac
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
    args=("$@")
    for ((i=0; i<${#args[@]}; i++)); do
      if [ "${args[$i]}" = -l ] && [ $((i + 1)) -lt ${#args[@]} ]; then
        printf '%s\n' "${args[$((i + 1))]}" > "$FM_TEST_LAUNCH_LOG"
        if [ "${FM_TEST_EXECUTE_LAUNCH:-0}" = 1 ] && [ -n "${FM_TEST_LAUNCH_EXEC_LOG:-}" ]; then
          if [ "${FM_TEST_REMOVE_OMP_BUN_BEFORE_EXEC:-0}" = 1 ]; then
            rm -f "${FM_TEST_OMP_BUN_LOOKUP:?}"
          fi
          if [ -n "${FM_TEST_LAUNCH_CWD:-}" ]; then
            (cd "$FM_TEST_LAUNCH_CWD" && bash -c "$(cat "$FM_TEST_LAUNCH_LOG")") > "$FM_TEST_LAUNCH_EXEC_LOG" 2>&1 || exit 1
          else
            bash -c "$(cat "$FM_TEST_LAUNCH_LOG")" > "$FM_TEST_LAUNCH_EXEC_LOG" 2>&1 || exit 1
          fi
        fi
      fi
    done
    if [ "${args[${#args[@]}-1]:-}" = Enter ] && [ -s "$FM_TEST_LAUNCH_LOG" ]; then
      if [ "${FM_TEST_BROKEN_ACK:-0}" = 1 ]; then
        # The aborted generation's leftovers: a session pointer naming a file
        # that never existed, marker and lock recording a dead pid, and the
        # generation's own doorbell, turn-start, and readiness markers.
        broken=$( { sleep 0.05 & echo "$!"; wait; } 2>/dev/null )
        mkdir -p "$FM_TEST_HOME/state/omp-sessions"
        if [ "${FM_TEST_ORPHAN_POINTER:-}" != unchanged ]; then
          printf '%s\n' "$FM_TEST_HOME/state/omp-sessions/ghost-never-existed.jsonl" > "$FM_TEST_HOME/state/.omp-session"
        fi
        if [ -n "${FM_TEST_ORPHAN_POINTER:-}" ] && [ "$FM_TEST_ORPHAN_POINTER" != unchanged ]; then
          printf '{"type":"session"}\n' > "$FM_TEST_HOME/state/omp-sessions/orphan.jsonl"
          case "$FM_TEST_ORPHAN_POINTER" in
            absent) rm -f "$FM_TEST_HOME/state/.omp-session" ;;
            malformed) printf 'truncated' > "$FM_TEST_HOME/state/.omp-session" ;;
            replacement) printf '%s\n' "$FM_TEST_HOME/state/omp-sessions/orphan.jsonl" > "$FM_TEST_HOME/state/.omp-session" ;;
          esac
        fi
        if [ "${FM_TEST_MALFORMED_GENERATION:-0}" = 1 ]; then
          printf 'truncated-marker\n' > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
        else
          version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$1/.omp/extensions/fm-primary-omp.ts" "$1"' _ "$FM_TEST_HOME")
          printf '%s\n%s\n%s\n%s\n' "$version" "$broken" "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
        fi
        : > "$FM_TEST_OMP_DOORBELL_READY"
        mkdir -p "$FM_TEST_OMP_DOORBELL_READY.requests"
        : > "$FM_TEST_OMP_DOORBELL_READY.requests/request.1"
        : > "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.omp-started"
        : > "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.omp-ready"
        if [ "${FM_TEST_MALFORMED_GENERATION:-0}" = 1 ]; then
          printf 'truncated-lock\n' > "$FM_TEST_HOME/state/.lock"
        else
          printf '%s\n' "$broken" > "$FM_TEST_HOME/state/.lock"
        fi
      elif [ "${FM_TEST_SKIP_ACK:-0}" != 1 ]; then
        mkdir -p "$FM_TEST_HOME/state/omp-sessions"
        session="$FM_TEST_HOME/state/omp-sessions/${FM_TEST_ACK_SESSION:-selected.jsonl}"
        printf '{"type":"session"}\n' > "$session"
        printf '%s\n' "$session" > "$FM_TEST_HOME/state/.omp-session"
        version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$1/.omp/extensions/fm-primary-omp.ts" "$1"' _ "$FM_TEST_HOME")
        printf '%s\n%s\n%s\n%s\n' "$version" "$FM_TEST_AGENT_PID" "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
        : > "$FM_TEST_OMP_DOORBELL_READY"
        printf '%s\n' "$FM_TEST_AGENT_PID" > "$FM_TEST_HOME/state/.lock"
        # Keep all but one binding predicate valid, including a real live PID.
        case "${FM_TEST_ACK_FAULT:-}" in
          lock) printf '%s\n' 99999999 > "$FM_TEST_HOME/state/.lock" ;;
          version) sed '1s/.*/sha256:wrong-version/' "$FM_TEST_HOME/state/.omp-primary-extension-loaded" > "$FM_TEST_HOME/state/marker.tmp"
            mv "$FM_TEST_HOME/state/marker.tmp" "$FM_TEST_HOME/state/.omp-primary-extension-loaded" ;;
          pointer) rm -f "$FM_TEST_HOME/state/.omp-session" ;;
          quota|foreign-quota)
            rm -f "$FM_TEST_HOME/state/.lock"
            gen=$(sed -n 's/^spawn_gen=//p' "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.meta")
            journal_pid=$FM_TEST_AGENT_PID
            [ "$FM_TEST_ACK_FAULT" != foreign-quota ] || journal_pid=99999999
            printf '{"version":1,"pid":%s,"errorMessage":"429 Go usage limit exceeded retry-after-ms=363080000"}\n' "$journal_pid" \
              > "/tmp/fm-$FM_TEST_TASK_ID/omp-launch-error.$gen.json"
            ;;
        esac
      fi
    fi
    ;;
  kill-window)
    rm -f "$FM_TEST_WINDOW_FLAG"
    : > "$FM_TEST_RETIRED_FLAG"
    ;;
esac
exit 0
SH
  chmod +x "$FAKEBIN/tmux"

  cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%q ' "$@" >> "$FM_TEST_HERDR_LOG"
printf '\n' >> "$FM_TEST_HERDR_LOG"
cmd=${1:-}
sub=${2:-}
case "$cmd $sub" in
  "status --json")
    printf '%s\n' '{"client":{"version":"0.7.5","protocol":17},"server":{"running":true}}'
    ;;
  "session list")
    printf '%s\n' '{"sessions":[{"name":"fmtest","running":true,"socket_path":"/tmp/fmtest.sock"}]}'
    ;;
  "workspace list")
    printf '{"result":{"workspaces":[{"workspace_id":"w1","label":"2ndmate-%s"}]}}\n' "$FM_TEST_TASK_ID"
    ;;
  "tab list")
    printf '%s\n' '{"result":{"tabs":[]}}'
    ;;
  "tab create")
    : > "$FM_TEST_WINDOW_FLAG"
    printf '%s\n' '{"result":{"tab":{"tab_id":"w1:t2"},"root_pane":{"pane_id":"w1:p2"}}}'
    ;;
  "pane get")
    if [ ! -f "$FM_TEST_WINDOW_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    if [ "${FM_TEST_STATE_MODE:-}" = unreadable ] && [ ! -f "$FM_TEST_RETIRED_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"internal_error"}}' >&2
      exit 1
    fi
    printf '{"result":{"pane":{"pane_id":"w1:p2","foreground_cwd":"%s"}}}\n' "$FM_TEST_HOME"
    ;;
  "pane process-info")
    printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w1:p2","shell_pid":987654,"foreground_process_group_id":987654,"foreground_processes":[{"pid":987654,"name":"fish","argv0":"fish"}]}}}'
    ;;
  "agent get")
    if [ ! -f "$FM_TEST_WINDOW_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    if [ "${FM_TEST_STATE_MODE:-}" = dead ] && [ ! -f "$FM_TEST_RETIRED_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    if [ "${FM_TEST_STATE_MODE:-}" = unreadable ] && [ ! -f "$FM_TEST_RETIRED_FLAG" ]; then
      printf '%s\n' '{"error":{"code":"internal_error"}}' >&2
      exit 1
    fi
    printf '%s\n' '{"result":{"agent":{"agent":"omp","agent_status":"idle"}}}'
    ;;
  "pane run")
    # Honor the spawn prove-execution probe: a ready pane runs it, leaves no
    # agent trace, and never publishes acknowledgement for it.
    case "${4:-}" in
      touch\ */.fm-launch-probe.*)
        _probe_marker=${4#touch }
        _probe_marker=${_probe_marker#\'}
        _probe_marker=${_probe_marker%\'}
        : > "$_probe_marker"
        ;;
      *)
        printf '%s\n' "${4:-}" > "$FM_TEST_LAUNCH_LOG"
        ;;
    esac
    case "${4:-}" in
      touch\ */.fm-launch-probe.*) : ;;
      *)
    if [ "${FM_TEST_BROKEN_ACK:-0}" = 1 ]; then
      broken=$( { sleep 0.05 & echo "$!"; wait; } 2>/dev/null )
      mkdir -p "$FM_TEST_HOME/state/omp-sessions"
      if [ "${FM_TEST_ORPHAN_POINTER:-}" != unchanged ]; then
          printf '%s\n' "$FM_TEST_HOME/state/omp-sessions/ghost-never-existed.jsonl" > "$FM_TEST_HOME/state/.omp-session"
        fi
        if [ -n "${FM_TEST_ORPHAN_POINTER:-}" ] && [ "$FM_TEST_ORPHAN_POINTER" != unchanged ]; then
          printf '{"type":"session"}\n' > "$FM_TEST_HOME/state/omp-sessions/orphan.jsonl"
          case "$FM_TEST_ORPHAN_POINTER" in
            absent) rm -f "$FM_TEST_HOME/state/.omp-session" ;;
            malformed) printf 'truncated' > "$FM_TEST_HOME/state/.omp-session" ;;
            replacement) printf '%s\n' "$FM_TEST_HOME/state/omp-sessions/orphan.jsonl" > "$FM_TEST_HOME/state/.omp-session" ;;
          esac
        fi
      version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$1/.omp/extensions/fm-primary-omp.ts" "$1"' _ "$FM_TEST_HOME")
      printf '%s\n%s\n%s\n%s\n' "$version" "$broken" "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
      : > "$FM_TEST_OMP_DOORBELL_READY"
      mkdir -p "$FM_TEST_OMP_DOORBELL_READY.requests"
      : > "$FM_TEST_OMP_DOORBELL_READY.requests/request.1"
      : > "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.omp-started"
      : > "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.omp-ready"
      printf '%s\n' "$broken" > "$FM_TEST_HOME/state/.lock"
    elif [ "${FM_TEST_SKIP_ACK:-0}" != 1 ]; then
      mkdir -p "$FM_TEST_HOME/state/omp-sessions"
      session="$FM_TEST_HOME/state/omp-sessions/${FM_TEST_ACK_SESSION:-selected.jsonl}"
      printf '{"type":"session"}\n' > "$session"
      printf '%s\n' "$session" > "$FM_TEST_HOME/state/.omp-session"
      version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$1/.omp/extensions/fm-primary-omp.ts" "$1"' _ "$FM_TEST_HOME")
      printf '%s\n%s\n%s\n%s\n' "$version" "$FM_TEST_AGENT_PID" "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
      : > "$FM_TEST_OMP_DOORBELL_READY"
      printf '%s\n' "$FM_TEST_AGENT_PID" > "$FM_TEST_HOME/state/.lock"
    fi
      ;;
    esac
    ;;
  "pane send-text")
    printf '%s\n' "${4:-}" > "$FM_TEST_LAUNCH_LOG"
    ;;
  "pane send-keys")
    if [ "${4:-}" = enter ] && [ -s "$FM_TEST_LAUNCH_LOG" ]; then
      if [ "${FM_TEST_BROKEN_ACK:-0}" = 1 ]; then
        broken=$( { sleep 0.05 & echo "$!"; wait; } 2>/dev/null )
        mkdir -p "$FM_TEST_HOME/state/omp-sessions"
        if [ "${FM_TEST_ORPHAN_POINTER:-}" != unchanged ]; then
          printf '%s\n' "$FM_TEST_HOME/state/omp-sessions/ghost-never-existed.jsonl" > "$FM_TEST_HOME/state/.omp-session"
        fi
        if [ -n "${FM_TEST_ORPHAN_POINTER:-}" ] && [ "$FM_TEST_ORPHAN_POINTER" != unchanged ]; then
          printf '{"type":"session"}\n' > "$FM_TEST_HOME/state/omp-sessions/orphan.jsonl"
          case "$FM_TEST_ORPHAN_POINTER" in
            absent) rm -f "$FM_TEST_HOME/state/.omp-session" ;;
            malformed) printf 'truncated' > "$FM_TEST_HOME/state/.omp-session" ;;
            replacement) printf '%s\n' "$FM_TEST_HOME/state/omp-sessions/orphan.jsonl" > "$FM_TEST_HOME/state/.omp-session" ;;
          esac
        fi
        version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$1/.omp/extensions/fm-primary-omp.ts" "$1"' _ "$FM_TEST_HOME")
        printf '%s\n%s\n%s\n%s\n' "$version" "$broken" "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
        : > "$FM_TEST_OMP_DOORBELL_READY"
        mkdir -p "$FM_TEST_OMP_DOORBELL_READY.requests"
        : > "$FM_TEST_OMP_DOORBELL_READY.requests/request.1"
        : > "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.omp-started"
        : > "${FM_TEST_OMP_DOORBELL_READY%.omp-doorbell-ready}.omp-ready"
        printf '%s\n' "$broken" > "$FM_TEST_HOME/state/.lock"
      elif [ "${FM_TEST_SKIP_ACK:-0}" != 1 ]; then
        mkdir -p "$FM_TEST_HOME/state/omp-sessions"
        session="$FM_TEST_HOME/state/omp-sessions/${FM_TEST_ACK_SESSION:-selected.jsonl}"
        printf '{"type":"session"}\n' > "$session"
        printf '%s\n' "$session" > "$FM_TEST_HOME/state/.omp-session"
        version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$1/.omp/extensions/fm-primary-omp.ts" "$1"' _ "$FM_TEST_HOME")
        printf '%s\n%s\n%s\n%s\n' "$version" "$FM_TEST_AGENT_PID" "$FM_TEST_OMP_BUN" "$FM_TEST_OMP_BIN" > "$FM_TEST_HOME/state/.omp-primary-extension-loaded"
        : > "$FM_TEST_OMP_DOORBELL_READY"
        printf '%s\n' "$FM_TEST_AGENT_PID" > "$FM_TEST_HOME/state/.lock"
      fi
    fi
    ;;
  "pane close")
    # FM_TEST_REFUSE_CLOSE reproduces herdr's real refusal shape: the close is
    # declined (the pane stays) while the CLI still exits 0.
    if [ "${FM_TEST_REFUSE_CLOSE:-0}" = 1 ]; then
      exit 0
    fi
    rm -f "$FM_TEST_WINDOW_FLAG"
    : > "$FM_TEST_RETIRED_FLAG"
    ;;
esac
exit 0
SH
  chmod +x "$FAKEBIN/herdr"

  cat > "$FAKEBIN/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_TREEHOUSE_LOG"
exit 1
SH
  chmod +x "$FAKEBIN/treehouse"
  : > "$CASE/treehouse.log"
}

run_spawn() { # [extra env NAME=VALUE ...] [-- <extra spawn args>]
  local -a env_args=() spawn_args=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    env_args+=("$1")
    shift
  done
  if [ "${1:-}" = -- ]; then
    shift
    spawn_args=("$@")
  fi
  env \
    PATH="$FAKEBIN:$BASE_PATH" \
    TMPDIR="$CASE/tmp" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$MAIN_STATE" \
    FM_DATA_OVERRIDE="$MAIN_DATA" \
    FM_CONFIG_OVERRIDE="$MAIN_CONFIG" \
    FM_PROJECTS_OVERRIDE="$MAIN_PROJECTS" \
    FM_BACKEND=tmux \
    FM_TEST_TASK_ID="$TASK_ID" \
    FM_TEST_TMUX_LOG="$TMUX_LOG" \
    FM_TEST_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_TEST_WINDOW_FLAG="$WINDOW_FLAG" \
    FM_TEST_RETIRED_FLAG="$RETIRED_FLAG" \
    FM_TEST_WINDOW_NAME="$WINDOW_NAME" \
    FM_TEST_AGENT_PID="$AGENT_PID" \
    FM_TEST_OMP_BIN="$TEST_OMP_BIN" \
    FM_TEST_OMP_BUN="$TEST_OMP_BUN" \
    FM_TEST_HOME="$HOME_DIR" \
    FM_TEST_OMP_DOORBELL_READY="$MAIN_STATE/$TASK_ID.omp-doorbell-ready" \
    FM_TEST_TREEHOUSE_LOG="$CASE/treehouse.log" \
    FM_TEST_STATE_MODE="${FM_TEST_STATE_MODE:-}" \
    FM_TEST_SKIP_ACK="${FM_TEST_SKIP_ACK:-0}" \
    FM_OMP_SECONDMATE_ACK_POLLS=3 \
    FM_OMP_LAUNCH_ACK_INTERVAL=0.01 \
    "${env_args[@]}" \
    "$ROOT/bin/fm-spawn.sh" "$TASK_ID" "$HOME_DIR" --secondmate "${spawn_args[@]}"
}

run_spawn_herdr() { # [extra env NAME=VALUE ...]
  env \
    PATH="$FAKEBIN:$BASE_PATH" \
    TMPDIR="$CASE/tmp" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$MAIN_STATE" \
    FM_DATA_OVERRIDE="$MAIN_DATA" \
    FM_CONFIG_OVERRIDE="$MAIN_CONFIG" \
    FM_PROJECTS_OVERRIDE="$MAIN_PROJECTS" \
    FM_BACKEND=herdr \
    HERDR_SESSION=fmtest \
    FM_TEST_HERDR_LOG="$HERDR_LOG" \
    FM_TEST_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_TEST_WINDOW_FLAG="$WINDOW_FLAG" \
    FM_TEST_RETIRED_FLAG="$RETIRED_FLAG" \
    FM_TEST_AGENT_PID="$AGENT_PID" \
    FM_TEST_OMP_BIN="$TEST_OMP_BIN" \
    FM_TEST_OMP_BUN="$TEST_OMP_BUN" \
    FM_TEST_HOME="$HOME_DIR" \
    FM_TEST_OMP_DOORBELL_READY="$MAIN_STATE/$TASK_ID.omp-doorbell-ready" \
    FM_TEST_TASK_ID="$TASK_ID" \
    FM_TEST_TREEHOUSE_LOG="$CASE/treehouse.log" \
    FM_TEST_STATE_MODE="${FM_TEST_STATE_MODE:-}" \
    FM_TEST_SKIP_ACK="${FM_TEST_SKIP_ACK:-0}" \
    FM_OMP_SECONDMATE_ACK_POLLS=3 \
    FM_OMP_LAUNCH_ACK_INTERVAL=0.01 \
    "$@" \
    "$ROOT/bin/fm-spawn.sh" "$TASK_ID" "$HOME_DIR" --secondmate
}

count_new_windows() {
  # shellcheck disable=SC2126  # wc keeps a zero count readable when grep finds none
  grep '^new-window ' "$TMUX_LOG" 2>/dev/null | wc -l | tr -d '[:space:]'
}

write_meta() {
  cat > "$MAIN_STATE/$TASK_ID.meta" <<EOF_META
window=firstmate:$WINDOW_NAME
endpoint_task_id=$TASK_ID
worktree=$HOME_DIR
project=$HOME_DIR
harness=omp
model=test/model
effort=low
kind=secondmate
home=$HOME_DIR
omp_bin=$TEST_OMP_BIN
omp_bun=$TEST_OMP_BUN
backend=tmux
EOF_META
}

write_herdr_meta() {
  cat > "$MAIN_STATE/$TASK_ID.meta" <<EOF_META
window=fmtest:w1:p2
endpoint_task_id=$TASK_ID
worktree=$HOME_DIR
project=$HOME_DIR
harness=omp
model=test/model
effort=low
kind=secondmate
home=$HOME_DIR
omp_bin=$TEST_OMP_BIN
omp_bun=$TEST_OMP_BUN
backend=herdr
herdr_session=fmtest
herdr_workspace_id=w1
herdr_tab_id=w1:t2
herdr_pane_id=w1:p2
EOF_META
}

test_herdr_launch_exact_resume_recovery_and_abort() {
  local out selected before token_file launch launch_invocation
  setup_case herdr-launch

  out=$(run_spawn_herdr 2>&1) || fail "fresh OMP Herdr secondmate spawn failed: $out"
  launch_invocation=$(cat "$LAUNCH_LOG")
  launch=$(resolve_staged_omp_launch "$launch_invocation")
  assert_contains "$launch_invocation" "/bin/bash '" \
    "OMP Herdr secondmate launch did not stage its Bash-owned script invocation"
  # shellcheck disable=SC2016 # The literal expansion must never reach the pane shell.
  assert_not_contains "$launch" '${PATH:+' \
    "OMP Herdr secondmate launch exposed POSIX parameter expansion to the pane shell"
  assert_not_contains "$launch" "'$TEST_OMP_BUN' '$TEST_OMP_BIN'" \
    "OMP Herdr secondmate launch routed the selected executable through Bun"
  assert_not_contains "$launch" "--config" "OMP Herdr secondmate primary launch received the worker overlay"
  assert_not_contains "$launch" "COMPACT_ADVISER_DISABLE" "OMP Herdr secondmate primary launch received the compact-adviser switch"
  assert_not_contains "$(cat "$HERDR_LOG")" "COMPACT_ADVISER_DISABLE" "OMP Herdr secondmate pane received the compact-adviser switch"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'harness=omp' "OMP Herdr secondmate identity was not exact"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'backend=herdr' "OMP Herdr secondmate backend was not recorded"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'herdr_pane_id=w1:p2' "OMP Herdr secondmate exact pane was not recorded"
  selected="$HOME_DIR/state/omp-sessions/selected.jsonl"
  [ -f "$selected" ] || fail "OMP Herdr secondmate acknowledgement did not create its selected durable session"

  rm -f "$WINDOW_FLAG" "$HOME_DIR/state/.omp-primary-extension-loaded" "$HOME_DIR/state/.lock"
  : > "$LAUNCH_LOG"
  out=$(FM_TEST_STATE_MODE=missing run_spawn_herdr 2>&1) || fail "OMP Herdr secondmate exact resume failed: $out"
  launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
  assert_contains "$launch" "--resume" \
    "OMP Herdr secondmate recovery did not request session resume"
  assert_contains "$launch" "$selected" \
    "OMP Herdr secondmate recovery did not resume the pointer-bound exact session"

  setup_case herdr-broker-launch
  token_file="$CASE/omp-auth-broker.token"
  printf '%s' 'dummy_remote_agent_broker_token_789' > "$token_file"
  chmod 600 "$token_file"
  out=$(run_spawn_herdr \
    FM_OMP_AUTH_BROKER_URL=http://127.0.0.1:8765 \
    FM_OMP_AUTH_BROKER_TOKEN_FILE="$token_file" 2>&1) \
    || fail "OMP Herdr secondmate broker launch failed: $out"
  launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
  assert_contains "$launch" "OMP_AUTH_BROKER_URL=" \
    "OMP secondmate agent launch did not receive the pod-loopback broker URL"
  assert_not_contains "$launch" "OMP_AUTH_BROKER_SNAPSHOT_TTL_MS=" \
    "generic OMP broker launch changed snapshot caching"
  assert_contains "$launch" "http://127.0.0.1:8765" \
    "OMP secondmate agent launch did not retain the broker URL"
  assert_contains "$launch" "\$(cat" \
    "OMP secondmate agent launch did not defer bearer expansion to its Bash-owned command wrapper"
  assert_contains "$launch" "FM_OMP_AUTH_BROKER_TOKEN_FILE=" \
    "OMP secondmate agent launch did not retain the safe token-file path for descendants"
  assert_contains "$launch" "$token_file" \
    "OMP secondmate agent launch did not retain the safe token-file path"
  assert_not_contains "$launch" 'dummy_remote_agent_broker_token_789' \
    "OMP secondmate agent launch exposed broker bearer bytes in backend transport"

  setup_case herdr-boat-broker-launch
  token_file="$CASE/omp-auth-broker.token"
  printf '%s' 'dummy_remote_agent_broker_token_789' > "$token_file"
  chmod 600 "$token_file"
  out=$(run_spawn_herdr \
    FM_BOAT_REMOTE_AUTH_DIR="$CASE" \
    FM_OMP_AUTH_BROKER_URL=http://127.0.0.1:8765 \
    FM_OMP_AUTH_BROKER_TOKEN_FILE="$token_file" 2>&1) \
    && fail "OMP Boat launch accepted a missing auth marker"
  assert_contains "$out" 'Boat' "missing Boat marker refusal did not identify Boat"
  assert_contains "$out" 'marker' "missing Boat marker refusal did not identify the marker"
  [ ! -s "$LAUNCH_LOG" ] || fail "missing Boat marker started an agent"
  printf 'boat-auth-v1\n' > "$CASE/boat-auth.marker"
  out=$(run_spawn_herdr \
    FM_BOAT_REMOTE_AUTH_DIR="$CASE" \
    FM_OMP_AUTH_BROKER_URL=http://127.0.0.1:8765 \
    FM_OMP_AUTH_BROKER_TOKEN_FILE="$token_file" 2>&1) \
    || fail "OMP Boat secondmate broker launch failed: $out"
  launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
  assert_contains "$launch" "OMP_AUTH_BROKER_SNAPSHOT_TTL_MS=0" \
    "OMP Boat launch did not disable disk-backed broker snapshot caching"

  setup_case herdr-live-refusal
  write_herdr_meta
  : > "$WINDOW_FLAG"
  before=$(grep -c '^tab create ' "$HERDR_LOG" 2>/dev/null || true)
  out=$(FM_TEST_STATE_MODE=alive run_spawn_herdr 2>&1) && fail "OMP Herdr secondmate accepted a live duplicate"
  assert_contains "$out" 'already has a live agent' "OMP Herdr live duplicate refusal was not actionable"
  [ "$(grep -c '^tab create ' "$HERDR_LOG" 2>/dev/null || true)" = "$before" ] \
    || fail "OMP Herdr live duplicate refusal created another endpoint: $(cat "$HERDR_LOG")"

  setup_case herdr-unreadable-refusal
  write_herdr_meta
  : > "$WINDOW_FLAG"
  out=$(FM_TEST_STATE_MODE=unreadable run_spawn_herdr 2>&1) && fail "OMP Herdr secondmate accepted an unreadable duplicate"
  assert_contains "$out" 'endpoint state is unreadable' "OMP Herdr unreadable duplicate refusal was not actionable"

  setup_case herdr-dead-recovery
  write_herdr_meta
  : > "$WINDOW_FLAG"
  out=$(FM_TEST_STATE_MODE=dead run_spawn_herdr 2>&1) || fail "dead OMP Herdr secondmate did not recover: $out"
  assert_contains "$(cat "$HERDR_LOG")" 'pane close w1:p2' "dead OMP Herdr endpoint was not retired"
  assert_contains "$(cat "$HERDR_LOG")" 'tab create' "dead OMP Herdr secondmate was not relaunched"

  setup_case herdr-abort
  printf 'preserve me\n' > "$HOME_DIR/state/sentinel"
  out=$(FM_TEST_SKIP_ACK=1 run_spawn_herdr 2>&1) && fail "OMP Herdr secondmate launch unexpectedly succeeded without acknowledgement"
  assert_contains "$out" 'persistent home' "OMP Herdr acknowledgement failure did not preserve its home contract"
  [ -f "$HOME_DIR/state/sentinel" ] || fail "OMP Herdr secondmate abort removed persistent home state"
  [ -f "$MAIN_STATE/$TASK_ID.meta" ] || fail "OMP Herdr secondmate abort removed recovery metadata"
  [ ! -f "$WINDOW_FLAG" ] || fail "OMP Herdr secondmate abort left its owned endpoint running"
  [ ! -s "$CASE/treehouse.log" ] || fail "OMP Herdr secondmate abort invoked treehouse against a persistent home"

  setup_case herdr-abort-refused-close
  printf 'preserve me\n' > "$HOME_DIR/state/sentinel"
  out=$(FM_TEST_SKIP_ACK=1 FM_TEST_REFUSE_CLOSE=1 run_spawn_herdr 2>&1) \
    && fail "OMP Herdr secondmate launch unexpectedly succeeded without acknowledgement"
  assert_contains "$out" 'could not confirm its owned endpoint stopped' \
    "OMP Herdr abort trusted a refused pane close as a stopped endpoint"
  [ -f "$WINDOW_FLAG" ] || fail "refused herdr close should have left the endpoint present"
  [ -f "$HOME_DIR/state/sentinel" ] || fail "OMP Herdr abort removed home state after an unconfirmed close"
  [ -f "$MAIN_STATE/$TASK_ID.meta" ] || fail "OMP Herdr abort removed recovery metadata after an unconfirmed close"
  [ ! -s "$CASE/treehouse.log" ] || fail "OMP Herdr abort invoked treehouse after an unconfirmed close"

  pass "OMP Herdr secondmate launch, exact resume, conservative recovery, and post-ack abort preserve the durable contract"
}

test_launch_and_exact_resume() {
  local out selected nested before after launch launch_invocation first_turn
  setup_case launch

  out=$(run_spawn -- --prewalk-into 'test/finish:xhigh' 2>&1) || fail "fresh OMP secondmate spawn failed: $out"
  launch_invocation=$(cat "$LAUNCH_LOG")
  launch=$(resolve_staged_omp_launch "$launch_invocation")
  first_turn="$CASE/first-turn"
  FM_TEST_REQUIRE_SETUP_BYPASS=1 FM_TEST_OMP_FIRST_TURN="$first_turn" \
    PATH="$FAKEBIN:$BASE_PATH" bash -c "$launch" \
    || fail "executable OMP launch did not complete its first turn"
  [ "$(cat "$first_turn")" = "first-turn" ] \
    || fail "executable OMP fixture did not reach its first turn with setup bypassed"
  assert_contains "$launch" "FM_OMP_SESSION_POINTER=" "OMP launch did not bind the home-owned session pointer"
  assert_contains "$launch" "$HOME_DIR/state/.omp-session" "OMP launch did not retain the home-owned session pointer path"
  assert_contains "$launch_invocation" "/bin/bash '" \
    "OMP launch did not stage its Bash-owned script invocation"
  # shellcheck disable=SC2016 # The literal expansion must never reach the pane shell.
  assert_not_contains "$launch" '${PATH:+' \
    "OMP launch exposed POSIX parameter expansion to the pane shell"
  assert_not_contains "$launch" "'$TEST_OMP_BUN' '$TEST_OMP_BIN'" \
    "OMP launch routed the selected executable through Bun"
  assert_contains "$launch" "--session-dir" "OMP launch did not preserve its durable session directory"
  assert_contains "$launch" "$HOME_DIR/state/omp-sessions" "OMP launch did not retain its durable session directory"
  assert_contains "$launch" "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "OMP launch did not preserve its exact adapter"
  assert_not_contains "$launch" "--config" "OMP secondmate primary launch received the worker overlay"
  assert_not_contains "$launch" "COMPACT_ADVISER_DISABLE" "OMP secondmate primary launch received the compact-adviser switch"
  assert_not_contains "$(cat "$TMUX_LOG")" "COMPACT_ADVISER_DISABLE" "OMP secondmate pane received the compact-adviser switch before launch"
  assert_not_contains "$launch" '__OMP' "OMP launch retained an unsubstituted template placeholder"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'harness=omp' "OMP identity was not recorded exactly"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'model=test/model' "OMP model pin was not recorded"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'effort=low' "OMP thinking pin was not recorded"
  assert_contains "$(cat "$MAIN_STATE/$TASK_ID.meta")" 'prewalk_into=test/finish:xhigh' "OMP Prewalk target was not recorded"
  assert_contains "$launch" "--prewalk" \
    "OMP secondmate launch did not enable native Prewalk"
  assert_contains "$launch" "test/finish:xhigh" \
    "OMP secondmate launch did not preserve its exact native Prewalk target"
  [ -d "$HOME_DIR/state/omp-sessions" ] || fail "durable OMP session directory was not created in the secondmate home"

  selected="$HOME_DIR/state/omp-sessions/selected.jsonl"
  printf '{"other":1}\n' > "$HOME_DIR/state/omp-sessions/000-earlier.jsonl"
  printf '{"other":2}\n' > "$HOME_DIR/state/omp-sessions/zzz-later.jsonl"
  printf '%s\n' "$selected" > "$HOME_DIR/state/.omp-session"
  rm -f "$WINDOW_FLAG" "$HOME_DIR/state/.omp-primary-extension-loaded" "$HOME_DIR/state/.lock"
  : > "$LAUNCH_LOG"
  out=$(run_spawn 2>&1) || fail "OMP secondmate exact resume failed: $out"
  launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
  assert_contains "$launch" "--resume" "OMP recovery did not request session resume"
  assert_contains "$launch" "$selected" "OMP recovery did not resume the manifest-bound exact session"
  assert_contains "$launch" "--prewalk" \
    "OMP secondmate recovery did not restore native Prewalk"
  assert_contains "$launch" "test/finish:xhigh" \
    "OMP secondmate recovery did not restore its recorded native Prewalk target"
  assert_not_contains "$launch" 'zzz-later.jsonl' "OMP recovery selected a lexically last session instead of the exact pointer"

  rm -f "$WINDOW_FLAG" "$HOME_DIR/state/.omp-primary-extension-loaded" "$HOME_DIR/state/.lock"
  mkdir -p "$HOME_DIR/state/omp-sessions/nested"
  nested="$HOME_DIR/state/omp-sessions/nested/not-a-direct-session.jsonl"
  printf '{}\n' > "$nested"
  printf '%s\n' "$nested" > "$HOME_DIR/state/.omp-session"
  before=$(count_new_windows)
  out=$(run_spawn 2>&1) && fail "OMP secondmate accepted a nested session pointer"
  assert_contains "$out" 'must name a direct child' "nested OMP session refusal was not actionable"
  after=$(count_new_windows)
  [ "$before" = "$after" ] || fail "nested session refusal created another endpoint"

  rm -f "$HOME_DIR/state/.omp-session"
  out=$(run_spawn 2>&1) && fail "OMP secondmate accepted retained sessions without an exact pointer"
  assert_contains "$out" 'retained sessions but no exact session pointer' "unbound retained-session refusal was not actionable"

  pass "OMP secondmate launch and recovery use the isolated adapter and an exact home-owned session pointer"
}

test_failed_bind_retires_generation_artifacts() {
  local out retained launch launch_invocation dead_pid dead_version backend pointer_state runner orphan real_mv pointer_tmp
  setup_case broken-bind

  # The aborted generation leaves every artifact the next launch's entry
  # validation refuses on: a session pointer naming a file that never
  # existed, a dead-pid integration marker and session lock, the adapter
  # file, and the generation's own doorbell, readiness, and turn markers.
  out=$(FM_TEST_BROKEN_ACK=1 run_spawn 2>&1) \
    && fail "broken OMP secondmate launch unexpectedly bound"
  assert_contains "$out" 'did not bind' "broken OMP bind failure did not report its own boundary"
  assert_absent "$HOME_DIR/state/.omp-session" "failed bind left a session pointer to a session that never existed"
  assert_absent "$HOME_DIR/state/.omp-primary-extension-loaded" "failed bind left a stale integration marker"
  assert_absent "$HOME_DIR/state/.lock" "failed bind left a dead session lock"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-ext.ts" "failed bind left its generated adapter file"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-ready" "failed bind left a stale readiness marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-started" "failed bind left a stale turn-start marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-doorbell-ready" "failed bind left a stale doorbell marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-doorbell-failed" "failed bind left a stale doorbell failure marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-doorbell-ready.requests" "failed bind left a stale request directory"
  [ -f "$MAIN_STATE/$TASK_ID.meta" ] || fail "failed bind removed the endpoint recovery record"
  [ -d "$HOME_DIR" ] || fail "failed bind removed the persistent home"
  [ -d "$HOME_DIR/state/omp-sessions" ] || fail "failed bind removed the durable session store"
  [ ! -f "$WINDOW_FLAG" ] || fail "failed bind left its owned endpoint running"

  for backend in tmux herdr; do
    for pointer_state in absent malformed; do
      setup_case "orphan-$backend-$pointer_state"
      if [ "$backend" = herdr ]; then runner=run_spawn_herdr; else runner=run_spawn; fi
      out=$("$runner" FM_TEST_BROKEN_ACK=1 "FM_TEST_ORPHAN_POINTER=$pointer_state" 2>&1) \
        && fail "$backend orphan-session launch unexpectedly bound"
      orphan="$HOME_DIR/state/omp-sessions/orphan.jsonl"
      [ "$(cat "$HOME_DIR/state/.omp-session")" = "$orphan" ] \
        || fail "$backend cleanup did not repair the $pointer_state session pointer"
      [ "$(cat "$orphan")" = '{"type":"session"}' ] || fail "$backend cleanup changed the saved session"
      out=$("$runner" 2>&1) || fail "$backend orphan-session relaunch was refused: $out"
      launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
      assert_contains "$launch" "--resume" "$backend relaunch did not request a resume"
      assert_contains "$launch" "$orphan" "$backend relaunch omitted the repaired session binding"
      retained=$(cat "$HOME_DIR/state/.omp-session")
      rm -f "$WINDOW_FLAG" "$HOME_DIR/state/.lock" "$HOME_DIR/state/.omp-primary-extension-loaded"
      out=$("$runner" FM_TEST_BROKEN_ACK=1 "FM_TEST_ORPHAN_POINTER=$pointer_state" 2>&1) \
        && fail "$backend resumed orphan-session launch unexpectedly bound"
      [ "$(cat "$HOME_DIR/state/.omp-session")" = "$retained" ] \
        || fail "$backend cleanup lost the pre-launch binding when the pointer became $pointer_state"
      [ -f "$retained" ] && [ -f "$orphan" ] || fail "$backend cleanup deleted a real retained session"
    done
  done

  for backend in tmux herdr; do
    setup_case "atomic-pointer-$backend"
    if [ "$backend" = herdr ]; then runner=run_spawn_herdr; else runner=run_spawn; fi
    out=$("$runner" 2>&1) || fail "$backend atomic-pointer setup failed: $out"
    retained=$(cat "$HOME_DIR/state/.omp-session")
    rm -f "$WINDOW_FLAG" "$HOME_DIR/state/.lock" "$HOME_DIR/state/.omp-primary-extension-loaded"
    "$TEST_OMP_BUN" -e 'require("node:fs").utimesSync(process.argv[1], 1, 1)' "$HOME_DIR/state/.omp-session"
    out=$("$runner" FM_TEST_BROKEN_ACK=1 FM_TEST_ORPHAN_POINTER=unchanged 2>&1) \
      && fail "$backend unchanged-pointer launch unexpectedly bound"
    [ "$("$TEST_OMP_BUN" -e 'console.log(require("node:fs").statSync(process.argv[1]).mtimeMs)' "$HOME_DIR/state/.omp-session")" = 1000 ] \
      || fail "$backend cleanup rewrote an already-correct binding"
    real_mv=$(command -v mv)
    printf '#!/usr/bin/env bash\nREAL_MV=%q\nPOINTER=%q\nOBSERVED=%q\n' \
      "$real_mv" "$HOME_DIR/state/.omp-session" "$CASE/rename-attempted" > "$FAKEBIN/mv"
    cat >> "$FAKEBIN/mv" <<'SH'
if [ "${!#}" = "$POINTER" ]; then
  : > "$OBSERVED"
  exit 1
fi
exec "$REAL_MV" "$@"
SH
    chmod +x "$FAKEBIN/mv"
    out=$("$runner" FM_TEST_BROKEN_ACK=1 FM_TEST_ORPHAN_POINTER=replacement 2>&1) \
      && fail "$backend failed-publication launch unexpectedly bound"
    [ -f "$CASE/rename-attempted" ] || fail "$backend pointer replacement did not use atomic publication"
    orphan="$HOME_DIR/state/omp-sessions/orphan.jsonl"
    [ "$(cat "$HOME_DIR/state/.omp-session")" = "$orphan" ] \
      || fail "$backend failed publication damaged the previous valid pointer"
    [ -f "$retained" ] && [ -f "$orphan" ] || fail "$backend failed publication removed a retained session"
    assert_contains "$out" 'could not retire every launch-generation artifact' "$backend failed publication was reported as successful cleanup"
    rm -f "$CASE/rename-attempted"
    out=$("$runner" FM_TEST_BROKEN_ACK=1 FM_TEST_ORPHAN_POINTER=absent 2>&1) \
      && fail "$backend orphan-publication launch unexpectedly bound"
    [ -f "$CASE/rename-attempted" ] || fail "$backend missing pointer restoration did not use atomic publication"
    assert_absent "$HOME_DIR/state/.omp-session" "$backend failed publication exposed an incomplete pointer"
    for pointer_tmp in "$HOME_DIR/state/.omp-session.tmp."*; do
      [ ! -e "$pointer_tmp" ] || fail "$backend failed publication leaked its temporary pointer"
    done
    rm -f "$FAKEBIN/mv"
  done

  setup_case malformed-bind
  out=$(FM_TEST_BROKEN_ACK=1 FM_TEST_MALFORMED_GENERATION=1 run_spawn 2>&1) \
    && fail "malformed-generation OMP launch unexpectedly bound"
  assert_absent "$HOME_DIR/state/.omp-primary-extension-loaded" "malformed integration marker survived failed-bind cleanup"
  assert_absent "$HOME_DIR/state/.lock" "malformed session lock survived failed-bind cleanup"

  # The next launch is accepted on the cleaned state, not refused on the
  # dead generation's leftovers.
  out=$(run_spawn 2>&1) || fail "OMP secondmate relaunch after a failed bind was refused: $out"
  retained=$(cat "$HOME_DIR/state/.omp-session")
  [ -f "$retained" ] || fail "the rebound session pointer does not name a durable session file"

  # The same failure with a real retained session restores the pointer to
  # it instead of dropping or rewriting the binding. The live endpoint is
  # removed first and its recorded lock and marker owners die with it, so the
  # second failure comes from a bind that died, not from a refused duplicate
  # launch against a live session lock.
  rm -f "$WINDOW_FLAG"
  dead_pid=$( { sleep 0.05 & echo "$!"; wait; } 2>/dev/null )
  printf '%s\n' "$dead_pid" > "$HOME_DIR/state/.lock"
  dead_version=$(bash -c '. "$1/bin/fm-primary-watch-version-lib.sh"; fm_primary_watch_version "$2/.omp/extensions/fm-primary-omp.ts" "$2"' \
    _ "$ROOT" "$HOME_DIR")
  printf '%s\n%s\n%s\n%s\n' "$dead_version" "$dead_pid" "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  out=$(FM_TEST_BROKEN_ACK=1 run_spawn 2>&1) \
    && fail "second broken OMP secondmate launch unexpectedly bound"
  [ -f "$HOME_DIR/state/.omp-session" ] \
    || fail "a failed relaunch dropped the retained session pointer entirely"
  [ "$(cat "$HOME_DIR/state/.omp-session")" = "$retained" ] \
    || fail "a failed relaunch did not restore the exact retained session pointer"
  [ -f "$retained" ] || fail "a failed relaunch destroyed the real retained session"
  assert_absent "$HOME_DIR/state/.omp-primary-extension-loaded" "failed relaunch left a stale integration marker"
  assert_absent "$HOME_DIR/state/.lock" "failed relaunch left a dead session lock"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-started" "failed relaunch left a stale turn-start marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-doorbell-ready" "failed relaunch left a stale doorbell marker"

  out=$(run_spawn 2>&1) || fail "OMP secondmate launch after a failed retained-session bind was refused: $out"
  launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
  assert_contains "$launch" "--resume" "recovered launch did not resume the retained session"
  assert_contains "$launch" "$retained" "recovered launch did not name the retained session file"
  pass "a failed OMP secondmate bind retires its generation artifacts, preserves the retained session, and accepts the next launch"
}

test_rendered_legacy_launch_executes() {
  local out exec_log omp_log
  setup_case launch-exec
  exec_log="$CASE/launch-exec.log"
  omp_log="$CASE/omp-exec.log"
  out=$(run_spawn \
    FM_TEST_EXECUTE_LAUNCH=1 \
    FM_TEST_LAUNCH_EXEC_LOG="$exec_log" \
    FM_TEST_OMP_EXEC_LOG="$omp_log" 2>&1) \
    || fail "rendered legacy OMP launch failed during execution: $out"
  [ -s "$omp_log" ] || fail "rendered legacy OMP launch did not execute the selected entrypoint"
  [ "$(sed -n '1p' "$omp_log")" = "$TEST_OMP_BIN" ] \
    || fail "rendered legacy OMP launch executed the wrong entrypoint"
  [ "$(sed -n '2p' "$omp_log")" = "$TEST_OMP_BUN" ] \
    || fail "rendered legacy OMP launch did not bind its selected Bun runtime"
  [ "$(sed -n '3p' "$omp_log")" = "$TEST_OMP_BIN" ] \
    || fail "rendered legacy OMP launch did not preserve the standalone identity binding"
  pass "rendered legacy OMP launch executes directly with its bound runtime"
}

test_legacy_launch_rejects_empty_path_components() {
  local saved_base_path=$BASE_PATH safe_path path_form out hostile hostile_ran exec_log omp_log
  safe_path=${BASE_PATH:-/usr/bin:/bin}
  for path_form in leading trailing middle; do
    setup_case "unsafe-path-$path_form"
    hostile="$CASE/hostile-cwd"
    hostile_ran="$CASE/hostile-bun-ran"
    exec_log="$CASE/launch-exec.log"
    omp_log="$CASE/omp-exec.log"
    mkdir -p "$hostile"
    cat > "$hostile/bun" <<'SH'
#!/bin/sh
: > "$FM_TEST_HOSTILE_BUN_RAN"
exit 42
SH
    chmod +x "$hostile/bun"
    case "$path_form" in
      leading) BASE_PATH=":$safe_path" ;;
      trailing) BASE_PATH="$safe_path:" ;;
      middle) BASE_PATH="$safe_path::$safe_path" ;;
    esac
    if out=$(run_spawn \
      FM_TEST_EXECUTE_LAUNCH=1 \
      FM_TEST_LAUNCH_CWD="$hostile" \
      FM_TEST_LAUNCH_EXEC_LOG="$exec_log" \
      FM_TEST_OMP_EXEC_LOG="$omp_log" \
      FM_TEST_HOSTILE_BUN_RAN="$hostile_ran" 2>&1); then
      fail "OMP launch accepted an inherited $path_form PATH with an empty component: $out"
    fi
    [ ! -e "$omp_log" ] || fail "unsafe OMP launch with $path_form PATH executed OMP before refusing"
    [ ! -e "$exec_log" ] || fail "PATH safety case with $path_form PATH submitted a launch before refusing"
    [ ! -e "$hostile_ran" ] || fail "unsafe OMP launch with $path_form PATH executed hostile ./bun"
  done
  BASE_PATH=$saved_base_path
  pass "OMP rejects inherited PATH empty components before legacy launch execution"
}

test_legacy_launch_rejects_runtime_fallback() {
  local out exec_log omp_log
  setup_case runtime-fallback
  exec_log="$CASE/launch-exec.log"
  omp_log="$CASE/omp-exec.log"
  if out=$(run_spawn \
    FM_TEST_EXECUTE_LAUNCH=1 \
    FM_TEST_REMOVE_OMP_BUN_BEFORE_EXEC=1 \
    FM_TEST_OMP_BUN_LOOKUP="$FAKEBIN/bun" \
    FM_TEST_LAUNCH_EXEC_LOG="$exec_log" \
    FM_TEST_OMP_EXEC_LOG="$omp_log" 2>&1); then
    fail "OMP launch succeeded after its recorded Bun disappeared: $out"
  fi
  [ -e "$exec_log" ] || fail "runtime fallback case did not execute the rendered launch"
  [ ! -e "$omp_log" ] || fail "OMP launched after its recorded Bun disappeared"
  pass "OMP refuses a missing recorded Bun before direct legacy execution"
}

test_duplicate_recovery_states() {
  local out before after mode expected version invalid_lock lock_pid marker_pid old_version

  for row in 'live already has a live agent' 'ambiguous has an ambiguous agent process' 'unreadable endpoint state is unreadable'; do
    mode=${row%% *}
    expected=${row#* }
    setup_case "duplicate-$mode"
    write_meta
    : > "$WINDOW_FLAG"
    before=$(count_new_windows)
    out=$(FM_TEST_STATE_MODE="$mode" run_spawn 2>&1) && fail "OMP secondmate duplicate probe accepted $mode state"
    assert_contains "$out" "$expected" "OMP $mode duplicate refusal was not actionable"
    after=$(count_new_windows)
    [ "$before" = "$after" ] || fail "OMP $mode duplicate refusal created another endpoint"
  done

  setup_case duplicate-home-owner
  write_meta
  printf 'sha256:test\n%s\n' "$AGENT_PID" > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '%s\n' "$AGENT_PID" > "$HOME_DIR/state/.lock"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) && fail "OMP secondmate ignored a live isolated-home session owner"
  assert_contains "$out" 'already has a live session-lock owner' "live isolated-home owner refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] || fail "live isolated-home owner refusal created another endpoint"

  for invalid_lock in 0 00 01 1; do
    setup_case "duplicate-malformed-lock-$invalid_lock"
    write_meta
    printf '%s\n' "$invalid_lock" > "$HOME_DIR/state/.lock"
    out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) && fail "OMP secondmate accepted reserved session-lock PID $invalid_lock"
    assert_contains "$out" 'malformed session-lock PID' "reserved session-lock PID $invalid_lock refusal was not actionable"
    [ "$(count_new_windows)" = 0 ] || fail "reserved session-lock PID $invalid_lock refusal created another endpoint"
  done

  setup_case duplicate-malformed-marker
  write_meta
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  printf '%s\n99999999\nunterminated-third-line' "$version" > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '99999999\n' > "$HOME_DIR/state/.lock"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) && fail "OMP secondmate retired an integration marker with trailing unterminated data"
  assert_contains "$out" 'unowned or malformed primary-integration marker' "trailing integration marker refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] || fail "trailing integration marker refusal created another endpoint"

  setup_case duplicate-old-version-marker-refused
  write_meta
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  sleep 0.05 &
  lock_pid=$!
  sleep 0.05 &
  marker_pid=$!
  wait "$lock_pid" || fail "fixture lock owner did not exit"
  wait "$marker_pid" || fail "fixture marker owner did not exit"
  old_version="${version%?}0"
  [ "$old_version" != "$version" ] || old_version="${version%?}1"
  [ "$lock_pid" != "$marker_pid" ] || fail "fixture lock and marker owners unexpectedly share a PID"
  if kill -0 "$lock_pid" 2>/dev/null || kill -0 "$marker_pid" 2>/dev/null; then
    fail "fixture lock or marker owner is still alive"
  fi
  printf '%s\n%s\n%s\n%s\n' "$old_version" "$marker_pid" "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '%s\n' "$lock_pid" > "$HOME_DIR/state/.lock"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    && fail "direct OMP launch bypassed the owner relaunch path for an old-version marker"
  assert_contains "$out" 'unowned or malformed primary-integration marker' \
    "direct OMP launch did not preserve its refusal for an old-version marker"
  [ "$(count_new_windows)" = 0 ] || fail "old-version marker refusal created another endpoint"
  printf 'fixture stale marker: version=%s current=%s lock_pid=%s alive=no marker_pid=%s alive=no\n' \
    "$old_version" "$version" "$lock_pid" "$marker_pid"

  setup_case duplicate-live-marker-owner
  write_meta
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  printf '%s\n%s\n%s\n%s\n' "$version" "$AGENT_PID" "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '%s\n' "$AGENT_PID" > "$HOME_DIR/state/.lock"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    && fail "OMP secondmate replaced a marker owned by a live process"
  assert_contains "$out" 'already has a live session-lock owner' "live marker-owner refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] || fail "live marker refusal created another endpoint"

  setup_case duplicate-foreign-marker
  write_meta
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  printf '%s\n99999999\n%s\n%s\n' "$version" "$TEST_OMP_BUN" "$CASE/foreign-omp" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '99999999\n' > "$HOME_DIR/state/.lock"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    && fail "OMP secondmate replaced a foreign integration marker"
  assert_contains "$out" 'unowned or malformed primary-integration marker' \
    "foreign marker refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] || fail "foreign marker refusal created another endpoint"

  for marker_shape in symlink directory reserved-pid; do
    setup_case "duplicate-marker-$marker_shape"
    write_meta
    version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
    case "$marker_shape" in
      symlink)
        printf 'outside marker target\n' > "$CASE/marker-target"
        ln -s "$CASE/marker-target" "$HOME_DIR/state/.omp-primary-extension-loaded"
        ;;
      directory)
        mkdir "$HOME_DIR/state/.omp-primary-extension-loaded"
        ;;
      reserved-pid)
        printf '%s\n1\n%s\n%s\n' "$version" "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
          > "$HOME_DIR/state/.omp-primary-extension-loaded"
        ;;
    esac
    printf '99999999\n' > "$HOME_DIR/state/.lock"
    out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
      && fail "OMP secondmate accepted $marker_shape primary marker"
    assert_contains "$out" 'primary-integration marker' "$marker_shape marker refusal was not actionable"
    [ "$(count_new_windows)" = 0 ] || fail "$marker_shape marker refusal created another endpoint"
  done

  setup_case duplicate-dead
  write_meta
  : > "$WINDOW_FLAG"
  out=$(FM_TEST_STATE_MODE=dead run_spawn 2>&1) || fail "proven-dead OMP secondmate did not recover: $out"
  assert_contains "$(cat "$TMUX_LOG")" 'kill-window' "dead OMP secondmate endpoint was not retired"
  assert_contains "$(cat "$TMUX_LOG")" 'new-window' "dead OMP secondmate was not relaunched"

  pass "OMP secondmate recovery refuses live, ambiguous, and unreadable duplicates and relaunches only proven dead endpoints"
}

test_slept_generation_relaunch_retires_markers() {
  local out dead_pid retained version launch launch_invocation

  # A generation that ran turns and then lost its endpoint leaves its own
  # runtime artifacts behind: the adapter file, readiness, turn-start and
  # doorbell markers, and request receipts. A relaunch whose recorded
  # endpoint is proven missing must retire them after the live-owner checks,
  # not refuse on them.
  setup_case slept-generation
  write_meta
  mkdir -p "$HOME_DIR/state/omp-sessions"
  retained="$HOME_DIR/state/omp-sessions/selected.jsonl"
  printf '{"type":"session"}\n' > "$retained"
  printf '%s\n' "$retained" > "$HOME_DIR/state/.omp-session"
  dead_pid=$( { sleep 0.05 & echo "$!"; wait; } 2>/dev/null )
  printf '%s\n' "$dead_pid" > "$HOME_DIR/state/.lock"
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  printf '%s\n%s\n%s\n%s\n' "$version" "$dead_pid" "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  : > "$MAIN_STATE/$TASK_ID.omp-ext.ts"
  : > "$MAIN_STATE/$TASK_ID.omp-ready"
  : > "$MAIN_STATE/$TASK_ID.omp-started"
  : > "$MAIN_STATE/$TASK_ID.omp-doorbell-ready"
  : > "$MAIN_STATE/$TASK_ID.omp-doorbell-failed"
  mkdir -p "$MAIN_STATE/$TASK_ID.omp-doorbell-ready.requests"
  : > "$MAIN_STATE/$TASK_ID.omp-doorbell-ready.requests/request.1"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    || fail "OMP secondmate relaunch after a slept generation was refused: $out"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-ready" \
    "slept-generation relaunch left the prior readiness marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-started" \
    "slept-generation relaunch left the prior turn-start marker"
  assert_absent "$MAIN_STATE/$TASK_ID.omp-doorbell-ready.requests/request.1" \
    "slept-generation relaunch left the prior request receipts"
  launch=$(resolve_staged_omp_launch "$(cat "$LAUNCH_LOG")")
  assert_contains "$launch" "$retained" \
    "slept-generation relaunch did not resume the retained session"

  # The same prior artifacts remain refusal evidence when their paths are
  # unsafe, even though the endpoint is proven missing.
  setup_case slept-generation-symlink
  write_meta
  : > "$MAIN_STATE/$TASK_ID.omp-ext.ts"
  : > "$MAIN_STATE/$TASK_ID.omp-ready"
  ln -s "$CASE/nonexistent-target" "$MAIN_STATE/$TASK_ID.omp-started"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    && fail "OMP secondmate relaunch accepted a symlinked generation artifact"
  assert_contains "$out" 'unsafe artifact path' \
    "symlinked generation artifact refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] \
    || fail "symlinked generation artifact refusal created another endpoint"

  # A live session-lock owner still refuses and must not disturb the prior
  # generation's artifacts.
  setup_case slept-generation-live-owner
  write_meta
  : > "$MAIN_STATE/$TASK_ID.omp-ext.ts"
  : > "$MAIN_STATE/$TASK_ID.omp-ready"
  : > "$MAIN_STATE/$TASK_ID.omp-started"
  printf '%s\n' "$AGENT_PID" > "$HOME_DIR/state/.lock"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    && fail "OMP secondmate relaunch ignored a live session-lock owner"
  assert_contains "$out" 'live session-lock owner' \
    "live session-lock owner refusal was not actionable"
  assert_present "$MAIN_STATE/$TASK_ID.omp-started" \
    "live-owner refusal removed the prior generation's turn-start marker"
  assert_present "$MAIN_STATE/$TASK_ID.omp-ext.ts" \
    "live-owner refusal removed the prior generation's adapter file"
  [ "$(count_new_windows)" = 0 ] \
    || fail "live session-lock owner refusal created another endpoint"

  # Without a recorded endpoint the same leftovers are still worker-only
  # artifacts and refuse the launch exactly as before.
  setup_case slept-generation-no-meta
  : > "$MAIN_STATE/$TASK_ID.omp-ext.ts"
  : > "$MAIN_STATE/$TASK_ID.omp-ready"
  : > "$MAIN_STATE/$TASK_ID.omp-started"
  out=$(FM_TEST_STATE_MODE=missing run_spawn 2>&1) \
    && fail "OMP secondmate launch accepted worker-only artifacts without a recorded endpoint"
  assert_contains "$out" 'worker-only artifact' \
    "worker-only artifact refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] \
    || fail "worker-only artifact refusal created another endpoint"

  pass "a slept OMP secondmate generation's relaunch retires prior runtime markers only after live-owner checks pass"
}

test_provider_failure_diagnostic() {
  local fault out status
  for fault in quota foreign-quota; do
    setup_case "provider-$fault"
    out=$(run_spawn FM_TEST_ACK_FAULT="$fault" 2>&1) && fail "provider failure accepted an unbound secondmate"
    status=$(cat "$MAIN_STATE/$TASK_ID.status")
    if [ "$fault" = quota ]; then
      assert_contains "$out" 'provider/quota exhaustion' "provider rejection was hidden by a binding message"
      assert_contains "$status" '429 Go usage limit exceeded retry-after-ms=363080000' "provider's exact error/retry window was lost"
      assert_not_contains "$out" 'primary integration and durable session did not bind' "quota failure still blamed the lock"
    else
      assert_not_contains "$out" 'provider/quota exhaustion' "foreign-process error journal was trusted"
      assert_contains "$out" 'OMP_MARKER_PID != OMP_LOCK_PID' "foreign journal bypassed strict binding refusal"
    fi
  done
  pass "OMP secondmate reports process-bound provider exhaustion and exact retry window, rejecting foreign journals"
}

test_binding_predicate_diagnostics() {
  local fault out expected unexpected status
  for fault in lock version pointer; do
    setup_case "binding-$fault"
    case "$fault" in
      lock) expected='OMP_MARKER_PID != OMP_LOCK_PID'; unexpected='OMP_MARKER_VERSION mismatch' ;;
      version) expected='OMP_MARKER_VERSION mismatch'; unexpected='OMP_MARKER_PID != OMP_LOCK_PID' ;;
      pointer) expected='OMP_ACK_POINTER_BYTES_OK=0'; unexpected='OMP_MARKER_PID != OMP_LOCK_PID' ;;
    esac
    out=$(run_spawn FM_TEST_ACK_FAULT="$fault" 2>&1) && fail "unbound OMP secondmate accepted $fault fault"
    status=$(cat "$MAIN_STATE/$TASK_ID.status")
    assert_contains "$out" "$expected" "$fault refusal did not name its unmet predicate on stderr"
    assert_contains "$status" "$expected" "$fault refusal did not preserve its unmet predicate in status"
    assert_not_contains "$out" "$unexpected" "$fault refusal falsely implicated another binding predicate"
    assert_not_contains "$out" 'backend alive predicate failed' "$fault fixture did not preserve its live backend"
    [ ! -f "$WINDOW_FLAG" ] || fail "$fault refusal left its owned endpoint running"
    [ -d "$HOME_DIR/.git" ] || fail "$fault refusal removed the persistent home"
  done
  pass "OMP secondmate refuses wrong lock PID, version mismatch, and missing pointer with exact predicate diagnostics"
}

test_post_meta_abort_preserves_home() {
  local out
  setup_case abort
  printf 'preserve me\n' > "$HOME_DIR/state/sentinel"
  out=$(FM_TEST_SKIP_ACK=1 run_spawn 2>&1) && fail "OMP secondmate launch unexpectedly succeeded without integration acknowledgement"
  assert_contains "$out" 'persistent home' "OMP secondmate acknowledgement failure did not name its preservation contract"
  [ -f "$HOME_DIR/state/sentinel" ] || fail "OMP secondmate abort removed persistent home state"
  [ -d "$HOME_DIR/.git" ] || fail "OMP secondmate abort removed the persistent home"
  [ -f "$MAIN_STATE/$TASK_ID.meta" ] || fail "OMP secondmate abort removed recovery metadata"
  [ ! -f "$WINDOW_FLAG" ] || fail "OMP secondmate abort left its proven-owned endpoint running"
  [ ! -s "$CASE/treehouse.log" ] || fail "OMP secondmate abort invoked treehouse against a persistent home"

  pass "post-metadata OMP acknowledgement failure stops only the owned endpoint and preserves home, metadata, and sessions"
}

test_stale_omp_runtime_cleanup() {
  local version out stale_session
  setup_case stale-runtime-cleanup
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  stale_session="$HOME_DIR/state/omp-sessions/old.jsonl"
  mkdir -p "$HOME_DIR/state/omp-sessions"
  printf '{"stale":true}\n' > "$stale_session"
  printf '%s\n' "$stale_session" > "$HOME_DIR/state/.omp-session"
  printf '%s\n%s\n%s\n%s\n' "$version" 99999999 "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '99999999\n' > "$HOME_DIR/state/.lock"
  out=$(bash -c '. "$1/bin/fm-omp-process-lib.sh"; fm_omp_clear_stale_runtime_markers "$2"' _ "$ROOT" "$HOME_DIR" 2>&1) \
    || fail "stale OMP runtime cleanup refused a dead prior occupant: $out"
  assert_absent "$HOME_DIR/state/.omp-session" "stale OMP session pointer was not cleared"
  assert_absent "$HOME_DIR/state/.omp-primary-extension-loaded" "stale OMP primary marker was not cleared"
  assert_absent "$stale_session" "stale OMP session file was not cleared"

  setup_case live-runtime-preserve
  version=$(fm_primary_watch_version "$HOME_DIR/.omp/extensions/fm-primary-omp.ts" "$HOME_DIR")
  printf '%s\n%s\n%s\n%s\n' "$version" "$AGENT_PID" "$TEST_OMP_BUN" "$TEST_OMP_BIN" \
    > "$HOME_DIR/state/.omp-primary-extension-loaded"
  printf '%s\n' "$AGENT_PID" > "$HOME_DIR/state/.lock"
  out=$(bash -c '. "$1/bin/fm-omp-process-lib.sh"; fm_omp_clear_stale_runtime_markers "$2"' _ "$ROOT" "$HOME_DIR" 2>&1) \
    && fail "OMP runtime cleanup removed markers owned by a live prior occupant"
  assert_contains "$out" 'still live' "live OMP runtime cleanup refusal was not actionable"
  assert_present "$HOME_DIR/state/.omp-primary-extension-loaded" "live OMP primary marker was removed"
  assert_present "$HOME_DIR/state/.lock" "live OMP session lock was removed"
  pass "OMP runtime cleanup clears dead occupants and preserves live occupants"
}

# The compact-adviser adapter ships its own extension plus a lib/compact-adviser
# import closure. fm-spawn trusts that exact set for OMP secondmates only while
# every file is byte-identical to the primary's copy, so this fixture builds a
# synthetic FM_ROOT holding the primary's bytes and a home tracking the same
# files - the real adapter files land with the adapter itself.
write_adviser_closure() { # <root-dir>
  local root=$1 dep
  mkdir -p "$root/.omp/extensions/lib/compact-adviser"
  printf '// compact adviser entrypoint\n' > "$root/.omp/extensions/fm-compact-adviser-omp.ts"
  for dep in adviser config context disable env judge log state; do
    printf '// compact adviser %s\n' "$dep" > "$root/.omp/extensions/lib/compact-adviser/$dep.ts"
  done
}

setup_adviser_case() { # <name>
  setup_case "$1"
  SYN_ROOT="$CASE/fm-root"
  mkdir -p "$SYN_ROOT/.omp/extensions/lib"
  ln -s "$ROOT/bin" "$SYN_ROOT/bin"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$SYN_ROOT/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$SYN_ROOT/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$SYN_ROOT/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$SYN_ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  write_adviser_closure "$SYN_ROOT"
  write_adviser_closure "$HOME_DIR"
  git -C "$HOME_DIR" add .omp/extensions/fm-compact-adviser-omp.ts .omp/extensions/lib/compact-adviser
  git -C "$HOME_DIR" commit -qm adviser
}

test_adviser_extension_trusted_closure() {
  local out
  setup_adviser_case adviser-trusted
  out=$(run_spawn FM_ROOT_OVERRIDE="$SYN_ROOT" 2>&1) \
    || fail "OMP secondmate refused the trusted compact-adviser extension closure: $out"
  assert_contains "$(cat "$TMUX_LOG")" 'new-window' "trusted compact-adviser closure did not launch"

  setup_adviser_case adviser-modified
  printf '// tampered\n' >> "$HOME_DIR/.omp/extensions/lib/compact-adviser/judge.ts"
  out=$(run_spawn FM_ROOT_OVERRIDE="$SYN_ROOT" 2>&1) \
    && fail "OMP secondmate launched with a modified compact-adviser closure file"
  assert_contains "$out" 'refusing omp launch' "modified compact-adviser closure refusal was not actionable"
  assert_contains "$out" 'fm-compact-adviser-omp.ts' "modified compact-adviser closure refusal did not name the extension"
  [ "$(count_new_windows)" = 0 ] || fail "modified compact-adviser closure refusal created an endpoint"

  setup_adviser_case adviser-missing
  rm -f "$HOME_DIR/.omp/extensions/lib/compact-adviser/state.ts"
  out=$(run_spawn FM_ROOT_OVERRIDE="$SYN_ROOT" 2>&1) \
    && fail "OMP secondmate launched with a missing compact-adviser closure file"
  assert_contains "$out" 'refusing omp launch' "missing compact-adviser closure refusal was not actionable"
  [ "$(count_new_windows)" = 0 ] || fail "missing compact-adviser closure refusal created an endpoint"

  pass "OMP secondmate trusts the compact-adviser closure only when every file is byte-identical to the primary"
}

test_adviser_extension_trusted_closure

test_stale_omp_runtime_cleanup
test_herdr_launch_exact_resume_recovery_and_abort
test_launch_and_exact_resume
test_failed_bind_retires_generation_artifacts
test_rendered_legacy_launch_executes
test_legacy_launch_rejects_empty_path_components
test_legacy_launch_rejects_runtime_fallback
test_duplicate_recovery_states
test_slept_generation_relaunch_retires_markers
test_provider_failure_diagnostic
test_binding_predicate_diagnostics
test_post_meta_abort_preserves_home
