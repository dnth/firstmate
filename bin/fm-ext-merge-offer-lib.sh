# shellcheck shell=bash
# Green-only merge buttons for the local Communication Officer bridge: decide
# whether a decision post may offer the captain a pull request to merge. Sourced
# by bin/fm-ext-ask.sh, which checks before it holds the call, and by
# bin/fm-ext-emit.sh, which checks every decision file it publishes; never
# executed. Callers source bin/fm-ext-lib.sh first and set FM_HOME.
#
# Which labels. An option offers a merge when its label has the word merge,
# merges, merging, or auto-merge, not directly negated ("don't merge"), followed
# by a list of pull request references. A reference is N, #N, owner/name#N, or
# https://github.com/owner/name/pull/N, optionally preceded by PR, PRs, or pull
# request(s); references are joined by a comma, "and", "&", "+", or "/". The list
# counts only when it starts directly after the merge word or directly after PR,
# PRs, or pull request(s): "Merge PR 107", "Merge #107", "Merge 107 now",
# "Merge PR owner/name#107", "Merge PRs 107 and 108", "Merge KCC PR 1561". A
# reference elsewhere is ignored, so "Merge PR 5 after #12 lands" checks only 5.
# Every reference in a counted list is checked. A label that names no number
# ("Merge it") cannot be checked and is not refused.
#
# Which repository. A label that names its repository ("owner/name#107" or a
# github.com/owner/name/pull/107 URL) is read from that repository and nothing
# else; one that is not a valid <owner>/<name> refuses. For a plain number,
# first match wins:
#   1. --repo <owner>/<name>, or --repo <project> for a project cloned in this
#      home, whose origin remote names the GitHub repository; a --repo that
#      resolves to none is refused rather than skipped;
#   2. the asking task's metadata: its pr= URL, else its project= origin;
#   3. the request's recorded project, when it names a project cloned here.
# "firstmate" names this checkout's own origin. No match refuses.
#
# What passes. Every check the base branch requires must have reported and
# passed, no check may have failed or still be pending, and at least one check
# must have passed. A cancelled check that is not required only warns. A read
# that fails refuses, because a red check cannot then be ruled out. The reads
# and the skipping-counts-as-passed rule are shared with the merge itself
# through bin/fm-pr-checks-lib.sh.
#
# Override. --merge-offer-override "<reason>" (one non-blank line, at most 200
# characters) skips the check. Emit appends one fm-merge-offer-override.v1 JSON
# line (task, request, kind, generation, labels, reason, UTC time) to
# data/<task-id>/merge-offer-overrides.jsonl before it publishes, and a record
# that cannot be written refuses the post.

_FM_EXT_MERGE_OFFER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)" || _FM_EXT_MERGE_OFFER_DIR="."
# shellcheck source=bin/fm-pr-lib.sh
. "$_FM_EXT_MERGE_OFFER_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-pr-checks-lib.sh
. "$_FM_EXT_MERGE_OFFER_DIR/fm-pr-checks-lib.sh"

