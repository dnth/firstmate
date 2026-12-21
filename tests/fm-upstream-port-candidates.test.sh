#!/usr/bin/env bash
# Behavior tests for bin/fm-upstream-port-candidates.sh.
#
# Matrix:
#   (a) only upstream commits outside main are considered, filtered to the
#       fork-relevant areas, with off-area commits excluded, including one
#       whose subject only embeds an area word inside a longer word;
#   (b) already-ported commits are excluded by an upstream SHA marker of 7, 8,
#       12, or 40 hex characters (including a `git cherry-pick -x` trailer) and
#       by normalized fork-only subject (a subject repeating inherited pre-fork
#       history stays a candidate), while a SHA prefix buried inside a longer hex
#       string does not hide its commit;
#   (c) candidates are ranked deterministically: multi-area source+test above
#       multi-area source above single-area source+test above source-only above
#       doc-only;
#   (d) --record stores only the presented candidates, a read-only run writes
#       nothing, a non-candidate record fails without writing, and the
#       fourth-ranked candidate of one digest reappears in the next beside a
#       newer upstream commit;
#   (e) an unavailable ref fails loudly.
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
  commit_on main "fix(watcher): fix flaky test" tests/fm-watch-old.test.sh >/dev/null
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
  U_OFF_EMBEDDED=$(commit_on upstream-main "docs: compile watchful notes (#7013)" README.md)
  U_MARKER=$(commit_on upstream-main "fix: ported marker target (#7006)" bin/fm-watch.sh)
  U_SUBJECT=$(commit_on upstream-main "fix(herdr): Reuse upstream subject (#7007)" \
    bin/backends/herdr.sh)
  U_MARKER_FULL=$(commit_on upstream-main "fix: cherry-picked marker target (#7009)" bin/fm-watch.sh)
  U_MARKER_7=$(commit_on upstream-main "fix: seven-char marker target (#7010)" bin/fm-watch.sh)
  U_MARKER_12=$(commit_on upstream-main "fix: twelve-char marker target (#7011)" bin/fm-watch.sh)
  U_FLAKY=$(commit_on upstream-main "fix(watcher): fix flaky test (#7014)" tests/fm-watch-flaky.test.sh)
  U_DECOY=$(commit_on upstream-main "fix: buried prefix stays a candidate (#7012)" \
    bin/fm-quota-probe.sh bin/fm-runpod-pool.sh)
  git -C "$REPO" update-ref refs/remotes/upstream/main "$U_DECOY"
  commit_on main "Port upstream ${U_MARKER:0:8} into fork" docs/port-log.md >/dev/null
  commit_on main "fix(herdr): reuse upstream subject" docs/port-log.md >/dev/null
  git -C "$REPO" commit -q --allow-empty -m "fix: adapt watcher port" \
    -m "(cherry picked from commit $U_MARKER_FULL)"
  commit_on main "Adapt upstream ${U_MARKER_7:0:7} for the fork" docs/port-log.md >/dev/null
  commit_on main "Port upstream ${U_MARKER_12:0:12}, adapted" docs/port-log.md >/dev/null
  commit_on main "Note checksum 0123abcd${U_DECOY:0:8} is unrelated" docs/port-log.md >/dev/null
}

