#!/usr/bin/env bash
# fm-captain-words.sh - the append-only record of the captain's exact words,
# and the one check every authority-taking script runs against it.
#
# This file is both a source-safe shell library and a CLI, so the merge guard
# library can reuse its naming rule without a second copy.
#
# Record: <data>/captain-words.jsonl, where <data> is FM_DATA_OVERRIDE or
# $FM_HOME/data (gitignored, never tracked). It is mode 0600, created on first
# write, append-only, and every line is one JSON object:
#   {"schema":"fm-captain-words.v1","at":"<UTC ISO-8601>","channel":"<c>",
#    "request_id":<string|null>,"author":"<a>","text":"<exact words>"}
# plus "decision_key" on a decision-button answer. Appends hold an exclusive
# flock, so concurrent writers never interleave lines. Nothing here rewrites
# or prunes the file.
# Producers, and only these:
#   terminal        every captain message in an OMP primary session
#                   (.omp/extensions/fm-primary-omp.ts), author "captain"
#   discord         every Discord message or slash request that
#                   bin/fm-ext-intake.sh files from an author holding standing
#                   authority (a <guild>:<channel>:<author> allowlist rule),
#                   once per request id; author is the Discord id
#   discord-button  a decision-button answer that bin/fm-ext-decision.sh filed
#                   through the decision path; text is the chosen option's
#                   label. A button counts as the captain's words only from
#                   that path, so bin/fm-ext-intake.sh never records a button.
# record refuses, and writes nothing for, any Firstmate operational input
# (bin/fm-operational-input.sh classify: FIRSTMATE_OP injections, watcher and
# turn-end nudges, away-mode escalations, from-firstmate routing) and blank
# text. A failed record never blocks its producer: the words are then simply
# absent, so every check below refuses them.
#
# Check: words match only a whole recorded message, or one whole sentence or
# line of it, never a fragment cut from inside one. Sentences end at . ! or ?
# followed by whitespace or the end; lines end at a newline. Both sides are
# compared after collapsing every whitespace run to one space, trimming both
# ends, dropping trailing . and !, and folding ASCII case. A question (a
# message, sentence, or line ending in ?) is never an instruction: it matches
# nothing, so "Discard fm-abc? No, keep it." never authorizes "Discard fm-abc".
# A decision-button answer matches only its full label. A paraphrase, an added PR number, a
# fragment such as "discard fm-abc" from "don't discard fm-abc yet", or words
# split across two messages never match. The newest matching message must fall
# inside the window (default 24h). --names-task/--names-pr also require the quoted words
# themselves to name that task id as a standalone token, or that PR as #N,
# PR N, PR #N, pull/N, or merge N; a bare number never names a PR. When both
# are given, either one satisfies it.
#
# Consumers: bin/fm-merge-guard-lib.sh verifies --captain-instruction for
# bin/fm-pr-merge.sh and bin/fm-merge-local.sh; bin/fm-teardown.sh verifies
# --force's --captain-instruction with --names-task (and --names-pr when the
# task records pr=). A remote secondmate's forced retirement ships the parent's
# matching record line with the call; bin/fm-remote-secondmate-control.sh
# imports it into the remote parent-route record, where the remote teardown
# runs this same check. bin/fm-delete-authority.sh finds the words naming a
# deletion's items with units and verifies them with check.
# bin/fm-push-approve.sh checks the words before writing a pre-push approval
# marker; its header owns which target they must name. No environment setting
# skips it.
#
# Approval markers (the interface for guards that cannot ask, such as a
# worker's pre-push hook or a shell pre-tool check): an approval step runs
#   fm-captain-words.sh check --words "<captain's words>" --within <window> \
#     --names-task <task-id> [--names-pr <n>]
# and, only on exit 0, writes the one JSON line check printed (the matching
# record entry) into its marker together with the action and target it
# approves. The guard then honours only a marker naming its own action and
# target. A marker is never written from words that did not pass check, and a
# guard never accepts free text in place of a marker.
#
# Usage:
#   fm-captain-words.sh record --channel terminal|discord|discord-button
#       --author <author> [--request-id <id>] [--decision-key <key>]
#       [--at-epoch <seconds>]                      # exact text on stdin
#   fm-captain-words.sh check --words <text> [--within <N>[s|m|h|d]]
#       [--names-task <task-id>] [--names-pr <number>]
#   fm-captain-words.sh units [--within <N>[s|m|h|d]]
#   fm-captain-words.sh path
#
# record: exit 0 recorded, 1 excluded (nothing written; reason on stderr),
#   2 bad usage, 3 the record could not be written.
# check: exit 0 and print the newest matching record line; exit 1 with the
#   refusal reason on stderr (not in the record, outside the window, or not
#   naming the target); exit 2 bad usage.
# units: print every message, sentence, or line check would match inside the
#   window (default 24h), one {"epoch":<seconds>,"text":"<words>"} per line,
#   oldest first, for a guard that must find which words name its target. The
#   guard still passes the chosen words to check.
# path: print the record path this home resolves.

