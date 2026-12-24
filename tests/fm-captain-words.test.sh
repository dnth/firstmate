#!/usr/bin/env bash
# Behavior tests for bin/fm-captain-words.sh, the append-only record of the
# captain's exact words, and its producers:
#   (a) the OMP primary records a captain terminal message verbatim with its
#       own timestamp, and records no Firstmate operational input
#   (b) Discord intake records a standing-authority author's message once per
#       request id, and never a confirm-authority member's
#   (c) record refuses every operational-input kind and blank text
#   (d) check matches the captain's words verbatim inside one message,
#       ignoring only whitespace runs
#   (e) check refuses a near miss: an added PR number, a case change, or words
#       spread over two messages
#   (f) check refuses words older than the window and accepts a wider one
#   (g) --names-task/--names-pr require the quoted words to name the target
# The button channel is pinned where its producer lives
# (tests/fm-ext-decision.test.sh, case 2), and the consumers' refuse and allow
# paths in tests/fm-pr-merge.test.sh, tests/fm-merge-local.test.sh, and
# tests/fm-teardown.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORDS="$ROOT/bin/fm-captain-words.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-words)

words() {  # <data-dir> <args...>
  local data=$1
  shift
  FM_DATA_OVERRIDE="$data" "$WORDS" "$@"
}

old_line() {  # <data-dir> <iso-time> <text>
  jq -cn --arg at "$2" --arg text "$3" \
    '{schema:"fm-captain-words.v1",at:$at,channel:"terminal",request_id:null,author:"captain",text:$text}' \
    >> "$1/captain-words.jsonl"
}

operational() {  # <kind> <body>
  /bin/bash -c '. "$1/bin/fm-operational-input.sh"; fm_operational_input_construct "$2" "$3" out && printf "%s" "$out"' \
    _ "$ROOT" "$1" "$2"
}

test_omp_primary_records_terminal_words_only() {
  local data="$TMP_ROOT/terminal/data" out launch watcher fromfirst
  mkdir -p "$data"
  launch=$(operational launch-brief "Read the brief at /tmp/x and follow it exactly.")
  watcher=$(operational watcher "WAKE: heartbeat")
  fromfirst=$(operational from-firstmate "merge PR 7")
  out=$(EXTENSION="$ROOT/.omp/extensions/fm-primary-omp.ts" RECORDER="$WORDS" DATA="$data" \
    LAUNCH="$launch" WATCHER="$watcher" FROMFIRST="$fromfirst" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const { installCaptainWordsRecord } = await import(pathToFileURL(process.env.EXTENSION).href);
const handlers = [];
installCaptainWordsRecord({ on(name, handler) { if (name === "message_start") handlers.push(handler); } },
  process.env.RECORDER, { ...process.env, FM_DATA_OVERRIDE: process.env.DATA });
const start = (message) => handlers.forEach((handler) => handler({ type: "message_start", message }));
const user = (text, timestamp) => ({ role: "user", content: [{ type: "text", text }], attribution: "user", timestamp });
start(user("merge  PR 330\nonce CI is green", Date.UTC(2026, 11, 24, 1, 2, 3)));
start(user(process.env.LAUNCH, Date.now()));
start(user(process.env.WATCHER, Date.now()));
start(user(process.env.FROMFIRST, Date.now()));
start({ role: "custom", customType: "firstmate-watcher-wake", content: "WAKE: heartbeat", attribution: "agent" });
start({ role: "assistant", content: [{ type: "text", text: "Captain, merge PR 9?" }] });
JS
  ) || fail "the OMP recorder fixture failed: $out"
  jq -se '
    length == 1 and .[0].schema == "fm-captain-words.v1" and .[0].channel == "terminal"
    and .[0].author == "captain" and .[0].request_id == null
    and .[0].text == "merge  PR 330\nonce CI is green" and .[0].at == "2026-12-24T01:02:03Z"' \
    "$data/captain-words.jsonl" >/dev/null \
    || fail "the terminal record is not exactly the captain's one message: $(cat "$data/captain-words.jsonl" 2>&1)"
  [ "$(stat -c %a "$data/captain-words.jsonl" 2>/dev/null || stat -f %Lp "$data/captain-words.jsonl")" = 600 ] \
    || fail "the captain's words record is not private (0600)"
  pass "the OMP primary records a captain terminal message verbatim and no operational input"
}

DISCORD_GUILD=111111111111111111
DISCORD_CHANNEL=222222222222222222
DISCORD_CAPTAIN=555555555555555555
DISCORD_MEMBER=666666666666666666

intake() {  # <home> <author> <message-id> <text>
  local home=$1 author=$2 message=$3
  printf '%s' "$4" > "$home/request.txt"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_EXT_NOW_OVERRIDE=1791720000 \
    "$ROOT/bin/fm-ext-intake.sh" \
    --request-id "discord:$DISCORD_GUILD:$DISCORD_CHANNEL:$DISCORD_CHANNEL:$message" \
    --guild-id "$DISCORD_GUILD" --channel-id "$DISCORD_CHANNEL" --thread-id "$DISCORD_CHANNEL" \
    --message-id "$message" --author "$author" --secret-file "$home/config/ext-secret" \
    --text-file "$home/request.txt" --origin message --no-wake >/dev/null
}

