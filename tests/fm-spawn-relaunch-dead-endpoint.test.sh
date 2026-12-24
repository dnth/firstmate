#!/usr/bin/env bash
# tests/fm-spawn-relaunch-dead-endpoint.test.sh
# Regression tests for the proven-gone relaunch endpoint recovery in
# bin/fm-spawn.sh and bin/fm-control.sh (2026-09-17 incident on
# ic-prod-outage-astra-fix): when the recorded endpoint is authoritatively
# absent, relaunch must skip the impossible live-pane cwd proof and recreate
# the endpoint inside the recorded worktree - but only while the task still owns
# that worktree through a durable fm-<id> Treehouse lease; a slot-owner claim
# alone is insufficient.
#
# These tests exercise the real executables through their public interfaces:
# bin/fm-spawn.sh <id> --relaunch and bin/fm-control.sh <id> relaunch, against
# stateful fake backend CLIs (tmux, herdr, zellij, cmux) plus the fake-omp/bun
# launch plumbing pattern from tests/fm-omp-relaunch-guard.test.sh. No real
# terminal server or agent is required.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
CONTROL="$ROOT/bin/fm-control.sh"
TMP_ROOT=$(fm_test_tmproot fm-relaunch-dead-endpoint)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by backend adapters)"; exit 0; }

# --- fake backend CLIs -------------------------------------------------------

make_fakebin() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb
  fb=$(fm_fakebin "$dir/fake")

  # --- stateful tmux ---------------------------------------------------------
  # State dir $FM_FAKE_TMUX_STATE holds <session>.windows files, one
  # "id<TAB>name<TAB>cwd<TAB>comm" line per window. A present-but-empty file
  # is a live session with no windows; an absent file is a dead session.
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
STATE="${FM_FAKE_TMUX_STATE:?}"
LOG="${FM_FAKE_TMUX_LOG:-/dev/null}"
{ printf 'tmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$LOG"

winfile() { printf '%s/%s.windows' "$STATE" "$1"; }
resolve() {  # <ses:name|@id> -> prints "ses<TAB>id<TAB>name<TAB>cwd<TAB>comm"
  local t=$1 ses name f line
  case "$t" in
    @*)
      for f in "$STATE"/*.windows; do
        [ -e "$f" ] || continue
        line=$(awk -F '\t' -v id="$t" '$1 == id {print; exit}' "$f")
        if [ -n "$line" ]; then
          ses=${f##*/}; ses=${ses%.windows}
          printf '%s\t%s\n' "$ses" "$line"
          return 0
        fi
      done
      return 1
      ;;
    *:*)
      ses=${t%%:*}; name=${t#*:}
      f=$(winfile "$ses")
      [ -f "$f" ] || return 1
      line=$(awk -F '\t' -v n="$name" '$2 == n {print; exit}' "$f")
      [ -n "$line" ] || return 1
      printf '%s\t%s\n' "$ses" "$line"
      ;;
    *) return 1 ;;
  esac
}
mark_comm() {  # <ses> <id> <comm>: rewrite a window's comm field in place
  local f tmp
  f=$(winfile "$1")
  [ -f "$f" ] || return 0
  tmp="$f.tmp.$$"
  awk -F '\t' -v id="$2" -v c="$3" 'BEGIN{OFS="\t"} $1 == id {$4 = c} {print}' "$f" > "$tmp" && mv "$tmp" "$f"
}
omp_doorbell_emulate() {  # <stem>: mirror the generated extension's handshake
  [ -f "$1.omp-ext.ts" ] || return 0
  : > "$1.omp-doorbell-ready"
}
touch_omp_acks() {  # after a launch literal landed, ack the OMP harness
  grep -Fq 'FM_OMP_HARNESS=omp' "$FM_FAKE_LAUNCH_LOG" 2>/dev/null || return 0
  for extension in "${FM_FAKE_OMP_ACK_DIR:-/nonexistent}"/*.omp-ext.ts; do
    [ -e "$extension" ] || continue
    omp_doorbell_emulate "${extension%.omp-ext.ts}"
  done
  if [ -n "${FM_FAKE_OMP_ACK:-}" ]; then
    while IFS= read -r ack; do
      [ -z "$ack" ] && continue
      : > "$ack"
      case "$ack" in *.omp-started) omp_doorbell_emulate "${ack%.omp-started}" ;; esac
    done <<EOF
$FM_FAKE_OMP_ACK
EOF
  fi
}

cmd=${1:-}
case "$cmd" in
  list-windows)
    ses=""
    prev=""
    for a in "$@"; do [ "$prev" = "-t" ] && ses=$a; prev=$a; done
    f=$(winfile "$ses")
    if [ ! -f "$f" ]; then
      printf "can't find session: %s\n" "$ses" >&2
      exit 1
    fi
    awk -F '\t' '{print $2}' "$f"
    exit 0 ;;
  has-session)
    ses=""
    prev=""
    for a in "$@"; do [ "$prev" = "-t" ] && ses=$a; prev=$a; done
    [ -f "$(winfile "$ses")" ]
    exit $? ;;
  new-session)
    ses=""
    prev=""
    for a in "$@"; do [ "$prev" = "-s" ] && ses=$a; prev=$a; done
    [ -n "$ses" ] || exit 1
    : > "$(winfile "$ses")"
    exit 0 ;;
  new-window)
    ses="" name="" cwd=""
    prev=""
    for a in "$@"; do
      case "$prev" in
        -t) ses=${a%%:*} ;;
        -n) name=$a ;;
        -c) cwd=$a ;;
      esac
      prev=$a
    done
    f=$(winfile "$ses")
    if [ ! -f "$f" ]; then
      printf "can't find session: %s\n" "$ses" >&2
      exit 1
    fi
    n=$(( $(awk 'END{print NR}' "$f" 2>/dev/null || echo 0) + 1 ))
    wid="@$n"
    printf '%s\t%s\t%s\t%s\n' "$wid" "$name" "$cwd" "bash" >> "$f"
    printf '%s\n' "$wid"
    exit 0 ;;
  display-message)
    target="" fmt=""
    prev=""
    for a in "$@"; do
      [ "$prev" = "-t" ] && target=$a
      fmt=$a
      prev=$a
    done
    if [ -z "$target" ]; then
      printf 'firstmate\n'
      exit 0
    fi
    line=$(resolve "$target") || exit 1
    wid=$(printf '%s' "$line" | awk -F '\t' '{print $2}')
    wname=$(printf '%s' "$line" | awk -F '\t' '{print $3}')
    wcwd=$(printf '%s' "$line" | awk -F '\t' '{print $4}')
    wcomm=$(printf '%s' "$line" | awk -F '\t' '{print $5}')
    case "$fmt" in
      '#{pane_current_path}') printf '%s\n' "$wcwd" ;;
      '#{pane_current_command}') printf '%s\n' "$wcomm" ;;
      '#{pane_pid}') printf '4242\n' ;;
      '#{pane_id}') printf '%%%s\n' "${wid#@}" ;;
      '#{window_id}') printf '%s\n' "$wid" ;;
      *) printf '%s\n' "$wname" ;;
    esac
    exit 0 ;;
  send-keys)
    target=""
    prev=""
    # Honor the prove-execution probe so recreated panes proceed: a ready
    # pane runs it (marker file appears).
    for a in "$@"; do
      case "$a" in
        touch\ */.fm-launch-probe.*)
          marker=${a#touch }
          marker=${marker#\'}
          marker=${marker%\'}
          : > "$marker"
          ;;
      esac
    done
    for a in "$@"; do [ "$prev" = "-t" ] && target=$a; prev=$a; done
    line=$(resolve "$target") || exit 1
    ses=${line%%	*}
    wid=$(printf '%s' "$line" | awk -F '\t' '{print $2}')
    if [ "${FM_TEST_CLOSE_ON_EXIT:-0}" = 1 ]; then
      case "${!#}" in
        /exit)
          : > "$STATE/$ses.exit-typed"
          exit 0
          ;;
        Enter)
          if [ -f "$STATE/$ses.exit-typed" ]; then
            : > "$(winfile "$ses")"
            exit 0
          fi
          ;;
      esac
    fi
    if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
      for a in "$@"; do
        case "$a" in
          -*|"$target") ;;
          *.fm-launch-*)
            printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG"
            script=${a#/bin/bash }
            marker=$script
            marker=${marker#\'}
            script=${marker%\'}
            [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_LAUNCH_LOG"
            ;;
          *) printf '%s\n' "$a" >> "$FM_FAKE_LAUNCH_LOG" ;;
        esac
      done
      touch_omp_acks
    fi
    # A delivered line means the pane's agent is now running.
    mark_comm "$ses" "$wid" "codex"
    exit 0 ;;
  kill-window|kill-session|set-window-option|run-shell) exit 0 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$fb/tmux"

  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"-o tpgid="*) printf '4242\n' ;;
  *"-o comm="*) printf 'bash\n' ;;
  *"-o args="*) printf 'bash\n' ;;
  *"-o stat="*) printf 'Ss\n' ;;
  *"pid=,pgid=,ppid=") printf '4242 4242 1\n' ;;
  *"pid=,ppid=") printf '4242 1\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb/ps"

  cat > "$fb/treehouse" <<'SH'
#!/usr/bin/env bash
set -u
exit 0
SH
  chmod +x "$fb/treehouse"

  cat > "$fb/bun" <<'SH'
#!/usr/bin/env bash
set -u
script=$1
shift
exec bash "$script" "$@"
SH
  chmod +x "$fb/bun"

  cat > "$fb/omp" <<'SH'
