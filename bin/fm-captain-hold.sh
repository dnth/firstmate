#!/usr/bin/env bash
# fm-captain-hold.sh - deterministic mechanics for tasks held for the captain.
#
# The semantic policy is owned once by
# .agents/skills/captain-hold-lifecycle/SKILL.md. This script never reads
# report, visual-review, chat, or terminal prose to guess whether the captain
# owes an answer. The invoking agent decides what is genuinely waiting on the
# captain; this script supplies guarded creation, a durable record of what the
# captain actually said, the investigation completion gate, and the one
# keyed-answer intake every channel feeds.
#
# Settings: FM_CAPTAIN_HOLD_REVIEW_DAYS (default 14) is the days after the
# hold-set stamp a captain call becomes due for review. Override per invocation:
# new holds persist the resulting date; existing holds without a review-by line count from
# their hold-set stamp plus this interval. --until is unrelated: it defers a
# call and hides it from the live surface until its date, while a review-by
# date keeps the call live and visible at once.
# FM_CAPTAIN_HOLD_TODAY is a test-only YYYY-MM-DD override for today's UTC date.
#
# There is no separate decision type. A captain call is an ordinary backlog
# task held for the captain through this script's mandatory `hold` subcommand,
# and its identity is simply the task id. Older installs created derived
# `<origin>-decision-<key>` identities through bin/fm-decision-hold.sh; those
# rows are already plain task ids, so they keep working here unchanged, and
# the legacy inputs noted below resolve them without a migration.
# All backlog reads and mutations address the active home's configured data
# directory the way bin/fm-backlog-transition-lib.sh does, which keeps main-home
# and secondmate-home ownership aligned with the work that discovered the call.
#
# Usage:
#   fm-captain-hold.sh hold <task-id> --reason <reason> \
#     [--title <title>] [--repo <repo>] [--origin <origin-id>] [--until YYYY-MM-DD] \
#     [--endpoint <endpoint-id>]
#   fm-captain-hold.sh answer <task-id> --decision-file <path> [--release | --close-live]
#   fm-captain-hold.sh answers [<legacy-origin> | --any-origin] --source <provenance> [--no-steer]   (keyed answers on stdin)
#   fm-captain-hold.sh reconcile-requests --source-id <source-id> --source <provenance>   (task ids on stdin)
#   fm-captain-hold.sh bind <source-id> [<legacy-origin> | --any-origin]
#   fm-captain-hold.sh unbind <source-id>
#   fm-captain-hold.sh binding <source-id>
#   fm-captain-hold.sh complete <origin-id> (--none | <task-id>...)
#   fm-captain-hold.sh verify <origin-id> [--require-answered]
#   fm-captain-hold.sh due
#   fm-captain-hold.sh open <task-id> [--identity [--deferred-until]] [--distinguish-absent]
#   fm-captain-hold.sh link <task-id> --endpoint <endpoint-id>
#   fm-captain-hold.sh endpoint-open <endpoint-id> [--identity]
#   fm-captain-hold.sh answered <task-id>
#   fm-captain-hold.sh diverged
#   fm-captain-hold.sh reconcile list
#   fm-captain-hold.sh reconcile close <task-id> --evidence-file <path>
#   fm-captain-hold.sh reconcile note <task-id> --note-file <path>
#
# `hold` places an existing task under an active captain hold, or creates the
# task first when no work item exists to hold (--title required to create; the
# optional --origin records provenance in the new task's body and supplies the
# default repo from that origin's metadata). Prefer holding the work item the
# question gates over minting a new row. Creating a missing row uses
# `tasks-axi add --kind captain`: that kind is backlog metadata, and the Beads
# adapter maps it to native issue type `task`. Captain holds use a body-level
# review date rather than a backend due field, so the create waives
# Beads `due.required` through `BD_DUE_REQUIRED` rather than inventing a due
# date or registering a `types.custom` captain issue type. The command records
# a UTC `Captain hold set:` timestamp in the task body, followed by a
# `Captain hold review by:` date using the interval above,
# so a call that sits unanswered resurfaces for review. Repeating
# an active hold preserves the existing lines, while re-holding released work
# starts a new lifecycle. A task already closed is refused rather than
# reopened. The review-by date never defers the call, never touches the hold
# bit, and never reaches `--until`'s expiry path: the call stays live and
# visible at once.
# `--until` records the captain's own deferral date through `tasks-axi hold
# --until`, so a "revisit later" answer is stored as a date instead of a live
# card.
#
# `answer` records the captain's exact words and resolves the call in the same
# act. It requires a non-empty captain decision file of at most 8192 bytes.
# With config/hold-answer-words present, it also refuses a file holding only
# an option selection (one letter or digit, bare, in parentheses, or followed
# by `.` or `)`, with any surrounding blanks), because the displayed option
# words must be recorded with it. It writes a resolution block while preserving
# the leading hold-set stamp until
# the close succeeds (the previous body is preserved and archived through
# tasks-axi --archive-body). It closes a question with `tasks-axi done` - or,
# with `--release`, lifts the hold with `tasks-axi unhold` so a captain-gated
# WORK item resumes without closing - and restores resolution-first body
# ordering. A close-mode answer on an open task with live worker metadata
# (state/<id>.meta is a regular, non-symlink file) is refused before the task
# is changed: pass
# `--release` to lift the hold so the work resumes, or `--close-live` to close
# it deliberately, which records the same answered mode as a question close.
# Question-shaped held items with no worker metadata close exactly as before.
# `--release` is attended-only: while the away record state/.afk exists an
# answer that actually releases the hold is refused before anything is written,
# so an away-mode supervisor cannot lift a captain hold with its own words and
# then steer the held work; the captain releases the hold in an attended
# session. A closing answer without `--release`, and a deferral or abandonment
# of a release-mode card, does not release the hold and is not gated by
# posture. A keyed answer on the `answers` intake that releases is refused the
# same way and reported as `refused:`.
# An exact retry also completes unfinished ordering normalization and
# is idempotent only when its requested close mode
# matches the newest record; a changed decision or a mode mismatch is rejected.
# TWO STANDING ANSWERS. The keyed intake also understands the captain's two
# standing ways out of a call, so a button label from bin/fm-ext-ask.sh and the
# same words typed in chat take one path. "Save and defer" or "defer" re-holds
# the task through `--until` seven days from today, so the ordinary date gate,
# board placement, and dated watcher wake resurface it; "defer to YYYY-MM-DD",
# "defer until YYYY-MM-DD", and "defer YYYY-MM-DD" use that date. When the text
# after "defer", "defer to", or "defer until" is one token that is not a real
# future calendar date ("defer to Friday"), the answer is skipped with a reason
# and the call stays held; a tail of two or more words is ordinary prose and is
# recorded verbatim.
# "Abandon" records the captain's words as the resolution and closes the task
# without doing the work, taking the explicit close-live mode when a live worker
# record exists. Either answer then clears the task's idle worker window.
# A deferral uses bin/fm-teardown.sh --close-window-idle, which stops only an
# idle worker and never touches the worktree, branch, or files, so unlanded
# work is kept and never blocks it, while a mid-turn worker refuses. An
# abandonment uses --close-window, the full landed-work safety gate, and keeps
# the worktree, branch, record, and backlog row whenever unlanded work would be
# lost. Any other text is the
# captain's own words and records as an ordinary answer. `answer` itself refuses
# a decision file that is only a standing answer, so a chat channel that records
# directly cannot bypass the deferral or abandonment mechanics.
# A re-held task may record a new answer on top. On a task already closed outside this script,
# `answer` records the missing resolution block (the old `repair` path) only
# when the task still carries the captain-hold provenance tasks-axi preserves
# through a close, so an ordinary finished task cannot be dressed up as an
# answered captain call. A hold that expired by date (`--until` in the past) is
# still answerable: the surviving hold annotations, not tasks-axi's live
# `held:` bit, prove the captain owned it.
#
# ONE KEYED-ANSWER INTAKE, FED BY EVERY CHANNEL.
# "A keyed answer resolves its matching captain-held task" is a single
# capability, owned here and nowhere else. `answers` reads
# `<task-id>\t<answer>\t<label>[\t<mode>]` lines on stdin and resolves each named
# task through the very same `answer` path above, so every guard applies
# identically no matter which channel the answer arrived on. The key IS the
# task id - no identity arithmetic. With config/hold-answer-words present, an
# answer that is only an option selection (surrounding blanks ignored) needs
# the label carrying the option words as the captain saw them; a missing or
# blank label reports the row `skipped:` and feeds nothing, because missing
# words are never inferred. With that same flag, blank labels are omitted and
# a non-reconciled resolution record ends with one `Selected answer:` line only
# when it holds a single-line selection: the displayed label when present, else
# the answer, else a decision that is one line long. A multi-line decision with
# no `Answer:` or `Answer as shown to the captain:` line has no such line.
# The optional fourth field selects the close:
# empty or `done` completes the task, `release` lifts the hold so held work
# resumes, and `close-live` completes a task that carries live worker metadata
# (the explicit override for the `answer` live-worker guard); anything else is
# skipped. A key that names no task, a task that is
# not held for the captain, or a task already closed is reported as `skipped:`
# and feeds nothing. A replayed delivery whose answer digest and requested
# close mode both match the newest record is reported `closed:` and is a no-op;
# skipped. The command exits nonzero when any key was
# skipped or a required steer failed. `--source` is provenance text recorded in the
# durable decision, never a behavior switch: this command has no per-channel
# branch and no knowledge of chat, review decks, or any transport.
# After a key closes - including an idempotent replay - `answers` also steers
# the owning task through bin/fm-send.sh so the captain's words reach the
# worker as a durable inbox record plus the ordinary doorbell. The owner is
# the recorded `Origin:` task when the call was minted for another task's
# review, else the legacy `<origin>-decision-<key>` prefix, else the held task
# itself; a candidate without state/<id>.meta is not a live task and is passed
# over, and a close with no live owner reports `steer-skipped:` rather than
# pretending delivery. A steer that fails after the durable close reports
# `steer-failed:` and fails the command so the caller retries the same keyed
# line. `--no-steer` is the explicit internal exception for a channel that
# already delivered the answer itself (bin/fm-send.sh --resolve-key); it is
# never inferred from provenance.
# Legacy input: an optional positional origin (or a stored concrete-origin
# binding) makes a key that names no task fall back to the old
# `<origin>-decision-<key>` identity, so an in-flight pre-collapse channel
# keeps closing its rows; `--any-origin` and the stored `(any)` marker mean
# what an absent origin means and are accepted for the same reason.
#
# RECONCILE IS RESERVED AT THIS INTAKE, NOT FILTERED IN A CHANNEL.
# The exact answer value `reconcile` means "go re-check reality", never "the
# captain answered". `answers` matches it before it reads the close mode,
# visibly refuses it, and never passes it to `answer`, so no channel and no
# card-declared mode can turn it into a close, release, or request. A separate
# `reconcile-requests` intake verifies a captured source's binding before it
# records a durable request under `state/reconcile-requests/`.
#
# `reconcile` is the verify-then-decide half. Both outcomes require the pending
# request created by the captain's board selection. `close` is the moot outcome:
# it requires the evidence that made the call moot, writes a `reconciled` resolution record
# under a `Reconciliation evidence:` label so it can never read as the
# captain's words, and closes the task. `note` is the still-active outcome: it
# appends one dated `Captain hold reconciled:` note and leaves the hold in
# place. A normal answer also retires the request because the call is settled.
# `list` is the read-only enumeration.
# docs/captain-hold-lifecycle.md owns the semantics.
#
# A channel's ONLY job is to turn whatever it received into those keyed lines
# and pipe them here. It must never map keys to tasks, build decision records,
# choose a close mode beyond what its card declared, or close anything itself.
#
# `bind`, `unbind`, and `binding` record that a captured-answer SOURCE feeds
# this intake, for any channel whose answers arrive detached from their origin
# (a process-event source id, for example). The binding is a private record
# under `state/decision-bindings/`; a source with no binding feeds nothing, so
# this whole path is opt-in per source and an unbound source behaves as if it
# did not exist. `bind` deliberately does not require the source to exist yet,
# so a channel can be bound BEFORE it is armed. The optional second argument
# exists only for legacy pre-collapse records and callers: a concrete origin is
# stored verbatim and used as the composition fallback above, and
# `--any-origin` stores the same `(any)` marker a plain `bind <source-id>`
# stores. `binding` prints the stored value verbatim and `answers` accepts it,
# so the process-event runner's feed seam is unchanged.
#
# `complete` is the shared investigation and visual-review completion gate.
# It attests, in the origin task's metadata, the reviewed inventory of
# captain-held tasks that carry the origin's unresolved captain calls.
# `--none` is an explicit semantic attestation that the just-reviewed surface
# has no unresolved captain call, and is refused while the origin still has an
# open keyed status decision. With a non-empty inventory, every listed task is
# verified durable (actively captain-held, or closed with a recorded answer),
# the inventory is unioned idempotently into the metadata, and every still-open
# keyed status decision is transferred to its durable owner with a
# `captain-held [key=...]` status close naming the inventory. Later review
# passes may add ids. A post-teardown visual review can complete against the
# surviving report and tasks without recreating task state.
# `verify` is read-only and is called by scout teardown, so teardown cannot
# erase a source before this gate has succeeded: every recorded inventory
# entry must still be durable and no keyed status decision may be open.
# `--require-answered` additionally requires a resolution for each live linked
# task's latest hold lifecycle; archived entries remain valid. Pane autoclose
# uses this stricter mode; scout teardown keeps the ordinary durability gate.
# Metadata compatibility: the attestation keeps the historical
# `decisions_reviewed=1` and `decision_keys=` keys, and an inventory entry that
# names no existing task resolves through the legacy `<origin>-decision-<entry>`
# identity, so pre-collapse metadata written by fm-decision-hold.sh verifies
# unchanged. An entry that exists as a task id is always that task. On the
# Beads backend an attested legacy markdown id that resolves to no task is
# accepted through the migrated row fm-hold-migration produced, found by the
# authoritative evidence first: a row whose notes carry the marker line
# "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>". Only when no row carries that line is the legacy id tried under
# the configured beads prefix, and that name-only guess is accepted solely for
# a single row still held for the captain; two such rows refuse rather than
# attest, and `complete` names each prefix-resolved row beside its attested
# legacy id so the guess stays auditable.
# Done retention: on the markdown backend tasks-axi's `done_keep` trim (and any
# `prune` of another section) moves rows, answered captain calls included, out
# of the configured backlog into the Done archive tasks-axi resolves for it
# (`[markdown] archive`, else done-archive.md beside the backlog). An inventory
# entry that no live row carries, or whose live row never carried a captain
# hold (no captain hold kind, hold-set stamp, or resolution record - a later
# row reusing the id), is therefore judged by the newest archived row of that
# id that did carry one, whichever section it was pruned from: it is durable
# only when that row's resolution record settles the row's latest lifecycle,
# so a re-held row archived with only an earlier lifecycle's record refuses.
# An archived captain row with no recorded answer refuses, an archived row
# never counts as still held, and a live row carrying captain-hold provenance
# is always judged on its own, so an older archived answer cannot settle a
# newer lifecycle. `complete` names each entry the archive evidenced.
#
# `open` is the read-only predicate a mechanical closer asks before it may
# retire a task's row: is this task still an open captain call? Exit 0 means it
# is (not Done, hold kind captain), 1 means it is not, and 2 means the answer
# could not be established, so a caller that must never close a live call can
# treat "cannot tell" as its own case instead of as a no. With
# `--distinguish-absent`, an absent local task returns 3 instead of 1; a home
# with no backlog file counts as absent, because it records no captain calls.
# It prints nothing on these predicate results and mutates nothing, unless
# `--identity` asks it to print this call's
# LIFECYCLE identity, which it does on an exit 0 only. That identity - the
# hold-set stamp and the count of recorded answers - is what distinguishes two
# successive calls on one task id: re-holding released work starts a new
# lifecycle without necessarily touching the task's status log, so a consumer
# that bounds repeated work per call cannot use the task id alone.
# bin/fm-teardown.sh asks it before its automatic
# backlog close and, on 0, returns the row to Queued with its deliverable
# recorded instead (bin/fm-backlog-transition-lib.sh owns that transition), so
# holding the very work item a question gates is safe; only `answer` with the
# captain's words or evidence-backed `reconcile close` closes the call.
# bin/fm-watch.sh asks it when an ordinary
# crew task reaches a due stale alarm - its open backlog hold need not appear in
# the task's last status line - and on a 0 bounds repeated alarms from new pane
# hashes for the decision.
# `--deferred-until` is valid only together with `--identity`, and the one
# read then prints the lifecycle identity on the first line and the future
# `hold_until` date on the second, empty when the call is not deferred, so a
# caller never spends two backlog reads on one call. The local Discord bridge
# uses it to settle a decision post as deferred without treating it as
# answered.
#
# `link` records which supervision endpoint a captain call covers,
# so the watcher can bound repeat alerts for an endpoint whose fate already
# waits on that call. The link is a private record under
# `state/captain-hold-endpoints/`, one `<endpoint-id>.links` file holding a
# schema line and one `task=<task-id>` line per linked call. `link` requires the
# task to be an open captain call and is idempotent; a successful answer, release, or evidence-backed reconcile close removes the
# task's links. `hold ... --endpoint <endpoint-id>` writes the link in the same
# act as the hold.
# `endpoint-open <endpoint-id> [--identity]` is the read-only predicate the
# watcher asks: exit 0 prints the first still-open linked task id (with
# `--identity`, the call's `<hold-set stamp>#<recorded answers>` lifecycle after
# a tab), 1 means no linked call is open, and 2 means the record could not be
# read. The watcher treats 2 as not-held, so an unreadable record never
# suppresses an alert. The record format and this predicate are owned here; the
# watcher's backoff behavior is owned by docs/configuration.md.
#
# `answered` is the read-only reader for what a closed call recorded. It prints
# the newest resolution record's mode on the first line, the captain's answer
# on the second - the record's `Answer:` line when it carries one (every keyed
# answer does), else the first paragraph of the recorded decision, and nothing
# for a `reconciled` record, whose evidence is not the captain's words - and on
# the third the count of resolution records, the same count `open --identity`
# reports after its `#`, then the surviving hold-set stamp on the fourth line.
# Exit 0 means a record was found, 1 means the task
# carries none, and 2 means the row could not be read. The local Discord bridge
# uses it to show on a decision post which option an answer given elsewhere
# chose, and the stamp plus count to distinguish its lifecycle from a re-hold.
#
# `due` is the read-only review-by report: every still-open captain-held task
# whose review-by date is today or earlier, with older holds
# that carry no review-by line counted from their hold-set stamp plus the
# interval. Calls with a current-lifecycle resolution, released or closed calls,
# blocked calls, deferred (--until future), and not-yet-due calls never list.
# It mutates nothing and never clears a hold.
# It requires the Markdown backlog backend and the installed tasks-axi package's
# parser and row projection; other backends are refused. The drain and waiting
# pin each bound this read at 20 seconds and omit due marking if it fails.
# `diverged` is the read-only guard over the seam between the two records of
# one captain call. See "record divergence" beside command_diverged below.
#
# Resolution records: the block written into the body names this script, the
# decision digest, and a `Resolution mode:` of answered, released, repaired, or
# reconciled. Records written by the retired fm-decision-hold.sh (routed,
# declined, answered, repaired) are recognized everywhere a record is read, so
# nothing already closed needs rewriting.
#
# Parent channel: inside a secondmate home a task held for the captain, and its
# answer, are captain-facing facts the moment they are recorded, so `hold`
# publishes `needs-decision [key=captain-hold-<task>-<n>]` and `answer` (and
# `answers`) the matching `resolved` line on the parent channel through
# bin/fm-parent-channel-lib.sh, whether or not the mate model appends anything.
# <n> is the count of resolution records the body already carries plus one, so
# a released and re-held task opens and closes a distinct parent decision with
# no new persisted state, and an exact retry republishes the same line, which
# the channel deduplicates. A main home has no channel and publishes nothing.
# The hold or answer is already durable in the backlog, so a channel that
# cannot be written is reported as `actionable:` on stderr rather than undoing
# the record; bin/fm-inactive-reconcile.sh's diagnostics name a broken binding.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-captain-answer-lib.sh
. "$SCRIPT_DIR/fm-captain-answer-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-parent-channel-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-parent-channel-lib.sh"

