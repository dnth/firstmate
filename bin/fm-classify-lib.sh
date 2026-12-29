#!/usr/bin/env bash
# Shared wake classifier: the common source of truth for captain-relevant status
# tests, declared-external-wait vocabulary, and the working/paused absorb
# classification that makes no-verb signal and stale-pane wakes safe to absorb.
# Sourced by BOTH the always-on watcher
# (bin/fm-watch.sh) and the away-mode daemon (bin/fm-supervise-daemon.sh) so the
# overlapping triage policy lives in one place instead of two copies that can
# drift apart.
#
# Most functions are pure, side-effect-free reads of status files: each takes
# what it needs as arguments and touches no globals beyond the optional
# FM_CAPTAIN_RE override. Consumers layer their own dedup/marker state on top (the
# daemon keeps its escalation-digest seen-markers; the watcher keeps its .seen-*
# signatures).
#
# There are four documented exceptions. The absorb classification
# (crew_absorb_class and its working/paused wrappers) is NOT a pure status-file
# read: it reuses bin/fm-crew-state.sh, which may make a bounded no-mistakes call,
# to decide whether a crew that just stopped its turn or went stale is working,
# deliberately paused, or neither. Callers run it ONLY on no-verb signal handling
# and first sighting of a stale hash, never on every wake, so the per-wake triage
# stays cheap. status_open_decisions_incremental (see "incremental (cursor-backed)
# open-decisions fold" below) also writes: it persists a per-status-file byte
# cursor and folded open-set as a side effect, so a per-drain fleet-wide scan
# stays bounded by new appends instead of re-reading each task's whole lifetime
# log every time. crew_worktree_written_since reads the task's meta file and walks
# a bounded slice of its worktree instead of a status file, so callers run it only
# at the moment they would otherwise escalate. status_legacy_marker_bind (see
# "legacy seen-marker identity" below) writes the identity binding a pre-cursor
# dedup marker never recorded, so that marker is checked by identity from then on
# instead of by a timestamp comparison a preserved mtime defeats.

# Directory of this library, used to locate the sibling fm-crew-state.sh reader.
# Resolved at source time from BASH_SOURCE so it works whether sourced by a
# bin/ script (which sets its own SCRIPT_DIR) or directly by a test.
_FM_CLASSIFY_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || _FM_CLASSIFY_LIB_DIR="."
# shellcheck source=bin/fm-timeout-lib.sh
. "$_FM_CLASSIFY_LIB_DIR/fm-timeout-lib.sh"

# The crew current-state reader used for the "provably working" decision.
# Overridable so tests can stub the run-step/pane verdict without a real worktree
# or no-mistakes install; absent, it points at the real sibling script.
FM_CREW_STATE_BIN="${FM_CREW_STATE_BIN:-$_FM_CLASSIFY_LIB_DIR/fm-crew-state.sh}"

# The evidence checker used by ship_done_evidence_gate.
# Every task recorded as kind=ship is subject to this gate, including promoted
# scouts and malformed or pre-rollout briefs, which fail closed.
FM_RECEIPT_CHECK_BIN="${FM_RECEIPT_CHECK_BIN:-$_FM_CLASSIFY_LIB_DIR/fm-receipt-check.sh}"

# Keep the worktree probe's hard bound local to this library using the same
# timeout/gtimeout/Perl selection as the bounded snapshot and vendor-auth readers.
_fm_classify_run_timed() {  # <seconds> <command...>
  local seconds=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$seconds" "$@"
  elif command -v perl >/dev/null 2>&1; then
    perl -e 'my $t = shift; my $pid = fork; die "fork failed" unless defined $pid; if (!$pid) { setpgrp(0, 0); exec @ARGV } local $SIG{ALRM} = sub { kill "TERM", -$pid; select undef, undef, undef, 0.2; kill "KILL", -$pid; exit 124 }; alarm $t; waitpid $pid, 0; exit($? >> 8)' "$seconds" "$@"
  else
    return 124
  fi
}

# Captain-relevant status verbs. A status line carrying any of these is work
# firstmate must see. Lines without these verbs are no-verb signals: the watcher
# absorbs them only with positive provably-working evidence, while the daemon uses
# its away-mode classification. FM_CAPTAIN_RE overrides the whole set when a home
# needs a custom verb vocabulary; absent, this default applies.
#
# Free-text tokens (PR ready, checks green, ready in branch, merged) exist only for
# legacy lines that lack a standard terminal verb. status_is_captain_relevant is
# verb-aware: a nonterminal working: or paused: line never becomes captain-relevant
# merely because its prose contains one of those tokens (for example
# "working: rebased onto merged #76").
FM_CLASSIFY_CAPTAIN_RE_DEFAULT='done:|needs-decision:|blocked:|failed:|PR ready|checks green|ready in branch|merged'

# The deliberate-external-wait verb. A crew (or firstmate steering it) appends
#   paused: <reason>
# to declare it is intentionally idling on a KNOWN external dependency - an
# upstream release, a vendor rate-limit reset, a scheduled window. Unlike
# `blocked:` (stuck, firstmate must help) an idle `paused:` pane is EXPECTED, so
# the stale path absorbs it instead of escalating a possible wedge. It is
# deliberately NOT in the captain-relevant set above: a pause is a "stop
# wedge-nagging this idle pane" signal, not work to keep surfacing. This constant
# is the ONE definition of the verb; both the watcher and the daemon read it here
# (status_is_paused) rather than hardcoding the literal, so the vocabulary cannot
# drift between the two consumers. FM_CLASSIFY_PAUSED_VERB overrides it.
FM_CLASSIFY_PAUSED_VERB_DEFAULT='paused'

# Bounded re-surface cadence for a declared pause or a dead-agent captain hold.
# The 45-minute (2700s) finite anti-rot recheck is short enough that a forgotten
# hold cannot rot invisibly and far longer than FM_STALE_ESCALATE_SECS (default
# 240s), so wedge detection is unchanged. Both consumers read
# FM_PAUSE_RESURFACE_SECS with this default so the cadence has one owner.
# shellcheck disable=SC2034 # Read by the watcher and daemon (fm-watch.sh, fm-supervise-daemon.sh), not this lib.
FM_PAUSE_RESURFACE_SECS_DEFAULT=2700

# Completion-reporting bound for a turn that ends while the task's board row is
# still in flight: the generated status contract (bin/fm-brief.sh) requires a
# terminal or paused status line within this many seconds of turn-end, and
# bin/fm-watch.sh escalates a still-silent idle pane past it as
# `idle-with-open-work`. Ten minutes sits comfortably above a normal
# turn-boundary report while keeping a silent idle pane visible. The watcher
# reads FM_IDLE_OPEN_WORK_SECS with this default and the brief generator quotes
# the same number, so the bound has one owner.
# shellcheck disable=SC2034 # Read by fm-watch.sh and fm-brief.sh, not this lib.
FM_IDLE_OPEN_WORK_SECS_DEFAULT=600

# The resolution verb and durable-backlog-transfer verb that CLOSE a keyed
# status decision opened by needs-decision or blocked. See status_open_decisions
# below for the status-fold contract. The transfer verb is written only after
# fm-captain-hold.sh has verified the corresponding captain-held backlog item.
FM_CLASSIFY_RESOLVE_VERB_DEFAULT='resolved'
FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT='captain-held'

# Return the last non-blank line of a status file (empty if missing/blank).
last_status_line() {
  local f=$1
  [ -e "$f" ] || return 0
  grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -1
}

# 0 if the given (last) status line's leading verb is a real terminal captain verb
# (done, needs-decision, blocked, failed). Free-text tokens alone never count here;
# callers that need legacy free-text matching use status_is_captain_relevant.
status_is_terminal_verb() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  case "$verb" in
    done|needs-decision|blocked|failed) return 0 ;;
    *) return 1 ;;
  esac
}

# Return 0 when a done state may be accepted for this task, or 1 with one compact
# detail line when a ship brief has missing or invalid evidence.
# Non-ship tasks are not applicable and return 0, preserving scout/report behavior.
# The executable checker owns criterion and ledger mechanics; this classifier
# only supplies the completion-boundary decision used by fm-crew-state.sh.
ship_done_evidence_gate() {  # <task-id> <kind>
  local id=$1 kind=$2 out rc missing invalid
  [ "$kind" = ship ] || return 0
  out=$("$FM_RECEIPT_CHECK_BIN" "$id" 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] && return 0
  if command -v jq >/dev/null 2>&1 && printf '%s' "$out" | jq -e . >/dev/null 2>&1; then
    missing=$(printf '%s' "$out" | jq -r '.missing | join(",")')
    invalid=$(printf '%s' "$out" | jq -r '.invalid | join("; ")')
    if [ -n "$invalid" ]; then
      printf 'invalid evidence: %s' "$invalid"
    elif [ -n "$missing" ]; then
      printf 'missing evidence: %s' "$missing"
    else
      printf 'evidence check failed'
    fi
  else
    printf 'evidence check failed'
  fi
  return 1
}

# bin/fm-pr-lib.sh owns the canonical PR/MR URL grammar; source it on first use
# so consumers that never check a ship done: claim never pay for it.
_fm_classify_require_pr_lib() {
  command -v fm_pr_url_parse >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-pr-lib.sh
  . "$_FM_CLASSIFY_LIB_DIR/fm-pr-lib.sh"
}

# 0 when the given done: status line carries the delivery artifact its
# kind/mode contract requires, so a bare `done:` can never be accepted as a
# delivery claim. The worker-facing contract is generated by bin/fm-brief.sh;
# this predicate is the single machine check behind bin/fm-teardown.sh's
# refusal:
#   ship, PR modes:   a canonical PR/MR URL token (fm-pr-lib.sh's grammar)
#   ship, local-only: the "ready in branch" marker
#   scout:            the report path data/<id>/report.md - an absolute path to
#                     the same report ends with that tail
# Other kinds carry no done:-artifact contract and return 0.
status_done_line_has_artifact() {  # <done-line> <kind> <mode> <id>
  local line=$1 kind=$2 mode=$3 id=$4 token urls
  case "$kind" in
    scout)
      while IFS= read -r token; do
        while [ -n "$token" ]; do
          case "$token" in
            *[A-Za-z0-9/]) break ;;
            *) token=${token%?} ;;
          esac
        done
        [ "$token" = "data/$id/report.md" ] && return 0
        case "$token" in */data/$id/report.md) return 0 ;; esac
      done <<EOF
$(printf '%s\n' "$line" | awk '{ for (i = 1; i <= NF; i++) print $i }')
EOF
      return 1
      ;;
    ship)
      if [ "$mode" = local-only ]; then
        case "$line" in done:\ ready\ in\ branch[[:space:]]*|done:\ ready\ in\ branch) return 0 ;; esac
        return 1
      fi
      _fm_classify_require_pr_lib
      urls=$(printf '%s\n' "$line" | grep -oE "https?://[^[:space:]()<>'\"\`]+" || true)
      while IFS= read -r token; do
        # Strip trailing prose punctuation; a canonical PR/MR URL ends in digits.
        while [ -n "$token" ]; do
          case "$token" in
            *[A-Za-z0-9/]) break ;;
            *) token=${token%?} ;;
          esac
        done
        [ -n "$token" ] || continue
        fm_pr_url_parse "$token" 2>/dev/null && return 0
      done <<< "$urls"
      return 1
      ;;
    *) return 0 ;;
  esac
}

# 0 if the given (last) status line matches a captain-relevant verb.
# Verb-aware by default: terminal verbs always match; nonterminal progress verbs
# (working, resolved, captain-held) and paused never match from free-text prose;
# only lines without those leading verbs may still match free-text tokens for
# legacy bare lines such as "merged" or "PR ready".
status_is_captain_relevant() {
  local line=$1 verb
  [ -n "$line" ] || return 1
  status_is_paused "$line" && return 1
  verb=$(status_line_verb "$line")
  case "$verb" in
    working|resolved|captain-held|"${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}")
      return 1
      ;;
  esac
  if [ -z "${FM_CAPTAIN_RE+x}" ]; then
    case "$verb" in
      done|needs-decision|blocked|failed) return 0 ;;
    esac
  fi
  printf '%s' "$line" | grep -qiE "${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT}"
}

# 0 if a status line's leading verb is the pause verb (paused: <reason>). A pure
# read of the line itself, so the daemon's classify_stale can reuse the last line
# it already read without a fm-crew-state.sh call. Matches only the verb before the
# first colon, so a reason mentioning "paused" elsewhere does not false-match.
status_is_paused() {  # <status-line>
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}" ]
}

# 0 if a status line declares a verified captain-held transfer.
status_is_captain_held() {  # <status-line>
  local line=$1 verb
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" ]
}

# 0 if a status line declares either an external-wait pause or a verified
# captain-held transfer.
# Both declarations can intentionally leave an exited crew's endpoint idle, so
# the watcher applies its bounded pause cadence when agent death confirms that
# no live decision gate is being silenced.
status_is_paused_or_captain_held() {  # <status-line>
  local line=$1 verb
  status_is_paused "$line" && return 0
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = "${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}" ]
}

