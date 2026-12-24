#!/usr/bin/env bash
# Record a PR-ready task: store one validated canonical pr=<url> and the forge's
# exact pr_head=<sha> when available, then atomically arm a static merge poll.
# See bin/fm-pr-lib.sh for the merge-poll registration and execution contract.
# A GitHub pull request URL and a GitLab merge request URL are both accepted,
# including a merge request on a self-hosted GitLab instance.
# Initial ship PR registration requires complete acceptance evidence
# (bin/fm-receipt-check.sh <task-id> exits 0); missing or invalid receipts
# refuse registration naming the criteria.
# A GitHub pull request the forge reports as a draft is refused before anything
# is recorded or armed: a draft cannot be merged, so a poll armed on it would
# wait for an event that cannot occur. Mark it ready for review and arm again;
# a lane that keeps a draft on purpose declares a wait instead of done. An
# unreadable draft state does not refuse, like the optional head read below.
# A project registered draft-until-merge-word (bin/fm-project-mode.sh, looked
# up by the basename of the task's project=) registers its draft instead:
# bin/fm-pr-merge.sh marks it ready only after the merge approval passes.
# Initial direct-PR registration also applies the named-head gate owned by
# bin/fm-worktree-clean-lib.sh: the worker copy's HEAD must be reachable outside
# that copy. A no-mistakes ship's named head is the forge head its run is proven
# against below.
# A ship PR-ready also proves its review manifest and body format through
# bin/fm-review-manifest.sh, whose header owns the GitHub-only contract and
# coverage disclosure. A verified Pipeline digest is atomically recorded as
# pipeline_sha256= for the merge guard; GitLab skips this gate with a notice.
# A no-mistakes task additionally proves its run from No-Mistakes' own status:
# `axi status` in the task worktree must report a run whose branch is the task
# branch, whose pr is this URL, and whose full head_sha equals the forge's PR
# head, and the run must be passed or CI-green (fm_nm_run_is_pr_ready). That
# run id is recorded as nm_run_id=<id>; the decision-evidence audit owned by
# bin/fm-nm-run-lib.sh then runs against it as that guarantee's single
# PR-ready owner. Its `axi rounds --json` audit refuses registration naming
# missing firstmate decisions or unreadable pipeline decision evidence;
# bin/fm-nm-run-lib.sh owns origin requirements and gate-response matching.
# Re-registering the recorded pr= URL refreshes pr_head= and re-arms the poll
# without re-running the evidence and run-identity handoff gates, provided a
# no-mistakes ship also has nm_run_id= recorded. Ship re-registration still
# re-verifies the review manifest unless the merge guard owns that decision.
# Older no-mistakes records without that run identity and
# registrations of a different URL are gated in full. fm-pr-merge.sh calls this
# before every merge, and reconciliation re-arms a skipped poll.
# Publication is serialized per task through state/.<task-id>.pr-publication.lock
# (a mkdir lock) so a concurrent registration cannot interleave its metadata
# replacement with this one; bin/fm-watch.sh defers a pre-metadata poll while
# that lock is fresh.
# A second mate's id is refused: its PRs are tracked under a main-owned landing
# record, and a landing id re-arms its poll through bin/fm-landing.sh instead of
# the ship gates above. In a remote second mate's home a successful check also
# reports the validated PR's custody upward (bin/fm-landing.sh report).
# Usage: fm-pr-check.sh <task-id> <pr-url>
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-worktree-clean-lib.sh
. "$SCRIPT_DIR/fm-worktree-clean-lib.sh"

