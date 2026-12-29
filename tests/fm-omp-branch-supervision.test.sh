#!/usr/bin/env bash
# Tests for the OMP supervision branch's fleet-record layer
# (docs/omp-supervision-branch.md): the byte-stable branch prompt generator
# (bin/fm-branch-prompt.sh), the append-only outcome store
# (bin/fm-branch-outcome.sh), the per-task lease contract (bin/fm-lease.sh,
# bin/fm-lease-lib.sh), the role-partition and lease guards wired into the
# mutating entrypoints, and the proof that a home which never runs the branch is
# untouched by all of it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-branch-supervision)

# --- byte-stable branch prompt ------------------------------------------------

test_branch_prompt_is_byte_stable_and_above_cache_floor() {
  local home_a home_b out_a out_b out_c size report_tail acknowledge_tail release_tail
  home_a="$TMP_ROOT/prompt-home-a"
  home_b="$TMP_ROOT/prompt-home-b"
  mkdir -p "$home_a/state" "$home_b/state"
  # Two homes with deliberately different fleet state and clock context: a
  # byte-stable prompt must absorb none of it.
  printf 'signal: task-1 done\n' > "$home_a/state/task-1.status"
  printf 'window=x\nharness=omp\n' > "$home_a/state/task-1.meta"

  out_a=$(cd "$TMP_ROOT" && FM_HOME="$home_a" TZ=UTC "$ROOT/bin/fm-branch-prompt.sh") \
    || fail "branch prompt generator failed for home A"
  out_b=$(cd / && FM_HOME="$home_b" TZ=Australia/Eucla "$ROOT/bin/fm-branch-prompt.sh") \
    || fail "branch prompt generator failed for home B"
  sleep 1
  out_c=$("$ROOT/bin/fm-branch-prompt.sh") || fail "branch prompt generator failed on re-run"

  [ "$out_a" = "$out_b" ] || fail "branch prompt differs across homes/cwd/timezone: prefix stability broken"
  [ "$out_a" = "$out_c" ] || fail "branch prompt differs across runs at different times: prefix stability broken"

  # Below the provider's caching minimum a branch prompt gets no reuse at all,
  # so hold a comfortable byte floor.
  size=${#out_a}
  [ "$size" -ge 5000 ] || fail "branch prompt is only $size bytes - below the provider caching minimum"
  case "$out_a" in
    "You are the SUPERVISION BRANCH"*) ;;
    *) fail "branch prompt lost its role preamble" ;;
  esac
  case "$out_a" in
    *"stuck-crewmate-recovery"*) ;;
    *) fail "branch prompt lost the inlined recovery playbook" ;;
  esac
  # The port names OMP, not Pi, and references no fork-absent fm-control.sh.
  case "$out_a" in *"one Pi process"*) fail "branch prompt still names a Pi process" ;; esac
  case "$out_a" in *"fm-control.sh"*) fail "branch prompt references fork-absent bin/fm-control.sh" ;; esac
  report_tail=${out_a#*'4. Report:'}
  [ "$report_tail" != "$out_a" ] || fail "branch prompt lost the report completion step"
  acknowledge_tail=${report_tail#*'5. Acknowledge:'}
  [ "$acknowledge_tail" != "$report_tail" ] || fail "branch prompt does not order acknowledgement after reporting"
  release_tail=${acknowledge_tail#*'6. Release every lease you claimed:'}
  [ "$release_tail" != "$acknowledge_tail" ] || fail "branch prompt does not order lease release after acknowledgement"
  case "$release_tail" in
    *"must not end until steps 4 through 6 succeed in that exact order"*) ;;
    *) fail "branch prompt does not make report, acknowledgement, and release a hard turn-completion gate" ;;
  esac
  pass "branch prompt is byte-stable across homes, cwd, timezone, and time, above the cache floor, OMP-named"
}

# --- append-only outcome store ------------------------------------------------

test_outcome_store_is_append_only_with_cursor_reads() {
  local home store snapshot seq1 seq2 unread replay out status
  home="$TMP_ROOT/store-home"
  mkdir -p "$home/state"
  store="$home/state/branch-outcomes.jsonl"

  seq1=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-1 --verdict routine --summary 'worker healthy, "quoted" text kept' --wake 'signal: working') \
    || fail "first append failed"
  [ "$seq1" = 1 ] || fail "first outcome seq was $seq1, not 1"
  seq2=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-2 --verdict captain --summary 'PR https://example.com/pr/2 checks green') \
    || fail "second append failed"
  [ "$seq2" = 2 ] || fail "second outcome seq was $seq2, not 2"

  python3 - "$store" <<'PY' || fail "outcome store holds invalid JSON"
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert [row["seq"] for row in rows] == [1, 2], rows
assert rows[0]["verdict"] == "routine" and rows[1]["verdict"] == "captain", rows
assert rows[0]["summary"] == 'worker healthy, "quoted" text kept', rows[0]
assert rows[0]["silent"] is False and rows[1]["silent"] is False, rows
PY

  snapshot=$(cat "$store")
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" handoff-next --seq 1 || fail "contiguous handoff failed"
  unread=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread) || fail "unread failed"
  case "$unread" in
    '{"seq":2,'*) ;;
    *) fail "unread did not return exactly the records above the cursor: $unread" ;;
  esac
  [ "$(cat "$store")" = "$snapshot" ] || fail "contiguous handoff rewrote the append-only store"

  replay=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" startup-replay) || fail "startup-replay failed"
  assert_contains "$replay" "BRANCH OUTCOMES" "replay lost its section header"
  assert_contains "$replay" "https://example.com/pr/2" "replay lost the unread outcome"
  [ -z "$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" startup-replay)" ] \
    || fail "startup-replay re-presented already-read outcomes"

  printf '{"seq":4,"epoch":' >> "$store"
  snapshot=$(cat "$store")
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-5 --verdict captain --summary 'must remain unrecorded' 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "append accepted a malformed outcome-store tail"
  assert_contains "$out" "malformed final record" "torn-tail refusal lost its diagnostic"
  [ "$(cat "$store")" = "$snapshot" ] || fail "failed append changed the torn outcome store"
  pass "outcome store is append-only and refuses sequence reuse after a torn tail"
}

test_outcome_startup_replay_preserves_silence() {
  local home replay
  home="$TMP_ROOT/store-silent-home"
  mkdir -p "$home/state"

  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task fleet --verdict routine --summary 'fleet reviewed, nothing changed' --silent true >/dev/null \
    || fail "silent outcome append failed"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-1 --verdict routine --summary 'worker recovered automatically' >/dev/null \
    || fail "visible outcome append failed"

  replay=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" startup-replay) || fail "mixed startup replay failed"
  assert_not_contains "$replay" "fleet reviewed, nothing changed" "startup replay printed a silent outcome"
  assert_contains "$replay" "worker recovered automatically" "startup replay lost a visible routine outcome"
  [ -z "$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread)" ] \
    || fail "startup replay did not mark the silent and visible rows read"
  pass "startup replay skips silent outcomes and preserves visible rows"
}

test_outcome_live_handoff_requires_contiguous_sequence() {
  local home out status replay unread
  home="$TMP_ROOT/store-contiguous-home"
  mkdir -p "$home/state"

  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-1 --verdict routine --summary 'first durable outcome' >/dev/null \
    || fail "first contiguous-handoff append failed"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-2 --verdict routine --summary 'second durable outcome' >/dev/null \
    || fail "second contiguous-handoff append failed"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" mark-read --through 2 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "external bulk cursor advancement remained callable"
  unread=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread) || fail "unread after bulk-advance refusal failed"
  assert_contains "$unread" '"seq":1' "bulk-advance refusal lost unread seq 1"
  assert_contains "$unread" '"seq":2' "bulk-advance refusal lost unread seq 2"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" handoff-next --seq 2 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "live handoff skipped unread seq 1 and advanced through seq 2"
  assert_contains "$out" "not the next unread record" "gap refusal lost its diagnostic"
  unread=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread) || fail "unread after gap refusal failed"
  assert_contains "$unread" '"seq":1' "gap refusal lost unread seq 1"
  assert_contains "$unread" '"seq":2' "gap refusal lost unread seq 2"

  replay=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" startup-replay) || fail "startup replay after gap refusal failed"
  assert_contains "$replay" "first durable outcome" "startup replay lost the earlier unread outcome"
  assert_contains "$replay" "second durable outcome" "startup replay lost the later unread outcome"
  [ -z "$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread)" ] \
    || fail "startup replay did not acknowledge the complete unread prefix"
  pass "live outcome handoff refuses gaps and leaves the complete unread prefix for startup replay"
}

# --- typed advisory freshness (issue #74) --------------------------------------

test_outcome_advisory_identity_and_decision_reconcile() {
  local home state seq row out
  home="$TMP_ROOT/outcome-freshness"; state="$home/state"; mkdir -p "$state"
  printf 'needs-decision [key=theme]: which palette\n' > "$state/task-q.status"
  seq=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-q --verdict captain --summary 'task-q waits on the palette choice' \
    --advisory-gen adv-test-1 --advisory-wake-seqs 3,4) \
    || fail "advisory append failed"
  [ "$seq" = 1 ] || fail "unexpected seq $seq"
  row=$(tail -n 1 "$state/branch-outcomes.jsonl")
  printf '%s' "$row" | jq -e \
    '.advisory.kind == "decision" and .advisory.key == "theme" and .advisory.gen == "adv-test-1" and .advisory.wakeSeqs == "3,4"' >/dev/null \
    || fail "the outcome row did not record the typed advisory identity: $row"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" reconcile --seq "$seq")
  [ "$out" = current ] || fail "an open keyed decision reconciled stale: $out"
  printf 'resolved [key=theme]: captain picked dark\n' >> "$state/task-q.status"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" reconcile --seq "$seq")
  [ "$out" = suppressed ] || fail "a closed keyed decision was not suppressed: $out"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" startup-replay) || fail "startup replay failed"
  assert_not_contains "$out" "palette" "startup replay emitted a superseded advisory"
  [ "$(cat "$state/.branch-outcomes-cursor")" = "$seq" ] \
    || fail "the superseded row was not consumed by replay"
  pass "a resolved keyed decision suppresses its stored advisory at reconcile and startup replay"
}

test_outcome_worker_advisory_and_merge_replay_ledger() {
  local home state seq seq2 out replay
  home="$TMP_ROOT/outcome-worker"; state="$home/state"; mkdir -p "$state"
  printf 'working: building\n' > "$state/task-w.status"
  seq=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-w --verdict routine --summary 'task-w pane looks wedged' \
    --advisory-kind worker --advisory-gen adv-test-2) \
    || fail "worker advisory append failed"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" unread | tail -n 1 | jq -e \
    '.advisory.kind == "worker" and .advisory.key == "-"' >/dev/null \
    || fail "a producer-declared worker kind was not recorded"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" reconcile --seq "$seq")
  [ "$out" = current ] || fail "a still-stopped worker advisory reconciled stale: $out"
  printf 'working: resumed on new evidence\n' >> "$state/task-w.status"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" reconcile --seq "$seq")
  [ "$out" = suppressed ] || fail "a resumed worker's stale advisory was not suppressed: $out"

  # Merge delivery ledger: a provably-failed send is replayable; a suppressed
  # or accepted receipt retires it; a cursor-advanced row with no receipt is
  # indeterminate and never replayed.
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" merge-receipt --seq "$seq" --state failed \
    || fail "failed merge receipt refused"
  replay=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" merge-replay) || fail "merge-replay failed"
  assert_contains "$replay" 'task-w pane looks wedged' "merge-replay lost the provably-failed merge"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" merge-receipt --seq "$seq" --state suppressed \
    || fail "suppressed merge receipt refused"
  replay=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" merge-replay) || fail "merge-replay after suppression failed"
  [ -z "$replay" ] || fail "a suppressed merge stayed replayable: $replay"

  seq2=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-w --verdict routine --summary 'task-w status file now unreadable probe') || fail "second append failed"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" handoff-next --seq "$seq" >/dev/null \
    || fail "handoff for the suppressed row refused"
  FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" handoff-next --seq "$seq2" >/dev/null \
    || fail "handoff for the indeterminate row refused"
  replay=$(FM_HOME="$home" "$ROOT/bin/fm-branch-outcome.sh" merge-replay) || fail "merge-replay after indeterminate row failed"
  [ -z "$replay" ] || fail "a cursor-advanced row without a receipt was replayed: $replay"
  pass "the merge ledger replays only provably-failed advisories, never indeterminate or suppressed ones"
}

# --- lease contract -----------------------------------------------------------

test_lease_exclusivity_release_stale_and_sweep() {
  local home out status
  local -x PI_CODING_AGENT=true
  home="$TMP_ROOT/lease-home"
  mkdir -p "$home/state"
  printf '%s\n' "$$" > "$home/state/.lock"

  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim task-1 --actor branch \
    || fail "branch claim failed"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-lease.sh" check task-1) || fail "check missed a held lease"
  case "$out" in
    "branch $$ "*" live") ;;
    *) fail "check misreported the lease: $out" ;;
  esac
  out=$(FM_HOME="$home" FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim task-1 2>&1)
  status=$?
  [ "$status" -eq 6 ] || fail "cross-actor claim exited $status, not the lease refusal 6"
  assert_contains "$out" "leased to the branch supervision actor" "refusal did not name the holder"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim task-1 \
    || fail "same-actor refresh was refused"

  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-lease.sh" release task-1 --actor branch || fail "release failed"
  FM_HOME="$home" "$ROOT/bin/fm-lease.sh" check task-1 >/dev/null && fail "released lease still reported"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-lease.sh" release task-1 --actor branch || fail "idempotent release failed"

  printf 'branch\t999999\t123\n' > "$home/state/.lease-task-dead"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim task-dead \
    || fail "stale lease blocked a live claim"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-lease.sh" check task-dead)
  case "$out" in "main $$ "*) ;; *) fail "stale lease was not taken over: $out" ;; esac
  printf 'branch\t999999\t123\n' > "$home/state/.lease-task-dead2"
  FM_HOME="$home" "$ROOT/bin/fm-lease.sh" sweep || fail "sweep failed"
  [ ! -e "$home/state/.lease-task-dead2" ] || fail "sweep left a provably stale lease"
  [ -e "$home/state/.lease-task-dead" ] || fail "sweep removed a live lease"

  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim backlog --actor branch \
    || fail "backlog lease claim failed"
  out=$(FM_HOME="$home" FM_SUPERVISION_ACTOR=main FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim backlog 2>&1)
  [ $? -eq 6 ] || fail "backlog lease did not enforce exclusivity"
  pass "lease exclusivity, same-actor refresh, release, staleness, and sweep hold"
}

# --- role-partition guards ----------------------------------------------------

