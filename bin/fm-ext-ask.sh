#!/usr/bin/env bash
# Ask the captain a choice in a Discord thread, with one button per option.
#
# Usage:
#   fm-ext-ask.sh --request-id discord:<guild>:<channel>:<thread>:<message>
#     --kind answer|followup|final --generation <n>
#     --task <task-id> [--title <title>] [--repo <project>|<owner>/<name>] --reason <reason>
#     (--text-file <path> | --text-file -) [--explanation-file <path>]
#     --option <label> [--recommended] [--confirm]
#     [--option <label> [--recommended] [--confirm]] ... (1-3 default, up to 5 with --no-standard-options)
#     [--no-standard-options] [--no-recommendation "<reason>"]
#     [--merge-offer-override "<reason>"]
#     --mode done|release [--thread-title <text>] [--thread-retitle <text>]
#     [--replaces <kind>.<generation> [--replaces-request-id <request-id>]]
#   fm-ext-ask.sh ... --free-text [--thread-title <text>] [--thread-retitle <text>]
#     (the same flags, with no --option, for a question answered in words)
#
# This is the one way to post a choice. It does the three steps a choice post
# needs, in order, so none can be skipped:
#   1. places or refreshes the captain hold for --task through
#      bin/fm-captain-hold.sh hold (--title and --repo only matter when the task
#      does not exist yet and must be created; --reason is the hold reason and
#      follows that command's rules, including no parentheses);
#   2. writes the decision file (key hold:<task-id>, the mode, the options);
#   3. posts through bin/fm-ext-emit.sh --decision-file with
#      --thread-state needs-you; --thread-title and --thread-retitle pass
#      straight through to that post, as do --replaces and
#      --replaces-request-id for a corrected question, and the emit header owns
#      what each does.
# The text rules for a pipe table and for the word "captain" are checked over
# the whole post, and an option offering to merge a numbered pull request is
# checked for green CI, all before any hold; the bin/fm-ext-emit.sh header owns
# the text rules and bin/fm-ext-merge-offer-lib.sh the green check. --repo names
# the repository for that check as well as the board item, which records only
# the <name> of an <owner>/<name>. --merge-offer-override "<reason>" skips the
# green check and logs the reason. Emit repeats the check when it posts.
# --free-text asks a question the captain answers in words instead of picking
# an option: no --option, --recommended, --confirm, or --no-recommendation may
# be given, the decision file records an empty options list, and the post
# carries the question, optional explanation, and a written-answer cue with no
# buttons. Record the answer using bin/fm-captain-hold.sh answer (or answers).
# The Thread title reconciler in docs/configuration.md owns marker lifetime.
# A choice always uses --option lines.
# The post text keeps the question, optional explanation, numbered option
# lines, and reply cue as separate sections for safe chunking and settlement.
# The numbered option lines follow button order, and a recommended option shows
# "⭐ " in both. --recommended marks the option just before it (at most one).
# The confirmation click comes only from the one-way-door rule that
# bin/fm-ext-lib.sh owns: an option whose label names a deletion, money,
# credentials, or other irreversible destruction gets it automatically, and no
# other option can have it. A merge, a deploy, a tag, a release, or another
# reversible production change takes one click: that click, like the same
# author's clear typed reply, is the captain's word for that one decision.
# --confirm after an option that is not a one-way door is refused before any
# hold, naming the label, and nothing is posted; after a one-way door it
# changes nothing.
# --mode is required and has no default: it chooses how a chosen option closes
# the call, as in bin/fm-captain-hold.sh answers. done closes a question;
# release lifts the hold so held work proceeds. A held build task that has not
# spawned yet has no worker metadata but still needs release, so the mode is
# never inferred.
#
# Never write the task id or the key into the text or a label: the key rides
# only in the button ids, and this script refuses such text before holding
# anything. bin/fm-ext-emit.sh header owns the decision file format, the
# buttons contract, and the choice guard that sends choice-shaped text here.
# A post of two or more options must mark one --recommended, because the
# captain's standing rule is a starred recommendation on every decision.
# --no-recommendation "<reason>" is the deliberate exception for a real tie:
# this script refuses a tie without it, and the reason (one line, at most 200
# characters) rides to the outbox payload as no_recommendation_reason through
# the emit header's flag of the same name. A single-option ask needs neither.
# A reason alongside --recommended is contradictory and refused before any hold.
# Every choice post also carries two standard options after the caller's own:
# "Save and defer" and "Abandon", so the captain can keep a call off the live
# surface or close it without working through it. They carry no recommendation
# and no confirmation, and a label the caller already gave is not duplicated.
# --no-standard-options omits both. A caller option the standing-answer matcher
# would claim (for example "Defer" or "Defer to next release") is refused before
# any hold, unless it is one of the two standard labels, which are deduplicated
# and may not be recommended or confirmed. Because Discord allows five buttons
# in one row, a caller's options plus the standard pair must fit
# FM_EXT_DECISION_MAX_OPTIONS; otherwise the ask is refused before any hold and
# names that flag. The answer path maps the two labels, and the plain-text
# equivalents "defer", "defer to <date>", and "abandon", to the deferral and
# close mechanics owned by bin/fm-captain-hold.sh's answers intake.
# Before mutating the hold, retries with the same request, kind, and generation
# defer to emit's existing outbox identity: a posting marker without a receipt
# is refused as mid-delivery, and a receipt or payload is a no-op success for
# the same question and refused for a different one. None of these retries
# changes the hold, even after the captain has answered. See
# tests/fm-ext-ask.test.sh.
#
# Discord text is untrusted: pass it with --text-file or stdin.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
# shellcheck source=bin/fm-ext-lib.sh
. "$SCRIPT_DIR/fm-ext-lib.sh"
# shellcheck source=bin/fm-ext-merge-offer-lib.sh
. "$SCRIPT_DIR/fm-ext-merge-offer-lib.sh"
# The standing-answer vocabulary owner. It is shared so a caller option the
# answer matcher would claim is refused here, before any hold, instead of
# posting a button that can never be recorded.
# shellcheck source=bin/fm-captain-answer-lib.sh
. "$SCRIPT_DIR/fm-captain-answer-lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: fm-ext-ask.sh --request-id discord:<guild>:<channel>:<thread>:<message>
         --kind answer|followup|final --generation <n>
         --task <task-id> [--title <title>] [--repo <project>|<owner>/<name>] --reason <reason>
         (--text-file <path> | --text-file -) [--explanation-file <path>]
         --option <label> [--recommended] [--confirm] [--option <label> ...]
         [--no-recommendation "<reason>"] [--merge-offer-override "<reason>"]
         --mode done|release [--thread-title <text>] [--thread-retitle <text>]
         [--replaces <kind>.<generation> [--replaces-request-id <request-id>]]
       fm-ext-ask.sh ... --free-text (the same flags, with no --option)
