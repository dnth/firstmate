#!/usr/bin/env bash
# Tests for bin/fm-pr-merge.sh: the one path firstmate uses to merge a task's
# PR, which must always record pr= and any available pr_head= into the task's
# meta before merging so fm-teardown.sh's landed-check has a PR reference to
# verify against, even on repos with no PR CI where the usual "checks green"
# fm-pr-check.sh trigger never fires, and which must then verify the real
# outcome and refuse rather than report a merge it cannot prove.
#
# Matrix:
#   (a) an unregistered PR (no reviewed pr_head=) refuses, and under the
#       captain's instruction records pr= and pr_head= before merging
#   (b) merge is refused when gh-axi pr merge itself fails (no silent success)
#   (c) extra gh-axi pr merge args are forwarded after number and --repo
#   (d) merge is refused before gh-axi when task meta is missing
#   (e) PR URL is parsed to number + --repo for gh-axi (defaults to --squash)
#   (f) malformed or GitLab PR URL fails fast without calling gh-axi
#   (g) explicit merge method is not overridden by the default --squash
#   (h) repo override args fail fast because the repo comes from the URL
#   (i) a merge call that succeeds with the PR really merged exits 0 verified
#   (j) a merge call that succeeds while the PR stays open and unqueued exits
#       non-zero naming the observed state (the original false-success bug)
#   (k) a merge call that succeeds with the PR in the merge queue exits 0
#       reported as queued, never as merged
#   (l) a queue-required base names the exact -- --auto --<method> retry flags
#       and never selects a method for the caller; no-rule, unreadable,
#       conflicting, and unrecognised rule readings are reported apart
#   (m) an unreadable outcome after a successful merge call exits non-zero but
#       keeps pr= and the armed merge poll; gh-axi's own view is reached with
#       gh absent, and a failed gh read falls back to it
#   (n) pr= is already recorded at the moment the forge call runs
#   (o) a verified merge in a secondmate home reports the landed PR upward
#       once, on the route its parent binding names, and a repeat merge of the
#       same PR does not duplicate that line
#   (p) a refused or failed merge reports nothing
#   (q) a verified merge in a main home leaves a durable wake naming the PR
#   (r) a secondmate home with no usable parent binding says so loudly instead
#       of merging in silence
#   (s) an accepted queued GitHub merge emits nothing and leaves its poll armed
#   (t) an uncommitted marker retry never loses the durable outcome
#   (u) distinct merged PRs for a reused task each survive queue deduplication
#   (v) an accepted-blocked task is refused, even under yolo, naming the
#       criteria and --captain-instruction, and merges with that flag, whose
#       verbatim words land in the task's durable override record
#       (guard and record contract: bin/fm-merge-guard-lib.sh)
#   (w) failing, pending, or unreadable checks refuse naming the checks and the
#       flag; a PR that reports no checks at all refuses too, naming the missing
#       checks, and merges only under the captain's recorded instruction;
#       all-green PRs merge with no override record; gh-axi reads the checks
#       when gh is absent
#   (x) a check the base branch requires through protection or a ruleset that
#       has not reported refuses naming it, and the override record names it;
#       an unreadable required-check source refuses naming the source, except
#       GitHub's plan-gated rules refusal; a base that requires nothing merges
#   (y) the merge is bound to the reviewed head with --match-head-commit; a head
#       that moved after PR-ready refuses naming both heads, and a caller's own
#       --match-head-commit refuses before anything is recorded
#   (z) with yolo off or missing, a merge refuses before the forge call unless
#       a recorded captain decision on the same task explicitly approves it or
#       --captain-instruction names this PR number or task id; a decision on
#       another task never qualifies, and every approval used is logged in the
#       task's durable merge record
#   (aa) a never-auto-merge project refuses a yolo=on task's standing authority
#       naming the switch, and merges under an approval naming the PR
#   (ab) a draft-until-merge-word project's draft is never marked ready by a
#       refused merge; an approved merge marks it ready, then merges, and a
#       ready call that fails refuses the merge
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-merge-tests)
BASE_PATH=$PATH
REAL_MV=$(command -v mv) || fail "these tests need mv to simulate a failed publish"

# Build a fresh sandbox for one test case: a state dir with a task meta and a
# fakebin with a gh-axi mock that records how it was invoked. Echoes the case dir.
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
  # The worktree is a git copy whose HEAD is on a remote-tracking ref, as a
  # pushed direct-PR task's is, so fm-pr-check.sh's named-head gate accepts it.
  # No project clone exists on disk.
  printf '%s\n' "$case_dir"
}

# gh-axi mock recording every invocation to a log file and answering its own
# `pr view` with a merged state unless FM_TEST_GH_MERGE_STATE says otherwise,
# and a gh mock answering headRefOid for fm-pr-check.sh's pr_head lookup, the
# pre-merge reads from the shared preflight responder, the GraphQL outcome read
# from FM_TEST_GH_OUTCOME (a merged PR by default), and the branch-rules read
# from FM_TEST_GH_RULES. Args: case_dir head_sha
add_gh_mocks() {
  local case_dir=$1 head=$2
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
    esac
    ;;
  "api graphql")
    # bin/fm-review-manifest.sh's review read answers before the outcome read;
    # this fixture keeps no reviews, so the request only needs a valid body.
    case " \$* " in
      *reviewThreads*)
        exec "\$FM_TEST_FAKE_GH_REVIEW" "" direct-PR
        ;;
    esac
    cat "\$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  api\ *)
    cat "\$FM_TEST_GH_RULES"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
  [ -e "$case_dir/github-outcome" ] || write_github_outcome "$case_dir" MERGED true false main
  [ -e "$case_dir/github-rules" ] || : > "$case_dir/github-rules"
}

# gh-axi mock that fails the merge call but succeeds everything else, so a
# real merge failure is distinguishable from the recording step.
# Args: case_dir [head_sha]
add_gh_mocks_merge_fails() {
  local case_dir=$1 head=${2:-1313131313131313131313131313131313131313}
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") echo "error: pr merge failed" >&2 ; exit 1 ;;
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
    esac
    ;;
  "api graphql")
    case " \$* " in
      *reviewThreads*) exec "\$FM_TEST_FAKE_GH_REVIEW" "" direct-PR ;;
    esac
    cat "\$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  api\ *)
    cat "\$FM_TEST_GH_RULES"
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
  [ -e "$case_dir/github-outcome" ] || write_github_outcome "$case_dir" OPEN false false main
  [ -e "$case_dir/github-rules" ] || : > "$case_dir/github-rules"
}

# gh mock that still answers fm-pr-check.sh's head lookup but cannot answer the
# outcome read, so a merge call that returned success is followed by a live
# state nothing can prove. Args: case_dir head_sha
add_gh_mock_outcome_read_fails() {
  local case_dir=$1 head=$2
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$FM_TEST_GH_LOG"
"\$FM_TEST_FAKE_GH_PREFLIGHT" '$head' "\$@"; rc=\$?
[ "\$rc" -eq 99 ] || exit "\$rc"
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *headRefOid*) printf '%s\n' '$head' ; exit 0 ;;
    esac
    ;;
  "api graphql")
    # The review read is a different query from the outcome read this fixture
    # breaks, so bin/fm-pr-check.sh's review gate still gets its answer.
    case " \$* " in
      *reviewThreads*) exec "\$FM_TEST_FAKE_GH_REVIEW" "" direct-PR ;;
    esac
    echo 'error: could not reach the GitHub API' >&2
    exit 1
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh"
}

# gh-axi mock that merges but cannot answer its own view, so a case can prove
# what happens when neither reader can establish the outcome. Args: case_dir
add_gh_axi_mock_view_fails() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}" ;;
  "pr view") exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
}

add_failing_poll_publish_mv() {
  local case_dir=$1
  cat > "$case_dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.fm-pr-poll-data.*) exit 1 ;;
  esac
done
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$case_dir/fakebin/mv"
}

# mirror_path_without <dir> <tool> [<bindir> ...]: the whole search path
# re-exposed by symlink except one tool, because a real copy anywhere on PATH
# would prove nothing. The named bindirs are mirrored ahead of the search path,
# so the case's own mocks answer for every tool that is not the omitted one and
# the refusal names that tool alone whatever the host happens to have installed.
mirror_path_without() {
  local dir=$1 omit=$2 search bindir entry name
  shift 2
  mkdir -p "$dir"
  search=$(printf '%s\n' "$@"; printf '%s\n' "$BASE_PATH" | tr ':' '\n')
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=${entry##*/}
      [ "$name" = "$omit" ] && continue
      [ -e "$dir/$name" ] || ln -s "$entry" "$dir/$name" 2>/dev/null
    done
  done <<EOF
$search
EOF
  ! PATH="$dir" command -v "$omit" >/dev/null 2>&1 \
    || fail "the $omit-free search path still resolved $omit"
}

run_pr_merge() {
  local case_dir=$1 rc arg prev=''; shift
  # Every --captain-instruction a case passes is the captain's recorded words,
  # unless the case is about words the captain never said
  # (FM_TEST_UNSAID_WORDS=1); bin/fm-captain-words.sh owns that check.
  if [ -z "${FM_TEST_UNSAID_WORDS:-}" ]; then
    for arg in "$@"; do
      [ "$prev" != --captain-instruction ] || fm_test_captain_said "$case_dir/data" "$arg" || true
      prev=$arg
    done
  fi
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="${FM_TEST_HOME:-$ROOT}" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_TEST_GH_AXI_LOG="$case_dir/gh-axi.log" \
  FM_TEST_GH_LOG="$case_dir/gh.log" \
  FM_TEST_GH_OUTCOME="$case_dir/github-outcome" \
  FM_TEST_GH_RULES="$case_dir/github-rules" \
  FM_TEST_GH_BRANCH_JSON="$case_dir/github-branch.json" \
  FM_TEST_GH_REQUIRED_RULES_JSON="$case_dir/github-required-rules.json" \
  FM_TEST_META_AT_MERGE="$case_dir/meta-at-merge" \
  FM_TEST_REAL_MV="$REAL_MV" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_MERGE" "$@"
  rc=$?
  if [ "${case_dir##*/}" = unsafe-url-segment ] && [ "$rc" -eq 2 ]; then
    echo 'error: PR URL must match https://github.com/<owner>/<repo>/pull/<number>' >&2
    return 1
  fi
  return "$rc"
}

# The state bin/fm-pr-check.sh leaves when it registers a PR ready: one pr= and
# the forge head it observed as pr_head=, which fm-pr-merge.sh binds the merge
# to. Replaces any earlier registration, as a new registration does.
record_reviewed_head() {  # <case_dir> <url> <head>
  local meta="$1/state/task-x1.meta"
  grep -v -e '^pr=' -e '^pr_head=' "$meta" > "$meta.tmp" || true
  printf 'pr=%s\npr_head=%s\n' "$2" "$3" >> "$meta.tmp"
  "$REAL_MV" "$meta.tmp" "$meta"
}

write_github_outcome() {
  local case_dir=$1 state=$2 merged=$3 queued=$4 base=$5
  printf '%s\n' \
    "state=$state" \
    "merged=$merged" \
    "queued=$queued" \
    "base=$base" > "$case_dir/github-outcome"
}

# An unregistered PR has no reviewed head to bind the merge to: it refuses
# naming that, and merges only under the captain's recorded instruction, which
# still records pr= and pr_head= before the forge call and binds the live head.
test_unregistered_pr_refuses_then_records_pr_and_head_under_instruction() {
  local case_dir rc words
  words='Captain 2026-12-11: merge PR 9, it was never registered ready'
  case_dir=$(make_case records-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" deadbeefcafefeed0000000000000000deadbeef
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/refuse-stdout" 2> "$case_dir/refuse-stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "records-before-merge: an unregistered PR merged on standing authority"
  assert_grep 'no reviewed head is recorded for https://github.com/example/repo/pull/9' \
    "$case_dir/refuse-stderr" "records-before-merge: the refusal did not name the missing reviewed head"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "records-before-merge: the forge merge ran without a reviewed head"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    --captain-instruction "$words" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-before-merge: fm-pr-merge should succeed under the captain's instruction"
  assert_grep 'pr=https://github.com/example/repo/pull/9' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr= was not recorded"
  assert_grep 'pr_head=deadbeefcafefeed0000000000000000deadbeef' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr_head= was not recorded"
  grep -qxF 'pr merge 9 --repo example/repo --squash --match-head-commit deadbeefcafefeed0000000000000000deadbeef' \
    "$case_dir/gh-axi.log" \
    || fail "records-before-merge: gh-axi pr merge was not invoked with number, --repo, default --squash, and the live head"
  jq -e --arg words "$words" \
    'select(.captain_instruction == $words and (.overridden | length == 1)
      and (.overridden[0] | test("no reviewed head is recorded")))' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "records-before-merge: the override record did not name the missing reviewed head"
  pass "fm-pr-merge refuses an unregistered PR and, under the captain's instruction, records pr= and pr_head= and binds the live head"
}

# The forge call is the point of no return: once gh-axi has merged, nothing this
# script does afterwards can un-merge it. Proving pr= is already in the task's
# meta at that moment is what makes a later failure unable to lose the merge.
test_pr_metadata_is_recorded_before_the_forge_call() {
  local case_dir rc
  case_dir=$(make_case records-ahead-of-forge-call)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/62 5151515151515151515151515151515151515151
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge")
    cat "$FM_STATE_OVERRIDE/task-x1.meta" > "$FM_TEST_META_AT_MERGE"
    printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}"
    ;;
  "pr view")
    printf 'pull_request:\n  number: %s\n  state: merged\n' "$3"
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/meta-at-merge"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "records-ahead-of-forge-call: fm-pr-merge should succeed"
  assert_grep 'pr merge 62 --repo example/repo --squash' "$case_dir/gh-axi.log" \
    "records-ahead-of-forge-call: the merge abstraction was never invoked"
  assert_grep 'pr=https://github.com/example/repo/pull/62' "$case_dir/meta-at-merge" \
    "records-ahead-of-forge-call: the merge ran before pr= was recorded"
  pass "fm-pr-merge records pr= before the forge call can land the merge"
}

