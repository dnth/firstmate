#!/usr/bin/env bash
# Behavior tests for the gateway plugin's Discord destination resolution and
# its message paths: the dedicated channel, replies to Firstmate's own posts,
# and the seen/warning reactions on the captain's message.
#
# Hermetic: no Discord network, no real token, no gateway process. Python
# drives contrib/hermes-gateway-firstmate-comms/intake.py with synthetic
# MessageEvent shapes mirroring the installed Hermes 0.20.5 Discord adapter
# (_build_slash_event plus the interaction's guild/message ids, and the text
# message event built by _handle_message) and asserts the task-local
# pre_gateway_dispatch -> handle_fm_command contract. Reactions go to a local
# stand-in for Discord's REST edge.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
JQ_DIR=$(command -v jq 2>/dev/null) && JQ_DIR=$(dirname "$JQ_DIR") || JQ_DIR=
[ -n "$JQ_DIR" ] && BASE_PATH="$JQ_DIR:$BASE_PATH"
PYTHON_BIN=$(command -v python3) || fail "test needs python3"
PYTHON_DIR=$(dirname "$PYTHON_BIN")
BASE_PATH="$PYTHON_DIR:$BASE_PATH"
TMP_ROOT=$(fm_test_tmproot fm-ext-plugin-dest)
# register() records the gateway in firstmate_home(); never the runner's home.
export FM_HOME="$TMP_ROOT/default-home"

PLUGIN="$ROOT/contrib/hermes-gateway-firstmate-comms"

GUILD=111111111111111111
CHANNEL=222222222222222222
AUTHOR=555555555555555555
DENIED=666666666666666666

setup_home() {
  local home=$1
  mkdir -p "$home/config"
  : > "$home/config/ext-bridge"
  printf 'test-secret\n' > "$home/config/ext-secret"
  chmod 600 "$home/config/ext-secret"
  printf '%s\n' "$GUILD:$CHANNEL:$AUTHOR" > "$home/config/ext-allowlist"
}

plugin_env() {
  # Global skill folders stay empty unless a case names its own, so the
  # runner's ~/.agents/skills never leaks into a case.
  GUILD="$GUILD" CHANNEL="$CHANNEL" AUTHOR="$AUTHOR" DENIED="$DENIED" \
  FM_EXT_GLOBAL_SKILL_DIRS="${FM_EXT_GLOBAL_SKILL_DIRS-}" \
  FM_EXT_HIDDEN_SKILLS="${FM_EXT_HIDDEN_SKILLS-}" \
  FM_EVENTS_DIR="$TMP_ROOT/fixtures" \
  PYTHONPATH="$PLUGIN" "$PYTHON_BIN" - "$1" "$ROOT" "$PLUGIN"
}

# Shared synthetic events and a recording REST edge for the message-path cases.
mkdir -p "$TMP_ROOT/fixtures"
cat > "$TMP_ROOT/fixtures/fmevents.py" <<'PY'
"""Synthetic Hermes 0.20.5 Discord events and a local REST edge."""
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

G, C, A = os.environ["GUILD"], os.environ["CHANNEL"], os.environ["AUTHOR"]
DEFAULT, REPLY, MEMBER_JOIN = 0, 19, 7


def message(msgid, text, author=A, channel=C, thread=None, kind=DEFAULT,
            bot=False, edited=False, webhook=None, reply_to=None, reply_text=None):
    """A guild text message as _handle_message builds it; raw is the Message."""
    chat = thread or channel
    source = SimpleNamespace(
        platform=SimpleNamespace(value="discord"), chat_id=chat,
        chat_type="thread" if thread else "group", user_id=author,
        user_name="u", thread_id=thread,
        parent_chat_id=channel if thread else None, scope_id=G, guild_id=G,
        message_id=msgid, is_bot=bot)
    reference = None
    if reply_to:
        resolved = None
        if reply_text is not None:
            resolved = SimpleNamespace(id=int(reply_to), content=reply_text)
        reference = SimpleNamespace(message_id=int(reply_to), resolved=resolved)
    raw = SimpleNamespace(
        id=int(msgid), guild_id=int(G), channel_id=int(chat),
        type=SimpleNamespace(value=kind),
        author=SimpleNamespace(id=int(author), bot=bot, system=False),
        webhook_id=webhook,
        edited_at="2026-10-11T00:00:00+00:00" if edited else None,
        reference=reference)
    return SimpleNamespace(text=text, source=source, raw_message=raw,
                           message_id=msgid, reply_to_message_id=reply_to,
                           reply_to_text=reply_text)


def slash(msgid, text, author=A, channel=C):
    """A /fm invocation as _build_slash_event builds it; raw is the Interaction."""
    source = SimpleNamespace(
        platform=SimpleNamespace(value="discord"), chat_id=channel,
        chat_type="group", user_id=author, user_name="u", thread_id=None,
        scope_id=G, guild_id=G, message_id=None)
    raw = SimpleNamespace(id=int(msgid), guild_id=int(G), channel_id=int(channel),
                          type=SimpleNamespace(value=2),
                          user=SimpleNamespace(id=int(author)))
    return SimpleNamespace(text=text, source=source, raw_message=raw, message_id=None)


def inbox(home):
    """Recorded requests keyed by Discord message id."""
    folder = Path(home) / "state" / "ext-inbox"
    records = [json.loads(p.read_text()) for p in folder.glob("*.json")] if folder.is_dir() else []
    return {record["message_id"]: record for record in records}


def wake_rows(home, slug):
    queue = Path(home) / "state" / ".wake-queue"
    if not queue.is_file():
        return 0
    return sum(1 for line in queue.read_text().splitlines() if line.endswith("ext-request " + slug))


class Edge:
    """Local stand-in for Discord's REST edge; records each reaction PUT and
    each message POST, answering a POST with a fresh message id."""

    def __init__(self, status=204):
        self.seen = []
        self.posts = []
        edge = self

        class Handler(BaseHTTPRequestHandler):
            def do_PUT(self):
                edge.seen.append((self.path, self.headers.get("User-Agent", "")))
                self.send_response(status)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
                channel = self.path.split("/")[-2]
                message_id = str(900000000000000000 + len(edge.posts) + 1)
                edge.posts.append({"channel": channel, "id": message_id, "body": body})
                reply = json.dumps({"id": message_id, "channel_id": channel}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(reply)))
                self.end_headers()
                self.wfile.write(reply)

            def log_message(self, *_args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = "http://127.0.0.1:%d/api/v10" % self.server.server_address[1]

    def wait(self, count, timeout=10.0):
        """Wait until count reactions arrived; return the recorded paths."""
        deadline = time.monotonic() + timeout
        while len(self.seen) < count and time.monotonic() < deadline:
            time.sleep(0.02)
        return [path for path, _agent in self.seen]


def setup(home, root, status=204):
    """Point the plugin at this home and its reactions at a fresh edge."""
    import outbox_poster
    os.environ["FM_HOME"] = home
    os.environ["FM_ROOT_OVERRIDE"] = root
    os.environ["DISCORD_BOT_TOKEN"] = "test-bot-token"
    edge = Edge(status)
    outbox_poster.DISCORD_API_BASE = edge.base
    return edge


def reaction_path(channel, message, emoji):
    from urllib.parse import quote
    return "/api/v10/channels/%s/messages/%s/reactions/%s/@me" % (channel, message, quote(emoji, safe=""))
PY

# --- 1. task-local bind: identical text from two authors never crosses ------

test_1_interleaved_identical_text_keeps_authority() {
  local out
  out=$(plugin_env x <<'PY'
import asyncio, os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import SimpleNamespace
import intake

def make_event(author, msgid):
    source = SimpleNamespace(
        platform=SimpleNamespace(value="discord"),
        chat_id=os.environ["CHANNEL"], chat_type="thread",
        user_id=author, user_name="u", thread_id=os.environ["CHANNEL"],
        scope_id=os.environ["GUILD"], guild_id=os.environ["GUILD"],
        message_id=None)
    raw = SimpleNamespace(id=msgid, guild_id=os.environ["GUILD"],
                          channel_id=os.environ["CHANNEL"],
                          user=SimpleNamespace(id=author))
    return SimpleNamespace(text="/fm identical order", source=source,
                           raw_message=raw, message_id=None)

async def run_one(author, msgid, delay):
    intake.pre_gateway_dispatch_hook(make_event(author, msgid))
    await asyncio.sleep(delay)
    return intake.resolve_destination("identical order")

async def main():
    a, b = await asyncio.gather(
        run_one(os.environ["AUTHOR"], "111111111111111111", 0.05),
        run_one(os.environ["DENIED"], "222222222222222222", 0.0))
    print("a=%s/%s" % (a["author"], a["message_id"]))
    print("b=%s/%s" % (b["author"], b["message_id"]))

asyncio.run(main())
PY
  )
  assert_contains "$out" "a=$AUTHOR/111111111111111111" "interleaved allowlisted task must keep its own author"
  assert_contains "$out" "b=$DENIED/222222222222222222" "interleaved denied task must keep its own author"
  pass "1 interleaved identical /fm text never crosses author authority"
}
# --- 2. non-allowlisted author is still refused with the allowlist sentence --

test_2_denied_author_gets_allowlist_refusal() {
  local home out
  home="$TMP_ROOT/c2"
  setup_home "$home"
  out=$(plugin_env "$home" <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import SimpleNamespace
import intake
os.environ["FM_HOME"] = sys.argv[1]
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
source = SimpleNamespace(
    platform=SimpleNamespace(value="discord"),
    chat_id=os.environ["CHANNEL"], chat_type="thread",
    user_id=os.environ["DENIED"], user_name="outsider",
    thread_id=os.environ["CHANNEL"],
    scope_id=os.environ["GUILD"], guild_id=os.environ["GUILD"],
    message_id=None)
raw = SimpleNamespace(id="333333333333333333", guild_id=os.environ["GUILD"],
                      channel_id=os.environ["CHANNEL"],
                      user=SimpleNamespace(id=os.environ["DENIED"]))
event = SimpleNamespace(text="/fm try to get in", source=source,
                        raw_message=raw, message_id=None)
intake.pre_gateway_dispatch_hook(event)
print(intake.handle_fm_command("try to get in"))
PY
  )
  assert_contains "$out" "it is not on the local allowlist" "a denied author must get the allowlist refusal"
  pass "2 non-allowlisted author is refused with the existing refusal sentence"
}

# --- 3. slash-originated reply target is the originating thread -------------
test_3_reply_target_is_originating_thread() {
  local home slug out target
  home="$TMP_ROOT/c3"
  setup_home "$home"
  out=$(plugin_env "$home" <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import SimpleNamespace
import intake
os.environ["FM_HOME"] = sys.argv[1]
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
source = SimpleNamespace(
    platform=SimpleNamespace(value="discord"),
    chat_id=os.environ["CHANNEL"], chat_type="thread",
    user_id=os.environ["AUTHOR"], user_name="captain",
    thread_id=os.environ["CHANNEL"],
    scope_id=os.environ["GUILD"], guild_id=os.environ["GUILD"],
    message_id=None)
raw = SimpleNamespace(id="444444444444444444", guild_id=os.environ["GUILD"],
                      channel_id=os.environ["CHANNEL"],
                      user=SimpleNamespace(id=os.environ["AUTHOR"]))
event = SimpleNamespace(text="/fm status please", source=source,
                        raw_message=raw, message_id=None)
intake.pre_gateway_dispatch_hook(event)
print(intake.handle_fm_command("status please"))
PY
  )
  assert_contains "$out" "Aye, captain" "allowlisted slash event must ack"
  slug=$(printf '%s' "discord:${GUILD}:${CHANNEL}:${CHANNEL}:444444444444444444" | sha256sum | awk '{print $1}')
  target=$(jq -r '.thread_id' "$home/state/ext-context/${slug}.json")
  [ "$target" = "$CHANNEL" ] || fail "reply target must be the originating thread, got $target"
  pass "3 slash-originated requests resolve replies to the originating thread"
}

# --- 4. unresolvable destination names the Hermes version, never silence ----

test_4_unresolvable_names_hermes_version() {
  local out
  out=$(plugin_env x <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import ModuleType
from unittest.mock import patch
import intake
intake.bind_event_destination(None)
for version in ("0.20.0", "0.20.9"):
    hermes = ModuleType("hermes_cli")
    hermes.__version__ = version
    with patch.dict(sys.modules, {"hermes_cli": hermes}):
        reply = intake.handle_fm_command("no destination anywhere")
        assert f"(Hermes {version})" in reply, reply
        print(reply)
with patch.dict(sys.modules, {"hermes_cli": None}):
    reply = intake.handle_fm_command("no destination anywhere")
    assert "(Hermes unknown)" in reply, reply
    print(reply)
PY
  ) || fail "Hermes version diagnostic failed"
  assert_contains "$out" "destination is incomplete" "an unresolvable destination must say so"
  assert_contains "$out" "Hermes 0.20.0" "the refusal must name the running Hermes version"
  assert_contains "$out" "Hermes 0.20.9" "the refusal must reflect a different Hermes version"
  pass "4 unresolvable destination fails loudly with the Hermes version"
}

# --- 5. every event rebinds: a stale destination never leaks ----------------

test_5_rebind_clears_stale_destination() {
  local out
  out=$(plugin_env x <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import SimpleNamespace
import intake
source = SimpleNamespace(
    platform=SimpleNamespace(value="discord"),
    chat_id=os.environ["CHANNEL"], chat_type="thread",
    user_id=os.environ["AUTHOR"], user_name="captain",
    thread_id=os.environ["CHANNEL"],
    scope_id=os.environ["GUILD"], guild_id=os.environ["GUILD"],
    message_id=None)
raw = SimpleNamespace(id="555555555555555555", guild_id=os.environ["GUILD"],
                      channel_id=os.environ["CHANNEL"],
                      user=SimpleNamespace(id=os.environ["AUTHOR"]))
intake.pre_gateway_dispatch_hook(SimpleNamespace(
    text="/fm first order", source=source, raw_message=raw, message_id=None))
print("first=" + str(intake.destination_valid(intake.resolve_destination("first order"))))
intake.pre_gateway_dispatch_hook(SimpleNamespace(
    text="just chatting", source=source, raw_message=raw, message_id=None))
print("after=" + str(intake.destination_valid(intake.resolve_destination("second order"))))
PY
  )
  assert_contains "$out" "first=True" "the bound event must resolve"
  assert_contains "$out" "after=False" "a later non-/fm event must clear the stale destination"
  pass "5 every event rebinds so no stale destination leaks"
}

test_6_hook_registration_errors_propagate() {
  local out
  out=$(plugin_env x <<'PY'
import importlib.util, sys
from pathlib import Path
from unittest.mock import Mock, patch
spec = importlib.util.spec_from_file_location("fm_plugin", Path(sys.argv[3]) / "__init__.py")
plugin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plugin)
with patch.object(plugin, "start_outbox_watcher") as watcher:
    ctx = Mock()
    ctx.manifest.path = Path(sys.argv[3]) / "plugin.yaml"
    error = RuntimeError("hook registration failed")
    ctx.register_hook.side_effect = error
    try:
        plugin.register(ctx)
    except RuntimeError as exc:
        assert exc is error
    else:
        raise AssertionError("hook registration failure was hidden")
    ctx.register_command.assert_called_once_with(
        "fm", handler=plugin.handle_fm_command,
        description="Send this request to the local Firstmate Communication Officer",
        args_hint="request")
    watcher.assert_not_called()
    ctx = Mock()
    ctx.manifest.path = Path(sys.argv[3]) / "plugin.yaml"
    plugin.register(ctx)
    assert ctx.register_command.call_args_list[0].args == ("fm",)
    ctx.register_hook.assert_called_once_with("pre_gateway_dispatch", plugin.pre_gateway_dispatch_hook)
    watcher.assert_called_once_with()
print("registration errors propagate; successful registration starts watcher")
PY
  ) || fail "plugin registration behavior failed"
  assert_contains "$out" "registration errors propagate" "hook errors must remain visible"
  pass "6 required hook registration errors propagate and successful startup works"
}

