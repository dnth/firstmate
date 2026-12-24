---
name: harness-adapters
description: Agent-only reference for firstmate harness operations. Use before spawning or recovering a crewmate or secondmate, handling a trust dialog, sending a harness-specific skill invocation, interrupting or exiting an agent, resuming an exited agent, verifying a new harness adapter, or sending a captain-requested Cloud Devin /handoff to a live Devin CLI crew. Contains verified facts for claude, codex, opencode, pi, pi-signed, omp, grok, kimi, and the crew-only Hermes, Devin, and agy adapters.
user-invocable: false
metadata:
  internal: true
---

# harness-adapters

Use this reference before any harness-specific firstmate operation: spawn, recovery, trust-dialog handling, skill invocation, interrupt, exit, resume, or adapter verification.

Crewmates default to the same harness firstmate is running on unless `config/crew-harness` records an adapter name.
Optional dispatch profiles in `config/crew-dispatch.json` can override that static default for one crewmate or scout dispatch by selecting concrete harness, model, effort, and optional OMP Prewalk target axes at intake.
When a matched rule or default is a profile array, load `quota-array-dispatch` for the completion-aware candidate choice after this skill establishes harness and model/provider facts.
When the opt-in `bin/fm-dispatch-resolve.sh` is on, its `clear` answer already names the concrete axes; `docs/configuration.md` "Typed dispatch resolution" owns that contract.
The captain may override that file at session start or later; a per-task instruction such as "run this one on codex" overrides it for that dispatch only.
`default` means mirror firstmate's own harness.

Secondmates have their own harness knob, so a secondmate can run on a different adapter than crewmates.
`config/secondmate-harness` is the harness the primary uses to launch SECONDMATE agents, resolved through the fallback chain `config/secondmate-harness` -> `config/crew-harness` -> firstmate's own, minus the crew-only exception in Detection below.
An absent or `default` `config/secondmate-harness` therefore behaves exactly as the crew harness did before this knob existed (secondmates launched on the crew harness); setting it splits the two.
The [`secondmate-provisioning` skill](../secondmate-provisioning/SKILL.md) owns the complete inherited-local-material allowlist and propagation contract.
This skill owns only the harness-relevant consequence: a secondmate's own crewmates use the primary's inherited dispatch profiles and static harness value, while `config/secondmate-harness` is the primary's own setting and is never inherited - secondmates do not spawn secondmates.
Inheritance copies the literal `config/crew-harness` file, so for a secondmate's own crewmates to run on the primary's crewmate harness the captain must set `config/crew-harness` to a concrete adapter name, such as `codex`.
If `config/crew-harness` is unset or `default`, there is no concrete value to inherit, so the secondmate's own crewmates fall back to the secondmate's own/detected harness rather than the primary's effective crewmate harness.
Inheritance also copies the literal `config/crew-dispatch.json` file, so secondmates apply the same best-fit profile rules for their own crewmates.

Each adapter splits into mechanics and knowledge.
The per-task mechanics, including launch command, autonomy flag, and any enabled crewmate turn-end hook, live in `bin/fm-spawn.sh`.
The primary-session "no turn ends blind" guard contract and harness hook installation paths live in `docs/turnend-guard.md`.
The primary-session watcher wake protocols are rendered from `docs/supervision-protocols/` by `bin/fm-supervision-instructions.sh`.
The supervision knowledge lives here: busy state, exit command, interrupt, dialogs, resume behavior, skill invocation, and quirks.
Each adapter's `Busy state` row names only which semantic source that harness uses; `bin/fm-busy-lib.sh` owns the contract itself, including verdicts, source attribution, and the verification gates that keep an unverified harness at unknown.

