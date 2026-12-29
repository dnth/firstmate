#!/usr/bin/env bash
# Tear down a finished task: return the treehouse worktree, release the Orca
# worktree, or retire a secondmate home; kill the recorded runtime endpoint,
# clear volatile state, and transition this home's backlog item for ship and
# scout teardowns (a secondmate teardown performs none, since secondmates are
# not backlog items), then refresh/prune the project's clone for PR-based ship
# tasks.
# Removing state/<id>.meta and landing the backlog transition are one step, not
# two: bin/fm-backlog-transition-lib.sh owns that invariant, and both halves run
# under this task's meta lock before teardown reports success. Teardown records
# state/<id>.backlog-close after the post-stop safety proof and before removing
# the task record, so a process killed between the halves leaves the exact close
# replayable at the next session start. The transition is
# skipped on a config/backlog-backend=manual home and in a markdown home that
# keeps no data/backlog.md; those cases print the manual follow-up. A row still
# held for the captain is retained - returned to Queued with the deliverable
# recorded - rather than closed, so cleanup never retires the captain's own
# question.
# REFUSES if the worktree holds work that has not LANDED, because cleanup
# hard-resets/removes the worktree and kills its processes. Work has landed when it is
# reachable from any remote-tracking branch except the local no-mistakes mirror
# (a fork counts as a remote, so upstream-contribution PRs pushed to a fork
# satisfy this in any mode), OR - for a normal ship task whose commits are not
# so reachable - when its PR is merged and
# GitHub reports a PR head that contains the current local work, or its content is
# already present in the up-to-date default branch. This recognizes the common
# squash-merge-then-delete-branch flow, where the branch's own commits live nowhere
# on a remote yet the change is fully in main.
# The PR itself is resolved from the task's recorded pr= when present, or - when
# no pr= was ever recorded (e.g. a yolo-authorized merge on a repo with no PR CI,
# where the usual "checks green" fm-pr-check.sh trigger never fires) - by looking
# up a merged PR whose head branch matches the worktree's branch, fetching its head
# via refs/pull/<n>/head when the branch itself was deleted. So a missing pr= never
# by itself causes a false refusal of landed work.
# A gh lookup error falls back to the content check; if that is also inconclusive,
# teardown refuses rather than risk discarding unlanded work.
# The landed-patch comparison preserves whitespace with `git patch-id --verbatim` (Git 2.41 or newer).
# `--stable` ignores whitespace and would accept a re-indented local edit as the landed patch, so it is never a fallback.
# The default-branch content proof uses `git merge-tree --write-tree` (Git 2.38 or newer).
# If neither proof establishes containment and a required Git capability is unavailable, teardown refuses and names the unavailable proof.
# Uncommitted changes are never landed.
# The dirty check uses `git status --porcelain --untracked-files=all`, so status.showUntrackedFiles cannot hide untracked files, including files inside new directories.
# local-only projects additionally accept work merged into the local default
# branch (firstmate performs that merge after configured approval) as a fallback
# for the common case where there is no remote at all.
# Safety is proved again after task writers stop, before publishing a replayable
# backlog close, deleting the task branch, or returning the worktree.
# Scout tasks (kind=scout in meta) carve out of that check: their worktree is
# declared scratch and the report at data/<task-id>/report.md is the work
# product. Teardown proceeds only once the report exists and the shared
# unresolved-decision completion gate verifies its captain-held inventory.
# Evidence preservation: before removing $TASK_TMP and $STATE/$ID.inbox, teardown
# copies worker harness session directories (top-level sessions, sessions-*,
# or *sessions directories under $TASK_TMP, e.g. omp-sessions) to
# data/<id>/sessions/ and the inbox messages to data/<id>/inbox/, mode 0700,
# verifies every copied file byte for byte, and only then deletes the
# originals. This applies to every task kind, scouts included. A destination
# that already exists is never overwritten: the archive lands under a
# timestamped sibling instead. The copy runs before any destructive step and
# again just before the deletions, syncing later writes into the same archive;
# if that final sync fails, $TASK_TMP and the inbox are renamed (never deleted)
# to .unarchived-<timestamp> siblings, so a later spawn reusing the id starts
# fresh, and the rest of teardown completes with a warning.
# Plain (non---force, non---close-window) teardown of a non-secondmate task
# additionally refuses before touching anything when the pane is busy or a
# worker session file was modified after the newest turn-ended marker or
# terminal status line, naming the activity and leaving the pane, tasktmp, and
# records intact. For a newer OMP JSONL session file, the decision reads the
# content tail instead of trusting mtime: only the known bookkeeping entries
# owned by bin/fm-session-activity-lib.sh are ignorable, and any other entry,
# unparseable line, missing timestamp, or unknown session format still refuses.
# --force still archives first and proceeds.
# Before destructive cleanup, teardown validates task check artifacts as
# ordinary single-link files on the state device. It refuses and preserves
# task state when that proof fails; otherwise it removes the task's check,
# trust record, PR sidecar, and publication record with the rest of the
# volatile state.
# Worktree-slot ownership (teardown-slot-collision): a treehouse pool slot is
# reused across tasks, so a stale, duplicated, or drifted worktree= record can
# name a slot a DIFFERENT live task now holds. Cleanup kills every process under
# that path and hard-resets it before returning it, so releasing a slot that is
# not genuinely this task's destroys another worker's live work. Before the first
# cleanup step, teardown verifies record exclusivity: no OTHER task record in
# this home or any locally registered Firstmate home may name the same live path
# in its worktree= or home=. One live path with two task records is the reuse
# collision itself, whichever record is stale.
# That scan alone cannot prove THIS record is the current owner, because the task
# that took the slot next may leave no record it can reach - its own worker may
# have exited and its record been cleaned up, or it may live in a home this
# machine does not register - which is how a released-then-reassigned slot was
# returned out from under a live worker (observed 2026-09-07). So teardown also
# reads the slot's own owner claim, written by bin/fm-spawn.sh at the moment the
# slot is taken and dropped here once it is genuinely returned; bin/fm-wake-lib.sh
# owns the claim, its location, and its states. A claim naming another task is
# proof of reassignment: the slot is no longer this task's, so teardown warns,
# names the claimant, and then finishes only this task's own cleanup - endpoint,
# status, records, checks, backlog - while every step that would read or touch
# that slot is skipped: no process kill under it, no dirty or landed-work
# inspection of it, no branch or hook removal in it, no Treehouse return, and
# never the other task's claim. Skipping the inspection discards nothing of this
# task's: whatever unlanded work it had in that slot was already destroyed when
# the pool handed the slot on. Refusing instead would strand the record, because
# bin/fm-backend.sh's endpoint validation refuses an empty or missing worktree=
# unconditionally, so there is no line an operator could clear to get past it.
# A claim that cannot be read proves nothing either way and refuses; inspect or
# repair the claim file at the printed path and re-run - never remove it, since
# an absent claim proceeds and would return a slot that may be another task's. An
# absent claim - a slot taken before claims existed, or already returned - keeps
# exactly the record-scan protection it had before, because refusing it would
# strand every task in flight across that change on no evidence at all.
# Why Treehouse's own state cannot answer this for crewmate slots, and why the
# claim file sits on top of it, is owned by bin/fm-wake-lib.sh's slot-owner
# claim comment.
# The recorded endpoint's exact task identity and the record's spawn incarnation
# are validated separately
# before cleanup. Its current working directory is only incidental process
# state: the same worker remains the owner after changing directory, so cwd can
# never veto teardown of that exact recorded endpoint.
# The scan and destructive return hold a project-identity lock in the root
# Firstmate home's state directory. Fresh Treehouse spawns for that project in
# every local Firstmate home hold the same lock from before slot allocation
# through metadata publication, closing the publication
# gap; forced secondmate teardown takes it and runs the same checks for every
# descendant Treehouse slot before touching any child.
# These refusals are not relaxed by --force: --force authorizes discarding THIS
# task's unlanded work, never another task's live work. Nothing of this task's
# own is removed by a refusal; reconcile whichever record is wrong and re-run.
# Orca is not a pool slot and proves its path through
# require_orca_worktree_path_match instead.
# Orca tasks use the same safety checks, then close the recorded terminal and
# remove the recorded worktree through `orca worktree rm`; teardown never guesses
# an Orca target from ambient CLI state.
# A Herdr presentation journal never authorizes cleanup. Teardown still closes
# only the exact task pane from ordinary endpoint metadata and never calls
# `workspace close`. It retires the non-authoritative journal only when a
# read-only token correlation agrees with that endpoint and pane closure is
# confirmed. Otherwise the journal stays quarantined for manual inspection.
# Projected closes share the presentation-order lock, refuse to close the
# captain's active tab, and restore the exact response-derived pre-close tab
# if Herdr's last-pane cleanup focuses an unrelated neighboring workspace.
# Secondmates (kind=secondmate in meta) are retired explicitly. Normal
# teardown refuses while their home has in-flight crewmate meta files; --force
# is the approved discard path that prevalidates child removal targets, discards
# child work, kills child runtime endpoints, and removes the retired home. Removing a
# leased home releases its durable treehouse lease so the pool slot is freed,
# never left leased forever. If the treehouse return fails, teardown leaves the
# leased home and state in place instead of hiding a still-held lease.
# Usage: fm-teardown.sh <task-id> [--force --captain-instruction <words>
#                                  | --close-window | --close-window-idle]
#   --force skips ordinary-task dirty and landed-work checks, skips scout report
#   checks, and discards secondmate child work for kind=secondmate. Only use it
#   when the captain has explicitly said to discard the work. It requires
#   --captain-instruction carrying the captain's exact words, and refuses
#   before touching anything unless bin/fm-captain-words.sh finds them as one
#   whole captain message, sentence, or line recorded within the last 24 hours
#   and the words name this task id (or its recorded pr= as PR N, #N, pull/N,
#   or merge N). The check always runs; no environment setting skips it.
#   A remote secondmate's retirement forwards the words and the matching
#   record line through bin/fm-remote-secondmate-control.sh retire, which
#   imports that line into the remote parent-route record so the remote
#   home's own teardown runs this same check.
#   --close-window runs every ordinary safety gate, closes this task's endpoint
#   with the same locked backend close, reaps its stopped processes, and stops
#   there: the worktree, branch, task record, and backlog row are all kept, so
#   the task can resume through the normal relaunch path. A parked no-mistakes
#   run is left intact for that relaunch instead of being aborted.
#   --close-window-idle is the deferral mode: it validates the same endpoint
#   identity and refuses a mid-turn worker (bin/fm-busy-lib.sh's semantic
#   verdict), but skips the landed/dirty worktree gate, because stopping an
#   idle worker never touches the worktree, branch, or files. Unlanded work is
#   therefore kept, not a reason to refuse. Abandonment keeps --close-window. It refuses to discard
#   anything and is never combined with --force. Captain-hold defer and abandon
#   use it for the optional idle-window clear; a refusal keeps everything and
#   names why.
#
# Transient / stale worktree git lock recovery (teardown-lock-race): a crew process
# killed mid-git-operation can leave a .git/worktrees/<wt>/index.lock (or, for a
# non-linked worktree, .git/index.lock) that makes `treehouse return --force` fail
# with Unable to create '...index.lock': File exists. That lock is usually transient
# (the dying process finishes or exits within seconds) and must never be force-deleted
# while a live git process might still own it - the fix is patience, not rm.
#
# On that failure signature only, teardown_treehouse_return:
#   1. Retries up to FM_TREEHOUSE_RETURN_LOCK_RETRIES times (default 3), waiting
#      FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS (default 1s; falls back to the older
#      FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS name when the new one is unset) between
#      attempts. Retries key off the error text, not whether the lock file still
#      exists after the failed attempt - a lock that self-clears mid-check still
#      deserves a retry of the return.
#   2. Other treehouse return failures still abort immediately and loudly (no retry).
#   3. If every retry still hits the lock signature and the lock remains, a holderless
#      lock with a nonnegative age below the threshold is given one bounded wait for
#      the remaining age, then re-checked. The wait only lets a
#      killed process's lock age into the proof window; it never authorizes removal.
#      The return is retried once more ONLY when the lock is provably stale per
#      bin/fm-lock-lib.sh's fm_lock_is_provably_stale, passing the worktree dir as the
#      companion directory and FM_STALE_WORKTREE_LOCK_AGE_SECS (default 30s) as the age
#      threshold. That shared proof owns the exact lsof-holder, mtime-age, and fail-safe
#      rules.
#   4. If retries exhaust and the lock is not provably stale, teardown fails as loudly
#      as a normal return failure and notes that the lock persisted across the retry
#      window. A missing `lsof`, or a lock that fails any stale check, is treated as
#      NOT provably stale (fail safe): the lock is left untouched.
# The same proof is used when non-force safety inspection cannot run because the lock
# is present; teardown clears only a provably stale lock, then re-runs the safety
# checks before any destructive return. Teardown output notes every wait, retry, and
# removal so the operator can see what happened.
#
# Pre-teardown cleanup sequence (starts after the initial landed/discard-work
# checks pass, before worktree return or branch deletion). Discover owned
# processes before concluding the run or closing the endpoint, so shutdown
# cannot erase the ancestry or pane identity needed to enforce ownership:
#   Fix 1 - conclude the task's own no-mistakes run. A ship task's worktree can
#     be torn down while its no-mistakes pipeline run is still PARKED at a gate
#     (awaiting_approval/fix_review/any awaiting_agent field), with no worker
#     left to ever answer it - the run then sits there holding a fleet slot
#     indefinitely (observed 2026-08-03: runs parked 7h39m and parked at a
#     post-CI approval gate after the worker was already cleaned up). A run
#     with an autonomous step still under way (running/fixing/ci) is left
#     alone: no-mistakes drives those against its own gate-repo clone, not the
#     crew's worktree, so they are not orphaned by removing the worktree.
#     conclude_task_no_mistakes_run attributes the active-or-most-recent run to
#     THIS task only when its branch AND code identity (bin/fm-nm-run-lib.sh's
#     strict fm_nm_head_matches_worktree rule) both match this worktree, then
#     runs `no-mistakes axi abort --run <id>` for
#     that verified run instance. A run already terminal
#     (an outcome is set) or not parked at a gate is left untouched. Idempotent:
#     an already-aborted run reads back terminal and is skipped on retry.
#   Fix 2 - reap leaked descendant processes. A backgrounded/disowned process
#     started under the worktree (or its per-task tasktmp) does not receive the
#     SIGHUP/SIGTERM that closing the backend pane sends to its own foreground
#     process group, so it survives reparented to init (observed 2026-08-03:
#     two `go test` binaries, deadlines blown past by ~100x, pinning CPU for
#     hours with no live task meta to attribute them to once teardown had
#     already removed it). discover_task_worktree_processes records every process
#     whose CURRENT WORKING DIRECTORY is this task's own worktree or tasktmp
#     root via `lsof -a -d cwd` (cheap: bounded by process count, not by
#     walking the worktree's file tree). After endpoint closure,
#     reap_task_worktree_processes sends TERM, then KILL after a short grace
#     period to any survivor whose process identity still matches. Both
#     roots are unique per task and never
#     shared, so this can never reach another task's or the primary's
#     processes. Idempotent: nothing left to find is a silent no-op.
#     Hermes adds one task-unique FM_HERMES_TASK_TOKEN inherited by its
#     persistent Python launcher, Node TUI, and gateway. Teardown accepts that
#     token only when hermes_owner_token= metadata, the private state token,
#     and the profile lifecycle registry bind the same task and state paths.
#     The token-bearing roots and their exact process descendants join the cwd
#     set before endpoint closure, so process-group-detached MCP children are reaped
#     without selecting any unmarked personal Hermes or gateway process.
#     Ownership proof has two distinct failure shapes and they are handled
#     differently on purpose. Proof that CONTRADICTS itself - a metadata token
#     that disagrees with the state sidecar, or a registry that binds another
#     task or state path - refuses before signaling anything, and --force does
#     not override it. Proof that is simply ABSENT - metadata records no owner
#     token at all (every launch before the token existed), the profile
#     registry file is gone, or jq is unavailable to read it - never selects a
#     process by its token: it drops to exactly the pre-token behaviour, the
#     bounded worktree cwd scan plus the backend process-group reap. A
#     token-bearing process whose cwd is outside the task roots is therefore
#     left running in that case, which is the conservative half of the same
#     rule that forbids signaling any Hermes process this task cannot prove it
#     owns.
#     A pid that is already a zombie counts as terminated everywhere ownership
#     and survivors are accounted, so an unreaped defunct child never refuses.
#     Only a token-proven Hermes task expands descendants; every other harness
#     keeps the cwd-rooted selection unchanged. Processes proven owned in a
#     pass stay tracked by process identity through the KILL escalation and the
#     final survivor check, so a child reparented after its parent exits is
#     still reaped rather than dropped by the post-TERM rescan.
#     Without lsof, only tmux has a fallback: record the pane process group's
#     members and identities before closing it. Other backends, or an
#     unverifiable tmux group, refuse before endpoint closure.
#   Fix 3 - stop the task's own test browser sessions. chrome-devtools-axi and
#     agent-browser each leave a detached leader process (the bridge, the
#     daemon) that outlives its worker and usually sits outside the worktree, so
#     Fix 2 never sees it. After the endpoint closes and before Fix 2 runs,
#     stop_task_browser_sessions selects a leader only when its environment
#     carries both this task's FM_TASK_ID and this home's FM_TASK_INBOX path,
#     its session has a name other than the machine-wide "default", and its own
#     process tree runs a browser on a throwaway profile the tool generated. A
#     session attached to the owner's Chrome runs no browser of its own, and a
#     lasting profile may be the owner's, so both are left alone, as is anything
#     whose ownership cannot be read. TERM lets the tool close its browser; KILL
#     follows for identity-matched survivors, then the generated profile is
#     removed. This step is best effort: any failure warns and teardown goes on.
#     It also covers the tasks a forced secondmate teardown discards.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SECONDMATE_REG="$DATA/secondmates.md"
SUB_HOME_MARKER=".fm-secondmate-home"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-lock-lib.sh
. "$SCRIPT_DIR/fm-lock-lib.sh"
# shellcheck source=bin/fm-pool-lib.sh
. "$SCRIPT_DIR/fm-pool-lib.sh"
# shellcheck source=bin/fm-homes-lib.sh
. "$SCRIPT_DIR/fm-homes-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# The semantic turn-lifecycle owner: --close-window-idle refuses a mid-turn
# worker and never guesses from CPU, mtime, or pane rendering.
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-secondmate-parent-lib.sh
. "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
# shellcheck source=bin/fm-secondmate-nudge-lib.sh
. "$SCRIPT_DIR/fm-secondmate-nudge-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# Content-based post-terminal session activity decision; owns the OMP
# ignorable bookkeeping entry list.
# shellcheck source=bin/fm-session-activity-lib.sh
. "$SCRIPT_DIR/fm-session-activity-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
if [ "$#" -lt 1 ] || ! fm_task_id_path_safe "$1"; then
  echo "error: invalid teardown request" >&2
  exit 2
fi
ID=$1
FORCE=${2:-}
FORCE_WORDS=
if [ "$FORCE" = --force ]; then
  if [ "$#" -ne 4 ] || [ "$3" != --captain-instruction ] || [ -z "${4//[[:space:]]/}" ]; then
    echo "error: --force discards work and needs the captain's own words: fm-teardown.sh $ID --force --captain-instruction \"<the captain's exact words, naming $ID>\"" >&2
    exit 2
  fi
  FORCE_WORDS=$4
else
  [ "$#" -le 2 ] || { echo "error: fm-teardown.sh takes at most one flag" >&2; exit 2; }
fi
CLOSE_WINDOW_ONLY=0
CLOSE_WINDOW_IDLE=0
case "$FORCE" in
  --close-window)
    CLOSE_WINDOW_ONLY=1
    FORCE=''
    ;;
  --close-window-idle)
    CLOSE_WINDOW_ONLY=1
    CLOSE_WINDOW_IDLE=1
    FORCE=''
    ;;
esac
# Role partition: a forced teardown discards work, and the supervision branch
# never discards anything (contract: bin/fm-lease-lib.sh).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# Resolve the actor explicitly first, with its own failure check: fm_lease_actor
# inside an `if` condition would not stop under set -e, so an invalid
# FM_SUPERVISION_ACTOR would merely print a diagnostic and let teardown continue.
TEARDOWN_ACTOR=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
if [ "$FORCE" = --force ] && [ "$TEARDOWN_ACTOR" = branch ]; then
  echo "error: forced teardown refused - the supervision branch cannot discard work" >&2
  exit "$FM_LEASE_REFUSE_EXIT"