# fm_ext_merge_offer_prs <options-json-array>: print each pull request the
# labels offer to merge, one per line: "<number>", or "<number><tab><owner/name>"
# when the label names its repository. Returns 1 when unreadable.
fm_ext_merge_offer_prs() {
  jq -r --arg negation "$FM_EXT_DECISION_CONFIRM_NEGATION_PATTERN" '
    def name: "[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+";
    def pr: "(?:PRs?|pull requests?)";
    def ref: "(?:(?:https?://)?(?:www[.])?github[.]com/" + name + "/pull/[0-9]+\\b|" + name + "#[0-9]+\\b"
      + "|#?[0-9]+\\b(?![.][0-9])(?!\\s+(?:" + pr + "|commits?|branch(?:es)?|files?|docs?)\\b))";
    def item: "(?:" + pr + "\\s*)?" + ref;
    def sep: "\\s*(?:,\\s*and\\b|,|and\\b|&|\\+|/)\\s*";
    [ .[].label as $lbl
      | first($lbl
          | match("\\b(?:auto-?)?merg(?:e|es|ing)\\b"; "gi") as $m
          | select($lbl[0:$m.offset] | test($negation; "i") | not)
          | $lbl[$m.offset + $m.length:])
      | match("(?:^\\s*|\\b" + pr + "\\s*)" + item + "(?:" + sep + item + ")*"; "gi").string
      | match("(?:github[.]com/(" + name + ")/pull/|(" + name + ")#)?#?([0-9]+)\\b"; "gi")
      | {repo: (.captures[0].string // .captures[1].string), n: (.captures[2].string | tonumber)}
      | select(.n > 0) ]
    | unique | .[] | "\(.n)" + (if .repo then "\t\(.repo)" else "" end)
  ' <<<"$1" 2>/dev/null
}

# Print <owner>/<name> for a checkout whose origin remote is on GitHub.
_fm_ext_merge_offer_origin() {
  local url path
  [ -n "$1" ] && [ -d "$1" ] || return 1
  url=$(git -C "$1" remote get-url origin 2>/dev/null) || return 1
  case "$url" in
    https://github.com/*|https://*@github.com/*|ssh://git@github.com/*) path=${url#*github.com/} ;;
    git@github.com:*) path=${url#git@github.com:} ;;
    *) return 1 ;;
  esac
  path=${path%/}
  _fm_ext_merge_offer_full_name "${path%.git}"
}

# Print the argument when it is a valid <owner>/<name>.
_fm_ext_merge_offer_full_name() {
  fm_pr_url_parse "https://github.com/$1/pull/1" && [ "$FM_PR_PROVIDER" = github ] || return 1
  printf '%s\n' "$FM_PR_PATH"
}

# Print the GitHub repository of a project named like its clone, ignoring case.
_fm_ext_merge_offer_project() {
  local name dir base
  name=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "$name" in
    ''|*/*|.*) return 1 ;;
    firstmate) _fm_ext_merge_offer_origin "$_FM_EXT_MERGE_OFFER_DIR/.."; return ;;
  esac
  for dir in "${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"/*/; do
    dir=${dir%/}
    base=$(printf '%s' "${dir##*/}" | tr '[:upper:]' '[:lower:]')
    [ "$base" = "$name" ] || continue
    _fm_ext_merge_offer_origin "$dir"
    return
  done
  return 1
}

# fm_ext_merge_offer_repo <repo-flag> <task-id> <request-slug>: print the
# repository the offered pull requests belong to, or return 1.
fm_ext_merge_offer_repo() {
  local flag=$1 task=$2 slug=$3 meta url dir file project
  case "$flag" in
    */*) _fm_ext_merge_offer_full_name "$flag"; return ;;
    ?*) _fm_ext_merge_offer_project "$flag"; return ;;
  esac
  meta="$(fm_ext_state_dir)/$task.meta"
  if [ -f "$meta" ]; then
    url=$(sed -n 's/^pr=//p' "$meta" | tail -1)
    if fm_pr_url_parse "$url" && [ "$FM_PR_PROVIDER" = github ]; then
      printf '%s\n' "$FM_PR_PATH"
      return 0
    fi
    dir=$(sed -n 's/^project=//p' "$meta" | tail -1)
    _fm_ext_merge_offer_origin "$dir" && return 0
  fi
  for file in "$(fm_ext_context_dir)/$slug.json" "$(fm_ext_inbox_dir)/$slug.json"; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    project=$(jq -r '.project // empty' "$file" 2>/dev/null) || continue
    _fm_ext_merge_offer_project "$project"
    return
  done
  return 1
}

_fm_ext_merge_offer_add() {  # <problem>
  _FM_EXT_MERGE_OFFER_PROBLEMS="${_FM_EXT_MERGE_OFFER_PROBLEMS:+$_FM_EXT_MERGE_OFFER_PROBLEMS; }$1"
}

# Judge one pull request into _FM_EXT_MERGE_OFFER_PROBLEMS (empty means green)
# and FM_EXT_MERGE_OFFER_WARNINGS.
_fm_ext_merge_offer_judge() {  # <number> <owner/name>
  local source missing bucket name green='' failed='' pending='' cancelled=''
  PR_NUMBER=$1
  PR_OWNER=${2%/*}
  PR_REPO=${2#*/}
  _FM_EXT_MERGE_OFFER_PROBLEMS=
  fm_pr_checks_reset
  if ! command -v gh >/dev/null 2>&1 || ! github_read_checks_with_gh; then
    _fm_ext_merge_offer_add "its checks could not be read"
    return 0
  fi
  if [ -n "$FM_PR_CHECKS_NONE" ] || [ -z "$FM_PR_CHECKS_ROWS" ]; then
    _fm_ext_merge_offer_add "no checks have reported"
    return 0
  fi
  if github_read_head_and_base; then
    github_read_required_contexts
    while IFS= read -r source; do
      [ -z "$source" ] || _fm_ext_merge_offer_add "the $source of $FM_PR_LIVE_BASE could not be read, so its required checks are unknown"
    done <<<"$FM_PR_REQUIRED_UNREAD"
  else
    _fm_ext_merge_offer_add "its base branch could not be read, so its required checks are unknown"
  fi
  missing=$(github_unreported_required_contexts)
  [ -z "$missing" ] || _fm_ext_merge_offer_add "required checks have not reported: $missing"
  while IFS=$'\t' read -r bucket name; do
    case "$bucket" in
      pass|skipping) green=1 ;;
      pending) pending="${pending:+$pending, }$name" ;;
      cancel)
        if printf '%s' "$FM_PR_REQUIRED_CONTEXTS" | grep -qxF -- "$name"; then
          failed="${failed:+$failed, }$name (required, cancelled)"
        else
          cancelled="${cancelled:+$cancelled, }$name"
        fi
        ;;
      *) failed="${failed:+$failed, }$name" ;;
    esac
  done <<<"$FM_PR_CHECKS_ROWS"
  [ -z "$failed" ] || _fm_ext_merge_offer_add "checks failed: $failed"
  [ -z "$pending" ] || _fm_ext_merge_offer_add "checks are still pending: $pending"
  [ -n "$green" ] || [ -n "$_FM_EXT_MERGE_OFFER_PROBLEMS" ] \
    || _fm_ext_merge_offer_add "no check passed (cancelled: $cancelled)"
  [ -z "$cancelled" ] \
    || FM_EXT_MERGE_OFFER_WARNINGS="${FM_EXT_MERGE_OFFER_WARNINGS}PR $PR_NUMBER ($2) has cancelled checks that are not required: $cancelled; bin/fm-pr-merge.sh counts them as failing until they are re-run"$'\n'
}

