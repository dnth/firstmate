#!/usr/bin/env bash
# Tests for the post-merge base-branch CI watch: bin/fm-pr-merge.sh arms
# bin/fm-main-ci-watch.sh only after a merge is verified, the armed
# state/<task>-main-ci-<pr>.check.sh custom check (bin/fm-main-ci-poll.sh)
# wakes firstmate once on a failing run, retires silently on green, keeps
# waiting while runs are pending or uncreated, and emits one bounded-timeout
# wake instead of giving up silently.
#
# Matrix:
#   (a) a verified merge arms state/<id>-main-ci-<n>.check.sh + .check-trust
#   (b) a refused (still-open) merge arms no CI watch
#   (c) a queued (merge-queue) merge arms no CI watch
#   (d) an arming failure warns on stderr but never fails the verified merge
#   (e) failing run: exactly one wake line naming PR URL + workflow/job, then
#       the check and its trust are gone
#   (f) all-green runs: silent retirement
#   (g) pending-then-green: silent while pending, silent retirement on green
#   (h) deadline with no run ever listed: one "not observed" wake + retirement
#   (i) deadline with runs still pending: one "still pending" wake + retirement
#   (j) pending runs inside the deadline: silent and still armed
#   (k) a forge read error inside the deadline: silent and still armed
#   (l) fm-main-ci-watch.sh invoked directly arms the same check and refuses
#       bad input
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
CI_WATCH="$ROOT/bin/fm-main-ci-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-main-ci-watch-tests)
BASE_PATH=$PATH

# Fresh sandbox per case: a state dir with one task meta plus a fakebin holding
# gh-axi and gh mocks. The gh mock answers the merge-read calls
# fm-pr-merge.sh makes and the CI-watch calls the armed check makes, all from
# case-local response files so each test controls the forge's answers.
# A direct-PR task with complete acceptance evidence: fm-pr-check.sh gates every
# ship registration on bin/fm-receipt-check.sh before it records pr=, and these
# cases exercise merge mechanics rather than the handoff gates owned by
# tests/fm-pr-check-handoff.test.sh.
write_evidence_contract() {  # <case_dir> [id]
  local case_dir=$1 id=${2:-task-x1}
  mkdir -p "$case_dir/data/$id"
  printf '# Task\nFixture.\n\n# Acceptance criteria\n- AC1: Fixture works.\n\n# Definition of done\nDelivery contract: mode=direct-PR\n' \
    > "$case_dir/data/$id/brief.md"
  printf '%s\n' '{"criterion":"AC1","type":"test","outcome":"success","summary":"fixture","result":"passed"}' \
    > "$case_dir/data/$id/evidence.jsonl"
  : > "$case_dir/data/$id/.evidence.lock"
}

make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  # A pushed direct-PR worker copy, so the named-head gate accepts registration.
  fm_git_init_commit "$case_dir/wt"
  git -C "$case_dir/wt" update-ref refs/remotes/origin/fm/task-x1 HEAD
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=direct-PR" \
    "yolo=on"
  write_evidence_contract "$case_dir"
  printf '%s\n' "$case_dir"
}

# gh-axi merges and reports the PR merged; gh answers fm-pr-check.sh's
# headRefOid lookup, fm-pr-merge.sh's pre-merge reads (through the shared
# preflight responder), the GraphQL outcome read, the rules read, and the
# CI-watch reads: `pr view --json baseRefName,mergeCommit`, `run list
# --commit`, and `run view --json jobs`. Every case merges PR 9, which the task
# record shows registered ready at this head, as bin/fm-pr-check.sh leaves it.
add_forge_mocks() {
  local case_dir=$1 head=$2
  printf 'pr=https://github.com/example/repo/pull/9\npr_head=%s\n' "$head" >> "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}" ;;
  "pr view")
    [ "$#" -eq 5 ] && [ "${4:-}" = --repo ] || exit 2
    printf 'pull_request:\n  number: %s\n  state: %s\n' "$3" "${FM_TEST_GH_MERGE_STATE:-merged}"
    ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$FM_TEST_GH_LOG"
