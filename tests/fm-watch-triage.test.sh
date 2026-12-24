#!/usr/bin/env bash
# tests/fm-watch-triage.test.sh - the always-on wake triage built into
# bin/fm-watch.sh and the shared classifier (bin/fm-classify-lib.sh). The watcher
# now absorbs the benign majority of wakes in bash and exits ONLY on an actionable
# wake, so firstmate's LLM re-arms once per actionable event instead of once per
# wake. These tests cover the classifier predicates as pure functions, then drive
# a real fm-watch.sh subprocess to assert the behavioral contract:
# provably-working no-verb wakes absorbed (no exit, no queue entry, suppressor
# advanced, beacon fresh), stopped-crew no-verb wakes surfaced (queue + exit),
# provably-working stale panes absorbed-then-escalated past the threshold,
# terminal-looking stale status lines overridden by an active run, the heartbeat
# backstop fail-safe, and afk coherence (no double-triage while the away-mode
# daemon owns supervision).
#
# This file defines every case but runs only part 1 of them; the "parts"
# section at the end owns which cases tests/fm-watch-triage-part2.test.sh and
# tests/fm-watch-triage-part3.test.sh run.
#
# Daemon-side classification/injection lives in fm-daemon.test.sh; watcher/lock
# liveness in fm-watcher-lock.test.sh; the durable-queue safety matrix in
# fm-wake-queue.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

WATCH="${FM_WATCH_BIN:-$ROOT/bin/fm-watch.sh}"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-tests)

ack_stopped_cycle() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-cycle-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# Common watcher knobs: tight poll/grace, no check or heartbeat cadence unless a
# test overrides them, so a test only exercises the path it targets. FM_CREW_STATE_BIN
# points at the case's hermetic fake fm-crew-state.sh (installed by make_case) so the
# absorb-only-when-provably-working triage reads a canned verdict; a test fixes that
# verdict via FM_FAKE_CREW_STATE in its environment before calling watch_bg.
# Echo batching is default-on in production, so it is disabled here unless a case
# opts in through its config file: these cases assert which wake class a
# signal belongs to, and the batching suite owns the window's own behavior.
watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  # env(1) parses the extra assignments after expansion; a bare "$@" word list
  # would make them the command name instead.
  env PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_CONFIG_OVERRIDE="${state%/state}/config" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" &
}

