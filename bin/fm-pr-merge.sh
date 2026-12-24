#!/usr/bin/env bash
# Merge a task's PR after recording pr= and any available pr_head= through
# bin/fm-pr-check.sh, so teardown can verify landed work after squash merges.
# The full canonical GitHub PR URL is parsed by bin/fm-pr-lib.sh and the derived
# owner/repository and PR number are passed to gh-axi as separate arguments.
# bin/fm-pr-lib.sh also parses GitLab merge request URLs so the watcher can
# follow them, but this path still addresses only GitHub by owner and
# repository and refuses a GitLab URL until merge parity lands.
#
# Merge method defaults to --squash when the caller passes none of --squash,
# --merge, --rebase, or --method after the optional -- separator.
# The gh-axi merge abstraction always performs the merge; the outcome read that
# follows it never becomes a prerequisite for reaching that abstraction. After
# gh-axi returns success, GitHub's live state is read back and accepted only
# when the pull request is merged or in the merge queue. gh's GraphQL API
# supplies that queue-aware read when gh is on PATH; when gh is absent or its
# read fails, gh-axi's own view still proves a landed merge, and every outcome
# it cannot prove refuses, reporting the single failed read when gh is absent
# and naming both failed reads when gh is present and its own read failed.
# If the pull request remains open and the base branch has an effective
# merge_queue rule, the refusal names the queue's configured merge method and
# the exact -- --auto --<method> retry flags, unless the caller already passed
# that method with --auto to a merge command that returned success, in which
# case it reports instead that the accepted request has not entered the queue
# and the queue state has to be re-checked.
# No method is selected for the caller in any case. A rules response that names
# no queue rule, one that could not be read, rules that disagree, and a method
# this script does not recognise are four distinct outcomes and are reported
# apart, because each one leaves the operator somewhere different.
# A caller-requested --auto that leaves the pull request neither merged nor
# queued is refused the same way and says auto-merge was armed with nothing
# landed or queued yet, or, when the merge command itself failed, that auto-merge
# was only requested; both are read from the caller's own arguments rather than
# from the forge's prose. The observed state is judged the same way whichever
# read produced it, and a refusal built on the gh-axi view says the merge queue
# could not be observed at all rather than implying an unqueued pull request.
# Every refusal that follows a merge command which returned success quotes that
# command's own output, marked as the forge's text and kept apart from this
# script's verdict, including the refusal for an outcome that cannot be read;
# a merge command that failed keeps its original error surfaced raw and first.
#
# Extra args must not include --repo or -R in any form, including a bundled
# short-option cluster such as -yR, because the repository comes only from the
# URL, nor --match-head-commit, because the head comes only from the pin below.
#
# After the pre-merge guards pass, PR metadata recording and merge-poll arming
# happen once before the forge merge call: they are not a success claim, so
# they survive any later refusal and a landed merge never loses its poll.
# A verified merge leaves a durable role-routed outcome instead of living only
# in the merging agent's memory; bin/fm-merge-outcome-lib.sh owns its
# destination, normal-case deduplication, and at-least-once recovery. A queued
# or unconfirmed request records no landed outcome and leaves the poll armed.
# A landed merge whose outcome cannot be written is reported loudly rather than
# misreported as a failed merge.
# After a verified merge, best-effort CI arming calls bin/fm-main-ci-watch.sh;
# arming failure warns without changing the merge outcome. Queued or refused
# requests do not reach that hook.
#
# Before recording or merging, pre-merge guards refuse a merge that standing
# authority does not cover: a task whose metadata does not record yolo=on
# (missing or any other value counts as off) unless a recorded captain decision
# on that same task explicitly approves the merge or --captain-instruction
# names this PR (#N, PR N, pull/N, merge N, or its URL; a bare number does
# not count) or task id; a ship task with any accepted-blocked
# acceptance criterion; a PR whose head is not the reviewed head; a PR whose
# reported checks are not all green; and a PR missing a check its base branch
# requires. A decision recorded on another task never qualifies, and neither
# does an instruction naming neither this PR nor the task. Any
# --captain-instruction is refused first, before anything is recorded, unless
# it quotes one whole captain message, sentence, or line in the captain's words
# record within the last 24 hours (bin/fm-captain-words.sh). Every approval used
# for a yolo-off merge is appended to the task's durable merge record
# (data/<id>/captain-merge-instructions.jsonl) as an fm-merge-approval.v1 line
# before the merge runs; a record that cannot be written refuses the merge.
#
# Two project registry switches (bin/fm-project-mode.sh owns the syntax),
# looked up by the basename of the task's recorded project=, change this path.
# never-auto-merge refuses standing authority: the task's yolo=on counts as
# off, so the yolo-off approval guard above applies and its refusal names the
# switch. draft-until-merge-word expects the PR to be a draft: after every
# guard and the approval pass and pr= is recorded, the PR is marked ready with
# gh-axi pr ready immediately before the forge merge, and a failure to mark it
# refuses the merge; a refused merge never marks it ready.
#
# The reviewed head is the pr_head= that bin/fm-pr-check.sh recorded for this
# exact pr= when it registered the pull request ready; it is read from the task
# metadata before this run's own re-registration can refresh it. The live head
# and base branch are read with gh pr view --json. A head that moved since that
# registration, a missing reviewed head, and an unreadable live head each
# refuse. The forge merge then carries --match-head-commit with the live head
# read here (the reviewed head itself unless the captain's instruction
# overrode the pin), so a push that lands after these reads fails the merge
# instead of landing a commit nothing verified.
#
# Checks are read with gh pr checks --json (gh-axi pr checks when gh is absent
# or its read fails). gh buckets pass and skipping are green, pending is
# pending, and every other bucket is failing. gh-axi conclusions pass, skip,
# skipping, skipped, and neutral are green; pending, queued, in_progress,
# waiting, requested, and expected are pending; every other conclusion is
# failing. A PR that reports no checks at all refuses: nothing has verified it,
# which is what a repository with no CI wired to its pull requests looks like,
# so such a repository cannot merge a firstmate PR until checks exist. A read
# that fails refuses too.
#
# A required check that never started is absent from that list rather than
# failing, so the base branch's required contexts are read as well, through gh
# api, from the classic branch-protection summary (repos/<o>/<r>/branches/<b>)
# and the active ruleset rules (repos/<o>/<r>/rules/branches/<b>); both need
# only read access. The admin-only .../branches/<b>/protection endpoint is not
# used, because it answers a token without admin rights with the same 404 an
# unprotected branch gets. Every required context must appear by name among
# the PR's reported checks, where the green rule above judges it; a repository
# that requires nothing keeps that rule alone. A failed or malformed read of
# either source refuses naming that source, as does an unreadable base branch;
# the one exception is GitHub's plan-gated 403 on the rules endpoint ("Upgrade
# to GitHub Pro or make this repository public"), which means the repository
# can have no rulesets. Requirements match by name only: a same-named check
# from another app satisfies a requirement GitHub binds to one app.
#
# The same guard set re-verifies the review manifest and body format through
# bin/fm-review-manifest.sh immediately before merging, so a review or
# unresolved thread that arrived after PR-ready, or a body that lost its
# required sections, refuses here even though the PR was registered earlier;
# bin/fm-pr-check.sh skips its own copy of that verification for this run
# (FM_PR_CHECK_REVIEW_OVERRIDE) because this guard owns the decision, including
# its override. Each refusal names the failing or pending checks, the missing
# checks, the required checks that have not reported, the moved or unrecorded
# head, the unanswered review or thread, the unreadable row or source, the
# missing section, or the accepted-blocked criteria, plus --captain-instruction,
# the only override;
# bin/fm-merge-guard-lib.sh owns the accepted-blocked guard and the override
# flag's validation and durable record, which lists every overridden reason.
# Usage: fm-pr-merge.sh <task-id> <pr-url> [--captain-instruction <words>]
#          [-- <extra gh-axi pr merge args>]
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-merge-outcome-lib.sh
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# shellcheck source=bin/fm-merge-guard-lib.sh
. "$SCRIPT_DIR/fm-merge-guard-lib.sh"
# shellcheck source=bin/fm-pr-checks-lib.sh
. "$SCRIPT_DIR/fm-pr-checks-lib.sh"
# The supervision branch never merges a PR: it reports a green PR and leaves the
# merge to main (role partition: docs/omp-supervision-branch.md; no-op in homes
# without a branch actor - contract: bin/fm-lease-lib.sh).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "PR merge (fm-pr-merge)"