fi
FORCE_RECORD=
if [ "$FORCE" = --force ]; then
  # shellcheck source=bin/fm-captain-words.sh
  . "$SCRIPT_DIR/fm-captain-words.sh"
  FORCE_PR=
  if [ -f "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
    FORCE_PR=$(sed -n 's#^pr=.*/\([0-9][0-9]*\)$#\1#p' "$STATE/$ID.meta" | tail -1)
  fi
  if ! FORCE_RECORD=$(fm_captain_words_check "$DATA" "$FORCE_WORDS" 86400 "$ID" "$FORCE_PR" 24h); then
    echo "REFUSED: forced teardown of $ID discards work, so it needs the captain's own recorded words naming $ID; nothing was touched" >&2
    exit 1
  fi
fi
DESCENDANT_LOCK_PATHS=()
TREEHOUSE_PROJECT_LOCK=
TREEHOUSE_PROJECT_LOCK_HELD=0
META_LOCK=
META_LOCK_HELD=0
teardown_exit_cleanup() {
  local status=$? i
  if declare -F teardown_release_herdr_locks >/dev/null 2>&1; then
    teardown_release_herdr_locks || true
  fi
  for ((i=${#DESCENDANT_LOCK_PATHS[@]} - 1; i >= 0; i--)); do
    fm_lock_release "${DESCENDANT_LOCK_PATHS[$i]}" || true
  done
  DESCENDANT_LOCK_PATHS=()
  if [ "${META_LOCK_HELD:-0}" = 1 ]; then
    fm_lock_release "$META_LOCK" || true
    META_LOCK_HELD=0
  fi
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    fm_lock_release "$TREEHOUSE_PROJECT_LOCK" || true
    TREEHOUSE_PROJECT_LOCK_HELD=0
  fi
  fm_lease_guard_release || true
  return "$status"
}
trap teardown_exit_cleanup EXIT
fm_lease_guard "$ID" "teardown"

META="$STATE/$ID.meta"
if [ "$CLOSE_WINDOW_ONLY" = 1 ]; then
  # The guarded idle-window clear a deferred or abandoned captain call uses:
  # every ordinary safety gate below still runs, then the script stops after
  # the endpoint is closed, keeping the worktree, branch, task record, and
  # backlog row so the work can resume through the normal relaunch path.
  if [ ! -f "$META" ] || [ -L "$META" ]; then
    echo "close-window $ID: no live worker record; nothing to close"
    exit 0
  fi
  if [ "$(fm_meta_get "$META" kind)" = secondmate ]; then
    echo "REFUSED: $ID is a persistent secondmate home; close-window never closes a supervision pane" >&2
    exit 1
  fi
fi
TREEHOUSE_SLOT_LOCK_REQUIRED=0
if [ -f "$META" ] && [ ! -L "$META" ]; then
  TEARDOWN_LOCK_KIND=$(fm_meta_get "$META" kind)
  [ -n "$TEARDOWN_LOCK_KIND" ] || TEARDOWN_LOCK_KIND=ship
  TEARDOWN_LOCK_BACKEND=$(fm_meta_get "$META" backend)
  [ -n "$TEARDOWN_LOCK_BACKEND" ] || TEARDOWN_LOCK_BACKEND=tmux
  TEARDOWN_LOCK_WT=$(fm_meta_get "$META" worktree)
  TEARDOWN_LOCK_PROJECT=$(fm_meta_get "$META" project)
  if [ "$TEARDOWN_LOCK_KIND" != secondmate ] \
     && [ "$TEARDOWN_LOCK_BACKEND" != orca ] \
     && fm_treehouse_pool_slot "$TEARDOWN_LOCK_PROJECT" "$TEARDOWN_LOCK_WT"; then
    TREEHOUSE_SLOT_LOCK_REQUIRED=1
    TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$TEARDOWN_LOCK_PROJECT") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for ${TEARDOWN_LOCK_PROJECT:-<missing>}; nothing was changed" >&2
      exit 1
    }
    fm_lock_try_acquire "$TREEHOUSE_PROJECT_LOCK" || {
      echo "REFUSED: another Treehouse slot allocation or return is in progress for $TEARDOWN_LOCK_PROJECT; nothing was changed" >&2
      exit 1
    }
    TREEHOUSE_PROJECT_LOCK_HELD=1
  fi
fi
DESCENDANT_TASK_STATES=()
DESCENDANT_TASK_IDS=()
DESCENDANT_TASK_KINDS=()
DESCENDANT_TASK_HOMES=()
DESCENDANT_TREEHOUSE_LOCK_PATHS=()
# Fail closed before any fleet mutation: a no-mistakes gate agent must never tear
# down a worktree (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
FM_LOCK_LOG_PREFIX=teardown

META_LOCK=$(fm_meta_lock_path "$META") || exit 1
fm_lock_acquire_wait "$META_LOCK" || exit 1
META_LOCK_HELD=1
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }

REMOTE_HANDOFF_DIR_PRESENT=0
REMOTE_HANDOFF_DIR_REAL=
REMOTE_OUTBOX_PRESENT=0
REMOTE_PENDING_DIR_PRESENT=0
REMOTE_PENDING_DIR_REAL=
REMOTE_HANDOFF_LOCK=
REMOTE_REGISTRY_LOCK=
REMOTE_REPLY_LIFECYCLE_LOCK=

remote_teardown_locks_release() {
  if [ -n "$REMOTE_REPLY_LIFECYCLE_LOCK" ]; then
    fm_lock_release "$REMOTE_REPLY_LIFECYCLE_LOCK"
    REMOTE_REPLY_LIFECYCLE_LOCK=
  fi
  if [ -n "$REMOTE_HANDOFF_LOCK" ]; then
    fm_lock_release "$REMOTE_HANDOFF_LOCK"
    REMOTE_HANDOFF_LOCK=
  fi
  if [ -n "$REMOTE_REGISTRY_LOCK" ]; then
    fm_lock_release "$REMOTE_REGISTRY_LOCK"
    REMOTE_REGISTRY_LOCK=
  fi
}

remote_recovery_paths_validate() {
  local mode=${1:-initial} handoff_dir outbox pending_dir real rec
  handoff_dir="$DATA/handoff"
  outbox="$handoff_dir/$ID.outbox.md"
  pending_dir="$STATE/pending-replies"
  if [ -e "$handoff_dir" ] || [ -L "$handoff_dir" ]; then
    [ -d "$handoff_dir" ] && [ ! -L "$handoff_dir" ] \
      || { echo "REFUSED: remote handoff recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$handoff_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_HANDOFF_DIR_PRESENT=1
      REMOTE_HANDOFF_DIR_REAL=$real
    elif [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_HANDOFF_DIR_REAL" != "$real" ]; then
      echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_HANDOFF_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote handoff recovery directory changed during retirement" >&2
    return 1
  fi
  if [ -e "$outbox" ] || [ -L "$outbox" ]; then
    [ -f "$outbox" ] && [ ! -L "$outbox" ] \
      || { echo "REFUSED: remote backlog outbox is unsafe" >&2; return 1; }
    if [ "$mode" = initial ]; then
      REMOTE_OUTBOX_PRESENT=1
    elif [ "$REMOTE_OUTBOX_PRESENT" -ne 1 ]; then
      echo "REFUSED: remote backlog outbox changed during retirement" >&2
      return 1
    fi
  elif [ "$mode" != initial ] && [ "$REMOTE_OUTBOX_PRESENT" -ne 0 ]; then
    echo "REFUSED: remote backlog outbox changed during retirement" >&2
    return 1
  fi
  if [ -e "$pending_dir" ] || [ -L "$pending_dir" ]; then
    [ -d "$pending_dir" ] && [ ! -L "$pending_dir" ] \
      || { echo "REFUSED: pending-replies recovery directory is unsafe" >&2; return 1; }
    real=$(CDPATH='' cd -- "$pending_dir" 2>/dev/null && pwd -P) || return 1
    if [ "$mode" = initial ]; then
      REMOTE_PENDING_DIR_PRESENT=1
      REMOTE_PENDING_DIR_REAL=$real
    elif [ "$REMOTE_PENDING_DIR_PRESENT" -ne 1 ] || [ "$REMOTE_PENDING_DIR_REAL" != "$real" ]; then
      echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
      return 1
    fi
    for rec in "$pending_dir"/*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] \
        || { echo "REFUSED: pending-replies contains an unsafe recovery entry" >&2; return 1; }
    done
  elif [ "$mode" != initial ] && [ "$REMOTE_PENDING_DIR_PRESENT" -ne 0 ]; then
    echo "REFUSED: pending-replies recovery directory changed during retirement" >&2
    return 1
  fi
}

remote_pending_replies_cleanup() {
  local rec
  [ "$REMOTE_PENDING_DIR_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$STATE/pending-replies" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_PENDING_DIR_REAL" ] || exit 1
    for rec in ./*; do
      [ -e "$rec" ] || [ -L "$rec" ] || continue
      [ -f "$rec" ] && [ ! -L "$rec" ] || exit 1
      if [ "$(fm_meta_get "$rec" task_id)" = "$ID" ]; then
        rm -f -- "$rec" || exit 1
      fi
    done
  )
}

remote_outbox_cleanup() {
  [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ] || return 0
  (
    CDPATH='' cd -- "$DATA/handoff" 2>/dev/null || exit 1
    [ "$(pwd -P)" = "$REMOTE_HANDOFF_DIR_REAL" ] || exit 1
    [ -f "$ID.outbox.md" ] && [ ! -L "$ID.outbox.md" ] || exit 1
    rm -f -- "$ID.outbox.md"
  )
}

remote_secondmate_teardown() {
  local remote_host remote_root remote_home kind route_host route_root route_home out rc tmp rec phase task_id
  remote_host=$(fm_meta_get "$META" remote_host)
  [ -n "$remote_host" ] || return 3
  kind=$(fm_meta_get "$META" kind)
  [ "$kind" = secondmate ] || { echo "REFUSED: remote placement metadata is valid only for a secondmate" >&2; return 1; }
  remote_root=$(fm_meta_get "$META" remote_root)
  remote_home=$(fm_meta_get "$META" home)
  [ -n "$remote_root" ] && [ -n "$remote_home" ] || { echo "REFUSED: remote secondmate metadata is incomplete" >&2; return 1; }
  secondmate_registry_line_for_id "$SECONDMATE_REG" "$ID" || { echo "REFUSED: remote secondmate route is missing or ambiguous" >&2; return 1; }
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || { echo "REFUSED: secondmate registry route is not remote" >&2; return 1; }
  route_host=$SECONDMATE_REGISTRY_HOST
  route_root=$SECONDMATE_REGISTRY_ROOT
  route_home=$SECONDMATE_REGISTRY_HOME
  [ "$route_host" = "$remote_host" ] && [ "$route_root" = "$remote_root" ] && [ "$route_home" = "$remote_home" ] \
    || { echo "REFUSED: remote secondmate metadata does not match its registry route" >&2; return 1; }
  [ -z "$FORCE" ] || [ "$FORCE" = --force ] || { echo "error: invalid teardown option: $FORCE" >&2; return 2; }
  remote_recovery_paths_validate initial || return 1
  if [ "$FORCE" != --force ] && [ "$REMOTE_OUTBOX_PRESENT" -eq 1 ]; then
    echo "REFUSED: remote secondmate $ID still has a pending backlog outbox; deliver it or explicitly discard with --force" >&2
    return 1
  fi
  if [ "$FORCE" != --force ] && [ -d "$STATE/pending-replies" ]; then
    for rec in "$STATE/pending-replies"/*; do
      [ -f "$rec" ] || continue
      task_id=$(fm_meta_get "$rec" task_id)
      [ "$task_id" = "$ID" ] || continue
      phase=$(fm_meta_get "$rec" phase)
      [ "$phase" = resolved ] || {
        echo "REFUSED: remote secondmate $ID still has an unresolved routed reply" >&2
        return 1
      }
    done
  fi
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-quiesce-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "REFUSED: remote secondmate $ID still has an unhandled captured reply" >&2
    return 1
  }
  "$FM_ROOT/bin/fm-guard.sh" || true
  if [ "$FORCE" = --force ]; then
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" --force \
      --captain-instruction "$FORCE_WORDS" --captain-record "$FORCE_RECORD" < /dev/null 2>&1); then rc=0; else rc=$?; fi
  else
    if out=$("$SCRIPT_DIR/fm-on.sh" "$ID" fm-remote-secondmate-control.sh retire "$ID" < /dev/null 2>&1); then rc=0; else rc=$?; fi
  fi
  if [ "$rc" -ne 0 ]; then
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    if [ "$rc" -eq 255 ]; then
      echo "error: remote retirement completion is unknown; preserving the route and local records for same-host reconciliation" >&2
    elif ! "$SCRIPT_DIR/fm-procevent-remote-reply.sh" arm-locked "$ID" >/dev/null 2>&1; then
      echo "error: remote retirement failed and the reply source could not be re-armed" >&2
    fi
    return "$rc"
  fi
  remote_recovery_paths_validate recheck || {
    echo "error: remote home retired but local recovery paths changed; preserving the local route for retry" >&2
    return 1
  }
  "$SCRIPT_DIR/fm-procevent-remote-reply.sh" retire-finalize-locked "$ID" "$FORCE" >/dev/null 2>&1 || {
    echo "error: remote home retired but reply-source cleanup is incomplete; preserving the local route for retry" >&2
    return 1
  }
  if [ "$FORCE" = --force ]; then
    remote_outbox_cleanup || { echo "error: remote outbox cleanup failed; preserving the local route for retry" >&2; return 1; }
  fi
  remote_pending_replies_cleanup \
    || { echo "error: remote pending-reply cleanup failed; preserving the local route for retry" >&2; return 1; }
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $ID( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv -f -- "$tmp" "$SECONDMATE_REG"
  status_retire_presentation_task "$STATE" "$ID" || return 1
  rm -f -- "$STATE/$ID.meta" "$STATE/$ID.turn-ended"
  for _turnend_marker in "$STATE/$ID".turn-ended.*; do
    [ -e "$_turnend_marker" ] || continue
    rm -f -- "$_turnend_marker"
  done
  rm -f -- "$(fm_secondmate_nudge_marker_path "$STATE" "$ID")"
  printf 'teardown %s complete (remote %s:%s)\n' "$ID" "$remote_host" "$remote_home"
  return 0
}

remote_secondmate_teardown_locked() {
  local rc
  [ -n "$(fm_meta_get "$META" remote_host)" ] || return 3
  REMOTE_REGISTRY_LOCK=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$REMOTE_REGISTRY_LOCK" || return 1
  REMOTE_HANDOFF_LOCK=$(secondmate_handoff_lock_path "$STATE" "$ID")
  fm_lock_acquire_wait "$REMOTE_HANDOFF_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  REMOTE_REPLY_LIFECYCLE_LOCK=$(secondmate_reply_lifecycle_lock_path "$STATE" "$ID")
  fm_lock_acquire_wait "$REMOTE_REPLY_LIFECYCLE_LOCK" || {
    remote_teardown_locks_release
    return 1
  }
  if remote_secondmate_teardown; then rc=0; else rc=$?; fi
  remote_teardown_locks_release
  return "$rc"
}

if remote_secondmate_teardown_locked; then
  exit 0
else
  remote_teardown_rc=$?
fi
[ "$remote_teardown_rc" -eq 3 ] || exit "$remote_teardown_rc"

# This is the first cleanup authorization check. It is metadata-only and must
# complete before fm-guard, a backend command, file removal, branch deletion,
# worktree return, registry change, or process termination can run.
fm_backend_validate_task_endpoint "$META" "$ID" || exit 1
BACKEND=$FM_BACKEND_VALIDATED_BACKEND
T=$FM_BACKEND_VALIDATED_TARGET
WT=$(fm_meta_get "$META" worktree)
if [ "$CLOSE_WINDOW_IDLE" = 1 ]; then
  if fm_busy_is_busy "$BACKEND" "$T" "$(fm_meta_get "$META" harness)" "$ID" "$STATE"; then
    echo "REFUSED: task $ID's worker is mid-turn; --close-window-idle closes only an idle worker and leaves the pane untouched" >&2
    exit 1
  fi
fi
PROJ=$(fm_meta_get "$META" project)
T_ORCA=
[ "$BACKEND" != orca ] || T_ORCA=$T
if [ "${FM_TEARDOWN_GUARD_DONE:-0}" != 1 ]; then
  "$FM_ROOT/bin/fm-guard.sh" || true
fi
HOME_PATH=$(grep '^home=' "$META" | cut -d= -f2- || true)
PR_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
# tasktmp is recorded by fm-spawn for tasks that set up a per-task temp root
# (/tmp/fm-<id>/); absent for tasks spawned before that change, so tolerate empty.
TASK_TMP=$(grep '^tasktmp=' "$META" | cut -d= -f2- || true)
BUSY_GEN=$(fm_meta_get "$META" busy_gen)
if [ -z "$BUSY_GEN" ]; then
  BUSY_GEN=$(cat "$STATE/$ID.busy-gen" 2>/dev/null || true)
fi
ORCA_WORKTREE_ID=$(fm_meta_get "$META" orca_worktree_id)
ORCA_PATH_MATCH_VERIFIED=0

KIND=$(grep '^kind=' "$META" | cut -d= -f2- || true)
[ -n "$KIND" ] || KIND=ship
EXPECTED_TREEHOUSE_PROJECT_LOCK=
if [ "$KIND" != secondmate ] && [ "$BACKEND" != orca ] \
   && fm_treehouse_pool_slot "$PROJ" "$WT"; then
  EXPECTED_TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ") || {
    echo "REFUSED: cannot resolve the shared Treehouse project lock for ${PROJ:-<missing>}; nothing was changed" >&2
    exit 1
  }
  if [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] \
     || [ "$TREEHOUSE_PROJECT_LOCK" != "$EXPECTED_TREEHOUSE_PROJECT_LOCK" ]; then
    echo "REFUSED: task $ID's Treehouse project identity changed while teardown acquired its locks; nothing was changed" >&2
    exit 1
  fi
elif [ "$TREEHOUSE_SLOT_LOCK_REQUIRED" = 1 ]; then
  echo "REFUSED: task $ID stopped naming a live Treehouse slot while teardown acquired its locks; nothing was changed" >&2
  exit 1
fi
MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
[ -n "$MODE" ] || MODE=no-mistakes

if [ "$(uname)" = Darwin ]; then
  teardown_path_mtime() { stat -f %m "$1" 2>/dev/null; }
  teardown_path_mtime_precise() { teardown_path_mtime "$1"; }
else
  teardown_path_mtime() { stat -c %Y "$1" 2>/dev/null; }
  teardown_path_mtime_precise() {
    stat -c '%.9Y' "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null
  }
fi

teardown_session_dirs() {  # <task-tmp>
  local root=$1
  [ -n "$root" ] && [ -d "$root" ] && [ ! -L "$root" ] || return 0
  find "$root" -mindepth 1 -maxdepth 1 -type d \( -name 'sessions' -o -name 'sessions-*' -o -name '*sessions' \) 2>/dev/null
}

# Plain teardown must not erase a pane's activity that arrived after the worker
# reported a terminal status. The semantic busy verdict is authoritative for a
# live pane; separately, a harness session file whose mtime is newer than the
# newest turn-ended marker or terminal status line may prove the worker touched
# its session after that boundary. Refuse naming the activity before any
# mutation; --force archives first and proceeds (caller gates this call).
teardown_mtime_gt() {  # <decimal-a> <decimal-b>
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a > b) }'
}

teardown_refuse_post_terminal_activity() {
  local busy_verdict marker tp ref_mtime='' ref_precise='' f fm reason dir
  # Secondmates are exempt: their retirement is owned by the secondmate
  # provisioning path with its own idle and handoff checks, and a persistent
  # supervision pane is routinely busy, so this refusal would block legitimate
  # retirement and push operators to --force.
  [ "$KIND" != secondmate ] || return 0
  for marker in "$STATE/$ID.turn-ended" "$STATE/$ID".turn-ended.*; do
    [ -e "$marker" ] || continue
    tp=$(teardown_path_mtime_precise "$marker" 2>/dev/null || true)
    [ -n "$tp" ] || continue
    if [ -z "$ref_precise" ] || teardown_mtime_gt "$tp" "$ref_precise"; then
      ref_precise=$tp
    fi
  done
  if status_is_terminal_verb "$(last_status_line "$STATE/$ID.status")"; then
    tp=$(teardown_path_mtime_precise "$STATE/$ID.status" 2>/dev/null || true)
    if [ -n "$tp" ] && { [ -z "$ref_precise" ] || teardown_mtime_gt "$tp" "$ref_precise"; }; then
      ref_precise=$tp
    fi
  fi
  # No terminal boundary means no post-terminal activity to protect; skip the
  # live probe so a fresh task's launch turn does not block teardown.
  [ -n "$ref_precise" ] || return 0
  ref_mtime=${ref_precise%%.*}
  busy_verdict=$(fm_busy_classify_live "$BACKEND" "$T" "$(fm_meta_get "$META" harness)" "$ID" "$STATE" "fm-$ID" 2>/dev/null || true)
  if [ "${busy_verdict%% *}" = busy ]; then
    echo "REFUSED: task $ID's pane is still busy after its terminal status ($busy_verdict); leave it running or pass --force after explicit approval to archive and tear down" >&2
    return 1
  fi
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      fm=$(teardown_path_mtime "$f" || true)
      [ -n "$fm" ] || continue
      [ "$fm" -gt "$ref_mtime" ] || continue
      if ! reason=$(fm_session_post_boundary_activity "${dir##*/}" "$f" "$ref_precise"); then
        echo "REFUSED: task $ID's session file $f was modified at $fm, after its terminal status boundary at $ref_mtime (${reason:-unverified session activity}); leave it intact or pass --force after explicit approval to archive and tear down" >&2
        return 1
      fi
    done < <(find "$dir" -type f 2>/dev/null)
  done < <(teardown_session_dirs "$TASK_TMP")
  return 0
}

teardown_archive_destination() {  # <base-path> -> never-existing destination path
  local base=$1 candidate suffix n=1
  if [ ! -e "$base" ] && [ ! -L "$base" ]; then
    printf '%s\n' "$base"
    return 0
  fi
  suffix=$(date -u +%Y%m%dT%H%M%SZ)
  candidate="$base.$suffix"
  while [ -e "$candidate" ] || [ -L "$candidate" ]; do
    candidate="$base.$suffix.$n"
    n=$((n + 1))
  done
  printf '%s\n' "$candidate"
}

TEARDOWN_SESSION_ARCHIVE=
TEARDOWN_INBOX_ARCHIVE=
TEARDOWN_ARCHIVE_COUNT=0

teardown_archive_root() {  # <base-path> <kind> -> created never-existing archive root
  local base=$1 kind=$2 dest
  mkdir -p -- "$DATA/$ID" || return 1
  dest=$(teardown_archive_destination "$base") || return 1
  (umask 077 && mkdir -m 700 -- "$dest") || { echo "error: could not create $kind archive $dest" >&2; return 1; }
  chmod 700 "$dest" || return 1
  printf '%s\n' "$dest"
}

# strict: every source file must equal its copy; guards the deletions.
# snapshot: every copied file must equal the same-length prefix of its source,
# so a live worker appending or adding files after the copy does not fail it.
teardown_archive_tree() {  # <src-dir> <dest-dir> <kind> <strict|snapshot>
  local src=$1 dest=$2 kind=$3 mode=$4 rel size
  mkdir -p -- "$dest" || { echo "error: could not create $kind archive $dest" >&2; return 1; }
  cp -Rpf -- "$src/." "$dest/" || { echo "error: could not archive $kind directory $src to $dest" >&2; return 1; }
  find "$dest" -type d -exec chmod 700 {} + || return 1
  if [ "$mode" = snapshot ]; then
    while IFS= read -r rel; do
      [ -n "$rel" ] || continue
      [ -f "$src/$rel" ] || continue
      size=$(wc -c < "$dest/$rel") || return 1
      head -c "$size" -- "$src/$rel" | cmp -s - "$dest/$rel" \
        || { echo "error: $kind archive verification failed: content mismatch for $src/$rel" >&2; return 1; }
      TEARDOWN_ARCHIVE_COUNT=$((TEARDOWN_ARCHIVE_COUNT + 1))
    done < <(cd "$dest" && find . -type f -print | sed 's|^\./||')
    return 0
  fi
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$src/$rel" ] || continue
    [ -f "$dest/$rel" ] || { echo "error: $kind archive verification failed: missing $dest/$rel" >&2; return 1; }
    cmp -s -- "$src/$rel" "$dest/$rel" || { echo "error: $kind archive verification failed: content mismatch for $src/$rel" >&2; return 1; }
    TEARDOWN_ARCHIVE_COUNT=$((TEARDOWN_ARCHIVE_COUNT + 1))
  done < <(cd "$src" && find . -type f -print | sed 's|^\./||')
}

# Copy and verify sessions/ and inbox/ into data/<id>/. Re-running syncs into
# the same archive roots chosen by the first run, so writes made after the
# first snapshot are captured before the originals are deleted.
teardown_archive_evidence() {  # <strict|snapshot>
  local mode=$1 session_dirs=() dir
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    session_dirs+=("$dir")
  done < <(teardown_session_dirs "$TASK_TMP")
  if [ "${#session_dirs[@]}" -gt 0 ]; then
    if [ -z "$TEARDOWN_SESSION_ARCHIVE" ]; then
      TEARDOWN_SESSION_ARCHIVE=$(teardown_archive_root "$DATA/$ID/sessions" session) || return 1
    fi
    TEARDOWN_ARCHIVE_COUNT=0
    for dir in "${session_dirs[@]}"; do
      teardown_archive_tree "$dir" "$TEARDOWN_SESSION_ARCHIVE/${dir##*/}" session "$mode" || return 1
    done
    echo "archived $TEARDOWN_ARCHIVE_COUNT session file(s) to $TEARDOWN_SESSION_ARCHIVE"
  fi
  if [ -d "$STATE/$ID.inbox" ] && [ ! -L "$STATE/$ID.inbox" ]; then
    if [ -z "$TEARDOWN_INBOX_ARCHIVE" ]; then
      TEARDOWN_INBOX_ARCHIVE=$(teardown_archive_root "$DATA/$ID/inbox" inbox) || return 1
    fi
    TEARDOWN_ARCHIVE_COUNT=0
    teardown_archive_tree "$STATE/$ID.inbox" "$TEARDOWN_INBOX_ARCHIVE" inbox "$mode" || return 1
    echo "archived $TEARDOWN_ARCHIVE_COUNT inbox message file(s) to $TEARDOWN_INBOX_ARCHIVE"
  fi
  return 0
}

if [ "$FORCE" != "--force" ] && [ "$CLOSE_WINDOW_ONLY" = 0 ]; then
  teardown_refuse_post_terminal_activity || exit 1
fi

# The backlog gate (bin/fm-backlog-transition-lib.sh): when it applies, this
# teardown owns the paired close and records it after stopping task writers and
# proving safety again, before removing task records. A gate error (unresolvable
# data directory, unreadable backend config, incompatible tasks-axi) refuses while
# everything is intact.
TEARDOWN_BACKLOG_APPLIES=0
TEARDOWN_BACKLOG_SKIP_REASON=
if [ "$CLOSE_WINDOW_ONLY" = 0 ] && fm_backlog_transition_applies "$CONFIG" "$DATA" "$KIND"; then
  TEARDOWN_BACKLOG_APPLIES=1
else
  TEARDOWN_BACKLOG_GATE_STATUS=$?
  if [ "$TEARDOWN_BACKLOG_GATE_STATUS" -eq 2 ]; then
    echo "error: task $ID cannot be torn down because its backlog data directory is inaccessible: $DATA ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  TEARDOWN_BACKLOG_SKIP_REASON=$FM_BACKLOG_TRANSITION_SKIP
fi
# The pending-close marker binds to one exact incarnation, so the record must
# name one. A record that predates spawn_gen= cannot be bound: refuse rather
# than stamp a synthetic incarnation onto a record whose endpoint may still be
# live - a replayed close would then retire a row under a running worker.
TEARDOWN_META_SPAWN_GEN=
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  if ! fm_backlog_meta_spawn_gen "$META" "$STATE"; then
    echo "error: task $ID's record has no spawn_gen that identifies one exact incarnation ($FM_BACKLOG_TRANSITION_ERROR); refusing automatic teardown - relaunch the task to publish an unambiguous incarnation, then retry teardown" >&2
    exit 1
  fi
  TEARDOWN_META_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN
fi
# Cleanup never closes a captain call (see the header). Asked here, before any
# destructive step, so "cannot tell" can refuse while everything is intact. A
# row that is absent or not captain-held takes the ordinary close.
TEARDOWN_BACKLOG_TRANSITION=close
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  if fm_backlog_row_probe "$DATA" "$ID"; then
    if [ "${FM_BACKLOG_ROW_STATE%% *}" != "done" ] \
       && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      TEARDOWN_BACKLOG_TRANSITION=retain
    fi
  elif [ "$FM_BACKLOG_ROW_RESULT" != not_found ]; then
    echo "error: task $ID cannot be torn down because whether its backlog item is still held for the captain could not be read ($FM_BACKLOG_ROW_ERROR); fix that read and retry rather than risk closing a captain call with no recorded answer" >&2
    exit 1
  fi
fi
fm_pf_resolve_work_owner "$FM_HOME" "$STATE" "$KIND" "$ID" "$FORCE"

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

meta_value() {
  local meta=$1 key=$2
  fm_meta_get "$meta" "$key"
}

require_orca_worktree_id() {
  local meta=$1 id
  id=$(meta_value "$meta" orca_worktree_id)
  if [ -z "$id" ]; then
    echo "error: missing orca_worktree_id in $meta; cannot remove Orca worktree" >&2
    return 1
  fi
  printf '%s\n' "$id"
}

require_orca_terminal() {
  local meta=$1 terminal
  terminal=$(meta_value "$meta" terminal)
  if [ -z "$terminal" ]; then
    echo "error: missing terminal in $meta; cannot close Orca terminal" >&2
    return 1
  fi
  printf '%s\n' "$terminal"
}

if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  ORCA_WORKTREE_ID=$(require_orca_worktree_id "$META") || exit 1
  T_ORCA=$(meta_value "$META" terminal)
  [ -z "$T_ORCA" ] || T=$T_ORCA
fi

remove_grok_turnend_auth() {
  local state_dir=$1 id=$2 meta=${3:-} token hooks_dir
  token=$(cat "$state_dir/$id.grok-turnend-token" 2>/dev/null || true)
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  hooks_dir=$(meta_value "$meta" grok_turnend_dir)
  case "$hooks_dir" in /*) ;; *) hooks_dir="${GROK_HOME:-$HOME/.grok}/hooks/fm-turn-end.d" ;; esac
  rm -f "$hooks_dir/$token"
}

remove_kimi_turnend_auth() {
  local state_dir=$1 id=$2 meta=${3:-} token hooks_dir
  token=$(cat "$state_dir/$id.kimi-turnend-token" 2>/dev/null || true)
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  hooks_dir=$(meta_value "$meta" kimi_turnend_dir)
  case "$hooks_dir" in /*) ;; *) hooks_dir="$HOME/.kimi-code/fm-turn-end.d" ;; esac
  rm -f "$hooks_dir/$token"
}

remove_devin_turnend_auth() {
  local state_dir=$1 id=$2 meta=${3:-} token hooks_dir
  token=$(cat "$state_dir/$id.devin-turnend-token" 2>/dev/null || true)
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  hooks_dir=$(meta_value "$meta" devin_turnend_dir)
  case "$hooks_dir" in /*) ;; *) hooks_dir="${XDG_CONFIG_HOME:-$HOME/.config}/devin/fm-turn-end.d" ;; esac
  rm -f -- "$hooks_dir/$token"
}

remove_devin_project_hook_config() {  # <worktree> <meta>
  local wt=$1 meta=$2 harness hooks_dir config_home
  harness=$(meta_value "$meta" harness)
  [ "$harness" = devin ] || return 0
  [ -e "$wt/.devin/config.local.json" ] || [ -L "$wt/.devin/config.local.json" ] || return 0
  hooks_dir=$(meta_value "$meta" devin_turnend_dir)
  case "$hooks_dir" in /*/devin/fm-turn-end.d) ;; *)
    echo "error: refusing to remove Devin project-local hook config without its recorded registry: $wt/.devin/config.local.json" >&2
    return 1
  esac
  config_home=${hooks_dir%/devin/fm-turn-end.d}
  XDG_CONFIG_HOME="$config_home" "$SCRIPT_DIR/fm-devin-turnend-hook.sh" remove "$wt"
}

remove_hermes_turnend_auth() {
  local state_dir=$1 id=$2 meta=$3 token hermes_home hooks_dir
  token=$(cat "$state_dir/$id.hermes-turnend-token" 2>/dev/null || true)
  case "$token" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  hermes_home=$(meta_value "$meta" hermes_home)
  case "$hermes_home" in /*) ;; *) return 0 ;; esac
  hooks_dir="$hermes_home/fm-turn-end.d"
  rm -f "$hooks_dir/$token"
}

remove_agy_conversation_pointers() {
  local prefix="$1/$2.agy-conversation." pointer generation
  for pointer in "$prefix"*; do
    generation=${pointer#"$prefix"}
    if [[ "$generation" =~ ^g[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      rm -f -- "$pointer" || return 1
    fi
  done
}

retire_busy_state() {
  local state_dir=$1 id=$2 gen=${3:-}
  if [ -n "$gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --gen "$gen"
  elif [ -f "$state_dir/$id.busy-gen" ]; then
    "$SCRIPT_DIR/fm-busy-event.sh" retire "$state_dir" "$id" --current-gen
  fi
}

# Resolve the PR number for a worktree branch via gh-axi. Echoes the number on a
# single match and returns 0; returns non-zero on no match or any lookup failure,
# so the caller treats it as "no PR found" (fail-safe).
pr_number_from_branch() {
  local branch=$1 out n
  [ -n "$branch" ] && [ "$branch" != HEAD ] || return 1
  out=$( cd "$WT" && gh-axi pr list --state all --head "$branch" --limit 1 2>/dev/null ) || return 1
  n=$(printf '%s\n' "$out" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\),.*/\1/p' | head -1)
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

pr_number_from_target() {
  local target=$1 n
  case "$target" in
    '' ) return 1 ;;
    *"/pull/"*)
      n=${target##*/pull/}
      n=${n%%[!0-9]*}
      ;;
    [0-9]*)
      n=${target%%[!0-9]*}
      ;;
    *) return 1 ;;
  esac
  [ -n "$n" ] || return 1
  printf '%s' "$n"
}

