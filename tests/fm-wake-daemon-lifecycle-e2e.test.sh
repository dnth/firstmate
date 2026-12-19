#!/usr/bin/env bash
# tests/fm-wake-daemon-lifecycle-e2e.test.sh - the watcher + supervise-daemon
# lifecycle, end to end, over one shared state root and a shimmed tmux:
#
#   routine status -> self-handled, queued
#   terminal status written while the watcher is DOWN -> caught on restart (catch-up)
#   drain queued records -> exactly ONE captain-relevant digest is buffered
#   housekeeping catch-all scan -> NO duplicate digest
#   buffered digest flushes to the supervisor pane as exactly ONE submission
#   stale working-pane: transient (self + marker) -> persistent (escalates once,
#     clears its marker) -> resumed/busy (clears without escalating)
#
# This proves the operator-visible routing/queueing/dedupe behavior through real
# fm-watch.sh runs plus the daemon's own functions. The captain-relevant
# status-phrase matrix and the lock-primitive races stay as focused units
# (fm-daemon.test.sh, fm-watcher-lock.test.sh) - an e2e cannot deterministically
# cover a race, and the phrase list is a product contract worth a dedicated test.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
DAEMON="$ROOT/bin/fm-supervise-daemon.sh"

# Source the daemon's pure functions (its main loop is guarded out under sourcing).
if [ -z "${FM_TEST_DAEMON_SOURCED:-}" ]; then
  export FM_TEST_DAEMON_SOURCED=1
  # shellcheck source=/dev/null
  . "$DAEMON"
fi

TMP_ROOT=$(fm_test_tmproot fm-wake-daemon-e2e)

# Run the daemon-managed watcher once: under the supervise-daemon (away mode) the
# watcher is one-shot - it exits with a single reason line on EVERY wake and the
# daemon does the triage. This e2e exercises exactly that path, so it runs with
# state/.afk present (which the daemon owns) to keep the watcher one-shot; the
# always-on standalone triage is covered by fm-watch-triage.test.sh. fakebin
# shadows tmux. Echoes nothing; the caller reads $out.
run_watcher_once() {
  local state=$1 fakebin=$2 out=$3
  mkdir -p "$state"
  date '+%s' > "$state/.afk"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 50
}

ack_handled_wakes() {  # <state> <drain-stderr>
  local state=$1 drain_err=$2 sequence generation
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$drain_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$drain_err")
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# --- Phase 1: routine self-handled, queued; terminal caught after restart ---
test_routine_then_terminal_after_restart() {
  local dir state fakebin out drain_out drain_err status_file
  dir=$(make_supercase wd-lifecycle)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  drain_err="$dir/drain.err"
  status_file="$state/task-w1.status"

  # A routine status fires a signal; the watcher queues it and exits.
  printf 'working: building\n' > "$status_file"
  run_watcher_once "$state" "$fakebin" "$out" || fail "watcher did not exit for the routine signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not report the routine signal"

  # Drain it and route through the daemon: a routine status self-handles.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2> "$drain_err" \
    || fail "drain after routine signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "routine signal was not queued"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $status_file" "$state"
  ack_handled_wakes "$state" "$drain_err" || fail "routine wake acknowledgement failed"
  [ ! -s "$state/.subsuper-escalations" ] || fail "routine status was escalated by the daemon"

  # The watcher is now DOWN (one-shot exit). A terminal status lands while it is
  # down; the next watcher run must catch it up (losslessness across restart).
  printf 'done: PR https://example.test/pr/900\n' >> "$status_file"
  : > "$out"
  run_watcher_once "$state" "$fakebin" "$out" || fail "restarted watcher did not exit for the terminal signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "terminal signal written while watcher down was not caught on restart"

  # Drain and route the terminal: exactly ONE digest is buffered.
  : > "$drain_out"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2> "$drain_err" \
    || fail "drain after terminal signal failed"
  FM_STATE_OVERRIDE="$state" handle_wake "signal: $status_file" "$state"
  ack_handled_wakes "$state" "$drain_err" || fail "terminal wake acknowledgement failed"
  [ -s "$state/.subsuper-escalations" ] || fail "captain-relevant terminal status was not buffered"
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" -eq 1 ] \
    || fail "expected exactly one buffered digest after the terminal signal"

  # The catch-all heartbeat scan must NOT re-escalate the same status (no dup).
  FM_STATE_OVERRIDE="$state" housekeeping "$state"
  [ "$(wc -l < "$state/.subsuper-escalations" | tr -d ' ')" -eq 1 ] \
    || fail "catch-all scan duplicated the already-buffered digest"

  # With afk active, the buffered digest flushes to the supervisor pane as ONE
  # submission (one typed line + one Enter), then the buffer clears.
  local sent
  sent="$dir/sent.log"; : > "$sent"
  : > "$dir/pane.txt"
  afk_enter "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_PANE_ALIVE=1 FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_ESCALATE_BATCH_SECS=0 escalate_flush "$state" \
    || fail "escalate_flush failed for the buffered digest"
  [ "$(grep -c '\[ENTER\]' "$sent")" -eq 1 ] || fail "buffered digest was not submitted exactly once"
  [ ! -s "$state/.subsuper-escalations" ] || fail "buffer not cleared after a successful flush"
  pass "lifecycle: routine self-handles, terminal survives a watcher restart, buffers once, no dup, injects once"
}

test_decision_only_recovery_routes_before_acknowledgement() {
  local dir state fakebin daemon_bin expected marker sent capture
  dir=$(make_supercase wd-decision-only-recovery)
  state="$dir/state"
  fakebin="$dir/fakebin"
  daemon_bin="$dir/daemon-bin"
  expected="decision-task [key=release-route] needs-decision: choose the guarded release route"
  marker="$state/.watcher-down"
  sent="$dir/sent.log"
  capture="$dir/pane.txt"
  mkdir -p "$daemon_bin"
  : > "$sent"
  : > "$capture"
  printf 'needs-decision [key=release-route]: choose the guarded release route\nworking: unrelated progress after the decision\n' \
    > "$state/decision-task.status"
  afk_enter "$state"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_publish "$2" downtime
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "decision-only recovery marker could not be published"

  cat > "$daemon_bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --ack-through ]; then
  grep -F "$FM_EXPECTED_DECISION" "$FM_EXPECTED_SENT" >/dev/null \
    || { printf 'decision acknowledgement ran before confirmed decision injection\n' >&2; exit 91; }
  printf 'ack-after-decision\n' > "$FM_STATE_OVERRIDE/.decision-ack-order"
fi
exec "$FM_REAL_WAKE_DRAIN" "$@"
SH
  chmod +x "$daemon_bin/fm-wake-drain.sh"

  FM_DAEMON_DIR="$daemon_bin" \
    FM_REAL_WAKE_DRAIN="$DRAIN" \
    FM_EXPECTED_DECISION="$expected" \
    FM_EXPECTED_SENT="$sent" \
    FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=1 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state" \
    || fail "decision-only durable recovery failed"

  grep -F "$expected" "$sent" >/dev/null \
    || fail "decision-only recovery omitted the buried open decision from its injection"
  if grep -F 'check: rearm-resurface' "$sent" >/dev/null; then
    fail "decision-only recovery injected a synthetic fallback beside its current decision"
  fi
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "decision-only recovery acknowledged before its escalation buffer was injected"
  [ -e "$state/.decision-ack-order" ] \
    || fail "decision-only recovery did not prove routing before acknowledgement"
  case "$(cat "$marker" 2>/dev/null || true)" in
    acked:handling:*) ;;
    *) fail "decision-only recovery did not retire its handled recovery episode" ;;
  esac
  pass "lifecycle: decision-only recovery routes the buried decision before acknowledgement"
}

