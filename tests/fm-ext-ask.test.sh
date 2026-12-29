#!/usr/bin/env bash
# Behavior tests for asking the captain a choice on the local Communication
# Officer bridge: bin/fm-ext-ask.sh (hold, decision file, post) and the choice
# guard of bin/fm-ext-emit.sh (refuse choice-shaped text without buttons, the
# --no-buttons escape). Hermetic: no Discord network, no gateway process. The
# hold test needs tasks-axi and skips with a printed reason without it.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"
TMP_ROOT=$(fm_test_tmproot fm-ext-ask)

INTAKE="$ROOT/bin/fm-ext-intake.sh"
EMIT="$ROOT/bin/fm-ext-emit.sh"
ASK="$ROOT/bin/fm-ext-ask.sh"

GUILD=111111111111111111
CHANNEL=222222222222222222
CAPTAIN=555555555555555555
REQUEST_MESSAGE=444444444444444444
RID="discord:$GUILD:$CHANNEL:$CHANNEL:$REQUEST_MESSAGE"
TASK=route-fix

setup_home() {
  local home=$1
  mkdir -p "$home/config" "$home/state"
  : > "$home/config/ext-bridge"
  printf 'test-secret\n' > "$home/config/ext-secret"
  chmod 600 "$home/config/ext-secret"
  printf '%s\n' "$GUILD:$CHANNEL:$CAPTAIN" > "$home/config/ext-allowlist"
  fm_fakebin "$home" >/dev/null
  printf 'what needs me?' > "$home/request.txt"
  home_env "$home" "$INTAKE" --request-id "$RID" \
    --guild-id "$GUILD" --channel-id "$CHANNEL" --thread-id "$CHANNEL" \
    --message-id "$REQUEST_MESSAGE" --author "$CAPTAIN" \
    --secret-file "$home/config/ext-secret" --text-file "$home/request.txt" \
    --no-wake >/dev/null || fail "the request fixture was refused"
}

home_env() {
  local home=$1
  shift
  PATH="$home/fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$@"
}