ensure_commit_object() {
  local target=$1 commit=$2 n
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null && return 0
  n=$(pr_number_from_target "$target") || return 1
  git -C "$WT" remote get-url origin >/dev/null 2>&1 || return 1
  git -C "$WT" fetch --quiet origin "refs/pull/$n/head" >/dev/null 2>&1 || return 1
  git -C "$WT" cat-file -e "$commit^{commit}" 2>/dev/null
}

# The header owns the whitespace-preserving proof contract.
# Probe in the caller's shell so PATCH_ID_PROOF_ERROR survives patch-id command substitutions.
PATCH_ID_VERBATIM_SUPPORTED=
PATCH_ID_PROOF_ERROR=
patch_id_verbatim_supported() {
  if [ -z "$PATCH_ID_VERBATIM_SUPPORTED" ]; then
    if printf '' | git patch-id --verbatim >/dev/null 2>&1; then
      PATCH_ID_VERBATIM_SUPPORTED=yes
    else
      PATCH_ID_VERBATIM_SUPPORTED=no
    fi
  fi
  if [ "$PATCH_ID_VERBATIM_SUPPORTED" = yes ]; then
    return 0
  fi
  PATCH_ID_PROOF_ERROR='git patch-id --verbatim was rejected (Git 2.41 or newer required)'
  return 1
}

patch_id_for_commit() {
  local commit=$1 patch_id
  patch_id_verbatim_supported || return 1
  patch_id=$(git -C "$WT" show --pretty=medium --no-ext-diff "$commit" 2>/dev/null \
    | git patch-id --verbatim 2>/dev/null \
    | awk 'NR == 1 { print $1 }')
  [ -n "$patch_id" ] || return 1
  printf '%s\n' "$patch_id"
}

unpushed_patches_are_in_pr_head() {
  local pr_head=$1 current base pr_patch_ids commit patch_id unpushed
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  base=$(git -C "$WT" merge-base "$current" "$pr_head" 2>/dev/null) || return 1
  pr_patch_ids=$(
    git -C "$WT" log --format=%H "$base..$pr_head" -- 2>/dev/null \
      | while IFS= read -r commit; do
          patch_id_for_commit "$commit"
        done \
      | sed '/^$/d' \
      | sort -u
  ) || return 1
  [ -n "$pr_patch_ids" ] || return 1
  unpushed=$(git -C "$WT" log --format=%H HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null) || return 1
  [ -n "$unpushed" ] || return 1
  while IFS= read -r commit; do
    [ -n "$commit" ] || continue
    patch_id=$(patch_id_for_commit "$commit") || return 1
    [ -n "$patch_id" ] || return 1
    printf '%s\n' "$pr_patch_ids" | grep -qxF "$patch_id" || return 1
  done <<EOF
$unpushed
EOF
}

# Is the worktree's PR merged for local work contained in that PR? Resolves the
# PR from the recorded pr= URL first, then from the branch name, and asks GitHub
# for both the PR state and head. Returns non-zero when the PR is not merged, the
# current work is not contained in the PR head, no PR is found, or any gh error
# occurs - the caller then falls back to the content check.
pr_is_merged() {
  local branch=$1 target view state head current
  if [ -n "$PR_URL" ]; then
    target=$PR_URL
  else
    target=$(pr_number_from_branch "$branch") || return 1
  fi
  [ -n "$target" ] || return 1
  # Only a resolved PR target needs the patch-id proof; recording its capability
  # here keeps an unavailable-proof refusal scoped to work that actually needed it.
  patch_id_verbatim_supported || :
  view=$(cd "$WT" && gh pr view "$target" --json state,headRefOid -q '.state + "\t" + .headRefOid' 2>/dev/null) || return 1
  state=${view%%$'\t'*}
  head=${view#*$'\t'}
  [ "$state" != "$view" ] || return 1
  case "$state" in
    MERGED|merged) ;;
    *) return 1 ;;
  esac
  [ -n "$head" ] || return 1
  ensure_commit_object "$target" "$head" || return 1
  current=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null) || return 1
  git -C "$WT" merge-base --is-ancestor "$current" "$head" 2>/dev/null && return 0
  unpushed_patches_are_in_pr_head "$head"
}

# Is the branch's content already present in the up-to-date default branch? Fetches
# first, then 3-way merges the default branch with HEAD: when HEAD introduces nothing
# the default branch does not already contain (e.g. its change landed via squash) the
# merged tree equals the default branch's tree. This isolates branch-only changes, so
# unrelated commits the default branch gained past the merge-base do not count as
# "added". Returns non-zero when the content is not contained, or when the proof is
# inconclusive (no default ref, a merge conflict, or a Git error), so the caller
# refuses rather than guesses. A merge-tree option or execution failure sets
# CONTENT_LANDED_PROOF_ERROR, which names the unavailable proof separately from a
# genuine conflict or a differing tree.
CONTENT_LANDED_PROOF_ERROR=
content_in_default() {
  local name ref default_tree merged_tree merge_status
  CONTENT_LANDED_PROOF_ERROR=
  name=$(default_branch) || return 1
  if git -C "$WT" remote get-url origin >/dev/null 2>&1; then
    git -C "$WT" fetch --quiet origin "+refs/heads/$name:refs/remotes/origin/$name" >/dev/null 2>&1 || return 1
    ref="refs/remotes/origin/$name"
  elif git -C "$WT" rev-parse --quiet --verify "refs/heads/$name" >/dev/null 2>&1; then
    ref="refs/heads/$name"
  else
    return 1
  fi
  default_tree=$(git -C "$WT" rev-parse --quiet --verify "$ref^{tree}" 2>/dev/null) || return 1
  [ -n "$default_tree" ] || return 1
  merged_tree=$(git -C "$WT" merge-tree --write-tree "$ref" HEAD 2>/dev/null) || {
    merge_status=$?
    case "$merge_status" in
      1) ;; # Git completed the merge and found conflicts.
      129) CONTENT_LANDED_PROOF_ERROR='git merge-tree --write-tree was rejected (Git 2.38 or newer required)' ;;
      *) CONTENT_LANDED_PROOF_ERROR="git merge-tree --write-tree failed (Git exit $merge_status)" ;;
    esac
    return 1
  }
  merged_tree=$(printf '%s\n' "$merged_tree" | head -1)
  [ "$merged_tree" = "$default_tree" ]
}

# Has the worktree's committed work actually LANDED, though its commits are not
# reachable under the header's remote-preservation rule? True when a merged PR proves the
# current local work is contained in the PR head, OR the content is already in the
# default branch (fallback, which also covers the no-PR and gh-error paths). False
# when neither proof establishes that the work landed. A containment proof Git
# cannot run sets its own *_PROOF_ERROR in the caller's shell, so the refusal can
# name the missing proof instead of calling landed work unlanded.
work_is_landed() {
  local branch=$1
  pr_is_merged "$branch" && return 0
  content_in_default
}

# The completion links this teardown already holds locally. A scout's
# deliverable is its report, a local-only ship lands on local main, every
# other ship carries the PR recorded on its own record, and a PR-mode ship
# whose record never gained pr= still proves its landing through the
# worktree branch and commit the safety gate above just checked.
BACKLOG_DONE_ARGS=()
backlog_done_args() {
  local data_relative landed_branch landed_commit
  BACKLOG_DONE_ARGS=()
  case "$KIND" in
    scout)
      data_relative=$(fm_backlog_data_relative "$DATA") || return 1
      BACKLOG_DONE_ARGS=(--report "$data_relative/$ID/report.md")
      ;;
    *)
      if [ "$MODE" = local-only ]; then
        BACKLOG_DONE_ARGS=(--note "local main")
      elif [ -n "$PR_URL" ]; then
        BACKLOG_DONE_ARGS=(--pr "$PR_URL")
      elif [ "$FORCE" != "--force" ] && [ -d "$WT" ]; then
        # A PR-mode ship whose PR was never recorded (merged before fm-pr-check
        # ran, or a yolo/no-CI merge) has no --pr to attach: the done row would
        # otherwise carry no completion link at all. Record what the landed-work
        # gate above proved instead - the worktree branch and its landed commit.
        # --force and a missing worktree prove nothing, so they keep the bare
        # close rather than stamping an unproven landing on the row.
        landed_branch=${TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY:-}
        if [ -z "$landed_branch" ]; then
          landed_branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || true)
          [ "$landed_branch" = HEAD ] && landed_branch=
        fi
        landed_commit=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null || true)
        [ -n "$landed_commit" ] || return 1
        if [ -n "$landed_branch" ]; then
          BACKLOG_DONE_ARGS=(--note "landed branch $landed_branch commit $landed_commit")
        else
          BACKLOG_DONE_ARGS=(--note "landed commit $landed_commit")
        fi
      fi
      ;;
  esac
}

# Closing the backlog item is this script's own last act on the record, not a
# printed instruction for a later turn (bin/fm-backlog-transition-lib.sh owns the
# invariant). This prints what already happened, so the follow-up wording stays
# only where a human still owes the edit.
backlog_refresh_reminder() {
  local backlog_display root backend=markdown
  [ "$KIND" = secondmate ] && return 0
  if root=$(fm_backlog_root "$DATA"); then
    backend=$(fm_tasks_axi_backend "$root") || return 2
  fi
  if [ "$backend" != markdown ]; then
    backlog_display="this home's configured tasks-axi backend (data directory $DATA)"
  elif backlog_display=$(fm_backlog_file "$DATA"); then
    :
  else
    backlog_display="${DATA%/}/backlog.md"
  fi
  if [ "$BACKLOG_CLOSED" = 1 ] && [ "$BACKLOG_TRANSITION" = retain ]; then
    printf '%s\n' "Backlog: $ID stays open in $backlog_display, still held for the captain with its deliverable recorded. Relay the question and close it only with the recorded-answer path (bin/fm-decision-hold.sh)."
  elif [ "$BACKLOG_CLOSED" = 1 ]; then
    printf '%s\n' "Backlog: $ID is closed in $backlog_display. Run bin/fm-tasks-axi.sh ready for dependency-cleared candidates, check date gates, and dispatch only work whose blockers are gone and date is due."
  else
    printf '%s\n' "Backlog: $ID just finished ($BACKLOG_SKIP_REASON). Update $backlog_display - move $ID to Done, keep Done to the 10 most recent, then re-scan Queued and dispatch only work whose blockers are gone and date is due."
  fi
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

removal_target_abs_path() {
  local target=$1
  if [ -d "$target" ]; then
    cd "$target" && pwd -P
  else
    cd "$(dirname "$target")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$target")"
  fi
}

worktree_registered_for_project() {
  local project=$1 target=$2 abs_target listed line listed_abs
  [ -n "$project" ] || return 1
  [ -d "$project" ] || return 1
  git -C "$project" rev-parse --git-dir >/dev/null 2>&1 || return 1
  abs_target=$(removal_target_abs_path "$target")
  listed=$(git -C "$project" -c core.quotePath=false worktree list --porcelain 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      worktree\ *)
        listed_abs=$(removal_target_abs_path "${line#worktree }" 2>/dev/null || true)
        [ "$listed_abs" = "$abs_target" ] && return 0
        ;;
    esac
  done <<EOF
$listed
EOF
  return 1
}

