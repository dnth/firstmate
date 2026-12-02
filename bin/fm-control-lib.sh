#!/usr/bin/env bash
# fm-control-lib.sh - the ONE executable owner of firstmate's agent lifecycle
# CONTROL-PLANE mechanics.
#
# Data plane vs control plane (captain-approved root architecture, 2026-07-13).
# bin/fm-send.sh is the DATA plane: conversational text for the agent to read,
# always routing-marked for a kind=secondmate target so the reply comes back
# through the status path. That marking is exactly right for a message and
# exactly wrong for a lifecycle command: a marked "/quit" arrives as ordinary
# chat ("[fm-from-firstmate] /quit") that the agent reasons ABOUT instead of
# executing. bin/fm-control.sh is the CONTROL plane: allowlisted lifecycle
# verbs addressed to an exact task id, with the per-harness mechanics owned
# here rather than improvised per harness in agent prose.
#
# This file owns four capability tables plus their pure artifact-path tables
# and nothing else. It has no side effects, runs no backend command, and reads
# no state, so it can be sourced by a test as a pure contract:
#
#   1. Verb allowlist. There is no arbitrary-text and no generic raw-key entry
#      point on the control plane; a caller either names an allowlisted verb or
#      is refused.
#   2. Per-harness control mechanics: which key interrupts a running turn, how
#      many times it must be sent, whether the composer needs clearing after
#      that key, which adapter-owned cancellation acknowledgement is observable,
#      which command exits the agent, and which task kinds the adapter is
#      verified to run. These are the empirically verified facts previously
#      carried only in the harness-adapters skill's per-adapter tables; that
#      skill now points here so one executable owner holds them, and
#      bin/fm-send.sh's --key path reads the same table rather than a second
#      copy of it.
#   3. Per-backend capability: which named keys a runtime backend can deliver,
#      and whether the backend has a recovery-grade agent-state classifier
#      (bin/fm-backend.sh's fm_backend_agent_state) able to PROVE that an agent
#      stopped. A verb whose postcondition cannot be proven on the recorded
#      backend is refused rather than performed blind.
#   4. In-session model switching: which harnesses and task kinds can change a
#      RUNNING session's model through a verified channel rather than a
#      relaunch. The channel's wire contract lives with its extension
#      (.omp/extensions/lib/fm-task-model-switch.ts), not here.
#
# `resume` is deliberately NOT a verb. It is not deterministic across the
# verified adapters: codex and grok resume only from a session id printed at
# exit, opencode resumes the most recent session for the cwd with --continue,
# and claude, pi, pi-signed, and kimi have no verified pane-resume contract at
# all. `relaunch` covers the same need deterministically for every adapter,
# because the brief on disk - not a harness-private session - is the durable
# instruction.

# The complete control-plane verb allowlist, one per line.
fm_control_verbs() {
  cat <<'EOF'
interrupt
exit
relaunch
switch-model
EOF
}

fm_control_verb_allowed() {  # <verb>
  case "${1-}" in
    interrupt|exit|relaunch|switch-model) return 0 ;;
  esac
  return 1
}

# Which harness and task kind can change a running session's model in place.
# Only an OMP ship or scout: its generated per-task extension carries the
# request channel. An OMP secondmate runs the primary adapter, which has none,
# and every other adapter has no verified in-session path at all.
fm_control_model_switch_supported() {  # <harness> <kind>
  [ "${1-}" = omp ] || return 1
  case "${2-}" in
    ship|scout) return 0 ;;
  esac
  return 1
}

# The harnesses whose control mechanics are verified. Mirrors AGENTS.md
# section 4's verified-adapter list; an unverified adapter is refused rather
# than guessed at, exactly as a spawn on it would be.
fm_control_harness_supported() {  # <harness>
  case "${1-}" in
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|agy) return 0 ;;
  esac
  return 1
}

# The harnesses verified for crewmate and scout DISPATCH: AGENTS.md section 4's
# verified-adapter list plus the crew-only hermes, devin, and agy adapters. This
# is a different set than fm_control_harness_supported (control-plane
# mechanics): cursor, gemini, and muse are spawn-capable but not
# dispatch-verified, while hermes and devin dispatch but have no control-plane
# mechanics. An unverified dispatch harness is refused rather than guessed at.
fm_dispatch_harnesses() {
  printf '%s\n' claude codex opencode pi pi-signed omp grok kimi hermes devin agy
}

