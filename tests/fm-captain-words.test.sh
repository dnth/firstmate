#!/usr/bin/env bash
# Behavior tests for bin/fm-captain-words.sh, the append-only record of the
# captain's exact words, and its producers:
#   (a) the OMP primary records a captain terminal message verbatim with its
#       own timestamp, and records no Firstmate operational input
#   (b) Discord intake records a standing-authority author's message once per
#       request id, and never a confirm-authority member's
#   (c) record refuses every operational-input kind and blank text
#   (d) check matches one whole recorded message, sentence, or line, ignoring
#       only whitespace runs, trailing . ! ?, and ASCII case
#   (e) check refuses a near miss: an added PR number, a fragment cut from a
#       sentence, or words spread over two messages; a button answer matches
#       only its full label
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
  old_line "$data" "2026-01-01T00:00:00Z" "Discard fm-old now."

  out=$(words "$data" check --words "merge pr 330 when green") || fail "check refused one whole recorded line"
  printf '%s' "$out" | jq -e '.channel == "terminal" and (.text | contains("merge   pr 330"))' >/dev/null \
    || fail "check did not print the matching record entry: $out"
  words "$data" check --words $'ok merge pr\t330 when green' >/dev/null \
    || fail "check did not match the whole message with whitespace runs alike"
  words "$data" check --words "agree with recs." >/dev/null \
    || fail "check did not fold case and trailing punctuation"

  for near in "Agree with recs (PR 1548)" "merge pr 330" "when green then also tidy"; do
    rc=0
    out=$(words "$data" check --words "$near" 2>&1) || rc=$?
    expect_code 1 "$rc" "check accepted the near miss \"$near\""
    assert_contains "$out" "not in the captain's words record" "the near-miss refusal did not say why: $out"
  done

  rc=0
  out=$(words "$data" check --words "discard fm-old now" 2>&1) || rc=$?
  expect_code 1 "$rc" "check accepted words older than the default 24h window"
  assert_contains "$out" "outside the 24h window" "the stale refusal did not name the window: $out"
  words "$data" check --words "discard fm-old now" --within 3650d >/dev/null \
    || fail "check refused old words inside an explicitly wider window"
  pass "check matches one whole message, sentence, or line and refuses near misses and stale words"
}

# A fragment cut from a longer sentence is not the captain's instruction,
# even when it names the target: "don't discard fm-abc yet" never authorizes
# "discard fm-abc", and "should we merge #93?" never authorizes "merge #93".
test_check_refuses_fragments_of_a_sentence() {
  local data="$TMP_ROOT/fragment/data" out rc near
  mkdir -p "$data"
  fm_test_captain_said "$data" "don't discard fm-abc yet"
  fm_test_captain_said "$data" "should we merge #93?"
  for near in "discard fm-abc" "fm-abc" "merge #93"; do
    rc=0
    out=$(words "$data" check --words "$near" --names-task fm-abc --names-pr 93 2>&1) || rc=$?
    expect_code 1 "$rc" "check accepted the fragment \"$near\""
    assert_contains "$out" "not in the captain's words record" "the fragment refusal did not say why: $out"
  done
  pass "check refuses a fragment cut from a captain sentence"
}

# A question is not an instruction: neither the question itself nor the
# command it asks about matches, while a command sentence beside it still does.
test_check_refuses_a_question_as_a_command() {
  local data="$TMP_ROOT/question/data" out rc case_args w flag target
  mkdir -p "$data"
  fm_test_captain_said "$data" "Discard fm-abc? No, keep it."
  fm_test_captain_said "$data" "Merge #93? Not yet."
  fm_test_captain_said "$data" "should we merge #94?"
  for case_args in "Discard fm-abc|--names-task|fm-abc" "merge #93|--names-pr|93" \
    "Merge #93?|--names-pr|93" "should we merge #94?|--names-pr|94"; do
    IFS='|' read -r w flag target <<<"$case_args"
    rc=0
    out=$(words "$data" check --words "$w" "$flag" "$target" 2>&1) || rc=$?
    expect_code 1 "$rc" "check let the question behind \"$w\" authorize it"
    assert_contains "$out" "not in the captain's words record" "the question refusal did not say why: $out"
  done
  words "$data" check --words "no, keep it" >/dev/null \
    || fail "check refused the command sentence that follows a question"
  pass "a captain question never authorizes the command it asks about"
}

test_button_answer_matches_only_its_full_label() {
  local data="$TMP_ROOT/button/data" rc
  mkdir -p "$data"
  printf 'Merge. Then deploy' | words "$data" record --channel discord-button --author "$DISCORD_CAPTAIN" \
    --decision-key k1 >/dev/null || fail "record refused a button label"
  rc=0
  words "$data" check --words "Merge" >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "check matched one sentence of a button label"
  words "$data" check --words "merge. then deploy" >/dev/null \
    || fail "check refused the button's full label"
  pass "a button answer matches only its full label"
}

# The remote retire hop imports the one record line the parent's check printed;
# anything else is refused and writes nothing.
test_import_accepts_only_one_record_line() {
  local data="$TMP_ROOT/import/data" src="$TMP_ROOT/import/src" line rc bad
  mkdir -p "$data" "$src"
  fm_test_captain_said "$src" "Discard fm-r1."
  line=$(words "$src" check --words "discard fm-r1" --names-task fm-r1) || fail "check refused the source words"
  for bad in "$line"$'\n'"$line" '{"schema":"fm-captain-words.v1","text":"discard fm-r1"}' "discard fm-r1"; do
    rc=0
    /bin/bash -c '. "$1/bin/fm-captain-words.sh"; fm_captain_words_import "$2" "$3"' _ "$ROOT" "$data" "$bad" \
      2>/dev/null || rc=$?
    expect_code 2 "$rc" "import accepted a payload that is not one record line"
  done
  assert_absent "$data/captain-words.jsonl" "a refused import wrote to the record"
  /bin/bash -c '. "$1/bin/fm-captain-words.sh"; fm_captain_words_import "$2" "$3"' _ "$ROOT" "$data" "$line" \
    || fail "import refused the parent's record line"
  words "$data" check --words "discard fm-r1" --names-task fm-r1 >/dev/null \
    || fail "the imported line did not satisfy the same check"
  pass "import accepts exactly one record line and the imported line passes the same check"
}

test_check_names_requirement() {
  local data="$TMP_ROOT/names/data" out rc
  mkdir -p "$data"
  fm_test_captain_said "$data" "Agree with recs"
  fm_test_captain_said "$data" $'merge pr 330\ndiscard fm-x when it lands'

  rc=0
  out=$(words "$data" check --words "Agree with recs" --names-pr 1548 --names-task fm-y 2>&1) || rc=$?
  expect_code 1 "$rc" "check accepted recorded words that name neither target"
  assert_contains "$out" "do not name task fm-y or PR 1548" "the naming refusal did not name the targets: $out"
  words "$data" check --words "merge pr 330" --names-pr 330 >/dev/null \
    || fail "check refused words naming the PR"
  words "$data" check --words "discard fm-x when it lands" --names-task fm-x --names-pr 999 >/dev/null \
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
test_check_refuses_fragments_of_a_sentence
test_check_refuses_a_question_as_a_command
test_button_answer_matches_only_its_full_label
test_import_accepts_only_one_record_line
test_check_names_requirement