PARENT_HOLD_PUBLISHED=0
publish_parent_hold() {  # <task-id> <occurrence> <verb> <note>
  local id=$1 occurrence=$2 verb=$3 note=$4 rc=0
  PARENT_HOLD_PUBLISHED=0
  fm_parent_channel_report "$FM_HOME" "$STATE" \
    "$verb [key=captain-hold-$id-$occurrence]: captain hold $id: $(fm_parent_channel_clean_note "$note")" || rc=$?
  case "$rc" in
    0|1) PARENT_HOLD_PUBLISHED=1 ;;
    *) printf 'actionable: task %s is held for the captain in this home but that did not reach the parent channel (rc=%s)\n' "$id" "$rc" >&2 ;;
  esac
}

CAPTAIN_META_LOCK=
CAPTAIN_META_LOCK_HELD=0
CAPTAIN_CONTROL_LOCK=
CAPTAIN_CONTROL_LOCK_HELD=0
captain_hold_cleanup() {
  if [ "$CAPTAIN_META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_META_LOCK" || true
    CAPTAIN_META_LOCK_HELD=0
  fi
  if [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ]; then
    fm_lock_release "$CAPTAIN_CONTROL_LOCK" || true
    CAPTAIN_CONTROL_LOCK_HELD=0
  fi
}
trap captain_hold_cleanup EXIT

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

fail() {
  printf 'fm-captain-hold: %s\n' "$*" >&2
  exit 1
}

validate_slug() {  # <label> <value>
  local label=$1 value=$2
  case "$value" in
    ''|*[!A-Za-z0-9._-]*) fail "$label must be a non-empty privacy-safe slug: $value" ;;
  esac
}

validate_one_line() {  # <label> <value>
  local label=$1 value=$2
  [ -n "$value" ] || fail "$label must not be empty"
  case "$value" in
    *$'\n'*|*$'\r'*) fail "$label must be one line" ;;
  esac
}

acquire_task_control_lock() {  # <task-id>
  CAPTAIN_CONTROL_LOCK="$STATE/.control-$1.lock"
  fm_lock_acquire_wait "$CAPTAIN_CONTROL_LOCK" || return 1
  CAPTAIN_CONTROL_LOCK_HELD=1
}

release_task_control_lock() {
  [ "$CAPTAIN_CONTROL_LOCK_HELD" = 1 ] || return 0
  fm_lock_release "$CAPTAIN_CONTROL_LOCK"
  CAPTAIN_CONTROL_LOCK_HELD=0
  CAPTAIN_CONTROL_LOCK=
}

sha256_text() {  # <text>
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | awk '{print $1}'
  else
    fail "shasum or sha256sum is required"
  fi
}

# The legacy derived identity older installs minted for a captain call.
# Kept only to resolve pre-collapse rows, metadata entries, and channel keys.
legacy_hold_id() {  # <origin-id> <key>
  printf '%s-decision-%s' "$1" "$2"
}

# The legacy any-origin binding marker. Slug validation rejects parentheses, so
# no real origin id or task id can collide with it.
BINDING_ANY='(any)'

DECISION_TEXT=''
DECISION_DIGEST=''

is_blank() {  # <text>
  case "$1" in *[![:space:]]*) return 1 ;; esac
  return 0
}

# Surrounding blanks never turn a bare option into its displayed words.
is_option_selection() {  # <text>
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  text=${text%"${text##*[![:space:]]}"}
  case "$text" in
    [A-Za-z0-9]|\([A-Za-z0-9]\)|[A-Za-z0-9][.\)]) return 0 ;;
  esac
  return 1
}

load_decision() {  # <path>; sets DECISION_TEXT and DECISION_DIGEST
  local path=$1 decision
  [ -n "$path" ] || fail "--decision-file is required"
  [ -f "$path" ] || fail "decision file does not exist: $path"
  decision=$(cat "$path")
  [ -n "$decision" ] || fail "decision file must not be empty"
  [ "$(printf '%s' "$decision" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "decision file exceeds 8192 bytes"
  if [ -f "$CONFIG/hold-answer-words" ] && is_option_selection "$decision"; then
    fail "decision file contains only option $decision; include the displayed option words"
  fi
  if [ -n "$(fm_captain_answer_action "$decision")" ]; then
    fail "decision file holds the standing answer '$decision'; record it through bin/fm-captain-hold.sh answers so its deferral or abandonment mechanics run"
  fi
  DECISION_TEXT=$decision
  DECISION_DIGEST=$(sha256_text "$decision")
}

# Mutations address the configured data directory's backlog from its root, the
# way bin/fm-backlog-transition-lib.sh addresses every transition, so a home
# with a relocated data directory keeps one backlog. The explicit --file file
# belongs to the markdown backend only; a non-markdown backend is addressed by
# the root's own tasks-axi configuration, exactly like the transition library's
# mutate path.
tasks_axi() {
  local data file root backend
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  root=$(fm_backlog_root "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") || fail "$FM_BACKLOG_TRANSITION_ERROR"
    (cd "$root" && tasks-axi "$@" --file "$file")
  else
    (cd "$root" && tasks-axi "$@")
  fi
}

require_tasks_axi() {
  fm_tasks_axi_compatible || fail "compatible tasks-axi is required"
  tasks-axi hold --help 2>&1 | grep -F -- '--kind captain' >/dev/null \
    || fail "tasks-axi does not expose the captain-hold contract"
}

# Read one row into TASK_SHOW_OUTPUT; a non-zero return means the row is
# absent. A read that could not finish inside its bound is NOT absence, and
# every caller below would otherwise spend it as one - minting a duplicate task,
# skipping a keyed answer, or reporting a task that exists as missing. So the
# bound's own status stops the command instead, loudly and by name, and it
# leaves 124 intact rather than collapsing to fail's 1 so a caller running this
# inside a command substitution can still tell a wedged backend from a
# genuinely unknown id.
TASK_SHOW_OUTPUT=
task_show() {  # <id>; sets TASK_SHOW_OUTPUT
  local data status=0 reason
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  TASK_SHOW_OUTPUT=$(fm_backlog_row_show "$data" "$1" --full 2>/dev/null) || status=$?
  if [ "$status" -eq 124 ]; then
    reason=${TASK_SHOW_OUTPUT%%$'\n'*}
    printf 'fm-captain-hold: %s\n' \
      "${reason:-tasks-axi show $1 exceeded its backlog read bound}" >&2
    exit 124
  fi
  return "$status"
}

# Read one row into `show`, failing with <absence-message> only when the read
# genuinely failed; a read-bound hit (124) stops the command by name instead.
# task_show must be called in THIS shell, not inside a command substitution:
# it carries the row in TASK_SHOW_OUTPUT, which a subshell cannot hand back.
task_show_or_fail() {  # <id> <absence-message>; sets show
  task_show "$1" || {
    [ "$?" -ne 124 ] || fail "the backlog backend exceeded its read bound reading $1"
    fail "$2"
  }
  show=$TASK_SHOW_OUTPUT
}

show_field() {  # <show-output> <field>
  local output=$1 field=$2
  printf '%s\n' "$output" | sed -n "s/^  $field: //p" | head -1
}

# A shown scalar field arrives as a JSON-encoded bare string, which decode_json
# accepts only where the installed JSON::PP defaults allow_nonref on. Older
# libraries default it off and reject the whole value as "must be object or
# array", so ask for it explicitly rather than inheriting the local default.
decode_shown_value() {  # <shown-field>
  local value=$1
  case "$value" in
    \"*\")
      printf '%s' "$value" | perl -MJSON::PP -e '
        local $/;
        my $value = JSON::PP->new->utf8->allow_nonref->decode(<STDIN>);
        binmode STDOUT, ":raw";
        utf8::encode($value) if utf8::is_utf8($value);
        print $value;
      '
      ;;
    *) printf '%s' "$value" ;;
  esac
}

# Decode show-encoded scalar fields and normalize the empty marker.
show_field_value() {  # <show-output> <field>
  local value
  value=$(decode_shown_value "$(show_field "$1" "$2")")
  [ "$value" != '-' ] || value=''
  printf '%s' "$value"
}

origin_exists_here() {  # <origin-id>
  [ -f "$STATE/$1.meta" ] && return 0
  [ -f "$DATA/$1/report.md" ] && return 0
  task_show "$1"
}

list_has_key() {  # <comma-list> <key>
  case ",$1," in
    *",$2,"*) return 0 ;;
    *) return 1 ;;
  esac
}

sorted_key_union() {  # <comma-list> <newline-or-space-separated-new-keys>
  local existing=$1 new=$2
  {
    printf '%s\n' "$existing" | tr ',' '\n'
    printf '%s\n' "$new" | tr ' ' '\n'
  } | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -
}

meta_value() {  # <meta> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

# The status decisions still open for completion purposes on <origin-id>.
# status_open_decisions is the fold's truth; this wrapper keeps the fork's
# single-owner terminal rule upstream applies inside its own fold instead: a
# ship/scout task whose LAST status line is a terminal done/failed declaration
# has no live open set, while a secondmate's terminal line describes other work
# and cannot clear one. fm-captain-hold's `complete` and `verify` read the open
# set through here so a worker's terminal declaration does not wedge the
# completion gate behind a stale keyed decision.
origin_open_decisions() {  # <origin-id>
  local origin=$1 meta="$STATE/$1.meta" status_file="$STATE/$1.status" open kind last verb
  open=$(status_open_decisions "$status_file")
  [ -n "$open" ] || return 0
  [ -f "$meta" ] || { printf '%s' "$open"; return 0; }
  kind=$(meta_value "$meta" kind)
  [ -n "$kind" ] || kind=ship
  if [ "$kind" != secondmate ]; then
    last=$(last_status_line "$status_file")
    verb=$(status_line_verb "$last")
    case "$verb" in
      done|failed) return 0 ;;
    esac
  fi
  printf '%s' "$open"
}

# A resolution record written by this script or by the retired
# fm-decision-hold.sh. Both carry the same leader-then-captain-decision shape.
body_has_resolution_record() {  # <task-body>
  case "$1" in
    *"Resolution recorded by fm-captain-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-decision-hold."*"Captain decision:"*) return 0 ;;
    *"Resolution recorded by fm-captain-hold."*"Reconciliation evidence:"*) return 0 ;;
  esac
  return 1
}

body_has_current_resolution_record() {  # <shown-task-body>
  local body
  body=$(decode_shown_value "$1") || return 1
  decoded_body_has_current_resolution_record "$body"
}

# Whether the newest record is linked to the hold-set stamp the body opens with.
decoded_body_has_current_resolution_record() {  # <decoded-task-body>
  local body=$1 stamp
  stamp=$(body_hold_set_timestamp "$body")
  [ -n "$stamp" ] || return 1
  body_has_resolution_record "$body" || return 1
  printf '%s\n' "$body" | awk -v stamp="$stamp" '
    /^Resolution recorded by fm-(captain|decision)-hold\.$/ {
      if (record || $0 != "Resolution recorded by fm-captain-hold.") exit
      record = 1
      next
    }
    record && /^$/ { exit }
    record && $0 == "Hold stamp: " stamp { matched = 1 }
    END { exit !matched }
  '
}

# The recorded decision digest of either record format, from the show-escaped
# body (multi-line bodies print as one quoted line with \n escapes). Records
# are prepended, so the first match is the newest record.
recorded_decision_digest() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Decision digest: "*) rest=${rest#*"Decision digest: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

# How many resolution records the shown body carries, in either record format.
resolution_record_count() {  # <task-body>
  local body
  body=$(decode_shown_value "$1") || return 1
  printf '%s\n' "$body" \
    | grep -Ec '^Resolution recorded by fm-(captain|decision)-hold\.$' || true
}

# The newest record's `Resolution mode:` value; empty for a record predating it.
recorded_resolution_mode() {  # <task-body>
  local rest=$1
  case "$rest" in
    *"Resolution mode: "*) rest=${rest#*"Resolution mode: "} ;;
    *) return 1 ;;
  esac
  rest=${rest%%\\n*}
  rest=${rest%%$'\n'*}
  printf '%s' "$rest"
}

closed_answer_replay_mode_compatible() {  # <mode> <task-body>
  case "$1" in
    answered|repaired|routed) return 0 ;;
  esac
  return 1
}

# The record's label is what keeps an evidence-backed reconciliation from
# reading as the captain's own words. `reconciled` closes a call that went moot
# and carries verified evidence; every other mode carries what the captain said.
resolution_block() {  # <mode> [hold-set-stamp]
  local label='Captain decision:' stamp=${2:-} selected='' lines
  [ "$1" != reconciled ] || label='Reconciliation evidence:'
  if [ -n "$stamp" ]; then
    printf 'Resolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: %s\nHold stamp: %s\n\n%s\n%s\n' \
      "$DECISION_DIGEST" "$1" "$stamp" "$label" "$DECISION_TEXT"
  else
    printf 'Resolution recorded by fm-captain-hold.\nDecision digest: %s\nResolution mode: %s\n\n%s\n%s\n' \
      "$DECISION_DIGEST" "$1" "$label" "$DECISION_TEXT"
  fi
  [ -f "$CONFIG/hold-answer-words" ] || return 0
  [ "$1" != reconciled ] || return 0
  # The leading newline lets one pattern find a marker that opens the text.
  lines=$'\n'$DECISION_TEXT
  case "$lines" in
    *$'\nAnswer as shown to the captain: '*)
      selected=${lines##*$'\nAnswer as shown to the captain: '} ;;
    *$'\nAnswer: '*) selected=${lines##*$'\nAnswer: '} ;;
    $'\n'*$'\n'*) ;;
    *) selected=$DECISION_TEXT ;;
  esac
  selected=${selected%%$'\n'*}
  is_blank "$selected" || printf 'Selected answer: %s\n' "$selected"
}

