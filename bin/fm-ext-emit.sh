#!/usr/bin/env bash
# Emit one Communication Officer outbox payload (ack/answer/followup/final).
#
# Usage:
#   fm-ext-emit.sh --request-id discord:<guild>:<channel>:<thread>:<message>
#     --kind ack|answer|followup|final --generation <n>
#     (--text-file <path> | --text-file -) [--decision-file <path>]
#     [--no-buttons "<reason>"] [--no-recommendation "<reason>"]
#     [--repo <project>|<owner>/<name>] [--merge-offer-override "<reason>"]
#     [--media <path>]...
#     [--thread-title <text>] [--thread-retitle <text>]
#     [--thread-state needs-you|done|none]
#     [--replaces <kind>.<generation> [--replaces-request-id <request-id>]]
#
# --replaces marks this answer, followup, or final as the correction of an
# earlier delivered post, such as "followup.2" of the same request, or of the
# request --replaces-request-id names. Once this post is delivered, the gateway
# poster strikes the earlier one through and removes its buttons;
# docs/configuration.md "Replaced posts" owns that edit and its failure report.
# It is refused when the earlier post has no delivery receipt or its records
# expired.
#
# --media attaches one screened image or short video to an answer, followup,
# or final; repeat it for up to 4 images and 1 video. bin/fm-ext-media.sh
# stage copies each file privately under a generic name, and its header owns
# the accepted sources, types, size and length limits, downscaling, and the
# screening attestation every file needs; any refusal there refuses the whole
# emit before anything is published. The text must not name a media file's
# path or filename. docs/configuration.md "Outbound media" owns delivery,
# the failure note, and retention.
#
# To ask the captain a choice, use bin/fm-ext-ask.sh: it holds the call, writes
# the decision file, numbers the options in the text, and posts through this
# script, so text and buttons always match.
#
# REQUIRED THREAD FLAGS. A reply that may create its request's topic thread
# must pass --thread-title, and every answer or final must pass an explicit
# --thread-state needs-you|done|none; each is refused otherwise. A reply may
# create the thread when its context is a top-level request (thread id equal
# to channel id) in the dedicated channel - an ordinary message, or a slash
# command whose context recorded a topic - and the request has no recorded
# topic thread yet: the gateway poster's ensure_topic_thread conditions. An
# ack or followup may omit --thread-state.
#
# --thread-title names the request's topic thread ("<Project> · <topic>", one
# line, at most 60 characters, screened like reply text) on the reply that
# creates it; once the thread exists, plain later --thread-title values are
# recorded without replacing its name. Over-long, multi-line, or unsafe titles are
# refused here instead of silently cut. --thread-retitle asks for a new base
# name on any reply into an existing Firstmate-created topic thread: it passes
# the same screen and bounds. A rejected retitle is dropped with a warning
# while the reply still posts. Both title flags may be given; the explicit
# retitle asks for the existing thread's new base, while --thread-title only
# names a thread at creation.
# --thread-state asks for a marker on the existing topic thread.
# "Thread title reconciler" in docs/configuration.md owns how a state and a
# retitle become the thread's title, and the ext-respond skill owns when
# Firstmate passes them.
#
# Writes state/ext-outbox/<slug>.<kind>.<generation>.json once. Re-emitting the
# same identity with the same content is a no-op success, before and after
# delivery. The same identity with different content - text, options, media,
# title, state, replaced post, or recorded reason - is refused, naming the next
# free generation, because that new message would otherwise never post.
# fm_ext_outbox_content_digest in bin/fm-ext-lib.sh owns the comparison. A
# generation delivered before digests were kept cannot be compared: it stays a
# no-op, with a warning that nothing was posted. A posting marker without a
# receipt is refused (mid-delivery), matching public-follow-up delivery-posting
# behavior.
# Destination fields come from the durable per-request context, so a delayed
# follow-up still works after the inbox file is gone. The payload also carries
# the request's origin (slash, message, button, or open for a thread
# bin/fm-ext-open.sh opened; slash when the context predates it), which tells
# the gateway poster whether it can react to the original message.
#
# --decision-file attaches a decision to an answer, followup, or final.
# The file is JSON:
#   {"key": "hold:<task-id>" | "key:<task-id>:<slug>",
#    "mode": "done" | "release",
#    "options": [{"label": "<text>", "confirm": true|false, "recommended": true|false}, ...],
#    "sections": {"question": "<text>", "explanation": "<text>",
#                 "options": "<numbered list>", "cue": "<reply cue>"}}
# Supply 1-5 options for a choice, ordered as the post text numbers them.
# Input and displayed labels must be distinct, 1-80 characters, and free of
# control characters. Option ids are 1-based in that order.
# "mode" (captain calls only, default done)
# chooses how a chosen option closes the call, as in fm-captain-hold.sh
# answers. "confirm" and "recommended" are optional booleans, default false.
# "sections" is optional; when present, its question, explanation, option list,
# and cue must reproduce the post text exactly. Without it, the whole post is
# protected question text. fm-ext-ask.sh writes these boundaries explicitly.
# An empty "options" list records a free-text question instead of a choice: the
# post carries no buttons and refuses choice-shaped text. Record the answer in
# the decision's own ledger (bin/fm-captain-hold.sh for a captain call,
# bin/fm-send.sh --resolve-key for a worker's key).
# A decision post reserves room for its later outcome header and keeps the
# option list on the final button-carrying chunk.
# At most one option may set "recommended": true; emit adds "⭐ " unless the
# label already starts with ⭐, and stores the displayed label in the payload.
# The key must name a decision that is open right now (a held captain
# call, or a worker's open keyed status decision). For a decision with options,
# the key must fit Discord's 100-byte custom_id as fmd:<key>:d, the Discuss
# button ID. An option needs a confirmation click exactly when its label is a
# one-way door under the rule bin/fm-ext-lib.sh owns (the deletion, money,
# credential, and irreversible-destruction labels); a merge, a deploy, a tag, a
# release, or another reversible production label takes one click. A declared
# "confirm": true on any other label is refused before anything is posted
# (fm_ext_decision_confirm_refusal). The post text and labels
# are refused when they name the key or its task id, because only the button
# custom_ids may carry the key. The payload's decision field also carries
# the mode, numbered options, post text cut to its first 1000 characters,
# structured post sections, and current lifecycle
# (fm_ext_decision_key_occurrence in bin/fm-ext-lib.sh), so a post can only ever
# answer that lifecycle.
#
# --no-recommendation "<reason>" records why a decision post of two or more
# options stars none of them: the reason (one line, at most 200 characters) is
# stored in the outbox payload as no_recommendation_reason, and it needs
# --decision-file. bin/fm-ext-ask.sh requires either a recommended option or
# that reason for a post of two or more options.
# Emit only records the reason; it does not require one for an unstarred file.
# It refuses a reason alongside an option marked recommended.
#
# NEEDS-YOU REPLIES. An answer, followup, or final that passes --thread-state
# needs-you is refused unless it also carries --decision-file or
# --no-buttons "<reason>". A needs-you thread asks the captain to act, so the
# reply that marks it must record what it asks as a decision - the buttons for
# a choice, or a free-text question with no options - or say why it asks
# nothing, and an ack is exempt. Use bin/fm-ext-ask.sh to ask a choice and its
# --free-text form to ask a question in words; --no-buttons is for a thread
# that needs the captain without asking anything back, such as a status
# reminder. bin/fm-ext-open.sh passes both flags through for the first message
# of a thread it opens.
#
# TEXT RULES (fm_ext_text_refusal in bin/fm-ext-lib.sh). Every kind is refused
# when its text has a Markdown pipe table outside a ``` code fence - a row with
# pipes followed by a |---| separator row - because Discord does not render
# one; the same table inside a closed fence posts. Every answer, followup, and
# final must contain the whole word "captain" in any case, media captions
# included. Exempt from the captain rule is the ack kind, the receipt note
# posted before the reply. Records that are not authored replies never pass
# through this script, so the rule never sees them: the waiting-pin snapshot,
# the button outcome lines that replace a decision post's buttons, the chunks
# the poster splits a long reply into (only the whole reply needs the word),
# and the poster's media failure note.
#
# GREEN-ONLY MERGE BUTTONS. A decision file whose option label offers to merge a
# numbered pull request, such as "Merge PR 107", is refused unless that pull
# request is green. bin/fm-ext-merge-offer-lib.sh owns which labels count, how
# --repo and the recorded project pick the repository, what green means, the
# warning for a cancelled check that is not required, and where
# --merge-offer-override "<reason>" is logged.
#
# CHOICE GUARD. An answer, followup, or final whose text has the shape of a choice is refused unless --decision-file is given, so a choice cannot go out as plain text by mistake.
# Detection is case-insensitive, cues match within one line, and it uses these rules:
#   option line - a line, after optional indent and a "-", "*", or bullet marker, that starts with a 1-2 digit number ended by ".", ")", or ":" and optionally prefixed by "(" ("1." / "2)" / "(3)"), or a code of one letter plus 1-2 digits with an optional ".", ")", or ":" ("A1." / "B2:" / "B2 text"); the token must be followed by whitespace and non-whitespace text, or immediately by the end of the line.
#   choice cue - "reply/respond/answer/type/send/pick/choose/select/tap/click", 1-40 intervening characters, then "number/code/letter/option/choice" (singular or plural), without crossing ".", "!", or "?", or "which one", "which option(s)", "pick one", or "choose one"; cue words match whole words.
#     Letters, digits, and underscore are word characters; intervening spans start and end with non-word characters, and fixed phrases use single spaces.
#   digit cue - a reply, pick, choose, select, or say verb followed within 1-40 characters by at least two 1-2 digit numbers joined by commas, "/", or "or" (for example "1, 2 or 3", "2 or 3", "1/2", or "1 or 2").
#   choice heading - a standalone "Option" or "Options" heading, "Your call" heading, or "Choose" heading, optionally wrapped in Markdown bold ("**" or "__") and optionally followed by a colon inside or outside the closing bold marker; two or more option lines must follow it.
# Digit cues use the same word boundaries and intervening-span punctuation restrictions as choice cues.
# Two or more option lines plus a choice cue are refused, as is a digit cue by itself.
# A standalone reply cue also suffices: "reply", 1-30 intervening characters, "with/using", 1-20 intervening characters, then "number/code/letter/option/choice" (singular or plural), with the same word boundaries and punctuation restrictions.
# Numbered lists without a choice cue post normally, except when a choice heading is followed by two or more option lines.
# --no-buttons "<reason>" posts a deliberate plain list anyway: the reason (one line, at most 200 characters) is recorded in the outbox payload as no_buttons_reason.
# It cannot be combined with --decision-file.
# The guard never checks an ack.
# Discord text is untrusted: pass it with --text-file or stdin.
#
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
# shellcheck source=bin/fm-ext-lib.sh
. "$SCRIPT_DIR/fm-ext-lib.sh"
# shellcheck source=bin/fm-ext-merge-offer-lib.sh
. "$SCRIPT_DIR/fm-ext-merge-offer-lib.sh"

