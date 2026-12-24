#!/usr/bin/env bash
# tests/fm-wake-queue.test.sh - wake-queue losslessness (the queue safety matrix):
# concurrent append/drain, bounded structural enrichment, interruption safety,
# signal catch-up while no watcher runs, stale/check enqueue-before-suppressor
# ordering, atomic double-drain, duplicate collapse, and liveness assertion.
# Nothing is lost and nothing is double-consumed. General watcher/lock liveness
# lives in fm-watcher-lock.test.sh; daemon classification/injection in
# fm-daemon.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
GUARD="$ROOT/bin/fm-guard.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-tests)

# Wait briefly for <file> to become non-empty.
wait_for_file_content() {  # <file>
  local file=$1 i=0
  while [ "$i" -lt 100 ]; do
    [ -s "$file" ] && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

# Set <file>'s mtime to <now-epoch>-60 so a secondmate home's watcher beacon
# reads fresh (inside STALE_ESCALATE_SECS) whether the fixture stubs `date +%s`
# or runs on the real clock. GNU and BSD date/touch spellings both covered.
touch_fresh_under_clock() {  # <file> <now-epoch>
  local f=$1 now=$2 stamp
  if stamp=$(date -d "@$((now - 60))" +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$f"
  else
    touch -t "$(date -r "$((now - 60))" +%Y%m%d%H%M.%S)" "$f"
  fi
}


test_task_worker_env_refuses_drain() {
  # An fm-spawn task worker's launch env carries FM_TASK_ID; a drain from
  # inside it would consume a wake queue the worker does not own.
  local dir state out status=0
  dir=$(make_case worker-env-drain)
  state="$dir/state"
  append_wake "$state" signal "worker-task" "signal: $state/worker-task.status"
  out=$(FM_TASK_ID=worker-task FM_STATE_OVERRIDE="$state" "$DRAIN" 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a task worker's environment drained a wake queue instead of refusing"
  assert_contains "$out" "FM_TASK_ID" "the drain refusal did not name the worker identity"
  assert_grep "signal: $state/worker-task.status" "$state/.wake-queue" \
    "the worker refusal consumed a queued wake"
  pass "fm-wake-drain refuses an fm-spawn task worker's environment"
}

test_lock_release_during_shape_observation() {
  local operation dir
  for operation in acquire append bounded-append keys; do
    dir=$(make_case "release-during-shape-$operation")
    (
      # shellcheck disable=SC2030 # Each operation deliberately owns an isolated state override.
      export FM_STATE_OVERRIDE="$dir/state"
      # shellcheck source=/dev/null
      . "$ROOT/bin/fm-wake-lib.sh"
      race_lock="$FM_WAKE_QUEUE_LOCK"
      fm_wake_append signal existing 'signal: existing' || fail "fixture append failed"
      fm_lock_try_acquire "$race_lock" || fail "fixture lock acquisition failed"
      race_released=0
      # Preserve each real file-test result, but release the directory lock
      # immediately after the first shape observation to pin the racing owner.
      # shellcheck disable=SC2329 # Invoked by production file-shape checks.
      function [() {
        local test_status=0
        builtin [ "$@" || test_status=$?
        if builtin [ "$race_released" = 0 ] \
          && builtin [ "$#" -eq 3 ] && builtin [ "$2" = "$race_lock" ]; then
          race_released=1
          fm_lock_release "$race_lock"
        fi
        return "$test_status"
      }
      status=0
      case "$operation" in
        acquire) fm_lock_try_acquire "$race_lock" || status=$? ;;
        append) fm_wake_append signal added 'signal: added' || status=$? ;;
        bounded-append) fm_wake_append signal added 'signal: added' 1 || status=$? ;;
        keys) fm_wake_queued_keys signal > "$dir/keys.out" || status=$? ;;
      esac
      unset -f '['
      [ "$race_released" = 1 ] || fail "$operation never exercised lock release"
      [ "$status" -eq 0 ] || fail "$operation misclassified a released lock (status $status)"
      case "$operation" in
        acquire)
          fm_lock_held_by_self "$race_lock" || fail "released lock was not acquired"
          fm_lock_release "$race_lock"
          ;;
        append|bounded-append)
          assert_grep "$(printf '\tsignal\tadded\tsignal: added')" "$FM_WAKE_QUEUE" \
            "release during shape observation lost the appended wake"
          ;;
        keys) assert_grep existing "$dir/keys.out" "release hid the existing queued key" ;;
      esac
      # The direct shape check must still reject an actual malformed file.
      printf 'invalid lock\n' > "$race_lock"
      status=0
      case "$operation" in
        acquire) fm_lock_try_acquire "$race_lock" || status=$? ;;
        append) fm_wake_append signal rejected 'signal: rejected' || status=$? ;;
        bounded-append) fm_wake_append signal rejected 'signal: rejected' 1 || status=$? ;;
        keys) fm_wake_queued_keys signal || status=$? ;;
      esac
      [ "$status" -ne 0 ] || fail "$operation accepted a regular file as a lock"
      [ "$(cat "$race_lock")" = 'invalid lock' ] || fail "$operation mutated an invalid lock"
    ) || fail "$operation lock-shape regression failed"
  done
  pass "lock release during shape observation preserves acquisition, append, and key inspection"
}

test_concurrent_append_and_drain() {
  local dir state out1 out2 pids i pid count unique malformed sequence generation
  dir=$(make_case concurrent)
  state="$dir/state"
  out1="$dir/drain-one.out"
  out2="$dir/drain-two.out"
  pids=
  i=1
  while [ "$i" -le 40 ]; do
    append_wake "$state" signal "status-$i" "signal: $state/status-$i.status" &
    pids="$pids $!"
    i=$((i + 1))
  done
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out1" &
  pids="$pids $!"
  for pid in $pids; do
    wait "$pid" || fail "concurrent append/drain subprocess failed"
  done
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out2" 2> "$dir/drain-two.err" || fail "final drain failed"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out2")
  [ "$count" -eq 40 ] || fail "expected final replay of 40 durable records, got $count"
  malformed=$(awk -F '\t' '/^REPLY_VERDICT: speak rows=[0-9]+(,[0-9]+)* sections=-$/ { verdicts++; next } NF && NF != 5 { bad++ } END { print bad + (verdicts != 1) }' "$out2")
  [ "$malformed" -eq 0 ] || fail "drained records had malformed fields"
  unique=$(awk -F '\t' 'NF == 5 { keys[$4] = 1 } END { for (k in keys) count++; print count + 0 }' "$out2")
  [ "$unique" -eq 40 ] || fail "expected 40 unique keys, got $unique"
  [ -s "$state/.wake-queue" ] || fail "concurrent drain consumed records before handling acknowledgement"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/drain-two.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain-two.err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "final replay omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "concurrent records could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged concurrent records remained queued"
  pass "concurrent append plus drain preserves durable records through acknowledgement"
}

test_signal_catchup_without_running_watcher() {
  local dir state fakebin out drain_out drain_err status_file sequence generation
  dir=$(make_case signal)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  drain_err="$dir/drain.err"
  status_file="$state/task.status"
  # The durable-queue catch-up contract applies to ACTIONABLE wakes (the always-on
  # watcher can absorb no-verb working: notes when the crew is provably working).
  # Use a captain-relevant verb so the wake is surfaced and the catch-up path is
  # tested.
  printf 'blocked: first\n' > "$status_file"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for first signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print first signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2> "$drain_err" || fail "drain after first signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "first signal was not queued"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$drain_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$drain_err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "first signal handling acknowledgement failed"

  printf 'done: second\n' >> "$status_file"
  : > "$out"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for second signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "signal written with no watcher was not caught"
  pass "signal written while no watcher runs is caught on next run"
}

test_stale_enqueue_before_suppressor() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig
  dir=$(make_case stale)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  capture_file="$dir/pane.txt"
  window="test:fm-stale"
  printf 'idle prompt' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stale.meta"
  # A stale pane sitting on a captain-relevant status is actionable when the crew
  # is not provably working, so give the window one and prime the .seen-* marker
  # to its current signature so the per-poll signal scan does not pre-empt the
  # stale wake with a signal wake.
  printf 'done: ready in branch fm/stale\n' > "$state/stale.status"
  if [ "$(uname)" = Darwin ]; then sig=$(stat -f '%i:%z:%Fm' "$state/stale.status"); else sig=$(stat -c '%i:%s:%.9Y' "$state/stale.status"); fi
  printf '%s' "$sig" > "$state/.seen-stale_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for stale pane"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after stale wake failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "stale wake was not queued"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not written"
  pass "stale wake is queued before suppressor state is advanced"
}

# Absorb-only-when-provably-working adds a new actionable wake: a non-terminal stale
# whose crew is NOT provably working is surfaced immediately. That new path must keep
# the queue-safety invariant - enqueue the stale wake BEFORE advancing the .stale-*
# suppressor - so a watcher killed between the two never swallows the surfaced finish.
test_not_working_stale_enqueue_before_suppressor() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig
  dir=$(make_case stale-stopped)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (no captain-relevant verb); prime .seen-* so the per-poll
  # signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  if [ "$(uname)" = Darwin ]; then sig=$(stat -f '%i:%z:%Fm' "$state/stopped.status"); else sig=$(stat -c '%i:%s:%.9Y' "$state/stopped.status"); fi
  printf '%s' "$sig" > "$state/.seen-stopped_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # NOT provably working: no running pipeline, idle pane. (make_case installed the
  # fake fm-crew-state.sh the watcher reads via FM_CREW_STATE_BIN.)
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not surface a not-provably-working stale"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after the immediate stale wake failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced after the enqueue"
  unset FM_FAKE_CREW_STATE
  pass "a not-provably-working stale wake is queued before its suppressor is advanced"
}

test_check_output_is_queued() {
  local dir state fakebin out drain_out check_file
  dir=$(make_case check)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'merged: https://example.test/pr/1\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register queue custom check"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for check output"
  grep -F "check: $check_file: merged: https://example.test/pr/1" "$out" >/dev/null || fail "watcher did not print check wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after check wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "$check_file" | grep -F 'merged: https://example.test/pr/1' >/dev/null || fail "check wake was not queued"
  [ -e "$state/.last-check" ] || fail "check cadence marker was not written after queue append"
  pass "registered custom check output is queued before cadence suppression"
}

test_multiline_check_output_wakes_as_one_line() {
  local dir state fakebin out drain_out check_file
  dir=$(make_case check-multiline)
  state="$dir/state"
  fakebin="$dir/fakebin"
  out="$dir/watch.out"
  drain_out="$dir/drain.out"
  check_file="$state/task.check.sh"
  cat > "$check_file" <<'SH'
#!/usr/bin/env bash
printf 'first event\nsecond event\nthird event\n'
SH
  chmod 0700 "$check_file"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" task >/dev/null \
    || fail "could not register multi-line custom check"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  wait_for_exit "$!" 40 || fail "watcher did not exit for multi-line check output"
  # Wake consumers keep only lines carrying a wake prefix, so every check line
  # must ride the one prefixed line, matching the queued row's payload.
  [ "$(grep -c '' "$out")" -eq 1 ] || fail "multi-line check wake spanned more than one output line"
  grep -Fx "check: $check_file: first event second event third event" "$out" >/dev/null \
    || fail "watcher wake line did not carry every check output line"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" || fail "drain after multi-line check wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F 'first event second event third event' >/dev/null \
    || fail "multi-line check wake was not queued in full"
  pass "multi-line check output wakes as one line matching its queued row"
}