"\$FM_TEST_FAKE_GH_PREFLIGHT" '$head' "\$@"; rc=\$?
[ "\$rc" -eq 99 ] || exit "\$rc"
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *headRefOid*) printf '%s\n' '$head' ; exit 0 ;;
      *mergeCommit*) [ "\${FM_TEST_SLOW_READ:-}" != pr ] || { trap '' TERM; sleep 10; }; IFS= read -r json < "\$FM_TEST_PR_VIEW"; printf '%s\\n' "\$json" ; exit 0 ;;
    esac
    ;;
  "api graphql")
    # bin/fm-review-manifest.sh's review read shares this handler and answers
    # before the merge-outcome read this fixture pins.
    case " \$* " in
      *reviewThreads*) exec "\$FM_TEST_FAKE_GH_REVIEW" '$head' direct-PR ;;
    esac
    cat "\$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  api\ *)
    cat "\$FM_TEST_GH_RULES"
    exit 0
    ;;
  "run list")
    [ "\${FM_TEST_SLOW_READ:-}" != list ] || { trap '' TERM; sleep 10; }
    branch=
    while [ "\$#" -gt 0 ]; do
      if [ "\$1" = --branch ]; then branch=\$2; break; fi
      shift
    done
    IFS= read -r expected < "\$FM_TEST_PR_BASE"
    [ "\$branch" = "\$expected" ] || exit 2
    [ -n "\${FM_TEST_RUN_LIST_FAIL:-}" ] && { echo 'error: run list failed' >&2; exit 1; }
    IFS= read -r json < "\$FM_TEST_RUN_LIST"
    printf '%s\\n' "\$json"
    exit 0
    ;;
  "run view")
    [ "\${FM_TEST_SLOW_READ:-}" != jobs ] || { trap '' TERM; sleep 10; }
    IFS= read -r json < "\$FM_TEST_RUN_VIEW"
    printf '%s\\n' "\$json"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
  write_github_outcome "$case_dir" MERGED true false main
  : > "$case_dir/github-rules"
  write_pr_view "$case_dir" main deadbeefcafefeed0000000000000000deadbeef
  write_run_list "$case_dir" '[]'
  write_run_view "$case_dir" ''
}

write_github_outcome() {
  local case_dir=$1 state=$2 merged=$3 queued=$4 base=$5
  printf '%s\n' \
    "state=$state" \
    "merged=$merged" \
    "queued=$queued" \
    "base=$base" > "$case_dir/github-outcome"
}

write_pr_view() {
  local case_dir=$1 base=$2 sha=$3
  printf '{"baseRefName":"%s","mergeCommit":{"oid":"%s"}}\n' \
    "$base" "$sha" > "$case_dir/pr-view"
  printf '%s\n' "$base" > "$case_dir/pr-base"
}

write_run_list() {
  local case_dir=$1 json=$2
  printf '%s\n' "$json" | jq -c 'map(.headBranch //= "main")' > "$case_dir/run-list"
}

write_run_view() {
  local case_dir=$1 json=$2
  printf '%s\n' "$json" > "$case_dir/run-view"
}

run_merge() {
  local case_dir=$1 rc; shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="${FM_TEST_HOME:-$ROOT}" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
  FM_TEST_GH_LOG="$case_dir/gh.log" \
  FM_TEST_GH_OUTCOME="$case_dir/github-outcome" \
  FM_TEST_GH_RULES="$case_dir/github-rules" \
  FM_TEST_PR_VIEW="$case_dir/pr-view" \
  FM_TEST_PR_BASE="$case_dir/pr-base" \
  FM_TEST_RUN_LIST="$case_dir/run-list" \
  FM_TEST_RUN_VIEW="$case_dir/run-view" \
  FM_MAIN_CI_WATCH_SECS="${FM_MAIN_CI_WATCH_SECS-}" \
  PATH="$case_dir/fakebin:$BASE_PATH" \
    "$PR_MERGE" "$@"
  rc=$?
  return "$rc"
}

# Run one watcher sweep's worth of the armed check exactly as run_check_process
# would: bash on the state/<id>.check.sh bytes with the fake forge on PATH.
run_check() {
  local case_dir=$1 check=$2 rc
  PATH="$case_dir/fakebin:$BASE_PATH" \
  FM_TEST_GH_LOG="$case_dir/gh.log" \
  FM_TEST_GH_OUTCOME="$case_dir/github-outcome" \
  FM_TEST_GH_RULES="$case_dir/github-rules" \
  FM_TEST_PR_VIEW="$case_dir/pr-view" \
  FM_TEST_PR_BASE="$case_dir/pr-base" \
  FM_TEST_RUN_LIST="$case_dir/run-list" \
  FM_TEST_RUN_VIEW="$case_dir/run-view" \
  FM_TEST_RUN_LIST_FAIL="${FM_TEST_RUN_LIST_FAIL:-}" \
  FM_TEST_SLOW_READ="${FM_TEST_SLOW_READ:-}" \
    bash -c '. "$1"; fm_exec_timed "${FM_CHECK_TIMEOUT:-30}" 1 bash "$2"' \
      _ "$ROOT/bin/fm-timeout-lib.sh" "$case_dir/state/$check" > "$case_dir/check-out" 2> "$case_dir/check-err"
  rc=$?
  return "$rc"
}