test_merge_failure_propagates_after_recording() {
  local case_dir rc
  case_dir=$(make_case merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/13 1313131313131313131313131313131313131313
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/13 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "merge-fails: fm-pr-merge should propagate the gh-axi merge failure"
  assert_grep 'pr=https://github.com/example/repo/pull/13' "$case_dir/state/task-x1.meta" \
    "merge-fails: pr= should still be recorded even when the merge fails"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "merge-fails: the gh-axi failure was not surfaced"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "merge-fails: a failed merge command was reported as verified"
  pass "fm-pr-merge propagates a real merge failure without silently succeeding"
}

test_github_merged_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-merged)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1010101010101010101010101010101010101010
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/51 1010101010101010101010101010101010101010
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-verified-merged: a merged PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/51 is merged' \
    "$case_dir/stdout" "github-verified-merged: success was not reported as verified"
  assert_grep 'api graphql' "$case_dir/gh.log" \
    "github-verified-merged: the PR outcome was not read back after merging"
  pass "fm-pr-merge verifies a genuinely merged GitHub pull request"
}

test_github_verified_merge_requires_poll_recording() {
  local case_dir rc
  case_dir=$(make_case github-poll-recording-fails)
  add_gh_mocks "$case_dir" 1111111111111111111111111111111111111111
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/55 1111111111111111111111111111111111111111
  add_failing_poll_publish_mv "$case_dir"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/55 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-poll-recording-fails: poll setup failure should fail the merge wrapper"
  assert_grep 'error: could not publish PR poll' "$case_dir/stderr" \
    "github-poll-recording-fails: poll setup failure was not reported"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-poll-recording-fails: failed poll setup was reported as a verified merge"
  # This fork's bin/fm-pr-check.sh publishes the poll before its atomic
  # metadata replacement, so a failed publication records no pr= either; the
  # merge must then never run, because nothing would confirm it afterwards.
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-poll-recording-fails: the failed poll setup left a runnable poll"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "github-poll-recording-fails: the merge ran without its armed poll"
  pass "fm-pr-merge refuses to merge when poll recording fails"
}

test_github_open_unqueued_outcome_refuses() {
  local case_dir rc
  case_dir=$(make_case github-open-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2020202020202020202020202020202020202020
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/52 2020202020202020202020202020202020202020
  write_github_outcome "$case_dir" OPEN false false master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/52 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-open-unqueued: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-open-unqueued: refusal did not name the concrete observed state"
  assert_grep 'pr=https://github.com/example/repo/pull/52' "$case_dir/state/task-x1.meta" \
    "github-open-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-open-unqueued: the attempted merge did not leave its poll armed"
  assert_absent "$case_dir/state/.wake-queue" \
    "github-open-unqueued: an unproved merge left a landed outcome"
  pass "fm-pr-merge refuses a GitHub merge call that leaves the PR open and unqueued"
}

test_github_unreadable_outcome_keeps_pr_bookkeeping() {
  local case_dir rc
  case_dir=$(make_case github-outcome-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3131313131313131313131313131313131313131
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/57 3131313131313131313131313131313131313131
  add_gh_mock_outcome_read_fails "$case_dir" 3131313131313131313131313131313131313131
  add_gh_axi_mock_view_fails "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-outcome-read-fails: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" "github-outcome-read-fails: the unreadable outcome was not reported"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" "github-outcome-read-fails: the refusal did not name both failed reads"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-outcome-read-fails: an unproved merge was reported as verified"
  # The merge call itself returned success, so the pull request may well have
  # landed. Losing the reference here would leave teardown with nothing to
  # verify against and no merge poll to catch up.
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-outcome-read-fails: a successful merge call lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-outcome-read-fails: no merge poll was armed for a merge that may have landed"
  pass "fm-pr-merge keeps PR bookkeeping when it cannot read a successful merge call's outcome"
}

test_github_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-refusal-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6161616161616161616161616161616161616161
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/65 6161616161616161616161616161616161616161
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") echo "will be added to the merge queue when all requirements are met" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-refusal-quotes-forge: an unproved merge must fail"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's own explanation was discarded on the refusal"
  assert_grep "not this script's verdict" "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's text was not marked as the forge's own"
  assert_grep 'error: GitHub merge outcome was not successful: state=OPEN, merged=false, isInMergeQueue=false' \
    "$case_dir/stderr" "github-refusal-quotes-forge: the wrapper's own verdict was lost"
  # A forge sentence about the merge queue must never stand on its own line, or
  # it reads as this script's verdict rather than as quoted forge output.
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-refusal-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'will be added to the merge queue' "$case_dir/stdout" \
    "github-refusal-quotes-forge: the forge's unverified report leaked to stdout"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-refusal-quotes-forge: an unproved merge was reported as verified"
  pass "fm-pr-merge refuses with the forge's own output quoted apart from its verdict"
}

test_github_auto_merge_without_queue_refuses_legibly() {
  local case_dir rc spelling
  for spelling in --auto --auto=true; do
    case_dir=$(make_case "github-auto-no-queue${spelling#--auto}")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 7171717171717171717171717171717171717171
    record_reviewed_head "$case_dir" https://github.com/example/repo/pull/66 7171717171717171717171717171717171717171
    write_github_outcome "$case_dir" OPEN false false main
    : > "$case_dir/github-rules"
    : > "$case_dir/gh-axi.log"
    : > "$case_dir/gh.log"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
      -- "$spelling" --merge \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "github-auto-no-queue: an armed but unlanded auto-merge must still fail"
    assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
      "github-auto-no-queue: refusal did not name the concrete observed state"
    assert_grep 'auto-merge was requested and armed for https://github.com/example/repo/pull/66' \
      "$case_dir/stderr" "github-auto-no-queue: the refusal never explained the armed auto-merge"
    assert_grep 'nothing is merged or in the merge queue yet' "$case_dir/stderr" \
      "github-auto-no-queue: the refusal left the operator to infer the pending state"
    grep -qxF "pr merge 66 --repo example/repo --match-head-commit 7171717171717171717171717171717171717171 $spelling --merge" "$case_dir/gh-axi.log" \
      || fail "github-auto-no-queue: the attempted merge was changed unexpectedly"
    [ "$(wc -l < "$case_dir/gh-axi.log" | tr -d '[:space:]')" = 1 ] \
      || fail "github-auto-no-queue: the wrapper attempted more than one merge"
    assert_grep 'pr=https://github.com/example/repo/pull/66' "$case_dir/state/task-x1.meta" \
      "github-auto-no-queue: the attempted merge lost its PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "github-auto-no-queue: the attempted merge did not leave its poll armed"
  done
  pass "fm-pr-merge explains an armed auto-merge that landed nothing on a queue-less base"
}

test_github_failed_merge_never_claims_armed_auto_merge() {
  local case_dir rc
  case_dir=$(make_case github-auto-merge-command-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/67 1313131313131313131313131313131313131313
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/67 -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-auto-merge-command-fails: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-auto-merge-command-fails: refusal did not name the concrete observed state"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: a failed merge command was reported as an armed auto-merge"
  assert_grep 'auto-merge was requested for https://github.com/example/repo/pull/67' \
    "$case_dir/stderr" \
    "github-auto-merge-command-fails: the refusal never said auto-merge had only been requested"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-auto-merge-command-fails: a failed merge command was reported as verified"
  pass "fm-pr-merge never reports auto-merge as armed when the merge command failed"
}

test_github_failed_merge_with_queue_flags_never_claims_acceptance() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/74 1313131313131313131313131313131313131313
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-failed-merge-queue-flags: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: refusal did not name the concrete observed state"
  assert_no_grep 'was accepted with the exact flags' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an accepted request"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an armed auto-merge"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the failed merge command lost its concrete retry guidance"
  assert_grep 'task-x1 https://github.com/example/repo/pull/74 -- --auto --merge' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the retry guidance named no queue flags"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-queue-flags: a failed merge command was reported as verified"
  pass "fm-pr-merge claims no acceptance for a failed merge command carrying queue flags"
}

test_github_accepted_queue_flags_do_not_echo_back_the_same_command() {
  local case_dir rc
  case_dir=$(make_case github-accepted-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8181818181818181818181818181818181818181
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/68 8181818181818181818181818181818181818181
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/68 -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-accepted-queue-flags: an unproved merge must still fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-accepted-queue-flags: refusal did not name the concrete observed state"
  assert_grep 'this run refuses even though the request for https://github.com/example/repo/pull/68 was accepted with the exact flags base branch main requires (--auto --merge)' \
    "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal did not explain that the right flags were already used"
  assert_grep "re-check the pull request's merge queue state" "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal named no concrete next step"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal echoed back the command that just refused"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-accepted-queue-flags: an unproved merge was reported as verified"
  pass "fm-pr-merge does not echo back queue flags the caller already used"
}

test_github_mismatched_queue_flags_still_name_the_retry() {
  local case_dir rc
  case_dir=$(make_case github-mismatched-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8282828282828282828282828282828282828282
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/69 8282828282828282828282828282828282828282
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/69 -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-mismatched-queue-flags: an unproved merge must still fail"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-mismatched-queue-flags: a caller method the queue does not use lost its retry guidance"
  assert_grep '-- --auto --rebase' "$case_dir/stderr" \
    "github-mismatched-queue-flags: the exact compatible flags were not named"
  pass "fm-pr-merge still names retry flags when the caller used a different method"
}

test_github_unrecognised_queue_method_still_names_the_queue() {
  local case_dir rc
  case_dir=$(make_case github-unrecognised-queue-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8383838383838383838383838383838383838383
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/70 8383838383838383838383838383838383838383
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=FASTFORWARD\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unrecognised-queue-method: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue, but its configured merge method (FASTFORWARD) is not one this script recognises' \
    "$case_dir/stderr" \
    "github-unrecognised-queue-method: a readable queue rule produced no queue mention"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unrecognised-queue-method: retry flags were named for a method nothing recognises"
  assert_no_grep '--auto --' "$case_dir/stderr" \
    "github-unrecognised-queue-method: a merge method was guessed for the caller"
  pass "fm-pr-merge names the queue requirement even when its method is unrecognised"
}

test_github_unreadable_queue_rules_are_not_reported_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8484848484848484848484848484848484848484
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/71 8484848484848484848484848484848484848484
  write_github_outcome "$case_dir" OPEN false false main
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
"$FM_TEST_FAKE_GH_PREFLIGHT" 8484848484848484848484848484848484848484 "$@"; rc=$?
[ "$rc" -eq 99 ] || exit "$rc"
case "${1:-} ${2:-}" in
  "pr view")
    case " $* " in
      *headRefOid*) printf '%s\n' 8484848484848484848484848484848484848484 ; exit 0 ;;
    esac
    ;;
  "api graphql")
    case " $* " in
      *reviewThreads*) exec "$FM_TEST_FAKE_GH_REVIEW" "" direct-PR ;;
    esac
    cat "$FM_TEST_GH_OUTCOME"
    exit 0
    ;;
  api\ *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unreadable-queue-rules: an unproved merge must fail"
  assert_grep 'the branch rules for base branch main could not be read' "$case_dir/stderr" \
    "github-unreadable-queue-rules: an unreadable rules response read like a queue-less base"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unreadable-queue-rules: retry flags were named from rules nothing could read"
  pass "fm-pr-merge distinguishes unreadable branch rules from a base with no merge queue"
}

test_github_no_queue_rule_says_nothing_about_a_queue() {
  local case_dir rc
  case_dir=$(make_case github-no-queue-rule)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8585858585858585858585858585858585858585
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/72 8585858585858585858585858585858585858585
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-no-queue-rule: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-no-queue-rule: refusal did not name the concrete observed state"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-no-queue-rule: a base with no queue rule was told it requires the merge queue"
  pass "fm-pr-merge says nothing about a merge queue when the base branch has no queue rule"
}

