#!/usr/bin/env bash
# tests/fm-backend-tmux-smoke.test.sh - real tmux smoke test for the tmux
# session-provider adapter (bin/backends/tmux.sh), the P1 checklist item
# "run a real tmux smoke test (create session, send text + Enter, capture,
# list, kill)" from data/fm-backend-design-d7/report.md. Every other suite in
# this repo fakes tmux; this one is the one place that talks to a REAL tmux
# server, isolated on a private socket (`-L`) so it never touches the host's
# actual sessions.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup_all; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

wait_for_capture_text() {  # <target> <text> [samples]
  local target=$1 text=$2 samples=${3:-100} out i=0
  while [ "$i" -lt "$samples" ]; do
    out=$(fm_backend_tmux_capture "$target" 200 2>/dev/null || true)
    case "$out" in
      *"$text"*) return 0 ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
REAL_TMUX=$(command -v tmux)
SOCKET="fm-backend-smoke-$$"
SHIM_DIR=
trap cleanup_all EXIT

cleanup_all() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  [ -n "${SHIM_DIR:-}" ] && rm -rf "$SHIM_DIR"
}

# A `tmux` shim on PATH that transparently redirects every call to the private
# socket, so bin/backends/tmux.sh's bare `tmux ...` invocations never touch the
# host's real sessions.
SHIM_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-backend-smoke.XXXXXX")
cat > "$SHIM_DIR/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM_DIR/tmux"
PATH="$SHIM_DIR:$PATH"
export PATH
# The stale-target cases drive the real bin/fm-send.sh against a temp home;
# exempt them from the gate refusal like the shared test helpers do.
export FM_GATE_REFUSE_BYPASS=1

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "fm_backend_source tmux failed"

SESSION="smoke"
WINDOW="fm-smoke1"
TARGET="$SESSION:$WINDOW"

# --- create session ----------------------------------------------------------

tmux new-session -d -s "$SESSION" -x 200 -y 50 \
  || fail "real tmux: new-session failed"
fm_backend_tmux_create_task "$SESSION" "$WINDOW" "$HOME" \
  || fail "fm_backend_tmux_create_task failed to create the task window"
tmux list-windows -t "$SESSION" -F '#{window_name}' | grep -qx "$WINDOW" \
  || fail "created window is not visible in the real session"

# A second create for the SAME window name must refuse (mirrors fm-spawn.sh's
# duplicate-window guard).
if fm_backend_tmux_create_task "$SESSION" "$WINDOW" "$HOME" 2>/dev/null; then
  fail "fm_backend_tmux_create_task should refuse an existing window name"
fi
pass "real tmux: fm_backend_tmux_create_task creates a window and refuses a duplicate"

# --- send text + Enter -------------------------------------------------------

# A newly-created interactive shell can exist before its startup files and line
# editor are ready to accept Enter. Prove command execution with an output token
# that does not appear contiguously in the command, retrying the harmless probe
# until the shell acknowledges it.
SHELL_READY=false
for _ in $(seq 1 100); do
  tmux send-keys -t "$TARGET" C-c
  tmux send-keys -t "$TARGET" -l "printf 'shell-%s\\n' ready"
  tmux send-keys -t "$TARGET" Enter
  if wait_for_capture_text "$TARGET" "shell-ready" 10; then
    SHELL_READY=true
    break
  fi
done
[ "$SHELL_READY" = true ] || fail "the tmux task shell did not become ready"

tmux send-keys -t "$TARGET" "cd /tmp && PS1='smoke\$ ' && clear && printf 'setup-%s\\n' ready" Enter
wait_for_capture_text "$TARGET" "setup-ready" || fail "the tmux task shell did not complete setup"

fm_backend_tmux_send_text_line "$TARGET" "printf 'captain-on-deck-%s\\n' line" \
  || fail "fm_backend_tmux_send_text_line failed"
wait_for_capture_text "$TARGET" "captain-on-deck-line" \
  || fail "fm_backend_tmux_send_text_line did not execute"
out=$(fm_backend_tmux_capture "$TARGET" 20) || fail "fm_backend_tmux_capture failed after send_text_line"
case "$out" in
  *captain-on-deck-line*) : ;;
  *) fail "real tmux: fm_backend_tmux_send_text_line did not submit and echo the line"$'\n'"$out" ;;
esac
pass "real tmux: fm_backend_tmux_send_text_line sends literal text and submits with Enter"

# --- send_literal + send_key(Enter), the two-step form fm-spawn.sh uses for the
# harness launch command (literal send, settle, then a separate Enter) --------

fm_backend_tmux_send_literal "$TARGET" "printf 'literal-then-key-%s\\n' captain" \
  || fail "fm_backend_tmux_send_literal failed"
fm_backend_tmux_send_key "$TARGET" Enter || fail "fm_backend_tmux_send_key Enter failed"
wait_for_capture_text "$TARGET" "literal-then-key-captain" \
  || fail "fm_backend_tmux_send_literal + fm_backend_tmux_send_key Enter did not execute"