# --- durable keyed decisions ------------------------------------------------
#
# The status stream is an append-only EVENT log. Reading it last-event-wins
# (last_status_line above) cannot represent "an earlier decision is still open
# after a later, unrelated event": a subsequent done/paused/working line silently
# masks a still-open needs-decision. status_open_decisions is the ONE authoritative
# statement of the status-fold contract that fixes this - a needs-decision/blocked
# line OPENS a keyed decision, and only an explicit resolution or a verified
# captain-held backlog transfer referencing that key CLOSES it; a later unrelated
# terminal line never clears an open captain decision.
# Who WRITES the closing line is owned elsewhere: the answering firstmate closes
# at inbox enqueue or confirmed typed delivery through fm-send's --resolve-key
# (bin/fm-send.sh header), and a
# worker self-closes only a blocker that cleared without an answer (bin/fm-brief.sh
# rule 6), so closure never depends on a busy worker's discipline.
#
# Decision key grammar (backward-compatible with the existing "<verb>: <note>"
# format): an OPTIONAL "[key=<slug>]" token names the decision. Its documented
# position sits between the verb and the colon, and a complete token at the
# head of the note is accepted as an EQUIVALENT position, because that
# misplaced-colon shape is common real worker output whose stated key must
# never silently collapse into the shared "default" bucket (upstream issue
# #2109; observed here on 2026-08-30 as three refused --resolve-key answers):
#   needs-decision [key=api-shape]: <summary>
#   needs-decision: [key=api-shape] <summary>
#   resolved       [key=api-shape]: <how it was decided>
# Both positions state the same key and yield the same note (a consumed
# note-head token is key metadata, stripped from the note); when both positions
# carry a token, the documented before-colon one wins and the note-head token
# stays note text. A token deeper inside the note is prose, never a stated key,
# so a summary merely MENTIONING "[key=x]" cannot open or close that decision.
# A line with no token in either position uses the key "default", preserving
# the historical one-open-decision-per-task behavior (a bare "resolved:" closes
# "default"). A stated key whose slug fails the charset below is rejected (the
# folds skip the line), never rewritten to "default".
# The parsers are pure reads of a single line. A prefix is structured
# only when every token after its first word is a space-delimited [key=...] or
# [corr=...] token; otherwise trimmed pre-colon text retains legacy semantics.
#
# status_line_verb, status_line_note, _fm_decision_key and _fm_key_at_note_head
# print their answer, or store it in an optional <out-var> without starting a
# process. An out-var must not be named like one of their __fm_ locals.
status_line_verb() {  # <status-line> [<out-var>] -> structured verb or legacy pre-colon text
  local __fm_verb_prefix __fm_verb_first __fm_verb_rest __fm_verb_token __fm_verb_structured=0
  __fm_verb_prefix=${1%%:*}
  __fm_verb_prefix=${__fm_verb_prefix#"${__fm_verb_prefix%%[![:space:]]*}"}
  __fm_verb_prefix=${__fm_verb_prefix%"${__fm_verb_prefix##*[![:space:]]}"}
  case "$__fm_verb_prefix" in
    *[[:space:]]*)
      __fm_verb_first=${__fm_verb_prefix%%[[:space:]]*}
      __fm_verb_rest=${__fm_verb_prefix#"$__fm_verb_first"}
      while :; do
        __fm_verb_rest=${__fm_verb_rest#"${__fm_verb_rest%%[![:space:]]*}"}
        [ -n "$__fm_verb_rest" ] || break
        __fm_verb_token=${__fm_verb_rest%%[[:space:]]*}
        case "$__fm_verb_token" in
          \[key=*\]|\[corr=*\])
            case "$__fm_verb_token" in
              *']'*']'*) __fm_verb_structured=0; break ;;
            esac
            __fm_verb_structured=1
            __fm_verb_rest=${__fm_verb_rest#"$__fm_verb_token"}
            ;;
          *) __fm_verb_structured=0; break ;;
        esac
      done
      [ "$__fm_verb_structured" -eq 0 ] || __fm_verb_prefix=$__fm_verb_first
      ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_verb_prefix"; else printf '%s' "$__fm_verb_prefix"; fi
}
# 0 when a complete "[key=...]" token sits in the documented position before
# the line's first colon (or anywhere on a line that has no colon at all).
_fm_key_before_colon() {  # <status-line>
  case "${1%%:*}" in
    *\[key=*\]*) return 0 ;;
    *) return 1 ;;
  esac
}
# Raw slug of a complete "[key=<slug>]" token at the head of the note (the
# first thing after the line's first colon, ignoring whitespace). Fails when
# the line has no colon or no complete token there; slug charset validity is
# the caller's check via _fm_decision_slug_ok, exactly as for the before-colon
# position.
_fm_key_at_note_head() {  # <status-line> [<out-var>] -> raw slug
  local __fm_head_rest
  case "$1" in
    *:*) __fm_head_rest=${1#*:} ;;
    *) return 1 ;;
  esac
  __fm_head_rest=${__fm_head_rest#"${__fm_head_rest%%[![:space:]]*}"}
  case "$__fm_head_rest" in
    \[key=*\]*) __fm_head_rest=${__fm_head_rest#\[key=}; __fm_head_rest=${__fm_head_rest%%\]*} ;;
    *) return 1 ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_head_rest"; else printf '%s' "$__fm_head_rest"; fi
}
# 0 when a stated key slug is well-formed: nonempty, A-Za-z0-9._- only.
_fm_decision_slug_ok() {  # <slug>
  case "$1" in
    ''|*[!A-Za-z0-9._-]*) return 1 ;;
    *) return 0 ;;
  esac
}
status_line_note() {  # <status-line> [<out-var>] -> text after the first colon, trimmed
  local __fm_note_text=$1 __fm_note_key
  case "$1" in
    *:*)
      __fm_note_text=${1#*:}
      __fm_note_text=${__fm_note_text#"${__fm_note_text%%[![:space:]]*}"}
      # A note-head token that states this line's key (no before-colon token, valid
      # slug) is key metadata, not note text: strip it so both stated-key positions
      # yield the same note.
      if ! _fm_key_before_colon "$1" && _fm_key_at_note_head "$1" __fm_note_key \
        && _fm_decision_slug_ok "$__fm_note_key"; then
        __fm_note_text=${__fm_note_text#"[key=$__fm_note_key]"}
        __fm_note_text=${__fm_note_text#"${__fm_note_text%%[![:space:]]*}"}
      fi
      ;;
  esac
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_note_text"; else printf '%s' "$__fm_note_text"; fi
}
_fm_decision_key() {  # <status-line> [<out-var>] -> key slug, or "default" when no token
  local __fm_key_slug
  if _fm_key_before_colon "$1"; then
    __fm_key_slug=${1%%:*}
    __fm_key_slug=${__fm_key_slug#*\[key=}
    __fm_key_slug=${__fm_key_slug%%\]*}
  else
    _fm_key_at_note_head "$1" __fm_key_slug || __fm_key_slug=default
  fi
  _fm_decision_slug_ok "$__fm_key_slug" || return 1
  if [ "$#" -gt 1 ]; then printf -v "$2" '%s' "$__fm_key_slug"; else printf '%s' "$__fm_key_slug"; fi
}
# Drop the record for <key> from a newline-terminated "<key>\t<verb>\t<note>" set.
# Portable (no associative arrays) so the fold runs on bash 3.2 as well as 4+.
_fm_decision_drop() {  # <open-set> <key>
  local set=$1 key=$2 line out=''
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "$key"$'\t'*) : ;;
      *) out="${out}${line}"$'\n' ;;
    esac
  done <<EOF
$set
EOF
  printf '%s' "$out"
}

_fm_decision_key_worker_owned() {
  case "$1" in pending-reply-*) return 1 ;; esac
  return 0
}

_fm_decision_key_transition_allowed() {  # <key> <note> <verb> <resolve-verb>
  local key=$1 note=$2 verb=${3-} resolve=${4:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  if ! _fm_decision_key_worker_owned "$key"; then
    case "$note" in
      pending-reply-*:*) return 0 ;;
      # Older pending-reply status writers emitted this exact resolved
      # wording. Keep it as a reserved-key closure without allowing it to
      # open a pending-reply decision or accept arbitrary prose.
      'correlated pending reply reconciled'*)
        [ "$verb" = "$resolve" ] || return 1
        return 0
        ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

# 0 when a pending-reply decision's note names one of the escalation classes a
# second-mate's reply pipeline surfaces for the captain: a missed reply, an
# unknown delivery outcome, or a recovery-path delivery failure.
_fm_is_pending_reply_escalation() {  # <key> <note>
  case "$1" in pending-reply-*) ;; *) return 1 ;; esac
  case "$2" in
    pending-reply-missed:*|pending-reply-delivery-unknown:*|pending-reply-recovery-delivery-failed:*|pending-reply-recovery-delivery-unknown:*) return 0 ;;
    *) return 1 ;;
  esac
}
# Classify what ONE status line does to an open set, without reading or
# rewriting the set: _FM_FOLD_ACTION becomes none, open (replace
# _FM_FOLD_KEY's record with one appended last), or close (drop _FM_FOLD_KEY's
# record); an open or close also sets _FM_FOLD_KEY, _FM_FOLD_VERB, _FM_FOLD_NOTE
# and _FM_FOLD_LINE (the line without its time tag). Callers declare those five
# names local. This is the ONE place the needs-decision/blocked-opens,
# resolved/captain-held-closes rule documented above is written, and it starts
# no process. _fm_decision_fold_line applies the action to a text set for the
# cursor-backed fold and other per-line callers, and status_open_decisions
# applies it to an in-memory one, so the consumption strategies cannot drift
# apart on semantics.
_fm_decision_fold_action() {  # <status-line> <resolve-verb> <held-verb>
  _FM_FOLD_ACTION=none
  _fm_status_untimed "$1" _FM_FOLD_LINE
  status_line_verb "$_FM_FOLD_LINE" _FM_FOLD_VERB
  case "$_FM_FOLD_VERB" in
    needs-decision|blocked|"$2"|"$3") ;;
    *) return 0 ;;
  esac
  _fm_decision_key "$_FM_FOLD_LINE" _FM_FOLD_KEY || return 0
  status_line_note "$_FM_FOLD_LINE" _FM_FOLD_NOTE
  _fm_decision_key_transition_allowed "$_FM_FOLD_KEY" "$_FM_FOLD_NOTE" "$_FM_FOLD_VERB" "$2" || return 0
  case "$_FM_FOLD_VERB" in
    needs-decision|blocked) _FM_FOLD_ACTION=open ;;
    *) _FM_FOLD_ACTION=close ;;
  esac
}

# Apply _fm_decision_fold_action for one line to an existing
# "<key>\t<verb>\t<note>\n"-per-line open set. Pure text transform, no file I/O.
_fm_decision_fold_line() {  # <open-set> <status-line> <resolve-verb> <held-verb> [timed]
  local open=$1 source_line=$2 timed=${5:-} line verb key note epoch row rest
  local _FM_FOLD_ACTION _FM_FOLD_KEY _FM_FOLD_VERB _FM_FOLD_NOTE _FM_FOLD_LINE
  _fm_decision_fold_action "$source_line" "$3" "$4"
  line=$_FM_FOLD_LINE verb=$_FM_FOLD_VERB key=${_FM_FOLD_KEY-} note=${_FM_FOLD_NOTE-}
  case "$_FM_FOLD_ACTION" in
    open)
      if [ "$timed" = timed ]; then
        epoch=unkeyed
        if _fm_key_before_colon "$line" || _fm_key_at_note_head "$line" >/dev/null 2>&1; then
          if ! _fm_status_at_epoch "$source_line" epoch; then
            epoch=${6:-$(date +%s)}
            while IFS= read -r row; do
              case "$row" in
                "$key"$'\t'*)
                  rest=${row#*$'\t'}; rest=${rest#*$'\t'}
                  rest=${rest%%$'\t'*}
                  case "$rest" in ''|*[!0-9]*) ;; *) epoch=$rest ;; esac
                  break
                  ;;
              esac
            done <<EOF
$open
EOF
          fi
        fi
        note="$epoch"$'\t'"$note"
      fi
      open=$(_fm_decision_drop "$open" "$key")
      [ -n "$open" ] && open="${open}"$'\n'
      open="${open}${key}"$'\t'"${verb}"$'\t'"${note}"$'\n'
      ;;
    close)
      open=$(_fm_decision_drop "$open" "$key")
      [ -n "$open" ] && open="${open}"$'\n'
      ;;
  esac
  printf '%s' "$open"
}

_fm_open_set_has() {  # <open-set> <key>
  local line
  while IFS= read -r line; do
    case "$line" in "$2"$'\t'*) return 0 ;; esac
  done <<EOF
$1
EOF
  return 1
}

_fm_open_set_verb() {  # <open-set> <key>
  local line rest
  while IFS= read -r line; do
    case "$line" in
      "$2"$'\t'*) rest=${line#*$'\t'}; printf '%s' "${rest%%$'\t'*}"; return 0 ;;
    esac
  done <<EOF
$1
EOF
}

# The structured task kind recorded beside a status file in its .meta, used to
# scope which terminal declarations may supersede an open decision. Absent or
# unreadable metadata, and any kind outside the three writers this rule knows,
# reads as "unknown" rather than guessing. The optional explicit argument keeps
# a caller that already knows the kind from re-reading the meta per line.
_fm_status_kind() {  # <status-file> [known-kind]
  local meta=${1%.status}.meta kind=${2:-} line
  if [ -z "$kind" ]; then
    [ -f "$meta" ] && [ -r "$meta" ] && [ ! -L "$meta" ] || { printf unknown; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in kind=*) kind=${line#kind=} ;; esac
    done < "$meta"
    kind=${kind:-ship}
  fi
  case "$kind" in ship|scout|secondmate) printf '%s' "$kind" ;; *) printf unknown ;; esac
}

# The one well-formed optional numeric time tag a writer may attach to a status
# line head, "verb [at=<epoch>]:". This fork's writers do not stamp lines, but
# readers still strip a tag when one appears so a worker-supplied tag can never
# forge or hide the real verb boundary.
_fm_status_at_epoch() {  # <status-line> <out-var> -> 0 and the epoch when known
  local __fm_at_head __fm_at_value __fm_at_rest
  printf -v "$2" '%s' ''
  case "$1" in *:*) __fm_at_head=${1%%:*} ;; *) return 1 ;; esac
  case "$__fm_at_head" in *\[at=*\]*) ;; *) return 1 ;; esac
  __fm_at_rest=${__fm_at_head#*\[at=}
  __fm_at_value=${__fm_at_rest%%\]*}
  case "${__fm_at_rest#*\]}" in *\[at=*) return 1 ;; esac
  case "$__fm_at_value" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
  [ "${#__fm_at_value}" -le 12 ] || return 1
  printf -v "$2" '%s' "$__fm_at_value"
}