# Wait up to <limit> 0.1s ticks while <pid> stays alive; 0 if still alive, 1 if it died.
wait_live() {
  local pid=$1 limit=${2:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 0
}

# Wait until the watcher has completed a whole poll cycle, or exited first.
# The beacon is touched at the top of each poll, so observing two distinct
# mtimes proves the cycle between them completed instead of passing vacuously
# while a loaded machine is still doing bounded watcher startup work.
wait_poll_cycle() {  # <state> <pid> [limit-ticks]
  local state=$1 pid=$2 limit=${3:-300} beat first now i=0
  beat="$state/.last-watcher-beat"
  rm -f "$beat"
  first=""
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    first=$(file_mtime "$beat")
    [ -n "$first" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    now=$(file_mtime "$beat")
    if [ -n "$now" ] && [ "$now" != "$first" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

wait_numeric_file() {
  local file=$1 limit=${2:-30} i=0 value
  while [ "$i" -lt "$limit" ]; do
    value=$(cat "$file" 2>/dev/null || true)
    case "$value" in
      ''|*[!0-9]*) ;;
      *) return 0 ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Portable mtime in epoch seconds. Platform-detected, never the `stat -f || stat -c`
# fallback (which writes a partial filesystem dump on Linux; see fm-watch.sh).
file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# Set <file>'s mtime to exactly <epoch> seconds, for aging a busy-turn marker by
# a precise amount (touch -t takes a local-time stamp, not an epoch, on both
# platforms, so convert via BSD `date -r` or GNU `date -d @`).
set_mtime() {  # <epoch> <file>
  local epoch=$1 f=$2 stamp
  if stamp=$(date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$f"
  else
    stamp=$(date -d "@$epoch" +%Y%m%d%H%M.%S)
    touch -t "$stamp" "$f"
  fi
}

# Signature a primed .seen-* marker must hold so the per-poll signal scan does not
# fire on a pre-existing status (mirrors fm-watch.sh's stat_sig exactly).
seen_sig() {
  if [ "$(uname)" = Darwin ]; then stat -f '%i:%z:%Fm' "$1" 2>/dev/null; else stat -c '%i:%s:%.9Y' "$1" 2>/dev/null; fi
}

# Prime <file>'s .seen-* suppressor to its CURRENT signature, so the per-poll
# no-verb signal scan (which watches every *.turn-ended for an inode:size:mtime change)
# treats a just-created or just-backdated turn-ended marker as already seen.
# Busy-turn-age fixtures create/backdate turn-ended directly (there is no real
# harness touching it), so without this the marker's own first sighting would
# fire an unrelated "signal:" wake and mask the busy-turn-age assertion under
# test. Call again after any further touch/set_mtime on the same file.
prime_turnend_seen() {  # <file>
  local f=$1 base
  base=$(basename "$f" | tr '.' '_')
  printf '%s' "$(seen_sig "$f")" > "$(dirname "$f")/.seen-$base"
}

record_pi_busy() {  # <state-dir> <id>
  local state=$1 id=$2 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" busy --gen "$gen" \
    --source pi-ext --event agent-start
}

# --- echo-batching and churn fixtures ---------------------------------------
# Point the watcher at a case-local config dir and opt it into pane-churn absorb.
churn_config() {  # <case-dir>
  local cfg="$1/config"
  mkdir -p "$cfg"
  : > "$cfg/turnend-churn-absorb"
  printf '%s\n' "$cfg"
}

# Age the persisted echo batch's opening epoch so its window is due without a
# test sleeping for the production 60-300s bound. Only the first line's epoch
# moves; later entries keep their own times.
backdate_echo_batch() {  # <state-dir> <seconds-overdue>
  local state=$1 overdue=$2 file="$1/.echo-batch" stamp tmp
  stamp=$(( $(date +%s) - overdue ))
  tmp="$file.tmp.$$"
  awk -F '\t' -v s="$stamp" 'BEGIN { OFS = "\t" } { if (NR == 1) $1 = s; print }' \
    "$file" > "$tmp" && mv -f "$tmp" "$file"
}

wait_echo_batch_entries() {  # <state-dir> <count> [limit-ticks]
  local state=$1 want=$2 limit=${3:-100} i=0 got
  while [ "$i" -lt "$limit" ]; do
    got=0
    [ -f "$state/.echo-batch" ] && got=$(grep -c . "$state/.echo-batch" 2>/dev/null || true)
    [ "${got:-0}" -ge "$want" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# A task whose panes stay busy (so the staleness backbone does not pre-empt the
# batch), whose meta/marker pair is a live incarnation, and whose fake crew state
# is supplied by the caller.
make_echo_task() {  # <case-dir> <id> <gen>
  local dir=$1 id=$2 gen=$3
  local window="test:fm-$id"
  printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=%s\n' "$window" "$gen" > "$dir/state/$id.meta"
  : > "$dir/state/$id.turn-ended.$gen"
  record_pi_busy "$dir/state" "$id" >/dev/null
}

# A pane capture containing OMP's live blocking status line. R2/R3 require it.
blocking_capture() {  # <path>
  printf '%s\n' '⎋ Blocking…' '  (waiting on the supervisor)' > "$1"
}

# Wait until the watcher records an absorbed wake matching <needle> in its
# triage log. 1 if the watcher exits first (i.e. it surfaced the wake instead).
wait_for_absorbed() {  # <state> <pid> <needle> [limit-ticks]
  local state=$1 pid=$2 needle=$3 limit=${4:-100} i=0
  while [ "$i" -lt "$limit" ]; do
    grep -Fq "$needle" "$state/.watch-triage.log" 2>/dev/null && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Wait for one triage-log line without requiring the watcher to exit (defer log
# lines land just after the durable batch append).
wait_log_line() {  # <state> <needle> [limit-ticks]
  local state=$1 needle=$2 limit=${3:-100} i=0
  while [ "$i" -lt "$limit" ]; do
    grep -Fq "$needle" "$state/.watch-triage.log" 2>/dev/null && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

reap() { stop_pid "$1"; }

# --- watcher stop contract (tests/wake-helpers.sh) --------------------------
# Every watcher test here ends by stopping a live fm-watch.sh, and a watcher
# swallows HUP INT TERM while it is inside wake(). A stop that sends TERM and
# then waits unconditionally therefore blocks forever on such a watcher, which
# is how one wedged watcher consumed a whole CI shard timeout instead of
# failing its own test. Stopping must stay bounded and must actually end the
# process, so drive the helper against a child that ignores every stoppable
# signal.
test_stop_pid_ends_a_term_immune_child() {
  local dir probe rc_file done_file kid_file kid pid i=0 rc
  dir=$(make_case stop-pid-term-immune)
  probe="$dir/term-immune.sh"; rc_file="$dir/rc"; done_file="$dir/done"; kid_file="$dir/kid"
  cat > "$probe" <<'SH'
#!/usr/bin/env bash
set -u
trap '' HUP INT TERM
printf '%s\n' "$$" > "$1"
while :; do sleep 0.05; done
SH
  chmod +x "$probe"
  (
    bash "$probe" "$kid_file" &
    wait_for_exit "$!" 2
    printf '%s\n' "$?" > "$rc_file"
    : > "$done_file"
  ) &
  pid=$!
  while [ "$i" -lt 300 ] && [ ! -e "$done_file" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  kid=$(cat "$kid_file" 2>/dev/null || true)
  if [ ! -e "$done_file" ]; then
    [ -z "$kid" ] || kill -KILL "$kid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "stopping a watcher that ignores SIGTERM never returned"
  fi
  wait "$pid" 2>/dev/null || true
  rc=$(cat "$rc_file")
  [ "$rc" = 124 ] || fail "a child that outlived its wait reported exit $rc instead of the 124 timeout"
  [ -n "$kid" ] || fail "the term-immune probe never recorded its pid"
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$kid" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
  done
  if kill -0 "$kid" 2>/dev/null; then
    kill -KILL "$kid" 2>/dev/null || true
    fail "a child that ignores SIGTERM survived the stop"
  fi
  pass "stopping a watcher that ignores SIGTERM is bounded and leaves no survivor"
}

# --- pure classifier predicates (fm-classify-lib.sh) ------------------------

test_signal_reason_is_actionable_classifier() {
  local dir state
  dir=$(make_case classify-signal); state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/a.status"
  signal_reason_is_actionable "$state/a.status" && fail "benign working: signal classified actionable"
  printf 'working: x\nneeds-decision: pick A or B\n' > "$state/b.status"
  signal_reason_is_actionable "$state/b.status" || fail "captain-relevant signal classified benign"
  : > "$state/c.turn-ended"
  signal_reason_is_actionable "$state/c.turn-ended" && fail "a bare turn-ended marker classified actionable"
  # Coalesced batch: one benign + one captain-relevant -> actionable.
  signal_reason_is_actionable "$state/a.status" "$state/b.status" || fail "coalesced benign+actionable not actionable"
  pass "signal_reason_is_actionable: benign absorbed, captain verbs and coalesced batches surfaced"
}

test_done_artifact_requires_exact_markers() {
  status_done_line_has_artifact "done: ready in branch fm/task" ship local-only task \
    || fail "local-only delivery marker was rejected"
  status_done_line_has_artifact "done: not ready in branch fm/task" ship local-only task \
    && fail "local-only prose containing the marker was accepted"
  status_done_line_has_artifact "done: conclusion - report at data/scout/report.md" scout scout scout \
    || fail "scout report path was rejected"
  status_done_line_has_artifact "done: conclusion - report at data/scout/report.md.bak" scout scout scout \
    && fail "scout report lookalike suffix was accepted"
  pass "done artifact checks require exact delivery markers"
}

test_signal_span_surfaces_actionable_before_later_routine() {
  local dir state statusf record
  dir=$(make_case signal-span-actionable)
  state="$dir/state"
  statusf="$state/span.status"
  printf 'blocked: release approval required\nworking: collecting notes\n' > "$statusf"
  # Exercise the public span classifier directly, then assert the actionable
  # event is retained even though the latest line is routine.
  if ! record=$(status_span_first_actionable_record "$statusf" 0); then
    fail "the status span with a buried blocker was classified as routine"
  fi
  case "$record" in
    *'blocked: release approval required'*) ;;
    *) fail "the span classifier omitted the buried blocker: $record" ;;
  esac
  pass "an actionable status remains surfaced when a later routine append would hide it"
}

# Resolve the watcher's classification start offset the way fm-watch.sh does,
# through the production wake library rather than a copy of its marker parsing.
seen_offset_through_wake_lib() {  # <state> <status-file>
  FM_STATE_OVERRIDE="$1" bash -c '
    set -u
    . "$1/bin/fm-classify-lib.sh"
    . "$1/bin/fm-wake-lib.sh"
    fm_wake_signal_seen_size "$2" "$3"
  ' _ "$ROOT" "$1" "$2"
}

test_legacy_seen_marker_rejects_mtime_preserved_replacement() {
  local dir state statusf marker inode size before after
  dir=$(make_case legacy-seen-offset)
  state="$dir/state"
  statusf="$state/legacy.status"
  printf 'done: PR ready\n' > "$statusf"
  size=$(wc -c < "$statusf"); size=${size//[[:space:]]/}
  if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    inode=$(stat -f '%i' "$statusf")
  else
    inode=$(stat -c '%i' "$statusf")
  fi
  # A pre-sidecar watcher marker: the inode:size:mtime signature of the log it
  # had already classified, with no endpoint sidecar beside it.
  marker="$state/.seen-legacy_status"
  printf '%s:%s:%s' "$inode" "$size" 1700000000 > "$marker"

  before=$(seen_offset_through_wake_lib "$state" "$statusf")
  [ "$before" = "$size" ] \
    || fail "the marker for this exact log did not resolve its recorded offset: $before"
  if status_span_first_actionable_record "$statusf" "$before" >/dev/null; then
    fail "an already-classified span was replayed as actionable"
  fi

  # Restore a different log object over the same path with its timestamp
  # preserved, so only identity distinguishes it from the classified one.
  printf 'done: PR ready\n' > "$dir/restored.tmp"
  touch -r "$statusf" "$dir/restored.tmp"
  mv -f "$dir/restored.tmp" "$statusf"

  after=$(seen_offset_through_wake_lib "$state" "$statusf")
  [ "$after" = 0 ] \
    || fail "a replaced status log kept the old marker's byte offset: $after"
  status_span_first_actionable_record "$statusf" "$after" >/dev/null \
    || fail "the replacement's actionable event stayed suppressed"
  pass "a pre-sidecar seen marker is trusted only for the log it was written against"
}

test_stale_is_terminal_classifier() {
  local dir state
  dir=$(make_case classify-stale); state="$dir/state"
  printf 'done: ready in branch fm/x\n' > "$state/term.status"
  stale_is_terminal "sess:fm-term" "$state" || fail "terminal stale status not classified terminal"
  fm_write_meta "$state/herdr-term.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-term.status"
  stale_is_terminal "default:w1:p2" "$state" || fail "terminal herdr stale status not resolved through metadata"
  printf 'working: compiling\n' > "$state/nonterm.status"
  stale_is_terminal "sess:fm-nonterm" "$state" && fail "non-terminal stale classified terminal"
  stale_is_terminal "sess:fm-missing" "$state" && fail "stale with no status classified terminal"
  pass "stale_is_terminal: terminal status surfaces, non-terminal and no-status are benign"
}

test_scan_captain_relevant_statuses_classifier() {
  local dir state out
  dir=$(make_case classify-scan); state="$dir/state"
  printf 'working: a\n' > "$state/one.status"
  printf 'blocked: no perms\n' > "$state/two.status"
  printf 'done: PR https://x/y/pull/1\n' > "$state/three.status"
  out=$(scan_captain_relevant_statuses "$state")
  printf '%s' "$out" | grep -F "two.status" >/dev/null || fail "scan missed a blocked: status"
  printf '%s' "$out" | grep -F "three.status" >/dev/null || fail "scan missed a done: status"
  printf '%s' "$out" | grep -F "one.status" >/dev/null && fail "scan surfaced a benign working: status"
  pass "scan_captain_relevant_statuses lists only captain-relevant statuses"
}

test_classifier_primitives() {
  local dir state open activity
  dir=$(make_case classify-primitives); state="$dir/state"
  printf 'working: a\n\ndone: b\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = "done: b" ] || fail "last_status_line did not return the last non-blank line"
  status_is_captain_relevant "done: b" || fail "done: not recognized as captain-relevant"
  status_is_captain_relevant "needs-decision [key=q1]: b" || fail "keyed needs-decision not recognized as captain-relevant"
  status_is_captain_relevant "working: b" && fail "working: wrongly recognized as captain-relevant"
  # Incident regression: free-text "merged" inside a nonterminal working: line must
  # not become captain-relevant (AFK false-terminal path).
  status_is_captain_relevant \
    "working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved" \
    && fail "working: ... merged #N wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: rebased onto predecessor #76" \
    && fail "working: predecessor prose wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: PR ready checks green merged ready in branch" \
    && fail "working: free-text tokens wrongly recognized as captain-relevant"
  status_is_captain_relevant "done: PR https://x/pull/76 checks green" \
    || fail "genuine done: checks green not captain-relevant"
  status_is_terminal_verb "done: PR https://x/pull/76 checks green" \
    || fail "done: not a terminal verb"
  status_is_terminal_verb "working: rebased onto merged #76" \
    && fail "working: wrongly classed as terminal verb"
  status_is_captain_relevant "merged" || fail "legacy bare merged free-text not captain-relevant"
  status_is_captain_relevant "PR ready https://x/pull/2" \
    || fail "legacy bare PR ready free-text not captain-relevant"
  [ "$(window_to_task "sess:fm-fix-login-k3")" = "fix-login-k3" ] || fail "window_to_task did not strip session+fm- prefix"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  [ "$(window_to_task "default:w1:p2" "$state")" = "herdr-task" ] || fail "window_to_task did not resolve opaque backend target through metadata"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" || fail "FM_CAPTAIN_RE override not honored"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "done: x" && fail "FM_CAPTAIN_RE override did not replace the default verb set"
  FM_CAPTAIN_RE='merged|custom-verb:' status_is_captain_relevant "working: rebased onto merged #76" \
    && fail "FM_CAPTAIN_RE override bypassed working: suppression"
  FM_CAPTAIN_RE='checks green|custom-verb:' status_is_captain_relevant "paused: checks green pending approval" \
    && fail "FM_CAPTAIN_RE override bypassed paused: suppression"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" \
    || fail "nonterminal suppression weakened custom bare-line behavior"
  printf 'needs-decision: should docs mention [key=prose]?\nneeds-decision [key=q1]: real choice\nresolved: docs still mention [key=q1]\nneeds-decision [key=bad key]: malformed\n' > "$state/keys.status"
  open=$(status_open_decisions "$state/keys.status")
  printf '%s' "$open" | grep -F $'q1\t' >/dev/null \
    || fail "a key token in resolved note prose closed the keyed decision"
  printf '%s' "$open" | grep -F $'prose\t' >/dev/null \
    && fail "a key token in note prose changed the decision key"
  printf '%s' "$open" | grep -F $'bad key\t' >/dev/null \
    && fail "an invalid key slug entered the open-decision set"
  cat > "$state/activity.status" <<'EOF'
working [key=phase7]: Phase 7 started
working [key=phase6]: Phase 6 started
working [key=legal]: reviewing legal dependency
done [key=phase6]: Phase 6 completed
resolved [key=phase7]: Phase 7 completed and moved to Done
paused [key=legal]: awaiting external counsel
resolved [key=legal]: legal item returned to the queue
working [key=phase8]: Phase 8 started
EOF
  activity=$(status_open_activities "$state/activity.status")
  printf '%s' "$activity" | grep -F $'phase8\tworking\tPhase 8 started' >/dev/null \
    || fail "the current keyed working phase was not retained"
  printf '%s' "$activity" | grep -F $'phase7\t' >/dev/null \
    && fail "a keyed resolved event did not close the older working phase"
  printf '%s' "$activity" | grep -F $'phase6\t' >/dev/null \
    && fail "a same-key terminal event did not supersede the older working phase"
  printf '%s' "$activity" | grep -F $'legal\t' >/dev/null \
    && fail "a keyed resolved event did not close the declared pause"
  printf 'working: legacy start\ndone: legacy completion\n' > "$state/legacy-activity.status"
  [ -z "$(status_open_activities "$state/legacy-activity.status")" ] \
    || fail "a legacy terminal event did not supersede the default working phase"
  pass "classifier primitives: keyed decisions and activity phases, captain relevance, window-to-task, and overrides"
}

test_decision_fold_correlation_parser() {
  local dir state statusf open activity
  dir=$(make_case classify-correlation); state="$dir/state"; statusf="$state/correlation.status"

  [ "$(status_line_verb "resolved [corr=abc]: decided")" = resolved ] \
    || fail "correlation-only token changed the resolved verb"
  [ "$(status_line_verb "resolved [key=route]: decided")" = resolved ] \
    || fail "key-only token changed the resolved verb"
  [ "$(status_line_verb "resolved [key=route] [corr=abc]: decided")" = resolved ] \
    || fail "key-then-correlation tokens changed the resolved verb"
  [ "$(status_line_verb "resolved [corr=abc] [key=route]: decided")" = resolved ] \
    || fail "correlation-then-key tokens changed the resolved verb"
  [ "$(status_line_verb "resolved: decided")" = resolved ] \
    || fail "token-free resolved line changed the verb"
  [ "$(status_line_verb "  needs-decision: choose")" = needs-decision ] \
    || fail "needs-decision without a space changed the verb"
  [ "$(status_line_verb "merged")" = merged ] \
    || fail "legacy free-text merged line changed the verb"
  [ "$(status_line_verb "done with setup")" = "done with setup" ] \
    || fail "legacy colonless multiword line was truncated"
  [ "$(status_line_verb "working on merged #76")" = "working on merged #76" ] \
    || fail "legacy colonless working line was truncated"
  status_is_terminal_verb "done with setup" \
    && fail "legacy colonless prose became a terminal verb"
  status_is_captain_relevant "working on merged #76" \
    || fail "legacy colonless merged prose lost captain relevance"
  [ "$(status_line_verb "working on merged https://x/pull/76")" = "working on merged https" ] \
    || fail "legacy pre-colon URL prose was reclassified"
  [ "$(status_line_verb "done with setup https://x")" = "done with setup https" ] \
    || fail "legacy terminal-looking URL prose was reclassified"
  status_is_captain_relevant "working on merged https://x/pull/76" \
    || fail "legacy merged URL prose lost captain relevance"
  status_is_terminal_verb "done with setup https://x" \
    && fail "legacy done URL prose became a terminal verb"

  printf 'needs-decision: choose\nresolved [corr=abc]: decided\n' > "$statusf"
  [ -z "$(status_open_decisions "$statusf")" ] \
    || fail "keyless correlation-only resolution left a direct open decision"
  [ -z "$(scan_open_decisions "$state")" ] \
    || fail "keyless correlation-only resolution left a scanned open decision"
  [ -z "$(status_open_activities "$statusf")" ] \
    || fail "keyless correlation-only resolution left an open phase"

  printf 'blocked: cannot proceed\nresolved [corr=abc]: unblocked\n' > "$statusf"
  [ -z "$(status_open_decisions "$statusf")" ] \
    || fail "correlation-only resolution left a direct blocked decision open"
  [ -z "$(scan_open_decisions "$state")" ] \
    || fail "correlation-only resolution left a scanned blocked decision open"

  printf 'needs-decision [key=route]: choose\nresolved [corr=abc] [key=route]: decided\n' > "$statusf"
  [ -z "$(status_open_decisions "$statusf")" ] \
    || fail "keyed correlation-only resolution left an open decision"

  printf 'needs-decision [key=route]: choose\ndone [key=other]: unrelated\n' > "$statusf"
  open=$(status_open_decisions "$statusf")
  printf '%s\n' "$open" | grep -F $'route\tneeds-decision\t' >/dev/null \
    || fail "an unrelated keyed terminal event closed the open decision"
  printf '%s\n' "$open" | grep -F $'other\t' >/dev/null \
    && fail "an unrelated keyed terminal event became an open decision"
  open=$(scan_open_decisions "$state")
  printf '%s\n' "$open" | grep -F $'correlation\troute\tneeds-decision\t' >/dev/null \
    || fail "directory scan lost the still-open keyed decision"

  printf 'working: phase\nresolved [corr=abc]: phase complete\n' > "$statusf"
  activity=$(status_open_activities "$statusf")
  [ -z "$activity" ] || fail "phase fold did not close on correlation-only resolution"
  pass "correlation-only resolution closes keyless and keyed decisions across both folds"
}

# crew_is_provably_working: the absorb-only-when-provably-working predicate. It is
# benign (absorb) ONLY when fm-crew-state.sh reports the crew as working from an
# actively-running pipeline step (source run-step) or a busy pane (source pane);
# everything else - a stale working: status-log line, a finished/parked/failed run,
# an unknown/torn-down crew, or an empty id - is NOT provable, so it surfaces. The
# fake fm-crew-state.sh (FM_CREW_STATE_BIN) returns a canned verdict per case.
test_crew_is_provably_working_classifier() {
  local dir fakebin
  dir=$(make_case provably-working); fakebin="$dir/fakebin"
  # Point the predicate at this case's hermetic fake and drive its verdict per case.
  # export marks the var for the fake subprocess; it is unset again at the end so it
  # cannot leak into a later test (every behavioral test sets its own verdict anyway).
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  crew_is_provably_working a || fail "active run-step not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  crew_is_provably_working a || fail "busy pane not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  ! crew_is_provably_working a || fail "stale status-log working: treated as provably working"
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green'
  ! crew_is_provably_working a || fail "finished run treated as provably working"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_provably_working a || fail "parked run treated as provably working"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  ! crew_is_provably_working a || fail "failed run treated as provably working"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_provably_working a || fail "unknown crew treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: run-step · x'
  ! crew_is_provably_working "" || fail "empty id treated as provably working"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_provably_working: only working+run-step/pane is provable; idle/finished/parked/failed/unknown surface"
}

# status_is_paused: the shared pause verb test both consumers read (so neither
# hardcodes the literal). Matches only the verb before the first colon, so a reason
# that merely mentions "paused" does not false-match, and a genuine blocker stays a
# blocker.
test_status_is_paused_classifier() {
  status_is_paused 'paused: holding for the upstream release' || fail "paused verb not recognized"
  status_is_paused '  paused:   waiting on a rate-limit reset' || fail "leading-space paused verb not recognized"
  status_is_paused 'blocked: the build is paused upstream' && fail "a blocked line mentioning paused false-matched"
  status_is_paused 'working: paused the animation loop' && fail "a working line mentioning paused false-matched"
  status_is_paused 'done: shipped' && fail "done classified as paused"
  status_is_paused '' && fail "empty line classified as paused"
  # A pause is deliberately NOT captain-relevant: it is a stop-nagging signal, not
  # work to keep surfacing.
  status_is_captain_relevant 'paused: holding for the upstream release' && fail "paused is captain-relevant (should not be)"
  status_is_paused_or_captain_held 'paused: holding for the upstream release' \
    || fail "declared pause not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held transfer not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'resolved [key=route]: captain answered' \
    && fail "resolved decision remained classed as captain-held"
  pass "status_is_paused: only the leading paused verb matches, and paused is not captain-relevant"
}

# crew_absorb_class: the single fm-crew-state.sh read that returns BOTH absorb
# reasons - working (active run/busy pane), paused (declared external wait), or none
# (surface it) - so the watcher's stale path gets both for one bounded call.
# crew_is_paused delegates to it exactly as crew_is_provably_working does.
test_crew_absorb_class_classifier() {
  local dir fakebin
  dir=$(make_case absorb-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  [ "$(crew_absorb_class a)" = working ] || fail "active run-step not classed working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  [ "$(crew_absorb_class a)" = working ] || fail "busy pane not classed working"
  FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting upstream'
  [ "$(crew_absorb_class a)" = paused ] || fail "declared pause not classed paused"
  crew_is_paused a || fail "crew_is_paused did not recognize a paused verdict"
  ! crew_is_provably_working a || fail "a paused crew was treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  [ "$(crew_absorb_class a)" = none ] || fail "stale working: status-log classed absorbable"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  [ "$(crew_absorb_class a)" = none ] || fail "unknown crew classed absorbable"
  ! crew_is_paused a || fail "unknown crew classed paused"
  [ "$(crew_absorb_class "")" = none ] || fail "empty id not classed none"
  unset FM_FAKE_CREW_STATE
  pass "crew_absorb_class: working/paused/none from one read; crew_is_paused and crew_is_provably_working agree"
}

test_crew_is_run_step_done_classifier() {
  local dir fakebin
  dir=$(make_case run-step-done-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green: PR ready for review (still monitoring for merge/close)'
  crew_is_run_step_done a || fail "run-step done not recognized"
  FM_FAKE_CREW_STATE='state: done · source: run-step · run completed'
  crew_is_run_step_done a || fail "run completed not recognized"
  FM_FAKE_CREW_STATE='state: done · source: status-log · done: shipped'
  ! crew_is_run_step_done a || fail "status-log done treated as run-step done"
  FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'
  ! crew_is_run_step_done a || fail "working run treated as run-step done"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_run_step_done a || fail "parked run treated as run-step done"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_run_step_done a || fail "unknown crew treated as run-step done"
  ! crew_is_run_step_done "" || fail "empty id treated as run-step done"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_run_step_done: only done+run-step matches"
}

# The wedge detector's third liveness input: writes inside the crew's own recorded
# worktree. Every negative outcome must report "no evidence" so the caller keeps
# its existing escalation schedule, and a supervisor-side git read (which touches
# .git, never tracked files) must not be able to fake a positive.
test_crew_worktree_written_since_classifier() {
  local dir state anchor wt home statedir_wt
  dir=$(make_case classify-worktree-writes); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"; home="$dir/mate-home"; statedir_wt="$dir/wt-with-state"
  mkdir -p "$wt/src" "$wt/.git/objects"
  printf 'old\n' > "$wt/src/existing.c"
  set_mtime "$(( $(date +%s) - 300 ))" "$wt/src/existing.c"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"

  # No recorded worktree at all: absence of evidence, never a positive.
  printf 'window=test:fm-a\nkind=ship\n' > "$state/a.meta"
  ! crew_worktree_written_since a "$state" "$anchor" \
    || fail "a task with no recorded worktree reported write evidence"
  # Recorded but gone (torn down): still no evidence.
  printf 'window=test:fm-b\nkind=ship\nworktree=%s\n' "$dir/missing" > "$state/b.meta"
  ! crew_worktree_written_since b "$state" "$anchor" \
    || fail "a torn-down worktree reported write evidence"
  # Present, but nothing written since the anchor.
  printf 'window=test:fm-c\nkind=ship\nworktree=%s\n' "$wt" > "$state/c.meta"
  ! crew_worktree_written_since c "$state" "$anchor" \
    || fail "a quiet worktree reported write evidence"
  # A missing anchor cannot be compared against: no evidence.
  ! crew_worktree_written_since c "$state" "$state/absent-anchor" \
    || fail "a missing anchor reported write evidence"
  # Only .git churn (what firstmate's own read-only git commands touch): pruned.
  printf 'pack\n' > "$wt/.git/objects/fresh"
  printf 'ref\n' > "$wt/.git/index"
  ! crew_worktree_written_since c "$state" "$anchor" \
    || fail ".git churn alone reported write evidence (a supervisor read could fake liveness)"
  # A real file written after the anchor: positive evidence.
  printf 'new\n' > "$wt/src/new.c"
  crew_worktree_written_since c "$state" "$anchor" \
    || fail "a file written after the anchor was not reported as write evidence"
  # An empty id is never evidence.
  ! crew_worktree_written_since "" "$state" "$anchor" || fail "an empty id reported write evidence"

  # A secondmate records a provisioned firstmate home, not a code tree, and such a
  # home supervises itself: its own watcher beacon, pane hashes, and heartbeats keep
  # its state/ churning whether or not the mate produced anything.
  mkdir -p "$home/state"
  printf 'sm-classify-1\n' > "$home/.fm-secondmate-home"
  printf 'beat\n' > "$home/state/.last-watcher-beat"
  printf 'window=remote:sm\nkind=secondmate\nworktree=%s\n' "$home" > "$state/sm.meta"
  ! crew_worktree_written_since sm "$state" "$anchor" \
    || fail "a secondmate's own home supervision churn reported crew write evidence"
  # The home marker alone is enough, even when the record does not say secondmate.
  printf 'window=test:fm-sm2\nkind=ship\nworktree=%s\n' "$home" > "$state/sm2.meta"
  ! crew_worktree_written_since sm2 "$state" "$anchor" \
    || fail "a marked firstmate home reported crew write evidence"
  # But an ordinary worktree that merely holds a directory named state is real
  # work: only the home is excluded, never a source directory of that name.
  mkdir -p "$statedir_wt/state"
  printf 'machine\n' > "$statedir_wt/state/machine.go"
  printf 'window=test:fm-d\nkind=ship\nworktree=%s\n' "$statedir_wt" > "$state/d.meta"
  crew_worktree_written_since d "$state" "$anchor" \
    || fail "a source directory named state was hidden from the write probe"
  pass "crew_worktree_written_since: real writes are evidence; no worktree, no anchor, quiet trees, .git churn and a mate's own home are not"
}

# FM_WORKTREE_WRITE_PRUNE is a skip list, so clearing it skips nothing and is the
# obvious way to widen the probe to the whole depth-bounded tree. An empty list must
# therefore widen the walk rather than report no evidence at all, which would
# quietly cost the wedge detector its third liveness input on a home that cleared
# the knob to get more coverage, not less.
test_empty_write_prune_widens_the_probe() {
  local dir state anchor wt saved
  dir=$(make_case classify-empty-write-prune); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"
  mkdir -p "$wt/src" "$wt/.git"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-e\nkind=ship\nworktree=%s\n' "$wt" > "$state/e.meta"
  saved=$FM_WORKTREE_WRITE_PRUNE
  FM_WORKTREE_WRITE_PRUNE=''
  # A quiet tree is still no evidence, so the caller's schedule is untouched.
  ! crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list reported write evidence for a quiet worktree"
  printf 'new\n' > "$wt/src/new.c"
  crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list disabled the probe instead of widening it"
  # Widened means nothing is skipped, including what the default list prunes.
  set_mtime "$(( $(date +%s) - 900 ))" "$wt/src/new.c"
  printf 'pack\n' > "$wt/.git/index"
  crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list still skipped a directory the default list prunes"
  # Restoring the default prunes .git again, so a supervisor's own read-only git
  # command still cannot fake liveness.
  FM_WORKTREE_WRITE_PRUNE=$saved
  ! crew_worktree_written_since e "$state" "$anchor" \
    || fail "the default prune list stopped keeping .git out of the probe"
  pass "an empty FM_WORKTREE_WRITE_PRUNE widens the probe to the whole depth-bounded tree instead of disabling it"
}

# The same widening, reached the way a home actually configures it: through the
# process ENVIRONMENT, not an in-process assignment made after the library was
# sourced. An empty exported value must survive as empty, because defaulting it with
# the colon form reads "explicitly cleared" as "never set" and hands the default skip
# list straight back to the one home that asked for a wider walk.
# shellcheck disable=SC2016 # single quotes are deliberate: the library path, state dir, and anchor expand inside the bash -c child, not here
test_empty_write_prune_from_the_environment_widens_the_probe() {
  local dir state anchor wt
  dir=$(make_case classify-empty-write-prune-env); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"
  mkdir -p "$wt/.git/objects"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-wenv\nkind=ship\nworktree=%s\n' "$wt" > "$state/wenv.meta"
  # The one thing written since the anchor sits exactly where the DEFAULT list prunes.
  printf 'pack\n' > "$wt/.git/objects/fresh"
  env -u FM_WORKTREE_WRITE_PRUNE \
    bash -c '. "$1"; crew_worktree_written_since wenv "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    && fail "the default skip list let .git churn count as write evidence"
  FM_WORKTREE_WRITE_PRUNE='' \
    bash -c '. "$1"; crew_worktree_written_since wenv "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    || fail "an empty FM_WORKTREE_WRITE_PRUNE in the environment fell back to the default skip list instead of widening the probe"
  pass "an empty FM_WORKTREE_WRITE_PRUNE exported into the environment prunes nothing, widening the probe"
}

# The probe's walk runs synchronously inside the poll that was about to escalate, so
# it must be wall-clock bounded: -xdev keeps it out of a nested mount, but a worktree
# root that is ITSELF on a hung mount would otherwise stall the very supervisor that
# exists to notice a wedge. A fake find that never returns in time stands in for that
# mount. Hitting the bound must read as NO evidence, exactly like every other
# negative outcome, so the caller's escalation schedule is untouched.
test_worktree_write_probe_is_wall_clock_bounded() {
  local dir state anchor wt slowbin fastbin started elapsed
  dir=$(make_case classify-write-probe-bound); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"; slowbin="$dir/slowbin"; fastbin="$dir/fastbin"
  mkdir -p "$wt/src" "$slowbin" "$fastbin"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-slow\nkind=ship\nworktree=%s\n' "$wt" > "$state/slow.meta"
  # Both stand-ins report the same hit; only one of them takes longer than the bound
  # to do it, so the prompt one shows what a positive outcome looks like and the
  # bounded assertion below cannot pass merely because the fake failed.
  cat > "$fastbin/find" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$1/hit"
SH
  cat > "$slowbin/find" <<'SH'
#!/usr/bin/env bash
set -u
sleep 30
printf '%s\n' "$1/hit"
SH
  chmod +x "$fastbin/find" "$slowbin/find"
  PATH="$fastbin:$PATH" \
    bash -c '. "$1"; crew_worktree_written_since slow "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    || fail "a walk that reported a hit inside its bound was not read as write evidence"
  started=$(date +%s)
  PATH="$slowbin:$PATH" FM_WORKTREE_WRITE_TIMEOUT=1 \
    bash -c '. "$1"; crew_worktree_written_since slow "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    && fail "a walk that outlived its bound was reported as write evidence"
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] \
    || fail "the worktree write probe was not wall-clock bounded: one walk held the caller for ${elapsed}s"
  pass "the worktree write probe is wall-clock bounded, and hitting the bound reads as no write evidence"
}

# signal_crew_provably_working: a no-verb "signal:" wake is benign ONLY when EVERY
# task it references is provably working; if any crew has stopped, or no task can be
# resolved, it surfaces. Files map to ids by stripping .status / .turn-ended.
test_signal_crew_provably_working_classifier() {
  local dir fakebin state
  dir=$(make_case signal-provably-working); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_a='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_b='state: done · source: run-step · run passed'
  signal_crew_provably_working "$state/a.status" "$state/a.turn-ended" \
    || fail "a single provably-working crew (status+turn-end) was not benign"
  ! signal_crew_provably_working "$state/a.status" "$state/b.turn-ended" \
    || fail "a coalesced batch including a stopped crew was treated as benign"
  ! signal_crew_provably_working "$state/b.turn-ended" \
    || fail "a stopped crew's bare turn-end was treated as benign"
  ! signal_crew_provably_working "$state/a.meta" \
    || fail "a non-signal file resolved to a benign verdict"
  ! signal_crew_provably_working \
    || fail "an empty signal file list was treated as benign"
  unset FM_FAKE_CREW_STATE_a FM_FAKE_CREW_STATE_b
  pass "signal_crew_provably_working: benign only when every referenced crew is provably working"
}

# --- benign wakes are absorbed ONLY when the crew is provably working ---------

test_provably_working_signal_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case provably-working-signal); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # The crew's pipeline is in an actively-running step: positive evidence it is
  # still working, so a no-verb working: signal is absorbed (the original low-churn
  # case during a long validation).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a working: signal whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working signal enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "provably-working signal did not advance its .seen-* suppressor"
  [ -e "$state/.last-watcher-beat" ] || fail "watcher beacon was not touched while absorbing"
  reap "$pid"
  pass "a no-verb signal whose crew is provably working is absorbed (no exit, no queue, suppressor advanced, beacon present)"
}

test_turn_ended_provably_working_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case turn-ended-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  # Turn-end markers are per generation; the consumer fires only the marker whose
  # gen matches the live task metadata.
  printf 'spawn_gen=g1\n' > "$state/task.meta"
  : > "$state/task.turn-ended.g1"
  # A busy pane is the second form of positive evidence (covers a queued
  # continuation right after the turn-end).
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a turn-end whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working turn-end enqueued a durable wake record"
  reap "$pid"
  pass "a bare turn-end whose crew is provably working (busy pane) is absorbed"
}

# --- a no-verb signal whose crew is NOT provably working SURFACES -------------
# This is the swallowed-finish fix: a crew that finished (or stopped and waits)
# reports its final turn-end with no captain-relevant status and no running
# pipeline, so the wake must surface instead of being absorbed.

test_turn_ended_not_working_surfaced() {
  local dir state fakebin out drain_out pid
  dir=$(make_case turn-ended-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  printf 'spawn_gen=g1\n' > "$state/task.meta"
  : > "$state/task.turn-ended.g1"
  # No running pipeline, no busy pane: the crew has stopped (e.g. it finished via
  # an interactive menu and wrote no done: status). Default unknown verdict.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a turn-end whose crew is not provably working"
  grep -F "signal: $state/task.turn-ended.g1" "$out" >/dev/null || fail "watcher did not print the surfaced turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/task.turn-ended.g1" >/dev/null || fail "surfaced turn-end was not queued"
  pass "a bare turn-end whose crew is not provably working is surfaced (the swallowed-finish fix)"
}

# A crew reports every finished turn through its per-generation marker
# state/<id>.turn-ended.<spawn_gen>. The production publisher touches that same
# marker for each turn, while this fixture removes and recreates it to exercise
# the inode path as well. Two turns can land inside one epoch second, so the
# scan's signature must separate them. Under the former size:whole-second
# signature both markers read "0:<same second>", the already-advanced .seen-*
# swallowed the second turn-end, and the crew's real finish was never notified.
test_turn_ended_recreated_same_second_surfaced() {
  local dir state fakebin out drain_out marker before after pid
  dir=$(make_case turn-ended-same-second); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  printf 'spawn_gen=g1\n' > "$state/task.meta"
  marker="$state/task.turn-ended.g1"
  # First turn-end, already seen and absorbed by an earlier cycle; then the next
  # turn's marker recreated inside the same epoch second (retry across a second
  # boundary so the same-second condition under test always holds).
  while :; do
    : > "$marker"
    prime_turnend_seen "$marker"
    before=$(file_mtime "$marker")
    rm -f "$marker"
    : > "$marker"
    after=$(file_mtime "$marker")
    [ "$before" = "$after" ] && break
  done
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a turn-end recreated within the same epoch second"
  grep -F "signal: $marker" "$out" >/dev/null || fail "watcher did not print the same-second turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the same-second turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$marker" >/dev/null \
    || fail "same-second turn-end was not queued"
  pass "a turn-end marker recreated within the same epoch second is surfaced, not swallowed by .seen-*"
}

test_working_note_not_working_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case working-note-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # A non-no-mistakes crew (no run) whose pane went idle: fm-crew-state falls back
  # to the stale working: status-log line. That is NOT positive evidence, so the
  # wake must surface - these users must never be left hanging.
  export FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling step 2'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a working: note whose crew has no running pipeline and an idle pane"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the surfaced working: signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced working: note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "surfaced working: note was not queued"
  [ -s "$state/.seen-task_status" ] || fail "surfaced working: note did not advance its .seen-* suppressor"
  pass "a no-verb working: note whose crew is idle with no running pipeline is surfaced"
}

# --- actionable wakes are surfaced (queue + exit) ---------------------------

test_actionable_signal_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case actionable-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the actionable signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "actionable signal was not queued"
  [ -s "$state/.hb-surfaced-task" ] || fail "actionable signal did not record the surfaced marker"
  pass "captain-relevant signal is surfaced (queue + exit) and marked surfaced"
}

test_terminal_stale_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/done.meta"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-done_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not exit for a stale pane on a terminal status"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the terminal stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the terminal stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "terminal stale was not queued"
  pass "a stale pane sitting on a terminal status is surfaced (queue + exit)"
}

# --- stale pane, STALE terminal status overridden by an active run: absorbed ---
# Regression for the 2026-07 herdr false-surface incidents: a crew's own status
# log gets no new entry once firstmate hands it to a no-mistakes validation
# (AGENTS.md's sparse status-reporting contract), so the log keeps showing its
# pre-validation "done:" line as the LAST line for the run's entire (possibly
# many-minutes) duration. stale_is_terminal alone has no run-step awareness and
# would treat that leftover as still-current every time the pane goes quiet,
# immediately surfacing a crew that is actively validating. crew_is_provably_working
# must get a chance to override a captain-relevant-but-stale status line, exactly
# as it already does for a plain non-terminal one.
test_stale_terminal_status_overridden_by_active_run() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale-overridden); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-validating"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/validating.meta"
  # The crew reported done BEFORE firstmate triggered no-mistakes validation;
  # this line never gets superseded by a newer status-log entry while the
  # pipeline itself runs.
  printf 'done: implementation complete, ready to validate\n' > "$state/validating.status"
  sig=$(seen_sig "$state/validating.status"); printf '%s' "$sig" > "$state/.seen-validating_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Phase A: a high escalation threshold means the first sighting is absorbed,
  # not surfaced, despite the captain-relevant "done:" status-log line.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher did not complete the stale-status absorb cycle: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the overridden stale terminal status printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "the overridden stale terminal status enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  [ ! -e "$state/.hb-surfaced-validating" ] || fail "an absorbed wake must not mark the status line as surfaced"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the run genuinely
  # wedges and the next poll escalates exactly like the non-terminal case.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not escalate an overridden stale terminal status past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  unset FM_FAKE_CREW_STATE
  pass "a stale terminal-looking status is overridden and absorbed while a run is actively working, then wedge-escalated"
}

# --- non-terminal stale, crew provably working: absorbed, then wedge-escalated ---
# A provably-working crew (an actively-running pipeline) legitimately sits on a
# static pane (e.g. waiting on CI), so a non-terminal stale is absorbed and only
# the wedge timer eventually escalates it - the low-churn behavior preserved.

test_nonterminal_stale_provably_working_absorbed_then_escalated() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  # Non-terminal status, and prime .seen-* so the signal scan does not pre-empt
  # the stale path.
  printf 'working: still compiling\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-quiet_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  # Phase A: a high escalation threshold means the first sighting is absorbed.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a fresh provably-working non-terminal stale (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh provably-working stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh provably-working stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the next run escalates.
  # (The subsequent-sight timer path does not re-read the crew state.)
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not escalate a provably-working non-terminal stale past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer was not cleared after escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the wedge escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "wedge escalation was not queued"
  pass "provably-working non-terminal stale is absorbed on first sight, then wedge-escalated past the threshold"
}

test_wedge_timer_expiry_absorbs_run_step_done() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-timer-done); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-timerdone"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/timerdone.meta"
  printf 'working: still compiling\n' > "$state/timerdone.status"
  sig=$(seen_sig "$state/timerdone.status"); printf '%s' "$sig" > "$state/.seen-timerdone_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Phase A: working run absorbs and arms the wedge timer (existing contract).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; unset FM_FAKE_CREW_STATE
    fail "watcher exited for a working stale (should absorb): $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; unset FM_FAKE_CREW_STATE; fail "wedge timer not armed on working absorb"; }
  reap "$pid"
  ack_stopped_cycle "$state" || { unset FM_FAKE_CREW_STATE; fail "could not acknowledge the phase-A stop"; }
  # Phase B: the run finishes on the same unchanged hash with the timer
  # expired. The escalation boundary must absorb on run-step done, not wake.
  export FM_FAKE_CREW_STATE='state: done · source: run-step · checks green: PR ready for review (still monitoring for merge/close)'
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    stop_pid "$pid" 2>/dev/null; reap "$pid" 2>/dev/null; unset FM_FAKE_CREW_STATE
    fail "watcher did not survive a poll cycle for an expired timer on run-step done: $(cat "$out")"
  fi
  reap "$pid"; unset FM_FAKE_CREW_STATE
  [ ! -s "$out" ] || fail "an expired wedge timer on run-step done printed a wake: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "an expired wedge timer on run-step done enqueued a wake"
  [ ! -e "$state/.stale-since-$key" ] || fail "the done absorb did not clear the wedge timer"
  grep -F "run-step done" "$state/.watch-triage.log" >/dev/null \
    || fail "the timer-expiry done absorb was not logged"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional watcher stop"
  pass "an expired wedge timer on run-step done absorbs instead of escalating"
}

test_wedge_worker_decision_deferral_is_opt_in() {
  local dir state fakebin out capture window key pane_hash sig pid home config verb
  for mode in enabled disabled reserved-decision reserved-blocked; do
    dir=$(make_case "wedge-worker-decision-$mode"); state="$dir/state"; fakebin="$dir/fakebin"
    home="$dir/home"; config="$home/config"; mkdir -p "$config" "$home/data" "$home/state"
    out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-decision-$mode"
    printf 'idle waiting for answer\n' > "$capture"
    printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$dir/worktree" > "$state/decision.meta"
    printf 'working: preparing\nneeds-decision: [key=choice] choose A or B\n' > "$state/decision.status"
    case "$mode" in
      reserved-*)
        verb=needs-decision
        [ "$mode" != reserved-blocked ] || verb=blocked
        printf '%s [key=pending-reply-corr]: pending-reply-missed: reply failed\n' "$verb" > "$state/decision.status"
        [ -n "$(status_open_decisions "$state/decision.status")" ] || fail "reserved decision disappeared from the general fold"
        ;;
    esac
    sig=$(seen_sig "$state/decision.status"); printf '%s' "$sig" > "$state/.seen-decision_status"
    key=$(printf '%s' "$window" | tr ':/.' '___')
    pane_hash=$(hash_text "idle waiting for answer")
    printf '%s' "$pane_hash" > "$state/.hash-$key"
    printf '%s' "$pane_hash" > "$state/.stale-$key"
    printf '%s\n' "$(( $(date +%s) - 500 ))" > "$state/.stale-since-$key"
    printf '1\n' > "$state/.count-$key"
    [ "$mode" = disabled ] || : > "$config/wedge-defer-worker-wait"
    if [ "$mode" = enabled ]; then
      PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
        FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
        FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$config" \
        FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
        FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
        FM_STALE_ESCALATE_SECS=240 "$WATCH" > "$out" &
      pid=$!
      wait_poll_cycle "$state" "$pid" || { stop_pid "$pid"; reap "$pid"; fail "decision-deferral watcher did not complete a poll: $(cat "$out")"; }
      [ -z "$(cat "$state/.wake-queue" 2>/dev/null || true)" ] \
        || { stop_pid "$pid"; reap "$pid"; fail "enabled worker decision deferral queued a wedge wake"; }
      stop_pid "$pid"; reap "$pid"
      ack_stopped_cycle "$state" || fail "could not acknowledge the stopped deferral watcher"
      : > "$state/.wait-resurfaced-$key"
      printf 'worker resumed with a new pane\n' > "$capture"
      PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
        FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
        FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$config" \
        FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
        FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
        FM_STALE_ESCALATE_SECS=240 "$WATCH" > "$out" &
      pid=$!
      wait_poll_cycle "$state" "$pid" || { stop_pid "$pid"; reap "$pid"; fail "resumed worker did not complete a poll"; }
      stop_pid "$pid"; reap "$pid"
      [ ! -e "$state/.wait-since-$key" ] && [ ! -e "$state/.wait-resurfaced-$key" ] \
        || fail "resumed pane retained the previous wait age or throttle"
      FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
        bash -c '. "$1"; : > "$STATE/.wait-since-reset"; : > "$STATE/.wait-resurfaced-reset"; clear_stale_hash_tracking reset; [ ! -e "$STATE/.wait-since-reset" ] && [ ! -e "$STATE/.wait-resurfaced-reset" ]' _ "$WATCH" \
        || fail "stale hash reset retained wait tracking"
      pass "worker-owned open decision defers wedges and resumed activity clears wait tracking"
    else
      PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
        FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
        FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$config" \
        FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
        FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
        FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
        FM_STALE_ESCALATE_SECS=240 "$WATCH" > "$out" &
      pid=$!
      wait_for_exit "$pid" 40 || { stop_pid "$pid"; reap "$pid"; fail "decision without opt-in did not preserve the existing wedge escalation"; }
      grep -F 'possible wedge' "$out" >/dev/null || fail "decision without opt-in did not escalate"
      pass "worker decision mode $mode preserves wedge escalation"
    fi
  done
}

test_open_decision_reminders_use_persisted_backoff() {
  local dir state home config statusf count total mode now=5000 expected=6
  dir=$(make_case open-decision-reminders)
  state="$dir/state"; home="$dir/home"; config="$home/config"
  mkdir -p "$home/data" "$home/state" "$config"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  statusf="$state/remind.status"
  printf 'window=firstmate:fm-remind\nkind=ship\n' > "$state/remind.meta"
  printf 'needs-decision [key=choice] [at=100]: choose A or B\n' > "$statusf"
  printf 'window=firstmate:fm-remind-keyless\nkind=ship\n' > "$state/remind-keyless.meta"
  printf 'needs-decision [at=100]: no explicit decision key\n' > "$state/remind-keyless.status"
  printf 'kind=secondmate\n' > "$state/reserved.meta"
  printf 'needs-decision [key=pending-reply-corr] [at=100]: pending-reply-missed: reply failed\n' > "$state/reserved.status"
  : > "$config/open-decision-reminders"
  run_tick() {
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
      FM_CONFIG_OVERRIDE="$config" FM_OPEN_DECISION_OVERDUE_SECS=50 \
      FM_OPEN_DECISION_BACKOFF_MAX_SECS=200 \
      bash -c '. "$1"; open_decision_reminder_tick "$2"' _ "$WATCH" "$1"
  }
  run_tick 200 || fail "initial overdue decision reminder tick failed"
  run_tick 249 || fail "pre-backoff decision reminder tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 1 ] || fail "first reminder/backoff boundary was wrong: expected 1 wake, got $count"
  total=$(grep -Fc $'\tcheck\topen-decision:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$total" = 1 ] || fail "a keyless decision received a reminder: expected 1 total wake, got $total"
  run_tick 250 || fail "second decision reminder tick failed"
  run_tick 349 || fail "pre-doubled-backoff decision reminder tick failed"
  run_tick 350 || fail "third decision reminder tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 3 ] || fail "persisted backoff did not produce exactly three scheduled reminders: $count"
  total=$(grep -Fc $'\tcheck\topen-decision:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$total" = 3 ] || fail "the reminder tick queued a keyless or duplicate wake: expected 3 total wakes, got $total: $(cat "$state/.wake-queue")"
  printf 'resolved [key=choice]: selected A\n' >> "$statusf"
  run_tick 2000 || fail "resolved-decision reminder tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 3 ] || fail "resolved decision produced another reminder: $count"
  [ ! -s "$state/.open-decision-reminders" ] || fail "resolved decision remained in the reminder ledger"
  printf 'needs-decision: [key=choice] first unstamped opening\n' >> "$statusf"
  run_tick 3000 || fail "unstamped opening tick failed"
  run_tick 3050 || fail "unstamped overdue tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
  [ "$count" = 4 ] || fail "unstamped opening did not receive its first reminder"
  printf 'blocked: [key=choice] still waiting\n' >> "$statusf"
  run_tick 3099 || fail "repeated open tick failed"
  printf 'resolved: [key=choice] answered\nneeds-decision: [key=choice] reopened\n' >> "$statusf"
  run_tick 3301 || fail "reopened decision tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
  [ "$count" = 4 ] || fail "reopened decision inherited its old overdue age"
  run_tick 3351 || fail "reopened first reminder tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
  [ "$count" = 5 ] || fail "reopened decision inherited its old backoff"
  printf 'neighbor\tchoice\t100\t200\t50\n' >> "$state/.open-decision-reminders"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    bash -c '. "$1"; status_retire_presentation_task "$STATE" remind' _ "$WATCH" \
    || fail "decision task retirement failed"
  [ "$(cat "$state/.open-decision-reminders")" = $'neighbor\tchoice\t100\t200\t50' ] \
    || fail "task retirement did not remove only its own reminder records"
  printf 'needs-decision: [key=choice] reused task\n' > "$statusf"
  run_tick 4000 || fail "reused task opening tick failed"
  run_tick 4050 || fail "reused task first reminder tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
  [ "$count" = 6 ] || fail "reused task inherited its previous reminder lifecycle"
  # Open decisions remain open during waits, but reminder eligibility follows the
  # upstream pause and captain-hold exclusions.
  for mode in paused captain-held; do
    printf '%s: unrelated task wait\n' "$mode" >> "$statusf"
    run_tick "$now" || fail "$mode reminder tick failed"
    count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
    [ "$count" = "$expected" ] || fail "$mode did not suppress its reminder"
    [ -n "$(status_open_decisions "$statusf")" ] || fail "$mode closed the unrelated decision"
    printf 'working: wait ended\n' >> "$statusf"
    run_tick "$((now + 1))" || fail "resumed reminder tick failed"
    expected=$((expected + 1))
    count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
    [ "$count" = "$expected" ] || fail "decision did not remind after $mode ended"
    now=$((now + 1000))
  done
  printf '## In flight\n- [ ] remind - Waiting for captain (kind: ship)\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$config" "$ROOT/bin/fm-captain-hold.sh" hold remind \
    --reason 'captain must decide' >/dev/null || fail "could not create the reminder captain hold"
  run_tick "$now" || fail "captain hold reminder tick failed"
  count=$(grep -Fc $'\tcheck\topen-decision:remind:choice\t' "$state/.wake-queue" || true)
  [ "$count" = "$expected" ] || fail "backlog captain hold did not suppress its reminder"
  [ -n "$(status_open_decisions "$statusf")" ] || fail "backlog captain hold closed the open decision"
  pass "keyed reminders exclude reserved keys, honor paused and captain-hold suppression, and reset age and backoff on reopening and retirement"
}

test_open_decision_reminders_serialize_retirement() {
  local dir state home config retire_pid tick_pid i waiting count task
  dir=$(make_case reminder-retirement-lock)
  state="$dir/state"; home="$dir/home"; config="$home/config"
  mkdir -p "$home/data" "$home/state" "$config"
  : > "$config/open-decision-reminders"
  for task in retired neighbor; do
    printf 'kind=ship\n' > "$state/$task.meta"
    printf 'needs-decision [key=choice] [at=100]: choose\n' > "$state/$task.status"
    printf '%s\tchoice\t100\t200\t50\n' "$task" >> "$state/.open-decision-reminders"
  done
  mkfifo "$dir/release-retirement"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    bash -c '
      . "$1"
      export RETIRE_RELEASE="$2"
      mv() {
        if [ "${3:-}" = "$STATE/.open-decision-reminders" ]; then
          : > "$STATE/retirement-read"
          read -r release < "$RETIRE_RELEASE"
        fi
        command mv "$@"
      }
      status_retire_presentation_task "$STATE" retired
    ' _ "$WATCH" "$dir/release-retirement" > "$dir/retire.out" 2>&1 &
  retire_pid=$!
  i=0
  while [ ! -e "$state/retirement-read" ] && [ "$i" -lt 100 ]; do
    sleep 0.1; i=$((i + 1))
  done
  [ -e "$state/retirement-read" ] || { stop_pid "$retire_pid"; reap "$retire_pid"; fail "retirement did not reach its ledger replacement"; }
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    FM_DATA_OVERRIDE="$home/data" FM_OPEN_DECISION_OVERDUE_SECS=50 \
    FM_OPEN_DECISION_BACKOFF_MAX_SECS=200 bash -c '
      . "$1"
      sleep() { : > "$STATE/tick-waiting"; command sleep "$@"; }
      open_decision_reminder_tick 300
      rc=$?
      : > "$STATE/tick-finished"
      exit "$rc"
    ' _ "$WATCH" > "$dir/tick.out" 2>&1 &
  tick_pid=$!
  i=0
  while [ ! -e "$state/tick-waiting" ] && [ ! -e "$state/tick-finished" ] && [ "$i" -lt 100 ]; do
    sleep 0.1; i=$((i + 1))
  done
  waiting=0
  if [ -e "$state/tick-waiting" ] && [ ! -e "$state/tick-finished" ] \
    && [ ! -e "$state/.neighbor.open-decisions-cursor.timed" ]; then waiting=1; fi
  printf 'release\n' > "$dir/release-retirement"
  wait "$retire_pid" || { stop_pid "$tick_pid"; reap "$tick_pid"; fail "concurrent retirement failed: $(cat "$dir/retire.out")"; }
  wait "$tick_pid" || fail "concurrent reminder failed: $(cat "$dir/tick.out")"
  [ "$waiting" = 1 ] || fail "reminder scan crossed the retirement transaction"
  [ "$(cat "$state/.open-decision-reminders")" = $'neighbor\tchoice\t100\t300\t100' ] \
    || fail "retirement lost the neighboring reminder backoff"
  [ ! -e "$state/.retired.open-decisions-cursor.timed" ] || fail "reminder recreated a retired cursor"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$config" \
    FM_DATA_OVERRIDE="$home/data" FM_OPEN_DECISION_OVERDUE_SECS=50 \
    FM_OPEN_DECISION_BACKOFF_MAX_SECS=200 bash -c '
      . "$1"
      open_decision_reminder_tick 399 || exit 1
      fm_wake_append() { return 1; }
      if open_decision_reminder_tick 400; then exit 1; fi
      [ ! -e "$STATE/.status-presentation-lock" ] && [ ! -L "$STATE/.status-presentation-lock" ]
    ' _ "$WATCH" || fail "reminder failure did not release the presentation lock"
  count=$(grep -Fc $'\tcheck\topen-decision:neighbor:choice\t' "$state/.wake-queue" || true)
  [ "$count" = 1 ] || fail "concurrent retirement caused a premature duplicate reminder"
  pass "reminders and retirement serialize ledger and cursor changes and release locks on failure"
}

test_wedge_backlog_captain_hold_defers_escalation() {
  local dir state fakebin out capture window key pane_hash sig pid home
  dir=$(make_case wedge-captain-hold); state="$dir/state"; fakebin="$dir/fakebin"
  home="$dir/home"; mkdir -p "$home/data" "$home/state" "$home/config"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] held-task - Wait for captain decision (kind: ship)

## Queued

## Done
EOF
  PATH="$PATH" FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" \
    FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold held-task --reason 'captain must decide' \
    >/dev/null || fail "could not create the active backlog captain hold"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-held-task"
  printf 'idle while held for captain\n' > "$capture"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$dir/worktree" > "$state/held-task.meta"
  printf 'working: waiting for captain\n' > "$state/held-task.status"
  sig=$(seen_sig "$state/held-task.status"); printf '%s' "$sig" > "$state/.seen-held-task_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle while held for captain")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '%s\n' "$(( $(date +%s) - 500 ))" > "$state/.stale-since-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_STALE_ESCALATE_SECS=240 "$WATCH" > "$out" &
  pid=$!
  wait_poll_cycle "$state" "$pid" || { stop_pid "$pid"; reap "$pid"; fail "captain-held watcher did not complete a poll"; }
  [ -z "$(cat "$state/.wake-queue" 2>/dev/null || true)" ] \
    || { stop_pid "$pid"; reap "$pid"; fail "active backlog captain hold did not defer wedge escalation"; }
  stop_pid "$pid"; reap "$pid"
  pass "active backlog captain hold defers wedge escalation by default"
}
# --- non-terminal stale, crew NOT provably working: surfaced immediately ------
# The key requirement: a crew with no running pipeline that has gone quiet (and is
# not busy) has stopped - it may be done via interactive menus, waiting, or wedged.
# It must surface at once, never wait out the wedge timer, so these users (a
# non-no-mistakes crew, or any crew with no running pipeline) are never left hanging.

test_nonterminal_stale_not_working_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (the crew never wrote a captain-relevant verb), .seen-*
  # primed so the signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  sig=$(seen_sig "$state/stopped.status"); printf '%s' "$sig" > "$state/.seen-stopped_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No running pipeline; the pane is idle. NOT provably working.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'

  # Even with a high wedge threshold, a not-provably-working stale surfaces at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a not-provably-working non-terminal stale at once"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "an immediate stopped-crew stale was mislabeled a wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on surface"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer should not be set when surfacing immediately"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the immediate stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  pass "a not-provably-working non-terminal stale is surfaced immediately (never left to wait out the timer)"
}

# --- non-terminal stale, crew DECLARED a pause: absorbed, re-surfaced on a long
#     cadence, never wedge-escalated ------------------------------------------
# The live 2026-07-09/10 case: a crew intentionally held awaiting an upstream tool
# release (paused: ...) whose idle pane tripped repeated possible-wedge escalations
# all day. With the paused verb, its stale is absorbed like a working crew but never
# uses the wedge timer; it re-surfaces once past PAUSE_RESURFACE_SECS (anchored on
# the pause's own status-file age, so a churny idle pane cannot reset the cadence)
# for a recheck, so a forgotten pause cannot rot invisibly.
test_nonterminal_stale_paused_absorbed_then_resurfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid back statusf
  dir=$(make_case nonterminal-stale-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  statusf="$state/held.status"
  # A DECLARED pause (not captain-relevant), .seen-* primed so the signal scan does
  # not pre-empt the stale path.
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # crew_absorb_class reads the declared pause from fm-crew-state.sh.
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  # Phase A: a fresh pause (status file just written) under a high re-surface
  # threshold is absorbed - no wake, no wedge timer.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a fresh declared pause (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh paused stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh paused stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on paused absorb"
  [ -e "$state/.paused-$key" ] || fail "paused flag not recorded on absorb"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused absorb must not start the wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional paused phase-A stop"

  # Phase B: age the pause past the (now normal) threshold by backdating its
  # status file, re-prime .seen-* to the new signature so the signal scan stays
  # quiet, and confirm it re-surfaces as a paused recheck - never a wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a declared pause past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "re-surface did not print a stale wake"
  grep -F "awaiting external" "$out" >/dev/null || fail "re-surface was not labeled a paused/awaiting-external recheck"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the paused re-surface throttle marker was not recorded"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused re-surface must not use the wedge timer"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the paused re-surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "paused re-surface was not queued"
  pass "a declared pause is absorbed on first sight, then re-surfaced as a recheck past the threshold, never wedge-escalated"
}

test_watcher_pause_default_is_2700_and_override_wins() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case paused-default-boundary); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held-default.status"
  window="test:fm-held-default"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held-default.meta"
  printf 'paused: awaiting the upstream release\n' > "$statusf"
  back=$(( $(date +%s) - 2800 ))
  set_mtime "$back" "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-default_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 env -u FM_PAUSE_RESURFACE_SECS "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a 2800s pause under the production default"
  grep -F "awaiting external" "$out" >/dev/null \
    || fail "watcher default-cadence recheck omitted its external-wait reason"
  ack_stopped_cycle "$state" || fail "could not acknowledge the default-cadence pause recheck"

  rm -f "$state/.paused-resurfaced-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=3000 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "FM_PAUSE_RESURFACE_SECS=3000 did not override the watcher default: $(cat "$out")"
  fi
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "watcher resolves the unset pause cadence to 2700s and preserves the environment override"
}

