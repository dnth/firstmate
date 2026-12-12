#!/usr/bin/env bash
# fm-capacity.sh - report open lanes and host headroom for queued-work dispatch.
#
# Usage: fm-capacity.sh [--local] [--help]
#
# Read-only: it reads this home's state/*.meta, optional config/lane-capacity,
# and data/secondmates.md, then probes the host. It never writes to the home,
# spawns a worker, or takes a lock. Every external probe that could hang is
# bounded through bin/fm-timeout-lib.sh, so an offline host or a stuck Docker
# daemon costs at most its bound, never a hang.
#
# Output: the first line is machine-readable, one space-separated key=value
# list in this fixed order:
#   capacity: free_lanes=<N|unknown> reason=<reason> lanes=<N> target=<N|none|invalid>
#     secondmates=<N> load1=<X|unknown> cores=<N|unknown>
#     mem_free_pct=<N|unknown> disk_free_mb=<N|unknown>
#     load5=<X|unknown> load15=<X|unknown> qa_stacks=<N|unknown>
#     at=<YYYY-MM-DDTHH:MM:SSZ>
# (one physical line). A short human summary follows it, then one row per
# remote second mate unless --local is given.
#
# at is the UTC time the host was probed, so a reading is never mistaken for
# a fresh one later. qa_stacks counts running Docker Compose projects named
# ifc-qa-* (the per-run QA stacks); it is unknown when docker is absent,
# fails, or does not answer within 2 seconds.
#
# Remote rows: for every remote record in data/secondmates.md this runs
# `fm-on.sh <id> fm-capacity.sh --local` on that host, bounded by
# FM_CAPACITY_REMOTE_TIMEOUT seconds (a positive integer, default 5), and
# prints exactly one row per record:
#   remote <id>: capacity: ...          the remote host's own first line
#   remote <id>: unreachable (<why>)    the bound was hit, or ssh exited 255
#   remote <id>: stale (<why>)          the remote entrypoint answered but the
#                                       configured remote code root has no
#                                       fm-capacity.sh, because that root
#                                       predates it; /updatefirstmate
#                                       (bin/fm-update.sh) advances it
#   remote <id>: failed (exit <N>: <last output line>)
#                                       any other failure
# --local skips remote rows; remote invocations always pass it, so a remote
# home's own registry is never followed.
#
# lanes counts task metadata records whose kind is not secondmate (ship and
# scout work, including records not yet reconciled after an endpoint died).
# secondmates counts persistent secondmates separately; they hold no lane.
#
# target comes only from config/lane-capacity: one non-negative integer, the
# number of concurrent lanes this home should run. Absent means no target, so
# free_lanes=unknown reason=no-target and the counts are still printed; the
# script never invents a target. A malformed file reports target=invalid
# reason=invalid-target, names the problem on stderr, and exits 1.
#
# With a target, free_lanes is target minus lanes (never below 0), unless the
# host is constrained, in which case free_lanes=0 and reason names every
# constraint, comma-separated, in the order cpu,memory,disk:
#   cpu     1-minute load average >= logical cores
#   memory  free-memory percentage < 10
#   disk    free space on the filesystem holding FM_HOME < 5120 MB
# Otherwise reason is ok when free_lanes > 0 and full when it is 0.
# The human "Constrained" hold line is printed only when config/lane-capacity
# exists; without it the report is counts and host figures only, with no
# dispatch advice.
#
# Probes degrade gracefully: an unavailable probe prints unknown and its
# constraint is not evaluated. Darwin reads sysctl (vm.loadavg,
# kern.memorystatus_level, hw.logicalcpu); other systems read /proc/loadavg
# and /proc/meminfo (MemAvailable/MemTotal); cores come from getconf with a
# sysctl fallback; disk comes from df -Pk; qa_stacks comes from docker ps.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE, and
# FM_DATA_OVERRIDE resolve the home exactly as the other bin/ scripts do.
#
# Exit status: 0 on a report, 1 on an invalid config/lane-capacity, 2 on a
# usage error. A remote row never changes the exit status.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

