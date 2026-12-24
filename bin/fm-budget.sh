#!/usr/bin/env bash
# fm-budget.sh - live-ops step budgets: the one brief format, its one parser,
# the deadline wrapper a worker runs a long step under, and the supervisor
# backstop the watcher runs every cycle. A budget is enforced, not described:
# past it the step stops and the over-budget step comes to the captain as a
# keyed decision, even while the step is still progressing.
#
# Usage: fm-budget.sh parse <brief-file|->
#        fm-budget.sh run <task-id> <step> -- <command> [args...]
#        fm-budget.sh backstop
#        fm-budget.sh project-check <project-name|project-path>
#
# Brief format (this header is its one owner). A live-ops brief declares each
# long step's budget on its own line, starting at column 0:
#   Budget: <step> <duration> stop-signal <SIGNAL>
#   Budget: <step> <duration> stop-command <shell command>
#   Budget: <step> <duration> escalate-only <captain approval>
# <step> is a slug of A-Za-z0-9._- starting with a letter or digit, unique in
# the brief. <duration> is a positive whole number with an s, m, or h suffix.
# Every line names the step's safe stop action:
#   stop-signal   the wrapper sends <SIGNAL> (a plain name such as TERM, INT,
#                 or HUP, without a SIG prefix) to the step's whole process
#                 group.
#   stop-command  the wrapper runs the rest of the line with bash -c, with
#                 FM_BUDGET_STEP_PID set to the step's pid (also its process
#                 group); use it for an operation a signal cannot stop safely,
#                 such as a unit stop followed by the runbook's recovery.
#   escalate-only no stop action at all. Allowed only with the captain's
#                 approval for that step written on the line (the date and the
#                 captain's own words, or the board key that holds them); the
#                 wrapper then escalates and lets the step run on.
# A Budget line with no stop action, an unknown action, a bad slug or
# duration, an unknown signal, an empty command or approval, or a duplicate
# step is refused with its line number. `parse` prints one
# "<step>\t<seconds>\t<signal|command|escalate-only>\t<argument>" row per line
# and exits 1 on any refusal; a brief with no Budget line prints nothing.
# bin/fm-brief.sh --budget scaffolds these lines through this parser,
# bin/fm-spawn.sh refuses to launch a brief this parser refuses, and `run`
# refuses to start any step of such a brief.
#
# no-deploys. This wrapper is firstmate's deploy helper: live-ops steps are
# how deploys, releases, and other production operations run. A project whose
# registry line carries +no-deploys (bin/fm-project-mode.sh owns the syntax)
# keeps deploys the captain's, so this script refuses every budgeted step for
# it. `project-check` exits 2 naming the switch for such a project and 0
# otherwise; bin/fm-brief.sh runs it before scaffolding --budget lines, and
# `run` applies the same check to the basename of the task's recorded
# project= before it reads the brief.
#
# run (the worker side). Requires an explicit FM_HOME; FM_DATA_OVERRIDE and
# FM_STATE_OVERRIDE relocate data/ and state/. It reads the step's budget from
# data/<task-id>/brief.md, refuses a step the brief does not declare, starts
# the command in its own process group, and records the run in
# state/<task-id>.budget/<step> (key=value lines: task, step, seconds,
# started, offset - the status file's size at start - pid, wrapper, stop, and
# stop_started once the stop begins). At the budget, whether or not the step is
# still progressing, it runs the declared stop action, waits up to 60s for
# the step to exit, and appends
#   blocked [key=budget-<step>]: <step> over budget <n>s; <stop outcome>
# to state/<task-id>.status, or, when a budget-<step> line already landed
# since the run started (the backstop's, or the captain's resolution), the
# same report as an unkeyed `working: budget-<step> ...` line that opens no
# second decision. The keyed line opens the keyed decision owned by
# bin/fm-classify-lib.sh; only the captain's answer, written by firstmate as a
# `resolved [key=budget-<step>]` line, closes it. Exit status: the step's own
# status when it finishes in budget or runs on under escalate-only, 124 when
# the budget fired and a stop action ran, 2 on a refusal. The record is
# removed once the step has exited. Signals to the wrapper are not forwarded:
# a wrapper killed by its caller leaves the step running and its record in
# place, so the backstop below still escalates it.
#
# backstop (the supervisor side; bin/fm-watch.sh runs it every cycle). For
# every run record whose task still has state/<task>.meta, past its budget and
# with no budget-<step> line (blocked, needs-decision, resolved, or
# captain-held) in the status file since the run started, it appends the same
# keyed blocked line, naming what it knows of the stop. It waits 120s past
# the budget while the wrapper is alive, so the wrapper's own line, carrying
# the stop outcome, wins the ordinary case; a dead wrapper is escalated at the
# budget itself. A record whose wrapper and step are both gone before the
# budget is a step that ended in budget: the backstop removes it. The
# appended line is an ordinary status event, so the watcher's existing signal
# path surfaces it and the drain's OPEN DECISIONS section keeps it open until
# resolved. It never runs a stop action itself. Prints one line per escalation.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() { echo "error: $*" >&2; exit 2; }