if [ "$#" -lt 2 ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL" \
  || [ "$FM_PR_PROVIDER" != github ]; then
  echo "error: invalid PR merge request" >&2
  exit 2
fi
URL=$FM_PR_URL
PR_OWNER=$FM_PR_OWNER
PR_REPO=$FM_PR_REPO
PR_NUMBER=$FM_PR_NUMBER
shift 2
CAPTAIN_INSTRUCTION=
case "${1:-}" in
  --captain-instruction)
    [ "$#" -ge 2 ] || { echo "error: --captain-instruction requires the captain's exact words" >&2; exit 2; }
    CAPTAIN_INSTRUCTION=$2
    shift 2
    fm_merge_guard_instruction_valid "$CAPTAIN_INSTRUCTION" \
      || { echo "error: --captain-instruction must carry the captain's exact words on one non-blank line" >&2; exit 2; }
    ;;
esac
[ "${1:-}" = "--" ] && shift

caller_has_merge_method() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --squash|--merge|--rebase|--method|--method=*) return 0 ;;
    esac
  done
  return 1
}

# The merge method the caller's own extra arguments named, in the --flag,
# --method <value> and --method=<value> forms caller_has_merge_method accepts.
caller_merge_method() {
  local arg method='' pending=false
  for arg in "$@"; do
    if [ "$pending" = true ]; then
      method=$arg
      pending=false
      continue
    fi
    case "$arg" in
      --squash) method=squash ;;
      --merge) method=merge ;;
      --rebase) method=rebase ;;
      --method) pending=true ;;
      --method=*) method=${arg#--method=} ;;
    esac
  done
  printf '%s' "$method"
}