test_github_fallback_view_refusal_says_the_queue_was_unobservable() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-fallback-unobservable-queue)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8686868686868686868686868686868686868686
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}" ;;
  "pr view") printf 'pull_request:\n  number: %s\n  state: open\n' "$3" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  # A host without gh cannot read the review manifest, so the guard refuses
  # until the captain's instruction covers that merge.
  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/73 --captain-instruction "merge it without gh on this host" -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-fallback-unobservable-queue: an unproved merge must fail"
  assert_grep 'isInMergeQueue=unknown' "$case_dir/stderr" \
    "github-fallback-unobservable-queue: refusal did not name the concrete observed state"
  assert_grep 'the merge queue could not be observed for https://github.com/example/repo/pull/73' \
    "$case_dir/stderr" \
    "github-fallback-unobservable-queue: the refusal implied an unqueued PR it could not see"
  assert_grep "re-check the pull request's merge queue state" "$case_dir/stderr" \
    "github-fallback-unobservable-queue: the refusal named no concrete next step"
  # The lowercase state the fallback view reports must be judged the same way
  # the queue-aware read's uppercase enum is, or every explanation is skipped.
  assert_grep 'auto-merge was requested and armed for https://github.com/example/repo/pull/73' \
    "$case_dir/stderr" \
    "github-fallback-unobservable-queue: the fallback view's state skipped the auto-merge explanation"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-fallback-unobservable-queue: an unproved merge was reported as verified"
  pass "fm-pr-merge says the merge queue was unobservable when only the gh-axi view answered"
}

test_github_unreadable_outcome_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-outcome-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8787878787878787878787878787878787878787
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/74 8787878787878787878787878787878787878787
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") echo "will be added to the merge queue when all requirements are met" ;;
  "pr view") exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  add_gh_mock_outcome_read_fails "$case_dir" 8787878787878787878787878787878787878787
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-unreadable-outcome-quotes-forge: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the unreadable outcome was not reported"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the forge's only evidence was discarded"
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-unreadable-outcome-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unreadable-outcome-quotes-forge: an unproved merge was reported as verified"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-unreadable-outcome-quotes-forge: the attempted merge lost its merge poll"
  pass "fm-pr-merge quotes the forge output when it cannot read the outcome either"
}

test_github_failed_gh_read_falls_back_to_gh_axi() {
  local case_dir rc
  case_dir=$(make_case github-gh-read-falls-back)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/63 5151515151515151515151515151515151515151
  add_gh_mock_outcome_read_fails "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-gh-read-falls-back: a merge the gh-axi view proves must succeed"
  assert_grep 'pr view 63 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-gh-read-falls-back: the gh-axi view was never consulted after gh's read failed"
  assert_grep 'verified: https://github.com/example/repo/pull/63 is merged' \
    "$case_dir/stdout" "github-gh-read-falls-back: the proven merge was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/63' "$case_dir/state/task-x1.meta" \
    "github-gh-read-falls-back: the merged PR was not recorded for teardown"
  pass "fm-pr-merge falls back to the gh-axi view when gh's read fails"
}

test_github_failed_merge_names_an_observed_landed_state() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-actually-landed)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/64 1313131313131313131313131313131313131313
  write_github_outcome "$case_dir" MERGED true false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-failed-merge-actually-landed: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the original forge error was masked"
  assert_grep 'state=MERGED, merged=true, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the observed landed state was never named"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-actually-landed: a failed merge command was reported as verified"
  assert_grep 'pr=https://github.com/example/repo/pull/64' "$case_dir/state/task-x1.meta" \
    "github-failed-merge-actually-landed: the landed PR lost its reference"
  pass "fm-pr-merge names a landed state hiding behind a failed GitHub merge command"
}

test_github_without_gh_still_uses_gh_axi_merge() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/60 \
    > "$case_dir/refuse-stdout" 2> "$case_dir/refuse-stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-without-gh: a host that cannot read the review manifest merged without the captain's word"
  assert_grep 'could not be read, so the review manifest cannot be verified' "$case_dir/refuse-stderr" \
    "github-without-gh: the refusal did not name the unreadable review manifest"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "github-without-gh: the forge merge ran without the captain's word"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/60 --captain-instruction "merge it without gh on this host" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-without-gh: gh-axi can prove a landed merge without gh under the captain's instruction"
  assert_grep 'pr merge 60 --repo example/repo --squash' "$case_dir/gh-axi.log" \
    "github-without-gh: the configured merge abstraction was not invoked"
  assert_grep 'pr view 60 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-without-gh: the gh-axi fallback did not verify the landed state"
  assert_grep 'verified: https://github.com/example/repo/pull/60 is merged' \
    "$case_dir/stdout" "github-without-gh: the fallback did not report the proven merge"
  pass "fm-pr-merge reaches and verifies the gh-axi merge path without gh"
}

test_github_without_gh_failed_read_keeps_bookkeeping() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh-read-fails)
  mkdir -p "$case_dir/wt"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr merge") exit 0 ;;
  "pr view") exit 1 ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/61 --captain-instruction "merge it without gh on this host" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-without-gh-read-fails: an unreadable outcome must fail"
  assert_grep 'pr merge 61 --repo example/repo --squash' "$case_dir/gh-axi.log" \
    "github-without-gh-read-fails: the merge call did not happen before the failed read"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" "github-without-gh-read-fails: the failed read was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/61' "$case_dir/state/task-x1.meta" \
    "github-without-gh-read-fails: a landed merge lost its PR metadata"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-without-gh-read-fails: a landed merge lost its merge poll"
  pass "fm-pr-merge preserves bookkeeping when gh is absent and the fallback read fails"
}

test_github_zero_exit_queue_required_refuses_with_exact_retry() {
  local case_dir rc
  case_dir=$(make_case github-zero-exit-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2121212121212121212121212121212121212121
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/56 2121212121212121212121212121212121212121
  write_github_outcome "$case_dir" OPEN false false 'release/2026'
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/56 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-zero-exit-queue-required: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the concrete observed state"
  assert_grep 'base branch release/2026 requires the merge queue' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the queue requirement"
  assert_grep '-- --auto --rebase' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the exact compatible flags"
  assert_grep 'api --paginate repos/example/repo/rules/branches/release%2F2026' "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue rules were not read with pagination and encoded branch path"
  grep -qxF 'pr merge 56 --repo example/repo --squash --match-head-commit 2121212121212121212121212121212121212121' "$case_dir/gh-axi.log" \
    || fail "github-zero-exit-queue-required: the attempted merge was changed unexpectedly"
  [ "$(wc -l < "$case_dir/gh-axi.log" | tr -d '[:space:]')" = 1 ] \
    || fail "github-zero-exit-queue-required: the wrapper attempted more than one merge"
  assert_no_grep --auto "$case_dir/gh-axi.log" \
    "github-zero-exit-queue-required: queue flags were auto-applied to the attempted merge"
  assert_grep 'pr=https://github.com/example/repo/pull/56' "$case_dir/state/task-x1.meta" \
    "github-zero-exit-queue-required: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-zero-exit-queue-required: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge reports exact queue retry flags after a zero-exit false success"
}

test_github_closed_unqueued_outcome_omits_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-closed-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2323232323232323232323232323232323232323
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/57 2323232323232323232323232323232323232323
  write_github_outcome "$case_dir" CLOSED false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-closed-unqueued: an unproved merge must fail"
  assert_grep 'state=CLOSED, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-closed-unqueued: refusal did not name the concrete observed state"
  assert_no_grep 'requires the merge queue' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received unusable queue guidance"
  assert_no_grep '-- --auto --merge' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received retry flags"
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-closed-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-closed-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge omits merge-queue retry guidance for a closed GitHub PR"
}

test_github_queued_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-queued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3030303030303030303030303030303030303030
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/53 3030303030303030303030303030303030303030
  write_github_outcome "$case_dir" OPEN false true master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/53 -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "github-verified-queued: a queued PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/53 is queued' \
    "$case_dir/stdout" "github-verified-queued: success was not reported as queued"
  assert_no_grep 'merged:' "$case_dir/stdout" \
    "github-verified-queued: the forge CLI's unverified merged report leaked through"
  assert_grep 'pr=https://github.com/example/repo/pull/53' "$case_dir/state/task-x1.meta" \
    "github-verified-queued: the queued PR was not recorded for teardown"
  pass "fm-pr-merge accepts and accurately reports a GitHub merge-queue entry"
}

test_github_queue_required_refusal_names_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/54 1313131313131313131313131313131313131313
  write_github_outcome "$case_dir" OPEN false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/54 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-queue-required: an incompatible direct merge must fail"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-queue-required: the original forge failure was not preserved"
  assert_grep 'base branch master requires the merge queue' "$case_dir/stderr" \
    "github-queue-required: refusal did not name the queue requirement"
  grep -F -- '-- --auto --merge' "$case_dir/stderr" >/dev/null \
    || fail "github-queue-required: refusal did not name the exact compatible flags"
  grep -qxF 'pr merge 54 --repo example/repo --squash --match-head-commit 1313131313131313131313131313131313131313' "$case_dir/gh-axi.log" \
    || fail "github-queue-required: the wrapper silently changed the attempted merge semantics"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-queue-required: the failed forge call did not leave the merge poll armed"
  pass "fm-pr-merge explains how to retry with the required GitHub merge queue method"
}