CHECK_NAME=task-x1-main-ci-9

test_verified_merge_arms_ci_watch() {
  local case_dir rc
  case_dir=$(make_case arms-on-merge)
  add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"

  set +e
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "arms-on-merge: fm-pr-merge should succeed"
  assert_grep "armed: state/$CHECK_NAME.check.sh" "$case_dir/stdout" \
    "arms-on-merge: the CI watch was not reported armed"
  assert_present "$case_dir/state/$CHECK_NAME.check.sh" \
    "arms-on-merge: the armed check file is missing"
  assert_present "$case_dir/state/$CHECK_NAME.check-trust" \
    "arms-on-merge: the check trust binding is missing"
  [ "$(stat -c %a "$case_dir/state/$CHECK_NAME.check.sh")" = 700 ] \
    || fail "arms-on-merge: the armed check is not mode 0700"
  pass "fm-pr-merge arms the base-branch CI watch after a verified merge"
}

test_refused_merge_arms_nothing() {
  local case_dir rc
  case_dir=$(make_case refused-merge)
  add_forge_mocks "$case_dir" 6262626262626262626262626262626262626262
  write_github_outcome "$case_dir" OPEN false false main

  set +e
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "refused-merge: an unproved merge must refuse"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "refused-merge: a refused merge armed a CI watch"
  pass "fm-pr-merge arms no CI watch when the merge is refused"
}

test_queued_merge_arms_nothing() {
  local case_dir rc
  case_dir=$(make_case queued-merge)
  add_forge_mocks "$case_dir" 7373737373737373737373737373737373737373
  write_github_outcome "$case_dir" OPEN false true main

  set +e
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "queued-merge: a queued merge still reports verified"
  assert_grep 'is queued' "$case_dir/stdout" \
    "queued-merge: the queued outcome was not reported"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "queued-merge: a queued merge armed a CI watch before landing"
  pass "fm-pr-merge arms no CI watch while the merge is only queued"
}

test_arm_failure_never_fails_the_merge() {
  local case_dir rc
  case_dir=$(make_case arm-failure)
  add_forge_mocks "$case_dir" 8484848484848484848484848484848484848484

  set +e
  FM_MAIN_CI_WATCH_SECS=bogus \
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "arm-failure: a failed watch arm must not fail a verified merge"
  assert_grep 'is merged' "$case_dir/stdout" \
    "arm-failure: the verified merge was not still reported"
  assert_grep 'could not arm the base-branch CI watch' "$case_dir/stderr" \
    "arm-failure: the arming failure was not reported"
  pass "fm-pr-merge keeps a verified merge successful when watch arming fails"
}

test_failing_run_wakes_once() {
  local case_dir rc
  case_dir=$(make_case failing-run)
  add_forge_mocks "$case_dir" 9494949494949494949494949494949494949494
  write_run_list "$case_dir" \
    '[{"databaseId":37096198505,"workflowName":"CI","status":"completed","conclusion":"failure"}]'
  write_run_view "$case_dir" \
    '{"jobs":[{"name":"Behavior portable serial 4","conclusion":"failure"},{"name":"lint","conclusion":"success"}]}'

  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "failing-run: fm-pr-merge should succeed"

  set +e
  run_check "$case_dir" "$CHECK_NAME.check.sh"
  rc=$?
  set -e
  expect_code 0 "$rc" "failing-run: the check must exit 0"

  # One line, naming the PR and the failing workflow plus its failing job; the
  # watcher wraps whatever the check prints into its single check wake.
  [ "$(wc -l < "$case_dir/check-out")" = 1 ] \
    || fail "failing-run: expected exactly one wake line, got $(wc -l < "$case_dir/check-out")"
  assert_grep 'main CI failed after https://github.com/example/repo/pull/9: CI / Behavior portable serial 4' \
    "$case_dir/check-out" \
    "failing-run: the wake did not name the PR, workflow, and job"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "failing-run: the fired check was not retired"
  assert_absent "$case_dir/state/$CHECK_NAME.check-trust" \
    "failing-run: the fired check's trust was not retired"
  assert_durable_verdict "$case_dir"
  FM_STATE_OVERRIDE="$case_dir/state" bash -c '
    . "$1"
    fm_wake_append check "$2" "check: $2: $3" 1 || exit 1
    fm_wake_print_deduped "$FM_WAKE_QUEUE"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$case_dir/state/$CHECK_NAME.check.sh" "$(cat "$case_dir/check-out")" \
    > "$case_dir/deduped" || fail "failing-run: watcher append failed"
  awk -F '\t' -v key="$case_dir/state/$CHECK_NAME.check.sh" '$3 == "check" && $4 == key' \
    "$case_dir/deduped" > "$case_dir/deduped-ci"
  [ "$(wc -l < "$case_dir/deduped-ci")" = 1 ] || fail "failing-run: duplicate watcher wake was not collapsed"
  awk -F '\t' '{ print $5 }' "$case_dir/deduped-ci" > "$case_dir/deduped-payload"
  printf 'check: %s: %s\n' "$case_dir/state/$CHECK_NAME.check.sh" "$(cat "$case_dir/check-out")" \
    > "$case_dir/expected-payload"
  cmp -s "$case_dir/expected-payload" "$case_dir/deduped-payload" || fail "failing-run: deduplication lost alert"
  pass "a failing post-merge run produces exactly one wake naming the PR and job"
}