usage() {
  cat >&2 <<'EOF'
usage: fm-ext-emit.sh --request-id discord:<guild>:<channel>:<thread>:<message>
         --kind ack|answer|followup|final --generation <n>
         (--text-file <path> | --text-file -) [--decision-file <path>]
         [--no-buttons "<reason>"] [--no-recommendation "<reason>"]
         [--repo <project>|<owner>/<name>] [--merge-offer-override "<reason>"]
         [--media <path>]...
         [--thread-title <text>] [--thread-retitle <text>]
         [--thread-state needs-you|done|none]
         [--replaces <kind>.<generation> [--replaces-request-id <request-id>]]
EOF
}

help() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

die() { printf 'fm-ext-emit: %s\n' "$1" >&2; exit "${2:-2}"; }

REQUEST_ID=
KIND=
GENERATION=
TEXT_FILE=
DECISION_FILE=
NO_BUTTONS=
NO_BUTTONS_SET=
NO_RECOMMENDATION=
NO_RECOMMENDATION_SET=
REPO=
MERGE_OVERRIDE=
MERGE_OVERRIDE_SET=
THREAD_TITLE=
THREAD_RETITLE=
THREAD_STATE=
REPLACES=
REPLACES_SET=
REPLACES_REQUEST_ID=
REPLACES_JSON=null
MEDIA_PATHS=()

