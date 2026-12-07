#!/usr/bin/env bash
# Behavior tests for the trusted-local Firstmate inbox.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-inbox)
INBOX="$ROOT/bin/fm-inbox.sh"
WATCH="$ROOT/bin/fm-watch.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"

home_env() {
  local home=$1
  shift
  PATH="$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" \
    FM_INBOX_RESULT_TARGETS_FILE="$home/config/inbox-result-targets" \
    "$@"
}

file_mode() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

pending_count() {
  local dir=$1 note count=0
  for note in "$dir"/*.note; do
    [ -f "$note" ] && [ ! -L "$note" ] || continue
    count=$((count + 1))
  done
  printf '%s\n' "$count"
}

test_note_persists_and_wakes() {
  local home out id note wake mode
  home="$TMP_ROOT/note"
  mkdir -p "$home"

  out=$(home_env "$home" "$INBOX" note "Review /tmp/handoff.md") \
    || fail "note command must succeed"
  id=${out#noted }
  [ -n "$id" ] && [ "$id" != "$out" ] || fail "note must return its id"

  note="$home/state/inbox/${id}.note"
  assert_present "$note" "note must persist before returning"
  assert_grep 'Review /tmp/handoff.md' "$note" "note must preserve the message"
  mode=$(file_mode "$note")
  [ "$mode" = 600 ] || fail "note mode must be 600, got $mode"

  wake="$home/state/.wake-queue"
  assert_present "$wake" "note must append a durable wake"
  assert_grep $'\tcheck\tinbox-'"$id"$'\tcaptain inbox note '"$id" "$wake" \
    "wake must identify the durable note"
  assert_grep "acknowledge after handling with bin/fm-inbox.sh drain --ack $id" "$wake" \
    "wake must explain how to inspect and acknowledge the note"
  [ "$(wc -l < "$wake" | tr -d ' ')" = 1 ] || fail "one note must append exactly one wake"
  pass "note persists privately and appends one durable wake"
}

test_list_drain_and_idempotent_ack() {
  local home out first second listed drained
  home="$TMP_ROOT/drain"
  mkdir -p "$home"
  first=$(home_env "$home" "$INBOX" note "first brief" | sed 's/^noted //')
  second=$(home_env "$home" "$INBOX" note "second brief" | sed 's/^noted //')

  listed=$(home_env "$home" "$INBOX" list) || fail "list must succeed"
  assert_contains "$listed" "$first" "list must include the first id"
  assert_contains "$listed" "first brief" "list must include the first message"
  assert_contains "$listed" "$second" "list must include the second id"
  assert_contains "$listed" "second brief" "list must include the second message"

  drained=$(home_env "$home" "$INBOX" drain) || fail "drain must succeed"
  assert_contains "$drained" "--- $first ---" "drain must identify the first note"
  assert_contains "$drained" "first brief" "drain must print the first note"

  out=$(home_env "$home" "$INBOX" drain --ack "$first") || fail "ack must succeed"
  assert_contains "$out" "acked $first" "ack must report the note id"
  assert_absent "$home/state/inbox/$first.note" "ack must remove the pending note"
  assert_present "$home/state/inbox/handled/$first.note" "ack must retain handled history"

  out=$(home_env "$home" "$INBOX" drain --ack "$first") || fail "repeat ack must be idempotent"
  assert_contains "$out" "already-acked $first" "repeat ack must report prior handling"

  if home_env "$home" "$INBOX" drain --ack '../escape' >/dev/null 2>&1; then
    fail "ack must reject path traversal"
  fi
  assert_present "$home/state/inbox/$second.note" "invalid ack must not mutate pending notes"
  pass "list and drain expose notes; ack is retained, idempotent, and path-safe"
}

test_legacy_option_looking_message_remains_plain() {
  local home out id reversed missing explicit malformed invalid
  home="$TMP_ROOT/legacy-option-message"
  mkdir -p "$home"
  out=$(home_env "$home" "$INBOX" note --reply-target hello) \
    || fail "legacy option-looking messages must remain accepted"
  id=${out#noted }
  assert_grep '--reply-target hello' "$home/state/inbox/$id.note" \
    "legacy option-looking message must remain plain text"
  reversed=$(home_env "$home" "$INBOX" note --correlation-id hello --reply-target | sed 's/^noted //') \
    || fail "reversed incomplete metadata must remain accepted as plain text"
  assert_grep '--correlation-id hello --reply-target' "$home/state/inbox/$reversed.note" \
    "reversed incomplete metadata must remain plain text"
  missing=$(home_env "$home" "$INBOX" note --reply-target | sed 's/^noted //') \
    || fail "missing metadata values must remain accepted as plain text"
  assert_grep '--reply-target' "$home/state/inbox/$missing.note" \
    "missing metadata value must remain plain text"
  explicit=$(home_env "$home" "$INBOX" note -- --reply-target hello | sed 's/^noted //') \
    || fail "explicit legacy separator must remain accepted"
  assert_grep '--reply-target hello' "$home/state/inbox/$explicit.note" \
    "explicit separator must preserve plain text"
  malformed=$(home_env "$home" "$INBOX" note --reply-target --correlation-id foo | sed 's/^noted //') \
    || fail "malformed option-like messages must remain accepted"
  assert_grep '--reply-target --correlation-id foo' "$home/state/inbox/$malformed.note" \
    "malformed option-like message must remain plain text"
  invalid=$(home_env "$home" "$INBOX" note --reply-target invalid --correlation-id corr | sed 's/^noted //') \
    || fail "invalid option-like messages must remain accepted"
  assert_grep '--reply-target invalid --correlation-id corr' "$home/state/inbox/$invalid.note" \
    "invalid option-like message must remain plain text"
  pass "legacy option-looking messages remain plain text"
}

assert_reply_flag_refused() {
  local home=$1 diagnostic=$2
  shift 2
  if home_env "$home" "$INBOX" note "$@" >"$home/flags.out" 2>"$home/flags.err"; then
    fail "invalid reply flags must be refused with '$diagnostic'"
  fi
  assert_grep "$diagnostic" "$home/flags.err" "the refusal must identify the invalid flag"
  [ "$(pending_count "$home/state/inbox")" = 0 ] || fail "invalid flags must not write a note"
  assert_absent "$home/state/.wake-queue" "invalid flags must not append a wake row"
}

test_authorized_reply_target_envelope_and_unauthorized_refusal() {
  local home id correlation order out
  local approved='hermes:telegram:-1001234567890:17585'
  local -a flags
  home="$TMP_ROOT/reply-target-refusal"
  mkdir -p "$home/config"
  printf '%s\n' "$approved" > "$home/config/inbox-result-targets"
  chmod 0600 "$home/config/inbox-result-targets"

  if home_env "$home" "$INBOX" note \
      --reply-target 'hermes:telegram:-999:1' --correlation-id corr-denied \
      --reply-target "$approved" "refused note" >"$home/denied.out" 2>"$home/denied.err"; then
    fail "message text must not replace a well-formed but unauthorized reply target"
  fi
  assert_grep 'reply target is not authorized: hermes:telegram:-999:1' "$home/denied.err" \
    "the refusal must name the unauthorized target"
  assert_grep 'ask the captain to approve it' "$home/denied.err" \
    "the refusal must name the approval path"
  [ "$(pending_count "$home/state/inbox")" = 0 ] \
    || fail "a refused note must not be written"
  assert_absent "$home/state/.wake-queue" \
    "a refused note must not append a wake row"

  assert_reply_flag_refused "$home" 'repeated --reply-target' \
    --reply-target 'hermes:telegram:-999:1' --reply-target "$approved" "refused replacement"
  assert_reply_flag_refused "$home" 'repeated --correlation-id' \
    --correlation-id corr-ok --correlation-id '' "refused empty replacement"
  assert_reply_flag_refused "$home" 'empty value for --reply-target' \
    --reply-target '' --correlation-id corr-ok "refused empty target"
  assert_reply_flag_refused "$home" 'empty value for --correlation-id' \
    --correlation-id '' --reply-target "$approved" "refused empty correlation"
  assert_reply_flag_refused "$home" 'empty value for --reply-target' \
    --correlation-id corr-ok --reply-target '' "refused empty target"
  assert_reply_flag_refused "$home" 'empty value for --correlation-id' \
    --reply-target "$approved" --correlation-id '' "refused empty correlation"

  for correlation in --reply-target --correlation-id; do
    for order in target-first correlation-first; do
      case "$order" in
        target-first) flags=(--reply-target "$approved" --correlation-id "$correlation") ;;
        correlation-first) flags=(--correlation-id "$correlation" --reply-target "$approved") ;;
      esac
      out=$(home_env "$home" "$INBOX" note "${flags[@]}" --reply-target '' \
        --correlation-id '' "authorized note") \
        || fail "an authorized pair must accept a flag-shaped correlation and message"
      id=${out#noted }
      jq -e --arg id "$id" --arg correlation "$correlation" --arg target "$approved" \
        '.schema == "firstmate.inbox-note.v1" and .note_id == $id and
         .correlation_id == $correlation and .reply_target == $target and
         .message == "--reply-target  --correlation-id  authorized note"' \
        "$home/state/inbox/$id.note" >/dev/null \
        || fail "the envelope must preserve the leading pair and the flag-shaped message"
    done
  done
  pass "authorized reply targets persist an envelope while unauthorized ones are refused"
}

test_list_and_drain_reject_malformed_structured_note() {
  local home id
  home="$TMP_ROOT/malformed-structured-note"
  id='malformed-structured-1'
  mkdir -p "$home/state/inbox"
  jq -n --arg id "$id" \
    '{schema:"firstmate.inbox-note.v1", note_id:$id, request_note_id:$id,
      correlation_id:"corr", reply_target:"hermes:telegram:chat", message:"bad",
      created_at:"garbage"}' > "$home/state/inbox/$id.note"
  chmod 0600 "$home/state/inbox/$id.note"
  if home_env "$home" "$INBOX" list >"$home/list.out" 2>"$home/list.err"; then
    fail "list must reject malformed structured notes"
  fi
  assert_grep 'invalid pending note' "$home/list.err" \
    "list malformed-note rejection must be explicit"
  if home_env "$home" "$INBOX" drain >"$home/drain.out" 2>"$home/drain.err"; then
    fail "drain must reject malformed structured notes"
  fi
  assert_grep 'invalid pending note' "$home/drain.err" \
    "drain malformed-note rejection must be explicit"
  if home_env "$home" "$INBOX" drain --ack "$id" >"$home/ack.out" 2>"$home/ack.err"; then
    fail "ack must reject malformed structured notes"
  fi
  assert_grep 'invalid pending note' "$home/ack.err" \
    "ack malformed-note rejection must be explicit"
  assert_present "$home/state/inbox/$id.note" \
    "malformed structured note must not be acknowledged"
  pass "list and drain reject malformed structured notes"
}

test_truncated_structured_note_fails_closed() {
  local home id
  home="$TMP_ROOT/truncated-structured-note"
  id=truncated-structured-1
  mkdir -p "$home/state/inbox"
  printf '{"schema":"firstmate.inbox-note.v1"' > "$home/state/inbox/$id.note"
  chmod 0600 "$home/state/inbox/$id.note"
  if home_env "$home" "$INBOX" list >"$home/list.out" 2>"$home/list.err"; then
    fail "list must reject truncated structured notes"
  fi
  if home_env "$home" "$INBOX" drain >"$home/drain.out" 2>"$home/drain.err"; then
    fail "drain must reject truncated structured notes"
  fi
  if home_env "$home" "$INBOX" drain --ack "$id" >"$home/ack.out" 2>"$home/ack.err"; then
    fail "ack must reject truncated structured notes"
  fi
  assert_present "$home/state/inbox/$id.note" \
    "truncated structured note must not be acknowledged"
  pass "truncated structured notes fail closed"
}

test_ack_rejects_malformed_handled_note() {
  local home id
  home="$TMP_ROOT/malformed-handled-note"
  id='malformed-handled-1'
  mkdir -p "$home/state/inbox/handled"
  printf '{"schema":"firstmate.inbox-note.v1"' \
    > "$home/state/inbox/handled/$id.note"
  chmod 0600 "$home/state/inbox/handled/$id.note"
  if home_env "$home" "$INBOX" drain --ack "$id" >"$home/out" 2>"$home/err"; then
    fail "ack must reject malformed handled notes"
  fi
  assert_grep 'invalid handled note' "$home/err" \
    "malformed handled-note rejection must be explicit"
  assert_present "$home/state/inbox/handled/$id.note" \
    "malformed handled note must remain untouched"
  pass "ack rejects malformed handled notes"
}

test_status_is_read_only() {
  local home before after out
  home="$TMP_ROOT/status"
  mkdir -p "$home"
  home_env "$home" "$INBOX" note "status brief" >/dev/null
  before=$(find "$home/state/inbox" -type f -print | LC_ALL=C sort)
  out=$(home_env "$home" "$INBOX" status) || fail "status must succeed"
  after=$(find "$home/state/inbox" -type f -print | LC_ALL=C sort)
  [ "$before" = "$after" ] || fail "status must not mutate inbox records"
  assert_contains "$out" "inbox pending: 1" "status must report pending notes"
  pass "status reads durable state without mutating inbox records"
}

test_concurrent_notes_are_unique_and_woken() {
  local home i count ids unique wakes
  home="$TMP_ROOT/concurrent"
  mkdir -p "$home"
  for ((i = 1; i <= 20; i++)); do
    home_env "$home" "$INBOX" note "concurrent $i" > "$home/out.$i" &
  done
  wait || fail "concurrent notes must all succeed"

  count=$(pending_count "$home/state/inbox")
  ids=$(sed -n 's/^noted //p' "$home"/out.*)
  unique=$(printf '%s\n' "$ids" | sort -u | wc -l | tr -d ' ')
  wakes=$(wc -l < "$home/state/.wake-queue" | tr -d ' ')
  [ "$count" = 20 ] || fail "expected 20 durable notes, got $count"
  [ "$unique" = 20 ] || fail "expected 20 unique ids, got $unique"
  [ "$wakes" = 20 ] || fail "expected 20 wake rows, got $wakes"
  pass "concurrent notes remain unique and each append one wake"
}

test_wake_failure_preserves_note() {
  local home rc count
  home="$TMP_ROOT/wake-failure"
  mkdir -p "$home/state/broken-queue"
  set +e
  FM_WAKE_QUEUE="$home/state/broken-queue" \
    home_env "$home" "$INBOX" note "recover me" >"$home/out" 2>"$home/err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "wake append failure must fail the command"
  count=$(pending_count "$home/state/inbox")
  [ "$count" = 1 ] || fail "wake failure must preserve the durable note"
  assert_grep 'persisted, but wake append failed' "$home/err" \
    "wake failure must explain that the note survived"
  pass "wake failure is reported without losing the durable note"
}

test_symlink_note_fails_closed() {
  local home outside
  home="$TMP_ROOT/symlink"
  outside="$home/outside"
  mkdir -p "$home/state/inbox"
  printf 'must not leak\n' > "$outside"
  ln -s "$outside" "$home/state/inbox/attacker.note"

  if home_env "$home" "$INBOX" list >"$home/out" 2>"$home/err"; then
    fail "list must reject a symlinked note"
  fi
  assert_grep 'invalid pending note' "$home/err" "symlink rejection must be explicit"
  if home_env "$home" "$INBOX" drain >/dev/null 2>&1; then
    fail "drain must reject a symlinked note"
  fi
  pass "list and drain fail closed on symlinked notes"
}

test_status_rejects_symlink_note() {
  local home outside
  home="$TMP_ROOT/status-symlink"
  outside="$home/outside"
  mkdir -p "$home/state/inbox"
  printf 'must not hide\n' > "$outside"
  ln -s "$outside" "$home/state/inbox/tampered.note"

  if home_env "$home" "$INBOX" status >"$home/out" 2>"$home/err"; then
    fail "status must reject a symlinked note"
  fi
  assert_grep 'invalid note: tampered.note' "$home/err" \
    "status symlink rejection must be explicit"
  pass "status fails closed on symlinked notes"
}

test_status_rejects_symlink_directory() {
  local home real_inbox
  home="$TMP_ROOT/status-directory-symlink"
  real_inbox="$home/real-inbox"
  mkdir -p "$real_inbox"
  mkdir -p "$home/state"
  ln -s "$real_inbox" "$home/state/inbox"

  if home_env "$home" "$INBOX" status >"$home/out" 2>"$home/err"; then
    fail "status must reject a symlinked inbox directory"
  fi
  assert_grep 'inbox path must not be a symlink' "$home/err" \
    "status directory symlink rejection must be explicit"
  pass "status fails closed on symlinked inbox directories"
}

test_list_and_drain_reject_symlink_directory() {
  local home real_inbox
  home="$TMP_ROOT/list-drain-directory-symlink"
  real_inbox="$home/real-inbox"
  mkdir -p "$real_inbox"
  mkdir -p "$home/state"
  ln -s "$real_inbox" "$home/state/inbox"

  if home_env "$home" "$INBOX" list >"$home/out" 2>"$home/err"; then
    fail "list must reject a symlinked inbox directory"
  fi
  assert_grep 'inbox path must not be a symlink' "$home/err" \
    "list directory symlink rejection must be explicit"
  if home_env "$home" "$INBOX" drain >"$home/drain-out" 2>"$home/drain-err"; then
    fail "drain must reject a symlinked inbox directory"
  fi
  assert_grep 'inbox path must not be a symlink' "$home/drain-err" \
    "drain directory symlink rejection must be explicit"
  pass "list and drain fail closed on symlinked inbox directories"
}

test_status_rejects_nondirectory_path() {
  local home
  home="$TMP_ROOT/status-nondirectory"
  mkdir -p "$home/state"
  printf 'not a directory\n' > "$home/state/inbox"

  if home_env "$home" "$INBOX" status >"$home/out" 2>"$home/err"; then
    fail "status must reject a non-directory inbox path"
  fi
  assert_grep 'inbox path must be a directory' "$home/err" \
    "status non-directory rejection must be explicit"
  pass "status fails closed on non-directory inbox paths"
}

test_status_rejects_malformed_wake_queue() {
  local home
  home="$TMP_ROOT/status-wake-queue-directory"
  mkdir -p "$home/state/inbox" "$home/state/inbox/handled" "$home/state/.wake-queue"

  if home_env "$home" "$INBOX" status >"$home/out" 2>"$home/err"; then
    fail "status must reject a non-file wake queue"
  fi
  assert_grep 'wake queue must be a regular file' "$home/err" \
    "status wake queue rejection must be explicit"
  pass "status fails closed on malformed wake queues"
}

test_ack_consumes_wake_row() {
  local home first second wake drained
  home="$TMP_ROOT/ack-reconcile"
  mkdir -p "$home"
  first=$(home_env "$home" "$INBOX" note "ack me first" | sed 's/^noted //')
  second=$(home_env "$home" "$INBOX" note "keep me queued" | sed 's/^noted //')
  wake="$home/state/.wake-queue"

  home_env "$home" "$INBOX" drain --ack "$first" >/dev/null \
    || fail "ack must succeed"
  assert_no_grep "inbox-$first" "$wake" \
    "ack must consume the handled note's wake row"
  assert_grep "inbox-$second" "$wake" \
    "ack must leave another note's wake row queued"

  drained=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null) \
    || fail "wake drain must succeed after note ack"
  assert_not_contains "$drained" "inbox-$first" \
    "wake drain must not re-present an acked note"
  assert_contains "$drained" "inbox-$second" \
    "wake drain must still present the unacked note"
  pass "drain --ack retires the note's wake row so nothing replayable remains"
}

test_check_wake_needs_no_shim() {
  local home state fakebin id out shims pid
  home=$(make_case check-kind)
  state="$home/state"
  fakebin="$home/fakebin"
  id=$(home_env "$home" "$INBOX" note "check-kind note" | sed 's/^noted //')
  out="$home/watch.out"

  # Steady-state watcher (handling successor): its check sweep scans only
  # state/*.check.sh files, so a queued inbox check wake must never read as an
  # unauthenticated state check.
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" 2>"$home/watch.err" &
  pid=$!
  sleep 3
  stop_pid "$pid"
  [ -e "$state/.last-check" ] || fail "the watcher check sweep did not run"
  assert_no_grep 'rejected unauthenticated' "$out" \
    "inbox check wake must not read as a rejected state check"
  assert_no_grep 'unauthenticated-state-checks' "$state/.wake-queue" \
    "inbox check wake must not enqueue an unauthenticated-check row"
  assert_grep "inbox-$id" "$state/.wake-queue" \
    "the watcher must leave the queued inbox wake untouched"
  shims=$(find "$state" -name '*.check.sh' -print)
  [ -z "$shims" ] || fail "note must not create an on-disk check shim: $shims"

  # Positive control: the same watcher DOES reject a real unauthenticated
  # shim, so the quiet inbox run above is evidence, not a dead code path.
  rm -f "$out" "$state/.last-check"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/rogue.check.sh"
  chmod 0700 "$state/rogue.check.sh"
  PATH="$fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$WATCH" > "$out" 2>"$home/watch-control.err" &
  pid=$!
  wait_for_exit "$pid" 40 >/dev/null || fail "watcher did not exit for the unauthenticated shim"
  assert_grep 'rejected unauthenticated state checks' "$out" \
    "control: watcher must reject a real unauthenticated shim"
  pass "inbox check-kind wake survives the real watcher check cycle without rejection"
}

test_note_size_cap() {
  local home exact over
  home="$TMP_ROOT/note-cap"
  mkdir -p "$home"
  exact=$(printf 'x%.0s' $(seq 1 4096))
  over=$(printf 'y%.0s' $(seq 1 4097))

  home_env "$home" "$INBOX" note "$exact" >/dev/null \
    || fail "a note at the byte cap must be accepted"
  if home_env "$home" "$INBOX" note "$over" >"$home/out" 2>"$home/err"; then
    fail "a note over the byte cap must be rejected"
  fi
  assert_grep 'exceeds 4096 bytes' "$home/err" \
    "oversize rejection must name the cap"
  assert_grep 'put the full brief in a file' "$home/err" \
    "oversize rejection must name the remedy"
  [ "$(pending_count "$home/state/inbox")" = 1 ] \
    || fail "rejected oversize note must not persist"
  pass "notes are capped at 4096 bytes with a clear error"
}

test_note_persists_and_wakes
test_list_drain_and_idempotent_ack
test_legacy_option_looking_message_remains_plain
test_authorized_reply_target_envelope_and_unauthorized_refusal
test_list_and_drain_reject_malformed_structured_note
test_truncated_structured_note_fails_closed
test_ack_rejects_malformed_handled_note
test_status_is_read_only
test_concurrent_notes_are_unique_and_woken
test_wake_failure_preserves_note
test_symlink_note_fails_closed
test_status_rejects_symlink_note
test_status_rejects_symlink_directory
test_list_and_drain_reject_symlink_directory
test_status_rejects_nondirectory_path
test_status_rejects_malformed_wake_queue
test_ack_consumes_wake_row
test_check_wake_needs_no_shim
test_note_size_cap
