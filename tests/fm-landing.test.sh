#!/usr/bin/env bash
# Behavior tests for main-owned landing records of a remote second mate's PRs
# (bin/fm-landing.sh) and the guards that keep a second mate's own id from ever
# owning a PR poll. The remote side is a fixture: a handcrafted relay delta
# through the real ingest, a fake `gh` forge, and recording stand-ins for the
# notifier and the clone refresh.
#
#   (a) a relayed `done ... PR <url>` files one landing record and arms its poll
#       under a main-owned id, idempotently, and never under the mate's own id
#   (b) a merge wakes main through the real watcher; the reconcile then
#       refreshes the clone, tells the mate once, and retires the record
#   (c) a PR closed without merging is settled the same way, without a refresh
#   (d) a mate that cannot be told keeps the record; the next sweep retries
#   (e) a non-reconcile check only reports
#   (f) first-time terminal reports settle once; repeated reports, non-PR
#       lines, and unregistered mates file nothing
#   (h) custody crosses the relay: the mate's own PR-ready gate reports it, main's
#       landing record keeps it after the worker is released, and the merge
#       through fm-pr-merge on the landing id keeps its guards - complete
#       evidence merges, an accepted-blocked criterion or missing custody refuses
#       standing authority, and the captain's instruction overrides with a record
#   (g) fm-pr-check refuses a second mate's id and arms nothing; the arming
#       library refuses it too; a landing id re-arms through fm-pr-check
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"
fm_git_identity fmtest fmtest@example.invalid

LANDING="$ROOT/bin/fm-landing.sh"
RELAY="$ROOT/bin/fm-procevent-remote-reply.sh"
PROJECT="$ROOT/bin/fm-todo-project.sh"
PR_CHECK="$ROOT/bin/fm-pr-check.sh"
POLL="$ROOT/bin/fm-pr-poll.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-landing)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
URL7=https://github.com/acme/alpha/pull/7
URL8=https://github.com/acme/alpha/pull/8
URL9=https://github.com/acme/alpha/pull/9

sha256_file() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# A parent home with one registered remote second mate (ios), one project clone
# whose origin is acme/alpha, and fakes for the forge, notifier, and clone sync.
make_home() {  # <name> -> echoes home dir
  local name=$1 home fakebin
  home="$TMP_ROOT/$name"
  fakebin="$home/fakebin"
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/forge" "$fakebin" "$home/projects"
  printf 'manual\n' > "$home/config/backlog-backend"
  printf -- '- ios - iOS delivery (host: remote-mac; root: %s; home: %s/remote; scope: iOS work; projects: alpha; added 2026-08-02)\n' \
    "$ROOT" "$home" > "$home/data/secondmates.md"
  git init -q "$home/projects/alpha"
  git -C "$home/projects/alpha" remote add origin https://github.com/acme/alpha.git
  # gh answers the one read the poll and the sweep make: the forge state of a
  # PR, from forge/<number> (OPEN when absent).
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
# fm-pr-merge.sh's pre-merge reads see the head the mate's custody reports.
"$FM_TEST_FAKE_GH_PREFLIGHT" 0123456789abcdef0123456789abcdef01234567 "$@"; rc=$?
[ "$rc" -eq 99 ] || exit "$rc"
case "${1:-} ${2:-}" in
  "pr view") number=${3##*/} ;;
  "pr checks") echo '[]'; exit 0 ;;
  "api graphql")
    # bin/fm-review-manifest.sh's review read shares this handler; the review
    # query carries reviewThreads and takes the shared fixture answer.
    case " $* " in
      *reviewThreads*)
        # The manifest check needs the delivery mode and head the landing record
        # carries, because mode=no-mistakes requires an intact Pipeline section.
        number= head= mode=direct-PR
        for arg in "$@"; do
          case "$arg" in number=*) number=${arg#number=} ;; esac
        done
        for meta in "${FM_HOME:-/nonexistent}"/state/*.meta; do
          [ -e "$meta" ] || continue
          grep -qx "pr=.*/pull/$number" "$meta" || continue
          grep -qx 'custody_mode=no-mistakes' "$meta" && mode=no-mistakes
          head=$(grep '^pr_head=' "$meta" | tail -1 | cut -d= -f2-)
        done
        exec "$FM_TEST_FAKE_GH_REVIEW" "$head" "$mode"
        ;;
    esac
    f="$FM_TEST_FORGE/merged-by-main"
    if [ -f "$f" ]; then
      printf 'state=MERGED\nmerged=true\nqueued=false\nbase=main\n'
    else
      printf 'state=OPEN\nmerged=false\nqueued=false\nbase=main\n'
    fi
    exit 0
    ;;
  *) exit 2 ;;
esac
f="$FM_TEST_FORGE/$number"
if [ -f "$f" ]; then cat "$f"; else echo OPEN; fi
SH
  # The merge itself: gh-axi records the call and flips the forge to merged.
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_FORGE/gh-axi.log"
if [ "${1:-} ${2:-}" = "pr merge" ]; then
  echo MERGED > "$FM_TEST_FORGE/${3}"
  : > "$FM_TEST_FORGE/merged-by-main"
