#!/usr/bin/env bash
# List upstream commits not on this fork's main that touch fork-relevant areas.
#
# Usage:
#   fm-upstream-port-candidates.sh [--repo <dir>] [--main <ref>] [--upstream <ref>]
#     [--since <ref>] [--state-dir <dir>] [--record] [--top <n>]
#
# The fork's upstream is expected to be fetched as ref upstream/main (or the
# --upstream ref given). The script is read-only over git state: it never
# fetches, and it writes its digest watermark only with --record.
#
# What it selects:
#   Commits on <upstream> that are not reachable from <main> and, when a
#   watermark or --since is present, not reachable from that commit either.
#   Merge commits are skipped; upstream's GitHub PR commits are single-parent.
#   Each commit is kept only when it touches an area this fork runs:
#   watcher, spawn and teardown, OMP, herdr, agy, the ext bridge and Discord,
#   quota and dispatch, and second mates.  A commit touching one of those
#   paths, or whose subject names one, matches that area.
#   Commits are dropped as already ported when the fork log on <main> names the
#   upstream commit's short SHA (marker) or repeats its normalized subject
#   (log).  A not-ported note naming a PR number is deliberately not a match.
#
# Ranking (deterministic):
#   score = 4 when the commit changes source code
#         + 2 per matched area
#         + 1 when the commit changes tests
#   Ties break by newer commit timestamp, then by full SHA ascending.
#
# Output is one JSON document (schema fm-upstream-port-candidates.v1) naming
# the resolved main/upstream commits, the since commit (or null), the watermark
# path, the examined count, the ranked candidates with areas/files/score/PR
# URL, and excluded counts for already_ported and off_area commits.
# --record writes the resolved upstream commit to
# state/upstream-port-candidates.last-digest (mode 0600) after validation, so
# the next digest starts after the commits this one presented.  --since
# overrides the watermark for that run; --top limits printed candidates while
# keeping total.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

TMP_DIR=
RECORD_TMP=
cleanup() {
  [ -z "$TMP_DIR" ] || rm -rf -- "$TMP_DIR"
  [ -z "$RECORD_TMP" ] || rm -f -- "$RECORD_TMP"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

usage() {
  cat >&2 <<'EOF'
usage: fm-upstream-port-candidates.sh [--repo <dir>] [--main <ref>] [--upstream <ref>]
         [--since <ref>] [--state-dir <dir>] [--record] [--top <n>]
EOF
}

help() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

die() {
  printf 'fm-upstream-port-candidates: %s\n' "$1" >&2
  exit "${2:-1}"
}

REPO="$FM_ROOT"
MAIN_REF=main
UPSTREAM_REF=upstream/main
SINCE=
STATE_DIR_OVERRIDE=
RECORD=0
TOP=0
WATERMARK_REL=upstream-port-candidates.last-digest

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo|--main|--upstream|--since|--state-dir|--top)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      case "$1" in
        --repo) REPO=$2 ;;
        --main) MAIN_REF=$2 ;;
        --upstream) UPSTREAM_REF=$2 ;;
        --since) SINCE=$2 ;;
        --state-dir) STATE_DIR_OVERRIDE=$2 ;;
        --top) TOP=$2 ;;
      esac
      shift 2
      ;;
    --record)
      RECORD=1
      shift
      ;;
    --help|-h)
      help
      exit 0
      ;;
    *)
      printf 'fm-upstream-port-candidates: unknown argument: %s\n' "$1" >&2
      usage
      exit 2
      ;;
  esac
done

case "$TOP" in
  ''|*[!0-9]*) die "--top must be a non-negative integer" 2 ;;
esac
[ -n "$STATE_DIR_OVERRIDE" ] && STATE=$STATE_DIR_OVERRIDE
WATERMARK="$STATE/$WATERMARK_REL"

command -v jq >/dev/null 2>&1 || die "jq is required"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $REPO"

main_commit=$(git -C "$REPO" rev-parse --verify --quiet "${MAIN_REF}^{commit}") \
  || die "main ref '$MAIN_REF' is unavailable"
upstream_commit=$(git -C "$REPO" rev-parse --verify --quiet "${UPSTREAM_REF}^{commit}") \
  || die "upstream ref '$UPSTREAM_REF' is unavailable (run: git fetch upstream)"

