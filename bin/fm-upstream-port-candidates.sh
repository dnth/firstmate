#!/usr/bin/env bash
# List upstream commits not on this fork's main that touch fork-relevant areas.
#
# Usage:
#   fm-upstream-port-candidates.sh [--repo <dir>] [--main <ref>] [--upstream <ref>]
#     [--state-dir <dir>] [--include-seen] [--record <sha>]...
#   fm-upstream-port-candidates.sh [--repo <dir>] [--main <ref>] [--upstream <ref>]
#     --presence <sha>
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
# --include-seen keeps candidates already listed in the digest record so an
# on-demand survey can scan the recorded-as-seen backlog; output marks
# include_seen true and counts them in previously_shown instead of excluding
# them as already_shown.
# --record <sha> (repeatable) appends each presented candidate's full SHA to
# state/upstream-port-candidates.last-digest (mode 0600) after the printed
# digest is computed.  A SHA already in the record is skipped, with or
# without --include-seen; any other SHA must name a candidate of this run, and
# any other value fails before writing.  Candidates never recorded stay in
# later digests.
# --presence <sha> prints one JSON document (schema
# fm-upstream-port-presence.v1) for an upstream commit instead of the digest:
# the SHA and normalized-subject marker verdicts, every touched file with
# whether it exists at main, and the added long flags, SCREAMING_SNAKE
# identifiers, and shell, JS, or Python function definitions that also match
# in main, each with at most ten matching path:line locations.  It writes
# nothing, requires an upstream commit, and cannot be combined with --record.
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
         [--state-dir <dir>] [--include-seen] [--record <sha>]...
       fm-upstream-port-candidates.sh [--repo <dir>] [--main <ref>] [--upstream <ref>]
         --presence <sha>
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
INCLUDE_SEEN=0
PRESENCE_ARG=
RECORD_ARGS=()
DIGEST_RECORD_REL=upstream-port-candidates.last-digest

while [ "$#" -gt 0 ]; do
  case "$1" in
    --include-seen)
      INCLUDE_SEEN=1
      shift
      ;;
    --presence)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      PRESENCE_ARG=$2
      shift 2
      ;;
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

if [ -n "$PRESENCE_ARG" ] && [ "${#RECORD_ARGS[@]}" -gt 0 ]; then
  printf 'fm-upstream-port-candidates: --presence cannot be combined with --record\n' >&2
  exit 2
fi

[ -n "$STATE_DIR_OVERRIDE" ] && STATE=$STATE_DIR_OVERRIDE
DIGEST_RECORD="$STATE/$DIGEST_RECORD_REL"

command -v jq >/dev/null 2>&1 || die "jq is required"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || die "not a git repository: $REPO"

main_commit=$(git -C "$REPO" rev-parse --verify --quiet "${MAIN_REF}^{commit}") \
  || die "main ref '$MAIN_REF' is unavailable"
upstream_commit=$(git -C "$REPO" rev-parse --verify --quiet "${UPSTREAM_REF}^{commit}") \
  || die "upstream ref '$UPSTREAM_REF' is unavailable (run: git fetch upstream)"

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