test_github_agreeing_queue_rules_keep_retry_guidance() {
  local case_dir rc
  case_dir=$(make_case github-agreeing-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2424242424242424242424242424242424242424
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/58 2424242424242424242424242424242424242424
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\nmerge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/58 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-agreeing-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue' "$case_dir/stderr" \
    "github-agreeing-queue-rules: refusal did not name the queue requirement"
  assert_grep '-- --auto --rebase' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules omitted exact retry flags"
  assert_no_grep 'exact retry flags are ambiguous' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules were reported as ambiguous"
  pass "fm-pr-merge aggregates agreeing merge-queue rules"
}

test_github_conflicting_queue_rules_report_ambiguity() {
  local case_dir rc
  case_dir=$(make_case github-conflicting-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2525252525252525252525252525252525252525
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/59 2525252525252525252525252525252525252525
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\nmerge_method=SQUASH\nmerge_method=SQUASH\n' \
    > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/59 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "github-conflicting-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main has conflicting merge queue methods (MERGE, SQUASH)' \
    "$case_dir/stderr" \
    "github-conflicting-queue-rules: conflicting methods were not named"
  assert_no_grep '-- --auto --merge' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep '-- --auto --squash' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep 'SQUASH, SQUASH' "$case_dir/stderr" \
    "github-conflicting-queue-rules: a repeated queue method was named twice"
  pass "fm-pr-merge reports ambiguity for conflicting merge-queue rules"
}

test_extra_merge_args_forwarded() {
  local case_dir
  case_dir=$(make_case extra-args)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/15 2222222222222222222222222222222222222222
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "extra-args: fm-pr-merge failed"

  grep -qxF 'pr merge 15 --repo example/repo --match-head-commit 2222222222222222222222222222222222222222 --squash --delete-branch' "$case_dir/gh-axi.log" \
    || fail "extra-args: extra gh-axi pr merge flags were not forwarded"
  pass "fm-pr-merge forwards extra flags to gh-axi pr merge after the -- separator"
}

test_missing_meta_refuses_before_merge() {
  local case_dir fakebin rc
  case_dir="$TMP_ROOT/missing-meta"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  add_gh_mocks "$case_dir" 3333333333333333333333333333333333333333
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" missing-x1 https://github.com/example/repo/pull/21 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "missing-meta: fm-pr-merge should refuse"
  assert_grep 'error: task metadata is unavailable' "$case_dir/stderr" \
    "missing-meta: refusal did not explain missing meta"
  [ ! -s "$case_dir/gh-axi.log" ] || fail "missing-meta: gh-axi pr merge was invoked"
  assert_absent "$case_dir/state/missing-x1.check.sh" \
    "missing-meta: fm-pr-check should not arm a poll for an unknown task"
  pass "fm-pr-merge refuses before merging when task meta is missing"
}

# This fork still addresses GitHub only: a well-formed GitLab merge request URL
# is refused explicitly, before any state is recorded, rather than sent to the
# wrong forge (docs/gitlab-merge-watch.md owns that boundary).
test_malformed_url_refuses_before_merge() {
  local case_dir rc
  case_dir=$(make_case malformed-url)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4444444444444444444444444444444444444444
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 'https://gitlab.com/example/repo/-/merge_requests/1' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 2 "$rc" "malformed-url: fm-pr-merge should refuse a non-GitHub PR URL"
  assert_grep 'error: invalid PR merge request' "$case_dir/stderr" \
    "malformed-url: refusal was not fixed and non-probing"
  assert_no_grep 'pr=https://gitlab.com/example/repo/-/merge_requests/1' "$case_dir/state/task-x1.meta" \
    "malformed-url: malformed PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "malformed-url: malformed PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "malformed-url: gh-axi pr merge was invoked for a malformed URL"
  assert_absent "$case_dir/state/.wake-queue" \
    "malformed-url: a refused GitLab URL left a landed outcome"
  pass "fm-pr-merge refuses malformed and GitLab PR URLs before calling gh-axi"
}

test_rejects_unsafe_url_segments_before_recording() {
  local case_dir rc
  case_dir=$(make_case unsafe-url-segment)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : > "$case_dir/gh-axi.log"

  set +e
  # shellcheck disable=SC2016  # Literal command substitution probes URL parsing safety.
  run_pr_merge "$case_dir" task-x1 'https://github.com/evil$(echo pwned)/repo/pull/7' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "unsafe-url-segment: fm-pr-merge should refuse unsafe owner/repo characters"
  assert_grep 'PR URL must match https://github.com/<owner>/<repo>/pull/<number>' "$case_dir/stderr" \
    "unsafe-url-segment: refusal did not explain the expected URL shape"
  # shellcheck disable=SC2016  # Literal command substitution must not reach meta.
  assert_no_grep 'pr=https://github.com/evil$(echo pwned)/repo/pull/7' "$case_dir/state/task-x1.meta" \
    "unsafe-url-segment: unsafe PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "unsafe-url-segment: unsafe PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "unsafe-url-segment: gh-axi pr merge was invoked for an unsafe URL"
  pass "fm-pr-merge refuses unsafe PR URL segments before recording state"
}

test_repo_override_args_refuse_before_recording() {
  local case_dir rc override
  for override in '--repo wrong/repo' '-R wrong/repo' '-yR'; do
    case_dir=$(make_case "repo-override-${override//[^A-Za-z]/}")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
    : > "$case_dir/gh-axi.log"

    set +e
    # shellcheck disable=SC2086  # Deliberate word-splitting of the override spelling.
    run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/5 -- $override \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "repo-override ($override): fm-pr-merge should refuse repo override flags"
    assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
      "repo-override ($override): refusal did not explain the repo override"
    assert_no_grep 'pr=https://github.com/right/repo/pull/5' "$case_dir/state/task-x1.meta" \
      "repo-override ($override): PR URL was recorded before rejecting repo override"
    assert_absent "$case_dir/state/task-x1.check.sh" \
      "repo-override ($override): repo override armed a merge poll"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "repo-override ($override): gh-axi pr merge was invoked despite repo override"
  done
  pass "fm-pr-merge refuses repo override args, including bundled short clusters, before recording state"
}

test_explicit_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case explicit-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/22 5555555555555555555555555555555555555555
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/22 -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "explicit-merge-method: fm-pr-merge failed"

  grep -qxF 'pr merge 22 --repo example/repo --match-head-commit 5555555555555555555555555555555555555555 --merge' "$case_dir/gh-axi.log" \
    || fail "explicit-merge-method: caller --merge was not forwarded without an extra default --squash"
  pass "fm-pr-merge does not add default --squash when the caller passes an explicit merge method"
}

test_method_equals_merge_method_not_overridden() {
  local case_dir
  case_dir=$(make_case method-equals-merge-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/23 7777777777777777777777777777777777777777
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/23 -- --method=merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "method-equals-merge-method: fm-pr-merge failed"

  grep -qxF 'pr merge 23 --repo example/repo --match-head-commit 7777777777777777777777777777777777777777 --method=merge' "$case_dir/gh-axi.log" \
    || fail "method-equals-merge-method: caller --method=merge was not forwarded without an extra default --squash"
  pass "fm-pr-merge respects --method=<value> as an explicit merge method"
}

test_parses_pr_url_for_gh_axi() {
  local case_dir
  case_dir=$(make_case url-parsing)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  record_reviewed_head "$case_dir" https://github.com/my-org/my-repo/pull/126 6666666666666666666666666666666666666666
  : > "$case_dir/gh-axi.log"

  run_pr_merge "$case_dir" task-x1 https://github.com/my-org/my-repo/pull/126 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "url-parsing: fm-pr-merge failed"

  grep -qxF 'pr merge 126 --repo my-org/my-repo --squash --match-head-commit 6666666666666666666666666666666666666666' "$case_dir/gh-axi.log" \
    || fail "url-parsing: gh-axi pr merge was not invoked as number + --repo + default --squash"
  pass "fm-pr-merge parses a GitHub PR URL into gh-axi number and --repo arguments"
}

# --- durable merge outcome ---------------------------------------------------
# A merge that lands must leave a record outside the merging agent's memory.
# bin/fm-merge-outcome-lib.sh owns where that record goes; these cases pin the
# behavior through the real merge entrypoint.

# make_home_case <name> [<route> [<parent-home>]]: a case dir whose home is a
# secondmate home bound to a parent, or a plain main home when no route is
# given. Echoes the case dir; the home is "$case_dir/home".
make_home_case() {
  local name=$1 route=${2:-} parent=${3:-} case_dir home
  case_dir=$(make_case "$name")
  home="$case_dir/home"
  mkdir -p "$home" "$case_dir/wt"
  if [ -n "$route" ]; then
    printf '%s\n' mate-x >"$home/.fm-secondmate-home"
    {
      printf 'schema=fm-secondmate-parent.v1\n'
      printf 'route=%s\n' "$route"
      [ "$route" != local ] || printf 'parent_home=%s\n' "$parent"
    } >"$home/.fm-secondmate-parent"
  fi
  printf '%s\n' "$case_dir"
}

parent_reply_lines() {  # <file> <url>
  # Merged outcomes are `done` lines; a remote home's PR-ready check also reports
  # a `working` custody line naming the same URL.
  { grep -F "$2" "$1" 2>/dev/null || true; } | grep -c '^done ' || true
}

test_secondmate_merge_reports_upward_once() {
  local case_dir replies url
  url=https://github.com/example/repo/pull/61
  case_dir=$(make_home_case secondmate-merge-reports remote)
  add_gh_mocks "$case_dir" 5555555555555555555555555555555555555555
  record_reviewed_head "$case_dir" "$url" 5555555555555555555555555555555555555555
  : >"$case_dir/gh-axi.log"
  replies="$case_dir/state/parent-replies.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-reports: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" "$replies" \
    "secondmate-merge-reports: the landed PR was not reported upward"
  [ "$(grep -c 'key=merged-task-x1' "$replies")" -eq 1 ] \
    || fail "secondmate-merge-reports: one merge produced more than one upward merged line"
  assert_absent "$case_dir/state/.wake-queue" \
    "secondmate-merge-reports: a secondmate home also wrote a main-home record"

  # The same merge again: the forge accepts it in this fixture, so only the
  # at-most-once contract can keep the parent from being told twice.
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout2" 2>"$case_dir/stderr2" || fail "secondmate-merge-reports: repeat merge failed"
  [ "$(parent_reply_lines "$replies" "$url")" -eq 1 ] \
    || fail "secondmate-merge-reports: a repeat merge of the same PR duplicated the upward line"
  pass "a merge a secondmate home performs itself is reported upward exactly once"
}

test_secondmate_merge_reports_on_the_local_route() {
  local case_dir parent_status url
  url=https://github.com/example/repo/pull/62
  case_dir=$(make_home_case secondmate-merge-local local "$TMP_ROOT/secondmate-merge-local/parent")
  mkdir -p "$TMP_ROOT/secondmate-merge-local/parent/state"
  add_gh_mocks "$case_dir" 6666666666666666666666666666666666666666
  record_reviewed_head "$case_dir" "$url" 6666666666666666666666666666666666666666
  : >"$case_dir/gh-axi.log"
  parent_status="$TMP_ROOT/secondmate-merge-local/parent/state/mate-x.status"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "secondmate-merge-local: merge failed"

  assert_grep "done [key=merged-task-x1]: merged task-x1 $url" "$parent_status" \
    "secondmate-merge-local: the landed PR did not reach the parent home's channel"
  [ ! -e "$case_dir/state/parent-replies.status" ] \
    || fail "secondmate-merge-local: a local-route report also wrote the remote reply channel"
  pass "a locally routed secondmate home reports the landed PR into its parent's own channel"
}

test_failed_merge_reports_nothing() {
  local case_dir rc
  case_dir=$(make_home_case failed-merge-silent remote)
  add_gh_mocks_merge_fails "$case_dir"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/63 1313131313131313131313131313131313131313
  : >"$case_dir/gh-axi.log"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "failed-merge-silent: a failed merge should propagate"
  # The PR-ready check that precedes the merge reports custody upward; only a
  # merged outcome would claim a landing.
  if grep -q 'key=merged-' "$case_dir/state/parent-replies.status" 2>/dev/null; then
    fail "failed-merge-silent: a merge that never landed was reported as landed"
  fi
  assert_absent "$case_dir/state/task-x1.pr-poll-merge-notified" \
    "failed-merge-silent: a merge that never landed was marked as reported"
  pass "a refused or failed merge reports no outcome"
}

test_unproved_merge_reports_nothing() {
  local case_dir rc
  case_dir=$(make_home_case unproved-merge-silent remote)
  add_gh_mocks "$case_dir" 5252525252525252525252525252525252525252
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/70 5252525252525252525252525252525252525252
  write_github_outcome "$case_dir" OPEN false false main
  : >"$case_dir/gh-axi.log"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "unproved-merge-silent: an unproved merge should refuse"
  if grep -q 'key=merged-' "$case_dir/state/parent-replies.status" 2>/dev/null; then
    fail "unproved-merge-silent: an unproved merge was reported upward as landed"
  fi
  assert_absent "$case_dir/state/task-x1.pr-poll-merge-notified" \
    "unproved-merge-silent: an unproved merge was marked as reported"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "unproved-merge-silent: the refused merge did not leave its poll armed"
  pass "a merge call the forge accepted but did not land reports no outcome"
}

test_main_home_merge_leaves_a_durable_wake() {
  local case_dir url
  url=https://github.com/example/repo/pull/64
  case_dir=$(make_home_case main-merge-wake)
  add_gh_mocks "$case_dir" 7777777777777777777777777777777777777777
  record_reviewed_head "$case_dir" "$url" 7777777777777777777777777777777777777777
  : >"$case_dir/gh-axi.log"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr" || fail "main-merge-wake: merge failed"

  assert_grep "$url" "$case_dir/state/.wake-queue" \
    "main-merge-wake: a merge this home performed left no durable record naming the PR"
  [ "$(grep -c -F "$url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "main-merge-wake: one merge produced more than one durable record"
  grep -F "$(printf '\tcheck\tmerged-task-x1-%s\t' "$url")" "$case_dir/state/.wake-queue" >/dev/null \
    || fail "main-merge-wake: the durable record is not a check-kind row keyed by the PR"
  if grep -q 'key=merged-' "$case_dir/state/parent-replies.status" 2>/dev/null; then
    fail "main-merge-wake: a main home wrote a parent reply channel it does not have"
  fi
  assert_present "$case_dir/state/task-x1.pr-poll-merge-notified" \
    "main-merge-wake: the canonical notification marker was not committed"
  pass "a merge a main home performs itself leaves one durable check-kind wake naming the PR"
}

test_queued_github_merge_leaves_the_poll_armed() {
  local case_dir url
  url=https://github.com/example/repo/pull/66
  case_dir=$(make_home_case queued-github-merge)
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  record_reviewed_head "$case_dir" "$url" 9999999999999999999999999999999999999999
  write_github_outcome "$case_dir" OPEN false true main
  : >"$case_dir/gh-axi.log"

  FM_TEST_GH_MERGE_STATE=open FM_TEST_HOME="$case_dir/home" \
    run_pr_merge "$case_dir" task-x1 "$url" \
      >"$case_dir/stdout" 2>"$case_dir/stderr" \
    || fail "queued-github-merge: accepted merge command failed"

  assert_absent "$case_dir/state/.wake-queue" \
    "queued-github-merge: a queued merge was reported as landed"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "queued-github-merge: the merge poll was not left armed"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "queued-github-merge: a queued merge was marked as reported"
  pass "a queued GitHub merge stays silent and leaves confirmation to the armed poll"
}

test_distinct_merged_prs_keep_distinct_wakes() {
  local case_dir first_url second_url
  first_url=https://github.com/example/repo/pull/68
  second_url=https://github.com/example/repo/pull/69
  case_dir=$(make_home_case distinct-merge-wakes)
  add_gh_mocks "$case_dir" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  record_reviewed_head "$case_dir" "$first_url" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  : >"$case_dir/gh-axi.log"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$first_url" \
    >"$case_dir/stdout-1" 2>"$case_dir/stderr-1" \
    || fail "distinct-merge-wakes: first merge failed"
  rm -f "$case_dir/state/task-x1.check.sh" \
    "$case_dir/state/task-x1.pr-poll" \
    "$case_dir/state/task-x1.pr-poll-registration"
  record_reviewed_head "$case_dir" "$second_url" bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$second_url" \
    >"$case_dir/stdout-2" 2>"$case_dir/stderr-2" \
    || fail "distinct-merge-wakes: second merge failed"

  [ "$(grep -c -F "$first_url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "distinct-merge-wakes: first merge wake was missing or duplicated"
  [ "$(grep -c -F "$second_url" "$case_dir/state/.wake-queue")" -eq 1 ] \
    || fail "distinct-merge-wakes: second merge wake was missing or duplicated"
  FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-wake-drain.sh" \
    >"$case_dir/drain.out" 2>"$case_dir/drain.err" \
    || fail "distinct-merge-wakes: wake drain failed"
  assert_grep "$first_url" "$case_dir/drain.out" \
    "distinct-merge-wakes: queue deduplication collapsed the first PR"
  assert_grep "$second_url" "$case_dir/drain.out" \
    "distinct-merge-wakes: queue deduplication collapsed the second PR"
  pass "distinct merged PRs for one task retain distinct captain-facing wakes"
}

test_uncommitted_marker_retry_is_never_silent() {
  local case_dir url count
  url=https://github.com/example/repo/pull/67
  case_dir=$(make_home_case uncommitted-wake-retry)
  add_gh_mocks "$case_dir" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  record_reviewed_head "$case_dir" "$url" aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  : >"$case_dir/gh-axi.log"
  cat >"$case_dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  *.pr-poll-merge-notified)
    if mkdir "$FM_TEST_MARKER_FAILURE.claim" 2>/dev/null; then
      exit 1
    fi
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$case_dir/fakebin/mv"
  export FM_TEST_MARKER_FAILURE="$case_dir/marker-failure"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout-1" 2>"$case_dir/stderr-1" \
    || fail "uncommitted-wake-retry: landed merge was reported as failed"
  assert_grep 'could not record the outcome' "$case_dir/stderr-1" \
    "uncommitted-wake-retry: failed marker commit was not loud"
  [ -f "$case_dir/state/task-x1.check.sh" ] \
    || fail "uncommitted-wake-retry: failed commit disarmed the retry poll"
  count=$(grep -c -F "$url" "$case_dir/state/.wake-queue")
  [ "$count" -ge 1 ] \
    || fail "uncommitted-wake-retry: failed marker commit lost the durable outcome"
  [ ! -e "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "uncommitted-wake-retry: failed marker commit was treated as complete"

  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout-2" 2>"$case_dir/stderr-2" \
    || fail "uncommitted-wake-retry: retry failed"
  unset FM_TEST_MARKER_FAILURE
  count=$(grep -c -F "$url" "$case_dir/state/.wake-queue")
  [ "$count" -ge 1 ] \
    || fail "uncommitted-wake-retry: retry left the merge silent"
  [ -f "$case_dir/state/task-x1.pr-poll-merge-notified" ] \
    || fail "uncommitted-wake-retry: retry did not commit the canonical marker"
  pass "an uncommitted marker retry preserves at least one durable outcome"
}

test_secondmate_without_parent_binding_is_loud() {
  local case_dir rc url
  url=https://github.com/example/repo/pull/65
  case_dir=$(make_home_case unbound-secondmate)
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  record_reviewed_head "$case_dir" "$url" 8888888888888888888888888888888888888888
  : >"$case_dir/gh-axi.log"
  # A secondmate identity with no parent binding: exactly the seeding gap that
  # lets a real merge land in silence.
  printf '%s\n' mate-x >"$case_dir/home/.fm-secondmate-home"

  set +e
  FM_TEST_HOME="$case_dir/home" run_pr_merge "$case_dir" task-x1 "$url" \
    >"$case_dir/stdout" 2>"$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "unbound-secondmate: the merge itself landed and must not be reported as failed"
  assert_grep 'could not report it upward' "$case_dir/stderr" \
    "unbound-secondmate: a merge that could not be reported upward said nothing about it"
  assert_absent "$case_dir/state/.wake-queue" \
    "unbound-secondmate: a secondmate home fell back to the main-home record"
  pass "a secondmate home that cannot report upward says so instead of merging in silence"
}

test_github_zero_exit_queue_required_refuses_with_exact_retry
test_github_closed_unqueued_outcome_omits_retry_flags
test_github_agreeing_queue_rules_keep_retry_guidance
test_github_conflicting_queue_rules_report_ambiguity
test_pr_metadata_is_recorded_before_the_forge_call
test_merge_failure_propagates_after_recording
test_github_open_unqueued_outcome_refuses
test_github_unreadable_outcome_keeps_pr_bookkeeping
test_github_refusal_quotes_the_forge_output
test_github_unreadable_outcome_refusal_quotes_the_forge_output
test_github_accepted_queue_flags_do_not_echo_back_the_same_command
test_github_mismatched_queue_flags_still_name_the_retry
test_github_unrecognised_queue_method_still_names_the_queue
test_github_unreadable_queue_rules_are_not_reported_as_no_queue
test_github_no_queue_rule_says_nothing_about_a_queue
test_github_fallback_view_refusal_says_the_queue_was_unobservable
test_github_auto_merge_without_queue_refuses_legibly
test_github_failed_merge_never_claims_armed_auto_merge
test_github_failed_merge_with_queue_flags_never_claims_acceptance
test_github_failed_gh_read_falls_back_to_gh_axi
test_github_failed_merge_names_an_observed_landed_state
test_github_without_gh_still_uses_gh_axi_merge
test_github_without_gh_failed_read_keeps_bookkeeping
test_github_merged_outcome_is_verified
test_github_verified_merge_requires_poll_recording
test_github_queued_outcome_is_verified
test_github_queue_required_refusal_names_retry_flags
test_extra_merge_args_forwarded
test_missing_meta_refuses_before_merge
test_malformed_url_refuses_before_merge
test_rejects_unsafe_url_segments_before_recording
test_repo_override_args_refuse_before_recording
test_explicit_merge_method_not_overridden
test_method_equals_merge_method_not_overridden
test_parses_pr_url_for_gh_axi
test_secondmate_merge_reports_upward_once
test_secondmate_merge_reports_on_the_local_route
test_failed_merge_reports_nothing
test_unproved_merge_reports_nothing
test_main_home_merge_leaves_a_durable_wake
test_queued_github_merge_leaves_the_poll_armed
test_distinct_merged_prs_keep_distinct_wakes
test_uncommitted_marker_retry_is_never_silent
test_secondmate_without_parent_binding_is_loud

# --- merge guards: accepted-blocked criteria and red checks ---------------

# Rewrite the case's ledger so AC1's latest receipt is accepted-blocked under a
# captain exception; the evidence stays complete, so PR registration accepts it.
write_accepted_blocked_evidence() {  # <case_dir>
  local case_dir=$1
  printf '%s\n' \
    '{"criterion":"AC1","type":"test","outcome":"success","summary":"fixture","result":"passed"}' \
    '{"criterion":"AC1","type":"manual","outcome":"accepted-blocked","summary":"needs live creds","result":"not run","captain_exception":"2026-10-06 captain: ship without live creds"}' \
    > "$case_dir/data/task-x1/evidence.jsonl"
}

# Put a fake `gh pr checks` in front of the case's gh mock: it prints the
# given file and exits with the given code; every other gh call reaches the
# original mock. Args: case_dir checks_file [exit_code]
add_gh_checks_answer() {
  local case_dir=$1 answer=$2 code=${3:-0}
  "$REAL_MV" "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-forge"
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr checks" ]; then
  printf '%s\n' "\$*" >> "\$FM_TEST_GH_LOG"
  cat '$answer'
  exit $code
fi
exec "\$(dirname "\$0")/gh-forge" "\$@"
SH
  chmod +x "$case_dir/fakebin/gh"
}

# The same interception for gh-axi pr checks. Args: case_dir checks_file [exit_code]
add_gh_axi_checks_answer() {
  local case_dir=$1 answer=$2 code=${3:-0}
  "$REAL_MV" "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh-axi-forge"
  cat > "$case_dir/fakebin/gh-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr checks" ]; then
  printf '%s\n' "\$*" >> "\$FM_TEST_GH_AXI_LOG"
  cat '$answer'
  exit $code
fi
exec "\$(dirname "\$0")/gh-axi-forge" "\$@"
SH
  chmod +x "$case_dir/fakebin/gh-axi"
}

OVERRIDE_LOG=data/task-x1/captain-merge-instructions.jsonl

test_accepted_blocked_task_is_refused_without_captain_instruction() {
  local case_dir rc
  case_dir=$(make_case accepted-blocked-refused)
  mkdir -p "$case_dir/wt"
  printf 'yolo=on\n' >> "$case_dir/state/task-x1.meta"
  write_accepted_blocked_evidence "$case_dir"
  add_gh_mocks "$case_dir" 8181818181818181818181818181818181818181
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/81 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "accepted-blocked-refused: an accepted-blocked task merged on standing authority"
  assert_grep 'acceptance criteria accepted as blocked: AC1 (captain exception: 2026-10-06 captain: ship without live creds)' \
    "$case_dir/stderr" "accepted-blocked-refused: refusal did not name the criterion and its exception"
  assert_grep '--captain-instruction' "$case_dir/stderr" \
    "accepted-blocked-refused: refusal did not name the override flag"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "accepted-blocked-refused: the forge merge ran anyway"
  assert_no_grep 'pr=https' "$case_dir/state/task-x1.meta" \
    "accepted-blocked-refused: a refused merge recorded PR metadata"
  assert_absent "$case_dir/$OVERRIDE_LOG" \
    "accepted-blocked-refused: a refusal wrote an override record"
  pass "fm-pr-merge refuses an accepted-blocked task even under standing yolo authority"
}

test_accepted_blocked_task_merges_under_recorded_captain_instruction() {
  local case_dir rc words
  words='Captain 2026-10-06: merge PR 82 despite AC1 being blocked'
  case_dir=$(make_case accepted-blocked-override)
  mkdir -p "$case_dir/wt"
  write_accepted_blocked_evidence "$case_dir"
  add_gh_mocks "$case_dir" 8282828282828282828282828282828282828282
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/82 8282828282828282828282828282828282828282
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/82 \
    --captain-instruction "$words" -- --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "accepted-blocked-override: the captain's instruction did not authorize the merge"
  grep -qxF 'pr merge 82 --repo example/repo --match-head-commit 8282828282828282828282828282828282828282 --merge' "$case_dir/gh-axi.log" \
    || fail "accepted-blocked-override: the merge was not forwarded unchanged after the flag"
  assert_grep 'verified: https://github.com/example/repo/pull/82 is merged' "$case_dir/stdout" \
    "accepted-blocked-override: the merge was not verified"
  jq -e --arg words "$words" \
    'select(.schema == "fm-merge-override.v1" and .task == "task-x1" and .script == "fm-pr-merge"
      and .target == "https://github.com/example/repo/pull/82" and .captain_instruction == $words
      and (.overridden | length == 1) and (.overridden[0] | test("AC1")))' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "accepted-blocked-override: the verbatim instruction was not recorded in the task's durable record"
  pass "fm-pr-merge merges an accepted-blocked task under a recorded verbatim captain instruction"
}

test_blank_captain_instruction_is_rejected() {
  local case_dir rc words n=0
  for words in '' '   ' $'two\nlines'; do
    n=$((n + 1))
    case_dir=$(make_case "blank-instruction-$n")
    mkdir -p "$case_dir/wt"
    write_accepted_blocked_evidence "$case_dir"
    add_gh_mocks "$case_dir" 8383838383838383838383838383838383838383
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/83 \
      --captain-instruction "$words" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 2 "$rc" "blank-instruction: an unusable instruction was accepted"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "blank-instruction: the forge merge ran with an unusable instruction"
    assert_absent "$case_dir/$OVERRIDE_LOG" \
      "blank-instruction: an unusable instruction was recorded"
  done
  pass "fm-pr-merge rejects a blank or multi-line captain instruction"
}

test_failing_checks_refuse_and_name_the_checks() {
  local case_dir rc
  case_dir=$(make_case red-checks-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8484848484848484848484848484848484848484
  printf '%s\n' '[{"name":"lint","bucket":"pass"},{"name":"unit tests","bucket":"fail"},{"name":"deploy","bucket":"cancel"},{"name":"docs","bucket":"skipping"}]' \
    > "$case_dir/checks.json"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.json"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "red-checks-refused: a PR with failing checks was merged"
  assert_grep 'pr checks 84 --repo example/repo --json name,bucket' "$case_dir/gh.log" \
    "red-checks-refused: the PR's checks were not read"
  assert_grep 'checks are failing: unit tests, deploy' "$case_dir/stderr" \
    "red-checks-refused: refusal did not name exactly the failing checks"
  assert_grep '--captain-instruction' "$case_dir/stderr" \
    "red-checks-refused: refusal did not name the override flag"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "red-checks-refused: the forge merge ran anyway"
  pass "fm-pr-merge refuses a PR with failing checks, naming each one"
}

test_pending_checks_refuse_and_name_the_checks() {
  local case_dir rc
  case_dir=$(make_case pending-checks-refused)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8585858585858585858585858585858585858585
  printf '%s\n' '[{"name":"lint","bucket":"pass"},{"name":"e2e","bucket":"pending"}]' \
    > "$case_dir/checks.json"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.json"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "pending-checks-refused: a PR with pending checks was merged"
  assert_grep 'checks are still pending: e2e' "$case_dir/stderr" \
    "pending-checks-refused: refusal did not name the pending check"
  assert_no_grep 'checks are failing' "$case_dir/stderr" \
    "pending-checks-refused: a pending check was reported as failing"
  assert_grep '--captain-instruction' "$case_dir/stderr" \
    "pending-checks-refused: refusal did not name the override flag"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "pending-checks-refused: the forge merge ran anyway"
  pass "fm-pr-merge refuses a PR with pending checks, naming each one"
}

test_red_checks_merge_under_recorded_captain_instruction() {
  local case_dir rc words
  words='Captain 2026-10-06: merge 86 now, the e2e failure is a known flake'
  case_dir=$(make_case red-checks-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8686868686868686868686868686868686868686
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/86 8686868686868686868686868686868686868686
  printf '%s\n' '[{"name":"e2e","bucket":"fail"}]' > "$case_dir/checks.json"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.json"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    --captain-instruction "$words" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "red-checks-override: the captain's instruction did not authorize the merge"
  grep -qxF 'pr merge 86 --repo example/repo --squash --match-head-commit 8686868686868686868686868686868686868686' "$case_dir/gh-axi.log" \
    || fail "red-checks-override: the merge did not run with its default method"
  jq -e --arg words "$words" \
    'select(.captain_instruction == $words and (.overridden == ["checks are failing: e2e"]))' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "red-checks-override: the overridden red check and verbatim words were not recorded"
  pass "fm-pr-merge merges a red PR only under a recorded verbatim captain instruction"
}

test_all_green_checks_merge_without_override() {
  local case_dir rc
  case_dir=$(make_case checks-green)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8787878787878787878787878787878787878787
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/87 8787878787878787878787878787878787878787
  printf '%s\n' '[{"name":"lint","bucket":"pass"},{"name":"docs","bucket":"skipping"}]' > "$case_dir/checks.out"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.out"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/87 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "checks-green: a PR with passing checks was refused"
  grep -qxF 'pr merge 87 --repo example/repo --squash --match-head-commit 8787878787878787878787878787878787878787' "$case_dir/gh-axi.log" \
    || fail "checks-green: the merge did not run"
  assert_no_grep 'refusing' "$case_dir/stderr" "checks-green: a guard refused a green PR"
  assert_absent "$case_dir/$OVERRIDE_LOG" "checks-green: a green merge wrote an override record"
  pass "fm-pr-merge merges an all-green PR with no override"
}

# A PR no check ever ran against must not read as verified: gh reports it as an
# error sentence, gh --json as an empty array, and gh-axi as "no CI checks
# configured". All three refuse.
test_no_checks_refuses_and_names_the_condition() {
  local case_dir rc shape ghless_path
  for shape in gh-sentence gh-empty-array gh-axi; do
    case_dir=$(make_case "no-checks-$shape")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 9090909090909090909090909090909090909090
    : > "$case_dir/gh-axi.log"
    case "$shape" in
      gh-sentence)
        printf '%s\n' "no checks reported on the 'feature' branch" > "$case_dir/checks.out"
        add_gh_checks_answer "$case_dir" "$case_dir/checks.out" 1
        ;;
      gh-empty-array)
        printf '%s\n' '[]' > "$case_dir/checks.out"
        add_gh_checks_answer "$case_dir" "$case_dir/checks.out" 0
        ;;
      gh-axi)
        printf '%s\n' 'no CI checks configured for this repository' > "$case_dir/checks.out"
        add_gh_axi_checks_answer "$case_dir" "$case_dir/checks.out" 0
        rm -f "$case_dir/fakebin/gh"
        ;;
    esac

    set +e
    if [ "$shape" = gh-axi ]; then
      ghless_path="$case_dir/ghless"
      mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
      PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    else
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
        > "$case_dir/stdout" 2> "$case_dir/stderr"
    fi
    rc=$?
    set -e

    expect_code 1 "$rc" "no-checks-$shape: a PR no check ever ran against was merged"
    assert_grep 'no checks ran on https://github.com/example/repo/pull/90' "$case_dir/stderr" \
      "no-checks-$shape: refusal did not say no check ran"
    assert_grep '--captain-instruction' "$case_dir/stderr" \
      "no-checks-$shape: refusal did not name the override flag"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "no-checks-$shape: the forge merge ran anyway"
    assert_absent "$case_dir/$OVERRIDE_LOG" \
      "no-checks-$shape: a refusal wrote an override record"
  done
  pass "fm-pr-merge refuses a PR that reports no checks, from either reader"
}

test_no_checks_merges_under_recorded_captain_instruction() {
  local case_dir rc words
  words='Captain 2026-11-01: merge 91 now, that repo has no CI wired to PRs yet'
  case_dir=$(make_case no-checks-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 9191919191919191919191919191919191919191
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/91 9191919191919191919191919191919191919191
  printf '%s\n' "no checks reported on the 'feature' branch" > "$case_dir/checks.out"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.out" 1
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/91 \
    --captain-instruction "$words" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "no-checks-override: the captain's instruction did not authorize the merge"
  grep -qxF 'pr merge 91 --repo example/repo --squash --match-head-commit 9191919191919191919191919191919191919191' "$case_dir/gh-axi.log" \
    || fail "no-checks-override: the merge did not run"
  jq -e --arg words "$words" \
    'select(.captain_instruction == $words and (.overridden | length == 1
      and (.[0] | test("no checks ran on https://github.com/example/repo/pull/91"))))' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "no-checks-override: the missing checks and verbatim words were not recorded"
  pass "fm-pr-merge merges a zero-check PR only under a recorded verbatim captain instruction"
}

test_unreadable_checks_refuse() {
  local case_dir rc
  case_dir=$(make_case unreadable-checks)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  printf 'HTTP 502\n' > "$case_dir/checks.out"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.out" 1
  add_gh_axi_checks_answer "$case_dir" "$case_dir/checks.out" 1
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/88 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "unreadable-checks: a PR whose checks could not be read was merged"
  assert_grep 'checks on https://github.com/example/repo/pull/88 could not be read' "$case_dir/stderr" \
    "unreadable-checks: refusal did not say the checks were unreadable"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "unreadable-checks: the forge merge ran anyway"
  pass "fm-pr-merge refuses when neither forge reader can show the checks"
}

test_gh_axi_checks_fallback_refuses_red_checks_without_gh() {
  local case_dir rc ghless_path
  case_dir=$(make_case red-checks-without-gh)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8989898989898989898989898989898989898989
  printf '%s\n' 'summary: "1 passed, 1 failed, 2 total"' 'checks[3]{name,conclusion}:' \
    '  lint,pass' '  "build, linux",fail' '  e2e,pending' > "$case_dir/checks.out"
  add_gh_axi_checks_answer "$case_dir" "$case_dir/checks.out"
  rm -f "$case_dir/fakebin/gh"
  ghless_path="$case_dir/ghless"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  set +e
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/89 \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "red-checks-without-gh: a red PR was merged through the gh-axi reader"
  assert_grep 'pr checks 89 --repo example/repo' "$case_dir/gh-axi.log" \
    "red-checks-without-gh: gh-axi never read the checks"
  assert_grep 'checks are failing: build, linux' "$case_dir/stderr" \
    "red-checks-without-gh: refusal did not name the failing check"
  assert_grep 'checks are still pending: e2e' "$case_dir/stderr" \
    "red-checks-without-gh: refusal did not name the pending check"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "red-checks-without-gh: the forge merge ran anyway"
  pass "fm-pr-merge reads checks through gh-axi when gh is absent"
}

test_gh_axi_checks_fallback_accepts_skipped_checks() {
  local case_dir rc reader merge_path
  for reader in absent failed; do
    case_dir=$(make_case "skipped-checks-gh-$reader")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 9090909090909090909090909090909090909090
    record_reviewed_head "$case_dir" https://github.com/example/repo/pull/90 9090909090909090909090909090909090909090
    printf '%s\n' 'checks[5]{name,conclusion}:' \
      '  lint,pass' '  docs,skip' '  build,skipping' '  deploy,skipped' '  optional,neutral' \
      > "$case_dir/checks.out"
    add_gh_axi_checks_answer "$case_dir" "$case_dir/checks.out"
    merge_path=$BASE_PATH
    if [ "$reader" = absent ]; then
      rm -f "$case_dir/fakebin/gh"
      merge_path="$case_dir/ghless"
      mirror_path_without "$merge_path" gh "$case_dir/fakebin"
    else
      printf 'HTTP 502\n' > "$case_dir/gh-checks.out"
      add_gh_checks_answer "$case_dir" "$case_dir/gh-checks.out" 1
    fi
    : > "$case_dir/gh-axi.log"

    set +e
    PATH="$merge_path" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/90 \
      --captain-instruction "merge it with the forge reader this host has" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 0 "$rc" "skipped-checks-gh-$reader: skipped checks refused a green merge"
    assert_grep 'pr checks 90 --repo example/repo' "$case_dir/gh-axi.log" \
      "skipped-checks-gh-$reader: the fallback never read checks"
    grep -qxF 'pr merge 90 --repo example/repo --squash --match-head-commit 9090909090909090909090909090909090909090' "$case_dir/gh-axi.log" \
      || fail "skipped-checks-gh-$reader: the merge did not run"
    assert_grep 'verified: https://github.com/example/repo/pull/90 is merged' "$case_dir/stdout" \
      "skipped-checks-gh-$reader: the landed merge was not verified"
    # A host without gh cannot read the review manifest, so the captain's
    # instruction covers exactly that. With gh present, nothing needed an
    # override at all.
    case "$reader" in
      absent)
        assert_grep 'review manifest' "$case_dir/$OVERRIDE_LOG" \
          "skipped-checks-gh-absent: the override record did not name the unreadable review manifest"
        assert_no_grep 'checks are' "$case_dir/$OVERRIDE_LOG" \
          "skipped-checks-gh-absent: skipped checks were recorded as a refusal reason"
        ;;
      *)
        assert_absent "$case_dir/$OVERRIDE_LOG" \
          "skipped-checks-gh-$reader: a green merge wrote an override record"
        ;;
    esac
  done
  pass "fm-pr-merge accepts skipped checks through both gh-axi fallback paths"
}

