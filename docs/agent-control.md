# Agent lifecycle control plane

Firstmate talks to a running agent two ways, and they are not the same channel.

The **data plane** is [`bin/fm-send.sh`](../bin/fm-send.sh): conversational text for the agent to read.
For a `kind=secondmate` target it always prepends the from-firstmate routing marker, because a secondmate is itself a firstmate and its reply must come back through the status path rather than a chat nobody reads.

The **control plane** is [`bin/fm-control.sh`](../bin/fm-control.sh): allowlisted lifecycle verbs addressed to an exact task id.

The split exists because the data plane's marking is exactly right for a message and exactly wrong for a lifecycle command.
A routing-marked `/quit` arrives as ordinary chat - `[fm-from-firstmate] /quit` - which the agent reasons about instead of executing.
The failure repeated across harnesses and homes, and the workaround (remember to use an unmarked send for agent-control commands, and improvise the right key or command per harness) lived only in agent prose, so it failed again every time a session did not happen to recall it.

## What the control plane owns

`bin/fm-control-lib.sh` owns the executable capability tables and can be sourced without side effects:

- The **verb allowlist**: `interrupt`, `exit`, `relaunch`, `switch-model`.
  There is no arbitrary-text and no generic raw-key entry point.
  A caller either names an allowlisted verb or is refused.
- **Per-harness mechanics**: the key that cancels a running turn, how many times it must be delivered, whether the composer needs clearing afterwards, the command that exits the agent, and which task kinds the adapter is verified to run.
  These were previously carried only in the [`harness-adapters`](../.agents/skills/harness-adapters/SKILL.md) skill's tool references, which now point here.
  `bin/fm-send.sh`'s `--key` path reads the composer-clear table from this owner too, rather than keeping a second copy of it.
- **Per-backend capability**: which named keys a runtime backend can deliver, and whether it has a recovery-grade agent-state classifier able to prove an agent stopped.

A recorded `harness=` is not always an exact adapter name: a task launched from a raw command records that command's basename instead.
`fm_control_harness_family` is the one place that prefix rule is stated, and an unrecognized value resolves to no adapter rather than being guessed into one.

## Verbs