# Whether a row ever carried a captain hold: tasks-axi keeps the captain hold
# kind through a close, `hold` writes a hold-set stamp that survives an
# out-of-band unhold, and a resolution record names the call it settled.
row_has_captain_provenance() {  # <hold-kind> <decoded-task-body>
  [ "$1" = captain ] && return 0
  body_has_resolution_record "$2" && return 0
  case "$2" in
    'Captain hold set: '*|*$'\n''Captain hold set: '*) return 0 ;;
  esac
  return 1
}

# Print every row this home's configured Done archive holds for <id>, oldest
# first, as `<hold-kind>\t<base64 body>`; print nothing when the backend keeps
# no markdown archive or the archive does not exist yet. Retention appends
# pruned rows verbatim under `## Archived <date>` headings, from whichever
# section was pruned, so the reader normalizes every heading to Done and every
# open bullet (`- [ ] <id> -`, legacy `- **<id>** -`) to a checked one before
# the installed tasks-axi parser and row projection read it: an unanswered row
# archived from Queued or In flight is never skipped, and file order stays the
# archive order. The archive path is the one tasks-axi's own backlog context
# resolves for this backlog file.
archived_rows_for_id() {  # <task-id>
  local id=$1 data root backend file pkg
  data=$(fm_backlog_data_absolute "$DATA") || {
    printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$DATA" >&2
    return 1
  }
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 1
  }
  backend=$(fm_tasks_axi_backend_resolve "$root") || return 1
  [ "$backend" = markdown ] || return 0
  file=$(fm_backlog_file "$data") || {
    printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 1
  }
  pkg=$(tasks_axi_package_root) || pkg=
  if [ -z "$pkg" ] || [ ! -f "$pkg/dist/src/context.js" ]; then
    printf 'fm-captain-hold: the installed tasks-axi package layout is not readable; cannot read the Done archive\n' >&2
    return 1
  fi
  (cd "$root" && FM_ARCHIVE_GRAMMAR="$pkg/dist/src/backends/markdown-grammar.js" \
    FM_ARCHIVE_VIEW="$pkg/dist/src/view.js" FM_ARCHIVE_CONTEXT="$pkg/dist/src/context.js" \
    node --input-type=module - "$file" "$id" <<'NODE'
import { readFileSync } from "node:fs";
const { parseBacklog } = await import(process.env.FM_ARCHIVE_GRAMMAR);
const { toRow } = await import(process.env.FM_ARCHIVE_VIEW);
const { resolveTasksContext } = await import(process.env.FM_ARCHIVE_CONTEXT);
const [file, id] = process.argv.slice(2);
const { store } = resolveTasksContext({ cwd: process.cwd(), file });
let src;
try {
  src = readFileSync(store.archivePath, "utf8");
} catch (error) {
  if (error.code === "ENOENT") process.exit(0);
  throw error;
}
const normalized = src
  .replace(/^##[ \t]+Archived\b.*$/gm, "## Done")
  .replace(/^- \[ \] /gm, "- [x] ")
  .replace(/^- \*\*([^*\s]+)\*\* - /gm, "- [x] $1 - ");
const doc = parseBacklog(normalized);
const tasks = [];
for (const section of doc.sections) {
  for (const entry of section.entries) {
    if (entry.kind === "task") tasks.push(entry.task);
  }
}
const rows = [];
for (const task of tasks) {
  if (task.id !== id) continue;
  const row = toRow(task, { all: tasks, full: true });
  rows.push(String(row.hold_kind ?? "-").replace(/[\t\r\n]/g, " ") + "\t"
    + Buffer.from(row.body ?? "", "utf8").toString("base64"));
}
process.stdout.write(rows.length ? rows.join("\n") + "\n" : "");
NODE
  )
}

# Judge <id> by the newest archived row that carried a captain hold. Returns 0
# when that row settles its latest lifecycle, 3 when it does not, and 1 when no
# archived row of <id> ever carried a captain hold. `answer` leaves its record
# first in the body, while a re-hold puts a fresh hold-set stamp back on top of
# any earlier record, so a body that opens with a stamp is settled only by a
# record linked to that stamp. An unreadable archive stops the command instead
# of reading as absence.
archived_call_answered() {  # <task-id>
  local id=$1 rows hold_kind encoded body verdict=1
  rows=$(archived_rows_for_id "$id") \
    || fail "could not read this home's configured Done archive while verifying $id"
  while IFS=$'\t' read -r hold_kind encoded; do
    [ -n "$hold_kind" ] || continue
    [ "$hold_kind" != '-' ] || hold_kind=''
    body=$(printf '%s' "$encoded" | base64 -d) || fail "could not decode the archived body of $id"
    row_has_captain_provenance "$hold_kind" "$body" || continue
    verdict=3
    body_has_resolution_record "$body" || continue
    if [ -z "$(body_hold_set_timestamp "$body")" ] \
      || decoded_body_has_current_resolution_record "$body"; then
      verdict=0
    fi
  done <<EOF
$rows
EOF
  return "$verdict"
}

# How the last verify_hold_durable call evidenced its call: `live` for the
# backlog row itself, `archived` for the Done archive's record of it.
CAPTAIN_CALL_EVIDENCE=

# Durable state of one captain call: an active captain hold (annotations
# surviving even when a date gate has expired) or a recorded captain answer.
# A live row that never carried a captain hold is a later row reusing the id,
# so the call it names is judged by the Done archive instead (header: "Done
# retention").
verify_hold_durable() {  # <task-id>; sets CAPTAIN_CALL_EVIDENCE
  local id=$1 show state hold_kind body archived_rc=0
  CAPTAIN_CALL_EVIDENCE=live
  task_show "$id" || fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if body_has_resolution_record "$body"; then
    return 0
  fi
  if [ "$state" != "done" ] && [ "$hold_kind" = captain ]; then
    return 0
  fi
  if ! row_has_captain_provenance "$hold_kind" "$(show_field_value "$show" body)"; then
    archived_call_answered "$id" || archived_rc=$?
    case "$archived_rc" in
      0) CAPTAIN_CALL_EVIDENCE=archived; return 0 ;;
      3) fail "captain-held task $id was archived out of this home's configured backlog with no recorded captain answer, and its live row was never held for the captain" ;;
    esac
  fi
  fail "captain-held task $id is neither held for the captain nor closed with a recorded captain answer"
}

# --- migrated legacy-id resolution on the Beads backend ---------------------
#
# A home that moved its backlog from markdown to Beads no longer carries the
# legacy hold ids a scout report attested: the migration rehomed every held
# row under a prefixed fm- id and recorded its markdown identity in the row's
# notes as "migrated from data/backlog.md id <legacy id>", alone or followed by
# " on <date>" (fm-hold-migration wrote the dated form on 2026-09-04). When an
# attested legacy id resolves to no task, the beads backend accepts the row the
# migration produced, found by scanning the configured graph's notes for either
# form of that marker line, and only when no row carries the marker by
# prepending the configured prefix to the legacy id - a name-only guess, so it
# is accepted solely for a row still held for the captain and only when it is
# the single such row. A markdown home keeps its legacy rows verbatim, so its
# exact-id resolution is unchanged.

CAPTAIN_MIGRATION_SCAN_LOADED=0
CAPTAIN_MIGRATION_SCAN_JSON=
NL_SEP=$'\n'

# Section-aware [beads] extraction from a .tasks.toml: only keys inside the
# [beads] section, comments stripped. Prints "<key> <value>" lines.
captain_beads_toml_entries() {  # <toml-file>
  [ -f "$1" ] || return 0
  LC_ALL=C awk '
    function trim(v) { sub(/^[[:space:]]+/, "", v); sub(/[[:space:]]+$/, "", v); return v }
    BEGIN { inbeads = 0 }
    {
      line = $0
      sub(/[[:space:]]*#.*/, "", line)
      line = trim(line)
      if (line ~ /^\[[^]]+\]$/) { inbeads = (line == "[beads]"); next }
      if (!inbeads) next
      if (line ~ /^(prefix|path|binary)[[:space:]]*=/) {
        key = line
        sub(/[[:space:]]*=.*/, "", key)
        sub(/^[^=]*=[[:space:]]*/, "", line)
        gsub(/^"|"$/, "", line); gsub(/^'\''|'\''$/, "", line)
        printf "%s %s\n", key, line
      }
    }
  ' "$1"
}

captain_beads_setting() {  # <entries-output> <setting>
  printf '%s\n' "$1" | sed -n "s/^$2 //p" | head -1
}