case "${1:-}" in
  --help|-h) help; exit 0 ;;
  '') usage; exit 2 ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --request-id) shift; REQUEST_ID=${1:-} ;;
    --kind) shift; KIND=${1:-} ;;
    --generation) shift; GENERATION=${1:-} ;;
    --text-file) shift; TEXT_FILE=${1:-} ;;
    --decision-file) shift; DECISION_FILE=${1:-} ;;
    --no-buttons) shift; NO_BUTTONS=${1:-}; NO_BUTTONS_SET=1 ;;
    --no-recommendation) shift; NO_RECOMMENDATION=${1:-}; NO_RECOMMENDATION_SET=1 ;;
    --repo) shift; REPO=${1:-} ;;
    --merge-offer-override) shift; MERGE_OVERRIDE=${1:-}; MERGE_OVERRIDE_SET=1 ;;
    --thread-title) shift; THREAD_TITLE=${1:-} ;;
    --thread-retitle) shift; THREAD_RETITLE=${1:-} ;;
    --thread-state) shift; THREAD_STATE=${1:-} ;;
    --replaces) shift; REPLACES=${1:-}; REPLACES_SET=1 ;;
    --replaces-request-id) shift; REPLACES_REQUEST_ID=${1:-}; [ -n "$REPLACES_REQUEST_ID" ] || die "--replaces-request-id needs a request id" ;;
    --media) shift; [ -n "${1:-}" ] || die "--media needs a file path"; MEDIA_PATHS+=("$1") ;;
    --help|-h) help; exit 0 ;;
    *) die "unknown argument '$1'" ;;
  esac
  shift || true
done

[ -n "$REQUEST_ID" ] || { usage; exit 2; }
[ -n "$KIND" ] || { usage; exit 2; }
[ -n "$GENERATION" ] || { usage; exit 2; }
[ -n "$TEXT_FILE" ] || { usage; exit 2; }

