#!/usr/bin/env bash
# Spawn a direct report: a crewmate in a treehouse or Orca worktree, or a
# secondmate in its isolated firstmate home.
# Usage: fm-spawn.sh <task-id> <project-dir> --mode <no-mistakes|direct-PR|local-only> --yolo <on|off> [--accepted-local-base <full-commit-sha>] [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--prewalk-into <model-spec>] [--dispatch-override <reason>] [--backend <name>] [--allow-project-omp-extensions] [--allow-duplicate-brief <other-task-id>] [--stay-local <reason>]
#        fm-spawn.sh <task-id> <project-dir> --scout [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--prewalk-into <model-spec>] [--dispatch-override <reason>] [--backend <name>] [--allow-project-omp-extensions] [--allow-duplicate-brief <other-task-id>] [--stay-local <reason>]
#        fm-spawn.sh <task-id> [<firstmate-home>] [--harness <name>|harness] [--model <name>] [--effort <level>] [--prewalk-into <model-spec>] [--backend <name>] [--allow-project-omp-extensions] --secondmate
#        fm-spawn.sh <task-id> --relaunch [--harness <name>] [--model <name>] [--effort <level>] [--mode <no-mistakes|direct-PR|local-only>] [--yolo <on|off>] [--prewalk-into <model-spec>] [--dispatch-override <reason>] [--allow-project-omp-extensions]
#   --mode and --yolo are this task's delivery contract, REQUIRED for every fresh
#   ship spawn and refused on --scout and --secondmate spawns. A ship relaunch may
#   recover them from recorded metadata when omitted. Firstmate resolves both
#   per task at intake (AGENTS.md section 7); data/projects.md holds the captain's
#   standing posture as context, not as this task's answer, so a spawn never looks
#   the mode up. A ship spawn additionally reads the brief's recorded
#   "Delivery contract: mode=<mode>" line and REFUSES a mismatch, so the worker's
#   instructions and the recorded task delivery cannot drift apart; a brief
#   scaffolded before that line existed warns once and launches on the flag. When
#   the explicit mode carries less rigor than the project's standing posture, a
#   loud one-line deviation notice is printed and the spawn continues.
#   no-mistakes-prod-only is a registry policy rather than a task mode and is
#   refused as a flag value.
#   A ship relaunch recovers --mode and --yolo from the recorded task metadata
#   when the caller does not repeat them, carries the delivery identity records
#   pr=, pr_head=, nm_run_id=, and pipeline_sha256= (written only by
#   bin/fm-pr-check.sh) into the
#   replacement record so a restart mid-handoff keeps the registered PR and
#   No-Mistakes run, and a non-secondmate OMP relaunch also
#   recovers --prewalk-into and --allow-project-omp-extensions so the replacement
#   worker keeps the prior launch intent. Every relaunch also carries the task's
#   recorded dispatch_selection= and dispatch_override= forward.
#   An ordinary-worker relaunch refuses the primary home, code root, and the
#   recorded project's primary checkout before sending endpoint input.
#   Git-location environment is ignored for this decision; the task's git dir
#   may not equal the recorded project's common dir, but a standalone clone is
#   allowed. Secondmates remain exempt. A relaunch also validates the recorded
#   endpoint before reusing it. A
#   recovery-grade agent_state of `missing` (tmux, herdr) or a structural
#   endpoint-absence verdict of `absent` (zellij, cmux) proves the recorded
#   pane is gone, so the relaunch skips the live-pane cwd proof and recreates
#   the endpoint inside the recorded worktree - but only once the worktree is
#   proven to still belong to this task through its durable fm-<id> lease.
#   Every other endpoint
#   state keeps the live-endpoint path: tmux requires a proven-idle shell whose
#   cwd is the recorded worktree, herdr returns a drifted shell to the worktree
#   with one cd before refusing, zellij and cmux refuse a live endpoint because
#   probing its cwd would inject into the harness, and orca always refuses.
#   A fresh ship or scout spawn refuses a brief that reuses another task's
#   content: its normalized "# Task" section, or all "- AC<number>:" lines under
#   "# Acceptance criteria", exactly matching that of another task in this home that is live
#   (state/<other>.meta exists) or whose data/<other>/brief.md changed in the
#   last 7 days. Normalization collapses whitespace and drops every word that
#   contains the brief's own task id (including its branch and paths).
#   Empty normalized sections never match.
#   The check is plain text over those briefs only, before endpoint creation.
#   --allow-duplicate-brief <other-task-id> permits deliberate reuse of exactly
#   that task's content; a match against any other task still refuses. A
#   relaunch reuses its own brief by design and skips the check, so the flag is
#   refused on --relaunch and --secondmate.
#   A fresh ship or scout spawn also enforces the eval brief contract before
#   endpoint creation. A brief with a "# Eval contract" block (scaffolded by
#   bin/fm-brief.sh --eval) must carry a non-empty, non-placeholder value for
#   every required field prod_model=, prod_effort=, prod_source=,
#   judge_model=, and judge_effort=; the refusal names the first missing or
#   placeholder field. An unflagged brief without that block whose Task section
#   names a model benchmark, benchmark or eval sweep, golden-set run, or judge
#   model is refused and told to re-scaffold with bin/fm-brief.sh --eval. The
#   keyword match is limited to those eval-specific phrases in the brief's Task
#   section, so ordinary tasks, including code performance benchmarks, pass.
#   --harness <name> is the explicit per-spawn harness/profile adapter. The old
#   positional harness arg still works for back-compat.
#   --model <name> and --effort <low|medium|high|xhigh|max> are concrete profile
#   axes chosen by firstmate at intake. They are only threaded into harnesses whose
#   installed CLIs were verified to support that axis; unsupported axes are omitted
#   from that harness's launch rather than guessed.
#   Hermes takes its inference provider from a provider-qualified model,
#   `--model <provider>/<model-id>` split at the first `/` (for example
#   anthropic/claude-opus-5-5); a bare model id keeps the openai-codex provider.
#   --prewalk-into <model-spec> opts an OMP profile into native Prewalk and records
#   the effective target in task metadata. An unusable target falls back with
#   --no-prewalk when supported. Without that flag, fallback proceeds with no
#   Prewalk flags only when the launch home's effective prewalk.enabled is false;
#   true or unreadable settings refuse. Omitting this option adds no Prewalk flags
#   and preserves ordinary OMP-configured behavior. Every non-OMP harness refuses it.
#   Local OMP secondmate relaunches recover the recorded target when the caller does
#   not repeat the flag, so exact-session recovery keeps the same launch profile.
#   Remote secondmates refuse it because their control protocol does not carry a
#   Prewalk target.
#   OMP secondmate acknowledgement keeps every process/session/lock binding
#   strict. A failed ack reports a fresh native assistant provider error first,
#   including its original retry window, when an attempt-private journal's PID
#   matches the loaded adapter marker. FM_OMP_LAUNCH_ERROR points the adapter at
#   that generation's journal under the private task temp root; successful
#   assistant messages clear obsolete errors. No resumed pane history is parsed.
#   Every failed binding predicate and its resolution are retained in stderr
#   and task status even when a provider error is reported first. For quota
#   exhaustion, wait for provider headroom or use a captain-approved available
#   provider before relaunching; never fill an empty lock to bypass startup.
#   --allow-project-omp-extensions bypasses omp's fail-closed check for tracked
#   project `.omp/extensions` code and `.omp/settings.json#extensions` roots.
#   Use it only after explicit captain approval:
#   omp auto-executes those files before the model reasons about the task, and
#   firstmate launches omp with --auto-approve. Firstmate's exact tracked primary,
#   fleet-hook, supervision-branch, and compact-adviser extensions, including
#   their imported OMP helper closures, are allowlisted only for validated
#   secondmate-home launches.
#   This flag has no effect on other harnesses. Successful OMP spawns record
#   allow_project_omp_extensions=1 in task metadata for auditability.
#   --backend <name> is the explicit runtime session-provider backend for this
#   exact task only (docs/configuration.md "Runtime backend" owns when that flag
#   is authorized). Without it, the script resolves FM_BACKEND, then
#   config/backend, then runtime auto-detection from the runtime firstmate's
#   environment: $TMUX, HERDR_ENV=1, or cmux runtime signals (via
#   bin/fm-backend.sh's fm_backend_detect, with cmux fallback details in
#   docs/cmux-backend.md),
#   then tmux.
#   Spawn-capable backends are the reference tmux adapter and experimental
#   herdr, zellij, orca, and cmux. Orca owns both the task worktree and
#   terminal, so ship/scout Orca spawns do not run treehouse get; cmux is a
#   session provider only, exactly like herdr/zellij, so it does. An
#   auto-detected herdr or cmux spawn prints a loud stderr notice;
#   auto-detected tmux stays silent; zellij and orca are never auto-detected.
#   codex-app is not a known backend yet; docs/codex-app-backend.md owns that
#   blocked backend contract. Default tmux spawns do not write backend= to meta;
#   absent backend= means tmux. cmux does not support --secondmate spawns yet.
#   A backend spawn refusal (missing dependency, version gate, unauthenticated
#   socket, or unsupported secondmate mode) is terminal for that selected backend;
#   callers must surface it instead of silently retrying another backend.
#   A herdr crewmate or scout is placed in the exact workspace of the firstmate
#   or secondmate process launching it, resolved from that process's own herdr
#   pane rather than from a workspace label (herdr enforces no label uniqueness,
#   so a label cannot tell two "firstmate" workspaces apart). A claimed parent
#   identity that is unreadable, contradictory, stale, or from another herdr
#   session stops the spawn before any worker endpoint exists. A launcher
#   outside herdr has no workspace to inherit and uses this home's own labeled
#   workspace, which must then match exactly one. --secondmate is the deliberate
#   exception: it stands up that secondmate home's own workspace.
#   Herdr additionally uses a default-on presentation-only layout unless the
#   local config/herdr-presentation-spaces file says off. A clean fresh task first
#   writes state/<id>.herdr-presentation atomically, then creates a disposable
#   workspace containing only the ordinary task pane. A successful clean create
#   upgrades its attempt journal with exact home, session, workspace, tab, pane,
#   parent, and label bindings. On a same-identity restart, that complete binding
#   plus authoritative metadata may replace one exact agent-free husk in place.
#   The journal, visible token, and labels alone are never endpoint or ownership
#   authority, and every ambiguous recovery stays on the flat fallback after
#   duplicate-agent risk is independently absent. Treehouse allocation and task
#   metadata are unchanged.
#   A clean projected create or exact resume makes one bounded attempt to hold
#   the one session-scoped presentation-order lock (keyed by named session plus
#   canonical socket, outside any home's state/) through launch handoff. Lock
#   contention warns and falls back to the ordinary flat layout before any
#   projection mutation. The exact response-derived new workspace is inserted
#   immediately after its owning parent (firstmate or 2ndmate-<id>) contiguous
#   child block. Ordering never authorizes lifecycle cleanup, and any
#   unavailable, ambiguous, or failed move warns while the spawn continues.
#   Every projected create, prune, and move captures and verifies the named
#   session's exact active workspace and tab. A detected focus change restores
#   only that exact tab id; an ambiguous pre-operation snapshot refuses the
#   focus-sensitive presentation mutation.
#   Every single-task invocation holds one task-id-scoped lock across backend
#   creation through metadata publication, so concurrent same-id spawns serialize
#   even when they select different backends. A fresh Treehouse-backed spawn also
#   takes the project-identity lock in the root Firstmate home's state directory
#   before slot allocation and holds it through task metadata publication.
#   Teardown holds that same lock while proving and returning a slot, so
#   allocation cannot reuse a slot before its owner record is published. Under
#   that same lock it writes the slot's owner claim, which is what lets teardown
#   leave a slot reassigned since untouched; bin/fm-wake-lib.sh owns the claim
#   and bin/fm-teardown.sh owns what it protects. A slot that cannot be claimed
#   refuses the spawn rather than launching a worker whose slot could later be
#   released out from under its successor. A spawn that aborts while it still
#   holds the allocation lock drops its own claim; an abort after metadata
#   publication has released that lock leaves the claim in place, and the next
#   spawn's claim replaces it;
#   contention refuses rather than waits.
#   With no harness arg, a crewmate/scout spawn resolves the CREW harness only when
#   config/crew-dispatch.json is absent. When that file exists, crewmate/scout
#   spawns require an explicit harness so firstmate cannot silently skip dispatch
#   profile consultation. A fresh crewmate/scout spawn whose task has a `clear`
#   data/<id>/dispatch-resolution.json (written by bin/fm-dispatch-resolve.sh)
#   launches only that recorded selection unless --dispatch-override <reason>
#   records why it differs; docs/configuration.md "Typed dispatch resolution"
#   owns that binding contract. A --secondmate spawn is exempt and resolves the SECONDMATE
#   harness (config/secondmate-harness -> config/crew-harness -> own), so the
#   secondmate-vs-crewmate split is DURABLE across every respawn (recovery,
#   /updatefirstmate, restart). A bare verified adapter name
#   (claude|codex|opencode|pi|pi-signed|omp|grok|kimi) overrides selection for
#   either kind. Hermes, Devin, and agy override only a crewmate or scout spawn and are refused for secondmates.
#   For crewmates and scouts, a non-flag string containing shell whitespace is
#   treated as a RAW launch command - the escape hatch for verifying new adapters.
#   Raw direct non-OMP commands preserve accepted assignments and arguments
#   through an absolute `env` launch form only for canonical executable
#   identities, bypassing pane aliases and functions.
#   Leading whitespace, plain environment assignments, and `command -p --` are
#   normalized only to identify OMP, which raw launch never permits.
#   Ambiguous shell syntax refuses before endpoint creation rather than bypassing
#   the verified OMP template or its project-extension approval boundary.
#   Secondmates refuse every raw launch command and accept adapter identities only.
#   pi-signed launches that exact executable name from PATH and
#   refuses before endpoint creation when it is unavailable; it never falls back to pi.
#   omp resolves its exact executable and checks its required launch/recovery
#   capabilities before endpoint creation; it never falls back to pi or another harness.
#   config/secondmate-harness may also carry an optional model and effort as extra
#   whitespace-separated tokens ("<harness> [<model>] [<effort>]"). For a
#   --secondmate spawn, those tokens apply only when this spawn also resolves its
#   harness from config/secondmate-harness. An explicit per-spawn --harness,
#   or positional harness arg starts with clean model/effort defaults unless the
#   caller also passes explicit --model/--effort flags. When
#   the file governs the spawn, its model/effort tokens are re-resolved on every
#   respawn exactly like the harness axis, and explicit --model/--effort flags
#   still win over the file's tokens.
#   When config/secondmate-harness-fallback is present, the primary model's
#   provider quota is checked before launch and the fallback profile is selected
#   only for an unusable provider or effective headroom at the named zero floor.
#   Unresolved but usable quota stays primary, and launch failures are never
#   retried on the fallback; source/reason fields are recorded only for a
#   configured fallback decision.
#   A --secondmate spawn also propagates the primary's declared inherited local
#   material, so the secondmate's OWN crewmates inherit primary config and the
#   secondmate receives the primary's read-only shared captain-preference file
#   (fm-config-inherit-lib.sh). A successful launch clears pending inherited
#   config reread generations because the new agent reads the converged files.
#   --scout records kind=scout in the task's meta (report deliverable, scratch worktree;
#   see AGENTS.md task lifecycle); --secondmate records kind=secondmate and launches in a
#   provisioned firstmate home; the default is kind=ship.
#   Before a secondmate launch, the home is locally fast-forwarded to the primary
#   default-branch commit when safe; skipped syncs warn and launch unchanged.
#   Before a ship or scout starts in a pooled Treehouse worktree, that clean task
#   worktree fetches origin, resolves the current remote default branch, and fast-forwards to its tip.
#   An unreachable origin, unresolved default branch, dirty worktree, or
#   non-fast-forwardable base refuses the spawn rather than risking stale history.
#   An explicit --accepted-local-base <full commit SHA> is task-scoped to a
#   local-only ship and makes the pooled worktree use the current local default
#   branch without fetching or publishing it. Other delivery modes reject it.
#   The SHA must equal the project's current local default-branch tip.
#   Ship/scout spawns refuse to launch unless the resolved task path is a real
#   git worktree root distinct from the primary project checkout.
#   Every ship and scout working copy also gets a per-copy pre-push guard
#   (bin/fm-prepush-guard.sh) refusing pushes to main, master, and the repo's
#   default branch; its hooks-path entry is appended after every inherited
#   command-scope GIT_CONFIG_* entry without touching repository config or
#   sibling worktrees.
#   A no-mistakes ship additionally gets the per-worker PR guard
#   (bin/fm-nm-pr-guard.sh): `gh` and `gh-axi` wrappers in the task temp root
#   lead the worker's PATH with FM_NM_PR_GUARD=1, so a worker-initiated PR
#   creation is refused and the No-Mistakes pipeline stays the only creator.
# Batch dispatch: pass one or more `id=repo` pairs instead of a single <id> <project>, e.g.
#     fm-spawn.sh fix-a-k3=projects/foo add-b-q7=projects/bar [--scout]
#   Each pair re-execs this script in single-task mode, so the single path stays the only
#   source of truth; shared --scout/--harness/--model/--effort/--prewalk-into/--dispatch-override/--backend/--mode/--yolo
#   applies to every pair. A ship batch therefore carries one delivery contract, and each
#   pair still checks it against its own brief; a batch spanning modes is two invocations.
#   If config/crew-dispatch.json exists, shared --harness is required for crewmate
#   and scout batches. The loop lives here, in bash, so callers never hand-write a
#   multi-task shell loop (the tool shell is zsh, which does not word-split unquoted
#   $vars and silently breaks ad-hoc `for ... in $pairs` loops).
#   Launch templates live in launch_template() below; placeholders replaced before launch:
#     __BRIEF__    absolute path to data/<task-id>/brief.md
#     __TURNEND_SIGNAL__ absolute path to bin/fm-turnend-signal.sh (the lock-free
#                  publisher of the per-generation marker state/<task-id>.turn-ended.<spawn_gen>,
#                  for harnesses whose turn-end signal rides the launch command,
#                  e.g. codex -c notify=[...])
#     __STATE__     absolute path to the task's state directory
#     __TASK_ID__   canonical task id
#     __SPAWN_GEN__ per-launch incarnation bound to the task's metadata
#     __PIEXT__    absolute path to state/<task-id>.pi-ext.ts (pi turn-end extension,
#                  written by this script; outside the worktree to avoid pi's trust gate)
#     __OMPEXT__   absolute path to state/<task-id>.omp-ext.ts (OMP turn-start
#                  acknowledgement, programmatic inbox doorbell, in-session
#                  model-switch channel, and turn-end
#                  extension, also outside the worktree)
#     __OMPSESSIONDIR__ task-local or secondmate-home OMP session directory for exact resume
#     __OMPRESUMEFLAG__ empty for a fresh OMP launch or the exact retained secondmate session file
#     __OMPPRIMARY__ absolute path to .omp/extensions/fm-primary-omp.ts in an OMP secondmate home
#     __OMPWORKEROVERLAY__ absolute path to the tracked .omp/fm-worker-overlay.yml
#                  worker posture overlay, passed as OMP's per-launch `--config`
#     __OMPMESSAGE__ OMP-only initial positional message: the encoded launch brief, or the `orchestrate` keyword plus the brief path when the brief opts in
#     __PITURNEND__ absolute path to .pi/extensions/fm-primary-turnend-guard.ts in a pi secondmate home
#     __PIWATCH__   absolute path to .pi/extensions/fm-primary-pi-watch.ts in a pi secondmate home
#     __HERMESBIN__ absolute resolved Hermes executable (PATH first, then $HOME/.local/bin/hermes)
#     __AGYBIN__    absolute agy executable resolved from PATH; refused before any endpoint exists when absent
#     __AGYSETTINGS__ absolute path to state/<task-id>.agy-settings.json, the session-only
#                  agy settings (worktree trust plus the bin/fm-agy-state.sh lifecycle bridge)
#     __AGYBRIEF__  absolute path to state/<task-id>.agy-brief.md for the launch prompt
#     __OPINPUT__   absolute path to the canonical operational-input encoder
# Hermes TUI launches additionally inherit the task-unique lifecycle token as FM_HERMES_TASK_TOKEN.
# Verified per-harness turn-end hooks are installed automatically where enabled; some live outside the worktree.
# Kimi uses one surgically installed Firstmate region in $HOME/.kimi-code/config.toml,
# a firstmate-owned global hook and registry, and a gitignored per-task pointer.
# Hermes uses surgically installed entries in the active profile's config.yaml,
# a firstmate-owned global hook and registry, and a gitignored per-task pointer.
# grok uses a firstmate-owned global hook under ${GROK_HOME:-$HOME/.grok}/hooks
# plus a gitignored .fm-grok-turnend worktree pointer and a state token.
# When these registries are enabled, state/<id>.meta records grok_turnend_dir= and kimi_turnend_dir= so teardown removes tokens through their owning directories.
# Publishing the record and moving this home's backlog item to In flight are one
# step, not two: bin/fm-backlog-transition-lib.sh owns that invariant, and this
# script performs the transition under the task's own meta lock before it reports
# success. A ship or scout dispatch therefore REFUSES up front, before any
# endpoint, worktree, or record exists, unless the home's backlog has an
# unheld, unblocked Queued or In flight item for the id; a transition that fails
# after publication removes the record it just wrote rather than leaving a
# worker the backlog does not own. A relaunch re-reads the row instead of
# re-running the transition, so an eligible In-flight item is left untouched.
# The transition is skipped entirely for --secondmate spawns (persistent agents
# are not work items), on a config/backlog-backend=manual home, and in a
# markdown home that keeps no data/backlog.md. A configured non-markdown
# adapter remains active without a markdown file; any active automatic backend
# without compatible tasks-axi refuses before creating lifecycle state.
# Capacity dispatch gate: a fresh ship or scout spawn in a main home (one with
# no .fm-secondmate-home marker) first takes one fresh bin/fm-capacity.sh
# reading of this host and every remote second mate in data/secondmates.md,
# before any lock, endpoint, or local copy exists. A reachable remote second
# mate has clearly more headroom when it is not constrained itself (load per
# core below 1 and memory free at least 10%) and, on every axis both readings
# know, it is no worse than this host by that axis's margin and better by at
# least that margin on one axis:
#   load per core (load1 / cores)          margin 0.25
#   memory free percentage                 margin 20 points
#   running ifc-qa-* test stacks           margin 1 stack
# Then the spawn REFUSES, naming the remote, unless --stay-local "<reason>"
# records why this task must run here (prod, dev, or GPU access, client files,
# local apps or stacks, review servers). With no remote second mate
# registered, or no usable reading, it prints one warning line and launches,
# so work never silently stalls. The record carries capacity_gate=<local|
# stay-local|unknown> and capacity_reading=<one-line summary, or why it is
# unknown>, plus stay_local=<reason> whenever the flag is given; a relaunch
# carries all three forward. Relaunches, --secondmate spawns, and spawns inside
# a secondmate home are not gated, and --stay-local is refused on --relaunch
# and --secondmate. A batch passes one --stay-local reason to every pair.
# On success prints: spawned <id> harness=<name> kind=<ship|scout|secondmate> [mode=<mode> yolo=<on|off>] window=<backend-target> worktree=<path>
# A ship task records the explicit mode/yolo it was passed; a secondmate spawn records
# mode=secondmate, yolo=off, home=, and projects=; a scout records neither, and both the
# success line and state/<id>.meta omit them.
# When the home session's frozen trace-context decision is enabled (see
# docs/configuration.md and bin/fm-trace-context-lib.sh), the meta also records
# one W3C traceparent= carrier, the same value injected into the pane as
# TRACEPARENT; the default-off path writes neither, leaving the generated meta
# and launch environment unchanged.
#   --traceparent <carrier> delivers a carrier that a REMOTE parent already
#   resolved and will record, instead of resolving one from this home's frozen
#   decision. It is accepted only for --secondmate spawns, only as a strictly
#   validated W3C traceparent, and exists because a remote secondmate's task
#   identity is owned by the parent home that holds its task metadata, while the
#   pane export happens on the remote host (bin/fm-remote-secondmate-control.sh).
#   Local spawns never pass it and resolve their own carrier exactly as before.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  # The whole leading comment block, ending at the first line that is not a
  # comment. Derived rather than a fixed line range, which silently truncated
  # this help mid-sentence every time the header above grew.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"

resolve_directory_input() {
  local name=$1 path=$2 resolved raw_bytes
  raw_bytes=$(fm_backlog_bytes_of_string "$path") || return 1
  if ! fm_backlog_control_bytes_valid 0 "$raw_bytes"; then
    echo "error: $name directory contains an invalid control byte" >&2
    return 1
  fi
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_HOME=$(resolve_directory_input FM_HOME "$FM_HOME") || exit 1
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  FM_STATE_OVERRIDE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
fi
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  FM_DATA_OVERRIDE=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PRIMARY_HARNESS=$("$FM_ROOT/bin/fm-harness.sh" 2>/dev/null || echo unknown)
SUB_HOME_MARKER=".fm-secondmate-home"
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-nudge-lib.sh
. "$SCRIPT_DIR/fm-secondmate-nudge-lib.sh"
# shellcheck source=bin/fm-secondmate-charter-lib.sh
. "$SCRIPT_DIR/fm-secondmate-charter-lib.sh"
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$SCRIPT_DIR/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh disable=SC1091
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-pane-launch-lib.sh
. "$SCRIPT_DIR/fm-pane-launch-lib.sh"
# shellcheck source=bin/fm-omp-process-lib.sh
. "$SCRIPT_DIR/fm-omp-process-lib.sh"
# shellcheck source=bin/fm-pool-lib.sh
. "$SCRIPT_DIR/fm-pool-lib.sh"
# shellcheck source=bin/fm-spawn-herdr-reclaim-lib.sh
. "$SCRIPT_DIR/fm-spawn-herdr-reclaim-lib.sh"

# shellcheck source=bin/fm-primary-watch-version-lib.sh
. "$SCRIPT_DIR/fm-primary-watch-version-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-trace-context-lib.sh
. "$SCRIPT_DIR/fm-trace-context-lib.sh"
# shellcheck source=bin/fm-remote-readiness-lib.sh
. "$SCRIPT_DIR/fm-remote-readiness-lib.sh"
# shellcheck source=bin/fm-compute-lib.sh
. "$SCRIPT_DIR/fm-compute-lib.sh"
# Fail closed before any fleet mutation: a no-mistakes gate agent must never spawn
# a direct report (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
# Skip the watcher guard when re-exec'd for one pair of a batch (FM_SPAWN_NO_GUARD is
# set by the batch loop below), so the guard runs once for the batch, not once per pair.
[ -n "${FM_SPAWN_NO_GUARD:-}" ] || "$FM_ROOT/bin/fm-guard.sh" || true
KIND=ship
RELAUNCH=0
HARNESS_ARG=
MODEL=
EFFORT=
PREWALK_INTO=
DISPATCH_OVERRIDE=
DISPATCH_OVERRIDE_SET=0
DISPATCH_SELECTION=
PREWALK_DISABLED=0
PREWALK_ENABLE_SUPPORTED=0
PREWALK_DISABLE_SUPPORTED=0
OMP_PREWALK_FLAG_PROBLEM=
SECONDMATE_MODEL_SOURCE=
SECONDMATE_FALLBACK_REASON=
CREW_MODEL_SOURCE=
CREW_FALLBACK_REASON=
BACKEND_ARG=
MODE=
YOLO=
TRACEPARENT_ARG=
HARNESS_SET=0
MODEL_SET=0
EFFORT_SET=0
PREWALK_INTO_SET=0
BACKEND_SET=0
ALLOW_PROJECT_OMP_EXTENSIONS=0
ACCEPTED_LOCAL_BASE=
ACCEPTED_LOCAL_BASE_SET=0
ALLOW_DUPLICATE_BRIEF=
ALLOW_DUPLICATE_BRIEF_SET=0
STAY_LOCAL=
STAY_LOCAL_SET=0
MODE_SET=0
YOLO_SET=0
TRACEPARENT_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      harness) HARNESS_ARG=$a; HARNESS_SET=1 ;;
      model) MODEL=$a; MODEL_SET=1 ;;
      effort) EFFORT=$a; EFFORT_SET=1 ;;
      prewalk-into) PREWALK_INTO=$a; PREWALK_INTO_SET=1 ;;
      dispatch-override) DISPATCH_OVERRIDE=$a; DISPATCH_OVERRIDE_SET=1 ;;
      backend) BACKEND_ARG=$a; BACKEND_SET=1 ;;
      accepted-local-base)
        [ "$ACCEPTED_LOCAL_BASE_SET" -eq 0 ] || {
          echo "error: --accepted-local-base may be specified only once" >&2
          exit 1
        }
        ACCEPTED_LOCAL_BASE=$a
        ACCEPTED_LOCAL_BASE_SET=1
        ;;
      traceparent) TRACEPARENT_ARG=$a; TRACEPARENT_SET=1 ;;
      allow-duplicate-brief) ALLOW_DUPLICATE_BRIEF=$a; ALLOW_DUPLICATE_BRIEF_SET=1 ;;
      stay-local) STAY_LOCAL=$a; STAY_LOCAL_SET=1 ;;
      mode) MODE=$a; MODE_SET=1 ;;
      yolo) YOLO=$a; YOLO_SET=1 ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --relaunch) RELAUNCH=1 ;;
    --harness) want_value=harness ;;
    --harness=*) HARNESS_ARG=${a#--harness=}; HARNESS_SET=1 ;;
    --model) want_value=model ;;
    --model=*) MODEL=${a#--model=}; MODEL_SET=1 ;;
    --effort) want_value=effort ;;
    --effort=*) EFFORT=${a#--effort=}; EFFORT_SET=1 ;;
    --prewalk-into) want_value=prewalk-into ;;
    --prewalk-into=*) PREWALK_INTO=${a#--prewalk-into=}; PREWALK_INTO_SET=1 ;;
    --dispatch-override) want_value='dispatch-override' ;;
    --dispatch-override=*) DISPATCH_OVERRIDE=${a#--dispatch-override=}; DISPATCH_OVERRIDE_SET=1 ;;
    --backend) want_value=backend ;;
    --accepted-local-base)
      [ "$ACCEPTED_LOCAL_BASE_SET" -eq 0 ] || {
        echo "error: --accepted-local-base may be specified only once" >&2
        exit 1
      }
      want_value=accepted-local-base
      ;;
    --accepted-local-base=*)
      [ "$ACCEPTED_LOCAL_BASE_SET" -eq 0 ] || {
        echo "error: --accepted-local-base may be specified only once" >&2
        exit 1
      }
      ACCEPTED_LOCAL_BASE=${a#--accepted-local-base=}
      ACCEPTED_LOCAL_BASE_SET=1
      ;;
    --backend=*) BACKEND_ARG=${a#--backend=}; BACKEND_SET=1 ;;
    --allow-project-omp-extensions) ALLOW_PROJECT_OMP_EXTENSIONS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --yolo) want_value=yolo ;;
    --yolo=*) YOLO=${a#--yolo=}; YOLO_SET=1 ;;
    --traceparent) want_value=traceparent ;;
    --traceparent=*) TRACEPARENT_ARG=${a#--traceparent=}; TRACEPARENT_SET=1 ;;
    --allow-duplicate-brief) want_value=allow-duplicate-brief ;;
    --allow-duplicate-brief=*) ALLOW_DUPLICATE_BRIEF=${a#--allow-duplicate-brief=}; ALLOW_DUPLICATE_BRIEF_SET=1 ;;
    --stay-local) want_value=stay-local ;;
    --stay-local=*) STAY_LOCAL=${a#--stay-local=}; STAY_LOCAL_SET=1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }
[ "$HARNESS_SET" -eq 0 ] || [ -n "$HARNESS_ARG" ] || { echo "error: --harness requires a non-empty value" >&2; exit 1; }
[ "$MODEL_SET" -eq 0 ] || [ -n "$MODEL" ] || { echo "error: --model requires a non-empty value" >&2; exit 1; }
[ "$EFFORT_SET" -eq 0 ] || [ -n "$EFFORT" ] || { echo "error: --effort requires a non-empty value" >&2; exit 1; }
[ "$PREWALK_INTO_SET" -eq 0 ] || [ -n "$PREWALK_INTO" ] || { echo "error: --prewalk-into requires a non-empty value" >&2; exit 1; }
[ "$DISPATCH_OVERRIDE_SET" -eq 0 ] || [ -n "$DISPATCH_OVERRIDE" ] || { echo "error: --dispatch-override requires a non-empty reason" >&2; exit 1; }
case "$DISPATCH_OVERRIDE" in *[![:print:]]*) echo 'error: --dispatch-override must be a printable one-line reason' >&2; exit 1 ;; esac
if [ "$DISPATCH_OVERRIDE_SET" -eq 1 ] && [ "$KIND" = secondmate ]; then
  echo "error: --dispatch-override applies only to crewmate and scout spawns; a secondmate launch is never bound to a dispatch resolution" >&2
  exit 1
fi
[ "$BACKEND_SET" -eq 0 ] || [ -n "$BACKEND_ARG" ] || { echo "error: --backend requires a non-empty value" >&2; exit 1; }
[ "$MODE_SET" -eq 0 ] || [ -n "$MODE" ] || { echo "error: --mode requires a non-empty value" >&2; exit 1; }
[ "$YOLO_SET" -eq 0 ] || [ -n "$YOLO" ] || { echo "error: --yolo requires a non-empty value" >&2; exit 1; }
[ "$TRACEPARENT_SET" -eq 0 ] || [ -n "$TRACEPARENT_ARG" ] || { echo "error: --traceparent requires a non-empty value" >&2; exit 1; }
[ "$ALLOW_DUPLICATE_BRIEF_SET" -eq 0 ] || [ -n "$ALLOW_DUPLICATE_BRIEF" ] || { echo "error: --allow-duplicate-brief requires the other task's id" >&2; exit 1; }
if [ "$ALLOW_DUPLICATE_BRIEF_SET" -eq 1 ] && { [ "$RELAUNCH" -eq 1 ] || [ "$KIND" = secondmate ]; }; then
  echo "error: --allow-duplicate-brief applies only to fresh ship and scout spawns; a relaunch reuses its own brief and a secondmate carries a charter" >&2
  exit 1
fi
if [ "$STAY_LOCAL_SET" -eq 1 ]; then
  if [ "$RELAUNCH" -eq 1 ] || [ "$KIND" = secondmate ]; then
    echo "error: --stay-local applies only to fresh ship and scout spawns; a relaunch keeps its recorded placement and a secondmate is not capacity-gated" >&2
    exit 1
  fi
  case "$STAY_LOCAL" in
    *[![:space:]]*) ;;
    *) echo "error: --stay-local requires a non-empty reason" >&2; exit 1 ;;
  esac
  case "$STAY_LOCAL" in
    *[[:cntrl:]]*) echo "error: --stay-local reason must be one line without control characters" >&2; exit 1 ;;
  esac
fi

if [ "$RELAUNCH" -eq 1 ]; then
  # A relaunch driven by fm-control carries its transaction id so a failure
  # after this record is published still classifies the successor correctly.
  # The value lands verbatim in the durable record, so a malformed token is
  # refused rather than corrupting it.
  case "${FM_CONTROL_RELAUNCH_TX:-}" in
    '') ;;
    *[!A-Za-z0-9._-]*) { echo "error: FM_CONTROL_RELAUNCH_TX is not a safe metadata token" >&2; exit 1; } ;;
  esac
  RELAUNCH_ID=${POS[0]:-}
  [ -n "$RELAUNCH_ID" ] || { echo "error: --relaunch requires a task id" >&2; exit 1; }
  RELAUNCH_META="$STATE/$RELAUNCH_ID.meta"
  [ -f "$RELAUNCH_META" ] || { echo "error: --relaunch needs existing metadata at $RELAUNCH_META" >&2; exit 1; }
  fm_busy_require_agy_relaunch_choice "$RELAUNCH_META" "$HARNESS_SET" || exit 1
  RELAUNCH_PRIOR_GEN=$(fm_meta_get "$RELAUNCH_META" spawn_gen)
  RELAUNCH_PRIOR_MODEL=$(fm_meta_get "$RELAUNCH_META" model)
  RELAUNCH_PRIOR_EFFORT=$(fm_meta_get "$RELAUNCH_META" effort)
  RELAUNCH_PRIOR_HARNESS=$(fm_meta_get "$RELAUNCH_META" harness)
  KIND=$(fm_meta_get "$RELAUNCH_META" kind)
  [ -n "$KIND" ] || KIND=ship
  if [ "$KIND" != secondmate ]; then
    if [ "$HARNESS_SET" -eq 0 ]; then
      HARNESS_ARG=$(fm_meta_get "$RELAUNCH_META" harness)
      [ -n "$HARNESS_ARG" ] || { echo "error: relaunch metadata has no recorded harness for $RELAUNCH_ID" >&2; exit 1; }
    fi
    if [ "$MODEL_SET" -eq 0 ]; then
      MODEL=$RELAUNCH_PRIOR_MODEL
      case "$MODEL" in default|-) MODEL= ;; esac
    fi
    if [ "$EFFORT_SET" -eq 0 ]; then
      EFFORT=$RELAUNCH_PRIOR_EFFORT
      case "$EFFORT" in default|-) EFFORT= ;; esac
      if [ "$RELAUNCH_PRIOR_HARNESS" = omp ]; then
        case "$EFFORT" in
          low|medium|high|xhigh|max) ;;
          *) EFFORT= ;;
        esac
      fi
    fi
    if [ "$KIND" = ship ]; then
      if [ "$MODE_SET" -eq 0 ]; then
        MODE=$(fm_meta_get "$RELAUNCH_META" mode)
        [ -n "$MODE" ] || { echo "error: relaunch metadata has no recorded mode for $RELAUNCH_ID" >&2; exit 1; }
        MODE_SET=1
      fi
      if [ "$YOLO_SET" -eq 0 ]; then
        YOLO=$(fm_meta_get "$RELAUNCH_META" yolo)
        [ -n "$YOLO" ] || { echo "error: relaunch metadata has no recorded yolo for $RELAUNCH_ID" >&2; exit 1; }
        YOLO_SET=1
      fi
    fi
    if [ "$PREWALK_INTO_SET" -eq 0 ] && [ "$HARNESS_ARG" = omp ]; then
      PRIOR_PREWALK_INTO=$(fm_meta_get "$RELAUNCH_META" prewalk_into)
      if [ -n "$PRIOR_PREWALK_INTO" ]; then
        PREWALK_INTO=$PRIOR_PREWALK_INTO
        PREWALK_INTO_SET=1
      fi
    fi
    if [ "$ALLOW_PROJECT_OMP_EXTENSIONS" -eq 0 ]; then
      PRIOR_ALLOW_PROJECT_OMP=$(fm_meta_get "$RELAUNCH_META" allow_project_omp_extensions)
      [ "$PRIOR_ALLOW_PROJECT_OMP" = 1 ] && ALLOW_PROJECT_OMP_EXTENSIONS=1
    fi
    # The dispatch binding is checked only on a fresh spawn, so its audit
    # records ride every relaunch unchanged; a new reason replaces the old one.
    DISPATCH_SELECTION=$(fm_meta_get "$RELAUNCH_META" dispatch_selection)
    [ "$DISPATCH_OVERRIDE_SET" -eq 1 ] || DISPATCH_OVERRIDE=$(fm_meta_get "$RELAUNCH_META" dispatch_override)
  fi
fi
# A parent-delivered carrier replaces this home's own resolution, so it is
# refused unless it is a secondmate spawn carrying a strictly valid W3C value.
# Nothing else may reach the pane's TRACEPARENT export.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  [ "$KIND" = secondmate ] || {
    echo "error: --traceparent applies only to --secondmate spawns; every other spawn resolves its own carrier from this home's frozen trace-context decision" >&2
    exit 1
  }
  fm_trace_context_valid "$TRACEPARENT_ARG" || {
    echo "error: --traceparent is not a valid W3C traceparent" >&2
    exit 1
  }
fi
case "$EFFORT" in
  ''|low|medium|high|xhigh|max) ;;
  *) echo "error: --effort must be one of low, medium, high, xhigh, max" >&2; exit 1 ;;
esac

# Delivery contract (AGENTS.md section 7). A ship task's mode and yolo are
# firstmate's per-task decision, so they are required and closed-set validated
# here rather than resolved from the project registry. Scouts deliver a report
# and record no delivery posture; secondmate spawns hardcode theirs.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship spawns require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  [ "$YOLO_SET" -eq 1 ] || {
    echo "error: ship spawns require --yolo <on|off>; it is this task's merge authority, not a project lookup" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
  case "$YOLO" in
    on|off) ;;
    *) echo "error: --yolo must be on or off (got '$YOLO')" >&2; exit 1 ;;
  esac
else
  [ "$MODE_SET" -eq 0 ] || {
    echo "error: --mode applies only to ship spawns; a scout delivers a report and a secondmate records its own fixed posture" >&2
    exit 1
  }
  [ "$YOLO_SET" -eq 0 ] || {
    echo "error: --yolo applies only to ship spawns; a scout delivers a report and a secondmate records its own fixed posture" >&2
    exit 1
  }
fi
if [ "$ACCEPTED_LOCAL_BASE_SET" -eq 1 ]; then
  if [ "$KIND" != ship ] || [ "$MODE" != local-only ]; then
    echo "error: --accepted-local-base is valid only for a local-only ship spawn" >&2
    exit 1
  fi
  case "$ACCEPTED_LOCAL_BASE" in
    ''|*[!0-9a-f]*)
      echo "error: --accepted-local-base must be a full lowercase hexadecimal commit SHA" >&2
      exit 1
      ;;
  esac
  if [ "${#ACCEPTED_LOCAL_BASE}" -lt 40 ] || [ "${#ACCEPTED_LOCAL_BASE}" -gt 64 ]; then
    echo "error: --accepted-local-base must be a full 40- to 64-character commit SHA" >&2
    exit 1
  fi
fi

REMOTE_COMPUTE_DELIVERY_LOCK=
REMOTE_TASK_SET_LOCK=
REMOTE_TASK_SET_LOCK_HELD=0
remote_compute_delivery_cleanup() {
  if [ -n "$REMOTE_COMPUTE_DELIVERY_LOCK" ]; then
    fm_lock_release "$REMOTE_COMPUTE_DELIVERY_LOCK" || true
    REMOTE_COMPUTE_DELIVERY_LOCK=
  fi
  if [ "$REMOTE_TASK_SET_LOCK_HELD" = 1 ]; then
    REMOTE_TASK_SET_LOCK_HELD=0
    fm_lock_release "$REMOTE_TASK_SET_LOCK" || true
  fi
}
trap remote_compute_delivery_cleanup EXIT

spawn_remote_secondmate() {
  local id=$1 remote host root home harness positional model effort backend out rc meta tmp
  local fallback_harness fallback_model fallback_effort
  local remote_backend remote_target remote_harness remote_model remote_effort remote_model_source remote_fallback_reason
  local remote_herdr_session remote_omp_bun remote_omp_bin registry_lock remote_lock remote_generation
  local remote_traceparent remote_recorded_traceparent
  local -a launch_args
  id=${POS[0]:-}
  fm_task_id_creation_valid "$id" || { echo "error: invalid task id" >&2; return 2; }
  mkdir -p "$STATE" || { echo "error: could not create parent state directory" >&2; return 1; }
  REMOTE_TASK_SET_LOCK=$(fm_task_set_lock_path "$STATE") || {
    echo "error: could not resolve task-set lock for $STATE" >&2
    return 1
  }
  if ! fm_lock_try_acquire "$REMOTE_TASK_SET_LOCK"; then
    echo "error: another task publication or forced teardown is in progress for $STATE" >&2
    return 1
  fi
  REMOTE_TASK_SET_LOCK_HELD=1
  SPAWN_TASK_LOCK="$STATE/.spawn-$id.lock"
  if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
    echo "error: another spawn is already creating task $id" >&2
    return 1
  fi
  registry_lock=$(secondmate_registry_lock_path "$STATE")
  if ! fm_lock_acquire_wait "$registry_lock"; then
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: secondmate registry could not be locked for remote spawn" >&2
    return 1
  fi
  remote=$(secondmate_registry_field "$DATA/secondmates.md" "$id" remote 2>/dev/null || true)
  if [ "$remote" != 1 ]; then
    REMOTE_TASK_SET_LOCK_HELD=0
    fm_lock_release "$REMOTE_TASK_SET_LOCK" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    return 3
  fi
  if [ "$PREWALK_INTO_SET" -eq 1 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: --prewalk-into is unavailable for remote secondmates because the remote control protocol does not carry a Prewalk target" >&2
    return 1
  fi
  host=$(secondmate_registry_field "$DATA/secondmates.md" "$id" host)
  root=$(secondmate_registry_field "$DATA/secondmates.md" "$id" root)
  home=$(secondmate_registry_field "$DATA/secondmates.md" "$id" home)
  positional=${POS[1]:-}
  if [ "${#POS[@]}" -gt 2 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate spawn accepts no local home positional argument" >&2
    return 2
  fi
  if [ -n "$HARNESS_ARG" ]; then
    harness=$HARNESS_ARG
  elif [ -n "$positional" ]; then
    harness=$positional
  else
    harness=$("$FM_ROOT/bin/fm-harness.sh" secondmate)
  fi
  model=${MODEL:--}
  effort=${EFFORT:--}
  if [ -z "$HARNESS_ARG" ] && [ -z "$positional" ]; then
    if [ "$MODEL_SET" -eq 0 ]; then
      model=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model)
      [ -n "$model" ] || model=-
    fi
    if [ "$EFFORT_SET" -eq 0 ]; then
      effort=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort)
      [ -n "$effort" ] || effort=-
    fi
  fi
  fallback_harness=
  if [ -z "$HARNESS_ARG" ] && [ -z "$positional" ]; then
    fallback_harness=$("$SCRIPT_DIR/fm-harness.sh" secondmate-fallback-harness)
    [ "$MODEL_SET" -eq 0 ] || fallback_harness=
  fi
  fallback_model=-
  fallback_effort=-
  if [ -n "$fallback_harness" ]; then
    case "$fallback_harness" in
      omp|claude|codex|opencode|pi|pi-signed|grok|kimi) ;;
      *)
        fm_lock_release "$registry_lock" || true
        fm_lock_release "$SPAWN_TASK_LOCK" || true
        echo "error: remote secondmate fallback requires a verified harness adapter, not: $fallback_harness" >&2
        return 1
        ;;
    esac
    fallback_model=$("$SCRIPT_DIR/fm-harness.sh" secondmate-fallback-model)
    [ -n "$fallback_model" ] || fallback_model=-
    if [ "$EFFORT_SET" -eq 1 ]; then
      fallback_effort=$effort
    else
      fallback_effort=$("$SCRIPT_DIR/fm-harness.sh" secondmate-fallback-effort)
      [ -n "$fallback_effort" ] || fallback_effort=-
    fi
    case "$fallback_effort" in
      -|low|medium|high|xhigh|max) ;;
      *)
        echo "warning: config/secondmate-harness-fallback effort token '$fallback_effort' is not one of low, medium, high, xhigh, max; ignoring" >&2
        fallback_effort=-
        ;;
    esac
  else
    fallback_harness=-
  fi
  case "$harness" in
    omp|claude|codex|opencode|pi|pi-signed|grok|kimi) ;;
    hermes|devin|agy)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: harness=$harness is verified for crewmates and scouts only; secondmate support is permanently refused" >&2
      return 1
      ;;
    *)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: remote secondmate spawn requires a verified harness adapter, not a raw launch command: $harness" >&2
      return 1
      ;;
  esac
  # A remote second mate always runs on Herdr: its server belongs to the host's
  # Aqua login session on macOS or runs headlessly in the account runtime on
  # Linux, so the endpoint outlives every supervising SSH connection.
  # bin/fm-remote-doctor.sh gates that host on the platform-specific requirement,
  # and the remote home's config/backend never overrides it.
  case "${BACKEND_ARG:--}" in
    -|herdr) backend=herdr ;;
    *)
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: a remote secondmate runs only on the herdr backend, not '$BACKEND_ARG'" >&2
      return 1
      ;;
  esac
  case "$effort" in
    -|low|medium|high|xhigh|max) ;;
    *)
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: invalid configured remote secondmate effort: $effort" >&2
      return 1
      ;;
  esac
  meta="$STATE/$id.meta"
  if [ -e "$meta" ] || [ -L "$meta" ]; then
    if [ ! -f "$meta" ] || [ -L "$meta" ] \
      || [ "$(fm_meta_get "$meta" kind)" != secondmate ] \
      || [ "$(fm_meta_get "$meta" remote_host)" != "$host" ] \
      || [ "$(fm_meta_get "$meta" remote_root)" != "$root" ] \
      || [ "$(fm_meta_get "$meta" home)" != "$home" ]; then
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: existing metadata for $id does not identify this remote secondmate route" >&2
      return 1
    fi
  fi
  if fm_compute_is_managed "$DATA" "$id"; then
    REMOTE_COMPUTE_DELIVERY_LOCK=$(secondmate_handoff_lock_path "$STATE" "$id")
    if ! fm_lock_acquire_wait "$REMOTE_COMPUTE_DELIVERY_LOCK"; then
      REMOTE_COMPUTE_DELIVERY_LOCK=
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: remote secondmate $id delivery lifecycle could not be locked" >&2
      return 1
    fi
  fi
  # Wake-before-deliver: a scale-to-zero compute route has no host until its
  # provider brings one back, so the pod is restored BEFORE the readiness gate
  # rather than letting the gate report a dormant route as unreachable. The
  # wake is idempotent and takes its own per-secondmate lifecycle lock, so a
  # concurrent launch and liveness relaunch still produce exactly one pod. This
  # is lifecycle work, before delivery, so retrying it is safe; everything after
  # it keeps the existing unknown-completion and no-failover semantics.
  if fm_compute_is_dormant "$DATA" "$id"; then
    if ! out=$("$SCRIPT_DIR/fm-compute-wake.sh" "$id" 2>&1); then
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      [ -z "$out" ] || printf '%s\n' "$out" >&2
      echo "error: remote secondmate $id could not be woken on its compute provider; launch refused" >&2
      return 1
    fi
  fi
  # Gate the host before anything is published or transferred, so a host that
  # cannot hold a durable Herdr endpoint refuses here rather than half-way
  # through a launch. This is also the readiness gate every liveness relaunch
  # passes through, because recovery respawns through this same route.
  rc=0
  fm_remote_readiness_ensure "$SCRIPT_DIR" "$id" || rc=$?
  if [ "$rc" -ne 0 ]; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    # Summary first, then the doctor's own text: a caller that reports only the
    # first line, such as the startup liveness sweep, must still say something
    # actionable.
    if [ "$rc" -eq 255 ]; then
      echo "error: remote secondmate $id readiness could not be confirmed; preserved route $host:$home" >&2
    else
      echo "error: remote secondmate $id host $host is not ready for a remote second mate; launch refused" >&2
    fi
    [ -z "$FM_REMOTE_READINESS_OUT" ] || printf '%s\n' "$FM_REMOTE_READINESS_OUT" >&2
    [ "$rc" -ne 255 ] || return 255
    return 1
  fi
  remote_lock=$(fm_remote_inherit_transaction_lock_path "$STATE" "$id")
  if ! fm_lock_acquire_wait "$remote_lock"; then
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate $id inheritance transaction could not be locked" >&2
    return 1
  fi
  remote_generation=$(fm_remote_inherit_generation_next "$STATE" "$id" 2>/dev/null || true)
  if [ -z "$remote_generation" ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote secondmate $id inheritance generation could not be published" >&2
    return 1
  fi
  if "$SCRIPT_DIR/fm-remote-inherit-push.sh" "$id" "$remote_generation" >/dev/null; then
    :
  else
    rc=$?
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    if [ "$rc" -eq 255 ]; then
      echo "error: remote secondmate $id inheritance completion is unknown; launch refused and route preserved for reconciliation" >&2
    else
      echo "error: remote secondmate $id inheritance failed; launch refused" >&2
    fi
    return "$rc"
  fi
  # This parent home owns the remote secondmate's task identity because it holds
  # the task metadata an observer reads, exactly as for a local spawn: the
  # carrier is resolved against THIS task's own meta (reused verbatim on
  # relaunch, freshly rooted otherwise, never adopting this process's ambient
  # TRACEPARENT) under this home's frozen decision, then handed to the remote
  # host to export into the agent's pane. Disabled resolves to empty and the
  # remote launch call stays byte-identical to the untraced one.
  remote_traceparent=
  if [ "$(fm_trace_context_session_effective "$STATE/.trace-context-effective")" = on ]; then
    remote_traceparent=$(FM_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$meta" || true)
  fi
  launch_args=("$id" "$harness" "$model" "$effort" "$backend" \
    "$fallback_harness" "$fallback_model" "$fallback_effort")
  [ -z "$remote_traceparent" ] || launch_args+=("$remote_traceparent")
  if out=$("$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh launch \
    "${launch_args[@]}" < /dev/null 2>&1); then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote secondmate $id is unavailable or launch completion is unknown; preserved route $host:$home" >&2
    fi
    return "$rc"
  fi
  remote_backend=$(printf '%s\n' "$out" | sed -n 's/^backend=//p' | tail -1)
  remote_target=$(printf '%s\n' "$out" | sed -n 's/^target=//p' | tail -1)
  remote_harness=$(printf '%s\n' "$out" | sed -n 's/^harness=//p' | tail -1)
  remote_model=$(printf '%s\n' "$out" | sed -n 's/^model=//p' | tail -1)
  remote_effort=$(printf '%s\n' "$out" | sed -n 's/^effort=//p' | tail -1)
  remote_model_source=$(printf '%s\n' "$out" | sed -n 's/^secondmate_model_source=//p' | tail -1)
  remote_fallback_reason=$(printf '%s\n' "$out" | sed -n 's/^secondmate_fallback_reason=//p' | tail -1)
  remote_herdr_session=$(printf '%s\n' "$out" | sed -n 's/^herdr_session=//p' | tail -1)
  remote_omp_bun=$(printf '%s\n' "$out" | sed -n 's/^omp_bun=//p' | tail -1)
  remote_omp_bin=$(printf '%s\n' "$out" | sed -n 's/^omp_bin=//p' | tail -1)
  if [ "$remote_backend" != herdr ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned backend '${remote_backend:-missing}', expected herdr; preserving the remote route for reconciliation" >&2
    return 1
  fi
  case "$remote_harness" in omp|claude|codex|opencode|pi|pi-signed|grok|kimi) ;; *) remote_harness= ;; esac
  case "$remote_effort" in default|low|medium|high|xhigh|max) ;; *) remote_effort= ;; esac
  case "$remote_model_source:$remote_fallback_reason" in
    :|primary:) ;;
    fallback:provider_unavailable|fallback:quota_exhausted) ;;
    *) remote_model_source=invalid ;;
  esac
  [ -n "$remote_target" ] && [ -n "$remote_harness" ] && [ -n "$remote_model" ] \
    && [ -n "$remote_effort" ] && [ "$remote_model_source" != invalid ] || {
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned malformed route metadata; preserving the remote route for reconciliation" >&2
    return 1
  }
  if [ "$remote_herdr_session" != fm-remote ] || [ "${remote_target%%:*}" != "$remote_herdr_session" ]; then
    fm_lock_release "$remote_lock" || true
    fm_lock_release "$registry_lock" || true
    fm_lock_release "$SPAWN_TASK_LOCK" || true
    echo "error: remote launch returned Herdr session '${remote_herdr_session:-missing}', expected 'fm-remote'; preserving the remote route for reconciliation" >&2
    return 1
  fi
  if [ "$remote_harness" = omp ]; then
    [ -n "$remote_omp_bun" ] && [ -n "$remote_omp_bin" ] || {
      fm_lock_release "$remote_lock" || true
      fm_lock_release "$registry_lock" || true
      fm_lock_release "$SPAWN_TASK_LOCK" || true
      echo "error: remote OMP launch returned incomplete runtime metadata; preserving the remote route for reconciliation" >&2
      return 1
    }
  fi
  # Record what the remote endpoint ACTUALLY carries, read back from its own
  # launch, rather than what this side hoped to deliver. That keeps the #995
  # guarantee that the recorded carrier is the identity the child received even
  # when the remote host already had a live agent and reused its endpoint. An
  # off decision delivers no carrier, but an endpoint already holding one still
  # reports it here so the parent does not deny the agent's actual identity.
  remote_recorded_traceparent=$(printf '%s\n' "$out" | sed -n 's/^traceparent=//p' | tail -1)
  fm_trace_context_valid "$remote_recorded_traceparent" || remote_recorded_traceparent=
  tmp="$meta.tmp.$$"
  {
    echo "window=remote:$id"
    echo "endpoint_task_id=$id"
    echo "worktree=$home"
    echo "project=$root"
    echo "harness=$remote_harness"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "tasktmp="
    echo "model=$remote_model"
    echo "effort=$remote_effort"
    [ -z "$remote_model_source" ] || echo "secondmate_model_source=$remote_model_source"
    [ "$remote_model_source" != fallback ] || echo "secondmate_fallback_reason=$remote_fallback_reason"
    echo "home=$home"
    echo "projects=$(secondmate_registry_field "$DATA/secondmates.md" "$id" projects)"
    echo "remote_host=$host"
    echo "remote_root=$root"
    echo "remote_backend=$remote_backend"
    echo "remote_herdr_session=$remote_herdr_session"
    echo "remote_target=$remote_target"
    if [ "$remote_harness" = omp ]; then
      echo "omp_bun=$remote_omp_bun"
      echo "omp_bin=$remote_omp_bin"
    fi
    [ -z "$remote_recorded_traceparent" ] || echo "traceparent=$remote_recorded_traceparent"
  } > "$tmp"
  # This remote-secondmate writer stays outside fm_meta_lock_path on purpose.
  # Its retirement seam is the secondmate registry lock held above, which
  # bin/fm-teardown.sh's remote path acquires after the per-task metadata lock
  # and holds across removing the registry route and retiring the metadata.
  # The registry re-read at the top of this function under that same lock
  # refuses once the route is gone, so a publication cannot survive a completed
  # retirement and cannot interleave with the retirement body.
  # A publication that lands after teardown has taken the metadata lock but
  # before the retirement body runs is retired by that body, because teardown
  # re-reads the metadata fresh after acquiring the registry lock and removes it.
  # The serialized-respawn section in tests/fm-remote-secondmate-lifecycle-e2e.test.sh
  # exercises exactly that concurrent ordering: spawn is blocked in launch while
  # holding the registry lock, teardown starts and blocks, spawn publishes, and
  # teardown then removes the route and metadata; its retired-route section
  # covers a launch after retirement.
  mv -f -- "$tmp" "$meta"
  fm_lock_release "$remote_lock" || true
  fm_lock_release "$registry_lock" || true
  fm_lock_release "$SPAWN_TASK_LOCK" || true
  if ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm "$id" >/dev/null; then
    echo "error: remote secondmate $id launched, but its reply source could not be armed; endpoint metadata is preserved" >&2
    return 1
  fi
  echo "spawned $id harness=$remote_harness kind=secondmate mode=secondmate yolo=off window=remote:$id worktree=$home remote=$host backend=$remote_backend"
  return 0
}

"$SCRIPT_DIR/fm-harness.sh" refuse-agy-primary || exit 1
if [ "$KIND" = secondmate ]; then
  if spawn_remote_secondmate "${POS[0]:-}"; then
    exit 0
  else
    remote_spawn_rc=$?
  fi
  [ "$remote_spawn_rc" -eq 3 ] || exit "$remote_spawn_rc"
fi

# Backend selection (data/fm-backend-design-d7): explicit --backend, else
# FM_BACKEND env, else config/backend, else runtime auto-detection, else
# default tmux (fm_backend_name). fm_backend_validate_spawn refuses unknown or
# non-spawn-capable backends. The resolved value is
# recorded in meta only when it is NOT tmux (fm-teardown.sh and fm-watch.sh's
# window_backend/fm_backend_of_meta already treat an absent backend= as tmux),
# so the default path's meta stays byte-identical.
if [ "$RELAUNCH" -eq 1 ]; then
  RELAUNCH_ID=${POS[0]:-}
  [ -n "$RELAUNCH_ID" ] || { echo "error: --relaunch requires a task id" >&2; exit 1; }
  RELAUNCH_META="$STATE/$RELAUNCH_ID.meta"
  [ -f "$RELAUNCH_META" ] || { echo "error: --relaunch needs existing metadata at $RELAUNCH_META" >&2; exit 1; }
  BACKEND=$(fm_meta_get "$RELAUNCH_META" backend)
  [ -n "$BACKEND" ] || BACKEND=tmux
elif [ "$BACKEND_SET" -eq 1 ]; then
  BACKEND=$BACKEND_ARG
else
  BACKEND=$(fm_backend_name)
fi
fm_backend_validate_spawn "$BACKEND" || exit 1
fm_backend_source "$BACKEND" || exit 1
if [ "$BACKEND" = orca ] && [ "$KIND" = secondmate ]; then
  echo "error: backend=orca does not support --secondmate spawns yet" >&2
  exit 1
fi
if [ "$BACKEND" = cmux ] && [ "$KIND" = secondmate ]; then
  echo "error: backend=cmux does not support --secondmate spawns yet" >&2
  exit 1
fi
if [ "$ACCEPTED_LOCAL_BASE_SET" -eq 1 ] && [ "$BACKEND" = orca ]; then
  echo "error: --accepted-local-base applies only to Treehouse-backed spawns; backend=orca owns its worktree" >&2
  exit 1
fi
ORCA_ABORT_CLEANUP=0
ORCA_WORKTREE_ID=
ORCA_TERMINAL=
SPAWN_GEN="s$(date +%s).${BASHPID:-$$}.$RANDOM"
OMP_ABORT_CLEANUP=0
OMP_ABORT_INITIAL_HEAD=
PREWALK_WORKTREE_READY=0
TREEHOUSE_WORKTREE_READY=0
PREWALK_ABORT_PHASE=none
HERDR_PROJECTION_ABORT_CLEANUP=0
HERDR_PROJECTION_ABORT_SESSION=
HERDR_PROJECTION_ABORT_TASK_PANE=
HERDR_PROJECTION_ABORT_SEEDED_PANE=
HERDR_PRESENTATION_ORDER_LOCK=
HERDR_PRESENTATION_ORDER_LOCK_HELD=0
SPAWN_TASK_LOCK=
SPAWN_TASK_LOCK_HELD=0
SPAWN_CONTROL_LOCK=
SPAWN_TASK_SET_LOCK=
SPAWN_TASK_SET_LOCK_HELD=0
SPAWN_META_LOCK=
SPAWN_META_LOCK_HELD=0
SPAWN_META_TMP=
SPAWN_FRESH_COMMIT_PENDING=0
# Set by abort branches that deliberately keep the endpoint, worktree, or task
# artifacts for reconciliation; while set, the provisional-record rollback must
# not remove the record those artifacts still need.
SPAWN_ABORT_PRESERVED=0
SPAWN_TREEHOUSE_PROJECT_LOCK=
SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
SPAWN_SLOT_CLAIMED=0
SPAWN_POOL_LEASE_ABORT=0
CONFIG_INHERIT_LOCK=
CONFIG_INHERIT_LOCK_HELD=0
GIT_HOOKS_DIR=
SPAWN_LAUNCH_SENT=0
TREEHOUSE_READY_DIR=
DEVIN_CONFIG_PATH=
AGY_SETTINGS_PATH=
AGY_BRIEF_PATH=
AGY_LAUNCH_PENDING=0
AGY_ABORT_DETAIL=
HERMES_ABORT_CLEANUP=0

# Roll back a fresh dispatch whose backlog commit failed or whose run aborted
# after the provisional record was published: remove the record and the busy
# state it armed, so no worker is left that the backlog does not own.
spawn_fresh_commit_rollback() {
  if fm_backlog_atomic_transition rollback "$STATE/$ID.meta" \
    "$FM_ROOT/bin/fm-busy-event.sh" "$STATE" "$ID" "${BUSY_GEN:-}"; then
    SPAWN_FRESH_COMMIT_PENDING=0
    return 0
  fi
  echo "error: $FM_BACKLOG_TRANSITION_ERROR" >&2
  return 1
}

parse_orca_worktree_result() {
  local raw=$1 rest
  ORCA_WORKTREE_ID=${raw%%$'\t'*}
  if [ "$raw" = "$ORCA_WORKTREE_ID" ]; then
    WT=
    ORCA_TERMINAL=
    return 1
  fi
  rest=${raw#*$'\t'}
  WT=${rest%%$'\t'*}
  if [ "$rest" != "$WT" ]; then
    ORCA_TERMINAL=${rest#*$'\t'}
  else
    ORCA_TERMINAL=
  fi
}

spawn_omp_abort_ownership_proven() {  # <meta>
  local meta=$1
  [ "${SPAWN_TASK_LOCK_HELD:-0}" = 1 ] \
    && [ -n "${BACKEND:-}" ] \
    && [ -n "${T:-}" ] \
    && [ -n "${WT:-}" ] \
    && fm_backend_validate_task_endpoint "$meta" "${ID:-}" \
    && [ "$FM_BACKEND_VALIDATED_BACKEND" = "$BACKEND" ] \
    && [ "$FM_BACKEND_VALIDATED_TARGET" = "$T" ] \
    && grep -Fqx "worktree=$WT" "$meta" \
    && grep -Fqx 'harness=omp' "$meta" \
    && grep -Fqx "tasktmp=${TASK_TMP:-}" "$meta"
}

# spawn_omp_abort_endpoint_stopped: kill the proven-owned endpoint and treat it
# as stopped only when the backend's recovery classifier agrees. A kill's exit
# status is not proof: fm_backend_herdr_kill returns 0 after refusing an
# unlocked pane close when another spawn or teardown holds the session
# presentation lock. Only an authoritatively missing endpoint - or a backend
# with no classifier at all - clears the caller's destructive branch; present,
# agent-less, ambiguous, and unreadable states all preserve everything, exactly
# like the dead-secondmate recovery check below.
spawn_omp_abort_endpoint_stopped() {  # [meta]
  local meta=${1:-} state
  fm_backend_kill "$BACKEND" "$T" || return 1
  state=$(fm_backend_agent_state "$BACKEND" "$T" "$meta" 2>/dev/null) || state=unreadable
  case "$state" in
    missing|unverified) return 0 ;;
    *) return 1 ;;
  esac
}

# Remove exactly the per-generation runtime marker artifacts a finished or
# aborted OMP secondmate generation left behind, so a later launch's entry
# validation is not refused by the prior generation's leftovers. Reports
# failure instead of partially succeeding silently.
spawn_omp_secondmate_retire_generation_markers() {
  local failure=0
  rm -f -- "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-ready" \
    "$STATE/$ID.omp-started" "$STATE/$ID.omp-doorbell-ready" \
    "$STATE/$ID.omp-doorbell-failed" || failure=1
  if [ -d "$STATE/$ID.omp-doorbell-ready.requests" ]; then
    rm -rf -- "$STATE/$ID.omp-doorbell-ready.requests" || failure=1
  fi
  return "$failure"
}

# Retire exactly the artifacts a failed OMP secondmate launch created and the
# next launch's entry validation checks, so a later launch is accepted instead
# of refusing on the dead generation's leftovers. This runs only after the
# failed generation's own endpoint is proven stopped. The persistent home, its
# endpoint metadata, its durable inbox, and every real retained session file
# stay: without a live owner, the session pointer is reconciled with the
# pre-launch retained session or, if its binding is invalid, the unique saved
# session. Correct bindings stay untouched; replacements publish atomically.
# An empty session store permits pointer removal; ambiguous saved sessions require
# explicit reconciliation. Malformed or dead-owner lock and integration
# markers are retired, but a live owner prevents session-pointer repair.
spawn_omp_secondmate_abort_retire_generation() {
  local marker lock_pid pointer named keep session candidate count pointer_tmp live_owner=0 failure=0
  spawn_omp_secondmate_retire_generation_markers || failure=1
  marker="$PROJ_ABS/state/.omp-primary-extension-loaded"
  if [ -f "$marker" ] && [ ! -L "$marker" ]; then
    if ! fm_omp_primary_marker_read "$marker"; then
      rm -f -- "$marker" || failure=1
    else
      case "$FM_OMP_MARKER_PID" in
        ''|*[!0-9]*|0*|1) rm -f -- "$marker" || failure=1 ;;
        *) if kill -0 "$FM_OMP_MARKER_PID" 2>/dev/null; then live_owner=1; else rm -f -- "$marker" || failure=1; fi ;;
      esac
    fi
  fi
  if [ -f "$PROJ_ABS/state/.lock" ] && [ ! -L "$PROJ_ABS/state/.lock" ]; then
    lock_pid=$(cat -- "$PROJ_ABS/state/.lock" 2>/dev/null || true)
    case "$lock_pid" in
      ''|*[!0-9]*|0*|1) rm -f -- "$PROJ_ABS/state/.lock" || failure=1 ;;
      *) if kill -0 "$lock_pid" 2>/dev/null; then live_owner=1; else rm -f -- "$PROJ_ABS/state/.lock" || failure=1; fi ;;
    esac
  fi
  [ "$live_owner" = 0 ] || return "$failure"
  pointer="$PROJ_ABS/state/.omp-session"
  if [ -n "${OMP_SESSION_DIR:-}" ]; then
    if [ -L "$pointer" ] || { [ -e "$pointer" ] && [ ! -f "$pointer" ]; }; then
      return 1
    fi
    named=
    keep=0
    if [ -f "$pointer" ]; then
      IFS= read -r named < "$pointer" 2>/dev/null || named=
      if [ "$(wc -l < "$pointer" 2>/dev/null | tr -d '[:space:]')" = 1 ]; then
        case "$named" in
          "$OMP_SESSION_DIR"/*.jsonl)
            [ "${named%/*}" = "$OMP_SESSION_DIR" ] && [ -f "$named" ] && [ ! -L "$named" ] && keep=1
            ;;
        esac
      fi
    fi
    candidate=
    if [ -n "${OMP_RESUME_FILE:-}" ] && [ -f "$OMP_RESUME_FILE" ] && [ ! -L "$OMP_RESUME_FILE" ]; then
      if [ "$keep" != 1 ] || [ "$named" != "$OMP_RESUME_FILE" ]; then
        candidate=$OMP_RESUME_FILE
      fi
    elif [ "$keep" != 1 ]; then
      count=0
      for session in "$OMP_SESSION_DIR"/*.jsonl "$OMP_SESSION_DIR"/.*.jsonl "$OMP_SESSION_DIR"/.jsonl; do
        [ -f "$session" ] && [ ! -L "$session" ] || continue
        candidate=$session
        count=$((count + 1))
      done
      case "$count" in
        0) rm -f -- "$pointer" || failure=1 ;;
        1) ;;
        *)
          echo "warning: OMP failed-bind cleanup found multiple retained sessions without an exact binding; explicit session reconciliation is required" >&2
          candidate=
          failure=1
          ;;
      esac
    fi
    if [ -n "$candidate" ]; then
      pointer_tmp=$(mktemp "$pointer.tmp.XXXXXX") || return 1
      if ! printf '%s\n' "$candidate" > "$pointer_tmp" || ! mv -f -- "$pointer_tmp" "$pointer"; then
        rm -f -- "$pointer_tmp"
        failure=1
      fi
    fi
  fi
  return "$failure"
}

spawn_omp_abort_clean_unchanged_worktree() {  # <context>
  local context=$1 current_head
  sleep 0.1
  current_head=$(git -C "$WT" rev-parse HEAD 2>/dev/null || true)
  if [ -z "$OMP_ABORT_INITIAL_HEAD" ] || [ "$current_head" != "$OMP_ABORT_INITIAL_HEAD" ] \
    || ! fm_pool_worktree_clean "$WT"; then
    # The worktree still holds work; keep the task record with it so
    # reconciliation can account for what is still live.
    SPAWN_ABORT_PRESERVED=1
    echo "warning: $context found work to preserve in $WT" >&2
  elif (cd "$PROJ_ABS" && "$SCRIPT_DIR/fm-treehouse-command.sh" return --force "$WT" >/dev/null 2>&1); then
    [ -z "${TASK_TMP:-}" ] || rm -rf "$TASK_TMP"
    [ -z "$GIT_HOOKS_DIR" ] || rm -rf -- "$GIT_HOOKS_DIR"
    rm -rf -- "$STATE/$ID.omp-doorbell-ready.requests"
    rm -f "$STATE/$ID.status" "$STATE/$ID.turn-ended" "$STATE/$ID.meta" \
      "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-ready" "$STATE/$ID.omp-started" \
      "$STATE/$ID.omp-doorbell-ready"
    for _turnend_marker in "$STATE/$ID".turn-ended.*; do
      [ -e "$_turnend_marker" ] || continue
      rm -f -- "$_turnend_marker"
    done
  else
    SPAWN_ABORT_PRESERVED=1
    echo "warning: $context could not return the unchanged worktree $WT" >&2
  fi
}

# A sandbox task has no pre-endpoint marker screening, so its guarded
# Treehouse acquisition is the first code that can reject a marked slot.  Any
# failure in that guarded handoff must therefore retire the endpoint created
# for this spawn before the refusal escapes; otherwise the failed worker can
# remain alive with no task record.
spawn_sandbox_abort_endpoint() {
  [ "${IS_SANDBOX:-}" = 1 ] || return 0
  [ -n "${BACKEND:-}" ] && [ -n "${T:-}" ] || return 0
  fm_backend_kill "$BACKEND" "$T" >/dev/null 2>&1 || true
}

spawn_abort_cleanup() {
  local status=$? meta
  if [ -n "${DEVIN_CONFIG_PATH:-}" ]; then
    rm -f -- "$DEVIN_CONFIG_PATH"
    DEVIN_CONFIG_PATH=
  fi
  case "$PREWALK_ABORT_PHASE" in
    lease)
      PREWALK_ABORT_PHASE=none
      if ! (cd "$PROJ_ABS" && "$SCRIPT_DIR/fm-treehouse-command.sh" return "$WT" >/dev/null 2>&1); then
        echo "warning: OMP preflight could not return its leased worktree $WT" >&2
      fi
      ;;
    endpoint)
      PREWALK_ABORT_PHASE=none
      if ! spawn_omp_abort_endpoint_stopped; then
        SPAWN_ABORT_PRESERVED=1
        echo "warning: OMP spawn cleanup could not confirm its owned endpoint stopped; preserving its worktree and task artifacts" >&2
      else
        spawn_omp_abort_clean_unchanged_worktree "OMP spawn cleanup"
      fi
      ;;
    ambiguous)
      PREWALK_ABORT_PHASE=none
      SPAWN_ABORT_PRESERVED=1
      echo "warning: OMP spawn cleanup is preserving its leased worktree because backend endpoint creation was ambiguous" >&2
      ;;
    occupant)
      PREWALK_ABORT_PHASE=none
      SPAWN_ABORT_PRESERVED=1
      echo "warning: OMP Prewalk spawn cleanup is preserving its leased worktree because prior occupant liveness was not disproven" >&2
      ;;
  esac
  if [ "${RAW_LAUNCH_ABORT_LEASE:-0}" = 1 ]; then
    RAW_LAUNCH_ABORT_LEASE=0
    if ! (cd "$PROJ_ABS" && "$SCRIPT_DIR/fm-treehouse-command.sh" return "$WT" >/dev/null 2>&1); then
      echo "warning: raw launch preflight could not return its leased worktree $WT" >&2
    fi
  fi
  if [ "$SPAWN_POOL_LEASE_ABORT" = 1 ] && [ -n "${WT:-}" ] \
     && [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
    SPAWN_POOL_LEASE_ABORT=0
    if ! (cd "$PROJ_ABS" && "$SCRIPT_DIR/fm-treehouse-command.sh" return "$WT" >/dev/null 2>&1); then
      echo "warning: spawn claim failure could not return its leased worktree $WT" >&2
    fi
  fi
  if [ "$OMP_ABORT_CLEANUP" = 1 ]; then
    OMP_ABORT_CLEANUP=0
    meta="${STATE:-}/${ID:-}.meta"
    if ! spawn_omp_abort_ownership_proven "$meta"; then
      SPAWN_ABORT_PRESERVED=1
      echo "warning: OMP spawn cleanup could not prove ownership; preserving its endpoint, worktree, and task artifacts" >&2
    elif [ "${KIND:-}" = secondmate ]; then
      # A secondmate's home, metadata, and sessions are always preserved; the
      # provisional-record rollback below must not remove them either.
      SPAWN_ABORT_PRESERVED=1
      if ! grep -Fqx 'kind=secondmate' "$meta" || ! grep -Fqx "home=$WT" "$meta"; then
        echo "warning: OMP secondmate spawn cleanup could not prove persistent-home ownership; preserving its endpoint, home, metadata, and sessions" >&2
      elif ! spawn_omp_abort_endpoint_stopped "$meta"; then
        echo "warning: OMP secondmate spawn cleanup could not confirm its owned endpoint stopped; preserving its home, metadata, and sessions" >&2
      elif ! spawn_omp_secondmate_abort_retire_generation; then
        echo "warning: OMP secondmate launch cleanup could not retire every launch-generation artifact; the next launch may need explicit reconciliation" >&2
      else
        echo "warning: OMP secondmate launch failed after endpoint creation; stopped only its owned endpoint, retired its launch-generation artifacts, and preserved its persistent home, metadata, and sessions" >&2
      fi
    elif ! spawn_omp_abort_endpoint_stopped "$meta"; then
      SPAWN_ABORT_PRESERVED=1
      echo "warning: OMP spawn cleanup could not confirm its owned endpoint stopped; preserving its worktree and task artifacts" >&2
    else
      spawn_omp_abort_clean_unchanged_worktree "OMP spawn cleanup stopped its endpoint but"
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ] \
     && [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" != 1 ]; then
    if ! spawn_herdr_presentation_order_lock_acquire "${HERDR_PROJECTION_ABORT_SESSION:-}"; then
      echo "warning: herdr presentation focus lock unavailable; retaining the projection journal and refusing concurrent abort cleanup" >&2
      HERDR_PROJECTION_ABORT_CLEANUP=0
    fi
  fi
  if [ "$HERDR_PROJECTION_ABORT_CLEANUP" = 1 ]; then
    HERDR_PROJECTION_ABORT_CLEANUP=0
    fm_backend_herdr_projection_cleanup_exact \
      "$HERDR_PROJECTION_ABORT_SESSION" \
      "$HERDR_PROJECTION_ABORT_TASK_PANE" \
      "$HERDR_PROJECTION_ABORT_SEEDED_PANE" || true
  fi
  if [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ]; then
    HERDR_PRESENTATION_ORDER_LOCK_HELD=0
    fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
  fi
  if [ "$AGY_LAUNCH_PENDING" = 1 ]; then
    agy_abort_launch "${AGY_ABORT_DETAIL:-agy spawn aborted after launch submission began}"
  fi
  if [ -n "$AGY_SETTINGS_PATH" ] && [ "$SPAWN_ABORT_PRESERVED" != 1 ]; then
    rm -f -- "$AGY_SETTINGS_PATH"
    AGY_SETTINGS_PATH=
  fi
  if [ -n "$AGY_BRIEF_PATH" ] && [ "$SPAWN_ABORT_PRESERVED" != 1 ]; then
    rm -f -- "$AGY_BRIEF_PATH"
    AGY_BRIEF_PATH=
  fi
  if [ "$HERMES_ABORT_CLEANUP" = 1 ]; then
    HERMES_ABORT_CLEANUP=0
    hermes_abort_launch
  fi
  if [ "$ORCA_ABORT_CLEANUP" = 1 ]; then
    ORCA_ABORT_CLEANUP=0
    if [ -n "${ORCA_TERMINAL:-}" ]; then
      fm_backend_kill orca "$ORCA_TERMINAL" 2>/dev/null || true
    fi
    if [ -n "${ORCA_WORKTREE_ID:-}" ]; then
      if ! fm_backend_remove_worktree orca "$ORCA_WORKTREE_ID" 2>/dev/null; then
        # The leaked Orca worktree gets a recovery record below, so the
        # provisional dispatch record must be rolled back first - otherwise the
        # recovery write would resurrect a record the rollback just removed.
        if [ "$SPAWN_FRESH_COMMIT_PENDING" = 1 ]; then
          if ! spawn_fresh_commit_rollback; then
            status=1
          fi
          SPAWN_FRESH_COMMIT_PENDING=0
        fi
        mkdir -p "$STATE" 2>/dev/null || true
        if [ -d "$STATE" ]; then
          # This abort-recovery writer publishes the leaked Orca worktree's
          # record so a later teardown can remove it. An abort before the
          # ordinary publication above never took the per-task metadata
          # lifecycle lock, so take it here; otherwise a relaunch abort could
          # land this record inside a concurrent retirement of the previous
          # incarnation, where teardown's removal either destroys the recovery
          # record or the record resurrects a task retirement just closed.
          # The lock is released with the ordinary publication's below.
          if [ "$SPAWN_META_LOCK_HELD" != 1 ] \
             && SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta"); then
            fm_lock_acquire_wait "$SPAWN_META_LOCK" || {
              SPAWN_META_LOCK=
            }
            if [ -n "$SPAWN_META_LOCK" ]; then
              SPAWN_META_LOCK_HELD=1
            fi
          fi
          if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
            echo "warning: Orca abort cleanup could not lock task metadata; leaked Orca worktree $ORCA_WORKTREE_ID has no recovery record" >&2
          else
            {
              echo "window=$W"
              echo "worktree=${WT:-}"
              echo "project=$PROJ_ABS"
              echo "harness=$HARNESS"
              echo "kind=$KIND"
              [ -z "${MODE:-}" ] || echo "mode=$MODE"
              [ -z "${YOLO:-}" ] || echo "yolo=$YOLO"
              echo "tasktmp=${TASK_TMP:-}"
              echo "model=${MODEL:-default}"
              echo "effort=${EFFORT:-default}"
              echo "spawn_gen=$SPAWN_GEN"
              echo "backend=orca"
              echo "orca_worktree_id=$ORCA_WORKTREE_ID"
              [ -z "${ORCA_TERMINAL:-}" ] || echo "terminal=$ORCA_TERMINAL"
            } > "$STATE/$ID.meta" 2>/dev/null || true
          fi
        fi
      fi
    fi
  fi
  if [ -n "$SPAWN_CONTROL_LOCK" ]; then
    fm_lock_release "$SPAWN_CONTROL_LOCK" || true
  fi
  if [ "$SPAWN_TASK_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_LOCK" || true
  fi
  # A fresh spawn that published its provisional record but never reached the
  # backlog commit must not leave a task record the backlog does not own - but
  # only once cleanup is proven: when an abort branch deliberately preserved the
  # endpoint, worktree, or artifacts (SPAWN_ABORT_PRESERVED), the record stays so
  # reconciliation can still account for what is still live.
  if [ "$SPAWN_FRESH_COMMIT_PENDING" = 1 ] && [ "$SPAWN_ABORT_PRESERVED" != 1 ]; then
    if ! spawn_fresh_commit_rollback; then
      status=1
    fi
  fi
  if [ "$SPAWN_META_LOCK_HELD" = 1 ]; then
    SPAWN_META_LOCK_HELD=0
    fm_lock_release "$SPAWN_META_LOCK" || true
  fi
  # A spawn that aborts after claiming its slot but before its record survives
  # must not leave a claim naming a task no record describes. The release is a
  # read-then-remove, so it runs only while the project lock that wrote the
  # claim is still held (aborts before metadata publication); a later abort has
  # already released that lock and leaves the claim for the next spawn's
  # atomic replacement rather than racing it. The release itself never removes
  # another task's claim.
  if [ "$SPAWN_SLOT_CLAIMED" = 1 ] && [ -n "${WT:-}" ] \
     && [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ] \
     && fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    SPAWN_SLOT_CLAIMED=0
    if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
      fm_treehouse_slot_owner_release "$WT" "$ID" || true
    else
      echo "warning: leaving task $ID's slot claim on $WT in place; the Treehouse project lock is no longer held, so the next spawn's claim replaces it" >&2
    fi
  fi
  if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
    fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK" || true
  fi
  if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
    SPAWN_TASK_SET_LOCK_HELD=0
    fm_lock_release "$SPAWN_TASK_SET_LOCK" || true
  fi
  if [ "$CONFIG_INHERIT_LOCK_HELD" = 1 ]; then
    CONFIG_INHERIT_LOCK_HELD=0
    fm_lock_release "$CONFIG_INHERIT_LOCK" || true
  fi
  if [ -n "$TREEHOUSE_READY_DIR" ]; then
    rm -rf -- "$TREEHOUSE_READY_DIR"
    TREEHOUSE_READY_DIR=
  fi
  # A fresh spawn that aborted before submitting its launch leaves no worker to
  # use state/<id>.git-hooks, so it goes with the abort. The per-id spawn lock
  # is retaken so a concurrent spawn of the same id, which reinstalls the dir,
  # is never undone; a relaunch keeps its record and therefore its dir.
  if [ "$status" -ne 0 ] && [ -n "$GIT_HOOKS_DIR" ] && [ "$SPAWN_LAUNCH_SENT" = 0 ] &&
    fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
    if [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
      rm -rf -- "$GIT_HOOKS_DIR" 2>/dev/null || true
    fi
    fm_lock_release "$SPAWN_TASK_LOCK" || true
  fi
  return "$status"
}
trap spawn_abort_cleanup EXIT

# One bounded lock per live Herdr session/socket, shared across all homes.
# <session> is required so secondmate and primary spawns serialize against the
# same session without writing any other home's state directory.
spawn_herdr_presentation_order_lock_acquire() {
  local session=${1:-} attempt lock_path
  [ -n "$session" ] || session=$(fm_backend_herdr_session)
  lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") || return 1
  HERDR_PRESENTATION_ORDER_LOCK="$lock_path"
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$HERDR_PRESENTATION_ORDER_LOCK"; then
      HERDR_PRESENTATION_ORDER_LOCK_HELD=1
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  return 1
}

spawn_herdr_presentation_order_lock_release() {
  [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ] || return 0
  HERDR_PRESENTATION_ORDER_LOCK_HELD=0
  fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
}

# Batch dispatch (see header): when the first positional is an `id=repo` pair, treat every
# positional as one and spawn each by re-execing this script in single-task mode. We use
# the FM_ROOT path (not $0) so it works whatever cwd or relative path invoked us, and reuse
# the single path verbatim. A failed pair is reported and skipped; the rest still launch;
# exit is non-zero if any pair failed. Single-task invocations never carry an '=' in arg
# one (task ids are bare slugs), so they fall straight through to the logic below.
idpart=${POS[0]:-}
idpart=${idpart%%=*}
if [ "${#POS[@]}" -gt 0 ] && [ "${POS[0]}" != "$idpart" ] && case "$idpart" in */*) false ;; *) true ;; esac; then
  if [ -n "$ACCEPTED_LOCAL_BASE" ]; then
    echo "error: --accepted-local-base is task-scoped and cannot be combined with batch dispatch" >&2
    exit 1
  fi
  if [ "$KIND" != secondmate ] && [ -z "$HARNESS_ARG" ] && [ -f "$CONFIG/crew-dispatch.json" ]; then
    echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
    exit 1
  fi
  rc=0
  shared_args=()
  [ -z "$HARNESS_ARG" ] || shared_args+=(--harness "$HARNESS_ARG")
  [ -z "$MODEL" ] || shared_args+=(--model "$MODEL")
  [ -z "$EFFORT" ] || shared_args+=(--effort "$EFFORT")
  [ -z "$PREWALK_INTO" ] || shared_args+=(--prewalk-into "$PREWALK_INTO")
  [ "$DISPATCH_OVERRIDE_SET" -eq 0 ] || shared_args+=(--dispatch-override "$DISPATCH_OVERRIDE")
  [ -z "$BACKEND_ARG" ] || shared_args+=(--backend "$BACKEND_ARG")
  [ -z "$ACCEPTED_LOCAL_BASE" ] || shared_args+=(--accepted-local-base "$ACCEPTED_LOCAL_BASE")
  [ "$ALLOW_PROJECT_OMP_EXTENSIONS" -eq 0 ] || shared_args+=(--allow-project-omp-extensions)
  [ "$ALLOW_DUPLICATE_BRIEF_SET" -eq 0 ] || shared_args+=(--allow-duplicate-brief "$ALLOW_DUPLICATE_BRIEF")
  [ "$STAY_LOCAL_SET" -eq 0 ] || shared_args+=(--stay-local "$STAY_LOCAL")
  # One delivery contract applies to every pair in a batch, exactly like the shared
  # harness. Each pair still re-validates it against its own brief, so a batch
  # spanning several modes is two invocations rather than a silent mixed dispatch.
  [ "$MODE_SET" -eq 0 ] || shared_args+=(--mode "$MODE")
  [ "$YOLO_SET" -eq 0 ] || shared_args+=(--yolo "$YOLO")
  for pair in "${POS[@]}"; do
    case "$pair" in
      *=*) : ;;
      *) echo "error: batch dispatch expects every argument as id=repo; got '$pair'" >&2; rc=2; continue ;;
    esac
    if [ "$KIND" = secondmate ]; then
      echo "error: batch dispatch does not support --secondmate; spawn each secondmate explicitly" >&2
      rc=2
      continue
    elif [ "$KIND" = scout ]; then
      if FM_SPAWN_NO_GUARD=1 "$FM_ROOT/bin/fm-spawn.sh" "${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}" --scout; then :; else echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2; rc=1; fi
    else
      if FM_SPAWN_NO_GUARD=1 "$FM_ROOT/bin/fm-spawn.sh" "${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}"; then :; else echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2; rc=1; fi
    fi
  done
  exit "$rc"
fi
ID=${POS[0]}
fm_task_id_creation_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }
# Role partition: spawning new work is MAIN-owned. The supervision branch never
# spawns a task or worker; it reports and leaves creation to main (contract:
# bin/fm-lease-lib.sh; no-op in homes without a branch actor). Branch-driven
# recovery relaunch runs through the harness adapter, not this entrypoint.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "new-task spawn (fm-spawn)"
SPAWN_TASK_SET_LOCK=$(fm_task_set_lock_path "$STATE") || {
  echo "error: could not resolve task-set lock for $STATE" >&2
  exit 1
}
if ! fm_lock_try_acquire "$SPAWN_TASK_SET_LOCK"; then
  echo "error: another task publication or forced teardown is in progress for $STATE" >&2
  exit 1
fi
SPAWN_TASK_SET_LOCK_HELD=1
SPAWN_TASK_LOCK="$STATE/.spawn-$ID.lock"
if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
  echo "error: another spawn is already creating task $ID" >&2
  exit 1
fi
SPAWN_TASK_LOCK_HELD=1
# A model-switch receipt exists only for an OMP worker, so relaunch coordination
# with a switch (the control lock, the receipt scan, the label ordering) applies
# only when the worker being replaced or its replacement is OMP.
RELAUNCH_SWITCH_COORD=0
if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ] \
   && { [ "$RELAUNCH_PRIOR_HARNESS" = omp ] || [ "$HARNESS_ARG" = omp ]; }; then
  RELAUNCH_SWITCH_COORD=1
fi
if [ "$RELAUNCH" -eq 1 ]; then
  control_lock="$STATE/.control-$ID.lock"
  if [ -z "${FM_CONTROL_RELAUNCH_TX:-}" ] || [ "$(cat "$control_lock/pid" 2>/dev/null || true)" != "${FM_CONTROL_RELAUNCH_LOCK_OWNER:-$PPID}" ]; then
    if ! fm_lock_try_acquire "$control_lock"; then
      echo "error: another control action is already in progress for $ID" >&2
      exit 1
    fi
    SPAWN_CONTROL_LOCK=$control_lock
  fi
  if [ "$RELAUNCH_PRIOR_GEN" != "$(fm_meta_get "$RELAUNCH_META" spawn_gen)" ] \
     || { [ "$RELAUNCH_SWITCH_COORD" -eq 1 ] \
          && { [ "$RELAUNCH_PRIOR_MODEL" != "$(fm_meta_get "$RELAUNCH_META" model)" ] \
               || [ "$RELAUNCH_PRIOR_EFFORT" != "$(fm_meta_get "$RELAUNCH_META" effort)" ]; }; }; then
    echo "error: task $ID changed while acquiring relaunch ownership; retry the relaunch" >&2
    exit 1
  fi
fi

# Backlog preflight (bin/fm-backlog-transition-lib.sh). This spawn is about to
# become the sole owner of the row's In-flight transition, so prove the row is
# transitionable BEFORE any endpoint, worktree, or record exists: a refusal here
# costs nothing to unwind, while the same refusal after publication would strand
# a live pane. The authoritative mutation still runs under the meta lock below.
BACKLOG_TRANSITION=0
BACKLOG_ROW_STATE=
if fm_backlog_transition_applies "$CONFIG" "$DATA" "$KIND"; then
  BACKLOG_TRANSITION=1
  if fm_backlog_row_probe "$DATA" "$ID"; then
    BACKLOG_ROW_STATE=$FM_BACKLOG_ROW_STATE
  elif [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    echo "error: task $ID has no backlog item in this home, so dispatching it would leave a worker no record owns; add it first (bin/fm-tasks-axi.sh add $ID '<title>' --kind $KIND) and re-run" >&2
    exit 1
  else
    echo "error: task $ID's backlog item could not be read before dispatch ($FM_BACKLOG_ROW_ERROR)" >&2
    exit 1
  fi
  if ! fm_backlog_row_dispatchable "$BACKLOG_ROW_STATE"; then
    echo "error: this home's backlog item $ID is not dispatchable in state $BACKLOG_ROW_STATE; refusing before creating its endpoint or local copy" >&2
    exit 1
  fi
else
  BACKLOG_GATE_STATUS=$?
  if [ "$BACKLOG_GATE_STATUS" -eq 2 ]; then
    echo "error: task $ID cannot be dispatched because its backlog data directory is inaccessible: $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
fi
# A pending authoritative close survives a crashed teardown and is replayed at
# the next session start; dispatching over it would resurrect a task whose close
# is already recorded. The same check repeats under the meta lock before the
# record is published.
if [ -e "$STATE/$ID.backlog-close" ] || [ -L "$STATE/$ID.backlog-close" ]; then
  echo "error: task $ID has a pending authoritative backlog close at $STATE/$ID.backlog-close; finish or repair that close before dispatching a new worker" >&2
  exit 1
fi
PROJ=
ARG3=
FIRSTMATE_HOME=

if [ "$KIND" = secondmate ]; then
  case "${POS[1]:-}" in
    ''|claude|codex|opencode|pi|pi-signed|omp|grok|kimi|hermes|devin|agy)
      ARG3=${POS[1]:-}
      ;;
    *' '*)
      if [ "${#POS[@]}" -gt 2 ] || [ -d "${POS[1]}" ]; then
        FIRSTMATE_HOME=${POS[1]}
        ARG3=${POS[2]:-}
      else
        ARG3=${POS[1]}
      fi
      ;;
    *)
      FIRSTMATE_HOME=${POS[1]}
      ARG3=${POS[2]:-}
      ;;
  esac
else
  PROJ=${POS[1]:-}
  ARG3=${POS[2]:-}
fi
[ -z "$HARNESS_ARG" ] || ARG3=$HARNESS_ARG

# The verified launch command per adapter. The knowledge half of each adapter
# (busy-state source, exit command, dialogs, quirks) lives in the harness-adapters skill.
launch_template() {
  local harness=$1 kind=${2:-ship}
  # shellcheck disable=SC2016  # single quotes are deliberate: $(cat ...) expands in the crewmate pane, not here
  # Every template starts with exec at its executable: the full launch is
  # staged to a private script typed as /bin/bash <script>, and exec keeps
  # the pane foreground's process shape identical to a directly typed launch
  # (an extra bash parent reads as no agent running to the liveness
  # classifiers). exec sits at the executable - not as a prefix on the
  # assembled LAUNCH, which starts with env assignments - because only here
  # is the executable syntactically first. Later env prefixes (harness
  # markers, OMP_SKIP_SETUP, FM_TASK_ID) stay prefixes: VAR=val exec cmd
  # carries them through the replacement (verified live on tmux).
  case "$harness" in
    # CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false disables claude's interactive
    # predicted-next-prompt ghost text, which renders as dim/faint text inside an
    # otherwise-empty composer and would otherwise read like real typed input when
    # firstmate captures the pane (see the harness-adapters skill). It is a per-launch env
    # prefix scoped to this firstmate-launched agent; it never touches the captain's
    # global config. The CLI's --prompt-suggestions flag is print/SDK-mode only and
    # does NOT suppress the interactive ghost text (verified empirically), so the env
    # var is the correct control. The dim-aware composer reader in fm-tmux-lib.sh is
    # the defense-in-depth backstop for any pane this flag cannot reach.
    claude) printf '%s' 'CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false exec claude --dangerously-skip-permissions __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    codex)
      if [ "$kind" = secondmate ]; then
        printf '%s' 'exec codex __MODELFLAG____EFFORTFLAG__--dangerously-bypass-approvals-and-sandbox "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s' 'exec codex __MODELFLAG____EFFORTFLAG__--dangerously-bypass-approvals-and-sandbox -c "notify=[\"bash\",\"-c\",\"__TURNEND_SIGNAL__ __STATE__ __TASK_ID__ __SPAWN_GEN__\"]" "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      fi
      ;;
    opencode) printf '%s' 'OPENCODE_CONFIG_CONTENT='\''{"permission":{"*":"allow"}}'\'' exec opencode __MODELFLAG__--prompt "$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    pi|pi-signed)
      if [ "$kind" = secondmate ]; then
        printf '%s%s' "exec $harness" ' __MODELFLAG____EFFORTFLAG__-e __PITURNEND__ -e __PIWATCH__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      else
        printf '%s%s' "exec $harness" ' __MODELFLAG____EFFORTFLAG__-e __PIEXT__ "$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
      fi
      ;;
    omp)
      # --config layers the tracked worker posture overlay over the project and
      # captain config for this one launch. It pins composer predictions off so a
      # worker pane never draws predicted-next-message ghost text that the
      # composer reader could mistake for a typed draft. The primary session and
      # a secondmate's own primary never pass it.
      if [ "$kind" = secondmate ]; then
        # The explicit path is the exact same tracked file native project discovery sees.
        # OMP 17.1.8's discoverExtensionPaths path-resolves and deduplicates before loading, so this guarantees the integration without registering it twice.
        printf '%s' '__OMPENV__exec __OMPBIN__ --session-dir __OMPSESSIONDIR__ __OMPRESUMEFLAG__--auto-approve __MODELFLAG____EFFORTFLAG____PREWALKFLAG__-e __OMPPRIMARY__ __OMPMESSAGE__'
      else
        printf '%s' '__OMPENV__exec __OMPBIN__ --session-dir __OMPSESSIONDIR__ --auto-approve __MODELFLAG____EFFORTFLAG____PREWALKFLAG__-e __OMPEXT__ --config __OMPWORKEROVERLAY__ __OMPMESSAGE__'
      fi
      ;;
    # grok (Grok Build TUI): a positional prompt starts the supervised interactive
    # session. --always-approve auto-approves every tool execution (verified: the
    # crewmate runs fully autonomously, no permission gate), which an unattended
    # crewmate needs; it is the targeted equivalent of claude's
    # --dangerously-skip-permissions. grok's turn-end signal does NOT ride the
    # launch command - it is a Stop-event hook installed below (global hook +
    # per-task pointer), so the template is identical for ship/scout/secondmate.
    grok) printf '%s' 'exec grok --always-approve __MODELFLAG____EFFORTFLAG__"$(__OPINPUT__ encode launch-brief < __BRIEF__)"' ;;
    # Kimi Code rejects a positional prompt, so it launches bare and receives
    # only an absolute brief pointer after the TUI readiness gate below.
    # Its turn-end signal is a globally configured Stop hook plus a guarded
    # per-task worktree token, so no launch placeholder belongs here.
    kimi) printf '%s' 'exec __KIMIBIN__ __MODELFLAG__--auto' ;;
    # Devin CLI launches stay local: never -p, never --sandbox, and never a
    # /handoff in the launch command. Cloud Devin /handoff is a mid-task typed
    # command firstmate sends through fm-send on an explicit captain request
    # for a live devin crew - it is not a spawn flag (harness-adapters skill).
    devin) printf '%s' 'exec devin --permission-mode dangerous --config __DEVINCONFIG__ __MODELFLAG____EFFORTFLAG__--prompt-file __BRIEF__' ;;
    # agy (Antigravity CLI 1.5.21): --prompt-interactive submits the brief as
    # the first turn of the interactive TUI, --dangerously-skip-permissions
    # auto-approves every tool call (including writes outside the worktree), and
    # --settings applies the Firstmate-owned per-task settings file for this
    # session only, never saving it. That file pre-trusts the exact worktree,
    # because agy otherwise parks a fresh worktree on its folder-trust dialog,
    # and installs bin/fm-agy-state.sh as the title command that reports agy's
    # own agent_state. agy passes inherited harness markers to its tools, so
    # the foreign markers are cleared before exec (bin/fm-harness.sh).
    agy)
      [ "$kind" != secondmate ] || return 1
      printf '%s' 'exec env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS __AGYBIN__ --dangerously-skip-permissions --settings __AGYSETTINGS__ __MODELFLAG____EFFORTFLAG__--prompt-interactive "$(printf '"'"'Read the brief at %s and follow it exactly.'"'"' __AGYBRIEF__ | __OPINPUT__ encode launch-brief)"'
      ;;
    # The Hermes modern TUI is launched bare and receives the brief only after
    # its structural composer-ready gate below. __MODELFLAG__ carries both
    # --provider and --model (model_flag_for_harness). No CLI effort flag is
    # passed: v0.23.1 refuses --reasoning together with --tui (v0.20.0 dropped
    # it), so the same launch gate applies the verified session-scoped
    # /reasoning command instead. HERMES_NONINTERACTIVE=1 marks the pane as
    # unattended, which skips v0.23.1's one-time shared-metrics question on a
    # profile that never answered it without recording any answer; otherwise
    # that picker blocks the TUI indefinitely. --safe-mode is absent because
    # it disables rules, plugins, and lifecycle supervision.
    hermes)
      [ "$kind" != secondmate ] || return 1
      printf '%s' 'HERMES_NONINTERACTIVE=1 exec __HERMESBIN__ chat --tui --in __HERMESWORKTREE__ --no-restore-cwd __MODELFLAG____HERMESRESUMEFLAG__--accept-hooks --yolo --pass-session-id'
      ;;
    *) return 1 ;;
  esac
}

# Harness identities verified for crewmates and scouts only. A secondmate can
# never launch one, so every route that resolves a secondmate harness refuses
# here - before launch template selection - and reports the real reason instead
# of the generic "unknown harness" / "no verified launch template" fallback.
refuse_crew_only_secondmate() {  # <harness>
  case "$1" in
    hermes|devin|agy)
      echo "error: harness=$1 is verified for crewmates and scouts only; secondmate support is permanently refused" >&2
      exit 1
      ;;
  esac
}

raw_launch_omp_word_has_shell_grammar() {  # <word>
  case "$1" in
    -*|'!'|time|coproc|if|then|elif|else|fi|for|while|until|do|done|case|'esac'|function|select|in|bash|sh|zsh|fish|dash|ksh|csh|tcsh|eval|source|.|nohup|nice|timeout|stdbuf|setsid|chroot|runcon|unshare|taskset|ionice|sudo|doas|xargs|rlwrap|unbuffer|watch|strace|gdb|lldb|valgrind|flock|\[\[|\]\]|~*|*[\*\?\[]*) return 0 ;;
  esac
  return 1
}

raw_launch_omp_is_plain_assignment() {  # <word>
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]
}

raw_launch_omp_is_assignment_shaped() {  # <word>
  case "$1" in *=*) return 0 ;; esac
  return 1
}

raw_launch_omp_is_loader_assignment() {  # <word>
  case "$1" in LD_*=*|DYLD_*=*|LDR_*=*|LIBPATH=*|SHLIB_PATH=*) return 0 ;; esac
  return 1
}

raw_launch_omp_is_omp_path() {  # <word>
  case "$1" in */omp) return 0 ;; esac
  return 1
}

raw_launch_canonical_executable() {  # <path> <relative root>
  local path=$1 root=$2
  case "$path" in
    /*) ;;
    */*) path="$root/$path" ;;
    *) return 1 ;;
  esac
  path=$(/usr/bin/realpath -e -- "$path") || return 1
  [ -f "$path" ] && [ -x "$path" ] || return 1
  printf '%s\n' "$path"
}

raw_launch_executable_identity() {  # <canonical executable>
  /usr/bin/stat -Lc '%d:%i' -- "$1" 2>/dev/null \
    || /usr/bin/stat -f '%d:%i' -- "$1" 2>/dev/null
}

raw_launch_omp_is_script_executable() {  # <canonical executable>
  local prefix
  IFS= read -r -n 2 prefix < "$1" || true
  [ "$prefix" = '#!' ]
}

raw_launch_find_executable() {  # <bare target> <lookup path> <relative root>
  local target=$1 lookup_path=$2 root=$3 directory candidate
  local -a directories
  case "$target" in ''|*/*) return 1 ;; esac
  IFS=: read -r -a directories <<< "$lookup_path"
  for directory in "${directories[@]}"; do
    candidate="$directory/$target"
    [ -f "$candidate" ] && [ -x "$candidate" ] || continue
    raw_launch_canonical_executable "$candidate" "$root" && return 0
  done
  return 1
}

raw_launch_omp_is_wrapper_executable() {  # <canonical executable> <lookup path> <execution path> <relative root>
  local path=$1 lookup_path=$2 execution_path=$3 root=$4 path_identity wrapper wrapper_path wrapper_lookup_path path_entry
  local -a wrapper_lookup_entries
  case "${path##*/}" in
    command|env|exec|builtin|busybox|toybox|git|bash|sh|zsh|fish|dash|ksh|csh|tcsh|tmux|screen|byobu|zellij|dtach|abduco|dvtm|nohup|nice|timeout|stdbuf|setsid|chroot|runcon|unshare|taskset|ionice|sudo|doas|xargs|rlwrap|unbuffer|watch|strace|gdb|lldb|valgrind|flock|make|cmake|ninja|npm|npx|yarn|pnpm|pip|pip3|cargo|go|uv|poetry|docker|podman|ssh|scp|rsync|find|parallel|systemd-run|tar|gtar|bsdtar|star|cpio|pax|ar|7z|7za|7zr|zip|unzip|sed|ed|ex|vi|vim|nvi|less|more|man|info|pinfo|perldoc|pydoc|ld.so*|ld-linux*|ld-musl*|ld-*.so*|dyld|python*|perl*|ruby*|node|deno|java|php|lua*|tclsh*|awk|gawk|mawk|nawk) return 0 ;;
  esac
  path_identity=$(raw_launch_executable_identity "$path") || return 0
  for wrapper in env busybox toybox git bash sh zsh fish dash ksh csh tcsh tmux screen byobu zellij dtach abduco dvtm nohup nice timeout stdbuf setsid chroot runcon unshare taskset ionice sudo doas xargs rlwrap unbuffer watch strace gdb lldb valgrind flock make cmake ninja npm npx yarn pnpm pip pip3 cargo go uv poetry docker podman ssh scp rsync find parallel systemd-run tar gtar bsdtar star cpio pax ar 7z 7za 7zr zip unzip sed ed ex vi vim nvi less more man info pinfo perldoc pydoc python python3 perl ruby node deno java php lua tclsh awk gawk mawk nawk; do
    for wrapper_lookup_path in "$lookup_path" "$execution_path" "${PATH:-}" "/usr/bin:/bin:/usr/sbin:/sbin"; do
      case "$wrapper_lookup_path" in ''|:*|*::|*:|*$'\n'*|*$'\r'*) continue ;; esac
      IFS=: read -r -a wrapper_lookup_entries <<< "$wrapper_lookup_path"
      for path_entry in "${wrapper_lookup_entries[@]}"; do
        case "$path_entry" in /*) ;; *) continue 2 ;; esac
      done
      wrapper_path=$(raw_launch_find_executable "$wrapper" "$wrapper_lookup_path" "$root" 2>/dev/null || true)
      [ -n "$wrapper_path" ] || continue
      [ "$(raw_launch_executable_identity "$wrapper_path")" != "$path_identity" ] || return 0
    done
  done
  for wrapper_path in /lib/ld.so* /lib/ld-linux* /lib/ld-musl* /lib/ld-*.so* /lib/*/ld.so* /lib/*/ld-linux* /lib/*/ld-musl* /lib/*/ld-*.so* /lib64/ld.so* /lib64/ld-linux* /lib64/ld-musl* /lib64/ld-*.so* /usr/lib/ld.so* /usr/lib/ld-linux* /usr/lib/ld-musl* /usr/lib/ld-*.so* /usr/lib/*/ld.so* /usr/lib/*/ld-linux* /usr/lib/*/ld-musl* /usr/lib/*/ld-*.so* /usr/lib64/ld.so* /usr/lib64/ld-linux* /usr/lib64/ld-musl* /usr/lib64/ld-*.so* /usr/lib/dyld /usr/libexec/dyld; do
    wrapper_path=$(raw_launch_canonical_executable "$wrapper_path" "$root" 2>/dev/null || true)
    [ -n "$wrapper_path" ] || continue
    [ "$(raw_launch_executable_identity "$wrapper_path")" != "$path_identity" ] || return 0
  done
  return 1
}

raw_launch_omp_canonical_executable() {  # <path> <relative root> <lookup path> <execution path>
  local path omp_path path_identity omp_identity omp_lookup_path path_entry
  local -a omp_lookup_entries
  path=$(raw_launch_canonical_executable "$1" "$2") || return 1
  raw_launch_omp_is_wrapper_executable "$path" "$3" "$4" "$2" && return 1
  raw_launch_omp_is_script_executable "$path" && return 1
  raw_launch_omp_word_has_shell_grammar "${path##*/}" && return 1
  for omp_lookup_path in "$3" "$4" "${PATH:-}"; do
    case "$omp_lookup_path" in ''|:*|*::|*:|*$'\n'*|*$'\r'*) continue ;; esac
    IFS=: read -r -a omp_lookup_entries <<< "$omp_lookup_path"
    for path_entry in "${omp_lookup_entries[@]}"; do
      case "$path_entry" in /*) ;; *) continue 2 ;; esac
    done
    omp_path=$(raw_launch_find_executable omp "$omp_lookup_path" "$2" 2>/dev/null || true)
    [ -n "$omp_path" ] || continue
    [ "$path" != "$omp_path" ] || return 1
    path_identity=$(raw_launch_executable_identity "$path") || return 1
    omp_identity=$(raw_launch_executable_identity "$omp_path") || return 1
    [ "$path_identity" != "$omp_identity" ] || return 1
  done
  printf '%s\n' "$path"
}

raw_launch_omp_has_shell_expansion() {  # <raw command>
  case "$1" in
    *\$*|*\`*|*\\*|*\"*|*\'*|*[\*\?\[]*|*~*|*#*|*\!*) return 0 ;;
  esac
  return 1
}

raw_launch_omp_normalize() {  # <command -p flag> <assignment count> <target index> <words...>
  local command_p=$1 assignment_count=$2 target_index=$3 lookup_path execution_path path_entry entry target target_quoted index
  shift 3
  local -a words=("$@") lookup_entries
  RAW_LAUNCH_NORMALIZED='exec /usr/bin/env'
  for ((index = 0; index < assignment_count; index++)); do
    RAW_LAUNCH_NORMALIZED="$RAW_LAUNCH_NORMALIZED ${words[$index]}"
  done
  execution_path=${PATH:-}
  for ((index = 0; index < assignment_count; index++)); do
    case "${words[$index]}" in PATH=*) execution_path=${words[$index]#PATH=} ;; esac
  done
  if [ "$command_p" = 1 ]; then
    lookup_path=$(/usr/bin/getconf PATH) || return 1
  else
    lookup_path=$execution_path
  fi
  for path_entry in "$lookup_path" "$execution_path"; do
    case "$path_entry" in ''|:*|*::|*:|*$'\n'*|*$'\r'*) return 1 ;; esac
    IFS=: read -r -a lookup_entries <<< "$path_entry"
    for entry in "${lookup_entries[@]}"; do
      case "$entry" in /*) ;; *) return 1 ;; esac
    done
  done
  target=${words[$target_index]}
  case "$target" in
    /*) target=$(raw_launch_omp_canonical_executable "$target" "$RAW_LAUNCH_PATH_ROOT" "$lookup_path" "$execution_path") || return 1 ;;
    */*)
      if [ "$RAW_LAUNCH_RESOLVE_RELATIVE" != 1 ]; then
        RAW_LAUNCH_NEEDS_WORKTREE=1
        return 0
      fi
      target=$(raw_launch_omp_canonical_executable "$target" "$RAW_LAUNCH_PATH_ROOT" "$lookup_path" "$execution_path") || return 1
      ;;
    *)
      target=$(raw_launch_find_executable "$target" "$lookup_path" "$RAW_LAUNCH_PATH_ROOT") || return 1
      target=$(raw_launch_omp_canonical_executable "$target" "$RAW_LAUNCH_PATH_ROOT" "$lookup_path" "$execution_path") || return 1
      ;;
  esac
  for ((index = target_index; index < ${#words[@]}; index++)); do
    if [ "$index" = "$target_index" ]; then
      printf -v target_quoted '%q' "$target"
      RAW_LAUNCH_NORMALIZED="$RAW_LAUNCH_NORMALIZED $target_quoted"
    else
      RAW_LAUNCH_NORMALIZED="$RAW_LAUNCH_NORMALIZED ${words[$index]}"
    fi
  done
}

raw_launch_omp_classify() {  # <raw command>; sets RAW_LAUNCH_OMP_CLASS and RAW_LAUNCH_HARNESS
  # Raw commands are deliberately opaque to the pane shell.
  # This classifier recognizes only the tiny direct-command grammar that the old
  # raw-command contract already exposed through whitespace splitting.
  # It never evaluates or decodes shell syntax, so uncertainty fails closed before
  # a raw command can bypass OMP's verified launch path.
  local raw=$1 word index=0 assignment_count command_p=0
  local -a words
  RAW_LAUNCH_OMP_CLASS=ambiguous
  RAW_LAUNCH_HARNESS=
  RAW_LAUNCH_NORMALIZED=
  RAW_LAUNCH_NEEDS_WORKTREE=0
  raw_launch_omp_has_shell_expansion "$raw" && return 0
  case "$raw" in
    *$'\n'*|*$'\r'*|*[\;\|\&\<\>\(\)\{\}]*) return 0 ;;
  esac
  raw=${raw#"${raw%%[!$' \t']*}"}
  raw=${raw%"${raw##*[!$' \t']}"}
  [ -n "$raw" ] || return 0
  IFS=$' \t' read -r -a words <<< "$raw"
  while [ "$index" -lt "${#words[@]}" ]; do
    word=${words[$index]}
    if raw_launch_omp_is_plain_assignment "$word"; then
      case "$word" in *[\'\"\`\\\$]*) return 0 ;; esac
      raw_launch_omp_is_loader_assignment "$word" && return 0
      index=$((index + 1))
      continue
    fi
    break
  done
  assignment_count=$index
  [ "$index" -lt "${#words[@]}" ] || return 0
  word=${words[$index]}
  case "$word" in *[\'\"\`\\\$]*) return 0 ;; esac
  raw_launch_omp_is_assignment_shaped "$word" && return 0
  raw_launch_omp_is_omp_path "$word" && return 0
  raw_launch_omp_word_has_shell_grammar "$word" && return 0
  case "$word" in
    omp)
      RAW_LAUNCH_OMP_CLASS=omp
      return 0
      ;;
    command)
      index=$((index + 1))
      while [ "$index" -lt "${#words[@]}" ] && [ "${words[$index]}" = -p ]; do
        command_p=1
        index=$((index + 1))
      done
      if [ "$index" -lt "${#words[@]}" ] && [ "${words[$index]}" = -- ]; then
        index=$((index + 1))
      fi
      [ "$index" -lt "${#words[@]}" ] || return 0
      word=${words[$index]}
      raw_launch_omp_is_plain_assignment "$word" && return 0
      raw_launch_omp_is_assignment_shaped "$word" && return 0
      raw_launch_omp_is_omp_path "$word" && return 0
      raw_launch_omp_word_has_shell_grammar "$word" && return 0
      case "$word" in command|env|exec|builtin) return 0 ;; esac
      case "$word" in
        -*|*[\'\"\`\\\$]*) return 0 ;;
        omp) RAW_LAUNCH_OMP_CLASS=omp ;;
        *)
          RAW_LAUNCH_OMP_CLASS=non-omp
          RAW_LAUNCH_HARNESS=${word##*/}
          raw_launch_omp_normalize "$command_p" "$assignment_count" "$index" "${words[@]}" || {
            RAW_LAUNCH_OMP_CLASS=ambiguous
            return 0
          }
          ;;
      esac
      return 0
      ;;
    env|exec|builtin)
      # These wrappers can select a later executable without a shell evaluator.
      return 0
      ;;
    *)
      RAW_LAUNCH_OMP_CLASS=non-omp
      RAW_LAUNCH_HARNESS=${word##*/}
      raw_launch_omp_normalize 0 "$assignment_count" "$index" "${words[@]}" || {
        RAW_LAUNCH_OMP_CLASS=ambiguous
        return 0
      }
      return 0
      ;;
  esac
}

RAW_LAUNCH=0
RAW_LAUNCH_PATH_ROOT=
RAW_LAUNCH_NEEDS_WORKTREE=0
RAW_LAUNCH_RESOLVE_RELATIVE=0
RAW_LAUNCH_WORKTREE_READY=0
RAW_LAUNCH_ABORT_LEASE=0
case "$ARG3" in
  *[[:space:]]*)  # raw launch command (unverified-adapter escape hatch)
    if [ "$KIND" = secondmate ]; then
      echo "error: raw launch commands are unavailable for secondmates; select a verified harness adapter" >&2
      exit 1
    fi
    case "$PROJ" in
      projects/*) RAW_LAUNCH_PATH_ROOT="$PROJECTS/${PROJ#projects/}" ;;
      *) RAW_LAUNCH_PATH_ROOT=$PROJ ;;
    esac
    RAW_LAUNCH_PATH_ROOT=$(CDPATH='' builtin cd -P -- "$RAW_LAUNCH_PATH_ROOT" 2>/dev/null && builtin pwd -P) || {
      echo "error: raw launch project directory cannot be resolved: $PROJ" >&2
      exit 1
    }
    raw_launch_omp_classify "$ARG3"
    case "$RAW_LAUNCH_OMP_CLASS" in
      omp|ambiguous)
        echo "error: raw launch command could invoke omp; pass --harness omp for the verified OMP template" >&2
        exit 1
        ;;
    esac
    RAW_LAUNCH=1
    LAUNCH=$RAW_LAUNCH_NORMALIZED
    HARNESS=$RAW_LAUNCH_HARNESS
    ;;
  '')
    # No explicit harness: resolve from config. A secondmate AGENT launches on the
    # secondmate harness (config/secondmate-harness -> config/crew-harness -> own);
    # every other kind uses the crew harness only when no dispatch profile file is
    # active. Resolving here on every spawn is what makes the split DURABLE - a
    # respawn (recovery, /updatefirstmate, restart) re-resolves, so
    # config/secondmate-harness keeps governing secondmate launches across restarts.
    # The launch_template lookup below is the unverified-adapter guard for both
    # kinds: a harness with no template aborts the spawn.
    if [ "$KIND" = secondmate ]; then
      HARNESS=$("$FM_ROOT/bin/fm-harness.sh" secondmate)
      harness_src='config/secondmate-harness (falling back to config/crew-harness)'
    else
      if [ -f "$CONFIG/crew-dispatch.json" ]; then
        echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
        exit 1
      fi
      HARNESS=$("$FM_ROOT/bin/fm-harness.sh" crew)
      harness_src='config/crew-harness'
      CREW_MODEL_SOURCE=
      CREW_FALLBACK_REASON=
      CREW_FALLBACK_PROFILE=$("$SCRIPT_DIR/fm-harness.sh" crew-fallback-profile) || exit 1
      CREW_FALLBACK_HARNESS=
      CREW_FALLBACK_MODEL=
      CREW_FALLBACK_EFFORT=
      if [ -n "$CREW_FALLBACK_PROFILE" ]; then
        IFS=$'\t' read -r CREW_FALLBACK_HARNESS CREW_FALLBACK_MODEL CREW_FALLBACK_EFFORT <<< "$CREW_FALLBACK_PROFILE"
        [ "$CREW_FALLBACK_MODEL" != - ] || CREW_FALLBACK_MODEL=
        [ "$CREW_FALLBACK_EFFORT" != - ] || CREW_FALLBACK_EFFORT=
      fi
      if [ -n "$CREW_FALLBACK_HARNESS" ]; then
        case "$CREW_FALLBACK_HARNESS" in
          claude|codex|opencode|pi|pi-signed|omp|grok|kimi|hermes|devin|agy) ;;
          *) echo "error: config/crew-harness-fallback names an unverified harness: $CREW_FALLBACK_HARNESS" >&2; exit 1 ;;
        esac
        CREW_MODEL_SOURCE=primary
        if [ "$MODEL_SET" -eq 0 ]; then
          CREW_FALLBACK_REASON=$(fm_quota_profile_fallback_reason "$HARNESS" "$MODEL" || true)
        fi
        case "$CREW_FALLBACK_REASON" in
          provider_unavailable|quota_exhausted)
            HARNESS=$CREW_FALLBACK_HARNESS
            harness_src='config/crew-harness-fallback'
            CREW_MODEL_SOURCE=fallback
            [ -z "$CREW_FALLBACK_MODEL" ] || MODEL=$CREW_FALLBACK_MODEL
            if [ "$EFFORT_SET" -eq 0 ] && [ -n "$CREW_FALLBACK_EFFORT" ]; then
              EFFORT=$CREW_FALLBACK_EFFORT
            fi
            ;;
        esac
      fi
    fi
    if [ "$KIND" != secondmate ]; then
      LAUNCH=$(launch_template "$HARNESS" "$KIND") || { echo "error: no launch template for harness '$HARNESS' (from $harness_src or detection); pass a raw launch command to use an unverified adapter" >&2; exit 1; }
    fi
    ;;
  *)
    HARNESS=$ARG3
    [ "$KIND" != secondmate ] || refuse_crew_only_secondmate "$HARNESS"
    LAUNCH=$(launch_template "$HARNESS" "$KIND") || {
      # A relaunch with an unverified/raw recorded harness must still fail at
      # the stronger presentation recovery boundary when its exact endpoint is
      # journaled.  Otherwise the adapter lookup masks the safety refusal and
      # the caller cannot distinguish "unsupported raw" from "unsafe endpoint
      # recovery" (and, more importantly, future code could accidentally take
      # the fresh-launch path before inspecting the journal).
      if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" = ship ]; then
        relaunch_backend=$(fm_meta_get "$RELAUNCH_META" backend)
        [ -n "$relaunch_backend" ] || relaunch_backend=tmux
        if [ "$relaunch_backend" = herdr ] \
           && fm_backend_herdr_presentation_enabled "$CONFIG" \
           && { [ -e "$STATE/$ID.herdr-presentation" ] || [ -L "$STATE/$ID.herdr-presentation" ]; }; then
          echo "error: herdr presentation relaunch cannot safely reuse a journaled endpoint without replacing it; refusing to create a new pane" >&2
          exit 1
        fi
      fi
      if [ "$KIND" = secondmate ]; then
        echo "error: unknown secondmate harness '$HARNESS'; secondmates require a verified harness adapter" >&2
      else
        echo "error: unknown harness '$HARNESS'; pass a raw launch command to use an unverified adapter" >&2
      fi
      exit 1
    }
    ;;
esac

# Dispatch binding (docs/configuration.md "Typed dispatch resolution" owns the
# contract). A fresh crewmate or scout spawn whose task carries a clear recorded
# selection launches exactly that harness, model, effort, and Prewalk target
# (a model or effort the record leaves unset is not bound), with no raw launch
# command, unless --dispatch-override records why it differs. Non-clear and
# absent records leave the explicit intake flags in control. This runs before
# the secondmate and Hermes defaults below, so it compares what the caller asked for.
DISPATCH_RECORD="$DATA/$ID/dispatch-resolution.json"
if [ "$KIND" != secondmate ] && [ "$RELAUNCH" -eq 0 ] && [ -f "$CONFIG/crew-dispatch.json" ] \
  && { [ -e "$DISPATCH_RECORD" ] || [ -L "$DISPATCH_RECORD" ]; }; then
  dispatch_fields=$(jq -r --arg id "$ID" '
    def axis: if . == null then "" elif type == "string" and length > 0 and (explode | any(. < 32 or . == 127) | not) then . else error("bad axis") end;
    select(type == "object" and .task == $id and (.status | IN("clear", "ambiguous", "escalate", "error", "off")))
    | if .status == "clear" then
        select((.profile | type) == "object" and (.profile.harness | type) == "string" and .profile.harness != "" and (.selection | type) == "object")
        | .status, (.profile.harness | axis), (.profile.model | axis), (.profile.effort | axis), (.profile.prewalk_into | axis), (.selection | tojson)
      else .status, "", "", "", "", "" end' "$DISPATCH_RECORD" 2>/dev/null) || dispatch_fields=
  dispatch_status='' selected_harness='' selected_model='' selected_effort='' selected_prewalk='' selected_evidence=''
  {
    IFS= read -r dispatch_status
    IFS= read -r selected_harness
    IFS= read -r selected_model
    IFS= read -r selected_effort
    IFS= read -r selected_prewalk
    IFS= read -r selected_evidence
  } <<<"$dispatch_fields" || true
  if [ -z "$dispatch_status" ]; then
    echo "error: malformed dispatch resolution $DISPATCH_RECORD for task $ID; rerun bin/fm-dispatch-resolve.sh $DATA/$ID/brief.md --project <name>" >&2
    exit 1
  fi
  if [ "$dispatch_status" = clear ]; then
    if [ -z "$DISPATCH_OVERRIDE" ] \
      && { [ "$RAW_LAUNCH" -eq 1 ] || [ "$HARNESS" != "$selected_harness" ] \
        || { [ -n "$selected_model" ] && [ "$MODEL" != "$selected_model" ]; } \
        || { [ -n "$selected_effort" ] && [ "$EFFORT" != "$selected_effort" ]; } \
        || [ "$PREWALK_INTO" != "$selected_prewalk" ]; }; then
      echo "error: launch flags do not match the clear dispatch selection --harness $selected_harness${selected_model:+ --model $selected_model}${selected_effort:+ --effort $selected_effort}${selected_prewalk:+ --prewalk-into $selected_prewalk} recorded in $DISPATCH_RECORD; pass those flags with no raw launch command, or record this task's override with --dispatch-override <reason>" >&2
      exit 1
    fi
    DISPATCH_SELECTION=$selected_evidence
  fi
fi

if [ "$PRIMARY_HARNESS:$HARNESS" = devin:devin ]; then
  echo "error: Devin primary cannot launch Devin crewmates or secondmates; primary support is permanently refused" >&2
  exit 1
fi

# config/secondmate-harness may carry optional model/effort tokens alongside the
# harness ("<harness> [<model>] [<effort>]"). They apply only when this is a
# --secondmate spawn and no explicit per-spawn harness was supplied, so
# the harness itself came from the secondmate config fallback chain. Resolving
# here on every spawn makes the pin durable across respawns. Precedence: explicit
# --model/--effort flags still win over the file's tokens.
if [ "$KIND" = secondmate ] && [ -z "$ARG3" ]; then
  if [ "$MODEL_SET" -eq 0 ]; then
    SM_MODEL=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model)
    [ -z "$SM_MODEL" ] || MODEL=$SM_MODEL
  fi
  if [ "$EFFORT_SET" -eq 0 ]; then
    SM_EFFORT=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort)
    if [ -n "$SM_EFFORT" ]; then
      case "$SM_EFFORT" in
        low|medium|high|xhigh|max) EFFORT=$SM_EFFORT ;;
        *) echo "warning: config/secondmate-harness effort token '$SM_EFFORT' is not one of low, medium, high, xhigh, max; ignoring" >&2 ;;
      esac
    fi
  fi
  SECONDMATE_MODEL_SOURCE=
  SECONDMATE_FALLBACK_REASON=
  if [ "$KIND" = secondmate ]; then
    SM_FALLBACK_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" secondmate-fallback-harness)
    if [ -n "$SM_FALLBACK_HARNESS" ]; then
      SECONDMATE_MODEL_SOURCE=primary
      if [ "$MODEL_SET" -eq 0 ]; then
        SM_FALLBACK_REASON=$(fm_quota_secondmate_fallback_reason "$HARNESS" "$MODEL" || true)
      else
        SM_FALLBACK_REASON=
      fi
      case "$SM_FALLBACK_REASON" in
        provider_unavailable|quota_exhausted)
          SM_FALLBACK_MODEL=$("$SCRIPT_DIR/fm-harness.sh" secondmate-fallback-model)
          SM_FALLBACK_EFFORT=$("$SCRIPT_DIR/fm-harness.sh" secondmate-fallback-effort)
          HARNESS=$SM_FALLBACK_HARNESS
          harness_src='config/secondmate-harness-fallback'
          SECONDMATE_MODEL_SOURCE=fallback
          SECONDMATE_FALLBACK_REASON=$SM_FALLBACK_REASON
          if [ "$MODEL_SET" -eq 0 ]; then
            if [ -n "$SM_FALLBACK_MODEL" ]; then MODEL=$SM_FALLBACK_MODEL; else MODEL=; fi
          fi
          if [ "$EFFORT_SET" -eq 0 ]; then
            EFFORT=
            if [ -n "$SM_FALLBACK_EFFORT" ]; then
              case "$SM_FALLBACK_EFFORT" in
                low|medium|high|xhigh|max) EFFORT=$SM_FALLBACK_EFFORT ;;
                *) echo "warning: config/secondmate-harness-fallback effort token '$SM_FALLBACK_EFFORT' is not one of low, medium, high, xhigh, max; ignoring" >&2 ;;
              esac
            fi
          fi
          ;;
      esac
    fi
    refuse_crew_only_secondmate "$HARNESS"
    LAUNCH=$(launch_template "$HARNESS" "$KIND") || {
      echo "error: no verified secondmate launch template for harness '$HARNESS' (from $harness_src or detection)" >&2
      exit 1
    }
  fi
fi

# Hermes takes its inference provider as a separate --provider flag. A
# provider-qualified model `<provider>/<model-id>` splits at the first `/`,
# the same rule as config/supervision-branch-model, so the model id keeps any
# later slash; a bare model id keeps the verified openai-codex default.
hermes_split_model() {  # <model> -> sets HERMES_PROVIDER and HERMES_MODEL_ID
  case "$1" in
    */*) HERMES_PROVIDER=${1%%/*}; HERMES_MODEL_ID=${1#*/} ;;
    *) HERMES_PROVIDER=openai-codex; HERMES_MODEL_ID=$1 ;;
  esac
}

if [ "$HARNESS" = hermes ] && [ "$RAW_LAUNCH" -eq 0 ]; then
  if [ -z "$MODEL" ] || [ "$MODEL" = default ]; then
    MODEL=gpt-5.6-sol
  fi
  hermes_split_model "$MODEL"
  if ! [[ "$HERMES_PROVIDER" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || [ -z "$HERMES_MODEL_ID" ]; then
    echo "error: harness=hermes needs --model <model-id> or --model <provider>/<model-id>; got '$MODEL'" >&2
    exit 1
  fi
fi
if [ "$HARNESS" = hermes ]; then
  case "$BACKEND" in
    tmux|herdr) ;;
    *)
      echo "error: harness=hermes supports persistent TUI spawns only on tmux and herdr; backend=$BACKEND is refused" >&2
      exit 1
      ;;
  esac
fi
if [ "$RAW_LAUNCH" -eq 0 ]; then
  fm_backend_validate_harness_launch "$BACKEND" "$HARNESS" || exit 1
fi

if [ "$KIND" = secondmate ] && [ "$PREWALK_INTO_SET" -eq 0 ]; then
  PRIOR_PREWALK_META="$STATE/$ID.meta"
  if [ -f "$PRIOR_PREWALK_META" ] && [ ! -L "$PRIOR_PREWALK_META" ]; then
    PRIOR_PREWALK_INTO=$(fm_meta_get "$PRIOR_PREWALK_META" prewalk_into)
    if [ -n "$PRIOR_PREWALK_INTO" ]; then
      PREWALK_INTO=$PRIOR_PREWALK_INTO
      PREWALK_INTO_SET=1
    fi
  fi
fi

if [ "$PREWALK_INTO_SET" -eq 1 ]; then
  if [ "$HARNESS" != omp ]; then
    echo "error: --prewalk-into is supported only with harness=omp (resolved harness=$HARNESS)" >&2
    exit 1
  fi
  case "$LAUNCH" in
    *__PREWALKFLAG__*) ;;
    *)
      echo "error: --prewalk-into requires the verified OMP launch template and cannot be combined with a raw launch command" >&2
      exit 1
      ;;
  esac
fi

OMP_LAUNCH_TEMPLATE=0
if [ "$RAW_LAUNCH" -eq 0 ] && [ "$HARNESS" = omp ]; then
  OMP_LAUNCH_TEMPLATE=1
fi

case "$HARNESS" in
  pi|pi-signed) LAUNCH="FM_PI_HARNESS=$HARNESS $LAUNCH" ;;
  omp) LAUNCH="FM_OMP_HARNESS=omp $LAUNCH" ;;
esac

# pi-signed is an explicitly selected executable identity, not an alias that may
# silently fall back to pi. Resolve it from PATH before creating an endpoint and
# retain the literal name in the launch command and task metadata.
if [ "$HARNESS" = pi-signed ] && ! command -v pi-signed >/dev/null 2>&1; then
  echo "error: pi-signed executable not found on PATH; install the signed Pi wrapper or select a different verified harness" >&2
  exit 1
fi
omp_prewalk_probe_flags() {
  local binary=$1 help
  OMP_PREWALK_FLAG_PROBLEM=
  PREWALK_ENABLE_SUPPORTED=0
  PREWALK_DISABLE_SUPPORTED=0
  if ! help=$("$binary" --help 2>&1); then
    OMP_PREWALK_FLAG_PROBLEM="the selected OMP executable could not report its launch flags"
    return
  fi
  if printf '%s\n' "$help" | grep -F -- '--no-prewalk' >/dev/null 2>&1; then
    PREWALK_DISABLE_SUPPORTED=1
  fi
  if printf '%s\n' "$help" | grep -F -- '--prewalk ' >/dev/null 2>&1 \
    && printf '%s\n' "$help" | grep -F -- '--prewalk-into=' >/dev/null 2>&1; then
    PREWALK_ENABLE_SUPPORTED=1
  else
    OMP_PREWALK_FLAG_PROBLEM="the selected OMP executable does not expose native --prewalk and --prewalk-into flags"
  fi
}

omp_prewalk_target_problem() {
  local binary=$1 target=$2 launch_dir=$3 selector=$2 effort='' suffix catalog
  OMP_PREWALK_PROBLEM=$OMP_PREWALK_FLAG_PROBLEM
  [ "$PREWALK_ENABLE_SUPPORTED" = 1 ] || return
  command -v jq >/dev/null 2>&1 || {
    OMP_PREWALK_PROBLEM="jq is unavailable, so the OMP model catalog cannot be checked"
    return
  }
  if ! catalog=$(cd "$launch_dir" && "$binary" models --json 2>/dev/null); then
    OMP_PREWALK_PROBLEM="the OMP model catalog could not be read"
    return
  fi
  if ! printf '%s\n' "$catalog" | jq -e '.models | type == "array"' >/dev/null 2>&1; then
    OMP_PREWALK_PROBLEM="the OMP model catalog has no usable models array"
    return
  fi
  if printf '%s\n' "$catalog" | jq -e --arg selector "$target" \
    'any(.models[]; .selector == $selector)' >/dev/null 2>&1; then
    return
  fi
  case "$target" in
    *:*)
      suffix=${target##*:}
      case "$suffix" in
        off|minimal|low|medium|high|xhigh|max|auto)
          selector=${target%:*}
          effort=$suffix
          ;;
      esac
      ;;
  esac
  [ -n "$selector" ] || {
    OMP_PREWALK_PROBLEM="the model selector is empty"
    return
  }
  if ! printf '%s\n' "$catalog" | jq -e --arg selector "$selector" '
      any(.models[]; .selector == $selector)
    ' >/dev/null 2>&1; then
    OMP_PREWALK_PROBLEM="model '$selector' is not listed by OMP"
    return
  fi
  if [ -n "$effort" ] && ! printf '%s\n' "$catalog" | jq -e \
    --arg selector "$selector" --arg effort "$effort" '
      .models[]
      | select(.selector == $selector)
      | ((.thinking // []) | index($effort)) != null
    ' >/dev/null 2>&1; then
    OMP_PREWALK_PROBLEM="model '$selector' does not list effort '$effort'"
  fi
}

omp_prewalk_setting_state() {
  local binary=$1 launch_dir=$2 output value
  if ! output=$(cd "$launch_dir" && "$binary" config get prewalk.enabled --json 2>/dev/null); then
    printf '%s\n' unknown
    return
  fi
  value=$(printf '%s\n' "$output" | jq -r '
    if .key == "prewalk.enabled" and (.value | type) == "boolean"
    then (.value | tostring)
    else "unknown"
    end
  ' 2>/dev/null || printf '%s\n' unknown)
  case "$value" in true|false) printf '%s\n' "$value" ;; *) printf '%s\n' unknown ;; esac
}

validate_omp_prewalk_for_launch_dir() {
  local launch_dir=$1 setting_state
  [ -n "$PREWALK_INTO" ] || return 0
  omp_prewalk_target_problem "$OMP_BIN_CANON" "$PREWALK_INTO" "$launch_dir"
  if [ -n "$OMP_PREWALK_PROBLEM" ]; then
    echo "warning: OMP prewalk target '$PREWALK_INTO' will not be used: $OMP_PREWALK_PROBLEM" >&2
    if [ "$PREWALK_DISABLE_SUPPORTED" = 1 ]; then
      PREWALK_DISABLED=1
    else
      setting_state=$(omp_prewalk_setting_state "$OMP_BIN_CANON" "$launch_dir")
      case "$setting_state" in
        false) PREWALK_DISABLED=0 ;;
        true)
          echo "error: OMP prewalk.enabled=true in $launch_dir, but the selected OMP executable lacks --no-prewalk; use an OMP build with --no-prewalk or set prewalk.enabled=false before retrying" >&2
          exit 1
          ;;
        *)
          echo "error: OMP prewalk.enabled could not be read from $launch_dir and the selected OMP executable lacks --no-prewalk; use an OMP build with --no-prewalk or set prewalk.enabled=false before retrying" >&2
          exit 1
          ;;
      esac
    fi
    echo "warning: continuing the full trajectory on starting model '${MODEL:-default}' without prewalk" >&2
    PREWALK_INTO=
  fi
}

validate_firstmate_home_for_spawn() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$FM_HOME")
  abs_root=$(resolved_existing_dir "$FM_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: secondmate home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: secondmate home cannot be the active firstmate home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: secondmate home cannot be the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: secondmate home cannot be inside the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: secondmate home cannot be inside the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: secondmate home cannot be an ancestor of the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: secondmate home cannot be an ancestor of the firstmate repo: $home" >&2
    return 1
  fi
  validate_firstmate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/$SUB_HOME_MARKER" ]; then
    echo "error: firstmate home $home is not a seeded secondmate home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/$SUB_HOME_MARKER" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: firstmate home $home is marked for secondmate ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a firstmate home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a firstmate home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_firstmate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: secondmate $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the active firstmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the firstmate repo: $dir" >&2
      return 1
    fi
  done
}

if [ "$KIND" = secondmate ]; then
  if [ -z "$FIRSTMATE_HOME" ] && [ -f "$STATE/$ID.meta" ]; then
    FIRSTMATE_HOME=$(grep '^home=' "$STATE/$ID.meta" | cut -d= -f2- || true)
  fi
  if [ -z "$FIRSTMATE_HOME" ]; then
    FIRSTMATE_HOME=$(secondmate_registry_field "$DATA/secondmates.md" "$ID" home || true)
  fi
fi

if [ "$KIND" = secondmate ]; then
  [ -n "$FIRSTMATE_HOME" ] || { echo "error: no firstmate home supplied or registered for $ID" >&2; exit 1; }
  PROJ_ABS=$(validate_firstmate_home_for_spawn "$ID" "$FIRSTMATE_HOME")
  if [ -e "$DATA/secondmates.md" ] || [ -L "$DATA/secondmates.md" ]; then
    if ! secondmate_registry_validate_bindings "$DATA/secondmates.md" resolve_path "$ID" "$FIRSTMATE_HOME"; then
      echo "error: $SECONDMATE_REGISTRY_ERROR" >&2
      exit 1
    fi
    SECONDMATE_PROJECTS=$SECONDMATE_REGISTRY_MATCH_PROJECTS
  fi
  BRIEF=$(secondmate_spawn_brief "$PROJ_ABS" "$DATA/$ID/brief.md") || exit 1
fi

OMP_BIN=
OMP_BIN_CANON=
OMP_BUN_CANON=
OMP_BUN_LAUNCH_PATH=
OMP_BUN_LAUNCH_DIR=
OMP_LAUNCH_ENV=
OMP_LAUNCH_PATH_GUARD=
OMP_PRIMARY_EXTENSION=
OMP_SESSION_DIR=
OMP_SESSION_POINTER=
OMP_RESUME_FILE=
OMP_SECONDMATE_RELAUNCH=0
OMP_SECONDMATE_PRIOR_STATE=fresh
if [ "$HARNESS" = omp ]; then
  case "$BACKEND" in
    tmux|herdr) ;;
    *)
      echo "error: harness=omp support is verified only on backend=tmux or backend=herdr (selected backend=$BACKEND)" >&2
      exit 1
      ;;
  esac
fi
if [ "$BACKEND" = orca ]; then
  fm_backend_orca_runtime_check || exit 1
fi
if [ "$HARNESS" = omp ]; then
  OMP_BIN=$("$SCRIPT_DIR/fm-omp-capabilities.sh" --print-binary) || exit 1
  OMP_BIN_CANON=$(fm_omp_process_resolve_path "$OMP_BIN") || {
    echo "error: selected OMP executable cannot be canonicalized: $OMP_BIN" >&2
    exit 1
  }
  OMP_LAUNCH_IDENTITY=$(fm_omp_process_launch_identity "$OMP_BIN_CANON") || {
    echo "error: selected OMP executable has no verifiable launch identity: $OMP_BIN_CANON" >&2
    exit 1
  }
  OMP_BUN_CANON=$(printf '%s\n' "$OMP_LAUNCH_IDENTITY" | sed -n '1p')
  OMP_LAUNCH_ENTRYPOINT=$(printf '%s\n' "$OMP_LAUNCH_IDENTITY" | sed -n '2p')
  OMP_BUN_LAUNCH_PATH=$(printf '%s\n' "$OMP_LAUNCH_IDENTITY" | sed -n '3p')
  if [ "$OMP_LAUNCH_ENTRYPOINT" != "$OMP_BIN_CANON" ]; then
    echo "error: selected OMP launch identity does not preserve its canonical entrypoint" >&2
    exit 1
  fi
  if [ -n "$OMP_BUN_LAUNCH_PATH" ]; then
    OMP_BUN_LAUNCH_DIR=$(cd "$(dirname "$OMP_BUN_LAUNCH_PATH")" 2>/dev/null && pwd -P) || {
      echo "error: selected Bun runtime directory cannot be resolved" >&2
      exit 1
    }
    case "$OMP_BUN_LAUNCH_DIR" in
      *:*) echo "error: selected Bun runtime directory cannot be represented in PATH" >&2; exit 1 ;;
    esac
  fi
  if [ -n "$PREWALK_INTO" ]; then
    omp_prewalk_probe_flags "$OMP_BIN_CANON"
  fi
  if [ "$KIND" = secondmate ]; then
    OMP_PRIOR_META="$STATE/$ID.meta"
    if [ -L "$OMP_PRIOR_META" ]; then
      echo "error: refusing OMP secondmate recovery through symlinked metadata: $OMP_PRIOR_META" >&2
      exit 1
    fi
    if [ -f "$OMP_PRIOR_META" ]; then
      OMP_PRIOR_BACKEND=$(fm_backend_of_meta "$OMP_PRIOR_META")
      OMP_PRIOR_TARGET=$(fm_backend_target_of_meta "$OMP_PRIOR_META")
      if [ -z "$OMP_PRIOR_TARGET" ]; then
        OMP_SECONDMATE_PRIOR_STATE=missing
      else
        OMP_SECONDMATE_PRIOR_STATE=$(fm_backend_agent_state "$OMP_PRIOR_BACKEND" "$OMP_PRIOR_TARGET" "$OMP_PRIOR_META" 2>/dev/null) \
          || OMP_SECONDMATE_PRIOR_STATE=unreadable
      fi
      case "$OMP_SECONDMATE_PRIOR_STATE" in
        dead)
          if ! fm_backend_kill "$OMP_PRIOR_BACKEND" "$OMP_PRIOR_TARGET"; then
            echo "error: OMP secondmate $ID is dead but its recorded endpoint could not be retired; refusing duplicate launch" >&2
            exit 1
          fi
          OMP_POST_KILL_STATE=$(fm_backend_agent_state "$OMP_PRIOR_BACKEND" "$OMP_PRIOR_TARGET" "$OMP_PRIOR_META" 2>/dev/null) \
            || OMP_POST_KILL_STATE=unreadable
          if [ "$OMP_POST_KILL_STATE" != missing ]; then
            echo "error: OMP secondmate $ID endpoint did not become authoritatively missing after dead-agent cleanup; refusing duplicate launch" >&2
            exit 1
          fi
          OMP_SECONDMATE_RELAUNCH=1
          ;;
        missing)
          OMP_SECONDMATE_RELAUNCH=1
          ;;
        alive)
          echo "error: OMP secondmate $ID already has a live agent at $OMP_PRIOR_TARGET; refusing duplicate launch" >&2
          exit 1
          ;;
        ambiguous)
          echo "error: OMP secondmate $ID has an ambiguous agent process at $OMP_PRIOR_TARGET; refusing duplicate launch" >&2
          exit 1
          ;;
        unreadable|*)
          echo "error: OMP secondmate $ID endpoint state is unreadable at ${OMP_PRIOR_TARGET:-unknown}; refusing duplicate launch" >&2
          exit 1
          ;;
      esac
    fi
    if [ "$OMP_SECONDMATE_RELAUNCH" = 1 ]; then
      for artifact in \
        "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-ready" \
        "$STATE/$ID.omp-started" "$STATE/$ID.omp-doorbell-ready" \
        "$STATE/$ID.omp-doorbell-failed"; do
        if [ -L "$artifact" ] || { [ -e "$artifact" ] && [ ! -f "$artifact" ]; }; then
          echo "error: refusing OMP secondmate relaunch through unsafe artifact path: $artifact" >&2
          exit 1
        fi
      done
      OMP_REQUESTS_DIR="$STATE/$ID.omp-doorbell-ready.requests"
      if [ -L "$OMP_REQUESTS_DIR" ] || { [ -e "$OMP_REQUESTS_DIR" ] && [ ! -d "$OMP_REQUESTS_DIR" ]; }; then
        echo "error: refusing OMP secondmate relaunch through unsafe artifact path: $OMP_REQUESTS_DIR" >&2
        exit 1
      fi
    else
      for artifact in "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-ready" "$STATE/$ID.omp-started"; do
        if [ -e "$artifact" ] || [ -L "$artifact" ]; then
          echo "error: refusing OMP secondmate launch because worker-only artifact exists at $artifact" >&2
          exit 1
        fi
      done
    fi
  else
    if [ "$RELAUNCH" -eq 1 ]; then
      OMP_PRIOR_META=$RELAUNCH_META
      if [ -L "$OMP_PRIOR_META" ]; then
        echo "error: refusing OMP relaunch through symlinked metadata: $OMP_PRIOR_META" >&2
        exit 1
      fi
      for artifact in \
        "$STATE/$ID.status" "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-ready" \
        "$STATE/$ID.omp-started" "$STATE/$ID.omp-doorbell-ready" \
        "$STATE/$ID.omp-doorbell-failed"; do
        if [ -L "$artifact" ] || { [ -e "$artifact" ] && [ ! -f "$artifact" ]; }; then
          echo "error: refusing OMP relaunch through unsafe artifact path: $artifact" >&2
          exit 1
        fi
      done
      OMP_REQUESTS_DIR="$STATE/$ID.omp-doorbell-ready.requests"
      if [ -L "$OMP_REQUESTS_DIR" ] || { [ -e "$OMP_REQUESTS_DIR" ] && [ ! -d "$OMP_REQUESTS_DIR" ]; }; then
        echo "error: refusing OMP relaunch through unsafe artifact path: $OMP_REQUESTS_DIR" >&2
        exit 1
      fi
      for request_artifact in "$OMP_REQUESTS_DIR"/* "$OMP_REQUESTS_DIR"/.[!.]* "$OMP_REQUESTS_DIR"/..?*; do
        [ -e "$request_artifact" ] || [ -L "$request_artifact" ] || continue
        if [ -L "$request_artifact" ] || [ ! -f "$request_artifact" ]; then
          echo "error: refusing OMP relaunch through unsafe request entry: $request_artifact" >&2
          exit 1
        fi
      done
      if [ -f "$OMP_PRIOR_META" ]; then
        if ! fm_backend_validate_task_endpoint "$OMP_PRIOR_META" "$ID" >/dev/null 2>&1; then
          echo "error: OMP relaunch $ID recorded endpoint identity is invalid or does not match this task; refusing to recover" >&2
          exit 1
        fi
        OMP_PRIOR_BACKEND=$FM_BACKEND_VALIDATED_BACKEND
        OMP_PRIOR_TARGET=$FM_BACKEND_VALIDATED_TARGET
        OMP_PRIOR_WORKTREE=$(fm_meta_get "$OMP_PRIOR_META" worktree)
        if [ -z "$OMP_PRIOR_WORKTREE" ] || [ ! -d "$OMP_PRIOR_WORKTREE" ]; then
          echo "error: OMP relaunch $ID recorded worktree is missing or unreadable; refusing to recover" >&2
          exit 1
        fi
        OMP_PRIOR_STATE=$(fm_backend_agent_state "$OMP_PRIOR_BACKEND" "$OMP_PRIOR_TARGET" "$OMP_PRIOR_META" 2>/dev/null) \
          || OMP_PRIOR_STATE=unreadable
        case "$OMP_PRIOR_STATE" in
          missing|dead) ;;
          alive)
            echo "error: OMP relaunch $ID still has a live agent at $OMP_PRIOR_TARGET; refusing duplicate launch" >&2
            exit 1
            ;;
          ambiguous)
            echo "error: OMP relaunch $ID has an ambiguous agent process at $OMP_PRIOR_TARGET; refusing duplicate launch" >&2
            exit 1
            ;;
          unverified)
            echo "error: OMP relaunch $ID backend $OMP_PRIOR_BACKEND cannot prove its endpoint stopped; refusing duplicate launch" >&2
            exit 1
            ;;
          unreadable|*)
            echo "error: OMP relaunch $ID endpoint state is unreadable at $OMP_PRIOR_TARGET; refusing duplicate launch" >&2
            exit 1
            ;;
        esac
      else
        echo "error: OMP relaunch $ID has no metadata to recover" >&2
        exit 1
      fi
    else
      for artifact in \
        "$STATE/$ID.meta" "$STATE/$ID.status" "$STATE/$ID.omp-ext.ts" \
        "$STATE/$ID.omp-ready" "$STATE/$ID.omp-started" "$STATE/$ID.omp-doorbell-ready" \
        "$STATE/$ID.omp-doorbell-failed" "$STATE/$ID.omp-doorbell-ready.requests" "/tmp/fm-$ID"; do
        if [ -e "$artifact" ] || [ -L "$artifact" ]; then
          echo "error: refusing OMP spawn because task $ID already has artifacts at $artifact; reconcile or clean the prior task before retrying" >&2
          exit 1
        fi
      done
    fi
  fi
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

resolve_kimi_binary() {
  local candidate dir fallback
  candidate=$(command -v kimi 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  fallback="${HOME:-}/.kimi-code/bin/kimi"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: kimi executable not found; searched PATH for 'kimi' and fallback '$fallback'" >&2
  return 1
}

resolve_hermes_binary() {
  local candidate dir fallback
  candidate=$(command -v hermes 2>/dev/null || true)
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    case "$candidate" in
      /*) printf '%s\n' "$candidate"; return 0 ;;
      *)
        dir=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || dir=
        if [ -n "$dir" ]; then
          printf '%s/%s\n' "$dir" "$(basename "$candidate")"
          return 0
        fi
        ;;
    esac
  fi
  fallback="${HOME:-}/.local/bin/hermes"
  if [ -n "${HOME:-}" ] && [ -x "$fallback" ]; then
    printf '%s\n' "$fallback"
    return 0
  fi
  echo "error: Hermes executable not found; searched PATH for 'hermes' and fallback '$fallback'" >&2
  return 1
}

resolve_hermes_home() {
  local binary=$1 config home
  config=$("$binary" config path 2>/dev/null) || {
    echo "error: Hermes could not report its active config path" >&2
    return 1
  }
  case "$config" in /*/config.yaml) ;; *) echo "error: Hermes reported an unexpected config path: $config" >&2; return 1 ;; esac
  [ -f "$config" ] && [ ! -L "$config" ] || {
    echo "error: Hermes config must be a regular non-symlink file: $config" >&2
    return 1
  }
  home=$(cd "$(dirname "$config")" 2>/dev/null && pwd -P) || {
    echo "error: Hermes home could not be resolved from $config" >&2
    return 1
  }
  [ "$config" = "$home/config.yaml" ] || {
    echo "error: Hermes config path does not resolve directly inside its active home: $config" >&2
    return 1
  }
  printf '%s\n' "$home"
}

model_flag_for_harness() {
  local harness=$1 model=$2 effort=${3:-}
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|agy)
      printf -- '--model %s ' "$(shell_quote "$model")"
      ;;
    hermes)
      hermes_split_model "$model"
      printf -- '--provider %s --model %s ' "$(shell_quote "$HERMES_PROVIDER")" "$(shell_quote "$HERMES_MODEL_ID")"
      ;;
    devin)
      case "$effort" in
        low|medium|high|xhigh|max) model="$model-$effort" ;;
      esac
      printf -- '--model %s ' "$(shell_quote "$model")"
      ;;
  esac
}

effort_flag_for_harness() {
  local harness=$1 effort=$2
  [ -n "$effort" ] && [ "$effort" != default ] || return 0
  case "$harness" in
    claude)
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    codex)
      # The installed codex config schema uses model_reasoning_effort, and the
      # bundled model catalog advertises low|medium|high|xhigh. Omit max rather
      # than passing an unsupported value.
      case "$effort" in
        low|medium|high|xhigh) printf -- '-c %s ' "$(shell_quote "model_reasoning_effort=\"$effort\"")" ;;
      esac
      ;;
    grok)
      # grok exposes both --effort and --reasoning-effort; firstmate's profile
      # axis is the reasoning knob. As of grok 0.2.99, --reasoning-effort accepts
      # only low|medium|high and rejects both xhigh and max, so omit those rather
      # than passing a known-bad value.
      case "$effort" in
        low|medium|high) printf -- '--reasoning-effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    pi|pi-signed|omp)
      # Pi and OMP accept the full shared effort vocabulary, including max,
      # through their separately selected --thinking launch flags.
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--thinking %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    agy)
      # agy accepts the full shared vocabulary, but each model supports only
      # its own subset. The managed selection is checked before launch.
      case "$effort" in
        low|medium|high|xhigh|max) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
      esac
      ;;
    # opencode's interactive `opencode --prompt` launch has a verified --model
    # flag but no verified effort flag. Its `opencode run --variant` flag belongs
    # to a different, non-interactive launch mode, so fm-spawn does not pass it.
    # kimi likewise has no reasoning-effort flag; the requested axis stays in
    # task metadata but never reaches the launch command. hermes v0.23.1
    # refuses --reasoning on its TUI launch; spawn applies the effort through
    # the session-scoped /reasoning command after readiness instead.
  esac
}
prewalk_flag_for_harness() {
  local harness=$1 target=$2 disabled=$3 disable_supported=$4
  [ "$harness" = omp ] || return 0
  if [ "$disabled" = 1 ] && [ "$disable_supported" = 1 ]; then
    printf '%s' '--no-prewalk '
    return
  fi
  [ -n "$target" ] || return 0
  printf -- '--prewalk --prewalk-into=%s ' "$(shell_quote "$target")"
}


case "$LAUNCH" in
  *__KIMIBIN__*)
    KIMI_BIN=$(resolve_kimi_binary) || exit 1
    LAUNCH=${LAUNCH//__KIMIBIN__/$(shell_quote "$KIMI_BIN")}
    if [ "$KIND" != secondmate ]; then
      "$FM_ROOT/bin/fm-kimi-turnend-hook.sh" install || {
        echo "error: refusing Kimi spawn because the global turn-end hook could not be installed safely" >&2
        exit 1
      }
    fi
    ;;
esac

if [ "$HARNESS" = agy ] && [ "$RAW_LAUNCH" -eq 0 ]; then
  AGY_BIN=$(fm_resolve_agy_binary) || exit 1
  agy_selection=()
  case "$MODEL" in ''|default) ;; *) agy_selection+=(--model "$MODEL") ;; esac
  case "$EFFORT" in low|medium|high|xhigh|max) agy_selection+=(--effort "$EFFORT") ;; esac
  if [ "${#agy_selection[@]}" -gt 0 ]; then
    # Interactive agy can silently fall back. Print mode validates the same
    # flags before reading the stream; EOF supplies no prompt and opens no turn.
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    if ! fm_run_timed 30 "$AGY_BIN" --print '' --input-format stream-json --output-format stream-json \
      "${agy_selection[@]}" </dev/null >/dev/null; then
      echo "error: agy could not verify the requested selection (model=${MODEL:-default} effort=${EFFORT:-default}); refusing launch" >&2
      exit 1
    fi
  fi
fi

HERMES_BIN=
HERMES_HOME_DIR=
HERMES_SESSION_FILE=
HERMES_STARTED=
HERMES_RESUME_ID=
HERMES_OWNER_TOKEN=
HERMES_LAUNCH_TEMPLATE=0
case "$LAUNCH" in
  *__HERMESBIN__*)
    HERMES_LAUNCH_TEMPLATE=1
    HERMES_BIN=$(resolve_hermes_binary) || exit 1
    HERMES_HOME_DIR=$(resolve_hermes_home "$HERMES_BIN") || exit 1
    HERMES_BIN="$HERMES_BIN" "$FM_ROOT/bin/fm-hermes-turnend-hook.sh" install || {
      echo "error: refusing Hermes spawn because the lifecycle bridge could not be installed safely or the profile's running gateway has not loaded it" >&2
      exit 1
    }
    HERMES_SESSION_FILE="$STATE/$ID.hermes-session"
    if [ -e "$HERMES_SESSION_FILE" ] || [ -L "$HERMES_SESSION_FILE" ]; then
      if [ -f "$HERMES_SESSION_FILE" ] && [ ! -L "$HERMES_SESSION_FILE" ] \
        && [ "$(wc -l < "$HERMES_SESSION_FILE" 2>/dev/null | tr -d '[:space:]')" = 1 ]; then
        HERMES_RESUME_ID=$(head -n 1 "$HERMES_SESSION_FILE" 2>/dev/null || true)
      fi
      case "$HERMES_RESUME_ID" in
        '') ;;
        *[[:cntrl:]]*) HERMES_RESUME_ID= ;;
        *) [ "${#HERMES_RESUME_ID}" -le 200 ] || HERMES_RESUME_ID= ;;
      esac
      if [ -z "$HERMES_RESUME_ID" ]; then
        echo "error: refusing Hermes spawn: $HERMES_SESSION_FILE exists but carries no usable resumable session id; a fresh session would be bound to that stale sidecar and its lifecycle bridge would never acknowledge a turn. Remove it (or run fm-teardown.sh $ID --force) and respawn" >&2
        exit 1
      fi
    fi
    LAUNCH=${LAUNCH//__HERMESBIN__/$(shell_quote "$HERMES_BIN")}
    ;;
esac

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || { echo "error: firstmate home does not exist or is not a directory: $path" >&2; return 1; }
  cd "$path" && pwd -P
}

resolve_project_dir_arg() {
  local path=$1
  case "$path" in
    projects/*) printf '%s/%s\n' "$PROJECTS" "${path#projects/}" ;;
    *) printf '%s\n' "$path" ;;
  esac
}
omp_secondmate_extension_matches_trusted_closure() {
  local project=$1 path=$2 trusted dependency dependencies=
  case "$path" in
    .omp/extensions/fm-primary-omp.ts|.omp/extensions/fm-fleet-hooks.ts|.omp/extensions/fm-branch-supervision-omp.ts|.omp/extensions/fm-compact-adviser-omp.ts) ;;
    *) return 1 ;;
  esac
  trusted="$FM_ROOT/$path"
  [ -f "$trusted" ] && [ ! -L "$trusted" ] \
    && [ -f "$project/$path" ] && [ ! -L "$project/$path" ] \
    && cmp -s "$project/$path" "$trusted" || return 1
  case "$path" in
    .omp/extensions/fm-primary-omp.ts)
      dependencies=".omp/extensions/lib/fm-branch-dispatch.ts
.omp/extensions/lib/fm-task-inbox-doorbell.ts"
      ;;
    .omp/extensions/fm-branch-supervision-omp.ts)
      dependencies=".omp/extensions/lib/fm-branch-dispatch.ts
.omp/extensions/lib/fm-branch-model-picker.ts"
      ;;
    .omp/extensions/fm-compact-adviser-omp.ts)
      dependencies=".omp/extensions/lib/compact-adviser/adviser.ts
.omp/extensions/lib/compact-adviser/config.ts
.omp/extensions/lib/compact-adviser/context.ts
.omp/extensions/lib/compact-adviser/disable.ts
.omp/extensions/lib/compact-adviser/env.ts
.omp/extensions/lib/compact-adviser/judge.ts
.omp/extensions/lib/compact-adviser/log.ts
.omp/extensions/lib/compact-adviser/state.ts"
      ;;
  esac
  [ -n "$dependencies" ] || return 0
  while IFS= read -r dependency; do
    trusted="$FM_ROOT/$dependency"
    [ -f "$trusted" ] && [ ! -L "$trusted" ] \
      && [ -f "$project/$dependency" ] && [ ! -L "$project/$dependency" ] \
      && cmp -s "$project/$dependency" "$trusted" || return 1
  done <<< "$dependencies"
}
omp_project_extension_preflight() {
  local project=$1 record metadata stage path relative offenders manifest_state
  local settings_path settings_state scan_source tracked_count index_status head_status seen duplicate
  local omp_root_offender=0 extensions_root_offender=0
  local -a seen_paths
  [ "$HARNESS" = omp ] || return 0
  offenders=
  settings_path=
  scan_source=index
  tracked_count=0
  index_status=
  head_status=
  while IFS= read -r -d '' record; do
    case "$record" in
      __FM_OMP_INDEX_STATUS__=*)
        index_status=${record#*=}
        scan_source='head'
        continue
        ;;
      __FM_OMP_HEAD_STATUS__=*)
        head_status=${record#*=}
        continue
        ;;
    esac
    [ -n "$record" ] || continue
    metadata=${record%%$'\t'*}
    path=${record#*$'\t'}
    if [ "$scan_source" = index ]; then
      stage=${metadata##* }
    else
      stage=0
    fi
    if [ "$stage" != 0 ]; then
      echo "error: git-tracked OMP extension path '$path' is unmerged; refusing the OMP launch" >&2
      return 1
    fi
    case "$path" in
      .omp|.omp/extensions|.omp/settings.json|.omp/extensions/*) ;;
      *) continue ;;
    esac
    duplicate=0
    for seen in "${seen_paths[@]}"; do
      if [ "$path" = "$seen" ]; then
        duplicate=1
        break
      fi
    done
    [ "$duplicate" -eq 0 ] || continue
    seen_paths+=("$path")
    tracked_count=$((tracked_count + 1))
    if { [ "$path" = .omp ] || [ "$path" = .omp/extensions ]; } \
      && { [ -L "$project/$path" ] || [ -d "$project/$path" ]; }; then
      offenders="${offenders}${offenders:+$'\n'}$path"
      if [ "$path" = .omp ]; then
        omp_root_offender=1
      else
        extensions_root_offender=1
      fi
      continue
    fi
    if [ "$path" = .omp/settings.json ]; then
      settings_path=$path
      continue
    fi
    relative=${path#".omp/extensions/"}
    if [[ "$relative" != */* ]] && [ -d "$project/$path" ]; then
      case "$relative" in
        .*) [ -L "$project/$path" ] || continue ;;
      esac
      offenders="${offenders}${offenders:+$'\n'}$path"
      continue
    fi
    case "$relative" in
      .*|*/.*) continue ;;
    esac
    case "$relative" in
      *.ts|*.js)
        [ -f "$project/$path" ] || continue
        case "$relative" in
          */*)
            case "$relative" in
              */*/*) ;;
              */index.ts|*/index.js)
                offenders="${offenders}${offenders:+$'\n'}$path"
                ;;
            esac
            ;;
          *)
            offenders="${offenders}${offenders:+$'\n'}$path"
            ;;
        esac
        ;;
      */package.json)
        case "$relative" in
          */*/*) continue ;;
        esac
        [ -f "$project/$path" ] || continue
        command -v jq >/dev/null 2>&1 || {
          echo "error: jq is required to inspect tracked OMP extension manifests in project '$project'; refusing the OMP launch" >&2
          return 1
        }
        manifest_state=$(jq -er '
          if ((.omp // .pi).extensions? // null) == null then "none"
          elif ((.omp // .pi).extensions | type) != "array" then "invalid"
          elif ((.omp // .pi).extensions | length) > 0 then "declared"
          else "none"
          end
        ' "$project/$path" 2>/dev/null) || {
          echo "error: could not read tracked OMP extension manifest '$path'; refusing the OMP launch" >&2
          return 1
        }
        case "$manifest_state" in
          declared)
            offenders="${offenders}${offenders:+$'\n'}$path"
            ;;
          invalid)
            echo "error: tracked OMP extension manifest '$path' has a non-array extensions field; refusing the OMP launch" >&2
            return 1
            ;;
        esac
        ;;
    esac
  done < <(
    git -C "$project" ls-files --stage -z -- .omp 2>/dev/null
    printf '__FM_OMP_INDEX_STATUS__=%s\0' "$?"
    git -C "$project" ls-tree -rz HEAD -- .omp 2>/dev/null
    printf '__FM_OMP_HEAD_STATUS__=%s\0' "$?"
  )
  if [ "$index_status" != 0 ] || [ "$head_status" != 0 ]; then
    echo "error: could not inspect git-tracked OMP extensions in project '$project'; refusing the OMP launch" >&2
    return 1
  fi
  if [ "$tracked_count" -gt 0 ]; then
    if [ -L "$project/.omp" ] && [ "$omp_root_offender" -eq 0 ]; then
      offenders="${offenders}${offenders:+$'\n'}.omp"
    fi
    if [ -L "$project/.omp/extensions" ] && [ "$extensions_root_offender" -eq 0 ]; then
      offenders="${offenders}${offenders:+$'\n'}.omp/extensions"
    fi
  fi

  if [ -n "$settings_path" ] && [ -f "$project/$settings_path" ]; then
    command -v jq >/dev/null 2>&1 || {
      echo "error: jq is required to inspect tracked OMP project settings in '$project'; refusing the OMP launch" >&2
      return 1
    }
    settings_state=$(jq -er '
      if (.extensions | type) != "array" then "none"
      elif any(.extensions[]; type == "string" and length > 0) then "declared"
      else "none"
      end
    ' "$project/$settings_path" 2>/dev/null) || {
      echo "error: could not read tracked OMP project settings '$settings_path'; refusing the OMP launch" >&2
      return 1
    }
    if [ "$settings_state" = declared ]; then
      offenders="${offenders}${offenders:+$'\n'}$settings_path#extensions"
    fi
  fi

  if [ -n "$offenders" ]; then
    filtered=
    while IFS= read -r path; do
      if [ "$KIND" = secondmate ] \
        && omp_secondmate_extension_matches_trusted_closure "$project" "$path"; then
        continue
      fi
      filtered="${filtered}${filtered:+$'\n'}$path"
    done <<< "$offenders"
    offenders=$filtered
  fi
  [ -n "$offenders" ] || return 0
  if [ "$ALLOW_PROJECT_OMP_EXTENSIONS" -eq 1 ]; then
    echo "warning: launching omp with explicitly approved tracked project extensions:" >&2
    printf '%s\n' "$offenders" | sed 's/^/  /' >&2
    return 0
  fi
  echo "error: refusing omp launch because the project tracks auto-executed OMP extension code:" >&2
  printf '%s\n' "$offenders" | sed 's/^/  /' >&2
  echo "omp runs tracked extensions before the model reasons about the task and firstmate passes --auto-approve. Select another verified harness, or pass --allow-project-omp-extensions only after explicit captain approval." >&2
  return 1
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

prepare_omp_secondmate_session() {
  OMP_SESSION_DIR="$PROJ_ABS/state/omp-sessions"
  OMP_SESSION_POINTER="$PROJ_ABS/state/.omp-session"
  OMP_RESUME_FILE=
  if [ -L "$OMP_SESSION_DIR" ]; then
    echo "error: OMP secondmate session directory must not be a symlink: $OMP_SESSION_DIR" >&2
    return 1
  fi
  mkdir -p "$OMP_SESSION_DIR" || {
    echo "error: cannot create OMP secondmate session directory: $OMP_SESSION_DIR" >&2
    return 1
  }
  chmod 0700 "$OMP_SESSION_DIR" 2>/dev/null || true
  OMP_SESSION_DIR_REAL=$(cd "$OMP_SESSION_DIR" && pwd -P) || {
    echo "error: could not resolve OMP secondmate session directory: $OMP_SESSION_DIR" >&2
    return 1
  }
  if ! path_is_ancestor_of "$PROJ_ABS" "$OMP_SESSION_DIR_REAL"; then
    echo "error: OMP secondmate session directory resolves outside its home: $OMP_SESSION_DIR" >&2
    return 1
  fi
  OMP_SESSION_DIR="$OMP_SESSION_DIR_REAL"
  if [ -L "$OMP_SESSION_POINTER" ]; then
    echo "error: OMP secondmate session pointer must not be a symlink: $OMP_SESSION_POINTER" >&2
    return 1
  fi
  if [ -f "$OMP_SESSION_POINTER" ]; then
    if [ "$(wc -l < "$OMP_SESSION_POINTER" 2>/dev/null | tr -d '[:space:]')" != 1 ]; then
      echo "error: OMP secondmate session pointer is malformed: $OMP_SESSION_POINTER" >&2
      return 1
    fi
    IFS= read -r OMP_RESUME_FILE < "$OMP_SESSION_POINTER" || OMP_RESUME_FILE=
    case "$OMP_RESUME_FILE" in
      "$OMP_SESSION_DIR_REAL"/*.jsonl) ;;
      *)
        echo "error: OMP secondmate session pointer does not name an exact session inside $OMP_SESSION_DIR_REAL" >&2
        return 1
        ;;
    esac
    OMP_RESUME_PARENT=$(cd "$(dirname "$OMP_RESUME_FILE")" 2>/dev/null && pwd -P || true)
    if [ "$OMP_RESUME_PARENT" != "$OMP_SESSION_DIR_REAL" ]; then
      echo "error: OMP secondmate session pointer must name a direct child of $OMP_SESSION_DIR_REAL" >&2
      return 1
    fi
    if [ -L "$OMP_RESUME_FILE" ] || [ ! -f "$OMP_RESUME_FILE" ]; then
      echo "error: OMP secondmate session pointer does not resolve to an ordinary retained session: $OMP_RESUME_FILE" >&2
      return 1
    fi
  elif find "$OMP_SESSION_DIR_REAL" -maxdepth 1 -type f -name '*.jsonl' -print -quit 2>/dev/null | grep -q .; then
    echo "error: OMP secondmate has retained sessions but no exact session pointer; refusing an ambiguous resume" >&2
    return 1
  fi
}

if [ "$KIND" = secondmate ]; then
  WT="$PROJ_ABS"
  # Local-HEAD sync: before launch, fast-forward this secondmate's worktree to the
  # PRIMARY checkout's current default-branch commit, so a freshly spawned or
  # recovery-respawned secondmate always runs the primary's version (AGENTS.md
  # spawn section). Purely local - no fetch: the home is a worktree of this same
  # repo and already holds the commit. ff-only and guarded; a dirty, diverged, or
  # wrong-branch home is left untouched and launches as-is. The agent re-reads
  # AGENTS.md fresh on launch, so no nudge is needed here.
  if sm_primary_head=$(primary_head_commit "$FM_ROOT"); then
    sm_ff_out=$(ff_target "$PROJ_ABS" "secondmate $ID" "$sm_primary_head" yes yes 2>&1 || true)
    case "$sm_ff_out" in
      *': skipped:'*)
        sm_ff_line=$(first_line "$sm_ff_out")
        sm_ff_prefix="secondmate $ID: skipped: "
        sm_ff_reason=${sm_ff_line#"$sm_ff_prefix"}
        echo "warning: secondmate $ID sync skipped before launch: $sm_ff_reason" >&2
        ;;
    esac
  else
    echo "warning: secondmate $ID sync skipped before launch: primary default-branch commit cannot be resolved" >&2
  fi
  mkdir -p "$PROJ_ABS/state" || {
    echo "error: could not create secondmate state directory for $PROJ_ABS" >&2
    exit 1
  }
  if [ "$HARNESS" = omp ]; then
    OMP_PRIMARY_EXTENSION="$PROJ_ABS/.omp/extensions/fm-primary-omp.ts"
    OMP_PRIMARY_MARKER="$PROJ_ABS/state/.omp-primary-extension-loaded"
    if [ -L "$OMP_PRIMARY_EXTENSION" ] || [ ! -f "$OMP_PRIMARY_EXTENSION" ]; then
      echo "error: OMP secondmate home is missing its ordinary tracked primary integration: $OMP_PRIMARY_EXTENSION" >&2
      exit 1
    fi
    prepare_omp_secondmate_session || exit 1
    OMP_HOME_LOCK_PID=$(cat "$PROJ_ABS/state/.lock" 2>/dev/null || true)
    case "$OMP_HOME_LOCK_PID" in
      '') ;;
      *[!0-9]*|0*|1)
        echo "error: OMP secondmate home has a malformed session-lock PID; refusing duplicate launch" >&2
        exit 1
        ;;
      *)
        if kill -0 "$OMP_HOME_LOCK_PID" 2>/dev/null; then
          echo "error: OMP secondmate home already has a live session-lock owner (pid $OMP_HOME_LOCK_PID); refusing duplicate launch" >&2
          exit 1
        fi
        ;;
    esac
    if [ -e "$OMP_PRIMARY_MARKER" ] || [ -L "$OMP_PRIMARY_MARKER" ]; then
      if [ "$OMP_SECONDMATE_RELAUNCH" != 1 ] || [ -L "$OMP_PRIMARY_MARKER" ] || [ ! -f "$OMP_PRIMARY_MARKER" ]; then
        echo "error: OMP secondmate home has an unowned primary-integration marker at $OMP_PRIMARY_MARKER; refusing duplicate launch" >&2
        exit 1
      fi
      OMP_STALE_LOCK_PID=$(cat "$PROJ_ABS/state/.lock" 2>/dev/null || true)
      OMP_EXPECTED_MARKER_VERSION=$(fm_primary_watch_version "$OMP_PRIMARY_EXTENSION" "$PROJ_ABS" 2>/dev/null || true)
      # Legacy two-line markers contain no executable identity and are not safe
      # recovery evidence; preserve the home and require explicit reconciliation.
      if ! fm_omp_primary_marker_read "$OMP_PRIMARY_MARKER" \
         || [ -z "$OMP_EXPECTED_MARKER_VERSION" ] \
         || [ "$FM_OMP_MARKER_VERSION" != "$OMP_EXPECTED_MARKER_VERSION" ] \
         || [ "$FM_OMP_MARKER_BUN" != "$OMP_BUN_CANON" ] \
         || [ "$FM_OMP_MARKER_BIN" != "$OMP_BIN_CANON" ] \
         || [ "$FM_OMP_MARKER_PID" != "$OMP_STALE_LOCK_PID" ]; then
        echo "error: OMP secondmate home has an unowned or malformed primary-integration marker at $OMP_PRIMARY_MARKER; refusing duplicate launch" >&2
        exit 1
      fi
      OMP_STALE_MARKER_PID=$FM_OMP_MARKER_PID
      case "$OMP_STALE_MARKER_PID" in
        ''|*[!0-9]*|0*|1)
          echo "error: OMP secondmate home has an unowned or malformed primary-integration marker at $OMP_PRIMARY_MARKER; refusing duplicate launch" >&2
          exit 1
          ;;
        *)
          if kill -0 "$OMP_STALE_MARKER_PID" 2>/dev/null; then
            echo "error: OMP secondmate home still has a live primary-integration marker owner (pid $OMP_STALE_MARKER_PID); refusing duplicate launch" >&2
            exit 1
          fi
          ;;
      esac
      rm -f "$OMP_PRIMARY_MARKER" || {
        echo "error: could not retire the stale OMP secondmate integration marker: $OMP_PRIMARY_MARKER" >&2
        exit 1
      }
    fi
    if [ "$OMP_SECONDMATE_RELAUNCH" = 1 ] && ! spawn_omp_secondmate_retire_generation_markers; then
      echo "error: could not retire the prior OMP secondmate generation's runtime artifacts; refusing launch" >&2
      exit 1
    fi
  fi
  if [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
    CONFIG_INHERIT_LOCK=$(fm_config_inherit_lock_path "$PROJ_ABS") || {
      echo "error: could not resolve secondmate inheritance lock for $PROJ_ABS" >&2
      exit 1
    }
    if ! fm_lock_acquire_wait "$CONFIG_INHERIT_LOCK"; then
      echo "error: could not acquire secondmate inheritance lock for $PROJ_ABS" >&2
      exit 1
    fi
    CONFIG_INHERIT_LOCK_HELD=1
    # Inheritance propagation: push the primary-authoritative live-safe local inheritance
    # surface into this secondmate home (fm-config-inherit-lib.sh).
    FM_CONFIG_INHERIT_LIVE=1 \
      propagate_secondmate_inheritance "$FM_HOME" "$PROJ_ABS" "$CONFIG" "$DATA" \
      || echo "warning: secondmate $ID inheritance failed for $PROJ_ABS" >&2
  fi
else
  if [ "$RELAUNCH" -eq 1 ]; then
    PROJ_ABS=$(fm_meta_get "$RELAUNCH_META" project)
    WT=$(fm_meta_get "$RELAUNCH_META" worktree)
    [ -n "$PROJ_ABS" ] || { echo "error: relaunch metadata has no recorded project for $ID" >&2; exit 1; }
    [ -n "$WT" ] || { echo "error: relaunch metadata has no recorded worktree for $ID" >&2; exit 1; }
    PROJ_ABS=$(cd "$PROJ_ABS" 2>/dev/null && pwd) || {
      echo "error: relaunch recorded project cannot be resolved: $PROJ_ABS" >&2
      exit 1
    }
    [ -d "$WT" ] || { echo "error: relaunch recorded worktree does not exist: $WT" >&2; exit 1; }
  else
    PROJ_ABS="$(cd "$(resolve_project_dir_arg "$PROJ")" && pwd)"
    WT=""
  fi
  BRIEF="$DATA/$ID/brief.md"
fi
# Capacity dispatch gate (contract and thresholds in the header). It runs
# before the Treehouse project lock so a slow remote reading never holds that
# lock against a sibling spawn, and before any endpoint or local copy exists.
CAPACITY_GATE_LOAD_MARGIN=0.25
CAPACITY_GATE_MEM_MARGIN=20
CAPACITY_GATE_STACK_MARGIN=1
CAPACITY_GATE_REMOTE_LOAD_MAX=1
CAPACITY_GATE_REMOTE_MEM_MIN=10
CAPACITY_GATE_LOCAL_BOUND=10
CAPACITY_GATE=
CAPACITY_READING=
capacity_field() {  # <capacity-line> <key> -> value, or empty when absent
  printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -n 1
}
capacity_summary() {  # <capacity-line> -> "load/core=<X> mem=<N>% stacks=<N>"
  awk -v l="$(capacity_field "$1" load1)" -v c="$(capacity_field "$1" cores)" \
    -v m="$(capacity_field "$1" mem_free_pct)" -v s="$(capacity_field "$1" qa_stacks)" '
    function num(x) { return x ~ /^[0-9]+(\.[0-9]+)?$/ }
    BEGIN {
      lpc = (num(l) && num(c) && c + 0 > 0) ? sprintf("%.2f", l / c) : "unknown"
      printf "load/core=%s mem=%s stacks=%s\n", lpc, (num(m) ? m "%" : "unknown"), (num(s) ? s : "unknown")
    }'
}
capacity_remote_clearly_better() {  # <local-line> <remote-line> -> 0 when the remote clearly has more headroom
  awk -v ll="$(capacity_field "$1" load1)" -v lc="$(capacity_field "$1" cores)" \
    -v lm="$(capacity_field "$1" mem_free_pct)" -v ls="$(capacity_field "$1" qa_stacks)" \
    -v rl="$(capacity_field "$2" load1)" -v rc="$(capacity_field "$2" cores)" \
    -v rm="$(capacity_field "$2" mem_free_pct)" -v rs="$(capacity_field "$2" qa_stacks)" \
    -v lmargin="$CAPACITY_GATE_LOAD_MARGIN" -v mmargin="$CAPACITY_GATE_MEM_MARGIN" \
    -v smargin="$CAPACITY_GATE_STACK_MARGIN" -v rload_max="$CAPACITY_GATE_REMOTE_LOAD_MAX" \
    -v rmem_min="$CAPACITY_GATE_REMOTE_MEM_MIN" '
    function num(x) { return x ~ /^[0-9]+(\.[0-9]+)?$/ }
    # axis(d, margin): d > 0 means the remote is ahead. Returns 1 when clearly
    # ahead, -1 when clearly behind, 0 otherwise.
    function axis(d, margin) { return d >= margin ? 1 : (-d >= margin ? -1 : 0) }
    BEGIN {
      if (!num(rl) || !num(rc) || rc + 0 <= 0 || !num(rm)) exit 1
      rlpc = rl / rc
      if (rlpc >= rload_max || rm + 0 < rmem_min) exit 1
      better = 0
      if (num(ll) && num(lc) && lc + 0 > 0) {
        v = axis(ll / lc - rlpc, lmargin); if (v < 0) exit 1; if (v > 0) better = 1
      }
      if (num(lm)) { v = axis(rm - lm, mmargin); if (v < 0) exit 1; if (v > 0) better = 1 }
      if (num(ls) && num(rs)) { v = axis(ls - rs, smargin); if (v < 0) exit 1; if (v > 0) better = 1 }
      exit !better
    }'
}
capacity_one_line() {  # <text> -> the text with control characters removed
  printf '%s' "$1" | tr -d '\000-\037\177'
}
capacity_gate_unknown() {  # <why>
  CAPACITY_GATE=unknown
  CAPACITY_READING=$(capacity_one_line "$1")
  echo "warning: capacity gate has no usable host comparison for $ID ($CAPACITY_READING); launching on this host and recording the unknown reading" >&2
}
capacity_gate_check() {  # -> 1 when a remote second mate clearly has more headroom and no --stay-local reason was given
  local remotes=0 compared=0 line per_remote bound rc=0 out local_line row id rest better='' unreadable='' summary
  if [ -f "$DATA/secondmates.md" ] && [ ! -L "$DATA/secondmates.md" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in '- '*) ;; *) continue ;; esac
      secondmate_registry_parse_line "$line" || continue
      [ "$SECONDMATE_REGISTRY_REMOTE" -ne 1 ] || remotes=$((remotes + 1))
    done < "$DATA/secondmates.md"
  fi
  if [ "$remotes" -eq 0 ]; then
    capacity_gate_unknown "no remote second mate registered"
    return 0
  fi
  per_remote=${FM_CAPACITY_REMOTE_TIMEOUT:-5}
  case "$per_remote" in ''|*[!0-9]*|0) per_remote=5 ;; esac
  bound=$((remotes * per_remote + CAPACITY_GATE_LOCAL_BOUND))
  out=$(fm_run_timed "$bound" env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA" \
    "$SCRIPT_DIR/fm-capacity.sh" 2>/dev/null </dev/null) || rc=$?
  local_line=$(printf '%s\n' "$out" | sed -n '/^capacity: /{p;q;}')
  if [ -z "$local_line" ]; then
    if fm_timed_out "$rc"; then
      capacity_gate_unknown "capacity reading gave no answer within ${bound}s"
    else
      capacity_gate_unknown "capacity reading failed with exit $rc"
    fi
    return 0
  fi
  summary="local $(capacity_summary "$local_line")"
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=${row#remote }
    id=${id%%:*}
    rest=${row#remote "$id": }
    case "$rest" in
      'capacity: '*)
        compared=$((compared + 1))
        summary="$summary; $id $(capacity_summary "$rest")"
        if capacity_remote_clearly_better "$local_line" "$rest"; then
          better=${better:+$better, }$id
        fi
        ;;
      *) unreadable=${unreadable:+$unreadable; }"$id $rest" ;;
    esac
  done <<CAPEOF
$(printf '%s\n' "$out" | grep '^remote ' || true)
CAPEOF
  if [ "$compared" -eq 0 ]; then
    capacity_gate_unknown "no remote second mate answered: ${unreadable:-no remote rows}"
    return 0
  fi
  [ -z "$unreadable" ] || summary="$summary; unreadable: $unreadable"
  CAPACITY_READING=$(capacity_one_line "$summary")
  if [ -z "$better" ]; then
    CAPACITY_GATE=local
    [ -z "$unreadable" ] || echo "warning: capacity gate could not read every remote second mate for $ID ($(capacity_one_line "$unreadable")); compared the rest and launching on this host" >&2
    return 0
  fi
  if [ "$STAY_LOCAL_SET" -eq 1 ]; then
    CAPACITY_GATE=stay-local
    echo "notice: $better has clearly more headroom than this host ($CAPACITY_READING); launching $ID here because --stay-local: $STAY_LOCAL" >&2
    return 0
  fi
  echo "error: remote second mate $better has clearly more headroom than this host ($CAPACITY_READING); route $ID there, or pass --stay-local \"<reason>\" when it must run here (prod, dev, or GPU access, client files, local apps or stacks, review servers)" >&2
  return 1
}
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] \
   && [ ! -e "$FM_HOME/$SUB_HOME_MARKER" ] && [ ! -L "$FM_HOME/$SUB_HOME_MARKER" ]; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SCRIPT_DIR/fm-timeout-lib.sh"
  capacity_gate_check || exit 1
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ]; then
  SPAWN_TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ_ABS") || {
    echo "error: could not resolve the shared Treehouse project lock for $PROJ_ABS" >&2
    exit 1
  }
  if ! fm_lock_try_acquire "$SPAWN_TREEHOUSE_PROJECT_LOCK"; then
    echo "error: another Treehouse slot allocation or return is in progress for $PROJ_ABS; refusing to race it" >&2
    exit 1
  fi
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=1
fi
[ -f "$BRIEF" ] || { echo "error: no brief at $BRIEF" >&2; exit 1; }

# Orchestration opt-in is explicit task data, never a keyword scan of prose:
# fm-brief.sh --orchestrate records a front-matter marker `orchestration: enabled`
# at the very top of the generated brief, and a ship task launched with
# harness=omp then carries the exact `orchestrate` keyword in its launch message
# while every other combination refuses before any endpoint exists.
# The marker is only honored when it is the literal first three lines of the
# brief, so ordinary task text, acceptance criteria, quoted examples, or code
# blocks that happen to contain the words cannot spoof the opt-in.
ORCHESTRATE_BRIEF=0
if [ "$(head -n 3 "$BRIEF" 2>/dev/null)" = $'---\norchestration: enabled\n---' ]; then
  ORCHESTRATE_BRIEF=1
fi
if [ "$ORCHESTRATE_BRIEF" -eq 1 ]; then
  [ "$KIND" = ship ] || { echo "error: orchestration applies only to ordinary ship tasks; the brief at $BRIEF records it but this spawn is kind=$KIND" >&2; exit 1; }
  if [ "$RAW_LAUNCH" -eq 1 ]; then
    echo "error: orchestration requires the verified OMP launch template; this spawn is a raw launch command for a marked brief at $BRIEF. Pass --harness omp and a project or worktree path, not a raw command" >&2
    exit 1
  fi
  [ "$HARNESS" = omp ] || { echo "error: orchestration requires harness=omp; the brief at $BRIEF records it but this spawn resolved harness=$HARNESS" >&2; exit 1; }
fi

if [ "$HARNESS" = omp ] && [ "$KIND" = secondmate ]; then
  validate_omp_prewalk_for_launch_dir "$PROJ_ABS"
  omp_project_extension_preflight "$PROJ_ABS" || exit 1
fi

delivery_rigor_rank() {  # <mode> -> 3 (most rigor) .. 1 (least); 0 = not a task mode
  case "$1" in
    no-mistakes) echo 3 ;;
    direct-PR) echo 2 ;;
    local-only) echo 1 ;;
    *) echo 0 ;;
  esac
}

# Scaffold fill guard, checked before any endpoint exists.
# Secondmates also validate their effective charter before home preparation.
if grep -F '{TASK}' "$BRIEF" >/dev/null 2>&1; then
  echo "error: $KIND brief still contains {TASK}; replace every scaffold placeholder before spawn" >&2
  exit 1
fi

# Live-ops budget guard, checked before any endpoint exists: a Budget line the
# bin/fm-budget.sh parser refuses (for example one with no stop action) would
# otherwise surface only mid-operation, when the worker's wrapper refuses it.
if ! "$SCRIPT_DIR/fm-budget.sh" parse "$BRIEF" >/dev/null; then
  echo "error: $KIND brief for $ID has an invalid Budget line; fix it before spawn (bin/fm-budget.sh --help)" >&2
  exit 1
fi

# Eval brief contract, checked before any endpoint exists. A "# Eval contract"
# block (from bin/fm-brief.sh --eval) must fill every required field with a
# concrete value. An unflagged brief whose Task section clearly describes a
# benchmark, eval sweep, or golden-set run without that block refuses and names
# the re-scaffold path, so the deviating or judge-less brief cannot launch.
brief_task_section() {  # <brief>
  awk '
    /^# / { in_task = ($0 ~ /^# Task[[:space:]]*$/); if (in_task) next }
    in_task { print }
  ' "$1"
}
brief_eval_contract_value() {  # <brief> <field> -> prints raw value, fails when absent
  awk -v field="$2" '
    /^# / {
      if ($0 ~ /^# Eval contract[[:space:]]*$/) { in_eval = 1; next }
      if (in_eval) { exit }
    }
    in_eval && index($0, field "=") == 1 {
      print substr($0, length(field) + 2)
      found = 1
      exit
    }
    END { if (!found) exit 1 }
  ' "$1"
}
eval_contract_value_is_placeholder() {  # <value>
  local value=$1
  value=$(printf '%s' "$value" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -n "$value" ] || return 0
  case "$value" in
    *'{'*|*'}'*|*'<'*|*'>'*) return 0 ;;
  esac
  case "$value" in
    [Tt][Oo][Dd][Oo]*|[Tt][Bb][Dd]*|[Pp][Ll][Aa][Cc][Ee][Hh][Oo][Ll][Dd][Ee][Rr]*|[Rr][Ee][Pp][Ll][Aa][Cc][Ee]*|[Cc][Hh][Aa][Nn][Gg][Ee][Mm][Ee]*|[Ff][Ii][Ll][Ll][-_[:space:]]*|[Xx][Xx][Xx]*|.) return 0 ;;
  esac
  return 1
}
if [ "$KIND" != secondmate ] && [ "$RELAUNCH" -eq 0 ]; then
  if grep -Eq '^# Eval contract[[:space:]]*$' "$BRIEF"; then
    for eval_field in prod_model prod_effort prod_source judge_model judge_effort; do
      if ! eval_value=$(brief_eval_contract_value "$BRIEF" "$eval_field"); then
        echo "error: $KIND brief $ID has an Eval contract block but is missing the required field '$eval_field='; fill every required field before spawn" >&2
        exit 1
      fi
      if eval_contract_value_is_placeholder "$eval_value"; then
        echo "error: $KIND brief $ID's Eval contract field '$eval_field=' is empty or still a placeholder ('$eval_value'); fill it with a concrete value before spawn" >&2
        exit 1
      fi
    done
  else
    eval_task_text=$(brief_task_section "$BRIEF")
    if printf '%s\n' "$eval_task_text" | grep -Eiq '(^|[^[:alnum:]_])(golden[ -]sets?|eval[ -](sweep|run)s?|evaluation[ -](sweep|run)s?|model[ -](evals?|evaluations?|benchmarks?)|benchmark[ -]sweeps?|(llm|model)[ -]judges?|judge[ -]models?)([^[:alnum:]_]|$)'; then
      echo "error: $KIND brief $ID's Task section describes a benchmark, eval sweep, or golden-set run but the brief has no Eval contract block; re-scaffold it with bin/fm-brief.sh --eval and fill prod_model=, prod_effort=, prod_source=, judge_model=, and judge_effort= before spawn" >&2
      exit 1
    fi
  fi
fi

# Brief/spawn delivery agreement, checked before any endpoint exists.
# fm-brief.sh records a ship brief's mode as a fixed "Delivery contract: mode=<mode>"
# line. A spawn that disagrees would launch a worker whose instructions and whose
# recorded task delivery differ, which is the exact drift this contract prevents.
if [ "$KIND" = ship ]; then
  if grep -Fx '# Acceptance criteria' "$BRIEF" >/dev/null 2>&1; then
    if ! "$FM_ROOT/bin/fm-receipt-check.sh" --parse-criteria "$BRIEF" >/dev/null 2>&1; then
      echo "error: ship brief acceptance criteria are invalid or still contain placeholders" >&2
      exit 1
    fi
  else
    echo "warning: $BRIEF predates acceptance-criterion receipts; launching is allowed, but implementation completion remains evidence-gated until Firstmate installs concrete criteria" >&2
  fi
  PROJ_NAME=$(basename "$PROJ_ABS")
  BRIEF_MODE=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  if [ -z "$BRIEF_MODE" ]; then
    echo "warning: $BRIEF records no delivery contract line (scaffolded before ship briefs recorded one); launching on the explicit --mode $MODE - confirm its definition of done matches" >&2
  elif [ "$BRIEF_MODE" != "$MODE" ]; then
    echo "error: delivery mismatch for $ID: the brief says mode=$BRIEF_MODE but this spawn passed --mode $MODE; correct the flag or re-scaffold the brief so the worker's instructions and the task record agree" >&2
    exit 1
  fi
  # The registry holds the captain's standing posture, so dropping below it is
  # allowed (a current explicit captain instruction wins) but never silent. An
  # unregistered project resolves to the same no-mistakes standing default, which
  # is why the notice names the standing posture rather than the registry line. A
  # conditional policy is excluded: both of its legs are legitimate classifications.
  STANDING_MODE=$("$FM_ROOT/bin/fm-project-mode.sh" --raw "$PROJ_NAME" 2>/dev/null | cut -d' ' -f1) || STANDING_MODE=
  if [ -n "$STANDING_MODE" ] && [ "$STANDING_MODE" != no-mistakes-prod-only ] \
     && [ "$(delivery_rigor_rank "$MODE")" -lt "$(delivery_rigor_rank "$STANDING_MODE")" ]; then
    echo "notice: $ID ships mode=$MODE while the standing posture for $PROJ_NAME is $STANDING_MODE - less rigor than the captain's standing posture; proceed only on a current explicit captain instruction or an intake judgment you can state" >&2
  fi
fi

# Duplicate-brief guard, checked before any endpoint exists (contract in the
# header). It catches stale fill text reused from another task's brief.
brief_fingerprint() {  # <brief> <task-id> <task|criteria> -> normalized one line
  awk -v id="$2" -v want="$3" '
    /^# / {
      sec = ""
      if ($0 ~ /^# Task[[:space:]]*$/) sec = "task"
      else if ($0 ~ /^# Acceptance criteria[[:space:]]*$/) sec = "criteria"
      next
    }
    sec != want { next }
    want == "criteria" && $0 !~ /^- AC[0-9]+:/ { next }
    {
      n = split($0, words, /[[:space:]]+/)
      for (i = 1; i <= n; i++)
        if (words[i] != "" && index(words[i], id) == 0) out = out (out == "" ? "" : " ") words[i]
    }
    END { print out }
  ' "$1"
}
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ]; then
  OWN_TASK_PRINT=$(brief_fingerprint "$BRIEF" "$ID" task)
  OWN_CRITERIA_PRINT=$(brief_fingerprint "$BRIEF" "$ID" criteria)
  DUP_CANDIDATES=$(
    {
      find "$DATA" -mindepth 2 -maxdepth 2 -name brief.md -type f -mtime -7 2>/dev/null
      for dup_meta in "$STATE"/*.meta; do
        [ -f "$dup_meta" ] || continue
        dup_id=$(basename "$dup_meta" .meta)
        [ ! -f "$DATA/$dup_id/brief.md" ] || printf '%s\n' "$DATA/$dup_id/brief.md"
      done
    } | sort -u
  )
  while IFS= read -r dup_brief; do
    [ -n "$dup_brief" ] || continue
    dup_id=$(basename "$(dirname "$dup_brief")")
    [ "$dup_id" != "$ID" ] || continue
    dup_what=
    if [ -n "$OWN_TASK_PRINT" ] && [ "$OWN_TASK_PRINT" = "$(brief_fingerprint "$dup_brief" "$dup_id" task)" ]; then
      dup_what="Task section"
    elif [ -n "$OWN_CRITERIA_PRINT" ] && [ "$OWN_CRITERIA_PRINT" = "$(brief_fingerprint "$dup_brief" "$dup_id" criteria)" ]; then
      dup_what="acceptance criteria"
    fi
    [ -n "$dup_what" ] || continue
    if [ "$dup_id" = "$ALLOW_DUPLICATE_BRIEF" ]; then
      echo "notice: $ID reuses the $dup_what of task $dup_id, allowed by --allow-duplicate-brief $dup_id" >&2
      continue
    fi
    echo "error: $KIND brief for $ID has the same $dup_what as task $dup_id ($dup_brief); refill the brief, or pass --allow-duplicate-brief $dup_id if the reuse is deliberate" >&2
    exit 1
  done <<DUPEOF
$DUP_CANDIDATES
DUPEOF
fi

BRIEF_DIR_REAL=$(cd "$(dirname "$BRIEF")" && pwd -P)
BRIEF_REAL="$BRIEF_DIR_REAL/$(basename "$BRIEF")"

# PROJ_ABS can still carry a symlinked path component (e.g. macOS's /tmp ->
# /private/tmp) when it came from the ship/scout branch's logical `pwd` above.
# Every backend's own current-path read (tmux's pane_current_path, herdr's
# foreground_cwd, zellij/cmux's active pwd probe against the live shell) can
# report the OS-level, physically-resolved cwd, so comparing it against a
# still-symlinked PROJ_ABS can misfire both ways: false-negative (the poll
# below never notices the pane left the project) or false-positive (the
# isolation guard refuses a spawn that never actually tangled). Canonicalize
# once here so every downstream comparison uses the same physical form
# (docs/herdr-backend.md "Known gaps").
PROJ_ABS_REAL=$(cd "$PROJ_ABS" 2>/dev/null && pwd -P) || PROJ_ABS_REAL="$PROJ_ABS"

validate_accepted_local_base() {
  [ "$ACCEPTED_LOCAL_BASE_SET" -eq 1 ] || return 0
  local default local_head resolved
  default=$(default_branch "$PROJ_ABS" 2>/dev/null || true)
  [ -n "$default" ] || {
    echo "error: cannot determine the project's local default branch for --accepted-local-base" >&2
    return 1
  }
  resolved=$(git -C "$PROJ_ABS" rev-parse --verify --quiet "$ACCEPTED_LOCAL_BASE^{commit}" 2>/dev/null || true)
  [ "$resolved" = "$ACCEPTED_LOCAL_BASE" ] || {
    echo "error: --accepted-local-base must name an existing full commit SHA in the project" >&2
    return 1
  }
  local_head=$(git -C "$PROJ_ABS" rev-parse --verify --quiet "refs/heads/$default^{commit}" 2>/dev/null || true)
  [ "$local_head" = "$ACCEPTED_LOCAL_BASE" ] || {
    echo "error: --accepted-local-base must equal the current local default-branch tip" >&2
    return 1
  }
}
validate_accepted_local_base || exit 1

real_path_or_raw() {  # <path>
  local path=$1 real
  if real=$(cd "$path" 2>/dev/null && pwd -P); then
    printf '%s\n' "$real"
  else
    printf '%s\n' "$path"
  fi
}

# Session-provider container-ensure + task creation. tmux stays exactly as P1
# left it (same session-name / new-window sequence, see bin/backends/tmux.sh);
# a herdr spawn goes through the version-gated, workspace-per-HOME,
# tab-per-task sequence in bin/backends/herdr.sh instead (D4/D5 as refined by
# docs/herdr-backend.md's "workspace-per-home" pass, AGENTS.md task
# herdr-sm-spaces-k4). Both branches converge on the same $T ("target") string
# that every downstream operation (send/capture/kill) already treats as opaque
# per-backend routing (fm_backend_resolve_selector).
validate_spawn_worktree() (  # <source> <inspect-target>
  local source=$1 inspect_target=$2 wt_real proj_real wt_top wt_top_real project_common worktree_git_dir primary
  if [ "$RELAUNCH" -eq 1 ]; then
    # Judge the recorded directories, not a repository selected by the caller.
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_INDEX_FILE \
      GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CEILING_DIRECTORIES GIT_NAMESPACE \
      GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_GLOBAL \
      GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT
  fi
  wt_real=
  if ! wt_real=$(cd "$WT" 2>/dev/null && pwd -P); then
    wt_real=
  fi
  proj_real=$PROJ_ABS_REAL
  if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ]; then
    for primary in "$FM_HOME" "$FM_ROOT" "$PROJ_ABS"; do
      if [ -n "$wt_real" ] && [ "$wt_real" = "$(real_path_or_raw "$primary")" ]; then
        echo "error: task $ID's recorded worktree '$WT' is the primary home or checkout ($primary), not an isolated task worktree; refusing to relaunch a worker there" >&2
        exit 1
      fi
    done
  fi
  wt_top=$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null || true)
  wt_top_real=
  if ! wt_top_real=$(cd "$wt_top" 2>/dev/null && pwd -P); then
    wt_top_real=
  fi
  if [ -z "$wt_real" ] || [ -z "$wt_top_real" ] || [ "$wt_real" != "$wt_top_real" ] || [ "$wt_real" = "$proj_real" ]; then
    echo "error: $source did not yield an isolated worktree (resolved '$WT'; worktree root '${wt_top:-none}'; primary '$PROJ_ABS'); refusing to launch to avoid tangling the primary checkout. Inspect target $inspect_target" >&2
    exit 1
  fi
  # A reused Treehouse slot can still carry a retired secondmate's role markers
  # (they are gitignored, so the slot reads clean to porcelain checks). Launching
  # an ordinary task into it would let the worker read as a secondmate home to
  # the shared primary-scope predicate (bin/fm-primary-scope-lib.sh). Secondmate
  # launches are exempt: their seed writes the markers deliberately.
  if [ "$KIND" != secondmate ] && { [ -e "$WT/.fm-secondmate-home" ] || [ -L "$WT/.fm-secondmate-home" ] \
      || [ -e "$WT/.fm-secondmate-parent" ] || [ -L "$WT/.fm-secondmate-parent" ]; }; then
    echo "error: $source resolved a worktree still carrying a secondmate-home marker; refusing to place ordinary task $ID in it" >&2
    echo "error: remove $WT/.fm-secondmate-home and $WT/.fm-secondmate-parent only after the owning secondmate is verifiably retired (bin/fm-teardown.sh), or destroy the slot and retry" >&2
    exit 1
  fi
  if [ "$RELAUNCH" -eq 1 ]; then
    project_common=$(git -C "$PROJ_ABS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 1
    worktree_git_dir=$(git -C "$WT" rev-parse --absolute-git-dir 2>/dev/null) || exit 1
    project_common=$(cd "$project_common" && pwd -P) || exit 1
    worktree_git_dir=$(cd "$worktree_git_dir" && pwd -P) || exit 1
    # Compare against the recorded project's common dir, not the task copy's:
    # a standalone clone is isolated even though its own git/common dirs match.
    if [ "$worktree_git_dir" = "$project_common" ]; then
      echo "error: task $ID's recorded worktree '$WT' is the recorded project's primary checkout, not an isolated task worktree; refusing to relaunch a worker there" >&2
      exit 1
    fi
  fi
)

# The recorded worktree is only reusable for a proven-gone relaunch while this
# task still owns it through a durable Treehouse lease held under this task's
# fm-<id> holder (the get --lease --lease-holder acquisition path used by OMP
# prewalk and raw launches). A recorded worktree that is not even a pool slot
# of the recorded project, whose claim names another task, or whose ownership
# evidence cannot be read refuses: a dead endpoint must never steer a
# replacement into a checkout another task now owns.
relaunch_worktree_lease_proven() {  # -> 0 owned; 1 refused (message printed)
  local pool_state holder
  fm_treehouse_pool_slot "$PROJ_ABS" "$WT" || {
    echo "error: task $ID's recorded worktree '$WT' is not a Treehouse pool slot of recorded project '$PROJ_ABS'; refusing to relaunch into a checkout this task cannot prove it still owns" >&2
    return 1
  }
  fm_treehouse_slot_owner_state "$WT" "$ID"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine) : ;;
    other)
      echo "error: task $ID's pool slot '$WT' is now claimed by task ${FM_TREEHOUSE_SLOT_OWNER_ID:-unknown}; refusing to relaunch into a reassigned slot" >&2
      return 1 ;;
    unsafe)
      echo "error: task $ID's slot-owner claim at '$WT' cannot be read safely; refusing to relaunch" >&2
      return 1 ;;
  esac
  # A durable lease is required even when the slot-owner claim names this task.
  command -v jq >/dev/null 2>&1 || {
    echo "error: jq is required to verify task $ID's durable lease on recorded worktree '$WT'; refusing to relaunch" >&2
    return 1
  }
  pool_state="$(dirname "$(dirname "$(cd "$WT" && pwd -P)")")/treehouse-state.json"
  holder=$(jq -r --arg p "$(cd "$WT" && pwd -P)" \
    '.worktrees[]? | select(.path == $p and .leased == true) | .lease_holder // empty' \
    "$pool_state" 2>/dev/null || true)
  [ "$holder" = "$W" ] && return 0
  echo "error: task $ID's recorded worktree '$WT' has no durable Treehouse lease held by $W; refusing to relaunch into a worktree it cannot prove it still owns" >&2
  return 1
}

# Whether the endpoint's live cwd provably sits in the recorded worktree. Polls
# briefly because a pane can still be settling into its launch directory; an
# empty read or a read that never matches fails closed. Sets
# RELAUNCH_ENDPOINT_SEEN to the last non-empty read for the refusal message.
relaunch_endpoint_in_worktree() {  # <target> <worktree-real>
  local target=$1 wt_real=$2 seen
  RELAUNCH_ENDPOINT_SEEN=
  for _ in $(seq 1 10); do
    seen=$(spawn_current_path "$target" || true)
    if [ -n "$seen" ]; then
      RELAUNCH_ENDPOINT_SEEN=$seen
      [ "$(real_path_or_raw "$seen")" = "$wt_real" ] && return 0
    fi
    sleep 0.5
  done
  return 1
}
refuse_spawn_pool_lease() { # <reason> <inspect-target>
  local reason=$1 inspect_target=$2
  echo "error: refusing pooled worktree lease: $reason; inspect target $inspect_target before retrying" >&2
  return 1
}

validate_spawn_pool_lease() { # <source> <inspect-target>
  local source=$1 inspect_target=$2 default target expected
  if ! fm_pool_worktree_clean "$WT"; then
    local dirty
    dirty=$(fm_pool_first_real_porcelain_line "$WT" 2>/dev/null || printf 'unreadable status')
    refuse_spawn_pool_lease "$source yielded a dirty pool worktree ($dirty; allowed only a lone untracked treehouse.toml)" "$inspect_target"
    return 1
  fi
  if [ -n "$ACCEPTED_LOCAL_BASE" ]; then
    target=$ACCEPTED_LOCAL_BASE
  else
    if ! git -C "$WT" fetch --quiet origin; then
      refuse_spawn_pool_lease "$source could not fetch origin; refusing to launch from a potentially stale pool base" "$inspect_target"
      return 1
    fi
    if ! git -C "$WT" remote set-head origin --auto >/dev/null 2>&1; then
      refuse_spawn_pool_lease "$source could not resolve origin's current default branch" "$inspect_target"
      return 1
    fi
    default=$(default_branch "$WT" 2>/dev/null || true)
    [ -n "$default" ] || {
      refuse_spawn_pool_lease "$source could not resolve the origin default branch" "$inspect_target"
      return 1
    }
    target="origin/$default"
  fi
  expected=$(git -C "$WT" rev-parse --verify --quiet "$target^{commit}" 2>/dev/null || true)
  [ -n "$expected" ] || {
    refuse_spawn_pool_lease "$source has no readable $target base" "$inspect_target"
    return 1
  }
  if ! git -C "$WT" merge-base --is-ancestor HEAD "$target" 2>/dev/null; then
    refuse_spawn_pool_lease "$source HEAD is not an ancestor of $target (not fast-forwardable); refusing to discard local commits" "$inspect_target"
    return 1
  fi
}


freshen_spawn_worktree_base() {  # <worktree>
  local worktree=$1 default target expected actual current
  if [ -n "$ACCEPTED_LOCAL_BASE" ]; then
    target=$ACCEPTED_LOCAL_BASE
  else
    if ! git -C "$worktree" fetch --quiet origin; then
      echo "error: could not fetch origin for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
      return 1
    fi
    if ! git -C "$worktree" remote set-head origin --auto >/dev/null 2>&1; then
      echo "error: could not resolve origin's current default branch for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
      return 1
    fi
    default=$(default_branch "$worktree") || {
      echo "error: could not determine origin's default branch for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
      return 1
    }
    target="origin/$default"
    if ! git -C "$worktree" fetch --quiet origin "+refs/heads/$default:refs/remotes/origin/$default"; then
      echo "error: could not fetch '$target' for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
      return 1
    fi
  fi
  expected=$(git -C "$worktree" rev-parse --verify --quiet "$target^{commit}" 2>/dev/null) || {
    echo "error: '$target' is not a commit for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  }
  if ! fm_pool_worktree_clean "$worktree"; then
    echo "error: pooled worktree '$worktree' is not clean before refreshing its base (or its status is unreadable)" >&2
    return 1
  fi
  current=$(git -C "$worktree" rev-parse --verify --quiet HEAD 2>/dev/null) || {
    echo "error: could not read pooled worktree '$worktree' HEAD before refreshing its base" >&2
    return 1
  }
  if [ "$current" = "$expected" ]; then
    return 0
  fi
  if ! git -C "$worktree" merge-base --is-ancestor HEAD "$target" 2>/dev/null; then
    echo "error: pooled worktree '$worktree' is not fast-forwardable to '$target'; refusing to discard local commits" >&2
    return 1
  fi
  if ! git -C "$worktree" merge --ff-only "$target" >/dev/null; then
    echo "error: could not fast-forward pooled worktree '$worktree' to '$target'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  if ! fm_pool_worktree_clean "$worktree"; then
    echo "error: pooled worktree '$worktree' is not clean after refreshing its base (or its status is unreadable); refusing to launch" >&2
    return 1
  fi
  actual=$(git -C "$worktree" rev-parse --verify --quiet HEAD 2>/dev/null || true)
  if [ "$actual" != "$expected" ]; then
    echo "error: pooled worktree '$worktree' is at '${actual:-unknown}', not current '$target' ('$expected'); refusing to launch" >&2
    return 1
  fi
}

W="fm-$ID"
SPAWN_START_DIR=$PROJ_ABS
if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ]; then
  SPAWN_START_DIR=$WT
fi
if [ "$RAW_LAUNCH" = 1 ] && [ "$RAW_LAUNCH_NEEDS_WORKTREE" = 1 ] && [ "$KIND" != secondmate ]; then
  if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" = ship ]; then
    echo "error: raw relaunch commands that require a worktree are refused; relaunch with a verified harness to reuse the recorded worktree" >&2
    exit 1
  fi
  case "$BACKEND" in
    orca)
      echo "error: raw relative launch paths are unavailable on backend=orca; use an absolute executable path" >&2
      exit 1
      ;;
  esac
  treehouse_lease_args=(--lease --lease-holder "$W")
  [ -z "$ACCEPTED_LOCAL_BASE" ] || treehouse_lease_args+=(--accepted-local-base "$ACCEPTED_LOCAL_BASE")
  WT=$(cd "$PROJ_ABS" && "$SCRIPT_DIR/fm-treehouse-get.sh" "${treehouse_lease_args[@]}") || {
    echo "error: raw launch could not lease an authoritative pooled worktree before endpoint creation" >&2
    exit 1
  }
  RAW_LAUNCH_ABORT_LEASE=1
  validate_spawn_worktree "raw launch treehouse lease" "$W"
  validate_spawn_pool_lease "raw launch treehouse lease" "$W" || exit 1
  freshen_spawn_worktree_base "$WT" || exit 1
  RAW_LAUNCH_PATH_ROOT=$WT
  RAW_LAUNCH_RESOLVE_RELATIVE=1
  raw_launch_omp_classify "$ARG3"
  case "$RAW_LAUNCH_OMP_CLASS:$RAW_LAUNCH_NEEDS_WORKTREE" in
    non-omp:0) ;;
    *)
      echo "error: raw launch command could invoke omp; pass --harness omp for the verified OMP template" >&2
      exit 1
      ;;
  esac
  LAUNCH=$RAW_LAUNCH_NORMALIZED
  HARNESS=$RAW_LAUNCH_HARNESS
  RAW_LAUNCH_WORKTREE_READY=1
  SPAWN_START_DIR=$WT
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
  treehouse_lease_args=(--lease --lease-holder "$W")
  [ -z "$ACCEPTED_LOCAL_BASE" ] || treehouse_lease_args+=(--accepted-local-base "$ACCEPTED_LOCAL_BASE")
  WT=$(cd "$PROJ_ABS" && "$SCRIPT_DIR/fm-treehouse-get.sh" "${treehouse_lease_args[@]}") || {
    echo "error: OMP could not lease an authoritative pooled worktree before endpoint creation" >&2
    exit 1
  }
  PREWALK_WORKTREE_READY=1
  PREWALK_ABORT_PHASE=lease
  validate_spawn_worktree "treehouse lease" "$W"
  validate_spawn_pool_lease "treehouse lease" "$W" || exit 1
  if ! fm_omp_clear_stale_runtime_markers "$WT"; then
    PREWALK_ABORT_PHASE=occupant
    exit 1
  fi
  freshen_spawn_worktree_base "$WT" || exit 1
  validate_omp_prewalk_for_launch_dir "$WT"
  omp_project_extension_preflight "$WT" || exit 1
  OMP_ABORT_INITIAL_HEAD=$(git -C "$WT" rev-parse HEAD 2>/dev/null) || {
    echo "error: OMP spawn could not bind cleanup to the initial worktree HEAD" >&2
    exit 1
  }
  SPAWN_START_DIR=$WT
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] \
  && [ "$HARNESS" != omp ] && [ "$RAW_LAUNCH_WORKTREE_READY" != 1 ] \
  && [ -n "${FM_TREEHOUSE_LOCAL_ROOT:-}" ]; then
  treehouse_lease_args=(--lease --lease-holder "$W")
  [ -z "$ACCEPTED_LOCAL_BASE" ] || treehouse_lease_args+=(--accepted-local-base "$ACCEPTED_LOCAL_BASE")
  WT=$(cd "$PROJ_ABS" && FM_TREEHOUSE_REJECT_SECONDMATE_MARKERS=1 \
    "$SCRIPT_DIR/fm-treehouse-get.sh" "${treehouse_lease_args[@]}") || {
    echo "error: ordinary task could not lease an authoritative pooled worktree before endpoint creation" >&2
    exit 1
  }
  validate_spawn_worktree "treehouse lease" "$W"
  validate_spawn_pool_lease "treehouse lease" "$W" || exit 1
  freshen_spawn_worktree_base "$WT" || exit 1
  TREEHOUSE_WORKTREE_READY=1
  SPAWN_POOL_LEASE_ABORT=1
  SPAWN_START_DIR=$WT
  if fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    if ! fm_treehouse_slot_owner_claim "$WT" "$ID" "$FM_HOME"; then
      echo "error: could not claim Treehouse pool slot $WT for task $ID; refusing to launch a worker whose slot cannot later be proved to be its own" >&2
      exit 1
    fi
    SPAWN_SLOT_CLAIMED=1
  fi
fi
# Proven-gone relaunch endpoints: when the recorded endpoint is authoritatively
# absent, the cwd proof below cannot run - there is no live pane to ask - so it
# is skipped and the endpoint is recreated in the recorded worktree instead.
# Every non-gone outcome keeps the live-endpoint path and its cwd proof. The
# backend verdicts differ in strength: tmux and herdr carry recovery-grade
# agent_state classifiers, while zellij and cmux can only prove structural
# absence (no agent-process attribution), which is still enough to know the
# recorded pane cannot answer a cwd read.
RELAUNCH_ENDPOINT_GONE=0
RELAUNCH_WORKTREE_VALIDATED=0
if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ]; then
  fm_backend_validate_task_endpoint "$RELAUNCH_META" "$ID" >/dev/null 2>&1 || {
    echo "error: task $ID's recorded endpoint identity is invalid or does not match this task; refusing to relaunch" >&2
    exit 1
  }
  RELAUNCH_RECORDED_TARGET=$FM_BACKEND_VALIDATED_TARGET
  case "$BACKEND" in
    tmux|herdr)
      RELAUNCH_AGENT_STATE=$(fm_backend_agent_state "$BACKEND" "$RELAUNCH_RECORDED_TARGET" "$RELAUNCH_META")
      case "$RELAUNCH_AGENT_STATE" in
        dead) ;;
        missing) RELAUNCH_ENDPOINT_GONE=1 ;;
        alive)
          echo "error: task $ID's recorded endpoint $RELAUNCH_RECORDED_TARGET still holds a live agent; refusing a duplicate relaunch" >&2
          exit 1 ;;
        ambiguous)
          echo "error: task $ID's recorded endpoint $RELAUNCH_RECORDED_TARGET holds a process that cannot be attributed; refusing to relaunch" >&2
          exit 1 ;;
        *)
          echo "error: task $ID's recorded endpoint state is '$RELAUNCH_AGENT_STATE' at $RELAUNCH_RECORDED_TARGET; refusing to relaunch without a definitive endpoint verdict" >&2
          exit 1 ;;
      esac
      ;;
    zellij|cmux)
      RELAUNCH_ENDPOINT_ABSENT=$(fm_backend_endpoint_absent "$BACKEND" "$RELAUNCH_RECORDED_TARGET" "$W")
      case "$RELAUNCH_ENDPOINT_ABSENT" in
        absent) RELAUNCH_ENDPOINT_GONE=1 ;;
        present)
          echo "error: backend=$BACKEND relaunch cwd verification would inject a probe into the existing harness; refusing to relaunch a live endpoint" >&2
          exit 1 ;;
        *)
          echo "error: backend=$BACKEND cannot prove whether task $ID's recorded endpoint is gone; refusing to relaunch" >&2
          exit 1 ;;
      esac
      ;;
  esac
  # A proven-gone endpoint licenses the recorded worktree only while the task
  # still owns it.
  if [ "$RELAUNCH_ENDPOINT_GONE" -eq 1 ]; then
    validate_spawn_worktree "relaunch metadata" "$ID"
    RELAUNCH_WORKTREE_VALIDATED=1
    relaunch_worktree_lease_proven || exit 1
  fi
fi
case "$BACKEND" in
  tmux)
    if [ "$RELAUNCH" -eq 1 ]; then
      T=$(fm_meta_get "$STATE/$ID.meta" window)
      [ -n "$T" ] || { echo "error: relaunch has no recorded tmux endpoint for $ID" >&2; exit 1; }
      SES=${T%%:*}
      if [ "$RELAUNCH_ENDPOINT_GONE" -eq 1 ]; then
        # The recorded window is proven absent: ensure its recorded session and
        # recreate the task's window in the recorded worktree. T stays the
        # recorded ses:fm-<id> handle, which the recreated window satisfies by
        # name; WT_TARGET carries the fresh stable window id.
        fm_backend_tmux_session_ensure "$SES" || {
          echo "error: relaunch could not ensure tmux session '$SES' for $ID's proven-missing endpoint" >&2
          exit 1
        }
        WID=$(fm_backend_tmux_create_task "$SES" "$W" "$SPAWN_START_DIR") || exit 1
        WT_TARGET="$WID"
      else
        WT_TARGET="$T"
      fi
    else
      SES=$(fm_backend_tmux_container_ensure)
      T="$SES:$W"
      # #134 robustness (tmux): fm_backend_tmux_create_task captures a stable window
      # id and pins the window name (automatic-rename/allow-rename off) so a captain's
      # non-default tmux config cannot rename the window away from fm-<id> once
      # treehouse cd's into the worktree. WT_TARGET carries that stable id for the
      # rename-critical worktree-detection steps below; the persisted window= handle
      # stays $T (the name form), which is safe now that rename is disabled.
      WID=$(fm_backend_tmux_create_task "$SES" "$W" "$SPAWN_START_DIR") || exit 1
      WT_TARGET="$WID"
    fi
    ;;
  herdr)
    # fm_backend_herdr_workspace_label resolves the target workspace from
    # FM_HOME. For every KIND except secondmate, this process's own FM_HOME is
    # already the right home (the primary spawning its own crewmate/scout, or
    # a secondmate spawning ITS OWN crewmate/scout from its own process's
    # FM_HOME - the latter needs no glue at all). A --secondmate spawn is the
    # one case that does: it is the PRIMARY's own fm-spawn.sh process
    # launching a DIFFERENT home (PROJ_ABS, already validated above as the
    # secondmate's home), so FM_HOME here still names the primary. Shadow it
    # to PROJ_ABS for just these two calls (bash restores it automatically
    # after each prefixed simple-command call) so the secondmate's tab lands
    # in the secondmate's own workspace, not the primary's "firstmate" one.
    #
    # Placement, separately from labeling: a crewmate/scout belongs in the
    # EXACT herdr workspace this launching process is itself running in, which
    # only its own herdr pane identity can name (a same-labeled sibling
    # workspace must never be adopted). A --secondmate launch is the exception -
    # it stands up a DIFFERENT home's own workspace by design - so it asks for
    # the per-home container instead of inheriting this launcher's.
    HERDR_LABEL_HOME=$FM_HOME
    HERDR_LAUNCHER_RELATIONSHIP=launcher-home
    if [ "$KIND" = secondmate ]; then
      HERDR_LABEL_HOME=$PROJ_ABS
      HERDR_LAUNCHER_RELATIONSHIP=other-home
    fi
    HERDR_PRESENTATION_JOURNAL=$(fm_backend_herdr_projection_journal_path "$STATE" "$ID")
    HERDR_PROJECTED=0
    if [ "$RELAUNCH" -eq 1 ]; then
      HERDR_SES=$(fm_meta_get "$STATE/$ID.meta" herdr_session)
      if [ "$RELAUNCH_ENDPOINT_GONE" -eq 1 ]; then
        # The recorded pane is proven gone: recreate the task's tab in the
        # recorded session through the ordinary flat path instead of reusing
        # the dead pane id. Pinning HERDR_SESSION makes container_ensure ensure
        # the recorded session; create_task returns fresh workspace/tab/pane
        # ids that replace the recorded ones in metadata below. The recorded
        # pane/tab/workspace ids must NOT be installed into the HERDR_PANE_ID
        # family here: fm_backend_herdr_launcher_identity reads HERDR_PANE_ID
        # as this process's own injected launcher ancestry, and a dead
        # recorded pane is never a valid launcher, so the recovery runs with
        # no launcher ancestry exactly like a spawn with no herdr parent.
        # A task that was presentation-projected still refuses at its journal
        # check below.
        # shellcheck disable=SC2034 # fm_backend_herdr_session reads this as the session pin inside container_ensure.
        HERDR_SESSION=$HERDR_SES
        HERDR_WORKSPACE_ID=""
        HERDR_TAB_ID=""
        HERDR_PANE_ID=""
      else
        HERDR_WORKSPACE_ID=$(fm_meta_get "$STATE/$ID.meta" herdr_workspace_id)
        HERDR_TAB_ID=$(fm_meta_get "$STATE/$ID.meta" herdr_tab_id)
        HERDR_PANE_ID=$(fm_meta_get "$STATE/$ID.meta" herdr_pane_id)
        HERDR_PROJECTED=1
      fi
    fi
    if [ "$KIND" != secondmate ] && fm_backend_herdr_presentation_enabled "$CONFIG"; then
      if [ "$RELAUNCH" -eq 0 ]; then
        HERDR_SES=$(fm_backend_herdr_session)
      else
        [ -n "$HERDR_SES" ] || {
          echo "error: relaunch metadata has no recorded Herdr session binding; refusing to recover through presentation mode" >&2
          exit 1
        }
      fi
      HERDR_PARENT_LABEL=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_workspace_label)
      if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
        if [ "$RELAUNCH" -eq 1 ]; then
          echo "error: herdr presentation relaunch cannot safely reuse a journaled endpoint without replacing it; refusing to create a new pane" >&2
          exit 1
        fi
        fm_backend_herdr_server_ensure "$HERDR_SES" || {
          echo "error: herdr presentation recovery could not ensure its exact named session" >&2
          exit 1
        }
        spawn_herdr_presentation_order_lock_acquire "$HERDR_SES" || {
          echo "error: herdr presentation recovery could not acquire its session lock; refusing a concurrent resume" >&2
          exit 1
        }
        if [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; then
          herdr_projection_existing_meta_allows_flat "$STATE/$ID.meta" || exit 1
        fi
        fm_backend_herdr_projection_recovery_allows_flat \
          "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" || exit 1
        if [ "${HERDR_RECOVERY_BACKEND:-}" = herdr ]; then
          set +e
          FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_projection_reclaim_task \
            "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_LABEL_HOME" \
            "$HERDR_RECOVERY_WORKSPACE_ID" "$HERDR_RECOVERY_TAB_ID" "$HERDR_RECOVERY_PANE_ID" \
            "$HERDR_PARENT_LABEL" "$W" "$SPAWN_START_DIR"
          HERDR_RECLAIM_STATUS=$?
          set -e
          case "$HERDR_RECLAIM_STATUS" in
            0)
              HERDR_PROJECTED=1
              HERDR_WORKSPACE_ID=$HERDR_RECOVERY_WORKSPACE_ID
              HERDR_SEEDED_DEFAULT_TAB_ID=""
              HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
              HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
              HERDR_PROJECTION_ABORT_CLEANUP=1
              HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
              HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
              HERDR_PROJECTION_ABORT_SEEDED_PANE=""
              ;;
            2)
              if [ "${FM_BACKEND_HERDR_PROJECTION_RECLAIM_AMBIGUOUS:-0}" = 1 ] \
                 && [ "$PREWALK_ABORT_PHASE" = lease ]; then
                PREWALK_ABORT_PHASE=ambiguous
                exit 1
              fi
              spawn_herdr_presentation_order_lock_release
              ;;
            *)
              if [ "${FM_BACKEND_HERDR_PROJECTION_RECLAIM_AMBIGUOUS:-0}" = 1 ]; then
                [ "$PREWALK_ABORT_PHASE" != lease ] || PREWALK_ABORT_PHASE=ambiguous
              fi
              exit 1
              ;;
          esac
        else
          spawn_herdr_presentation_order_lock_release
        fi
      elif [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
        # Session lock path resolution and exact parent binding both need a
        # live named-session socket before journal publication.
        if ! fm_backend_herdr_server_ensure "$HERDR_SES"; then
          echo "warning: herdr presentation could not ensure its session server; using the ordinary flat layout without projection" >&2
        elif spawn_herdr_presentation_order_lock_acquire "$HERDR_SES"; then
          # The projected child is placed and bound UNDER this launcher's exact
          # parent workspace. Its own herdr pane identity names that workspace
          # directly; the label lookup is only the fallback for a launcher with
          # no herdr ancestry at all. A claimed-but-broken identity refuses here
          # rather than projecting under a guessed parent.
          set +e
          fm_backend_herdr_launcher_identity "$HERDR_SES"
          HERDR_LAUNCHER_STATUS=$?
          set -e
          case "$HERDR_LAUNCHER_STATUS" in
            0) HERDR_PARENT_WORKSPACE_ID=$FM_BACKEND_HERDR_LAUNCHER_WORKSPACE_ID ;;
            2) HERDR_PARENT_WORKSPACE_ID=$(fm_backend_herdr_projection_parent_workspace_exact \
                 "$HERDR_SES" "$HERDR_PARENT_LABEL" 2>/dev/null || true) ;;
            *) spawn_herdr_presentation_order_lock_release; exit 1 ;;
          esac
          if [ -z "$HERDR_PARENT_WORKSPACE_ID" ]; then
            echo "warning: herdr presentation parent is absent or ambiguous; using the ordinary flat layout without projection" >&2
            spawn_herdr_presentation_order_lock_release
          else
            HERDR_PROJECTION_ID=$(fm_backend_herdr_projection_journal_create "$STATE" "$ID") || exit 1
            HERDR_PROJECTION_LABEL=$(fm_backend_herdr_projection_workspace_label "$ID" "$HERDR_PROJECTION_ID")
            if ! FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_projection_create_task \
              "$SPAWN_START_DIR" "$HERDR_PROJECTION_LABEL" "$W"; then
              if [ "${FM_BACKEND_HERDR_PROJECTION_MUTATION_STARTED:-0}" = 1 ]; then
                [ "$PREWALK_ABORT_PHASE" != lease ] || PREWALK_ABORT_PHASE=ambiguous
              fi
              if [ "${FM_BACKEND_HERDR_PROJECTION_CLEANUP_SAFE:-0}" = 1 ]; then
                HERDR_PROJECTION_ABORT_CLEANUP=1
                HERDR_PROJECTION_ABORT_SESSION=$FM_BACKEND_HERDR_PROJECTION_SESSION
                HERDR_PROJECTION_ABORT_TASK_PANE=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
                HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
              fi
              exit 1
            fi
            HERDR_PROJECTED=1
            HERDR_SES=$FM_BACKEND_HERDR_PROJECTION_SESSION
            HERDR_WORKSPACE_ID=$FM_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
            HERDR_SEEDED_DEFAULT_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_SEEDED_TAB_ID
            HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
            HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
            HERDR_PROJECTION_ABORT_CLEANUP=1
            HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
            HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
            HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
            fm_backend_herdr_projection_order_best_effort \
              "$HERDR_SES" "$HERDR_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PARENT_WORKSPACE_ID"
            HERDR_HOME_ID=$(fm_backend_herdr_projection_home_identity "$HERDR_LABEL_HOME" 2>/dev/null || true)
            if [ -n "$HERDR_HOME_ID" ] \
               && fm_backend_herdr_projection_live_binding_matches \
                 "$HERDR_SES" "$HERDR_PROJECTION_ID" "$HERDR_WORKSPACE_ID" \
                 "$HERDR_TAB_ID" "$HERDR_PANE_ID" "$HERDR_PARENT_WORKSPACE_ID" \
                 "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W" \
               && fm_backend_herdr_projection_journal_bind \
                 "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_HOME_ID" "$HERDR_SES" \
                 "$HERDR_WORKSPACE_ID" "$HERDR_TAB_ID" "$HERDR_PANE_ID" \
                 "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W"; then
              :
            else
              echo "warning: herdr presentation could not publish an exact restart binding; this task will use flat fallback after a restart" >&2
            fi
          fi
        else
          echo "warning: herdr presentation focus lock unavailable; using the ordinary flat layout without projection" >&2
        fi
      fi
    fi
    if [ "$HERDR_PROJECTED" -ne 1 ]; then
      HERDR_CONTAINER_RAW=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_container_ensure "$PROJ_ABS" "$HERDR_LAUNCHER_RELATIONSHIP") || exit 1
      # fm_backend_herdr_container_ensure echoes "<session>:<workspace_id>\t<seeded_default_tab_id>"
      # (the second field empty when this call ADOPTED a pre-existing workspace
      # rather than creating a fresh one). Split on the guaranteed single tab
      # character; the seeded tab id is threaded through to create_task
      # untouched, which is the only function permitted to prune it (never
      # re-derived from labels - see docs/herdr-backend.md "Default-tab prune").
      CONTAINER=${HERDR_CONTAINER_RAW%%$'\t'*}
      HERDR_SEEDED_DEFAULT_TAB_ID=${HERDR_CONTAINER_RAW#*$'\t'}
      HERDR_SES=${CONTAINER%%:*}
      HERDR_WORKSPACE_ID=${CONTAINER#*:}
      HERDR_PARTIAL_CREATE_POLICY=preserve
      [ "$PREWALK_ABORT_PHASE" != lease ] || HERDR_PARTIAL_CREATE_POLICY=prewalk-transactional
      set +e
      HERDR_TASK_IDS=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_create_task \
        "$CONTAINER" "$W" "$SPAWN_START_DIR" "$HERDR_SEEDED_DEFAULT_TAB_ID" "$HERDR_PARTIAL_CREATE_POLICY")
      HERDR_TASK_CREATE_STATUS=$?
      set -e
      if [ "$HERDR_TASK_CREATE_STATUS" -ne 0 ]; then
        if [ "$HERDR_TASK_CREATE_STATUS" -eq 2 ] && [ "$PREWALK_ABORT_PHASE" = lease ]; then
          PREWALK_ABORT_PHASE=ambiguous
        fi
        exit 1
      fi
      read -r HERDR_TAB_ID HERDR_PANE_ID <<EOF
$HERDR_TASK_IDS
EOF
    fi
    if [ -z "$HERDR_TAB_ID" ] || [ -z "$HERDR_PANE_ID" ]; then
      echo "error: herdr did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$HERDR_SES:$HERDR_PANE_ID"
    ;;
  zellij)
    if [ "$RELAUNCH" -eq 1 ]; then
      ZELLIJ_SES=$(fm_meta_get "$RELAUNCH_META" zellij_session)
      ZELLIJ_TAB_ID=$(fm_meta_get "$RELAUNCH_META" zellij_tab_id)
      ZELLIJ_PANE_ID=$(fm_meta_get "$RELAUNCH_META" zellij_pane_id)
      [ -n "$ZELLIJ_SES" ] && [ -n "$ZELLIJ_PANE_ID" ] || {
        echo "error: relaunch metadata has no recorded zellij endpoint for $ID" >&2
        exit 1
      }
      if [ "$RELAUNCH_ENDPOINT_GONE" -eq 1 ]; then
        # The recorded pane is proven absent: ensure its recorded session and
        # recreate the task's tab in the recorded worktree. The relaunched
        # pane is born in the worktree, so no cwd proof can or needs to run.
        fm_backend_zellij_server_ensure "$ZELLIJ_SES" || {
          echo "error: relaunch could not ensure zellij session '$ZELLIJ_SES' for $ID's proven-absent endpoint" >&2
          exit 1
        }
        ZELLIJ_TASK_IDS=$(fm_backend_zellij_create_task "$ZELLIJ_SES" "$W" "$SPAWN_START_DIR") || exit 1
        read -r ZELLIJ_TAB_ID ZELLIJ_PANE_ID <<EOF
$ZELLIJ_TASK_IDS
EOF
      fi
    else
      ZELLIJ_SES=$(fm_backend_zellij_container_ensure) || exit 1
      ZELLIJ_TASK_IDS=$(fm_backend_zellij_create_task "$ZELLIJ_SES" "$W" "$PROJ_ABS") || exit 1
      read -r ZELLIJ_TAB_ID ZELLIJ_PANE_ID <<EOF
$ZELLIJ_TASK_IDS
EOF
    fi
    if [ -z "$ZELLIJ_TAB_ID" ] || [ -z "$ZELLIJ_PANE_ID" ]; then
      echo "error: zellij did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$ZELLIJ_SES:$ZELLIJ_PANE_ID"
    ;;
  cmux)
    if [ "$RELAUNCH" -eq 1 ]; then
      CMUX_WORKSPACE_ID=$(fm_meta_get "$RELAUNCH_META" cmux_workspace_id)
      CMUX_SURFACE_ID=$(fm_meta_get "$RELAUNCH_META" cmux_surface_id)
      [ -n "$CMUX_WORKSPACE_ID" ] && [ -n "$CMUX_SURFACE_ID" ] || {
        echo "error: relaunch metadata has no recorded cmux endpoint for $ID" >&2
        exit 1
      }
      if [ "$RELAUNCH_ENDPOINT_GONE" -eq 1 ]; then
        # The recorded workspace/surface is proven absent: recreate the task's
        # workspace in the recorded worktree. Fresh ids replace the recorded
        # ones in metadata below; the new surface is born in the worktree.
        fm_backend_cmux_container_ensure || exit 1
        CMUX_TASK_IDS=$(fm_backend_cmux_create_task "$W" "$SPAWN_START_DIR") || exit 1
        read -r CMUX_WORKSPACE_ID CMUX_SURFACE_ID <<EOF
$CMUX_TASK_IDS
EOF
      fi
    else
      fm_backend_cmux_container_ensure || exit 1
      CMUX_TASK_IDS=$(fm_backend_cmux_create_task "$W" "$PROJ_ABS") || exit 1
      read -r CMUX_WORKSPACE_ID CMUX_SURFACE_ID <<EOF
$CMUX_TASK_IDS
EOF
    fi
    if [ -z "$CMUX_WORKSPACE_ID" ] || [ -z "$CMUX_SURFACE_ID" ]; then
      echo "error: cmux did not return a workspace/surface id for $W" >&2
      exit 1
    fi
    T="$CMUX_WORKSPACE_ID:$CMUX_SURFACE_ID"
    ;;
  orca)
    if [ "$RELAUNCH" -eq 1 ]; then
      ORCA_WORKTREE_ID=$(fm_meta_get "$RELAUNCH_META" orca_worktree_id)
      ORCA_TERMINAL=$(fm_meta_get "$RELAUNCH_META" terminal)
      [ -n "$ORCA_WORKTREE_ID" ] && [ -n "$ORCA_TERMINAL" ] || {
        echo "error: relaunch metadata has no recorded orca endpoint for $ID" >&2
        exit 1
      }
      validate_spawn_worktree "orca relaunch" "$W"
      T="$ORCA_TERMINAL"
    else
    set +e
    ORCA_WT_RAW=$(fm_backend_orca_worktree_create "$PROJ_ABS" "$W")
    ORCA_WT_STATUS=$?
    set -e
    if [ "$ORCA_WT_STATUS" -ne 0 ]; then
      if [ "$ORCA_WT_STATUS" -eq 2 ] && [ -n "$ORCA_WT_RAW" ]; then
        if parse_orca_worktree_result "$ORCA_WT_RAW" && [ -n "$ORCA_WORKTREE_ID" ]; then
          ORCA_ABORT_CLEANUP=1
        fi
      fi
      exit 1
    fi
    parse_orca_worktree_result "$ORCA_WT_RAW" || true
    ORCA_ABORT_CLEANUP=1
    if [ -z "$ORCA_WORKTREE_ID" ] || [ -z "$WT" ]; then
      echo "error: orca did not return a worktree id/path for $W" >&2
      exit 1
    fi
    validate_spawn_worktree "orca worktree create" "$W"
    if [ -z "$ORCA_TERMINAL" ]; then
      ORCA_TERMINAL=$(fm_backend_orca_terminal_create "$ORCA_WORKTREE_ID" "$W") || exit 1
    fi
    T="$ORCA_TERMINAL"
    fi
    ;;
esac
[ "$PREWALK_ABORT_PHASE" != lease ] || PREWALK_ABORT_PHASE=endpoint
RAW_LAUNCH_ABORT_LEASE=0
SPAWN_TYPED_TREEHOUSE=0
if [ "$KIND" = secondmate ]; then
  FM_INHERITABLE_CONFIG=trace-context \
    propagate_inheritable_config "$CONFIG" "$PROJ_ABS/config" \
    || echo "warning: secondmate $ID trace-context inheritance failed for $PROJ_ABS" >&2
fi
# #134 robustness: only tmux needs a worktree-detection target distinct from $T -
# its rename-safe stable window id, set as WT_TARGET=$WID in the tmux branch above.
# Every other backend addresses its pane/surface by the id already in $T, so default
# WT_TARGET to $T for them (and for any future backend) - the shared treehouse-get +
# worktree-detection steps below must never reference an unbound WT_TARGET under set -u.
: "${WT_TARGET:=$T}"
# Per-task temp root: /tmp/fm-<id>/ with Go's build temp nested at gotmp/. Go won't
# create GOTMPDIR, so mkdir before it is used; fm-teardown removes the whole root.
# Nested (not a bare /tmp/fm-<id>/gotmp) so other per-task temp can live alongside
# later, and teardown cleans one deterministic path. GOTMPDIR (not TMPDIR) is the
# targeted knob: TMPDIR is too broad (affects every program's temp, not just Go's).
# Created here - before the first pane-typed byte - so the prove-execution
# probe's marker dir already exists when the pane is proven.
TASK_TMP="/tmp/fm-$ID"
if [ -L "$TASK_TMP" ]; then
  echo "error: task temp root must not be a symlink: $TASK_TMP" >&2
  exit 1
fi
if [ ! -e "$TASK_TMP" ]; then
  mkdir -m 700 -- "$TASK_TMP" || {
    echo "error: could not create task temp root: $TASK_TMP" >&2
    exit 1
  }
fi
fm_pane_launch_trusted_dir "$TASK_TMP" || {
  echo "error: task temp root must be owned by the current user and not group/other-writable: $TASK_TMP" >&2
  exit 1
}
task_tmp_dirs=("$TASK_TMP/gotmp")
if [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
  task_tmp_dirs+=("$TASK_TMP/omp-sessions")
fi
for task_tmp_dir in "${task_tmp_dirs[@]}"; do
  if [ -L "$task_tmp_dir" ] || { [ -e "$task_tmp_dir" ] && [ ! -d "$task_tmp_dir" ]; }; then
    echo "error: task temp path must be a non-symlink directory: $task_tmp_dir" >&2
    exit 1
  fi
done
mkdir -p "$TASK_TMP/gotmp"
TASK_TMP=$(cd "$TASK_TMP" && pwd -P) || {
  echo "error: could not resolve task temp root: $TASK_TMP" >&2
  exit 1
}
if [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
  OMP_SESSION_DIR="$TASK_TMP/omp-sessions"
  mkdir -p "$OMP_SESSION_DIR"
fi
spawn_send_text_line() {  # <target> <text>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_text_line "$1" "$2" ;;
    herdr) fm_backend_herdr_send_text_line "$1" "$2" ;;
    zellij) fm_backend_zellij_send_text_line "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_text_line "$1" "$2" ;;
    cmux) fm_backend_cmux_send_text_line "$1" "$2" "$W" ;;
  esac
}
# Prove the pane executes shell commands before the first pane-typed byte.
# Defined beside the other spawn_send_* primitives because the early probe
# below runs long before the launch-staging block at the end of this script.
spawn_probe_launch_execution() {  # <target> <label>
  local target=$1 label=$2 tail
  if ! fm_pane_launch_prove_execution "$BACKEND" "$target" "$TASK_TMP" spawn_send_text_line "$label"; then
    tail=$(fm_pane_launch_tail "$BACKEND" "$target" 15 "$label")
    # The state dir may not exist yet this early (it is created with the
    # turn-end markers below), so the status append must not fail the
    # refusal when the dir is absent; the stderr diagnostic always lands.
    if [ -d "$STATE" ]; then
      printf 'failed: launch pane %s is not executing shell commands; refusing to type the %s launch into an unknown prompt; pane tail:\n%s\n' "$target" "$HARNESS" "$tail" >> "$STATE/$ID.status"
    fi
    echo "error: launch pane $target is not executing shell commands; refusing to type the $HARNESS launch into an unknown prompt; pane tail: $tail" >&2
    exit 1
  fi
}

spawn_current_path() {  # <target>
  case "$BACKEND" in
    tmux) fm_backend_tmux_current_path "$1" ;;
    herdr) fm_backend_herdr_current_path "$1" ;;
    zellij) fm_backend_zellij_current_path "$1" "$W" ;;
    cmux) fm_backend_cmux_current_path "$1" "$W" ;;
  esac
}
if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ]; then
  if [ "$RELAUNCH_WORKTREE_VALIDATED" -ne 1 ]; then
    validate_spawn_worktree "relaunch metadata" "$ID"
  fi
  if [ "$BACKEND" = orca ]; then
    echo "error: backend=orca cannot prove the relaunch endpoint cwd; refusing to launch outside the recorded worktree" >&2
    exit 1
  fi
  # A proven-gone endpoint was recreated in the recorded worktree by its arm
  # above; its first typed byte is the launch below, guarded by the same
  # prove step as a fresh pane. A live endpoint keeps its ownership and idle
  # refusals first: probing a harness-owned pane would inject input into the
  # running agent, so those refusals stay before any probe.
  if [ "$RELAUNCH_ENDPOINT_GONE" -ne 1 ]; then
    case "$BACKEND" in
      tmux)
        fm_backend_tmux_idle_foreground_shell_pid "$T" >/dev/null || {
          echo "error: relaunch tmux endpoint is not proven idle; refusing to inject relaunch input into an active harness" >&2
          exit 1
        }
        ;;
      zellij|cmux)
        echo "error: backend=$BACKEND relaunch cwd verification would inject a probe into the existing harness; refusing to relaunch an unverified endpoint" >&2
        exit 1
        ;;
    esac
    # The accepted endpoint is a bare shell (a live harness was refused
    # above), but a bare shell can still sit behind an unread rc prompt
    # that passes the process-shape idle proof while swallowing input.
    # Prove execution before the first typed byte (the herdr cd below,
    # or GOTMPDIR export and launch). Active-harness refusals stay first,
    # and the probe itself never fires into a non-idle pane: herdr checks
    # idle shape first (tmux already did above), so a busy foreground is
    # refused without typing anything into it.
    case "$BACKEND" in
      tmux) spawn_probe_launch_execution "$T" "$W" ;;
      herdr)
        spawn_probe_launch_execution "$T" "$W"
        ;;
    esac
    relaunch_worktree_real=$(real_path_or_raw "$WT")
    if ! relaunch_endpoint_in_worktree "$T" "$relaunch_worktree_real"; then
      # A live endpoint that drifted out of the recorded worktree refuses, so a
      # replacement agent never starts outside the copy holding its work. Herdr
      # is the one exception: its shell can be told to come back once, and only
      # a shell that demonstrably lands in the worktree licenses the relaunch.
      if [ "$BACKEND" != herdr ]; then
        echo "error: task $ID's endpoint is in '${RELAUNCH_ENDPOINT_SEEN:-unknown}', not its recorded worktree '$WT'; refusing to relaunch an agent outside the copy holding its work" >&2
        exit 1
      fi
      relaunch_cd=$(shell_quote "$WT")
      spawn_send_text_line "$T" "cd -- $relaunch_cd" || {
        echo "error: task $ID's endpoint could not be told to return to its recorded worktree '$WT'; refusing to relaunch" >&2
        exit 1
      }
      relaunch_endpoint_in_worktree "$T" "$relaunch_worktree_real" || {
        echo "error: task $ID's endpoint did not return to its recorded worktree '$WT' (still '${RELAUNCH_ENDPOINT_SEEN:-unknown}'); refusing to relaunch" >&2
        exit 1
      }
    fi
  fi
fi
if [ "$RELAUNCH_SWITCH_COORD" -eq 1 ]; then
  switch_dir="$STATE/$ID.omp-doorbell-ready.requests"
  if [ -d "$switch_dir" ] && [ ! -L "$switch_dir" ]; then
    for request_artifact in "$switch_dir"/model-switch.*.ack.json; do
      [ -f "$request_artifact" ] || continue
      receipt_gen=$(jq -r '.spawnGen // empty' "$request_artifact" 2>/dev/null) || receipt_gen=
      if [ -n "$receipt_gen" ] && [ "$receipt_gen" != "$RELAUNCH_PRIOR_GEN" ]; then
        printf 'meta-stale %s artifact=%s reason=worker-generation-changed\n' "$ID" "${request_artifact##*/}" >&2
        continue
      fi
      echo "error: relaunch has an unfolded model-switch receipt ($request_artifact); run fm-control.sh $ID switch-model --status" >&2
      exit 1
    done
    for request_artifact in "$switch_dir"/model-switch.*.processing "$switch_dir"/model-switch.*.request.json; do
      [ -f "$request_artifact" ] || continue
      printf 'pending-unknown %s artifact=%s reason=worker-replacement\n' "$ID" "${request_artifact##*/}" >&2
    done
  fi
fi
spawn_send_literal() {  # <target> <text>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_literal "$1" "$2" ;;
    herdr) fm_backend_herdr_send_literal "$1" "$2" ;;
    zellij) fm_backend_zellij_send_literal "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_literal "$1" "$2" ;;
    cmux) fm_backend_cmux_send_literal "$1" "$2" "$W" ;;
  esac
}
spawn_send_key() {  # <target> <key>
  case "$BACKEND" in
    tmux) fm_backend_tmux_send_key "$1" "$2" ;;
    herdr) fm_backend_herdr_send_key "$1" "$2" ;;
    zellij) fm_backend_zellij_send_key "$1" "$2" "$W" ;;
    orca) fm_backend_orca_send_key "$1" "$2" ;;
    cmux) fm_backend_cmux_send_key "$1" "$2" "$W" ;;
  esac
}

kimi_capture() {
  fm_backend_capture "$BACKEND" "$T" 120 "$W" 2>/dev/null || true
}

kimi_capture_has_empty_composer() {  # <plain-pane-capture>
  printf '%s\n' "$1" \
    | grep -Eq '^[[:space:]]*(│|┃|\|)[[:space:]]*>[[:space:]]*(│|┃|\|)[[:space:]]*$'
}

kimi_wait_for_ready() {
  local pane i=0 max=${FM_KIMI_READY_POLLS:-60} interval=${FM_KIMI_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(kimi_capture)
    if printf '%s\n' "$pane" | grep -Fq 'Welcome to Kimi Code!' \
       || kimi_capture_has_empty_composer "$pane"; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

kimi_delivery_is_confirmed() {  # <plain-pane-capture>
  local pane=$1
  kimi_capture_has_empty_composer "$pane" || return 1
  if { printf '%s\n' "$pane" | grep -Fq '✨' \
       && printf '%s\n' "$pane" | grep -Fq 'Read the brief at'; } \
     || printf '%s\n' "$pane" \
       | grep -qiE 'context:[[:space:]]*(0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*([.][0-9]+)?)[[:space:]]*%'; then
    return 0
  fi
  return 1
}

kimi_wait_for_delivery() {
  local pane i=0 max=${FM_KIMI_DELIVERY_POLLS:-40} interval=${FM_KIMI_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(kimi_capture)
    kimi_delivery_is_confirmed "$pane" && return 0
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

kimi_spawn_fail() {  # <detail>
  printf 'failed: %s\n' "$1" >> "$STATE/$ID.status"
  echo "error: $1; inspect window $T" >&2
}

# agy carries its brief on the launch command, so the gate only needs proof
# that agy itself opened the first turn: a record written by the agy-title
# bridge (bin/fm-agy-state.sh), or its first-turn latch for a fast turn.
# Neither the seeded fm-spawn record nor a pre-turn unknown proves a start.
# A trust dialog that renders anyway or a missing sign-in leaves no such
# record and fails the spawn by name. The brief may already be running
# unsupervised by then, so the failure stops the endpoint rather than leave
# an autonomous agent outside task control.
agy_wait_for_lifecycle() {
  local out side_gen latched i=0 max=${FM_AGY_READY_POLLS:-120} interval=${FM_AGY_POLL_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    out=$(fm_busy_record_read "$STATE_REAL" "$ID") || out=
    case "$out" in 'busy agy-title '*) return 0 ;; esac
    if { read -r side_gen _ latched < "$STATE_REAL/$ID.agy-state"; } 2>/dev/null \
       && [ "$side_gen" = "$BUSY_GEN" ] && [ "$latched" = 1 ]; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

agy_launch_failure_detail() {
  local pane detail='agy never reported a started turn through its lifecycle bridge'
  pane=$(fm_backend_capture "$BACKEND" "$T" 80 "$W" 2>/dev/null || true)
  case "$pane" in
    *'Do you trust the contents of this project?'*)
      detail="agy stopped on its folder-trust dialog despite the session trust for $WT"
      ;;
    *'invalid model selection'*)
      detail="agy refused the requested model or effort (model=${MODEL:-default} effort=${EFFORT:-default})"
      ;;
  esac
  printf '%s\n' "$detail"
}

agy_abort_launch() {
  local detail=$1 outcome
  if [ "$(fm_backend_agent_state "$BACKEND" "$T" 2>/dev/null)" != missing ]; then
    fm_backend_kill "$BACKEND" "$T" 2>/dev/null || true
  fi
  if [ "$(fm_backend_agent_state "$BACKEND" "$T" 2>/dev/null)" = missing ]; then
    outcome="stopped its endpoint $T"
    if ! rm -f -- "$STATE_REAL/$ID.agy-state" "$STATE_REAL/$ID.agy-conversation.$BUSY_GEN" \
       "$STATE_REAL/$ID.turn-ended.$SPAWN_GEN"; then
      SPAWN_ABORT_PRESERVED=1
      outcome="$outcome, but could not retire its bridge records; preserving its task binding"
    fi
  else
    SPAWN_ABORT_PRESERVED=1
    outcome="endpoint $T termination is unconfirmed, preserving its task binding and settings"
  fi
  printf 'failed: %s; %s\n' "$detail" "$outcome" >> "$STATE/$ID.status" || true
  echo "error: $detail; $outcome" >&2
}

# A fresh Hermes spawn that fails after its endpoint exists may leave a TUI
# already working the brief, and the provisional-record rollback would leave
# that worker outside task control. Interrupt any running turn (an idle
# Ctrl+C exits Hermes instead), stop the endpoint, and retire its lifecycle
# binding; when the stop cannot be confirmed, keep the record for supervision
# or teardown instead.
hermes_abort_launch() {
  local outcome meta="$STATE/$ID.meta" token
  if [ "$(fm_backend_agent_state "$BACKEND" "$T" "$meta" 2>/dev/null)" != missing ]; then
    spawn_send_key "$T" C-c >/dev/null 2>&1 || true
    sleep 1
    fm_backend_kill "$BACKEND" "$T" >/dev/null 2>&1 || true
  fi
  if [ "$(fm_backend_agent_state "$BACKEND" "$T" "$meta" 2>/dev/null)" = missing ]; then
    outcome="stopped its endpoint $T"
    token=$(cat "$STATE/$ID.hermes-turnend-token" 2>/dev/null || true)
    case "$token" in fm.????????????) ;; *) token= ;; esac
    if ! rm -f -- "$STATE/$ID.hermes-turnend-token" "$STATE/$ID.hermes-session" \
      "$STATE/$ID.hermes-started" "$WT/.fm-hermes-turnend" \
      ${token:+"$HERMES_HOME_DIR/fm-turn-end.d/$token"}; then
      SPAWN_ABORT_PRESERVED=1
      outcome="$outcome, but could not retire its lifecycle binding; preserving its task record"
    fi
  else
    SPAWN_ABORT_PRESERVED=1
    outcome="endpoint $T termination is unconfirmed; preserving its task record for supervision or teardown"
  fi
  printf 'failed: Hermes spawn aborted; %s\n' "$outcome" >> "$STATE/$ID.status" || true
  echo "error: Hermes spawn aborted; $outcome" >&2
}

hermes_capture() {
  fm_backend_capture "$BACKEND" "$T" 80 "$W" 2>/dev/null || true
}

hermes_wait_for_ready() {
  local pane composer i=0 max=${FM_HERMES_READY_POLLS:-120}
  local interval=${FM_HERMES_READY_INTERVAL:-0.5}
  while [ "$i" -lt "$max" ]; do
    pane=$(hermes_capture)
    composer=$(fm_backend_composer_state "$BACKEND" "$T" hermes 2>/dev/null || printf 'unknown')
    if [ "$composer" = empty ] \
      && printf '%s\n' "$pane" | grep -qE '^[[:space:]]*(─|━)[[:space:]]+ready[[:space:]]*│'; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  return 1
}

hermes_submit_setup() {  # <text> <settle>
  local text=$1 settle=$2 verdict state i=0 retries=${FM_HERMES_SUBMIT_RETRIES:-3}
  local interval=${FM_HERMES_SUBMIT_INTERVAL:-0.4}
  case "$text" in
    '/reasoning '*)
      spawn_send_literal "$T" "$text" || return 1
      sleep "$settle"
      while [ "$i" -lt "$retries" ]; do
        spawn_send_key "$T" Enter || return 1
        sleep "$interval"
        state=$(fm_backend_composer_state "$BACKEND" "$T" hermes 2>/dev/null || printf 'unknown')
        [ "$state" != empty ] || return 0
        case "$state" in pending|pending-unproven) ;; *) return 1 ;; esac
        i=$((i + 1))
      done
      return 1
      ;;
  esac
  verdict=$(fm_backend_send_text_submit "$BACKEND" "$T" "$text" "$retries" \
    "$interval" "$settle" "$W" hermes) || return 1
  [ "$verdict" = empty ]
}

hermes_wait_for_reasoning() {  # <effort>
  local effort=$1 pane i=0 max=${FM_HERMES_SETTING_POLLS:-120}
  local interval=${FM_HERMES_SETTING_INTERVAL:-0.25}
  while [ "$i" -lt "$max" ]; do
    pane=$(hermes_capture)
    if printf '%s\n' "$pane" | grep -Fq "reasoning: $effort" \
      && printf '%s\n' "$pane" | grep -qE '^[[:space:]]*(─|━)[[:space:]]+ready[[:space:]]*│'; then
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge "$max" ] || sleep "$interval"
  done
  if [ "${FM_HERMES_DEBUG:-0}" = 1 ]; then
    printf 'Hermes reasoning probe final capture:\n%s\n' "$pane" >&2
  fi
  return 1
}

# Prove the pane executes shell commands before the first pane-typed byte
# below (treehouse get, GOTMPDIR export, or the launch itself). A
# shell-startup prompt eats the first byte of whatever is typed first: proving
# only before the launch lets an earlier setup line dismiss the prompt, pass
# the probe against a shell that never proved its first byte, and launch with
# that setup line corrupted. Retained idle relaunch shells were proven above,
# after the live-agent refusal. A proven-gone endpoint was
# recreated above as a fresh pane, so it is proven here with the fresh path
# before its first typed byte (the GOTMPDIR export below - not the launch).
# Covers
# secondmates (a fresh secondmate pane is the same blind-typing shape) and
# orca terminals (orca terminal send types shell input the same way).
if [ "$RELAUNCH" -eq 0 ] || [ "$RELAUNCH_ENDPOINT_GONE" -eq 1 ]; then
  spawn_probe_launch_execution "$T" "$W"
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] \
  && [ "$PREWALK_WORKTREE_READY" != 1 ] && [ "$RAW_LAUNCH_WORKTREE_READY" != 1 ] \
  && [ "$TREEHOUSE_WORKTREE_READY" != 1 ]; then
  printf -v treehouse_get_command '%q' "$SCRIPT_DIR/fm-treehouse-get.sh"
  treehouse_get_command="FM_TREEHOUSE_REJECT_SECONDMATE_MARKERS=1 $treehouse_get_command"
  if [ -n "$ACCEPTED_LOCAL_BASE" ]; then
    printf -v accepted_local_base_quoted '%q' "$ACCEPTED_LOCAL_BASE"
    treehouse_get_command="$treehouse_get_command --accepted-local-base $accepted_local_base_quoted"
  fi
  # A Herdr pane restored after a server restart can keep reporting its stale
  # foreground_cwd even after the guarded Treehouse shell has entered the new
  # worktree. Use the acquisition command's atomic ready-file handoff there,
  # just as the sandbox path already does, instead of treating a backend cwd
  # projection as allocation authority.
  if [ "${IS_SANDBOX:-}" = 1 ] || [ "$BACKEND" = herdr ]; then
    TREEHOUSE_READY_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-treehouse-ready.${ID}.XXXXXX") || {
      echo "error: could not create the guarded Treehouse ready directory" >&2
      exit 1
    }
    treehouse_ready_file="$TREEHOUSE_READY_DIR/acquired"
    printf -v treehouse_ready_quoted '%q' "$treehouse_ready_file"
    treehouse_get_command="$treehouse_get_command --ready-file $treehouse_ready_quoted"
  fi
  spawn_send_text_line "$WT_TARGET" "$treehouse_get_command" || {
    spawn_sandbox_abort_endpoint
    echo "error: worktree setup command could not be submitted safely for $W" >&2
    exit 1
  }

  if [ "${IS_SANDBOX:-}" = 1 ] || [ "$BACKEND" = herdr ]; then
    treehouse_ready_polls=${FM_TREEHOUSE_READY_POLLS:-60}
    case "$treehouse_ready_polls" in ''|*[!0-9]*|0) treehouse_ready_polls=60 ;; esac
    for _ in $(seq 1 "$treehouse_ready_polls"); do
      [ -s "$treehouse_ready_file" ] && break
      if [ -s "${treehouse_ready_file}.failed" ]; then
        cat "${treehouse_ready_file}.failed" >&2
        spawn_sandbox_abort_endpoint
        echo "error: guarded Treehouse acquisition failed in pane $T" >&2
        exit 1
      fi
      if [ "$BACKEND" = herdr ] && ! fm_backend_target_exists "$BACKEND" "$T"; then
        spawn_sandbox_abort_endpoint
        echo "error: herdr pane $T disappeared during Treehouse worktree acquisition; the pane death, not treehouse, prevented publication" >&2
        exit 1
      fi
      sleep 1
    done
    if [ ! -s "$treehouse_ready_file" ]; then
      spawn_sandbox_abort_endpoint
      echo "error: treehouse get did not publish its acquired worktree within ${treehouse_ready_polls}s; inspect window $T" >&2
      exit 1
    fi
    WT=$(sed -n '1p' "$treehouse_ready_file")
  else
  # Wait for the treehouse subshell: the pane's cwd moves from the project to the worktree.
  # Target the stable window id, not the name: if the name is ever lost (e.g. an
  # automatic-rename slips through), display-message -t <bad-name> falls back to the
  # active client's window, which would misread firstmate's OWN pane path as the
  # worktree and tangle a hook into the primary checkout. The window id never lies.
  # Compare against PROJ_ABS_REAL (physical), not PROJ_ABS: a symlinked project
  # prefix would otherwise make the pane's OS-level cwd read differ from
  # PROJ_ABS on the very first poll, before the pane has actually moved.
  #
  # A single read that already differs from PROJ_ABS_REAL is not proof the pane
  # settled there: on some tmux/WSL setups a brand-new window's pane_current_path
  # transiently reports an unrelated stale path (seen live as another real git
  # checkout entirely) before the shell catches up with treehouse get's cd. That
  # stale path still passes the PROJ_ABS_REAL comparison and validate_spawn_worktree
  # below (it resolves to a real, distinct worktree top-level too), so accepting it
  # on one read alone silently records the wrong worktree= in state/<id>.meta. Require
  # two consecutive reads to agree on the same non-project path before accepting it;
  # a mismatch just becomes the new candidate rather than resetting the wait, so a
  # pane that is already settled by the first real read only costs the one existing
  # inter-poll sleep as confirmation, not a whole extra cycle on top.
  candidate=""
  for _ in $(seq 1 60); do
    p=$(spawn_current_path "$WT_TARGET" || true)
    if [ -n "$p" ]; then
      p_real=$(real_path_or_raw "$p")
      if [ "$p_real" != "$PROJ_ABS_REAL" ]; then
        if [ -n "$candidate" ] && [ "$p_real" = "$candidate" ]; then
          WT="$p"
          break
        fi
        candidate="$p_real"
      else
        candidate=""
      fi
    else
      candidate=""
    fi
    sleep 1
  done
  if [ -z "$WT" ]; then
    echo "error: treehouse get did not enter a worktree within 60s; inspect window $T" >&2
    exit 1
  fi
  fi

  validate_spawn_worktree "treehouse get" "$T"
  validate_spawn_pool_lease "treehouse get" "$T" || exit 1
  SPAWN_POOL_LEASE_ABORT=1
  if [ "$HARNESS" = omp ]; then
    fm_omp_clear_stale_runtime_markers "$WT" || exit 1
  fi

  # Claim the pool slot for this task. The interactive `treehouse get` sent to
  # the pane above records only a process lease (Treehouse's durable
  # `get --lease --lease-holder`, which bin/fm-home-seed.sh uses for secondmate
  # homes, is not this path), so Treehouse cannot say which task a slot belongs
  # to once that task's worker exits - and that is exactly when the slot is
  # handed on and this task's worktree= line goes stale. The claim is what lets
  # bin/fm-teardown.sh leave a slot that has since been reassigned untouched, so
  # a slot that cannot be claimed is refused here, at the cheapest point, rather
  # than launching a worker whose slot teardown could later release out from
  # under its successor.
  # Written under the Treehouse project lock held from before slot allocation
  # through metadata publication, so no other spawn or return sees a half-claim.
  if fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    if ! fm_treehouse_slot_owner_claim "$WT" "$ID" "$FM_HOME"; then
      echo "error: could not claim Treehouse pool slot $WT for task $ID; refusing to launch a worker whose slot cannot later be proved to be its own; inspect window $T" >&2
      exit 1
    fi
    SPAWN_SLOT_CLAIMED=1
  fi
  # The pane-typed acquisition above replaced the proven parent shell with a
  # fresh nested Treehouse shell that sources rc files anew: re-prove below.
  SPAWN_TYPED_TREEHOUSE=1
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] \
  && [ "$PREWALK_WORKTREE_READY" != 1 ] && [ "$RAW_LAUNCH_WORKTREE_READY" != 1 ]; then
  freshen_spawn_worktree_base "$WT" || exit 1
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ] \
  && [ "$PREWALK_WORKTREE_READY" != 1 ]; then
  validate_omp_prewalk_for_launch_dir "$WT"
  omp_project_extension_preflight "$WT" || exit 1
fi

if [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
  OMP_ABORT_INITIAL_HEAD=$(git -C "$WT" rev-parse HEAD 2>/dev/null) || {
    echo "error: OMP spawn could not bind cleanup to the initial worktree HEAD" >&2
    exit 1
  }
fi

# RunPod's root account is explicitly marked IS_SANDBOX=1 by pod boot.
# Prepare Claude's durable onboarding and project trust after the isolated
# worktree is authoritative, then carry the marker into the long-lived backend
# pane because its daemon may predate this SSH process's environment.
if [ "$HARNESS" = claude ] && [ "${IS_SANDBOX:-}" = 1 ]; then
  "$SCRIPT_DIR/fm-claude-headless-setup.sh" --project "$WT" || {
    echo "error: Claude's unattended root-sandbox state could not be prepared for $WT" >&2
    exit 1
  }
fi

# (Moved above: the per-task temp root is created right after endpoint
# creation, before the first pane-typed byte, so the prove-execution probe's
# marker dir already exists.)

# Per-copy pre-push guard (bin/fm-prepush-guard.sh owns the contract): every
# ship and scout working copy gets a private hooks dir under its task temp
# root, pointed to by command-scope GIT_CONFIG_* environment on the launch
# command below. Nothing is written to the repository's shared config or
# common hooks dir, so sibling worktrees are untouched, and fm-teardown's
# tasktmp removal retires the dir with the task.
PUSH_GUARD_HOOKS_DIR=
if [ "$KIND" != secondmate ]; then
  PUSH_GUARD_HOOKS_DIR="$TASK_TMP/prepush-guard"
  if [ -L "$PUSH_GUARD_HOOKS_DIR" ] || { [ -e "$PUSH_GUARD_HOOKS_DIR" ] && [ ! -d "$PUSH_GUARD_HOOKS_DIR" ]; }; then
    echo "error: pre-push guard path must be a non-symlink directory: $PUSH_GUARD_HOOKS_DIR" >&2
    exit 1
  fi
  "$SCRIPT_DIR/fm-prepush-guard.sh" install "$WT" "$PUSH_GUARD_HOOKS_DIR" || {
    echo "error: could not install the per-copy pre-push guard for worktree $WT" >&2
    exit 1
  }
fi

# Per-worker No-Mistakes PR guard (bin/fm-nm-pr-guard.sh owns the contract): a
# no-mistakes ship gets task-private `gh` and `gh-axi` wrappers under its task
# temp root, first on the worker's PATH and armed by FM_NM_PR_GUARD=1 on the
# launch command below, so a worker-initiated PR creation is refused instead of
# racing the pipeline that must own it. Every other mode installs nothing, and
# the wrappers stay in /tmp so fm-teardown's tasktmp removal retires them.
NM_PR_GUARD_DIR=
if [ "$KIND" = ship ] && [ "${MODE:-}" = no-mistakes ]; then
  NM_PR_GUARD_DIR="$TASK_TMP/nm-pr-guard"
  if [ -L "$NM_PR_GUARD_DIR" ] || { [ -e "$NM_PR_GUARD_DIR" ] && [ ! -d "$NM_PR_GUARD_DIR" ]; }; then
    echo "error: no-mistakes PR guard path must be a non-symlink directory: $NM_PR_GUARD_DIR" >&2
    exit 1
  fi
  "$SCRIPT_DIR/fm-nm-pr-guard.sh" install "$NM_PR_GUARD_DIR" || {
    echo "error: could not install the no-mistakes PR guard for task $ID" >&2
    exit 1
  }
fi

# Per-harness turn-end hook where enabled: every surface calls fm-turnend-signal.sh
# with this task's SPAWN_GEN, which writes the per-generation marker
# state/<id>.turn-ended.<SPAWN_GEN> when the agent finishes a turn. Worktree-resident
# hooks and token pointers stay out of git's view so they never block teardown's
# dirty check or leak into a commit. Because each incarnation writes only its own
# gen file, a hook retained in harness memory after teardown or a same-id relaunch
# cannot clobber a live marker, and the consumer (bin/fm-wake-lib.sh) never surfaces
# a stale gen. TURNEND below is the marker BASE path, from which the Grok/Kimi
# registries derive the state dir and id; the signal appends the gen suffix.
mkdir -p "$STATE"
STATE_REAL=$(cd "$STATE" && pwd -P)
if [ "$RELAUNCH" -eq 1 ]; then
  fm_busy_retire_incarnation "$STATE_REAL" "$ID" "$RELAUNCH_PRIOR_GEN" || {
    echo "error: could not retire task $ID's busy generation before relaunch" >&2
    exit 1
  }
fi
# Agent-trailer strip (bin/fm-git-strip-ai-trailers.sh owns the identities and
# the layering): every ship and scout commits through state/<id>.git-hooks,
# the effective core.hooksPath on the launch command below. Its commit-msg
# removes known AI co-author and generated-by lines before git writes the
# commit object, and every wrapper chains into the pre-push guard dir above,
# which chains the repository's own hooks, so project hooks keep running.
# Teardown removes the dir with the task's other state.
if [ -n "$PUSH_GUARD_HOOKS_DIR" ]; then
  GIT_HOOKS_DIR="$STATE_REAL/$ID.git-hooks"
  "$SCRIPT_DIR/fm-git-strip-ai-trailers.sh" install "$GIT_HOOKS_DIR" "$PUSH_GUARD_HOOKS_DIR" || {
    echo "error: could not install the agent-trailer strip hooks for $ID" >&2
    exit 1
  }
fi
TURNEND="$STATE_REAL/$ID.turn-ended"
TURNEND_SIGNAL="$FM_ROOT/bin/fm-turnend-signal.sh"
if [ "$HARNESS" = omp ]; then
  OMP_READY="$STATE_REAL/$ID.omp-ready"
  OMP_STARTED="$STATE_REAL/$ID.omp-started"
  OMP_DOORBELL_READY="$STATE_REAL/$ID.omp-doorbell-ready"
  OMP_DOORBELL_FAILED="$STATE_REAL/$ID.omp-doorbell-failed"
  rm -f "$STATE/$ID.omp-doorbell-ready" "$STATE/$ID.omp-doorbell-failed"
fi
exclude_path() {
  local rel=$1 EXCL
  EXCL=$(git -C "$WT" rev-parse --git-path info/exclude 2>/dev/null || true)
  [ -n "$EXCL" ] || return 0
  mkdir -p "$(dirname "$EXCL")"
  grep -qxF "$rel" "$EXCL" 2>/dev/null || echo "$rel" >> "$EXCL"
}
if [ "$KIND" != secondmate ]; then
  # Arm the semantic busy-state contract (bin/fm-busy-lib.sh) for every
  # adapter with a verified semantic source. The launch brief sent below IS a
  # submitted turn, so the seed record is busy/fm-spawn. The minted gen is
  # embedded into each adapter's wiring so an event from a superseded
  # incarnation is rejected as stale. Grok stays on its isolated rendered-tail
  # fallback and standalone Kimi stays unknown until fm_busy_kimi_verified
  # opens, so neither is armed here.
  BUSY_GEN=
  case "$HARNESS" in
    codex*)
      if fm_busy_codex_semantic_source; then
        echo "error: codex semantic busy-state wiring is not implemented; extend the probe only together with verified wiring" >&2
        exit 1
      fi
      ;;
  esac
  case "$HARNESS" in
    claude*|opencode*|pi|pi-signed|omp)
      BUSY_GEN=$("$FM_ROOT/bin/fm-busy-event.sh" arm "$STATE_REAL" "$ID") || {
        echo "error: failed to arm the busy-state contract for $ID" >&2
        exit 1
      }
      ;;
    hermes)
      if [ "$HERMES_LAUNCH_TEMPLATE" -eq 1 ]; then
        BUSY_GEN=$("$FM_ROOT/bin/fm-busy-event.sh" arm "$STATE_REAL" "$ID") || {
          echo "error: failed to arm the busy-state contract for $ID" >&2
          exit 1
        }
      fi
      ;;
    agy)
      # Only the verified template carries the --settings file whose title
      # command clears this seed; a raw agy launch stays unarmed and unknown.
      if [ "$RAW_LAUNCH" -eq 0 ]; then
        BUSY_GEN=$("$FM_ROOT/bin/fm-busy-event.sh" arm "$STATE_REAL" "$ID") || {
          echo "error: failed to arm the busy-state contract for $ID" >&2
          exit 1
        }
      fi
      ;;
    kimi*)
      # Standalone Kimi stays unknown until fm_busy_kimi_verified opens on a
      # live-verified installed version (bin/fm-busy-lib.sh owns the gate and
      # the required evidence). Arming without wiring would seed a busy record
      # nothing can ever clear, so the arm waits for the wiring.
      if fm_busy_kimi_verified; then
        echo "error: kimi semantic busy-state wiring is not implemented; open the gate only together with verified wiring" >&2
        exit 1
      fi
      ;;
  esac
  case "$HARNESS" in
    claude*)
      # Semantic busy-state hooks (bin/fm-busy-lib.sh): UserPromptSubmit opens
      # a turn; Stop (normal completion), StopFailure (API-error turn end),
      # and SessionEnd (process shutdown) all close it, so an abnormal end can
      # never leave a stale busy record. Claude fires no hook for a manual
      # interrupt, so the firstmate-controlled interruption procedure
      # (harness-adapters) records idle/fm-interrupt itself. Stop keeps the
      # generation-bound turn-ended NOTIFICATION for the watcher. Every hook
      # command tolerates a refused event (|| true) so a stale-gen writer can
      # never break Claude's own lifecycle.
      mkdir -p "$WT/.claude"
      busy_cmd_prefix="$(shell_quote "$FM_ROOT/bin/fm-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
      busy_suffix="--gen $(shell_quote "$BUSY_GEN") --source claude-hook"
      turnend_cmd="$(shell_quote "$TURNEND_SIGNAL") $(shell_quote "$STATE_REAL") $(shell_quote "$ID") $(shell_quote "$SPAWN_GEN")"
      j_submit=$(json_escape "$busy_cmd_prefix busy $busy_suffix --event user-prompt-submit 2>/dev/null || true")
      j_stop=$(json_escape "$turnend_cmd; $busy_cmd_prefix idle $busy_suffix --event stop 2>/dev/null || true")
      j_stopfail=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event stop-failure 2>/dev/null || true")
      j_sessionend=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event session-end 2>/dev/null || true")
      cat > "$WT/.claude/settings.local.json" <<EOF
{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"$j_submit"}]}],"Stop":[{"hooks":[{"type":"command","command":"$j_stop"}]}],"StopFailure":[{"hooks":[{"type":"command","command":"$j_stopfail"}]}],"SessionEnd":[{"hooks":[{"type":"command","command":"$j_sessionend"}]}]}}
EOF
      exclude_path '.claude/settings.local.json'
      ;;
    opencode*)
      mkdir -p "$WT/.opencode/plugins"
      cat > "$WT/.opencode/plugins/fm-busy-state.js" <<EOF
// Firstmate semantic busy-state events + turn-end notification; written by
// fm-spawn under the contract owned by bin/fm-busy-lib.sh.
// Semantic state comes from OpenCode's session.status events: busy and retry
// are active, idle is inactive. Scoping latches the first session that
// reports activity (the worker's main session - a subagent child session can
// only start while the main session is already busy) and ignores other
// sessions' status until the latched session settles, so a child's idle can
// never clear the worker's busy state. The session.idle publication stays the
// watcher's wake NOTIFICATION, never current-state truth.
import { execFile } from "node:child_process";
const busyEvent = (state, event) =>
  new Promise((resolve) => {
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "opencode-plugin", "--event", event,
    ], () => resolve());
  });
export const FmBusyState = async () => {
  let activeSession = null;
  return {
    event: async ({ event }) => {
      if (event.type === "session.status") {
        const sessionID = event.properties.sessionID;
        const statusType = event.properties.status && event.properties.status.type;
        if (statusType === "busy" || statusType === "retry") {
          if (activeSession === null) activeSession = sessionID;
          if (sessionID === activeSession) await busyEvent("busy", "session-" + statusType);
          return;
        }
        if (statusType === "idle" && sessionID === activeSession) {
          activeSession = null;
          await busyEvent("idle", "session-status-idle");
        }
        return;
      }
      if (event.type === "session.idle") {
        if (event.properties.sessionID === activeSession) {
          activeSession = null;
          await busyEvent("idle", "session-idle");
        }
        await new Promise((resolve) => {
          execFile("$TURNEND_SIGNAL", ["$STATE_REAL", "$ID", "$SPAWN_GEN"], () => resolve());
        });
      }
    },
  };
};
EOF
      exclude_path '.opencode/plugins/fm-busy-state.js'
      ;;
    pi|pi-signed)
      # Written OUTSIDE the worktree: pi's project-trust gate fires on any extension
      # loaded from inside the project (verified live), but an explicit -e path
      # elsewhere loads without a dialog. Lives in state/, cleaned by teardown.
      cat > "$STATE/$ID.pi-ext.ts" <<EOF
// Firstmate semantic busy-state events + turn-end notification; written by
// fm-spawn under the contract owned by bin/fm-busy-lib.sh.
// Semantic state: "agent_start" -> busy when a low-level agent run begins;
// "agent_settled" -> idle only when ctx.isIdle() confirms Pi will not
// continue automatically - auto-retries, auto-compaction retries, tool
// loops, and queued continuations all keep the run un-settled, and a settle
// that raced another extension's fresh run keeps state busy via isIdle().
// "turn_end" fires at every inner turn boundary (one LLM response plus its
// tool calls) and stays a wake NOTIFICATION publication for the watcher, never
// current-state truth.
import { execFile } from "node:child_process";
const busyEvent = (state: string, event: string) =>
  new Promise<void>((resolve) => {
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "pi-ext", "--event", event,
    ], () => resolve());
  });
export default function (pi: any) {
  pi.on("agent_start", () => busyEvent("busy", "agent-start"));
  pi.on("agent_settled", (_event: any, ctx: any) => {
    if (ctx && typeof ctx.isIdle === "function" && !ctx.isIdle()) return;
    return busyEvent("idle", "agent-settled");
  });
  pi.on("turn_end", () => execFile("$TURNEND_SIGNAL", ["$STATE_REAL", "$ID", "$SPAWN_GEN"]));
}
EOF
      ;;
    omp)
      rm -f "$OMP_READY" "$OMP_STARTED" "$OMP_DOORBELL_READY" "$OMP_DOORBELL_FAILED"
      cat > "$STATE/$ID.omp-ext.ts" <<EOF
// Firstmate OMP launch acknowledgement, inbox doorbell, semantic busy state,
// turn-end signal, and in-session model-switch channel; written by fm-spawn
// under the contract owned by bin/fm-busy-lib.sh. The model-switch wire
// contract is owned by .omp/extensions/lib/fm-task-model-switch.ts.
// .omp-ready publishes only after the inbox doorbell activates; a failed
// activation journals its reason to .omp-doorbell-failed instead, so a missing
// marker is always attributable.
// Semantic state: "agent_start" -> busy when a low-level agent run begins;
// "agent_end" -> idle only when event.willContinue is not true. omp has no
// agent_settled; willContinue marks the auto-retry, compaction-retry, queued-follow-up, and
// session_stop-forced continuation cases that must stay busy.
// turn_start/turn_end bracket an INNER turn (one model response plus its tool
// calls), not a run: a single tool-using prompt emits several pairs between one
// agent_start and agent_end, so they stay wake notifications for the watcher
// and never state edges. ctx.isIdle() is not
// consulted because it still reads false at a natural agent_end.
import { execFile } from "node:child_process";
import { installTaskInboxDoorbell } from "$FM_ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts";
import { installTaskModelSwitch } from "$FM_ROOT/.omp/extensions/lib/fm-task-model-switch.ts";
const busyEvent = (state: string, event: string) =>
  new Promise<void>((resolve) => {
    execFile("$FM_ROOT/bin/fm-busy-event.sh", [
      "apply", "$STATE_REAL", "$ID", state,
      "--gen", "$BUSY_GEN", "--source", "omp-ext", "--event", event,
    ], () => resolve());
  });
export default function (omp: any) {
  const taskInboxDoorbell = installTaskInboxDoorbell(omp, {
    inboxDir: "$STATE_REAL/$ID.inbox",
    readyMarker: "$OMP_DOORBELL_READY",
    failureJournal: "$OMP_DOORBELL_FAILED",
    // Turn proof rides this extension's own turn_start/turn_end handlers
    // through notifyTurnStart/notifyTurnEnd, so the doorbell holds no omp.on
    // subscription of its own.
    observeTurns: false,
  });
  omp.on("session_start", () => {
    Promise.resolve(taskInboxDoorbell.activate()).then((active) => {
      if (active) execFile("touch", ["$OMP_READY"]);
    });
  });
  // Native children bind this extension again in the parent's process. Only
  // the first instance may write this generation's state; a child's run end
  // must not mark its still-working parent idle.
  const ownersKey = Symbol.for("firstmate.omp-busy.owners");
  const owners: Set<string> =
    (globalThis as unknown as Record<symbol, Set<string>>)[ownersKey] ??= new Set<string>();
  const ownerKey = "$STATE_REAL/$ID:$BUSY_GEN";
  if (!owners.has(ownerKey)) {
    owners.add(ownerKey);
    omp.on("agent_start", () => busyEvent("busy", "agent-start"));
    omp.on("agent_end", (event: any) => {
      if (event && event.willContinue === true) return;
      return busyEvent("idle", "agent-end");
    });
  }
  omp.on("turn_start", () => {
    taskInboxDoorbell.notifyTurnStart();
    execFile("touch", ["$OMP_STARTED"]);
  });
  omp.on("turn_end", () => {
    taskInboxDoorbell.notifyTurnEnd();
    execFile("$TURNEND_SIGNAL", ["$STATE_REAL", "$ID", "$SPAWN_GEN"]);
  });
  omp.on("session_shutdown", taskInboxDoorbell.retire);
  // Registered last: it only watches its request directory and applies a
  // request at once, and subscribes to no turn event.
  installTaskModelSwitch(omp, {
    requestDir: "$OMP_DOORBELL_READY.requests",
    spawnGen: "$SPAWN_GEN",
  });
}
EOF
      ;;
    codex*)
      # Semantic busy-state source negotiation (bin/fm-busy-lib.sh owns the
      # probes and the evidence). Neither Codex path is usable on the
      # installed binary: a pane worker's turns are not observable through
      # the app-server protocol, and its lifecycle hooks did not fire for a
      # firstmate-launched worker. Codex therefore classifies unknown with
      # an explicit reason rather than falling back to idle, and no busy
      # wiring is installed. The turn-end NOTIFICATION marker still rides
      # the launch command via -c notify=[...] and the generation-bound
      # fm-turnend-signal.sh command.
      ;;
    grok*)
      # grok fires a Stop hook at every turn boundary (verified, grok 0.2.73), the
      # clean equivalent of codex's notify= and pi's turn_end. But grok only loads
      # PROJECT hooks (<worktree>/.grok/hooks/, <worktree>/.claude/settings.local.json)
      # after the folder is granted hook-trust, which is not automatic and which
      # firstmate cannot establish at launch without editing grok's own managed
      # trust store (a high-blast-radius write). GLOBAL hooks in ~/.grok/hooks/ are
      # always trusted and load on first launch with no gate. So the turn-end hook
      # lives OUTSIDE the worktree as a single firstmate-owned global hook that is a
      # guarded no-op for every non-firstmate grok session: it fires only when the
      # current workspace holds a .fm-grok-turnend token pointer that matches the
      # firstmate-owned hook registry. firstmate then drops that per-task pointer
      # (gitignored, like the other harnesses' worktree hook files).
      # Result: the hook is outside the worktree, needs no trust grant, and never
      # touches grok's managed config - only firstmate-owned files.
      GROK_HOOKS_DIR="${GROK_HOME:-$HOME/.grok}/hooks"
      GROK_AUTH_DIR="$GROK_HOOKS_DIR/fm-turn-end.d"
      mkdir -p "$GROK_AUTH_DIR"
      old_umask=$(umask)
      umask 077
      auth_file=$(mktemp "$GROK_AUTH_DIR/fm.XXXXXXXXXXXX")
      umask "$old_umask"
      printf 'target=%s\nspawn_gen=%s\nsignal=%s\n' \
        "$TURNEND" "$SPAWN_GEN" "$TURNEND_SIGNAL" > "$auth_file"
      printf '%s\n' "${auth_file##*/}" > "$STATE/$ID.grok-turnend-token"
      sq_grok_auth_dir=$(shell_quote "$GROK_AUTH_DIR")
      cat > "$GROK_HOOKS_DIR/fm-turn-end.sh" <<EOF
#!/usr/bin/env bash
set -u
auth_dir=$sq_grok_auth_dir
workspace=\${GROK_WORKSPACE_ROOT:-}
[ -n "\$workspace" ] || exit 0
p="\$workspace/.fm-grok-turnend"
[ -f "\$p" ] || exit 0
first=
IFS= read -r -n 256 first < "\$p" 2>/dev/null || [ -n "\$first" ] || exit 0
case "\$first" in token=*) token=\${first#token=} ;; *) exit 0 ;; esac
case "\$token" in fm.????????????) : ;; *) exit 0 ;; esac
case "\$token" in *[!A-Za-z0-9._-]*) exit 0 ;; esac
registry="\$auth_dir/\$token"
target= spawn_gen= signal= extra=
IFS= read -r target < "\$registry" 2>/dev/null || exit 0
IFS= read -r spawn_gen < <(sed -n '2p' "\$registry") || exit 0
IFS= read -r signal < <(sed -n '3p' "\$registry") || exit 0
IFS= read -r extra < <(sed -n '4p' "\$registry") || true
case "\$target" in target=/*.turn-ended) target=\${target#target=} ;; *) exit 0 ;; esac
case "\$spawn_gen" in spawn_gen=*) spawn_gen=\${spawn_gen#spawn_gen=} ;; *) exit 0 ;; esac
case "\$signal" in signal=/*/bin/fm-turnend-signal.sh) signal=\${signal#signal=} ;; *) exit 0 ;; esac
[ -z "\$extra" ] || exit 0
state=\${target%/*}
name=\${target##*/}
id=\${name%.turn-ended}
"\$signal" "\$state" "\$id" "\$spawn_gen" >/dev/null 2>&1 || true
exit 0
EOF
      chmod +x "$GROK_HOOKS_DIR/fm-turn-end.sh"
      hook_command=$(json_escape "bash $(shell_quote "$GROK_HOOKS_DIR/fm-turn-end.sh")")
      printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"%s"}]}]}}\n' "$hook_command" > "$GROK_HOOKS_DIR/fm-turn-end.json"
      printf 'token=%s\n' "${auth_file##*/}" > "$WT/.fm-grok-turnend"
      exclude_path '.fm-grok-turnend'
      ;;
    devin)
      # Per-worker Devin config (bin/fm-devin-config.sh): written before the
      # agent starts, carried on the launch command via --config, and retired
      # by teardown. It forces read_config_from.claude=false so the worker
      # cannot inherit every Claude hook on the host, and attribution=false so
      # its commits carry no agent co-author trailer. A failed write refuses
      # the launch rather than starting a polluting worker. It runs before the
      # hook install so a refused launch never abandons a leased worktree with
      # the Firstmate hook left behind.
      if [ "$RAW_LAUNCH" -eq 0 ]; then
        "$FM_ROOT/bin/fm-devin-config.sh" "$STATE_REAL" "$ID" || {
          echo "error: refusing Devin spawn because the per-worker Devin config could not be written" >&2
          exit 1
        }
        DEVIN_CONFIG_PATH="$STATE_REAL/$ID.devin-config.json"
      fi
      "$FM_ROOT/bin/fm-devin-turnend-hook.sh" install "$WT" || {
        echo "error: refusing Devin spawn because the native project-local turn-end hook could not be installed safely" >&2
        exit 1
      }
      exclude_path '.devin/config.local.json'
      DEVIN_AUTH_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/devin/fm-turn-end.d"
      mkdir -p -- "$DEVIN_AUTH_DIR"
      old_umask=$(umask); umask 077
      auth_file=$(mktemp "$DEVIN_AUTH_DIR/fm.XXXXXXXXXXXX")
      umask "$old_umask"
      printf 'target=%s\nspawn_gen=%s\nsignal=%s\n' "$TURNEND" "$SPAWN_GEN" "$TURNEND_SIGNAL" > "$auth_file"
      printf '%s\n' "${auth_file##*/}" > "$STATE/$ID.devin-turnend-token"
      printf 'token=%s\n' "${auth_file##*/}" > "$WT/.fm-devin-turnend"
      exclude_path '.fm-devin-turnend'
      ;;
    agy)
      # Session-only agy settings (bin/fm-agy-state.sh owns the bridge
      # contract). trustedWorkspaces names the exact worktree in its logical
      # and resolved forms: agy 1.5.21 trusts exact paths only, so a parent
      # entry still shows the folder-trust dialog, and an entry passed through
      # --settings is never written to the captain's own settings.json. The
      # title command is the agy-title busy writer and turn-end publisher.
      # The feedback survey and artifact-review waits are turned off because
      # either would park an unattended worker on a human prompt.
      if [ "$RAW_LAUNCH" -eq 0 ]; then
        wt_resolved=$(cd "$WT" && pwd -P) || wt_resolved=$WT
        agy_title_cmd="bash $(shell_quote "$FM_ROOT/bin/fm-agy-state.sh") $(shell_quote "$STATE_REAL") $(shell_quote "$ID") $(shell_quote "$BUSY_GEN") $(shell_quote "$SPAWN_GEN")"
        AGY_SETTINGS_PATH="$STATE_REAL/$ID.agy-settings.json"
        old_umask=$(umask); umask 077
        jq -n --arg wt "$WT" --arg wt_resolved "$wt_resolved" --arg title "$agy_title_cmd" '{
          trustedWorkspaces: ([$wt, $wt_resolved] | unique),
          title: {command: $title},
          showFeedbackSurvey: false,
          artifactReviewPolicy: "always-proceed"
        }' > "$STATE_REAL/$ID.agy-settings.json" || {
          umask "$old_umask"
          echo "error: refusing agy spawn because its session settings could not be written" >&2
          exit 1
        }
        umask "$old_umask"
        agy_brief_path="$STATE_REAL/$ID.agy-brief.md"
        if [ -d "$agy_brief_path" ] || ! agy_brief_tmp=$(umask 077; mktemp "$agy_brief_path.XXXXXX"); then
          echo "error: refusing agy spawn because its private brief could not be staged" >&2
          exit 1
        fi
        if ! cat -- "$BRIEF_REAL" > "$agy_brief_tmp" || ! mv -f -- "$agy_brief_tmp" "$agy_brief_path"; then
          rm -f -- "$agy_brief_tmp"
          echo "error: refusing agy spawn because its private brief could not be published" >&2
          exit 1
        fi
        AGY_BRIEF_PATH=$agy_brief_path
      fi
      ;;
    kimi*)
      # Kimi's Stop hook is global, but it is inert unless cwd contains this
      # task's token pointer and the token resolves through Firstmate's private
      # registry. The installer above owns the format-preserving config edit and
      # the always-zero, silent hook script.
      KIMI_AUTH_DIR="$HOME/.kimi-code/fm-turn-end.d"
      old_umask=$(umask)
      umask 077
      auth_file=$(mktemp "$KIMI_AUTH_DIR/fm.XXXXXXXXXXXX")
      umask "$old_umask"
      printf 'target=%s\nspawn_gen=%s\nsignal=%s\n' \
        "$TURNEND" "$SPAWN_GEN" "$TURNEND_SIGNAL" > "$auth_file"
      printf '%s\n' "${auth_file##*/}" > "$STATE/$ID.kimi-turnend-token"
      printf 'token=%s\n' "${auth_file##*/}" > "$WT/.fm-kimi-turnend"
      exclude_path '.fm-kimi-turnend'
      ;;
    hermes)
      # Hermes runs one persistent TUI process. The profile-global lifecycle
      # plugin forwards each gateway turn into the same guarded shell handler
      # used by compatible classic/headless runs. on_session_start captures a
      # new session id, pre_llm_call acknowledges the initial or resumed turn,
      # and on_session_end closes the semantic turn and publishes the watcher
      # notification through the shared stamped publisher (fm-turnend-signal.sh),
      # like every other harness surface. The turn-end stays gated on the live
      # incarnation by the captured session sidecar (which teardown removes with
      # the registry token) and by the spawn_gen the publisher stamps, so the
      # consumer discards it for a torn-down or relaunched task.
      if [ "$HERMES_LAUNCH_TEMPLATE" -eq 1 ]; then
        HERMES_AUTH_DIR="$HERMES_HOME_DIR/fm-turn-end.d"
        HERMES_SESSION_FILE="$STATE_REAL/$ID.hermes-session"
        HERMES_STARTED="$STATE_REAL/$ID.hermes-started"
        rm -f -- "$HERMES_STARTED"
        auth_file=
        if [ -f "$STATE/$ID.hermes-turnend-token" ] && [ ! -L "$STATE/$ID.hermes-turnend-token" ]; then
          prior_token=$(cat "$STATE/$ID.hermes-turnend-token" 2>/dev/null || true)
          case "$prior_token" in
            fm.????????????)
              prior_auth="$HERMES_AUTH_DIR/$prior_token"
              if [ -f "$prior_auth" ] && [ ! -L "$prior_auth" ] \
                && jq -e --arg id "$ID" --arg state "$STATE_REAL" --arg spawn_gen "$SPAWN_GEN" \
                  '.id == $id and .state == $state and .spawn_gen == $spawn_gen' "$prior_auth" >/dev/null 2>&1; then
                auth_file=$prior_auth
              fi
              ;;
          esac
        fi
        if [ -z "$auth_file" ]; then
          old_umask=$(umask)
          umask 077
          auth_file=$(mktemp "$HERMES_AUTH_DIR/fm.XXXXXXXXXXXX")
          umask "$old_umask"
        fi
        jq -n \
          --arg turnend "$TURNEND" \
          --arg session_file "$HERMES_SESSION_FILE" \
          --arg started "$HERMES_STARTED" \
          --arg root "$FM_ROOT" \
          --arg state "$STATE_REAL" \
          --arg id "$ID" \
          --arg gen "$BUSY_GEN" \
          --arg spawn_gen "$SPAWN_GEN" \
          '{turnend:$turnend,session_file:$session_file,started:$started,root:$root,state:$state,id:$id,gen:$gen,spawn_gen:$spawn_gen}' \
          > "$auth_file"
        printf '%s\n' "${auth_file##*/}" > "$STATE/$ID.hermes-turnend-token"
        HERMES_OWNER_TOKEN=${auth_file##*/}
        printf 'token=%s\n' "${auth_file##*/}" > "$WT/.fm-hermes-turnend"
        exclude_path '.fm-hermes-turnend'
      fi
      ;;
  esac
fi

# Delivery posture recorded in meta so fm-teardown's safety check and the
# validate/merge stages can branch on it. A ship task carries the explicit
# per-task decision validated above; a secondmate's posture is fixed; a scout
# records none at all, because its deliverable is a report rather than a merge
# (fm-teardown.sh defaults an absent mode to no-mistakes, and fm-promote.sh
# requires an explicit mode when a scout is promoted to a ship task).
if [ "$KIND" = secondmate ]; then
  MODE=secondmate
  YOLO=off
  : "${SECONDMATE_PROJECTS:=}"
elif [ "$KIND" = scout ]; then
  MODE=
  YOLO=
fi

# Resolve the optional default-off W3C trace context (bin/fm-trace-context-lib.sh,
# docs/configuration.md): the one carrier both recorded in meta and injected into
# the pane, so an observer reads exactly what the child receives. Empty only when
# disabled or on entropy/validation failure. Reuses this task's already-recorded
# value on relaunch; any other spawn roots a fresh trace, never adopting this
# process's own ambient TRACEPARENT, so each routed task is its own trace
# boundary even under a persistent supervisor. Never aborts the spawn and adds
# only the cost of reading a few bytes of entropy.
#
# The session-start path owns input resolution. Spawn consumes only the frozen
# home-session state and reuses it for the carrier and Secondmate launch prefix.
#
# A remote secondmate launch is the one case where this process is not the home
# that owns the task's identity: the parent home resolved and will record the
# carrier, and this host only delivers it. The validated --traceparent value
# then IS the decision, so the enablement snapshot handed to the new Secondmate
# agrees with the carrier it receives exactly as on the local path.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  SPAWN_TRACE_EFFECTIVE=on
  SPAWN_TRACEPARENT=$TRACEPARENT_ARG
else
  SPAWN_TRACE_EFFECTIVE=$(fm_trace_context_session_effective "$STATE/.trace-context-effective")
  if [ "$SPAWN_TRACE_EFFECTIVE" = on ]; then
    SPAWN_TRACEPARENT=$(FM_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$STATE/$ID.meta" || true)
  else
    SPAWN_TRACEPARENT=
  fi
fi

if [ "$RELAUNCH" -eq 0 ] && [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ] && [ "$BACKEND" = herdr ]; then
  control_lock="$STATE/.control-$ID.lock"
  if ! fm_lock_try_acquire "$control_lock"; then
    echo "error: another control action is already in progress for $ID" >&2
    exit 1
  fi
  SPAWN_CONTROL_LOCK=$control_lock
fi

META_WINDOW=$T
[ "$BACKEND" = orca ] && META_WINDOW=$W
SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
fm_lock_acquire_wait "$SPAWN_META_LOCK" || exit 1
SPAWN_META_LOCK_HELD=1
# The record is staged beside its target and published atomically, so an abort
# mid-write can never leave a truncated meta that teardown would read as a live
# task. A fresh spawn's published record is provisional until the backlog commit
# below; SPAWN_FRESH_COMMIT_PENDING makes the abort path roll it back.
if [ "$RELAUNCH" -eq 1 ]; then
  SPAWN_META_TMP="$STATE/.$ID.meta.relaunch.${BASHPID:-$$}"
else
  SPAWN_META_TMP="$STATE/.$ID.meta.spawn.${BASHPID:-$$}"
fi
# The pending-close check repeats under the meta lock that serializes this
# record against teardown: a close recorded between the preflight above and
# this lock is still refused before the record is written.
if [ -e "$STATE/$ID.backlog-close" ] || [ -L "$STATE/$ID.backlog-close" ]; then
  echo "error: task $ID has a pending authoritative backlog close at $STATE/$ID.backlog-close; finish or repair that close before dispatching a new worker" >&2
  exit 1
fi
{
  echo "window=$META_WINDOW"
  echo "endpoint_task_id=$ID"
  echo "worktree=$WT"
  echo "project=$PROJ_ABS"
  echo "harness=$HARNESS"
  echo "kind=$KIND"
  [ -z "$MODE" ] || echo "mode=$MODE"
  [ -z "$YOLO" ] || echo "yolo=$YOLO"
  echo "tasktmp=$TASK_TMP"
  echo "model=${MODEL:-default}"
  echo "effort=${EFFORT:-default}"
  echo "spawn_gen=$SPAWN_GEN"
  # Delivery identity survives a relaunch: fm-pr-check.sh is the only writer of
  # these records and a restarted worker cannot recreate them, so the done and
  # PR-ready gates would otherwise never be satisfiable after a restart.
  if [ "$RELAUNCH" -eq 1 ]; then
    for delivery_key in pr pr_head nm_run_id pipeline_sha256; do
      delivery_value=$(fm_meta_get "$RELAUNCH_META" "$delivery_key")
      [ -z "$delivery_value" ] || echo "$delivery_key=$delivery_value"
    done
    # The original dispatch's placement audit survives a restart too.
    for capacity_key in capacity_gate capacity_reading stay_local; do
      capacity_value=$(fm_meta_get "$RELAUNCH_META" "$capacity_key")
      [ -z "$capacity_value" ] || echo "$capacity_key=$capacity_value"
    done
  else
    [ -z "$CAPACITY_GATE" ] || echo "capacity_gate=$CAPACITY_GATE"
    [ -z "$CAPACITY_READING" ] || echo "capacity_reading=$CAPACITY_READING"
    [ "$STAY_LOCAL_SET" -eq 0 ] || echo "stay_local=$STAY_LOCAL"
  fi
  # The relaunch transaction id lets fm-control classify a post-publish
  # failure as "new record published" rather than "replacement never
  # launched"; only a relaunch under fm-control writes it.
  [ -z "${FM_CONTROL_RELAUNCH_TX:-}" ] || echo "control_relaunch_tx=$FM_CONTROL_RELAUNCH_TX"
  [ -z "${GROK_AUTH_DIR:-}" ] || echo "grok_turnend_dir=$GROK_AUTH_DIR"
  [ -z "${KIMI_AUTH_DIR:-}" ] || echo "kimi_turnend_dir=$KIMI_AUTH_DIR"
  [ -z "${DEVIN_AUTH_DIR:-}" ] || echo "devin_turnend_dir=$DEVIN_AUTH_DIR"
  if [ "$HARNESS" = omp ] && [ "$ALLOW_PROJECT_OMP_EXTENSIONS" -eq 1 ]; then
    echo "allow_project_omp_extensions=1"
  fi
  [ -z "$PREWALK_INTO" ] || echo "prewalk_into=$PREWALK_INTO"
  [ -z "$DISPATCH_SELECTION" ] || printf 'dispatch_selection=%s\n' "$DISPATCH_SELECTION"
  [ -z "$DISPATCH_OVERRIDE" ] || printf 'dispatch_override=%s\n' "$DISPATCH_OVERRIDE"
  if [ "$KIND" = secondmate ] && [ -n "$SECONDMATE_MODEL_SOURCE" ]; then
    echo "secondmate_model_source=$SECONDMATE_MODEL_SOURCE"
    [ "$SECONDMATE_MODEL_SOURCE" != fallback ] || echo "secondmate_fallback_reason=$SECONDMATE_FALLBACK_REASON"
  fi
  if [ "$KIND" != secondmate ] && [ -n "$CREW_MODEL_SOURCE" ]; then
    echo "crew_model_source=$CREW_MODEL_SOURCE"
    [ "$CREW_MODEL_SOURCE" != fallback ] || echo "crew_fallback_reason=$CREW_FALLBACK_REASON"
  fi
  [ -z "${BUSY_GEN:-}" ] || echo "busy_gen=$BUSY_GEN"
  if [ "$HARNESS" = omp ]; then
    echo "omp_bin=$OMP_BIN_CANON"
    echo "omp_bun=$OMP_BUN_CANON"
  fi
  if [ "$HERMES_LAUNCH_TEMPLATE" -eq 1 ]; then
    echo "hermes_bin=$HERMES_BIN"
    echo "hermes_home=$HERMES_HOME_DIR"
    echo "hermes_owner_token=$HERMES_OWNER_TOKEN"
    echo "hermes_session_file=$HERMES_SESSION_FILE"
    echo "hermes_started=$HERMES_STARTED"
  fi
  # Default-off writes no traceparent= line (meta stays byte-identical).
  # backend= is written only for a non-default (non-tmux) backend, so the
  # default path's meta stays byte-identical (absent backend= means tmux;
  # data/fm-backend-design-d7's P1 compatibility contract).
  [ "$BACKEND" = tmux ] || echo "backend=$BACKEND"
  if [ "$BACKEND" = herdr ]; then
    echo "herdr_session=$HERDR_SES"
    echo "herdr_workspace_id=$HERDR_WORKSPACE_ID"
    echo "herdr_tab_id=$HERDR_TAB_ID"
    echo "herdr_pane_id=$HERDR_PANE_ID"
  fi
  if [ "$BACKEND" = zellij ]; then
    echo "zellij_session=$ZELLIJ_SES"
    echo "zellij_tab_id=$ZELLIJ_TAB_ID"
    echo "zellij_pane_id=$ZELLIJ_PANE_ID"
  fi
  if [ "$BACKEND" = orca ]; then
    echo "orca_worktree_id=$ORCA_WORKTREE_ID"
    echo "terminal=$ORCA_TERMINAL"
  fi
  if [ "$BACKEND" = cmux ]; then
    echo "cmux_workspace_id=$CMUX_WORKSPACE_ID"
    echo "cmux_surface_id=$CMUX_SURFACE_ID"
  fi
  if [ "$KIND" = secondmate ]; then
    echo "home=$PROJ_ABS"
    echo "projects=$SECONDMATE_PROJECTS"
  fi
} > "$SPAWN_META_TMP" || {
  echo "error: task record for $ID could not be prepared at $SPAWN_META_TMP" >&2
  exit 1
}
if [ "$RELAUNCH" -eq 0 ]; then
  SPAWN_FRESH_COMMIT_PENDING=1
fi
if ! fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$STATE/$ID.meta" "task record" "$STATE"; then
  echo "error: task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
  exit 1
fi
SPAWN_META_TMP=
SPAWN_POOL_LEASE_ABORT=0
# The record is published, so a teardown's slot-ownership scan can now name this
# task. The Treehouse project lock is only needed across slot allocation through
# that publication.
if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
  fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
fi
if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ]; then
  SPAWN_TASK_SET_LOCK_HELD=0
  fm_lock_release "$SPAWN_TASK_SET_LOCK"
fi
[ "$BACKEND" = orca ] && ORCA_ABORT_CLEANUP=0
if [ "$HERMES_LAUNCH_TEMPLATE" -eq 1 ] && [ "$RELAUNCH" -eq 0 ]; then
  HERMES_ABORT_CLEANUP=1
fi
if [ "$HARNESS" = omp ]; then
  OMP_ABORT_CLEANUP=1
  PREWALK_ABORT_PHASE=none
fi

sq_brief=$(shell_quote "$BRIEF")
sq_turnend_signal=$(shell_quote "$TURNEND_SIGNAL")
sq_state=$(shell_quote "$STATE_REAL")
sq_task_id=$(shell_quote "$ID")
sq_spawn_gen=$(shell_quote "$SPAWN_GEN")
sq_piext=$(shell_quote "$STATE/$ID.pi-ext.ts")
sq_ompext=$(shell_quote "$STATE/$ID.omp-ext.ts")
sq_ompprimary=$(shell_quote "$OMP_PRIMARY_EXTENSION")
sq_ompworkeroverlay=$(shell_quote "$FM_ROOT/.omp/fm-worker-overlay.yml")
if [ "$OMP_LAUNCH_TEMPLATE" -eq 1 ] && [ -n "$OMP_BUN_LAUNCH_DIR" ]; then
  # The pane may be fish, so keep shell-specific lookup validation inside the
  # Bash-owned OMP command rather than asking the pane shell to parse it.
  case "${PATH-}" in
    *::*|:*|*:)
      echo "error: spawning env-shebang OMP requires a PATH without empty components" >&2
      exit 1
      ;;
  esac
  OMP_LAUNCH_PATH_GUARD="PATH=$(shell_quote "$OMP_BUN_LAUNCH_DIR${PATH:+:$PATH}"); export PATH; FM_OMP_BUN_LOOKUP=\$(command -v bun) || exit 1; FM_OMP_BUN_RESOLVED=\$(readlink -f \"\$FM_OMP_BUN_LOOKUP\" 2>/dev/null || node -e 'const { realpathSync } = require(\"node:fs\"); process.stdout.write(realpathSync(process.argv[1]));' \"\$FM_OMP_BUN_LOOKUP\") || exit 1; [ \"\$FM_OMP_BUN_RESOLVED\" = $(shell_quote "$OMP_BUN_CANON") ] || exit 1; "
fi
if [ "$OMP_LAUNCH_TEMPLATE" -eq 1 ] && [ "$HARNESS" = omp ] && [ -n "$OMP_BIN_CANON" ]; then
  # OMP_SKIP_SETUP is OMP's own non-interactive bypass for its first-run setup
  # scenes: a pane launch can never answer an interactive wizard, so a fresh
  # remote account would otherwise park before the agent ever binds.
  LAUNCH="OMP_SKIP_SETUP=1 FM_OMP_TASK_INBOX_DIR=$(shell_quote "$STATE_REAL/$ID.inbox") FM_OMP_TASK_DOORBELL_READY=$(shell_quote "$STATE_REAL/$ID.omp-doorbell-ready") FM_OMP_TASK_DOORBELL_FAILED=$(shell_quote "$STATE_REAL/$ID.omp-doorbell-failed") FM_OMP_BUN=$(shell_quote "$OMP_BUN_CANON") FM_OMP_BIN=$(shell_quote "$OMP_BIN_CANON") $LAUNCH"
fi
OMPRESUMEFLAG=
[ -z "$OMP_RESUME_FILE" ] || OMPRESUMEFLAG="--resume $(shell_quote "$OMP_RESUME_FILE") "
sq_piturnend=$(shell_quote "$PROJ_ABS/.pi/extensions/fm-primary-turnend-guard.ts")
sq_piwatch=$(shell_quote "$PROJ_ABS/.pi/extensions/fm-primary-pi-watch.ts")
sq_opinput=$(shell_quote "$FM_ROOT/bin/fm-operational-input.sh")
sq_hermes_worktree=$(shell_quote "$WT")
MODELFLAG=$(model_flag_for_harness "$HARNESS" "$MODEL" "$EFFORT")
EFFORTFLAG=$(effort_flag_for_harness "$HARNESS" "$EFFORT")
PREWALKFLAG=$(prewalk_flag_for_harness "$HARNESS" "$PREWALK_INTO" "$PREWALK_DISABLED" "$PREWALK_DISABLE_SUPPORTED")
HERMESRESUMEFLAG=
[ -z "$HERMES_RESUME_ID" ] || HERMESRESUMEFLAG="--resume $(shell_quote "$HERMES_RESUME_ID") "
LAUNCH=${LAUNCH//__MODELFLAG__/$MODELFLAG}
LAUNCH=${LAUNCH//__EFFORTFLAG__/$EFFORTFLAG}
LAUNCH=${LAUNCH//__PREWALKFLAG__/$PREWALKFLAG}
if [ "$HARNESS" = omp ]; then
  # shellcheck disable=SC2016
  # Placeholders __BRIEF__ and __OPINPUT__ are substituted after shell-quoting;
  # single quotes here keep the pane-side command literal. The launch message is
  # a single task-bearing instruction to read the original brief before working;
  # opted-in launches prepend the standalone `orchestrate` keyword.
  if [ "$ORCHESTRATE_BRIEF" -eq 1 ]; then
    OMP_MESSAGE='"$(printf '"'"'orchestrate\n\nRead the brief at %s and follow it exactly.'"'"' __BRIEF__ | __OPINPUT__ encode launch-brief)"'
  else
    OMP_MESSAGE='"$(printf '"'"'Read the brief at %s and follow it exactly.'"'"' __BRIEF__ | __OPINPUT__ encode launch-brief)"'
  fi
  LAUNCH=${LAUNCH//__OMPMESSAGE__/$OMP_MESSAGE}
fi
LAUNCH=${LAUNCH//__BRIEF__/$sq_brief}
LAUNCH=${LAUNCH//__TURNEND_SIGNAL__/$sq_turnend_signal}
LAUNCH=${LAUNCH//__STATE__/$sq_state}
LAUNCH=${LAUNCH//__TASK_ID__/$sq_task_id}
LAUNCH=${LAUNCH//__SPAWN_GEN__/$sq_spawn_gen}
LAUNCH=${LAUNCH//__PIEXT__/$sq_piext}
LAUNCH=${LAUNCH//__OMPEXT__/$sq_ompext}
LAUNCH=${LAUNCH//__OMPPRIMARY__/$sq_ompprimary}
LAUNCH=${LAUNCH//__OMPWORKEROVERLAY__/$sq_ompworkeroverlay}
LAUNCH=${LAUNCH//__OMPENV__/$OMP_LAUNCH_ENV}
LAUNCH=${LAUNCH//__OMPBIN__/$(shell_quote "$OMP_BIN_CANON")}
LAUNCH=${LAUNCH//__OMPSESSIONDIR__/$(shell_quote "$OMP_SESSION_DIR")}
LAUNCH=${LAUNCH//__OMPRESUMEFLAG__/$OMPRESUMEFLAG}
LAUNCH=${LAUNCH//__PITURNEND__/$sq_piturnend}
LAUNCH=${LAUNCH//__PIWATCH__/$sq_piwatch}
LAUNCH=${LAUNCH//__OPINPUT__/$sq_opinput}
LAUNCH=${LAUNCH//__DEVINCONFIG__/"$(shell_quote "$STATE_REAL/$ID.devin-config.json")"}
if [ "$HARNESS" = agy ] && [ "$RAW_LAUNCH" -eq 0 ]; then
  LAUNCH=${LAUNCH//__AGYSETTINGS__/"$(shell_quote "$AGY_SETTINGS_PATH")"}
  LAUNCH=${LAUNCH//__AGYBRIEF__/"$(shell_quote "$AGY_BRIEF_PATH")"}
  LAUNCH=${LAUNCH//__AGYBIN__/"$(shell_quote "$AGY_BIN")"}
fi
LAUNCH=${LAUNCH//__HERMESWORKTREE__/$sq_hermes_worktree}
LAUNCH=${LAUNCH//__HERMESRESUMEFLAG__/$HERMESRESUMEFLAG}
# Crewmate panes are created by a long-lived tmux/herdr daemon that does not
# inherit firstmate's current environment, so a bare `claude` in the pane falls
# back to the default ~/.claude store even when firstmate itself runs under a
# different CLAUDE_CONFIG_DIR (for example a work-vs-personal subscription split).
# Forward firstmate's own resolved store onto the claude launch so the crewmate
# uses the same credential/config firstmate is authenticated with. Only when set;
# an unset value is the single-store default and needs no prefix.
if [ "$HARNESS" = claude ] && [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
  LAUNCH="CLAUDE_CONFIG_DIR=$(shell_quote "$CLAUDE_CONFIG_DIR") $LAUNCH"
fi
if [ "$HARNESS" = claude ] && [ "${IS_SANDBOX:-}" = 1 ]; then
  LAUNCH="IS_SANDBOX=1 $LAUNCH"
fi
if [ "$HERMES_LAUNCH_TEMPLATE" -eq 1 ]; then
  LAUNCH="FM_HERMES_TASK_TOKEN=$(shell_quote "$HERMES_OWNER_TOKEN") HERMES_HOME=$(shell_quote "$HERMES_HOME_DIR") $LAUNCH"
fi
# A compute-managed secondmate carries safe broker coordinates to its descendants,
# and each OMP launch receives the workstation broker through a loopback-only
# reverse tunnel.
# The bearer stays in its mode-600 pod file until the pane shell expands this
# command substitution, so it never enters fm-spawn argv, metadata, output, or
# the literal launch text sent through the backend.
if [ -n "${FM_OMP_AUTH_BROKER_URL:-}" ] || [ -n "${FM_OMP_AUTH_BROKER_TOKEN_FILE:-}" ]; then
  [ -n "${FM_OMP_AUTH_BROKER_URL:-}" ] && [ -n "${FM_OMP_AUTH_BROKER_TOKEN_FILE:-}" ] \
    || { echo "error: OMP auth-broker URL and token file must be supplied together" >&2; exit 1; }
  case "$FM_OMP_AUTH_BROKER_URL" in
    http://127.0.0.1:[0-9]*|http://localhost:[0-9]*) ;;
    *) echo "error: OMP auth-broker URL must be a loopback HTTP endpoint" >&2; exit 1 ;;
  esac
  OMP_AUTH_BROKER_PORT=${FM_OMP_AUTH_BROKER_URL##*:}
  case "$OMP_AUTH_BROKER_PORT" in
    ''|*[!0-9]*) echo "error: OMP auth-broker URL has an invalid port" >&2; exit 1 ;;
  esac
  [ "$OMP_AUTH_BROKER_PORT" -ge 1 ] && [ "$OMP_AUTH_BROKER_PORT" -le 65535 ] \
    || { echo "error: OMP auth-broker URL has an invalid port" >&2; exit 1; }
  [ -f "$FM_OMP_AUTH_BROKER_TOKEN_FILE" ] && [ ! -L "$FM_OMP_AUTH_BROKER_TOKEN_FILE" ] \
    || { echo "error: OMP auth-broker token file is missing or unsafe" >&2; exit 1; }
  if [ "$(uname)" = Darwin ]; then
    OMP_AUTH_TOKEN_MODE=$(stat -f %Lp "$FM_OMP_AUTH_BROKER_TOKEN_FILE" 2>/dev/null || true)
  else
    OMP_AUTH_TOKEN_MODE=$(stat -c %a "$FM_OMP_AUTH_BROKER_TOKEN_FILE" 2>/dev/null || true)
  fi
  [ "$OMP_AUTH_TOKEN_MODE" = 600 ] \
    || { echo "error: OMP auth-broker token file must have mode 0600" >&2; exit 1; }
  OMP_AUTH_TOKEN_CHECK=$(cat "$FM_OMP_AUTH_BROKER_TOKEN_FILE") \
    || { echo "error: OMP auth-broker token file is unreadable" >&2; exit 1; }
  [ -n "$OMP_AUTH_TOKEN_CHECK" ] && [ "${#OMP_AUTH_TOKEN_CHECK}" -le 512 ] \
    || { echo "error: OMP auth-broker token is invalid" >&2; exit 1; }
  case "$OMP_AUTH_TOKEN_CHECK" in
    *[!A-Za-z0-9_-]*) echo "error: OMP auth-broker token is invalid" >&2; exit 1 ;;
  esac
  unset OMP_AUTH_BROKER_PORT OMP_AUTH_TOKEN_CHECK OMP_AUTH_TOKEN_MODE
  sq_omp_auth_url=$(shell_quote "$FM_OMP_AUTH_BROKER_URL")
  sq_omp_auth_token_file=$(shell_quote "$FM_OMP_AUTH_BROKER_TOKEN_FILE")
  if [ "$HARNESS" = omp ]; then
    LAUNCH="OMP_AUTH_BROKER_URL=$sq_omp_auth_url OMP_AUTH_BROKER_TOKEN=\"\$(cat $sq_omp_auth_token_file)\" FM_OMP_AUTH_BROKER_URL=$sq_omp_auth_url FM_OMP_AUTH_BROKER_TOKEN_FILE=$sq_omp_auth_token_file $LAUNCH"
  fi
  if [ "$HARNESS" = omp ] && {
    [ "$FM_OMP_AUTH_BROKER_TOKEN_FILE" = "${FM_BOAT_REMOTE_AUTH_DIR:-/home/user/.fm}/omp-auth-broker.token" ] \
      || [ -e "$(dirname "$FM_OMP_AUTH_BROKER_TOKEN_FILE")/boat-auth.marker" ] \
      || [ -L "$(dirname "$FM_OMP_AUTH_BROKER_TOKEN_FILE")/boat-auth.marker" ];
  }; then
    [ -f "$(dirname "$FM_OMP_AUTH_BROKER_TOKEN_FILE")/boat-auth.marker" ] \
      && [ ! -L "$(dirname "$FM_OMP_AUTH_BROKER_TOKEN_FILE")/boat-auth.marker" ] \
      || { echo "error: Boat OMP auth marker is missing or unsafe; restore the Boat credential lease before launching" >&2; exit 1; }
    LAUNCH="OMP_AUTH_BROKER_SNAPSHOT_TTL_MS=0 $LAUNCH"
  fi
fi
if [ "$KIND" = secondmate ]; then
  SPAWN_WORKER_FM_HOME=$PROJ_ABS
  sq_home=$(shell_quote "$PROJ_ABS")
  sq_primary_home=$(shell_quote "$FM_HOME")
  if [ "$HARNESS" = omp ]; then
    OMP_LAUNCH_ERROR="$TASK_TMP/omp-launch-error.$SPAWN_GEN.json"
    LAUNCH="FM_OMP_LAUNCH_ERROR=$(shell_quote "$OMP_LAUNCH_ERROR") FM_OMP_TASK_TURN_STARTED=$(shell_quote "$STATE_REAL/$ID.omp-started") FM_OMP_SESSION_POINTER=$(shell_quote "$OMP_SESSION_POINTER") $LAUNCH"
  fi
  if [ -n "${FM_OMP_AUTH_BROKER_URL:-}" ] && [ "$HARNESS" != omp ]; then
    LAUNCH="FM_OMP_AUTH_BROKER_URL=$sq_omp_auth_url FM_OMP_AUTH_BROKER_TOKEN_FILE=$sq_omp_auth_token_file $LAUNCH"
  fi
  case "$HARNESS" in
    claude) supervision_model=autoarm ;;
    *) supervision_model=persistent ;;
  esac
  # Deliver the primary's EFFECTIVE trace-context decision as a normalized on/off
  # literal (never the raw FM_TRACE_CONTEXT string) so a FM_TRACE_CONTEXT override
  # on the primary reaches the secondmate's OWN workers, not just the copied
  # config/trace-context file: otherwise off would not disable them and on would
  # not enable them across the launch boundary (bin/fm-trace-context-lib.sh header).
  # Reuse the single frozen decision from the carrier resolution above so the
  # injected carrier and this on/off snapshot are guaranteed to agree.
  LAUNCH="FM_ROOT_OVERRIDE= FM_STATE_OVERRIDE= FM_DATA_OVERRIDE= FM_PROJECTS_OVERRIDE= FM_CONFIG_OVERRIDE= FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=$sq_primary_home FM_HOME=$sq_home FM_TRACE_CONTEXT=$SPAWN_TRACE_EFFECTIVE FM_SUPERVISION_MODEL=$supervision_model $LAUNCH"
else
  SPAWN_WORKER_FM_HOME=$FM_HOME
  # Defense in depth for ordinary workers: an inherited FM_*_OVERRIDE set would
  # let worker-resident code (e.g. project extensions discovered by ambient
  # OMP loading) resolve the PRIMARY's operational directories and consent
  # files instead of the worker's own. Workers resolve their home from
  # FM_HOME, which is exported explicitly below and by the launch command;
  # only the override knobs are cleared.
  # FM_TASK_ID stamps the launch command's environment as an ordinary task
  # worker's. bin/fm-primary-scope-lib.sh treats it as the worker-identity
  # boundary: the harness and every subprocess it starts inherit it, so a
  # worktree still carrying a retired secondmate's marker can never make this
  # process look like a firstmate home.
  # The worker's hooks dir rides the launch environment through command-scope
  # git config (GIT_CONFIG_*), which outranks repo config but never touches it -
  # the working copy's files and its sibling worktrees carry no trace of it.
  # It is the agent-trailer strip layer, which chains the pre-push guard.
  if [ -n "$GIT_HOOKS_DIR" ]; then
    # Terminal servers need not inherit this process's command-scope config.
    # Carry the full block explicitly, then append the hooks dir so it wins.
    inherited_git_count=${GIT_CONFIG_COUNT:-0}
    case "$inherited_git_count" in
      *[!0-9]*) echo "error: invalid inherited GIT_CONFIG_COUNT" >&2; exit 1 ;;
    esac
    inherited_git_count=$((10#$inherited_git_count))
    git_config_env="GIT_CONFIG_COUNT=$((inherited_git_count + 1))"
    for ((git_config_i=0; git_config_i<inherited_git_count; git_config_i++)); do
      git_config_key="GIT_CONFIG_KEY_$git_config_i"
      git_config_value="GIT_CONFIG_VALUE_$git_config_i"
      git_config_env="$git_config_env $git_config_key=$(shell_quote "${!git_config_key}") $git_config_value=$(shell_quote "${!git_config_value}")"
    done
    LAUNCH="$git_config_env GIT_CONFIG_KEY_$inherited_git_count=core.hooksPath GIT_CONFIG_VALUE_$inherited_git_count=$(shell_quote "$GIT_HOOKS_DIR") $LAUNCH"
  fi
  # The No-Mistakes PR guard rides the launch command the same way: its dir
  # leads PATH and FM_NM_PR_GUARD=1 arms it. "$PATH" resolves inside the staged
  # launch script's shell, so the pane's own PATH stays behind the guard dir
  # instead of freezing the primary's PATH at spawn time.
  if [ -n "$NM_PR_GUARD_DIR" ]; then
    LAUNCH="PATH=$(shell_quote "$NM_PR_GUARD_DIR"):\"\$PATH\" FM_NM_PR_GUARD=1 $LAUNCH"
  fi
  LAUNCH="FM_TASK_ID=$sq_task_id FM_ROOT_OVERRIDE= FM_STATE_OVERRIDE= FM_DATA_OVERRIDE= FM_PROJECTS_OVERRIDE= FM_CONFIG_OVERRIDE= $LAUNCH"
fi
# Every launch, secondmate included, also carries the absolute path of this
# task's steering inbox, so the constant doorbell line (bin/fm-task-inbox-lib.sh)
# can name "$FM_TASK_INBOX" instead of a path that grows with the home's depth.
# It is an environment prefix like FM_TASK_ID above, resolved from the physical
# state dir the inbox is written under.
LAUNCH="FM_TASK_INBOX=$(shell_quote "$STATE_REAL/$ID.inbox") $LAUNCH"
# A pane-typed Treehouse acquisition replaced the proven parent shell with a
# fresh nested shell after the early probe: re-prove execution before the
# first nested-shell byte (GOTMPDIR export or the launch itself). A nested rc
# that blocks on a key prompt would otherwise sacrifice that byte the same
# way the parent rc could.
if [ "$SPAWN_TYPED_TREEHOUSE" -eq 1 ]; then
  spawn_probe_launch_execution "$T" "$W"
fi
# tmux-like backends configure the persistent pane shell before launch. Herdr
# instead binds both values to the one atomic `pane run` command: acceptance of
# a separate setup command would not prove that the shell executed it.
HERDR_LAUNCH_ENV=
if [ "$BACKEND" = herdr ]; then
  HERDR_LAUNCH_ENV="GOTMPDIR=$(shell_quote "$TASK_TMP/gotmp") "
else
  if ! spawn_send_text_line "$T" "export GOTMPDIR=$TASK_TMP/gotmp"; then
    echo "error: GOTMPDIR export could not be submitted safely for $W" >&2
    exit 1
  fi
fi
# Export FM_HOME on the same pre-launch channel as GOTMPDIR so a worker window
# never inherits another home's FM_HOME from a shared tmux session or a
# pane-owning daemon environment. Ship and scout panes get the launching home;
# a secondmate pane gets its own. Herdr binds the value to its atomic launch
# command instead, because it accepts no separate setup command.
if [ "$BACKEND" = herdr ]; then
  HERDR_LAUNCH_ENV="${HERDR_LAUNCH_ENV}FM_HOME=$(shell_quote "$SPAWN_WORKER_FM_HOME") "
else
  if ! spawn_send_text_line "$T" "export FM_HOME=$(shell_quote "$SPAWN_WORKER_FM_HOME")"; then
    echo "error: FM_HOME export could not be submitted safely for $W" >&2
    exit 1
  fi
fi
# OMP's compact adviser takes no product action for a process whose
# COMPACT_ADVISER_DISABLE is truthy (.omp/extensions/lib/compact-adviser/disable.ts
# owns the switch contract). Unattended OMP workers must never run it, so the
# switch rides the same pre-launch channel as GOTMPDIR for a persistent pane
# shell, and Herdr's atomic launch environment where no setup command exists.
# Only OMP ship and scout launches receive it; other harnesses, the captain's
# primary session, and a secondmate's own primary are untouched.
if [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
  if [ "$BACKEND" = herdr ]; then
    HERDR_LAUNCH_ENV="${HERDR_LAUNCH_ENV}COMPACT_ADVISER_DISABLE=1 "
  elif ! spawn_send_text_line "$T" "export COMPACT_ADVISER_DISABLE=1"; then
    echo "error: COMPACT_ADVISER_DISABLE export could not be submitted safely for $W" >&2
    exit 1
  fi
fi
# Send through the exact channel that already ships GOTMPDIR, so every backend
# and harness - ship, scout, and secondmate - gets it before launch. Skipped
# entirely when trace context is off.
if [ -n "$SPAWN_TRACEPARENT" ]; then
  if [ "$BACKEND" = herdr ]; then
    HERDR_LAUNCH_ENV="${HERDR_LAUNCH_ENV}TRACEPARENT=$(shell_quote "$SPAWN_TRACEPARENT") "
    if ! echo "traceparent=$SPAWN_TRACEPARENT" >> "$STATE/$ID.meta"; then
      HERDR_LAUNCH_ENV=
      LAUNCH="unset TRACEPARENT; GOTMPDIR=$(shell_quote "$TASK_TMP/gotmp") FM_HOME=$(shell_quote "$SPAWN_WORKER_FM_HOME") $LAUNCH"
    fi
  elif spawn_send_text_line "$T" "export TRACEPARENT=$SPAWN_TRACEPARENT"; then
    if ! echo "traceparent=$SPAWN_TRACEPARENT" >> "$STATE/$ID.meta"; then
      LAUNCH="unset TRACEPARENT; $LAUNCH"
    fi
  else
    TRACE_SEND_STATUS=$?
    if [ "$TRACE_SEND_STATUS" -eq 2 ]; then
      echo "error: trace-context export could not be submitted safely for $W; refusing to append the launch command" >&2
      exit 1
    fi
  fi
fi
sleep 0.3
[ "$BACKEND" != herdr ] || LAUNCH="$HERDR_LAUNCH_ENV$LAUNCH"
[ -z "$OMP_LAUNCH_PATH_GUARD" ] || LAUNCH="$OMP_LAUNCH_PATH_GUARD$LAUNCH"
# A pane-owning daemon does not inherit this process's environment, so a ship
# or scout resolves its home explicitly: without this its bin/*.sh scripts fall
# back to their own code root as the home. The export leads the assembled
# command, after every backend and OMP prefix, so it also covers a backend that
# binds its environment to the launch itself (herdr) instead of a pane shell.
# A secondmate receives its own home in the FM_HOME assignment above.
if [ "$KIND" != secondmate ]; then
  LAUNCH="export FM_HOME=$(shell_quote "$FM_HOME"); $LAUNCH"
fi
# The compact-adviser switch leads the staged script for an OMP worker, after
# every backend, OMP, and home prefix, so the launched process starts with it
# even from a pane whose pre-launch export never landed. An export statement
# rather than a command-prefix assignment keeps it in force across a raw
# compound launch expression too.
if [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; then
  LAUNCH="export COMPACT_ADVISER_DISABLE=1; $LAUNCH"
fi
# The full launch is staged to a private script and typed as a short
# /bin/bash invocation below, so no shell-quoted wrapper is needed here.
# exec already sits at each template's executable (launch_template), which is
# the only point where the executable is syntactically first: prefixing exec
# onto the assembled LAUNCH would yield "exec VAR=..." and fail.
if [ "$RELAUNCH" -eq 1 ] && { [ "$HARNESS" = omp ] || [ "$RELAUNCH_SWITCH_COORD" -eq 1 ]; }; then
  # Generation reconciliation: every request.* receipt and model-switch.* file
  # under the doorbell requests dir was written for the PRIOR incarnation's
  # doorbell and extension. The doorbell only reconciles
  # .ambiguous/.awaiting-turn on activate, so a
  # surviving .acked/.delivered/.unproven tombstone would suppress the
  # replacement worker's doorbell for the same still-unhandled record - the
  # exact delivered-no-turn stall this relaunch recovers from. This runs only
  # here, after every refusal gate above has passed and immediately before
  # the replacement launch is submitted, so a refused relaunch never deletes
  # the prior generation's receipts; the inbox records themselves live under
  # state/<id>.inbox and are untouched.
  OMP_REQUESTS_DIR="$STATE/$ID.omp-doorbell-ready.requests"
  if [ -d "$OMP_REQUESTS_DIR" ] && [ ! -L "$OMP_REQUESTS_DIR" ]; then
    for request_artifact in "$OMP_REQUESTS_DIR"/request.* "$OMP_REQUESTS_DIR"/model-switch.*; do
      [ -e "$request_artifact" ] || [ -L "$request_artifact" ] || continue
      case "${request_artifact##*/}" in request.*) [ "$HARNESS" = omp ] || continue ;; esac
      if [ -L "$request_artifact" ] || [ ! -f "$request_artifact" ]; then
        echo "error: refusing OMP relaunch through unsafe request entry: $request_artifact" >&2
        exit 1
      fi
      rm -f "$request_artifact" || {
        echo "error: refusing OMP relaunch because a stale doorbell receipt could not be retired: $request_artifact" >&2
        exit 1
      }
    done
  fi
fi
# (spawn_probe_launch_execution is defined beside the spawn_send_* primitives
# above, since the early prove-execution call runs long before this block.)
# Stage the full launch as a private 0700 script and type only its short
# /bin/bash invocation. A directly typed 1.2-1.6 KB OMP launch exceeds
# macOS's 1024-byte canonical-mode line limit whenever it lands before the
# line editor is up, and the tail (with its submitting Enter) is discarded.
# The pane shell never parses the command itself, so a fish pane cannot
# misread the POSIX assignments every launch carries. The script's final
# agent command uses exec, so no bash parent survives and the foreground
# process shape stays identical to a typed launch.
spawn_write_launch_script() {  # <command> -> prints typed line
  local script typed
  script=$(fm_pane_launch_write_script "$TASK_TMP" "$1") || {
    echo "error: launch script could not be staged privately for $W" >&2
    exit 1
  }
  chmod 700 "$script" || {
    echo "error: launch script could not be secured for $W" >&2
    exit 1
  }
  case "$script" in "$TASK_TMP"/*) ;; *) echo "error: launch script escaped the task temp dir for $W" >&2; exit 1 ;; esac
  typed=$(fm_pane_launch_typed_line "$script") || {
    echo "error: launch script path is not safely typable for $W" >&2
    exit 1
  }
  [ "${#typed}" -le 512 ] || {
    echo "error: typed launch line exceeds the 512-byte pane-typing bound for $W" >&2
    exit 1
  }
  printf '%s' "$typed"
}
LAUNCH_TYPED=$(spawn_write_launch_script "$LAUNCH") || exit 1
SPAWN_LAUNCH_SENT=1
if [ "$HARNESS" = agy ] && [ "$RAW_LAUNCH" -eq 0 ]; then
  AGY_LAUNCH_PENDING=1
fi
if [ "$BACKEND" = herdr ]; then
  spawn_send_text_line "$T" "$LAUNCH_TYPED" || {
    echo "error: Herdr launch pane did not reach a proven idle shell; refusing to submit $HARNESS" >&2
    exit 1
  }
else
  spawn_send_literal "$T" "$LAUNCH_TYPED"
  sleep 0.3
  spawn_send_key "$T" Enter
fi
if [ "$BACKEND" = herdr ]; then
  if [ "$RELAUNCH_SWITCH_COORD" -eq 1 ] || { [ "$RELAUNCH" -eq 0 ] && [ "$HARNESS" = omp ] && [ "$KIND" != secondmate ]; }; then
    fm_backend_herdr_report_agent_label_ordered "$T" "$HARNESS" "$MODEL" "$EFFORT"
  else
    fm_backend_herdr_report_agent_label "$T" "$HARNESS" "$MODEL" "$EFFORT"
  fi
fi
if [ "${HERDR_PROJECTED:-0}" -eq 1 ]; then
  HERDR_PROJECTION_ABORT_CLEANUP=0
  spawn_herdr_presentation_order_lock_release
fi
if [ "$HARNESS" = omp ] && [ "$OMP_LAUNCH_TEMPLATE" -eq 1 ]; then
  OMP_ACK_INTERVAL=${FM_OMP_LAUNCH_ACK_INTERVAL:-0.5}
  OMP_ACKED=0
  OMP_DOORBELL_ACK_POLLS=${FM_OMP_DOORBELL_ACK_POLLS:-40}
  OMP_DOORBELL_ACKED=0
  for _ in $(seq 1 "$OMP_DOORBELL_ACK_POLLS"); do
    if [ -f "$OMP_DOORBELL_READY" ]; then
      OMP_DOORBELL_ACKED=1
      break
    fi
    [ -f "$OMP_DOORBELL_FAILED" ] && break
    sleep "$OMP_ACK_INTERVAL"
  done
  if [ "$OMP_DOORBELL_ACKED" -ne 1 ]; then
    OMP_DOORBELL_DETAIL="the worker extension did not activate its inbox doorbell"
    if [ -f "$OMP_DOORBELL_FAILED" ]; then
      OMP_DOORBELL_DETAIL="doorbell activation failed: $(head -n 1 "$OMP_DOORBELL_FAILED" 2>/dev/null || printf 'unreadable journal') (journal: $OMP_DOORBELL_FAILED)"
    fi
    # Name the setup bypass only when an OMP process was actually observed in
    # the pane: successful probe and submission do not prove OMP started or
    # stayed alive. Without observed OMP identity, include the pane tail
    # without speculating about a setup wizard.
    OMP_DOORBELL_TAIL=$(fm_pane_launch_tail "$BACKEND" "$T" 15 "$W")
    # Name the setup bypass only on OMP-specific observed identity (not
    # any live agent): see fm_pane_launch_omp_observed in
    # bin/fm-pane-launch-lib.sh. A live non-OMP agent must not trigger
    # the OMP setup hint.
    OMP_SETUP_HINT=
    if fm_pane_launch_omp_observed "$BACKEND" "$T" "$STATE/$ID.meta" 2>/dev/null; then
      OMP_SETUP_HINT="; OMP_SKIP_SETUP=1 may not have been honored and an interactive setup wizard may be blocking"
    fi
    printf 'failed: OMP inbox doorbell marker %s never appeared; %s%s; pane %s tail:\n%s\n' "$OMP_DOORBELL_READY" "$OMP_DOORBELL_DETAIL" "$OMP_SETUP_HINT" "$T" "$OMP_DOORBELL_TAIL" >> "$STATE/$ID.status"
    echo "error: OMP inbox doorbell marker $OMP_DOORBELL_READY never appeared; $OMP_DOORBELL_DETAIL$OMP_SETUP_HINT; pane $T tail: $OMP_DOORBELL_TAIL; cleaning the owned launch" >&2
    exit 1
  fi
  if [ "$KIND" = secondmate ]; then
    OMP_ACK_POLLS=${FM_OMP_SECONDMATE_ACK_POLLS:-120}
    OMP_PRIMARY_VERSION=$(fm_primary_watch_version "$OMP_PRIMARY_EXTENSION" "$PROJ_ABS" 2>/dev/null || true)
    for _ in $(seq 1 "$OMP_ACK_POLLS"); do
      OMP_MARKER_VERSION=
      OMP_MARKER_PID=
      OMP_MARKER_BUN=
      OMP_MARKER_BIN=
      if fm_omp_primary_marker_read "$OMP_PRIMARY_MARKER"; then
        OMP_MARKER_VERSION=$FM_OMP_MARKER_VERSION
        OMP_MARKER_PID=$FM_OMP_MARKER_PID
        OMP_MARKER_BUN=$FM_OMP_MARKER_BUN
        OMP_MARKER_BIN=$FM_OMP_MARKER_BIN
      fi
      OMP_LOCK_PID=$(cat "$PROJ_ABS/state/.lock" 2>/dev/null || true)
      OMP_ACK_SESSION=$(cat "$OMP_SESSION_POINTER" 2>/dev/null || true)
      OMP_ACK_SESSION_OK=0
      OMP_ACK_PID_OK=0
      OMP_ACK_POINTER_BYTES_OK=0
      if [ -f "$OMP_SESSION_POINTER" ] && [ ! -L "$OMP_SESSION_POINTER" ] \
         && [ "$(wc -l < "$OMP_SESSION_POINTER" | tr -d '[:space:]')" = 1 ] \
         && [ "$(tail -c 1 "$OMP_SESSION_POINTER" | od -An -tuC | tr -d '[:space:]')" = 10 ]; then
        OMP_ACK_POINTER_BYTES_OK=1
      fi
      case "$OMP_MARKER_PID" in
        ''|*[!0-9]*|0*|1) ;;
        *) OMP_ACK_PID_OK=1 ;;
      esac
      case "$OMP_ACK_SESSION" in
        "$OMP_SESSION_DIR"/*.jsonl)
          OMP_ACK_PARENT=$(cd "$(dirname "$OMP_ACK_SESSION")" 2>/dev/null && pwd -P || true)
          [ "$OMP_ACK_PARENT" != "$OMP_SESSION_DIR" ] || [ -L "$OMP_ACK_SESSION" ] || [ ! -f "$OMP_ACK_SESSION" ] || OMP_ACK_SESSION_OK=1
          ;;
      esac
      # Preserve every predicate's result before abort cleanup retires the
      # failed generation's marker and lock. All checks must still pass.
      OMP_BINDING_FAILURES=()
      [ "$OMP_ACK_SESSION_OK" -eq 1 ] || OMP_BINDING_FAILURES+=("OMP_ACK_SESSION_OK=0 (pointer=$OMP_SESSION_POINTER session=$OMP_ACK_SESSION expected direct ordinary child of $OMP_SESSION_DIR; let OMP persist its session)")
      [ "$OMP_ACK_PID_OK" -eq 1 ] || OMP_BINDING_FAILURES+=("OMP_ACK_PID_OK=0 (marker_pid=$OMP_MARKER_PID; restore the primary adapter's valid process marker)")
      [ "$OMP_ACK_POINTER_BYTES_OK" -eq 1 ] || OMP_BINDING_FAILURES+=("OMP_ACK_POINTER_BYTES_OK=0 (pointer=$OMP_SESSION_POINTER; require one newline-terminated line in an ordinary file)")
      [ -n "$OMP_PRIMARY_VERSION" ] || OMP_BINDING_FAILURES+=("OMP_PRIMARY_VERSION is empty (extension=$OMP_PRIMARY_EXTENSION root=$PROJ_ABS; restore its hash closure and SHA-256 utility)")
      [ "$OMP_MARKER_VERSION" = "$OMP_PRIMARY_VERSION" ] || OMP_BINDING_FAILURES+=("OMP_MARKER_VERSION mismatch (loaded=$OMP_MARKER_VERSION expected=$OMP_PRIMARY_VERSION; reload the matching primary adapter closure)")
      [ "$OMP_MARKER_BUN" = "$OMP_BUN_CANON" ] || OMP_BINDING_FAILURES+=("OMP_MARKER_BUN mismatch (loaded=$OMP_MARKER_BUN expected=$OMP_BUN_CANON; launch the selected Bun executable)")
      [ "$OMP_MARKER_BIN" = "$OMP_BIN_CANON" ] || OMP_BINDING_FAILURES+=("OMP_MARKER_BIN mismatch (loaded=$OMP_MARKER_BIN expected=$OMP_BIN_CANON; launch the selected OMP executable)")
      [ "$OMP_MARKER_PID" = "$OMP_LOCK_PID" ] || OMP_BINDING_FAILURES+=("OMP_MARKER_PID != OMP_LOCK_PID (marker_pid=$OMP_MARKER_PID lock_pid=$OMP_LOCK_PID lock=$PROJ_ABS/state/.lock; run session start in this secondmate home to acquire its own lock)")
      if [ -z "$OMP_MARKER_PID" ] || ! kill -0 "$OMP_MARKER_PID" 2>/dev/null; then
        OMP_BINDING_FAILURES+=("OMP_MARKER_PID is not live (pid=$OMP_MARKER_PID; inspect the OMP process exit)")
      fi
      OMP_ACK_BACKEND_STATE=$(fm_backend_agent_state "$BACKEND" "$T" "$STATE/$ID.meta" 2>/dev/null || true)
      [ "$OMP_ACK_BACKEND_STATE" = alive ] || OMP_BINDING_FAILURES+=("backend alive predicate failed (backend=$BACKEND endpoint=$T state=$OMP_ACK_BACKEND_STATE; restore the owned OMP endpoint)")
      if [ "${#OMP_BINDING_FAILURES[@]}" -eq 0 ]; then
        OMP_ACKED=1
        break
      fi
      sleep "$OMP_ACK_INTERVAL"
    done
    if [ "$OMP_ACKED" -ne 1 ]; then
      OMP_BINDING_DETAIL=$(printf '%s; ' "${OMP_BINDING_FAILURES[@]}")
      OMP_SECONDMATE_TAIL=$(fm_pane_launch_tail "$BACKEND" "$T" 15 "$W")
      OMP_LAUNCH_FAILURE="OMP secondmate primary integration and durable session did not bind to its live session lock"
      # The native adapter journals only this launch's fresh assistant errors.
      # Bind the journal to the loaded process before preferring provider
      # evidence over the downstream missing session-lock symptom.
      OMP_PROVIDER_ERROR=$(node -e '
        const fs = require("node:fs");
        try {
          const stat = fs.lstatSync(process.argv[1]);
          if (!stat.isFile() || stat.isSymbolicLink() || stat.uid !== process.getuid()) process.exit(1);
          const value = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
          if (value.version !== 1 || !Number.isSafeInteger(value.pid) || value.pid <= 1 ||
              String(value.pid) !== process.argv[2] || typeof value.errorMessage !== "string" || !value.errorMessage.trim()) process.exit(1);
          const quota = /429|rate.?limit|usage.?limit|quota|resource.?exhausted/i.test(value.errorMessage);
          console.log((quota ? "provider/quota exhaustion" : "provider request failure") + ": " + JSON.stringify(value.errorMessage));
        } catch { process.exit(1); }
      ' "$OMP_LAUNCH_ERROR" "$OMP_MARKER_PID" 2>/dev/null || true)
      if [ -n "$OMP_PROVIDER_ERROR" ]; then
        OMP_LAUNCH_FAILURE="OMP secondmate could not complete session startup: $OMP_PROVIDER_ERROR; restore provider headroom or select an available provider before relaunching"
      fi
      printf 'failed: %s; unmet: %s; pane %s tail:\n%s\n' "$OMP_LAUNCH_FAILURE" "$OMP_BINDING_DETAIL" "$T" "$OMP_SECONDMATE_TAIL" >> "$STATE/$ID.status"
      echo "error: $OMP_LAUNCH_FAILURE; unmet: $OMP_BINDING_DETAIL; pane $T tail: $OMP_SECONDMATE_TAIL; stopping only the owned endpoint and preserving the persistent home" >&2
      exit 1
    fi
  else
    OMP_ACK_POLLS=${FM_OMP_LAUNCH_ACK_POLLS:-60}
    for _ in $(seq 1 "$OMP_ACK_POLLS"); do
      if [ -f "$OMP_STARTED" ]; then
        OMP_ACKED=1
        break
      fi
      sleep "$OMP_ACK_INTERVAL"
    done
    if [ "$OMP_ACKED" -ne 1 ]; then
      printf 'failed: OMP initial instruction was not acknowledged by a turn_start event\n' >> "$STATE/$ID.status"
      echo "error: OMP initial instruction was not acknowledged by a turn_start event; cleaning the owned launch" >&2
      exit 1
    fi
  fi
  OMP_ABORT_CLEANUP=0
fi
if [ "$HERMES_LAUNCH_TEMPLATE" -eq 1 ]; then
  HERMES_FAIL_HINT="inspect window $T"
  [ "$HERMES_ABORT_CLEANUP" = 1 ] && HERMES_FAIL_HINT="stopping window $T; the cleanup outcome follows"
  if ! hermes_wait_for_ready; then
    printf 'failed: Hermes persistent TUI did not reach its verified ready composer\n' >> "$STATE/$ID.status"
    echo "error: Hermes persistent TUI did not reach its verified ready composer; $HERMES_FAIL_HINT" >&2
    exit 1
  fi
  case "$EFFORT" in
    low|medium|high|xhigh|max)
      if ! hermes_submit_setup "/reasoning $EFFORT" 1.2 \
        || ! hermes_wait_for_reasoning "$EFFORT"; then
        printf 'failed: Hermes persistent TUI did not apply its session-scoped reasoning effort\n' >> "$STATE/$ID.status"
        echo "error: Hermes persistent TUI did not apply reasoning=$EFFORT; $HERMES_FAIL_HINT" >&2
        exit 1
      fi
      ;;
  esac
  if [ -n "$HERMES_RESUME_ID" ]; then
    HERMES_POINTER="Resume the task from the brief at $BRIEF_REAL using the restored session context, and continue until the brief's completion gate."
  else
    HERMES_POINTER="Read the brief at $BRIEF_REAL and follow it exactly."
  fi
  rm -f -- "$TURNEND"
  if ! hermes_submit_setup "$HERMES_POINTER" 0.3; then
    printf 'failed: Hermes persistent TUI brief pointer could not be submitted\n' >> "$STATE/$ID.status"
    echo "error: Hermes persistent TUI brief pointer could not be submitted; $HERMES_FAIL_HINT" >&2
    exit 1
  fi
  HERMES_ACK_POLLS=${FM_HERMES_LAUNCH_ACK_POLLS:-120}
  HERMES_ACK_INTERVAL=${FM_HERMES_LAUNCH_ACK_INTERVAL:-0.5}
  HERMES_ACKED=0
  for _ in $(seq 1 "$HERMES_ACK_POLLS"); do
    if [ -s "$HERMES_SESSION_FILE" ] && [ -f "$HERMES_STARTED" ] \
      && [ "$(wc -l < "$HERMES_SESSION_FILE" 2>/dev/null | tr -d '[:space:]')" = 1 ]; then
      HERMES_SESSION_ID=$(cat "$HERMES_SESSION_FILE" 2>/dev/null || true)
      case "$HERMES_SESSION_ID" in
        ''|*[!A-Za-z0-9._:-]*) ;;
        *) HERMES_ACKED=1; break ;;
      esac
    fi
    sleep "$HERMES_ACK_INTERVAL"
  done
  if [ "$HERMES_ACKED" -ne 1 ]; then
    printf 'failed: Hermes persistent TUI initial instruction did not publish a resumable session through its lifecycle bridge\n' >> "$STATE/$ID.status"
    echo "error: Hermes persistent TUI initial instruction did not publish a resumable session through its lifecycle bridge; $HERMES_FAIL_HINT" >&2
    exit 1
  fi
fi
if [ "$HARNESS" = kimi ]; then
  if ! kimi_wait_for_ready; then
    kimi_spawn_fail "kimi did not show a verified ready signal before brief delivery"
    exit 1
  fi
  KIMI_POINTER="Read the brief at $BRIEF_REAL and follow it exactly."
  KIMI_SUBMIT_RETRIES=${FM_KIMI_SUBMIT_RETRIES:-3}
  KIMI_SUBMIT_SLEEP=${FM_KIMI_SUBMIT_SLEEP:-${FM_KIMI_POLL_INTERVAL:-0.5}}
  KIMI_SUBMIT_SETTLE=${FM_KIMI_SUBMIT_SETTLE:-0}
  KIMI_SUBMIT_VERDICT=$(fm_backend_send_text_submit \
    "$BACKEND" "$T" "$KIMI_POINTER" "$KIMI_SUBMIT_RETRIES" \
    "$KIMI_SUBMIT_SLEEP" "$KIMI_SUBMIT_SETTLE" "$W") || {
    kimi_spawn_fail "kimi brief pointer could not be submitted"
    exit 1
  }
  if [ "$KIMI_SUBMIT_VERDICT" = send-failed ]; then
    kimi_spawn_fail "kimi brief pointer could not be submitted"
    exit 1
  fi
  if ! kimi_wait_for_delivery; then
    kimi_spawn_fail "kimi brief pointer delivery was not confirmed"
    exit 1
  fi
fi
if [ "$HARNESS" = agy ] && [ "$RAW_LAUNCH" -eq 0 ]; then
  if ! agy_wait_for_lifecycle; then
    AGY_ABORT_DETAIL=$(agy_launch_failure_detail)
    exit 1
  fi
fi
if [ "$KIND" = secondmate ] && [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
  if ! fm_config_reread_discard_pending "$PROJ_ABS" "$ID" "$FM_HOME"; then
    if fm_config_reread_quarantine_pending "$PROJ_ABS" "$ID" "$FM_HOME"; then
      echo "CONFIG_REREAD: secondmate $ID: quarantined pre-relaunch generations after cleanup failure (destination=$PROJ_ABS/state/.fm-inherited-config-reread-quarantine source=$FM_HOME/state/.fm-inherited-config-reread-quarantine)" >&2
    else
      echo "CONFIG_REREAD: secondmate $ID: cleanup failed; pre-relaunch generations were force-cleared where possible (destination=$PROJ_ABS source=$FM_HOME)" >&2
    fi
  fi
fi

# Fuse the backlog In-flight transition into the publication that created the
# record (bin/fm-backlog-transition-lib.sh owns the invariant). It runs under
# this task's own meta lock, so a steer or teardown racing the same id stays
# serialized exactly as before, and it is deferred to this final commit point so
# every earlier launch-delivery failure remains unwindable.
spawn_commit_backlog_transition() {
  [ "$BACKLOG_TRANSITION" = 1 ] || return 0
  fm_backlog_atomic_transition dispatch "$STATE/$ID.meta" "$DATA" "$ID" "$STATE"
}


# The deferred-signal exit path's preservation report. A claim about preserved
# state is only trustworthy if that state is read back after the commit, so
# this re-reads the paired record and the backlog row under the same per-task
# lock as the commit, repairs a row the commit believed it moved, and sets
# SPAWN_PRESERVED_CLAIM to exactly what was verified or attempted - never
# intent phrased as outcome.
spawn_report_preserved_state() {
  local repair_error=
  if ! fm_backlog_record_present "$STATE/$ID.meta" "task record" "$STATE"; then
    SPAWN_PRESERVED_CLAIM="preservation could not be verified: its paired task record is missing; close out its backlog item by hand"
    return 1
  fi
  if ! fm_backlog_row_probe "$DATA" "$ID"; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item was not found; close out its paired task record by hand"
    else
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item state is unreadable (${FM_BACKLOG_ROW_ERROR:-no error recorded}); close out its paired task record and backlog item by hand"
    fi
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ]; then
    SPAWN_PRESERVED_CLAIM="verified preserved: its paired task record is present and its backlog item is In flight"
    return 0
  fi
  # The commit reported success, but the row does not read back In flight:
  # move it now under the same lock and verify the result before naming it.
  fm_backlog_start "$DATA" "$ID" || repair_error=$FM_BACKLOG_TRANSITION_ERROR
  if [ -z "$repair_error" ] &&
    fm_backlog_row_probe "$DATA" "$ID" &&
    [ "$FM_BACKLOG_ROW_STATE" = "in_flight no no" ]; then
    SPAWN_PRESERVED_CLAIM="its backlog item did not read back In flight after the commit; it was moved to In flight now and verified, together with its paired task record"
    return 0
  fi
  SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item reads ${FM_BACKLOG_ROW_STATE:-unreadable}${repair_error:+, and moving it to In flight failed ($repair_error)}; close out its paired task record and backlog item by hand"
  return 1
}

# This is the commit point: all endpoint and harness delivery that can reject
# the spawn has succeeded. Transition the row while holding the same per-task
# lock as metadata publication, then and only then report success. Signals are
# deferred across the commit so an interruption cannot split the record from
# its row without the exit path reporting exactly what was preserved.
SPAWN_DEFERRED_SIGNAL=
if [ "$BACKLOG_TRANSITION" = 1 ]; then
  trap 'SPAWN_DEFERRED_SIGNAL=HUP' HUP
  trap 'SPAWN_DEFERRED_SIGNAL=INT' INT
  trap 'SPAWN_DEFERRED_SIGNAL=TERM' TERM
fi
SPAWN_BACKLOG_COMMIT_STATUS=0
# Both the commit and its preservation read-back run under this task's meta
# lock, so an unresponsive tasks-axi there would hold the lock - and every
# lifecycle operation waiting on it - open ended, with even the deferred
# signals parked in a trap. Bound each invocation
# (bin/fm-backlog-transition-lib.sh's fm_tasks_axi): a timed-out call fails
# through the ordinary error plumbing, and the interrupted exit path reports
# it as the reason the preservation could not be verified.
FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30}
if spawn_commit_backlog_transition; then
  :
else
  SPAWN_BACKLOG_COMMIT_STATUS=$?
  if spawn_commit_backlog_transition; then
    SPAWN_BACKLOG_COMMIT_STATUS=0
  fi
fi
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -eq 0 ]; then
  # The provisional record is now committed: the abort path must not roll it
  # back, and teardown owns it from here.
  SPAWN_FRESH_COMMIT_PENDING=0
  HERMES_ABORT_CLEANUP=0
  AGY_LAUNCH_PENDING=0
  AGY_SETTINGS_PATH=
  AGY_BRIEF_PATH=
fi
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -ne 0 ]; then
  if [ "$AGY_LAUNCH_PENDING" = 1 ]; then
    AGY_ABORT_DETAIL="task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR)"
  elif [ "$HERMES_ABORT_CLEANUP" = 1 ]; then
    echo "error: task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR); spawn stops endpoint $T and removes its record unless the cleanup outcome below preserves it, so no worker is left that the backlog does not own - close out local copy $WT by hand, then re-run the spawn" >&2
  elif [ "$RELAUNCH" -eq 0 ]; then
    if spawn_fresh_commit_rollback; then
      echo "error: task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR); its record was removed so no worker is left that the backlog does not own - close out endpoint $T and local copy $WT by hand, then re-run the spawn" >&2
    else
      echo "error: task $ID's backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR), and failed-dispatch cleanup is incomplete; the provisional record may remain at $STATE/$ID.meta - close out endpoint $T and local copy $WT by hand, then remove the record and busy state before retrying" >&2
    fi
  fi
fi
trap - HUP INT TERM
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -ne 0 ]; then
  exit "$SPAWN_BACKLOG_COMMIT_STATUS"
fi
if [ -n "$SPAWN_DEFERRED_SIGNAL" ]; then
  case "$SPAWN_DEFERRED_SIGNAL" in
  HUP) SPAWN_DEFERRED_SIGNAL_STATUS=129 ;;
  INT) SPAWN_DEFERRED_SIGNAL_STATUS=130 ;;
  TERM) SPAWN_DEFERRED_SIGNAL_STATUS=143 ;;
  esac
  # Keep deferring further signals so the read-back below cannot itself be
  # killed halfway through verifying or correcting the preserved state.
  trap 'SPAWN_DEFERRED_SIGNAL=$SPAWN_DEFERRED_SIGNAL' HUP INT TERM
  # Deliberately unguarded against errexit: a failed verification still set
  # the honest attempted-preservation claim the exit below reports.
  spawn_report_preserved_state || true
  trap - HUP INT TERM
  echo "error: spawn of $ID was interrupted after launch delivery began; $SPAWN_PRESERVED_CLAIM" >&2
  exit "$SPAWN_DEFERRED_SIGNAL_STATUS"
fi

fm_lock_release "$SPAWN_META_LOCK"
SPAWN_META_LOCK_HELD=0

SPAWN_DELIVERY=
[ -z "$MODE" ] || SPAWN_DELIVERY=" mode=$MODE yolo=$YOLO"
DEVIN_CONFIG_PATH=
echo "spawned $ID harness=$HARNESS kind=$KIND$SPAWN_DELIVERY window=$META_WINDOW worktree=$WT"

# Best-effort dispatch evidence: one fresh capacity line for this host beside
# the spawn (bin/fm-capacity.sh owns the line). The spawn has already
# committed, so the read is bounded and its failure is reported, never fatal.
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
SPAWN_CAPACITY_RC=0
SPAWN_CAPACITY_OUT=$(fm_run_timed 3 env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$DATA" \
  "$SCRIPT_DIR/fm-capacity.sh" --local 2>/dev/null </dev/null) || SPAWN_CAPACITY_RC=$?
SPAWN_CAPACITY_LINE=$(printf '%s\n' "$SPAWN_CAPACITY_OUT" | sed -n '/^capacity: /{p;q;}')
if [ -n "$SPAWN_CAPACITY_LINE" ]; then
  printf '%s\n' "$SPAWN_CAPACITY_LINE"
elif fm_timed_out "$SPAWN_CAPACITY_RC"; then
  echo "capacity: unavailable (no answer within 3s)"
else
  echo "capacity: unavailable (exit $SPAWN_CAPACITY_RC)"
fi