inspectable_git_worktree() {
  local target=$1 top
  [ -n "$target" ] || return 1
  [ -d "$target" ] || return 1
  top=$(git -C "$target" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$top" ] || return 1
  [ -d "$top" ] || return 1
  git -C "$top" rev-parse --git-dir >/dev/null 2>&1
}

retry_wait_secs_is_valid() {
  [[ "$1" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]
}

STALE_WORKTREE_LOCK_AGE_SECS=${FM_STALE_WORKTREE_LOCK_AGE_SECS:-30}
# Bounded patience window for transient index.lock after killing a crew process.
# New knobs are preferred; FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS remains an alias
# for the per-attempt wait so existing tests and operators keep working.
TREEHOUSE_RETURN_LOCK_RETRIES=${FM_TREEHOUSE_RETURN_LOCK_RETRIES:-3}
TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=${FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS:-${FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS:-1}}
if ! retry_wait_secs_is_valid "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"; then
  echo "teardown: invalid treehouse return lock retry wait '$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS'; using 1s" >&2
  TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=1
fi
# Compatibility alias used by the safety-check wait path and older call sites.
STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS
TEARDOWN_TREEHOUSE_LOCK_REFUSED=2
TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED=3
TEARDOWN_PROCEVENT_RESTORE_FAILED=4

# True when treehouse/git stderr shows the transient index.lock "File exists" race.
# Other return failures must not enter the retry path.
treehouse_return_is_index_lock_error() {
  local text=$1
  printf '%s\n' "$text" | grep -Eq "Unable to create ['\"].*index\\.lock['\"]: File exists"
}

# Absolute path to the git index lock for a worktree/repo dir, or empty when it
# cannot be resolved (dir missing or not a git worktree at all).
worktree_git_lock_path() {
  local dir=$1 lock abs_dir
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  lock=$(git -C "$dir" rev-parse --git-path index.lock 2>/dev/null) || return 1
  [ -n "$lock" ] || return 1
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(canonical_existing_dir "$dir") || return 1
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# The lock-staleness proof (lsof holder check, mtime age, fail-safe defaults)
# is owned by bin/fm-lock-lib.sh's fm_lock_is_provably_stale, sourced above.
# Teardown passes the worktree dir as the companion directory and its own
# STALE_WORKTREE_LOCK_AGE_SECS threshold.

worktree_safety_blocked_by_lock() {
  local reason=$1 lock
  lock=$(worktree_git_lock_path "$WT") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 1
  echo "teardown: cannot inspect worktree $WT for $reason while git lock $lock is present; checking whether the lock is stale" >&2
  return 0
}

cleanup_stale_lock_for_safety_check() {
  local dir=$1 lock
  lock=$(worktree_git_lock_path "$dir") || lock=""
  [ -n "$lock" ] && [ -e "$lock" ] || return 0

  echo "teardown: worktree safety check blocked by git lock $lock; waiting ${STALE_WORKTREE_LOCK_RETRY_WAIT_SECS}s and retrying (owning process may be exiting)" >&2
  sleep "$STALE_WORKTREE_LOCK_RETRY_WAIT_SECS"

  if [ ! -e "$lock" ]; then
    echo "teardown: worktree safety check lock cleared on its own; retrying safety checks" >&2
    return 0
  fi

  if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
    rm -f "$lock"
    echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying worktree safety checks" >&2
    return 0
  fi

  echo "teardown: worktree safety check blocked by git lock $lock that is not provably stale (may belong to a live process); leaving it in place" >&2
  return "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
}

# A directory handed back to the Treehouse pool must be role-neutral: the
# markers are gitignored, so a surviving .fm-secondmate-home or
# .fm-secondmate-parent pair would let the next ordinary task occupying the
# slot read as a secondmate home to bin/fm-primary-scope-lib.sh. Only the two
# role marker files are removed; the retirement contract's preserved data/,
# projects/, and config/ content is untouched. A removal failure keeps the
# return unsuccessful, and the pool sweep reports any slot still carrying a marker.
strip_returned_slot_role_markers() {  # <dir>
  local dir=$1 marker failed=
  for marker in .fm-secondmate-home .fm-secondmate-parent; do
    if [ -e "$dir/$marker" ] || [ -L "$dir/$marker" ]; then
      if rm -f -- "$dir/$marker"; then
        echo "teardown: removed secondmate role marker $dir/$marker from the returned slot"
      else
        failed="$failed $dir/$marker"
      fi
    fi
  done
  if [ -n "$failed" ]; then
    echo "teardown: could not remove role marker(s)$failed; refusing to report the returned slot as reusable" >&2
    return 1
  fi
}

# Save the role markers before stripping them so a failed Treehouse return can
# put the slot back in the exact identity state it had before this operation.
snapshot_returned_slot_role_markers() {  # <dir>
  local dir=$1 marker src backup target
  backup=$(umask 077; mktemp -d "${dir%/*}/.fm-secondmate-markers.XXXXXX") || {
    echo "teardown: could not stage secondmate role markers for $dir" >&2
    return 1
  }
  for marker in .fm-secondmate-home .fm-secondmate-parent; do
    src="$dir/$marker"
    if [ -L "$src" ]; then
      target=$(readlink -- "$src") || {
        rm -rf -- "$backup"
        return 1
      }
      ln -s -- "$target" "$backup/$marker" || {
        rm -rf -- "$backup"
        return 1
      }
    elif [ -e "$src" ]; then
      if [ -f "$src" ]; then
        cp -p -- "$src" "$backup/$marker" || {
          rm -rf -- "$backup"
          return 1
        }
      else
        rm -rf -- "$backup"
        echo "teardown: refusing non-file secondmate role marker $src" >&2
        return 1
      fi
    fi
  done
  printf '%s\n' "$backup"
}

restore_returned_slot_role_markers() {  # <dir> <backup>
  local dir=$1 backup=$2 marker src saved tmp
  [ -d "$backup" ] && [ ! -L "$backup" ] || return 1
  for marker in .fm-secondmate-home .fm-secondmate-parent; do
    src="$dir/$marker"
    saved="$backup/$marker"
    if [ -e "$saved" ] || [ -L "$saved" ]; then
      rm -f -- "$src" || return 1
      if [ -L "$saved" ]; then
        ln -s -- "$(readlink -- "$saved")" "$src" || return 1
      else
        tmp=$(umask 077; mktemp "$dir/.${marker}.restore.XXXXXX") || return 1
        if ! cp -p -- "$saved" "$tmp" || ! mv -f -- "$tmp" "$src"; then
          rm -f -- "$tmp"
          return 1
        fi
      fi
    else
      [ ! -e "$src" ] && [ ! -L "$src" ] || rm -f -- "$src" || return 1
    fi
  done
}

finish_failed_treehouse_return() {  # <dir> <marker-backup> <status>
  local dir=$1 backup=$2 status=$3
  if ! restore_returned_slot_role_markers "$dir" "$backup"; then
    echo "teardown: failed to restore secondmate role markers for $dir after Treehouse return failure" >&2
    status=1
  fi
  rm -rf -- "$backup"
  return "$status"
}

# Return a worktree/home via `treehouse return --force`, tolerating a transient or
# stale git index.lock left by a killed crew process. See the script header.
teardown_treehouse_return() {
  local dir=$1 cd_dir=$2 label=$3 post_cleanup_check=${4:-}
  local out lock attempt=0 max_retries lock_desc marker_backup lock_age lock_wait

  marker_backup=$(snapshot_returned_slot_role_markers "$dir") || return 1
  if ! strip_returned_slot_role_markers "$dir"; then
    finish_failed_treehouse_return "$dir" "$marker_backup" 1
    return $?
  fi

  # Capture stdout+stderr so non-lock failures stay visible and lock failures can
  # be matched by signature even when the lock file is already gone mid-check.
  if out=$( ( cd "$cd_dir" && "$SCRIPT_DIR/fm-treehouse-command.sh" return --force "$dir" ) 2>&1 ); then
    [ -n "$out" ] && printf '%s\n' "$out"
    rm -rf -- "$marker_backup"
    return 0
  fi
  [ -n "$out" ] && printf '%s\n' "$out" >&2

  if ! treehouse_return_is_index_lock_error "$out"; then
    finish_failed_treehouse_return "$dir" "$marker_backup" 1
    return $?
  fi

  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ]; then
    lock_desc=$lock
  else
    lock_desc="index.lock"
  fi

  max_retries=$TREEHOUSE_RETURN_LOCK_RETRIES
  case "$max_retries" in ''|*[!0-9]*) max_retries=3 ;; esac

  while [ "$attempt" -lt "$max_retries" ]; do
    attempt=$(( attempt + 1 ))
    echo "teardown: $label return failed with transient git lock ($lock_desc); waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s and retrying ($attempt/${max_retries})" >&2
    sleep "$TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS"

    if out=$( ( cd "$cd_dir" && "$SCRIPT_DIR/fm-treehouse-command.sh" return --force "$dir" ) 2>&1 ); then
      [ -n "$out" ] && printf '%s\n' "$out"
      echo "teardown: $label return succeeded on retry; lock cleared on its own" >&2
      rm -rf -- "$marker_backup"
      return 0
    fi
    [ -n "$out" ] && printf '%s\n' "$out" >&2

    if ! treehouse_return_is_index_lock_error "$out"; then
      echo "teardown: $label return failed with a non-lock error after retry; aborting" >&2
      finish_failed_treehouse_return "$dir" "$marker_backup" 1
      return $?
    fi
  done

  # Refresh lock path after the patience window; it may have appeared, moved, or
  # cleared while we waited.
  lock=$(worktree_git_lock_path "$dir") || lock=""
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    lock_desc=$lock
    # The retry window can end before an orphaned lock reaches the minimum age.
    # Only the shared proof below authorizes removal.
    if ! fm_lock_has_live_holder "$lock" "$dir" && lock_age=$(fm_lock_age "$lock") \
      && [ "$lock_age" -ge 0 ] && [ "$lock_age" -lt "$STALE_WORKTREE_LOCK_AGE_SECS" ] \
      && [[ "$STALE_WORKTREE_LOCK_AGE_SECS" =~ ^[[:space:]]*\+?([0-9]+)[[:space:]]*$ ]]; then
      lock_wait=$(( 10#${BASH_REMATCH[1]} - lock_age ))
      echo "teardown: git lock $lock has no live holder but is ${lock_age}s old; waiting ${lock_wait}s before re-checking staleness" >&2
      sleep "$lock_wait"
    fi
    if fm_lock_is_provably_stale "$lock" "$dir" "$STALE_WORKTREE_LOCK_AGE_SECS"; then
      rm -f "$lock"
      echo "teardown: removed provably-stale git lock $lock (age >= ${STALE_WORKTREE_LOCK_AGE_SECS}s, no live holder) and retrying $label return" >&2
      if [ -n "$post_cleanup_check" ]; then
        if ! "$post_cleanup_check"; then
          echo "teardown: $label return aborted after stale-lock cleanup because safety checks failed" >&2
          finish_failed_treehouse_return "$dir" "$marker_backup" 1
          return $?
        fi
      fi
      if out=$( ( cd "$cd_dir" && "$SCRIPT_DIR/fm-treehouse-command.sh" return --force "$dir" ) 2>&1 ); then
        [ -n "$out" ] && printf '%s\n' "$out"
        echo "teardown: $label return succeeded after stale-lock cleanup" >&2
        rm -rf -- "$marker_backup"
        return 0
      fi
      [ -n "$out" ] && printf '%s\n' "$out" >&2
      echo "teardown: $label return still failing after stale-lock cleanup" >&2
      finish_failed_treehouse_return "$dir" "$marker_backup" 1
      return $?
    fi

    echo "teardown: $label return failed: git lock $lock_desc persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) and is not provably stale (may belong to a live process); leaving it in place" >&2
    finish_failed_treehouse_return "$dir" "$marker_backup" "$TEARDOWN_TREEHOUSE_LOCK_REFUSED"
    return $?
  fi

  echo "teardown: $label return failed: git index.lock signature persisted across ${max_retries} retries (waiting ${TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS}s each) even after the lock file disappeared" >&2
  finish_failed_treehouse_return "$dir" "$marker_backup" 1
  return $?
}

validate_worktree_teardown_safety() {
  local dirty_raw dirty unpushed_raw unpushed DEFAULT unmerged_raw unmerged branch proof_error
  [ -d "$WT" ] || return 0
  [ "$FORCE" != "--force" ] || return 0
  case "$KIND" in
    secondmate|scout) return 0 ;;
  esac

  if ! dirty_raw=$(git -C "$WT" status --porcelain --untracked-files=all 2>/dev/null); then
    if worktree_safety_blocked_by_lock "uncommitted changes"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for uncommitted changes." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  dirty=$(printf '%s\n' "$dirty_raw" \
    | fm_pool_ignorable_porcelain_filter \
    | grep -vE '^\?\? (\.claude/|\.fm-(grok|kimi|hermes)-turnend$)' \
    | head -1 || true)

  if ! unpushed_raw=$(git -C "$WT" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null); then
    if worktree_safety_blocked_by_lock "commits not on a remote"; then
      return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
    fi
    echo "REFUSED: cannot inspect worktree $WT for commits not on a remote." >&2
    echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
    return 1
  fi
  unpushed=$(printf '%s\n' "$unpushed_raw" | head -5)

  if [ -n "$unpushed" ] && [ "$MODE" = local-only ]; then
    DEFAULT=$(default_branch) || { echo "REFUSED: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master." >&2; return 1; }
    if ! unmerged_raw=$(git -C "$WT" log --oneline HEAD --not "$DEFAULT" -- 2>/dev/null); then
      if worktree_safety_blocked_by_lock "commits not on $DEFAULT"; then
        return "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED"
      fi
      echo "REFUSED: cannot inspect worktree $WT for commits not on $DEFAULT." >&2
      echo "Restore the git index state, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
    unmerged=$(printf '%s\n' "$unmerged_raw" | head -5)
    if [ -n "$dirty" ] || [ -n "$unmerged" ]; then
      echo "REFUSED: local-only worktree $WT has work not yet merged into $DEFAULT and not on any remote." >&2
      [ -n "$dirty" ] && echo "uncommitted changes present" >&2
      [ -n "$unmerged" ] && printf 'commits not yet on %s:\n%s\n' "$DEFAULT" "$unmerged" >&2
      echo "Merge the branch into local $DEFAULT first (bin/fm-merge-local.sh after the captain approves), or push to a fork/remote, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  elif [ -n "$dirty" ]; then
    echo "REFUSED: worktree $WT has uncommitted changes." >&2
    echo "uncommitted changes present" >&2
    echo "Commit them (or get the captain's explicit OK to discard, then --force)." >&2
    return 1
  elif [ -n "$unpushed" ]; then
    branch=${TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY:-}
    if [ -z "$branch" ]; then
      branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
      TEARDOWN_WORKTREE_BRANCH_FOR_SAFETY=$branch
    fi
    if ! work_is_landed "$branch"; then
      proof_error=${CONTENT_LANDED_PROOF_ERROR:-}
      if [ -n "$PATCH_ID_PROOF_ERROR" ]; then
        proof_error=${proof_error:+$proof_error; }$PATCH_ID_PROOF_ERROR
      fi
      if [ -n "$proof_error" ]; then
        echo "REFUSED: content-landed proof unavailable for worktree $WT: $proof_error." >&2
        echo "Restore or upgrade Git and retry the content check." >&2
      else
        echo "REFUSED: worktree $WT has work not on any remote and not landed." >&2
      fi
      printf 'unpushed commits:\n%s\n' "$unpushed" >&2
      echo "Push the branch, land its PR, or get the captain's explicit OK to discard, then --force." >&2
      return 1
    fi
  fi
}

# Fix 1 (see script header): does the active-or-most-recent no-mistakes run in
# worktree $1 belong to THIS task, and is it parked at a gate awaiting an agent
# that is about to be removed? Prints nothing; returns 0 only on a genuine
# match so the caller knows it is safe to abort - never a guess.
NM_TEARDOWN_TIMEOUT=${FM_TEARDOWN_NM_TIMEOUT:-10}
case "$NM_TEARDOWN_TIMEOUT" in ''|*[!0-9]*) NM_TEARDOWN_TIMEOUT=10 ;; esac
TASK_RUN_ID=
task_status_is_own_parked_run() {  # <worktree> <axi-status-output>
  local wt=$1 out=$2 branch run_id run_branch run_head status outcome awaiting has_gate
  TASK_RUN_ID=
  branch=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null) || return 1
  [ -n "$branch" ] || return 1
  [ -n "$out" ] || return 1
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")
  [ -n "$run_id" ] || return 1
  run_branch=$(fm_nm_strip_quotes "$(fm_nm_field "$out" branch)")
  [ -n "$run_branch" ] && [ "$run_branch" = "$branch" ] || return 1
  run_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head)")
  fm_nm_head_matches_worktree "$wt" "$run_head" || return 1
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  [ -z "$outcome" ] || return 1
  status=$(fm_nm_strip_quotes "$(fm_nm_field "$out" status)")
  awaiting=$(printf '%s\n' "$out" | grep -E '^[[:space:]]*awaiting_agent:' | head -1 || true)
  has_gate=$(printf '%s\n' "$out" | grep -Eq '^[[:space:]]*gate:[[:space:]]*' && echo 1 || echo 0)
  case "$status" in
    awaiting_approval|fix_review) TASK_RUN_ID=$run_id; return 0 ;;
  esac
  if [ -n "$awaiting" ] || [ "$has_gate" = 1 ]; then
    TASK_RUN_ID=$run_id
    return 0
  fi
  return 1
}

task_run_is_own_parked_run() {  # <worktree>
  local wt=$1 out
  # Accepted best-effort residual: query failures stay fail-open because making
  # no-mistakes availability a prerequisite would block ship tasks with no run.
  out=$(fm_nm_run "$wt" "$NM_TEARDOWN_TIMEOUT" axi status)
  task_status_is_own_parked_run "$wt" "$out"
}

task_status_is_terminal_run() {  # <axi-status-output> <run-id>
  local out=$1 expected_id=$2 run_id outcome
  run_id=$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")
  [ "$run_id" = "$expected_id" ] || return 1
  outcome=$(fm_nm_strip_quotes "$(fm_nm_field "$out" outcome)")
  case "$outcome" in
    cancelled|failed|passed|checks-passed|passed-with-override|passed-with-skips) return 0 ;;
  esac
  return 1
}

task_status_is_run_not_found() {  # <status-error> <run-id>
  local actual expected
  actual=$(fm_nm_trim "$1")
  expected=$(printf 'error: "run \\"%s\\" not found"' "$2")
  [ "$actual" = "$expected" ]
}

# Abort THIS task's own parked no-mistakes run before the worker that would
# have answered its gate is removed, so no run is left orphaned holding a
# fleet slot. Only KIND=ship drives a no-mistakes validation of its own
# worktree (scouts and secondmates never do, mirroring bin/fm-crew-state.sh);
# a run not attributed to this exact branch+head is left completely alone.
conclude_task_no_mistakes_run() {  # <worktree>
  local wt=$1 out run_id
  [ "$KIND" = ship ] || return 0
  [ -d "$wt" ] || return 0
  command -v no-mistakes >/dev/null 2>&1 || return 0
  task_run_is_own_parked_run "$wt" || return 0
  run_id=$TASK_RUN_ID
  echo "teardown: no-mistakes run for $ID is parked at a gate; aborting before the worker is removed" >&2
  # Accepted best-effort residual: abort supports run-id targeting but no atomic
  # live-state condition; fully closing the resume race needs upstream compare-and-cancel.
  fm_nm_run_checked "$wt" "$NM_TEARDOWN_TIMEOUT" axi abort --run "$run_id" >/dev/null 2>&1 || true
  if out=$(fm_nm_run_bounded "$wt" "$NM_TEARDOWN_TIMEOUT" axi status --run "$run_id" 2>&1); then
    task_status_is_terminal_run "$out" "$run_id" && return 0
  elif task_status_is_run_not_found "$out" "$run_id"; then
    return 0
  fi
  echo "REFUSED: no-mistakes run for $ID is still parked after axi abort; confirm it stopped (no-mistakes axi status) or abort it manually (no-mistakes axi abort --run <id>) before retrying teardown." >&2
  return 1
}

# Fix 2 (see script header): pids of every process whose CURRENT WORKING
# DIRECTORY is exactly $1 or under it, from one bounded system-wide `lsof -a
# -d cwd` scan (never the recursive +D file-tree walk, which lsof itself
# documents as slow). Never $$ (this script's own pid). Empty output when
# nothing matches; failure means the scan could not establish a safe result.
pids_with_cwd_under() {  # <dir>
  local dir=$1 out pid path line
  [ -n "$dir" ] && [ -d "$dir" ] || return 0
  dir=$(cd "$dir" && pwd -P) || return 1
  out=$(lsof -a -d cwd -Fpn 2>/dev/null) || return 1
  [ -n "$out" ] || return 0
  pid=
  while IFS= read -r line; do
    case "$line" in
      p*)
        pid=${line#p}
        case "$pid" in ''|*[!0-9]*) return 1 ;; esac
        ;;
      fcwd) [ -n "$pid" ] || return 1 ;;
      n*)
        [ -n "$pid" ] || return 1
        path=${line#n}
        case "$path" in
          "$dir"|"$dir"/*)
            [ -n "$pid" ] && [ "$pid" != "$$" ] && printf '%s\n' "$pid"
            ;;
        esac
        ;;
      '') ;;
      *) return 1 ;;
    esac
  done <<EOF
$out
EOF
}

# A persistent Hermes launch inherits one task-unique lifecycle token through
# its Python launcher, Node TUI, and gateway. The token finds the TUI process
# even though its cwd is Hermes' installation directory, while the ordinary
# cwd scan and descendant closure cover gateway children whose sanitized MCP
# environments no longer carry it. A /proc that exposes no readable environ at
# all (a stripped mount, or a procfs that has no such file) proves nothing, so
# it falls through to the portable ps environment scan instead of reporting an
# empty owned set.
# One bounded listing of every process with its environment. Which ps form
# carries the environment is platform-specific and cannot be decided from exit
# status: on Darwin the bundled BSD `e` in `axeww` resolves to `-e`, documented
# as identical to `-A`, so that form succeeds while printing no environment at
# all. Every candidate is therefore run until one passes a positive control -
# this shell's own row must carry its exported PATH - and the function fails
# closed only after all of them have been tried and rejected.
ps_rows_show_environment() {  # <rows>
  local rows=$1 row pid
  [ -n "$rows" ] || return 1
  while IFS= read -r row; do
    pid=${row#"${row%%[![:space:]]*}"}
    pid=${pid%%[[:space:]]*}
    [ "$pid" = "$$" ] || continue
    case " $row " in
      *" PATH="*) return 0 ;;
    esac
  done <<EOF
$rows
EOF
  return 1
}

ps_rows_with_environment() {
  local attempt out
  local -a args
  for attempt in 'axeww' '-A -E -ww' '-A -E'; do
    read -r -a args <<< "$attempt"
    out=$(LC_ALL=C ps "${args[@]}" -o pid=,command= 2>/dev/null) || continue
    ps_rows_show_environment "$out" || continue
    printf '%s\n' "$out"
    return 0
  done
  return 1
}

pids_with_env_marker() {  # <name> <value>
  local name=$1 value=$2 proc_root proc_dir pid entry out line readable
  case "$name" in ''|*[!A-Z0-9_]*) return 1 ;; esac
  case "$value" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -d "$proc_root" ]; then
    readable=0
    for proc_dir in "$proc_root"/[0-9]*; do
      [ -d "$proc_dir" ] || continue
      pid=${proc_dir##*/}
      [ "$pid" != "$$" ] || continue
      [ -r "$proc_dir/environ" ] || continue
      readable=1
      while IFS= read -r -d '' entry; do
        if [ "$entry" = "$name=$value" ]; then
          printf '%s\n' "$pid"
          break
        fi
      done < "$proc_dir/environ" 2>/dev/null || true
    done
    [ "$readable" -eq 0 ] || return 0
  fi
  out=$(ps_rows_with_environment) || return 1
  while IFS= read -r line; do
    case " $line " in
      *" $name=$value "*) ;;
      *) continue ;;
    esac
    pid=${line#"${line%%[![:space:]]*}"}
    pid=${pid%%[[:space:]]*}
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$pid" != "$$" ] || continue
    printf '%s\n' "$pid"
  done <<EOF
$out
EOF
}