test_decision_route_failure_retains_recovery_for_retry() {
  local dir state fakebin daemon_bin expected marker sent capture
  dir=$(make_supercase wd-decision-route-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  daemon_bin="$dir/daemon-bin"
  expected="decision-retry [key=release-route] needs-decision: preserve this choice for retry"
  marker="$state/.watcher-down"
  sent="$dir/sent.log"
  capture="$dir/pane.txt"
  mkdir -p "$daemon_bin" "$state/.subsuper-recovery-escalations"
  : > "$sent"
  : > "$capture"
  printf 'needs-decision [key=release-route]: preserve this choice for retry\nworking: unrelated progress after the decision\n' \
    > "$state/decision-retry.status"
  afk_enter "$state"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_publish "$2" downtime
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "decision retry recovery marker could not be published"

  cat > "$daemon_bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --ack-through ]; then
  printf 'ack-attempted\n' > "$FM_STATE_OVERRIDE/.decision-ack-attempt"
fi
exec "$FM_REAL_WAKE_DRAIN" "$@"
SH
  chmod +x "$daemon_bin/fm-wake-drain.sh"

  if FM_DAEMON_DIR="$daemon_bin" \
    FM_REAL_WAKE_DRAIN="$DRAIN" \
    FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=1 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state" \
    2> "$dir/failed-route.err"; then
    fail "decision routing failure was reported as acknowledged"
  fi

  [ ! -e "$state/.decision-ack-attempt" ] \
    || fail "decision routing failure still invoked recovery acknowledgement"
  case "$(cat "$marker" 2>/dev/null || true)" in
    pending:handling:*|announced:handling:*) ;;
    *) fail "decision routing failure retired its recovery episode" ;;
  esac

  rmdir "$state/.subsuper-recovery-escalations" \
    || fail "decision routing failure fixture could not restore its projection path"
  FM_DAEMON_DIR="$daemon_bin" \
    FM_REAL_WAKE_DRAIN="$DRAIN" \
    FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=1 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state" \
    || fail "retained decision recovery could not be retried"

  [ -e "$state/.decision-ack-attempt" ] \
    || fail "successful decision retry did not reach recovery acknowledgement"
  grep -F "$expected" "$sent" >/dev/null \
    || fail "successful decision retry did not inject the retained decision"
  case "$(cat "$marker" 2>/dev/null || true)" in
    acked:handling:*) ;;
    *) fail "successful decision retry did not retire its handled recovery episode" ;;
  esac
  pass "lifecycle: failed decision routing retains recovery for a successful retry"
}

