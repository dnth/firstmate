#!/usr/bin/env bash
# tests/fm-classify-decision-key.test.sh - decision-key position tolerance in
# the open-decisions fold (bin/fm-classify-lib.sh). A "[key=<slug>]" token is
# documented between the verb and the colon (needs-decision [key=x]: note), but
# workers commonly write the colon first (needs-decision: [key=x] note); that
# stated key must be honored, never silently folded into the shared "default"
# bucket where an answer can close the wrong record (issue #2109). These tests
# drive the REAL status_open_decisions / status_open_decisions_incremental
# functions over crafted status files and assert their folded output, never the
# fold's own source text. Cross-drain cursor persistence and the incremental
# cost bound live in tests/fm-wake-drain-open-decisions-cursor.test.sh; the
# drain wiring lives in tests/fm-wake-drain-open-decisions.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=bin/fm-classify-lib.sh
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-classify-decision-key-tests)

# Fresh per-case dir so each case's incremental cursor sidecar cannot leak into
# another case.
case_dir() {  # <name>
  local d="$TMP_ROOT/$1"
  mkdir -p "$d"
  printf '%s' "$d"
}

# Assert the whole-file fold of <status-file> equals <expected>, and that the
# incremental fold agrees with it on the exact same input - the two consumption
# strategies must never diverge on what is open.
assert_fold() {  # <status-file> <expected> <label>
  local f=$1 expected=$2 label=$3 full incr
  full=$(status_open_decisions "$f")
  incr=$(status_open_decisions_incremental "$f")
  [ "$full" = "$expected" ] \
    || fail "$label: full fold mismatch: got '$full' want '$expected'"
  [ "$incr" = "$full" ] \
    || fail "$label: incremental fold diverged from the full fold: got '$incr' want '$full'"
}

test_stated_key_is_honored_in_both_positions() {
  local dir before after expected
  dir=$(case_dir positions)
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$dir/before.status"
  printf 'needs-decision: [key=api-shape] pick REST or RPC\n' > "$dir/after.status"
  expected=$(printf 'api-shape\tneeds-decision\tpick REST or RPC\n')

  assert_fold "$dir/before.status" "$expected" "documented before-colon form"
  assert_fold "$dir/after.status" "$expected" "colon-first form"

  # Equivalence is byte-for-byte: both positions yield the same key AND the
  # same note (a consumed note-head token is key metadata, not note text).
  before=$(status_open_decisions "$dir/before.status")
  after=$(status_open_decisions "$dir/after.status")
  [ "$before" = "$after" ] \
    || fail "the two key positions folded to different records: '$before' vs '$after'"
  pass "a stated [key=X] opens X whether it precedes or follows the verb colon"
}

test_bare_keyless_line_still_folds_to_default() {
  local dir
  dir=$(case_dir keyless)
  printf 'needs-decision: which color\n' > "$dir/bare.status"
  assert_fold "$dir/bare.status" "$(printf 'default\tneeds-decision\twhich color\n')" \
    "bare keyless line"

  # And a bare keyless resolution still closes it - the historical
  # one-open-decision-per-task behavior is unchanged.
  printf 'resolved: went with blue\n' >> "$dir/bare.status"
  assert_fold "$dir/bare.status" "" "bare keyless resolution"
  pass "a keyless needs-decision still opens and closes the default key"
}

test_resolution_closes_across_positions() {
  local dir
  dir=$(case_dir cross-close)
  # Opened colon-first, closed in the documented form (what fm-send's
  # --resolve-key writes): the exact failure from issue #2109.
  printf 'needs-decision: [key=seam-max-bound] pick the bound\n' > "$dir/a.status"
  printf 'resolved [key=seam-max-bound]: answered: use 4\n' >> "$dir/a.status"
  assert_fold "$dir/a.status" "" "documented resolution closing a colon-first open"

  # And the mirror: opened documented, closed colon-first.
  printf 'needs-decision [key=seam-max-bound]: pick the bound\n' > "$dir/b.status"
  printf 'resolved: [key=seam-max-bound] answered: use 4\n' >> "$dir/b.status"
  assert_fold "$dir/b.status" "" "colon-first resolution closing a documented open"
  pass "a resolution closes its decision regardless of either line's key position"
}

test_blocked_is_position_tolerant_like_needs_decision() {
  local dir expected
  dir=$(case_dir blocked)
  expected=$(printf 'creds\tblocked\twaiting on the deploy token\n')
  printf 'blocked [key=creds]: waiting on the deploy token\n' > "$dir/before.status"
  printf 'blocked: [key=creds] waiting on the deploy token\n' > "$dir/after.status"
  assert_fold "$dir/before.status" "$expected" "documented blocked form"
  assert_fold "$dir/after.status" "$expected" "colon-first blocked form"
  pass "blocked [key=X] opens X in both key positions"
}

