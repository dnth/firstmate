#!/usr/bin/env bash
# Usage: source bin/backends/tmux.sh through bin/fm-backend.sh.
# bin/backends/tmux.sh - the tmux session-provider adapter.
#
# Reference backend (AGENTS.md section 8; data/fm-backend-design-d7). P1 moves
# the tmux command sequences that fm-send.sh, fm-peek.sh, fm-watch.sh,
# fm-spawn.sh, and fm-teardown.sh already ran inline into named functions
# here, running the EXACT same commands in the EXACT same order, so the
# default (tmux, `backend=` absent) path stays byte-identical. Sourced only
# through bin/fm-backend.sh's fm_backend_source, never directly.
#
# Worktree acquisition (running `treehouse get` inside the pane, and polling
# its cwd) is unchanged by this extraction: P1 scopes only the session
# provider, not the worktree provider, so fm-spawn.sh still drives that part
# inline with these same send/current-path primitives.
#
# The verified composer/busy-detection and verify-and-retry-submit primitives
# already live in bin/fm-tmux-lib.sh, shared with the away-mode daemon
# (bin/fm-supervise-daemon.sh); this adapter sources that file and re-exports
# its submit core under the backend's naming convention rather than
# duplicating it, so the two consumers cannot drift apart.
# shellcheck source=bin/fm-tmux-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-omp-process-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-omp-process-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$FM_BACKEND_LIB_DIR/fm-session-lock-lib.sh"

# fm_backend_tmux_resolve_bare_selector: the live-window-listing fallback for a
# selector that is neither an explicit target nor a task selector routed
# through meta - an ad hoc window name with no recorded task. Mirrors the
# `tmux list-windows -a ... | grep` pipeline that used to live inline in
# fm-send.sh's and fm-peek.sh's own (until now duplicated) resolve().
fm_backend_tmux_resolve_bare_selector() {  # <name>
  local name=$1
  tmux list-windows -a -F '#{session_name}:#{window_name}' | grep -m1 ":$name\$" \
    || { echo "error: no window named $name" >&2; return 1; }
}

# fm_backend_tmux_capture: bounded plain-text pane capture. Mirrors
# fm-peek.sh's and fm-watch.sh's `tmux capture-pane -p -t "$T" -S -"$N"`.
fm_backend_tmux_capture() {  # <target> <lines>
  tmux capture-pane -p -t "$1" -S -"$2"
}

# Resolve one exact window selector in one exact session to its stable id.
fm_backend_tmux_window_id() {  # <session-name> <window-name|index|@id>
  local session=$1 selector=$2 rows window_id window_index window_name
  rows=$(LC_ALL=C tmux list-windows -t "=$session" \
    -F '#{window_id}|#{window_index}|#{window_name}' 2>/dev/null) || return 1
  while IFS='|' read -r window_id window_index window_name; do
    case "$selector" in
      @*) [ "$window_id" = "$selector" ] || continue ;;
      *[!0-9]*) [ "$window_name" = "$selector" ] || continue ;;
      *) [ "$window_index" = "$selector" ] || continue ;;
    esac
    printf '%s\n' "$window_id"
    return 0
  done <<EOF
$rows
EOF
  return 1
}

# Adapter-owned tmux endpoint membership. Every comparison is literal and
# session-scoped where the target names a session, so tmux never satisfies the
# predicate through its prefix, pattern, or active-window fallbacks.
fm_backend_tmux_target_exists() {  # <target>
  local target=${1:-} session selector windows base pane_index window_id
  [ -n "$target" ] || return 1
  case "$target" in
    %*)
      tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -Fqx -- "$target"
      ;;
    @*)
      tmux list-windows -a -F '#{window_id}' 2>/dev/null | grep -Fqx -- "$target"
      ;;
    *:*:*)
      return 1
      ;;
    *:*)
      session=${target%%:*}
      selector=${target#*:}
      case "$session" in =*) session=${session#=} ;; esac
      case "$selector" in =*) selector=${selector#=} ;; esac
      [ -n "$session" ] && [ -n "$selector" ] || return 1

      case "$selector" in
        @*) fm_backend_tmux_window_id "$session" "$selector" >/dev/null ; return ;;
        *[!0-9]*) ;;
        *) fm_backend_tmux_window_id "$session" "$selector" >/dev/null ; return ;;
      esac

      windows=$(LC_ALL=C tmux list-windows -t "=$session" -F '#{window_name}' 2>/dev/null) || return 1
      if printf '%s\n' "$windows" | grep -Fqx -- "$selector"; then
        return 0
      fi

      case "$selector" in
        *.*)
          base=${selector%.*}
          pane_index=${selector##*.}
          [ -n "$base" ] && [ -n "$pane_index" ] || return 1
          case "$base" in *[!0-9]*) return 1 ;; esac
          case "$pane_index" in *[!0-9]*) return 1 ;; esac
          window_id=$(fm_backend_tmux_window_id "$session" "$base") || return 1
          tmux list-panes -t "$window_id" -F '#{pane_index}' 2>/dev/null \
            | grep -Fqx -- "$pane_index"
          ;;
        *) return 1 ;;
      esac
      ;;
    *)
      session=$target
      case "$session" in =*) session=${session#=} ;; esac
      [ -n "$session" ] || return 1
      tmux has-session -t "=$session" 2>/dev/null
      ;;
  esac
}

