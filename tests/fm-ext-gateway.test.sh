#!/usr/bin/env bash
# Behavior tests for bin/fm-ext-gateway.sh: restart the gateway the Discord
# bridge recorded only when the bridge is on, the record names a systemd user
# unit, and that unit is active; otherwise change nothing and say why.
#
# A fake systemctl first on PATH logs every call, answers is-active from a
# per-case flag, and prints ExecStart in systemd's `show` format from a per-case
# file (default: the unit Hermes installs), so no test reaches the real manager.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATEWAY="$ROOT/bin/fm-ext-gateway.sh"
TMP_ROOT=$(fm_test_tmproot fm-ext-gateway)

# new_case <name> [bridge-on|bridge-off]: a home, a fake systemctl, and its log.
new_case() {
  local dir="$TMP_ROOT/$1" fakebin
  mkdir -p "$dir/home/config" "$dir/home/state"
  if [ "${2:-bridge-on}" = bridge-on ]; then
    : > "$dir/home/config/ext-bridge"
    printf 'test-secret\n' > "$dir/home/config/ext-secret"
    chmod 600 "$dir/home/config/ext-secret"
  fi
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/systemctl.log"
case " $* " in
  *" is-active "*) [ -e "$FAKE_DIR/active" ] ;;
  *" show -p ExecStart "*) cat "$FAKE_DIR/execstart" ;;
  *" restart "*)
    if [ -e "$FAKE_DIR/restart-fails" ]; then
      echo "Job for unit failed." >&2
      exit 1
    fi
    ;;
esac
SH
  chmod +x "$fakebin/systemctl"
  : > "$dir/systemctl.log"
  execstart "$dir" /home/u/.hermes/hermes-agent/.hermes/bin/hermes gateway run
  printf '%s\n' "$dir"
}

execstart() {  # <case-dir> <argv...>: the unit's ExecStart as `systemctl show` prints it
  local dir=$1
  shift
  printf '{ path=%s ; argv[]=%s ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }\n' \
    "$1" "$*" > "$dir/execstart"
}

record() {  # <case-dir> <json>
  printf '%s\n' "$2" > "$1/home/state/ext-gateway.json"
}

run_gateway() {  # <case-dir>
  PATH="$1/fakebin:$PATH" FAKE_DIR="$1" FM_HOME="$1/home" "$GATEWAY" restart 2>&1
}

test_restarts_the_recorded_active_user_unit() {
  local dir out
  dir=$(new_case restart)
  record "$dir" '{"unit":"hermes-gateway-fmcomms.service","scope":"user","pid":42}'
  : > "$dir/active"
  out=$(run_gateway "$dir") || fail "a restart of an active unit must exit 0: $out"
  assert_equals "gateway: restarted hermes-gateway-fmcomms.service" "$out" "the restart must name the recorded unit"
  assert_grep "--user restart hermes-gateway-fmcomms.service" "$dir/systemctl.log" \
    "the recorded user unit must be restarted through the user manager"
  pass "an active recorded user unit is restarted"
}

test_skips_without_restarting() {
  local dir out case_name json bridge active reason
  while IFS='|' read -r case_name bridge json active reason; do
    dir=$(new_case "skip-$case_name" "$bridge")
    [ "$json" = - ] || record "$dir" "$json"
    [ "$active" = no ] || : > "$dir/active"
    out=$(run_gateway "$dir") || fail "$case_name: a skip must exit 0: $out"
    assert_equals "gateway: skipped: $reason" "$out" "$case_name: the skip must say why"
    assert_no_grep "restart" "$dir/systemctl.log" "$case_name: a skip must never restart a unit"
  done <<'EOF'
bridge-off|bridge-off|{"unit":"hermes-gateway.service","scope":"user"}|yes|the Discord bridge is off in this home
no-record|bridge-on|-|yes|no gateway recorded yet; the plugin records it when the gateway starts
no-unit|bridge-on|{"unit":"","scope":""}|yes|the recorded gateway does not run under a systemd unit
system-unit|bridge-on|{"unit":"hermes-gateway.service","scope":"system"}|yes|the recorded gateway unit hermes-gateway.service is not a systemd user unit
malformed-unit|bridge-on|{"unit":"x.service; rm -rf /","scope":"user"}|yes|the recorded gateway unit name is malformed
inactive|bridge-on|{"unit":"hermes-gateway.service","scope":"user"}|no|hermes-gateway.service is not active
EOF
  pass "an off bridge, a missing or non-user unit, a malformed name, and an inactive unit skip without a restart"
}

test_refuses_a_unit_that_is_not_a_hermes_gateway() {
  local dir out case_name argv
  while IFS='|' read -r case_name argv; do
    dir=$(new_case "not-gateway-$case_name")
    record "$dir" '{"unit":"no-mistakes-daemon.service","scope":"user"}'
    : > "$dir/active"
    # shellcheck disable=SC2086 # the case's argv is word-split on purpose
    execstart "$dir" $argv
    out=$(run_gateway "$dir") || fail "$case_name: a refusal must exit 0: $out"
    assert_equals "gateway: skipped: no-mistakes-daemon.service does not run a Hermes gateway" "$out" \
      "$case_name: the refusal must name the unit and say why"
    assert_no_grep "restart" "$dir/systemctl.log" "$case_name: a unit that is not a Hermes gateway must never be restarted"
  done <<'EOF2'
other-service|/usr/local/bin/no-mistakes daemon run
hermes-not-gateway|/home/u/.hermes/bin/hermes chat
gateway-not-hermes|/usr/bin/other-gateway gateway run
EOF2
  pass "a recorded unit whose ExecStart is not a Hermes gateway is refused without a restart"
}

test_failed_restart_is_reported() {
  local dir out code=0
  dir=$(new_case restart-fails)
  record "$dir" '{"unit":"hermes-gateway.service","scope":"user"}'
  : > "$dir/active"
  : > "$dir/restart-fails"
  out=$(run_gateway "$dir") || code=$?
  expect_code 1 "$code" "a failed restart"
  assert_equals "gateway: restart failed: hermes-gateway.service: Job for unit failed." "$out" \
    "a failed restart must name the unit and systemctl's error"
  pass "a failed restart exits 1 and names the unit and the error"
}

test_restarts_the_recorded_active_user_unit
test_skips_without_restarting
test_refuses_a_unit_that_is_not_a_hermes_gateway
test_failed_restart_is_reported
echo "all fm-ext-gateway tests passed"