fi
exit 0
SH
  cat > "$fakebin/send" <<'SH'
#!/usr/bin/env bash
[ "${FM_SEND_RECONCILE_AUTH:-}" = 1 ] && [ "$2" = --reconcile-delivery ] || exit 2
printf '%s\t%s\n' "$1" "$4" >> "$FM_TEST_SEND_LOG"
printf '%s\n' "$3" >> "$FM_TEST_SEND_LOG.ids"
if [ -f "$FM_TEST_SEND_FAIL" ]; then
  cat "$FM_TEST_SEND_FAIL" >&2
  exit "$(cat "$FM_TEST_SEND_FAIL.rc" 2>/dev/null || echo 1)"
fi
SH
  cat > "$fakebin/sync" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_TEST_SYNC_LOG"
if [ -f "$FM_TEST_SYNC_LOG.result" ]; then cat "$FM_TEST_SYNC_LOG.result"; fi
if [ -f "$FM_TEST_SYNC_LOG.rc" ]; then exit "$(cat "$FM_TEST_SYNC_LOG.rc")"; fi
SH
  chmod +x "$fakebin/gh" "$fakebin/gh-axi" "$fakebin/send" "$fakebin/sync"
  : > "$home/send.log"
  : > "$home/sync.log"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$home"
}

home_env() {  # <home> <command...>
  local home=$1
  shift
  env FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_TEST_FORGE="$home/forge" FM_TEST_SEND_LOG="$home/send.log" FM_TEST_SEND_FAIL="$home/send.fail" \
    FM_TEST_SYNC_LOG="$home/sync.log" \
    FM_LANDING_SEND_BIN="$home/fakebin/send" FM_LANDING_FLEET_SYNC_BIN="$home/fakebin/sync" \
    PATH="$home/fakebin:$BASE_PATH" "$@"
}

write_remote_delta() {  # <result-path> <status-line>
  local result=$1 line=$2 payload empty bytes hash empty_hash
  payload="$result.payload"
  empty="$result.empty"
  printf '%s\n' "$line" > "$payload"
  : > "$empty"
  bytes=$(LC_ALL=C wc -c < "$payload" | tr -d '[:space:]')
  hash=$(sha256_file "$payload")
  empty_hash=$(sha256_file "$empty")
  {
    printf 'schema=fm-remote-delta.v1\nstatus=delta\npath=state/parent-replies.status\n'
    printf 'from_offset=0\nto_offset=%s\nfrom_prefix_sha256=%s\nto_prefix_sha256=%s\n' "$bytes" "$empty_hash" "$hash"
    printf 'payload_sha256=%s\npayload_bytes=%s\nreason=fixture\n\n' "$hash" "$bytes"
    cat "$payload"
  } > "$result"
  rm -f "$payload" "$empty"
}

relay_line() {  # <home> <status-line>
  local home=$1 result="$1/delta.result"
  rm -f "$home/state/remote-replies/ios.cursor" "$home/state/remote-replies/ios.cursor.hash"
  write_remote_delta "$result" "$2"
  home_env "$home" "$RELAY" ingest ios "$result" >/dev/null
}

landing_ids() {  # <home>
  local meta
  for meta in "$1"/state/land-*.meta; do
    [ -e "$meta" ] || continue
    basename "$meta" .meta
  done
}

assert_one_landing() {  # <home> <url> -> echoes the id
  local home=$1 url=$2 ids
  ids=$(landing_ids "$home")
  [ "$(printf '%s\n' "$ids" | grep -c .)" -eq 1 ] || fail "expected one landing record, found: ${ids:-none}"
  grep -qx 'kind=landing' "$home/state/$ids.meta" || fail "landing record has the wrong kind"
  grep -qx 'secondmate=ios' "$home/state/$ids.meta" || fail "landing record does not name the second mate"
  grep -qxF "pr=$url" "$home/state/$ids.meta" || fail "landing record does not name the PR"
  printf '%s\n' "$ids"
}

assert_no_mate_poll() {  # <home>
  local f
  for f in "$1"/state/ios.check.sh "$1"/state/ios.pr-poll*; do
    [ ! -e "$f" ] && [ ! -L "$f" ] || fail "a poll artifact exists under the second mate's own id: $f"
  done
}

run_watcher_bounded() {  # <home>
  local home=$1
  perl -e 'my $pid=fork; die unless defined $pid; if (!$pid) { exec @ARGV } local $SIG{ALRM}=sub { kill "TERM", $pid; waitpid $pid, 0; exit 124 }; alarm 10; waitpid $pid, 0; alarm 0; exit($? >> 8)' \
    env -u FM_TASK_ID FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_CHECK_INTERVAL=0 FM_CHECK_TIMEOUT=2 \
      FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
      FM_WATCH_RESURFACE_MAX_ANNOUNCEMENTS=999999 FM_WATCH_RESURFACE_MAX_SECS=999999 \
      FM_TEST_FORGE="$home/forge" PATH="$home/fakebin:$BASE_PATH" "$WATCH"
}

