# Firstmate portable test shards

`bin/fm-test-run.sh` owns portable lane composition and execution.
`bin/fm-test-isolation-proof.sh` owns the proven-isolated candidate set.

## Verification inputs

The current candidate timings came from the 2026-07-29 concurrent proof recorded in [fm-test-isolation-proof.md](fm-test-isolation-proof.md).
The proof ran 24 candidates with four workers and no failures.

| duration_ms | script |
|---:|---|
| 52939 | `tests/fm-x-mode.test.sh` |
| 48294 | `tests/fm-backend-herdr.test.sh` |
| 46788 | `tests/fm-arm-pretool-check.test.sh` |
| 34207 | `tests/fm-cd-pretool-check.test.sh` |
| 30771 | `tests/fm-captain-hold-lifecycle.test.sh` |
| 25365 | `tests/fm-crew-state.test.sh` |
| 15674 | `tests/fm-test-run.test.sh` |
| 15422 | `tests/fm-herdr-lab.test.sh` |
| 9065 | `tests/fm-composer-ghost.test.sh` |
| 8564 | `tests/fm-pr-merge.test.sh` |
| 6251 | `tests/fm-grok-harness.test.sh` |
| 5644 | `tests/fm-send-popup-settle.test.sh` |
| 5237 | `tests/fm-lint.test.sh` |
| 4816 | `tests/fm-tmux-submit-busy.test.sh` |
| 2945 | `tests/fm-pi-primary-types.test.sh` |
| 2911 | `tests/fm-send-settle.test.sh` |
| 2875 | `tests/fm-review-diff.test.sh` |
| 2747 | `tests/fm-send-strict.test.sh` |
| 2224 | `tests/fm-brief.test.sh` |
| 855 | `tests/fm-spawn-batch.test.sh` |
| 703 | `tests/fm-supervision-instructions.test.sh` |
| 581 | `tests/fm-ensure-agents-md.test.sh` |
| 248 | `tests/fm-transition-lib.test.sh` |
| 64 | `tests/fm-composer-lib.test.sh` |

## Parallel lanes

The two parallel lanes use longest-processing-time assignment from those measured durations.

| Lane | Script count | Estimated duration |
|---|---:|---:|
| `portable-parallel-1` | 11 | 162436 ms (~162.4 s) |
| `portable-parallel-2` | 13 | 162754 ms (~162.8 s) |
| imbalance | | 318 ms |

`bin/fm-test-run.sh` contains the exact ordered memberships in `list_portable_parallel_1` and `list_portable_parallel_2`.

## Portable serial remainder

`portable-serial` includes every `tests/*.test.sh` that is neither proven-isolated nor `real-herdr-gated`.
It keeps watcher, lock, AFK, real tmux, daemon, secondmate lifecycle, bootstrap, live-harness opt-in, GUI-backend, and other unproven work serial.
The portable-serial test set is derived rather than enumerated, so a newly added test lands here by default.
The per-shard membership snapshot below records the generated assignment for the current timing hints.

## Portable serial CI shards