test_atomic_double_drain() {
  local dir state out1 out2 count1 count2 sequence generation leftover
  dir=$(make_case double-drain)
  state="$dir/state"
  out1="$dir/drain-one.out"
  out2="$dir/drain-two.out"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "heartbeat append failed"
  append_wake "$state" signal task "signal: $state/task.status" || fail "signal append failed"
  append_wake "$state" stale 's:fm-task' 'stale: s:fm-task' || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out1" 2> "$dir/drain-one.err" &
  pid1=$!
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out2" 2> "$dir/drain-two.err" &
  pid2=$!
  wait "$pid1" || fail "first drain failed"
  wait "$pid2" || fail "second drain failed"
  count1=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out1")
  count2=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out2")
  [ "$count1" -eq 3 ] && [ "$count2" -eq 3 ] \
    || fail "unacknowledged concurrent drains did not replay all three records"
  cmp -s "$out1" "$out2" || fail "concurrent pre-ack replays were not deterministic"
  [ -s "$state/.wake-queue" ] || fail "concurrent drains consumed records before acknowledgement"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/drain-two.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/drain-two.err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "concurrent replay omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "concurrent replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledgement did not consume replayed records"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out1" 2>/dev/null || fail "post-acknowledgement drain failed"
  leftover=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out1")
  [ "$leftover" -eq 0 ] || fail "acknowledged records replayed again"
  pass "concurrent drains replay until one post-handling acknowledgement consumes records"
}

# A drain read through a filter must not authorize an acknowledgement, whichever
# end of the output the filter would have cut.
test_filtered_drain_refuses_acknowledgement() {
  local dir state out err sequence generation filter rc
  dir=$(make_case filtered-drain)
  state="$dir/state"
  out="$dir/drain.out"
  err="$dir/drain.err"
  append_wake "$state" signal task-a.status "signal: $state/task-a.status" || fail "signal append failed"
  append_wake "$state" stale 's:fm-task' 'stale: s:fm-task' || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "first whole drain failed"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\) .*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \(.*\)$/\1/p' "$err")
  for filter in 'head -1' 'tail -1' 'grep stale'; do
    # shellcheck disable=SC2086 # The filter is a command plus its arguments.
    FM_STATE_OVERRIDE="$state" "$DRAIN" 2> "$err" | $filter > "$out"
    rc=${PIPESTATUS[0]}
    [ "$rc" -eq 5 ] || fail "a drain piped into '$filter' exited $rc instead of refusing"
    [ ! -s "$out" ] || fail "a drain piped into '$filter' still presented rows: $(cat "$out")"
    FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" 2> "$err"
    rc=$?
    [ "$rc" -eq 5 ] || fail "acknowledgement after a drain piped into '$filter' exited $rc instead of refusing"
    grep -F 'full output was not presented' "$err" >/dev/null || fail "refusal did not say why: $(cat "$err")"
    [ "$(awk 'END { print NR }' "$state/.wake-queue")" -eq 2 ] || fail "a refused acknowledgement consumed rows"
  done
  ( FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out"; echo "$?" > "$dir/inherited.rc" ) 2>&1 | cat > "$err"
  [ "$(cat "$dir/inherited.rc")" -eq 0 ] || fail "a drain under an inherited stderr pipe was refused: $(cat "$err")"
  [ "$(awk -F '\t' 'NF == 5' "$out" | wc -l)" -eq 2 ] || fail "a drain under an inherited stderr pipe lost rows: $(cat "$out")"

  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2> "$err") || fail "a captured whole drain was refused: $(cat "$err")"
  [ "$(printf '%s\n' "$out" | awk -F '\t' 'NF == 5' | wc -l)" -eq 2 ] || fail "the whole drain lost rows: $out"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\) .*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \(.*\)$/\1/p' "$err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "acknowledgement after a whole presentation was refused"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledgement after a whole presentation consumed nothing"
  pass "a filtered drain presents nothing and blocks acknowledgement until a whole presentation"
}

test_drain_dedupes_obvious_duplicates() {
  local dir state out count
  dir=$(make_case dedupe)
  state="$dir/state"
  out="$dir/drain.out"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "first heartbeat append failed"
  append_wake "$state" signal task.status "signal: $state/task.status" || fail "first signal append failed"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "second heartbeat append failed"
  append_wake "$state" signal task.status "signal: $state/task.status $state/task.turn-ended" || fail "second signal append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "dedupe drain failed"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out")
  [ "$count" -eq 2 ] || fail "expected 2 deduped records, got $count"
  grep "$(printf '\theartbeat\theartbeat\theartbeat')" "$out" >/dev/null || fail "heartbeat was not preserved"
  grep "$(printf '\tsignal\ttask.status\t')" "$out" | grep -F "$state/task.turn-ended" >/dev/null || fail "latest signal payload was not preserved"
  pass "drain collapses obvious duplicate heartbeat and signal records"
}

test_drain_presents_every_distinct_check_payload() {
  local dir state out err count sequence generation
  dir=$(make_case check-distinct)
  state="$dir/state"
  out="$dir/drain.out"
  err="$dir/drain.err"
  append_wake "$state" check task.check.sh 'check: task.check.sh: payload one' || fail "first check append failed"
  append_wake "$state" check task.check.sh 'check: task.check.sh: payload two' || fail "second check append failed"
  append_wake "$state" check task.check.sh 'check: task.check.sh: payload two' || fail "repeat check append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "distinct check drain failed"
  count=$(awk -F '\t' 'NF == 5 && $3 == "check" { count++ } END { print count + 0 }' "$out")
  [ "$count" -eq 2 ] || fail "expected 2 check records (identical collapsed, distinct kept), got $count"
  grep -F 'payload one' "$out" >/dev/null || fail "earlier distinct check payload was hidden before acknowledgement"
  grep -F 'payload two' "$out" >/dev/null || fail "later check payload was not presented"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "drain did not print its acknowledgement command"
  pass "drain presents every distinct check payload and collapses only identical ones"
}

# The drain runs at the top of every wake-handling turn, so it also asserts
# watcher liveness via fm-guard.sh: a lapsed re-arm chain then surfaces even on a
# plain drain-and-handle turn that runs no other supervision script. It must warn
# when work is in flight with no live watcher, and stay silent right after a
# normal fire from a live watcher with a fresh beacon, so it never false-alarms.
test_drain_asserts_watcher_liveness() {
  local dir state err identity
  dir=$(make_case drain-liveness)
  state="$dir/state"
  err="$dir/drain.err"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || fail "drain failed while asserting liveness"
  grep -F 'WATCHER DOWN' "$err" >/dev/null || fail "drain did not surface the watcher-down banner with work in flight and no live watcher"
  : > "$err"
  identity=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$$") \
    || fail "could not identify the live watcher fixture"
  mkdir "$state/.watch.lock"
  printf '%s\n' "$$" > "$state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$state/.watch.lock/fm-home"
  printf '%s\n' "$WATCH" > "$state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$state/.watch.lock/pid-identity"
  touch "$state/.last-watcher-beat"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_GUARD_GRACE=300 "$DRAIN" >/dev/null 2> "$err" \
    || fail "drain failed with a live watcher and fresh beacon"
  if grep -F 'WATCHER DOWN' "$err" >/dev/null; then
    fail "drain false-alarmed with a live watcher and fresh beacon"
  fi
  pass "drain asserts watcher liveness: warns on a lapse, stays silent for a live watcher with a fresh beacon"
}

test_secondmate_foreign_queue_stall_tracks_progress_and_alerts_once() {
  local dir state sub fakebin out row_before row_after stall_count real_date
  dir=$(make_case secondmate-foreign-stall)
  state="$dir/state"
  sub="$dir/secondmate"
  mkdir -p "$sub/state" "$sub/data" "$sub/bin"
  printf '# Firstmate\n' > "$sub/AGENTS.md"
  printf 'mate\n' > "$sub/.fm-secondmate-home"
  printf 'window=firstmate:fm-mate\nkind=secondmate\nharness=claude\nbackend=tmux\nhome=%s\n' \
    "$sub" > "$state/mate.meta"
  # Fork note: the parent watcher's beacon rule (secondmate_supervision_is_alive)
  # still applies - give the fixture mate a fresh home beacon under its clock so
  # the pane-stale scan skips it and only the ported stall detector is measured.
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  real_date=$(command -v date)
  cat > "$fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then
  cat "\${FM_FAKE_NOW_FILE:?}"
else
  exec "$real_date" "\$@"
fi
SH
  chmod +x "$fakebin/date"
  touch_fresh_under_clock "$sub/state/.last-watcher-beat" 1000

  # An already-old row starts an observation interval; its creation time alone
  # cannot produce an alert.
  printf '1000\n' > "$dir/now"
  printf '100\t7\tcheck\trouted\tcheck: routed row\n' > "$sub/state/.wake-queue"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-first.out" 2> "$dir/watch-first.err" || true
  [ ! -s "$state/.wake-queue" ] \
    || fail "the first observation of an old foreign row produced an age-only alert"

  # The oldest sequence advances after more than the threshold. This is healthy
  # drain progress even though the replacement row is itself very old.
  printf '1002\n' > "$dir/now"
  printf '100\t8\tcheck\thealthy\tcheck: healthy progress\n' > "$sub/state/.wake-queue"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-progress.out" 2> "$dir/watch-progress.err" || true
  [ ! -s "$state/.wake-queue" ] \
    || fail "an advancing foreign queue produced a stall alert because its oldest row was old"

  # With no further sequence progress, the same queue must still expose the real
  # failure after the configured interval.
  printf '1004\n' > "$dir/now"
  row_before="$dir/foreign-before"
  row_after="$dir/foreign-after"
  cp "$sub/state/.wake-queue" "$row_before"
  out="$dir/watch-stalled.out"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$out" 2> "$dir/watch-stalled.err" || true
  grep -F 'check: secondmate wake-loop stalled: mate=mate row=8 idle=2s' "$out" >/dev/null \
    || fail "a foreign queue with no progress did not alert: $(cat "$out")"
  stall_count=$(grep -c 'secondmate-wake-loop-mate-' "$state/.wake-queue" || true)
  [ "$stall_count" -eq 1 ] || fail "the stalled episode did not publish exactly one parent notification"
  cmp -s "$row_before" "$sub/state/.wake-queue" \
    || fail "foreign queue row changed during read-only stall detection"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "parent drain failed after the stall notification"
  ack_drain_err "$state" "$dir/drain.err" \
    || fail "parent stall notification could not be acknowledged"

  # Partial draining changes the oldest row, ends the prior no-progress episode,
  # and cannot produce an immediate notification cascade.
  printf '1010\n' > "$dir/now"
  printf '100\t9\tcheck\tnext\tcheck: next row\n' > "$sub/state/.wake-queue"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-next.out" 2> "$dir/watch-next.err" || true
  [ ! -s "$state/.wake-queue" ] \
    || fail "a newly-oldest row cascaded an immediate second alert after progress"
  cp "$sub/state/.wake-queue" "$row_after"
  grep -F $'\t9\t' "$row_after" >/dev/null || fail "foreign queue progress fixture changed during observation"

  # If that new drain position then genuinely stops advancing, it is a new
  # no-progress episode and must remain visible rather than being muted forever.
  printf '1012\n' > "$dir/now"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-refrozen.out" 2> "$dir/watch-refrozen.err" || true
  grep -F 'check: secondmate wake-loop stalled: mate=mate row=9 idle=2s' "$dir/watch-refrozen.out" >/dev/null \
    || fail "a genuine later no-progress episode was hidden after earlier progress"
  stall_count=$(grep -c 'secondmate-wake-loop-mate-' "$state/.wake-queue" || true)
  [ "$stall_count" -eq 1 ] || fail "the later no-progress episode did not publish exactly one notification"
  pass "foreign secondmate queue alerts once per no-progress episode without age-only or cascade noise"
}

test_secondmate_declared_pause_rows_do_not_feed_stall_escalation() {
  local dir state sub fakebin real_date
  dir=$(make_case secondmate-declared-pause-queue)
  state="$dir/state"
  sub="$dir/secondmate"
  mkdir -p "$sub/state"
  printf 'mate\n' > "$sub/.fm-secondmate-home"
  printf 'window=firstmate:fm-mate\nkind=secondmate\nhome=%s\n' "$sub" > "$state/mate.meta"
  # Fork note: the parent watcher's beacon rule (secondmate_supervision_is_alive)
  # still applies - give the fixture mate a fresh home beacon under its clock so
  # the pane-stale scan skips it and only the ported stall detector is measured.
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  real_date=$(command -v date)
  cat > "$fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then
  cat "\${FM_FAKE_NOW_FILE:?}"
else
  exec "$real_date" "\$@"
fi
SH
  chmod +x "$fakebin/date"
  touch_fresh_under_clock "$sub/state/.last-watcher-beat" 1000
  cat > "$sub/state/.wake-queue" <<'EOF'
100	7	stale	fleet:w2:p4	stale: fleet:w2:p4 (paused 3613s, awaiting external - declared paused)
100	8	stale	fleet:w2:p3	stale: fleet:w2:p3 (paused 3615s, awaiting external - declared pause, rechecked on a long cadence not a wedge)
EOF
  printf '1000\n' > "$dir/now"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-first.out" 2> "$dir/watch-first.err" || true
  printf '5000\n' > "$dir/now"
  touch_fresh_under_clock "$sub/state/.last-watcher-beat" 5000
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-second.out" 2> "$dir/watch-second.err" || true
  [ ! -s "$state/.wake-queue" ] \
    || fail "declared external-wait rows fed the secondmate wake-loop escalation"
  ! grep -F 'secondmate wake-loop stalled' "$dir/watch-first.out" "$dir/watch-second.out" >/dev/null \
    || fail "a declared external wait was mislabeled as a stalled wake loop"
  pass "declared external-wait pause rows do not feed secondmate wake-loop escalation"
}