test_incomplete_decision_capture_retains_recovery() {
  local mode dir state daemon_bin marker expected
  for mode in truncated remove-capture; do
    dir=$(make_supercase "wd-decision-$mode")
    state="$dir/state"
    daemon_bin="$dir/daemon-bin"
    marker="$state/.watcher-down"
    expected="decision-$mode [key=route] needs-decision: retain this decision after $mode output"
    mkdir -p "$daemon_bin"
    printf 'needs-decision [key=route]: retain this decision after %s output\nworking: later progress\n' "$mode" \
      > "$state/decision-$mode.status"

    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_recovery_marker_publish "$2" downtime
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "$mode recovery marker could not be published"

    cat > "$daemon_bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --ack-through ]; then
  printf 'ack-attempted\n' > "$FM_STATE_OVERRIDE/.decision-ack-attempt"
  exec "$FM_REAL_WAKE_DRAIN" "$@"
fi
case "$FM_DECISION_CAPTURE_MODE" in
  truncated)
    raw=$(mktemp "$FM_STATE_OVERRIDE/.truncated-drain.XXXXXX") || exit 1
    raw_err=$(mktemp "$FM_STATE_OVERRIDE/.truncated-drain.XXXXXX") || { rm -f "$raw"; exit 1; }
    rc=0
    "$FM_REAL_WAKE_DRAIN" > "$raw" 2> "$raw_err" || rc=$?
    sed '/^OPEN DECISIONS: close one by answering it:/,$d' "$raw"
    cat "$raw_err" >&2
    rm -f "$raw" "$raw_err"
    exit "$rc"
    ;;
  remove-capture)
    probe="decision-capture-probe-$$"
    printf '%s\n' "$probe"
    removed=false
    for candidate in "$FM_STATE_OVERRIDE"/.subsuper-wake-drain.*; do
      [ -f "$candidate" ] || continue
      if grep -F -x "$probe" "$candidate" >/dev/null 2>&1; then
        rm -f "$candidate" || exit 1
        removed=true
        break
      fi
    done
    [ "$removed" = true ] || exit 92
    exec "$FM_REAL_WAKE_DRAIN" "$@"
    ;;
  *) exit 93 ;;
esac
SH
    chmod +x "$daemon_bin/fm-wake-drain.sh"

    if FM_DAEMON_DIR="$daemon_bin" \
      FM_REAL_WAKE_DRAIN="$DRAIN" \
      FM_DECISION_CAPTURE_MODE="$mode" \
      FM_STATE_OVERRIDE="$state" \
      FM_ESCALATE_BATCH_SECS=30 \
      handle_durable_wakes "check: rearm-resurface" "$state" \
      2> "$dir/failed-capture.err"; then
      fail "$mode decision capture was reported as acknowledged"
    fi

    [ ! -e "$state/.decision-ack-attempt" ] \
      || fail "$mode decision capture still invoked recovery acknowledgement"
    case "$(cat "$marker" 2>/dev/null || true)" in
      pending:handling:*|announced:handling:*) ;;
      *) fail "$mode decision capture retired its recovery episode" ;;
    esac
    FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/retry.out" 2> "$dir/retry.err" \
      || fail "$mode decision capture did not remain retryable"
    grep -F "$expected" "$dir/retry.out" >/dev/null \
      || fail "$mode decision capture lost the open decision before retry"
  done
  pass "lifecycle: incomplete decision captures retain recovery and remain retryable"
}

test_decision_injection_failure_retains_recovery() {
  local dir state fakebin daemon_bin marker expected sent capture
  dir=$(make_supercase wd-decision-injection-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  daemon_bin="$dir/daemon-bin"
  marker="$state/.watcher-down"
  expected="decision-inject [key=route] needs-decision: retry after injection recovers"
  sent="$dir/sent.log"
  capture="$dir/pane.txt"
  mkdir -p "$daemon_bin"
  : > "$sent"
  : > "$capture"
  printf 'needs-decision [key=route]: retry after injection recovers\nworking: later progress\n' \
    > "$state/decision-inject.status"
  afk_enter "$state"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_publish "$2" downtime
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "injection retry recovery marker could not be published"

  cat > "$daemon_bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --ack-through ]; then
  printf 'ack-attempted\n' > "$FM_STATE_OVERRIDE/.decision-ack-attempt"
fi
exec "$FM_REAL_WAKE_DRAIN" "$@"
SH
  chmod +x "$daemon_bin/fm-wake-drain.sh"

  if FM_DAEMON_DIR="$daemon_bin" \
    FM_REAL_WAKE_DRAIN="$DRAIN" \
    FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=0 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state"; then
    fail "unconfirmed decision injection was reported as acknowledged"
  fi

  [ ! -e "$state/.decision-ack-attempt" ] \
    || fail "unconfirmed decision injection still invoked recovery acknowledgement"
  if [ -s "$state/.subsuper-escalations" ]; then
    fail "unconfirmed decision injection leaked its current projection into the unrelated escalation buffer"
  fi
  case "$(cat "$marker" 2>/dev/null || true)" in
    pending:handling:*|announced:handling:*) ;;
    *) fail "unconfirmed decision injection retired its recovery episode" ;;
  esac

  FM_DAEMON_DIR="$daemon_bin" \
    FM_REAL_WAKE_DRAIN="$DRAIN" \
    FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=1 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state" \
    || fail "retained decision injection could not be retried"

  grep -F "$expected" "$sent" >/dev/null \
    || fail "successful injection retry omitted the retained decision"
  case "$(cat "$marker" 2>/dev/null || true)" in
    acked:handling:*) ;;
    *) fail "successful injection retry did not retire its handled recovery episode" ;;
  esac
  pass "lifecycle: unconfirmed decision injection retains recovery for retry"
}

