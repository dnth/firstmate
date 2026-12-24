#!/usr/bin/env bash
# Behavior tests for one Discord thread per topic: the first reply to a
# top-level request creates a thread on its message, and every later reply for
# that request posts into the same thread.
#
# Hermetic: no Discord network, no real token, no gateway process. The poster's
# thread-create call and message sender are both injected; the intake half runs
# the real bin/fm-ext-intake.sh and bin/fm-ext-topic.sh against fixture homes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"
PYTHON_BIN=$(command -v python3) || fail "test needs python3"
PYTHON_DIR=$(dirname "$PYTHON_BIN")
BASE_PATH="$PYTHON_DIR:$BASE_PATH"
TMP_ROOT=$(fm_test_tmproot fm-ext-topic-threads)

INTAKE="$ROOT/bin/fm-ext-intake.sh"
EMIT="$ROOT/bin/fm-ext-emit.sh"
DECISION="$ROOT/bin/fm-ext-decision.sh"
OPEN="$ROOT/bin/fm-ext-open.sh"
OUTBOX="$ROOT/bin/fm-ext-outbox.sh"
LINK="$ROOT/bin/fm-ext-link.sh"
PLUGIN="$ROOT/contrib/hermes-gateway-firstmate-comms"

GUILD=111111111111111111
CHANNEL=222222222222222222
THREAD=333333333333333333
MESSAGE=444444444444444444
AUTHOR=555555555555555555
DENIED=666666666666666666
RID="discord:${GUILD}:${CHANNEL}:${CHANNEL}:${MESSAGE}"

expected_topic() {
  local minute=$(( ($1 >> 22) / 60000 + 1420070400000 / 60000 + 480 ))
  printf 'Firstmate request %02d:%02d' "$((minute / 60 % 24))" "$((minute % 60))"
}

setup_home() {
  local home=$1
  mkdir -p "$home/config"
  : > "$home/config/ext-bridge"
  printf '%s\n' "$CHANNEL" > "$home/config/ext-channel"
  printf 'test-secret\n' > "$home/config/ext-secret"
  chmod 600 "$home/config/ext-secret"
  printf '%s\n' "$GUILD:$CHANNEL:$AUTHOR" > "$home/config/ext-allowlist"
}

home_env() {
  local home=$1
  shift
  env -u TYPESAFE_API_KEY -u TYPESAFE_API_KEY_PRIVATE \
    PATH="$BASE_PATH" \
    FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" \
    "$@"
}

write_text() {
  local file=$1
  shift
  printf '%s' "$*" > "$file"
}

# intake_as <home> <text> <message> <thread> <origin> [invocation]: one request
# through the real intake; a slash request may carry its command as invoked.
intake_as() {
  local home=$1 text=$2 message=$3 thread=$4 origin=$5 invocation=${6:-} textfile
  local extra=()
  textfile="$home/text-$message.txt"
  write_text "$textfile" "$text"
  if [ -n "$invocation" ]; then
    write_text "$home/invocation-$message.txt" "$invocation"
    extra=(--invocation-file "$home/invocation-$message.txt")
  fi
  home_env "$home" "$INTAKE" \
    --request-id "discord:${GUILD}:${CHANNEL}:${thread}:${message}" \
    --guild-id "$GUILD" --channel-id "$CHANNEL" --thread-id "$thread" \
    --message-id "$message" --author "$AUTHOR" \
    --secret-file "$home/config/ext-secret" \
    --text-file "$textfile" --origin "$origin" "${extra[@]}"
}

slug_of() {
  printf '%s' "$1" | sha256sum 2>/dev/null | awk '{print $1}' \
    || printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
}

