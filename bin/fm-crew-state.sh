#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate answers a keyed decision
# or blocker, fm-send appends a resolved event at answer time, but that event
# still does not describe the crew's current state as it resumes, fixes, or
# re-validates. This helper never infers the current state from a tail of the log:
# it reads the authoritative source (a no-mistakes run-step attributed under
# bin/fm-nm-run-lib.sh's contract, else the pane busy-signature) and reconciles
# the possibly-stale log against it. State selection is deterministic and
# read-only apart from local-only accepted-head recording below.
# A ship `done` is accepted only through the delivery gate in emit(): a clean
# worktree, complete acceptance evidence (bin/fm-receipt-check.sh), pr= recorded
# by bin/fm-pr-check.sh for the PR modes or a clean checked-out fm/<id> branch
# for local-only. For a local-only ready report, this helper records the branch's
# full commit id as local_done_head= in task metadata and appends the ready
# report with an [accepted local_done_head=<full commit id>] suffix to the
# status log. Re-reading that accepted report preserves the pin and refuses a
# moved head; a fresh valid ready report can replace the pin.
# Landing rechecks that exact head.
# A direct-PR or local-only ship `done` also passes the named-head gate owned by
# bin/fm-worktree-clean-lib.sh: while the worker copy's HEAD exists only in that
# copy, the claim reads parked rather than done. A direct-PR task whose PR has
# a recorded merge outcome (bin/fm-pr-lib.sh's merge-notified marker matching
# pr=) skips that gate, so a merged task never flips back from done to parked.
# A checks-green reading names the run's PR URL, so an unregistered green PR
# can be registered from this line without a worker report.
# For no-mistakes, it also applies the ask-user decision audit owned by
# bin/fm-nm-run-lib.sh when a recorded or attributed full run is available;
# absence of that identity does not itself refuse done. PR-ready registration
# owns the required audit before recording the PR.
#
# The determinism lives entirely here - only run-step / pane / log reads plus
# fixed mapping logic, no heuristics and no LLM. Output is one stable, parseable,
# token-tight line firstmate can read every heartbeat:
#
#   state: <working|parked|done|blocked|paused|failed|unknown> · source: <run-step|pane|status-log|none> · <detail>
#
# Logic, in order:
#   1. Resolve worktree + backend target + kind from state/<id>.meta.
#   2. Attribute an active or terminal no-mistakes run under the branch, head,
#      pipeline-custody, and newest-first rules owned by bin/fm-nm-run-lib.sh.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working,
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/checks-passed/passed-with-override/passed-with-skips -> done,
#      failed/cancelled -> failed. passed-with-override is a passing outcome
#      carrying an explicitly approved Test or CI exception (no-mistakes' own
#      vocabulary), read identically to a clean passed. passed-with-skips is
#      also a passing outcome (publication or CI verification was
#      automatically skipped, no-mistakes' own vocabulary), read as done but
#      with that skip kept visible in the detail, unlike a clean passed.
#      EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a full ci-step log check overrides working -> done once checks read
#      green, so a green PR is never silently read as still-validating.
#      A log whose last marker reports no CI checks reads working as
#      no-checks instead, because nothing verified the PR, and the crew's own
#      checks-green report is not promoted over it.
#   3. Reconcile the status log: if its last line says needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked.
#   4. No run for this crew (pre-validation, or kind=scout): fall back to the
#      recorded backend's pane busy state, then the status log's last line only
#      when its verb maps to a recognized run-state. Decision-only events such as
#      `resolved` never become current state or detail.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log. On tmux and herdr, which own a
#      recovery-grade classifier, only its positive death evidence reads as gone
#      (the endpoint is authoritatively absent, or its pane holds no agent); an
#      endpoint that merely failed to answer reports unknown · none as
#      unreachable, and an alive endpoint whose scrollback read failed is still
#      classified by step 4. Backends with no classifier keep reading a failed
#      capture as gone. The fallback's own comment owns the per-verdict rules.
#
# Always exits 0 on a successful read regardless of state; exit 2 only on a
# usage error (no id). A valid local-only ready report may pin its branch head.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-worktree-clean-lib.sh
. "$SCRIPT_DIR/fm-worktree-clean-lib.sh"

ID=${1:-}
[ -n "$ID" ] || { echo "usage: fm-crew-state.sh <id>" >&2; exit 2; }

META="$STATE/$ID.meta"
LOG="$STATE/$ID.status"
NM_TIMEOUT=${FM_CREW_STATE_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac
# How many of the most recent `no-mistakes runs` rows the cross-branch fallback
# (nm_runs_status_for_branch, below) scans. Generous enough to still find a
# branch's own run on a busy multi-crew fleet without listing the entire
# history every call.
FM_CREW_STATE_RUNS_LIMIT=${FM_CREW_STATE_RUNS_LIMIT:-200}
case "$FM_CREW_STATE_RUNS_LIMIT" in ''|*[!0-9]*) FM_CREW_STATE_RUNS_LIMIT=200 ;; esac
SEP=' · '

