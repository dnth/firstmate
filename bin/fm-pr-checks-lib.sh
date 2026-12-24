# shellcheck shell=bash
# Shared read-only GitHub check readers for bin/fm-pr-merge.sh, which decides
# whether a pull request may merge, and bin/fm-ext-merge-offer-lib.sh, which
# decides whether a merge may be offered. This library only reads; each caller
# owns its own policy over what it read, and the bin/fm-pr-merge.sh header
# owns how check buckets and required contexts are interpreted.
#
# This file is sourced, never executed. Callers set PR_OWNER, PR_REPO, and
# PR_NUMBER first, and call fm_pr_checks_reset before reading another pull
# request in the same process. Results are left in the FM_PR_* globals below.
# shellcheck disable=SC2034 # The FM_PR_* results are read by the callers.

github_urlencode_path_segment() {
  local LC_ALL=C input=$1 encoded='' char octet hex
  while [ -n "$input" ]; do
    char=${input%"${input#?}"}
    input=${input#?}
    case "$char" in
      [-._~a-zA-Z0-9]) encoded=$encoded$char ;;
      *)
        printf -v octet '%d' "'$char"
        [ "$octet" -ge 0 ] || octet=$((octet + 256))
        printf -v hex '%02X' "$octet"
        encoded=$encoded%$hex
        ;;
    esac
  done
  printf '%s' "$encoded"
}

# The PR's reported checks. FM_PR_CHECKS_NAMES keeps every reported name for
# the required-check comparison, and FM_PR_CHECKS_ROWS, which only the gh reader
# fills, one "<bucket><tab><name>" line per check.
FM_PR_CHECKS_NAMES=
FM_PR_CHECKS_FAILING=
FM_PR_CHECKS_PENDING=
FM_PR_CHECKS_NONE=
FM_PR_CHECKS_ROWS=
fm_pr_checks_reset() {
  FM_PR_CHECKS_NAMES=
  FM_PR_CHECKS_FAILING=
  FM_PR_CHECKS_PENDING=
  FM_PR_CHECKS_NONE=
  FM_PR_CHECKS_ROWS=
  FM_PR_LIVE_HEAD=
  FM_PR_LIVE_BASE=
  FM_PR_REQUIRED_CONTEXTS=
  FM_PR_REQUIRED_UNREAD=
}