# A captain-held crew can leave a stable backend endpoint after its agent exits.
# fm-crew-state then authoritatively reports stopped rather than paused, but the
# confirmed-dead agent plus the declared wait or captain-held transfer must retain
# bounded pause handling.
# A still-live agent at an external-decision gate is the disconfirming case: it
# must surface once, while the unchanged hash must not append the same wake on
# every watcher re-arm.
test_exited_declared_pause_is_bounded_but_live_gate_surfaces() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back round wakes bare rc
  dir=$(make_case exited-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after agent exit\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'paused: held per captain while an external decision is pending\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle bare shell after agent exit")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  round=1
  while [ "$round" -le 6 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    if wait_for_exit "$pid" 30; then
      :
    else
      rc=$?
      [ "$rc" -eq 124 ] || fail "dead-agent watcher round $round failed"
    fi
    round=$((round + 1))
  done
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue")
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue")
  [ "$wakes" -le 1 ] || fail "dead-agent declared pause flooded $wakes stale wakes across six unchanged polls"
  [ "$bare" -eq 0 ] || fail "dead-agent declared pause surfaced as $bare bare stopped-crew wakes"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "dead-agent declared pause did not use the bounded paused recheck"

  dir=$(make_case exited-captain-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after captain-held transfer\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle bare shell after captain-held transfer")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "captain-held dead-agent pane did not re-surface on the bounded cadence"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "captain-held dead-agent pane surfaced as a stopped crew"

  dir=$(make_case alive-decision-gate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/gate.status"
  window="test:fm-gate"
  printf 'idle external-decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/gate.meta"
  printf 'paused: waiting at an active external-decision gate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-gate_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle external-decision gate")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  # First sight must surface promptly so a live external-decision gate is not
  # hidden behind the pause cadence.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "live external-decision gate did not surface immediately"
  ack_stopped_cycle "$state" || fail "could not acknowledge the immediate external-decision surface"

  # Re-arm with the stale timer already beyond the wedge threshold. This is the
  # exact unchanged-hash fallback after the immediate surface: it must retain
  # the pause cadence and discard any residual wedge timer instead of emitting
  # a second possible-wedge wake.
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "live external-decision gate escalated on the wedge timer after its immediate surface: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live external-decision gate lost its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "live external-decision gate retained the wedge timer"; }
  reap "$pid"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue")
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue")
  [ "$wakes" -eq 0 ] || fail "acknowledged external-decision surface replayed $wakes wakes"
  [ "$bare" -eq 0 ] || fail "acknowledged external-decision bare stale remained queued"
  pass "exited declared-pause and captain-held panes use bounded pause cadence while a live decision gate still surfaces once"
}

# A dead worker reaches handle_paused_stale rather than the live fallback above.
# When one declared wait directly replaces another, the existing
# throttle belongs to the old declaration and must not suppress the new wait's
# first inspection merely because its timestamp is still young.
test_absorbed_replacement_wait_does_not_inherit_the_old_throttle() {
  local spec name initial replacement expected dir state fakebin out capture_file
  local statusf window key sig back pid wakes
  for spec in \
    'paused-replacement|paused: waiting on validation run one|paused: waiting on validation run two|awaiting external' \
    'captain-held-replacement|captain-held [key=route]: awaiting the routing call|captain-held [key=release]: awaiting the release call|awaiting external'
  do
    name=${spec%%|*}; spec=${spec#*|}
    initial=${spec%%|*}; spec=${spec#*|}
    replacement=${spec%%|*}; expected=${spec#*|}
    dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
    window="test:fm-held"
    printf 'idle after agent exit\n' > "$capture_file"
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
    printf '%s\n' "$initial" > "$statusf"
    back=$(( $(date +%s) - 500 ))
    if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
    else touch -m -d "@$back" "$statusf"; fi
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
    key=$(printf '%s' "$window" | tr ':/.' '___')
    printf '%s' "$(hash_text 'idle after agent exit')" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"

    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    wait_for_exit "$pid" 100 || fail "[$name] initial declared wait did not re-surface"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the initial declared wait"

    printf '%s\n' "$replacement" >> "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
    printf 'idle after replacement wait\n' > "$capture_file"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
      FM_WATCH_HANDLING_SUCCESSOR=1 \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    wait_for_exit "$pid" 100 \
      || { reap "$pid"; fail "[$name] replacement declared wait inherited the old throttle"; }
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] replacement declared wait produced $wakes wakes instead of one"
    grep -F "$expected" "$state/.wake-queue" >/dev/null \
      || fail "[$name] replacement declared wait used the wrong recheck reason: $(cat "$state/.wake-queue")"
  done
  pass "absorbed paused and captain-held replacements each start their own re-surface cadence"
}

# Run one watcher round against a parked-worker fixture, so a round differs only
# in the pane contents the case just wrote. Armed the way fm-watch-arm.sh arms a
# successor after firstmate handled a wake, because that is what a supervision
# turn actually does and it is the only arm that stays in the poll loop instead of
# re-announcing the previous round's downtime - without it a round exits on
# `check: rearm-resurface` before it ever reaches the stale path, and every
# absorb assertion below passes vacuously. A live agent (pane_current_command
# matching the recorded harness) on an idle pane is the exact population
# pause_state_class answers `none` for.
# <mode> `exit` requires the watcher to surface and exit; `absorb` requires it to
# survive whole poll cycles - enough to see the new hash, count it stable, and
# reach the stale path. Returns 1 when the watcher does the other thing.
# [current-command] defaults to the recorded harness (a live agent); `zsh` makes
# the backend report the agent exited. Config is the case's own directory, so a
# home's local opt-in flags never leak into a round.
parked_watch_round() {  # <state> <fakebin> <out> <capture> <window> <exit|absorb> [current-command]
  local state=$1 fakebin=$2 out=$3 capture=$4 window=$5 mode=$6 cmd=${7:-grok} pid cycles=0
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_FAKE_TMUX_CURRENT_COMMAND="$cmd" \
    FM_FAKE_CREW_STATE='state: paused · source: status-log · parked' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="${state%/state}/config" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if [ "$mode" = exit ]; then
    wait_for_exit "$pid" 100 || { reap "$pid"; return 1; }
    return 0
  fi
  while [ "$cycles" -lt 4 ]; do
    wait_poll_cycle "$state" "$pid" 300 || { reap "$pid"; return 1; }
    cycles=$((cycles + 1))
  done
  reap "$pid"
  return 0
}

# --- a live worker parked on a declared wait: pane churn must not re-alarm ----
# The 2026-08/09 alarm loop, in both observed forms - a worker parked on the
# CAPTAIN (captain-held, five consecutive alarms) and one parked on the PIPELINE
# (paused:, dozens across one day). pause_state_class deliberately returns `none`
# for either while the agent is still ALIVE, so that a worker genuinely waiting on
# a decision is never silenced; first sight of each distinct stale hash therefore
# reaches surface_nonterminal_stale. An idle parked pane still churns its hash (a
# clock, a token counter), so every tick used to re-enter that first-sight path and
# wake firstmate - the throttle was written by the very wake it should have
# prevented, and the hash-change path cleared it again before it was ever read.
# The contract pinned here: the FIRST sight still surfaces, further sights inside
# PAUSE_RESURFACE_SECS are absorbed, and the window's end still re-surfaces once,
# so a forgotten wait cannot rot invisibly.
test_live_declared_wait_churn_honors_the_resurface_throttle() {
  local spec name status_line dir state fakebin out capture_file statusf window key
  local sig round wakes bare text throttle replacement
  for spec in \
    'paused-pipeline-churn|paused: waiting on the validation run to finish' \
    'captain-held-churn|captain-held [key=route]: awaiting the captain on the routing call'
  do
    name=${spec%%|*}; status_line=${spec#*|}
    dir=$(make_case "$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
    window="test:fm-parked"
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
    printf '%s\n' "$status_line" > "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
    key=$(printf '%s' "$window" | tr ':/.' '___')
    throttle="$state/.paused-resurfaced-$key"

    # First sight of a parked-but-live worker must still surface: the state is
    # inconclusive and firstmate has to look at it.
    text='parked, elapsed 1s'
    printf '%s' "$text" > "$capture_file"
    printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] first sight of a parked live worker did not surface"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the first surface"
    [ -e "$throttle" ] || fail "[$name] the first surface recorded no re-surface throttle"

    # The pane now churns while the SAME declared wait stands, each round fully
    # handled as a real supervision turn would. Every one of these used to alarm.
    round=2
    while [ "$round" -le 4 ]; do
      printf 'parked, elapsed %ss' "$round" > "$capture_file"
      parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
        || fail "[$name] watcher exited during churn round $round instead of supervising through it"
      wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
        "$state/.wake-queue" 2>/dev/null || echo 0)
      [ "$wakes" -eq 0 ] \
        || fail "[$name] pane churn re-alarmed a parked worker $wakes time(s) inside the re-surface window"
      [ -e "$throttle" ] || fail "[$name] pane churn cleared the re-surface throttle"
      round=$((round + 1))
    done

    # A direct wait-to-wait transition starts a NEW declaration even though the
    # same window remains parked. Its first sight must not inherit the previous
    # declaration's throttle, or an unrelated replacement wait can stay silent
    # for nearly the whole old cadence window.
    case "$name" in
      paused-pipeline-churn) replacement='paused: waiting on the replacement validation run' ;;
      captain-held-churn) replacement='captain-held [key=release]: awaiting the captain on the release call' ;;
    esac
    printf '%s\n' "$replacement" >> "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
    printf 'replacement wait, elapsed 1s' > "$capture_file"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] a replacement declared wait inherited the previous wait's re-surface throttle"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] replacement declared wait produced $wakes first wakes instead of one"
    [ "$bare" -eq 1 ] || fail "[$name] replacement declared wait changed the wake identity: $(cat "$state/.wake-queue")"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the replacement wait's first surface"

    printf 'replacement wait, elapsed 2s' > "$capture_file"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb \
      || fail "[$name] replacement wait re-alarmed inside its own re-surface window"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 0 ] || fail "[$name] replacement wait re-alarmed $wakes time(s) inside its own re-surface window"

    # End of the window: the wait must re-surface exactly once, on the same plain
    # identity as before, so absorbing churn never becomes silence.
    set_mtime "$(( $(date +%s) - 2000 ))" "$throttle"
    printf 'parked, elapsed 5s' > "$capture_file"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] a parked worker did not re-surface once its re-surface window elapsed"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' \
      "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 1 ] || fail "[$name] elapsed re-surface window produced $wakes wakes instead of one"
    [ "$bare" -eq 1 ] || fail "[$name] elapsed re-surface changed the wake identity: $(cat "$state/.wake-queue")"
  done
  pass "a parked live worker surfaces once, absorbs pane churn for the whole re-surface window, then re-surfaces when it elapses"
}

# --- opt-in silent recheck of an unchanged paused declaration ----------------
# config/paused-recheck-silent lets a live worker's unchanged `paused:` wait take
# its later rechecks without waking firstmate, after the first surface. Each row
# surfaces the wait once, ages the re-surface throttle past the cadence, then
# runs the due recheck. An unchanged pane reaches handle_paused_stale and a
# ticking pane reaches surface_nonterminal_stale, so both re-surface sites are
# pinned. With the flag absent the recheck must still wake; with it present a
# changed declaration, an exited agent, an open needs-decision or blocked record,
# a captain-held transfer, and a secondmate whose home-watcher beacon went stale
# must each still wake, while a secondmate with a fresh beacon is silent.
test_paused_recheck_silent_is_opt_in_and_bounded() {
  local spec name flag pane change expect dir state fakebin out capture_file statusf
  local window key throttle sig cmd wakes before text
  for spec in \
    'off-same|off|same|none|wake' \
    'off-tick|off|tick|none|wake' \
    'on-same|on|same|none|silent' \
    'on-tick|on|tick|none|silent' \
    'on-changed|on|same|changed|wake' \
    'on-dead|on|same|dead|wake' \
    'on-needs-decision|on|same|needs-decision|wake' \
    'on-blocked|on|same|blocked|wake' \
    'on-captain-held|on|same|captain-held|wake' \
    'on-secondmate|on|same|secondmate|silent' \
    'on-secondmate-stale|on|same|secondmate-stale|wake'
  do
    IFS='|' read -r name flag pane change expect <<EOF
$spec
EOF
    dir=$(make_case "paused-recheck-silent-$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
    window="test:fm-parked"
    case "$change" in
      secondmate*)
        mkdir -p "$dir/sm-home/state"
        : > "$dir/sm-home/state/.last-watcher-beat"
        [ "$change" = secondmate ] || set_mtime "$(( $(date +%s) - 2000 ))" "$dir/sm-home/state/.last-watcher-beat"
        printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$dir/sm-home" > "$state/parked.meta"
        ;;
      *) printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta" ;;
    esac
    case "$change" in
      needs-decision) printf 'needs-decision [key=route]: which route to take\n' > "$statusf" ;;
      blocked) printf 'blocked [key=creds]: the vendor credential is missing\n' > "$statusf" ;;
      *) : > "$statusf" ;;
    esac
    if [ "$change" = captain-held ]; then
      printf 'captain-held [key=route]: awaiting the captain on the routing call\n' >> "$statusf"
    else
      printf 'paused: waiting on the vendor reply\n' >> "$statusf"
    fi
    set_mtime "$(( $(date +%s) - 2000 ))" "$statusf"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
    [ "$flag" = off ] || : > "$dir/config/paused-recheck-silent"
    key=$(printf '%s' "$window" | tr ':/.' '___')
    throttle="$state/.paused-resurfaced-$key"

    # The first sight always surfaces, flag or not.
    text='parked, elapsed 1s'
    printf '%s' "$text" > "$capture_file"
    printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit \
      || fail "[$name] first sight of the declared wait did not surface"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the first surface"
    [ -e "$throttle" ] || fail "[$name] the first surface recorded no re-surface throttle"

    # The recheck is now due.
    set_mtime "$(( $(date +%s) - 2000 ))" "$throttle"
    before=$(cat "$throttle")
    cmd=grok
    case "$change" in
      changed)
        printf 'paused: waiting on a different vendor\n' >> "$statusf"
        sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
        ;;
      dead) cmd=zsh ;;
    esac
    if [ "$pane" = tick ]; then
      text='parked, elapsed 2s'
      printf '%s' "$text" > "$capture_file"
      printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
      printf '1\n' > "$state/.count-$key"
    fi
    if [ "$expect" = wake ]; then
      parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" exit "$cmd" \
        || fail "[$name] the due recheck did not wake: $(tail -5 "$state/.watch-triage.log" 2>/dev/null)"
      wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
        "$state/.wake-queue" 2>/dev/null || echo 0)
      [ "$wakes" -eq 1 ] || fail "[$name] the due recheck queued $wakes stale wakes instead of one"
    else
      parked_watch_round "$state" "$fakebin" "$out" "$capture_file" "$window" absorb "$cmd" \
        || fail "[$name] the unchanged paused recheck woke firstmate: $(cat "$state/.wake-queue" 2>/dev/null)"
      wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' \
        "$state/.wake-queue" 2>/dev/null || echo 0)
      [ "$wakes" -eq 0 ] || fail "[$name] the unchanged paused recheck queued $wakes stale wakes"
      grep -F 'rechecked without a wake' "$state/.watch-triage.log" >/dev/null \
        || fail "[$name] the silent recheck never ran: $(tail -5 "$state/.watch-triage.log" 2>/dev/null)"
      [ "$(cat "$throttle")" = "$before" ] || fail "[$name] the silent recheck changed the declaration scope"
      [ "$(file_mtime "$throttle")" -gt "$(( $(date +%s) - 999 ))" ] \
        || fail "[$name] the silent recheck did not advance the re-surface throttle"
    fi
  done
  pass "paused-recheck-silent is off by default, silences only an unchanged live paused wait with no open decision, and advances its cadence"
}

test_secondmate_paused_resurfaces_in_normal_mode() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back home
  dir=$(make_case secondmate-paused-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-held.status"
  home="$dir/secondmate-home"; mkdir -p "$home/state"
  window="test:fm-secondmate-held"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$home" > "$state/secondmate-held.meta"
  : > "$home/state/.last-watcher-beat"
  printf 'paused: awaiting the upstream release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-held_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.stale-since-$key"
  printf '2\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a paused secondmate"
  grep -F "stale: $window" "$out" >/dev/null || fail "paused secondmate did not emit a stale recheck"
  grep -F "awaiting external" "$out" >/dev/null || fail "paused secondmate recheck omitted its external-wait reason"
  grep -F "possible wedge" "$out" >/dev/null && fail "paused secondmate was mislabeled a wedge"
  unset FM_FAKE_CREW_STATE
  pass "a declared paused secondmate re-surfaces on the bounded normal-mode cadence"
}

test_secondmate_nonpaused_stale_remains_suppressed() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid home
  dir=$(make_case secondmate-stale-suppressed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  home="$dir/secondmate-home"; mkdir -p "$home/state"
  window="test:fm-secondmate-working"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$home" > "$state/secondmate-working.meta"
  : > "$home/state/.last-watcher-beat"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher surfaced an ordinary secondmate stale pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "ordinary secondmate stale pane printed a wake reason: $(cat "$out")"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "fresh secondmate beacon retained the stale suppressor"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "fresh secondmate beacon retained the wedge timer"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "fresh secondmate beacon retained the escalation count"; }
  reap "$pid"
  pass "a fresh secondmate-home watcher beacon suppresses an idle secondmate pane"
}

test_remote_secondmate_beacon_is_bounded() {
  local dir state fakebin out statusf window key sig pid on_bin control_home back age calls start elapsed deadline_calls
  dir=$(make_case remote-secondmate-beacon); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/remote.status"
  window="remote:ios"; on_bin="$dir/fm-on.sh"; calls="$dir/remote-calls"; deadline_calls="$dir/deadline-calls"
  control_home="$dir/control-home"
  mkdir -p "$control_home/state" "$control_home/bin"
  printf 'ios\n' > "$control_home/.fm-secondmate-home"
  : > "$control_home/AGENTS.md"
  back=$(( $(date +%s) - 30 ))
  : > "$control_home/state/.last-watcher-beat"
  set_mtime "$back" "$control_home/state/.last-watcher-beat"
  age=$(FM_HOME="$control_home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-remote-secondmate-control.sh" beacon-age ios)
  [ "$age" -ge 29 ] && [ "$age" -le 35 ] || fail "host-local beacon age was not measured on the remote clock: $age"
  printf 'window=%s\nkind=secondmate\nremote_host=remote-mac\nhome=/remote/home\n' "$window" > "$state/remote.meta"
  printf 'working: supervising remote crew\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-remote_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 97
SH
  cat > "$on_bin" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${3:-missing}" >> "${FM_FAKE_REMOTE_CALLS:?}"
case "${FM_FAKE_REMOTE_BEACON_AGE:?}" in
  hang) trap '' TERM; while :; do :; done ;;
  *) printf '%s\n' "$FM_FAKE_REMOTE_BEACON_AGE" ;;
esac
SH
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
printf 'timeout\n' >> "${FM_FAKE_DEADLINE_CALLS:?}"
[ "$1" = --kill-after=1 ] || exit 98
shift
seconds=$1
shift
"$@" &
child=$!
deadline=$((SECONDS + seconds))
term_sent=0
while kill -0 "$child" 2>/dev/null; do
  if [ "$term_sent" -eq 0 ] && [ "$SECONDS" -ge "$deadline" ]; then
    kill "$child" 2>/dev/null || true
    term_sent=1
    deadline=$((SECONDS + 1))
  elif [ "$term_sent" -eq 1 ] && [ "$SECONDS" -ge "$deadline" ]; then
    kill -KILL "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    exit 124
  fi
  sleep 0.05
done
wait "$child"
rc=$?
exit "$rc"
SH
  cat > "$fakebin/perl" <<'SH'
#!/usr/bin/env bash
exit 99
SH
  chmod +x "$fakebin/tmux"
  chmod +x "$on_bin"
  chmod +x "$fakebin/timeout" "$fakebin/perl"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · supervising remote crew'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_ON_BIN="$on_bin" \
    FM_FAKE_REMOTE_CALLS="$calls" FM_FAKE_DEADLINE_CALLS="$deadline_calls" FM_FAKE_REMOTE_BEACON_AGE=0 \
    FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_live "$pid" 30 || { reap "$pid"; fail "fresh remote beacon did not suppress the idle pane"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the fresh remote beacon stop"

  start=$(date +%s)
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_ON_BIN="$on_bin" \
    FM_FAKE_REMOTE_CALLS="$calls" FM_FAKE_DEADLINE_CALLS="$deadline_calls" \
    FM_FAKE_REMOTE_BEACON_AGE=hang FM_WATCH_REMOTE_TIMEOUT=1 \
    FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  # A hung probe is bounded per poll and only feeds the route's unreachable
  # episode; it must not reach stale tracking or block the watcher.
  wait_poll_cycle "$state" "$pid" 150 \
    || { reap "$pid"; fail "a non-returning remote beacon probe blocked the watcher"; }
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a hung remote beacon probe raised a wake: $(cat "$out")"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "a hung remote beacon probe printed a wake reason: $(cat "$out")"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "a hung remote beacon probe recorded a stale verdict"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "a hung remote beacon probe started the wedge timer"; }
  [ -s "$state/.remote-unreachable-since-remote" ] \
    || { reap "$pid"; fail "a hung remote beacon probe did not start the unreachable episode"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the hung remote beacon stop"
  elapsed=$(( $(date +%s) - start ))
  [ "$elapsed" -le 15 ] || fail "remote beacon timeout exceeded its watcher bound: ${elapsed}s"
  # A conclusive stale age still reaches the ordinary wedge escalation. Prime the
  # pane bookkeeping so the aged wedge timer is reached on the first poll.
  pane_hash=$(hash_text "secondmate watcher beacon missing or stale: $window")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '2\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_ON_BIN="$on_bin" \
    FM_FAKE_REMOTE_CALLS="$calls" FM_FAKE_DEADLINE_CALLS="$deadline_calls" FM_FAKE_REMOTE_BEACON_AGE=500 \
    FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "stale remote beacon did not wedge-escalate"
  grep -F "possible wedge" "$out" >/dev/null || fail "stale remote beacon omitted possible-wedge escalation"
  if grep -v '^beacon-age$' "$calls" | grep . >/dev/null; then
    fail "remote stale handling used an unsupported remote call: $(tr '\n' ' ' < "$calls")"
  fi
  [ -s "$deadline_calls" ] || fail "remote beacon probes did not use the available timeout command"
  grep -v '^timeout$' "$deadline_calls" | grep . >/dev/null \
    && fail "remote beacon probes used an unexpected deadline command"
  unset FM_FAKE_CREW_STATE
  pass "a TERM-ignoring remote beacon probe is force-bounded, never wedge evidence, and a conclusive stale age still escalates"
}

# --- linked captain-decision backoff ----------------------------------------
#
# An endpoint whose fate waits on an open captain call must not re-alert once per
# watcher cycle. These cases drive the real watcher: a conclusive stale remote
# secondmate probe, a captain-held task linked to that endpoint through
# bin/fm-captain-hold.sh, and small backoff intervals so the schedule is
# observable. The watcher exits on each actionable wake, so each case re-arms a
# fresh process exactly as firstmate does.

# Build one hermetic remote-secondmate case whose stale probe is conclusive.
# <link> is `linked` (hold and link the decision), `unlinked` (hold it without a
# link), or `none` (no hold at all). Prints the case directory; the caller
# derives state/fakebin/home/on_bin paths and runs the watcher.
setup_held_endpoint_case() {  # <name> <linked|unlinked|none>
  local name=$1 link=$2 dir state fakebin home window key pane_hash back sig on_bin calls deadline_calls
  dir=$(make_case "$name")
  state="$dir/state"
  fakebin="$dir/fakebin"
  home="$dir/home"
  mkdir -p "$home/data" "$home/state" "$home/config"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] boatqa-retire-decision - Retire or bring back boatqa (kind: ship)

## Queued

## Done
EOF
  case "$link" in
    linked)
      FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
        FM_CONFIG_OVERRIDE="$dir/config" \
        "$ROOT/bin/fm-captain-hold.sh" hold boatqa-retire-decision \
        --reason 'retire or bring back the unreachable secondmate' --endpoint boatqa >/dev/null \
        || fail "could not create the linked captain hold"
      ;;
    unlinked)
      FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
        FM_CONFIG_OVERRIDE="$dir/config" \
        "$ROOT/bin/fm-captain-hold.sh" hold boatqa-retire-decision \
        --reason 'retire or bring back the unreachable secondmate' >/dev/null \
        || fail "could not create the unlinked captain hold"
      ;;
    none) : ;;
    *) fail "unknown link mode: $link" ;;
  esac
  window="remote:boatqa"
  printf 'window=%s\nkind=secondmate\nremote_host=remote-mac\nhome=/remote/home\n' "$window" \
    > "$state/boatqa.meta"
  printf 'working: supervising the remote crew\n' > "$state/boatqa.status"
  sig=$(seen_sig "$state/boatqa.status"); printf '%s' "$sig" > "$state/.seen-boatqa_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "secondmate watcher beacon missing or stale: $window")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  back=$(( $(date +%s) - 500 ))
  printf '%s\n' "$back" > "$state/.stale-since-$key"
  # The remote probe reaches a fake fm-on.sh through the available deadline tool.
  on_bin="$dir/fm-on.sh"
  calls="$dir/remote-calls"
  deadline_calls="$dir/deadline-calls"
  cat > "$on_bin" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${3:-missing}" >> "${FM_FAKE_REMOTE_CALLS:?}"
printf '%s\n' "$FM_FAKE_REMOTE_BEACON_AGE"
SH
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
printf 'timeout\n' >> "${FM_FAKE_DEADLINE_CALLS:?}"
case "${1:-}" in
  -k) shift; shift; shift ;;
  --kill-after=*) shift; shift ;;
  *) shift ;;
esac
"$@"
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 97
SH
  chmod +x "$on_bin" "$fakebin/timeout" "$fakebin/tmux"
  printf '%s\n' "$dir"
}

# Run the watcher against the fixture once. <extra env assignments...> follow the
# case directory and output path; the process is left in the background and its
# pid is published as HELD_WATCH_PID. The function must run in the caller's shell
# (never a command substitution) so wait_for_exit can reap the child.
run_held_endpoint_watch() {  # <dir> <out> [env assignments...]
  local dir=$1 out=$2
  shift 2
  env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="remote:boatqa" \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_HOME="$dir/home" FM_DATA_OVERRIDE="$dir/home/data" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    FM_ON_BIN="$dir/fm-on.sh" FM_FAKE_REMOTE_CALLS="$dir/remote-calls" \
    FM_FAKE_DEADLINE_CALLS="$dir/deadline-calls" FM_FAKE_REMOTE_BEACON_AGE=500 \
    FM_WATCH_REMOTE_TIMEOUT=1 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_FAKE_CREW_STATE='state: working · source: run-step · supervising the remote crew' \
    "$@" "$WATCH" > "$out" &
  HELD_WATCH_PID=$!
}

# Move the backoff ledger's last-reminder epoch <seconds> into the past, so its
# interval is due without the test sleeping through it. held_alert_tick compares
# (now - last) with the interval, so this is the same input wall-clock time
# would give it. Only the epoch moves; the hold, identity, folds, and interval
# stay as the watcher wrote them. The temp file lives outside the state dir and
# is renamed in, so the watcher only ever reads a whole ledger.
age_held_alert_ledger() {  # <ledger> <seconds> <tmp>
  local ledger=$1 secs=$2 tmp=$3 hold identity folds last interval
  IFS=$'\t' read -r hold identity folds last interval < "$ledger" || return 1
  case "$last" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\t%s\t%s\t%s\t%s\n' "$hold" "$identity" "$folds" "$((last - secs))" "$interval" > "$tmp" \
    && mv -f -- "$tmp" "$ledger"
}

test_held_alert_backoff_folds_repeats_across_restart() {
  local dir state out pid reason ledger last aged tries
  dir=$(setup_held_endpoint_case held-alert-backoff linked)
  state="$dir/state"
  out="$dir/watch.out"
  [ -e "$state/captain-hold-endpoints/boatqa.links" ] \
    || fail "the fixture did not record the endpoint link"
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=120 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=240 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_for_exit "$pid" 150 || fail "the first held escalation did not surface"
  reason=$(cat "$out")
  case "$reason" in
    *"captain decision boatqa-retire-decision is open"*) : ;;
    *) fail "the first held escalation omitted its linked decision: $reason" ;;
  esac
  case "$reason" in
    *"captain, 0 repeats folded since the last reminder"*) : ;;
    *) fail "the first escalation of the episode was not reported as unfolded: $reason" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the first held escalation"

  # Restart the watcher immediately: the persisted ledger must fold repeats
  # inside the current interval instead of re-alerting, and the next reminder
  # must report the folded count.
  : > "$out"
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=120 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=240 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_log_line "$state" "repeats folded" 300 \
    || { stop_pid "$pid"; fail "the restarted watcher did not fold a repeat inside the interval: out=$(cat "$out" 2>/dev/null) ledger=$(cat "$state/.held-alert-remote_boatqa" 2>/dev/null) triage=$(tail -5 "$state/.watch-triage.log" 2>/dev/null | tr '\n' '|')"; }
  [ ! -s "$out" ] || { stop_pid "$pid"; fail "a folded repeat still printed a wake: $(cat "$out")"; }
  # Let the 120s interval elapse by aging the ledger instead of waiting it out.
  # A fold the watcher was writing at the same instant can put the old epoch
  # back, so re-age while the epoch is still the un-aged one; if every attempt
  # loses that race the interval still elapses on its own within the bound.
  ledger="$state/.held-alert-remote_boatqa"
  last=$(cut -f4 "$ledger" 2>/dev/null)
  tries=0
  while [ "$tries" -lt 5 ] && is_live_non_zombie "$pid"; do
    if [ "$(cut -f4 "$ledger" 2>/dev/null)" = "$last" ]; then
      age_held_alert_ledger "$ledger" 120 "$dir/held-alert-age.tmp" \
        || { stop_pid "$pid"; fail "could not age the backoff ledger: $(cat "$ledger" 2>/dev/null)"; }
    fi
    aged=0
    while [ "$aged" -lt 50 ] && is_live_non_zombie "$pid"; do
      sleep 0.1
      aged=$((aged + 1))
    done
    tries=$((tries + 1))
  done
  wait_for_exit "$pid" 1400 || fail "the backed-off watcher never emitted its next reminder"
  reason=$(cat "$out")
  case "$reason" in
    *"repeats folded since the last reminder"*) : ;;
    *) fail "the next reminder omitted its folded-repeat count: $reason" ;;
  esac
  case "$reason" in
    *"captain, 0 repeats folded since the last reminder"*)
      fail "the restart discarded the persisted folded-repeat count: $reason" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the backed-off reminder"
  pass "an open linked decision backs off repeat stale alerts across a watcher restart and reports folded repeats"
}

test_held_alert_backoff_release_restores_immediate_alerting() {
  local dir state out pid reason link_file
  dir=$(setup_held_endpoint_case held-alert-release linked)
  state="$dir/state"
  out="$dir/watch.out"
  link_file="$state/captain-hold-endpoints/boatqa.links"
  [ -e "$link_file" ] || fail "the fixture did not record the endpoint link"
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_for_exit "$pid" 150 || fail "the held escalation did not surface"
  case "$(cat "$out")" in
    *"captain decision boatqa-retire-decision is open"*) : ;;
    *) fail "the held escalation did not name its decision: $(cat "$out")" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the held escalation"

  printf 'retire it\n' > "$dir/decision.txt"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/home/data" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    "$ROOT/bin/fm-captain-hold.sh" answer boatqa-retire-decision \
    --decision-file "$dir/decision.txt" --close-live >/dev/null \
    || fail "could not answer the linked captain call"
  [ ! -e "$link_file" ] || fail "answering the call left its endpoint link in place"

  : > "$out"
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_for_exit "$pid" 150 \
    || fail "an answered decision did not restore immediate alerting on the next cycle"
  reason=$(cat "$out")
  case "$reason" in
    *"possible wedge, escalation 1"*) : ;;
    *) fail "the released endpoint did not resume the ordinary escalation: $reason" ;;
  esac
  case "$reason" in
    *"captain decision"*) fail "the released endpoint still used the held reason: $reason" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the restored escalation"
  pass "answering the linked decision restores the ordinary escalation on the next cycle"
}

test_held_alert_backoff_clears_on_real_change() {
  local dir state out pid reason
  dir=$(setup_held_endpoint_case held-alert-real-change linked)
  state="$dir/state"
  out="$dir/watch.out"
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_for_exit "$pid" 150 || fail "the held escalation did not surface"
  ack_stopped_cycle "$state" || fail "could not acknowledge the held escalation"
  [ -e "$state/.held-alert-remote_boatqa" ] || fail "the held escalation left no backoff ledger"

  # A fresh beacon is a real change: the stale condition is gone, so the
  # backoff ledger must be dropped and no stale wake may fire.
  : > "$out"
  run_held_endpoint_watch "$dir" "$out" FM_FAKE_REMOTE_BEACON_AGE=0 \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_poll_cycle "$state" "$pid" \
    || { stop_pid "$pid"; fail "the recovered endpoint did not complete a poll"; }
  [ ! -s "$out" ] || { stop_pid "$pid"; fail "a recovered endpoint still alerted: $(cat "$out")"; }
  [ ! -e "$state/.held-alert-remote_boatqa" ] \
    || { stop_pid "$pid"; fail "a recovered endpoint retained the backoff ledger"; }
  stop_pid "$pid"

  # A status change is never suppressed by the backoff, even while the linked
  # call stays open and the endpoint is still stale.
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_for_exit "$pid" 150 || fail "the returning stale condition did not alert"
  ack_stopped_cycle "$state" || fail "could not acknowledge the returning stale wake"
  : > "$out"
  printf 'blocked: the host is still unreachable\n' >> "$state/boatqa.status"
  run_held_endpoint_watch "$dir" "$out" \
    FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
  pid=$HELD_WATCH_PID
  wait_for_exit "$pid" 150 || fail "a status change was suppressed while the decision stayed open"
  reason=$(cat "$out")
  case "$reason" in
    *"signal: "*"boatqa.status"*) : ;;
    *) fail "a status change did not surface its signal wake: $reason" ;;
  esac
  ack_stopped_cycle "$state" || fail "could not acknowledge the status change"
  pass "a recovered endpoint clears the backoff and a status change is never suppressed"
}

test_held_alert_backoff_ignores_unlinked_endpoint() {
  local dir state out pid reason run expected
  dir=$(setup_held_endpoint_case held-alert-unlinked unlinked)
  state="$dir/state"
  out="$dir/watch.out"
  for run in 1 2; do
    [ "$run" -eq 1 ] && expected=1
    [ "$run" -eq 2 ] && expected=3
    : > "$out"
    run_held_endpoint_watch "$dir" "$out" \
      FM_STALE_ESCALATE_SECS=1 FM_HELD_ALERT_BACKOFF_SECS=3600 \
      FM_HELD_ALERT_BACKOFF_MAX_SECS=3600 FM_HELD_ALERT_RELEASE_CHECK_SECS=0
    pid=$HELD_WATCH_PID
    wait_for_exit "$pid" 150 || fail "[run $run] the unlinked endpoint did not escalate"
    reason=$(cat "$out")
    case "$reason" in
      *"captain decision"*) fail "[run $run] an unlinked hold suppressed the escalation: $reason" ;;
    esac
    case "$reason" in
      *"possible wedge, escalation $expected"*) : ;;
      *) fail "[run $run] the unlinked escalation ladder changed: $reason" ;;
    esac
    [ ! -e "$state/.held-alert-remote_boatqa" ] \
      || fail "[run $run] an unlinked endpoint wrote a backoff ledger"
    ack_stopped_cycle "$state" || fail "[run $run] could not acknowledge the escalation"
    # Put the persisted ladder at the boundary for the second run, so the
    # unchanged deep-inspection wording is still proven without a third spawn.
    [ "$run" -ne 1 ] || printf '2\n' > "$state/.wedge-escalations-remote_boatqa"
  done
  case "$reason" in
    *"demand-deep-inspection"*) : ;;
    *) fail "the unchanged deep-inspection wording was lost: $reason" ;;
  esac
  pass "an endpoint with no linked open decision keeps the unchanged escalation ladder and deep-inspection wording"
}