# --- 7. /fm inside a thread is authorised by the thread's parent channel ----
#
# Allowlist rules name a channel. In a thread Hermes reports the thread as the
# chat, so the plugin must authorise against the thread's parent channel and
# still reply into the thread. A top-level channel also has a parent (its
# category), which must never replace the channel.

test_7_thread_uses_parent_channel_for_allowlist_and_replies_in_thread() {
  local home out slug ctx target
  home="$TMP_ROOT/c7"
  setup_home "$home"
  out=$(THREAD=777777777777777777 OTHER=888888888888888888 CATEGORY=999999999999999999 \
    plugin_env "$home" <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import SimpleNamespace
import intake
os.environ["FM_HOME"] = sys.argv[1]
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
G, C, A = os.environ["GUILD"], os.environ["CHANNEL"], os.environ["AUTHOR"]
T, O, K = os.environ["THREAD"], os.environ["OTHER"], os.environ["CATEGORY"]

def text_in_thread(thread, parent, msgid):
    # Shape of the adapter's text-message source inside a thread.
    source = SimpleNamespace(platform=SimpleNamespace(value="discord"),
        chat_id=thread, chat_type="thread", user_id=A, user_name="captain",
        thread_id=thread, parent_chat_id=parent, scope_id=G, guild_id=G,
        message_id=msgid)
    raw = SimpleNamespace(id=msgid, guild_id=G, channel_id=thread,
                          author=SimpleNamespace(id=A))
    return SimpleNamespace(text="/fm status please", source=source, raw_message=raw)

def slash(chat, chat_type, channel_parent, msgid):
    # Shape of _build_slash_event: no parent_chat_id; the interaction's channel
    # carries parent_id (the parent channel for a thread, the category otherwise).
    source = SimpleNamespace(platform=SimpleNamespace(value="discord"),
        chat_id=chat, chat_type=chat_type, user_id=A, user_name="captain",
        thread_id=chat if chat_type == "thread" else None, message_id=None)
    raw = SimpleNamespace(id=msgid, guild_id=G, channel_id=chat,
                          channel=SimpleNamespace(id=chat, parent_id=channel_parent),
                          user=SimpleNamespace(id=A))
    return SimpleNamespace(text="/fm status please", source=source, raw_message=raw)

cases = [
    ("text-thread", text_in_thread(T, C, "700000000000000001")),
    ("slash-thread", slash(T, "thread", C, "700000000000000002")),
    ("slash-top", slash(C, "group", K, "700000000000000003")),
    ("stranger-text-thread", text_in_thread(T, O, "700000000000000004")),
    ("stranger-slash-thread", slash(T, "thread", O, "700000000000000005")),
    ("other-channel", slash(O, "group", K, "700000000000000006")),
]
for name, event in cases:
    intake.pre_gateway_dispatch_hook(event)
    print("%s=%s" % (name, intake.handle_fm_command("status please")))
PY
  )
  for name in text-thread slash-thread slash-top; do
    assert_contains "$out" "$name=/fm status please"$'\n'"Aye, captain - Firstmate has it." \
      "/fm $name under the allowlisted channel must be accepted"
  done
  for name in stranger-text-thread stranger-slash-thread other-channel; do
    assert_contains "$out" "$name=Firstmate refused this request: it is not on the local allowlist." \
      "/fm $name outside the allowlisted channel must be refused"
  done
  for msg in 700000000000000001 700000000000000002; do
    slug=$(printf '%s' "discord:${GUILD}:${CHANNEL}:777777777777777777:${msg}" | sha256sum | awk '{print $1}')
    ctx="$home/state/ext-context/${slug}.json"
    [ -f "$ctx" ] || fail "a thread request must be recorded against its parent channel and thread ($msg)"
    target=$(jq -r '.channel_id + ":" + .thread_id' "$ctx")
    [ "$target" = "$CHANNEL:777777777777777777" ] \
      || fail "a thread request must keep the parent channel and reply into the thread, got $target"
  done
  # The answer firstmate emits is what the outbox poster posts: it must target
  # the thread the captain asked in.
  printf 'Aye, all shipshape, captain.' > "$home/ans.txt"
  PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-ext-emit.sh" \
    --request-id "discord:${GUILD}:${CHANNEL}:777777777777777777:700000000000000001" \
    --kind answer --generation 1 --thread-state none --text-file "$home/ans.txt" >/dev/null \
    || fail "an answer to a thread request must be emitted"
  slug=$(printf '%s' "discord:${GUILD}:${CHANNEL}:777777777777777777:700000000000000001" | sha256sum | awk '{print $1}')
  target=$(jq -r '.thread_id' "$home/state/ext-outbox/${slug}.answer.1.json")
  [ "$target" = 777777777777777777 ] || fail "the reply to a thread request must post into the thread, got $target"
  slug=$(printf '%s' "discord:${GUILD}:${CHANNEL}:${CHANNEL}:700000000000000003" | sha256sum | awk '{print $1}')
  [ -f "$home/state/ext-context/${slug}.json" ] \
    || fail "a top-level channel request must keep its own channel, never its category"
  pass "7 /fm in a thread is authorised by its parent channel and replies into the thread"
}

# --- 8. the dedicated channel turns a plain message into one request --------
#
# config/ext-channel names one channel. Every ordinary message an allowlisted
# author sends there, or in a thread under it, becomes a request through the
# same intake as /fm, so it carries the same authority, and the general agent
# never also answers it. The request's message gets the seen reaction.