# Read the configured beads graph's row listing for a migration-note scan.
# The listing is deliberately re-read per unresolvable key: the cache below
# lives and dies with the command-substitution subshell every live-resolution
# call site runs in, so it cannot persist across keys - bounded by a scout
# report's handful of attested ids. Returns 0 when the listing loads, and 2
# with the reason on stderr when the graph cannot be read.
captain_migration_scan_load() {  # <resolved-data-dir>
  local data=$1 root entries bd_bin bd_path backend
  [ "$CAPTAIN_MIGRATION_SCAN_LOADED" = 1 ] && return 0
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the configured data directory cannot be resolved for a migration scan: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  if [ "$backend" != beads ]; then
    CAPTAIN_MIGRATION_SCAN_LOADED=1
    return 0
  fi
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  bd_bin=$(captain_beads_setting "$entries" binary)
  bd_path=$(captain_beads_setting "$entries" path)
  bd_bin=${bd_bin:-bd}
  if [ -z "$bd_path" ]; then
    printf 'fm-captain-hold: the beads backend carries no graph path in %s, so a migrated hold cannot be found\n' "$root/.tasks.toml" >&2
    return 2
  fi
  # A relative [beads] path resolves against the backlog root, the same rule
  # every other .tasks.toml path consumer uses, never against the process CWD.
  case "$bd_path" in
    /*) ;;
    *) bd_path="$root/$bd_path" ;;
  esac
  command -v "$bd_bin" >/dev/null 2>&1 || {
    printf 'fm-captain-hold: the beads binary %s is not on PATH, so a migrated hold cannot be found\n' "$bd_bin" >&2
    return 2
  }
  command -v jq >/dev/null 2>&1 || {
    printf 'fm-captain-hold: jq is required to scan the beads graph for a migrated hold\n' >&2
    return 2
  }
  local bd_err
  bd_err=$(mktemp "${TMPDIR:-/tmp}/fm-captain-hold-bd.XXXXXX") || {
    printf 'fm-captain-hold: cannot stage the beads graph read diagnostics\n' >&2
    return 2
  }
  if ! CAPTAIN_MIGRATION_SCAN_JSON=$(BEADS_DIR="$bd_path" "$bd_bin" list --all --json 2>"$bd_err"); then
    printf 'fm-captain-hold: reading the beads graph at %s failed (%s), so a migrated hold cannot be found\n' \
      "$bd_path" "$(sanitize_field "$(head -c 200 "$bd_err" | tr '\n' ' ')")" >&2
    rm -f "$bd_err"
    return 2
  fi
  rm -f "$bd_err"
  CAPTAIN_MIGRATION_SCAN_LOADED=1
  return 0
}

# Resolve one attested legacy id to the migrated row that carries it on the
# beads backend. Prints "<row id> <how>" and returns 0 when exactly one
# migration matches, returns 1 when none does, and returns 2 with the reason on
# stderr when the scan itself cannot run or is ambiguous. The marker note is the
# authoritative evidence and is scanned first; the bare configured prefix is a
# guess, so it only runs when no marker line matches any identity and it accepts
# a row solely when that row is itself still held for the captain.
resolve_migrated_entry() {  # <origin-or-empty> <entry>
  local origin=$1 entry=$2 data root entries prefix derived show backend
  local candidate candidate_matches prefixed matches count prefixed_matches prefixed_count
  data=$(fm_backlog_data_absolute "$DATA") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  root=$(fm_backlog_root "$data") || {
    printf 'fm-captain-hold: the migrated hold of %s cannot be resolved: %s\n' \
      "$entry" "${FM_BACKLOG_TRANSITION_ERROR:-the configured data directory $DATA cannot be resolved}" >&2
    return 2
  }
  backend=$(fm_tasks_axi_backend "$root") || return 2
  [ "$backend" = beads ] || return 1
  # Every identity this entry could have been migrated under: the raw entry,
  # and - for a pre-collapse channel key - the derived legacy identity its
  # origin would have minted, because fm-hold-migration recorded the DERIVED
  # id in each migrated row's marker note.
  CAPTAIN_MIGRATION_IDENTITIES=$entry
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    derived=$(legacy_hold_id "$origin" "$entry")
    if [ "$derived" != "$entry" ]; then
      CAPTAIN_MIGRATION_IDENTITIES="$CAPTAIN_MIGRATION_IDENTITIES $derived"
    fi
  fi
  captain_migration_scan_load "$data" || return 2
  matches=
  if [ -n "$CAPTAIN_MIGRATION_SCAN_JSON" ]; then
    for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
      candidate_matches=$(printf '%s\n' "$CAPTAIN_MIGRATION_SCAN_JSON" | jq -r \
        --arg exact "migrated from data/backlog.md id $candidate" \
        --arg dated "migrated from data/backlog.md id $candidate on " \
        '.[] | select(((.notes // "") | split("\n")) | any(. == $exact or startswith($dated))) | .id' 2>/dev/null) || {
        printf 'fm-captain-hold: the beads graph scan for the migrated hold of %s could not be parsed\n' "$candidate" >&2
        return 2
      }
      matches="${matches}${matches:+$NL_SEP}${candidate_matches}"
    done
    count=$(printf '%s\n' "$matches" | sed '/^$/d' | wc -l | tr -d ' ')
    case "$count" in
      0) : ;;
      1) printf '%s migrated-note' "$(printf '%s\n' "$matches" | sed '/^$/d' | sed -n 1p)"; return 0 ;;
      *)
        printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s rows carry its marker line (identities tried: %s)\n' \
          "$entry" "$count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
        return 2
        ;;
    esac
  fi
  # No marker line anywhere: a mechanical migration keeps the legacy id under
  # the configured prefix, but that name alone is evidence of nothing, so only
  # a row still held for the captain - and only one of them - is accepted.
  entries=$(captain_beads_toml_entries "$root/.tasks.toml")
  prefix=$(captain_beads_setting "$entries" prefix)
  [ -n "$prefix" ] || return 1
  prefixed_matches=
  for candidate in $CAPTAIN_MIGRATION_IDENTITIES; do
    case "$prefix" in
      *-) prefixed="$prefix$candidate" ;;
      *) prefixed="$prefix-$candidate" ;;
    esac
    # Same shell rule as task_show_or_fail: the row is read out of
    # TASK_SHOW_OUTPUT, so the read cannot sit inside a command substitution.
    task_show "$prefixed" 2>/dev/null || {
      [ "$?" -ne 124 ] || return 124
      continue
    }
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
    prefixed_matches="${prefixed_matches}${prefixed_matches:+$NL_SEP}$prefixed"
  done
  prefixed_count=$(printf '%s\n' "$prefixed_matches" | sed '/^$/d' | wc -l | tr -d ' ')
  case "$prefixed_count" in
    0) return 1 ;;
    1) printf '%s migrated-prefix' "$prefixed_matches"; return 0 ;;
  esac
  printf 'fm-captain-hold: the migrated hold of %s is ambiguous: %s captain-held rows carry the configured prefix (identities tried: %s)\n' \
    "$entry" "$prefixed_count" "$(printf '%s' "$CAPTAIN_MIGRATION_IDENTITIES" | tr ' ' ',')" >&2
  return 2
}

# Resolve one inventory entry or channel key to the live task that carries it:
# the exact task id when it exists, else the legacy derived identity, else - on
# the beads backend - the migrated row the markdown-to-beads hold migration
# wrote. Prints "<resolved id> <how>", where <how> is exact, legacy,
# migrated-note or migrated-prefix, so a caller can record which evidence
# carried the attestation. Returns 1 without a message when no live row carries
# the entry, so the completion gate can consult the Done archive first.
resolve_live_entry() {  # <origin-or-empty> <entry>; prints "<id> <how>"
  local origin=$1 entry=$2 legacy migrated rc
  if task_show "$entry"; then
    printf '%s exact' "$entry"
    return 0
  fi
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    legacy=$(legacy_hold_id "$origin" "$entry")
    if task_show "$legacy"; then
      printf '%s legacy' "$legacy"
      return 0
    fi
  fi
  rc=0
  migrated=$(resolve_migrated_entry "$origin" "$entry") || rc=$?
  case "$rc" in
    0) printf '%s' "$migrated"; return 0 ;;
    2) return 2 ;;
    124) return 124 ;;
  esac
  return 1
}

fail_unresolved_entry() {  # <origin-or-empty> <entry>
  local origin=$1 entry=$2
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA); the nearest legacy identity $(legacy_hold_id "$origin" "$entry") also resolves to nothing"
  fi
  fail "no captain-held task $entry and no migrated hold for it in this home's configured backlog (data directory $DATA)"
}

resolve_entry() {  # <origin-or-empty> <entry>; prints "<id> <how>" or fails
  local rc=0
  resolve_live_entry "$1" "$2" || rc=$?
  case "$rc" in
    0) return 0 ;;
    1) fail_unresolved_entry "$1" "$2" ;;
  esac
  return "$rc"
}

# The hold-set stamp and review-by line sit on the body's first two lines, so
# both readers split those lines in the shell instead of piping every body
# through sed: the due report runs them per held call, and a fork per call is
# what used to make a fleet-sized due read miss its bound.
body_hold_set_timestamp() {  # <decoded-task-body>
  local line stamp
  line=${1%%$'\n'*}
  case "$line" in
    'Captain hold set: '*) stamp=${line#'Captain hold set: '} ;;
    *) return 0 ;;
  esac
  case "$stamp" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) printf '%s\n' "$stamp" ;;
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) printf '%s\n' "$stamp" ;;
  esac
}

body_hold_review_by() {  # <decoded-task-body>
  local rest line date
  rest=${1#*$'\n'}
  [ "$rest" != "$1" ] || return 0
  line=${rest%%$'\n'*}
  case "$line" in
    'Captain hold review by: '*) date=${line#'Captain hold review by: '} ;;
    *) return 0 ;;
  esac
  case "$date" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) printf '%s\n' "$date" ;;
  esac
}

# The header owns interval configuration; only the resulting date is persisted.
hold_review_days() {  # prints the interval
  local raw=${FM_CAPTAIN_HOLD_REVIEW_DAYS:-14}
  case "$raw" in
    ''|*[!0-9]*|0*) printf '14\n' ;;
    *) printf '%s\n' "$raw" ;;
  esac
}
# The body with the leading hold lines removed (stamp plus review-by line).
body_without_hold_lines() {  # <decoded-task-body>
  local body=$1 stamp review
  stamp=$(body_hold_set_timestamp "$body")
  [ -n "$stamp" ] || { printf '%s' "$body"; return 0; }
  review=$(body_hold_review_by "$body")
  body=${body#"Captain hold set: $stamp"}
  case "$body" in
    $'\n\n'*) body=${body#$'\n\n'} ;;
    $'\n'*) body=${body#$'\n'} ;;
  esac
  if [ -n "$review" ]; then
    body=${body#"Captain hold review by: $review"}
    case "$body" in
      $'\n\n'*) body=${body#$'\n\n'} ;;
      $'\n'*) body=${body#$'\n'} ;;
    esac
  fi
  printf '%s' "$body"
}

# Review-by date (YYYY-MM-DD) for a hold-set stamp (YYYY-MM-DD or full UTC).
# Prints nothing when the stamp is absent or the arithmetic fails.
hold_review_by_for_stamp() {  # <hold-set-stamp> [days]
  local stamp=${1:-} days=${2:-} day review
  [ -n "$stamp" ] || return 0
  [ -n "$days" ] || days=$(hold_review_days)
  day=${stamp%%T*}
  case "$day" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
    *) return 0 ;;
  esac
  review=$(date -u -d "$day + $days days" +%F 2>/dev/null \
    || date -u -j -v+"$days"d -f '%Y-%m-%d' "$day" +%F 2>/dev/null) || return 0
  case "$review" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) printf '%s\n' "$review" ;;
  esac
}

# Write the hold-set stamp plus the review-by second line. Existing holds
# keep every body line (no backfill); only a re-held lifecycle is rewritten.
write_hold_set_stamp() {  # <task-id> <shown-body> <timestamp> <preserve-existing-0-or-1>
  local id=$1 body=$2 hold_set=$3 preserve=$4 existing new_body tmp
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  existing=$(body_hold_set_timestamp "$body")
  if [ "$preserve" = 1 ] && [ -n "$existing" ]; then
    return 0
  fi
  if [ -n "$existing" ]; then
    body=$(body_without_hold_lines "$body")
  fi
  new_body=$(printf 'Captain hold set: %s\nCaptain hold review by: %s' \
    "$hold_set" "$(hold_review_by_for_stamp "$hold_set")")
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-stamp.XXXXXX") \
    || fail "cannot stage the hold-set stamp"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the hold-set stamp for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the hold-set stamp on $id"
  fi
  rm -f -- "$tmp"
}

# Resolve one entry and verify the row it names is durably captain-held. A
# resolution failure that is not the read bound keeps resolve_live_entry's own
# status - its stderr already named the entry; 124 means the backend never
# answered, which is not the same as an unknown entry and must not be spent
# as absence. An entry no live row carries is judged by the Done archive
# (header: "Done retention"), exact id first, then the legacy identity. On
# success prints "<id> <how>", with <how> `archived` when the archive carried
# the answer, so the caller can keep the attestation evidence.
verify_entry_durable() {  # <origin-or-empty> <entry>; prints "<id> <how>"
  local origin=$1 entry=$2 resolved resolve_status=0 candidate candidates archived_rc
  resolved=$(resolve_live_entry "$origin" "$entry") || resolve_status=$?
  case "$resolve_status" in
    0)
      verify_hold_durable "${resolved%% *}"
      [ "$CAPTAIN_CALL_EVIDENCE" != archived ] || resolved="${resolved%% *} archived"
      printf '%s\n' "$resolved"
      return 0
      ;;
    1) : ;;
    124) fail "the backlog backend exceeded its read bound resolving $entry" ;;
    *) exit "$resolve_status" ;;
  esac
  candidates=$entry
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    candidates="$candidates $(legacy_hold_id "$origin" "$entry")"
  fi
  for candidate in $candidates; do
    archived_rc=0
    archived_call_answered "$candidate" || archived_rc=$?
    case "$archived_rc" in
      0) printf '%s archived\n' "$candidate"; return 0 ;;
      3) fail "captain-held task $candidate was archived out of this home's configured backlog with no recorded captain answer" ;;
    esac
  done
  fail_unresolved_entry "$origin" "$entry"
}

command_hold() {
  local id=${1:-} title='' reason='' repo='' origin='' until='' endpoint='' show state existing_title body='' hold_kind hold_set occurrence
  local existing_hold_kind='' existing_held='' preserve_hold_set=0
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --title) shift; title=${1:-} ;;
      --reason) shift; reason=${1:-} ;;
      --repo) shift; repo=${1:-} ;;
      --origin) shift; origin=${1:-} ;;
      --until) shift; until=${1:-} ;;
      --endpoint) shift; endpoint=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  validate_one_line reason "$reason"
  [ -z "$endpoint" ] || validate_slug endpoint-id "$endpoint"
  case "$reason" in *'('*|*')'*) fail "reason must not contain parentheses (tasks-axi hold contract)" ;; esac
  if [ -n "$origin" ]; then
    validate_slug origin-id "$origin"
  fi
  if [ -n "$until" ]; then
    case "$until" in
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
      *) fail "--until must be a YYYY-MM-DD date: $until" ;;
    esac
  fi
  hold_set=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  case "$hold_set" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) : ;;
    *) fail "FM_CAPTAIN_HOLD_NOW must be a UTC YYYY-MM-DDTHH:MM:SSZ timestamp" ;;
  esac
  acquire_task_control_lock "$id"
  require_tasks_axi
  if task_show "$id"; then
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    [ "$state" != "done" ] \
      || fail "task $id is already closed; a new captain call needs its own task"
    existing_hold_kind=$(show_field_value "$show" hold_kind)
    existing_held=$(show_field_value "$show" held)
    if [ "$existing_hold_kind" = captain ] && [ "$existing_held" = yes ]; then
      preserve_hold_set=1
    fi
    if [ -n "$title" ]; then
      existing_title=$(show_field_value "$show" title)
      [ "$existing_title" = "$title" ] || fail "existing task $id has a different title"
    fi
  else
    [ -n "$title" ] || fail "--title is required to create task $id"
    validate_one_line title "$title"
    if [ -z "$repo" ] && [ -n "$origin" ] && [ -f "$STATE/$origin.meta" ]; then
      repo=$(meta_value "$STATE/$origin.meta" project)
      repo=${repo%/}
      repo=${repo##*/}
    fi
    [ -n "$repo" ] || repo=firstmate
    validate_one_line repo "$repo"
    [ -z "$origin" ] || body=$(printf 'Origin: %s' "$origin")
    # tasks-axi add never passes --due. Beads due.required would refuse this
    # create, and captain holds have no due semantics, so waive it for this
    # call only. --kind captain stays metadata; Beads native type is task.
    if [ -n "$body" ]; then
      BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" --body "$body" >/dev/null \
        || fail "could not create task $id"
    else
      BD_DUE_REQUIRED=false tasks_axi add "$id" "$title" --kind captain --repo "$repo" >/dev/null \
        || fail "could not create task $id"
    fi
  fi
  # Publish the timestamp before the captain-hold annotation. A concurrent
  # snapshot may see the harmless stamp by itself, but can never see a newly
  # held task without the timestamp that defines this hold lifecycle's age.
  task_show_or_fail "$id" "task $id disappeared before recording its hold-set stamp"
  write_hold_set_stamp "$id" "$(show_field "$show" body)" "$hold_set" "$preserve_hold_set"
  task_show_or_fail "$id" "task $id disappeared while recording its hold-set stamp"
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id did not retain its hold-set stamp"
  if [ -n "$until" ]; then
    tasks_axi hold "$id" --reason "$reason" --kind captain --until "$until" >/dev/null \
      || fail "could not hold task $id for the captain"
  else
    tasks_axi hold "$id" --reason "$reason" --kind captain >/dev/null \
      || fail "could not hold task $id for the captain"
  fi
  task_show "$id" || fail "task $id disappeared while holding it"
  show=$TASK_SHOW_OUTPUT
  hold_kind=$(show_field_value "$show" hold_kind)
  [ "$hold_kind" = captain ] || fail "task $id did not retain its captain hold"
  if [ -n "$endpoint" ]; then
    record_endpoint_link "$id" "$endpoint" \
      || fail "task $id is held for the captain but its endpoint link to $endpoint could not be recorded"
  fi
  occurrence=$(( $(resolution_record_count "$(show_field "$show" body)") + 1 ))
  [ -n "$(body_hold_set_timestamp "$(show_field_value "$show" body)")" ] \
    || fail "task $id lost its hold-set stamp while being held"
  publish_parent_hold "$id" "$occurrence" needs-decision "$reason"
  printf '%s\n' "$id"
}

# Record a resolution block beneath any leading active hold-set stamp,
# preserving the previous body below it and archiving the pristine original.
# Successful closure removes the stamp to restore resolution-first ordering.
write_resolution_record() {  # <task-id> <mode> <shown-body>
  local id=$1 mode=$2 body=$3 new_body tmp hold_set review
  body=$(decode_shown_value "$body") \
    || fail "could not decode the existing body for $id"
  hold_set=$(body_hold_set_timestamp "$body")
  new_body=$(resolution_block "$mode" "$hold_set")
  if [ -n "$hold_set" ]; then
    review=$(body_hold_review_by "$body")
    [ -n "$review" ] || review=$(hold_review_by_for_stamp "$hold_set")
    body=$(body_without_hold_lines "$body")
    new_body=$(printf 'Captain hold set: %s\nCaptain hold review by: %s\n\n%s' \
      "$hold_set" "$review" "$new_body")
  fi
  if [ -n "$body" ]; then
    new_body=$(printf '%s\n\n%s' "$new_body" "$body")
  fi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-body.XXXXXX") \
    || fail "cannot stage the resolution record"
  if ! printf '%s\n' "$new_body" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the resolution record for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the captain decision on $id"
  fi
  rm -f -- "$tmp"
}

report_retained_artifact_failure() {  # <task-id> <marker-path>
  printf 'fm-captain-hold: cannot apply the artifact recorded for %s in %s: %s\n' \
    "$1" "$2" "${FM_BACKLOG_TRANSITION_ERROR:-no reason reported}" >&2
}

apply_pending_retained_artifact() {  # <task-id>
  local id=$1 marker
  local -a args=()
  marker=$(fm_backlog_close_marker_path "$STATE" "$id") || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  fm_backlog_close_marker_validate "$marker" "$DATA" "$id" "$STATE" \
    || { report_retained_artifact_failure "$id" "$marker"; return 1; }
  [ "$FM_BACKLOG_CLOSE_VALIDATED_MODE" = retain ] || return 0
  args=("${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]+"${FM_BACKLOG_CLOSE_VALIDATED_ARGS[@]}"}")
  case "${args[0]-}" in
    --pr|--report)
      fm_backlog_row_artifact_supported "$id" "${args[@]}" || return 0
      fm_backlog_mutate "$DATA" update "$id" "${args[@]}" \
        || { report_retained_artifact_failure "$id" "$marker"; return 1; }
      ;;
  esac
}

# A captain hold is released only in an attended session. While the away
# record (state/.afk) exists, --release refuses before any write so an
# unattended supervisor cannot lift the hold with its own words and then steer
# the held work; the captain releases it in an attended session.
RELEASE_AWAY_REASON='the away record exists; a captain hold is released only by the captain in an attended session; retry --release after the return clears the away record'
release_attended() {
  [ ! -e "$STATE/.afk" ]
}

close_answered() {  # <task-id> <release-0-or-1>; --close-live closes like 0
  if [ "$2" = 1 ]; then
    tasks_axi unhold "$1" >/dev/null
  else
    apply_pending_retained_artifact "$1" || return 1
    tasks_axi "done" "$1" >/dev/null
  fi
  # The decision is settled, so its endpoint links must stop bounding alerts.
  # Best-effort: the answer is already durable and a leftover link still reads
  # as closed through endpoint-open.
  release_endpoint_links "$1"
}

remove_interrupted_answer_stamp() {  # <task-id>
  local id=$1 show body existing tmp
  task_show_or_fail "$id" "task $id disappeared after closing"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the closed body for $id"
  existing=$(body_hold_set_timestamp "$body")
  [ -n "$existing" ] || return 0
  body=$(body_without_hold_lines "$body")
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-normalize.XXXXXX") \
    || fail "cannot stage the closed body for $id"
  if ! printf '%s\n' "$body" > "$tmp" \
    || ! tasks_axi update "$id" --body-file "$tmp" >/dev/null; then
    rm -f -- "$tmp"
    fail "could not restore the resolution record ordering for $id"
  fi
  rm -f -- "$tmp"
}

command_answer() {
  local id=${1:-} decision_file='' release=0 close_live=0 show state hold_kind body outcome recorded_mode occurrence
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --decision-file) shift; decision_file=${1:-} ;;
      --release) release=1 ;;
      --close-live) close_live=1 ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  [ "$release" = 0 ] || [ "$close_live" = 0 ] || { usage >&2; exit 2; }
  validate_slug task-id "$id"
  if [ "$release" = 1 ] && ! release_attended; then
    fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  load_decision "$decision_file"
  acquire_task_control_lock "$id"
  # The captain can enter away mode while this release waits on the task lock,
  # so recheck the posture under the lock before any write.
  if [ "$release" = 1 ] && ! release_attended; then
    fail "task $id stays held: $RELEASE_AWAY_REASON"
  fi
  require_tasks_axi
  task_show "$id" || fail "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  show=$TASK_SHOW_OUTPUT
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  if [ "$release" = 0 ] && [ "$close_live" = 0 ] && [ "$state" != "done" ] && [ -f "$STATE/$id.meta" ] && [ ! -L "$STATE/$id.meta" ]; then
    fail "task $id has a live worker (state/$id.meta exists); a close-mode answer would complete it under its worker. Pass --release to lift the hold so the work resumes, or --close-live to close it deliberately"
  fi
  if [ "$release" = 1 ]; then outcome=released; else outcome=answered; fi
  # The occurrence the parent line names: the record about to be written is
  # one past those already in the body, and a retry names the newest one.
  occurrence=$(( $(resolution_record_count "$body") + 1 ))

  if [ "$state" = "done" ]; then
    if body_has_resolution_record "$body"; then
      # An exact compatible retry is an idempotent no-op; drift is rejected.
      [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
        || fail "captain-held task $id records a different captain decision"
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      closed_answer_replay_mode_compatible "$recorded_mode" "$body" \
        || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay"
      [ "$release" = 0 ] \
        || fail "task $id records this answer with mode ${recorded_mode:-unknown}; --release cannot reopen a closed task"
      remove_interrupted_answer_stamp "$id"
      if [ "$recorded_mode" = repaired ]; then
        publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "answered (repaired)"
      else
        publish_parent_resolution_then_retire "$id" $((occurrence - 1)) answered
      fi
      printf 'answered: %s\n' "$id"
      return 0
    fi
    [ "$release" = 0 ] || fail "task $id is already closed; --release cannot reopen it"
    # Closed outside this script: record the captain's answer retroactively.
    # tasks-axi keeps hold_kind through a close, so it is the surviving proof
    # this really was the captain's item rather than ordinary finished work.
    [ "$hold_kind" = captain ] \
      || fail "task $id was never held for the captain; nothing to record an answer on"
    write_resolution_record "$id" repaired "$body"
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared while recording the answer"
    show=$TASK_SHOW_OUTPUT
    [ "$(show_field "$show" state)" = "done" ] || fail "recording the answer reopened closed task $id"
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)"
    printf 'repaired: %s\n' "$id"
    return 0
  fi

  if [ "$hold_kind" = captain ]; then
    # Actively the captain's item (a date-expired hold keeps its annotations
    # and stays answerable). A matching record means an interrupted close to
    # finish; a different digest is a NEW answer on a re-held task and gets
    # its own record on top. Either way the close mode is the caller's flag,
    # checked against an interrupted close's recorded mode so a retry cannot
    # silently flip a release into a close.
    if body_has_current_resolution_record "$body" \
      && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; then
      recorded_mode=$(recorded_resolution_mode "$body" || true)
      case "$recorded_mode" in
        released) [ "$release" = 1 ] || fail "task $id records this answer as a release; retry with --release" ;;
        answered|routed) { [ "$release" = 0 ] || [ "$close_live" = 1 ]; } || fail "task $id records this answer as a close; retry without --release" ;;
        *) fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a captain-answer replay" ;;
      esac
      if ! close_answered "$id" "$release"; then
        fail "could not close answered captain-held task $id"
      fi
      remove_interrupted_answer_stamp "$id"
      publish_parent_resolution_then_retire "$id" $((occurrence - 1)) "$outcome"
      printf '%s: %s\n' "$outcome" "$id"
      return 0
    fi
    write_resolution_record "$id" "$outcome" "$body"
    if ! close_answered "$id" "$release"; then
      fail "could not close answered captain-held task $id"
    fi
    remove_interrupted_answer_stamp "$id"
    task_show "$id" || fail "task $id disappeared after closing"
    show=$TASK_SHOW_OUTPUT
    body_has_resolution_record "$(show_field "$show" body)" \
      || fail "captain-held task $id did not retain its durable resolution record"
    publish_parent_resolution_then_retire "$id" "$occurrence" "$outcome"
    printf '%s: %s\n' "$outcome" "$id"
    return 0
  fi

  # Not held and not closed: only an already-recorded release replays cleanly.
  if body_has_resolution_record "$body"; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different captain decision with mode ${recorded_mode:-unknown}"
    [ "$recorded_mode" = released ] && [ "$release" = 1 ] \
      || fail "task $id records this answer with mode ${recorded_mode:-unknown}; replay requires matching --release"
    remove_interrupted_answer_stamp "$id"
    publish_parent_resolution_then_retire "$id" $((occurrence - 1)) released
    printf 'released: %s\n' "$id"
    return 0
  fi
  fail "task $id is not held for the captain; hold it first or name the right task"
}

