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
#   (e) an unavailable ref fails loudly;
#   (f) --include-seen returns previously recorded candidates and marks them,
#       --record skips already recorded SHAs with or without --include-seen,
#       a recorded unpresented candidate (judged present) leaves later
#       digests, and an unrecorded one (judged low value) stays;
#   (g) --presence reports marker verdicts, fork file existence, and fork
#       matches for added flags, uppercase identifiers, and function names,
#       and refuses a non-upstream ref or a combination with --record.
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
    --record "$U_MULTI" --record "${U_DECOY:0:12}" --record "$U_OMP" \
    --record "$U_MULTI" >/dev/null \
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

test_include_seen_and_presence() {
  local state record out before after expected status err
  state="$TMP_ROOT/state-seen-presence"
  record="$state/upstream-port-candidates.last-digest"
  mkdir -p "$state"

  "$SCRIPT" --repo "$REPO" --state-dir "$state" \
    --record "$U_MULTI" --record "$U_DECOY" --record "$U_OMP" >/dev/null \
    || fail "seeding the digest record failed"

  git -C "$REPO" checkout -q main
  mkdir -p "$REPO/docs"
  cat > "$REPO/docs/fork-probe.md" <<'EOF'
# fork probe
--probe-refresh
FM_PROBE_TOKEN=1
probe_refresh() { :; }
function jsProbe() { :; }
def py_probe(): pass
EOF
  git -C "$REPO" add -- docs/fork-probe.md
  git -C "$REPO" commit -q -m "docs: document probe flag"

  git -C "$REPO" checkout -q upstream-main
  mkdir -p "$REPO/bin"
  cat > "$REPO/bin/fm-watch-probe.sh" <<'EOF'
#!/usr/bin/env bash
FM_PROBE_TOKEN=${FM_PROBE_TOKEN:-0}
probe_refresh() { printf "%s\n" --probe-refresh; }
EOF
  printf '%s\n' 'export function jsProbe() { return 1; }' > "$REPO/bin/fm-probe.ts"
  printf '%s\n' 'def py_probe(): pass' > "$REPO/bin/fm-probe.py"
  printf '%s\n' 'probe refresh --probe-refresh' >> "$REPO/README.md"
  git -C "$REPO" add -- bin/fm-watch-probe.sh bin/fm-probe.ts bin/fm-probe.py README.md
  git -C "$REPO" commit -q -m "feat(watcher): add probe refresh flag (#7020)"
  U_TOKEN=$(git -C "$REPO" rev-parse HEAD)
  git -C "$REPO" update-ref refs/remotes/upstream/main "$U_TOKEN"

  out=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "normal digest failed"
  printf '%s' "$out" | jq -e '
    .include_seen == false and .previously_shown == 0 and
    .excluded.already_shown == 3 and .total == 5
  ' >/dev/null || fail "normal digest did not exclude previously shown candidates: $(printf '%s' "$out" | jq '{include_seen, previously_shown, excluded, total}')"

  out=$("$SCRIPT" --repo "$REPO" --state-dir "$state" --include-seen) \
    || fail "include-seen digest failed"
  printf '%s' "$out" | jq -e --arg multi "$U_MULTI" --arg decoy "$U_DECOY" \
    --arg omp "$U_OMP" --arg token "$U_TOKEN" '
    .include_seen == true and .previously_shown == 3 and
    .excluded.already_shown == 0 and .total == 8 and
    ([.candidates[].sha] | index($multi) != null) and
    ([.candidates[].sha] | index($decoy) != null) and
    ([.candidates[].sha] | index($omp) != null) and
    ([.candidates[].sha] | index($token) != null)
  ' >/dev/null || fail "include-seen digest did not return the recorded backlog: $(printf '%s' "$out" | jq '{include_seen, previously_shown, excluded, total, shas: [.candidates[].sha]}')"

  before=$(cat "$record")
  "$SCRIPT" --repo "$REPO" --state-dir "$state" --include-seen \
    --record "$U_MULTI" --record "$U_TOKEN" >/dev/null \
    || fail "recording seen and new candidates failed"
  after=$(cat "$record")
  expected=$(printf '%s\n%s' "$before" "$U_TOKEN")
  assert_equals "$expected" "$after" "re-recording a seen candidate duplicated or dropped digest record lines"

  before=$(cat "$record")
  "$SCRIPT" --repo "$REPO" --state-dir "$state" \
    --record "$U_DECOY" --record "$U_WATCH" >/dev/null \
    || fail "recording a seen candidate beside a new one without --include-seen failed"
  expected=$(printf '%s\n%s' "$before" "$U_WATCH")
  assert_equals "$expected" "$(cat "$record")" "a plain --record of a seen SHA rejected or duplicated the record"
  out=$("$SCRIPT" --repo "$REPO" --state-dir "$state") || fail "digest after recording a present candidate failed"
  printf '%s' "$out" | jq -e --arg watch "$U_WATCH" --arg flaky "$U_FLAKY" '
    ([.candidates[].sha] | index($watch) == null) and
    ([.candidates[].sha] | index($flaky) != null)
  ' >/dev/null || fail "a recorded present candidate returned or an unrecorded low-value one vanished: $(printf '%s' "$out" | jq '[.candidates[].sha]')"

  out=$("$SCRIPT" --repo "$REPO" --presence "$U_TOKEN") || fail "presence report failed"
  printf '%s' "$out" | jq -e --arg sha "$U_TOKEN" '
    .schema == "fm-upstream-port-presence.v1" and .sha == $sha and .short == ($sha[0:8]) and
    .ported_markers.sha == false and .ported_markers.subject == false and
    ([.files[] | select(.path == "README.md" and .in_fork == true)] | length == 1) and
    ([.files[] | select(.path == "bin/fm-watch-probe.sh" and .in_fork == false)] | length == 1) and
    ([.markers[] | select(.token == "--probe-refresh") | .matches[] |
      select(. == "docs/fork-probe.md:2")] | length == 1) and
    ([.markers[] | select(.token == "FM_PROBE_TOKEN") | .matches[] |
      select(. == "docs/fork-probe.md:3")] | length == 1) and
    ([.markers[] | select(.token == "probe_refresh") | .matches[] |
      select(. == "docs/fork-probe.md:4")] | length == 1) and
    ([.markers[] | select(.token == "jsProbe") | .matches[] |
      select(. == "docs/fork-probe.md:5")] | length == 1) and
    ([.markers[] | select(.token == "py_probe") | .matches[] |
      select(. == "docs/fork-probe.md:6")] | length == 1)
  ' >/dev/null || fail "presence report missed expected evidence: $(printf '%s' "$out" | jq .)"

  out=$("$SCRIPT" --repo "$REPO" --presence "$U_MARKER_7") || fail "presence marker report failed"
  printf '%s' "$out" | jq -e --arg sha "$U_MARKER_7" '
    .sha == $sha and .ported_markers.sha == true and .ported_markers.subject == false
  ' >/dev/null || fail "presence did not report the SHA marker port: $(printf '%s' "$out" | jq .ported_markers)"

  out=$("$SCRIPT" --repo "$REPO" --presence "$U_SUBJECT") || fail "presence subject report failed"
  printf '%s' "$out" | jq -e --arg sha "$U_SUBJECT" '
    .sha == $sha and .ported_markers.sha == false and .ported_markers.subject == true
  ' >/dev/null || fail "presence did not report the subject-marker port: $(printf '%s' "$out" | jq .ported_markers)"

  status=0
  err=$("$SCRIPT" --repo "$REPO" --presence main 2>&1 >/dev/null) || status=$?
  [ "$status" -ne 0 ] || fail "presence accepted a non-upstream commit"
  assert_contains "$err" "not an upstream commit" "non-upstream presence refusal did not explain the ref"

  status=0
  err=$("$SCRIPT" --repo "$REPO" --presence "$U_TOKEN" --record "$U_TOKEN" 2>&1 >/dev/null) || status=$?
  [ "$status" -ne 0 ] || fail "presence combined with --record did not fail"
  assert_contains "$err" "cannot be combined" "--presence/--record refusal did not explain the conflict"

  pass "include-seen returns the recorded backlog, record does not duplicate SHAs, and presence reports fork evidence"
}

build_fixture
test_filter_rank_and_ported_exclusion
test_record_keeps_unpresented_candidates
test_unavailable_ref_fails_loudly
test_include_seen_and_presence