test_filter_rank_and_ported_exclusion() {
  local state out
  state="$TMP_ROOT/state-filter"
  mkdir -p "$state"
  out=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "candidate script failed"
  printf '%s' "$out" | jq -e '.schema == "fm-upstream-port-candidates.v1"' >/dev/null \
    || fail "output did not name the expected schema"
  printf '%s' "$out" | jq -e '.examined == 13' >/dev/null \
    || fail "examined count did not cover all upstream commits: $(printf '%s' "$out" | jq .examined)"
  printf '%s' "$out" | jq -e '.excluded.already_ported == 5 and .excluded.already_shown == 0 and .excluded.off_area == 2' >/dev/null \
    || fail "excluded counts were wrong: $(printf '%s' "$out" | jq .excluded)"
  printf '%s' "$out" | jq -e '.total == 6 and (.candidates | length) == 6' >/dev/null \
    || fail "expected six candidates: $(printf '%s' "$out" | jq .candidates)"

  printf '%s' "$out" | jq -e --arg sha "$U_MULTI" '
    .candidates[0].sha == $sha and
    .candidates[0].rank == 1 and
    .candidates[0].score == 9 and
    (.candidates[0].areas | sort) == ["agy", "herdr"] and
    .candidates[0].pr == 7004 and
    .candidates[0].pr_url == "https://github.com/example/upstream/pull/7004"
  ' >/dev/null || fail "multi-area source+test commit did not rank first: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_DECOY" '
    .candidates[1].sha == $sha and .candidates[1].rank == 2 and
    .candidates[1].score == 8 and (.candidates[1].areas | sort) == ["quota-dispatch", "secondmates"]
  ' >/dev/null || fail "buried-prefix multi-area source commit did not rank second: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_OMP" '
    .candidates[2].sha == $sha and .candidates[2].rank == 3 and
    .candidates[2].score == 7 and .candidates[2].areas == ["omp"]
  ' >/dev/null || fail "single-area source+test commit did not rank third: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_WATCH" '
    .candidates[3].sha == $sha and .candidates[3].rank == 4 and
    .candidates[3].score == 6 and .candidates[3].areas == ["watcher"]
  ' >/dev/null || fail "source-only commit did not rank fourth: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_FLAKY" '
    .candidates[4].sha == $sha and .candidates[4].rank == 5 and
    .candidates[4].score == 3 and .candidates[4].areas == ["watcher"]
  ' >/dev/null || fail "test-only commit whose subject repeats inherited pre-fork history did not rank fifth: $(printf '%s' "$out" | jq .candidates)"
  printf '%s' "$out" | jq -e --arg sha "$U_DISCORD_DOC" '
    .candidates[5].sha == $sha and .candidates[5].rank == 6 and
    .candidates[5].score == 2 and .candidates[5].areas == ["ext-bridge-discord"]
  ' >/dev/null || fail "doc-only matching commit did not rank last: $(printf '%s' "$out" | jq .candidates)"

  printf '%s' "$out" | jq -e --arg off "$U_OFF" --arg embedded "$U_OFF_EMBEDDED" --arg marker "$U_MARKER" --arg subject "$U_SUBJECT" \
    --arg full "$U_MARKER_FULL" --arg seven "$U_MARKER_7" --arg twelve "$U_MARKER_12" '
    [.candidates[].sha] as $shas |
    all($off, $embedded, $marker, $subject, $full, $seven, $twelve; . as $s | ($shas | index($s)) == null)
  ' >/dev/null || fail "off-area or already-ported commit leaked into candidates: $(printf '%s' "$out" | jq '[.candidates[].subject]')"

  pass "filters to fork areas, drops off-area and 7/8/12/40-char-marker or subject-ported commits, and ranks deterministically"
}

test_record_keeps_unpresented_candidates() {
  local state record first second added status before
  state="$TMP_ROOT/state-record"
  record="$state/upstream-port-candidates.last-digest"
  mkdir -p "$state"
  first=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "read-only run failed"
  assert_absent "$record" "read-only run wrote a digest record"
  printf '%s' "$first" | jq -e --arg sha "$U_WATCH" '.candidates[3].sha == $sha' >/dev/null \
    || fail "fixture did not rank the watcher commit fourth: $(printf '%s' "$first" | jq '[.candidates[].sha]')"

  "$SCRIPT" --repo "$REPO" --state-dir "$state" \
    --record "$U_MULTI" --record "${U_DECOY:0:12}" --record "$U_OMP" >/dev/null \
    || fail "recording the presented top three failed"
  assert_equals "$(printf '%s\n' "$U_MULTI" "$U_DECOY" "$U_OMP")" "$(cat "$record")" \
    "--record did not store exactly the presented full SHAs"

  before=$(cat "$record")
  status=0
  "$SCRIPT" --repo "$REPO" --state-dir "$state" --record "$U_OFF" >/dev/null 2>&1 || status=$?
  [ "$status" -ne 0 ] || fail "recording a non-candidate commit did not fail"
  assert_equals "$before" "$(cat "$record")" "a refused record changed the digest record"

  added=$(commit_on upstream-main "fix(herdr): new after digest (#7008)" bin/backends/herdr.sh)
  git -C "$REPO" update-ref refs/remotes/upstream/main "$added"
  second=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "next-week run failed"
  printf '%s' "$second" | jq -e --arg watch "$U_WATCH" --arg flaky "$U_FLAKY" --arg doc "$U_DISCORD_DOC" --arg added "$added" '
    .excluded.already_shown == 3 and .total == 4 and
    ([.candidates[].sha] | sort) == ([$watch, $flaky, $doc, $added] | sort)
  ' >/dev/null || fail "unpresented candidates did not return beside the new commit: $(printf '%s' "$second" | jq '{excluded, candidates: [.candidates[].subject]}')"
  pass "--record stores only presented candidates and the fourth-ranked one returns in the next digest"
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
test_record_keeps_unpresented_candidates
test_unavailable_ref_fails_loudly