fm_ext_request_id_valid "$REQUEST_ID" || die "unsafe request_id: $REQUEST_ID"
fm_ext_reply_kind_valid "$KIND" || die "reply kind must be ack, answer, followup, or final"
fm_ext_generation_valid "$GENERATION" || die "generation must be a positive integer"
if [ -n "$THREAD_TITLE" ]; then
  THREAD_TITLE=$(printf '%s' "$THREAD_TITLE" | bash "$SCRIPT_DIR/fm-ext-topic.sh" --check-title --title-file -) \
    || die "thread title failed the shared bounds or safety check"
fi
if [ -n "$THREAD_RETITLE" ]; then
  if RETITLE_RESULT=$(printf '%s' "$THREAD_RETITLE" | bash "$SCRIPT_DIR/fm-ext-topic.sh" --check-title --title-file - 2>&1); then
    THREAD_RETITLE=$RETITLE_RESULT
  else
    printf 'fm-ext-emit: warning: thread retitle ignored: %s\n' "$RETITLE_RESULT" >&2
    THREAD_RETITLE=
  fi
fi
case "${THREAD_STATE:-}" in
  ''|needs-you|done|none) ;;
  *) die "thread state must be needs-you, done, or none" ;;
esac
if [ -n "$DECISION_FILE" ]; then
  case "$KIND" in
    answer|followup|final) ;;
    *) die "a decision can only post with an answer, followup, or final" ;;
  esac
fi
if [ "${#MEDIA_PATHS[@]}" -gt 0 ]; then
  case "$KIND" in
    answer|followup|final) ;;
    *) die "media attaches only to an answer, followup, or final" ;;
  esac
fi
if [ -n "$NO_BUTTONS_SET" ]; then
  [ -n "$NO_BUTTONS" ] || die "--no-buttons needs a reason"
  [ -z "$DECISION_FILE" ] || die "--no-buttons cannot be combined with --decision-file"
  case "$NO_BUTTONS" in
    *$'\n'*|*$'\r'*) die "--no-buttons reason must be one line" ;;
  esac
  [ "${#NO_BUTTONS}" -le 200 ] || die "--no-buttons reason must be at most 200 characters"
fi
if [ -n "$NO_RECOMMENDATION_SET" ]; then
  [ -n "$NO_RECOMMENDATION" ] || die "--no-recommendation needs a reason"
  [ -n "$DECISION_FILE" ] || die "--no-recommendation only applies to a decision post"
  case "$NO_RECOMMENDATION" in
    *$'\n'*|*$'\r'*) die "--no-recommendation reason must be one line" ;;
  esac
  [ "${#NO_RECOMMENDATION}" -le 200 ] || die "--no-recommendation reason must be at most 200 characters"
fi
[ -z "$MERGE_OVERRIDE_SET" ] || [ -n "$DECISION_FILE" ] || die "--merge-offer-override only applies to a decision post"
fm_ext_active "$FM_HOME" || die "local ext-bridge is not active" 1
command -v jq >/dev/null 2>&1 || die "jq is required" 1
if [ -n "$REPLACES_SET" ]; then
  case "$KIND" in
    answer|followup|final) ;;
    *) die "only an answer, followup, or final can replace an earlier post" ;;
  esac
  REPLACES_JSON=$(fm_ext_replaces_identity "$REPLACES" "${REPLACES_REQUEST_ID:-$REQUEST_ID}") \
    || die "--replaces needs <kind>.<generation> of a delivered post, such as followup.2"
else
  [ -z "$REPLACES_REQUEST_ID" ] || die "--replaces-request-id only applies with --replaces"
fi

SLUG=$(fm_ext_request_slug "$REQUEST_ID") || die "could not derive request slug" 1
OUTBOX=$(fm_ext_outbox_dir)
CONTEXT_DIR=$(fm_ext_context_dir)
PAYLOAD=$(fm_ext_outbox_basename "$SLUG" "$KIND" "$GENERATION") || die "invalid outbox identity" 1
RECEIPT=$(fm_ext_outbox_receipt_basename "$SLUG" "$KIND" "$GENERATION") || die "invalid receipt identity" 1
POSTING=$(fm_ext_outbox_posting_basename "$SLUG" "$KIND" "$GENERATION") || die "invalid posting identity" 1

if [ "$TEXT_FILE" = '-' ]; then
  TEXT=$(cat)
else
  [ -f "$TEXT_FILE" ] && [ ! -L "$TEXT_FILE" ] || die "text file not found: $TEXT_FILE"
  TEXT=$(cat -- "$TEXT_FILE")
fi
[ -n "$TEXT" ] || die "text is empty"