test_held_alert_backoff_new_episode_is_not_suppressed() {
  local dir state reason wakes
  dir=$(setup_held_endpoint_case held-alert-new-episode linked)
  state="$dir/state"
  wakes="$dir/wakes"
  printf 'retire it\n' > "$dir/decision.txt"
  # Drive the real gate through its sourced public functions with a controlled
  # clock: the first call starts the episode, the second folds, and a released
  # and re-held call is a new decision that must alert even inside the old
  # interval.
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/home/data" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_HELD_ALERT_BACKOFF_SECS=60 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=120 WAKES="$wakes" bash -c '
      . "$1"
      wake() { printf "%s\n" "$1" >> "$WAKES"; }
      since="$STATE/.stale-since-remote_boatqa"
      held_alert_tick "remote:boatqa" boatqa 500 "$since" 1000 || exit 1
      held_alert_tick "remote:boatqa" boatqa 500 "$since" 1001 || exit 1
      grep -Fq "captain decision boatqa-retire-decision is open" "$WAKES" || exit 1
      [ "$(grep -c . "$WAKES")" = 1 ] || exit 1
      "$SCRIPT_DIR/fm-captain-hold.sh" answer boatqa-retire-decision \
        --decision-file "$2" --release >/dev/null 2>&1 || exit 1
      "$SCRIPT_DIR/fm-captain-hold.sh" hold boatqa-retire-decision \
        --reason "retire or bring back the unreachable secondmate" --endpoint boatqa >/dev/null 2>&1 || exit 1
      held_alert_tick "remote:boatqa" boatqa 500 "$since" 1002 || exit 1
      [ "$(grep -c . "$WAKES")" = 2 ] || exit 1
      grep -F "0 repeats folded since the last reminder" "$WAKES" >/dev/null
    ' _ "$WATCH" "$dir/decision.txt" || fail "a new episode inherited the previous backoff"
  reason=$(grep -c "captain decision boatqa-retire-decision is open" "$wakes" || true)
  [ "$reason" = 2 ] || fail "the new episode did not alert inside the old interval: $(cat "$wakes")"
  pass "a released and re-held linked call is a new episode that is never suppressed by the old backoff"
}

test_held_alert_backoff_schedule_starts_at_base_interval() {
  local dir state wakes
  dir=$(setup_held_endpoint_case held-alert-schedule linked)
  state="$dir/state"
  wakes="$dir/wakes"
  # Documented schedule with base 60 and cap 240: reminders 60, then 120, then
  # 240 seconds apart, capped at 240. A gate that doubled before the first gap
  # would fold the reminder due at 1060.
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/home/data" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_HELD_ALERT_BACKOFF_SECS=60 \
    FM_HELD_ALERT_BACKOFF_MAX_SECS=240 WAKES="$wakes" bash -c '
      . "$1"
      wake() { printf "%s\n" "$1" >> "$WAKES"; }
      since="$STATE/.stale-since-remote_boatqa"
      expect() {  # <now> <wake-count>
        held_alert_tick "remote:boatqa" boatqa 500 "$since" "$1" || exit 1
        [ "$(grep -c . "$WAKES")" = "$2" ] || { echo "at $1 expected $2 wakes" >&2; exit 1; }
      }
      expect 1000 1
      expect 1059 1
      expect 1060 2
      expect 1179 2
      expect 1180 3
      expect 1419 3
      expect 1420 4
      expect 1659 4
      expect 1660 5
    ' _ "$WATCH" || fail "the held-alert reminders did not follow the base-then-doubling schedule: $(cat "$wakes" 2>/dev/null)"
  pass "held-alert reminders start one base interval apart and double up to the cap"
}

make_path_without_deadline_tools() {  # <destination>
  local destination=$1 path_dir path name old_ifs
  old_ifs=$IFS
  IFS=:
  for path_dir in $PATH; do
    [ -d "$path_dir" ] || continue
    for path in "$path_dir"/*; do
      [ -f "$path" ] && [ -x "$path" ] || continue
      name=${path##*/}
      case "$name" in timeout|gtimeout) continue ;; esac
      [ -e "$destination/$name" ] || ln -s "$path" "$destination/$name"
    done
  done
  IFS=$old_ifs
}

test_remote_deadline_fallback() {  # <gtimeout|perl>
  local mode=$1 dir state fakebin runtimebin out statusf window key sig pid on_bin sentinel
  local calls fallback_marker started elapsed real_timeout pane_hash
  dir=$(make_case "remote-$mode-fallback"); state="$dir/state"; fakebin="$dir/fakebin"
  runtimebin="$dir/runtimebin"; mkdir -p "$runtimebin"
  out="$dir/watch.out"; statusf="$state/remote.status"; window="remote:$mode"
  on_bin="$dir/fm-on.pl"; sentinel="$dir/descendant-survived"; calls="$dir/remote-calls"
  fallback_marker="$dir/$mode-called"
  printf 'window=%s\nkind=secondmate\nremote_host=remote-mac\nhome=/remote/home\n' "$window" > "$state/remote.meta"
  printf 'working: supervising remote crew\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-remote_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  cat > "$on_bin" <<'PL'
#!/usr/bin/env perl
use strict;
use warnings;
open my $calls, '>>', $ENV{FM_FAKE_REMOTE_CALLS} or die $!;
print {$calls} (($ARGV[2] // 'missing') . "\n");
close $calls;
if (defined $ENV{FM_FAKE_REMOTE_AGE}) {
  print "$ENV{FM_FAKE_REMOTE_AGE}\n";
  exit 0;
}
$SIG{TERM} = 'IGNORE';
my $pid = fork();
die "fork failed" unless defined $pid;
if (!$pid) {
  $SIG{TERM} = 'IGNORE';
  sleep 4;
  open my $fh, '>', $ENV{FM_TEST_SENTINEL} or die $!;
  print {$fh} "survived\n";
  close $fh;
  exit 0;
}
sleep 30;
PL
  chmod +x "$on_bin"
  make_path_without_deadline_tools "$runtimebin"
  ln -sf "$fakebin/tmux" "$runtimebin/tmux"
  if [ "$mode" = gtimeout ]; then
    real_timeout=$(command -v timeout) || fail "gtimeout fallback test requires timeout to back its shim"
    cat > "$runtimebin/gtimeout" <<'SH'
#!/usr/bin/env bash
: > "${FM_FAKE_FALLBACK_MARKER:?}"
exec "${FM_FAKE_REAL_TIMEOUT:?}" "$@"
SH
    chmod +x "$runtimebin/gtimeout"
  fi
  export FM_FAKE_CREW_STATE='state: working · source: run-step · supervising remote crew'
  started=$(date +%s)
  PATH="$runtimebin" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_ON_BIN="$on_bin" \
    FM_FAKE_REMOTE_CALLS="$calls" FM_TEST_SENTINEL="$sentinel" \
    FM_FAKE_FALLBACK_MARKER="$fallback_marker" FM_FAKE_REAL_TIMEOUT="${real_timeout:-}" \
    FM_WATCH_REMOTE_TIMEOUT=1 \
    FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.remote-unreachable-since-remote" 180 \
    || { reap "$pid"; fail "$mode fallback did not route a bounded probe failure into the unreachable episode"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "$mode fallback turned an inconclusive probe into stale evidence"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "$mode fallback printed a wake for an inconclusive probe: $(cat "$out")"; }
  reap "$pid"
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -le 18 ] || fail "$mode fallback exceeded its watcher bound: ${elapsed}s"
  sleep 5
  [ ! -e "$sentinel" ] || fail "$mode fallback left a TERM-ignoring descendant alive"
  if [ "$mode" = gtimeout ]; then
    [ -e "$fallback_marker" ] || fail "gtimeout fallback was not selected"
  fi
  ack_stopped_cycle "$state" || fail "could not acknowledge the $mode fallback probe stop"
  # A conclusive stale age through the same fallback still reaches the ordinary
  # wedge escalation. Prime the pane bookkeeping so the aged timer is reached.
  pane_hash=$(hash_text "secondmate watcher beacon missing or stale: $window")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '2\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$runtimebin" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_ON_BIN="$on_bin" \
    FM_FAKE_REMOTE_CALLS="$calls" FM_TEST_SENTINEL="$sentinel" \
    FM_FAKE_FALLBACK_MARKER="$fallback_marker" FM_FAKE_REAL_TIMEOUT="${real_timeout:-}" \
    FM_FAKE_REMOTE_AGE=500 \
    FM_WATCH_REMOTE_TIMEOUT=1 \
    FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 60 || fail "$mode fallback did not reach wedge escalation"
  grep -F "possible wedge" "$out" >/dev/null || fail "$mode fallback omitted possible-wedge escalation"
  sleep 5
  [ ! -e "$sentinel" ] || fail "$mode fallback wedge poll left a TERM-ignoring descendant alive"
  unset FM_FAKE_CREW_STATE
}

test_remote_deadline_gtimeout_fallback() {
  test_remote_deadline_fallback gtimeout
  pass "the gtimeout fallback bounds remote probes and still permits a conclusive stale escalation"
}

test_remote_deadline_perl_process_group_fallback() {
  test_remote_deadline_fallback perl
  pass "the Perl fallback bounds remote probes and still permits a conclusive stale escalation"
}

test_secondmate_stale_supervisor_beacon_escalates() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid home back
  dir=$(make_case secondmate-stale-beacon); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  home="$dir/secondmate-home"; mkdir -p "$home/state"
  window="test:fm-secondmate-stale-beacon"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$home" > "$state/secondmate-working.meta"
  : > "$home/state/.last-watcher-beat"
  back=$(( $(date +%s) - 500 ))
  set_mtime "$back" "$home/state/.last-watcher-beat"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · supervising a live child'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  # The synthetic stale-secondmate hash intentionally differs from the seeded
  # pane hash, so production needs three one-second polls before publishing the
  # wedge timer. Leave scheduling headroom beyond that exact boundary.
  wait_numeric_file "$state/.stale-since-$key" 100 || {
    reap "$pid"; fail "a stale secondmate supervisor beacon did not start wedge tracking"
  }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the stale secondmate beacon stop"

  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a stale secondmate supervisor beacon did not wedge-escalate"
  grep -F "stale: $window" "$out" >/dev/null || fail "stale secondmate supervisor beacon omitted stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "stale secondmate supervisor beacon omitted possible-wedge escalation"
  unset FM_FAKE_CREW_STATE
  pass "a stale secondmate-home watcher beacon still reaches genuine wedge escalation"
}

test_secondmate_capture_failure_escalates() {
  local dir state fakebin out statusf window key sig pid home back
  dir=$(make_case secondmate-capture-failure); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-working.status"
  home="$dir/secondmate-home"; mkdir -p "$home/state"
  window="test:fm-secondmate-capture-failure"
  printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$home" > "$state/secondmate-working.meta"
  : > "$home/state/.last-watcher-beat"
  back=$(( $(date +%s) - 500 ))
  set_mtime "$back" "$home/state/.last-watcher-beat"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"; exit 0 ;;
  capture-pane) exit 97 ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · supervising a live child'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 100 || {
    reap "$pid"; fail "a local secondmate capture failure did not start wedge tracking"
  }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the secondmate capture-failure stop"

  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a local secondmate capture failure did not wedge-escalate"
  grep -F "stale: $window" "$out" >/dev/null || fail "local capture failure omitted stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "local capture failure omitted possible-wedge escalation"
  unset FM_FAKE_CREW_STATE
  pass "a local secondmate capture failure still reaches genuine wedge escalation"
}

test_secondmate_changing_capture_escalates() {
  local dir state fakebin out statusf window key sig pid home back capture_count
  dir=$(make_case secondmate-changing-capture); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-working.status"; capture_count="$dir/capture-count"
  home="$dir/secondmate-home"; mkdir -p "$home/state"
  window="test:fm-secondmate-changing-capture"
  printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$home" > "$state/secondmate-working.meta"
  : > "$home/state/.last-watcher-beat"
  back=$(( $(date +%s) - 500 ))
  set_mtime "$back" "$home/state/.last-watcher-beat"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"; exit 0 ;;
  capture-pane)
    count=$(cat "${FM_FAKE_CAPTURE_COUNT:?}" 2>/dev/null || echo 0)
    count=$((count + 1))
    printf '%s\n' "$count" > "$FM_FAKE_CAPTURE_COUNT"
    printf 'idle secondmate footer tick %s\n' "$count"
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · supervising a live child'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_CAPTURE_COUNT="$capture_count" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 100 || {
    reap "$pid"; fail "a changing local secondmate capture prevented wedge tracking"
  }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the changing secondmate capture stop"
  [ "$(cat "$capture_count" 2>/dev/null || echo 0)" -ge 3 ] \
    || fail "changing-capture fixture did not produce multiple distinct captures"

  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_CAPTURE_COUNT="$capture_count" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a changing local secondmate capture did not wedge-escalate"
  grep -F "possible wedge" "$out" >/dev/null || fail "changing local capture omitted possible-wedge escalation"
  unset FM_FAKE_CREW_STATE
  pass "a changing local secondmate capture still reaches genuine wedge escalation"
}

test_secondmate_future_supervisor_beacon_escalates() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid home ahead
  dir=$(make_case secondmate-future-beacon); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  home="$dir/secondmate-home"; mkdir -p "$home/state"
  window="test:fm-secondmate-future-beacon"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\nhome=%s\n' "$window" "$home" > "$state/secondmate-working.meta"
  : > "$home/state/.last-watcher-beat"
  ahead=$(( $(date +%s) + 500 ))
  set_mtime "$ahead" "$home/state/.last-watcher-beat"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · supervising a live child'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 100 \
    || { reap "$pid"; fail "a future-dated secondmate beacon suppressed wedge tracking"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a future-dated secondmate-home beacon cannot prove liveness"
}

test_secondmate_unpause_clears_pause_tracking() {
  local dir state fakebin out statusf window key pid
  dir=$(make_case secondmate-unpause-clears); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-resumed.status"; window="test:fm-secondmate-resumed"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-resumed.meta"
  printf 'working: upstream landed\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-secondmate-resumed_status"
  key=${window//:/_}
  key=${key//\//_}
  key=${key//./_}
  : > "$state/.paused-$key"
  : > "$state/.paused-rechecked-$key"
  : > "$state/.paused-resurfaced-$key"
  : > "$state/.stale-$key"
  : > "$state/.stale-since-$key"
  : > "$state/.wedge-escalations-$key"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 20 || fail "watcher exited while reconciling a resumed secondmate: $(cat "$out")"
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "resumed secondmate retained the pause marker"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "resumed secondmate retained stale tracking"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "resumed secondmate retained wedge tracking"; }
  reap "$pid"
  pass "a resumed secondmate clears pause and stale tracking before stale exemption"
}

test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash() {
  local dir state fakebin out capture_file window key pane_hash sig pid i
  dir=$(make_case nonterminal-stale-pause-transition); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-transition"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/transition.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ -e "$state/.paused-$key" ] && [ ! -e "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash did not enter paused mode"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "pause transition retained its wedge timer"; }
  wait_live "$pid" 30 || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional entered-pause watcher stop"

  printf 'working: upstream landed, resuming\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ ! -e "$state/.paused-$key" ] && [ -s "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash retained paused mode after resume"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "unchanged stale hash did not restart wedge tracking after resume"; }
  wait_live "$pid" 30 || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "unchanged stale hashes reclassify when a crew enters or leaves pause"
}

test_nonterminal_paused_rechecks_authoritative_state() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-paused-recheck); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-pause-recheck"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/pause-recheck.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/pause-recheck.status"
  sig=$(seen_sig "$state/pause-recheck.status"); printf '%s' "$sig" > "$state/.seen-pause-recheck_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "an active run behind a declared pause surfaced instead of resuming wedge tracking: $(cat "$out")"
  fi
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "authoritative active run retained paused mode"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "authoritative active run did not resume wedge tracking"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a declared pause is periodically rechecked against authoritative active-run state"
}

test_paused_authoritative_working_preserves_wedge_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case paused-working-preserves-wedge-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-paused-working"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/paused-working.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "authoritative working state did not start wedge tracking"; }
  since=$(cat "$state/.stale-since-$key")
  sleep 2
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || true)" = "$since" ] \
    || { reap "$pid"; fail "repeat authoritative working recheck reset the wedge timer"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional authoritative-working stop"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "authoritative working state did not wedge-escalate past the threshold"
  grep -F "possible wedge" "$out" >/dev/null || fail "authoritative working wedge escalation omitted its reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "wedge timer remained after authoritative working escalation"
  unset FM_FAKE_CREW_STATE
  pass "a paused status overridden by authoritative working preserves its wedge timer and escalates"
}

# --- consecutive wedge escalations on the same pane demand deep inspection ----
# Root cause of the PR #252 incident's ~20 minutes of unnoticed green: each
# wedge escalation fires, gets classified as "still validating" one poll later
# (the timer restarts, see wedge_timer_check), and repeats forever on a pane
# that never changes. A single escalation reason looks identical every round,
# so nothing in the payload itself signals "this has now happened N times in a
# row" - that judgment call was left entirely to the supervisor noticing the
# repetition on its own. This is the safety-net fix: past
# FM_WEDGE_DEMAND_INSPECT_COUNT consecutive escalations on the SAME pane, the
# wake reason itself carries a "demand-deep-inspection" marker.

test_wedge_escalation_marks_demand_deep_inspection_after_threshold() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case wedge-escalation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged.status"
  sig=$(seen_sig "$state/wedged.status"); printf '%s' "$sig" > "$state/.seen-wedged_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Priming round: first sighting of this stale hash classifies and absorbs it
  # (establishing .stale-$key and starting the wedge timer) without going
  # through wedge_timer_check at all - mirrors the existing wedge tests' Phase A.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited on the priming round (should absorb): $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    # Backdate the wedge timer past the threshold before each round, mirroring
    # the existing wedge-escalation tests' Phase B (the subsequent-sight timer
    # path does not re-read the crew state).
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 40 || fail "watcher did not escalate on consecutive wedge round $n: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge wedge escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "escalation counter did not persist across consecutive rounds"
  unset FM_FAKE_CREW_STATE
  pass "consecutive wedge escalations on the same pane accumulate and demand deep inspection at the threshold"
}

test_wedge_escalation_resets_when_pane_becomes_active() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-escalation-reset); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged-reset"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged-reset.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged-reset.status"
  sig=$(seen_sig "$state/wedged-reset.status"); printf '%s' "$sig" > "$state/.seen-wedged-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Pre-seed one escalation as if a prior wedge round already fired.
  printf '1\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # The pane content changes (the crew is active again): the hash no longer
  # matches, so the watcher resets escalation bookkeeping instead of escalating.
  printf 'new output, crew active again' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited on a fresh (changed) pane hash: $(cat "$out")"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a changed pane hash did not reset the wedge-escalation counter"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a pane becoming active again resets the consecutive wedge-escalation counter"
}

# --- busy pane duration bound: a completed-turn age gate on top of busy -----
# 2026-07 hibit-agent-focus-nonsteal-r1 incident: a busy pane (herdr "working"
# and/or the harness's rendered busy footer) is unconditional, unbounded proof
# of liveness in every existing classifier, so a genuinely hung foreground tool
# call behind a busy signature ran undetected for 25h. BUSY_TURN_MAX_SECS bounds
# how long a busy pane may run with no completed turn (state/<id>.turn-ended, or
# the task's spawn record before any turn completes); past the bound the SAME
# wedge_timer_check already used for a provably-working non-busy stale takes
# over, so escalation reuses the identical stale reason, escalation counter, and
# demand-deep-inspection marker - never an automatic interrupt or restart.

test_busy_pane_below_turn_age_bound_is_absorbed() {
  local dir state fakebin out capture_file window key sig pid
  dir=$(make_case busy-below-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-fresh"
  printf 'Working... (12.3s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=g1\n' "$window" > "$state/busy-fresh.meta"
  record_pi_busy "$state" busy-fresh
  printf 'working: setup complete\n' > "$state/busy-fresh.status"
  sig=$(seen_sig "$state/busy-fresh.status"); printf '%s' "$sig" > "$state/.seen-busy-fresh_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch "$state/busy-fresh.turn-ended.g1"
  prime_turnend_seen "$state/busy-fresh.turn-ended.g1"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=999 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a busy pane below the turn-age bound was escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a busy pane below the turn-age bound printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a busy pane below the turn-age bound started a wedge timer"
  reap "$pid"
  pass "a busy worker below the turn-age bound remains working with no escalation"
}

test_busy_pane_stable_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-stable-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-stable"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-stable.meta"
  record_pi_busy "$state" busy-stable
  printf 'working: setup complete\n' > "$state/busy-stable.status"
  sig=$(seen_sig "$state/busy-stable.status"); printf '%s' "$sig" > "$state/.seen-busy-stable_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No completed turn ever recorded for this task: age the spawn record itself.
  touch -t 200001010000 "$state/busy-stable.meta"

  # Phase A: past the bound, the stable-hash busy pane is absorbed but starts
  # the wedge timer (mirrors the existing provably-working-stale Phase A/B).
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a stable-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a stable-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional stable-hash phase-A stop"

  # Phase B: backdate the wedge timer past the threshold; the next poll escalates.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a stable-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation did not flag a possible wedge"
  pass "a busy worker with a stable pane hash still escalates once its completed-turn age reaches the bound"
}

# Regression fixture for the incident's actual masking condition: Pi's rendered
# elapsed-time footer changes every poll, so the pane hash never repeats and the
# watcher always takes the "new hash" branch, never the stable-hash one above.
test_busy_pane_changing_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case busy-changing-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-ticking"
  printf 'Working... (3600.1s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-ticking.meta"
  record_pi_busy "$state" busy-ticking
  printf 'working: setup complete\n' > "$state/busy-ticking.status"
  sig=$(seen_sig "$state/busy-ticking.status"); printf '%s' "$sig" > "$state/.seen-busy-ticking_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch -t 200001010000 "$state/busy-ticking.meta"
  # No pre-seeded .hash-<key>: with a real ticking elapsed footer, every poll
  # lands here (h != prev) - the reproduction's actual masking condition.

  # Phase A: first sight past the bound absorbs and starts the wedge timer,
  # without ever needing the "genuinely stale" hash-match path.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a changing-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a changing-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional changing-hash phase-A stop"

  # Phase B: another tick (still a fresh, never-before-seen hash) plus a
  # backdated wedge timer escalates exactly as the stable-hash case does.
  printf 'Working... (3601.2s)' > "$capture_file"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a changing-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not flag a possible wedge"
  pass "a busy worker whose pane hash changes every poll still escalates once its completed-turn age reaches the bound"
}

# A single blocking external wait can keep a declared-pause pane semantically
# busy past the completed-turn bound, bypassing the ordinary idle pause path.
# Pin both sides of the discriminator on the same pane: the declared pause uses
# the long cadence, and lifting the declaration restores wedge escalation.
test_busy_declared_pause_uses_long_cadence_then_restores_wedge() {
  local dir state fakebin out capture_file window key sig pid statusf
  dir=$(make_case busy-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-review-scout"
  statusf="$state/review-scout.status"
  printf 'Working... (7200.4s) lavish-axi poll' > "$capture_file"
  printf 'window=%s\nkind=scout\nharness=pi\n' "$window" > "$state/review-scout.meta"
  record_pi_busy "$state" review-scout
  printf 'paused: hosting the Lavish review, awaiting captain feedback\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-review-scout_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch -t 200001010000 "$state/review-scout.meta"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=1 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "a declared pause on a busy review pane was escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a declared pause on a busy review pane printed a wake reason: $(cat "$out")"
  [ -e "$state/.paused-$key" ] || fail "the busy-turn bound did not apply the declared-pause cadence"
  [ ! -e "$state/.stale-since-$key" ] || fail "a declared pause on a busy pane started the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a declared pause on a busy pane incremented the escalation counter"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional busy declared-pause stop"

  set_mtime $(( $(date +%s) - 500 )) "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-review-scout_status"
  printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=1 \
    FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || { reap "$pid"; fail "a declared pause past the long cadence was never rechecked"; }
  grep -F "awaiting external" "$out" >/dev/null || fail "the recheck was not labeled a declared-pause recheck: $(cat "$out")"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause on a busy pane was mislabeled a possible wedge: $(cat "$out")"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the declared-pause re-surface throttle was cleared by the busy-turn bound"
  [ ! -e "$state/.stale-since-$key" ] || fail "a declared-pause recheck used the wedge timer"
  ack_stopped_cycle "$state" || fail "could not acknowledge the declared-pause recheck"

  printf 'working: review closed, resuming the sweep\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-review-scout_status"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "a lifted pause escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a lifted pause did not restore the busy-turn wedge timer"
  [ ! -e "$state/.paused-$key" ] || fail "a lifted pause left declared-pause bookkeeping behind"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional lifted-pause stop"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || { reap "$pid"; fail "a lifted pause on an over-age busy pane no longer wedge-escalates"; }
  grep -F "possible wedge" "$out" >/dev/null || fail "the restored busy-turn escalation did not flag a possible wedge: $(cat "$out")"
  pass "a busy declared pause uses the long cadence, and lifting it restores wedge escalation"
}

test_busy_pane_turn_end_touch_resets_age() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-turn-end-resets-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-reset"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=g1\n' "$window" > "$state/busy-reset.meta"
  record_pi_busy "$state" busy-reset
  printf 'working: setup complete\n' > "$state/busy-reset.status"
  sig=$(seen_sig "$state/busy-reset.status"); printf '%s' "$sig" > "$state/.seen-busy-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A wedge is already mid-escalation, as if several over-age polls already ran.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  # The worker's most recent turn just completed: touching turn-ended resets age.
  touch "$state/busy-reset.turn-ended.g1"
  prime_turnend_seen "$state/busy-reset.turn-ended.g1"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a freshly completed turn on a busy pane was still escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a freshly completed turn on a busy pane printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a freshly completed turn did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a freshly completed turn did not clear the escalation counter"
  reap "$pid"
  pass "touching a busy worker's completed-turn marker resets the age and prevents an old-age escalation"
}

test_busy_pane_repeated_escalation_reaches_demand_deep_inspection() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case busy-turn-age-demand-inspect); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-demand-inspect"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=g1\n' "$window" > "$state/busy-demand.meta"
  record_pi_busy "$state" busy-demand
  printf 'working: setup complete\n' > "$state/busy-demand.status"
  sig=$(seen_sig "$state/busy-demand.status"); printf '%s' "$sig" > "$state/.seen-busy-demand_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  touch -t 200001010000 "$state/busy-demand.turn-ended.g1"
  prime_turnend_seen "$state/busy-demand.turn-ended.g1"

  # Priming round: first sighting past the turn-age bound absorbs and starts
  # the wedge timer, mirroring the existing provably-working wedge tests.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "priming round for busy turn-age escalation was not absorbed: $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional busy-wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 40 || fail "busy turn-age escalation round $n did not escalate: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "busy turn-age round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "busy turn-age round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "busy turn-age round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge busy turn-age escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "busy turn-age escalation counter did not persist across consecutive rounds"
  pass "repeated busy turn-age escalations reuse the existing escalation counter and demand deep inspection at the threshold"
}

# Behavioral proof that the production default (no FM_BUSY_TURN_MAX_SECS override
# anywhere in this env) is 3600s: a completed turn 5 minutes old must not start a
# wedge timer, while one 66 minutes old must - bracketing the default around 3600
# without waiting a literal hour.
test_busy_pane_default_turn_age_bound_is_3600s() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-default-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-default"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=g1\n' "$window" > "$state/busy-default.meta"
  record_pi_busy "$state" busy-default
  printf 'working: setup complete\n' > "$state/busy-default.status"
  sig=$(seen_sig "$state/busy-default.status"); printf '%s' "$sig" > "$state/.seen-busy-default_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  set_mtime $(( $(date +%s) - 300 )) "$state/busy-default.turn-ended.g1"
  prime_turnend_seen "$state/busy-default.turn-ended.g1"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a 5-minute-old completed turn tripped the default busy-turn-age bound: $(cat "$out")"
  fi
  [ ! -e "$state/.stale-since-$key" ] || fail "a 5-minute-old completed turn started a wedge timer under the default bound"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional five-minute-bound stop"

  set_mtime $(( $(date +%s) - 4000 )) "$state/busy-default.turn-ended.g1"
  prime_turnend_seen "$state/busy-default.turn-ended.g1"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a 66-minute-old completed turn escalated before the wedge threshold under the default bound: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a 66-minute-old completed turn did not start a wedge timer under the default bound (default is not 3600s)"
  reap "$pid"
  pass "the production default busy-turn-age bound is 3600s (5min under does not wedge, 66min over does)"
}

test_nonterminal_stale_repairs_missing_or_corrupt_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case nonterminal-stale-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet-timer"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet-timer.meta"
  printf 'working: still compiling\n' > "$state/quiet-timer.status"
  sig=$(seen_sig "$state/quiet-timer.status"); printf '%s' "$sig" > "$state/.seen-quiet-timer_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with missing timer did not initialize stale-since"; }
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    fail "watcher exited while repairing a missing stale-since timer: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "missing stale-since repair enqueued a wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional missing-timer repair stop"

  printf 'corrupt\n' > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with corrupt timer did not repair stale-since"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" != "corrupt" ] || { reap "$pid"; fail "corrupt stale-since value was left in place"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "corrupt stale-since repair enqueued a wake"; }
  reap "$pid"
  pass "matching non-terminal stale suppressors repair missing or corrupt stale-since timers"
}

# --- quiet pane, worktree still being written: deferred, never wedge-escalated -
# The live 2026-08-14 case: one crew produced eight consecutive possible-wedge
# escalations in an afternoon, three of them demanding deep inspection, while it
# was demonstrably writing source, then tests, then documentation. The detector's
# two inputs (pane quietness, run step) cannot see that, so the pane looks frozen.
# Both halves of the contract are asserted on the SAME fixture, because the whole
# point is that only the worktree evidence differs: writing defers, silent
# escalates on the unchanged schedule.
test_wedge_escalation_deferred_while_worktree_is_written() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-worktree-writes); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-writing"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/writing.meta"
  printf 'working: implementing\n' > "$state/writing.status"
  sig=$(seen_sig "$state/writing.status"); printf '%s' "$sig" > "$state/.seen-writing_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Already-classified hash with an idle window that opened 500s ago, so the very
  # first stale poll lands straight on the at-threshold wedge branch (this repeat
  # path never re-reads crew state, so the worktree evidence is the only input
  # that can change the outcome).
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"

  # Phase A: the crew wrote a file after the idle window opened. Deferred.
  printf 'int main(void) { return 0; }\n' > "$wt/src/main.c"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher wedge-escalated a quiet pane whose worktree was being written: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "a written-worktree deferral printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a written-worktree deferral enqueued a wake"; }
  [ -e "$state/.writing-since-$key" ] || { reap "$pid"; fail "the write-deferral chain marker was not recorded"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "a deferral advanced the wedge escalation counter"; }
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || echo 0)" -gt "$back" ] \
    || { reap "$pid"; fail "a deferral did not restart the idle timer, so the next window cannot re-probe"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: same fixture, same quiet pane, but nothing written during this idle
  # window (the crew really is stalled). The unchanged schedule must still fire.
  set_mtime "$(( $(date +%s) - 900 ))" "$wt/src/main.c"
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a stalled crew that wrote nothing did not wedge-escalate on the existing schedule"
  grep -F "stale: $window" "$out" >/dev/null || fail "the stalled-crew escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "the stalled-crew escalation did not flag a possible wedge"
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || true)" = 1 ] || fail "the stalled-crew escalation was not counted"
  [ ! -e "$state/.stale-since-$key" ] || fail "the idle timer was not cleared after a real escalation"
  [ ! -e "$state/.writing-since-$key" ] || fail "the write-deferral chain outlived a real escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the stalled-crew escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "the stalled-crew escalation was not queued"
  pass "a quiet pane writing its own worktree is deferred, while one writing nothing still wedge-escalates on the unchanged schedule"
}

# A deferral is not silence. A worktree can churn without real progress (a
# rewritten log, a build touching the same file), so the whole deferral chain ages
# and re-surfaces once per PAUSE_RESURFACE_SECS - the same bounded cadence a
# declared pause uses - labeled as a recheck rather than a wedge.
test_write_deferral_resurfaces_on_the_bounded_cadence() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-worktree-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-churn"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/churn.meta"
  printf 'working: implementing\n' > "$state/churn.status"
  sig=$(seen_sig "$state/churn.status"); printf '%s' "$sig" > "$state/.seen-churn_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  # This pane has been deferring on write evidence for 500s already.
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  printf 'churn\n' > "$wt/src/main.c"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a long-running write deferral never re-surfaced on the bounded cadence"
  grep -F "stale: $window" "$out" >/dev/null || fail "the write-deferral recheck did not print a stale wake"
  grep -F "writing its worktree" "$out" >/dev/null || fail "the write-deferral recheck was not labeled as such"
  grep -F "possible wedge" "$out" >/dev/null && fail "a write-deferral recheck was mislabeled a possible wedge"
  [ -e "$state/.writing-resurfaced-$key" ] || fail "the write-deferral re-surface throttle marker was not recorded"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a write-deferral recheck advanced the wedge escalation counter"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the write-deferral recheck failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "the write-deferral recheck was not queued"
  pass "a write deferral re-surfaces once on the bounded pause cadence, so a churning worktree cannot stay invisible"
}

# The worktree recorded for a secondmate is a provisioned firstmate home, and that
# home runs its OWN supervision inside itself: its watcher beacon, pane hashes and
# heartbeats keep state/ churning whether or not the mate produced anything. Reading
# that as crew progress would quietly relax the kind-agnostic busy-turn backstop from
# the escalation cadence to the hourly recheck for work that produced nothing, so the
# probe must report no evidence and the unchanged schedule must still fire.
test_secondmate_home_supervision_churn_is_not_write_evidence() {
  local dir state fakebin out drain_out capture_file window key sig pid home back
  dir=$(make_case secondmate-home-churn); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-mate"; home="$dir/mate-home"
  mkdir -p "$home/state"
  printf 'sm-mate\n' > "$home/.fm-secondmate-home"
  printf 'Working... (12.3s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\nworktree=%s\n' "$window" "$home" > "$state/mate.meta"
  record_pi_busy "$state" mate
  # An ordinary crew recording a provisioned mate home is the route that actually
  # reaches the probe: a kind=secondmate window of its own is triaged only under a
  # declared pause, and a declared pause takes the bounded recheck cadence instead of
  # the wedge timer. The home marker alone is what excludes the walk, so the exclusion
  # is what this asserts. A busy pane is bounded by its completed-turn age; no turn
  # ever completed here, so the spawn record itself is aged past the bound that routes
  # it into the wedge timer.
  printf 'working: implementing\n' > "$state/mate.status"
  sig=$(seen_sig "$state/mate.status"); printf '%s' "$sig" > "$state/.seen-mate_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  set_mtime "$(( $(date +%s) - 4000 ))" "$state/mate.meta"
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  # The only thing written since the idle window opened is the mate home's own
  # supervision bookkeeping.
  printf 'beat\n' > "$home/state/.last-watcher-beat"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_BUSY_TURN_MAX_SECS=1 FM_PAUSE_RESURFACE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a mate home's own supervision churn deferred an escalation it must not defer"
  grep -F "stale: $window" "$out" >/dev/null || fail "the mate-home escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "the mate-home escalation did not flag a possible wedge"
  [ ! -e "$state/.writing-since-$key" ] || fail "a mate's provisioned home was probed as if it were a code tree"
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || true)" = 1 ] || fail "the mate escalation was not counted"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the mate escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "the mate escalation was not queued"
  pass "a secondmate's own home supervision churn is not crew write evidence, so a pane recording that home keeps the unchanged escalation schedule"
}