# The one no-deploys refusal (contract in the header). An empty project, an
# unregistered one, or one without the switch passes.
budget_refuse_no_deploys() {  # <project-name|project-path>
  [ -n "$1" ] || return 0
  "$SCRIPT_DIR/fm-project-mode.sh" --has no-deploys "$1" || return 0
  die "project ${1##*/} is registered no-deploys: deploys are the captain's, so firstmate's live-ops wrapper refuses every budgeted step for it"
}

cmd_project_check() {
  [ "$#" -eq 1 ] || die "project-check requires <project-name|project-path>"
  budget_refuse_no_deploys "$1"
}

# ---- parser ----------------------------------------------------------------

budget_seconds() {  # <duration> -> seconds, or fail
  local n
  case "$1" in
    [1-9]*s|[1-9]*m|[1-9]*h) n=${1%?} ;;
    *) return 1 ;;
  esac
  case "$n" in *[!0-9]*) return 1 ;; esac
  case "$1" in
    *s) printf '%s' "$n" ;;
    *m) printf '%s' $((n * 60)) ;;
    *h) printf '%s' $((n * 3600)) ;;
  esac
}

budget_signal() {  # <signal> -> the plain signal name, or fail
  case "$1" in ''|SIG*|*[!A-Z0-9]*|[0-9]*) return 1 ;; esac
  kill -l "$1" >/dev/null 2>&1 || return 1
  printf '%s' "$1"
}

# Parse every Budget line from stdin. <label> names the source in errors.
budget_parse_stream() {  # <label>
  local label=$1 line rest step dur kind arg seconds sig lineno=0 bad=0 seen=' ' out=''
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    case "$line" in Budget:*) ;; *) continue ;; esac
    rest=${line#Budget:}
    step='' dur='' kind='' arg=''
    read -r step dur kind arg <<EOF
$rest
EOF
    case "$step" in
      [A-Za-z0-9]*) case "$step" in *[!A-Za-z0-9._-]*) step='' ;; esac ;;
      *) step='' ;;
    esac
    if [ -z "$step" ]; then
      echo "error: $label:$lineno: Budget line needs a step slug (A-Za-z0-9._-): $line" >&2
      bad=1; continue
    fi
    case "$seen" in *" $step "*)
      echo "error: $label:$lineno: step '$step' already has a Budget line" >&2
      bad=1; continue ;;
    esac
    seen="$seen$step "
    if ! seconds=$(budget_seconds "$dur"); then
      echo "error: $label:$lineno: step '$step' needs a duration like 90s, 30m, or 2h (got '$dur')" >&2
      bad=1; continue
    fi
    case "$kind" in
      '')
        echo "error: $label:$lineno: step '$step' names no stop action; add stop-signal <SIGNAL> or stop-command <command>, or escalate-only <captain approval> when the captain approved running it without one" >&2
        bad=1; continue ;;
      stop-signal)
        if ! sig=$(budget_signal "$arg"); then
          echo "error: $label:$lineno: step '$step' stop-signal needs one signal name such as TERM (got '$arg')" >&2
          bad=1; continue
        fi
        out="$out$step	$seconds	signal	$sig
" ;;
      stop-command)
        if [ -z "$arg" ]; then
          echo "error: $label:$lineno: step '$step' stop-command needs the command to run" >&2
          bad=1; continue
        fi
        out="$out$step	$seconds	command	$arg
" ;;
      escalate-only)
        if [ -z "$arg" ]; then
          echo "error: $label:$lineno: step '$step' escalate-only needs the captain's approval on the line (the date and the captain's own words, or the board key holding them)" >&2
          bad=1; continue
        fi
        out="$out$step	$seconds	escalate-only	$arg
" ;;
      *)
        echo "error: $label:$lineno: step '$step' has unknown stop action '$kind'; use stop-signal, stop-command, or escalate-only" >&2
        bad=1; continue ;;
    esac
  done
  [ "$bad" -eq 0 ] || return 1
  printf '%s' "$out"
}

cmd_parse() {
  [ "$#" -eq 1 ] || die "parse requires <brief-file|->"
  if [ "$1" = - ]; then
    budget_parse_stream stdin || exit 1
  else
    [ -f "$1" ] || die "no brief at $1"
    # shellcheck disable=SC2094  # the first argument is only an error label
    budget_parse_stream "$1" < "$1" || exit 1
  fi
}

# ---- shared state ----------------------------------------------------------