test_relayed_pr_ready_files_a_main_owned_landing_and_a_merge_settles_it() {
  local home id out rc
  home=$(make_home relay-merge)
  # The mate's keyed PR-ready report crosses the real relay ingest.
  relay_line "$home" "done [key=pr-ready]: validated - PR $URL7 checks green"
  grep -qxF "done [key=pr-ready]: validated - PR $URL7 checks green" "$home/state/ios.status" \
    || fail "the relay did not append the mate's report"
  id=$(assert_one_landing "$home" "$URL7")
  fm_pr_poll_artifacts_valid "$home/state" "$id" "$POLL" || fail "the landing record has no valid merge poll"
  assert_no_mate_poll "$home"

  # Replaying the same report (the mate repeats itself) files nothing new.
  relay_line "$home" "done [key=pr-ready]: validated - PR $URL7 checks green"
  assert_one_landing "$home" "$URL7" >/dev/null
  home_env "$home" "$LANDING" register ios "$URL7" | grep -qx "landing: $id" \
    || fail "register was not idempotent on the same PR"

  # The mate has been put to sleep and is gone; the forge merges the PR.
  printf 'MERGED\n' > "$home/forge/7"
  set +e
  out=$(run_watcher_bounded "$home" 2> "$home/watch.err")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "the watcher did not report the merge: $(cat "$home/watch.err")"
  case "$out" in *"$id"*merged*) ;; *) fail "the watcher wake did not name the landing merge: $out" ;; esac
  grep -qF "merge landed: $id $URL7" "$home/state/.wake-queue" || fail "the merge left no durable wake for main"

  # Main's reconcile finishes the landing: refresh the clone, tell the mate, retire.
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  case "$out" in *"landing-merged: $id"*) ;; *) fail "reconcile did not settle the merged landing: $out" ;; esac
  [ "$(cat "$home/sync.log")" = alpha ] || fail "the project clone was not refreshed: $(cat "$home/sync.log")"
  [ "$(wc -l < "$home/send.log" | tr -d ' ')" -eq 1 ] || fail "the second mate was not told exactly once"
  grep -q "^ios	.*$URL7.*merged" "$home/send.log" || fail "the mate's notice does not name the merged PR"
  [ -z "$(landing_ids "$home")" ] || fail "the settled landing record survived"
  for f in "$home/state/$id".*; do
    [ ! -e "$f" ] || fail "settled landing left $f"
  done
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  case "$out" in *"DRIFT landing"*) fail "a settled landing reported again: $out" ;; esac
  [ "$(wc -l < "$home/send.log" | tr -d ' ')" -eq 1 ] || fail "the second mate was told twice"
  pass "AC1: a relayed PR-ready report is tracked by main, and a merge wakes main, refreshes its clone, and tells the mate"
}

test_main_merges_through_the_landing_record_and_settles_it() {
  local home id out
  home=$(make_home main-merge)
  relay_line "$home" "done [key=pr-ready]: PR $URL7 checks green"
  report_custody_through_the_relay "$home" "$(make_mate_home "$home" no)"
  id=$(assert_one_landing "$home" "$URL7")
  # The mate's worker is gone, so only main's record can carry the merge.
  fm_test_captain_said "$home/data" "captain: merge PR 7 despite unavailable local Pipeline evidence"
  out=$(home_env "$home" "$ROOT/bin/fm-pr-merge.sh" "$id" "$URL7" \
    --captain-instruction "captain: merge PR 7 despite unavailable local Pipeline evidence" -- --squash 2>&1) \
    || fail "fm-pr-merge refused the explicitly authorized landing: $out"
  grep -qxF 'pr merge 7 --repo acme/alpha --match-head-commit 0123456789abcdef0123456789abcdef01234567 --squash' "$home/forge/gh-axi.log" \
    || fail "the merge did not go through the guarded gh-axi call"
  grep -qF "merge landed: $id $URL7" "$home/state/.wake-queue" || fail "the main merge left no durable outcome"
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  case "$out" in *"landing-merged: $id"*) ;; *) fail "reconcile did not settle after the main merge: $out" ;; esac
  [ -z "$(landing_ids "$home")" ] || fail "the landing record survived the main merge"
  pass "main merges a second mate's PR through its landing record under explicit instruction, then settles it"
}

test_a_pr_closed_without_merging_settles_without_a_refresh() {
  local home id out
  home=$(make_home closed)
  relay_line "$home" "done: PR $URL8"
  id=$(assert_one_landing "$home" "$URL8")
  printf 'CLOSED\n' > "$home/forge/8"
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  case "$out" in *"landing-closed: $id"*) ;; *) fail "reconcile did not settle the closed landing: $out" ;; esac
  [ ! -s "$home/sync.log" ] || fail "a closed PR refreshed the clone"
  grep -q "^ios	.*$URL8.*closed without merging" "$home/send.log" || fail "the mate was not told the PR closed"
  [ -z "$(landing_ids "$home")" ] || fail "the closed landing record survived"
  pass "AC1: a PR closed without merging is settled and the mate is told"
}