# Emit the one canonical line and exit 0. Detail is optional.
emit() {  # <state> <source> [detail]
  local state=$1 source=$2 detail=${3:-} gate_detail line mode pr audit_run audit_rc audit_status audit_out audit_reason
  if [ "$state" = 'done' ] && [ "${KIND:-}" = ship ]; then
    if ! fm_worktree_is_clean "${WT:-}"; then
      state=parked
      source=validation-gate
      detail='worktree is dirty or could not be inspected'
    fi
  fi
  if [ "$state" = 'done' ] && [ "${KIND:-}" = ship ]; then
    gate_detail=$(ship_done_evidence_gate "$ID" ship) || {
      state=parked
      source=evidence-gate
      detail=$gate_detail
    }
  fi
  if [ "$state" = 'done' ] && [ "${KIND:-}" = ship ]; then
    mode=$(meta_value mode)
    pr=$(meta_value pr)
    case "$mode" in
      no-mistakes|direct-PR)
        if [ -z "$pr" ]; then
          state=parked
          source=delivery-gate
          detail="PR not registered; run fm-pr-check on the PR-ready report${RUN_PR_URL:+: $RUN_PR_URL}"
        fi
        ;;
      local-only)
        if [ "${CREW_BRANCH:-}" != "fm/$ID" ]; then
          state=parked
          source=delivery-gate
          detail="branch fm/$ID is not checked out"
        fi
        ;;
    esac
  fi
  if [ "$state" = 'done' ] && [ "${KIND:-}" = ship ]; then
    case "$mode" in
      direct-PR|local-only)
        if [ "$mode" = local-only ] || ! pr_merge_recorded "$pr"; then
          gate_detail=$(fm_worktree_named_head_gate "${WT:-}" "$(meta_value project)" "$mode") || {
            state=parked
            source=delivery-gate
            detail=$gate_detail
          }
        fi
        ;;
    esac
  fi
  if [ "$state" = 'done' ] && [ "${KIND:-}" = ship ] && [ "$mode" = local-only ] \
    && [ "$(status_line_verb "${LOG_LINE:-}")" = 'done' ]; then
    if ! status_done_line_has_artifact "$LOG_LINE" ship local-only "$ID"; then
      state=parked
      source=delivery-gate
      detail='local-only done report must say ready in branch'
    else
      gate_detail=$(pin_local_done_head) || {
        state=parked
        source=delivery-gate
        detail=$gate_detail
      }
    fi
  fi
  # The done-time ask-user decision audit: the same predicate PR-ready applies,
  # against the recorded nm_run_id or, before registration, the attributed run.
  if [ "$state" = 'done' ] && [ "${KIND:-}" = ship ] && [ "$mode" = no-mistakes ]; then
    audit_run=$(meta_value nm_run_id)
    if [ -z "$audit_run" ] && [ "${HAVE_RUN:-0}" = 1 ] && [ "${RUN_SOURCE:-}" = full ]; then
      audit_run=$(strip_quotes "$(nm_field id)")
    fi
    if [ -n "$audit_run" ]; then
      audit_status=
      if [ "${HAVE_RUN:-0}" = 1 ] && [ "${RUN_SOURCE:-}" = full ] \
        && [ "$(strip_quotes "$(nm_field id)")" = "$audit_run" ]; then
        audit_status=$RUN_OUT
      fi
      audit_rc=0
      audit_out=$(fm_nm_ask_user_decisions "$WT" "$NM_TIMEOUT" "$audit_run" "$LOG" "$audit_status") || audit_rc=$?
      if [ "$audit_rc" -eq 1 ]; then
        state=parked
        source=decision-gate
        detail="run $audit_run resolved ask-user findings without matching firstmate decisions"
      elif [ "$audit_rc" -ne 0 ]; then
        audit_reason=${audit_out%%$'\n'*}
        state=parked
        source=decision-gate
        detail="run $audit_run ask-user decision evidence could not be read${audit_reason:+: $audit_reason}"
      fi
    fi
  fi
  line="state: $state${SEP}source: $source"
  [ -n "$detail" ] && line="$line${SEP}$detail"
  printf '%s\n' "$line"
  exit 0
}

# --- meta resolution --------------------------------------------------------

[ -f "$META" ] || emit unknown none "no metadata for $ID"