test_decision_retry_rebuilds_current_projection() {
  local dir state fakebin daemon_bin marker sent capture expected
  dir=$(make_supercase wd-decision-current-projection)
  state="$dir/state"
  fakebin="$dir/fakebin"
  daemon_bin="$dir/daemon-bin"
  marker="$state/.watcher-down"
  sent="$dir/sent.log"
  expected="current-decision [key=current] needs-decision: choose the current route"
  capture="$dir/pane.txt"
  mkdir -p "$daemon_bin"
  : > "$sent"
  : > "$capture"
  printf 'blocked [key=route]: obsolete route blocker\n' > "$state/worker-a.status"
  printf 'blocked [key=access]: obsolete access blocker\n' > "$state/worker-b.status"
  afk_enter "$state"

  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_recovery_marker_publish "$2" downtime
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "current-projection recovery marker could not be published"

  cat > "$daemon_bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = --ack-through ]; then
  grep -F "$FM_EXPECTED_DECISION" "$FM_EXPECTED_SENT" >/dev/null \
    || { printf 'acknowledgement ran before current decision delivery\n' >&2; exit 91; }
  ! grep -F 'obsolete route blocker' "$FM_EXPECTED_SENT" \
    || { printf 'acknowledgement accepted a superseded route blocker\n' >&2; exit 92; }
  ! grep -F 'obsolete access blocker' "$FM_EXPECTED_SENT" \
    || { printf 'acknowledgement accepted a superseded access blocker\n' >&2; exit 93; }
  ! grep -F 'check: rearm-resurface' "$FM_EXPECTED_SENT" \
    || { printf 'acknowledgement accepted a synthetic fallback beside a current decision\n' >&2; exit 94; }
  printf 'ack-after-current-decision\n' > "$FM_STATE_OVERRIDE/.decision-ack-order"
fi
exec "$FM_REAL_WAKE_DRAIN" "$@"
SH
  chmod +x "$daemon_bin/fm-wake-drain.sh"

  for retry in 1 2; do
    if FM_DAEMON_DIR="$daemon_bin" \
      FM_REAL_WAKE_DRAIN="$DRAIN" \
      FM_STATE_OVERRIDE="$state" \
      FM_ESCALATE_BATCH_SECS=30 \
      FM_FAKE_TMUX_PANE_ALIVE=0 \
      FM_FAKE_TMUX_SENT="$sent" \
      FM_FAKE_TMUX_CAPTURE="$capture" \
      PATH="$fakebin:$PATH" \
      handle_durable_wakes "check: rearm-resurface" "$state"; then
      fail "failed retry $retry was acknowledged"
    fi
  done
  [ ! -s "$state/.subsuper-escalations" ] \
    || fail "failed retries leaked decision renderings into the unrelated escalation buffer"

  printf 'captain-held [key=route]: tracked by worker-a-route\n' >> "$state/worker-a.status"
  printf 'captain-held [key=access]: tracked by worker-b-access\n' >> "$state/worker-b.status"
  printf 'needs-decision [key=current]: choose the current route\n' > "$state/current-decision.status"

  FM_DAEMON_DIR="$daemon_bin" \
    FM_REAL_WAKE_DRAIN="$DRAIN" \
    FM_EXPECTED_DECISION="$expected" \
    FM_EXPECTED_SENT="$sent" \
    FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=1 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state" \
    || fail "current decision recovery failed after retries"

  grep -F "$expected" "$sent" >/dev/null \
    || fail "current decision was not delivered after retries"
  [ "$(grep -o -F "$expected" "$sent" | wc -l | tr -d '[:space:]')" -eq 1 ] \
    || fail "current decision was duplicated in the accepted recovery digest"
  [ -e "$state/.decision-ack-order" ] \
    || fail "recovery acknowledgement did not wait for current decision delivery"
  case "$(cat "$marker" 2>/dev/null || true)" in
    acked:handling:*) ;;
    *) fail "current decision recovery did not retire after confirmed delivery" ;;
  esac
  pass "lifecycle: retries rebuild a current decision-only recovery projection"
}