# A write deferral is a bounded chain, not a permanent one: its .writing-since
# marker ages the whole chain so a churning worktree still re-surfaces once per
# PAUSE_RESURFACE_SECS. That only holds while the chain belongs to the CURRENT quiet
# stretch, so every path that restarts the idle-window timer must drop it too. The
# reachable case is a pane that deferred on write evidence and later has its timer
# repaired: a long-finished chain would make the first deferral of the new window
# re-surface immediately instead of after a fresh window.
test_timer_repair_drops_a_finished_write_deferral_chain() {
  local dir state fakebin out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-write-chain-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-chain-repair"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/chain-repair.meta"
  printf 'working: implementing\n' > "$state/chain-repair.status"
  sig=$(seen_sig "$state/chain-repair.status"); printf '%s' "$sig" > "$state/.seen-chain-repair_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  # A deferral chain left over from an earlier quiet stretch, already well past the
  # bounded re-surface window.
  back=$(( $(date +%s) - 5000 ))
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  # The idle-window timer is corrupt, so this poll repairs it and opens a NEW quiet
  # window without probing the worktree at all.
  printf 'corrupt\n' > "$state/.stale-since-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 \
    || { reap "$pid"; fail "the corrupt idle-window timer was not repaired"; }
  # Timer publication precedes chain cleanup; observe a completed poll before
  # asserting the rest of the repair's bookkeeping.
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; fail "the timer-repair poll did not complete"; }
  [ ! -e "$state/.writing-since-$key" ] \
    || { reap "$pid"; fail "an idle-window timer repair kept a finished write-deferral chain"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the idle-window timer repair enqueued a wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional timer-repair watcher stop"

  # The new quiet window now crosses the escalation threshold while the crew writes
  # its worktree. That deferral must get a FRESH re-surface window rather than
  # inheriting the finished chain's age.
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  printf 'int main(void) { return 0; }\n' > "$wt/src/main.c"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "the first deferral of a new quiet window re-surfaced at once, so it inherited a finished chain: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "a fresh write deferral printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a fresh write deferral enqueued a wake"; }
  [ -e "$state/.writing-since-$key" ] || { reap "$pid"; fail "the new deferral recorded no chain marker"; }
  [ ! -e "$state/.writing-resurfaced-$key" ] \
    || { reap "$pid"; fail "a fresh write deferral spent its bounded re-surface on the first poll"; }
  reap "$pid"
  pass "an idle-window timer repair drops a finished write-deferral chain, so the next deferral gets a fresh re-surface window"
}

# The same chain must not outlive either first-sight path through a captain-relevant
# status line, because both also open a new idle window: the provably-working absorb
# and the plain surface.
test_terminal_first_sight_drops_a_finished_write_deferral_chain() {
  local dir state fakebin out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-write-chain-first-sight); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-chain-firstsight"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/chain-first.meta"
  printf 'done: implementation complete, ready to validate\n' > "$state/chain-first.status"
  sig=$(seen_sig "$state/chain-first.status"); printf '%s' "$sig" > "$state/.seen-chain-first_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  back=$(( $(date +%s) - 5000 ))
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # First sight of this hash, absorbed because the active run outranks the stale
  # captain-relevant line. The absorb opens a new idle window, so the finished chain
  # must go with it.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=999 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "the overridden terminal status was not absorbed on first sight: $(cat "$out")"
  fi
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] \
    || { reap "$pid"; fail "the first-sight absorb did not advance the stale suppressor"; }
  [ ! -e "$state/.writing-since-$key" ] \
    || { reap "$pid"; fail "the provably-working first-sight absorb kept a finished write-deferral chain"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional first-sight absorb stop"

  # Same pane, first sight again, but nothing overrides the status line now, so it
  # surfaces. That path drops the idle-window timer, so it must drop the chain too.
  rm -f "$state/.stale-$key" "$state/.stale-since-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  FM_FAKE_CREW_STATE='state: unknown · source: none · no run, no busy pane'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=999 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a first-sight captain-relevant status was not surfaced"
  grep -F "stale: $window" "$out" >/dev/null || fail "the first-sight surface did not print a stale wake"
  [ ! -e "$state/.writing-since-$key" ] \
    || fail "the first-sight surface kept a finished write-deferral chain"
  unset FM_FAKE_CREW_STATE
  pass "both first-sight paths through a captain-relevant status drop a finished write-deferral chain with the idle window"
}

# --- triage debug log stays size capped -------------------------------------

test_triage_log_size_cap_accepts_spaced_wc_counts() {
  local dir state fakebin out status_file pid lines i
  dir=$(make_case triage-log-spaced-wc); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  i=1
  while [ "$i" -le 3000 ]; do
    printf 'old line %04d\n' "$i" >> "$state/.watch-triage.log"
    i=$((i + 1))
  done
  cat > "$fakebin/wc" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "-c" ]; then
  printf '   999999\n'
  exit 0
fi
exit 127
SH
  chmod +x "$fakebin/wc"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # Provably working so the no-verb signal is absorbed (which is what writes the
  # triage log line under test).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_WATCH_TRIAGE_LOG_MAX_BYTES=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a benign signal while testing log capping: $(cat "$out")"
  fi
  i=0
  while [ "$i" -lt 30 ]; do
    lines=$(awk 'END { print NR + 0 }' "$state/.watch-triage.log")
    [ "$lines" -le 2000 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lines" -le 2000 ] || { reap "$pid"; fail "triage log was not capped when wc emitted a spaced byte count (lines=$lines)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "benign signal enqueued a wake while testing log capping"; }
  reap "$pid"
  pass "triage log capping handles wc byte counts with leading spaces"
}

# --- process-event delivery -------------------------------------------------
# A durably captured process-event result publishes an ordinary `check` wake on
# the durable queue. The watcher must deliver that queued wake proactively -
# print an actionable reason and exit into the same rewake path every other
# actionable wake uses - rather than leaving it to be found by a manual drain.

# Run the runner against a case home. FM_ROOT_OVERRIDE (exported by the shared
# wake harness to keep the drain's tangle check inert) would otherwise point the
# runner at a root with no installed adapters, and the claim root must stay
# inside the case so nothing here can observe a real home's source ownership.
pe_case() {  # <dir> <command>...
  local dir=$1
  shift
  (unset FM_ROOT_OVERRIDE
   FM_PROCEVENT_CLAIM_ROOT="$dir/claims" FM_HOME="$dir" "$ROOT/bin/fm-procevent.sh" "$@")
}

# Capture one real process-event result into <dir>'s home, then retire the
# source so the fixture holds exactly the reported end state: one durably
# captured, unhandled, queued result and no remaining poll work.
seed_captured_procevent_result() {  # <dir>
  local dir=$1 i=0
  pe_case "$dir" register lavish delivery-src -- \
    /bin/sh -c 'printf "session:\n  file: /a.html\n  status: waiting\n"' >/dev/null || return 1
  pe_case "$dir" reconcile >/dev/null || return 1
  while [ "$i" -lt 100 ]; do
    [ -s "$dir/state/.wake-queue" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  pe_case "$dir" retire delivery-src >/dev/null || return 1
  [ -s "$dir/state/.wake-queue" ]
}

# The watcher, scoped by FM_HOME rather than FM_STATE_OVERRIDE, so the
# per-cycle reconcile it launches resolves the same home's state.
procevent_watch_bg() {  # <dir> <out>
  local dir=$1 out=$2
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
}

test_procevent_captured_result_surfaces_proactively() {
  local dir state out drain_out pid beacon_age
  dir=$(make_case procevent-delivery); state="$dir/state"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"
  grep -F "procevent lavish delivery-src 1" "$state/.wake-queue" >/dev/null \
    || fail "the captured result was never published to the durable queue"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "a healthy watcher never surfaced a durably captured process-event result: $(cat "$out")"
  grep -F "check:" "$out" >/dev/null \
    || fail "the process-event wake was not reported as an actionable check: $(cat "$out")"
  grep -F "procevent:delivery-src:1" "$out" >/dev/null \
    || fail "the actionable reason did not name the queued result: $(cat "$out")"
  beacon_age=$(FM_STATE_OVERRIDE="$state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_path_age "$2"' _ "$ROOT" "$state/.last-watcher-beat")
  [ "$beacon_age" -lt 60 ] || fail "the surfacing watcher was not a healthy one (beacon age ${beacon_age}s)"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the process-event wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "procevent lavish delivery-src 1" >/dev/null \
    || fail "the process-event result was not queued for the drain that follows the wake"
  pass "a captured process-event result wakes a healthy watcher proactively, with no manual drain"
}

test_procevent_unacknowledged_result_redrains_until_handled() {
  local dir state out replay_out replay_err pid before after sequence generation
  dir=$(make_case procevent-redrain); state="$dir/state"
  out="$dir/watch.out"; replay_out="$dir/replay.out"; replay_err="$dir/replay.err"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "the first proactive wake never happened: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "drain after the first process-event wake failed"

  # An interrupted handler leaves the captured result durable. The successor
  # must re-surface it through recovery, then its drain must print the same row.
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "an unacknowledged process-event result was not re-surfaced on re-arm: $(cat "$out")"
  grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "the successor did not report recovery for the unacknowledged result: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$replay_err" \
    || fail "the successor could not re-drain the unacknowledged process-event result"
  grep "$(printf '\tcheck\t')" "$replay_out" | grep -F 'procevent lavish delivery-src 1' >/dev/null \
    || fail "the successor drain did not re-print the durable process-event row"

  pe_case "$dir" handled delivery-src 1 >/dev/null || fail "could not acknowledge the captured result"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "the replay drain omitted its post-handling acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "completed process-event handling could not acknowledge the replay"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged process-event replay remained durable"

  before=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  if ! wait_live "$pid" 40; then
    fail "a handled process-event result woke the watcher: $(cat "$out")"
  fi
  reap "$pid"
  after=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$after" = "$before" ] || fail "a handled result was announced again ($before -> $after queued records)"
  pass "an unacknowledged process-event result re-drains until handling is acknowledged"
}

test_procevent_marker_keys_are_injective() {
  local dir state out pid marker_count
  dir=$(make_case procevent-marker-identity); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:a.b:1" "check: procevent fixture a.b 1"
  append_wake "$state" check "procevent:a_b:1" "check: procevent fixture a_b 1"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "colliding-looking process-event keys were not surfaced"
  grep -F "procevent:a.b:1" "$out" >/dev/null || fail "the dotted queue key was suppressed"
  grep -F "procevent:a_b:1" "$out" >/dev/null || fail "the underscored queue key was suppressed"
  marker_count=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | awk 'END { print NR + 0 }')
  [ "$marker_count" = 2 ] || fail "distinct queue keys produced $marker_count seen markers"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker identity fixture drain failed"
  pass "complete process-event queue keys map to distinct seen markers"
}

install_marker_mv_fault() {  # <dir>
  local dir=$1
  REAL_MV=$(command -v mv)
  export REAL_MV
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
dest=${!#}
case "$dest" in
  */.seen-procevent-*)
    case "${FM_MARKER_MV_MODE:-}" in
      pause)
        printf '1\n' > "$FM_MARKER_MV_READY"
        while [ ! -e "$FM_MARKER_MV_RELEASE" ]; do sleep 0.02; done
        ;;
      kill-before) kill -KILL "$PPID"; exit 1 ;;
      kill-after) "$REAL_MV" "$@" || exit; kill -KILL "$PPID"; exit 1 ;;
      fail) exit 1 ;;
    esac
    ;;
esac
exec "$REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
}

test_procevent_surface_serializes_with_drain() {
  local dir state out drain_out ready release pid drain_pid
  dir=$(make_case procevent-drain-race); state="$dir/state"; out="$dir/watch.out"
  drain_out="$dir/drain.out"; ready="$dir/marker-ready"; release="$dir/marker-release"
  append_wake "$state" check "procevent:drain-race:1" "check: procevent fixture drain-race 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=pause FM_MARKER_MV_READY="$ready" FM_MARKER_MV_RELEASE="$release" \
    procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_numeric_file "$ready" 100 || fail "the watcher never reached its marker commit boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" &
  drain_pid=$!
  wait_live "$drain_pid" 10 || fail "a concurrent drain split the surfacing transition"
  [ -s "$state/.wake-queue" ] || fail "the concurrent drain consumed the record before marker commit"
  touch "$release"
  wait "$pid" || fail "the paused watcher did not finish surfacing"
  wait "$drain_pid" || fail "the concurrent drain failed after surfacing committed"
  grep -F "procevent:drain-race:1" "$drain_out" >/dev/null \
    || fail "the serialized drain lost the process-event record"
  pass "queue revalidation, proactive output, and marker commit serialize with drain"
}

test_procevent_surface_crash_boundaries() {
  local dir state out fifo pid reader marker exit_status replay_err sequence generation
  dir=$(make_case procevent-output-fail); state="$dir/state"; out="$dir/watch.out"; fifo="$dir/output.fifo"
  append_wake "$state" check "procevent:output-fail:1" "check: procevent fixture output-fail 1"
  mkfifo "$fifo"
  sh -c ': < "$1"' _ "$fifo" & reader=$!
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$fifo" &
  pid=$!
  wait "$reader" || true
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived a failed actionable output write"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "failed output committed a suppression marker"
  [ -s "$state/.wake-queue" ] || fail "failed output consumed the durable queue record"
  procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100 || fail "the record was not replayable after output failure"
  grep -F "procevent:output-fail:1" "$out" >/dev/null || fail "output failure lost proactive replay"

  dir=$(make_case procevent-before-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:before-marker:1" "check: procevent fixture before-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-before procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected pre-marker crash"
  grep -F "procevent:before-marker:1" "$out" >/dev/null || fail "the pre-marker crash happened before output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "a pre-marker crash committed suppression"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 100 || fail "a pre-marker crash was not replayable"

  dir=$(make_case procevent-after-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:after-marker:1" "check: procevent fixture after-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-after procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected post-marker crash"
  grep -F "procevent:after-marker:1" "$out" >/dev/null || fail "the post-marker crash lost actionable output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -n "$marker" ] || fail "the post-marker crash did not reach marker commit"
  : > "$out.replay"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 100 \
    || fail "an unacknowledged delivered record was not re-surfaced on re-arm: $(cat "$out.replay")"
  grep -F 'check: rearm-resurface' "$out.replay" >/dev/null \
    || fail "the successor did not recover the delivered-but-unacknowledged record: $(cat "$out.replay")"
  replay_err="$out.replay.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out.replay.drain" 2> "$replay_err" \
    || fail "post-marker successor drain failed"
  grep "$(printf '\tcheck\t')" "$out.replay.drain" | grep -F 'procevent fixture after-marker 1' >/dev/null \
    || fail "post-marker successor did not re-drain the durable record"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "post-marker replay omitted its post-handling acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "post-marker replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "post-marker acknowledgement left the durable record queued"
  pass "surfacing failures replay until post-handling acknowledgement"
}

test_procevent_marker_failure_exits_and_replays() {
  local dir state out pid marker output_count
  dir=$(make_case procevent-marker-failure); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:marker-failure:1" "check: procevent fixture marker-failure 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=fail procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "marker failure did not end the actionable watcher cycle successfully"
  output_count=$(grep -Fc "procevent:marker-failure:1" "$out" || true)
  [ "$output_count" = 1 ] || fail "marker failure printed the actionable reason $output_count times"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "marker failure committed suppression"
  [ ! -e "$state/.wake-queue.lock" ] && [ ! -L "$state/.wake-queue.lock" ] \
    || fail "marker failure left the queue lock held"
  procevent_watch_bg "$dir" "$out.replay"
  pid=$!
  wait_for_exit "$pid" 100 || fail "marker failure did not leave the durable record replayable"
  grep -F "procevent:marker-failure:1" "$out.replay" >/dev/null \
    || fail "marker failure lost the later proactive replay"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker-failure fixture drain failed"
  pass "marker failure exits through the shared wake owner, releases its lock, and replays later"
}

test_procevent_remote_reply_ensure_armed() {
  # A live remote route with no armed source gets its reply channel repaired by
  # the watcher's own cycle: ensure-armed registers it, reconcile starts the
  # runner, and a pending remote reply is captured, auto-ingested, and handled
  # - all inside the cycle, with no agent turn and no manual handle.
  local dir state out pid remote_home
  dir=$(make_case procevent-remote-arm); state="$dir/state"; out="$dir/watch.out"
  remote_home="$dir/remote"
  mkdir -p "$dir/data" "$remote_home/state" "$remote_home/data"
  printf 'done: watcher re-arm proof\n' > "$remote_home/state/parent-replies.status"
  cat > "$dir/data/secondmates.md" <<EOF
- ios - iOS delivery (host: remote-mac; root: $ROOT; home: $remote_home; scope: iOS work; projects: alpha; added 2026-08-02)
EOF
  printf 'window=fm-remote:w1:p1\nkind=secondmate\nremote_host=remote-mac\nhome=%s\n' "$remote_home" \
    > "$state/ios.meta"
  cat > "$dir/fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    --) shift; break ;;
    *) exit 90 ;;
  esac
done
host=$1; entry=$2
shift 2
[ "$host" = remote-mac ] || exit 91
[ "$entry" = fm-remote-entrypoint.sh ] || exit 92
exec "$FM_FAKE_REMOTE_ENTRYPOINT" "$@"
SH
  chmod +x "$dir/fakebin/fake-ssh"

  assert_absent "$state/procevent/remote-reply-ios.source" \
    "the fixture unexpectedly started with the reply source armed"
  # The harness's FM_ROOT_OVERRIDE tangle root would send adapter resolution
  # to a bare dir, so this watcher runs without it, like pe_case does.
  env -u FM_ROOT_OVERRIDE \
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_SSH_BIN="$dir/fakebin/fake-ssh" \
    FM_FAKE_REMOTE_ENTRYPOINT="$ROOT/bin/fm-remote-entrypoint.sh" \
    FM_REMOTE_JOB_PLATFORM_OVERRIDE=Linux \
    FM_REMOTE_JOB_STATE_ROOT="$dir/remote-jobs" \
    FM_REMOTE_REPLY_WAIT_SECONDS=1 \
    "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 300 \
    || fail "the watcher never surfaced the auto-handled remote reply: $(cat "$out")"
  grep -F "procevent:remote-reply-ios:1" "$out" >/dev/null \
    || fail "the remote reply capture was not announced by the watcher: $(cat "$out")"
  # The reconcile's autohandle runs detached, so the ingest and the durable
  # acknowledgement land just after the cycle returns - wait for them
  # deterministically.
  n=100
  while [ ! -f "$state/procevent-inbox/remote-reply-ios.1.handled" ] && [ "$n" -gt 0 ]; do
    n=$((n - 1)); sleep 0.1
  done
  [ -f "$state/procevent-inbox/remote-reply-ios.1.handled" ] \
    || fail "the captured remote reply was not durably handled"
  grep -F "done: watcher re-arm proof" "$state/ios.status" >/dev/null \
    || fail "the remote reply was never ingested into the parent status: $(cat "$state/ios.status" 2>/dev/null)"
  # The armed registration itself legitimately flaps: a re-armed runner whose
  # wait expires captures an empty terminal delta and retires the source, so
  # `.source` existence at any sampled instant proves nothing. The durable
  # proof of re-arm is the capture and handled marker above.
  pass "a watcher cycle re-arms an unarmed remote reply route and auto-ingests its capture (AC4)"
}

# --- heartbeat: no-change absorbed, backstop surfaces a missed status --------

test_heartbeat_no_change_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case heartbeat-absorb); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  # A truly quiet fleet (no windows, no statuses) with a fast heartbeat cadence.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a no-change heartbeat (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "no-change heartbeat printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "no-change heartbeat enqueued a durable wake record"
  [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 1 ] || fail "heartbeat backoff streak did not advance while absorbing"
  reap "$pid"
  pass "a heartbeat with no captain-relevant change is absorbed and backs off the cadence"
}

test_heartbeat_backstop_surfaces_unsurfaced_status() {
  local dir state fakebin out drain_out sig pid
  dir=$(make_case heartbeat-backstop); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  # A captain-relevant status whose .seen-* signature ALREADY matches (so the
  # per-poll signal scan stays quiet) but which was never surfaced (no
  # .hb-surfaced-* marker). This stands in for a per-wake-path miss; the heartbeat
  # fleet-scan backstop must catch it and wake firstmate.
  printf 'done: PR https://example.test/pr/5\n' > "$state/miss.status"
  sig=$(seen_sig "$state/miss.status"); printf '%s' "$sig" > "$state/.seen-miss_status"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "heartbeat backstop did not surface an unsurfaced captain-relevant status"
  grep -Fx "heartbeat" "$out" >/dev/null || fail "backstop did not exit with a heartbeat wake"
  [ "$(cat "$state/.hb-surfaced-miss" 2>/dev/null || true)" = "done: PR https://example.test/pr/5" ] \
    || fail "backstop did not record the status as surfaced (would re-fire next heartbeat)"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the backstop heartbeat failed"
  grep "$(printf '\theartbeat\t')" "$drain_out" >/dev/null || fail "backstop heartbeat was not queued"
  pass "heartbeat backstop fail-safe surfaces a captain-relevant status the per-wake path missed"
}

# --- beacon stays fresh while absorbing -------------------------------------

test_beacon_stays_fresh_while_absorbing() {
  local dir state fakebin out status_file pid m1 m2 now
  dir=$(make_case beacon-fresh); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: a\n' > "$status_file"
  # Provably working so the working: notes are absorbed (the path that must keep the
  # beacon fresh).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 15 || { reap "$pid"; fail "watcher exited while absorbing the first benign signal"; }
  m1=$(file_mtime "$state/.last-watcher-beat")
  # A second benign signal keeps it absorbing; the beacon must keep advancing.
  printf 'working: b\n' >> "$status_file"
  wait_live "$pid" 20 || { reap "$pid"; fail "watcher exited while absorbing a second benign signal"; }
  m2=$(file_mtime "$state/.last-watcher-beat")
  now=$(date +%s)
  if [ -z "$m1" ] || [ -z "$m2" ]; then
    reap "$pid"
    fail "watcher beacon missing while absorbing"
  fi
  [ "$m2" -ge "$m1" ] || { reap "$pid"; fail "beacon mtime regressed while absorbing"; }
  [ "$(( now - m2 ))" -lt 10 ] || { reap "$pid"; fail "beacon went stale while absorbing (age $(( now - m2 ))s)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "absorbing benign signals enqueued a wake"; }
  reap "$pid"
  pass "the liveness beacon stays fresh while the watcher absorbs benign wakes (fm-guard never false-alarms)"
}

# --- afk coherence: the daemon owns triage; the watcher does not double-triage ---

test_afk_present_reverts_watcher_to_one_shot() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case afk-coherence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: routine note\n' > "$status_file"
  date '+%s' > "$state/.afk"   # away mode: the supervise-daemon owns triage
  # Set a PROVABLY-WORKING verdict: if afk failed to bypass the provably-working
  # check, this no-verb signal would be absorbed (not surfaced). The test asserting
  # a surface therefore also proves afk reverts to one-shot and skips the costly read.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "with .afk present the watcher did not exit one-shot for a benign signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "afk-mode watcher did not surface the signal for the daemon"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the afk-mode signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "afk-mode benign signal was not queued for the daemon to classify"
  pass "with .afk present the watcher reverts to one-shot so the daemon owns triage (no double-triage)"
}

# A paused pane can first appear as a changed hash. In AFK mode that initial path
# must still hand off the plain window identity to the daemon, rather than running
# the normal-mode pause re-surface and decorating the stale identity.
test_afk_paused_changed_pane_hands_off_plain_stale() {
  local dir state fakebin out drain_out capture_file statusf window key sig pid back
  dir=$(make_case afk-paused-changed-pane); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-afk-held"
  printf 'idle, awaiting upstream\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/afk-held.meta"
  statusf="$state/afk-held.status"
  printf 'paused: awaiting the upstream tool release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-afk-held_status"
  date '+%s' > "$state/.afk"
  key=$(printf '%s' "$window" | tr '.:/' '___')

  # Deliberately do not seed .hash-*: this is the changed-pane path that used to
  # call handle_paused_stale before AFK's one-shot daemon handoff.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream tool release' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "AFK paused changed pane did not hand off a stale wake"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "AFK paused stale did not preserve its plain window identity: $(cat "$out")"
  grep -F "awaiting external" "$out" >/dev/null && fail "AFK watcher decorated a stale identity instead of handing it to the daemon"
  [ ! -e "$state/.paused-$key" ] || fail "AFK watcher recorded normal-mode pause tracking instead of handing off"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after AFK paused stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "stale: $window" >/dev/null \
    || fail "AFK paused stale was not queued with the plain window identity"
  pass "AFK changed paused panes hand off plain stale identities for daemon-owned pause triage"
}

# --- completion-boundary probe: idle-with-open-work --------------------------
# The completion-reporting contract (generated by bin/fm-brief.sh) requires a
# terminal or paused status within FM_IDLE_OPEN_WORK_SECS of turn-end while the
# task's board row is in flight. bin/fm-watch.sh enforces it with a
# time-anchored probe that runs BEFORE the pane-hash comparison, so a ticking
# idle pane - whose hash changes every poll and can never enter the stable-hash
# stale path - cannot dodge it. That hash gap is exactly how silent panes
# survived for hours in the field.

# Rewrite <file> with fresh content on a short cadence until killed: the
# ticking-pane fixture. Its hash never repeats, so the stable-hash stale path
# can never engage; any exit below can only come from the probe under test.
tick_pane() {  # <file>
  local f=$1 i=0
  while :; do
    i=$((i + 1))
    printf 'ticking clock %s\n' "$i" > "$f"
    sleep 0.2
  done
}

# write_backlog <data-dir> <in-flight-task|-> [queued-task]: the minimal board
# board_row_in_flight scans - headings plus one checkbox row per task.
write_backlog() {
  local data=$1 inflight=$2 queued=${3:-}
  mkdir -p "$data"
  {
    printf '## In flight\n\n'
    [ "$inflight" = - ] || printf -- '- [ ] %s fixture row\n\n' "$inflight"
    printf '## Queued\n\n'
    [ -z "$queued" ] || printf -- '- [ ] %s fixture row\n\n' "$queued"
    printf '## Done\n'
  } > "$data/backlog.md"
}

idle_probe_marker() {  # <state> <window> <task>
  local state=$1 window=$2 task=$3 key task_key
  key=$(printf '%s' "$window" | tr ':/.' '___')
  task_key=$(printf '%s' "$task" | tr ':/.' '___')
  printf '%s/.idle-open-work-probe-%s-%s' "$state" "$key" "$task_key"
}

test_idle_open_work_ticking_pane_escalates() {
  local dir state data fakebin out drain_out capture_file window statusf pid tickpid sig probe
  dir=$(make_case idle-open-work); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-tick"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=direct-PR\n' "$window" > "$state/tick.meta"
  statusf="$state/tick.status"
  printf 'working: mid-implementation\n' > "$statusf"
  write_backlog "$data" tick
  # The last status is nonterminal and far past the bound, and with no
  # live-generation turn-end marker the spawn record anchors the bound - age it
  # too, then prime .seen-* so the signal scan does not pre-empt the probe.
  set_mtime $(( $(date +%s) - 3600 )) "$statusf"
  set_mtime $(( $(date +%s) - 3600 )) "$state/tick.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-tick_status"
  probe=$(idle_probe_marker "$state" "$window" tick)

  tick_pane "$capture_file" & tickpid=$!
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · idle pane' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_for_exit "$pid" 100; then
    stop_pid "$tickpid"
    fail "a ticking idle pane with an in-flight row and a stale nonterminal status did not escalate"
  fi
  stop_pid "$tickpid"
  grep -F "idle-with-open-work" "$out" >/dev/null \
    || fail "the escalation did not carry the idle-with-open-work reason: $(cat "$out")"
  [ -e "$probe" ] || fail "the firing probe did not record its rate-limit marker"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after idle-with-open-work failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "idle-with-open-work" >/dev/null \
    || fail "idle-with-open-work was not queued as a stale wake"
  pass "a ticking idle pane with in-flight open work escalates as idle-with-open-work"
}

test_idle_open_work_queued_row_is_not_probed() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe
  dir=$(make_case idle-open-queued); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-queued"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=direct-PR\n' "$window" > "$state/queued.meta"
  statusf="$state/queued.status"
  printf 'working: mid-implementation\n' > "$statusf"
  # The row sits under Queued, not In flight: a queued task owes no boundary
  # report, so the probe must not even record its marker.
  write_backlog "$data" - queued
  set_mtime $(( $(date +%s) - 3600 )) "$statusf"
  set_mtime $(( $(date +%s) - 3600 )) "$state/queued.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-queued_status"
  probe=$(idle_probe_marker "$state" "$window" queued)

  tick_pane "$capture_file" & tickpid=$!
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · idle pane' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    stop_pid "$tickpid"
    fail "a queued row was probed as idle-with-open-work (should be inert): $(cat "$out")"
  fi
  stop_pid "$tickpid"; reap "$pid"
  [ ! -s "$out" ] || fail "a queued row printed a wake reason"
  [ ! -e "$probe" ] || fail "the probe marker was written for a row not in flight"
  pass "a pane whose board row is not in flight is never probed"
}

test_idle_open_work_recent_status_is_not_probed() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe
  dir=$(make_case idle-open-recent); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-recent"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=direct-PR\n' "$window" > "$state/recent.meta"
  statusf="$state/recent.status"
  # A working: line that landed seconds ago is inside the bound: the worker is
  # still within its reporting window, so no probe and no marker.
  printf 'working: mid-implementation\n' > "$statusf"
  write_backlog "$data" recent
  set_mtime $(( $(date +%s) - 3600 )) "$state/recent.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-recent_status"
  probe=$(idle_probe_marker "$state" "$window" recent)

  tick_pane "$capture_file" & tickpid=$!
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · idle pane' \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    stop_pid "$tickpid"
    fail "a fresh status inside the bound was probed as idle-with-open-work: $(cat "$out")"
  fi
  stop_pid "$tickpid"; reap "$pid"
  [ ! -e "$probe" ] || fail "the probe marker was written inside the reporting window"
  pass "a status line inside the bound keeps the probe inert"
}

test_idle_open_work_paused_and_terminal_skip_the_probe() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe
  for pair in "held:paused: awaiting the upstream release" "finished:done: PR https://github.com/example/repo/pull/3"; do
    local id=${pair%%:*} lastline=${pair#*:}
    dir=$(make_case "idle-open-$id"); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
    out="$dir/watch.out"; capture_file="$dir/pane.txt"
    window="test:fm-$id"
    printf 'ticking clock 0\n' > "$capture_file"
    printf 'window=%s\nkind=ship\nmode=direct-PR\n' "$window" > "$state/$id.meta"
    statusf="$state/$id.status"
    printf '%s\n' "$lastline" > "$statusf"
    write_backlog "$data" "$id"
    # Even with every time gate past the bound, a declared pause owns its own
    # cadence and a terminal line already discharged the contract - neither is
    # worker silence, so the probe must not fire or mark.
    set_mtime $(( $(date +%s) - 3600 )) "$statusf"
    set_mtime $(( $(date +%s) - 3600 )) "$state/$id.meta"
    sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-${id}_status"
    probe=$(idle_probe_marker "$state" "$window" "$id")

    tick_pane "$capture_file" & tickpid=$!
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_CREW_STATE='state: unknown · source: none · idle pane' \
      FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$WATCH" > "$out" &
    pid=$!
    if ! wait_poll_cycle "$state" "$pid"; then
      stop_pid "$tickpid"
      fail "$id: a pane standing on '$lastline' was escalated as idle-with-open-work"
    fi
    stop_pid "$tickpid"; reap "$pid"
    [ ! -e "$probe" ] || fail "$id: the probe marker was written for a discharged boundary"
    ack_stopped_cycle "$state" || fail "$id: could not acknowledge the intentional watcher stop"
  done
  pass "paused and terminal last status lines both skip the idle-with-open-work probe"
}

test_idle_open_work_provably_working_is_absorbed() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe
  dir=$(make_case idle-open-working); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-pipeline"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=no-mistakes\n' "$window" > "$state/pipeline.meta"
  statusf="$state/pipeline.status"
  printf 'working: handed to no-mistakes\n' > "$statusf"
  write_backlog "$data" pipeline
  set_mtime $(( $(date +%s) - 3600 )) "$statusf"
  set_mtime $(( $(date +%s) - 3600 )) "$state/pipeline.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-pipeline_status"
  probe=$(idle_probe_marker "$state" "$window" pipeline)
  # A running pipeline legitimately sits silent at a completion boundary, so
  # the probe records its marker once and absorbs instead of waking.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  tick_pane "$capture_file" & tickpid=$!
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    stop_pid "$tickpid"; unset FM_FAKE_CREW_STATE
    fail "a provably-working crew was escalated as idle-with-open-work: $(cat "$out")"
  fi
  stop_pid "$tickpid"; reap "$pid"
  [ ! -s "$out" ] || fail "a provably-working crew printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "a provably-working crew enqueued a wake during absorb"
  [ -e "$probe" ] || fail "the absorbing probe did not record its rate-limit marker"
  grep -F "absorbed idle-with-open-work probe" "$state/.watch-triage.log" >/dev/null \
    || fail "the absorb was not logged to the triage log"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional watcher stop"

  # The marker rate-limits the whole probe - including the crew-state read - to
  # once per bound, so a second run inside it absorbs silently with no new
  # triage line.
  : > "$out"; : > "$state/.watch-triage.log"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    unset FM_FAKE_CREW_STATE
    fail "the rate-limited probe re-escalated inside the bound: $(cat "$out")"
  fi
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  [ ! -s "$state/.watch-triage.log" ] || fail "the rate-limited probe re-ran the crew-state read inside the bound"
  pass "a provably-working crew absorbs the probe once, rate-limited to one read per bound"
}