#!/usr/bin/env bun
set -u
case "${1:-}" in
  --help)
    printf '%s\n' '--model=<value>' '--thinking=<value>' '--auto-approve' '--session-dir=<value>' '-e, --extension=<value>' '-r, --resume=<value>' '--prewalk native-switch' '--prewalk-into=<value>' '--config=<value>' '--no-prewalk'
    ;;
  --version) printf 'omp/18.1.14\n' ;;
  config)
    printf '{"key":"prewalk.enabled","value":%s,"type":"boolean"}\n' "${FM_FAKE_OMP_PREWALK_ENABLED:-false}"
    ;;
  models)
    printf '%s\n' '{"models":[{"provider":"openai-codex","id":"gpt-5.6-luna","selector":"openai-codex/gpt-5.6-luna","thinking":["low","medium","high","xhigh","max"]}]}'
    ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$fb/omp"

  # --- stateful herdr --------------------------------------------------------
  # $FM_FAKE_HERDR_STATE is one JSON document:
  # {"server_running":bool,"next":N,"workspaces":[...],"tabs":[...]}
  # Each tab: {tab_id,label,workspace_id,pane_id,cwd,busy}. A stopped server
  # makes every pane/workspace read uninterpretable; `herdr <ses> server`
  # flips it back on. A tab with busy=true reports a non-shell foreground.
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
STATE="${FM_FAKE_HERDR_STATE:?}"
LOG="${FM_FAKE_HERDR_LOG:-/dev/null}"
{ printf 'herdr'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$LOG"

jq_state() { jq "$@" "$STATE"; }
save() { local tmp="$STATE.tmp.$$"; cat > "$tmp" && mv "$tmp" "$STATE"; }
running() { [ "$(jq_state -r '.server_running')" = "true" ]; }
touch_omp_acks() {  # after a launch line landed, ack the OMP harness
  grep -Fq 'FM_OMP_HARNESS=omp' "$FM_FAKE_LAUNCH_LOG" 2>/dev/null || return 0
  for extension in "${FM_FAKE_OMP_ACK_DIR:-/nonexistent}"/*.omp-ext.ts; do
    [ -e "$extension" ] || continue
    : > "${extension%.omp-ext.ts}.omp-doorbell-ready"
  done
  if [ -n "${FM_FAKE_OMP_ACK:-}" ]; then
    while IFS= read -r ack; do
      [ -z "$ack" ] && continue
      : > "$ack"
      case "$ack" in *.omp-started) : > "${ack%.omp-started}.omp-doorbell-ready" ;; esac
    done <<EOF
$FM_FAKE_OMP_ACK
EOF
  fi
}

args=("$@")
ws=""; label=""; cwd=""; pane=""
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    --workspace) ws=${args[$((i+1))]:-} ;;
    --label) label=${args[$((i+1))]:-} ;;
    --cwd) cwd=${args[$((i+1))]:-} ;;
    --pane) pane=${args[$((i+1))]:-} ;;
  esac
done

cmd=${1:-}; sub=${2:-}
case "$cmd" in
  status)
    printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":%s}}\n' "$(jq_state -r '.server_running')"
    ;;
  server)
    jq_state '.server_running = true' | save
    ;;
  workspace)
    case "$sub" in
      list)
        running && jq_state '{result:{workspaces:[.workspaces[]|{workspace_id,label}]}}' \
          || printf '{"error":{"code":"server_not_running"}}\n'
        ;;
      create)
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        n=$(jq_state -r '.next'); wsid="w$n"; dn=$((n + 1))
        jq_state --arg wsid "$wsid" --arg wlabel "$label" --arg wcwd "$cwd" \
          --arg tabid "$wsid:t$dn" --arg paneid "$wsid:p$dn" \
          '.workspaces += [{workspace_id:$wsid, label:$wlabel}]
           | .tabs += [{tab_id:$tabid, label:"1", workspace_id:$wsid, pane_id:$paneid, cwd:$wcwd}]
           | .next = (.next + 2)' | save
        printf '{"result":{"workspace":{"workspace_id":"%s","label":"%s"},"tab":{"tab_id":"%s"},"root_pane":{"pane_id":"%s"}}}\n' \
          "$wsid" "$label" "$wsid:t$dn" "$wsid:p$dn"
        ;;
    esac
    ;;
  tab)
    case "$sub" in
      list)
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        jq_state --arg w "$ws" '{result:{tabs:[.tabs[]|select(.workspace_id==$w)|{tab_id,label,workspace_id,pane_id}]}}'
        ;;
      create)
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        n=$(jq_state -r '.next'); tabid="$ws:t$n"; paneid="$ws:p$n"
        jq_state --arg w "$ws" --arg wlabel "$label" --arg wcwd "$cwd" --arg tabid "$tabid" --arg paneid "$paneid" \
          '.tabs += [{tab_id:$tabid, label:$wlabel, workspace_id:$w, pane_id:$paneid, cwd:$wcwd}]
           | .next = (.next + 1)' | save
        printf '{"result":{"tab":{"tab_id":"%s"},"root_pane":{"pane_id":"%s"}}}\n' "$tabid" "$paneid"
        ;;
      close)
        jq_state --arg t "${3:-}" '.tabs |= [.[]|select(.tab_id != $t)]' | save
        ;;
    esac
    ;;
  pane)
    case "$sub" in
      list)
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        jq_state --arg w "$ws" '{result:{panes:[.tabs[]|select(.workspace_id==$w)|{pane_id,tab_id}]}}'
        ;;
      get)
        p=${3:-}
        running || { printf '{"error":{"code":"server_not_running","message":"session server is not running"}}\n'; exit 0; }
        if jq_state -e --arg p "$p" '.tabs[] | select(.pane_id == $p)' >/dev/null 2>&1; then
          pcwd=$(jq_state -r --arg p "$p" '.tabs[] | select(.pane_id == $p) | .cwd')
          printf '{"result":{"pane":{"pane_id":"%s","foreground_cwd":"%s","foreground_pid":4242}}}\n' "$p" "$pcwd"
        else
          printf '{"error":{"code":"pane_not_found"}}\n'
        fi
        ;;
      process-info)
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        if ! jq_state -e --arg p "$pane" '.tabs[] | select(.pane_id == $p)' >/dev/null 2>&1; then
          printf '{"error":{"code":"pane_not_found"}}\n'
        elif [ "$(jq_state -r --arg p "$pane" '.tabs[] | select(.pane_id == $p) | .busy // false')" = "true" ]; then
          printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_process_group_id":5555,"foreground_processes":[{"pid":5555,"name":"codex","argv0":"codex"}]}}}\n' "$pane"
        else
          printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_process_group_id":4242,"foreground_processes":[{"pid":4242,"name":"bash","argv0":"-bash"}]}}}\n' "$pane"
        fi
        ;;
      run)
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        p=${3:-}; text=${4:-}
        case "$text" in
          touch\ */.fm-launch-probe.*)
            marker=${text#touch }
            marker=${marker#\'}
            marker=${marker%\'}
            : > "$marker"
            ;;
        esac
        if [ -n "${FM_FAKE_LAUNCH_LOG:-}" ]; then
          case "$text" in
            *.fm-launch-*)
              printf '%s\n' "$text" >> "$FM_FAKE_LAUNCH_LOG"
              script=${text#/bin/bash }
              marker=$script
              marker=${marker#\'}
              script=${marker%\'}
              [ ! -f "$script" ] || printf '%s\n' "$(cat "$script")" >> "$FM_FAKE_LAUNCH_LOG"
              ;;
            *) printf '%s\n' "$text" >> "$FM_FAKE_LAUNCH_LOG" ;;
          esac
          touch_omp_acks
        fi
        case "$text" in
          "cd -- "*)
            dest=${text#"cd -- "}
            dest=${dest#\'}; dest=${dest%\'}
            jq_state --arg p "$p" --arg d "$dest" \
              '(.tabs[] | select(.pane_id == $p)).cwd = $d' | save
            ;;
        esac
        ;;
      send-text|send-keys|close)
        [ "$sub" = "close" ] && jq_state --arg p "${3:-}" '.tabs |= [.[]|select(.pane_id != $p)]' | save || true
        ;;
      report-metadata)
        # The display-label publish. FM_FAKE_HERDR_REPORT_METADATA_FAIL models
        # an installed Herdr with no report-metadata subcommand: refuse the
        # call the way the real CLI does and exit non-zero.
        [ -z "${FM_FAKE_HERDR_REPORT_METADATA_FAIL:-}" ] || {
          printf 'error: unrecognized subcommand report-metadata\n' >&2
          exit 2
        }
        ;;
    esac
    ;;
  agent)
    case "$sub" in
      get)
        p=${3:-}
        running || { printf '{"error":{"code":"server_not_running"}}\n'; exit 0; }
        jq_state -c --arg p "$p" '
          if .agent_status[$p] then
            {result:{agent:{agent:.agent_name[$p],agent_status:.agent_status[$p]}}}
          else
            {error:{code:"agent_not_found",message:"agent target \($p) not found"}}
          end'
        ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"

  # --- stateful zellij -------------------------------------------------------
  # $FM_FAKE_ZELLIJ_STATE holds: sessions (one name per line), <ses>.tabs
  # ("tab_id|name|active"), <ses>.panes ("pane_id|tab_id|is_plugin").
  cat > "$fb/zellij" <<'SH'
#!/usr/bin/env bash
set -u
STATE="${FM_FAKE_ZELLIJ_STATE:?}"
LOG="${FM_FAKE_ZELLIJ_LOG:-/dev/null}"
{ printf 'zellij'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$LOG"

ses=""
prev=""
for a in "$@"; do [ "$prev" = "--session" ] && ses=$a; prev=$a; done
[ -n "$ses" ] || ses="${ZELLIJ_SESSION_NAME:-}"

case "${1:-}" in
  --version) printf 'zellij 0.44.0\n'; exit 0 ;;
  list-sessions) cat "$STATE/sessions" 2>/dev/null; exit 0 ;;
  attach)
    name=""
    prev=""
    for a in "$@"; do [ "$prev" = "-b" ] && name=$a; prev=$a; done
    [ -n "$name" ] || name=$ses
    grep -qxF "$name" "$STATE/sessions" 2>/dev/null || printf '%s\n' "$name" >> "$STATE/sessions"
    : > "$STATE/$name.tabs"; : > "$STATE/$name.panes"
    exit 0 ;;
