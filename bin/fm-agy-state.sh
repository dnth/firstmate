#!/usr/bin/env bash
# fm-agy-state.sh - the agy (Antigravity CLI) lifecycle bridge for one crewmate.
#
# Usage (invoked by agy, never by hand):
#   fm-agy-state.sh <state-dir> <task-id> <busy-gen> <spawn-gen>
#
# bin/fm-spawn.sh writes state/<id>.agy-settings.json and passes it with
# `agy --settings`, which applies it for that session only and never saves it.
# Its `title` command is this script: on every agent state change agy pipes its
# session-state JSON on stdin and sets the terminal title from stdout.
# `.agent_state` is agy's own lifecycle field, so this bridge is the agy-title
# semantic writer under the busy-state contract owned by bin/fm-busy-lib.sh:
#
#   working, tool_use          -> busy (and latches the incarnation)
#   idle with task_count > 0   -> busy: agy moved a long command to a background
#                                 task and ended the model turn, but resumes the
#                                 agent by itself when the task finishes
#                                 (verified live, agy 1.5.21)
#   idle, after the latch      -> idle, plus the generation-bound turn-end
#                                 notification (bin/fm-turnend-signal.sh)
#   idle, before the latch     -> ignored: agy reports idle while it starts,
#                                 before the launch prompt opens the first turn
#   authenticating,
#   initializing, before latch -> ignored: startup, the seeded busy record stands
#   any other value            -> unknown (reviewing, error, startup states seen
#                                 after the latch, or a value agy adds later)
#
# agy runs the command for many redraws within one state, so the sidecar
# state/<id>.agy-state ("<busy-gen> <last-state> <latched>") deduplicates
# writes: only a changed state reaches bin/fm-busy-event.sh, whose --gen check
# rejects a stale incarnation. The latest conversation id is kept in
# state/<id>.agy-conversation.<busy-gen> for `agy --conversation <id>` resume.
# The script always exits 0 and prints the task id as the window title, so a
# refused or failed write never disturbs agy itself.
set -u

STATE=${1:-}
ID=${2:-}
GEN=${3:-}
SPAWN_GEN=${4:-}
printf 'fm-%s\n' "$ID"
case "$ID" in ''|*[!A-Za-z0-9._-]*) exit 0 ;; esac
case "$GEN" in ''|*[!A-Za-z0-9._-]*) exit 0 ;; esac
case "$SPAWN_GEN" in ''|*[!A-Za-z0-9._-]*) exit 0 ;; esac
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 0
command -v jq >/dev/null 2>&1 || exit 0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
payload=$(cat 2>/dev/null) || exit 0
state_json=$(jq -cs '
  if length == 1 and (.[0] | type == "object") then .[0] else {} end |
  {
    state: (.agent_state |
      if . == "working" or . == "tool_use" or . == "idle" or . == "authenticating" or . == "initializing"
      then . else "unverified" end),
    conversation: (.conversation_id |
      if type != "string" then ""
      elif test("[^A-Za-z0-9._-]") then "" else . end),
    tasks: (if has("task_count") then .task_count else 0 end |
      if type != "number" then "invalid"
      elif . < 0 or floor != . then "invalid"
      elif . == 0 then "zero" else "positive" end)
  }
' <<< "$payload" 2>/dev/null) || state_json='{}'
agent_state=$(jq -r '.state // "unverified"' <<< "$state_json")
conversation=$(jq -r '.conversation // ""' <<< "$state_json")
tasks=$(jq -r '.tasks // "invalid"' <<< "$state_json")
[ "$(fm_busy_current_gen "$STATE" "$ID")" = "$GEN" ] || exit 0
umask 077

write_private_sidecar() {
  local destination=$1 value=$2 temp
  temp=$(mktemp "$destination.tmp.XXXXXX") || return 1
  if printf '%s\n' "$value" > "$temp" && mv -f -- "$temp" "$destination"; then
    return 0
  fi
  rm -f -- "$temp"
  return 1
}

case "$conversation" in
  ''|*[!A-Za-z0-9._-]*) ;;
  *)
    conv_file="$STATE/$ID.agy-conversation.$GEN"
    if [ "$(cat "$conv_file" 2>/dev/null)" != "$conversation" ]; then
      write_private_sidecar "$conv_file" "$conversation"
    fi
    ;;
esac

sidecar="$STATE/$ID.agy-state"
side_gen='' last=none latched=0
if [ -f "$sidecar" ]; then
  read -r side_gen last latched < "$sidecar" || true
fi
if [ "$side_gen" != "$GEN" ]; then
  last=none
  latched=0
fi

case "$agent_state:$tasks" in
  *:invalid) next=unknown ;;
  working:*|tool_use:*|idle:positive)
    next=busy
    latched=1
    ;;
  idle:zero)
    [ "$latched" = 1 ] || exit 0
    next=idle
    ;;
  authenticating:*|initializing:*)
    [ "$latched" = 1 ] || exit 0
    next=unknown
    ;;
  *)
    next=unknown
    ;;
esac

[ "$next" != "$last" ] || exit 0
event=agent-state-${agent_state:-missing}
if [ "$agent_state:$tasks" = idle:positive ]; then event=agent-state-idle-background-tasks; fi
"$SCRIPT_DIR/fm-busy-event.sh" apply "$STATE" "$ID" "$next" --gen "$GEN" --source agy-title --event "$event" >/dev/null 2>&1 || exit 0
write_private_sidecar "$sidecar" "$GEN $next $latched"
if [ "$next" = idle ]; then
  "$SCRIPT_DIR/fm-turnend-signal.sh" "$STATE" "$ID" "$SPAWN_GEN" >/dev/null 2>&1 || true
fi
exit 0