# A retired mate reprovisioned under the same task id gets a fresh home, so its
# wake-queue sequence restarts from scratch and can land on the very position the
# parent last recorded for the retired generation. Those are different rows in
# different queue generations, not the continuation of the previous generation's
# no-progress interval: inheriting that interval fires a wake-loop stall against
# a queue the mate has only just created.
test_secondmate_reprovisioned_queue_starts_a_fresh_interval() {
  local dir state sub fakebin real_date
  dir=$(make_case secondmate-reprovisioned-queue)
  state="$dir/state"
  sub="$dir/secondmate"
  mkdir -p "$sub/state"
  printf 'mate\n' > "$sub/.fm-secondmate-home"
  printf 'window=firstmate:fm-mate\nkind=secondmate\nharness=claude\nbackend=tmux\nhome=%s\n' \
    "$sub" > "$state/mate.meta"
  # Fork note: the parent watcher's beacon rule (secondmate_supervision_is_alive)
  # still applies - give the fixture mate a fresh home beacon under its clock so
  # the pane-stale scan skips it and only the ported stall detector is measured.
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  real_date=$(command -v date)
  cat > "$fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then
  cat "\${FM_FAKE_NOW_FILE:?}"
else
  exec "$real_date" "\$@"
fi
SH
  chmod +x "$fakebin/date"
  touch_fresh_under_clock "$sub/state/.last-watcher-beat" 1000

  # The retired generation's last observation records sequence 9.
  printf '1000\n' > "$dir/now"
  printf '100\t9\tcheck\told\tcheck: retired generation row\n' > "$sub/state/.wake-queue"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-old.out" 2> "$dir/watch-old.err" || true
  [ ! -s "$state/.wake-queue" ] || fail "the first observation of the retired generation alerted"

  # Reprovisioning under the same task id restarts the sequence on 9 again, long
  # after the recorded observation. That first sight of the new queue cannot
  # inherit the old generation's idle interval.
  printf '1010\n' > "$dir/now"
  printf '200\t9\tcheck\tregen\tcheck: reprovisioned row\n' > "$sub/state/.wake-queue"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-regen.out" 2> "$dir/watch-regen.err" || true
  [ ! -s "$state/.wake-queue" ] \
    || fail "a reprovisioned queue generation inherited the retired generation's idle interval and alerted"

  # The restarted generation still earns its own honest no-progress episode.
  printf '1012\n' > "$dir/now"
  PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW='firstmate:fm-mate' \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-regen-frozen.out" 2> "$dir/watch-regen-frozen.err" || true
  grep -F 'check: secondmate wake-loop stalled: mate=mate row=9 idle=2s' "$dir/watch-regen-frozen.out" >/dev/null \
    || fail "a frozen reprovisioned queue generation was hidden: $(cat "$dir/watch-regen-frozen.out")"
  pass "a reprovisioned queue generation starts a fresh no-progress interval"
}

# A healthy mate drains its wake queue BETWEEN turns, not inside one, so a queue
# that has not advanced while the mate is provably mid-turn is not a stalled wake
# loop - it is the normal state of a busy mate, and the measured false alarms
# (ages 63s, 75s, 70s) all landed here. The active-turn gate must DEFER that
# escalation, not cancel it: the same frozen queue still has to surface once the
# turn ends.
test_secondmate_active_turn_defers_stall_until_the_turn_ends() {
  local dir state sub fakebin stall_count
  dir=$(make_case secondmate-active-turn)
  state="$dir/state"
  sub="$dir/secondmate"
  mkdir -p "$sub/state"
  printf 'mate\n' > "$sub/.fm-secondmate-home"
  printf 'window=firstmate:fm-mate\nkind=secondmate\nharness=claude\nbackend=tmux\nhome=%s\n' \
    "$sub" > "$state/mate.meta"
  # Fork note: the parent watcher's beacon rule (secondmate_supervision_is_alive)
  # still applies - give the fixture mate a fresh home beacon under its clock so
  # the pane-stale scan skips it and only the ported stall detector is measured.
  touch "$sub/state/.last-watcher-beat"
  printf '%s\t7\tcheck\trouted\tcheck: routed row\n' "$(( $(date +%s) - 10 ))" \
    > "$sub/state/.wake-queue"
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s\n' 'firstmate:fm-mate' ;;
  capture-pane) printf 'working\n' ;;
  display-message) printf '0\n' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$fakebin/tmux"
  "$ROOT/bin/fm-busy-event.sh" arm "$state" mate >/dev/null \
    || fail "could not arm the mate's busy contract"

  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 \
    FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 4 \
    > "$dir/watch-busy.out" 2> "$dir/watch-busy.err" || true
  ! grep -F 'secondmate wake-loop stalled' "$dir/watch-busy.out" >/dev/null \
    || fail "a mate inside an active turn was escalated as a stalled wake loop: $(cat "$dir/watch-busy.out")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "a mate inside an active turn published a durable stall notification"

  "$ROOT/bin/fm-busy-event.sh" apply "$state" mate idle --current-gen \
    --source claude-hook --event stop >/dev/null \
    || fail "could not end the mate's turn"
  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 \
    FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 4 \
    > "$dir/watch-idle.out" 2> "$dir/watch-idle.err" || true
  grep -F 'check: secondmate wake-loop stalled: mate=mate row=7' "$dir/watch-idle.out" >/dev/null \
    || fail "the same frozen queue stayed hidden after the turn ended: $(cat "$dir/watch-idle.out")"
  stall_count=$(grep -c 'secondmate-wake-loop-mate-' "$state/.wake-queue" || true)
  [ "$stall_count" -eq 1 ] || fail "the deferred episode did not publish exactly one notification"
  pass "an active turn defers the secondmate stall escalation without cancelling it"
}

test_secondmate_stall_marker_rejects_symlink() {
  local dir state sub fakebin marker outside expected epoch
  dir=$(make_case secondmate-stall-marker-symlink)
  state="$dir/state"
  sub="$dir/secondmate"
  mkdir -p "$sub/state"
  printf 'mate\n' > "$sub/.fm-secondmate-home"
  printf 'window=firstmate:fm-mate\nkind=secondmate\nhome=%s\n' "$sub" > "$state/mate.meta"
  # Fork note: the parent watcher's beacon rule (secondmate_supervision_is_alive)
  # still applies - give the fixture mate a fresh home beacon under its clock so
  # the pane-stale scan skips it and only the ported stall detector is measured.
  touch "$sub/state/.last-watcher-beat"
  epoch=$(( $(date +%s) - 10 ))
  printf '%s\t7\tcheck\trouted\tcheck: routed row\n' "$epoch" > "$sub/state/.wake-queue"
  outside="$dir/outside"
  expected='must remain unchanged'
  printf '%s\n' "$expected" > "$outside"
  marker="$state/.secondmate-wake-stall-mate"
  printf '%s\t%s-7\n' "$(( $(date +%s) - 2 ))" "$epoch" > "$state/.secondmate-wake-progress-mate"
  ln -s "$outside" "$marker"
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s\n' 'firstmate:fm-mate' ;;
  capture-pane) : ;;
  display-message) printf '0\n' ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$fakebin/tmux"

  PATH="$fakebin:$PATH" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$state" FM_SECONDMATE_WAKE_STALL_SECS=1 FM_POLL=1 \
    FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 2 \
    > "$dir/watch.out" 2> "$dir/watch.err" || true
  [ "$(cat "$outside")" = "$expected" ] || fail "stall marker write followed an unsafe symlink"
  [ -L "$marker" ] || fail "stall marker write replaced rather than rejected an unsafe path"
  [ ! -s "$state/.wake-queue" ] || fail "unsafe stall marker path still published a parent notification"
  pass "secondmate stall markers reject symlinks without touching their targets"
}

# A main-owned durable wake row that no main drain has presented past
# FM_MAIN_WAKE_UNDELIVERED_ALARM_SECS is the queue-layer wedge behind the
# suppressed-notification class of incidents: the watcher raises one active
# wedge alert per oldest-row episode, strictly read-only, and stays silent
# while state/.afk hands delivery to the away daemon.
test_watcher_alarms_once_on_undelivered_main_wake_rows() {
  local dir state fakebin real_date
  dir=$(make_case main-wake-undelivered)
  state="$dir/state"
  fakebin="$dir/fakebin"
  real_date=$(command -v date)
  cat > "$fakebin/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ]; then
  cat "\${FM_FAKE_NOW_FILE:?}"
else
  exec "$real_date" "\$@"
fi
SH
  chmod +x "$fakebin/date"
  : > "$dir/alarm.log"

  checkpoint() {  # <now>
    printf '%s\n' "$1" > "$dir/now"
    PATH="$fakebin:$PATH" FM_FAKE_NOW_FILE="$dir/now" FM_HOME="$dir" FM_ROOT_OVERRIDE="$ROOT" \
      FM_STATE_OVERRIDE="$state" FM_MAIN_WAKE_UNDELIVERED_ALARM_SECS=60 \
      FM_WEDGE_ALARM_LOG="$dir/alarm.log" FM_WEDGE_ALARM_CHANNEL=herdr \
      FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 1 > "$dir/watch-$1.out" 2> "$dir/watch-$1.err" || true
  }

  # An old main-owned row alarms exactly once, naming its sequence and age,
  # and the durable queue it observed is never rewritten.
  printf '100\t7\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  cp "$state/.wake-queue" "$dir/queue-before"
  checkpoint 1000
  [ "$(wc -l < "$dir/alarm.log")" -eq 1 ] \
    || fail "an old main-owned wake row did not raise exactly one alarm: $(cat "$dir/alarm.log")"
  grep -F $'herdr\t' "$dir/alarm.log" >/dev/null \
    || fail "the alarm did not route through the configured channel: $(cat "$dir/alarm.log")"
  grep -F 'seq 7' "$dir/alarm.log" >/dev/null \
    || fail "the alarm did not name the undelivered row: $(cat "$dir/alarm.log")"
  grep -F '900' "$dir/alarm.log" >/dev/null \
    || fail "the alarm did not name the row's undelivered age: $(cat "$dir/alarm.log")"
  cmp -s "$dir/queue-before" "$state/.wake-queue" \
    || fail "the undelivered-row alarm rewrote the durable queue"

  # The same oldest row must not re-alarm while its episode is open.
  checkpoint 1100
  [ "$(wc -l < "$dir/alarm.log")" -eq 1 ] \
    || fail "the same undelivered row re-alarmed inside one episode: $(cat "$dir/alarm.log")"

  # A young row is no wedge, and the prior episode's marker retires with it.
  printf '1090\t8\tsignal\ttask-b.status\tsignal: task-b\n' > "$state/.wake-queue"
  checkpoint 1100
  [ "$(wc -l < "$dir/alarm.log")" -eq 1 ] \
    || fail "a young main-owned row raised an alarm: $(cat "$dir/alarm.log")"
  [ ! -e "$state/.main-wake-undelivered" ] \
    || fail "the episode marker survived its row leaving the oldest slot"

  # A different old row becoming the oldest is a new episode: one more alarm.
  printf '50\t9\tsignal\ttask-c.status\tsignal: task-c\n' > "$state/.wake-queue"
  checkpoint 1100
  [ "$(wc -l < "$dir/alarm.log")" -eq 2 ] \
    || fail "a newly-oldest undelivered row did not open a second episode: $(cat "$dir/alarm.log")"
  grep -F 'seq 9' "$dir/alarm.log" >/dev/null \
    || fail "the second alarm did not name its row: $(cat "$dir/alarm.log")"

  # While state/.afk exists the away daemon owns delivery and carries its own
  # wedge alarm, so the watcher stays silent.
  : > "$state/.afk"
  checkpoint 1100
  [ "$(wc -l < "$dir/alarm.log")" -eq 2 ] \
    || fail "the watcher alarmed while the away daemon owns delivery: $(cat "$dir/alarm.log")"
  rm -f "$state/.afk"

  # A row reserved by a live branch grant is not main-owned, so it cannot feed
  # this alarm; the second episode's marker retires too.
  printf 'fm-branch-eligible-owner-v1\n%s\n%s\n%s\n' \
    "$$" "$(fm_test_pid_identity "$$")" gen-main-undelivered > "$state/.branch-eligible-owner"
  printf '10\n' > "$state/.branch-eligible-rows"
  printf '10\t10\tsignal\ttask-d.status\tsignal: task-d\n' > "$state/.wake-queue"
  checkpoint 1100
  [ "$(wc -l < "$dir/alarm.log")" -eq 2 ] \
    || fail "a branch-granted row counted as undelivered for main: $(cat "$dir/alarm.log")"
  [ ! -e "$state/.main-wake-undelivered" ] \
    || fail "the episode marker survived the queue losing its last main-owned row"
  rm -f "$state/.branch-eligible-owner" "$state/.branch-eligible-rows"

  pass "watcher alarms once per undelivered main-wake episode, read-only, afk-and-grant aware"
}