# Strip the one well-formed time tag _fm_status_at_epoch accepts, for readers
# that need a stamped line as the exact bytes it carried before stamping -
# retry-dedup identity here. Every other [at=...] byte run is ordinary line
# bytes, so a retry of it stays a distinct event.
_fm_status_untimed() {  # <status-line> <out-var> -> line without a time tag
  local __fm_untimed_epoch __fm_untimed_head __fm_untimed_tag __fm_untimed_before
  if _fm_status_at_epoch "$1" __fm_untimed_epoch; then
    __fm_untimed_head=${1%%:*}
    __fm_untimed_tag="[at=$__fm_untimed_epoch]"
    __fm_untimed_before=${__fm_untimed_head%%"$__fm_untimed_tag"*}
    printf -v "$2" '%s%s:%s' "${__fm_untimed_before% }" \
      "${__fm_untimed_head#*"$__fm_untimed_tag"}" "${1#*:}"
    return 0
  fi
  printf -v "$2" '%s' "$1"
}

# Retry deduplication ignores only a well-formed optional numeric time tag;
# all other bytes, including correlation metadata, still identify the event.
# Both sides normalize through _fm_status_untimed, so a stamped retry of an
# already-recorded event can never read as a new one.
status_event_recorded() {  # <status-file> <new-status-line>
  local wanted line untimed
  [ -f "$1" ] || return 1
  _fm_status_untimed "$2" wanted
  while IFS= read -r line || [ -n "$line" ]; do
    _fm_status_untimed "$line" untimed
    [ "$untimed" != "$wanted" ] || return 0
  done < "$1"
  return 1
}

# Per-key resolution-history probe for the "status said resolved, backlog still
# held" contradiction: scans a status log through the same fold
# status_open_decisions uses and reports which line last CLOSED <key>. Prints
# nothing (exit 0) when the key never opened; when it is still open, prints its
# current verb; when it closed, prints the verb that closed it. Callers use
# this only to REPORT a divergence - the backlog record stays authoritative for
# whether the captain still owes an answer (fm-captain-hold.sh's `diverged`).
# A ship/scout terminal declaration supersedes an earlier open set, matching
# bin/fm-send.sh's single-owner transfer rule; a secondmate's terminal event
# does not. This fork's fold has no kind parameter, so the terminal supersede
# is applied here rather than inside _fm_decision_fold_line.
status_key_closing_verb() {  # <status-file> <key>
  local f=$1 want=$2 line resolve held open='' was verb='' kind event candidates
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  [ -n "$want" ] || return 0
  kind=$(_fm_status_kind "$f")
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  candidates=$(grep -E \
    "^[[:space:]]*(needs-decision|blocked|done|failed|$resolve|$held)[[:space:]:[]" \
    "$f") || [ "$?" -eq 1 ] || candidates=$(cat "$f")
  while IFS= read -r line || [ -n "$line" ]; do
    event=$(status_line_verb "$line")
    case "$event:$kind" in
      done:ship|done:scout|failed:ship|failed:scout)
        _fm_open_set_has "$open" "$want" && verb=$event
        open=''
        continue
        ;;
      *)
        case "$event" in
          needs-decision|blocked|"$resolve"|"$held") ;;
          *) continue ;;
        esac
        if [ "$want" != default ]; then
          case "$line" in *"[key=$want]"*) ;; *) continue ;; esac
        fi
        ;;
    esac
    was=0
    _fm_open_set_has "$open" "$want" && was=1
    open=$(_fm_decision_fold_line "$open" "$line" "$resolve" "$held")
    if [ "$was" = 1 ] && ! _fm_open_set_has "$open" "$want"; then
      verb=$event
    fi
  done <<EOF
$candidates
EOF
  if _fm_open_set_has "$open" "$want"; then
    _fm_open_set_verb "$open" "$want"
    return 0
  fi
  printf '%s' "$verb"
}

# How many separate lifecycles <key> has had in a status log, through the same
# fold as status_key_closing_verb: a needs-decision or blocked line for <key>
# starts a new lifecycle only when <key> is not already open (a repeated line
# while open is the same decision), and a ship/scout terminal declaration
# closes every open key. Prints 0 when the key never opened. A Discord decision
# post records this number so a click can tell its own lifecycle from a later
# reopening of the same key.
status_key_occurrence() {  # <status-file> <key>
  local f=$1 want=$2 line resolve held open='' was kind event candidates count=0
  { [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] && [ -n "$want" ]; } || { printf '0\n'; return 0; }
  kind=$(_fm_status_kind "$f")
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  candidates=$(grep -E \
    "^[[:space:]]*(needs-decision|blocked|done|failed|$resolve|$held)[[:space:]:[]" \
    "$f") || [ "$?" -eq 1 ] || candidates=$(cat "$f")
  while IFS= read -r line || [ -n "$line" ]; do
    event=$(status_line_verb "$line")
    case "$event:$kind" in
      done:ship|done:scout|failed:ship|failed:scout)
        open=''
        continue
        ;;
    esac
    case "$event" in
      needs-decision|blocked|"$resolve"|"$held") ;;
      *) continue ;;
    esac
    if [ "$want" != default ]; then
      case "$line" in *"[key=$want]"*) ;; *) continue ;; esac
    fi
    was=0
    _fm_open_set_has "$open" "$want" && was=1
    open=$(_fm_decision_fold_line "$open" "$line" "$resolve" "$held")
    if [ "$was" = 0 ] && _fm_open_set_has "$open" "$want"; then
      count=$((count + 1))
    fi
  done <<EOF
$candidates
EOF
  printf '%s\n' "$count"
}

# Emit step gate openings and canonical answers as TAB-separated kind, key,
# answer rows. Accept the step key, its round suffix, and its finding-specific
# detail suffix. An opening or a `resolved` line in another grammar carries an
# empty answer, and answer text has embedded tabs flattened to spaces so the
# three fields stay parseable. Callers that bind one answer to one gate
# occurrence, such as the no-mistakes decision audit, read the third field; the
# one-answer-per-event rule still means the excerpt decides the whole response.
# This is process evidence, not tamper-proof provenance; same-user forgery risk is accepted.
status_resolved_step_records() {  # <status-file> <key>
  local f=$1 want=$2 line key kind verb answer
  { [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] && [ -n "$want" ]; } || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    answer=''
    case "$line" in
      "resolved [key="*"]: answered: "*)
        kind=record
        answer=${line#*"]: answered: "}
        answer=${answer//$'\t'/ }
        ;;
      *)
        verb=$(status_line_verb "$line")
        case "$verb" in needs-decision|blocked) kind=open ;; *) continue ;; esac
        ;;
    esac
    key=$(_fm_decision_key "$line") || continue
    case "$key" in
      "$want"|"$want"-detail) ;;
      "$want"-r*)
        case "${key#"$want"-r}" in ''|*[!0-9]*) continue ;; esac
        ;;
      *) continue ;;
    esac
    printf '%s\t%s\t%s\n' "$kind" "$key" "$answer"
  done < "$f"
}

# The answer excerpt of the newest canonical `resolved [key=<key>]: answered:`
# record from fm-send, or nothing when the key has none. Like the records above,
# this reads process evidence of what was sent, not tamper-proof provenance.
status_resolved_key_answer() {  # <status-file> <key>
  local f=$1 want=$2 line answer=''
  { [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] && [ -n "$want" ]; } || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "resolved [key=$want]: answered: "*) answer=${line#"resolved [key=$want]: answered: "} ;;
    esac
  done < "$f"
  printf '%s' "$answer"
}

# Fold the WHOLE status stream into the set of decisions still open. Prints one
# TAB-separated "<key>\t<verb>\t<summary>" line per still-open decision, in
# most-recently-opened-last order; prints nothing when none are open. Pure read of
# the file, no globals beyond the optional FM_CLASSIFY_RESOLVE_VERB override. This
# is the durable open-set the fleet snapshot and any point-in-time consumer must use
# instead of trusting the last status line.
# The scan_open_decisions wrapper below enumerates a whole directory rather than
# a single caller-chosen path, so a status file that is itself a symlink (e.g.
# escaping the state directory) is rejected outright with a plain [ -L ] check
# before any read - a cheap builtin, unlike fm_wake_latest_event's O_NOFOLLOW
# subprocess read, which exists for that function's much narrower payload-driven
# path resolution rather than this directory-local glob.
# A "-" argument folds standard input instead, so a caller that has already
# selected the only lines able to move one key can fold just those lines.
_fm_status_open_decisions_stream() {
  local line resolve held i n=0 open=''
  local _FM_FOLD_ACTION _FM_FOLD_KEY _FM_FOLD_VERB _FM_FOLD_NOTE _FM_FOLD_LINE
  # The open set lives in two parallel arrays indexed in opening order, so each
  # transition costs one in-memory key scan instead of a process and a rewrite
  # of the text set.
  local -a __fm_sod_keys=() __fm_sod_recs=()
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    _fm_decision_fold_action "$line" "$resolve" "$held"
    [ "$_FM_FOLD_ACTION" != none ] || continue
    for i in ${__fm_sod_keys[@]+"${!__fm_sod_keys[@]}"}; do
      [ "${__fm_sod_keys[i]}" = "$_FM_FOLD_KEY" ] || continue
      unset "__fm_sod_keys[i]" "__fm_sod_recs[i]"
      break
    done
    if [ "$_FM_FOLD_ACTION" = open ]; then
      # Under a UTF-8 locale, bash's read keeps the newline that follows a
      # cut-short multibyte character. The old per-line $(...) fold stripped
      # it from the record it had just appended, so strip it here too.
      while [ "${_FM_FOLD_NOTE%$'\n'}" != "$_FM_FOLD_NOTE" ]; do
        _FM_FOLD_NOTE=${_FM_FOLD_NOTE%$'\n'}
      done
      __fm_sod_keys[n]=$_FM_FOLD_KEY
      __fm_sod_recs[n]="$_FM_FOLD_KEY"$'\t'"$_FM_FOLD_VERB"$'\t'"$_FM_FOLD_NOTE"
      n=$((n + 1))
    fi
  done
  for i in ${__fm_sod_recs[@]+"${!__fm_sod_recs[@]}"}; do
    open=${open:+$open$'\n'}${__fm_sod_recs[i]}
  done
  printf '%s' "$open"
}

status_open_decisions() {  # <status-file-or-dash>
  local f=$1
  if [ "$f" = - ]; then
    _fm_status_open_decisions_stream
    return 0
  fi
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  _fm_status_open_decisions_stream < "$f"
}

# 0 when the fold above still holds at least one decision OPENED by
# `needs-decision` - the status side's own record that a human was asked
# something and has not answered. A `blocked` record is deliberately not this: a
# blocker is an obstacle the crew reported, not an unanswered question, and a
# different action clears it. Whole-file and cursor-free on purpose: this answers
# a point-in-time question for a caller that holds no cursor and must not write
# one, so it reads status_open_decisions rather than the incremental fold.
# An unreadable, missing or symlinked status file folds to nothing and answers 1,
# which is the safe answer for every caller: no evidence, no exception.
# Given a <run-id>, only a decision whose key is exactly `nm-<run-id>-<step>` for
# a non-empty step counts - the key shape the brief mandates for a gate
# escalation - so an unrelated question left open earlier in the same task is
# never read as firstmate being told about THIS run's gate.
status_has_open_needs_decision() {  # <status-file> [<run-id>]
  local run=${2-} open line key verb
  open=$(status_open_decisions "$1")
  [ -n "$open" ] || return 1
  if [ $# -ge 2 ] && [ -z "$run" ]; then return 1; fi
  while IFS= read -r line; do
    key=${line%%$'\t'*}
    verb=${line#*$'\t'}; verb=${verb%%$'\t'*}
    [ "$verb" = needs-decision ] || continue
    [ $# -ge 2 ] || return 0
    case "$key" in "nm-$run-"?*) return 0 ;; esac
  done <<EOF
$open
EOF
  return 1
}

# 0 when a status file's newly appended span carries a status EVENT whose verb
# is one the supervisor must never hold back: needs-decision, blocked, done, or
# failed. <start-offset> is the same byte offset signal_files_actionable reads
# from, so the question is "did the append since the last classified byte carry
# one of these", never "does the whole file mention one". A missing, unreadable,
# symlinked, or truncated file answers 1 (no such evidence), which is the safe
# answer for a caller deciding whether a wake may be deferred: only positive
# evidence keeps the wake immediate, and an unreadable span keeps the wake
# immediate through its caller's own fail-closed path.
status_span_has_immediate_verb() {  # <status-file> [<start-offset>]
  local f=$1 start=${2:-0} size span line untimed verb
  case "$f" in *.status) ;; *) return 1 ;; esac
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  size=$(_fm_status_file_size "$f") || return 1
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  case "$start" in ''|*[!0-9]*) start=0 ;; esac
  [ "$start" -le "$size" ] || start=0
  [ "$start" -lt "$size" ] || return 1
  span=$(_fm_status_read_span "$f" "$start" "$((size - start))" 2>/dev/null) || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    _fm_status_untimed "$line" untimed
    verb=$(status_line_verb "$untimed")
    case "$verb" in
      needs-decision|blocked|done|failed) return 0 ;;
    esac
  done <<EOF
$span
EOF
  return 1
}

# Return the still-open verb only when the worker's newest status line opened it.
status_worker_wait_verb() {  # <status-file>
  local f=$1 last verb key open rec row untimed
  last=$(last_status_line "$f")
  [ -n "$last" ] || return 1
  _fm_status_untimed "$last" untimed
  verb=$(status_line_verb "$untimed")
  case "$verb" in blocked|needs-decision) ;; *) return 1 ;; esac
  key=$(_fm_decision_key "$untimed") || return 1
  _fm_decision_key_worker_owned "$key" || return 1
  open=$(status_open_decisions "$f")
  while IFS= read -r row; do
    case "$row" in "$key"$'\t'"$verb"$'\t'*) break ;; *) row= ;; esac
  done <<EOF
