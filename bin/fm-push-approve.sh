#!/usr/bin/env bash
# Approve one worker push that bin/fm-prepush-guard.sh refuses without the
# captain's word. That guard's header owns when each action is needed.
#
# Usage: fm-push-approve.sh <task-id> rewrite|bitbucket|branch
#          [--branch <branch>] --captain-instruction <words>
#
# --branch is the destination branch, by default the task's own fm/<task-id>.
# A full ref such as refs/tags/v1 names a non-branch ref. The branch action
# always needs it, because a task's own branch never needs that approval.
#
# <words> must pass bin/fm-captain-words.sh within the last 24 hours and must
# name the target: for the task's own branch, the task id (fm/<task-id> counts)
# or the PR recorded in its pr= metadata; for any other ref, that ref itself, so
# words about the task never open a teammate's branch. No environment setting
# skips the check.
#
# On success this writes state/<task-id>.allow-<action>, mode 0600, one JSON
# object replacing any unused earlier one:
#   {"schema":"fm-push-approval.v1","action":"<action>","task":"<task-id>",
#    "ref":"<full destination ref>","record":<the captain's words record line>}
# The guard honours it only for that action, task, and ref, and removes it when
# one push uses it; bin/fm-teardown.sh removes an unused one. This script is the
# only writer. Main-owned: the supervision branch is refused.
#
# Exit 0 approved, 1 refused (nothing written), 2 bad usage.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-captain-words.sh
. "$SCRIPT_DIR/fm-captain-words.sh"

usage() {
  echo 'usage: fm-push-approve.sh <task-id> rewrite|bitbucket|branch [--branch <branch>] --captain-instruction <words>' >&2
  exit 2
}

case "${1:-}" in
  -h|--help) sed -n '2,/^# Exit 0/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
[ "$#" -ge 2 ] || usage
ID=$1 ACTION=$2
shift 2
case "$ID" in ''|*[!A-Za-z0-9._-]*) usage ;; esac
case "$ACTION" in rewrite|bitbucket|branch) ;; *) usage ;; esac
BRANCH='' WORDS=''
while [ "$#" -gt 0 ]; do
  [ "$#" -ge 2 ] && [ -n "$2" ] || usage
  case "$1" in
    --branch) BRANCH=$2 ;;
    --captain-instruction) WORDS=$2 ;;
    *) usage ;;
  esac
  shift 2
done
[ -n "$WORDS" ] || usage
[ "$ACTION" != branch ] || [ -n "$BRANCH" ] || usage
fm_lease_forbid_branch "push approval (fm-push-approve)"

META="$STATE/$ID.meta"
[ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
case "$BRANCH" in
  '') REF="refs/heads/fm/$ID" ;;
  refs/*) REF=$BRANCH ;;
  *) REF="refs/heads/$BRANCH" ;;
esac
git check-ref-format "$REF" || { echo "error: not a valid branch or ref: $BRANCH" >&2; exit 2; }

NAME=${REF#refs/heads/}
NAME=${NAME#refs/tags/}
PR=
if [ "$REF" = "refs/heads/fm/$ID" ]; then
  NAME=$ID
  PR=$(sed -n 's#^pr=.*/\([0-9][0-9]*\)$#\1#p' "$META" | tail -1)
fi
RECORD=$(fm_captain_words_check "$DATA" "$WORDS" 86400 "$NAME" "$PR" 24h) || {
  echo "REFUSED: a $ACTION push to $REF needs the captain's own recorded words naming it; nothing was approved" >&2
  exit 1
}

MARKER="$STATE/$ID.allow-$ACTION"
TMP=$(mktemp "$STATE/.$ID.allow-$ACTION.XXXXXX")
trap 'rm -f -- "$TMP"' EXIT
jq -cn --arg action "$ACTION" --arg task "$ID" --arg ref "$REF" --argjson record "$RECORD" \
  '{schema:"fm-push-approval.v1", action:$action, task:$task, ref:$ref, record:$record}' > "$TMP"
mv -f -- "$TMP" "$MARKER"
echo "approved: one $ACTION push of $REF by $ID"