# Whether the caller's own extra arguments asked for auto-merge, including the
# --flag=value spelling the forge's flag parser accepts. --disable-auto cancels
# the request, and gh exposes no short option that could bundle either flag.
caller_requested_auto_merge() {
  local arg requested=1
  for arg in "$@"; do
    case "$arg" in
      --auto) requested=0 ;;
      --auto=*)
        case "${arg#--auto=}" in
          [tT]|[tT][rR][uU][eE]|1) requested=0 ;;
          *) requested=1 ;;
        esac
        ;;
      --disable-auto) requested=1 ;;
    esac
  done
  return "$requested"
}

reject_identity_overrides() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --repo|--repo=*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
      --match-head-commit|--match-head-commit=*)
        echo "error: extra merge arguments must not override the head the merge is bound to" >&2
        return 1
        ;;
      --*) ;;
      # A single-dash argument is a short-option cluster, which the CLI expands
      # one character at a time, so -yR carries --repo exactly as a bare -R does.
      -*R*)
        echo "error: extra merge arguments must not override the repository" >&2
        return 1
        ;;
    esac
  done
}

reject_identity_overrides "$@" || exit 1

# Task-derived paths are constructed only after the canonical ID validation.
META="$STATE/$ID.meta"
if [ ! -f "$META" ] || [ -L "$META" ]; then
  echo "error: task metadata is unavailable" >&2
  exit 1
fi
if [ -n "$CAPTAIN_INSTRUCTION" ]; then
  fm_merge_guard_instruction_recorded "${FM_DATA_OVERRIDE:-$FM_HOME/data}" \
    "$CAPTAIN_INSTRUCTION" "$ID" "$URL" || exit 1
fi
MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
[ -n "$MODE" ] || MODE=$(grep '^custody_mode=' "$META" | tail -1 | cut -d= -f2- || true)
YOLO=$(grep '^yolo=' "$META" | tail -1 | cut -d= -f2- || true)
WT=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
PROJECT=$(grep '^project=' "$META" | tail -1 | cut -d= -f2- || true)
# Registry switches (bin/fm-project-mode.sh owns the syntax). A project
# registered never-auto-merge refuses standing authority: the task's yolo=on
# is read as off, so the approval guard below applies as it does to any
# yolo-off task.
project_has_switch() {  # <switch>
  [ -n "$PROJECT" ] && FM_DATA_OVERRIDE="${FM_DATA_OVERRIDE:-$FM_HOME/data}" "$SCRIPT_DIR/fm-project-mode.sh" --has "$1" "$PROJECT"
}
if fm_merge_guard_yolo_is_on "${YOLO:-}" && project_has_switch never-auto-merge; then
  YOLO="refused, because project ${PROJECT##*/} is registered never-auto-merge"
fi
# The reviewed head counts only for the PR it was recorded with, and is read
# here, before record_pr_metadata re-registers the PR and refreshes it.
REVIEWED_HEAD=
if [ "$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)" = "$URL" ]; then
  REVIEWED_HEAD=$(grep '^pr_head=' "$META" | tail -1 | cut -d= -f2- || true)
fi