$open
EOF
  [ -n "$row" ] || return 1
  for rec in "${f%.status}.inbox/handled"/*.msg; do
    [ -e "$rec" ] && [ "$rec" -nt "$f" ] && return 1
  done
  printf '%s' "$verb"
}

# Fleet-wide wrapper around status_open_decisions: scans every task's status
# log under <state> and prefixes each still-open decision with its owning task
# id, so a per-wake or per-session surface can print the consolidated open set
# without re-walking the fold itself. A thin directory scan only - the fold
# above remains the ONE place the open/resolved semantics are decided. Prints
# one "<task>\t<key>\t<verb>\t<note>" line per open decision, in glob (task id)
# order; prints nothing when none are open.
scan_open_decisions() {  # <state>
  local state=$1 f task open line
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    open=$(status_open_decisions "$f") || continue
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done
  return 0
}

# --- typed advisory freshness (issue #74) ------------------------------------
#
# A supervision advisory - a pending-decision note, a stopped-worker wedge
# report, a routine pause/stale recheck, or a plain captain-facing event - is
# produced from a durable-state snapshot and then travels through a delayed
# delivery channel (the away-mode escalation buffer, or the branch outcome
# store's merge path). fm_advisory_superseded is the ONE owner of the
# delivery-boundary freshness rule both producers reconcile through: given the
# advisory's typed identity it answers "is the durable state this advisory was
# produced from still current?" Return 0 = provably superseded (the caller
# must retire the item rather than deliver obsolete prose); 1 = still current
# or unproven (deliver). The rule never guesses: every ambiguity fails open to
# delivery, matching the daemon's fail-safe-to-escalate policy.
#
# Kinds:
#   decision - a pending needs-decision/blocked advisory for <key> ("default"
#     covers the unkeyed slot). Superseded when the keyed fold no longer holds
#     the key open after the captured status-log revision - a resolved/captain-
#     held line for the exact key, or a terminal declaration that closes it per
#     the fold's own semantics. A backlog endpoint instead uses the current
#     due-report snapshot: the call must remain eligible with the captured
#     lifecycle identity. An unsuccessful read cannot prove supersession.
#   worker - a stopped-worker/stale-pane advisory anchored at the status
#     revision <endpoint>@<ident> captured at production. Superseded when the
#     same file has any non-blank byte appended past <endpoint> (the worker's
#     durable state moved on), or when the status file is gone entirely. An
#     unreadable file or a mismatched identity cannot prove supersession, so
#     the advisory stays deliverable.
#   pause - a routine long-cadence pause/captain-held recheck. Superseded when
#     the source status-log revision advances or the declaration it re-surfaces
#     no longer holds: the status file is gone or its last line is neither
#     paused nor captain-held.
#   status / fleet / unknown - a plain captain-facing event is a fact, not a
#     condition; it is never superseded by this predicate.
fm_advisory_due_snapshot() {
  FM_STATE_OVERRIDE="$1" fm_run_timed 20 "$_FM_CLASSIFY_LIB_DIR/fm-captain-hold.sh" due 2>/dev/null
}

fm_advisory_superseded() {  # <state> <task> <kind> <key> <endpoint> <ident> [due-rows due-rc]
  local state=$1 task=$2 kind=$3 key=$4 endpoint=$5 ident=$6 f live_ident size
  local span span_line span_key verb resolve held due_rows
  f="$state/$task.status"
  case "$kind" in
    decision)
      case "$key" in ''|-) return 1 ;; esac
      if [ "$endpoint" = backlog ]; then
        if [ "$#" -ge 7 ]; then
          [ "${8:-0}" -eq 0 ] || return 1
          due_rows=$7
        else
          due_rows=$(fm_advisory_due_snapshot "$state") || return 1
        fi
        live_ident=$(printf '%s\n' "$due_rows" | awk -F '\t' -v task="$task" '$1 == task { print $4 }')
        [ -n "$live_ident" ] && [ "$live_ident" = "$ident" ] && return 1
        return 0
      fi
      [ -e "$f" ] || return 0
      [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
      case "$endpoint" in ''|-|*[!0-9]*) return 1 ;; esac
      case "$ident" in ''|-) return 1 ;; esac
      live_ident=$(_fm_open_decisions_file_ident "$f") || return 1
      [ "$live_ident" = "$ident" ] || return 1
      size=$(_fm_status_file_size "$f") || return 1
      size=${size//[[:space:]]/}
      case "$size" in ''|*[!0-9]*) return 1 ;; esac
      if [ "$size" -gt "$endpoint" ]; then
        span=$(_fm_status_read_span "$f" "$endpoint" "$((size - endpoint))" 2>/dev/null) || return 1
        resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
        held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
        while IFS= read -r span_line || [ -n "$span_line" ]; do
          [ -n "${span_line//[[:space:]]/}" ] || continue
          verb=$(status_line_verb "$span_line")
          span_key=$(_fm_decision_key "$span_line") || return 1
          if [ "$span_key" = "$key" ] && { [ "$verb" = "$resolve" ] || [ "$verb" = "$held" ]; }; then
            return 0
          fi
        done <<<"$span"
      fi
      _fm_open_set_has "$(status_open_decisions "$f")" "$key" && return 1
      return 0
      ;;
    worker)
      [ -e "$f" ] || return 0
      [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
      case "$endpoint" in ''|-|*[!0-9]*) return 1 ;; esac
      case "$ident" in ''|-) return 1 ;; esac
      live_ident=$(_fm_open_decisions_file_ident "$f") || return 1
      [ "$live_ident" = "$ident" ] || return 1
      size=$(_fm_status_file_size "$f") || return 1
      size=${size//[[:space:]]/}
      case "$size" in ''|*[!0-9]*) return 1 ;; esac
      [ "$size" -le "$endpoint" ] && return 1
      _fm_status_read_span "$f" "$endpoint" "$((size - endpoint))" 2>/dev/null \
        | grep -q '[^[:space:]]' && return 0
      return 1
      ;;
    pause)
      [ -e "$f" ] || return 0
      [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
      case "$endpoint" in ''|-|*[!0-9]*) return 1 ;; esac
      case "$ident" in ''|-) return 1 ;; esac
      live_ident=$(_fm_open_decisions_file_ident "$f") || return 1
      [ "$live_ident" = "$ident" ] || return 1
      size=$(_fm_status_file_size "$f") || return 1
      size=${size//[[:space:]]/}
      case "$size" in ''|*[!0-9]*) return 1 ;; esac
      if [ "$size" -gt "$endpoint" ]; then
        span=$(_fm_status_read_span "$f" "$endpoint" "$((size - endpoint))" 2>/dev/null) || return 1
        held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
        while IFS= read -r span_line || [ -n "$span_line" ]; do
          [ -n "${span_line//[[:space:]]/}" ] || continue
          verb=$(status_line_verb "$span_line")
          [ "$verb" = paused ] || [ "$verb" = "$held" ] || return 0
        done <<<"$span"
      fi
      status_is_paused_or_captain_held "$(last_status_line "$f")" || return 0
      return 1
      ;;
    *) return 1 ;;
  esac
}

# --- incremental (cursor-backed) open-decisions fold ------------------------
#
# status_open_decisions above re-reads and re-folds a status file's ENTIRE
# lifetime on every call, so its cost grows with total log size. A per-drain
# fleet-wide scan using that whole-file function would pay that cost for every
# task on every wake, which grows unbounded as tasks run longer and accumulate
# status history. status_open_decisions_incremental and scan_open_decisions_incremental
# below are the bounded-cost siblings used for that per-drain path: each call
# reads only the bytes appended to a status file since its own last call (a
# persisted per-file byte cursor) and folds just those new lines into a
# persisted running open-set, via the exact same _fm_decision_fold_action rule
# status_open_decisions uses - so the two strategies can never disagree on what
# is open. Cost is bounded by NEW appends since the last drain, not by the
# status file's total lifetime size.
#
# Correctness invariant (unchanged from the whole-file fold): an open decision
# is dropped ONLY by an explicit resolved/captain-held line for its exact key,
# never by cursor advancement, age, or being buried under later appends - the
# persisted open-set carries every still-open key forward across calls
# regardless of how much new unrelated log content has since been folded in.
#
# The cursor format is `version`, `offset`, `ident`, then the folded open set.
# Bump FM_OPEN_DECISIONS_FOLD_VERSION whenever _fm_decision_fold_action semantics
# change so older persisted interpretations are rebuilt from byte 0.
#
# Cursor invalidation is deliberately minimal, matching how status files are
# ACTUALLY used in this repo: every one is created once (`>`) and only ever
# appended to (`>>`) - never replaced, renamed, or rewritten in place. So the
# only two ways a cursor can go stale are a shrink (truncated) or the file at
# this path being a different file than before (replaced/rotated/recreated),
# which a changed device+inode makes an O(1) check via a single `stat` call -
# no content hashing, no re-reading the consumed prefix. Either signal falls
# back to a full re-fold of the whole current file from byte 0 - byte for byte
# what status_open_decisions itself would compute - and rewrites the cursor
# from that clean baseline. A same-inode, same-size, in-place byte edit is NOT
# detected; that is a deliberately accepted gap because no code path in this
# repo ever does that to a status file.
#
# The other real failure mode is OUR OWN read failing (a stat/wc/span-read I/O
# error), not a malformed writer: every such read here is checked, and on
# failure this reports the already-trusted persisted set unchanged rather than
# risking a silent invalidation that would wipe it - never a bare "empty" as if
# nothing were open.
#
# Not a pure status-file read: this writes/rewrites the sibling cursor file as a
# side effect (state/.<task>.open-decisions-cursor), the library's second
# documented exception to the pure-read rule after crew_absorb_class. The write
# is atomic (temp file + rename), so a crash between calls leaves either the
# prior cursor or the new one, never a partial one. bin/fm-wake-drain.sh calls
# this only after releasing the wake-queue lock, so a hypothetical race between
# two overlapping drains can at worst redo a little folding work twice - never
# drop an open decision - because a losing writer's offset can only ever be
# equal to or behind an already-recorded byte position, and the next call
# re-derives from whatever offset actually landed on disk.
_fm_open_decisions_cursor_path() {  # <status-file>
  local f=$1 dir base
  dir=$(dirname "$f")
  base=$(basename "$f")
  printf '%s/.%s.open-decisions-cursor' "$dir" "${base%.status}"
}

# Portable device:inode identity for the rotation/recreation check below.
_fm_open_decisions_file_ident() {  # <file> -> "dev:inode", empty on I/O failure
  local f=$1
  if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    LC_ALL=C stat -f '%d:%i' "$f" 2>/dev/null
  else
    LC_ALL=C stat -c '%d:%i' "$f" 2>/dev/null
  fi
}

FM_OPEN_DECISIONS_FOLD_VERSION=7

_fm_status_file_size() {  # <status-file>
  local f=$1
  if [ -n "${FM_STATUS_SIZE_READER:-}" ]; then
    "$FM_STATUS_SIZE_READER" "$f"
    return
  fi
  if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    LC_ALL=C stat -f '%z' "$f" 2>/dev/null
  else
    LC_ALL=C stat -c '%s' "$f" 2>/dev/null
  fi
}

_fm_status_read_span() {  # <status-file> <start-offset> <byte-length>
  local f=$1 start=$2 length=$3
  if [ -n "${FM_STATUS_SPAN_READER:-}" ]; then
    "$FM_STATUS_SPAN_READER" "$f" "$start" "$length"
    return
  fi
  perl -MFcntl=:DEFAULT -e '
    my ($path, $start, $length) = @ARGV;
    sysopen(my $file, $path, O_RDONLY | O_NOFOLLOW) or exit 1;
    sysseek($file, $start, 0) == $start or exit 1;
    while ($length > 0) {
      my $want = $length > 65536 ? 65536 : $length;
      my $read = sysread($file, my $chunk, $want);
      defined($read) && $read > 0 or exit 1;
      print $chunk or exit 1;
      $length -= $read;
    }
  ' "$f" "$start" "$length"
}

status_observed_signature() {  # <status-file> [size] [identity]
  local f=$1 size=${2-} ident=${3-} path_state link_target=- access kind encoded
  if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    path_state=$(stat -f '%HT:%p' "$f" 2>/dev/null) || path_state=stat-error
  else
    path_state=$(stat -c '%F:%f' "$f" 2>/dev/null) || path_state=stat-error
  fi
  if [ -L "$f" ]; then
    link_target=$(readlink "$f" 2>/dev/null) || link_target=readlink-error
    kind=symlink
  elif [ ! -e "$f" ]; then
    kind=absent
  elif [ ! -f "$f" ]; then
    kind=nonregular
  elif [ -r "$f" ]; then
    kind=readable
  else
    kind=unreadable
  fi
  if [ -z "$size" ]; then
    size=$(_fm_status_file_size "$f") || size='size-error'
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) size='size-error' ;; esac
  fi
  if [ -z "$ident" ]; then
    ident=$(_fm_open_decisions_file_ident "$f") || ident=identity-error
    [ -n "$ident" ] || ident=identity-error
  fi
  if [ -r "$f" ]; then access=readable; else access=unreadable; fi
  encoded=$(printf '%s\0%s\0%s\0%s\0%s\0%s' \
    "$size" "$ident" "$path_state" "$link_target" "$access" "$kind" \
    | LC_ALL=C od -An -v -tx1 | tr -d ' \n') || return 1
  printf 'r1:%s' "$encoded"
}

# --- legacy seen-marker identity -------------------------------------------
#
# Both supervisors still carry a dedup marker predating the cursors above: the
# daemon's state/.subsuper-seen-status-<task>, whose content is the exact status
# line it last escalated, and the watcher's state/.seen-<file>, whose content is
# that file's "<inode>:<size>:<mtime>" stat signature. Neither records WHICH
# status object it was written against, so the first reconciliation ordered
# marker against status file by TIMESTAMP and treated a marker at least as new
# as the file as still describing it.
#
# An mtime is not an identity. A status file replaced with its timestamp
# preserved - a restored backup, a home copied with `cp -p`, `rsync -t`, or
# `tar -p`, an explicit `touch -r` - keeps an mtime at or before the marker's,
# so the replacement's newly-actionable event read as an already-escalated
# duplicate and never reached the supervisor. The helpers below replace that
# ordering with the same device+inode identity the cursors already use, recorded
# in the "<endpoint>@<identity>" sidecar every current writer already commits, so
# an upgraded home converges onto the one dedup convention instead of keeping a
# weaker second one alive beside it.
#
# A marker that has never been bound carries no identity evidence at all, so
# the first observation after an upgrade still has to trust its recorded line.
# Binding it at that moment is exactly what makes every later observation
# identity-checked; that single observation is the deliberate limit of what an
# unbound marker can support, and it closes the moment the binding lands.

# Print the "<endpoint>@<identity>" binding recording <status-file> as
# classified through <endpoint>, in the same shape the escalate path commits.
# Fails without printing when the file is not a readable regular status file,
# when its identity or size cannot be read, or when <endpoint> is not a byte
# offset within it - a caller that cannot prove the binding must surface the
# event rather than suppress it. Pure read.
status_seen_binding() {  # <status-file> <endpoint>
  local f=$1 endpoint=$2 ident size
  case "$endpoint" in ''|*[!0-9]*) return 1 ;; esac
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  ident=$(_fm_open_decisions_file_ident "$f") || return 1
  [ -n "$ident" ] || return 1
  size=$(_fm_status_file_size "$f") || return 1
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  [ "$endpoint" -le "$size" ] || return 1
  printf '%s@%s' "$endpoint" "$ident"
}

# 0 when <legacy-marker>'s recorded dedup provably still describes <status-file>,
# 1 whenever that cannot be proven and the caller must therefore surface the
# event instead of suppressing it as a duplicate.
#
# The proof is the marker's own "<endpoint>@<identity>" sidecar, at endpoint 0:
# the marker is bound to one status object without claiming any of its bytes as
# classified, which is exactly what a marker recording only an escalated line
# can honestly assert. A marker with no sidecar has never been bound, so this
# binds it and trusts it once; from then on a mismatched identity - the whole
# point, since a restored or copied log keeps its timestamp but never its inode
# - refuses the suppression. A sidecar that already carries a real classified
# endpoint means the cursor path owns this file and the legacy marker must not
# speak for it, and an unreadable or malformed one proves nothing.
#
# NOT a pure status-file read: binding writes <legacy-marker>.offset, the fourth
# documented exception in this library. The write is what turns a marker that
# could only be reasoned about by timestamp into one checked by identity, so it
# has to land at the moment the marker is first trusted rather than at some later
# commit the caller may never reach. A failed or torn write is not fatal - it
# leaves no proof, so this refuses and the event surfaces.
status_legacy_marker_bind() {  # <legacy-marker> <status-file>
  local marker=$1 f=$2 sidecar recorded binding
  binding=$(status_seen_binding "$f" 0) || return 1
  sidecar="$marker.offset"
  if [ -e "$sidecar" ] || [ -L "$sidecar" ]; then
    [ -f "$sidecar" ] && [ -r "$sidecar" ] && [ ! -L "$sidecar" ] || return 1
    recorded=$(LC_ALL=C command cat "$sidecar" 2>/dev/null) || return 1
    [ "$recorded" = "$binding" ] || return 1
    return 0
  fi
  printf '%s' "$binding" > "$sidecar" || return 1
}

# Print the classification offset an unbound "<inode>:<size>:<mtime>" stat
# signature still supports for <status-file>: its recorded size when the
# recorded inode is still this file's inode, and 0 whenever that cannot be
# proven - a malformed signature, an unreadable file, or a replacement that
# allocated a new inode. 0 means "classify from byte zero", so an unprovable
# marker surfaces the whole log again instead of skipping past a replacement's
# events. Pure read.
status_legacy_signature_offset() {  # <status-file> <marker-content>
  local f=$1 raw=$2 inode size ident
  case "$raw" in *:*:*) ;; *) printf '0'; return 0 ;; esac
  inode=${raw%%:*}
  size=${raw#*:}; size=${size%%:*}
  case "$inode" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  case "$size" in ''|*[!0-9]*) printf '0'; return 0 ;; esac
  ident=$(_fm_open_decisions_file_ident "$f" 2>/dev/null) || { printf '0'; return 0; }
  [ "${ident#*:}" = "$inode" ] || { printf '0'; return 0; }
  printf '%s' "$size"
}

_fm_decision_origin_drop() {  # <origins> <key>
  local origin
  while IFS= read -r origin; do
    case "$origin" in "$2"$'\t'*) ;; *) [ -n "$origin" ] && printf '%s\n' "$origin" ;; esac
  done <<EOF
$1
EOF
}

_fm_status_open_decision_origins() {  # <status-file>
  local f=$1 line open='' after key verb note number=0 origins=''
  local resolve held
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    after=$(_fm_decision_fold_line "$open" "$line" "$resolve" "$held")
    key=$(_fm_decision_key "$line") || { open=$after; continue; }
    verb=$(status_line_verb "$line")
    note=$(status_line_note "$line")
    case "$verb" in
      needs-decision|blocked)
        if _fm_open_set_has "$after" "$key" \
          && [ "$(_fm_open_set_verb "$after" "$key")" = "$verb" ]; then
          case "$after" in
            "$key"$'\t'"$verb"$'\t'"$note"|*$'\n'"$key"$'\t'"$verb"$'\t'"$note")
              origins=$(_fm_decision_origin_drop "$origins" "$key")
              [ -n "$origins" ] && origins="${origins}"$'\n'
              origins="${origins}${key}"$'\t'"${number}"
              ;;
          esac
        fi
        ;;
      "$resolve"|"$held")
        _fm_open_set_has "$after" "$key" || origins=$(_fm_decision_origin_drop "$origins" "$key")
        ;;
    esac
    open=$after
  done < "$f"
  printf '%s' "$origins"
}

# Return the actionable events in the append-only span after <start-offset>.
# The record is <captured-end>\t<file-identity>\t<events>.  A return of 0
# means at least one event was found, 1 means the span was read successfully
# and was routine, and 2 means the status object could not be classified.
# Keyed needs-decision/blocked events are reported only while their exact
# opening remains live in the whole-file decision fold, so a resolved key is
# never re-surfaced merely because it was followed by routine progress.
# With optional <record-var>, it assigns the record instead of printing it;
# with optional <needs-decision-var>, it also assigns 1 when the span newly
# surfaces a needs-decision, captain-held declaration, or pending-reply
# escalation, otherwise 0. This side-band classification never changes the
# event text.
status_span_first_actionable_record() {  # <status-file> <start-offset> [record-var] [needs-decision-var]
  local f=$1 start=${2:-0} output_var=${3-} needs_var=${4-} size ident cur_ident scratch chunk_file full_file prefix_file result
  local line verb key origins='' folded=0 rc=1 failed=0 prefix_lines=0 line_number=0 live_line='' events='' _line _key _fm_span_needs_decision=0
  [ -e "$f" ] || { [ -L "$f" ] && return 2; return 1; }
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 2
  ident=$(_fm_open_decisions_file_ident "$f") || return 2
  size=$(_fm_status_file_size "$f") || return 2
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 2 ;; esac
  case "$start" in ''|*[!0-9]*) start=0 ;; esac
  [ "$start" -le "$size" ] || start=0
  if [ "$start" -ge "$size" ]; then
    result="${size}"$'\t'"${ident}"
    if [ -n "$output_var" ]; then
      printf -v "$output_var" '%s' "$result"
      [ -z "$needs_var" ] || printf -v "$needs_var" '%s' 0
    else
      printf '%s' "$result"
    fi
    return 1
  fi
  scratch="$(_fm_open_decisions_cursor_path "$f").span.$$"
  chunk_file="${scratch}.span"; full_file="${scratch}.full"; prefix_file="${scratch}.prefix"
  _fm_status_read_span "$f" "$start" "$((size - start))" > "$chunk_file" 2>/dev/null \
    || { rm -f "$chunk_file" "$full_file" "$prefix_file"; return 2; }
  cur_ident=$(_fm_open_decisions_file_ident "$f") || {
    rm -f "$chunk_file" "$full_file" "$prefix_file"; return 2;
  }
  [ "$cur_ident" = "$ident" ] || { rm -f "$chunk_file" "$full_file" "$prefix_file"; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    line_number=$((line_number + 1))
    case "$line" in *[![:space:]]*) ;; *) continue ;; esac
    if status_is_captain_held "$line"; then
      # A transfer closes the status-log decision and remains non-actionable to
      # stale classification. The side-band marker lets signal routing surface
      # the captain-owned hold without changing that established stale verdict.
      _fm_span_needs_decision=1
      continue
    fi
    status_is_captain_relevant "$line" || continue
    verb=$(status_line_verb "$line")
    case "$verb" in
      needs-decision|blocked)
        key=$(_fm_decision_key "$line") || {
          [ -n "$events" ] && events="${events} ; "
          events="${events}${line}"; rc=0
          [ "$verb" = needs-decision ] && _fm_span_needs_decision=1
          continue
        }
        _fm_decision_key_transition_allowed "$key" "$(status_line_note "$line")" || {
          [ -n "$events" ] && events="${events} ; "
          events="${events}reconciliation-required: ${line}"; rc=0
          [ "$verb" = needs-decision ] && _fm_span_needs_decision=1
          continue
        }
        if [ "$folded" -eq 0 ]; then
          _fm_status_read_span "$f" 0 "$size" > "$full_file" 2>/dev/null \
            || { failed=1; break; }
          if [ "$start" -gt 0 ]; then
            _fm_status_read_span "$full_file" 0 "$start" > "$prefix_file" 2>/dev/null \
              || { failed=1; break; }
            while IFS= read -r _line || [ -n "$_line" ]; do prefix_lines=$((prefix_lines + 1)); done < "$prefix_file"
          fi
          origins=$(_fm_status_open_decision_origins "$full_file") || { failed=1; break; }
          folded=1
        fi
        live_line=$(while IFS=$(printf '\t') read -r _key _line; do
          [ "$_key" = "$key" ] && { printf '%s' "$_line"; break; }
        done <<EOF
$origins
EOF
        )
        [ -n "$live_line" ] && [ "$((prefix_lines + line_number))" -eq "$live_line" ] || continue
        [ -n "$events" ] && events="${events} ; "
        events="${events}${line}"
        if [ "$verb" = needs-decision ] || { [ "$verb" = blocked ] &&
          _fm_is_pending_reply_escalation "$key" "$(status_line_note "$line")"; }; then
          _fm_span_needs_decision=1
        fi
        rc=0
        ;;
      *)
        [ -n "$events" ] && events="${events} ; "
        events="${events}${line}"; rc=0
        ;;
    esac
  done < "$chunk_file"
  rm -f "$chunk_file" "$full_file" "$prefix_file"
  [ "$failed" -eq 0 ] || return 2
  if [ "$rc" -eq 0 ]; then result="${size}"$'\t'"${ident}"$'\t'"${events}"; else result="${size}"$'\t'"${ident}"; fi
  if [ -n "$output_var" ]; then
    printf -v "$output_var" '%s' "$result"
    [ -z "$needs_var" ] || printf -v "$needs_var" '%s' "$_fm_span_needs_decision"
  else
    printf '%s' "$result"
  fi
  return "$rc"
}

status_span_first_actionable() {  # <status-file> <start-offset>
  local record rc rest
  if record=$(status_span_first_actionable_record "$1" "${2:-0}"); then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    rest=${record#*$'\t'}
    printf '%s' "${rest#*$'\t'}"
  fi
  return "$rc"
}

status_span_has_actionable() {  # <status-file> <start-offset>
  status_span_first_actionable_record "$1" "${2:-0}" >/dev/null
}

# The fourth field of each .status-presentation-cursor row is the task's
# delivered frontier for the completion-delivery contract: the greatest status
# byte endpoint such that every captain-facing obligation event at or before
# it has a receipt in completion-deliveries.jsonl. fm-wake-drain.sh's
# STATUS OUTCOME BACKSTOP section computes it through fm-branch-outcome.sh's
# completions scan and feeds it back through the commit below; it bounds the
# next scan and is never a presentation marker.

status_open_decisions_incremental() {  # <status-file> [<captured-end-offset>] [timed]
  local f=$1 captured_end=${2:-} timed=${3:-} cf offset ident open='' trusted_open='' cursor_data first rest offset_line ident_line
  local version='' size actual_size cur_ident resolve held chunk_file chunk_size line cursor_dirty=0
  local target_cursor fold_version observed_at=${4:-}
  case "$timed" in ''|timed) ;; *) return 2 ;; esac
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  cf=$(_fm_open_decisions_cursor_path "$f")
  fold_version=$FM_OPEN_DECISIONS_FOLD_VERSION
  if [ "$timed" = timed ]; then
    cf="$cf.timed"
    fold_version="$fold_version:timed:2"
    [ -n "$observed_at" ] || observed_at=$(date +%s)
  fi
  offset=0
  ident=''
  if [ -f "$cf" ] && [ -r "$cf" ] && [ ! -L "$cf" ]; then
    cursor_data=$(LC_ALL=C command cat "$cf" 2>/dev/null) || cursor_data=''
  fi
  if [ -n "${cursor_data:-}" ]; then
    first=${cursor_data%%$'\n'*}
    case "$first" in
      version=*)
        version=${first#version=}
        [ "$version" = "$fold_version" ] || version=''
        rest=${cursor_data#*$'\n'}
        offset_line=${rest%%$'\n'*}
        case "$offset_line" in
          offset=*) offset=${offset_line#offset=} ;;
          *) offset=0; version='' ;;
        esac
        case "$offset" in
          ''|*[!0-9]*) offset=0; version='' ;;
          *)
            case "$rest" in
              *$'\n'*)
                rest=${rest#*$'\n'}
                ident_line=${rest%%$'\n'*}
                case "$ident_line" in
                  ident=*)
                    ident=${ident_line#ident=}
                    case "$rest" in
                      *$'\n'*) open=${rest#*$'\n'} ;;
                    esac
                    if [ -n "$version" ] && [ -n "$ident" ]; then trusted_open=$open; fi
                    ;;
                  *) offset=0; version='' ;;
                esac
                ;;
              *) offset=0; version='' ;;
            esac
            ;;
        esac
        ;;
    esac
  fi

  # A stat/size-read failure is a genuine I/O error, not "the file is empty" -
  # report the already-trusted persisted set unchanged rather than risking a
  # silent invalidation that would wipe it.
  cur_ident=$(_fm_open_decisions_file_ident "$f") || { printf '%s' "$trusted_open"; return 0; }
  [ -n "$cur_ident" ] || { printf '%s' "$trusted_open"; return 0; }
  actual_size=$(_fm_status_file_size "$f") \
    || { printf '%s' "$trusted_open"; return 0; }
  actual_size=${actual_size//[[:space:]]/}
  case "$actual_size" in ''|*[!0-9]*) printf '%s' "$trusted_open"; return 0 ;; esac
  if [ -n "$captured_end" ]; then
    case "$captured_end" in
      ''|*[!0-9]*) printf '%s' "$trusted_open"; return 0 ;;
    esac
    [ "$captured_end" -le "$actual_size" ] || { printf '%s' "$trusted_open"; return 0; }
    size=$captured_end
  else
    size=$actual_size
  fi

  if [ -z "$version" ] || [ -z "$ident" ] || [ "$ident" != "$cur_ident" ] || [ "$offset" -gt "$actual_size" ]; then
    offset=0
    open=''
    trusted_open=''
    cursor_dirty=1
  fi

  if [ "$offset" -lt "$size" ]; then
    chunk_file="$cf.read.$$"
    _fm_status_read_span "$f" "$offset" "$((size - offset))" > "$chunk_file" 2>/dev/null \
      || { rm -f "$chunk_file"; printf '%s' "$trusted_open"; return 0; }
    chunk_size=$(LC_ALL=C wc -c < "$chunk_file" 2>/dev/null) \
      || { rm -f "$chunk_file"; printf '%s' "$trusted_open"; return 0; }
    chunk_size=${chunk_size//[[:space:]]/}
    case "$chunk_size" in
      ''|*[!0-9]*) rm -f "$chunk_file"; printf '%s' "$trusted_open"; return 0 ;;
    esac
    # Test-only observability seam (off by default, no production behavior
    # change): when set, records exactly how many bytes THIS call folded, so a
    # test can assert the incremental path stays bounded by new appends rather
    # than re-reading the whole file, without relying on timing or source text.
    [ -n "${FM_OPEN_DECISIONS_READ_PROBE:-}" ] \
      && printf '%s\t%s\n' "$f" "$chunk_size" >> "$FM_OPEN_DECISIONS_READ_PROBE"
    resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
    held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
    while IFS= read -r line || [ -n "$line" ]; do
      open=$(_fm_decision_fold_line "$open" "$line" "$resolve" "$held" "$timed" "$observed_at")
    done < "$chunk_file"
    rm -f "$chunk_file"
    offset=$size
    cursor_dirty=1
  fi
  if [ "$cursor_dirty" -eq 1 ]; then
    target_cursor="$cf.tmp.$$"
    {
      printf 'version=%s\n' "$fold_version"
      printf 'offset=%s\n' "$size"
      printf 'ident=%s\n' "$cur_ident"
      if [ -n "$open" ]; then printf '%s' "$open"; fi
    } > "$target_cursor" || return 1
    mv -f "$target_cursor" "$cf" || return 1
  fi
  printf '%s' "$open"
}

# Incremental sibling of scan_open_decisions: same fleet-wide directory walk and
# output shape ("<task>\t<key>\t<verb>\t<note>" per open decision), but folds
# each task's status log through status_open_decisions_incremental instead of
# the whole-file status_open_decisions, so a fleet-wide per-drain scan stays
# bounded by new appends rather than total lifetime log size across every task.
scan_open_decisions_incremental() {  # <state>
  local state=$1 f task open line
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    open=$(status_open_decisions_incremental "$f") || continue
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done
  return 0
}

status_presentation_snapshot() {  # <state>
  local state=$1 f task size ident
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    size=$(_fm_status_file_size "$f") || return 1
    size=${size//[[:space:]]/}
    ident=$(_fm_open_decisions_file_ident "$f") || return 1
    case "$size" in ''|*[!0-9]*) return 1 ;; esac
    [ -n "$ident" ] || return 1
    printf '%s\t%s\t%s\n' "$task" "$size" "$ident" || return 1
  done
}

status_presentation_cursor_offset() {  # <status-file>
  local f=$1 state task manifest data row_task offset ident legacy backstop extra cur_ident size
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  state=${f%/*}
  task=${f##*/}; task=${task%.status}
  manifest="$state/.status-presentation-cursor"
  if [ -e "$manifest" ] || [ -L "$manifest" ]; then
    [ -f "$manifest" ] && [ -r "$manifest" ] && [ ! -L "$manifest" ] || return 1
    data=$(LC_ALL=C command cat "$manifest" 2>/dev/null) || return 1
    offset=
    while IFS=$(printf '\t') read -r row_task ident legacy backstop extra; do
      [ -n "$row_task" ] || continue
      [ -z "$extra" ] || return 1
      case "$legacy:$backstop" in *[!0-9:]*) return 1 ;; esac
      [ -n "$legacy" ] && [ -n "$ident" ] || return 1
      if [ "$row_task" = "$task" ]; then
        [ -z "$offset" ] || return 1
        offset=$legacy
        cur_ident=$ident
      fi
    done <<EOF