test_green_run_retires_silently() {
  local case_dir rc
  case_dir=$(make_case green-run)
  add_forge_mocks "$case_dir" a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5
  write_run_list "$case_dir" \
    '[{"databaseId":37136077554,"workflowName":"CI","status":"completed","conclusion":"success"}]'

  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "green-run: fm-pr-merge should succeed"

  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "green-run: the check must exit 0"
  [ ! -s "$case_dir/check-out" ] \
    || fail "green-run: a green run must not wake firstmate"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "green-run: a green run did not retire the check"
  assert_absent "$case_dir/state/$CHECK_NAME.check-trust" \
    "green-run: a green run did not retire the trust"
  assert_no_ci_wake "$case_dir"
  pass "a green post-merge run retires the check with no wake"
}

test_pending_then_green_retires_silently() {
  local case_dir rc
  case_dir=$(make_case pending-green)
  add_forge_mocks "$case_dir" b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6
  write_run_list "$case_dir" \
    '[{"databaseId":1,"workflowName":"CI","status":"in_progress","conclusion":""}]'

  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "pending-green: fm-pr-merge should succeed"

  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "pending-green: the pending sweep must exit 0"
  [ ! -s "$case_dir/check-out" ] \
    || fail "pending-green: a pending run must not wake firstmate"
  assert_present "$case_dir/state/$CHECK_NAME.check.sh" \
    "pending-green: a pending run retired the check early"

  write_run_list "$case_dir" \
    '[{"databaseId":1,"workflowName":"CI","status":"completed","conclusion":"success"}]'
  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "pending-green: the green sweep must exit 0"
  [ ! -s "$case_dir/check-out" ] \
    || fail "pending-green: the green sweep must not wake firstmate"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "pending-green: the green sweep did not retire the check"
  assert_no_ci_wake "$case_dir"
  pass "a pending-then-green sequence retires silently"
}

test_deadline_without_runs_wakes_not_observed() {
  local case_dir rc
  case_dir=$(make_case deadline-no-runs)
  add_forge_mocks "$case_dir" c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7c7
  write_run_list "$case_dir" '[]'

  FM_MAIN_CI_WATCH_SECS=0 \
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "deadline-no-runs: fm-pr-merge should succeed"

  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "deadline-no-runs: the check must exit 0"
  [ "$(wc -l < "$case_dir/check-out")" = 1 ] \
    || fail "deadline-no-runs: expected exactly one timeout wake line"
  assert_grep 'main CI not observed after https://github.com/example/repo/pull/9' \
    "$case_dir/check-out" \
    "deadline-no-runs: the timeout wake did not name the PR"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "deadline-no-runs: the timed-out check was not retired"
  assert_durable_verdict "$case_dir"
  pass "a deadline with no run wakes once with not-observed and retires"
}

test_deadline_with_pending_runs_wakes() {
  local case_dir rc
  case_dir=$(make_case deadline-pending)
  add_forge_mocks "$case_dir" d8d8d8d8d8d8d8d8d8d8d8d8d8d8d8d8d8d8d8d8
  write_run_list "$case_dir" \
    '[{"databaseId":2,"workflowName":"CI","status":"in_progress","conclusion":""}]'

  FM_MAIN_CI_WATCH_SECS=0 \
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "deadline-pending: fm-pr-merge should succeed"

  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "deadline-pending: the check must exit 0"
  [ "$(wc -l < "$case_dir/check-out")" = 1 ] \
    || fail "deadline-pending: expected exactly one timeout wake line"
  assert_grep 'main CI still pending after https://github.com/example/repo/pull/9: CI' \
    "$case_dir/check-out" \
    "deadline-pending: the timeout wake did not name the pending workflow"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "deadline-pending: the timed-out check was not retired"
  assert_durable_verdict "$case_dir"
  pass "a deadline with runs still pending wakes once and retires"
}

