#!/usr/bin/env bash
# Resolve a project's REGISTERED delivery posture and switches from the
# data/projects.md registry. This header is the one owner of the registry line
# format and of the switch vocabulary.
# Prints two words to stdout: "<mode> <yolo>" where mode is one of
# no-mistakes|direct-PR|local-only and yolo is on|off.
#
# MECHANICAL CONSUMERS ONLY. This answers "what posture did the captain register
# for this project", never "how does this task ship". A task's delivery mode and
# yolo are resolved by firstmate at intake and passed explicitly to
# bin/fm-brief.sh, bin/fm-spawn.sh, and bin/fm-promote.sh (AGENTS.md section 7).
# The consumers are bin/fm-fleet-sync.sh (skip local-only clones),
# bin/fm-home-seed.sh (refuse local-only seeding, run no-mistakes init), and
# bin/fm-spawn.sh's advisory registry-deviation notice. The --has query below
# has its own consumers, named with each switch.
#
# Registry line format (data/projects.md):
#   - <name> - <desc> (added <date>)                  -> no-mistakes off  (legacy default)
#   - <name> [<mode>] - <desc> (added <date>)          -> <mode> off
#   - <name> [<mode> +yolo] - <desc> (added <date>)    -> <mode> on
#   - <name> [<mode> +<switch>...] - <desc> (added <date>)
# Inside the brackets the mode, when present, comes first, and every other
# token is a +<word>. A bracket of switches alone, such as [+no-deploys], keeps
# the legacy default mode. <name> is the clone's directory name under
# projects/; the home's own firstmate repo is keyed by its checkout directory
# name, because every consumer looks a task up by the basename of the project
# path bin/fm-spawn.sh records as project=.
#
# Registered modes:
#   no-mistakes            full pipeline -> PR -> configured merge authority (default)
#   direct-PR              push + PR via gh-axi, no pipeline
#   local-only             local branch, no remote/PR, guarded local merge
#   no-mistakes-prod-only  a conditional policy, not a task mode: firstmate
#                          classifies each task's surface at intake (the
#                          project-management skill owns that classification).
#                          Mechanical output maps it to its most rigorous leg,
#                          no-mistakes, so sync, seeding, and init treat such a
#                          project as the remote-backed pipeline project it is.
# yolo (orthogonal) = merge authority only: when on, firstmate merges green,
#   in-scope work itself (AGENTS.md section 7).
#
# Switches (each restricts what firstmate and its workers may do for the
# project, and each is enforced in code by the script named):
#   +draft-until-merge-word  PRs stay draft until the captain's merge word:
#                          bin/fm-brief.sh tells the worker to open and keep a
#                          draft, bin/fm-pr-check.sh registers a draft instead of
#                          refusing it, and bin/fm-pr-merge.sh marks it ready
#                          only after the merge approval passes, then merges.
#   +no-deploys            deploys are the captain's: bin/fm-brief.sh states it
#                          in every ship and scout brief, and bin/fm-budget.sh,
#                          the live-ops step wrapper, refuses to scaffold or run
#                          any budgeted step for the project.
#   +never-auto-merge      bin/fm-pr-merge.sh refuses standing yolo authority, so
#                          every merge needs an approval naming the PR or task,
#                          even when the task records yolo=on.
#
# --raw prints the registered annotation unmapped, so a caller that must tell a
# conditional policy apart from a flat mode sees "no-mistakes-prod-only" itself.
#
# --has <switch> <project> exits 0 when the project's registry line carries
# +<switch>, and 1 when it does not, including an unregistered project or an
# absent registry; it prints nothing. <project> may be a path, whose basename
# is the registry key. A switch name outside the list above exits 2.
#
# An unknown/missing project or unknown mode falls back to "no-mistakes off" and warns
# to stderr, so a typo never silently drops the gate. An unknown +<word> warns
# too, so a typo'd switch is never silently ignored; an unknown mode keeps the
# project's switches, because every switch only restricts.
# Usage: fm-project-mode.sh [--raw] <project-name>
#        fm-project-mode.sh --has <switch> <project-name|project-path>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
REG="$DATA/projects.md"
KNOWN_SWITCHES="yolo draft-until-merge-word no-deploys never-auto-merge"
USAGE="usage: fm-project-mode.sh [--raw] <project-name> | --has <switch> <project-name|project-path>"
RAW=0
HAS=
case "${1:-}" in
  --raw) RAW=1; shift ;;
  --has)
    [ "$#" -eq 3 ] || { echo "$USAGE" >&2; exit 2; }
    HAS=$2
    case " $KNOWN_SWITCHES " in
      *" $HAS "*) [ "$HAS" != yolo ] && [ -n "$HAS" ] || { echo "$USAGE" >&2; exit 2; } ;;
      *) echo "error: unknown registry switch \"$HAS\"; known: ${KNOWN_SWITCHES#yolo }" >&2; exit 2 ;;
    esac
    shift 2
    ;;
esac
NAME=${1:?$USAGE}
if [ -n "$HAS" ]; then
  NAME=${NAME%/}
  NAME=${NAME##*/}
fi

if [ ! -f "$REG" ]; then
  [ -z "$HAS" ] || exit 1
  echo "warn: no registry at $REG; defaulting $NAME to no-mistakes off" >&2
  echo "no-mistakes off"
  exit 0
fi

# awk emits "<mode> <yolo> <switches>" (one line, switches comma-joined with
# leading and trailing commas) or nothing if the project is absent.
parsed=$(awk -v n="$NAME" '
  $1=="-" && $2==n {
    mode="no-mistakes"; yolo="off"; sw=",";
    if ($3 ~ /^\[/) {
      s="";
      for (i=3; i<=NF; i++) { s = s (s==""?"":" ") $i; if ($i ~ /\]$/) break }
      gsub(/^\[|\]$/, "", s);           # strip the surrounding brackets
      k = split(s, a, " ");
      if (a[1] != "" && a[1] !~ /^\+/) mode = a[1];
      for (j=1; j<=k; j++) if (a[j] ~ /^\+./) {
        w = substr(a[j], 2);
        if (w == "yolo") yolo="on"; else sw = sw w ",";
      }
    }
    print mode, yolo, sw; exit
  }
' "$REG")

if [ -z "$parsed" ]; then
  [ -z "$HAS" ] || exit 1
  echo "warn: project \"$NAME\" not in registry; defaulting to no-mistakes off" >&2
  echo "no-mistakes off"
  exit 0
fi

read -r mode yolo switches <<EOF
$parsed
EOF
if [ -n "$HAS" ]; then
  case "$switches" in
    *",$HAS,"*) exit 0 ;;
    *) exit 1 ;;
  esac
fi
for word in $(printf '%s' "$switches" | tr ',' ' '); do
  case " $KNOWN_SWITCHES " in
    *" $word "*) ;;
    *) echo "warn: unknown registry switch \"+$word\" for $NAME; known: ${KNOWN_SWITCHES#yolo }" >&2 ;;
  esac
done
case "$mode" in
  no-mistakes|direct-PR|local-only|no-mistakes-prod-only) ;;
  *) echo "warn: unknown mode \"$mode\" for $NAME; defaulting to no-mistakes off" >&2; mode=no-mistakes; yolo=off ;;
esac
case "$yolo" in on|off) ;; *) yolo=off ;; esac
# A conditional policy is not a task mode. Mechanical callers get its most
# rigorous leg; --raw callers get the annotation itself (see the header).
if [ "$RAW" -eq 0 ] && [ "$mode" = no-mistakes-prod-only ]; then
  mode=no-mistakes
fi
echo "$mode $yolo"