# Digest of what this run asks to post, in the shape of the payload it would
# publish, so it compares with a generation already queued or delivered.
requested_digest() {
  local decision=null media=null path sha
  if [ -n "$DECISION_FILE" ]; then
    decision=$(jq -c '{key, mode: (.mode // "done"),
      options: [.options[] | (.recommended // false) as $star
        | {label: (if $star and (.label | startswith("⭐") | not) then "⭐ " + .label else .label end),
           recommended: $star}]}' "$DECISION_FILE" 2>/dev/null) || return 1
  fi
  if [ "${#MEDIA_PATHS[@]}" -gt 0 ]; then
    media='{"files":[]}'
    for path in "${MEDIA_PATHS[@]}"; do
      sha=$(fm_ext_sha256 < "$path" 2>/dev/null) || return 1
      media=$(jq -c --arg sha "$sha" '.files += [{screened_sha256: $sha}]' <<<"$media") || return 1
    done
  fi
  jq -cn --arg text "$TEXT" --arg thread_title "$THREAD_TITLE" --arg thread_retitle "$THREAD_RETITLE" \
    --arg thread_state "$THREAD_STATE" --arg no_buttons "$NO_BUTTONS" \
    --arg no_recommendation "$NO_RECOMMENDATION" --argjson decision "$decision" --argjson media "$media" \
    --argjson replaces "$REPLACES_JSON" '
    def given: if . == "" then null else . end;
    {text: $text, thread_title: ($thread_title | given), thread_retitle: ($thread_retitle | given),
     thread_state: ($thread_state | given), no_buttons_reason: ($no_buttons | given),
     no_recommendation_reason: ($no_recommendation | given), decision: $decision, media: $media,
     replaces: $replaces}' \
    | fm_ext_outbox_content_digest
}

# Refuse when this used generation carries anything but what this run asks to
# post; return when it carries the same content.
refuse_different_content() {
  local stored requested next
  next=$(fm_ext_outbox_next_generation "$OUTBOX" "$SLUG" "$KIND" "$GENERATION")
  if ! stored=$(fm_ext_outbox_stored_digest "$OUTBOX" "$SLUG" "$KIND" "$GENERATION"); then
    printf 'fm-ext-emit: warning: %s generation %s of %s was already used and its content is no longer kept to compare; nothing was posted, so pass --generation %s if this is a new message\n' \
      "$KIND" "$GENERATION" "$REQUEST_ID" "$next" >&2
    return 0
  fi
  if requested=$(requested_digest) && [ "$requested" = "$stored" ]; then
    return 0
  fi
  die "$KIND generation $GENERATION of $REQUEST_ID already carries a different message, so this one would never post; re-run with --kind $KIND --generation $next"
}

if fm_ext_private_artifact_file_valid "$OUTBOX" "$RECEIPT" 600; then
  refuse_different_content
  printf '%s\n' "$SLUG"
  exit 0
fi
if fm_ext_private_artifact_file_valid "$OUTBOX" "$POSTING" 600 \
  && ! fm_ext_private_artifact_file_valid "$OUTBOX" "$RECEIPT" 600; then
  ! fm_ext_private_artifact_file_valid "$OUTBOX" "$PAYLOAD" 600 || refuse_different_content
  die "mid-delivery: $KIND generation $GENERATION is posting and has no receipt; refusing a second emit" 1
fi
if fm_ext_private_artifact_file_valid "$OUTBOX" "$PAYLOAD" 600; then
  refuse_different_content
  printf '%s\n' "$SLUG"
  exit 0
fi
FAILED=$(fm_ext_outbox_failed_basename "$SLUG" "$KIND" "$GENERATION") || die "invalid failure identity" 1
if fm_ext_private_artifact_file_valid "$OUTBOX" "$FAILED" 600; then
  refuse_different_content
fi

# Choice guard (see the header): a choice-shaped post needs buttons.
if [ -z "$DECISION_FILE" ] && [ -z "$NO_BUTTONS_SET" ]; then
  case "$KIND" in
    answer|followup|final)
      if fm_ext_text_choice_shaped "$TEXT"; then
        die "the text looks like a choice (numbered or coded options with a cue or choice heading, or a direct digit-selection or reply-with-number cue); post it with bin/fm-ext-ask.sh so the options become buttons, or pass --no-buttons \"<reason>\" to post a deliberate plain list"
      fi
      ;;
  esac
fi

# Required thread flags (see the header). Checked after the idempotency exits,
# so re-emitting an already-published identity stays a no-op success, and
# after the choice guard, whose refusal names the better route.
case "$KIND:$THREAD_STATE" in
  answer:|final:) die "an $KIND must pass --thread-state needs-you|done|none" ;;
esac

# Needs-you replies (see the header): asking the captain for action means
# carrying the buttons for it, or saying why it carries none. Checked in the
# same place as the required thread flags, before anything is published.
case "$KIND:$THREAD_STATE" in
  answer:needs-you|followup:needs-you|final:needs-you)
    if [ -z "$DECISION_FILE" ] && [ -z "$NO_BUTTONS_SET" ]; then
      die "a needs-you $KIND must record what it asks as a decision: post a choice with bin/fm-ext-ask.sh (or --decision-file), post a free-text question with bin/fm-ext-ask.sh --free-text or a decision file with no options, or pass --no-buttons \"<reason>\" for an informational post that asks nothing"
    fi
    ;;