test_terminal_signal_retry_rebuilds_with_current_decision() {
  local dir state fakebin terminal sent capture expected_terminal expected_decision marker
  dir=$(make_supercase wd-terminal-signal-retry)
  state="$dir/state"
  fakebin="$dir/fakebin"
  terminal="$state/retry-terminal.status"
  sent="$dir/sent.log"
  capture="$dir/pane.txt"
  marker="$state/.watcher-down"
  expected_terminal="retry-terminal.status: done: durable terminal needs delivery"
  expected_decision="current-decision [key=current] needs-decision: choose the recovery route"
  : > "$sent"
  : > "$capture"
  printf 'done: durable terminal needs delivery\n' > "$terminal"
  append_wake "$state" signal retry-terminal.status "signal: $terminal" \
    || fail "terminal signal could not be queued"
  afk_enter "$state"

  if FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=0 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state"; then
    fail "failed terminal delivery was acknowledged"
  fi
  [ -s "$state/.wake-queue" ] \
    || fail "failed terminal delivery removed its durable queue row"
  case "$(cat "$marker" 2>/dev/null || true)" in
    pending:handling:*|announced:handling:*) ;;
    *) fail "failed terminal delivery retired its recovery episode" ;;
  esac

  printf 'captain-held [key=route]: waiting for captain recovery choice\n' > "$state/held-route.status"
  printf 'needs-decision [key=current]: choose the recovery route\n' > "$state/current-decision.status"

  FM_STATE_OVERRIDE="$state" \
    FM_ESCALATE_BATCH_SECS=30 \
    FM_FAKE_TMUX_PANE_ALIVE=1 \
    FM_FAKE_TMUX_SENT="$sent" \
    FM_FAKE_TMUX_CAPTURE="$capture" \
    PATH="$fakebin:$PATH" \
    handle_durable_wakes "check: rearm-resurface" "$state" \
    || fail "terminal recovery retry failed"

  grep -F "$expected_terminal" "$sent" >/dev/null \
    || fail "terminal signal was acknowledged without being rendered after retry"
  grep -F "$expected_decision" "$sent" >/dev/null \
    || fail "retry omitted the current recovery decision"
  [ ! -s "$state/.wake-queue" ] \
    || fail "successful terminal retry did not acknowledge its durable row"
  case "$(cat "$marker" 2>/dev/null || true)" in
    acked:handling:*) ;;
    *) fail "successful terminal retry did not retire its recovery episode" ;;
  esac
  pass "lifecycle: failed terminal retry rebuilds its durable signal with current decisions"
}

# --- Phase 2: stale working-pane transient -> persistent -> resumed ----------
test_stale_pane_transient_persistent_resume() {
  local dir state fakebin win key resumed_gen
  dir=$(make_supercase wd-stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  win="sess:fm-stale-w2"
  key=$(printf '%s' "stale-w2" | tr ':/.' '___')
  printf 'working: compiling\n' > "$state/stale-w2.status"

  # Transient: first stale observation self-handles and records a marker.
  stale_marker_record "$win" "$state"
  case "$(FM_STATE_OVERRIDE="$state" classify_stale "$win" "$state")" in
    self\|*) : ;;
    *) fail "transient stale did not self-handle" ;;
  esac
  [ -e "$state/.subsuper-stale-$key" ] || fail "transient stale did not record a persistence marker"

  # Persistent: the marker ages past the threshold and the pane is still idle, so
  # housekeeping escalates exactly once and clears the marker.
  printf 'idle prompt $\n' > "$dir/pane.txt"
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  : > "$state/.subsuper-escalations" 2>/dev/null || true
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state" \
    2>"$dir/housekeeping.err"
  [ ! -s "$dir/housekeeping.err" ] \
    || fail "missing task metadata leaked a raw read error: $(cat "$dir/housekeeping.err")"
  [ -s "$state/.subsuper-escalations" ] || fail "persistent stale did not escalate"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "stale marker not cleared after escalation"

  # Resumed: a fresh transient marker but the crew is provably working again ->
  # housekeeping clears the marker without escalating. The proof is the crew's
  # own semantic busy-state record (bin/fm-busy-lib.sh), not rendered pane text.
  stale_marker_record "$win" "$state"
  echo $(( $(date +%s) - 500 )) > "$state/.subsuper-stale-$key"
  printf 'Working...\n' > "$dir/pane.txt"
  fm_write_meta "$state/stale-w2.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  resumed_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" stale-w2)
  "$ROOT/bin/fm-busy-event.sh" apply "$state" stale-w2 busy --gen "$resumed_gen" \
    --source pi-ext --event agent-start
  : > "$state/.subsuper-escalations"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=240 housekeeping "$state"
  [ ! -e "$state/.subsuper-stale-$key" ] || fail "resumed stale marker was not cleared"
  [ ! -s "$state/.subsuper-escalations" ] || fail "resumed (busy) stale was escalated"
  pass "lifecycle: stale pane transient self-handles, persistent escalates once and clears, resumed clears quietly"
}

