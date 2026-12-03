#!/usr/bin/env bash
# Opt-in live guard for the installed agy (Antigravity CLI) adapter signals.
#
# Run: FM_AGY_LIVE_E2E=1 tests/fm-agy-live-e2e.test.sh
# Optional: FM_AGY_LIVE_MODEL (default gemini-4-neon), FM_AGY_LIVE_EFFORT (default low).
#
# It drives the real agy in a private tmux socket with the same session-only
# settings shape bin/fm-spawn.sh writes. It checks that exact-path --settings trust suppresses the
# folder-trust dialog without touching the captain's settings.json, agy's title
# command reports working then idle so bin/fm-agy-state.sh records busy, idle,
# and the generation-bound turn end, agy's rule-framed composer reads empty to
# the shared tmux reader, and /exit stops agy and prints the conversation id the
# bridge kept for resume. It fails naming the agy version, fails when agy is
# absent, and never passes a run that checked nothing. Spends a few model
# tokens on the signed-in account.
set -u
[ "${FM_AGY_LIVE_E2E:-}" = 1 ] || { echo "skip: set FM_AGY_LIVE_E2E=1"; exit 0; }
umask 077
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
command -v agy >/dev/null 2>&1 || { echo "not ok - agy: the agy CLI is not installed" >&2; exit 1; }
for tool in tmux jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "not ok - agy: $tool is required" >&2; exit 1; }
done
VERSION=unknown
fail() { echo "not ok - agy $VERSION: $1" >&2; exit 1; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-agy-live.XXXXXX") || fail "could not create a scratch directory"
[ -n "$TMP" ] && [ -d "$TMP" ] || fail "mktemp did not return a scratch directory"
SOCK="fm-agy-live-$$"
cleanup() {
  tmux -L "$SOCK" kill-server >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

repo="$TMP/repo"
state_dir="$TMP/state"
id=agylive
mkdir -p "$repo" "$state_dir"
git -C "$repo" init -q
printf '# agy live guard\n' > "$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" -c user.name='Firstmate Live' -c user.email='live@example.invalid' commit -qm initial
repo=$(cd "$repo" && pwd -P)
state_dir=$(cd "$state_dir" && pwd -P)
captain_settings="$HOME/.gemini/antigravity-cli/settings.json"
settings_snapshot="$TMP/captain-settings.before"
if [ -e "$captain_settings" ] || [ -L "$captain_settings" ]; then
  if ! [ -f "$captain_settings" ] || ! cp -- "$captain_settings" "$settings_snapshot"; then
    fail "could not snapshot the captain's agy settings"
  fi
fi
VERSION=$(agy --version 2>/dev/null | head -1)
[ -n "$VERSION" ] || VERSION=unknown

gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state_dir" "$id") || fail "could not arm the busy-state contract"
spawn_gen=s-live
payload_log="$state_dir/title-payloads.json"
turn_end="$state_dir/$id.turn-ended.$spawn_gen"
touch "$payload_log" || fail "could not create a private callback log"
callback="$TMP/title-callback.sh"
cat > "$callback" <<'SH'
set -u
log=$1 marker=$2
shift 2
payload=$(cat)
bash "$@" <<< "$payload"
marked=false
if [ -f "$marker" ]; then marked=true; fi
jq -c --argjson marked "$marked" '{payload: ., turn_end: $marked}' <<< "$payload" >> "$log"
SH
title="bash '$callback' '$payload_log' '$turn_end' '$ROOT/bin/fm-agy-state.sh' '$state_dir' '$id' '$gen' '$spawn_gen'"
settings="$TMP/settings.json"
jq -n --arg wt "$repo" --arg title "$title" '{
  trustedWorkspaces: [$wt],
  title: {command: $title},
  showFeedbackSurvey: false,
  artifactReviewPolicy: "always-proceed"
}' > "$settings"

env -u NO_COLOR -u TMUX TERM=xterm-256color tmux -L "$SOCK" -f /dev/null \
  new-session -d -s live -x 200 -y 50 -c "$repo" || fail "could not start a private tmux session"
tmux -L "$SOCK" send-keys -t live "exec env -u CLAUDECODE -u PI_CODING_AGENT -u GROK_AGENT -u FM_PI_HARNESS agy --dangerously-skip-permissions --settings '$settings' --model '${FM_AGY_LIVE_MODEL:-gemini-4-neon}' --effort '${FM_AGY_LIVE_EFFORT:-low}' --prompt-interactive 'Reply with the two words LIVE and OK joined by a hyphen and nothing else.'" Enter

record() { cat "$state_dir/$id.busy-state" 2>/dev/null; }
saw_busy=0
for _ in $(seq 1 900); do
  rec=$(record)
  case "$rec" in *"state=busy source=agy-title"*) saw_busy=1 ;; esac
  case "$rec" in
    *"state=idle source=agy-title"*)
      if jq -es 'last | .turn_end and .payload.agent_state == "idle" and (.payload.task_count // 0) == 0' \
        "$payload_log" >/dev/null 2>&1; then break; fi
      ;;
  esac
  sleep 0.1