# fm_ext_merge_offer_check <options-json-array> <repo-flag> <task-id> <slug>
#   <override-set> <override-reason>
# Returns 0 when the options may post, leaving any warnings one per line in
# FM_EXT_MERGE_OFFER_WARNINGS. Otherwise returns 1 with the reason in
# FM_EXT_MERGE_OFFER_REFUSAL. Both are globals, so never call it in a subshell.
fm_ext_merge_offer_check() {
  local options=$1 flag=$2 task=$3 slug=$4 override_set=$5 override=$6
  local prs number named target repo='' plain='' problems=''
  FM_EXT_MERGE_OFFER_REFUSAL=
  FM_EXT_MERGE_OFFER_WARNINGS=
  if ! prs=$(fm_ext_merge_offer_prs "$options"); then
    FM_EXT_MERGE_OFFER_REFUSAL="could not read the decision options"
    return 1
  fi
  if [ -n "$override_set" ]; then
    if [ -z "$prs" ]; then
      FM_EXT_MERGE_OFFER_REFUSAL="--merge-offer-override only applies to an option that names a pull request to merge, such as \"Merge PR 107\"; drop it"
    elif [ -z "${override//[[:space:]]/}" ]; then
      FM_EXT_MERGE_OFFER_REFUSAL="--merge-offer-override needs a reason"
    elif [[ "$override" == *[$'\n\r']* ]] || [ "${#override}" -gt 200 ]; then
      FM_EXT_MERGE_OFFER_REFUSAL="--merge-offer-override reason must be one line of at most 200 characters"
    fi
    [ -z "$FM_EXT_MERGE_OFFER_REFUSAL" ]
    return
  fi
  [ -n "$prs" ] || return 0
  while IFS=$'\t' read -r number named; do
    if [ -z "$named" ]; then
      plain="${plain:+$plain, }$number"
    elif ! _fm_ext_merge_offer_full_name "$named" >/dev/null; then
      FM_EXT_MERGE_OFFER_REFUSAL="'$named#$number' does not name a GitHub <owner>/<name>, so PR $number cannot be checked before it is offered; name it as <owner>/<name>#$number"
      return 1
    fi
  done <<<"$prs"
  if [ -n "$plain" ] && ! repo=$(fm_ext_merge_offer_repo "$flag" "$task" "$slug"); then
    if [ -n "$flag" ]; then
      FM_EXT_MERGE_OFFER_REFUSAL="--repo '$flag' is neither <owner>/<name> nor a project cloned in this home with a GitHub origin, so PR $plain cannot be checked before it is offered; pass --repo <owner>/<name>"
    else
      FM_EXT_MERGE_OFFER_REFUSAL="could not tell which repository PR $plain belongs to, so its checks cannot be read before it is offered; pass --repo <owner>/<name> or --repo <project>"
    fi
    return 1
  fi
  while IFS=$'\t' read -r number named; do
    target=${named:-$repo}
    _fm_ext_merge_offer_judge "$number" "$target"
    [ -z "$_FM_EXT_MERGE_OFFER_PROBLEMS" ] \
      || problems="${problems:+$problems; }PR $number ($target): $_FM_EXT_MERGE_OFFER_PROBLEMS"
  done <<<"$prs"
  [ -n "$problems" ] || return 0
  FM_EXT_MERGE_OFFER_REFUSAL="only a green pull request may be offered for merge - $problems; ask again once it is green, drop the merge option, or pass --merge-offer-override \"<reason>\" to post it anyway and log why"
  return 1
}

# fm_ext_merge_offer_log <task-id> <request-id> <kind> <generation> <options>
#   <reason>: append the override record; returns 1 when it cannot be written.
fm_ext_merge_offer_log() {
  local dir="${FM_DATA_OVERRIDE:-$FM_HOME/data}/$1" log line
  log="$dir/merge-offer-overrides.jsonl"
  line=$(jq -cn --arg task "$1" --arg request_id "$2" --arg kind "$3" --argjson generation "$4" \
    --argjson options "$5" --arg reason "$6" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{schema:"fm-merge-offer-override.v1", task:$task, request_id:$request_id, kind:$kind,
      generation:$generation, labels:[$options[].label], reason:$reason, at:$at}') || return 1
  [ ! -L "$dir" ] && [ ! -L "$log" ] && mkdir -p "$dir" && printf '%s\n' "$line" >> "$log"
}
