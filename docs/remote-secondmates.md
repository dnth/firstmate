# Remote second mates

Remote second mates place a whole persistent Firstmate home on another SSH-reachable host.
The primary still owns routing and supervision, while the remote home owns its own projects, backlog, and workers.
Firstmate does not support placing an individual worker remotely or failing a remote route over to a local replacement.

The remote second-mate agent itself always runs on the [Herdr backend](herdr-backend.md) in the shared `fm-remote` session, and every path that provisions or launches one refuses a host that is not ready for it.
`fm-remote` is reserved for remote fleet work and must not be used for personal work.
The user's interactive Herdr session remains `default` and is not a remote-secondmate prerequisite.
On macOS, Herdr's remote-session server belongs to the host's own GUI login session rather than to the SSH connection; on Linux, the doctor starts the server headlessly in the account runtime.
In both cases, the agent's endpoint survives every disconnection the primary's supervision depends on.
Local second mates are unaffected and keep their ordinary backend and session selection, as do the workers a remote second mate supervises inside its own home.
A remote host may optionally be ephemeral rented compute rather than a permanent machine; [`runpod-secondmates.md`](runpod-secondmates.md) and [`boat-secondmates.md`](boat-secondmates.md) own their provider-specific bootstrap and compute lifecycles, while this page's routing and safety contracts apply unchanged.
The RunPod page owns its OMP auth broker and hard workstation-online dependency, while the Boat page owns its separate provider lifecycle and credential custody requirements.

## Prerequisites

Configure an SSH alias in the primary account's normal OpenSSH configuration.
Use ordinary public-key authentication, strict host-key verification, and a dedicated remote account where practical.
Do not enable agent forwarding for Firstmate.
`fm-on.sh` also disables agent forwarding, forwarding setup, and configured `SendEnv` patterns on every call, and arms a bounded SSH connect timeout and dead-peer detection so an unreachable or vanished host (a reboot, a dropped link) fails within a bounded window instead of hanging indefinitely; its [script header](../bin/fm-on.sh) owns the connect timeout and keepalive defaults and environment overrides.

Clone Firstmate on the remote host at an absolute code-root path.
Expose that clone's fixed entrypoint on the account's non-interactive SSH `PATH`, for example:

```sh
mkdir -p ~/.local/bin
ln -s /absolute/path/to/firstmate/bin/fm-remote-entrypoint.sh ~/.local/bin/fm-remote-entrypoint.sh
```

The symlink has to land on a directory the remote account's non-interactive SSH `PATH` already searches.
`~/.local/bin` works on hosts whose default account `PATH` includes it; on hosts where it does not, install the symlink somewhere the default `PATH` already reaches, such as `/usr/local/bin`.
Verify with `ssh <alias> 'command -v fm-remote-entrypoint.sh'` before seeding; the doctor reports an unreachable entrypoint as a readiness gap.

