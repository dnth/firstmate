#!/usr/bin/env bash
# Steer a task through its durable inbox or a typed harness-native path.
# Usage: fm-send.sh <target> [--reconcile-delivery <delivery-id>] [--resolve-key <key>]... <text...>
#   <target> may be an exact task id, a legacy fm-<id> task label resolved
#   through this home's state/<id>.meta, or an explicit well-formed backend
#   target. fm-send refuses unresolved guesses rather than falling back to a
#   tmux window search, because a "successful" send to the wrong endpoint is
#   worse than a loud failure.
# Special keys instead of text: fm-send.sh <target> --key Enter
# Key support is backend-specific: tmux/herdr support Escape, Enter, and C-c;
# Orca currently supports Enter and C-c only, and rejects Escape.
#
# Ordinary text addressed through a task selector is appended as a sequenced
# state/<id>.inbox record. Immediately after publication and release of the
# metadata lifecycle lock, fm-send attempts one constant self-describing doorbell
# best-effort, before fallible pending-reply bookkeeping or decision closure. The
# terminal never receives payload bytes on this plane; record publication is
# delivery, and the worker's move into handled/ acknowledges action. Remote OMP
# control reselects its exact remote task before this branch, so it shares the
# canonical inbox rather than falling through to an explicit endpoint.
#
# OMP worker steering on this plane goes through the task-bound native receive
# adapter alone (bin/fm-task-inbox-lib.sh); nothing is typed and no Enter is
# pressed, because an already-streaming session cannot be steered through its
# editable composer. The command reports exactly one bounded outcome, each
# binding the task, endpoint, session field, native queue entry and durable
# record. Native acknowledgements prove the acknowledging session; an
# already-handled replay uses session-pid=not-a-session-receipt because it
# never signals a session:
#   omp-native-received   the session acknowledged the request; exit 0
#   omp-native-refused    the adapter was unavailable or refused; exit 6
#   omp-native-queued     the named native request is queued without a
#                         receipt; exit 7
# Both failures are durable and non-resend-inviting: the exact message stays in
# its inbox record and the watcher's re-ring ladder owns redelivery. The watcher
# re-rings an unacknowledged message while its endpoint remains available,
# escalates after the bounded ladder, and instead routes a positively dead or
# missing endpoint to recovery without typing. `/exit`
# stays an independent typed operation and is never appended to resolve one.
#
# Harness-native slash commands, Codex dollar invocations, explicit backend
# targets, and keys use the typed plane. The line is typed once and Enter is
# retried without retyping until the backend confirms or stays inconclusive.
# For a resolved agy task, a typed text submission requires a proven-empty
# composer. Its typed /exit also requires an owned, live endpoint and
# confirms that it stopped while the recorded spawn generation still matches.
# For an OMP or Hermes typed target, a confirmed idle submit must also start a
# real turn before a bounded deadline. OMP uses the monotonic
# FM_SEND_TURNSTART_TIMEOUT deadline (default 1 second, maximum 3 seconds),
# sampled no more often than FM_SEND_TURNSTART_POLL (default 0.1 second), and
# proves the turn through the existing backend busy reader or advancement of
# the generated OMP turn-start marker after the backend's submit-time baseline.
# Hermes proves it through a newer state/<id>.hermes-started acknowledgement
# from its lifecycle bridge, polled FM_SEND_HERMES_START_POLLS times at
# FM_SEND_HERMES_START_INTERVAL seconds (unset inherits the launch budget,
# default 120 x 0.5 second), so a steer never gets a smaller budget than a
# launch. A confirmed submit with no proof returns `delivered-no-turn` on stderr
# and exits 4. A task-bound target also receives an actionable status event and
# durable watcher wake so supervised recovery starts promptly without an
# automatic terminate or relaunch. Failure to persist either required recovery
# trigger exits 5 as `delivered-no-turn-persistence-failed` after warning that
# delivery already landed and must not be resent. Remote OMP control propagates
# those typed-plane verdicts without redelivery, and reports a canonical inbox
# queue or binding refusal with its own specific non-resend verdict.
# An already-busy OMP pane has no composer exception: a transported Enter with
# no native session receipt is reported as `delivered-no-turn` (exit 4, do not
# resend) exactly like any other unproven submit, so no OMP delivery ever exits
# 0 on rendered composer state alone.
# Submission dispatches through the target's recorded backend; the tmux adapter
# shares its composer/submit core with the away-mode daemon via bin/fm-tmux-lib.sh.
# Tune submit confirmation with FM_SEND_RETRIES (default 3) / FM_SEND_SLEEP
# (0.4).
# Slash commands, and codex `$...` skill invocations resolved through harness
# meta, get a longer pre-Enter settle so completion popups do not swallow Enter.
# Hermes text is typed into its persistent TUI composer and submitted
# through the same structural backend contract as the other pane TUIs. A
# leading `/<skill>` stays a native Hermes skill command when installed in the
# active profile, or becomes a validated Firstmate SKILL.md pointer message.
# The Cloud Devin `/handoff` command stays on the typed plane and is refused
# outright on any non-devin harness - OMP/claude/codex and the rest have no
# /handoff - and refused while the task's recorded worktree carries
# uncommitted secret-looking files, because Cloud Devin receives the crew's
# uncommitted diff (fm_send_devin_handoff_preflight).
#
# From-firstmate marker: when the resolved target is a task selector whose meta
# records kind=secondmate, the text uses the live-charter-compatible
# from-firstmate carrier owned by bin/fm-operational-input.sh so the secondmate
# routes its reply via its status file or a status-pointed doc instead of
# stranding it in chat the main firstmate never reads. A crewmate/scout target,
# an explicit backend-target escape-hatch target, and the --key path are never
# marked - their behavior is unchanged.
# Decision closure (answerer-closes): pass --resolve-key <key> (repeatable,
# before the message) when this send answers an open keyed needs-decision: or
# blocked: record in the target task's state/<id>.status. After inbox enqueue,
# or after confirmed typed submit and any required turn-start verification,
# fm-send itself appends the closing
# "resolved [key=<key>]: answered: <capped excerpt>" line to that status file,
# so the captain-facing OPEN DECISIONS record closes at answer time and never
# depends on the busy worker writing a matching resolved line. The close is a
# LOCAL append for every target kind - crewmate, scout, local secondmate, and
# remote secondmate alike - because the open-decision ledger fm-wake-drain
# folds lives in this home's own state dir (a remote mate's escalations reach
# it through the parent-replies ingest); only the answer message crosses the
# backend or remote transport.
#
# Chat is also a channel that carries keyed captain answers, so the same flag
# feeds bin/fm-captain-hold.sh's one keyed-answer intake for any key that names
# a durable captain-held task on the target task. fm-send maps nothing to a hold and
# closes nothing itself; it hands the intake `<key>\t<answer>\t<label>` exactly
# as every other channel does, and the intake owns what that means. This is what
# lets an answer reach a decision that has already been transferred from the live
# status log to its durable hold, which the status ledger alone can no longer
# close.
#
# Each named key must therefore currently be open in ONE of the two ledgers: open
# in this home's status log per status_open_decisions (bin/fm-classify-lib.sh), or
# an active captain hold for the target task. A key in neither is refused before
# sending, so a mistyped key cannot deliver an answer while silently orphaning the
# decision. A failed or unconfirmed send never closes a key; a
# delivered answer whose closing append fails exits nonzero with the exact
# manual close command, leaving the decision open to re-surface (the safe
# direction). A send without the flag never closes anything: a routine steer,
# working:, or done: event still cannot clear a captain decision. The flag is
# refused with --key, with an explicit backend target (no task ledger in this
# home), and with an empty message.
#
# Parent-owned pending-reply expectation: every newly marked secondmate request
# also receives a privacy-safe correlation id and a durable parent record under
# state/pending-replies/ before delivery (bin/fm-pending-reply-lib.sh). Delivery
# success and reply success are separate facts: an inbox enqueue or successful
# typed submit marks delivery but never resolves the expectation. Set
# FM_PENDING_REPLY_EXISTING_CORR=<id> when
# re-sending a recovery request for an already-open expectation so a second
# record is not created. Direct unmarked captain input never creates one.
# bin/fm-secondmate-restart.sh sets FM_SEND_SECONDMATE_RESTART_PERSIST=1 on its
# persist request only: a remote target's control then receives
# `send <id> <message> restart-persist`, the one request its OMP binding may bind
# to an update-explained prior extension closure
# (bin/fm-remote-secondmate-control.sh owns that rule). Local targets ignore it.
#
# After a successful typed submit fm-send pauses FM_SEND_SETTLE seconds (default 1,
# 0 disables) before returning: submit confirmation only proves the text was
# accepted, but the harness needs a beat to spin up the turn before its busy
# footer appears, so an immediate peek would otherwise see the stale idle pane.
# The pause is fm-send-only; the shared submit core (used by the away-mode daemon,
# which only needs "submitted") does not pay it, and the --key path is unaffected.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# Fail closed before any fleet mutation: a no-mistakes gate agent must never steer
# a crewmate (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent

if [ -z "${FM_HOME+x}" ] || [ -z "${FM_HOME:-}" ]; then
  echo "error: FM_HOME is not set; fm-send refuses to resolve targets without an explicit firstmate home" >&2
  exit 1
fi

STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
if [ ! -d "$FM_HOME" ]; then
  echo "error: FM_HOME '$FM_HOME' is not a directory; fm-send cannot resolve this home's state" >&2
  exit 1
fi
if [ ! -d "$STATE" ]; then
  echo "error: state dir '$STATE' is missing; fm-send cannot resolve targets for FM_HOME '$FM_HOME'" >&2
  exit 1
fi

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-compute-lib.sh
. "$SCRIPT_DIR/fm-compute-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"

