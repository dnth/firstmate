---
name: operational-home-layout
description: >-
  Agent-only reference for the Firstmate operational-home layout. Load when locating, interpreting, or changing Firstmate home, config, data, state, project, or generated runtime paths, and before touching any state/ file, since it marks which runtime records must never be touched.
user-invocable: false
metadata:
  internal: true
---

# Operational home layout

`docs/configuration.md` owns the top-level layout contract; this listing is the path-level map, and each producing script's header owns exact child fields.

```
AGENTS.md            always-loaded supervisor contract (CLAUDE.md is a real @AGENTS.md pointer to it)
CONTRIBUTING.md      contributor workflow and repo conventions
README.md            public overview and development notes
.github/workflows/   shared CI and PR enforcement, committed
.tasks.toml          tracked tasks-axi markdown backend config for the default backlog backend (AGENTS.md section 10)
.agents/skills/      firstmate-loaded internal skills, committed; each carries metadata.internal=true for installers
.claude/skills       symlink to .agents/skills for claude compatibility
skills/              standalone public installer-facing skills, committed; not loaded by firstmate
bin/                 helper scripts, committed; read each script's header before first use
.env                 optional X-mode pairing token (presence-gates AGENTS.md section 14) and typed dispatch resolution key TYPESAFE_API_KEY (presence-gates bin/fm-dispatch-resolve.sh and topic-thread judging; docs/configuration.md "Typed dispatch resolution"); LOCAL, gitignored
config/crew-harness  crewmate harness override; LOCAL, gitignored; absent or "default" = same as firstmate. Inherited as the literal file: a concrete primary adapter value also controls a secondmate home's own crewmates (AGENTS.md section 4)
config/crew-harness-fallback  optional predictive crewmate fallback profile; LOCAL, gitignored; format and selection are owned by docs/configuration.md
config/crew-dispatch.json  optional crewmate dispatch profiles; LOCAL, gitignored; firstmate-maintained but human-editable natural-language rules that choose a per-task launch profile (AGENTS.md section 4; schema in docs/configuration.md). Inherited by secondmate homes
config/secondmate-harness  harness the PRIMARY uses to launch SECONDMATE agents, optionally followed by a model and effort token on the same line ("<harness> [<model>] [<effort>]"; AGENTS.md section 4); LOCAL, gitignored; absent or "default" harness falls back to config/crew-harness then firstmate's own. The primary's own setting; NOT inherited into secondmate homes (secondmates do not spawn secondmates)
config/secondmate-harness-fallback  optional primary-to-fallback secondmate profile with the same one-line format; LOCAL, gitignored; quota-aware resolution and metadata are owned by docs/configuration.md and secondmate-provisioning
config/backlog-backend  backlog backend override; LOCAL, gitignored; absent or "tasks-axi" = default tasks-axi backend, "manual" = force routine backlog updates to hand-editing; inherited by secondmate homes (AGENTS.md section 10)
config/backend  runtime session-provider backend override for new tasks; LOCAL, gitignored; absent = falls through to runtime auto-detection (the runtime firstmate itself is executing inside), then tmux; tmux is the verified reference backend (docs/tmux-backend.md), while herdr, zellij, orca, and cmux are experimental spawn backends (docs/herdr-backend.md, docs/zellij-backend.md, docs/orca-backend.md, docs/cmux-backend.md) - herdr and cmux can also be selected by runtime auto-detection, zellij and orca never are (always explicit), and codex-app is not accepted; see docs/codex-app-backend.md; inherited by secondmate homes under the primary-authoritative contract in secondmate-provisioning
config/calm     Pi Calm presentation preference; LOCAL, gitignored, and not inherited; see docs/configuration.md "Pi Calm preference"
config/startup-memory-budget     primary-authoritative per-home startup-memory budget; LOCAL, gitignored, materialized as 7,500 estimated tokens by locked primary bootstrap and inherited into secondmate homes; see docs/configuration.md "Startup memory budget"
config/herdr-presentation-spaces  optional "off" opt-out from Herdr's default-on disposable single-task visual projection; LOCAL, gitignored; inherited by secondmate homes; see docs/herdr-backend.md "Presentation spaces"
config/lane-capacity  optional per-machine count of ship and scout lanes this home should run at once, read by bin/fm-capacity.sh; LOCAL, gitignored, not inherited by secondmate homes; see docs/configuration.md "Lane capacity"
config/hold-answer-words  optional presence flag opting this home into default-off refusal of a captain-hold answer that is only an option letter, plus a "Selected answer:" line in resolution records; LOCAL, gitignored, and not inherited; see docs/configuration.md "Answer words"
config/trace-context  optional presence flag enabling default-off native W3C trace-context propagation to spawned agents; LOCAL, gitignored; inherited by secondmate homes; see docs/configuration.md "Trace context propagation" and docs/trace-context.md
config/brief-preamble.md  optional captain worker-relevant standing preferences carried verbatim into every ship and scout brief by bin/fm-brief.sh; LOCAL, gitignored; inherited by secondmate homes; see docs/configuration.md "Worker brief preamble"
config/turnend-churn-absorb  optional presence flag opting this home into the default-off absorb of bare turn-end wakes on pane churn; LOCAL, gitignored, and not inherited; see docs/configuration.md "Turn-end pane-churn absorb"
config/wedge-defer-parked-gate  optional presence flag opting this home into the default-off deferral of a wedge escalation for a lane parked at a validation gate awaiting the supervisor's own still-open decision; LOCAL, gitignored, and not inherited; see docs/configuration.md "Parked-gate wait deferral"
config/paused-recheck-silent  optional presence flag opting this home into the default-off silent recheck of an unchanged paused declaration whose agent is alive and has no open decision; LOCAL, gitignored, and not inherited; see docs/configuration.md "Silent paused rechecks"
config/control-park-stale-bound  optional presence flag opting this home into the default-off bound that absorbs a worker stopped by bin/fm-control.sh exit and rechecks it on the long pause cadence instead of re-alarming on every redraw of its idle pane; LOCAL, gitignored, and not inherited; see docs/configuration.md "Control park stale alarm bound"
config/wake-echo-batch  optional echo-batching window, a whole 60-300 seconds or "off"; LOCAL, gitignored, and not inherited; absent = 120s; see docs/configuration.md "Echo batching"
config/cmux-socket-password  optional cmux control-socket password; LOCAL, gitignored; read fresh on every cmux CLI call and passed through without ever overriding an operator's own ambient CMUX_SOCKET_PASSWORD when absent (docs/cmux-backend.md "Setup")
config/treehouse-sweep-clean  optional presence flag enabling bin/fm-treehouse-sweep.sh --apply-clean --captain-approved; local per home, gitignored, and not inherited; see docs/configuration.md "Treehouse pool sweep"
config/wedge-alarm  optional away-mode wedge-alarm active-alert directives; LOCAL, gitignored; absent means auto (macOS Notification Center when available); see docs/wedge-alarm.md
config/x-mode.env    generated X-mode watcher cadence; LOCAL, gitignored; source before arming watcher when present
config/ext-bridge    optional presence flag enabling the sibling local Communication Officer bridge; LOCAL, gitignored, and not inherited; see docs/configuration.md "Local Communication Officer bridge"
config/ext-secret    local ext-bridge shared secret; LOCAL, gitignored, mode 0600, not inherited
config/ext-allowlist fail-closed Discord guild/channel/author allowlist for the local ext-bridge; LOCAL, gitignored, not inherited
config/ext-channel   optional dedicated Discord channel id for the local ext-bridge, read by the gateway plugin per message; LOCAL, gitignored, not inherited
config/ext-media-screening  optional outbound Discord media screening policy for the local ext-bridge; absent or "strict" = strict, "private-server" = client data and hostnames may post while secrets never do, anything else refuses; LOCAL, gitignored, not inherited; see docs/configuration.md "Outbound media"
config/inbox-result-targets  mode-0600 exact Hermes reply-target allowlist for trusted-local inbox results; LOCAL, gitignored, not inherited; see docs/configuration.md "Trusted-local inbox results"
config/runpod.env    RUNPOD_API_KEY for the optional RunPod compute lifecycle beneath a remote secondmate; LOCAL, gitignored, parsed never sourced, not inherited; see docs/runpod-secondmates.md
config/runpod/       generated SSH state plus the mode-600 workstation OMP broker bearer for RunPod-backed remote routes; LOCAL, gitignored, written only by bin/fm-runpod.sh and bin/fm-runpod-omp-auth.sh
data/                personal fleet records; LOCAL, gitignored as a whole
  backlog.md         task queue, dependencies, history
  captain.md         this home's domain-local captain preferences and working style; LOCAL, gitignored, canonical even if harness memory mirrors it, and updated with inspect-then-update
  captain-shared.md  main-authoritative shared captain preferences propagated read-only to secondmate homes; LOCAL, gitignored, owned by secondmate-provisioning
  learnings.md       fleet-local operational facts and gotchas; LOCAL, gitignored; dated, evidence-backed, curated, and updated with inspect-then-update - rewrite and prune rather than append forever, the same contract as captain.md; created lazily, absent until this home has a learning to store
  captain-words.jsonl  append-only mode-0600 record of the captain's exact terminal, Discord, and decision-button words that captain-authority flags are checked against; written only by bin/fm-captain-words.sh record, never hand-edited or pruned (docs/configuration.md "Captain's words record")
  projects.md        thin fleet navigation registry recording each project's standing delivery posture; firstmate-private, parsed by fm-project-mode.sh for mechanical sync and seeding and for the restricting +<switch> words (docs/configuration.md "Project registry switches") (AGENTS.md section 6)
  secondmates.md      local and remote secondmate routing table; firstmate-private, maintained by the secondmate seed helpers (AGENTS.md section 6)
  runpod/<id>.meta   authoritative local RunPod placement and lifecycle record for one remote secondmate; firstmate-private, written only by bin/fm-runpod.sh
  <id>/brief.md      per-task crewmate brief, or per-secondmate charter brief when kind=secondmate
  <id>/report.md     scout task deliverable, written by the crewmate; survives teardown
  <id>/sessions/     teardown evidence archive of the worker's harness session directories under its tasktmp, mode 0700, byte-verified; a timestamped sibling when the destination exists; survives teardown (bin/fm-teardown.sh)
  <id>/inbox/        teardown evidence archive of state/<id>.inbox/, mode 0700, byte-verified; a timestamped sibling when the destination exists; survives teardown (bin/fm-teardown.sh)
  <id>/dispatch-resolution.json  the task's latest typed dispatch resolution record, written by bin/fm-dispatch-resolve.sh and bound by fm-spawn (docs/configuration.md "Typed dispatch resolution")
  <id>/merge-offer-overrides.jsonl  append-only log of each --merge-offer-override reason, written by bin/fm-ext-emit.sh before it publishes a merge offer whose checks were skipped (bin/fm-ext-merge-offer-lib.sh)
projects/            cloned repos; gitignored; read-only except under hard rule 1's concrete captain-approved project operation exception
state/               volatile runtime signals; gitignored
  <id>.status        appended by crewmates: "<state>: <note>" wake-event lines, not current-state truth
  <id>.control-parked  park record written when bin/fm-control.sh exit stops the task's agent, so in a home with config/control-park-stale-bound the watcher absorbs that deliberately stopped endpoint and rechecks it on the long pause cadence instead of re-alarming it; dropped by any bin/fm-spawn.sh of the task (fresh, --relaunch, or fm-control relaunch) and teardown
  <id>.turn-ended.<spawn_gen>  per-generation turn-end wake notification, written lock-free by bin/fm-turnend-signal.sh; the consumer (bin/fm-wake-lib.sh, via the watcher) fires only the live incarnation's gen and ignores the rest; teardown removes all gens
  <id>.grok-turnend-token   firstmate-owned grok hook registry token for the task; removed by teardown
  <id>.kimi-turnend-token   firstmate-owned Kimi hook registry token for the task; removed by teardown
  <id>.devin-turnend-token  firstmate-owned Devin hook registry token for the task; removed by teardown
  <id>.devin-config.json  firstmate-owned per-worker Devin config written by bin/fm-devin-config.sh and passed via --config; removed by teardown
  <id>.agy-settings.json <id>.agy-brief.md <id>.agy-state <id>.agy-conversation.<busy-gen>   firstmate-owned session-only agy settings and private copy addressed by the launch prompt, plus the bin/fm-agy-state.sh bridge's dedupe sidecar and conversation id for that busy generation; removed by teardown
  <id>.hermes-turnend-token <id>.hermes-session <id>.hermes-started   firstmate-owned Hermes hook registry token plus the task's stable session id and per-turn start acknowledgement; removed by teardown
  <id>.omp-ext.ts <id>.omp-ready <id>.omp-started <id>.omp-doorbell-ready <id>.omp-doorbell-failed   firstmate-generated OMP task extension plus its session-start and first-turn acknowledgement markers; .omp-ready publishes only after the inbox doorbell activates, and a lost handshake journals its reason to .omp-doorbell-failed (docs/architecture.md; bin/fm-task-inbox-lib.sh); removed by teardown
  <id>.inbox/          durable steering inbox: sequenced firstmate instruction records the worker acknowledges by moving them into its handled/ subdirectory; written by fm-send, re-rung and escalated by the watcher, archived to data/<id>/inbox/ then removed by teardown, or renamed to a .unarchived-<timestamp> sibling if the final archive sync fails (bin/fm-task-inbox-lib.sh; bin/fm-teardown.sh)
  <id>.git-hooks/      ship and scout worker's effective git hooksPath: strips AI agent co-author and generated-by lines at the commit object, then chains the pre-push guard and the project's own hooks; written by fm-spawn, removed by teardown (bin/fm-git-strip-ai-trailers.sh)
  <id>.allow-rewrite <id>.allow-bitbucket <id>.allow-branch  single-use approvals of one worker push the pre-push guard otherwise refuses; written only by bin/fm-push-approve.sh from the captain's recorded words, removed by the push that uses it (bin/fm-prepush-guard.sh) or by teardown
  <id>.budget/         live-ops step budget run records (one key=value file per running budgeted step) written by the worker's deadline wrapper and read by the watcher's over-budget backstop; bin/fm-budget.sh owns the format; removed by teardown
  <id>.stall-recovery  append-only custody and bounded-attempt verdict journal for watcher-triggered stall recovery (bin/fm-stall-recovery.sh); audit evidence, never recovery authority
  <id>.backlog-close  the exact backlog transition a teardown recorded before removing the task's record, so an interrupted cleanup can still be finished at the next session start; bin/fm-backlog-transition-lib.sh owns its format and replay, and a landed transition removes it
  inbox/               trusted-local orchestrator notes written by bin/fm-inbox.sh; pending mode-0600 *.note records move to handled/ on acknowledgement, and failed wake publication leaves the note durable (docs/architecture.md)
  inbox-results/       trusted-local terminal result envelopes and delivery state written by bin/fm-inbox-result.sh; result, posting, receipt, failure, and retry-confirmation records remain mode-0600 across restarts (docs/architecture.md)
  <id>.meta          written by fm-spawn: window=, endpoint_task_id=, worktree=, project=, harness=, model=, effort=, kind=, mode=, yolo=, tasktmp=; optional grok_turnend_dir=, kimi_turnend_dir=, and devin_turnend_dir= persist harness registry ownership for teardown; optional prewalk_into= records an effective OMP Prewalk target; optional allow_project_omp_extensions=1 records explicit approval for tracked project extensions on an OMP launch (docs/configuration.md "OMP project extensions"); optional dispatch_selection= and dispatch_override= record the bound dispatch evidence and override reason (docs/configuration.md "Typed dispatch resolution"); an optional traceparent= only when trace context is enabled (docs/configuration.md "Trace context propagation"); kind=secondmate also records home= and projects=, plus remote_host=/remote_root=/remote_backend=/remote_herdr_session=/remote_target= for a remote route; a non-default runtime backend records further backend-specific fields (docs/configuration.md "Runtime backend"; bin/fm-backend.sh, AGENTS.md section 8); fm-pr-check, including through fm-pr-merge, records one canonical pr= and the forge's pr_head= when available (GitHub pull requests and GitLab merge requests; docs/gitlab-merge-watch.md); the pre-push guard appends one push_branch= per non-fm/<id> branch the task created with an approved push (bin/fm-prepush-guard.sh); fm-x-link appends x_request=, x_request_ts=, x_followups=, and optional x_platform=/x_reply_max_chars= for an X-mode-originated task (AGENTS.md section 14)
  <id>.herdr-presentation  quarantinable attempt and restart-binding journal for Herdr's optional visual projection; never task or endpoint authority; see docs/herdr-backend.md "Presentation spaces"
  <id>.check.sh      authenticated slow poll; the watcher dispatches validated PR data and the byte-identified X shim through trusted repository scripts, runs registered custom checks from hash-validated private snapshots, and rejects every other state check without execution
  <id>.check-trust   private content binding created by fm-check-register.sh for an intentional custom check
  <id>.pr-poll       private validated data sidecar for the byte-static PR merge poll
  <id>.pr-poll-registration  private transactional provenance record binding the task, canonical metadata identity, sidecar, and static poll publication
  <id>.pr-poll-retirement  private identity-bound crash-recovery receipt for one exact validated merged result; removed after its poll artifacts retire
  <id>.pr-poll-merge-notified  canonical PR identity of the last merge outcome delivered for this task; bin/fm-pr-lib.sh owns the marker format and identity mechanics, while bin/fm-merge-outcome-lib.sh owns locked publication, duplicate suppression, and replacement; removed by teardown
  x-watch.check.sh   generated X-mode relay poll shim; present only when opted in (AGENTS.md section 14)
  ext-watch.check.sh generated local Communication Officer poll shim; present only when the ext-bridge is opted in
  pending-replies/   parent-owned secondmate pending-reply records (correlation id, delivery vs reply, recovery, escalation); fm-pending-reply-lib.sh
  remote-replies/    remote-secondmate reply cursors, per-capture ingest receipts, private rejected-line quarantine, continuity pins, and automatic-handling failure counters; written by fm-procevent-remote-reply.sh
  procevent/         registered process-to-event sources, one private record per canonical source id; written by bin/fm-procevent.sh or an adapter through the shared registration publisher, and their presence alone keeps supervision required (see `process-event-sources`)
  procevent-inbox/   private captured results and their durable handled-acknowledgement markers; source output lives here and never in an event line
  omp-todo-autosync/ per-session record holding the projection hash and board version last compared; written only by the turn-end autosync in .omp/extensions/fm-fleet-hooks.ts, keyed by an opaque session hash, safe to delete (a deleted record makes the next pass compare the live todo again before offering)
  decision-bindings/ private bindings from a captured-answer source id to the captain-hold origin its keyed answers close (or `(any)` for task-id-keyed channels); written only by bin/fm-captain-hold.sh bind, dropped by unbind and by source retirement (see `captain-hold-lifecycle`; docs/captain-hold-lifecycle.md)
  captain-hold-endpoints/ private `<endpoint-id>.links` records linking a captain-held task to a supervision endpoint whose repeat stale alerts back off while that call is open; written only by bin/fm-captain-hold.sh link or hold --endpoint, dropped when the call is answered, released, or closed (docs/configuration.md "Linked captain-decision backoff")
  reconcile-requests/ private pending board-created reconcile requests, one record per captain-held task id; written only by bin/fm-captain-hold.sh reconcile-requests and retired by answer or reconcile close/note (docs/captain-hold-lifecycle.md)
  decision-cards/    durable fm-decision-card.v1 board cards per captain-held task id; written only by bin/fm-bearings-board.sh build (docs/captain-hold-lifecycle.md)
  captain-hold-steers/ private per-answer delivery markers deduping the keyed-answer intake's fm-send steer; written only by bin/fm-captain-hold.sh answers (docs/captain-hold-lifecycle.md)
  when/              private condition->action watch specs, their trust bindings, and single-fire markers; written only by bin/fm-procevent-when.sh (the `process-event-sources` skill's trigger)
  x-inbox/           generated X-mode pending mention payloads; fmx-respond drains it (AGENTS.md section 14)
  x-context/         generated X-mode durable per-request reply context and one-wake offer markers, keyed by request_id; survives inbox cleanup and expires within seven days (AGENTS.md section 14; bin/fm-x-lib.sh)
  x-outbox/          generated X-mode dry-run reply and dismiss previews; inspect it when FMX_DRY_RUN is set (AGENTS.md section 14)
  ext-inbox/         generated local Communication Officer pending request payloads; ext-respond drains it when the ext-bridge is on; bin/fm-ext-inbox.sh owns clearing dispositions in its header
  ext-context/       generated local Communication Officer destination context, thread-history sidecars, and one-wake offer markers, keyed by request slug; docs/configuration.md "Thread context (name, project, history)" owns the history contract
  ext-outbox/        generated local Communication Officer reply payloads, delivery markers, and recorded no-reply dispositions, plus dedicated waiting-pin snapshots; docs/configuration.md owns their separate delivery contracts
  ext-autoname/      generated topic-thread title state: the catch-up list and horizon (catch-up.json) and Discord's title-path waits (cooldowns.json); docs/configuration.md "Thread title reconciler" owns both
  public-followup/   generated private transport for promised public replies: commitment registrations, typed terminal-result inbox, accepted/rejected ledgers (AGENTS.md section 14; bin/fm-public-followup.sh)
  x-poll.error x-poll.claim-error  generated X-mode relay and offer-claim diagnostic dedupe markers
  .wake-queue        durable queued wakes retained until post-handling acknowledgement: epoch<TAB>seq<TAB>kind<TAB>key<TAB>payload
  .main-presented-rows .main-presented-session  rows main was shown with their WAKE_ACK_REQUIRED line and the session-lock stamp of the session that saw them, written by fm-wake-drain.sh and trimmed by its acknowledgement; docs/watcher-continuity.md "Presented rows awaiting acknowledgement" owns the contract; never touch
  .wake-drain-filtered-<actor>  marks that the actor's last drain was piped into a filter, so acknowledgement refuses until a whole drain removes it; written only by bin/fm-wake-drain.sh; never touch
  cleanup-offer-<n>.json  numbered cleanup offer listing the exact items the captain may approve for deletion; written only by bin/fm-delete-authority.sh offer, and editing one voids earlier approval
  .watcher-down      private generation-bound recovery state coupling watcher downtime, durable wake presentation, and post-handling acknowledgement; never touch
  .watcher-down.resurface  private unacknowledged-announcement streak sidecar ("count<TAB>first-unacked-epoch<TAB>surfaced") bounding and deduplicating the downtime resurface; deleted by the generation-bound acknowledgement; never touch
  .omp-primary-extension-loaded  this home's OMP primary adapter identity marker; published by the adapter, validated by fm-session-start.sh, never hand-edited (docs/configuration.md "Harness support")
  .<id>.open-decisions-cursor  per-task byte cursor and folded open-decision set bounding the OPEN DECISIONS scan's cost to new status-log appends; written only by fm-classify-lib.sh's status_open_decisions_incremental, removed by teardown, safe to delete (forces one full re-fold)
  .status-presentation-cursor .status-presentation-lock  fleet-wide per-task status identity/byte-offset manifest (including the separate STATUS OUTCOME BACKSTOP delivered-frontier offset) and serialization lock preventing already-presented status lines from being replayed as new; owned by fm-classify-lib.sh, with each task's row retired by teardown
  .runpod-lifecycle-<id>.lock  per-secondmate RunPod provider lifecycle lock; never touch
  .<id>.pr-publication.lock  per-task PR registration transaction lock held by fm-pr-check.sh while it publishes poll artifacts and replaces pr=/pr_head=/nm_run_id=; fm-watch.sh defers a pre-metadata poll only while it is fresh; never touch
  runpod-omp-auth/  workstation OMP broker, read-only facade, and per-pod tunnel supervisor records and logs; never touch
  .afk               durable away-mode flag; present = sub-supervisor may inject escalations (set by /afk, cleared on user return)
  .watch.lock .wake-queue.lock watcher singleton and queue serialization locks
  .claude-autoarm.lock .claude-autoarm-epoch .claude-autoarm-failure-notified .claude-autoarm-failure-alarmed .turnend-claude-blocks .turnend-claude-blocks.lock   Claude Stop auto-arm single-flight, epoch, failure-episode, attended-alarm, guard-budget, and budget-lock records; never touch
  .hash-* .count-* .stale-* .stale-since-* .paused-* .wedge-escalations-* .writing-* .wait-* .churn-since-* .last-delivered-* .seen-* .hb-surfaced-* .last-* .heartbeat-streak   watcher internals; never touch
  .echo-baseline.lock  shared send/watcher serialization for delivered-wake baselines and no-change drop commits; never touch
  .echo-batch  persisted deferred echo batch (deferred-epoch<TAB>signal-file per line); flushed by bin/fm-watch.sh after config/wake-echo-batch's window, safe to delete only while no batch should be delivered
  .ext-doorbell-rung local Communication Officer doorbell sequence marker; docs/configuration.md owns its replay contract; never touch
  .watch-triage.log  watcher's absorbed-wake debug log (size-capped); never relied on, safe to delete
  .last-watcher-beat watcher liveness beacon, touched at cycle start and bounded step boundaries (see docs/turnend-guard.md); guard scripts and parent secondmate supervision read it
  .subsuper-* .supervise-daemon.*   sub-supervisor internals; never touch
.no-mistakes/        local validation state and evidence; gitignored
```