test_role_partition_refuses_the_branch_actor() {
  local home status out
  local -x PI_CODING_AGENT=true
  home="$TMP_ROOT/partition-home"
  mkdir -p "$home/state"

  # fm-pr-merge and fm-merge-local refuse the branch outright (before any work).
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-pr-merge.sh" task-x 'https://github.com/o/r/pull/1' >/dev/null 2>&1
  [ $? -eq 6 ] || fail "fm-pr-merge did not refuse the branch actor"
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-merge-local.sh" task-x >/dev/null 2>&1
  [ $? -eq 6 ] || fail "fm-merge-local did not refuse the branch actor"
  # fm-spawn refuses a fresh spawn by the branch.
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-spawn.sh" task-x "$home" --secondmate >/dev/null 2>&1
  [ $? -eq 6 ] || fail "fm-spawn did not refuse a branch fresh spawn"
  # Forced teardown discards work and is refused for the branch.
  out=$(FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$FM_TEST_FORCE_TEARDOWN" "$ROOT/bin/fm-teardown.sh" task-x 2>&1)
  [ $? -eq 6 ] || fail "forced teardown did not refuse the branch actor"
  assert_contains "$out" "cannot discard work" "forced-teardown refusal lost its diagnostic"

  # Ordinary cleanup is shared: the branch is stopped only by the missing task.
  out=$(FM_HOME="$home" FM_SUPERVISION_ACTOR=branch "$ROOT/bin/fm-teardown.sh" task-x 2>&1)
  status=$?
  [ "$status" -ne 0 ] && [ "$status" -ne 6 ] || fail "unforced teardown did not reach its task lookup for the branch actor (exit $status): $out"

  # Main (no actor set) passes every guard: each fails later for its ordinary
  # reason (invalid args / missing task), never the lease refusal 6.
  FM_HOME="$home" "$ROOT/bin/fm-pr-merge.sh" >/dev/null 2>&1
  [ $? -ne 6 ] || fail "fm-pr-merge refused main"
  FM_HOME="$home" "$FM_TEST_FORCE_TEARDOWN" "$ROOT/bin/fm-teardown.sh" task-x >/dev/null 2>&1
  status=$?
  [ "$status" -ne 6 ] || fail "forced teardown refused main"
  pass "the role partition refuses the branch actor from merge, land, fresh spawn, and forced discard"
}

test_send_lease_guard_serializes_a_held_task() {
  local home window out status
  local -x PI_CODING_AGENT=true
  home="$TMP_ROOT/send-guard-home"
  mkdir -p "$home/state"
  printf '%s\n' "$$" > "$home/state/.lock"
  window="fm-send-guard"
  # A meta the target resolver resolves to a real backend target, so the guard
  # is actually reached (a resolution that fails before the guard would let a
  # broken guard pass green).
  printf 'window=%s\nbackend=tmux\n' "$window" > "$home/state/task-guard.meta"
  # First prove the resolver reaches the guard at all: with NO branch lease, the
  # same steer must NOT be refused with the lease-refusal exit 6. This fails if
  # the resolver rejects the target before the guard, so a green result below
  # cannot come from an unresolved target.
  out=$(FM_HOME="$home" "$ROOT/bin/fm-send.sh" task-guard "hello" 2>&1)
  [ "$?" -ne 6 ] || fail "fm-send refused with the lease exit before any lease was held: $out"
  # Branch holds the task's lease.
  FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ "$ROOT/bin/fm-lease.sh" claim task-guard --actor branch \
    || fail "branch lease claim failed"
  # Main's steer of the same task is now refused by the wired fm-send guard with
  # exit 6 and the holder diagnostic, before any backend delivery (the guard
  # runs before the delivery code, so exit 6 is proof of no delivery side effect).
  out=$(FM_HOME="$home" FM_SUPERVISION_ACTOR=main "$ROOT/bin/fm-send.sh" task-guard "hello" 2>&1)
  [ "$?" -eq 6 ] || fail "fm-send did not refuse a main steer while the branch holds the lease: $out"
  assert_contains "$out" "leased to the branch supervision actor" "fm-send refusal lost the holder"
  out=$(FM_HOME="$home" FM_SUPERVISION_ACTOR=main "$ROOT/bin/fm-teardown.sh" task-guard 2>&1)
  [ "$?" -eq 6 ] || fail "fm-teardown did not refuse main while the branch holds the task lease: $out"
  assert_contains "$out" "leased to the branch supervision actor" "fm-teardown refusal lost the holder"
  [ ! -e "$home/state/.fm-lease-command.lock" ] || fail "a refused main mutation left the lease-command lock behind"
  pass "main steer and teardown refuse before mutation while the branch holds the task lease"
}

test_pr_check_lease_guard_serializes_task_metadata() {
  local home out status
  home="$TMP_ROOT/pr-check-guard-home"
  mkdir -p "$home/state"
  printf '%s\n' "$$" > "$home/state/.lock"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-pr-check.sh" task-pr 'https://github.com/example/repo/pull/1' 2>&1)
  status=$?
  [ "$status" -ne 6 ] || fail "fm-pr-check refused without a supervision actor or task lease: $out"
  assert_not_contains "$out" "supervision actor" "fm-pr-check's inert path emitted a lease diagnostic"

  PI_CODING_AGENT=true FM_HOME="$home" FM_SUPERVISION_ACTOR=branch FM_LEASE_HOLDER_PID=$$ \
    "$ROOT/bin/fm-lease.sh" claim task-pr --actor branch || fail "branch PR-task lease claim failed"
  out=$(PI_CODING_AGENT=true FM_HOME="$home" FM_SUPERVISION_ACTOR=main \
    "$ROOT/bin/fm-pr-check.sh" task-pr 'https://github.com/example/repo/pull/1' 2>&1)
  status=$?
  [ "$status" -eq 6 ] || fail "fm-pr-check did not refuse main while branch held the task lease: $out"
  assert_contains "$out" "leased to the branch supervision actor" "fm-pr-check refusal lost the lease holder"
  [ ! -e "$home/state/.fm-lease-command.lock" ] || fail "refused fm-pr-check left the lease-command lock behind"
  pass "fm-pr-check stays inert without supervision and refuses a branch-held task lease"
}

# --- inert in a home that never runs the branch -------------------------------

test_non_branch_home_is_untouched() {
  local home out status
  home="$TMP_ROOT/inert-home"
  mkdir -p "$home/state"

  # No actor variable, no PI_CODING_AGENT: every guard is a silent no-op and
  # main's ordinary failures come through unchanged.
  out=$(FM_HOME="$home" "$ROOT/bin/fm-teardown.sh" task-none 2>&1)
  status=$?
  [ "$status" -ne 6 ] || fail "a non-branch teardown hit the lease refusal"
  assert_not_contains "$out" "cannot discard work" "a non-branch teardown hit the branch-discard refusal"
  assert_not_contains "$out" "supervision actor" "a non-branch teardown hit a lease refusal"

  STATE="$home/state" PI_CODING_AGENT=true FM_SUPERVISION_ACTOR=main bash -c '
    . "$1"
    fm_lease_guard task-none "OMP main steer"
    [ "$FM_LEASE_GUARD_LOCK" = "$STATE/.fm-lease-command.lock" ]
    [ -e "$STATE/.fm-lease-command.lock" ]
    fm_lease_guard_release
    [ ! -e "$STATE/.fm-lease-command.lock" ]
  ' _ "$ROOT/bin/fm-lease-lib.sh" || fail "an explicit OMP main actor did not retain and release the lease-command lock"

  # Pi sets PI_CODING_AGENT in ordinary sessions too. Without an explicit
  # supervision actor or an existing task lease, that ambient marker alone must
  # not retain the OMP branch's global command lock.
  STATE="$home/state" PI_CODING_AGENT=true bash -c '
    . "$1"
    fm_lease_guard task-none "plain Pi steer"
    [ -z "$FM_LEASE_GUARD_LOCK" ]
    [ ! -e "$STATE/.fm-lease-command.lock" ]
  ' _ "$ROOT/bin/fm-lease-lib.sh" || fail "a bare Pi coding-agent marker retained the OMP lease-command lock"

  # A plain main wake drain writes no branch/actor state at all.
  local lib="$ROOT/bin/fm-wake-lib.sh"
  FM_STATE_OVERRIDE="$home/state" bash -c '. "$1"; fm_wake_append "$2" "$3" "$4"' _ "$lib" check "p.check.sh" "check: p" \
    || fail "wake append failed"
  FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2>&1 || fail "plain main drain failed"
  [ ! -e "$home/state/.main-eligible-rows" ] || fail "inert home drain wrote .main-eligible-rows"
  [ ! -e "$home/state/.branch-eligible-rows" ] || fail "inert home drain wrote .branch-eligible-rows"
  local leases
  leases=$(find "$home/state" -maxdepth 1 -name '.lease-*' 2>/dev/null)
  [ -z "$leases" ] || fail "inert home has lease files: $leases"
  pass "a home that never runs the branch has no lease files, no actor state, no retained command lock, and silent guards"
}

test_omp_extension_establishes_main_actor_context() {
  local fixture package_dir out
  fixture="$TMP_ROOT/extension-main-actor"
  package_dir="$fixture/node_modules/@oh-my-pi/pi-coding-agent"
  mkdir -p "$fixture/.omp/extensions/lib" "$package_dir"
  cp "$ROOT/.omp/extensions/fm-branch-supervision-omp.ts" "$fixture/.omp/extensions/fm-branch-supervision-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-model-picker.ts" "$fixture/.omp/extensions/lib/fm-branch-model-picker.ts"
  printf '%s\n' '{"type":"module","exports":{".":"./index.js","./extensibility/legacy-pi-coding-agent-shim":"./coding-shim.js","./extensibility/legacy-pi-ai-shim":"./ai-shim.js"}}' > "$package_dir/package.json"
  printf '%s\n' 'export function createAgentSession() {} export class SessionManager {}' > "$package_dir/index.js"
  printf '%s\n' 'export function createBashToolDefinition() {} export const Type = {};' > "$package_dir/coding-shim.js"
  printf '%s\n' 'export function clampThinkingLevel(_model, level) { return level; }' > "$package_dir/ai-shim.js"

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    node --experimental-strip-types --input-type=module -e '
      await import(process.env.EXTENSION_PATH);
      if (process.env.PI_CODING_AGENT !== "true") throw new Error("coding-agent marker missing");
      if (process.env.FM_SUPERVISION_ACTOR !== "main") throw new Error("main supervision actor missing");
      console.log("main actor established");
    ' 2>&1) || fail "OMP extension load did not establish the main actor context: $out"
  assert_contains "$out" "main actor established" "OMP extension actor probe did not complete"
  pass "OMP extension load establishes the main supervision actor context"
}

test_async_outcome_delivery_keeps_event_loop_responsive_and_ordered() {
  command -v bun >/dev/null 2>&1 || { echo "skip: bun not found for OMP async delivery regression"; return 0; }
  local out ticks deliveries
  out=$(bun - "$ROOT/.omp/extensions/lib/fm-async-exec.ts" <<'JS'
const { runCommandAsync } = await import(process.argv[2]);
let deliveryChain = Promise.resolve();
const deliveries = [];
const enqueue = (label, delay) => {
  const queued = deliveryChain.then(async () => {
    const result = await runCommandAsync("bash", ["-c", `sleep ${delay}; printf '%s' '${label}'`]);
    if (result.status !== 0) throw new Error(`delivery failed for ${label}`);
    deliveries.push(result.stdout);
  });
  deliveryChain = queued.then(() => {}, () => {});
  return queued;
};
let ticks = 0;
const timer = setInterval(() => { ticks += 1; }, 5);
await Promise.all([enqueue("routine", "0.12"), enqueue("captain", "0.02")]);
clearInterval(timer);
if (ticks < 10) throw new Error(`event loop stalled during async outcome delivery: only ${ticks} timer ticks`);
if (deliveries.join(",") !== "routine,captain") throw new Error(`delivery order changed: ${deliveries.join(",")}`);
console.log(`TICKS=${ticks}`);
console.log(`DELIVERIES=${deliveries.join(",")}`);
JS
  ) || fail "async outcome delivery regression harness failed: $out"
  ticks=$(printf '%s\n' "$out" | sed -n 's/^TICKS=//p')
  deliveries=$(printf '%s\n' "$out" | sed -n 's/^DELIVERIES=//p')
  [ "${ticks:-0}" -ge 10 ] || fail "async outcome delivery stalled the event loop: $out"
  [ "$deliveries" = "routine,captain" ] || fail "async outcome delivery reordered outcomes: $out"
  pass "OMP outcome delivery yields to the event loop while preserving routine/captain order"
}

test_omp_scope_resolves_reportable_tasks_from_granted_rows() {
  local state out
  state="$TMP_ROOT/scope-task-resolution/state"
  mkdir -p "$state"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n2\t2\tstale\tdefault:wA:p1\tstale: default:wA:p1\n3\t3\tcheck\tmerge-poll\tcheck: merged\n' > "$state/.wake-queue"
  out=$(STATE_PATH="$state" DISPATCH_PATH="$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" node --experimental-strip-types --input-type=module -e '
    const { scopeForUnreadWake } = await import(process.env.DISPATCH_PATH);
    const scope = scopeForUnreadWake(process.env.STATE_PATH, false);
    if (JSON.stringify(scope.eligibleSeqs) !== JSON.stringify(["1", "2"])) throw new Error(JSON.stringify(scope));
    if (JSON.stringify([...scope.eligibleTasks].sort()) !== JSON.stringify(["task-a"])) throw new Error(JSON.stringify(scope));
    console.log("scope resolved");
  ' 2>&1) || fail "OMP dispatch scope failed: $out"
  assert_contains "$out" "scope resolved" "OMP dispatch scope did not resolve reportable tasks"
  pass "OMP dispatch resolves signal and stale rows to the branch report task and excludes checks"
}

# A merged PR leaves only cleanup, so its row is the one check row the branch
# may take. A task that is held, waiting on a decision, owed a public reply, not
# a ship, or unknown here keeps its landing on main without vetoing the rest.
test_omp_scope_grants_only_plain_landings() {
  local state out task seq=0 url
  state="$TMP_ROOT/scope-landings/state"
  mkdir -p "$state"
  for task in plain held asked linked mention scout nostatus mismatch; do
    printf 'project=project-a\nkind=ship\n' > "$state/$task.meta"
    printf 'done: %s finished\n' "$task" > "$state/$task.status"
  done
  printf 'captain-held: waiting for the captain\n' >> "$state/held.status"
  printf 'needs-decision: pick a route\n' >> "$state/asked.status"
  printf 'ext_request=discord:1\n' >> "$state/linked.meta"
  printf 'x_request=9\n' >> "$state/mention.meta"
  printf 'project=project-a\nkind=scout\n' > "$state/scout.meta"
  rm "$state/nostatus.status"
  for task in plain held asked linked mention scout nostatus unknown; do
    seq=$((seq + 1))
    url="https://github.com/o/r/pull/$seq"
    printf '1\t%s\tcheck\tmerged-%s-%s\tcheck: merge landed: %s %s\n' "$seq" "$task" "$url" "$task" "$url"
  done > "$state/.wake-queue"
  {
    printf '1\t9\tcheck\tmerged-other-https://github.com/o/r/pull/9\tcheck: merge landed: mismatch https://github.com/o/r/pull/9\n'
    printf '1\t10\tcheck\tci-main\tcheck: main is red\n'
    printf '1\t11\tcheck\tmerged-plain-https://github.com/o/r/pull/11\tcheck: merge landed: plain https://github.com/o/r/pull/11\n'
  } >> "$state/.wake-queue"
  out=$(STATE_PATH="$state" DISPATCH_PATH="$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" node --experimental-strip-types --input-type=module -e '
    const { scopeForUnreadWake, landedTaskOfTrigger } = await import(process.env.DISPATCH_PATH);
    for (const heartbeat of [false, true]) {
      const scope = scopeForUnreadWake(process.env.STATE_PATH, heartbeat);
      const got = JSON.stringify([scope.eligible, scope.corrupted, scope.eligibleSeqs, scope.eligibleTasks, scope.landings]);
      const want = JSON.stringify([true, false, ["1"], ["plain"], [{ seq: "1", task: "plain", url: "https://github.com/o/r/pull/1" }]]);
      if (got !== want) throw new Error("heartbeat=" + heartbeat + ": " + got);
    }
    const triggers = ["check: /h/state/plain.check.sh: merged", "check: /h/state/plain.check.sh: review 1", "check: main is red", "signal: plain.status"];
    const tasks = JSON.stringify(triggers.map(landedTaskOfTrigger));
    if (tasks !== JSON.stringify(["plain", "", "", ""])) throw new Error(tasks);
    console.log("landings scoped");
  ' 2>&1) || fail "OMP landing scope failed: $out"
  assert_contains "$out" "landings scoped" "OMP dispatch scope did not scope landings"
  pass "OMP dispatch grants a plain landing and keeps held, undecided, linked, and foreign landings on main"
}

# An unresolvable row vetoes the offer, but the scan still finishes: the
# decision-owned keys and the task identity map the caller's main-routing
# cross-reference needs are still returned alongside the veto.
test_omp_scope_vetoed_scan_keeps_decision_owned_keys() {
  local state out
  state="$TMP_ROOT/scope-vetoed-decision/state"
  mkdir -p "$state"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  # Structural and unknown-kind rows veto the offer. The decision-owned row
  # AFTER them must still surface in needsDecisionKeys.
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\nbroken\n2\tX\tunknown\tghost\tneeds-decision: ghost\n3\t3\tsignal\ttask-d.status\tneeds-decision: task-d.status\n' \
    > "$state/.wake-queue"
  out=$(STATE_PATH="$state" DISPATCH_PATH="$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" node --experimental-strip-types --input-type=module -e '
    const { scopeForUnreadWake } = await import(process.env.DISPATCH_PATH);
    const scope = scopeForUnreadWake(process.env.STATE_PATH, false);
    if (scope.eligible !== false) throw new Error("vetoed scan reported eligible: " + JSON.stringify(scope));
    if (scope.corrupted !== true) throw new Error("vetoed scan reported clean: " + JSON.stringify(scope));
    if (JSON.stringify(scope.needsDecisionKeys) !== JSON.stringify(["task-d.status"])) {
      throw new Error("vetoed scan lost the decision-owned key: " + JSON.stringify(scope));
    }
    if (scope.taskByWakeKey["task-a.status"] !== "task-a") {
      throw new Error("vetoed scan lost the task identity map: " + JSON.stringify(scope));
    }
    console.log("scope veto kept decision keys");
  ' 2>&1) || fail "OMP vetoed dispatch scope failed: $out"
  assert_contains "$out" "scope veto kept decision keys" "vetoed dispatch scope dropped its decision-owned keys"
  pass "a vetoed dispatch scope still returns its decision-owned keys and task identity map"
}

# --- completion delivery contract ---------------------------------------------

# Build a fixture home plus a Node driver that loads the real extension under a
# stubbed OMP SDK, owns the fleet lock, fires session_start, then runs the
# scenario's steps.json: each "wake" step emits a dispatch offer and awaits its
# settlement, and the consume steps fire main's consumption events. The fake
# branch session's prompt runs the scenario's prompt script, which drives the
# real fm_branch_report tool exactly as a branch model would.
make_omp_branch_driver_fixture() {  # <fixture-dir>
  local fixture=$1 package_dir
  package_dir="$fixture/node_modules/@oh-my-pi/pi-coding-agent"
  mkdir -p "$fixture/.omp/extensions/lib" "$package_dir"
  cp "$ROOT/.omp/extensions/fm-branch-supervision-omp.ts" "$fixture/.omp/extensions/fm-branch-supervision-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-model-picker.ts" "$fixture/.omp/extensions/lib/fm-branch-model-picker.ts"
  printf '%s\n' '{"type":"module","exports":{".":"./index.js","./extensibility/legacy-pi-coding-agent-shim":"./coding-shim.js","./extensibility/legacy-pi-ai-shim":"./ai-shim.js"}}' > "$package_dir/package.json"
  cat > "$package_dir/index.js" <<'JS'
export async function createAgentSession(opts) {
  globalThis.__customTools = opts.customTools;
  return {
    session: {
      async prompt() {
        globalThis.__promptMirrorSends.push([...globalThis.__mirrorSends]);
        await globalThis.__branchPrompt();
      },
      async sendCustomMessage(message) {
        // Mirror sends are branch-visible delivery: record content in order.
        // failMirrorSendsOnce throws once per listed substring, so a test
        // can park a batch mid-flush and prove the cursor stays put.
        globalThis.__mirrorSends = globalThis.__mirrorSends ?? [];
        globalThis.__failMirrorOnce = globalThis.__failMirrorOnce ?? [];
        const content = String(message?.content ?? "");
        const index = globalThis.__failMirrorOnce.findIndex((m) => content.includes(m));
        if (index >= 0) {
          globalThis.__failMirrorOnce.splice(index, 1);
          throw new Error("mirror send refused");
        }
        globalThis.__mirrorSends.push(content);
      },
      beginDispose() {},
      async dispose() {},
    },
  };
}
export class SessionManager {
  // The branch owns no dialog; MAIN dialog lives on this stubbed main
  // session manager, so turn_end mirror scenarios can stage captain/assistant
  // entries for collection.
  static mainEntries = [];
  static async open() { return new SessionManager(); }
  static inMemory() { return new SessionManager(); }
  async persistCopy() { return this; }
  getSessionFile() { return `${process.env.FM_STATE_OVERRIDE}/main.session.jsonl`; }
  getEntries() { return SessionManager.mainEntries; }
}
JS
  cat > "$package_dir/coding-shim.js" <<'JS'
export function createBashToolDefinition() { return { name: "bash" }; }
const passthrough = (x) => x;
export const Type = { Object: passthrough, String: passthrough, Number: passthrough, Boolean: passthrough, Optional: passthrough, Union: passthrough, Literal: passthrough };
JS
  printf '%s\n' 'export function clampThinkingLevel(_model, level) { return level; }' > "$package_dir/ai-shim.js"
  cat > "$fixture/driver.mjs" <<'JS'
import { readFileSync, writeFileSync } from "node:fs";
import { execSync } from "node:child_process";
const state = process.env.FM_STATE_OVERRIDE;
const scenario = JSON.parse(readFileSync(process.env.SCENARIO_PATH, "utf8"));
const handlers = new Map();
const sends = [];
const results = [];
// failSendsOnce lists substrings: the FIRST sendMessage whose content matches
// each entry throws once, so a scenario can force a provably-failed merge
// delivery and then let the replay succeed (issue #74 replay seam).
const failOnce = [...(scenario.failSendsOnce ?? [])];
globalThis.__failMirrorOnce = [...(scenario.failMirrorSendsOnce ?? [])];
globalThis.__mirrorSends = [];
globalThis.__promptMirrorSends = [];
let stepIndex = 0;
const pi = {
  on(name, fn) { handlers.set(name, fn); },
  events: { on(name, fn) { handlers.set(`evt:${name}`, fn); } },
  sendMessage(message, opts) {
    const content = String(message.content);
    const index = failOnce.findIndex((m) => content.includes(m));
    if (index >= 0) {
      failOnce.splice(index, 1);
      throw new Error("send refused");
    }
    sends.push({ content: message.content, display: message.display !== false, triggerTurn: opts?.triggerTurn === true, step: stepIndex });
  },
  registerCommand() {},
  registerTool() {},
};
const sdk = await import("@oh-my-pi/pi-coding-agent");
const { default: extension } = await import(process.env.EXTENSION_PATH);
const { FM_BRANCH_DISPATCH_EVENT } = await import(process.env.DISPATCH_PATH);
extension(pi);
if (!handlers.has("turn_end") || !handlers.has(`evt:${FM_BRANCH_DISPATCH_EVENT}`)) {
  console.log(JSON.stringify({ results, sends, fatal: "branch extension handlers not registered (worker env leak? FM_TASK_ID must be unset)" }));
  process.exit(3);
}
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
const driverPid = process.pid;
globalThis.__branchPrompt = async () => {
  const report = globalThis.__customTools.find((tool) => tool.name === "fm_branch_report");
  const actions = globalThis.__promptActions ?? scenario.prompt ?? [];
  for (const action of actions) {
    if (action.hold_delivery) {
      // Hold the DELIVERY chain itself: overlay fm-branch-outcome.sh under
      // the fixture root (the extension resolves it via FM_ROOT_OVERRIDE)
      // with a wrapper that signals append entry, then parks until the
      // release file appears. The queued report unit then occupies
      // deliveryChain - exactly what the original turn_end handler awaited
      // before collecting.
      const fs = await import("node:fs");
      const gate = action.hold_delivery;
      fs.mkdirSync(`${gate.root}/bin`, { recursive: true });
      // The busy fixture symlinks the whole real bin; remove the link first
      // so the shadow below cannot follow it into the real worktree.
      fs.rmSync(`${gate.root}/bin/fm-branch-outcome.sh`, { force: true });
      fs.writeFileSync(`${gate.root}/bin/fm-branch-outcome.sh`, `#!/usr/bin/env bash\nset -u\nif [ "\${1:-}" = append ]; then\n  : > "${gate.dir}/append-entered"\n  for i in $(seq 1 1200); do [ -e "${gate.release}" ] && break; sleep 0.05; done\nfi\nexec "${gate.real}" "$@"\n`, { mode: 0o755 });
      results.push({ delivery_held: true });
    } else if (action.exec) {
      execSync(action.exec, { shell: "/bin/bash", stdio: "pipe" });
      results.push({ exec: action.exec });
    } else if (action.report) {
      const result = await report.execute("call-1", action.report);
      results.push({ report: action.report.task, isError: result.isError === true, text: result.content?.[0]?.text ?? "" });
    }
  }
};
let seq = 0;
for (const step of scenario.steps) {
  stepIndex += 1;
  if (step.wake) {
    globalThis.__promptActions = step.prompt ?? (step.report ? [{ report: step.report }] : (scenario.prompt ?? []));
    seq += 1;
    const offer = {
      message: step.wake,
      projects: [],
      heartbeat: /^heartbeat($|:)/.test(step.wake),
      eligible: true,
      accepted: false,
      settlement: Promise.resolve(),
      accept(settlement = Promise.resolve()) { this.accepted = true; this.settlement = settlement; },
    };
    handlers.get(`evt:${FM_BRANCH_DISPATCH_EVENT}`)?.(offer);
    let rejected = "";
    try {
      await offer.settlement;
    } catch (error) {
      rejected = error instanceof Error ? error.message : String(error);
    }
    results.push({ wake: step.wake, accepted: offer.accepted, rejected });
  } else if (step.wake_bg) {
    // Dispatch without awaiting settlement: the branch prompt parks on the
    // scenario's gate file while the test proceeds to time turn_end against
    // the busy chain, then releases the gate and drains below.
    globalThis.__promptActions = step.prompt ?? (step.report ? [{ report: step.report }] : (scenario.prompt ?? []));
    seq += 1;
    const offer = {
      message: step.wake_bg,
      projects: [],
      heartbeat: /^heartbeat($|:)/.test(step.wake_bg),
      eligible: true,
      accepted: false,
      settlement: Promise.resolve(),
      accept(settlement = Promise.resolve()) { this.accepted = true; this.settlement = settlement; },
    };
    handlers.get(`evt:${FM_BRANCH_DISPATCH_EVENT}`)?.(offer);
    globalThis.__bgSettlements = globalThis.__bgSettlements ?? [];
    globalThis.__bgSettlements.push(offer.settlement);
    results.push({ wake_bg: step.wake_bg, accepted: offer.accepted });
  } else if (step.yield) {
    // Let already-queued chain work run to completion while the scenario
    // holds its current lock state: this is what forces the dropped batch's
    // ownership check to execute while ownership is still absent.
    await new Promise((r) => setTimeout(r, 0));
    await new Promise((r) => setTimeout(r, 50));
    results.push({ yielded: true });
  } else if (step.assert_no_cursor) {
    // Proves the cursor stayed put at the failure point itself, not merely
    // in the final state: read the cursor file inside the run, right after
    // the rejected wake settles and before any retry.
    const { existsSync: existsCursor } = await import("node:fs");
    results.push({ cursor_absent: !existsCursor(`${state}/.branch-mirror-cursor`) });
  } else if (step.clear_mirror_failures) {
    globalThis.__failMirrorOnce = [];
    results.push({ mirror_failures_cleared: true });
  } else if (step.drain_bg) {
    const pending = globalThis.__bgSettlements ?? [];
    globalThis.__bgSettlements = [];
    for (const settlement of pending) {
      let rejected = "";
      try {
        await settlement;
      } catch (error) {
        rejected = error instanceof Error ? error.message : String(error);
      }
      results.push({ wake_bg_settled: true, rejected });
    }
  } else if (step.wait_for_file) {
    const { existsSync: existsForWait } = await import("node:fs");
    for (let i = 0; i < 400 && !existsForWait(step.wait_for_file); i += 1) {
      await new Promise((r) => setTimeout(r, 50));
    }
    results.push({ waited_for_file: existsForWait(step.wait_for_file) });
  } else if (step.restore_lock) {
    writeFileSync(`${state}/.lock`, `${driverPid}\n`);
    results.push({ lock_restored: true });
  } else if (step.exec) {
    execSync(step.exec, { shell: "/bin/bash", stdio: "pipe" });
    results.push({ exec: step.exec });
  } else if (step.turn_end) {
    const turnEnd = handlers.get("turn_end");
    const startedAt = Date.now();
    const ctx = { sessionManager: new sdk.SessionManager() };
    const reply = step.completed_reply ? { role: "assistant", content: step.completed_reply, timestamp: Date.now() } : undefined;
    const returned = turnEnd?.({ message: reply }, ctx);
    // OMP may persist message_end only after turn_end handlers return.
    if (reply) sdk.SessionManager.mainEntries.push({ type: "message", message: reply });
    if (returned instanceof Promise) {
      const timeout = new Promise((resolve) => setTimeout(() => resolve("timeout"), step.turn_end_timeout_ms ?? 1000));
      const outcome = await Promise.race([returned.then(() => "settled"), timeout]);
      results.push({ turn_end: true, elapsed_ms: Date.now() - startedAt, outcome });
    } else {
      results.push({ turn_end: true, elapsed_ms: Date.now() - startedAt, outcome: "sync" });
    }
  } else if (step.session_switch) {
    handlers.get("session_switch")?.({}, {});
    results.push({ session_switch: true });
  } else if (step.consume_all) {
    handlers.get("before_agent_start")?.();
    results.push({ consumed: "all" });
  } else if (step.consume_content) {
    handlers.get("message_start")?.({ message: { role: "user", content: step.consume_content } });
    results.push({ consumed: "content" });
  } else if (step.mirror) {
    for (const item of step.mirror) {
      sdk.SessionManager.mainEntries.push({ type: "message", message: { role: item.role, content: item.text } });
    }
    results.push({ mirrored: step.mirror.length });
  } else {
    // Hard error: a silently-ignored step invalidates the scenario that
    // declared it (this once hid consume_content and broke redelivery).
    throw new Error(`unknown driver step: ${JSON.stringify(step)}`);
  }
}
console.log(JSON.stringify({ results, sends, mirrorSends: globalThis.__mirrorSends ?? [], promptMirrorSends: globalThis.__promptMirrorSends }));
JS
}

# A routine verdict on a granted completion still owes the captain a turn:
# the merge takes the captain delivery shape (triggerTurn, silent display)
# because the completion it covers has no delivery receipt yet.
test_routine_verdict_on_granted_completion_opens_a_main_turn() {
  local fixture state out
  fixture="$TMP_ROOT/completion-turn"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'done: task-a finished\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "task-a finished" } }],
  "steps": [{ "wake": "signal: task-a" }]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "routine-completion driver failed: $out"

  assert_contains "$out" '"accepted":true' "the completion wake was not accepted by the branch"
  assert_contains "$out" '"rejected":""' "the completion wake settlement rejected: $out"
  assert_contains "$out" '"content":"task-a: task-a finished","display":false,"triggerTurn":true' \
    "a routine verdict on an undelivered completion did not open a captain turn: $out"
  ! printf '%s' "$out" | grep -F 'Undelivered completions await relay' >/dev/null \
    || fail "the just-merged completion was redundantly re-sent by the redelivery pass: $out"
  [ ! -e "$state/.branch-eligible-rows" ] || fail "the settled wake left its eligible-rows grant behind"
  [ ! -e "$state/.branch-eligible-status" ] || fail "the settled wake left its status snapshot behind"
  pass "a routine verdict on a granted completion opens a captain turn and settles"
}

# Cleanup deletes the landed task's own records before the branch reports it.
# The captain must still hear about the merge, with its link, whatever verdict
# the branch chose; and a landing acknowledged without any report must reach
# main instead of vanishing with its row.
test_landing_reaches_main_after_cleanup_or_without_a_report() {
  local fixture state out url=https://github.com/o/r/pull/7
  fixture="$TMP_ROOT/landing-note"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'done: PR ready\nblocked: waiting on the merge\n' > "$state/task-a.status"
  printf 'project=project-a\nkind=ship\n' | tee "$state/task-a.meta" > "$state/task-b.meta"
  printf 'done: PR ready\n' > "$state/task-b.status"
  printf '1\t1\tcheck\tmerged-task-a-%s\tcheck: merge landed: task-a %s\n' "$url" "$url" > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<JSON
{
  "steps": [
    { "wake": "check: $state/task-a.check.sh: merged", "prompt": [
      { "exec": "rm $state/task-a.status $state/task-a.meta && : > $state/.wake-queue" },
      { "report": { "task": "task-a", "verdict": "routine", "summary": "task-a is merged and cleaned up" } }
    ] },
    { "exec": "printf '1\\t2\\tcheck\\tmerged-task-b-${url}2\\tcheck: merge landed: task-b ${url}2\\n1\\t3\\theartbeat\\theartbeat\\theartbeat\\n' > $state/.wake-queue" },
    { "wake": "heartbeat", "prompt": [
      { "exec": "rm $state/task-b.status $state/task-b.meta && : > $state/.wake-queue" },
      { "report": { "task": "fleet", "verdict": "routine", "summary": "fleet reviewed" } }
    ] }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "landing driver failed: $out"

  assert_contains "$out" 'task-a.check.sh: merged","accepted":true,"rejected":""' "a reported landing did not settle: $out"
  assert_contains "$out" "\"content\":\"task-a: task-a is merged and cleaned up $url\",\"display\":false,\"triggerTurn\":true" \
    "the landing note lost its captain turn or its PR link: $out"
  assert_contains "$out" 'without reporting the merged PR of task-b' "an unreported landing settled: $out"
  assert_contains "$out" "task-b: PR merged, but its cleanup was not reported; check whether the task is closed. ${url}2\",\"display\":false,\"triggerTurn\":true" \
    "an acknowledged, unreported landing never reached main: $out"
  pass "a landing reaches main with its PR link after cleanup, and even when the branch never reports it"
}

# The settle check is per granted task: reporting one granted completion while
# a second granted completion stays unreported must reject the settlement and
# release the grant, never settle silently.
test_mixed_grant_settle_rejects_an_unreported_completion() {
  local fixture state out
  fixture="$TMP_ROOT/mixed-grant"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'done: task-a finished\n' > "$state/task-a.status"
  printf 'done: task-b finished\n' > "$state/task-b.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf 'project=project-a\nwindow=default:wB:p1\n' > "$state/task-b.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n2\t2\tsignal\ttask-b.status\tsignal: task-b\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "task-a finished" } }],
  "steps": [{ "wake": "signal: task-a and task-b" }]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "mixed-grant driver failed: $out"

  assert_contains "$out" '"accepted":true' "the mixed-grant wake was not accepted by the branch"
  assert_contains "$out" 'undelivered granted completion for task-b' \
    "the settle check did not name the unreported granted completion: $out"
  [ ! -e "$state/.branch-eligible-rows" ] || fail "a rejected settlement left its eligible-rows grant behind"
  [ ! -e "$state/.branch-eligible-status" ] || fail "a rejected settlement left its status snapshot behind"
  pass "a settled prompt that leaves a granted completion unreported rejects and releases the grant"
}

# Issue #74: the merge boundary re-reads durable state before the note enters
# main's queue. Here the decision the wake granted resolves between the grant
# snapshot and the report's merge - the stored advisory is superseded, so
# nothing reaches sendMessage and the report tells the branch so.
test_branch_merge_suppresses_a_resolved_decision_advisory() {
  local fixture state out
  fixture="$TMP_ROOT/advisory-suppress"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'needs-decision [key=theme]: which palette\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "prompt": [
    { "exec": "printf 'resolved [key=theme]: captain picked dark\\n' >> \"$FM_STATE_OVERRIDE/task-a.status\"" },
    { "report": { "task": "task-a", "verdict": "captain", "summary": "task-a waits on the palette choice" } }
  ],
  "steps": [{ "wake": "signal: task-a" }]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "suppressed-decision driver failed: $out"

  assert_contains "$out" '"accepted":true' "the decision wake was not accepted"
  assert_contains "$out" '"rejected":""' "the suppressed-merge wake did not settle: $out"
  assert_contains "$out" 'superseded before delivery' \
    "the report did not tell the branch its advisory was suppressed: $out"
  ! printf '%s' "$out" | grep -F 'task-a waits on the palette choice' | grep -F '"triggerTurn":true' >/dev/null \
    || fail "a superseded decision advisory entered main's queue: $out"
  grep -F '"seq":1,"state":"suppressed"' "$state/branch-merge-deliveries.jsonl" >/dev/null \
    || fail "the suppressed merge did not record its receipt: $(cat "$state/branch-merge-deliveries.jsonl" 2>/dev/null)"
  pass "a decision advisory resolved before merge never enters main's queue"
}

# The stale-pane wake marks its outcome a stopped-worker advisory; a status
# append past the granted revision supersedes it before the merge is sent.
test_branch_merge_suppresses_a_stale_worker_advisory() {
  local fixture state out
  fixture="$TMP_ROOT/advisory-worker"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'working: building phase two\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tstale\tdefault:wA:p1\tstale: default:wA:p1\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "prompt": [
    { "exec": "printf 'working: resumed on new evidence\\n' >> \"$FM_STATE_OVERRIDE/task-a.status\"" },
    { "report": { "task": "task-a", "verdict": "routine", "summary": "task-a pane looks wedged" } }
  ],
  "steps": [{ "wake": "stale: default:wA:p1" }]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "suppressed-worker driver failed: $out"

  assert_contains "$out" '"accepted":true' "the stale wake was not accepted"
  assert_contains "$out" 'superseded before delivery' \
    "the worker advisory was not suppressed after the task resumed: $out"
  ! printf '%s' "$out" | grep -F 'looks wedged' >/dev/null \
    || fail "a stopped-worker advisory delivered after the worker resumed: $out"
  pass "a stopped-worker advisory is suppressed when the status log moved past it"
}

# A merge note whose send provably fails stays replayable - but only while the
# advisory is still current. Two scenarios share the shape: the first wake's
# merge throws before acceptance, then a second settled wake runs the replay
# pass. Still-current replays resend; a keyed resolution between the attempts
# suppresses the retry.
test_branch_failed_merge_replays_only_while_current() {
  local fixture state out mode
  for mode in still-current resolved-before-retry; do
    fixture="$TMP_ROOT/merge-replay-$mode"
    state="$fixture/state"
    make_omp_branch_driver_fixture "$fixture"
    mkdir -p "$state"
    printf 'needs-decision [key=route]: pick the route\n' > "$state/task-a.status"
    printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
    printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
    if [ "$mode" = still-current ]; then
      cat > "$fixture/steps.json" <<'JSON'
{
  "failSendsOnce": ["task-a: task-a waits on the route"],
  "steps": [
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "captain", "summary": "task-a waits on the route" } }] },
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "task-a still deciding" } }] }
  ]
}
JSON
    else
      cat > "$fixture/steps.json" <<'JSON'
{
  "failSendsOnce": ["task-a: task-a waits on the route"],
  "steps": [
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "captain", "summary": "task-a waits on the route" } }] },
    { "exec": "printf 'resolved [key=route]: take the safe route\\n' >> \"$FM_STATE_OVERRIDE/task-a.status\"" },
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "task-a resolved and continued" } }] }
  ]
}
JSON
    fi

    out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
      FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
      EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
      DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
      SCENARIO_PATH="$fixture/steps.json" \
      node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
      || fail "$mode merge-replay driver failed: $out"

    if [ "$mode" = still-current ]; then
      printf '%s' "$out" | grep -c 'task-a waits on the route' | grep -qx '1' \
        || fail "still-current: the failed merge was not replayed once: $out"
      printf '%s' "$out" | grep -F 'task-a: task-a waits on the route","display":false,"triggerTurn":true' >/dev/null \
        || fail "still-current: the replayed merge lost its captain shape: $out"
      grep -F '"seq":1,"state":"accepted"' "$state/branch-merge-deliveries.jsonl" >/dev/null \
        || fail "still-current: the successful replay recorded no accepted receipt"
    else
      ! printf '%s' "$out" | grep -F 'task-a waits on the route' | grep -F '"triggerTurn"' >/dev/null \
        || fail "resolved: the superseded merge was resent on replay: $out"
      printf '%s' "$out" | grep -F 'task-a resolved and continued' >/dev/null \
        || fail "resolved: the fresh advisory did not deliver: $out"
      grep -F '"seq":1,"state":"suppressed"' "$state/branch-merge-deliveries.jsonl" >/dev/null \
        || fail "resolved: the suppressed replay recorded no receipt"
    fi
  done
  pass "a failed merge replays while current and is suppressed after a keyed resolution"
}