EOF
}

help() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

die() { printf 'fm-ext-ask: %s\n' "$1" >&2; exit "${2:-2}"; }

REQUEST_ID=
KIND=
GENERATION=
TASK=
TITLE=
REPO=
REASON=
TEXT_FILE=
EXPLANATION_FILE=
MODE=
THREAD_TITLE=
THREAD_RETITLE=
REPLACES=
REPLACES_SET=
REPLACES_REQUEST_ID=
OPTIONS_JSON='[]'
NO_RECOMMENDATION=
NO_RECOMMENDATION_SET=
MERGE_OVERRIDE=
MERGE_OVERRIDE_SET=
FREE_TEXT=0
STANDARD_OPTIONS=1
case "${1:-}" in
  --help|-h) help; exit 0 ;;
  '') usage; exit 2 ;;
esac
command -v jq >/dev/null 2>&1 || die "jq is required" 1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --request-id) shift; REQUEST_ID=${1:-} ;;
    --kind) shift; KIND=${1:-} ;;
    --generation) shift; GENERATION=${1:-} ;;
    --task) shift; TASK=${1:-} ;;
    --title) shift; TITLE=${1:-} ;;
    --repo) shift; REPO=${1:-} ;;
    --reason) shift; REASON=${1:-} ;;
    --text-file) shift; TEXT_FILE=${1:-} ;;
    --explanation-file) shift; EXPLANATION_FILE=${1:-} ;;
    --mode) shift; MODE=${1:-} ;;
    --thread-title) shift; THREAD_TITLE=${1:-} ;;
    --thread-retitle) shift; THREAD_RETITLE=${1:-} ;;
    --replaces) shift; REPLACES=${1:-}; REPLACES_SET=1 ;;
    --replaces-request-id) shift; REPLACES_REQUEST_ID=${1:-}; [ -n "$REPLACES_REQUEST_ID" ] || die "--replaces-request-id needs a request id" ;;
    --no-recommendation) shift; NO_RECOMMENDATION=${1:-}; NO_RECOMMENDATION_SET=1 ;;
    --merge-offer-override) shift; MERGE_OVERRIDE=${1:-}; MERGE_OVERRIDE_SET=1 ;;
    --free-text) FREE_TEXT=1 ;;
    --no-standard-options) STANDARD_OPTIONS=0 ;;
    --option)
      shift
      OPTIONS_JSON=$(jq -c --arg lbl "${1:-}" '. + [{"label": $lbl}]' <<<"$OPTIONS_JSON") \
        || die "could not record the option" 1
      ;;
    --recommended|--confirm)
      flag=${1#--}
      [ "$OPTIONS_JSON" != '[]' ] || die "$1 follows an --option"
      OPTIONS_JSON=$(jq -c --arg flag "$flag" '.[-1][$flag] = true' <<<"$OPTIONS_JSON") \
        || die "could not record $1" 1
      ;;
    --help|-h) help; exit 0 ;;
    *) die "unknown argument '$1'" ;;
  esac
  shift || true