# The watermark records the upstream commit the last digest covered.  A
# malformed watermark fails closed instead of silently widening the range.
if [ -z "$SINCE" ] && [ -f "$WATERMARK" ]; then
  SINCE=$(sed -n '1{s/[[:space:]]//g;p;q;}' "$WATERMARK")
fi
since_commit=
if [ -n "$SINCE" ]; then
  since_commit=$(git -C "$REPO" rev-parse --verify --quiet "${SINCE}^{commit}") \
    || die "since ref '$SINCE' is unavailable"
fi

upstream_url=$(git -C "$REPO" remote get-url upstream 2>/dev/null || true)
upstream_slug=$(printf '%s\n' "$upstream_url" \
  | sed -nE 's#.*github\.com[:/]([^/]+)/([^/.]+)(\.git)?$#\1/\2#p' | head -1)

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-upstream-port.XXXXXX") || die "could not create a temporary directory"
FORK_LOG="$TMP_DIR/fork-log.txt"
FORK_SUBJECTS="$TMP_DIR/fork-subjects.txt"
COMMIT_LOG="$TMP_DIR/commits.txt"
CANDIDATE_ROWS="$TMP_DIR/candidates.rows"
RANK_RAW="$TMP_DIR/rank.raw"
RANK_SORTED="$TMP_DIR/rank.sorted"

: > "$CANDIDATE_ROWS"

# Fork log corpus for already-ported marker lookup and normalized-subject lookup.
git -C "$REPO" log --format='%s%n%b' "$main_commit" > "$FORK_LOG" \
  || die "could not read the fork log for $MAIN_REF"