github_read_checks_with_gh() {
  local output rc=0 count
  output=$(gh pr checks "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --json name,bucket 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$output" in
      "no checks reported"*) FM_PR_CHECKS_NONE=1; return 0 ;;
    esac
    return 1
  fi
  [ -n "$output" ] || return 0
  count=$(printf '%s' "$output" | jq -er '
    if type == "array" then length else error("not a check list") end' 2>/dev/null) || return 1
  [ "$count" -ne 0 ] || FM_PR_CHECKS_NONE=1
  FM_PR_CHECKS_FAILING=$(printf '%s' "$output" | jq -er '
    if type == "array" then . else error("not a check list") end
    | map(select(.bucket != "pass" and .bucket != "skipping" and .bucket != "pending") | .name)
    | join(", ")' 2>/dev/null) || return 1
  FM_PR_CHECKS_PENDING=$(printf '%s' "$output" | jq -r 'map(select(.bucket == "pending") | .name) | join(", ")')
  FM_PR_CHECKS_NAMES=$(printf '%s' "$output" | jq -r '.[].name')
  FM_PR_CHECKS_ROWS=$(printf '%s' "$output" | jq -r '.[] | .bucket + "\t" + .name')
}

github_read_checks_with_gh_axi() {
  local output rows
  output=$(gh-axi pr checks "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" 2>/dev/null) || return 1
  [ -n "$output" ] || return 0
  case "$output" in
    *"no CI checks configured"*) FM_PR_CHECKS_NONE=1; return 0 ;;
  esac
  rows=$(printf '%s\n' "$output" | awk '
    /^checks\[[0-9]+\]\{name,conclusion\}:/ { inside=1; found=1; next }
    inside && /^  / {
      line=substr($0, 3)
      split_at=0
      for (i = length(line); i > 0; i--) if (substr(line, i, 1) == ",") { split_at=i; break }
      if (split_at == 0) { bad=1; next }
      name=substr(line, 1, split_at - 1)
      gsub(/^"|"$/, "", name)
      print tolower(substr(line, split_at + 1)) "\t" name
      next
    }
    { inside=0 }
    END { if (!found || bad) exit 1 }
  ') || return 1
  FM_PR_CHECKS_FAILING=$(printf '%s\n' "$rows" | awk -F '\t' '
    $1 !~ /^(pass|skip|skipping|skipped|neutral|pending|queued|in_progress|waiting|requested|expected)$/ { out = out sep $2; sep=", " }
    END { print out }')
  FM_PR_CHECKS_PENDING=$(printf '%s\n' "$rows" | awk -F '\t' '
    $1 ~ /^(pending|queued|in_progress|waiting|requested|expected)$/ { out = out sep $2; sep=", " }
    END { print out }')
  FM_PR_CHECKS_NAMES=$(printf '%s\n' "$rows" | cut -f2-)
}

# The live head and base branch, read once before the guards that need them.
FM_PR_LIVE_HEAD=
FM_PR_LIVE_BASE=
github_read_head_and_base() {
  local fields line head='' base='' total=0
  command -v gh >/dev/null 2>&1 || return 1
  fields=$(gh pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" --json headRefOid,baseRefName \
    --jq '"head=" + (.headRefOid // ""), "base=" + (.baseRefName // "")' 2>/dev/null) || return 1
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      head=*) head=${line#head=} ;;
      base=*) base=${line#base=} ;;
      *) return 1 ;;
    esac
  done <<FIELDS
$fields
FIELDS
  [ "$total" -eq 2 ] && fm_pr_head_valid "$head" && [ -n "$base" ] || return 1
  FM_PR_LIVE_HEAD=$head
  FM_PR_LIVE_BASE=$base
}

# One gh api read through a --jq filter. Leaves the output lines in
# FM_PR_API_OUT on success and the forge's error text in FM_PR_API_ERROR.
FM_PR_API_OUT=
FM_PR_API_ERROR=
github_api_read() {  # <jq-filter> <gh api args...>
  local filter=$1 err rc=0
  shift
  FM_PR_API_OUT=
  FM_PR_API_ERROR=
  command -v gh >/dev/null 2>&1 || return 1
  err=$(mktemp "${TMPDIR:-/tmp}/fm-pr-merge-api.XXXXXX") || return 1
  FM_PR_API_OUT=$(gh api "$@" --jq "$filter" 2>"$err") || rc=$?
  FM_PR_API_ERROR=$(cat "$err" 2>/dev/null || true)
  rm -f "$err"
  [ "$rc" -eq 0 ]
}

# Both filters print one sentinel line per response page, so an empty answer
# reads as malformed rather than as nothing required, then one context= line
# per required context. Any unexpected shape is a jq error, which gh reports as
# a failed read.
# shellcheck disable=SC2016  # jq programs, not shell expansions.
GITHUB_BRANCH_REQUIRED_JQ='
  if type != "object" or (.protected | type) != "boolean" then error("unreadable branch")
  elif .protected == false then "protected=false"
  elif (.protection.required_status_checks | type) != "object" then error("unreadable protection summary")
  else "protected=true",
    (.protection.required_status_checks
     | ((.contexts // []) | if type == "array" then .[] else error("invalid contexts") end),
       ((.checks // []) | if type == "array" then .[] | .context else error("invalid checks") end)
     | if type == "string" and length > 0 then "context=" + . else error("invalid context") end)
  end'
GITHUB_RULES_REQUIRED_JQ='
  if type != "array" then error("unreadable rules")
  else "rules=read",
    (.[] | select(type != "object" or .type == "required_status_checks")
     | if type == "object" and (.parameters.required_status_checks | type) == "array"
       then .parameters.required_status_checks[] else error("invalid rule") end
     | if type == "object" and (.context | type) == "string" and (.context | length) > 0
       then "context=" + .context else error("invalid rule") end)
  end'

# Appends the context= lines of FM_PR_API_OUT to FM_PR_REQUIRED_CONTEXTS when
# every line is either a context or the named sentinel, and the sentinel came.
FM_PR_REQUIRED_CONTEXTS=
github_collect_required_contexts() {  # <branch|rules>
  local source=$1 line seen=0 found=''
  while IFS= read -r line; do
    case "$source:$line" in
      *:context=?*) found="$found${line#context=}"$'\n' ;;
      branch:protected=true|branch:protected=false|rules:rules=read) seen=1 ;;
      *) return 1 ;;
    esac
  done <<OUT
$FM_PR_API_OUT
OUT
  [ "$seen" -eq 1 ] || return 1
  FM_PR_REQUIRED_CONTEXTS="$FM_PR_REQUIRED_CONTEXTS$found"
}

# GitHub's plan-gated refusal on the rules endpoint: the repository cannot have
# rulesets at all, which is not a failed read. Any other failure stays unreadable.
github_rules_unavailable_on_plan() {
  case "$FM_PR_API_ERROR" in
    *"Upgrade to GitHub Pro or make this repository public"*) return 0 ;;
  esac
  return 1
}

# The contexts the base branch FM_PR_LIVE_BASE requires, from its protection
# summary and its ruleset rules. FM_PR_REQUIRED_UNREAD names, one per line, each
# source that could not be read, so a caller never takes a failed read for
# "nothing required".
FM_PR_REQUIRED_UNREAD=
github_read_required_contexts() {
  local branch_path
  FM_PR_REQUIRED_CONTEXTS=
  FM_PR_REQUIRED_UNREAD=
  branch_path=$(github_urlencode_path_segment "$FM_PR_LIVE_BASE")
  if ! github_api_read "$GITHUB_BRANCH_REQUIRED_JQ" "repos/$PR_OWNER/$PR_REPO/branches/$branch_path" \
    || ! github_collect_required_contexts branch; then
    FM_PR_REQUIRED_UNREAD="branch protection"$'\n'
  fi
  if github_api_read "$GITHUB_RULES_REQUIRED_JQ" --paginate "repos/$PR_OWNER/$PR_REPO/rules/branches/$branch_path"; then
    github_collect_required_contexts rules \
      || FM_PR_REQUIRED_UNREAD="${FM_PR_REQUIRED_UNREAD}branch rules"$'\n'
  elif ! github_rules_unavailable_on_plan; then
    FM_PR_REQUIRED_UNREAD="${FM_PR_REQUIRED_UNREAD}branch rules"$'\n'
  fi
}

# Print the required contexts no reported check carries, joined with ", ".
github_unreported_required_contexts() {
  local name missing=''
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf '%s\n' "$FM_PR_CHECKS_NAMES" | grep -qxF -- "$name" \
      || missing="${missing:+$missing, }$name"
  done <<REQUIRED
$(printf '%s' "$FM_PR_REQUIRED_CONTEXTS" | LC_ALL=C sort -u)
REQUIRED
  printf '%s' "$missing"
}