out=$(fm_backend_tmux_capture "$TARGET" 20) || fail "fm_backend_tmux_capture failed after send_literal+send_key"
case "$out" in
  *literal-then-key-captain*) : ;;
  *) fail "real tmux: send_literal + send_key(Enter) did not submit and echo the line"$'\n'"$out" ;;
esac
pass "real tmux: fm_backend_tmux_send_literal + fm_backend_tmux_send_key Enter submit as two separate steps"

# --- capture bounds -----------------------------------------------------------
# Print enough numbered lines to overflow the pane's visible height, then
# confirm a small capture window (-S -N) surfaces only the RECENT tail (the
# earliest lines scroll out of a small window) while a large one reaches back
# far enough to still see the earliest line - the same -S -N bounding fm-peek.sh
# and fm-watch.sh rely on for a bounded, cheap pane read.
fm_backend_tmux_send_text_line "$TARGET" "for i in \$(seq 1 80); do echo tag-line-\$i; done"
wait_for_capture_text "$TARGET" "tag-line-80" \
  || fail "the numbered output did not complete before capture"
small=$(fm_backend_tmux_capture "$TARGET" 3) || fail "fm_backend_tmux_capture (small window) failed"
case "$small" in
  *tag-line-1$'\n'*) fail "a 3-line capture should not still see the very first numbered line"$'\n'"$small" ;;
esac
case "$small" in
  *tag-line-80*) : ;;
  *) fail "a 3-line capture should still contain the most recent output"$'\n'"$small" ;;
esac
large=$(fm_backend_tmux_capture "$TARGET" 200) || fail "fm_backend_tmux_capture (large window) failed"
case "$large" in
  *tag-line-1$'\n'*) : ;;
  *) fail "a 200-line capture should reach back far enough to see the first numbered line"$'\n'"$large" ;;
esac
pass "real tmux: fm_backend_tmux_capture's -S -N bound trims old history for a small window and reaches it for a large one"

# --- resolve_bare_selector (live-window-listing) -----------------------------

resolved=$(fm_backend_tmux_resolve_bare_selector "$WINDOW") \
  || fail "fm_backend_tmux_resolve_bare_selector failed to find the live window"
[ "$resolved" = "$TARGET" ] || fail "fm_backend_tmux_resolve_bare_selector resolved to '$resolved', expected '$TARGET'"
pass "real tmux: fm_backend_tmux_resolve_bare_selector (list-live) finds the created window by name"

if fm_backend_tmux_resolve_bare_selector "no-such-window-xyz" 2>/dev/null; then
  fail "fm_backend_tmux_resolve_bare_selector should fail for a nonexistent window"
fi
pass "real tmux: fm_backend_tmux_resolve_bare_selector fails for a window that does not exist"

# --- typed text refuses stale task names before typing or Enter --------------

# A synthetic line reader records every submission, including empty Enter
# retries, without starting a model or depending on an interactive shell's init.
text_receiver() {  # <window> <log>
  tmux new-window -d -t "$SESSION:" -n "$1" \
    "bash -c 'printf \"text-receiver-ready\\n\"; while IFS= read -r line; do printf \"%s\\n\" \"\$line\" >> \"\$1\"; done' _ '$2'" \
    || fail "real tmux: text receiver $1 failed"
  wait_for_capture_text "$SESSION:$1" text-receiver-ready \
    || fail "real tmux: text receiver $1 did not become ready"
}

text_receiver fm-api-v2 "$SHIM_DIR/prefix-text"
text_receiver fm-release.0 "$SHIM_DIR/dotted-text"
TEXT_HOME="$SHIM_DIR/text-home"
mkdir -p "$TEXT_HOME/state" "$TEXT_HOME/config" "$TEXT_HOME/data"