| Verb | Effect | Postcondition |
| --- | --- | --- |
| `interrupt` | Deliver the harness's verified interrupt sequence while leaving the agent running. | Delivery succeeds while the endpoint still exists and the agent is still alive where the backend can classify that; cancellation is confirmed only from an adapter-owned acknowledgement and otherwise reports `cancel=unconfirmed`. |
| `exit` | Stop the agent, preserving the worktree and every uncommitted change, without explicitly closing the endpoint. | The backend confirms the agent stopped or proves the validated endpoint disappeared after exit delivery, and [busy-state retirement](architecture.md#busy-state-is-semantic-per-adapter) succeeds. |
| `relaunch` | Replace the running agent with a new one in the same worktree, reusing the endpoint when the backend supports it or allocating a fresh endpoint for OMP secondmates, on the exact recorded adapter or an explicitly chosen harness, model, and effort. | The new agent is alive on the endpoint published by the replacement launch, and the durable record names the harness and endpoint that are actually running. |
| `switch-model` | Change a live OMP worker's session model. | See the [verb header](../bin/fm-control.sh). |

An exit that delivers lifecycle input but cannot prove the agent stopped fails with `exit=unconfirmed`, reports the observed agent state and any interrupt cancellation claim, and never claims that nothing changed.
An endpoint already missing before exit delivery is refused, and disappearance after interrupt alone is insufficient to confirm exit.
If busy-state retirement fails after a confirmed stop, retry `exit` while the endpoint remains or use `relaunch` to recover a missing endpoint.
Interrupt never rewrites busy state as proof of its own success.
Claude exposes no lifecycle acknowledgement for a manual interrupt, so delivery succeeds with `cancel=unconfirmed` and its adapter-owned busy state remains as observed.
muse's session log records `terminal=cancelled` for the interrupted run, so the control plane reports `cancel=confirmed` only after observing that exact acknowledgement.

An interrupt is not complete until the composer is empty.
muse is the one verified adapter that restores the cancelled prompt back into its composer as real text, so its interrupt key is followed by a Ctrl+U clear; without it the next submitted line - including this plane's own exit command - would concatenate onto the restored prompt and submit both as one line.
The clear is refused before anything is sent when the recorded backend cannot deliver it.

A successful `exit` leaves a park record at `state/<id>.control-parked`.
In a home that opted in with [`config/control-park-stale-bound`](configuration.md#control-park-stale-alarm-bound-configcontrol-park-stale-bound), while the record stands and the endpoint holds no agent, the watcher treats that stop as deliberate rather than stale: it absorbs the endpoint's stale sightings and the `idle-with-open-work` probe, and rechecks it once per `FM_PAUSE_RESURFACE_SECS`.
Any spawn of the task, whether `relaunch` here, a direct `bin/fm-spawn.sh <id> --relaunch`, or a fresh `bin/fm-spawn.sh`, drops the record before the agent starts, and teardown drops it too.

**Teardown and discard are not verbs and will not become verbs.**
Removing a worktree or discarding work stays with [`bin/fm-teardown.sh`](../bin/fm-teardown.sh), which owns the landed-work test; delivery-triggered pane closure belongs to [`bin/fm-pane-autoclose.sh`](../bin/fm-pane-autoclose.sh).

**`resume` is not a verb.**
It is not deterministic across the verified adapters: codex and grok resume only from a session id printed at exit, opencode continues the most recent session for the cwd, and claude, pi, pi-signed, and kimi have no verified pane-resume contract.
`relaunch` covers the same need on every adapter, because the brief on disk - not a harness-private session - is the durable instruction.

## Transactional relaunch

`relaunch` runs as a transaction with a journal at `state/<id>.control-relaunch`, the prior record preserved beside it, and a ship or scout's prior instructions preserved when a progress note is appended.

1. **Resolve the profile.**
   An explicit `--harness`, `--model`, or `--effort` wins.
   Otherwise a `kind=secondmate` task re-resolves its durable `config/secondmate-harness` pin, including that file's optional model and effort tokens, exactly as every other respawn does - so setting the pin and relaunching is the ordinary way to move a secondmate's runtime.
   A ship or scout keeps the harness already recorded for it, because that harness comes from firstmate's dispatch-profile judgment at intake and must not be silently re-read from configuration.
   A recorded raw-command basename that differs from its resolved adapter cannot reproduce the command actually running, so relaunch refuses before the checkpoint unless the caller passes an explicit `--harness` to choose the replacement runtime deliberately.
   A harness change resets model and effort unless they are named too, because a model chosen for one adapter does not transfer to another.
2. **Safe checkpoint.**
   The recorded worktree must exist and be a worktree root; its head and dirty state are recorded.
   For a `kind=secondmate` task, the home's identity marker must match and its child records must be readable, so a relaunch can never strand child work behind an unreadable home.
   A secondmate's own crewmates run in their own endpoints and outlive its relaunch; the relaunched secondmate reconciles them from its home's durable records at startup.
3. **Record the note.**
   A ship or scout relaunch requires `--note`, because the replacement inherits the local copy but none of the conversation; the note is appended to the instructions it reads.
   A secondmate relaunch does not require one and never rewrites its standing charter.
4. **Stop the old agent** using the `exit` checks, then complete [busy-state retirement](architecture.md#busy-state-is-semantic-per-adapter) before proceeding.
   An endpoint the backend authoritatively reports missing counts as already stopped - there is no agent to stop - so the transaction journals that verdict and continues instead of refusing.
5. **Retire an OMP second mate's session artifacts** through `bin/fm-control-lib.sh`'s `fm_control_omp_secondmate_prepare_relaunch`, subject to the recovery checks owned by [configuration's harness support](configuration.md#harness-support).
   Without it the launch owner would refuse the replacement over its own predecessor's leftovers, so an OMP second mate launches fresh with `--secondmate` and its new endpoint is revalidated from the record the launch published rather than the retired one.
6. **Launch the replacement** through the spawn owner, which reuses the recorded worktree and normally the endpoint, or recreates the endpoint inside that worktree when the backend proves it gone.
   Standalone `fm-spawn.sh --relaunch` also enforces [busy-state retirement](architecture.md#busy-state-is-semantic-per-adapter) before publishing the replacement.
   A ship relaunch also recovers the recorded mode and yolo contract when the caller does not repeat them.
   For OMP ships and scouts, the launch owner accepts the prior task artifacts only after the recorded endpoint identity, worktree, and stopped state are proven, then restores the recorded OMP launch options for the replacement.
   The `fm-spawn.sh` header owns the ordinary-worker relaunch isolation boundary; secondmate homes remain exempt.

Switching harness is therefore one ordinary relaunch rather than a separate mechanism.

The watcher-triggered stall-recovery path uses the same transactional relaunch under its lifecycle lock, but only for a positively absent endpoint (dead or missing) - a live worker is never interrupted and always escalates; the custody and verdict contract lives in [`architecture.md`](architecture.md#event-driven-supervision).

### Failure and rollback

- A refusal **before** the agent is stopped leaves the checkpointed durable record and the instructions byte-identical.
- A launch failure **after** the agent is stopped restores the prior durable record, keeps the progress note so a later recovery still has it, marks the journal `failed:launching`, and reports plainly that no agent is running and where the work is preserved.
- If the launch owner already published the new record but no running agent can be confirmed, the new record is kept: the task is recorded on the new harness with no agent confirmed, which is exactly what recovery reconciles.
  Rewriting it back to the old harness would be a second, worse inaccuracy.

## Fail-closed boundaries

- Targeting is exact.
  Only a bare task id with a `state/<id>.meta` record in this home is accepted, and that record must pass the shared endpoint-identity validation.
  A legacy `fm-<id>` window label, an explicit `session:window` endpoint, and a record whose `endpoint_task_id` names another task are all refused.
- A remotely placed secondmate is refused by name.
  Its agent runs on another host, so none of the postconditions this plane verifies could be read for it here; local endpoint validation would refuse the record regardless, because `window=remote:<id>` can never match a local backend's required shape.
  Drive that lifecycle on its own host and reconcile it through the secondmate recovery path.
  For `relaunch` that host-side drive is `bin/fm-on.sh <id> fm-remote-secondmate-control.sh relaunch ...`, whose host-local leg runs this same plane against a record that is ordinary and local there, so every checkpoint, journal, rollback, and postcondition below applies unchanged ([`docs/remote-secondmates.md`](remote-secondmates.md)); `interrupt` and `exit` have no such route.
- An unverified harness is refused rather than guessed at.
- An implicit relaunch from a prefixed raw-command basename is refused before the agent or durable state is touched because its original launch command cannot be reconstructed.
- An adapter that is not verified for this task's kind is refused **before** the running agent is stopped, not after.
  Muse is a crewmate and scout adapter only, so relaunching a secondmate onto it refuses while its agent is still up rather than leaving that secondmate with no agent when the launch owner refuses.
- A backend that cannot deliver the harness's interrupt key, or the composer clear that key needs, is refused rather than sent a different key.
  Orca's terminal API exposes only an interrupt and an Enter, so it can deliver neither Escape nor Ctrl+U.
- `exit` and `relaunch` require a backend with a recovery-grade agent-state classifier - tmux and herdr - because without one the "the agent stopped" postcondition cannot be proven.
  zellij, orca, and cmux are refused rather than reported as successful blind.
- An ambiguous or unreadable endpoint state refuses.
  Only a positively classified state acts.
- `fm-spawn --relaunch` independently refuses unless the recorded endpoint is positively agent-free and its shell is sitting in the recorded worktree, so a replacement can never join a live agent or start outside the copy holding the work.
  When the backend authoritatively proves the recorded endpoint itself is gone - tmux `missing`, or a Herdr pane read that cannot be interpreted while `herdr status --json` reports `.server.running: false` - there is no live pane to ask for a cwd, so the cwd probe is skipped and the endpoint is recreated inside the recorded worktree instead, and only after the task proves it still owns that worktree through its durable `fm-<id>` Treehouse lease; a slot-owner claim alone is insufficient because it can outlive the lease.
  zellij and cmux have no agent-state classifier, but `fm_backend_endpoint_absent` gives each a structural absence proof - the recorded session or workspace and its pane or surface are verifiably gone - which licenses the same recreate-in-recorded-worktree path, while a present endpoint on either backend still refuses because their only cwd read would inject a probe into the live harness.
  A Herdr live endpoint whose foreground shell has drifted out of the recorded worktree gets exactly one `cd` back; only a shell that will not go refuses.
  Every other outcome - a live agent, an ambiguous or unreadable endpoint state, an unverified backend verdict, a foreign or missing or unprovable worktree - refuses unchanged.

## Capability matrix

Backend capability comes from each adapter's real surface, not from a policy choice.

| Backend | Escape | Enter | Ctrl+C | Ctrl+U | Recovery-grade agent state |
| --- | --- | --- | --- | --- | --- |
| tmux | yes | yes | yes | yes | yes |
| herdr | yes | yes | yes | yes | yes |
| zellij | yes | yes | yes | yes | no |
| cmux | yes | yes | yes | yes | no |
| orca | no | yes | yes | no | no |

Per-harness interrupt keys, repeat counts, composer clears, exit commands, and supported task kinds live in `bin/fm-control-lib.sh`; the restart and update tests exercise the supported lifecycle contracts.
The empirical basis for each adapter's value is the `harness-adapters` skill's verification record for that adapter.

## Verification

- `tests/fm-stall-recovery.test.sh` - exit confirmation when an owned endpoint disappears after exit delivery, with an unrelated endpoint left untouched.
- [`tests/fm-spawn-relaunch-dead-endpoint.test.sh`](../tests/fm-spawn-relaunch-dead-endpoint.test.sh) covers proven-gone endpoint recreation in the recorded worktree across tmux, Herdr, zellij, and cmux, the lease-ownership gate, Herdr shell recovery, and refusal for live or unprovable endpoints.
  It also exercises retirement on exit and replacement and rejects late events after a harness switch.
- `tests/fm-omp-relaunch-guard.test.sh` - primary home, code root, and project checkout refusals, Git-location spoofing, isolated standalone clone acceptance, and OMP artifact/profile recovery.
- `tests/fm-secondmate-restart.test.sh` - the persist gate, restart capability routing, local and remote control-plane relaunches, already-current versus unprovable runtime behavior, and a local OMP restart after an update changes its loaded extension closure.
- `tests/fm-update.test.sh` - fast-forward classification, live secondmate restart/nudge sets, and stopped or malformed endpoint handling.
- `tests/fm-remote-secondmate-lifecycle-e2e.test.sh` - host-local remote lifecycle control, including OMP endpoint binding and SSH unknown-state handling.
- `tests/fm-remote-secondmate-update-restart.test.sh` - the remote OMP binding matrix for the restart persist request and an end-to-end update across an extension change followed by the persist-gated restart.
- `tests/fm-remote-omp-update-restart-live-e2e.test.sh` - opt-in (`FM_OMP_REMOTE_UPDATE_LIVE_E2E=1`) real OMP and Herdr proof of the same update-then-restart path in a guarded lab; [the runtime verification record](verification/runtime-backends.md#remote-omp-update-and-restart) holds its latest result.
