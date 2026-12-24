#!/usr/bin/env bash
# Mechanical merge guards shared by bin/fm-pr-merge.sh and bin/fm-merge-local.sh.
# Each caller collects the reasons a merge must not run on standing authority,
# then lets fm_merge_guard_resolve refuse or apply the captain's override.
#
# Guards:
#   - accepted-blocked: a ship task whose bin/fm-receipt-check.sh <id> output
#     lists any accepted_blocked criterion is refused, naming each criterion id
#     and its recorded captain exception. Evidence that cannot be read refuses
#     too, because an accepted-blocked criterion cannot then be ruled out.
#     A main-owned landing record (kind=landing) is judged by the custody its
#     second mate reported with the PR-ready gate: missing or incomplete custody
#     refuses, and any reported accepted-blocked criterion refuses.
#     Tasks whose metadata kind is neither ship nor landing are not checked.
#   - red checks, unreported required checks, and the reviewed-head pin: owned
#     by bin/fm-pr-merge.sh, which adds its own reasons.
#   - yolo-off merge approval (bin/fm-pr-merge.sh): when the task metadata does
#     not record yolo=on (missing or any other value counts as off), a merge
#     requires a recorded captain decision on that same task whose answer
#     explicitly approves the merge, or --captain-instruction naming this PR
#     (#N, PR N, pull/N, merge N, or its URL) or task id; a bare number does
#     not. A decision recorded on another task never qualifies.
#     Every approval used is appended to the same durable log as one
#     fm-merge-approval.v1 JSON line before the merge runs; a record that
#     cannot be written refuses the merge.
#
# Override: --captain-instruction "<words>" carries the captain's concrete
# merge instruction verbatim; it must be one non-blank line, and
# fm_merge_guard_instruction_recorded refuses it before any guard runs unless
# bin/fm-captain-words.sh finds those words as one whole captain message,
# sentence, or line recorded within the last 24 hours, so words the captain never said, or said
# with a PR number added, never reach a guard. Standing yolo
# merge authority never satisfies a guard, and destructive or
# security-sensitive escalation rules are unchanged. When the flag overrides at
# least one reason, one fm-merge-override.v1 JSON line (task, script, target,
# overridden reasons, verbatim instruction, UTC time) is appended to
# data/<id>/captain-merge-instructions.jsonl before the merge runs; a record
# that cannot be written refuses the merge. A flag passed while no guard fires
# records nothing beyond any yolo-off approval record.
#
# Caller contract: set SCRIPT_DIR, FM_HOME, and FM_MERGE_GUARD_DATA (the data
# directory) before calling; callers validate ids with fm_pr_task_id_valid
# from bin/fm-pr-lib.sh.

# shellcheck source=bin/fm-captain-words.sh
. "$SCRIPT_DIR/fm-captain-words.sh"

FM_MERGE_GUARD_REASONS=
FM_MERGE_GUARD_DECISION_MODE=
FM_MERGE_GUARD_DECISION_ANSWER=

# A usable instruction is one line with at least one non-blank character.
fm_merge_guard_instruction_valid() {
  local words=${1:-}
  case "$words" in
    *$'\n'*|*$'\r'*) return 1 ;;
  esac
  [ -n "${words//[[:space:]]/}" ]
}

# Whether task metadata records standing merge authority. Only exactly "on" is
# standing authority; a missing or any other value is off (fail closed).
fm_merge_guard_yolo_is_on() {  # <yolo-value>
  [ "${1:-}" = on ]
}

# Whether <instruction> is the captain's own words: one whole message, sentence,
# or line in the captain's words record within the last 24 hours (owner:
# bin/fm-captain-words.sh). Prints the refusal and returns 1 otherwise.
fm_merge_guard_instruction_recorded() {  # <data-dir> <instruction> <task-id> <target>
  local data=$1 instruction=$2 id=$3 target=$4
  fm_captain_words_check "$data" "$instruction" 86400 '' '' 24h >/dev/null && return 0
  printf 'error: refusing to merge %s for task %s: --captain-instruction must quote the captain'"'"'s own recorded words\n' \
    "$target" "$id" >&2
  return 1
}