for stale_window in fm-api fm-release; do
  case "$stale_window" in
    fm-api) sibling=fm-api-v2; log="$SHIM_DIR/prefix-text" ;;
    *) sibling=fm-release.0; log="$SHIM_DIR/dotted-text" ;;
  esac
  before=$(fm_backend_tmux_capture "$SESSION:$sibling" 200)
  verdict=$(fm_backend_tmux_send_text_submit "$SESSION:$stale_window" /clear 1 0.1 0)
  after=$(fm_backend_tmux_capture "$SESSION:$sibling" 200)
  [ "$before" = "$after" ] && [ ! -e "$log" ] \
    || fail "direct text submit changed the sibling of $stale_window"
  [ "$verdict" = send-failed ] \
    || fail "direct text submit to $stale_window returned '$verdict', expected send-failed"

  # Legacy records have neither an explicit backend nor a bound pane id.
  printf 'window=%s:%s\nharness=codex\nkind=ship\n' \
    "$SESSION" "$stale_window" > "$TEXT_HOME/state/${stale_window#fm-}.meta"
  for selector in "${stale_window#fm-}" "$stale_window"; do
    send_rc=0
    env -u FM_TASK_ID -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
      -u FM_DATA_OVERRIDE -u FM_PROJECTS_OVERRIDE \
      PATH="$SHIM_DIR:$PATH" FM_HOME="$TEXT_HOME" FM_SEND_RETRIES=1 FM_SEND_SLEEP=0.1 FM_SEND_SETTLE=0 \
      bash "$ROOT/bin/fm-send.sh" "$selector" /clear \
      > "$SHIM_DIR/send.out" 2> "$SHIM_DIR/send.err" || send_rc=$?
    [ "$send_rc" -eq 1 ] \
      || fail "fm-send $selector should refuse a stale task, got exit $send_rc: $(cat "$SHIM_DIR/send.err")"
    grep -q 'send failed' "$SHIM_DIR/send.err" \
      || fail "fm-send $selector did not report the text-send failure: $(cat "$SHIM_DIR/send.err")"
    after=$(fm_backend_tmux_capture "$SESSION:$sibling" 200)
    [ "$before" = "$after" ] && [ ! -e "$log" ] \
      || fail "fm-send $selector changed the sibling pane"
  done
done
pass "real tmux: direct and legacy task text sends refuse gone prefix and dotted targets without changing siblings"

# A key sent to a vanished window must not prefix-match the live sibling either,
# and the cheap target-exists probe the interrupt path consults must agree.
for stale_window in fm-api fm-release; do
  case "$stale_window" in
    fm-api) sibling=fm-api-v2; log="$SHIM_DIR/prefix-text"; sentinel=key-prefix-sentinel ;;
    *) sibling=fm-release.0; log="$SHIM_DIR/dotted-text"; sentinel=key-dotted-sentinel ;;
  esac
  tmux send-keys -t "$SESSION:$sibling" -l "$sentinel"
  before=$(fm_backend_tmux_capture "$SESSION:$sibling" 200)
  case "$before" in
    *"$sentinel"*) : ;;
    *) fail "real tmux: key-path sentinel did not reach live window $sibling" ;;
  esac
  if fm_backend_target_exists tmux "$SESSION:$stale_window"; then
    fail "real tmux: fm_backend_target_exists accepted vanished prefix target $stale_window"
  fi
  if fm_backend_send_key tmux "$SESSION:$stale_window" Enter; then
    fail "real tmux: fm_backend_send_key sent Enter to vanished prefix target $stale_window"
  fi
  after=$(fm_backend_tmux_capture "$SESSION:$sibling" 200)
  [ "$before" = "$after" ] && [ ! -e "$log" ] \
    || fail "real tmux: key send to vanished target $stale_window changed sibling $sibling"
done
fm_backend_target_exists tmux "$SESSION:fm-api-v2" \
  || fail "real tmux: fm_backend_target_exists refused live window fm-api-v2"
fm_backend_send_key tmux "$SESSION:fm-api-v2" Enter \
  || fail "real tmux: fm_backend_send_key refused live window fm-api-v2"
for _ in $(seq 1 50); do [ -f "$SHIM_DIR/prefix-text" ] && break; sleep 0.1; done
[ -f "$SHIM_DIR/prefix-text" ] && [ "$(cat "$SHIM_DIR/prefix-text")" = key-prefix-sentinel ] \
  || fail "real tmux: exact key send did not submit the typed sentinel to fm-api-v2: $(cat "$SHIM_DIR/prefix-text" 2>/dev/null)"
pass "real tmux: key sends and target-exists require exact membership and do not prefix-match a live sibling"

log="$SHIM_DIR/live-text"
text_receiver fm-api "$log"
verdict=$(fm_backend_tmux_send_text_submit "$SESSION:fm-api" /clear 1 0.1 0)
[ "$verdict" != send-failed ] || fail "text submit refused live window fm-api"
[ -f "$log" ] && [ "$(cat "$log")" = /clear ] \
  && [ "$(wc -l < "$log" | tr -d ' ')" = 1 ] \
  || fail "text submit did not send /clear exactly once to fm-api: $(cat "$log" 2>/dev/null)"
pass "real tmux: an exact live window text submit types and submits once"

# --- kill and recovery-grade missing-window classification ------------------

fm_backend_tmux_kill "$TARGET"
if tmux list-windows -t "$SESSION" -F '#{window_name}' 2>/dev/null | grep -qx "$WINDOW"; then
  fail "fm_backend_tmux_kill did not remove the window"
fi
state=$(fm_backend_agent_state tmux "$TARGET")
[ "$state" = missing ] \
  || fail "a real missing window in a readable session should classify as missing, got '$state'"
# Best-effort contract: killing an already-gone window must not error.
fm_backend_tmux_kill "$TARGET" || fail "fm_backend_tmux_kill on an already-dead target must stay best-effort (never fail)"
pass "real tmux: kill removes the window and the readable session inventory authoritatively classifies it missing"

cleanup_all
trap - EXIT