test_pending_inside_deadline_stays_silent() {
  local case_dir rc
  case_dir=$(make_case pending-inside)
  add_forge_mocks "$case_dir" e9e9e9e9e9e9e9e9e9e9e9e9e9e9e9e9e9e9e9e9
  write_run_list "$case_dir" \
    '[{"databaseId":3,"workflowName":"CI","status":"queued","conclusion":""}]'

  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "pending-inside: fm-pr-merge should succeed"

  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "pending-inside: the check must exit 0"
  [ ! -s "$case_dir/check-out" ] \
    || fail "pending-inside: a queued run must not wake firstmate"
  assert_present "$case_dir/state/$CHECK_NAME.check.sh" \
    "pending-inside: a queued run retired the check early"
  pass "a pending run inside the deadline stays silent and armed"
}

test_deadline_with_forge_error_wakes_not_observed() {
  local case_dir rc
  case_dir=$(make_case deadline-forge-error)
  add_forge_mocks "$case_dir" a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1

  FM_MAIN_CI_WATCH_SECS=0 \
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "deadline-forge-error: fm-pr-merge should succeed"

  FM_TEST_RUN_LIST_FAIL=1 \
  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "deadline-forge-error: the check must exit 0"
  [ "$(wc -l < "$case_dir/check-out")" = 1 ] \
    || fail "deadline-forge-error: expected exactly one timeout wake line"
  assert_grep 'main CI not observed after https://github.com/example/repo/pull/9' \
    "$case_dir/check-out" \
    "deadline-forge-error: an unreadable CI never produced the bounded wake"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" \
    "deadline-forge-error: the timed-out check was not retired"
  pass "a deadline with an unreadable forge wakes once with not-observed and retires"
}

test_forge_error_inside_deadline_stays_silent() {
  local case_dir rc
  case_dir=$(make_case forge-error)
  add_forge_mocks "$case_dir" f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0

  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "forge-error: fm-pr-merge should succeed"

  FM_TEST_RUN_LIST_FAIL=1 \
  run_check "$case_dir" "$CHECK_NAME.check.sh" \
    || fail "forge-error: the check must exit 0"
  [ ! -s "$case_dir/check-out" ] \
    || fail "forge-error: a failed run-list read must not wake firstmate"
  assert_present "$case_dir/state/$CHECK_NAME.check.sh" \
    "forge-error: a failed read retired the check early"
  pass "a forge read error inside the deadline stays silent and armed"
}

test_direct_arm_and_bad_input() {
  local case_dir rc
  case_dir=$(make_case direct-arm)

  set +e
  FM_STATE_OVERRIDE="$case_dir/state" "$CI_WATCH" task-x1 \
    https://github.com/example/repo/pull/9 > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "direct-arm: the arming script should succeed"
  assert_grep "armed: state/$CHECK_NAME.check.sh" "$case_dir/stdout" \
    "direct-arm: the armed check was not reported"
  assert_present "$case_dir/state/$CHECK_NAME.check-trust" \
    "direct-arm: the check was not trust-bound"

  set +e
  FM_STATE_OVERRIDE="$case_dir/state" "$CI_WATCH" 'bad id' \
    https://github.com/example/repo/pull/9 >/dev/null 2>&1
  rc=$?
  set -e
  expect_code 2 "$rc" "direct-arm: an invalid task id must refuse"

  set +e
  FM_STATE_OVERRIDE="$case_dir/state" "$CI_WATCH" task-x1 \
    https://gitlab.example.com/group/proj/-/merge_requests/9 >/dev/null 2>&1
  rc=$?
  set -e
  expect_code 2 "$rc" "direct-arm: a non-GitHub URL must refuse"
  pass "fm-main-ci-watch.sh arms directly and refuses invalid input"
}

test_verified_merge_binds_reviewed_head_and_arms() {
  local case_dir rc
  case_dir=$(make_case head-bound-merge)
  mkdir -p "$case_dir/wt"
  add_forge_mocks "$case_dir" a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0
  : > "$case_dir/gh-axi.log"

  set +e
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "head-bound-merge: fm-pr-merge should succeed"
  grep -qxF 'pr merge 9 --repo example/repo --squash --match-head-commit a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0' "$case_dir/gh-axi.log" \
    || fail "head-bound-merge: gh-axi pr merge was not bound to the reviewed head"
  assert_grep "armed: state/$CHECK_NAME.check.sh" "$case_dir/stdout" \
    "head-bound-merge: the CI watch was not reported armed"
  [ -f "$case_dir/state/$CHECK_NAME.check.sh" ] \
    || fail "head-bound-merge: the armed check file is missing"
  pass "fm-pr-merge binds the merge to the reviewed head and arms the watch"
}