$data
EOF
    if [ -z "$offset" ]; then
      printf '0'
      return 0
    fi
    ident=$cur_ident
  else
    legacy=$(_fm_open_decisions_cursor_path "$f")
    if [ -e "$legacy" ] || [ -L "$legacy" ]; then
      status_open_decisions_cursor_offset "$f"
      return
    fi
    offset=0
    ident=$(_fm_open_decisions_file_ident "$f") || return 1
  fi
  cur_ident=$(_fm_open_decisions_file_ident "$f") || return 1
  size=$(_fm_status_file_size "$f") || return 1
  size=${size//[[:space:]]/}
  case "$size:$offset" in *[!0-9:]*) return 1 ;; esac
  if [ "$ident" != "$cur_ident" ] || [ "$offset" -gt "$size" ]; then offset=0; fi
  printf '%s' "$offset"
}

status_outcome_backstop_cursor_offset() {  # <status-file>
  local f=$1 state task manifest data row_task ident presented backstop extra current size
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  state=${f%/*}; task=${f##*/}; task=${task%.status}
  manifest="$state/.status-presentation-cursor"
  [ -e "$manifest" ] || { printf '0'; return 0; }
  [ -f "$manifest" ] && [ -r "$manifest" ] && [ ! -L "$manifest" ] || return 1
  data=$(LC_ALL=C command cat "$manifest" 2>/dev/null) || return 1
  while IFS=$(printf '\t') read -r row_task ident presented backstop extra; do
    [ -n "$row_task" ] || continue
    [ -z "$extra" ] || return 1
    case "$presented:$backstop" in *[!0-9:]*) return 1 ;; esac
    [ -n "$presented" ] && [ -n "$ident" ] || return 1
    if [ "$row_task" = "$task" ]; then
      current=$(_fm_open_decisions_file_ident "$f") || return 1
      size=$(_fm_status_file_size "$f") || return 1; size=${size//[[:space:]]/}
      case "$size" in ''|*[!0-9]*) return 1 ;; esac
      [ "$ident" = "$current" ] || { printf '0'; return 0; }
      backstop=${backstop:-0}; [ "$backstop" -le "$size" ] || backstop=0
      printf '%s' "$backstop"; return 0
    fi
  done <<EOF