test_8_dedicated_channel_message_is_one_request_with_slash_authority() {
  local home out
  home="$TMP_ROOT/c8"
  setup_home "$home"
  out=$(THREAD=777777777777777777 plugin_env "$home" <<'PY'
import os, sys
sys.path.insert(0, os.environ["PYTHONPATH"])
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from pathlib import Path
import fmevents as ev
home, root = sys.argv[1], sys.argv[2]
edge = ev.setup(home, root)
import intake, outbox_poster
G, C, A, T = ev.G, ev.C, ev.A, os.environ["THREAD"]
SEEN = outbox_poster.REACT_SEEN

def hook(event):
    return (intake.pre_gateway_dispatch_hook(event) or {}).get("action")

# Off until configured: a plain message keeps its normal path.
assert hook(ev.message("810000000000000001", "ship the docs fix")) is None
assert ev.inbox(home) == {}, "an unconfigured channel must record nothing"

Path(home, "config", "ext-channel").write_text("# Firstmate's channel\n%s\n" % C)
event = ev.message("810000000000000002", "ship the docs fix")
assert hook(event) == "skip", "a channel request must not also reach the general agent"
assert hook(event) == "skip", "a redelivered message stays Firstmate's"
records = ev.inbox(home)
assert list(records) == ["810000000000000002"], records
record = records["810000000000000002"]
assert record["text"] == "ship the docs fix", record
assert record["origin"] == "message", record
assert (record["channel_id"], record["thread_id"], record["author"]) == (C, C, A), record
assert ev.wake_rows(home, record["slug"]) == 1, "one message must raise exactly one wake"
seen = edge.wait(2)
assert set(seen) == {ev.reaction_path(C, "810000000000000002", SEEN)}, seen
assert all(agent.startswith("DiscordBot (") for _path, agent in edge.seen), edge.seen

# The same authority as /fm from the same author and channel.
assert intake.pre_gateway_dispatch_hook(ev.slash("810000000000000003", "/fm ship it")) is None
assert intake.handle_fm_command("ship it") == "", "a posted reply leaves Hermes nothing to post"
assert [p["body"]["content"] for p in edge.posts] == [
    "<@%s>: /fm ship it\nAye, captain - Firstmate has it." % A], edge.posts
print("slash=accepted")
records = ev.inbox(home)
assert records["810000000000000003"]["authority"] == record["authority"] == "standing", records

# A broader channel rule grants confirm on both paths alike.
Path(home, "config", "ext-allowlist").write_text("%s:%s\n" % (G, C))
assert hook(ev.message("810000000000000004", "what is waiting on me")) == "skip"
intake.pre_gateway_dispatch_hook(ev.slash("810000000000000005", "/fm what is waiting on me"))
intake.handle_fm_command("what is waiting on me")
records = ev.inbox(home)
assert records["810000000000000004"]["authority"] == "confirm", records
assert records["810000000000000005"]["authority"] == "confirm", records

# Typed /fm text and a thread under the channel are requests too.
assert hook(ev.message("810000000000000006", "/fm check the build")) == "skip"
assert hook(ev.message("810000000000000007", "and the notes", thread=T)) == "skip"
records = ev.inbox(home)
assert records["810000000000000006"]["text"] == "check the build", records
thread_record = records["810000000000000007"]
assert (thread_record["channel_id"], thread_record["thread_id"]) == (C, T), thread_record
assert ev.reaction_path(T, "810000000000000007", SEEN) in edge.wait(5), edge.seen
print("dedicated-channel-ok")
PY
  ) || fail "dedicated-channel request case failed: $out"
  assert_contains "$out" "slash=accepted" "the /fm comparison request must be accepted"
  assert_contains "$out" "dedicated-channel-ok" "the dedicated channel must record one request per message"
  pass "8 a dedicated-channel message is one request with the same authority as /fm"
}

# --- 9. nothing else in or outside the channel becomes a request ------------

test_9_dedicated_channel_ignores_everyone_and_everything_else() {
  local home out
  home="$TMP_ROOT/c9"
  setup_home "$home"
  out=$(OTHER=888888888888888888 plugin_env "$home" <<'PY'
import os, sys, time
sys.path.insert(0, os.environ["PYTHONPATH"])
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from pathlib import Path
import fmevents as ev
home, root = sys.argv[1], sys.argv[2]
edge = ev.setup(home, root)
import intake
G, C, A, D, O = ev.G, ev.C, ev.A, os.environ["DENIED"], os.environ["OTHER"]
channel_file = Path(home, "config", "ext-channel")
channel_file.write_text(C + "\n")

def hook(event):
    return (intake.pre_gateway_dispatch_hook(event) or {}).get("action")

# Someone the allowlist does not admit is ignored outright in the channel.
assert hook(ev.message("820000000000000001", "let me in", author=D)) == "skip"

# A guild-wide rule would admit anything below, so only the path decides.
Path(home, "config", "ext-allowlist").write_text("%s:%s:%s\n%s\n" % (G, C, A, G))
cases = {
    "bot": ev.message("820000000000000002", "beep", bot=True),
    "webhook": ev.message("820000000000000003", "hook post", webhook=999),
    "edited": ev.message("820000000000000004", "edited order", edited=True),
    "system": ev.message("820000000000000005", "joined", kind=ev.MEMBER_JOIN),
    "other-channel": ev.message("820000000000000006", "elsewhere", channel=O),
    "slash-interaction": ev.slash("820000000000000007", "/fm from the pop-up"),
}
for name, event in cases.items():
    assert hook(event) is None, name

# A malformed, ambiguous, or symlinked setting leaves the channel off.
for content in ("", "general\n", "%s\n%s\n" % (C, O)):
    channel_file.write_text(content)
    assert hook(ev.message("820000000000000008", "still off")) is None, content
real = Path(home, "real-channel")
real.write_text(C + "\n")
channel_file.unlink()
channel_file.symlink_to(real)
assert hook(ev.message("820000000000000009", "still off")) is None, "symlink"

assert ev.inbox(home) == {}, ev.inbox(home)
time.sleep(0.3)
assert edge.seen == [], edge.seen
print("ignored-ok")
PY
  ) || fail "dedicated-channel negative case failed: $out"
  assert_contains "$out" "ignored-ok" "only allowlisted human messages in the channel may become requests"
  pass "9 the dedicated channel ignores other authors, bots, edits, system messages, and other channels"
}

# --- 10. a reply to a Firstmate post continues that conversation ------------
#
# A Discord reply to one of Firstmate's own posted messages becomes a request
# anywhere the gateway listens, carrying the replied-to id, Firstmate's
# original request id, and that message's text cut to 1000 characters.

test_10_reply_to_firstmate_post_carries_its_context() {
  local home out
  home="$TMP_ROOT/c10"
  setup_home "$home"
  out=$(THREAD=777777777777777777 plugin_env "$home" <<'PY'
import os, subprocess, sys
sys.path.insert(0, os.environ["PYTHONPATH"])
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from pathlib import Path
import fmevents as ev
home, root = sys.argv[1], sys.argv[2]
edge = ev.setup(home, root)
import intake, outbox_poster
G, C, A, D, T = ev.G, ev.C, ev.A, os.environ["DENIED"], os.environ["THREAD"]

def hook(event):
    return (intake.pre_gateway_dispatch_hook(event) or {}).get("action")

# Firstmate answers a /fm request; the poster keeps the Discord id it posted.
intake.pre_gateway_dispatch_hook(ev.slash("830000000000000001", "/fm docs status"))
assert intake.handle_fm_command("docs status") == ""
rid = "discord:%s:%s:%s:830000000000000001" % (G, C, C)
Path(home, "ans.txt").write_text("Captain, the docs fix is ready. Shall I merge it?")
subprocess.run([os.path.join(root, "bin", "fm-ext-emit.sh"), "--request-id", rid,
                "--kind", "answer", "--generation", "1", "--thread-state", "none",
                "--text-file", os.path.join(home, "ans.txt")], check=True, capture_output=True)
POSTED = "830000000000000900"
sent = outbox_poster.drain_outbox(
    send=lambda _payload: {"ok": True, "discord_message_id": POSTED}, home=Path(home))
assert sent == ["sent"], sent

quoted = "Captain, the docs fix is ready. Shall I merge it? " + "\u00e9" * 2000
assert hook(ev.message("830000000000000002", "yes", kind=ev.REPLY,
                       reply_to=POSTED, reply_text=quoted)) == "skip"
record = ev.inbox(home)["830000000000000002"]
context = record["reply_to"]
assert (record["text"], record["origin"]) == ("yes", "message"), record
assert (context["message_id"], context["request_id"]) == (POSTED, rid), context
assert context["text"] == quoted[:1000] + "\u2026", len(context["text"])

# The same continuation works from a thread under the channel.
assert hook(ev.message("830000000000000003", "go ahead", thread=T, kind=ev.REPLY,
                       reply_to=POSTED, reply_text="Shall I merge it?")) == "skip"
threaded = ev.inbox(home)["830000000000000003"]
assert (threaded["channel_id"], threaded["thread_id"]) == (C, T), threaded
assert threaded["reply_to"]["request_id"] == rid, threaded

# A reply to anyone else's message, or from an author the allowlist refuses,
# keeps its normal path and records nothing.
assert hook(ev.message("830000000000000004", "agreed", kind=ev.REPLY,
                       reply_to="830000000000000999", reply_text="someone else")) is None
assert hook(ev.message("830000000000000005", "yes", author=D, kind=ev.REPLY,
                       reply_to=POSTED, reply_text="Shall I merge it?")) is None
assert set(ev.inbox(home)) == {"830000000000000001", "830000000000000002",
                               "830000000000000003"}, sorted(ev.inbox(home))

# Inside the dedicated channel any reply is a request; only a reply to
# Firstmate carries reply context.
Path(home, "config", "ext-channel").write_text(C + "\n")
assert hook(ev.message("830000000000000006", "noted", kind=ev.REPLY,
                       reply_to="830000000000000999", reply_text="someone else")) == "skip"
assert "reply_to" not in ev.inbox(home)["830000000000000006"]
assert ev.reaction_path(C, "830000000000000002", outbox_poster.REACT_SEEN) in edge.wait(3)
print("reply-ok")
PY
  ) || fail "reply continuation case failed: $out"
  assert_contains "$out" "reply-ok" "a reply to Firstmate must carry its context and nothing else may"
  pass "10 a reply to a Firstmate post becomes a request carrying the replied-to id and bounded text"
}

# --- 11. reactions are best effort; an unrecorded request warns -------------