test_idle_open_work_run_step_done_absorbs_repeat_probe() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe
  dir=$(make_case idle-open-runstep-done); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-r1done"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=no-mistakes\n' "$window" > "$state/r1done.meta"
  statusf="$state/r1done.status"
  # R1 shape: crew-state already reports run-step done with the PR awaiting
  # merge, while the status log carries a trailing resolved event after its
  # done line. The probe must absorb on the authoritative run-step state
  # instead of firing on the non-terminal log tail.
  printf 'done: PR https://github.com/insourcedata/superfk-aceh/pull/872 checks green\nresolved [key=nm-01RUN-test]: answered: test exception approved\n' > "$statusf"
  write_backlog "$data" r1done
  set_mtime $(( $(date +%s) - 3600 )) "$statusf"
  set_mtime $(( $(date +%s) - 3600 )) "$state/r1done.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-r1done_status"
  probe=$(idle_probe_marker "$state" "$window" r1done)

  tick_pane "$capture_file" & tickpid=$!
  export FM_FAKE_CREW_STATE='state: done · source: run-step · checks green: PR ready for review (still monitoring for merge/close)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    stop_pid "$tickpid"; unset FM_FAKE_CREW_STATE
    fail "watcher did not survive a poll cycle for a run-step-done pane: $(cat "$out")"
  fi
  stop_pid "$tickpid"; reap "$pid"
  unset FM_FAKE_CREW_STATE
  [ ! -s "$out" ] || fail "a run-step-done pane printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "a run-step-done pane enqueued a wake"
  [ -e "$probe" ] || fail "the absorbing probe did not record its rate-limit marker"
  grep -F "absorbed idle-with-open-work probe (run-step done" "$state/.watch-triage.log" >/dev/null \
    || fail "the run-step-done absorb was not logged to the triage log"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional watcher stop"
  pass "a run-step-done pane absorbs the repeat probe on authoritative crew state"
}

test_idle_open_work_run_step_done_new_decision_still_fires() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe start
  dir=$(make_case idle-open-done-newdecision); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-r1new"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=no-mistakes\n' "$window" > "$state/r1new.meta"
  statusf="$state/r1new.status"
  # Seed only the done prefix as already-seen, then append the new keyed
  # decision as a genuinely new event the signal scan must surface.
  printf 'done: PR https://github.com/insourcedata/superfk-aceh/pull/872 checks green\n' > "$statusf"
  write_backlog "$data" r1new
  set_mtime $(( $(date +%s) - 3600 )) "$statusf"
  set_mtime $(( $(date +%s) - 3600 )) "$state/r1new.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-r1new_status"
  start=$(seen_offset_through_wake_lib "$state" "$statusf")
  FM_STATE_OVERRIDE="$state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_status_seen_commit "$2" "$3" "$4" "$5"' _ "$ROOT" "$state" "$statusf" "$start" "$(status_ident "$statusf")" \
    || fail "could not seed the done prefix as classified"
  printf 'needs-decision [key=nm-01RUN-merge]: ask-user finding merge-1: approve merge strategy\n' >> "$statusf"
  probe=$(idle_probe_marker "$state" "$window" r1new)

  tick_pane "$capture_file" & tickpid=$!
  export FM_FAKE_CREW_STATE='state: done · source: run-step · checks green: PR ready for review (still monitoring for merge/close)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_for_exit "$pid" 100; then
    stop_pid "$tickpid"; unset FM_FAKE_CREW_STATE
    fail "a new needs-decision after run-step done did not wake firstmate: $(cat "$out")"
  fi
  stop_pid "$tickpid"; unset FM_FAKE_CREW_STATE
  grep -F "signal:" "$out" >/dev/null \
    || fail "the new-decision wake did not arrive as a signal wake: $(cat "$out")"
  [ -s "$state/.wake-queue" ] || fail "a new needs-decision after run-step done enqueued no wake"
  pass "a new needs-decision after run-step done still wakes firstmate"
}

test_idle_open_work_run_step_done_resumed_working_still_fires() {
  local dir state data fakebin out capture_file window statusf pid tickpid sig probe
  dir=$(make_case idle-open-done-resumed); state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-r1resume"
  printf 'ticking clock 0\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nmode=no-mistakes\n' "$window" > "$state/r1resume.meta"
  statusf="$state/r1resume.status"
  # The worker resumed after done: the pipeline is validating again, so the
  # run-step-done absorb must not apply. A working tail past the bound with
  # an unknown crew verdict still fires the probe (existing contract).
  printf 'done: PR https://github.com/insourcedata/superfk-aceh/pull/872 checks green\nworking: addressing review feedback, re-validating\n' > "$statusf"
  write_backlog "$data" r1resume
  set_mtime $(( $(date +%s) - 3600 )) "$statusf"
  set_mtime $(( $(date +%s) - 3600 )) "$state/r1resume.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-r1resume_status"
  probe=$(idle_probe_marker "$state" "$window" r1resume)

  tick_pane "$capture_file" & tickpid=$!
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  if ! wait_for_exit "$pid" 100; then
    stop_pid "$tickpid"; unset FM_FAKE_CREW_STATE
    fail "resumed working tail past the bound did not fire the probe: $(cat "$out")"
  fi
  stop_pid "$tickpid"; unset FM_FAKE_CREW_STATE
  grep -F "idle-with-open-work" "$out" >/dev/null \
    || fail "the resumed-work escalation did not carry the idle-with-open-work reason: $(cat "$out")"
  pass "resumed work after done still fires the probe"
}

# --- remote beacon probes: inconclusive evidence is not stale evidence -------

# Shared fixture for the remote beacon-probe cases: a registered remote second
# mate route, an idle pane, and a fake fm-on.sh whose behaviour follows
# FM_FAKE_REMOTE_MODE (fresh, stale, once, or hang) while recording every probe
# in <dir>/probe-calls.
remote_probe_case() {  # <case-name>
  local name=$1 dir state fakebin window sig
  dir=$(make_case "$name")
  state="$dir/state"; fakebin="$dir/fakebin"
  window="remote:ios"
  printf 'window=%s\nkind=secondmate\nremote_host=remote-mac\nhome=/remote/home\n' "$window" > "$state/remote.meta"
  printf 'working: supervising remote crew\n' > "$state/remote.status"
  sig=$(seen_sig "$state/remote.status")
  printf '%s' "$sig" > "$state/.seen-remote_status"
  cat > "$fakebin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
set -u
n=0
if [ -f "$FM_FAKE_PROBE_COUNTER" ]; then IFS= read -r n < "$FM_FAKE_PROBE_COUNTER"; fi
n=$((n + 1))
printf '%s\n' "$n" > "$FM_FAKE_PROBE_COUNTER"
case "$FM_FAKE_REMOTE_MODE" in
  once) [ "$n" -eq 1 ] && sleep 30; printf '0\n' ;;
  hang) sleep 30 ;;
  noise) printf 'not-a-beacon-age\n' ;;
  stale) printf '500\n' ;;
  fresh) printf '0\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/fm-on.sh"
  printf '%s\n' "$dir"
}

# Starts the watcher as a direct child and records it in PROBE_WATCH_PID, so a
# test can wait on its real exit status instead of an orphaned command-
# substitution child.
run_remote_probe_watch() {  # <dir> <out> [env assignments...]
  local dir=$1 out=$2
  shift 2
  env PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="remote:ios" \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_ON_BIN="$dir/fakebin/fm-on.sh" FM_FAKE_PROBE_COUNTER="$dir/probe-calls" \
    FM_WATCH_REMOTE_TIMEOUT=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" &
  PROBE_WATCH_PID=$!
}

test_remote_inconclusive_probe_is_absorbed_then_fresh() {
  local dir state out pid i key h probes
  dir=$(remote_probe_case remote-inconclusive-absorbed)
  state="$dir/state"; out="$dir/watch.out"
  key=$(printf '%s' 'remote:ios' | tr '.:/' '___')
  # Prime the pane tracker the way a long-running watcher holds it after one
  # earlier stable sighting: a timeout must not be enough to reach the stale
  # verdict. The probe then answers a fresh age, so no part of this sequence is
  # stale evidence and the episode ends conclusively.
  h=$(hash_text "secondmate watcher beacon missing or stale: remote:ios")
  printf '%s' "$h" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE=once
  pid=$PROBE_WATCH_PID
  for i in 1 2 3; do
    wait_poll_cycle "$state" "$pid" 300 \
      || { reap "$pid"; fail "watcher stopped after one inconclusive remote probe: $(cat "$out")"; }
  done
  kill -0 "$pid" 2>/dev/null \
    || { reap "$pid"; fail "one inconclusive remote probe raised a stale wake: $(cat "$out")"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "one inconclusive remote probe printed a wake reason: $(cat "$out")"; }
  [ ! -e "$state/.stale-$key" ] \
    || { reap "$pid"; fail "one inconclusive remote probe recorded a stale verdict"; }
  [ ! -e "$state/.remote-unreachable-since-remote" ] \
    || { reap "$pid"; fail "a later fresh age did not end the unreachable episode"; }
  probes=$(cat "$dir/probe-calls" 2>/dev/null || echo 0)
  [ "$probes" -ge 2 ] \
    || { reap "$pid"; fail "the remote probe was not retried after its deadline"; }
  reap "$pid"
  pass "an inconclusive remote probe is absorbed and a later fresh age ends its episode"
}

test_remote_inconclusive_probes_never_raise_a_verdict() {
  local mode dir state out pid i key
  for mode in hang unreachable noise; do
    dir=$(remote_probe_case "remote-inconclusive-$mode")
    state="$dir/state"; out="$dir/watch.out"
    key=$(printf '%s' 'remote:ios' | tr '.:/' '___')
    # A leftover counter from the retired consecutive-probe rule is inert.
    printf '99\n' > "$state/.remote-inconclusive-$key"
    run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE="$mode" \
      FM_REMOTE_UNREACHABLE_ALERT_SECS=3600
    pid=$PROBE_WATCH_PID
    for i in 1 2 3 4; do
      wait_poll_cycle "$state" "$pid" 300 \
        || { reap "$pid"; fail "$mode inconclusive probe stopped the watcher: $(cat "$out")"; }
    done
    [ ! -s "$out" ] || { reap "$pid"; fail "$mode inconclusive probe printed a wake: $(cat "$out")"; }
    [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$mode inconclusive probe queued a wake"; }
    [ ! -e "$state/.stale-$key" ] \
      || { reap "$pid"; fail "$mode inconclusive probe recorded a stale verdict"; }
    [ ! -e "$state/.stale-since-$key" ] \
      || { reap "$pid"; fail "$mode inconclusive probe started the wedge timer"; }
    [ ! -e "$state/.wedge-escalations-$key" ] \
      || { reap "$pid"; fail "$mode inconclusive probe started a wedge count"; }
    [ -s "$state/.remote-unreachable-since-remote" ] \
      || { reap "$pid"; fail "$mode inconclusive probe did not start the route's unreachable episode"; }
    reap "$pid"
  done
  pass "timeout, unreachable, and non-numeric remote probes never raise a stale or wedge verdict"
}

test_remote_unreachable_alert_claim_is_atomic() {
  local dir state n pid
  local -a pids=()
  dir=$(make_case remote-alert-claim)
  state="$dir/state"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-remote-liveness-lib.sh"
  FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 100 >/dev/null
  for n in {1..24}; do
    (
      if FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 102 >/dev/null; then
        printf 'winner\n' >> "$dir/winners"
      fi
    ) &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid"; done
  [ "$(wc -l < "$dir/winners")" -eq 1 ] \
    || fail "concurrent alert claims produced multiple winners"
  fm_remote_unreachable_end "$state" ios.mac
  FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 200 >/dev/null
  FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 202 >/dev/null \
    || fail "a conclusive reset did not allow a new alert claim"
  pass "concurrent callers claim one alert per episode"
}

test_remote_unreachable_route_names_are_independent() {
  local dir state task reset_task rc
  dir=$(make_case remote-route-names)
  state="$dir/state"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-remote-liveness-lib.sh"
  for task in foo.lock since-foo alerted-foo; do
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" "$task" 100 >/dev/null
    rc=$?
    [ "$rc" -eq 1 ] || fail "$task could not start an independent episode: $rc"
  done
  for task in foo.lock since-foo alerted-foo; do
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" "$task" 102 >/dev/null \
      || fail "$task could not claim its independent alert"
  done
  for reset_task in foo.lock since-foo alerted-foo; do
    fm_remote_unreachable_end "$state" "$reset_task" || fail "$reset_task could not reset"
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" "$reset_task" 200 >/dev/null
    rc=$?
    [ "$rc" -eq 1 ] || fail "$reset_task did not begin a new episode after reset: $rc"
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" "$reset_task" 202 >/dev/null \
      || fail "$reset_task could not alert after reset"
    for task in foo.lock since-foo alerted-foo; do
      FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" "$task" 203 >/dev/null
      rc=$?
      [ "$rc" -eq 1 ] || fail "resetting $reset_task disturbed $task's claimed alert: $rc"
    done
  done
  pass "valid route names claim and reset episodes independently"
}

test_remote_unreachable_reset_serializes_with_claim() {
  local dir state claimant resetter n
  dir=$(make_case remote-reset-claim)
  state="$dir/state"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-remote-liveness-lib.sh"
  FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 100 >/dev/null
  (
    # shellcheck disable=SC2329 # Called by fm_remote_unreachable_tick for its clock.
    date() {
      : > "$dir/clock-requested"
      for _ in {1..200}; do
        if [ -e "$dir/release-clock" ]; then printf '102\n'; return; fi
        sleep 0.05
      done
      return 1
    }
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac >/dev/null
  ) &
  claimant=$!
  for n in {1..100}; do
    [ ! -e "$dir/clock-requested" ] || break
    sleep 0.05
  done
  [ -e "$dir/clock-requested" ] || fail "claim did not reach the clock boundary"
  (
    : > "$dir/reset-started"
    fm_remote_unreachable_end "$state" ios.mac || exit 1
    : > "$dir/reset-completed"
  ) &
  resetter=$!
  for n in {1..100}; do
    [ ! -e "$dir/reset-started" ] || break
    sleep 0.05
  done
  sleep 0.2
  if [ -e "$dir/reset-completed" ]; then
    : > "$dir/release-clock"
    wait "$claimant"
    fail "reset overtook an in-flight alert claim"
  fi
  : > "$dir/release-clock"
  wait "$claimant" || fail "the due episode did not claim its alert"
  wait "$resetter" || fail "the conclusive reset failed"
  [ ! -e "$state/.remote-unreachable-alerted-ios.mac" ] \
    || fail "the ended episode left an orphaned alert claim"
  FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 200 >/dev/null
  FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 202 >/dev/null \
    || fail "an interleaved reset suppressed the next episode's alert"
  if FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_tick "$state" ios.mac 203 >/dev/null; then
    fail "the new episode alerted more than once"
  fi
  pass "a reset serializes with a due claim and the next episode alerts once"
}

test_remote_unreachable_window_validation() {
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-remote-liveness-lib.sh"
  [ "$(FM_REMOTE_UNREACHABLE_ALERT_SECS=1 fm_remote_unreachable_alert_secs)" = 1 ] \
    || fail "a positive unreachable window was not honored"
  [ "$(FM_REMOTE_UNREACHABLE_ALERT_SECS=0 fm_remote_unreachable_alert_secs)" = 1800 ] \
    || fail "a zero unreachable window did not fall back to 1800"
  local zero
  for zero in 00 000000000; do
    [ "$(FM_REMOTE_UNREACHABLE_ALERT_SECS=$zero fm_remote_unreachable_alert_secs)" = 1800 ] \
      || fail "an all-zero unreachable window did not fall back to 1800"
  done
  [ "$(FM_REMOTE_UNREACHABLE_ALERT_SECS=soon fm_remote_unreachable_alert_secs)" = 1800 ] \
    || fail "a non-numeric unreachable window did not fall back to 1800"
  [ "$(FM_REMOTE_UNREACHABLE_ALERT_SECS=9999999999 fm_remote_unreachable_alert_secs)" = 1800 ] \
    || fail "an oversized unreachable window did not fall back to 1800"
  pass "the sustained-unreachable window accepts positive integers and falls back on invalid values"
}

test_remote_conclusive_stale_age_escalates() {
  local dir state out pid
  # A conclusive stale beacon age is its own evidence and still escalates.
  dir=$(remote_probe_case remote-conclusive-stale)
  state="$dir/state"; out="$dir/watch.out"
  run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE=stale
  pid=$PROBE_WATCH_PID
  wait_for_exit "$pid" 90 || { reap "$pid"; fail "a conclusive stale beacon age did not escalate: $(cat "$out")"; }
  grep -F "stale: remote:ios" "$out" >/dev/null \
    || fail "a conclusive stale beacon age omitted the stale wake"
  [ ! -e "$state/.remote-unreachable-since-remote" ] \
    || fail "a conclusive stale answer created an unreachable episode"
  pass "a conclusive stale beacon age still raises the unchanged stale wake"
}

test_remote_unreachable_episode_alerts_once() {
  local dir state out pid rows i
  dir=$(remote_probe_case remote-unreachable-episode)
  state="$dir/state"; out="$dir/watch.out"

  # The episode reaches its window and raises one unreachable wake.
  run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE=hang \
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1
  pid=$PROBE_WATCH_PID
  wait_for_exit "$pid" 120 \
    || { reap "$pid"; fail "a sustained-unreachable route never alerted: $(cat "$out")"; }
  grep -F "unreachable" "$out" >/dev/null \
    || fail "the sustained-unreachable wake omitted its unreachable wording: $(cat "$out")"
  if grep -E 'stale:|possible wedge' "$out" >/dev/null; then
    fail "the sustained-unreachable wake read as a stale or wedge verdict: $(cat "$out")"
  fi
  [ -e "$state/.remote-unreachable-alerted-remote" ] \
    || fail "the one unreachable alert was not recorded for the episode"
  rows=$(wc -l < "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$rows" -eq 1 ] || fail "the episode raised $rows wake rows instead of one"
  ack_stopped_cycle "$state" || fail "could not acknowledge the unreachable alert"

  # Restarting inside the alerted episode must not repeat it.
  : > "$out"
  run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE=hang \
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1
  pid=$PROBE_WATCH_PID
  for i in 1 2 3; do
    wait_poll_cycle "$state" "$pid" 300 \
      || { reap "$pid"; fail "the watcher stopped while an alerted episode continued: $(cat "$out")"; }
  done
  [ ! -s "$out" ] || { reap "$pid"; fail "a repeated unreachable wake escaped the episode guard: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the continued episode queued another wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the continued-episode stop"

  # A conclusive fresh answer ends the episode.
  run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE=fresh \
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1
  pid=$PROBE_WATCH_PID
  for i in 1 2; do
    wait_poll_cycle "$state" "$pid" 300 \
      || { reap "$pid"; fail "the watcher stopped on a conclusive fresh answer: $(cat "$out")"; }
  done
  [ ! -e "$state/.remote-unreachable-since-remote" ] \
    || { reap "$pid"; fail "a conclusive probe did not end the unreachable episode"; }
  [ ! -e "$state/.remote-unreachable-alerted-remote" ] \
    || { reap "$pid"; fail "a conclusive probe retained the episode's alert marker"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the conclusive fresh-answer stop"

  # A later episode may alert again.
  : > "$out"
  run_remote_probe_watch "$dir" "$out" FM_FAKE_REMOTE_MODE=hang \
    FM_REMOTE_UNREACHABLE_ALERT_SECS=1
  pid=$PROBE_WATCH_PID
  wait_for_exit "$pid" 120 \
    || { reap "$pid"; fail "a new unreachable episode after a conclusive probe never alerted: $(cat "$out")"; }
  grep -F "unreachable" "$out" >/dev/null \
    || fail "the new unreachable episode omitted its unreachable wake"
  pass "one sustained-unreachable episode raises exactly one unreachable wake and a conclusive probe ends it"
}

# --- upstream kunchenguid/firstmate#2877: bounded pane-churn turn-end absorb ---
# A harness whose semantic busy state has no verified source (codex) can never
# report working, so the authoritative proof is unreachable and every worker turn
# boundary woke firstmate. Pane content that changed since the previous poll is
# harness-independent evidence the crew is still executing - the same liveness
# input the stale backbone already trusts - so a bare turn-end from a churning
# pane is benign. It is opt-in because that evidence infers execution from bytes.
test_turn_ended_churning_pane_absorbed() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case turn-ended-churning); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexer"
  : > "$state/codexer.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexer.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  # The previous poll recorded DIFFERENT pane content, so this poll is churn.
  printf '%s' "$(hash_text 'reading the brief')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a bare turn-end from a churning pane was not absorbed: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed churning-pane turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "an absorbed churning-pane turn-end enqueued a durable wake record"
  [ -s "$state/.churn-since-$key" ] \
    || { reap "$pid"; fail "an absorbed churning-pane turn-end did not open a bounded deferral window"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end from a pane that churned since the previous poll is absorbed"
}

test_turn_ended_per_generation_marker_churn_absorbed() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case turn-ended-churning-pergen); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexpergen"
  : > "$state/codexpergen.turn-ended.s1794017"
  printf 'window=%s\nkind=ship\nharness=codex\nspawn_gen=s1794017\n' "$window" > "$state/codexpergen.meta"
  printf 'apply_patch: writing tests/fm-watch-triage.test.sh' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'running the suite')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a live per-generation turn-end was not absorbed on churn: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed per-generation turn-end printed a wake reason: $(cat "$out")"
  [ -s "$state/.churn-since-$key" ] \
    || { reap "$pid"; fail "a per-generation churn absorb opened no deferral window"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "the pane-churn proof reaches the per-generation turn-end markers production writes"
}

# Stock-bash regression: when every churned key already holds a fresh
# .churn-since-* marker (a second churning turn-end inside an already-open
# deferral window), the marker-creation loop expands an empty missing_keys and
# the cleanup expands an empty created_keys. Under `set -u`, bash 3.2 aborts the
# whole watcher on an empty "${arr[@]}" where newer bash no-ops, so the absorb
# must land without re-marking the window. The macos-stock-bash CI lane runs
# this case under real /bin/bash 3.2 via FM_TEST_ONLY.
test_turn_ended_churn_existing_marker_absorbed() {
  local dir state fakebin out capture_file window key marker_since pid
  dir=$(make_case turn-ended-churn-marked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexmarked"
  : > "$state/codexmarked.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexmarked.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'reading the brief')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  # The deferral window is already open from an earlier churning turn-end, so
  # this absorb finds every churned key marked and creates no marker.
  marker_since=$(date +%s)
  printf '%s\n' "$marker_since" > "$state/.churn-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a churning turn-end inside an open deferral window was not absorbed: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed marked-churn turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "an absorbed marked-churn turn-end enqueued a durable wake record"
  [ "$(cat "$state/.churn-since-$key" 2>/dev/null || true)" = "$marker_since" ] \
    || { reap "$pid"; fail "an already-marked churn re-opened or lost the existing deferral window"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a churning turn-end inside an already-open deferral window is absorbed without re-marking"
}

test_turn_ended_still_pane_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-still); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexstopped"
  : > "$state/codexstopped.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexstopped.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'apply_patch: writing bin/thing.sh')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a bare turn-end from an unchanged pane"
  grep -F "signal: $state/codexstopped.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced still-pane turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the still-pane turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/codexstopped.turn-ended" >/dev/null \
    || fail "surfaced still-pane turn-end was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end from a pane unchanged since the previous poll still surfaces"
}

test_turn_ended_churn_absorb_off_by_default() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-churn-default-off); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexdefault"
  : > "$state/codexdefault.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexdefault.meta"
  printf 'apply_patch: writing bin/thing.sh' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'reading the brief')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a churning turn-end without the opt-in flag"
  grep -F "signal: $state/codexdefault.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced default-off churning turn-end: $(cat "$out") | triage: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  [ ! -e "$state/.churn-since-$key" ] || fail "the default-off path opened a bounded deferral window"
  unset FM_FAKE_CREW_STATE
  pass "pane-churn turn-end absorb is off until a home opts in"
}

test_turn_ended_churn_absorb_bounded() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-churn-bounded); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexclock"
  : > "$state/codexclock.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexclock.meta"
  printf 'a background renderer that never stops' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'the previous frame')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  printf '%s' "$(( $(date +%s) - 600 ))" > "$state/.churn-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_TURNEND_CHURN_ABSORB_SECS=60 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "a perpetually churning pane deferred its turn-end past the absorb bound"
  grep -F "signal: $state/codexclock.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the turn-end surfaced by the exhausted absorb bound"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "an exhausted deferral window was not restarted after surfacing"
  unset FM_FAKE_CREW_STATE
  pass "a perpetually churning pane surfaces once its bounded deferral window is spent"
}

test_turn_ended_malformed_prior_hash_surfaced() {
  local dir state fakebin out drain_out capture_file window key pid
  dir=$(make_case turn-ended-malformed-hash); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexmalformed"
  : > "$state/codexmalformed.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexmalformed.meta"
  printf 'stopped after rendering this' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'x' > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a turn-end backed by a malformed prior hash"
  grep -F "signal: $state/codexmalformed.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced malformed-hash turn-end"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end backed by a malformed prior hash surfaces"
}

test_turn_ended_missing_prior_hash_surfaced() {
  local dir state fakebin out capture_file window pid
  dir=$(make_case turn-ended-missing-hash); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexmissing"
  : > "$state/codexmissing.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexmissing.meta"
  printf 'rendered before any prior poll' > "$capture_file"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a turn-end with no prior hash to compare"
  grep -F "signal: $state/codexmissing.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced missing-hash turn-end"
  unset FM_FAKE_CREW_STATE
  pass "a bare turn-end with no prior hash to compare surfaces"
}

test_status_and_turn_end_batch_never_uses_churn_evidence() {
  local dir state fakebin out capture_file first_window second_window second_key pid
  dir=$(make_case status-and-turn-ended-churn); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  first_window="test:fm-firststatus"; second_window="test:fm-secondturn"
  printf 'working: authoritative task still running\n' > "$state/firststatus.status"
  : > "$state/secondturn.turn-ended"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$first_window" > "$state/firststatus.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$second_window" > "$state/secondturn.meta"
  printf 'second task rendered after the prior poll' > "$capture_file"
  second_key=$(printf '%s' "$second_window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'second task previous render')" > "$state/.hash-$second_key"
  printf '0\n' > "$state/.count-$second_key"
  export FM_FAKE_CREW_STATE_firststatus='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_secondturn='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(printf 'fm-firststatus\nfm-secondturn')" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a status-and-turn-end batch on churn evidence"
  grep -F "$state/firststatus.status" "$out" >/dev/null \
    || fail "watcher did not print the status file from the surfaced mixed batch"
  grep -F "$state/secondturn.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the turn-end from the surfaced mixed batch"
  [ ! -e "$state/.churn-since-$second_key" ] \
    || fail "a status-bearing batch opened a pane-churn deadline"
  unset FM_FAKE_CREW_STATE_firststatus FM_FAKE_CREW_STATE_secondturn
  pass "a status-bearing batch never falls through to pane-churn evidence"
}

test_secondmate_turn_ended_churning_pane_surfaced() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case secondmate-turn-ended-churning); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-mate-churning"
  : > "$state/mate.turn-ended"
  printf 'window=%s\nkind=secondmate\nharness=pi\n' "$window" > "$state/mate.meta"
  printf 'working on the next routed item' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'waiting for work')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a churning secondmate turn-end"
  grep -F "signal: $state/mate.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced churning secondmate turn-end"
  [ ! -e "$state/.churn-since-$key" ] \
    || fail "a secondmate turn-end opened a deferral window that cannot re-surface"
  unset FM_FAKE_CREW_STATE
  pass "a churning secondmate turn-end surfaces without a stale resurface path"
}

test_turn_ended_colliding_window_key_surfaced() {
  local dir state fakebin out capture_file window colliding key pid
  dir=$(make_case turn-ended-colliding-key); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-a.b"; colliding="test:fm-a_b"
  : > "$state/a.b.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/a.b.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$colliding" > "$state/a_b.meta"
  printf 'rendered after the prior poll' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'the other window pane')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end with an ambiguous pane marker"
  grep -F "signal: $state/a.b.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the surfaced ambiguous-marker turn-end"
  [ ! -e "$state/.churn-since-$key" ] || fail "an ambiguous marker key opened a deferral window"
  unset FM_FAKE_CREW_STATE
  pass "a turn-end whose marker key matches another recorded endpoint surfaces"
}

test_turn_ended_churn_timer_write_failure_surfaced() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case turn-ended-churn-timer-write-failure); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codextimer"
  : > "$state/codextimer.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codextimer.meta"
  printf 'rendered after the previous poll' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  mkdir "$state/.churn-since-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher absorbed a churning turn-end without recording its deadline"
  grep -F "signal: $state/codextimer.turn-ended" "$out" >/dev/null \
    || fail "watcher did not print the turn-end whose churn deadline could not be recorded"
  unset FM_FAKE_CREW_STATE
  pass "an unrecordable pane-churn deadline surfaces the turn-end"
}

test_turn_ended_invalid_churn_bound_surfaced() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case turn-ended-invalid-churn-bound); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-codexbound"
  : > "$state/codexbound.turn-ended"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$window" > "$state/codexbound.meta"
  printf 'rendered after the previous poll' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'the previous render')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_TURNEND_CHURN_ABSORB_SECS=bogus \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  wait_for_exit "$pid" 100 || fail "watcher did not surface a turn-end with an invalid churn bound"
  grep -F "signal: $state/codexbound.turn-ended" "$out" >/dev/null \
    || fail "watcher terminated before printing the invalid-bound turn-end"
  [ ! -e "$state/.churn-since-$key" ] || fail "an invalid churn bound opened a deferral window"
  unset FM_FAKE_CREW_STATE
  pass "an invalid pane-churn bound surfaces the turn-end"
}