meta_value() {  # <key>
  grep "^$1=" "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

pr_merge_recorded() {  # <pr-url>
  # shellcheck source=bin/fm-pr-lib.sh
  command -v fm_pr_poll_merge_already_notified >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-pr-lib.sh"
  fm_pr_url_parse "$1" || return 1
  fm_pr_poll_merge_already_notified "$STATE" "$ID" \
    "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"
}

pin_local_done_head() (
  local project current control lock tmp count recorded captured
  project=$(meta_value project)
  [ -n "$project" ] || { printf 'local-only project is missing from task metadata'; return 1; }
  captured=$(cat "$META") || { printf 'task metadata could not be read'; return 1; }
  [ "$LOG_LINE" = "$(log_last_line)" ] \
    || { printf 'local-only ready report changed before its head was recorded'; return 1; }
  control="$STATE/.control-$ID.lock"
  lock=$(fm_meta_lock_path "$META") || { printf 'task metadata lock path is invalid'; return 1; }
  fm_lock_acquire_wait "$control" || { printf 'task control lock could not be acquired'; return 1; }
  fm_lock_acquire_wait "$lock" || {
    fm_lock_release "$control" || true
    printf 'task metadata lock could not be acquired'
    return 1
  }
  tmp=
  trap '[ -z "$tmp" ] || rm -f -- "$tmp"; fm_lock_release "$lock" || true; fm_lock_release "$control" || true' EXIT
  [ -f "$META" ] && [ ! -L "$META" ] && [ "$(cat "$META")" = "$captured" ] \
    || { printf 'task metadata changed before the local done head was recorded'; return 1; }
  [ "$(grep '^project=' "$META" | cut -d= -f2-)" = "$project" ] \
    || { printf 'task project changed before the local done head was recorded'; return 1; }
  [ "$LOG_LINE" = "$(log_last_line)" ] \
    || { printf 'local-only ready report changed before its head was recorded'; return 1; }
  current=$(git -C "$project" rev-parse --verify --quiet "refs/heads/fm/$ID^{commit}" 2>/dev/null) \
    || { printf 'local-only task branch fm/%s is missing from the project' "$ID"; return 1; }
  count=$(awk -F= '$1 == "local_done_head" { n++ } END { print n+0 }' "$META")
  recorded=$(grep '^local_done_head=' "$META" | cut -d= -f2- || true)
  case "$LOG_LINE" in
    *' [accepted local_done_head='*']')
      [ "$count" -eq 1 ] && [ "$recorded" = "$current" ] \
        && [ "${LOG_LINE##* [accepted local_done_head=}" = "$recorded]" ] \
        || { printf 'branch fm/%s differs from the recorded local done head; task must report ready again' "$ID"; return 1; }
      return 0
      ;;
  esac
  tmp=$(mktemp "$STATE/.local-done-$ID.XXXXXX") \
    || { printf 'local done head could not be written to task metadata'; return 1; }
  { sed '/^local_done_head=/d' "$META" && printf '\nlocal_done_head=%s\n' "$current"; } > "$tmp" \
    || { printf 'local done head could not be written to task metadata'; return 1; }
  mv -f -- "$tmp" "$META" \
    || { printf 'local done head could not be saved to task metadata'; return 1; }
  tmp=
  printf '%s [accepted local_done_head=%s]\n' "$LOG_LINE" "$current" >> "$LOG" \
    || { printf 'local done head acceptance could not be recorded in the status log'; return 1; }
)

WT=$(meta_value worktree)
KIND=$(meta_value kind)
HARNESS=$(meta_value harness)
MODE=$(meta_value mode)
[ -n "$KIND" ] || KIND=ship
if [ "$KIND" = ship ]; then
  MODE_COUNT=$(grep -c '^mode=' "$META" 2>/dev/null || true)
  if [ "$MODE_COUNT" -ne 1 ]; then
    emit unknown metadata-gate "ship metadata must record exactly one delivery mode"
  fi
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    *) emit unknown metadata-gate "ship metadata has an invalid delivery mode" ;;
  esac
fi

# A torn-down (or never-created) worktree has no current state to read.
if [ -z "$WT" ] || [ ! -d "$WT" ]; then
  emit unknown none "worktree gone (torn down?)"
fi
if [ "$KIND" = ship ] && [ "$MODE" = local-only ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
fi

# --- status log ------------------------------------------------------------

# Last non-empty status line, and its verb under the shared structured-or-legacy parser.
log_last_line() {
  [ -f "$LOG" ] || return 1
  grep -v '^[[:space:]]*$' "$LOG" 2>/dev/null | tail -1
}
# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
map_log_state() {  # <line>
  if status_is_paused "$1"; then
    echo paused
    return
  fi
  case "$(status_line_verb "$1")" in
    working)        echo working ;;
    needs-decision) echo parked ;;
    blocked)        echo blocked ;;
    done)           echo "done" ;;
    failed)         echo failed ;;
    *)              echo unknown ;;
  esac
}

LOG_LINE=$(log_last_line || true)
LOG_VERB=$(status_line_verb "$LOG_LINE")

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown. Backend-aware
# (fm_backend_of_meta defaults absent backend= to tmux, the P1 contract): a
# herdr task is read through fm_backend_capture instead of a bare tmux probe.
TASK_BACKEND=$(fm_backend_of_meta "$META")
BACKEND_TARGET=$(fm_backend_target_of_meta "$META")
EXPECTED_LABEL="fm-$ID"
pane_readable() {  # <target>
  case "$TASK_BACKEND" in
    tmux) tmux display-message -p -t "$1" '#{pane_id}' >/dev/null 2>&1 ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>". A converted
