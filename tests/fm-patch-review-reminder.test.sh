#!/usr/bin/env bash
# Behavior tests for bin/fm-patch-review-reminder.sh: arming registers the
# weekly custom check the same way as the backlog-sweep reminder, config
# parsing handles absent, valid, and invalid files, and a valid config fires
# once per ISO week on the configured weekday from 09:00 MYT until acked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRIPT="$ROOT/bin/fm-patch-review-reminder.sh"
TMP_ROOT=$(fm_test_tmproot fm-patch-review-reminder)
HOME_DIR="$TMP_ROOT/home"
STATE_DIR="$HOME_DIR/state"
CONFIG_DIR="$HOME_DIR/config"
CONFIG="$CONFIG_DIR/patch-review-reminder"
CHECK_SH="$STATE_DIR/patch-review-reminder.check.sh"
SEEN="$STATE_DIR/patch-review-reminder.seen"
PENDING="$STATE_DIR/patch-review-reminder.pending"
mkdir -p "$STATE_DIR" "$CONFIG_DIR"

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

reset_state() {
  rm -f "$SEEN" "$PENDING" "$CONFIG"
}

test_install_registers_custom_check() {
  local out
  out=$(FM_HOME="$HOME_DIR" bash "$SCRIPT" install) || fail "install failed"
  assert_equals "armed: state/patch-review-reminder.check.sh" "$out" \
    "install did not report the armed check"
  assert_present "$CHECK_SH" "install did not write the reminder check"
  assert_present "$STATE_DIR/patch-review-reminder.check-trust" \
    "install did not create the trust binding"
  bash -c '. "$1/bin/fm-pr-lib.sh"; . "$1/bin/fm-check-lib.sh"; fm_custom_check_registered "$2" patch-review-reminder' \
    _ "$ROOT" "$STATE_DIR" \
    || fail "install did not register the reminder check through fm-check-register.sh"
  pass "install writes the check shim and registers its bytes through fm-check-register.sh"
}

test_absent_config_runs_nothing() {
  local out
  reset_state
  out=$(run_check 2026-W52 1 10) || fail "check with absent config failed"
  assert_equals "" "$out" "absent config produced a reminder"
  assert_absent "$PENDING" "absent config created pending state"
  assert_absent "$SEEN" "absent config created seen state"

  printf '# only comments\n\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 10) || fail "check with project-less config failed"
  assert_equals "" "$out" "project-less config produced a reminder"
  assert_absent "$PENDING" "project-less config created pending state"
  pass "absent or project-less config runs nothing and prints nothing"
}

test_invalid_config_wakes_once() {
  local out first ack_out
  reset_state
  printf 'weekday funday\nproject Alpha\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 10) || fail "check with bad weekday failed"
  assert_contains "$out" "invalid config/patch-review-reminder" \
    "bad weekday did not produce a config error"
  assert_contains "$out" "bad weekday 'funday'" \
    "config error did not name the bad weekday"
  assert_not_contains "$out" "weekly reminder to run the patch-review skill" \
    "invalid config still queued a weekly reminder"
  first=$(cat "$PENDING")
  case "$first" in
    config-error:*) ;;
    *) fail "invalid config did not queue a config-error key (got: $first)" ;;
  esac
  assert_equals 1 "$(grep -c . "$PENDING")" "invalid config queued more than one key"

  out=$(run_check 2026-W52 1 11) || fail "repeat check with bad weekday failed"
  assert_equals "$(cat "$PENDING")" "$first" "repeat invalid config changed the pending key"
  assert_contains "$out" "invalid config/patch-review-reminder" \
    "pending config error stopped printing before ack"
  assert_equals 1 "$(grep -c . "$PENDING")" "repeat invalid config duplicated the pending key"

  ack_out=$(run_check 2026-W52 1 11 --ack) || fail "ack of config error failed"
  assert_equals "acked" "$ack_out" "ack did not report acknowledgement"
  assert_equals "" "$(cat "$PENDING")" "ack left the config error pending"
  out=$(run_check 2026-W52 1 12) || fail "post-ack invalid check failed"
  assert_equals "" "$out" "acked invalid config kept waking"

  printf 'weekday monday\nproject Alpha\nextra unexpected line\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 12) || fail "check with unknown directive failed"
  assert_contains "$out" "unknown directive 'extra'" \
    "unknown directive did not produce a fresh config error"

  printf 'weekday monday\nweekday tuesday\nproject Alpha\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 13) || fail "check with conflicting weekdays failed"
  assert_contains "$out" "conflicting weekday lines" \
    "conflicting weekday lines did not produce a config error"
  pass "malformed config queues one deduplicated config error instead of a weekly reminder"
}