# Read one live GitHub pull request view after gh-axi returns. The selected
# fields distinguish a landed pull request from a merge-queue entry and retain
# the concrete state needed for a refusal. gh supplies the complete queue-aware
# view when available; gh-axi remains the degradation path that can prove a
# landed merge without making gh a prerequisite for the merge abstraction.
FM_PR_GITHUB_STATE=
FM_PR_GITHUB_MERGED=
FM_PR_GITHUB_QUEUED=
FM_PR_GITHUB_BASE=
FM_PR_GITHUB_QUEUE_OBSERVED=false
github_read_outcome_with_gh() {
  local fields line
  local total=0 named=0
  local state='' merged='' queued='' base=''

  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  if ! fields=$(gh api graphql \
    -f query='query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue baseRefName}}}' \
    -F "owner=$PR_OWNER" -F "repo=$PR_REPO" -F "number=$PR_NUMBER" \
    --jq '.data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), "queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")' \
    2>/dev/null) || [ -z "$fields" ]; then
    return 1
  fi
  while IFS= read -r line; do
    total=$((total + 1))
    case "$line" in
      state=*) state=${line#state=} ;;
      merged=*) merged=${line#merged=} ;;
      queued=*) queued=${line#queued=} ;;
      base=*) base=${line#base=} ;;
      *) continue ;;
    esac
    named=$((named + 1))
  done <<FIELDS
$fields
FIELDS
  if [ "$named" -ne 4 ] || [ "$total" -ne 4 ] || [ -z "$state" ] \
    || { [ "$merged" != true ] && [ "$merged" != false ]; } \
    || { [ "$queued" != true ] && [ "$queued" != false ]; } \
    || [ -z "$base" ]; then
    return 1
  fi

  FM_PR_GITHUB_STATE=$state
  FM_PR_GITHUB_MERGED=$merged
  FM_PR_GITHUB_QUEUED=$queued
  FM_PR_GITHUB_BASE=$base
  FM_PR_GITHUB_QUEUE_OBSERVED=true
}

github_read_outcome_with_gh_axi() {
  local output state
  if ! output=$(gh-axi pr view "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" 2>/dev/null); then
    return 1
  fi
  if ! state=$(printf '%s\n' "$output" | awk '
    $1 == "state:" { count++; value=$2 }
    END { if (count == 1 && value != "") print value; else exit 1 }
  '); then
    return 1
  fi
  case "$state" in
    merged)
      FM_PR_GITHUB_STATE=MERGED
      FM_PR_GITHUB_MERGED=true
      FM_PR_GITHUB_QUEUED=false
      ;;
    *)
      FM_PR_GITHUB_STATE=$state
      FM_PR_GITHUB_MERGED=false
      FM_PR_GITHUB_QUEUED=unknown
      ;;
  esac
  FM_PR_GITHUB_BASE=
  FM_PR_GITHUB_QUEUE_OBSERVED=false
}

github_read_outcome() {
  if ! command -v gh >/dev/null 2>&1; then
    github_read_outcome_with_gh_axi && return 0
    echo "error: could not read the GitHub pull request outcome after the merge attempt; PR metadata and merge poll remain recorded" >&2
    return 1
  fi
  # Only a failed gh read falls back. A gh read that completes and reports the
  # pull request as neither merged nor queued is a concrete outcome, not a
  # missing one, so it keeps its own refusal. The gh-axi view cannot observe the
  # merge queue, so it can only turn this into a proved merge or into a refusal.
  github_read_outcome_with_gh && return 0
  if github_read_outcome_with_gh_axi && [ "$FM_PR_GITHUB_MERGED" = true ]; then
    return 0
  fi
  echo "error: could not read the GitHub pull request outcome after the merge attempt: the gh read failed and the gh-axi view could not prove the outcome either; PR metadata and merge poll remain recorded" >&2
  return 1
}