test_backlog_reconciliation_reads_one_due_snapshot() (
  local dir state task i out count
  dir=$(make_supercase wd-due-snapshot)
  state="$dir/state"
  mkdir -p "$dir/hold-bin"
  _FM_CLASSIFY_LIB_DIR="$dir/hold-bin"
  export FM_TEST_DUE_ROWS="$dir/due.tsv" FM_TEST_DUE_READS="$dir/reads.log" FM_TEST_DUE_FAIL="$dir/fail"
  cat > "$dir/hold-bin/fm-captain-hold.sh" <<'SH'
#!/usr/bin/env bash
[ "$#" -eq 1 ] && [ "$1" = due ] || exit 2
printf 'read\n' >> "$FM_TEST_DUE_READS"
[ ! -e "$FM_TEST_DUE_FAIL" ] || exit 2
cat "$FM_TEST_DUE_ROWS"
printf 'live-1\t2026-08-15\tChanged choice\tnew#0\n' > "$FM_TEST_DUE_ROWS"
SH
  chmod +x "$dir/hold-bin/fm-captain-hold.sh"
  : > "$dir/due.tsv"
  : > "$dir/reads.log"
  for i in $(seq 1 20); do
    task=live-$i
    printf '%s\t2026-08-15\tChoose %s\told#0\n' "$task" "$task" >> "$dir/due.tsv"
    escalate_add "$state" "deliver $task" "$task" decision "$task" backlog 'old#0'
  done
  escalate_add "$state" 'retire old lifecycle' live-1 decision live-1 backlog 'previous#0'
  escalate_add "$state" 'retire deferred call' deferred decision deferred backlog 'old#0'
  escalate_add "$state" 'retire blocked call' blocked decision blocked backlog 'old#0'
  escalate_add "$state" 'keep plain event'
  out=$(escalate_buffer_reconcile "$state" "$state/.subsuper-escalations") || fail "reconcile backlog snapshot"
  count=$(grep -c '^read$' "$dir/reads.log")
  [ "$count" -eq 1 ] || fail "20 due advisories read $count board snapshots"
  for i in $(seq 1 20); do
    assert_contains "$out" "deliver live-$i" "batch snapshot omitted a current due call"
  done
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -eq 21 ] || fail "batch retained stale backlog advisories: $out"
  assert_contains "$out" 'keep plain event' "batch snapshot dropped a plain event"
  escalate_buffer_reconcile_inplace "$state" "$state/.subsuper-escalations" || fail "refresh snapshot in place"
  [ "$(grep -c '^read$' "$dir/reads.log")" -eq 2 ] || fail "next reconciliation did not read exactly one fresh snapshot"
  [ "$(cat "$state/.subsuper-escalations")" = 'keep plain event' ] || fail "next batch reused obsolete due identities"
  escalate_buffer_reconcile_inplace "$state" "$state/.subsuper-escalations" || fail "reconcile plain events"
  [ "$(grep -c '^read$' "$dir/reads.log")" -eq 2 ] || fail "plain events unnecessarily read the board"
  : > "$state/.subsuper-escalations"
  for i in $(seq 1 20); do
    escalate_add "$state" "deliver live-$i" "live-$i" decision "live-$i" backlog 'old#0'
  done
  : > "$dir/fail"
  out=$(escalate_buffer_reconcile "$state" "$state/.subsuper-escalations") || fail "reconcile failed snapshot"
  [ "$(grep -c '^read$' "$dir/reads.log")" -eq 3 ] || fail "failed snapshot retried per row"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" -eq 20 ] || fail "failed snapshot did not preserve fail-open delivery"
  rm "$dir/fail"
  : > "$dir/due.tsv"
  out=$(escalate_buffer_reconcile "$state" "$state/.subsuper-escalations") || fail "reconcile empty snapshot"
  [ "$(grep -c '^read$' "$dir/reads.log")" -eq 4 ] || fail "empty snapshot reread per row"
  [ -z "$out" ] || fail "successful empty snapshot retained obsolete due calls"
  pass "backlog reconciliation shares one bounded snapshot and refreshes it for each batch"
)

# shellcheck disable=SC2030,SC2031 # the ( ) body is the subshell this fixture scopes its env to
test_backlog_due_recovery_delivers_and_retires() (
  local dir state fakebin task marker out channel key endpoint ident before after
  command -v tasks-axi >/dev/null 2>&1 || fail "backlog recovery test needs tasks-axi"
  dir=$(make_supercase wd-backlog-due)
  state="$dir/state"
  fakebin="$dir/fakebin"
  mkdir -p "$dir/data" "$dir/config"
  cp "$ROOT/.tasks.toml" "$dir/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  export FM_CAPTAIN_HOLD_TODAY=2026-08-16 FM_CAPTAIN_HOLD_REVIEW_DAYS=14
  export PATH="$fakebin:$PATH"
  for task in due-answer due-release due-completed due-overlap; do
    (cd "$dir" && tasks-axi add "$task" "Choose $task" --kind captain --repo sample >/dev/null) || fail "create due call"
    case "$task" in
      due-completed) printf 'done: investigation completed\n' > "$state/$task.status" ;;
      due-overlap) printf 'needs-decision [key=due-overlap]: choose the status-backed option\n' > "$state/$task.status" ;;
    esac
    FM_CAPTAIN_HOLD_NOW=2026-08-01T00:00:00Z "$ROOT/bin/fm-captain-hold.sh" hold "$task" --reason pending >/dev/null || fail "hold due call"
    case "$task" in
      due-answer|due-release) [ ! -e "$state/$task.status" ] || fail "board-only fixture has a status file" ;;
    esac
    if fm_advisory_superseded "$state" "$task" decision "$task" backlog '2026-08-01T00:00:00Z#0'; then
      fail "live backlog call was considered superseded without a status file"
    fi
  done
  printf 'needs-decision [key=route]: choose the status route\n' > "$state/status-choice.status"
  out=$(FM_WAKE_DRAIN_DECISION_REVISIONS=1 "$DRAIN" 2> "$dir/revisions.tsv") || fail "drain retained-status calls"
  assert_contains "$out" 'due-completed [key=due-completed] needs-decision: Choose due-completed (due for review since 2026-08-15)' "completed status log hid the due call"
  while IFS=$(printf '\t') read -r channel task key endpoint ident; do
    [ "$channel" = DECISION_REVISION ] && [ "$task" = due-completed ] || continue
    [ "$key" = due-completed ] && [ "$endpoint" = backlog ] && [ "$ident" = '2026-08-01T00:00:00Z#0' ] || fail "due call inherited its completed status revision"
    if fm_advisory_superseded "$state" "$task" decision "$key" "$endpoint" "$ident"; then
      fail "completed status settled the live backlog call"
    fi
  done < "$dir/revisions.tsv"
  assert_grep "$(printf 'DECISION_REVISION\tdue-completed\tdue-completed\tbacklog\t2026-08-01T00:00:00Z#0')" "$dir/revisions.tsv" "due call carried no backlog revision"
  assert_contains "$out" 'due-overlap [key=due-overlap] needs-decision: choose the status-backed option' "drain omitted the overlapping status row"
  mkdir -p "$dir/daemon-bin"
  cat > "$dir/daemon-bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