test_an_untold_mate_keeps_the_record_until_it_can_be_told() {
  local home id out
  home=$(make_home untold)
  relay_line "$home" "done: PR $URL7"
  id=$(assert_one_landing "$home" "$URL7")
  printf 'MERGED\n' > "$home/forge/7"
  : > "$home/send.fail"
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  case "$out" in *"landing-notify-failed: $id"*) ;; *) fail "an untold mate was not reported: $out" ;; esac
  assert_one_landing "$home" "$URL7" >/dev/null
  rm -f "$home/send.fail"
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  case "$out" in *"landing-merged: $id"*) ;; *) fail "the retry did not settle: $out" ;; esac
  [ -z "$(landing_ids "$home")" ] || fail "the landing record survived the retry"
  pass "a mate that cannot be told keeps the landing record for retry"
}

test_a_plain_check_reports_without_settling() {
  local home id out
  home=$(make_home report-only)
  relay_line "$home" "done: PR $URL7"
  id=$(assert_one_landing "$home" "$URL7")
  printf 'MERGED\n' > "$home/forge/7"
  out=$(home_env "$home" "$PROJECT" --check)
  case "$out" in *"landing-merged: $id"*"requires verified mutation authority"*) ;; *) fail "a plain check did not report the landing: $out" ;; esac
  assert_one_landing "$home" "$URL7" >/dev/null
  [ ! -s "$home/send.log" ] && [ ! -s "$home/sync.log" ] || fail "a plain check mutated state"
  pass "a check without reconcile authority reports a landed PR and changes nothing"
}

test_nothing_is_filed_for_other_lines_or_unregistered_mates() {
  local home
  home=$(make_home refusals)
  relay_line "$home" "working: PR $URL7 is being validated"
  relay_line "$home" "done [key=merged-x]: merged x $URL7"
  relay_line "$home" "done: no pull request here"
  [ -z "$(landing_ids "$home")" ] || fail "a line that is not a PR-ready report was filed"
  if home_env "$home" "$LANDING" register nobody "$URL7" >/dev/null 2>&1; then
    fail "an unregistered second mate got a landing record"
  fi
  if home_env "$home" "$LANDING" register ios "https://example.com/not/a/pr" >/dev/null 2>&1; then
    fail "a non-PR URL got a landing record"
  fi
  [ -z "$(landing_ids "$home")" ] || fail "a refused registration left a record"
  pass "non-report lines, unregistered mates, and non-PR URLs file nothing"
}

test_a_second_mate_id_never_owns_a_pr_poll_and_a_landing_id_rearms() {
  local home id rc out
  home=$(make_home mate-id)
  fm_write_meta "$home/state/ios.meta" "kind=secondmate" "home=$home/remote" "remote_host=remote-mac"
  set +e
  out=$(home_env "$home" "$PR_CHECK" ios "$URL7" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "fm-pr-check accepted a second mate's id"
  case "$out" in *"ios is a second mate"*"landing"*) ;; *) fail "fm-pr-check gave no clear refusal: $out" ;; esac
  assert_no_mate_poll "$home"
  # The arming library refuses the same id for any caller.
  if ( . "$ROOT/bin/fm-pr-lib.sh"
       fm_pr_url_parse "$URL7" \
         && fm_pr_poll_prepare "$home/state" ios github "$URL7" github.com acme/alpha 7 "$POLL" ); then
    fail "fm-pr-lib armed a poll for a second mate's id"
  fi
  assert_no_mate_poll "$home"
  # A status line naming a PR under the mate's id arms nothing either.
  printf 'done: PR %s checks green\n' "$URL7" > "$home/state/ios.status"
  out=$(home_env "$home" "$PROJECT" --check --reconcile)
  assert_no_mate_poll "$home"

  # A landing record re-arms through fm-pr-check, so fm-pr-merge works on it.
  relay_line "$home" "done: PR $URL7"
  id=$(assert_one_landing "$home" "$URL7")
  rm -f "$home/state/$id.check.sh" "$home/state/$id.pr-poll" "$home/state/$id.pr-poll-registration"
  out=$(home_env "$home" "$PR_CHECK" "$id" "$URL7")
  [ "$out" = "armed: state/$id.check.sh" ] || fail "fm-pr-check did not re-arm the landing record: $out"
  fm_pr_poll_artifacts_valid "$home/state" "$id" "$POLL" || fail "the re-armed landing poll is invalid"
  assert_no_mate_poll "$home"
  pass "AC3: fm-pr-check refuses a second mate's id, nothing arms a poll under it, and a landing id re-arms"
}


HEAD40=0123456789abcdef0123456789abcdef01234567