test_other_branch_cannot_decide_verdict() {
  local case_dir conclusion status
  case_dir=$(make_case other-branch)
  add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
  write_pr_view "$case_dir" develop deadbeefcafefeed0000000000000000deadbeef
  run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "other-branch: merge failed"
  for conclusion in success failure pending; do
    status=completed
    if [ "$conclusion" = pending ]; then status=in_progress; conclusion=; fi
    write_run_list "$case_dir" \
      "[{\"databaseId\":1,\"headBranch\":\"release\",\"workflowName\":\"Release\",\"status\":\"$status\",\"conclusion\":\"$conclusion\"}]"
    run_check "$case_dir" "$CHECK_NAME.check.sh" || fail "other-branch: check failed"
    [ ! -s "$case_dir/check-out" ] || fail "other-branch: unrelated run woke firstmate"
    assert_present "$case_dir/state/$CHECK_NAME.check.sh" "other-branch: unrelated run retired watch"
  done
  write_run_list "$case_dir" \
    '[{"databaseId":2,"headBranch":"develop","workflowName":"CI","status":"completed","conclusion":"failure"}]'
  write_run_view "$case_dir" '{"jobs":[]}'
  run_check "$case_dir" "$CHECK_NAME.check.sh" || fail "other-branch: base check failed"
  assert_grep 'develop CI failed after' "$case_dir/check-out" "other-branch: base failure was lost"
  assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "other-branch: base failure did not retire"
  pass "only the resolved base branch can decide the merge CI verdict"
}

test_slow_reads_leave_time_for_verdict() {
  local stage case_dir start
  for stage in pr list jobs; do
    case_dir=$(make_case "slow-$stage")
    add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
    write_run_list "$case_dir" \
      '[{"databaseId":2,"workflowName":"CI","status":"completed","conclusion":"failure"}]'
    FM_MAIN_CI_WATCH_SECS=1 run_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "slow-$stage: merge failed"
    start=$SECONDS
    FM_CHECK_TIMEOUT=5 FM_TEST_SLOW_READ=$stage run_check "$case_dir" "$CHECK_NAME.check.sh" \
      || fail "slow-$stage: check failed"
    [ "$((SECONDS - start))" -lt 5 ] || fail "slow-$stage: exhausted watcher budget"
    [ "$(wc -l < "$case_dir/check-out")" = 1 ] || fail "slow-$stage: expected one verdict"
    if [ "$stage" = jobs ]; then
      assert_grep 'main CI failed after https://github.com/example/repo/pull/9: CI' "$case_dir/check-out" "slow-jobs: proven failure was lost: $(cat "$case_dir/check-out")"
    else
      assert_grep 'CI not observed after' "$case_dir/check-out" "slow-$stage: timeout was lost"
    fi
    assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "slow-$stage: watch stayed armed"
  done
  pass "slow forge reads cannot suppress timeout or proven failure verdicts"
}

test_small_check_budgets() {
  local budget outcome stage case_dir
  for budget in 1 2 3; do
    for outcome in success failure pending empty; do
      case_dir=$(make_case "small-$budget-$outcome")
      add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
      case "$outcome" in
        success|failure)
          write_run_list "$case_dir" \
            "[{\"databaseId\":1,\"workflowName\":\"CI\",\"status\":\"completed\",\"conclusion\":\"$outcome\"}]"
          ;;
        pending)
          write_run_list "$case_dir" \
            '[{"databaseId":1,"workflowName":"CI","status":"in_progress","conclusion":""}]'
          ;;
        empty) write_run_list "$case_dir" '[]' ;;
      esac
      write_run_view "$case_dir" '{"jobs":[{"name":"Tests","conclusion":"failure"}]}'
      FM_STATE_OVERRIDE="$case_dir/state" "$CI_WATCH" task-x1 https://github.com/example/repo/pull/9 \
        > "$case_dir/stdout" || fail "small-$budget-$outcome: arm failed"
      FM_CHECK_TIMEOUT=$budget run_check "$case_dir" "$CHECK_NAME.check.sh" \
        || fail "small-$budget-$outcome: check exceeded budget"
      case "$outcome" in
        success)
          [ ! -s "$case_dir/check-out" ] || fail "small-$budget: green woke firstmate"
          assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "small-$budget: green never read"
          ;;
        failure)
          assert_grep 'main CI failed after https://github.com/example/repo/pull/9: CI / Tests' \
            "$case_dir/check-out" "small-$budget: failure or job never read"
          assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "small-$budget: failure stayed armed"
          ;;
        *)
          [ ! -s "$case_dir/check-out" ] || fail "small-$budget: waiting woke firstmate"
          assert_present "$case_dir/state/$CHECK_NAME.check.sh" "small-$budget: waiting retired"
          ;;
      esac
    done
    for stage in pr list jobs; do
      case_dir=$(make_case "small-$budget-slow-$stage")
      add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
      write_run_list "$case_dir" \
        '[{"databaseId":1,"workflowName":"CI","status":"completed","conclusion":"failure"}]'
      FM_MAIN_CI_WATCH_SECS=0 FM_STATE_OVERRIDE="$case_dir/state" \
        "$CI_WATCH" task-x1 https://github.com/example/repo/pull/9 > "$case_dir/stdout" \
        || fail "small-$budget-slow-$stage: arm failed"
      FM_CHECK_TIMEOUT=$budget FM_TEST_SLOW_READ=$stage run_check "$case_dir" "$CHECK_NAME.check.sh" \
        || fail "small-$budget-slow-$stage: check exceeded budget"
      [ "$(wc -l < "$case_dir/check-out")" = 1 ] || fail "small-$budget-slow-$stage: verdict lost"
      if [ "$stage" = jobs ]; then
        assert_grep 'main CI failed after' "$case_dir/check-out" "small-$budget: proven failure lost"
      else
        assert_grep 'CI not observed after' "$case_dir/check-out" "small-$budget: deadline verdict lost"
      fi
      assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "small-$budget-slow-$stage: stayed armed"
    done
  done
  pass "one-to-three-second check budgets observe CI and survive slow readers"
}