esac

if [ "${1:-}" = "--session" ]; then shift 2; fi
if [ "${1:-}" = "action" ]; then
  act=${2:-}
  case "$act" in
    list-tabs)
      if [ -f "$STATE/$ses.tabs" ]; then
        awk -F '|' 'BEGIN{printf "["; first=1} {if(!first)printf ","; first=0; printf "{\"tab_id\":%s,\"name\":\"%s\",\"active\":%s}", $1, $2, ($3=="true"?"true":"false")} END{print "]"}' "$STATE/$ses.tabs"
      else
        printf '[]\n'
      fi
      ;;
    list-panes)
      if [ -f "$STATE/$ses.panes" ]; then
        awk -F '|' 'BEGIN{printf "["; first=1} {if(!first)printf ","; first=0; printf "{\"id\":%s,\"tab_id\":%s,\"is_plugin\":%s}", $1, $2, $3} END{print "]"}' "$STATE/$ses.panes"
      else
        printf '[]\n'
      fi
      ;;
    new-tab)
      name=""; cwd=""
      prev=""
      for a in "$@"; do
        case "$prev" in --name) name=$a ;; --cwd) cwd=$a ;; esac
        prev=$a
      done
      tid=$(( $(wc -l < "$STATE/$ses.tabs" 2>/dev/null || echo 0) + 1 ))
      pid=$(( 100 + tid ))
      printf '%s|%s|false\n' "$tid" "$name" >> "$STATE/$ses.tabs"
      printf '%s|%s|false\n' "$pid" "$tid" >> "$STATE/$ses.panes"
      printf '%s\n' "$tid"
      ;;
    go-to-tab-by-id|paste|send-keys|close-tab|close-pane)
      for a in "$@"; do
        case "$a" in
          touch\ */.fm-launch-probe.*)
            marker=${a#touch }
            marker=${marker#\'}
            marker=${marker%\'}
            : > "$marker"
            ;;
        esac
      done
      : ;;
    *) : ;;
  esac
  case "${act:-}" in
    dump-screen) printf '%s\n' "${FM_FAKE_PANE_TAIL:-}" ;;
  esac
fi
exit 0
SH
  chmod +x "$fb/zellij"

  # --- stateful cmux ---------------------------------------------------------
  # $FM_FAKE_CMUX_STATE holds workspaces.json ({"workspaces":[{id,title,cwd}]})
  # and <wsid>.panes ({"panes":[{selected_surface_id,surface_ids}]}).
  cat > "$fb/cmux" <<'SH'
#!/usr/bin/env bash
set -u
STATE="${FM_FAKE_CMUX_STATE:?}"
LOG="${FM_FAKE_CMUX_LOG:-/dev/null}"
{ printf 'cmux'; for a in "$@"; do printf '\x1f%s' "$a"; done; printf '\n'; } >> "$LOG"

cmd=${1:-}
case "$cmd" in
  version) printf 'cmux 0.64.17 (97) [abcdef1]\n'; exit 0 ;;
  ping) printf 'PONG\n'; exit 0 ;;
  workspace)
    case "${2:-}" in
      list) cat "$STATE/workspaces.json" ;;
    esac
    exit 0 ;;
  new-workspace)
    name=""; cwd=""
    prev=""
    for a in "$@"; do
      case "$prev" in --name) name=$a ;; --cwd) cwd=$a ;; esac
      prev=$a
    done
    n=$(( $(jq '.workspaces | length' "$STATE/workspaces.json" 2>/dev/null || echo 0) + 1 ))
    wsid=$(printf 'ws-%04d' "$n")
    sfid=$(printf 'sf-%04d' "$n")
    tmp="$STATE/workspaces.json.tmp.$$"
    jq --arg id "$wsid" --arg t "$name" --arg c "$cwd" \
      '.workspaces += [{id:$id, title:$t, cwd:$c}]' "$STATE/workspaces.json" > "$tmp" && mv "$tmp" "$STATE/workspaces.json"
    printf '{"panes":[{"selected_surface_id":"%s","surface_ids":["%s"]}]}' "$sfid" "$sfid" > "$STATE/$wsid.panes"
    printf '{"id":"%s"}\n' "$wsid"
    exit 0 ;;
  list-panes)
    ws=""
    prev=""
    for a in "$@"; do [ "$prev" = "--workspace" ] && ws=$a; prev=$a; done
    if [ -f "$STATE/$ws.panes" ]; then cat "$STATE/$ws.panes"; else printf '{"panes":[]}\n'; fi
    exit 0 ;;
  send|send-key)
      for a in "$@"; do
        case "$a" in
          touch\ */.fm-launch-probe.*)
            marker=${a#touch }
            marker=${marker#\'}
            marker=${marker%\'}
            : > "$marker"
            ;;
        esac
      done
      exit 0 ;;
  read-screen) printf '{"text":%s}\n' "$(printf '%s' "${FM_FAKE_PANE_TAIL:-}" | jq -Rs .)" ;;
esac
exit 0
SH
  chmod +x "$fb/cmux"

  # --- orca -------------------------------------------------------------------
  # Orca relaunch stays refused by design; the fake only needs to satisfy the
  # runtime check that precedes that refusal.
  cat > "$fb/orca" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  "status --json") printf '{"result":{"runtime":{"reachable":true,"state":"ready"}}}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb/orca"

  printf '%s\n' "$fb"
}

# --- fixture helpers ---------------------------------------------------------

# make_case <name> <id> [pool|flat|missing] -> echoes
#   case_dir|home|proj|wt|fakebin|launchlog|slot_dir
# `pool` lays the worktree out as <case>/pool/17/proj with a
# treehouse-state.json; `flat` keeps the worktree outside any pool (the
# "cannot prove ownership" shape); `missing` points metadata at a worktree
# that does not exist.
make_case() {
  local name=$1 id=$2 shape=${3:-pool}
  local case_dir home proj wt fakebin launchlog slot_dir
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/pool/17/proj"
  slot_dir="$case_dir/pool/17"
  launchlog="$case_dir/launch.log"
  fakebin=$(make_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config" \
    "$case_dir/fake/tmux-state" "$case_dir/fake/zellij-state" "$case_dir/fake/cmux-state"
  printf '{"server_running":false,"next":1,"workspaces":[],"tabs":[],"agent_status":{}}\n' \
    > "$case_dir/fake/herdr-state.json"
  printf '{"workspaces":[]}\n' > "$case_dir/fake/cmux-state/workspaces.json"
  printf 'omp\n' > "$home/config/crew-harness"
  mkdir -p "$home/data/$id"
  printf 'Delivery contract: mode=no-mistakes\nrelaunch brief for %s\n' "$id" > "$home/data/$id/brief.md"
  touch "$home/state/.last-watcher-beat"
  case "$shape" in
    pool)
      mkdir -p "$case_dir/pool"
      fm_git_worktree "$proj" "$wt" "wt-$name"
      ;;
    flat)
      wt="$case_dir/wt"
      fm_git_worktree "$proj" "$wt" "wt-$name"
      ;;
    missing)
      fm_git_worktree "$proj" "$case_dir/real-wt" "wt-$name"
      wt="$case_dir/gone-wt"
      ;;
  esac
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog|$slot_dir"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG SLOT_DIR <<EOF
$1
EOF
}

# write_pool_state <case_dir> <wt> <holder-or-empty>: the durable
# treehouse-state.json a `treehouse get --lease` acquisition leaves behind.
# An empty holder records an unleased slot.
write_pool_state() {
  local case_dir=$1 wt=$2 holder=${3:-}
  local wt_real
  wt_real=$(cd "$wt" 2>/dev/null && pwd -P)
  if [ -n "$holder" ]; then
    jq -n --arg p "$wt_real" --arg h "$holder" \
      '{worktrees:[{name:"17", path:$p, created_at:"2026-09-17T12:53:36+08:00", leased:true, lease_id:"c300c30567691b53fee1558601cfc49f", lease_holder:$h, leased_at:"2026-09-17T12:53:36+08:00"}]}' \
      > "$case_dir/pool/treehouse-state.json"
  else
    jq -n --arg p "$wt_real" \
      '{worktrees:[{name:"17", path:$p, created_at:"2026-09-17T12:53:36+08:00", leased:false}]}' \
      > "$case_dir/pool/treehouse-state.json"
  fi
}

# write_slot_marker <slot_dir> <id> <home>: the firstmate interactive-spawn
# ownership claim a live spawn leaves at the pool slot root.
write_slot_marker() {
  printf 'task=%s\nhome=%s\n' "$2" "$3" > "$1/.fm-slot-owner"
}