# A remote second mate's home holding one validated worker for URL7: the worker's
# task record, brief, and evidence ledger, plus the seeded identity and remote
# parent binding that make its PR-ready gate report upward.
make_mate_home() {  # <home> <blocked: yes|no> -> echoes the mate home
  local home=$1 mate="$1/mate" ledger
  mkdir -p "$mate/state" "$mate/data/worker-1"
  printf 'ios\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$mate/.fm-secondmate-parent"
  fm_write_meta "$mate/state/worker-1.meta" "kind=ship" "mode=no-mistakes" "yolo=0" \
    "pr=$URL7" "pr_head=$HEAD40" "nm_run_id=run-1"
  printf '# Task\nFixture.\n\n# Acceptance criteria\n- AC1: First.\n- AC2: Second.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n' \
    > "$mate/data/worker-1/brief.md"
  ledger="$mate/data/worker-1/evidence.jsonl"
  printf '%s\n' '{"criterion":"AC1","type":"test","outcome":"success","summary":"ok","result":"pass"}' > "$ledger"
  if [ "$2" = yes ]; then
    printf '%s\n' '{"criterion":"AC2","type":"test","outcome":"accepted-blocked","summary":"no env","result":"blocked","captain_exception":"2026-10-07 captain: ship without AC2"}' >> "$ledger"
  else
    printf '%s\n' '{"criterion":"AC2","type":"test","outcome":"success","summary":"ok","result":"pass"}' >> "$ledger"
  fi
  : > "$mate/data/worker-1/.evidence.lock"
  printf '%s\n' "$mate"
}

# The mate's PR-ready gate reports custody; the line crosses the main relay.
report_custody_through_the_relay() {  # <main-home> <mate-home>
  local home=$1 mate=$2 line
  FM_HOME="$mate" FM_ROOT_OVERRIDE="$ROOT" "$LANDING" report worker-1 >/dev/null \
    || fail "the mate's PR-ready gate could not report custody"
  line=$(grep -F ' custody task=worker-1 ' "$mate/state/parent-replies.status" | tail -1)
  [ -n "$line" ] || fail "the mate reported no custody line"
  relay_line "$home" "$line"
}

merge_through_the_guards() {  # <home> <id> [extra fm-pr-merge args]
  local home=$1 id=$2
  shift 2
  : > "$home/forge/gh-axi.log"
  home_env "$home" "$ROOT/bin/fm-pr-merge.sh" "$id" "$URL7" "$@" 2>&1
}

test_custody_survives_the_workers_release_and_the_guards_hold_at_merge() {
  local home mate id out meta want
  # Complete evidence, nothing accepted-blocked: the owner merges after release.
  home=$(make_home custody-clean)
  mate=$(make_mate_home "$home" no)
  report_custody_through_the_relay "$home" "$mate"
  rm -f "$mate/state/worker-1.meta"   # the mate releases its worker
  id=$(assert_one_landing "$home" "$URL7")
  meta="$home/state/$id.meta"
  for want in "pr_head=$HEAD40" nm_run_id=run-1 custody_task=worker-1 custody_mode=no-mistakes \
    custody_evidence=complete custody_blocked=none; do
    grep -qx "$want" "$meta" || fail "the landing record lost the mate's custody ($want): $(cat "$meta")"
  done
  fm_pr_poll_artifacts_valid "$home/state" "$id" "$POLL" || fail "recording custody broke the landing poll"
  if out=$(merge_through_the_guards "$home" "$id" -- --squash); then
    fail "the owner merged remote custody without a registered Pipeline digest"
  fi
  assert_contains "$out" 'Pipeline digest is missing' 'remote custody did not require the ready digest'
  [ ! -s "$home/forge/gh-axi.log" ] || fail "missing Pipeline digest reached the forge"
  fm_test_captain_said "$home/data" "captain: merge PR 7 despite unavailable local Pipeline record"
  out=$(merge_through_the_guards "$home" "$id" --captain-instruction "captain: merge PR 7 despite unavailable local Pipeline record" -- --squash) \
    || fail "explicit override could not merge after release: $out"
  grep -qxF 'pr merge 7 --repo acme/alpha --match-head-commit 0123456789abcdef0123456789abcdef01234567 --squash' "$home/forge/gh-axi.log" || fail "the guarded merge never reached the forge"
  # The report is idempotent, and a report that repeats changes nothing.
  FM_HOME="$mate" FM_ROOT_OVERRIDE="$ROOT" "$LANDING" report worker-1 >/dev/null
  [ "$(grep -cF ' custody task=worker-1 ' "$mate/state/parent-replies.status")" -eq 1 ] \
    || fail "a repeated PR-ready report duplicated the custody line"

  # An accepted-blocked criterion refuses standing authority and names it.
  home=$(make_home custody-blocked)
  mate=$(make_mate_home "$home" yes)
  report_custody_through_the_relay "$home" "$mate"
  rm -f "$mate/state/worker-1.meta"
  id=$(assert_one_landing "$home" "$URL7")
  grep -qx 'custody_blocked=AC2' "$home/state/$id.meta" || fail "the accepted-blocked criterion was not carried: $(cat "$home/state/$id.meta")"
  if out=$(merge_through_the_guards "$home" "$id" -- --squash); then
    fail "an accepted-blocked landing merged on standing authority"
  fi
  case "$out" in *"accepted as blocked: AC2"*"--captain-instruction"*) ;; *) fail "the refusal did not name the criterion and the override: $out" ;; esac
  [ ! -s "$home/forge/gh-axi.log" ] || fail "a refused merge reached the forge"
  # Only the captain's explicit word merges it, and the override is recorded.
  fm_test_captain_said "$home/data" "captain 2026-10-07: merge PR 7 despite AC2"
  out=$(merge_through_the_guards "$home" "$id" --captain-instruction "captain 2026-10-07: merge PR 7 despite AC2" -- --squash) \
    || fail "the captain's instruction did not merge the accepted-blocked landing: $out"
  grep -qxF 'pr merge 7 --repo acme/alpha --match-head-commit 0123456789abcdef0123456789abcdef01234567 --squash' "$home/forge/gh-axi.log" || fail "the overridden merge never reached the forge"
  grep -q 'captain 2026-10-07: merge PR 7 despite AC2' "$home/data/$id/captain-merge-instructions.jsonl" \
    || fail "the captain's override left no durable record"

  # No custody at all (a bare PR-ready report) cannot rule an exception out.
  home=$(make_home custody-missing)
  relay_line "$home" "done [key=pr-ready]: PR $URL7 checks green"
  id=$(assert_one_landing "$home" "$URL7")
  if out=$(merge_through_the_guards "$home" "$id" -- --squash); then
    fail "a landing with no custody merged on standing authority"
  fi
  case "$out" in *"no complete acceptance evidence"*) ;; *) fail "the missing-custody refusal was not explained: $out" ;; esac
  [ ! -s "$home/forge/gh-axi.log" ] || fail "a refused merge reached the forge"

  # A mate whose evidence is incomplete reports it, and that refuses too.
  home=$(make_home custody-incomplete)
  mate=$(make_mate_home "$home" no)
  : > "$mate/data/worker-1/evidence.jsonl"
  report_custody_through_the_relay "$home" "$mate"
  id=$(assert_one_landing "$home" "$URL7")
  grep -qx 'custody_evidence=incomplete' "$home/state/$id.meta" || fail "incomplete evidence was not carried"
  if merge_through_the_guards "$home" "$id" -- --squash >/dev/null; then
    fail "a landing with incomplete evidence merged on standing authority"
  fi
  pass "AC5: custody crosses the relay and survives the worker's release, and the owner's merge keeps every guard"
}