$data
EOF
  printf '0'
}

status_retire_presentation_task() {  # <state> <task-id>
  local state=$1 task=$2 lock manifest tmp data row_task ident offset backstop extra rc=0 found=0 ledger
  ledger="$state/.open-decision-reminders"
  lock="$state/.status-presentation-lock"
  manifest="$state/.status-presentation-cursor"
  tmp="$manifest.tmp.$$"

  # A remote-home teardown can legitimately retire an endpoint ID that has no
  # status log in that home. Do not contend with that home's unrelated status
  # presenter in this no-op case. A concurrent presenter cannot add this task
  # without its status file, so a valid manifest with no matching row is a
  # durable proof that there is nothing to retire.
  if [ ! -e "$state/$task.status" ] && [ ! -L "$state/$task.status" ] \
    && [ ! -e "$state/.$task.open-decisions-cursor" ] \
    && [ ! -L "$state/.$task.open-decisions-cursor" ] \
    && [ ! -e "$state/.$task.open-decisions-cursor.timed" ] \
    && [ ! -L "$state/.$task.open-decisions-cursor.timed" ] \
    && [ ! -e "$ledger" ] && [ ! -L "$ledger" ]; then
    if [ ! -e "$manifest" ] && [ ! -L "$manifest" ]; then
      return 0
    fi
    if [ -f "$manifest" ] && [ -r "$manifest" ] && [ ! -L "$manifest" ] \
      && data=$(LC_ALL=C command cat "$manifest" 2>/dev/null); then
      while IFS=$(printf '\t') read -r row_task ident offset backstop extra; do
        [ -n "$row_task" ] || continue
        if [ -n "$extra" ] || [ -z "$ident" ]; then rc=1; break; fi
        case "$offset:$backstop" in *[!0-9:]*) rc=1; break ;; esac
        [ -n "$offset" ] || { rc=1; break; }
        [ "$row_task" != "$task" ] || found=1
      done <<EOF
$data
EOF
      [ "$rc" -ne 0 ] || [ "$found" -ne 0 ] || return 0
      rc=0
    fi
  fi

  fm_lock_acquire_wait "$lock" || return 1
  if [ -e "$manifest" ] || [ -L "$manifest" ]; then
    if [ ! -f "$manifest" ] || [ ! -r "$manifest" ] || [ -L "$manifest" ]; then
      rc=1
    elif ! data=$(LC_ALL=C command cat "$manifest" 2>/dev/null); then
      rc=1
    elif ! : > "$tmp"; then
      rc=1
    else
      while IFS=$(printf '\t') read -r row_task ident offset backstop extra; do
        [ -n "$row_task" ] || continue
        if [ -n "$extra" ] || [ -z "$ident" ]; then rc=1; break; fi
        case "$offset:$backstop" in *[!0-9:]*) rc=1; break ;; esac
        [ -n "$offset" ] || { rc=1; break; }
        if [ "$row_task" != "$task" ]; then
          printf '%s\t%s\t%s\t%s\n' "$row_task" "$ident" "$offset" "${backstop:-0}" >> "$tmp" \
            || { rc=1; break; }
        fi
      done <<EOF
$data
EOF
      if [ "$rc" -eq 0 ]; then mv -f "$tmp" "$manifest" || rc=1; fi
      [ "$rc" -eq 0 ] || rm -f "$tmp"
    fi
  fi
  if [ "$rc" -eq 0 ] && { [ -e "$ledger" ] || [ -L "$ledger" ]; }; then
    if [ -f "$ledger" ] && [ -r "$ledger" ] && [ ! -L "$ledger" ] \
      && data=$(LC_ALL=C command cat "$ledger" 2>/dev/null); then
      if _fm_decision_drop "$data" "$task" > "$tmp"; then
        mv -f "$tmp" "$ledger" || rc=1
      else
        rc=1
      fi
      rm -f "$tmp"
    else
      rc=1
    fi
  fi
  if [ "$rc" -eq 0 ]; then
    rm -f -- "$state/$task.status" "$state/.$task.open-decisions-cursor" \
      "$state/.$task.open-decisions-cursor.timed" \
      "$state/.seen-$(printf '%s.status' "$task" | tr '.' '_').offset" || rc=1
  fi
  fm_lock_release "$lock" || rc=1
  return "$rc"
}

status_acknowledge_presented_snapshot() {  # <state> <snapshot> [<fully-presented-task-ids>]
  local state=$1 snapshot=$2 fully_presented=${3:-} task endpoint ident f offset lines line safe
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    safe=false
    case "
$fully_presented
" in *$'\n'"$task"$'\n'*) safe=true ;; esac
    if [ "$safe" = false ]; then
      f="$state/$task.status"
      offset=$(status_presentation_cursor_offset "$f") || return 1
      lines=$(status_new_lines_since_cursor "$f" "$endpoint") || return 1
      # Once any informational line in this span is presented fleet-wide, the
      # contiguous cursor may advance through the captured endpoint. Routine
      # lines remain unacknowledged only while they are the sole unread content,
      # preserving delayed signal annotations without replaying a handled note
      # that happened to follow a routine line.
      while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
          *[![:space:]]*)
            if status_line_is_unread_surface "$line"; then safe=true; break; fi
            ;;
        esac
      done <<EOF
$lines
EOF
      if [ "$safe" = false ]; then endpoint=$offset; fi
    fi
    printf '%s\t%s\t%s\n' "$task" "$endpoint" "$ident" || return 1
  done <<EOF
$snapshot
EOF
}