test_two_colon_form_decisions_stay_distinct() {
  local dir expected
  dir=$(case_dir distinct)
  # The concrete hazard behind the silent collapse: two colon-form decisions on
  # one task used to share the default bucket, so answering one could close the
  # other. They must stay independently open and independently closable.
  printf 'needs-decision: [key=alpha] first question\n' > "$dir/t.status"
  printf 'needs-decision: [key=beta] second question\n' >> "$dir/t.status"
  expected=$(printf 'alpha\tneeds-decision\tfirst question\nbeta\tneeds-decision\tsecond question\n')
  assert_fold "$dir/t.status" "$expected" "two colon-form decisions"

  printf 'resolved [key=alpha]: answered: yes\n' >> "$dir/t.status"
  assert_fold "$dir/t.status" "$(printf 'beta\tneeds-decision\tsecond question\n')" \
    "closing one of two colon-form decisions"
  pass "two colon-form keyed decisions never collapse into one shared bucket"
}

test_mid_note_prose_mention_is_not_a_stated_key() {
  local dir
  dir=$(case_dir prose)
  # Only a token at the head of the note states a key; a summary merely
  # mentioning "[key=x]" deeper in must neither open nor close that key.
  printf 'needs-decision: pick a [key=red] or [key=blue] theme\n' > "$dir/t.status"
  assert_fold "$dir/t.status" \
    "$(printf 'default\tneeds-decision\tpick a [key=red] or [key=blue] theme\n')" \
    "mid-note prose mention"

  printf 'needs-decision [key=red]: which shade\n' >> "$dir/t.status"
  printf 'working: still thinking about [key=red] here\n' >> "$dir/t.status"
  assert_fold "$dir/t.status" \
    "$(printf 'default\tneeds-decision\tpick a [key=red] or [key=blue] theme\nred\tneeds-decision\twhich shade\n')" \
    "prose mention leaves the open set untouched"
  pass "a [key=x] mentioned mid-note is prose, never an opened or closed key"
}

test_malformed_stated_key_never_collapses_to_default() {
  local dir
  dir=$(case_dir malformed)
  # A stated-but-invalid slug is rejected in BOTH positions - identically,
  # and never rewritten into the shared default bucket.
  printf 'needs-decision [key=bad key]: before-colon malformed\n' > "$dir/before.status"
  printf 'needs-decision: [key=bad key] colon-first malformed\n' > "$dir/after.status"
  assert_fold "$dir/before.status" "" "malformed before-colon key"
  assert_fold "$dir/after.status" "" "malformed colon-first key"
  pass "a malformed stated key is rejected in both positions, never folded as default"
}

test_incremental_agrees_with_full_fold_across_appends() {
  local dir f expected
  dir=$(case_dir incremental)
  f="$dir/t.status"
  # assert_fold already pins incremental==full per snapshot; this case pins the
  # agreement ACROSS appends, where the incremental path folds only the new
  # bytes on top of its persisted open set while the full fold re-reads
  # everything from scratch.
  printf 'needs-decision: [key=seam-max-bound] pick the bound\n' > "$f"
  expected=$(printf 'seam-max-bound\tneeds-decision\tpick the bound\n')
  assert_fold "$f" "$expected" "colon-first open, first read"

  printf 'working: routine progress note\n' >> "$f"
  printf 'needs-decision: [key=other] a second colon-form question\n' >> "$f"
  expected=$(printf 'seam-max-bound\tneeds-decision\tpick the bound\nother\tneeds-decision\ta second colon-form question\n')
  assert_fold "$f" "$expected" "colon-first opens buried under later appends"

  printf 'resolved [key=seam-max-bound]: answered: use 4\n' >> "$f"
  printf 'resolved: [key=other] cleared on its own\n' >> "$f"
  assert_fold "$f" "" "cross-position resolutions close both"
  pass "the incremental fold matches the full fold across appends in both key positions"
}