esac

text_refusal=$(fm_ext_text_refusal "$KIND" "$TEXT") || die "$text_refusal"
if [ -n "$REPLACES_SET" ]; then
  replaces_refusal=$(fm_ext_replaces_refusal "$OUTBOX" "$REPLACES_JSON") || die "$replaces_refusal"
fi

# Public safety: Discord only ever sees generic media names, so the text must
# not name a media file's path or filename either.
for media_path in ${MEDIA_PATHS[@]+"${MEDIA_PATHS[@]}"}; do
  if printf '%s\n' "$TEXT" | grep -qiF -e "$media_path" -e "${media_path##*/}"; then
    die "the text names a media file's path or filename; Discord only ever sees generic media names"
  fi
done

CTX=
if fm_ext_private_artifact_file_valid "$CONTEXT_DIR" "$SLUG.json" 600; then
  CTX="$CONTEXT_DIR/$SLUG.json"
elif fm_ext_private_artifact_file_valid "$(fm_ext_inbox_dir)" "$SLUG.json" 600; then
  CTX="$(fm_ext_inbox_dir)/$SLUG.json"
else
  die "no durable destination context for request $REQUEST_ID; cannot emit after the inbox is gone without context" 1
fi

GUILD=$(jq -r '.guild_id // empty' "$CTX")
CHANNEL=$(jq -r '.channel_id // empty' "$CTX")
THREAD=$(jq -r '.thread_id // empty' "$CTX")
MESSAGE=$(jq -r '.message_id // empty' "$CTX")
PLATFORM=$(jq -r '.platform // "discord"' "$CTX")
SOURCE=$(jq -r '.source // "hermes-gateway"' "$CTX")
ORIGIN=$(jq -r '.origin // "slash"' "$CTX")
[ "$PLATFORM" = discord ] || die "context platform must be discord"
[ "$SOURCE" = hermes-gateway ] || die "context source must be hermes-gateway"
case "$ORIGIN" in
  slash|message|button|open) ;;
  *) die "context origin must be slash, message, button, or open" ;;
esac
[ -n "$GUILD" ] && [ -n "$CHANNEL" ] && [ -n "$THREAD" ] && [ -n "$MESSAGE" ] \
  || die "destination context is incomplete"
if [ -z "$THREAD_TITLE" ] && [ "$THREAD" = "$CHANNEL" ] \
  && { [ "$ORIGIN" = message ] || { [ "$ORIGIN" = slash ] && jq -e '.topic | type == "string" and . != ""' "$CTX" >/dev/null 2>&1; }; } \
  && ! jq -e --arg rid "$REQUEST_ID" \
    '.request_id == $rid and (.topic_thread_id | type == "string" and test("^[0-9]+$"))' \
    "$OUTBOX/$SLUG.thread.json" >/dev/null 2>&1 \
  && [ "$CHANNEL" = "$(fm_ext_dedicated_channel)" ]; then
  die "this reply creates the request's topic thread; pass --thread-title \"<Project> · <topic>\""
fi

NOW=${FM_EXT_NOW_OVERRIDE:-$(date +%s)}
case "$NOW" in
  ''|*[!0-9]*) die "could not read the current time" 1 ;;
esac

