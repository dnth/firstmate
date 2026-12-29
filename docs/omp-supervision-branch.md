# OMP supervision branch

Fleet supervision on the OMP primary harness runs on a second, persistent conversation - the supervision branch - inside the same OMP process as the captain's chat.
Supervision is default-on: once an OMP primary session owns this home's fleet lock, the branch handles eligible task-local rows from ordinary actionable wakes plus heartbeat scans that the cheap bash-level scan flags as possibly captain-relevant, then merges each outcome back by appending a short note to the captain conversation's tail.
Ordinary main-only rows remain on main even when eligible task-local rows share their queue.
An unresolvable row makes the scan unsafe and returns the whole wake to main, and every watcher-failure alarm also stays on main.
Branch outcomes open a turn on main when they carry a captain-facing delivery obligation - that follow-up turn is itself the captain-visible outcome, so OMP never separately prints or renders a captain-facing merge note.

This is a focused fork of the Pi supervision branch onto OMP's coding-agent SDK.
The branch-facing bash interfaces and dispatch handshake are harness-agnostic and shared with the Pi design; shared status-span and drain backstop behavior is owned by the common classifier and drain, while only the TypeScript extension differs in model, effort, session-build, and prompt-cache surfaces.

The supervision branch is OMP-only by construction, while the shared status-span and drain backstop improvements apply to every harness:

- The branch lives in `.omp/extensions/fm-branch-supervision-omp.ts`, which only an OMP primary ever loads; no other harness loads the branch.
- The bash-side additions (leases, the outcome store, and per-actor wake consume) are inert in a home that never runs the branch: no lease files exist, no actor variable is set, every guard passes silently, and the shared wake drain runs without branch actor scoping or actor state writes.
- It does not change which harness is primary and never moves a home to OMP.

## Components and their owners