# fm_backend_tmux_send_key: one named key. Requires exact target membership
# before typing, so a vanished window name cannot prefix-match a live sibling;
# then mirrors fm-send.sh's --key path: `display-message -p -t "$T"
# '#{pane_id}' >/dev/null`, then `send-keys -t "$T" "$2"`.
fm_backend_tmux_send_key() {  # <target> <key>
  fm_backend_tmux_target_exists "$1" || return 1
  tmux display-message -p -t "$1" '#{pane_id}' >/dev/null || return 1
  tmux send-keys -t "$1" "$2"
}

# fm_backend_tmux_send_text_submit: type <text> into <target> once, then
# submit with Enter, retried (Enter only, never retyped) until the composer
# clears. Require exact target membership before typing, so a vanished window
# name cannot prefix-match a live sibling; then use fm_tmux_submit_core
# (bin/fm-tmux-lib.sh) for verification and echoed verdicts.
fm_backend_tmux_send_text_submit() {  # <target> <text> <retries> <enter-sleep> <settle> [expected-label] [harness] [runtime] [omp] [turnstart-setup]
  fm_backend_tmux_target_exists "$1" || { printf 'send-failed'; return 0; }
  fm_tmux_submit_core "$1" "$2" "$3" "$4" "$5" "${7:-}" "${8:-}" "${9:-}" "${10:-}"
}

# Wake an OMP task through its in-process extension without touching the
# editable composer. The ready marker binds the extension's PID; the pane's
# foreground process group and canonical OMP identity must independently agree
# before the signal is delivered.
fm_backend_tmux_omp_trigger_turn() {  # <target> <ready-marker> <omp-runtime> <omp-bin> <request-id> <doorbell-line>
  local target=$1 marker=$2 expected_bun=$3 expected_omp=$4 request_id=$5 line=$6 pane_pid foreground_pid comm args
  fm_omp_task_doorbell_marker_read "$marker" || return 1
  pane_pid=$(tmux display-message -p -t "$target" '#{pane_pid}' 2>/dev/null) || return 1
  case "$pane_pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
  foreground_pid=$(ps -o tpgid= -p "$pane_pid" 2>/dev/null | tr -d '[:space:]') || return 1
  [ "$foreground_pid" = "$FM_OMP_TASK_DOORBELL_PID" ] || return 1
  comm=$(ps -p "$foreground_pid" -o comm= 2>/dev/null) || return 1
  args=$(ps -p "$foreground_pid" -o args= 2>/dev/null) || return 1
  FM_OMP_PROCESS_EXPECTED_BUN="$expected_bun" FM_OMP_PROCESS_EXPECTED_BIN="$expected_omp" \
    fm_omp_process_matches "$comm" "$args" "$foreground_pid" || return 1
  # shellcheck disable=SC2034 # Public binding read by the inbox caller.
  FM_OMP_TASK_DOORBELL_BOUND_PID=$foreground_pid
  fm_omp_task_doorbell_request "$marker" "$foreground_pid" "$request_id" "$line"
}

# fm_backend_tmux_container_ensure: reuse the current tmux session when
# firstmate itself runs inside tmux, else ensure a dedicated detached
# "firstmate" session exists. Mirrors fm-spawn.sh's container-ensure block;
# prints the resolved session name.
fm_backend_tmux_container_ensure() {
  if [ -n "${TMUX:-}" ]; then
    tmux display-message -p '#S'
  else
    tmux has-session -t firstmate 2>/dev/null || tmux new-session -d -s firstmate
    printf 'firstmate'
  fi
}

