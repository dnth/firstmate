#!/usr/bin/env bash
# Arm, run, and acknowledge the weekly patch-review reminder.
#
# Usage:
#   fm-patch-review-reminder.sh install
#   fm-patch-review-reminder.sh check
#   fm-patch-review-reminder.sh --ack
#
# install writes state/patch-review-reminder.check.sh as an ordinary
# single-link mode-0700 shim that forwards to this script, then binds its bytes
# through bin/fm-check-register.sh as custom check patch-review-reminder, the
# same pattern as the backlog-sweep reminder. The watcher runs the snapshot
# with no arguments, which enters check.
#
# check reads config/patch-review-reminder (FM_CONFIG_OVERRIDE overrides the
# config directory) for the weekday and project list:
#   weekday <monday..sunday|mon..sun>   (default monday)
#   project <name>                      (repeatable, at least one required)
# Blank lines and lines whose first non-blank character is # are ignored.
# An absent file, or a file with no project line, runs nothing and prints
# nothing.
#
# The weekly key is queued on the first check at or after 09:00 in
# Asia/Kuala_Lumpur (set FM_PATCH_REVIEW_REMINDER_TZ to override the zone) on
# the configured weekday, once per ISO week, as patch-review:<YYYY-Www> in
# state/patch-review-reminder.pending. check prints one reminder line naming
# every configured project while pending is non-empty, so firstmate cannot
# miss it before acknowledging. A malformed line or bad weekday queues one
# config-error:<sha12> key instead and prints one deduplicated error line, so
# a typo cannot silently disable the reminder; a weekly key already pending is
# still printed beside it. --ack once the review scouts are dispatched moves
# pending keys to state/patch-review-reminder.seen and empties pending.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SELF="$SCRIPT_DIR/fm-patch-review-reminder.sh"

CHECK_ID=patch-review-reminder
REMINDER_TZ=${FM_PATCH_REVIEW_REMINDER_TZ:-Asia/Kuala_Lumpur}
CONFIG="$CONFIG_DIR/patch-review-reminder"
SEEN="$STATE/$CHECK_ID.seen"
PENDING="$STATE/$CHECK_ID.pending"

usage() {
  cat >&2 <<'EOF'
usage: fm-patch-review-reminder.sh install|check|--ack
EOF
}

help() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

die() {
  printf 'fm-patch-review-reminder: %s\n' "$1" >&2
  exit "${2:-1}"
}

INSTALL_TMP=

cleanup() {
  [ -z "$INSTALL_TMP" ] || rm -f -- "$INSTALL_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

cmd_install() {
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
  umask 077
  INSTALL_TMP=$(mktemp "$STATE/.fm-patch-review-reminder.XXXXXX") \
    || die "could not create the reminder check temporary file"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' '# Weekly patch-review reminder armed by'
    printf '%s\n' '# bin/fm-patch-review-reminder.sh and bound by bin/fm-check-register.sh;'
    printf '%s\n' '# bin/fm-patch-review-reminder.sh owns the cadence, queue, and ack.'
    printf 'exec %q "$@"\n' "$SELF"
  } > "$INSTALL_TMP" || die "could not write the reminder check"
  chmod 0700 "$INSTALL_TMP" || die "could not set the reminder check mode"
  mv -f -- "$INSTALL_TMP" "$STATE/$CHECK_ID.check.sh" || die "could not install the reminder check"
  INSTALL_TMP=
  FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-check-register.sh" "$CHECK_ID" >/dev/null \
    || die "could not register the reminder check"
  printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
}

weekday_number() {
  local day
  day=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$day" in
    monday|mon) printf '1\n' ;;
    tuesday|tue) printf '2\n' ;;
    wednesday|wed) printf '3\n' ;;
    thursday|thu) printf '4\n' ;;
    friday|fri) printf '5\n' ;;
    saturday|sat) printf '6\n' ;;
    sunday|sun) printf '7\n' ;;
    *) return 1 ;;
  esac
}

trim_spaces() {  # <text> -> prints leading/trailing space-trimmed text
  local value=$1
  value=${value#"${value%%[![:space:]]*}"}
  value=${value%"${value##*[![:space:]]}"}
  printf '%s' "$value"
}

parse_config() {  # sets PARSED_DOW, PARSED_PROJECTS, CONFIG_ERR
  local line trimmed key value day seen_project existing
  local -a projects=()
  PARSED_DOW=
  PARSED_PROJECTS=
  CONFIG_ERR=
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed=$(trim_spaces "$line")
    [ -n "$trimmed" ] || continue
    case "$trimmed" in
      \#*) continue ;;
    esac
    key=${trimmed%%[[:space:]]*}
    value=$(trim_spaces "${trimmed#"$key"}")
    case "$key" in
      weekday)
        [ -n "$value" ] || { CONFIG_ERR="weekday needs a day name"; return 1; }
        day=$(weekday_number "$value") || { CONFIG_ERR="bad weekday '$value' (use monday..sunday)"; return 1; }
        if [ -n "$PARSED_DOW" ] && [ "$PARSED_DOW" != "$day" ]; then
          CONFIG_ERR="conflicting weekday lines"; return 1
        fi
        PARSED_DOW=$day
        ;;
      project)
        [ -n "$value" ] || { CONFIG_ERR="project needs a name"; return 1; }
        case "$value" in
          *$'\t'*|*$'\r'*|*'|'*) CONFIG_ERR="project name contains an unsupported character"; return 1 ;;
        esac
        seen_project=0
        if [ "${#projects[@]}" -gt 0 ]; then
          for existing in "${projects[@]}"; do
            [ "$existing" = "$value" ] && { seen_project=1; break; }
          done
        fi
        [ "$seen_project" -eq 1 ] || projects+=("$value")
        ;;
      *)
        CONFIG_ERR="unknown directive '$key'"; return 1
        ;;
    esac
  done < "$CONFIG"
  PARSED_DOW=${PARSED_DOW:-1}
  if [ "${#projects[@]}" -gt 0 ]; then
    for existing in "${projects[@]}"; do
      PARSED_PROJECTS="${PARSED_PROJECTS:+$PARSED_PROJECTS, }$existing"
    done
  fi
  return 0
}