COMPUTE_DELIVERY_LOCK=
HERMES_DELIVERY_LOCK=
TARGET_OMP_TURNSTART_REFERENCE=
TARGET_HERMES_START_REFERENCE=
INBOX_META_LOCK=
INBOX_META_LOCK_HELD=0
ECHO_BASELINE_LOCK=
release_compute_delivery_lock() {
  [ -n "$COMPUTE_DELIVERY_LOCK" ] || return 0
  fm_lock_release "$COMPUTE_DELIVERY_LOCK"
  COMPUTE_DELIVERY_LOCK=
}
fm_send_cleanup() {
  release_compute_delivery_lock
  if [ "$INBOX_META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$INBOX_META_LOCK" || true
    INBOX_META_LOCK_HELD=0
  fi
  if [ -n "$HERMES_DELIVERY_LOCK" ]; then
    fm_lock_release "$HERMES_DELIVERY_LOCK"
    HERMES_DELIVERY_LOCK=
  fi
  [ -z "$TARGET_OMP_TURNSTART_REFERENCE" ] || rm -f -- "$TARGET_OMP_TURNSTART_REFERENCE"
  [ -z "$TARGET_HERMES_START_REFERENCE" ] || rm -f -- "$TARGET_HERMES_START_REFERENCE"
  # Release the supervision lease-command lock retained by a successful steer
  # guard (idempotent; a no-op when no guard retained it).
  if declare -F fm_lease_guard_release >/dev/null 2>&1; then
    fm_lease_guard_release || true
  fi
  [ -z "$ECHO_BASELINE_LOCK" ] || fm_lock_release "$ECHO_BASELINE_LOCK"
}
trap fm_send_cleanup EXIT
# Answer notes use the same bounded status-line shape as the OPEN DECISIONS
# renderer without adding a second shared helper to this fork.
fm_send_resolved_line() {  # <key> <note>
  local key=$1 note=$2 prefix suffix=' [truncated]' max=220 keep
  case "$note" in
    pending-reply-resolved:*) prefix="resolved [key=$key]: " ;;
    *) prefix="resolved [key=$key]: answered: " ;;
  esac
  keep=$((max - ${#prefix}))
  [ "$keep" -ge 0 ] || keep=0
  if [ "${#note}" -gt "$keep" ]; then
    if [ "$keep" -ge "${#suffix}" ]; then
      note="${note:0:$((keep - ${#suffix}))}$suffix"
    else
      note=
    fi
  fi
  FM_SEND_RESOLVED_LINE="$prefix$note"
}

fm_send_resolve_close_note() {  # <key> <excerpt>
  local owned
  if owned=$(fm_pending_reply_close_note_for_key "$1" "$RESOLVE_TASK_ID" operator-resolve-key "$2"); then
    printf '%s' "$owned"
  else
    printf '%s' "$2"
  fi
}

FM_GUARD_CONTINUE_LINE='This is a supervision warning only; the requested message WILL still be sent.' "$SCRIPT_DIR/fm-guard.sh" || true

fm_send_id_from_meta() {  # <meta-file>
  local base
  base=${1##*/}
  printf '%s' "${base%.meta}"
}

fm_send_record_interrupt() {  # <key>
  local key=$1 id gen
  case "$TARGET_HARNESS:$key" in
    claude*:Escape|hermes:C-c) ;;
    *) return 0 ;;
  esac
  [ -n "$TARGET_META" ] || return 0
  id=$(fm_send_id_from_meta "$TARGET_META")
  [ -f "$STATE/$id.busy-gen" ] || return 0
  gen=$(fm_meta_get "$TARGET_META" busy_gen)
  if [ -n "$gen" ]; then
    "$FM_ROOT/bin/fm-busy-event.sh" apply "$STATE" "$id" idle \
      --gen "$gen" --source fm-interrupt --event interrupt
  else
    "$FM_ROOT/bin/fm-busy-event.sh" apply "$STATE" "$id" idle \
      --current-gen --source fm-interrupt --event interrupt
  fi || {
    echo "error: key '$key' reached $T, but the $TARGET_HARNESS interrupt state could not be recorded for $id" >&2
    return 1
  }
}

fm_send_meta_for_key_value() {  # <state-dir> <key> <value>
  local state=$1 key=$2 value=$3 meta got
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    got=$(fm_meta_get "$meta" "$key")
    [ "$got" = "$value" ] || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}

fm_send_count_colons() {  # <string>
  local s=$1 no_colons
  no_colons=${s//:/}
  printf '%s' $(( ${#s} - ${#no_colons} ))
}

fm_send_validate_turnstart_config() {
  FM_SEND_TURNSTART_TIMEOUT_VALUE=${FM_SEND_TURNSTART_TIMEOUT:-1}
  FM_SEND_TURNSTART_POLL_VALUE=${FM_SEND_TURNSTART_POLL:-0.1}
  if ! awk -v timeout="$FM_SEND_TURNSTART_TIMEOUT_VALUE" \
    -v poll="$FM_SEND_TURNSTART_POLL_VALUE" \
    'BEGIN {
      number = "^([0-9]+([.][0-9]*)?|[.][0-9]+)$"
      exit !(timeout ~ number && poll ~ number && timeout >= 0.1 && timeout <= 3 && poll >= 0.02 && poll <= timeout)
    }'; then
    echo "error: FM_SEND_TURNSTART_TIMEOUT must be 0.1..3 seconds and FM_SEND_TURNSTART_POLL must be 0.02..timeout" >&2
    return 1
  fi
  if [ "$TARGET_BACKEND" != remote ] && ! fm_send_monotonic_now >/dev/null; then
    echo "error: Perl Time::HiRes cannot provide the OMP turn-start monotonic clock" >&2
    return 1
  fi
}

fm_send_monotonic_now() {
  local now
  now=$(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC \
    -e 'printf "%.6f", clock_gettime(CLOCK_MONOTONIC)' 2>/dev/null) \
    || return 1
  case "$now" in ''|*[!0-9.]*) return 1 ;; esac
  printf '%s' "$now"
}

fm_send_omp_is_busy() {
  case "$TARGET_BACKEND" in
    herdr)
      [ "$(fm_backend_busy_state herdr "$T")" = busy ]
      ;;
    tmux)
      fm_backend_source tmux || return 1
      fm_pane_is_busy "$T" omp
      ;;
    *)
      return 1
      ;;
  esac
}

fm_send_wait_for_omp_turn_start() {
  local now deadline remaining interval signal
  [ "$TARGET_BACKEND" != remote ] || return 0
  now=$(fm_send_monotonic_now) || return 1
  deadline=$(awk -v now="$now" -v timeout="$FM_SEND_TURNSTART_TIMEOUT_VALUE" \
    'BEGIN { printf "%.6f", now + timeout }')
  while remaining=$(fm_send_monotonic_now) \
    && remaining=$(awk -v now="$remaining" -v deadline="$deadline" \
      'BEGIN { remaining = deadline - now; if (remaining <= 0) exit 1; printf "%.6f", remaining }'); do
    signal=0
    fm_send_omp_is_busy && signal=1
    if [ -n "$TARGET_OMP_TURNSTART_MARKER" ] \
      && [ -n "$TARGET_OMP_TURNSTART_REFERENCE" ] \
      && [ "$TARGET_OMP_TURNSTART_MARKER" -nt "$TARGET_OMP_TURNSTART_REFERENCE" ]; then
      signal=1
    fi
    now=$(fm_send_monotonic_now) || return 1
    if [ "$signal" -eq 1 ] \
      && awk -v now="$now" -v deadline="$deadline" 'BEGIN { exit !(now <= deadline) }'; then
      return 0
    fi
    remaining=$(awk -v now="$now" -v deadline="$deadline" \
      'BEGIN { remaining = deadline - now; if (remaining <= 0) exit 1; printf "%.6f", remaining }') \
      || break
    interval=$(awk -v remaining="$remaining" -v poll="$FM_SEND_TURNSTART_POLL_VALUE" \
      'BEGIN { if (poll < remaining) remaining = poll; printf "%.6f", remaining }')
    sleep "$interval"
  done
  return 1
}

fm_send_prepare_omp_turnstart_reference() {
  TARGET_OMP_TURNSTART_MARKER=
  [ -n "$TARGET_TASK_ID" ] || return 0
  TARGET_OMP_TURNSTART_MARKER="$STATE/$TARGET_TASK_ID.omp-started"
  if [ -L "$TARGET_OMP_TURNSTART_MARKER" ] \
    || { [ -e "$TARGET_OMP_TURNSTART_MARKER" ] && [ ! -f "$TARGET_OMP_TURNSTART_MARKER" ]; }; then
    TARGET_OMP_TURNSTART_MARKER=
  fi
  TARGET_OMP_TURNSTART_REFERENCE=$(mktemp "${TMPDIR:-/tmp}/fm-send-turnstart.XXXXXXXX") || {
    echo "error: cannot create OMP turn-start activity reference" >&2
    return 1
  }
}

fm_send_setup_omp_turnstart() {
  fm_send_validate_turnstart_config || return 1
  fm_send_prepare_omp_turnstart_reference
}

fm_send_record_delivered_no_turn() {
  local status_file line wake_key failed=0
  [ -n "$TARGET_TASK_ID" ] || {
    echo "error: delivered-no-turn has no task-bound status ledger; supervised recovery must be started manually" >&2
    return 1
  }
  status_file="$STATE/$TARGET_TASK_ID.status"
  wake_key="$TARGET_TASK_ID.status"
  case "$TARGET_HARNESS" in
    hermes) line='failed: delivered-no-turn: confirmed Hermes TUI submit did not start a turn; do not resend; supervised recovery must preserve the persistent session' ;;
    *) line='failed: delivered-no-turn: confirmed OMP steer did not start a turn; do not resend; supervised recovery must preserve the existing worktree' ;;
  esac
  if [ -L "$status_file" ] || { [ -e "$status_file" ] && [ ! -f "$status_file" ]; }; then
    echo "error: delivered-no-turn refuses a non-ordinary recovery marker at $status_file" >&2
    failed=1
  elif ! printf '%s\n' "$line" >> "$status_file"; then
    echo "error: delivered-no-turn could not append its recovery marker to $status_file" >&2
    failed=1
  fi
  # Recovery persistence must stay within the caller's delivery bound.  A
  # blocked queue lock is reported as persistence failure instead of spending
  # the entire post-submit window retrying a lock that cannot be acquired.
  if ! fm_wake_append signal "$wake_key" "delivered-no-turn: $TARGET_TASK_ID" 1; then
    echo "error: delivered-no-turn could not enqueue its watcher wake for $TARGET_TASK_ID" >&2
    failed=1
  fi
  [ "$failed" -eq 0 ]
}