done
pane=$(tmux -L "$SOCK" capture-pane -p -t live -S -200 2>/dev/null)
case "$pane" in
  *'Do you trust the contents of this project?'*) fail "the folder-trust dialog appeared despite the exact-path --settings trust" ;;
esac
rec=$(record)
case "$rec" in
  *"state=idle source=agy-title"*) ;;
  *) fail "agy never reported idle through its title command (record: ${rec:-none})" ;;
esac
seq=$(printf '%s' "$rec" | sed -n 's/.* seq=\([0-9]*\) .*/\1/p')
[ "$saw_busy" = 1 ] || fail "agy never reported busy before first-turn idle (record: $rec)"
[ -f "$turn_end" ] || fail "the bridge did not publish the generation-bound turn end"
jq -es 'last | .turn_end and .payload.agent_state == "idle" and (.payload.task_count // 0) == 0' \
  "$payload_log" >/dev/null || fail "the first turn did not record a settled idle callback with its turn end"
case "$pane" in *LIVE-OK*) ;; *) fail "agy did not run the launch prompt as its first turn" ;; esac

socket_path=$(tmux -L "$SOCK" display-message -p -t live '#{socket_path}') || fail "could not resolve the live tmux socket"
[ -n "$socket_path" ] || fail "tmux returned an empty socket path"
composer=$(
  TMUX="$socket_path,0,0"
  export TMUX
  # shellcheck source=bin/fm-tmux-lib.sh
  . "$ROOT/bin/fm-tmux-lib.sh"
  fm_tmux_composer_state live:0 agy
)
[ "$composer" = empty ] || fail "agy's idle composer read '$composer' instead of empty"

# Second turn: agy runs a long command as a background task and ends the model
# turn while it runs, then resumes by itself. The record must stay busy until
# the reply exists; the record is read before the pane, so an idle record with
# no reply yet on the later capture is a real early idle.
first_seq=$seq
first_payloads=$(jq -s 'length' "$payload_log") || fail "could not read the first turn's title payloads"
rm -- "$turn_end" || fail "could not clear the first turn's marker before steering"
tmux -L "$SOCK" send-keys -t live -l 'Run the shell command sleep 40, wait for it to finish, then reply with the two words BACKGROUND and DONE joined by a hyphen and nothing else.'
sleep 0.5
tmux -L "$SOCK" send-keys -t live Enter
background_busy_seq=0
replied=0
for _ in $(seq 1 240); do
  vendor_state=$(jq -rs --argjson first "$first_payloads" '
    .[$first:] | last | .payload | if .agent_state == "idle" and (.task_count // 0) > 0
    then "background-idle" else empty end
  ' "$payload_log" 2>/dev/null)
  rec=$(record)
  pane=$(tmux -L "$SOCK" capture-pane -p -t live -S -60 2>/dev/null)
  case "$pane" in *BACKGROUND-DONE*) replied=1; break ;; esac
  seq=$(printf '%s' "$rec" | sed -n 's/.* seq=\([0-9]*\) .*/\1/p')
  if [ "$vendor_state" = background-idle ]; then
    case "$rec" in
      *"state=busy source=agy-title"*)
        if [ "${seq:-0}" -gt "$first_seq" ]; then background_busy_seq=$seq; fi
        ;;
    esac
  fi
  case "$rec" in
    *"state=idle source=agy-title"*)
      [ "${seq:-0}" -le "$first_seq" ] || fail "the record went idle while agy's own background command still ran (record: $rec)"
      ;;
  esac
  sleep 0.5
