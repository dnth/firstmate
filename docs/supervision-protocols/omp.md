Mode: OMP native extension background wake.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
   After handling all emitted wakes and reconciling open decisions, unread status lines, and any STATUS OUTCOME BACKSTOP entry, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`; until then the work remains durable for idempotent re-handling after interruption.
   Every STATUS OUTCOME BACKSTOP entry stays pending until its printed `bin/fm-branch-outcome.sh deliver` receipt is recorded; relay the event to the captain, then run that exact command.
2. Confirm plain `omp` auto-loaded `__FM_OMP_PRIMARY_EXT__` from the repository's native `.omp/extensions/` directory.
3. If native discovery is unavailable, __FM_OMP_RESTART_SHORT__ and pass `-e __FM_OMP_PRIMARY_EXT__`.
4. First cycle only: make the one required `fm_watch_arm_omp` tool call.
   Use `/fm-watch-arm-omp` only as a human-entered fallback.
   Never run `bin/fm-watch-arm.sh` through OMP's bash tool because the primary safety check denies that foreground shape and extension-owned cleanup would be bypassed.
5. If the extension says no live session holds the lock, run `bin/fm-session-start.sh` to reclaim the session lock, then call `fm_watch_arm_omp` again.
   Run `bin/fm-session-start.sh`, and anything else that takes the session lock, as an ordinary bash call without `name`.
   A `name`d call runs under OMP's shared daemon broker, so [the session lock refuses it](../tmux-backend.md) and names the broker.
6. The extension starts `bin/fm-watch-arm.sh --restart`, keeps the child attached to the live OMP process, and owns every later successor launch.
   The tool and the fallback command return only after that child reports readiness, so a `watcher: FAILED` readiness timeout is a real failure to handle under step 12 rather than a slow success.
7. OMP `/new`, `/resume`, `/fork`, and session reload emit `session_switch`, replace the prior extension generation, and restore the watcher without a foreground watcher command.
   `/new` and `/resume` also append the session-start instruction exactly once to the new conversation, ahead of the restored watcher's first wake.
8. After an actionable child close, the shared watcher core rechecks session-lock ownership and verifies one successor before it delivers the follow-up notification; a replacement generation receives an actionable close whose prior delivery was not yet consumed.
9. Every `turn_start` re-asserts the extension-owned watcher cycle, so a turn that begins while no arm child is live - after a failed successor restore, an exhausted continuity retry, or a lock reclaimed without a follow-up arm - stays supervised for its whole duration instead of tripping `fm-guard.sh` mid-turn and waiting for the turn-end guard.
   The re-assertion is the same idempotent ensure the repair tool performs: a live arm child or a scheduled continuity retry is left unchanged, a lock this session does not own is refused, and the home-scoped watcher singleton prevents a second cycle.
10. Ordinary work, turn completion, and ordinary notification handling must not call `fm_watch_arm_omp` again because continuity is extension-owned.
11. An unexpected child close enters bounded exponential retry, and an exhausted retry or lost session lock is surfaced as a watcher failure.
12. Missing, failed, or unhealthy cycle only: drain queued notifications, inspect the failure, call `fm_watch_arm_omp`, and __FM_OMP_RESTART_SHORT__ if the integration is missing or stale.
13. Never use shell `&` for watcher supervision.
14. While the supervision branch is active, MAIN must claim the reserved backlog lease before every `tasks-axi` or direct `data/backlog.md` mutation, then release it after the mutation: `bin/fm-lease.sh claim backlog`, mutate, `bin/fm-lease.sh release backlog`.
15. A turn opened only by a watcher wake, or by an advisor note continuing such a turn, that has nothing captain-facing ends with exactly `…` (one ellipsis character) as its whole final message, never a no-change line; OMP shows nothing for it and, in the default `mechanical` recovery mode, does not re-prompt a final message that has text.
   Never use it in place of a real outcome, decision, PR-ready report, or failure; on a turn where the captain wrote, or an advisor continuation of one, the primary extension discards it so OMP asks for a visible answer.
16. Never use OMP's `wait` tool to wait for a background command: end the turn, and the command's result starts the next one, while a captain message that arrives meanwhile is read at once instead of queueing behind the wait.
   The primary extension refuses that `wait` in this session, and [the stop check](../turnend-guard.md) lets a turn end while a command that will resume it is still running.
   `wait` stays allowed while an agent you messaged this turn still owes you an answer, and while only agents are running.
   Task workers are not affected.
17. A supervision branch note that a PR merged means the branch has already run the task's cleanup, or says why it could not.
   Relay the landing to the captain with its full URL, finish whatever cleanup the note says was refused, re-evaluate queued work that waited on it, and re-project the session todo.
   If main already reported this landing after its own merge, it does not announce the merge again and relays only what is new, such as a refused cleanup.

For a persistent secondmate, the watcher in that secondmate home touches `state/.last-watcher-beat` at the start of every cycle.
The parent watcher treats a fresh, non-future secondmate-home beacon as positive liveness evidence when the secondmate is neither paused nor captain-held and its pane is idle between child polls, reading remote beacon age through a short bounded call with a forced-kill grace on the configured host route.
The parent watcher uses `FM_STALE_ESCALATE_SECS` (default 240 seconds) as the beacon-age bound, so a conclusive age at or beyond that bound, or a missing or invalid local beacon, still enters normal stale and wedge detection.
A remote probe that hits `FM_WATCH_REMOTE_TIMEOUT` or returns no usable answer is inconclusive evidence, never a stale verdict: it feeds one sustained-unreachable episode whose single alert names an unreachable host, not a wedged mate.
The [remote route liveness rule](../remote-secondmates.md#liveness) owns that episode, and the [watcher script header](../../bin/fm-watch.sh) owns the probe mechanics.

The integrated startup, blocking stop, primary safety, watcher, follow-up, and shutdown adapter lives at `__FM_OMP_PRIMARY_EXT__`.
Plain OMP discovers this tracked project extension natively from `.omp/extensions/` without Pi project trust or Pi event semantics.
`bin/fm-session-start.sh` validates the primary adapter marker and the supervision-branch marker against the live session-lock owner and their complete versioned extension/helper closures, then prints the exact restart fallback when either validation fails.

On an OMP primary that owns the fleet lock, a persistent in-process supervision branch absorbs the routine majority of eligible wakes and merges only outcomes requiring captain delivery back as one follow-up turn; it is default-on and inert when unused, and a broken branch degrades to today's wake-to-main path, so ordinary supervision handling here is unchanged (design: `docs/omp-supervision-branch.md`).
The architecture owner records the implemented fallback coalescing contract and bounded attended recovery ([OMP supervision branch](../omp-supervision-branch.md#main-fallback-re-entry-coalescing)).
Use that owner and the [runtime verification record](../verification/runtime-backends.md#omp-main-fallback-re-entry) for the aggregate recovery and evidence; this protocol does not duplicate the coalescing contract.