Never dispatch a crewmate or secondmate on an unverified adapter.
If `config/crew-harness` or `config/secondmate-harness` names an unverified adapter, tell the captain under `AGENTS.md` section 9 that the requested worker runtime is not verified yet, use firstmate's own verified runtime for current work, and ask only whether to verify the requested runtime before future use.
Do not pause current work for that future-verification choice, and never launch an unverified adapter.
If the captain asks for a new harness, propose verifying it first: spawn a trivial supervised crewmate or scout using `fm-spawn`'s raw-launch-command escape hatch, confirm every fact empirically, then record the mechanics in `fm-spawn`, its semantic busy source and trust gate in `bin/fm-busy-lib.sh`, any needed `FM_COMPOSER_IDLE_RE` empty-composer override plus any novel bare agent prompt glyph in `bin/fm-composer-lib.sh`'s shared composer classifier (the one fleet-wide owner of the empty/dead-shell/pending decision, so a new harness's own idle composer is not misread as a dead shell), the tmux agent-process liveness classification in `bin/backends/tmux.sh` when the harness can launch a secondmate, and the verified knowledge here.
Secondmate launches accept verified adapter identities only and never accept raw launch commands.

## Detection

`bin/fm-harness.sh` prints firstmate's own harness, using verified env markers first and then process ancestry.
OMP primary detection and lock liveness follow the distinct launch-bound identity contract owned by [the tmux backend guide](../../../docs/tmux-backend.md#current-behavior-and-safety), and only a proven OMP identity may outrank inherited foreign markers.
That probe stops at the innermost harness ancestor, so an agent of another harness started from OMP's bash tool keeps its own identity instead of inheriting the OMP primary's.
Within the Pi family, only the exact launch-boundary marker `FM_PI_HARNESS=pi-signed` alongside `PI_CODING_AGENT=true` selects the signed identity; unmarked shared launcher ancestry remains `pi`.
`bin/fm-harness.sh crew` resolves the effective crewmate harness from `config/crew-harness` (absent or `default` -> own).
[Harness support in the configuration guide](../../../docs/configuration.md#harness-support) owns the crew-only limits and secondmate fallback.
`bin/fm-spawn.sh` uses `crew` mode for a crewmate/scout launch and `secondmate` mode for a `--secondmate` launch, re-resolving on every spawn so the split is durable across respawns; an explicit per-spawn harness arg overrides either.
On `unknown`, ask the captain instead of guessing.
A captain override always beats detection.
When verifying a new adapter, record its env marker and command name in `bin/fm-harness.sh`.

For stuck recovery, the target window's harness is recorded as `harness=` in `state/<id>.meta`.
Use that value for interrupt, exit, resume, and skill-invocation facts.

## Primary turn-end guard

The primary integrations for `claude`, `codex`, `opencode`, `pi`, `pi-signed`, `omp`, and `grok` have empirically validated hook paths for the "no turn ends blind" guard.
`claude` and `codex` block directly through Stop hooks that preserve exit status 2 and stderr from `bin/fm-turnend-guard.sh`.
`opencode`, `pi`, and `pi-signed` expose passive lifecycle callbacks and force one bounded follow-up when the shared predicate blocks.
OMP uses its native blocking `session_stop` event and returns one `{ continue: true, additionalContext }` result only when the shared predicate exits 2, with `stop_hook_active` bounding recursion.
Grok selects native blocking or its pre-native bounded resume fallback from the exact running Stop payload; [`docs/turnend-guard.md`](../../../docs/turnend-guard.md) owns that contract.
Kimi is outside the primary turn-end guard scope, while `docs/turnend-guard.md` owns its separate guarded global hook for crew wake signals.
The exact hook files, commands, scoping rules, and fail-open tradeoffs are owned by `docs/turnend-guard.md`.
`docs/verification/supervision.md` "Turn-end guard" owns active validation evidence.
When changing any primary turn-end hook, validate the real harness behavior in a scratch project or throwaway home before trusting it, then update that doc and the relevant concise fact below.

## Primary pre-arm (PreToolUse) seatbelt

The primary integrations for `claude`, `codex`, `opencode`, `pi`, `pi-signed`, `omp`, and `grok` also have wired PreToolUse-equivalent hooks that deny a watcher-arm anti-pattern (shell `&`, truncating pipe, bundling, broad `pkill -f fm-watch`) before it runs.
`claude` and `codex` block directly through PreToolUse hooks; `grok` blocks the same way but requires every `$VAR` reference in its hook `command` string to carry an inline `:-default` or it fails to launch the hook entirely.
`opencode`, `pi`, `pi-signed`, and `omp` block by throwing from `tool.execute.before` or returning `{ block: true }` from `tool_call`.
The exact hook files, commands, output-shaping quirks (Claude Code only honors the deny when stdout is empty), and validation transcripts are owned by `docs/arm-pretool-check.md`.
When changing any watcher-arm PreToolUse hook, validate the real harness behavior in a scratch project before trusting it, then update that doc.
## Primary delegation-shape guard

Claude exposes built-in delegation, scheduling, and worktree tools that a primary session can use to create work with no `state/<id>.meta`, which makes the whole guard stack inert because every guard counts that metadata.
The shipped mechanism is `bin/fm-subagent-pretool-check.sh`, a primary-home PreToolUse guard that denies a delegation-SHAPED tool name.
Claude primaries should also use an untracked per-home local `permissions.deny` list as hardening for known Claude delegation tools, because it removes them from the model's schema so they are never offered.
That deny list must not ship in tracked `.claude/settings.json` because it is Claude-only rather than harness-agnostic, and because tracked project settings propagate into linked worktrees where they disarm legitimate crewmates.
`docs/subagent-guard.md` owns the full contract, the local deny-list recommendation, the `FM_ALLOW_SUBAGENT=1` escape hatch, and the per-harness applicability review.

Two verified facts worth pinning here.
The subagent tool presents to the model as `Agent`, and on Claude Code 2.1.217 both `Agent` and `Task` work as `permissions.deny` keys, verified by an A/B with a nonsense-name control.
`permissions.allow` is a pre-approval list rather than an availability list, so there is no fail-closed positive allowlist.

## Primary session-start nudge

AGENTS.md section 3 and the `session-start-recovery` skill remain the behavioral owners for session start, while tracked native adapters invoke `bin/fm-sessionstart-nudge.sh` as an idempotent enforcement layer.
The wrapper prints one canonically typed `session-start` instruction to run `bin/fm-session-start.sh`; it never runs the digest, wake drain, bootstrap sweeps, lock, or supervision arm itself.
Full mechanics, scoping, and fail-open behavior live in `docs/sessionstart-nudge.md`.
`docs/verification/supervision.md` "Native session-start delivery" owns active dated commands, payloads, and evidence.

- `claude`: verified native `SessionStart` stdout injection; `.claude/settings.json` matches `startup`, `resume`, and `clear`, but not `compact`.
- `codex`: verified on 0.144.4; `.codex/hooks.json` receives `source=startup`, and wrapper stdout reaches model context.
- `opencode`: verified on 1.17.18; `session.created` plus `client.session.promptAsync` starts the nudge turn in the TUI, while `opencode run` remains fail-open headless.
- `pi` and `pi-signed`: verified native `session_start`; the existing primary extension handles `startup`, `new`, and `resume` and uses `pi.sendMessage` to inject context without racing a positional launch prompt.
- `omp`: verified native `session_start` and `session_switch`; the tracked `.omp/extensions/fm-primary-omp.ts` adapter injects startup context exactly once for startup, new, and resume, with explicit `-e` loading as the discovery fallback.
- `grok`: the 0.2.103 project `SessionStart` event fires with `source=new`, but stdout does not reach model context; the tracked project hook remains fail-open, and a global token-guarded fallback requires a captain decision.

## Primary watcher supervision

At session start, `bin/fm-session-start.sh` prints exactly one watcher supervision block for the detected primary harness.
Do not substitute another harness's wait shape when resuming supervision.
Claude's Stop `asyncRewake` hook (`bin/fm-claude-stop-autoarm.sh`) owns tokenless re-arm around `bin/fm-watch-arm.sh`, and Grok uses tracked background-notify cycles around `bin/fm-watch-arm.sh`.
Codex uses bounded foreground checkpoints through `bin/fm-watch-checkpoint.sh` because Codex cannot reason while a foreground tool call is running.
OpenCode uses `.opencode/plugins/fm-primary-watch-arm.js`, which coordinates with the turn-end guard plugin and wakes the TUI with `client.session.promptAsync`.
Pi and pi-signed use the tracked `.pi/extensions/fm-primary-turnend-guard.ts` plus the tracked `.pi/extensions/fm-primary-pi-watch.ts`, both project-local extensions the Pi engine auto-discovers once trusted.
OMP uses the distinct tracked `.omp/extensions/fm-primary-omp.ts` adapter, whose `fm_watch_arm_omp` tool and session transitions share the harness-neutral watcher core without using Pi lifecycle events.
When changing any primary watcher adapter, update `docs/supervision-protocols/`, `docs/turnend-guard.md` if a shared idle or turn-end hook changed, and the relevant concise fact below.

## Launch profile axes

`bin/fm-spawn.sh` accepts concrete `--harness`, `--model`, and `--effort` values chosen by firstmate at intake, plus `--prewalk-into` when an OMP profile explicitly carries `prewalk_into`.
Pass that OMP target unchanged; [`docs/configuration.md`](../../../docs/configuration.md#crew-dispatch-profiles-configcrew-dispatchjson) owns the schema and fallback semantics.
Do not make the shell scripts parse or match natural-language dispatch rules.

Effort precedence is an explicit per-task captain instruction first, then any applicable standing dispatch profile or secondmate pin, then the generic fallback below.
Never replace an effort value supplied by either higher-precedence source.
Use the fallback only when neither the captain nor applicable standing configuration specifies effort.
Use `low` for well-understood work with an explicit bounded path and `xhigh` for ambiguous investigation or design.
Choose intermediate levels proportionally as complexity, uncertainty, blast radius, or open-ended reasoning increases.
When a verified adapter lacks `xhigh`, cap the choice at its highest supported non-`max` level rather than omitting the intended effort silently.
Never select `max` from this fallback; use it only when the captain has explicitly expressed that per-task or standing preference.

The supported launch-profile flags below are verified locally; each row records its evidence.

| Harness | Model flag | Effort flag | Notes |
|---|---|---|---|
| claude | `--model <model>` | `--effort <low\|medium\|high\|xhigh\|max>` | Verified on Claude Code 2.1.196. |
| codex | `--model <model>` | `-c 'model_reasoning_effort="<low\|medium\|high\|xhigh>"'` | Verified on codex-cli 0.142.1. The installed binary schema contains `model_reasoning_effort`, the active config uses it, and the bundled model catalog advertises only low/medium/high/xhigh. `max` is omitted. |
| grok | `--model <model>` | `--reasoning-effort <low\|medium\|high>` | Verified on grok 0.2.99 (2026-07-13). `--effort` is an alias, but firstmate's profile axis is reasoning effort. As of 0.2.99 the ceiling is `high`; both `xhigh` and `max` are rejected with `use one of: high, medium, low`, so firstmate omits them. |
| pi / pi-signed | `--model <model>` | `--thinking <low\|medium\|high\|xhigh\|max>` | Verified 2026-07-27 on Pi and pi-signed 0.82.0. Both expose the same accepted thinking levels and completed the same model-qualified max-thinking smoke. |
| omp | `--model <model>` | `--thinking <low\|medium\|high\|xhigh\|max>` | Native `--prewalk --prewalk-into=<model-spec>` and an effort-qualified target parse were verified 2026-08-11 on OMP 17.2.11, extending the 2026-07-30 exact-worker evidence for all thinking levels on OMP 17.1.8; `docs/verification/runtime-backends.md` records the commands and bounded output. |
| opencode | `--model <provider/model>` | none for firstmate's interactive launch | Verified on opencode 1.17.6. `opencode run` has `--variant`, but firstmate launches the interactive `opencode --prompt` path, which has no verified effort flag. |
| kimi | `--model <model>` | none | Verified 2026-07-25 on Kimi Code CLI 0.29.1. |
| hermes | `--model <provider>/<model-id>` becomes `--provider <provider> --model <model-id>`; a bare id uses `openai-codex` | session-scoped `/reasoning <low\|medium\|high\|xhigh\|max>` only | Verified 2026-12-11 on Hermes Agent v0.23.1, which refuses `--reasoning` on the TUI launch. Hermes additionally accepts none/minimal/ultra, but those are outside Firstmate's shared effort vocabulary. |
| agy | `--model <id>` | `--effort <low\|medium\|high\|xhigh\|max>` | Check the current catalog and [agy profile rules](../../../docs/configuration.md#crew-dispatch-profiles-configcrew-dispatchjson). |

The concrete `harness` field owns adapter identity independently of the model provider: `harness=pi` with `model=xai/grok-*` is Pi using xAI, not `harness=grok`, and does not require Grok CLI login; `harness=grok` remains the standalone Grok Build CLI adapter.
Ordinary dispatch does not resolve that split in shell: establish which credential store a tuple reads from the discovery surfaces below plus `quota-axi auth --json`'s per-provider sources, and show that reasoning rather than inferring it from a harness, model, or source name.
The automatic secondmate fallback is the bounded exception owned by `secondmate-provisioning`; its deterministic resolver covers only known standalone and Pi credential surfaces and preserves every unknown surface as uncertainty.

### Model support discovery

Treat model and provider knowledge as current source-of-truth discovery, not as a permanent namespace or provider mapping.
Use the discovery surface in the current authenticated environment because supported and available models can change by version, account, and configuration.

| Harness | Authoritative discovery surface |
|---|---|
| claude | Open the current interactive session's `/model` picker; `claude --help` documents the accepted alias or full-model-name input shape. |
| codex | Open the current interactive session's `/model` picker. |
| opencode | Run `opencode models [provider]`, which lists available provider/model identifiers. |
| pi / pi-signed | Run the selected executable as `<executable> --list-models [search]`; Pi's installed `docs/models.md` owns how built-in, extension-registered, and custom provider/model entries reach that list. |
| omp | Run `omp models` or `omp models <provider>`; the selected OMP installation and authenticated account own current model availability. |
| grok | Run `grok models`, which lists the models available to the current Grok installation and account. |
| kimi | Run `kimi provider list --json`, which lists the current provider and model configuration. |
| hermes | Run `hermes config get model` and `hermes status`; the former reports the active model/provider slugs and the latter confirms current authentication. |
| agy | Run `agy models`, a remote fetch that lists `<id>\t<label>` for the signed-in account; it prints nothing secret. |

For an unfamiliar harness or model namespace, establish support and provider identity from that harness's authoritative CLI help, model listing, or current documentation rather than guessing from a name or prefix.
A listing that reaches the account and does not contain the model is concrete evidence the model is unsupported: block that candidate and quote the result.
A discovery surface you could not reach establishes nothing; report that as uncertainty rather than turning it into a supported or unsupported verdict.

When a requested effort value is outside the harness-specific accepted set, `fm-spawn` records the requested `effort=` in meta but emits no effort flag for that harness.
This preserves launch success instead of passing a known-bad value.

## no-mistakes skill invocation

Send the validation skill using the target harness's skill invocation form.
Natural language is acceptable if uncertain.

- claude: `/<skill>`, for example `/no-mistakes`.
- codex: `$<skill>`, for example `$no-mistakes`; `/<skill>` is claude-only and codex rejects it as "Unrecognized command".
- opencode: no separate verified skill invocation beyond normal slash-command behavior; use natural language if the exact skill command is uncertain.
- pi and pi-signed: no separate verified skill invocation beyond normal command behavior; use natural language if the exact skill command is uncertain.
- omp: `/skill:<name>`, for example `/skill:no-mistakes`; the tmux submission adapter verifies autocomplete closure through the structural OMP composer and a real turn transition.
- grok: `/<skill>`, for example `/no-mistakes` (same form as claude). Verified end to end: grok discovers the user-level `no-mistakes` skill, `/no-mistakes` invokes it, and grok drives a real `no-mistakes axi run`. Like codex's `$`/`/` popups, typing `/<skill>` opens grok's slash-autocomplete, so a too-fast Enter selects the popup entry instead of sending, and for an argument-taking command (like `/no-mistakes`'s optional task-first argument) that first Enter only expands the popup selection into an argument-hint placeholder rather than submitting - a genuine second Enter is required (see the grok section below for the 2026-07-03 incident and fix). `fm_tmux_submit_core`'s retried Enter (used by `fm-send` on the tmux backend) handles this through the structural composer reader; the herdr backend needed a dedicated fix (`fm_backend_herdr_composer_state`, docs/herdr-backend.md) because its prior delta-based verification false-positived on that same popup-close content change.
- kimi: `/<skill>`, for example `/no-mistakes`.
- hermes: `/<skill>`, for example `/no-mistakes`; `fm-send` preserves the native TUI skill command when the active profile exposes it, otherwise it sends a validated absolute `SKILL.md` instruction from Firstmate's installed skill roots.
- agy: `/<skill>`, for example `/no-mistakes`; agy discovers user skills under `~/.agents/skills`, its slash popup selects the command, and one typed-plane `fm-send` Enter submits it on Herdr.

## Submission acknowledgement hazards

A send or key action reporting success is not proof that the intended action happened.
OpenCode can accept and queue an Enter while leaving text visible, Grok can consume Enter in its slash popup without submitting, and Kimi can silently drop a message sent before readiness even though the send returns success.
The shared symptom is a healthy-looking pane with no work in progress, so each adapter must verify the observable postcondition that is specific to its TUI.

## claude (VERIFIED; busy-state hooks live-verified 2026-07-28 on Claude Code 2.1.220)

| Fact | Value |
|---|---|
| Busy state | Owned lifecycle hooks: `UserPromptSubmit` opens a turn, `Stop`, `StopFailure`, and `SessionEnd` close it. Claude fires no hook for a manual interrupt, so a firstmate-initiated interrupt must record the clear itself. |
| Exit command | `/exit` |
| Interrupt | single Escape |
| Skill invocation | `/<skill>` (e.g. `/no-mistakes`) |

First launch in a fresh worktree, or first ever on a machine, may show a trust or bypass-permissions confirmation.
After every spawn, peek the pane within about 20 seconds.
If such a dialog is showing, accept it from an active firstmate session using `FM_HOME=<this-firstmate-home> bin/fm-send.sh <window> --key Enter`, or the choice the dialog requires, unless `FM_HOME` is already set to the active firstmate home; verify the brief started processing.

Claude renders a predicted-next-prompt suggestion as dim/faint text inside an otherwise-empty composer after a turn completes.
A plain `tmux capture-pane` cannot tell that ghost text apart from typed text.
Firstmate launches every claude crewmate and secondmate with `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false`, scoped to firstmate-launched agents through `bin/fm-spawn.sh`, so it never touches the captain's global config.
The CLI's `--prompt-suggestions` flag is print/SDK-mode only and does not suppress the interactive composer ghost text, verified empirically on v2.1.186.
As defense in depth for any pane that flag cannot reach, including the captain's own firstmate composer that away-mode reads, the shared `fm_composer_strip_ghost` extractor in `bin/fm-composer-lib.sh` removes dim/faint SGR 2 ghost runs before pending-input classification on both ANSI-capable readers (tmux and herdr).
Its broader dark-TRUECOLOR placeholder handling and dark-theme tradeoff are documented in `docs/herdr-backend.md` "Composer and injection safety", with active captures in `docs/verification/runtime-backends.md`.
That styled capture is internal to the boolean detector only.
`fm-peek` and every other human or LLM-facing capture path stays plain `tmux capture-pane` with no escape codes.

**Primary-session guard fact (verified 2026-07-04, Claude Code 2.1.201; preserved 2026-07-08, Claude Code 2.1.204; Stop-owned auto-arm revalidated 2026-07-24, Claude Code 2.1.219).**
This is separate from the per-task crewmate turn-end hook above (that one publishes through the per-generation signal contract owned by [`docs/configuration.md`](../../../docs/configuration.md) "Harness support").
The firstmate PRIMARY's own `.claude/settings.json` registers two Stop hooks: `bin/fm-turnend-guard.sh --claude` and the Stop-owned auto-arm `bin/fm-claude-stop-autoarm.sh` (`asyncRewake: true`, `timeout: 28800`), and exiting the guard with status 2 plus stderr reliably forces the model to continue.
Claude Code's stdin payload to a Stop hook carries a `stop_hook_active` boolean that is `true` when the current stop attempt follows ANY stop-hook-driven continuation, including `asyncRewake` rewakes; the primary guard therefore ignores it in `--claude` mode and uses the cooperative claim/epoch check plus a bounded re-block budget instead, while the codex-mode default still treats it as a one-block loop guard.
A project-level `.claude/settings.json` only takes effect when Claude Code's project root is that exact directory - it does not walk up from a subdirectory looking for one, so firstmate launches the primary from the repo root.
After those settings are loaded, hook command resolution is still cwd-sensitive because Claude Code runs commands through `/bin/sh` against the session's current cwd; keep the tracked commands anchored through `"$CLAUDE_PROJECT_DIR"/bin/...` and see `docs/turnend-guard.md` for the verified Stop-hook details.
Claude Code's primary watcher protocol is Stop-owned: the auto-arm hook fires on every Stop and foregrounds `bin/fm-watch-arm.sh` when the home is eligible and still needs supervision, and its exit-2 `asyncRewake` rewake is the wake; the model drains and handles wakes but never runs a routine re-arm command.

## codex (VERIFIED 2026-06-11, codex-cli 0.139.0)

| Fact | Value |
|---|---|
| Busy state | Unknown until a semantic source is live-verified: the app-server turn lifecycle is unreachable for a pane worker, and project lifecycle hooks did not fire for a firstmate-launched worker. |
| Exit command | `/quit` (slash popup needs about 1 second between text and Enter; `fm-send` handles it) |
| Interrupt | single Escape |
| Skill invocation | `$<skill>` (e.g. `$no-mistakes`); `/<skill>` is claude-only and codex rejects it as "Unrecognized command" |

A `$<skill>` invocation opens a `$`-autocomplete (skill) popup, the same hazard as the `/` slash popup: submitting too fast lets the popup swallow the Enter, so the invocation never lands.
`fm-send` handles it the same way it handles `/` - it gives the popup a longer settle (1.2s) between typing and the first Enter, with the target backend's submit retry as the safety net - but the `$` settle is scoped to `harness=codex`, read from target metadata for task selectors or explicit endpoints that match a recorded task.
That scope matters because, unlike `/`, a leading `$` commonly starts ordinary text (`$5/month`, `$HOME`); only a Codex target treats `$...` as a typed skill invocation, while ordinary local `$...` text for every other harness follows the durable inbox plane.
An unmatched explicit `session:window` target has no metadata, so its harness is unknown and treated as non-Codex (the safe fast-path default); an explicit endpoint that matches task metadata stays on the typed plane but retains that recorded harness context.
This is why the validation trigger (`$no-mistakes`) to a codex crew now lands on the first Enter instead of biting the popup.

Directory trust dialog on first run per repo root: "Do you trust the contents of this directory?"
Accept with Enter.
The decision persists for the repo, so later worktrees of the same project skip it.

Resume after exit with `codex resume <session-id>`.
The session id is printed on quit.

**Primary-session guard fact (verified 2026-07-08, codex-cli 0.142.1).**
The firstmate PRIMARY's own `.codex/hooks.json` registers a Stop hook that pipes Codex's Stop payload to `bin/fm-turnend-guard.sh`.
Codex Stop hooks block on exit 2 and expose `stop_hook_active` for the same one-block loop safety Claude uses.
Codex's Stop payload includes `cwd`, but the tracked primary hook does not use it to choose the guard executable.
Verified on 2026-07-08: Codex runs the Stop hook command with process PWD set to the hook-loaded project root, and no `CODEX_PROJECT_DIR`, `CODEX_WORKSPACE_ROOT`, or `CODEX_CWD` root variable is set.
The tracked hook anchors to `pwd -P`, verifies that root is firstmate-shaped and hook-bearing, and then invokes `bin/fm-turnend-guard.sh` with the original payload.
Codex's primary watcher protocol is `bin/fm-watch-checkpoint.sh --seconds "${FM_CODEX_WATCH_CHECKPOINT:-180}"`, not `bin/fm-watch-arm.sh`.
The checkpoint is deliberately foreground and bounded so Codex regains control regularly to process user messages and queued wakes.

## opencode (VERIFIED 2026-06-11, v1.15.7-1.17.6; 1.18.4 busy-queue re-verified 2026-07-20)

| Fact | Value |
|---|---|
| Busy state | The Firstmate-owned plugin's semantic `session.status`: `busy` and `retry` are active, `idle` is inactive, latched to the worker's own session. |
| Exit command | `/exit` |
| Interrupt | double Escape; known flaky while a long shell command runs, so a wedged pane may need `/exit` and relaunch |

No trust dialog.
Opencode can auto-upgrade itself in the background and the running TUI can exit mid-task, observed live from 1.15.7 to 1.17.3.
If a pane shows the exit banner, relaunch with `--continue` to resume the session.
`--prompt` does not auto-submit alongside `--continue`, so send the next instruction via `fm-send` once the TUI is up.

**Busy-queued Enter (opencode 1.18.4 and OMP).**
While opencode is mid-turn, the composer accepts Enter as a "send when the turn
ends" keystroke but does not clear the typed text from the composer until the
turn actually finishes.
Without a conversion, every typed-plane `fm-send` to a busy opencode pane exits non-zero on a false "Enter swallowed", and every daemon escalation that lands while the primary is mid-turn is treated as wedged.
Tmux delegates this OpenCode exception to `fm_composer_queued_enter_verdict` in `bin/fm-composer-lib.sh`; herdr uses that policy only for its separate OMP path.
The backend-specific signals and OMP's internal `queued-unconfirmed` result are documented in `docs/tmux-backend.md` and `docs/herdr-backend.md`; `fm-send.sh` maps that unproven typed-plane verdict to `delivered-no-turn` rather than public success.
Regression coverage is `tests/fm-tmux-submit-busy.test.sh`, `tests/fm-composer-lib.test.sh`, and `tests/fm-backend-herdr.test.sh`.

**Primary-session guard fact (verified 2026-07-08, OpenCode 1.17.6).**
The firstmate PRIMARY's own `.opencode/plugins/fm-primary-turnend-guard.js` listens for `session.idle`.
Throwing from `session.idle` does not block `opencode run`, so the primary adapter treats the event as passive and uses `client.session.promptAsync` to force one follow-up turn when `bin/fm-turnend-guard.sh` returns 2.
The companion `.opencode/plugins/fm-primary-watch-arm.js` owns normal TUI watcher wake supervision and coordinates with the guard plugin before the guard tries a blind-turn follow-up.
The follow-up was verified in the interactive TUI; `opencode run` can exit before displaying a queued follow-up, so the adapter is fail-open in headless mode.

## pi and pi-signed (VERIFIED 2026-07-27)

| Fact | Value |
|---|---|
| Busy state | The Firstmate-owned extension's `agent_start` (busy) and `agent_settled` confirmed by `ctx.isIdle()` (idle), which covers retries, compaction, tool loops, and queued continuations. |
| Exit command | `/quit` |
| Interrupt | single Escape |

Pi has no permission system, so crewmates are always autonomous.
`pi-signed` is the signed wrapper identity verified on version 0.82.0 and exposes the same CLI and TUI behavior as Pi.
Firstmate launches the selected executable name from `PATH`, records `pi-signed` without normalization, and refuses rather than falling back to `pi` when that wrapper is unavailable.
The observed signed process tree is an exact `pi-signed` wrapper parent with the Pi application as its child, while tmux reports the foreground command as the exact `pi-launcher` name for both selected executables.
The installed plain `pi` command also execs that signed launcher, so `FM_PI_HARNESS=pi-signed` is the authoritative selection marker and shared unmarked ancestry remains `pi`.
Firstmate sets `FM_PI_HARNESS` explicitly for both worker launch identities, and a signed primary uses the README launch command to establish the same boundary.
Keep the brief as one positional argument.
Multiple positional args become separate queued messages; `fm-spawn`'s template already does this correctly.

Project trust dialog can appear on the first pi run in any not-yet-trusted directory, observed even on clean worktrees.
Accept with Enter.
The decision persists per path in `~/.pi/agent/trust.json`, so later spawns in the same worktree slot skip it.

`fm-spawn` keeps the turn-end extension in `state/`, outside the worktree, because project-local extension files make the trust gate strictly worse and pollute the project.
The extension must listen for pi's `turn_end` event, not `agent_end`, so the watcher wakes after each completed turn instead of only when the whole agent run exits.
Pi sets `PI_CODING_AGENT=true` for its children; this is its harness-detection env marker.

**Primary-session guard fact (verified 2026-07-09, Pi 0.80.5).**
The firstmate PRIMARY's own `.pi/extensions/fm-primary-turnend-guard.ts` listens for logical-run `agent_settled`, not per-tool-loop `turn_end`, and uses `pi.sendUserMessage(..., { deliverAs: "followUp" })` to force one guarded follow-up when `bin/fm-turnend-guard.sh` returns 2.
Without `deliverAs: "followUp"`, Pi rejects the send while the agent is still processing.
Pi's primary watcher protocol also requires the tracked `.pi/extensions/fm-primary-pi-watch.ts` extension, same trust-once discovery as the turn-end guard.
The model arms through `fm_watch_arm_pi`, never a foreground bash arm; the watcher tool result and clean-exit fallback are owned by `docs/supervision-protocols/pi.md`.
`bin/fm-session-start.sh` reports when the live Pi-family session has not loaded both the turn-end guard and watcher extensions, and points at the selected executable after project trust as the fix, with `-e` as a trust-free fallback.
When a secondmate is launched on Pi or pi-signed, `fm-spawn.sh --secondmate` launches the selected executable with both `-e .pi/extensions/fm-primary-turnend-guard.ts` and `-e .pi/extensions/fm-primary-pi-watch.ts`, both already present in the secondmate home's git worktree.

## omp (VERIFIED 2026-07-31, OMP 17.1.8)

| Fact | Value |
|---|---|
| Busy-pane signature | `Working… ⟦esc⟧` with a rotating braille prefix. |
| Busy state | `omp-ext` from the generated per-task extension; [the busy-state contract](../../../bin/fm-busy-lib.sh) owns lifecycle semantics and [runtime verification](../../../docs/verification/runtime-backends.md#omp-semantic-busy-state) records the live guard and relaunch requirement. |
| Exit command | `/exit` |
| Interrupt | Single Escape stops the active turn without exiting the session. |
| Skill invocation | `/skill:<name>`, for example `/skill:no-mistakes`. |
| Autonomy | `--auto-approve` |
| Resume | Use the exact selected OMP binary with `--session-dir /tmp/fm-<id>/omp-sessions --resume <session-file> --auto-approve -e state/<id>.omp-ext.ts`. |
| Model switch | See the [`fm-control.sh` header](../../../bin/fm-control.sh) for the live OMP `switch-model` verb. |

OMP is an exact harness identity and is never normalized to Pi.
`bin/fm-omp-capabilities.sh` owns exact executable resolution and the selected OMP executable's launch and recovery capability checks that run before `fm-spawn` creates an endpoint.
A failed OMP preflight never launches another executable as a fallback.
Workers and scouts receive one typed `launch-brief` positional argument and an external per-task extension under `state/`.
The extension reports `session_start` readiness, acknowledges the initial instruction through `turn_start`, and publishes turn-end through the per-generation signal contract on every `turn_end`.
Firstmate waits for the first `turn_start` acknowledgement before reporting a successful spawn.
OMP workers keep their sessions under the task temp root so recovery can resume the exact conversation and ordinary cleanup can remove the session files with the rest of the task temp.

**Native orchestration opt-in.** OMP activates its built-in multi-agent orchestration mode when the exact lowercase keyword `orchestrate` appears in the initial user message; `magicKeywords.enabled` and `magicKeywords.orchestrate` (both default true) then append a hidden `orchestrate-notice` system instruction that directs the worker to decompose, dispatch `task` subagents, integrate, and verify.
The matcher is a Unicode word-boundary scan of the message that starts the turn, case-sensitive, with fenced code, inline code spans, comments, and balanced tags masked out: `orchestrate`, `orchestrate,` and `path:orchestrate` fire; `Orchestrate`, `orchestration`, `orchestrate.ts`, `path/orchestrate`, `foo::orchestrate`, `orchestrate()`, and backtick-quoted forms do not.
The OMP launch message is an encoded instruction to read the original brief at its absolute path (`fm-operational-input.sh encode launch-brief` emits `⁣FIRSTMATE_OP: v1 launch-brief: <body>` as the positional argument). File reads mid-session are tool results and are never scanned for keywords.
`bin/fm-brief.sh --orchestrate` records the opt-in for an ordinary ship task as a generated YAML front-matter marker (`---\norchestration: enabled\n---`) at the very top of the brief. `bin/fm-spawn.sh` reads only that front-matter, so task prose, acceptance criteria, quoted examples, or code blocks that happen to contain the same line cannot spoof the opt-in.
For an opted-in OMP launch, `bin/fm-spawn.sh` passes a single message: the standalone `orchestrate` keyword followed by an instruction to read the original brief at its absolute path before doing any work. For an ordinary (non-opted) OMP launch it passes only the instruction to read the original brief. The full original task text is read from the brief file in a tool result, which is never scanned for keywords.
Marked briefs refuse raw launch commands before endpoint creation, so the verified OMP launch template cannot be bypassed and silently lose the opt-in keyword.
Any other harness or task kind is refused before launch.
Nested `task` subagents stay inside the task worktree as implementation helpers owned by the crewmate; they do not become independent Firstmate workers and do not gain merge or production authority, so Firstmate's registered-crewmate supervision, production/merge authority, receipt contract, and No-Mistakes branch custody are unchanged.
The full worker decision policy for when orchestration is appropriate, including its explicit exclusions and overhead gate, is rendered in the generated brief's `# Orchestration` section by `bin/fm-brief.sh`; follow that section as the policy owner.
The OMP keyword mechanics remain unchanged: ordinary and sequential tasks launch unchanged, `orchestrate` and `workflowz` are never combined, and the keyword is never added by default.
The activation boundary was verified on OMP 18.1.14 (2026-09-10); `docs/verification/runtime-backends.md` owns the live commands and bounded output.

[The tmux backend guide](../../../docs/tmux-backend.md#current-behavior-and-safety) owns OMP's launch identity, supported canonical paths, composer geometry, submission, and recovery behavior.
[The Herdr backend guide](../../../docs/herdr-backend.md#composer-and-injection-safety) owns OMP's native identity, composer, busy steering, normal exit, and blocked-injection behavior on Herdr.
OMP is verified only on tmux and Herdr; the backend applicability rationale and inspection evidence live in [runtime-backends verification](../../../docs/verification/runtime-backends.md#omp-applicability-outside-tmux-and-herdr).
An ordinary OMP steer reaches the worker through its task-bound native receive adapter alone and never the composer; `bin/fm-send.sh` owns the three bounded outcomes it reports, and its two nonzero ones are durable and must not be resent.
Before killing and respawning a live OMP agent for a wedged PROVIDER STREAM, follow the `/fresh` step in [stuck-crewmate recovery](../stuck-crewmate-recovery/SKILL.md#live-endpoint-escalation); that recovery procedure owns its composer-submit precondition, retained state, active-stream rejection, and herdr composer-submit-freeze exception.

**Primary-session integration fact (verified 2026-07-31, OMP 17.1.8).**
Plain OMP started from the Firstmate root discovers `.omp/extensions/fm-primary-omp.ts` natively, including in a fresh checkout before canonical `state/` exists; `omp -e .omp/extensions/fm-primary-omp.ts` remains the explicit recovery fallback.
The adapter publishes the OMP marker shape owned by [configuration](../../../docs/configuration.md#harness-support), delivers the session-start instruction on native `session_start` and `session_switch` events, and owns watcher generations through `fm_watch_arm_omp` plus `/new` and `/resume` continuity.
The adapter stays inert inside an fm-spawn task worker's launch environment (`FM_TASK_ID`, stamped on every non-secondmate launch), so a project-extension-loaded copy in a worker's worktree never activates primary integration even when the worktree still carries a retired secondmate's `.fm-secondmate-home` marker.
It routes watcher wakes through OMP's `sendMessage` as a hidden custom next-turn message with `triggerTurn`, which starts a handling turn from idle and, when the current turn is still unwinding, schedules the continuation that consumes every wake queued during it; [watcher continuity](../../../docs/watcher-continuity.md#actionable-wake-ordering) owns the durable-row acknowledgement and session-event re-notification contract.
It runs the shared turn-end predicate through native `session_stop`, and applies the shared watcher-arm, persistent-directory, and delegation-shaped tool safety checks before tool execution.
`bin/fm-session-start.sh` rejects a missing, stale, foreign-PID, or version-mismatched loaded marker and prints both native-discovery and explicit `-e` recovery commands.
The authoritative operating procedure is `docs/supervision-protocols/omp.md`.

**Supervision-branch bash compatibility.**
The OMP 18.3.x bash environment change and the branch's `operations.exec` actor-environment wiring are owned by the [OMP supervision-branch guide](../../../docs/omp-supervision-branch.md#components-and-their-owners).

**Persistent-secondmate fact (verified 2026-07-30, OMP 17.1.8, tmux).**
`config/secondmate-harness` accepts exact `omp` identity plus optional model and thinking-level pins, and `fm-spawn.sh --secondmate` preserves all three values without changing the primary's crew-harness selection.
The launch runs in the isolated Firstmate home, explicitly passes that home's tracked `.omp/extensions/fm-primary-omp.ts`, stores sessions under `state/omp-sessions`, and binds `state/.omp-session` to the exact direct-child JSONL conversation selected for resume.
OMP 17.1.8 path-resolves and deduplicates native and explicitly configured extension paths before loading them, so passing the exact natively discoverable tracked adapter with `-e` guarantees loading without duplicate registration.
A successful launch requires the adapter hash and OMP PID marker, the same live PID in the isolated home's session lock, an alive backend endpoint, and the exact durable-session pointer.
Recovery refuses live, ambiguous, unreadable, malformed-pointer, and unbound-session states; only authoritative missing or proven dead-then-missing state may relaunch, and resume always uses the manifest-bound session rather than filename ordering.
A post-metadata acknowledgement failure may stop only the proven-owned endpoint and preserves the persistent home, metadata, and sessions.
Real isolated tmux verification covers idle health, inherited crew configuration, model and thinking pins, correlated marked replies, clean exit, exact resume with conversational context, restored primary integration, and live duplicate refusal in `tests/fm-omp-secondmate-live-e2e.test.sh`.

## grok (VERIFIED 2026-06-29, grok 0.2.73; slash-submit re-verified 2026-07-03 on 0.2.82; reasoning-effort ceiling re-verified 2026-07-13 on grok 0.2.99; exit paths re-verified 2026-07-19 on grok 0.2.103)

Grok Build TUI (`grok`), a Claude-Code-compatible CLI from xAI.
Launch with a positional prompt: `grok --always-approve "$(cat <brief>)"`.
For Grok's supported reasoning-effort values and omission behavior, see the [launch-profile-axes table](#launch-profile-axes).

| Fact | Value |
|---|---|
| Busy state | The one remaining rendered-tail fallback, isolated to Grok until its structured lifecycle is live-verified: `Ctrl+c:cancel`, the mid-turn cancel hint shown in grok's keybind bar iff a turn is running. The idle bar shows only `Shift+Tab:mode │ Ctrl+.:shortcuts`. ASCII is matched rather than the braille spinner to avoid locale fragility. |
| Exit command | `/exit` typed into the composer exits the TUI cleanly and prints `Resume this session with: grok --resume <session-id>`; `Ctrl+Q` double-press within 1000ms remains a fallback; `Ctrl+D` is the quit key in VS Code family terminals; `Ctrl+C` is the interrupt, not the exit. |
| Interrupt | single `Ctrl+C` (cancels the current turn; the footer shows `Ctrl+c:cancel` mid-turn). `Esc` only moves focus to the scrollback, it does NOT interrupt. |
| Skill invocation | `/<skill>` (e.g. `/no-mistakes`), same as claude. Opens a slash-autocomplete popup, so a too-fast Enter selects the popup entry instead of sending. For an argument-taking command that first Enter does not submit at all - it expands the selection into an argument-hint placeholder in the composer (e.g. `/compact` -> `/compact compaction instructions`, live-verified), leaving real text still sitting there unsubmitted; a genuine second Enter is required. `fm-send`'s retried Enter lands it on BOTH backends, but only because each backend's own submit-verification correctly recognizes that placeholder-filled text as still-pending - see the incident below. |
| Autonomy | `--always-approve` (footer shows `· always-approve`); auto-approves every tool execution, verified to run fully unattended. `--permission-mode bypassPermissions` is the stronger equivalent. |
| Env marker | `GROK_AGENT=1`, set for child/tool processes. grok does NOT set `CLAUDECODE` despite Claude compatibility, so the marker is unambiguous. |
| Resume | `grok --resume <session-id>` (id printed on exit) or `grok -c` / `--continue` (most recent for the cwd); `--fork-session` branches a new session id. |

**Incident (2026-07-03, herdr backend only, grok 0.2.82):** two grok/herdr crewmates were sent `/no-mistakes` via `fm-send`; both left it fully typed but unsubmitted in the composer for minutes (footer still `Enter:send`), and `fm-send` exited 0 with no error.
Reproduced live: the herdr adapter's submit-verification at the time treated ANY pane-content change after Enter as "submitted", and the popup-close-with-placeholder-fill described above IS a visible content change even though nothing was actually sent.
The tmux backend's structural `fm_tmux_composer_state` read sees placeholder-filled text on any content row as still pending, so its retry loop sends the needed second Enter.
The Herdr adapter (`fm_backend_herdr_composer_state`, `bin/backends/herdr.sh`) classifies the composer's own row structurally instead of diffing raw content; see `docs/herdr-backend.md` "Composer and injection safety" for the current boundary and `tests/fm-backend-herdr.test.sh` for regression coverage.

Startup dialog: the "Run Grok Build in a project directory?" project picker appears ONLY when grok is launched from a non-project directory (home, Desktop, Downloads, `/tmp`).
`fm-spawn` launches inside the treehouse worktree (a git repo root), so the picker never appears and grok treats the worktree as a trusted project automatically - no post-launch keystroke is needed.
Pin `[hints] project_picker_disabled = true` in `~/.grok/config.toml` if a non-project launch ever needs to skip it.

**TRUECOLOR placeholder styling: covered (task afk-herdr-false-pending, 2026-07-10).**
A freshly-dismissed, never-typed-into grok composer shows a placeholder ("Type a message...") styled with a dark 24-bit TRUECOLOR foreground, not the SGR-2 dim/faint attribute the ghost stripper originally detected.
The shared ANSI-aware owner `fm_composer_strip_ghost` (`bin/fm-composer-lib.sh`) now drops a dark/muted truecolor foreground (perceived luminance below `FM_COMPOSER_GHOST_LUMA_MAX`, default 128) as well as dim/faint, so the placeholder is stripped and the row reads empty on both ANSI-capable backends (tmux and herdr route through the same owner).
Verified live against grok 0.2.93: real input is the bright `38;2;224;222;244` (luminance ~225, kept), while grok's borders and placeholder/hint text are dark truecolor (`38;2;50;47;70` .. `38;2;110;106;134`, luminance ~51..110, dropped).
This assumes a dark terminal theme, the fleet reality; the SGR-2 signal stays theme-independent.
Regression coverage: `tests/fm-composer-ghost.test.sh` (`test_strip_ghost_drops_dark_truecolor_ghost`, `test_dark_truecolor_ghost_only_composer_is_not_pending`) and `tests/fm-backend-herdr.test.sh` (`test_composer_state_grok_dark_truecolor_placeholder_is_empty`, `test_composer_state_grok_bright_truecolor_real_text_is_pending`).

**Tmux bottom-border cursor quirk (fixed):**
In a pristine placeholder-only composer, tmux's `#{cursor_y}` can point at the box's bottom border instead of its text row.
The shared tmux reader now locates the complete box structurally and classifies every content row, so the cursor may sit on a content row or the bottom border without changing the result.
The same structural read covers multi-row composers without fixed cursor offsets, while Herdr retains its own structural composer-row scan.

Turn-end hook: grok fires a `Stop` hook at every turn boundary, giving firstmate a precise per-turn wake instead of only stale-pane detection.
grok loads PROJECT hooks (`<worktree>/.grok/hooks/`, `<worktree>/.claude/settings.local.json`) only after the folder is granted hook-trust in `~/.grok/trusted_folders.toml`, which is not automatic and which firstmate will not establish by editing grok's own managed trust store.
GLOBAL hooks in `~/.grok/hooks/` are always trusted and load on first launch.
So `fm-spawn` installs ONE firstmate-owned global hook, `~/.grok/hooks/fm-turn-end.json`, plus the companion `~/.grok/hooks/fm-turn-end.sh`, guarded as a no-op for every non-firstmate grok session.
Its `Stop` command fires only when the current workspace holds a `.fm-grok-turnend` token pointer that matches the firstmate-owned hook registry under `~/.grok/hooks/fm-turn-end.d/`.
`fm-spawn` writes that per-task pointer (`<worktree>/.fm-grok-turnend`, gitignored via git info/exclude like the other harnesses' worktree hook files) and a matching registry entry that resolves to the per-generation turn-end publisher under the contract owned by [`docs/configuration.md`](../../../docs/configuration.md) "Harness support".
The hook reads `$GROK_WORKSPACE_ROOT`, which is always set for hooks and equals the worktree.
This keeps the hook outside the worktree, needs no trust grant, and writes only firstmate-owned files.
`fm-teardown` removes the worktree pointer before returning a pooled worktree.
Secondmate spawns skip the pointer because parent supervision uses secondmate-home watcher liveness rather than Grok turn-end markers.

**Primary-session guard fact (verified 2026-07-28, Grok 0.2.112 and 0.2.73).**
The firstmate PRIMARY's own `.grok/hooks/fm-primary-turnend-guard.json` invokes `bin/fm-turnend-guard-grok.sh`.
Grok 0.2.112 exposes native same-process Stop continuation in its running payload, while the genuine pre-native 0.2.73 payload omits that capability and still needs one guarded `grok --resume`.
The exact adaptive and malformed-input contract is owned by `docs/turnend-guard.md`.
The tracked Claude Stop hooks skip themselves under `GROK_AGENT`, because Grok also loads Claude-compatible project settings and otherwise creates a second blocking path.
Project-local Grok hooks require folder trust, verified with launch-time `--trust`; if the primary firstmate checkout is not trusted for Grok hooks, this primary guard fails open and `fm-guard.sh` remains the next-command alarm.
Grok's primary watcher protocol remains background-notify around `bin/fm-watch-arm.sh`; native Stop continuation does not provide Pi-like extension ownership.

## kimi (VERIFIED 2026-07-25, kimi 0.29.1)

Kimi Code CLI launches from the absolute path resolved from `PATH`, falling back to the executable `$HOME/.kimi-code/bin/kimi`.

| Fact | Value |
|---|---|
| Binary | Executable `kimi` from `PATH`, then executable `$HOME/.kimi-code/bin/kimi`; spawning refuses if neither exists. |
| Launch | Bare interactive TUI with `--auto`, followed by readiness-gated pointer delivery; positional prompts are rejected. |
| Models | `kimi-code/kimi-for-coding` (default), `kimi-code/kimi-for-coding-highspeed`, `kimi-code/k3`, and `kimi-code/k3-256k`. |
| Busy state | Standalone Kimi is unknown until a semantic source is live-verified; prefer Wire's `prompt` request lifetime, then documented hooks including `Interrupt`. Kimi behind Pi uses Pi's lifecycle. Its moon-phase spinner is not a state source. |
| Exit command | `/exit` |
| Interrupt | Single Escape, which prints `Interrupted by user`. |
| Skill invocation | `/<skill>`, for example `/no-mistakes`; firstmate skills are discovered. |
| Autonomy | `--auto`; `-y` and `--yolo` are weaker and are not used. |
| Trust dialog | None on a clean first launch in a fresh pooled worktree. |
| Slash submission | One Enter submits, with no popup swallow or settle hazard. |
| Environment marker | None; detection relies on process ancestry command name `kimi`. |
| Composer | Bordered box with a bare `>` prompt glyph and no observed ghost or placeholder text. |
| Effort | No reasoning-effort flag exists, so requested effort is recorded in task metadata but omitted from launch. |

`fm-spawn.sh` launches Kimi bare, waits for the composer box or `Welcome to Kimi Code!`, sends only `Read the brief at <absolute-path> and follow it exactly.`, and requires a cleared composer plus either the echoed `✨` submission or nonzero context before accepting delivery.
This launch-then-send shape is mandatory because Kimi rejects a positional brief as an unknown command.
Sending before readiness was reproduced as a silent drop with a zero exit status, an empty composer, `context: 0%`, no echoed user message, and a healthy-looking idle pane.
The brief path must be absolute because the brief lives outside the task worktree, and Kimi reads it there without `--add-dir`.

Observed live spinner captures included optional leading whitespace, a moon-phase glyph, whitespace around `·`, and rotating tip text, with the same shape observed during tool execution.
Because every captured spinner row had whitespace on both sides of `·`, the matcher requires that whitespace, deliberately does not match the never-observed zero-whitespace form, and does not require trailing tip text.
The startup input-readiness window is the established cause of Kimi's first-Enter delivery defect, while the banner is not the cause.
An early Enter can expand Kimi's composer to multiple content rows, leaving the pointer text on the first row and the cursor on an empty later row, which is the same single-cursor-row reading defect exposed by Grok's bottom-border cursor quirk.
The shared tmux reader now locates the complete bordered composer and treats real text on any content row as positive evidence that submission is still pending.
No rendering signal is trustworthy for proving that Kimi will accept input during this window, so delivery retries Enter through the shared submit core and retains the existing postcondition verification rather than relaxing readiness or delivery checks.
Kimi's footer tip rotates independently and can display `ctrl+c: cancel` while completely idle, which is one reason no Kimi rendered signature is a state source.
The idle status bar can contain lowercase `thinking`, which is the model's effort label rather than a busy signal.
The delivery-only spinner match covers the full moon-phase glyph set rather than one frame, but it remains locale- and emoji-font-sensitive because Kimi exposes no stable ASCII busy token.

[`docs/turnend-guard.md`](../../../docs/turnend-guard.md) owns Kimi's verified global hook surface and captain-approved crew wake integration.
`fm-spawn.sh` installs one marker-delimited Firstmate entry in `$HOME/.kimi-code/config.toml`, one silent always-zero hook script, and one private token registry under `$HOME/.kimi-code/fm-turn-end.d/`.
Each Kimi crew worktree receives a gitignored `.fm-kimi-turnend` token pointer, and the global hook resolves the Stop payload's `cwd`, pointer, and registry entry, then publishes through the per-generation turn-end contract owned by [`docs/configuration.md`](../../../docs/configuration.md) "Harness support" whose consumer fires only the live incarnation's generation marker.
A guarded silent hook cannot be verified from absence of effect, so prove invocation with an unguarded probe before concluding that the hook did not fire.
The guarded turn-end signal remains a wake notification; standalone Kimi has no busy-state source until one is live-verified.

## devin (CREWMATE/SCOUT ONLY; VERIFIED 2026-09-07, Devin CLI 3000.6.14)

| Fact | Value |
|---|---|
| Launch | `devin --permission-mode dangerous --prompt-file <brief>`; the launch command never uses `-p`, `--sandbox`, or `/handoff`. |
| Model and effort | One model string: Firstmate composes `model=<family>` and `effort=<suffix>` as `--model <family>-<effort>`. There is no separate effort flag. |
| Busy state | Herdr-native `agent_status` (`working` busy; `idle`/`done`/`blocked` idle) in both directions. Devin pane text is not readable through `herdr pane read`, so no glyph classifier is used. |
| Turn end | Native project-local `.devin/config.local.json` Stop hook publishes the generation-bound `state/<id>.turn-ended.<gen>` marker. |
| Scope | Verified crewmates and scouts only. Primary and secondmate launches are hard-refused permanently. |
| Skill invocation | `/handoff` is on-demand through `fm-send`'s typed plane only - see below. |
| Quirk | Devin auto-reads `AGENTS.md`, but truncates injected rules at 16KB. |

Devin runs fully unattended under `--permission-mode dangerous` and stays local by default.
Cloud Devin `/handoff` is an on-demand mid-task action on an already-running `harness=devin` crewmate or scout - never a spawn flag, never a `config/crew-dispatch.json` lane, and never the default runtime.
Only after the captain explicitly asks, in the moment, to hand that live crew to Cloud Devin does firstmate send `FM_HOME=<home> bin/fm-send.sh <id> '/handoff <optional task description>'` through the typed plane.
Bare `/handoff` is allowed - the cloud session continues from the local conversation - but include the description when the captain supplied one.
`fm-send` enforces the boundary mechanically: it refuses `/handoff` on every non-devin harness (OMP `devin/<model>` workers are not Devin CLI and have no `/handoff`), and it refuses while the crew worktree's uncommitted diff carries secret-looking files, because Cloud Devin receives that diff - the captain must stash or commit those files first.
After a confirmed send, `fm-send` appends a `working:` marker to `state/<id>.status`; when the worker surfaces the cloud session URL, record it in that same status file and report it to the captain.
The local pane going idle after a handoff is not task completion, and the task is not torn down until the captain says the cloud work landed or the local ship/scout definition of done is otherwise met.
A handoff that is destructive, irreversible, or security-sensitive still needs the captain's explicit word for that concrete action.
Devin 3000.6.14 does not discover standalone JSON files under `~/.devin/hooks/`.
It loads native project hooks from `<project>/.devin/hooks.v1.json`, from the top-level `hooks` key in `.devin/config.json` or `.devin/config.local.json`, and from imported Claude settings when that import remains enabled.
Firstmate owns the whole per-task `.devin/config.local.json` file and refuses a spawn rather than overwriting pre-existing local config.
The Stop payload has no `cwd`; the hook resolves the task worktree from the documented `DEVIN_PROJECT_DIR` environment variable.
The exact `devin --permission-mode dangerous --prompt-file <brief>` interactive mode does fire `SessionStart` and `Stop`; ACP is not needed for turn-end notification.

## hermes (CREWMATE/SCOUT ONLY; VERIFIED 2026-12-11, Hermes Agent v0.23.1)

Hermes is verified only as a crewmate or scout adapter.
It is not a verified primary-session or secondmate adapter, and `fm-spawn --secondmate --harness hermes` is refused.

| Fact | Value |
|---|---|
| Binary | Executable `hermes` from `PATH`, falling back to executable `$HOME/.local/bin/hermes`; spawn records the selected absolute executable and active Hermes home. |
| Launch | Persistent modern TUI: `HERMES_NONINTERACTIVE=1 hermes chat --tui --in <worktree> --no-restore-cwd --provider <provider> --model <model-id> [--resume <session>] --accept-hooks --yolo --pass-session-id`; the default model is `gpt-5.6-sol` on `openai-codex`. |
| Provider | Chosen per spawn by a provider-qualified `--model <provider>/<model-id>`, split at the first `/`, for example `--model anthropic/claude-opus-5-5`; a bare `--model <model-id>` keeps `openai-codex` (OpenAI Codex). Task metadata records the qualified model, so a relaunch keeps the provider. A dispatch profile uses the same model string. |
| Busy state | The plugin-forwarded lifecycle record first, in both directions; only when no valid record exists does the live TUI footer decide, where the empty-composer placeholder `Ctrl+C to interrupt…` or the status rule's busy-only `· <elapsed>` segment proves busy and the structural `─ ready │` rule proves idle. |
| Composer | Bare `❯` row; idle suggestions are dim/muted ghost text, with the exact v0.20.0 plain-placeholder list retained as a degraded-capture fallback. |
| Exit command | `/exit` through the composer; successful exit returns the pane to its shell. |
| Interrupt | Single `Ctrl+C` while provably busy; idle `Ctrl+C` exits Hermes, so `fm-send --key C-c` refuses unless the classified state above is exactly busy, and a lagging rendered busy row can never override a settled idle record. |
| Skill invocation | `/<skill>` through `fm-send`; a skill installed in the Hermes profile stays a native TUI slash command, while a Firstmate-only skill becomes a validated exact `SKILL.md` pointer instruction. |
| Resume | Relaunch the same persistent TUI with `--resume <state/<id>.hermes-session> --in <worktree> --no-restore-cwd`; spawn sends a recovery-specific brief pointer after readiness. |
| Autonomy | `--yolo --accept-hooks`; clarification remains an interactive TUI surface rather than a headless process failure. |
| Trust | `--accept-hooks` handles Hermes' first-use `(event, command)` consent allowlist for the Firstmate hook. |

Hermes v0.23.1 refuses `--reasoning` on a `--tui` launch and starts no session (v0.20.0 accepted and dropped it), so the launch carries no CLI effort flag.
After readiness, spawn submits the verified session-scoped `/reasoning <low|medium|high|xhigh|max>` command before the launch brief, and only when an effort was chosen.
The adapter refuses the spawn unless Hermes confirms the selected effort and returns to its ready footer.
`HERMES_NONINTERACTIVE=1` marks the pane unattended: on a profile that never answered v0.23.1's one-time shared-metrics question, Hermes then skips that picker without recording an answer instead of blocking the TUI on it.

Do not add `--safe-mode` to the launch or resume command.
Hermes documents that safe mode disables user config, rules and AGENTS injection, plugins, MCP servers, and shell hooks, so it would remove both task instructions and the supervised lifecycle bridge.

`bin/fm-hermes-turnend-hook.sh` owns the surgical `config.yaml` integration and the profile-local `firstmate-lifecycle` plugin.
The plugin is enabled with one marker-delimited `plugins.enabled` entry and forwards TUI gateway lifecycle callbacks into the same guarded shell handler used by compatible classic runs.
Hermes' own config writers drop YAML comments, including those markers; the installer header owns how it treats its exact entries left without them.
On v0.23.1 every TUI turn runs in a shared per-profile gateway process that keeps the plugin code it loaded at its own start, and a long-running `hermes gateway run` service for the profile may be that process.
The installer therefore refuses the spawn, before any endpoint exists, while the profile's recorded gateway is alive and started before `plugin.yaml` or `__init__.py` was last written, or when that install run rewrote `config.yaml`, naming the gateway and the restart; the installer never restarts it, so relay that restart to the captain.
The one place Firstmate restarts a gateway is the Discord bridge's recorded gateway, through `bin/fm-ext-gateway.sh`.
A `config.yaml` rewrite refuses only on the install run that performs it, so a retry before the gateway restarts can pass.
A fresh Hermes spawn that fails after its endpoint exists interrupts and stops that endpoint and retires its lifecycle binding before rolling back the record, and keeps the record when the stop cannot be confirmed.
[Runtime verification](../../../docs/verification/runtime-backends.md#hermes-v0231-provider-and-launch-addendum) records the v0.23.1 tmux run, the real-home Herdr run, and what they did not cover.
This bridge is necessary because v0.20.0 logs config shell hooks as registered in the TUI wrapper but does not invoke them from the gateway worker.
Each Hermes crew worktree receives a gitignored `.fm-hermes-turnend` pointer; the global hook acts only when that token resolves to the exact task state paths and busy-state generation.
`on_session_start` binds the newly created task session only while the sidecar is absent.
Later lifecycle events must match that stable id, and `pre_llm_call` records busy successfully before touching `state/<id>.hermes-started` for an initial or resumed turn.
The end event requires the same session id, publishes `state/<id>.turn-ended.<spawn_gen>` through the per-generation turn-end publisher (`bin/fm-turnend-signal.sh`), and marks the turn idle.
Hermes' `on_session_end` callback at the end of each TUI `run_conversation` call is the exact supervised turn boundary, including turns shorter than the watcher poll interval.

On Hermes' typed plane, `fm-send` refuses a composer injection unless the classified state is exactly idle, the task-bound session and profile metadata validate, and the structural composer is empty; ordinary local text instead publishes a durable inbox record and treats the doorbell as advisory.
Hermes spawns on backends other than tmux and Herdr are refused before endpoint creation.
Hermes' busy-input behavior is profile-configurable and can interrupt rather than queue, so a busy send is refused until the turn settles or Firstmate interrupts it with `C-c`.
After submitting through the composer, `fm-send` requires a newer `hermes-started` acknowledgement before it closes any `--resolve-key` decision.
That comparison is by content, so each acknowledgement carries a fresh 128-bit nonce alongside its session id, event, and pid: two turns of the same task can never write identical bytes, and hook-process pid reuse cannot make a running turn look like no turn at all.
The steering acknowledgement wait inherits the launch acknowledgement poll count and interval unless a send-specific override is set, so transcript loading never receives a smaller default budget than a fresh launch.
If delivery landed but the start hook did not acknowledge it, the send fails as delivered-no-turn, records a supervised recovery wake, and warns not to resend; failure to persist either recovery trigger returns the distinct delivered-no-turn-persistence-failed result.

An idle Hermes pane retains the persistent TUI process.
Each Firstmate Hermes launch inherits `FM_HERMES_TASK_TOKEN` from the task's lifecycle registry token, and spawn records the same value as `hermes_owner_token` in task metadata.
Teardown validates the metadata token against the private state sidecar and profile registry before it signals anything, then reaps the token-bearing Python and Node roots together with their exact descendant tree and worktree-rooted processes.
Inconsistent ownership proof refuses teardown instead of falling back to a broad Hermes or gateway process match, so another Hermes session sharing the profile is never a kill candidate.
`--force` cannot override that refusal, and the refusal names its own recovery: repair the metadata token, the state sidecar, and the profile registry entry until they agree again, or let the task endpoint close the tree with `fm-send.sh <id> /exit` before retrying.
Absent proof and contradictory proof are different cases on purpose: a metadata token that disagrees with the state sidecar or a registry bound to another task refuses, while proof that is simply missing degrades instead of refusing.
A task whose metadata records no owner token, including every persistent-TUI launch from before the token existed, whose profile registry file is gone, or whose registry cannot be read because jq is absent, warns and reaps only the worktree-rooted processes, exactly as teardown behaved before the token existed.
That degraded path never selects a process by its task token, so a token-bearing process whose cwd sits outside the task roots is left running; restoring the registry entry or installing jq and rerunning teardown reaps the full tree.
When lsof is unavailable teardown still reaps the tmux pane process group first, for the legacy fallback and for a token-proven task alike, and a process that is already defunct counts as terminated rather than as a survivor.
The descendant closure is token-proven Hermes only; every other harness keeps the worktree cwd selection unchanged.
Tmux recovery attributes the foreground Hermes process by the recorded executable in its argv or, for v0.23.1's launcher chain that leaves no executable path in argv, by the task's own `chat --tui --in <worktree>` arguments, while Herdr requires a registered live agent rather than upgrading a shell husk from the session sidecar.
A spawn that finds `state/<id>.hermes-session` present but carrying no usable resumable id refuses instead of launching a fresh session against that stale sidecar, because the lifecycle bridge would then never acknowledge a turn; remove the sidecar or run `fm-teardown.sh <id> --force --captain-instruction "<the captain's words naming <id>>"` and respawn.
`fm-crew-state` remains harness-generic: the Hermes hook's semantic busy/idle record drives its pane-state gate, then an idle worker falls through to the existing status-log or no-mistakes run reconciliation.

## agy (CREWMATE/SCOUT ONLY; VERIFIED 2026-12-02, Antigravity CLI 1.5.21)

This adapter ports upstream `kunchenguid/firstmate#4200` (the agy worker and scout adapter) and `kunchenguid/firstmate#8838` (the `swarm` delegation stem); upstream's later primary and secondmate promotion is not part of this fork.
Agy can update itself in the background, so rerun the opt-in live guard after an update.
[Runtime verification](../../../docs/verification/runtime-backends.md#agy-crew-lifecycle) records the supervised Herdr trial, the opt-in tmux guard, and their coverage limits.

| Fact | Value |
|---|---|
| Prerequisites | See [harness support](../../../docs/configuration.md#harness-support) for the supported backends and sign-in requirement. |
| Launch | `agy --dangerously-skip-permissions --settings state/<id>.agy-settings.json [--model <id>] [--effort <level>] --prompt-interactive "<encoded brief pointer>"` with inherited `CLAUDECODE`, `PI_CODING_AGENT`, `GROK_AGENT`, and `FM_PI_HARNESS` cleared. The first turn reads a private copy at `state/<id>.agy-brief.md`. |
| Autonomy | `--dangerously-skip-permissions`; tool calls, network commands, and writes outside the worktree such as the status file run without a prompt. |
| Trust dialog | A fresh worktree stops on `Do you trust the contents of this project?`. agy trusts exact paths only, so neither the captain's home-directory entry nor a parent directory covers a worktree. The session settings name the exact worktree in `trustedWorkspaces`, which removes the dialog and is never saved to `~/.gemini/antigravity-cli/settings.json`. |
| Busy state | `agy-title`: the settings install `bin/fm-agy-state.sh` as agy's `title` command, which agy runs with its session-state JSON on every state change; the bridge header owns the `agent_state` mapping. |
| Turn end | The bridge publishes the generation-bound marker when `agent_state` returns to `idle` with no background task running. |
| Spawn gate | Success requires first-turn proof from the lifecycle bridge. On failure, spawn attempts to stop the endpoint and preserves its binding and settings if termination remains unconfirmed. |
| Composer | A `>` row framed by full-width `─` rules, showing `Auto mode: edits & safe commands auto-approved (shift+tab to cycle)` until the first typed input. The tmux and Herdr readers recognize the styled placeholder inside agy's frame. Firstmate requires a proven-empty composer before typing a command. Herdr also uses its native `agy` status to confirm typed submits. |
| Steering | Firstmate rings the inbox doorbell only when the composer is proven empty. If agy is busy when the doorbell arrives, it can queue the input (`Press up to edit queued messages`) for a new turn. |
| Interrupt | Single Escape; agy prints `Interrupted · What should Antigravity CLI do instead?`, the bridge records idle, and the composer stays empty. |
| Exit | Submit `/exit` with one Enter. Agy returns the pane to its shell and prints `agy --conversation=<id>`. See the [typed exit verification](../../../bin/fm-send.sh) when sending through Firstmate. |
| Resume | Use the conversation ID printed on exit with `agy --conversation=<id>`, or use the ID from the saved `state/<id>.agy-conversation.<busy-gen>` pointer for that session. For a manual transcript check, run without `--settings` or supply a fresh trust-only settings object. Reusing the task's settings can route callbacks to its live worker. For supervised recovery, run `fm-control.sh <id> relaunch` to start a fresh conversation carrying the recovery note. Relaunching a raw agy probe requires an explicit `--harness` choice. `--continue` (`-c`) resumes the most recent conversation in the current working directory. |
| Skill invocation | `/<skill>`, for example `/no-mistakes`; skills under `~/.agents/skills` are discovered. |
| Env marker | None. Tool processes inherit the launcher's `AGENT=1` and get `~/.gemini/antigravity-cli/bin` prepended to `PATH`, and neither is an identity, so detection is the anchored ancestry name `agy`. |
| Herdr identity | Native agent `agy`; `agent_status` is `blocked` on the trust dialog and `working` during turns. |

agy runs a long shell command, such as `no-mistakes axi run`, as a background task and ends the model turn; its title payload then reports `agent_state` `idle` with a nonzero `task_count`, and agy resumes the agent by itself when the task finishes.
The bridge keeps that state busy and publishes no turn end, so supervision does not read a worker waiting on its own background job as finished.
States the trial never exercised, such as `reviewing` and `error`, record unknown rather than idle.
The session settings also set `artifactReviewPolicy` to `always-proceed` and `showFeedbackSurvey` to false so neither human prompt can park an unattended worker.
The title command's output becomes the terminal title, `fm-<id>`, which Herdr reports as the pane's `terminal_title`.
See [dispatch profile requirements](../../../docs/configuration.md#crew-dispatch-profiles-configcrew-dispatchjson) for the explicit agy provider field.
Color-scheme and data-collection consent screens appear when the selected home has unfinished onboarding.
Resolve credential or onboarding blockers outside the worker pane.