test_invalid_config_keeps_pending_weekly_visible() {
  local out
  reset_state
  printf 'project Alpha\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 9) || fail "Monday 09:00 check failed"
  assert_equals "patch-review:2026-W52" "$(cat "$PENDING")" "weekly key was not queued"

  printf 'weekday funday\nproject Alpha\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 10) || fail "check with config broken after queueing failed"
  assert_contains "$out" "invalid config/patch-review-reminder" \
    "broken config did not produce a config error"
  assert_contains "$out" "patch-review: patch-review:2026-W52 - weekly reminder is still pending" \
    "broken config hid the already-pending weekly reminder"
  pass "invalid config still prints an already-pending weekly key before ack"
}

test_weekly_cadence_fires_once_per_week() {
  local out
  reset_state
  printf '# weekly patch review\nweekday monday\nproject Alpha\n' > "$CONFIG"

  out=$(run_check 2026-W52 1 8) || fail "Monday before 09:00 check failed"
  assert_equals "" "$out" "reminder fired before Monday 09:00"
  assert_equals "" "$(cat "$PENDING")" "check queued pending state before the weekly gate"

  out=$(run_check 2026-W52 1 9) || fail "Monday 09:00 check failed"
  assert_contains "$out" "patch-review: patch-review:2026-W52" \
    "due reminder did not name the week key"
  assert_contains "$out" "for Alpha" \
    "due reminder did not name the configured project"
  assert_contains "$out" "state/patch-review-reminder.check.sh --ack" \
    "due reminder did not name the ack command"
  assert_equals "patch-review:2026-W52" "$(cat "$PENDING")" \
    "pending queue did not record the week key"

  out=$(run_check 2026-W52 1 10) || fail "repeat same-week check failed"
  assert_contains "$out" "patch-review: patch-review:2026-W52" \
    "pending reminder was not reprinted before ack"
  assert_equals "patch-review:2026-W52" "$(cat "$PENDING")" \
    "repeat same-week check duplicated the pending key"

  out=$(run_check 2026-W52 1 10 --ack) || fail "ack through the check shim failed"
  assert_equals "acked" "$out" "ack did not report acknowledgement"
  assert_equals "" "$(cat "$PENDING")" "ack left pending keys behind"
  assert_contains "$(cat "$SEEN")" "patch-review:2026-W52" \
    "ack did not record the week as seen"

  out=$(run_check 2026-W52 2 12) || fail "post-ack check failed"
  assert_equals "" "$out" "acked week still produced a reminder"
  out=$(run_check 2026-W52 7 23) || fail "late-week check failed"
  assert_equals "" "$out" "acked week produced a reminder later in the week"

  out=$(run_check 2026-W53 1 8) || fail "next Monday before 09:00 check failed"
  assert_equals "" "$out" "next week fired before Monday 09:00"
  out=$(run_check 2026-W53 1 9) || fail "next Monday 09:00 check failed"
  assert_contains "$out" "patch-review: patch-review:2026-W53" \
    "next week did not queue a fresh reminder key"
  pass "weekly gate, pending reprint, ack through the shim, and once-per-week firing all behave"
}

test_configured_weekday_and_project_list() {
  local out
  reset_state
  printf 'weekday wednesday\nproject Alpha\nproject Beta\nproject Alpha\n' > "$CONFIG"

  out=$(run_check 2026-W52 1 12) || fail "Monday check with Wednesday config failed"
  assert_equals "" "$out" "reminder fired on Monday for a Wednesday config"
  out=$(run_check 2026-W52 2 23) || fail "Tuesday check with Wednesday config failed"
  assert_equals "" "$out" "reminder fired on Tuesday for a Wednesday config"
  out=$(run_check 2026-W52 3 8) || fail "Wednesday before 09:00 check failed"
  assert_equals "" "$out" "reminder fired on Wednesday before 09:00"

  out=$(run_check 2026-W52 3 9) || fail "Wednesday 09:00 check failed"
  assert_contains "$out" "patch-review: patch-review:2026-W52" \
    "Wednesday 09:00 did not fire the configured weekday"
  assert_contains "$out" "for Alpha, Beta;" \
    "reminder did not list each configured project once"
  assert_equals "patch-review:2026-W52" "$(cat "$PENDING")" \
    "Wednesday check did not queue the week key"
  pass "configured weekday and deduplicated project list drive the reminder"
}

test_default_weekday_is_monday() {
  local out
  reset_state
  printf 'project Alpha\n' > "$CONFIG"
  out=$(run_check 2026-W52 1 8) || fail "Monday before 09:00 check failed"
  assert_equals "" "$out" "default-weekday reminder fired before Monday 09:00"
  out=$(run_check 2026-W52 1 9) || fail "Monday 09:00 check failed"
  assert_contains "$out" "patch-review: patch-review:2026-W52" \
    "omitted weekday did not default to Monday"
  pass "omitted weekday defaults to Monday"
}

test_install_registers_custom_check
test_absent_config_runs_nothing
test_invalid_config_wakes_once
test_invalid_config_keeps_pending_weekly_visible
test_weekly_cadence_fires_once_per_week
test_configured_weekday_and_project_list
test_default_weekday_is_monday