# fm_backend_tmux_session_ensure: ensure the session named by a proven-missing
# relaunch endpoint exists, creating it detached when absent. Unlike
# fm_backend_tmux_container_ensure this never resolves to firstmate's own
# ambient session: the recorded endpoint named this session, so the recreated
# window must land there even when firstmate itself runs inside tmux.
fm_backend_tmux_session_ensure() {  # <session>
  local session=$1
  [ -n "$session" ] || return 1
  tmux has-session -t "$session" 2>/dev/null || tmux new-session -d -s "$session"
}

# fm_backend_tmux_create_task: create the task's window in <proj-abs>,
# refusing an existing <window-name> in <session>. Mirrors fm-spawn.sh's
# duplicate-check-then-new-window sequence, including the exact error text
# (session:window, matching how fm-spawn.sh composed its own $T). Prints the
# created window's stable window id on stdout for the caller to target.
#
# Robustness (fm-spawn tmux window handling under a non-default captain config):
#   - Capture a STABLE window id with -P -F '#{window_id}', and let tmux append
#     at the next free index by targeting the session with a trailing colon
#     ("$ses:"), so a non-default base-index (e.g. base-index 1) cannot collide.
#   - PIN the window name by disabling automatic-rename and allow-rename on the
#     new window: the captain's tmux may rename the window away from fm-<id> once
#     treehouse cd's into the worktree, which would break name-based targeting.
# The returned window id lets callers target the window even if its name is ever
# lost, so worktree discovery cannot fall back to the active client's window.
fm_backend_tmux_create_task() {  # <session> <window-name> <proj-abs> -> prints window id
  local ses=$1 wname=$2 proj_abs=$3 wid
  if tmux list-windows -t "$ses" -F '#{window_name}' | grep -qx "$wname"; then
    echo "error: window $ses:$wname already exists" >&2
    return 1
  fi
  wid=$(tmux new-window -dP -F '#{window_id}' -t "$ses:" -n "$wname" -c "$proj_abs") || return 1
  tmux set-window-option -t "$wid" automatic-rename off 2>/dev/null || true
  tmux set-window-option -t "$wid" allow-rename off 2>/dev/null || true
  printf '%s\n' "$wid"
}

# fm_backend_tmux_current_path: the live pane's current working directory, or
# empty on any tmux error. Mirrors fm-spawn.sh's worktree-discovery poll:
# `tmux display-message -p -t "$T" '#{pane_current_path}'`.
fm_backend_tmux_current_path() {  # <target>
  tmux display-message -p -t "$1" '#{pane_current_path}' 2>/dev/null
}

# fm_backend_tmux_send_text_line: send one line of TEXT then Enter, with no
# composer verification - used for the fixed spawn-time commands
# (`treehouse get`, the GOTMPDIR export) that already ran this exact sequence
# inline in fm-spawn.sh. Mirrors `tmux send-keys -t "$T" "<text>" Enter`.
fm_backend_tmux_send_text_line() {  # <target> <text>
  tmux send-keys -t "$1" "$2" Enter
}

# fm_backend_tmux_send_literal: send TEXT as literal bytes with no
# submission - the caller sends Enter separately (fm-spawn.sh's launch-command
# send pauses between the literal send and Enter for the harness to settle).
# Mirrors `tmux send-keys -t "$T" -l "<text>"`.
fm_backend_tmux_send_literal() {  # <target> <text>
  tmux send-keys -t "$1" -l "$2"
}

# fm_backend_tmux_kill: remove one explicitly named task window, best-effort.
# Empty, omitted, and malformed targets return nonzero before invoking tmux so
# tmux can never interpret an empty target as the caller's current window.
fm_backend_tmux_kill() {  # <target>
  local target=${1:-} session window
  case "$target" in
    *:*)
      session=${target%%:*}
      window=${target#*:}
      ;;
    *) return 1 ;;
  esac
  case "$session:$window" in
    :*|*:|*:*:*) return 1 ;;
  esac
  tmux kill-window -t "=$session:=$window" 2>/dev/null || true
}

# fm_backend_tmux_current_command: <target>'s live foreground process name -
# tmux's own `#{pane_current_command}`, already resolved from the pty's
# foreground process group (verified empirically with real tmux 3.6a: a
# harness invoked interactively stays the reported command even while it
# shells out to subcommands that do not take over the pty - e.g. `bash -c
# "sleep 30"` alone reports "sleep" because bash execs directly into it, but
# a persisting parent script running `sleep` as a child reports the PARENT's
# own name throughout; the value reverts to the shell's own name only once
# the foreground command actually exits). Empty on any tmux error.
fm_backend_tmux_current_command() {  # <target>
  tmux display-message -p -t "$1" '#{pane_current_command}' 2>/dev/null
}