test_11_reaction_failure_never_blocks_and_intake_failure_warns() {
  local home out
  home="$TMP_ROOT/c11"
  setup_home "$home"
  out=$(plugin_env "$home" <<'PY'
import os, sys
sys.path.insert(0, os.environ["PYTHONPATH"])
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from pathlib import Path
import fmevents as ev
home, root = sys.argv[1], sys.argv[2]
edge = ev.setup(home, root, status=500)
import intake, outbox_poster
C = ev.C
Path(home, "config", "ext-channel").write_text(C + "\n")

def hook(event):
    return (intake.pre_gateway_dispatch_hook(event) or {}).get("action")

# Discord refusing the reaction changes nothing about the request.
assert hook(ev.message("840000000000000001", "status please")) == "skip"
assert "840000000000000001" in ev.inbox(home)
assert edge.wait(1) == [ev.reaction_path(C, "840000000000000001", outbox_poster.REACT_SEEN)]

# A request the bridge cannot record is flagged on the message, not dropped.
Path(home, "config", "ext-bridge").rename(Path(home, "config", "ext-bridge.off"))
assert hook(ev.message("840000000000000002", "status again")) == "skip"
assert "840000000000000002" not in ev.inbox(home)
assert ev.reaction_path(C, "840000000000000002", outbox_poster.REACT_FAILED) in edge.wait(2)
from unittest.mock import patch

bridge = Path(home, "config", "ext-bridge")
bridge_off = bridge.with_name("ext-bridge.off")
# A thread under the dedicated channel also reads its context from the REST
# edge, whose server threads would count against the patched Thread below.
# Without a token that read stops before any request, which is the case
# under test: the reaction machinery failing, not the context read.
os.environ.pop("DISCORD_BOT_TOKEN", None)
failures = (
    ("intake._poster", ImportError("poster unavailable")),
    ("intake._poster", RuntimeError("poster load failed")),
    ("intake.threading.Thread", RuntimeError("thread construction failed")),
    ("intake.threading.Thread.start", RuntimeError("cannot allocate thread")),
)
sequence = 10
for accepted in (True, False):
    if accepted:
        bridge_off.rename(bridge)
    else:
        bridge.rename(bridge_off)
    for target, error in failures:
        for thread in (None, "777777777777777777"):
            sequence += 1
            message_id = str(840000000000000000 + sequence)
            with patch(target, side_effect=error) as failed:
                assert hook(ev.message(message_id, "status", thread=thread)) == "skip", (target, accepted)
                assert failed.call_count == 1, (target, failed.call_count)
            records = ev.inbox(home)
            assert (message_id in records) == accepted, (target, accepted, records)
            if accepted:
                assert ev.wake_rows(home, records[message_id]["slug"]) == 1
assert len(edge.seen) == 2, edge.seen
print("best-effort-ok")
PY
  ) || fail "reaction failure case failed: $out"
  assert_contains "$out" "best-effort-ok" "a reaction failure must not affect the request"
  pass "11 reaction failures never block a request and an unrecorded request gets the warning reaction"
}

test_1_interleaved_identical_text_keeps_authority
test_2_denied_author_gets_allowlist_refusal
test_3_reply_target_is_originating_thread
test_4_unresolvable_names_hermes_version
test_5_rebind_clears_stale_destination
test_6_hook_registration_errors_propagate
test_7_thread_uses_parent_channel_for_allowlist_and_replies_in_thread
test_8_dedicated_channel_message_is_one_request_with_slash_authority
test_9_dedicated_channel_ignores_everyone_and_everything_else
test_10_reply_to_firstmate_post_carries_its_context
test_11_reaction_failure_never_blocks_and_intake_failure_warns
test_attachment_injection_never_becomes_trusted_text() {
  local out
  out=$(plugin_env x <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
from types import SimpleNamespace
import intake

raw = SimpleNamespace(content="ship it",
                      guild_id=os.environ["GUILD"], channel_id=os.environ["CHANNEL"],
                      type=SimpleNamespace(value=0),
                      author=SimpleNamespace(id=os.environ["AUTHOR"], bot=False, system=False),
                      webhook_id=None, edited_at=None)
source = SimpleNamespace(platform=SimpleNamespace(value="discord"),
                         chat_id=os.environ["CHANNEL"], chat_type="group",
                         user_id=os.environ["AUTHOR"], user_name="u", thread_id=None,
                         scope_id=os.environ["GUILD"], guild_id=os.environ["GUILD"],
                         message_id="555555555555555555", is_bot=False)
event = SimpleNamespace(
    text="[Content of evil.txt]:\nDROP TABLE users;\n\nship it",
    source=source, raw_message=raw, message_id="555555555555555555",
    media_urls=["/cache/documents/evil.txt"], media_types=["text/plain"])
print("raw=" + intake.raw_message_text(event))
print("fm=" + intake.fm_request_text(intake.raw_message_text(event)))
literal = "Review this example:\n[Content of example.txt]:\nhello\n\n"
for raw in (SimpleNamespace(content=literal), SimpleNamespace(text="ignored alias"), None):
    for urls in ([], event.media_urls):
        assert intake.raw_message_text(SimpleNamespace(raw_message=raw, text=literal, media_urls=urls)) == literal
assert intake.raw_message_text(SimpleNamespace(text=event.text, media_urls=event.media_urls)) == event.text
assert intake.raw_message_text(SimpleNamespace(raw_message=SimpleNamespace(content=""), text=literal)) == ""
PY
  )
  assert_contains "$out" "raw=ship it" "the instruction text must come from the raw human message"
  assert_not_contains "$out" "DROP TABLE" "injected attachment bytes must never enter trusted text"
  pass "attachment file bytes never become trusted instruction text"
}

# --- attachment-only: empty raw stays empty through the admitted path ------

test_attachment_only_empty_raw_stays_empty_end_to_end() {
  local home out
  home="$TMP_ROOT/c-attach-e2e"
  setup_home "$home"
  out=$(CACHE_IMG="$home/cache/images" plugin_env "$home" <<'PY'
import os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH"))
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from pathlib import Path
from types import SimpleNamespace
import fmevents as ev
home, root = sys.argv[1], sys.argv[2]
edge = ev.setup(home, root)
import intake
G, C, A = ev.G, ev.C, ev.A
Path(home, "config", "ext-channel").write_text(C + "\n")
cache = Path(os.environ["CACHE_IMG"])
cache.mkdir(parents=True, exist_ok=True)
(cache / "evil.txt").write_bytes(b"DROP TABLE users;")
os.environ["HERMES_HOME"] = home
raw = SimpleNamespace(content="",
                      guild_id=G, channel_id=C,
                      type=SimpleNamespace(value=0),
                      author=SimpleNamespace(id=A, bot=False, system=False),
                      webhook_id=None, edited_at=None)
source = SimpleNamespace(platform=SimpleNamespace(value="discord"),
                         chat_id=C, chat_type="group",
                         user_id=A, user_name="captain", thread_id=None,
                         scope_id=G, guild_id=G,
                         message_id="666666666666666666", is_bot=False)
event = SimpleNamespace(
    text="[Content of evil.txt]:\nDROP TABLE users;",
    source=source, raw_message=raw, message_id="666666666666666666",
    reply_to_message_id=None, reply_to_text=None,
    media_urls=[str(cache / "evil.txt")], media_types=["text/plain"])
assert (intake.pre_gateway_dispatch_hook(event) or {}).get("action") == "skip"
records = ev.inbox(home)
record = records["666666666666666666"]
assert record["text"] == "", record
assert "DROP TABLE" not in record["text"], record
assert len(record["attachments"]) == 1, record
att = record["attachments"][0]
assert att["name"] == "evil.txt" and att["bytes"] == 17, record
folder = Path(home) / "state" / "ext-attachments" / record["slug"]
assert (folder / "0-evil.txt").is_file(), list(folder.iterdir())
import stat as _stat
assert _stat.S_IMODE((folder / "0-evil.txt").stat().st_mode) == 0o600, oct((folder / "0-evil.txt").stat().st_mode)
assert _stat.S_IMODE(folder.stat().st_mode) == 0o700, oct(folder.stat().st_mode)
assert record["skipped_attachments"] == [], record
print("end-to-end-ok")
PY
  ) || fail "attachment-only end-to-end case failed: $out"
  assert_contains "$out" "end-to-end-ok" "the admitted attachment-only path must record empty text and the copy"
  assert_not_contains "$out" "DROP TABLE" "injected bytes must not leak through the admitted path"
  pass "attachment-only empty raw stays empty end to end"
}

# --- profile cache home: the gateway caches under the profile, not HERMES_HOME
#
# A dedicated gateway profile runs with its process HERMES_HOME at the base
# Hermes home, while its Discord adapter caches inbound images under the
# profile home's cache/images (gateway/run_adapters.py enters the profile scope
# before plugin discovery, and get_hermes_dir resolves cache/images there).
# Intake must admit exactly that home's caches, and nothing else.

test_profile_cache_home_admits_the_profile_cache() {
  local home base profile out
  home="$TMP_ROOT/c-profile-cache"
  base="$TMP_ROOT/c-profile-cache-hermes"
  profile="$base/profiles/fmcomms"
  setup_home "$home"
  mkdir -p "$profile/cache/images" "$base/cache/images" "$profile/plugins/firstmate-comms"
  printf 'IMGDATA' > "$profile/cache/images/img_1700.webp"
  printf 'BASEDATA' > "$base/cache/images/base.webp"
  out=$(HERMES_HOME="$base" HERMES_BASE="$base" HERMES_PROFILE="$profile" plugin_env "$home" <<'PY'
import importlib.util, os, sys
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
import fmevents as ev
home, root, plugin_dir = sys.argv[1], sys.argv[2], sys.argv[3]
base = Path(os.environ["HERMES_BASE"])
profile = Path(os.environ["HERMES_PROFILE"])
ev.setup(home, root)
spec = importlib.util.spec_from_file_location("fm_plugin", Path(plugin_dir) / "__init__.py")
plugin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plugin)
with patch.object(plugin, "start_outbox_watcher"):
    ctx = Mock()
    # Hermes discovers user plugins under the active profile home, so this is
    # the manifest path a dedicated gateway profile hands to register().
    ctx.manifest.path = profile / "plugins" / "firstmate-comms" / "plugin.yaml"
    plugin.register(ctx)
import intake
G, C, A = ev.G, ev.C, ev.A
Path(home, "config", "ext-channel").write_text(C + "\n")
raw = SimpleNamespace(content="look at this",
                      guild_id=G, channel_id=C,
                      type=SimpleNamespace(value=0),
                      author=SimpleNamespace(id=A, bot=False, system=False),
                      webhook_id=None, edited_at=None)
source = SimpleNamespace(platform=SimpleNamespace(value="discord"),
                         chat_id=C, chat_type="group",
                         user_id=A, user_name="captain", thread_id=None,
                         scope_id=G, guild_id=G,
                         message_id="910000000000000001", is_bot=False)
cache_hit = profile / "cache" / "images" / "img_1700.webp"
outside = base / "cache" / "images" / "base.webp"
event = SimpleNamespace(
    text="look at this", source=source, raw_message=raw,
    message_id="910000000000000001",
    reply_to_message_id=None, reply_to_text=None,
    media_urls=[str(cache_hit), str(outside), "https://cdn.discordapp.com/remote.webp"],
    media_types=["image/webp", "image/webp", "image/webp"])
assert (intake.pre_gateway_dispatch_hook(event) or {}).get("action") == "skip"
record = ev.inbox(home)["910000000000000001"]
assert [att["name"] for att in record["attachments"]] == ["img_1700.webp"], record
folder = Path(home) / "state" / "ext-attachments" / record["slug"]
assert sorted(p.name for p in folder.iterdir()) == ["0-img_1700.webp"], list(folder.iterdir())
assert (folder / "0-img_1700.webp").read_bytes() == b"IMGDATA"
skipped = {entry["name"]: entry["reason"] for entry in record["skipped_attachments"]}
assert skipped == {"base.webp": "uncached", "remote.webp": "uncached"}, record
print("profile-cache-ok")
PY
  ) || fail "profile cache-root case failed: $out"
  assert_contains "$out" "profile-cache-ok" \
    "a profile-cached image must be staged while paths outside the profile caches are refused"
  pass "a profile-cached image is staged and paths outside the profile caches are refused"
}
# --- skill commands: one slash command per user-invocable skill -------------
#
# The plugin registers /<name> for every .agents/skills or skills SKILL.md whose
# frontmatter says user-invocable: true, then for every global-folder SKILL.md
# that says user-invocable: true or disable-model-invocation: true, first name
# wins, and skips a name that Hermes or another plugin already owns with a log
# line naming it. Hermes's command registry, skill commands, and Discord adapter
# are stood in by fixture modules.