task_pids_expand_descendants() {  # <seed-pid-list>
  local seeds=$1 table out
  [ -n "$seeds" ] || return 0
  table=$(LC_ALL=C ps -e -o pid=,ppid=,state= 2>/dev/null) \
    || table=$(LC_ALL=C ps -e -o pid=,ppid= 2>/dev/null) || return 1
  out=$(printf '%s\n@\n%s\n' "$seeds" "$table" | awk -v self="$$" '
    BEGIN { seeding = 1 }
    seeding {
      if ($0 == "@") { seeding = 0; next }
      if ($1 ~ /^[0-9]+$/) owned[$1] = 1
      next
    }
    {
      if (NF < 2 || $1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/) next
      if (NF >= 3 && $3 ~ /^Z/) { zombie[$1] = 1; next }
      if ($1 == self) next
      kids[$2] = kids[$2] " " $1
    }
    END {
      n = 0
      for (p in owned) queue[n++] = p
      for (i = 0; i < n; i++) {
        cnt = split(kids[queue[i]], child, " ")
        for (j = 1; j <= cnt; j++) {
          c = child[j]
          if (c == "" || (c in owned)) continue
          owned[c] = 1
          queue[n++] = c
        }
      }
      for (p in owned) if (!(p in zombie)) print p
    }
  ') || return 1
  printf '%s\n' "$out" | grep -E '^[0-9]+$' | sort -un || true
}

task_process_identity() {  # <pid>
  local pid=$1 proc_root stat_line starttime state value
  local -a stat_fields
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 20 ] || return 1
    case "${stat_fields[0]}" in Z*) return 1 ;; esac
    starttime=${stat_fields[19]}
    case "$starttime" in ''|*[!0-9]*) return 1 ;; esac
    printf 'starttime=%s\n' "$starttime"
    return 0
  fi
  state=$(LC_ALL=C ps -p "$pid" -o state= 2>/dev/null) || state=
  state=$(fm_nm_trim "$state")
  case "$state" in Z*) return 1 ;; esac
  value=$(LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null) || return 1
  value=$(fm_nm_trim "$value")
  [ -n "$value" ] || return 1
  case "$value" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf 'lstart=%s\n' "$value"
}

task_process_identity_matches() {  # <pid> <identity>
  local current
  current=$(task_process_identity "$1") || return 1
  [ "$current" = "$2" ]
}

task_pid_list_contains() {  # <pid-list> <pid>
  printf '%s\n' "$1" | grep -Fxq "$2"
}

task_pids_under_roots() {  # <dir>...
  TASK_PIDS=
  TASK_PIDS_FAILED_DIR=
  local dir dir_pids pids=""
  for dir in "$@"; do
    [ -n "$dir" ] || continue
    if ! dir_pids=$(pids_with_cwd_under "$dir"); then
      TASK_PIDS_FAILED_DIR=$dir
      return 1
    fi
    pids="$pids
$dir_pids"
  done
  TASK_PIDS=$(printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -un || true)
}

# A pid whose process identity cannot be read is already gone: it exited, or
# it is defunct and only its parent's missing wait() keeps the slot. Neither is
# a live owned process, and keeping such a pid in the owned set turns an
# unreaped zombie into a permanent refusal - including on a degraded ps table
# with no state column, where the descendant closure cannot see it is defunct.
# A pid that is still alive but whose state cannot be read is a different case
# and must never be dropped: it stays in the set so the identity check refuses
# and preserves the records rather than removing a worktree underneath it.
task_pid_is_defunct() {  # <pid>
  local pid=$1 proc_root stat_line state
  local -a stat_fields
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -r "$proc_root/$pid/stat" ]; then
    stat_line=$(cat "$proc_root/$pid/stat" 2>/dev/null) || return 1
    read -r -a stat_fields <<< "${stat_line##*)}"
    [ "${#stat_fields[@]}" -ge 1 ] || return 1
    case "${stat_fields[0]}" in Z*) return 0 ;; esac
    return 1
  fi
  state=$(LC_ALL=C ps -p "$pid" -o state= 2>/dev/null) || return 1
  state=$(fm_nm_trim "$state")
  case "$state" in Z*) return 0 ;; esac
  return 1
}

task_pids_alive_only() {  # <pid-list>
  local pid
  while IFS= read -r pid; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    if task_process_identity "$pid" >/dev/null 2>&1; then
      printf '%s\n' "$pid"
      continue
    fi
    task_pid_is_defunct "$pid" && continue
    kill -0 "$pid" 2>/dev/null || continue
    printf '%s\n' "$pid"
  done <<EOF
$1
EOF
}

task_pids_for_reap() {  # <dir>...
  local cwd_pids marker_pids expanded
  TASK_PIDS_FAILED_DIR=
  if command -v lsof >/dev/null 2>&1; then
    task_pids_under_roots "$@" || return 1
    cwd_pids=$TASK_PIDS
  else
    cwd_pids=
  fi
  if [ -z "${TASK_HERMES_OWNER_TOKEN:-}" ]; then
    TASK_PIDS=$(task_pids_alive_only "$cwd_pids" | sort -un || true)
    return 0
  fi
  marker_pids=$(pids_with_env_marker FM_HERMES_TASK_TOKEN "$TASK_HERMES_OWNER_TOKEN") || {
    TASK_PIDS_FAILED_DIR='Hermes owner marker'
    return 1
  }
  expanded=$(task_pids_expand_descendants "$marker_pids") || {
    TASK_PIDS_FAILED_DIR='task descendant tree'
    return 1
  }
  TASK_PIDS=$(task_pids_alive_only "$(printf '%s\n%s\n' "$cwd_pids" "$expanded")" \
    | sort -un || true)
}

verified_hermes_owner_token() {
  local harness meta_token state_token hermes_home registry state_real session_file
  harness=$(meta_value "$META" harness)
  [ "$harness" = hermes ] || return 3
  meta_token=$(meta_value "$META" hermes_owner_token)
  [ -n "$meta_token" ] || return 4
  case "$meta_token" in fm.????????????) ;; *) return 1 ;; esac
  case "$meta_token" in *[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -f "$STATE/$ID.hermes-turnend-token" ] \
    && [ ! -L "$STATE/$ID.hermes-turnend-token" ] || return 1
  [ "$(wc -l < "$STATE/$ID.hermes-turnend-token" 2>/dev/null | tr -d '[:space:]')" = 1 ] \
    || return 1
  state_token=$(cat "$STATE/$ID.hermes-turnend-token" 2>/dev/null) || return 1
  [ "$state_token" = "$meta_token" ] || return 1
  hermes_home=$(meta_value "$META" hermes_home)
  case "$hermes_home" in /*) ;; *) return 1 ;; esac
  registry="$hermes_home/fm-turn-end.d/$meta_token"
  if [ ! -e "$registry" ] && [ ! -L "$registry" ]; then
    return 4
  fi
  [ -f "$registry" ] && [ ! -L "$registry" ] || return 1
  command -v jq >/dev/null 2>&1 || return 4
  state_real=$(canonical_existing_dir "$STATE") || return 1
  session_file="$state_real/$ID.hermes-session"
  jq -e --arg id "$ID" --arg state "$state_real" --arg session_file "$session_file" \
    '.id == $id and .state == $state and .session_file == $session_file' \
    "$registry" >/dev/null 2>&1 || return 1
  printf '%s\n' "$meta_token"
}

report_task_process_scan_failure() {
  case "${TASK_PIDS_FAILED_DIR:-}" in
    'Hermes owner marker'|'task descendant tree')
      echo "REFUSED: cannot determine owned processes from the $TASK_PIDS_FAILED_DIR for $ID; preserving the endpoint, worktree, and task records for manual inspection or retry." >&2
      ;;
    *)
      echo "REFUSED: cannot determine leaked processes under ${TASK_PIDS_FAILED_DIR:-<missing>} for $ID (lsof failed); preserving the worktree/tasktmp for manual inspection or retry." >&2
      ;;
  esac
}

discover_task_backend_process_group() {  # <label>
  local label=$1 leader leader_start pgid current_pgid own_pgid table
  if [ "$BACKEND" != tmux ]; then
    echo "REFUSED: lsof is unavailable; cannot resolve a process-group fallback for $BACKEND task $ID" >&2
    return 1
  fi
  leader=$(tmux display-message -p -t "$T" '#{pane_pid}' 2>/dev/null) || leader=""
  case "$leader" in ''|*[!0-9]*)
    echo "REFUSED: lsof is unavailable; cannot resolve the tmux pane process group for $ID" >&2
    return 1
    ;;
  esac
  leader_start=$(task_process_identity "$leader") || {
    echo "REFUSED: lsof is unavailable; cannot identify the tmux pane process group for $ID" >&2
    return 1
  }
  pgid=$(ps -o pgid= -p "$leader" 2>/dev/null) || pgid=""
  pgid=$(printf '%s' "$pgid" | tr -d '[:space:]')
  case "$pgid" in ''|*[!0-9]*|0|1)
    echo "REFUSED: lsof is unavailable; cannot resolve the tmux pane process group for $ID" >&2
    return 1
    ;;
  esac
  own_pgid=$(ps -o pgid= -p "$$" 2>/dev/null) || own_pgid=""
  own_pgid=$(printf '%s' "$own_pgid" | tr -d '[:space:]')
  if [ "$pgid" = "$own_pgid" ]; then
    echo "REFUSED: lsof is unavailable; refusing to signal teardown's own process group for $ID" >&2
    return 1
  fi
  task_process_identity_matches "$leader" "$leader_start" || return 1
  current_pgid=$(ps -o pgid= -p "$leader" 2>/dev/null) || current_pgid=""
  current_pgid=$(printf '%s' "$current_pgid" | tr -d '[:space:]')
  [ "$current_pgid" = "$pgid" ] || return 1
  table=$(LC_ALL=C ps -e -o pid=,pgid= 2>/dev/null) || return 1
  task_process_identity_matches "$leader" "$leader_start" || return 1
  TASK_BACKEND_PIDS=$(printf '%s\n' "$table" | awk -v pgid="$pgid" '$2 == pgid { print $1 }')
  task_pid_list_contains "$TASK_BACKEND_PIDS" "$leader" || return 1
  echo "teardown: reaping leaked $label process group for $ID: $pgid (recorded before endpoint close)" >&2
}

# Reap every process rooted (by cwd) under this task's own worktree or tasktmp
# - both unique per task and never shared - before either is removed. TERM
# first, then KILL after a short grace period for anything still alive; a
# process that exits on its own between the two passes is simply absent from
# the recheck. Every process proven owned in a pass is remembered by pid AND
# process identity, so a child that reparents to init when its parent exits on
# TERM stays under enforcement instead of vanishing from the post-TERM
# ownership rescan. The header owns discovery ordering and the missing-lsof
# fallback; a scan error refuses further cleanup.
REAP_TRACKED_PIDS=()
REAP_TRACKED_IDENTITIES=()

reap_merge_pid_lists() {  # <pid-list>...
  printf '%s\n' "$@" | grep -E '^[0-9]+$' | sort -un || true
}

reap_track_process() {  # <pid> <identity>
  local i
  if [ "${#REAP_TRACKED_PIDS[@]}" -gt 0 ]; then
    for i in "${!REAP_TRACKED_PIDS[@]}"; do
      if [ "${REAP_TRACKED_PIDS[$i]}" = "$1" ] \
         && [ "${REAP_TRACKED_IDENTITIES[$i]}" = "$2" ]; then
        return 0
      fi
    done
  fi
  REAP_TRACKED_PIDS+=("$1")
  REAP_TRACKED_IDENTITIES+=("$2")
}

reap_pid_is_tracked() {  # <pid>
  local i
  [ "${#REAP_TRACKED_PIDS[@]}" -gt 0 ] || return 1
  for i in "${!REAP_TRACKED_PIDS[@]}"; do
    if [ "${REAP_TRACKED_PIDS[$i]}" = "$1" ]; then
      return 0
    fi
  done
  return 1
}

reap_tracked_survivors() {
  local i
  [ "${#REAP_TRACKED_PIDS[@]}" -gt 0 ] || return 0
  for i in "${!REAP_TRACKED_PIDS[@]}"; do
    if task_process_identity_matches "${REAP_TRACKED_PIDS[$i]}" "${REAP_TRACKED_IDENTITIES[$i]}"; then
      printf '%s\n' "${REAP_TRACKED_PIDS[$i]}"
    fi
  done
  return 0
}

reap_process_identity() {
  local i
  if [ "${#REAP_TRACKED_PIDS[@]}" -gt 0 ]; then
    for i in "${!REAP_TRACKED_PIDS[@]}"; do
      if [ "${REAP_TRACKED_PIDS[$i]}" = "$1" ]; then
        printf '%s\n' "${REAP_TRACKED_IDENTITIES[$i]}"
        return 0
      fi
    done
  fi
  task_process_identity "$1"
}

discover_task_worktree_processes() {
  local label=$1 pids pid identity
  shift
  REAP_TRACKED_PIDS=()
  REAP_TRACKED_IDENTITIES=()
  TASK_BACKEND_PIDS=
  if ! command -v lsof >/dev/null 2>&1; then
    discover_task_backend_process_group "$label" || return 1
  fi
  if ! task_pids_for_reap "$@"; then
    report_task_process_scan_failure
    return 1
  fi
  pids=$(reap_merge_pid_lists "$TASK_PIDS" "$TASK_BACKEND_PIDS")
  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if identity=$(task_process_identity "$pid"); then
      reap_track_process "$pid" "$identity"
    elif ! task_pid_is_defunct "$pid" && kill -0 "$pid" 2>/dev/null; then
      echo "REFUSED: cannot verify leaked process $pid identity for $ID; preserving the worktree/tasktmp for manual inspection or retry." >&2
      return 1
    fi
  done <<EOF
$pids
EOF
}

reap_task_worktree_processes() {  # <label> <dir>...
  local label=$1 pids pid identity i pass=1 max_passes=3
  local -a tracked_pids tracked_identities remaining_pids remaining_identities
  shift
  while [ "$pass" -le "$max_passes" ]; do
    if ! task_pids_for_reap "$@"; then
      report_task_process_scan_failure
      return 1
    fi
    pids=$(reap_merge_pid_lists "$TASK_PIDS" "$(reap_tracked_survivors)")
    [ -n "$pids" ] || return 0
    tracked_pids=()
    tracked_identities=()
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      if ! identity=$(reap_process_identity "$pid"); then
        if ! task_pids_for_reap "$@"; then
          report_task_process_scan_failure
          return 1
        fi
        if task_pid_list_contains "$TASK_PIDS" "$pid"; then
          echo "REFUSED: cannot verify leaked process $pid identity for $ID; preserving the worktree/tasktmp for manual inspection or retry." >&2
          return 1
        fi
        continue
      fi
      tracked_pids+=("$pid")
      tracked_identities+=("$identity")
      reap_track_process "$pid" "$identity"
    done <<EOF
$pids
EOF
    if [ "${#tracked_pids[@]}" -eq 0 ]; then
      pass=$((pass + 1))
      continue
    fi
    echo "teardown: reaping leaked $label process(es) for $ID: $(printf '%s' "$pids" | tr '\n' ' ')" >&2
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_process_identity_matches "$pid" "$identity"; then
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    sleep 1
    if ! task_pids_for_reap "$@"; then
      report_task_process_scan_failure
      return 1
    fi
    while IFS= read -r pid; do
      [ -n "$pid" ] || continue
      reap_pid_is_tracked "$pid" && continue
      identity=$(reap_process_identity "$pid") || continue
      reap_track_process "$pid" "$identity"
    done <<EOF
$TASK_PIDS
EOF
    remaining_pids=()
    remaining_identities=()
    for i in "${!tracked_pids[@]}"; do
      pid=${tracked_pids[$i]}
      identity=${tracked_identities[$i]}
      if task_process_identity_matches "$pid" "$identity"; then
        remaining_pids+=("$pid")
        remaining_identities+=("$identity")
      fi
    done
    if [ "${#remaining_pids[@]}" -gt 0 ]; then
      echo "teardown: force-killing leaked $label process(es) for $ID: ${remaining_pids[*]}" >&2
      for i in "${!remaining_pids[@]}"; do
        pid=${remaining_pids[$i]}
        identity=${remaining_identities[$i]}
        if task_process_identity_matches "$pid" "$identity"; then
          kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    fi
    pass=$((pass + 1))
  done
  if ! task_pids_for_reap "$@"; then
    report_task_process_scan_failure
    return 1
  fi
  pids=$(reap_merge_pid_lists "$TASK_PIDS" "$(reap_tracked_survivors)")
  [ -z "$pids" ] && return 0
  echo "REFUSED: leaked $label processes for $ID remain after $max_passes reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2
  return 1
}

process_env_value() {  # <pid> <name>
  local pid=$1 name=$2 environ entry row
  environ="${FM_PROC_ROOT_OVERRIDE:-/proc}/$pid/environ"
  if [ -r "$environ" ]; then
    while IFS= read -r -d '' entry; do
      case "$entry" in "$name="*) printf '%s\n' "${entry#*=}"; return 0 ;; esac
    done 2>/dev/null < "$environ"
    return 1
  fi
  row=$(ps_rows_with_environment | awk -v pid="$pid" '$1 == pid') || return 1
  case " $row " in *" $name="*) ;; *) return 1 ;; esac
  row=${row##*" $name="}
  printf '%s\n' "${row%% *}"
}

process_table_with_args() {
  LC_ALL=C ps -e -ww -o pid=,args= 2>/dev/null
}

# Fix 3 (see script header). A subshell body keeps its process tracking and any
# failure out of the teardown it must never block.
stop_task_browser_sessions() (  # <task-id> <state-dir>
  id=$1
  failed=0
  leaders=
  profiles=
  REAP_TRACKED_PIDS=()
  REAP_TRACKED_IDENTITIES=()
  inbox="$(canonical_existing_dir "$2")/$id.inbox" || return 1
  table=$(process_table_with_args) || return 1
  candidates=$(printf '%s\n' "$table" | awk '
    / [^ ]*\/chrome-devtools-axi-bridge\.(js|ts)( |$)/ { print $1, "CHROME_DEVTOOLS_AXI_SESSION"; next }
    $2 ~ /(^|\/)agent-browser-(linux|darwin)[^\/]*$/ { print $1, "AGENT_BROWSER_SESSION" }
  ') || return 1
  while read -r leader session_var; do
    [ -n "$leader" ] || continue
    leader_identity=$(task_process_identity "$leader") || continue
    [ "$(process_env_value "$leader" FM_TASK_ID)" = "$id" ] || continue
    [ "$(process_env_value "$leader" FM_TASK_INBOX)" = "$inbox" ] || continue
    session=$(process_env_value "$leader" "$session_var")
    case "$session" in ''|default) continue ;; esac
    tree=$(task_pids_expand_descendants "$leader") || { failed=1; continue; }
    session_profiles=$(printf '%s\n@\n%s\n' "$tree" "$table" | awk '
      !listing { if ($0 == "@") listing = 1; else owned[$1] = 1; next }
      ($1 in owned) && match($0, / --user-data-dir=[^ ]+/) {
        print substr($0, RSTART + 17, RLENGTH - 17)
      }
    ' | sort -u)
    [ -n "$session_profiles" ] || continue
    disposable=1
    while IFS= read -r profile; do
      case "${profile##*/}" in
        puppeteer_dev_chrome_profile-??????) ;;
        agent-browser-chrome-????????-????-????-????-????????????) ;;
        agent-browser-profile-????????-????-????-????-????????????) ;;
        *) disposable=0 ;;
      esac
    done <<EOF
$session_profiles
EOF
    [ "$disposable" -eq 1 ] || continue
    while IFS= read -r pid; do
      identity=$(task_process_identity "$pid") || continue
      reap_track_process "$pid" "$identity"
    done <<EOF
$tree
EOF
    task_process_identity_matches "$leader" "$leader_identity" || continue
    echo "teardown: stopping browser session $session of $id" >&2
    kill -TERM "$leader" 2>/dev/null || true
    leaders="$leaders $leader"
    profiles="$profiles$session_profiles
"
  done <<EOF
$candidates
EOF
  [ -n "$leaders" ] || return "$failed"

  tries=0
  while [ "$tries" -lt 25 ] && [ -n "$(reap_tracked_survivors)" ]; do
    sleep 0.2
    tries=$((tries + 1))
  done
  for pid in $(reap_tracked_survivors); do
    kill -KILL "$pid" 2>/dev/null || true
  done
  tries=0
  while [ "$tries" -lt 10 ] && [ -n "$(reap_tracked_survivors)" ]; do
    sleep 0.2
    tries=$((tries + 1))
  done
  [ -z "$(reap_tracked_survivors)" ] || failed=1

  table=$(process_table_with_args) || return 1
  while IFS= read -r profile; do
    [ -d "$profile" ] && [ ! -L "$profile" ] && [ -O "$profile" ] || continue
    if printf '%s\n' "$table" | grep -Fq -- " --user-data-dir=$profile"; then
      failed=1
      continue
    fi
    rm -rf -- "$profile" || failed=1
  done <<EOF
$profiles
EOF
  return "$failed"
)

stop_task_browser_sessions_or_warn() {  # <task-id> <state-dir>
  stop_task_browser_sessions "$1" "$2" \
    || echo "warning: could not stop every browser session or remove every temp profile of $1; continuing teardown" >&2
}