# Read the effective merge-queue method for the observed base branch. The four
# situations the refusal has to keep apart - no queue rule, a rules response
# that could not be read, several rules that disagree, and a rule whose method
# this script does not recognise - are reported as a status rather than folded
# into one failure, because each one means something different to the operator.
FM_PR_GITHUB_QUEUE_METHOD=
FM_PR_GITHUB_QUEUE_METHODS=
FM_PR_GITHUB_QUEUE_STATUS=unreadable
github_read_queue_method() {
  local methods line candidate method='' count=0 branch_path
  local unrecognised=false conflicting=false
  FM_PR_GITHUB_QUEUE_METHOD=
  FM_PR_GITHUB_QUEUE_METHODS=
  FM_PR_GITHUB_QUEUE_STATUS=unreadable
  command -v gh >/dev/null 2>&1 || return 0
  [ -n "$FM_PR_GITHUB_BASE" ] || return 0
  branch_path=$(github_urlencode_path_segment "$FM_PR_GITHUB_BASE")
  if ! methods=$(gh api \
    --paginate "repos/$PR_OWNER/$PR_REPO/rules/branches/$branch_path" \
    --jq '.[] | select(.type == "merge_queue") | "merge_method=" + (.parameters.merge_method // "")' \
    2>/dev/null); then
    return 0
  fi
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      merge_method=*) candidate=${line#merge_method=} ;;
      *) return 0 ;;
    esac
    count=$((count + 1))
    case "$candidate" in
      MERGE|SQUASH|REBASE) ;;
      *) unrecognised=true ;;
    esac
    if [ -z "$FM_PR_GITHUB_QUEUE_METHODS" ] && [ "$count" -eq 1 ]; then
      FM_PR_GITHUB_QUEUE_METHODS=$candidate
    else
      case ",$FM_PR_GITHUB_QUEUE_METHODS," in
        *",$candidate,"*) ;;
        *)
          FM_PR_GITHUB_QUEUE_METHODS="$FM_PR_GITHUB_QUEUE_METHODS,$candidate"
          conflicting=true
          ;;
      esac
    fi
    method=$candidate
  done <<METHODS
$methods
METHODS
  if [ "$count" -eq 0 ]; then
    FM_PR_GITHUB_QUEUE_STATUS=none
  elif [ "$conflicting" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=conflicting
  elif [ "$unrecognised" = true ]; then
    FM_PR_GITHUB_QUEUE_STATUS=unrecognised
  else
    FM_PR_GITHUB_QUEUE_STATUS=single
    FM_PR_GITHUB_QUEUE_METHOD=$method
  fi
}

record_pr_metadata() {
  if ! "$SCRIPT_DIR/fm-pr-check.sh" "$ID" "$URL"; then
    return 1
  fi
  grep -qxF "pr=$URL" "$META" || {
    echo "error: PR metadata recording failed" >&2
    return 1
  }
}

FM_PR_GITHUB_AUTO_REQUESTED=false
FM_PR_GITHUB_MERGE_ACCEPTED=false
FM_PR_GITHUB_CALLER_METHOD=

# The single gate every statement about what the forge accepted, armed, or
# reported has to pass. A merge command that failed accepted nothing, so no
# such statement may be made on its path, and routing them all through one
# predicate keeps a later one from being written without the gate.
github_merge_command_succeeded() {
  [ "$FM_PR_GITHUB_MERGE_ACCEPTED" = true ]
}

github_report_forge_output() {
  local output=$1 line
  github_merge_command_succeeded || return 0
  [ -n "$output" ] || return 0
  echo "error: the merge command's own output follows, quoted; it is the forge CLI's report, not this script's verdict:" >&2
  while IFS= read -r line; do
    printf 'error: > %s\n' "$line" >&2
  done <<OUTPUT
$output
OUTPUT
}

github_state_is_open() {
  case "$FM_PR_GITHUB_STATE" in
    [oO][pP][eE][nN]) return 0 ;;
    *) return 1 ;;
  esac
}

# Whether the caller's own named method is the one the queue is configured for,
# compared without regard to the spelling either side happens to use.
github_caller_method_is() {
  case "$FM_PR_GITHUB_CALLER_METHOD" in
    [mM][eE][rR][gG][eE]) [ "$1" = merge ] ;;
    [sS][qQ][uU][aA][sS][hH]) [ "$1" = squash ] ;;
    [rR][eE][bB][aA][sS][eE]) [ "$1" = rebase ] ;;
    *) return 1 ;;
  esac
}