The entrypoint accepts encoded argv for genuine executable `bin/fm-*.sh` files only.
It never accepts a shell command string.
The readiness-owning doctor runs over this plain SSH bootstrap so read-only mode can report worker gaps and `--fix` can install or repair the worker.
The entrypoint authorizes that bootstrap with normal git tracking when git resolves and with its pinned doctor digest when doctor must report that git itself is missing.
After setup, every other command verifies Firstmate's account-owned remote job worker, stages the encoded argv and stdin bytes, waits for its result, and relays stdout, stderr, and the exit status separately.
On macOS the worker is `dev.firstmate.remote-job`, an Aqua-scoped LaunchAgent at `~/Library/LaunchAgents/dev.firstmate.remote-job.plist` with logs under `~/Library/Logs/`.
After that bootstrap every non-doctor `fm-on.sh` target runs through that worker in the remote account's Aqua session on macOS or directly in the account runtime on Linux, never in the SSH process or a Herdr pane.
The worker runs one staged job at a time and preempts a running reply long-poll as soon as any command other than another reply long-poll is queued, so interactive commands and startup checks are never serialized behind a poll window.
`bin/fm-remote-job-lib.sh` owns that preemption contract, and a preempted poll is indistinguishable from one whose wait window closed with no data, so the re-armed poll loses nothing.
Linux uses the same queue and worker protocol without the Aqua-session requirement.
The remote account must provide the required toolchain, the selected worker runtime, the selected session backend, and credentials that work on that host.
A remote second-mate home is a full Firstmate home rather than a pane host, so its own bootstrap requires the [universal toolchain and Herdr backend delta](configuration.md#toolchain), plus the selected agent harness such as `omp`.
`bin/fm-bootstrap.sh` owns the exact floors and the probe behavior; the doctor's required tier below is only the minimum the remote control path itself verifies.
Project origin URLs recorded by the primary must be reachable from the remote account because projects are cloned on that host rather than copied from the primary.

Provisioning never installs or copies forge credentials onto a remote host, and Firstmate adds no mechanism that would; whether the remote account authenticates GitHub there is the operator's decision.
Crew and project dispatch inside a remote second-mate home is gated on `gh auth` in that account.
Without forge authentication the remote second mate still runs, does local and scratch work, and refuses delegated project work.

### OMP first-run setup

Verified against OMP `omp/18.4.4` on 2026-10-03.
In the installed native binary's `@oh-my-pi/pi-coding-agent` source, `packages/tui/src/setup/wizard.ts` reads `Bun.env.OMP_SKIP_SETUP` during setup-scene selection, with the setup scenes under `packages/tui/src/setup/scenes/`; Firstmate sets `OMP_SKIP_SETUP=1` on every verified OMP launch so a fresh non-interactive SSH account cannot stop in the first-run wizard.
If the doorbell or session bind does not appear, the launch fails with the visible pane tail.
Only a doorbell timeout can suggest an unhonored setup bypass, gated by the OMP identity check owned by [`fm_pane_launch_omp_observed`](../bin/fm-pane-launch-lib.sh); a missing marker alone does not establish whether OMP started or why it failed.

## Non-interactive tool contract

No login or interactive shell ever runs on the remote host, so `~/.profile`, `~/.bashrc`, and `~/.zshrc` never contribute to the runtime `PATH`.
`bin/fm-remote-job-lib.sh` is the single owner of the worker `PATH` and builds it by filesystem discovery rather than by evaluating shell startup files.
The authorized child sees `<remote-root>/bin` first, then a genuine account `~/.local/bin`, the nvm default version bin, asdf shims and install bins, mise shims and install bins, Nix directories, Homebrew directories, and the system tail `/usr/bin:/bin:/usr/sbin:/sbin`.
Nvm selection follows the filesystem `alias/default` chain and chooses the highest matching installed semantic version, falling back to the highest installed semantic version when the alias is absent or has no installed match.
An nvm `system` default adds no nvm version bin, so the later system directories provide Node.
The Nix and package-manager order after version-manager discovery is `~/.nix-profile/bin`, `/etc/profiles/per-user/<account>/bin`, `/run/current-system/sw/bin`, `/opt/homebrew/bin`, and `/usr/local/bin`.
Exact repeated entries are omitted.
For the three Nix locations, a final `bin` symlink is resolved to its physical directory, while a path reached through symlinked ancestors remains in its documented position.
Other final-component symlink directories, including `~/.local/bin`, are excluded.
The entrypoint resolves `git` only from the operator portion before prepending `<remote-root>/bin` for the authorized child.
A checkout-local `bin/git` therefore cannot authorize an untracked command, and a host with no operator `git` receives an install-or-wrapper diagnostic before command execution.

The filesystem discovery normally finds tools installed by nvm, asdf, or mise without starting their shell hooks.
When a required tool remains discoverable only through one of those managers, `fm-remote-doctor.sh --fix` may create a Firstmate-owned wrapper in `~/.local/bin` that executes its selected absolute target.
It never overwrites a wrapper or other file it does not own, and it never installs a package.
An operator can use the same wrapper shape when a tool needs a manual selection:

```sh
mkdir -p ~/.local/bin
cat > ~/.local/bin/tasks-axi <<'SH'
#!/usr/bin/env bash
tool_bin="$HOME/.nvm/versions/node/<selected-version>/bin"
PATH="$tool_bin:$PATH"
exec "$tool_bin/tasks-axi" "$@"
SH
chmod +x ~/.local/bin/tasks-axi
```

Replace the placeholder with the remote account's selected nvm version.
For asdf or mise, use the same shape with the selected version's absolute `bin` directory, one wrapper per tool the remote home actually needs.
The wrapper must execute that absolute target rather than resolving its own name again through `~/.local/bin`.

## Readiness, repair, and the human steps

`bin/fm-remote-doctor.sh` is the single owner of what "ready for a remote second mate" means.
Check any host against it directly:

```sh
bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh
```

That run is read-only.
It prints the exact `PATH` its own entrypoint launch produced, executes its required-tool probe through the installed worker when one is available, reports where each required and optional tool resolved, then reports one line per readiness check.
Each gap is tagged `fixable:` when `--fix` can close it or `human:` when only a person at that machine can, and every gap is followed by an `action:` line naming the exact step.
Any remaining gap exits non-zero.
The script's own header owns the full line protocol.

`--fix` repairs only the automatable gaps and is safe to rerun:

```sh
bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh --fix
```

Over the plain SSH doctor bootstrap, it writes and reloads the Firstmate-owned `dev.firstmate.remote-job` and `dev.firstmate.herdr.fm-remote` launch agents on macOS, both scoped with `LimitLoadToSessionType=Aqua` and bootstrapped in `gui/<uid>`.
On macOS the `dev.firstmate.herdr.fm-remote` launch agent runs the server through `bin/fm-remote-herdr-launch.pl`, which makes it its own session leader so Herdr reports `detached_server_daemon: true`.
Herdr saved machines refuse a server that is not detached, so the Mac host cannot be added as a saved machine without this.
On Linux it starts the account worker directly and fully detaches the Herdr server from the invoking process group and inherited pipes, so repair returns once the server is healthy.
It recreates the `~/.local/bin/fm-remote-entrypoint.sh` symlink when it is absent and creates only Firstmate-owned required-tool wrappers that it can prove resolve to a version-manager target, stopping after one harness satisfies the at-least-one requirement.
It never installs packages or overwrites a non-Firstmate file at a reserved wrapper path.
The dedicated Herdr launch agent owns only the remote-secondmate `fm-remote` server and does not inspect, rewrite, start, stop, or require the user's interactive `default` session or its `dev.firstmate.herdr` launch agent.
It re-derives every check from the host afterwards, so what it prints is the state after the repair rather than the intent of one.

These steps are never automated because SSH cannot create a GUI session from nothing and readiness does not inspect vendor credential stores.
The doctor reports host gaps it can prove, while each runtime's vendor login remains an explicit operator step.

- The first console login on that Mac, and automatic login in System Settings > Users & Groups when the machine runs headless and must come back on its own after a reboot.
- FileVault, which holds a reboot at pre-boot authentication before any login session exists.
- Installing any missing required tool that no safe wrapper can resolve.
- The required remote tool set is `git`, `jq`, `herdr`, compatible `tasks-axi`, `treehouse`, and at least one of `omp`, `claude`, `codex`, `opencode`, `pi`, `pi-signed`, `grok`, or `kimi`.
- Each worker runtime's own `/login`, and any keychain password prompt that login needs.

### The parity tier

That required set is the minimum checked by the remote control path; the [prerequisites](#prerequisites) own the full-home toolchain requirements.
A host expected to do everything a local second mate and its crews do needs more, and `--parity` is the opt-in second tier that checks it:

```sh
bin/fm-on.sh <secondmate-id|ssh-alias> fm-remote-doctor.sh --parity
```

It reports one `parity <tool>=<path>|MISSING` line per parity tool, records a `parity-toolchain` check, and records a `parity-durable-home` check that a host declaring only part of its filesystem durable keeps its account home inside that part, because otherwise every completed login is lost the next time the host is replaced.
A host declares that durable root in `/etc/firstmate/durable-root`; where the file is absent the whole host persists and the check is skipped.

The tier is opt-in because it extends the doctor's required control-path checks rather than replacing the full-home prerequisites.
Without `--parity` the report and the verdict are unchanged.
`--parity` reports gaps and never installs, exactly like the required tier; [`runpod-secondmates.md`](runpod-secondmates.md) covers the host that provisions that set for itself.
That page also owns the RunPod-specific informational parity note.

Firstmate never writes an auto-login password, never changes FileVault, and never stores an account password.
A file at `~/.local/bin/fm-remote-entrypoint.sh` that is not Firstmate's own symlink is reported for the operator to inspect and is never overwritten.

## Provision a route

Create and fill the normal secondmate charter first, then run:

```sh
bin/fm-remote-home-seed.sh <id> <ssh-alias> <remote-root> <remote-home> {<project>...|--no-projects}
```

`<remote-root>` is the remote Firstmate code clone that supplies tracked scripts.
`<remote-home>` is a separate absolute path for the persistent secondmate home and must not overlap the code root.
The seed records `host:`, `root:`, and `home:` in `data/secondmates.md`, gates the host on readiness, sends a bounded manifest, and lets the remote host clone its own Firstmate home and project origins.
Readiness starts with a read-only check; when that check reports a gap, it runs `--fix` and then a second read-only check whose verdict decides, so the operator never has to run the repair by hand and a repair is never trusted on its own word.
A host that stays red prints the doctor's remaining gaps and their operator steps, restores the registry, and creates nothing on the remote host.
It does not copy project trees or the primary process environment.
A known provisioning failure rolls back the new route, while SSH exit 255 preserves it because remote completion is unknown and must be reconciled on the same host.

Seeding also writes a durable `.fm-secondmate-parent` record next to the home's `.fm-secondmate-home` identity marker, naming this home's route to its parent as `local` or `remote`.
The promised-public-reply subsystem is same-filesystem by construction, so a remote route can never carry a delegated public-reply promise; `bin/fm-teardown.sh`'s cleanup gate reads this record to treat a remote parent as out of scope rather than an unresolved binding.

Local secondmates keep the existing route form and need no migration.
A fleet may contain local and remote routes together.
Use `bin/fm-home-seed.sh validate` to validate either form.

## Normal operation

Launch or recover the remote second mate with the same command used for a local route:

```sh
bin/fm-spawn.sh <id> --secondmate
```

The primary resolves both configured secondmate profiles, runs the same readiness gate the seed runs, transfers the inherited-material allowlist, and asks the remote host to select from current host-local quota and launch on Herdr in `fm-remote`.
[`runpod-secondmates.md`](runpod-secondmates.md) owns the provider-specific crew route that converges after this inherited transfer.
The remote response supplies the actually launched harness, model, effort, and fallback metadata for the primary record; reusing an already-live endpoint preserves that stored profile instead of relabeling it from a new request.
All remote secondmates on one host share `fm-remote` and retain separate `2ndmate-<id>` workspaces inside it.
An explicit request for any other backend is refused rather than honored, and the remote host refuses one too; a remote relaunch pins the replacement to Herdr like launch does and refuses a recorded endpoint on any other backend.
An existing remote endpoint recorded in another Herdr session, including `default`, is classified as unverified and left untouched; launch, liveness recovery, control, and retirement refuse it until an operator explicitly migrates it instead of attempting a live cutover.
A launch after a host has drifted out of readiness fails with the doctor's own gap text instead of leaving a half-created endpoint.
OMP is accepted for the remote second-mate agent itself, as either the primary or configured fallback harness, through the same verified-adapter boundary as the other supported harnesses.
For OMP startup refusals, follow the provider-error and unmet-binding diagnostics documented in the [`fm-spawn.sh` header](../bin/fm-spawn.sh), which owns acknowledgement failure reporting and recovery guidance for local and remote launches.
Raw launch commands are not accepted for remote secondmates.
`--prewalk-into` remains unavailable for remote secondmates because the remote control protocol does not carry a Prewalk target.
Backends that already refuse secondmate launch, currently Orca and cmux, remain unsupported on the remote host.

Startup liveness recovery relaunches a dead or missing remote second mate through this same command, so recovery passes the same readiness gate rather than a weaker one.

### Compute wake and agent restoration

A compute stop does not keep the second-mate agent, so routed delivery to a Boat or RunPod placement probes the endpoint after waking the host and restores a non-alive endpoint through the ordinary readiness, launch, and retained-session bind gate before sending the request.
Delivery rechecks the host and endpoint under the delivery lock after restoration and refreshes the actual harness under that lock, including when another sender restored the agent, so restored OMP results use OMP's delivery semantics.
If restoration or the final endpoint check cannot prove readiness, the request is not delivered and the command reports the required reconciliation; an unknown restoration requires same-host reconciliation rather than resending.

### Routed requests

The startup state and route probes also tolerate a missing `.fm-secondmate-home` marker when the remote endpoint metadata still binds the requested id, so a markerless route is classified from its Herdr endpoint instead of being mistaken for an unreadable host.
Ordinary launch, send, and retirement still require the seeded-home marker, while the dedicated reconcile-send path accepts a markerless home only after endpoint identity validation.
A markerless remote route is also reconciled by `bin/fm-secondmate-reconcile.sh` using its sampled host as the identity guard, with final delivery and cooldown revalidation.

Send routed requests normally:

```sh
FM_HOME=<primary-home> bin/fm-send.sh fm-<id> '<request>'
```

For an OMP secondmate, ordinary routed text reselects the exact remote task and writes only its canonical durable inbox.
Before enqueue or notification, the remote control binds the seeded home identity, endpoint task, retained OMP session, tracked primary-extension closure, loaded extension instance, and canonical launch paths.
Payload text and handled acknowledgement remain in that inbox, while the loaded extension delivers only its constant doorbell through `sendMessage(..., { triggerTurn: true })`; neither composer text nor Enter transports or proves the request.
The extension claims delivery only when a `turn_start`/`agent_start` opens while the request is parked, and a doorbell the runtime deferred to append-only is re-driven through `sendUserMessage` only after the bounded grace expires without a turn; that re-drive is not a receipt, so an unresolved or turn-unproven attempt leaves a durable `.unproven` marker for the next ring instead of creating an `.acked` tombstone (`architecture.md` owns the full contract).
Once a delivery receipt is consumed, it remains as a generation-scoped `.pending.acked` tombstone, so a later ring reports delivery without republishing or sending another doorbell.
The send's success boundary is the durable inbox record, never the agent's later `handled/` move: once the record is durable and the ring has run, the send returns exit 0 and prints one machine line - `request=<corr> record=<NNN> state=recorded|handled`, `state=handled` when the record is already under `handled/` - without waiting for acknowledgement.
An unavailable programmatic delivery returns exit 6 with the request durably queued, and the machine line still reports the record.
A doorbell queued without a receipt still returns exit 0 for the durable record, because the record itself is the delivery boundary.
An identity or extension mismatch returns exit 9 before notification and requires reconciliation rather than resend, except for the prior-closure case below.
The restart-marked, parent-correlated, non-slash persist request `bin/fm-secondmate-restart.sh` sends before restarting a mate is the one routed request that may bind to a superseded closure.
An update that changes the primary-extension closure leaves the running session on the closure it loaded, so without that exception the restart could never ask the session to persist its open work.
The mismatch must be explained by the home itself: its tracked closure must be HEAD's committed closure, and the loaded closure must be the committed closure of an earlier position on the HEAD reflog's fast-forward chain, within a fixed bound of 64 distinct earlier positions.
Every earlier position must be an ancestor of the next; a rewind, non-fast-forward move, missing reflog, uncommitted tracked closure, or loaded closure absent from that bounded chain is refused.
Git appends that reflog entry in the same operation that moves HEAD, so the record cannot lag or lead the update, and it also explains a session updated before this rule existed.
Ordinary messages, fallback re-read nudges, slash commands, and persist requests without their parent correlation retain the exit 9 refusal before enqueue or notification on a closure mismatch.
The exception leaves every other identity, endpoint, session, and launch-path check in force.
After the correlated persistence answer arrives, the restart uses the separate lifecycle control plane to stop and relaunch the session; an ordinary routed `/exit` cannot use the prior-closure exception.
A delayed or missing `handled/` acknowledgement is never a send failure; the parent's pending-reply expectation simply keeps waiting for the correlated reply on its ordinary recovery schedule.
The existing typed `/exit` path keeps its separate `delivered-no-turn` exit 4 and `delivered-no-turn-persistence-failed` exit 5 behavior.

Marked requests keep the existing correlation contract.
The remote charter appends replies to `state/parent-replies.status` in the remote home.
The remote charter also names its steering inbox as `state/parent-route/<id>.inbox` in the remote home, the durable inbox the routed OMP transport writes to, so it never names a parent-home path the remote host cannot reach.
A process-event source performs a non-destructive, cursor-anchored delta read; the runner's `autohandle` seam then ingests, acknowledges, and re-arms each capture deterministically - no agent turn is required - and `ensure-armed` converges the same invariant for a live route that lost its registration inside the watcher cycle.
Ingest validates each payload line independently: a bounded lifecycle status line must be well-formed UTF-8 without controls (except TAB), invisible or reordering format characters, or Unicode line or paragraph separators, and carries zero or more space-delimited `[key=...]` or `[corr=...]` tokens before the colon.
A rejected line's exact bytes are kept under `state/remote-replies/<id>.quarantine/` and reported once with a parent-authored `blocked` line naming the reason, byte count, and SHA-256; rejected bytes never reach the status channel and the cursor still advances past them, so one malformed line cannot wedge later replies.
It resolves marked parent requests only from accepted lines carrying their explicit exact correlation token, fetches only referenced `data/*.md` documents through the confined reader, and appends each accepted line at most once to the primary status channel.
Pending-reply sweeps skip settled records, and a still-open record finds its correlated reply and its own reserved decision with a fixed-string search of the parent status rather than a line-by-line parse; only a record whose exact legacy keyless blocker appears in the log still folds the whole log.
A failed document fetch fails the handle so autohandle retries it; consecutive failures per sequence escalate once at `FM_REMOTE_REPLY_AUTOHANDLE_FAILURE_LIMIT` (default 3).
Bracketed content outside that token set, including arbitrary keys, glued tokens, whitespace, or colons inside token bodies, is rejected.
The source log is never truncated or consumed.
A captured delta cannot be `handled` before it was ingested - the runner's `handled-gate` seam requires an ingest receipt, cursor coverage, or a recorded continuity break.
A shortened or changed prefix stops the relay, writes a durable `state/remote-replies/<id>.continuity-broken` marker naming the sequence and reason, and keeps the route pinned until an operator rebases the cursor.

Screenshots and recordings a remote second mate's crew saves are not relayed automatically: the primary copies one back on demand with `bin/fm-ext-media.sh pull <id> <data-or-state-path>`, in bounded ranged reads that must match the remote file's size and digest, and then screens and posts it like local media under the [outbound media contract](configuration.md#outbound-media).

### Landing owner

A remote second mate sleeps between turns and its merge poll runs only while it is awake, so the primary owns the landing of every PR the mate reports.
When the reply relay ingests an accepted `done` line that reports `PR <url>`, it passes the line to `bin/fm-landing.sh ingest`, which files a primary-owned landing record and arms the ordinary merge poll on it.
A first report of a PR already merged or closed creates its landing record and settles immediately; a failed registration fails the handle so autohandle retries it.
A durable settled marker per PR URL makes repeated reports and replies naming the PR no-ops.
When `bin/fm-pr-check.sh` passes its PR-ready gates in a remote second mate's home, it also reports the validated PR's custody upward.
The landing record keeps that custody, so it outlives the worker; the [landing script header](../bin/fm-landing.sh) owns the report format and record fields.
The record is not a board item and not a worker; the second mate's own id never owns a poll, and `bin/fm-pr-check.sh` and the arming library refuse a second mate's id.
The mate may therefore release a finished worker at PR-ready without losing tracking.
Merge authority is unchanged: the primary merges through the landing id under the [ship-landing procedure](../.agents/skills/ship-landing/SKILL.md), with custody refusals and captain overrides owned by the [merge guard](../bin/fm-merge-guard-lib.sh).
A merge, by the primary or on the forge, wakes the primary, and the merged-PR reconcile in `bin/fm-todo-project.sh` settles the record: it attempts to refresh the project clone through the guarded fleet sync, sends the mate a from-firstmate landing notice through `bin/fm-send.sh` reconciliation delivery so it can close its own row, and retires the record.
A PR closed without merging is settled by the same reconcile on GitHub, noticed at the next heartbeat rather than by the poll.
Settlement reports failed or skipped clone refreshes.
A genuinely undelivered notice, including a refusal before delivery because restoration or the endpoint is unconfirmed, keeps the record for retry through the same reconciliation delivery identity.
Delivered notices, durably queued requests, and unknown completion after delivery preserve diagnostics and never trigger a fresh resend.
`bin/fm-landing.sh --help` owns the command surface.

An SSH exit status of 255 always means transport failure or unknown remote completion.
The transport never retries automatically.
Semantic callers preserve the route or pending request and require same-host reconciliation rather than resending an operation that may already have happened.
An unavailable remote home is projected as unknown and is never replaced by a local second mate.
The [liveness rule](#liveness) owns how quiet endpoints and inconclusive probes are judged, and the [daemon header](../bin/fm-supervise-daemon.sh) owns away-mode owner rechecks.

### Liveness

A remote route's liveness is judged only on conclusive probes.
A fresh beacon suppresses stale detection, and a conclusive stale age still enters the ordinary stale and wedge path unchanged.
An inconclusive probe - deadline hit, no answer, transport failure, non-numeric output, or no deadline tool - is never evidence of a wedge, however many arrive in a row.
It starts or continues one sustained-unreachable episode for that route, and once the episode has lasted `FM_REMOTE_UNREACHABLE_ALERT_SECS` (default 1800 seconds) supervision raises exactly one wake that says the host is unreachable.
Only a conclusive probe ends the episode, after which a new one may alert again.
The [liveness library header](../bin/fm-remote-liveness-lib.sh) owns the window, the episode state files, and the absorb-or-alert decision; the [watcher header](../bin/fm-watch.sh) owns beacon-probe mechanics, and the [daemon header](../bin/fm-supervise-daemon.sh) owns away-mode owner rechecks.

## Backlog handoff

Move already-judged queued work with the normal command:

```sh
bin/fm-backlog-handoff.sh <id> <item-key>...
```

For a remote route, `tasks-axi mv` first moves the dependency-closed set atomically from the primary backlog into `data/handoff/<id>.outbox.md`.
The outbox is then copied to the remote handoff scratch directory and `fm-backlog-receive.sh` atomically ingests every destination-absent key under the remote backlog's own lock.
Confirmed receipt removes the outbox.
An existing outbox is the complete retry record, and `--resume-pending` safely re-delivers it.
Bootstrap retries pending outboxes and emits `SECONDMATE_HANDOFF:` only when one remains.
There is no two-phase journal and no additional tasks-axi release requirement.

## Sync, update, and retirement

Locked startup convergence and `bin/fm-config-push.sh` transfer only the declared inherited-material allowlist.
Changed live routes receive a marked instruction to re-read the transferred files.
The primary records that remote nudge before delivery and retries it during locked startup convergence after a failed send.
Local secondmates retain their generation-specific local pointer contract; remote transfers do not copy those primary-local instruction paths.

`/updatefirstmate` updates each remote code root from its own origin, then guardedly fast-forwards the persistent remote home to that code-root commit.
Dirty, diverged, unavailable, or otherwise unsafe targets are reported and left untouched.
The persist-gated restart that follows reaches an OMP mate whose loaded extension the update changed through the explained binding described under [Routed requests](#routed-requests).

Retire a remote second mate with the normal guarded command:

```sh
bin/fm-teardown.sh <id>
```

Retirement is executed on the configured host and refuses while the remote home has child work, while the primary has an unfinished backlog outbox, or while a routed reply remains unresolved.
It closes only the retiring secondmate's panes or `2ndmate-<id>` workspace in `fm-remote`; it never stops the shared session or removes a sibling secondmate's workspace or panes.
SSH exit 255 preserves both the route and local records because completion is unknown.
`--force` remains the explicit discard path and requires the same captain authority as local secondmate discard.
No generic remote delete or write surface exists: remote writes are confined to inherited allowlist files and backlog handoff scratch files, and remote home removal is reachable only through guarded secondmate retirement.

## Verification

The portable tests use the real entrypoint protocol, real git repositories, a deterministic SSH boundary, a stateful host-local Herdr CLI fixture, and a controlled account fixture for the readiness gate:

```sh
bin/fm-test-run.sh tests/fm-on.test.sh
bin/fm-test-run.sh tests/fm-remote-job.test.sh
bin/fm-test-run.sh tests/fm-remote-doctor.test.sh
bin/fm-test-run.sh tests/fm-remote-reply.test.sh
bin/fm-test-run.sh tests/fm-remote-backlog-handoff.test.sh
bin/fm-test-run.sh tests/fm-remote-secondmate-lifecycle-e2e.test.sh
bin/fm-test-run.sh tests/fm-remote-secondmate-trace-context.test.sh
bin/fm-test-run.sh tests/fm-remote-secondmate-update-restart.test.sh
```

The account-level checks the doctor performs - a real Aqua login session, a real `launchctl` domain, and a real herdr server - are only ever exercised against fixtures here, so the readiness gate's behavior on a genuine Mac remains an operator-run smoke test.

The opt-in `tests/fm-remote-omp-update-restart-live-e2e.test.sh` guard runs the update-then-restart path against a real OMP second mate and real Herdr in a guarded lab session; [the runtime verification record](verification/runtime-backends.md#remote-omp-update-and-restart) owns its latest result and scope.

For a real-host smoke test, provision a disposable remote account and project, run the doctor and its repair against that account, launch the second mate, send one marked request, verify its correlated reply and structured fleet projection, simulate an unreachable host to confirm unknown-without-failover behavior, then retire only after the remote queue is empty.
The deterministic suite is automated; real-host validation is still an operator-run smoke test and is not claimed by the repository tests.