fm_dispatch_harness_supported() {  # <harness>
  local harness
  while read -r harness; do
    [ "$harness" = "${1-}" ] && return 0
  done < <(fm_dispatch_harnesses)
  return 1
}

# The verified adapter a RECORDED harness value belongs to. Every table below
# is keyed by the exact verified adapter name, but a task launched from a raw
# command records the command's basename instead (bin/fm-spawn.sh derives
# harness= that way), which is why the spawn adapters match `claude*`, `muse*`,
# and friends. This is the one place that prefix rule is stated. `pi` and
# `pi-signed` are exact because a `pi*` prefix would swallow the signed adapter,
# and an unrecognized value returns nonzero rather than being guessed into a
# family.
fm_control_harness_family() {  # <recorded-harness>
  case "${1-}" in
    pi) printf 'pi' ;;
    pi-signed) printf 'pi-signed' ;;
    omp) printf 'omp' ;;
    # agy is exact for the same reason as omp: a short name whose prefix would
    # claim unrelated commands.
    agy) printf 'agy' ;;
    claude*) printf 'claude' ;;
    codex*) printf 'codex' ;;
    opencode*) printf 'opencode' ;;
    grok*) printf 'grok' ;;
    kimi*) printf 'kimi' ;;
    cursor*) printf 'cursor' ;;
    gemini*) printf 'gemini' ;;
    muse*) printf 'muse' ;;
    *) return 1 ;;
  esac
}

# Which task kinds an adapter is verified to run. muse, gemini, and agy are
# crewmate/scout adapters only: none has a primary supervision protocol here,
# and bin/fm-spawn.sh refuses a --secondmate launch on each. The control plane
# asks this BEFORE it stops anything, so an incompatible relaunch target is
# refused while the current agent is still running rather than after it has
# been stopped.
fm_control_harness_supports_kind() {  # <harness> <kind>
  local harness=${1-} kind=${2-}
  fm_control_harness_supported "$harness" || return 1
  case "$harness" in
    muse|gemini|agy) [ "$kind" != secondmate ] || return 1 ;;
  esac
  return 0
}

# The key that cancels a running turn. Escape for every adapter except grok,
# whose Esc only moves focus to the scrollback; grok cancels on Ctrl+C.
# gemini names its own key in the running turn's status row
# (`(esc to cancel, <n>s)`), and a single Escape was verified to cancel it.
# agy cancels on a single Escape too, printing `Interrupted` and returning its
# own agent_state to idle (verified live, agy 1.5.21).
fm_control_interrupt_key() {  # <harness>
  case "${1-}" in
    claude|codex|opencode|pi|pi-signed|omp|kimi|cursor|gemini|muse|agy) printf 'Escape' ;;
    grok) printf 'C-c' ;;
    *) return 1 ;;
  esac
}

# How many times the interrupt key must be delivered. OpenCode needs a double
# Escape; every other verified adapter interrupts on a single press.
fm_control_interrupt_repeat() {  # <harness>
  case "${1-}" in
    opencode) printf '2' ;;
    claude|codex|pi|pi-signed|omp|grok|kimi|cursor|gemini|muse|agy) printf '1' ;;
    *) return 1 ;;
  esac
}

# The key that must follow the interrupt key to leave the composer empty, or
# nothing when the adapter needs none. muse is the one verified adapter that
# RESTORES the cancelled prompt into its composer as real bright text, so an
# interrupt is not complete until Ctrl+U has cleared it; leaving it there would
# make the next submitted line - a steer, or this plane's own exit command -
# concatenate onto it. cursor was checked for exactly that behaviour and does
# NOT repollute: after a single Escape its composer shows only the `Add a
# follow-up` placeholder, so it needs no clear key. gemini was checked the
# same way and also does not repollute: after a single Escape it prints
# `Request cancelled.` and its composer shows only the `Type your message
# or @path/to/file` placeholder. agy does not repollute either: after a single
# Escape its composer shows a bare `>`. Prints the key or nothing;
# a harness with no verified mechanics returns nonzero, matching the tables
# above.
fm_control_interrupt_clear_key() {  # <harness>
  case "${1-}" in
    muse) printf 'C-u' ;;
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|agy) ;;
    *) return 1 ;;
  esac
}

