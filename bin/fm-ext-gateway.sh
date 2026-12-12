#!/usr/bin/env bash
# Restart the Hermes gateway that serves this home's local Discord bridge.
#
# Usage: fm-ext-gateway.sh restart
#
# The gateway plugin re-reads skill folders only when it registers, so a gateway
# restart is how new, removed, or changed skills reach Discord's slash commands.
# /updatefirstmate (bin/fm-update.sh) runs this after Firstmate fast-forwards,
# and Firstmate runs it when the captain asks to refresh skills.
#
# The plugin records the service unit it runs in at state/ext-gateway.json each
# time the gateway starts (contrib/hermes-gateway-firstmate-comms/gateway_unit.py),
# read from the gateway process's own cgroup, so no unit name is hard-coded here.
# It records a unit only when the gateway is that unit's main process.
# This restarts that unit with `systemctl --user restart` only when all hold:
#   - the bridge is active for this home (bin/fm-ext-lib.sh fm_ext_active);
#   - the record names a systemd user unit;
#   - `systemctl --user is-active` reports that unit active;
#   - the unit's ExecStart runs a Hermes gateway: an executable named `hermes`
#     with `gateway` among its arguments, such as `hermes gateway run`.
# Otherwise it changes nothing and says why.
#
# A restart cuts any Hermes chat that is mid-reply. Firstmate replies still
# queued in state/ext-outbox/ post once the gateway is back.
#
# Output is one line:
#   gateway: restarted <unit>
#   gateway: skipped: <reason>
#   gateway: restart failed: <unit>: <systemctl error>
# Exit 0 for restarted or skipped, 1 when the restart itself failed, 2 on usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-ext-lib.sh
. "$SCRIPT_DIR/fm-ext-lib.sh"

usage() {
  echo "usage: fm-ext-gateway.sh restart" >&2
}

help() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

case "${1:-}" in
  --help|-h) help; exit 0 ;;
  restart) [ $# -eq 1 ] || { usage; exit 2; } ;;
  *) usage; exit 2 ;;
esac

skip() {
  echo "gateway: skipped: $1"
  exit 0
}

fm_ext_active "$FM_HOME" || skip "the Discord bridge is off in this home"

RECORD="$STATE/ext-gateway.json"
[ -f "$RECORD" ] && [ ! -L "$RECORD" ] \
  || skip "no gateway recorded yet; the plugin records it when the gateway starts"
command -v jq >/dev/null 2>&1 || skip "jq is not available to read the gateway record"
scope=$(jq -r 'if (.scope|type) == "string" then .scope else "" end' "$RECORD" 2>/dev/null) \
  || skip "the gateway record is unreadable"
unit=$(jq -r 'if (.unit|type) == "string" then .unit else "" end' "$RECORD" 2>/dev/null) \
  || skip "the gateway record is unreadable"
[ -n "$unit" ] || skip "the recorded gateway does not run under a systemd unit"
[ "$scope" = user ] || skip "the recorded gateway unit $unit is not a systemd user unit"
printf '%s\n' "$unit" | grep -Eqx '[A-Za-z0-9@._:-]+\.service' \
  || skip "the recorded gateway unit name is malformed"
command -v systemctl >/dev/null 2>&1 || skip "systemctl is not available"
systemctl --user is-active --quiet "$unit" 2>/dev/null || skip "$unit is not active"

# systemd prints ExecStart as `{ path=... ; argv[]=<argv> ; ... }`.
exec_start=$(systemctl --user show -p ExecStart --value "$unit" 2>/dev/null) || exec_start=
exec_argv=${exec_start#*"argv[]="}
exec_argv=${exec_argv%% ;*}
read -r -a exec_words <<<"$exec_argv"
hermes_gateway=0
if [ "${#exec_words[@]}" -gt 1 ] && [ "${exec_words[0]##*/}" = hermes ]; then
  for word in "${exec_words[@]:1}"; do
    [ "$word" = gateway ] && hermes_gateway=1
  done
fi
[ "$hermes_gateway" = 1 ] || skip "$unit does not run a Hermes gateway"

if err=$(systemctl --user restart "$unit" 2>&1); then
  echo "gateway: restarted $unit"
  exit 0
fi
echo "gateway: restart failed: $unit: ${err%%$'\n'*}"
exit 1