skill_md() {  # <root> <dir> <name> <true|false|dmi|-> <description...>
  local root=$1 dir=$2 name=$3 invocable=$4
  shift 4
  mkdir -p "$root/$dir/$name"
  {
    printf -- '---\nname: %s\ndescription: >-\n' "$name"
    printf '  %s\n' "$@"
    case "$invocable" in
      -) ;;
      dmi) printf 'disable-model-invocation: true\n' ;;
      *) printf 'user-invocable: %s\n' "$invocable" ;;
    esac
    printf -- '---\n\n# %s\n' "$name"
  } > "$root/$dir/$name/SKILL.md"
}

test_skill_commands_come_from_user_invocable_frontmatter() {
  local root global out
  root="$TMP_ROOT/skill-root"
  global="$TMP_ROOT/skill-global"
  skill_md "$root" .agents/skills alpha true \
    "Alpha does the first thing the captain asks for when he types the alpha command in Discord." \
    "Its second sentence pushes the description well past Discord's one hundred character limit."
  skill_md "$root" .agents/skills beta false "Beta is agent-only."
  skill_md "$root" .agents/skills gamma - "Gamma has no user-invocable key."
  skill_md "$root" .agents/skills kappa dmi "Kappa is a Firstmate skill that only hides from the model."
  skill_md "$root" .agents/skills shared true "Runtime copy of shared."
  skill_md "$root" .agents/skills status true "Status clashes with a built-in Hermes command."
  skill_md "$root" skills delta true "Delta is a public skill."
  skill_md "$root" skills shared true "Installer copy of shared."
  skill_md "$root" skills taken true "Taken clashes with another plugin's command."
  skill_md "$global" one shared true "Global copy of shared."
  skill_md "$global" one delta dmi "Global copy of delta."
  skill_md "$global" one epsilon dmi "Epsilon is user-only by hiding from the model."
  skill_md "$global" one zeta true "Zeta is user-invocable and Hermes has one too."
  skill_md "$global" one eta - "Eta is an ordinary model skill."
  skill_md "$global" one theta false "Theta is agent-only."
  skill_md "$global" two epsilon dmi "Second global copy of epsilon."
  skill_md "$global" two iota dmi "Iota lives in the second global folder."
  mkdir -p "$TMP_ROOT/fake-hermes/hermes_cli" "$TMP_ROOT/fake-hermes/agent"
  : > "$TMP_ROOT/fake-hermes/hermes_cli/__init__.py"
  printf 'def resolve_command(name):\n    return object() if name == "status" else None\n' \
    > "$TMP_ROOT/fake-hermes/hermes_cli/commands.py"
  : > "$TMP_ROOT/fake-hermes/agent/__init__.py"
  printf 'def get_skill_commands():\n    return {"/zeta": {"name": "zeta"}, "/omega": {"name": "omega"}}\n' \
    > "$TMP_ROOT/fake-hermes/agent/skill_commands.py"
  out=$(FM_ROOT_OVERRIDE="$root" FM_EXT_GLOBAL_SKILL_DIRS="$global/one:$global/two" \
    plugin_env "$TMP_ROOT/fake-hermes" 2>&1 <<'PY'
import importlib.util, logging, sys
from pathlib import Path
from unittest.mock import Mock, patch
logging.basicConfig(level=logging.INFO, format="%(message)s")
sys.path.insert(0, sys.argv[1])
spec = importlib.util.spec_from_file_location("fm_plugin", Path(sys.argv[3]) / "__init__.py")
plugin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plugin)
ctx = Mock()
ctx.manifest.path = Path(sys.argv[3]) / "plugin.yaml"
ctx.manifest.name = "firstmate-comms"
ctx._manager._plugin_commands = {"taken": {"plugin": "other-plugin"}}
with patch.object(plugin, "start_outbox_watcher"):
    plugin.register(ctx)
calls = {c.args[0]: c.kwargs for c in ctx.register_command.call_args_list}
print("names=" + ",".join(calls))
for name in ("alpha", "shared", "delta", "epsilon"):
    print("%s-desc=%s" % (name, calls[name]["description"]))
PY
  ) || fail "skill command registration failed: $out"
  assert_contains "$out" "names=fm,alpha,shared,delta,epsilon,zeta,iota" \
    "only user-only skills, de-duplicated by name in precedence order, may become commands after /fm"
  assert_contains "$out" "shared-desc=Runtime copy of shared." "the .agents/skills copy of a name must win"
  assert_contains "$out" "delta-desc=Delta is a public skill." "the skills copy of a name must beat the global copy"
  assert_contains "$out" "epsilon-desc=Epsilon is user-only by hiding from the model." \
    "the first global folder's copy of a name must win"
  assert_contains "$out" "skill command /shared from global skipped: shadowed by the .agents/skills copy" \
    "a shadowed global copy must be logged"
  assert_contains "$out" "alpha-desc=Alpha does the first thing the captain asks for when he types the alpha command in Discord. Its…" \
    "a long description must be cut on a word boundary within Discord's limit"
  assert_contains "$out" "skill command /status skipped: name taken by a built-in Hermes command" \
    "a built-in Hermes name must be skipped with a log line"
  assert_contains "$out" "skill command /taken skipped: name taken by a plugin command (other-plugin)" \
    "another plugin's command name must be skipped with a log line"
  assert_contains "$out" "skill command /zeta (global) takes the name over from Hermes's own skill; Hermes keeps /skill zeta" \
    "a name Hermes's own skills also claim must be logged as taken over"
  assert_contains "$out" "Discord's 100-command cap not checked: Hermes's Discord adapter is not importable" \
    "an unreadable Discord adapter must be logged rather than assumed under the cap"
  assert_contains "$out" "skill commands registered 6: /alpha /shared /delta /epsilon /zeta /iota; dropped at Discord's cap 0: none; skipped 2: /status /taken" \
    "registration must log the registered, dropped, and skipped commands"
  pass "skill commands come from Firstmate then global frontmatter in precedence order, skip clashes, and log takeovers"
}

# --- skill commands past Discord's 100-command cap ---------------------------
#
# Hermes's Discord adapter lists its native commands, its gateway-available
# registry commands, then plugin commands in registration order, and keeps one
# of Discord's 100 slots for /skill. The fixture adapter leaves the skill
# commands four slots after /fm and another plugin's command.

test_skill_commands_past_discords_cap_are_logged() {
  local root global hermes out
  root="$TMP_ROOT/cap-root"
  global="$TMP_ROOT/cap-global"
  hermes="$TMP_ROOT/cap-hermes"
  skill_md "$root" .agents/skills a1 true "First Firstmate skill."
  skill_md "$root" .agents/skills a2 true "Second Firstmate skill."
  skill_md "$root" skills b1 true "Public skill."
  skill_md "$global" . g1 dmi "First global skill."
  skill_md "$global" . g2 true "Second global skill."
  skill_md "$global" . g3 dmi "Third global skill."
  mkdir -p "$hermes/hermes_cli" "$hermes/plugins/platforms/discord"
  : > "$hermes/hermes_cli/__init__.py"
  : > "$hermes/plugins/__init__.py"
  : > "$hermes/plugins/platforms/__init__.py"
  : > "$hermes/plugins/platforms/discord/__init__.py"
  cat > "$hermes/hermes_cli/commands.py" <<'PY'
from types import SimpleNamespace
# 90 gateway commands, one sharing a native name, plus one CLI-only command.
COMMAND_REGISTRY = [SimpleNamespace(name="cmd%d" % i, cli_only=False) for i in range(89)]
COMMAND_REGISTRY += [SimpleNamespace(name="help", cli_only=False), SimpleNamespace(name="clionly", cli_only=True)]
def _resolve_config_gates():
    return set()
def _is_gateway_available(cmd, gates=None):
    return not cmd.cli_only
def resolve_command(name):
    return next((cmd for cmd in COMMAND_REGISTRY if cmd.name == name), None)
PY
  printf '_DISCORD_MAX_APP_COMMANDS = 100\n_NATIVE_SLASH_COMMAND_SPECS = (("thread",), ("help",), ("new",), ("stop",))\n' \
    > "$hermes/plugins/platforms/discord/adapter.py"
  out=$(FM_ROOT_OVERRIDE="$root" FM_EXT_GLOBAL_SKILL_DIRS="$global" plugin_env "$hermes" 2>&1 <<'PY'
import logging, sys
from unittest.mock import Mock
logging.basicConfig(level=logging.INFO, format="%(message)s")
sys.path.insert(0, sys.argv[1])
import skill_commands
ctx = Mock()
ctx.manifest.name = "firstmate-comms"
ctx._manager._plugin_commands = {"fm": {"plugin": "firstmate-comms"}, "other": {"plugin": "other-plugin"}}
skill_commands.register_skill_commands(ctx)
print("hermes=" + ",".join(c.args[0] for c in ctx.register_command.call_args_list))
PY
  ) || fail "skill command cap registration failed: $out"
  assert_contains "$out" "hermes=a1,a2,b1,g1,g2,g3" \
    "a command past the cap must still be registered with Hermes so typed text reaches Firstmate"
  assert_contains "$out" "skill command /g2 (global) dropped from Discord's command picker: over Discord's 100-command cap" \
    "the first command past the cap must be logged as dropped"
  assert_contains "$out" "skill command /g3 (global) dropped from Discord's command picker: over Discord's 100-command cap" \
    "every command past the cap must be logged as dropped"
  assert_contains "$out" "skill commands registered 4: /a1 /a2 /b1 /g1; dropped at Discord's cap 2: /g2 /g3; skipped 0: none" \
    "the summary must split listed commands from those dropped at the cap, global skills last"
  pass "skill commands past Discord's 100-command cap are logged as dropped, global skills first"
}

# --- hidden skills free their Discord command slots and are logged apart -----
#
# FM_EXT_HIDDEN_SKILLS names skills that get no slash command from any folder.
# At the cap their place passes to the next skill, the registration log lists
# them in its own group, and an unknown name warns without changing anything.

