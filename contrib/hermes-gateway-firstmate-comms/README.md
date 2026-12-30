# Hermes Gateway plugin: Firstmate Communication Officer

Install this directory into a **dedicated Hermes Gateway profile**, never the crewmate TUI profile.
Supported Hermes gateway range is 0.20.0 and newer, verified against 0.20.5.

Crewmate Hermes is a separate adapter.
Firstmate still launches crewmates with `hermes chat --tui`.
That command is not this Discord gateway.

## Gateway layouts

This plugin runs under one of two Hermes gateway layouts.
A dedicated gateway serves one profile, for example `~/.hermes/profiles/fmcomms`, under its own service unit; its process `HERMES_HOME` may name the profile home or the base Hermes home.
A multi-profile gateway runs one `hermes-gateway.service` that serves several profiles, and each profile loads this plugin under its own home.
For the plugin's attachment environment and cache admission rules in both layouts, see the [local bridge reference](../../docs/configuration.md#discord-attachments).
Check which layout a profile runs under, because a Hermes update can leave a profile served by the default `hermes-gateway.service` instead of its own unit.
Installing a gateway from an arbitrary `HERMES_HOME` path reuses and rewrites the default `hermes-gateway.service` on Hermes 0.20.5, so prefer the profile path.
Copy or symlink this plugin into the profile's `plugins/firstmate-comms/` directory.
Enable it in that profile's Hermes `config.yaml` `plugins.enabled` list.
Do not add this plugin to a crewmate profile that Firstmate's Hermes turn-end hook manages.
The gateway process is `hermes gateway`, not `hermes chat --tui`.

## Bot identity

Discord REST calls (posts, edits, thread renames, and the bot user lookup) authenticate as the owning profile's bot.
At registration, the owning home comes from Hermes's `get_hermes_home()`, with the plugin manifest's install path as the fallback when that API is unavailable.
The token source depends on the layout:

- Dedicated gateway (process home is the profile home): the process environment first, then the owning profile's secret scope.
- Multi-profile gateway (process home differs from the profile home): the owning profile's secret scope only.

Each source checks `DISCORD_BOT_TOKEN` before `HERMES_DISCORD_TOKEN`.
Profile secrets are resolved through Hermes's `build_profile_secret_scope(home)`, rather than the adapter's configured token; when Hermes is unavailable, the fallback reads the owning home's `.env`.
The poster resolves credentials on each use, so replacing or removing a profile token affects subsequent REST calls without restarting the poster.

When the owning profile has no token, the poster does not fall back to another profile's token.
It logs `fm-ext-poster: bot identity no token (tried ...)` naming the sources it tried, and delivery remains transient with `missing DISCORD_BOT_TOKEN` until a token appears.
The log names the resolved source (`process-env` or `profile-env`) and never prints token material.

## Testing a gateway

Gateway validation, tests, and ad-hoc checks must use foreground `hermes gateway run` through `bin/fm-hermes-sandbox.sh`, whose header owns the sandbox contract; `tests/fm-hermes-sandbox.test.sh` proves confinement.
Never use gateway service-control subcommands (install, start, restart, stop, or uninstall) for checks; the sandbox disconnects the real user manager.

## Local Firstmate bridge

Point the gateway at the Firstmate home with `FM_HOME` in the gateway environment.
Firstmate opt-in is `config/ext-bridge` plus `config/ext-secret` (mode 0600) and `config/ext-allowlist`.
Creating `config/ext-bridge` is the only way to turn the bridge on: this plugin cannot activate a home that has not opted in, and `FM_EXT_BRIDGE` only ever disables a configured bridge.

If the plugin is copied rather than symlinked into `$HERMES_HOME`, also set `FM_ROOT_OVERRIDE` to the Firstmate checkout, because a copied plugin cannot find `bin/fm-ext-intake.sh` by walking up from its own path.

Allowlist lines are fail-closed, and how narrow the rule is decides what a request may do:

```
<guild>                      # admitted, but every project change waits for the captain
<guild>:<channel>            # admitted, but every project change waits for the captain
<guild>:<channel>:<author>   # recommended: standing authority to act on normal work
```

Prefer the three-component form.
A `<guild>` rule does **not** hand every member of that Discord server command authority over the machine: those requests are answered and investigated, but anything that changes a project needs the captain's confirmation first.
A rule with an empty component (`<guild>:`) or a fourth component is malformed and is ignored, so a typo cannot widen a grant.
The allowlist decision lives in `bin/fm-ext-intake.sh`, which this plugin calls; the plugin keeps no copy of the rule grammar and reports the refusal that script returns.

## Finding Firstmate's tools

Firstmate's `bin/` scripts need tools such as `tasks-axi`, its `node` runtime, and `jq` on `PATH`.
A gateway service's `PATH` can omit tool directories available in your shell, preventing a decision click from reading Firstmate's board.