resolve_dirs() {
  [ -n "${FM_HOME:-}" ] || die "FM_HOME must be set explicitly so the budget record and status line reach the right home"
  DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
  STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
}

record_get() {  # <record-file> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

file_size() {  # <file> -> bytes, 0 when absent
  if [ -f "$1" ]; then wc -c < "$1" | tr -d ' '; else printf '0'; fi
}

# 0 when the status file carries a line keyed budget-<step> after <offset>
# bytes, in any verb that opens or closes a keyed decision.
budget_key_seen() {  # <status-file> <offset> <key>
  local f=$1 offset=$2 key=$3 line untimed verb k
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    _fm_status_untimed "$line" untimed
    k=$(_fm_decision_key "$untimed") || continue
    [ "$k" = "$key" ] || continue
    verb=$(status_line_verb "$untimed")
    case "$verb" in
      blocked|needs-decision|resolved|captain-held) return 0 ;;
    esac
  done <<EOF
$(tail -c "+$((offset + 1))" "$f")
EOF
  return 1
}

append_over_budget() {  # <status-file> <step> <seconds> <outcome>
  printf 'blocked [key=budget-%s]: %s over budget %ss; %s\n' "$2" "$2" "$3" "$4" >> "$1"
}

report_over_budget() {  # <status-file> <outcome>
  if budget_key_seen "$1" "$OFFSET" "budget-$STEP"; then
    printf 'working: budget-%s %s over budget %ss; %s\n' "$STEP" "$STEP" "$SECONDS_BUDGET" "$2" >> "$1"
  else
    append_over_budget "$1" "$STEP" "$SECONDS_BUDGET" "$2"
  fi
}

# ---- run -------------------------------------------------------------------

STOP_WAIT_SECS=60
BACKSTOP_GRACE_SECS=120

ALARM=0
on_alarm() { ALARM=1; }

# Wait for the step until <deadline-epoch>. Sets CHILD_RC and returns 0 when it
# exited; returns 1 when the deadline came first.
wait_step_until() {  # <deadline-epoch>
  local timer rc
  ALARM=0
  ( while [ "$(date +%s)" -lt "$1" ]; do sleep 1; done; kill -USR1 "$WRAPPER_PID" 2>/dev/null ) &
  timer=$!
  rc=0
  wait "$STEP_PID" || rc=$?
  if [ "$ALARM" -eq 1 ]; then
    wait "$timer" 2>/dev/null || true
    return 1
  fi
  kill "$timer" 2>/dev/null || true
  wait "$timer" 2>/dev/null || true
  CHILD_RC=$rc
  return 0
}

record_write() {  # <file> <stop-started>
  local tmp="${1%/*}/.${1##*/}.tmp.$$"
  {
    printf 'task=%s\nstep=%s\nseconds=%s\nstarted=%s\noffset=%s\npid=%s\nwrapper=%s\nstop=%s\n' \
      "$TASK" "$STEP" "$SECONDS_BUDGET" "$STARTED" "$OFFSET" "$STEP_PID" "$WRAPPER_PID" "$STOP_KIND"
    [ -z "$2" ] || printf 'stop_started=%s\n' "$2"
  } > "$tmp" && mv -f "$tmp" "$1"
}

run_cleanup() {
  if [ -n "${STEP_PID:-}" ] && kill -0 "$STEP_PID" 2>/dev/null; then
    # Reaped children no longer answer kill -0, so a live answer is the step
    # itself still running: keep the record for the backstop.
    echo "fm-budget: step '$STEP' (pid $STEP_PID) is still running; its budget record stays for the supervisor" >&2
    return 0
  fi
  [ -z "${RECORD:-}" ] || rm -f "$RECORD"
}

