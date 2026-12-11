#!/usr/bin/env bash
# Shared responder for the reads bin/fm-pr-merge.sh makes before it merges: the
# live head and base branch (gh pr view --json headRefOid,baseRefName), the
# base branch's classic protection summary (gh api repos/<o>/<r>/branches/<b>),
# and its required-check ruleset rules (gh api --paginate
# repos/<o>/<r>/rules/branches/<b> with a required_status_checks filter).
#
# A fake `gh` calls this first and continues with its own cases when it exits
# 99, which means the call is not one of those reads. Each answer is raw forge
# JSON passed through the caller's own --jq filter with real jq, the way gh
# applies it, so the script's filters are what decide the result.
#
# Usage: fake-gh-merge-preflight.sh <head> <gh args...>
#   head  the PR head the case's fake reports; FM_TEST_GH_LIVE_HEAD replaces it
#         for the live read only, so a case can move the head after registration.
# Environment (all optional; unset means an unprotected base with no rulesets):
#   FM_TEST_GH_BASE                 base branch name (default main)
#   FM_TEST_GH_BRANCH_JSON          file holding the branch summary JSON
#   FM_TEST_GH_BRANCH_ERROR         error text; the branch read fails with it
#   FM_TEST_GH_REQUIRED_RULES_JSON  file holding the branch rules JSON
#   FM_TEST_GH_REQUIRED_RULES_ERROR error text; the rules read fails with it
set -u

head=${1:-}
shift
case "${1:-} ${2:-}" in
  "pr view"|api\ *) ;;
  *) exit 99 ;;
esac
kind=$1
filter=
fields=
path=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jq) filter=${2:-}; shift 2; continue ;;
    --json) fields=${2:-}; shift 2; continue ;;
    repos/*) path=$1 ;;
  esac
  shift
done
[ -n "$filter" ] || exit 99

answer() {  # <json> [error-text]
  if [ -n "${2:-}" ]; then
    printf '%s\n' "$2" >&2
    exit 1
  fi
  printf '%s' "$1" | jq -r "$filter" || exit 1
  exit 0
}

if [ "$kind" = pr ]; then
  [ "$fields" = headRefOid,baseRefName ] || exit 99
  answer "$(jq -cn --arg head "${FM_TEST_GH_LIVE_HEAD:-$head}" --arg base "${FM_TEST_GH_BASE:-main}" \
    '{headRefOid: $head, baseRefName: $base}')"
fi

case "$path:$filter" in
  repos/*/rules/branches/*:*required_status_checks*)
    json='[]'
    [ -z "${FM_TEST_GH_REQUIRED_RULES_JSON:-}" ] || [ ! -f "$FM_TEST_GH_REQUIRED_RULES_JSON" ] \
      || json=$(cat "$FM_TEST_GH_REQUIRED_RULES_JSON")
    answer "$json" "${FM_TEST_GH_REQUIRED_RULES_ERROR:-}"
    ;;
  repos/*/rules/branches/*:*) exit 99 ;;
  repos/*/branches/*:*protected*)
    json=$(jq -cn --arg base "${FM_TEST_GH_BASE:-main}" '{name: $base, protected: false}')
    [ -z "${FM_TEST_GH_BRANCH_JSON:-}" ] || [ ! -f "$FM_TEST_GH_BRANCH_JSON" ] \
      || json=$(cat "$FM_TEST_GH_BRANCH_JSON")
    answer "$json" "${FM_TEST_GH_BRANCH_ERROR:-}"
    ;;
esac
exit 99
