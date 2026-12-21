#!/usr/bin/env bash
# Behavior tests for bin/fm-upstream-port-reminder.sh: arming registers the
# weekly custom check the same way as the backlog-sweep reminder, the check
# stays silent before Monday 09:00 MYT, queues and reprints one reminder per ISO
# week until acknowledged, acknowledges through the installed check shim, and
# starts a fresh key in the next week.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRIPT="$ROOT/bin/fm-upstream-port-reminder.sh"
TMP_ROOT=$(fm_test_tmproot fm-upstream-port-reminder)
HOME_DIR="$TMP_ROOT/home"
STATE_DIR="$HOME_DIR/state"
CHECK_SH="$STATE_DIR/upstream-port-reminder.check.sh"
SEEN="$STATE_DIR/upstream-port-reminder.seen"
PENDING="$STATE_DIR/upstream-port-reminder.pending"
mkdir -p "$STATE_DIR"

fakebin=$(fm_fakebin "$HOME_DIR")
cat > "$fakebin/date" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  +%G-W%V) printf '%s\n' "${FAKE_WEEK:-2026-W52}" ;;
  +%u) printf '%s\n' "${FAKE_DOW:-1}" ;;
  +%H) printf '%s\n' "${FAKE_HOUR:-8}" ;;
  *) exec /bin/date "$@" ;;
esac
SH
chmod +x "$fakebin/date"

run_check() {  # <week> <dow> <hour> [args...]
  local week=$1 dow=$2 hour=$3
  shift 3
  PATH="$fakebin:$PATH" FAKE_WEEK="$week" FAKE_DOW="$dow" FAKE_HOUR="$hour" \
    FM_HOME="$HOME_DIR" "$CHECK_SH" "$@"
}

test_install_registers_custom_check() {
  local out
  out=$(FM_HOME="$HOME_DIR" bash "$SCRIPT" install) || fail "install failed"
  assert_equals "armed: state/upstream-port-reminder.check.sh" "$out" \
    "install did not report the armed check"
  assert_present "$CHECK_SH" "install did not write the reminder check"
  assert_present "$STATE_DIR/upstream-port-reminder.check-trust" \
    "install did not create the trust binding"
  bash -c '. "$1/bin/fm-pr-lib.sh"; . "$1/bin/fm-check-lib.sh"; fm_custom_check_registered "$2" upstream-port-reminder' \
    _ "$ROOT" "$STATE_DIR" \
    || fail "install did not register the reminder check through fm-check-register.sh"
  pass "install writes the check shim and registers its bytes through fm-check-register.sh"
}

test_weekly_cadence_reprint_and_ack() {
  local out
  out=$(run_check 2026-W52 1 8) || fail "Monday before 09:00 check failed"
  assert_equals "" "$out" "reminder fired before Monday 09:00"
  [ ! -s "$PENDING" ] || fail "check queued pending state before the weekly gate"

  out=$(run_check 2026-W52 1 9) || fail "Monday 09:00 check failed"
  assert_contains "$out" "upstream-port: upstream-port:2026-W52" \
    "due reminder did not name the week key"
  assert_contains "$out" "weekly reminder to run the upstream port digest" \
    "due reminder did not name the digest"
  assert_contains "$out" "top 3 candidates with buttons" \
    "due reminder did not name the top-3 button post"
  assert_contains "$out" "state/upstream-port-reminder.check.sh --ack" \
    "due reminder did not name the ack command"
  assert_equals "upstream-port:2026-W52" "$(cat "$PENDING")" \
    "pending queue did not record the week key"

  out=$(run_check 2026-W52 1 10) || fail "repeat same-week check failed"
  assert_contains "$out" "upstream-port: upstream-port:2026-W52" \
    "pending reminder was not reprinted before ack"

  out=$(run_check 2026-W52 1 10 --ack) || fail "ack through the check shim failed"
  assert_equals "acked" "$out" "ack did not report acknowledgement"
  assert_equals "" "$(cat "$PENDING")" "ack left pending keys behind"
  assert_contains "$(cat "$SEEN")" "upstream-port:2026-W52" \
    "ack did not record the week as seen"

  out=$(run_check 2026-W52 2 12) || fail "post-ack check failed"
  assert_equals "" "$out" "acked week still produced a reminder"

  out=$(run_check 2026-W53 1 8) || fail "next Monday before 09:00 check failed"
  assert_equals "" "$out" "next week fired before Monday 09:00"
  out=$(run_check 2026-W53 1 9) || fail "next Monday 09:00 check failed"
  assert_contains "$out" "upstream-port: upstream-port:2026-W53" \
    "next week did not queue a fresh reminder key"
  pass "weekly gate, pending reprint, ack through the shim, and next-week fresh key all behave"
}

test_install_registers_custom_check
test_weekly_cadence_reprint_and_ack