MEM_FREE_MIN_PCT=10
DISK_FREE_MIN_MB=5120
QA_PROBE_TIMEOUT=2
REMOTE_TIMEOUT=${FM_CAPACITY_REMOTE_TIMEOUT:-5}

usage() { echo "usage: fm-capacity.sh [--local] [--help]" >&2; exit 2; }

local_only=0
for arg in "$@"; do
  case "$arg" in
    -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    --local) local_only=1 ;;
    *) usage ;;
  esac
done
case "$REMOTE_TIMEOUT" in
  ''|*[!0-9]*|0) echo "fm-capacity: FM_CAPACITY_REMOTE_TIMEOUT must be a positive integer: $REMOTE_TIMEOUT" >&2; exit 2 ;;
esac

is_uint() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
}

# --- lanes ------------------------------------------------------------------
lanes=0
secondmates=0
for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  if grep -qx 'kind=secondmate' "$meta" 2>/dev/null; then
    secondmates=$((secondmates + 1))
  else
    lanes=$((lanes + 1))
  fi
done

target=none
target_error=
if [ -e "$CONFIG/lane-capacity" ]; then
  raw=$(sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "$CONFIG/lane-capacity" 2>/dev/null) || raw=
  if is_uint "$raw" && [ "${#raw}" -le 9 ]; then
    target=$((10#$raw))
  else
    target=invalid
    target_error="config/lane-capacity must hold one non-negative integer"
  fi
fi

# --- host probes ------------------------------------------------------------
at=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || at=unknown
os=$(uname -s 2>/dev/null) || os=unknown

load_or_unknown() {
  case "$1" in [0-9]*) printf '%s\n' "$1" ;; *) echo unknown ;; esac
}
if [ "$os" = Darwin ]; then
  loadavg=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}')
else
  loadavg=$(cat /proc/loadavg 2>/dev/null)
fi
# shellcheck disable=SC2086 # split the load averages into fields
set -f -- $loadavg
set +f
load1=$(load_or_unknown "${1:-}")
load5=$(load_or_unknown "${2:-}")
load15=$(load_or_unknown "${3:-}")

cores=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || cores=
is_uint "$cores" || cores=$(sysctl -n hw.logicalcpu 2>/dev/null) || cores=
is_uint "$cores" && [ "$cores" -gt 0 ] || cores=unknown

mem_free_pct=unknown
if [ "$os" = Darwin ]; then
  v=$(sysctl -n kern.memorystatus_level 2>/dev/null)
else
  v=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if (t > 0 && a != "") printf "%d", a * 100 / t}' /proc/meminfo 2>/dev/null)
fi
is_uint "$v" && mem_free_pct=$v

disk_free_mb=unknown
v=$(df -Pk "$FM_HOME" 2>/dev/null | awk 'NR==2{print int($4 / 1024)}')
is_uint "$v" && disk_free_mb=$v

qa_stacks=unknown
if command -v docker >/dev/null 2>&1 &&
  v=$(fm_run_timed "$QA_PROBE_TIMEOUT" docker ps --filter label=com.docker.compose.project \
    --format '{{.Label "com.docker.compose.project"}}' 2>/dev/null </dev/null); then
  qa_stacks=$(printf '%s\n' "$v" | awk '/^ifc-qa-/ && !seen[$0]++ {n++} END{print n + 0}')
fi

# --- verdict ----------------------------------------------------------------
constraints=
add_constraint() { constraints=${constraints:+$constraints,}$1; }
if [ "$load1" != unknown ] && [ "$cores" != unknown ] &&
  awk -v l="$load1" -v c="$cores" 'BEGIN{exit !(l >= c)}'; then
  add_constraint cpu