# Cloud Devin /handoff ships the crew worktree's uncommitted state to a cloud
# session, so the typed send is refused while that worktree carries
# uncommitted secret-looking files; the captain must stash or commit them
# first. The scan covers the uncommitted set git reports - staged and unstaged
# tracked changes plus untracked files that are not gitignored - and every
# failure direction is a refusal because an unchecked diff must never ship.
fm_send_devin_handoff_preflight() {
  local wt paths hits
  [ -n "$TARGET_META" ] || {
    echo "error: /handoff requires a task-bound target with recorded metadata" >&2
    return 1
  }
  wt=$(fm_meta_get "$TARGET_META" worktree)
  case "$wt" in
    /*) ;;
    *)
      echo "error: /handoff cannot verify the crew worktree (recorded worktree='$wt'); refusing the Cloud Devin handoff" >&2
      return 1
      ;;
  esac
  [ -d "$wt" ] && [ ! -L "$wt" ] || {
    echo "error: /handoff cannot scan recorded worktree '$wt' (missing or unsafe); refusing" >&2
    return 1
  }
  paths=$(git -C "$wt" status --porcelain=v1 --untracked-files=all 2>/dev/null) || {
    echo "error: /handoff could not scan '$wt' for uncommitted secret files; refusing" >&2
    return 1
  }
  [ -n "$paths" ] || return 0
  hits=$(printf '%s\n' "$paths" \
    | sed 's/^...//; s/.* -> //; s/^"//; s/"$//' \
    | grep -iE '(^|/)\.env([./]|$)|(^|/)\.envrc$|(^|/)secrets?([./]|$)|credential|(^|/)id_(rsa|dsa|ecdsa|ed25519)(\.|$)|\.(pem|key|p12|pfx|jks|keystore|kdbx|ppk|gpg)$|(^|/)\.(netrc|npmrc|pypirc|dockercfg|git-credentials|pgpass|my\.cnf|s3cfg|boto)$|(^|/)\.docker/config\.json$|(^|/)\.aws/credentials$|(^|/)\.ssh/|service[-_]?account[^/]*\.json$' \
    | grep -vE '\.pub$' \
    | sort -u || true)
  [ -z "$hits" ] && return 0
  echo "error: refusing /handoff: worktree $wt has uncommitted secret-looking files that would ship in the Cloud Devin diff:" >&2
  printf '%s\n' "$hits" | sed 's/^/  /' >&2
  echo "error: stash or commit those files first, then resend /handoff" >&2
  return 1
}

fm_send_resolve_target() {  # <raw-target>
  local raw=$1 meta pane_meta target backend assumed colons id session hint

  RESOLVED_TARGET=""
  TARGET_BACKEND=""
  TARGET_HARNESS=""
  EXPECTED_LABEL=""
  TARGET_META=""
  TARGET_SELECTOR=""
  TARGET_REMOTE_ID=""
  TARGET_REMOTE_HOST=""
  TARGET_REMOTE_ROOT=""
  RESOLUTION_TRIED=""

  meta=$(fm_backend_meta_for_selector "$raw" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    if [ -n "$(fm_meta_get "$meta" remote_host)" ]; then
      id=$(fm_send_id_from_meta "$meta")
      RESOLVED_TARGET="remote:$id"
      TARGET_BACKEND=remote
      TARGET_META=$meta
      TARGET_HARNESS=$(fm_meta_get "$meta" harness)
      EXPECTED_LABEL="fm-$id"
      TARGET_SELECTOR=1
      TARGET_REMOTE_ID=$id
      TARGET_REMOTE_HOST=$(fm_meta_get "$meta" remote_host)
      TARGET_REMOTE_ROOT=$(fm_meta_get "$meta" remote_root)
      RESOLUTION_TRIED="meta=$meta; placement=remote"
      return 0
    fi
    RESOLUTION_TRIED="meta=$meta; backend=from-meta"
    target=$(fm_backend_target_of_meta "$meta")
    if [ -z "$target" ]; then
      echo "error: no backend target recorded in $meta (tried $RESOLUTION_TRIED)" >&2
      return 1
    fi
    backend=$(fm_backend_of_meta "$meta")
    RESOLVED_TARGET=$target
    TARGET_BACKEND=$backend
    TARGET_META=$meta
    TARGET_HARNESS=$(fm_meta_get "$meta" harness)
    EXPECTED_LABEL=$(fm_backend_expected_label_of_selector "$raw" "$STATE")
    TARGET_SELECTOR=1
    return 0
  fi

  case "$raw" in
    fm-*:*)
      # A named Herdr session may itself begin with "fm-". Keep that explicit
      # session:pane target on the validated backend-target path below rather
      # than mistaking it for an unresolved task selector.
      ;;
    fm-*)
      RESOLUTION_TRIED="meta=$STATE/$raw.meta; legacy-meta=$STATE/${raw#fm-}.meta; backend=none"
      echo "error: no metadata for $raw in $STATE (tried $RESOLUTION_TRIED); pass a well-formed explicit backend target only when targeting outside this firstmate home" >&2
      return 1
      ;;
  esac

  pane_meta=$(fm_send_meta_for_key_value "$STATE" herdr_pane_id "$raw" 2>/dev/null || true)
  if [ -n "$pane_meta" ]; then
    session=$(fm_meta_get "$pane_meta" herdr_session)
    hint="${session:-<herdr-session>}:$raw"
    id=$(fm_send_id_from_meta "$pane_meta")
    echo "error: target '$raw' matches herdr_pane_id in $pane_meta but is missing its herdr session prefix; expected <herdr-session>:<pane-id> such as '$hint' or use 'fm-$id' (tried meta=$STATE/$raw.meta; backend=herdr)" >&2
    return 1
  fi

  meta=$(fm_backend_meta_for_window "$raw" "$STATE" 2>/dev/null || true)
  if [ -n "$meta" ]; then
    target=$(fm_backend_target_of_meta "$meta")
    if [ -z "$target" ]; then
      echo "error: no backend target recorded in $meta (tried explicit target '$raw' via recorded window/terminal; backend=from-meta)" >&2
      return 1
    fi
    RESOLVED_TARGET=$target

    TARGET_BACKEND=$(fm_backend_of_meta "$meta")
    TARGET_META=$meta
    TARGET_HARNESS=$(fm_meta_get "$meta" harness)
    RESOLUTION_TRIED="explicit target '$raw' matched $meta; backend=$TARGET_BACKEND"
    return 0
  fi

  case "$raw" in
    *:*)
      colons=$(fm_send_count_colons "$raw")
      if [ "$colons" -ge 2 ]; then
        assumed=herdr
      else
        assumed=tmux
      fi
      if ! fm_backend_target_exists "$assumed" "$raw"; then
        echo "error: explicit target '$raw' is not a live $assumed endpoint (tried meta=$STATE/$raw.meta; metadata window/terminal lookup; backend=$assumed). Use fm-<id> for a recorded task/lane, or pass a target whose backend endpoint can be verified." >&2
        return 1
      fi
      RESOLVED_TARGET=$raw
      TARGET_BACKEND=$assumed
      RESOLUTION_TRIED="meta=$STATE/$raw.meta; metadata window/terminal lookup; backend=$assumed; endpoint=verified"
      return 0
      ;;
  esac

  echo "error: target '$raw' is not resolvable (tried meta=$STATE/$raw.meta; metadata window/terminal lookup; backend=none). Use fm-$raw for a recorded task/lane, or pass a well-formed explicit backend target such as session:window." >&2
  return 1
}

RAW_TARGET=$1
fm_send_resolve_target "$RAW_TARGET" || exit 1
T=$RESOLVED_TARGET
shift

# Supervision lease guard: a steer is overlap territory between the two
# supervision actors, so refuse while the OTHER actor holds this task's live
# lease. A home with no supervision branch has no lease files and passes
# untouched; fm_send_cleanup releases a retained guard (contract:
# bin/fm-lease-lib.sh).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
if [ -n "$TARGET_META" ]; then
  LEASE_GUARD_TASK=$(fm_send_id_from_meta "$TARGET_META")
  if [ -n "$LEASE_GUARD_TASK" ]; then
    fm_lease_guard "$LEASE_GUARD_TASK" "steer (fm-send)"
  fi
fi
# Collect --resolve-key flags (answerer-closes; see the header contract). They
# must precede --key or the message text; everything after the last flag is the
# message exactly as before, so ordinary sends are byte-identical.
RESOLVE_KEYS=
RECONCILE_DELIVERY_ID=
fm_send_add_resolve_key() {  # <key>
  local k=$1
  case "$k" in
    ''|*[!A-Za-z0-9._-]*)
      echo "error: --resolve-key '$k' is not a valid decision key (allowed: A-Z a-z 0-9 . _ -)" >&2
      return 1
      ;;
  esac
  case " $RESOLVE_KEYS " in
    *" $k "*)
      echo "error: duplicate --resolve-key '$k'" >&2
      return 1
      ;;
  esac
  RESOLVE_KEYS="${RESOLVE_KEYS}${RESOLVE_KEYS:+ }$k"
}
while :; do
  case "${1:-}" in
    --reconcile-delivery)
      [ "${FM_SEND_RECONCILE_AUTH:-0}" = 1 ] || { echo "error: reconcile-delivery is reserved for reconciliation" >&2; exit 1; }
      [ $# -ge 2 ] || { echo "error: --reconcile-delivery requires a delivery id" >&2; exit 1; }
      RECONCILE_DELIVERY_ID=$2
      shift 2
      ;;
    --resolve-key)
      [ $# -ge 2 ] || { echo "error: --resolve-key requires a key" >&2; exit 1; }
      fm_send_add_resolve_key "$2" || exit 1
      shift 2
      ;;
    --resolve-key=*)
      fm_send_add_resolve_key "${1#--resolve-key=}" || exit 1
      shift
      ;;
    *) break ;;
  esac
done

# /handoff is the on-demand Cloud Devin handoff command for a live
# harness=devin crew, sent only on an explicit current captain request. The
# refusal runs before any delivery machinery: /handoff is never a dispatch
# lane and must never be typed at any other harness - OMP/claude/codex and the
# rest have no /handoff - and an unverifiable target cannot prove it is a
# Devin pane.
FM_SEND_IS_HANDOFF=0
if [ "${1:-}" != "--key" ]; then
  case "$*" in
    /handoff|/handoff[[:space:]]*)
      FM_SEND_IS_HANDOFF=1
      if [ "$TARGET_HARNESS" != devin ]; then
        echo "error: /handoff is a Cloud Devin handoff for a live harness=devin crew only; refusing to send it to target $RAW_TARGET (harness=${TARGET_HARNESS:-unknown})" >&2
        exit 1
      fi
      if [ "$TARGET_BACKEND" = remote ]; then
        echo "error: /handoff is only allowed for a local Devin CLI crew; refusing remote target $RAW_TARGET" >&2
        exit 1
      fi
      target_kind=$(fm_meta_get "$TARGET_META" kind)
      case "$target_kind" in
        ship|scout) ;;
        *)
          echo "error: /handoff is only allowed for ship or scout Devin CLI crews; refusing target $RAW_TARGET (kind=${target_kind:-unknown})" >&2
          exit 1
          ;;
      esac
      fm_send_devin_handoff_preflight || exit 1
      ;;
  esac
fi

if [ "$TARGET_BACKEND" != remote ]; then
  fm_backend_validate "$TARGET_BACKEND" || exit 1
fi

if [ "$TARGET_BACKEND" = remote ] && fm_compute_is_managed "$DATA" "$TARGET_REMOTE_ID"; then
  COMPUTE_DELIVERY_LOCK=$(secondmate_handoff_lock_path "$STATE" "$TARGET_REMOTE_ID")
  fm_lock_acquire_wait "$COMPUTE_DELIVERY_LOCK" \
    || { echo "error: cannot lock delivery to compute-managed secondmate $TARGET_REMOTE_ID" >&2; exit 1; }
fi

# Wake-before-deliver: a scale-to-zero compute route has no host until its
# provider brings one back. The wake is idempotent, takes its own
# per-secondmate lifecycle lock, and happens strictly BEFORE anything is
# delivered, so retrying it can never duplicate a request. Once delivery starts,
# the existing unknown-completion contract below is untouched: an SSH status of
# 255 still means unknown completion with no retry and no failover.
if [ "$TARGET_BACKEND" = remote ] && fm_compute_is_dormant "$DATA" "$TARGET_REMOTE_ID"; then
  if ! wake_out=$("$SCRIPT_DIR/fm-compute-wake.sh" "$TARGET_REMOTE_ID" 2>&1); then
    [ -z "$wake_out" ] || printf '%s\n' "$wake_out" >&2
    echo "error: remote secondmate $TARGET_REMOTE_ID could not be woken on its compute provider; nothing was delivered" >&2
    exit 1
  fi
fi

# Restore-before-deliver: a compute stop does not keep the second-mate agent,
# so a woken route can come back on a replaced machine whose Herdr endpoint is
# gone even though the host is reachable. Delivery must restore the agent
# (readiness, launch, retained-session bind) before anything is sent. The
# restore goes through the ordinary secondmate launch, which is idempotent on
# a live endpoint, re-runs the readiness gate on the possibly replaced
# machine, and rebinds on the retained session; it needs the delivery lock
# free, so the lock is released for the respawn and taken again afterwards.
if [ "$TARGET_BACKEND" = remote ] && fm_compute_is_managed "$DATA" "$TARGET_REMOTE_ID"; then
  remote_agent_state=
  remote_state_rc=0
  remote_agent_state=$("$SCRIPT_DIR/fm-on.sh" "$TARGET_REMOTE_ID" \
    fm-remote-secondmate-control.sh state "$TARGET_REMOTE_ID" < /dev/null 2>&1) \
    || remote_state_rc=$?
  if [ "$remote_state_rc" -ne 0 ] || [ "$remote_agent_state" != alive ]; then
    release_compute_delivery_lock
    restore_rc=0
    if restore_out=$("$SCRIPT_DIR/fm-spawn.sh" "$TARGET_REMOTE_ID" --secondmate 2>&1); then
      :
    else
      restore_rc=$?
    fi
    if [ "$restore_rc" -ne 0 ]; then
      [ -z "$restore_out" ] || printf '%s\n' "$restore_out" >&2
      if [ "$restore_rc" -eq 255 ]; then
        echo "error: remote secondmate $TARGET_REMOTE_ID restoration is unknown; nothing was delivered and same-host reconciliation is required - do not resend" >&2
      else
        echo "error: remote secondmate $TARGET_REMOTE_ID could not be restored after compute wake (remote agent state=${remote_agent_state:-unreachable}); nothing was delivered" >&2
      fi
      exit 1
    fi
    # A concurrent sleep could have run while the delivery lock was released
    # for the respawn, so re-take the lock and re-prove the host and endpoint
    # before anything is delivered.
    COMPUTE_DELIVERY_LOCK=$(secondmate_handoff_lock_path "$STATE" "$TARGET_REMOTE_ID")
    fm_lock_acquire_wait "$COMPUTE_DELIVERY_LOCK" \
      || { echo "error: cannot re-lock delivery to compute-managed secondmate $TARGET_REMOTE_ID after restoration" >&2; exit 1; }
    if fm_compute_is_dormant "$DATA" "$TARGET_REMOTE_ID"; then
      if ! wake_out=$("$SCRIPT_DIR/fm-compute-wake.sh" "$TARGET_REMOTE_ID" 2>&1); then
        [ -z "$wake_out" ] || printf '%s\n' "$wake_out" >&2
        echo "error: remote secondmate $TARGET_REMOTE_ID could not be woken after its agent was restored; nothing was delivered" >&2
        exit 1
      fi
    fi
    remote_agent_state=$("$SCRIPT_DIR/fm-on.sh" "$TARGET_REMOTE_ID" \
      fm-remote-secondmate-control.sh state "$TARGET_REMOTE_ID" < /dev/null 2>&1) \
      || remote_agent_state=
    if [ "$remote_agent_state" != alive ]; then
      echo "error: remote secondmate $TARGET_REMOTE_ID was restored but its endpoint reports state=${remote_agent_state:-unreachable}; nothing was delivered - do not resend" >&2
      exit 1
    fi
  fi
  TARGET_HARNESS=$(fm_meta_get "$TARGET_META" harness)
fi

TARGET_OMP_BUN=
TARGET_OMP_BIN=

# Classify a from-firstmate -> secondmate request. Only a task selector resolved
# through this home's meta whose authoritative kind is secondmate is marked: the
# secondmate then routes its reply via the status path (see fm-marker-lib.sh).
# An explicit backend target (the escape hatch for endpoints outside this home)
# and any crewmate/scout target are left unmarked, and so is the --key path.
MARK_FROM_FIRSTMATE=0
PENDING_REPLY_CORR=
PENDING_REPLY_CREATED=0
TARGET_TASK_ID=
TARGET_BUSY_GEN=
TARGET_ENDPOINT_TASK_ID=
PRESERVE_INBOUND_FROM_FIRSTMATE=${FM_SEND_PRESERVE_INBOUND_FROM_FIRSTMATE:-0}
case "$PRESERVE_INBOUND_FROM_FIRSTMATE" in
  0|1) ;;
  *)
    echo "error: FM_SEND_PRESERVE_INBOUND_FROM_FIRSTMATE must be 0 or 1" >&2
    exit 1
    ;;
esac
if [ -n "$TARGET_META" ]; then
  TARGET_TASK_ID=$(fm_send_id_from_meta "$TARGET_META")
  TARGET_BUSY_GEN=$(fm_meta_get "$TARGET_META" busy_gen)
  TARGET_ENDPOINT_TASK_ID=$(fm_meta_get "$TARGET_META" endpoint_task_id)
  if [ -n "$TARGET_SELECTOR" ] && [ "$(fm_meta_get "$TARGET_META" kind)" = secondmate ]; then
    MARK_FROM_FIRSTMATE=1
  fi
fi
# Validate the answerer-closes request before any durable mutation or send: the
# target must have a task ledger in THIS home, the send must carry an answer
# message, and every named key must be open right now in that ledger per the
# ONE authoritative fold (status_open_decisions). Refusing here, before the
# send, is what keeps a mistyped key loud instead of delivering an answer that
# silently leaves its decision open.
RESOLVE_STATUS_FILE=
# Which ledger each answered key belongs to. A key still open in the status log
# is owned by the status log: fm-captain-hold's `complete` closes that live copy
# at the moment it transfers a decision to its durable hold, so "still open in
# status" and "already a hold" are the two sides of one transfer, never both at
# once. Checking the hold only for keys the status log no longer owns also keeps
# the common path free of any backlog read.
RESOLVE_STATUS_KEYS=
RESOLVE_HOLD_KEYS=

# Resolve a --resolve-key key that the status log no longer owns to the
# captain-held task that carries it: the key as a task id itself (the collapsed
# identity - a captain call IS a task held for the captain), then the legacy
# derived `<task>-decision-<key>` identity for pre-collapse rows. Answerable
# means not closed and still carrying the captain-hold annotations tasks-axi
# preserves even past a hold-until date.
fm_send_hold_resolved_id() {  # <task-id> <decision-key>
  local show id state hold_kind
  command -v tasks-axi >/dev/null 2>&1 || return 1
  for id in "$2" "$1-decision-$2"; do
    show=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE='' "$SCRIPT_DIR/fm-tasks-axi.sh" show "$id" --full 2>/dev/null) || continue
    state=$(printf '%s\n' "$show" | sed -n 's/^  state: //p' | head -1)
    hold_kind=$(printf '%s\n' "$show" | sed -n 's/^  hold_kind: //p' | head -1)
    [ "$state" != "done" ] || continue
    [ "$hold_kind" = captain ] || continue
    printf '%s\n' "$id"
    return 0
  done
  return 1
}

if [ -n "$RESOLVE_KEYS" ]; then
  if [ -z "$TARGET_SELECTOR" ] || [ -z "$TARGET_META" ]; then
    echo "error: --resolve-key needs a task selector resolved through this home's metadata; an explicit backend target has no decision ledger here" >&2
    exit 1
  fi
  if [ "${1:-}" = "--key" ]; then
    echo "error: --resolve-key cannot accompany --key; answering a decision requires a text answer" >&2
    exit 1
  fi
  if [ -z "$*" ]; then
    echo "error: --resolve-key requires a nonempty answer message" >&2
    exit 1
  fi
  RESOLVE_TASK_ID=$(fm_send_id_from_meta "$TARGET_META")
  RESOLVE_STATUS_FILE="$STATE/$RESOLVE_TASK_ID.status"
  resolve_open_set=$(status_open_decisions "$RESOLVE_STATUS_FILE")
  for k in $RESOLVE_KEYS; do
    case "$resolve_open_set" in
      "$k"$'\t'*|*$'\n'"$k"$'\t'*)
        RESOLVE_STATUS_KEYS="${RESOLVE_STATUS_KEYS}${RESOLVE_STATUS_KEYS:+ }$k"
        continue
        ;;
    esac
    # Not open in the status log. A decision already transferred to its durable
    # captain-held task is exactly this case, and it is answerable - just
    # through the other ledger - so check there before refusing.
    if resolved_hold_id=$(fm_send_hold_resolved_id "$RESOLVE_TASK_ID" "$k"); then
      RESOLVE_HOLD_KEYS="${RESOLVE_HOLD_KEYS}${RESOLVE_HOLD_KEYS:+ }$resolved_hold_id"
      continue
    fi
    echo "error: --resolve-key '$k': no open decision or blocker with that key in $RESOLVE_STATUS_FILE, and no captain-held task '$k' or '$RESOLVE_TASK_ID-decision-$k' still open (already closed or mistyped). Re-check the OPEN DECISIONS listing, then resend without that key or with the right one; nothing was sent." >&2
    exit 1
  done
fi
# Feed the answered captain-held tasks to the ONE keyed-answer intake, as keyed
# lines, exactly the way every other channel does. fm-send decides nothing here:
# it does not build a decision record or choose a close path; the keys were
# already resolved to task ids above, so the intake needs no legacy origin.
fm_send_feed_resolved_holds() {  # <answer-text>
  local note=$1 k lines=''
  [ -n "$RESOLVE_HOLD_KEYS" ] || return 0
  note=$(printf '%s' "$note" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177')
  for k in $RESOLVE_HOLD_KEYS; do
    lines="${lines}${k}"$'\t'"${note}"$'\t'$'\n'
  done
  if ! printf '%s' "$lines" | "$SCRIPT_DIR/fm-captain-hold.sh" answers \
    --source "a firstmate answer sent to $RESOLVE_TASK_ID" --no-steer >/dev/null 2>&1; then
    echo "error: the answer was delivered to $T, but this captain-held task could not be closed: ${RESOLVE_HOLD_KEYS}. Close it with fm-captain-hold.sh answer - do not resend the answer." >&2
    return 1
  fi
}

# Close each answered decision in this home's ledger, only after delivery is
# fully confirmed: the status-log keys by appending their resolved lines, then
# the hold keys through the keyed-answer intake above. An append failure exits
# nonzero with the manual close command; the decision then stays open and
# re-surfaces, never silently lost.
fm_send_close_resolved_keys() {  # <answer-text>
  local note=$1 k close_note quoted_line quoted_status failed=0 still
  note=$(printf '%s' "$note" | tr '\n\r\t' '   ' | LC_ALL=C tr -d '\000-\037\177')
  for k in $RESOLVE_STATUS_KEYS; do
    close_note=$(fm_send_resolve_close_note "$k" "$note")
    fm_send_resolved_line "$k" "$close_note"
    if ! printf '%s\n' "$FM_SEND_RESOLVED_LINE" >> "$RESOLVE_STATUS_FILE"; then
      printf -v quoted_line '%q' "$FM_SEND_RESOLVED_LINE"
      printf -v quoted_status '%q' "$RESOLVE_STATUS_FILE"
      echo "error: the answer was delivered to $T, but decision key '$k' could not be closed in $RESOLVE_STATUS_FILE." >&2
      printf '%s\n' "manual close: printf '%s\\n' $quoted_line >> $quoted_status" >&2
      failed=1
    else
      printf -v quoted_line '%q' "$FM_SEND_RESOLVED_LINE"
      printf -v quoted_status '%q' "$RESOLVE_STATUS_FILE"
      still=$(status_open_decisions "$RESOLVE_STATUS_FILE")
      case "$still" in
        "$k"$'\t'*|*$'\n'"$k"$'\t'*)
          printf '%s\n' "error: the answer was delivered to $T, but decision key '$k' is still open in $RESOLVE_STATUS_FILE; close it manually with: printf '%s\\n' $quoted_line >> $quoted_status - do not resend the answer." >&2
          failed=1
          ;;
      esac
    fi
  done
  if [ "$failed" -ne 0 ]; then
    echo "error: close every listed key manually; do not resend the answer." >&2
    return 1
  fi
  fm_send_feed_resolved_holds "$1"
}

fm_send_hermes_skill_resolution() {  # <hermes-home> <skill>
  local hermes_home=$1 skill=$2 candidate resolved
  candidate="$hermes_home/skills/$skill/SKILL.md"
  if [ -f "$candidate" ]; then
    printf 'native\t%s' "$skill"
    return 0
  fi
  for candidate in \
    "${HOME:-}/.agents/skills/$skill/SKILL.md" \
    "${HOME:-}/.codex/skills/$skill/SKILL.md" \
    "$FM_ROOT/.agents/skills/$skill/SKILL.md"; do
    [ -f "$candidate" ] || continue
    resolved=$(cd "$(dirname "$candidate")" 2>/dev/null && pwd -P) || resolved=
    [ -z "$resolved" ] || resolved="$resolved/$(basename "$candidate")"
    [ -n "$resolved" ] && [ -f "$resolved" ] && [ ! -L "$resolved" ] || continue
    printf 'pointer\t%s' "$resolved"
    return 0
  done
  return 1
}

fm_send_prepare_hermes_message() {  # <message>
  local message=$1 hermes_home command_word skill rest
  local skill_resolution skill_mode skill_value
  [ -n "$TARGET_META" ] && [ -f "$TARGET_META" ] && [ ! -L "$TARGET_META" ] || {
    echo "error: Hermes TUI steering requires task-bound metadata" >&2
    return 1
  }
  fm_backend_hermes_session_ready "$TARGET_META" || {
    echo "error: Hermes target '$RAW_TARGET' has no valid task-bound session" >&2
    return 1
  }
  hermes_home=$(fm_meta_get "$TARGET_META" hermes_home)
  case "$hermes_home" in /*) ;; *) echo "error: Hermes metadata has no absolute profile home" >&2; return 1 ;; esac
  [ -d "$hermes_home" ] && [ ! -L "$hermes_home" ] || {
    echo "error: recorded Hermes profile home is unavailable or unsafe: $hermes_home" >&2
    return 1
  }
  FM_SEND_HERMES_MESSAGE=$message
  case "$message" in
    /exit) ;;
    /*)
      command_word=${message%% *}
      skill=${command_word#/}
      case "$skill" in
        ''|*[!A-Za-z0-9._-]*)
          echo "error: Hermes skill invocation must use /<skill> with a simple skill name" >&2
          return 1
          ;;
      esac
      rest=${message#"$command_word"}
      rest=${rest# }
      skill_resolution=$(fm_send_hermes_skill_resolution "$hermes_home" "$skill") || {
        echo "error: Hermes skill '$skill' is not available in the active profile or Firstmate skill roots" >&2
        return 1
      }
      IFS=$'\t' read -r skill_mode skill_value <<< "$skill_resolution"
      case "$skill_mode" in
        native)
          FM_SEND_HERMES_MESSAGE=$message
          ;;
        pointer)
          FM_SEND_HERMES_MESSAGE="Read the skill at $skill_value completely and follow it now."
          [ -z "$rest" ] || FM_SEND_HERMES_MESSAGE="$FM_SEND_HERMES_MESSAGE User instruction: $rest"
          ;;
        *) return 1 ;;
      esac
      ;;
  esac
  FM_SEND_HERMES_STARTED=$(fm_meta_get "$TARGET_META" hermes_started)
  [ "$FM_SEND_HERMES_STARTED" = "$(cd "$STATE" 2>/dev/null && pwd -P)/$TARGET_TASK_ID.hermes-started" ] || {
    echo "error: Hermes metadata has an invalid turn-start acknowledgement path" >&2
    return 1
  }
}

fm_send_wait_for_hermes_turn_start() {  # <reference>
  local reference=$1 i=0
  local polls=${FM_SEND_HERMES_START_POLLS:-${FM_HERMES_LAUNCH_ACK_POLLS:-120}}
  local interval=${FM_SEND_HERMES_START_INTERVAL:-${FM_HERMES_LAUNCH_ACK_INTERVAL:-0.5}}
  while [ "$i" -lt "$polls" ]; do
    [ -f "$FM_SEND_HERMES_STARTED" ] && ! cmp -s "$FM_SEND_HERMES_STARTED" "$reference" && return 0
    i=$((i + 1))
    [ "$i" -ge "$polls" ] || sleep "$interval"
  done
  return 1
}

fm_send_wait_for_hermes_exit() {
  local i=0 state polls=${FM_SEND_HERMES_EXIT_POLLS:-120}
  local interval=${FM_SEND_HERMES_EXIT_INTERVAL:-0.5}
  while [ "$i" -lt "$polls" ]; do
    state=$(fm_backend_agent_state "$TARGET_BACKEND" "$T" "$TARGET_META" 2>/dev/null)
    [ "$state" != dead ] || return 0
    i=$((i + 1))
    [ "$i" -ge "$polls" ] || sleep "$interval"
  done
  return 1
}

# Resolve the target's harness from its meta (recorded by fm-spawn), used only to
# scope the codex `$<skill>` popup-settle below. A task selector carries
# meta; an explicit backend-target escape hatch has none, so its harness is
# unknown and treated as non-codex (the safe default that keeps the fast path).
# The target's BACKEND comes from selector meta, from matching an explicit target
# back to recorded meta, or from strict explicit-target shape validation.
# Do not add a separate passive liveness preflight here. Active send paths own
# backend readiness: herdr, for example, must route through its session-aware
# target_ready path before sending, while zellij verifies pane labels in its
# send implementation. A failed backend send is still surfaced below as a hard
# error with the attempted resolution attached.

if [ -n "$TARGET_TASK_ID" ]; then
  if ! fm_lock_acquire_wait "$STATE/.echo-baseline.lock"; then
    echo "error: steer not sent to $TARGET_TASK_ID: its delivered-wake baseline could not be locked" >&2
    exit 1
  fi
  ECHO_BASELINE_LOCK="$STATE/.echo-baseline.lock"
  if ! rm -f -- "$STATE/.last-delivered-$TARGET_TASK_ID"; then
    echo "error: steer not sent to $TARGET_TASK_ID: its delivered-wake baseline could not be invalidated" >&2
    exit 1
  fi
fi

if [ "${1:-}" = "--key" ]; then
  case "$*" in
    *--resolve-key*)
      echo "error: --resolve-key cannot accompany --key; answering a decision requires a text answer" >&2
      exit 1
      ;;
  esac
  if [ "$TARGET_HARNESS" = hermes ] && [ "${2:-}" = C-c ]; then
    if [ -z "$TARGET_TASK_ID" ]; then
      echo "error: Hermes interrupt requires a task-bound target" >&2
      exit 1
    fi
    HERMES_BUSY=$(fm_busy_classify "$TARGET_BACKEND" "$T" hermes "$TARGET_TASK_ID" "$STATE")
    if [ "${HERMES_BUSY%% *}" != busy ]; then
      echo "error: Hermes Ctrl+C is an idle-exit key unless a TUI turn is provably busy; state=${HERMES_BUSY%% *}" >&2
      exit 1
    fi
  fi
  if [ "$TARGET_BACKEND" = remote ]; then
    if ! "$SCRIPT_DIR/fm-on.sh" "$TARGET_REMOTE_ID" fm-remote-secondmate-control.sh key "$TARGET_REMOTE_ID" "$2" < /dev/null; then
      echo "error: key '$2' not sent to remote secondmate $TARGET_REMOTE_ID; completion may be unknown" >&2
      exit 1
    fi
  elif ! fm_backend_send_key "$TARGET_BACKEND" "$T" "$2" "$EXPECTED_LABEL"; then
    echo "error: key '$2' not sent to $T ($TARGET_BACKEND send failed; tried $RESOLUTION_TRIED)" >&2
    exit 1
  fi
  fm_send_record_interrupt "$2" || exit 1
else
  MESSAGE=$*
  RESOLVE_ANSWER_TEXT=$MESSAGE
  if [ "$MARK_FROM_FIRSTMATE" = 1 ] && [ "$PRESERVE_INBOUND_FROM_FIRSTMATE" = 1 ]; then
    if ! fm_message_from_firstmate "$MESSAGE"; then
      echo "error: preserved secondmate relay delivery requires an existing from-firstmate carrier" >&2
      exit 1
    fi
  fi
  if [ "$MARK_FROM_FIRSTMATE" = 1 ] && [ "$PRESERVE_INBOUND_FROM_FIRSTMATE" != 1 ] \
    && [ -z "$RECONCILE_DELIVERY_ID" ]; then
    # Reuse an existing correlation id for recovery resends; otherwise create a
    # durable parent expectation before delivery. Transport success never
    # resolves that expectation (see fm-pending-reply-lib.sh).
    existing_corr=${FM_PENDING_REPLY_EXISTING_CORR:-$(fm_pending_reply_extract_corr "$MESSAGE")}
    if [ -n "$existing_corr" ] \
      && fm_pending_reply_corr_reusable "$STATE" "$existing_corr" "$TARGET_TASK_ID"; then
      PENDING_REPLY_CORR=$existing_corr
    else
      if [ -z "$TARGET_TASK_ID" ]; then
        echo "error: cannot create pending-reply expectation without a resolvable secondmate task id" >&2
        exit 1
      fi
      PENDING_REPLY_CORR=$(fm_pending_reply_create "$FM_HOME" "$STATE" "$TARGET_TASK_ID" "$MESSAGE") \
        || { echo "error: failed to create parent pending-reply expectation for $TARGET_TASK_ID" >&2; exit 1; }
      PENDING_REPLY_CREATED=1
    fi
    fm_pending_reply_embed_corr "$MESSAGE" "$PENDING_REPLY_CORR" MESSAGE
    if [ "$PENDING_REPLY_CREATED" = 1 ] \
      && ! fm_pending_reply_prepare_delivery "$STATE" "$PENDING_REPLY_CORR"; then
      fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      echo "error: failed to durably prepare pending-reply delivery for $TARGET_TASK_ID" >&2
      exit 1
    fi
  fi

  # Upstream PR #2856's local-plane selector, adapted around this fork's
  # OMP/Hermes typed path. Classification uses the pre-marker answer text.
  INBOX_PLANE=0
  if [ "$TARGET_BACKEND" != remote ] && [ -n "$TARGET_SELECTOR" ] \
    && [ "${FM_SEND_REMOTE_TYPED:-0}" != 1 ]; then
    case "$RESOLVE_ANSWER_TEXT" in
      /*) ;;
      \$*) [ "$TARGET_HARNESS" = codex ] || INBOX_PLANE=1 ;;
      *) INBOX_PLANE=1 ;;
    esac
  fi
  if [ "$INBOX_PLANE" = 1 ] || { [ -n "$RECONCILE_DELIVERY_ID" ] && [ "$TARGET_BACKEND" != remote ]; }; then
    INBOX_META_LOCK=$(fm_meta_lock_path "$TARGET_META") || exit 1
    if ! fm_task_inbox_lock_acquire "$INBOX_META_LOCK"; then
      if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
        fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      fi
      echo "error: steer not sent to $TARGET_TASK_ID: its task metadata could not be locked for final delivery validation" >&2
      exit 1
    fi
    INBOX_META_LOCK_HELD=1
    CURRENT_INBOX_TARGET=
    CURRENT_INBOX_BACKEND=
    CURRENT_INBOX_HARNESS=
    CURRENT_INBOX_BUSY_GEN=
    CURRENT_INBOX_ENDPOINT_TASK_ID=
    if [ -f "$TARGET_META" ] && [ ! -L "$TARGET_META" ]; then
      CURRENT_INBOX_TARGET=$(fm_backend_target_of_meta "$TARGET_META")
      CURRENT_INBOX_BACKEND=$(fm_backend_of_meta "$TARGET_META")
      CURRENT_INBOX_HARNESS=$(fm_meta_get "$TARGET_META" harness)
      CURRENT_INBOX_BUSY_GEN=$(fm_meta_get "$TARGET_META" busy_gen)
      CURRENT_INBOX_ENDPOINT_TASK_ID=$(fm_meta_get "$TARGET_META" endpoint_task_id)
    fi
    if [ "$CURRENT_INBOX_TARGET" != "$T" ] \
      || [ "$CURRENT_INBOX_BACKEND" != "$TARGET_BACKEND" ] \
      || [ "$CURRENT_INBOX_HARNESS" != "$TARGET_HARNESS" ] \
      || [ "$CURRENT_INBOX_BUSY_GEN" != "$TARGET_BUSY_GEN" ] \
      || [ "$CURRENT_INBOX_ENDPOINT_TASK_ID" != "$TARGET_ENDPOINT_TASK_ID" ] \
      || [ -n "$(fm_meta_get "$TARGET_META" remote_host)" ]; then
      fm_lock_release "$INBOX_META_LOCK"
      INBOX_META_LOCK_HELD=0
      if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
        fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      fi
      echo "error: steer not sent to $TARGET_TASK_ID: the task retired or changed endpoint during target resolution" >&2
      exit 1
    fi
    # The durable-result contract (FM_SEND_OMP_INBOX_DURABLE_RESULT=1, set only
    # by the remote secondmate control): the send's success boundary is the
    # durable inbox record plus one completed doorbell ring, never the agent's
    # later move into handled/. Stdout then carries one machine line -
    # `request=<corr> record=<NNN> state=recorded|handled` - and the ring's
    # refusal remains exit 6 while every other ring outcome is exit 0.
    INBOX_OMP_DURABLE_RESULT=${FM_SEND_OMP_INBOX_DURABLE_RESULT:-0}
    case "$INBOX_OMP_DURABLE_RESULT" in
      0|1) ;;
      *)
        fm_lock_release "$INBOX_META_LOCK"
        INBOX_META_LOCK_HELD=0
        echo "error: FM_SEND_OMP_INBOX_DURABLE_RESULT must be 0 or 1" >&2
        exit 1
        ;;
    esac
    if ! INBOX_RECORD=$(fm_task_inbox_write "$STATE" "$TARGET_TASK_ID" "$MESSAGE" "$RECONCILE_DELIVERY_ID"); then
      fm_lock_release "$INBOX_META_LOCK"
      INBOX_META_LOCK_HELD=0
      if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
        fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      fi
      echo "error: steer not sent to $TARGET_TASK_ID: its inbox record could not be written under $STATE/$TARGET_TASK_ID.inbox" >&2
      exit 1
    fi
    TARGET_OMP_BUN=$(fm_meta_get "$TARGET_META" omp_bun)
    TARGET_OMP_BIN=$(fm_meta_get "$TARGET_META" omp_bin)
    fm_lock_release "$INBOX_META_LOCK"
    INBOX_META_LOCK_HELD=0

    ring_rc=0
    INBOX_RECORD_HANDLED=0
    FM_TASK_INBOX_RING_OMP_REQUEST=
    FM_TASK_INBOX_RING_OMP_PID=
    FM_TASK_INBOX_RING_OMP_DOORBELL=
    case "$INBOX_RECORD" in
      */handled/*)
        ring_rc=0
        INBOX_RECORD_HANDLED=1
        ;;
      *) fm_task_inbox_ring "$TARGET_BACKEND" "$T" "$INBOX_RECORD" "$EXPECTED_LABEL" \
        "$TARGET_HARNESS" "$TARGET_OMP_BUN" "$TARGET_OMP_BIN" || ring_rc=$? ;;
    esac
    # One bounded, inspectable OMP outcome. Every one names the same binding, so
    # a supervisor can check the exact session and the exact message it acted on
    # instead of inferring delivery from rendered composer text.
    OMP_NATIVE_BINDING=
    if [ "$TARGET_HARNESS" = omp ]; then
      OMP_NATIVE_SESSION_PID=${FM_TASK_INBOX_RING_OMP_PID:-unreadable}
      [ "$INBOX_RECORD_HANDLED" = 1 ] && OMP_NATIVE_SESSION_PID=not-a-session-receipt
      OMP_NATIVE_BINDING="task=$TARGET_TASK_ID endpoint=$TARGET_BACKEND:$T session-pid=$OMP_NATIVE_SESSION_PID"
      [ -z "${FM_TASK_INBOX_RING_OMP_DOORBELL:-}" ] \
        || OMP_NATIVE_BINDING="$OMP_NATIVE_BINDING $FM_TASK_INBOX_RING_OMP_DOORBELL"
      OMP_NATIVE_BINDING="$OMP_NATIVE_BINDING request=${FM_TASK_INBOX_RING_OMP_REQUEST:-none} record=$INBOX_RECORD message-bytes=$(printf '%s' "$MESSAGE" | wc -c | tr -d '[:space:]')"
    fi
    if [ "$TARGET_HARNESS" = omp ] && [ "$INBOX_OMP_DURABLE_RESULT" = 1 ]; then
      # The record is durable and the ring has run; report that boundary on
      # stdout without ever waiting on the agent's later handled/ move.
      durable_result_corr=$(fm_pending_reply_extract_corr "$MESSAGE" 2>/dev/null || true)
      [ -n "$durable_result_corr" ] || durable_result_corr=-
      durable_result_record=${INBOX_RECORD##*/}
      durable_result_record=${durable_result_record%.msg}
      durable_result_state=recorded
      [ "$INBOX_RECORD_HANDLED" = 1 ] && durable_result_state=handled
      printf 'request=%s record=%s state=%s\n' \
        "$durable_result_corr" "$durable_result_record" "$durable_result_state"
    fi
    case "$ring_rc" in
      0) ;;
      1)
        if [ "$TARGET_HARNESS" = agy ]; then
          echo "fm-send: doorbell skipped (agy composer was not proven empty); the steer is durably recorded at $INBOX_RECORD and the watcher will re-ring" >&2
        else
          echo "fm-send: doorbell skipped (composer visibly holds pending text); the steer is durably recorded at $INBOX_RECORD and the watcher will re-ring" >&2
        fi
        ;;
      2) echo "fm-send: doorbell did not reach $T; the steer is durably recorded at $INBOX_RECORD and the watcher will re-ring" >&2 ;;
      5) echo "fm-send: doorbell skipped (a concurrent Hermes delivery still holds the shared delivery lock); the steer is durably recorded at $INBOX_RECORD and the watcher will re-ring" >&2 ;;
      6) echo "fm-send: doorbell not typed because the agent in $T has exited or its endpoint is missing; the steer is durably recorded at $INBOX_RECORD for recovery (stuck-crewmate-recovery), and the watcher will not re-ring a dead pane" >&2 ;;
      3)
        echo "error: omp-native-refused: the task-bound OMP receive adapter did not accept the request ($OMP_NATIVE_BINDING); nothing was typed and the exact message stays durable; do not resend" >&2
        exit 6
        ;;
      4)
        if [ "$TARGET_HARNESS" = omp ] && [ "$INBOX_OMP_DURABLE_RESULT" = 1 ]; then
          # Durable-result callers bound their success to the record itself, so
          # a queued-but-unproven doorbell is a notice, not an error.
          echo "fm-send: omp-native-queued: the named native request is queued without a receipt and may already have reached the session ($OMP_NATIVE_BINDING); the record is durable and the watcher will re-ring" >&2
        else
          echo "error: omp-native-queued: the named native request is queued without a receipt and may already have reached the session ($OMP_NATIVE_BINDING); do not resend" >&2
          exit 7
        fi
        ;;
    esac
    if [ "$TARGET_HARNESS" = omp ] && { [ -n "$FM_TASK_INBOX_RING_OMP_REQUEST" ] || [ "$INBOX_RECORD_HANDLED" = 1 ]; }; then
      if [ "$INBOX_RECORD_HANDLED" = 1 ]; then
        echo "fm-send: omp-native-received: the worker's handled/ acknowledgement is the receipt source ($OMP_NATIVE_BINDING)"
      else
        echo "fm-send: omp-native-received: the bound OMP session acknowledged the request ($OMP_NATIVE_BINDING)"
      fi
    fi
    if [ -n "$PENDING_REPLY_CORR" ]; then
      if fm_pending_reply_confirm_delivery "$STATE" "$PENDING_REPLY_CORR"; then
        :
      else
        delivery_commit_status=$?
        if [ "$delivery_commit_status" = 2 ]; then
          echo "notice: the steer was recorded at $INBOX_RECORD, but its pending-reply delivery commit failed; a durable recovery marker was stored and the watcher will reconcile it. Do not resend." >&2
        else
          echo "warning: reply-tracking-degraded (steer delivered, do not resend): the steer was durably recorded at $INBOX_RECORD, but its pending-reply delivery commit and recovery marker both failed, so the reply expectation may not reconcile on its own. Inspect $STATE." >&2
        fi
      fi
    fi
    if [ -n "$RESOLVE_KEYS" ]; then
      fm_send_close_resolved_keys "$RESOLVE_ANSWER_TEXT" || exit 1
    fi
    exit 0
  fi

  # Fork-only OMP/Hermes preparation remains a typed-plane backstop.
  AGY_EXIT_GEN=
  if [ "$TARGET_HARNESS" = agy ] && [ "$MESSAGE" = /exit ]; then
    if ! fm_backend_validate_task_endpoint "$TARGET_META" "$TARGET_TASK_ID" \
       || [ "$FM_BACKEND_VALIDATED_BACKEND" != "$TARGET_BACKEND" ] \
       || [ "$FM_BACKEND_VALIDATED_TARGET" != "$T" ] \
       || ! AGY_EXIT_GEN=$(fm_backend_meta_exact_value "$TARGET_META" spawn_gen) \
       || [ "$(fm_backend_agent_state "$TARGET_BACKEND" "$T" "$TARGET_META")" != alive ]; then
      echo "error: agy /exit requires an owned, live task endpoint; nothing was typed" >&2
      exit 1
    fi
  fi
  if [ "$TARGET_HARNESS" = omp ] && [ "$TARGET_BACKEND" != remote ]; then
    if [ -z "$TARGET_META" ] \
      || ! fm_backend_agent_record_identity "$TARGET_BACKEND" "$T" "$TARGET_META"; then
      echo "error: OMP target '$RAW_TARGET' lacks a valid task-bound Bun/OMP identity; refusing composer inspection and delivery" >&2
      exit 1
    fi
    TARGET_OMP_STATE=$(fm_backend_agent_state "$TARGET_BACKEND" "$T" "$TARGET_META" 2>/dev/null)
    if [ "$TARGET_OMP_STATE" != alive ]; then
      echo "error: OMP target '$RAW_TARGET' does not match a live task-bound Bun/OMP process (state=${TARGET_OMP_STATE:-unreadable}); refusing delivery" >&2
      exit 1
    fi
    TARGET_OMP_BUN=$FM_BACKEND_AGENT_OMP_BUN
    TARGET_OMP_BIN=$FM_BACKEND_AGENT_OMP_BIN
  fi
  if [ "$TARGET_HARNESS" = hermes ]; then
    if [ "$TARGET_BACKEND" = remote ] || [ -z "$TARGET_TASK_ID" ]; then
      echo "error: Hermes TUI steering requires a local crewmate/scout task selector" >&2
      exit 1
    fi
    HERMES_AGENT_STATE=$(fm_backend_agent_state "$TARGET_BACKEND" "$T" "$TARGET_META" 2>/dev/null)
    if [ "$HERMES_AGENT_STATE" != alive ]; then
      echo "error: Hermes persistent TUI is not live (state=$HERMES_AGENT_STATE); refusing to type into its pane" >&2
      exit 1
    fi
    HERMES_DELIVERY_LOCK=$(fm_task_inbox_hermes_delivery_lock_path "$STATE" "$TARGET_TASK_ID")
    fm_lock_acquire_wait "$HERMES_DELIVERY_LOCK" || {
      echo "error: cannot lock Hermes delivery for $TARGET_TASK_ID" >&2
      exit 1
    }
    HERMES_BUSY=$(fm_busy_classify "$TARGET_BACKEND" "$T" hermes "$TARGET_TASK_ID" "$STATE")
    case "${HERMES_BUSY%% *}" in
      idle) ;;
      busy) echo "error: Hermes already has an active TUI turn; interrupt or wait before steering it" >&2; exit 1 ;;
      *) echo "error: Hermes TUI state is unavailable (${HERMES_BUSY#* }); refusing an ambiguous composer injection" >&2; exit 1 ;;
    esac
    fm_send_prepare_hermes_message "$MESSAGE" || exit 1
    MESSAGE=$FM_SEND_HERMES_MESSAGE
    if [ "$MESSAGE" != /exit ]; then
      TARGET_HERMES_START_REFERENCE=$(mktemp "${TMPDIR:-/tmp}/fm-send-hermes-start.XXXXXXXX") || {
        echo "error: cannot create Hermes turn-start activity reference" >&2
        exit 1
      }
      if [ -f "$FM_SEND_HERMES_STARTED" ]; then
        cp "$FM_SEND_HERMES_STARTED" "$TARGET_HERMES_START_REFERENCE" || {
          echo "error: cannot snapshot the Hermes turn-start acknowledgement" >&2
          exit 1
        }
      fi
    fi
  fi
  # Slash commands open a completion popup in some TUIs (verified on codex);
  # submitting too fast selects nothing, so give the popup time to settle before
  # the (retried) Enter. Codex opens the same kind of popup for a `$<skill>`
  # invocation, so a `$...` message to a codex target gets the same settle. That
  # `$` case is scoped to codex on purpose: unlike `/`, a leading `$` commonly
  # starts ordinary text ("$5/month", "$HOME"), so a universal `$` rule would
  # needlessly slow plain text to claude/opencode/pi. The target backend's
  # verified submit retry still backs the settle up either way.
  case "$MESSAGE" in
    /*) settle=1.2 ;;
    \$*)
      if [ "$TARGET_HARNESS" = codex ]; then settle=1.2; else settle=0.3; fi
      ;;
    *) settle=0.3 ;;
  esac
  retries=${FM_SEND_RETRIES:-3}
  sleep_s=${FM_SEND_SLEEP:-0.4}
  turnstart_setup=
  if [ "$TARGET_HARNESS" = omp ] && [ "$MESSAGE" != /exit ]; then
    turnstart_setup=fm_send_setup_omp_turnstart
  fi
  # Type once, submit, verify. Exact empty confirms an ordinary submission;
  # busy-confirmed remains the one proven OMP busy path.
  send_rc=0
  if [ "$TARGET_BACKEND" = remote ]; then
    REMOTE_META_LOCK=$(fm_meta_lock_path "$TARGET_META") || exit 1
    fm_task_inbox_lock_acquire "$REMOTE_META_LOCK" || {
      echo "error: steer not sent to remote secondmate $TARGET_REMOTE_ID: metadata lock unavailable" >&2
      exit 1
    }
    CURRENT_REMOTE_HOST=$(fm_meta_get "$TARGET_META" remote_host)
    CURRENT_REMOTE_SPAWN_GEN=$(fm_meta_get "$TARGET_META" spawn_gen)
    CURRENT_REMOTE_ROOT=$(fm_meta_get "$TARGET_META" remote_root)
    if [ -z "$CURRENT_REMOTE_HOST" ] || [ "$CURRENT_REMOTE_HOST" != "$TARGET_REMOTE_HOST" ] \
      || [ "$CURRENT_REMOTE_ROOT" != "$TARGET_REMOTE_ROOT" ] \
      || { [ -n "${FM_SEND_EXPECTED_REMOTE_HOST:-}" ] && [ "$CURRENT_REMOTE_HOST" != "$FM_SEND_EXPECTED_REMOTE_HOST" ]; } \
      || { [ -n "${FM_SEND_EXPECTED_REMOTE_ROOT:-}" ] && [ "$CURRENT_REMOTE_ROOT" != "$FM_SEND_EXPECTED_REMOTE_ROOT" ]; }; then
      fm_lock_release "$REMOTE_META_LOCK"
      echo "error: steer not sent to remote secondmate $TARGET_REMOTE_ID: route changed during target resolution" >&2
      exit 1
    fi
    if [ -n "${FM_SEND_EXPECTED_SPAWN_GEN:-}" ] && [ "$CURRENT_REMOTE_SPAWN_GEN" != "$FM_SEND_EXPECTED_SPAWN_GEN" ]; then
      fm_lock_release "$REMOTE_META_LOCK"
      echo "error: steer not sent to remote secondmate $TARGET_REMOTE_ID: endpoint generation changed during target resolution" >&2
      exit 1
    fi
    remote_out=
    remote_send_args=("$TARGET_REMOTE_ID" "$MESSAGE")
    [ "${FM_SEND_SECONDMATE_RESTART_PERSIST:-0}" != 1 ] || remote_send_args+=(restart-persist)
    if [ -n "$RECONCILE_DELIVERY_ID" ]; then
      remote_out=$("$SCRIPT_DIR/fm-on.sh" "$TARGET_REMOTE_ID" fm-remote-secondmate-control.sh reconcile-send "$TARGET_REMOTE_ID" "$MESSAGE" "$RECONCILE_DELIVERY_ID" < /dev/null 2>&1) || send_rc=$?
    elif remote_out=$("$SCRIPT_DIR/fm-on.sh" "$TARGET_REMOTE_ID" fm-remote-secondmate-control.sh send "${remote_send_args[@]}" < /dev/null 2>&1); then
      :
    else
      send_rc=$?
    fi
    fm_lock_release "$REMOTE_META_LOCK"
    # The remote control's durable-result contract prints one machine-readable
    # record line; relay the last one on stdout on success AND mapped failure so
    # a caller never has to parse the human text. A remote code root not yet
    # updated prints none and still returns 7/8, which the decode below maps.
    remote_machine_line=$(printf '%s\n' "$remote_out" \
      | grep -E '^request=[^ ]+ record=[0-9]+ state=(recorded|handled)$' | tail -1)
    [ -z "$remote_machine_line" ] || printf '%s\n' "$remote_machine_line"
    if [ "${send_rc:-0}" -eq 0 ]; then
      verdict=empty
    elif [ "${send_rc:-0}" -ne 0 ]; then
      [ -z "$remote_out" ] || printf '%s\n' "$remote_out" >&2
      case "$send_rc:$TARGET_HARNESS" in
        4:omp) verdict='delivered-no-turn'; send_rc=0 ;;
        5:omp) verdict='delivered-no-turn-persistence-failed'; send_rc=0 ;;
        6:omp) verdict='remote-omp-inbox-unavailable'; send_rc=0 ;;
        7:omp) verdict='remote-omp-inbox-ambiguous'; send_rc=0 ;;
        8:omp) verdict='remote-omp-inbox-no-turn'; send_rc=0 ;;
        9:omp) verdict='remote-omp-binding-refused'; send_rc=0 ;;
        *) verdict=send-failed ;;
      esac
    fi
  elif verdict=$(fm_backend_send_text_submit "$TARGET_BACKEND" "$T" "$MESSAGE" "$retries" "$sleep_s" "$settle" "$EXPECTED_LABEL" "$TARGET_HARNESS" "$TARGET_OMP_BUN" "$TARGET_OMP_BIN" "$turnstart_setup"); then
    :
  else
    send_rc=$?
  fi
  if [ "$send_rc" -ne 0 ]; then
    if [ "$TARGET_BACKEND" = remote ] && [ "$send_rc" -eq 255 ] && [ -n "$RECONCILE_DELIVERY_ID" ]; then
      echo "error: reconcile-delivery delivery to remote secondmate $TARGET_REMOTE_ID is unconfirmed (delivery-id=$RECONCILE_DELIVERY_ID); retry only with the same delivery id" >&2
      exit 3
    fi
    if [ "$TARGET_BACKEND" = remote ] && [ -n "$PENDING_REPLY_CORR" ]; then
      fm_pending_reply_mark_delivery_unknown "$STATE" "$PENDING_REPLY_CORR" || true
      echo "error: text delivery to remote secondmate $TARGET_REMOTE_ID is unknown; do not resend - same-host reconciliation is required" >&2
      exit 1
    fi
    if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
      fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
    fi
    echo "error: text not sent to $T ($TARGET_BACKEND send failed; tried $RESOLUTION_TRIED)" >&2
    exit 1
  fi
  case "$verdict" in
    empty-turnstart:*)
      TARGET_OMP_TURNSTART_REFERENCE=${verdict#empty-turnstart:}
      FM_SEND_TURNSTART_TIMEOUT_VALUE=${FM_SEND_TURNSTART_TIMEOUT:-1}
      FM_SEND_TURNSTART_POLL_VALUE=${FM_SEND_TURNSTART_POLL:-0.1}
      TARGET_OMP_TURNSTART_MARKER="$STATE/$TARGET_TASK_ID.omp-started"
      if [ -L "$TARGET_OMP_TURNSTART_MARKER" ] \
        || { [ -e "$TARGET_OMP_TURNSTART_MARKER" ] && [ ! -f "$TARGET_OMP_TURNSTART_MARKER" ]; }; then
        TARGET_OMP_TURNSTART_MARKER=
      fi
      verdict=empty
      ;;
  esac
  if [ -n "$AGY_EXIT_GEN" ] && [ "$verdict" != send-failed ]; then
    if fm_backend_wait_agent_state "$TARGET_BACKEND" "$T" "$TARGET_META" \
      "${FM_CONTROL_EXIT_WAIT:-30}" "${FM_CONTROL_POLL:-0.5}" dead missing >/dev/null \
       && [ "$(fm_backend_meta_exact_value "$TARGET_META" spawn_gen)" = "$AGY_EXIT_GEN" ]; then
      verdict=empty
    else
      verdict=exit-unconfirmed
    fi
  fi
  if [ "$verdict" != empty ] && [ "$TARGET_HARNESS" = omp ] \
     && [ "$MESSAGE" = /exit ] \
     && [ -n "$TARGET_META" ] \
     && [ "$(fm_backend_agent_state "$TARGET_BACKEND" "$T" "$TARGET_META" 2>/dev/null)" = dead ]; then
    verdict=empty
  fi
  if [ "$verdict" != empty ] && [ "$TARGET_HARNESS" = hermes ] \
     && [ "$MESSAGE" = /exit ] && [ -n "$TARGET_META" ] \
     && fm_send_wait_for_hermes_exit; then
    verdict=empty
  fi
  if [ "$verdict" = empty ] && [ "$TARGET_HARNESS" = omp ] && [ "$MESSAGE" != /exit ] \
     && ! fm_send_wait_for_omp_turn_start; then
    verdict='delivered-no-turn'
  fi
  if [ "$verdict" = queued-unconfirmed ]; then
    # A transported Enter on an already-working OMP target is not a receipt: no
    # native session event proved the line was received. Report it as the same
    # unproven delivery as any other, rather than exiting 0 on composer state.
    TARGET_OMP_QUEUED_UNCONFIRMED=1
    verdict='delivered-no-turn'
  fi
  if [ "$verdict" = empty ] && [ "$TARGET_HARNESS" = hermes ] && [ "$MESSAGE" != /exit ]; then
    if ! fm_send_wait_for_hermes_turn_start "$TARGET_HERMES_START_REFERENCE"; then
      verdict='delivered-no-turn'
    else
      rm -f -- "$TARGET_HERMES_START_REFERENCE"
      TARGET_HERMES_START_REFERENCE=
    fi
  fi
  post_delivery_failed=0
  case "$verdict" in
    empty)
      if [ -n "$RESOLVE_KEYS" ]; then
        fm_send_close_resolved_keys "$RESOLVE_ANSWER_TEXT" || post_delivery_failed=1
      fi
      ;;
    busy-confirmed)
      if [ -n "$RESOLVE_KEYS" ]; then
        fm_send_close_resolved_keys "$RESOLVE_ANSWER_TEXT" || post_delivery_failed=1
      fi
      ;;
    delivered-no-turn)
      # Submission is durable, so pending-reply bookkeeping below still records
      # delivery, but an answer cannot close its decision until a turn acts on it.
      ;;
    delivered-no-turn-persistence-failed)
      ;;
    remote-omp-inbox-unavailable|remote-omp-inbox-ambiguous|remote-omp-inbox-no-turn)
      # The exact remote inbox record is durable, but the caller receives the
      # named non-resend verdict below rather than a generic success.
      ;;
    remote-omp-binding-refused)
      if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
        fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      fi
      echo "error: remote-omp-binding-refused: no remote payload or notification was accepted; do not resend until the named binding mismatch is reconciled" >&2
      exit 9
      ;;
    send-failed)
      if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
        fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      fi
      echo "error: text not sent to $T ($TARGET_BACKEND send failed; tried $RESOLUTION_TRIED)" >&2
      exit 1
      ;;
    *)
      if [ "$PENDING_REPLY_CREATED" = 1 ] && [ -n "$PENDING_REPLY_CORR" ]; then
        fm_pending_reply_discard_undelivered "$STATE" "$PENDING_REPLY_CORR" || true
      fi
      echo "error: text not submitted to $T (delivery unconfirmed; verdict=${verdict:-unknown}; tried $RESOLUTION_TRIED)" >&2
      exit 1
      ;;
  esac
  # Mark the pending expectation delivered without resolving it: only a
  # correlated parent report acknowledges the request.
  if [ -n "$PENDING_REPLY_CORR" ]; then
    if fm_pending_reply_confirm_delivery "$STATE" "$PENDING_REPLY_CORR"; then
      :
    else
      delivery_commit_status=$?
      if [ "$delivery_commit_status" = 2 ]; then
        echo "error: text was delivered to $T, but its pending-reply delivery commit failed; a durable recovery marker was stored and the watcher will reconcile it. Do not resend." >&2
      else
        echo "error: text was delivered to $T, but its pending-reply delivery commit and recovery marker both failed. Do not resend; inspect $STATE manually." >&2
      fi
      post_delivery_failed=1
    fi
  fi
  case "$verdict" in
    delivered-no-turn|delivered-no-turn-persistence-failed)
      persistence_failed=0
      [ "$verdict" = delivered-no-turn ] || persistence_failed=1
      fm_send_record_delivered_no_turn || persistence_failed=1
      if [ "$persistence_failed" -ne 0 ]; then
        echo "error: delivered-no-turn-persistence-failed: text was already submitted to $T, but one or more required recovery triggers could not be persisted; do not resend; start supervised recovery manually" >&2
        exit 5
      fi
      if [ "${TARGET_OMP_QUEUED_UNCONFIRMED:-0}" = 1 ]; then
        echo "error: delivered-no-turn: the harness-native line was transported to $T while OMP was already working, but no native session event proved it was received; do not resend; supervised recovery is required" >&2
        exit 4
      fi
      if [ -n "${FM_SEND_TURNSTART_TIMEOUT_VALUE:-}" ]; then
        turnstart_window="within ${FM_SEND_TURNSTART_TIMEOUT_VALUE}s"
      elif [ "$TARGET_HARNESS" = hermes ]; then
        turnstart_window="within its ${FM_SEND_HERMES_START_POLLS:-${FM_HERMES_LAUNCH_ACK_POLLS:-120}} x ${FM_SEND_HERMES_START_INTERVAL:-${FM_HERMES_LAUNCH_ACK_INTERVAL:-0.5}}s lifecycle-acknowledgement window"
      else
        turnstart_window='within the remote bounded verification window'
      fi
      echo "error: delivered-no-turn: text was submitted to $T, but $TARGET_HARNESS did not start a turn $turnstart_window; do not resend; supervised recovery is required" >&2
      exit 4
      ;;
    remote-omp-inbox-unavailable)
      [ "$post_delivery_failed" -eq 0 ] || exit 1
      echo "error: remote-omp-inbox-queued: the remote request is durable but its exact extension is unavailable; do not resend" >&2
      exit 6
      ;;
    remote-omp-inbox-ambiguous)
      [ "$post_delivery_failed" -eq 0 ] || exit 1
      echo "error: remote-omp-inbox-ambiguous: the remote programmatic request remains durable and may already be active; do not resend" >&2
      exit 7
      ;;
    remote-omp-inbox-no-turn)
      [ "$post_delivery_failed" -eq 0 ] || exit 1
      echo "error: remote-omp-inbox-queued: the remote request is durable but no bound turn started; do not resend" >&2
      exit 8
      ;;
  esac
  [ "$post_delivery_failed" -eq 0 ] || exit 1
  # A confirmed /handoff leaves a durable marker in the task's own status
  # ledger so supervision knows a Cloud Devin handoff is in flight: the local
  # pane going idle is the handoff, not task completion, and the cloud session
  # URL still has to be recorded here when the worker surfaces it. The send
  # already landed, so a failed append warns instead of inviting a resend.
  if [ "$FM_SEND_IS_HANDOFF" = 1 ] && [ -n "$TARGET_TASK_ID" ]; then
    if [ -L "$STATE/$TARGET_TASK_ID.status" ]; then
      echo "warning: /handoff was delivered to $T, but $STATE/$TARGET_TASK_ID.status is a symlink; the handoff marker was not recorded - record it manually, do not resend" >&2
    elif ! printf '%s\n' "working: /handoff sent - Cloud Devin handoff in flight for $TARGET_TASK_ID; an idle local pane is not task completion; record the cloud session URL in this status when the worker surfaces it" >> "$STATE/$TARGET_TASK_ID.status"; then
      echo "warning: /handoff was delivered to $T, but its status marker could not be appended; record the handoff in $STATE/$TARGET_TASK_ID.status manually - do not resend" >&2
    fi
  fi
  # The submit was confirmed. The harness still needs a beat to spin up the
  # turn before its busy footer shows. Pause so an immediate peek catches the
  # crewmate actually working instead of the stale idle pane. FM_SEND_SETTLE=0
  # disables it. Scoped to this path only, never the shared submit core.
  [ "${FM_SEND_SETTLE:-1}" = 0 ] || sleep "${FM_SEND_SETTLE:-1}"
fi