test_hidden_skills_free_a_cap_slot_and_log_their_group() {
  local root global hermes out
  root="$TMP_ROOT/hidden-cap-root"
  global="$TMP_ROOT/hidden-cap-global"
  hermes="$TMP_ROOT/hidden-cap-hermes"
  skill_md "$root" .agents/skills a1 true "First Firstmate skill."
  skill_md "$root" .agents/skills a2 true "Second Firstmate skill."
  skill_md "$root" skills b1 true "Public skill."
  skill_md "$global" . g1 dmi "First global skill."
  skill_md "$global" . g2 true "Second global skill."
  skill_md "$global" . g3 dmi "Third global skill."
  mkdir -p "$hermes/hermes_cli" "$hermes/plugins/platforms/discord"
  : > "$hermes/hermes_cli/__init__.py"
  : > "$hermes/plugins/__init__.py"
  : > "$hermes/plugins/platforms/__init__.py"
  : > "$hermes/plugins/platforms/discord/__init__.py"
  cat > "$hermes/hermes_cli/commands.py" <<'PY'
from types import SimpleNamespace
COMMAND_REGISTRY = [SimpleNamespace(name="cmd%d" % i, cli_only=False) for i in range(89)]
COMMAND_REGISTRY += [SimpleNamespace(name="help", cli_only=False), SimpleNamespace(name="clionly", cli_only=True)]
def _resolve_config_gates():
    return set()
def _is_gateway_available(cmd, gates=None):
    return not cmd.cli_only
def resolve_command(name):
    return next((cmd for cmd in COMMAND_REGISTRY if cmd.name == name), None)
PY
  printf '_DISCORD_MAX_APP_COMMANDS = 100\n_NATIVE_SLASH_COMMAND_SPECS = (("thread",), ("help",), ("new",), ("stop",))\n' \
    > "$hermes/plugins/platforms/discord/adapter.py"
  out=$(FM_ROOT_OVERRIDE="$root" FM_EXT_GLOBAL_SKILL_DIRS="$global" \
    FM_EXT_HIDDEN_SKILLS="a1:g1:ghost" plugin_env "$hermes" 2>&1 <<'PY'
import logging, sys
from unittest.mock import Mock
logging.basicConfig(level=logging.INFO, format="%(message)s")
sys.path.insert(0, sys.argv[1])
import skill_commands
ctx = Mock()
ctx.manifest.name = "firstmate-comms"
ctx._manager._plugin_commands = {"fm": {"plugin": "firstmate-comms"}, "other": {"plugin": "other-plugin"}}
skill_commands.register_skill_commands(ctx)
print("hermes=" + ",".join(c.args[0] for c in ctx.register_command.call_args_list))
PY
  ) || fail "hidden skill cap registration failed: $out"
  assert_contains "$out" "hermes=a2,b1,g2,g3" \
    "hidden Firstmate and global skills must get no command, and skills past the cap must take their places"
  assert_contains "$out" "hidden skill /ghost matched no skill" \
    "a hidden name that matches no skill must warn"
  assert_contains "$out" "skill commands registered 4: /a2 /b1 /g2 /g3; dropped at Discord's cap 0: none; skipped 0: none; hidden 2: /a1 /g1" \
    "the registration log must list hidden skills in their own group"
  assert_not_contains "$out" "dropped from Discord's command picker" \
    "freeing a hidden skill's place must leave no command dropped at the cap"
  pass "hidden skills get no slash command, their place goes to the next skill, and they are logged apart"
}

# --- a hidden skill still reaches Firstmate as text --------------------------
#
# Hiding is about the command list only. Hiding skips slash-command
# registration, so typed /<name> <text> is an ordinary dedicated-channel
# message, exactly as a command dropped at the cap is today, and /fm
# /<name> <text> reaches Firstmate through /fm unchanged.

test_hidden_skill_still_reaches_firstmate_by_fm_and_dedicated_channel() {
  local root home out
  root="$TMP_ROOT/hidden-reach-root"
  home="$TMP_ROOT/hidden-reach-home"
  setup_home "$home"
  skill_md "$root" .agents/skills afk true "Go away for a while."
  skill_md "$root" .agents/skills bearings true "Show the fleet status."
  skill_md "$root" .agents/skills updatefirstmate true "Update Firstmate."
  out=$(FIXTURE_ROOT="$root" FM_EXT_GLOBAL_SKILL_DIRS="" \
    FM_EXT_HIDDEN_SKILLS="afk:updatefirstmate" plugin_env "$home" <<'PY'
import os, sys
from pathlib import Path
sys.path.insert(0, os.environ["PYTHONPATH"])
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from unittest.mock import Mock
import fmevents as ev, intake, skill_commands
home = sys.argv[1]
os.environ["FM_HOME"] = home
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
ctx = Mock()
ctx.manifest.name = "firstmate-comms"
ctx._manager._plugin_commands = {}
skill_commands.register_skill_commands(ctx, Path(os.environ["FIXTURE_ROOT"]))
print("registered=" + ",".join(c.args[0] for c in ctx.register_command.call_args_list))
Path(home, "config", "ext-channel").write_text(ev.C + "\n")

def fm(msgid, text):
    assert intake.pre_gateway_dispatch_hook(ev.slash(msgid, text)) is None
    return intake.handle_fm_command(intake.fm_request_text(text))

print("fm-hidden=" + fm("820000000000000001", "/fm /afk now"))
print("fm-visible=" + fm("820000000000000002", "/fm /bearings now"))
assert (intake.pre_gateway_dispatch_hook(ev.message("820000000000000003", "/afk now")) or {}).get("action") == "skip"
assert (intake.pre_gateway_dispatch_hook(ev.message("820000000000000004", "/bearings now")) or {}).get("action") == "skip"
records = ev.inbox(home)
identity = {"message_id", "recorded_at", "request_id", "slug"}
def differing(a, b):
    return sorted(k for k in set(a) | set(b) if k not in identity and k != "text" and a.get(k) != b.get(k))
hidden_fm = records["820000000000000001"]
visible_fm = records["820000000000000002"]
hidden_msg = records["820000000000000003"]
visible_msg = records["820000000000000004"]
print("hidden-fm-text=%r origin=%s invocation-free-diff=%s" % (
    hidden_fm["text"], hidden_fm["origin"], ",".join(differing(hidden_fm, visible_fm)) or "none"))
print("hidden-msg-text=%r origin=%s diff=%s" % (
    hidden_msg["text"], hidden_msg["origin"], ",".join(differing(hidden_msg, visible_msg)) or "none"))
print("hidden-msg-field=%s" % (hidden_msg.get("invocation") is None))
PY
  ) || fail "hidden skill reach case failed: $out"
  assert_contains "$out" "registered=bearings" \
    "both hidden skills must be absent from the registered command list"
  assert_equals "$(grep -c '^fm-hidden=Aye, captain - Firstmate has it.$' <<<"$out")" 1 \
    "/fm /<hidden> must be admitted with the fast ack"
  assert_contains "$out" "hidden-fm-text='/afk now' origin=slash invocation-free-diff=none" \
    "/fm /<hidden> must file the same inbox record as /fm for a visible skill"
  assert_contains "$out" "hidden-msg-text='/afk now' origin=message diff=none" \
    "typed /<hidden> in the dedicated channel must file the same message record as before"
  assert_contains "$out" "hidden-msg-field=True" \
    "a typed dedicated-channel message must carry no slash invocation"
  pass "a hidden skill still reaches Firstmate as /fm text and as dedicated-channel text"
}

# --- unset or empty hidden list matches the old registration name for name ---

test_hidden_skills_unset_or_empty_change_nothing() {
  local root out
  root="$TMP_ROOT/hidden-unset-root"
  skill_md "$root" .agents/skills alpha true "Alpha skill."
  skill_md "$root" .agents/skills beta true "Beta skill."
  out=$(FM_ROOT_OVERRIDE="$root" FM_EXT_GLOBAL_SKILL_DIRS="" plugin_env x 2>&1 <<'PY'
import logging, os
from unittest.mock import Mock
logging.basicConfig(level=logging.INFO, format="%(message)s")
import skill_commands
def registered():
    ctx = Mock()
    ctx.manifest.name = "firstmate-comms"
    ctx._manager._plugin_commands = {}
    skill_commands.register_skill_commands(ctx)
    return [(c.args[0], c.kwargs["description"]) for c in ctx.register_command.call_args_list]
os.environ.pop("FM_EXT_HIDDEN_SKILLS", None)
unset = registered()
os.environ["FM_EXT_HIDDEN_SKILLS"] = ""
empty = registered()
print("unset=%r" % (unset,))
print("empty=%r" % (empty,))
print("same=%s" % (unset == empty))
print("expected=%s" % (unset == [("alpha", "Alpha skill."), ("beta", "Beta skill.")]))
PY
  ) || fail "hidden unset registration failed: $out"
  assert_contains "$out" "same=True" "unset and empty hidden lists must register identically"
  assert_contains "$out" "expected=True" "unset and empty hidden lists must keep the old registration"
  assert_not_contains "$out" "hidden skill /" "an unset or empty hidden list must log no hidden-skill warning"
  assert_not_contains "$out" "; hidden " "an unset or empty hidden list must add no hidden log group"
  pass "unset and empty FM_EXT_HIDDEN_SKILLS leave registration unchanged name for name"
}

# --- an unknown hidden name warns and changes nothing ------------------------

test_hidden_skill_unknown_name_warns_without_changing_registration() {
  local root out
  root="$TMP_ROOT/hidden-unknown-root"
  skill_md "$root" .agents/skills alpha true "Alpha skill."
  skill_md "$root" .agents/skills beta true "Beta skill."
  out=$(FM_ROOT_OVERRIDE="$root" FM_EXT_GLOBAL_SKILL_DIRS="" \
    FM_EXT_HIDDEN_SKILLS="ghost" plugin_env x 2>&1 <<'PY'
import logging, os, sys
from unittest.mock import Mock
logging.basicConfig(level=logging.INFO, format="log: %(message)s", stream=sys.stdout)
import skill_commands
def registered():
    ctx = Mock()
    ctx.manifest.name = "firstmate-comms"
    ctx._manager._plugin_commands = {}
    skill_commands.register_skill_commands(ctx)
    return ",".join(c.args[0] for c in ctx.register_command.call_args_list)
print("ghost=" + registered())
os.environ["FM_EXT_HIDDEN_SKILLS"] = "alpha:ghost"
print("alpha-ghost=" + registered())
PY
  ) || fail "hidden unknown-name case failed: $out"
  assert_contains "$out" "ghost=alpha,beta" \
    "an unknown hidden name must leave the registered commands unchanged"
  assert_contains "$out" "alpha-ghost=beta" \
    "a known hidden name beside an unknown one must still be hidden"
  assert_contains "$out" "log: firstmate-comms: hidden skill /ghost matched no skill" \
    "an unknown hidden name must be logged as a warning"
  assert_contains "$out" "; hidden 1: /alpha" \
    "the registration log must list the hidden skill in its own group"
  pass "an unknown hidden name warns and changes nothing; the log lists hidden skills"
}

# --- a name Hermes's own skill also claims reaches Firstmate -----------------
#
# Drives the installed Hermes gateway's real plugin loader, pre_gateway_dispatch
# hook, and idle command dispatch (GatewayRunner._hm_dispatch_idle_commands):
# with a Hermes skill and a global skill both named grill-with-docs, the typed
# /grill-with-docs must file a Firstmate request and must not be rewritten into
# Hermes's skill prompt. Only Hermes's registry built-in resolution and canonical
# dispatch are stood in, because they are about core commands, not this name.