test_structural_signal_enrichment_preserves_raw_rows() {
  local dir state out expected actual annotation_count outside perl_bin
  dir=$(make_case enrichment)
  state="$dir/state"
  out="$dir/drain.out"
  expected="$dir/expected.out"
  actual="$dir/actual.out"
  outside="$dir/outside-secret"
  printf 'working: first\n\ndone: latest event\n' > "$state/task.status"
  printf 'working: old turn-end context\n' > "$state/turn-only.status"
  printf 'must-not-be-read\n' > "$outside"
  ln -s "$outside" "$state/escape.status"
  perl_bin=$(command -v perl) || fail "perl is required for safe status reads"
  cat > "$dir/fakebin/perl" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -MFcntl=:DEFAULT ]; then
  for arg in "$@"; do
    if [ "$arg" = "${FM_WAKE_ENRICH_SWAP_PATH:-}" ]; then
      rm -f "$arg"
      ln -s "$FM_WAKE_ENRICH_SWAP_TARGET" "$arg"
      break
    fi
  done
fi
exec "$FM_WAKE_ENRICH_REAL_PERL" "$@"
SH
  chmod +x "$dir/fakebin/perl"

  append_wake "$state" signal task.status "signal: $outside" || fail "direct status wake append failed"
  append_wake "$state" signal task.turn-ended "signal: $outside" || fail "coalesced turn-end wake append failed"
  append_wake "$state" signal turn-only.turn-ended "signal: $outside" || fail "bare turn-end wake append failed"
  append_wake "$state" signal escape.status "signal: $outside" || fail "symlink status wake append failed"
  append_wake "$state" signal arbitrary-key "signal: $outside" || fail "non-status signal wake append failed"
  append_wake "$state" check task.check.sh "check: complete payload" || fail "check wake append failed"
  append_wake "$state" stale test:fm-task "stale: test:fm-task" || fail "stale wake append failed"
  append_wake "$state" heartbeat heartbeat heartbeat || fail "heartbeat wake append failed"

  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_print_deduped "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state/.wake-queue" > "$expected"
  if PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_WAKE_ENRICH_SWAP_PATH="$state/task.status" \
    FM_WAKE_ENRICH_SWAP_TARGET="$outside" FM_WAKE_ENRICH_REAL_PERL="$perl_bin" "$DRAIN" > "$out" 2>/dev/null; then
    fail "structural enrichment drain did not fail closed after the status-file swap"
  fi
  awk -F '\t' 'NF == 5 { print }' "$out" > "$actual"
  cmp -s "$expected" "$actual" || fail "enrichment changed or reordered an authoritative raw row"

  annotation_count=$(grep -c '^wake annotation:' "$out" || true)
  [ "$annotation_count" -eq 0 ] || fail "the failed status snapshot produced annotations"
  if grep -E '^wake annotation:.*: task\.status:' "$out" >/dev/null; then
    fail "replaced status file produced an annotation"
  fi
  if grep -F 'must-not-be-read' "$out" >/dev/null; then
    fail "drain trusted a payload path or followed an out-of-state status symlink"
  fi
  [ -s "$state/.wake-queue" ] || fail "the failed-closed enrichment consumed durable wake rows"
  rm "$state/task.status"
  printf 'working: first\n\ndone: latest event\n' > "$state/task.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2>/dev/null || fail "ordinary structural enrichment failed"
  awk -F '\t' 'NF == 5 { print }' "$out" > "$actual"
  cmp -s "$expected" "$actual" || fail "ordinary enrichment changed an authoritative raw row"
  grep -F 'latest wake-EVENT observed at drain, not current state; historical / not necessarily the triggering event: turn-only.status:' "$out" >/dev/null \
    || fail "bare turn-end mapping did not carry the historical warning"
  pass "structural signal enrichment fails closed on a status-file swap without consuming durable rows"
}

test_enrichment_preserves_all_unread_lines_and_status_file_failures() {
  local dir state out i raw_count expected
  dir=$(make_case complete-enrichment)
  state="$dir/state"
  out="$dir/drain.out"
  awk 'BEGIN { printf "done: "; for (i = 0; i < 20000; i++) printf "x"; printf "\n" }' > "$state/huge.status"
  append_wake "$state" signal huge.status "signal: huge" || fail "huge status wake append failed"
  i=1
  while [ "$i" -le 8 ]; do
    awk -v n="$i" 'BEGIN { printf "working-%d: ", n; for (j = 0; j < 3000; j++) printf "y"; printf "\n" }' > "$state/many-$i.status"
    append_wake "$state" signal "many-$i.status" "signal: many-$i" || fail "many-status wake append failed"
    i=$((i + 1))
  done
  : > "$state/empty.status"
  append_wake "$state" signal empty.status "signal: empty" || fail "empty status wake append failed"
  append_wake "$state" signal missing.status "signal: missing" || fail "missing status wake append failed"
  mkdir "$state/malformed.status"
  append_wake "$state" signal malformed.status "signal: malformed" || fail "malformed status wake append failed"
  printf 'done: unreadable\n' > "$state/unreadable.status"
  chmod 000 "$state/unreadable.status"
  append_wake "$state" signal unreadable.status "signal: unreadable" || fail "unreadable status wake append failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "complete enrichment drain failed"
  raw_count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$out")
  [ "$raw_count" -eq 13 ] || fail "missing, unreadable, malformed, empty, or oversized status input hid a raw row"

  expected="wake annotation: latest wake-EVENT observed at drain, not current state: huge.status: $(cat "$state/huge.status")"
  grep -Fx "$expected" "$out" >/dev/null \
    || fail "the oversized unread status line was truncated or omitted"
  i=1
  while [ "$i" -le 8 ]; do
    expected="wake annotation: latest wake-EVENT observed at drain, not current state: many-$i.status: $(cat "$state/many-$i.status")"
    grep -Fx "$expected" "$out" >/dev/null \
      || fail "readable status many-$i was truncated or omitted"
    i=$((i + 1))
  done
  if grep -E '^wake annotation:.*(truncated|omitted)' "$out" >/dev/null; then
    fail "complete unread annotation output still reported dropped content"
  fi
  if grep -E ': (empty|missing|malformed|unreadable)\.status:' "$out" >/dev/null; then
    fail "missing, unreadable, malformed, or empty status file produced an annotation"
  fi
  pass "every readable unread status line is annotated in full while invalid status files preserve their raw wakes"
}

wait_for_file_text() {  # <file> <fixed-text>
  local file=$1 expected=$2 i=0
  while [ "$i" -lt 100 ]; do
    grep -F "$expected" "$file" >/dev/null 2>&1 && return 0
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

test_slow_annotation_does_not_block_append_and_deleted_file_fails_closed() {
  local dir state out1 out2 pid
  dir=$(make_case slow-annotation)
  state="$dir/state"
  out1="$dir/drain-one.out"
  out2="$dir/drain-two.out"
  printf 'done: disappears before bounded read\n' > "$state/slow.status"
  append_wake "$state" signal slow.status "signal: slow" || fail "slow status wake append failed"

  FM_STATE_OVERRIDE="$state" FM_WAKE_ENRICH_TEST_DELAY=3 "$DRAIN" > "$out1" &
  pid=$!
  wait_for_file_text "$out1" "$(printf '\tsignal\tslow.status\t')" \
    || { kill "$pid" 2>/dev/null || true; fail "slow drain did not commit its raw row"; }
  printf 'done: appended while first drain annotates\n' > "$state/next.status"
  append_wake "$state" signal next.status "signal: next" || fail "append blocked or failed during annotation"
  kill -0 "$pid" 2>/dev/null || fail "slow annotation finished before the concurrent append proved lock independence"
  rm -f "$state/slow.status"
  if wait "$pid"; then
    fail "deleted status file did not make status presentation fail closed"
  fi
  grep -F "$(printf '\tsignal\tslow.status\t')" "$out1" >/dev/null || fail "deleted status file hid the committed raw row"
  if grep -F ': slow.status:' "$out1" >/dev/null; then
    fail "status deleted during annotation still produced an annotation"
  fi
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out2" || fail "follow-up drain after concurrent append failed"
  grep -F "$(printf '\tsignal\tnext.status\t')" "$out2" >/dev/null || fail "concurrent append was not left for the next drain"
  pass "slow annotation releases the append lock and a deleted status file fails closed for retry"
}

test_wake_publish_requires_atomic_recovery_evidence() {
  local dir state fakebin real_mv rc out
  dir=$(make_case wake-publish-recovery-evidence)
  state="$dir/state"
  fakebin="$dir/fakebin"
  real_mv=$(command -v mv) || fail "could not locate mv for recovery publication fixture"
  printf 'pending:handling:existing\n' > "$state/.watcher-down"
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_PUBLISH_MARKER:-}" ]; then
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$fakebin/mv"

  set +e
  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" FM_TEST_PUBLISH_MARKER="$state/.watcher-down" \
    append_wake "$state" signal task.status "signal: publish failure"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "recovery publication failure allowed wake append to succeed"
  [ "$(cat "$state/.watcher-down")" = 'pending:handling:existing' ] \
    || fail "failed atomic publication erased existing recovery evidence"
  [ ! -s "$state/.wake-queue" ] \
    || fail "wake became durable before its recovery evidence"

  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" \
    append_wake "$state" signal task.status "signal: recovered retry" \
    || fail "wake retry did not publish durable recovery evidence"
  out="$dir/drain.out"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" \
    || fail "wake retry did not drain"
  grep -F "signal: recovered retry" "$out" >/dev/null \
    || fail "retried wake was not recovered by the durable drain"
  pass "wake append publishes atomic recovery evidence before durable rows"
}

test_legacy_generationless_wake_is_adopted() {
  local dir state row sequence generation
  dir=$(make_case legacy-generationless-wake)
  state="$dir/state"
  row=$(printf '1700000000\t7\tcheck\tlegacy-process-event\tcheck: legacy process-event')
  printf '%s\n' "$row" > "$state/.wake-queue"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" \
    || fail "generation-less legacy wake could not be adopted"
  grep -F "$row" "$dir/first.out" >/dev/null \
    || fail "adopted legacy wake was not presented"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/first.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/first.err")
  [ "$sequence" = 7 ] && [ -n "$generation" ] \
    || fail "legacy wake adoption omitted its generation-bound acknowledgement"
  [ "$(cat "$state/.watcher-down" 2>/dev/null || true)" = "pending:handling:$generation" ] \
    || fail "legacy wake was not adopted into durable handling recovery"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replay.out" 2> "$dir/replay.err" \
    || fail "unacknowledged adopted wake could not be re-drained"
  grep -F "$row" "$dir/replay.out" >/dev/null \
    || fail "unacknowledged adopted wake was lost"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" \
    || fail "adopted legacy wake could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged legacy wake remained queued"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/after-ack.out" 2> "$dir/after-ack.err" \
    || fail "post-acknowledgement legacy drain failed"
  ! grep -F "$row" "$dir/after-ack.out" >/dev/null \
    || fail "acknowledged legacy wake was consumed more than once"
  pass "wake drain: generation-less legacy wakes are adopted and acknowledged"
}