# status_open_decisions applies _fm_decision_fold_action to an in-memory set,
# while the cursor-backed fold applies it to the text set through
# _fm_decision_fold_line. Both must agree on membership AND order (a reopened
# key moves last) across many open keys, closes, and terminal lines, which this
# fork's fold never treats as a close.
test_in_memory_fold_matches_the_text_set_fold() {
  local dir f line want got i starts
  dir=$(case_dir in-memory-fold)
  f="$dir/short.status"
  printf '%s\n' 'needs-decision [key=alpha]: first question' 'blocked [key=bravo]: waiting on creds' \
    'needs-decision [key=charlie]: third question' 'needs-decision: which color' \
    'needs-decision [key=alpha]: asked again' 'resolved [key=bravo]: creds arrived' \
    'captain-held [key=charlie]: held' 'working: progress' > "$f"
  want=$(printf 'default\tneeds-decision\twhich color\nalpha\tneeds-decision\tasked again')
  got=$(status_open_decisions "$f")
  [ "$got" = "$want" ] || fail "the whole-file fold of the short fixture: got '$got' want '$want'"
  f="$dir/t.status"
  for ((i = 0; i < 60; i++)); do
    printf 'needs-decision [key=k%s]: question %s\n' "$((i % 23))" "$i"
    printf 'blocked: [key=b%s] note-head blocker %s\n' "$((i % 7))" "$i"
    printf 'working: progress %s\n' "$i"
    [ "$((i % 5))" != 0 ] || printf 'resolved [key=k%s]: answered\n' "$((i % 23))"
    [ "$((i % 9))" != 0 ] || printf 'captain-held [key=b%s]: held\n' "$((i % 7))"
    [ "$((i % 11))" != 0 ] || printf 'needs-decision [at=17000000%02d]: keyless %s\n' "$i" "$i"
    [ "$((i % 13))" != 0 ] || printf 'needs-decision [key=pending-reply-x]: worker prose\n\n'
    [ "$i" != 30 ] || printf 'done: terminal line leaves the set alone\n'
  done > "$f"
  want=''
  while IFS= read -r line || [ -n "$line" ]; do
    want=$(_fm_decision_fold_line "$want" "$line" resolved captain-held)
  done < "$f"
  got=$(status_open_decisions "$f")
  [ -n "$want" ] || fail "reference fold unexpectedly empty"
  [ "$got" = "$want" ] || fail "in-memory fold diverged from the text-set fold: got '$got' want '$want'"
  [ "$(status_open_decisions - < "$f")" = "$want" ] || fail "the standard-input fold diverged from the file fold"

  # Every traced command in a forked child is a process the fold started.
  PS4='+ $BASH_SUBSHELL ' bash -c '. "$1/bin/fm-classify-lib.sh"; set -x; status_open_decisions "$2"' \
    _ "$ROOT" "$f" > /dev/null 2> "$dir/trace" || fail "the traced fold failed"
  grep -q '^+ 0 ' "$dir/trace" || fail "the fold left no trace to count"
  starts=$(awk '$1 ~ /^\++$/ && $2 > 0 { n++ } END { print n + 0 }' "$dir/trace")
  [ "$starts" -eq 0 ] || fail "the whole-file fold ran $starts commands in child processes"
  pass "the in-memory whole-file fold matches the text-set fold in membership and order, without child processes"
}

# A colonless transition is a legacy shape this fork's fold accepts and
# upstream's declaration guard rejects; the ported rule must not narrow it.
test_colonless_transitions_keep_their_meaning() {
  local dir
  dir=$(case_dir colonless)
  printf 'blocked\nneeds-decision [key=route]\n   \n' > "$dir/t.status"
  assert_fold "$dir/t.status" \
    "$(printf 'default\tblocked\tblocked\nroute\tneeds-decision\tneeds-decision [key=route]')" "colonless opens"
  printf 'resolved\nresolved [key=route]\n' >> "$dir/t.status"
  assert_fold "$dir/t.status" "" "colonless closes"
  pass "colonless transitions open and close as before"
}

# Under a UTF-8 locale, bash's read keeps the newline after a cut-short
# multibyte character. The fold prints one line per open decision, so the
# note must not carry that newline (the fold at f46302f2 printed none).
test_cut_short_utf8_note_folds_without_a_newline() {
  local dir got
  dir=$(case_dir cut-short-utf8)
  printf 'blocked [key=u]: \342\202\n' > "$dir/t.status"
  got=$(LC_ALL=C.UTF-8 bash -c '. "$1/bin/fm-classify-lib.sh"; status_open_decisions "$2"; printf .' \
    _ "$ROOT" "$dir/t.status") || fail "the UTF-8 fold failed"
  [ "$got" = "$(printf 'u\tblocked\t\342\202.')" ] \
    || fail "a cut-short UTF-8 note kept a trailing newline: $(printf '%s' "$got" | od -c | head -2)"
  pass "a note ending in a cut-short UTF-8 character folds without a trailing newline"
}

# Mid-file, the cut-short line swallows the blank line after it. Both
# decisions stay open (the fold at f46302f2 lost a here; that is deliberate).
test_cut_short_utf8_mid_file_keeps_both_decisions() {
  local dir got
  dir=$(case_dir cut-short-utf8-mid)
  printf 'needs-decision [key=a]: x\342\202\n\nneeds-decision [key=c]: c\n' > "$dir/t.status"
  got=$(LC_ALL=C.UTF-8 bash -c '. "$1/bin/fm-classify-lib.sh"; status_open_decisions "$2"; printf .' \
    _ "$ROOT" "$dir/t.status") || fail "the UTF-8 fold failed"
  [ "$got" = "$(printf 'a\tneeds-decision\tx\342\202\nc\tneeds-decision\tc.')" ] \
    || fail "a mid-file cut-short UTF-8 note lost a decision: $(printf '%s' "$got" | od -c | head -4)"
  pass "a mid-file cut-short UTF-8 note keeps both decisions open"
}

test_cut_short_utf8_note_folds_without_a_newline
test_cut_short_utf8_mid_file_keeps_both_decisions
test_in_memory_fold_matches_the_text_set_fold
test_colonless_transitions_keep_their_meaning
test_stated_key_is_honored_in_both_positions
test_bare_keyless_line_still_folds_to_default
test_resolution_closes_across_positions
test_blocked_is_position_tolerant_like_needs_decision
test_two_colon_form_decisions_stay_distinct
test_mid_note_prose_mention_is_not_a_stated_key
test_malformed_stated_key_never_collapses_to_default
test_incremental_agrees_with_full_fold_across_appends