# --- the one keyed-answer intake, and the source bindings that feed it --------

BINDING_DIR="$STATE/decision-bindings"
BINDING_SCHEMA=fm-decision-binding.v1

validate_source_id() {  # <source-id>
  validate_slug source-id "$1"
  [ "${#1}" -le 64 ] || fail "source-id must be at most 64 characters: $1"
}

binding_path() { printf '%s/%s.origin\n' "$BINDING_DIR" "$1"; }

# The stored binding value, or empty when the source is unbound. An unreadable
# or wrong-schema record is a hard error rather than a silent "unbound":
# feeding nothing is the safe direction only when it is a deliberate choice,
# never when it is a corrupted record.
read_binding() {  # <source-id>
  local path origin schema
  path=$(binding_path "$1")
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || fail "decision binding is unsafe: $path"
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$BINDING_SCHEMA" ] || fail "decision binding has an incompatible schema: $path"
  origin=$(sed -n 's/^origin=//p' "$path" | head -1)
  if [ "$origin" != "$BINDING_ANY" ]; then
    case "$origin" in
      ''|*[!A-Za-z0-9._-]*) fail "decision binding has an invalid origin id: $path" ;;
    esac
  fi
  printf '%s\n' "$origin"
}

command_bind() {
  local source=${1:-} origin=${2:-} dest tmp
  [ "$#" -ge 1 ] && [ "$#" -le 2 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  if [ -z "$origin" ] || [ "$origin" = --any-origin ]; then
    origin=$BINDING_ANY
  else
    validate_slug legacy-origin "$origin"
  fi
  (umask 077; mkdir -p "$BINDING_DIR") || fail "cannot create $BINDING_DIR"
  [ -d "$BINDING_DIR" ] && [ ! -L "$BINDING_DIR" ] || fail "decision binding dir is unsafe: $BINDING_DIR"
  dest=$(binding_path "$source")
  tmp=$(umask 077; mktemp "$BINDING_DIR/.origin.XXXXXX") || fail "cannot stage the decision binding"
  if ! { printf 'schema=%s\norigin=%s\n' "$BINDING_SCHEMA" "$origin" > "$tmp" \
    && chmod 0600 "$tmp" && mv -f -- "$tmp" "$dest"; }; then
    rm -f -- "$tmp"
    fail "cannot record the decision binding for $source"
  fi
  printf 'bound: %s -> %s\n' "$source" "$origin"
}

command_unbind() {
  local source=${1:-}
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  rm -f -- "$(binding_path "$source")"
  printf 'unbound: %s\n' "$source"
}

command_binding() {
  local source=${1:-} origin
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  validate_source_id "$source"
  origin=$(read_binding "$source") || exit 1
  [ -n "$origin" ] || return 1
  printf '%s\n' "$origin"
}

# The durable captain decision one keyed answer records. Pure function of its
# inputs, so the same answer delivered twice is idempotent rather than a
# conflicting decision.
keyed_decision_text() {  # <source> <task-id> <answer> <label>
  printf 'Captain answered this call through %s.\n' "$1"
  printf 'Task: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

legacy_keyed_decision_text() {  # <source> <key> <answer> <label>
  printf 'Captain answered this decision through %s.\n' "$1"
  printf 'Decision key: %s\n' "$2"
  printf 'Answer: %s\n' "$3"
  [ -z "$4" ] || printf 'Answer as shown to the captain: %s\n' "$4"
}

sanitize_field() {  # <text>
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-512
}

# Deliver one closed keyed answer to the task that owns the call, through
# bin/fm-send.sh's ordinary durable-inbox-plus-doorbell path. The owner is the
# recorded `Origin:` task when the call was minted for another task's review,
# else the legacy `<origin>-decision-<key>` prefix, else the held task itself;
# the first candidate with state/<id>.meta wins because fm-send resolves a
# task selector only through recorded metadata. A close with no live owner is
# reported `steer-skipped:` and counts as delivered-by-record alone; a steer
# that fails after the durable close returns nonzero so the caller retries
# the same keyed line rather than reporting a half-delivered answer complete.
# fm-send owns bounded delivery and its non-resend exit semantics, so it runs
# unwrapped with its native status; its durable-but-unproven verdicts (4-7)
# report `steer-deferred:` because the record exists and the watcher's re-ring
# ladder, not this intake, owns redelivery.
# A successful or deferred steer records a private marker under
# state/captain-hold-steers/ keyed by the answer's decision digest, so an
# idempotent replay of the same keyed line does not duplicate the inbox
# record, while a replay after a skipped or failed steer still delivers.
steer_answered_task() {  # <resolved-id> <origin-or-empty> <shown-body> <answer> <label> <decision-digest>
  local id=$1 origin=$2 body=$3 answer=$4 label=$5 digest=$6
  local decoded origin_field prefix candidate target='' msg rc marker mtmp token
  local STEER_ERR
  STEER_ERR=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-steer.XXXXXX") \
    || { printf 'steer-failed: %s (cannot stage steer diagnostics)\n' "$id" >&2; return 1; }
  decoded=$(decode_shown_value "$body" 2>/dev/null || printf '%s' "$body")
  origin_field=$(printf '%s\n' "$decoded" \
    | sed -n 's/^Origin: \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' | head -1)
  prefix=''
  case "$id" in *-decision-*) prefix=${id%-decision-*} ;; esac
  for candidate in "$origin_field" "$prefix" "$id"; do
    [ -n "$candidate" ] || continue
    [ "$candidate" != "$target" ] || continue
    if [ -f "$STATE/$candidate.meta" ] && [ ! -L "$STATE/$candidate.meta" ]; then
      target=$candidate
      break
    fi
  done
  if [ -z "$target" ]; then
    printf 'steer-skipped: %s (no live owning task in this home)\n' "$id" >&2
    rm -f -- "$STEER_ERR"
    return 0
  fi
  # The delivery token rides inside the inbox message itself, so the durable
  # record is its own dedupe proof: a replay greps the target's inbox -
  # handled records included - for the token before sending again, and the
  # marker under state/captain-hold-steers/ is only the fast path. A marker
  # write failure therefore cannot make a replay duplicate the delivery.
  token="steer-$digest"
  marker="$STATE/captain-hold-steers/$id.steer"
  if { [ -f "$marker" ] && [ ! -L "$marker" ] \
      && [ "$(sed -n 's/^digest=//p' "$marker" | head -1)" = "$digest" ] \
      && [ "$(sed -n 's/^target=//p' "$marker" | head -1)" = "$target" ]; } \
    || { [ -d "$STATE/$target.inbox" ] \
      && grep -rqF "$token" "$STATE/$target.inbox" 2>/dev/null; }; then
    printf 'steered: %s -> %s (already delivered)\n' "$id" "$target" >&2
    rm -f -- "$STEER_ERR"
    return 0
  fi
  msg="Captain answered $id"
  [ -z "$label" ] || msg="$msg ($label)"
  msg="$msg: $answer [$token]"
  local -a steer_env=("FM_HOME=$FM_HOME" "FM_STATE_OVERRIDE=$STATE" "FM_DATA_OVERRIDE=$DATA")
  [ -z "${FM_CONFIG_OVERRIDE:-}" ] || steer_env+=("FM_CONFIG_OVERRIDE=$FM_CONFIG_OVERRIDE")
  rc=0
  env "${steer_env[@]}" "$SCRIPT_DIR/fm-send.sh" "$target" "$msg" \
    </dev/null >/dev/null 2>"$STEER_ERR" || rc=$?
  case "$rc" in
    0)
      printf 'steered: %s -> %s\n' "$id" "$target" >&2
      ;;
    4|5|6|7)
      # fm-send's durable-but-unproven verdicts: the inbox record exists and
      # its contract forbids resending, so the steer is deferred to the
      # watcher's re-ring ladder rather than retried through this intake.
      # Its stderr verdict stays visible for whoever reads this channel's
      # output.
      [ ! -s "$STEER_ERR" ] || cat "$STEER_ERR" >&2
      printf 'steer-deferred: %s -> %s (durable record; fm-send verdict rc=%s)\n' \
        "$id" "$target" "$rc" >&2
      ;;
    *)
      [ ! -s "$STEER_ERR" ] || cat "$STEER_ERR" >&2
      printf 'steer-failed: %s (fm-send to %s exited %s; the answer is durable, retry the keyed line)\n' \
        "$id" "$target" "$rc" >&2
      rm -f -- "$STEER_ERR"
      return 1
      ;;
  esac
  rm -f -- "$STEER_ERR"
  # The delivery is durable; record the fast-path marker. A marker write
  # failure is reported but stays a successful steer: the inbox token grep
  # still dedupes any replay, so no path can double-deliver.
  if (umask 077; mkdir -p "${marker%/*}") && [ -d "${marker%/*}" ] && [ ! -L "${marker%/*}" ]; then
    mtmp=$(umask 077; mktemp "${marker%/*}/.steer.XXXXXX") || mtmp=''
    if [ -n "$mtmp" ]; then
      if {
        printf 'schema=fm-captain-hold-steer.v1\n'
        printf 'task=%s\n' "$id"
        printf 'digest=%s\n' "$digest"
        printf 'target=%s\n' "$target"
        printf 'steered=%s\n' "${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
      } > "$mtmp" && chmod 0600 "$mtmp" && mv -f -- "$mtmp" "$marker"; then
        :
      else
        rm -f -- "$mtmp"
        mtmp=''
      fi
    fi
    [ -n "$mtmp" ] || printf 'steered: %s -> %s (fast-path marker not recorded; inbox token still dedupes replays)\n' \
      "$id" "$target" >&2
  else
    printf 'steered: %s -> %s (fast-path marker not recorded; inbox token still dedupes replays)\n' \
      "$id" "$target" >&2
  fi
}


sanitize_reconcile_provenance() {
  printf '%s' "$1" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177' | cut -c1-1024
}

# --- the captain's two standing answers to a decision ------------------------
#
# Besides the words of an answer, the captain has two standing ways out of any
# call: keep it and leave it off the live surface until a revisit date, or close
# it without doing the work. Both arrive through this one keyed intake - a
# button label from bin/fm-ext-ask.sh, or the same words typed in chat - so no
# channel re-derives the mechanics. A deferral re-records the ordinary
# tasks-axi --until gate, so the existing dated wake and board placement own
# resurfacing. An abandonment is an ordinary evidence-free captain close that
# records the captain's words as the resolution. Neither ever discards work:
# a deferral clears the window through bin/fm-teardown.sh --close-window-idle,
# which stops only an idle worker and keeps the worktree, branch, and files; an
# abandonment uses --close-window, which keeps the full landed-work gate and
# refuses when the task's worktree holds unlanded work.
WINDOW_CLOSE_STATUS=

captain_hold_today() {
  local today
  today=$(fm_captain_answer_today) \
    || fail "FM_CAPTAIN_HOLD_TODAY must be a YYYY-MM-DD date: ${FM_CAPTAIN_HOLD_TODAY:-}"
  printf '%s\n' "$today"
}

# The standing-answer vocabulary and date rules are owned by
# bin/fm-captain-answer-lib.sh so bin/fm-ext-ask.sh can refuse a label the
# matcher would claim before it posts it.

# Clear one held task's idle worker window through the close-only teardown
# path. A deferral uses the idle mode: it stops an idle worker and never
# touches the worktree, branch, or files, so unlanded work is kept and never
# blocks the close, but a mid-turn worker refuses. An abandonment keeps the
# full landed-work safety gate. A nonzero exit means the gate kept the window;
# its first REFUSED:/error: line says why. Never an error for the answer path: the decision
# record is already durable and the window is optional cleanup.
window_close_after_answer() {  # <task-id> [idle|guarded]
  local out rc reason mode=${2:-guarded} flag=--close-window
  [ "$mode" != idle ] || flag=--close-window-idle
  WINDOW_CLOSE_STATUS=
  rc=0
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_TEARDOWN_GUARD_DONE=1 \
    "$SCRIPT_DIR/fm-teardown.sh" "$1" "$flag" 2>&1) || rc=$?
  if [ "$rc" -eq 0 ]; then
    case "$out" in
      *"no live worker record"*)
        WINDOW_CLOSE_STATUS=none
        printf 'window-none: %s (no live worker record)\n' "$1" >&2
        ;;
      *)
        WINDOW_CLOSE_STATUS=closed
        printf 'window-closed: %s\n' "$1" >&2
        ;;
    esac
    return 0
  fi
  reason=$(printf '%s\n' "$out" | grep -m1 -E '^(REFUSED|error):') \
    || reason=$(printf '%s\n' "$out" | sed -n '1p')
  WINDOW_CLOSE_STATUS=kept
  printf 'window-kept: %s (%s)\n' "$1" "${reason:-the guarded close refused}" >&2
  return 0
}