require_orca_worktree_path_match() {
  local worktree_id=$1 inspected=$2 resolved inspected_abs resolved_abs
  resolved=$(fm_backend_worktree_path orca "$worktree_id") || {
    echo "REFUSED: cannot resolve Orca worktree id $worktree_id to a path; preserving metadata." >&2
    return 1
  }
  inspected_abs=$(canonical_existing_dir "$inspected") || {
    echo "REFUSED: cannot canonicalize inspected worktree ${inspected:-<missing>}; preserving metadata." >&2
    return 1
  }
  resolved_abs=$(canonical_existing_dir "$resolved") || {
    echo "REFUSED: Orca worktree id $worktree_id resolved to uninspectable path ${resolved:-<missing>}; preserving metadata." >&2
    return 1
  }
  if [ "$resolved_abs" != "$inspected_abs" ]; then
    echo "REFUSED: Orca worktree id $worktree_id resolves to $resolved_abs, not inspected worktree $inspected_abs." >&2
    echo "Cannot verify dirty or unlanded work for the worktree Orca would remove; preserving metadata." >&2
    return 1
  fi
}

require_orca_worktree_path_match_if_present() {
  local worktree_id=$1 inspected=$2
  [ -n "$inspected" ] && [ -e "$inspected" ] || return 0
  require_orca_worktree_path_match "$worktree_id" "$inspected"
}

# The task's own live slot, canonicalized, or empty when this record has no slot
# to release (a secondmate home, a record with no worktree=, or a path that is
# already gone). Every slot-ownership check below is scoped to that value, so a
# record with nothing live to return skips them rather than refusing.
teardown_live_slot_path() {
  [ "$KIND" != secondmate ] || return 1
  fm_treehouse_pool_slot "$PROJ" "$WT" || return 1
  canonical_existing_dir "$WT"
}

require_exclusive_worktree_slot_record() {
  local record_meta=$1 record_id=$2 record_state=$3 worktree=$4
  local slot state_dir other other_id field other_path other_slot
  slot=$(canonical_existing_dir "$worktree") || return 0
  collect_local_firstmate_states "$record_state" || return 1
  for state_dir in "${TREEHOUSE_OWNER_STATES[@]}"; do
    for other in "$state_dir"/*.meta; do
      [ -f "$other" ] && [ ! -L "$other" ] || continue
      [ "$other" != "$record_meta" ] || continue
      other_id=$(basename "$other" .meta)
      for field in worktree home; do
        other_path=$(fm_meta_get "$other" "$field")
        [ -n "$other_path" ] || continue
        other_slot=$(canonical_existing_dir "$other_path") || continue
        [ "$other_slot" = "$slot" ] || continue
        echo "REFUSED: task $record_id's recorded worktree $slot is also task $other_id's recorded $field." >&2
        echo "Returning that pool slot would kill $other_id's processes and reset its copy, so nothing was changed - not even with --force." >&2
        echo "Reconcile whichever record is wrong (bin/fm-crew-state.sh $record_id; bin/fm-crew-state.sh $other_id), then re-run teardown." >&2
        return 1
      done
    done
  done
}

require_exclusive_task_worktree_slot() {
  local slot
  slot=$(teardown_live_slot_path) || return 0
  require_exclusive_worktree_slot_record "$META" "$ID" "$STATE" "$slot"
}

# Positive slot ownership, read from the claim the task that took the slot wrote
# into the slot itself (bin/fm-wake-lib.sh owns the claim and its states).
#
# The record scan above proves that no OTHER task record names this slot. It
# cannot prove that THIS record is not the stale one, because the task that took
# the slot next may leave no record this scan can reach: its own worker may have
# exited and its record been cleaned up, or it may belong to a home this machine
# does not register. The claim closes that gap from the other side - it names the
# task that actually took the slot, and it is written under the same project lock
# that allocates it - so a claim naming another task is proof the slot was
# reassigned after this record was written.
#
# A claim naming another task does not refuse: it means the slot is no longer
# this task's, so the record's own cleanup proceeds and every slot step is
# skipped (see the script header for why refusing would strand the record and
# why skipping discards nothing). Returns TEARDOWN_SLOT_REASSIGNED_RC for that
# state so each caller gates its slot steps on one determination; the claimant
# stays in FM_TREEHOUSE_SLOT_OWNER_ID and FM_TREEHOUSE_SLOT_OWNER_HOME.
#
# An absent claim proceeds as the slot's owner: a slot taken before claims
# existed, or already returned to the pool, carries none, and refusing those
# would strand every task in flight across the change for no evidence at all.
# Those keep exactly the record-scan protection they had before.
TEARDOWN_SLOT_REASSIGNED_RC=3
require_owned_worktree_slot_record() {  # <task-id> <worktree>
  local record_id=$1 worktree=$2 marker
  fm_treehouse_slot_owner_state "$worktree" "$record_id"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine|absent) return 0 ;;
    other)
      echo "warning: task $record_id's recorded worktree $worktree was reassigned to task $FM_TREEHOUSE_SLOT_OWNER_ID${FM_TREEHOUSE_SLOT_OWNER_HOME:+ (home $FM_TREEHOUSE_SLOT_OWNER_HOME)}, which claimed that pool slot after this record was written; that slot is no longer $record_id's, so its processes, copy, and claim are left untouched and only $record_id's own cleanup runs." >&2
      return "$TEARDOWN_SLOT_REASSIGNED_RC"
      ;;
  esac
  marker=$(fm_treehouse_slot_owner_marker "$worktree" 2>/dev/null) || marker="beside $worktree"
  echo "REFUSED: task $record_id's recorded worktree $worktree carries a slot-owner claim that cannot be read, so the slot cannot be proved to still be this task's; nothing was changed - not even with --force." >&2
  echo "Inspect or repair the claim file at $marker (task= and home= lines), then re-run teardown." >&2
  return 1
}

# The one ownership determination for this task's recorded slot. Every later
# step that would read or touch $WT consults teardown_owns_worktree, so a
# reassigned slot is skipped consistently rather than by each step's own guess.
TEARDOWN_SLOT_REASSIGNED=0
TEARDOWN_SLOT_REASSIGNED_TO=
TEARDOWN_SLOT_REASSIGNED_HOME=
require_owned_task_worktree_slot() {
  local slot rc=0
  slot=$(teardown_live_slot_path) || return 0
  require_owned_worktree_slot_record "$ID" "$slot" || rc=$?
  case "$rc" in
    0) return 0 ;;
    "$TEARDOWN_SLOT_REASSIGNED_RC")
      TEARDOWN_SLOT_REASSIGNED=1
      TEARDOWN_SLOT_REASSIGNED_TO=$FM_TREEHOUSE_SLOT_OWNER_ID
      TEARDOWN_SLOT_REASSIGNED_HOME=$FM_TREEHOUSE_SLOT_OWNER_HOME
      return 0
      ;;
  esac
  return 1
}

teardown_owns_worktree() {
  [ "$TEARDOWN_SLOT_REASSIGNED" != 1 ]
}

firstmate_home_has_treehouse_slot() {
  local home=$1
  worktree_registered_for_project "$FM_ROOT" "$home"
}

validate_removal_target() {
  local target=$1 label=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(removal_target_abs_path "$target")
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    :
  else
    abs_home=
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  case "$abs_target" in
    ''|/) echo "REFUSED: unsafe $label removal target $target" >&2; return 1 ;;
  esac
  if [ -n "$abs_home" ] && [ "$abs_target" = "$abs_home" ]; then
    echo "REFUSED: unsafe $label removal target $target is the active firstmate home" >&2
    return 1
  fi
  if [ "$abs_target" = "$abs_root" ]; then
    echo "REFUSED: unsafe $label removal target $target is the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_target" "$abs_home"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_target" "$abs_root"; then
    echo "REFUSED: unsafe $label removal target $target is an ancestor of the firstmate repo" >&2
    return 1
  fi
  if [ -n "$abs_home" ] && path_is_ancestor_of "$abs_home" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the active firstmate home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe $label removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

registered_descendant_home_for_removal() {
  local reg=$1 target=$2 line id registered_home registered_abs
  [ -f "$reg" ] || return 1
  if ! secondmate_registry_validate_bindings "$reg" secondmate_registry_path_key; then
    echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2
    return 2
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "- "*)
        secondmate_registry_parse_line "$line" || {
          echo "REFUSED: malformed secondmate registry entry: $line" >&2
          return 2
        }
        id=$SECONDMATE_REGISTRY_ID
        registered_home=$SECONDMATE_REGISTRY_HOME
        registered_abs=$(removal_target_abs_path "$registered_home" 2>/dev/null || true)
        [ -n "$registered_abs" ] || continue
        [ "$registered_abs" = "$target" ] && continue
        if path_is_ancestor_of "$target" "$registered_abs"; then
          printf '%s\t%s\n' "$id" "$registered_abs"
          return 0
        fi
        ;;
    esac
  done < "$reg"
  return 1
}

validate_firstmate_operational_dirs_for_removal() {
  local home=$1 label=$2 name dir abs_home abs_dir
  abs_home=$(removal_target_abs_path "$home")
  for name in data state config projects; do
    dir="$home/$name"
    [ -e "$dir" ] || [ -L "$dir" ] || continue
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "REFUSED: unsafe $label $name path $dir is not a directory" >&2
      return 1
    else
      abs_dir=
    fi
    if [ -z "$abs_dir" ] || ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "REFUSED: unsafe $label $name directory $dir resolves outside the secondmate home" >&2
      return 1
    fi
  done
}

validate_child_worktree_for_removal() {
  local target=$1 project=$2 abs_target abs_home abs_root
  [ -n "$target" ] || return 0
  [ -e "$target" ] || return 0
  abs_target=$(validate_removal_target "$target" "child worktree") || return 1
  if abs_home=$(cd "$FM_HOME" 2>/dev/null && pwd -P); then
    if path_is_ancestor_of "$abs_home" "$abs_target"; then
      echo "REFUSED: unsafe child worktree removal target $target is inside the active firstmate home" >&2
      return 1
    fi
  fi
  abs_root=$(cd "$FM_ROOT" && pwd -P)
  if path_is_ancestor_of "$abs_root" "$abs_target"; then
    echo "REFUSED: unsafe child worktree removal target $target is inside the firstmate repo" >&2
    return 1
  fi
  if ! worktree_registered_for_project "$project" "$target"; then
    echo "REFUSED: unsafe child worktree removal target $target is not a git worktree for ${project:-the recorded project}" >&2
    return 1
  fi
  printf '%s\n' "$abs_target"
}

safe_rm_rf() {
  local target=$1 label=$2
  validate_removal_target "$target" "$label" >/dev/null || return 1
  rm -rf -- "$target"
}

safe_rm_rf_child_worktree() {
  local target=$1 project=$2
  validate_child_worktree_for_removal "$target" "$project" >/dev/null || return 1
  rm -rf -- "$target"
}

validate_firstmate_home_for_removal() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path marker_id conflict child_id child_home
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_removal_target "$home" "$label") || return 1
  if [ ! -f "$abs_home_path/$SUB_HOME_MARKER" ]; then
    echo "REFUSED: unsafe $label removal target $home is not a seeded secondmate home" >&2
    return 1
  fi
  if [ -n "$expected_id" ]; then
    marker_id=$(cat "$abs_home_path/$SUB_HOME_MARKER" 2>/dev/null || true)
    if [ "$marker_id" != "$expected_id" ]; then
      echo "REFUSED: unsafe $label removal target $home is marked for secondmate ${marker_id:-unknown}, expected $expected_id" >&2
      return 1
    fi
    if [ -e "$SECONDMATE_REG" ] || [ -L "$SECONDMATE_REG" ]; then
      if ! secondmate_registry_validate_bindings "$SECONDMATE_REG" secondmate_registry_path_key "$expected_id" "$abs_home_path"; then
        case "$SECONDMATE_REGISTRY_ERROR" in
          overlapping\ secondmate\ home\ assignment:*)
            echo "REFUSED: unsafe $label removal target $home contains registered secondmate home; $SECONDMATE_REGISTRY_ERROR" >&2
            ;;
          *) echo "REFUSED: $SECONDMATE_REGISTRY_ERROR" >&2 ;;
        esac
        return 1
      fi
    fi
  fi
  validate_firstmate_operational_dirs_for_removal "$abs_home_path" "$label" || return 1
  conflict=
  if conflict=$(registered_descendant_home_for_removal "$SECONDMATE_REG" "$abs_home_path"); then
    :
  else
    conflict_rc=$?
    [ "$conflict_rc" -eq 1 ] || return 1
  fi
  if [ -z "$conflict" ]; then
    if conflict=$(registered_descendant_home_for_removal "$abs_home_path/data/secondmates.md" "$abs_home_path"); then
      :
    else
      conflict_rc=$?
      [ "$conflict_rc" -eq 1 ] || return 1
    fi
  fi
  if [ -n "$conflict" ]; then
    IFS=$'\t' read -r child_id child_home <<EOF
$conflict
EOF
    echo "REFUSED: unsafe $label removal target $home contains registered secondmate home $child_home for $child_id" >&2
    return 1
  fi
  printf '%s\n' "$abs_home_path"
}

remove_firstmate_home() {
  local home=$1 label=$2 expected_id=${3:-} abs_home_path process_event_backup
  [ -n "$home" ] || return 0
  [ -e "$home" ] || return 0
  abs_home_path=$(validate_firstmate_home_for_removal "$home" "$label" "$expected_id") || return 1
  [ -n "$abs_home_path" ] || return 0
  process_event_backup=$(snapshot_firstmate_home_process_events "$abs_home_path" "$label") || return 1
  if ! cleanup_firstmate_home_process_events "$abs_home_path" "$label"; then
    restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
    return 1
  fi
  if firstmate_home_has_treehouse_slot "$abs_home_path"; then
    command -v treehouse >/dev/null 2>&1 || {
      echo "error: treehouse command not found; cannot return $label $abs_home_path" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    teardown_treehouse_return "$abs_home_path" "$FM_ROOT" "$label" || {
      echo "error: treehouse return failed for $label $abs_home_path; lease may still be held" >&2
      restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
      return 1
    }
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    return 0
  fi
  if safe_rm_rf "$abs_home_path" "$label"; then
    [ -z "$process_event_backup" ] || rm -rf -- "$process_event_backup"
    return 0
  fi
  restore_firstmate_home_process_events "$abs_home_path" "$label" "$process_event_backup" || return $?
  return 1
}

firstmate_home_has_process_events() {
  local home=$1 path owner claim_root
  for path in "$home/state/procevent"/*.source "$home/state/procevent"/*.runner; do
    if [ -e "$path" ] || [ -L "$path" ]; then
      return 0
    fi
  done
  claim_root=${FM_PROCEVENT_CLAIM_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/procevent-claims}
  for path in "$claim_root"/*.claim; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    IFS= read -r owner < "$path" 2>/dev/null || continue
    [ "$owner" = "$home" ] && return 0
  done
  return 1
}

snapshot_firstmate_home_process_events() {
  local home=$1 label=$2 backup path
  if ! firstmate_home_has_process_events "$home"; then
    printf '\n'
    return 0
  fi
  backup=$(umask 077; mktemp -d "${home%/*}/.fm-procevent-restore.XXXXXX") || {
    echo "REFUSED: cannot stage recoverable process-event state for $label $home" >&2
    return 1
  }
  for path in "$home/state/procevent"/*.source; do
    [ -e "$path" ] || continue
    if [ ! -f "$path" ] || [ -L "$path" ] || ! cp -p -- "$path" "$backup/"; then
      rm -rf -- "$backup"
      echo "REFUSED: cannot preserve process-event registrations for $label $home" >&2
      return 1
    fi
  done
  printf '%s\n' "$backup"
}

restore_firstmate_home_process_events() {
  local home=$1 label=$2 backup=$3 reg source tmp runner
  [ -n "$backup" ] || return 0
  [ -d "$backup" ] && [ ! -L "$backup" ] || {
    echo "error: process-event restoration failed for $label $home; recovery backup is unavailable at $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  reg="$home/state/procevent"
  (umask 077; mkdir -p "$reg") || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  [ -d "$reg" ] && [ ! -L "$reg" ] || {
    echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  }
  for source in "$backup"/*.source; do
    [ -e "$source" ] || continue
    [ -f "$source" ] && [ ! -L "$source" ] || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    tmp=$(umask 077; mktemp "$reg/.restore.XXXXXX") || {
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    }
    if ! cp -- "$source" "$tmp" || ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$reg/${source##*/}"; then
      rm -f -- "$tmp"
      echo "error: process-event restoration failed for $label $home; recover registrations from $backup" >&2
      return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
    fi
  done
  runner="$home/bin/fm-procevent.sh"
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    runner="$SCRIPT_DIR/fm-procevent.sh"
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$FM_ROOT" FM_STATE_OVERRIDE="$home/state" "$runner" reconcile >/dev/null; then
    echo "error: process-event restoration could not rearm $label $home; active waits may remain retired; recover registrations from $backup" >&2
    return "$TEARDOWN_PROCEVENT_RESTORE_FAILED"
  fi
  rm -rf -- "$backup"
}

cleanup_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state" "$runner" sweep-home; then
    echo "REFUSED: process-event cleanup is incomplete for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
  if firstmate_home_has_process_events "$home"; then
    echo "REFUSED: process-event state remains for $label $home after its bounded sweep; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_events() {
  local home=$1 label=$2 runner="$1/bin/fm-procevent.sh"
  firstmate_home_has_process_events "$home" || return 0
  if [ ! -f "$runner" ] || [ -L "$runner" ] || [ ! -x "$runner" ]; then
    echo "REFUSED: $label $home has process-event state but no sweep-capable bin/fm-procevent.sh; restore the home script and rerun teardown" >&2
    return 1
  fi
  if ! FM_HOME="$home" FM_ROOT_OVERRIDE="$home" FM_STATE_OVERRIDE="$home/state" "$runner" sweep-home --preflight >/dev/null; then
    echo "REFUSED: process-event cleanup cannot safely proceed for $label $home; preserving the home, lease, and retirement records for retry" >&2
    return 1
  fi
}