# Pin the recovery acknowledgement contract from docs/watcher-continuity.md at
# the queue-library boundary.
test_stale_recovery_generation_cannot_touch_a_newer_episode() {
  local dir state first_err replay_err sequence generation handling_marker
  local newer_marker newer_sequence newer_generation rc
  dir=$(make_case stale-recovery-generation)
  state="$dir/state"

  append_wake "$state" check first 'check: first generation' \
    || fail "first generation wake append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" \
    || fail "first generation drain failed"
  first_err="$dir/first.err"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$first_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$first_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "first drain did not emit a generation-bound acknowledgement"

  append_wake "$state" check second 'check: same episode' \
    || fail "first same-episode wake append failed"
  append_wake "$state" check third 'check: same episode again' \
    || fail "second same-episode wake append failed"
  handling_marker=$(cat "$state/.watcher-down")
  [ "${handling_marker##*:}" = "$generation" ] \
    || fail "repeated publications replaced the outstanding recovery generation"

  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" > "$dir/handled-ack.out" 2> "$dir/handled-ack.err" \
    || fail "a publication during handling invalidated the printed acknowledgement"
  ! grep "$(printf '\tcheck\tfirst\t')" "$state/.wake-queue" >/dev/null \
    || fail "the handled row was not consumed"
  grep "$(printf '\tcheck\tsecond\t')" "$state/.wake-queue" >/dev/null \
    || fail "a row above the acknowledged sequence was consumed"
  grep "$(printf '\tcheck\tthird\t')" "$state/.wake-queue" >/dev/null \
    || fail "the second row above the acknowledged sequence was consumed"
  case "$(cat "$state/.watcher-down")" in
    pending:*) ;;
    *) fail "an episode with rows still queued was retired" ;;
  esac

  # Retire that episode, then let a genuinely newer one open.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/replay.out" 2> "$dir/replay.err" \
    || fail "remaining wake could not be re-drained"
  replay_err="$dir/replay.err"
  grep "$(printf '\tcheck\tsecond\t')" "$dir/replay.out" >/dev/null \
    || fail "remaining wake did not re-surface"
  grep "$(printf '\tcheck\tthird\t')" "$dir/replay.out" >/dev/null \
    || fail "second remaining wake did not re-surface"
  newer_sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  newer_generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$newer_sequence" \
    --recovery-generation "$newer_generation" \
    || fail "the handled episode could not be acknowledged"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledgement left durable wakes queued"

  append_wake "$state" check fourth 'check: newer recovery generation' \
    || fail "newer generation wake append failed"
  newer_marker=$(cat "$state/.watcher-down")
  [ "${newer_marker##*:}" != "$generation" ] \
    || fail "a retired episode did not open a new recovery generation"

  rc=0
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" > "$dir/stale-ack.out" 2> "$dir/stale-ack.err" || rc=$?
  [ "$rc" -eq 0 ] \
    || fail "a stale acknowledgement failed instead of degrading safely: $(cat "$dir/stale-ack.err")"
  if ! grep -F 'WAKE_ACK_REQUIRED' "$dir/stale-ack.err" >/dev/null \
    || ! grep -F 're-run' "$dir/stale-ack.err" >/dev/null; then
    fail "a stale acknowledgement did not name its own remedy: $(cat "$dir/stale-ack.err")"
  fi
  [ "$(cat "$state/.watcher-down")" = "$newer_marker" ] \
    || fail "a stale acknowledgement retired the newer recovery episode"
  grep "$(printf '\tcheck\tfourth\t')" "$state/.wake-queue" >/dev/null \
    || fail "a stale acknowledgement consumed the newer durable wake"
  pass "wake drain: a stale acknowledgement cannot retire or consume a newer recovery episode"
}

test_recovery_ack_failure_is_reported() {
  local dir state fakebin real_mv rc generation
  dir=$(make_case recovery-ack-failure)
  state="$dir/state"
  fakebin="$dir/fakebin"
  real_mv=$(command -v mv) || fail "could not locate mv for recovery acknowledgement fixture"
  printf 'pending:handling:fixture\n' > "$state/.watcher-down"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/initial.out" 2> "$dir/initial.err" \
    || fail "initial recovery drain failed"
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through 0 --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/initial.err")
  [ -n "$generation" ] || fail "initial recovery drain omitted its generation"
  cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_ACK_MARKER:-}" ]; then
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$fakebin/mv"

  set +e
  PATH="$fakebin:$PATH" FM_TEST_REAL_MV="$real_mv" FM_TEST_ACK_MARKER="$state/.watcher-down" \
    FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 0 --recovery-generation "$generation" \
      > "$dir/drain.out" 2> "$dir/drain.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "recovery acknowledgement failure was reported as success"
  grep -F 'recovery episode could not be retired safely' "$dir/drain.err" >/dev/null \
    || fail "recovery acknowledgement failure had no explicit diagnostic"
  grep -F 'WAKE_ACK_REQUIRED' "$dir/drain.err" >/dev/null \
    || fail "recovery acknowledgement failure did not name its own remedy"
  [ "$(cat "$state/.watcher-down")" = "pending:handling:$generation" ] \
    || fail "failed acknowledgement corrupted the pending recovery marker"

  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through 0 --recovery-generation "$generation" \
    > "$dir/retry.out" 2> "$dir/retry.err" \
    || fail "recovery acknowledgement did not succeed on retry"
  [ "$(cat "$state/.watcher-down")" = "acked:handling:$generation" ] \
    || fail "successful retry did not acknowledge pending recovery state"
  pass "wake drain: recovery acknowledgement failures are explicit and retryable"
}

test_interruption_before_and_after_raw_commit() {
  local dir state before_out after_out replay_out empty_out pid rc count i sequence generation
  dir=$(make_case interruption)
  state="$dir/state"
  before_out="$dir/before.out"
  after_out="$dir/after.out"
  replay_out="$dir/replay.out"
  empty_out="$dir/empty.out"
  printf 'done: interruption fixture\n' > "$state/task.status"
  append_wake "$state" signal task.status "signal: task" || fail "pre-commit interruption wake append failed"

  FM_STATE_OVERRIDE="$state" FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT=5 "$DRAIN" > "$before_out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -e "$state/.wake-queue.lock" ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$state/.wake-queue.lock" ] || { kill "$pid" 2>/dev/null || true; fail "pre-commit drain never entered its serialized read boundary"; }
  kill -TERM "$pid" 2>/dev/null || fail "could not interrupt drain before raw commitment"
  set +e
  wait "$pid"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "pre-commit interruption unexpectedly succeeded"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$dir/replay.err" || fail "restored pre-commit wake did not drain"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$replay_out")
  [ "$count" -eq 1 ] || fail "pre-commit interruption lost or duplicated the durable row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/replay.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/replay.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "pre-commit replay acknowledgement failed"

  append_wake "$state" signal task.status "signal: task after commit" || fail "post-commit interruption wake append failed"
  FM_STATE_OVERRIDE="$state" FM_WAKE_ENRICH_TEST_DELAY=5 "$DRAIN" > "$after_out" &
  pid=$!
  wait_for_file_text "$after_out" "$(printf '\tsignal\ttask.status\t')" \
    || { kill "$pid" 2>/dev/null || true; fail "post-commit drain did not print its raw row"; }
  [ -s "$state/.wake-queue" ] \
    || { kill "$pid" 2>/dev/null || true; fail "post-commit drain consumed its raw row before handling acknowledgement"; }
  kill -TERM "$pid" 2>/dev/null || fail "could not interrupt drain after raw presentation"
  set +e
  wait "$pid"
  set -e
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$empty_out" 2> "$dir/after-replay.err" \
    || fail "drain after post-presentation interruption failed"
  count=$(awk -F '\t' 'NF == 5 { count++ } END { print count + 0 }' "$empty_out")
  [ "$count" -eq 1 ] || fail "interrupted handling did not replay its durable row exactly once"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/after-replay.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/after-replay.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "post-interruption replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged interrupted wake remained durable"
  pass "interruptions preserve durable rows until post-handling acknowledgement"
}

# bin/fm-watch.sh's EXIT trap performs a recovery-marker transition, and a signal
# can fire that trap while an interrupted frame is still inside a marker critical
# section. Waiting there for a lock this same process already holds can never be
# satisfied: the watcher would spin forever, ignore every later signal, and pin
# the durable queue's lock with it. Drive that exact shape - hold the marker lock,
# then run the transitions the EXIT trap uses - and require each to finish.
test_marker_transitions_survive_reentry_from_an_exiting_frame() {
  local dir state rc holder
  dir=$(make_case marker-lock-reentry)
  state="$dir/state"
  printf 'pending:downtime:reentry-generation\n' > "$state/.watcher-down"
  chmod 0600 "$state/.watcher-down"

  set +e
  # shellcheck disable=SC2016 # Expansion belongs to the inner bash, not this shell.
  FM_STATE_OVERRIDE="$state" timeout 20 bash -c '
    . "$1/bin/fm-wake-lib.sh"
    marker="$2/.watcher-down"
    watch_lock="$2/.watch.lock"
    fm_lock_try_acquire "$marker.lock" || exit 20
    fm_lock_try_acquire "$watch_lock" || exit 21
    fm_lock_held_by_self "$marker.lock" || exit 22
    fm_recovery_transition "$marker" release-lock "$watch_lock" downtime || exit 23
    [ ! -e "$watch_lock" ] || exit 24
    fm_lock_held_by_self "$marker.lock" || exit 25
    fm_lock_try_acquire "$watch_lock" || exit 26
    fm_recovery_transition "$marker" release-lock-existing "$watch_lock" || exit 27
    [ ! -e "$watch_lock" ] || exit 28
    fm_recovery_marker_publish "$marker" downtime || exit 29
  ' _ "$ROOT" "$state"
  rc=$?
  set -e
  [ "$rc" -ne 124 ] || fail "a marker transition reentered from an exiting frame deadlocked on its own lock"
  [ "$rc" -eq 0 ] || fail "reentrant marker transitions failed with status $rc"
  case "$(cat "$state/.watcher-down")" in
    pending:downtime:reentry-generation) ;;
    *) fail "reentrant publication lost the outstanding recovery episode: $(cat "$state/.watcher-down")" ;;
  esac

  # The exiting process abandons the marker lock rather than releasing one an
  # outer frame still owns, so the next process reclaims it as a dead owner.
  # shellcheck disable=SC2016 # Expansion belongs to the inner bash, not this shell.
  FM_STATE_OVERRIDE="$state" timeout 20 bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$2/.watcher-down.lock"
    fm_lock_release "$2/.watcher-down.lock"
  ' _ "$ROOT" "$state" || fail "an abandoned marker lock was not reclaimed from its dead owner"

  # Exclusion still holds for everyone else: a LIVE foreign holder is not
  # mistaken for reentry, so the bounded append reports exhaustion rather than
  # writing a durable row behind that holder's back.
  # shellcheck disable=SC2016 # Expansion belongs to the inner bash, not this shell.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2/.watcher-down.lock" || exit 1
    printf ready > "$2/.reentry-holder"
    sleep 30
  ' _ "$ROOT" "$state" &
  holder=$!
  wait_for_file_content "$state/.reentry-holder" || {
    kill "$holder" 2>/dev/null || true
    fail "foreign marker-lock holder never started"
  }
  set +e
  # shellcheck disable=SC2016 # Expansion belongs to the inner bash, not this shell.
  FM_STATE_OVERRIDE="$state" timeout 20 bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_held_by_self "$2/.watcher-down.lock" && exit 30
    fm_wake_append signal reentry.status "signal: bounded append" 3
  ' _ "$ROOT" "$state"
  rc=$?
  set -e
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$rc" -ne 30 ] || fail "a live foreign marker-lock holder was reported as self-held"
  [ "$rc" -eq 3 ] || fail "bounded append did not report marker-lock exhaustion, got status $rc"
  [ ! -s "$state/.wake-queue" ] || fail "a wake became durable while another process held the marker lock"

  pass "recovery-marker transitions reenter safely without breaking exclusion"
}