command_answers() {
  local origin='' source='' row rest key answer label mode id show state hold_kind body digest legacy_digest legacy_key
  local recorded_digest recorded_mode occurrence tmp err closed=0 skipped=0 steer_failed=0 no_steer=0 reason release_flag tab=$'\t'
  local resolve_rc action defer_date want_steer deferred=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source) shift; source=${1:-} ;;
      --any-origin) origin=$BINDING_ANY ;;
      --no-steer) no_steer=1 ;;
      --*) usage >&2; exit 2 ;;
      *)
        [ -z "$origin" ] || { usage >&2; exit 2; }
        origin=$1
        ;;
    esac
    shift
  done
  if [ -n "$origin" ] && [ "$origin" != "$BINDING_ANY" ]; then
    validate_slug legacy-origin "$origin"
  fi
  [ -n "$source" ] || fail "--source provenance is required so the durable decision records where the answer came from"
  source=$(sanitize_field "$source")
  require_tasks_axi
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision.XXXXXX") || fail "cannot stage the captain decision"
  err=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-keyed-decision-err.XXXXXX") \
    || { rm -f -- "$tmp"; fail "cannot stage the captain decision diagnostics"; }
  while IFS= read -r row; do
    key=${row%%"$tab"*}
    rest=''
    case "$row" in *"$tab"*) rest=${row#*"$tab"} ;; esac
    answer=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) rest=${rest#*"$tab"} ;; *) rest='' ;; esac
    label=${rest%%"$tab"*}
    case "$rest" in *"$tab"*) mode=${rest#*"$tab"} ;; *) mode='' ;; esac
    [ -n "${key:-}" ] || continue
    case "$key" in *[!A-Za-z0-9._-]*) continue ;; esac
    [ "${#key}" -le 128 ] || continue
    answer=$(sanitize_field "${answer:-}")
    [ -n "$answer" ] || continue
    label=$(sanitize_field "${label:-}")
    if [ -f "$CONFIG/hold-answer-words" ]; then
      ! is_blank "$label" || label=''
      if [ -z "$label" ] && is_option_selection "$answer"; then
        printf 'skipped: %s (option %s requires its displayed meaning)\n' "$key" "$answer"
        skipped=$((skipped + 1))
        continue
      fi
    fi
    if [ "$answer" = "$RECONCILE_VALUE" ]; then
      printf 'refused: %s (reconcile requests require a bound captured source)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    release_flag=''
    case "${mode:-}" in
      ''|done) : ;;
      release) release_flag=--release ;;
      close-live) release_flag=--close-live ;;
      *)
        printf 'skipped: %s (unknown close mode %s)\n' "$key" "$(sanitize_field "$mode")"
        skipped=$((skipped + 1))
        continue
        ;;
    esac
    action=$(fm_captain_answer_action "$answer") || fail "could not classify the answer"
    defer_date=''
    case "$action" in
      defer$'\t'*)
        defer_date=${action#*$'\t'}
        action=defer
        ;;
      defer-error$'\t'*)
        printf 'skipped: %s (%s)\n' "$key" "${action#*$'\t'}"
        skipped=$((skipped + 1))
        continue
        ;;
    esac
    resolve_rc=0
    id=$(resolve_entry "$origin" "$key" 2>"$err") || resolve_rc=$?
    id=${id%% *}
    if [ "$resolve_rc" = 2 ]; then
      reason=$(tr -d '\n' < "$err")
      printf 'skipped: %s (migrated-hold scan refused%s)\n' "$key" "${reason:+: $reason}"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$resolve_rc" -ne 0 ]; then
      # resolve_entry runs in a command substitution, so task_show's exit
      # cannot stop this loop; only its status crosses back. 124 means the
      # backend never answered, which is not the same as an unknown key and
      # must not be spent as a skip.
      [ "$resolve_rc" -ne 124 ] \
        || fail "the backlog backend exceeded its read bound resolving $key"
      printf 'skipped: %s (no captain-held task with that id)\n' "$key"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$action" = abandon ]; then
      # Abandon always closes the call, so it takes the explicit close-live
      # mode when a live worker record exists; the card's release is for the
      # work the call gates, not for a captain who abandoned it.
      if [ -f "$STATE/$id.meta" ] && [ ! -L "$STATE/$id.meta" ]; then
        release_flag=--close-live
      else
        release_flag=''
      fi
    fi
    keyed_decision_text "$source" "$id" "$answer" "$label" > "$tmp" \
      || fail "cannot stage the captain decision for $id"
    digest=$(sha256_text "$(cat "$tmp")")
    legacy_digest=''
    if [ "$id" != "$key" ]; then
      legacy_key=$key
    elif { [ -z "$origin" ] || [ "$origin" = "$BINDING_ANY" ]; } \
      && [ "${id#*-decision-}" != "$id" ]; then
      legacy_key=${id#*-decision-}
    else
      legacy_key=''
    fi
    if [ -n "$legacy_key" ]; then
      legacy_digest=$(sha256_text "$(legacy_keyed_decision_text "$source" "$legacy_key" "$answer" "$label")")
    fi
    task_show "$id" || { printf 'skipped: %s (absent)\n' "$id"; skipped=$((skipped + 1)); continue; }
    show=$TASK_SHOW_OUTPUT
    state=$(show_field "$show" state)
    hold_kind=$(show_field_value "$show" hold_kind)
    body=$(show_field "$show" body)
    recorded_digest=$(recorded_decision_digest "$body" || true)
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    if body_has_resolution_record "$body" \
      && { [ "$recorded_digest" = "$digest" ] \
        || { case "$body" in *"Resolution recorded by fm-decision-hold."*) true ;; *) false ;; esac \
          && [ -n "$legacy_digest" ] && [ "$recorded_digest" = "$legacy_digest" ]; }; }; then
      if { { [ -z "$release_flag" ] || [ "$release_flag" = --close-live ]; } && [ "$state" = "done" ] \
          && closed_answer_replay_mode_compatible "$recorded_mode" "$body"; } \
        || { [ "$release_flag" = --release ] && [ "$state" != "done" ] \
          && [ "$hold_kind" != captain ] && [ "$recorded_mode" = released ]; }; then
        occurrence=$(resolution_record_count "$body")
        case "$recorded_mode" in
          repaired) publish_parent_resolution_then_retire "$id" "$occurrence" "answered (repaired)" ;;
          released) publish_parent_resolution_then_retire "$id" "$occurrence" released ;;
          *) publish_parent_resolution_then_retire "$id" "$occurrence" answered ;;
        esac
        printf 'closed: %s\n' "$id"
        closed=$((closed + 1))
        want_steer=1
        if [ "$action" = abandon ]; then
          window_close_after_answer "$id"
          [ "$WINDOW_CLOSE_STATUS" = closed ] && want_steer=0
        fi
        if [ "$want_steer" = 1 ] && [ "$no_steer" != 1 ] \
          && ! steer_answered_task "$id" "$origin" "$body" "$answer" "$label" "$digest"; then
          steer_failed=$((steer_failed + 1))
        fi
        continue
      fi
    fi
    if [ "$state" = "done" ]; then
      printf 'skipped: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$hold_kind" != captain ]; then
      printf 'skipped: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
      continue
    fi
    if [ "$action" = defer ]; then
      # The hold reason is the only copy of the question on the board, so a
      # deferral keeps it and adds the revisit date instead of replacing it.
      reason=$(show_field_value "$show" hold_reason)
      # Re-deferring replaces the previous revisit date instead of nesting it.
      case "$reason" in
        'deferred to '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]': '*)
          reason=${reason#*': '} ;;
      esac
      if [ -n "$reason" ]; then
        reason="deferred to $defer_date: $reason"
      else
        reason="captain deferred this call to $defer_date: $answer"
      fi
      reason=$(sanitize_field "$reason")
      reason=$(printf '%s' "$reason" | tr '()' '  ')
      if "$0" hold "$id" --reason "$reason" --until "$defer_date" </dev/null >/dev/null 2>"$err"; then
        printf 'deferred: %s until %s\n' "$id" "$defer_date"
        deferred=$((deferred + 1))
        window_close_after_answer "$id" idle
      else
        reason=$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')
        printf 'skipped: %s (%s)\n' "$id" "$reason"
        skipped=$((skipped + 1))
      fi
      continue
    fi
    # Only an answer that actually releases the hold is attended-only: a
    # deferral, abandonment, close-live, or exact replay already returned above.
    if [ "$release_flag" = --release ] && ! release_attended; then
      printf 'refused: %s (%s)\n' "$key" "$RELEASE_AWAY_REASON"
      skipped=$((skipped + 1))
      continue
    fi
    # shellcheck disable=SC2086  # release_flag is empty or a single literal flag.
    if "$0" answer "$id" --decision-file "$tmp" $release_flag </dev/null >/dev/null 2>"$err"; then
      # A parent-channel delivery problem is reported on stderr by the answer
      # path even when the close succeeded; keep it visible.
      [ ! -s "$err" ] || cat "$err" >&2
      printf 'closed: %s\n' "$id"
      closed=$((closed + 1))
      want_steer=1
      if [ "$action" = abandon ]; then
        window_close_after_answer "$id"
        [ "$WINDOW_CLOSE_STATUS" = closed ] && want_steer=0
      fi
      if [ "$want_steer" = 1 ] && [ "$no_steer" != 1 ] \
        && ! steer_answered_task "$id" "$origin" "$body" "$answer" "$label" "$digest"; then
        steer_failed=$((steer_failed + 1))
      fi
    else
      reason=$(tr -d '\n' < "$err" | sed 's/^fm-captain-hold: //')
      printf 'skipped: %s (%s)\n' "$id" "$reason"
      skipped=$((skipped + 1))
    fi
  done
  rm -f -- "$tmp" "$err"
  printf 'answers: closed=%s deferred=%s skipped=%s steer-failed=%s\n' "$closed" "$deferred" "$skipped" "$steer_failed"
  [ "$skipped" -eq 0 ] && [ "$steer_failed" -eq 0 ]
}

# --- reconcile: verify latest state, then close with evidence or annotate ----
#
# The semantics are owned by docs/captain-hold-lifecycle.md; this section owns
# the durable record and the two terminal operations that retire it. Nothing
# here closes a captain call on the strength of a reconcile alone: `close`
# demands the evidence that made the call moot, and `note` leaves it open.

RECONCILE_DIR="$STATE/reconcile-requests"
RECONCILE_SCHEMA=fm-reconcile-request.v1
RECONCILE_VALUE=reconcile

reconcile_request_path() { printf '%s/%s.request\n' "$RECONCILE_DIR" "$1"; }

# Idempotent per task: a repeated reconcile keeps the one request and its
# original timestamp, so a re-delivered board answer never resets the clock on
# an obligation that is already open.
reconcile_request_record() {  # <task-id> <provenance>
  local id=$1 source=$2 path tmp
  path=$(reconcile_request_path "$id")
  [ ! -e "$path" ] || return 0
  (umask 077; mkdir -p "$RECONCILE_DIR") || return 1
  [ -d "$RECONCILE_DIR" ] && [ ! -L "$RECONCILE_DIR" ] || return 1
  tmp=$(umask 077; mktemp "$RECONCILE_DIR/.request.XXXXXX") || return 1
  if {
    printf 'schema=%s\n' "$RECONCILE_SCHEMA"
    printf 'task=%s\n' "$id"
    printf 'requested=%s\n' "${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
    printf 'source=%s\n' "$(sanitize_reconcile_provenance "$source")"
  } > "$tmp" && chmod 0600 "$tmp" && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

reconcile_request_read() {  # <task-id>; sets RECONCILE_REQUESTED/RECONCILE_SOURCE
  local id=$1 path schema task
  path=$(reconcile_request_path "$id")
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$RECONCILE_SCHEMA" ] || fail "reconcile request has an incompatible schema: $path"
  task=$(sed -n 's/^task=//p' "$path" | head -1)
  [ "$task" = "$id" ] || fail "reconcile request names a different task: $path"
  RECONCILE_REQUESTED=$(sed -n 's/^requested=//p' "$path" | head -1)
  RECONCILE_SOURCE=$(sed -n 's/^source=//p' "$path" | head -1)
}

reconcile_request_retire() {  # <task-id>
  rm -f -- "$(reconcile_request_path "$1")" \
    || fail "could not retire the pending reconcile request for $1"
}

publish_parent_resolution_then_retire() {  # <task-id> <occurrence> <note>
  local id=$1 occurrence=$2 note=$3 request
  request=$(reconcile_request_path "$id")
  publish_parent_hold "$id" "$occurrence" resolved "$note"
  if [ -e "$request" ] && [ "$PARENT_HOLD_PUBLISHED" != 1 ]; then
    fail "could not publish the answered captain-held task $id to its parent"
  fi
  reconcile_request_retire "$id"
}

command_reconcile_requests() {
  local source_id='' source='' origin row id note provenance show show_status=0 created=0 skipped=0 tab=$'\t'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --source-id) shift; source_id=${1:-} ;;
      --source) shift; source=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_source_id "$source_id"
  [ -n "$source" ] || fail "--source provenance is required"
  origin=$(read_binding "$source_id") || fail "cannot verify the binding for source $source_id"
  [ -n "$origin" ] || fail "source $source_id is not bound; no reconcile requests were created"
  require_tasks_axi
  while IFS= read -r row; do
    id=${row%%"$tab"*}
    note=''
    case "$row" in *"$tab"*) note=${row#*"$tab"} ;; esac
    [ -n "$id" ] || continue
    case "$id" in
      *[!A-Za-z0-9._-]*) printf 'refused: %s (invalid task id)\n' "$id"; skipped=$((skipped + 1)); continue ;;
    esac
    [ "${#id}" -le 128 ] \
      || { printf 'refused: %s (task id is too long)\n' "$id"; skipped=$((skipped + 1)); continue; }
    acquire_task_control_lock "$id"
    show_status=0
    show=''
    task_show "$id" || show_status=$?
    [ "$show_status" -ne 0 ] || show=$TASK_SHOW_OUTPUT
    if [ "$show_status" -eq 124 ]; then
      fail "the backlog backend exceeded its read bound reading $id"
    fi
    if [ -z "$show" ]; then
      printf 'refused: %s (absent)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field "$show" state)" = "done" ]; then
      printf 'refused: %s (already closed)\n' "$id"
      skipped=$((skipped + 1))
    elif [ "$(show_field_value "$show" hold_kind)" != captain ]; then
      printf 'refused: %s (not held for the captain)\n' "$id"
      skipped=$((skipped + 1))
    else
      provenance=$source
      [ -z "$note" ] || provenance="$source; captain note: $(sanitize_field "$note")"
      if reconcile_request_record "$id" "$provenance"; then
        printf 'reconcile: %s\n' "$id"
        created=$((created + 1))
      else
        printf 'refused: %s (cannot record the reconcile request)\n' "$id"
        skipped=$((skipped + 1))
      fi
    fi
    release_task_control_lock || fail "cannot release task control for $id"
  done
  printf 'reconcile-requests: created=%s skipped=%s\n' "$created" "$skipped"
  [ "$skipped" -eq 0 ]
}

command_reconcile() {
  local action=${1:-}
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  case "$action" in
    list)    reconcile_list "$@" ;;
    close)   reconcile_close "$@" ;;
    note)    reconcile_note "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

reconcile_list() {
  local path id count=0
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  [ -d "$RECONCILE_DIR" ] || { printf 'reconcile-requests: 0\n'; return 0; }
  for path in "$RECONCILE_DIR"/*.request; do
    [ -e "$path" ] || continue
    id=${path##*/}; id=${id%.request}
    RECONCILE_REQUESTED=''
    RECONCILE_SOURCE=''
    reconcile_request_read "$id" || continue
    printf '%s\trequested=%s\tsource=%s\n' "$id" "$RECONCILE_REQUESTED" "$RECONCILE_SOURCE"
    count=$((count + 1))
  done
  printf 'reconcile-requests: %s\n' "$count"
}

# The moot outcome. The evidence is what closes the call, and the `reconciled`
# resolution mode is what keeps the record from claiming the captain answered.
reconcile_close() {
  local id=${1:-} evidence_file='' show state hold_kind body occurrence recorded_mode
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --evidence-file) shift; evidence_file=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$evidence_file" ] || fail "--evidence-file is required; a moot call closes on evidence, never on assertion"
  load_decision "$evidence_file"
  acquire_task_control_lock "$id"
  reconcile_request_read "$id" \
    || fail "task $id has no pending board-created reconcile request"
  require_tasks_axi
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  state=$(show_field "$show" state)
  hold_kind=$(show_field_value "$show" hold_kind)
  body=$(show_field "$show" body)
  occurrence=$(( $(resolution_record_count "$body") + 1 ))
  if [ "$state" = "done" ]; then
    # An exact retry finishes an interrupted close and stays idempotent; a
    # different evidence text on an already closed call is refused.
    body_has_resolution_record "$body" \
      || fail "task $id is already closed with no resolution record; use answer to record what closed it"
    [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ] \
      || fail "task $id records a different resolution; it cannot be reconciled again"
    [ "$(recorded_resolution_mode "$body" || true)" = reconciled ] \
      || fail "task $id was not closed by reconciliation"
    occurrence=$(resolution_record_count "$body")
    remove_interrupted_answer_stamp "$id"
    publish_parent_hold "$id" "$occurrence" resolved reconciled
    [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
      || fail "could not publish the reconciled captain-held task $id to its parent"
    reconcile_request_retire "$id"
    printf 'reconciled: %s\n' "$id"
    return 0
  fi
  [ "$hold_kind" = captain ] \
    || fail "task $id is not held for the captain; there is no captain call to reconcile"
  if body_has_current_resolution_record "$body" \
    && [ "$(recorded_decision_digest "$body" || true)" = "$DECISION_DIGEST" ]; then
    recorded_mode=$(recorded_resolution_mode "$body" || true)
    [ "$recorded_mode" = reconciled ] \
      || fail "task $id records this resolution with mode ${recorded_mode:-unknown}; it is not a reconciliation retry"
    occurrence=$(resolution_record_count "$body")
  else
    write_resolution_record "$id" reconciled "$body"
  fi
  close_answered "$id" 0 || fail "could not close reconciled captain-held task $id"
  remove_interrupted_answer_stamp "$id"
  task_show_or_fail "$id" "task $id disappeared after closing"
  body_has_resolution_record "$(show_field "$show" body)" \
    || fail "captain-held task $id did not retain its durable resolution record"
  publish_parent_hold "$id" "$occurrence" resolved reconciled
  [ "$PARENT_HOLD_PUBLISHED" = 1 ] \
    || fail "could not publish the reconciled captain-held task $id to its parent"
  reconcile_request_retire "$id"
  printf 'reconciled: %s\n' "$id"
}