The shared `tool_path.py` helper keeps the gateway's own `PATH` first and appends directories reported by an interactive login shell for every Firstmate script launch, including decisions, intake, and outbox posting.
It selects an absolute `SHELL` value when set, otherwise the account's passwd shell, falling back to `/bin/sh` when neither is available; it does not hard-code tool installation paths.
The shell probe has a five-second timeout and no terminal or input, and its result, including a failed probe, is cached per selected shell for the life of the gateway process.
If the probe fails, launches retain the gateway's `PATH`; restart the gateway after fixing shell startup or changing its tool directories so the plugin can discover them again.
When a decision click cannot read the board because `tasks-axi` is missing or incompatible, its notice includes "compatible tasks-axi is required", the journal names the failed `settle_if_closed` step, and no request is filed.

## Sending a request

In the [dedicated Firstmate channel](#dedicated-firstmate-channel), just write the request as an ordinary message; every message an allowlisted author sends there, or in a thread under it, is a request.
Anywhere the gateway listens, a Discord reply to one of Firstmate's own messages is a request too, and Firstmate sees the message you replied to, so a reply of "yes" answers that message's question.
Outside the dedicated channel, keep the reply's mention on (Discord's default), because the gateway only hears messages that mention the bot there.
A message request uses the [delivery reactions](../../docs/configuration.md#delivery-reactions) instead of a text acknowledgement.
See the [topic-thread contract](../../docs/configuration.md#topic-threads-one-thread-per-request) for dedicated-channel conversations and routing elsewhere, including how a top-level slash command there shows the command and gets its own thread.

Anywhere else, send `/fm` from Discord's command pop-up: type `/fm`, pick this bot's `/fm` entry when the pop-up shows it, put the request in its box, and send.
For files attached to ordinary message requests, see the [attachment handling contract](../../docs/configuration.md#discord-attachments).
Outside the dedicated channel, typing `/fm hello` and pressing Enter before the pop-up appears sends ordinary chat text instead of the command, and the gateway ignores ordinary text that does not @mention the bot.
A slash command is a Discord interaction rather than a message, so it cannot take reactions and Hermes leaves no message showing what was asked.
An accepted `/fm` or skill command instead gets one reply where you used it, showing who asked and the command exactly as invoked, then "Aye, captain - Firstmate has it.", for example `@you: /ask-matt is the pdf fix worth one shotting or grill?`.
A top-level command in the dedicated channel starts the request's thread on that reply; the [topic-thread contract](../../docs/configuration.md#topic-threads-one-thread-per-request) owns the reply's length cut, mention silencing, and fallback.
A refused command, or one that could not be recorded, gets only the refusal or failure sentence, never the echo or the acknowledgement.
For thread authorization, reply routing, and the exact rules for the channel, replies, and reactions, see the [local bridge configuration reference](../../docs/configuration.md#local-communication-officer-bridge-configext-bridge).

## Skill commands

Each user-invocable skill also gets its own slash command beside `/fm`, for example `/bearings`, `/cleanup`, `/reflect`, `/stow`, `/ahoy`, or a global skill such as `/grill-with-docs`.
At registration the plugin reads the frontmatter of every `SKILL.md` one folder below these places, in this precedence order, and there is no hand-kept list:

1. The Firstmate checkout's `.agents/skills`, registering each skill with `user-invocable: true`.
2. The Firstmate checkout's `skills`, with the same rule.
3. The global skill folders, registering each skill with `user-invocable: true` or `disable-model-invocation: true`.
   `FM_EXT_GLOBAL_SKILL_DIRS` in the gateway environment lists them, separated like `PATH`; unset means `~/.agents/skills`, and an empty value turns global skills off.

`FM_EXT_HIDDEN_SKILLS` in the gateway environment lists skill names, separated like `PATH`, that get no slash command from any of those places.
A hidden skill's place in the registration order goes to the next skill.
Hiding changes only the command list: `/fm /<name> <text>` and `/<name> <text>` typed in the dedicated channel still reach Firstmate, and the skill's frontmatter is unchanged.
Unset or empty hides nothing, and a name that matches no skill is logged as a warning.

When two places hold a skill of the same name, the earlier one wins and the gateway log names the shadowed copy.
Each command takes optional text, and `/<skill> <text>` files the request `/<skill> <text>` through the same intake, allowlist, authority, and fast acknowledgement as `/fm`, so it is exactly what `/fm /<skill> <text>` would file.
A command's Discord description is the skill's `description`, cut on a word boundary to Discord's 100-character limit.

Hermes's own agent also registers `/<skill>` commands for the skills in its own skill folders, and many share a name with a global skill.
Hermes dispatches a plugin's command before its own skill commands, so the Firstmate command wins that name, and Hermes keeps `/skill <name>` for its own agent; the gateway log names each name taken over this way.
A skill whose name is not a valid Discord command name, or is already taken by a built-in Hermes command such as `/browser` or `/handoff`, a Discord gateway command such as `/skill` or `/thread`, or another plugin's command, gets no command.

Discord accepts at most 100 slash commands per bot.
Hermes fills them with its own commands first, keeps one for `/skill`, then lists plugin commands in registration order, so skill commands past the cap are dropped from Discord's command picker, global skills first.
A dropped command still reaches Firstmate as `/fm /<name> <text>`, or as `/<name> <text>` typed in the dedicated channel.
At registration the gateway log lists each skill command as registered, dropped at the cap, or skipped, with the reason, hidden skills in their own group, and a warning for any hidden name that matches no skill, under `firstmate-comms: skill command`.

The commands are read once at registration, so the gateway must restart after this plugin or any qualifying skill changes.
`/updatefirstmate` restarts it after Firstmate fast-forwards, and the owner can ask Firstmate in Discord to refresh skills, for example after editing a global skill; both run `bin/fm-ext-gateway.sh`, whose header owns when it restarts.
A restart cuts any Hermes chat that is mid-reply.
[The destination regression test](../../tests/fm-ext-plugin-dest.test.sh) covers the derived list, the precedence, the clash skips, the cap, hidden skills, the description cut, the matching inbox records, and, when the installed Hermes is available, the name takeover through Hermes's real dispatch.

## Dedicated Firstmate channel

The dedicated channel is off until you set it.

1. In Discord, create a text channel for Firstmate, for example `#firstmate`, in the server the bot is in.
2. Check that the bot can View Channel, Send Messages, Read Message History, Add Reactions, Attach Files, Create Public Threads, and Send Messages in Threads there.
3. With Developer Mode on (User Settings, Advanced), right-click the channel and pick Copy Channel ID.
4. In the Firstmate home, write that id on its own line to `config/ext-channel`, and add a `<guild>:<channel>:<author>` line for it to `config/ext-allowlist` so your messages there carry standing authority.
5. In the gateway profile's `.env`, add the channel id to `DISCORD_FREE_RESPONSE_CHANNELS` so Hermes hands this plugin messages that do not mention the bot, and set `DISCORD_REACTIONS=false` so Hermes's own processing reactions do not mark a message done before Firstmate has answered it.
6. Restart the gateway service so it reads the new `.env`; `config/ext-channel` itself is read per message and needs no restart.

Only the allowlist decides who may instruct Firstmate in that channel; anyone it refuses is ignored there.
`DISCORD_REACTIONS=false` also stops the 👀 and ✅ Hermes adds to messages its general agent handles in this gateway profile.

## Decision buttons

When Firstmate asks the captain to settle a decision, its post can carry one button per numbered option, for example Approve / Hold, plus a Discuss button.
The [decision buttons reference](../../docs/configuration.md#decision-buttons) owns the click workflow, sent and decided outcomes, notification recovery, fallbacks, confirmation, staleness, expiry, and authority boundaries.

Buttons need no extra Discord permission or gateway setting beyond the ones above.
After updating this plugin, restart the gateway service so it loads the click route.

Hermes 0.20.x has no plugin hook for Discord component clicks, so the plugin registers a discord.py `DynamicItem` for the `fmd:` and `fmc:` custom ids on the live client of the owning profile's Discord adapter.
The plugin finds that adapter through the gateway runner's per-profile adapter registry (`_adapters_for_profile`), the same lookup Hermes uses for multi-profile delivery.
Decision posts carry buttons only when the current client has the click route registered and its bot user id matches the identity looked up with the posting credential; an unavailable lookup or a credential change that leaves the client on another bot falls back to plain text.
The outbox watcher re-registers it whenever the gateway reconnects with a new client, and logs one warning naming the Hermes version if a connected gateway cannot take it.
A click is deferred at once, ephemerally or, for a Confirm click, as an in-place edit of its confirmation message, then runs `bin/fm-ext-decision.sh click`, which owns every check and notice and files the request.
The plugin then edits the post over Discord REST with mentions disabled: right after a sent click, and on a 30-second sweep once Firstmate records the answer.
The captain can still reply to a plain-text decision.
[The bot identity regression test](../../tests/fm-ext-bot-identity.test.sh) covers profile isolation, credential replacement and removal, per-profile adapter selection, and the matching-client requirement for buttons.
[The decision button regression test](../../tests/fm-ext-decision.test.sh) covers posting, authorisation, sent requests, confirmation, staleness, double clicks, fallbacks, and post edits after Firstmate records an answer, and drives the installed Hermes gateway's real discord.py routing when that Python is available.

## How it works

The plugin registers slash command `fm`, one slash command per user-invocable skill (see [Skill commands](#skill-commands)), and the `pre_gateway_dispatch` hook.
At registration it also records the systemd unit the gateway runs in, read from the gateway process's own cgroup, at `state/ext-gateway.json` in an opted-in Firstmate home, so `bin/fm-ext-gateway.sh` restarts that gateway without a hard-coded unit name.
It records the unit only when the gateway process is that unit's systemd main process (`MainPID`), and otherwise removes any earlier record and logs why, so a gateway run in the foreground inside another service never records that service; `bin/fm-ext-gateway.sh` also refuses a unit whose `ExecStart` is not a Hermes gateway.
Hermes 0.20.x dispatches plugin commands as `handler(user_args)` with no event, so the hook binds each inbound `/fm` or skill command MessageEvent destination task-locally before dispatch and the handler consumes it in the same task.
Concurrent identical `/fm` texts never share a destination: the binding is task-local, never a shared cache.
The same hook turns a dedicated-channel message or a reply to a Firstmate post into a request and returns Hermes's skip action for it, so the general agent never answers it as well.
It recognises Firstmate's posts by the Discord ids the outbox poster recorded, not by the bot's author id, because the general agent posts as the same bot.
Message and reply cases are covered by [the destination regression test](../../tests/fm-ext-plugin-dest.test.sh).
It writes Discord text to a temp file and execs `bin/fm-ext-intake.sh --text-file`.
For a request from a thread under the dedicated channel, `thread_context.py` also reads the thread's name, derives its project, and fetches the thread's recent messages over REST with the bot token, after the allowlist has admitted the request; the [thread context reference](../../docs/configuration.md#thread-context-name-project-history) owns the records.
For a message carrying attachments it passes the adapter's cached paths as `--attachment-manifest`.
It prefers `raw_message.content`, including an empty string, so the adapter's attachment-enriched text is not used when raw content is available.
If raw content is unavailable, it preserves `event.text` unchanged; it never cuts human text using attachment-content markers.
It never calls `dispatch_tool("terminal", ...)`.
The slash handler acknowledges without waiting for Firstmate to finish the work: it posts the reply that shows the command over REST with the bot token, and Hermes posts nothing more unless that post fails.
When the destination cannot be resolved the handler answers that the Discord destination is incomplete and names the running Hermes version (`unknown` if the version cannot be imported), never a silent drop.
The [local bridge configuration reference](../../docs/configuration.md#local-communication-officer-bridge-configext-bridge) owns request identity and reply destination fields.
Destination isolation, originating-thread and parent-channel routing, version diagnostics, and required hook registration are covered by [the destination regression test](../../tests/fm-ext-plugin-dest.test.sh).

An outbox watcher drains `state/ext-outbox/` through `bin/fm-ext-outbox.sh`.
Delivery, reconciliation, and topic-thread titles run on separate daemon threads, so delivery does not wait for a sweep or a title write.
They serialize local thread-record updates under one lock, with Discord reads and title writes outside that lock.
See the [thread title reconciler](../../docs/configuration.md#thread-title-reconciler) for title behavior.
A delivery logs one journal line with its queued, picked, and posted times, and a watcher step slower than five seconds logs its own line.
For the optional pinned waiting message and its separate delivery contract, see the [local bridge configuration reference](../../docs/configuration.md#local-communication-officer-bridge-configext-bridge).
The following posting-marker, chunk-progress, and receipt rules apply to ordinary request replies.
Unsent payloads retry after a gateway restart.
Oversized replies split with `FM_EXT_DISCORD_REPLY_MAX_CHARS` (default 1900) and post as ordered Discord messages in the same thread.
That split does not use `FMX_PAIRING_TOKEN` or the hosted relay.
The [local bridge configuration reference](../../docs/configuration.md#local-communication-officer-bridge-configext-bridge) owns posting markers, chunk progress, bounded recovery, receipt retirement, and retention.
The [outbound media reference](../../docs/configuration.md#outbound-media) owns multipart uploads, verification, retry and text fallback, nonce reconciliation, and media receipts.
When a reply corrects an earlier post, the reconciliation thread strikes the earlier one through after the reply is delivered; the [replaced posts reference](../../docs/configuration.md#replaced-posts) owns that edit.
The [media regression test](../../tests/fm-ext-media.test.sh) drives the real poster against a local multipart-parsing Discord stub.
`FM_EXT_OUTBOX_POLL_SECS` (default 2) sets how often the watcher drains the outbox.
Discord REST delivery uses the owning profile's bot token; see [Bot identity](#bot-identity) for which `.env` or process variable supplies it.
The [local bridge configuration reference](../../docs/configuration.md#local-communication-officer-bridge-configext-bridge) owns the poster's User-Agent requirement and real-sender regression coverage.
Firstmate core has no Discord library.

See [Local Communication Officer bridge](../../docs/configuration.md#local-communication-officer-bridge-configext-bridge).
