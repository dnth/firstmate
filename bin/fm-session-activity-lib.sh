#!/usr/bin/env bash
# fm-session-activity-lib.sh - content-based post-terminal session activity
# decision and the ONE owner of the OMP ignorable bookkeeping entry list.
#
# bin/fm-teardown.sh uses fm_session_post_boundary_activity when a worker
# session file's mtime is newer than the newest turn-ended marker or terminal
# status boundary. The decision reads the session CONTENT: for an OMP JSONL
# session under omp-sessions, only bookkeeping entries written after the
# boundary are ignorable. Everything else after the boundary refuses: a user,
# assistant, or tool message, a tool execution start, an unknown entry type, a
# line that does not parse, an entry with no usable timestamp, or a session
# format this helper does not recognize. Only the tail needed to cross the
# boundary is read, so multi-megabyte sessions are not parsed whole.
#
# Ignorable OMP entries after a finished turn (surveyed 2026-12-23 read-only
# over state/*.turn-ended* and /tmp/fm-*/omp-sessions/**/*.jsonl: 35 tasks
# with a turn-ended boundary and 37 newer JSONL session files, including 25
# finished terminal tasks; only these entry kinds occurred after the boundary):
#   - type=model_usage (32 post-boundary entries; OMP's recap/usage accounting,
#     written about 244s after the last assistant message, e.g.
#     cxs-pool3-score-guards-fix and kcc-eval-hygiene-grants-cache)
#   - type=custom with customType=session_exit (15 post-boundary entries; OMP
#     writes this when the pane closes, e.g. kcc-prod-fix-check and
#     cxs-dev-sync-tbe-1221)
#   - type=custom with customType=todo_hud_state (2 post-boundary entries;
#     OMP's todo HUD snapshot, e.g. ic-dev-thumbnails-full-run and
#     ic-ocr-limits-fable-advice)
# That list is complete for the survey and this comment is its single owner.
# Anything else - including other customTypes such as tool_execution_start or
# job_result, message roles, custom_message, and unknown types - is activity or
# an unknown entry and refuses.

# fm_session_post_boundary_activity <session-root-basename> <file> <boundary-epoch>
# Returns 0 when the file is a known OMP JSONL session with no worker activity
# after the boundary (only ignorable bookkeeping, or no post-boundary entries).
# Returns 1 and prints a one-line reason otherwise. Unknown session formats
# keep the caller's existing mtime refusal, so this prints a format reason.
fm_session_post_boundary_activity() {
  local root_name=$1 file=$2 boundary=$3
  local size window=65536 reached_start=0 text chunk result status detail
  case "$file" in
    *.jsonl) ;;
    *)
      printf '%s\n' "unrecognized session format (not OMP JSONL)"
      return 1
      ;;
  esac
  if [ "$root_name" != omp-sessions ]; then
    printf '%s\n' "unrecognized session format (not an OMP session directory)"
    return 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf '%s\n' "cannot verify OMP session content (jq unavailable)"
    return 1
  fi
  size=$(wc -c < "$file" 2>/dev/null | tr -d '[:space:]') || size=
  case "$size" in
    ''|*[!0-9]*)
      printf '%s\n' "cannot read OMP session file size"
      return 1
      ;;
  esac
  if [ "$size" -eq 0 ]; then
    printf '%s\n' "empty OMP session file"
    return 1
  fi
  while :; do
    if [ "$window" -ge "$size" ]; then
      reached_start=1
      chunk=$(tail -c "$size" -- "$file" 2>/dev/null) || {
        printf '%s\n' "cannot read OMP session file"
        return 1
      }
      text=$chunk
    else
      chunk=$(tail -c "$window" -- "$file" 2>/dev/null) || {
        printf '%s\n' "cannot read OMP session file"
        return 1
      }
      # Drop a possibly partial first line; if the boundary is not in the rest,
      # the next window expands and includes it whole.
      case "$chunk" in
        *$'\n'*) text=${chunk#*$'\n'} ;;
        *) text='' ;;
      esac
    fi
    if [ -n "$text" ]; then
      if ! result=$(printf '%s' "$text" | jq -s -r --arg b "$boundary" '
        def iso_epoch:
          if type == "string" then
            (capture("^(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?<f>\\.[0-9]+)?Z$") // null) as $m
            | if $m == null then null
              else (($m.d + "Z") | fromdateiso8601) + (if $m.f then ($m.f | tonumber) else 0 end)
              end
          else null end;
        def after_boundary($ts):
          ($b | tonumber) as $bn
          | if ($b | contains(".")) then $ts > $bn else ($ts | floor) > $bn end;
        def entry_label:
          if (.type == "message") then
            "message role=" + ((.message.role // "unknown") | tostring)
          elif (.type == "custom") then
            "customType=" + ((.customType // "unknown") | tostring)
          else
            "entry type=" + ((.type // "unknown") | tostring)
          end;
        def ignorable:
          (.type == "model_usage")
          or (.type == "custom" and (.customType == "session_exit" or .customType == "todo_hud_state"));
        . as $entries
        | reduce range(length - 1; -1; -1) as $i (
            {done: false, status: "need_more", reason: "", saw_any: (length > 0)};
            if .done then .
            else
              $entries[$i] as $e
              | (if ($e | type) != "object" then
                   {kind: "refuse", reason: "non-object session entry"}
                 else
                   ($e.timestamp | iso_epoch) as $ts
                   | if $ts == null then
                       {kind: "refuse", reason: "entry missing or invalid timestamp"}
                     elif (after_boundary($ts) | not) then
                       {kind: "before"}
                     elif ($e | ignorable) then
                       {kind: "ignore"}
                     else
                       {kind: "refuse", reason: ("post-boundary " + ($e | entry_label))}
                     end
                 end) as $r
              | if $r.kind == "ignore" then .
                elif $r.kind == "before" then .done = true | .status = "ok" | .reason = ""
                else .done = true | .status = "refuse" | .reason = $r.reason
                end
            end
          )
        | if .status == "refuse" then .status + "\t" + .reason
          elif .status == "need_more" then .status + "\t" + (.saw_any | tostring)
          else "ok"
          end
      ' 2>/dev/null); then
        printf '%s\n' "unparseable JSONL session content"
        return 1
      fi
    else
      result=$'need_more\tfalse'
    fi
    status=${result%%$'\t'*}
    detail=${result#*$'\t'}
    if [ "$result" = "$status" ]; then
      detail=
    fi
    case "$status" in
      ok)
        return 0
        ;;
      refuse)
        printf '%s\n' "${detail:-post-boundary session activity}"
        return 1
        ;;
      need_more)
        if [ "$reached_start" = 1 ]; then
          if [ "$detail" = true ]; then
            return 0
          fi
          printf '%s\n' "unrecognized or empty OMP session content"
          return 1
        fi
        window=$((window * 2))
        ;;
      *)
        printf '%s\n' "unexpected session content decision (${status:-empty})"
        return 1
        ;;
    esac
  done
}