# Emit refuses a thread-creating reply without a title, but the poster still
# names a thread from the request text for a queued payload that carries none,
# as payloads queued before that refusal do. These tests exercise the poster,
# so an untitled emit publishes that legacy shape: it passes a stand-in title
# and strips it from the published payload.
LEGACY_TITLE="Legacy · untitled"
emit_reply() {
  local home=$1 arg payload tmp titled='' prev='' needs_you='' decision='' nobuttons=''
  shift
  for arg in "$@"; do
    [ "$arg" != --thread-title ] || titled=1
    [ "$arg" != --decision-file ] || decision=1
    [ "$arg" != --no-buttons ] || nobuttons=1
    [ "$prev" != --thread-state ] || [ "$arg" != needs-you ] || needs_you=1
    prev=$arg
  done
  # These tests post plain status and reminders, never a choice, so a
  # needs-you post carries emit's recorded no-buttons reason.
  if [ -n "$needs_you" ] && [ -z "$decision" ] && [ -z "$nobuttons" ]; then
    set -- "$@" --no-buttons 'plain status post, no choice'
  fi
  if [ -n "$titled" ]; then
    home_env "$home" "$EMIT" "$@"
    return
  fi
  home_env "$home" "$EMIT" "$@" --thread-title "$LEGACY_TITLE" || return
  for payload in "$home"/state/ext-outbox/*.json; do
    jq -e --arg t "$LEGACY_TITLE" '.thread_title == $t' "$payload" >/dev/null 2>&1 || continue
    tmp="$payload.legacy"
    if ! { jq -c 'del(.thread_title)' "$payload" > "$tmp" && chmod 600 "$tmp" && mv "$tmp" "$payload"; }; then
      fail "could not strip the stand-in title from $payload"
    fi
  done
}

emit_as() {
  local home=$1 rid=$2 kind=$3 generation=$4 text=$5 title=${6:-} state=${7:-} retitle=${8:-} textfile
  local args=()
  textfile="$home/emit-$generation-$kind.txt"
  write_text "$textfile" "$text Aye, captain."
  args=(--request-id "$rid" --kind "$kind" --generation "$generation" --text-file "$textfile")
  [ -z "$title" ] || args+=(--thread-title "$title")
  # Emit requires an explicit state on every answer and final.
  case "$state:$kind" in :answer|:final) state=none ;; esac
  [ -z "$state" ] || args+=(--thread-state "$state")
  [ -z "$retitle" ] || args+=(--thread-retitle "$retitle")
  emit_reply "$home" "${args[@]}"
}

# The stand-in Discord edge for titles. An extra {"kind":"actual",
# "thread_id":...,"name":...} argument is the name Discord really shows for
# that thread (a manual rename); without one Discord shows the recorded name.
# {"kind":"rename-fail","outcome":"transient"|"permanent"} makes every rename
# fail with that classified outcome. After delivery the title worker runs and
# the reconciler takes one pass; every call advances a per-home fake clock past
# the reconciler's ten-minute pace, so each step may change the title once.
TITLE_EDGE=$(cat <<'PY'
import io, json, os, sys, threading, time
from types import SimpleNamespace
from unittest.mock import patch
from pathlib import Path
sys.path.insert(0, os.environ["PYTHONPATH"])
import outbox_poster
import thread_title
home = Path(sys.argv[1])
os.environ["FM_HOME"] = str(home)
extra = [json.loads(a) for a in sys.argv[2:]]
actual = {item["thread_id"]: item["name"] for item in extra if item.get("kind") == "actual"}
failing = [item["outcome"] for item in extra if item.get("kind") == "rename-fail"]
renames = []
def snowflake():
    # A real-looking Discord id, so its embedded time is this moment.
    snowflake.seq = getattr(snowflake, "seq", 0) + 1
    return str(((int(time.time() * 1000) - 1420070400000) << 22) + snowflake.seq)
clock_file = home / "fake-clock"
now = max(time.time(), float(clock_file.read_text()) if clock_file.exists() else 0) + thread_title.PACE_SECS + 1
clock_file.write_text(str(now))
publish = [item["file"] for item in extra if item.get("kind") == "post-after-ledger-read"]
def fake_rename(thread_id, name):
    if failing:
        raise outbox_poster.DiscordSendError(failing[0], "discord HTTP 500" if failing[0] == "transient"
                                             else "discord HTTP 403", 500 if failing[0] == "transient" else 403)
    renames.append({"rename": [thread_id, name]})
    actual[thread_id] = name
    return {}

decision_threads = outbox_poster.decision_threads
def read_decisions(home, thread_id=""):
    summary = decision_threads(home, thread_id)
    if thread_id and publish:
        file = home / "state" / "ext-outbox" / publish.pop()
        result = outbox_poster.deliver_one(file, home=home, react=lambda *args: None,
                                           send=lambda payload: {"discord_message_id": snowflake()})
        assert result == "sent", result
    return summary

outbox_poster.decision_threads = read_decisions

def fake_read(thread_id):
    if thread_id in actual:
        return actual[thread_id]
    return outbox_poster.load_thread_record_by_id(thread_id, home).get("topic_name", "")
outbox_poster.discord_thread_name = fake_read
if any(item["kind"] == "decision-ledger-offline" for item in extra):
    outbox_poster._decision_cli = lambda: home / "missing-decision-cli"
def settle_titles():
    # The title worker finishes, the decision-post sweep settles closed posts
    # and marks threads whose decisions changed, the safety sweep marks every
    # thread, and the reconciler takes its loop passes at the fake time until
    # nothing it can write now is left due.
    with patch.object(thread_title, "time", SimpleNamespace(time=lambda: now)):
        for sweep in (True, False):
            for worker in threading.enumerate():
                if worker.name == "fm-ext-autoname":
                    worker.join(timeout=60)
            if sweep:
                try:  # the gateway's step runner logs and carries on
                    outbox_poster.reconcile_decision_posts(home, full=True, edit=lambda *args: None)
                except Exception as err:
                    print(f"decision sweep skipped: {err}", file=sys.stderr)
            outbox_poster.sweep_thread_titles(home)
            if sweep:
                thread_title.safety_sweep(home)
            thread_title.run_due(home, rename=fake_rename, read_thread=fake_read)
PY
)

# A reply Discord accepted, recorded as the poster records it (chunk progress
# with the reply's own thread state and retitle), plus one reconciler pass as
# the gateway runs it while judging is off, on the same per-home fake clock as
# deliver. Discord shows the last title Firstmate wrote unless read_thread
# says otherwise.
cat > "$TMP_ROOT/title_helper.py" <<'PY'
import json, time
from types import SimpleNamespace
from unittest.mock import patch
import outbox_poster as poster
import thread_title as title

_seq = [0]


def apply_reply(payload, thread_id, home, rename_thread=None, read_thread=None, thread_owner=None):
    target = poster.title_thread_for(payload, thread_id, home)
    if not target:
        return "skipped"
    _seq[0] += 1
    message_id = str(((int(time.time() * 1000) - 1420070400000) << 22) + _seq[0])
    path = home / "state" / "ext-outbox" / f"applied-{message_id}.progress.json"
    path.write_text(json.dumps({
        "request_id": payload.get("request_id") or "", "total": 1, "posted_count": 1, "inflight": None,
        "discord_message_ids": [message_id], "topic_thread_id": target,
        "title_input": {"state": payload.get("thread_state") or "",
                        "retitle": payload.get("thread_retitle") or ""}}))
    clock_file = home / "fake-clock"
    now = max(time.time(), float(clock_file.read_text()) if clock_file.exists() else 0) + title.PACE_SECS + 1
    clock_file.write_text(str(now))

    def rename(tid, name):
        result = (rename_thread or (lambda *args: None))(tid, name)
        return result if isinstance(result, dict) else {}

    def recorded(tid):
        return poster.load_thread_record_by_id(tid, home).get("topic_name", "")

    with patch.object(title, "time", SimpleNamespace(time=lambda: now)):
        return title.reconcile(home, target, judging="off", rename=rename,
                               read_thread=read_thread or recorded, thread_owner=thread_owner)
PY

deliver() {
  local home=$1
  shift
  home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" -c "$TITLE_EDGE"'
threads = {item["request"]: item for item in extra if item.get("kind") == "thread"}
sends = []
def fake_create(payload, name):
    item = threads.get(payload["request_id"], {})
    if item.get("fail"):
        raise RuntimeError("discord refused the thread create")
    tid = item.get("thread_id", "777777777777777777")
    sends.append({"create": [payload["channel_id"], payload["message_id"], name]})
    return {"ok": True, "thread_id": tid}
posted = []
def send(payload):
    posted.append({"thread": payload["thread_id"], "text": payload["text"]})
    return {"ok": True, "discord_message_id": snowflake()}
if any(item["kind"] == "discord-http" for item in extra):
    os.environ["DISCORD_BOT_TOKEN"] = "fixture-token"
    bot_id = "888888888888888888"
    outbox_poster.decisions.buttons_ready = lambda user_id: user_id == bot_id

    def respond(request, timeout):
        if request.full_url.endswith("/users/@me") and request.get_method() == "GET":
            return io.BytesIO(json.dumps({"id": bot_id}).encode())
        assert request.get_method() == "POST" and request.full_url.endswith("/messages"), request
        body = json.loads(request.data)
        thread_id = request.full_url.split("/")[-2]
        posted.append({"thread": thread_id, "text": body["content"]})
        print("discord-post=%s" % json.dumps(body, ensure_ascii=False))
        return io.BytesIO(json.dumps({"id": snowflake(), "channel_id": thread_id}).encode())

    outbox_poster.urllib.request.urlopen = respond
    send = None
results = outbox_poster.drain_outbox(send=send, home=home, react=lambda *args: None,
                                     create_thread=fake_create)
settle_titles()
print("results=" + ",".join(sorted(results)))
for entry in sends:
    print("thread-create=%s" % "/".join(entry["create"]))
for entry in renames:
    print("thread-rename=%s" % "/".join(entry["rename"]))
for entry in posted:
    print("posted-to=%s %s" % (entry["thread"], entry["text"]))
' "$home" "$@"
}

# One periodic pass - the decision sweep, then the reconciler - against the
# same stand-in Discord edge as deliver; prints each rename it made.
sweep() {
  local home=$1
  shift
  home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" -c "$TITLE_EDGE"'
settle_titles()
for entry in renames:
    print("thread-rename=%s" % "/".join(entry["rename"]))
print("swept")
' "$home" "$@"
}

# Count the rename lines in captured deliver or sweep output.
renames_in() {
  printf '%s\n' "$1" | grep -c '^thread-rename=' || true
}

# A worker's open keyed decision in this home's own task status log.
open_decision_key() {
  printf 'needs-decision [key=%s]: pick a route\n' "$2" >> "$1/state/route-fix.status"
}

resolve_decision_key() {
  printf 'resolved [key=%s]: answered: %s\n' "$2" "$3" >> "$1/state/route-fix.status"
}

# emit_decision_post <home> <rid> <generation> <key-slug> [state]: one decision
# post for the worker key, optionally carrying a thread state.
emit_decision_post() {
  local home=$1 rid=$2 generation=$3 key=$4 state=${5:-}
  printf '{"key":"key:route-fix:%s","options":[{"label":"North"},{"label":"South"}]}' "$key" \
    > "$home/decision-$generation.json"
  write_text "$home/post-$generation.txt" "Which way should it go? 1. North 2. South Aye, captain."
  if [ -n "$state" ]; then
    emit_reply "$home" --request-id "$rid" --kind followup --generation "$generation" \
      --text-file "$home/post-$generation.txt" --decision-file "$home/decision-$generation.json" \
      --thread-state "$state" >/dev/null
  else
    emit_reply "$home" --request-id "$rid" --kind followup --generation "$generation" \
      --text-file "$home/post-$generation.txt" --decision-file "$home/decision-$generation.json" >/dev/null
  fi || fail "emit refused the decision post for $key"
}

# emit_free_text_decision <home> <rid> <generation> <key-slug> [state]: a
# needs-you question recorded as a decision with no option buttons, so the
# thread marker clears only when the decision ledger records an answer.
emit_free_text_decision() {
  local home=$1 rid=$2 generation=$3 key=$4 state=${5:-}
  printf '{"key":"key:route-fix:%s","options":[]}' "$key" > "$home/decision-$generation.json"
  write_text "$home/post-$generation.txt" "Which way should the migration go? Aye, captain."
  if [ -n "$state" ]; then
    emit_reply "$home" --request-id "$rid" --kind followup --generation "$generation" \
      --text-file "$home/post-$generation.txt" --decision-file "$home/decision-$generation.json" \
      --thread-state "$state" >/dev/null
  else
    emit_reply "$home" --request-id "$rid" --kind followup --generation "$generation" \
      --text-file "$home/post-$generation.txt" --decision-file "$home/decision-$generation.json" >/dev/null
  fi || fail "emit refused the free-text decision post for $key"
}

# --- 1. a top-level request gets its replies in one new thread ---------------
#
# The first reply creates a thread on the request's message and posts there;
# every later ack/followup/final for that request reuses the same thread,
# including work linked to it after the inbox is gone.

test_1_top_level_replies_share_one_thread() {
  local home slug out creates
  home="$TMP_ROOT/c1"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  [ "$(jq -r '.topic' "$home/state/ext-context/$slug.json")" = "ship the login fix" ] \
    || fail "the destination context must carry the request-text topic name"
  [ "$(jq -r '.request_text' "$home/state/ext-context/$slug.json")" = "ship the login fix" ] \
    || fail "the destination context must carry the request text for re-derivation"
  write_text "$home/ack.txt" "On it."
  write_text "$home/ans.txt" "All shipshape. Aye, captain."
  write_text "$home/fol.txt" "Halfway there. Aye, captain."
  write_text "$home/fin.txt" "Landed. Aye, captain."
  emit_reply "$home" --request-id "$RID" --kind ack --generation 1 \
    --text-file "$home/ack.txt" >/dev/null
  emit_reply "$home" --request-id "$RID" --kind answer --generation 1 --thread-state none \
    --text-file "$home/ans.txt" >/dev/null
  emit_reply "$home" --request-id "$RID" --kind followup --generation 1 \
    --text-file "$home/fol.txt" >/dev/null
  emit_reply "$home" --request-id "$RID" --kind final --generation 1 --thread-state none \
    --text-file "$home/fin.txt" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/ship the login fix" \
    "the first reply must create one thread on the request message"
  creates=$(printf '%s\n' "$out" | grep -c '^thread-create=')
  [ "$creates" = 1 ] || fail "one request must create exactly one thread, got $creates"
  [ "$(printf '%s\n' "$out" | grep -c '^posted-to=777777777777777777 ')" = 4 ] \
    || fail "every later reply for the request must post into the same thread: $out"
  [ "$(printf '%s\n' "$out" | grep -c "^posted-to=$CHANNEL ")" = 0 ] \
    || fail "a message request's thread starts on its own message, so nothing posts in the channel: $out"
  # Work linked to the request after the inbox is gone keeps the same thread.
  rm -f "$home/state/ext-inbox/$slug.json"
  fm_write_meta "$home/state/ship-login.meta" "window=firstmate:fm-ship-login" "harness=echo" "kind=ship"
  home_env "$home" "$LINK" ship-login "$RID" >/dev/null
  write_text "$home/fol2.txt" "Linked followup. Aye, captain."
  emit_reply "$home" --request-id "$RID" --kind followup --generation 2 \
    --text-file "$home/fol2.txt" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "posted-to=777777777777777777 Linked followup." \
    "a linked follow-up must reuse the request thread"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "a linked follow-up must not create a second thread: $out"
  pass "1 a top-level request gets its replies in one new thread"
}

# --- 2. in-thread requests stay put, slash commands included ----------------
#
# A request that arrives inside a thread is answered in that thread with no
# thread create, whether it was a message or a slash command, and a slash
# command there shows no starter post: the thread already holds the
# conversation.

test_2_in_thread_requests_stay_put() {
  local home slug out rid2 slug2
  home="$TMP_ROOT/c2"
  setup_home "$home"
  slug=$(intake_as "$home" "and the notes" 555555555555555555 "$THREAD" message)
  [ "$(jq -r 'has("topic")' "$home/state/ext-context/$slug.json")" = false ] \
    || fail "an in-thread request records no topic name"
  write_text "$home/ans.txt" "Noted. Aye, captain."
  emit_reply "$home" \
    --request-id "discord:${GUILD}:${CHANNEL}:${THREAD}:555555555555555555" \
    --kind answer --generation 1 --thread-state none --text-file "$home/ans.txt" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "posted-to=$THREAD Noted." \
    "an in-thread request must be answered in that thread"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "an in-thread request must not create a thread: $out"
  rid2="discord:${GUILD}:${CHANNEL}:${THREAD}:666666666666666666"
  slug2=$(intake_as "$home" "/retro status please" 666666666666666666 "$THREAD" slash "/retro status please")
  [ "$(jq -r 'has("topic") or has("invocation")' "$home/state/ext-context/$slug2.json")" = false ] \
    || fail "an in-thread slash request records no topic name and no starter text"
  emit_as "$home" "$rid2" answer 1 "Aye, all shipshape." >/dev/null \
    || fail "an in-thread slash reply needs no creating title"
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid2"'","thread_id":"888888888888888888"}')
  [ "$(printf '%s\n' "$out" | grep -c '^posted-to=')" = 1 ] \
    || fail "an in-thread slash request must post only its reply: $out"
  assert_contains "$out" "posted-to=$THREAD Aye, all shipshape." \
    "an in-thread slash request must keep answering in its thread"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "an in-thread slash request must not create a thread: $out"
  pass "2 in-thread requests, slash commands included, stay in their thread"
}

# --- 2b. a top-level slash command gets its question shown and its thread ---
#
# A slash command is an interaction: Discord leaves no message showing what
# was asked and none to start a thread on. Its first reply shows the command
# as invoked, attributed to the captain with mentions silenced, then starts the
# topic thread on that post, named like a message request's; every ack,
# answer, followup, and decision post then lands in that thread.

test_2b_top_level_slash_shows_its_command_and_gets_a_thread() {
  local home slug rid text out record starter bodies
  home="$TMP_ROOT/c2b"
  setup_home "$home"
  rid="discord:${GUILD}:${CHANNEL}:${CHANNEL}:666666666666666666"
  text="/retro ever since we implemented idf the search feels the same, ask <@999999999999999999>"
  slug=$(intake_as "$home" "$text" 666666666666666666 "$CHANNEL" slash "$text")
  record="$home/state/ext-outbox/$slug.thread.json"
  jq -e --arg t "$text" '.invocation == $t and (.topic | startswith("/retro ever since"))' \
    "$home/state/ext-context/$slug.json" >/dev/null \
    || fail "a top-level slash request must record its topic and its command as invoked: $(cat "$home/state/ext-context/$slug.json")"
  write_text "$home/ack.txt" "On it."
  if home_env "$home" "$EMIT" --request-id "$rid" --kind ack --generation 1 \
    --text-file "$home/ack.txt" >/dev/null 2>&1; then
    fail "emit must require a title on the reply that creates a slash request's thread"
  fi
  emit_as "$home" "$rid" ack 1 "On it." "InfoConnect · IDF retro" >/dev/null || fail "emit refused the titled ack"
  emit_as "$home" "$rid" answer 1 "Partly agree." >/dev/null || fail "emit refused the answer"
  emit_as "$home" "$rid" followup 1 "Retro started." >/dev/null || fail "emit refused the followup"
  open_decision_key "$home" north
  emit_decision_post "$home" "$rid" 2 north
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"777777777777777777"}' \
    '{"kind":"discord-http"}')
  starter=$(jq -r '.starter.message_id' "$record")
  [ "$(printf '%s\n' "$out" | grep '^posted-to=' | head -1)" = "posted-to=$CHANNEL <@$AUTHOR>: $text" ] \
    || fail "the first post must show the captain's command verbatim in the channel: $out"
  [ "$(printf '%s\n' "$out" | grep -c "^posted-to=$CHANNEL ")" = 1 ] \
    || fail "only the shown command may post in the channel itself: $out"
  assert_contains "$out" "thread-create=$CHANNEL/$starter/InfoConnect · IDF retro" \
    "the thread must start on the shown command with the creating title"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 1 ] \
    || fail "one slash request must create exactly one thread: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^posted-to=777777777777777777 ')" = 4 ] \
    || fail "the ack, answer, followup, and decision post must all land in the thread: $out"
  assert_contains "$out" "posted-to=777777777777777777 Which way should it go?" \
    "the decision post must land in the thread"
  bodies=$(sed -n 's/^discord-post=//p' <<<"$out")
  jq -se --arg c "<@$AUTHOR>: $text" '.[0].content == $c and .[0].allowed_mentions.parse == []
    and all(.[1:][]; has("allowed_mentions") | not)' <<<"$bodies" >/dev/null \
    || fail "the shown command must ping nobody while replies keep their mentions: $bodies"
  jq -e '.topic_thread_id == "777777777777777777" and .creator == "firstmate"' "$record" >/dev/null \
    || fail "the slash request's thread must be recorded as this home's: $(cat "$record")"
  emit_as "$home" "$rid" final 1 "Landed." >/dev/null || fail "emit refused the final"
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"777777777777777777"}')
  [ "$(printf '%s\n' "$out" | grep '^posted-to=')" = "posted-to=777777777777777777 Landed. Aye, captain." ] \
    || fail "a later reply must reuse the thread without showing the command again: $out"
  pass "2b a top-level slash command shows its command and gets one thread"
}

# --- 2f. the plugin's reply to a top-level slash command starts its thread ---
#
# The plugin's own reply to the command already shows it, so the poster starts
# the topic thread on that reply and never posts the command a second time.

test_2f_slash_reply_starts_the_thread() {
  local home rid out reply
  home="$TMP_ROOT/c2f"
  setup_home "$home"
  rid="discord:${GUILD}:${CHANNEL}:${CHANNEL}:686868686868686868"
  reply=$(home_env "$home" env DISCORD_BOT_TOKEN=fixture-token PYTHONPATH="$PLUGIN" \
    GUILD="$GUILD" CHANNEL="$CHANNEL" AUTHOR="$AUTHOR" "$PYTHON_BIN" - <<'PY'
import io, json, os
import intake, outbox_poster

def respond(request, timeout):
    assert request.get_method() == "POST" and request.full_url.endswith("/messages"), request.full_url
    channel = request.full_url.split("/")[-2]
    print("reply-post=%s %s" % (channel, json.dumps(json.loads(request.data), ensure_ascii=False)))
    return io.BytesIO(json.dumps({"id": "868686868686868686", "channel_id": channel}).encode())

outbox_poster.urllib.request.urlopen = respond
print("returned=%r" % intake.handle_fm_command("ship the login fix", {
    "guild_id": os.environ["GUILD"], "channel_id": os.environ["CHANNEL"],
    "thread_id": os.environ["CHANNEL"], "message_id": "686868686868686868",
    "user_id": os.environ["AUTHOR"]}))
PY
  ) || fail "the plugin's slash reply failed: $reply"
  assert_contains "$reply" "returned=''" "a posted reply must leave Hermes nothing to post: $reply"
  assert_contains "$reply" "reply-post=$CHANNEL {\"content\": \"<@$AUTHOR>: /fm ship the login fix\\nAye, captain - Firstmate has it.\", \"allowed_mentions\": {\"parse\": []}}" \
    "the reply must show the command and ping nobody: $reply"
  emit_as "$home" "$rid" ack 1 "On it." "Firstmate · login fix" >/dev/null || fail "emit refused the titled ack"
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/868686868686868686/Firstmate · login fix" \
    "the thread must start on the plugin's reply: $out"
  [ "$(printf '%s\n' "$out" | grep -c "^posted-to=$CHANNEL ")" = 0 ] \
    || fail "the poster must not show the command again in the channel: $out"
  [ "$(printf '%s\n' "$out" | grep '^posted-to=')" = "posted-to=777777777777777777 On it. Aye, captain." ] \
    || fail "the ack alone must post, into the new thread: $out"
  pass "2f the plugin's reply to a top-level slash command starts its thread"
}

# --- 2c. a long slash command shows in full ahead of the reply --------------
#
# A command too long for one Discord message starts the thread on its first
# part; the rest posts into the thread, still pinging nobody, before the reply.

test_2c_long_slash_command_shows_in_full_before_the_reply() {
  local home slug rid text out posts
  home="$TMP_ROOT/c2c"
  setup_home "$home"
  rid="discord:${GUILD}:${CHANNEL}:${CHANNEL}:676767676767676767"
  text="/fm $(printf 'word%.0s ' $(seq 1 700))end"
  slug=$(intake_as "$home" "${text#/fm }" 676767676767676767 "$CHANNEL" slash "$text")
  emit_as "$home" "$rid" answer 1 "Read it all." "Firstmate · long ask" >/dev/null || fail "emit refused the answer"
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"777777777777777777"}' \
    '{"kind":"discord-http"}')
  posts=$(printf '%s\n' "$out" | sed -n 's/^discord-post=//p' | jq -s '.')
  jq -e --arg whole "<@$AUTHOR>: $text" '
    def words: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
    ([.[:-1][].content] | join("\n")) as $shown
    | length > 2
      and ($shown | words) == ($whole | words)
      and all(.[:-1][]; .allowed_mentions.parse == [])
      and .[-1].content == "Read it all. Aye, captain."' <<<"$posts" >/dev/null \
    || fail "every part of the command must show, silenced, before the reply: $posts"
  [ "$(printf '%s\n' "$out" | grep -c "^posted-to=$CHANNEL ")" = 1 ] \
    || fail "only the first part may post in the channel: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 1 ] \
    || fail "a long command must still create one thread: $out"
  [ -n "$slug" ] || fail "the long slash request must be filed"
  pass "2c a long slash command shows in full ahead of the reply"
}

# --- 2d. a failed command post retries, never doubles, and never blocks ------
#
# A temporary refusal posts nothing and retries the reply; a post with an
# unknown outcome is found again by its nonce instead of posted twice; a
# permanent refusal posts the reply in place; and unknown outcomes stop after
# FM_EXT_MIDDELIVERY_RECOVERY_MAX (default 3) tries, posting the reply in place.

test_2d_slash_command_post_failures_retry_once_and_fall_back() {
  local home message case_name slugs=()
  home="$TMP_ROOT/c2d"
  setup_home "$home"
  for message in 680000000000000001 680000000000000002 680000000000000003 680000000000000004; do
    slugs+=("$(intake_as "$home" "check the ${message: -1} lane" "$message" "$CHANNEL" slash "/fm check the ${message: -1} lane")")
    emit_as "$home" "discord:${GUILD}:${CHANNEL}:${CHANNEL}:$message" answer 1 "Lane checked." \
      "Firstmate · lane ${message: -1}" >/dev/null || fail "emit refused the slash answer"
  done
  for case_name in transient ambiguous permanent unbounded; do
    if ! home_env "$home" env -u FM_EXT_MIDDELIVERY_RECOVERY_MAX PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - \
      "$home" "$case_name" "${slugs[@]}" <<'PY'
import json, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
home, case = Path(sys.argv[1]), sys.argv[2]
slug = dict(zip(["transient", "ambiguous", "permanent", "unbounded"], sys.argv[3:]))[case]
path = home / "state/ext-outbox" / f"{slug}.answer.1.json"
payload = json.loads(path.read_text())
channel, author = payload["channel_id"], "555555555555555555"
starters, replies, creates, lookups = [], [], [], []
failures = {"transient": [poster.DiscordSendError("transient", "discord HTTP 500", 500)],
            "ambiguous": [TimeoutError("timed out")],
            "permanent": [poster.DiscordSendError("permanent", "discord HTTP 403", 403)],
            "unbounded": [TimeoutError("timed out")]}[case]
def send(post):
    if post["text"].startswith(f"<@{author}>: "):
        starters.append(post)
        if failures:
            raise failures.pop(0)
        return {"discord_message_id": "880000000000000001"}
    replies.append((post["thread_id"], post["text"]))
    return {"discord_message_id": "880000000000000099"}
def create(parent, name):
    creates.append(parent["message_id"])
    return {"thread_id": "990000000000000001"}
def recover(post, pending):
    lookups.append(pending["nonce"])
    if case == "unbounded":
        raise RuntimeError("discord HTTP 403 reading history")
    return {"discord_message_id": "880000000000000007"}
def deliver():
    with patch.object(poster, "recover_pending_message", recover):
        return poster.deliver_one(path, send=send, home=home, create_thread=create)
record = poster.request_progress_path(payload, home)
def starter_state():
    return json.loads(record.read_text()).get("starter") if record.exists() else None
if case == "transient":
    assert deliver() == "failed" and replies == [] and creates == [], (replies, creates)
    assert deliver() == "sent"
    assert len(starters) == 2 and creates == ["880000000000000001"], (starters, creates)
    assert replies == [("990000000000000001", "Lane checked. Aye, captain.")], replies
    assert lookups == [], "a refused post has no earlier post to look for"
elif case == "ambiguous":
    assert deliver() == "failed" and replies == [] and creates == []
    assert deliver() == "sent"
    assert len(starters) == 1, "an unknown outcome must not post the command twice"
    assert len(lookups) == 1 and creates == ["880000000000000007"], (lookups, creates)
    assert replies == [("990000000000000001", "Lane checked. Aye, captain.")], replies
elif case == "permanent":
    assert deliver() == "sent"
    assert len(starters) == 1 and creates == []
    assert replies == [(channel, "Lane checked. Aye, captain.")], replies
    assert not starter_state(), starter_state()
else:
    results = [deliver() for _ in range(4)]
    assert results == ["failed", "failed", "failed", "sent"], results
    assert len(starters) == 1, "a failed lookup must never resend the command"
    assert len(lookups) == 2 and creates == [], (lookups, creates)
    assert replies == [(channel, "Lane checked. Aye, captain.")], replies
    assert starter_state()["attempts"] == 3, starter_state()
PY
    then fail "2d slash command post $case_name failure did not behave as documented"
    fi
  done
  pass "2d a failed command post retries, never doubles, and never blocks the reply"
}

# --- 2e. the rest of a long command survives a temporary refusal ------------
#
# When the first continuation part of a long command is refused temporarily,
# the retry still posts every remaining part, once and silenced, in the thread
# ahead of the reply, and no second thread is created.

test_2e_long_slash_command_rest_survives_a_temporary_refusal() {
  local home slug message=690000000000000001 text
  home="$TMP_ROOT/c2e"
  setup_home "$home"
  text="/fm $(printf 'word%.0s ' $(seq 1 700))end"
  slug=$(intake_as "$home" "${text#/fm }" "$message" "$CHANNEL" slash "$text")
  emit_as "$home" "discord:${GUILD}:${CHANNEL}:${CHANNEL}:$message" answer 1 "Read it all." \
    "Firstmate · long ask" >/dev/null || fail "emit refused the answer"
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" "<@$AUTHOR>: $text" <<'PY'
import json, re, sys
from pathlib import Path
import outbox_poster as poster
home, slug, whole = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
path = home / "state/ext-outbox" / f"{slug}.answer.1.json"
channel = json.loads(path.read_text())["channel_id"]
posts, creates, refused = [], [], []
def send(post):
    if post["thread_id"] != channel and not refused:
        refused.append(post["text"])
        raise poster.DiscordSendError("transient", "discord HTTP 503", 503)
    posts.append(post)
    return {"discord_message_id": str(880000000000000001 + len(posts))}
def create(parent, name):
    creates.append(parent["message_id"])
    return {"thread_id": "990000000000000001"}
assert poster.deliver_one(path, send=send, home=home, create_thread=create) == "failed"
assert poster.deliver_one(path, send=send, home=home, create_thread=create) == "sent"
words = lambda value: re.sub(r"\s+", " ", value).strip()
assert len(creates) == 1, creates
assert posts[0]["thread_id"] == channel and posts[0]["quiet"], posts[0]
assert all(post["thread_id"] == "990000000000000001" for post in posts[1:]), posts
assert all(post.get("quiet") for post in posts[:-1]) and not posts[-1].get("quiet"), posts
assert posts[-1]["text"] == "Read it all. Aye, captain.", posts[-1]
assert len(posts) > 2 and words(" ".join(post["text"] for post in posts[:-1])) == words(whole), posts
PY
  then fail "the rest of a long command must post once, in the thread, after a temporary refusal"
  fi
  pass "2e the rest of a long slash command survives a temporary refusal"
}

# --- 3. thread-create failure posts in place without loss or duplication -----
#
# A refused thread create (missing permission, archived parent) falls back to
# the current post-in-place behaviour: the reply still posts once to the
# originating thread, and a later generation retries the create.

test_3_thread_failure_falls_back_without_loss() {
  local home slug out
  home="$TMP_ROOT/c3"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the docs fix" "$MESSAGE" "$CHANNEL" message)
  write_text "$home/ans.txt" "Docs are up. Aye, captain."
  write_text "$home/fin.txt" "Done for real. Aye, captain."
  emit_reply "$home" --request-id "$RID" --kind answer --generation 1 --thread-state none \
    --text-file "$home/ans.txt" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","fail":true}')
  assert_contains "$out" "results=sent" "a failed thread create must still deliver the reply"
  assert_contains "$out" "posted-to=$CHANNEL Docs are up." \
    "the fallback must post in place without losing the reply"
  emit_reply "$home" --request-id "$RID" --kind final --generation 1 --thread-state none \
    --text-file "$home/fin.txt" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/ship the docs fix" \
    "a later generation must retry the thread create"
  assert_contains "$out" "posted-to=777777777777777777 Done for real." \
    "the retried reply must post into the new thread"
  [ -f "$home/state/ext-outbox/$slug.answer.1.receipt.json" ] \
    || fail "the fallback reply must still record its receipt"
  pass "3 a thread-create failure falls back without losing the reply"
}

# --- 4. request-text names stay bounded; threads admit nobody ---------------
#
# Thread names use the request's first line with Discord tokens stripped and
# cut to 90 characters on a word boundary, and a thread message from an
# author the allowlist refuses is still ignored: the thread never widens who
# may instruct Firstmate.

test_4_topic_names_bounded_and_threads_admit_nobody() {
  local home slug topic out
  home="$TMP_ROOT/c4"
  setup_home "$home"
  slug=$(intake_as "$home" "where are we on ic release?" "$MESSAGE" "$CHANNEL" message)
  topic=$(jq -r '.topic' "$home/state/ext-context/$slug.json")
  [ "$topic" = "where are we on ic release?" ] \
    || fail "the first line must name the thread, got $topic"
  slug=$(intake_as "$home" "<@111111111111111111> status <#222222222222222222> <:wave:333> please" 555555555555555556 "$CHANNEL" message)
  topic=$(jq -r '.topic' "$home/state/ext-context/$slug.json")
  [ "$topic" = "status please" ] \
    || fail "mention, channel, and emoji tokens must be stripped, got $topic"
  slug=$(intake_as "$home" "$(printf 'word %.0s' $(seq 1 60))" 555555555555555557 "$CHANNEL" message)
  topic=$(jq -r '.topic' "$home/state/ext-context/$slug.json")
  [ "${#topic}" -le 90 ] || fail "a long first line must be cut to 90 characters, got ${#topic}"
  case "$topic" in
    *…) ;;
    *) fail "a cut name must end in …, got $topic" ;;
  esac
  slug=$(intake_as "$home" "!!! ???" 555555555555555558 "$CHANNEL" message)
  [ "$(jq -r '.topic' "$home/state/ext-context/$slug.json")" = "$(expected_topic 555555555555555558)" ] \
    || fail "punctuation alone must fall back to label plus time"
  out=$(GUILD="$GUILD" CHANNEL="$CHANNEL" THREAD="$THREAD" AUTHOR="$DENIED" \
    PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$ROOT" <<'PY'
import os, sys
from types import SimpleNamespace
sys.path.insert(0, os.environ["PYTHONPATH"])
import intake
os.environ["FM_HOME"] = sys.argv[1]
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
G, C, T = os.environ["GUILD"], os.environ["CHANNEL"], os.environ["THREAD"]
source = SimpleNamespace(platform=SimpleNamespace(value="discord"),
    chat_id=T, chat_type="thread", user_id=os.environ["AUTHOR"], user_name="stranger",
    thread_id=T, parent_chat_id=C, scope_id=G, guild_id=G, message_id="560000000000000001")
raw = SimpleNamespace(id=560000000000000001, guild_id=int(G), channel_id=int(T),
    type=SimpleNamespace(value=0),
    author=SimpleNamespace(id=int(os.environ["AUTHOR"]), bot=False, system=False),
    webhook_id=None, edited_at=None, reference=None)
event = SimpleNamespace(text="do the thing", source=source, raw_message=raw,
    message_id="560000000000000001", reply_to_message_id=None, reply_to_text=None)
Path = __import__("pathlib").Path
Path(sys.argv[1], "config", "ext-channel").write_text(C + "\n")
result = intake.pre_gateway_dispatch_hook(event) or {}
print("action=%s" % result.get("action"))
print("inbox=%d" % len(list(Path(sys.argv[1], "state", "ext-inbox").glob("*.json"))))
print("refused=%s" % ("560000000000000001" in "".join(str(q) for q in Path(sys.argv[1], "state", "ext-inbox").glob("*.json"))))
PY
  )
  assert_contains "$out" "action=skip" "a refused thread message must stay withheld from the general agent"
  assert_contains "$out" "inbox=4" "earlier requests stay; only the refused message must add nothing"
  assert_contains "$out" "refused=False" "a refused thread message must record no request: the thread never widens the allowlist"
  pass "4 request-text names stay bounded; threads admit nobody"
}

test_5_thread_record_expires_with_retention() {
  local home slug
  home="$TMP_ROOT/c5"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  write_text "$home/ans.txt" "On it. Aye, captain."
  emit_reply "$home" --request-id "$RID" --kind answer --generation 1 --thread-state none \
    --text-file "$home/ans.txt" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/ship the login fix" \
    "the reply must create the thread first"
  [ -f "$home/state/ext-outbox/$slug.thread.json" ] \
    || fail "the thread id must be recorded request-wide"
  home_env "$home" bash "$ROOT/bin/fm-ext-inbox.sh" remove --slug "$slug" >/dev/null \
    || fail "the delivered request must leave the inbox before retention"
  # The record survives while other files for its slug remain (delivered
  # generations retire their payload but leave posting/progress/receipt
  # markers), then expires on the same retention window once they are gone.
  # Marker mtimes are real time, so backdate them instead of moving the clock.
  touch -d "8 days ago" "$home/state/ext-outbox/$slug.answer.1.posting" \
    "$home/state/ext-outbox/$slug.answer.1.progress.json" "$home/state/ext-outbox/$slug.answer.1.receipt.json"
  PATH="$BASE_PATH" FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    bash -c 'source "$0/bin/fm-ext-lib.sh" && fm_ext_outbox_prune "$1/state"' "$ROOT" "$home"
  [ -f "$home/state/ext-outbox/$slug.thread.json" ] \
    || fail "the thread record must survive while its generation markers remain"
  rm -f "$home/state/ext-outbox/$slug.answer.1.posting" \
    "$home/state/ext-outbox/$slug.answer.1.progress.json" "$home/state/ext-outbox/$slug.answer.1.receipt.json"
  touch -d "8 days ago" "$home/state/ext-outbox/$slug.thread.json"
  PATH="$BASE_PATH" FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-ext-poll.sh" >/dev/null 2>&1 || true
  PATH="$BASE_PATH" FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    bash -c 'source "$0/bin/fm-ext-lib.sh" && fm_ext_outbox_prune "$1/state"' "$ROOT" "$home"
  [ ! -f "$home/state/ext-outbox/$slug.thread.json" ] \
    || fail "the thread record must expire on the retention window once its work is done"
  pass "5 the thread record expires with retention"
}

test_6_tampered_names_fall_back_and_titles_are_screened() {
  local home slug out message=700000000000000000 text
  for text in "ship the login fix" "where are we on ic release?"; do
    message=$((message + 1))
    home="$TMP_ROOT/c6-$message"
    setup_home "$home"
    slug=$(intake_as "$home" "$text" "$message" "$CHANNEL" message)
    [ "$(jq -r '.topic' "$home/state/ext-context/$slug.json")" = "$text" ] \
      || fail "the request text must name the thread"
    write_text "$home/ans.txt" "Noted. Aye, captain."
    emit_reply "$home" --request-id "discord:${GUILD}:${CHANNEL}:${CHANNEL}:${message}" \
      --kind answer --generation 1 --thread-state none --text-file "$home/ans.txt" >/dev/null
    out=$(deliver "$home")
    assert_contains "$out" "thread-create=$CHANNEL/$message/$text" \
      "the request text must reach the creator"
    if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" "$text" <<'PY'
import io, json, os, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
home, slug, text = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
context_path = home / "state/ext-context" / (slug + ".json")
payload = json.loads(context_path.read_text())
payload["topic"] = "tampered thread name"
context_path.write_text(json.dumps(payload))
assert poster.thread_name_for(payload, home) == text
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
def respond(request, **kwargs):
    assert json.loads(request.data)["name"] == text
    return io.BytesIO(b'{"id":"777777777777777777"}')
with patch.object(poster.urllib.request, "urlopen", respond):
    assert poster.discord_create_thread(payload, "tampered thread name")["thread_id"] == "777777777777777777"
PY
then fail "a tampered stored name must fall back to the re-derived one"
fi
  done
  # Firstmate's title is screened at emit: unsafe titles never reach a payload.
  home="$TMP_ROOT/c6-title"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$message" "$CHANNEL" message)
  write_text "$home/ans.txt" "Noted. Aye, captain."
  for bad in "fix fm-ship-login now" "see host.example.com here" "check /home/u/x now"; do
    if emit_reply "$home" --request-id "discord:${GUILD}:${CHANNEL}:${CHANNEL}:${message}" \
      --kind answer --generation 9 --thread-state none --text-file "$home/ans.txt" --thread-title "$bad" >/dev/null 2>&1; then
      fail "an unsafe title must be refused by emit: $bad"
    fi
  done
  if emit_reply "$home" --request-id "discord:${GUILD}:${CHANNEL}:${CHANNEL}:${message}" \
    --kind answer --generation 9 --thread-state none --text-file "$home/ans.txt" \
    --thread-title "$(printf 'T%.0s' $(seq 1 61))" >/dev/null 2>&1; then
    fail "an over-long title must be refused by emit"
  fi
  pass "6 tampered names fall back and titles are screened"
}

test_7_resumed_chunks_keep_their_destination() {
  local home slug
  home="$TMP_ROOT/c7"
  setup_home "$home"
  slug=$(intake_as "$home" "fix the docs" "$MESSAGE" "$CHANNEL" message)
  write_text "$home/ans.txt" "$(printf 'word %.0s' {1..600})captain"
  emit_reply "$home" --request-id "$RID" --kind answer --generation 1 --thread-state none \
    --text-file "$home/ans.txt" >/dev/null
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import errno, json, os, sys, tempfile
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
home, slug = Path(sys.argv[1]), sys.argv[2]
path = home / "state/ext-outbox" / (slug + ".answer.1.json")
payload = json.loads(path.read_text())
posted = []
def fail_create(payload, name):
    raise RuntimeError("no permission")
def partial_send(payload):
    if posted:
        raise poster.DiscordSendError("transient", "retry")
    posted.append(payload["thread_id"])
    return {"discord_message_id": "900000000000000001"}
assert poster.deliver_one(path, send=partial_send, home=home, create_thread=fail_create) == "failed"
assert posted == [payload["channel_id"]]
progress = poster.load_progress(payload, home)
assert progress["posted_count"] == 1
creates = []
def create(payload, name):
    creates.append(name)
    return {"thread_id": "777777777777777777"}
def send(payload):
    posted.append(payload["thread_id"])
    return {"discord_message_id": str(900000000000000001 + len(posted))}
assert poster.deliver_one(path, send=send, home=home, create_thread=create) == "sent"
assert not creates
assert len(posted) > 1 and set(posted) == {payload["channel_id"]}
real_mkstemp = tempfile.mkstemp
allocations = []
def mkstemp(*args, **kwargs):
    if kwargs.get("prefix") == "fm-ext-thread.":
        assert Path(kwargs["dir"]) == home / "state/ext-outbox"
        allocations.append(kwargs["dir"])
    return real_mkstemp(*args, **kwargs)
with patch.object(tempfile, "mkstemp", mkstemp), patch.object(os, "link", side_effect=OSError(errno.EXDEV, "different filesystem")):
    assert poster.ensure_topic_thread(payload, {"posted_count": 0}, home, create) == "777777777777777777"
assert allocations
assert poster.load_request_thread(payload, home) == "777777777777777777"
assert poster.ensure_topic_thread(payload, {"posted_count": 0}, home, create) == "777777777777777777"
assert len(creates) == 1
assert poster.ensure_topic_thread(payload, progress, home, create) == ""
assert poster.ensure_topic_thread(payload, {"posted_count": 1, "topic_thread_id": "777777777777777777"}, home, create) == "777777777777777777"
record = poster.request_progress_path(payload, home)
assert record.stat().st_mode & 0o777 == 0o600
assert record.stat().st_nlink == 1
assert not list(record.parent.glob("fm-ext-thread.*"))
PY
then fail "partial replies stay put and thread records publish locally"
fi
  pass "7 resumed chunks stay put and thread records publish locally"
}

test_8_pending_skips_thread_records() {
  local home
  home="$TMP_ROOT/c8"
  setup_home "$home"
  mkdir -p "$home/state/ext-outbox" "$home/fakebin"
  printf '{}\n' > "$home/state/ext-outbox/topic.thread.json"
  printf '#!/usr/bin/env bash\nprintf "called\\n" >> "%s"\nexit 1\n' "$home/jq-calls" > "$home/fakebin/jq"
  chmod +x "$home/fakebin/jq"
  if PATH="$home/fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ROOT/bin/fm-ext-outbox.sh" pending > "$home/pending"
  then [ ! -s "$home/pending" ] && [ ! -e "$home/jq-calls" ] \
    || fail "thread markers must bypass payload validation entirely"
  else fail "thread markers must bypass payload validation entirely"
  fi
  pass "8 pending skips thread records without invoking jq"
}

test_9_concurrent_generations_reuse_existing_thread() {
  local home slug
  home="$TMP_ROOT/c9"
  setup_home "$home"
  slug=$(intake_as "$home" "ship login fix" "$MESSAGE" "$CHANNEL" message)
  write_text "$home/ans.txt" "Noted. Aye, captain."
  for generation in 1 2; do
    emit_reply "$home" --request-id "$RID" --kind answer --generation "$generation" --thread-state none \
      --text-file "$home/ans.txt" >/dev/null
  done
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import io, json, os, sys, threading, urllib.error
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
home, slug = Path(sys.argv[1]), sys.argv[2]
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
barrier = threading.Barrier(2)
lock = threading.Lock()
created = False
posted = []
def respond(request, **kwargs):
    global created
    if request.get_method() == "GET":
        return io.BytesIO(json.dumps({"id": payload["message_id"], "name": "ship login fix"}).encode())
    barrier.wait(timeout=30)
    with lock:
        if created:
            raise urllib.error.HTTPError(request.full_url, 400, "already exists", {},
                io.BytesIO(b'{"code":160004,"message":"A thread has already been created for this message"}'))
        created = True
    message = request.full_url.split("/messages/")[1].split("/")[0]
    return io.BytesIO(json.dumps({"id": message}).encode())
def send(payload):
    with lock:
        posted.append(payload["thread_id"])
    return {"discord_message_id": "900000000000000001"}
paths = [home / "state/ext-outbox" / (slug + f".answer.{generation}.json") for generation in (1, 2)]
payload = json.loads(paths[0].read_text())
with patch.object(poster.urllib.request, "urlopen", respond):
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda path: poster.deliver_one(path, send=send, home=home), paths))
assert results == ["sent", "sent"]
assert posted == [payload["message_id"], payload["message_id"]]
assert poster.load_request_thread(payload, home) == payload["message_id"]
def existing(request, **kwargs):
    raise urllib.error.HTTPError(request.full_url, 400, "already exists", {},
        io.BytesIO(b'{"code":160004,"message":"already exists"}'))
with patch.object(poster.urllib.request, "urlopen", existing):
    try:
        poster.discord_create_thread(payload, "private phrase")
    except poster.DiscordSendError as err:
        assert err.api_error == {"code": 160004, "message": "already exists"}
    else:
        raise AssertionError("the API error details must survive")
    poster.request_progress_path(payload, home).unlink()
    with patch.object(poster, "save_request_thread", side_effect=OSError("unwritable")):
        assert poster.ensure_topic_thread(payload, {"posted_count": 0}, home) == payload["message_id"]
PY
then fail "concurrent generations must share the source message thread"
fi
  pass "9 concurrent generations reuse the existing thread"
}

test_10_outside_channel_keeps_its_route() {
  local home slug out dedicated=$CHANNEL CHANNEL=888888888888888888
  home="$TMP_ROOT/c10"
  setup_home "$home"
  printf '%s\n' "$dedicated" > "$home/config/ext-channel"
  slug=$(intake_as "$home" "aceh question" "$MESSAGE" "$CHANNEL" message)
  [ "$(jq -r 'has("topic")' "$home/state/ext-context/$slug.json")" = false ] \
    || fail "outside-channel requests must record no topic"
  write_text "$home/ans.txt" "Noted. Aye, captain."
  emit_reply "$home" --request-id "discord:${GUILD}:${CHANNEL}:${CHANNEL}:${MESSAGE}" \
    --kind answer --generation 1 --thread-state none --text-file "$home/ans.txt" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "posted-to=$CHANNEL Noted." "outside-channel replies stay in place"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "outside-channel replies must not create threads"
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import json, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
home, slug = Path(sys.argv[1]), sys.argv[2]
payload = json.loads((home / "state/ext-context" / (slug + ".json")).read_text())
def forbidden(*args):
    raise AssertionError("outside-channel creation")
assert poster.ensure_topic_thread(payload, {"posted_count": 0}, home, forbidden) == ""
with patch.object(poster.urllib.request, "urlopen", forbidden):
    try:
        poster.discord_create_thread(payload, "Aceh")
    except poster.DiscordSendError as err:
        assert err.outcome == "permanent"
    else:
        raise AssertionError("outside-channel API creation must be refused")
PY
then fail "all outside-channel creation paths must be excluded"
fi
  pass "10 outside-channel replies keep their route"
}

test_11_titles_win_and_empty_falls_back_to_label_time() {
  local home out clock stored
  home="$TMP_ROOT/c11"
  setup_home "$home"
  write_text "$home/req.txt" "where are we on ic release?"
  write_text "$home/title.txt" "Aceh · ingestion status"
  out=$(home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file "$home/req.txt" --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" \
    --message-id "$MESSAGE" --title-file "$home/title.txt")
  [ "$out" = "Aceh · ingestion status" ] || fail "a valid title must win over the request text, got $out"
  write_text "$home/bad.txt" "fix fm-ship-login now"
  out=$(home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file "$home/req.txt" --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" \
    --message-id "$MESSAGE" --title-file "$home/bad.txt")
  [ "$out" = "where are we on ic release?" ] || fail "an unsafe title must fall through to the request text, got $out"
  printf '   \n  \n' > "$home/empty.txt"
  out=$(home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file "$home/empty.txt" --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" \
    --message-id "$MESSAGE")
  clock=$(expected_topic "$MESSAGE")
  [ "$out" = "$clock" ] || fail "an empty request must fall back to label plus time, got $out"
  write_text "$home/stored.txt" "Aceh · ingestion status"
  out=$(home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file "$home/req.txt" --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" \
    --message-id "$MESSAGE" --title-file "$home/title.txt" --validate-name --stored-file "$home/stored.txt")
  [ "$out" = "Aceh · ingestion status" ] || fail "a valid stored title must validate, got $out"
  write_text "$home/tampered.txt" "tampered name"
  out=$(home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file "$home/req.txt" --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" \
    --message-id "$MESSAGE" --title-file "$home/title.txt" --validate-name --stored-file "$home/tampered.txt")
  [ "$out" = "Aceh · ingestion status" ] || fail "a tampered stored name must fall back, got $out"
  stored=$(expected_topic "$MESSAGE")
  write_text "$home/legacy.txt" "$stored"
  out=$(home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file "$home/req.txt" --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" \
    --message-id "$MESSAGE" --validate-name --stored-file "$home/legacy.txt")
  [ "$out" = "$stored" ] || fail "a legacy label-plus-time name must still validate, got $out"
  rm "$home/config/ext-channel"
  out=$(printf 'Aceh' | home_env "$home" "$ROOT/bin/fm-ext-topic.sh" \
    --text-file - --origin message --thread-id "$CHANNEL" --channel-id "$CHANNEL" --message-id "$MESSAGE")
  [ -z "$out" ] || fail "an unconfigured dedicated channel must create no topic"
  pass "11 titles win and empty requests fall back to label plus time"
}

test_12_title_creates_and_states_rename() {
  local home slug out
  home="$TMP_ROOT/c12"
  setup_home "$home"
  slug=$(intake_as "$home" "where are we on ic release?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "The release is green." "Aceh · ingestion status" "" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/Aceh · ingestion status" \
    "a first reply with a title must create the thread with exactly that name"
  emit_as "$home" "$RID" followup 2 "Waiting on your call." "" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · ingestion status" \
    "needs-you must prefix the existing thread"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "a state change must not create a second thread: $out"
  emit_as "$home" "$RID" followup 3 "Still waiting." "" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  [ "$(printf '%s\n' "$out" | grep -c '^thread-rename=')" = 0 ] \
    || fail "an unchanged name must make no rename call: $out"
  emit_as "$home" "$RID" final 4 "Landed." "" "done" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/✅ Aceh · ingestion status" \
    "done must swap the marker"
  emit_as "$home" "$RID" followup 5 "Reopened." "" "none" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · ingestion status" \
    "none must restore the bare name"
  emit_as "$home" "$RID" followup 6 "Late title." "InfoConnect · other" "" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "a later title must not create a second thread: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-rename=')" = 0 ] \
    || fail "a later title without a state must not rename: $out"
  pass "12 a title creates the thread and states rename it"
}

test_13_rename_never_blocks_and_never_leaves_home() {
  local home slug out
  home="$TMP_ROOT/c13"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "On it." "" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","fail":true}')
  assert_contains "$out" "results=sent" "a failed create with a state must still deliver the reply"
  assert_contains "$out" "posted-to=$CHANNEL On it." "the fallback must post in place"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-rename=')" = 0 ] \
    || fail "no thread means no rename: $out"
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import json, sys
from pathlib import Path
import outbox_poster as poster
from title_helper import apply_reply
home, slug = Path(sys.argv[1]), sys.argv[2]
context = json.loads((home / "state/ext-context" / (slug + ".json")).read_text())
base = {"request_id": context["request_id"], "slug": slug, "origin": "message",
        "channel_id": context["channel_id"], "thread_id": context["thread_id"],
        "message_id": context["message_id"], "thread_state": "done"}
calls = []
def boom(thread_id, name):
    calls.append(name)
    raise RuntimeError("discord 429 rate limited")
poster.save_request_thread(base, "777777777777777777", home, topic_name="ship the login fix",
    creator="firstmate")
assert apply_reply(base, "777777777777777777", home, rename_thread=boom) == "failed"
assert calls == ["✅ ship the login fix"]
calls.clear()
foreign = dict(base, thread_id="999999999999999999")
assert apply_reply(foreign, "999999999999999999", home, rename_thread=boom) == "skipped"
assert calls == []
inthread = dict(base, thread_id="333333333333333333")
assert apply_reply(inthread, "333333333333333333", home, rename_thread=boom) == "skipped"
assert calls == []
PY
then fail "rename failures must be swallowed and foreign threads never renamed"
fi
  pass "13 renames never block delivery and never leave their thread"
}


test_14_legacy_titles_markers_and_long_tokens() {
  local home slug legacy
  home="$TMP_ROOT/c14"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  legacy=$(expected_topic "$MESSAGE")
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug" "$legacy" <<'PY'
import io, json, os, subprocess, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
from title_helper import apply_reply
home, slug, legacy = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
context_path = home / "state/ext-context" / (slug + ".json")
context = json.loads(context_path.read_text())
context["topic"] = legacy
payload = dict(context, thread_title="Aceh · ingestion status")
context["request_text"] = "!!! ???"
context_path.write_text(json.dumps(context))
assert poster.thread_name_for(payload, home) == payload["thread_title"]
assert poster.public_topic_name(payload, legacy, home, "!!! ???", payload["thread_title"]) == payload["thread_title"]
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
expected = payload["thread_title"]
def respond(request, **kwargs):
    assert json.loads(request.data)["name"] == expected
    return io.BytesIO(b'{"id":"777777777777777777"}')
with patch.object(poster.urllib.request, "urlopen", respond):
    assert poster.discord_create_thread(payload, legacy)["thread_id"] == "777777777777777777"
payload.pop("thread_title")
(home / "state/ext-inbox" / (slug + ".json")).unlink()
for text in (None, "ship the login fix"):
    if text is None:
        context.pop("request_text")
    else:
        context["request_text"] = text
    context_path.write_text(json.dumps(context))
    expected = legacy
    assert poster.thread_name_for(payload, home) == legacy
    with patch.object(poster.urllib.request, "urlopen", respond):
        assert poster.discord_create_thread(payload, legacy)["thread_id"] == "777777777777777777"
    attempts = []
    def create(request, name):
        attempts.append(name)
        if len(attempts) == 1:
            raise RuntimeError("retry later")
        return {"thread_id": "777777777777777777"}
    assert poster.ensure_topic_thread(payload, {}, home, create) == ""
    assert poster.ensure_topic_thread(payload, {}, home, create) == "777777777777777777"
    assert attempts == [legacy, legacy]
    renames = []
    for state, prefix in (("needs-you", "❓ "), ("done", "✅ "), ("none", "")):
        marked = dict(payload, thread_state=state)
        assert apply_reply(marked, "777777777777777777", home,
            rename_thread=lambda tid, name: renames.append(name)) == "applied"
        assert renames[-1] == prefix + legacy
        assert poster.thread_name_for(marked, home) == legacy
    poster.request_progress_path(payload, home).unlink()
for text in ("x" * 91, "x" * 89 + " next", "first " + "x" * 90):
    text_path = home / "long.txt"
    text_path.write_text(text)
    result = subprocess.run([str(poster.firstmate_root() / "bin/fm-ext-topic.sh"),
        "--text-file", str(text_path), "--origin", "message", "--thread-id", payload["thread_id"],
        "--channel-id", payload["channel_id"], "--message-id", payload["message_id"]],
        capture_output=True, text=True, check=True)
    name = result.stdout.strip()
    assert len(name) <= 90 and name.endswith("…"), name
    if text.startswith("first "):
        assert name == "first…"
PY
  then fail "legacy names, title precedence, marker stability, and length must hold"
  fi
  pass "14 legacy titles and markers stay stable and long tokens fit"
}

test_15_existing_threads_keep_the_winning_name() {
  local home slug legacy
  home="$TMP_ROOT/c15"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  legacy=$(expected_topic "$MESSAGE")
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug" "$legacy" <<'PY'
import io, json, os, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
from title_helper import apply_reply
home, slug, legacy = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
context_path = home / "state/ext-context" / (slug + ".json")
context = json.loads(context_path.read_text())
context["topic"] = legacy
context.pop("request_text")
context_path.write_text(json.dumps(context))
payload = dict(context, thread_title="Aceh · later title", thread_state="done")
thread_id = payload["message_id"]
poster.save_request_thread(payload, thread_id, home, creator="firstmate")
renames = []
assert poster.thread_name_for(payload, home) == legacy
apply_reply(payload, thread_id, home, rename_thread=lambda tid, name: renames.append(name),
            read_thread=lambda tid: legacy)
assert renames == ["✅ " + legacy]
poster.request_progress_path(payload, home).unlink()
context["request_text"] = "ship the login fix"
context["topic"] = context["request_text"]
context_path.write_text(json.dumps(context))
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
def lost_create(request, name):
    assert name == payload["thread_title"]
    raise poster.DiscordSendError("permanent", "already exists", 400, {"code": 160004})
with patch.object(poster.urllib.request, "urlopen", side_effect=OSError("offline")):
    assert poster.ensure_topic_thread(payload, {}, home, lost_create) == thread_id
assert not poster.load_request_topic(payload, home)
renames.clear()
apply_reply(payload, thread_id, home, rename_thread=lambda tid, name: renames.append(name),
            read_thread=lambda tid: legacy)
assert renames == []
for winner in ("InfoConnect · winning title", "❓ InfoConnect · winning title", "ship the login fix"):
    def read_thread(request, **kwargs):
        assert request.get_method() == "GET"
        assert request.full_url.endswith("/channels/" + thread_id)
        return io.BytesIO(json.dumps({"id": thread_id, "name": winner}).encode())
    with patch.object(poster.urllib.request, "urlopen", read_thread):
        assert poster.ensure_topic_thread(payload, {}, home, lost_create) == thread_id
    assert poster.load_request_topic(payload, home)["topic_name"] == winner
    assert poster.load_request_topic(payload, home)["creator"] == "adopted"
    poster.save_request_thread(payload, thread_id, home)
    assert poster.load_thread_record_by_id(thread_id, home)["creator"] == "adopted"
    renames.clear()
    for state in ("done", "needs-you", "none"):
        marked = dict(payload, thread_state=state)
        apply_reply(marked, thread_id, home, rename_thread=lambda tid, name: renames.append(name))
        assert renames == []
        assert poster.load_request_topic(payload, home)["topic_name"] == winner
    poster.request_progress_path(payload, home).unlink()
PY
  then fail "existing threads must retain their original or winning names"
  fi
  pass "15 existing threads keep the winning name"
}

test_16_shared_title_screen_and_nickname_mentions() {
  local home slug
  home="$TMP_ROOT/c16"
  setup_home "$home"
  slug=$(intake_as "$home" "<@!80351110224678912> release status" "$MESSAGE" "$CHANNEL" message)
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import io, json, os, subprocess, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
from title_helper import apply_reply
home, slug = Path(sys.argv[1]), sys.argv[2]
context = json.loads((home / "state/ext-context" / (slug + ".json")).read_text())
assert context["topic"] == "release status"
assert poster.thread_name_for(context, home) == "release status"
root = poster.firstmate_root()
reply = home / "reply.txt"
reply.write_text("Noted, captain.")
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
expected = "release status"
def respond(request, **kwargs):
    assert json.loads(request.data)["name"] == expected
    return io.BytesIO(b'{"id":"777777777777777777"}')
bad_titles = ("Firstmate · inspect /srv/private:", "Firstmate · inspect (/srv/private)",
              'Firstmate · inspect "/srv/private"', "Firstmate · inspect [./private]",
              "Firstmate · inspect (~/.secret)", "T" * 61, "Firstmate\nprivate",
              "Firstmate · secret=hidden", "!!! ???")
for generation, title in enumerate(bad_titles, 1):
    checked = subprocess.run(["bash", str(root / "bin/fm-ext-topic.sh"),
        "--check-title", "--title-file", "-"], input=title, capture_output=True, text=True)
    assert checked.returncode != 0 and not checked.stdout, title
    emitted = subprocess.run(["bash", str(root / "bin/fm-ext-emit.sh"),
        "--request-id", context["request_id"], "--kind", "answer", "--generation", str(generation),
        "--thread-state", "none", "--text-file", str(reply), "--thread-title", title], capture_output=True, text=True)
    assert emitted.returncode != 0, title
    assert not (home / "state/ext-outbox" / f"{slug}.answer.{generation}.json").exists()
    payload = dict(context, thread_title=title)
    assert poster.thread_name_for(payload, home) == "release status", title
    with patch.object(poster.urllib.request, "urlopen", respond):
        assert poster.discord_create_thread(payload, title)["thread_id"] == "777777777777777777"
    poster.save_request_thread(payload, "777777777777777777", home,
        topic_name=title, creating_title=title, creator="firstmate")
    # Discord shows the screened name the create used, never the stored bytes.
    renames = []
    apply_reply(dict(payload, thread_state="done"), "777777777777777777", home,
        rename_thread=lambda tid, name: renames.append(name), read_thread=lambda tid: "release status")
    assert renames == ["✅ release status"], title
    poster.request_progress_path(payload, home).unlink()
title = "  Firstmate · release status  "
checked = subprocess.run(["bash", str(root / "bin/fm-ext-topic.sh"),
    "--check-title", "--title-file", "-"], input=title, capture_output=True, text=True, check=True)
expected = checked.stdout.strip()
subprocess.run(["bash", str(root / "bin/fm-ext-emit.sh"), "--request-id", context["request_id"],
    "--kind", "answer", "--generation", "99", "--thread-state", "none", "--text-file", str(reply),
    "--thread-title", title],
    capture_output=True, text=True, check=True)
emitted = json.loads((home / "state/ext-outbox" / f"{slug}.answer.99.json").read_text())
assert emitted["thread_title"] == expected == "Firstmate · release status"
assert poster.thread_name_for(emitted, home) == expected
with patch.object(poster.urllib.request, "urlopen", respond):
    assert poster.discord_create_thread(emitted, expected)["thread_id"] == "777777777777777777"
PY
  then fail "the shared title screen and nickname mention stripping must agree"
  fi
  pass "16 emit and poster share title validation and strip nickname mentions"
}

# --- 17. a request inside a Firstmate-made topic thread marks its state ------
#
# The captain answers inside the thread, so that reply is its own in-thread
# request: its thread_id is the topic thread and its channel_id the dedicated
# channel. It must rename the very thread it arrived in - clearing the marker,
# marking done, then needs-you again - never stacking prefixes, and leave the
# name the creating request builds on next. A thread this home did not create,
# in the dedicated channel or anywhere else, is never renamed; a rate-limited
# rename still delivers the reply and records the receipt.

test_17_in_thread_requests_mark_their_thread() {
  local home slug out rid2 slug2
  home="$TMP_ROOT/c17"
  setup_home "$home"
  slug=$(intake_as "$home" "InfoConnect v0.5.11 status" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Where are we on ic release?" \
    "InfoConnect · v0.5.11 status" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/InfoConnect · v0.5.11 status" \
    "the creating reply must open the thread"
  assert_contains "$out" "thread-rename=777777777777777777/❓ InfoConnect · v0.5.11 status" \
    "the creating reply must mark the thread needs-you"
  jq -e '.creator == "firstmate"' "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "a Firstmate-created thread must record who created it"

  rid2="discord:${GUILD}:${CHANNEL}:777777777777777777:999999999999999999"
  slug2=$(intake_as "$home" "Yes" 999999999999999999 "777777777777777777" message)
  emit_as "$home" "$rid2" ack 1 "Clearing the marker." "" "none" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "posted-to=777777777777777777 Clearing the marker." \
    "an in-thread reply must post in its own thread"
  assert_contains "$out" "thread-rename=777777777777777777/InfoConnect · v0.5.11 status" \
    "an in-thread request must clear its own thread's marker"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "an in-thread request must not create a thread: $out"

  emit_as "$home" "$rid2" followup 2 "Blocked on your call." "" "needs-you" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ InfoConnect · v0.5.11 status" \
    "a later in-thread marker must not stack on the previous one"

  emit_as "$home" "$RID" followup 2 "Landed." "" "done" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/✅ InfoConnect · v0.5.11 status" \
    "the creating request must build on the name the in-thread change left"

  # A refused title write must leave the reply delivered and receipted.
  emit_as "$home" "$rid2" followup 3 "Still blocked." "" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"rename-fail","outcome":"transient"}')
  assert_contains "$out" "results=sent" "a refused title write must not fail the reply"
  assert_contains "$out" "posted-to=777777777777777777 Still blocked." \
    "a refused in-thread title write must still deliver the reply"
  [ -f "$home/state/ext-outbox/$slug2.followup.3.receipt.json" ] \
    || fail "a refused title write must still record the reply receipt"

  # Only a thread this home created is ever renamed: a captain-made thread in
  # the dedicated channel has no record, and any other channel or a DM is not
  # the dedicated channel at all.
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug2" <<'PY'
import json, os, sys
from pathlib import Path
import outbox_poster as poster
from title_helper import apply_reply
home, slug2 = Path(sys.argv[1]), sys.argv[2]
os.environ["FM_HOME"] = str(home)
context = json.loads((home / "state/ext-context" / (slug2 + ".json")).read_text())
base = {"request_id": context["request_id"], "slug": slug2, "origin": "message",
        "channel_id": context["channel_id"], "thread_id": context["thread_id"],
        "message_id": context["message_id"], "thread_state": "needs-you"}
calls = []
def boom(thread_id, name):
    calls.append(name)
    raise RuntimeError("discord 429 rate limited")
apply_reply(base, "", home, rename_thread=boom)
assert calls == ["❓ InfoConnect · v0.5.11 status"], calls
for guarded in (dict(base, thread_id="444444444444444444"),
                dict(base, channel_id="555555555555555555"),
                dict(base, channel_id="666666666666666666", thread_id="666666666666666666")):
    calls.clear()
    apply_reply(guarded, "", home, rename_thread=boom)
    assert calls == [], guarded
# A tampered stored name never reaches Discord: the title is built on the
# base Discord itself shows, never on the bytes in the record.
record_path = sorted((home / "state/ext-outbox").glob("*.thread.json"))[0]
record = json.loads(record_path.read_text())
record["topic_name"] = "tampered thread name"
record_path.write_text(json.dumps(record))
calls.clear()
apply_reply(base, "", home, rename_thread=lambda tid, name: calls.append(name),
            read_thread=lambda tid: "✅ InfoConnect · v0.5.11 status")
assert calls == ["❓ InfoConnect · v0.5.11 status"], calls
PY
  then fail "in-thread renames must stay inside Firstmate threads"
  fi
  pass "17 an in-thread request marks the state of the thread it arrived in"
}

test_18_adopted_threads_never_take_state_markers() {
  local home slug rid2 slug2 out state generation
  home="$TMP_ROOT/c18"
  setup_home "$home"
  slug=$(intake_as "$home" "InfoConnect v0.5.11 status" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Using your thread." \
    "InfoConnect · v0.5.11 status" "needs-you" >/dev/null
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import io, json, os, sys
from pathlib import Path
from unittest.mock import patch
import outbox_poster as poster
home, slug = Path(sys.argv[1]), sys.argv[2]
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
path = home / "state/ext-outbox" / (slug + ".answer.1.json")
payload = json.loads(path.read_text())
thread_id = payload["message_id"]
name = "InfoConnect · v0.5.11 status"
posted = []
def create(request, title):
    raise poster.DiscordSendError("permanent", "already exists", 400, {"code": 160004})
def fetch(request, **kwargs):
    assert request.get_method() == "GET"
    assert request.full_url.endswith("/channels/" + thread_id)
    return io.BytesIO(json.dumps({"id": thread_id, "name": name}).encode())
def send(request):
    posted.append((request["thread_id"], request["text"]))
    return {"ok": True, "discord_message_id": "900000000000000001"}
with patch.object(poster.urllib.request, "urlopen", fetch):
    assert poster.deliver_one(path, send=send, home=home, create_thread=create) == "sent"
assert posted == [(thread_id, "Using your thread. Aye, captain.")]
record = poster.load_request_topic(payload, home)
assert record["creator"] == "adopted"
assert record["topic_name"] == name
assert record["title"] == {}
assert (path.parent / (slug + ".answer.1.receipt.json")).is_file()
PY
  then fail "recovering a captain-made thread must route without renaming"
  fi
  rid2="discord:${GUILD}:${CHANNEL}:${MESSAGE}:999999999999999999"
  slug2=$(intake_as "$home" "Yes" 999999999999999999 "$MESSAGE" message)
  generation=1
  for state in "needs-you" "done" "none"; do
    emit_as "$home" "$rid2" followup "$generation" "In-thread reply." "" "$state" >/dev/null
    emit_as "$home" "$RID" followup "$generation" "Top-level reply." "" "$state" >/dev/null
    out=$(deliver "$home")
    assert_contains "$out" "posted-to=$MESSAGE In-thread reply." "an adopted thread must deliver in-thread replies"
    assert_contains "$out" "posted-to=$MESSAGE Top-level reply." "an adopted thread must deliver top-level replies"
    [ "$(printf '%s\n' "$out" | grep -c '^thread-rename=')" = 0 ] \
      || fail "neither path may mark an adopted thread: $out"
    [ -f "$home/state/ext-outbox/$slug2.followup.$generation.receipt.json" ] \
      || fail "an in-thread reply must retain its receipt"
    [ -f "$home/state/ext-outbox/$slug.followup.$generation.receipt.json" ] \
      || fail "a top-level reply must retain its receipt"
    jq -e '.creator == "adopted" and .topic_name == "InfoConnect · v0.5.11 status" and (has("title") | not)' \
      "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
      || fail "state changes must leave the adopted thread record untouched"
    generation=$((generation + 1))
  done
  pass "18 adopted threads deliver replies without taking state markers"
}

# --- 19. a record without provenance needs proved ownership ------------------
#
# Records written before creator provenance was kept prove nothing about who
# created the thread, so a state change may rename one only when Discord
# reports this bot as that thread's owner. Another user's thread, an unknown
# owner, and a failed lookup all leave the name alone.

test_19_legacy_records_need_proved_ownership() {
  local home slug
  home="$TMP_ROOT/c19"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import json, os, sys
from pathlib import Path
import outbox_poster as poster
from title_helper import apply_reply
home, slug = Path(sys.argv[1]), sys.argv[2]
os.environ["FM_HOME"] = str(home)
os.environ["DISCORD_BOT_TOKEN"] = "fixture"
context = json.loads((home / "state/ext-context" / (slug + ".json")).read_text())
payload = dict(context, origin="message", slug=slug)
thread_id = payload["message_id"]
poster._bot_user_id = lambda **kwargs: "111111111111111111"
poster.save_request_thread(payload, thread_id, home, topic_name="ship the login fix")

def legacy(state, owner):
    # Rewrite the record as one written before provenance was kept.
    path = poster.request_progress_path(payload, home)
    data = json.loads(path.read_text())
    data.pop("creator", None)
    data["topic_name"] = "ship the login fix"
    path.write_text(json.dumps(data))
    renames = []
    apply_reply(dict(payload, thread_state=state), thread_id, home,
                rename_thread=lambda tid, name: renames.append(name), thread_owner=owner)
    return renames

# The bot owns the thread, so the marker lands and the record gains provenance.
assert legacy("done", lambda tid: "111111111111111111") == ["✅ ship the login fix"]
record = json.loads(poster.request_progress_path(payload, home).read_text())
assert record["creator"] == "firstmate" and record["topic_name"] == "✅ ship the login fix"
# Another user's thread is never renamed.
assert legacy("done", lambda tid: "222222222222222222") == []
# An owner Discord does not report is not proof of anything.
assert legacy("done", lambda tid: "") == []
# A failed lookup leaves the thread alone instead of raising.
def broken(tid):
    raise OSError("discord offline")
assert legacy("done", broken) == []
# An adopted record never even asks.
path = poster.request_progress_path(payload, home)
data = json.loads(path.read_text())
data["creator"] = "adopted"
data["topic_name"] = "ship the login fix"
path.write_text(json.dumps(data))
asked = []
def counted(tid):
    asked.append(tid)
    return "111111111111111111"
def refuse(tid, name):
    raise AssertionError("an adopted thread must never be renamed")
apply_reply(dict(payload, thread_state="done"), thread_id, home, rename_thread=refuse, thread_owner=counted)
assert asked == []
PY
  then fail "a record without provenance must need proved thread ownership"
  fi
  pass "19 a record without provenance needs proved thread ownership"
}

# --- 20. a decision-button request marks the thread it was clicked in -------
#
# A click on a decision post inside a topic thread is its own request with
# origin "button", filed from that thread. Its reply's state must rename the
# thread through the thread's own record exactly like a typed in-thread
# message: a none clears the question mark.

test_20_button_requests_mark_their_thread() {
  local home slug rid2 out
  home="$TMP_ROOT/c20"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Pick a route below." "Aceh · long chats" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "the creating reply must mark the thread needs-you"
  printf '{"key":"key:route-fix:north","occurrence":"1","choice":"option","option_id":1,"option":"North","confirmed":false,"text":"Pick a route","by":"captain","author":"%s","at":"now"}' \
    "$AUTHOR" > "$home/click.json"
  write_text "$home/click.txt" "Decision answer: North"
  rid2="discord:${GUILD}:${CHANNEL}:777777777777777777:888888888888888888"
  home_env "$home" "$INTAKE" --request-id "$rid2" \
    --guild-id "$GUILD" --channel-id "$CHANNEL" --thread-id 777777777777777777 \
    --message-id 888888888888888888 --author "$AUTHOR" \
    --secret-file "$home/config/ext-secret" --text-file "$home/click.txt" \
    --origin button --decision-file "$home/click.json" >/dev/null \
    || fail "the in-thread button request fixture was refused"
  emit_as "$home" "$rid2" answer 1 "Recorded North." "" "none" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "posted-to=777777777777777777 Recorded North." \
    "a button request's answer must post in the thread it was clicked in"
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "a none from an in-thread button request must clear the question mark"
  jq -e '.topic_name == "Aceh · long chats" and .title.last.outcome == "applied"' \
    "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "the thread record must follow the button request's state: $(cat "$home/state/ext-outbox/$slug.thread.json")"
  pass "20 a decision-button request marks the thread it was clicked in"
}

# --- 21. resolving the thread's last open decision clears needs-you ---------
#
# Firstmate never has to remember a separate none: once every decision post
# in a needs-you thread is closed in the ledgers - a click recorded, a typed
# answer, or a captain call answered - the periodic pass clears the marker.
# Two open decisions keep it until the second one resolves, and a needs-you
# marked after the last decision post was asked is a newer question that
# stands.

test_21_resolving_the_last_decision_clears_the_marker() {
  local home slug out
  home="$TMP_ROOT/c21"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Two calls for you below." "Aceh · long chats" "" >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  open_decision_key "$home" north
  open_decision_key "$home" south
  emit_decision_post "$home" "$RID" 2 north needs-you
  emit_decision_post "$home" "$RID" 3 south
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "the first decision post must mark the thread needs-you"
  assert_contains "$out" "posted-to=777777777777777777 Which way should it go?" \
    "decision posts must land in the topic thread"
  out=$(sweep "$home")
  assert_contains "$out" "swept" "the pass must run with both decisions open"
  [ "$(renames_in "$out")" = 0 ] || fail "two open decisions must keep the marker: $out"
  resolve_decision_key "$home" north North
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "an open second decision must keep the marker: $out"
  jq -e '.topic_name == "❓ Aceh · long chats"' "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "the thread must stay marked while a decision is open"
  resolve_decision_key "$home" south South
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "resolving the last open decision must clear the marker"
  jq -e '.topic_name == "Aceh · long chats" and .title.last.outcome == "applied"' \
    "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "the auto-clear must be recorded: $(cat "$home/state/ext-outbox/$slug.thread.json")"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a cleared thread must not be renamed again: $out"
  FM_EXT_NOW_OVERRIDE=$(( $(date +%s) + 120 )) \
    emit_as "$home" "$RID" followup 4 "One more question for you." "" "needs-you" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "a later needs-you must mark the thread again"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a needs-you newer than every decision post must stand: $out"
  pass "21 resolving the thread's last open decision clears needs-you"
}

# --- 22. the real thread name wins over a drifted record ---------------------
#
# The reconciler builds on the name Discord shows, not the stored one. A
# marker the captain took off stays off until the thread's state changes; a
# marker the record never wrote is replaced by the one the inputs ask for.

test_22_drifted_names_reconcile_with_discord() {
  local home slug out
  home="$TMP_ROOT/c22"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Pick a route." "Aceh · long chats" "needs-you" >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  jq -e '.topic_name == "❓ Aceh · long chats"' "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "the record must store the marked name"
  # The captain took the marker off on Discord; a reminder is no state change.
  emit_as "$home" "$RID" followup 2 "Still need your call." "" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"actual","thread_id":"777777777777777777","name":"Aceh · long chats"}')
  [ "$(renames_in "$out")" = 0 ] || fail "a marker the captain removed must stay off for a reminder: $out"
  emit_as "$home" "$RID" followup 3 "Landed." "" "done" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/✅ Aceh · long chats" \
    "the next state change must bring a marker back"
  # The reverse drift: Discord shows a marker the record does not know about.
  emit_as "$home" "$RID" followup 4 "Still carrying on." "" "none" >/dev/null
  out=$(deliver "$home" '{"kind":"actual","thread_id":"777777777777777777","name":"❓ Aceh · long chats"}')
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "a none must remove a prefix the record did not know about"
  emit_as "$home" "$RID" followup 5 "No change." "" "none" >/dev/null
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a name Discord already shows must make no rename call: $out"
  jq -e '.title.last.outcome == "unchanged"' "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "an already-correct name must be recorded as unchanged"
  pass "22 the real thread name wins over a drifted record"
}

# --- 23. rename outcomes are recorded and failures retried -------------------
#
# Every title outcome lands in the thread record. A failed write names the
# error and is retried: a transient failure by the periodic pass, a permanent
# refusal only once the thread gets its next reply.

test_23_rename_failures_are_recorded_and_retried() {
  local home slug out record
  home="$TMP_ROOT/c23"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  record="$home/state/ext-outbox/$slug.thread.json"
  emit_as "$home" "$RID" answer 1 "Looking." "Aceh · long chats" "" >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  emit_as "$home" "$RID" followup 2 "Need your call." "" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"rename-fail","outcome":"transient"}')
  assert_contains "$out" "results=sent" "a failed rename must not fail the reply"
  jq -e '.topic_name == "Aceh · long chats"
    and .title.last.outcome == "failed" and (.title.last.error | test("500"))' "$record" >/dev/null \
    || fail "a failed rename must be recorded with its error: $(cat "$record")"
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "the periodic pass must retry a transient rename failure"
  jq -e '.topic_name == "❓ Aceh · long chats" and .title.last.outcome == "applied"' "$record" >/dev/null \
    || fail "a retried rename must be recorded as applied: $(cat "$record")"
  emit_as "$home" "$RID" final 3 "Landed." "" "done" >/dev/null
  out=$(deliver "$home" '{"kind":"rename-fail","outcome":"permanent"}')
  jq -e '.title.last.outcome == "failed" and .title.refused.name == "✅ Aceh · long chats"' \
    "$record" >/dev/null || fail "a permanent failure must be recorded: $(cat "$record")"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "the periodic pass must leave a permanent failure for the next reply: $out"
  emit_as "$home" "$RID" followup 4 "One more note." "" "" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/✅ Aceh · long chats" \
    "the next reply in the thread must retry a failed rename"
  jq -e '.topic_name == "✅ Aceh · long chats" and .title.last.outcome == "applied"' "$record" >/dev/null \
    || fail "the reply's retry must be recorded: $(cat "$record")"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "an applied rename must not be retried: $out"
  pass "23 rename outcomes are recorded and failures retried"
}

# --- 24. a reminder marked while a decision is open clears with it ----------
#
# The decision post itself marks the thread at once. Firstmate may re-mark
# needs-you after it, as a reminder, while that decision is still open: the
# reminder belongs to that decision, so resolving it still clears the thread.

test_24_reminders_while_a_decision_is_open_clear_with_it() {
  local home slug out
  home="$TMP_ROOT/c24"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "One call for you below." "Aceh · long chats" "" >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 2 north
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "the decision post must mark the thread as soon as it lands"
  emit_as "$home" "$RID" followup 3 "Reminder: the route call above still needs you." "" "needs-you" >/dev/null
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a reminder must keep the decision's marker: $out"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "an open decision must keep the reminder's marker: $out"
  resolve_decision_key "$home" north North
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "resolving the decision the reminder was about must clear the marker"
  jq -e '.topic_name == "Aceh · long chats"' \
    "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "the cleared reminder must be recorded: $(cat "$home/state/ext-outbox/$slug.thread.json")"
  pass "24 a reminder marked while a decision is open clears with it"
}

test_25_unpublished_decisions_do_not_keep_the_marker() {
  local home slug out
  home="$TMP_ROOT/c25"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Calls below." "Aceh · long chats" "" >/dev/null
  deliver "$home" >/dev/null
  open_decision_key "$home" south
  emit_decision_post "$home" "$RID" 2 south
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import json, sys
from pathlib import Path
import outbox_poster as poster
home, slug = Path(sys.argv[1]), sys.argv[2]
path = home / "state/ext-outbox" / (slug + ".followup.2.json")
payload = json.loads(path.read_text())
def refuse(payload):
    raise poster.DiscordSendError("permanent", "discord HTTP 403", 403)
assert poster.deliver_one(path, send=refuse, home=home, react=lambda *args: None) == "terminal-failed"
progress = poster.load_progress(payload, home)
assert progress["posted_count"] == 0 and progress["discord_message_ids"] == []
assert poster.decision_threads(home) == {}
progress.pop("discord_message_ids")
poster.write_progress(payload, progress, home)
assert poster.decision_threads(home, "777777777777777777") == {}
PY
  then fail "a permanent first-send failure must not count as a decision post"
  fi
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 3 north needs-you
  deliver "$home" >/dev/null
  open_decision_key "$home" east
  write_text "$home/partial.txt" "$(printf 'word %.0s' {1..600})captain"
  printf '{"key":"key:route-fix:east","options":[{"label":"North"},{"label":"South"}]}' \
    > "$home/partial-decision.json"
  emit_reply "$home" --request-id "$RID" --kind followup --generation 4 \
    --text-file "$home/partial.txt" --decision-file "$home/partial-decision.json" >/dev/null
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import sys
from pathlib import Path
import outbox_poster as poster
home, slug = Path(sys.argv[1]), sys.argv[2]
sent = []
def partial(payload):
    if sent:
        raise poster.DiscordSendError("permanent", "discord HTTP 403", 403)
    sent.append(payload["thread_id"])
    return {"discord_message_id": "900000000000000001"}
path = home / "state/ext-outbox" / (slug + ".followup.4.json")
assert poster.deliver_one(path, send=partial, home=home, react=lambda *args: None) == "terminal-failed"
assert sent == ["777777777777777777"]
for thread in ("", "777777777777777777"):
    summary = poster.decision_threads(home, thread)["777777777777777777"]
    assert summary["open"] == 2 and summary["closed"] == 0, summary
PY
  then fail "a partially published multi-chunk decision must still count"
  fi
  resolve_decision_key "$home" north North
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a partially published open decision must keep the marker: $out"
  resolve_decision_key "$home" east North
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "an unpublished open decision must not prevent auto-clear"
  jq -e '.topic_name == "Aceh · long chats"' "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "auto-clear must be recorded despite the failed first send"
  emit_as "$home" "$RID" followup 5 "A new question." "" "needs-you" >/dev/null
  deliver "$home" >/dev/null
  jq -e '.topic_name == "❓ Aceh · long chats"' \
    "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "an unpublished decision must not own a new marker: $(cat "$home/state/ext-outbox/$slug.thread.json")"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "the new question must retain its marker: $out"
  pass "25 unpublished decisions do not keep the marker"
}

# --- 26. Firstmate opens a thread no request started ------------------------
#
# fm-ext-open.sh opens one titled thread in the dedicated channel, prints a
# stable request id, and later follow-ups, state renames, and captain replies
# in that thread all route through the ordinary request-thread path.

open_as() {
  local home=$1 key=$2 title=$3 text=$4 textfile
  textfile="$home/open-$key.txt"
  write_text "$textfile" "$text Aye, captain."
  home_env "$home" "$OPEN" --key "$key" --thread-title "$title" --text-file "$textfile"
}

test_26_opened_threads_route_like_request_threads() {
  local home rid rid2 slug out title opened captain
  home="$TMP_ROOT/c26"
  setup_home "$home"
  title="InfoConnect · #532 handbok ranking"
  opened=888888888888888888
  rid=$(open_as "$home" "infoconnect-532" "$title" "Tracking the ranking fix here.") \
    || fail "open must succeed in the dedicated channel"
  case "$rid" in
    "discord:${GUILD}:${CHANNEL}:${CHANNEL}:"[0-9]*) ;;
    *) fail "open must print a dedicated-channel request id, got '$rid'" ;;
  esac
  slug=$(slug_of "$rid")
  jq -e --arg key infoconnect-532 --arg title "$title" \
    '.origin == "open" and .open_key == $key and .topic == $title' \
    "$home/state/ext-context/$slug.json" >/dev/null \
    || fail "the open must be recorded durably with its key and title"
  out=$(home_env "$home" "$OPEN" --key infoconnect-532 --lookup)
  assert_equals "$(printf '%s\n' "$out" | sed -n 1p)" "$rid" "lookup must print the key's request id"
  assert_equals "$(printf '%s\n' "$out" | sed -n 2p)" "pending" "an undelivered open must look pending"
  rid2=$(open_as "$home" "infoconnect-532" "$title" "Tracking the ranking fix here.")
  assert_equals "$rid2" "$rid" "the same key must map to the same request id"
  if open_as "$home" "infoconnect-532" "$title" "A second first message." >/dev/null 2>&1; then
    fail "re-opening a key with a different message must not drop it silently"
  fi
  [ "$(find "$home/state/ext-outbox" -name "$slug.*.json" | wc -l | tr -d ' ')" = 1 ] \
    || fail "re-running an open must not queue a second post"
  [ "$(open_as "$home" "another-item" "$title" "x")" != "$rid" ] \
    || fail "a different key must open a different thread"
  rm -f "$home/state/ext-outbox/$(slug_of "$(home_env "$home" "$OPEN" --key another-item --lookup | sed -n 1p)").answer.1.json"

  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"'"$opened"'"}')
  assert_contains "$out" "thread-create=$CHANNEL/${rid##*:}/$title" "the open must create one titled thread"
  assert_contains "$out" "posted-to=$opened Tracking the ranking fix here." \
    "the first message must post inside the opened thread"
  out=$(home_env "$home" "$OPEN" --key infoconnect-532 --lookup)
  assert_equals "$(printf '%s\n' "$out" | sed -n 2p)" \
    "posted thread=$opened messages=$(jq -r '.discord_message_ids | join(",")' "$home"/state/ext-outbox/*.answer.1.receipt.json)" \
    "lookup must report the thread and message ids from the receipt"

  # A follow-up and a state change land in the same thread.
  emit_as "$home" "$rid" followup 1 "Ranking fix is in review." "" "needs-you" >/dev/null \
    || fail "a follow-up must emit against the opened request id"
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"999999999999999999"}')
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "a follow-up must never open a second thread: $out"
  assert_contains "$out" "posted-to=$opened Ranking fix is in review." "the follow-up must post in the opened thread"
  assert_contains "$out" "thread-rename=$opened/❓ $title" "needs-you must rename the opened thread"

  # Re-running the open after delivery stays a no-op.
  open_as "$home" "infoconnect-532" "$title" "Tracking the ranking fix here." >/dev/null \
    || fail "re-running a delivered open must succeed"
  out=$(deliver "$home")
  assert_not_contains "$out" "posted-to=" "a delivered open must not post again"

  # A captain reply inside the opened thread is an ordinary in-thread request.
  captain=$(intake_as "$home" "looks good, ship it" 123456789012345678 "$opened" message) \
    || fail "a captain reply inside the opened thread must be admitted"
  jq -e --arg t "$opened" '.thread_id == $t and .channel_id == "'"$CHANNEL"'"' \
    "$home/state/ext-inbox/$captain.json" >/dev/null \
    || fail "the in-thread reply must record the opened thread"
  emit_as "$home" "discord:${GUILD}:${CHANNEL}:${opened}:123456789012345678" answer 1 \
    "Shipping it." "" "done" >/dev/null || fail "the in-thread reply must be answerable"
  out=$(deliver "$home")
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "an in-thread reply must not open a thread: $out"
  assert_contains "$out" "posted-to=$opened Shipping it." "the answer must stay in the opened thread"
  assert_contains "$out" "thread-rename=$opened/✅ $title" "the in-thread request must mark the opened thread"
  pass "26 opened threads route like request threads"
}

# --- 27. opens refuse unsafe titles and anything but the dedicated channel ---

test_27_opens_refuse_unsafe_titles_and_other_channels() {
  local home rid slug out rc
  home="$TMP_ROOT/c27"
  setup_home "$home"
  open_as "$home" k1 "fm-ship-login status" "x" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a title naming a task id"
  open_as "$home" k1 "$(printf 'A%.0s' $(seq 61))" "x" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an over-long title"
  home_env "$home" "$OPEN" --key k1 --text-file /dev/null >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "an open without a title"
  open_as "$home" "../escape" "Firstmate · safe" "x" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "a key with path characters"
  [ ! -d "$home/state/ext-context" ] || [ -z "$(ls -A "$home/state/ext-context")" ] \
    || fail "refused opens must record nothing"

  printf '%s\n' "$GUILD:999999999999999990:$AUTHOR" > "$home/config/ext-allowlist"
  open_as "$home" k1 "Firstmate · safe" "x" >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "an allowlist naming no guild for the dedicated channel"
  printf '%s\n%s\n' "$GUILD:$CHANNEL:$AUTHOR" "121212121212121212:$CHANNEL" > "$home/config/ext-allowlist"
  open_as "$home" k1 "Firstmate · safe" "x" >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "an allowlist naming two guilds for the dedicated channel"
  printf '%s\n' "$GUILD:$CHANNEL:$AUTHOR" > "$home/config/ext-allowlist"
  rm -f "$home/config/ext-channel"
  open_as "$home" k1 "Firstmate · safe" "x" >/dev/null 2>&1; rc=$?
  expect_code 1 "$rc" "an open with no dedicated channel"

  # The poster re-checks the channel: a payload whose channel stopped being
  # the dedicated one fails terminally instead of opening a thread anywhere.
  printf '%s\n' "$CHANNEL" > "$home/config/ext-channel"
  rid=$(open_as "$home" k1 "Firstmate · safe" "Hello.") || fail "a safe open must succeed"
  slug=$(slug_of "$rid")
  printf '%s\n' 999999999999999990 > "$home/config/ext-channel"
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"888888888888888888"}')
  assert_contains "$out" "results=terminal-failed" "a non-dedicated open must fail terminally"
  assert_not_contains "$out" "thread-create=" "a non-dedicated open must not create a thread"
  assert_not_contains "$out" "posted-to=" "a non-dedicated open must not post in place"
  printf '%s\n' "$CHANNEL" > "$home/config/ext-channel"
  out=$(home_env "$home" "$OPEN" --key k1 --lookup | sed -n 2p)
  assert_contains "$out" "failed an opened thread may only start in the dedicated channel" \
    "lookup must report why the open failed"
  pass "27 opens refuse unsafe titles and other channels"
}

# --- 28. open delivery is idempotent and reports a missing permission -------

test_28_open_delivery_is_idempotent_and_reports_permissions() {
  local home rid slug out rc err
  home="$TMP_ROOT/c28"
  setup_home "$home"
  rid=$(open_as "$home" mid "Firstmate · thread smoke test" "Hello.") || fail "open must succeed"
  slug=$(slug_of "$rid")
  home_env "$home" "$OUTBOX" begin --slug "$slug" --kind answer --generation 1 >/dev/null
  err="$home/mid.err"
  open_as "$home" mid "Firstmate · thread smoke test" "Hello." >/dev/null 2>"$err"; rc=$?
  expect_code 1 "$rc" "re-running an open while it is mid-delivery"
  assert_grep "mid-delivery" "$err" "a posting marker without a receipt must refuse the open"

  rid=$(open_as "$home" perm "Firstmate · permissions" "Hello.") || fail "open must succeed"
  slug=$(slug_of "$rid")
  out=$(home_env "$home" env PYTHONPATH="$PLUGIN" DISCORD_BOT_TOKEN=test "$PYTHON_BIN" - "$home" <<'PY'
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ["PYTHONPATH"])
import outbox_poster
home = Path(sys.argv[1])
os.environ["FM_HOME"] = str(home)
calls = []
def refuse(url, body, token):
    calls.append(url)
    raise outbox_poster.DiscordSendError("permanent", "discord HTTP 403", 403, {"code": 50013})
outbox_poster._post_thread = refuse
def send(payload):
    raise RuntimeError("nothing may post without the thread")
print("results=" + ",".join(outbox_poster.drain_outbox(send=send, home=home)))
print("calls=" + ",".join(calls))
# An unknown create outcome must never be retried into a second thread.
payload = {"slug": "0" * 64, "request_id": "discord:1:2:2:3", "origin": "open",
           "channel_id": "2", "thread_id": "2", "kind": "answer", "generation": 1}
try:
    outbox_poster.ensure_open_thread(payload, {"open_attempt": True}, home,
                                     create_thread=lambda p, n: {"thread_id": "5"})
except outbox_poster.DiscordSendError as err:
    print("retry=" + err.outcome + " " + str(err))
PY
  )
  assert_contains "$out" "results=terminal-failed" "a missing permission must fail the open terminally"
  assert_contains "$out" "/threads" "the open must start a thread without a parent message"
  assert_contains "$out" "retry=permanent an earlier attempt to open this thread has an unknown outcome" \
    "an unknown create outcome must refuse a second thread"
  out=$(home_env "$home" "$OPEN" --key perm --lookup | sed -n 2p)
  assert_contains "$out" "the bot lacks permission to open threads in the dedicated channel" \
    "lookup must name the missing permission"
  pass "28 open delivery is idempotent and reports permissions"
}

test_29_open_creation_proof_survives_generations_and_failures() {
  local home rid scenario
  for scenario in ambiguous legacy legacy-known record-failure send-failure transient unopened in-flight create-permanent send-permanent; do
    home="$TMP_ROOT/c29-$scenario"
    setup_home "$home"
    rid=$(open_as "$home" item "Firstmate · creation proof" "Hello.") || fail "open must succeed"
    emit_as "$home" "$rid" followup 1 "Update." "Firstmate · creation proof" "" >/dev/null
    emit_as "$home" "$rid" final 1 "Done." "Firstmate · creation proof" "done" >/dev/null
    if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$scenario" <<'PYTEST'
import json, sys
from pathlib import Path
import outbox_poster as poster
home, scenario = Path(sys.argv[1]), sys.argv[2]
path = next((home / "state/ext-outbox").glob("*.answer.1.json"))
payload = json.loads(path.read_text())
creates, sent = [], []
thread = "888888888888888888"
def create(payload, name):
    creates.append(name)
    if scenario == "ambiguous":
        raise poster.DiscordSendError("ambiguous", "create timed out")
    if scenario == "create-permanent":
        raise poster.DiscordSendError("permanent", "discord HTTP 403", 403)
    if scenario == "transient" and len(creates) == 1:
        raise poster.DiscordSendError("transient", "discord HTTP 429", 429)
    return {"thread_id": thread}
def send(payload):
    if scenario == "in-flight" and not sent:
        wait_for_open()
    sent.append(payload["thread_id"])
    if scenario == "send-permanent":
        raise poster.DiscordSendError("permanent", "discord HTTP 403", 403)
    if scenario == "send-failure" and len(sent) == 1:
        raise poster.DiscordSendError("transient", "discord HTTP 429", 429)
    return {"discord_message_id": "900000000000000001"}
def deliver(path):
    return poster.deliver_one(path, send=send, create_thread=create,
                              home=home, react=lambda *args: None)
def wait_for_open():
    before = (len(creates), len(sent))
    for kind in ("followup", "final"):
        sibling = path.with_name(f"{payload['slug']}.{kind}.1.json")
        assert deliver(sibling) == "failed"
        assert sibling.is_file()
        assert not sibling.with_name(sibling.stem + ".failed.json").exists()
    assert (len(creates), len(sent)) == before
if scenario == "unopened":
    wait_for_open()
    assert not creates and not sent
    assert deliver(path) == "sent"
    completion = json.loads(poster.request_progress_path(payload, home).read_text())
    assert completion["opening_posted"] is True
    path.with_name(f"{payload['slug']}.answer.1.receipt.json").unlink()
    poster.progress_path(payload, home).unlink()
elif scenario == "legacy-known":
    poster.write_progress(payload, {"open_attempt": True, "topic_thread_id": thread,
                                   "total": 1, "posted_count": 0}, home)
    assert deliver(path) == "sent"
elif scenario == "legacy":
    poster.write_progress(payload, {"open_attempt": True, "total": 1, "posted_count": 0}, home)
    assert deliver(path) == "terminal-failed"
elif scenario == "record-failure":
    save = poster.save_request_thread
    def refuse_record(*args, **kwargs):
        raise OSError("thread record write failed")
    poster.save_request_thread = refuse_record
    assert deliver(path) == "mid-delivery"
    poster.save_request_thread = save
    assert not sent
    wait_for_open()
elif scenario == "ambiguous":
    assert deliver(path) == "mid-delivery"
    poster.progress_path(payload, home).unlink()
    try:
        poster.ensure_open_thread(payload, {}, home, create)
    except poster.DiscordSendError as err:
        assert err.outcome == "permanent"
    else:
        raise AssertionError("request-wide guard must survive lost generation progress")
    wait_for_open()
elif scenario in ("create-permanent", "send-permanent"):
    assert deliver(path) == "terminal-failed"
elif scenario == "in-flight":
    assert deliver(path) == "sent"
else:
    assert deliver(path) == "failed"
    if scenario == "send-failure":
        assert poster.load_progress(payload, home) is None
        assert poster.load_request_thread(payload, home) == thread
    wait_for_open()
    assert deliver(path) == "sent"
for kind in ("followup", "final"):
    sibling = path.with_name(f"{payload['slug']}.{kind}.1.json")
    result = deliver(sibling)
    expected = ("failed" if scenario in ("ambiguous", "record-failure") else
                "terminal-failed" if scenario in ("legacy", "create-permanent", "send-permanent") else "sent")
    assert result == expected, result
assert len(creates) == (0 if scenario in ("legacy", "legacy-known") else 2 if scenario == "transient" else 1), creates
assert all(destination == thread for destination in sent), sent
if scenario in ("ambiguous", "record-failure"):
    shared = json.loads(poster.request_progress_path(payload, home).read_text())
    assert shared["open_attempt"] is True
    assert not sent
    poster.record_failed(payload, {"ok": False, "reason": "opening outcome unresolved"}, home)
    for kind in ("followup", "final"):
        sibling = path.with_name(f"{payload['slug']}.{kind}.1.json")
        assert deliver(sibling) == "terminal-failed"
    assert len(creates) == 1
PYTEST
    then fail "creation proof must survive $scenario across all generations"
    fi
  done
  pass "29 open creation proof survives generations and failures"
}

test_30_open_guilds_use_shared_allowlist_grammar() {
  local home rule rid scenario
  home="$TMP_ROOT/c30"
  setup_home "$home"
  for rule in "$GUILD:$CHANNEL:" ":$CHANNEL:$AUTHOR" "$GUILD::$AUTHOR" "$GUILD:$CHANNEL:$AUTHOR:extra" "$GUILD"; do
    printf '%s\n' "$rule" > "$home/config/ext-allowlist"
    if open_as "$home" malformed "Firstmate · grammar" "Hello." >/dev/null 2>&1; then
      fail "a rule without a well-formed dedicated-channel admission must refuse: $rule"
    fi
    [ ! -d "$home/state/ext-context" ] || [ -z "$(ls -A "$home/state/ext-context")" ] \
      || fail "refused allowlist rules must publish no context"
    [ ! -d "$home/state/ext-outbox" ] || [ -z "$(ls -A "$home/state/ext-outbox")" ] \
      || fail "refused allowlist rules must queue no post"
  done
  for scenario in scoped channel; do
    rule="$GUILD:$CHANNEL"
    [ "$scenario" = channel ] || rule="$rule:$AUTHOR"
    printf '%s\n%s\n' "$rule" "121212121212121212:$CHANNEL:" > "$home/config/ext-allowlist"
    rid=$(open_as "$home" "$scenario" "Firstmate · grammar" "Hello.") \
      || fail "valid $scenario rules must admit despite a malformed second guild"
    case "$rid" in
      "discord:$GUILD:$CHANNEL:$CHANNEL:"*) ;;
      *) fail "only the valid rule's guild may own the open: $rid" ;;
    esac
  done
  pass "30 open guilds use the shared allowlist grammar"
}

# --- 31. a reply may retitle the thread so its name follows the conversation -
#
# The conversation moved on from the name the creating reply chose, so a later
# reply carries a retitle. It replaces the stored base name, keeps whatever
# marker the thread wears, and every later marker, auto-clear, and reconciliation
# builds on the new name; a plain later title still replaces nothing.

test_31_retitle_follows_the_conversation() {
  local home slug out
  home="$TMP_ROOT/c31"
  setup_home "$home"
  slug=$(intake_as "$home" "where are we on ic release?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Aceh ships this week." "Aceh · ingestion status" "needs-you" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/Aceh · ingestion status" \
    "the creating reply must open the thread"
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · ingestion status" \
    "the creating reply must mark the thread"

  emit_as "$home" "$RID" followup 2 "The IC migration is the blocker now." "" "" \
    "InfoConnect · v0.5.11 migration" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "posted-to=777777777777777777 The IC migration is the blocker now." \
    "a retitle reply must post in its own thread"
  assert_contains "$out" "thread-rename=777777777777777777/❓ InfoConnect · v0.5.11 migration" \
    "a retitle must rename the thread to the new base and keep its marker"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "a retitle must not create a second thread: $out"
  jq -e '.topic_name == "❓ InfoConnect · v0.5.11 migration"' \
    "$home/state/ext-outbox/$slug.thread.json" >/dev/null \
    || fail "the record must store the new base name: $(cat "$home/state/ext-outbox/$slug.thread.json")"

  emit_as "$home" "$RID" final 3 "Migrated." "" "done" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/✅ InfoConnect · v0.5.11 migration" \
    "a later marker must use the retitled base name, not the original"

  emit_as "$home" "$RID" followup 4 "Same topic, more detail." "" "none" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/InfoConnect · v0.5.11 migration" \
    "clearing a marker must keep the retitled base name"

  emit_as "$home" "$RID" followup 5 "Nothing to rename here." >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  [ "$(renames_in "$out")" = 0 ] || fail "a reply without a retitle or state must not rename: $out"

  emit_as "$home" "$RID" followup 6 "Late title." "Aceh · other" "" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  [ "$(printf '%s\n' "$out" | grep -cE '^thread-(create|rename)=')" = 0 ] \
    || fail "a plain later title must still replace nothing: $out"

  emit_as "$home" "$RID" followup 7 "Now it is accounting." "" "needs-you" \
    "InfoConnect · accounting export" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-rename=777777777777777777/❓ InfoConnect · accounting export" \
    "a second retitle must supersede the first"

  # An in-thread request - the captain's typed reply - may retitle the same way.
  rid2="discord:${GUILD}:${CHANNEL}:777777777777777777:999999999999999999"
  intake_as "$home" "what about the ledger import?" 999999999999999999 "777777777777777777" message >/dev/null
  emit_as "$home" "$rid2" followup 1 "Looking at it." "" "" "InfoConnect · ledger import" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ InfoConnect · ledger import" \
    "an in-thread reply must be able to retitle the thread it arrived in"
  emit_as "$home" "$rid2" followup 2 "Still on it." "" "done" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/✅ InfoConnect · ledger import" \
    "a marker after an in-thread retitle must use the new base name"
  emit_as "$home" "$rid2" followup 3 "Need a detail." "" "needs-you" >/dev/null
  deliver "$home" >/dev/null
  emit_as "$home" "$rid2" followup 4 "The topic moved." "" "" "InfoConnect · ledger export" >/dev/null
  out=$(deliver "$home" '{"kind":"actual","thread_id":"777777777777777777","name":"InfoConnect · ledger import"}')
  assert_contains "$out" "thread-rename=777777777777777777/InfoConnect · ledger export" \
    "a retitle must preserve the captain's cleared marker"
  assert_not_contains "$out" "❓" "a retitle must not restore a manually cleared marker"
  pass "31 a retitle renames the thread and every later marker builds on it"
}

# --- 32. retitles pass the shared screen and stay inside Firstmate threads ---
#
# A retitle carries exactly the bounds and safety screen a creating title
# passes, so an unsafe, multi-line, or over-long one is ignored rather than renamed onto a
# thread. A thread this home did not create is never retitled either, and the
# reply text always posts.

test_32_retitles_are_screened_and_never_leave_home() {
  local home slug out rc
  home="$TMP_ROOT/c32"
  setup_home "$home"
  slug=$(intake_as "$home" "ship the login fix" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "On it." "Aceh · login fix" "" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}')
  assert_contains "$out" "thread-create=$CHANNEL/$MESSAGE/Aceh · login fix" "the thread must exist"

  local generation bad reason
  generation=2
  for reason in safety 'at most 60 characters' 'one line'; do
    case "$generation" in
      2) bad='fix fm-ship-login now' ;;
      3) bad=$(printf 'A%.0s' $(seq 61)) ;;
      4) bad=$'two\nlines' ;;
    esac
    emit_as "$home" "$RID" followup "$generation" "Reply remains intact." "" "" "$bad" \
      >/dev/null 2>"$home/retitle-warning"; rc=$?
    expect_code 0 "$rc" "a rejected retitle must still queue its reply"
    assert_contains "$(cat "$home/retitle-warning")" 'warning: thread retitle ignored' "missing retitle warning"
    assert_contains "$(cat "$home/retitle-warning")" "$reason" "missing rejection reason"
    jq -e '.text == "Reply remains intact. Aye, captain." and (has("thread_retitle") | not)' \
      "$home/state/ext-outbox/$slug.followup.$generation.json" >/dev/null \
      || fail "a rejected retitle must leave only the unchanged reply"
    generation=$((generation + 1))
  done
  emit_as "$home" "$RID" followup 5 "Both flags." "Aceh · login fix" "" "InfoConnect · migration" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/InfoConnect · migration" \
    "an explicit retitle must win over a later creation title"
  emit_as "$home" "$RID" followup 6 "x" "" "done" "InfoConnect · migration" >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "a retitle with a state"
  deliver "$home" >/dev/null

  # An in-thread request whose thread this home did not create: the reply posts
  # and the thread keeps its name.
  rid2="discord:${GUILD}:${CHANNEL}:555555555555555555:888888888888888888"
  intake_as "$home" "hello from your thread" 888888888888888888 "555555555555555555" message >/dev/null
  emit_as "$home" "$rid2" answer 1 "Answering here." "" "" "Firstmate · not my thread" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "posted-to=555555555555555555 Answering here." \
    "a retitle must never block the reply text"
  assert_not_contains "$out" "thread-rename=555555555555555555" \
    "a thread this home did not create must never be retitled"

  # And the poster refuses an unusable retitle field, wherever it came from.
  if ! home_env "$home" env PYTHONPATH="$PLUGIN:$TMP_ROOT" "$PYTHON_BIN" - "$home" "$slug" <<'PY'
import json, os, sys
from pathlib import Path
import outbox_poster as poster
from title_helper import apply_reply
home, slug = Path(sys.argv[1]), sys.argv[2]
os.environ["FM_HOME"] = str(home)
context = json.loads((home / "state/ext-context" / (slug + ".json")).read_text())
base = {"request_id": context["request_id"], "slug": slug, "origin": "message",
        "channel_id": context["channel_id"], "thread_id": context["thread_id"],
        "message_id": context["message_id"]}
calls = []
def rename(thread_id, name):
    calls.append(name)
assert json.loads((home / "state/ext-outbox" / (slug + ".thread.json")).read_text())["creator"] == "firstmate"
for bad in ("fm-ship-login now", "A" * 61, "two\nlines", "", 7, None):
    calls.clear()
    apply_reply(dict(base, thread_retitle=bad), "777777777777777777", home, rename_thread=rename)
    assert calls == [], bad
# A good retitle reaches the thread under the marker its inputs ask for, and
# a thread with no record of ours never does.
calls.clear()
apply_reply(dict(base, thread_retitle="InfoConnect · ledger import"), "777777777777777777", home,
            rename_thread=rename)
assert calls == ["✅ InfoConnect · ledger import"], calls
# A live title that cannot be read is never guessed at.
def unreadable(thread_id):
    raise RuntimeError("unreadable")
for read in (lambda _: "", unreadable):
    calls.clear()
    apply_reply(dict(base, thread_retitle="InfoConnect · ledger export"), "777777777777777777", home,
                rename_thread=rename, read_thread=read)
    assert calls == [], calls
for guarded in (dict(base, thread_retitle="InfoConnect · ledger import", thread_id="444444444444444444"),
                dict(base, thread_retitle="InfoConnect · ledger import", channel_id="555555555555555555",
                     thread_id="555555555555555555")):
    calls.clear()
    apply_reply(guarded, "", home, rename_thread=rename)
    assert calls == [], guarded
PY
  then fail "an unusable retitle or a foreign thread must never be retitled"
  fi
  pass "32 retitles are screened and never leave their own thread"
}

# --- 33. retitles are best effort: failures retry, the reply always posts ----
#
# A refused retitle rename leaves the reply and its receipt durable, records
# the wanted name, and is retried by the next reply and by the periodic pass.
# An opened thread's title is its base name only until a retitle replaces it.

test_33_retitle_retries_and_opened_threads_follow() {
  local home slug out record title opened rid
  home="$TMP_ROOT/c33"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  record="$home/state/ext-outbox/$slug.thread.json"
  emit_as "$home" "$RID" answer 1 "Looking." "Aceh · long chats" "" >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  emit_as "$home" "$RID" followup 2 "Now about the IC migration." "" "" \
    "InfoConnect · v0.5.11 migration" >/dev/null
  out=$(deliver "$home" '{"kind":"rename-fail","outcome":"transient"}')
  assert_contains "$out" "results=sent" "a failed retitle must not fail the reply"
  assert_contains "$out" "posted-to=777777777777777777 Now about the IC migration." \
    "a failed retitle must still post the reply"
  [ -f "$home/state/ext-outbox/$slug.followup.2.receipt.json" ] \
    || fail "a failed retitle must still record the reply receipt"
  jq -e '.title.last.outcome == "failed"
    and .topic_name == "Aceh · long chats"' "$record" >/dev/null \
    || fail "a failed retitle must be recorded with the name it wanted: $(cat "$record")"
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/InfoConnect · v0.5.11 migration" \
    "the periodic pass must retry a failed retitle toward the new base name"
  jq -e '.topic_name == "InfoConnect · v0.5.11 migration" and .title.last.outcome == "applied"' "$record" >/dev/null \
    || fail "a retried retitle must be recorded as applied: $(cat "$record")"

  emit_as "$home" "$RID" followup 3 "Still on the migration." "" "needs-you" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ InfoConnect · v0.5.11 migration" \
    "a marker after a retitle must use the new base name"
  [ "$(renames_in "$out")" = 1 ] || fail "a marker alone must rename once: $out"

  # An opened thread follows the same rule: its title is its base name until a
  # retitle replaces it, and later markers build on the replacement.
  title="InfoConnect · #532 handbok ranking"
  opened=888888888888888888
  rid=$(open_as "$home" infoconnect-532 "$title" "Tracking the ranking fix here.") \
    || fail "open must succeed in the dedicated channel"
  deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"'"$opened"'"}' >/dev/null
  emit_as "$home" "$rid" followup 1 "Ranking shipped; the migration is next." "" "" \
    "InfoConnect · v0.5.11 migration" >/dev/null
  out=$(deliver "$home" '{"kind":"thread","request":"'"$rid"'","thread_id":"'"$opened"'"}')
  assert_contains "$out" "thread-rename=$opened/InfoConnect · v0.5.11 migration" \
    "a retitle must rename an opened thread"
  emit_as "$home" "$rid" final 2 "Done." "" "done" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=$opened/✅ InfoConnect · v0.5.11 migration" \
    "a marker after retitling an opened thread must use the new base name"
  [ "$(printf '%s\n' "$out" | grep -c '^thread-create=')" = 0 ] \
    || fail "an opened thread must never be opened twice: $out"
  pass "33 retitles retry and opened threads follow the conversation"
}

# --- 34. emit requires a creating title and an answer or final state --------
#
# The emitted payloads alone show the guard; these call emit directly, never
# through the legacy-shape helper above.

test_34_emit_requires_creating_title_and_terminal_state() {
  local home slug out kind inthread
  home="$TMP_ROOT/c34"
  setup_home "$home"
  slug=$(intake_as "$home" "how is ingestion going?" "$MESSAGE" "$CHANNEL" message)
  write_text "$home/reply.txt" "Looking. Aye, captain."
  if out=$(home_env "$home" "$EMIT" --request-id "$RID" --kind ack --generation 1 \
    --text-file "$home/reply.txt" 2>&1); then
    fail "an untitled thread-creating ack must be refused"
  fi
  assert_contains "$out" "--thread-title" "the title refusal must name the flag"
  assert_contains "$out" "<Project> · <topic>" "the title refusal must name the format"
  [ "$(printf '%s\n' "$out" | wc -l)" = 1 ] || fail "the title refusal must be one line: $out"
  [ ! -e "$home/state/ext-outbox/$slug.ack.1.json" ] || fail "a refused ack must publish nothing"
  for kind in answer final; do
    if out=$(home_env "$home" "$EMIT" --request-id "$RID" --kind "$kind" --generation 1 \
      --thread-title "Aceh · ingestion" --text-file "$home/reply.txt" 2>&1); then
      fail "an $kind without a thread state must be refused"
    fi
    assert_contains "$out" "--thread-state needs-you|done|none" "the $kind state refusal must name the flag"
    [ "$(printf '%s\n' "$out" | wc -l)" = 1 ] || fail "the state refusal must be one line: $out"
    [ ! -e "$home/state/ext-outbox/$slug.$kind.1.json" ] || fail "a refused $kind must publish nothing"
  done
  home_env "$home" "$EMIT" --request-id "$RID" --kind ack --generation 1 \
    --thread-title "Aceh · ingestion" --text-file "$home/reply.txt" >/dev/null \
    || fail "a titled ack must post without a thread state"
  home_env "$home" "$EMIT" --request-id "$RID" --kind answer --generation 1 --thread-state none \
    --thread-title "Aceh · ingestion" --text-file "$home/reply.txt" >/dev/null \
    || fail "an answer with state none must post"
  jq -e '.thread_state == "none"' "$home/state/ext-outbox/$slug.answer.1.json" >/dev/null \
    || fail "state none must be recorded in the answer payload"
  # Once the thread exists, later replies need no title.
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  home_env "$home" "$EMIT" --request-id "$RID" --kind followup --generation 1 \
    --text-file "$home/reply.txt" >/dev/null \
    || fail "an untitled followup into an existing thread must post without a state"
  home_env "$home" "$EMIT" --request-id "$RID" --kind final --generation 1 --thread-state "done" \
    --text-file "$home/reply.txt" >/dev/null \
    || fail "an untitled final into an existing thread must post"
  # A request filed inside a thread never creates one.
  inthread="discord:${GUILD}:${CHANNEL}:${THREAD}:444444444444444445"
  intake_as "$home" "and the evals?" 444444444444444445 "$THREAD" message >/dev/null
  home_env "$home" "$EMIT" --request-id "$inthread" --kind ack --generation 1 \
    --text-file "$home/reply.txt" >/dev/null \
    || fail "an untitled reply to an in-thread request must post"
  # Outside the dedicated channel a top-level request keeps its route untitled.
  home="$TMP_ROOT/c34-outside"
  setup_home "$home"
  intake_as "$home" "how is ingestion going?" "$MESSAGE" "$CHANNEL" message >/dev/null
  printf '%s\n' 999999999999999999 > "$home/config/ext-channel"
  write_text "$home/reply.txt" "Looking. Aye, captain."
  home_env "$home" "$EMIT" --request-id "$RID" --kind ack --generation 1 \
    --text-file "$home/reply.txt" >/dev/null \
    || fail "an untitled reply outside the dedicated channel must post"
  pass "34 emit requires a creating title and an answer or final state"
}

# --- 35. an open decision owns the marker until the last one closes ---------
#
# A later reply may ask for none or done, but an open question in the thread
# must stay visible: the thread keeps needs-you, and the requested state lands
# only once the last decision post closes. Two requests in a row defer in
# order, so the newest asked-for state is the one that lands.

test_35_open_decisions_keep_the_marker_and_defer_the_reply_state() {
  local home slug record out
  home="$TMP_ROOT/c35"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  record="$home/state/ext-outbox/$slug.thread.json"
  emit_as "$home" "$RID" answer 1 "Two calls for you below." "Aceh · long chats" needs-you >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 2 north needs-you
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] \
    || fail "a thread already marked needs-you must not be renamed again: $out"
  jq -e '.topic_name == "❓ Aceh · long chats"' "$record" >/dev/null \
    || fail "the decision post must keep the thread needs-you: $(cat "$record")"
  emit_as "$home" "$RID" followup 3 "Carrying on with the rest." "" none >/dev/null
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] \
    || fail "a none while a decision is open must not rename the thread: $out"
  jq -e '.topic_name == "❓ Aceh · long chats"' "$record" >/dev/null \
    || fail "the none must wait behind the open decision: $(cat "$record")"
  emit_as "$home" "$RID" followup 4 "Everything else landed." "" "done" >/dev/null
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] \
    || fail "a done while a decision is open must not rename the thread: $out"
  jq -e '.topic_name == "❓ Aceh · long chats"' "$record" >/dev/null \
    || fail "the done must wait behind the open decision: $(cat "$record")"
  emit_as "$home" "$RID" followup 5 "Still waiting for your direction." "" needs-you >/dev/null
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a reminder must keep the question marker: $out"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "the open decision must keep the marker: $out"
  resolve_decision_key "$home" north North
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/✅ Aceh · long chats" \
    "the deferred done must land when the last decision closes"
  jq -e '.topic_name == "✅ Aceh · long chats"' "$record" >/dev/null \
    || fail "the applied done must be recorded: $(cat "$record")"
  # The same rule for none: a deferral applies the bare name.
  open_decision_key "$home" south
  emit_decision_post "$home" "$RID" 6 south needs-you
  deliver "$home" >/dev/null
  emit_as "$home" "$RID" followup 7 "Nothing else is waiting." "" none >/dev/null
  out=$(deliver "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "the second question must keep its marker: $out"
  resolve_decision_key "$home" south South
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "a deferred none must restore the bare name when the last decision closes"
  jq -e '.topic_name == "Aceh · long chats"' "$record" >/dev/null \
    || fail "the applied none must be recorded: $(cat "$record")"
  pass "35 open decisions keep the marker and defer the reply's state"
}

# --- 36. an open decision marks the thread at once, on the captain's words ---
#
# A decision post delivered without a thread state still marks its thread as
# soon as Discord permits. The captain's own words stay the base for good: a
# marker he swapped is replaced by the one an open decision asks for at the
# next change, and a later retitle never replaces his words.

test_36_open_decisions_mark_the_thread_on_the_captains_words() {
  local home slug record out
  home="$TMP_ROOT/c36"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  record="$home/state/ext-outbox/$slug.thread.json"
  emit_as "$home" "$RID" answer 1 "Looking into it." "Aceh · long chats" none >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 2 north
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "an unmarked decision post must mark its thread at once"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "an already-marked thread must not be renamed again: $out"
  emit_as "$home" "$RID" followup 3 "Still on it." "" none >/dev/null
  out=$(deliver "$home" '{"kind":"actual","thread_id":"777777777777777777","name":"✅ Aceh · compaction recap"}')
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · compaction recap" \
    "the open decision's marker must come back on the captain's own words"
  jq -e '.title.manual_base == "Aceh · compaction recap"' "$record" >/dev/null \
    || fail "the captain's words must be kept: $(cat "$record")"
  resolve_decision_key "$home" north North
  emit_as "$home" "$RID" followup 4 "Naming this for the migration." "" "" "Aceh · migration" >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · compaction recap" \
    "closing the decision must clear the marker"
  assert_not_contains "$out" "Aceh · migration" "a retitle must never replace the captain's words"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "a settled thread must not be renamed again: $out"
  pass "36 open decisions mark the thread at once, on the captain's words"
}

test_36b_reassert_stays_best_effort_and_never_unarchives() {
  local home slug record out
  home="$TMP_ROOT/c36b"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  record="$home/state/ext-outbox/$slug.thread.json"
  emit_as "$home" "$RID" answer 1 "Looking into it." "Aceh · long chats" none >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 2 north
  out=$(deliver "$home" '{"kind":"rename-fail","outcome":"permanent"}')
  [ "$(renames_in "$out")" = 0 ] || fail "a refused rename must never fail delivery: $out"
  jq -e '.title.last.outcome == "failed" and .title.refused.name == "❓ Aceh · long chats"' "$record" >/dev/null \
    || fail "an archived thread's refusal must be recorded as permanent: $(cat "$record")"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "the sweep must not retry a permanent refusal: $out"
  emit_as "$home" "$RID" followup 3 "Still need your call." "" needs-you >/dev/null
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "the next reply in the thread must retry the refused marker"
  jq -e '.title.last.outcome == "applied" and .topic_name == "❓ Aceh · long chats"' "$record" >/dev/null \
    || fail "the reply's retry must be recorded: $(cat "$record")"
  pass "36b reassert stays best effort and never unarchives"
}

test_36c_an_unreadable_ledger_leaves_the_title_until_it_recovers() {
  local home out
  home="$TMP_ROOT/c36c"
  setup_home "$home"
  intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message >/dev/null
  emit_as "$home" "$RID" answer 1 "Looking into it." "Aceh · long chats" none >/dev/null
  deliver "$home" >/dev/null
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 2 north
  out=$(deliver "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · long chats" \
    "the decision post must mark the thread"
  emit_as "$home" "$RID" followup 3 "Continuing." "" none "Aceh · rollout" >/dev/null
  out=$(deliver "$home" '{"kind":"decision-ledger-offline"}')
  assert_contains "$out" "results=sent" "an unavailable ledger must leave delivery intact"
  [ "$(renames_in "$out")" = 0 ] || fail "an unavailable ledger must leave the title alone: $out"
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/❓ Aceh · rollout" \
    "recovery must apply the requested title while the question is still open"
  resolve_decision_key "$home" north North
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · rollout" \
    "the state requested during the outage must land after the decision closes"
  pass "36c an unreadable ledger leaves the title until it recovers"
}

test_36d_sweep_rechecks_after_concurrent_publication() {
  local home slug out
  home="$TMP_ROOT/c36d"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  emit_as "$home" "$RID" answer 1 "Looking into it." "Aceh · long chats" none >/dev/null
  deliver "$home" >/dev/null
  open_decision_key "$home" north
  emit_decision_post "$home" "$RID" 2 north needs-you
  deliver "$home" >/dev/null
  emit_as "$home" "$RID" followup 3 "The review is complete." "" "done" >/dev/null
  deliver "$home" >/dev/null
  resolve_decision_key "$home" north North
  open_decision_key "$home" south
  emit_decision_post "$home" "$RID" 4 south
  out=$(sweep "$home" '{"kind":"post-after-ledger-read","file":"'"$slug"'.followup.4.json"}')
  [ -f "$home/state/ext-outbox/$slug.followup.4.receipt.json" ] \
    || fail "the second decision must land before the PATCH check"
  [ "$(renames_in "$out")" = 0 ] \
    || fail "a decision published before PATCH must prevent the obsolete done write: $out"
  resolve_decision_key "$home" south South
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/✅ Aceh · long chats" \
    "auto-clear must retain the deferred done through a concurrent publication"
  pass "36d a decision published before PATCH prevents an obsolete title write"
}

test_36e_targeted_lookup_includes_cross_thread_replacements() {
  local home slug out
  home="$TMP_ROOT/c36e"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  open_decision_key "$home" north
  if ! home_env "$home" env PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$home" "$slug" "$RID" <<'PY'
import sys
from pathlib import Path
from outbox_poster import write_progress

home = Path(sys.argv[1])
payload = {"slug": sys.argv[2], "kind": "followup", "generation": 1}
progress = {"request_id": sys.argv[3], "topic_thread_id": "777777777777777777",
            "decision": {"key": "key:route-fix:north"}, "buttons": True,
            "discord_message_ids": ["900000000000000001"], "posted_at": 1}
write_progress(payload, progress, home)
write_progress(dict(payload, generation=2), dict(progress, topic_thread_id="888888888888888888",
               discord_message_ids=["900000000000000002"], posted_at=2), home)
(home / "state" / "ext-outbox" / "000-unrelated.progress.json").write_text('{"decision":invalid')
PY
  then fail "could not publish the test decision posts"
  fi
  out=$(home_env "$home" "$DECISION" threads --thread 777777777777777777) \
    || fail "a targeted lookup must skip malformed progress in unrelated threads"
  jq -es 'length == 1 and .[0].open == 0 and .[0].closed == 1' <<<"$out" >/dev/null \
    || fail "a newer button post in a different thread must supersede the old one: $out"
  pass "36e targeted lookups skip unrelated progress and honor cross-thread replacements"
}

# --- 37. a free-text question is a decision with no buttons -----------------
#
# A needs-you question can record a decision with no options, so the thread
# keeps its marker and clears it only when the answer reaches the decision's
# own ledger - here a typed reply recorded on the worker's key. No button post
# is planned for it.

test_37_free_text_question_records_a_decision_without_buttons() {
  local home slug record out threads message
  home="$TMP_ROOT/c37"
  setup_home "$home"
  slug=$(intake_as "$home" "how do long chats compact?" "$MESSAGE" "$CHANNEL" message)
  record="$home/state/ext-outbox/$slug.thread.json"
  emit_as "$home" "$RID" answer 1 "Looking into it." "Aceh · long chats" none >/dev/null
  deliver "$home" '{"kind":"thread","request":"'"$RID"'","thread_id":"777777777777777777"}' >/dev/null
  open_decision_key "$home" north
  emit_free_text_decision "$home" "$RID" 2 north needs-you
  jq -e '.decision.options == []' "$home/state/ext-outbox/$slug.followup.2.json" >/dev/null \
    || fail "the free-text question must record a decision with no options"
  write_text "$home/post-3.txt" "Pick a route, captain:
1. North
2. South
Reply with the number."
  if out=$(emit_reply "$home" --request-id "$RID" --kind followup --generation 3 \
    --text-file "$home/post-3.txt" --decision-file "$home/decision-2.json" \
    --thread-state needs-you 2>&1); then
    fail "a zero-option decision must refuse choice-shaped text"
  fi
  assert_contains "$out" "no options" "the refusal must say a choice needs its options"
  out=$(deliver "$home" '{"kind":"discord-http"}')
  assert_contains "$out" "posted-to=777777777777777777 Which way should the migration go?" \
    "the free-text question must land in the thread as plain text"
  message=$(sed -n 's/^discord-post=//p' <<<"$out")
  jq -e 'has("components") | not' <<<"$message" >/dev/null \
    || fail "the free-text Discord message must have no interactive components: $message"
  jq -e '.topic_name == "❓ Aceh · long chats"' "$record" >/dev/null \
    || fail "the free-text question must mark the thread needs-you: $(cat "$record")"
  threads=$(home_env "$home" "$DECISION" threads --thread 777777777777777777)
  assert_contains "$threads" '"open":1' "the free-text question must count as an open decision"
  out=$(sweep "$home")
  [ "$(renames_in "$out")" = 0 ] || fail "the open question must keep the marker: $out"
  resolve_decision_key "$home" north "go north"
  out=$(sweep "$home")
  assert_contains "$out" "thread-rename=777777777777777777/Aceh · long chats" \
    "recording the answer must clear the question's marker"
  jq -e '.topic_name == "Aceh · long chats"' "$record" >/dev/null \
    || fail "the cleared free-text question must be recorded: $(cat "$record")"
  open_decision_key "$home" south
  emit_decision_post "$home" "$RID" 3 south needs-you
  out=$(deliver "$home" '{"kind":"discord-http"}')
  message=$(sed -n 's/^discord-post=//p' <<<"$out")
  jq -e 'any(.components[].components[]; .type == 2 and .label == "Discuss")' <<<"$message" >/dev/null \
    || fail "the same Discord sender and click route must publish buttons for a choice: $message"
  pass "37 a free-text question is a decision with no buttons"
}

test_1_top_level_replies_share_one_thread
test_2_in_thread_requests_stay_put
test_2b_top_level_slash_shows_its_command_and_gets_a_thread
test_2c_long_slash_command_shows_in_full_before_the_reply
test_2d_slash_command_post_failures_retry_once_and_fall_back
test_2e_long_slash_command_rest_survives_a_temporary_refusal
test_2f_slash_reply_starts_the_thread
test_3_thread_failure_falls_back_without_loss
test_4_topic_names_bounded_and_threads_admit_nobody
test_5_thread_record_expires_with_retention

test_6_tampered_names_fall_back_and_titles_are_screened
test_7_resumed_chunks_keep_their_destination
test_8_pending_skips_thread_records

test_9_concurrent_generations_reuse_existing_thread
test_10_outside_channel_keeps_its_route
test_11_titles_win_and_empty_falls_back_to_label_time
test_12_title_creates_and_states_rename
test_13_rename_never_blocks_and_never_leaves_home
test_14_legacy_titles_markers_and_long_tokens
test_15_existing_threads_keep_the_winning_name
test_16_shared_title_screen_and_nickname_mentions
test_17_in_thread_requests_mark_their_thread
test_18_adopted_threads_never_take_state_markers
test_19_legacy_records_need_proved_ownership
test_20_button_requests_mark_their_thread
test_21_resolving_the_last_decision_clears_the_marker
test_22_drifted_names_reconcile_with_discord
test_23_rename_failures_are_recorded_and_retried
test_24_reminders_while_a_decision_is_open_clear_with_it
test_25_unpublished_decisions_do_not_keep_the_marker
test_26_opened_threads_route_like_request_threads
test_27_opens_refuse_unsafe_titles_and_other_channels
test_28_open_delivery_is_idempotent_and_reports_permissions
test_29_open_creation_proof_survives_generations_and_failures
test_30_open_guilds_use_shared_allowlist_grammar
test_31_retitle_follows_the_conversation
test_32_retitles_are_screened_and_never_leave_home
test_33_retitle_retries_and_opened_threads_follow
test_34_emit_requires_creating_title_and_terminal_state
test_35_open_decisions_keep_the_marker_and_defer_the_reply_state
test_36_open_decisions_mark_the_thread_on_the_captains_words
test_36b_reassert_stays_best_effort_and_never_unarchives
test_36c_an_unreadable_ledger_leaves_the_title_until_it_recovers
test_36d_sweep_rechecks_after_concurrent_publication
test_36e_targeted_lookup_includes_cross_thread_replacements
test_37_free_text_question_records_a_decision_without_buttons

echo "all fm-ext-topic-threads tests passed"