# Whether <text> names <task-id> or PR <pr-number>; all three are required here.
# The naming rule itself is owned by fm_captain_words_names.
fm_merge_guard_names_pr_or_task() {  # <text> <task-id> <pr-number>
  [ -n "${1:-}" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 1
  fm_captain_words_names "$1" "$2" "$3"
}

# Whether a recorded decision answer explicitly approves merging this task/PR.
# A bare merge phrase, or a merge verb with a reference to this PR or task id,
# qualifies; a negative or unrelated multi-step instruction does not.
fm_merge_guard_decision_approves_merge() {  # <answer> <task-id> <pr-number>
  local answer=${1:-} id=${2:-} number=${3:-} trimmed lower core
  trimmed=$(printf '%s' "$answer" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -n "$trimmed" ] || return 1
  lower=$(printf '%s' "$trimmed" | tr '[:upper:]' '[:lower:]')
  if printf '%s\n' "$lower" | LC_ALL=C grep -Eq \
    "(^|[^a-z])(not|never|no|dont|don't|defer|hold|wait|skip|cancel|abort|stop|block)([^a-z]|$)"; then
    return 1
  fi
  core=$(printf '%s' "$trimmed" | LC_ALL=C sed 's/^[^A-Za-z0-9]*//; s/[^A-Za-z0-9]*$//' \
    | tr '[:upper:]' '[:lower:]')
  case "$core" in
    merge|merge\ it|merge\ now|merge\ this|merge\ this\ pr|merge\ the\ pr|merge\ pr|\
      approve\ merge|approve\ the\ merge|approved\ to\ merge)
      return 0
      ;;
  esac
  if printf '%s\n' "$core" | LC_ALL=C grep -Eq \
    "(^|[^a-z])(merge|merges|merged|merging)([^a-z]|$)"; then
    fm_merge_guard_names_pr_or_task "$trimmed" "$id" "$number"
    return $?
  fi
  return 1
}

# Read the newest recorded captain decision on <task-id> and set the mode and
# answer globals when that answer explicitly approves merging <pr-number>.
# Only this task's record is consulted; another task's decision never reaches
# this read. Returns 0 only on a qualifying approval.
fm_merge_guard_check_pr_decision() {  # <task-id> <pr-number>
  local id=$1 number=$2 output rc=0 mode answer
  FM_MERGE_GUARD_DECISION_MODE=
  FM_MERGE_GUARD_DECISION_ANSWER=
  output=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$FM_MERGE_GUARD_DATA" \
    "$SCRIPT_DIR/fm-captain-hold.sh" answered "$id" 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || return 1
  mode=$(printf '%s\n' "$output" | sed -n '1p')
  answer=$(printf '%s\n' "$output" | sed -n '2p')
  [ -n "$mode" ] && [ "$mode" != reconciled ] || return 1
  fm_merge_guard_decision_approves_merge "$answer" "$id" "$number" || return 1
  # shellcheck disable=SC2034 # Public result read by bin/fm-pr-merge.sh.
  FM_MERGE_GUARD_DECISION_MODE=$mode
  # shellcheck disable=SC2034 # Public result read by bin/fm-pr-merge.sh.
  FM_MERGE_GUARD_DECISION_ANSWER=$answer
}

# Append one durable approval record used to authorize a yolo-off merge. A
# record that cannot be written refuses the merge before the forge call.
fm_merge_guard_record_approval() {  # <task-id> <script-name> <target> <pr-number> <kind> <detail> [mode]
  local id=$1 script=$2 target=$3 number=$4 kind=$5 detail=$6 mode=${7:-}
  local dir log now line
  dir="$FM_MERGE_GUARD_DATA/$id"
  log="$dir/captain-merge-instructions.jsonl"
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [ "$kind" = captain-decision ]; then
    line=$(jq -cn --arg task "$id" --arg script "$script" --arg target "$target" \
      --argjson pr "$number" --arg detail "$detail" --arg mode "$mode" --arg at "$now" \
      '{schema:"fm-merge-approval.v1",task:$task,script:$script,target:$target,pr:$pr,approval:"captain-decision",decision_mode:$mode,captain_decision:$detail,at:$at}') \
      || line=
  else
    line=$(jq -cn --arg task "$id" --arg script "$script" --arg target "$target" \
      --argjson pr "$number" --arg detail "$detail" --arg at "$now" \
      '{schema:"fm-merge-approval.v1",task:$task,script:$script,target:$target,pr:$pr,approval:"captain-instruction",captain_instruction:$detail,at:$at}') \
      || line=
  fi
  if [ -z "$line" ] || [ -L "$dir" ] || [ -L "$log" ] || ! mkdir -p "$dir" \
    || ! printf '%s\n' "$line" >> "$log"; then
    printf 'error: refusing to merge %s for task %s: the %s approval could not be recorded at %s\n' \
      "$target" "$id" "$kind" "$log" >&2
    return 1
  fi
}