test_handling_confirmation_is_bounded_by_foreign_marker_lock() {
  local dir state holder rc marker_before
  dir=$(make_case handling-confirmation-lock)
  state="$dir/state"
  printf 'pending:downtime:bounded-generation\n' > "$state/.watcher-down"
  chmod 0600 "$state/.watcher-down"
  marker_before=$(cat "$state/.watcher-down")

  # shellcheck disable=SC2016 # Expansion belongs to the inner bash, not this shell.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    mkdir "$2/.watch.lock" || exit 1
    printf "%s\n" "$BASHPID" > "$2/.watch.lock/pid"
    printf "%s\n" "$3" > "$2/.watch.lock/fm-home"
    printf "%s\n" "$1/bin/fm-watch.sh" > "$2/.watch.lock/watcher-path"
    fm_pid_identity "$BASHPID" > "$2/.watch.lock/pid-identity" || exit 2
    fm_lock_try_acquire "$2/.watcher-down.lock" || exit 3
    printf ready > "$2/.handling-holder"
    while [ ! -e "$2/.release-handling-holder" ]; do sleep 0.05; done
    fm_lock_release "$2/.watcher-down.lock"
    printf released > "$2/.handling-holder-released"
    sleep 30
  ' _ "$ROOT" "$state" "$dir" &
  holder=$!
  wait_for_file_content "$state/.handling-holder" || {
    kill "$holder" 2>/dev/null || true
    fail "foreign handling-confirmation lock holder never started"
  }

  set +e
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" timeout 5 "$ROOT/bin/fm-watch-arm.sh" \
    --handling-delivered bounded-generation --watcher-pid "$holder" >/dev/null 2> "$dir/handling.err"
  rc=$?
  set -e
  [ "$rc" -ne 124 ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "handling confirmation hung behind a live foreign marker-lock holder"
  }
  [ "$rc" -eq 3 ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "bounded handling confirmation reported status $rc instead of marker-lock exhaustion"
  }
  [ "$(cat "$state/.watcher-down")" = "$marker_before" ] || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "handling confirmation modified the recovery marker behind a foreign lock holder"
  }

  : > "$state/.release-handling-holder"
  wait_for_file_content "$state/.handling-holder-released" || {
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    fail "foreign handling-confirmation lock holder did not release its lock"
  }
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" timeout 5 "$ROOT/bin/fm-watch-arm.sh" \
    --handling-delivered bounded-generation --watcher-pid "$holder" >/dev/null 2> "$dir/uncontended.err" \
    || {
      kill "$holder" 2>/dev/null || true
      wait "$holder" 2>/dev/null || true
      fail "ordinary uncontended handling confirmation failed"
    }
  [ "$(cat "$state/.watcher-down")" = "pending:handling:bounded-generation" ] \
    || {
      kill "$holder" 2>/dev/null || true
      wait "$holder" 2>/dev/null || true
      fail "ordinary uncontended handling confirmation did not transition the recovery episode"
    }
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  pass "handling confirmation is bounded without bypassing foreign marker-lock exclusion"
}

# Per-actor consume (docs/omp-supervision-branch.md "Per-actor acknowledgement").
# The core no-swallow property: a branch-scoped drain and ack touch only the
# rows the extension granted, never a main-owned row below the branch's cutoff.
test_branch_actor_scoped_ack_never_swallows_a_main_owned_row() {
  local dir state grant sequence generation
  grant="$ROOT/bin/fm-wake-grant.sh"
  dir=$(make_case branch-actor-scope)
  state="$dir/state"
  append_wake "$state" check "some-poll.check.sh" "check: some-poll" || fail "check append failed"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  append_wake "$state" stale "fm-window" "stale: fm-window" || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" actor-scope || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish actor-scope 2 3 || fail "branch grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch-scoped drain failed: $(cat "$dir/branch.err")"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$dir/branch.out" || fail "branch drain omitted its eligible signal row"
  grep -Fq "$(printf '\tstale\tfm-window\t')" "$dir/branch.out" || fail "branch drain omitted its eligible stale row"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$dir/branch.out" && fail "branch drain presented the main-owned row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/branch.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/branch.err")
  [ "$sequence" = 3 ] || fail "branch ack cutoff must be the max eligible seq (3), got '$sequence'"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "branch-scoped ack failed"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$state/.wake-queue" \
    || fail "branch's scoped ack swallowed the main-owned row (seq 1) below its own cutoff"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$state/.wake-queue" \
    && fail "branch's own eligible signal row was not consumed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed: $(cat "$dir/main.err")"
  [ "$(awk -F '\t' 'NF == 5 { c++ } END { print c + 0 }' "$dir/main.out")" -eq 1 ] \
    || fail "main's later drain should see exactly the one remaining main-owned row: $(cat "$dir/main.out")"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$dir/main.out" || fail "main's later drain lost the main-owned row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/main.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/main.err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" || fail "main's ack failed"
  [ ! -s "$state/.wake-queue" ] || fail "the main-owned row survived main's own ack"
  pass "a branch-actor scoped ack never swallows an unacked main-owned row, and main's later drain sees exactly what remains"
}

# A row already granted to the branch is excluded from a concurrent main drain,
# and main's ack binds only its own presented rows.
test_main_drain_excludes_rows_already_granted_to_branch() {
  local dir state grant sequence generation
  grant="$ROOT/bin/fm-wake-grant.sh"
  dir=$(make_case main-excludes-granted)
  state="$dir/state"
  append_wake "$state" check "some-poll.check.sh" "check: some-poll" || fail "check append failed"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" main-excludes || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish main-excludes 2 || fail "branch grant publication failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" || fail "main drain failed: $(cat "$dir/main.err")"
  grep -Fq "$(printf '\tcheck\tsome-poll.check.sh\t')" "$dir/main.out" || fail "main drain omitted its main-owned row"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$dir/main.out" && fail "main drain presented a branch-granted row"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/main.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/main.err")
  [ "$sequence" = 1 ] || fail "main acknowledgement did not bind only its presented row (seq 1), got '$sequence'"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" || fail "main acknowledgement failed"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$state/.wake-queue" \
    || fail "main acknowledgement consumed the branch-granted row"
  pass "a main drain excludes a branch-granted row and acknowledges only its own presented rows"
}

# The pending-warning condition and what a drain can actually present must name
# the same rows. A row reserved by a live branch grant is invisible to a main
# drain by design, so counting it as "queued for main" told main to run a drain
# that could only print nothing - no row, no acknowledgement command - on every
# guarded command, for as long as the branch held the grant.
test_main_is_never_told_to_drain_rows_only_the_branch_owns() {
  local dir state out err sequence generation
  dir=$(make_case main-not-told-to-drain-branch-rows)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"

  append_wake "$state" stale "fleet:w2:p3" "stale: fleet:w2:p3 (paused, awaiting external)" \
    || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" held-by-branch || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish held-by-branch 1 || fail "branch grant publication failed"

  out="$dir/main-drain.out"
  err="$dir/main-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed: $(cat "$err")"
  ! grep -Fq "$(printf '\tstale\tfleet:w2:p3\t')" "$out" || fail "main drain presented a branch-granted row"
  grep -Fq 'WAKE ROWS HELD BY SUPERVISION BRANCH' "$out" \
    || fail "main drain went silent instead of naming who holds the queued rows"
  ! grep -Fq 'WAKE_ACK_REQUIRED' "$err" || fail "main drain offered an acknowledgement for a row it never presented"
  ! grep -Fq 'queued wakes pending' "$err" \
    || fail "main was told to drain rows only the branch can present"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-held.err" || fail "guard failed while the branch held the rows"
  ! grep -Fq 'queued wakes pending' "$dir/guard-held.err" \
    || fail "guard counted branch-held rows as pending for main"
  grep -Fq 'wake rows held by the live supervision branch' "$dir/guard-held.err" \
    || fail "guard went silent about a non-empty queue instead of naming the branch as its holder"
  grep -Fq 'do not drain them from here' "$dir/guard-held.err" \
    || fail "the held advisory did not say the rows must not be drained from here"
  grep -Fq "$(printf '\tstale\tfleet:w2:p3\t')" "$state/.wake-queue" \
    || fail "the branch-held row must stay durable for its own owner"

  # Disconfirming half: the same row, same kind, same stopped endpoint, with the
  # grant released. Nothing about the row makes it unpresentable - only the
  # live grant did - so main now presents it with an executable acknowledgement.
  FM_STATE_OVERRIDE="$state" "$GRANT" release held-by-branch || fail "branch grant release failed"
  out="$dir/main-drain-after.out"
  err="$dir/main-drain-after.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed after release: $(cat "$err")"
  grep -Fq "$(printf '\tstale\tfleet:w2:p3\t')" "$out" || fail "main drain omitted the released row"
  ! grep -Fq 'WAKE ROWS HELD BY SUPERVISION BRANCH' "$out" \
    || fail "main drain reported a hold that no longer exists"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "the released row was presented without an acknowledgement command"
  ! grep -Fq 'queued wakes pending' "$err" \
    || fail "the drain told main to drain the row it had just presented"
  ! grep -Fq 'wake rows held by the live supervision branch' "$err" \
    || fail "guard kept advising about a hold that was already released"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-presented.err" || fail "guard failed after the release"
  grep -Fq '1 presented wake row(s) await acknowledgement' "$dir/guard-presented.err" \
    || fail "guard went quiet about a presented row main still has to acknowledge"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "acknowledgement of the released row failed"
  [ ! -s "$state/.wake-queue" ] || fail "the acknowledged row stayed queued"

  pass "a branch-held row raises no queued-wake warning for main, and the same row is presented and acknowledged once the grant clears"
}

# A drain presents rows and leaves them queued until the post-handling
# acknowledgement. Those rows are not undrained: a warning to drain them before
# anything else contradicts the WAKE_ACK_REQUIRED line printed just above it, and
# the guarded commands run while handling them repeated it. Only a row that
# arrived after the presentation is undrained and still earns the warning.
test_presented_rows_await_acknowledgement_not_a_drain() {
  local dir state out err sequence generation
  dir=$(make_case presented-rows-await-ack)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"
  append_wake "$state" stale "fleet:w2:p3" "stale: fleet:w2:p3 (idle 400s, possible wedge, escalation 1)" \
    || fail "stale append failed"
  append_wake "$state" check "merge-poll" "check: merge landed" || fail "check append failed"

  out="$dir/drain.out"
  err="$dir/drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "drain failed: $(cat "$err")"
  grep -Fq 'WAKE_ACK_REQUIRED' "$err" || fail "drain printed no acknowledgement command"
  ! grep -Fq 'queued wakes pending' "$err" \
    || fail "the drain told main to drain the rows it had just presented"
  ! grep -Fq 'await acknowledgement' "$err" \
    || fail "the drain repeated its own acknowledgement instruction as a notice"

  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-mid.err" || fail "guard failed mid-handling"
  ! grep -Fq 'queued wakes pending' "$dir/guard-mid.err" \
    || fail "a guarded command mid-handling told main to drain presented rows"
  grep -Fq '2 presented wake row(s) await acknowledgement' "$dir/guard-mid.err" \
    || fail "the guard dropped the reminder that presented rows still need acknowledgement"
  grep -Fq 'run bin/fm-wake-drain.sh to present them again' "$dir/guard-mid.err" \
    || fail "the notice gave a conversation that never saw the rows no way to present them again"

  append_wake "$state" signal "late-task" "signal: late arrival" || fail "late append failed"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-late.err" || fail "guard failed after a late arrival"
  grep -Fq 'queued wakes pending - drain them' "$dir/guard-late.err" \
    || fail "a row that arrived after the presentation must still earn the drain warning"

  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "acknowledgement failed"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-after.err" || fail "guard failed after acknowledgement"
  grep -Fq 'queued wakes pending - drain them' "$dir/guard-after.err" \
    || fail "the unpresented late row must keep its drain warning after the acknowledgement"
  ! grep -Fq 'await acknowledgement' "$dir/guard-after.err" \
    || fail "acknowledged rows were still reported as awaiting acknowledgement"

  # The late row's own presentation and acknowledgement leave the guard silent.
  err="$dir/drain-late.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain-late.out" 2> "$err" || fail "late drain failed: $(cat "$err")"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "late acknowledgement failed"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-clear.err" || fail "guard failed on an acknowledged queue"
  ! grep -Eq 'queued wakes pending|await acknowledgement' "$dir/guard-clear.err" \
    || fail "the guard kept reporting rows that were all acknowledged"
  pass "presented rows are reported as awaiting acknowledgement, while an unpresented row still earns the drain warning"
}