FM_CAPTAIN_WORDS_SCHEMA=fm-captain-words.v1
FM_CAPTAIN_WORDS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The one definition of which words a record holds: `units` is the matchable
# text of a record line, `key` is how two units compare, and `entries` reads
# the valid lines.
# shellcheck disable=SC2016 # jq program text, not shell expansion.
FM_CAPTAIN_WORDS_JQ='
  def squeeze: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
  def key: squeeze | sub("[.!]+$"; "") | sub(" $"; "") | ascii_downcase;
  def units: if .channel == "discord-button" then [.text]
    else [.text] + [.text | gsub("(?<t>[.!?]+)(?=\\s|$)"; "\(.t)\n") | splits("[\\r\\n]+")] end
    | map(squeeze | select(key | . != "" and (endswith("?") | not)));
  def entries: inputs
    | (try fromjson catch null)
    | select(type == "object" and .schema == $schema
        and (.text | type == "string") and (.at | type == "string"))
    | (try (.at | fromdateiso8601) catch null) as $epoch
    | select($epoch != null)
    | {epoch: $epoch, line: .};
'

# fm_captain_words_path <data-dir>
fm_captain_words_path() {
  printf '%s/captain-words.jsonl\n' "$1"
}

# fm_captain_words_names <text> <task-id|''> <pr-number|''>: whether <text>
# names <task-id> as a standalone token or <pr-number> as a PR reference
# (#N, PR N, PR #N, pull/N as in the PR URL, or merge N). A bare integer such
# as a date, duration, or version never names the PR.
fm_captain_words_names() {
  local text=${1:-} id=${2:-} number=${3:-} escaped_id
  [ -n "$text" ] || return 1
  if [ -n "$number" ] && printf '%s\n' "$text" | LC_ALL=C grep -Eiq -- \
    "(#|(^|[^a-z0-9])(pr[[:space:]]*|merge[[:space:]]+)#?|pull/)${number}([^0-9]|$)"; then
    return 0
  fi
  [ -n "$id" ] || return 1
  escaped_id=$(printf '%s' "$id" | sed 's/[][\\.^$*+?(){}|/]/\\&/g')
  printf '%s\n' "$text" | LC_ALL=C grep -Eq -- \
    "(^|[^A-Za-z0-9._-])${escaped_id}([^A-Za-z0-9._-]|$)"
}

# fm_captain_words_window_seconds <N[s|m|h|d]>: print the window in seconds.
fm_captain_words_window_seconds() {
  local value=${1:-} number unit
  case "$value" in
    ''|*[!0-9smhd]*) return 1 ;;
  esac
  number=${value%[smhd]}
  unit=${value#"$number"}
  case "$number" in ''|*[!0-9]*) return 1 ;; esac
  case "$unit" in
    ''|s) printf '%s\n' "$number" ;;
    m) printf '%s\n' "$((number * 60))" ;;
    h) printf '%s\n' "$((number * 3600))" ;;
    d) printf '%s\n' "$((number * 86400))" ;;
    *) return 1 ;;
  esac
}

fm_captain_words_data_dir() {
  local root home
  root="${FM_ROOT_OVERRIDE:-$(cd "$FM_CAPTAIN_WORDS_DIR/.." && pwd)}"
  home="${FM_HOME:-${FM_ROOT_OVERRIDE:-$root}}"
  printf '%s\n' "${FM_DATA_OVERRIDE:-$home/data}"
}

