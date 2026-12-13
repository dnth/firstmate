#!/usr/bin/env bash
# fm-captain-answer-lib.sh - the ONE owner of the captain's standing-answer
# vocabulary, shared by the ask surface and the hold intake.
#
# Sourced, never executed. Two callers need the same classification for
# different reasons: bin/fm-captain-hold.sh maps a standing answer to its
# deferral or abandonment mechanics, and bin/fm-ext-ask.sh refuses to post a
# caller option that the matcher would claim, because every option a post shows
# must be recordable.
#
# Matching strips surrounding blanks and one leading "⭐ " star (the stored
# label of a recommended option), lowercases, and collapses inner whitespace.
# A real calendar date strictly after today is required for an explicit
# deferral, so a past or impossible date can never silently close a call.

FM_CAPTAIN_DEFER_DEFAULT_DAYS=7

# The normalized answer text used by every standing-answer decision.
fm_captain_answer_normalize() {  # <answer>
  local text=$1
  text=${text#"${text%%[![:space:]]*}"}
  text=${text%"${text##*[![:space:]]}"}
  case "$text" in
    '⭐ '*) text=${text#'⭐ '} ;;
  esac
  printf '%s' "$text" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/[[:space:]][[:space:]]*/ /g'
}

# Today's UTC date, honoring the test-only FM_CAPTAIN_HOLD_TODAY override.
# Prints nothing and returns 1 when the override is not a YYYY-MM-DD date.
fm_captain_answer_today() {
  local today=${FM_CAPTAIN_HOLD_TODAY:-$(date -u +%F)}
  case "$today" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) printf '%s\n' "$today" ;;
    *) return 1 ;;
  esac
}

fm_captain_add_days() {  # <YYYY-MM-DD> <days>
  local day=$1 days=$2 out
  case "$day" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  case "$days" in
    ''|*[!0-9]*|0*) return 1 ;;
  esac
  out=$(date -u -d "$day + $days days" +%F 2>/dev/null \
    || date -u -j -v+"$days"d -f '%Y-%m-%d' "$day" +%F 2>/dev/null) || return 1
  printf '%s\n' "$out"
}

# A real calendar date strictly after today, in YYYY-MM-DD form. An impossible
# date (2027-02-30) and a past date are both refused: a past date would leave
# the call live again at once, and neither can carry the captain's intent.
fm_captain_defer_date_valid() {  # <YYYY-MM-DD>
  local date=$1 today normalized
  case "$date" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  today=$(fm_captain_answer_today) || return 1
  [ "$date" \> "$today" ] || return 1
  normalized=$(date -u -d "$date" +%F 2>/dev/null \
    || date -u -j -f '%Y-%m-%d' "$date" +%F 2>/dev/null) || return 1
  [ "$normalized" = "$date" ]
}

# The two labels a choice post carries by default, identified after the same
# normalization: "save-and-defer", "abandon", or nothing for any other label.
fm_captain_standard_label() {  # <label>
  case "$(fm_captain_answer_normalize "$1")" in
    'save and defer') printf 'save-and-defer\n' ;;
    abandon) printf 'abandon\n' ;;
  esac
}

# Print "defer<TAB><date>", "abandon", or "defer-error<TAB><reason>" for a
# standing answer, nothing otherwise. Only a whole answer matches: "abandon",
# "defer", "save and defer", or "defer [to|until] <one token>". A one-token
# tail that is not a real future YYYY-MM-DD date ("defer to Friday") is a
# defer-error, never an ordinary answer. A tail of two or more words, and any
# other text, is the captain's own words.
fm_captain_answer_action() {  # <answer>
  local norm date='' reason
  norm=$(fm_captain_answer_normalize "$1")
  case "$norm" in
    abandon) printf 'abandon\n'; return 0 ;;
    defer|'save and defer') ;;
    'defer to '*) date=${norm#defer to } ;;
    'defer until '*) date=${norm#defer until } ;;
    'defer '*) date=${norm#defer } ;;
    *) return 0 ;;
  esac
  case "$date" in
    *[[:space:]]*) return 0 ;;
  esac
  if [ -n "$date" ]; then
    if ! fm_captain_defer_date_valid "$date"; then
      reason="use a real YYYY-MM-DD date after $(fm_captain_answer_today 2>/dev/null || date -u +%F), not $date"
      printf 'defer-error\t%s\n' "$reason"
      return 0
    fi
  else
    date=$(fm_captain_add_days "$(fm_captain_answer_today)" "$FM_CAPTAIN_DEFER_DEFAULT_DAYS") \
      || { printf 'defer-error\tcould not compute the deferral date\n'; return 0; }
  fi
  printf 'defer\t%s\n' "$date"
}