# write_meta <file> <id> <backend> <wt> <proj> [harness]
write_meta() {
  local file=$1 id=$2 backend=$3 wt=$4 proj=$5 harness=${6:-omp}
  local omp_bin bun
  omp_bin=$(cd "$FAKEBIN_DIR" && pwd -P)/omp
  bun=$(cd "$FAKEBIN_DIR" && pwd -P)/bun
  {
    printf 'endpoint_task_id=%s\n' "$id"
    printf 'worktree=%s\n' "$wt"
    printf 'project=%s\n' "$proj"
    printf 'harness=%s\n' "$harness"
    printf 'kind=ship\n'
    printf 'mode=no-mistakes\n'
    printf 'yolo=off\n'
    printf 'tasktmp=\n'
    printf 'model=openai-codex/gpt-5.6-luna\n'
    printf 'effort=high\n'
    printf 'spawn_gen=gen1\n'
    [ "$harness" != omp ] || {
      printf 'omp_bin=%s\n' "$omp_bin"
      printf 'omp_bun=%s\n' "$bun"
    }
    case "$backend" in
      tmux)
        printf 'window=ses-%s:fm-%s\n' "$id" "$id"
        printf 'backend=tmux\n'
        ;;
      herdr)
        printf 'window=ses-%s:w99:p99\n' "$id"
        printf 'backend=herdr\n'
        printf 'herdr_session=ses-%s\n' "$id"
        printf 'herdr_workspace_id=w99\n'
        printf 'herdr_tab_id=w99:t99\n'
        printf 'herdr_pane_id=w99:p99\n'
        ;;
      zellij)
        printf 'window=ses-%s:9\n' "$id"
        printf 'backend=zellij\n'
        printf 'zellij_session=ses-%s\n' "$id"
        printf 'zellij_tab_id=3\n'
        printf 'zellij_pane_id=9\n'
        ;;
      cmux)
        printf 'window=ws-old:sf-old\n'
        printf 'backend=cmux\n'
        printf 'cmux_workspace_id=ws-old\n'
        printf 'cmux_surface_id=sf-old\n'
        ;;
      orca)
        printf 'window=fm-%s\n' "$id"
        printf 'backend=orca\n'
        printf 'terminal=orca-term-1\n'
        printf 'orca_worktree_id=orca-wt-1\n'
        ;;
    esac
  } > "$file"
}

# create_prior_artifacts: the prior incarnation's durable runtime files the
# launch transaction cleans up or consumes.
create_prior_artifacts() {
  local state=$1 id=$2
  : > "$state/$id.status"
  : > "$state/$id.omp-ext.ts"
  : > "$state/$id.omp-ready"
  : > "$state/$id.omp-started"
  : > "$state/$id.omp-doorbell-ready"
  mkdir -p "$state/$id.omp-doorbell-ready.requests"
}

case_id() {
  printf 'rel-de-%s-%s' "$1" "$$"
}

# scoped_task_title <backend> <id>: the adapter's home-scoped endpoint label.
scoped_task_title() {
  local backend=$1 id=$2
  FM_HOME=$HOME_DIR bash -c '
    . "$0/bin/fm-backend.sh"
    case "$1" in
      zellij) fm_backend_source zellij; fm_backend_zellij_scoped_title "fm-$2" ;;
      cmux) fm_backend_source cmux; fm_backend_cmux_scoped_title "fm-$2" ;;
    esac
  ' "$ROOT" "$backend" "$id"
}

# spawn_env <case_dir> <home> <id> <command...>: the shared environment
# prefix for both entry paths. Ambient backend env is scrubbed so a leaked
# HERDR_PANE_ID or ZELLIJ_SESSION_NAME cannot masquerade as launcher ancestry.
spawn_env() {
  local case_dir=$1 home=$2 id=$3
  shift 3
  env -u HERDR_PANE_ID -u HERDR_SESSION -u HERDR_WORKSPACE_ID -u HERDR_TAB_ID \
    -u HERDR_ENV -u HERDR_SOCKET_PATH -u ZELLIJ_SESSION_NAME -u ZELLIJ \
    FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 TMUX='fake,1,0' \
    FM_FAKE_TMUX_STATE="$case_dir/fake/tmux-state" \
    FM_FAKE_TMUX_LOG="$case_dir/fake/tmux.log" \
    FM_FAKE_HERDR_STATE="$case_dir/fake/herdr-state.json" \
    FM_FAKE_HERDR_LOG="$case_dir/fake/herdr.log" \
    FM_FAKE_ZELLIJ_STATE="$case_dir/fake/zellij-state" \
    FM_FAKE_ZELLIJ_LOG="$case_dir/fake/zellij.log" \
    FM_FAKE_CMUX_STATE="$case_dir/fake/cmux-state" \
    FM_FAKE_CMUX_LOG="$case_dir/fake/cmux.log" \
    FM_FAKE_PANE_PATH="$WT_DIR" \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
    FM_FAKE_OMP_ACK="$home/state/$id.omp-started" \
    FM_FAKE_OMP_ACK_DIR="$home/state" \
    FM_FAKE_OMP_NO_PREWALK=1 \
    FM_HERDR_PS_BIN=ps \
    FM_OMP_LAUNCH_ACK_POLLS=20 FM_OMP_DOORBELL_ACK_POLLS=20 \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=10 \
    FM_BACKEND_TMUX_IDLE_SHELL_PROOF_POLLS=10 \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$@"
}

run_spawn() {  # <case_dir> <home> <id>
  local case_dir=$1 home=$2 id=$3
  SPAWN_OUT=$(spawn_env "$case_dir" "$home" "$id" "$SPAWN" "$id" --relaunch 2>&1)
  SPAWN_STATUS=$?
}

run_control() {  # <case_dir> <home> <id> [extra args...]
  local case_dir=$1 home=$2 id=$3
  shift 3
  CONTROL_OUT=$(spawn_env "$case_dir" "$home" "$id" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=5 FM_CONTROL_LAUNCH_WAIT=20 \
    "$CONTROL" "$id" relaunch --note "relaunch progress note for $id" "$@" 2>&1)
  CONTROL_STATUS=$?
}

# --- AC1: proven-gone endpoint + task-owned worktree relaunches in place -----