payload_of() {
  local home=$1 kind=$2 generation=$3 f
  for f in "$home"/state/ext-outbox/*."$kind.$generation.json"; do break; done
  [ -f "$f" ] || fail "no $kind payload for generation $generation"
  printf '%s\n' "$f"
}

# emit_text <home> <generation> <text> [extra emit args...]; sets OUT and RC.
emit_text() {
  local home=$1 generation=$2 text=$3
  shift 3
  printf '%s\nAye, captain.' "$text" > "$home/post.txt"
  OUT=$(home_env "$home" "$EMIT" --request-id "$RID" --kind answer --generation "$generation" --thread-state none \
    --text-file "$home/post.txt" "$@" 2>&1)
  RC=$?
}

CHOICE=$'Which route should the fix take?\n1. North\n2. South\nReply with the number.'
STATUS_LIST=$'Where things stand:\n1. Ingest finished\n2. Eval running\n3. Report queued\nReply with the number if you want details on one.'

# --- 1. fm-ext-ask holds, writes the decision, and posts matching buttons ---

test_1_ask_holds_and_posts_buttons_in_text_order() {
  local home=$TMP_ROOT/c1 slug payload show out
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 1 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh gh-axi
  printf 'Captain, the fix can go two ways.' > "$home/body.txt"
  printf 'North takes less time; South keeps the existing API.' > "$home/explanation.txt"

  slug=$(home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 1 \
    --task "$TASK" --title "Pick the route" --repo sample --reason "route pending" --mode "done" \
    --text-file "$home/body.txt" --explanation-file "$home/explanation.txt" \
    --option "North" --recommended --option "South" --option "Merge it" \
    --option "Hold" --no-standard-options) || fail "fm-ext-ask refused a valid choice"
  [ -n "$slug" ] || fail "fm-ext-ask printed no slug"

  show=$(cd "$home" && PATH="$home/fakebin:$BASE_PATH" tasks-axi show "$TASK" --full)
  assert_contains "$show" "route pending" "the hold reason was not recorded"
  home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open "$TASK" >/dev/null \
    || fail "the call is not held open for the captain"

  payload=$(payload_of "$home" followup 1)
  jq -e --arg key "hold:$TASK" '.thread_state == "needs-you"
    and .decision.key == $key and .decision.mode == "done"
    and ([.decision.options[] | .id] == [1,2,3,4])
    and ([.decision.options[] | .label] == ["⭐ North","South","Merge it","Hold"])
    and ([.decision.options[] | .confirm] == [false,false,false,false])
    and .decision.options[0].recommended == true
    and .decision.sections == {
      "question":"Captain, the fix can go two ways.",
      "explanation":"North takes less time; South keeps the existing API.",
      "options":"1. ⭐ North\n2. South\n3. Merge it\n4. Hold",
      "cue":"Tap a button, or reply with the number.",
      "structured":true
    }' "$payload" >/dev/null \
    || fail "wrong decision block or structured post sections: $(jq -c .decision "$payload")"
  # The numbered lines in the text follow the buttons, label for label.
  jq -r '.text' "$payload" | grep -E '^[0-9]+\. ' | sed -E 's/^[0-9]+\. //' > "$home/text-labels"
  jq -r '.decision.options[].label' "$payload" > "$home/button-labels"
  diff "$home/text-labels" "$home/button-labels" >/dev/null \
    || fail "text options and buttons differ: $(cat "$home/text-labels") vs $(cat "$home/button-labels")"
  jq -r '.text' "$payload" | grep -n -E '^[0-9]+\. ' | cut -d: -f2 | cut -d. -f1 | paste -sd, - \
    | grep -qx '1,2,3,4' || fail "text option numbers are not 1..4 in order"
  jq -e '.text | startswith("Captain, the fix can go two ways.")' "$payload" >/dev/null \
    || fail "the post text lost its body"
  assert_not_contains "$(jq -r .text "$payload")" "$TASK" "the task id leaked into the text"

  # A repeat of the same identity is a no-op, and a different question under a
  # used one is refused without touching the hold; a new generation re-holds cleanly.
  home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 1 \
    --task "$TASK" --reason "route pending" --mode "done" --text-file "$home/body.txt" \
    --explanation-file "$home/explanation.txt" --option "North" --recommended --option "South" \
    --option "Merge it" --option "Hold" --no-standard-options >/dev/null || fail "an exact repeat must succeed"
  if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 1 \
    --task "$TASK" --reason "swapped question" --mode "done" --text-file "$home/body.txt" \
    --explanation-file "$home/explanation.txt" --option "North" --recommended --option "South" \
    --option "Merge it" --option "Wait" --no-standard-options 2>&1); then
    fail "an ask that changes one option under a used generation must not be dropped silently"
  fi
  assert_contains "$out" "--generation 2" "the refusal must name the next free generation"
  show=$(cd "$home" && PATH="$home/fakebin:$BASE_PATH" tasks-axi show "$TASK" --full)
  assert_not_contains "$show" "swapped question" "a refused repeat must not refresh the hold"
  home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 2 \
    --task "$TASK" --reason "still pending" --mode "done" --text-file "$home/body.txt" \
    --option "North" --recommended --option "South" >/dev/null || fail "refreshing an active hold must succeed"
  jq -e '(.decision.options | length == 4)
    and ([.decision.options[].label] | index("Save and defer") != null)
    and ([.decision.options[].label] | index("Abandon") != null)' \
    "$(payload_of "$home" followup 2)" >/dev/null \
    || fail "the refreshed post lost its buttons or the standard options"
  # A choice post may also retitle the thread it lands in.
  home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 3 \
    --task "$TASK" --reason "still pending" --mode "done" --text-file "$home/body.txt" \
    --option "North" --recommended --option "South" --thread-retitle "InfoConnect · route decision" >/dev/null \
    || fail "a retitle on a choice post must pass through to the emit"
  jq -e '.thread_retitle == "InfoConnect · route decision" and .thread_state == "needs-you"' \
    "$(payload_of "$home" followup 3)" >/dev/null || fail "the choice post lost its retitle"
  # A corrected question names the post it replaces. One that was never
  # delivered is refused before the hold is touched.
  local -a corrected=(--request-id "$RID" --kind followup --task "$TASK" --mode "done"
    --text-file "$home/body.txt" --option "North" --recommended --option "South" --replaces followup.1)
  if out=$(home_env "$home" "$ASK" "${corrected[@]}" --generation 7 --reason "corrected question" 2>&1); then
    fail "an ask must not replace an undelivered post"
  fi
  assert_contains "$out" "no delivery receipt" "the refusal must say why the post cannot be replaced"
  show=$(cd "$home" && PATH="$home/fakebin:$BASE_PATH" tasks-axi show "$TASK" --full)
  assert_not_contains "$show" "corrected question" "a refused correction must not refresh the hold"
  local -a first=(--slug "$slug" --kind followup --generation 1)
  printf '{"texts":["Captain."],"discord_message_ids":["900000000000000001"]}' > "$home/progress.json"
  printf '{"channel_id":"%s"}' "$CHANNEL" > "$home/receipt.json"
  home_env "$home" "$ROOT/bin/fm-ext-outbox.sh" begin "${first[@]}" >/dev/null \
    || fail "could not start delivering the first post"
  home_env "$home" "$ROOT/bin/fm-ext-outbox.sh" progress "${first[@]}" --progress-file "$home/progress.json" >/dev/null \
    || fail "could not record what the first post showed"
  home_env "$home" "$ROOT/bin/fm-ext-outbox.sh" receipt "${first[@]}" --receipt-file "$home/receipt.json" >/dev/null \
    || fail "could not record the first post as delivered"
  home_env "$home" "$ASK" "${corrected[@]}" --generation 7 --reason "corrected question" >/dev/null \
    || fail "an ask must be able to replace a delivered post"
  jq -e --arg slug "$slug" '.replaces == {slug: $slug, kind: "followup", generation: 1}' \
    "$(payload_of "$home" followup 7)" >/dev/null || fail "the corrected question lost the post it replaces"
  local bad reason generation=4
  for reason in safety 'at most 60 characters' 'one line'; do
    case "$generation" in
      4) bad='fm-ship-login now' ;;
      5) bad=$(printf 'A%.0s' $(seq 61)) ;;
      6) bad=$'two\nlines' ;;
    esac
    home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation "$generation" \
      --task "$TASK" --reason "still pending" --mode "done" --text-file "$home/body.txt" \
      --option "North" --recommended --option "South" --thread-retitle "$bad" \
      >/dev/null 2>"$home/retitle-warning" || fail "a rejected ask retitle must still queue"
    assert_contains "$(cat "$home/retitle-warning")" 'warning: thread retitle ignored' "missing ask warning"
    assert_contains "$(cat "$home/retitle-warning")" "$reason" "missing ask rejection reason"
    jq -e '(has("thread_retitle") | not) and .thread_state == "needs-you"
      and .decision.options[0].label == "⭐ North"
      and (.text | startswith("Captain, the fix can go two ways."))' \
      "$(payload_of "$home" followup "$generation")" >/dev/null || fail "ask lost its reply or kept a bad retitle"
    generation=$((generation + 1))
  done
  pass "1 fm-ext-ask holds the call, writes the decision, and posts buttons that match the numbered text"
}

# --- 2. mode default and refusals before any hold ---

test_2_mode_is_required_and_pre_hold_refusals() {
  local home=$TMP_ROOT/c2 out rc show
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 2 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh gh-axi
  printf 'Captain, pick one.' > "$home/body.txt"

  # No default mode: a missing --mode refuses before any hold or post.
  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 1 \
    --task no-mode --title "No mode" --repo sample --reason "needs a call" \
    --text-file "$home/body.txt" --option "A" --option "B" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "ask accepted a missing --mode"
  assert_contains "$out" "--mode is required" "the refusal must name --mode"
  assert_contains "$out" "release = lift the hold" "the refusal must explain done and release"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open no-mode >/dev/null 2>&1; then
    fail "a refused ask must not leave a hold behind"
  fi
  if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 1 \
    --task no-mode --title "No mode" --repo sample --reason "needs a call" --mode close \
    --text-file "$home/body.txt" --option "A" --option "B" 2>&1); then
    fail "ask accepted an unknown mode"
  fi

  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 2 \
    --task idle-call --title "Idle call" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "A" --recommended --option "B" >/dev/null \
    || fail "ask refused a done-mode choice"
  jq -e '.decision.mode == "done"' "$(payload_of "$home" answer 2)" >/dev/null \
    || fail "--mode done must reach the decision block"

  # A held, queued ship task has no worker metadata yet and must stay open.
  (cd "$home" && PATH="$home/fakebin:$BASE_PATH" tasks-axi add queued-ship "Queued ship" --repo sample >/dev/null) \
    || fail "could not create the queued ship task"
  [ ! -e "$home/state/queued-ship.meta" ] || fail "fixture must have no worker metadata"
  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 3 \
    --task queued-ship --reason "build waits on a call" --mode release \
    --text-file "$home/body.txt" --option "North" --recommended --option "South" >/dev/null \
    || fail "ask refused a release-mode choice on a queued ship"
  jq -e '.decision.mode == "release"' "$(payload_of "$home" answer 3)" >/dev/null \
    || fail "--mode release must reach the decision block"
  printf '%s\t%s\t%s\t%s\n' queued-ship "North" "1. North" release \
    | home_env "$home" "$ROOT/bin/fm-captain-hold.sh" answers --source "test button click" >/dev/null \
    || fail "recording the release answer failed"
  show=$(cd "$home" && PATH="$home/fakebin:$BASE_PATH" tasks-axi show queued-ship --full)
  assert_contains "$show" "state: queued" "a release answer must leave the queued ship open"
  assert_contains "$show" "held: no" "a release answer must lift the hold"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open queued-ship >/dev/null 2>&1; then
    fail "the hold must be lifted after a release answer"
  fi

  printf 'Pick for idle-leak.' > "$home/leak.txt"
  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 4 \
    --task idle-leak --title "Leaky" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/leak.txt" --option "A" --recommended --option "B" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "ask accepted text that names the task id"
  assert_contains "$out" "task id" "the refusal must say why"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open idle-leak >/dev/null 2>&1; then
    fail "a refused ask must not leave a hold behind"
  fi
  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 5 \
    --task idle-six --title "Six" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option a --option b --option c --option d --option e --option f 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "ask accepted six options"
  pass "2 --mode is required, release keeps a held queued ship open, and leaking text or too many options are refused before holding"
}

# --- 3. the emit guard ---

test_3_emit_refuses_a_choice_without_buttons() {
  local home=$TMP_ROOT/c3
  setup_home "$home"
  emit_text "$home" 1 "$CHOICE"
  [ "$RC" -ne 0 ] || fail "emit accepted a choice-shaped post without buttons"
  assert_contains "$OUT" "fm-ext-ask.sh" "the refusal must name fm-ext-ask"
  ls "$home"/state/ext-outbox/*.answer.1.json >/dev/null 2>&1 && fail "a refused choice must publish nothing"

  emit_text "$home" 2 $'Pick one of these:\nA1. keep it\nB2. drop it'
  [ "$RC" -ne 0 ] || fail "emit accepted coded option lines with a cue"
  emit_text "$home" 3 $'Reply to this with the code.'
  [ "$RC" -ne 0 ] || fail "emit accepted a bare reply-with-the-code line"
  pass "3 emit refuses a choice-shaped post without a decision file and names fm-ext-ask"
}

test_4_no_buttons_posts_a_deliberate_plain_list() {
  local home=$TMP_ROOT/c4
  setup_home "$home"
  emit_text "$home" 1 "$STATUS_LIST"
  [ "$RC" -ne 0 ] || fail "a status list with a reply cue should be refused without --no-buttons"
  emit_text "$home" 2 "$STATUS_LIST" --no-buttons "status list, not a choice"
  [ "$RC" -eq 0 ] || fail "--no-buttons must let the list through: $OUT"
  jq -e '.no_buttons_reason == "status list, not a choice" and (has("decision") | not)' \
    "$(payload_of "$home" answer 2)" >/dev/null || fail "the reason was not recorded in the payload"
  emit_text "$home" 3 "$STATUS_LIST" --no-buttons ""
  [ "$RC" -ne 0 ] || fail "--no-buttons needs a reason"
  emit_text "$home" 4 "$STATUS_LIST" --no-buttons "x" --decision-file "$home/none.json"
  [ "$RC" -ne 0 ] || fail "--no-buttons must not combine with a decision file"
  pass "4 --no-buttons posts a plain list and records its reason"
}

test_5_ordinary_text_is_unaffected() {
  local home=$TMP_ROOT/c5 text generation=0
  setup_home "$home"
  for text in \
    $'Two jobs are running.\n1. Ingest finished\n2. Eval running\nThe report lands tonight.' \
    'All 12 tests passed. 5 files changed, 3 added.' \
    'Say all 3 tests passed' \
    'PR 562 merged; 3 of 5 cases pass' \
    'steps 1, 2 and 3 are done' \
    $'Options:\n1. Only one possible route.' \
    $'1. First finding\n2. Second finding'; do
    generation=$((generation + 1))
    emit_text "$home" "$generation" "$text"
    [ "$RC" -eq 0 ] || fail "ordinary text triggered the choice guard: $text: $OUT"
  done
  jq -e 'has("no_buttons_reason") | not' "$(payload_of "$home" answer 1)" >/dev/null \
    || fail "a normal post must not carry a no-buttons reason"
  pass "5 status prose and numbered lists without a choice cue or heading post unchanged"
}

test_6_choice_with_a_decision_file_is_unaffected() {
  local home=$TMP_ROOT/c6
  setup_home "$home"
  fm_write_meta "$home/state/$TASK.meta" "window=sess:fm-$TASK" "kind=ship"
  printf 'needs-decision [key=route]: pick a route\n' >> "$home/state/$TASK.status"
  printf '{"key":"key:%s:route","options":[{"label":"North"},{"label":"South"}]}' "$TASK" > "$home/decision.json"
  emit_text "$home" 1 "$CHOICE" --decision-file "$home/decision.json"
  [ "$RC" -eq 0 ] || fail "a choice with a decision file must post: $OUT"
  jq -e '.decision.options | length == 2' "$(payload_of "$home" answer 1)" >/dev/null \
    || fail "the decision block is missing"
  pass "6 a choice posted with a decision file is unaffected by the guard"
}

test_7_settled_ask_retries_preserve_state() {
  local home=$TMP_ROOT/c7 kind mode task generation=0 slug payload out rc
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 7 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh gh-axi
  printf 'Captain, pick a route.' > "$home/body.txt"
  for kind in answer followup final; do
    for mode in "done" release; do
      generation=$((generation + 1))
      task="retry-$kind-$mode"
      slug=$(home_env "$home" "$ASK" --request-id "$RID" --kind "$kind" --generation "$generation" \
        --task "$task" --title "Pick route" --repo sample --reason "needs a call" --mode "$mode" \
        --text-file "$home/body.txt" --option "North" --recommended --option "South") || fail "initial $kind/$mode ask failed"
      payload=$(payload_of "$home" "$kind" "$generation")
      printf '%s\t%s\t%s\t%s\n' "$task" "North" "1. North" "$mode" \
        | home_env "$home" "$ROOT/bin/fm-captain-hold.sh" answers --source "test button click" >/dev/null \
        || fail "settling $kind/$mode failed"
      cp "$home/data/backlog.md" "$home/backlog-before"
      cp "$payload" "$home/payload-before"
      out=$(home_env "$home" "$ASK" --request-id "$RID" --kind "$kind" --generation "$generation" \
        --task "$task" --reason "retry pending" --mode "$mode" --text-file "$home/body.txt" \
        --option "North" --recommended --option "South") || fail "payload retry of $kind/$mode failed"
      [ "$out" = "$slug" ] || fail "payload retry changed slug"
      cmp "$payload" "$home/payload-before" || fail "retry changed the existing payload"
      cmp "$home/data/backlog.md" "$home/backlog-before" || fail "payload retry mutated the settled task"
      printf '{}\n' > "${payload%.json}.posting"
      chmod 600 "${payload%.json}.posting"
      out=$(home_env "$home" "$ASK" --request-id "$RID" --kind "$kind" --generation "$generation" \
        --task "$task" --reason "retry pending" --mode "$mode" --text-file "$home/body.txt" \
        --option "North" --recommended --option "South" 2>&1)
      rc=$?
      [ "$rc" -ne 0 ] || fail "mid-delivery $kind/$mode retry succeeded"
      assert_contains "$out" "mid-delivery" "retry must preserve emit's posting refusal"
      cmp "$home/data/backlog.md" "$home/backlog-before" || fail "posting retry mutated the settled task"
      rm "$payload"
      if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind "$kind" --generation "$generation" \
        --task "$task" --reason "retry pending" --mode "$mode" --text-file "$home/body.txt" \
        --option "North" --recommended --option "South" 2>&1); then
        fail "posting-only $kind/$mode retry succeeded"
      fi
      assert_contains "$out" "mid-delivery" "posting-only retry must preserve emit's refusal"
      cmp "$home/data/backlog.md" "$home/backlog-before" || fail "posting-only retry mutated the settled task"
      printf '{}\n' > "${payload%.json}.receipt.json"
      chmod 600 "${payload%.json}.receipt.json"
      out=$(home_env "$home" "$ASK" --request-id "$RID" --kind "$kind" --generation "$generation" \
        --task "$task" --reason "retry pending" --mode "$mode" --text-file "$home/body.txt" \
        --option "North" --recommended --option "South") || fail "receipt must beat posting for $kind/$mode"
      [ "$out" = "$slug" ] || fail "receipt retry changed slug"
      cmp "$home/data/backlog.md" "$home/backlog-before" || fail "receipt retry mutated the settled task"
      [ ! -e "$payload" ] || fail "receipt retry republished the ask"
      rm "${payload%.json}.posting"
      home_env "$home" "$ASK" --request-id "$RID" --kind "$kind" --generation "$generation" \
        --task "$task" --reason "retry pending" --mode "$mode" --text-file "$home/body.txt" \
        --option "North" --recommended --option "South" >/dev/null || fail "receipt-only retry failed"
      cmp "$home/data/backlog.md" "$home/backlog-before" || fail "receipt-only retry mutated the settled task"
    done
  done
  pass "7 settled asks preserve task state across payload, posting, and receipt retries"
}

test_8_choice_cues_match_whole_words() {
  local home=$TMP_ROOT/c8 text generation=0
  setup_home "$home"
  for text in \
    $'1. Build passed\n2. Tests passed\nI will send the report after optional checks finish.' \
    $'1. Build passed\n2. Tests passed\nThe types of options are documented.' \
    $'1. Build passed\n2. Tests passed\nWe will send the decoded report.' \
    $'1. Build passed\n2. Tests passed\nWe will send the renumbered report.' \
    'Reply with the newsletter attached.' \
    'Reply without the number.' \
    'Preply with the number.' \
    'Reply using the codeset.' \
    $'1. Build passed\n2. Tests passed\nSend the choicescript tomorrow.' \
    $'1. Build passed\n2. Tests passed\nWhich ones passed?'; do
    generation=$((generation + 1))
    emit_text "$home" "$generation" "$text"
    [ "$RC" -eq 0 ] || fail "ordinary words triggered the choice guard: $text: $OUT"
  done
  for text in \
    $'1. North\n2. South\nSend an OPTION.' \
    $'1. North\n2. South\nWhich option?' \
    $'1. North\n2. South\nWhich options?' \
    $'1. North\n2. South\nChoose one.' \
    'Reply using a LETTER.' \
    'Reply with the code.'; do
    generation=$((generation + 1))
    emit_text "$home" "$generation" "$text"
    [ "$RC" -ne 0 ] || fail "whole-word choice cue bypassed the guard: $text"
    assert_contains "$OUT" "fm-ext-ask.sh" "choice refusal must name ask"
  done
  pass "8 cue verbs and nouns match whole words while genuine choices remain guarded"
}

test_9_plural_choice_cues_require_buttons() {
  local home=$TMP_ROOT/c9 kind noun cue text out rc generation=0
  setup_home "$home"
  for kind in answer followup final; do
    for noun in options choices numbers codes letters; do
      for cue in "Choose from these $noun:" "Reply using the $noun." "Reply with the $noun."; do
        generation=$((generation + 1))
        case "$cue" in
          Choose*) text=$(printf '%s\n1. Merge\n2. Hold' "$cue") ;;
          *) text=$cue ;;
        esac
        printf '%s\nAye, captain.' "$text" > "$home/post.txt"
        out=$(home_env "$home" "$EMIT" --request-id "$RID" --kind "$kind" --generation "$generation" \
          --text-file "$home/post.txt" 2>&1)
        rc=$?
        [ "$rc" -ne 0 ] || fail "plural $kind choice bypassed the guard: $text"
        assert_contains "$out" "fm-ext-ask.sh" "plural choice refusal must name ask"
        if compgen -G "$home/state/ext-outbox/*.$kind.$generation.json" >/dev/null; then
          fail "refused plural choice published a payload"
        fi
      done
    done
  done
  pass "9 plural options, choices, numbers, codes, and letters require buttons for every guarded post kind"
}

test_10_digit_choice_cues_and_headings_require_buttons() {
  local home=$TMP_ROOT/c10 text generation=0
  setup_home "$home"
  for text in \
    $'Options:\n1. **Restart only the eval service on today\'s production build** ... (Recommended)\n2. Report only the search-only retrieval scores we already have ...\n3. Wait until tomorrow.\n\nReply 1, 2 or 3.' \
    $'Options:\n1. Keep them here (recommended, already running).\n2. Keep them here, but run their heavier live tests ...\n3. Fix the Boat second mate first ...\n\nReply 2 or 3 if you want either. 1 needs nothing.' \
    $'**Your call:**\n1. Restart the service.\n2. Wait until tomorrow.\n3. Skip this change.' \
    $'1. North\n2. South\nReply 1, 2 or 3.' \
    $'1. North\n2. South\nPick 2 or 3.' \
    $'1. North\n2. South\nChoose 1/2.' \
    $'1. North\n2. South\nSelect 1 or 2.' \
    $'1. North\n2. South\nSay 1 or 2.' \
    'Reply 1 or 2.'; do
    generation=$((generation + 1))
    emit_text "$home" "$generation" "$text"
    [ "$RC" -ne 0 ] || fail "choice escaped without buttons: $text"
    assert_contains "$OUT" "fm-ext-ask.sh" "choice refusal must name ask"
    emit_text "$home" "$generation" "$text" --no-buttons "deliberate plain choice list"
    [ "$RC" -eq 0 ] || fail "--no-buttons did not allow a deliberate plain list: $OUT"
    jq -e '.no_buttons_reason == "deliberate plain choice list"' \
      "$(payload_of "$home" answer "$generation")" >/dev/null \
      || fail "--no-buttons reason was not recorded for: $text"
  done
  pass "10 digit choice cues and choice headings require buttons unless --no-buttons is explicit"
}

test_11_bold_headings_allow_colons_inside_or_outside() {
  local home=$TMP_ROOT/c11 kind heading marker title text out rc generation=0
  setup_home "$home"
  for kind in answer followup final; do
    for heading in Option Options 'Your call' Choose; do
      for marker in '**' '__'; do
        for title in "$marker$heading:$marker" "$marker$heading$marker:" "$marker$heading$marker"; do
          generation=$((generation + 1))
          text=$(printf '%s\n1. North\n2. South' "$title")
          printf '%s\nAye, captain.' "$text" > "$home/post.txt"
          out=$(home_env "$home" "$EMIT" --request-id "$RID" --kind "$kind" --generation "$generation" \
            --text-file "$home/post.txt" 2>&1)
          rc=$?
          [ "$rc" -ne 0 ] || fail "$kind choice bypassed the guard: $title"
          assert_contains "$out" "fm-ext-ask.sh" "heading refusal must name ask"
          if compgen -G "$home/state/ext-outbox/*.$kind.$generation.json" >/dev/null; then
            fail "refused heading choice published a payload"
          fi
          out=$(home_env "$home" "$EMIT" --request-id "$RID" --kind "$kind" --generation "$generation" \
            --thread-state none --text-file "$home/post.txt" --no-buttons 'deliberate plain choice list' 2>&1)
          rc=$?
          [ "$rc" -eq 0 ] || fail "--no-buttons refused $title: $out"
          jq -e '.no_buttons_reason == "deliberate plain choice list"' \
            "$(payload_of "$home" "$kind" "$generation")" >/dev/null \
            || fail "heading escape reason was not recorded"
        done
      done
    done
  done
  pass "11 bold choice headings require buttons with colons inside, outside, or omitted"
}

test_12_force_push_flags_require_confirmation() {
  local home=$TMP_ROOT/c12 generation=0 label expected recommended
  setup_home "$home"
  fm_write_meta "$home/state/$TASK.meta" "window=sess:fm-$TASK" "kind=ship"
  printf 'needs-decision [key=route]: pick a route\n' >> "$home/state/$TASK.status"
  for label in 'git push -f' 'Push main --force' 'git push origin main -f' \
    'git push --force origin main' 'git push origin main --force-with-lease' \
    'git push origin main --force-with-lease=main:abc' 'Force-push main' \
    'git push -uf origin main' 'git push -fu origin main' 'git push -foo' \
    'git push origin main -qvf' 'git push -4f origin main' \
    'git push origin +HEAD:main' 'git push origin +main' 'git push origin +:' \
    'git push -d origin old' 'git push origin -d old' 'git push -qd origin old' \
    'git push -dq origin old' 'git push origin :old' 'git push origin :refs/heads/old' \
    'git push --mirror origin' 'git push origin --mirror' \
    'git push --prune origin' 'git push origin --prune' \
    'git push' 'Push main' 'git push origin main' 'git push --follow-tags' \
    'git push --forceful' 'git push -u origin main' 'git push -ofast' \
    'git push origin HEAD:main' 'git push origin :' 'git push origin --no-prune' \
    'git push origin --no-mirror' 'git push -o debug origin main'; do
    case "$label" in
      'git push'|'Push main'|'git push origin main'|'git push --follow-tags'|'git push --forceful'|'git push -u origin main'|'git push -ofast') expected=false ;;
      'git push origin HEAD:main'|'git push origin :'|'git push origin --no-prune'|'git push origin --no-mirror'|'git push -o debug origin main') expected=false ;;
      *) expected=true ;;
    esac
    for recommended in false true; do
      generation=$((generation + 1))
      jq -n --arg key "key:$TASK:route" --arg option_label "$label" --argjson recommended "$recommended" \
        '{key:$key, options:[{label:$option_label, confirm:false, recommended:$recommended}]}' > "$home/decision.json"
      emit_text "$home" "$generation" 'Choose the push action.' --decision-file "$home/decision.json"
      [ "$RC" -eq 0 ] || fail "emit refused $label: $OUT"
      jq -e --argjson expected "$expected" '.decision.options[0].confirm == $expected' \
        "$(payload_of "$home" answer "$generation")" >/dev/null \
        || fail "wrong confirmation for $label (recommended=$recommended)"
    done
  done
  pass "12 force-push flags confirm with intervening targets while ordinary pushes take one click"
}

# --- 12b. confirmation keywords match whole words and skip narrow negation ---
#
# "kill" inside "skill" is not a kill, billing and budget move no money, and a
# keyword directly governed by don't/do not/never/no/keep is a safe choice.
# Deletion, discard, erasure, force-push, credentials, money, and kill still
# confirm, including their -ed and -ing forms. The pattern comment in bin/fm-ext-lib.sh owns the exact rule.

test_12b_confirm_keywords_match_whole_words_and_skip_negation() {
  local home=$TMP_ROOT/c12b generation=0 label expected
  setup_home "$home"
  fm_write_meta "$home/state/$TASK.meta" "window=sess:fm-$TASK" "kind=ship"
  printf 'needs-decision [key=route]: pick a route\n' >> "$home/state/$TASK.status"
  while IFS=$'\t' read -r expected label; do
    generation=$((generation + 1))
    jq -n --arg key "key:$TASK:route" --arg option_label "$label" \
      '{key:$key, options:[{label:$option_label, confirm:false, recommended:false}]}' > "$home/decision.json"
    emit_text "$home" "$generation" 'Choose the action.' --decision-file "$home/decision.json"
    [ "$RC" -eq 0 ] || fail "emit refused $label: $OUT"
    jq -e --argjson expected "$expected" '.decision.options[0].confirm == $expected' \
      "$(payload_of "$home" answer "$generation")" >/dev/null \
      || fail "wrong confirmation for $label (expected $expected)"
  done <<'LIST'
false	B: Skill only
false	C: accept empty further-skills
false	Skill only, no weekly
false	A: Skill + weekly digest
false	A: keep legacy run for skills
false	Don't delete
false	Keep it, don't delete
false	Do not delete the backups
false	Never delete the backups
false	No delete of the backups
false	Don't force-push the branch
false	A: I'll check billing, then retry
false	A: raise the budget
false	Skill
false	Skills
false	Keep the backups
false	No tokens
false	A: keep tokenizer settings
true	Delete exactly these 14
true	B: delete the image
true	Delete image, close lane
true	⭐ A + B: remove these 2 backups and 9 images
true	Reopen + delete comments
true	Discard the copy
true	A: keys on erase run only
true	Force-push the branch
true	git push --force
true	Rotate the API key
true	Rotate credentials
true	Pay the invoice
true	Kill the run
true	Revoke the token
true	Don't delete the old logs; delete the new ones
true	Proceed with force-pushing main
true	Dropping the prod table
true	Resetting the branch to origin
true	Destroying the bucket
true	Killing the run
true	Deleted rows stay gone
true	Refunding the order
true	Dropped the stale cache
true	Force-pushed the branch
true	Wiping the disk
true	Purging old images
true	Revoking the token
true	Keep deleting old backups
true	Keep wiping the cache
true	Keep dropping stale tables
true	Keep revoking tokens
true	Keep tearing down old stacks
true	Set NPM_TOKEN
true	Replace DISCORD_BOT_TOKEN
true	Update client_secret
true	Paste access_token
true	Rotate the api_key
true	Rotate the API-key
LIST
  pass "12b confirmation keywords match whole words and skip narrow negation"
}

# --- 13. --free-text asks a question in words and records a decision --------
#
# A question with no option list records the same captain-call decision, so
# the thread keeps its needs-you marker until the answer reaches the ledger.
# Its post carries no numbered options, and mixing options into it is refused
# before anything is held.

test_13_free_text_asks_a_question_without_buttons() {
  local home=$TMP_ROOT/c13 TASK=route-question payload out long_task
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 13 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh gh-axi
  printf 'Captain, which cutover window do you want?' > "$home/body.txt"
  printf 'The migration can run Tuesday or Thursday night.' > "$home/explanation.txt"
  if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 1 \
    --task "$TASK" --reason "cutover window pending" --mode "done" \
    --text-file "$home/body.txt" --option "Tuesday" --free-text 2>&1); then
    fail "--free-text must refuse an --option"
  fi
  assert_contains "$out" "no --option" "the free-text refusal must name the excluded flag"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open "$TASK" >/dev/null 2>&1; then
    fail "a refused free-text ask must not hold the call"
  fi
  printf '%s\n' '1. Tuesday' 'Reply with the number.' > "$home/choice.txt"
  if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 1 \
    --task "$TASK" --title "Cutover window" --repo sample --reason "cutover window pending" --mode "done" \
    --text-file "$home/body.txt" --explanation-file "$home/choice.txt" --free-text 2>&1); then
    fail "--free-text must refuse a choice embedded in the explanation"
  fi
  assert_contains "$out" "cannot offer a choice" "the free-text refusal must name the detected choice"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open "$TASK" >/dev/null 2>&1; then
    fail "a refused choice must not leave a captain hold"
  fi
  home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 1 \
    --task "$TASK" --title "Cutover window" --repo sample --reason "cutover window pending" --mode "done" \
    --text-file "$home/body.txt" --explanation-file "$home/explanation.txt" --free-text \
    || fail "--free-text refused a valid question"
  home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open "$TASK" >/dev/null \
    || fail "the free-text question must hold its call"
  payload=$(payload_of "$home" followup 1)
  jq -e '.thread_state == "needs-you" and .decision.options == []
    and .decision.sections == {
      "question":"Captain, which cutover window do you want?",
      "explanation":"The migration can run Tuesday or Thursday night.",
      "options":"",
      "cue":"Reply here with your answer.",
      "structured":true
    }' "$payload" >/dev/null \
    || fail "wrong free-text decision block: $(jq -c .decision "$payload")"
  if jq -r '.text' "$payload" | grep -qE '^[0-9]+\. '; then
    fail "a free-text question must carry no option lines"
  fi
  jq -e '.text | endswith("Reply here with your answer.")' "$payload" >/dev/null \
    || fail "the free-text cue must ask for a written answer"
  if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 2 \
    --task answer --title "Cutover window" --repo sample --reason "cutover window pending" --mode "done" \
    --text-file "$home/body.txt" --free-text 2>&1); then
    fail "an ask must refuse a cue that exposes its task id"
  fi
  assert_contains "$out" "must not name the task id" "the assembled cue must pass the public body check"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open answer >/dev/null 2>&1; then
    fail "a refused cue must leave no captain hold"
  fi
  printf -v long_task 'route-%084d' 0
  if out=$(home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 2 \
    --task "$long_task" --title "Cutover window" --repo sample --reason "cutover window pending" --mode "done" \
    --text-file "$home/body.txt" --option "Tuesday" 2>&1); then
    fail "a choice must refuse a key that does not fit a component id"
  fi
  assert_contains "$out" "too long for a Discord button" "the component limit must apply to choices"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open "$long_task" >/dev/null 2>&1; then
    fail "a refused component id must leave no captain hold"
  fi
  home_env "$home" "$ASK" --request-id "$RID" --kind followup --generation 2 \
    --task "$long_task" --title "Cutover window" --repo sample --reason "cutover window pending" --mode "done" \
    --text-file "$home/body.txt" --free-text >/dev/null \
    || fail "a buttonless ask must accept a valid task id beyond the component limit"
  jq -e --arg key "hold:$long_task" '.decision.key == $key and .decision.options == []' \
    "$(payload_of "$home" followup 2)" >/dev/null || fail "the long free-text key must be published"
  pass "13 --free-text asks a question without buttons"
}

# Every choice post carries the captain's two standing options unless the ask
# opts out, a duplicate label is not repeated, and a post whose own options
# leave no room for the pair is refused before any hold.
test_14_standard_defer_and_abandon_options() {
  local home=$TMP_ROOT/c14 payload out rc
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 14 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh gh-axi
  printf 'Captain, pick one.' > "$home/body.txt"

  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 1 \
    --task standard-call --title "Standard call" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Proceed" >/dev/null \
    || fail "an ask with the default standard options was refused"
  payload=$(payload_of "$home" answer 1)
  jq -e '([.decision.options[].label] == ["Proceed","Save and defer","Abandon"])
    and ([.decision.options[] | has("recommended")] | all(. == false))
    and ([.decision.options[].confirm] | all(. == false))' "$payload" >/dev/null \
    || fail "the standard options were missing, starred, or confirmed: $(jq -c .decision.options "$payload")"
  jq -e '.decision.sections.options == "1. Proceed\n2. Save and defer\n3. Abandon"' "$payload" >/dev/null \
    || fail "the numbered text did not list the standard options in button order"

  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 2 \
    --task opt-out-call --title "Opt-out call" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Proceed" --no-standard-options >/dev/null \
    || fail "an ask with --no-standard-options was refused"
  jq -e '([.decision.options[].label] == ["Proceed"])' "$(payload_of "$home" answer 2)" >/dev/null \
    || fail "--no-standard-options did not omit the pair"

  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 3 \
    --task duplicate-call --title "Duplicate call" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Abandon" --option "Proceed" --recommended >/dev/null \
    || fail "an ask that already named Abandon was refused"
  jq -e '([.decision.options[].label] | map(ascii_downcase) | length == (unique | length))
    and ([.decision.options[].label] == ["Abandon","⭐ Proceed","Save and defer"])' \
    "$(payload_of "$home" answer 3)" >/dev/null \
    || fail "an existing Abandon option was duplicated or reordered"

  # A caller label the answer matcher would claim, and a starred standard
  # label, are both refused before any hold: every button must be recordable.
  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 4 \
    --task defer-label --title "Defer label" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Defer" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an ask accepted an option label the standing-answer matcher claims"
  assert_contains "$out" "collides with a standing captain answer" "the collision refusal did not say why"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open defer-label >/dev/null 2>&1; then
    fail "a refused colliding label left a captain hold behind"
  fi
  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 5 \
    --task starred-standard --title "Starred standard" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Abandon" --recommended 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an ask accepted a recommended standard label"
  assert_contains "$out" "never recommended or confirmed" "the standard-label refusal did not say why"

  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 6 \
    --task full-row --title "Full row" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" \
    --option A --recommended --option B --option C --option D 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an ask whose own options leave no room for the pair was accepted"
  assert_contains "$out" "--no-standard-options" "the overflow refusal did not name the opt-out"
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open full-row >/dev/null 2>&1; then
    fail "a refused ask must not leave a captain hold behind"
  fi
  pass "14 every choice carries Save and defer and Abandon unless it opts out; collisions and overflow refuse first"
}


# --- 15. the confirmation click comes only from the one-way-door rule ---
#
# The captain's rule: a merge, deploy, tag, or release button takes one click.
# Asking for a confirmation on any label that is not a one-way door is refused
# by ask before any hold and by emit for a direct decision file, so nothing is
# posted; a one-way door still confirms, asked for or not.

test_15_confirm_comes_only_from_one_way_doors() {
  local home=$TMP_ROOT/c15 out rc payload generation=0 label
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 15 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh gh-axi
  printf 'Captain, pick one.' > "$home/body.txt"

  for label in "Merge PR 177" "Deploy to production" "Tag v1.2.0" "Release 2.0" "Hold"; do
    generation=$((generation + 1))
    out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation "$generation" \
      --task reversible-call --title "Reversible call" --repo sample --reason "needs a call" --mode "done" \
      --text-file "$home/body.txt" --option "$label" --recommended --confirm --option "Wait" 2>&1)
    rc=$?
    [ "$rc" -ne 0 ] || fail "ask accepted --confirm on '$label'"
    assert_contains "$out" "option '$label' may not ask for a confirmation click" \
      "the refusal for '$label' did not name the label"
    assert_contains "$out" "only a one-way door" "the refusal for '$label' did not name the rule"
  done
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open reversible-call >/dev/null 2>&1; then
    fail "a refused --confirm left a captain hold behind"
  fi
  [ -z "$(ls -A "$home/state/ext-outbox" 2>/dev/null)" ] || fail "a refused --confirm posted something"

  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 10 \
    --task one-way-call --title "One-way call" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Delete exactly these 14" --confirm \
    --option "Merge PR 177" --recommended --option "Merge and delete the old backups" --confirm \
    --merge-offer-override "this home has no such pull request" >/dev/null \
    || fail "ask refused --confirm on a one-way door, including one that also names a merge"
  payload=$(payload_of "$home" answer 10)
  jq -e '[.decision.options[] | .confirm] == [true,false,true,false,false]' "$payload" >/dev/null \
    || fail "one-way doors must confirm, asked for or not, and nothing else may: $(jq -c .decision.options "$payload")"
  home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation 11 \
    --task one-way-auto --title "One-way auto" --repo sample --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Deploy and drop the volume" --recommended --option "Hold" >/dev/null \
    || fail "ask refused a mixed deploy-and-destroy label"
  jq -e '[.decision.options[] | .confirm] == [true,false,false,false]' "$(payload_of "$home" answer 11)" >/dev/null \
    || fail "a label that names a deploy and a one-way door must confirm automatically"

  # A direct decision file is held to the same rule.
  fm_write_meta "$home/state/$TASK.meta" "window=sess:fm-$TASK" "kind=ship"
  printf 'needs-decision [key=route]: pick a route\n' >> "$home/state/$TASK.status"
  jq -n --arg key "key:$TASK:route" \
    '{key:$key, options:[{label:"Merge PR 177", confirm:true}, {label:"Hold"}]}' > "$home/decision.json"
  emit_text "$home" 12 'Choose the action.' --decision-file "$home/decision.json"
  [ "$RC" -ne 0 ] || fail "emit accepted a declared confirm on a merge label"
  assert_contains "$OUT" "option 'Merge PR 177' may not ask for a confirmation click" \
    "the emit refusal did not name the label"
  [ -z "$(ls "$home"/state/ext-outbox/*.answer.12.json 2>/dev/null)" ] \
    || fail "a refused decision file was posted"
  jq -n --arg key "key:$TASK:route" \
    '{key:$key, options:[{label:"Delete old dumps", confirm:true},
      {label:"Deploy and drop the volume", confirm:true}, {label:"Hold"}]}' > "$home/decision.json"
  emit_text "$home" 13 'Choose the action.' --decision-file "$home/decision.json"
  [ "$RC" -eq 0 ] || fail "emit refused a declared confirm on a one-way door: $OUT"
  jq -e '[.decision.options[] | .confirm] == [true,true,false]' "$(payload_of "$home" answer 13)" >/dev/null \
    || fail "a declared confirm on a one-way door, mixed or not, must still confirm"
  pass "15 the confirmation click comes only from one-way doors; merge, deploy, tag, and release refuse it"
}

# --- 16. text rules: no pipe table outside a fence, and "captain" ----------

test_16_pipe_tables_post_only_inside_a_code_fence() {
  local home=$TMP_ROOT/c16 table text generation=0
  setup_home "$home"
  table=$'| Lane | State |\n|------|:-----:|\n| A | green |'
  for text in \
    "$table" \
    $'Lane | State\n--- | ---\nA | green' \
    $'```\nplain block\n```\n'"$table" \
    $'```\nnever closed\n'"$table"; do
    generation=$((generation + 1))
    emit_text "$home" "$generation" "$text"
    [ "$RC" -ne 0 ] || fail "emit posted a pipe table outside a code fence: $text"
    assert_contains "$OUT" "put the table inside a \`\`\` code block" "the refusal must name the fix"
  done
  [ -z "$(ls -A "$home/state/ext-outbox" 2>/dev/null)" ] || fail "a refused table published a payload"
  for text in \
    $'Here it is:\n```\n'"$table"$'\n```' \
    $'Use a | b in the shell.\n---\nThat is all.' \
    '||a spoiler|| and a | pipe'; do
    generation=$((generation + 1))
    emit_text "$home" "$generation" "$text"
    [ "$RC" -eq 0 ] || fail "emit refused text with no bare pipe table: $text: $OUT"
  done
  jq -e --arg table "$table" '.text | contains($table)' "$(payload_of "$home" answer 5)" >/dev/null \
    || fail "the fenced table did not post unchanged"
  pass "16 a pipe table posts only inside a closed code fence"
}

test_17_authored_replies_must_say_captain() {
  local home=$TMP_ROOT/c17 kind out
  setup_home "$home"
  printf 'The build is green. The captaincy is unchanged.' > "$home/plain.txt"
  printf 'The build is green, CAPTAIN.' > "$home/named.txt"
  for kind in answer followup final; do
    if out=$(home_env "$home" "$EMIT" --request-id "$RID" --kind "$kind" --generation 1 \
      --thread-state none --text-file "$home/plain.txt" 2>&1); then
      fail "emit posted a $kind that never says captain"
    fi
    assert_contains "$out" 'never says "captain"' "the $kind refusal must say what is missing"
    home_env "$home" "$EMIT" --request-id "$RID" --kind "$kind" --generation 1 \
      --thread-state none --text-file "$home/named.txt" >/dev/null \
      || fail "emit refused a $kind that says captain"
  done
  home_env "$home" "$EMIT" --request-id "$RID" --kind ack --generation 1 \
    --text-file "$home/plain.txt" >/dev/null || fail "an ack is exempt from the captain rule"
  pass "17 answer, followup, and final must say captain, and ack is exempt"
}

# --- 18. a merge button only for a green pull request ----------------------
#
# gh is a stub: the shared merge-preflight responder answers the base-branch
# reads, with "build" as the one required check, and CHECKS holds the reported
# checks. Its log proves which repository was asked.

test_18_merge_options_need_a_green_pull_request() {
  local home=$TMP_ROOT/c18 out rc generation=0 checks want kind log
  command -v tasks-axi >/dev/null 2>&1 || { echo "skip: 18 needs tasks-axi for the captain-call board"; return 0; }
  BASE_PATH="$(dirname "$(command -v tasks-axi)"):$BASE_PATH"
  setup_home "$home"
  cp "$ROOT/.tasks.toml" "$home/.tasks.toml"
  mkdir -p "$home/data"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -sf "$(command -v tasks-axi)" "$home/fakebin/tasks-axi"
  fm_fake_exit0 "$home/fakebin" treehouse no-mistakes gh-axi
  cat > "$home/fakebin/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$home/gh.log"
bash "$ROOT/tests/fake-gh-merge-preflight.sh" "$(printf 'a%.0s' $(seq 40))" "\$@"
rc=\$?
[ "\$rc" -eq 99 ] || exit "\$rc"
[ "\$1 \$2" = "pr checks" ] || exit 1
cat "$home/checks.json"
SH
  chmod +x "$home/fakebin/gh"
  printf '{"name":"main","protected":true,"protection":{"required_status_checks":{"contexts":["build"],"checks":[]}}}' \
    > "$home/branch.json"
  export FM_TEST_GH_BRANCH_JSON="$home/branch.json"
  printf 'Captain, this one is ready.' > "$home/body.txt"

  # ask_merge <task> [extra ask args...]; sets out and rc.
  ask_merge() {
    local task=$1
    shift
    generation=$((generation + 1))
    out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation "$generation" \
      --task "$task" --title "Merge call" --reason "needs a call" --mode "done" \
      --text-file "$home/body.txt" --option "Merge PR 107" --recommended --option "Hold" "$@" 2>&1)
    rc=$?
  }

  while IFS='|' read -r checks want; do
    printf '%s' "$checks" > "$home/checks.json"
    ask_merge red-call --repo octo/widget
    [ "$rc" -ne 0 ] || fail "ask offered a merge that is not green: $checks"
    assert_contains "$out" "$want" "the refusal must name the problem"
    assert_contains "$out" "--merge-offer-override" "the refusal must name the override"
  done <<'LIST'
[{"name":"build","bucket":"pass"},{"name":"lint","bucket":"fail"}]|checks failed: lint
[{"name":"lint","bucket":"pass"}]|required checks have not reported: build
[{"name":"build","bucket":"pending"},{"name":"lint","bucket":"pass"}]|checks are still pending: build
[{"name":"build","bucket":"cancel"},{"name":"lint","bucket":"pass"}]|checks failed: build (required, cancelled)
[]|no checks have reported
not json|its checks could not be read
LIST
  if home_env "$home" "$ROOT/bin/fm-captain-hold.sh" open red-call >/dev/null 2>&1; then
    fail "a refused merge offer left a captain hold behind"
  fi
  [ -z "$(ls -A "$home/state/ext-outbox" 2>/dev/null)" ] || fail "a refused merge offer posted something"

  # A decision file handed straight to emit is held to the same rule.
  printf '[{"name":"build","bucket":"fail"}]' > "$home/checks.json"
  fm_write_meta "$home/state/$TASK.meta" "window=sess:fm-$TASK" "kind=ship" \
    "pr=https://github.com/octo/gadget/pull/9"
  printf 'needs-decision [key=route]: merge it?\n' >> "$home/state/$TASK.status"
  jq -n --arg key "key:$TASK:route" '{key:$key, options:[{label:"Merge 107 now"}, {label:"Hold"}]}' \
    > "$home/decision.json"
  : > "$home/gh.log"
  emit_text "$home" 50 'Choose the action.' --decision-file "$home/decision.json"
  [ "$RC" -ne 0 ] || fail "emit offered a red pull request from a decision file"
  assert_contains "$OUT" "PR 107 (octo/gadget): checks failed: build" "emit must read the task's own repository"

  # The logged override posts it, naming what was offered and why, unread.
  : > "$home/gh.log"
  ask_merge override-call --repo octo/widget --merge-offer-override "captain asked for it red"
  [ "$rc" -eq 0 ] || fail "the logged override was refused: $out"
  [ ! -s "$home/gh.log" ] || fail "an override must not need GitHub"
  log="$home/data/override-call/merge-offer-overrides.jsonl"
  jq -se --arg rid "$RID" 'length == 1 and .[0].schema == "fm-merge-offer-override.v1"
    and .[0].reason == "captain asked for it red" and .[0].request_id == $rid
    and (.[0].labels | index("Merge PR 107") != null)' "$log" >/dev/null \
    || fail "the override was not logged once with its reason: $(cat "$log" 2>&1)"
  ask_merge blank-call --repo octo/widget --merge-offer-override " "
  [ "$rc" -ne 0 ] || fail "a blank override reason was accepted"

  # Green posts, and a cancelled check that is not required only warns.
  printf '[{"name":"build","bucket":"pass"},{"name":"docs","bucket":"skipping"},{"name":"lint","bucket":"cancel"}]' \
    > "$home/checks.json"
  ask_merge green-call --repo octo/widget
  [ "$rc" -eq 0 ] || fail "ask refused a green pull request: $out"
  assert_contains "$out" "cancelled checks that are not required: lint" "the cancelled check must be reported"
  jq -e '.decision.options[0].label == "⭐ Merge PR 107"' "$(payload_of "$home" answer "$generation")" >/dev/null \
    || fail "the green merge button did not post"

  # Only the pull requests the label offers are read, not a "#N" it mentions.
  : > "$home/gh.log"
  ask_merge mention-call --repo octo/widget --option "Merge PR 5 after #12 lands" --option "Merge other/repo#388 and other/repo#389, PR other/repo#390 and 6" \
    --option "Merge https://github.com/third/app2/pull/77" --no-standard-options
  [ "$rc" -eq 0 ] || fail "ask refused labels naming green pull requests: $out"
  assert_grep "pr checks 5 --repo octo/widget" "$home/gh.log" "the offered PR 5 was not read"
  assert_grep "pr checks 388 --repo other/repo" "$home/gh.log" "PR 388 was not read from the repository its label names"
  assert_grep "pr checks 389 --repo other/repo" "$home/gh.log" "the second qualified PR 389 was not read from its repository"
  assert_grep "pr checks 390 --repo other/repo" "$home/gh.log" "a qualified PR after 'PR' was not read from its repository"
  assert_grep "pr checks 6 --repo octo/widget" "$home/gh.log" "a plain number beside a qualified one was not read from --repo"
  assert_grep "pr checks 77 --repo third/app2" "$home/gh.log" "PR 77 was not read from the repository its URL names"
  if grep -qE "pr checks (12|2) |pr checks (388|389|390|77) --repo octo/widget" "$home/gh.log"; then
    fail "a mentioned number was read, or a named PR was read from --repo: $(cat "$home/gh.log")"
  fi

  # A label that names its repository needs no other source of one.
  : > "$home/gh.log"
  generation=$((generation + 1))
  out=$(home_env "$home" "$ASK" --request-id "$RID" --kind answer --generation "$generation" \
    --task named-call --title "Merge call" --reason "needs a call" --mode "done" \
    --text-file "$home/body.txt" --option "Merge other/repo#388" --recommended --option "Hold" 2>&1) \
    || fail "ask refused a label that names its own repository: $out"
  assert_grep "pr checks 388 --repo other/repo" "$home/gh.log" "the named repository was not read"

  # --repo also takes a project cloned here; no known repository is refused.
  mkdir -p "$home/projects/widget-app"
  git -C "$home/projects/widget-app" init -q
  git -C "$home/projects/widget-app" remote add origin git@github.com:octo/widget-app.git
  : > "$home/gh.log"
  ask_merge project-call --repo widget-app
  [ "$rc" -eq 0 ] || fail "ask could not find a cloned project's repository: $out"
  assert_grep "pr checks 107 --repo octo/widget-app" "$home/gh.log" "the cloned project's repository was not read"
  ask_merge unknown-call
  [ "$rc" -ne 0 ] || fail "ask offered a merge in an unknown repository"
  assert_contains "$out" "pass --repo <owner>/<name>" "the refusal must name the missing flag"
  unset FM_TEST_GH_BRANCH_JSON
  pass "18 a merge option posts only for a green pull request, or with a logged override"
}

test_1_ask_holds_and_posts_buttons_in_text_order
test_2_mode_is_required_and_pre_hold_refusals
test_3_emit_refuses_a_choice_without_buttons
test_4_no_buttons_posts_a_deliberate_plain_list
test_5_ordinary_text_is_unaffected
test_6_choice_with_a_decision_file_is_unaffected
test_7_settled_ask_retries_preserve_state
test_8_choice_cues_match_whole_words
test_9_plural_choice_cues_require_buttons
test_10_digit_choice_cues_and_headings_require_buttons
test_11_bold_headings_allow_colons_inside_or_outside
test_12_force_push_flags_require_confirmation
test_12b_confirm_keywords_match_whole_words_and_skip_negation
test_13_free_text_asks_a_question_without_buttons
test_14_standard_defer_and_abandon_options
test_15_confirm_comes_only_from_one_way_doors
test_16_pipe_tables_post_only_inside_a_code_fence
test_17_authored_replies_must_say_captain
test_18_merge_options_need_a_green_pull_request