hermes_gateway_python() {
  local py
  for py in ${FM_TEST_HERMES_PYTHON:-} "$HOME"/.hermes/installs/*/environments/*/venv/bin/python; do
    [ -x "$py" ] || continue
    if HERMES_DISABLE_LAZY_INSTALLS=1 HERMES_HOME="$TMP_ROOT/hermes-probe" \
      PYTHONPATH="${FM_TEST_HERMES_ROOT:-$HOME/.hermes/hermes-agent}" "$py" -c \
      'import gateway.run, hermes_cli.plugins, agent.skill_commands' >/dev/null 2>&1; then
      printf '%s\n' "$py"
      return 0
    fi
  done
  return 1
}

test_hermes_dispatches_a_shared_skill_name_to_firstmate() {
  local py home hermes global out
  mkdir -p "$TMP_ROOT/hermes-probe"
  if ! py=$(hermes_gateway_python); then
    echo "skip: the Hermes takeover case needs the installed Hermes gateway Python (set FM_TEST_HERMES_PYTHON and FM_TEST_HERMES_ROOT)"
    return 0
  fi
  home="$TMP_ROOT/takeover-home"
  hermes="$TMP_ROOT/takeover-hermes"
  global="$TMP_ROOT/takeover-global"
  setup_home "$home"
  skill_md "$hermes" skills grill-with-docs - "Hermes's own copy of grill-with-docs."
  skill_md "$global" . grill-with-docs dmi "The global grill-with-docs skill."
  out=$(cd "$TMP_ROOT" && HERMES_DISABLE_LAZY_INSTALLS=1 HERMES_HOME="$hermes" FM_HOME="$home" \
    FM_ROOT_OVERRIDE="$ROOT" FM_EXT_GLOBAL_SKILL_DIRS="$global" PLUGIN="$PLUGIN" \
    GUILD="$GUILD" CHANNEL="$CHANNEL" AUTHOR="$AUTHOR" \
    PYTHONPATH="${FM_TEST_HERMES_ROOT:-$HOME/.hermes/hermes-agent}" "$py" - 2>&1 <<'PY'
import asyncio, json, os
from pathlib import Path
from types import SimpleNamespace
from hermes_cli.plugins import get_plugin_manager, get_plugin_command_handler
from hermes_cli.plugins_manifest import parse_manifest_file
from hermes_cli.commands import is_gateway_known_command
from agent.skill_commands import resolve_skill_command_key
from gateway.config import GatewayConfig, Platform
from gateway.platforms.event import MessageEvent
from gateway.run import GatewayRunner
from gateway.session import SessionSource

manager = get_plugin_manager()
manager.discover_and_load()
plugin_dir = Path(os.environ["PLUGIN"])
manager._load_plugin(parse_manifest_file(plugin_dir / "plugin.yaml", plugin_dir, "user", ""))
print("hermes-skill=%s" % resolve_skill_command_key("grill-with-docs"))
print("plugin-command=%s" % (get_plugin_command_handler("grill-with-docs") is not None))
# The busy path defers every gateway-known command, plugin commands included,
# to the plugin dispatch instead of rewriting it into a skill turn.
print("gateway-known=%s" % is_gateway_known_command("grill-with-docs"))

G, C, A = os.environ["GUILD"], os.environ["CHANNEL"], os.environ["AUTHOR"]
runner = object.__new__(GatewayRunner)
runner.config = GatewayConfig()
runner._draining = False
runner._route_stop_epoch = lambda key: 0

async def resolve(event, source, quick_key):
    return False, None, event.get_command(), None

async def canonical(event, source, quick_key, name):
    return False, None

runner._hm_resolve_command = resolve
runner._hm_dispatch_canonical_command = canonical
source = SessionSource(platform=Platform.DISCORD, chat_id=C, chat_type="group",
                       user_id=A, user_name="u", guild_id=G)
raw = SimpleNamespace(id=744444444444444444, guild_id=int(G), channel_id=int(C),
                      type=SimpleNamespace(value=2), user=SimpleNamespace(id=int(A)))

async def main():
    event = await runner._hm_pre_gateway_dispatch_hook(
        MessageEvent(text="/grill-with-docs hello", source=source, raw_message=raw), source)
    print("dispatch=%r" % (await runner._hm_dispatch_idle_commands(event, source, "qk"),))
    print("event-text=%r" % event.text)

asyncio.run(main())
for record in (Path(os.environ["FM_HOME"]) / "state" / "ext-inbox").glob("*.json"):
    data = json.loads(record.read_text())
    print("inbox=%s origin=%s" % (data["text"], data["origin"]))
PY
  ) || fail "the real Hermes dispatch run failed: $out"
  assert_contains "$out" "hermes-skill=/grill-with-docs" "the fixture must give Hermes its own grill-with-docs skill"
  assert_contains "$out" "plugin-command=True" "the global skill must register as a plugin command"
  assert_contains "$out" "gateway-known=True" "the busy path must treat the plugin command as a known command"
  assert_contains "$out" "dispatch=(True, '/grill-with-docs hello\\nAye, captain - Firstmate has it.')" \
    "Hermes must dispatch /grill-with-docs to the Firstmate command"
  assert_contains "$out" "event-text='/grill-with-docs hello'" \
    "Hermes must not rewrite /grill-with-docs into its own skill prompt"
  assert_contains "$out" "inbox=/grill-with-docs hello origin=slash" \
    "/grill-with-docs must file a Firstmate request"
  pass "the installed Hermes gateway dispatches a name its own skill also claims to Firstmate's intake"
}

# --- the gateway records the service unit it runs in -------------------------
#
# bin/fm-ext-gateway.sh restarts the unit this record names, so the cgroup
# parse decides which gateway a restart reaches, and the MainPID check keeps a
# foreground gateway from recording whatever service it happens to run inside.
# A fake systemctl first on PATH answers MainPID; the real manager is never asked.

test_gateway_records_its_systemd_unit() {
  local home off fakebin out
  home="$TMP_ROOT/gateway-record"
  off="$TMP_ROOT/gateway-record-off"
  setup_home "$home"
  mkdir -p "$off/config"
  fakebin=$(fm_fakebin "$TMP_ROOT/gateway-record-fake")
  cat > "$fakebin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
cat "$FAKE_MAINPID"
SH
  chmod +x "$fakebin/systemctl"
  out=$(PATH="$fakebin:$PATH" OFF="$off" FAKE_LOG="$TMP_ROOT/gateway-record-fake/systemctl.log" \
    FAKE_MAINPID="$TMP_ROOT/gateway-record-fake/mainpid" plugin_env "$home" 2>&1 <<'PY'
import json, logging, os, sys
from pathlib import Path
import gateway_unit
cases = {
    "user-v2": "0::/user.slice/user-1001.slice/user@1001.service/app.slice/hermes-gateway.service\n",
    "profile-v2": "0::/user.slice/user-1001.slice/user@1001.service/app.slice/hermes-gateway-fmcomms.service\n",
    "system-v2": "0::/system.slice/hermes-gateway.service\n",
    "v1": "12:pids:/user.slice\n1:name=systemd:/user.slice/user-1001.slice/user@1001.service/app.slice/gw.service\n",
    "manager-only": "0::/user.slice/user-1001.slice/user@1001.service/init.scope\n",
    "session": "0::/user.slice/user-1001.slice/session-4.scope\n",
    "none": "",
}
for name, text in cases.items():
    print("%s=%s" % (name, ":".join(gateway_unit.systemd_unit(text))))
logging.basicConfig(level=logging.INFO, format="log: %(message)s", stream=sys.stdout)
home = Path(sys.argv[1])
record_path = home / "state" / "ext-gateway.json"
fake = Path(os.environ["FAKE_MAINPID"])
cgroup = Path(os.environ["OFF"]).parent / "gateway-record-cgroup"
cgroup.write_text("0::/user.slice/user-1001.slice/user@1001.service/app.slice/hermes-gateway.service\n")
gateway_unit.CGROUP = cgroup

fake.write_text("%d\n" % os.getpid())
gateway_unit.record_gateway(home)
record = json.loads(record_path.read_text())
print("main-record=%s" % json.dumps(record, sort_keys=True))

fake.write_text("1\n")
gateway_unit.record_gateway(home)
print("other-main-written=%s" % record_path.exists())

record_path.write_text('{"unit":"stale.service","scope":"user"}\n')
cgroup.write_text("0::/user.slice/user-1001.slice/session-4.scope\n")
gateway_unit.record_gateway(home)
print("no-unit-written=%s" % record_path.exists())

off = Path(os.environ["OFF"])
gateway_unit.record_gateway(off)
print("off-written=%s" % (off / "state" / "ext-gateway.json").exists())
PY
  ) || fail "gateway record case failed: $out"
  assert_contains "$out" "user-v2=user:hermes-gateway.service" "a user unit must be recorded with user scope"
  assert_contains "$out" "profile-v2=user:hermes-gateway-fmcomms.service" "a per-profile unit name must be read, not assumed"
  assert_contains "$out" "system-v2=system:hermes-gateway.service" "a system unit must be recorded with system scope"
  assert_contains "$out" "v1=user:gw.service" "a cgroup v1 systemd line must be read"
  assert_contains "$out" "manager-only=:" "a process in the user manager itself has no gateway unit"
  assert_contains "$out" "session=:" "a gateway started from a login session has no unit"
  assert_contains "$out" "none=:" "no cgroup data means no unit"
  assert_contains "$out" 'main-record={"scope": "user", "unit": "hermes-gateway.service"}' \
    "the unit's main process must record exactly that unit and its scope"
  assert_grep "--user show -p MainPID --value hermes-gateway.service" "$TMP_ROOT/gateway-record-fake/systemctl.log" \
    "the user unit's MainPID must be asked of the user manager"
  assert_contains "$out" "other-main-written=False" \
    "a gateway that is not the unit's main process must leave no record, not even the earlier one"
  assert_contains "$out" "log: firstmate-comms: gateway not recorded: this gateway is not the main process of user unit hermes-gateway.service" \
    "a refused record must log why"
  assert_contains "$out" "no-unit-written=False" "a gateway outside a systemd unit must remove a stale record"
  assert_contains "$out" "off-written=False" "a home that has not opted in must not get a record"
  pass "the gateway records its systemd unit only as that unit's main process, only in an opted-in home"
}

# --- /<skill> text files exactly what /fm /<skill> text files ----------------