test_discord_intake_records_standing_author_once() {
  local home="$TMP_ROOT/discord"
  mkdir -p "$home/config" "$home/state"
  : > "$home/config/ext-bridge"
  printf 'test-secret\n' > "$home/config/ext-secret"
  chmod 600 "$home/config/ext-secret"
  printf '%s\n' "$DISCORD_GUILD:$DISCORD_CHANNEL:$DISCORD_CAPTAIN" "$DISCORD_GUILD:$DISCORD_CHANNEL" \
    > "$home/config/ext-allowlist"
  intake "$home" "$DISCORD_CAPTAIN" 900000000000000001 "merge pr 330" \
    || fail "intake refused the captain's message"
  intake "$home" "$DISCORD_CAPTAIN" 900000000000000001 "merge pr 330" \
    || fail "intake refused the replayed captain message"
  intake "$home" "$DISCORD_MEMBER" 900000000000000002 "merge pr 331" \
    || fail "intake refused a confirm-authority member's message"
  jq -se --arg captain "$DISCORD_CAPTAIN" '
    length == 1 and .[0].channel == "discord" and .[0].author == $captain
    and .[0].request_id == "discord:'"$DISCORD_GUILD:$DISCORD_CHANNEL:$DISCORD_CHANNEL"':900000000000000001"
    and .[0].text == "merge pr 330" and .[0].at == "2026-10-11T12:00:00Z"' \
    "$home/data/captain-words.jsonl" >/dev/null \
    || fail "Discord intake did not record exactly the captain's one message: $(cat "$home/data/captain-words.jsonl" 2>&1)"
  pass "Discord intake records a standing author's message once and never a confirm-authority member's"
}

test_record_refuses_operational_input_and_blank_text() {
  local data="$TMP_ROOT/refuse/data" kind body rc
  mkdir -p "$data"
  for kind in session-start watcher turn-end-guard away-supervisor launch-brief from-firstmate; do
    body=$(operational "$kind" "merge PR 7")
    rc=0
    printf '%s' "$body" | words "$data" record --channel terminal --author captain 2>/dev/null || rc=$?
    expect_code 1 "$rc" "record accepted a $kind operational input"
  done
  rc=0
  printf ' \n\t' | words "$data" record --channel terminal --author captain 2>/dev/null || rc=$?
  expect_code 1 "$rc" "record accepted blank text"
  assert_absent "$data/captain-words.jsonl" "an excluded input still wrote to the record"
  pass "record refuses every operational-input kind and blank text"
}

test_check_match_near_miss_and_window() {
  local data="$TMP_ROOT/check/data" out rc
  mkdir -p "$data"
  fm_test_captain_said "$data" "Agree with recs"
  fm_test_captain_said "$data" $'ok\n\nmerge   pr 330 when green'
  fm_test_captain_said "$data" "then also tidy"
  old_line "$data" "2026-01-01T00:00:00Z" "discard fm-old now"

  out=$(words "$data" check --words "merge pr 330") || fail "check refused words inside one recorded message"
  printf '%s' "$out" | jq -e '.channel == "terminal" and (.text | contains("merge   pr 330"))' >/dev/null \
    || fail "check did not print the matching record entry: $out"
  words "$data" check --words $'ok merge pr\t330' >/dev/null \
    || fail "check did not treat whitespace runs alike"

  for near in "Agree with recs (PR 1548)" "agree with recs" "when green then also tidy"; do
    rc=0
    out=$(words "$data" check --words "$near" 2>&1) || rc=$?
    expect_code 1 "$rc" "check accepted the near miss \"$near\""
    assert_contains "$out" "not in the captain's words record" "the near-miss refusal did not say why: $out"
  done

  rc=0
  out=$(words "$data" check --words "discard fm-old" 2>&1) || rc=$?
  expect_code 1 "$rc" "check accepted words older than the default 24h window"
  assert_contains "$out" "outside the 24h window" "the stale refusal did not name the window: $out"
  words "$data" check --words "discard fm-old" --within 3650d >/dev/null \
    || fail "check refused old words inside an explicitly wider window"
  pass "check matches verbatim words in one message and refuses near misses and stale words"
}

test_check_names_requirement() {
  local data="$TMP_ROOT/names/data" out rc
  mkdir -p "$data"
  fm_test_captain_said "$data" "Agree with recs"
  fm_test_captain_said "$data" "merge pr 330, and discard fm-x when it lands"

  rc=0
  out=$(words "$data" check --words "Agree with recs" --names-pr 1548 --names-task fm-y 2>&1) || rc=$?
  expect_code 1 "$rc" "check accepted recorded words that name neither target"
  assert_contains "$out" "do not name task fm-y or PR 1548" "the naming refusal did not name the targets: $out"
  words "$data" check --words "merge pr 330" --names-pr 330 >/dev/null \
    || fail "check refused words naming the PR"
  words "$data" check --words "discard fm-x" --names-task fm-x --names-pr 999 >/dev/null \
    || fail "check refused words naming the task when either target is enough"
  rc=0
  words "$data" check --words "merge pr 330" --names-pr 33 >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "check let PR 330 name PR 33"
  pass "check can require the quoted words to name a PR or task"
}

test_omp_primary_records_terminal_words_only
test_discord_intake_records_standing_author_once
test_record_refuses_operational_input_and_blank_text
test_check_match_near_miss_and_window
test_check_names_requirement