done

[ -n "$REQUEST_ID" ] && [ -n "$KIND" ] && [ -n "$GENERATION" ] && [ -n "$TASK" ] \
  && [ -n "$REASON" ] && [ -n "$TEXT_FILE" ] || { usage; exit 2; }

fm_ext_request_id_valid "$REQUEST_ID" || die "unsafe request_id: $REQUEST_ID"
case "$KIND" in
  answer|followup|final) ;;
  *) die "kind must be answer, followup, or final" ;;
esac
fm_ext_generation_valid "$GENERATION" || die "generation must be a positive integer"
if [ -n "$REPLACES_SET" ]; then
  REPLACES_JSON=$(fm_ext_replaces_identity "$REPLACES" "${REPLACES_REQUEST_ID:-$REQUEST_ID}") \
    || die "--replaces needs <kind>.<generation> of a delivered post, such as followup.2"
else
  [ -z "$REPLACES_REQUEST_ID" ] || die "--replaces-request-id only applies with --replaces"
fi
case "$MODE" in
  done|release) ;;
  '') die "--mode is required: done = close a question, release = lift the hold so held work proceeds" ;;
  *) die "mode must be done or release" ;;
esac
case "$TASK" in
  ''|*[!A-Za-z0-9._-]*|[-.]*) die "task must be a task id (letters, digits, dot, underscore, dash)" ;;
esac
if [ "$FREE_TEXT" = 1 ]; then
  [ "$OPTIONS_JSON" = '[]' ] || die "--free-text asks a question in words; it takes no --option"
  [ -z "$NO_RECOMMENDATION_SET" ] || die "--free-text takes no --no-recommendation"
fi