status_commit_presentation_snapshot() {  # <state> <snapshot>
  local state=$1 snapshot=$2 task endpoint ident f cur_ident size tmp backstop acknowledged_task acknowledged_endpoint
  tmp="$state/.status-presentation-cursor.tmp.$$"
  : > "$tmp" || return 1
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    case "$endpoint" in ''|*[!0-9]*) rm -f "$tmp"; return 1 ;; esac
    [ -n "$ident" ] || { rm -f "$tmp"; return 1; }
    f="$state/$task.status"
    [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || { rm -f "$tmp"; return 1; }
    cur_ident=$(_fm_open_decisions_file_ident "$f") || { rm -f "$tmp"; return 1; }
    size=$(_fm_status_file_size "$f") || { rm -f "$tmp"; return 1; }
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) rm -f "$tmp"; return 1 ;; esac
    [ "$cur_ident" = "$ident" ] && [ "$endpoint" -le "$size" ] \
      || { rm -f "$tmp"; return 1; }
    backstop=$(status_outcome_backstop_cursor_offset "$f") || { rm -f "$tmp"; return 1; }
    while IFS=$(printf '\t') read -r acknowledged_task acknowledged_endpoint; do
      [ "$acknowledged_task" = "$task" ] && backstop=$acknowledged_endpoint
    done <<EOF
${STATUS_OUTCOME_BACKSTOP_DELIVERED:-}
EOF
    case "$backstop" in ''|*[!0-9]*) rm -f "$tmp"; return 1 ;; esac
    [ "$backstop" -le "$size" ] || { rm -f "$tmp"; return 1; }
    printf '%s\t%s\t%s\t%s\n' "$task" "$ident" "$endpoint" "$backstop" >> "$tmp" \
      || { rm -f "$tmp"; return 1; }
  done <<EOF
$snapshot
EOF
  mv -f "$tmp" "$state/.status-presentation-cursor" || { rm -f "$tmp"; return 1; }
}

scan_open_decisions_snapshot() {  # <state> <task-and-endpoint-snapshot>
  local state=$1 snapshot=$2 task endpoint ident f open line
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    f="$state/$task.status"
    open=$(status_open_decisions_incremental "$f" "$endpoint") || return 1
    [ -n "$open" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$open
EOF
  done <<EOF
$snapshot
EOF
}

# --- unread status lines since the presentation cursor ----------------------
#
# The drain annotation historically printed only the newest status line, so a
# substantive `note:` answer immediately followed by a routine `note:` (or a
# pending-reply resolution buried under a later unrelated append) never reached
# the supervisor. Those verbs also never enter the OPEN DECISIONS fold, so they
# had no other surfacing path.
# These helpers are the ONE owner of "what is still unread since the last drain
# presentation": one fleet manifest records each status identity and last-
# presented byte offset, and one atomic replacement commits only the contiguous
# status spans that were successfully presented. A quiet fleet scan leaves
# routine working/done bytes unacknowledged so a subsequently published signal
# can still annotate them. A missing manifest row or changed file identity is
# offset 0 for the current file, while malformed or unreadable cursor state
# aborts presentation without advancing any offset. A trusted cursor at EOF
# prints nothing, so already-presented bytes are not replayed as new. Teardown
# retires a task's manifest row with its status file, so reusing a task ID starts
# the replacement log unread at byte 0. Informational `note:` lines and
# reserved-key pending-reply resolutions are the fleet-wide unread surface;
# they are not open decisions and are not persisted in the folded open-set.

# Read the legacy per-task open-decisions cursor used to seed the presentation
# offset before the fleet manifest exists. A fold-version mismatch, identity
# mismatch, or offset past the current size falls back to 0. Never writes unless
# a caller explicitly requests a migration snapshot.
status_open_decisions_cursor_offset() {  # <status-file>
  local f=$1 cf offset=0 ident='' version='' cursor_data first rest open=''
  local offset_line ident_line cur_ident size
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 1
  cf=$(_fm_open_decisions_cursor_path "$f")
  if [ -e "$cf" ] || [ -L "$cf" ]; then
    [ -f "$cf" ] && [ -r "$cf" ] && [ ! -L "$cf" ] || return 1
    if cursor_data=$(LC_ALL=C command cat "$cf" 2>/dev/null); then
      first=${cursor_data%%$'\n'*}
      case "$first" in
        version=*)
          version=${first#version=}
          [ "$version" = "$FM_OPEN_DECISIONS_FOLD_VERSION" ] || version=''
          rest=${cursor_data#*$'\n'}
          offset_line=${rest%%$'\n'*}
          case "$offset_line" in
            offset=*) offset=${offset_line#offset=} ;;
            *) offset=0; version='' ;;
          esac
          case "$offset" in
            ''|*[!0-9]*) offset=0; version='' ;;
            *)
              case "$rest" in
                *$'\n'*)
                  rest=${rest#*$'\n'}
                  ident_line=${rest%%$'\n'*}
                  case "$ident_line" in
                    ident=*)
                      ident=${ident_line#ident=}
                      case "$rest" in *$'\n'*) open=${rest#*$'\n'} ;; esac
                      ;;
                    *) offset=0; version='' ;;
                  esac
                  ;;
                *) offset=0; version='' ;;
              esac
              ;;
          esac
          ;;
      esac
    else
      return 1
    fi
  fi
  cur_ident=$(_fm_open_decisions_file_ident "$f") || return 1
  [ -n "$cur_ident" ] || return 1
  size=$(_fm_status_file_size "$f") || return 1
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) return 1 ;; esac
  if [ -z "$version" ] || [ -z "$ident" ] || [ "$ident" != "$cur_ident" ] || [ "$offset" -gt "$size" ]; then
    offset=0
    open=''
  fi
  if [ -n "${FM_STATUS_CURSOR_SNAPSHOT_FILE:-}" ]; then
    {
      printf 'version=%s\n' "$FM_OPEN_DECISIONS_FOLD_VERSION"
      printf 'offset=%s\n' "$offset"
      printf 'ident=%s\n' "$cur_ident"
      if [ -n "$open" ]; then printf '%s' "$open"; fi
    } > "$FM_STATUS_CURSOR_SNAPSHOT_FILE" || return 1
  fi
  printf '%s' "$offset"
}

# Print every non-blank status line whose bytes begin at or after the persisted
# presentation offset. Does not write the cursor. A missing manifest row or
# changed status identity reads the current file from offset 0; malformed or
# unreadable cursor state fails the scan. Symlinks and unreadable status files
# print nothing.
status_new_lines_since_cursor() {  # <status-file> [<captured-end-offset>]
  local f=$1 captured_end=${2:-} cf offset size actual_size chunk_file line rc=0
  [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] || return 0
  cf=$(_fm_open_decisions_cursor_path "$f")
  chunk_file="$cf.unread.$$"
  offset=$(status_presentation_cursor_offset "$f") || return 1
  case "$offset" in ''|*[!0-9]*) return 1 ;; esac
  actual_size=$(_fm_status_file_size "$f") || return 1
  actual_size=${actual_size//[[:space:]]/}
  case "$actual_size" in ''|*[!0-9]*) return 1 ;; esac
  if [ -n "$captured_end" ]; then
    case "$captured_end" in ''|*[!0-9]*) return 1 ;; esac
    [ "$captured_end" -le "$actual_size" ] || return 1
    size=$captured_end
  else
    size=$actual_size
  fi
  [ "$offset" -lt "$size" ] || return 0
  _fm_status_read_span "$f" "$offset" "$((size - offset))" > "$chunk_file" 2>/dev/null \
    || { rm -f "$chunk_file"; return 1; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *[![:space:]]*) printf '%s\n' "$line" || { rc=1; break; } ;;
    esac
  done < "$chunk_file"
  rm -f "$chunk_file"
  return "$rc"
}

# 0 when a status line is an informational `note:` or a reserved-key
# pending-reply resolution. Those lines never fold into OPEN DECISIONS, so the
# drain's unread-status surface is their only guaranteed presentation.
status_line_is_unread_surface() {  # <status-line>
  local line=$1 verb key resolve held
  [ -n "$line" ] || return 1
  verb=$(status_line_verb "$line")
  [ "$verb" = note ] && return 0
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  case "$verb" in
    "$resolve"|"$held") ;;
    *) return 1 ;;
  esac
  key=$(_fm_decision_key "$line") || return 1
  case "$key" in
    pending-reply-*) return 0 ;;
    *) return 1 ;;
  esac
}

# Fleet-wide unread informational lines: one "<task>\t<status-line>" row per
# still-unread `note:` or pending-reply resolution, in glob (task id) order.
# Prints nothing when none are unread. Directory scan rejects status symlinks
# the same way scan_open_decisions does.
scan_unread_surface_lines() {  # <state>
  local state=$1 f task lines line
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    task=$(basename "$f"); task="${task%.status}"
    lines=$(status_new_lines_since_cursor "$f") || return 1
    [ -n "$lines" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      status_line_is_unread_surface "$line" || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$lines
EOF
  done
  return 0
}

scan_unread_surface_snapshot() {  # <state> <task-and-endpoint-snapshot>
  local state=$1 snapshot=$2 task endpoint ident f lines line
  while IFS=$(printf '\t') read -r task endpoint ident; do
    [ -n "$task" ] || continue
    f="$state/$task.status"
    lines=$(status_new_lines_since_cursor "$f" "$endpoint") || return 1
    [ -n "$lines" ] || continue
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      status_line_is_unread_surface "$line" || continue
      printf '%s\t%s\n' "$task" "$line"
    done <<EOF
$lines
EOF
  done <<EOF
$snapshot
EOF
}

# Fold material routed-work phases in the same keyed event stream.
# A working or declared-pause event opens or replaces one phase for its key.
# A later done, failed, needs-decision, blocked, or resolved event carrying that
# key closes the phase, because it has moved to a terminal or separately tracked
# state.
# A bare legacy event uses the default key, preserving one-phase behavior.
# This fold is evidence about whether a parent event was explicitly superseded.
# It is never authoritative current crew state, and consumers must not let an open
# phase outrank a structured home snapshot or fm-crew-state result.
_fm_status_open_activities_stream() {
  local line verb key note resolve held open='' stripped pause
  resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
  held=${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}
  pause=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
  while IFS= read -r line || [ -n "$line" ]; do
    stripped=${line//[[:space:]]/}
    [ -n "$stripped" ] || continue
    verb=$(status_line_verb "$line")
    key=$(_fm_decision_key "$line") || continue
    case "$verb" in
      working|"$pause")
        note=$(status_line_note "$line")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        open="${open}${key}"$'\t'"${verb}"$'\t'"${note}"$'\n'
        ;;
      done|failed|needs-decision|blocked|"$resolve"|"$held")
        open=$(_fm_decision_drop "$open" "$key")
        [ -n "$open" ] && open="${open}"$'\n'
        ;;
    esac
  done
  printf '%s' "$open"
}

status_open_activities() {  # <status-file-or-dash>
  local f=$1
  if [ "$f" = - ]; then
    _fm_status_open_activities_stream
    return 0
  fi
  [ -f "$f" ] || return 0
  _fm_status_open_activities_stream < "$f"
}

# Captain-facing wake verdict; callers supply snapshot-bounded status lines and
# their last presented observation, not watcher event history or current state.
status_wake_needs_reply() {  # <kind> <historical-signal> <latest> <previous> <new-status>
  local kind=$1 historical=$2 latest=$3 previous=$4 new_status=$5
  status_is_terminal_verb "$latest" && return 0
  case "$kind" in
    stale)
      status_is_paused "$latest" && return 1
      [ -n "$latest" ] && [ "$latest" = "$previous" ] && return 1
      ;;
    signal)
      [ "$historical" = true ] && [ "$new_status" = false ] && return 1
      ;;
  esac
  return 0
}

# task id from a recorded window target, falling back to the tmux-shaped
# "<session>:fm-<id>" form when no metadata state is available.
window_to_task() {
  local w=$1 state=${2:-${STATE:-${FM_STATE_OVERRIDE:-}}} meta mw mt t line
  # Bytes, as grep reads them: in a UTF-8 locale read merges a line ending in an
  # invalid byte into the next one.
  local LC_ALL=C
  if [ -n "$state" ]; then
    for meta in "$state"/*.meta; do
      [ -e "$meta" ] || continue
      # One read in the shell keeps the last window= and terminal= values, so a
      # scan starts no process per meta; an unreadable meta reads as empty.
      mw='' mt=''
      {
        while IFS= read -r line || [ -n "$line" ]; do
          case "$line" in
            window=*) mw=${line#window=} ;;
            terminal=*) mt=${line#terminal=} ;;
          esac
        done < "$meta"
      } 2>/dev/null || true
      # The read below succeeds only at a NUL byte. As in grep, a record holding
      # one has no fields: it never matches a window, and it matches an empty one.
      if [ "$mw" = "$w" ] || [ "$mt" = "$w" ]; then
        if [ -n "$w" ] && { IFS= read -r -d '' _ < "$meta"; } 2>/dev/null; then continue; fi
      else
        if [ -n "$w" ]; then continue; fi
        if ! { IFS= read -r -d '' _ < "$meta"; } 2>/dev/null; then continue; fi
      fi
      t=${meta##*/}
      t=${t%.meta}
      printf '%s' "$t"
      return 0
    done
  fi
  t="${w##*:}"; t="${t#fm-}"; printf '%s' "$t"
}

# 0 (actionable) if ANY status file listed in a "signal:" wake carries a
# captain-relevant last line; 1 otherwise. Pass the space-separated file list that
# follows the "signal:" prefix. Non-.status arguments (e.g. .turn-ended markers,
# which never carry a verb) are skipped. A 1 here is NOT "benign" on its own: a
# no-verb signal (a bare turn-end, a working: note) is only benign when the crew is
# also provably working (signal_crew_provably_working below); otherwise it surfaces.
signal_reason_is_actionable() {  # <file> ...
  local f last
  for f in "$@"; do
    [ -e "$f" ] || continue
    case "$f" in *.status) ;; *) continue ;; esac
    last=$(last_status_line "$f")
    [ -n "$last" ] || continue
    status_is_captain_relevant "$last" && return 0
  done
  return 1
}