# turn_end must never wait on the serialized delivery chain: a branch wake
# dispatched in the background parks its prompt on a gate file (chain busy),
# and the handler invoked against that busy chain still resolves immediately
# instead of timing out behind it. The gate then releases and the wake drains.
test_turn_end_returns_without_waiting_for_a_busy_chain() {
  local fixture state out gate_dir release entered
  fixture="$TMP_ROOT/turnend-busy"
  state="$fixture/state"
  gate_dir="$fixture/gate"
  release="$gate_dir/release"
  entered="$gate_dir/append-entered"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state" "$gate_dir" "$fixture/bin"
  # The extension resolves every helper script via FM_ROOT_OVERRIDE, so point
  # it at the fixture root overlaid with the real bin (plus the .agents tree
  # the prompt generator reads): the hold_delivery prompt action below can
  # then shadow fm-branch-outcome.sh to park the delivery chain in a report.
  for f in "$ROOT"/bin/*; do ln -s "$f" "$fixture/bin/$(basename "$f")"; done
  rm -f "$fixture/bin/fm-branch-outcome.sh"
  ln -s "$ROOT/.agents" "$fixture/.agents"
  git init -q -b main "$fixture"
  : > "$fixture/AGENTS.md"
  printf 'working: task-a started\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<JSON
{
  "steps": [
    { "wake_bg": "signal: task-a",
      "prompt": [
        { "hold_delivery": { "root": "$fixture", "dir": "$gate_dir", "release": "$release", "real": "$ROOT/bin/fm-branch-outcome.sh" } },
        { "report": { "task": "task-a", "verdict": "routine", "summary": "task-a handled after the gate" } }
      ] },
    { "wait_for_file": "$entered" },
    { "mirror": [{ "role": "user", "text": "captain: ship it" }] },
    { "turn_end": true, "turn_end_timeout_ms": 2000 },
    { "exec": "touch $release" },
    { "drain_bg": true }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types --unhandled-rejections=strict "$fixture/driver.mjs" 2>&1) \
    || fail "busy-chain turn_end driver failed: $out"

  assert_contains "$out" '"wake_bg":"signal: task-a","accepted":true' "the background wake was not accepted: $out"
  # The append-entered marker proves a delivery unit was in flight when the
  # handler ran: the original code awaited exactly this queue before
  # collecting, so timing out here is the reported defect, not shape.
  assert_contains "$out" '"waited_for_file":true' "the delivery hold was never proven entered: $out"
  assert_contains "$out" '"turn_end":true' "turn_end produced no result: $out"
  ! printf '%s' "$out" | grep -F '"outcome":"timeout"' >/dev/null \
    || fail "turn_end waited on the busy delivery chain: $out"
  printf '%s' "$out" | grep -F '"outcome":"sync"' >/dev/null \
    || fail "turn_end did not return synchronously: $out"
  assert_contains "$out" '"wake_bg_settled":true,"rejected":""' "the held wake did not settle after release: $out"
  pass "turn_end resolves without waiting while the delivery chain is busy"
}
# The mirror batch queued at turn_end still reaches the branch before any
# wake queued after that turn: the branch-visible mirror sends land first in
# order, and the cursor advances only after the full flush.
test_turn_end_mirror_lands_before_a_later_wake() {
  local fixture state out
  fixture="$TMP_ROOT/turnend-order"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'working: task-a started\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "mirror": [
      { "role": "user", "text": "captain: ship the first item" },
      { "role": "assistant", "text": "main: first acknowledged" },
      { "role": "user", "text": "captain: ship the second item" }
    ] },
    { "turn_end": true, "turn_end_timeout_ms": 2000, "completed_reply": "main: second acknowledged" },
    { "wake": "signal: task-a",
      "prompt": [
        { "report": { "task": "task-a", "verdict": "routine", "summary": "saw the mirror" } }
      ] }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types --unhandled-rejections=strict "$fixture/driver.mjs" 2>&1) \
    || fail "mirror-order driver failed: $out"

  assert_contains "$out" '"accepted":true' "the wake after turn_end was not accepted: $out"
  assert_contains "$out" '"rejected":""' "the wake after turn_end did not settle: $out"
  assert_contains "$out" '"promptMirrorSends":[["[captain] captain: ship the first item","[main] main: first acknowledged","[captain] captain: ship the second item","[main] main: second acknowledged"]]' \
    "the mirror batch was not visible in order at the later wake prompt entry: $out"
  assert_equals '{"file":"'"$state"'/main.session.jsonl","index":3}' "$(cat "$state/.branch-mirror-cursor")" \
    "the mirror cursor did not advance to the flushed batch"
  pass "mirrored dialog from a turn reaches the branch before a later wake"
}

# Opt-in real-SDK event timing check; the provider is local and uses no credentials.
test_turn_end_dialog_with_real_sdk() {
  local fixture package_dir node_modules
  package_dir=${FM_OMP_PACKAGE_DIR:-}
  if [ -z "$package_dir" ]; then
    echo "skip: set FM_OMP_PACKAGE_DIR for the real-SDK dialog regression"
    return 0
  fi
  command -v bun >/dev/null 2>&1 || fail "bun is required for the real-SDK dialog regression"
  [ -f "$package_dir/package.json" ] || fail "OMP SDK package is missing: $package_dir"
  fixture="$TMP_ROOT/turnend-sdk"
  mkdir -p "$fixture/.omp/extensions/lib" "$fixture/state" "$fixture/config"
  cp "$ROOT/.omp/extensions/fm-branch-supervision-omp.ts" "$fixture/.omp/extensions/"
  cp "$ROOT/.omp/extensions/lib/"{fm-branch-dispatch,fm-async-exec,fm-branch-model-picker}.ts "$fixture/.omp/extensions/lib/"
  cp "$ROOT/tests/fm-omp-branch-dialog-sdk.mjs" "$fixture/driver.mjs"
  node_modules=$(cd "$package_dir/../.." && pwd)
  ln -s "$node_modules" "$fixture/node_modules"
  env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    PI_CODING_AGENT_DIR="$fixture/agent" FM_OMP_PACKAGE_DIR="$package_dir" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    bun "$fixture/driver.mjs" || fail "real-SDK completed reply regression failed"
}

# A mid-flush mirror failure keeps the cursor put: the first send lands, the
# second throws, and the cursor file stays absent until a retry completes the
# batch.
test_turn_end_mirror_failure_holds_the_cursor() {
  local fixture state out
  fixture="$TMP_ROOT/turnend-mirror-fail"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'working: task-a started\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "failMirrorSendsOnce": ["second item"],
  "steps": [
    { "mirror": [
      { "role": "user", "text": "captain: ship the first item" },
      { "role": "user", "text": "captain: ship the second item" }
    ] },
    { "turn_end": true, "turn_end_timeout_ms": 2000 },
    { "wake": "signal: task-a",
      "prompt": [
        { "report": { "task": "task-a", "verdict": "routine", "summary": "first attempt, flush fails" } }
      ] },
    { "assert_no_cursor": true },
    { "clear_mirror_failures": true },
    { "wake": "signal: task-a",
      "prompt": [
        { "report": { "task": "task-a", "verdict": "routine", "summary": "retry after the failed flush" } }
      ] }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types --unhandled-rejections=strict "$fixture/driver.mjs" 2>&1) \
    || fail "mirror-failure driver failed: $out"

  assert_contains "$out" '"rejected":"mirror send refused"' "the failed flush did not reject the first wake: $out"
  assert_contains "$out" '"cursor_absent":true' "the cursor file existed at the failure point, before any retry: $out"
  # Same-process retry: the failed items stay in pendingMirror, so the second
  # wake's pre-prompt flush retries them to completion and only then advances
  # the cursor. Final branch-visible order: first, then the retried second.
  assert_contains "$out" '"mirrorSends":["[captain] captain: ship the first item","[captain] captain: ship the second item"]' \
    "the failed mirror batch was not retried to completion in order: $out"
  assert_equals '{"file":"'"$state"'/main.session.jsonl","index":2}' "$(cat "$state/.branch-mirror-cursor")" \
    "the mirror cursor advanced before the full batch reached the branch"
  pass "a failed mirror send holds the cursor until the retry completes"
}
# A generation change or lost lock ownership between the turn end and the
# chain run drops the batch: no mirror send, no cursor advance, no rejection.
# A later wake then creates the branch and drains: the dropped text must never
# arrive there, proving the drop rather than a lingering queue.
test_turn_end_batch_drops_on_generation_change_or_lock_loss() {
  local fixture state out mode
  for mode in generation lock; do
    fixture="$TMP_ROOT/turnend-drop-$mode"
    state="$fixture/state"
    make_omp_branch_driver_fixture "$fixture"
    mkdir -p "$state"
    printf 'working: task-a started\n' > "$state/task-a.status"
    printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
    printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
    if [ "$mode" = generation ]; then
      # session_switch fires before the queued chain run: the generation
      # mismatch drops the batch, and the boundary also resets collection.
      # The later wake builds a fresh branch in the new generation, proving
      # the chain is not wedged by the drop.
      cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "mirror": [{ "role": "user", "text": "captain: ship the dropped item" }] },
    { "turn_end": true, "turn_end_timeout_ms": 2000 },
    { "session_switch": true },
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "fresh generation wake" } }] }
  ]
}
JSON
    else
      # The lock is removed before the queued chain run: the ownership check
      # drops the batch before collection, so the anchor never advances.
      # restore_lock then re-arms ownership so the later wake proves the
      # chain still drains.
      cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "mirror": [{ "role": "user", "text": "captain: ship the dropped item" }] },
    { "turn_end": true, "turn_end_timeout_ms": 2000 },
    { "exec": "rm -f \"$FM_STATE_OVERRIDE/.lock\"" },
    { "yield": true },
    { "restore_lock": true },
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "post-restore wake" } }] }
  ]
}
JSON
    fi

    out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
      FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
      EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
      DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
      SCENARIO_PATH="$fixture/steps.json" \
      node --experimental-strip-types --unhandled-rejections=strict "$fixture/driver.mjs" 2>&1) \
      || fail "$mode drop driver failed: $out"
    # No mirror send may carry the dropped turn's batch under the old
    # ownership: the generation boundary resets collection, and the lock
    # loss returns before collectMainDialog runs, so the dropped batch is
    # never collected, never queued, and never sent. The later wake still
    # settles, proving the drop left no rejection on the chain.
    assert_contains "$out" '"turn_end":true,"elapsed_ms":' "the turn_end step produced no result: $out"
    ! printf '%s' "$out" | grep -F '"outcome":"timeout"' >/dev/null \
      || fail "$mode: turn_end awaited the chain instead of dropping: $out"
    assert_contains "$out" '"wake":"signal: task-a","accepted":true,"rejected":""' \
      "$mode: the later wake did not settle after the drop: $out"
    ! printf '%s' "$out" | grep -F 'ship the dropped item' >/dev/null \
      || fail "$mode: the dropped batch reached the branch on the later drain: $out"
    [ ! -e "$state/.branch-mirror-cursor" ] \
      || fail "$mode: the dropped batch advanced the cursor: $out"
  done
  pass "a generation change or lost ownership drops the queued mirror batch"
}
# The branch-side retry: a completion whose merge main already consumed is
# re-sent once on the next wake's post-settle pass, then never again - the
# durable receipt, not the send, is what discharges the obligation.
test_consumed_completion_is_redelivered_once_per_generation() {
  local fixture state out redeliveries
  fixture="$TMP_ROOT/completion-redelivery"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'done: task-a finished\n' > "$state/task-a.status"
  printf 'done: task-b finished\n' > "$state/task-b.status"
  printf 'done: task-c finished\n' > "$state/task-c.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf 'project=project-a\nwindow=default:wB:p1\n' > "$state/task-b.meta"
  printf 'project=project-a\nwindow=default:wC:p1\n' > "$state/task-c.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n2\t2\tsignal\ttask-b.status\tsignal: task-b\n3\t3\tsignal\ttask-c.status\tsignal: task-c\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "wake": "signal: task-a", "report": { "task": "task-a", "verdict": "routine", "summary": "task-a finished" } },
    { "consume_content": "task-a: task-a finished" },
    { "wake": "signal: task-b", "report": { "task": "task-b", "verdict": "routine", "summary": "task-b finished" } },
    { "wake": "signal: task-c", "report": { "task": "task-c", "verdict": "routine", "summary": "task-c finished" } }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "redelivery driver failed: $out"

  redeliveries=$(printf '%s' "$out" | grep -o 'Undelivered completions await relay' | wc -l | tr -d ' ')
  [ "$redeliveries" = "1" ] || fail "the consumed completion was re-sent $redeliveries times, expected exactly one: $out"
  assert_contains "$out" 'task-a: done: task-a finished' "the redelivery omitted the consumed completion: $out"
  pass "a consumed completion is re-sent exactly once on the next wake and never again"
}

# An unchanged, already-delivered completion reported again is routine: its
# delivery receipt already discharged the notification obligation, so the merge
# renders as a note and opens no new main turn. A genuinely new finding on the
# same task still opens one.
test_delivered_completion_re_report_opens_no_main_turn() {
  local fixture state out row ident endpoint trigger_turns
  fixture="$TMP_ROOT/completion-receipted"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  printf 'done: task-a finished\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
  # Record the delivery receipt the way main's drain does once the completion
  # notification has actually reached the captain.
  row=$(FM_HOME="$fixture" bash "$ROOT/bin/fm-branch-outcome.sh" undelivered) \
    || fail "undelivered scan failed"
  ident=$(printf '%s\n' "$row" | cut -f2)
  endpoint=$(printf '%s\n' "$row" | cut -f3)
  { [ -n "$ident" ] && [ -n "$endpoint" ]; } \
    || fail "undelivered scan lost the completion obligation: $row"
  FM_HOME="$fixture" bash "$ROOT/bin/fm-branch-outcome.sh" deliver \
    --task task-a --status-ident "$ident" --endpoint "$endpoint" >/dev/null \
    || fail "delivery receipt append failed"
  cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "wake": "signal: task-a", "report": { "task": "task-a", "verdict": "routine", "summary": "task-a remains complete" } },
    { "wake": "signal: task-a", "report": { "task": "task-a", "verdict": "captain", "summary": "task-a has a new finding" } }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "delivered-completion driver failed: $out"

  assert_contains "$out" '"content":"⛵ task-a: task-a remains complete","display":true,"triggerTurn":false' \
    "a routine report on an already-delivered completion opened a main turn or lost its merge note: $out"
  assert_contains "$out" '"content":"task-a: task-a has a new finding","display":false,"triggerTurn":true' \
    "a new captain finding did not open a main turn: $out"
  trigger_turns=$(printf '%s' "$out" | grep -o '"triggerTurn":true' | wc -l | tr -d ' ')
  [ "$trigger_turns" = "1" ] || fail "expected exactly one captain turn, got $trigger_turns: $out"
  pass "an already-delivered completion re-report stays routine while a new finding still opens a captain turn"
}

# Relay-noise fix rank 2: an identical repeat routine outcome (same task,
# status ident, status endpoint, verdict, no completion obligation) stays
# durable but merges silently; a changed summary on the same span still
# renders, and a captain verdict still opens a turn.
test_repeat_prior_uses_latest_same_task_outcome() {
  local home seq task verdict expected out snapshot
  home="$TMP_ROOT/repeat-prior-store"
  mkdir -p "$home/state"
  printf 'working: task-a continues\n' > "$home/state/task-a.status"
  printf 'working: task-b continues\n' > "$home/state/task-b.status"
  while read -r task verdict expected; do
    seq=$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" append \
      --task "$task" --verdict "$verdict" --summary "$task $verdict") || fail "repeat fixture append failed"
    out=$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" repeat-prior --seq "$seq") \
      || fail "repeat-prior failed for seq $seq"
    [ "$out" = "$expected" ] || fail "seq $seq: expected $expected, got $out"
  done <<'ROWS'
task-a routine current
task-b routine current
task-a routine repeat
task-a captain current
task-b routine repeat
task-a routine current
task-b routine repeat
task-a routine repeat
ROWS
  printf 'working: new progress\n' >> "$home/state/task-a.status"
  seq=$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-a --verdict routine --summary 'new endpoint') || fail "changed endpoint append failed"
  [ "$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" repeat-prior --seq "$seq")" = current ] \
    || fail "a changed same-task endpoint was silenced"
  snapshot=$(cat "$home/state/branch-outcomes.jsonl")
  [ "$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" repeat-prior --seq 3)" = repeat ] \
    || fail "later same-task records changed an earlier repeat verdict"
  [ "$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" repeat-prior --seq 999)" = current ] \
    || fail "a missing sequence was silenced"
  [ "$(cat "$home/state/branch-outcomes.jsonl")" = "$snapshot" ] || fail "repeat-prior changed the store"
  pass "repeat-prior compares the latest preceding outcome of the same task"
}

# The per-report delivery checks run inside the branch's serialized delivery
# chain, so their cost must not grow with the store: repeat-prior and reconcile
# read a large store in a constant number of jq processes, not one per record,
# and still return the same verdicts.
test_outcome_scans_stay_single_pass_on_a_large_store() {
  local home state shim count_file real_jq seq_repeat seq_advisory out spawns
  home="$TMP_ROOT/outcome-large-store"; state="$home/state"; shim="$home/shim"
  mkdir -p "$state" "$shim"
  awk 'BEGIN { for (n = 1; n <= 400; n++) printf "{\"seq\":%d,\"epoch\":1,\"task\":\"filler-%d\",\"wake\":\"w\",\"verdict\":\"routine\",\"summary\":\"filler %d\"}\n", n, n % 7, n }' \
    > "$state/branch-outcomes.jsonl"
  printf 'working: task-r continues\n' > "$state/task-r.status"
  printf 'needs-decision [key=theme]: which palette\n' > "$state/task-q.status"
  FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-r --verdict routine --summary 'task-r first' >/dev/null || fail "large-store append failed"
  seq_repeat=$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-r --verdict routine --summary 'task-r again') || fail "large-store repeat append failed"
  seq_advisory=$(FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-q --verdict captain --summary 'task-q waits on the palette' --advisory-gen adv-large) \
    || fail "large-store advisory append failed"
  printf 'resolved [key=theme]: captain picked dark\n' >> "$state/task-q.status"

  real_jq=$(command -v jq) || fail "jq is required"
  case "$real_jq" in /*) ;; *) fail "jq must resolve to an executable path for the spawn counter, got: $real_jq" ;; esac
  count_file="$home/jq-spawns"
  printf '#!/bin/sh\nprintf x >> "%s"\nexec "%s" "$@"\n' "$count_file" "$real_jq" > "$shim/jq"
  chmod +x "$shim/jq"
  scan() { # <subcommand> <seq> <expected>
    : > "$count_file"
    out=$(PATH="$shim:$PATH" FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" "$1" --seq "$2") \
      || fail "$1 --seq $2 failed on a large store"
    [ "$out" = "$3" ] || fail "$1 --seq $2 on a large store: expected $3, got $out"
    spawns=$(wc -c < "$count_file" | tr -d ' ')
    [ "$spawns" -le 20 ] || fail "$1 --seq $2 spawned $spawns jq processes over 403 records (expected a constant bound)"
  }
  scan repeat-prior "$seq_repeat" repeat
  scan repeat-prior 1 current
  scan reconcile "$seq_advisory" suppressed
  scan reconcile 1 current
  pass "repeat-prior and reconcile read a 403-record store in a bounded number of jq processes"
}

# completions runs once per unsettled status log on every drain, so its process
# count must not grow with the ledgers, and rows for other logs, or old rows
# that make jq report an error, must not change its answer.
test_completions_cost_is_independent_of_ledger_size() {
  local home state ident second_end out rows starts small=0 trace
  home="$TMP_ROOT/completions-ledger-size"; state="$home/state"; trace="$home/trace"
  mkdir -p "$state"
  printf 'done: first\nfailed: second\ndone: third\n' > "$state/task-c.status"
  ident=$(bash -c '. "$1/bin/fm-classify-lib.sh"; _fm_open_decisions_file_ident "$2"' _ \
    "$ROOT" "$state/task-c.status") || fail "could not read the status identity"
  second_end=$(printf 'done: first\nfailed: second\n' | wc -c | tr -d ' ')
  for rows in 5 1500; do
    {
      printf '{"seq":0,"task":"task-c","summary":"old row without a status position"}\n'
      awk -v n="$rows" -v i="$ident" 'BEGIN { for (r = 1; r <= n; r++) {
        printf "{\"task\":\"other-%d\",\"statusIdent\":\"%s\",\"statusEndpoint\":999999}\n", r, i
        printf "{\"task\":\"task-c\",\"statusIdent\":\"0:%d\",\"statusEndpoint\":999999}\n", r } }'
      printf '{"task":"task-c","statusIdent":"%s","statusEndpoint":%s}\n' "$ident" "$second_end"
    } > "$state/branch-outcomes.jsonl"
    {
      awk -v n="$rows" -v i="$ident" 'BEGIN { for (r = 1; r <= n; r++) {
        printf "{\"task\":\"other-%d\",\"statusIdent\":\"%s\",\"endpoint\":27}\n", r, i
        printf "{\"task\":\"task-c\",\"statusIdent\":\"0:%d\",\"endpoint\":27}\n", r } }'
      printf '{"task":"task-c","statusIdent":"%s","endpoint":12}\n' "$ident"
    } > "$state/completion-deliveries.jsonl"
    # Every traced command in a forked child is a process the scan started.
    out=$(PS4='+ $BASH_SUBSHELL ' FM_HOME="$home" bash -x "$ROOT/bin/fm-branch-outcome.sh" \
      completions --task task-c --status-ident "$ident" 2> "$trace") \
      || fail "completions failed over $rows unrelated rows"
    [ "$out" = "$(printf '27\trecorded\tfailed: second\n39\tpending\tdone: third\nbound\t12')" ] \
      || fail "completions over $rows unrelated rows returned: $out"
    starts=$(awk '$1 ~ /^\++$/ && $2 > 0 { n++ } END { print n + 0 }' "$trace")
    if [ "$rows" = 5 ]; then small=$starts; fi
  done
  [ "$small" -gt 0 ] || fail "the trace should show the scan's fixed process starts"
  [ "$starts" -lt "$((small + 100))" ] \
    || fail "completions process work grew with the ledgers: $small -> $starts"

  # A malformed delivery row still fails the read rather than hiding a receipt.
  printf '{"task":"other","endpoint":1}\n' >> "$state/completion-deliveries.jsonl"
  if FM_HOME="$home" bash "$ROOT/bin/fm-branch-outcome.sh" completions \
      --task task-c --status-ident "$ident" >/dev/null 2>&1; then
    fail "completions accepted a malformed delivery ledger row"
  fi
  pass "completions reads only its own log's ledger rows without a process per row"
}

test_identical_repeat_routine_outcome_merges_silently() {
  local fixture state out seq1 seq2 ident1 ident2 end1 end2
  fixture="$TMP_ROOT/identical-repeat"
  state="$fixture/state"
  make_omp_branch_driver_fixture "$fixture"
  mkdir -p "$state"
  # A finished-but-in-flight row: done line delivered long ago, so the span
  # the grant snapshots carries no undelivered completion obligation.
  printf 'working: setup done\nresolved [key=nm-01RUN-test]: answered: test exception approved\n' > "$state/task-a.status"
  printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
  printf 'working: task-b continues\n' > "$state/task-b.status"
  printf 'project=project-a\nwindow=default:wB:p1\n' > "$state/task-b.meta"
  printf '1\t1\tstale\tdefault:wA:p1\tstale: default:wA:p1\n2\t2\tstale\tdefault:wB:p1\tstale: default:wB:p1\n3\t3\tstale\tdefault:wA:p1\tstale: default:wA:p1 (idle-with-open-work)\n4\t4\tstale\tdefault:wA:p1\tstale: default:wA:p1 (idle-with-open-work)\n' > "$state/.wake-queue"
  cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "wake": "stale: default:wA:p1", "report": { "task": "task-a", "verdict": "routine", "summary": "task-a remains complete with PR green" } },
    { "wake": "stale: default:wB:p1", "report": { "task": "task-b", "verdict": "routine", "summary": "task-b continues" } },
    { "wake": "stale: default:wA:p1 (idle-with-open-work)", "report": { "task": "task-a", "verdict": "routine", "summary": "task-a remains complete with PR green" } },
    { "wake": "stale: default:wA:p1 (idle-with-open-work)", "report": { "task": "task-a", "verdict": "captain", "summary": "task-a has a new finding" } }
  ]
}
JSON

  out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
    SCENARIO_PATH="$fixture/steps.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) \
    || fail "identical-repeat driver failed: $out"

  # All four outcomes stay durable with accepted merge receipts.
  for s in 1 2 3 4; do
    grep -F "\"seq\":$s,\"state\":\"accepted\"" "$state/branch-merge-deliveries.jsonl" >/dev/null \
      || fail "seq $s lost its accepted merge receipt: $(cat "$state/branch-merge-deliveries.jsonl" 2>/dev/null)"
  done
  # The repeat check is identity on (task, verdict, statusIdent,
  # statusEndpoint): seq 3 repeats seq 1, seq 4 is a captain verdict.
  [ "$(FM_HOME="$fixture" bash "$ROOT/bin/fm-branch-outcome.sh" repeat-prior --seq 3)" = repeat ] \
    || fail "seq 3 was not classed an identical repeat of seq 1"
  [ "$(FM_HOME="$fixture" bash "$ROOT/bin/fm-branch-outcome.sh" repeat-prior --seq 4)" = current ] \
    || fail "seq 4 (captain verdict) was classed a repeat"
  seq1=$(FM_HOME="$fixture" bash "$ROOT/bin/fm-branch-outcome.sh" list --recent 4 | sed -n '1p')
  seq2=$(FM_HOME="$fixture" bash "$ROOT/bin/fm-branch-outcome.sh" list --recent 4 | sed -n '3p')
  ident1=$(printf '%s' "$seq1" | jq -r '.statusIdent'); end1=$(printf '%s' "$seq1" | jq -r '.statusEndpoint')
  ident2=$(printf '%s' "$seq2" | jq -r '.statusIdent'); end2=$(printf '%s' "$seq2" | jq -r '.statusEndpoint')
  [ "$ident1" = "$ident2" ] && [ "$end1" = "$end2" ] \
    || fail "repeat pair spans differ ($ident1@$end1 vs $ident2@$end2): repeat-prior would be vacuous"
  # The first routine note renders; the identical repeat merges silently.
  assert_contains "$out" '"content":"⛵ task-a: task-a remains complete with PR green","display":true' \
    "the first routine note did not render: $out"
  assert_contains "$out" '"content":"⛵ task-a: task-a remains complete with PR green","display":false' \
    "the identical repeat routine outcome rendered instead of merging silently: $out"
  # The captain outcome still opens a main turn (display:false is the captain
  # shape; key order in the serialized send is content, display, triggerTurn).
  assert_contains "$out" '"content":"task-a: task-a has a new finding","display":false,"triggerTurn":true' \
    "a changed captain outcome did not open a main turn: $out"
  pass "an identical repeat routine outcome merges silently while captain outcomes still turn"
}

# Issue #188: the live merge used to reconcile advisory freshness and then
# AWAIT the cursor handoff before sendMessage, so a resolution landing in
# that gap still shipped the stale advisory. The merge now hands the cursor
# off first, reconciles last, and sends with no intervening awaited
# operation. A wrapped fm-branch-outcome.sh lands the resolution inside
# handoff-next - the exact window the defect lived in - so the advisory must
# die there instead of reaching main's queue.
test_branch_merge_reconciles_after_the_cursor_handoff() {
  local fixture state bin_dir f out status mode gap_append
  for mode in gap control; do
    fixture="$TMP_ROOT/merge-gap-$mode"
    state="$fixture/state"
    make_omp_branch_driver_fixture "$fixture"
    bin_dir="$fixture/bin"
    mkdir -p "$bin_dir" "$state"
    for f in "$ROOT"/bin/*; do ln -s "$f" "$bin_dir/$(basename "$f")"; done
    rm -f "$bin_dir/fm-branch-outcome.sh"
    cat > "$bin_dir/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = handoff-next ] && [ -n "${FM_GAP_APPEND:-}" ] && [ ! -e "${FM_GAP_FLAG:?}" ]; then
  printf '%b' "$FM_GAP_APPEND" >> "$FM_GAP_TARGET"
  : > "$FM_GAP_FLAG"
fi
exec "$FM_REAL_OUTCOME" "$@"
SH
    chmod +x "$bin_dir/fm-branch-outcome.sh"
    ln -s "$ROOT/.agents" "$fixture/.agents"
    git init -q -b main "$fixture"
    : > "$fixture/AGENTS.md"
    printf 'needs-decision [key=theme]: which palette\n' > "$state/task-a.status"
    printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
    printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
    cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "captain", "summary": "task-a waits on the palette choice" } }] }
  ]
}
JSON
    gap_append=''
    [ "$mode" = gap ] && gap_append='resolved [key=theme]: captain picked dark\n'
    status=0
    out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
      FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
      FM_ROOT_OVERRIDE="$fixture" \
      FM_REAL_OUTCOME="$ROOT/bin/fm-branch-outcome.sh" \
      FM_GAP_APPEND="$gap_append" FM_GAP_TARGET="$state/task-a.status" FM_GAP_FLAG="$fixture/gap-done" \
      EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
      DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
      SESSIONS_ROOT="$fixture/.omp" \
      SCENARIO_PATH="$fixture/steps.json" \
      node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
    expect_code 0 "$status" "merge-gap $mode driver run failed: $out"
    # The cursor handoff still ran in every mode - suppression must never
    # leave the outcome replayable.
    assert_equals "1" "$(cat "$state/.branch-outcomes-cursor" 2>/dev/null || true)" \
      "$mode: the cursor handoff did not run for seq 1"
    case "$mode" in
      gap)
        assert_not_contains "$out" 'task-a waits on the palette choice' \
          "gap: the resolution landing inside the old handoff gap still delivered the stale advisory: $out"
        assert_grep '"seq":1,"state":"suppressed"' "$state/branch-merge-deliveries.jsonl" \
          "gap: the superseded merge did not record a suppressed receipt"
        ;;
      control)
        assert_contains "$out" '"content":"task-a: task-a waits on the palette choice","display":false,"triggerTurn":true' \
          "control: a still-current advisory was not delivered: $out"
        assert_grep '"seq":1,"state":"accepted"' "$state/branch-merge-deliveries.jsonl" \
          "control: a delivered merge did not record an accepted receipt"
        ;;
    esac
  done
  pass "the merge reconciles advisory freshness after the cursor handoff, so nothing slips through the old awaited gap"
}

# Relay-noise repeat check must not reopen the #188 gap: the repeat-prior
# subprocess runs BEFORE the reconcile, so a resolution landing inside it
# is still caught by the reconcile that follows. A wrapped
# fm-branch-outcome.sh appends a keyed resolution inside repeat-prior - the
# exact window a post-reconcile check would miss - and the stale routine
# prose must die there instead of merging silently.
test_branch_repeat_check_gap_still_reconciles() {
  local fixture state bin_dir f out status
  for mode in gap control; do
    fixture="$TMP_ROOT/repeat-gap-$mode"
    state="$fixture/state"
    make_omp_branch_driver_fixture "$fixture"
    bin_dir="$fixture/bin"
    mkdir -p "$bin_dir" "$state"
    for f in "$ROOT"/bin/*; do ln -s "$f" "$bin_dir/$(basename "$f")"; done
    rm -f "$bin_dir/fm-branch-outcome.sh"
    cat > "$bin_dir/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = repeat-prior ] && [ -n "${FM_GAP_APPEND:-}" ] && [ ! -e "${FM_GAP_FLAG:?}" ]; then
  printf '%b' "$FM_GAP_APPEND" >> "$FM_GAP_TARGET"
  : > "$FM_GAP_FLAG"
fi
exec "$FM_REAL_OUTCOME" "$@"
SH
    chmod +x "$bin_dir/fm-branch-outcome.sh"
    ln -s "$ROOT/.agents" "$fixture/.agents"
    git init -q -b main "$fixture"
    : > "$fixture/AGENTS.md"
    printf 'needs-decision [key=theme]: which palette\n' > "$state/task-a.status"
    printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
    printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n' > "$state/.wake-queue"
    cat > "$fixture/steps.json" <<'JSON'
{
  "steps": [
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "routine", "summary": "task-a waits on the palette choice" } }] }
  ]
}
JSON
    gap_append=''
    [ "$mode" = gap ] && gap_append='resolved [key=theme]: captain picked dark\n'
    status=0
    out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
      FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
      FM_ROOT_OVERRIDE="$fixture" \
      FM_REAL_OUTCOME="$ROOT/bin/fm-branch-outcome.sh" \
      FM_GAP_APPEND="$gap_append" FM_GAP_TARGET="$state/task-a.status" FM_GAP_FLAG="$fixture/gap-done" \
      EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
      DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
      SESSIONS_ROOT="$fixture/.omp" \
      SCENARIO_PATH="$fixture/steps.json" \
      node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
    expect_code 0 "$status" "repeat-gap $mode driver run failed: $out"
    case "$mode" in
      gap)
        assert_not_contains "$out" 'task-a waits on the palette choice' \
          "gap: a resolution inside repeat-prior still delivered stale prose: $out"
        assert_grep '"seq":1,"state":"suppressed"' "$state/branch-merge-deliveries.jsonl" \
          "gap: the superseded merge did not record a suppressed receipt"
        ;;
      control)
        assert_contains "$out" '"content":"⛵ task-a: task-a waits on the palette choice","display":true,"triggerTurn":false' \
          "control: a still-current routine advisory was not delivered as a rendered note: $out"
        assert_grep '"seq":1,"state":"accepted"' "$state/branch-merge-deliveries.jsonl" \
          "control: a delivered merge did not record an accepted receipt"
        ;;
    esac
  done
  pass "a resolution inside repeat-prior is still caught by the reconcile that follows it"
}

# Issue #188: replaying a provably-failed merge used to skip the completion
# bookkeeping the live merge performs - a routine verdict replayed without
# the completion-forced captain shape, the replayed send registered no
# in-flight identity so the same pass queued a second generic relay for the
# same event, and a superseded advisory carrying an undelivered completion
# was retired outright, erasing an owed fact. Replay now rebuilds the covered
# span's completion identities from the row's stored status identity before
# reconciling, keeps the captain delivery shape, and registers the in-flight
# identity before the pending scan runs.
test_branch_failed_merge_replay_restores_completion_delivery() {
  local fixture state out status mode verdict supersede_step ident endpoint json
  local replay_step relay_step relay_count relay_line
  for mode in captain routine superseded; do
    fixture="$TMP_ROOT/replay-completion-$mode"
    state="$fixture/state"
    make_omp_branch_driver_fixture "$fixture"
    mkdir -p "$state"
    case "$mode" in
      superseded)
        # The covered span holds BOTH a completion and a keyed decision; the
        # appended resolution retires the advisory while the completion
        # obligation is still owed.
        printf 'done: task-a finished\nneeds-decision [key=theme]: pick the palette\n' > "$state/task-a.status"
        supersede_step="    { \"exec\": \"printf 'resolved [key=theme]: captain picked dark\\\\n' >> \\\"$state/task-a.status\\\"\" },"
        ;;
      *)
        printf 'done: task-a finished\n' > "$state/task-a.status"
        supersede_step=
        ;;
    esac
    printf 'working: task-b is still running\n' > "$state/task-b.status"
    printf 'project=project-a\nwindow=default:wA:p1\n' > "$state/task-a.meta"
    printf 'project=project-a\nwindow=default:wB:p1\n' > "$state/task-b.meta"
    printf '1\t1\tsignal\ttask-a.status\tsignal: task-a\n1\t2\tsignal\ttask-b.status\tsignal: task-b\n' > "$state/.wake-queue"
    verdict=routine
    [ "$mode" = captain ] && verdict=captain
    ident=$(FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-branch-outcome.sh" undelivered \
      | awk -F '\t' '$1 == "task-a" { print $2 }')
    endpoint=$(FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-branch-outcome.sh" undelivered \
      | awk -F '\t' '$1 == "task-a" { print $3 }')
    [ -n "$ident" ] && [ -n "$endpoint" ] \
      || fail "$mode: could not read task-a's undelivered completion identity"

    cat > "$fixture/steps.json" <<JSON
{
  "failSendsOnce": ["task-a: task-a finished the grant work"],
  "steps": [
    { "wake": "signal: task-a",
      "prompt": [{ "report": { "task": "task-a", "verdict": "$verdict", "summary": "task-a finished the grant work" } }] },
$supersede_step
    { "wake": "signal: task-b",
      "prompt": [{ "report": { "task": "task-b", "verdict": "routine", "summary": "task-b first pass" } }] },
    { "consume_content": "task-a: task-a finished the grant work" },
    { "wake": "signal: task-b",
      "prompt": [{ "report": { "task": "task-b", "verdict": "routine", "summary": "task-b second pass" } }] },
    { "exec": "bash \"$ROOT/bin/fm-branch-outcome.sh\" deliver --task task-a --status-ident \"$ident\" --endpoint \"$endpoint\"" },
    { "wake": "signal: task-b",
      "prompt": [{ "report": { "task": "task-b", "verdict": "routine", "summary": "task-b third pass" } }] }
  ]
}
JSON
    status=0
    out=$(env -u FM_TASK_ID -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
      FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
      FM_ROOT_OVERRIDE="$ROOT" \
      EXTENSION_PATH="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
      DISPATCH_PATH="$fixture/.omp/extensions/lib/fm-branch-dispatch.ts" \
      SESSIONS_ROOT="$fixture/.omp" \
      SCENARIO_PATH="$fixture/steps.json" \
      node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
    expect_code 0 "$status" "replay $mode driver run failed: $out"
    json=$(printf '%s' "$out" | tail -n 1)
    # The failed merge replays with the completion-forced captain shape:
    # bare "task: summary" content forcing a follow-up turn regardless of the
    # recorded verdict.
    replay_step=$(printf '%s' "$json" | jq -r '
      [.sends[] | select(.content == "task-a: task-a finished the grant work" and .triggerTurn == true) | .step] | first // empty')
    [ -n "$replay_step" ] \
      || fail "$mode: the failed completion-bearing merge was not replayed in captain shape: $out"
    assert_grep '"seq":1,"state":"failed"' "$state/branch-merge-deliveries.jsonl" \
      "$mode: the provably-failed merge receipt is missing"
    assert_grep '"seq":1,"state":"accepted"' "$state/branch-merge-deliveries.jsonl" \
      "$mode: the replayed merge acceptance is missing"
    if [ "$mode" = superseded ]; then
      assert_no_grep '"seq":1,"state":"suppressed"' "$state/branch-merge-deliveries.jsonl" \
        "superseded: advisory staleness retired a row still owing a completion"
    fi
    # The replayed send registered the in-flight identity, so that pass
    # queued no generic relay; the bounded retry fires once, in a LATER pass,
    # after consumption retired the marker.
    relay_count=$(printf '%s' "$json" | jq '[.sends[] | select(.content | startswith("Undelivered completions await relay"))] | length')
    assert_equals "1" "$relay_count" \
      "$mode: expected exactly one bounded obligation relay, got $relay_count: $out"
    relay_step=$(printf '%s' "$json" | jq -r '[.sends[] | select(.content | startswith("Undelivered completions await relay")) | .step] | first')
    [ "$relay_step" -gt "$replay_step" ] \
      || fail "$mode: the generic relay fired in the same pass as the replayed send - the replay registered no in-flight identity: $out"
    relay_line=$(printf '%s' "$json" | jq -r '[.sends[] | select(.content | startswith("Undelivered completions await relay")) | .content] | first')
    assert_contains "$relay_line" 'task-a: done: task-a finished' \
      "$mode: the bounded relay did not carry task-a's owed completion"
    # The exact delivery receipt discharges the obligation and nothing
    # re-relays afterward.
    assert_grep "\"task\":\"task-a\"" "$state/completion-deliveries.jsonl" \
      "$mode: the completion delivery receipt is missing"
  done
  pass "a failed-merge replay recovers the covered completion identities, keeps the captain delivery shape, and registers the in-flight identity"
}

# --- decision-owned wakes reaching main ----------------------------------------

# A fixture home that loads BOTH real extensions into one Node process sharing
# one api object: the primary watcher adapter and the supervision branch. Every
# $ROOT/bin entry is symlinked so the branch's real grant/outcome/lease/prompt
# scripts run, then only the surfaces make_omp_queue_fixture stubs are replaced
# (gate/scope libs, operational input, the session-start nudge, the turn-end
# guard, the three pretool checks) plus the scripted watcher arm. FM_ROOT_OVERRIDE
# stays unset so both extensions resolve fmRoot to the fixture root.
make_omp_dual_driver_fixture() {  # <fixture-dir>
  local fixture=$1 package_dir f
  package_dir="$fixture/node_modules/@oh-my-pi/pi-coding-agent"
  mkdir -p "$fixture/.omp/extensions/lib" "$fixture/bin" "$fixture/state" "$fixture/config" "$package_dir"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/fm-branch-supervision-omp.ts" "$fixture/.omp/extensions/fm-branch-supervision-omp.ts"
  for f in fm-branch-dispatch.ts fm-async-exec.ts fm-task-inbox-doorbell.ts fm-branch-model-picker.ts; do
    cp "$ROOT/.omp/extensions/lib/$f" "$fixture/.omp/extensions/lib/$f"
  done
  # fm-branch-prompt.sh resolves the inlined recovery skill below its own root.
  ln -s "$ROOT/.agents" "$fixture/.agents"
  for f in "$ROOT"/bin/*; do ln -s "$f" "$fixture/bin/$(basename "$f")"; done
  # Every stub below REPLACES its symlink first - writing through the link
  # would overwrite the real tracked script.
  rm -f "$fixture/bin/fm-gate-refuse-lib.sh"
  cat > "$fixture/bin/fm-gate-refuse-lib.sh" <<'SH'
fm_is_gate_agent() { return 1; }
SH
  rm -f "$fixture/bin/fm-primary-scope-lib.sh"
  cat > "$fixture/bin/fm-primary-scope-lib.sh" <<'SH'
fm_primary_scope_matches() { return 0; }
SH
  rm -f "$fixture/bin/fm-operational-input.sh"
  cat > "$fixture/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
printf 'encoded:%s:%s' "$2" "$(cat)"
SH
  rm -f "$fixture/bin/fm-sessionstart-nudge.sh"
  cat > "$fixture/bin/fm-sessionstart-nudge.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  rm -f "$fixture/bin/fm-turnend-guard.sh"
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  for script in fm-subagent-pretool-check.sh fm-cd-pretool-check.sh fm-python-pretool-check.sh fm-arm-pretool-check.sh; do
    rm -f "$fixture/bin/$script"
    cat > "$fixture/bin/$script" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  done
  rm -f "$fixture/bin/fm-watch-arm.sh"
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    cat "$state/wake-now-$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x \
    "$fixture/bin/fm-operational-input.sh" \
    "$fixture/bin/fm-sessionstart-nudge.sh" \
    "$fixture/bin/fm-turnend-guard.sh" \
    "$fixture/bin/fm-subagent-pretool-check.sh" \
    "$fixture/bin/fm-cd-pretool-check.sh" \
    "$fixture/bin/fm-python-pretool-check.sh" \
    "$fixture/bin/fm-arm-pretool-check.sh" \
    "$fixture/bin/fm-watch-arm.sh"
  printf '%s\n' '{"type":"module","exports":{".":"./index.js","./extensibility/legacy-pi-coding-agent-shim":"./coding-shim.js","./extensibility/legacy-pi-ai-shim":"./ai-shim.js"}}' > "$package_dir/package.json"
  cat > "$package_dir/index.js" <<'JS'
export async function createAgentSession(opts) {
  globalThis.__customTools = opts.customTools;
  return {
    session: {
      async prompt() { await globalThis.__branchPrompt(); },
      async sendCustomMessage() {},
      beginDispose() {},
      async dispose() {},
    },
  };
}
export class SessionManager {
  static async open() { return new SessionManager(); }
  static inMemory() { return new SessionManager(); }
  async persistCopy() { return this; }
  getSessionFile() { return ""; }
  getEntries() { return []; }
}
JS
  cat > "$package_dir/coding-shim.js" <<'JS'
export function createBashToolDefinition() { return { name: "bash" }; }
const passthrough = (x) => x;
export const Type = { Object: passthrough, String: passthrough, Number: passthrough, Boolean: passthrough, Optional: passthrough, Union: passthrough, Literal: passthrough };
JS
  printf '%s\n' 'export function clampThinkingLevel(_model, level) { return level; }' > "$package_dir/ai-shim.js"
  # The dual driver: one api object, multi-handler event registration for both
  # extensions, and an events bus whose emit records every dispatch offer's
  # message and final accepted flag. sendMessage records watcher wakes and
  # branch merges but never emits turn events - a streaming main where the
  # hidden next-turn wake is queued without a turn.
  cat > "$fixture/driver.mjs" <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const scenario = JSON.parse(readFileSync(process.env.SCENARIO_PATH, "utf8"));
const handlers = new Map();
const eventHandlers = new Map();
const offers = [];
const wakes = [];
const merges = [];
const promptLog = [];
const api = {
  zod: { object: () => ({}) },
  on(name, fn) {
    const list = handlers.get(name) ?? [];
    list.push(fn);
    handlers.set(name, list);
  },
  events: {
    on(name, fn) {
      const list = eventHandlers.get(name) ?? [];
      list.push(fn);
      eventHandlers.set(name, list);
    },
    // Handlers run synchronously, so an offer's accepted flag is final when
    // emit returns - exactly what the watcher adapter then reads.
    emit(name, data) {
      for (const fn of eventHandlers.get(name) ?? []) fn(data);
      if (data && typeof data === "object" && "accepted" in data) {
        offers.push({ message: String(data.message ?? ""), accepted: data.accepted === true });
      }
    },
  },
  sendMessage(message, options) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push({ content: String(message.content ?? ""), options });
    else if (message?.customType === "fm-branch-merge") merges.push({ content: String(message.content ?? ""), options });
  },
  registerCommand() {},
  registerTool() {},
};
const fire = async (name, event = {}, ctx = {}) => {
  for (const fn of handlers.get(name) ?? []) await fn(event, ctx);
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const snapshot = () => JSON.stringify({ offers, wakes, merges, promptCalls, promptLog });
let promptCalls = 0;
globalThis.__branchPrompt = async () => {
  promptCalls += 1;
  let granted = "";
  try { granted = readFileSync(`${state}/.branch-eligible-rows`, "utf8"); } catch {}
  promptLog.push(granted);
  const report = (globalThis.__customTools ?? []).find((tool) => tool.name === "fm_branch_report");
  for (const action of globalThis.__promptActions ?? []) {
    if (action.throw) throw new Error(action.throw);
    if (action.report && report) {
      const result = await report.execute("call-1", action.report);
      if (result.isError === true) throw new Error(result.content?.[0]?.text ?? "report failed");
    }
  }
};
const queue = `${state}/.wake-queue`;
let seq = 0;
const appendRow = (kind, key, payload) => {
  seq += 1;
  writeFileSync(`${state}/.wake-queue.seq`, `${seq}\n`);
  appendFileSync(queue, `0\t${seq}\t${kind}\t${key}\t${payload}\n`);
  return seq;
};
process.argv[1] = process.env.PRIMARY_EXTENSION;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
const primary = await import(`${pathToFileURL(process.env.PRIMARY_EXTENSION).href}?primary=${Date.now()}`);
const branch = await import(`${pathToFileURL(process.env.BRANCH_EXTENSION).href}?branch=${Date.now()}`);
primary.default(api);
branch.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-main" } };
await fire("session_start", { type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");
for (const [key, content] of Object.entries(scenario.statuses ?? {})) {
  writeFileSync(`${state}/${key}.status`, `${content}\n`);
}
for (const [key, content] of Object.entries(scenario.metas ?? {})) {
  writeFileSync(`${state}/${key}.meta`, `${content}\n`);
}
globalThis.__promptActions = scenario.promptActions ?? [];
for (const step of scenario.steps) {
  if (step.promptActions) globalThis.__promptActions = step.promptActions;
  if (step.append) appendRow(step.append.kind, step.append.key, step.append.payload);
  if (step.close) {
    const arm = Number(readFileSync(`${state}/watch-count`, "utf8").trim());
    writeFileSync(`${state}/wake-now-${arm}`, `${step.close}\n`);
  }
  if (step.expect) {
    const want = step.expect;
    await waitFor(
      () =>
        (want.arms === undefined || count() === want.arms) &&
        (want.wakes === undefined || wakes.length === want.wakes) &&
        (want.prompts === undefined || promptCalls === want.prompts) &&
        (want.offers === undefined || offers.length === want.offers),
      step.label ?? JSON.stringify(step),
    );
  }
  if (step.sleepMs) await sleep(step.sleepMs);
  console.log(`step: ${step.label ?? JSON.stringify(step)} :: ${snapshot()}`);
}
const fin = scenario.final ?? {};
if (fin.promptCalls !== undefined && promptCalls !== fin.promptCalls) {
  throw new Error(`expected ${fin.promptCalls} branch prompts, got ${promptCalls} :: ${snapshot()}`);
}
if (fin.wakeCount !== undefined && wakes.length !== fin.wakeCount) {
  throw new Error(`expected ${fin.wakeCount} watcher wakes, got ${wakes.length} :: ${snapshot()}`);
}
if (fin.offerNotAccepted) {
  const offer = offers.find((item) => item.message.includes(fin.offerNotAccepted));
  if (!offer) throw new Error(`no dispatch offer names ${fin.offerNotAccepted} :: ${snapshot()}`);
  if (offer.accepted) throw new Error(`the offer naming ${fin.offerNotAccepted} was accepted :: ${snapshot()}`);
}
if (fin.grantNeverContainedSeq !== undefined) {
  const seq = String(fin.grantNeverContainedSeq);
  if (promptLog.some((granted) => granted.split(/\r?\n/).map((line) => line.trim()).includes(seq))) {
    throw new Error(`a branch prompt was granted the decision-owned seq ${seq} :: ${snapshot()}`);
  }
}
if (fin.lastWakeFollowUpNames) {
  const last = wakes[wakes.length - 1];
  if (!last || !last.content.includes(fin.lastWakeFollowUpNames)) {
    throw new Error(`the last watcher wake does not name ${fin.lastWakeFollowUpNames} :: ${snapshot()}`);
  }
  if (last.options?.deliverAs !== "followUp" || last.options?.triggerTurn !== true) {
    throw new Error(`the decision-owned wake did not use forced follow-up delivery: ${JSON.stringify(last.options)}`);
  }
}
writeFileSync(`${state}/watch-stop`, "stop\n");
await fire("session_shutdown", { type: "session_shutdown" }, context);
console.log("dual-driver-ok");
JS
}

# The watcher's merged-PR close reaches the branch only for a landing it may
# clean up after; a captain-held task's close, and any other check, wake main.
test_merged_pr_close_routes_by_landing_ownership() {
  local fixture state out status=0 url=https://github.com/o/r/pull
  fixture="$TMP_ROOT/landing-route"
  state="$fixture/state"
  make_omp_dual_driver_fixture "$fixture"
  cat > "$fixture/scenario.json" <<JSON
{
  "statuses": { "task-m": "done: PR ready", "task-h": "captain-held: waiting for the captain" },
  "metas": { "task-m": "project=project-a\\nkind=ship", "task-h": "project=project-a\\nkind=ship" },
  "steps": [
    {
      "promptActions": [{ "report": { "task": "task-m", "verdict": "captain", "summary": "merged $url/1" } }],
      "append": { "kind": "check", "key": "merged-task-m-$url/1", "payload": "check: merge landed: task-m $url/1" },
      "close": "check: $state/task-m.check.sh: merged",
      "expect": { "prompts": 1, "offers": 1, "wakes": 0 },
      "label": "plain landing accepted by the branch"
    },
    {
      "append": { "kind": "check", "key": "merged-task-h-$url/2", "payload": "check: merge landed: task-h $url/2" },
      "close": "check: $state/task-h.check.sh: merged",
      "expect": { "prompts": 1, "offers": 2, "wakes": 1 },
      "label": "captain-held landing wakes main"
    }
  ],
  "final": { "promptCalls": 1, "wakeCount": 1, "offerNotAccepted": "task-h", "grantNeverContainedSeq": 2 }
}
JSON
  out=$(env -u FM_TASK_ID -u FM_ROOT_OVERRIDE -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    PRIMARY_EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    BRANCH_EXTENSION="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    SCENARIO_PATH="$fixture/scenario.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
  printf 'stop\n' > "$state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "merged-PR close routing: $out"
  assert_contains "$out" dual-driver-ok "merged-PR close routing did not finish: $out"
  pass "a merged-PR close goes to the branch for cleanup, and to main when the task is captain-held"
}

# A decision-owned wake - a needs-decision signal payload, or a stale row for a
# task with an open needs-decision - is never granted to the branch and never
# offered to it. On main it must also bypass the fallback coalescing episode:
# coalescing it behind an accepted-but-unconsumed in-flight wake (or an open
# episode) strands a captain-held task's only notification for hours.
test_decision_owned_wake_reaches_main_past_branch_and_episode() {
  local fixture state out status=0
  fixture="$TMP_ROOT/decision-healthy"
  state="$fixture/state"
  make_omp_dual_driver_fixture "$fixture"
  # Healthy branch: a routine signal wake is accepted and reported through the
  # real fm_branch_report tool, proving the branch is live before the episode
  # forms. The check-kind close then leaves main's hidden next-turn wake in
  # flight (the mock never emits consumption events), and the decision-owned
  # close must still force a main wake past it.
  cat > "$fixture/scenario.json" <<'JSON'
{
  "statuses": {
    "task-r": "done: task-r finished",
    "task-d": "needs-decision: pick a route"
  },
  "metas": {
    "task-r": "project=project-a\nwindow=default:wR:p1",
    "task-d": "project=project-a\nwindow=default:wD:p1"
  },
  "steps": [
    {
      "promptActions": [{ "report": { "task": "task-r", "verdict": "routine", "summary": "task-r is fine" } }],
      "append": { "kind": "signal", "key": "task-r.status", "payload": "signal: task-r.status" },
      "close": "signal: task-r.status",
      "expect": { "prompts": 1, "offers": 1, "wakes": 0 },
      "label": "routine signal accepted by the live branch"
    },
    {
      "append": { "kind": "check", "key": "merge-poll", "payload": "check: merge poll" },
      "close": "check: merge poll",
      "expect": { "wakes": 1, "offers": 2, "prompts": 1 },
      "label": "check-kind close fell to main and stays in flight"
    },
    {
      "append": { "kind": "signal", "key": "task-d.status", "payload": "needs-decision: task-d.status" },
      "close": "signal: task-d.status",
      "expect": { "wakes": 2, "offers": 3, "prompts": 1 },
      "label": "decision-owned close forces a main wake past the in-flight episode"
    },
    { "sleepMs": 300, "note": "post-forced-wake settle" }
  ],
  "final": {
    "promptCalls": 1,
    "wakeCount": 2,
    "offerNotAccepted": "task-d",
    "grantNeverContainedSeq": 3,
    "lastWakeFollowUpNames": "task-d"
  }
}
JSON
  out=$(env -u FM_TASK_ID -u FM_ROOT_OVERRIDE -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    PRIMARY_EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    BRANCH_EXTENSION="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    SCENARIO_PATH="$fixture/scenario.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
  printf 'stop\n' > "$state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "decision-owned wake past a healthy branch and an in-flight episode: $out"
  assert_contains "$out" dual-driver-ok "decision-owned wake did not reach main past the in-flight episode: $out"

  # Latched branch: two routine signal wakes are each accepted, then their
  # prompts reject with a provider error, so the second latches the branch off
  # (PROVIDER_ERROR_LATCH_THRESHOLD=2). The first rejection falls back to main
  # as the in-flight nextTurn wake, the second is suppressed behind it, and the
  # decision-owned close still forces its own main wake.
  fixture="$TMP_ROOT/decision-latched"
  state="$fixture/state"
  status=0
  make_omp_dual_driver_fixture "$fixture"
  cat > "$fixture/scenario.json" <<'JSON'
{
  "statuses": {
    "task-r1": "done: task-r1 finished",
    "task-r2": "done: task-r2 finished",
    "task-d": "needs-decision: pick a route"
  },
  "metas": {
    "task-r1": "project=project-a\nwindow=default:wR1:p1",
    "task-r2": "project=project-a\nwindow=default:wR2:p1",
    "task-d": "project=project-a\nwindow=default:wD:p1"
  },
  "promptActions": [{ "throw": "429 rate_limit_error" }],
  "steps": [
    {
      "append": { "kind": "signal", "key": "task-r1.status", "payload": "signal: task-r1.status" },
      "close": "signal: task-r1.status",
      "expect": { "prompts": 1, "offers": 1, "wakes": 1 },
      "label": "first provider rejection falls back to main in flight"
    },
    {
      "append": { "kind": "signal", "key": "task-r2.status", "payload": "signal: task-r2.status" },
      "close": "signal: task-r2.status",
      "expect": { "prompts": 2, "offers": 2, "wakes": 1 },
      "label": "second provider rejection latches and stays suppressed",
      "sleepMs": 300
    },
    {
      "append": { "kind": "signal", "key": "task-d.status", "payload": "needs-decision: task-d.status" },
      "close": "signal: task-d.status",
      "expect": { "wakes": 2, "offers": 3, "prompts": 2 },
      "label": "decision-owned close forces a main wake past the latched branch"
    }
  ],
  "final": {
    "promptCalls": 2,
    "wakeCount": 2,
    "offerNotAccepted": "task-d",
    "grantNeverContainedSeq": 3,
    "lastWakeFollowUpNames": "task-d"
  }
}
JSON
  out=$(env -u FM_TASK_ID -u FM_ROOT_OVERRIDE -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    PRIMARY_EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    BRANCH_EXTENSION="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    SCENARIO_PATH="$fixture/scenario.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
  printf 'stop\n' > "$state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "decision-owned wake past a latched branch and an in-flight episode: $out"
  assert_contains "$out" dual-driver-ok "decision-owned wake did not reach main past the latched branch: $out"
  pass "decision-owned wakes are never granted, never offered, and never coalesced behind a fallback episode"
}

test_decision_owned_wake_forces_turn_without_episode() {
  local fixture state out status=0
  fixture="$TMP_ROOT/decision-no-episode"
  state="$fixture/state"
  make_omp_dual_driver_fixture "$fixture"
  cat > "$fixture/scenario.json" <<'JSON'
{
  "statuses": { "task-d": "needs-decision: pick a route" },
  "metas": { "task-d": "project=project-a\nwindow=default:wD:p1" },
  "steps": [{
    "append": { "kind": "signal", "key": "task-d.status", "payload": "needs-decision: task-d.status" },
    "close": "signal: task-d.status",
    "expect": { "wakes": 1, "offers": 1, "prompts": 0 },
    "label": "decision-owned wake forces a turn without a fallback episode"
  }],
  "final": { "promptCalls": 0, "wakeCount": 1, "offerNotAccepted": "task-d", "grantNeverContainedSeq": 1, "lastWakeFollowUpNames": "task-d" }
}
JSON
  out=$(env -u FM_TASK_ID -u FM_ROOT_OVERRIDE -u PI_CODING_AGENT -u FM_SUPERVISION_ACTOR \
    FM_HOME="$fixture" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    PRIMARY_EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    BRANCH_EXTENSION="$fixture/.omp/extensions/fm-branch-supervision-omp.ts" \
    SCENARIO_PATH="$fixture/scenario.json" \
    node --experimental-strip-types "$fixture/driver.mjs" 2>&1) || status=$?
  printf 'stop\n' > "$state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "decision-owned wake without an episode: $out"
  assert_contains "$out" dual-driver-ok "decision-owned wake without an episode was not force-turned: $out"
  pass "decision-owned wake forces a turn without an existing fallback episode"
}

test_branch_prompt_is_byte_stable_and_above_cache_floor
test_outcome_store_is_append_only_with_cursor_reads
test_outcome_startup_replay_preserves_silence
test_outcome_live_handoff_requires_contiguous_sequence
test_outcome_advisory_identity_and_decision_reconcile
test_outcome_worker_advisory_and_merge_replay_ledger
test_lease_exclusivity_release_stale_and_sweep
test_role_partition_refuses_the_branch_actor
test_send_lease_guard_serializes_a_held_task
test_pr_check_lease_guard_serializes_task_metadata
test_non_branch_home_is_untouched
test_omp_extension_establishes_main_actor_context
test_async_outcome_delivery_keeps_event_loop_responsive_and_ordered
test_omp_scope_resolves_reportable_tasks_from_granted_rows
test_omp_scope_grants_only_plain_landings
test_omp_scope_vetoed_scan_keeps_decision_owned_keys
test_routine_verdict_on_granted_completion_opens_a_main_turn
test_landing_reaches_main_after_cleanup_or_without_a_report
test_mixed_grant_settle_rejects_an_unreported_completion
test_branch_merge_suppresses_a_resolved_decision_advisory
test_branch_merge_suppresses_a_stale_worker_advisory
test_branch_failed_merge_replays_only_while_current
test_branch_merge_reconciles_after_the_cursor_handoff
test_branch_repeat_check_gap_still_reconciles
test_consumed_completion_is_redelivered_once_per_generation
test_delivered_completion_re_report_opens_no_main_turn
test_repeat_prior_uses_latest_same_task_outcome
test_outcome_scans_stay_single_pass_on_a_large_store
test_completions_cost_is_independent_of_ledger_size
test_identical_repeat_routine_outcome_merges_silently
test_decision_owned_wake_reaches_main_past_branch_and_episode
test_merged_pr_close_routes_by_landing_ownership
test_decision_owned_wake_forces_turn_without_episode
test_turn_end_returns_without_waiting_for_a_busy_chain
test_turn_end_mirror_lands_before_a_later_wake
test_turn_end_mirror_failure_holds_the_cursor
test_turn_end_batch_drops_on_generation_change_or_lock_loss

test_turn_end_dialog_with_real_sdk