config_hash() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$CONFIG" 2>/dev/null | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$CONFIG" 2>/dev/null | awk '{print $1}'
  else
    return 1
  fi
}

queue_config_error() {  # <message>
  local hash key weekly
  [ -f "$SEEN" ] || : > "$SEEN" || die "could not prepare the reminder ledger"
  [ -f "$PENDING" ] || : > "$PENDING" || die "could not prepare the reminder queue"
  hash=$(config_hash) || hash=unreadable
  [ -n "$hash" ] || hash=unreadable
  key="config-error:${hash:0:12}"
  if ! grep -qxF "$key" "$SEEN" 2>/dev/null; then
    if ! grep -qxF "$key" "$PENDING" 2>/dev/null; then
      printf '%s\n' "$key" >> "$PENDING" || die "could not queue the config error"
    fi
    printf 'patch-review: %s - invalid config/patch-review-reminder: %s; fix the file, then state/patch-review-reminder.check.sh --ack\n' \
      "$key" "$1"
  fi
  weekly=$(grep '^patch-review:' "$PENDING" 2>/dev/null | paste -sd, -)
  if [ -n "$weekly" ]; then
    printf 'patch-review: %s - weekly reminder is still pending while config/patch-review-reminder is invalid; fix the file and run the patch-review skill for its projects before state/patch-review-reminder.check.sh --ack\n' \
      "$weekly"
  fi
}

cmd_check() {
  local week dow hour key pending_key weekly errs
  if [ ! -f "$CONFIG" ] || [ -L "$CONFIG" ] || [ ! -r "$CONFIG" ]; then
    if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
      [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
      queue_config_error "config is not a readable regular file"
    fi
    exit 0
  fi
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"

  if ! parse_config; then
    queue_config_error "$CONFIG_ERR"
    exit 0
  fi
  [ -n "$PARSED_PROJECTS" ] || exit 0

  [ -f "$SEEN" ] || : > "$SEEN" || die "could not prepare the reminder ledger"
  [ -f "$PENDING" ] || : > "$PENDING" || die "could not prepare the reminder queue"

  week=$(TZ="$REMINDER_TZ" date +%G-W%V 2>/dev/null) || exit 0
  dow=$(TZ="$REMINDER_TZ" date +%u 2>/dev/null) || exit 0
  hour=$(TZ="$REMINDER_TZ" date +%H 2>/dev/null) || exit 0
  case "$week" in ''|*[!0-9W-]*) exit 0 ;; esac
  case "$dow" in ''|*[!0-9]*) exit 0 ;; esac
  case "$hour" in ''|*[!0-9]*) exit 0 ;; esac

  key="patch-review:$week"
  if [ "$dow" -gt "$PARSED_DOW" ] || { [ "$dow" -eq "$PARSED_DOW" ] && [ "$hour" -ge 9 ]; }; then
    if ! grep -qxF "$key" "$SEEN" 2>/dev/null && ! grep -qxF "$key" "$PENDING" 2>/dev/null; then
      printf '%s\n' "$key" >> "$PENDING" || die "could not queue the weekly reminder"
    fi
  fi

  [ -s "$PENDING" ] || exit 0
  weekly=
  errs=
  while IFS= read -r pending_key; do
    [ -n "$pending_key" ] || continue
    case "$pending_key" in
      patch-review:*) weekly="${weekly:+$weekly,}$pending_key" ;;
      *) errs="${errs:+$errs,}$pending_key" ;;
    esac
  done < "$PENDING"
  if [ -n "$weekly" ]; then
    printf 'patch-review: %s - weekly reminder to run the patch-review skill for %s; dispatch the review scouts, then state/patch-review-reminder.check.sh --ack\n' \
      "$weekly" "$PARSED_PROJECTS"
  fi
  if [ -n "$errs" ]; then
    printf 'patch-review: %s - earlier config/patch-review-reminder error is still pending; confirm the file is fixed, then state/patch-review-reminder.check.sh --ack\n' \
      "$errs"
  fi
}

cmd_ack() {
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
  [ -f "$SEEN" ] || : > "$SEEN" || die "could not prepare the reminder ledger"
  [ -f "$PENDING" ] || : > "$PENDING" || die "could not prepare the reminder queue"
  cat "$PENDING" >> "$SEEN" || die "could not acknowledge the reminder"
  : > "$PENDING" || die "could not acknowledge the reminder"
  printf 'acked\n'
}

case "${1:-}" in
  install) cmd_install ;;
  check|'') cmd_check ;;
  --ack|ack) cmd_ack ;;
  --help|-h) help ;;
  *)
    printf 'fm-patch-review-reminder: unknown argument: %s\n' "$1" >&2
    usage
    exit 2
    ;;
esac