# Classify WHY an idle/stale crew MIGHT be safely absorbed instead of surfaced,
# from bin/fm-crew-state.sh's one authoritative current-state line
# ("state: <s> · source: <src> · <detail>"). Prints exactly one token:
#   working - an actively-running no-mistakes step (running/fixing/ci) or a busy
#             pane; the crew is legitimately mid-work on a static-looking pane
#             (e.g. waiting on CI);
#   paused  - the crew's authoritative current state is a declared external-wait
#             pause (paused:), which is EXPECTED to idle;
#   none    - neither, so the wake must surface (a stopped/finished/parked/failed/
#             torn-down/unknown crew, or an unreadable verdict).
# One fm-crew-state.sh read serves BOTH absorb reasons at once. Reading the state
# authoritatively (not the status log) is what keeps run-step precedence: a crew
# that appended paused: but then STARTED a run reports working, never paused.
# NOT a pure read: fm-crew-state.sh may make a bounded no-mistakes call, so callers
# run it only on no-verb signal and first-sighting stale paths, never every wake.
# FM_CREW_STATE_BIN lets tests stub the verdict.
crew_absorb_class() {  # <id>
  local id=$1 line state src
  [ -n "$id" ] || { printf 'none'; return; }
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) printf 'none'; return ;; esac
  state=${line#state: }; state=${state%% *}
  if [ "$state" = paused ]; then printf 'paused'; return; fi
  if [ "$state" = working ]; then
    src=${line#*source: }; src=${src%% *}
    case "$src" in run-step|pane) printf 'working'; return ;; esac
  fi
  printf 'none'
}

# 0 if crew <id> shows POSITIVE evidence it is still working (crew_absorb_class
# reports `working`). This is the "provably working" predicate at the heart of
# absorb-only-on-positive-evidence. This is the sole proof for stale wakes and the
# shared authoritative proof for no-verb signals. Where a home opts in, fm-watch.sh
# may additionally absorb a bare turn-end on bounded pane churn, while every other
# failed verdict surfaces
# because the crew may be done, waiting on a decision, or wedged. For stale panes
# it is checked before trusting the status log so a pre-validation captain-relevant
# line does not override an active run. See crew_absorb_class for the exact
# working/paused/none decision.
crew_is_provably_working() {  # <id>
  [ "$(crew_absorb_class "$1")" = working ]
}

# 0 if crew <id>'s authoritative current state is a declared external-wait pause.
# The stale path absorbs such a crew (on a long re-surface cadence) instead of
# escalating a possible wedge.
crew_is_paused() {  # <id>
  [ "$(crew_absorb_class "$1")" = paused ]
}

# The one spelling of the verdict component that says a parked gate's answer is
# owed by a HUMAN. bin/fm-crew-state.sh mints it (nm_gate_awaits_human_decision
# owns the derivation: the findings table's `action` column, read by position);
# crew_gate_awaits_human_decision below is its only consumer.
FM_GATE_HUMAN_DECISION='ask-user: authority decision'

# 0 if crew <id>'s authoritative current state is a no-mistakes gate whose answer
# is owed by a human rather than by the crewmate itself.
#
# `parked` alone cannot answer this: the gate's shape (awaiting_approval,
# fix_review, awaiting_agent) is reported parked in every case and does not by
# itself say who owes the answer; only a findings row whose `action` column is
# exactly `ask-user` does. A crewmate that goes quiet before answering its OWN
# gate is precisely the wedge the escalation ladder exists to catch, so only the
# minted component above - never the parked verdict, the gate name, or the
# finding text - admits a lane here.
#
# The whole component is compared for equality rather than searched for, so a
# gate name or a reconciliation note that happens to contain the words cannot
# mint it downstream either.
# On success it prints the reported run id, read from the line's whole
# `run: <id>` component, so the caller can bind the gate to the decision that
# names that run; a line carrying no run id is not evidence, since nothing could
# then tie a decision to this gate.
# Same cost and the same caveat as crew_absorb_class: one fm-crew-state.sh read,
# which may make a bounded no-mistakes call, so callers take it only where they
# already accept that cost.
crew_gate_awaits_human_decision() {  # <id> -> <run-id> on stdout
  local id=$1 line state src rest part human='' run=''
  [ -n "$id" ] || return 1
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) return 1 ;; esac
  state=${line#state: }; state=${state%% *}
  [ "$state" = parked ] || return 1
  src=${line#*source: }; src=${src%% *}
  [ "$src" = run-step ] || return 1
  rest="$line · "
  while [ -n "$rest" ]; do
    part=${rest%% · *}
    rest=${rest#* · }
    [ "$part" = "$FM_GATE_HUMAN_DECISION" ] && human=1
    case "$part" in "run: "?*) run=${part#run: } ;; esac
  done
  [ -n "$human" ] && [ -n "$run" ] || return 1
  case "$run" in *[[:space:]]*) return 1 ;; esac
  printf '%s\n' "$run"
}

# 0 when the crew's authoritative current state is run-step done: the
# no-mistakes pipeline finished (checks green awaiting merge, run completed,
# PR merged/closed) and no step is actively validating. A done crew is
# terminally idle by definition, so an idle pane is the expected shape, not
# wedge evidence. Callers use this to absorb completion-boundary and stale
# re-fires for a finished-but-still-in-flight row without trusting the status
# log's last line, which a trailing resolved event can push off-terminal.
# Reads the same one authoritative fm-crew-state.sh line as crew_absorb_class;
# unlike crew_is_provably_working (working-only) this matches done+run-step.
crew_is_run_step_done() {  # <id>
  local id=$1 line state src
  [ -n "$id" ] || return 1
  line=$("$FM_CREW_STATE_BIN" "$id" 2>/dev/null) || true
  case "$line" in state:*) ;; *) return 1 ;; esac
  state=${line#state: }; state=${state%% *}
  [ "$state" = "done" ] || return 1
  src=${line#*source: }; src=${src%% *}
  case "$src" in run-step) return 0 ;; *) return 1 ;; esac
}

# Directories excluded from the worktree write probe below, and the depth it walks.
# The excluded set is everything a supervisor read or a package manager can write
# without the crew doing any work - .git first, so firstmate's own read-only git
# commands against the worktree can never make the probe self-fulfilling - plus the
# large generated trees that would make the walk expensive. Both are overridable so
# a home with an unusual layout can widen or narrow the probe. The list is a skip
# list, so clearing it skips nothing and widens the walk to the whole depth-bounded
# tree; it never disables the probe, which would quietly cost the wedge detector a
# liveness input on a home that meant to widen it. Defaulted with the plain form so
# an explicitly empty value stays empty: clearing the knob in the environment is the
# documented way to ask for that wider walk, and treating empty as unset would hand
# the default skip list back to exactly the home that asked for more coverage.
FM_WORKTREE_WRITE_PRUNE=${FM_WORKTREE_WRITE_PRUNE-'.git node_modules .venv venv __pycache__ .mypy_cache .pytest_cache .ruff_cache .tox target dist build .next .cache vendor'}
FM_WORKTREE_WRITE_MAXDEPTH=${FM_WORKTREE_WRITE_MAXDEPTH:-6}

# Wall-clock seconds the probe's single walk may take. The walk runs synchronously
# inside the caller's poll loop at the exact moment an escalation would otherwise
# fire, and -xdev keeps it out of a nested mount but cannot help when the worktree
# root ITSELF sits on a hung network or container mount; unbounded, such a walk
# would wedge the very supervisor that exists to notice a wedge, stalling its
# heartbeat instead of escalating. Hitting the bound is a negative outcome like
# every other: it reads as no evidence, so the caller's escalation schedule is
# untouched and a stall that writes nothing still escalates on the existing
# schedule. A value that is not a positive integer is not a bound at all (`timeout
# 0` and the perl fallback's `alarm 0` both disable the deadline), so the default
# applies instead; the check lives at the point of use so an in-process override
# gets it too.
FM_WORKTREE_WRITE_TIMEOUT=${FM_WORKTREE_WRITE_TIMEOUT:-10}

# 0 when some regular file under <id>'s recorded worktree is newer than
# <anchor-file>: positive evidence the crew is still producing work even though its
# rendered pane has gone quiet. This is the third liveness input the wedge detector
# has, after pane quietness and the run step, and it exists because neither of
# those can see a crew that is writing source, then tests, then documentation
# behind a static pane - the 2026-08-14 case of eight consecutive possible-wedge
# escalations against a crew that was demonstrably working the whole time.
#
# 1 for every other outcome, including an id with no recorded worktree, a worktree
# that is gone, a missing anchor, and a walk that fails or finds nothing. Absence of
# evidence therefore always leaves the caller's existing escalation schedule
# untouched, so a crew that writes nothing still escalates exactly as before.
#
# A kind=secondmate task records a provisioned firstmate home, not a code tree, and
# such a home runs its OWN supervision inside it: its state/ directory churns a
# watcher beacon, pane hashes, and heartbeats whether or not the mate is producing
# anything, so a walk there would report liveness for a mate that has done nothing.
# Those homes are excluded outright rather than by pruning "state", which would also
# hide a legitimate source directory of that name in an ordinary worktree. The
# exclusion is a negative outcome like any other, so an unproductive mate keeps
# escalating on the caller's unchanged schedule.
#
# The anchor is the caller's own idle-window timer file, whose mtime already marks
# when the quiet window opened, so `-newer` needs no clock arithmetic, no temp
# file, and no portable mtime-setting. Not a pure status-file read (see the header):
# one pruned, depth-bounded, wall-clock-bounded walk per call, which callers must
# reach only when they are otherwise about to escalate, never on every poll. A walk
# that outlives FM_WORKTREE_WRITE_TIMEOUT is killed and reported as no evidence, so
# a hung mount costs the escalation nothing but the bound. -xdev holds that walk to the
# worktree's own filesystem rather than descending into a nested network or container
# mount, so a write that lands only under such a mount is one more negative outcome.
crew_worktree_written_since() {  # <id> <state> <anchor-file>
  local id=$1 state=$2 anchor=$3 wt kind name hit bound
  local -a names=() prune=()
  [ -n "$id" ] || return 1
  [ -f "$anchor" ] || return 1
  wt=$(grep '^worktree=' "$state/$id.meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  kind=$(grep '^kind=' "$state/$id.meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  [ "$kind" != secondmate ] || return 1
  if [ -e "$wt/.fm-secondmate-home" ] || [ -L "$wt/.fm-secondmate-home" ]; then
    return 1
  fi
  read -r -a names <<< "$FM_WORKTREE_WRITE_PRUNE"
  for name in ${names[@]+"${names[@]}"}; do
    [ "${#prune[@]}" -eq 0 ] || prune+=( -o )
    prune+=( -name "$name" )
  done
  bound=$FM_WORKTREE_WRITE_TIMEOUT
  case "$bound" in ''|*[!0-9]*|0) bound=10 ;; esac
  if [ "${#prune[@]}" -gt 0 ]; then
    hit=$(_fm_classify_run_timed "$bound" find "$wt" -xdev -maxdepth "$FM_WORKTREE_WRITE_MAXDEPTH" \
      \( "${prune[@]}" \) -prune -o -type f -newer "$anchor" -print -quit 2>/dev/null || true)
  else
    hit=$(_fm_classify_run_timed "$bound" find "$wt" -xdev -maxdepth "$FM_WORKTREE_WRITE_MAXDEPTH" \
      -type f -newer "$anchor" -print -quit 2>/dev/null || true)
  fi
  [ -n "$hit" ]
}

# 0 (benign/absorb) if EVERY task referenced by a no-verb "signal:" wake is provably
# working; 1 (actionable/surface) if any is not, or no task can be resolved. Pass the
# same space-separated file list as signal_reason_is_actionable. Files are mapped to
# task ids by stripping the .status / .turn-ended suffix; a no-verb wake with nothing
# provably working must surface, so an empty/unresolvable list returns 1.
signal_crew_provably_working() {  # <file> ...
  local f base task seen=""
  for f in "$@"; do
    base=${f##*/}
    case "$base" in
      *.status)        task=${base%.status} ;;
      *.turn-ended)    task=${base%.turn-ended} ;;
      *.turn-ended.*)  task=${base%.turn-ended.*} ;;
      *)               continue ;;
    esac
    [ -n "$task" ] || continue
    case " $seen " in *" $task "*) continue ;; esac
    if [ -n "$seen" ] && command -v watcher_checkpoint >/dev/null 2>&1; then
      watcher_checkpoint || return 1
    fi
    seen="$seen $task"
    crew_is_provably_working "$task" || return 1
  done
  [ -n "$seen" ] || return 1
  return 0
}

# 0 (terminal/actionable) if a stale window's last status line is
# captain-relevant; 1 otherwise, including the no-status case. A 1 only means
# "non-terminal"; the always-on watcher then applies crew_is_provably_working,
# while the away-mode daemon applies its persistence recheck.
stale_is_terminal() {  # <window> <state>
  local win=$1 state=$2 last
  last=$(last_status_line "$state/$(window_to_task "$win" "$state").status")
  [ -n "$last" ] && status_is_captain_relevant "$last"
}

# Print "<file>\t<task>\t<last-line>" for every state/*.status whose last line is
# captain-relevant. This is the cheap fleet-scan both supervisors run as a
# catch-all backstop for a captain-relevant status the per-wake path might miss.
# No dedup is applied here: each consumer dedupes against its own seen-state (the
# daemon against .subsuper-seen-status-*, the watcher against .seen-* signatures).
scan_captain_relevant_statuses() {  # <state>
  local state=$1 f last task
  for f in "$state"/*.status; do
    [ -e "$f" ] || continue
    last=$(last_status_line "$f")
    status_is_captain_relevant "$last" || continue
    task=$(basename "$f"); task="${task%.status}"
    printf '%s\t%s\t%s\n' "$f" "$task" "$last"
  done
  return 0
}