# fm_captain_words_record <data-dir> <channel> <author> <request-id> <decision-key> <at-epoch> <text>
fm_captain_words_record() {
  local data=$1 channel=$2 author=$3 request_id=$4 decision_key=$5 at_epoch=$6 text=$7
  local kind line at
  case "$channel" in
    terminal|discord|discord-button) ;;
    *) printf 'fm-captain-words: unknown channel: %s\n' "$channel" >&2; return 2 ;;
  esac
  [ -n "$author" ] || { printf 'fm-captain-words: --author is required\n' >&2; return 2; }
  case "$at_epoch" in *[!0-9]*) printf 'fm-captain-words: --at-epoch must be whole seconds\n' >&2; return 2 ;; esac
  if [ -z "${text//[[:space:]]/}" ]; then
    printf 'fm-captain-words: skipped: blank text is not a captain message\n' >&2
    return 1
  fi
  # shellcheck source=bin/fm-operational-input.sh
  . "$FM_CAPTAIN_WORDS_DIR/fm-operational-input.sh"
  if fm_operational_input_classify "$text" kind; then
    printf 'fm-captain-words: skipped: Firstmate operational input (%s) is not a captain message\n' "$kind" >&2
    return 1
  fi
  [ -n "$at_epoch" ] || at_epoch=$(date -u +%s)
  at=$(jq -rn --argjson s "$at_epoch" '$s | todate') || return 3
  line=$(printf '%s' "$text" | jq -Rsc --arg schema "$FM_CAPTAIN_WORDS_SCHEMA" --arg at "$at" \
    --arg channel "$channel" --arg request_id "$request_id" --arg author "$author" \
    --arg decision_key "$decision_key" '
      {schema:$schema, at:$at, channel:$channel,
       request_id:(if $request_id == "" then null else $request_id end),
       author:$author, text:.}
      + if $decision_key == "" then {} else {decision_key:$decision_key} end') || return 3
  fm_captain_words_append "$data" "$line"
}

# fm_captain_words_import <data-dir> <record-line>: append one record line
# another home's check printed, unchanged, after validating its shape.
fm_captain_words_import() {
  local data=$1 line
  line=$(printf '%s' "$2" | jq -sc --arg schema "$FM_CAPTAIN_WORDS_SCHEMA" '
    if length == 1 and (.[0] | type == "object" and .schema == $schema
      and (.channel == "terminal" or .channel == "discord" or .channel == "discord-button")
      and (.author | type == "string" and length > 0)
      and (.text | type == "string") and ((try (.at | fromdateiso8601) catch null) != null))
    then .[0] else error("not a record line") end' 2>/dev/null) || {
    printf 'fm-captain-words: refused: not one captain'"'"'s words record line\n' >&2
    return 2
  }
  fm_captain_words_append "$data" "$line"
}

# fm_captain_words_append <data-dir> <json-line>
fm_captain_words_append() {
  local data=$1 line=$2 record
  record=$(fm_captain_words_path "$data")
  if [ -L "$data" ] || ! mkdir -p "$data"; then
    printf 'fm-captain-words: cannot prepare the data directory %s\n' "$data" >&2
    return 3
  fi
  printf '%s\n' "$line" | perl -e '
    use strict;
    use Fcntl qw(:DEFAULT :flock);
    my $path = shift;
    local $/;
    my $line = <STDIN>;
    sysopen(my $fh, $path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0600) or exit 1;
    flock($fh, LOCK_EX) or exit 1;
    print {$fh} $line or exit 1;
    close($fh) or exit 1;
  ' "$record" || {
    printf 'fm-captain-words: could not append to %s\n' "$record" >&2
    return 3
  }
}