# --- merge guards: required checks and the reviewed-head pin ---------------

# A required check that never started is absent from the PR's checks, so it can
# only be found by reading what the base branch requires: classic protection
# contexts, app-bound protection checks, and ruleset rules all count. The
# refusal names every one that has not reported, and the captain's instruction
# records exactly those names.
test_unreported_required_checks_refuse_then_merge_under_instruction() {
  local case_dir rc words head=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
  local missing='required checks have not reported on https://github.com/example/repo/pull/92 at head a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1: build (linux), e2e, security-scan'
  words='Captain 2026-12-11: merge 92 without build (linux), e2e and security-scan'
  case_dir=$(make_case required-unreported)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/92 "$head"
  printf '%s\n' '[{"name":"lint","bucket":"pass"},{"name":"docs","bucket":"skipping"}]' > "$case_dir/checks.json"
  add_gh_checks_answer "$case_dir" "$case_dir/checks.json"
  printf '%s\n' '{"name":"main","protected":true,"protection":{"enabled":true,"required_status_checks":{"enforcement_level":"non_admins","contexts":["lint","build (linux)"],"checks":[{"context":"lint","app_id":null},{"context":"build (linux)","app_id":null},{"context":"e2e","app_id":15368}]}}}' \
    > "$case_dir/github-branch.json"
  printf '%s\n' '[{"type":"pull_request","parameters":{"required_approving_review_count":1}},{"type":"required_status_checks","parameters":{"strict_required_status_checks_policy":false,"required_status_checks":[{"context":"security-scan","integration_id":15368},{"context":"docs"}]}}]' \
    > "$case_dir/github-required-rules.json"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/92 \
    > "$case_dir/refuse-stdout" 2> "$case_dir/refuse-stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "required-unreported: a PR missing required checks was merged"
  assert_grep 'api repos/example/repo/branches/main' "$case_dir/gh.log" \
    "required-unreported: the base branch's protection summary was not read"
  assert_grep 'api --paginate repos/example/repo/rules/branches/main' "$case_dir/gh.log" \
    "required-unreported: the base branch's ruleset rules were not read"
  assert_grep "$missing" "$case_dir/refuse-stderr" \
    "required-unreported: the refusal did not name exactly the unreported required checks at the head"
  assert_no_grep 'could not be read' "$case_dir/refuse-stderr" \
    "required-unreported: readable required-check sources were reported as unreadable"
  assert_grep '--captain-instruction' "$case_dir/refuse-stderr" \
    "required-unreported: the refusal did not name the override flag"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "required-unreported: the forge merge ran anyway"

  set +e
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/92 \
    --captain-instruction "$words" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "required-unreported: the captain's instruction did not authorize the merge"
  grep -qxF "pr merge 92 --repo example/repo --squash --match-head-commit $head" "$case_dir/gh-axi.log" \
    || fail "required-unreported: the overridden merge did not run bound to the reviewed head"
  jq -e --arg words "$words" --arg missing "$missing" \
    'select(.captain_instruction == $words and .overridden == [$missing])' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "required-unreported: the override record did not name the unreported required checks"
  pass "fm-pr-merge refuses unreported required checks from protection and rulesets, and records them when the captain overrides"
}