test_the_mates_pr_check_reports_custody_when_it_passes() {
  local home mate out
  home=$(make_home mate-pr-check)
  mate=$(make_mate_home "$home" no)
  # An unregistered direct-PR worker: its first PR-ready check runs the real gates,
  # with its worker copy's head already pushed.
  fm_git_init_commit "$mate/wt-worker-1"
  git -C "$mate/wt-worker-1" update-ref refs/remotes/origin/fm/worker-1 HEAD
  fm_write_meta "$mate/state/worker-1.meta" "kind=ship" "mode=direct-PR" "yolo=0" "worktree=$mate/wt-worker-1"
  sed -i.bak 's/mode=no-mistakes/mode=direct-PR/' "$mate/data/worker-1/brief.md" && rm -f "$mate/data/worker-1/brief.md.bak"
  mkdir -p "$home/root/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$home/root/bin/fm-guard.sh"
  chmod +x "$home/root/bin/fm-guard.sh"
  out=$(env -u FM_TASK_ID FM_HOME="$mate" FM_ROOT_OVERRIDE="$home/root" PATH="$home/fakebin:$BASE_PATH" "$PR_CHECK" worker-1 "$URL7" 2>&1) \
    || fail "the mate's PR-ready check failed: $out"
  grep -qxF "working [key=pr-custody-$(printf '%s' "$URL7" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-8)]: PR $URL7 custody task=worker-1 head=none run=none mode=direct-PR evidence=complete blocked=none" \
    "$mate/state/parent-replies.status" || fail "the passing PR-ready check reported no custody: $(cat "$mate/state/parent-replies.status" 2>/dev/null)"
  pass "a remote second mate's passing PR-ready check reports custody upward"
}

test_a_non_mate_home_reports_no_custody() {
  local home out
  home=$(make_home plain-home)
  fm_write_meta "$home/state/task-a.meta" "kind=ship" "mode=direct-PR" "pr=$URL7"
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$LANDING" report task-a)
  [ -z "$out" ] && [ ! -e "$home/state/parent-replies.status" ] || fail "an ordinary home reported custody: $out"
  pass "an ordinary or locally routed home reports no custody"
}

test_latest_custody_wins_after_reverting_an_exception() {
  local home mate id out
  home=$(make_home custody-transitions)
  mate=$(make_mate_home "$home" yes)
  report_custody_through_the_relay "$home" "$mate"
  make_mate_home "$home" no >/dev/null
  report_custody_through_the_relay "$home" "$mate"
  make_mate_home "$home" yes >/dev/null
  report_custody_through_the_relay "$home" "$mate"
  id=$(assert_one_landing "$home" "$URL7")
  [ "$(grep -cF ' custody task=worker-1 ' "$mate/state/parent-replies.status")" -eq 3 ] \
    || fail "a custody transition was suppressed"
  grep -qx 'custody_blocked=AC2' "$home/state/$id.meta" || fail "latest custody lost the exception"
  if out=$(merge_through_the_guards "$home" "$id" -- --squash); then
    fail "repeated exception merged on standing authority: $out"
  fi
  pass "custody blocked, success, blocked leaves the latest exception enforced"
}