# fm_captain_words_check <data-dir> <words> <within-seconds> <task-id|''> <pr-number|''> <within-label>
# Prints the newest matching record line on success.
fm_captain_words_check() {
  local data=$1 words=$2 within=$3 task=$4 pr=$5 label=${6:-${3}s} record match now epoch at
  if [ -z "${words//[[:space:]]/}" ]; then
    printf 'fm-captain-words: refused: no words were given\n' >&2
    return 1
  fi
  if [ -n "$task$pr" ] && ! fm_captain_words_names "$words" "$task" "$pr"; then
    printf 'fm-captain-words: refused: the words "%s" do not name %s; quote the captain'"'"'s message that names it\n' \
      "$words" "$(fm_captain_words_target_label "$task" "$pr")" >&2
    return 1
  fi
  record=$(fm_captain_words_path "$data")
  match=
  if [ -f "$record" ] && [ ! -L "$record" ]; then
    match=$(jq -Rnr --arg schema "$FM_CAPTAIN_WORDS_SCHEMA" --arg words "$words" "$FM_CAPTAIN_WORDS_JQ"'
      ($words | key) as $w
      | [entries | select($w != "" and any(.line | units[]; key == $w))]
      | sort_by(.epoch) | last // empty
      | "\(.epoch)\n\(.line | tojson)"' "$record" 2>/dev/null) || match=
  fi
  if [ -z "$match" ]; then
    printf 'fm-captain-words: refused: the words "%s" are not in the captain'"'"'s words record (%s) as one whole message, sentence, or line; quote the captain'"'"'s own message, sentence, or line verbatim\n' \
      "$words" "$record" >&2
    return 1
  fi
  epoch=${match%%$'\n'*}
  now=$(date -u +%s)
  if [ "$epoch" -lt "$((now - within))" ]; then
    at=$(jq -rn --argjson s "$epoch" '$s | todate')
    printf 'fm-captain-words: refused: the newest captain message holding the words "%s" was recorded at %s, outside the %s window; ask the captain again\n' \
      "$words" "$at" "$label" >&2
    return 1
  fi
  # tojson keeps the record on one line, so the second line is the whole entry.
  printf '%s\n' "${match#*$'\n'}"
}

# fm_captain_words_units <data-dir> <within-seconds>
fm_captain_words_units() {
  local record now
  record=$(fm_captain_words_path "$1")
  [ -f "$record" ] && [ ! -L "$record" ] || return 0
  now=$(date -u +%s)
  jq -Rnc --arg schema "$FM_CAPTAIN_WORDS_SCHEMA" --argjson since "$((now - $2))" "$FM_CAPTAIN_WORDS_JQ"'
    [entries | select(.epoch >= $since)] | sort_by(.epoch) | .[]
    | {epoch, text: (.line | units | unique[])}' "$record"
}

fm_captain_words_target_label() {  # <task-id|''> <pr-number|''>
  if [ -n "$1" ] && [ -n "$2" ]; then
    printf 'task %s or PR %s' "$1" "$2"
  elif [ -n "$1" ]; then
    printf 'task %s' "$1"
  else
    printf 'PR %s' "$2"
  fi
}

fm_captain_words_usage() {
  sed -n '2,/^# path: print/p' "$FM_CAPTAIN_WORDS_DIR/fm-captain-words.sh" | sed 's/^# \{0,1\}//'
}

fm_captain_words_main() {
  local command=${1:-} channel='' author='' request_id='' decision_key='' at_epoch=''
  local words='' words_set=0 within=24h task='' pr='' seconds text
  [ "$#" -gt 0 ] && shift
  case "$command" in
    -h|--help|help) fm_captain_words_usage; return 0 ;;
    path)
      [ "$#" -eq 0 ] || return 2
      fm_captain_words_path "$(fm_captain_words_data_dir)"
      ;;
    record)
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --channel) [ "$#" -ge 2 ] || return 2; channel=$2; shift 2 ;;
          --author) [ "$#" -ge 2 ] || return 2; author=$2; shift 2 ;;
          --request-id) [ "$#" -ge 2 ] || return 2; request_id=$2; shift 2 ;;
          --decision-key) [ "$#" -ge 2 ] || return 2; decision_key=$2; shift 2 ;;
          --at-epoch) [ "$#" -ge 2 ] || return 2; at_epoch=$2; shift 2 ;;
          *) fm_captain_words_usage >&2; return 2 ;;
        esac
      done
      text=$(cat; printf x)
      text=${text%x}
      fm_captain_words_record "$(fm_captain_words_data_dir)" "$channel" "$author" \
        "$request_id" "$decision_key" "$at_epoch" "$text"
      ;;
    check)
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --words) [ "$#" -ge 2 ] || return 2; words=$2; words_set=1; shift 2 ;;
          --within) [ "$#" -ge 2 ] || return 2; within=$2; shift 2 ;;
          --names-task) [ "$#" -ge 2 ] && [ -n "$2" ] || return 2; task=$2; shift 2 ;;
          --names-pr)
            [ "$#" -ge 2 ] || return 2
            case "$2" in ''|*[!0-9]*) printf 'fm-captain-words: --names-pr takes a PR number\n' >&2; return 2 ;; esac
            pr=$2; shift 2 ;;
          *) fm_captain_words_usage >&2; return 2 ;;
        esac
      done
      [ "$words_set" = 1 ] || { printf 'fm-captain-words: check needs --words\n' >&2; return 2; }
      seconds=$(fm_captain_words_window_seconds "$within") \
        || { printf 'fm-captain-words: --within takes N, Ns, Nm, Nh, or Nd\n' >&2; return 2; }
      fm_captain_words_check "$(fm_captain_words_data_dir)" "$words" "$seconds" "$task" "$pr" "$within"
      ;;
    units)
      if [ "$#" -gt 0 ]; then
        [ "$1" = --within ] && [ "$#" -eq 2 ] || return 2
        within=$2
      fi
      seconds=$(fm_captain_words_window_seconds "$within") \
        || { printf 'fm-captain-words: --within takes N, Ns, Nm, Nh, or Nd\n' >&2; return 2; }
      fm_captain_words_units "$(fm_captain_words_data_dir)" "$seconds"
      ;;
    *)
      fm_captain_words_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  fm_captain_words_main "$@"
  exit $?
fi