fi
[ "$mem_free_pct" != unknown ] && [ "$mem_free_pct" -lt "$MEM_FREE_MIN_PCT" ] && add_constraint memory
[ "$disk_free_mb" != unknown ] && [ "$disk_free_mb" -lt "$DISK_FREE_MIN_MB" ] && add_constraint disk

free_lanes=unknown
case "$target" in
  none) reason=no-target ;;
  invalid) reason=invalid-target ;;
  *)
    free_lanes=$((target - lanes))
    [ "$free_lanes" -ge 0 ] || free_lanes=0
    if [ -n "$constraints" ]; then
      free_lanes=0
      reason=$constraints
    elif [ "$free_lanes" -gt 0 ]; then
      reason=ok
    else
      reason=full
    fi
    ;;
esac

printf 'capacity: free_lanes=%s reason=%s lanes=%s target=%s secondmates=%s load1=%s cores=%s mem_free_pct=%s disk_free_mb=%s load5=%s load15=%s qa_stacks=%s at=%s\n' \
  "$free_lanes" "$reason" "$lanes" "$target" "$secondmates" "$load1" "$cores" "$mem_free_pct" "$disk_free_mb" \
  "$load5" "$load15" "$qa_stacks" "$at"

case "$target" in
  none) echo "Lanes: $lanes running, no target set (config/lane-capacity absent)." ;;
  invalid) echo "Lanes: $lanes running, target unreadable ($target_error)." ;;
  *) echo "Lanes: $lanes running of $target target, $free_lanes open." ;;
esac
[ "$secondmates" -eq 0 ] || echo "Secondmates: $secondmates (hold no lane)."
mem_text="${mem_free_pct}%"; [ "$mem_free_pct" != unknown ] || mem_text=unknown
disk_text="$disk_free_mb MB"; [ "$disk_free_mb" != unknown ] || disk_text=unknown
echo "Host at $at: load $load1/$load5/$load15 (1/5/15 min) on $cores cores, memory free $mem_text, disk free $disk_text, ifc-qa stacks $qa_stacks."
[ "$target" = none ] || [ -z "$constraints" ] || echo "Constrained: $constraints - hold new dispatch until it clears."

# --- remote second mates ----------------------------------------------------
remote_row() {  # <id>
  local id=$1 out rc=0 row detail stale=0
  out=$(fm_run_timed "$REMOTE_TIMEOUT" env FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" \
    "$SCRIPT_DIR/fm-on.sh" "$id" fm-capacity.sh --local 2>&1 </dev/null) || rc=$?
  row=$(printf '%s\n' "$out" | grep -m1 '^capacity: ')
  detail=$(printf '%s\n' "$out" | grep -v '^[[:space:]]*$' | tail -1 | cut -c1-160)
  # bin/fm-remote-entrypoint.sh refuses a command its configured root lacks
  # with exactly this line and exit 64.
  case "$rc:$detail" in
    '64:error: command is not a genuine executable in the configured remote root: fm-capacity.sh') stale=1 ;;
  esac
  if [ -n "$row" ]; then
    echo "remote $id: $row"
  elif fm_timed_out "$rc"; then
    echo "remote $id: unreachable (no answer within ${REMOTE_TIMEOUT}s)"
  elif [ "$rc" -eq 255 ]; then
    echo "remote $id: unreachable (ssh exit 255${detail:+: $detail})"
  elif [ "$stale" -eq 1 ]; then
    echo "remote $id: stale (its Firstmate code root has no fm-capacity.sh; run /updatefirstmate to advance it)"
  else
    echo "remote $id: failed (exit $rc${detail:+: $detail})"
  fi
}
if [ "$local_only" -eq 0 ] && [ -f "$DATA/secondmates.md" ] && [ ! -L "$DATA/secondmates.md" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    secondmate_registry_parse_line "$line" || continue
    [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || continue
    remote_row "$SECONDMATE_REGISTRY_ID"
  done < "$DATA/secondmates.md"
fi

if [ -n "$target_error" ]; then
  echo "fm-capacity: $target_error" >&2
  exit 1
fi
exit 0