# A base branch whose requirements have all reported merges as before, and so
# does a protected branch that requires nothing, which is the shape GitHub
# returns for a branch protected only by review rules.
test_required_checks_reported_or_absent_merge_without_override() {
  local case_dir rc shape head=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
  for shape in all-reported nothing-required; do
    case_dir=$(make_case "required-$shape")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" https://github.com/example/repo/pull/93 "$head"
    printf '%s\n' '[{"name":"lint","bucket":"pass"},{"name":"e2e","bucket":"skipping"}]' > "$case_dir/checks.json"
    add_gh_checks_answer "$case_dir" "$case_dir/checks.json"
    case "$shape" in
      all-reported)
        printf '%s\n' '{"name":"main","protected":true,"protection":{"enabled":true,"required_status_checks":{"enforcement_level":"everyone","contexts":["lint"],"checks":[{"context":"lint","app_id":15368}]}}}' \
          > "$case_dir/github-branch.json"
        printf '%s\n' '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"e2e"}]}}]' \
          > "$case_dir/github-required-rules.json"
        ;;
      nothing-required)
        printf '%s\n' '{"name":"main","protected":true,"protection":{"enabled":true,"required_status_checks":{"enforcement_level":"off","contexts":[],"checks":[]}}}' \
          > "$case_dir/github-branch.json"
        printf '%s\n' '[]' > "$case_dir/github-required-rules.json"
        ;;
    esac
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/93 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 0 "$rc" "required-$shape: a PR whose required checks all reported was refused"
    grep -qxF "pr merge 93 --repo example/repo --squash --match-head-commit $head" "$case_dir/gh-axi.log" \
      || fail "required-$shape: the merge did not run bound to the reviewed head"
    assert_no_grep 'refusing' "$case_dir/stderr" "required-$shape: a guard refused a satisfied PR"
    assert_absent "$case_dir/$OVERRIDE_LOG" "required-$shape: a satisfied merge wrote an override record"
  done
  pass "fm-pr-merge merges when every required check reported, or when the base requires none"
}