canonical_subject() {
  local s=${1,,}
  if [[ $s =~ [[:space:]]+\(#?[0-9]+\)[[:space:]]*$ ]]; then
    s=${s%"${BASH_REMATCH[0]}"}
  fi
  if [[ $s =~ ^[a-z0-9_-]+(\([^\)]*\))?\!?:[[:space:]]+ ]]; then
    s=${s#"${BASH_REMATCH[0]}"}
  fi
  s=${s//[^a-z0-9]/ }
  while [[ $s == *"  "* ]]; do s=${s//  / }; done
  s=${s# }
  s=${s% }
  printf '%s' "$s"
}

git -C "$REPO" log --format='%s' "$main_commit" \
  | tr '[:upper:]' '[:lower:]' \
  | sed -E \
    -e 's/[[:space:]]+\(#?[0-9]+\)[[:space:]]*$//' \
    -e 's/^[a-z0-9_-]+(\([^)]*\))?!?:[[:space:]]+//' \
    -e 's/[^a-z0-9]+/ /g' \
    -e 's/^ +//' \
    -e 's/ +$//' \
    -e 's/  +/ /g' > "$FORK_SUBJECTS" || die "could not index fork commit subjects"

area_names=(
  "watcher"
  "spawn-teardown"
  "omp"
  "herdr"
  "agy"
  "ext-bridge-discord"
  "quota-dispatch"
  "secondmates"
)
area_path_res=(
  '(^|/)(fm-watch[^/]*|fm-wake-lib\.sh|fm-primary-watch[^/]*|fm-supervision[^/]*|fm-turnend[^/]*|fm-afk-[^/]*|fm-wedge-alarm[^/]*|fm-claude-stop-autoarm[^/]*|fm-busy-[^/]*|fm-classify-lib\.sh)$|^\.omp/extensions/fm-fleet-hooks'
  '^bin/(fm-spawn\.sh|fm-teardown\.sh|fm-brief\.sh|fm-promote[^/]*\.sh|fm-pane-autoclose\.sh|fm-worktree-clean-lib\.sh|fm-backend\.sh|fm-backend-hometag-lib\.sh|fm-control\.sh|fm-stall-recovery\.sh)$|^tests/(fm-spawn|fm-teardown|fm-brief|fm-promote|fm-pane-autoclose|fm-worktree|fm-control|fm-stall-recovery)[^/]*\.test\.sh$'
  '(^|/)\.omp/|(^|/)omp[^/]*|(^|/)fm-omp[^/]*'
  '(^|/)herdr[^/]*|(^|/)fm-herdr[^/]*'
  '(^|/)agy[^/]*|(^|/)fm-agy[^/]*|antigravity'
  '(^|/)fm-ext-[^/]*|(^|/)hermes-gateway-firstmate-comms/|(^|/)discord[^/]*|^bin/fm-hermes-sandbox\.sh$'
  '(^|/)fm-quota-[^/]*|(^|/)fm-dispatch-[^/]*|(^|/)fm-harness[^/]*|(^|/)fm-vendor-auth-probe\.sh$|(^|/)fm-pi-compatible[^/]*'
  '(^|/)fm-secondmate[^/]*|(^|/)fm-remote-[^/]*|(^|/)fm-home-seed\.sh$|(^|/)fm-runpod[^/]*|(^|/)fm-on[^/]*|(^|/)fm-ff-lib\.sh$|(^|/)fm-config-push\.sh$|(^|/)fm-config-inherit-lib\.sh$|(^|/)fm-pending-reply-lib\.sh$|(^|/)fm-procevent-remote-reply\.sh$|(^|/)fm-capacity\.sh$|(^|/)fm-parent-channel-lib\.sh$|(^|/)fm-secondmate-parent-lib\.sh$'
)
area_subject_res=(
  '\bwatch(er|ers)?\b|\bwake\b|\bsupervisor\b'
  '\bspawn(s|ed|ing)?\b|\bteardown\b|\brelaunch(es|ed|ing)?\b|\bfm-control\b'
  '\bomp\b'
  '\bherdr\b'
  '\bagy\b|\bantigravity\b'
  '\bdiscord\b|\bext[- ]bridge\b|\bcommunication officer\b|\bhermes gateway\b'
  '\bquota\b|\bdispatch\b'
  '\bsecondmate\b|\bsecond[- ]mate\b|\bremote job\b|\brunpod\b'
)

examined=0
already_ported=0
off_area=0
cand_sha=()
cand_ctime=()
cand_subject=()
cand_score=()
cand_areas=()
cand_files=()
cand_pr=()
cand_pr_url=()

cur_sha=
cur_ctime=
cur_subject=
cur_files=()

flush_commit() {
  [ -n "$cur_sha" ] || return 0
  local short canon subject_lower area_list area_count idx area_i area_match
  local f has_source has_test score pr pr_url
  short=${cur_sha:0:8}
  subject_lower=$(printf '%s' "$cur_subject" | tr '[:upper:]' '[:lower:]')
  examined=$((examined + 1))

  area_list=
  area_count=0
  for area_i in "${!area_names[@]}"; do
    area_match=0
    if [[ $subject_lower =~ ${area_subject_res[$area_i]} ]]; then
      area_match=1
    else
      for f in "${cur_files[@]}"; do
        if [[ $f =~ ${area_path_res[$area_i]} ]]; then
          area_match=1
          break
        fi
      done
    fi
    if [ "$area_match" -eq 1 ]; then
      area_list+="${area_names[$area_i]}"$'\x1e'
      area_count=$((area_count + 1))
    fi
  done

  if [ "$area_count" -eq 0 ]; then
    off_area=$((off_area + 1))
    cur_sha=
    return 0
  fi

  if grep -qiE "(^|[^0-9a-f])${short}([^0-9a-f]|$)" "$FORK_LOG"; then
    already_ported=$((already_ported + 1))
    cur_sha=
    return 0
  fi
  canon=$(canonical_subject "$cur_subject")
  if [ -n "$canon" ] && grep -Fxq -- "$canon" "$FORK_SUBJECTS"; then
    already_ported=$((already_ported + 1))
    cur_sha=
    return 0
  fi

  has_source=0
  has_test=0
  for f in "${cur_files[@]}"; do
    case "$f" in
      bin/*|.omp/*|contrib/*|.agents/*|skills/*|adapter/*) has_source=1 ;;
      tests/*) has_test=1 ;;
    esac
  done

  score=$((area_count * 2))
  [ "$has_source" -eq 0 ] || score=$((score + 4))
  [ "$has_test" -eq 0 ] || score=$((score + 1))

  pr=$(printf '%s\n' "$cur_subject" | sed -nE 's/.*\(#([0-9]+)\)[[:space:]]*$/\1/p')
  pr_url=
  if [ -n "$pr" ] && [ -n "$upstream_slug" ]; then
    pr_url="https://github.com/${upstream_slug}/pull/${pr}"
  fi

  idx=${#cand_sha[@]}
  cand_sha[idx]=$cur_sha
  cand_ctime[idx]=$cur_ctime
  cand_subject[idx]=$cur_subject
  cand_score[idx]=$score
  cand_areas[idx]=$area_list
  IFS=$'\x1e' cand_files[idx]="${cur_files[*]}"
  cand_pr[idx]=${pr:-null}
  cand_pr_url[idx]=$pr_url
  cur_sha=
}

git -C "$REPO" log --no-merges --format=$'\x1e%H\t%ct\t%s' --name-only \
  "$UPSTREAM_REF" "^$MAIN_REF" ${since_commit:+"^$since_commit"} > "$COMMIT_LOG" \
  || die "could not read upstream commits"

while IFS= read -r line; do
  if [[ $line == $'\x1e'* ]]; then
    flush_commit
    body=${line#$'\x1e'}
    IFS=$'\t' read -r cur_sha cur_ctime cur_subject <<< "$body"
    cur_files=()
  elif [ -n "$line" ]; then
    cur_files+=("$line")
  fi
done < "$COMMIT_LOG"
flush_commit

: > "$RANK_RAW"
for idx in "${!cand_sha[@]}"; do
  printf '%s\t%s\t%s\t%s\n' \
    "${cand_score[$idx]}" "${cand_ctime[$idx]}" "${cand_sha[$idx]}" "$idx" >> "$RANK_RAW"
done
LC_ALL=C sort -t $'\t' -k1,1nr -k2,2nr -k3,3 "$RANK_RAW" > "$RANK_SORTED" \
  || die "could not rank candidates"

while IFS=$'\t' read -r _score _ctime _sha idx; do
  [ -n "$idx" ] || continue
  printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\n' \
    "${cand_score[$idx]}" "${cand_sha[$idx]}" "${cand_subject[$idx]}" \
    "${cand_areas[$idx]}" "${cand_pr[$idx]}" "${cand_pr_url[$idx]}" \
    "${cand_files[$idx]}" >> "$CANDIDATE_ROWS" || die "could not write candidate rows"
done < "$RANK_SORTED"

output=$(jq -n \
  --arg schema "fm-upstream-port-candidates.v1" \
  --arg main_ref "$MAIN_REF" \
  --arg main_commit "$main_commit" \
  --arg upstream_ref "$UPSTREAM_REF" \
  --arg upstream_commit "$upstream_commit" \
  --arg since "${since_commit:-}" \
  --arg watermark "$WATERMARK" \
  --argjson examined "$examined" \
  --argjson already_ported "$already_ported" \
  --argjson off_area "$off_area" \
  --argjson top "$TOP" \
  --rawfile area_names <(printf '%s\n' "${area_names[@]}") \
  --rawfile rows "$CANDIDATE_ROWS" \
  '($area_names | split("\n") | map(select(length > 0))) as $areas |
   ($rows | split("\n") | map(select(length > 0)) |
     map(split("\u001f") |
       {
         score: (.[0] | tonumber),
         sha: .[1],
         short: (.[1][0:8]),
         subject: .[2],
         areas: (.[3] | split("\u001e") | map(select(length > 0))),
         pr: (if .[4] == "null" then null else (.[4] | tonumber) end),
         pr_url: (if .[5] == "" then null else .[5] end),
         files: (.[6] | split("\u001e") | map(select(length > 0)))
       })) |
   to_entries | map(.value + { rank: (.key + 1) }) as $candidates |
   {
     schema: $schema,
     main: { ref: $main_ref, commit: $main_commit },
     upstream: { ref: $upstream_ref, commit: $upstream_commit },
     since: (if $since == "" then null else $since end),
     watermark: $watermark,
     examined: $examined,
     area_filter: $areas,
     total: ($candidates | length),
     candidates: (if $top > 0 then ($candidates[0:$top]) else $candidates end),
     excluded: { already_ported: $already_ported, off_area: $off_area }
   }') || die "could not assemble output JSON"

if [ "$RECORD" -eq 1 ]; then
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
  umask 077
  RECORD_TMP=$(mktemp "$STATE/.fm-upstream-port-digest.XXXXXX") \
    || die "could not create a watermark temporary file"
  printf '%s\n' "$upstream_commit" > "$RECORD_TMP" \
    || die "could not write the digest watermark"
  chmod 0600 "$RECORD_TMP" || die "could not set the digest watermark mode"
  mv -f -- "$RECORD_TMP" "$WATERMARK" || die "could not install the digest watermark"
  RECORD_TMP=
fi

printf '%s\n' "$output"