# The still-active outcome. The hold survives, so the call stays the captain's
# and stays on Captain's Call, now carrying what the re-check found.
reconcile_note() {
  local id=${1:-} note_file='' note show body stamp tmp note_digest marker
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --note-file) shift; note_file=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  [ -n "$note_file" ] || fail "--note-file is required; leaving a call open records what the re-check found"
  [ -f "$note_file" ] || fail "note file does not exist: $note_file"
  note=$(cat "$note_file")
  [ -n "$note" ] || fail "note file must not be empty"
  [ "$(printf '%s' "$note" | LC_ALL=C wc -c | tr -d ' ')" -le 8192 ] \
    || fail "note file exceeds 8192 bytes"
  acquire_task_control_lock "$id"
  reconcile_request_read "$id" \
    || fail "task $id has no pending board-created reconcile request"
  require_tasks_axi
  command_open "$id" \
    || fail "task $id is not an open captain call; a note cannot keep a closed call open"
  task_show_or_fail "$id" "captain-held task $id is absent from this home's configured backlog (data directory $DATA)"
  body=$(decode_shown_value "$(show_field "$show" body)") \
    || fail "could not decode the existing body for $id"
  note_digest=$(sha256_text "$note")
  marker="Reconcile request: $RECONCILE_REQUESTED | $RECONCILE_SOURCE | note digest: $note_digest"
  case "$body" in
    *"$marker"*)
      reconcile_request_retire "$id" \
        || fail "could not retire the applied reconcile request for $id"
      command_open "$id" || fail "recording the reconcile note released captain-held task $id"
      printf 'still-open: %s\n' "$id"
      return 0
      ;;
  esac
  stamp=${FM_CAPTAIN_HOLD_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
  tmp=$(umask 077; mktemp "${TMPDIR:-/tmp}/fm-captain-hold-note.XXXXXX") \
    || fail "cannot stage the reconcile note"
  if ! printf '%s\n\nCaptain hold reconciled: %s\n%s\n%s\n' "$body" "$stamp" "$marker" "$note" > "$tmp"; then
    rm -f -- "$tmp"
    fail "cannot stage the reconcile note for $id"
  fi
  if ! tasks_axi update "$id" --body-file "$tmp" --archive-body >/dev/null; then
    rm -f -- "$tmp"
    fail "could not record the reconcile note on $id"
  fi
  rm -f -- "$tmp"
  reconcile_request_retire "$id" \
    || fail "could not retire the applied reconcile request for $id"
  command_open "$id" || fail "recording the reconcile note released captain-held task $id"
  printf 'still-open: %s\n' "$id"
}

command_complete() {
  local origin=${1:-} meta previous='' supplied='' keys='' entry key status_file open has_meta=0 transfers=() resolved
  local resolved_how attested_by_prefix='' attested_by_archive=''
  [ "$#" -ge 2 ] || { usage >&2; exit 2; }
  validate_slug origin-id "$origin"
  shift
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] && has_meta=1
  if [ "$has_meta" = 1 ]; then
    CAPTAIN_META_LOCK=$(fm_meta_lock_path "$meta") || fail "could not resolve task metadata lock"
    fm_lock_acquire_wait "$CAPTAIN_META_LOCK" || return 1
    CAPTAIN_META_LOCK_HELD=1
    [ -f "$meta" ] || fail "task metadata disappeared while recording completion"
  fi
  require_tasks_axi
  origin_exists_here "$origin" || fail "origin $origin is not owned by the active home $FM_HOME"
  if [ "$#" -eq 1 ] && [ "$1" = --none ]; then
    supplied=''
  else
    while [ "$#" -gt 0 ]; do
      [ "$1" != --none ] || fail "--none cannot be combined with task ids"
      validate_slug task-id "$1"
      supplied="${supplied}${supplied:+ }$1"
      shift
    done
  fi
  if [ "$has_meta" = 1 ]; then
    previous=$(meta_value "$meta" decision_keys)
  fi
  keys=$(sorted_key_union "$previous" "$supplied")
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      resolved=$(verify_entry_durable "$origin" "$entry") || exit $?
      resolved_how=${resolved##* }
      resolved=${resolved%% *}
      case "$resolved_how" in
        migrated-prefix) attested_by_prefix="${attested_by_prefix}${attested_by_prefix:+ }$entry=$resolved" ;;
        archived) attested_by_archive="${attested_by_archive}${attested_by_archive:+ }$resolved" ;;
      esac
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi

  status_file="$STATE/$origin.status"
  raw_open=$(status_open_decisions "$status_file")
  open=$(origin_open_decisions "$origin")
  if [ -n "$open" ] && [ -z "$keys" ]; then
    fail "origin $origin still has open captain decisions in its status stream; hold a captain task for what remains, or answer them, before attesting --none"
  fi
  # An open status decision must be covered by the attested inventory before it
  # is transferred: a captain-held close with no matching held task would read
  # as transferred while nothing durable holds the call (this fork's check,
  # kept from the retired fm-decision-hold.sh). A status key is covered by the
  # task id itself or by its legacy derived <origin>-decision-<key> identity.
  if [ -n "$open" ] && [ -n "$keys" ]; then
    while IFS=$'\t' read -r key _verb _summary; do
      [ -n "$key" ] || continue
      list_has_key "$keys" "$key" || list_has_key "$keys" "$origin-decision-$key" \
        || fail "open captain decision $origin/$key has no captain-held inventory entry; hold a captain task for it, or answer it, before completing"
    done <<EOF
$open
EOF
  fi

  if [ "$has_meta" = 1 ]; then
    if [ "$(meta_value "$meta" decisions_reviewed)" != 1 ] || [ "$previous" != "$keys" ]; then
      printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$keys" >> "$meta"
    fi
    fm_lock_release "$CAPTAIN_META_LOCK"
    CAPTAIN_META_LOCK_HELD=0

    # Transfer every still-open status decision to the durable captain-held
    # inventory so the live status fold does not duplicate the same Captain's
    # Call item. The transfer iterates the RAW fold: a terminal-superseded key
    # is still open to every status reader, so its captain-held close must land
    # even though it could never block the refusal above. This fork's status
    # lines carry no emission stamps and its watcher has no self-announced-append
    # ledger, so the transfer lines go in with a plain append (the retired
    # fm-decision-hold.sh's behavior); an append failure still fails loudly.
    if [ -n "$keys" ]; then
      while IFS=$'\t' read -r key _verb _summary; do
        [ -n "$key" ] || continue
        list_has_key "$keys" "$key" || list_has_key "$keys" "$origin-decision-$key" || continue
        transfers+=("captain-held [key=$key]: tracked by $keys")
      done <<EOF
$raw_open
EOF
      if [ "${#transfers[@]}" -gt 0 ]; then
        printf '%s\n' "${transfers[@]}" >> "$status_file" \
          || fail "cannot append the captain-held transfer for $origin"
      fi
    fi
  fi
  printf 'complete: %s captain-call inventory reviewed%s%s%s\n' "$origin" "${keys:+ ($keys)}" \
    "${attested_by_prefix:+ [attested through the configured prefix: $attested_by_prefix]}" \
    "${attested_by_archive:+ [answered calls read from the configured Done archive: $attested_by_archive]}"
}

command_verify() {
  local origin=${1:-} meta reviewed keys entry key open resolved body require_answered=0
  if [ "$#" -eq 2 ] && [ "$2" = --require-answered ]; then
    require_answered=1
  elif [ "$#" -ne 1 ]; then
    usage >&2
    exit 2
  fi
  validate_slug origin-id "$origin"
  meta="$STATE/$origin.meta"
  [ -f "$meta" ] || fail "origin metadata is absent: $meta"
  require_tasks_axi
  reviewed=$(meta_value "$meta" decisions_reviewed)
  [ "$reviewed" = 1 ] || fail "origin $origin has no completed captain-call inventory"
  keys=$(meta_value "$meta" decision_keys)
  if [ -n "$keys" ]; then
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      resolved=$(verify_entry_durable "$origin" "$entry") || exit $?
      if [ "$require_answered" = 1 ] && [ "${resolved##* }" != archived ]; then
        task_show "${resolved%% *}" || fail "linked captain call $entry cannot be read"
        body=$(show_field_value "$TASK_SHOW_OUTPUT" body)
        body_has_resolution_record "$body" \
          || fail "linked captain call $entry still awaits an answer"
        if [ -n "$(body_hold_set_timestamp "$body")" ]; then
          decoded_body_has_current_resolution_record "$body" \
            || fail "linked captain call $entry still awaits an answer"
        fi
      fi
    done <<EOF
$(printf '%s\n' "$keys" | tr ',' '\n')
EOF
  fi
  open=$(origin_open_decisions "$origin")
  while IFS=$'\t' read -r key _verb _summary; do
    [ -n "$key" ] || continue
    fail "open captain decision $origin/$key is not transferred to the captain-held inventory; re-run complete"
  done <<EOF
$open
EOF
  printf 'verified: %s captain-call inventory\n' "$origin"
}

# --- record divergence ------------------------------------------------------
#
# A captain call can be written down twice, and until now nothing said when
# those two records disagreed. A `resolved [key=...]` line closes the status-log
# fold outright; the structured captain-held task is closed by a SEPARATE act
# (`answer` above). Closing only on the status side therefore looks complete
# there while the durable record still says the captain owes an answer and
# keeps resurfacing it. The defect was never the separation; it was the silence.
#
# `diverged` is a read-only report of that contradiction and nothing else. It
# closes NOTHING. A captain call closed wrongly disappears without review, which
# is strictly worse than the noise this prints, so reconciling a divergence stays
# a human-owned act - and it runs in either direction: record what the captain
# actually said with `answer`, or re-open the status decision when that
# resolution was not the captain's word.
#
# What it flags, and only this: a task that is still open and still carries the
# captain-hold annotations, whose key was closed on the status side by the
# RESOLVE verb. The other closing verb is not a divergence: a `captain-held`
# close is the VERIFIED transfer to that very task, written by command_complete
# only after verifying it, so the structured row staying open behind it is the
# correct state. Neither is a still-open status decision - the OPEN DECISIONS
# fold already owns that one.
#
# Routed work is deliberately irrelevant. When the decision IS the deliverable
# there is nothing to route, so the test is only whether the status side already
# declared this task's key resolved.
# Nor does the report interpret why that resolution exists. A call can turn out
# not to be a captain arbitration at all - a premise can dissolve, or a question
# of fact can prove its first reading wrong - so the report says only that the
# two records disagree and names both reconciliation directions above.
#
# Cost stays flat on a healthy home: one `tasks-axi list`, one key scan per
# status log, and the precise per-key fold only for a key that already names a
# still-open task. If tasks-axi is unavailable or its listing cannot be parsed,
# the guard cannot read the structured record and prints nothing.
#
# Output: one `<task-id>\t<origin>\t<key>\t<title>` line per divergence, in
# status-log then key order; nothing when the two records agree.

# Every still-open task id in this home's backlog, one per line. Only the first
# two comma-separated listing fields are read - both are slugs that precede any
# quoted title - so a title containing commas or quotes cannot shift them.
open_task_ids() {
  local data
  data=$(fm_backlog_data_absolute "$DATA") || return 1
  fm_backlog_row_list "$data" 2>/dev/null | awk -F, '
    /^  [A-Za-z0-9._-]+,/ {
      id = $1
      sub(/^ +/, "", id)
      if ($2 != "done") print id
    }
  '
}

# Every key token stated anywhere in a status log. A cheap candidate scan: it
# over-includes tokens that are only prose, and status_key_closing_verb below is
# what actually decides what the stream says about a key.
status_log_key_tokens() {  # <status-file>
  grep -o '\[key=[A-Za-z0-9._-]*\]' "$1" 2>/dev/null |
    sed 's/^\[key=//; s/\]$//' | LC_ALL=C sort -u
}

list_has_line() {  # <newline-separated-list> <value>
  case $'\n'"$1"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

command_diverged() {
  local ids resolve f origin tokens id keys key show title
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  # Both records must belong to the SAME home or the comparison is meaningless:
  # tasks-axi reads $FM_HOME's backlog, so a state dir pointed somewhere else
  # would report one home's status logs against another home's tasks. Every
  # production caller pairs the two; a mismatch stays silent rather than
  # inventing a cross-home divergence.
  [ "$STATE" = "$FM_HOME/state" ] || return 0
  # A read-only listing on a per-wake path, so it skips the mutation-oriented
  # compatibility floor and its extra probes: a listing this parser cannot read
  # simply yields no candidates and the report stays silent.
  command -v tasks-axi >/dev/null 2>&1 || return 0
  ids=$(open_task_ids) || return 0
  [ -n "$ids" ] || return 0
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    origin=$(basename "$f"); origin=${origin%.status}
    tokens=$(status_log_key_tokens "$f")
    [ -n "$tokens" ] || continue
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      # The keys that could name this task in THIS log: the collapsed identity
      # (the key IS the task id) and, for a pre-collapse row, the legacy derived
      # one this origin would have minted.
      keys=$id
      case "$id" in
        "$origin-decision-"?*) keys="$keys"$'\n'"${id#"$origin-decision-"}" ;;
      esac
      while IFS= read -r key; do
        list_has_line "$tokens" "$key" || continue
        [ "$(status_key_closing_verb "$f" "$key")" = "$resolve" ] || continue
        task_show "$id" || continue
        show=$TASK_SHOW_OUTPUT
        [ "$(show_field "$show" state)" != "done" ] || continue
        [ "$(show_field_value "$show" hold_kind)" = captain ] || continue
        # The title is the only free-text field here, and the report is
        # TAB-separated, so it goes through the same sanitizer every other
        # emitted field uses rather than being trusted to stay one clean line.
        title=$(sanitize_field "$(show_field_value "$show" title)")
        printf '%s\t%s\t%s\t%s\n' "$id" "$origin" "$key" "$title"
        break
      done <<INNER
$keys
INNER
    done <<EOF
$ids
EOF
  done
}

# What a closed captain call recorded (see the header): the newest record's
# mode, then the captain's answer. Read-only.
command_answered() {  # <task-id>
  local id=${1:-} body decoded mode text answer='' data
  [ "$#" -eq 1 ] || { usage >&2; exit 2; }
  case "$id" in
    ''|*[!A-Za-z0-9._-]*)
      printf 'fm-captain-hold: task id must be a non-empty privacy-safe slug: %s\n' "$id" >&2
      exit 2
      ;;
  esac
  fm_tasks_axi_compatible || { printf 'fm-captain-hold: compatible tasks-axi is required\n' >&2; exit 2; }
  if ! task_show "$id"; then
    # Only a row proven absent carries no record; any other read failure may
    # hide one, so it is "cannot tell".
    data=$(fm_backlog_data_absolute "$DATA") \
      || { printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$DATA" >&2; exit 2; }
    if ! fm_backlog_row_probe "$data" "$id" && [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      return 1
    fi
    printf 'fm-captain-hold: could not read the record of %s\n' "$id" >&2
    exit 2
  fi
  body=$(show_field "$TASK_SHOW_OUTPUT" body)
  body_has_resolution_record "$body" || return 1
  mode=$(recorded_resolution_mode "$body" || true)
  decoded=$(decode_shown_value "$body") \
    || { printf 'fm-captain-hold: could not decode the record of %s\n' "$id" >&2; exit 2; }
  if [ "$mode" != reconciled ]; then
    case "$decoded" in
      *$'Captain decision:\n'*)
        # Records are prepended, so the first decision block is the newest.
        text=${decoded#*$'Captain decision:\n'}
        text=${text%%$'\nResolution recorded by fm-'*}
        answer=$(printf '%s\n' "$text" | sed -n 's/^Answer: //p' | head -1)
        if [ -z "$answer" ]; then
          answer=$(printf '%s\n' "$text" | awk 'NF == 0 { exit } { print }' | tr '\n' ' ')
          answer=${answer%"${answer##*[![:space:]]}"}
        fi
        ;;
    esac
  fi
  printf '%s\n%s\n%s\n%s\n' "$mode" "$answer" "$(resolution_record_count "$body")" \
    "$(body_hold_set_timestamp "$decoded")"
}

# Still an open captain call? Exit 0 yes, 1 no, 2 cannot tell (see the header).
# A row this home does not carry is 3 when the caller requests the distinction,
# and so is a home with no backlog file at all, because a backlog that does not
# exist holds nothing. Every read failure over a record that DOES exist is a 2,
# printed to stderr, because a mechanical closer must never read "cannot tell"
# as permission to close.
command_open() {  # <task-id> [--identity] [--deferred-until] [--distinguish-absent]
  local id='' identity=0 deferred_until=0 distinguish_absent=0 data state root file backend show shown_body until today
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --identity) identity=1 ;;
      --deferred-until) deferred_until=1 ;;
      --distinguish-absent) distinguish_absent=1 ;;
      -*) usage >&2; exit 2 ;;
      *)
        [ -z "$id" ] || { usage >&2; exit 2; }
        id=$1
        ;;
    esac
    shift
  done
  case "$id" in
    ''|*[!A-Za-z0-9._-]*)
      printf 'fm-captain-hold: task id must be a non-empty privacy-safe slug: %s\n' "$id" >&2
      exit 2
      ;;
  esac
  if [ "$deferred_until" -eq 1 ] && [ "$identity" -eq 0 ]; then
    printf 'fm-captain-hold: --deferred-until prints the date on the line after --identity; pass both\n' >&2
    exit 2
  fi
  data=$(fm_backlog_data_absolute "$DATA") \
    || { printf 'fm-captain-hold: data directory cannot be resolved: %s\n' "$DATA" >&2; exit 2; }
  root=$(fm_backlog_root "$data") \
    || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
  if ! backend=$(fm_tasks_axi_backend_resolve "$root"); then
    exit 2
  fi
  if [ "$backend" = markdown ]; then
    file=$(fm_backlog_file "$data") \
      || { printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 2; }
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then
      # No backlog file at all: this home records no captain calls, so the task
      # is absent from it rather than held. A record that EXISTS but cannot be
      # read is a different state and still leaves by the exit 2 paths below,
      # because that one may hide a live hold.
      [ "$distinguish_absent" = 0 ] || return 3
      return 1
    fi
  fi
  fm_tasks_axi_compatible || { printf 'fm-captain-hold: compatible tasks-axi is required\n' >&2; exit 2; }
  if fm_backlog_row_probe "$data" "$id"; then
    state=${FM_BACKLOG_ROW_STATE%% *}
    if [ "$state" != "done" ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" = captain ]; then
      if [ "$identity" -eq 1 ]; then
        task_show "$id" || {
          printf 'fm-captain-hold: captain call %s is open but its record could not be read\n' "$id" >&2
          exit 2
        }
        show=$TASK_SHOW_OUTPUT
        shown_body=$(show_field "$show" body)
        printf '%s#%s\n' \
          "$(body_hold_set_timestamp "$(decode_shown_value "$shown_body")")" \
          "$(resolution_record_count "$shown_body")"
      fi
      if [ "$deferred_until" -eq 1 ]; then
        until=$FM_BACKLOG_ROW_HOLD_UNTIL
        case "$until" in
          [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
          *) until='' ;;
        esac
        if [ -n "$until" ]; then
          today=$(captain_hold_today) || return 1
          [ "$until" \> "$today" ] || until=''
        fi
        # The identity line already printed above; this second line carries
        # the future date, empty when the call is not deferred.
        printf '%s\n' "$until"
      fi
      return 0
    fi
    return 1
  fi
  if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
    [ "$distinguish_absent" = 0 ] || return 3
    return 1
  fi
  printf 'fm-captain-hold: %s\n' "$FM_BACKLOG_ROW_ERROR" >&2
  exit 2
}