# adapter answers from its own lifecycle record; Grok answers from its
# isolated rendered-tail fallback; a herdr crew's native `busy` is accepted
# when no record exists, but its native `idle` is NOT, because agent.get
# reports generation state (idle while a crew blocks on its own long-running
# foreground tool call) rather than turn state.
crew_busy_verdict() {  # <target>
  local tail40=''
  case "$HARNESS" in
    grok*) tail40=$(fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null) || tail40='' ;;
  esac
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "$tail40"
}

# --- no-mistakes run lookup (authoritative when a run matches this branch) --
# trim, strip_quotes, the bounded nm_run call, nm_field's TOON parse, and the
# attribution helpers below are thin wrappers over the ONE owner in
# bin/fm-nm-run-lib.sh, shared with fm-teardown.sh's pre-teardown run abort.

trim() { fm_nm_trim "$@"; }
strip_quotes() { fm_nm_strip_quotes "$@"; }
nm_run() {  # <args...>
  fm_nm_run "$WT" "$NM_TIMEOUT" "$@"
}

# Scalar value of a TOON key in the captured run output ($RUN_OUT).
RUN_OUT=""
nm_field() {  # <key>
  fm_nm_field "$RUN_OUT" "$1"
}
# Finding count from a findings[N]{...} table header; empty when none.
nm_findings_count() {
  printf '%s\n' "$RUN_OUT" | grep -oE 'findings\[[0-9]+\]' | head -1 | grep -oE '[0-9]+'
}
nm_gate_step_row() {
  local row step rest status findings
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*[^,]+,[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  step=$(trim "${row%%,*}")
  rest=${row#*,}
  status=$(strip_quotes "$(trim "${rest%%,*}")")
  rest=${rest#*,}
  findings=$(trim "${rest%%,*}")
  printf '%s|%s|%s' "$step" "$status" "$findings"
}
nm_gate_status() {
  local s row
  s=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*(status|state):[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*$' | head -1)
  if [ -n "$s" ]; then
    s=$(strip_quotes "$(trim "${s#*:}")")
    printf '%s' "$s"
    return
  fi
  row=$(nm_gate_step_row)
  [ -n "$row" ] && { row=${row#*|}; printf '%s' "${row%%|*}"; }
}
nm_has_gate() {
  printf '%s\n' "$RUN_OUT" | grep -Eq '^[[:space:]]*gate:[[:space:]]*'
}
nm_gate_line_name() {
  local gate step
  gate=$(strip_quotes "$(nm_field gate)")
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  step=$(printf '%s\n' "$RUN_OUT" | sed -n '/^[[:space:]]*gate:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]*step:[[:space:]]*\(.*\)/\1/p' | head -1)
  step=$(strip_quotes "$step")
  [ -n "$step" ] && printf '%s' "$step"
}
nm_gate_name() {
  local gate row
  gate=$(nm_gate_line_name)
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] && printf '%s' "${row%%|*}"
}
nm_gate_findings_count() {
  local f row rest
  f=$(nm_findings_count)
  [ -n "$f" ] && { printf '%s' "$f"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] || return 0
  rest=${row#*|}
  rest=${rest#*|}
  rest=${rest%%|*}
  case "$rest" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$rest"
}
# 0 when the gate's own findings table holds at least one row whose `action`
# column is exactly `ask-user` - the pipeline's own record that this gate's
# answer is owed by a HUMAN, not by the crewmate (the gate's shape -
# awaiting_approval, fix_review, awaiting_agent - is reported parked in every
# case and does not by itself say who owes the answer; only a findings row whose
# `action` column is exactly `ask-user` does).
#
# Read POSITIONALLY, the way nm_gate_step_row above reads its row: locate the
# `findings[N]{...}` header, take the index of the `action` column from it, walk
# each of the N rows that follow to that index, and compare for EQUALITY. A
# substring search over the run payload cannot make this distinction - the
# trailing `description` column is free text that routinely quotes finding
# actions, and the payload also carries the branch name and step names, so a
# gate owed the crewmate's own answer would match just as readily as one owed a
# human. Column order is read from the header rather than assumed, so a table
# that grows a column keeps answering correctly. Both the header match and the
# row scan require the BRACE, so the count, the index and the rows all come from
# the same block: an earlier unbraced `findings[N]:` line from a resolved round
# must not supply the rows while the braced gate table supplies the index, which
# would read the wrong block's rows at the right block's offset
# (tests/fm-crew-state.test.sh's unbraced-precursor case pins it).
#
# Reading the index out of the header and then walking RAW COMMAS to it is only
# positional in name: the walk is sound only while every column before `action`
# is comma-free, and the producer does not quote commas inside `description`
# (tests/fm-crew-state.test.sh's own fixture proves it). A header ordering that
# puts free text before `action` would therefore let a row's description mint
# the marker - silently, with no error - which is the same class of hole the
# positional derivation exists to close, arriving by a different route. So the
# columns preceding `action` are checked against a WHITELIST of names this table
# is known to carry as short comma-free scalars, and anything else refuses:
# a whitelist rather than a blacklist of free-text names, because an unknown
# column must read as unsafe rather than as safe. When the table's shape is not
# provably safe the correct answer is the noisy one - a crewmate that went quiet
# before answering its own gate is the failure that must never be silenced.
nm_gate_awaits_human_decision() {
  local header count cols idx i name field rows row rest
  header=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*findings\[[0-9]+\]\{[^}]*\}:' | head -1)
  [ -n "$header" ] || return 1
  count=$(printf '%s' "$header" | sed -n 's/^[[:space:]]*findings\[\([0-9][0-9]*\)\].*/\1/p')
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -gt 0 ] || return 1
  cols=$(printf '%s' "$header" | sed -n 's/^[^{]*{\([^}]*\)}.*/\1/p')
  [ -n "$cols" ] || return 1
  idx=0
  i=0
  while [ -n "$cols" ]; do
    i=$((i + 1))
    name=$(strip_quotes "$(trim "${cols%%,*}")")
    if [ "$name" = action ]; then idx=$i; break; fi
    case "$name" in
      id|severity|file|line) ;;
      *) return 1 ;;
    esac
    case "$cols" in *,*) cols=${cols#*,} ;; *) cols='' ;; esac
  done
  [ "$idx" -gt 0 ] || return 1
  rows=$(printf '%s\n' "$RUN_OUT" \
    | awk -v n="$count" 'f { print; if (++c >= n) exit; next } /^[[:space:]]*findings\[[0-9]+\]\{/ { f = 1 }')
  while IFS= read -r row; do
    case "$row" in *,*) ;; *) continue ;; esac
    rest=$row
    i=1
    while [ "$i" -lt "$idx" ]; do
      field=${rest%%,*}
      case "$field" in *'"'*|*"'"*) rest=''; break ;; esac
      case "$rest" in *,*) rest=${rest#*,} ;; *) rest=''; break ;; esac
      i=$((i + 1))
    done
    [ -n "$rest" ] || continue
    field=$(strip_quotes "$(trim "${rest%%,*}")")
    [ "$field" = ask-user ] && return 0
  done <<EOF
$rows
EOF
  return 1
}
log_reports_ci_ready() {
  [ "$LOG_VERB" = "done" ] || return 1
  case "$(status_line_note "$LOG_LINE")" in
    *PR*"checks green"*|*"checks green"*PR*) return 0 ;;
    *) return 1 ;;
  esac
}