"$FM_REAL_WAKE_DRAIN" "$@" || exit "$?"
if [ "$#" -eq 0 ]; then
  printf 'resolved [key=due-overlap]: status choice settled\n' >> "$FM_STATE_OVERRIDE/due-overlap.status"
fi
SH
  chmod +x "$dir/daemon-bin/fm-wake-drain.sh"
  : > "$dir/sent.log"
  : > "$dir/pane.txt"
  export FM_FAKE_TMUX_SENT="$dir/sent.log" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_PANE_ALIVE=1
  afk_enter "$state"
  marker="$state/.watcher-down"
  bash -c '. "$1"; fm_recovery_marker_publish "$2" downtime' \
    _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "publish backlog recovery marker"
  FM_DAEMON_DIR="$dir/daemon-bin" FM_REAL_WAKE_DRAIN="$DRAIN" \
    handle_durable_wakes "check: rearm-resurface" "$state" || fail "due-call terminator invalidated recovery capture"
  for task in due-answer due-release due-completed due-overlap; do
    assert_grep "$task [key=$task] needs-decision:" "$dir/sent.log" "recovery omitted a live backlog call"
  done
  assert_no_grep 'due-overlap [key=due-overlap] needs-decision: choose the status-backed option' "$dir/sent.log" "settled status decision stayed deliverable"
  assert_grep 'due-overlap [key=due-overlap] needs-decision: Choose due-overlap (due for review since 2026-08-15)' "$dir/sent.log" "overlapping due decision lost its backlog revision"
  assert_grep 'status-choice [key=route] needs-decision: choose the status route' "$dir/sent.log" "due-call capture swallowed the unrelated status decision"
  case "$(cat "$marker")" in
    acked:handling:*) ;;
    *) fail "due-call recovery retained the episode after delivery" ;;
  esac
  printf 'Proceed.\n' > "$dir/answer.txt"
  # Release is attended-only: the captain returns before releasing the calls.
  afk_exit "$state"
  "$ROOT/bin/fm-captain-hold.sh" answer due-answer --decision-file "$dir/answer.txt" >/dev/null || fail "answer backlog call"
  "$ROOT/bin/fm-captain-hold.sh" answer due-release --decision-file "$dir/answer.txt" --release >/dev/null || fail "release backlog call"
  "$ROOT/bin/fm-captain-hold.sh" answer due-completed --decision-file "$dir/answer.txt" >/dev/null || fail "answer call with completed status"
  "$ROOT/bin/fm-captain-hold.sh" answer due-overlap --decision-file "$dir/answer.txt" --release >/dev/null || fail "release overlapping call"
  for task in due-answer due-release due-completed due-overlap; do
    fm_advisory_superseded "$state" "$task" decision "$task" backlog '2026-08-01T00:00:00Z#0' || fail "settled backlog call stayed current"
    escalate_add "$state" "old $task decision" "$task" decision "$task" backlog '2026-08-01T00:00:00Z#0' || fail "buffer settled call"
  done
  out=$(escalate_buffer_reconcile "$state" "$state/.subsuper-escalations") || fail "reconcile settled backlog advisories"
  [ -z "$out" ] || fail "settled backlog advisories remained deliverable: $out"
  escalate_buffer_reconcile_inplace "$state" "$state/.subsuper-escalations" || fail "retire old buffered lifecycles"
  before=$(grep -Fc 'due-release [key=due-release] needs-decision:' "$dir/sent.log")
  FM_CAPTAIN_HOLD_NOW=2026-08-02T00:00:00Z "$ROOT/bin/fm-captain-hold.sh" hold due-release --reason second >/dev/null || fail "rehold delivered call"
  export FM_CAPTAIN_HOLD_TODAY=2026-08-17
  fm_advisory_superseded "$state" due-release decision due-release backlog '2026-08-01T00:00:00Z#0' || fail "old lifecycle stayed current after rehold"
  # The next recovery replay runs in the away-mode daemon, whose injection is
  # presence-gated on the away record.
  afk_enter "$state"
  for _ in first same; do
    bash -c '. "$1"; fm_recovery_marker_publish "$2" downtime' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "publish reheld recovery"
    handle_durable_wakes "check: rearm-resurface" "$state" || fail "deliver reheld recovery"
    after=$(grep -Fc 'due-release [key=due-release] needs-decision:' "$dir/sent.log")
    [ "$after" -eq "$((before + 1))" ] || fail "new lifecycle failed to deliver once or same lifecycle repeated"
  done
  assert_grep "$(printf 'due-release\tdecision\tdue-release\tbacklog\t2026-08-02T00:00:00Z#1')" "$state/.subsuper-advisory-acked" "delivery ledger lost the new lifecycle identity"
  pass "due calls retain backlog freshness with absent, completed, and overlapping status logs"
)