if [ -n "$PRESENCE_ARG" ]; then
  presence_sha=$(git -C "$REPO" rev-parse --verify --quiet "${PRESENCE_ARG}^{commit}") \
    || die "presence ref '$PRESENCE_ARG' is unavailable"
  git -C "$REPO" merge-base --is-ancestor "$presence_sha" "$upstream_commit" 2>/dev/null \
    || die "presence ref '$PRESENCE_ARG' is not an upstream commit"
  presence_subject=$(git -C "$REPO" log -1 --format=%s "$presence_sha") \
    || die "could not read the subject of $presence_sha"
  presence_sha_marker=false
  for ((len = 7; len <= 40; len++)); do
    if [ -n "${markers[${presence_sha:0:len}]:-}" ]; then
      presence_sha_marker=true
      break
    fi
  done
  presence_subject_match=false
  presence_canon=$(printf '%s\n' "$presence_subject" | normalize_subjects)
  if [ -n "$presence_canon" ] && grep -Fxq -- "$presence_canon" "$FORK_SUBJECTS"; then
    presence_subject_match=true
  fi

  PRESENCE_FILES="$TMP_DIR/presence-files.txt"
  PRESENCE_FILE_ROWS="$TMP_DIR/presence-files.rows"
  PRESENCE_DIFF="$TMP_DIR/presence.diff"
  PRESENCE_ADDED="$TMP_DIR/presence.added"
  PRESENCE_TOKENS="$TMP_DIR/presence.tokens"
  PRESENCE_TOKEN_ROWS="$TMP_DIR/presence-tokens.rows"
  : > "$PRESENCE_FILE_ROWS"
  : > "$PRESENCE_TOKEN_ROWS"

  git -C "$REPO" diff-tree -z --no-commit-id --name-only -r --root "$presence_sha" \
    > "$PRESENCE_FILES" || die "could not list files of $presence_sha"
  while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    if git -C "$REPO" cat-file -e "$main_commit:$path" 2>/dev/null; then
      in_fork=true
    else
      in_fork=false
    fi
    printf '%s\x1f%s\n' "$path" "$in_fork" >> "$PRESENCE_FILE_ROWS" \
      || die "could not record presence file rows"
  done < "$PRESENCE_FILES"

  git -C "$REPO" show --format= --unified=0 --no-color --no-ext-diff "$presence_sha" \
    > "$PRESENCE_DIFF" || die "could not read the diff of $presence_sha"
  awk '/^\+\+\+ / { next } /^\+/ { print substr($0, 2) }' "$PRESENCE_DIFF" \
    > "$PRESENCE_ADDED" || die "could not extract added lines of $presence_sha"
  {
    grep -oE -- '--[a-z][a-z0-9-]{2,}' "$PRESENCE_ADDED" || true
    grep -oE -- '[A-Z][A-Z0-9]*(_[A-Z0-9]+)+' "$PRESENCE_ADDED" || true
    sed -nE 's/^[[:space:]]*(function[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*\(\)[[:space:]]*\{?.*/\2/p' "$PRESENCE_ADDED" || true
    sed -nE 's/^[[:space:]]*(export[[:space:]]+)?(async[[:space:]]+)?function[[:space:]]+([A-Za-z_][A-Za-z0-9_]*).*/\3/p' "$PRESENCE_ADDED" || true
    sed -nE 's/^[[:space:]]*(async[[:space:]]+)?def[[:space:]]+([A-Za-z_][A-Za-z0-9_]*).*/\2/p' "$PRESENCE_ADDED" || true
  } | awk 'length($0) >= 3' | LC_ALL=C sort -u > "$PRESENCE_TOKENS"

  token_count=$(grep -c . "$PRESENCE_TOKENS" 2>/dev/null || true)
  [ -n "$token_count" ] || token_count=0
  while IFS= read -r token; do
    [ -n "$token" ] || continue
    token_hits=$(git -C "$REPO" grep -n -I -F -e "$token" "$main_commit" -- 2>/dev/null || true)
    [ -n "$token_hits" ] || continue
    match_count=$(printf '%s\n' "$token_hits" | grep -c . || true)
    match_list=$(printf '%s\n' "$token_hits" \
      | sed -E "s/^${main_commit}://; s/^([^:]+):([0-9]+):.*/\1:\2/" \
      | head -n 10 | paste -sd $'\x1e' -)
    printf '%s\x1f%s\x1f%s\n' "$token" "$match_count" "$match_list" >> "$PRESENCE_TOKEN_ROWS" \
      || die "could not record presence token rows"
  done < "$PRESENCE_TOKENS"

  presence_output=$(jq -n \
    --arg schema "fm-upstream-port-presence.v1" \
    --arg sha "$presence_sha" \
    --arg subject "$presence_subject" \
    --arg upstream_ref "$UPSTREAM_REF" \
    --arg main_commit "$main_commit" \
    --argjson sha_marker "$presence_sha_marker" \
    --argjson subject_match "$presence_subject_match" \
    --argjson token_count "$token_count" \
    --rawfile file_rows "$PRESENCE_FILE_ROWS" \
    --rawfile token_rows "$PRESENCE_TOKEN_ROWS" \
    '{
       schema: $schema,
       sha: $sha,
       short: ($sha[0:8]),
       subject: $subject,
       upstream_ref: $upstream_ref,
       main_commit: $main_commit,
       ported_markers: { sha: $sha_marker, subject: $subject_match },
       files: ($file_rows | split("\n") | map(select(length > 0)) |
         map(split("\u001f") | { path: .[0], in_fork: (.[1] == "true") })),
       token_count: $token_count,
       markers: ($token_rows | split("\n") | map(select(length > 0)) |
         map(split("\u001f") |
           {
             token: .[0],
             match_count: (.[1] | tonumber),
             matches: (.[2] | split("\u001e") | map(select(length > 0)))
           }))
     }') || die "could not assemble presence JSON"
  printf '%s\n' "$presence_output"
  exit 0
fi

# The digest record lists the full SHAs of candidates already presented.  A
# malformed record fails closed instead of silently re-presenting or hiding.
declare -A shown=()
if [ -f "$DIGEST_RECORD" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ ^[0-9a-f]{40}$ ]] || die "malformed digest record line in $DIGEST_RECORD: $line"
    shown[$line]=1
  done < "$DIGEST_RECORD"
fi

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
previously_shown=0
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
    if [ "$INCLUDE_SEEN" -eq 1 ]; then
      previously_shown=$((previously_shown + 1))
    else
      already_shown=$((already_shown + 1))
      cur_sha=
      return 0
    fi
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
  --argjson previously_shown "$previously_shown" \
  --argjson include_seen "$INCLUDE_SEEN" \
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
     include_seen: ($include_seen == 1),
     previously_shown: $previously_shown,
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
    [ -z "${shown[$sha]:-}" ] || continue
    [ -n "${is_candidate[$sha]:-}" ] || die "record ref '$arg' is not a candidate of this digest"
    duplicate=0
    for existing in "${record_shas[@]}"; do
      if [ "$existing" = "$sha" ]; then
        duplicate=1
        break
      fi
    done
    [ "$duplicate" -eq 0 ] || continue
    record_shas+=("$sha")
  done
  if [ "${#record_shas[@]}" -gt 0 ]; then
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
fi

printf '%s\n' "$output"