fm_backend_tmux_idle_foreground_shell_sample() {  # <target>
  local target=$1 ps_bin=${FM_TMUX_PS_BIN:-ps} pane_pid foreground_pgid comm argv0 rows
  pane_pid=$(tmux display-message -p -t "$target" '#{pane_pid}' 2>/dev/null) || return 1
  case "$pane_pid" in ''|*[!0-9]*|0|1) return 1 ;; esac
  command -v "$ps_bin" >/dev/null 2>&1 || return 1
  foreground_pgid=$("$ps_bin" -o tpgid= -p "$pane_pid" 2>/dev/null | tr -d '[:space:]') || return 1
  case "$foreground_pgid" in ''|*[!0-9]*|0|1) return 1 ;; esac
  comm=$("$ps_bin" -p "$foreground_pgid" -o comm= 2>/dev/null) || return 1
  comm=$(printf '%s' "$comm" | tr -d '[:space:]')
  comm=${comm#-}
  comm=${comm##*/}
  case "$comm" in sh|bash|zsh|dash|ksh|fish) ;; *) return 1 ;; esac
  argv0=$("$ps_bin" -p "$foreground_pgid" -o args= 2>/dev/null) || return 1
  argv0=${argv0%%[[:space:]]*}
  argv0=${argv0#-}
  argv0=${argv0##*/}
  [ "$argv0" = "$comm" ] || return 1
  rows=$("$ps_bin" -axo pid=,pgid=,ppid= 2>/dev/null) || return 1
  printf '%s\n' "$rows" | awk -v root="$pane_pid" -v target="$foreground_pgid" '
    {
      parent[$1] = $3
      if ($1 == target) found++
      if ($2 == target) group++
      if ($3 == target) child++
    }
    END {
      if (found != 1 || group != 1 || child != 0) exit 1
      pid = target
      for (depth = 0; depth < 256; depth++) {
        if (pid == root) exit 0
        if (!(pid in parent) || parent[pid] <= 1 || parent[pid] == pid) exit 1
        pid = parent[pid]
      }
      exit 1
    }
  '
}

fm_backend_tmux_idle_foreground_shell_pid() {  # <target>
  local attempt=0 max_attempts=${FM_BACKEND_TMUX_IDLE_SHELL_PROOF_POLLS:-10}
  case "$max_attempts" in ''|*[!0-9]*|0) max_attempts=10 ;; esac
  while :; do
    if fm_backend_tmux_idle_foreground_shell_sample "$1"; then
      return 0
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -lt "$max_attempts" ] || return 1
    sleep 0.1
  done
}

fm_backend_tmux_bun_agent_state() {  # <target> <comm> [bun-realpath] [omp-realpath] -> alive|ambiguous|unreadable
  local target=$1 comm=$2 expected_bun=${3:-} expected_omp=${4:-} pane_pid foreground_pid args
  pane_pid=$(tmux display-message -p -t "$target" '#{pane_pid}' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  case "$pane_pid" in ''|*[!0-9]*) printf 'unreadable'; return 0 ;; esac
  foreground_pid=$(ps -o tpgid= -p "$pane_pid" 2>/dev/null | tr -d '[:space:]') || {
    printf 'unreadable'
    return 0
  }
  case "$foreground_pid" in ''|*[!0-9]*|0|1) printf 'unreadable'; return 0 ;; esac
  args=$(ps -o args= -p "$foreground_pid" 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  if [ -n "$expected_bun" ] && [ -n "$expected_omp" ] \
     && FM_OMP_PROCESS_EXPECTED_BUN="$expected_bun" FM_OMP_PROCESS_EXPECTED_BIN="$expected_omp" \
       fm_omp_process_matches "$comm" "$args" "$foreground_pid"; then
    printf 'alive'
  else
    printf 'ambiguous'
  fi
}

