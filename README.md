<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Platform"
      src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
  /></a>
  <a href="https://x.com/kunchenguid"
    ><img
      alt="X"
      src="https://img.shields.io/badge/X-@kunchenguid-black?style=flat-square"
  /></a>
  <a href="https://discord.gg/Wsy2NpnZDu"
    ><img
      alt="Discord"
      src="https://img.shields.io/discord/1439901831038763092?style=flat-square&label=discord"
  /></a>
</p>

<h3 align="center">Talk to one agent. Ship with a crew.</h3>

<p align="center">
  <img alt="firstmate - talk to one agent, ship with a crew" src="assets/banner.png" width="100%" />
</p>

> **Fork note:** this is `dnth/firstmate`, a fork of [kunchenguid/firstmate](https://github.com/kunchenguid/firstmate).
> It adds native OMP support, so you can run firstmate with OMP as your primary harness and crew runtime.

## What it is

You can run one coding agent easily.
But the moment you want three project tasks done in parallel - fixes, investigations, plans, audits - you become a tab-juggler: babysitting sessions, copy-pasting context between repos, forgetting which terminal had the failing test.

firstmate flips the model.
You talk to a single agent - the first mate - and it runs the crew for you: spawning autonomous agents in a visible session backend, giving each a clean git worktree, supervising them to completion, and handing you finished PRs, approved local merges, or standalone investigation reports.
For larger fleets, you can opt in to persistent secondmates: second mates that are still ordinary direct reports, but run from their own isolated firstmate homes on this machine or another SSH-reachable host.

firstmate is not a model, not a harness, not a skill, not an MCP server, and not a CLI.
firstmate is an agent distro for running a crew of agents.
An agent distro is a portable directory of instructions, skills, tooling, policies, and state conventions that turns a general-purpose agent into a specialized one.
There is no app to install: the cloned repo is the distro - `AGENTS.md`, bundled firstmate skills, and helper scripts that any terminal coding agent can follow.
Launching a supported harness inside it instantiates your first mate - and makes you the captain.

## Features

- **One liaison** - you talk only to the first mate; it dispatches, supervises, escalates only real decisions, and reports plain outcomes.
- **A visible crew** - every crewmate works in its own tmux window, experimental herdr/zellij tab, cmux workspace, or Orca terminal you can watch or type into; the first mate reconciles.
- **Disposable worktrees** - each task runs in a clean [treehouse](https://github.com/kunchenguid/treehouse) git worktree, or an Orca-managed worktree when `backend=orca`, so parallel work on one repo never collides.
- **Two task shapes** - ship tasks deliver authorized changes; scout tasks leave standalone investigation reports when the intake contract warrants separate research.
- **Explicit project modes** - each project ships via `no-mistakes`, `direct-PR`, or `local-only`, with an optional `+yolo` merge-autonomy flag.
- **Optional secondmates** - opt in to persistent second mates that run from isolated firstmate homes with their own `FM_HOME`, state, projects, and session lock, either locally or as a whole home on an SSH-reachable host, with guarded updates and recovery that never turns an unavailable remote route into a local replacement.
- **Event-driven, zero-token supervision** - a bash watcher sleeps on the fleet and wakes the first mate only when something needs you; verified primary harnesses also get a turn-end backstop that blocks or follows up on a blind stop when work is under way and supervision is not live.
- **Optional X mode** - opt in with one local `.env` token so firstmate can answer your public `@myfirstmate` mentions, act on normal reversible mention requests through the same lifecycle as chat requests, acknowledge spawned work, and post up to three public-safe completion follow-ups within seven days for genuine milestones and the final outcome without changing non-X behavior; a final reply promised in a thread becomes durable state that is reconciled from disk, so a restart or a compacted conversation cannot lose it; dry-run preview records would-be replies and dismissals locally before go-live.
- **Optional local Communication Officer bridge** - opt in with `config/ext-bridge` plus a local secret so a dedicated Hermes Gateway plugin can deliver allowlisted Discord requests into this home over sibling local files, not a hosted relay: `/fm`, plain messages in an optional dedicated channel, replies to Firstmate's own posts, and [decision buttons](docs/configuration.md#decision-buttons), with 👀/✅/⚠️ reactions tracking each message request.
  Dedicated-channel conversations use [topic threads](docs/configuration.md#topic-threads-one-thread-per-request) to keep each request's updates together.
- **Trusted-local inbox** - any local agent, human, or scheduled job with filesystem access to this Firstmate home can persist a short orchestrator note and wake Firstmate without routing through Discord; the note is the doorbell and a referenced file should hold the full brief.
- **Strict project boundary** - the first mate is read-only over your projects except for the narrow guarded and captain-approved operations authorized by [hard rule 1](AGENTS.md#1-identity-and-prime-directives), including fleet sync's guarded safe branch pruning; crewmates make every other project change behind the configured merge authority.
- **Restart-proof** - all state lives on disk and in the active session backend (tmux by hard default, herdr or cmux when selected or auto-detected, zellij/orca when explicitly selected); kill the session anytime and the next one reconciles, including confirmed-dead secondmate agents, and carries on.

Full detail on every feature lives in [docs/architecture.md](docs/architecture.md).

## What this fork adds over upstream

`dnth/firstmate` carries six features that are not in [upstream](https://github.com/kunchenguid/firstmate).

- **RunPod remote secondmates** - run a persistent second mate on an on-demand CPU or GPU pod, with a scale-to-zero lifecycle that drops compute cost after sleep and wakes the pod for the next delivery. See [RunPod second mates](docs/runpod-secondmates.md); the compute lifecycle lives in `bin/fm-runpod*.sh`.
- **Boat remote secondmates** - compute with finite TTLs, stable SSH pins, and cgroup-owned OMP credential brokers. See [Boat second mates](docs/boat-secondmates.md); ephemeral workers are not supported.
- **OMP harness with a read-only credential broker** - run OMP as a primary, crew, scout, or second-mate runtime, including on a remote pod through a [credential-read-only facade](bin/fm-omp-auth-broker-readonly-proxy.mjs) that keeps workstation subscription login and refresh credentials private. See the [OMP supervision protocol](docs/supervision-protocols/omp.md) and the [remote broker design](docs/runpod-secondmates.md#omp-subscription-auth-through-the-workstation).
- **Hermes crew and scout adapter** - a Hermes crewmate is a full-fledged Firstmate crew that runs complete ship tasks end to end - implement changes, drive no-mistakes, and open a PR - just like the Codex and OMP crews, while also running read-only scouts.
  It operates as a persistent interactive Hermes Agent v0.23.1 TUI in its tmux or Herdr pane; Firstmate delivers ordinary local instructions through the durable steering inbox, keeps slash commands on the composer path, detects busy and idle state, wakes on turn-end, and can interrupt, exit, or resume it with the same pane parity as other TUI crews.
  It defaults to `gpt-5.6-sol` through the OpenAI Codex provider; a provider-qualified model such as `--model anthropic/claude-opus-5-5` selects another Hermes provider for that spawn, and Firstmate's low, medium, high, xhigh, and max reasoning settings apply per session.
  Hermes is verified for crew and scout work only, never as a primary session or second mate.
  See the [harness adapter reference](.agents/skills/harness-adapters/SKILL.md).
- **Hermes Communication Officer** - a dedicated Hermes Gateway plugin, installed into its own gateway `HERMES_HOME` rather than the crewmate TUI profile, delivers Discord `/fm`, dedicated-channel messages, and replies to Firstmate's posts into Firstmate over a sibling local-file bridge.
  See [Local Communication Officer bridge](docs/configuration.md#local-communication-officer-bridge-configext-bridge) for configuration and [Sending a request](contrib/hermes-gateway-firstmate-comms/README.md#sending-a-request) for Discord usage.
- **Pi-compatible runtimes** - use the [closed runtime allowlist](bin/fm-pi-compatible-runtimes) and [shared predicate](bin/fm-pi-compatible-lib.sh) to reuse proven Pi-compatible mechanics without losing each harness's identity. See the [Pi-compatible family architecture](docs/architecture.md#harness-identity-and-the-pi-compatible-family).

Supporting these are extra treehouse pool helpers (`bin/fm-treehouse-*.sh`) and a TypeScript primary-watcher core (`bin/fm-primary-watch-core.ts`).

## Quick Start

### Requirements

- A verified primary agent harness: Claude Code, Grok, Pi, `pi-signed`, OMP, Codex, or OpenCode.
- Git and the GitHub CLI, authenticated through `gh auth login`.
- The CLI and dependencies for your selected runtime backend; tmux is the reference default.

The first mate detects and offers to install supported missing tools after you approve.
Backend-specific setup is linked in [Documentation](#documentation).

### Recommended harnesses

**Claude Code, Grok, and Pi are equal co-primary recommendations** for running the primary firstmate session, with `pi-signed` supported as Pi's distinct signed-wrapper identity.
Claude Code uses a tracked Stop hook for tokenless watcher re-arm and rewake, Grok uses background-notify wake cycles, and Pi uses its tracked primary watcher extension.
All three have verified turn-end guard paths when launched with their documented setup.
Pick whichever one matches your subscription and workflow.

OMP is also verified and supported as a distinct primary harness, worker, scout, and second-mate runtime on tmux and Herdr.
It shares an explicitly allowlisted Pi-compatible core without being recorded or recovered as Pi, discovers its tracked primary extension from `.omp/extensions/`, and refuses when its required capabilities are missing.
Codex and OpenCode are also verified and supported as primary harnesses; Codex uses bounded foreground checkpoints, and OpenCode uses a TUI plugin, so both carry more harness-specific supervision tradeoffs than the three co-primaries.

### Install and launch

```sh
gh auth login
git clone https://github.com/dnth/firstmate
cd firstmate
```

Then launch one of the co-primary harnesses; AGENTS.md takes over from there:

**Claude Code**

```sh
claude
```

**Grok**

```sh
grok --trust
```

**Pi**

```sh
pi
# or, when the signed wrapper is installed
FM_PI_HARNESS=pi-signed pi-signed
```

**OMP**

```sh
omp
```

For Grok, `--trust` is needed once per clone so project hooks and the turn-end guard load; `/hooks-trust` inside Grok works too.
For Pi, approve the project trust prompt once per clone on first launch so the tracked `.pi/extensions/*.ts` files auto-load.
Pi's `/calm` toggle hides supported transcript chrome, including canonically classified Firstmate operational user rows, and uses a Calm-only animated working boat during active runs while preserving all model context and session data.
The hidden operational inputs remain ordinary user-role messages with unchanged delivery, ordering, authority, persistence, and exports.
The preference persists for the effective Firstmate home, and toggling it off restores ordinary rendering.
[Calm's current behavior and supported limits](docs/calm.md) are separate from its [version-scoped maintainer evidence](docs/calm-mode-feasibility.md).

### Talk to it

```sh
> ahoy! look at my github project xyz, then fix the flaky login test and add dark mode

# firstmate checks its toolchain (asking your consent before installing anything),
# clones the project under projects/ and spawns two isolated workers in the active backend.
# Minutes later:

  PR ready for review, captain: https://github.com/you/xyz/pull/42
  (fix flaky login test - CI green)

> alright merge it
```

### Hand off from another local agent

Use the trusted-local inbox when Codex, Grok, Hermes, a human shell, or a scheduled job needs to leave Firstmate a durable asynchronous note:

```sh
bin/fm-inbox.sh note "Review the handoff at /absolute/path/to/handoff.md"
bin/fm-inbox.sh list
bin/fm-inbox.sh drain
bin/fm-inbox.sh drain --ack <note-id>
bin/fm-inbox.sh status
```

`note` persists the message before appending one wake to Firstmate's existing durable queue.
The inbox assumes trusted local access; it does not add sender authentication, grant captain authority, or replace the authenticated Hermes Communication Officer bridge for Discord request/reply workflows.

For an asynchronous handoff that must return to a Hermes conversation, approve the reply target, then attach it to the note.

```sh
bin/fm-inbox.sh note \
  --reply-target 'hermes:telegram:-1001234567890:17585' \
  --correlation-id 'request-42' \
  "Review the handoff at /absolute/path/to/handoff.md"

bin/fm-inbox-result.sh publish --note-id <note-id> --status completed \
  --summary-file /absolute/path/to/summary.txt \
  --artifact /absolute/path/to/report.md
bin/fm-inbox-result.sh status --note-id <note-id>
```

The result is persisted before delivery.
The default adapter reuses `hermes send` and its configured platform adapters; receipts suppress duplicate replies, while ambiguous sends fail closed until an operator checks the destination and confirms a retry.
See [configuration.md](docs/configuration.md#trusted-local-inbox-results-configinbox-result-targets).

### More backends

Setup guides for tmux (the default) and every other supported backend (herdr, zellij, Orca, cmux) are linked in [Documentation](#documentation) below.

## How It Works

```
            you (the captain)
                  │  chat: requests, decisions, "merge it"
                  ▼
 ┌─────────────────────────────────────┐
 │ firstmate            (this repo)    │
 │ reads projects/ + firstmate routes  │
 │ writes guarded backlog/briefs/state │
 └──┬──────────────┬───────────────┬───┘
    │ backend sends / status files │
    ▼              ▼               ▼
 ┌────────┐   ┌────────┐      ┌────────┐
 │fm-task1│   │fm-task2│  ... │fm-taskN│   tmux windows, herdr/zellij tabs, cmux workspaces, or Orca terminals
 │crewmate│   │crewmate│      │crewmate│   one autonomous agent each
 └───┬────┘   └───┬────┘      └───┬────┘
     ▼            ▼               ▼
  treehouse worktree, Orca worktree, or isolated secondmate home
     │
     ├─ ship: project mode ► PR/local merge ► teardown
     │
     └─ scout: report at data/<id>/report.md ► decision inventory ► relay findings ► teardown
```

You chat with the first mate.
It routes each request to a crewmate in its own session endpoint and git worktree, supervises the fleet with a zero-token event-driven watcher, and brings you finished PRs, approved local merges, or investigation reports.
Finished Herdr task panes can close automatically after delivery; [`fm-pane-autoclose.sh`](bin/fm-pane-autoclose.sh) owns the eligibility and preservation guarantees.
Optional secondmates extend this to persistent local or whole-home remote second mates, dispatch profiles let you steer which harness handles which task, and an opt-in X mode lets the same fleet answer public mentions.
`codex-app` is not a runtime backend yet; [docs/codex-app-backend.md](docs/codex-app-backend.md) owns the Codex App boundary.

Full architecture - the supervision engine, worktree isolation, secondmates, dispatch profiles, project modes, optional X mode, fleet sync, and self-update - is in [docs/architecture.md](docs/architecture.md).

## Built-in skills

Firstmate ships these user-invocable built-in skills.
Claude and Grok use the slash form shown here, Codex uses the same names with `$`, such as `$afk`, and OMP uses `/skill:<name>`, such as `/skill:afk`.

| Skill              | What it does                                                                                                                                  |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------------------------- |
| `/afk`             | Enter away-mode supervision: the sub-supervisor self-handles routine notifications in bash, escalates captain-relevant events and bounded declared-external-wait or remote stale-owner rechecks as batched digests, and actively alerts if delivery gets stuck while you step away |
| `/ahoy`            | Recap visible session events since the prior real captain message plus visibly unanswered captain decisions, falling back to Bearings when invoked as the session's first real captain message |
| `/bearings`        | Generate a concise four-section chat digest from bounded local fleet and registered-secondmate state; use `/bearings file` to also replace today's dated report in `data/`, and add `include PRs` when live PR enrichment is wanted |
| `/bro`             | Restate the last message in plain human language, with no jargon |
| `/cleanup`         | Run an on-demand, report-first review of finished work, leftover resources, and reclaimable disk space; use [`/cleanup sweep`](.agents/skills/cleanup/SKILL.md#sweep-mode) for a quick pooled-copy report followed by one approved clean-tier pass, never forcing |
| `/patch-review`    | Review one project's last 7 days of merged main, rank the patched-over hotspots, and propose structural fixes as before/after SVG diagrams with one button set for which proposals to ship; weekly when configured |
| `/upstream-port`   | Survey upstream candidates by value to this fork with feature-presence checks against the fork's code, effort and risk ratings, a why-now line each, and buttons for the top three; weekly when the reminder is armed, with an older-backlog option when nothing new is waiting |
| `/implicit-state-audit` | Audit a project module's implicit state machines with a Fable-only read-only scout, then review ranked before/after fixes visually |
| `/test-audit` | Sample a project's test value, review mutation-proven pruning batches visually, and ship only captain-picked batches; subsystem campaigns require an explicit request |
| `/updatefirstmate` | Self-update firstmate and its secondmates with fast-forward-only pulls, persist-gated restarts for every live home left on the target commit, and fallback nudges when replacement cannot be proven, then safely refresh an installed machine-wide `omp` |
| `/reflect`         | Inspect a meaningful run's durable evidence after it ends, classify the lessons worth encoding, and file earned structural improvements as backlog proposals - it analyzes and proposes but never edits tracked behavior itself |
| `/stow`            | Sweep the session for uncaptured durable knowledge, route each finding to its disk home per AGENTS.md, file undone next steps to the backlog, and report what is now safe to reset |

Bearings invocation examples:

- `/bearings` returns the fresh four-section digest in chat only.
- `/bearings include PRs` keeps chat-only mode and opts into live PR enrichment.
- `/bearings file` replaces today's `data/status-report-<YYYY-MM-DD>.md` from scratch and links it from the four-section chat digest.
- `/bearings file include PRs` combines the dated report with live PR enrichment.

Agent-only reference skills live under `.agents/skills/` and are loaded by firstmate at the trigger points named in [`AGENTS.md`](AGENTS.md).

### Two-tier skill layout

Firstmate's skills live in two separate places with different audiences:

- `.agents/skills/` - agent-loaded skills (this section's table, plus firstmate's agent-only reference skills). Every one of these assumes a live firstmate home and is meaningless, or actively misleading, installed anywhere else, so each carries `metadata.internal: true` in its frontmatter. That flag hides them from installer discovery (tools like the [skills.sh](https://skills.sh) `npx skills add` installer) without affecting how firstmate itself loads them - frontmatter metadata is inert to the agent's own skill loader.
- `skills/` - public, installer-facing skills meant to be installed standalone into any project, independent of firstmate.
  Each one is a self-contained skill with no dependency on firstmate's paths, tools, or vocabulary.
  `skills/stow` is a generic session-knowledge-sweep skill that routes findings by explicit instruction first, then existing local conventions, then a private `.stow-notes.md` fallback in the current directory, and closes with a resume pointer for the next session.
  [`skills/setup-py-deep-modules`](skills/setup-py-deep-modules/SKILL.md) sets up deep-module boundaries in Python repositories and documents which clients enforce explicit invocation.
  Firstmate based the skill on [dnth/agent-skills at c1d8d0ea3199b01338de054b00815f5c9c355311](https://github.com/dnth/agent-skills/tree/c1d8d0ea3199b01338de054b00815f5c9c355311/skills/setup-py-deep-modules).
  See the skill and its [license notice](skills/setup-py-deep-modules/LICENSE.md) for modification notices and attribution.
  `skills/stow` intentionally shares no code with the firstmate-internal `.agents/skills/stow` it is named after, so the two can evolve independently.
  [`skills/colab-operator`](skills/colab-operator/SKILL.md) provisions, drives, and stops Google Colab GPU/TPU sessions through the `colab` CLI, including one-shot jobs, file sync, and compute-unit checks.
  See the [license notice](skills/colab-operator/LICENSE.md) for Firstmate's modifications and upstream attribution.
  [`skills/bombadil-ui-check`](skills/bombadil-ui-check/SKILL.md) clicks through a throwaway copy of a web app at random with [Bombadil](https://github.com/antithesishq/bombadil) and checks generic UI rules, for use by hand before a UI release.

## Documentation

- [docs/architecture.md](docs/architecture.md) - maintainer architecture for the crew, supervision, worktrees, secondmates, and project modes.
- [docs/configuration.md](docs/configuration.md) - environment variables, `FM_HOME`, runtime backend selection, optional X mode, the local Communication Officer bridge, the files you set, and harness support.
- [docs/remote-secondmates.md](docs/remote-secondmates.md) - current setup, routing, transfer, recovery, and safety behavior for whole-home remote second mates.
- [docs/runpod-secondmates.md](docs/runpod-secondmates.md) - optional RunPod compute lifecycle beneath a remote second mate, so an idle domain can scale to zero and cost storage alone.
- [docs/boat-secondmates.md](docs/boat-secondmates.md) - optional Boat compute lifecycle, cost limits, credential boundaries, and fixture verification beneath a remote second mate.
- [docs/calm.md](docs/calm.md) - current Pi `/calm` behavior and supported presentation limits.
- [docs/wedge-alarm.md](docs/wedge-alarm.md) - configure the active alert for an away-mode escalation delivery that gets stuck.
- [docs/tmux-backend.md](docs/tmux-backend.md) - current setup and limits for the tmux reference backend.
- [docs/herdr-backend.md](docs/herdr-backend.md) - current setup, safety boundaries, and limits for the experimental Herdr backend.
- [docs/zellij-backend.md](docs/zellij-backend.md) - current setup and limits for the experimental Zellij backend.
- [docs/orca-backend.md](docs/orca-backend.md) - current setup and limits for the experimental Orca backend.
- [docs/cmux-backend.md](docs/cmux-backend.md) - current setup, socket security, and limits for the experimental cmux backend.
- [docs/codex-app-backend.md](docs/codex-app-backend.md) - the current blocked Codex App backend boundary and rollout contract.
- [docs/verification/runtime-backends.md](docs/verification/runtime-backends.md) - active maintainer verification for runtime backend guarantees.
- [docs/gitlab-merge-watch.md](docs/gitlab-merge-watch.md) - maintainer verification for GitLab merge watching on arbitrary instances.
- [docs/turnend-guard.md](docs/turnend-guard.md) - the primary session's current "no turn ends blind" backstop, scope, loop safety, and compatibility limits.
- [docs/verification/supervision.md](docs/verification/supervision.md) - active maintainer verification for session-start, guard, continuity, and wedge integrations.
- [docs/supervision-protocols/](docs/supervision-protocols/) - rendered primary-harness watcher protocols for Claude, Codex, OpenCode, Pi and `pi-signed`, OMP, Grok, and unknown harness fallback.
- [docs/scripts.md](docs/scripts.md) - the `bin/` toolbelt reference.
- [docs/documentation-audiences.md](docs/documentation-audiences.md) - documentation audiences and the machine-checked placement boundary.
- [`AGENTS.md`](AGENTS.md) - the distro's always-loaded operating contract and routing index for conditional procedures.
- [CONTRIBUTING.md](CONTRIBUTING.md) - how to contribute, including the dev/test commands.

## Contributing

Contributions are welcome - see [CONTRIBUTING.md](CONTRIBUTING.md) for the workflow, repo conventions, and how to run the tests.

## License

MIT - see [LICENSE](LICENSE).