# shellcheck disable=SC2030,SC2031 # the ( ) body is the subshell this fixture scopes its env to
test_over_cap_decision_batches_still_deliver() (
  local mode dir state fakebin task title marker line emitted i
  title=$(python3 -c 'print("x" * 220)')
  for mode in status backlog; do
    dir=$(make_supercase "wd-over-cap-$mode")
    state="$dir/state"
    fakebin="$dir/fakebin"
    mkdir -p "$dir/data" "$dir/config" "$dir/daemon-bin"
    cp "$ROOT/.tasks.toml" "$dir/.tasks.toml"
    printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
    export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
    export FM_CAPTAIN_HOLD_TODAY=2026-08-16 FM_CAPTAIN_HOLD_REVIEW_DAYS=14
    export PATH="$fakebin:$PATH"
    printf 'Captain hold set: 2026-08-01T00:00:00Z\nCaptain hold review by: 2026-08-15\n' > "$dir/body.txt"
    for i in {1..19}; do
      task="cap-$i"
      if [ "$mode" = status ]; then
        printf 'needs-decision [key=%s]: %s\n' "$task" "$title" > "$state/$task.status"
      else
        (cd "$dir" && tasks-axi add "$task" "$title" --kind captain >/dev/null \
          && tasks-axi hold "$task" --kind captain --reason pending >/dev/null \
          && tasks-axi update "$task" --body-file "$dir/body.txt" >/dev/null) || fail "create capped backlog fixture"
      fi
    done
    cat > "$dir/daemon-bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 0 ]; then
  "$FM_REAL_WAKE_DRAIN" > "$FM_CAP_CAPTURE" || exit "$?"
  cat "$FM_CAP_CAPTURE"
else
  exec "$FM_REAL_WAKE_DRAIN" "$@"
fi
SH
    chmod +x "$dir/daemon-bin/fm-wake-drain.sh"
    : > "$dir/sent.log"
    : > "$dir/pane.txt"
    export FM_FAKE_TMUX_SENT="$dir/sent.log" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_FAKE_TMUX_PANE_ALIVE=1
    afk_enter "$state"
    marker="$state/.watcher-down"
    bash -c '. "$1"; fm_recovery_marker_publish "$2" downtime' _ "$ROOT/bin/fm-wake-lib.sh" "$marker" || fail "publish capped recovery"
    FM_DAEMON_DIR="$dir/daemon-bin" FM_REAL_WAKE_DRAIN="$DRAIN" FM_CAP_CAPTURE="$dir/capture.txt" \
      handle_durable_wakes "check: rearm-resurface" "$state" || fail "$mode capped capture dropped the batch"
    assert_grep 'more omitted (byte cap)' "$dir/capture.txt" "$mode batch did not reach the section cap: $(cat "$dir/capture.txt")"
    emitted=0
    while IFS= read -r line; do
      case "$line" in cap-*) ;; *) continue ;; esac
      emitted=$((emitted + 1))
      assert_grep "$line" "$dir/sent.log" "$mode capped batch omitted a rendered decision from delivery"
    done < "$dir/capture.txt"
    [ "$emitted" -gt 0 ] && [ "$emitted" -lt 19 ] || fail "$mode capped fixture did not emit a partial batch"
    assert_no_grep 'OPEN DECISIONS: 1 more omitted' "$dir/sent.log" "omission summary became an advisory"
    case "$(cat "$marker")" in acked:handling:*) ;; *) fail "$mode capped recovery did not retire" ;; esac
  done
  pass "over-cap status and backlog batches deliver every rendered decision without consuming summary revisions"
)

test_over_cap_decision_batches_still_deliver || fail "capped decision batches failed"

test_backlog_reconciliation_reads_one_due_snapshot || fail "backlog snapshot batching failed"

test_backlog_due_recovery_delivers_and_retires || fail "backlog due recovery failed"

test_routine_then_terminal_after_restart
test_decision_only_recovery_routes_before_acknowledgement
test_decision_route_failure_retains_recovery_for_retry
test_incomplete_decision_capture_retains_recovery
test_decision_injection_failure_retains_recovery
test_decision_retry_rebuilds_current_projection
test_terminal_signal_retry_rebuilds_with_current_decision
test_stale_pane_transient_persistent_resume