test_tmux_gone_relaunch_recreates_in_worktree() {
  local rec id
  id=$(case_id tmux-gone)
  rec=$(make_case tmux-gone "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # The recorded session exists but the task's window is gone.
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "tmux proven-missing relaunch should succeed; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "tmux gone relaunch did not report success"
  # The replacement window was created in the recorded worktree, not the project.
  assert_grep "new-window" "$CASE_DIR/fake/tmux.log" "relaunch did not create a replacement tmux window"
  assert_grep "$WT_DIR" "$CASE_DIR/fake/tmux.log" "replacement window was not created in the recorded worktree"
  assert_grep "mode=no-mistakes" "$HOME_DIR/state/$id.meta" "relaunch did not preserve mode"
  assert_grep "yolo=off" "$HOME_DIR/state/$id.meta" "relaunch did not preserve yolo"
  assert_grep "model=openai-codex/gpt-5.6-luna" "$HOME_DIR/state/$id.meta" "relaunch did not preserve model"
  assert_grep "effort=high" "$HOME_DIR/state/$id.meta" "relaunch did not preserve effort"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "relaunch did not keep the recorded worktree"
  pass "fm-spawn --relaunch: proven-missing tmux endpoint recreates the window in the recorded worktree"
}

# A relaunch reuses its own brief by design, so the duplicate-brief guard never
# runs there, even while another live task carries the very same content.
test_relaunch_skips_duplicate_brief_guard() {
  local rec id sibling brief
  id=$(case_id dup-relaunch)
  rec=$(make_case dup-relaunch "$id" pool)
  read_case "$rec"
  sibling="sibling-$id"
  brief=$(printf 'Delivery contract: mode=no-mistakes\n\n# Task\nShared relaunch task text.\n\n# Acceptance criteria\n- AC1: Shared relaunch outcome.\n')
  printf '%s\n' "$brief" > "$HOME_DIR/data/$id/brief.md"
  mkdir -p "$HOME_DIR/data/$sibling"
  printf '%s\n' "$brief" > "$HOME_DIR/data/$sibling/brief.md"
  printf 'kind=ship\n' > "$HOME_DIR/state/$sibling.meta"
  cp "$HOME_DIR/data/$id/brief.md" "$CASE_DIR/brief-before"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "relaunch with a sibling's identical brief should succeed; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "relaunch with a duplicate sibling brief did not report success"
  assert_not_contains "$SPAWN_OUT" "--allow-duplicate-brief" "relaunch ran the duplicate-brief guard"
  pass "fm-spawn --relaunch: a task's own unchanged brief is never refused as a duplicate"
}

test_tmux_gone_relaunch_durable_lease_ownership() {
  local rec id
  id=$(case_id tmux-lease)
  rec=$(make_case tmux-lease "$id" pool)
  read_case "$rec"
  # The incident's ownership shape: NO slot-owner marker, only the durable
  # Treehouse lease held by fm-<id>.
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "lease-only ownership relaunch should succeed; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "lease-only relaunch did not report success"
  pass "fm-spawn --relaunch: a durable fm-<id> Treehouse lease proves worktree ownership"
}

test_tmux_gone_relaunch_claim_without_lease_refuses() {
  local rec id
  id=$(case_id claim-without-lease)
  rec=$(make_case claim-without-lease "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a claim without a durable lease should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "no durable Treehouse lease" "claim-only relaunch did not refuse with the lease reason"
  pass "fm-spawn --relaunch: a slot-owner claim without a durable lease refuses"
}

test_control_relaunch_treats_missing_endpoint_as_stopped() {
  local rec id journal
  id=$(case_id control-gone)
  rec=$(make_case control-gone "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_control "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$CONTROL_STATUS" "fm-control relaunch on a missing endpoint should continue; got: $CONTROL_OUT"
  assert_contains "$CONTROL_OUT" "relaunched $id" "fm-control relaunch did not report success"
  journal="$HOME_DIR/state/$id.control-relaunch"
  assert_grep "exit_result=already-stopped" "$journal" "the transaction did not record the missing endpoint as already stopped"
  assert_grep "phase=complete" "$journal" "the relaunch transaction did not complete"
  # The progress note survives in the replacement's brief.
  assert_grep "relaunch progress note for $id" "$HOME_DIR/data/$id/brief.md" "the progress note was not preserved in the brief"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "relaunch did not keep the recorded worktree"
  pass "fm-control relaunch: a proven-missing endpoint counts as already stopped and the transaction completes"
}

# --- AC2: every unproven shape still refuses ---------------------------------

test_tmux_live_endpoint_wrong_cwd_refuses() {
  local rec id
  id=$(case_id tmux-wrongcwd)
  rec=$(make_case tmux-wrongcwd "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # The recorded window is ALIVE at a shell prompt but sitting in a foreign cwd.
  mkdir -p "$CASE_DIR/elsewhere"
  printf '@1\tfm-%s\t%s\tbash\n' "$id" "$CASE_DIR/elsewhere" > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a live endpoint outside the recorded worktree should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "not its recorded worktree" "live wrong-cwd endpoint did not refuse with the worktree reason"
  pass "fm-spawn --relaunch: a live endpoint in a foreign cwd still refuses"
}

test_tmux_live_agent_refuses() {
  local rec id
  id=$(case_id tmux-live)
  rec=$(make_case tmux-live "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  printf '@1\tfm-%s\t%s\tcodex\n' "$id" "$WT_DIR" > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a live agent endpoint should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "live agent" "live-agent endpoint did not refuse with the duplicate reason"
  pass "fm-spawn --relaunch: a live agent at the recorded endpoint still refuses"
}

test_tmux_ambiguous_endpoint_refuses() {
  local rec id
  id=$(case_id tmux-ambiguous)
  rec=$(make_case tmux-ambiguous "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # An unattributed process holds the pane.
  printf '@1\tfm-%s\t%s\tvim\n' "$id" "$WT_DIR" > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "an ambiguous endpoint should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "ambiguous" "ambiguous endpoint did not refuse with the attribution reason"
  pass "fm-spawn --relaunch: an ambiguous endpoint state still refuses"
}

test_gone_relaunch_nonpool_worktree_refuses() {
  local rec id
  id=$(case_id nonpool)
  rec=$(make_case nonpool "$id" flat)
  read_case "$rec"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a non-pool recorded worktree should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "not a Treehouse pool slot" "non-pool worktree did not refuse with the ownership reason"
  pass "fm-spawn --relaunch: a proven-gone endpoint with a non-pool worktree refuses"
}

test_gone_relaunch_foreign_slot_owner_refuses() {
  local rec id
  id=$(case_id foreign-owner)
  rec=$(make_case foreign-owner "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  # The pool slot was reassigned to another task after this task died.
  write_slot_marker "$SLOT_DIR" "other-task" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a slot claimed by another task should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "claimed by task other-task" "foreign-owned slot did not refuse with the reassignment reason"
  pass "fm-spawn --relaunch: a slot claimed by another task refuses"
}

test_gone_relaunch_no_ownership_evidence_refuses() {
  local rec id
  id=$(case_id no-owner)
  rec=$(make_case no-owner "$id" pool)
  read_case "$rec"
  # A pool slot carrying neither the slot-owner claim nor a live lease.
  write_pool_state "$CASE_DIR" "$WT_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a worktree with no ownership evidence should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "cannot prove it still owns" "unowned worktree did not refuse with the ownership reason"
  pass "fm-spawn --relaunch: a worktree with no ownership evidence refuses"
}

test_gone_relaunch_foreign_lease_refuses() {
  local rec id
  id=$(case_id foreign-lease)
  rec=$(make_case foreign-lease "$id" pool)
  read_case "$rec"
  # The durable lease is held by a DIFFERENT task.
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-another-task"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a worktree leased to another task should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "cannot prove it still owns" "foreign-leased worktree did not refuse with the ownership reason"
  pass "fm-spawn --relaunch: a worktree leased to another task refuses"
}

# --- herdr -------------------------------------------------------------------

test_herdr_gone_server_relaunch_recreates() {
  local rec id
  id=$(case_id herdr-gone)
  rec=$(make_case herdr-gone "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_meta "$HOME_DIR/state/$id.meta" "$id" herdr "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "herdr gone-server relaunch should succeed; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "herdr gone relaunch did not report success"
  # The replacement tab was created in the recorded worktree.
  assert_grep "tab" "$CASE_DIR/fake/herdr.log" "herdr relaunch did not create a replacement tab"
  assert_grep "$WT_DIR" "$CASE_DIR/fake/herdr.log" "replacement tab was not created in the recorded worktree"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "herdr relaunch did not keep the recorded worktree"
  assert_grep "herdr_pane_id=" "$HOME_DIR/state/$id.meta" "herdr relaunch did not publish a fresh pane id"
  # A recreated pane carries no display label, so the relaunch must re-report
  # the recorded launch values onto the replacement pane.
  local pane
  pane=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/$id.meta" | grep . | tail -1)
  assert_grep $'\x1f''pane'$'\x1f''report-metadata'$'\x1f'"$pane"$'\x1f''--source'$'\x1f''firstmate'$'\x1f''--display-agent'$'\x1f''omp · openai-codex/gpt-5.6-luna high' \
    "$CASE_DIR/fake/herdr.log" "the relaunched herdr pane was not given its display label from the recorded launch values"
  pass "fm-spawn --relaunch: a stopped herdr session server recreates the endpoint in the worktree"
}

test_herdr_unsupported_display_label_never_fails_the_spawn() {
  local rec id warnings
  id=$(case_id herdr-label-fail)
  rec=$(make_case herdr-label-fail "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_meta "$HOME_DIR/state/$id.meta" "$id" herdr "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"

  # An installed Herdr with no report-metadata subcommand must cost exactly one
  # warning line, never the spawn.
  FM_FAKE_HERDR_REPORT_METADATA_FAIL=1 run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "an unsupported display-label call must not fail the spawn; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "the spawn did not report success after an unsupported display label"
  local warning_log="$HOME_DIR/state/herdr-agent-label.log" _
  for _ in {1..100}; do
    [ ! -s "$warning_log" ] || break
    sleep 0.05
  done
  local diagnostics
  diagnostics=$(cat "$warning_log")
  assert_grep $'\x1f''pane'$'\x1f''report-metadata' "$CASE_DIR/fake/herdr.log" \
    "the spawn never attempted the display label it was supposed to warn about"
  warnings=$(printf '%s\n' "$diagnostics" | grep -c 'was not given its display label')
  [ "$warnings" = 1 ] || fail "an unsupported display label should warn exactly once, got $warnings: $diagnostics"
  assert_contains "$diagnostics" "unrecognized subcommand" "the warning did not carry the CLI's own refusal reason"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "the spawn did not complete its recorded launch"
  pass "fm-spawn --relaunch: an unsupported display label warns once and the spawn still succeeds"
}

test_herdr_raw_launch_publishes_recorded_harness() {
  local rec id pane
  id=$(case_id herdr-raw-label)
  rec=$(make_case herdr-raw-label "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_meta "$HOME_DIR/state/$id.meta" "$id" herdr "$WT_DIR" "$PROJ_DIR" claude
  sed 's/^model=.*/model=default/; s/^effort=.*/effort=default/' "$HOME_DIR/state/$id.meta" > "$CASE_DIR/raw.meta"
  mv "$CASE_DIR/raw.meta" "$HOME_DIR/state/$id.meta"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  cp "$(type -P true)" "$FAKEBIN_DIR/custom-agent"

  SPAWN_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" "$SPAWN" "$id" "$PROJ_DIR" --relaunch \
    --harness "$FAKEBIN_DIR/custom-agent --flag" 2>&1)
  SPAWN_STATUS=$?
  expect_code 0 "$SPAWN_STATUS" "a raw Herdr launch should succeed; got: $SPAWN_OUT"
  assert_grep 'harness=custom-agent' "$HOME_DIR/state/$id.meta" "the raw executable identity was not recorded"
  pane=$(sed -n 's/^herdr_pane_id=//p' "$HOME_DIR/state/$id.meta" | grep . | tail -1)
  # Publication is asynchronous; await its observable CLI call before checking
  # the label rather than racing the newly queued publisher.
  for _ in $(seq 1 100); do
    grep -Fq $'\x1f''report-metadata'$'\x1f'"$pane"$'\x1f' "$CASE_DIR/fake/herdr.log" && break
    sleep 0.02
  done
  assert_grep $'\x1f''pane'$'\x1f''report-metadata'$'\x1f'"$pane"$'\x1f''--source'$'\x1f''firstmate'$'\x1f''--display-agent'$'\x1f''custom-agent'$'\x1f''--session' \
    "$CASE_DIR/fake/herdr.log" "a raw launch did not publish its bare recorded harness label"
  pass "fm-spawn --relaunch: a raw Herdr launch publishes its recorded harness"
}

test_herdr_drifted_pane_gets_one_cd() {
  local rec id
  id=$(case_id herdr-drift)
  rec=$(make_case herdr-drift "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_meta "$HOME_DIR/state/$id.meta" "$id" herdr "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  mkdir -p "$CASE_DIR/elsewhere"
  # A live server; the recorded pane exists, agentless, and drifted out of the
  # worktree. The recovery must deliver exactly one `cd -- <worktree>` and
  # proceed once the pane's cwd lands back inside it.
  jq --arg id "$id" --arg drift "$CASE_DIR/elsewhere" \
    '.server_running = true
     | .workspaces = [{workspace_id:"w99", label:"firstmate"}]
     | .tabs = [{tab_id:"w99:t99", label:("fm-" + $id), workspace_id:"w99", pane_id:"w99:p99", cwd:$drift}]' \
    "$CASE_DIR/fake/herdr-state.json" > "$CASE_DIR/fake/herdr-state.json.tmp" \
    && mv "$CASE_DIR/fake/herdr-state.json.tmp" "$CASE_DIR/fake/herdr-state.json"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "herdr drifted-pane relaunch should recover with one cd; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "herdr drifted relaunch did not report success"
  assert_grep "cd -- " "$CASE_DIR/fake/herdr.log" "the drifted pane was never told to return to the worktree"
  pass "fm-spawn --relaunch: a drifted herdr shell gets one cd back to the worktree"
}

test_herdr_drift_refuses_when_shell_wont_go() {
  local rec id
  id=$(case_id herdr-nocd)
  rec=$(make_case herdr-nocd "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_meta "$HOME_DIR/state/$id.meta" "$id" herdr "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  mkdir -p "$CASE_DIR/elsewhere"
  # A drifted pane whose foreground is a busy agent process: the idle-shell
  # proof the recovery cd requires never passes, so the pane cannot be told
  # to return and relaunch must refuse.
  jq --arg id "$id" --arg drift "$CASE_DIR/elsewhere" \
    '.server_running = true
     | .workspaces = [{workspace_id:"w99", label:"firstmate"}]
     | .tabs = [{tab_id:"w99:t99", label:("fm-" + $id), workspace_id:"w99", pane_id:"w99:p99", cwd:$drift, busy:true}]' \
    "$CASE_DIR/fake/herdr-state.json" > "$CASE_DIR/fake/herdr-state.json.tmp" \
    && mv "$CASE_DIR/fake/herdr-state.json.tmp" "$CASE_DIR/fake/herdr-state.json"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a herdr pane whose shell cannot be told to return should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "not executing shell commands" "unrecoverable drift did not refuse with the proof reason"
  assert_contains "$SPAWN_OUT" "pane tail:" "unrecoverable drift did not include pane diagnostics"
  [ ! -s "$LAUNCH_LOG" ] || fail "busy retained pane received relaunch input"
  pass "fm-spawn --relaunch: a herdr shell that cannot return to the worktree refuses"
}

# --- zellij ------------------------------------------------------------------

test_zellij_absent_relaunch_recreates() {
  local rec id
  id=$(case_id zellij-gone)
  rec=$(make_case zellij-gone "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  # Zellij relaunch coverage uses a non-OMP harness: the OMP gate requires a
  # recovery-grade agent_state, which zellij cannot provide by design - the
  # launch-owner path is the supported owner here.
  write_meta "$HOME_DIR/state/$id.meta" "$id" zellij "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # Session alive; the recorded pane 9 is positively absent.
  printf 'ses-%s\n' "$id" > "$CASE_DIR/fake/zellij-state/sessions"
  : > "$CASE_DIR/fake/zellij-state/ses-$id.tabs"
  : > "$CASE_DIR/fake/zellij-state/ses-$id.panes"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "zellij proven-absent relaunch should succeed; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "zellij absent relaunch did not report success"
  assert_grep "new-tab" "$CASE_DIR/fake/zellij.log" "zellij relaunch did not create a replacement tab"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "zellij relaunch did not keep the recorded worktree"
  pass "fm-spawn --relaunch: a proven-absent zellij endpoint recreates the tab in the worktree"
}

test_zellij_present_endpoint_refuses() {
  local rec id title
  id=$(case_id zellij-live)
  rec=$(make_case zellij-live "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" zellij "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # The recorded pane 9 still sits in a tab carrying THIS task's scoped label -
  # the endpoint is live and zellij cannot safely prove its cwd, so relaunch
  # must refuse.
  title=$(scoped_task_title zellij "$id")
  printf 'ses-%s\n' "$id" > "$CASE_DIR/fake/zellij-state/sessions"
  printf '3|%s|false\n' "$title" > "$CASE_DIR/fake/zellij-state/ses-$id.tabs"
  printf '9|3|false\n' > "$CASE_DIR/fake/zellij-state/ses-$id.panes"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a live zellij endpoint should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "live endpoint" "live zellij endpoint did not refuse"
  pass "fm-spawn --relaunch: a live zellij endpoint still refuses"
}

# --- cmux --------------------------------------------------------------------

test_cmux_absent_relaunch_recreates() {
  local rec id
  id=$(case_id cmux-gone)
  rec=$(make_case cmux-gone "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" cmux "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # The recorded workspace ws-old is positively absent from the app.
  printf '{"workspaces":[{"id":"ws-other","title":"unrelated"}]}\n' > "$CASE_DIR/fake/cmux-state/workspaces.json"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "cmux proven-absent relaunch should succeed; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "spawned $id" "cmux absent relaunch did not report success"
  assert_grep "new-workspace" "$CASE_DIR/fake/cmux.log" "cmux relaunch did not create a replacement workspace"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "cmux relaunch did not keep the recorded worktree"
  pass "fm-spawn --relaunch: a proven-absent cmux endpoint recreates the workspace in the worktree"
}

test_cmux_present_endpoint_refuses() {
  local rec id title
  id=$(case_id cmux-live)
  rec=$(make_case cmux-live "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" cmux "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  # A live workspace carries this task's scoped title - the endpoint is alive.
  title=$(scoped_task_title cmux "$id")
  jq -n --arg t "$title" '{workspaces:[{id:"ws-live", title:$t}]}' > "$CASE_DIR/fake/cmux-state/workspaces.json"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "a live cmux workspace should refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "live endpoint" "live cmux endpoint did not refuse"
  pass "fm-spawn --relaunch: a live cmux endpoint still refuses"
}

# --- orca stays refused ------------------------------------------------------

test_orca_relaunch_still_refuses() {
  local rec id
  id=$(case_id orca-refuse)
  rec=$(make_case orca-refuse "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" orca "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$SPAWN_STATUS" -ne 0 ] || fail "an orca relaunch should still refuse; got: $SPAWN_OUT"
  assert_contains "$SPAWN_OUT" "cannot prove the relaunch endpoint cwd" "orca relaunch did not refuse with the cwd-proof reason"
  pass "fm-spawn --relaunch: orca remains refused"
}

# --- relaunch --backend pin --------------------------------------------------

# make_spawn_stub <case_dir>: a launch-owner stand-in that records its argv and
# brings the recorded tmux endpoint up as a live agent, the way a real relaunch
# publication would leave the world.
make_spawn_stub() {
  local case_dir=$1
  cat > "$case_dir/spawn-stub" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_TEST_SPAWN_ARGS"
window=$(sed -n 's/^window=//p' "$FM_TEST_META")
ses=${window%%:*}
name=${window#*:}
cwd=$(sed -n 's/^worktree=//p' "$FM_TEST_META")
printf '@9\t%s\t%s\t%s\n' "$name" "$cwd" "claude" > "$FM_FAKE_TMUX_STATE/$ses.windows"
SH
  chmod +x "$case_dir/spawn-stub"
}

test_relaunch_backend_pin_refuses_mismatch() {
  local rec id meta_prior
  id=$(case_id pin-refuse)
  rec=$(make_case pin-refuse "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  make_spawn_stub "$CASE_DIR"
  export FM_TEST_SPAWN_ARGS="$CASE_DIR/spawn-args.log"
  export FM_TEST_META="$HOME_DIR/state/$id.meta"
  export FM_RESTART_SPAWN_CMD="$CASE_DIR/spawn-stub"
  meta_prior="$CASE_DIR/meta-prior"
  cp -p "$HOME_DIR/state/$id.meta" "$meta_prior"

  run_control "$CASE_DIR" "$HOME_DIR" "$id" --backend herdr
  unset FM_RESTART_SPAWN_CMD FM_TEST_SPAWN_ARGS FM_TEST_META

  [ "$CONTROL_STATUS" -ne 0 ] || fail "a relaunch pinned to a foreign backend should refuse; got: $CONTROL_OUT"
  assert_contains "$CONTROL_OUT" "recorded on backend 'tmux', not the pinned 'herdr'" \
    "the pin refusal did not name the recorded and pinned backends"
  cmp -s "$meta_prior" "$HOME_DIR/state/$id.meta" \
    || fail "a refused backend pin rewrote the durable endpoint record"
  assert_absent "$HOME_DIR/state/$id.control-relaunch" \
    "a refused backend pin left a relaunch journal behind"
  assert_absent "$CASE_DIR/spawn-args.log" \
    "a refused backend pin still invoked the launch owner"
  pass "fm-control relaunch --backend: a recorded endpoint on another backend refuses untouched"
}

test_relaunch_backend_pin_forwards_to_spawn() {
  local rec id
  id=$(case_id pin-forward)
  rec=$(make_case pin-forward "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  make_spawn_stub "$CASE_DIR"
  export FM_TEST_SPAWN_ARGS="$CASE_DIR/spawn-args.log"
  export FM_TEST_META="$HOME_DIR/state/$id.meta"
  export FM_RESTART_SPAWN_CMD="$CASE_DIR/spawn-stub"

  run_control "$CASE_DIR" "$HOME_DIR" "$id" --backend tmux
  unset FM_RESTART_SPAWN_CMD FM_TEST_SPAWN_ARGS FM_TEST_META

  expect_code 0 "$CONTROL_STATUS" "a relaunch pinned to its recorded backend should proceed; got: $CONTROL_OUT"
  assert_contains "$CONTROL_OUT" "relaunched $id" "the pinned relaunch did not report success"
  assert_grep "$id --relaunch --harness claude --backend tmux" "$CASE_DIR/spawn-args.log" \
    "the pin was not forwarded to the launch owner: $(cat "$CASE_DIR/spawn-args.log" 2>/dev/null)"
  pass "fm-control relaunch --backend: a matching pin is forwarded to the launch owner"
}

test_backend_flag_refused_off_relaunch() {
  local rec id
  id=$(case_id pin-verb)
  rec=$(make_case pin-verb "$id" pool)
  read_case "$rec"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR" claude

  CONTROL_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" \
    "$CONTROL" "$id" interrupt --backend tmux 2>&1)
  CONTROL_STATUS=$?
  [ "$CONTROL_STATUS" -ne 0 ] || fail "--backend was accepted on interrupt"
  assert_contains "$CONTROL_OUT" "apply to 'relaunch' only" \
    "interrupt --backend did not refuse as a relaunch-only option"
  pass "fm-control --backend: non-relaunch verbs refuse the pin"
}

# --- delivery identity survives a relaunch -----------------------------------
# bin/fm-pr-check.sh is the only writer of pr=, pr_head=, and nm_run_id=; a
# replacement worker cannot recreate them, so the done and PR-ready gates
# depend on the relaunch carrying them forward. A restart mid-handoff is the
# shape that bit live: the PR was registered but the task was not yet done.

test_relaunch_preserves_delivery_identity_mid_handoff() {
  local rec id head=0123456789abcdef0123456789abcdef01234567
  id=$(case_id delivery-meta)
  rec=$(make_case delivery-meta "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  printf 'pr=https://github.com/o/r/pull/77\npr_head=%s\nnm_run_id=01RUNMIDHANDOFF\npipeline_sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n' "$head" >> "$HOME_DIR/state/$id.meta"
  printf 'push_branch=release-prep/v1\npush_branch=release-prep/v2\n' >> "$HOME_DIR/state/$id.meta"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  printf 'done: PR https://github.com/o/r/pull/77 checks green\n' > "$HOME_DIR/state/$id.status"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "mid-handoff relaunch should succeed; got: $SPAWN_OUT"
  assert_grep "pr=https://github.com/o/r/pull/77" "$HOME_DIR/state/$id.meta" "relaunch dropped the registered pr="
  assert_grep "pr_head=$head" "$HOME_DIR/state/$id.meta" "relaunch dropped the forge pr_head="
  assert_grep "nm_run_id=01RUNMIDHANDOFF" "$HOME_DIR/state/$id.meta" "relaunch dropped the No-Mistakes run id"
  assert_grep "pipeline_sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" "$HOME_DIR/state/$id.meta" "relaunch dropped the Pipeline digest"
  assert_equals $'push_branch=release-prep/v1\npush_branch=release-prep/v2' \
    "$(grep '^push_branch=' "$HOME_DIR/state/$id.meta")" "relaunch dropped the branches the task created"
  [ "$(grep -c '^pr=' "$HOME_DIR/state/$id.meta")" -eq 1 ] || fail "relaunch duplicated pr="
  [ "$(grep -c '^nm_run_id=' "$HOME_DIR/state/$id.meta")" -eq 1 ] || fail "relaunch duplicated nm_run_id="
  pass "fm-spawn --relaunch: pr=, pr_head=, and nm_run_id= survive a restart mid-handoff"
}

test_relaunch_without_delivery_identity_writes_none() {
  local rec id
  id=$(case_id delivery-none)
  rec=$(make_case delivery-none "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "pre-handoff relaunch should succeed; got: $SPAWN_OUT"
  assert_no_grep "pr=" "$HOME_DIR/state/$id.meta" "relaunch invented a pr= record"
  assert_no_grep "pr_head=" "$HOME_DIR/state/$id.meta" "relaunch invented a pr_head= record"
  assert_no_grep "nm_run_id=" "$HOME_DIR/state/$id.meta" "relaunch invented an nm_run_id= record"
  pass "fm-spawn --relaunch: a task not yet registered gains no empty delivery records"
}

# A relaunch reuses the recorded launch, so the fresh-spawn dispatch binding
# never refuses it, even when the task's record now selects something else, and
# the binding's audit records ride into the replacement metadata.
test_relaunch_skips_dispatch_binding_and_keeps_its_records() {
  local rec id selection='{"profile":{"harness":"omp","model":"openai-codex/gpt-5.6-luna"},"provider":"codex","spendPriority":0.3,"adjustment":"offpeak=x2"}'
  id=$(case_id dispatch-carry)
  rec=$(make_case dispatch-carry "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  printf 'dispatch_selection=%s\ndispatch_override=captain asked for luna\n' "$selection" >> "$HOME_DIR/state/$id.meta"
  printf '%s\n' '{"rules":[{"when":"any","use":{"harness":"claude","model":"opus"}}]}' > "$HOME_DIR/config/crew-dispatch.json"
  printf '%s\n' "{\"task\":\"$id\",\"status\":\"clear\",\"profile\":{\"harness\":\"claude\",\"model\":\"opus\",\"effort\":null,\"prewalk_into\":null},\"selection\":{}}" \
    > "$HOME_DIR/data/$id/dispatch-resolution.json"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "relaunch under a conflicting clear record should succeed; got: $SPAWN_OUT"
  assert_equals "$selection" "$(sed -n 's/^dispatch_selection=//p' "$HOME_DIR/state/$id.meta")" "relaunch dropped the recorded dispatch selection"
  assert_equals 'captain asked for luna' "$(sed -n 's/^dispatch_override=//p' "$HOME_DIR/state/$id.meta")" "relaunch dropped the recorded override reason"
  pass "fm-spawn --relaunch: skips the dispatch binding and carries its selection and override records"
}

# --- retired incarnation's busy generation -----------------------------------
# A stopped incarnation's busy wiring is retired with it. The task record's
# busy_gen= line names the generation a later steer resolves, so a line left
# behind after the sidecar and record are gone makes the next incarnation's
# interrupt target a generation that no longer exists.
# The replacement launch is refused here on purpose (no durable worktree lease),
# which leaves the post-retirement record in place for this test to read.

test_control_relaunch_retires_recorded_busy_gen() {
  local rec id meta gen changed
  id=$(case_id busy-retire)
  rec=$(make_case busy-retire "$id" pool)
  read_case "$rec"
  meta="$HOME_DIR/state/$id.meta"
  write_meta "$meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" "$id")
  printf 'busy_gen=%s\n' "$gen" >> "$meta"
  grep -v '^busy_gen=' "$meta" > "$CASE_DIR/expected.meta"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"

  run_control "$CASE_DIR" "$HOME_DIR" "$id"
  [ "$CONTROL_STATUS" -ne 0 ] \
    || fail "a replacement without a durable lease should refuse; got: $CONTROL_OUT"
  assert_absent "$HOME_DIR/state/$id.busy-gen" "the retired incarnation's gen sidecar survived launch refusal"
  assert_absent "$HOME_DIR/state/$id.busy-state" "the retired incarnation's busy record survived launch refusal"
  assert_no_grep "busy_gen=" "$meta" "the retired incarnation's busy_gen survived in the task record"
  changed=$(diff "$CASE_DIR/expected.meta" "$meta") \
    || fail "retiring the busy generation changed the rest of the task record:"$'\n'"$changed"
  pass "fm-control relaunch: retirement persists when the replacement launch is refused"
}

test_control_exit_retries_busy_retirement() {
  local endpoint=$1 rec id meta gen window retry_status
  id=$(case_id "busy-retire-$endpoint")
  rec=$(make_case "busy-retire-$endpoint" "$id" pool)
  read_case "$rec"
  meta="$HOME_DIR/state/$id.meta"
  write_meta "$meta" "$id" tmux "$WT_DIR" "$PROJ_DIR" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" "$id" --state idle)
  printf 'busy_gen=%s\n' "$gen" >> "$meta"
  window="$CASE_DIR/fake/tmux-state/ses-$id.windows"
  if [ "$endpoint" = closed ]; then
    printf '@1\tfm-%s\t%s\tclaude\n' "$id" "$WT_DIR" > "$window"
  else
    printf '@1\tfm-%s\t%s\tbash\n' "$id" "$WT_DIR" > "$window"
  fi

  cat > "$FAKEBIN_DIR/mv" <<'SH'
#!/usr/bin/env bash
[ "${!#}" != "$FM_TEST_FAIL_META" ] || exit 1
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$FAKEBIN_DIR/mv"
  CONTROL_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" \
    FM_TEST_CLOSE_ON_EXIT=1 FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=5 \
    FM_TEST_FAIL_META="$meta" FM_TEST_REAL_MV="$(command -v mv)" "$CONTROL" "$id" exit 2>&1)
  expect_code 1 "$?" "exit should surface an unsuccessful metadata rewrite; got: $CONTROL_OUT"
  assert_contains "$CONTROL_OUT" "could not retire task $id's busy generation" "exit understated the rewrite failure"
  assert_contains "$CONTROL_OUT" "use 'fm-control.sh $id relaunch' if it is gone" "exit did not identify the recovery command for a missing endpoint"
  assert_absent "$HOME_DIR/state/$id.busy-gen" "the failed rewrite fixture did not retire the sidecar"
  assert_absent "$HOME_DIR/state/$id.busy-state" "the failed rewrite fixture did not retire the busy record"
  assert_grep "busy_gen=$gen" "$meta" "the failed rewrite lost the recorded generation"

  rm "$FAKEBIN_DIR/mv"
  CONTROL_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" "$CONTROL" "$id" exit 2>&1)
  retry_status=$?
  if [ "$endpoint" = closed ]; then
    expect_code 1 "$retry_status" "exit should refuse an already missing endpoint; got: $CONTROL_OUT"
    assert_contains "$CONTROL_OUT" "recorded endpoint is gone" "exit retry did not report the missing endpoint"
    assert_grep "busy_gen=$gen" "$meta" "the refused exit unexpectedly changed the task record"
    write_pool_state "$CASE_DIR" "$WT_DIR"
    write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
    run_control "$CASE_DIR" "$HOME_DIR" "$id"
    expect_code 1 "$CONTROL_STATUS" "relaunch without a durable lease should refuse; got: $CONTROL_OUT"
    assert_contains "$CONTROL_OUT" "no durable Treehouse lease" "relaunch did not reach the replacement boundary"
  else
    expect_code 0 "$retry_status" "exit should finish a partially completed retirement; got: $CONTROL_OUT"
    assert_contains "$CONTROL_OUT" "already-stopped" "exit did not report that the endpoint was already stopped"
  fi
  assert_no_grep "busy_gen=" "$meta" "the recovery command left the old generation recorded"
  pass "fm-control exit: a $endpoint endpoint can finish retirement after losing its sidecar"
}

test_spawn_relaunch_retires_busy_gen_before_unarmed_replacement() {
  local rec id meta gen pane verdict
  id=$(case_id busy-retire-devin)
  rec=$(make_case busy-retire-devin "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  meta="$HOME_DIR/state/$id.meta"
  write_meta "$meta" "$id" herdr "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" "$id")
  printf 'busy_gen=%s\n' "$gen" >> "$meta"
  cp "$(type -P true)" "$FAKEBIN_DIR/devin"

  SPAWN_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" XDG_CONFIG_HOME="$CASE_DIR/xdg" \
    "$SPAWN" "$id" --relaunch --harness devin 2>&1)
  expect_code 0 "$?" "standalone Devin relaunch should succeed; got: $SPAWN_OUT"
  assert_grep 'harness=devin' "$meta" "the replacement did not publish its harness"
  assert_no_grep 'spawn_gen=gen1' "$meta" "the replacement retained the prior worker identity"
  assert_no_grep 'busy_gen=' "$meta" "the unarmed replacement recorded a busy generation"
  pane=$(sed -n 's/^herdr_pane_id=//p' "$meta")
  jq --arg pane "$pane" '.agent_status[$pane] = "idle" | .agent_name[$pane] = "devin"' \
    "$CASE_DIR/fake/herdr-state.json" > "$CASE_DIR/herdr-idle.json"
  mv "$CASE_DIR/herdr-idle.json" "$CASE_DIR/fake/herdr-state.json"
  # shellcheck disable=SC2016 # The child Bash expands its own positional parameters.
  verdict=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" bash -c '
    . "$1/bin/fm-backend.sh"
    . "$1/bin/fm-busy-lib.sh"
    fm_busy_classify_meta "$2/$3.meta" "$3" "$2"
  ' _ "$ROOT" "$HOME_DIR/state" "$id")
  [ "$verdict" = "idle herdr-native" ] || fail "the replacement inherited the retired busy verdict: $verdict"
  if "$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" "$id" busy \
       --gen "$gen" --source claude-hook --event user-prompt-submit 2>/dev/null; then
    fail "the retired generation could still write a busy event after the replacement"
  fi
  # shellcheck disable=SC2016 # The child Bash expands its own positional parameters.
  verdict=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" bash -c '
    . "$1/bin/fm-backend.sh"
    . "$1/bin/fm-busy-lib.sh"
    fm_busy_classify_meta "$2/$3.meta" "$3" "$2"
  ' _ "$ROOT" "$HOME_DIR/state" "$id")
  [ "$verdict" = "idle herdr-native" ] || fail "the late event changed the replacement's busy verdict: $verdict"
  pass "fm-spawn --relaunch: a retired Claude generation cannot mark its Devin replacement busy"
}

test_exit_records_a_park_for_the_watcher() {
  local rec id meta wf
  id=$(case_id exit-park)
  rec=$(make_case exit-park "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  meta="$HOME_DIR/state/$id.meta"
  write_meta "$meta" "$id" tmux "$WT_DIR" "$PROJ_DIR" claude
  create_prior_artifacts "$HOME_DIR/state" "$id"
  wf="$CASE_DIR/fake/tmux-state/ses-$id.windows"
  printf '@1\tfm-%s\t%s\tclaude\n' "$id" "$WT_DIR" > "$wf"

  CONTROL_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" \
    FM_TEST_CLOSE_ON_EXIT=1 FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=5 \
    "$CONTROL" "$id" exit 2>&1)
  expect_code 0 "$?" "exiting a live agent should succeed; got: $CONTROL_OUT"
  grep -Eq '^parked_at=[0-9]+ outcome=stopped$' "$HOME_DIR/state/$id.control-parked" 2>/dev/null \
    || fail "a stop should leave a park record naming it"

  # Already-stopped exit also parks the worker. Restore the window as a bare
  # shell (no agent) and call exit again.
  printf '@1\tfm-%s\t%s\tzsh\n' "$id" "$WT_DIR" > "$wf"
  rm -f "$HOME_DIR/state/$id.control-parked"
  CONTROL_OUT=$(spawn_env "$CASE_DIR" "$HOME_DIR" "$id" \
    FM_CONTROL_POLL=0.05 FM_CONTROL_EXIT_WAIT=5 "$CONTROL" "$id" exit 2>&1)
  expect_code 0 "$?" "exiting an already-stopped agent should succeed; got: $CONTROL_OUT"
  grep -Eq '^parked_at=[0-9]+ outcome=already-stopped$' "$HOME_DIR/state/$id.control-parked" 2>/dev/null \
    || fail "an idempotent stop should still park the worker"
  pass "fm-control exit: a stop leaves the park record the watcher reads as deliberate"
}

test_relaunch_drops_the_park_record() {
  local rec id
  id=$(case_id unpark)
  rec=$(make_case unpark "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"
  printf 'parked_at=1 outcome=stopped\n' > "$HOME_DIR/state/$id.control-parked"

  run_control "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$CONTROL_STATUS" "relaunching a parked worker should succeed; got: $CONTROL_OUT"
  [ ! -e "$HOME_DIR/state/$id.control-parked" ] \
    || fail "a relaunched worker must not stay parked"
  pass "fm-control relaunch: the replacement agent is not left parked"
}

test_direct_spawn_relaunch_drops_the_park_record() {
  local rec id
  id=$(case_id spawn-unpark)
  rec=$(make_case spawn-unpark "$id" pool)
  read_case "$rec"
  write_pool_state "$CASE_DIR" "$WT_DIR" "fm-$id"
  write_slot_marker "$SLOT_DIR" "$id" "$HOME_DIR"
  write_meta "$HOME_DIR/state/$id.meta" "$id" tmux "$WT_DIR" "$PROJ_DIR"
  create_prior_artifacts "$HOME_DIR/state" "$id"
  : > "$CASE_DIR/fake/tmux-state/ses-$id.windows"
  printf 'parked_at=1 outcome=stopped\n' > "$HOME_DIR/state/$id.control-parked"

  run_spawn "$CASE_DIR" "$HOME_DIR" "$id"
  expect_code 0 "$SPAWN_STATUS" "a direct fm-spawn --relaunch of a parked worker should succeed; got: $SPAWN_OUT"
  [ ! -e "$HOME_DIR/state/$id.control-parked" ] \
    || fail "a worker relaunched directly through fm-spawn must not stay parked"
  pass "fm-spawn --relaunch: the replacement agent is not left parked"
}

# --- run ---------------------------------------------------------------------

test_tmux_gone_relaunch_recreates_in_worktree
test_relaunch_skips_duplicate_brief_guard
test_relaunch_preserves_delivery_identity_mid_handoff
test_relaunch_without_delivery_identity_writes_none
test_relaunch_skips_dispatch_binding_and_keeps_its_records
test_control_relaunch_retires_recorded_busy_gen
test_control_exit_retries_busy_retirement stopped
test_control_exit_retries_busy_retirement closed
test_spawn_relaunch_retires_busy_gen_before_unarmed_replacement
test_tmux_gone_relaunch_durable_lease_ownership
test_tmux_gone_relaunch_claim_without_lease_refuses
test_control_relaunch_treats_missing_endpoint_as_stopped
test_tmux_live_endpoint_wrong_cwd_refuses
test_tmux_live_agent_refuses
test_tmux_ambiguous_endpoint_refuses
test_gone_relaunch_nonpool_worktree_refuses
test_gone_relaunch_foreign_slot_owner_refuses
test_gone_relaunch_no_ownership_evidence_refuses
test_gone_relaunch_foreign_lease_refuses
test_herdr_gone_server_relaunch_recreates
test_herdr_unsupported_display_label_never_fails_the_spawn
test_herdr_raw_launch_publishes_recorded_harness
test_herdr_drifted_pane_gets_one_cd
test_herdr_drift_refuses_when_shell_wont_go
test_zellij_absent_relaunch_recreates
test_zellij_present_endpoint_refuses
test_cmux_absent_relaunch_recreates
test_cmux_present_endpoint_refuses
test_orca_relaunch_still_refuses
test_relaunch_backend_pin_refuses_mismatch
test_relaunch_backend_pin_forwards_to_spawn
test_backend_flag_refused_off_relaunch
test_exit_records_a_park_for_the_watcher
test_relaunch_drops_the_park_record
test_direct_spawn_relaunch_drops_the_park_record

pass "all dead-endpoint relaunch tests"