# The presented record belongs to the session that saw the WAKE_ACK_REQUIRED
# line, identified by the session lock fm-lock.sh rewrites on every
# acquisition. When main restarts after a drain and before the acknowledgement,
# the new session never saw that command, so its guarded commands must get the
# ordinary drain warning and its drain must present the rows again.
test_new_session_after_unacked_presentation_gets_the_drain_warning() {
  local dir state err
  dir=$(make_case presented-rows-new-session)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"
  printf '%s\n' 424242 > "$state/.lock"
  touch -t 202601010000 "$state/.lock"
  append_wake "$state" check "merge-poll" "check: merge landed" || fail "check append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "drain failed: $(cat "$dir/drain.err")"
  grep -Fq 'WAKE_ACK_REQUIRED' "$dir/drain.err" || fail "drain printed no acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-same.err" || fail "guard failed in the presenting session"
  grep -Fq '1 presented wake row(s) await acknowledgement' "$dir/guard-same.err" \
    || fail "the presenting session lost its acknowledgement reminder"

  # Same harness pid, but the lock was acquired again (a new session in the
  # same process): fm-lock.sh rewrote the file.
  printf '%s\n' 424242 > "$state/.lock"
  touch -t 202601010001 "$state/.lock"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-reacquired.err" || fail "guard failed after a reacquired lock"
  grep -Fq 'queued wakes pending - drain them' "$dir/guard-reacquired.err" \
    || fail "a session that reacquired the lock and never saw the acknowledgement command lost the drain warning"

  printf '%s\n' 434343 > "$state/.lock"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-new.err" || fail "guard failed in the new session"
  grep -Fq 'queued wakes pending - drain them' "$dir/guard-new.err" \
    || fail "a new session was not told to drain rows it was never shown"
  ! grep -Fq 'await acknowledgement' "$dir/guard-new.err" \
    || fail "a new session was told to run an acknowledgement command it never saw"

  err="$dir/drain-new.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain-new.out" 2> "$err" || fail "new-session drain failed: $(cat "$err")"
  grep -Fq "$(printf '\tcheck\tmerge-poll\t')" "$dir/drain-new.out" \
    || fail "the new session's drain did not present the row again"
  grep -Fq 'WAKE_ACK_REQUIRED' "$err" || fail "the new session's drain printed no acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-new-presented.err" || fail "guard failed after the new drain"
  grep -Fq '1 presented wake row(s) await acknowledgement' "$dir/guard-new-presented.err" \
    || fail "rows presented to the new session were not reported as awaiting its acknowledgement"
  pass "a new session after an unacknowledged presentation gets the drain warning, and its own drain re-presents the rows"
}

# In a home with no supervision branch, main's presentation claims nothing, so a
# branch that starts afterwards may be granted a row main was already shown.
# That row is no longer main's to drain or acknowledge; counting it as presented
# would let it cover a newer main row and hide that row's drain warning.
test_presented_row_granted_to_branch_never_masks_a_new_main_row() {
  local dir state
  dir=$(make_case presented-row-granted-to-branch)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"
  append_wake "$state" stale "fleet:w2:p3" "stale: fleet:w2:p3 (paused, awaiting external)" \
    || fail "stale append failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" \
    || fail "drain failed: $(cat "$dir/drain.err")"
  grep -Fq 'WAKE_ACK_REQUIRED' "$dir/drain.err" || fail "drain printed no acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" late-branch || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish late-branch 1 || fail "branch grant publication failed"
  append_wake "$state" check "merge-poll" "check: merge landed" || fail "check append failed"

  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard.err" || fail "guard failed"
  grep -Fq 'queued wakes pending - drain them' "$dir/guard.err" \
    || fail "a branch-granted presented row hid the drain warning for a new main row"
  ! grep -Fq 'await acknowledgement' "$dir/guard.err" \
    || fail "a row granted to the branch was reported as awaiting main's acknowledgement"
  pass "a presented row later granted to the branch never masks a new main row's drain warning"
}

# The pending-warning condition must also survive a queue nobody could read: a
# queue that exists but cannot be counted is not evidence that it was drained.
# The per-actor count runs awk over the queue, and awk implementations differ on
# whether a failed input open aborts before the END rule; one that reaches END
# reports a 0 count for a queue that was never proved empty.
test_uncountable_queue_still_raises_the_pending_alarm() {
  local dir state awkbin real_awk
  dir=$(make_case uncountable-queue)
  state="$dir/state"
  awkbin="$dir/awkbin"
  mkdir -p "$awkbin"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"

  # An awk that still runs its END rule after failing to open its input: it
  # prints a 0 count and exits non-zero. Every other invocation is the real awk.
  real_awk=$(command -v awk) || fail "no awk on PATH"
  cat > "$awkbin/awk" <<SH
#!/usr/bin/env bash
set -u
for _arg in "\$@"; do _last=\$_arg; done
if [ -n "\${_last:-}" ] && [ -e "\$_last" ] && [ ! -r "\$_last" ]; then
  printf '0\\n'
  exit 2
fi
exec "$real_awk" "\$@"
SH
  chmod +x "$awkbin/awk"

  append_wake "$state" stale "fleet:w2:p3" "stale: fleet:w2:p3 (paused, awaiting external)" \
    || fail "stale append failed"
  chmod 000 "$state/.wake-queue" || fail "could not make the queue unreadable"
  PATH="$awkbin:$PATH" FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/unreadable.err" \
    || fail "guard failed on an unreadable queue"
  grep -Fq 'queued wakes pending' "$dir/unreadable.err" \
    || fail "a queue that could not be counted silenced the queued-wake alarm"
  chmod 600 "$state/.wake-queue" || fail "could not restore the queue"

  # Disconfirming half: the same fake awk over a queue that is readable and
  # provably empty stays silent, so the warning above came from the failed count
  # and not from the fake awk itself.
  : > "$state/.wake-queue"
  PATH="$awkbin:$PATH" FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/empty.err" \
    || fail "guard failed on an empty queue"
  ! grep -Fq 'queued wakes pending' "$dir/empty.err" \
    || fail "a provably empty queue raised the queued-wake alarm"

  pass "a queue that cannot be counted keeps the queued-wake alarm up"
}

# A row that lost its structure can never be claimed, presented, or named by an
# --ack-through cutoff, while it still counts as queued: without retirement it
# wedges the queue permanently and keeps waking supervision.
test_unconsumable_rows_are_retired_instead_of_wedging_the_queue() {
  local dir state out err sequence generation
  dir=$(make_case unconsumable-row-retirement)
  state="$dir/state"
  printf 'window=test:fm-x\nkind=ship\n' > "$state/x.meta"

  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  printf '1788792074\t574\tstale\tfleet:w2:p3\n' >> "$state/.wake-queue"
  printf '1788792075\tnot-a-sequence\tstale\tfleet:w2:p4\tstale: fleet:w2:p4\n' >> "$state/.wake-queue"

  # A branch actor never repairs the queue: it may only touch its own grant.
  FM_STATE_OVERRIDE="$state" "$GRANT" activate "$$" retire-scope || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$GRANT" publish retire-scope 1 || fail "branch grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch drain failed: $(cat "$dir/branch.err")"
  ! grep -Fq 'retired' "$dir/branch.err" || fail "a branch drain retired rows outside its grant"
  [ "$(awk 'END { print NR }' "$state/.wake-queue")" -eq 3 ] \
    || fail "a branch drain changed rows it was never granted"
  FM_STATE_OVERRIDE="$state" "$GRANT" release retire-scope || fail "branch grant release failed"

  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-before.err" || fail "guard failed with unusable rows queued"
  grep -Fq 'queued wakes pending' "$dir/guard-before.err" \
    || fail "guard stayed silent about rows main still has to clear"
  ! grep -Fq 'wake rows held by the live supervision branch' "$dir/guard-before.err" \
    || fail "guard advised a branch hold for rows no grant covers"

  out="$dir/main.out"
  err="$dir/main.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" 2> "$err" || fail "main drain failed: $(cat "$err")"
  grep -Fq 'retired 2 unusable queue row(s)' "$err" || fail "main drain did not report the rows it retired"
  grep -Fq "$(printf '1788792074\t574\tstale\tfleet:w2:p3')" "$err" \
    || fail "the retired row's content was discarded instead of reported"
  grep -Fq "$(printf '1788792075\tnot-a-sequence\tstale\tfleet:w2:p4\tstale: fleet:w2:p4')" "$err" \
    || fail "the second retired row's content was discarded instead of reported"
  grep -Fq "$(printf '\tsignal\ttask-a.status\t')" "$out" || fail "retirement dropped a usable row"
  [ "$(awk 'END { print NR }' "$state/.wake-queue")" -eq 1 ] || fail "unusable rows survived the drain"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "the usable row was presented without an acknowledgement command"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "the queue stayed wedged after acknowledgement"
  FM_STATE_OVERRIDE="$state" "$GUARD" 2> "$dir/guard-after.err" || fail "guard failed after the queue drained"
  ! grep -Fq 'queued wakes pending' "$dir/guard-after.err" || fail "guard kept warning about an empty queue"

  pass "structurally unusable rows are retired by main alone, leaving every remaining row presentable and acknowledgeable"
}

test_branch_owner_activation_rollback_stops_after_publication() {
  local dir state grant status=0
  grant="$ROOT/bin/fm-wake-grant.sh"
  dir=$(make_case branch-activation-rollback)
  state="$dir/state"
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"

  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" rollback-empty || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" deactivate "$$" rollback-empty >/dev/null 2>&1 && \
    fail "removed deactivate surface still accepted an owner deletion"
  [ -e "$state/.branch-eligible-owner" ] || fail "removed deactivate surface deleted the branch owner"
  FM_STATE_OVERRIDE="$state" "$grant" rollback-activation "$$" rollback-empty \
    || fail "pre-publication activation rollback failed"
  [ ! -e "$state/.branch-eligible-owner" ] || fail "pre-publication rollback retained the branch owner"

  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" rollback-published || fail "second branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish rollback-published 1 || fail "branch row publication failed"
  FM_STATE_OVERRIDE="$state" "$grant" rollback-activation "$$" rollback-published >/dev/null 2>&1 || status=$?
  [ "$status" -ne 0 ] || fail "activation rollback deleted an owner after rows were published"
  [ -e "$state/.branch-eligible-owner" ] || fail "refused activation rollback deleted the active owner"
  [ -e "$state/.branch-eligible-rows" ] || fail "refused activation rollback deleted the published rows"
  pass "branch activation rollback succeeds before publication and preserves every active grant"
}