The current hints are the per-script maximum measured across three nine-shard CI runs whose serial shards all passed: PR [51514732719](https://github.com/dnth/firstmate/actions/runs/51514732719), PR [51518385817](https://github.com/dnth/firstmate/actions/runs/51518385817), and main [51502695090](https://github.com/dnth/firstmate/actions/runs/51502695090).
Runs 51514732719 and 51518385817 each completed all 200 serial scripts, totaling 131m04.084s and 130m36.832s.
Run 51502695090 completed 198 scripts totaling 134m43.651s, because it predates the watch-triage split below; the three watch-triage hints come from the two PR runs alone.
Taking each script's maximum puts the hint sum at 8,491,372 ms (141m31.372s), so the projected shard totals sit at or above every source run.
`portable-serial-<k>of<n>` splits that remainder across `n` separate CI runners.
Each shard is still strictly serial in itself, and separate runners mean no two of these stateful scripts ever share a machine, so the split needs no concurrency isolation proof.

`bin/fm-test-run.sh` owns `n` and refuses any lane whose `of<n>` disagrees with it.
`.github/workflows/ci.yml` builds each lane name from `strategy.job-total`, which equals the length of its `matrix.shard` list, so changing the shard count in either file without the other is refused loudly instead of leaving part of the required suite unrun.

Assignment is longest-processing-time bin packing over per-script duration hints embedded in `bin/fm-test-run.sh`.
Hints only affect balance: the coverage guard keeps the partition complete and disjoint whatever they say, so a stale hint costs a slower shard rather than lost coverage.
A script with no hint gets the conservative `PORTABLE_SERIAL_DEFAULT_WEIGHT_MS` default.

### Why the cap needs ten shards

The 20-minute cap is a hang tripwire, not a budget.
The serial lane is wall-clock bound because every one of its scripts runs strictly serially in each shard, so a slow shard tracks its own aggregate work rather than one hanging test.
Eight shards could not hold the 15-minute target against observed variance when the lane summed 112m12.323s: that projected 14m02s per shard, and the eight-shard run [43153664458](https://github.com/dnth/firstmate/actions/runs/43153664458) already put shard 6 at 15m00.143s of scripts and 15m16s of wall time while its lone giant shard ran 11m50.746s of scripts against 13m29.087s projected.
That run's merge tree also carried a newly added serial test with no hint, which took the 20s default while costing 63,433 ms, so a stale hint hides most of a new test's shard time.
The lane has since grown to the 141m31.372s hint sum, which nine shards would split at 15m43s each, above that target.
Run 51518385817 showed what that costs: with nine shards balanced on fresh hints, a slower runner took shard 4 to 17m20s of scripts and 17m32s of wall time while the other eight finished between 12m09s and 15m39s of scripts.
Ten shards project 14m09.145s and stay at or below 13m59.143s when replayed against either PR run.

Evidence from the superseded seven-shard layout: on main run [42768866128](https://github.com/dnth/firstmate/actions/runs/42768866128), shard 2 ran 06:55:23-07:14:43 UTC, 19m20s wall for 19m06s of scripts, 40 seconds under the cap.
Its slowest script was `fm-watch-triage.test.sh` at 775,401 ms (12m55.401s) of that 19m06s, and the remaining scripts consumed the rest, so the overrun was aggregate growth rather than a hung test.
Job setup costs about 15s: that shard's run step started 8s after the job and the job completed 4s after the run step.
Earlier cancellations under six and seven shards had the same shape, with the 20-minute limit reached by different tests on different attempts ([38753521432](https://github.com/dnth/firstmate/actions/runs/38753521432) reached it in `fm-on`, `fm-watch-checkpoint`, and `fm-wake-drain-unread-status` across its three attempts).
Test assertions and the 20-minute cap are unchanged.

### Watch-triage split

`tests/fm-watch-triage.test.sh` grew to 1,099,533 ms (18m20s) on main run [51487452112](https://github.com/dnth/firstmate/actions/runs/51487452112), leaving its shard 18m42s of a 20-minute cap, and later runs reached the cap inside it.
It now defines every case but runs part 1, while `tests/fm-watch-triage-part2.test.sh` and `tests/fm-watch-triage-part3.test.sh` source it and run parts 2 and 3; the "parts" section at the end of the case file owns the lists and fails every part when a case is in no part or in two.
On runs 51514732719 and 51518385817 the three parts took at most 377,889 ms, 380,022 ms, and 387,249 ms, each on its own shard.
Changing the case file selects all three scripts under `--changed`.

### Required test fix

`resolve_ios_pending` in [fm-remote-secondmate-lifecycle-e2e.test.sh](../tests/fm-remote-secondmate-lifecycle-e2e.test.sh) now selects the captured acknowledgement by the pending request's correlation ID.
The previous selection excluded the first three result files and picked the last sorted result filename, which did not reliably identify the reply for that request.
Handling an unrelated result could leave an inheritance acknowledgement unresolved before the merged-PR reply assertion.
[Run 38770719267](https://github.com/dnth/firstmate/actions/runs/38770719267) failed that assertion without the correlation-ID selection; [run 38785253557](https://github.com/dnth/firstmate/actions/runs/38785253557) passed with it.
The fix preserves the assertions and changes only which captured reply is handled.

### Rebalanced duration profile

The ten-shard LPT assignment spreads 12 ms across all ten bins.
The last two columns replay the same membership against each PR run's own measurements; they are the only source runs that measured all 200 current scripts.

| Shard | Scripts | Projected script sum | 51514732719 | 51518385817 |
|---|---:|---:|---:|---:|
| 1 of 10 | 15 | 14m09.144s | 13m59.143s | 13m34.775s |
| 2 of 10 | 21 | 14m09.143s | 13m34.272s | 13m14.588s |
| 3 of 10 | 21 | 14m09.134s | 13m29.691s | 13m20.250s |
| 4 of 10 | 19 | 14m09.137s | 12m41.182s | 13m26.958s |
| 5 of 10 | 19 | 14m09.135s | 12m10.162s | 13m08.051s |
| 6 of 10 | 20 | 14m09.134s | 13m35.357s | 12m03.670s |
| 7 of 10 | 21 | 14m09.133s | 13m27.131s | 12m42.425s |
| 8 of 10 | 22 | 14m09.145s | 12m26.731s | 13m24.457s |
| 9 of 10 | 20 | 14m09.134s | 12m49.267s | 12m48.521s |
| 10 of 10 | 22 | 14m09.133s | 12m51.148s | 12m53.137s |
| Total | 200 | 141m31.372s | 131m04.084s | 130m36.832s |

The longest measured script is now `tests/fm-remote-secondmate-lifecycle-e2e.test.sh` at 723,245 ms (12m03.245s), so it no longer needs a shard to itself.

The current shard memberships below are generated from the same hints.

### Current shard membership

#### `portable-serial-1of10` - 15 scripts

```text
tests/fm-remote-secondmate-lifecycle-e2e.test.sh
tests/fm-omp-branch-supervision.test.sh
tests/fm-backend.test.sh
tests/fm-omp-relaunch-guard.test.sh
tests/fm-ext-ack-guard.test.sh
tests/fm-ext-needs-you-buttons.test.sh
tests/fm-send-secondmate-marker.test.sh
tests/fm-backlog-handoff.test.sh
tests/fm-capacity.test.sh
tests/fm-ext-bot-identity.test.sh
tests/fm-ext-gateway.test.sh
tests/fm-ask-user-authority.test.sh
tests/fm-devin-herdr-live-e2e.test.sh
tests/fm-omp-secondmate-live-e2e.test.sh
tests/fm-pi-primary-live-e2e.test.sh
```

#### `portable-serial-2of10` - 21 scripts

```text
tests/fm-watch-triage-part3.test.sh
tests/fm-bearings-snapshot.test.sh
tests/fm-session-start.test.sh
tests/fm-watch-recovery-loop.test.sh
tests/fm-runpod-lifecycle.test.sh
tests/fm-secondmate-sync.test.sh
tests/fm-secondmate-liveness.test.sh
tests/fm-busy-adapter-wiring.test.sh
tests/fm-omp-task-inbox-doorbell.test.sh
tests/fm-fleet-snapshot-view.test.sh
tests/fm-gate-refuse.test.sh
tests/fm-secondmate-lifecycle-e2e.test.sh
tests/fm-backend-cmux.test.sh
tests/fm-afk-return.test.sh
tests/fm-patch-review-reminder.test.sh
tests/fm-sessionstart-nudge.test.sh
tests/fm-afk-pi-herdr-return-e2e.test.sh
tests/fm-pi-compatible-family.test.sh
tests/fm-control-switch-model.test.sh
tests/fm-omp-relaunch-tmux-live-e2e.test.sh
tests/fm-opencode-primary-live-e2e.test.sh
```

#### `portable-serial-3of10` - 21 scripts

```text
tests/fm-watch-triage-part2.test.sh
tests/fm-ext-ask.test.sh
tests/fm-remote-reply.test.sh
tests/fm-boat-lifecycle.test.sh
tests/fm-remote-job.test.sh
tests/fm-dispatch-resolve.test.sh
tests/fm-pr-check-handoff.test.sh
tests/fm-afk-inject-e2e.test.sh
tests/fm-wake-drain-open-decisions.test.sh
tests/fm-remote-secondmate-parent-binding.test.sh
tests/fm-receipt-check.test.sh
tests/fm-session-lock-ancestry.test.sh
tests/fm-upstream-port-candidates.test.sh
tests/fm-backend-herdr-server-detach.test.sh
tests/fm-remote-secondmate-sleep-reconcile.test.sh
tests/fm-supervision-events.test.sh
tests/fm-pending-reply-sleep-reconcile.test.sh
tests/fm-omp-branch-bash.test.sh
tests/fm-gitignore-config.test.sh
tests/fm-omp-herdr-live-e2e.test.sh
tests/fm-codex-continuity-live-e2e.test.sh
```

#### `portable-serial-4of10` - 19 scripts

```text
tests/fm-watch-triage.test.sh
tests/fm-boat-lane-runner.test.sh
tests/fm-wake-drain-unread-status.test.sh
tests/fm-claude-stop-autoarm.test.sh
tests/fm-main-ci-watch.test.sh
tests/fm-vendor-auth-probe.test.sh
tests/fm-prepush-guard.test.sh
tests/fm-wake-drain-open-decisions-cursor.test.sh
tests/fm-treehouse-sweep.test.sh
tests/fm-ext-plugin-dest.test.sh
tests/fm-inbox.test.sh
tests/fm-herdr-session-cleanup.test.sh
tests/fm-nm-pr-unguarded.test.sh
tests/fm-subagent-pretool-check.test.sh
tests/fm-classify-decision-key.test.sh
tests/fm-calm-pi-extension.test.sh
tests/fm-backend-cmux-smoke.test.sh
tests/fm-omp-model-switch-live-e2e.test.sh
tests/fm-omp-launch-error-live-e2e.test.sh
```

#### `portable-serial-5of10` - 19 scripts

```text
tests/fm-spawn-dispatch-profile.test.sh
tests/fm-pr-review-manifest.test.sh
tests/fm-backlog-atomicity.test.sh
tests/fm-procevent.test.sh
tests/fm-watch-beacon-progress.test.sh
tests/fm-task-delivery.test.sh
tests/fm-remote-secondmate-update-restart.test.sh
tests/fm-send-resolve-key.test.sh
tests/fm-kimi-harness.test.sh
tests/fm-idle-sleep.test.sh
tests/fm-tangle-guard.test.sh
tests/fm-watch-checkpoint.test.sh
tests/fm-merge-local.test.sh
tests/fm-runpod-omp-auth.test.sh
tests/fm-omp-task-model-switch.test.sh
tests/fm-treehouse-status-read-only.test.sh
tests/fm-remote-omp-update-restart-live-e2e.test.sh
tests/fm-herdr-submit-confirm-live-e2e.test.sh
tests/fm-omp-worker-tmux-live-e2e.test.sh
```

#### `portable-serial-6of10` - 20 scripts

```text
tests/fm-ext-decision.test.sh
tests/fm-omp-primary.test.sh
tests/fm-python-pretool-check.test.sh
tests/fm-spawn-relaunch-dead-endpoint.test.sh
tests/fm-secondmate-safety.test.sh
tests/fm-public-followup.test.sh
tests/fm-task-inbox.test.sh
tests/fm-omp-fleet-hooks.test.sh
tests/fm-procevent-when.test.sh
tests/fm-tasks-axi.test.sh
tests/fm-inbox-result.test.sh
tests/fm-ext-watch.test.sh
tests/fm-remote-doctor.test.sh
tests/fm-git-strip-ai-trailers.test.sh
tests/fm-test-fixture-cleanup.test.sh
tests/fm-check-unregister.test.sh
tests/fm-remote-entrypoint.test.sh
tests/fm-omp-herdr-exit-live-e2e.test.sh
tests/fm-claude-stop-autoarm-live-e2e.test.sh
tests/fm-omp-compact-adviser-live-e2e.test.sh
```

#### `portable-serial-7of10` - 21 scripts

```text
tests/fm-ext-topic-threads.test.sh
tests/fm-ext-thread-autoname.test.sh
tests/fm-watcher-lock.test.sh
tests/fm-watch-arm.test.sh
tests/fm-remote-secondmate-trace-context.test.sh
tests/fm-landing.test.sh
tests/fm-runpod-pod-boot.test.sh
tests/fm-boat-routing.test.sh
tests/fm-pi-watch-extension.test.sh
tests/fm-turnend-guard.test.sh
tests/fm-busy-state.test.sh
tests/fm-budget.test.sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-tmux-smoke.test.sh
tests/fm-trace-context-lib.test.sh
tests/fm-gotmp.test.sh
tests/fm-test-isolation-proof.test.sh
tests/fm-operational-input.test.sh
tests/fm-omp-primary-live-e2e.test.sh
tests/fm-agy-live-e2e.test.sh
tests/fm-omp-branch-live-e2e.test.sh
```

#### `portable-serial-8of10` - 22 scripts

```text
tests/fm-teardown.test.sh
tests/fm-omp-secondmate.test.sh
tests/fm-ext-bridge.test.sh
tests/fm-bootstrap.test.sh
tests/fm-daemon.test.sh
tests/fm-trace-context-spawn.test.sh
tests/fm-spawn-worktree-settle.test.sh
tests/fm-fleet-sync.test.sh
tests/fm-remote-backlog-handoff.test.sh
tests/fm-pane-autoclose.test.sh
tests/fm-on.test.sh
tests/fm-update.test.sh
tests/fm-nm-pr-guard.test.sh
tests/fm-hermes-sandbox.test.sh
tests/fm-receipt.test.sh
tests/fm-upstream-port-skill.test.sh
tests/fm-upstream-port-reminder.test.sh
tests/fm-stall-recovery.test.sh
tests/fm-patch-review-skill.test.sh
tests/fm-quota-array-dispatch-live-e2e.test.sh
tests/fm-backend-herdr-focus-flash-e2e.test.sh
tests/fm-grok-stop-live-e2e.test.sh
```

#### `portable-serial-9of10` - 20 scripts

```text
tests/fm-hermes-harness.test.sh
tests/fm-nm-run-lib.test.sh
tests/fm-ext-waiting-pin.test.sh
tests/fm-wake-daemon-lifecycle-e2e.test.sh
tests/fm-omp-harness.test.sh
tests/fm-secondmate-restart.test.sh
tests/fm-spawn-pool-base-freshen.test.sh
tests/fm-ext-media.test.sh
tests/fm-backend-orca.test.sh
tests/fm-pending-reply.test.sh
tests/fm-shared-captain-inheritance.test.sh
tests/fm-send-turn-start.test.sh
tests/fm-guard-stale-banner.test.sh
tests/fm-idle-sleep-watch.test.sh
tests/fm-documentation-audiences.test.sh
tests/fm-omp-update.test.sh
tests/fm-treehouse-orphan-recovery.test.sh
tests/fm-hermes-live-e2e.test.sh
tests/fm-omp-branch-types.test.sh
tests/fm-backend-zellij-smoke.test.sh
```

#### `portable-serial-10of10` - 22 scripts

```text
tests/fm-secondmate-harness.test.sh
tests/fm-pr-check-security.test.sh
tests/fm-wake-queue.test.sh
tests/fm-boat-omp-auth.test.sh
tests/fm-agy-harness.test.sh
tests/fm-send-inbox.test.sh
tests/fm-runpod-routing.test.sh
tests/fm-teardown-endpoint-safety.test.sh
tests/fm-ext-thread-context.test.sh
tests/fm-ext-inbox-remove.test.sh
tests/fm-spawn-fm-home-export.test.sh
tests/fm-todo-project.test.sh
tests/fm-startup-memory-budget.test.sh
tests/fm-remote-herdr-launch.test.sh
tests/fm-omp-compact-adviser.test.sh
tests/fm-reflect-skill.test.sh
tests/fm-devin-adapter.test.sh
tests/fm-cleanup-skill.test.sh
tests/fm-send-secondmate-marker-herdr-e2e.test.sh
tests/fm-grok-continuity-live-e2e.test.sh
tests/fm-send-inbox-doorbell-live-e2e.test.sh
tests/fm-omp-busy-live-e2e.test.sh
```

To refresh after green runs, take the per-script maximum across the recent green runs you are using, replace the full hint table with those pairs, and regenerate the membership snapshot above from the same hints.
Taking the maximum rather than one run's value keeps the projections at or above every observed run.
A run from before the watch-triage split measured the whole suite under `tests/fm-watch-triage.test.sh`, so drop that row from such a run rather than letting it set part 1's hint.
Copy the generated assignments into the snapshot and run the partition guard.

```sh
# gh-axi run download has no artifact-name pattern, so this step uses gh.
for run_id in 51514732719 51518385817 51502695090; do
  gh run download "$run_id" -R dnth/firstmate \
    --pattern 'fm-test-timing-portable-serial-*' -D "/tmp/fm-serial/$run_id"
done
jq -sr '[.[].scripts[]] | group_by(.path)[] | [.[0].path, (map(.duration_ms) | max)] | @tsv' \
  /tmp/fm-serial/*/*/*.json | LC_ALL=C sort
for i in 1 2 3 4 5 6 7 8 9 10; do
  printf 'portable-serial-%sof10\n' "$i"
  bin/fm-test-run.sh --list --lane "portable-serial-${i}of10"
done
bin/fm-test-run.sh --check-coverage
```

## Coverage guard

`bin/fm-test-run.sh --check-coverage` verifies that both parallel lanes partition the proven-isolated set.
It also verifies that the parallel lanes, portable serial lane, and real-Herdr family are disjoint and cover every `tests/*.test.sh` script.
It separately verifies that the portable serial CI shards are non-empty, disjoint, and together equal the portable serial lane.

## Timing artifacts

Portable shards, each portable serial shard, and the Herdr lane upload runner-generated timing JSON.
`bin/fm-test-run.sh --aggregate-json` creates the combined summary artifact.
`.github/workflows/ci.yml` owns the exact artifact names and aggregation wiring.

## Local entry points

[CONTRIBUTING.md](../CONTRIBUTING.md) owns the local test policy and common entry points.
`bin/fm-test-run.sh --help` owns exact lane names, selection flags, and bounded `--jobs` mechanics.

## Timeouts

| Job | timeout-minutes | Rationale |
|---|---:|---|
| portable parallel 1/2 | 10 | The measured shard sums are about three minutes and the timeout is a hang tripwire. |
| portable serial 1-10 | 20 | The ten-shard assignment projects 14m09.145s per shard from the refreshed hints, leaving about 5m50s for setup and runner-load variance while keeping the timeout as a hang tripwire. |
| Herdr | 40 | The real-Herdr lane keeps its dedicated timeout. |

Timeouts are hang tripwires rather than expected healthy durations.