# --- the durable captain-call -> supervision-endpoint link --------------------
#
# The record format, the predicate, and the cleanup rule are documented in this
# script's header under `link`. The watcher's backoff behavior is owned by
# docs/configuration.md.

ENDPOINT_LINK_DIR="$STATE/captain-hold-endpoints"
ENDPOINT_LINK_SCHEMA=fm-captain-hold-endpoint.v1

endpoint_link_path() { printf '%s/%s.links\n' "$ENDPOINT_LINK_DIR" "$1"; }

# Print the linked task ids, one per line. A record that exists but cannot be
# read is an error (nonzero), never an empty link set: an unreadable record may
# hide a live call, and the watcher must not read that as "no decision".
read_endpoint_links() {  # <endpoint-id>
  local path schema
  path=$(endpoint_link_path "$1")
  [ -e "$path" ] || return 0
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  schema=$(sed -n 's/^schema=//p' "$path" | head -1)
  [ "$schema" = "$ENDPOINT_LINK_SCHEMA" ] || return 1
  sed -n 's/^task=//p' "$path"
}

# Atomically replace <endpoint-id>'s record with <newline-separated task ids>,
# removing the file when the list is empty.
write_endpoint_links() {  # <endpoint-id> <task-lines>
  local endpoint=$1 tasks=$2 path tmp task
  path=$(endpoint_link_path "$endpoint")
  if [ -z "$tasks" ]; then
    rm -f -- "$path"
    return 0
  fi
  (umask 077; mkdir -p "$ENDPOINT_LINK_DIR") || return 1
  [ -d "$ENDPOINT_LINK_DIR" ] && [ ! -L "$ENDPOINT_LINK_DIR" ] || return 1
  tmp=$(umask 077; mktemp "$ENDPOINT_LINK_DIR/.links.XXXXXX") || return 1
  {
    printf 'schema=%s\n' "$ENDPOINT_LINK_SCHEMA"
    printf '%s\n' "$tasks" | while IFS= read -r task; do
      [ -n "$task" ] || continue
      printf 'task=%s\n' "$task"
    done
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  if ! chmod 0600 "$tmp" || ! mv -f -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

command_link() {
  local id=${1:-} endpoint=''
  [ "$#" -ge 1 ] || { usage >&2; exit 2; }
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --endpoint) shift; endpoint=${1:-} ;;
      *) usage >&2; exit 2 ;;
    esac
    shift
  done
  validate_slug task-id "$id"
  validate_slug endpoint-id "$endpoint"
  # Only a live captain call may own a link, so a stale record can never
  # suppress alerts for a decision that no longer exists.
  command_open "$id" >/dev/null 2>&1 \
    || fail "task $id is not an open captain call; link only a live call"
  record_endpoint_link "$id" "$endpoint" \
    || fail "cannot record the endpoint link for $endpoint"
  printf 'linked: %s -> %s\n' "$id" "$endpoint"
}

# Idempotently add <task-id> to <endpoint-id>'s record. The caller owns
# validation and the open-call check.
record_endpoint_link() {  # <task-id> <endpoint-id>
  local id=$1 endpoint=$2 existing='' updated='' task
  existing=$(read_endpoint_links "$endpoint") || return 1
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    [ "$task" = "$id" ] && continue
    case "$task" in
      *[!A-Za-z0-9._-]*) return 1 ;;
    esac
    updated="$updated$task"$'\n'
  done <<EOF
$existing
EOF
  updated="$updated$id"
  write_endpoint_links "$endpoint" "$updated"
}

# Remove <task-id> from one endpoint record. Returns 1 on an unreadable record;
# the cleanup caller ignores that and keeps going.
unlink_task_from_endpoint() {  # <task-id> <endpoint-id>
  local id=$1 endpoint=$2 existing='' updated='' task
  existing=$(read_endpoint_links "$endpoint") || return 1
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    [ "$task" = "$id" ] && continue
    updated="$updated$task"$'\n'
  done <<EOF
$existing
EOF
  write_endpoint_links "$endpoint" "$updated"
}

# Drop every link owned by <task-id>. A cleanup path: an unreadable record is
# reported on stderr but never fails the answer or close that already landed.
release_endpoint_links() {  # <task-id>
  local id=$1 f endpoint_id
  [ -d "$ENDPOINT_LINK_DIR" ] && [ ! -L "$ENDPOINT_LINK_DIR" ] || return 0
  for f in "$ENDPOINT_LINK_DIR"/*.links; do
    [ -e "$f" ] || continue
    endpoint_id=${f##*/}
    endpoint_id=${endpoint_id%.links}
    unlink_task_from_endpoint "$id" "$endpoint_id" 2>/dev/null \
      || printf 'actionable: could not drop the endpoint link %s -> %s after resolving the call\n' \
        "$id" "$endpoint_id" >&2
  done
  return 0
}

# Read-only predicate: is a captain call linked to <endpoint-id> still open?
# Exit 0 prints the first open linked task id, with its lifecycle identity after
# a tab under --identity; 1 when none is open; 2 when the record cannot be read.
command_endpoint_open() {
  local endpoint='' identity=0 links='' task out rc
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --identity) identity=1 ;;
      -*) usage >&2; exit 2 ;;
      *)
        [ -z "$endpoint" ] || { usage >&2; exit 2; }
        endpoint=$1
        ;;
    esac
    shift
  done
  validate_slug endpoint-id "$endpoint"
  links=$(read_endpoint_links "$endpoint") || {
    printf 'fm-captain-hold: cannot read the endpoint link record for %s\n' "$endpoint" >&2
    exit 2
  }
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    case "$task" in
      *[!A-Za-z0-9._-]*)
        printf 'fm-captain-hold: endpoint link record names an invalid task id: %s\n' "$task" >&2
        exit 2
        ;;
    esac
    if out=$( ( command_open "$task" --identity ) 2>/dev/null ); then
      rc=0
    else
      rc=$?
    fi
    if [ "$rc" -eq 0 ]; then
      if [ "$identity" -eq 1 ]; then
        printf '%s\t%s\n' "$task" "$out"
      else
        printf '%s\n' "$task"
      fi
      return 0
    fi
    if [ "$rc" -eq 2 ]; then
      printf 'fm-captain-hold: cannot establish whether linked call %s is open\n' "$task" >&2
      exit 2
    fi
  done <<EOF
$links
EOF
  return 1
}

# The header owns report eligibility and read limits. Prints one
# `<task>\t<review-by>\t<title>\t<identity>` line per eligible call in board order,
# or nothing when none is due.
# The identity is the `<hold-set stamp>#<recorded answers>` pair `open --identity`
# reports, taken from the same body, so a consumer anchors a due call without
# reading the row again.
# ONE read answers the whole report: fm_due_snapshot projects the board source
# through the installed tasks-axi's own markdown parser and row projection, so the
# hold state, the blockers, the title and the whole body all come from one
# snapshot, with no preview cut and no per-call `show` to disagree with it.
command_due() {
  local as_of data root backend file rows
  [ "$#" -eq 0 ] || { usage >&2; exit 2; }
  as_of=${FM_CAPTAIN_HOLD_TODAY:-$(date -u +%F)}
  case "$as_of" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
    *) fail "FM_CAPTAIN_HOLD_TODAY must be a YYYY-MM-DD date: $as_of" ;;
  esac
  require_tasks_axi
  data=$(fm_backlog_data_absolute "$DATA") || fail "data directory cannot be resolved: $DATA"
  root=$(fm_backlog_root "$data") \
    || fail "the backlog root cannot be resolved: ${FM_BACKLOG_TRANSITION_ERROR:-$DATA}"
  backend=$(fm_tasks_axi_backend_resolve "$root") \
    || fail "the backlog backend cannot be resolved: $root"
  if [ "$backend" != markdown ]; then
    fail "the due report reads the markdown board source; this home's backlog backend is '$backend'"
  fi
  file=$(fm_backlog_file "$data") \
    || fail "the backlog file cannot be resolved: ${FM_BACKLOG_TRANSITION_ERROR:-$data}"
  [ -e "$file" ] || return 0
  rows=$(fm_due_snapshot "$file") || fail "could not read the backlog source $file"
  [ -n "$rows" ] || return 0
  printf '%s\n' "$rows" | while IFS=$(printf '\t') read -r id state hold_kind hold_reason hold_until blocked title raw_body; do
    [ -n "$id" ] || continue
    [ "$state" != "done" ] || continue
    [ "$hold_kind" = captain ] || continue
    [ -n "$hold_reason" ] && [ "$hold_reason" != "-" ] && [ "$hold_reason" != null ] || continue
    [ "$blocked" = no ] || continue
    case "$hold_until" in
      ''|-|null) : ;;
      [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9])
        [ "$hold_until" = "$as_of" ] || [ "$hold_until" \< "$as_of" ] || continue ;;
      *) continue ;;
    esac
    # A body that does not OPEN with its hold-set stamp cannot be due: the stamp
    # reader only accepts the body's first line. Skipping such a row here keeps a
    # held call's long notes from paying for a decision they cannot change.
    DUE_BODY=$(printf '%s' "$raw_body" | base64 -d) || fail "could not decode the body of $id"
    case "$DUE_BODY" in
      'Captain hold set: '*) : ;;
      *) continue ;;
    esac
    DUE_REVIEW=$(due_review_by "$DUE_BODY" "$as_of") || continue
    due_line_for_body "$id" "$title" "$DUE_BODY" "$DUE_REVIEW" || continue
  done || return 1
  return 0
}

# Print the resolved tasks-axi package root, from its own executable, so this
# script can read the board through the parser and row projection that same tool
# renders from instead of a second reading of the board format.
tasks_axi_package_root() {
  local bin target dir
  bin=$(command -v tasks-axi 2>/dev/null) || return 1
  while [ -L "$bin" ]; do
    target=$(readlink "$bin") || return 1
    case "$target" in
      /*) bin=$target ;;
      *) bin=$(dirname "$bin")/$target ;;
    esac
  done
  dir=$(dirname "$bin")       # <pkg>/dist/bin
  dir=$(dirname "$dir")       # <pkg>/dist
  dir=$(dirname "$dir")       # <pkg>
  [ -f "$dir/dist/src/backends/markdown-grammar.js" ] || return 1
  [ -f "$dir/dist/src/view.js" ] || return 1
  printf '%s\n' "$dir"
}

# Print the whole board as one row per id:
#   <id>\t<state>\t<hold-kind>\t<hold-reason>\t<hold-until>\t<blocked>\t<title>\t<base64 body>
# The body travels base64 so a multi-line body stays one field of one row, and
# the caller decodes only the rows it keeps.
fm_due_snapshot() {  # <backlog-file>
  local file=$1 root
  root=$(tasks_axi_package_root) \
    || fail "the installed tasks-axi package layout is not readable; cannot read the board source"
  FM_DUE_GRAMMAR="$root/dist/src/backends/markdown-grammar.js" \
    FM_DUE_VIEW="$root/dist/src/view.js" \
    node --input-type=module - "$file" <<'NODE'
import { readFileSync } from "node:fs";
const { parseBacklog } = await import(process.env.FM_DUE_GRAMMAR);
const { toRow } = await import(process.env.FM_DUE_VIEW);
const doc = parseBacklog(readFileSync(process.argv[2], "utf8"));
const tasks = [];
for (const section of doc.sections) {
  for (const entry of section.entries) {
    if (entry.kind === "task") tasks.push(entry.task);
  }
}
const rows = [];
const flat = (value) => String(value ?? "").replace(/[\t\r\n]/g, " ");
for (const task of tasks) {
  const row = toRow(task, { all: tasks, full: true });
  rows.push([
    flat(row.id), flat(row.state), flat(row.hold_kind), flat(row.hold_reason),
    flat(row.hold_until), flat(row.blocked), flat(row.title),
    Buffer.from(row.body ?? "", "utf8").toString("base64"),
  ].join("\t"));
}
process.stdout.write(rows.length ? rows.join("\n") + "\n" : "");
NODE
}

# Print the decoded body's review-by date (YYYY-MM-DD) when that date has passed
# as of <as-of>, and print nothing otherwise. A hold that carries no review-by
# line counts from its hold-set stamp plus the configured interval, so a
# pre-change body lists unchanged; a body with no hold-set stamp at all never
# lists, because there is no time to count from.
due_review_by() {  # <decoded-body> <as-of>
  local body=$1 as_of=$2 stamp review
  stamp=$(body_hold_set_timestamp "$body")
  [ -n "$stamp" ] || return 1
  review=$(body_hold_review_by "$body")
  [ -n "$review" ] || review=$(hold_review_by_for_stamp "$stamp")
  [ -n "$review" ] || return 1
  [ "$review" = "$as_of" ] || [ "$review" \< "$as_of" ] || return 1
  printf '%s\n' "$review"
}

# Print one due row - `<id>`, the review-by date, the sanitized title, and the
# call's lifecycle identity - for a call the date gate has already shown past due;
# print nothing otherwise. Only a resolution record linked to the body's own
# hold-set stamp settles the call: retained records from a prior lifecycle (a
# re-held task after an answer) never suppress the new live call, while an
# interrupted close on the same stamp stays suppressed until retried.
due_line_for_body() {  # <id> <title> <decoded-body> <review-by>
  local id=$1 title=$2 body=$3 review=$4
  body_has_current_resolution_record "$body" && return 1
  [ -n "$title" ] || title=$id
  printf '%s\t%s\t%s\t%s\n' "$id" "$review" "$(sanitize_field "$title")" \
    "$(body_hold_set_timestamp "$body")#$(resolution_record_count "$body")"
}

refresh_waiting_pin_after_board_mutation() {
  [ -x "$SCRIPT_DIR/fm-ext-waiting-pin.sh" ] || return 0
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-ext-waiting-pin.sh" refresh >/dev/null 2>&1 || true
  return 0
}

case "${1:-}" in
  hold) shift; command_hold "$@"; rc=$?; refresh_waiting_pin_after_board_mutation; exit "$rc" ;;
  answer) shift; command_answer "$@"; rc=$?; refresh_waiting_pin_after_board_mutation; exit "$rc" ;;
  answers) shift; command_answers "$@"; rc=$?; refresh_waiting_pin_after_board_mutation; exit "$rc" ;;
  reconcile-requests) shift; command_reconcile_requests "$@" ;;
  bind) shift; command_bind "$@" ;;
  unbind) shift; command_unbind "$@" ;;
  binding) shift; command_binding "$@" ;;
  complete) shift; command_complete "$@" ;;
  verify) shift; command_verify "$@" ;;
  open) shift; command_open "$@" ;;
  link) shift; command_link "$@" ;;
  endpoint-open) shift; command_endpoint_open "$@" ;;
  answered) shift; command_answered "$@" ;;
  due) shift; command_due "$@" ;;
  diverged) shift; command_diverged "$@" ;;
  reconcile) shift; command_reconcile "$@"; rc=$?; refresh_waiting_pin_after_board_mutation; exit "$rc" ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