# Neither source of required checks may read as "nothing required" when it
# could not be read; GitHub's plan-gated rules refusal alone means no rulesets.
test_unreadable_required_check_sources_refuse() {
  local case_dir rc shape head=c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3 expected
  local branch_error rules_error
  for shape in branch-error branch-malformed rules-error rules-empty plan-gated; do
    case_dir=$(make_case "required-unreadable-$shape")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" https://github.com/example/repo/pull/94 "$head"
    printf '%s\n' '[{"name":"lint","bucket":"pass"}]' > "$case_dir/checks.json"
    add_gh_checks_answer "$case_dir" "$case_dir/checks.json"
    branch_error=
    rules_error=
    expected='the branch rules of base branch main could not be read, so a required check that has not reported cannot be ruled out'
    case "$shape" in
      branch-error)
        branch_error='gh: Resource not accessible by integration (HTTP 403)'
        expected='the branch protection of base branch main could not be read, so a required check that has not reported cannot be ruled out'
        ;;
      branch-malformed)
        printf '%s\n' '{"name":"main","protected":true}' > "$case_dir/github-branch.json"
        expected='the branch protection of base branch main could not be read, so a required check that has not reported cannot be ruled out'
        ;;
      rules-error) rules_error='gh: Not Found (HTTP 404)' ;;
      rules-empty) : > "$case_dir/github-required-rules.json" ;;
      plan-gated)
        rules_error='gh: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)'
        expected=
        ;;
    esac
    : > "$case_dir/gh-axi.log"

    set +e
    FM_TEST_GH_BRANCH_ERROR=$branch_error FM_TEST_GH_REQUIRED_RULES_ERROR=$rules_error \
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/94 \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    if [ -z "$expected" ]; then
      expect_code 0 "$rc" "required-unreadable-$shape: a plan without rulesets was read as an unreadable source"
      assert_grep 'pr merge 94' "$case_dir/gh-axi.log" \
        "required-unreadable-$shape: the merge did not run"
      continue
    fi
    expect_code 1 "$rc" "required-unreadable-$shape: an unreadable required-check source let the merge through"
    assert_grep "$expected" "$case_dir/stderr" \
      "required-unreadable-$shape: the refusal did not name the unreadable source"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "required-unreadable-$shape: the forge merge ran anyway"
  done
  pass "fm-pr-merge refuses when a required-check source cannot be read, except a plan without rulesets"
}

# A push after PR-ready replaces the commit that was reviewed and went green.
# The merge refuses naming both heads, leaves the reviewed head recorded, and
# under the captain's instruction merges bound to the head the captain accepted.
test_moved_head_refuses_then_binds_the_accepted_head() {
  local case_dir rc words reviewed=d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4 live=e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5e5
  local moved="the head of https://github.com/example/repo/pull/95 moved to $live after bin/fm-pr-check.sh recorded $reviewed as the reviewed head"
  words='Captain 2026-12-11: merge 95 at its new head, I reviewed the extra commit'
  case_dir=$(make_case moved-head)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$reviewed"
  record_reviewed_head "$case_dir" https://github.com/example/repo/pull/95 "$reviewed"
  : > "$case_dir/gh-axi.log"

  set +e
  FM_TEST_GH_LIVE_HEAD=$live run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 \
    > "$case_dir/refuse-stdout" 2> "$case_dir/refuse-stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "moved-head: a PR whose head moved after review was merged"
  assert_grep "$moved" "$case_dir/refuse-stderr" \
    "moved-head: the refusal did not name the live and reviewed heads"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "moved-head: the forge merge ran anyway"
  assert_grep "pr_head=$reviewed" "$case_dir/state/task-x1.meta" \
    "moved-head: the refused merge replaced the reviewed head"

  set +e
  FM_TEST_GH_LIVE_HEAD=$live run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/95 \
    --captain-instruction "$words" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "moved-head: the captain's instruction did not authorize the merge"
  grep -qxF "pr merge 95 --repo example/repo --squash --match-head-commit $live" "$case_dir/gh-axi.log" \
    || fail "moved-head: the overridden merge was not bound to the head the captain accepted"
  jq -e --arg words "$words" --arg moved "$moved" \
    'select(.captain_instruction == $words and (.overridden | length == 1)
      and (.overridden[0] | startswith($moved)))' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "moved-head: the override record did not name the moved head"
  pass "fm-pr-merge refuses a head that moved after review and binds an overridden merge to the accepted head"
}

test_caller_head_match_refuses_before_recording() {
  local case_dir rc spelling n=0
  for spelling in '--match-head-commit f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6' \
    '--match-head-commit=f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6f6'; do
    n=$((n + 1))
    case_dir=$(make_case "caller-head-match-$n")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a
    : > "$case_dir/gh-axi.log"

    set +e
    # shellcheck disable=SC2086  # Deliberate word-splitting of the flag spelling.
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/96 -- $spelling \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "caller-head-match ($spelling): a caller-chosen head match was accepted"
    assert_grep 'extra merge arguments must not override the head the merge is bound to' "$case_dir/stderr" \
      "caller-head-match ($spelling): the refusal did not explain the head override"
    assert_no_grep 'pr=https' "$case_dir/state/task-x1.meta" \
      "caller-head-match ($spelling): PR metadata was recorded before the refusal"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "caller-head-match ($spelling): the forge merge ran anyway"
  done
  pass "fm-pr-merge refuses a caller's own --match-head-commit in either spelling"
}

# --- merge guards: yolo-off merge approval --------------------------------

# Rewrite the fixture's yolo= line to on, off, or absent.
write_yolo_meta() {  # <case_dir> <on|off|missing>
  local case_dir=$1 state=$2 meta
  meta="$case_dir/state/task-x1.meta"
  grep -v '^yolo=' "$meta" > "$meta.tmp" || true
  [ "$state" = missing ] || printf 'yolo=%s\n' "$state" >> "$meta.tmp"
  "$REAL_MV" "$meta.tmp" "$meta"
}

# Record a captain decision on <task-id> through the real captain-hold answer
# path, so fm-pr-merge reads the same resolution record production writes.
record_task_decision() {  # <case_dir> <task-id> <answer> [release]
  local case_dir=$1 id=$2 answer=$3 mode=${4:-release}
  mkdir -p "$case_dir/config"
  [ -f "$case_dir/data/backlog.md" ] \
    || printf '## In flight\n\n## Queued\n\n## Done\n' > "$case_dir/data/backlog.md"
  (cd "$case_dir" && tasks-axi add "$id" "Fixture task $id" --kind ship --repo example >/dev/null) \
    || fail "decision fixture: could not add task $id"
  printf '%s\n' "$answer" > "$case_dir/decision-$id.txt"
  FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$id" --reason "merge approval fixture" >/dev/null \
    || fail "decision fixture: could not hold $id"
  if [ "$mode" = release ]; then
    FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
      "$ROOT/bin/fm-captain-hold.sh" answer "$id" --decision-file "$case_dir/decision-$id.txt" --release >/dev/null \
      || fail "decision fixture: could not answer $id"
  else
    FM_HOME="$case_dir" FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" FM_CONFIG_OVERRIDE="$case_dir/config" \
      "$ROOT/bin/fm-captain-hold.sh" answer "$id" --decision-file "$case_dir/decision-$id.txt" >/dev/null \
      || fail "decision fixture: could not answer $id"
  fi
}

test_yolo_off_refuses_without_named_approval() {
  local case_dir rc mode head pr url words
  for mode in off missing; do
    case "$mode" in
      off) pr=70; head=7070707070707070707070707070707070707070 ;;
      missing) pr=71; head=7171717171717171717171717171717171717171 ;;
    esac
    url="https://github.com/example/repo/pull/$pr"
    case_dir=$(make_case "yolo-off-refused-$mode")
    write_yolo_meta "$case_dir" "$mode"
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" "$url" "$head"
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "yolo-off-refused-$mode: a merge without approval was accepted"
    assert_grep 'standing merge authority is off' "$case_dir/stderr" \
      "yolo-off-refused-$mode: the refusal did not name the yolo posture"
    assert_grep '--captain-instruction' "$case_dir/stderr" \
      "yolo-off-refused-$mode: the refusal did not name the approval route"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "yolo-off-refused-$mode: the forge merge ran without approval"
    assert_absent "$case_dir/$OVERRIDE_LOG" \
      "yolo-off-refused-$mode: a refused merge wrote an approval record"
  done

  # The exact PR 1554 shape: yolo off, an instruction naming neither the PR
  # nor the task, and no approval on the task itself.
  case_dir=$(make_case pr1554-instruction-refused)
  write_yolo_meta "$case_dir" off
  mkdir -p "$case_dir/wt"
  head=1554155415541554155415541554155415541554
  url=https://github.com/example/repo/pull/1554
  add_gh_mocks "$case_dir" "$head"
  record_reviewed_head "$case_dir" "$url" "$head"
  : > "$case_dir/gh-axi.log"
  words='Discord button 2026-12-15: Fix notes, tag, deploy dev ~40 min (fix notes = land the operator-notes PR)'

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction "$words" \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "pr1554-instruction-refused: a non-naming instruction merged the PR"
  assert_grep 'standing merge authority is off' "$case_dir/stderr" \
    "pr1554-instruction-refused: the refusal did not name the yolo posture"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "pr1554-instruction-refused: the forge merge ran under a non-naming instruction"
  assert_absent "$case_dir/$OVERRIDE_LOG" \
    "pr1554-instruction-refused: a refusal wrote an approval record"
  pass "with yolo off or missing, fm-pr-merge refuses before the forge call unless approval names this PR or task"
}

test_yolo_off_ignores_decision_on_another_task_at_pr1554() {
  local case_dir rc label answer head url words
  head=1554155415541554155415541554155415541554
  url=https://github.com/example/repo/pull/1554
  words='Discord button 2026-12-15: Fix notes, tag, deploy dev ~40 min (fix notes = land the operator-notes PR)'
  while IFS='|' read -r label answer; do
    [ -n "$label" ] || continue
    case_dir=$(make_case "pr1554-cross-task-$label")
    write_yolo_meta "$case_dir" off
    record_task_decision "$case_dir" ic-0132-deploy-window "$answer" release
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" "$url" "$head"
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction "$words" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "pr1554-cross-task-$label: a decision on another task authorized the merge"
    assert_grep 'standing merge authority is off' "$case_dir/stderr" \
      "pr1554-cross-task-$label: the refusal did not name the yolo posture"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "pr1554-cross-task-$label: the forge merge ran under another task's decision"
    assert_absent "$case_dir/$OVERRIDE_LOG" \
      "pr1554-cross-task-$label: a refusal wrote an approval record"
  done <<'CASES'
multi-step|Fix notes, tag, deploy dev ~40 min
explicit-merge|Merge 1554
CASES
  pass "with yolo off, a captain decision recorded on another task never authorizes the PR 1554 merge"
}

test_yolo_off_instruction_naming_pr_or_task_merges_and_logs_approval() {
  local case_dir rc label pr head url words
  while IFS='|' read -r label pr head words; do
    [ -n "$label" ] || continue
    url="https://github.com/example/repo/pull/$pr"
    case_dir=$(make_case "yolo-off-instruction-$label")
    write_yolo_meta "$case_dir" off
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" "$url" "$head"
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction "$words" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 0 "$rc" "yolo-off-instruction-$label: a naming instruction was refused: $(cat "$case_dir/stderr")"
    grep -qF "pr merge $pr --repo example/repo" "$case_dir/gh-axi.log" \
      || fail "yolo-off-instruction-$label: the approved merge did not reach the forge"
    jq -e --arg words "$words" --argjson pr "$pr" --arg target "$url" \
      'select(.schema == "fm-merge-approval.v1" and .task == "task-x1"
        and .script == "fm-pr-merge" and .target == $target and .pr == $pr
        and .approval == "captain-instruction" and .captain_instruction == $words)' \
      "$case_dir/$OVERRIDE_LOG" >/dev/null \
      || fail "yolo-off-instruction-$label: the approval used was not logged in the merge record"
  done <<'CASES'
pr|91|9191919191919191919191919191919191919191|Captain 2026-12-15: merge PR 91 now
task|92|9292929292929292929292929292929292929292|Captain 2026-12-15: merge task-x1 now
CASES
  pass "with yolo off, an instruction naming the PR number or task id allows the merge and logs the approval"
}