if [ "$FREE_TEXT" = 0 ]; then
  jq -e --argjson max "$FM_EXT_DECISION_MAX_OPTIONS" --argjson label_max "$FM_EXT_DECISION_LABEL_MAX" '
    length >= 1 and length <= $max
    and all(.[]; (.label | length >= 1 and length <= $label_max
        and (explode | all(. >= 32 and . != 127)) and test("^\\S(.*\\S)?$"))
      and ((.recommended // false) | type == "boolean"))
    and ([.[] | select(.recommended // false)] | length <= 1)
    and ([.[].label | ascii_downcase] | length == (unique | length))
  ' <<<"$OPTIONS_JSON" >/dev/null 2>&1 \
    || die "give 1-$FM_EXT_DECISION_MAX_OPTIONS distinct --option labels of 1-$FM_EXT_DECISION_LABEL_MAX characters, at most one --recommended"
fi

# The captain's standing rule: a choice of two or more options carries one
# starred recommendation, and a real tie says why in the recorded reason.
if [ -n "$NO_RECOMMENDATION_SET" ]; then
  [ -n "$NO_RECOMMENDATION" ] || die "--no-recommendation needs a reason"
  case "$NO_RECOMMENDATION" in
    *$'\n'*|*$'\r'*) die "--no-recommendation reason must be one line" ;;
  esac
  [ "${#NO_RECOMMENDATION}" -le 200 ] || die "--no-recommendation reason must be at most 200 characters"
fi
OPTION_COUNT=$(jq 'length' <<<"$OPTIONS_JSON") || die "could not count the options" 1
if [ -n "$NO_RECOMMENDATION_SET" ] \
  && jq -e 'any(.[]; .recommended // false)' <<<"$OPTIONS_JSON" >/dev/null 2>&1; then
  die "--no-recommendation cannot accompany a --recommended option"
fi
if [ "$OPTION_COUNT" -ge 2 ] && [ -z "$NO_RECOMMENDATION_SET" ]; then
  jq -e 'any(.[]; .recommended // false)' <<<"$OPTIONS_JSON" >/dev/null 2>&1 \
    || die "a post of $OPTION_COUNT options must mark one --recommended, or pass --no-recommendation \"<reason>\" when no option is genuinely better"
fi

# A caller's own option must be recordable, and the two standard labels belong
# to the append below: refuse a label the standing-answer matcher would claim,
# and refuse --recommended or --confirm on a standard label, because that would
# put a star on a label the matcher no longer sees verbatim.
if [ "$FREE_TEXT" = 0 ]; then
  while IFS= read -r caller_label; do
    [ -n "$caller_label" ] || continue
    standard_key=$(fm_captain_standard_label "$caller_label")
    if [ -n "$standard_key" ]; then
      if jq -e --arg lbl "$caller_label" \
        'any(.[]; .label == $lbl and ((.recommended // false) or (.confirm // false)))' \
        <<<"$OPTIONS_JSON" >/dev/null 2>&1; then
        die "the standard option '$caller_label' is never recommended or confirmed; let the post add it, or use --no-standard-options and rename it"
      fi
      continue
    fi
    case "$(fm_captain_answer_action "$caller_label")" in
      '') ;;
      *) die "option '$caller_label' collides with a standing captain answer; rename it (only 'Save and defer' and 'Abandon' are reserved)" ;;
    esac
  done <<EOF
$(jq -r '.[].label' <<<"$OPTIONS_JSON")
EOF
fi
confirm_refusal=$(fm_ext_decision_confirm_refusal "$OPTIONS_JSON") || die "$confirm_refusal"

# The captain's two standing answers to every call, appended after the caller's
# own options so a stale or not-now decision can leave the live surface without
# working through it. The caller's recommendation rule above applies only to
# its own options; these are never recommended or confirmed.
if [ "$FREE_TEXT" = 0 ] && [ "$STANDARD_OPTIONS" = 1 ]; then
  for standard_label in "Save and defer" "Abandon"; do
    standard_key=$(fm_captain_standard_label "$standard_label")
    duplicate=0
    while IFS= read -r caller_label; do
      [ "$(fm_captain_standard_label "$caller_label")" = "$standard_key" ] && { duplicate=1; break; }
    done <<EOF
$(jq -r '.[].label' <<<"$OPTIONS_JSON")
EOF
    [ "$duplicate" = 0 ] || continue
    [ "$(jq 'length' <<<"$OPTIONS_JSON")" -lt "$FM_EXT_DECISION_MAX_OPTIONS" ] \
      || die "these options plus the standard Save and defer and Abandon buttons exceed $FM_EXT_DECISION_MAX_OPTIONS buttons; give fewer --option labels or pass --no-standard-options"
    OPTIONS_JSON=$(jq -c --arg lbl "$standard_label" '. + [{"label": $lbl}]' <<<"$OPTIONS_JSON") \
      || die "could not record the standard option" 1
  done
fi

KEY="hold:$TASK"
if [ "$TEXT_FILE" = '-' ]; then
  TEXT=$(cat)
else
  [ -f "$TEXT_FILE" ] && [ ! -L "$TEXT_FILE" ] || die "text file not found: $TEXT_FILE"
  TEXT=$(cat -- "$TEXT_FILE")
fi
[ -n "$TEXT" ] || die "text is empty"
EXPLANATION=
if [ -n "$EXPLANATION_FILE" ]; then
  [ -f "$EXPLANATION_FILE" ] && [ ! -L "$EXPLANATION_FILE" ] \
    || die "explanation file not found: $EXPLANATION_FILE"
  EXPLANATION=$(cat -- "$EXPLANATION_FILE")
fi

# Numbered lines in button order, with the same label the button shows.
BODY=$TEXT
[ -z "$EXPLANATION" ] || BODY=$(printf '%s\n\n%s' "$TEXT" "$EXPLANATION")
if [ "$FREE_TEXT" = 1 ]; then
  LINES=
  CUE='Reply here with your answer.'
  FULL_TEXT=$(printf '%s\n%s' "$BODY" "$CUE")
  if fm_ext_text_choice_shaped "$FULL_TEXT"; then
    die "--free-text cannot offer a choice; give its options with --option"
  fi
else
  LINES=$(jq -r '. as $o | range(0; length) as $i
    | $o[$i] | "\($i + 1). " + (if (.recommended // false) and ((.label | startswith("⭐")) | not) then "⭐ " + .label else .label end)' \
    <<<"$OPTIONS_JSON") || die "could not number the options" 1
  CUE='Tap a button, or reply with the number.'
  FULL_TEXT=$(printf '%s\n\n%s\n%s' "$BODY" "$LINES" "$CUE")
fi

if { printf '%s\n' "$FULL_TEXT"; jq -r '.[].label' <<<"$OPTIONS_JSON"; } \
  | grep -qiF -e "$TASK" -e "$KEY"; then
  die "the text and labels must not name the task id"
fi

if [ "$OPTION_COUNT" -gt 0 ] && ! fm_ext_decision_button_key_fits "$KEY"; then
  die "decision key is too long for a Discord button"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-ext-ask.XXXXXX") || die "could not make a scratch directory" 1
trap 'rm -rf "$WORK"' EXIT
jq -n --arg key "$KEY" --arg mode "$MODE" --arg question "$TEXT" \
  --arg explanation "$EXPLANATION" --arg option_text "$LINES" --arg cue "$CUE" \
  --argjson options "$OPTIONS_JSON" \
  '{key: $key, mode: $mode, options: $options,
    sections: {question: $question, explanation: $explanation,
      options: $option_text, cue: $cue}}' > "$WORK/decision.json" \
  || die "could not write the decision file" 1

emit=("$SCRIPT_DIR/fm-ext-emit.sh" --request-id "$REQUEST_ID" --kind "$KIND"
  --generation "$GENERATION" --text-file - --decision-file "$WORK/decision.json"
  --thread-state needs-you)
[ -z "$THREAD_TITLE" ] || emit+=(--thread-title "$THREAD_TITLE")
[ -z "$THREAD_RETITLE" ] || emit+=(--thread-retitle "$THREAD_RETITLE")
[ -z "$REPLACES_SET" ] || emit+=(--replaces "$REPLACES")
[ -z "$REPLACES_REQUEST_ID" ] || emit+=(--replaces-request-id "$REPLACES_REQUEST_ID")
[ -z "$NO_RECOMMENDATION_SET" ] || emit+=(--no-recommendation "$NO_RECOMMENDATION")
[ -z "$REPO" ] || emit+=(--repo "$REPO")
[ -z "$MERGE_OVERRIDE_SET" ] || emit+=(--merge-offer-override "$MERGE_OVERRIDE")

SLUG=$(fm_ext_request_slug "$REQUEST_ID") || die "could not derive request slug" 1
OUTBOX=$(fm_ext_outbox_dir)
for identity in fm_ext_outbox_basename fm_ext_outbox_receipt_basename fm_ext_outbox_posting_basename \
  fm_ext_outbox_failed_basename; do
  artifact=$("$identity" "$SLUG" "$KIND" "$GENERATION") || die "invalid outbox identity" 1
  if fm_ext_private_artifact_file_valid "$OUTBOX" "$artifact" 600; then
    printf '%s\n' "$FULL_TEXT" | "${emit[@]}"
    exit "$?"
  fi
done

# The refusals emit would make after the hold is placed, made here so a
# refused ask leaves no hold behind. Emit prints any green-check warning.
text_refusal=$(fm_ext_text_refusal "$KIND" "$FULL_TEXT") || die "$text_refusal"
if [ -n "$REPLACES_SET" ]; then
  replaces_refusal=$(fm_ext_replaces_refusal "$OUTBOX" "$REPLACES_JSON") || die "$replaces_refusal"
fi
fm_ext_merge_offer_check "$OPTIONS_JSON" "$REPO" "$TASK" "$SLUG" \
  "$MERGE_OVERRIDE_SET" "$MERGE_OVERRIDE" || die "$FM_EXT_MERGE_OFFER_REFUSAL"

hold=("$SCRIPT_DIR/fm-captain-hold.sh" hold "$TASK" --reason "$REASON")
[ -z "$TITLE" ] || hold+=(--title "$TITLE")
[ -z "$REPO" ] || hold+=(--repo "${REPO##*/}")
"${hold[@]}" >&2 || die "could not hold task $TASK for the captain" 1

printf '%s\n' "$FULL_TEXT" | "${emit[@]}"
