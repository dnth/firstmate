#!/usr/bin/env bash
# Behavior tests for bin/fm-upstream-port-candidates.sh.
#
# Matrix:
#   (a) only upstream commits outside main are considered, filtered to the
#       fork-relevant areas, with an off-area commit excluded;
#   (b) already-ported commits are excluded by upstream short-SHA marker and
#       by normalized subject, without hiding a marker target;
#   (c) candidates are ranked deterministically: multi-area source+test above
#       single-area source+test above source-only above doc-only;
#   (d) --since overrides the watermark and --top truncates printed candidates
#       while keeping total;
#   (e) --record writes the upstream tip watermark, a read-only run writes
#       nothing, and the next digest sees only commits after the watermark;
#   (f) an unavailable ref fails loudly.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

SCRIPT="$ROOT/bin/fm-upstream-port-candidates.sh"
TMP_ROOT=$(fm_test_tmproot fm-upstream-port-candidates)
REPO="$TMP_ROOT/repo"

commit_on() {  # <branch> <subject> <file>...
  local branch=$1 subject=$2
  shift 2
  local f
  git -C "$REPO" checkout -q "$branch"
  for f in "$@"; do
    mkdir -p "$(dirname "$REPO/$f")"
    printf '%s\n' "$subject" >> "$REPO/$f"
    git -C "$REPO" add -- "$f"
  done
  git -C "$REPO" commit -q -m "$subject"
  git -C "$REPO" rev-parse HEAD
}

build_fixture() {
  fm_git_init_commit "$REPO"
  git -C "$REPO" branch -M main
  git -C "$REPO" remote add upstream https://github.com/example/upstream.git
  git -C "$REPO" checkout -q -b upstream-main
  U_MULTI=$(commit_on upstream-main "fix: cover herdr and agy worker paths (#7004)" \
    bin/backends/herdr.sh bin/fm-agy-state.sh tests/fm-herdr.test.sh)
  U_OMP=$(commit_on upstream-main "feat(omp): support merged turns (#7003)" \
    bin/fm-omp-capabilities.sh tests/fm-omp-primary.test.sh)
  U_WATCH=$(commit_on upstream-main "fix(watcher): keep beacon fresh (#7001)" \
    bin/fm-watch.sh)
  U_DISCORD_DOC=$(commit_on upstream-main "docs: describe Discord thread titles (#7005)" \
    docs/configuration.md)
  U_OFF=$(commit_on upstream-main "docs: tidy readme copy (#7002)" README.md)
  U_MARKER=$(commit_on upstream-main "fix: ported marker target (#7006)" bin/fm-watch.sh)
  U_SUBJECT=$(commit_on upstream-main "fix(herdr): Reuse upstream subject (#7007)" \
    bin/backends/herdr.sh)
  git -C "$REPO" update-ref refs/remotes/upstream/main "$U_SUBJECT"
  commit_on main "Port upstream ${U_MARKER:0:8} into fork" docs/port-log.md >/dev/null
  commit_on main "fix(herdr): reuse upstream subject" docs/port-log.md >/dev/null
}

test_filter_rank_and_ported_exclusion() {
  local state out
  state="$TMP_ROOT/state-filter"
  mkdir -p "$state"
  out=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "candidate script failed"
  printf '%s' "$out" | jq -e '.schema == "fm-upstream-port-candidates.v1"' >/dev/null \
    || fail "output did not name the expected schema"
  printf '%s' "$out" | jq -e '.examined == 7' >/dev/null \
    || fail "examined count did not cover all upstream commits: $(printf '%s' "$out" | jq .examined)"
  printf '%s' "$out" | jq -e '.excluded.already_ported == 2 and .excluded.off_area == 1' >/dev/null \
    || fail "excluded counts were wrong: $(printf '%s' "$out" | jq .excluded)"
  printf '%s' "$out" | jq -e '.total == 4 and (.candidates | length) == 4' >/dev/null \
    || fail "expected four candidates: $(printf '%s' "$out" | jq .candidates)"

  printf '%s' "$out" | jq -e --arg sha "$U_MULTI" '
    .candidates[0].sha == $sha and
    .candidates[0].rank == 1 and
    .candidates[0].score == 9 and
    (.candidates[0].areas | sort) == ["agy", "herdr"] and
    .candidates[0].pr == 7004 and
    .candidates[0].pr_url == "https://github.com/example/upstream/pull/7004"
  ' >/dev/null || fail "multi-area source+test commit did not rank first: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_OMP" '
    .candidates[1].sha == $sha and .candidates[1].rank == 2 and
    .candidates[1].score == 7 and .candidates[1].areas == ["omp"]
  ' >/dev/null || fail "single-area source+test commit did not rank second: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_WATCH" '
    .candidates[2].sha == $sha and .candidates[2].rank == 3 and
    .candidates[2].score == 6 and .candidates[2].areas == ["watcher"]
  ' >/dev/null || fail "source-only commit did not rank third: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_DISCORD_DOC" '
    .candidates[3].sha == $sha and .candidates[3].rank == 4 and
    .candidates[3].score == 2 and .candidates[3].areas == ["ext-bridge-discord"]
  ' >/dev/null || fail "doc-only matching commit did not rank last: $(printf '%s' "$out" | jq .candidates)"

  printf '%s' "$out" | jq -e --arg off "$U_OFF" --arg marker "$U_MARKER" --arg subject "$U_SUBJECT" '
    ([.candidates[].sha] | index($off)) == null and
    ([.candidates[].sha] | index($marker)) == null and
    ([.candidates[].sha] | index($subject)) == null
  ' >/dev/null || fail "off-area or already-ported commit leaked into candidates"

  pass "filters to fork areas, drops off-area and ported commits, and ranks deterministically"
}