fm_control_interrupt_ack_source() {  # <harness>
  case "${1-}" in
    muse) printf 'muse-session-terminal' ;;
    # cursor's transcript DOES type an aborted close, but its write latency
    # after an interrupt was measured as variable - sometimes seconds, sometimes
    # not within 20 - so a cancellation claim built on it would be unreliable.
    # Normal turn completion is prompt, which is what the busy fold depends on.
    claude|codex|opencode|pi|pi-signed|omp|grok|kimi|cursor|gemini|agy) printf 'none' ;;
    *) return 1 ;;
  esac
}

# The command that exits the agent from its own composer.
fm_control_exit_command() {  # <harness>
  case "${1-}" in
    claude|opencode|grok|kimi|cursor|muse|omp|agy) printf '/exit' ;;
    codex|pi|pi-signed|gemini) printf '/quit' ;;
    *) return 1 ;;
  esac
}

# The pid recorded as the owner of an OMP second mate's home session, or
# nothing when the home names none. bin/fm-spawn.sh refuses a second mate launch
# while that pid is still alive, so it is also the process whose absence has to
# be proven before this function may retire anything.
fm_control_omp_home_owner_pid() {  # <home-state>
  local home_state=$1 pid=""
  if [ -f "$home_state/.lock" ] && [ ! -L "$home_state/.lock" ]; then
    pid=$(cat "$home_state/.lock" 2>/dev/null) || return 1
  fi
  case "$pid" in
    ''|*[!0-9]*|0*|1) return 1 ;;
  esac
  printf '%s' "$pid"
}

# Only ESRCH proves absence. A failed probe can also mean EPERM or an
# unavailable probe command; keep those owners and their artifacts untouched.
fm_control_omp_owner_absent() {  # <probe-command> <pid> <owner-description>
  local probe_cmd=$1 pid=$2 description=$3 probe_output
  if probe_output=$(LC_ALL=C "$probe_cmd" -0 "$pid" 2>&1); then
    printf 'error: OMP %s owner is still live; refusing relaunch\n' "$description" >&2
    return 1
  fi
  case "$probe_output" in
    *'No such process'*) return 0 ;;
    *)
      printf 'error: OMP %s owner is unverifiable; refusing relaunch\n' "$description" >&2
      return 1
      ;;
  esac
}