github_report_queue_rules() {
  local queue_method methods_display
  github_read_queue_method
  case "$FM_PR_GITHUB_QUEUE_STATUS" in
    single)
      case "$FM_PR_GITHUB_QUEUE_METHOD" in
        MERGE) queue_method=merge ;;
        SQUASH) queue_method=squash ;;
        REBASE) queue_method=rebase ;;
      esac
      if github_merge_command_succeeded \
        && [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ] \
        && github_caller_method_is "$queue_method"; then
        printf 'error: this run refuses even though the request for %s was accepted with the exact flags base branch %s requires (--auto --%s): the pull request has still not entered the merge queue, so no landed or queued outcome is proven; re-check the pull request'"'"'s merge queue state before retrying\n' \
          "$URL" "$FM_PR_GITHUB_BASE" "$queue_method" >&2
      else
        printf 'error: base branch %s requires the merge queue; retry with: %s %s %s -- --auto --%s\n' \
          "$FM_PR_GITHUB_BASE" "$0" "$ID" "$URL" "$queue_method" >&2
      fi
      ;;
    conflicting)
      printf 'error: base branch %s has conflicting merge queue methods (%s); exact retry flags are ambiguous\n' \
        "$FM_PR_GITHUB_BASE" "${FM_PR_GITHUB_QUEUE_METHODS//,/, }" >&2
      ;;
    unrecognised)
      methods_display=${FM_PR_GITHUB_QUEUE_METHODS//,/, }
      [ -n "$methods_display" ] || methods_display='<none reported>'
      printf 'error: base branch %s requires the merge queue, but its configured merge method (%s) is not one this script recognises, so exact retry flags cannot be named\n' \
        "$FM_PR_GITHUB_BASE" "$methods_display" >&2
      ;;
    unreadable)
      printf 'error: the branch rules for base branch %s could not be read, so a merge queue requirement can be neither confirmed nor ruled out here\n' \
        "${FM_PR_GITHUB_BASE:-<unknown>}" >&2
      ;;
  esac
}

github_report_unmerged_outcome() {
  printf 'error: GitHub merge outcome was not successful: state=%s, merged=%s, isInMergeQueue=%s\n' \
    "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
  if ! github_state_is_open || [ "$FM_PR_GITHUB_MERGED" != false ] \
    || [ "$FM_PR_GITHUB_QUEUED" = true ]; then
    return 0
  fi
  if [ "$FM_PR_GITHUB_AUTO_REQUESTED" = true ]; then
    if github_merge_command_succeeded; then
      printf 'error: auto-merge was requested and armed for %s, but nothing is merged or in the merge queue yet, so this run refuses instead of reporting an unproved merge\n' \
        "$URL" >&2
    else
      printf 'error: auto-merge was requested for %s, but the merge command itself failed, so nothing was enabled, merged or queued\n' \
        "$URL" >&2
    fi
  fi
  if [ "$FM_PR_GITHUB_QUEUE_OBSERVED" != true ]; then
    printf 'error: the merge queue could not be observed for %s because the queue-aware read was unavailable, so a pull request already in the merge queue cannot be told apart from one that never entered it; re-check the pull request'"'"'s merge queue state before retrying\n' \
      "$URL" >&2
    return 0
  fi
  github_report_queue_rules
}

# The PR's reported checks, read before anything is recorded or merged. A read
# that fails is not green, and a PR that reports no checks at all refuses: no
# check has verified it, which is exactly the state of a repository with no CI
# wired to its pull requests. bin/fm-pr-checks-lib.sh owns the reads.
FM_PR_CHECKS_READ=
github_check_checks_green() {
  if ! { command -v gh >/dev/null 2>&1 && github_read_checks_with_gh; } \
    && ! github_read_checks_with_gh_axi; then
    fm_merge_guard_add_reason "the checks on $URL could not be read, so a failing or pending check cannot be ruled out"
    return 0
  fi
  FM_PR_CHECKS_READ=1
  [ -z "$FM_PR_CHECKS_NONE" ] || fm_merge_guard_add_reason "no checks ran on $URL, so nothing has verified the pull request; a repository with no CI wired to its pull requests stays unverified until checks exist"
  [ -z "$FM_PR_CHECKS_FAILING" ] || fm_merge_guard_add_reason "checks are failing: $FM_PR_CHECKS_FAILING"
  [ -z "$FM_PR_CHECKS_PENDING" ] || fm_merge_guard_add_reason "checks are still pending: $FM_PR_CHECKS_PENDING"
}

github_check_reviewed_head() {
  if [ -z "$REVIEWED_HEAD" ]; then
    fm_merge_guard_add_reason "no reviewed head is recorded for $URL: bin/fm-pr-check.sh records pr_head= when it registers the pull request ready, so this merge cannot be bound to a reviewed commit"
  elif [ -z "$FM_PR_LIVE_HEAD" ]; then
    fm_merge_guard_add_reason "the live head of $URL could not be read, so it cannot be matched to the reviewed head $REVIEWED_HEAD"
  elif [ "$FM_PR_LIVE_HEAD" != "$REVIEWED_HEAD" ]; then
    fm_merge_guard_add_reason "the head of $URL moved to $FM_PR_LIVE_HEAD after bin/fm-pr-check.sh recorded $REVIEWED_HEAD as the reviewed head, so nothing has reviewed the commit that would merge"
  fi
}

