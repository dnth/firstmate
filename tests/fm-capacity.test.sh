#!/usr/bin/env bash
# Behavioral coverage for bin/fm-capacity.sh: lane counting from task metadata,
# the optional config/lane-capacity target, host-constraint verdicts from faked
# probes, 5/15-minute load, the ifc-qa-* stack count, the UTC timestamp,
# graceful degradation when probes are unavailable, the read-only guarantee,
# remote second-mate rows through bin/fm-on.sh (answered, unreachable, hung,
# and failed), and a real-host smoke.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-capacity)
# Every fixture path below hangs off TMP_ROOT; refuse to run on an empty or
# missing root rather than resolving fixtures against /.
case "$TMP_ROOT" in /?*) ;; *) fail "temp root is not an absolute path: '$TMP_ROOT'" ;; esac
[ -d "$TMP_ROOT" ] || fail "temp root is not a directory: $TMP_ROOT"
mkdir -p "$TMP_ROOT/tmp"
CAPACITY="$ROOT/bin/fm-capacity.sh"
FIXED_AT=2026-01-02T03:04:05Z

# make_home <name> <ship-count> <secondmate-count>: a home with that many
# ship metas and secondmate metas.
make_home() {
  local home="$TMP_ROOT/$1" i
  mkdir -p "$home/state" "$home/config" "$home/data"
  i=0
  while [ "$i" -lt "$2" ]; do
    fm_write_meta "$home/state/ship-$i.meta" "kind=ship" "mode=no-mistakes"
    i=$((i + 1))
  done
  i=0
  while [ "$i" -lt "$3" ]; do
    fm_write_secondmate_meta "$home/state/sm-$i.meta" "$home"
    i=$((i + 1))
  done
  printf '%s\n' "$home"
}

# make_probes <dir> <load1> <mem-free-pct> <cores> <avail-kb>: fake Darwin
# probes with a fixed clock. An empty value makes that probe fail. The 5- and
# 15-minute loads are 2.25 and 3.75 whenever load1 is set. docker prints
# FAKE_DOCKER_PROJECTS one per line, or fails when it is unset.
make_probes() {
  local fakebin
  fakebin=$(fm_fakebin "$1")
  printf '#!/usr/bin/env bash\necho Darwin\n' > "$fakebin/uname"
  printf '#!/usr/bin/env bash\necho %s\n' "$FIXED_AT" > "$fakebin/date"
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg) [ -n "$2" ] && echo "{ $2 2.25 3.75 }" ;;
  kern.memorystatus_level) [ -n "$3" ] && echo "$3" ;;
  hw.logicalcpu) [ -n "$4" ] && echo "$4" ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/getconf"
  cat > "$fakebin/df" <<SH
#!/usr/bin/env bash
[ -n "$5" ] || exit 1
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "/dev/fake 999999999 1 $5 1% /"
SH
  cat > "$fakebin/docker" <<'SH'