# The PR 1548 incident: "Agree with recs" was on record, and the merge ran on
# "Agree with recs (PR 1548)". Words the captain never said refuse before
# anything is recorded or merged; the captain's verbatim words merge.
test_captain_instruction_must_be_the_captains_recorded_words() {
  local case_dir rc head=9393939393939393939393939393939393939393
  local url=https://github.com/example/repo/pull/93
  case_dir=$(make_case captain-words-unsaid)
  write_yolo_meta "$case_dir" off
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  record_reviewed_head "$case_dir" "$url" "$head"
  : > "$case_dir/gh-axi.log"
  fm_test_captain_said "$case_dir/data" "Agree with recs"

  set +e
  FM_TEST_UNSAID_WORDS=1 run_pr_merge "$case_dir" task-x1 "$url" \
    --captain-instruction "Agree with recs (PR 93)" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "captain-words-unsaid: words the captain never said authorized a merge"
  assert_grep "own recorded words" "$case_dir/stderr" \
    "captain-words-unsaid: the refusal did not say the words must be the captain's own"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
    "captain-words-unsaid: the forge merge ran on unsaid words"
  assert_absent "$case_dir/$OVERRIDE_LOG" "captain-words-unsaid: a refusal wrote an approval record"

  fm_test_captain_said "$case_dir/data" "Ok. Merge pr 93."
  set +e
  FM_TEST_UNSAID_WORDS=1 run_pr_merge "$case_dir" task-x1 "$url" \
    --captain-instruction "merge pr 93" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "captain-words-unsaid: the captain's verbatim words were refused: $(cat "$case_dir/stderr")"
  grep -qF "pr merge 93 --repo example/repo" "$case_dir/gh-axi.log" \
    || fail "captain-words-unsaid: the captain's own words did not reach the forge merge"
  pass "--captain-instruction merges only on the captain's recorded words, never on an expanded paraphrase"
}

test_yolo_off_instruction_with_coincidental_number_refuses() {
  local case_dir rc label pr head url words
  while IFS='|' read -r label pr head words; do
    [ -n "$label" ] || continue
    url="https://github.com/example/repo/pull/$pr"
    case_dir=$(make_case "yolo-off-coincidental-$label")
    write_yolo_meta "$case_dir" off
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" "$url" "$head"
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction "$words" \
      > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "yolo-off-coincidental-$label: a number that is not a PR reference authorized the merge"
    assert_grep 'standing merge authority is off' "$case_dir/stderr" \
      "yolo-off-coincidental-$label: the refusal did not name the yolo posture"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "yolo-off-coincidental-$label: the forge merge ran under a non-naming instruction"
    assert_absent "$case_dir/$OVERRIDE_LOG" \
      "yolo-off-coincidental-$label: a refusal wrote an approval record"
  done <<'CASES'
year|2026|2026202620262026202620262026202620262026|Captain 2026-12-15: Fix notes, tag, deploy dev
day|15|1515151515151515151515151515151515151515|Captain 2026-12-15: Fix notes, tag, deploy dev
duration|40|4040404040404040404040404040404040404040|Captain: Fix notes, tag, deploy dev ~40 min
CASES
  pass "with yolo off, a year, day, or duration equal to the PR number does not name the PR"
}

test_yolo_off_same_task_recorded_decision_merges_and_logs_approval() {
  local case_dir rc head url
  case_dir=$(make_case yolo-off-decision)
  write_yolo_meta "$case_dir" off
  record_task_decision "$case_dir" task-x1 "Merge 93" release
  mkdir -p "$case_dir/wt"
  head=9393939393939393939393939393939393939393
  url=https://github.com/example/repo/pull/93
  add_gh_mocks "$case_dir" "$head"
  record_reviewed_head "$case_dir" "$url" "$head"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "yolo-off-decision: a recorded merge decision did not authorize the merge: $(cat "$case_dir/stderr")"
  grep -qF 'pr merge 93 --repo example/repo' "$case_dir/gh-axi.log" \
    || fail "yolo-off-decision: the approved merge did not reach the forge"
  jq -e --arg target "$url" \
    'select(.schema == "fm-merge-approval.v1" and .task == "task-x1"
      and .script == "fm-pr-merge" and .target == $target and .pr == 93
      and .approval == "captain-decision" and .decision_mode == "released"
      and .captain_decision == "Merge 93")' \
    "$case_dir/$OVERRIDE_LOG" >/dev/null \
    || fail "yolo-off-decision: the recorded decision approval was not logged in the merge record"
  pass "with yolo off, a recorded merge decision on the same task allows the merge and logs the approval"
}

test_yolo_off_unrelated_or_wrong_pr_same_task_decision_refuses() {
  local case_dir rc label answer pr head url
  while IFS='|' read -r label answer pr head; do
    [ -n "$label" ] || continue
    url="https://github.com/example/repo/pull/$pr"
    case_dir=$(make_case "yolo-off-decision-$label")
    write_yolo_meta "$case_dir" off
    record_task_decision "$case_dir" task-x1 "$answer" release
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" "$head"
    record_reviewed_head "$case_dir" "$url" "$head"
    : > "$case_dir/gh-axi.log"

    set +e
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    expect_code 1 "$rc" "yolo-off-decision-$label: a decision that did not approve this merge authorized it"
    assert_grep 'standing merge authority is off' "$case_dir/stderr" \
      "yolo-off-decision-$label: the refusal did not name the yolo posture"
    assert_no_grep 'pr merge' "$case_dir/gh-axi.log" \
      "yolo-off-decision-$label: the forge merge ran under an unrelated decision"
    assert_absent "$case_dir/$OVERRIDE_LOG" \
      "yolo-off-decision-$label: a refusal wrote an approval record"
  done <<'CASES'
not-merge|Fix notes, tag, deploy dev ~40 min|94|9494949494949494949494949494949494949494
wrong-pr|Merge PR 999|95|9595959595959595959595959595959595959595
multi-step-merge-it|Fix notes, tag, deploy dev, merge it|96|9696969696969696969696969696969696969696
CASES
  pass "with yolo off, a same-task decision that neither approves the merge nor names this PR refuses"
}

# A project registry switch for the case's project (its recorded project= ends
# in /project, so the registry key is "project").
write_switch_registry() {  # <case_dir> <switch>
  mkdir -p "$1/data"
  printf -- '- project [direct-PR +%s] - fixture (added 2026-01-01)\n' "$2" > "$1/data/projects.md"
}

test_never_auto_merge_project_refuses_standing_yolo() {
  local case_dir rc head url
  case_dir=$(make_case never-auto-merge-refused)
  write_switch_registry "$case_dir" never-auto-merge
  mkdir -p "$case_dir/wt"
  head=8181818181818181818181818181818181818181
  url=https://github.com/example/repo/pull/81
  add_gh_mocks "$case_dir" "$head"
  record_reviewed_head "$case_dir" "$url" "$head"
  : > "$case_dir/gh-axi.log"
  grep -qx 'yolo=on' "$case_dir/state/task-x1.meta" || fail "never-auto-merge: the fixture must record yolo=on"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "never-auto-merge: standing yolo authority merged the PR"
  assert_grep 'standing merge authority is off' "$case_dir/stderr" "never-auto-merge: the refusal did not name the posture"
  assert_grep 'registered never-auto-merge' "$case_dir/stderr" "never-auto-merge: the refusal did not name the switch"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" "never-auto-merge: the forge merge ran on standing authority"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction 'Captain 2026-12-24: merge PR 81' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "never-auto-merge: an approval naming the PR was refused: $(cat "$case_dir/stderr")"
  grep -qF 'pr merge 81 --repo example/repo' "$case_dir/gh-axi.log" \
    || fail "never-auto-merge: the approved merge did not reach the forge"
  pass "a never-auto-merge project refuses standing yolo authority and merges only under a naming approval"
}

# Fakes for a draft PR: gh reports isDraft true until gh-axi pr ready runs, and
# gh-axi pr ready fails when FM_TEST_READY_FAILS is set. Args: case_dir head_sha
add_draft_gh_mocks() {
  local case_dir=$1 head=$2
  add_gh_mocks "$case_dir" "$head"
  mv "$case_dir/fakebin/gh" "$case_dir/fakebin/gh.base"
  mv "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh-axi.base"
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" pr view "*" --json isDraft "*)
    printf '%s\n' "\$*" >> "\$FM_TEST_GH_LOG"
    if [ -e '$case_dir/ready' ]; then echo '{"isDraft":false}'; else echo '{"isDraft":true}'; fi
    exit 0
    ;;
esac
exec '$case_dir/fakebin/gh.base' "\$@"
SH
  cat > "$case_dir/fakebin/gh-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr ready" ]; then
  printf '%s\n' "\$*" >> "\$FM_TEST_GH_AXI_LOG"
  [ -z "\${FM_TEST_READY_FAILS:-}" ] || { echo 'error: could not mark ready' >&2; exit 1; }
  : > '$case_dir/ready'
  exit 0
fi
exec '$case_dir/fakebin/gh-axi.base' "\$@"
SH
  chmod +x "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-axi"
}

test_draft_until_merge_word_marks_ready_only_after_approval() {
  local case_dir rc head url ready_line merge_line
  case_dir=$(make_case draft-until-merge-word)
  write_switch_registry "$case_dir" draft-until-merge-word
  write_yolo_meta "$case_dir" off
  mkdir -p "$case_dir/wt"
  head=8282828282828282828282828282828282828282
  url=https://github.com/example/repo/pull/82
  add_draft_gh_mocks "$case_dir" "$head"
  record_reviewed_head "$case_dir" "$url" "$head"
  : > "$case_dir/gh-axi.log"

  set +e
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "draft-until-merge-word: a merge without approval was accepted"
  assert_no_grep 'pr ready' "$case_dir/gh-axi.log" "draft-until-merge-word: a refused merge marked the draft ready"
  assert_absent "$case_dir/ready" "draft-until-merge-word: a refused merge left the PR ready"

  set +e
  FM_TEST_READY_FAILS=1 run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction 'Captain 2026-12-24: merge PR 82' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "draft-until-merge-word: a merge whose draft could not be marked ready was accepted"
  assert_grep 'could not be marked ready' "$case_dir/stderr" "draft-until-merge-word: the refusal did not name the failed ready"
  assert_no_grep 'pr merge' "$case_dir/gh-axi.log" "draft-until-merge-word: the forge merge ran on a draft"

  : > "$case_dir/gh-axi.log"
  set +e
  run_pr_merge "$case_dir" task-x1 "$url" --captain-instruction 'Captain 2026-12-24: merge PR 82' \
    > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "draft-until-merge-word: the approved merge of a draft was refused: $(cat "$case_dir/stderr")"
  ready_line=$(grep -n '^pr ready 82 --repo example/repo$' "$case_dir/gh-axi.log" | head -1 | cut -d: -f1)
  merge_line=$(grep -n '^pr merge 82 --repo example/repo' "$case_dir/gh-axi.log" | head -1 | cut -d: -f1)
  [ -n "$ready_line" ] || fail "draft-until-merge-word: the approved merge did not mark the draft ready"
  [ -n "$merge_line" ] || fail "draft-until-merge-word: the approved merge did not reach the forge"
  [ "$ready_line" -lt "$merge_line" ] || fail "draft-until-merge-word: the draft was marked ready after the merge call"
  grep -qx "pr=$url" "$case_dir/state/task-x1.meta" || fail "draft-until-merge-word: the draft PR was not recorded"
  pass "a draft-until-merge-word draft is marked ready only after the merge approval passes, then merged"
}

test_unregistered_pr_refuses_then_records_pr_and_head_under_instruction
test_unreported_required_checks_refuse_then_merge_under_instruction
test_required_checks_reported_or_absent_merge_without_override
test_unreadable_required_check_sources_refuse
test_moved_head_refuses_then_binds_the_accepted_head
test_caller_head_match_refuses_before_recording
test_accepted_blocked_task_is_refused_without_captain_instruction
test_accepted_blocked_task_merges_under_recorded_captain_instruction
test_yolo_off_refuses_without_named_approval
test_yolo_off_ignores_decision_on_another_task_at_pr1554
test_yolo_off_instruction_naming_pr_or_task_merges_and_logs_approval
test_captain_instruction_must_be_the_captains_recorded_words
test_yolo_off_instruction_with_coincidental_number_refuses
test_yolo_off_same_task_recorded_decision_merges_and_logs_approval
test_yolo_off_unrelated_or_wrong_pr_same_task_decision_refuses
test_blank_captain_instruction_is_rejected
test_failing_checks_refuse_and_name_the_checks
test_pending_checks_refuse_and_name_the_checks
test_red_checks_merge_under_recorded_captain_instruction
test_all_green_checks_merge_without_override
test_no_checks_refuses_and_names_the_condition
test_no_checks_merges_under_recorded_captain_instruction
test_unreadable_checks_refuse
test_gh_axi_checks_fallback_refuses_red_checks_without_gh
test_gh_axi_checks_fallback_accepts_skipped_checks
test_never_auto_merge_project_refuses_standing_yolo
test_draft_until_merge_word_marks_ready_only_after_approval

echo "all fm-pr-merge tests passed"