test_first_terminal_reports_settle_once() {
  local home state url number out
  for state in MERGED CLOSED; do
    home=$(make_home "first-$state")
    if [ "$state" = MERGED ]; then url=$URL9; number=9; else url=$URL8; number=8; fi
    printf '%s\n' "$state" > "$home/forge/$number"
    relay_line "$home" "done [key=first]: PR $url"
    [ -z "$(landing_ids "$home")" ] || fail "first terminal report did not settle"
    [ "$(wc -l < "$home/send.log" | tr -d ' ')" -eq 1 ] || fail "first terminal report did not notify once"
    if [ "$state" = MERGED ]; then
      [ "$(cat "$home/sync.log")" = alpha ] || fail "first merged report did not refresh"
    else
      [ ! -s "$home/sync.log" ] || fail "first closed report refreshed"
    fi
    relay_line "$home" "done [key=repeat]: PR $url"
    relay_line "$home" "done [key=reply]: acknowledged settlement of PR $url"
    out=$(home_env "$home" "$LANDING" register ios "$url")
    case "$out" in *skipped*previously\ settled*) ;; *) fail "settled URL was registered again: $out" ;; esac
    [ -z "$(landing_ids "$home")" ] || fail "replay left a record"
    [ "$(wc -l < "$home/send.log" | tr -d ' ')" -eq 1 ] || fail "terminal replay notified again"
    [ "$(wc -l < "$home/sync.log" | tr -d ' ')" -le 1 ] || fail "terminal replay refreshed again"
  done
  pass "first merged and closed reports settle once and terminal replies never loop"
}

test_non_resend_delivery_outcomes_retire_once() {
  local home rc out
  for rc in 4 5 6 7 8 255 1; do
    home=$(make_home "delivery-$rc")
    relay_line "$home" "done: PR $URL7"
    printf 'MERGED\n' > "$home/forge/7"
    printf '%s\n' "$rc" > "$home/send.fail.rc"
    printf 'delivery diagnostic for exit %s\n' "$rc" > "$home/send.fail"
    if [ "$rc" -eq 1 ]; then printf 'error: text delivery to remote secondmate ios is unknown; do not resend - same-host reconciliation is required\n' >> "$home/send.fail"; fi
    out=$(home_env "$home" "$LANDING" sweep 2>&1) || fail "non-resend delivery was retried: $out"
    case "$out" in *"delivery diagnostic for exit $rc"*) ;; *) fail "delivery diagnostic was hidden: $out" ;; esac
    [ -z "$(landing_ids "$home")" ] || fail "non-resend delivery retained an automatic retry"
    home_env "$home" "$LANDING" sweep >/dev/null
    relay_line "$home" "done [key=repeat]: PR $URL7"
    [ "$(wc -l < "$home/send.log" | tr -d ' ')" -eq 1 ] || fail "non-resend delivery was sent twice"
  done
  for rc in 3 9; do
    home=$(make_home "delivery-reconcile-$rc")
    relay_line "$home" "done: PR $URL7"
    printf 'MERGED\n' > "$home/forge/7"
    printf '%s\n' "$rc" > "$home/send.fail.rc"
    if [ "$rc" -eq 3 ]; then
      printf 'unconfirmed; retry only with the same delivery id\n' > "$home/send.fail"
    else
      printf 'remote-omp-binding-refused: no payload accepted; do not resend until binding reconciled\n' > "$home/send.fail"
    fi
    if home_env "$home" "$LANDING" sweep >/dev/null 2>&1; then fail "unresolved delivery lost its record"; fi
    assert_one_landing "$home" "$URL7" >/dev/null
    rm "$home/send.fail"
    home_env "$home" "$LANDING" sweep >/dev/null
    [ "$(sort -u "$home/send.log.ids" | wc -l | tr -d ' ')" -eq 1 ] || fail "retry changed delivery identity"
    [ "$(wc -l < "$home/send.log.ids" | tr -d ' ')" -eq 2 ] || fail "identity-bound delivery was not retried"
  done
  pass "delivery distinctions preserve diagnostics and retry only with the same identity"
}