test_turn_ended_mixed_positive_evidence_batch_absorbed() {
  local dir state fakebin out capture_file first_window second_window first_key second_key pid
  dir=$(make_case turn-ended-mixed-evidence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  first_window="test:fm-first"; second_window="test:fm-second"
  : > "$state/first.turn-ended"; : > "$state/second.turn-ended"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$first_window" > "$state/first.meta"
  printf 'window=%s\nkind=ship\nharness=codex\n' "$second_window" > "$state/second.meta"
  printf 'second task rendered after the prior poll' > "$capture_file"
  first_key=$(printf '%s' "$first_window" | tr ':/.' '___')
  second_key=$(printf '%s' "$second_window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'first task static pane')" > "$state/.hash-$first_key"
  printf '%s' "$(hash_text 'second task previous render')" > "$state/.hash-$second_key"
  printf '0\n' > "$state/.count-$first_key"; printf '0\n' > "$state/.count-$second_key"
  export FM_FAKE_CREW_STATE_first='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_second='state: unknown · source: pane · harness state unavailable (unknown codex-unverified)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOWS="$(printf 'fm-first\nfm-second')" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_FAKE_TMUX_FORBIDDEN_TARGET="$first_window" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_absorbed "$state" "$pid" "absorbed benign signal:" \
    || { reap "$pid"; fail "a mixed authoritative-and-churn batch was not absorbed: $(cat "$out")"; }
  [ ! -s "$out" ] || fail "an absorbed mixed-evidence batch printed a wake reason: $(cat "$out")"
  [ ! -e "$state/.churn-since-$first_key" ] \
    || fail "an authoritatively working task opened a pane-churn deadline"
  [ -s "$state/.churn-since-$second_key" ] \
    || fail "the churn-proven task did not open its bounded deferral window"
  reap "$pid"
  unset FM_FAKE_CREW_STATE_first FM_FAKE_CREW_STATE_second
  pass "per-task evidence composes inside one batch and only churn-proven tasks open a deadline"
}

# --- upstream kunchenguid/firstmate#4974: parked-gate wedge deferral ----------
# A lane whose validation run is parked at a gate waiting on a human is correctly
# quiet, but nothing in its status line says so: the evidence is the pipeline's
# own gate state. The wedge timer would otherwise climb the ladder for the whole
# wait. The evidence is opt-in (`config/wedge-defer-parked-gate`) and needs BOTH
# the gate's `action`-column verdict (fm-crew-state) and an open `needs-decision`
# for that run; an answered gate, a crewmate-owed gate, an unrelated open key, or
# a runless verdict all keep the unchanged ladder.
parked_gate_fixture() {  # <name> <status-log> [wedge-timer-age]
  local name=$1 log=$2 timer=${3-} dir state statusf window key text
  dir=$(make_case "$name"); state="$dir/state"; window="test:fm-wedge"
  printf 'waiting at the gate' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=g1\n' "$window" > "$state/wedge.meta"
  printf '%s\n' "$log" > "$state/wedge.status"
  printf '%s' "$(seen_sig "$state/wedge.status")" > "$state/.seen-wedge_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'waiting at the gate')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$(hash_text 'waiting at the gate')" > "$state/.stale-$key"
  [ -z "$timer" ] || printf '%s\n' "$(( $(date +%s) - timer ))" > "$state/.stale-since-$key"
  mkdir -p "$dir/config"
  printf '%s\n' "$dir"
}

parked_gate_round() {  # <case-dir> <crew-state-verdict> <exit|absorb>
  local dir=$1 verdict=$2 mode=$3 state="$1/state" fakebin="$1/fakebin" pid cycles=0
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-wedge FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_CONFIG_OVERRIDE="$dir/config" FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE="$verdict" \
    FM_PAUSE_RESURFACE_SECS="${FM_TEST_PAUSE_RESURFACE:-999}" FM_STALE_ESCALATE_SECS=1 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" >> "$dir/watch.out" &
  pid=$!
  if [ "$mode" = exit ]; then
    wait_for_exit "$pid" 100 || { reap "$pid"; return 1; }
    return 0
  fi
  while [ "$cycles" -lt 3 ]; do
    wait_poll_cycle "$state" "$pid" 300 || { reap "$pid"; return 1; }
    cycles=$((cycles + 1))
  done
  reap "$pid"
  return 0
}

test_wedge_threshold_defers_to_a_parked_gate_awaiting_a_human() {
  local dir state key n human crewmate unrelated runless
  human='state: parked · source: run-step · parked at awaiting_approval: 2 finding(s) · ask-user: authority decision · run: 01RUNGATE'
  # The gate name is free text carried out of the run payload: a consumer that
  # searched the verdict for the marker words instead of comparing a whole
  # component would read this crewmate-owed gate as human-owed.
  crewmate='state: parked · source: run-step · parked at fix_review (ask-user: authority decision follow-up): 2 finding(s) · run: 01RUNGATE'
  runless='state: parked · source: run-step · parked at awaiting_approval: 2 finding(s) · ask-user: authority decision'
  # The crew escalated the gate's question and nobody has answered it yet, so the
  # fold still holds one open needs-decision; the trailing working: note keeps
  # the LAST line non-captain-relevant, which is the plain wedge-timer route.
  local escalated='needs-decision [key=nm-01RUNGATE-review]: the gate raised an authority question
working: still parked at that gate'
  local unrelated='needs-decision [key=earlier-question]: which changelog section fits
working: still parked at that gate'
  local answered='needs-decision [key=nm-01RUNGATE-review]: the gate raised an authority question
resolved [key=nm-01RUNGATE-review]: firstmate chose the second fix'
  key=$(printf '%s' 'test:fm-wedge' | tr ':/.' '___')

  # Armed, human-owed, decision still open: the first threshold delivers one
  # recheck that names firstmate and the action, never a suspected wedge.
  dir=$(parked_gate_fixture parked-gate-human "$escalated")
  : > "$dir/config/wedge-defer-parked-gate"
  state="$dir/state"
  parked_gate_round "$dir" "$human" exit || fail "a gate awaiting a human was never rechecked: $(cat "$dir/watch.out")"
  grep -F 'verified wait at a parked gate' "$dir/watch.out" >/dev/null \
    || fail "the parked-gate recheck did not name its evidence: $(cat "$dir/watch.out")"
  grep -F "awaiting firstmate's ask-user decision" "$dir/watch.out" >/dev/null \
    || fail "the parked-gate recheck did not name firstmate as the one the wait is on: $(cat "$dir/watch.out")"
  grep -F "decide the gate's ask-user finding and relay the decision to the crewmate" "$dir/watch.out" >/dev/null \
    || fail "the parked-gate recheck did not name the action that clears the lane: $(cat "$dir/watch.out")"
  grep -F 'awaiting the captain' "$dir/watch.out" >/dev/null \
    && fail "the parked-gate recheck named the captain for a decision firstmate owns"
  grep -F 'possible wedge' "$dir/watch.out" >/dev/null \
    && fail "a gate awaiting a human was reported as a possible wedge"
  grep -E ', waiting [0-9]+s' "$dir/watch.out" >/dev/null \
    && fail "the parked-gate recheck published a wait age it has no record for"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a deferred gate counted a wedge escalation"
  ack_stopped_cycle "$state" || fail "could not acknowledge the parked-gate recheck"

  # Inside the recheck cadence the lane is absorbed whole: no new wake, no
  # escalation count, and the throttle holds.
  printf '%s\n' "$(( $(date +%s) - 500 ))" > "$state/.stale-since-$key"
  FM_TEST_PAUSE_RESURFACE=240 parked_gate_round "$dir" "$human" absorb \
    || fail "a gate awaiting a human wedge-escalated inside its recheck cadence: $(cat "$dir/watch.out")"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a rechecked gate counted a wedge escalation"
  ack_stopped_cycle "$state" || fail "could not acknowledge the absorbed recheck round"

  # The other direction: a gate the CREWMATE owes keeps the unchanged ladder,
  # reason, and demand-deep-inspection wording.
  dir=$(parked_gate_fixture parked-gate-crewmate "$escalated")
  : > "$dir/config/wedge-defer-parked-gate"
  state="$dir/state"
  n=1
  while [ "$n" -le 3 ]; do
    parked_gate_round "$dir" "$crewmate" exit || fail "a crewmate-owed gate stopped escalating at threshold $n"
    grep -F "possible wedge, escalation $n" "$dir/watch.out" >/dev/null \
      || fail "a crewmate-owed gate did not reach escalation $n: $(cat "$dir/watch.out")"
    ack_stopped_cycle "$state" || fail "could not acknowledge crewmate-gate escalation $n"
    n=$((n + 1))
  done
  grep -F 'demand-deep-inspection: same pane has wedge-escalated 3 times in a row' "$dir/watch.out" >/dev/null \
    || fail "a crewmate-owed gate lost the demand-deep-inspection wording"
  grep -F 'verified wait at a parked gate' "$dir/watch.out" >/dev/null \
    && fail "a crewmate-owed gate was deferred as a wait on a human"

  # An answered gate (resolved line already written at answer time) keeps the
  # ladder: what is outstanding is the crewmate's own relay.
  dir=$(parked_gate_fixture parked-gate-answered "$answered")
  : > "$dir/config/wedge-defer-parked-gate"
  state="$dir/state"
  parked_gate_round "$dir" "$human" exit || fail "an answered gate never escalated"
  grep -F 'possible wedge, escalation 1' "$dir/watch.out" >/dev/null \
    || fail "an answered gate did not take the unchanged ladder: $(cat "$dir/watch.out")"
  grep -F 'verified wait at a parked gate' "$dir/watch.out" >/dev/null \
    && fail "an answered gate was deferred as an open wait"
  ack_stopped_cycle "$state" || fail "could not acknowledge the answered-gate escalation"

  # An open decision under an unrelated key is not evidence about THIS gate.
  dir=$(parked_gate_fixture parked-gate-unrelated-key "$unrelated")
  : > "$dir/config/wedge-defer-parked-gate"
  state="$dir/state"
  parked_gate_round "$dir" "$human" exit || fail "a gate with only an unrelated open decision stopped escalating"
  grep -F 'possible wedge, escalation 1' "$dir/watch.out" >/dev/null \
    || fail "an unrelated open decision was read as this gate's wait: $(cat "$dir/watch.out")"
  grep -F 'verified wait at a parked gate' "$dir/watch.out" >/dev/null \
    && fail "an unrelated open decision was read as this gate's wait"
  ack_stopped_cycle "$state" || fail "could not acknowledge the unrelated-key escalation"

  # A verdict naming no run cannot be bound to any decision.
  dir=$(parked_gate_fixture parked-gate-runless "$escalated")
  : > "$dir/config/wedge-defer-parked-gate"
  state="$dir/state"
  parked_gate_round "$dir" "$runless" exit || fail "a runless human-owed gate never escalated"
  grep -F 'possible wedge, escalation 1' "$dir/watch.out" >/dev/null \
    || fail "a runless human-owed gate did not take the unchanged ladder: $(cat "$dir/watch.out")"
  grep -F 'verified wait at a parked gate' "$dir/watch.out" >/dev/null \
    && fail "a runless verdict was read as a gate wait"
  ack_stopped_cycle "$state" || fail "could not acknowledge the runless-gate escalation"

  # Away-posture adaptation: in this fork state/.afk hands ALL triage to the
  # away-mode daemon and the watcher is one-shot, so the watcher never reaches its
  # wedge timer under away posture at all. The ported record still marks
  # `whom=supervisor`, which is what would keep it unsilenced on any caller that
  # does run the timer, but the daemon's own escalation path is out of this port's
  # scope and keeps its existing schedule.
  pass "a gate awaiting firstmate's decision for its own run is rechecked instead of wedge-escalated, while a crewmate-owed gate, an answered gate, an unrelated key and a runless verdict keep the ladder"
}

test_wedge_threshold_parked_gate_is_off_until_armed() {
  local dir state key n
  local human='state: parked · source: run-step · parked at awaiting_approval: 2 finding(s) · ask-user: authority decision · run: 01RUNGATE'
  local escalated='needs-decision [key=nm-01RUNGATE-review]: the gate raised an authority question
working: still parked at that gate'
  key=$(printf '%s' 'test:fm-wedge' | tr ':/.' '___')
  dir=$(parked_gate_fixture parked-gate-unarmed "$escalated")
  state="$dir/state"
  [ ! -e "$dir/config/wedge-defer-parked-gate" ] || fail "the unarmed fixture armed the flag, so it proves nothing"
  n=1
  while [ "$n" -le 3 ]; do
    parked_gate_round "$dir" "$human" exit || fail "an unarmed home stopped escalating a parked gate at threshold $n"
    grep -F "possible wedge, escalation $n" "$dir/watch.out" >/dev/null \
      || fail "an unarmed home did not reach escalation $n: $(cat "$dir/watch.out")"
    ack_stopped_cycle "$state" || fail "could not acknowledge unarmed-gate escalation $n"
    n=$((n + 1))
  done
  grep -F 'demand-deep-inspection: same pane has wedge-escalated 3 times in a row' "$dir/watch.out" >/dev/null \
    || fail "an unarmed home lost the demand-deep-inspection wording"
  grep -F 'verified wait at a parked gate' "$dir/watch.out" >/dev/null \
    && fail "an unarmed home deferred a parked gate"
  [ ! -e "$state/.wait-resurfaced-$key" ] || fail "an unarmed home wrote the parked-gate recheck throttle"
  pass "with config/wedge-defer-parked-gate absent a parked gate keeps the unchanged ladder and wording"
}

# --- echo batching -----------------------------------------------------------
# Status-only and bare turn-ended echoes are deferred inside one window and
# delivered as ONE wake. The window is production-default 120s; cases age the
# persisted batch rather than sleeping it out.

test_echo_batch_groups_turnend_echoes_into_one_wake() {
  local dir state fakebin out pid queued
  dir=$(make_case echo-batch-groups); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  make_echo_task "$dir" echoa ga
  wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "the first turn-end echo was not deferred: $(cat "$out")"; }
  make_echo_task "$dir" echob gb
  wait_echo_batch_entries "$state" 2 || { reap "$pid"; fail "the second turn-end echo was not deferred: $(cat "$out")"; }
  make_echo_task "$dir" echoc gc
  wait_echo_batch_entries "$state" 3 || { reap "$pid"; fail "the third turn-end echo was not deferred: $(cat "$out")"; }
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "the watcher exited before the batch window elapsed: $(cat "$out")"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "a deferred batch printed a wake before its window: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a deferred batch enqueued a durable row before its window"; }
  backdate_echo_batch "$state" 121
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "the due echo batch never delivered: $(cat "$out")"; }
  [ "$(grep -c '^signal:' "$out")" -eq 1 ] \
    || fail "three echoes in one window did not produce exactly one wake: $(cat "$out")"
  queued=$(grep -c "$(printf '\tsignal\t')" "$state/.wake-queue" 2>/dev/null || true)
  [ "${queued:-0}" -eq 3 ] || fail "the batched wake queued $queued row(s), expected 3"
  [ ! -e "$state/.echo-batch" ] || fail "the delivered batch was not retired"
  [ "$(grep -c 'echo-batch defer rule=window' "$state/.watch-triage.log")" -ge 3 ] \
    || fail "not every deferral was logged with its rule name"
  grep -F 'echo-batch flush rule=window' "$state/.watch-triage.log" >/dev/null \
    || fail "the batch flush was not logged with its rule name"
  unset FM_FAKE_CREW_STATE
  pass "N turn-end echoes inside the window produce exactly one delivered wake"
}

test_echo_batch_survives_a_watcher_restart() {
  local dir state fakebin out pid queued
  dir=$(make_case echo-batch-restart); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  make_echo_task "$dir" first fa
  wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "the first echo was not deferred"; }
  make_echo_task "$dir" second fb
  wait_echo_batch_entries "$state" 2 || { reap "$pid"; fail "the second echo was not deferred"; }
  reap "$pid"
  # Acknowledge the intentional stop so the restart does not take the
  # rearm-resurface recovery path (which is itself an immediate wake).
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentionally stopped watcher"
  [ "$(grep -c . "$state/.echo-batch" 2>/dev/null || true)" -eq 2 ] \
    || fail "the deferred batch did not survive the watcher stop"
  : > "$out"
  # A fresh watcher inherits the same persisted window and must not lose it.
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "the restarted watcher did not complete a poll: $(cat "$out") | triage: $(cat "$state/.watch-triage.log" 2>/dev/null)"; }
  [ "$(grep -c . "$state/.echo-batch" 2>/dev/null || true)" -eq 2 ] \
    || { reap "$pid"; fail "the restarted watcher discarded its inherited batch"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "an inherited batch delivered before its window: $(cat "$out")"; }
  backdate_echo_batch "$state" 121
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "the inherited batch never flushed: $(cat "$out")"; }
  [ "$(grep -c '^signal:' "$out")" -eq 1 ] || fail "the restarted batch did not deliver exactly one wake"
  queued=$(grep -c "$(printf '\tsignal\t')" "$state/.wake-queue" 2>/dev/null || true)
  [ "${queued:-0}" -eq 2 ] || fail "the restarted batch queued $queued row(s), expected 2"
  unset FM_FAKE_CREW_STATE
  pass "a deferred batch survives a watcher restart and flushes once"
}

test_echo_batch_immediate_status_verbs_never_deferred() {
  local verb dir state fakebin out pid
  for verb in needs-decision blocked 'done' failed; do
    dir=$(make_case "echo-batch-immediate-$verb"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"
    export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
    printf '120\n' > "$dir/config/wake-echo-batch"
    watch_bg "$state" "$fakebin" "$out"
    pid=$!
    make_echo_task "$dir" echoimm g1
    wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "$verb: the echo was not deferred first"; }
    printf '%s: urgent supervisor event\n' "$verb" > "$state/urgent.status"
    wait_for_exit "$pid" 40 \
      || { reap "$pid"; fail "$verb: the immediate status event waited out the window: $(cat "$out")"; }
    grep -F "$state/urgent.status" "$out" >/dev/null \
      || fail "$verb: the immediate status event was not surfaced: $(cat "$out")"
    [ ! -e "$state/.echo-batch" ] || fail "$verb: the pending batch was not flushed into the immediate wake"
    grep "$(printf '\tsignal\t')" "$state/.wake-queue" | grep -F "$state/echoimm.turn-ended.g1" >/dev/null \
      || fail "$verb: the pending echo row was lost behind the immediate wake"
    unset FM_FAKE_CREW_STATE
  done
  pass "needs-decision, blocked, done, and failed status events are never deferred and flush the pending batch"
}

test_echo_batch_check_wake_flushes_pending_batch() {
  local dir state fakebin out pid
  dir=$(make_case echo-batch-check-flush); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out" FM_CHECK_INTERVAL=1
  pid=$!
  make_echo_task "$dir" echochk g1
  wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "the echo was not deferred before the check"; }
  cat > "$state/live.check.sh" <<'SH'
#!/usr/bin/env bash
echo check-now
SH
  chmod +x "$state/live.check.sh"
  wait_for_exit "$pid" 40 || { reap "$pid"; fail "the check wake waited out the echo window: $(cat "$out")"; }
  grep -F 'check:' "$out" >/dev/null || fail "the check wake was not surfaced: $(cat "$out")"
  [ ! -e "$state/.echo-batch" ] || fail "the check wake did not flush the pending batch"
  grep "$(printf '\tsignal\t')" "$state/.wake-queue" | grep -F "$state/echochk.turn-ended.g1" >/dev/null \
    || fail "the pending echo row was not carried by the check wake"
  unset FM_FAKE_CREW_STATE
  pass "a check wake is immediate and flushes the pending echo batch"
}

test_echo_batch_stale_wake_flushes_pending_batch() {
  local dir state fakebin out pid capture_file
  dir=$(make_case echo-batch-stale-flush); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  make_echo_task "$dir" echost g1
  wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "the echo was not deferred before the stale wake"; }
  # A second, stopped task whose static pane earns the ordinary stale wake.
  capture_file="$dir/stopped-pane.txt"
  printf 'idle prompt\n' > "$capture_file"
  printf 'window=test:fm-stopped\nkind=ship\nharness=codex\n' > "$state/stopped.meta"
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "the stale wake waited out the echo window: $(cat "$out")"; }
  grep -F 'stale: test:fm-stopped' "$out" >/dev/null || fail "the stale wake was not surfaced: $(cat "$out")"
  [ ! -e "$state/.echo-batch" ] || fail "the stale wake did not flush the pending batch"
  grep "$(printf '\tsignal\t')" "$state/.wake-queue" | grep -F "$state/echost.turn-ended.g1" >/dev/null \
    || fail "the pending echo row was not carried by the stale wake"
  unset FM_FAKE_CREW_STATE
  pass "a stale wake is immediate and flushes the pending echo batch"
}

test_echo_batch_afk_never_defers() {
  local dir state fakebin out pid
  dir=$(make_case echo-batch-afk); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  : > "$state/.afk"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  make_echo_task "$dir" echoafk g1
  wait_for_exit "$pid" 40 || { reap "$pid"; fail "away-mode triage deferred a wake: $(cat "$out")"; }
  grep -F "$state/echoafk.turn-ended.g1" "$out" >/dev/null || fail "away mode did not surface the turn-end"
  [ ! -e "$state/.echo-batch" ] || fail "away mode wrote a deferred batch"
  unset FM_FAKE_CREW_STATE
  pass "the away-mode daemon's one-shot triage never defers a wake"
}

test_echo_batch_status_echo_joins_window() {
  local dir state fakebin out pid statusf queued
  dir=$(make_case echo-batch-status); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/report.status"
  printf 'working: preparing\n' > "$statusf"
  prime_turnend_seen "$statusf"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  printf '120\n' > "$dir/config/wake-echo-batch"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  printf 'PR ready: https://github.com/o/r/pull/1\n' >> "$statusf"
  wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "the status echo was not deferred: $(cat "$out")"; }
  make_echo_task "$dir" echomix g1
  wait_echo_batch_entries "$state" 2 || { reap "$pid"; fail "the turn-end echo did not join the window"; }
  backdate_echo_batch "$state" 121
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "the mixed echo batch never delivered: $(cat "$out")"; }
  [ "$(grep -c '^signal:' "$out")" -eq 1 ] || fail "a status echo and a turn-end echo produced more than one wake"
  queued=$(grep -c "$(printf '\tsignal\t')" "$state/.wake-queue" 2>/dev/null || true)
  [ "${queued:-0}" -eq 2 ] || fail "the mixed batch queued $queued row(s), expected 2"
  unset FM_FAKE_CREW_STATE
  pass "a non-immediate status echo shares the window with a turn-end echo"
}

# R2: every task parked at a no-mistakes gate whose key already has a recorded
# firstmate decision, with an actively blocking pane. Any near miss delivers.
test_echo_batch_answered_gate_drop_and_near_misses() {
  local variant dir state fakebin out capture response pid
  for variant in drop unanswered idle-not-blocking not-parked other-run other-step reopened handled-prefix afk; do
    dir=$(make_case "echo-batch-answered-gate-$variant"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture="$dir/pane.txt"
    if [ "$variant" = idle-not-blocking ]; then printf 'idle prompt\n' > "$capture"; else blocking_capture "$capture"; fi
    printf 'window=test:fm-gate\nkind=ship\nharness=pi\nspawn_gen=ggate\n' > "$state/gate.meta"
    : > "$state/gate.turn-ended.ggate"
    record_pi_busy "$state" gate >/dev/null
    case "$variant" in
      unanswered) response='needs-decision [key=nm-01RUN-review]: the gate raised a question' ;;
      *)          response='needs-decision [key=nm-01RUN-review]: the gate raised a question'$'\n''resolved [key=nm-01RUN-review]: answered: option A' ;;
    esac
    case "$variant" in
      reopened) response="$response"$'\n''needs-decision [key=nm-01RUN-review]: reopened' ;;
      handled-prefix)
        response='needs-decision [key=nm-01RUN-review]: unanswered'
        mkdir -p "$state/gate.inbox/handled"
        printf '%s\n' '--resolve-key nm-01RUN-review-other' > "$state/gate.inbox/handled/001.msg"
        ;;
    esac
    printf '%s\n' "$response" > "$state/gate.status"
    prime_turnend_seen "$state/gate.status"
    case "$variant" in
      not-parked) export FM_FAKE_CREW_STATE_gate='state: parked · source: pane · waiting' ;;
      *)          export FM_FAKE_CREW_STATE_gate='state: parked · source: run-step · parked at review: 1 finding(s) · ask-user: authority decision · run: 01RUN' ;;
    esac
    case "$variant" in
      other-run) FM_FAKE_CREW_STATE_gate=${FM_FAKE_CREW_STATE_gate/01RUN/02RUN} ;;
      other-step) FM_FAKE_CREW_STATE_gate=${FM_FAKE_CREW_STATE_gate/at review:/at test:} ;;
    esac
    printf '120\n' > "$dir/config/wake-echo-batch"
    watch_bg "$state" "$fakebin" "$out" \
      FM_FAKE_TMUX_WINDOW=test:fm-gate FM_FAKE_TMUX_CAPTURE="$capture"
    pid=$!
    wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "$variant: the gate echo was not deferred"; }
    if [ "$variant" = afk ]; then
      : > "$state/.afk"
    else
      backdate_echo_batch "$state" 121
    fi
    if [ "$variant" = drop ]; then
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$variant: the watcher did not complete its flush poll"; }
      kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "$variant: the answered-gate echo woke the supervisor: $(cat "$out")"; }
      [ ! -e "$state/.echo-batch" ] || { reap "$pid"; fail "$variant: the dropped batch was not retired"; }
      grep -F 'echo-batch drop rule=answered-gate' "$state/.watch-triage.log" >/dev/null \
        || { reap "$pid"; fail "$variant: the drop was not logged with its rule name"; }
    else
      wait_for_exit "$pid" 60 || { reap "$pid"; fail "$variant: the near miss was dropped instead of delivered: $(cat "$out")"; }
      grep -F "$state/gate.turn-ended.ggate" "$out" >/dev/null \
        || fail "$variant: the delivered near miss did not name the turn-end"
        grep -F 'echo-batch drop rule=answered-gate' "$state/.watch-triage.log" >/dev/null \
          && fail "$variant: a near miss was logged as an answered-gate drop"
    fi
    reap "$pid" 2>/dev/null || true
    unset FM_FAKE_CREW_STATE_gate
  done
  pass "answered-gate echoes drop only under every report condition; unanswered, idle-pane, and non-parked near misses deliver"
}

# R3: every task's crew-state line byte-identical to its last delivered-wake
# line, an active blocking pane, and no firstmate steer since that wake.
test_echo_batch_no_change_drop_and_near_misses() {
  local variant dir state fakebin out capture pid line epoch gen
  line='state: parked · source: pane · waiting on the supervisor'
  for variant in drop old-pending old-handled changed-state steered same-second-pending same-second-handled moved-during-scan pending-stat-failure handled-stat-failure empty-stat malformed-stat idle-not-blocking no-baseline afk; do
    dir=$(make_case "echo-batch-no-change-$variant"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture="$dir/pane.txt"
    if [ "$variant" = idle-not-blocking ]; then printf 'idle prompt\n' > "$capture"; else blocking_capture "$capture"; fi
    printf 'window=test:fm-steady\nkind=ship\nharness=pi\nspawn_gen=gsteady\n' > "$state/steady.meta"
    : > "$state/steady.turn-ended.gsteady"
    record_pi_busy "$state" steady >/dev/null
    epoch=$(( $(date +%s) - 100 )); gen=gsteady
    if [ "$variant" != changed-state ]; then
      export FM_FAKE_CREW_STATE_steady="$line"
    else
      export FM_FAKE_CREW_STATE_steady='state: parked · source: pane · the supervisor answered'
    fi
    if [ "$variant" != no-baseline ]; then
      printf '%s\t%s\t%s\n' "$epoch" "$gen" "$line" > "$state/.last-delivered-steady"
    fi
    if [ "$variant" = steered ]; then
      mkdir -p "$state/steady.inbox/handled"
      printf 'answer\n' > "$state/steady.inbox/handled/001.msg"
    fi
    case "$variant" in
      same-second-*)
        mkdir -p "$state/steady.inbox/handled"
        if [ "$variant" = same-second-pending ]; then
          printf 'answer\n' > "$state/steady.inbox/001.msg"
          epoch=$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$state/steady.inbox/001.msg")
        else
          printf 'answer\n' > "$state/steady.inbox/handled/001.msg"
          epoch=$(python3 -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$state/steady.inbox/handled/001.msg")
        fi
        printf '%s\t%s\t%s\n' "$epoch" "$gen" "$line" > "$state/.last-delivered-steady"
        ;;
    esac
    case "$variant" in
      old-pending|old-handled)
        mkdir -p "$state/steady.inbox/handled"
        printf 'older steer\n' > "$state/steady.inbox/001.msg"
        set_mtime "$((epoch - 1))" "$state/steady.inbox/001.msg"
        if [ "$variant" = old-handled ]; then
          mv "$state/steady.inbox/001.msg" "$state/steady.inbox/handled/001.msg"
        fi
        ;;
    esac
    case "$variant" in
      moved-during-scan|pending-stat-failure|handled-stat-failure|empty-stat|malformed-stat)
        mkdir -p "$state/steady.inbox/handled"
        printf 'older steer\n' > "$state/steady.inbox/001.msg"
        set_mtime "$((epoch - 1))" "$state/steady.inbox/001.msg"
        if [ "$variant" = handled-stat-failure ]; then
          mv "$state/steady.inbox/001.msg" "$state/steady.inbox/handled/001.msg"
        fi
        if [ "$variant" = moved-during-scan ]; then
          printf 'newer steer\n' > "$state/steady.inbox/002.msg"
        fi
        cat > "$fakebin/stat" <<'SH'
#!/usr/bin/env bash
rec=${!#}
case "$rec" in
  */steady.inbox/001.msg|*/steady.inbox/handled/001.msg)
    case "$*" in
      '-c %Y '*|'-f %m '*)
        printf '%s\n' "$FM_TEST_STAT_MODE" > "$FM_STATE_OVERRIDE/.stat-fault-observed"
        case "$FM_TEST_STAT_MODE" in
          moved-during-scan)
            mv "${rec%/*}/002.msg" "${rec%/*}/handled/002.msg"
            ;;
          pending-stat-failure|handled-stat-failure) exit 1 ;;
          empty-stat) exit 0 ;;
          malformed-stat) printf 'unknown\n'; exit 0 ;;
        esac
        ;;
    esac
    ;;
esac
exec "$FM_TEST_REAL_STAT" "$@"
SH
        chmod +x "$fakebin/stat"
        ;;
    esac
    printf '120\n' > "$dir/config/wake-echo-batch"
    watch_bg "$state" "$fakebin" "$out" \
      FM_FAKE_TMUX_WINDOW=test:fm-steady FM_FAKE_TMUX_CAPTURE="$capture" \
      FM_TEST_STAT_MODE="$variant" FM_TEST_REAL_STAT="$(command -v stat)"
    pid=$!
    wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "$variant: the no-change echo was not deferred"; }
    if [ "$variant" = afk ]; then
      : > "$state/.afk"
    else
      backdate_echo_batch "$state" 121
    fi
    if [ "$variant" = drop ] || [ "$variant" = old-pending ] || [ "$variant" = old-handled ]; then
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$variant: the watcher did not complete its flush poll"; }
      kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "$variant: an unchanged echo woke the supervisor: $(cat "$out")"; }
      [ ! -e "$state/.echo-batch" ] || { reap "$pid"; fail "$variant: the dropped batch was not retired"; }
      grep -F 'echo-batch drop rule=no-change' "$state/.watch-triage.log" >/dev/null \
        || { reap "$pid"; fail "$variant: the drop was not logged with its rule name"; }
    else
      wait_for_exit "$pid" 60 || { reap "$pid"; fail "$variant: the near miss was dropped instead of delivered: $(cat "$out")"; }
      grep -F "$state/steady.turn-ended.gsteady" "$out" >/dev/null \
        || fail "$variant: the delivered near miss did not name the turn-end"
      grep -F 'echo-batch drop rule=no-change' "$state/.watch-triage.log" >/dev/null \
        && fail "$variant: a near miss was logged as a no-change drop"
    fi
    case "$variant" in
      moved-during-scan|pending-stat-failure|handled-stat-failure|empty-stat|malformed-stat)
        [ -s "$state/.stat-fault-observed" ] || fail "$variant: the timestamp fault was never exercised"
        ;;
    esac
    if [ "$variant" = moved-during-scan ]; then
      [ ! -e "$state/steady.inbox/002.msg" ] && [ -e "$state/steady.inbox/handled/002.msg" ] \
        || fail "the newer steer was not acknowledged during the scan"
    fi
    reap "$pid" 2>/dev/null || true
    unset FM_FAKE_CREW_STATE_steady
  done
  pass "no-change echoes drop only under every report condition; changed state, a steer, an idle pane, and no baseline all deliver"
}

test_echo_batch_config_window_and_disable() {
  local variant dir state fakebin out pid window
  for variant in config-off invalid-default leading-zero octal-invalid oversized false-alias uppercase-alias no-alias zero-alias tuned-window absent-default; do
    dir=$(make_case "echo-batch-config-$variant"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; mkdir -p "$dir/config"
    case "$variant" in
      invalid-default) window=30 ;;
      leading-zero) window=060 ;;
      octal-invalid) window=090 ;;
      oversized) window=99999999999999999999999999999999999999 ;;
      false-alias) window=false ;;
      uppercase-alias) window=OFF ;;
      no-alias) window=no ;;
      zero-alias) window=0 ;;
      *)               window=240 ;;
    esac
    printf '%s\n' "$window" > "$dir/config/wake-echo-batch"
    export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
    case "$variant" in
      config-off)
        printf 'off\n' > "$dir/config/wake-echo-batch"
        ;;
    esac
    [ "$variant" != absent-default ] || rm -f "$dir/config/wake-echo-batch"
    watch_bg "$state" "$fakebin" "$out"
    pid=$!
    make_echo_task "$dir" echocfg g1
    case "$variant" in
      config-off)
        wait_for_exit "$pid" 40 || { reap "$pid"; fail "$variant: a disabled window still deferred: $(cat "$out")"; }
        [ ! -e "$state/.echo-batch" ] || fail "$variant: a disabled window wrote a batch"
        ;;
      absent-default|invalid-default|leading-zero|octal-invalid|oversized|false-alias|uppercase-alias|no-alias|zero-alias)
        wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "$variant: an invalid window did not fall back to the default"; }
        if [ "$variant" != absent-default ]; then
          wait_log_line "$state" 'echo-batch config invalid' \
            || { reap "$pid"; fail "$variant: the invalid value was not reported"; }
        fi
        wait_log_line "$state" 'window=120s' \
          || { reap "$pid"; fail "$variant: the fallback window was not the documented default: $(cat "$state/.watch-triage.log" 2>/dev/null)"; }
        reap "$pid"
        ;;
      *)
        wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "$variant: the configured window did not defer"; }
        wait_log_line "$state" 'window=240s' \
          || { reap "$pid"; fail "$variant: the configured window was not used"; }
        reap "$pid"
        ;;
    esac
    unset FM_FAKE_CREW_STATE
  done
  pass "config/wake-echo-batch selects 60-300 seconds or off, an absent file uses 120 seconds, and an invalid value falls back with one log line"
}

test_echo_batch_procevent_flush_does_not_deadlock() {
  local dir state out pid
  dir=$(make_case echo-batch-procevent-lock); state="$dir/state"; out="$dir/watch.out"
  printf '120\n' > "$dir/config/wake-echo-batch"
  export FM_FAKE_CREW_STATE='state: parked · source: pane · waiting on the supervisor'
  procevent_watch_bg "$dir" "$out"
  pid=$!
  make_echo_task "$dir" echope g1
  wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "the echo was not deferred before the process event"; }
  append_wake "$state" check procevent:batch-lock:1 'check: procevent fixture batch-lock 1'
  wait_for_exit "$pid" 100 || { reap "$pid"; fail "a pending batch deadlocked process-event delivery"; }
  grep -F 'check: process-event result captured: procevent:batch-lock:1' "$out" >/dev/null \
    || fail "the immediate output did not name the process event"
  grep "$(printf '\tsignal\t')" "$state/.wake-queue" | grep -F "$state/echope.turn-ended.g1" >/dev/null \
    || fail "the process-event wake lost the pending echo"
  [ ! -e "$state/.echo-batch" ] || fail "the process-event wake did not retire the pending batch"
  [ ! -d "$state/.wake-queue.lock" ] || fail "the process-event output retained the queue lock"
  unset FM_FAKE_CREW_STATE
  pass "a process-event wake flushes a pending echo batch without reacquiring its queue lock"
}

test_turnend_markers_preserve_full_task_identity() {
  local form rule dir state out capture marker pid key mapped id=alpha.turn-ended.beta
  local line='state: parked · source: pane · waiting on the supervisor'
  for form in bare generation; do
    for rule in churn baseline answered-gate no-change; do
      dir=$(make_case "marker-identity-$form-$rule"); state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
      printf 'window=test:fm-alpha\nkind=ship\nharness=pi\nspawn_gen=g1\n' > "$state/alpha.meta"
      printf 'window=test:fm-subject\nkind=ship\nharness=pi\n' > "$state/$id.meta"
      marker="$state/$id.turn-ended"
      if [ "$form" = generation ]; then
        printf 'spawn_gen=g1\n' >> "$state/$id.meta"
        marker="$marker.g1"
      fi
      : > "$marker"
      record_pi_busy "$state" "$id" >/dev/null
      blocking_capture "$capture"
      export FM_FAKE_CREW_STATE='state: unknown · source: none · stopped task'
      export FM_FAKE_CREW_STATE_alpha="$line"
      case "$rule" in
        churn)
          FM_FAKE_CREW_STATE_alpha='state: working · source: run-step · validating'
          : > "$dir/config/turnend-churn-absorb"
          key=test_fm-subject
          printf '%s' "$(hash_text "$(cat "$capture")")" > "$state/.hash-$key"
          ;;
        answered-gate)
          FM_FAKE_CREW_STATE_alpha='state: parked · source: run-step · parked at review: 1 finding(s) · run: 01RUN'
          printf '%s\n' 'needs-decision [key=nm-01RUN-review]: question' 'resolved [key=nm-01RUN-review]: answered' > "$state/alpha.status"
          prime_turnend_seen "$state/alpha.status"
          printf '120\n' > "$dir/config/wake-echo-batch"
          ;;
        no-change)
          printf '%s\tg1\t%s\n' "$(( $(date +%s) - 100 ))" "$line" > "$state/.last-delivered-alpha"
          printf '120\n' > "$dir/config/wake-echo-batch"
          ;;
      esac
      mapped=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_status_key_map "$2" || exit; printf "%s" "$FM_WAKE_STATUS_KEY"' _ "$ROOT/bin/fm-wake-lib.sh" "${marker##*/}")
      [ "$mapped" = "$id.status" ] || fail "$form mapped the marker to another task's status"
      watch_bg "$state" "$dir/fakebin" "$out" FM_FAKE_TMUX_WINDOW=test:fm-subject FM_FAKE_TMUX_CAPTURE="$capture"
      pid=$!
      case "$rule" in
        answered-gate|no-change)
          wait_echo_batch_entries "$state" 1 || { reap "$pid"; fail "$form/$rule did not defer the marker"; }
          backdate_echo_batch "$state" 121
          ;;
      esac
      wait_for_exit "$pid" 100 || { reap "$pid"; fail "$form/$rule suppressed the stopped task's wake"; }
      grep -F "$marker" "$out" >/dev/null || fail "$form/$rule lost the marker in delivery"
      [ -f "$state/.last-delivered-$id" ] || fail "$form/$rule did not record the full task's baseline"
      if [ "$rule" != no-change ]; then
        [ ! -e "$state/.last-delivered-alpha" ] || fail "$form/$rule recorded the baseline under the truncated task id"
      fi
      unset FM_FAKE_CREW_STATE FM_FAKE_CREW_STATE_alpha
    done
  done
  pass "bare and generation-qualified markers preserve task IDs through classification, drops, baselines, and queue mapping"
}