cmd_run() {
  [ "$#" -ge 3 ] && [ "$3" = -- ] || die "run requires <task-id> <step> -- <command> [args...]"
  TASK=$1 STEP=$2
  shift 3
  [ "$#" -ge 1 ] || die "run requires a command to run under the budget"
  case "$TASK" in ''|.|..|*[!A-Za-z0-9._-]*|[._-]*) die "invalid task id: $TASK" ;; esac
  resolve_dirs
  budget_refuse_no_deploys "$(sed -n 's/^project=//p' "$STATE/$TASK.meta" 2>/dev/null | tail -n 1)"
  local brief="$DATA/$TASK/brief.md" rows row stop_arg outcome stop_rc
  [ -f "$brief" ] || die "no brief at $brief"
  # shellcheck disable=SC2094  # the first argument is only an error label
  rows=$(budget_parse_stream "$brief" < "$brief") || die "the brief's Budget lines are invalid; refusing to run any step under them"
  row=$(printf '%s\n' "$rows" | awk -F '\t' -v s="$STEP" '$1 == s { print; exit }')
  [ -n "$row" ] || die "the brief declares no Budget line for step '$STEP'"
  SECONDS_BUDGET=$(printf '%s' "$row" | cut -f2)
  STOP_KIND=$(printf '%s' "$row" | cut -f3)
  stop_arg=$(printf '%s' "$row" | cut -f4-)

  local dir="$STATE/$TASK.budget" status="$STATE/$TASK.status" old_pid
  RECORD="$dir/$STEP"
  mkdir -p "$dir"
  if [ -f "$RECORD" ]; then
    old_pid=$(record_get "$RECORD" pid)
    if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
      die "step '$STEP' is already running under a budget (pid $old_pid)"
    fi
  fi
  WRAPPER_PID=$$
  OFFSET=$(file_size "$status")
  STARTED=$(date +%s)
  trap on_alarm USR1
  trap run_cleanup EXIT
  set -m
  "$@" &
  STEP_PID=$!
  set +m
  record_write "$RECORD" ''

  CHILD_RC=0
  if wait_step_until $((STARTED + SECONDS_BUDGET)); then
    exit "$CHILD_RC"
  fi

  record_write "$RECORD" "$(date +%s)"
  case "$STOP_KIND" in
    signal)
      kill -s "$stop_arg" -- "-$STEP_PID" 2>/dev/null || kill -s "$stop_arg" "$STEP_PID" 2>/dev/null || true
      outcome="stop-signal $stop_arg sent" ;;
    command)
      stop_rc=0
      FM_BUDGET_STEP_PID=$STEP_PID bash -c "$stop_arg" || stop_rc=$?
      outcome="stop-command exited $stop_rc" ;;
    escalate-only)
      report_over_budget "$status" "escalate-only (captain-approved), step still running"
      CHILD_RC=0
      wait "$STEP_PID" || CHILD_RC=$?
      exit "$CHILD_RC" ;;
  esac
  if wait_step_until $(($(date +%s) + STOP_WAIT_SECS)); then
    outcome="$outcome, step exited $CHILD_RC"
  else
    outcome="$outcome, step still running ${STOP_WAIT_SECS}s later"
  fi
  report_over_budget "$status" "$outcome"
  exit 124
}

# ---- backstop --------------------------------------------------------------

cmd_backstop() {
  [ "$#" -eq 0 ] || die "backstop takes no arguments"
  resolve_dirs
  local rec dir task step seconds started offset pid wrapper stop_started now due note status wrapper_alive step_alive
  now=$(date +%s)
  for rec in "$STATE"/*.budget/*; do
    [ -f "$rec" ] || continue
    dir=${rec%/*}
    task=${dir##*/}
    task=${task%.budget}
    step=${rec##*/}
    [ -e "$STATE/$task.meta" ] || continue
    seconds=$(record_get "$rec" seconds)
    started=$(record_get "$rec" started)
    offset=$(record_get "$rec" offset)
    pid=$(record_get "$rec" pid)
    wrapper=$(record_get "$rec" wrapper)
    stop_started=$(record_get "$rec" stop_started)
    case "$seconds$started$offset" in ''|*[!0-9]*) continue ;; esac
    wrapper_alive=0 step_alive=0
    [ -z "$wrapper" ] || ! kill -0 "$wrapper" 2>/dev/null || wrapper_alive=1
    [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null || step_alive=1
    due=$((started + seconds))
    if [ "$now" -lt "$due" ] && [ "$wrapper_alive" -eq 0 ] && [ "$step_alive" -eq 0 ]; then
      rm -f "$rec"
      continue
    fi
    [ "$wrapper_alive" -eq 0 ] || due=$((due + BACKSTOP_GRACE_SECS))
    [ "$now" -ge "$due" ] || continue
    status="$STATE/$task.status"
    budget_key_seen "$status" "$offset" "budget-$step" && continue
    if [ "$wrapper_alive" -eq 1 ]; then
      if [ -n "$stop_started" ]; then
        note="supervisor backstop: stop action running since $((now - stop_started))s ago"
      else
        note="supervisor backstop: the deadline wrapper is alive but has not stopped the step"
      fi
    else
      note="supervisor backstop: the deadline wrapper is gone, so no stop action ran"
    fi
    if [ "$step_alive" -eq 1 ]; then
      note="$note; step pid $pid still running"
    else
      note="$note; step pid ${pid:-unknown} not running"
    fi
    append_over_budget "$status" "$step" "$seconds" "$note"
    printf 'budget backstop: %s %s over budget %ss\n' "$task" "$step" "$seconds"
  done
}

case "${1:-}" in
  -h|--help) usage ;;
  parse) shift; cmd_parse "$@" ;;
  run) shift; cmd_run "$@" ;;
  backstop) shift; cmd_backstop "$@" ;;
  project-check) shift; cmd_project_check "$@" ;;
  *) usage >&2; exit 2 ;;
esac