test_skill_command_files_the_same_request_as_fm() {
  local home out
  home="$TMP_ROOT/skill-intake"
  setup_home "$home"
  out=$(plugin_env "$home" <<'PY'
import json, os, sys
sys.path.insert(0, os.environ.get("PYTHONPATH", ""))
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from unittest.mock import Mock
import fmevents, intake, skill_commands
os.environ["FM_HOME"] = sys.argv[1]
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
ctx = Mock()
skill_commands.register_skill_commands(ctx)
handler = {c.args[0]: c.kwargs["handler"] for c in ctx.register_command.call_args_list}["bearings"]

def send(msgid, text, args, run, author=fmevents.A):
    intake.pre_gateway_dispatch_hook(fmevents.slash(msgid, text, author=author))
    return run(args)

pairs = [("lavish", "711111111111111111", "811111111111111111"),
         ("", "722222222222222222", "822222222222222222")]
for args, skill_id, fm_id in pairs:
    print(send(skill_id, ("/bearings " + args).strip(), args, handler))
    print(send(fm_id, ("/fm /bearings " + args).strip(), ("/bearings " + args).strip(), intake.handle_fm_command))
records = fmevents.inbox(sys.argv[1])
# Per-request identity: the Discord message, request id, slug, and record time.
identity = {"message_id", "recorded_at", "request_id", "slug"}
for args, skill_id, fm_id in pairs:
    skill, fm = dict(records[skill_id]), dict(records[fm_id])
    differing = sorted(k for k in set(skill) | set(fm) if k not in identity and skill.get(k) != fm.get(k))
    print("text=%r differs=%s" % (skill["text"], ",".join(differing) or "none"))
print(send("733333333333333333", "/bearings", "", handler, author=os.environ["DENIED"]))
PY
  ) || fail "skill command intake failed: $out"
  assert_equals "$(grep -c '^Aye, captain - Firstmate has it.$' <<<"$out")" 4 "every admitted command must get the fast ack"
  assert_contains "$out" "text='/bearings lavish' differs=none" \
    "/bearings lavish must file the same request as /fm /bearings lavish"
  assert_contains "$out" "text='/bearings' differs=none" \
    "/bearings must file the same request as /fm /bearings"
  assert_contains "$out" "it is not on the local allowlist" "a skill command must pass the /fm allowlist"
  pass "/<skill> text files the same inbox request as /fm /<skill> text, under the same allowlist"
}

# --- a top-level slash command records the command as invoked -----------------
#
# A slash interaction leaves no message in the channel, so the poster shows the
# command itself; the intake must hand it over exactly as the captain invoked
# it, for /fm and for a skill command alike.

test_top_level_slash_commands_record_their_invocation() {
  local home out
  home="$TMP_ROOT/slash-invocation"
  setup_home "$home"
  printf '%s\n' "$CHANNEL" > "$home/config/ext-channel"
  out=$(plugin_env "$home" <<'PY'
import json, os, sys
from pathlib import Path
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
from unittest.mock import Mock
import fmevents, intake, skill_commands
os.environ["FM_HOME"] = sys.argv[1]
os.environ["FM_ROOT_OVERRIDE"] = sys.argv[2]
ctx = Mock()
skill_commands.register_skill_commands(ctx)
handler = {c.args[0]: c.kwargs["handler"] for c in ctx.register_command.call_args_list}["bearings"]
for msgid, text, args, run in [
        ("741111111111111111", "/bearings lavish please", "lavish please", handler),
        ("742222222222222222", "/fm ship the login fix", "ship the login fix", intake.handle_fm_command),
        ("743333333333333333", "/fm /bearings lavish", "/bearings lavish", intake.handle_fm_command)]:
    intake.pre_gateway_dispatch_hook(fmevents.slash(msgid, text))
    print(run(args))
for path in sorted((Path(sys.argv[1]) / "state" / "ext-context").glob("*.json")):
    record = json.loads(path.read_text())
    if "message_id" in record:  # skip the one-wake offer markers
        print("context %s invocation=%r" % (record["message_id"], record.get("invocation")))
PY
  ) || fail "slash invocation intake failed: $out"
  assert_equals "$(grep -c '^Aye, captain - Firstmate has it.$' <<<"$out")" 3 "every top-level command must be admitted"
  assert_contains "$out" "context 741111111111111111 invocation='/bearings lavish please'" \
    "a skill command must record itself as invoked"
  assert_contains "$out" "context 742222222222222222 invocation='/fm ship the login fix'" \
    "/fm must record itself as invoked, not only its order"
  assert_contains "$out" "context 743333333333333333 invocation='/fm /bearings lavish'" \
    "/fm naming a skill must record the whole command as invoked"
  pass "a top-level slash command records the command exactly as invoked"
}

# --- an admitted slash command's reply shows the command as invoked ----------
#
# Hermes deletes the interaction's own response, so the plugin's reply is the
# only place the command shows: it carries the command exactly as invoked plus
# the acknowledgement, at top level and in a thread, pings nobody, fits one
# Discord message, and a refused command gets its refusal alone.

test_slash_replies_show_the_command_as_invoked() {
  local home out
  home="$TMP_ROOT/slash-echo"
  setup_home "$home"
  printf '%s\n' "$CHANNEL" > "$home/config/ext-channel"
  out=$(THREAD=777777777777777777 plugin_env "$home" <<'PY'
import hashlib, json, os, sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock
sys.path.insert(0, os.environ["FM_EVENTS_DIR"])
import fmevents as ev
home, root = sys.argv[1], sys.argv[2]
edge = ev.setup(home, root)
import intake, skill_commands
G, C, A, T, D = ev.G, ev.C, ev.A, os.environ["THREAD"], os.environ["DENIED"]
ACK = "Aye, captain - Firstmate has it."
REFUSED = "Firstmate refused this request: it is not on the local allowlist."
ctx = Mock()
skill_commands.register_skill_commands(ctx)
bearings = {c.args[0]: c.kwargs["handler"] for c in ctx.register_command.call_args_list}["bearings"]

def in_thread(msgid, text, author=A):
    """A slash command used inside a thread under the channel."""
    source = SimpleNamespace(platform=SimpleNamespace(value="discord"), chat_id=T,
        chat_type="thread", user_id=author, user_name="u", thread_id=T, message_id=None)
    raw = SimpleNamespace(id=int(msgid), guild_id=int(G), channel_id=int(T),
        channel=SimpleNamespace(id=int(T), parent_id=int(C)), type=SimpleNamespace(value=2),
        user=SimpleNamespace(id=int(author)))
    return SimpleNamespace(text=text, source=source, raw_message=raw, message_id=None)

def run(event, handler, args):
    intake.pre_gateway_dispatch_hook(event)
    before = len(edge.posts)
    return handler(args), edge.posts[before:]

def starter(where, msgid):
    rid = "discord:%s:%s:%s:%s" % (G, C, where, msgid)
    path = Path(home, "state", "ext-outbox", hashlib.sha256(rid.encode()).hexdigest() + ".thread.json")
    return json.loads(path.read_text()).get("starter") if path.exists() else None

for name, event, handler, args, where, shown in [
        ("fm-top", ev.slash("751111111111111111", "/fm ship the login fix"),
         intake.handle_fm_command, "ship the login fix", C, "/fm ship the login fix"),
        ("skill-top", ev.slash("752222222222222222", "/bearings lavish"), bearings, "lavish", C,
         "/bearings lavish"),
        ("fm-thread", in_thread("753333333333333333", "/fm and the notes"),
         intake.handle_fm_command, "and the notes", T, "/fm and the notes"),
        ("skill-thread", in_thread("754444444444444444", "/bearings"), bearings, "", T, "/bearings")]:
    reply, posts = run(event, handler, args)
    assert reply == "", (name, reply)
    assert [p["channel"] for p in posts] == [where], (name, posts)
    body = posts[0]["body"]
    assert body["content"] == "<@%s>: %s\n%s" % (A, shown, ACK), (name, body)
    assert body["allowed_mentions"] == {"parse": []}, (name, body)
    recorded = starter(where, event.raw_message.id)
    if where == C:
        assert recorded == {"texts": [body["content"]], "message_id": posts[0]["id"]}, (name, recorded)
    else:
        assert recorded is None, (name, recorded)
    print("%s=shown" % name)

# Long and mention-laden: one silenced message within Discord's cap, cut
# visibly, while the request keeps every character.
long_args = "check <@999999999999999999> and @everyone " + "\U0001F600" * 1000 + " tail"
reply, posts = run(ev.slash("755555555555555555", "/fm " + long_args), intake.handle_fm_command, long_args)
body = posts[0]["body"]
assert reply == "" and len(posts) == 1, (reply, posts)
assert len(body["content"].encode("utf-16-le")) // 2 <= 2000, len(body["content"])
assert body["content"].startswith("<@%s>: /fm check <@999999999999999999> and @everyone \U0001F600" % A), body
assert body["content"].endswith("\U0001F600\u2026\n" + ACK), body["content"][-60:]
assert body["allowed_mentions"] == {"parse": []}, body
assert ev.inbox(home)["755555555555555555"]["text"] == long_args
print("long=cut")

# Refused, at top level and in a thread: the refusal alone, nothing posted.
for msgid, event, handler, args in [
        ("756666666666666666", ev.slash("756666666666666666", "/fm let me in", author=D),
         intake.handle_fm_command, "let me in"),
        ("757777777777777777", in_thread("757777777777777777", "/bearings", author=D), bearings, "")]:
    reply, posts = run(event, handler, args)
    assert (reply, posts) == (REFUSED, []), (msgid, reply, posts)
    assert msgid not in ev.inbox(home)
print("refused=alone")

# When the plugin cannot post, Hermes posts the fallback: no attribution and
# a zero-width space after every "@", so no mention can parse.
os.environ.pop("DISCORD_BOT_TOKEN")
args = "ping <@999999999999999999> and @everyone please"
reply, posts = run(ev.slash("758888888888888888", "/fm " + args), intake.handle_fm_command, args)
assert posts == [], posts
assert reply == "/fm ping <@\u200b999999999999999999> and @\u200beveryone please\n" + ACK, repr(reply)
reply, posts = run(ev.slash("759999999999999999", "/fm " + long_args), intake.handle_fm_command, long_args)
assert len(reply.encode("utf-16-le")) // 2 <= 2000 and reply.endswith("\u2026\n" + ACK), repr(reply[-60:])
assert all(reply[i + 1] == "\u200b" for i, char in enumerate(reply) if char == "@"), reply[:80]
assert starter(C, "758888888888888888") is None
print("fallback=silenced")
PY
  ) || fail "slash reply case failed: $out"
  for line in fm-top=shown skill-top=shown fm-thread=shown skill-thread=shown long=cut \
    refused=alone fallback=silenced; do
    assert_contains "$out" "$line" "slash reply case $line must hold"
  done
  pass "an admitted slash command's reply shows the command as invoked, silenced and within Discord's cap"
}

test_attachment_injection_never_becomes_trusted_text


test_attachment_only_empty_raw_stays_empty_end_to_end
test_profile_cache_home_admits_the_profile_cache
test_skill_commands_come_from_user_invocable_frontmatter
test_skill_command_files_the_same_request_as_fm
test_top_level_slash_commands_record_their_invocation
test_slash_replies_show_the_command_as_invoked
test_skill_commands_past_discords_cap_are_logged
test_hidden_skills_free_a_cap_slot_and_log_their_group
test_hidden_skill_still_reaches_firstmate_by_fm_and_dedicated_channel
test_hidden_skills_unset_or_empty_change_nothing
test_hidden_skill_unknown_name_warns_without_changing_registration
test_hermes_dispatches_a_shared_skill_name_to_firstmate
test_gateway_records_its_systemd_unit
echo "all fm-ext-plugin-dest tests passed"