#!/usr/bin/env bash
[ -n "${FAKE_DOCKER_PROJECTS+set}" ] || exit 1
printf '%s\n' $FAKE_DOCKER_PROJECTS
SH
  chmod +x "$fakebin"/*
  printf '%s\n' "$fakebin"
}

run_capacity() {  # <home> <fakebin> [args...]
  local home=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$BASE_PATH" TMPDIR="$TMP_ROOT/tmp" FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_DATA_OVERRIDE='' FM_ROOT_OVERRIDE='' \
    "$CAPACITY" "$@" 2>&1
}

first_line() { printf '%s\n' "$1" | head -1; }

test_no_target_prints_counts_only() {
  local home fakebin out rc
  home=$(make_home no-target 3 1)
  fakebin=$(make_probes "$TMP_ROOT/p-no-target" 0.50 60 8 20971520)
  out=$(FAKE_DOCKER_PROJECTS='ifc-qa-a ifc-qa-a ifc-qa-b web' run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "absent target"
  assert_equals \
    "capacity: free_lanes=unknown reason=no-target lanes=3 target=none secondmates=1 load1=0.50 cores=8 mem_free_pct=60 disk_free_mb=20480 load5=2.25 load15=3.75 qa_stacks=2 at=$FIXED_AT" \
    "$(first_line "$out")" "absent target must report counts, 1/5/15 load, distinct ifc-qa stacks, and the time"
  assert_contains "$out" "Host at $FIXED_AT: load 0.50/2.25/3.75 (1/5/15 min) on 8 cores, memory free 60%, disk free 20480 MB, ifc-qa stacks 2." \
    "human summary must carry the time, all three loads, and the stack count"
  pass "absent config/lane-capacity reports counts, loads, QA stacks, and the time"
}

test_report_writes_nothing() {
  local home fakebin before after marker
  home=$(make_home read-only 2 1)
  fakebin=$(make_probes "$TMP_ROOT/p-read-only" 0.50 60 8 20971520)
  printf '4\n' > "$home/config/lane-capacity"
  before=$(cd "$home" && find . | sort && cat state/* config/*)
  marker="$TMP_ROOT/read-only.marker"
  : > "$marker"
  run_capacity "$home" "$fakebin" >/dev/null
  after=$(cd "$home" && find . | sort && cat state/* config/*)
  assert_equals "$before" "$after" "the report must not create, remove, or change anything in the home"
  assert_equals '' "$(find "$home" -newer "$marker")" "the report must not write to anything in the home"
  pass "the report leaves the home untouched"
}

test_no_target_never_prints_constrained_line() {
  local home fakebin out rc
  home=$(make_home no-target-constrained 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-no-target-constrained" 9.50 9 8 1048576)
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "absent target on a constrained host"
  assert_contains "$out" 'free_lanes=unknown reason=no-target ' "constrained host without a target must still report no-target"
  assert_not_contains "$out" 'Constrained:' "the hold-dispatch line is opt-in on config/lane-capacity"
  printf '6\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'Constrained: cpu,memory,disk' "the hold-dispatch line appears once config/lane-capacity exists"
  pass "the Constrained line is printed only when config/lane-capacity exists"
}

test_target_yields_open_lanes_and_full() {
  local home fakebin out
  home=$(make_home target 2 1)
  fakebin=$(make_probes "$TMP_ROOT/p-target" 0.50 60 8 20971520)
  printf '5\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'capacity: free_lanes=3 reason=ok lanes=2 target=5 secondmates=1 ' \
    "secondmates must not consume lanes"
  printf '2\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'free_lanes=0 reason=full lanes=2 target=2' "target reached must be full"
  printf '1\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'free_lanes=0 reason=full lanes=2 target=1' "over target must not go negative"
  pass "a target yields open lanes, full, and never a negative count"
}

test_host_constraints_close_lanes() {
  local home fakebin out
  home=$(make_home constrained 1 0)
  printf '6\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-cpu" 8.00 60 8 20971520)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'free_lanes=0 reason=cpu ' "load at core count must constrain"
  fakebin=$(make_probes "$TMP_ROOT/p-all" 9.50 9 8 1048576)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'free_lanes=0 reason=cpu,memory,disk ' "every constraint must be named"
  assert_contains "$out" 'Constrained: cpu,memory,disk' "human summary must name constraints"
  fakebin=$(make_probes "$TMP_ROOT/p-edge" 7.99 10 8 5242880)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'free_lanes=5 reason=ok ' "values just inside thresholds must not constrain"
  pass "cpu, memory, and disk pressure close every lane and are named"
}

test_unavailable_probes_degrade() {
  local home fakebin out rc
  home=$(make_home degrade 1 0)
  printf '4\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-none" "" "" "" "")
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "unavailable probes"
  assert_equals \
    "capacity: free_lanes=3 reason=ok lanes=1 target=4 secondmates=0 load1=unknown cores=unknown mem_free_pct=unknown disk_free_mb=unknown load5=unknown load15=unknown qa_stacks=unknown at=$FIXED_AT" \
    "$(first_line "$out")" "unavailable probes must print unknown and not constrain"
  pass "unavailable probes print unknown and do not constrain"
}

test_invalid_target_is_reported() {
  local home fakebin out rc bad
  home=$(make_home invalid 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-invalid" 0.50 60 8 20971520)
  printf 'lots\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "invalid target"
  assert_contains "$(first_line "$out")" 'free_lanes=unknown reason=invalid-target lanes=1 target=invalid' \
    "invalid target must not be guessed"
  assert_contains "$out" 'fm-capacity: config/lane-capacity must hold one non-negative integer' \
    "invalid target must name the problem"
  for bad in '3\n4\n' '1 2\n' '99999999999999999999\n'; do
    printf '%b' "$bad" > "$home/config/lane-capacity"
    out=$(run_capacity "$home" "$fakebin"); rc=$?
    expect_code 1 "$rc" "invalid target $bad"
    assert_contains "$out" 'reason=invalid-target' "target '$bad' must be rejected"
  done
  printf '  3 \n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$(first_line "$out")" 'target=3' "surrounding whitespace is tolerated"
  pass "a malformed target is reported, not guessed"
}

# make_remote_home <name>: a home whose registry holds one local and one remote
# second mate, plus a fake ssh selected through fm-on.sh's FM_SSH_BIN. The fake
# records the decoded remote argv and behaves per FAKE_SSH_MODE.
make_remote_home() {
  local home fakebin
  home=$(make_home "$1" 0 0)
  cat > "$home/data/secondmates.md" <<'MD'
# Secondmates

- near - Local test second mate. (home: /nowhere/near; scope: local test scope; projects: alpha; added 2026-01-01)
- mac - Remote test second mate. (host: fakemac; root: /remote/root; home: /remote/home; scope: remote test scope; projects: alpha; added 2026-01-01)
MD
  fakebin=$(make_probes "$TMP_ROOT/p-$1" 0.50 60 8 20971520)
  cat > "$fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
argv=${!#}
printf '%s' "$argv" | base64 -d | tr '\0' ' ' > "$FAKE_SSH_ARGV"
case "$FAKE_SSH_MODE" in
  ok) echo 'capacity: free_lanes=unknown reason=no-target lanes=2 target=none secondmates=0 load1=1.10 cores=4 mem_free_pct=40 disk_free_mb=9000 load5=1.20 load15=1.30 qa_stacks=0 at=2026-01-02T03:04:04Z'
      echo 'Lanes: 2 running, no target set (config/lane-capacity absent).' ;;
  down) echo 'ssh: connect to host fakemac port 22: Connection refused' >&2; exit 255 ;;
  hang) exec sleep 30 ;;
  stale) echo 'error: command is not a genuine executable in the configured remote root: fm-capacity.sh' >&2; exit 64 ;;
  broken) echo 'error: remote root is not a Firstmate checkout' >&2; exit 64 ;;
esac
SH
  chmod +x "$fakebin/fake-ssh"
  printf '%s\n' "$home"
}

run_remote_capacity() {  # <home> <mode> [args...]
  local home=$1 mode=$2
  shift 2
  FM_SSH_BIN="$TMP_ROOT/p-$(basename "$home")/fakebin/fake-ssh" FAKE_SSH_MODE=$mode \
    FAKE_SSH_ARGV="$home.argv" FM_CAPACITY_REMOTE_TIMEOUT=${REMOTE_TIMEOUT:-5} \
    run_capacity "$home" "$TMP_ROOT/p-$(basename "$home")/fakebin" "$@"
}

test_remote_row_answers() {
  local home out rc
  home=$(make_remote_home remote-ok)
  out=$(run_remote_capacity "$home" ok); rc=$?
  expect_code 0 "$rc" "answered remote"
  assert_contains "$(first_line "$out")" 'capacity: free_lanes=unknown reason=no-target lanes=0 ' \
    "the local line must stay first"
  assert_contains "$out" $'\nremote mac: capacity: free_lanes=unknown reason=no-target lanes=2 target=none secondmates=0 load1=1.10 cores=4 mem_free_pct=40 disk_free_mb=9000 load5=1.20 load15=1.30 qa_stacks=0 at=2026-01-02T03:04:04Z' \
    "the remote host's own first line must come back as its row"
  assert_not_contains "$out" 'remote near' "a local second mate shares this host and gets no remote row"
  assert_equals 'fm-capacity.sh --local ' "$(cat "$home.argv")" \
    "the remote run must be --local so it never follows the remote home's registry"
  out=$(run_remote_capacity "$home" ok --local)
  assert_not_contains "$out" 'remote ' "--local must skip remote rows"
  pass "a reachable remote second mate reports its own capacity line through fm-on.sh"
}

test_remote_row_unreachable() {
  local home out rc start elapsed
  home=$(make_remote_home remote-down)
  out=$(run_remote_capacity "$home" down); rc=$?
  expect_code 0 "$rc" "unreachable remote must not fail the report"
  assert_contains "$out" 'remote mac: unreachable (ssh exit 255: ssh: connect to host fakemac port 22: Connection refused)' \
    "ssh exit 255 must print an explicit unreachable row"

  start=$(date +%s)
  out=$(REMOTE_TIMEOUT=1 run_remote_capacity "$home" hang); rc=$?
  elapsed=$(( $(date +%s) - start ))
  expect_code 0 "$rc" "hung remote must not fail the report"
  assert_contains "$out" 'remote mac: unreachable (no answer within 1s)' \
    "a remote that never answers must print an explicit unreachable row"
  assert_contains "$(first_line "$out")" 'capacity: free_lanes=unknown ' "the local line must still print"
  [ "$elapsed" -le 4 ] || fail "a hung remote held the report for ${elapsed}s past its 1s bound"

  out=$(run_remote_capacity "$home" stale); rc=$?
  expect_code 0 "$rc" "stale remote must not fail the report"
  assert_contains "$out" 'remote mac: stale (its Firstmate code root has no fm-capacity.sh; run /updatefirstmate to advance it)' \
    "a reachable remote whose code root predates the report must name the update that fixes it"

  out=$(run_remote_capacity "$home" broken); rc=$?
  expect_code 0 "$rc" "failed remote must not fail the report"
  assert_contains "$out" 'remote mac: failed (exit 64: error: remote root is not a Firstmate checkout)' \
    "any other remote refusal must say why instead of claiming unreachable or stale"
  pass "an offline, hung, outdated, or broken remote second mate prints a bounded explicit row"
}

test_bad_remote_timeout_is_a_usage_error() {
  local home fakebin out rc
  home=$(make_home bad-timeout 0 0)
  fakebin=$(make_probes "$TMP_ROOT/p-bad-timeout" 0.50 60 8 20971520)
  out=$(FM_CAPACITY_REMOTE_TIMEOUT=0 run_capacity "$home" "$fakebin"); rc=$?
  expect_code 2 "$rc" "a zero remote timeout would disable the bound"
  assert_contains "$out" 'FM_CAPACITY_REMOTE_TIMEOUT must be a positive integer' "the bad bound must be named"
  pass "a remote timeout that would disable the bound is refused"
}

test_real_host_smoke() {
  local home out rc
  home=$(make_home real 0 0)
  out=$(TMPDIR="$TMP_ROOT/tmp" FM_HOME="$home" FM_STATE_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_DATA_OVERRIDE='' \
    "$CAPACITY" 2>&1); rc=$?
  expect_code 0 "$rc" "real host"
  [[ "$(first_line "$out")" =~ ^capacity:\ free_lanes=unknown\ reason=no-target\ lanes=0\ target=none\ secondmates=0\ load1=[0-9.]+\ cores=[0-9]+\ mem_free_pct=[0-9]+\ disk_free_mb=[0-9]+\ load5=[0-9.]+\ load15=[0-9.]+\ qa_stacks=([0-9]+|unknown)\ at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    || fail "real host line malformed: $out"
  pass "real host probes produce a well-formed report"
}

test_no_target_prints_counts_only
test_report_writes_nothing
test_no_target_never_prints_constrained_line
test_target_yields_open_lanes_and_full
test_host_constraints_close_lanes
test_unavailable_probes_degrade
test_invalid_target_is_reported
test_remote_row_answers
test_remote_row_unreachable
test_bad_remote_timeout_is_a_usage_error
test_real_host_smoke

echo '# all fm-capacity tests passed'