test_echo_review_regressions() {
  test_turnend_markers_preserve_full_task_identity
  test_echo_batch_procevent_flush_does_not_deadlock
  test_procevent_surface_serializes_with_drain
  test_procevent_surface_crash_boundaries
  test_procevent_marker_failure_exits_and_replays
  test_turn_ended_churning_pane_absorbed
  test_status_and_turn_end_batch_never_uses_churn_evidence
  test_echo_batch_groups_turnend_echoes_into_one_wake
  test_echo_batch_survives_a_watcher_restart
  test_echo_batch_answered_gate_drop_and_near_misses
  test_echo_batch_no_change_drop_and_near_misses
  test_echo_batch_config_window_and_disable
}

# --- control park: a worker stopped by fm-control exit stays quiet -----------
# Leave the park record fm-control exit writes, and set the opt-in switch the
# watcher's park bound needs (on) or leave it absent (off).
park_fixture() {  # <dir> <on|off>
  printf 'parked_at=%s outcome=stopped\n' "$(date +%s)" > "$1/state/held-merge.control-parked"
  [ "$2" = off ] || : > "$1/config/control-park-stale-bound"
}

# One stopped-worker fixture home behind test:fm-held-merge, with its status
# line primed as already seen so the signal scan does not pre-empt the park
# stale path.
make_park_home() {  # <name> <status-line>
  local name=$1 line=$2 dir state
  dir=$(make_case "$name"); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  printf 'window=test:fm-held-merge\nkind=ship\nharness=grok\nbackend=tmux\n' > "$state/held-merge.meta"
  printf '%s\n' "$line" > "$state/held-merge.status"
  printf '%s' "$(seen_sig "$state/held-merge.status")" > "$state/.seen-held-merge_status"
  printf '%s\n' "$dir"
}

PARK_WATCH_PID=
park_watch_launch() {  # <dir> <out> <capture> [current-command]
  local dir=$1 out=$2 capture=$3 cmd=${4-${HOLD_PANE_COMMAND-zsh}}
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-held-merge \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURRENT_COMMAND="$cmd" \
    FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="${FM_HOLD_PAUSE_RESURFACE_SECS:-999}" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  PARK_WATCH_PID=$!
}

# One sighting that must surface and exit the cycle.
park_watch_surface() {  # <dir> <out> <capture> <pane-text>
  local dir=$1 out=$2 capture=$3 text=$4
  printf '%s\n' "$text" > "$capture"
  park_watch_launch "$dir" "$out" "$capture"
  wait_for_exit "$PARK_WATCH_PID" 100 || { reap "$PARK_WATCH_PID"; return 1; }
  return 0
}

# <count> successive pane changes driven through ONE watcher, each given three
# poll cycles: one to see the new hash, one to count it stable and classify, one
# to prove the classification held. The watcher must stay in the loop throughout.
park_watch_churn() {  # <dir> <out> <capture> <label> <count>
  local dir=$1 out=$2 capture=$3 label=$4 count=$5 i=1 c state
  state="$dir/state"
  printf '%s 0\n' "$label" > "$capture"
  park_watch_launch "$dir" "$out" "$capture"
  while [ "$i" -le "$count" ]; do
    printf '%s %s\n' "$label" "$i" > "$capture"
    c=0
    while [ "$c" -lt 3 ]; do
      wait_poll_cycle "$state" "$PARK_WATCH_PID" 300 \
        || { reap "$PARK_WATCH_PID"; return 1; }
      c=$((c + 1))
    done
    i=$((i + 1))
  done
  reap "$PARK_WATCH_PID"
  return 0
}

park_stale_wakes() {  # <state>
  awk -F '\t' '$3 == "stale" && $4 == "test:fm-held-merge" { n++ } END { print n + 0 }' \
    "$1/.wake-queue" 2>/dev/null || echo 0
}

# The park bound is opt-in through config/control-park-stale-bound. Without it a
# park record changes nothing: the stopped worker's churn alarms on every new
# hash on both stale branches, and in away mode each new hash is handed off as
# before, all with the plain wording.
test_control_park_bound_is_off_without_the_switch() {
  local spec name rest line away dir state out capture round wakes
  for spec in \
    'park-off-worker-line|working: implementing the fix|' \
    'park-off-delivery|done: PR https://example.invalid/pull/6 checks green|' \
    'park-off-away|working: implementing the fix|afk'
  do
    name=${spec%%|*}; rest=${spec#*|}; line=${rest%%|*}; away=${rest#*|}
    dir=$(make_park_home "$name" "$line") || fail "[$name] could not build a parked fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    park_fixture "$dir" off
    [ "$away" != afk ] || date '+%s' > "$state/.afk"
    round=1
    while [ "$round" -le 2 ]; do
      park_watch_surface "$dir" "$out" "$capture" "prompt clock $round" \
        || fail "[$name] without the switch a parked worker stopped alarming on round $round"
      wakes=$(park_stale_wakes "$state")
      [ "$wakes" -eq 1 ] || fail "[$name] round $round produced $wakes wakes instead of one"
      grep -q 'by fm-control exit' "$state/.wake-queue" \
        && fail "[$name] without the switch the wake used park wording: $(cat "$state/.wake-queue")"
      ack_stopped_cycle "$state" || fail "[$name] could not acknowledge round $round"
      round=$((round + 1))
    done
    grep -q 'parked by fm-control exit' "$state/.watch-triage.log" 2>/dev/null \
      && fail "[$name] without the switch the triage log recorded a park absorb"
  done
  pass "without config/control-park-stale-bound a parked worker alarms on every new hash as before"
}

# A worker firstmate stopped with fm-control exit sits at a shell whose prompt
# can still churn, and its last line is whatever the worker wrote before the
# stop. The park record that exit leaves makes that deliberate stop quiet on
# both stale branches, then re-surfaces it once when the park outlives the long
# cadence; the same fixtures without the record keep alarming on every new hash.
test_control_parked_worker_churn_stays_quiet() {
  local spec name line dir state out capture park wakes
  for spec in \
    'parked-worker-line|working: implementing the fix' \
    'parked-delivery|done: PR https://example.invalid/pull/3 checks green'
  do
    name=${spec%%|*}; line=${spec#*|}
    dir=$(make_park_home "$name" "$line") || fail "[$name] could not build a parked fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    park="$state/held-merge.control-parked"
    park_fixture "$dir" on

    park_watch_churn "$dir" "$out" "$capture" 'prompt clock' 2 \
      || fail "[$name] watcher exited on the idle display of a parked worker: $(cat "$out")"
    wakes=$(park_stale_wakes "$state")
    [ "$wakes" -eq 0 ] || fail "[$name] a parked worker alarmed $wakes time(s)"

    set_mtime "$(( $(date +%s) - 5000 ))" "$park"
    park_watch_surface "$dir" "$out" "$capture" 'prompt clock, much later' \
      || fail "[$name] a park past the recheck cadence did not re-surface"
    [ "$(park_stale_wakes "$state")" -eq 1 ] || fail "[$name] the park recheck did not queue exactly one wake"
    grep -q 'parked .* by fm-control exit' "$state/.wake-queue" \
      || fail "[$name] the park recheck did not say the worker was parked: $(cat "$state/.wake-queue")"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the park recheck"

    park_watch_churn "$dir" "$out" "$capture" 'prompt clock again' 2 \
      || fail "[$name] watcher exited on churn after the park recheck: $(cat "$out")"
    wakes=$(park_stale_wakes "$state")
    [ "$wakes" -eq 0 ] || fail "[$name] churn after the park recheck alarmed $wakes time(s)"
  done
  pass "a worker parked by fm-control exit stays quiet through display churn and rechecks once per cadence"
}

# A park absorbed on a pane that then never redraws must still resurface on the
# park's long cadence: the forgotten park cannot go quiet for good just because
# its shell prompt stopped changing.
test_control_parked_quiet_pane_still_rechecks() {
  local dir state out capture park
  dir=$(make_park_home parked-quiet 'done: PR https://example.invalid/pull/4 checks green') \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park="$state/held-merge.control-parked"
  park_fixture "$dir" on

  park_watch_churn "$dir" "$out" "$capture" 'quiet prompt' 1 \
    || fail "watcher exited on the first sight of a parked worker: $(cat "$out")"
  [ "$(park_stale_wakes "$state")" -eq 0 ] || fail "a fresh park alarmed"

  set_mtime "$(( $(date +%s) - 5000 ))" "$park"
  park_watch_surface "$dir" "$out" "$capture" 'quiet prompt 1' \
    || fail "a park past the recheck cadence on an unchanged pane never re-surfaced"
  [ "$(park_stale_wakes "$state")" -eq 1 ] || fail "the quiet park recheck did not queue exactly one wake"
  grep -q 'parked .* by fm-control exit' "$state/.wake-queue" \
    || fail "the quiet park recheck did not say the worker was parked: $(cat "$state/.wake-queue")"
  pass "a parked worker whose pane never redraws still rechecks on the park cadence"
}

# While .afk exists the daemon owns stale triage, but a control park is still
# bounded before that handoff: a stopped worker's churning prompt queues nothing.
test_control_parked_churn_stays_quiet_in_away_mode() {
  local dir state out capture
  dir=$(make_park_home parked-afk 'working: implementing the fix') \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park_fixture "$dir" on
  date '+%s' > "$state/.afk"

  park_watch_churn "$dir" "$out" "$capture" 'prompt clock' 2 \
    || fail "watcher handed a parked worker's churn to the away daemon: $(cat "$out")"
  [ "$(park_stale_wakes "$state")" -eq 0 ] || fail "a parked worker queued stale wakes in away mode"
  pass "a worker parked by fm-control exit stays quiet through churn while .afk exists"
}

# A park first absorbed while .afk exists keeps its long-cadence recheck on a
# pane that never redraws, both while the away record stands and after it goes.
park_away_quiet_recheck() {  # <name> <keep-afk: 0|1>
  local name=$1 keep_afk=$2 dir state out capture park
  dir=$(make_park_home "$name" 'done: PR https://example.invalid/pull/5 checks green') \
    || fail "[$name] could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park="$state/held-merge.control-parked"
  park_fixture "$dir" on
  date '+%s' > "$state/.afk"

  park_watch_churn "$dir" "$out" "$capture" 'quiet prompt' 1 \
    || fail "[$name] watcher exited on the first sight of a parked worker in away mode: $(cat "$out")"
  [ "$(park_stale_wakes "$state")" -eq 0 ] || fail "[$name] a fresh park alarmed in away mode"

  [ "$keep_afk" -eq 1 ] || rm -f "$state/.afk"
  set_mtime "$(( $(date +%s) - 5000 ))" "$park"
  park_watch_surface "$dir" "$out" "$capture" 'quiet prompt 1' \
    || fail "[$name] a park past the recheck cadence on an unchanged pane never re-surfaced"
  [ "$(park_stale_wakes "$state")" -eq 1 ] || fail "[$name] the quiet park recheck did not queue exactly one wake"
  grep -q 'parked .* by fm-control exit' "$state/.wake-queue" \
    || fail "[$name] the quiet park recheck did not say the worker was parked: $(cat "$state/.wake-queue")"
}

test_control_parked_quiet_pane_rechecks_in_away_mode() {
  park_away_quiet_recheck parked-afk-quiet 1
  pass "a park absorbed in away mode on a pane that never redraws still rechecks on the park cadence"
}

test_control_parked_quiet_pane_rechecks_after_away_mode() {
  park_away_quiet_recheck parked-afk-back 0
  pass "a park absorbed in away mode still rechecks on an unchanged pane after .afk is removed"
}

# While .afk exists an unchanged parked pane whose endpoint cannot be classified
# as dead or missing must not escalate as a wedge.
test_control_parked_unreadable_endpoint_never_escalates_in_away_mode() {
  local dir state out capture c=0
  dir=$(make_park_home parked-afk-unreadable 'done: PR https://example.invalid/pull/7 checks green') \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park_fixture "$dir" on
  date '+%s' > "$state/.afk"

  park_watch_churn "$dir" "$out" "$capture" 'quiet prompt' 1 \
    || fail "watcher exited on the first sight of a parked worker in away mode: $(cat "$out")"
  [ "$(park_stale_wakes "$state")" -eq 0 ] || fail "a fresh park alarmed in away mode"

  printf '%s\n' 'quiet prompt 1' > "$capture"
  park_watch_launch "$dir" "$out" "$capture" ""
  while [ "$c" -lt 6 ]; do
    wait_poll_cycle "$state" "$PARK_WATCH_PID" 300 \
      || { reap "$PARK_WATCH_PID"; fail "watcher left the loop for an unreadable parked endpoint in away mode: $(cat "$out")"; }
    c=$((c + 1))
  done
  reap "$PARK_WATCH_PID"
  [ "$(park_stale_wakes "$state")" -eq 0 ] \
    || fail "an unreadable parked endpoint queued a stale wake in away mode: $(cat "$state/.wake-queue")"
  pass "an unchanged parked pane whose endpoint reads unreadable never escalates while .afk exists"
}

# Negative: once an agent is live again at the recorded endpoint, the park record
# does not silence it and the ordinary stale path still alarms.
test_control_parked_live_agent_alarms_normally() {
  local dir state out capture wakes c
  dir=$(make_park_home parked-live-agent 'working: implementing the fix') \
    || fail "could not build a parked fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park_fixture "$dir" on
  printf '%s\n' 'idle live worker' > "$capture"
  park_watch_launch "$dir" "$out" "$capture" grok
  wait_for_exit "$PARK_WATCH_PID" 100 \
    || fail "a parked endpoint whose agent is live again did not alarm"
  wakes=$(park_stale_wakes "$state")
  [ "$wakes" -eq 1 ] || fail "a live agent at a parked endpoint produced $wakes wakes instead of one"
  grep -q 'by fm-control exit' "$state/.wake-queue" \
    && fail "a live agent at a parked endpoint used park wording: $(cat "$state/.wake-queue")"

  # The same endpoint after the watcher first absorbed it as parked: the park
  # record still stands, the agent is live again on the same stable pane, and
  # the stale path must re-arm rather than stay silenced by the park absorb.
  dir=$(make_park_home parked-live-after-absorb 'working: implementing the fix') \
    || fail "could not build a parked fixture for the live-again case"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
  park_fixture "$dir" on
  park_watch_churn "$dir" "$out" "$capture" 'idle pane' 1 \
    || fail "watcher exited while absorbing a freshly parked endpoint"
  [ "$(park_stale_wakes "$state")" -eq 0 ] || fail "a fresh park alarmed before the agent returned"
  park_watch_launch "$dir" "$out" "$capture" grok
  wait_for_exit "$PARK_WATCH_PID" 100 \
    || fail "a live agent on a parked endpoint the watcher had absorbed never re-alarmed"
  wakes=$(park_stale_wakes "$state")
  [ "$wakes" -eq 1 ] || fail "a live agent after park absorb produced $wakes wakes instead of one"
  grep -q 'by fm-control exit' "$state/.wake-queue" \
    && fail "a live agent after park absorb used park wording: $(cat "$state/.wake-queue")"

  # Alarming normally is one-shot per stable hash: the next watcher cycle on the
  # same unchanged live pane, park record still standing, must not re-alarm.
  ack_stopped_cycle "$state" || fail "could not acknowledge the live-agent wake"
  park_watch_launch "$dir" "$out" "$capture" grok
  c=0
  while [ "$c" -lt 4 ]; do
    wait_poll_cycle "$state" "$PARK_WATCH_PID" 300 \
      || { reap "$PARK_WATCH_PID"; fail "a live agent at a parked endpoint re-alarmed the same unchanged pane: $(cat "$state/.wake-queue")"; }
    c=$((c + 1))
  done
  reap "$PARK_WATCH_PID"
  wakes=$(park_stale_wakes "$state")
  [ "$wakes" -eq 0 ] || fail "a live agent at a parked endpoint re-alarmed $wakes time(s) on one unchanged pane"
  pass "a live agent at a parked endpoint alarms normally instead of being absorbed"
}

# Fork-specific: the completion-boundary idle-with-open-work probe runs before
# the pane-stable stale path, so a parked endpoint whose board row is still In
# flight must also be absorbed there.
test_control_parked_idle_with_open_work_stays_quiet() {
  local dir state data fakebin out capture window statusf sig pid rounds probe
  dir=$(make_case control-parked-idle-open-work)
  state="$dir/state"; fakebin="$dir/fakebin"; data="$dir/data"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  window="test:fm-parked"
  printf 'idle parked pane\n' > "$capture"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\nmode=direct-PR\n' "$window" > "$state/parked.meta"
  statusf="$state/parked.status"
  printf 'working: mid-implementation\n' > "$statusf"
  write_backlog "$data" parked
  set_mtime "$(( $(date +%s) - 3600 ))" "$statusf"
  set_mtime "$(( $(date +%s) - 3600 ))" "$state/parked.meta"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-parked_status"
  printf 'parked_at=%s outcome=stopped\n' "$(date +%s)" > "$state/parked.control-parked"
  : > "$dir/config/control-park-stale-bound"
  probe=$(idle_probe_marker "$state" "$window" parked)

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_FAKE_CREW_STATE='state: unknown · source: none · idle pane' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  rounds=0
  while [ "$rounds" -lt 3 ]; do
    wait_poll_cycle "$state" "$pid" 300 \
      || { reap "$pid"; fail "a parked endpoint with an in-flight board row raised a wake: $(cat "$out")"; }
    rounds=$((rounds + 1))
  done
  reap "$pid"
  [ ! -s "$state/.wake-queue" ] || fail "a parked endpoint with an in-flight board row queued a wake: $(cat "$state/.wake-queue")"
  [ ! -e "$probe" ] || fail "the idle-with-open-work probe ran while the endpoint was parked"
  [ -s "$state/.watch-triage.log" ] || fail "the parked absorb wrote no triage evidence"

  # The same fixture without the park record proves the probe was armed: the
  # quietness came from the park, not from an inert idle-open-work probe.
  rm -f "$state/parked.control-parked"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_FAKE_CREW_STATE='state: unknown · source: none · idle pane' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_IDLE_OPEN_WORK_SECS=60 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "without the park record the in-flight row did not raise idle-with-open-work"
  grep -F 'idle-with-open-work' "$out" >/dev/null \
    || fail "the unparked escalation did not name idle-with-open-work: $(cat "$out")"
  pass "a parked endpoint whose board row is still In flight raises no idle-with-open-work stale"
}

# An arrived captain-hold --until date queues one check wake per task and date,
# and the durable ledger keeps a watcher restart from refiring it.
test_captain_hold_due_ticks_once_per_task_and_date() {
  local dir home state config count
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: captain-hold due needs tasks-axi"; return 0; }
  dir=$(make_case captain-hold-due)
  home="$dir/home"; state="$dir/state"; config="$home/config"
  mkdir -p "$home/data" "$home/state" "$config"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  (cd "$home" && tasks-axi add due-a "Due, with comma" --kind captain >/dev/null) \
    || fail "could not create the due fixture"
  (cd "$home" && tasks-axi hold due-a --reason pick --kind captain --until 2026-11-14 >/dev/null)
  (cd "$home" && tasks-axi add future-b "Future" --kind captain >/dev/null)
  (cd "$home" && tasks-axi hold future-b --reason pick --kind captain --until 2026-11-15 >/dev/null)
  (cd "$home" && tasks-axi add undated-c "Undated" --kind captain >/dev/null)
  (cd "$home" && tasks-axi hold undated-c --reason pick --kind captain >/dev/null)
  (cd "$home" && tasks-axi add other-d "Other kind" --kind ship >/dev/null)
  (cd "$home" && tasks-axi hold other-d --reason wait --kind external --until 2026-11-10 >/dev/null)

  run_due() {  # <now>
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
      FM_CONFIG_OVERRIDE="$config" \
      bash -c '. "$1"; captain_hold_due_tick "$2"' _ "$WATCH" "$1"
  }
  run_due 1700000000 || fail "the disabled due tick failed"
  [ ! -e "$state/.wake-queue" ] || fail "the disabled flag queued a captain-hold wake"
  : > "$config/open-decision-reminders"
  run_due 1794614400 || fail "the arrived-date tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 1 ] || fail "an arrived date did not queue exactly one wake: $count"
  grep -F $'\tcaptain-hold-due:due-a:2026-11-14\t' "$state/.wake-queue" >/dev/null \
    || fail "the wake key did not name the task and date: $(cat "$state/.wake-queue")"
  grep -F 'check: captain hold due-a recheck due 2026-11-14' "$state/.wake-queue" >/dev/null \
    || fail "the wake reason did not name the arrived date"
  run_due 1794614400 || fail "the repeated same-second tick failed"
  run_due 1794615000 || fail "the throttled tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 1 ] || fail "a throttled or repeated read refired a pair: $count"
  rm -f -- "$state/.captain-hold-due-checked"
  run_due 1794700800 || fail "the next-day tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 2 ] || fail "the next date did not queue its wake: $count"
  grep -F 'check: captain hold future-b recheck due 2026-11-15' "$state/.wake-queue" >/dev/null \
    || fail "the second reason did not name the next task and date"
  rm -f -- "$state/.captain-hold-due-checked"
  run_due 1794700800 || fail "the restart tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 2 ] || fail "a restart's fresh read refired a recorded pair: $count"
  pass "an arrived captain-hold date wakes once per task and date; undated and other kinds stay quiet"
}

test_captain_hold_due_skips_done_rows_and_refires_a_redate() {
  local dir home state config count
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: captain-hold due needs tasks-axi"; return 0; }
  dir=$(make_case captain-hold-redate)
  home="$dir/home"; state="$dir/state"; config="$home/config"
  mkdir -p "$home/data" "$home/state" "$config"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  : > "$config/open-decision-reminders"
  run_due() {  # <now>
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$home/data" \
      FM_CONFIG_OVERRIDE="$config" \
      bash -c '. "$1"; captain_hold_due_tick "$2"' _ "$WATCH" "$1"
  }
  (cd "$home" && tasks-axi add done-e "Answered" --kind captain >/dev/null)
  (cd "$home" && tasks-axi hold done-e --reason pick --kind captain --until 2026-11-10 >/dev/null)
  (cd "$home" && tasks-axi 'done' done-e >/dev/null)
  run_due 1794614400 || fail "the Done-row tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "${count:-0}" = 0 ] || fail "an answered (Done) captain hold queued a wake: $count"
  (cd "$home" && tasks-axi add re-dated "Re-dated" --kind captain >/dev/null)
  (cd "$home" && tasks-axi hold re-dated --reason pick --kind captain --until 2026-11-14 >/dev/null)
  rm -f -- "$state/.captain-hold-due-checked"
  run_due 1794614400 || fail "the first re-date tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 1 ] || fail "the first dated hold did not fire"
  (cd "$home" && tasks-axi hold re-dated --reason pick --kind captain --until 2026-12-01 >/dev/null)
  rm -f -- "$state/.captain-hold-due-checked"
  run_due 1794614400 || fail "the future re-date tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 1 ] || fail "a future re-date fired early: $count"
  rm -f -- "$state/.captain-hold-due-checked"
  run_due 1796083200 || fail "the new-date tick failed"
  count=$(grep -Fc $'\tcheck\tcaptain-hold-due:' "$state/.wake-queue" 2>/dev/null || true)
  [ "$count" = 2 ] || fail "a re-dated hold did not fire on its new date: $count"
  pass "a Done captain hold stays quiet and a re-dated hold fires again on its new date"
}

# --- parts -------------------------------------------------------------------
# Every case is defined above, and each part lists the cases one test script
# runs, so the suite spreads over separate portable serial CI shards instead of
# one script outgrowing a shard's timeout. Part 1 runs when this file is run
# directly; tests/fm-watch-triage-part2.test.sh and -part3.test.sh source this
# file with FM_WATCH_TRIAGE_PART set to 2 or 3. FM_WATCH_TRIAGE_PART=all runs
# every part in one process. Add a new case to exactly one part, keeping the
# parts' measured durations close; watch_triage_check_parts fails every part
# when a case is in no part or in more than one.
watch_triage_part() {  # <1|2|3>
  case "$1" in
    1) cat <<'EOF'
test_stop_pid_ends_a_term_immune_child
test_signal_reason_is_actionable_classifier
test_done_artifact_requires_exact_markers
test_signal_span_surfaces_actionable_before_later_routine
test_legacy_seen_marker_rejects_mtime_preserved_replacement
test_stale_is_terminal_classifier
test_scan_captain_relevant_statuses_classifier
test_classifier_primitives
test_decision_fold_correlation_parser
test_crew_is_provably_working_classifier
test_status_is_paused_classifier
test_crew_absorb_class_classifier
test_crew_is_run_step_done_classifier
test_crew_worktree_written_since_classifier
test_empty_write_prune_widens_the_probe
test_empty_write_prune_from_the_environment_widens_the_probe
test_worktree_write_probe_is_wall_clock_bounded
test_signal_crew_provably_working_classifier
test_provably_working_signal_absorbed
test_turn_ended_provably_working_absorbed
test_turn_ended_not_working_surfaced
test_turn_ended_churning_pane_absorbed
test_turn_ended_per_generation_marker_churn_absorbed
test_turn_ended_churn_existing_marker_absorbed
test_turn_ended_still_pane_surfaced
test_turn_ended_churn_absorb_off_by_default
test_turn_ended_churn_absorb_bounded
test_turn_ended_malformed_prior_hash_surfaced
test_turn_ended_missing_prior_hash_surfaced
test_status_and_turn_end_batch_never_uses_churn_evidence
test_secondmate_turn_ended_churning_pane_surfaced
test_turn_ended_colliding_window_key_surfaced
test_turn_ended_churn_timer_write_failure_surfaced
test_turn_ended_invalid_churn_bound_surfaced
test_turn_ended_mixed_positive_evidence_batch_absorbed
test_turn_ended_recreated_same_second_surfaced
test_working_note_not_working_surfaced
test_actionable_signal_surfaced
test_terminal_stale_surfaced
test_stale_terminal_status_overridden_by_active_run
test_nonterminal_stale_provably_working_absorbed_then_escalated
test_wedge_timer_expiry_absorbs_run_step_done
test_wedge_worker_decision_deferral_is_opt_in
test_open_decision_reminders_use_persisted_backoff
test_open_decision_reminders_serialize_retirement
test_wedge_backlog_captain_hold_defers_escalation
test_held_alert_backoff_folds_repeats_across_restart
test_held_alert_backoff_release_restores_immediate_alerting
test_held_alert_backoff_clears_on_real_change
test_held_alert_backoff_ignores_unlinked_endpoint
test_held_alert_backoff_schedule_starts_at_base_interval
test_held_alert_backoff_new_episode_is_not_suppressed
test_wedge_threshold_defers_to_a_parked_gate_awaiting_a_human
test_wedge_threshold_parked_gate_is_off_until_armed
test_turnend_markers_preserve_full_task_identity
test_echo_batch_procevent_flush_does_not_deadlock
test_echo_batch_groups_turnend_echoes_into_one_wake
test_echo_batch_survives_a_watcher_restart
test_echo_batch_immediate_status_verbs_never_deferred
test_echo_batch_check_wake_flushes_pending_batch
test_echo_batch_stale_wake_flushes_pending_batch
test_echo_batch_afk_never_defers
test_echo_batch_status_echo_joins_window
test_echo_batch_answered_gate_drop_and_near_misses
test_echo_batch_no_change_drop_and_near_misses
EOF
      ;;
    2) cat <<'EOF'
test_echo_batch_config_window_and_disable
test_wedge_escalation_marks_demand_deep_inspection_after_threshold
test_wedge_escalation_resets_when_pane_becomes_active
test_busy_pane_below_turn_age_bound_is_absorbed
test_busy_pane_stable_hash_escalates_past_turn_age_bound
test_busy_pane_changing_hash_escalates_past_turn_age_bound
test_busy_declared_pause_uses_long_cadence_then_restores_wedge
test_busy_pane_turn_end_touch_resets_age
test_busy_pane_repeated_escalation_reaches_demand_deep_inspection
test_busy_pane_default_turn_age_bound_is_3600s
test_nonterminal_stale_not_working_surfaced
test_nonterminal_stale_paused_absorbed_then_resurfaced
test_watcher_pause_default_is_2700_and_override_wins
test_exited_declared_pause_is_bounded_but_live_gate_surfaces
test_absorbed_replacement_wait_does_not_inherit_the_old_throttle
test_live_declared_wait_churn_honors_the_resurface_throttle
test_paused_recheck_silent_is_opt_in_and_bounded
test_secondmate_paused_resurfaces_in_normal_mode
test_secondmate_nonpaused_stale_remains_suppressed
test_remote_secondmate_beacon_is_bounded
test_remote_inconclusive_probe_is_absorbed_then_fresh
test_remote_inconclusive_probes_never_raise_a_verdict
test_remote_unreachable_alert_claim_is_atomic
test_remote_unreachable_route_names_are_independent
test_remote_unreachable_reset_serializes_with_claim
test_remote_unreachable_window_validation
test_remote_conclusive_stale_age_escalates
test_remote_unreachable_episode_alerts_once
EOF
      ;;
    3) cat <<'EOF'
test_remote_deadline_gtimeout_fallback
test_remote_deadline_perl_process_group_fallback
test_captain_hold_due_ticks_once_per_task_and_date
test_captain_hold_due_skips_done_rows_and_refires_a_redate
test_secondmate_stale_supervisor_beacon_escalates
test_secondmate_capture_failure_escalates
test_secondmate_changing_capture_escalates
test_secondmate_future_supervisor_beacon_escalates
test_secondmate_unpause_clears_pause_tracking
test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash
test_nonterminal_paused_rechecks_authoritative_state
test_paused_authoritative_working_preserves_wedge_timer
test_nonterminal_stale_repairs_missing_or_corrupt_timer
test_wedge_escalation_deferred_while_worktree_is_written
test_write_deferral_resurfaces_on_the_bounded_cadence
test_secondmate_home_supervision_churn_is_not_write_evidence
test_timer_repair_drops_a_finished_write_deferral_chain
test_terminal_first_sight_drops_a_finished_write_deferral_chain
test_triage_log_size_cap_accepts_spaced_wc_counts
test_procevent_remote_reply_ensure_armed
test_procevent_captured_result_surfaces_proactively
test_procevent_unacknowledged_result_redrains_until_handled
test_procevent_marker_keys_are_injective
test_procevent_surface_serializes_with_drain
test_procevent_surface_crash_boundaries
test_procevent_marker_failure_exits_and_replays
test_heartbeat_no_change_absorbed
test_heartbeat_backstop_surfaces_unsurfaced_status
test_beacon_stays_fresh_while_absorbing
test_afk_present_reverts_watcher_to_one_shot
test_afk_paused_changed_pane_hands_off_plain_stale
test_idle_open_work_run_step_done_absorbs_repeat_probe
test_idle_open_work_run_step_done_new_decision_still_fires
test_idle_open_work_run_step_done_resumed_working_still_fires
test_idle_open_work_ticking_pane_escalates
test_idle_open_work_queued_row_is_not_probed
test_idle_open_work_recent_status_is_not_probed
test_idle_open_work_paused_and_terminal_skip_the_probe
test_idle_open_work_provably_working_is_absorbed
test_control_park_bound_is_off_without_the_switch
test_control_parked_worker_churn_stays_quiet
test_control_parked_quiet_pane_still_rechecks
test_control_parked_churn_stays_quiet_in_away_mode
test_control_parked_quiet_pane_rechecks_in_away_mode
test_control_parked_quiet_pane_rechecks_after_away_mode
test_control_parked_unreadable_endpoint_never_escalates_in_away_mode
test_control_parked_live_agent_alarms_normally
test_control_parked_idle_with_open_work_stays_quiet
EOF
      ;;
    *) return 1 ;;
  esac
}

# Every standalone case belongs to exactly one part. The two test_ functions
# below are not standalone cases: one is the gtimeout/perl body behind two
# listed cases, the other an FM_TEST_ONLY bundle of listed cases.
watch_triage_check_parts() {
  local listed defined bad
  listed=$( { watch_triage_part 1; watch_triage_part 2; watch_triage_part 3; } | sort )
  bad=$(printf '%s\n' "$listed" | uniq -d)
  [ -z "$bad" ] || fail "watch-triage cases listed in more than one part: $(printf '%s' "$bad" | tr '\n' ' ')"
  defined=$(declare -F | awk '{ print $3 }' | grep '^test_' \
    | grep -vx -e test_remote_deadline_fallback -e test_echo_review_regressions | sort)
  bad=$(comm -23 <(printf '%s\n' "$defined") <(printf '%s\n' "$listed"))
  [ -z "$bad" ] || fail "watch-triage cases in no part, so no script runs them: $(printf '%s' "$bad" | tr '\n' ' ')"
  bad=$(comm -13 <(printf '%s\n' "$defined") <(printf '%s\n' "$listed"))
  [ -z "$bad" ] || fail "watch-triage parts list undefined cases: $(printf '%s' "$bad" | tr '\n' ' ')"
}

# CI's stock macOS Bash lane sets FM_TEST_ONLY to run just the bash-3.2
# churn-deferral regression. The rest of this file is not a 3.2 snapshot suite.
# FM_TEST_ONLY feeds the single-test selector below, which runs any case
# whatever its part.
: "${FM_WATCH_TRIAGE_TEST:=${FM_TEST_ONLY:-}}"
case "${FM_WATCH_TRIAGE_TEST:-}" in
  '')
    ;;
  *)
    if declare -F "$FM_WATCH_TRIAGE_TEST" >/dev/null 2>&1; then
      "$FM_WATCH_TRIAGE_TEST"
      exit
    fi
    fail "unknown FM_WATCH_TRIAGE_TEST: $FM_WATCH_TRIAGE_TEST"
    ;;
esac

watch_triage_check_parts
case "${FM_WATCH_TRIAGE_PART:=1}" in
  1|2|3) watch_triage_parts=$FM_WATCH_TRIAGE_PART ;;
  all) watch_triage_parts='1 2 3' ;;
  *) fail "unknown FM_WATCH_TRIAGE_PART: $FM_WATCH_TRIAGE_PART (use 1, 2, 3, or all)" ;;
esac
for watch_triage_part_n in $watch_triage_parts; do
  for watch_triage_case in $(watch_triage_part "$watch_triage_part_n"); do
    "$watch_triage_case"
  done
done