test_timed_bound_validation() {
  local value rc
  for value in 0 0.000 -1 01 0.1.2 nope; do
    if bash -c '. "$1"; fm_exec_timed "$2" 0.1 true' _ "$ROOT/bin/fm-timeout-lib.sh" "$value" \
      > /dev/null 2>&1; then rc=0; else rc=$?; fi
    expect_code 125 "$rc" "invalid timed bound $value was accepted"
    if bash -c '. "$1"; fm_exec_timed 0.1 "$2" true' _ "$ROOT/bin/fm-timeout-lib.sh" "$value" \
      > /dev/null 2>&1; then rc=0; else rc=$?; fi
    expect_code 125 "$rc" "invalid grace $value was accepted"
  done
  pass "fractional timeout support still refuses invalid bounds and grace"
}

assert_durable_verdict() {
  local case_dir=$1 line key
  line=$(cat "$case_dir/check-out")
  key="$case_dir/state/$CHECK_NAME.check.sh"
  awk -F '\t' -v key="$key" -v payload="check: $key: $line" '
    $3 == "check" && $4 == key {
      count++
      if (NF != 5 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ || $5 != payload) bad=1
    }
    END { exit (bad || count != 1) }
  ' "$case_dir/state/.wake-queue" || fail "durable-verdict: expected one queued check row matching the alert"
}

assert_no_ci_wake() {
  local case_dir=$1
  [ -f "$case_dir/state/.wake-queue" ] || return 0
  awk -F '\t' -v key="$case_dir/state/$CHECK_NAME.check.sh" '
    $3 == "check" && $4 == key { found=1 }
    END { exit found }
  ' "$case_dir/state/.wake-queue" || fail "silent CI verdict queued a wake"
}

