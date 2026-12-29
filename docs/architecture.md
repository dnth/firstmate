# Architecture

How firstmate works, in depth.

The [README](../README.md) carries the high-level diagram and a short synopsis.
This document expands every part of it.
firstmate's always-loaded operating contract and routing index for conditional procedures is [`AGENTS.md`](../AGENTS.md); this is the human-facing companion.

## Event-driven supervision

A zero-token bash watcher (`bin/fm-watch.sh`) sleeps on the fleet, classifies detected wakes in bash, and wakes the first mate only when something is actionable.
Actionable wakes include captain-relevant status signals, no-verb signals without positive execution evidence (the authoritative working verdict or, in a home that armed `config/turnend-churn-absorb`, bounded pane churn), authenticated check output such as PR merge polling or an X-mode mention, stale panes whose crew is neither provably working nor absorbed as run-step done whether their status log looks terminal or non-terminal, provably-working stale panes that persist past `FM_STALE_ESCALATE_SECS` subject to the deferrals below, idle panes whose board row stays in flight with no status line within `FM_IDLE_OPEN_WORK_SECS` of the last turn end or spawn record (`idle-with-open-work`) unless always-on current state proves the crew is still working or run-step done, declared external waits that remain paused past `FM_PAUSE_RESURFACE_SECS`, and heartbeat backstop hits.
Outside away mode, idle-open-work probes, terminal and nonterminal stable-hash triage, and expired wedge timers absorb a crew whose authoritative `bin/fm-crew-state.sh` result is `done` with source `run-step`, even when a trailing `resolved` event makes the status-log tail look nonterminal.
The done check clears stale wedge aging at triage and timer expiry; it does not suppress newly appended captain-relevant status events, and resumed work remains subject to the current-state supervision rules.
`tests/fm-watch-triage.test.sh` covers the run-step-done classifier, idle-probe absorption, timer-expiry absorption, new decision delivery, and resumed-work probing.
Generated briefs bind each crewmate to report a terminal or `paused:` status within that bound while its board row remains in flight, and a `done:` claim is accepted only with its delivery artifact - a canonical PR URL for the PR modes, `ready in branch` for local-only, or the report path for a scout - with ship done acceptance enforced by `bin/fm-crew-state.sh`'s delivery gate (complete acceptance evidence from `bin/fm-receipt-check.sh` plus the PR registered by `bin/fm-pr-check.sh` or a clean ready branch, and for direct-PR and local-only a named head that exists outside the worker copy per `bin/fm-worktree-clean-lib.sh`) and final cleanup enforced by `bin/fm-teardown.sh`.
For local-only ship work, `bin/fm-crew-state.sh` freezes the accepted branch's full commit id until a fresh valid ready report is accepted; its header owns the metadata and status-log recording mechanics.
`bin/fm-merge-local.sh` lands that immutable commit, refusing a missing or malformed pin or a branch-head mismatch while holding the task control, task metadata, and project landing locks across verification and fast-forward.
In-flight local-only tasks must report ready again before approval.
Repeated provably-working stale escalations on the same unchanged pane add an escalation count to the wake reason and, at `FM_WEDGE_DEMAND_INSPECT_COUNT`, a `demand-deep-inspection` marker.
Wait-evidence, decision, captain-hold, and linked captain-decision backoff deferrals before the write probe are owned by [configuration.md](configuration.md#watcher-decision-deferrals-echoes-and-reminders).
Pane quietness plus the run step can miss a crew writing source, tests, or documentation behind a static pane, so a file newer than the start of the current quiet window in that task's recorded worktree defers the escalation.
That deferral re-surfaces on the same `FM_PAUSE_RESURFACE_SECS` cadence as a declared wait, with a reason naming the write evidence rather than a wedge, and it is bounded to one pruned, depth-bounded, wall-clock-bounded walk (`FM_WORKTREE_WRITE_PRUNE`, `FM_WORKTREE_WRITE_MAXDEPTH`, `FM_WORKTREE_WRITE_TIMEOUT`) taken only in the branch that was about to escalate, never on every poll.
When neither wait deferral applies, every absence of write evidence, including a missing worktree record, a torn-down worktree, a walk that outlives its wall-clock bound on a hung mount, and a failed walk, leaves the existing escalation schedule untouched, so a crew that writes nothing still escalates exactly as before.
A secondmate is never probed because its recorded worktree is a provisioned firstmate home whose own supervision writes inside it independently of mate progress.
A busy pane is otherwise exempt from staleness, but only until its live generation's `state/<id>.turn-ended.<spawn_gen>` marker reaches `FM_BUSY_TURN_MAX_SECS`, or its `state/<id>.meta` spawn record reaches that age before any turn completes; past that bound it is routed through the same wedge escalation, with the identical reason, escalation count, worktree-write deferral, and `demand-deep-inspection` marker, for inspection only - never an automatic interrupt, signal, or restart.
A crew that declared an external wait (`paused:`) or a verified captain-held transfer is the first exception to that bound: its busy verdict supplies liveness while identifying the long-running foreground call as the declared wait, so it takes the bounded `FM_PAUSE_RESURFACE_SECS` recheck instead of wedge escalation.
In a home that armed `config/wedge-defer-parked-gate`, a crew whose own validation gate awaits the supervisor's still-open decision for that run is the second, reached through the shared wedge timer rather than the declaration branch, because who owes that answer does not depend on what the pane is rendering; its recheck and away-mode ownership follow the configuration contract above.
Lifting the declaration restores the unchanged busy-pane wedge path, while a pane that is no longer busy returns to the existing idle declared-wait classification.
Those actionable wakes are written to a durable local queue (`state/.wake-queue`) only after generation-bound recovery evidence is published, so an interrupted watcher or handling turn can be recovered without losing the queue record.
Agent endpoint liveness and queue-consumption liveness are separate: on each poll, the primary watcher reads the oldest valid actionable row from every endpoint-recorded local secondmate home's durable wake queue without locking, consuming, or rewriting that foreign queue.
A queue that is draining is not stalled, so the primary times the interval since that oldest actionable row last changed rather than the age of the row itself, and rows that declare themselves a bounded external wait (`awaiting external - declared pause`) are not actionable evidence at all.
Once that no-progress interval reaches `FM_SECONDMATE_WAKE_STALL_SECS` and the mate is not provably inside an active turn (an exact busy verdict, bounded by `FM_BUSY_TURN_MAX_SECS`), the primary appends one keyed `check` wake naming the mate, row sequence, and observed idle interval; parent receipts and queued-key deduplication suppress repeats across watcher and handling crashes, one notification covers a whole no-progress episode, and any move of that position - drain progress, or the fresh rows of a queue reprovisioned under the same task id, at whatever sequence it restarts - ends that episode and starts a fresh observation interval, while empty, advancing, and declared-wait queues remain silent.
Endpointless registered mates remain outside this scan because startup secondmate-liveness owns dead or missing endpoint recovery, and remote homes retain their host-local supervision boundary.
`tests/fm-wake-queue.test.sh` pins the no-progress notification, drain-progress reset, declared-pause exclusion, active-turn deferral, idempotence, quiet-queue, and byte-for-byte foreign-row preservation guarantees.
When a canonical validated PR poll returns exactly `merged`, the watcher routes it through the shared merge-outcome emitter before retiring the poll, and absorbs a repeat detection only when the task's notification marker already binds that same canonical PR identity.
[`bin/fm-merge-outcome-lib.sh`](../bin/fm-merge-outcome-lib.sh)'s header owns role routing, PR-specific wake identity, marker-locked normal deduplication, and the at-least-once ordering that prefers a rare duplicate over silence.
After successful outcome publication, the watcher immediately delivers the emitter's local actionable poll row and publishes a private retirement receipt bound to the poll's registration, bytes, file identities, metadata, provider, URL, and task ID.
The receipt makes retirement safely retryable across restarts: fixed-path recovery revalidates the same evidence, removes the runnable check first, removes its registration and data sidecars, removes the receipt last, and preserves task metadata including `pr=` and `pr_head=`.
A concurrent replacement remains armed, every non-merged or invalid observation remains unchanged, and retirement never performs task or persistent-secondmate cleanup.
`bin/fm-pr-lib.sh` owns the notification-marker and retirement-receipt formats plus their strict identity mechanics, [`bin/fm-merge-outcome-lib.sh`](../bin/fm-merge-outcome-lib.sh) owns role-routed publication, the local durable row, and marker ordering, and `bin/fm-watch.sh` owns immediate poll-result delivery and retirement.
See [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh) for the merge-poll trust boundary across template updates and [`tests/fm-pr-check-security.test.sh`](../tests/fm-pr-check-security.test.sh) for regression coverage.
On an OMP primary the supervision branch may take a merge-outcome row for task cleanup only; [omp-supervision-branch.md](omp-supervision-branch.md#merged-prs) owns which landings stay on main and how the captain still hears of the rest.
No-verb wakes, such as `working:` notes and bare turn-ended signals, are benign only when every referenced task independently has positive evidence that its crew is still working: a currently attributed active no-mistakes step, or an exact busy verdict from the semantic busy-state contract, both read through `bin/fm-crew-state.sh`.
A home that creates `config/turnend-churn-absorb` lets an eligible bare turn-ended task that lacks either authoritative proof use a third form: pane content that changed since the previous poll, compared against the same `state/.hash-*` marker the staleness backbone records.
That form stays opt-in because it infers execution from rendered bytes rather than from a verdict the harness vouches for; it clears the pane's prior stale classification and wedge-escalation count, then defers rather than swallows, since a crew that has stopped renders nothing further and its now-static pane surfaces through the staleness backbone within a poll or two.
The deferral is bounded per endpoint by `FM_TURNEND_CHURN_ABSORB_SECS`, tracked in `state/.churn-since-*`, after which the turn-end surfaces and the window restarts; a pane that renders continuously never reaches the staleness backbone's two-identical-hashes test either, so the bound is what keeps a genuinely stopped worker behind such a renderer from being deferred forever.
A wake naming any status file remains governed solely by the authoritative proof, and an unresolvable endpoint, an ambiguous marker key, a missing or malformed prior hash, or a failed/empty capture surfaces without clearing prior stale classification.
Actionable signal wakes then pass through the persisted echo batch; [configuration.md](configuration.md#echo-batching-configwake-echo-batch) owns eligibility, immediate delivery, drop rules, and away-mode handling.
A crew that declares `paused:` for a known external wait, or carries a verified `captain-held` transfer, is separately absorbed while idle and re-surfaced only on the longer pause cadence, rather than being treated as a possible wedge.
For an ordinary crew that has stopped, the normal-mode watcher first surfaces one stale wake, then applies that same cadence to an unchanged `paused:` or durable `captain-held` endpoint; the pause classification itself is recovered only when the backend confidently reports its agent dead.
In a home with `config/control-park-stale-bound`, an endpoint that `bin/fm-control.sh exit` stopped on purpose is the exception: its park record replaces that alarm, and every stale sighting plus its `idle-with-open-work` probe, with a recheck once per `FM_PAUSE_RESURFACE_SECS` until a spawn, relaunch, or teardown drops the record ([configuration.md](configuration.md#control-park-stale-alarm-bound-configcontrol-park-stale-bound), [`agent-control.md`](agent-control.md)).
Live or inconclusive liveness remains fail-open at that initial surface, so a worker genuinely waiting on a decision is never silenced.
Its later sights are still held to that same bounded cadence rather than re-alarming on every pane-hash change, because the throttle is keyed to the declaration and not to the pane an idle parked worker keeps ticking.
A home that creates `config/paused-recheck-silent` also lets each later recheck of an unchanged `paused:` declaration pass without a wake while its agent is confirmed alive and no decision is open; [configuration.md](configuration.md#silent-paused-rechecks-configpaused-recheck-silent) owns that opt-in.
A secondmate's endpoint liveness is still never read at all; a mate is admitted to that same cadence only to serve a declared wait's bounded re-surface, so a forgotten pause or captain hold on a mate cannot rot invisibly.
The emitted [OMP supervision protocol](supervision-protocols/omp.md) owns the bounded home-watcher-beacon rule for quiet secondmate endpoints, and [remote route liveness](remote-secondmates.md#liveness) owns how conclusive probes, inconclusive probes, and the sustained-unreachable episode drive stale detection.
Its initial normal-mode status signal still surfaces through the no-verb path, while away mode self-handles that routine signal and owns the later recheck.
Fresh stale panes use the same current-state read before trusting the status log, so an active run or a proven busy worker outranks an old captain-relevant status-log line left behind before validation.
No-change heartbeats are also benign.
Absorbed wakes advance their suppression markers, log to `state/.watch-triage.log`, and keep the watcher blocking without a queue record or LLM turn.
Each `fm-wake-drain.sh` presentation runs the same liveness guard as the supervision scripts, so a lapsed watcher chain surfaces even on a turn that only handles queued wakes.
Routine watcher polling, supervision no-ops, elapsed waiting time, and absorbed benign wakes stay silent.
A declared external wait trades that silence for one bounded recheck per pause window, so a forgotten pause cannot remain invisible indefinitely.
Crew status files are append-only wake-event logs, not current-state fields.
The watcher classifies every newly appended span so a captain-relevant `needs-decision`, `blocked`, `done`, or `failed` event remains actionable even when a later routine line is appended in the same span.
Because of that, a per-wake read of only the latest line can bury an earlier still-open `needs-decision`/`blocked` under later unrelated appends; `fm-wake-drain.sh` prints a separate, fleet-wide OPEN DECISIONS section on every presentation (including the empty-queue path session-start relies on), whose status-log rows use `fm-classify-lib.sh`'s cursor-backed incremental scan and authoritative `status_open_decisions` fold semantics so the buried decision keeps surfacing until it is explicitly resolved while each presentation folds only new status-log appends.
The section also consumes the backlog review report owned by [captain-hold-lifecycle.md](captain-hold-lifecycle.md#structured-read-surfaces).
The drain coordinates that fold and its annotations through a locked fleet-wide snapshot whose `.status-presentation-cursor` manifest records each status file's identity, last-presented byte offset, and the separate backstop delivered-frontier offset.
A queued signal annotation prints every status line still unread at that cursor, while the fleet-wide UNREAD STATUS section prints `note:` lines and reserved-key pending-reply resolutions once even on an empty-queue drain because those verbs never enter the OPEN DECISIONS fold.
A failed read, output, or concurrent-replacement check prevents the snapshot cursor from advancing across uncertain bytes, and teardown retires a task's manifest row before that task ID can be reused.
On the main actor, the same drain adds a bounded STATUS OUTCOME BACKSTOP for every captain-facing event still lacking a delivery receipt; the completion-delivery contract, including its delivered-frontier cursor and receipt command, is owned by [omp-supervision-branch.md](omp-supervision-branch.md#completion-delivery-contract).
The explicit resolution is written by the actor that answers, not the busy worker: for a key still owned by the status ledger, `fm-send`'s `--resolve-key` appends the closing `resolved` line to this home's own copy at answer time, while a transferred key feeds the durable captain hold's keyed-answer intake (the hold lifecycle owns that path), and both cover crewmates, local secondmates, and remote secondmates identically because a remote mate's escalations reach the local ledgers through parent-replies ingest and only the answer message itself crosses the transport.
Any direct or historical annotation prints every status line unread at the presentation cursor instead of replaying only the latest line.
`bin/fm-crew-state.sh <id>` is the cheap current-state read for an actionable heartbeat review: it attributes an active or terminal no-mistakes run under the shared run-attribution contract, then keeps that run-step authoritative even if the pane has closed.
[`bin/fm-nm-run-lib.sh`](../bin/fm-nm-run-lib.sh)'s header owns the exact branch, head, pipeline-custody, and newest-first attribution rules, including the one exemption that binds an active pipeline-owned run whose lane head is not yet a git object in the task worktree.
During no-mistakes' `ci` monitor phase, it also reads the full ci step log because `axi status` reports both "still waiting on checks" and "checks green, waiting on merge" as `ci,running`.
The most recent recognized ci log marker wins, so checks-green monitoring reports done, naming the run's PR URL, while a later failed-check, checks-running, or issue marker returns the crew to working; a base-branch timeout re-arm is not a marker because it leaves readiness unchanged, and a marker reporting no CI checks reads working because nothing has verified the PR.
Only when no matching run exists does it consult semantic busy state; exact busy reports working, exact idle permits fallback to a status-log event whose verb maps to a recognized run-state, and unknown or a dead pane stays unknown instead of trusting a stale log.
Decision-only events such as `resolved` never become current state or leak their prose into the current-state detail.
In that status-log fallback, a declared external wait reports the distinct `paused` state with its reason.
The semantic branch reports working only on an exact busy verdict and names the source that produced it; an unknown verdict never becomes working, never permits the status-log fallback, and never becomes a silent idle.
For whole-fleet read-only review, `bin/fm-fleet-snapshot.sh --json` emits schema `fm-fleet-snapshot.v1` from the backlog, task metadata, current crew state, endpoint probes, PR/report pointers, scout reports, bounded current summaries from registered secondmate homes, and secondmate return-channel guidance.
`bin/fm-fleet-view.sh` renders that snapshot as Markdown for humans, while `bin/fm-bearings-snapshot.sh` provides the bounded bearings projection, so both views consume one structured contract instead of reparsing raw fleet files.
The [snapshot script header](../bin/fm-fleet-snapshot.sh) owns the JSON contract and the home summary's inventory checks.
A done ship awaiting PR or local branch landing stays in flight in the home summary rather than reading as a terminal-in-flight inventory contradiction; the snapshot script header owns the exact landing-evidence rules.

### Registered secondmate current state

A registered secondmate's validated home is the authority for bearings current state because it owns the child metadata inventory, each child's current-state result, endpoint observations, backlog holds and dependencies, keyed unresolved decisions, and recent Done baseline.
The original cross-home projection instead treated the secondmate agent as an ordinary parent task, so an idle secondmate's `fm-crew-state` fallback selected the latest append-only parent status event even when structured state in the registered home contradicted it.
The parent-status contract also required explicit keyed resolution for decisions and blockers but not for a material `working` phase, so a start event could remain unsuperseded after the corresponding home backlog had moved the work to Done.
Generated secondmate charters reject generic receipt or start acknowledgements, key only supervisor-actionable material phase reports, and close an opened phase with a same-key later state or `resolved` event, while the structured home remains authoritative even if that closure is missing.
Cross-home reads validate the seeded identity and operational-directory boundaries, use per-home time and output bounds, and classify unavailable or malformed structured state as unknown rather than reviving a parent event as current work; inventory mismatches remain a distinct partial-trust invalidity instead.
When only an owned child's current classification is unavailable, the home classification stays unknown while independently trustworthy structured decisions, holds, queued and landed records, endpoint identities, counts, and provenance remain available.
Backlog-vs-metadata inventory mismatches (`orphan_in_flight`, `unowned_current`, and `terminal_in_flight`) likewise retain the home's own classification and independently trustworthy structured surfaces with partial trust, while an untrustworthy backlog or any other strict invalidity discards those child-derived surfaces.
If child metadata outlives its In flight backlog record, an existing queued or landed backlog record remains authoritative, while a child contributes only a parked, paused, or blocked hold when no current backlog row supersedes it; unknown or other unsafe child states keep the summary invalid.
An open decision from such stale metadata remains visible when no current backlog row supersedes that child, and the portable regression coverage lives in [`fm-bearings-snapshot.test.sh`](../tests/fm-bearings-snapshot.test.sh).
A bounded direct-report terminal tail can help diagnose a mismatch by showing that historical parent wording is still visible, but it is untrusted supplemental evidence because scrollback, prompts, copied output, idle shells, and agent prose are not durable state.
The snapshot strips control sequences, retains only capture metadata and literal event-corroboration flags, and never lets terminal evidence override a valid structured classification.
The default path remains local-only; live GitHub enrichment exists only behind the bearings `--include-prs` opt-in.
Optional X mode integrates with the watcher only after explicit opt-in; [configuration.md](configuration.md#x-mode-env) owns its generated-artifact and dispatch mechanics.
The sibling local Communication Officer bridge is a separate opt-in that uses the same watcher identity-shim pattern without the hosted relay; [configuration.md](configuration.md#local-communication-officer-bridge-configext-bridge) owns its generated artifacts.

The trusted-local orchestrator inbox is a smaller ingress for agents, humans, and scheduled jobs that already have filesystem access to the Firstmate home.
`bin/fm-inbox.sh note` publishes a mode-0600 record under `state/inbox/` and its one `check` row while holding the wake-queue lock; list, drain, acknowledgement, and status remain local and network-free.
Acknowledgement holds that same lock while moving the note to `state/inbox/handled/` and consuming every matching `inbox-<id>` wake row, so note acknowledgement leaves no replayable doorbell.
Handled notes move to `state/inbox/handled/`, while a failed wake append deliberately leaves the note durable for recovery.
A known ingress gap dates from 2026-09-20: two captain notes stayed durable but unpresented, the wake-queue trace showed no `inbox-*` rows, and the enqueue-versus-presentation cause is under diagnosis.
Until that cause is closed, note durability does not by itself guarantee presentation, because presentation depends on the wake queue and no watcher-side scan of unacknowledged `state/inbox/` notes exists yet.
The never-miss backstop that would surface such notes within one supervision heartbeat is tracked separately as task `fm-inbox-never-miss-backstop`.
By default this path carries no sender authentication, authority grant, or reply behavior.
An optional versioned note envelope may bind an immutable correlation id and an [approved Hermes reply target](configuration.md#trusted-local-inbox-results-configinbox-result-targets).
`bin/fm-inbox-result.sh` persists one immutable terminal result under `state/inbox-results/` before an explicit adapter can run; its posting, failure, and receipt records expose pending, failed/ambiguous, and delivered state across restarts.
The shipped Hermes adapter delegates only to `hermes send`, so platform credentials and transport remain owned by Hermes rather than a second remote client in Firstmate. A receipt suppresses replay, a definite no-send may be retried, and an ambiguous send remains closed until an operator verifies the destination and confirms retry.
Reply authorization is rechecked at delivery, artifact paths reject symlinks, and unlinked legacy notes retain their plain-text format. This trusted-local result seam still complements rather than replaces the authenticated Communication Officer bridge, whose allowlisting, authority, audit, correlation, and receipt contracts are unchanged.
The note is the doorbell; a referenced file is the brief; the result envelope is the receipt.

At session start, `bin/fm-session-start.sh` emits exactly one primary-harness supervision block rendered by `bin/fm-supervision-instructions.sh` from `docs/supervision-protocols/`.
That block owns the live wait shape for the running primary harness: Claude's Stop `asyncRewake` hook owns tokenless re-arm cycles, Grok uses background-notify cycles, Codex uses bounded foreground checkpoints, Pi and pi-signed use the same two tracked Pi extensions, OMP uses its native `.omp` primary extension, and OpenCode uses its TUI plugin.
`bin/fm-watch-arm.sh` remains the verified arm wrapper for protocols that call it; it forks the watcher as a tracked child, verifies it is genuinely alive with a fresh liveness beacon, and prints an honest `started`, `attached`, or nonzero `FAILED` status.
[`watcher-continuity.md`](watcher-continuity.md#arm-layer-cycle-contract) owns the arm layer's successor, terminal-delivery, re-arm recovery, and typed clean-close failure contract.
The arm layer records one bounded lifecycle row per observed cycle in `state/.watch-cycle-exits.log`; `state/.watch-triage.log` remains exclusively the absorbed-wake debug log.
Pi, OMP, and OpenCode verify session-lock ownership and launch one singleton successor from their child-close handlers before delivering an actionable wake prompt, with bounded exponential retry for failed restoration.
Claude's `bin/fm-claude-stop-autoarm.sh` hook fires on every Stop and, when the home is eligible and still needs supervision, claims one home-scoped cycle, foregrounds the arm wrapper, and translates actionable closes into exit-2 rewakes.
It suppresses failed-looking closes when the same identity-matched watcher is healthy, retries genuine failures within a bound, and coordinates exhausted failure episodes with the Claude turn-end guard as documented in [`turnend-guard.md`](turnend-guard.md).
[`watcher-continuity.md`](watcher-continuity.md) owns Claude's residual active-turn coverage and watcher-status command-gating boundary.
The existing turn-end guard remains the final backstop for all six harness-engine protocols, with pi-signed sharing Pi's protocol, OMP using native blocking `session_stop`, and the `--claude` mode cooperating with the auto-arm claim.
Its `--restart` mode signals only the watcher recorded in the current home's `state/.watch.lock`, so restarting one home cannot kill sibling secondmate watchers.
A pull-based guard (`bin/fm-guard.sh`) warns through supervision tool output if the primary checkout is tangled, if work, process-event sources, or X-mode relay polling has an unhealthy model-aware supervision verdict, or if queued wakes are waiting for the calling actor itself to drain; [`omp-supervision-branch.md`](omp-supervision-branch.md#per-actor-acknowledgement) owns the guard's per-actor counting, the advisory main gets for rows a live branch grant holds, and main's retirement of queue rows no actor could ever present or acknowledge.
The drain script calls that guard after presenting the queue; records remain durable until the exact generation-bound acknowledgement printed by the drain succeeds after handling; [`watcher-continuity.md`](watcher-continuity.md#presented-rows-awaiting-acknowledgement) owns how the guard reports presented rows awaiting that acknowledgement.
It leads with a prominent bordered tangle banner, while `bin/fm-guard.sh` owns the watcher-down banner and reminder policy so repeated guarded commands stay noisy without reprinting the full banner in the same episode.
On every verified primary harness, tracked hook integration gives the primary session a push-based backstop: when work, a process-event source, or X-mode relay polling needs supervision and no identity-matched watcher lock with a fresh beacon is live, direct Stop hooks block and passive turn-end hooks force one bounded follow-up.
The guard covers the main primary and genuinely marked secondmate homes, exempts child crewmate/scout worktrees, is loop-safe per harness, and is documented in [turnend-guard.md](turnend-guard.md).
Worker identity is a launch-boundary property rather than a path property: `bin/fm-spawn.sh` stamps `FM_TASK_ID` on every non-secondmate launch, the shared primary-scope predicate and every mutating firstmate lifecycle command (session start, wake drain, watcher arm, watcher) refuse that environment, and spawn refuses to place an ordinary task in a worktree still carrying `.fm-secondmate-home` markers, so a reused Treehouse slot's leftover secondmate residue can never turn a task worker into a home owner.

A presence-gated sub-supervisor (`bin/fm-supervise-daemon.sh`) extends this for walk-away supervision: the `/afk` skill starts it through the tracked foreground helper `bin/fm-afk-start.sh`, after which the watcher reverts to daemon-managed one-shot mode and the daemon self-handles routine wakes in bash.
The watcher and daemon share `bin/fm-classify-lib.sh` for captain-relevant status verbs, declared-external-wait vocabulary, and status-scan primitives.
Terminal verbs remain captain-relevant, while a nonterminal progress verb cannot become terminal merely because its prose contains a legacy free-text token such as `merged`; bare legacy free-text lines remain compatible.
The always-on watcher also uses that library's absorb classification on no-verb signals and first-sighting stale panes before status-log terminality is trusted, while the daemon maintains distinct wedge, declared-pause, and remote-owner recheck cadences.
In away mode, seen-status dedupe does not clear possible-wedge aging for nonterminal progress, so housekeeping still re-escalates an unchanged idle pane at the configured bound.
Away-mode housekeeping has no worktree-write deferral of its own, so while `state/.afk` exists a quiet crew that is writing its own worktree still escalates as a possible wedge at that bound.
The AFK-specific stale and captain-held recovery contract, including local liveness gates, remote owner rechecks, and duplicate-notification suppression, is owned by [the AFK skill](../.agents/skills/afk/SKILL.md#classification-policy).
The daemon escalates captain-relevant events, plus bounded rechecks for a declared pause or a stale remote-owner result including unresolved remote captain-held recovery, as one batched, single-line digest using the canonical `away-supervisor` kind from `bin/fm-operational-input.sh` so firstmate can distinguish it structurally from real messages.
Its supervisor injection path supports tmux and herdr panes, with `FM_SUPERVISOR_BACKEND` and `FM_SUPERVISOR_TARGET` resolved independently from the task-spawn backend.
Pane existence, busy checks, composer checks, capture, and verified submit route through `bin/fm-backend.sh`: tmux keeps the same submit core used by the tmux send backend, while herdr, for a Claude pane or an idle OMP away-mode supervisor, types only into a verified-empty composer and withholds Enter until that composer provably holds the typed payload, and then prefers native agent-state confirmation with its ANSI-aware structural composer classifier as the fallback signal.
The retries-exhausted queued-Enter decision is owned by `fm_composer_queued_enter_verdict` in `bin/fm-composer-lib.sh`; tmux supplies its established non-OMP busy signal, while herdr invokes the policy only for OMP.
OMP's busy-submit decision remains backend-specific and fails closed outside its narrow queued verdict; the [tmux](tmux-backend.md#current-behavior-and-safety) and [Herdr](herdr-backend.md#current-transport-behavior) guides own the current contracts.
Composer-content classification has one shared owner, `bin/fm-composer-lib.sh`, used by tmux, herdr, Orca, and cmux after each adapter performs its own capture and composer-row recognition.
The daemon injects only into an affirmatively `empty` composer, so both `pending` and `unknown` defer and a bare dead-shell prompt cannot receive an escalation; the current boundary is in [Composer and injection safety](herdr-backend.md#composer-and-injection-safety).
Unsupported supervisor backends refuse at daemon startup.
Stalled escalation delivery writes `state/.subsuper-inject-wedged` and attempts a configured backend-independent active alert after `FM_MAX_DEFER_SECS` instead of silently deferring forever.
Each submit resolves to confirmed (`empty`/`empty-turnstart`/`busy-confirmed`), failed (`send-failed`/`turnstart-setup-failed`, provably unaccepted and retryable), or indeterminate (typed into the pane but unconfirmed); an indeterminate payload is recorded verbatim in `state/.subsuper-inject-accepted` and its covered items in `state/.subsuper-inject-unconfirmed`, so no retry ever re-types an accepted payload identically while later items still flush and the covered items stay buffered for the wedge alarm and return catch-up.
On an unmarked return, `bin/fm-afk-return.sh` owns ordered shutdown, durable catch-up evidence, and the fail-closed gate that keeps ordinary work behind every live firstmate-actionable blocker.
Ordinary local task steering uses a durable sequenced record under `state/<id>.inbox/`; the endpoint receives only a constant doorbell, and the worker acknowledges action by moving the record into `handled/`.
`bin/fm-task-inbox-lib.sh` owns the record, sequence, doorbell, acknowledgement layout, and watcher retry ladder.
The doorbell line is a shell no-op and is never typed into an endpoint classified as dead or missing; that record surfaces once for recovery instead of walking the re-ring ladder (`bin/fm-task-inbox-lib.sh` header).
For an OMP worker the loaded extension delivers the doorbell through `sendMessage` and claims it delivered when a `turn_start`/`agent_start` proves a turn opened while the request was parked; the generated worker forwards its own correlated `turn_start`/`turn_end` events to the doorbell, which keeps the doorbell off a second `omp.on` subscription while preserving turn proof and closing stale turn state.
The doorbell holds one process-global owner per ready-marker path: OMP runs a native subagent's child session inside the worker's own OS process and binds the extension again there, so only the first instance to activate may watch, consume, publish readiness, or retire the marker, a duplicate instance stays inert, and release is tied to that owning instance rather than to the process id, which lets a later owner take over after it retires.
The generated OMP extension publishes `.omp-ready` only after the doorbell activates; activation or drain failure retires `.omp-doorbell-ready` and durably journals the reason in `.omp-doorbell-failed`, while `fm-spawn.sh` bounded-waits for readiness and `fm-send.sh` names the missing marker or failure journal when refusing native delivery.
When the runtime downgrades `triggerTurn` to append-only, the extension re-drives the instruction through `sendUserMessage` only after its bounded grace expires without any turn opening; the re-drive is itself only a request, so a nonthrowing return is never a receipt - the entry re-parks for one more bounded proof window and leaves a durable `.unproven` marker when no turn opens, allowing the next ring to publish a fresh pending request (`.omp/extensions/lib/fm-task-inbox-doorbell.ts`).
Consumed OMP delivery receipts retire as durable `.pending.acked` tombstones, so later rings report delivery without republishing or sending another doorbell; the requests directory is generation-scoped and reset with the task lifecycle.
Before either stale wake publishes, `bin/fm-stall-recovery.sh` runs a custody-checked bounded auto-recovery: it re-proves the record is still the oldest unhandled instruction and classifies the endpoint. A live endpoint always escalates - recovery never interrupts, exits, or relaunches a session that exists - while a positively absent endpoint (dead or missing) may relaunch after proving a clean non-run crew-state and the durable `fm-<id>` Treehouse lease, re-proving the whole chain inside fm-control's lifecycle lock immediately before `fm-control.sh relaunch`. The absent-endpoint path needs no busy-state proof: there is no live worker to interrupt.
Uncommitted changes and unpushed commits are deliberately preserved rather than treated as blockers: the relaunch inherits the same worktree, branch, and commits untouched.
The verdict is `recovered` when the record was already handled, `deferred` when the relaunch just published (the episode stays pending until the record is handled or the reset ladder re-escalates), and `escalate` for every unprovable or unsafe shape - including every live endpoint - which keeps the ordinary stale wake with the helper's reason appended.
One automatic relaunch per stalled record on the absent-endpoint path is bounded by `state/<id>.inbox/.recovery-attempts`: the bound is per-record, so a well-formed marker naming a record that was since handled is replaced atomically and the new oldest record starts its own count at zero, while an observed empty inbox clears the marker entirely.
An OMP relaunch also retires the prior generation's `request.*` doorbell receipts after every refusal gate and immediately before the replacement launch, so a stale `.acked` tombstone cannot suppress the new incarnation's doorbell.
An OMP worker is reached only through its task-bound native receive adapter, never the composer, because an already-streaming session cannot be steered through editable terminal text; `fm-send.sh` reports one bounded outcome per steer - native receipt, a named durable native queue entry, or an explicit refusal - each binding the exact session and message.
Normal local metadata publication, the Orca abort-recovery publication, inbox enqueue revalidation and record publication, and teardown share the per-task metadata lifecycle lock so endpoint birth, delivery, and retirement cannot cross.
The remote-secondmate publisher stays outside `fm_meta_lock_path` on purpose and is serialized against retirement by the secondmate registry lock instead, which the remote teardown path acquires after the per-task metadata lock and holds across removing the route and retiring the metadata, so publication cannot interleave with the retirement body or survive a completed retirement, while any publication landing between teardown's metadata-lock acquisition and its retirement body is retired by that body after teardown re-reads the metadata fresh under the registry lock.
`fm-send.sh` owns the local selector that keeps slash commands and Codex dollar invocations typed while routing other task text through the inbox, plus enqueue-time decision closure.
On the typed plane, `fm-send.sh` retains popup settle, OMP and Hermes post-submit turn-start checks, and supervised recovery; a busy OMP submit with no native session event is unproven delivery, not success.
Successful typed text sends then receive the existing `FM_SEND_SETTLE` pause so immediate peeks catch the receiving turn, while the sub-supervisor uses only the shared submit core and pays neither fm-send-only step.

## Busy state is semantic, per adapter

`bin/fm-busy-lib.sh` is the single owner of what "this worker is busy" means, and `bin/fm-busy-event.sh` is the only writer of the per-task records it reads.
Every classification returns a verdict of busy, idle, unknown, or dead together with the source that produced it, so a consumer or a diagnostic can never confuse semantic state with a fallback.

Each converted adapter reports its own lifecycle through the strongest verified source the vendor exposes; the [harness adapter facts](../.agents/skills/harness-adapters/SKILL.md) name each harness's semantic source.
Kimi behind Pi inherits Pi's lifecycle.
Codex and standalone Kimi classify unknown behind explicit probes until a semantic source is live-verified for them, while the Hermes and Grok rendered sources are isolated by exact harness identity.
Hermes' bridged lifecycle record outranks its rendered footer in both directions - a trusted busy beats a rendered ready row and a trusted idle beats a lagging rendered busy row - and the rendered tail is read only when no valid record exists, so neither a steer nor a `C-c` interrupt is gated on a stale screen.

Missing, malformed, stale, untrusted, or unverified semantic state is unknown, never idle, and unknown is never promoted to busy either.
Ordinary task-state consumers act only on an exact busy verdict, so an unreadable worker surfaces for a closer look instead of being absorbed as still-working or written off as finished.
Endpoint death is the only process-level override and yields dead; child processes, CPU, process sleep state, and marker modification times are not state signals.
Per-generation `state/<id>.turn-ended.<spawn_gen>` files remain wake notifications, not current state; the consumer accepts only the live generation.

Each record is bound to an incarnation token minted when the task's wiring is armed, so a mismatched event is rejected and a mismatched record classifies as unknown.
Once a worker has stopped, the lifecycle paths use `fm_busy_retire_incarnation` to retire the semantic record and its sidecar and clear `busy_gen` from metadata before reporting a successful exit or publishing a replacement.
The helper checks the recorded spawn generation under the metadata lock so an operation targeting an old incarnation cannot clear a successor's metadata, and a retry can finish cleanup when the sidecar is already gone.
The writer waits for a contended lock to reach the reclaim age within its monotonic deadline, so a fresh orphan can be reclaimed during the first retirement attempt.
The [writer's lock implementation](../bin/fm-busy-event.sh) owns the timing mechanics, and [the busy-state regression](../tests/fm-busy-state.test.sh) exercises the wait and timeout.
Three other rendered-text readers deliberately remain outside this contract because they answer delivery questions: the submit acknowledgement and away-mode supervisor-pane busy guard in `bin/fm-tmux-lib.sh`, and the secondmate delivery-confirmation observation in `bin/fm-pending-reply-lib.sh`.
All are harness-scoped rather than a global pattern union, and none is a recorded worker state source.

## Harness identity and the Pi-compatible family

`omp` is a durable harness identity in its own right, not an alias for `pi`.
`bin/fm-pi-compatible-runtimes` owns the closed `pi|omp` allowlist for mechanics proven compatible, while detection, native extension entry points, lifecycle events, TUI behavior, skill invocation, and recovery remain thin runtime-specific adapters.
No executable-name pattern, similar flag surface, or shared model provider can add a runtime to that family.
`bin/fm-omp-capabilities.sh` owns the selected OMP executable's launch and recovery capability checks before endpoint publication, and selection never falls back to Pi or another harness.
The distinct OMP recovery identity and supported canonical-path contract are owned by [the tmux backend guide](tmux-backend.md#current-behavior-and-safety).
OMP workers, scouts, and secondmates preserve `harness=omp`; the primary uses OMP's blocking `session_stop` and native extension discovery instead of Pi event semantics.
The complete OMP lifecycle is verified only on tmux and Herdr.
Zellij lacks the structural/native OMP submission and recovery proofs, while Orca and cmux also lack secondmate support, so `fm-spawn.sh` rejects OMP on all three before runtime checks or endpoint creation.
Current operator facts live in [`harness-adapters`](../.agents/skills/harness-adapters/SKILL.md), and dated evidence lives in [`verification/runtime-backends.md`](verification/runtime-backends.md) and [`verification/supervision.md`](verification/supervision.md).

## Runtime session backends

The runtime backend is the session-provider layer below firstmate's scripts.
It owns task endpoint creation, bounded capture, text/key sends, current-path reads for spawn-time worktree discovery when the backend does not create the worktree itself, live-window fallback lookup, agent-process liveness probes where verified, and endpoint teardown.
`bin/fm-backend.sh` centralizes backend selection, `state/<id>.meta` helpers, metadata-only cleanup identity validation, selector resolution, and operation dispatch; `bin/backends/tmux.sh` is the verified reference adapter ([`docs/tmux-backend.md`](tmux-backend.md)), and `bin/backends/herdr.sh` (P2), `bin/backends/zellij.sh` (P3), `bin/backends/orca.sh` (P4), and `bin/backends/cmux.sh` (P5) are experimental task-spawn adapters.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns new-spawn backend selection precedence and authorization.
Runtime auto-detection is innermost-first: `$TMUX` wins over `HERDR_ENV=1`, which wins over cmux's primary `CMUX_WORKSPACE_ID` marker and documented fallback signals; auto-detected herdr or cmux prints a one-time opt-out notice, auto-detected tmux stays silent, and zellij and orca are never auto-detected (only explicit selection).
Unknown backend names fail loudly.
For compatibility, default tmux tasks do not write `backend=tmux`; every reader treats a missing `backend=` field as `tmux`.
`fm-watch.sh` decides each window's busy state through the semantic contract above, which includes the harness-scoped Hermes and Grok rendered-tail sources.
Herdr's native `agent.get` verdict still participates, but for non-Devin harnesses it is only evidence of activity: a native `busy` is accepted when the task has no record of its own, while a native `idle` is not, because `agent.get` reports generation state and reads idle while a worker blocks on its own long-running foreground tool call.
Devin crewmates and scouts are the verified exception: their exact Herdr identity plus `agent_status` supplies both busy and idle lifecycle state.
Tmux, Zellij, Orca, and cmux expose no native busy primitive, so tasks on those backends use their adapter lifecycle record or an explicitly verified harness-scoped rendered source.
That poll loop is still the default event source for backends with no native push events, so this stays an extraction of the abstraction rather than a watcher rewrite.
For capable Herdr sessions, the same watcher replaces its terminal sleep with a bounded native event wait that immediately surfaces `blocked`; [Push events and polling fallback](herdr-backend.md#push-events-and-polling-fallback) owns the current mechanism and capability gates, while [runtime backend verification](verification/runtime-backends.md#native-blocked-event) owns the active evidence.
The deeper session-start agent-process liveness probe is separate from that busy-state poll: tmux and Herdr have verified classifiers for secondmate recovery, Zellij remains unverified, and Orca and cmux do not support secondmate spawns.
Herdr is experimental and can be selected explicitly or by runtime auto-detection: Treehouse remains its worktree provider, [`herdr-backend.md`](herdr-backend.md) owns current setup and safety limits, and [`verification/runtime-backends.md`](verification/runtime-backends.md#herdr) owns active empirical evidence.
Herdr uses one tab per task; [Watching and task containers](herdr-backend.md#watching-and-task-containers) owns launcher-bound workspace placement, the label-only fallback, and recovery scope.
Its default-on presentation projection may place one clean new task in a disposable workspace without changing endpoint authority or lifecycle ownership; [Presentation spaces](herdr-backend.md#presentation-spaces) owns that conditional design and its narrow home-local restored-shell cleanup at locked session start.
Zellij is experimental and selected only explicitly: Treehouse remains its worktree provider, [`zellij-backend.md`](zellij-backend.md) owns current setup and limits, and [`verification/runtime-backends.md`](verification/runtime-backends.md#zellij) owns active empirical evidence.
Zellij's container shape is simpler than herdr's: one shared `firstmate` session, one tab per task, with no per-home workspace split; visible tab titles are scoped by the active home label plus a short hash of the resolved `FM_ROOT` path.
Orca is experimental and selected only explicitly: Orca owns both worktree and terminal lifecycle, records `orca_worktree_id=` and `terminal=`, and removes worktrees through `orca worktree rm` only after the usual firstmate teardown checks pass.
[`orca-backend.md`](orca-backend.md) owns current behavior and limitations, while [`verification/runtime-backends.md`](verification/runtime-backends.md#orca) owns active smoke evidence.
cmux is experimental, GUI-first, macOS-only, and can be selected explicitly or by runtime auto-detection from its primary `CMUX_WORKSPACE_ID` marker plus documented fallback signals: Treehouse remains its worktree provider, [`cmux-backend.md`](cmux-backend.md) owns current setup and limits, and [`verification/runtime-backends.md`](verification/runtime-backends.md#cmux) owns active source and live evidence.
cmux's container shape is one workspace per task with one surface, no per-home container split; workspace titles are scoped by the active home label plus a short hash of the resolved `FM_ROOT` path, and `--secondmate` spawns are refused, mirroring Orca.
Codex App support is recorded in `docs/codex-app-backend.md`; it is not selectable as a runtime backend.

## Worktrees, not branches in your checkout

Crewmates never intentionally touch your project clone; [treehouse](https://github.com/kunchenguid/treehouse) pools clean worktrees for tmux, herdr, zellij, and cmux tasks, while Orca creates its own worktrees for `backend=orca`.
For ship and scout work, `fm-spawn.sh` refuses to launch unless the resolved task path is a real git worktree root that is distinct from the project primary checkout.
`fm-spawn.sh` also owns the base-freshness boundary for every ship and scout in a pooled Treehouse worktree: by default, no worker starts from that worktree until it matches the fetched tip of origin's resolved default branch; a local-only ship may instead pass `--accepted-local-base` naming the current local default-branch tip, which is used without fetching or publishing it; any unsafe or unverifiable base stops the spawn.
Treehouse exposes no pre-reset hook, so Firstmate rejects non-ancestor slots through its guarded Git path and independently inspects append-only reflog transitions after non-interactive acquisition; every caller is withheld from the acquired path until that check passes, while a bypass is contained by preserving the lease for manual inspection.
The headers in `bin/fm-treehouse-get.sh`, `bin/treehouse-git-guard/git`, and `bin/fm-pool-lib.sh` own the exact acquisition, ancestry, and shared clean-slot contracts.
`bin/fm-treehouse-root-lib.sh` is the single owner of RunPod Treehouse-root parsing, physical containment, and idempotent managed-directory creation across boot, remote work, pool, command, and Git-guard callers.
`fm-spawn.sh` then revalidates that the acquired slot is clean and fast-forwardable before launch, and [`tests/fm-spawn-pool-base-freshen.test.sh`](../tests/fm-spawn-pool-base-freshen.test.sh) owns the portable regression coverage.
Every ship and scout launch also carries a per-copy pre-push guard: `bin/fm-prepush-guard.sh` installs a private hooks directory under the task's `/tmp/fm-<id>` root, so pushes from the worker's process tree that target `main`, `master`, or the repository's resolved default branch are refused while task-branch pushes and unrelated repositories pass through.
The same guard refuses a history rewrite, a push to bitbucket.org, and a push to a branch the task did not create, each until `bin/fm-push-approve.sh` writes a single-use approval from the captain's recorded words; the two script headers own the exact rules and the marker format.
The guard writes nothing into repository config or shared hook locations, so sibling worktrees are untouched, and `bin/fm-teardown.sh`'s task-temp removal retires it with the task; it is an accident guard with a documented `git push --no-verify` bypass for captain-authorized default-branch pushes, not a security boundary, and [`tests/fm-prepush-guard.test.sh`](../tests/fm-prepush-guard.test.sh) owns the portable regression coverage.
In front of the guard sits the agent-trailer strip: `bin/fm-git-strip-ai-trailers.sh` installs `state/<id>.git-hooks`, and the launch command appends git's `core.hooksPath` pointing there to the inherited command-scope `GIT_CONFIG_*` block without replacing its entries.
Its `commit-msg` removes the AI co-author and generated-by lines its header lists before git writes the commit object, and every hook name chains through the guard to the repository's own hooks, so project hooks and a local bare remote's receive hooks still run; teardown removes the directory, and [`tests/fm-git-strip-ai-trailers.test.sh`](../tests/fm-git-strip-ai-trailers.test.sh) owns the strip and chaining coverage.
A ship task in `no-mistakes` mode additionally carries a per-worker PR guard: `bin/fm-nm-pr-guard.sh` installs task-private `gh` and `gh-axi` wrappers, first on the worker's PATH, and the launch command arms them with `FM_NM_PR_GUARD=1`, so a worker-initiated `pr create` (or an `api` POST to a repository's pulls endpoint) is refused with one line pointing at the No-Mistakes pipeline instead of creating a PR no run can ever prove.
No-Mistakes creating that PR itself is unaffected: the pipeline runs from its own daemon process tree, which carries neither the marker nor the wrapper directory, and an unarmed wrapper executes the real tool.
The wrappers are an accident guard too - an absolute path, another API client, a login shell that rewrites PATH ahead of the wrapper directory, or a cleared marker bypasses them - so `bin/fm-watch.sh`'s `nm_pr_unguarded_tick` detects an open PR without a branch run and raises one durable `check:` wake naming the task and PR.
The [`fm-watch.sh` comments](../bin/fm-watch.sh) own scan eligibility, inconclusive-read handling, and notification reset rules; the scan shares the existing [`FM_CHECK_INTERVAL`](configuration.md#environment-variables) cadence.
[`tests/fm-nm-pr-guard.test.sh`](../tests/fm-nm-pr-guard.test.sh) and [`tests/fm-nm-pr-unguarded.test.sh`](../tests/fm-nm-pr-unguarded.test.sh) own the portable regression coverage.
Before OMP reuses a pooled task worktree, `bin/fm-omp-process-lib.sh` clears prior runtime markers only after both recorded owners are proven absent; live or unverifiable ownership preserves the lease and stops the spawn.

The firstmate repo has one extra exposure because it can dispatch crewmates to work on itself.
Its operating checkout (`FM_ROOT`) and the disposable crewmate worktrees are all linked git worktrees of the same repository, so the valid discriminator is branch state, not whether the checkout is linked.
The primary checkout is healthy on its default branch, and linked worktrees or secondmate homes are healthy at detached HEAD.
Only a named non-default branch checked out in `FM_ROOT` is a worktree tangle.

`fm-tangle-lib.sh` resolves the default branch from `origin/HEAD`, then local `main` or `master`, and classifies that named non-default primary branch as the tangle.
`fm-guard.sh` prints the repair command on the next mutable fleet action, while `bin/fm-session-start.sh` reports the same condition through bootstrap as a `TANGLE:` line at session start.
If another live session holds the fleet lock, both surfaces keep the alarm but switch to read-only wording with no repair command.
Ship briefs also tell the crewmate to verify `pwd -P` and `git rev-parse --show-toplevel` before creating `fm/<id>`, then stop with a blocked status if it landed in the primary checkout.

## No-mistakes gate authority boundary

Firstmate's own no-mistakes gate runs agents inside a checkout that also contains the fleet-captain identity in `AGENTS.md`, so gate execution needs an authority boundary separate from ordinary crewmate worktree isolation.
The tracked `.no-mistakes.yaml` sets `disable_project_settings: true`; no-mistakes honors that setting only from the trusted default-branch copy, so a pushed branch cannot enable its own project instructions during validation.
Independently, `fm-spawn.sh`, `fm-send.sh`, and `fm-teardown.sh` source `bin/fm-gate-refuse-lib.sh` and exit with status 3 before fleet mutation when the gate environment marker is present or the current checkout matches the default no-mistakes gate-repository topology.
A normal primary checkout or crewmate worktree has neither signal and remains unaffected.
The helper's header owns the exact signal detection, relocated-home limitation, test-harness bypass, and relationship to no-mistakes' HEAD-continuity guard.

## Two task shapes

Ship tasks change projects and ship by project mode (`no-mistakes`, `direct-PR`, or `local-only`); scout tasks leave standalone investigation reports at `data/<id>/report.md` and never push.
The intake and authority contract in `AGENTS.md` owns when separate scout research is warranted.

## Dispatch profiles

Crewmate and scout dispatch can stay on the static crewmate harness resolved by `config/crew-harness`, or it can use local dispatch profiles in `config/crew-dispatch.json`.
The dispatch file is intentionally judgment-based: firstmate reads the natural-language rules at intake, chooses the best matching rule, resolves profile arrays itself from current quota output under the `AGENTS.md` section 4 intake boundary and the `quota-array-dispatch` selection procedure, and passes the resolved concrete launch axes defined by [`docs/configuration.md`](configuration.md#crew-dispatch-profiles-configcrew-dispatchjson) to `fm-spawn.sh`.
The shell scripts validate the JSON shape and verified harness/effort combinations, but they do not parse task intent, match natural-language rules, or own array selection.
The session-start bootstrap step keeps valid dispatch configuration silent unless verbose facts are enabled and surfaces a concise invalid-config line when validation fails.
When the file exists, `fm-spawn.sh` refuses crewmate and scout launches without an explicit harness, so `config/crew-harness` is only automatic when no dispatch profile file is active.
Secondmate launches are exempt because they resolve the secondmate harness and any optional secondmate model or effort tokens instead.
Unsupported effort values are still recorded in task meta when passed to `fm-spawn.sh`, but the launch template omits any effort flag that the selected harness does not accept.
That keeps spawn launch compatible across every verified crew harness, whose current set [`configuration.md`](configuration.md#crew-dispatch-profiles-configcrew-dispatchjson) owns, while preserving the requested profile for later audit.

## Optional secondmates

`data/secondmates.md` records persistent secondmates with natural-language scopes, project clone lists, and home paths.
A local route points directly at its home, while a remote route adds an SSH alias and remote Firstmate code root so the entire home and all of its child work stay on that host.
Remote placement pins the remote second-mate agent to Herdr while leaving the remote home's worker backend selection independent, and every non-doctor primary-to-remote `fm-on` command runs through the remote account's Firstmate-owned job worker rather than its SSH process or a Herdr pane.
[`remote-secondmates.md`](remote-secondmates.md) owns current setup, transport, relay, failure, and retirement behavior.
A remote host may optionally be an ephemeral rented pod instead of a permanent machine: `bin/fm-runpod.sh` owns that compute lifecycle beneath the unchanged remote mechanism, `bin/fm-runpod-lib.sh` is the cheap predicate that lets supervision, convergence, and delivery tell a recognized no-host lifecycle state from a broken route, and [`runpod-secondmates.md`](runpod-secondmates.md) owns the whole contract.
`fm-home-seed.sh` provisions a local isolated home, clones the listed PR-based projects into it, initializes newly cloned `no-mistakes` projects, copies the charter to `data/charter.md`, and `fm-spawn.sh --secondmate` launches it through the same session-provider and status-file path as any direct report.
`fm-remote-home-seed.sh` sends a bounded charter and origin manifest through the generic transport so the remote host clones and provisions its own home and projects.
For a domain whose subject is the firstmate repo itself, a deliberate `--no-projects` seed creates a project-less home whose crews take pooled worktrees of that repo instead of separate clones.
The signal cannot be mixed with project names or omitted accidentally, and a populated home cannot be converted in place; the full seed contract is in [configuration.md](configuration.md#secondmate-routes-datasecondmatesmd).
Herdr secondmate and child placement follows the launcher-binding contract in [Watching and task containers](herdr-backend.md#watching-and-task-containers).
When seeded with `-`, the home is a durable treehouse lease under the secondmate id, so it survives with no live process and is not recycled by later `treehouse get` or pruning.
Retirement or seed rollback returns the leased home; normal restart/recovery keeps it leased.
If returning the lease fails during teardown, firstmate leaves the route and home intact instead of hiding a still-held lease.
Seeding is transactional: if validation, cloning, initialization, or registry update fails, generated briefs, new homes, new project clones, and registry edits are rolled back.
`local-only` projects stay with the main first mate because they merge into the main local checkout instead of a remote-backed PR path.
The same project may appear in multiple secondmate homes when their scopes differ, such as issue triage versus feature development.
Secondmates are idle by default: after startup recovery reconciles only work already in their own home, an empty queue waits silently for routed tasks, and they never self-initiate surveys or audits.
When called with `FM_HOME=<this-firstmate-home>` or when `FM_HOME` is already set to the active firstmate home, metadata-routed `fm-send.sh` requests to a live `kind=secondmate` use the live-charter-compatible `from-firstmate` carrier owned by `bin/fm-operational-input.sh`, so the secondmate returns terse answers through status lines and detailed answers through docs plus status pointers instead of replying only in its own chat.
The parent guards every marked request against a missing correlated report without reading the secondmate conversation; `bin/fm-pending-reply-lib.sh` owns the correlation, recovery, escalation, and retention contract.
An escalation opens a reserved `pending-reply-<corr_id>` decision, and `fm-send.sh --resolve-key` closes that decision with the pending-reply owner vocabulary when the captain answers it.
Before escalating, the reconciliation tick checks the same-basename secondmate status file and restates an exact correlated resolution into the parent status log, preventing a delivered answer from becoming a false missed-reply escalation.
Explicit backend-target sends and direct human typing stay unmarked, so captain intervention in a secondmate pane remains conversational.
After seeding a secondmate, `fm-backlog-handoff.sh` validates the fleet-specific handoff, then atomically delegates already-judged in-scope queued item moves to `tasks-axi mv` so the domain queue starts in the right place.
Remote routes move that dependency-closed set into a non-dispatchable backlog-format outbox before transfer, then use an idempotent remote receive under the destination backlog's own lock.
The outbox is the complete retry record, so no two-phase journal or transport-level retry is needed.
Remote lifecycle reports travel in the other direction through a non-destructive cursor-anchored log reader and the existing process-event runner.
[`remote-secondmates.md`](remote-secondmates.md) owns the status-ingestion and correlation-resolution contract.
An unreachable remote host is unknown rather than dead, preserves its route and durable work, and is never failed over or relaunched locally.
Idle secondmate panes are healthy; teardown is explicit and refuses while the secondmate home has in-flight work unless the captain has approved discard with `--force`.

Secondmate homes converge conservatively to the primary's version and declared inherited local material at launch and during locked session start.
The [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md) owns the full guarded sync, propagation, nudge, and mid-session local-material push contract.

Secondmate agents can run on a different verified harness than crewmates.
[`configuration.md`](configuration.md#harness-support) owns secondmate profile configuration and override precedence, while [`secondmate-provisioning`](../.agents/skills/secondmate-provisioning/SKILL.md) owns quota-aware fallback, relaunch, and actual-profile metadata behavior.
`config/crew-harness` remains the crewmate harness and is inherited into secondmate homes.
`config/crew-dispatch.json` is inherited too; secondmates use the same natural-language dispatch profiles when spawning their own crewmates.
The [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md) owns the complete inherited-local-material allowlist and propagation contract.

The `data/secondmates.md` line contract is owned by the [`secondmate-provisioning` skill](../.agents/skills/secondmate-provisioning/SKILL.md#routing-table), and the secondmate environment variables are documented in [configuration.md](configuration.md).

## Delivery modes are explicit per task

`no-mistakes` tasks run the full validation pipeline, `direct-PR` tasks open PRs without that pipeline, and `local-only` tasks stay local until firstmate performs an approved fast-forward merge.
Each task's mode and `yolo` merge posture are firstmate's decision at intake.
At intake, the mode is passed explicitly to `bin/fm-brief.sh`, and both values are passed explicitly to fresh `bin/fm-spawn.sh` and `bin/fm-promote.sh` launches; ship relaunch recovery is defined by [`docs/agent-control.md`](agent-control.md).
A ship brief records its mode as a fixed machine-readable line and the spawn refuses to launch on a different one, so the worker's instructions and the recorded task delivery cannot diverge.
`data/projects.md` records each project's standing posture and optional `+yolo` merge flag as the captain's default and as context for that decision, including the conditional `no-mistakes-prod-only` policy; a ship spawn that drops below the registered rigor prints a deviation notice and continues.
`bin/fm-project-mode.sh` remains the one registry parser for the mechanical consumers that have no task in hand: fleet sync's `local-only` skip and home seeding's refusal and no-mistakes initialization.
Its `--has` query also answers the registry's restricting switches for the brief, PR-registration, merge, and live-ops scripts that enforce them; [`docs/configuration.md`](configuration.md#project-registry-switches-dataprojectsmd) lists each switch and its enforcer.
When a selected delivery path calls for a diff, `bin/fm-review-diff.sh` refreshes the authoritative base and, when task meta records `pr=`, always fetches and compares against `refs/pull/<n>/head` by default (recorded `pr_head=` is only an offline fallback) before falling back to the local branch with a warning.
For target project repos shipped through their own no-mistakes pipeline, commits under `.no-mistakes/evidence/` are the pipeline's PR-viewable validation evidence and are expected to stay in the crew branch until the evidence-hosting design changes.
The firstmate repo itself is the exception: its `.no-mistakes/` directory is local state, stays gitignored, and is rejected by CI if tracked.
For GitHub PRs, PR-ready and merge both verify the pull request's review record through [`bin/fm-review-manifest.sh`](../bin/fm-review-manifest.sh), whose header owns the counted-item, review-table, and body-format contracts: `bin/fm-pr-check.sh` refuses registration and [`bin/fm-pr-merge.sh`](../bin/fm-pr-merge.sh) refuses the merge, with the captain's recorded instruction as the only merge override.
See that header for the Pipeline digest's post-ready integrity contract and its limitation: pre-ready status and test-result edits are not detected.
The watcher consumes review results through [`bin/fm-pr-poll.sh`](../bin/fm-pr-poll.sh)'s protocol; [`bin/fm-pr-lib.sh`](../bin/fm-pr-lib.sh) owns notification deduplication and reset semantics.
PR-based task merges go through [`bin/fm-pr-merge.sh`](../bin/fm-pr-merge.sh), whose header owns pre-merge guards, metadata recording, and merge-poll arming.
When task metadata does not record `yolo=on` (a missing line counts as off), the merge requires a recorded captain decision on that same task whose answer explicitly approves the merge, or a `--captain-instruction` naming the PR number or task id; a decision recorded on another task never qualifies, and every approval used is logged in the task's durable merge record.
Any `--captain-instruction` must quote the captain's own words from the captain's words record, checked by [`bin/fm-captain-words.sh`](../bin/fm-captain-words.sh) before anything is recorded or merged.
A pull request that reports no checks refuses to merge, because a repository with no CI wired to its pull requests leaves it unverified until checks exist.
A required check that never started is absent from the reported checks rather than failing, so the merge also refuses while a check the base branch requires through branch protection or a ruleset has not reported, and refuses when the head moved after `bin/fm-pr-check.sh` recorded it as reviewed; the `fm-pr-merge.sh` header owns the sources read, the unreadable-source refusals, and the head binding.
The helper requires a full `https://github.com/<owner>/<repo>/pull/<n>` URL, invokes `gh-axi pr merge <n> --repo <owner>/<repo>` with `--match-head-commit` bound to the judged head, defaults to `--squash`, preserves explicit merge-method flags, and rejects malformed URLs, repo override flags, or a caller's own `--match-head-commit` before recording merge state; a well-formed GitLab merge request URL (see [docs/gitlab-merge-watch.md](gitlab-merge-watch.md)) is refused too, explicitly, rather than sent to the wrong forge.
After the forge command returns, the script reads the pull request's live state back and accepts only two outcomes as success: merged, or in the merge queue; anything else refuses non-zero naming the concrete observed state, quotes the forge's own output apart from the verdict, and names the exact merge-queue retry flags when the base branch requires the queue, without ever choosing a merge method on the caller's behalf.
A verified merge leaves a durable role-routed outcome instead of living only in the merging agent's memory, and [`bin/fm-merge-outcome-lib.sh`](../bin/fm-merge-outcome-lib.sh)'s header owns its destination, shape, identity, normal-case deduplication, and at-least-once recovery.
The same emitter handles a merge firstmate performed and one its poll detected, while the watcher immediately delivers the emitter's local actionable poll row.
After a verified merge, `fm-pr-merge.sh` makes a best-effort attempt to arm base-branch CI monitoring through [`bin/fm-main-ci-watch.sh`](../bin/fm-main-ci-watch.sh); an arming failure warns without changing the proven merge outcome, and queued or refused requests do not arm it.
[`bin/fm-main-ci-poll.sh`](../bin/fm-main-ci-poll.sh)'s header owns the verdicts and durable-alert retirement contract, with regression coverage in [`tests/fm-main-ci-watch.test.sh`](../tests/fm-main-ci-watch.test.sh).
Teardown is fail-closed for ship worktrees: dirty worktrees refuse, and committed work must be landed before the worktree is returned.
A pool worktree is only returned after teardown passes the slot-ownership proof: a contradictory task record or a supported live endpoint refuses without touching either task, and no discard authority relaxes that.
A slot's own owner claim, written by the spawn that takes it under the allocation lock and owned by [`bin/fm-wake-lib.sh`](../bin/fm-wake-lib.sh), covers a slot reassigned to a task that left no record the scan could reach: a claim naming a different task releases nothing - teardown warns, names the claimant, and finishes only the task's own cleanup - because Treehouse's own live process lease cannot answer ownership once the worker's exit releases it.
Allocation and return serialize on one project lock per machine-local Firstmate tree: every home reachable through local parent links shares that lock, and a home seeded from another machine anchors its own, because a lock taken on this filesystem is neither held nor observable across that boundary.
Before the worktree is returned, teardown concludes the task's own no-mistakes run when it is parked at a gate, including a run whose head the task copy cannot resolve - the shared runs-ledger continuation proof is the only recognition for that case, so cleanup never orphans a parked run the pipeline advanced past the submitted head.
[`bin/fm-teardown.sh`](../bin/fm-teardown.sh)'s header owns the landed-work proofs, slot-ownership proof orchestration, PR-discovery fallback, pre-teardown run conclusion, test browser session cleanup, and stale-lock recovery procedure.
[`bin/fm-homes-lib.sh`](../bin/fm-homes-lib.sh) owns the cross-home state-directory walk shared by teardown and the guarded Treehouse sweep.
[`tests/fm-teardown-endpoint-safety.test.sh`](../tests/fm-teardown-endpoint-safety.test.sh) and [`tests/fm-secondmate-safety.test.sh`](../tests/fm-secondmate-safety.test.sh) pin the slot-collision boundary.

## Optional X mode

X mode is opt-in presence for the shared `@myfirstmate` bot.
A user enables it by putting `FMX_PAIRING_TOKEN` in the firstmate home's gitignored `.env`; `FMX_RELAY_URL` is optional and defaults to `https://myfirstmate.io`.
That token is standing authorization for firstmate to answer public mentions and act autonomously on normal reversible mention requests.
Destructive, irreversible, or security-sensitive asks are escalated for trusted-channel confirmation instead of being executed from a public mention.
The relay uses owner-only routing: a mention delivered to a home is from that home's owner, while parent-thread context may still include other public accounts.
On the locked session-start bootstrap step, that token creates the local polling and watcher-cadence artifacts described in the [X mode configuration reference](configuration.md#x-mode-env).
Without the token, the locked session-start bootstrap step removes those artifacts on opt-out and otherwise stays silent, so non-X users see no behavior change.
Newly offered mentions are stored as `state/x-inbox/<request_id>.json` and wake firstmate once per retained request ID; the [X mode configuration reference](configuration.md#x-mode-env) owns the durable offer-marker and re-offer contract.
The `fmx-respond` agent-only skill drains that inbox, uses `in_reply_to` parent-post context for conversational continuity, classifies each mention as an actionable request, question, or pure acknowledgment, and submits public-safe replies through `bin/fm-x-reply.sh`.
When a reply has a real visual artifact, `--image <path>` attaches one local PNG, JPEG, GIF, WebP, BMP, or TIFF to the relay's optional `{media_type,data_base64}` image object.
Actionable reversible requests run through firstmate's normal intake, backlog, dispatch, investigation, or ship lifecycle.
Work that completes in the answering turn gets one outcome reply.
Work that spawns a longer-running task gets an acknowledgement reply first; `bin/fm-x-link.sh` records `x_request=`, `x_request_ts=`, `x_followups=0`, and optional reply-platform context in that task's `state/<id>.meta`, while durable per-request context preserves the original platform and budget independently of task links and inbox cleanup.
Later milestone wakes use `bin/fm-x-followup.sh` to post up to three public-safe follow-ups through the relay's `connector/followup` endpoint, ending with a `--final` one for ordinary X-linked work. A typed promised-final commitment owns its terminal reply through `bin/fm-public-followup.sh`; after its receipt is validated, `bin/fm-x-followup.sh --clear <task-id>` removes any legacy link without posting another reply.
The [X mode configuration reference](configuration.md#x-mode-env) owns the exact context retention, platform-resolution, and fail-safe posting contract.
If recovery relinks the same relay request onto a successor task, `fm-x-link.sh --carry-count <n> --carry-ts <epoch> --carry-platform <x|discord> --carry-max <n>` preserves the consumed follow-up count, original 7-day window, and reply split budget instead of granting a fresh local budget or falling back to the wrong platform.
The follow-up helper forwards `--image <path>` to the same reply client when a follow-up needs an image.
Each follow-up is bounded by a local 7-day window and a 3-post cap; a successful non-final post increments the counter and keeps the link, while `--final`, reaching the cap, the window lapsing, or the relay itself rejecting an exhausted binding all clear it, and the helper is skipped for tasks that did not originate from an X-mode mention.
Pure acknowledgments or mentions with nothing to answer are dismissed through `bin/fm-x-dismiss.sh`, which calls the relay's `connector/dismiss` endpoint and posts no text, then the local inbox file is cleared.
Concise replies stay single unnumbered messages; genuinely long replies are split by the client into bounded, numbered threads using the target platform's reply budget, with `texts` carrying the ordered chunks for the relay.
Splitting preserves fenced-code, paragraph, line, and word boundaries when possible.
If an image is attached to a split reply, the relay puts it on the first/opener message only and leaves later chunks text-only.
For preview testing, `FMX_DRY_RUN` makes `fm-x-reply.sh` and `fm-x-dismiss.sh` skip the public post or dismiss call and record the would-be payload under `state/x-outbox/`, including `texts` when the reply would be a thread and an `endpoint` marker when the preview is a completion follow-up or dismiss, while the rest of the poll -> compose -> would-post loop still succeeds.
Attached images are recorded as compact `{media_type, bytes, source_path}` metadata in dry-run instead of base64 bytes.
X mode remains layered on top of the existing check mechanism without changing its request-handling behavior.

A promised *final* public reply is a stronger commitment than a milestone follow-up, because forgetting it is publicly visible.
It is therefore not carried in conversation memory at all: intake turns it into a typed `kind=public-followup` obligation owned by `tasks-axi public-followup`, and every later step reads that obligation from disk.
The mechanism boundary is deliberately narrow.
`tasks-axi` owns the obligation state machine and is the only thing that validates a terminal result's source home, work id, generation, schema, outcome, and deliverables.
`state/x-context/` remains the only owner of the private full request context.
`bin/fm-x-reply.sh` remains the only thing that posts.
`bin/fm-public-followup.sh` composes those three and adds nothing of its own beyond the activation gate, a private terminal-event inbox, and the idempotent delivery sequence.
Work routed to another home reports a *typed* terminal result through `bin/fm-public-followup-emit.sh`; firstmate never recovers the source home, work id, outcome, or deliverables by parsing a free-form `done:` sentence, and the child never learns the thread.
Because a terminal event's id is derived from its identity tuple rather than generated, duplicate reports and restart replay converge without coordination.
Reconciliation rides the existing relay poll and the session-start digest instead of a new watcher, daemon, or timer, and both are gated on the same `.env` activation contract so a home that never opted into the relay executes none of it.
The [X mode configuration reference](configuration.md#promised-public-replies-statepublic-followup) owns the operator-facing contract, and the `fmx-respond` skill owns the procedure.

## Optional local Communication Officer bridge

The sibling local bridge is opt-in presence for a dedicated Hermes Gateway plugin talking to this home over local files, not a hosted relay.
A user enables it with `config/ext-bridge` plus a mode-0600 secret file and a fail-closed allowlist; the presence file is the only activation authority, so no caller's environment can switch on a home that never opted in.
That opt-in is authorization for firstmate to answer allowlisted Discord requests, and standing authorization to act autonomously on normal reversible work only for a request whose allowlist rule names guild, channel, and author.
A request admitted by a broader guild-only or channel-only rule is answered, but anything that changes a project waits for the captain's confirmation, so adding a whole server to the allowlist never hands its members command authority.
Destructive, irreversible, or security-sensitive asks are escalated for trusted-channel confirmation at every authority level.
The [local Communication Officer configuration reference](configuration.md#local-communication-officer-bridge-configext-bridge) owns activation, shim convergence, durable wake keys, and pending-request presentation.

The gateway plugin calls `bin/fm-ext-intake.sh --text-file`, never `dispatch_tool("terminal", ...)`, and never interpolates Discord text into a shell command.
`/fm`, a message in the optional dedicated channel, and a reply to one of Firstmate's own posts all enter through that one intake, so its allowlist alone decides admission and authority on every path; the plugin only decides which Discord messages are meant for Firstmate.
A click on one of Firstmate's decision buttons is checked by `bin/fm-ext-decision.sh` against that same allowlist at standing authority only and then files one request through the same intake, exactly like a typed reply; Firstmate records the answer through its existing keyed decision path, so a button never widens who can instruct Firstmate and the bridge keeps no second decision store.
Intake owns durable request publication; the watcher owns notification, and the drain presents pending requests from the inbox independently of wake acknowledgement.
The [OMP main-fallback boundary contract](omp-supervision-branch.md#main-fallback-re-entry-coalescing) owns redelivery of suppressed request closes; the [Communication Officer configuration reference](configuration.md#local-communication-officer-bridge-configext-bridge) owns overdue reminders, presentation notes, and acknowledgement rules.
The `ext-respond` skill drains that inbox, classifies each request, and emits `ack` / `answer` / `followup` / `final` payloads through `bin/fm-ext-emit.sh`.
`bin/fm-ext-open.sh` lets Firstmate start a topic thread itself by recording a synthetic request in the dedicated channel and emitting its first reply, so opened threads reuse the same outbox and poster rather than a second posting path.
Outbound media rides the same outbox: `bin/fm-ext-emit.sh --media` stages only files Firstmate itself screened, bound to their content digest, under generic names, and the poster uploads them with the post; the [outbound media reference](configuration.md#outbound-media) owns the contract.
Spawned work is linked with `bin/fm-ext-link.sh` using `ext_request=`, not `x_request=`.
The gateway outbox poster delivers those payloads and writes receipts; the [topic-thread contract](configuration.md#topic-threads-one-thread-per-request) owns reply routing, and the [local Communication Officer configuration reference](configuration.md#local-communication-officer-bridge-configext-bridge) owns posting-marker retry versus mid-delivery refuse.
Crewmate Hermes remains a separate TUI profile (`hermes chat --tui`) and is still refused as a second mate.
This bridge remains layered on the existing check mechanism without changing X-mode or crewmate Hermes behavior.

## Project memory belongs to projects

Durable project-intrinsic agent knowledge lives in each project's committed `AGENTS.md`, with `CLAUDE.md` as a real `@AGENTS.md` import pointer.
Ship briefs prompt crewmates to create or update those files through the normal delivery path; `data/projects.md` stays a thin private registry.
Each project `AGENTS.md` carries a short `## Maintaining this file` self-governance section; `bin/fm-ensure-agents-md.sh` owns the canonical wording and injects it idempotently when creating the skeleton, promoting an existing `CLAUDE.md`, or reconciling an existing `AGENTS.md` that still lacks it.
It refuses a case-variant real memory file such as a lowercase `agents.md`, so the pointer's `@AGENTS.md` import resolves to a real `AGENTS.md` on a case-sensitive filesystem, and surfaces the mismatch for manual reconciliation.
The full ownership rule - what is project-intrinsic versus fleet-private, and how firstmate keeps the two apart without writing into project clones - is owned by [`AGENTS.md`](../AGENTS.md) (project and knowledge management).

## Operational memory routing

`/stow` sweeps the current session for durable knowledge that only exists in conversation and routes each finding to the most specific disk home.
Home-domain captain preferences go to `data/captain.md`, cross-domain shared captain preferences go to the primary home's `data/captain-shared.md`, fleet-local operational facts and gotchas go to home-local `data/learnings.md`, project-intrinsic knowledge goes through normal crewmate delivery into that project's committed `AGENTS.md`, and task-scoped notes or undone next steps go to the backlog.
Memory writes use inspect-then-update: read the current destination first, then rewrite or prune matching memory bullets in place instead of appending by default.
The [`bin/fm-tasks-axi.sh` header](../bin/fm-tasks-axi.sh) owns task-note reads, additions with `append-note`, and considered body replacements.
Generalizable firstmate knowledge goes to shared tracked docs through the normal PR pipeline; the firstmate-internal `/stow` deliberately never stores findings in either skill directory.

## Local clones stay fresh

The locked session-start bootstrap step, PR-based teardown, and merged-PR wake handling refresh remote-backed project clones when the clone is safe to move.
Wake-time refreshes can target a single clone by project name, so the primary home also catches up when a secondmate reports a merge from its own home.
Clean default-branch clones fast-forward to `origin/<default>`, and a clean detached HEAD that holds no unique commits is re-attached to the default branch before the same fast-forward path runs.
Dirty clones, non-default branches, detached HEADs with unique commits, diverged defaults, and default branches checked out in another worktree are reported as `STUCK:` with their behind count and left untouched.
Fetches blocked by an orphaned `.git/packed-refs.lock` use bounded retries and remove the lock only when the shared staleness proof can prove it abandoned; [configuration.md](configuration.md#toolchain) owns the recovery details and tuning knobs.
Local-only projects, clones without an origin remote, and fetch failures remain benign skips.
The refresh also prunes local branches whose remote is gone and that no worktree still needs.

## Self-updates stay safe

`/updatefirstmate` fast-forwards the running firstmate repo and registered secondmate homes from `origin`, then re-reads updated instructions and restarts every live secondmate left on the target commit through the persist-gated path, with fallback nudges when replacement cannot be proven, without touching project clones.
For a remote route, the configured code root updates from its own origin on that host before the persistent home fast-forwards to the code-root commit.
[Remote routed-request binding](remote-secondmates.md#routed-requests) owns the remote OMP update exception for the restart's persist request.
The update is fast-forward only: dirty, diverged, offline, and off-default targets are reported and left untouched.
Local homes share the guarded fast-forward helper, while remote updates delegate the same safety decision to the configured host through the generic transport.
After those repo updates, the attended path can refresh the installed machine-wide `omp` executable through `bin/fm-omp-update.sh`.
The helper reuses the durable fleet records and recovery-grade backend liveness classifier, and it refuses an install unless every worker in the active home and every registered local secondmate home is confirmed stopped.
Its `--check` mode delegates to `omp update --check`, reports the current and available versions, and changes neither the executable nor fleet state.
The mechanics are owned by the `/updatefirstmate` skill and firstmate's operating manual in [`AGENTS.md`](../AGENTS.md) (self-update).

## Upstream restart port reconciliation

Upstream PR #3614 introduced persist-gated secondmate restarts for changed instruction surfaces, including a remote control-plane hop and an honest fallback nudge.
Upstream PR #3690 widened that action to every live secondmate left on the target commit, including already-current and bin-only homes, because launch-time wiring is not represented by a git diff.
This fork already had guarded local and remote fast-forward convergence, inherited-material propagation, liveness classification, and SSH exit-255 unknown-state protection.
The port keeps those fork-owned paths, adds the shared restart control plane and settled-home hook, and preserves remote routing by invoking the host-local control plane without local replacement on transport failure.
The update skill owns the operator procedure, while fork-specific OMP refresh and newer remote inheritance behavior remain unchanged.

## Restart-proof

Fleet state lives in each task's session-provider backend (tmux by hard default, herdr or cmux when selected or auto-detected, zellij/orca when explicitly selected), no-mistakes run records, status event logs, local markdown under `data/` including `data/captain.md`, `data/captain-shared.md`, and `data/learnings.md`, and persistent secondmate homes.
For herdr, respawning after a server-restored layout closes and replaces confirmed no-agent or dead task-tab husks instead of requiring manual tab cleanup.
At session start, confirmed-dead secondmate agent endpoints are closed and relaunched through the same secondmate spawn path, while ambiguous liveness reads are left untouched to avoid duplicate supervisors.
Use `/stow` before an intentional reset when the conversation may hold durable knowledge that has not yet been written to disk; after that, the next firstmate session can reconcile and carry on.

## Development notes

The current watcher reliability work combines always-on bash triage with a durable queue for actionable wakes, generation-bound post-handling acknowledgement, deterministic re-arm recovery after watcher downtime, a race-proof singleton lock, duplicate self-eviction, drain-time liveness assertion, and a self-verifying tracked-child arm wrapper.
The presence-gated sub-supervisor (`bin/fm-supervise-daemon.sh`) provides walk-away supervision via the `/afk` skill while reusing the same shared wake classifier as the always-on watcher.