# Retire OMP session artifacts only after the prior session is absent and its
# primary marker is tied to this home, this runtime, and a known extension
# closure. A stale marker is not disposable just because its recorded PID is
# dead: foreign, malformed, or unexplained state must keep refusing relaunch.
#
# FM_RESTART_STOP_CMD overrides kill for absence probes only, invoked as
# "<cmd> -0 <pid>"; it never receives a stop signal request here.
fm_control_omp_secondmate_prepare_relaunch() {  # <state> <id> <worktree> <backend> <target> <meta>
  local state=$1 id=$2 worktree=$3 backend=$4 target=$5 meta=$6 omp_state
  local stop_cmd owner_pid marker marker_pid
  local expected_bun expected_bin current_version head committed_version lib_dir lock_present
  omp_state=$(fm_backend_agent_state "$backend" "$target" "$meta" 2>/dev/null || printf 'unreadable')
  case "$omp_state" in
    missing) ;;
    dead)
      fm_backend_kill "$backend" "$target" || return 1
      omp_state=$(fm_backend_agent_state "$backend" "$target" "$meta" 2>/dev/null || printf 'unreadable')
      [ "$omp_state" = missing ] || return 1
      ;;
    *) return 1 ;;
  esac
  stop_cmd=${FM_RESTART_STOP_CMD:-kill}
  [ -d "$state" ] && [ ! -L "$state" ] \
    && [ -d "$worktree/state" ] && [ ! -L "$worktree/state" ] \
    || { printf 'error: OMP home state is not an ordinary directory; refusing relaunch\n' >&2; return 1; }

  marker="$worktree/state/.omp-primary-extension-loaded"
  marker_pid=
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] \
      || { printf 'error: OMP primary marker is not an ordinary file; refusing relaunch\n' >&2; return 1; }
    lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || return 1
    # shellcheck source=bin/fm-primary-watch-version-lib.sh
    . "$lib_dir/fm-primary-watch-version-lib.sh" || return 1
    # shellcheck source=bin/fm-omp-process-lib.sh
    . "$lib_dir/fm-omp-process-lib.sh" || return 1
    fm_omp_primary_marker_read "$marker" \
      || { printf 'error: OMP primary marker is malformed; refusing relaunch\n' >&2; return 1; }
    marker_pid=$FM_OMP_MARKER_PID
    case "$marker_pid" in
      0|1|0*|*[!0-9]*)
        printf 'error: OMP primary marker has an invalid owner PID; refusing relaunch\n' >&2
        return 1
        ;;
    esac
    expected_bun=$(fm_meta_get "$meta" omp_bun 2>/dev/null || true)
    expected_bin=$(fm_meta_get "$meta" omp_bin 2>/dev/null || true)
    if [ -z "$expected_bun" ] || [ -z "$expected_bin" ] \
      || [ "$FM_OMP_MARKER_BUN" != "$expected_bun" ] \
      || [ "$FM_OMP_MARKER_BIN" != "$expected_bin" ]; then
      printf 'error: OMP primary marker runtime does not match the recorded home; refusing relaunch\n' >&2
      return 1
    fi
    current_version=$(fm_primary_watch_version "$worktree/.omp/extensions/fm-primary-omp.ts" "$worktree" 2>/dev/null) \
      || { printf 'error: current OMP primary closure is unreadable; refusing relaunch\n' >&2; return 1; }
    if [ "$FM_OMP_MARKER_VERSION" != "$current_version" ]; then
      head=$(git -C "$worktree" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) \
        || { printf 'error: OMP home HEAD is unverifiable; refusing relaunch\n' >&2; return 1; }
      committed_version=$(fm_omp_primary_version_at_commit "$worktree" "$head" 2>/dev/null) \
        || { printf 'error: committed OMP primary closure is unreadable; refusing relaunch\n' >&2; return 1; }
      [ "$committed_version" = "$current_version" ] \
        || { printf 'error: OMP primary closure differs from the recorded home revision; refusing relaunch\n' >&2; return 1; }
      fm_omp_primary_version_fast_forwarded_from "$worktree" "$FM_OMP_MARKER_VERSION" >/dev/null 2>&1 \
        || { printf 'error: OMP primary marker version is not explained by recorded fast-forward history; refusing relaunch\n' >&2; return 1; }
    fi
  fi

  lock_present=0
  if [ -e "$worktree/state/.lock" ] || [ -L "$worktree/state/.lock" ]; then
    lock_present=1
  fi
  if owner_pid=$(fm_control_omp_home_owner_pid "$worktree/state"); then
    if [ -n "$marker_pid" ]; then
      fm_control_omp_owner_absent "$stop_cmd" "$marker_pid" 'primary marker' || return 1
    fi
    fm_control_omp_owner_absent "$stop_cmd" "$owner_pid" 'home lock' || return 1
  elif [ "$lock_present" -eq 1 ] || [ -n "$marker_pid" ]; then
    printf 'error: OMP home lock owner is unverifiable; refusing relaunch\n' >&2
    return 1
  fi
  rm -f -- "$state/$id.omp-ext.ts" "$state/$id.omp-ready" \
    "$state/$id.omp-started" "$worktree/state/.omp-primary-extension-loaded"
}

# Which named keys a backend adapter can deliver. Every session provider
# normalizes Enter, Ctrl+C, and the Ctrl+U composer clear; Orca's terminal API
# exposes only an interrupt and an Enter, so it can deliver neither Escape nor
# Ctrl+U (bin/backends/orca.sh's fm_backend_orca_send_key).
fm_control_backend_supports_key() {  # <backend> <key>
  local backend=${1-} key=${2-}
  case "$backend" in
    tmux|herdr|zellij|cmux)
      case "$key" in Escape|Enter|C-c|C-u) return 0 ;; esac
      ;;
    orca)
      case "$key" in Enter|C-c) return 0 ;; esac
      ;;
  esac
  return 1
}

# Whether <backend> has a recovery-grade agent-state classifier. Only tmux and
# herdr implement fm_backend_agent_state; zellij, orca, and cmux report
# `unverified`, so no reading of theirs can prove an agent stopped. The control
# plane refuses a stop-proving verb there instead of reporting an unprovable
# transition as success.
fm_control_backend_state_verified() {  # <backend>
  case "${1-}" in
    tmux|herdr) return 0 ;;
  esac
  return 1
}