# A decision is validated in full before anything is published, so a refused
# decision posts nothing at all.
DECISION_JSON=null
DECISION_SECTIONS=null
if [ -n "$DECISION_FILE" ]; then
  [ -f "$DECISION_FILE" ] && [ ! -L "$DECISION_FILE" ] || die "decision file not found: $DECISION_FILE"
  jq -e \
    --argjson max_options "$FM_EXT_DECISION_MAX_OPTIONS" \
    --argjson label_max "$FM_EXT_DECISION_LABEL_MAX" '
    type == "object"
    and (.key | type == "string")
    and ((.mode // "done") | . == "done" or . == "release")
    and (.options | type == "array" and length <= $max_options)
    and all(.options[]; type == "object"
      and (.label | type == "string" and length >= 1 and length <= $label_max
        and (explode | all(. >= 32 and . != 127))
        and test("^\\S(.*\\S)?$"))
      and ((.confirm // false) | type == "boolean")
      and ((.recommended // false) | type == "boolean")
      and ((.label | length) + (if (.recommended // false) and ((.label | startswith("⭐")) | not) then 2 else 0 end) <= $label_max))
    and ([.options[] | select(.recommended // false)] | length <= 1)
    and ([.options[].label | ascii_downcase] | length == (unique | length))
    and ([.options[] | (if (.recommended // false) and ((.label | startswith("⭐")) | not) then ("⭐ " + .label) else .label end) | ascii_downcase] | length == (unique | length))
    and (if has("sections") then
      (.sections | type == "object"
        and (.question | type == "string")
        and (.explanation | type == "string")
        and (.options | type == "string")
        and (.cue | type == "string"))
      else true end)
  ' "$DECISION_FILE" >/dev/null 2>&1 \
    || die "decision file must hold {key, mode, options:[{label, confirm, recommended}], sections?} with 0-$FM_EXT_DECISION_MAX_OPTIONS distinct labels of 1-$FM_EXT_DECISION_LABEL_MAX characters and at most one recommended option"
  if [ -n "$NO_RECOMMENDATION_SET" ] \
    && jq -e '[.options[] | select(.recommended // false)] | length > 0' "$DECISION_FILE" >/dev/null 2>&1; then
    die "--no-recommendation cannot accompany a decision that marks a recommended option"
  fi
  confirm_refusal=$(fm_ext_decision_confirm_refusal "$(jq -c '.options' "$DECISION_FILE")") \
    || die "$confirm_refusal"
  DECISION_KEY=$(jq -r '.key' "$DECISION_FILE")
  DECISION_MODE=$(jq -r '.mode // "done"' "$DECISION_FILE")
  DECISION_LABELS=$(jq -c '.options' "$DECISION_FILE")
  DECISION_OPTIONS=$(jq '.options | length' "$DECISION_FILE")
  if [ "$DECISION_OPTIONS" -eq 0 ] && fm_ext_text_choice_shaped "$TEXT"; then
    die "a decision with no options records a free-text question, so its text cannot offer a choice; give the options in the decision file or post them with bin/fm-ext-ask.sh"
  fi
  DECISION_TASK=$(fm_ext_decision_key_task "$DECISION_KEY") \
    || die "decision key must be hold:<task-id> or key:<task-id>:<slug>"
  case "$DECISION_KEY:$DECISION_MODE" in
    key:*:release) die "mode release only applies to a captain call (hold:<task-id>)" ;;
  esac
  if [ "$DECISION_OPTIONS" -gt 0 ] && ! fm_ext_decision_button_key_fits "$DECISION_KEY"; then
    die "decision key is too long for a Discord button"
  fi
  # Public safety: the post and its labels are public; only the custom_ids
  # carry the key.
  if { printf '%s\n' "$TEXT"; jq -r '.options[].label' "$DECISION_FILE"; } \
    | grep -qiF -e "$DECISION_TASK" -e "$DECISION_KEY"; then
    die "decision post text and labels must not name the decision key or its task id"
  fi
  DECISION_STATE=$(fm_ext_decision_key_state "$DECISION_KEY") \
    || die "decision key is malformed"
  case "$DECISION_STATE" in
    open) ;;
    unknown) die "could not read whether decision $DECISION_KEY is open" 1 ;;
    *) die "decision $DECISION_KEY is $DECISION_STATE; only an open decision can post buttons" ;;
  esac
  # The post belongs to this lifecycle of the decision only: a click after the
  # call is re-held or the key reopened is a no-op.
  DECISION_OCCURRENCE=$(fm_ext_decision_key_occurrence "$DECISION_KEY") \
    || die "could not read which lifecycle of decision $DECISION_KEY is open" 1
  if jq -e 'has("sections")' "$DECISION_FILE" >/dev/null 2>&1; then
    jq -e --arg text "$TEXT" '
      .sections as $s
      | ($s.question
        + (if $s.explanation == "" then "" else "\n\n" + $s.explanation end)
        + (if $s.options == "" then "" else "\n\n" + $s.options end)
        + (if $s.cue == "" then "" else "\n" + $s.cue end)) == $text
    ' "$DECISION_FILE" >/dev/null \
      || die "decision sections must reproduce the post text exactly" 2
    DECISION_SECTIONS=$(jq -c '.sections + {structured: true}' "$DECISION_FILE") \
      || die "could not read decision sections" 1
  else
    DECISION_SECTIONS=$(jq -cn --arg question "$TEXT" \
      '{question:$question, explanation:"", options:"", cue:"", structured:false}') \
      || die "could not build default decision sections" 1
  fi
  DECISION_JSON=$(jq -c \
    "$FM_EXT_DECISION_ONE_WAY_DOOR_JQ"'
    {key, mode: $mode, occurrence: $occurrence, sections: $sections,
     options: [.options | to_entries[] | ({"id": (.key + 1),
       "label": (if (.value.recommended // false) and ((.value.label | startswith("⭐")) | not) then ("⭐ " + .value.label) else .value.label end),
       "confirm": (.value.label | fm_one_way_door($pattern; $negation))}
       + if (.value.recommended // false) then {recommended: true} else {} end)],
     text: (if ($text | length) > $text_max
            then ($text | .[0:$text_max]) + "…" else $text end)}' \
    --arg pattern "$FM_EXT_DECISION_CONFIRM_PATTERN" \
    --arg negation "$FM_EXT_DECISION_CONFIRM_NEGATION_PATTERN" \
    --arg mode "$DECISION_MODE" \
    --arg occurrence "$DECISION_OCCURRENCE" \
    --arg text "$TEXT" \
    --argjson text_max "$FM_EXT_DECISION_TEXT_MAX" \
    --argjson sections "$DECISION_SECTIONS" \
    "$DECISION_FILE") || die "could not build the decision payload" 1
  # Last of the decision checks, because it asks GitHub.
  fm_ext_merge_offer_check "$DECISION_LABELS" "$REPO" "$DECISION_TASK" "$SLUG" \
    "$MERGE_OVERRIDE_SET" "$MERGE_OVERRIDE" || die "$FM_EXT_MERGE_OFFER_REFUSAL"
  while IFS= read -r warning; do
    [ -z "$warning" ] || printf 'fm-ext-emit: warning: %s\n' "$warning" >&2
  done <<<"$FM_EXT_MERGE_OFFER_WARNINGS"
fi

# Media is staged last, after every other refusal, so a refused emit stages
# nothing; fm-ext-media.sh prints its own refusal.
MEDIA_JSON=null
MEDIA_STAGED=
if [ "${#MEDIA_PATHS[@]}" -gt 0 ]; then
  MEDIA_JSON=$(bash "$SCRIPT_DIR/fm-ext-media.sh" stage --slug "$SLUG" --kind "$KIND" \
    --generation "$GENERATION" -- "${MEDIA_PATHS[@]}") || exit $?
  MEDIA_STAGED="$(fm_ext_media_dir)/staged/$(printf '%s' "$MEDIA_JSON" | jq -r '.dir')"
fi

OUTBOX_JSON=$(jq -cn \
  --argjson schema_version "$FM_EXT_SCHEMA_VERSION" \
  --arg request_id "$REQUEST_ID" \
  --arg slug "$SLUG" \
  --arg kind "$KIND" \
  --argjson generation "$GENERATION" \
  --arg platform "$PLATFORM" \
  --arg source "$SOURCE" \
  --arg guild_id "$GUILD" \
  --arg channel_id "$CHANNEL" \
  --arg thread_id "$THREAD" \
  --arg message_id "$MESSAGE" \
  --arg origin "$ORIGIN" \
  --arg text "$TEXT" \
  --arg thread_title "$THREAD_TITLE" \
  --arg thread_retitle "$THREAD_RETITLE" \
  --arg thread_state "$THREAD_STATE" \
  --arg no_buttons "$NO_BUTTONS" \
  --arg no_recommendation "$NO_RECOMMENDATION" \
  --argjson decision "$DECISION_JSON" \
  --argjson media "$MEDIA_JSON" \
  --argjson replaces "$REPLACES_JSON" \
  --argjson recorded_at "$NOW" \
  '{schema_version:$schema_version, request_id:$request_id, slug:$slug,
    kind:$kind, generation:$generation, platform:$platform, source:$source,
    guild_id:$guild_id, channel_id:$channel_id, thread_id:$thread_id,
    message_id:$message_id, origin:$origin, text:$text,
    recorded_at:$recorded_at}
   + if $thread_title == "" then {} else {thread_title:$thread_title} end
   + if $thread_retitle == "" then {} else {thread_retitle:$thread_retitle} end
   + if $thread_state == "" then {} else {thread_state:$thread_state} end
   + if $no_buttons == "" then {} else {no_buttons_reason:$no_buttons} end
   + if $no_recommendation == "" then {} else {no_recommendation_reason:$no_recommendation} end
   + if $decision == null then {} else {decision:$decision} end
   + if $media == null then {} else {media:$media} end
   + if $replaces == null then {} else {replaces:$replaces} end') \
  || die "could not build the outbox payload" 1

if [ -n "$MERGE_OVERRIDE_SET" ] \
  && ! fm_ext_merge_offer_log "$DECISION_TASK" "$REQUEST_ID" "$KIND" "$GENERATION" "$DECISION_LABELS" "$MERGE_OVERRIDE"; then
  [ -z "$MEDIA_STAGED" ] || rm -rf -- "$MEDIA_STAGED"
  die "could not log the --merge-offer-override reason, so nothing was posted" 1
fi

printf '%s\n' "$OUTBOX_JSON" \
  | fm_ext_private_artifact_publish_stdin_once "$OUTBOX" "$PAYLOAD" 600
PUBLISH_RC=$?
# Only a payload this emit published can ever name this staged copy.
if [ "$PUBLISH_RC" != 0 ] && [ -n "$MEDIA_STAGED" ]; then
  rm -rf -- "$MEDIA_STAGED"
fi
# A concurrent emit published this identity first.
[ "$PUBLISH_RC" != 1 ] || refuse_different_content
case "$PUBLISH_RC" in
  0|1)
    if ! fm_ext_outbox_schema_valid "$OUTBOX/$PAYLOAD"; then
      die "published outbox payload failed schema validation" 1
    fi
    printf '%s\n' "$SLUG"
    ;;
  *) die "could not publish the outbox payload" 1 ;;
esac
