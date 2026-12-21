#!/usr/bin/env bash
# Arm, run, and acknowledge the weekly upstream-port candidate digest reminder.
#
# Usage:
#   fm-upstream-port-reminder.sh install
#   fm-upstream-port-reminder.sh check
#   fm-upstream-port-reminder.sh --ack
#
# install writes state/upstream-port-reminder.check.sh as an ordinary
# single-link mode-0700 shim that forwards to this script, then binds its bytes
# through bin/fm-check-register.sh as custom check upstream-port-reminder, the
# same pattern as the backlog-sweep reminder.  The watcher runs the snapshot
# with no arguments, which enters check.
#
# check queues upstream-port:<YYYY-Www> in state/upstream-port-reminder.pending
# once per ISO week from Monday 09:00 in Asia/Kuala_Lumpur (override the zone
# with FM_UPSTREAM_PORT_REMINDER_TZ), then prints one reminder line while any
# pending key remains so firstmate cannot miss it before acknowledging.
# --ack after relaying moves pending keys to state/upstream-port-reminder.seen
# and empties pending.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
SELF="$SCRIPT_DIR/fm-upstream-port-reminder.sh"

CHECK_ID=upstream-port-reminder
REMINDER_TZ=${FM_UPSTREAM_PORT_REMINDER_TZ:-Asia/Kuala_Lumpur}
SEEN="$STATE/$CHECK_ID.seen"
PENDING="$STATE/$CHECK_ID.pending"

usage() {
  cat >&2 <<'EOF'
usage: fm-upstream-port-reminder.sh install|check|--ack
EOF
}

help() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

die() {
  printf 'fm-upstream-port-reminder: %s\n' "$1" >&2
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
  INSTALL_TMP=$(mktemp "$STATE/.fm-upstream-port-reminder.XXXXXX") \
    || die "could not create the reminder check temporary file"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' '# Weekly upstream-port digest reminder armed by'
    printf '%s\n' '# bin/fm-upstream-port-reminder.sh and bound by bin/fm-check-register.sh;'
    printf '%s\n' '# bin/fm-upstream-port-reminder.sh owns the cadence, queue, and ack.'
    printf 'exec %q "$@"\n' "$SELF"
  } > "$INSTALL_TMP" || die "could not write the reminder check"
  chmod 0700 "$INSTALL_TMP" || die "could not set the reminder check mode"
  mv -f -- "$INSTALL_TMP" "$STATE/$CHECK_ID.check.sh" || die "could not install the reminder check"
  INSTALL_TMP=
  FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-check-register.sh" "$CHECK_ID" >/dev/null \
    || die "could not register the reminder check"
  printf 'armed: state/%s.check.sh\n' "$CHECK_ID"
}

cmd_check() {
  local week dow hour key
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
  [ -f "$SEEN" ] || : > "$SEEN"
  [ -f "$PENDING" ] || : > "$PENDING"
  week=$(TZ="$REMINDER_TZ" date +%G-W%V 2>/dev/null) || exit 0
  dow=$(TZ="$REMINDER_TZ" date +%u 2>/dev/null) || exit 0
  hour=$(TZ="$REMINDER_TZ" date +%H 2>/dev/null) || exit 0
  case "$week" in ''|*[!0-9W-]*) exit 0 ;; esac
  case "$dow" in ''|*[!0-9]*) exit 0 ;; esac
  case "$hour" in ''|*[!0-9]*) exit 0 ;; esac

  key="upstream-port:$week"
  if [ "$dow" -gt 1 ] || [ "$hour" -ge 9 ]; then
    grep -qxF "$key" "$SEEN" 2>/dev/null || grep -qxF "$key" "$PENDING" 2>/dev/null \
      || printf '%s\n' "$key" >> "$PENDING"
  fi

  [ -s "$PENDING" ] || exit 0
  printf 'upstream-port: %s - weekly reminder to run the upstream port digest (bin/fm-upstream-port-candidates.sh) and post the top 3 candidates with buttons to the captain'"'"'s Firstmate thread; relay then state/upstream-port-reminder.check.sh --ack\n' \
    "$(paste -sd, "$PENDING")"
}

cmd_ack() {
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
  [ -f "$SEEN" ] || : > "$SEEN"
  [ -f "$PENDING" ] || : > "$PENDING"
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
    printf 'fm-upstream-port-reminder: unknown argument: %s\n' "$1" >&2
    usage
    exit 2
    ;;
esac
