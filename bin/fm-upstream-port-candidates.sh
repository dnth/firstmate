#!/usr/bin/env bash
# List upstream commits not on this fork's main that touch fork-relevant areas.
#
# Usage:
#   fm-upstream-port-candidates.sh [--repo <dir>] [--main <ref>] [--upstream <ref>]
#     [--state-dir <dir>] [--record <sha>]...
#
# The fork's upstream is expected to be fetched as ref upstream/main (or the
# --upstream ref given). The script is read-only over git state: it never
# fetches, and it writes its digest record only with --record.
#
# What it selects:
#   Commits on <upstream> that are not reachable from <main>.
#   Merge commits are skipped; upstream's GitHub PR commits are single-parent.
#   Each commit is kept only when it touches an area this fork runs:
#   watcher, spawn and teardown, OMP, herdr, agy, the ext bridge and Discord,
#   quota and dispatch, and second mates.  A commit touching one of those
#   paths, or whose subject names one, matches that area.
#   Commits are dropped as already ported when a fork-only commit (reachable
#   from <main> but not from <upstream>) names the upstream commit's SHA
#   (marker: the full SHA or any abbreviation of 7 or more hex characters,
#   bounded by non-hex characters) or repeats its normalized subject, type and
#   scope included (log).  History the fork inherited from upstream is never a
#   port match.  A not-ported note naming a PR number is deliberately not a
#   match.  Commits already presented in an earlier digest are dropped as
#   already shown.
#
# Ranking (deterministic):
#   score = 4 when the commit changes source code
#         + 2 per matched area
#         + 1 when the commit changes tests
#   Ties break by newer commit timestamp, then by full SHA ascending.
#
# Output is one JSON document (schema fm-upstream-port-candidates.v1) naming
# the resolved main/upstream commits, the digest record path, the examined
# count, the ranked candidates with areas/files/score/PR URL, and excluded
# counts for already_ported, already_shown, and off_area commits.
# --record <sha> (repeatable) appends each presented candidate's full SHA to
# state/upstream-port-candidates.last-digest (mode 0600) after the printed
# digest is computed.  Each SHA must name a candidate of this run; any other
# value fails before writing.  Candidates never recorded stay in later digests.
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
         [--state-dir <dir>] [--record <sha>]...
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
STATE_DIR_OVERRIDE=
RECORD_ARGS=()
DIGEST_RECORD_REL=upstream-port-candidates.last-digest

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo|--main|--upstream|--state-dir|--record)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      case "$1" in
        --repo) REPO=$2 ;;
        --main) MAIN_REF=$2 ;;
        --upstream) UPSTREAM_REF=$2 ;;
        --state-dir) STATE_DIR_OVERRIDE=$2 ;;
        --record) RECORD_ARGS+=("$2") ;;
      esac
      shift 2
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

[ -n "$STATE_DIR_OVERRIDE" ] && STATE=$STATE_DIR_OVERRIDE
DIGEST_RECORD="$STATE/$DIGEST_RECORD_REL"

command -v jq >/dev/null 2>&1 || die "jq is required"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $REPO"

main_commit=$(git -C "$REPO" rev-parse --verify --quiet "${MAIN_REF}^{commit}") \
  || die "main ref '$MAIN_REF' is unavailable"
upstream_commit=$(git -C "$REPO" rev-parse --verify --quiet "${UPSTREAM_REF}^{commit}") \
  || die "upstream ref '$UPSTREAM_REF' is unavailable (run: git fetch upstream)"

# The digest record lists the full SHAs of candidates already presented.  A
# malformed record fails closed instead of silently re-presenting or hiding.
declare -A shown=()
if [ -f "$DIGEST_RECORD" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ ^[0-9a-f]{40}$ ]] || die "malformed digest record line in $DIGEST_RECORD: $line"
    shown[$line]=1
  done < "$DIGEST_RECORD"
fi

upstream_url=$(git -C "$REPO" remote get-url upstream 2>/dev/null || true)
upstream_slug=$(printf '%s\n' "$upstream_url" \
  | sed -nE 's#.*github\.com[:/]([^/]+)/([^/.]+)(\.git)?$#\1/\2#p' | head -1)

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-upstream-port.XXXXXX") || die "could not create a temporary directory"
FORK_LOG="$TMP_DIR/fork-log.txt"
FORK_SUBJECTS="$TMP_DIR/fork-subjects.txt"
FORK_MARKERS="$TMP_DIR/fork-markers.txt"
COMMIT_LOG="$TMP_DIR/commits.txt"
CANDIDATE_ROWS="$TMP_DIR/candidates.rows"
RANK_RAW="$TMP_DIR/rank.raw"
RANK_SORTED="$TMP_DIR/rank.sorted"

: > "$CANDIDATE_ROWS"

# Fork-only log corpus for already-ported marker lookup and normalized-subject lookup.
git -C "$REPO" log --format='%s%n%b' "$main_commit" "^$upstream_commit" > "$FORK_LOG" \
  || die "could not read the fork log for $MAIN_REF"