test_pre_delivery_refusals_keep_the_landing_unsettled() {
  local home diagnostic outcome id out marker
  for diagnostic in restoration endpoint; do
    for outcome in merged closed; do
      home=$(make_home "pre-delivery-$diagnostic-$outcome")
      relay_line "$home" "done: PR $URL7"
      id=$(assert_one_landing "$home" "$URL7")
      if [ "$outcome" = merged ]; then
        printf 'MERGED\n' > "$home/forge/7"
      else
        printf 'CLOSED\n' > "$home/forge/7"
      fi
      printf '1\n' > "$home/send.fail.rc"
      if [ "$diagnostic" = restoration ]; then
        printf 'error: remote secondmate ios restoration is unknown; nothing was delivered and same-host reconciliation is required - do not resend\n' > "$home/send.fail"
      else
        printf 'error: remote secondmate ios was restored but its endpoint reports state=unreachable; nothing was delivered - do not resend\n' > "$home/send.fail"
      fi
      if out=$(home_env "$home" "$LANDING" sweep 2>&1); then
        fail "pre-delivery $diagnostic failure falsely settled: $out"
      fi
      case "$out" in *"nothing was delivered"*"landing-notify-failed: $id"*) ;; *) fail "pre-delivery diagnostic was hidden: $out" ;; esac
      assert_one_landing "$home" "$URL7" >/dev/null
      for marker in "$home"/state/landing-settled-*; do
        [ ! -e "$marker" ] && [ ! -L "$marker" ] || fail "pre-delivery failure wrote a settled marker"
      done
      if home_env "$home" "$LANDING" register ios "$URL7" >/dev/null 2>&1; then
        fail "terminal registration bypassed the unresolved delivery"
      fi
      assert_one_landing "$home" "$URL7" >/dev/null
      for marker in "$home"/state/landing-settled-*; do
        [ ! -e "$marker" ] && [ ! -L "$marker" ] || fail "terminal registration falsely marked settlement"
      done
      rm "$home/send.fail"
      home_env "$home" "$LANDING" settle "$id" "$outcome" >/dev/null || fail "restored delivery did not settle"
      [ -z "$(landing_ids "$home")" ] || fail "successful delivery did not retire the record"
      [ "$(sort -u "$home/send.log.ids" | wc -l | tr -d ' ')" -eq 1 ] || fail "pre-delivery retry changed delivery identity"
      [ "$(wc -l < "$home/send.log" | tr -d ' ')" -eq 3 ] || fail "pre-delivery record did not remain retryable"
    done
  done
  pass "restoration and endpoint refusals preserve merged and closed landings without settled markers"
}

test_clone_sync_outcomes_are_reported() {
  local home rc out
  for rc in 0 1; do
    home=$(make_home "sync-$rc")
    relay_line "$home" "done: PR $URL7"
    printf 'MERGED\n' > "$home/forge/7"
    printf '%s\n' "$rc" > "$home/sync.log.rc"
    printf 'alpha: skipped: dirty clone\n' > "$home/sync.log.result"
    out=$(home_env "$home" "$LANDING" sweep) || fail "best effort sync prevented settlement: $out"
    case "$out" in *"skipped: dirty clone"*) ;; *) fail "sync diagnostic was hidden: $out" ;; esac
    case "$out" in *refreshed*) fail "skipped clone claimed refreshed: $out" ;; esac
    if [ "$rc" -eq 1 ]; then
      case "$out" in *"sync failed (exit 1)"*) ;; *) fail "failed sync claimed success: $out" ;; esac
    fi
    [ -z "$(landing_ids "$home")" ] || fail "best effort sync kept the record"
  done
  pass "failed and skipped clone sync outcomes remain visible"
}

test_forge_reads_are_bounded_without_timeout_binaries() {
  local home pathbin cmd resolved out start
  home=$(make_home perl-deadline)
  pathbin="$home/bounded-bin"
  mkdir "$pathbin"
  for cmd in bash env dirname awk sed tail grep cut shasum sha256sum git date mktemp mv rm chmod stat uname tr wc cat head sleep mkdir perl cmp touch sort readlink basename id ln rmdir od ps cp; do
    resolved=$(command -v "$cmd") || continue
    ln -s "$resolved" "$pathbin/$cmd"
  done
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf 'called\n' >> "$FM_TEST_FORGE/reads"
sleep 30
echo MERGED
SH
  start=$SECONDS
  out=$(home_env "$home" env PATH="$home/fakebin:$pathbin" FM_LANDING_FORGE_TIMEOUT=1 "$LANDING" register ios "$URL7") \
    || fail "bounded unknown forge read could not register: $out"
  [ "$((SECONDS - start))" -lt 10 ] || fail "forge fallback failed to bound reads"
  [ -s "$home/forge/reads" ] || fail "bounded test did not reach the forge"
  assert_one_landing "$home" "$URL7" >/dev/null
  [ ! -s "$home/send.log" ] || fail "timed-out read claimed merged"
  pass "Perl fallback bounds forge reads and preserves unknown PR tracking"
}

test_relayed_pr_ready_files_a_main_owned_landing_and_a_merge_settles_it
test_custody_survives_the_workers_release_and_the_guards_hold_at_merge
test_the_mates_pr_check_reports_custody_when_it_passes
test_a_non_mate_home_reports_no_custody
test_main_merges_through_the_landing_record_and_settles_it
test_a_pr_closed_without_merging_settles_without_a_refresh
test_an_untold_mate_keeps_the_record_until_it_can_be_told
test_a_plain_check_reports_without_settling
test_nothing_is_filed_for_other_lines_or_unregistered_mates
test_a_second_mate_id_never_owns_a_pr_poll_and_a_landing_id_rearms
test_latest_custody_wins_after_reverting_an_exception
test_first_terminal_reports_settle_once
test_non_resend_delivery_outcomes_retire_once
test_pre_delivery_refusals_keep_the_landing_unsettled
test_clone_sync_outcomes_are_reported
test_forge_reads_are_bounded_without_timeout_binaries