# A stale acknowledgement for an earlier presented wake must not re-feed the
# same wake loop: it consumes nothing, names the current wake, and prints the
# exact generation-bound command that closes that current presentation.
test_stale_acknowledgement_names_current_presented_wake() {
  local dir state grant first_seq first_gen second_seq second_gen
  dir=$(make_case stale-ack-current-wake)
  state="$dir/state"
  grant="$ROOT/bin/fm-wake-grant.sh"
  append_wake "$state" signal task-a.status "signal: first wake" || fail "first wake append failed"
  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" stale-ack || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish stale-ack 1 || fail "first grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/first.out" 2> "$dir/first.err" || fail "first drain failed"
  first_seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/first.err")
  first_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/first.err")
  [ -n "$first_seq" ] && [ -n "$first_gen" ] || fail "first drain omitted its acknowledgement command"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$first_seq" --recovery-generation "$first_gen" || fail "first acknowledgement failed"
  FM_STATE_OVERRIDE="$state" "$grant" release stale-ack || fail "first grant release failed"

  append_wake "$state" stale fm-window-b "stale: second wake" || fail "second wake append failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish stale-ack 2 || fail "second grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/second.out" 2> "$dir/second.err" || fail "second drain failed"
  second_seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation .*/\1/p' "$dir/second.err")
  second_gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/second.err")
  [ "$second_seq" -gt "$first_seq" ] || fail "second drain did not present a newer wake"

  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$first_seq" --recovery-generation "$first_gen" \
    > "$dir/stale.out" 2> "$dir/stale.err" || fail "stale acknowledgement failed unsafely"
  grep -F "nothing was acknowledged through $first_seq" "$dir/stale.err" >/dev/null \
    || fail "stale acknowledgement did not report that it consumed nothing: $(cat "$dir/stale.err")"
  grep -F "the current wake is row $second_seq" "$dir/stale.err" >/dev/null \
    || fail "stale acknowledgement did not name the current wake: $(cat "$dir/stale.err")"
  ! grep -F 're-run bin/fm-wake-drain.sh' "$dir/stale.err" >/dev/null \
    || fail "stale acknowledgement invited the old drain loop: $(cat "$dir/stale.err")"
  grep -F "run bin/fm-wake-drain.sh --ack-through $second_seq --recovery-generation $second_gen" "$dir/stale.err" >/dev/null \
    || fail "stale acknowledgement omitted the exact current command: $(cat "$dir/stale.err")"
  grep -F "$(printf '\tstale\tfm-window-b\t')" "$state/.wake-queue" >/dev/null \
    || fail "stale acknowledgement consumed the current wake"

  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$second_seq" --recovery-generation "$second_gen" \
    || fail "the printed current-wake command failed"
  [ ! -s "$state/.wake-queue" ] || fail "the current wake remained queued after its exact acknowledgement"
  pass "a stale acknowledgement is bounded and names the current presented wake"
}

# The granting-time status snapshot binds each granted task's outcome coverage
# to the exact identity and endpoint the branch owned at publish, so an
# outcome can never stamp a fresh EOF over events the branch never saw.
test_grant_status_snapshot_binds_outcome_coverage() {
  local dir state grant snapshot ident endpoint
  grant="$ROOT/bin/fm-wake-grant.sh"
  dir=$(make_case grant-status-snapshot)
  state="$dir/state"
  printf 'done: granted work\n' > "$state/task-a.status"
  ident=$(status_ident "$state/task-a.status") || fail "could not read task-a status identity"
  endpoint=$(wc -c < "$state/task-a.status" | tr -d ' ')
  append_wake "$state" signal "task-a.status" "signal: task-a" || fail "signal append failed"
  snapshot="$dir/snapshot.tsv"
  printf 'task-a\t%s\t%s\n' "$endpoint" "$ident" > "$snapshot"

  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" snapshot-scope || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish snapshot-scope --status-snapshot "$snapshot" 1 \
    || fail "branch grant publication with status snapshot failed"
  [ -f "$state/.branch-eligible-status" ] || fail "the status snapshot was not installed"
  cmp -s "$snapshot" "$state/.branch-eligible-status" \
    || fail "the installed status snapshot differs from the published one"

  # An outcome appended while the grant is live records the snapshot's
  # endpoint, not a fresh EOF read at append time.
  printf 'working: post-grant progress\n' >> "$state/task-a.status"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-a --verdict routine --summary 'handled' >/dev/null \
    || fail "outcome append failed"
  grep -F "\"statusEndpoint\":$endpoint" "$state/branch-outcomes.jsonl" >/dev/null \
    || fail "the outcome recorded a fresh EOF instead of the granted endpoint: $(cat "$state/branch-outcomes.jsonl")"
  grep -F "\"statusIdent\":\"$ident\"" "$state/branch-outcomes.jsonl" >/dev/null \
    || fail "the outcome recorded the wrong status identity: $(cat "$state/branch-outcomes.jsonl")"

  FM_STATE_OVERRIDE="$state" "$grant" release snapshot-scope || fail "branch grant release failed"
  [ ! -e "$state/.branch-eligible-status" ] || fail "the status snapshot survived release"
  pass "the grant status snapshot binds outcome coverage to the granted endpoint and clears on release"
}

# A completion whose wake row the branch acknowledged is never lost: the
# completion-delivery contract keeps it pending until a delivery receipt
# exists, so the main drain's backstop surfaces it after the branch's ack.
test_granted_completion_survives_its_rows_acknowledgement() {
  local dir state grant sequence generation ident
  grant="$ROOT/bin/fm-wake-grant.sh"
  dir=$(make_case completion-survives-ack)
  state="$dir/state"
  printf 'done: branch-handled completion\n' > "$state/task-b.status"
  ident=$(status_ident "$state/task-b.status") || fail "could not read task-b status identity"
  append_wake "$state" signal "task-b.status" "signal: task-b" || fail "signal append failed"
  printf 'task-b\t%s\t%s\n' "$(wc -c < "$state/task-b.status" | tr -d ' ')" "$ident" > "$dir/snapshot.tsv"

  FM_STATE_OVERRIDE="$state" "$grant" activate "$$" completion-ack || fail "branch owner activation failed"
  FM_STATE_OVERRIDE="$state" "$grant" publish completion-ack --status-snapshot "$dir/snapshot.tsv" 1 \
    || fail "branch grant publication failed"
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err" \
    || fail "branch-scoped drain failed: $(cat "$dir/branch.err")"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$dir/branch.err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$dir/branch.err")
  FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "branch-scoped ack failed"
  FM_STATE_OVERRIDE="$state" "$grant" release completion-ack || fail "branch grant release failed"
  [ ! -s "$state/.wake-queue" ] || fail "the branch's granted row survived its ack"

  # The completion is pending - no outcome, no receipt - so the main drain's
  # backstop must surface it rather than treating the acked row as handled.
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main.out" 2> "$dir/main.err" \
    || fail "main drain failed: $(cat "$dir/main.err")"
  grep -F 'STATUS OUTCOME BACKSTOP' "$dir/main.out" >/dev/null \
    || fail "the acknowledged completion was silently lost: $(cat "$dir/main.out")"
  grep -F 'task-b done: branch-handled completion' "$dir/main.out" >/dev/null \
    || fail "the backstop omitted the acknowledged completion: $(cat "$dir/main.out")"

  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-branch-outcome.sh" deliver \
    --task task-b --status-ident "$ident" --through "$(wc -c < "$state/task-b.status" | tr -d ' ')" >/dev/null \
    || fail "the delivery receipt failed"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/main-delivered.out" 2>/dev/null \
    || fail "the delivered main drain failed"
  [ "$(cat "$dir/main-delivered.out")" = 'REPLY_VERDICT: silent (no captain-facing change)' ] \
    || fail "a delivered completion still printed the backstop: $(cat "$dir/main-delivered.out")"
  pass "a granted completion survives its row's acknowledgement as a pending obligation until delivered"
}

# Consumer-side incarnation gate for turn-end markers (fm-wake-lib.sh).
# bin/fm-turnend-signal.sh writes state/<id>.turn-ended lock-free and
# unconditionally, stamped with the firing spawn_gen. The consumer discards a
# marker whose stamp is not the live incarnation's, so a torn-down or relaunched
# id never re-fires even though a stale marker exists.
test_turnend_marker_consumer_incarnation_gate() {
  local case_root turnend_id turnend_state turnend_meta
  case_root="$TMP_ROOT/turnend-consumer"
  turnend_id=cons-x1
  turnend_state="$case_root/state"
  turnend_meta="$turnend_state/$turnend_id.meta"
  mkdir -p "$turnend_state"

  # Gate the per-generation marker <state>/<id>.turn-ended.<gen> for one gen.
  gate() {  # <gen> -> STALE (ignore) or FIRE (surface)
    ( . "$ROOT/bin/fm-wake-lib.sh" && fm_wake_turnend_marker_is_stale "$turnend_state" "$turnend_id" "$1" ) \
      && printf 'STALE' || printf 'FIRE'
  }

  # Live incarnation g2 publishes; a DELAYED older-incarnation g1 hook then publishes
  # into its OWN gen file (no clobber). The consumer FIRES only the live gen and
  # IGNORES the stale gen - the delayed-old-gen-vs-live-gen regression.
  printf 'endpoint_task_id=%s\nspawn_gen=g2\n' "$turnend_id" > "$turnend_meta"
  "$ROOT/bin/fm-turnend-signal.sh" "$turnend_state" "$turnend_id" g2
  "$ROOT/bin/fm-turnend-signal.sh" "$turnend_state" "$turnend_id" g1
  assert_present "$turnend_state/$turnend_id.turn-ended.g2" "the live incarnation's marker is missing"
  assert_present "$turnend_state/$turnend_id.turn-ended.g1" "the delayed old incarnation clobbered the live marker"
  [ "$(gate g2)" = FIRE ] || fail "the consumer discarded the live incarnation's completion"
  [ "$(gate g1)" = STALE ] || fail "the consumer surfaced a superseded incarnation's stale marker"

  # Torn down: meta gone, every gen marker remains -> all STALE (never re-fires).
  rm -f -- "$turnend_meta"
  [ "$(gate g2)" = STALE ] || fail "a torn-down id's marker was surfaced"
  [ "$(gate g1)" = STALE ] || fail "a torn-down id's marker was surfaced"

  # Metadata that records no gen yet cannot gate -> FIRE rather than drop a completion.
  printf 'endpoint_task_id=%s\n' "$turnend_id" > "$turnend_meta"
  [ "$(gate g2)" = FIRE ] || fail "the consumer dropped a completion for metadata with no recorded gen"

  unset -f gate
  rm -rf -- "$case_root"
  pass "consumer fires only the live gen marker and ignores stale gens, so a delayed old gen never overwrites or drops a live completion"
}

test_turnend_marker_consumer_incarnation_gate
test_stale_acknowledgement_names_current_presented_wake
test_task_worker_env_refuses_drain
test_lock_release_during_shape_observation
test_concurrent_append_and_drain
test_signal_catchup_without_running_watcher
test_stale_enqueue_before_suppressor
test_not_working_stale_enqueue_before_suppressor
test_check_output_is_queued
test_multiline_check_output_wakes_as_one_line
test_atomic_double_drain
test_filtered_drain_refuses_acknowledgement
test_drain_dedupes_obvious_duplicates
test_drain_presents_every_distinct_check_payload
test_drain_asserts_watcher_liveness
test_secondmate_foreign_queue_stall_tracks_progress_and_alerts_once
test_secondmate_declared_pause_rows_do_not_feed_stall_escalation
test_secondmate_reprovisioned_queue_starts_a_fresh_interval
test_secondmate_active_turn_defers_stall_until_the_turn_ends
test_secondmate_stall_marker_rejects_symlink
test_watcher_alarms_once_on_undelivered_main_wake_rows
test_structural_signal_enrichment_preserves_raw_rows
test_enrichment_preserves_all_unread_lines_and_status_file_failures
test_slow_annotation_does_not_block_append_and_deleted_file_fails_closed
test_wake_publish_requires_atomic_recovery_evidence
test_legacy_generationless_wake_is_adopted
test_stale_recovery_generation_cannot_touch_a_newer_episode
test_recovery_ack_failure_is_reported
test_interruption_before_and_after_raw_commit
test_marker_transitions_survive_reentry_from_an_exiting_frame
test_handling_confirmation_is_bounded_by_foreign_marker_lock
test_branch_actor_scoped_ack_never_swallows_a_main_owned_row
test_main_drain_excludes_rows_already_granted_to_branch
test_main_is_never_told_to_drain_rows_only_the_branch_owns
test_presented_rows_await_acknowledgement_not_a_drain
test_new_session_after_unacked_presentation_gets_the_drain_warning
test_presented_row_granted_to_branch_never_masks_a_new_main_row
test_uncountable_queue_still_raises_the_pending_alarm
test_unconsumable_rows_are_retired_instead_of_wedging_the_queue
test_branch_owner_activation_rollback_stops_after_publication
test_grant_status_snapshot_binds_outcome_coverage
test_granted_completion_survives_its_rows_acknowledgement