preflight_firstmate_home_process_event_tree() {
  local home=$1 label=$2 sub_state child_meta child_kind child_home child_wt child_id
  sub_state="$home/state"
  if [ -d "$sub_state" ]; then
    for child_meta in "$sub_state"/*.meta; do
      [ -e "$child_meta" ] || continue
      child_kind=$(meta_value "$child_meta" kind)
      [ "$child_kind" = secondmate ] || continue
      child_id=$(basename "$child_meta" .meta)
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_process_event_tree "$child_home" "child firstmate home for $child_id" || return 1
    done
  fi
  preflight_firstmate_home_process_events "$home" "$label"
}

collect_descendant_task_locks() {
  local home=$1 sub_state child_meta child_id child_kind child_wt child_home task_set_lock
  local -a child_ids
  sub_state="$home/state"
  if [ -L "$sub_state" ]; then
    # A state link that resolves inside its own home is an ordinary layout -
    # the target is removed with the home - so only a link that escapes the
    # home, or cannot be resolved at all, refuses.
    local resolved_state resolved_home
    resolved_state=$(removal_target_abs_path "$sub_state" 2>/dev/null || true)
    resolved_home=$(removal_target_abs_path "$home" 2>/dev/null || true)
    if [ -n "$resolved_state" ] && [ -n "$resolved_home" ]; then
      case "$resolved_state" in
        "$resolved_home"/*) ;;
        *) resolved_state= ;;
      esac
    else
      resolved_state=
    fi
    if [ -z "$resolved_state" ]; then
      echo "REFUSED: secondmate home $home has a symbolic-link state path at $sub_state escaping the home; forced teardown changed nothing" >&2
      return 1
    fi
  fi
  if [ -e "$sub_state" ] && [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $home has a non-directory state path at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if ! mkdir -p -- "$sub_state"; then
    echo "REFUSED: secondmate home $home state directory could not be established at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  if [ ! -d "$sub_state" ]; then
    echo "REFUSED: secondmate home $home state path is not a safe directory at $sub_state; forced teardown changed nothing" >&2
    return 1
  fi
  # Freeze this home's task SET before reading it. Everything below locks the
  # tasks that exist right now, but the later cleanup re-enumerates, so without
  # this a fresh spawn could publish a record into the gap and be mutated
  # without ever having been lifecycle-locked (bin/fm-wake-lib.sh's
  # fm_task_set_lock_path owns why). Taken per home, parent before child, and
  # held until this teardown exits.
  task_set_lock=$(fm_task_set_lock_path "$sub_state") || {
    echo "REFUSED: secondmate home $home has an invalid task-set lock path; forced teardown changed nothing" >&2
    return 1
  }
  if ! fm_lock_try_acquire "$task_set_lock"; then
    echo "REFUSED: secondmate home $home is publishing a task right now (task-set lock is held); forced teardown changed nothing" >&2
    return 1
  fi
  DESCENDANT_LOCK_PATHS+=("$task_set_lock")
  child_ids=()
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_ids+=("$(basename "$child_meta" .meta)")
  done
  [ "${#child_ids[@]}" -gt 0 ] || return 0
  while IFS= read -r child_id; do
    child_meta="$sub_state/$child_id.meta"
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_home=
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
    fi
    DESCENDANT_TASK_STATES+=("$sub_state")
    DESCENDANT_TASK_IDS+=("$child_id")
    DESCENDANT_TASK_KINDS+=("$child_kind")
    DESCENDANT_TASK_HOMES+=("$child_home")
    [ "$child_kind" != secondmate ] \
      || collect_descendant_task_locks "$child_home" \
      || return 1
  done < <(printf '%s\n' "${child_ids[@]}" | LC_ALL=C sort)
}

preflight_descendant_task_locks() {
  local home=$1 i state task_id meta control_lock meta_lock kind child_wt child_home
  DESCENDANT_TASK_STATES=()
  DESCENDANT_TASK_IDS=()
  DESCENDANT_TASK_KINDS=()
  DESCENDANT_TASK_HOMES=()
  DESCENDANT_TREEHOUSE_LOCK_PATHS=()
  collect_descendant_task_locks "$home" || return 1
  # Acquisition order, which every other holder of these locks must match so
  # they cannot cycle: each home's task-set lock first (parent home before child
  # home, during collection above), then per-task locks in that same
  # parent-before-child preorder, sorted by id within each home, each control
  # lock before its matching metadata lock. No child lock holder ever reaches
  # back for a parent lock. bin/fm-spawn.sh takes the same task-set lock before
  # its own per-task locks when it publishes a fresh record.
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    control_lock="$state/.control-$task_id.lock"
    meta_lock=$(fm_meta_lock_path "$meta") || {
      echo "REFUSED: descendant task $task_id has an invalid metadata lock path; forced teardown changed nothing" >&2
      return 1
    }
    if ! fm_lock_try_acquire "$control_lock"; then
      echo "REFUSED: descendant task $task_id has a lifecycle action in flight (control lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$control_lock")
    if ! fm_lock_try_acquire "$meta_lock"; then
      echo "REFUSED: descendant task $task_id has a metadata update in flight (metadata lock is held); forced teardown changed nothing" >&2
      return 1
    fi
    DESCENDANT_LOCK_PATHS+=("$meta_lock")
    [ -f "$meta" ] || {
      echo "REFUSED: descendant task $task_id changed while forced teardown acquired its locks; forced teardown changed nothing" >&2
      return 1
    }
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    [ "$kind" = "${DESCENDANT_TASK_KINDS[$i]}" ] || {
      echo "REFUSED: descendant task $task_id changed kind while forced teardown acquired its locks; forced teardown changed nothing" >&2
      return 1
    }
    if [ "$kind" = secondmate ]; then
      child_wt=$(meta_value "$meta" worktree)
      child_home=$(meta_value "$meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      [ "$child_home" = "${DESCENDANT_TASK_HOMES[$i]}" ] || {
        echo "REFUSED: descendant task $task_id changed home while forced teardown acquired its locks; forced teardown changed nothing" >&2
        return 1
      }
    fi
  done
}

preflight_descendant_treehouse_slots() {
  local i state task_id meta kind backend target worktree project lock_path held owner_rc
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    backend=$(fm_backend_of_meta "$meta")
    worktree=$(meta_value "$meta" worktree)
    project=$(meta_value "$meta" project)
    if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
      continue
    fi
    if ! fm_treehouse_pool_slot "$project" "$worktree"; then
      continue
    fi
    lock_path=$(fm_treehouse_project_lock_path "$project") || {
      echo "REFUSED: cannot resolve the shared Treehouse project lock for child $task_id; forced teardown changed nothing" >&2
      return 1
    }
    held=0
    [ "$TREEHOUSE_PROJECT_LOCK_HELD" != 1 ] || [ "$TREEHOUSE_PROJECT_LOCK" != "$lock_path" ] || held=1
    for target in "${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]+"${DESCENDANT_TREEHOUSE_LOCK_PATHS[@]}"}"; do
      [ "$target" != "$lock_path" ] || held=1
    done
    if [ "$held" = 0 ]; then
      fm_lock_try_acquire "$lock_path" || {
        echo "REFUSED: another Treehouse slot allocation or return is in progress for child $task_id; forced teardown changed nothing" >&2
        return 1
      }
      DESCENDANT_TREEHOUSE_LOCK_PATHS+=("$lock_path")
      DESCENDANT_LOCK_PATHS+=("$lock_path")
    fi
  done
  for ((i=0; i < ${#DESCENDANT_TASK_IDS[@]}; i++)); do
    state=${DESCENDANT_TASK_STATES[$i]}
    task_id=${DESCENDANT_TASK_IDS[$i]}
    meta="$state/$task_id.meta"
    kind=$(meta_value "$meta" kind)
    [ -n "$kind" ] || kind=ship
    backend=$(fm_backend_of_meta "$meta")
    worktree=$(meta_value "$meta" worktree)
    project=$(meta_value "$meta" project)
    if [ "$kind" = secondmate ] || [ "$backend" = orca ]; then
      continue
    fi
    if ! fm_treehouse_pool_slot "$project" "$worktree"; then
      continue
    fi
    fm_backend_validate_task_endpoint "$meta" "$task_id" || return 1
    require_exclusive_worktree_slot_record "$meta" "$task_id" "$state" "$worktree" || return 1
    owner_rc=0
    require_owned_worktree_slot_record "$task_id" "$worktree" || owner_rc=$?
    case "$owner_rc" in
      0|"$TEARDOWN_SLOT_REASSIGNED_RC") ;;
      *) return 1 ;;
    esac
  done
}

validate_firstmate_home_children_removal() {
  local home=$1 sub_state child_meta child_id child_wt child_proj child_kind child_home child_backend child_orca_worktree_id
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    fm_pr_poll_cleanup_validate "$sub_state" "$child_id" || return 1
    child_wt=$(meta_value "$child_meta" worktree)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      validate_firstmate_home_for_removal "$child_home" "child firstmate home" "$child_id" >/dev/null || return 1
      validate_firstmate_home_children_removal "$child_home" || return 1
    elif [ "$child_backend" = orca ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        child_proj=$(meta_value "$child_meta" project)
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        require_orca_worktree_path_match "$child_orca_worktree_id" "$child_wt" || return 1
      fi
    elif [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
      child_proj=$(meta_value "$child_meta" project)
      validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
    fi
  done
}

TEARDOWN_HERDR_LOCK_RECORDS=
teardown_release_herdr_locks() {
  local lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 0
  while IFS=$'\t' read -r lock_session lock_path; do
    [ -n "$lock_path" ] || continue
    fm_lock_release "$lock_path" || true
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  TEARDOWN_HERDR_LOCK_RECORDS=
}

teardown_herdr_session_lock_held() {  # <session>
  local session=$1 lock_session lock_path
  [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ] || return 1
  while IFS=$'\t' read -r lock_session lock_path; do
    [ "$lock_session" != "$session" ] || return 0
  done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  return 1
}

teardown_herdr_require_prerequisites() {  # <task-id>
  local task_id=$1 prerequisite
  if ! fm_backend_source herdr; then
    echo "error: herdr teardown prerequisites are unavailable for $task_id; nothing was changed - restore the adapter and rerun teardown" >&2
    return 1
  fi
  for prerequisite in \
    fm_backend_herdr_parse_target \
    fm_backend_herdr_pane_presence_state \
    fm_backend_herdr_workspace_presence_state \
    fm_backend_herdr_endpoint_confirmed_gone \
    fm_backend_herdr_explicit_close_pane_confirmed \
    fm_backend_herdr_presentation_session_lock_path; do
    if ! declare -F "$prerequisite" >/dev/null 2>&1; then
      echo "error: herdr teardown prerequisites are unavailable for $task_id; nothing was changed - restore the adapter and rerun teardown" >&2
      return 1
    fi
  done
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1; then
    # shellcheck source=bin/fm-wake-lib.sh
    . "$SCRIPT_DIR/fm-wake-lib.sh"
  fi
  if ! declare -F fm_lock_try_acquire >/dev/null 2>&1 \
    || ! declare -F fm_lock_release >/dev/null 2>&1; then
    echo "error: herdr teardown lock machinery is unavailable for $task_id; nothing was changed - restore the lock support and rerun teardown" >&2
    return 1
  fi
}

teardown_herdr_preflight_target() {  # <target> <task-id>
  local target=$1 task_id=$2 session pane presence lock_path verified_lock_path lock_session held_path attempt
  teardown_herdr_require_prerequisites "$task_id" || return 1
  if ! fm_backend_herdr_parse_target "$target"; then
    echo "error: herdr endpoint $target for $task_id could not be parsed exactly; nothing was changed - repair the endpoint metadata and rerun teardown" >&2
    return 1
  fi
  session=$FM_BACKEND_HERDR_SESSION
  pane=$FM_BACKEND_HERDR_PANE
  presence=$(fm_backend_herdr_pane_presence_state "$session" "$pane")
  case "$presence" in
    dead|present) ;;
    *)
      echo "error: herdr endpoint $target for $task_id has ambiguous structured presence; nothing was changed - restore reliable endpoint inspection and rerun teardown" >&2
      return 1
      ;;
  esac
  if ! lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session"); then
    echo "error: herdr session presentation lock could not be resolved for $task_id; nothing was changed - rerun teardown once the session is reachable and unambiguous" >&2
    return 1
  fi
  if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
    while IFS=$'\t' read -r lock_session held_path; do
      if [ "$lock_session" = "$session" ]; then
        if [ "$held_path" != "$lock_path" ]; then
          echo "error: herdr session presentation lock changed during preflight for $task_id; nothing was changed - rerun teardown once session identity is stable" >&2
          return 1
        fi
        return 0
      fi
    done <<FMEOF
$TEARDOWN_HERDR_LOCK_RECORDS
FMEOF
  fi
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$lock_path"; then
      if ! verified_lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") \
        || [ "$verified_lock_path" != "$lock_path" ]; then
        fm_lock_release "$lock_path" || true
        echo "error: herdr session presentation lock changed during preflight for $task_id; nothing was changed - rerun teardown once session identity is stable" >&2
        return 1
      fi
      if [ -n "$TEARDOWN_HERDR_LOCK_RECORDS" ]; then
        TEARDOWN_HERDR_LOCK_RECORDS="$TEARDOWN_HERDR_LOCK_RECORDS
$session	$lock_path"
      else
        TEARDOWN_HERDR_LOCK_RECORDS="$session	$lock_path"
      fi
      return 0
    fi
    sleep 0.1
    attempt=$((attempt + 1))
  done
  echo "error: herdr session presentation lock is contended for $task_id; nothing was changed - rerun teardown once the contention clears" >&2
  return 1
}

preflight_firstmate_home_herdr_children() {  # <home>
  local home=$1 sub_state child_meta child_id child_backend child_target child_kind child_home child_wt
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    fm_backend_validate_task_endpoint "$child_meta" "$child_id" || return 1
    child_backend=$FM_BACKEND_VALIDATED_BACKEND
    child_target=$FM_BACKEND_VALIDATED_TARGET
    if [ "$child_backend" = herdr ]; then
      teardown_herdr_preflight_target "$child_target" "$child_id" || return 1
    fi
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    if [ "$child_kind" = secondmate ]; then
      child_wt=$(meta_value "$child_meta" worktree)
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      preflight_firstmate_home_herdr_children "$child_home" || return 1
    fi
  done
}

cleanup_firstmate_home_children() {
  local home=$1 sub_state child_meta child_id child_t child_wt child_proj child_kind child_home child_backend child_orca_worktree_id child_return_rc child_busy_gen child_owner_rc
  sub_state="$home/state"
  [ -d "$sub_state" ] || return 0
  for child_meta in "$sub_state"/*.meta; do
    [ -e "$child_meta" ] || continue
    child_id=$(basename "$child_meta" .meta)
    child_wt=$(meta_value "$child_meta" worktree)
    child_proj=$(meta_value "$child_meta" project)
    child_kind=$(meta_value "$child_meta" kind)
    [ -n "$child_kind" ] || child_kind=ship
    child_backend=$(fm_backend_of_meta "$child_meta")
    if [ "$child_backend" = orca ]; then
      child_t=$(meta_value "$child_meta" terminal)
    else
      child_t=$(fm_backend_target_of_meta "$child_meta")
    fi
    if [ "$child_backend" = orca ] && [ "$child_kind" != secondmate ]; then
      child_orca_worktree_id=$(require_orca_worktree_id "$child_meta") || return 1
      if [ -n "$child_wt" ] && [ -e "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
      fi
    fi
    if [ -n "$child_t" ]; then
      if [ "$child_backend" = herdr ]; then
        fm_backend_herdr_parse_target "$child_t" || return 1
        if ! teardown_herdr_session_lock_held "$FM_BACKEND_HERDR_SESSION"; then
          echo "error: herdr session presentation lock is not held for child $child_id; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
        fm_backend_herdr_kill_serialized "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" 2>/dev/null || true
        if ! fm_backend_herdr_endpoint_confirmed_gone "$child_t"; then
          echo "error: herdr pane $child_t for child $child_id is not confirmed gone; retaining that child's durable identity records and stopping forced cleanup" >&2
          return 1
        fi
      elif [ "$child_backend" = zellij ]; then
        # Zellij titles are scoped by the owning home tag, so forced secondmate
        # cleanup must verify child tabs as that child home, not the parent.
        ( unset FM_ROOT_OVERRIDE; FM_HOME=$home FM_ROOT=$home fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" ) 2>/dev/null || true
      else
        fm_backend_kill "$child_backend" "$child_t" "$(meta_value "$child_meta" zellij_tab_id)" "fm-$child_id" 2>/dev/null || true
      fi
    fi
    [ "$child_kind" = secondmate ] || stop_task_browser_sessions_or_warn "$child_id" "$sub_state"
    if [ "$child_kind" = secondmate ]; then
      child_home=$(meta_value "$child_meta" home)
      [ -n "$child_home" ] || child_home=$child_wt
      if [ -n "$child_home" ] && [ -d "$child_home" ]; then
        cleanup_firstmate_home_children "$child_home" || return $?
        remove_firstmate_home "$child_home" "child firstmate home" "$child_id" || return $?
      fi
    elif [ "$child_backend" = orca ]; then
      if [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        remove_devin_project_hook_config "$child_wt" "$child_meta" || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
          "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend" "$child_wt/.fm-devin-turnend" \
          "$child_wt/.fm-hermes-turnend"
      fi
      fm_backend_remove_worktree "$child_backend" "$child_orca_worktree_id" || return 1
    elif [ -n "$child_wt" ] && [ -d "$child_wt" ]; then
      # The same ownership determination as the parent's own slot: a child
      # slot reassigned to another task is not this child's to kill, reset,
      # or return, so only its records are cleaned up. The preflight above
      # already named the reassignment on stderr under the same lock.
      child_owner_rc=0
      if fm_treehouse_pool_slot "$child_proj" "$child_wt"; then
        require_owned_worktree_slot_record "$child_id" "$child_wt" 2>/dev/null || child_owner_rc=$?
      fi
      if [ "$child_owner_rc" -eq "$TEARDOWN_SLOT_REASSIGNED_RC" ]; then
        :
      elif [ "$child_owner_rc" -ne 0 ]; then
        require_owned_worktree_slot_record "$child_id" "$child_wt" || return 1
      else
        validate_child_worktree_for_removal "$child_wt" "$child_proj" >/dev/null || return 1
        remove_devin_project_hook_config "$child_wt" "$child_meta" || return 1
        rm -f "$child_wt/.claude/settings.local.json" "$child_wt/.opencode/plugins/fm-turn-end.js" \
          "$child_wt/.opencode/plugins/fm-busy-state.js" \
          "$child_wt/.fm-grok-turnend" "$child_wt/.fm-kimi-turnend" "$child_wt/.fm-devin-turnend" \
          "$child_wt/.fm-hermes-turnend"
        if [ -n "$child_proj" ] && [ -d "$child_proj" ] && command -v treehouse >/dev/null 2>&1; then
          if teardown_treehouse_return "$child_wt" "$child_proj" "child worktree"; then
            fm_treehouse_slot_owner_release "$child_wt" "$child_id"
          else
            child_return_rc=$?
            if [ "$child_return_rc" -eq "$TEARDOWN_TREEHOUSE_LOCK_REFUSED" ]; then
              return "$child_return_rc"
            fi
            safe_rm_rf_child_worktree "$child_wt" "$child_proj"
          fi
        else
          safe_rm_rf_child_worktree "$child_wt" "$child_proj"
        fi
      fi
    fi
    remove_grok_turnend_auth "$sub_state" "$child_id" "$child_meta"
    remove_kimi_turnend_auth "$sub_state" "$child_id" "$child_meta"
    remove_hermes_turnend_auth "$sub_state" "$child_id" "$child_meta"
    remove_devin_turnend_auth "$sub_state" "$child_id" "$child_meta"
    fm_pr_poll_cleanup_remove "$sub_state" "$child_id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
    child_busy_gen=$(meta_value "$child_meta" busy_gen)
    if [ -z "$child_busy_gen" ]; then
      child_busy_gen=$(cat "$sub_state/$child_id.busy-gen" 2>/dev/null || true)
    fi
    retire_busy_state "$sub_state" "$child_id" "$child_busy_gen" || return 1
    rm -rf -- "$sub_state/$child_id.omp-doorbell-ready.requests" "$sub_state/$child_id.git-hooks"
    status_retire_presentation_task "$sub_state" "$child_id" || return 1
    rm -f "$sub_state/$child_id.turn-ended" "$sub_state/$child_id.allow-rewrite" \
      "$sub_state/$child_id.allow-bitbucket" "$sub_state/$child_id.allow-branch" \
      "$sub_state/$child_id.meta" "$sub_state/$child_id.pi-ext.ts" \
      "$sub_state/$child_id.omp-ext.ts" "$sub_state/$child_id.omp-ready" \
      "$sub_state/$child_id.omp-started" "$sub_state/$child_id.omp-doorbell-ready" \
      "$sub_state/$child_id.omp-doorbell-failed" \
      "$sub_state/$child_id.grok-turnend-token" "$sub_state/$child_id.kimi-turnend-token" \
      "$sub_state/$child_id.hermes-turnend-token" "$sub_state/$child_id.hermes-session" \
      "$sub_state/$child_id.hermes-started" \
      "$sub_state/$child_id.agy-settings.json" "$sub_state/$child_id.agy-state" "$sub_state/$child_id.agy-brief.md"
    remove_agy_conversation_pointers "$sub_state" "$child_id" || return 1
    for _child_turnend in "$sub_state/$child_id".turn-ended.*; do
      [ -e "$_child_turnend" ] || continue
      rm -f -- "$_child_turnend"
    done
  done
}

remove_secondmate_registry_entry() {
  local id=$1 tmp lock rc=0
  [ -f "$SECONDMATE_REG" ] || return 0
  lock=$(secondmate_registry_lock_path "$STATE")
  fm_lock_acquire_wait "$lock" || return 1
  tmp="$SECONDMATE_REG.tmp.$$"
  grep -vE "^- $id( |$)" "$SECONDMATE_REG" > "$tmp" || true
  mv "$tmp" "$SECONDMATE_REG" || rc=$?
  fm_lock_release "$lock"
  return "$rc"
}

require_exclusive_task_worktree_slot || exit 1
require_owned_task_worktree_slot || exit 1

fm_pr_poll_cleanup_validate "$STATE" "$ID" || exit 1

if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  validate_firstmate_home_for_removal "$HOME_PATH" "secondmate home" "$ID" >/dev/null || exit 1
  if [ "$FORCE" = "--force" ]; then
    validate_firstmate_home_children_removal "$HOME_PATH" || exit 1
    preflight_descendant_task_locks "$HOME_PATH" || exit 1
    preflight_descendant_treehouse_slots || exit 1
    if [ "$BACKEND" = herdr ]; then
      teardown_herdr_preflight_target "$T" "$ID" || exit 1
    fi
    preflight_firstmate_home_herdr_children "$HOME_PATH" || exit 1
  fi
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" != "--force" ]; then
  SUB_STATE="$HOME_PATH/state"
  if [ -d "$SUB_STATE" ]; then
    for child_meta in "$SUB_STATE"/*.meta; do
      [ -e "$child_meta" ] || continue
      echo "REFUSED: secondmate $ID still has in-flight work in $SUB_STATE." >&2
      echo "Found $(basename "$child_meta"). Let that home finish or explicitly discard with --force." >&2
      exit 1
    done
  fi
fi

if [ "$KIND" = secondmate ]; then
  preflight_firstmate_home_process_event_tree "$HOME_PATH" "secondmate home" || exit 1
fi

if [ "$KIND" = secondmate ] && [ "$FORCE" = "--force" ]; then
  cleanup_firstmate_home_children "$HOME_PATH" || exit $?
fi

if [ "$KIND" = scout ] && [ "$FORCE" != "--force" ]; then
  REPORT="$DATA/$ID/report.md"
  if [ ! -f "$REPORT" ]; then
    echo "REFUSED: scout task $ID has no report at $REPORT." >&2
    echo "The report is the work product. Have the crewmate write it, or use --force after explicit discard approval." >&2
    exit 1
  fi
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      FM_CONFIG_OVERRIDE="$CONFIG" "$SCRIPT_DIR/fm-captain-hold.sh" verify "$ID" >/dev/null; then
    echo "REFUSED: scout task $ID has not passed the unresolved-decision completion gate." >&2
    echo "Inventory its report and any visual review through bin/fm-captain-hold.sh before teardown." >&2
    exit 1
  fi
fi

# Completion-claim contract (worker-facing rules generated by bin/fm-brief.sh;
# the artifact check itself lives in bin/fm-classify-lib.sh's
# status_done_line_has_artifact): a task whose STANDING status is a done: claim
# must carry the delivery artifact its kind/mode requires - a canonical PR URL
# for PR modes, "ready in branch" for local-only ship work, or the report path
# for a scout. Only the last status line is the live claim: a task that ended on
# failed:/working:/needs-decision: is not making a done: claim and stays governed
# by the other gates, while a bare premature done: can never look accepted.
if [ "$FORCE" != "--force" ] && [ "$KIND" != secondmate ]; then
  DONE_CLAIM=$(last_status_line "$STATE/$ID.status")
  if [ "$(status_line_verb "${DONE_CLAIM:-}")" = "done" ] \
    && ! status_done_line_has_artifact "$DONE_CLAIM" "$KIND" "$MODE" "$ID"; then
    echo "REFUSED: task $ID's standing done: status carries no delivery artifact." >&2
    case "$KIND" in
      scout)
        echo "A scout done: must name its report path (data/$ID/report.md). Have the crewmate re-report it, or use --force after explicit discard approval." >&2
        ;;
      *)
        if [ "$MODE" = local-only ]; then
          echo "A local-only done: must carry the branch marker: done: ready in branch fm/$ID. Have the crewmate re-report it, or use --force after explicit discard approval." >&2
        else
          echo "A ship done: must carry the delivery PR URL: done: PR {url}. Have the crewmate re-report it, or use --force after explicit discard approval." >&2
        fi
        ;;
    esac
    exit 1
  fi
fi

# A public commitment is not kept until its final reply lands in the ORIGINAL
# thread, and this cleanup removes the task records that make the promise
# reconcilable. Refuse while this home still owes a public reply for exactly this
# work. Both gates live in bin/fm-public-followup-lib.sh, so a home that never
# opted into the myfirstmate relay runs one [ -f ] test and nothing else here.
if [ "$FORCE" != "--force" ] && [ "$PUBLIC_FOLLOWUP_PARENT_UNRESOLVED" = 1 ]; then
  echo "REFUSED: cannot resolve the primary home for marked secondmate $SECOND_MATE_ID; refusing cleanup without its durable parent binding." >&2
  exit 1
fi
if [ "$FORCE" != "--force" ] \
  && [ -n "$PUBLIC_FOLLOWUP_STATE" ] \
  && [ "$PUBLIC_FOLLOWUP_RELAY_ACTIVE" = 1 ] \
  && fm_pf_has_registrations "$PUBLIC_FOLLOWUP_STATE"; then
  if ! PUBLIC_FOLLOWUP_BLOCKING=$(FM_HOME="$PUBLIC_FOLLOWUP_HOME" FM_STATE_OVERRIDE="$PUBLIC_FOLLOWUP_STATE" \
      "$SCRIPT_DIR/fm-public-followup.sh" guard-work "$PUBLIC_FOLLOWUP_WORK_HOME" "$ID" 2>/dev/null); then
    echo "REFUSED: task $ID still owes a public reply through the myfirstmate relay." >&2
    printf '%s\n' "$PUBLIC_FOLLOWUP_BLOCKING" >&2
    echo "Deliver it with bin/fm-public-followup.sh deliver <obligation-id>, waive it with tasks-axi public-followup waive, or use --force after explicit discard approval." >&2
    exit 1
  fi
fi

if [ "$BACKEND" = orca ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$FORCE" != "--force" ]; then
  if ! inspectable_git_worktree "$WT"; then
    echo "REFUSED: Orca ship task $ID has no inspectable git worktree at ${WT:-<missing>}." >&2
    echo "Cannot verify dirty or unlanded work; restore the worktree path or get explicit OK to discard, then --force." >&2
    exit 1
  fi
  require_orca_worktree_path_match "$ORCA_WORKTREE_ID" "$WT" || exit 1
  ORCA_PATH_MATCH_VERIFIED=1
fi

if teardown_owns_worktree && [ -d "$WT" ] && [ "$FORCE" != "--force" ] && [ "$CLOSE_WINDOW_IDLE" = 0 ]; then
  if validate_worktree_teardown_safety; then
    :
  else
    safety_rc=$?
    if [ "$safety_rc" -eq "$TEARDOWN_WORKTREE_SAFETY_LOCK_BLOCKED" ]; then
      cleanup_stale_lock_for_safety_check "$WT" || exit 1
      validate_worktree_teardown_safety || exit 1
    else
      exit 1
    fi
  fi
fi

TASK_HERMES_OWNER_TOKEN=
if TASK_HERMES_OWNER_TOKEN=$(verified_hermes_owner_token); then
  :
else
  hermes_owner_rc=$?
  TASK_HERMES_OWNER_TOKEN=
  case "$hermes_owner_rc" in
    3) ;;
    4)
      echo "warning: Hermes process-ownership proof for $ID is unavailable (no owner token recorded, missing profile registry, or no jq to verify it); falling back to the bounded worktree cwd and backend process-group reap." >&2
      echo "  No process is selected by its task token while ownership is unproven, so a token-bearing Hermes process whose cwd is outside this task's roots is left running rather than signalled." >&2
      echo "  Restore the profile registry entry (or install jq) and rerun teardown to reap the full token tree." >&2
      ;;
    *)
      echo "REFUSED: Hermes process ownership for $ID is missing or inconsistent; preserving the endpoint, worktree, and task records rather than risking an unrelated Hermes session." >&2
      echo "  --force cannot override ownership proof, because no flag can make an unproven Hermes process safe to signal." >&2
      echo "  Recover by repairing the task-bound proof so it agrees again: hermes_owner_token= in $META, the single token line in $STATE/$ID.hermes-turnend-token, and the registry file \$HERMES_HOME/fm-turn-end.d/<token> whose id, state, and session_file name $ID and this state directory." >&2
      echo "  Otherwise let the task's own endpoint close the tree (fm-send.sh $ID /exit) and retry, or identify the survivors yourself by their FM_HERMES_TASK_TOKEN environment entry before clearing them by hand." >&2
      exit 1
      ;;
  esac
fi

# Preserve worker session files and inbox messages under data/<id>/ before any
# destructive step: the pane close, worktree return, secondmate removal, and
# backlog close marker below, and the tasktmp and inbox deletions after them.
# Failure to copy and verify aborts with the task fully intact.
if [ "$CLOSE_WINDOW_ONLY" = 0 ]; then
  teardown_archive_evidence snapshot || exit 1
fi

# A Herdr close may reposition shared workspace order, so the whole
# destructive sequence below (worktree return, pane close, record removal)
# runs under the named-session presentation lock, acquired BEFORE anything is
# returned or erased: a contended lock refuses here while the isolated copy,
# every durable record, and the endpoint are all still intact for a plain
# rerun. An unresolvable lock path (for example an unreachable server) also
# refuses before any destructive step.
TEARDOWN_HERDR_SESSION=
TEARDOWN_HERDR_PANE=
if [ "$BACKEND" = herdr ]; then
  teardown_herdr_preflight_target "$T" "$ID" || exit 1
  fm_backend_herdr_parse_target "$T" || exit 1
  TEARDOWN_HERDR_SESSION=$FM_BACKEND_HERDR_SESSION
  TEARDOWN_HERDR_PANE=$FM_BACKEND_HERDR_PANE
fi

HERDR_PRESENTATION_JOURNAL="$STATE/$ID.herdr-presentation"
HERDR_PRESENTATION_RETIRE_CANDIDATE=0
HERDR_PRESENTATION_SESSION=
HERDR_PRESENTATION_PANE=
if [ "$BACKEND" = herdr ] \
   && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  fm_backend_source herdr || true
  HERDR_PRESENTATION_SESSION=$(meta_value "$META" herdr_session)
  HERDR_PRESENTATION_WORKSPACE=$(meta_value "$META" herdr_workspace_id)
  HERDR_PRESENTATION_PANE=$(meta_value "$META" herdr_pane_id)
  if [ -n "$HERDR_PRESENTATION_SESSION" ] \
     && [ -n "$HERDR_PRESENTATION_WORKSPACE" ] \
     && [ -n "$HERDR_PRESENTATION_PANE" ] \
     && [ "$T" = "$HERDR_PRESENTATION_SESSION:$HERDR_PRESENTATION_PANE" ] \
     && fm_backend_herdr_projection_endpoint_matches_journal \
       "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_WORKSPACE" \
       "$HERDR_PRESENTATION_JOURNAL" "$ID"; then
    HERDR_PRESENTATION_RETIRE_CANDIDATE=1
  fi
fi

if [ "$KIND" != secondmate ] && teardown_owns_worktree; then
  discover_task_worktree_processes worktree "$WT" "$TASK_TMP" || exit 1
  # A close-window keeps the task record and worktree for a later relaunch, so
  # its validation run stays too: aborting a parked run would discard the
  # evidence the captain deferred, and a relaunched worker can still answer it.
  [ "$CLOSE_WINDOW_ONLY" = 1 ] || conclude_task_no_mistakes_run "$WT"
elif [ "$KIND" != secondmate ]; then
  discover_task_worktree_processes tasktmp "$TASK_TMP" || exit 1
fi

if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  if teardown_herdr_session_lock_held "$HERDR_PRESENTATION_SESSION"; then
    fm_backend_herdr_projection_close_pane_focus_preserving \
      "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE" 2>/dev/null || true
  else
    echo "warning: herdr presentation focus lock unavailable; refusing a concurrent focus-unsafe pane close" >&2
  fi
elif [ "$BACKEND" = herdr ]; then
  if teardown_herdr_session_lock_held "$TEARDOWN_HERDR_SESSION"; then
    fm_backend_herdr_kill_serialized "$TEARDOWN_HERDR_SESSION" "$TEARDOWN_HERDR_PANE" 2>/dev/null || true
  else
    echo "warning: herdr session presentation lock path is unavailable; skipping the pane close rather than closing unlocked" >&2
  fi
elif [ "$BACKEND" = orca ]; then
  if [ "$ORCA_PATH_MATCH_VERIFIED" != 1 ]; then
    require_orca_worktree_path_match_if_present "$ORCA_WORKTREE_ID" "$WT" || exit 1
    ORCA_PATH_MATCH_VERIFIED=1
  fi
  [ -z "$T_ORCA" ] || fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
else
  fm_backend_kill "$BACKEND" "$T" "$(meta_value "$META" zellij_tab_id)" "fm-$ID" 2>/dev/null || true
fi
[ "$KIND" = secondmate ] || stop_task_browser_sessions_or_warn "$ID" "$STATE"
# The initial landed/discard-work checks above have passed (or --force skipped
# them). Fix 1 and Fix 2 (see script header) run here, unconditionally on
# --force, and before branch deletion or worktree return - a still-parked run or a
# leaked process can own live work in this exact worktree. Not for
# kind=secondmate: a secondmate home's own runtime lifecycle is owned by the
# dedicated process-event and firstmate-home removal machinery further below,
# not by task-worktree cleanup.
if [ "$KIND" != secondmate ] && teardown_owns_worktree; then
  reap_task_worktree_processes worktree "$WT" "$TASK_TMP"
elif [ "$KIND" != secondmate ]; then
  reap_task_worktree_processes tasktmp "$TASK_TMP"
fi

# A refused, skipped, or failed Herdr close must never erase a live task's
# durable endpoint identity: unless the exact pane is confirmed gone, retain
# every record and stop before any removal below so a later rerun can retry
# the locked close. Only a structured not-found proves the pane gone; unknown
# presence, missing or malformed endpoint identity, and missing confirmation
# machinery all refuse.
if [ "$BACKEND" = herdr ]; then
  fm_backend_source herdr || true
  if ! declare -F fm_backend_herdr_endpoint_confirmed_gone >/dev/null 2>&1; then
    echo "error: herdr endpoint confirmation is unavailable for $ID; retaining every durable task record" >&2
    exit 1
  fi
  if ! fm_backend_herdr_endpoint_confirmed_gone "$T"; then
    echo "error: herdr pane $T for $ID is not confirmed gone; its close could not be confirmed after being refused, skipped, or failed; retaining every durable task record - rerun teardown once the close can run under the session lock" >&2
    exit 1
  fi
fi

# Writers can save changes while their run concludes or their processes exit.
# Re-prove the stopped copy on every backend before publishing completion or
# deleting its branch. Keep the later Treehouse stale-lock callback as well.
if teardown_owns_worktree && [ -d "$WT" ] && [ "$FORCE" != "--force" ] && [ "$CLOSE_WINDOW_IDLE" = 0 ]; then
  validate_worktree_teardown_safety || exit 1
fi

if [ "$CLOSE_WINDOW_ONLY" = 1 ]; then
  echo "close-window $ID complete (window $T closed; worktree, branch, task record, and backlog row kept)"
  exit 0
fi

# Record the exact backlog close after that proof: a process killed between
# removing the record and closing the row would otherwise leave nothing
# to reconstruct the close from. The marker is validated on write and replayed
# by the next session start if this run never reaches the transition below.
BACKLOG_CLOSED=0
BACKLOG_TRANSITION=$TEARDOWN_BACKLOG_TRANSITION
BACKLOG_TRANSITION_FLAGS=()
[ "$BACKLOG_TRANSITION" = close ] || BACKLOG_TRANSITION_FLAGS=(--retain)
BACKLOG_SKIP_REASON=
if [ "$TEARDOWN_BACKLOG_APPLIES" = 1 ]; then
  backlog_done_args || {
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID is not replayable; refusing destructive teardown" >&2
    exit 1
  }
  BACKLOG_CLOSED=1
  if ! fm_backlog_close_marker_write "$STATE" "$ID" "$DATA" "$TEARDOWN_META_SPAWN_GEN" \
      "${BACKLOG_TRANSITION_FLAGS[@]+"${BACKLOG_TRANSITION_FLAGS[@]}"}" \
      "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    echo "error: the pending backlog $BACKLOG_TRANSITION for $ID could not be recorded ($FM_BACKLOG_TRANSITION_ERROR); retaining every durable task record" >&2
    exit 1
  fi
else
  BACKLOG_SKIP_REASON=$TEARDOWN_BACKLOG_SKIP_REASON
fi

if [ "$HERDR_PRESENTATION_RETIRE_CANDIDATE" = 1 ]; then
  if [ "$(fm_backend_herdr_pane_agent_state "$HERDR_PRESENTATION_SESSION" "$HERDR_PRESENTATION_PANE")" = dead ]; then
    rm -f "$HERDR_PRESENTATION_JOURNAL"
  else
    echo "warning: exact herdr task-pane close could not be confirmed for $ID; retaining the presentation journal and attempting no workspace cleanup" >&2
  fi
elif [ "$BACKEND" = herdr ] \
     && { [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; }; then
  echo "warning: herdr presentation journal for $ID remains quarantined; no workspace cleanup was attempted" >&2
fi

# Best-effort: drop the local task branch so the shared repo does not accumulate refs.
if [ "$BACKEND" = orca ] && [ "$KIND" != secondmate ]; then
  if [ -d "$WT" ]; then
    branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
    if [ "$branch" != "HEAD" ]; then
      if git -C "$WT" checkout --detach -q 2>/dev/null; then
        git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
      fi
    fi
    remove_devin_project_hook_config "$WT" "$META" || exit 1
    rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" \
      "$WT/.opencode/plugins/fm-busy-state.js" \
      "$WT/.fm-grok-turnend" "$WT/.fm-kimi-turnend" "$WT/.fm-hermes-turnend" "$WT/.fm-devin-turnend"
  fi
  fm_backend_remove_worktree "$BACKEND" "$ORCA_WORKTREE_ID"
elif [ "$KIND" != secondmate ] && ! teardown_owns_worktree; then
  :
elif [ -d "$WT" ] && [ "$KIND" != secondmate ]; then
  branch=$(git -C "$WT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)
  if [ "$branch" != "HEAD" ]; then
    if git -C "$WT" checkout --detach -q 2>/dev/null; then
      git -C "$WT" branch -D "$branch" >/dev/null 2>&1 || true
    fi
  fi
  # Remove our hook file so a reused pool worktree cannot fire signals for a dead task.
  remove_devin_project_hook_config "$WT" "$META" || exit 1
  rm -f "$WT/.claude/settings.local.json" "$WT/.opencode/plugins/fm-turn-end.js" \
    "$WT/.fm-grok-turnend" "$WT/.fm-kimi-turnend" "$WT/.fm-hermes-turnend" "$WT/.fm-devin-turnend"
  # Kills remaining processes in the worktree (including the agent), resets, returns
  # to pool. treehouse resolves the pool from the working directory, so run it from
  # the project. teardown_treehouse_return tolerates transient and stale git locks
  # left by a killed crew process; see the script header for retry and stale-lock proof.
  post_lock_cleanup_check=
  if [ "$FORCE" != "--force" ] && [ "$KIND" != scout ] && [ "$KIND" != secondmate ]; then
    post_lock_cleanup_check=validate_worktree_teardown_safety
  fi
  teardown_treehouse_return "$WT" "$PROJ" "worktree" "$post_lock_cleanup_check" || {
    echo "error: treehouse return failed for worktree $WT; teardown aborted" >&2
    exit 1
  }
  # The slot is back in the pool, so this task's claim on it is spent. Dropping
  # it here - and only after a return that succeeded - keeps a returned slot
  # unclaimed until its next holder claims it, and leaves the claim in place
  # whenever the return did not actually happen.
  fm_treehouse_slot_owner_release "$WT" "$ID"
fi

if [ "$KIND" = secondmate ]; then
  [ -n "$HOME_PATH" ] || HOME_PATH=$WT
  remove_firstmate_home "$HOME_PATH" "secondmate home" "$ID" || exit $?
  remove_secondmate_registry_entry "$ID"
fi
remove_grok_turnend_auth "$STATE" "$ID" "$META"
remove_kimi_turnend_auth "$STATE" "$ID" "$META"
remove_devin_turnend_auth "$STATE" "$ID" "$META"
remove_hermes_turnend_auth "$STATE" "$ID" "$META"
fm_backend_clear_transition "$BACKEND" "$STATE" "$T" || true
# Remove the per-task temp root (/tmp/fm-<id>/, incl. its gotmp/ and the
# prepush-guard hooks dir bin/fm-spawn.sh installed for this task) recorded by
# spawn. The guard's only other presence was the dead endpoint's launch
# environment, so removing the dir fully retires it before the slot's next
# lease. Read before the state-file rm below; empty (pre-fix tasks without
# tasktmp=) is a no-op.
TEARDOWN_EVIDENCE_RETAINED=0
if ! teardown_archive_evidence strict; then
  TEARDOWN_EVIDENCE_RETAINED=1
  teardown_kept_stamp=$(date -u +%Y%m%dT%H%M%SZ)
  teardown_kept_tmp=${TASK_TMP:-<none>}
  teardown_kept_inbox=$STATE/$ID.inbox
  if [ -n "$TASK_TMP" ] && [ -d "$TASK_TMP" ] && [ ! -L "$TASK_TMP" ]; then
    teardown_kept_dest=$(teardown_archive_destination "$TASK_TMP.unarchived-$teardown_kept_stamp") \
      && mv -- "$TASK_TMP" "$teardown_kept_dest" && teardown_kept_tmp=$teardown_kept_dest
  fi
  if [ -d "$STATE/$ID.inbox" ] && [ ! -L "$STATE/$ID.inbox" ]; then
    teardown_kept_dest=$(teardown_archive_destination "$STATE/$ID.inbox.unarchived-$teardown_kept_stamp") \
      && mv -- "$STATE/$ID.inbox" "$teardown_kept_dest" && teardown_kept_inbox=$teardown_kept_dest
  fi
  echo "WARNING: final evidence archive for $ID failed; originals kept unarchived: tasktmp=$teardown_kept_tmp inbox=$teardown_kept_inbox; archive: sessions=${TEARDOWN_SESSION_ARCHIVE:-<none>} inbox=${TEARDOWN_INBOX_ARCHIVE:-<none>}; finish the copy by hand" >&2
fi
if [ "$TEARDOWN_EVIDENCE_RETAINED" = 0 ] && [ -n "$TASK_TMP" ]; then
  rm -rf "$TASK_TMP"
fi
fm_pr_poll_cleanup_remove "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh" || exit 1
retire_busy_state "$STATE" "$ID" "$BUSY_GEN" || exit 1
# state/<id>.git-hooks is the agent-trailer strip layer fm-spawn installed in
# front of the guard (bin/fm-git-strip-ai-trailers.sh).
[ "$TEARDOWN_EVIDENCE_RETAINED" = 1 ] || rm -rf -- "$STATE/$ID.inbox"
rm -rf -- "$STATE/$ID.omp-doorbell-ready.requests" "$STATE/$ID.git-hooks" "$STATE/$ID.budget"
status_retire_presentation_task "$STATE" "$ID" || exit 1
rm -f "$STATE/$ID.turn-ended" \
  "$STATE/$ID.allow-rewrite" "$STATE/$ID.allow-bitbucket" "$STATE/$ID.allow-branch" \
  "$STATE/$ID.control-parked" \
  "$STATE/$ID.pi-ext.ts" "$STATE/$ID.omp-ext.ts" "$STATE/$ID.omp-ready" \
  "$STATE/$ID.omp-started" "$STATE/$ID.omp-doorbell-ready" \
  "$STATE/$ID.omp-doorbell-failed" \
  "$STATE/$ID.grok-turnend-token" "$STATE/$ID.kimi-turnend-token" "$STATE/$ID.devin-turnend-token" \
  "$STATE/$ID.devin-config.json" \
  "$STATE/$ID.agy-settings.json" "$STATE/$ID.agy-state" "$STATE/$ID.agy-brief.md" \
  "$STATE/$ID.hermes-turnend-token" "$STATE/$ID.hermes-session" \
  "$STATE/$ID.hermes-started" \
  "$STATE/.$ID.open-decisions-cursor"
remove_agy_conversation_pointers "$STATE" "$ID" || exit 1
if [ "$KIND" = secondmate ]; then
  rm -f -- "$(fm_secondmate_nudge_marker_path "$STATE" "$ID")"
fi
# Per-generation turn-end markers (state/<id>.turn-ended.<spawn_gen>) for every gen.
for _turnend_marker in "$STATE/$ID".turn-ended.*; do
  [ -e "$_turnend_marker" ] || continue
  rm -f -- "$_turnend_marker"
done
# The record is gone, so the backlog must not still show this task in flight
# when teardown reports success. Still under this task's meta lock, so a steer
# racing the same id stays serialized exactly as it was before. A captain-held
# row takes the retain transition here instead of the close: same record, same
# ordering, the row returns to Queued with its deliverable recorded.
if [ "$BACKLOG_CLOSED" = 1 ]; then
  BACKLOG_CLOSE_MARKER=$(fm_backlog_close_marker_path "$STATE" "$ID") || exit 1
  if ! fm_backlog_atomic_transition "$BACKLOG_TRANSITION" "$STATE/$ID.meta" "$BACKLOG_CLOSE_MARKER" \
      "$DATA" "$ID" "$STATE" "${BACKLOG_DONE_ARGS[@]+"${BACKLOG_DONE_ARGS[@]}"}"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    if [ "$BACKLOG_TRANSITION" = retain ]; then
      echo "error: $ID's endpoint and local copy are cleaned up, but its captain-held backlog item could not be returned to Queued atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending retention is recorded and the next session start retries it" >&2
    else
      echo "error: $ID's endpoint and local copy are cleaned up, but its backlog item could not be closed atomically ($FM_BACKLOG_TRANSITION_ERROR); the pending close is recorded and the next session start retries it" >&2
    fi
    exit 1
  fi
else
  # A host-local remote-secondmate teardown removes its route metadata as part
  # of retiring the persistent home.  Once that home is gone, the authorized
  # state directory no longer exists, so there is no second record-removal
  # step to perform.  Local secondmates keep their parent state directory and
  # still take the normal guarded removal path below.
  if [ "$KIND" = secondmate ] && [ ! -d "$STATE" ]; then
    :
  elif ! fm_backlog_atomic_transition remove "$STATE/$ID.meta" "task record" "$STATE"; then
    fm_lock_release "$META_LOCK"
    META_LOCK_HELD=0
    echo "error: $ID's endpoint and local copy are cleaned up, but its task record could not be removed ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
fi
fm_lock_release "$META_LOCK"
META_LOCK_HELD=0
if [ -x "$FM_ROOT/bin/fm-ext-waiting-pin.sh" ]; then
  FM_HOME="$FM_HOME" "$FM_ROOT/bin/fm-ext-waiting-pin.sh" refresh >/dev/null 2>&1 || true
fi
if [ "$KIND" != scout ] && [ "$KIND" != secondmate ] && [ "$MODE" != local-only ]; then
  "$FM_ROOT/bin/fm-fleet-sync.sh" "$PROJ" || true
fi
if teardown_owns_worktree; then
  echo "teardown $ID complete (window $T, worktree $WT)"
else
  echo "teardown $ID complete (window $T; pool slot $WT left to task $TEARDOWN_SLOT_REASSIGNED_TO${TEARDOWN_SLOT_REASSIGNED_HOME:+ (home $TEARDOWN_SLOT_REASSIGNED_HOME)}, which it was reassigned to)"
fi
backlog_refresh_reminder