fm_merge_guard_add_reason() {
  if [ -n "$FM_MERGE_GUARD_REASONS" ]; then
    FM_MERGE_GUARD_REASONS="$FM_MERGE_GUARD_REASONS"$'\n'"$1"
  else
    FM_MERGE_GUARD_REASONS=$1
  fi
}

# A main-owned landing record (bin/fm-landing.sh) cannot read the second mate's
# evidence, so it holds the custody the mate's own PR-ready gate reported: the
# guard refuses unless that custody says the evidence was complete, and refuses
# naming every accepted-blocked criterion it lists.
fm_merge_guard_check_landing_custody() {  # <meta-file>
  local meta=$1 evidence blocked
  evidence=$(sed -n 's/^custody_evidence=//p' "$meta" 2>/dev/null | tail -1)
  blocked=$(sed -n 's/^custody_blocked=//p' "$meta" 2>/dev/null | tail -1)
  if [ "$evidence" != complete ]; then
    fm_merge_guard_add_reason "the second mate reported no complete acceptance evidence for this PR, so an accepted-blocked criterion cannot be ruled out"
  elif [ "$blocked" != none ]; then
    fm_merge_guard_add_reason "acceptance criteria accepted as blocked: ${blocked:-unknown} (captain exceptions are recorded in the second mate's home)"
  fi
}

# fm_merge_guard_check_accepted_blocked <task-id> <meta-file>
fm_merge_guard_check_accepted_blocked() {
  local id=$1 meta=$2 kind out rc=0 blocked
  kind=$(grep '^kind=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
  if [ "$kind" = landing ]; then
    fm_merge_guard_check_landing_custody "$meta"
    return 0
  fi
  [ "$kind" = ship ] || return 0
  out=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$FM_MERGE_GUARD_DATA" \
    "$SCRIPT_DIR/fm-receipt-check.sh" "$id" 2>/dev/null) || rc=$?
  if [ "$rc" -ge 2 ] || ! blocked=$(printf '%s' "$out" | jq -er '
      .accepted_blocked
      | if type == "array" then . else error("no accepted_blocked") end
      | map(.criterion + " (captain exception: " + (.captain_exception // "") + ")")
      | join(", ")' 2>/dev/null); then
    fm_merge_guard_add_reason "acceptance evidence for task $id could not be read, so an accepted-blocked criterion cannot be ruled out"
    return 0
  fi
  [ -z "$blocked" ] \
    || fm_merge_guard_add_reason "acceptance criteria accepted as blocked: $blocked"
}

# fm_merge_guard_resolve <task-id> <script-name> <target> <instruction>
# Returns 0 when the merge may run, 1 after printing a refusal.
fm_merge_guard_resolve() {
  local id=$1 script=$2 target=$3 instruction=$4 reason dir log reasons_json now
  [ -n "$FM_MERGE_GUARD_REASONS" ] || return 0
  if [ -z "$instruction" ]; then
    while IFS= read -r reason; do
      printf 'error: refusing to merge %s for task %s: %s\n' "$target" "$id" "$reason" >&2
    done <<EOF
$FM_MERGE_GUARD_REASONS
EOF
    printf 'error: standing merge authority does not cover this merge; only the captain'"'"'s explicit instruction for it does: retry with --captain-instruction "<the captain'"'"'s exact words>"\n' >&2
    return 1
  fi
  dir="$FM_MERGE_GUARD_DATA/$id"
  log="$dir/captain-merge-instructions.jsonl"
  reasons_json=$(printf '%s\n' "$FM_MERGE_GUARD_REASONS" | jq -Rsc 'split("\n") | map(select(length > 0))') \
    || reasons_json=
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [ -z "$reasons_json" ] || [ -L "$dir" ] || [ -L "$log" ] || ! mkdir -p "$dir" \
    || ! jq -cn --arg task "$id" --arg script "$script" --arg target "$target" \
      --arg instruction "$instruction" --arg at "$now" --argjson reasons "$reasons_json" \
      '{schema:"fm-merge-override.v1",task:$task,script:$script,target:$target,overridden:$reasons,captain_instruction:$instruction,at:$at}' \
      >> "$log"; then
    printf 'error: refusing to merge %s for task %s: the captain instruction could not be recorded at %s\n' \
      "$target" "$id" "$log" >&2
    return 1
  fi
  while IFS= read -r reason; do
    printf 'notice: merging %s for task %s under the recorded captain instruction despite: %s\n' \
      "$target" "$id" "$reason" >&2
  done <<EOF
$FM_MERGE_GUARD_REASONS
EOF
  return 0
}