# A Hermes process is attributed by the recorded executable in its argv
# (v0.20.0's Python script launcher) or, because v0.23.1's shell launcher
# chain execs `python3 -I -c <script> "$@"` with no executable path left in
# argv, by this task's own `chat --tui --in <worktree>` launch arguments.
fm_backend_tmux_hermes_agent_state() {  # <target> <absolute-hermes-bin> [task-worktree] -> alive|ambiguous|unreadable
  local target=$1 expected=$2 worktree=${3:-} ps_bin=${FM_TMUX_PS_BIN:-ps} pane_pid foreground_pid comm args
  case "$expected" in /*) ;; *) printf 'unreadable'; return 0 ;; esac
  [ -x "$expected" ] || { printf 'unreadable'; return 0; }
  pane_pid=$(tmux display-message -p -t "$target" '#{pane_pid}' 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  case "$pane_pid" in ''|*[!0-9]*) printf 'unreadable'; return 0 ;; esac
  foreground_pid=$("$ps_bin" -o tpgid= -p "$pane_pid" 2>/dev/null | tr -d '[:space:]') || {
    printf 'unreadable'
    return 0
  }
  case "$foreground_pid" in ''|*[!0-9]*|0|1) printf 'unreadable'; return 0 ;; esac
  comm=$("$ps_bin" -p "$foreground_pid" -o comm= 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  comm=$(printf '%s' "$comm" | tr -d '[:space:]')
  comm=${comm#-}
  args=$("$ps_bin" -p "$foreground_pid" -o args= 2>/dev/null) || {
    printf 'unreadable'
    return 0
  }
  case "$comm" in hermes|python|python[0-9]|python[0-9].[0-9]*) ;; *) printf 'ambiguous'; return 0 ;; esac
  case " $args " in
    *" $expected "*) printf 'alive'; return 0 ;;
  esac
  case "$worktree" in
    /*)
      case " $args " in
        *" chat --tui --in $worktree "*) printf 'alive'; return 0 ;;
      esac
      ;;
  esac
  printf 'ambiguous'
}

# fm_backend_tmux_agent_state: recovery-grade harness-agent state for one
# recorded target. See bin/fm-backend.sh's fm_backend_agent_state for the
# shared state vocabulary and docs/tmux-backend.md "Agent liveness probe" for
# the empirical basis. Tmux silently falls back to the active window when a
# named target is absent, so the exact recorded window must appear in a
# successful session inventory before its foreground command can be trusted.
# An omitted window or a definitive missing-session/server response is
# `missing`; any other inventory or pane read failure is `unreadable`, so a
# transient tmux problem never licenses a duplicate.
fm_backend_tmux_agent_state() {  # <target> [bun-realpath] [omp-realpath] [hermes-bin] [hermes-worktree]
  local target=$1 expected_bun=${2:-} expected_omp=${3:-} expected_hermes=${4:-} expected_hermes_worktree=${5:-}
  local comm session window windows inventory_status
  case "$target" in
    *:*:*|'':*|*:'') printf 'unreadable'; return 0 ;;
    *:*) ;;
    *) printf 'unreadable'; return 0 ;;
  esac
  session=${target%%:*}
  window=${target#*:}
  if windows=$(LC_ALL=C tmux list-windows -t "$session" -F '#{window_name}' 2>&1); then
    inventory_status=0
  else
    inventory_status=$?
  fi
  if [ "$inventory_status" -ne 0 ]; then
    case "$windows" in
      *"can't find session:"*|*"no server running on "*|*"error connecting to "*" (No such file or directory)"|*"error connecting to "*" (Connection refused)")
        printf 'missing'
        ;;
      *)
        printf 'unreadable'
        ;;
    esac
    return 0
  fi
  if ! printf '%s\n' "$windows" | grep -Fqx "$window"; then
    printf 'missing'
    return 0
  fi

  comm=$(fm_backend_tmux_current_command "$target") || {
    printf 'unreadable'
    return 0
  }
  comm=${comm#-}
  case "$comm" in
    zsh|bash|sh|dash|ash|ksh|mksh|tcsh|csh|fish) printf 'dead'; return 0 ;;
    '') printf 'unreadable'; return 0 ;;
  esac
  if [ -n "$expected_bun" ] && [ "$expected_bun" = "$expected_omp" ]; then
    fm_backend_tmux_bun_agent_state "$target" "$comm" "$expected_bun" "$expected_omp"
    return 0
  fi
  if [ -n "$expected_hermes" ]; then
    fm_backend_tmux_hermes_agent_state "$target" "$expected_hermes" "$expected_hermes_worktree"
    return 0
  fi
  case "$comm" in
    *claude*|*codex*|*opencode*|*grok*|*kimi*|*hermes*|devin|*devin*|agy|pi|pi-signed|pi-launcher|Pi) printf 'alive' ;;
    bun|omp|cli.js) fm_backend_tmux_bun_agent_state "$target" "$comm" "$expected_bun" "$expected_omp" ;;
    *) printf 'ambiguous' ;;
  esac
}

# Backward-compatible three-state view for callers that only need a yes/no
# agent verdict. The detailed state contract is owned by fm_backend_agent_state.
fm_backend_tmux_agent_alive() {  # <target>
  case "$(fm_backend_tmux_agent_state "$1")" in
    alive) printf 'alive' ;;
    dead|missing) printf 'dead' ;;
    *) printf 'unknown' ;;
  esac
}