github_check_required_checks() {
  local base=$FM_PR_LIVE_BASE source missing
  local unruled="so a required check that has not reported cannot be ruled out"
  if [ -z "$base" ]; then
    fm_merge_guard_add_reason "the base branch of $URL could not be read, $unruled"
    return 0
  fi
  github_read_required_contexts
  while IFS= read -r source; do
    [ -n "$source" ] || continue
    fm_merge_guard_add_reason "the $source of base branch $base could not be read, $unruled"
  done <<UNREAD
$FM_PR_REQUIRED_UNREAD
UNREAD
  # Unreadable checks already refuse; nothing reported can be compared then.
  [ -n "$FM_PR_CHECKS_READ" ] || return 0
  missing=$(github_unreported_required_contexts)
  [ -z "$missing" ] \
    || fm_merge_guard_add_reason "required checks have not reported on $URL at head ${FM_PR_LIVE_HEAD:-<unread>}: $missing"
}

# The review manifest and the PR body format, re-verified from the forge and the
# task worktree at merge time; bin/fm-review-manifest.sh owns both contracts.
github_check_review_manifest() {
  local out rc=0 line digest
  local -a verify_args
  digest=$(grep '^pipeline_sha256=' "$META" | tail -1 | cut -d= -f2- || true)
  verify_args=("$URL" --mode "${MODE:-unknown}" --pipeline-digest "$digest")
  [ -z "$WT" ] || [ ! -d "$WT" ] || verify_args+=(--worktree "$WT")
  out=$("$SCRIPT_DIR/fm-review-manifest.sh" verify "${verify_args[@]}" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] && return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    fm_merge_guard_add_reason "${line#error: }"
  done <<REVIEW
$out
REVIEW
}

FM_MERGE_GUARD_DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
FM_MERGE_APPROVAL_INSTRUCTION=false
FM_MERGE_APPROVAL_DECISION=false
fm_merge_guard_check_accepted_blocked "$ID" "$META"
github_read_head_and_base || true
github_check_reviewed_head
github_check_checks_green
github_check_required_checks
github_check_review_manifest
if ! fm_merge_guard_yolo_is_on "${YOLO:-}"; then
  if [ -n "$CAPTAIN_INSTRUCTION" ] \
    && fm_merge_guard_names_pr_or_task "$CAPTAIN_INSTRUCTION" "$ID" "$PR_NUMBER"; then
    FM_MERGE_APPROVAL_INSTRUCTION=true
  elif fm_merge_guard_check_pr_decision "$ID" "$PR_NUMBER"; then
    FM_MERGE_APPROVAL_DECISION=true
  fi
  if [ "$FM_MERGE_APPROVAL_INSTRUCTION" != true ] && [ "$FM_MERGE_APPROVAL_DECISION" != true ]; then
    fm_merge_guard_add_reason "standing merge authority is off (yolo=${YOLO:-missing}), and no approval names this PR or task $ID: a recorded captain decision on $ID whose answer explicitly approves the merge, or --captain-instruction naming PR $PR_NUMBER or task $ID, is required"
    fm_merge_guard_resolve "$ID" fm-pr-merge "$URL" "" || exit 1
  fi
fi
fm_merge_guard_resolve "$ID" fm-pr-merge "$URL" "$CAPTAIN_INSTRUCTION" || exit 1
if ! fm_merge_guard_yolo_is_on "${YOLO:-}"; then
  if [ "$FM_MERGE_APPROVAL_DECISION" = true ]; then
    fm_merge_guard_record_approval "$ID" fm-pr-merge "$URL" "$PR_NUMBER" \
      captain-decision "$FM_MERGE_GUARD_DECISION_ANSWER" "$FM_MERGE_GUARD_DECISION_MODE" || exit 1
  fi
  if [ "$FM_MERGE_APPROVAL_INSTRUCTION" = true ]; then
    fm_merge_guard_record_approval "$ID" fm-pr-merge "$URL" "$PR_NUMBER" \
      captain-instruction "$CAPTAIN_INSTRUCTION" || exit 1
  fi
fi

# The guard above owns the review-manifest decision for this merge, including a
# recorded captain override, so the re-registration it triggers must not repeat
# that refusal.
export FM_PR_CHECK_REVIEW_OVERRIDE=1