normalize_subjects() {
  tr '[:upper:]' '[:lower:]' \
    | sed -E \
      -e 's/[[:space:]]+\(#?[0-9]+\)[[:space:]]*$//' \
      -e 's/[^a-z0-9]+/ /g' \
      -e 's/^ +//' \
      -e 's/ +$//' \
      -e 's/  +/ /g'
}

git -C "$REPO" log --format='%s' "$main_commit" "^$upstream_commit" | normalize_subjects > "$FORK_SUBJECTS" \
  || die "could not index fork commit subjects"

# Every maximal hex run of 7-40 characters in the fork log is a candidate
# upstream SHA marker; a commit is marked when its full SHA starts with one.
grep -oiE '[0-9a-f]+' "$FORK_LOG" | tr '[:upper:]' '[:lower:]' \
  | awk 'length($0) >= 7 && length($0) <= 40' > "$FORK_MARKERS"
declare -A markers=()
while IFS= read -r line; do
  markers[$line]=1
done < "$FORK_MARKERS"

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
  'watch(er|ers)?|wake|supervisor'
  'spawn(s|ed|ing)?|teardown|relaunch(es|ed|ing)?|fm-control'
  'omp'
  'herdr'
  'agy|antigravity'
  'discord|ext[- ]bridge|communication officer|hermes gateway'
  'quota|dispatch'
  'secondmate|second[- ]mate|remote job|runpod'
)

examined=0
already_ported=0
already_shown=0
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
  local canon subject_lower area_list area_count idx area_i area_match
  local f has_source has_test score pr pr_url len
  subject_lower=$(printf '%s' "$cur_subject" | tr '[:upper:]' '[:lower:]')
  examined=$((examined + 1))

  area_list=
  area_count=0
  for area_i in "${!area_names[@]}"; do
    area_match=0
    if [[ $subject_lower =~ (^|[^a-z0-9])(${area_subject_res[$area_i]})([^a-z0-9]|$) ]]; then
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

  for ((len = 7; len <= 40; len++)); do
    if [ -n "${markers[${cur_sha:0:len}]:-}" ]; then
      already_ported=$((already_ported + 1))
      cur_sha=
      return 0
    fi
  done
  canon=$(printf '%s\n' "$cur_subject" | normalize_subjects)
  if [ -n "$canon" ] && grep -Fxq -- "$canon" "$FORK_SUBJECTS"; then
    already_ported=$((already_ported + 1))
    cur_sha=
    return 0
  fi
  if [ -n "${shown[$cur_sha]:-}" ]; then
    already_shown=$((already_shown + 1))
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
  local IFS=$'\x1e'
  cand_files[idx]="${cur_files[*]}"
  cand_pr[idx]=${pr:-null}
  cand_pr_url[idx]=$pr_url
  cur_sha=
}

git -C "$REPO" log --no-merges --format=$'\x1e%H\t%ct\t%s' --name-only \
  "$UPSTREAM_REF" "^$MAIN_REF" > "$COMMIT_LOG" \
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
  --arg digest_record "$DIGEST_RECORD" \
  --argjson examined "$examined" \
  --argjson already_ported "$already_ported" \
  --argjson already_shown "$already_shown" \
  --argjson off_area "$off_area" \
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
     digest_record: $digest_record,
     examined: $examined,
     area_filter: $areas,
     total: ($candidates | length),
     candidates: $candidates,
     excluded: { already_ported: $already_ported, already_shown: $already_shown, off_area: $off_area }
   }') || die "could not assemble output JSON"

if [ "${#RECORD_ARGS[@]}" -gt 0 ]; then
  declare -A is_candidate=()
  for sha in "${cand_sha[@]}"; do
    is_candidate[$sha]=1
  done
  record_shas=()
  for arg in "${RECORD_ARGS[@]}"; do
    sha=$(git -C "$REPO" rev-parse --verify --quiet "${arg}^{commit}") \
      || die "record ref '$arg' is unavailable"
    [ -n "${is_candidate[$sha]:-}" ] || die "record ref '$arg' is not a candidate of this digest"
    record_shas+=("$sha")
  done
  [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is unavailable: $STATE"
  umask 077
  RECORD_TMP=$(mktemp "$STATE/.fm-upstream-port-digest.XXXXXX") \
    || die "could not create a digest record temporary file"
  {
    [ ! -f "$DIGEST_RECORD" ] || cat -- "$DIGEST_RECORD"
    printf '%s\n' "${record_shas[@]}"
  } > "$RECORD_TMP" || die "could not write the digest record"
  chmod 0600 "$RECORD_TMP" || die "could not set the digest record mode"
  mv -f -- "$RECORD_TMP" "$DIGEST_RECORD" || die "could not install the digest record"
  RECORD_TMP=
fi

printf '%s\n' "$output"