test_inconclusive_terminal_runs() {
  local outcome case_dir
  for outcome in cancelled neutral skipped mixed green-mixed failure-mixed pending-mixed; do
    case_dir=$(make_case "inconclusive-$outcome")
    add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
    write_run_list "$case_dir" \
      '[{"databaseId":1,"workflowName":"CI","status":"completed","conclusion":"cancelled"}]'
    case "$outcome" in
      neutral|skipped)
        write_run_list "$case_dir" \
          "[{\"databaseId\":1,\"workflowName\":\"CI\",\"status\":\"completed\",\"conclusion\":\"$outcome\"}]" ;;
      mixed|green-mixed|failure-mixed|pending-mixed)
        local conclusion=neutral status=completed
        case "$outcome" in
          green-mixed) conclusion=success ;;
          failure-mixed) conclusion=failure ;;
          pending-mixed) conclusion=; status=in_progress ;;
        esac
        write_run_list "$case_dir" \
          "[{\"databaseId\":1,\"workflowName\":\"CI\",\"status\":\"completed\",\"conclusion\":\"cancelled\"},{\"databaseId\":2,\"workflowName\":\"Lint\",\"status\":\"$status\",\"conclusion\":\"$conclusion\"}]" ;;
    esac
    FM_STATE_OVERRIDE="$case_dir/state" "$CI_WATCH" task-x1 https://github.com/example/repo/pull/9 \
      > "$case_dir/stdout" || fail "inconclusive-$outcome: arm failed"
    run_check "$case_dir" "$CHECK_NAME.check.sh" || fail "inconclusive-$outcome: check failed"
    case "$outcome" in
      green-mixed|pending-mixed)
        [ ! -s "$case_dir/check-out" ] || fail "$outcome: unexpected alert"
        assert_absent "$case_dir/state/.wake-queue" "$outcome: unexpected queued wake"
        if [ "$outcome" = pending-mixed ]; then
          assert_present "$case_dir/state/$CHECK_NAME.check.sh" "$outcome: pending retired"
        else
          assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "$outcome: green stayed armed"
        fi ;;
      *)
        if [ "$outcome" = failure-mixed ]; then
          assert_grep 'main CI failed after' "$case_dir/check-out" "$outcome: failure lost"
        elif [ "$outcome" = mixed ]; then
          assert_grep 'main CI inconclusive after https://github.com/example/repo/pull/9: CI:cancelled, Lint:neutral' \
            "$case_dir/check-out" "$outcome: conclusions lost"
        else
          assert_grep "main CI inconclusive after https://github.com/example/repo/pull/9: CI:$outcome" \
            "$case_dir/check-out" "$outcome: inconclusive verdict lost"
        fi
        [ "$(wc -l < "$case_dir/check-out")" = 1 ] || fail "$outcome: expected exactly one line"
        assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "$outcome: terminal check stayed armed"
        assert_durable_verdict "$case_dir" ;;
    esac
  done
  pass "terminal runs need a success for silent retirement and queue inconclusive alerts"
}

test_failed_append_preserves_check() {
  local outcome case_dir
  for outcome in failure cancelled empty pending; do
    case_dir=$(make_case "append-failed-$outcome")
    add_forge_mocks "$case_dir" 5151515151515151515151515151515151515151
    case "$outcome" in
      failure|cancelled)
        write_run_list "$case_dir" \
          "[{\"databaseId\":1,\"workflowName\":\"CI\",\"status\":\"completed\",\"conclusion\":\"$outcome\"}]" ;;
      pending)
        write_run_list "$case_dir" \
          '[{"databaseId":1,"workflowName":"CI","status":"in_progress","conclusion":""}]' ;;
      empty) write_run_list "$case_dir" '[]' ;;
    esac
    FM_MAIN_CI_WATCH_SECS=0 FM_STATE_OVERRIDE="$case_dir/state" \
      "$CI_WATCH" task-x1 https://github.com/example/repo/pull/9 > "$case_dir/stdout" \
      || fail "append-failed-$outcome: arm failed"
    : > "$case_dir/state/.wake-queue.lock"
    FM_CHECK_TIMEOUT=1 run_check "$case_dir" "$CHECK_NAME.check.sh" \
      || fail "append-failed-$outcome: blocked append exceeded budget"
    [ ! -s "$case_dir/check-out" ] || fail "append-failed-$outcome: undurable alert printed"
    assert_present "$case_dir/state/$CHECK_NAME.check.sh" "append-failed-$outcome: check retired"
    assert_present "$case_dir/state/$CHECK_NAME.check-trust" "append-failed-$outcome: trust retired"
    assert_absent "$case_dir/state/.wake-queue" "append-failed-$outcome: unexpected wake"
    rm "$case_dir/state/.wake-queue.lock"
    run_check "$case_dir" "$CHECK_NAME.check.sh" || fail "append-failed-$outcome: retry failed"
    assert_absent "$case_dir/state/$CHECK_NAME.check.sh" "append-failed-$outcome: retry stayed armed"
    assert_durable_verdict "$case_dir"
  done
  pass "every alert stays armed on append failure and durably retires on retry"
}

test_inconclusive_terminal_runs
test_failed_append_preserves_check
test_timed_bound_validation
test_small_check_budgets
test_other_branch_cannot_decide_verdict
test_slow_reads_leave_time_for_verdict
test_verified_merge_binds_reviewed_head_and_arms
test_verified_merge_arms_ci_watch
test_refused_merge_arms_nothing
test_queued_merge_arms_nothing
test_arm_failure_never_fails_the_merge
test_failing_run_wakes_once
test_green_run_retires_silently
test_pending_then_green_retires_silently
test_deadline_without_runs_wakes_not_observed
test_deadline_with_pending_runs_wakes
test_pending_inside_deadline_stays_silent
test_deadline_with_forge_error_wakes_not_observed
test_forge_error_inside_deadline_stays_silent
test_direct_arm_and_bad_input
printf 'all fm-main-ci-watch tests passed\n'