nm_ci_step_status() {
  local row rest
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  rest=${row#*,}
  strip_quotes "$(trim "${rest%%,*}")"
}

nm_effective_ci_step_status() {
  local step_status
  if [ "${RUN_STATUS:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  step_status=$(nm_ci_step_status)
  if [ -n "$step_status" ]; then
    printf '%s' "$step_status"
    return 0
  fi
  if [ "${RUN_STATUS:-}" = ci ]; then
    printf 'running'
  fi
}

nm_ci_checks_state() {
  local run_id
  run_id=$(strip_quotes "$(nm_field id)")
  fm_nm_ci_checks_state "$WT" "$NM_TIMEOUT" "$run_id"
}

# The attributed run's own PR URL, or nothing when it reports none.
run_pr_url() {
  local url
  url=$(strip_quotes "$(nm_field pr)")
  case "$url" in https://*) printf '%s' "$url" ;; esac
}

# Coarse fallback for cross-branch attribution. `no-mistakes axi status` (bare)
# reports the active-or-most-recent run for the CURRENT branch when one
# exists, else falls back to some other branch's run purely as informational
# display (verified empirically: querying a worktree with its own active run
# reliably returns that run, even under concurrent load from several other
# validating crews on the same underlying repo). A crew whose branch genuinely
# has no run yet therefore sees another branch's answer here.
#
# This fallback used to shell out to `no-mistakes axi` (bare, no subcommand)
# expecting a `runs[N]{id,branch,status,...}:` TOON table and re-query the
# matched id via `axi status --run <id>`. Verified against the real installed
# CLI (v1.32.2): the `axi` surface exposes only abort/logs/respond/run/status -
# there is no runs-listing subcommand under `axi` at all, so that table never
# appears and the lookup was silently dead code; whenever the bare `axi
# status` answer was not this crew's own branch, attribution always failed and
# the caller fell straight through to the pane/log fallback below. (The
# PRIMARY cause of the 2026-07 herdr false-surface incidents turned out to be
# a separate bug in bin/fm-watch.sh's stale_is_terminal precedence - see that
# file's history - but this cross-branch path was independently confirmed
# dead code and is worth having actually work.)
#
# The real run-listing command is the top-level `no-mistakes runs` (verified:
# `no-mistakes --help` lists it separately from `axi`). It is plain, human-
# oriented text - no run id, no JSON/TOON, newest-first, columns
# "<status> <branch> <short-sha> <date> [<pr-url>]" separated by runs of
# spaces (verified: no quoting, so splitting on the first two whitespace runs
# is exact) - but branch + coarse status is exactly what this predicate needs:
# is a run for THIS branch active right now. Echoes the first (most recent)
# matching row's status word (running/completed/cancelled/failed), or empty
# when the branch has no run within FM_CREW_STATE_RUNS_LIMIT rows.
nm_runs_status_for_branch() {  # <branch>
  local branch=$1 out row st rest br sha
  out=$(nm_run runs --limit "$FM_CREW_STATE_RUNS_LIMIT")
  [ -n "$out" ] || return 0
  while IFS= read -r row; do
    row=$(trim "$row")
    [ -n "$row" ] || continue
    st=${row%% *}
    rest=${row#* }
    rest=$(trim "$rest")
    br=${rest%% *}
    rest=${rest#* }
    rest=$(trim "$rest")
    sha=${rest%% *}
    if [ "$br" = "$branch" ]; then
      # Same code-identity rule as axi status: skip a same-branch row whose
      # short-sha does not match this worktree (rewritten or advanced tip).
      if ! nm_coarse_head_matches_worktree "$sha"; then
        # An UNRESOLVABLE head is unknown attribution, not a proven
        # mismatch. Stop instead of surfacing an older, superseded row;
        # the caller's pane/log fallback can answer without misattribution.
        fm_nm_head_resolvable "$WT" "$sha" || return 0
        continue
      fi
      printf '%s' "$st"
      return 0
    fi
  done <<< "$out"
  return 0
}

# CREW_BRANCH is empty at detached HEAD (a just-spawned crew, or a scout's
# scratch worktree); with no branch there is no run to attribute to this crew.
CREW_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)

# 0 if the active axi-status run's head field matches this worktree's code
# identity. Branch match is a precondition (caller). Rule owned by
# fm_nm_head_matches_worktree in bin/fm-nm-run-lib.sh.
nm_run_head_matches_worktree() {
  local run_head
  run_head=$(strip_quotes "$(nm_field head)")
  fm_nm_head_matches_worktree "$WT" "$run_head"
}

# Coarse runs-list rows are "<status> <branch> <short-sha> ...". 0 if the short
# sha for this branch row matches the worktree head under the same rules as
# nm_run_head_matches_worktree (equal, or local is ancestor of run tip).
nm_coarse_head_matches_worktree() {  # <short-sha>
  fm_nm_head_matches_worktree "$WT" "$1"
}

HAVE_RUN=0
# RUN_SOURCE distinguishes the two ways HAVE_RUN=1 can happen: "full" means
# $RUN_OUT is real `axi status` TOON with step/gate detail; "coarse" means only
# a bare status word came back from the runs-list fallback above, so the
# run-step block below skips the TOON field parsing entirely for this crew.
RUN_SOURCE=full
COARSE_STATUS=""
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree, so skip the lookup for them and read state from pane/log directly.
if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ] && [ -n "$CREW_BRANCH" ] && command -v no-mistakes >/dev/null 2>&1; then
  RUN_OUT=$(nm_run axi status)
  if [ -n "$RUN_OUT" ]; then
    run_branch=$(strip_quotes "$(nm_field branch)")
    # Head equality, or the pipeline-owned-active exemption: while the
    # pipeline owns this branch, the daemon's own branch attribution is
    # authoritative and the lane head need not be a git object here
    # (fm_nm_run_is_pipeline_owned_active in bin/fm-nm-run-lib.sh).
    if [ -n "$run_branch" ] && [ "$run_branch" = "$CREW_BRANCH" ] \
      && { nm_run_head_matches_worktree || fm_nm_run_is_pipeline_owned_active "$RUN_OUT"; }; then
      HAVE_RUN=1
    else
      # The active-or-most-recent run is for another branch, or its same-branch
      # attribution failed (the CLI is alive and answered) - try the coarse
      # fallback.
      # Deliberately nested inside `[ -n "$RUN_OUT" ]`: an empty/timed-out
      # primary call means the CLI itself did not respond, so retrying it
      # immediately with a second bounded call would just double the wait
      # for no better answer.
      COARSE_STATUS=$(nm_runs_status_for_branch "$CREW_BRANCH")
      if [ -n "$COARSE_STATUS" ]; then
        HAVE_RUN=1
        RUN_SOURCE=coarse
      fi
    fi
  fi
fi

# --- run-step authoritative path -------------------------------------------

if [ "$HAVE_RUN" = 1 ]; then
  RUN_STATE=working
  RUN_DETAIL=""
  CI_STEP_STATUS=""
  CI_LOG_STATE=""
  RUN_STATUS=""
  if [ "$RUN_SOURCE" = coarse ]; then
    # No step/gate detail is available from the plain runs list - only ever
    # true/working, done, or failed. A crew genuinely parked at a gate still
    # gets full detail once `axi status` reports its own branch again (e.g.
    # once its own step is the most-recently-touched one), and its own
    # needs-decision/blocked status-log append (a captain-relevant VERB) is
    # surfaced through signal_reason_is_actionable regardless of this
    # coarse-vs-full distinction, so a real gate is never silently missed.
    case "$COARSE_STATUS" in
      running)   RUN_STATE=working; RUN_DETAIL="validating (background run)" ;;
      completed) RUN_STATE="done";  RUN_DETAIL="run completed" ;;
      failed)    RUN_STATE=failed;  RUN_DETAIL="run failed" ;;
      cancelled) RUN_STATE=failed;  RUN_DETAIL="run cancelled" ;;
      *)         RUN_STATE=unknown; RUN_DETAIL="runs list status: $COARSE_STATUS" ;;
    esac
  else
    status=$(strip_quotes "$(nm_field status)")
    RUN_STATUS=$status
    outcome=$(strip_quotes "$(nm_field outcome)")
    awaiting=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*awaiting_agent:' | head -1 || true)
    gate_status=$(nm_gate_status)
    has_gate=0
    nm_has_gate && has_gate=1

    if [ -n "$outcome" ]; then
      case "$outcome" in
        passed|passed-with-override) RUN_STATE="done"; RUN_DETAIL="run passed: PR merged/closed" ;;
        passed-with-skips) RUN_STATE="done"; RUN_DETAIL="run passed: PR merged/closed (publication/CI verification skipped)" ;;
        checks-passed)
          RUN_STATE="done"; RUN_DETAIL="checks green: PR ready for review"
          RUN_PR_URL=$(run_pr_url)
          [ -z "$RUN_PR_URL" ] || RUN_DETAIL="$RUN_DETAIL: $RUN_PR_URL"
          ;;
        failed)        RUN_STATE=failed; RUN_DETAIL="run failed" ;;
        cancelled)     RUN_STATE=failed; RUN_DETAIL="run cancelled" ;;
        *)             RUN_STATE=unknown; RUN_DETAIL="outcome: $outcome" ;;
      esac
    elif [ -n "$awaiting" ] || [ "$status" = awaiting_approval ] || [ "$status" = fix_review ] || [ -n "$gate_status" ] || [ "$has_gate" = 1 ]; then
      if [ "$has_gate" = 1 ]; then
        gate=$(nm_gate_line_name)
      else
        gate=$(nm_gate_name)
      fi
      [ -n "$gate" ] || gate=$status
      [ -n "$gate" ] || gate=gate
      RUN_STATE=parked
      RUN_DETAIL="parked at $gate"
      fcount=$(nm_gate_findings_count)
      [ -n "$fcount" ] && RUN_DETAIL="$RUN_DETAIL: $fcount finding(s)"
      # Its own ${SEP} component, not free text inside the detail: consumers
      # compare a whole component for equality, so nothing a gate name or a
      # later note happens to contain can mint it.
      if nm_gate_awaits_human_decision; then
        RUN_DETAIL="$RUN_DETAIL${SEP}${FM_GATE_HUMAN_DECISION:-ask-user: authority decision}"
      fi
      run_id=$(strip_quotes "$(nm_field id)")
      [ -z "$run_id" ] || RUN_DETAIL="$RUN_DETAIL${SEP}run: $run_id"
    else
      case "$status" in
        ci)             RUN_STATE=working; RUN_DETAIL="ci running" ;;
        running|fixing) RUN_STATE=working; RUN_DETAIL="validating ($status)" ;;
        completed)      RUN_STATE="done"; RUN_DETAIL="run completed" ;;
        failed)         RUN_STATE=failed;  RUN_DETAIL="run failed" ;;
        cancelled)      RUN_STATE=failed;  RUN_DETAIL="run cancelled" ;;
        "")             RUN_STATE=working; RUN_DETAIL="run active" ;;
        *)              RUN_STATE=working; RUN_DETAIL="run active ($status)" ;;
      esac
      if [ "$RUN_STATE" = working ]; then
        CI_STEP_STATUS=$(nm_effective_ci_step_status)
        case "$CI_STEP_STATUS" in
          running)
            CI_LOG_STATE=$(nm_ci_checks_state)
            if [ "$CI_LOG_STATE" = green ]; then
              RUN_STATE="done"
              RUN_DETAIL="checks green: PR ready for review (still monitoring for merge/close)"
              # The run's own PR URL makes this reading actionable when the
              # worker never reported it and no pr= is recorded yet.
              RUN_PR_URL=$(run_pr_url)
              [ -z "$RUN_PR_URL" ] || RUN_DETAIL="$RUN_DETAIL: $RUN_PR_URL"
            elif [ "$CI_LOG_STATE" = no-checks ]; then
              RUN_DETAIL="no CI checks reported (or repository declares no CI): nothing has verified the PR (still monitoring for merge/close)"
            fi
            ;;
          fixing)
            CI_LOG_STATE=not-ready
            ;;
        esac
      fi
    fi
  fi

  if [ "$RUN_STATE" = working ] && log_reports_ci_ready; then
    if [ "$RUN_SOURCE" = coarse ]; then
      emit "done" status-log "$(status_line_note "$LOG_LINE")${SEP}run still monitoring PR"
    fi
    [ -n "$CI_STEP_STATUS" ] || CI_STEP_STATUS=$(nm_effective_ci_step_status)
    if [ "$RUN_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    elif [ "$CI_STEP_STATUS" = running ] && [ -z "$CI_LOG_STATE" ]; then
      CI_LOG_STATE=$(nm_ci_checks_state)
    elif [ "$CI_STEP_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    fi
    if [ "$CI_LOG_STATE" != not-ready ] && [ "$CI_LOG_STATE" != no-checks ]; then
      emit "done" status-log "$(status_line_note "$LOG_LINE")${SEP}run still monitoring PR"
    fi
  fi

  # Reconcile the status log. A needs-decision/blocked log line that the run-step
  # has moved past (anything but a genuinely parked run) is deterministically
  # stale: the gate resolved and the run resumed or finished.
  case "$LOG_VERB" in
    needs-decision|blocked)
      if [ "$RUN_STATE" != parked ]; then
        if [ "$RUN_STATE" = working ]; then
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded by active run"
        else
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded (run $RUN_STATE)"
        fi
      fi
      ;;
  esac

  emit "$RUN_STATE" run-step "$RUN_DETAIL"
fi

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so only positive evidence that the target is gone may
# read as death - a backend that failed to answer is unknown, never death, for
# both classifier-backed backends (tmux and herdr) - and every death-class
# verdict reports unknown rather than trusting a possibly-stale status log as
# the current state.
[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
if ! pane_readable "$BACKEND_TARGET"; then
  # A failed probe is not itself evidence the pane is gone: the herdr CLI can
  # error or stall under load, and tmux can fail to be executed at all (a
  # trimmed PATH) or answer non-definitively, while the pane is alive - a busy
  # box would otherwise score dozens of live claims dead. Both backends own a
  # recovery-grade classifier (fm_backend_agent_state), which separates the
  # outcomes:
  #   missing - the endpoint is authoritatively absent: herdr's pane get
  #             answered pane_not_found; tmux's successful window inventory
  #             omitted the exact recorded window, or tmux gave one of its
  #             definitive no-session/no-server/no-socket responses (which
  #             fm_backend_tmux_agent_state owns as death, since fm-bootstrap
  #             and fm-session-start depend on it to license a respawn after a
  #             genuine server death - a socket-connection failure is NOT
  #             covered by the unknown-never-death rule above).
  #   dead    - the endpoint exists but confidently has no agent (herdr's agent
  #             get answered agent_not_found; tmux's readable foreground process
  #             group is nothing but shells), still positive death evidence.
  #   alive   - the endpoint and its agent answered and only the heavy
  #             scrollback read failed, so the live state is classified by the
  #             normal flow below instead of being discarded.
  #   anything else - the cheap probes themselves failed to answer or
  #             contradicted themselves, which is unknown, never death.
  # Backends with no classifier (orca, zellij, and cmux all report unverified)
  # keep their historical capture-failure-means-gone reading.
  case "$TASK_BACKEND" in
    tmux|herdr) AGENT_STATE=$(fm_backend_agent_state "$TASK_BACKEND" "$BACKEND_TARGET") ;;
    *) AGENT_STATE=none ;;
  esac
  case "$TASK_BACKEND:$AGENT_STATE" in
    tmux:alive|herdr:alive)
      ;;
    tmux:missing|herdr:missing)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
    tmux:dead|herdr:dead)
      emit unknown none "backend target gone: $BACKEND_TARGET (agent gone, pane shell remains)"
      ;;
    tmux:*|herdr:*)
      emit unknown none "backend unreachable ($TASK_BACKEND endpoint state: $AGENT_STATE)"
      ;;
    *)
      emit unknown none "backend target gone: $BACKEND_TARGET"
      ;;
  esac
fi

# Secondmates idle on their own watcher (idle pane = healthy), so the busy
# state is not meaningful for them; read their state from the status log only.
# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
if [ "$KIND" != secondmate ]; then
  BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET")
  case "${BUSY_VERDICT%% *}" in
    busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
    idle) ;;
    *) emit unknown pane "harness state unavailable ($BUSY_VERDICT)" ;;
  esac
fi

# Fall back to the status log's last line, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew (typically a secondmate, which
# has no busy check above) fall through to the idle default instead of rendering
# `unknown` with the resolution note as `doing`. map_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  LOG_STATE=$(map_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
