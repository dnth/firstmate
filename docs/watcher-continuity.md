# Watcher continuity

The watcher remains intentionally one-shot: one actionable reason closes one watcher cycle.
Must-work continuity now lives above that process boundary instead of depending on the model remembering a re-arm step.

## Ownership

Pi's `.pi/extensions/fm-primary-pi-watch.ts`, OMP's `.omp/extensions/fm-primary-omp.ts`, and OpenCode's `.opencode/plugins/fm-primary-watch-arm.js` own continuous re-arm after an actionable child close.
Pi and OMP are thin adapters over the shared lifecycle core in `bin/fm-primary-watch-core.ts`; each keeps its own runtime identity, event bindings, and follow-up delivery.
Because both files decide watcher behavior, a loaded adapter's marker version hashes the adapter and that shared core together - `bin/fm-primary-watch-version-lib.sh` is the one definition verifiers recompute from.
Editing only the core therefore makes a running session's marker stale, and `bin/fm-session-start.sh` prints the exact restart fallback instead of accepting a live session that still runs the old core.
Each adapter starts the next arm before delivering the wake prompt, checks current session-lock ownership at launch, preserves one child or scheduled retry at a time, and applies bounded exponential retry after an unexpected or failed close.
A failed follow-up never cancels continuity restoration.
Same-process session replacement on Pi and OMP follows the generation-owner contract stated once in `bin/fm-primary-watch-core.ts`: an owning replacement activation arms without a model turn, and a state-scoped handoff carries every actionable close whose delivery overlaps replacement, including a follow-up not yet consumed and a retiring child that reports during shutdown.
Compaction remains inside the active generation and does not trigger replacement shutdown, re-arm, or actionable handoff.
Claude's `.claude/settings.json` Stop `asyncRewake` hook (`bin/fm-claude-stop-autoarm.sh`) owns routine tokenless re-arm.
Do not run the hook as a manual arm from a tool turn: a short-lived tool process cannot own its arm; its header and help own the invocation contract.
The hook fires on every Stop, and an eligible primary with supervision need admits one home-scoped owner that foregrounds `bin/fm-watch-arm.sh` inside the hook-owned process tree.
A numeric session-lock owner that fails the shared `fm_harness_pid_alive` predicate is reclaimed through `bin/fm-lock.sh` before auto-arm state changes, while a live owner, absent lock, or malformed lock keeps the competing hook inert.
The stale-owner claim occurs only after the existing AFK and supervision-need gates pass.
After each non-actionable arm close, the hook rechecks the identity-matched watcher lock and fresh beacon before retrying a bounded number of times.
A cycle-end failure is benign when that live-watcher predicate is true, and the hook suppresses the arm output and continues silently.
Only an exhausted failure with no verified watcher commits one last-resort notice for the continuous failure episode; a refused notice commit stays silent for a later retry, and after a successful notice later Stop cycles exit 2 without repeating it until the turn-end guard consumes the attended fail-open.
The Claude turn-end guard owns the monotonic failure progression, one-time attended fail-open, post-alarm continuation suppression, and positive recovery reset described in [`turnend-guard.md`](turnend-guard.md#harness-integrations).
While supervision is still needed and away mode remains inactive, an actionable close wakes the idle session through exit 2.

## Actionable wake ordering

After an actionable Pi, OMP, or OpenCode child close, the adapter starts and verifies one singleton successor before it delivers the original wake.
OMP delivers an ordinary follow-up through its host API as a hidden custom `nextTurn` message with `triggerTurn`, which starts an idle handling turn without touching an editable TUI draft.
The [main-fallback coalescing contract](omp-supervision-branch.md#main-fallback-re-entry-coalescing) owns when OMP uses its turn-forcing transport.
OMP's delivery-versus-consumption evidence and runtime limits are owned by [Per-actor acknowledgement](omp-supervision-branch.md#per-actor-acknowledgement).
The durable wake rows are the whole persistence: only `bin/fm-wake-drain.sh` acknowledgement removes them, so an interruption before acknowledgement leaves the rows queued for the next session event to re-notify.
On `session_start` and `session_switch`, OMP sends at most one hidden notification only when this process owns the session lock, structurally valid durable rows remain, and the core has no undelivered actionable handoff, using the turn-forcing transport when queued decision-owned rows require it.
The core remains the sole speaker while it owns an undelivered close, and OMP's hidden next-turn transport coalesces ordinary notifications queued during one turn into a single continuation.
The shared core waits at most `FM_WATCH_WAKE_CONSUME_TIMEOUT_MS` for a delivered follow-up's acknowledgement, then treats an unacknowledged wake as consumed and continues the successor chain instead of parking later actionable closes behind it.
It confirms the handling handoff against that successor before scheduling the follow-up, retries once against the current generation and successor, and treats a failed confirmation as a restoration failure: it classifies the error, retires a successor that is no longer alive, and surfaces exactly one typed message.
A failed confirmation is never swallowed.
It waits at most one readiness timeout per attempt, then sends TERM and waits a bounded retirement confirmation before the next lock-verified exponential retry.
If the unready arm does not retire within that bound, the adapter keeps ownership, starts no overlapping retry, and delivers the typed fallback immediately.
When that retained arm later closes, its actual close is classified as a new supervised event without replaying the earlier fallback.
After the configured retry bound is exhausted, it delivers the original wake with a typed continuity-restoration failure even if every successor arm hung without reporting readiness.
This is deliberate Option B ordering: the fleet is protected before the model handles the wake whenever restoration succeeds, but the model is never left blind when it does not.

Claude's Stop hook starts the successor arm at the next Stop after the handling turn, rather than before notification as Pi, OMP, and OpenCode do.
The durable wake queue preserves actionable events during the residual active-turn window, and the bounded turn-end guard enforces recovery at Stop when no watcher is live and no open generation claim is still deciding, so a finished, hung, or identity-mismatched claim cannot suppress it ([`turnend-guard.md`](turnend-guard.md#harness-integrations) owns that boundary).
For every supported arm path, a successor that observes an accepted down stretch emits `check: rearm-resurface` through the ordinary durable handling path before settling into its live wait or, once the resurface bound trips, resuming full pane supervision.
That recovery presentation rebuilds a bounded current projection from unacknowledged queue rows, still-unread informational status lines, the existing cursor-folded OPEN DECISIONS set, and the STATUS OUTCOME BACKSTOP on every retry, so a still-open decision, buried `note:` answer, or uncovered captain-facing terminal event reappears even when recovery has no queue row of its own and a later exact resolution cannot replay an older rendering.
The drain fails closed without publishing a usable acknowledgement when the OPEN DECISIONS scan or output cannot complete, so a partial presentation cannot retire the recovery episode.
The recovery-episode contract below owns once-per-generation announcement.
A handling successor does not re-announce; it enters its poll loop immediately and keeps scanning signals, stale panes, and checks.
The model no longer re-arms after ordinary wakes.
No PreToolUse hook denies fleet commands based on watcher status.
A genuine auto-arm failure describes the automatic mechanism as broken and never directs a routine manual background arm.
Terminal arm-output classification (`started`, `attached`, or `FAILED`) remains defense in depth for the manual recovery path.
Codex retains its bounded foreground checkpoint protocol.
Grok retains its tracked background-task notification protocol.
No adapter starts a replacement with shell `&`.

The turn-end guard remains the final backstop rather than the normal continuity mechanism and cooperates with the auto-arm in its `--claude` mode.

## Recovery episode acknowledgement

A recovery episode is one generation of `state/.watcher-down`, and it is retired only by the generation-bound acknowledgement the drain prints as `WAKE_ACK_REQUIRED`.
An unacknowledged downtime generation is announced at most once: the first recovery marks that generation announced, and later arms wait until a new down stretch mints a new generation.
A non-successor watcher start after an announced-but-unacked episode is a new down stretch and mints a fresh generation so buried decisions still resurface once.
Every watcher close and every durable queue append publishes downtime, so a downtime republication of any pending episode reuses its generation instead of minting a new one, and an already-announced generation stays announced.
That reuse keeps a watcher close inside the handling window from orphaning the acknowledgement already presented and trapping later arms in repeated recovery presentation.
An acknowledgement carries two separable facts: queue-row consumption is bound to the monotonic `--ack-through` sequence, while only retiring the episode is bound to `--recovery-generation`.
A generation mismatch therefore does not block consumption of rows through that sequence; it is a non-fatal result that names its own remedy - re-drain, then acknowledge the newer episode.
When that cutoff consumes none of the actor's presented rows while a newer presented row remains, the drain instead says that nothing was acknowledged and prints the exact command for the current wake, preventing a stale acknowledgement from re-feeding the same loop.
The acknowledgement retires the marker only when no rows remain after sequence-bound consumption.
A concurrently appended wake has a higher sequence, remains queued, and keeps the episode pending for presentation.
Consequently, an empty-queue downtime publication during handling can be retired by the outstanding acknowledgement without a dedicated recovery turn.
An acknowledged episode does not freeze the generation, because the next downtime after it opens an episode of its own.

Announcements that never reach a consumer are bounded so they cannot suspend pane supervision forever.
Every arm check that turns a downtime generation announced adds one count to `state/.watcher-down.resurface`, whose three tab-separated fields record the streak size, the epoch of its first unacknowledged announcement, and whether the bound diagnostic has already been surfaced.
Once the streak reaches `FM_WATCH_RESURFACE_MAX_ANNOUNCEMENTS` (default 3) announcements or `FM_WATCH_RESURFACE_MAX_SECS` (default 900) seconds, the armed watcher still records the resurface once - a durable `check` row and a triage-log line carrying `daemon scan stale + watcher in resurface loop` - then resumes its full pane loop instead of exiting.
The announced generation remains presented and ackable throughout, and the generation-bound acknowledgement retires the marker and deletes the sidecar together.

## Presented rows awaiting acknowledgement

Presented rows stay queued until the post-handling acknowledgement, so `bin/fm-guard.sh` must not count them as undrained: a drain warning would contradict the `WAKE_ACK_REQUIRED` line main already holds, and another drain would only present the same rows again.
After a main drain prints that line, it records the rows the line covers in `state/.main-presented-rows` and the session-lock stamp of the session that saw them in `state/.main-presented-session`.
A row counts as presented only after that line prints, so a drain that stopped before printing it leaves the ordinary drain warning in place.
The stamp is line 1 of `state/.lock` plus that file's write signature, and `bin/fm-lock.sh` rewrites the lock on every acquisition, so after a session restart or any lock change the record no longer counts and the new session gets the ordinary drain warning; its own drain presents the rows again.
While every row main could drain is in the current session's record, the guard instead reports them as awaiting the `WAKE_ACK_REQUIRED` command, stays silent about them when the drain itself is the caller, and tells a conversation that did not see the line to run `bin/fm-wake-drain.sh` to present them again.
Any row that arrived after the presentation keeps the drain warning.
The acknowledgement trims the record through its `--ack-through` cutoff and changes nothing else about scoped consumption or recovery generations.
The record is written in every home, never engages supervision-branch actor scoping, and is ignored in read-only guard mode.
`fm_wake_main_presented_count` in `bin/fm-wake-lib.sh` owns the count.

## Recovery-marker lock reentrancy

`bin/fm-watch.sh`'s EXIT trap performs a recovery-marker transition, so a signal can fire that trap while an interrupted frame is still inside a marker critical section.
Waiting there for a lock the same process already holds can never be satisfied: the watcher spins forever, ignores every later signal, and pins `state/.wake-queue.lock` with it, which wedges the whole home rather than one cycle.
`bin/fm-wake-lib.sh`'s `fm_lock_held_by_self` therefore lets a marker transition detect that it reentered a lock this process already owns, proceed under the exclusion it already has, and leave the lock exactly as the interrupted frame left it.
The exiting process abandons that lock, and `fm_lock_try_acquire` reclaims a dead owner's lock the same way it always has.
Reentry is scoped to self-ownership only: a live foreign holder still blocks, and the bounded caller still reports exhaustion, so exclusion between processes is unchanged.
`tests/fm-wake-queue.test.sh` drives the exact shape - hold the marker lock, run the transitions the EXIT trap uses, then prove a live foreign holder is still not treated as reentry.

## Arm-layer cycle contract

`bin/fm-watch-arm.sh` never returns a clean empty success.
An actionable child output returns that reason normally.
A zero/empty child return rechecks the home lock and beacon, attaches to a verified healthy successor when one exists, or resolves the close against the watcher's bounded terminal-delivery ledger.
An attached arm follows verified identity-matched successors and resolves the same way when that chain ends without one, because it holds no handle on the watcher's stdout and cannot read the reason line itself.
Before releasing its singleton lock after printing an actionable reason, the watcher records that reason with its PID and process identity in `state/.watch-deliveries.log`.
A matching PID and identity lets an attached arm report the delivered reason and exit zero even after its durable wake was handled and acknowledged, while an unrelated queue producer or a recycled PID cannot satisfy the match.
Only a cycle with no matching delivery record emits `watcher: FAILED - cycle ended without an actionable reason` and exits nonzero.

The arm layer appends one tab-separated record per observed cycle to `state/.watch-cycle-exits.log`.
Each record includes arm and watcher PIDs, start and end timestamps, exit code and signal, classified reason, beacon age, lock identity before and after close, and successor disposition.
The file is size-capped through `FM_WATCH_CYCLE_LOG_MAX_BYTES` and `FM_WATCH_CYCLE_LOG_KEEP_LINES`.
`state/.watch-triage.log` remains only the watcher's bounded absorbed-wake debug log and carries no lifecycle semantics.

The historical 300-second grace remains the floor for short polls, while watcher and auto-arm paths derive a larger default from `FM_POLL` when a long poll would otherwise outrun that grace; [`turnend-guard.md`](turnend-guard.md#guard-grace-and-the-poll-cadence) owns the formula and reader-specific exceptions.
Only the watcher process touches `state/.last-watcher-beat`; no helper process can make a wedged watcher appear healthy.

## Regression coverage

`tests/fm-pi-watch-extension.test.sh` checks Pi's first-cycle-or-explicit-repair tool metadata and ownership-based redundant-call no-ops, then simulates actionable and empty child closes against the actual Pi and OpenCode close handlers, blocks prompt delivery to prove the successor launches first, verifies single-flight behavior, changes the session lock before close to prove ownership is rechecked, and hangs each successor arm to prove bounded fallback delivery includes the typed restoration failure.
The same suite covers Pi same-process replacement for `/new`, `/resume`, `/fork`, and reload, same-instance shutdown-plus-start, automatic re-arm before any model turn, an in-flight actionable close consumed exactly once by the replacement, stale prior-generation callbacks, repeated transitions with exactly one live cycle, disappearance of the shutting-down refusal after a valid replacement activates, and terminal quit still refusing late rearm.
`tests/fm-omp-primary.test.sh` drives OMP `/new`, `/resume`, `/fork`, and reload through real watcher child processes and the adapter's public `session_switch` event, proving automatic re-arm plus the same in-flight actionable handoff without using `session_shutdown` as a replacement signal.
Its real-process fixture also drives an injected arm outage through continuity failure, turn-start healing, and a multi-grace-window supervised turn while asserting the guard never reports `WATCHER DOWN` and no second watcher cycle appears.
Both suites also prove the bounded acknowledgement wait: two consecutive actionable closes whose deliveries never receive `before_agent_start` still start a third arm and deliver exactly one wake per close.
It also covers a fresh factory bind without a prior shutdown: the superseded binding retires its arm child, cannot arm or reclaim ownership through retained session callbacks, the live binding keeps exactly one arm child, and repeated binds never accumulate more than one process-exit fallback.
`tests/fm-omp-primary.test.sh` covers OMP's binding of the same core to its native session, watcher, and shutdown surfaces, pins turn-start re-arm when no arm child is live and its idempotent single-cycle behavior, pins the input-preserving hidden next-turn delivery contract, pins the recovery handling handshake OMP performs before delivering that notification, and pins the single typed wake a refused handshake produces.
It also covers durable-row re-notification on session events, acknowledgement gating, queue-empty suppression, and the silent handover while the core still owns an undelivered close.
The opt-in `tests/fm-omp-primary-live-e2e.test.sh` proves a real OMP watcher wake reaches the session while its exact pending draft remains intact, and that an idle OMP primary runs a handling turn for that wake with no manual intervention.
`tests/fm-wake-queue.test.sh` covers durable-row acknowledgement and interrupted handling replay.
`tests/fm-watch-arm.test.sh` covers durable queue replay, real remote parent-replies ingestion into the authoritative status log, decision-only OPEN DECISIONS recovery, interrupted handling replay, generation-bound acknowledgement, a persistent live successor after recovery, a watcher close inside the handling window that must leave the printed acknowledgement valid, and the self-healing moved-generation acknowledgement that consumes its handled rows and names its remedy.
`tests/fm-watch-recovery-loop.test.sh` covers the once-per-generation announcement bound with the real Pi extension against a refused handling handshake, a handling successor that must surface a real crew event instead of going blind, and the bounded resurface: the arm-check streak counter, the count and elapsed-time bounds, the pane-loop resumption and diagnostic on a tripped bound, and the ack that retires the marker and sidecar together.
Pi and OMP share `bin/fm-primary-watch-core.ts` here, so that Pi-driven coverage exercises the same confirmation, retry, and typed-failure code OMP runs.
`tests/fm-watcher-lock.test.sh` covers verified-successor attach, recovery publication before stale-lock removal, the typed self-eviction failure, bounded and successor-linked lifecycle rows, and a SIGSTOP counterfactual that distinguishes a live PID from a stale beacon before classifying termination.
`tests/fm-subagent-pretool-check.test.sh` proves Claude retains only the non-status Bash seatbelts.
`tests/fm-claude-stop-autoarm.test.sh` covers the auto-arm's scope, stale and live session owners, unchanged AFK and need boundaries, single-flight, bounded failure retries, benign live-watcher cycle ends, one-notice failure episodes, and exit-2 translation.
It also covers generation-claim single-flight, stuck-claim supersession, superseded-owner silence, notice-marker refusal and retry, ownership-atomic episode reset, and the legacy upgrade shim; [`turnend-guard.md`](turnend-guard.md) owns those behavior contracts.
`FM_CLAUDE_LIVE_E2E=1 tests/fm-claude-stop-autoarm-live-e2e.test.sh` starts with the reproduced stale-lock state, runs session start first, completes two tokenless cycles, and checks the competing-live-owner negative control.
`tests/fm-turnend-guard.test.sh` covers the cooperative `--claude` guard, including monotonic failed-epoch progression, the integrated bounded fail-open, post-alarm continuation suppression, and positive recovery reset; [`turnend-guard.md`](turnend-guard.md#regression-coverage) lists that suite's full coverage, including the abandoned-claim cases.

## Active limits and verification

The goal is continuity without a Pi, OMP, or OpenCode model-memory re-arm step.
No zero-latency guarantee is claimed because lock verification, watcher startup, and bounded retry delays remain deliberate safety work.
OpenCode support targets persistent TUI sessions rather than headless `opencode run`.
Claude depends on the Stop `asyncRewake` rewake, Grok retains native background-completion notifications, and Codex retains bounded foreground checkpoints.

[`verification/supervision.md`](verification/supervision.md#watcher-continuity) records the current six-harness live evidence, the 2026-07-24 Stop-owned Claude auto-arm results, and exact opt-in commands.