test_since_and_top() {
  local state out
  state="$TMP_ROOT/state-since"
  mkdir -p "$state"
  out=$("$SCRIPT" --repo "$REPO" --state-dir "$state" --since "$U_OMP" --top 1) \
    || fail "candidate script failed with --since/--top"
  printf '%s' "$out" | jq -e --arg sha "$U_WATCH" --arg since "$U_OMP" '
    .since == $since and .total == 2 and (.candidates | length) == 1 and
    .candidates[0].sha == $sha and .candidates[0].rank == 1
  ' >/dev/null || fail "--since/--top did not limit the range and output: $(printf '%s' "$out" | jq '{since, total, candidates}')"
  pass "--since overrides the watermark and --top truncates printed candidates"
}

test_watermark_record_and_advance() {
  local state read_only recorded next added
  state="$TMP_ROOT/state-watermark"
  mkdir -p "$state"
  read_only=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "read-only run failed"
  assert_absent "$state/upstream-port-candidates.last-digest" \
    "read-only run wrote a digest watermark"
  printf '%s' "$read_only" | jq -e '.since == null' >/dev/null \
    || fail "run without a watermark reported a since commit"
  recorded=$("$SCRIPT" --repo "$REPO" --state-dir "$state" --record) || fail "recording run failed"
  assert_contains "$recorded" '"schema"' "recording run produced no JSON"
  assert_equals "$U_SUBJECT" "$(cat "$state/upstream-port-candidates.last-digest")" \
    "--record did not store the upstream tip"
  next=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "post-watermark run failed"
  printf '%s' "$next" | jq -e --arg since "$U_SUBJECT" '.since == $since and .total == 0 and (.candidates | length) == 0' >/dev/null \
    || fail "watermark did not suppress already-digested commits: $(printf '%s' "$next" | jq '{since, total}')"

  added=$(commit_on upstream-main "fix(herdr): new after digest (#7008)" bin/backends/herdr.sh)
  git -C "$REPO" update-ref refs/remotes/upstream/main "$added"
  next=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "run after new upstream commit failed"
  printf '%s' "$next" | jq -e --arg sha "$added" --arg since "$U_SUBJECT" '
    .since == $since and .total == 1 and (.candidates | length) == 1 and
    .candidates[0].sha == $sha
  ' >/dev/null || fail "digest after the watermark did not list only the new commit: $(printf '%s' "$next" | jq '{since, candidates}')"
  pass "--record advances the digest watermark and later runs see only newer commits"
}

test_unavailable_ref_fails_loudly() {
  local status err
  status=0
  err=$("$SCRIPT" --repo "$REPO" --upstream refs/heads/missing-upstream 2>&1 >/dev/null) || status=$?
  [ "$status" -ne 0 ] || fail "missing upstream ref did not fail"
  assert_contains "$err" "unavailable" "missing upstream refusal did not explain the unavailable ref"
  pass "an unavailable upstream ref fails loudly"
}

build_fixture
test_filter_rank_and_ported_exclusion
test_since_and_top
test_watermark_record_and_advance
test_unavailable_ref_fails_loudly