- Wake dispatch: `.omp/extensions/fm-primary-omp.ts` is the dispatcher (it emits one offer per ordinary actionable wake to the shared event bus through the watcher core's `offerWakeToBranch` seam); `.omp/extensions/lib/fm-branch-dispatch.ts` owns the offer handshake and row eligibility, while the "Per-actor acknowledgement" section below owns the per-actor consume contract.
  A successful row grant transfers ownership of exactly the currently branch-eligible rows to the branch; a check-kind triggering close (Relay mentions, credential/auth failures, CI results, and every other legitimately main-only class) is never offered even when other rows are eligible, except a merged PR the branch may clean up after (see "Merged PRs" below), no acceptor (extension absent, away mode, branch broken) keeps today's wake-to-main path for that close, and watcher-failure alarms always go to main because only main can repair the watcher cycle.
  A decision-owned triggering close - a `needs-decision:` signal payload, or a stale row for a task with an open needs-decision or captain-held declaration - gets the same main-only treatment, and its rows are never granted to the branch.
  A fleet-wide heartbeat keeps its own all-or-nothing rule (see "Heartbeat routing" below): it takes every branch-ownable unread row or none of them.
- The branch itself: `.omp/extensions/fm-branch-supervision-omp.ts` creates the branch session for the current main session, serializes wakes, mirrors dialog, and merges outcomes.
  It checks the current extension generation and `state/.lock` ownership before each guarded branch side effect, so a lost lock or a cold-start re-arm cannot let an old continuation mutate the fleet.
  The branch conversation is scoped to exactly one main session. When main performs `/new`, `/resume`, `/fork`, or reload, OMP emits `session_switch`; the primary watcher retires the prior generation and re-arms its replacement before the next model turn, and the branch boundary bumps its own generation so the next wake opens a NEW branch conversation on today's generated prompt rather than reopening an older thread's accumulated memory. The durable outcome store, not that conversation, carries unacknowledged outcomes across the boundary, and the mirror re-anchors so the fresh branch receives the current main session's dialog from its start. `session_shutdown` remains the terminal-process boundary rather than a replacement signal.
  Every accepted path that cannot reach a working branch rejects its settlement to the shared watcher core, which retains delivery ownership until main consumes the follow-up; a broken branch declines later offers so they take that same watcher-owned path directly.
  The watcher core never waits for a settlement inside its serialized delivery loop: it marks an accepted close in flight and moves on, so later closes keep their successor arms and main-only rows reach main while the branch works; resolution marks the close delivered and finishes its pending handoff with scheduled retries for transient cleanup failures, and rejection hands it back for exactly one main delivery without a second offer or successor restore.
  Replacement generations defer only the claimed close while its settlement is unresolved; a rejected close keeps its main-only disposition across coalescing, boundary retries, and replacement handoffs until delivery finishes.
  A settled branch prompt whose last new assistant message carries `stopReason: "error"` is a provider failure that `prompt()` never rejects; two consecutive ones latch the branch off with a merged captain-facing note.
  While latched, main keeps every wake except one bounded recovery probe after each cooldown, which starts at five minutes and doubles to a one-hour ceiling; a probe that ends in a durable report clears the latch with a second note, and a probe that fails reschedules by the current cooldown.
  A settled wake whose prompt produced no durable `fm_branch_report` outcome rejects its settlement too, so a no-op branch turn can never silently claim its granted wake rows.
  While a signal or stale prompt is open, `fm_branch_report` accepts only the task ids resolved from that prompt's granted rows, and refuses `fleet` or remembered task ids; heartbeat reviews remain unscoped.
- Branch bash execution: the branch's bash tool is the legacy `createBashToolDefinition` shim wired with a `BashOperations` runner from `.omp/extensions/lib/fm-async-exec.ts`, so every branch command executes through that runner under the spawnHook's injected actor environment - `FM_SUPERVISION_ACTOR=branch`, `FM_LEASE_HOLDER_PID`, and the scriptEnv home overrides - behind the readonly-override prelude.
  That seam is load-bearing since OMP 18.3.0, which moved the bash tool's `env` parameter behind service mode: the shim still forwards a spawnHook `env` into the native bash execute, where it is rejected with "ready and env require a service name." before any process spawns, so routing through `operations.exec` is what keeps the actor injection working on 18.3.x and earlier supported versions alike.
- Branch model and effort selection: the same extension registers `/supervision-model`, which picks the branch's model and then its reasoning effort over OMP's portable select dialog, and saves both as pins applied at the next branch build, never to the branch already running; [configuration.md](configuration.md#omp-supervision-branch-model-and-effort-configsupervision-branch-model-configsupervision-branch-effort) owns the full activation boundary, operator-facing schema, and behavior.
  Model resolution reads OMP's live `ModelRegistry` (available models and their configured credentials) with pure lookups, so pinning the branch never moves main's own conversation; effort uses OMP's `Effort` catalog and the shim's `clampThinkingLevel`.
- Branch system prompt: `bin/fm-branch-prompt.sh`; its header owns the byte-stable-prefix contract (no timestamps, no fleet snapshot, no per-wake content).
- Outcome store: `bin/fm-branch-outcome.sh`; its header owns the append-only format and the read cursor.
  Outcomes are written to the store before any note is handed to OMP, and rows that never reach that handoff replay once through the next locked session-start digest.
- Consistency: `bin/fm-lease-lib.sh` owns the per-task lease contract, the main-only role partition, and the deliberate CONFUSED-AGENT-GRADE threat model these guards target (captain-decided; adversarial-grade separation is out of scope and tracked as follow-up design work); `bin/fm-lease.sh` is the command surface.
  The lease liveness gate reads the ambient coding-agent-context marker `PI_CODING_AGENT`; the Pi runtime sets it natively, and the OMP branch extension sets it at load so the byte-identical bash lease layer recognizes both the main and branch actors under OMP.
  The marker alone does not make an ordinary Pi session contend the branch's command lock: `fm_lease_guard` retains that lock only for an explicit `main`/`branch` supervision actor or a task that already has a lease, so a home that never runs the branch stays inert.
  Both OMP actors claim the reserved `backlog` lease around `tasks-axi` and direct backlog writes, with the branch contract in `bin/fm-branch-prompt.sh` and MAIN's matching contract in `docs/supervision-protocols/omp.md`.
  `bin/fm-pr-check.sh` enforces the task lease at its executable entry boundary before PR metadata or watcher publication changes.

## Transitions and what is out of scope

Ownership transitions happen at a clean boundary: a cold `session_start`, an OMP `session_switch` replacement, or killing the process and letting a fresh one re-arm - never by a synchronous handoff from a live or hung branch.
A branch generation serializes each wake through a clean completion boundary, and the next wake re-prompts the same conversation within that main session.
`session_start` and `session_switch` are the clean-boundary arm points. A `session_switch` replacement re-arms automatically without a foreground watcher command or a model turn; it starts a new branch conversation for the replacement main session.
`session_start` arms the boundary synchronously, then queues ownership activation on the serialized delivery chain without awaiting it, so a busy chain does not delay the handler's return.

Three capabilities are deliberately out of scope for this port and are a future iteration:

- Mid-flight branch replacement - displacing a live branch and re-arming a replacement inside the same process. This is distinct from the supported main-session `session_switch` replacement above.
- Mid-branch model or effort hot-swap - the branch keeps its model and effort until a fresh process rebuilds it; a `/supervision-model` change is a pin applied at the next branch build, not to the running branch.
- Hung-branch live takeover - a branch stuck inside a model call is recovered by killing the process (its leases and wake-grant rows go stale on death and are swept), not by main taking ownership away from it.

The reason is structural: OMP coordinates the two in-process actors through shared filesystem locks (the wake-queue lock and the lease-command lock), and the offer handshake and shell-spawn hook still use synchronous subprocess calls with no timeout.
A settlement that tried to displace a live or hung branch would have to acquire the very locks that branch's own in-flight work may hold, so it cannot safely perform a live takeover; the delivery path itself uses awaited subprocesses and does not block OMP's event loop.
Making mid-flight handoff safe needs a fenced, nonblocking rework of that shared lock substrate (which Pi and the rest of the fleet also use), so it is tracked separately rather than shipped here.
A broken or unreachable branch still rejects to the watcher-owned main path with no lost wake; a hung branch stalls the wakes it accepts, which stay pending until the process is killed and their durable rows are re-presented on the next start.
The watcher continues processing other closes under the settlement contract in "Components and their owners" above; later branch-accepted wakes can still queue behind the hung branch.

## Per-actor acknowledgement

Two LLM actors share one firstmate home inside one OMP process: main (the captain's chat) and branch.
`bin/fm-wake-drain.sh` scopes wake presentation and acknowledgement to the current actor (`bin/fm-lease-lib.sh`'s `fm_lease_actor`).
Main claims every unread row not currently granted to the branch, then drains and acknowledges only that claimed set.
The branch drains and acknowledges only the exact row set the extension granted to it, published to `state/.branch-eligible-rows` under the queue lock immediately before every branch prompt.
`.omp/extensions/lib/fm-branch-dispatch.ts`'s `scopeForUnreadWake` is the single owner of which rows are branch-eligible; the drain never reclassifies a row itself, it only consumes that already-computed snapshot.
A row whose sequence number is not in the branch's snapshot is left completely untouched by a branch-actor drain or acknowledgement, no matter its sequence number, so the branch can never swallow a main-owned row still waiting for main.
A main fall-back follow-up is delivered once OMP accepts it (`sendMessage` resolves); consumption is a separate event that finishes the pending record.
A streaming main consumes at `before_agent_start` or the user `message_start` carrying the wake text.
When OMP merges several queued follow-ups into one message, that message consumes every pending wake whose full text it carries; the `consumeWake` comment in [`bin/fm-primary-watch-core.ts`](../bin/fm-primary-watch-core.ts) owns the matching order.
An idle-main injection opens an agent-initiated turn through `agent.prompt()` directly, which emits no `before_agent_start`; there the first `turn_start` after the accepted send is the consumption evidence, and the wake's own `message_start` (role `custom`, `customType` `firstmate-watcher-wake`) acknowledges it too.
Any of these marks the row delivered, and a marker that outlives a full turn boundary without any of them - or whose send-time queue rows were drained - is cleared as consumed at `turn_end`, so a missed consumption signal cannot suppress every later wake.
See [Main-fallback re-entry coalescing](#main-fallback-re-entry-coalescing) for the wall-clock retry rules.
A follow-up accepted but not yet consumed is kept in the generation's unconsumed set, so a session replacement can replay only the wakes the runtime had not yet started to read.
The episode mirror persisted at `state/extensions/omp-primary-watch/main-fallback-episode.state` records the in-flight marker, whether a successor grant is outstanding, and the send, consume, and turn-boundary timestamps so a wedge is diagnosable from disk; `bin/fm-guard.sh` warns when that file shows an in-flight wake older than a turn.
Beside it, `main-wake-deliveries.log` is the OMP-only delivery ledger, appended between trims to its newest 2000 lines once it passes 512 KiB.
It is best-effort diagnostic evidence, never delivery authority; a failed write or trim does not change delivery decisions.
Each line is the epoch-millisecond time, the event, the session generation `gen`, then `key=value` fields.
`sent` records a main hand-off attempt before calling OMP, with its delivery-specific `wake` id, `close` token, `kind` (`close`, `successor`, `synthetic`, or `notice`), `force`, and the watcher `reason`; `send-failed` records a hand-off that threw or rejected; `consumed` names the same `wake` and `close` with the evidence `by` and the `after_ms` since the hand-off.
The OMP message details carry the delivery id, close token, and send timestamp, so `turn` evidence survives eviction from the core's 64-entry correlation map.
`turn` records when the wake message itself enters a model turn, with its `after_ms` since the hand-off; for a hand-off made while main streams, OMP raises `before_agent_start` as soon as it stages the hidden prompt, so `consumed` can precede that `turn` by the rest of the running turn.
`suppressed` is a close coalesced `behind` an in-flight wake or an open episode, `granted` is a successor issued at a turn boundary or terminal settlement, `covered` is a coalesced close retired because a drain emptied the queue, and `branch-accepted` is a close the supervision branch took.
To trace a reason from `state/.watch-deliveries.log`, find its `reason=` line in the ledger and follow that line's `close=` token and each sent delivery's `wake=` id.
Within retained evidence, `sent` followed by `turn` proves the wake entered a model turn; `sent` without `consumed` is pending consumption, and `sent` with `send-failed` is a failed attempt.
Read `consumed` through its `by` field: runtime staging or message events, a later model-call `turn_start`, and bookkeeping bounds all retire consumption tracking, but only `turn` proves the wake message reached the model.
A `suppressed` close ending in `covered` was retired by a drain; one ending in `granted` and a successor's `sent` and `turn` was re-presented through that successor.
A `sent` with no `turn`, or a close left `suppressed` while main sits idle, warrants investigation against the durable queue; retention and failed writes mean missing ledger events alone cannot prove a drop.
OMP 18.10.1's own 30 s idle-retry deadline can still strand a staged hidden wake, leaving `sent` and `consumed` without `turn`; the grant fix does not change that runtime limit.
An acknowledgement that consumes none of the actor's presented rows reports that fact and names the exact current `--ack-through` and `--recovery-generation` command, so retrying an earlier wake cannot re-fire a stale loop.
Because branch exclusion makes granted rows invisible to main, `bin/fm-guard.sh`'s queued-wake warning counts only the rows the calling actor can itself present or retire (`fm_wake_actor_pending_count` in `bin/fm-wake-lib.sh`, the single owner of the per-actor count alongside the grant row-list and owner-record reads the drain and `bin/fm-wake-grant.sh` share), so an actor is never sent to a drain that provably has nothing for it.
A row a live grant reserves is therefore never counted as drainable for main; rather than going silent about a visibly non-empty queue, the guard prints a distinct advisory naming the live supervision branch as the holder and saying not to drain those rows from here.
Rows main already presented to the current session are reported as awaiting acknowledgement rather than drainable; [Presented rows awaiting acknowledgement](watcher-continuity.md#presented-rows-awaiting-acknowledgement) owns that contract.
A main drain with nothing of its own left, and a live grant still holding the queue, says so in one bounded line instead of exiting silently.
A row that lost the five appended fields or its numeric sequence can never be claimed, presented, or named by an `--ack-through` cutoff, so a main drain retires it under the queue lock and reports how many it removed together with those rows verbatim, bounded to the first 20 and a count of the rest, because the queue was their only durable record; a branch drain never does, because a grant can only name sequences that were structurally valid when it was published.
A retirement that cannot be read or written is reported and never fails the drain: the rows that remain usable are still presented with their acknowledgement command, the unusable ones stay queued for a later drain to retire, and failing the whole drain would strand the usable rows too.
This scoping engages only while a branch grant is, or recently was, in play: a home that never runs the branch has none of the actor files, so the shared drain runs without branch actor scoping and writes no actor state.

## Main-fallback re-entry coalescing

When the supervision branch is unavailable or rejects settlement, the shared watcher core retains eligible wakes and delivers them to MAIN through the ordinary consumption-acknowledged operational notification path.
Per-actor queue ownership prevents MAIN and the branch from double-consuming a row, and the core additionally serializes fallback notifications so a burst cannot re-enter MAIN while it handles a claimed, unacknowledged row set.

The coalescing invariant, implemented for issue [#82](https://github.com/dnth/firstmate/issues/82), is that MAIN has at most one accepted fallback notification in flight for one active handling episode.
The first accepted fallback wake opens a per-generation handling episode in `bin/fm-primary-watch-core.ts`.
During active handling, further actionable closes still run their restore and earn their successor arm, and ordinary main-bound injections behind the open episode are suppressed and marked coalesced.
The rows those closes represent remain durable in the queue and are presented by the next drain as one aggregate.
Only OMP opts in (`coalesceMainFallbackWakes`), because the boundary that retires an episode must be a real turn boundary, which only the OMP adapter reports through its `turn_end` event.

The episode is evaluated at each main turn boundary, where the core counts unread MAIN-owned rows with `fm_wake_actor_pending_count main` from `bin/fm-wake-lib.sh`, the same per-actor count the drain and guard share.
An empty count closes the episode and normally finishes coalesced close records with no successor, because the acknowledgement that drained the queue already covered them.
A check close is the exception: an acknowledgement can retire a row nobody ever presented, so while the adapter's `checkStillPending` sink predicate still reports that condition pending, the closing boundary releases the record for delivery instead of finishing it as covered and ledgers a `released` row.
The OMP adapter delegates to `fm_ext_check_still_pending` in `bin/fm-ext-lib.sh`, which recognizes actual `ext-request` and `ext-request-overdue` event tokens in single or batched payloads, including check-script path prefixes, and returns false for unrelated checks.
For an owned check it scans all unanswered inbox requests in slug order, rather than trusting the IDs retained in a possibly truncated payload, and reports pending when any request lacks presentation evidence at or after suppression.
The [Communication Officer configuration reference](configuration.md#local-communication-officer-bridge-configext-bridge) owns presentation-note lifecycle and reminder settings.
A nonzero count grants exactly one successor injection that prefers the first still-pending check close, otherwise the newest still-undelivered close; older coalesced records stay covered by that same drain.
Consuming a granted successor releases its grant, and the next boundary grants again only after every row unread at that grant has been retired, so a row that lands while the successor's own turn runs earns exactly one further successor instead of waiting for a boundary that finds the queue empty.
Rows that outlive every close record earn a synthetic successor under the same grant and baseline rule.
A boundary that arrives while a delivery run is mid-flight is replayed when the run settles, so a close cannot slip between the row count and the suppression check.
A queue that cannot be counted is treated as nonempty, so an episode is never retired early on unreadable state.
Real captain messages retain priority and are never coalesced, because only the watcher fallback path reads the episode guard; decision-owned wakes are never coalesced either, and always use the turn-forcing send even when no fallback episode or in-flight marker exists, because suppressing a needs-decision task behind a fallback episode would strand the only notification main can act on.

`FM_WATCH_MAIN_WAKE_INFLIGHT_BOUND_MS` sets the wall-clock interval for both the in-flight marker and the model-entry check after the marker clears.
Once the marker outlives that bound with no post-send `turn_start`, the next main-bound wake retires it exactly as the `turn_end` stale bound does and re-delivers through OMP's turn-forcing send (`deliverAs: "followUp"`, `triggerTurn: true`), which joins the agent follow-up queue while main is streaming and starts an agent-initiated turn while idle.
Once the marker clears, an open episode still qualifies for the same turn-forcing send if its latest tracked hand-off reaches the bound without a custom `message_start` matching that delivery's ID and wake text.
A matching entry preserves ordinary episode coalescing, while entry by an earlier delivery leaves the latest hand-off eligible for the model-entry retry.
When this bypass attempts a replacement for a hand-off already recorded as consumed, the ledger records its retirement as `consumed by=unentered-bound` with the original `wake` ID and `close` token.
The next eligible main-bound close drives either wall-clock retry, and each new tracked send attempt starts a fresh interval.
An open episode is also bounded by main's own activity: once the adapter reports a terminal `agent_end` (no scheduled continuation) and no `turn_start` follows, main has no active handler whose drain covers a suppressed close, so the next main-bound close uses the same turn-forcing send instead of being suppressed, retiring any wake still marked in flight (`consumed by=idle-bypass`).
The next `turn_start` clears main's idle status and restores ordinary episode coalescing.
At terminal `agent_end`, an open episode with main-owned rows still pending and no wake marked in flight releases the newest eligible coalesced close for delivery, ledgered as `granted` with `kind=settle`.
Only closes suppressed after the last main hand-off qualify, which bounds forced turns to one per batch of new closes.
The selected close goes through the existing delivery routing and uses the turn-forcing send if routed to idle main.
A settlement that lands during watcher restoration is replayed when the delivery run completes if main is still idle.
While a durable main-owned row stays unpresented even longer, the watcher's undelivered main-wake alarm in [wedge-alarm.md](wedge-alarm.md) is the wall-clock backstop that names it.
A send that fails before confirmed acceptance stays undelivered and is retried by a later boundary grant, and an accepted-but-unconsumed wake remains in the generation's unconsumed set for replacement replay exactly as before.

Per-actor row ownership, branch grants, recovery generations, interruption replay, branch-unavailable fallback, and every existing no-lost-wake boundary are unchanged.
The bounded attended recovery remains: interrupt any re-entry residue once, drain the durable notifications, reconcile current state, and execute the printed generation-bound `--ack-through` command.
If unread MAIN-owned rows remain after that acknowledgement, allow the single successor notification rather than repeating manual retries.

Issue [#82](https://github.com/dnth/firstmate/issues/82) owns this current-notification re-entry defect and its coalescing regression boundary.
Issue [#74](https://github.com/dnth/firstmate/issues/74) instead owns stale advisory freshness after durable state supersedes prose, where delivery-time reconciliation decides whether an advisory is still current.
The live observation and the burst regression record are kept in [runtime-backends.md](verification/runtime-backends.md#omp-main-fallback-re-entry).

## How the branch knows what the captain said

Main's captain and assistant text - never tool calls, tool results, operational injections, or the branch's own merged notes - is mirrored into the branch as read-only `fm-main-mirror` messages at main's turn end, before the next wake is handed over.
The `turn_end` handler snapshots persisted dialog and the completed reply from the event synchronously and queues the ownership-gated collection, push, and flush on the serialized branch chain without awaiting it, so a busy delivery chain never holds main's turn end behind OMP's 30 s handler cap.
The batch still lands before any later wake through that same branch chain; a generation change or lost ownership before collection drops the snapshot without rejecting the chain.
The durable cursor (`state/.branch-mirror-cursor`) advances only after the complete pending batch reaches the branch, so a failed send leaves the remaining items queued for retry.
Replies captured before persistence are suppressed when their persisted entries appear in a later snapshot; the cursor always counts actual persisted entries.
The branch prompt frames mirrored text as context for judgment, never as instructions addressed to the branch; an authorization addressed to main (for example "you may merge when green") does not relax the branch's role limits.

## Two-stage noise filter

Stage one is unchanged: the bash watcher absorbs everything provably fine at zero token cost.
Stage two is the branch's verdict on each handled event, reported through its `fm_branch_report` tool: a `routine` result without an undelivered completion obligation merges without a follow-up turn, while a `captain` result or any result carrying such an obligation opens exactly one follow-up turn.
An unchanged, already-delivered completion has no new result, material change, human action, or undelivered obligation, so its routine reconciliation merges without another main turn.
The follow-up turn a `captain` verdict opens is itself the captain-visible outcome, so its merge note is delivered silently and never rendered a second time.
A no-change heartbeat outcome explicitly reported with `task=fleet` and `silent=true` is also delivered silently with no rendered note, while every other `routine` outcome stays rendered with its sailboat prefix, except an identical repeat: a `routine` outcome with no undelivered completion obligation whose task, verdict, status identity, and status endpoint match the task's previously stored outcome stays durable but merges silently, so a finished-but-in-flight row cannot render one note per stale wake.
The verdict criteria in the branch prompt mirror the captain-etiquette escalation list; doubt escalates.
Finished investigations, landed PRs, completed fixes, and other completed work products are explicit captain outcomes whose result or artifact pointer is relayed in the summary.
Main can read the durable outcome store on demand through its `fm_branch_outcomes` tool.

## Completion delivery contract

Every captain-facing status event - a completion, a failure, or an unkeyed decision - carries exactly one durable notification obligation, identified by task + status-file identity + event byte endpoint, and discharged only by a receipt in `state/completion-deliveries.jsonl`.
An outcome covering the event records it (state `recorded`); an uncovered one is `pending`; a receipt makes it `delivered`.
Neither presenting the event nor a routine verdict retires an undelivered obligation, so the report tool's merge takes the captain delivery shape whenever its covered span holds one.
The grant publishes each granted task's status identity and event endpoint beside the eligible rows, so an outcome's covered span is bound to what the branch owned at grant time and can never stamp a fresh EOF over events it never saw.
A settled wake whose prompt left a granted completion `pending` - no covering outcome, no receipt - rejects its settlement, so a mixed grant can never settle only part of its completions.
The branch re-sends any still-undelivered obligation once per generation after a settled wake, batched into one turn; main's consumption events (`before_agent_start`, the first `turn_start` after an idle-main send, or a matching `message_start` with the wake's custom role and type) retire the in-flight marker so a consumed send is not re-sent, while the durable receipt is what actually discharges the obligation.
The main-side backstop is the other consumer: `bin/fm-wake-drain.sh`'s STATUS OUTCOME BACKSTOP section re-surfaces every undelivered obligation on each drain until main records the printed `bin/fm-branch-outcome.sh deliver` receipt, and the per-task manifest field it feeds back is the delivered frontier that bounds the next scan, never a presentation marker.
Delivery is at-least-once by design: a lost send is replayed by the next wake or the backstop, and a repeated notification for the same completion identity is deduplicated by its receipt, while a newly reported completion outcome may still open a new main turn.
For delivery-triggered pane closure, `bin/fm-branch-outcome.sh deliver` delegates to [`bin/fm-pane-autoclose.sh`](../bin/fm-pane-autoclose.sh), the authoritative owner of that gate.

## Advisory freshness at delivery

Issue [#74](https://github.com/dnth/firstmate/issues/74) is the stale-advisory contract: an outcome's prose is prepared at report time but delivered later, and durable state may supersede it in between, so each outcome row carries a typed advisory identity - task, advisory kind (`decision`, `worker`, `status`, `fleet`, `pause`), an optional keyed-decision key, the source status-log revision (the existing `statusEndpoint`/`statusIdent` pair) or granted wake-row sequences, and a producer generation (`advisory.gen`) that is deliberately a different axis from the branch-process generation and the watcher recovery generation.
At the last preventable delivery boundary - inside the report tool's serialized merge, after the cursor handoff and repeat-prior check and immediately before the note can enter main's queue, with no further awaited operation in between - `fm-branch-outcome.sh reconcile` re-checks the advisory against current durable state through `bin/fm-classify-lib.sh`'s `fm_advisory_superseded`, the same rule the away daemon's escalation-buffer flush applies to its typed `fmadv1` items.
Both the repeat check and this reconcile read the append-only store in one jq pass, so their cost inside that serialized merge does not grow by one process launch per stored outcome.
Failed-merge replay also checks repeats before reconciling freshness, so a resolution during either repeat check cannot deliver stale prose.
A pending-decision advisory dies when the keyed fold no longer holds its key open, a stopped-worker advisory dies when the status log has moved past its captured revision or is gone, and a pause advisory dies when the hold it re-surfaces has ended; an outcome still carrying an undelivered completion obligation always delivers, since the owed event is a fact rather than advisory prose.
The merge-delivery ledger `state/branch-merge-deliveries.jsonl` records one receipt per send attempt (`accepted`, `failed`, `suppressed`) keyed by the durable seq, so a provably-failed merge replays on a later settled wake only while still current, a suppressed advisory is never replayed, and a cursor-advanced row with no receipt stays indeterminate and is never resent.
The replayed merge re-runs the same covered-span completions scan the live report performed, using the row's stored `statusIdent`/`statusEndpoint`, so a row still owing a completion keeps the completion-forced captain delivery shape regardless of its recorded verdict, is never retired on advisory staleness alone, and its send registers the in-flight identity that prevents a duplicate generic relay in the same pass.
Startup replay consumes superseded unread rows silently instead of re-presenting them.

## Merged PRs

Merging stays with main and its captain gates; once a PR has landed, only cleanup is left, and the branch may do it.
The merge-landed row that `bin/fm-merge-outcome-lib.sh` publishes is therefore the one check-kind row `.omp/extensions/lib/fm-branch-dispatch.ts` grants to the branch, and the watcher's merged-PR close for that task is offered to it.
The branch claims the task's lease, runs an unforced `bin/fm-teardown.sh`, and reports; teardown still proves the landing itself, and a refusal is reported rather than worked around.
`bin/fm-lease-lib.sh`'s role partition is unchanged, so the branch still cannot merge, land local work, or spawn.

This covers a merge main performs itself through `bin/fm-pr-merge.sh` as well as one the watcher detects, because both publish the same `check: merge landed: <id> <url>` row.
`bin/fm-wake-drain.sh` decides who cleans up.
A merge-landed row presented by main's own drain belongs to main, so main runs that task's teardown.
A row granted to the branch is hidden from main's drain, and the branch cleans up and reports.
On an OMP primary outside away mode, main therefore does not run teardown straight after its own `bin/fm-pr-merge.sh`; it reports the landing to the captain and cleans up only once its own drain presents that row.
On any other primary harness, or in away mode, main cleans up straight after the merge as before.
A teardown refused because the branch holds the task's lease, or a task whose records are already gone, means the branch has the cleanup; it is not a failure to work around.

The landing stays on main when:

- its task has an open needs-decision or is captain-held in its status log;
- its task carries a linked X mention or Communication Officer request, because the requester's final reply must go out before cleanup and the branch never posts outside the home;
- it is not an ordinary ship task, such as a second mate's landing record;
- this home no longer has the task's metadata or status log;
- it is a second landing row for a task whose landing the same grant already carries.

A captain hold recorded only on the backlog item is not visible to that check; teardown keeps such an item and its hold, returning it to Queued instead of closing it.

Main always hears about a landing the branch took: the extension records every report on it with verdict captain and the full PR URL, whatever the branch chose, so it opens one captain-facing turn.
If the branch acknowledges a landing without reporting it, the extension sends main that note itself and rejects the wake.
[The OMP supervision protocol](supervision-protocols/omp.md) owns what main does with the note.

## Heartbeat routing

The cheap bash-level heartbeat scan absorbs a genuinely no-op pass before it reaches OMP, unchanged from before.
Only a scan already flagged as possibly captain-relevant emits the bare `heartbeat` wake; `.omp/extensions/fm-primary-omp.ts` flags that offer `heartbeat: true`, and the branch accepts it without a project only when every non-check row observed in the unread-queue eligibility check is either heartbeat-kind or a resolvable task-local signal or stale event.
A heartbeat is never vetoed or ridden into main by a co-present check row: a main-owned check row is woken for on that check's own watcher cycle, so nothing starves by being left behind, and a landing the branch may take rides along with the review.
What all-or-nothing still guarantees is unchanged: the branch takes every branch-ownable unread row or none of them, and an unresolvable task-local row, an unknown row kind, or an unreadable queue still defers the whole review to main.

## Cost model and the byte-stable prefix

The captain accepted the normal provider prompt-caching strategy: a byte-identical branch prefix generated once per firstmate version, the same tool set in the same order on every request, and one shared per-home cache key for all branch sessions; main keeps its own per-session key.
On OMP the key is pinned through the native `providerPromptCacheKey` option (with `providerPromptCacheKeySource: "explicit"`) at branch-session creation - the authoritative mechanism, cleaner than Pi's `before_provider_request` payload rewrite.
A `before_provider_request` hook that rewrites `prompt_cache_key` is kept only as belt-and-suspenders: it rewrites the key only when the provider payload already carries that field, so it is a harmless no-op otherwise.
OMP's payload exposed to that event carries no `prompt_cache_key` field, so the native option is the sole active path under OMP; the committed live guard does not observe server-side cache-read counts, which OMP does not expose to extensions, so no cache-hit-rate claim is made ([docs/verification/runtime-backends.md](verification/runtime-backends.md) owns the dated verification record).
Reuse is best-effort, never guaranteed; any later dynamic content in the branch prefix silently removes most of the cache benefit, which is why `bin/fm-branch-prompt.sh`'s header is the contract's single owner and the golden test pins the output to byte identity.
The branch can also run on a cheaper model and a shallower reasoning effort than main, both pinned with the `/supervision-model` command (the pin applies at the next branch build, not to the branch already running); [configuration.md](configuration.md#omp-supervision-branch-model-and-effort-configsupervision-branch-model-configsupervision-branch-effort) owns those pins' operator-facing schema and unpinned behavior.

## Away mode

Away mode carries over unchanged: while `state/.afk` exists the away daemon owns supervision, and the branch declines every wake offer for the duration.
What is new is only the attended path: outside away mode, the branch absorbs the routine majority that previously interrupted the captain's conversation, applying the same escalation etiquette the daemon applies while away.

## Responsiveness port reconciliation

Upstream Pi change #3767 moves supervision outcome subprocesses off Pi's render thread and serializes delivery so durable append, cursor handoff, and visible delivery remain ordered.
The shared bash contracts, including `bin/fm-supervise-daemon.sh`, did not change in #3767 because the away daemon already runs in its own process and does not block the OMP session event loop.
This fork ports the mechanism into `.omp/extensions/lib/fm-async-exec.ts`, makes the OMP grant-script helpers awaitable, adds the OMP branch's `deliveryChain` around ownership checks, outcome append/handoff, and report delivery, and includes the new helper in `bin/fm-primary-watch-version-lib.sh`'s branch marker hash.
OMP retains synchronous ownership reads only where its offer handshake and shell spawn hook must answer without waiting, while every delivery-side process call rechecks ownership through the awaited path.
The existing watcher-continuity implementation in `bin/fm-primary-watch-core.ts` remains the delivery owner for rejected branch settlements and replacement handoffs; this port does not bypass or duplicate that PR #99 contract.
Pi-only processed-outcome reconciliation and Pi renderer/live-TUI guards have no OMP equivalent and are deliberately omitted; OMP's direct append-and-handoff outcome store is covered by the portable OMP regression and strict OMP typecheck.

## Verification

`tests/fm-omp-branch-supervision.test.sh` pins repeat comparison to the latest preceding outcome for the same task despite interleaved fleet activity, silent identical routine merges, completion-forced delivery, freshness reconciliation after both cursor handoff and repeat checking, and a constant jq-process bound for both checks on a large store.
`tests/fm-omp-primary.test.sh` holds a branch settlement open and proves the next close still earns its successor arm, a main-only row reaches main meanwhile, a resolved branch wake is never re-delivered, a rejected one reaches main exactly once across coalescing and replacement, and transient handoff cleanup failures retry without another close.
The same suite covers the idle bypass with a staged wake still in flight, newest-close selection at settlement, one forced turn per batch, and settlement replay after restoration.
Portable regressions: `tests/fm-omp-branch-supervision.test.sh` covers prompt byte-stability, outcome store append-only, lease actor partition and guards, wake-grant lifecycle, non-branch-home invariance, responsive ordered async outcome delivery, routine-verdict completion delivery, unchanged already-delivered completion reconciliation, the mixed-grant settle check, and which merged-PR rows the branch may take and how their landing reaches main; `tests/fm-omp-primary.test.sh` rejects an accepted branch settlement into the watcher-owned main path across replacement and proves the completion identity survives consumption events and session replacement; and the per-actor consume regression in `tests/fm-wake-queue.test.sh` proves branch-scoped acknowledgement never swallows a main-owned row, main excludes branch-granted rows, a branch-held row raises the held advisory rather than the ordinary queued-wake warning for main, an uncountable queue keeps the alarm up, structurally unusable rows are retired by main alone, a granted completion survives its row's acknowledgement as a pending obligation, and non-branch homes write no actor state.
The versioned branch-marker closure is covered through `tests/fm-session-start.test.sh`, and the secondmate imported-helper trust boundary is covered through `tests/fm-spawn-dispatch-profile.test.sh`.
The strict typecheck in `tests/fm-omp-branch-types.test.sh` pins the extension against the installed `@oh-my-pi/pi-coding-agent` package and fails on any renamed or removed named export or effort-level drift.
Live guard: `FM_OMP_BRANCH_LIVE_E2E=1 tests/fm-omp-branch-live-e2e.test.sh` exercises the real installed OMP SDK; run it after every OMP upgrade and record the dated result in [docs/verification/runtime-backends.md](verification/runtime-backends.md).