done
[ "$replied" = 1 ] || fail "agy never replied after its background command"
[ "$background_busy_seq" -gt "$first_seq" ] || fail "agy did not report raw idle with a background task while a fresh busy record was active"
for _ in $(seq 1 20); do
  rec=$(record)
  seq=$(printf '%s' "$rec" | sed -n 's/.* seq=\([0-9]*\) .*/\1/p')
  case "$rec" in
    *"state=idle source=agy-title"*)
      if [ "${seq:-0}" -gt "$background_busy_seq" ] && [ -f "$turn_end" ] \
         && jq -es --argjson first "$first_payloads" '.[$first:] | last | .turn_end' "$payload_log" >/dev/null 2>&1; then
        break
      fi
      ;;
  esac
  sleep 0.5
done
case "$rec" in
  *"state=idle source=agy-title"*) ;;
  *) fail "agy did not settle idle after its background command finished (record: $rec)" ;;
esac
[ "${seq:-0}" -gt "$background_busy_seq" ] || fail "agy did not publish a newer idle record after its background command"
[ -f "$turn_end" ] || fail "agy did not publish a fresh generation-bound turn end for the second turn"
jq -es --argjson first "$first_payloads" '
  def settled: .payload.agent_state == "idle" and (.payload.task_count // 0) == 0;
  .[$first:] | all(.[]; (.turn_end | not) or settled)
' "$payload_log" >/dev/null || fail "agy published a turn end before settled idle"
jq -es --argjson first "$first_payloads" '
  .[$first:] | last | .turn_end and .payload.agent_state == "idle" and (.payload.task_count // 0) == 0
' "$payload_log" >/dev/null || fail "agy did not publish a turn end on the final settled idle callback"

tmux -L "$SOCK" set-option -w -t live remain-on-exit on || fail "could not retain agy's exit output"
tmux -L "$SOCK" send-keys -t live -l '/exit'
sleep 1
tmux -L "$SOCK" send-keys -t live Enter
exited=0
for _ in $(seq 1 30); do
  if [ "$(tmux -L "$SOCK" display-message -p -t live '#{pane_dead}')" = 1 ]; then exited=1; break; fi
  sleep 0.5
done
[ "$exited" = 1 ] || fail "/exit did not stop agy"
if [ -f "$settings_snapshot" ]; then
  if ! [ -f "$captain_settings" ] || ! cmp -s "$settings_snapshot" "$captain_settings"; then
    fail "the captain's agy settings changed or disappeared"
  fi
elif [ -e "$captain_settings" ] || [ -L "$captain_settings" ]; then
  fail "agy created a settings file that was absent before launch"
fi
conversation=$(cat "$state_dir/$id.agy-conversation.$gen" 2>/dev/null) || fail "the bridge kept no conversation id for generation $gen"
[ -n "$conversation" ] || fail "the bridge kept an empty conversation id"
pane=$(tmux -L "$SOCK" capture-pane -p -t live -S -60) || fail "could not read agy's exit output"
printed=$(printf '%s\n' "$pane" | sed -n 's/^[[:space:]]*agy --conversation=\([A-Za-z0-9._-][A-Za-z0-9._-]*\)[[:space:]]*$/\1/p' | tail -1)
[ "$printed" = "$conversation" ] || fail "agy's exit conversation did not match the retained pointer"

echo "ok - agy $VERSION: session trust, title-command busy/idle and turn end, background-task busy, framed composer, and /exit conversation matched the retained pointer"