NM_TIMEOUT=${FM_PR_CHECK_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac

if [ "$#" -ne 2 ]; then
  echo "error: invalid PR check request" >&2
  exit 2
fi
ID=$1
RAW_URL=$2
if ! fm_pr_task_id_valid "$ID" || ! fm_pr_url_parse "$RAW_URL"; then
  echo "error: invalid PR check request" >&2
  exit 2
fi
URL=$FM_PR_URL
PROVIDER=$FM_PR_PROVIDER
HOST=$FM_PR_HOST
PROJECT_PATH=$FM_PR_PATH
NUMBER=$FM_PR_NUMBER

# A second mate's id never owns a PR: the mate's own record is rewritten on
# every restore, so a poll armed under it is orphaned. Its PRs are tracked by
# a main-owned landing record, whose re-arm bin/fm-landing.sh owns.
if fm_pr_meta_kind_is "$STATE/$ID.meta" secondmate; then
  echo "error: $ID is a second mate; its PRs are landed under a main-owned landing record (bin/fm-landing.sh), never under its own id" >&2
  exit 2
fi
if fm_pr_meta_kind_is "$STATE/$ID.meta" landing; then
  exec "$SCRIPT_DIR/fm-landing.sh" rearm "$ID" "$URL"
fi

pr_check_lease_cleanup() {
  fm_lease_guard_release || true
}
trap pr_check_lease_cleanup EXIT
fm_lease_guard "$ID" "PR check registration"

# A prior exact merged result may have queued its durable wake immediately
# before interruption.
# Finish only its identity-bound receipt before publishing a replacement poll.
fm_pr_poll_retirement_recover_one "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh" || {
  echo "error: pending PR poll retirement could not be validated" >&2
  exit 1
}

META_SNAPSHOT=$(mktemp "$STATE/.fm-pr-meta-snapshot.XXXXXX") || exit 1
META_RECORDS=$(mktemp "$STATE/.fm-pr-meta-records.XXXXXX") || { rm -f -- "$META_SNAPSHOT"; exit 1; }
META_UPDATED=$(mktemp "$STATE/.fm-pr-meta-updated.XXXXXX") \
  || { rm -f -- "$META_SNAPSHOT" "$META_RECORDS"; exit 1; }
PUBLICATION_LOCK=
pr_check_cleanup() {
  fm_lease_guard_release || true
  fm_pr_poll_cleanup
  rm -f -- "$META_SNAPSHOT" "$META_RECORDS" "$META_UPDATED"
  [ -z "$PUBLICATION_LOCK" ] || rmdir "$PUBLICATION_LOCK" 2>/dev/null || true
}
trap pr_check_cleanup EXIT
trap 'exit 1' HUP INT TERM
FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-receipt-store.sh" "$ID" meta-read "$META_SNAPSHOT" \
  || { echo "error: task metadata is unavailable" >&2; exit 1; }
META="$META_SNAPSHOT"

# Refuse to arm a GitLab watch with no glab on PATH. The poll is silent on
# every error by design, so a missing CLI would be indistinguishable from a
# merge request that is never merged. Arming is the one point where that can be
# reported, so the absent tool stops the watch here instead of watching nothing.
if [ "$PROVIDER" = gitlab ] && ! command -v glab >/dev/null 2>&1; then
  echo "error: watching a GitLab merge request requires glab on PATH" >&2
  exit 1
fi

# The draft state is read before anything is recorded or armed. Only a positive
# draft reading refuses, because an unreadable one must not block arming.
PROJECT=$(grep '^project=' "$META" | tail -1 | cut -d= -f2- || true)
if [ "$PROVIDER" = github ] && command -v gh >/dev/null 2>&1 \
  && ! { [ -n "$PROJECT" ] && FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-project-mode.sh" --has draft-until-merge-word "$PROJECT"; }; then
  DRAFT_JSON=$(gh pr view "$URL" --json isDraft 2>/dev/null || true)
  if [ "$(fm_pr_json_draft_state "$DRAFT_JSON")" = true ]; then
    echo "error: PR-ready refused for $ID: $URL is a draft pull request, which cannot be merged; mark it ready for review and report again, or declare a wait instead of done if the draft is deliberate" >&2
    exit 1
  fi
fi

"$FM_ROOT/bin/fm-guard.sh" || true

# pr_head is recorded only from a forge-observed value.
# bin/fm-teardown.sh reads the head from the forge at teardown rather than from
# metadata and falls back to its provider-agnostic content check, and
# bin/fm-review-diff.sh resolves the head from the remote when none is recorded.
WT=$(grep '^worktree=' "$META" | tail -1 | cut -d= -f2- || true)
PR_HEAD=
if [ "$PROVIDER" = github ] && [ -n "$WT" ] && [ -d "$WT" ] && command -v gh >/dev/null 2>&1; then
  if REMOTE_HEAD=$(cd "$WT" && gh pr view "$URL" --json headRefOid -q .headRefOid 2>/dev/null) \
    && fm_pr_head_valid "$REMOTE_HEAD"; then
    PR_HEAD=$REMOTE_HEAD
  fi
fi

# Every ship PR-ready requires complete acceptance evidence; a PR already
# recorded for this task passed the handoff gates at its registration.
KIND=$(grep '^kind=' "$META" | tail -1 | cut -d= -f2- || true)
MODE=$(grep '^mode=' "$META" | tail -1 | cut -d= -f2- || true)
RECORDED_PR=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
NM_RUN_ID=$(grep '^nm_run_id=' "$META" | tail -1 | cut -d= -f2- || true)
ALREADY_REGISTERED=0
if [ "$RECORDED_PR" = "$URL" ]; then
  if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
    [ -z "$NM_RUN_ID" ] || ALREADY_REGISTERED=1
  else
    ALREADY_REGISTERED=1
  fi
fi
if [ "$ALREADY_REGISTERED" -eq 0 ] && [ "$KIND" = ship ]; then
  EVIDENCE_RC=0
  EVIDENCE_OUT=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-receipt-check.sh" "$ID" 2>&1) || EVIDENCE_RC=$?
  if [ "$EVIDENCE_RC" -ne 0 ]; then
    EVIDENCE_DETAIL=$(printf '%s' "$EVIDENCE_OUT" | jq -r '
      if .status == "invalid" then "invalid evidence: " + (.invalid | join("; "))
      elif .status == "missing" then "missing evidence: " + (.missing | join(", "))
      else "evidence check failed" end' 2>/dev/null || printf 'evidence check failed')
    echo "error: PR-ready refused for $ID: $EVIDENCE_DETAIL" >&2
    exit 1
  fi
  if [ "$MODE" = direct-PR ]; then
    [ -n "$WT" ] && [ -d "$WT" ] \
      || { echo "error: PR-ready refused for $ID: the named head cannot be verified without the task worktree" >&2; exit 1; }
    GATE_REASON=$(fm_worktree_named_head_gate "$WT" "$PROJECT" "$MODE") \
      || { echo "error: PR-ready refused for $ID: $GATE_REASON" >&2; exit 1; }
  fi
fi

# A no-mistakes task proves its run from No-Mistakes' own status, then passes
# the decision-evidence audit owned by bin/fm-nm-run-lib.sh (process-evidence
# limitation owned by bin/fm-classify-lib.sh).
if [ "$ALREADY_REGISTERED" -eq 0 ] && [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
  NM_RUN_ID=
  [ -n "$WT" ] && [ -d "$WT" ] || { echo "error: no-mistakes PR-ready requires the task worktree" >&2; exit 1; }
  NM_OUT=$(fm_nm_run_checked "$WT" "$NM_TIMEOUT" axi status) \
    || { echo "error: No-Mistakes status could not be observed for $ID" >&2; exit 1; }
  NM_RUN_ID=$(fm_nm_field "$NM_OUT" id)
  NM_BRANCH=$(fm_nm_field "$NM_OUT" branch)
  NM_PR=$(fm_nm_field "$NM_OUT" pr)
  NM_HEAD=$(fm_nm_field "$NM_OUT" head_sha)
  case "$NM_RUN_ID" in ''|*[!A-Za-z0-9._-]*) echo "error: No-Mistakes status reports no run for $ID" >&2; exit 1 ;; esac
  fm_nm_branch_matches_worktree "$WT" "$NM_BRANCH" \
    || { echo "error: No-Mistakes run $NM_RUN_ID is on branch '$NM_BRANCH', not the task branch" >&2; exit 1; }
  [ "$NM_PR" = "$URL" ] \
    || { echo "error: No-Mistakes run $NM_RUN_ID opened '$NM_PR', not $URL" >&2; exit 1; }
  [ -n "$PR_HEAD" ] \
    || { echo "error: the forge's PR head could not be observed, so run $NM_RUN_ID cannot be matched to $URL" >&2; exit 1; }
  [ "$NM_HEAD" = "$PR_HEAD" ] \
    || { echo "error: No-Mistakes run $NM_RUN_ID validated head ${NM_HEAD:-<none>} but the PR head is $PR_HEAD; let the pipeline reconcile the branch and re-report" >&2; exit 1; }
  fm_nm_run_is_pr_ready "$WT" "$NM_TIMEOUT" "$NM_OUT" "$NM_RUN_ID" \
    || { echo "error: No-Mistakes run $NM_RUN_ID is neither passed nor CI-green" >&2; exit 1; }
  ASK_USER_RC=0
  ASK_USER_REPORT=$(fm_nm_ask_user_decisions "$WT" "$NM_TIMEOUT" "$NM_RUN_ID" "$STATE/$ID.status" "$NM_OUT") \
    || ASK_USER_RC=$?
  if [ "$ASK_USER_RC" -ne 0 ]; then
    if [ "$ASK_USER_RC" -eq 1 ]; then
      echo "error: No-Mistakes run $NM_RUN_ID resolved ask-user findings without matching firstmate decisions" >&2
      printf '%s\n' "$ASK_USER_REPORT" >&2
      echo "error: firstmate must record one resolved [key=nm-$NM_RUN_ID-<step>] line per gate response in state/$ID.status (use -r<round> for later recovery appends; bare and -detail keys follow gate openings)" >&2
    else
      echo "error: No-Mistakes run $NM_RUN_ID ask-user decision evidence could not be read" >&2
      [ -z "$ASK_USER_REPORT" ] || printf '%s\n' "$ASK_USER_REPORT" >&2
    fi
    exit 1
  fi
fi

# The review manifest and body format are verified from the forge, not from the
# worker's report, so a body whose table came back only in prose cannot pass.
# The disclosure is held until publication succeeds and printed with the arm
# line, so a registration that refuses never claims coverage it did not record.
REVIEW_DISCLOSURE=
PIPELINE_DIGEST=
REVIEW_VERIFIED=0
if [ "$KIND" = ship ]; then
  if [ "${FM_PR_CHECK_REVIEW_OVERRIDE:-0}" = 1 ]; then
    echo "notice: review manifest verification delegated to the caller for $ID" >&2
  else
    REVIEW_ARGS=("$URL" --mode "$MODE")
    [ -z "$WT" ] || [ ! -d "$WT" ] || REVIEW_ARGS+=(--worktree "$WT")
    REVIEW_RC=0
    REVIEW_OUT=$("$SCRIPT_DIR/fm-review-manifest.sh" verify "${REVIEW_ARGS[@]}" 2>&1) || REVIEW_RC=$?
    if [ "$REVIEW_RC" -ne 0 ]; then
      printf '%s\n' "$REVIEW_OUT" >&2
      echo "error: PR-ready refused for $ID: the review manifest or the PR body does not pass bin/fm-review-manifest.sh" >&2
      exit 1
    fi
    PIPELINE_DIGEST=$(printf '%s\n' "$REVIEW_OUT" | sed -n 's/^pipeline_sha256=//p')
    REVIEW_DISCLOSURE=$(printf '%s\n' "$REVIEW_OUT" | sed '/^pipeline_sha256=/d')
    REVIEW_VERIFIED=1
  fi
fi

fm_pr_poll_prepare "$STATE" "$ID" "$PROVIDER" "$URL" "$HOST" "$PROJECT_PATH" "$NUMBER" "$SCRIPT_DIR/fm-pr-poll.sh" \
  || { echo "error: could not prepare PR poll" >&2; exit 1; }

PUBLICATION_LOCK="$STATE/.$ID.pr-publication.lock"
mkdir "$PUBLICATION_LOCK" 2>/dev/null \
  || { PUBLICATION_LOCK=; echo "error: PR publication is locked by another registration" >&2; exit 1; }
printf 'pr=%s\n' "$URL" > "$META_RECORDS" || exit 1
[ -z "$PR_HEAD" ] || printf 'pr_head=%s\n' "$PR_HEAD" >> "$META_RECORDS" || exit 1
META_REPLACE_KEYS=pr,pr_head
if [ "$REVIEW_VERIFIED" -eq 1 ]; then
  META_REPLACE_KEYS="$META_REPLACE_KEYS,pipeline_sha256"
  [ -z "$PIPELINE_DIGEST" ] || printf 'pipeline_sha256=%s\n' "$PIPELINE_DIGEST" >> "$META_RECORDS" || exit 1
fi
if [ -n "$NM_RUN_ID" ]; then
  printf 'nm_run_id=%s\n' "$NM_RUN_ID" >> "$META_RECORDS" || exit 1
  META_REPLACE_KEYS="$META_REPLACE_KEYS,nm_run_id"
fi
fm_pr_poll_publish_prepared defer-metadata || {
  echo "error: could not publish PR poll" >&2
  exit 1
}
if ! FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" FM_RECEIPT_META_REPLACE_KEYS="$META_REPLACE_KEYS" \
  "$SCRIPT_DIR/fm-receipt-store.sh" "$ID" meta-replace "$META" "$META_RECORDS" "$META_UPDATED"; then
  fm_pr_poll_revoke_final || true
  echo "error: PR metadata publication could not be recorded" >&2
  exit 1
fi
mv -f -- "$META_UPDATED" "$META"
fm_pr_metadata_identity_parse "$META" || { fm_pr_poll_revoke_final || true; exit 1; }
[ "$FM_PR_META_PROVIDER" = "$PROVIDER" ] && [ "$FM_PR_META_URL" = "$URL" ] \
  && [ "$FM_PR_META_HOST" = "$HOST" ] && [ "$FM_PR_META_PATH" = "$PROJECT_PATH" ] \
  && [ "$FM_PR_META_NUMBER" = "$NUMBER" ] \
  || { fm_pr_poll_revoke_final || true; exit 1; }
fm_pr_poll_artifacts_valid "$STATE" "$ID" "$SCRIPT_DIR/fm-pr-poll.sh" \
  || { fm_pr_poll_revoke_final || true; echo "error: published PR poll is invalid" >&2; exit 1; }
# A remote second mate reports the validated PR's custody upward before its
# worker can be released; the main home's landing record keeps it (bin/fm-landing.sh).
"$SCRIPT_DIR/fm-landing.sh" report "$ID" >/dev/null \
  || echo "warning: could not report PR custody for $ID to the main home" >&2
[ -z "$REVIEW_DISCLOSURE" ] || printf '%s\n' "$REVIEW_DISCLOSURE"
printf 'armed: state/%s.check.sh\n' "$ID"
# Keep the pinned waiting message current after a PR turns ready.
# Best effort: a failed refresh never blocks the arm.
if [ -x "$SCRIPT_DIR/fm-ext-waiting-pin.sh" ]; then
  FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-ext-waiting-pin.sh" refresh >/dev/null 2>&1 || true
fi