# Record before the forge call. This arms the merge poll without claiming a
# landed outcome, so even a provider read failure after a real merge cannot
# leave teardown without the PR identity it needs to verify the result.
record_pr_metadata || exit 1

# A project registered draft-until-merge-word keeps its PR a draft until the
# captain's merge word, so the PR is marked ready here: after every guard and
# the merge approval passed, immediately before the forge merge. gh's ready
# command leaves an already-ready PR as it is, and a failure refuses the merge.
if project_has_switch draft-until-merge-word; then
  if ! ready_output=$(gh-axi pr ready "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" 2>&1); then
    [ -z "$ready_output" ] || printf '%s\n' "$ready_output" >&2
    echo "error: refusing to merge $URL: project ${PROJECT##*/} is registered draft-until-merge-word and the draft could not be marked ready; PR metadata and merge poll remain recorded" >&2
    exit 1
  fi
fi

merge_output=
merge_args=()
if ! caller_has_merge_method "$@"; then
  merge_args=(--squash)
fi
# Bind the forge merge to the head the guards judged: the reviewed head, or the
# live head the captain's instruction accepted in its place.
MATCH_HEAD=${FM_PR_LIVE_HEAD:-$REVIEWED_HEAD}
[ -z "$MATCH_HEAD" ] || merge_args+=(--match-head-commit "$MATCH_HEAD")
if caller_requested_auto_merge "$@"; then
  FM_PR_GITHUB_AUTO_REQUESTED=true
fi
FM_PR_GITHUB_CALLER_METHOD=$(caller_merge_method "$@")
if merge_output=$(gh-axi pr merge "$PR_NUMBER" --repo "$PR_OWNER/$PR_REPO" \
  "${merge_args[@]+"${merge_args[@]}"}" "$@" 2>&1); then
  FM_PR_GITHUB_MERGE_ACCEPTED=true
else
  merge_status=$?
  [ -z "$merge_output" ] || printf '%s\n' "$merge_output" >&2
  if github_read_outcome; then
    if [ "$FM_PR_GITHUB_MERGED" != true ] && [ "$FM_PR_GITHUB_QUEUED" != true ]; then
      github_report_unmerged_outcome
    else
      printf 'actionable: the merge command for %s failed, but the pull request reads back as state=%s, merged=%s, isInMergeQueue=%s\n' \
        "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED" >&2
    fi
  fi
  exit "$merge_status"
fi
if ! github_read_outcome; then
  github_report_forge_output "$merge_output"
  exit 1
fi
if [ "$FM_PR_GITHUB_MERGED" = true ]; then
  printf 'verified: %s is merged (state=%s, merged=%s, isInMergeQueue=%s)\n' \
    "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
elif [ "$FM_PR_GITHUB_QUEUED" = true ]; then
  printf 'verified: %s is queued (state=%s, merged=%s, isInMergeQueue=%s)\n' \
    "$URL" "$FM_PR_GITHUB_STATE" "$FM_PR_GITHUB_MERGED" "$FM_PR_GITHUB_QUEUED"
  exit 0
else
  github_report_forge_output "$merge_output"
  github_report_unmerged_outcome
  exit 1
fi

# Reached only after the forge confirmed the merge landed: every refusal above
# exits non-zero, and a queued merge exits without an outcome while its
# existing poll remains armed.
outcome_rc=0
fm_merge_outcome_report "$FM_HOME" "$STATE" "$ID" "$URL" self || outcome_rc=$?
case "$outcome_rc" in
  0) ;;
  3)
    printf 'actionable: merged %s but could not report it upward: this home has no readable secondmate identity or parent binding (.fm-secondmate-home, .fm-secondmate-parent)\n' \
      "$URL" >&2
    ;;
  *)
    printf 'actionable: merged %s but could not record the outcome for supervision\n' "$URL" >&2
    ;;
esac

# A verified merge also arms one bounded custom check that watches the base
# branch's CI for the merge commit, so a red main run cannot hide until the
# next PR lands on it: bin/fm-main-ci-watch.sh owns the armed artifact and
# bin/fm-main-ci-poll.sh owns the verdicts. Arming happens only here, after
# the merge is proven, and a failure warns rather than misreporting a merge
# that already landed.
if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-main-ci-watch.sh" "$ID" "$URL"; then
  printf 'actionable: merged %s but could not arm the base-branch CI watch\n' "$URL" >&2
fi
