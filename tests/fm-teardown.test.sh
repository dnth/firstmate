#!/usr/bin/env bash
# Tests for bin/fm-teardown.sh's landed-work safety and stale-lock recovery.
#
# The check refuses to tear down a worktree whose work has not LANDED, because
# treehouse return hard-resets the worktree. "Landed" means reachable from a remote
# OR - for a normal ship task whose commits are not so reachable - its PR is merged
# and GitHub reports a PR head that contains the current local work, or its content
# is already in the up-to-date default branch.
#
# Covers three fixes:
#   - local-only fork-remote: a fork IS a remote, so fork-pushed upstream-
#     contribution PRs are teardown-eligible (the pre-fix code false-refused them).
#   - squash-merge-then-delete-branch: the branch's own commits live nowhere on a
#     remote after a squash merge deletes the head branch, yet the change is fully in
#     main. Reachability alone false-refused this common GitHub flow; the check now
#     recognizes a merged PR head containing the local work (or the content already
#     in main) as landed.
#   - teardown-lock-race: a killed crew process can leave a transient worktree
#     git index.lock that blocks teardown. The return path retries on the lock
#     error signature (even if the lock self-clears mid-check), then only removes a
#     provably stale lock before re-running safety checks.
#
# Matrix:
#   (a) local-only + HEAD on a fork remote-tracking branch     -> ALLOW  (fork fix)
#   (b) local-only + truly unpushed work (no remote, not main) -> REFUSE (safety)
#   (c) local-only + merged into local main, no remote         -> ALLOW  (no regression)
#   (d) no-mistakes + HEAD on origin remote-tracking branch    -> ALLOW  (no regression)
#   (e) no-mistakes + unpushed, no PR, content not in default  -> REFUSE (safety)
#   (f) local-only + truly unpushed + --force                  -> ALLOW  (escape hatch)
#   (g) no-mistakes + squash-merged PR, exact PR head          -> ALLOW  (squash fix)
#   (h) no-mistakes + no PR but content already in default     -> ALLOW  (content fallback)
#   (i) no-mistakes + dirty worktree, even when work landed     -> REFUSE (dirty wins)
#   (j) no-mistakes + gh lookup errors + content not in default -> REFUSE (fail-safe)
#   (k) no-mistakes + merged PR but HEAD moved afterward        -> REFUSE (stale PR)
#   (l) no-mistakes + stale origin/main but fetched content     -> ALLOW  (fresh fetch)
#   (m) no-mistakes + local HEAD ancestor of merged PR head     -> ALLOW  (lagging local)
#   (n) no-mistakes + replayed unpushed patch in merged PR head -> ALLOW  (replayed local)
#   (o) fm-pr-check rerun after HEAD moved                      -> no stale pr_head
#   (p) fm-pr-check when local HEAD lags                        -> record remote PR head
#   (q) no-mistakes + NO pr= recorded, PR discovered by branch  -> ALLOW  (yolo/no-CI merge)
#   (aa) no-mistakes + hidden untracked work (status config)   -> REFUSE (all untracked)
#   (ab) no-mistakes + merged PR, replay differs by whitespace -> REFUSE (verbatim ids)
#   (ac) no-mistakes + containment proof Git cannot run        -> REFUSE (names proof)
#   (ad) no-mistakes + commit only on the local mirror remote   -> REFUSE (mirror excluded)
#   (ae) writer saves tracked or untracked work while stopping  -> REFUSE (post-stop proof,
#       before the close marker, branch delete, or worktree return, on both removal paths)
#
# Also covers backlog teardown-lock-race: a git index.lock left in the worktree by a
# killed crew process (bin/fm-teardown.sh's teardown_treehouse_return).
#   (r) provably-stale index.lock (old mtime, no live holder) -> lock removed, ALLOW
#   (r2) holderless index.lock younger than the staleness age  -> wait out the age, ALLOW
#   (r3) holderless index.lock with a future mtime             -> lock kept, REFUSE
#   (s) index.lock with a live holder, any age                -> lock kept, REFUSE
#   (t) lsof error while checking index.lock                  -> lock kept, REFUSE
#   (u) dirty worktree after stale lock cleanup               -> lock removed, REFUSE
#   (v) non-linked repo index.lock                            -> lock removed, ALLOW
#   (w) index.lock mtime read failure                         -> lock kept, REFUSE
#   (x) transient lock cleared after first failed return      -> retry ALLOW
#   (y) persistent lock (never clears, not provably stale)    -> REFUSE loudly
#   (z) no-PR ship whose merged PR is discovered by branch    -> close row carries
#       the landed branch and commit as its completion note
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TEARDOWN="$ROOT/bin/fm-teardown.sh"
PR_CHECK="$ROOT/bin/fm-pr-check.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-tests)
REAL_GIT_FOR_TEST=$(command -v git)
export REAL_GIT_FOR_TEST
REAL_PS_FOR_TEST=$(command -v ps)
export REAL_PS_FOR_TEST
REAL_LSOF_FOR_TEST=$(command -v lsof)
export REAL_LSOF_FOR_TEST

# Build a fresh sandbox for one test case. Sets up:
#   $CASE/state/        - firstmate state dir (with a fresh watcher beacon)
#   $CASE/fakebin/      - mocks for treehouse, tmux (PATH-prepended by caller)
#   $CASE/origin.git/   - bare upstream repo (so the project clone has origin)
#   $CASE/project/      - clone of origin; acts as the firstmate project dir
#   $CASE/wt/           - a worktree of the project (the task worktree)
# Echoes the case dir.
make_case() {
  local name=$1 case_dir fakebin
  case_dir="$TMP_ROOT/$name"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$case_dir/config" "$case_dir/data" "$fakebin"

  # Mocks for the post-check teardown steps. Refuse logic exits before these
  # run; the ALLOW cases need them so the script can complete cleanly.
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
# `treehouse return --force <wt>`: succeed silently.
exit 0
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
# tmux kill-window etc.: succeed silently.
exit 0
SH
  # Default gh-axi mock: no PR is associated with the branch, and viewing any PR
  # number fails. This keeps the landed-work check hermetic (never reaching the real
  # gh-axi) and represents the common "no GitHub PR" baseline. Tests that need a
  # merged PR or a lookup error override this file with the helpers below.
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ; exit 0 ;;
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr view") echo "error: pull request not found" >&2 ; exit 1 ;;
esac
exit 0
SH
  # Default hermetic no-mistakes stub: `axi status` answers FM_FAKE_AXI_STATUS
  # verbatim (empty by default, i.e. no active run - the pre-teardown run-abort
  # step is then a no-op), and `axi abort` appends one line to
  # FM_FAKE_NM_ABORT_LOG when set. This keeps every case hermetic - without it,
  # `command -v no-mistakes` would fall through to whatever real binary
  # happens to be on the test runner's own PATH. Tests exercising the run-abort
  # path override FM_FAKE_AXI_STATUS/FM_FAKE_NM_ABORT_LOG before run_teardown.
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      status)
        shift
        run_id=""
        if [ "${1:-}" = --run ]; then run_id=${2:-}; fi
        if [ -n "${FM_FAKE_NM_ABORT_LOG:-}" ] \
           && grep -Fxq "abort --run $run_id" "$FM_FAKE_NM_ABORT_LOG" 2>/dev/null \
           && [ "${FM_FAKE_NM_ABORT_NOOP:-0}" != 1 ]; then
          if [ "${FM_FAKE_NM_NOT_FOUND_AFTER_ABORT:-0}" = 1 ]; then
            printf 'error: "run \\"%s\\" not found"\n' "$run_id" >&2
            exit 1
          elif [ "${FM_FAKE_NM_EMPTY_AFTER_ABORT:-0}" = 1 ]; then
            exit 0
          elif [ -n "${FM_FAKE_AXI_STATUS_AFTER_ABORT:-}" ]; then
            printf '%s\n' "$FM_FAKE_AXI_STATUS_AFTER_ABORT"
          else
            printf 'run:\n  id: "%s"\n  outcome: cancelled\n' "$run_id"
          fi
        else
          printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"
        fi
        ;;
      abort)
        shift
        [ -z "${FM_FAKE_NM_ABORT_LOG:-}" ] || printf 'abort %s\n' "$*" >> "$FM_FAKE_NM_ABORT_LOG"
        exit 0 ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/treehouse" "$fakebin/tmux" "$fakebin/gh-axi" "$fakebin/gh" "$fakebin/no-mistakes"

  # Bare origin so the clone has an `origin` remote and origin/HEAD.
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  # Seed origin with one commit BEFORE cloning so the clone is not empty.
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"
  # Clone as the project; give it a `main` branch and an origin/HEAD.
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  # Add a worktree on a fresh task branch; that branch is where the crewmate commits.
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main

  # Fresh watcher beacon so fm-guard stays quiet.
  touch "$case_dir/state/.last-watcher-beat"

  printf '%s\n' "$case_dir"
}

add_compatible_tasks_axi() {
  local case_dir=$1
  cat > "$case_dir/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.2.4'
  exit 0
fi
if [ "${1:-}" = update ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'usage: tasks-axi update <id> [flags]'
  printf '%s\n' '  --body-file <path>'
  printf '%s\n' '  --archive-body'
  exit 0
fi
if [ "${1:-}" = mv ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>'
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/tasks-axi"
}
# Write a meta file for the task. Args: case_dir mode kind
write_meta() {
  local case_dir=$1 mode=$2 kind=$3
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=$kind" \
    "mode=$mode" \
    "spawn_gen=teardown-test-task-x1"
}

# A direct-PR task with complete acceptance evidence: fm-pr-check.sh gates every
# ship registration on bin/fm-receipt-check.sh before it records pr=; the
# handoff gates themselves are owned by tests/fm-pr-check-handoff.test.sh.
write_evidence_contract() {  # <case_dir>
  local case_dir=$1
  mkdir -p "$case_dir/data/task-x1"
  printf '# Task\nFixture.\n\n# Acceptance criteria\n- AC1: Fixture works.\n\n# Definition of done\nDelivery contract: mode=direct-PR\n' \
    > "$case_dir/data/task-x1/brief.md"
  printf '%s\n' '{"criterion":"AC1","type":"test","outcome":"success","summary":"fixture","result":"passed"}' \
    > "$case_dir/data/task-x1/evidence.jsonl"
  : > "$case_dir/data/task-x1/.evidence.lock"
}

# Seed a real backlog carrying task-x1 as In flight, so a teardown in this case
# exercises the fused close transition against the real tasks-axi CLI.
seed_backlog_in_flight() {
  local case_dir=$1
  mkdir -p "$case_dir/data"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
    > "$case_dir/data/backlog.md"
  tasks-axi add task-x1 "item for task-x1" --kind ship \
    --file "$case_dir/data/backlog.md" >/dev/null
  tasks-axi start task-x1 --file "$case_dir/data/backlog.md" >/dev/null
}

backlog_row_state() {
  local case_dir=$1
  tasks-axi show task-x1 --file "$case_dir/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

# Commit something on the worktree's task branch. Args: case_dir [message]
wt_commit() {
  local case_dir=$1 msg=${2:-wt work}
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t \
    commit -q --allow-empty -m "$msg"
}

# Add a fork bare repo and register it as a remote on the project, then push
# the worktree's task branch to it and fetch into the project so the worktree
# sees the remote-tracking ref. Args: case_dir
add_fork_with_pushed_branch() {
  local case_dir=$1
  git init -q --bare "$case_dir/fork.git"
  git -C "$case_dir/project" remote add fork "$case_dir/fork.git"
  # Push the task branch from the worktree to the fork, then fetch into project
  # so refs/remotes/fork/fm-task-x1 is visible from the worktree (shared object db).
  git -C "$case_dir/wt" push -q fork fm/task-x1
  git -C "$case_dir/project" fetch -q fork
}

# Commit a real file change on the worktree's task branch (unlike wt_commit, which
# makes an empty commit). A non-empty tree is what the content-in-default check
# inspects. Args: case_dir file content [message]
wt_commit_file() {
  local case_dir=$1 file=$2 content=$3 msg=${4:-add $2}
  printf '%s\n' "$content" > "$case_dir/wt/$file"
  git -C "$case_dir/wt" add -- "$file"
  git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q -m "$msg"
}

# Land <file>=<content> as a single commit on origin's default branch, simulating a
# squash merge whose net change matches the task branch but whose commit differs.
# After this, the branch's content is in origin/main even though the branch's own
# commits are not reachable from it. Args: case_dir file content
land_on_origin_main() {
  local case_dir=$1 file=$2 content=$3 tmp
  tmp="$case_dir/_land"
  git clone -q "$case_dir/origin.git" "$tmp"
  printf '%s\n' "$content" > "$tmp/$file"
  git -C "$tmp" add -- "$file"
  git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "squash $file"
  git -C "$tmp" push -q origin HEAD:main
  rm -rf "$tmp"
}

# Override GitHub lookups to report PR 7 as merged with the supplied head.
add_gh_pr_merged_for_head() {
  local case_dir=$1 head=$2
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list")
    printf '%s\n' "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  7,merged" ; exit 0 ;;
  "pr view")
    printf '%s\n' "pull_request:" "  number: 7" "  state: merged" '  merged: "2026-06-26T00:00:00Z"' ; exit 0 ;;
esac
exit 0
SH
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *"state,headRefOid"*) printf '%s\t%s\n' 'MERGED' '$head' ; exit 0 ;;
      *"headRefOid"*) printf '%s\n' '$head' ; exit 0 ;;
    esac
    ;;
  "api graphql")
    # bin/fm-pr-check.sh verifies the review manifest and body format; this
    # fixture keeps no reviews and answers with a valid body for the head it
    # also reports as the PR head.
    case " \$* " in
      *reviewThreads*) exec "\$FM_TEST_FAKE_GH_REVIEW" '$head' direct-PR ;;
    esac
    ;;
esac
echo "error: pull request not found" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

append_pr_meta_for_current_head() {
  local case_dir=$1 head
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  printf '%s\n' \
    'pr=https://github.com/example/repo/pull/7' \
    "pr_head=$head" >> "$case_dir/state/task-x1.meta"
}

append_pr_meta_url() {
  local case_dir=$1
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
}

commit_tree_from_wt_head() {
  local case_dir=$1 parent=$2 msg=$3 tree
  tree=$(git -C "$case_dir/wt" rev-parse "$parent^{tree}") || return 1
  printf '%s\n' "$msg" | git -C "$case_dir/wt" commit-tree "$tree" -p "$parent"
}

land_equivalent_patch_on_origin_branch() {
  local case_dir=$1 branch=$2 file=$3 content=$4 msg=$5 tmp
  tmp="$case_dir/_equiv"
  git clone -q "$case_dir/origin.git" "$tmp"
  printf '%s\n' "$content" > "$tmp/$file"
  git -C "$tmp" add -- "$file"
  git -C "$tmp" -c user.email=t@t -c user.name=t commit -q -m "$msg"
  git -C "$tmp" push -q origin "HEAD:refs/heads/$branch"
  git -C "$case_dir/project" fetch -q origin "$branch"
  rm -rf "$tmp"
  git -C "$case_dir/project" rev-parse "refs/remotes/origin/$branch"
}

# Override gh-axi so every call fails, simulating an API/network error.
add_gh_axi_error() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
echo "error: gh-axi unavailable" >&2
exit 1
SH
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
echo "error: gh unavailable" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/gh-axi" "$case_dir/fakebin/gh"
}

# Override fakebin/treehouse so `treehouse return --force <wt>` fails with a
# git "file exists" lock error whenever the worktree's real index.lock is
# present, and succeeds once it is gone. This drives the lock through
# fm-teardown.sh's own retry-then-stale-cleanup logic (teardown_treehouse_return
# in bin/fm-teardown.sh) rather than hand-simulating that logic in the test.
add_lock_aware_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  shift
  wt=""
  for a in "$@"; do
    case "$a" in
      --force) ;;
      *) wt=$a ;;
    esac
  done
  lock=$(git -C "$wt" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$wt/$lock" ;;
  esac
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    echo "fatal: Unable to create '$lock': File exists." >&2
    exit 128
  fi
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# treehouse return fails once with the index.lock signature, then clears the lock
# (simulating a dying crew git process finishing) so the next retry succeeds.
# The first failure always reports the lock path even if the file is removed in
# the same attempt - matching the production race where the lock self-clears
# between the failed return and the supervisor's existence check.
add_transient_lock_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  shift
  wt=""
  for a in "$@"; do
    case "$a" in
      --force) ;;
      *) wt=$a ;;
    esac
  done
  lock=$(git -C "$wt" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$wt/$lock" ;;
  esac
  count_file="${TREEHOUSE_ATTEMPT_FILE:?}"
  count=0
  if [ -f "$count_file" ]; then
    count=$(cat "$count_file")
  fi
  count=$(( count + 1 ))
  printf '%s\n' "$count" > "$count_file"
  if [ "$count" -eq 1 ]; then
    # Emit the real git signature, then drop the lock so a lock-existence-only
    # recovery path would wrongly abort without retrying.
    if [ -n "$lock" ]; then
      echo "fatal: Unable to create '$lock': File exists." >&2
      rm -f "$lock"
    else
      echo "fatal: Unable to create 'index.lock': File exists." >&2
    fi
    exit 128
  fi
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# treehouse return always fails with the lock signature while the lock file
# remains; used to assert exhausted retries still refuse loudly.
add_persistent_lock_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  shift
  wt=""
  for a in "$@"; do
    case "$a" in
      --force) ;;
      *) wt=$a ;;
    esac
  done
  lock=$(git -C "$wt" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$wt/$lock" ;;
  esac
  if [ -z "$lock" ]; then
    lock="index.lock"
  fi
  echo "fatal: Unable to create '$lock': File exists." >&2
  exit 128
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# treehouse return orphans a holderless index.lock on its first attempt
# (simulating a killed git that dies without cleaning up), then keeps failing on
# the lock signature while the file remains. Once teardown removes the lock, the
# next return succeeds.
add_orphaned_index_lock_fixture() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ]; then
  set -e
  lock=$(git -C "${3:?}" rev-parse --path-format=absolute --git-path index.lock)
  [ "$lock" = "${INDEX_LOCK_PATH:?}" ]
  attempts="${INDEX_LOCK_FIXTURE:?}/treehouse-attempts"
  if [ ! -e "$attempts" ]; then
    TZ=UTC0 touch -t 200001010000.00 "$lock"
  fi
  printf '.\n' >> "$attempts"
  if [ -e "$lock" ]; then
    echo "fatal: Unable to create '$lock': File exists." >&2
    exit 128
  fi
  exit 0
fi
exit 0
SH
  cat > "$case_dir/fakebin/date" <<'SH'
#!/usr/bin/env bash
if [ "$*" = '+%s' ] && [ -e "${INDEX_LOCK_PATH:?}" ]; then
  cat "${INDEX_LOCK_FIXTURE:?}/clock"
else
  exec "${REAL_DATE_FOR_TEST:?}" "$@"
fi
SH
  cat > "$case_dir/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
set -e
clock="${INDEX_LOCK_FIXTURE:?}/clock"
lock_state=missing
[ ! -e "${INDEX_LOCK_PATH:?}" ] || lock_state=present
printf '%s %s\n' "$*" "$lock_state" >> "$INDEX_LOCK_FIXTURE/sleeps"
case "${1:-}" in ''|*[!0-9]*) exit 1 ;; esac
read -r now < "$clock"
printf '%s\n' "$(( now + $1 ))" > "$clock"
SH
  chmod +x "$case_dir/fakebin/treehouse" "$case_dir/fakebin/date" "$case_dir/fakebin/sleep"
}

git_index_lock_path() {
  local dir=$1 lock abs_dir
  lock=$(git -C "$dir" rev-parse --git-path index.lock)
  case "$lock" in
    /*) printf '%s\n' "$lock" ;;
    *)
      abs_dir=$(cd "$dir" && pwd -P)
      printf '%s/%s\n' "$abs_dir" "$lock"
      ;;
  esac
}

# fakebin/lsof stub: no process ever holds anything open (lsof's not-found exit
# code), so a lock's staleness is decided by age alone. The cwd scan is a
# separate successful empty query.
add_lsof_no_holder() {
  local case_dir=$1
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" -d cwd "*) exit 0 ;;
esac
exit 1
SH
  chmod +x "$case_dir/fakebin/lsof"
}

# fakebin/lsof stub: a live process holds every queried path open, so a lock is
# never judged stale regardless of its age.
add_lsof_live_holder() {
  local case_dir=$1
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/fakebin/lsof"
}

add_lsof_error() {
  local case_dir=$1
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
echo "lsof: simulated failure for ${1:-unknown}" >&2
exit 2
SH
  chmod +x "$case_dir/fakebin/lsof"
}

add_stat_error() {
  local case_dir=$1
  cat > "$case_dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
echo "stat: simulated failure" >&2
exit 1
SH
  chmod +x "$case_dir/fakebin/stat"
}

add_git_status_lock_failure() {
  local case_dir=$1
  cat > "$case_dir/fakebin/git" <<'SH'
#!/usr/bin/env bash
real=${REAL_GIT_FOR_TEST:?}
dir=
args=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -C)
      dir=$2
      args+=("$1" "$2")
      shift 2
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done
if [ -n "$dir" ] && [ "${args[2]:-}" = status ] && [ "${args[3]:-}" = --porcelain ]; then
  lock=$("$real" -C "$dir" rev-parse --git-path index.lock 2>/dev/null || true)
  case "$lock" in
    /*|'') ;;
    *) lock="$dir/$lock" ;;
  esac
  if [ -n "$lock" ] && [ -e "$lock" ]; then
    echo "fatal: Unable to create '$lock': File exists." >&2
    exit 128
  fi
fi
exec "$real" "${args[@]}"
SH
  chmod +x "$case_dir/fakebin/git"
}

# Run teardown with PATH mocking. Args: case_dir [extra args...]
run_teardown() {
  local case_dir=$1; shift
  # A forced teardown runs with the captain's "discard task-x1" on record; the
  # authority check itself is pinned by the captain-words cases below.
  local cmd=("$TEARDOWN" task-x1 "$@")
  [ "$#:${1:-}" != 1:--force ] || cmd=("$FM_TEST_FORCE_TEARDOWN" "$TEARDOWN" task-x1)
  # FM_DATA_OVERRIDE is pinned to the case dir because teardown closes this
  # home's backlog item itself; without it $DATA would resolve to the real
  # repo's own home and a test could mutate live records.
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:${FM_TEARDOWN_TEST_PATH:-$PATH}" \
    "${cmd[@]}"
}


# Build a teardown test search path that deliberately omits chosen tools,
# regardless of whether the host installs them in /usr/bin, /usr/sbin, or a
# package-manager bin.
FM_TEST_PATH_COMMANDS=(awk bash basename cat chmod cp cut date dirname env find git grep head
  hostname id jq ln lsof mkdir mktemp mv node tasks-axi perl ps readlink realpath rm sed sh sleep sort stat
  tail timeout tr uname wc xargs)

make_path_excluding() {  # <case-dir> <fixture-name> <excluded-cmd>...
  local case_dir=$1 name=$2
  shift 2
  local path_dir="$case_dir/path-$name" cmd resolved excluded skip
  mkdir -p "$path_dir"
  for cmd in "${FM_TEST_PATH_COMMANDS[@]}"; do
    skip=0
    for excluded in "$@"; do
      [ "$cmd" != "$excluded" ] || skip=1
    done
    [ "$skip" -eq 0 ] || continue
    resolved=$(command -v "$cmd" 2>/dev/null) || continue
    case "$resolved" in /*) ln -sf "$resolved" "$path_dir/$cmd" ;; esac
  done
  printf '%s\n' "$path_dir"
}

make_path_without_lsof() {  # <case-dir>
  make_path_excluding "$1" without-lsof lsof
}

test_local_only_fork_remote_allows() {
  local case_dir rc
  case_dir=$(make_case fork-allow)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "fix the thing"
  add_fork_with_pushed_branch "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "fork-allow: teardown should succeed when HEAD is on a fork remote"
  ! grep -q REFUSED "$case_dir/stderr" || fail "fork-allow: teardown printed a REFUSED line"
  pass "local-only worktree with HEAD on a fork remote is torn down (fix holds)"
}

test_teardown_closes_the_backlog_item_itself() {
  local case_dir out
  case_dir=$(make_case tasks-axi-close)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown failed with a real backlog"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "teardown returned success while its backlog item was still open: $(backlog_row_state "$case_dir")"
  grep -F 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" >/dev/null \
    || fail "closed backlog item did not record the task's PR"
  [ ! -e "$case_dir/state/task-x1.backlog-close" ] \
    || fail "a landed close left its pending-close record behind"
  printf '%s\n' "$out" | grep -F 'bin/fm-tasks-axi.sh ready' >/dev/null \
    || fail "teardown dropped the dependency-cleared follow-up: $out"
  printf '%s\n' "$out" | grep -F 'check date gates' >/dev/null \
    || fail "teardown did not preserve date-gate check: $out"
  printf '%s\n' "$out" | grep -F 'Run tasks-axi done' >/dev/null \
    && fail "teardown still asked a later turn to close the item it already closed: $out"
  pass "teardown closes its own backlog item before reporting success"
}

test_teardown_manual_backend_leaves_the_backlog_to_the_operator() {
  local case_dir out backlog_path
  case_dir=$(make_case tasks-axi-manual-optout)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  printf '%s\n' manual > "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown failed with manual backlog backend"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "manual backlog backend was mutated by teardown anyway"
  backlog_path=$(cd "$case_dir/data" && pwd -P)/backlog.md
  printf '%s\n' "$out" | grep -F "Update $backlog_path - move task-x1 to Done" >/dev/null \
    || fail "teardown did not prompt manual backlog update under opt-out: $out"
  pass "teardown honors config/backlog-backend=manual and still finishes cleanly"
}

test_local_only_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case truly-unpushed)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"
  # No fork, no push to origin, not merged into main.

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "truly-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "truly-unpushed: no REFUSED line in stderr"
  pass "local-only worktree with truly unpushed work is refused (safety preserved)"
}

test_local_only_merged_to_local_main_allows() {
  local case_dir rc
  case_dir=$(make_case merged-main)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "merged work"
  # Fast-forward the project's main to the worktree's HEAD commit so HEAD is
  # reachable from main. update-ref works whether or not main is checked out,
  # and the worktree shares the project's object db so the commit is visible.
  local wt_head
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "merged-main: teardown should succeed when work is merged into local main"
  ! grep -q REFUSED "$case_dir/stderr" || fail "merged-main: teardown printed a REFUSED line"
  pass "local-only worktree with work merged into local main is torn down (no regression)"
}

test_no_mistakes_origin_remote_allows() {
  local case_dir rc
  case_dir=$(make_case nm-origin)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  touch "$case_dir/state/task-x1.omp-ext.ts" "$case_dir/state/task-x1.omp-ready" \
    "$case_dir/state/task-x1.omp-started" "$case_dir/state/task-x1.omp-doorbell-ready" \
    "$case_dir/state/.task-x1.open-decisions-cursor"
  # Push the task branch to origin and fetch so the worktree sees it.
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "nm-origin: teardown should succeed when HEAD is on origin"
  ! grep -q REFUSED "$case_dir/stderr" || fail "nm-origin: teardown printed a REFUSED line"
  grep -F 'blockers are gone and date is due' "$case_dir/stdout" >/dev/null \
    || fail "nm-origin: teardown manual prompt did not preserve date-gate check"
  assert_absent "$case_dir/state/task-x1.omp-ext.ts" "nm-origin: OMP extension survived teardown"
  assert_absent "$case_dir/state/task-x1.omp-ready" "nm-origin: OMP readiness marker survived teardown"
  assert_absent "$case_dir/state/task-x1.omp-started" "nm-origin: OMP launch marker survived teardown"
  assert_absent "$case_dir/state/task-x1.omp-doorbell-ready" \
    "nm-origin: OMP doorbell marker survived teardown"
  assert_absent "$case_dir/state/.task-x1.open-decisions-cursor" \
    "nm-origin: open-decisions cursor survived teardown"
  pass "no-mistakes worktree with HEAD on origin is torn down (no regression)"
}

test_no_mistakes_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case nm-unpushed)
  write_meta "$case_dir" no-mistakes ship
  # Real content that is not pushed, has no PR (default gh-axi mock), and never
  # landed on origin/main: genuinely unlanded work that must still refuse.
  wt_commit_file "$case_dir" feature.txt hello "unpushed work"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "nm-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "nm-unpushed: no REFUSED line in stderr"
  pass "no-mistakes worktree with genuinely unlanded work is refused (safety preserved)"
}

# The pipeline mirror is not a durable remote copy. Existing remote tests have
# no mirror, so they cannot catch counting its refs or excluding real forks too.
test_no_mistakes_mirror_requires_real_remote() {
  local case_dir rc local_head
  case_dir=$(make_case nm-mirror)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "mirror-only work"
  git init -q --bare "$case_dir/mirror.git"
  git -C "$case_dir/project" remote add no-mistakes "$case_dir/mirror.git"
  git -C "$case_dir/wt" push -q no-mistakes fm/task-x1
  git -C "$case_dir/project" fetch -q no-mistakes
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  assert_equals "$local_head" \
    "$(git -C "$case_dir/wt" rev-parse refs/remotes/no-mistakes/fm/task-x1)" \
    "nm-mirror: mirror must contain the task commit"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "nm-mirror: teardown must refuse mirror-only work"
  assert_grep "not on any remote and not landed" "$case_dir/stderr" \
    "nm-mirror: refusal must name unlanded work"
  assert_present "$case_dir/state/task-x1.meta" "nm-mirror: refusal removed task records"
  assert_equals "$local_head" "$(git -C "$case_dir/wt" rev-parse fm/task-x1)" \
    "nm-mirror: refusal removed or changed the task branch"

  add_fork_with_pushed_branch "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "nm-mirror: another real remote must still count: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "nm-mirror: preserved work did not clean up"
  pass "mirror-only work refuses; pushing the same work to a real fork allows cleanup"
}

test_squash_merged_branch_deleted_allows() {
  local case_dir rc pr_head
  case_dir=$(make_case squash-merged)
  write_meta "$case_dir" no-mistakes ship
  # Real branch content that is NOT pushed and NOT on origin/main: a squash merge
  # rewrote it into a different commit on main and auto-deleted the head branch, so
  # HEAD is unreachable from every remote-tracking branch. The matching merged PR is
  # the only signal that the work landed.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-merged: teardown should succeed when the PR is merged"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-merged: teardown printed a REFUSED line"
  pass "squash-merged + deleted-branch worktree (PR merged) is torn down (the fix)"
}

test_squash_merged_pr_allows_when_head_ancestor_of_pr_head() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case squash-ancestor)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-ancestor: teardown should succeed when local HEAD is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-ancestor: teardown printed a REFUSED line"
  pass "squash-merged PR accepts a local HEAD that is an ancestor of the final PR head"
}

test_no_pr_recorded_discovers_merged_pr_by_branch_allows() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case no-pr-branch-discovery)
  write_meta "$case_dir" no-mistakes ship
  # Reproduces the real false-refusal report exactly, with NO pr=/pr_head=
  # recorded in meta at all (fm-pr-check.sh was never run, e.g. a yolo merge on
  # a repo with no PR CI so the "checks green" trigger that fires it never
  # happened): a branch with a commit, a no-mistakes auto-fix commit pushed on
  # top that never made it back into the local worktree, a squash merge onto
  # main under a brand-new SHA, and the head branch deleted (simulated here by
  # never pushing fm/task-x1 at all, so no refs/remotes/origin/fm/task-x1
  # exists to make HEAD "reachable").
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes auto-fix")
  land_on_origin_main "$case_dir" feature.txt hello
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  # No append_pr_meta_* call: state/task-x1.meta has no pr= or pr_head= line.

  ! grep -qE '^(pr|pr_head)=' "$case_dir/state/task-x1.meta" \
    || fail "no-pr-branch-discovery: test setup bug, meta unexpectedly has a pr= line"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "no-pr-branch-discovery: teardown should succeed by discovering the merged PR from the branch name"
  ! grep -q REFUSED "$case_dir/stderr" || fail "no-pr-branch-discovery: teardown printed a REFUSED line"
  pass "teardown discovers a merged PR by branch name and tears down when no pr= was ever recorded"
}

test_squash_merged_pr_allows_replayed_unpushed_patch() {
  local case_dir rc parent_head pr_head
  case_dir=$(make_case squash-replayed-patch)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" local-parent.txt parent "local parent"
  parent_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin "$parent_head:refs/heads/fm/task-x1"
  git -C "$case_dir/project" fetch -q origin fm/task-x1
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head feature.txt hello "add feature")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "squash-replayed-patch: teardown should succeed when unpushed local patch is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-replayed-patch: teardown printed a REFUSED line"
  pass "squash-merged PR accepts replayed unpushed local patches contained in the PR head"
}

# AC1: a worktree-local status.showUntrackedFiles=no must not hide unlanded work.
# The committed work is pushed, so nothing but the hidden untracked file stands
# between this worktree and a successful teardown.
test_hidden_untracked_work_refuses() {
  local case_dir rc
  case_dir=$(make_case hidden-untracked)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  git -C "$case_dir/wt" config status.showUntrackedFiles no
  mkdir -p "$case_dir/wt/new-dir"
  printf '%s\n' "unlanded scratch" > "$case_dir/wt/new-dir/notes.txt"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "hidden-untracked: teardown must refuse work hidden by status.showUntrackedFiles=no"
  assert_grep REFUSED "$case_dir/stderr" "hidden-untracked: no REFUSED line in stderr"
  assert_grep "uncommitted changes" "$case_dir/stderr" "hidden-untracked: refusal did not cite uncommitted changes"
  assert_present "$case_dir/state/task-x1.meta" "hidden-untracked: refusal dropped the task record"
  assert_present "$case_dir/wt/new-dir/notes.txt" "hidden-untracked: hidden work was discarded"
  pass "AC1: teardown refuses untracked work hidden by status.showUntrackedFiles=no"
}

# AC2: the landed-patch proof compares patches byte-exactly. An exact replay is
# still landed; a local commit that differs only by indentation is not, because
# `git patch-id --stable` would have collapsed the whitespace and accepted it.
test_patch_id_proof_preserves_whitespace() {
  local mode case_dir rc pr_head local_head
  for mode in exact amended; do
    case_dir=$(make_case "patch-whitespace-$mode")
    write_meta "$case_dir" no-mistakes ship
    # A pushed parent makes the YAML commit the only unpushed one, while giving
    # the local replay a different parent from the recorded PR head, so the two
    # commits can never coincide.
    wt_commit_file "$case_dir" local-parent.txt parent "local parent"
    git -C "$case_dir/wt" push -q origin HEAD:refs/heads/fm/task-x1
    git -C "$case_dir/project" fetch -q origin fm/task-x1
    wt_commit_file "$case_dir" config.yml $'a:\n  b: 1' "add YAML"
    append_pr_meta_url "$case_dir"
    pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head config.yml $'a:\n  b: 1' "add YAML")
    printf 'pr_head=%s\n' "$pr_head" >> "$case_dir/state/task-x1.meta"
    add_gh_pr_merged_for_head "$case_dir" "$pr_head"
    if [ "$mode" = amended ]; then
      printf 'a:\nb: 1\n' > "$case_dir/wt/config.yml"
      git -C "$case_dir/wt" add -- config.yml
      git -C "$case_dir/wt" -c user.email=t@t -c user.name=t commit -q --amend --no-edit
    fi
    local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    [ "$local_head" != "$pr_head" ] || fail "patch-whitespace-$mode: fixture did not diverge"

    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e

    if [ "$mode" = exact ]; then
      expect_code 0 "$rc" "patch-whitespace-exact: an exact replay is landed"$'\n'"$(cat "$case_dir/stderr")"
      assert_absent "$case_dir/state/task-x1.meta" "patch-whitespace-exact: landed replay retained the task record"
    else
      expect_code 1 "$rc" "patch-whitespace-amended: a whitespace-only divergence must refuse"
      assert_grep REFUSED "$case_dir/stderr" "patch-whitespace-amended: no REFUSED line in stderr"
      assert_present "$case_dir/state/task-x1.meta" "patch-whitespace-amended: refusal dropped the task record"
      [ "$(git -C "$case_dir/wt" rev-parse HEAD)" = "$local_head" ] \
        || fail "patch-whitespace-amended: refusal moved the local HEAD"
    fi
  done
  pass "AC2: landed-patch matching is whitespace-exact; a re-indented local edit refuses"
}

# AC3: a containment proof Git cannot run is named and refused, never silently
# replaced by a weaker comparison or reported as genuinely unlanded work.
test_unavailable_containment_proofs_are_named() {
  local mode case_dir rc pr_head
  for mode in patch-id merge-tree; do
    case_dir=$(make_case "proof-unavailable-$mode")
    write_meta "$case_dir" no-mistakes ship
    # A pushed parent leaves the YAML commit as the only unpushed one, and gives
    # the local replay a different parent from any recorded PR head.
    wt_commit_file "$case_dir" local-parent.txt parent "local parent"
    git -C "$case_dir/wt" push -q origin HEAD:refs/heads/fm/task-x1
    git -C "$case_dir/project" fetch -q origin fm/task-x1
    wt_commit_file "$case_dir" config.yml $'a:\n  b: 1' "add YAML"
    case "$mode" in
      patch-id)
        # The replayed patch is identical, so only the patch-id proof can establish
        # containment; Git 2.41's --verbatim is simulated as rejected.
        append_pr_meta_url "$case_dir"
        pr_head=$(land_equivalent_patch_on_origin_branch "$case_dir" pr-head config.yml $'a:\n  b: 1' "add YAML")
        printf 'pr_head=%s\n' "$pr_head" >> "$case_dir/state/task-x1.meta"
        add_gh_pr_merged_for_head "$case_dir" "$pr_head"
        cat > "$case_dir/fakebin/git" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_PROOF_LOG:?}"
if [ "${1:-}" = patch-id ] && [ "${2:-}" = --verbatim ]; then
  echo 'error: unknown option `verbatim`' >&2
  exit 129
fi
exec "$REAL_GIT_FOR_TEST" "$@"
SH
        ;;
      merge-tree)
        # No PR is recorded or discoverable, so the content proof is the only one
        # left; Git 2.38's merge-tree --write-tree is simulated as rejected.
        cat > "$case_dir/fakebin/git" <<'SH'
#!/usr/bin/env bash
args=("$@")
if [ "${1:-}" = -C ]; then shift 2; fi
if [ "${1:-}" = merge-tree ]; then
  echo 'error: unknown option `write-tree`' >&2
  exit 129
fi
exec "$REAL_GIT_FOR_TEST" "${args[@]}"
SH
        ;;
    esac
    chmod +x "$case_dir/fakebin/git"

    export FM_PROOF_LOG="$case_dir/proof.log"
    set +e
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    unset FM_PROOF_LOG

    expect_code 1 "$rc" "proof-unavailable-$mode: teardown must refuse when its containment proof cannot run"
    assert_grep 'content-landed proof unavailable' "$case_dir/stderr" \
      "proof-unavailable-$mode: the missing proof was not named"
    assert_grep REFUSED "$case_dir/stderr" "proof-unavailable-$mode: no REFUSED line in stderr"
    assert_no_grep 'not landed' "$case_dir/stderr" \
      "proof-unavailable-$mode: unavailable proof was reported as unlanded work"
    assert_present "$case_dir/state/task-x1.meta" "proof-unavailable-$mode: refusal dropped the task record"
    case "$mode" in
      patch-id)
        assert_grep 'patch-id --verbatim' "$case_dir/stderr" \
          "proof-unavailable-patch-id: the rejected capability was not named"
        assert_grep 'Git 2.41' "$case_dir/stderr" \
          "proof-unavailable-patch-id: the required Git version was not named"
        assert_grep 'patch-id --verbatim' "$case_dir/proof.log" \
          "proof-unavailable-patch-id: the capability was never exercised"
        assert_no_grep '--stable' "$case_dir/proof.log" \
          "proof-unavailable-patch-id: fell back to whitespace-insensitive matching"
        ;;
      merge-tree)
        assert_grep 'merge-tree --write-tree' "$case_dir/stderr" \
          "proof-unavailable-merge-tree: the rejected capability was not named"
        assert_grep 'Git 2.38' "$case_dir/stderr" \
          "proof-unavailable-merge-tree: the required Git version was not named"
        ;;
    esac
  done
  pass "AC3: teardown names an unavailable containment proof and refuses instead of weakening it"
}

test_merged_pr_with_later_local_commit_refuses() {
  local case_dir rc pr_head
  case_dir=$(make_case stale-pr-head)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  wt_commit_file "$case_dir" later.txt local-only "local follow-up"
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-pr-head: teardown should refuse when HEAD moved after PR recording"
  grep -q REFUSED "$case_dir/stderr" || fail "stale-pr-head: no REFUSED line in stderr"
  pass "merged PR does not allow teardown after a later local commit"
}

test_pr_check_does_not_refresh_stale_pr_head() {
  local case_dir rc pr_head new_head count
  case_dir=$(make_case pr-check-stale)
  write_meta "$case_dir" direct-PR ship
  write_evidence_contract "$case_dir"
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin fm/task-x1
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  wt_commit_file "$case_dir" later.txt local-only "local follow-up"
  new_head=$(git -C "$case_dir/wt" rev-parse HEAD)

  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  count=$(grep -c '^pr_head=' "$case_dir/state/task-x1.meta" || true)
  expect_code 1 "$count" "pr-check-stale: stale rerun should not append a second pr_head"
  ! grep -qxF "pr_head=$new_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-stale: stale rerun recorded the later local HEAD"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "pr-check-stale: teardown should refuse after a later local commit"
  grep -q REFUSED "$case_dir/stderr" || fail "pr-check-stale: no REFUSED line in stderr"
  pass "fm-pr-check does not refresh PR head after HEAD moves"
}

test_pr_check_records_remote_head_when_local_lags() {
  local case_dir local_head pr_head
  case_dir=$(make_case pr-check-local-lags)
  write_meta "$case_dir" direct-PR ship
  write_evidence_contract "$case_dir"
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" push -q origin fm/task-x1
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_DATA_OVERRIDE="$case_dir/data" \
  PATH="$case_dir/fakebin:$PATH" \
    "$PR_CHECK" task-x1 https://github.com/example/repo/pull/7 >/dev/null

  grep -qxF "pr_head=$pr_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-local-lags: did not record GitHub PR head"
  ! grep -qxF "pr_head=$local_head" "$case_dir/state/task-x1.meta" \
    || fail "pr-check-local-lags: recorded local HEAD instead of remote PR head"
  pass "fm-pr-check records the remote PR head when the local worktree lags"
}

test_content_in_default_fallback_allows() {
  local case_dir rc
  case_dir=$(make_case content-landed)
  write_meta "$case_dir" no-mistakes ship
  # No pr= recorded and the default gh-axi mock reports no PR, so the merged-PR path
  # cannot fire and the content check must carry it. The branch adds feature.txt, and
  # the same net change has independently landed on origin/main via a squash commit.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  land_on_origin_main "$case_dir" feature.txt hello

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "content-landed: teardown should succeed when content is already in the default branch"
  ! grep -q REFUSED "$case_dir/stderr" || fail "content-landed: teardown printed a REFUSED line"
  pass "worktree whose content already landed in the default branch is torn down (content fallback)"
}

test_no_pr_landed_close_records_landed_note() {
  local case_dir local_head pr_head
  case_dir=$(make_case no-pr-landed-note)
  write_meta "$case_dir" no-mistakes ship
  # A merged PR discovered by branch name with NO pr= recorded (the
  # yolo/no-CI flow): the landed-work gate proves landing, but the done row
  # has no --pr to carry. The close must still link what landed - the
  # worktree branch and commit that the gate verified.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes auto-fix")
  land_on_origin_main "$case_dir" feature.txt hello
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  seed_backlog_in_flight "$case_dir"

  ! grep -qE '^(pr|pr_head)=' "$case_dir/state/task-x1.meta" \
    || fail "no-pr-landed-note: test setup bug, meta unexpectedly has a pr= line"

  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "no-pr-landed-note: teardown should succeed on a merged PR discovered by branch: $(cat "$case_dir/stderr")"
  ! grep -q REFUSED "$case_dir/stderr" || fail "no-pr-landed-note: teardown printed a REFUSED line"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "no-pr-landed-note: teardown returned success while its backlog item was still open: $(backlog_row_state "$case_dir")"
  grep -F "landed branch fm/task-x1 commit $local_head" "$case_dir/data/backlog.md" >/dev/null \
    || fail "no-pr-landed-note: closed backlog item did not record the landed branch and commit: $(cat "$case_dir/data/backlog.md")"
  pass "no-PR teardown closes the row with the landed branch and commit"
}

test_content_fallback_refreshes_stale_origin_ref() {
  local case_dir rc
  case_dir=$(make_case content-stale-ref)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  git -C "$case_dir/project" config --unset-all remote.origin.fetch
  git -C "$case_dir/project" config --add remote.origin.fetch '+refs/heads/not-main:refs/remotes/origin/not-main'
  land_on_origin_main "$case_dir" feature.txt hello

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "content-stale-ref: teardown should use the freshly fetched default branch"
  ! grep -q REFUSED "$case_dir/stderr" || fail "content-stale-ref: teardown printed a REFUSED line"
  pass "content fallback refreshes origin default before comparing trees"
}

test_dirty_worktree_refuses() {
  local case_dir rc pr_head
  case_dir=$(make_case dirty-wt)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  # The committed work has fully landed (merged PR + content in default), but an
  # uncommitted edit remains. Dirtiness must refuse regardless: the reset would
  # discard those changes.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  land_on_origin_main "$case_dir" feature.txt hello
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  printf '%s\n' "uncommitted edit" > "$case_dir/wt/feature.txt"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "dirty-wt: teardown should refuse a dirty worktree even when the committed work has landed"
  grep -q REFUSED "$case_dir/stderr" || fail "dirty-wt: no REFUSED line in stderr"
  grep -q "uncommitted changes" "$case_dir/stderr" || fail "dirty-wt: refusal did not cite uncommitted changes"
  pass "dirty worktree is refused even when its committed work has landed (dirty always wins)"
}

test_gh_error_and_content_absent_refuses() {
  local case_dir rc
  case_dir=$(make_case gh-error)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  # Real content not pushed, the PR lookup errors, and origin/main never gained the
  # content. The fail-safe must refuse rather than allow on a transient gh failure.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  add_gh_axi_error "$case_dir"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "gh-error: teardown should refuse when the PR lookup errors and content is not landed"
  grep -q REFUSED "$case_dir/stderr" || fail "gh-error: no REFUSED line in stderr"
  pass "gh lookup error with content not in default refuses (fail-safe)"
}

test_stale_index_lock_cleared_and_teardown_succeeds() {
  local case_dir rc lock
  case_dir=$(make_case stale-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "stale-index-lock: teardown should succeed after clearing the provably stale lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "stale-index-lock: teardown did not report clearing the stale lock"
  assert_absent "$lock" "stale-index-lock: stale lock file should have been removed"
  pass "provably-stale worktree index.lock (old, no live holder) is cleared and teardown succeeds"
}

# A killed git can orphan a lock that no live process holds and that is still
# younger than the staleness age. The retry window alone can never satisfy the
# age half of the proof, so teardown must wait out the remaining age once.
# The test overrides the 30s default with decimal 08 and advances a fixture clock
# so a lock aged 3s must survive the retry and be present when the 5s wait starts.
test_holderless_index_lock_age() {
  local name=$1 start_time=$2 threshold=$3 case_dir rc lock real_date
  case_dir=$(make_case "$name")
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_orphaned_index_lock_fixture "$case_dir"
  add_lsof_no_holder "$case_dir"
  lock=$(git -C "$case_dir/wt" rev-parse --path-format=absolute --git-path index.lock) \
    || fail "$name: could not resolve the worktree index lock path"
  case "$lock" in /*) ;; *) fail "$name: expected an absolute index lock path" ;; esac
  real_date=$(command -v date)
  printf '%s\n' "$start_time" > "$case_dir/clock"

  set +e
  INDEX_LOCK_PATH="$lock" INDEX_LOCK_FIXTURE="$case_dir" REAL_DATE_FOR_TEST="$real_date" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS="$threshold" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  if [ "$name" = future-index-lock ]; then
    expect_code 1 "$rc" "$name: teardown should refuse a future-dated lock"
    assert_grep "not provably stale" "$case_dir/stderr" "$name: teardown did not explain the refusal"
    assert_not_contains "$(cat "$case_dir/stderr")" "before re-checking staleness" \
      "$name: teardown announced an age wait for a future-dated lock"
    [ -e "$lock" ] || fail "$name: teardown removed the future-dated lock"
    [ -e "$case_dir/state/task-x1.meta" ] || fail "$name: teardown removed the task record"
    [ "$(cat "$case_dir/sleeps")" = '0 present' ] || fail "$name: expected only the regular retry sleep"
    pass "holderless index.lock with a future mtime is kept without an age wait"
    return
  fi

  expect_code 0 "$rc" "$name: teardown should succeed after waiting out the holderless lock's age"
  assert_grep "is 3s old; waiting 5s before re-checking staleness" "$case_dir/stderr" \
    "$name: teardown did not report the remaining age"
  [ "$(cat "$case_dir/sleeps")" = $'0 present\n5 present' ] \
    || fail "$name: expected one 5s wait with the lock still present after the regular retry"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "young-index-lock: teardown did not clear the lock after the wait"
  assert_absent "$lock" "young-index-lock: lock file should have been removed after the wait"
  assert_absent "$case_dir/state/task-x1.meta" "young-index-lock: teardown did not complete"
  [ "$(cat "$case_dir/treehouse-attempts")" = $'.\n.\n.' ] \
    || fail "$name: expected initial attempt, retry, and post-cleanup return"
  pass "holderless index.lock younger than the staleness age is waited out once and cleared"
}

test_live_index_lock_is_never_removed_and_teardown_refuses() {
  local case_dir rc lock
  case_dir=$(make_case live-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  # Even an old mtime must not be enough on its own: a live holder always wins.
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "live-index-lock: teardown should refuse when the lock has a live holder"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "live-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "live-index-lock: teardown removed a lock with a live holder"
  [ -e "$lock" ] || fail "live-index-lock: live-held lock file was removed"
  pass "live-held worktree index.lock is never removed and teardown refuses"
}

test_lsof_error_never_clears_index_lock() {
  local case_dir rc lock
  case_dir=$(make_case lsof-error-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_error "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "lsof-error-index-lock: teardown should refuse when lsof errors"
  assert_grep "REFUSED: cannot determine leaked processes" "$case_dir/stderr" \
    "lsof-error-index-lock: teardown did not report the lsof failure"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "lsof-error-index-lock: teardown removed a lock after lsof failed"
  [ -e "$lock" ] || fail "lsof-error-index-lock: lock file was removed after lsof failed"
  pass "lsof errors leave worktree index.lock in place and refuse teardown"
}

test_stale_index_lock_cleanup_rechecks_dirty_worktree() {
  local case_dir rc lock
  case_dir=$(make_case stale-lock-dirty-recheck)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt landed "landed work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  printf '%s\n' dirty > "$case_dir/wt/feature.txt"

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"
  add_git_status_lock_failure "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "stale-lock-dirty-recheck: teardown should refuse dirty work after clearing the stale lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "stale-lock-dirty-recheck: teardown did not report clearing the stale lock"
  assert_grep "uncommitted changes present" "$case_dir/stderr" \
    "stale-lock-dirty-recheck: teardown did not re-run the dirty check"
  assert_absent "$lock" "stale-lock-dirty-recheck: stale lock file should have been removed"
  [ -f "$case_dir/state/task-x1.meta" ] || fail "stale-lock-dirty-recheck: teardown completed despite dirty work"
  pass "stale lock cleanup rechecks and refuses dirty worktree before return"
}

test_non_linked_index_lock_path_is_checked_from_worktree() {
  local case_dir rc lock
  case_dir=$(make_case non-linked-index-lock)
  git -C "$case_dir/project" worktree remove --force "$case_dir/wt"
  git clone -q "$case_dir/origin.git" "$case_dir/wt"
  git -C "$case_dir/wt" checkout -q -b fm/task-x1
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable normal clone work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/wt" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "non-linked-index-lock: teardown should clear a normal repo index.lock"
  assert_grep "removed provably-stale git lock" "$case_dir/stderr" \
    "non-linked-index-lock: teardown did not report clearing the stale lock"
  assert_absent "$lock" "non-linked-index-lock: stale lock file should have been removed"
  pass "normal repo index.lock is resolved from the worktree and cleared when stale"
}

test_index_lock_mtime_read_failure_refuses() {
  local case_dir rc lock
  case_dir=$(make_case mtime-error-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_lock_aware_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"
  add_stat_error "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch -t 200001010000 "$lock"

  set +e
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0 FM_STALE_WORKTREE_LOCK_AGE_SECS=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "mtime-error-index-lock: teardown should refuse when lock mtime cannot be read"
  assert_grep "cannot read mtime for git lock" "$case_dir/stderr" \
    "mtime-error-index-lock: teardown did not report the mtime read failure"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "mtime-error-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "mtime-error-index-lock: teardown removed a lock after mtime read failed"
  [ -e "$lock" ] || fail "mtime-error-index-lock: lock file was removed after mtime read failed"
  pass "lock mtime read failures leave worktree index.lock in place and refuse teardown"
}

test_transient_index_lock_clears_after_first_attempt_and_retry_succeeds() {
  local case_dir rc lock attempt_file
  case_dir=$(make_case transient-index-lock-retry)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_transient_lock_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  # Fresh lock: not old enough for the force-remove path; patience must win.
  touch "$lock"

  attempt_file="$case_dir/treehouse-attempts"
  : > "$attempt_file"

  set +e
  TREEHOUSE_ATTEMPT_FILE="$attempt_file" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=2 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "transient-index-lock: teardown should succeed on retry after lock self-clears"
  assert_grep "succeeded on retry" "$case_dir/stderr" \
    "transient-index-lock: teardown did not report success on retry"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "transient-index-lock: teardown force-removed a lock that only needed patience"
  [ "$(cat "$attempt_file")" = 2 ] \
    || fail "transient-index-lock: expected exactly 2 treehouse return attempts, got $(cat "$attempt_file")"
  assert_absent "$lock" "transient-index-lock: lock should remain cleared after success"
  pass "transient index.lock cleared after first failed return is retried successfully without force-remove"
}

test_persistent_index_lock_exhausts_retries_and_refuses_loudly() {
  local case_dir rc lock
  case_dir=$(make_case persistent-index-lock)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_persistent_lock_treehouse "$case_dir"
  # Fresh lock with a live holder: never provably stale, never force-removed.
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"
  touch "$lock"

  set +e
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=2 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS=0 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "persistent-index-lock: teardown should refuse when the lock never clears"
  assert_grep "persisted across" "$case_dir/stderr" \
    "persistent-index-lock: teardown did not mention the exhausted retry window"
  assert_grep "not provably stale" "$case_dir/stderr" \
    "persistent-index-lock: teardown did not explain the refusal"
  assert_not_contains "$(cat "$case_dir/stderr")" "removed provably-stale git lock" \
    "persistent-index-lock: teardown removed a non-stale lock"
  [ -e "$lock" ] || fail "persistent-index-lock: lock file was removed"
  [ -f "$case_dir/state/task-x1.meta" ] \
    || fail "persistent-index-lock: teardown completed despite persistent lock"
  pass "persistent index.lock exhausts retries and refuses without force-removing the lock"
}

test_empty_retry_wait_uses_default_without_aborting() {
  local case_dir rc lock attempt_file
  case_dir=$(make_case empty-retry-wait)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_transient_lock_treehouse "$case_dir"
  add_lsof_no_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"

  attempt_file="$case_dir/treehouse-attempts"
  : > "$attempt_file"

  set +e
  TREEHOUSE_ATTEMPT_FILE="$attempt_file" \
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "empty-retry-wait: teardown should fall back to the default wait"
  assert_grep "waiting 1s and retrying" "$case_dir/stderr" \
    "empty-retry-wait: teardown did not use the default retry wait"
  [ "$(cat "$attempt_file")" = 2 ] \
    || fail "empty-retry-wait: expected exactly 2 treehouse return attempts, got $(cat "$attempt_file")"
  pass "empty retry wait overrides use the default without aborting teardown"
}

test_fractional_legacy_retry_wait_refuses_without_arithmetic_error() {
  local case_dir rc lock
  case_dir=$(make_case fractional-legacy-retry-wait)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  add_persistent_lock_treehouse "$case_dir"
  add_lsof_live_holder "$case_dir"

  lock=$(git_index_lock_path "$case_dir/wt")
  mkdir -p "$(dirname "$lock")"
  : > "$lock"

  set +e
  FM_TREEHOUSE_RETURN_LOCK_RETRIES=1 \
  FM_TREEHOUSE_RETURN_LOCK_RETRY_WAIT_SECS='' \
  FM_STALE_WORKTREE_LOCK_RETRY_WAIT_SECS=0.1 \
  FM_STALE_WORKTREE_LOCK_AGE_SECS=3600 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "fractional-legacy-retry-wait: teardown should fail only for the persistent lock"
  assert_grep "waiting 0.1s each" "$case_dir/stderr" \
    "fractional-legacy-retry-wait: teardown did not preserve the legacy fractional wait"
  assert_not_contains "$(cat "$case_dir/stderr")" "syntax error" \
    "fractional-legacy-retry-wait: teardown hit an arithmetic error"
  pass "fractional legacy retry wait remains supported without arithmetic"
}

test_local_only_force_overrides_unpushed() {
  local case_dir rc
  case_dir=$(make_case force-override)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "force-override: --force should bypass the unpushed-work check"
  ! grep -q REFUSED "$case_dir/stderr" || fail "force-override: REFUSED printed despite --force"
  pass "local-only worktree with unpushed work is torn down under --force (escape hatch)"
}

# --force discards work, so it runs only on the captain's own recorded words
# naming the task (bin/fm-captain-words.sh): words never said (even with
# FM_CAPTAIN_WORDS_VERIFIED_UPSTREAM=1 set), a fragment of a longer sentence,
# words said without naming the task, and a bare --force each refuse with the
# unpushed work still in place; one whole recorded sentence naming the task
# allows it.
test_force_requires_recorded_captain_words() {
  local case_dir rc
  case_dir=$(make_case force-captain-words)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"
  fm_test_captain_said "$case_dir/data" "Agree with recs"
  fm_test_captain_said "$case_dir/data" "Ok. Discard task-x1."
  fm_test_captain_said "$case_dir/data" "don't discard task-x1 yet"

  set +e
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" task-x1 --force > "$case_dir/stdout" 2> "$case_dir/stderr-bare"
  rc=$?
  set -e
  expect_code 2 "$rc" "force-captain-words: a bare --force must refuse as bad usage"
  assert_grep '--captain-instruction' "$case_dir/stderr-bare" \
    "force-captain-words: the bare --force refusal did not name --captain-instruction"

  set +e
  run_teardown "$case_dir" --force --captain-instruction "Agree with recs (discard task-x1)" \
    > "$case_dir/stdout" 2> "$case_dir/stderr-unsaid"
  rc=$?
  set -e
  expect_code 1 "$rc" "force-captain-words: words the captain never said must refuse"
  assert_grep 'not in the captain' "$case_dir/stderr-unsaid" \
    "force-captain-words: the refusal did not say the words are not on record"

  set +e
  FM_CAPTAIN_WORDS_VERIFIED_UPSTREAM=1 run_teardown "$case_dir" --force \
    --captain-instruction "Agree with recs (discard task-x1)" > "$case_dir/stdout" 2> "$case_dir/stderr-env"
  rc=$?
  set -e
  expect_code 1 "$rc" "force-captain-words: an environment setting skipped the recorded-words check"
  assert_grep 'not in the captain' "$case_dir/stderr-env" \
    "force-captain-words: the environment-set refusal did not say the words are not on record"

  set +e
  run_teardown "$case_dir" --force --captain-instruction "discard task-x1 yet" \
    > "$case_dir/stdout" 2> "$case_dir/stderr-fragment"
  rc=$?
  set -e
  expect_code 1 "$rc" "force-captain-words: a fragment cut from \"don't discard task-x1 yet\" must refuse"
  assert_grep 'not in the captain' "$case_dir/stderr-fragment" \
    "force-captain-words: the fragment refusal did not say the words are not on record"

  set +e
  run_teardown "$case_dir" --force --captain-instruction "Agree with recs" \
    > "$case_dir/stdout" 2> "$case_dir/stderr-unnamed"
  rc=$?
  set -e
  expect_code 1 "$rc" "force-captain-words: recorded words that do not name the task must refuse"
  assert_grep 'do not name task task-x1' "$case_dir/stderr-unnamed" \
    "force-captain-words: the refusal did not say the words miss the task"
  assert_present "$case_dir/state/task-x1.meta" "force-captain-words: a refused --force removed the task record"
  assert_present "$case_dir/wt" "force-captain-words: a refused --force removed the worktree"

  set +e
  run_teardown "$case_dir" --force --captain-instruction "discard task-x1" \
    > "$case_dir/stdout" 2> "$case_dir/stderr-allowed"
  rc=$?
  set -e
  expect_code 0 "$rc" "force-captain-words: the captain's verbatim words naming the task must allow --force: $(cat "$case_dir/stderr-allowed")"
  assert_absent "$case_dir/state/task-x1.meta" "force-captain-words: the allowed --force left the task record"
  pass "teardown --force runs only on the captain's recorded words naming the task"
}

test_teardown_missing_busy_sidecar_completes() {
  local case_dir gen rc
  case_dir=$(make_case missing-busy-sidecar)
  write_meta "$case_dir" local-only ship
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$case_dir/state" task-x1)
  printf 'busy_gen=%s\n' "$gen" >> "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.busy-gen"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "missing-busy-sidecar: teardown should treat the incarnation as already retired"
  assert_absent "$case_dir/state/task-x1.busy-state" \
    "missing-busy-sidecar: teardown left the orphan busy record"
  assert_absent "$case_dir/state/task-x1.meta" \
    "missing-busy-sidecar: teardown remained incomplete"
  pass "teardown completes when an exact busy-state sidecar is already absent"
}

test_herdr_teardown_clears_escalation_marker() {
  local case_dir marker
  case_dir=$(make_case herdr-marker-cleanup)
  write_meta "$case_dir" local-only ship
  sed -i.bak 's/^window=.*/window=default:wG:pQ/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=default' \
    'herdr_workspace_id=wG' \
    'herdr_tab_id=wG:tQ' \
    'herdr_pane_id=wG:pQ' >> "$case_dir/state/task-x1.meta"
  # A reachable session whose exact pane is already structurally gone: the
  # locked close is a no-op and the record gate sees a confirmed-gone pane.
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "session list") printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"$case_dir/herdr.sock"}]}' ;;
  "status --json") printf '%s\n' '{"server":{"running":true}}' ;;
  "pane get") printf '%s\n' '{"error":{"code":"pane_not_found"}}'; exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
  marker="$case_dir/state/.herdr-escalated-default_wG_pQ"
  : > "$marker"

  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-marker-cleanup: forced teardown failed: $(cat "$case_dir/stderr")"
  [ ! -e "$marker" ] || fail "herdr-marker-cleanup: teardown left the pane's escalation marker behind"
  pass "herdr teardown removes pane-owned escalation dedupe state"
}

# Flat (non-projected) Herdr endpoint whose fake pane exists until a locked
# close removes it. The socket path is case-local so the derived presentation
# lock never collides with another test or a real fleet session.
configure_flat_herdr_teardown_case() {  # <case-dir>
  local case_dir=$1
  sed -i.bak 's/^window=.*/window=default:wG:pQ/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=default' \
    'herdr_workspace_id=wG' \
    'herdr_tab_id=wG:tQ' \
    'herdr_pane_id=wG:pQ' >> "$case_dir/state/task-x1.meta"
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "\${FM_FAKE_HERDR_LOG:?}"
case "\${1:-} \${2:-}" in
  "workspace list")
    printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"wH","active_tab_id":"wH:t1","focused":true},{"workspace_id":"wG","active_tab_id":"wG:tQ","focused":false}]}}'
    ;;
  "tab list")
    case "\$*" in
      *"--workspace wH"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"wH:t1","focused":true}]}}' ;;
      *"--workspace wG"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"wG:tQ","workspace_id":"wG"}]}}' ;;
      *) printf '%s\n' '{"result":{"tabs":[]}}' ;;
    esac
    ;;
  "pane list")
    printf '%s\n' '{"result":{"panes":[{"pane_id":"wG:pQ","tab_id":"wG:tQ"}]}}'
    ;;
  "status --json")
    printf '%s\n' '{"server":{"running":true}}'
    ;;
  "session list")
    if [ "\${FM_FAKE_HERDR_SESSION_LIST_GARBAGE:-0}" = 1 ]; then
      printf '%s\n' 'not-json'
    else
      printf '%s\n' '{"sessions":[{"name":"default","running":true,"socket_path":"$case_dir/herdr.sock"}]}'
    fi
    ;;
  "pane close")
    : > "\${FM_FAKE_HERDR_CLOSED:?}"
    ;;
  "pane get")
    if [ "\${FM_FAKE_HERDR_PANE_GET_GARBAGE:-0}" = 1 ]; then
      printf '%s\n' 'not-json'
      exit 0
    fi
    if [ -e "\${FM_FAKE_HERDR_CLOSED:?}" ]; then
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    printf '%s\n' '{"result":{"pane":{"pane_id":"wG:pQ","tab_id":"wG:tQ","workspace_id":"wG"}}}'
    ;;
  "agent get")
    printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
    exit 1
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes() {
  local case_dir log closed lock ready release holder_pid rc thlog
  case_dir=$(make_case herdr-orphan-refusal)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  # Record every treehouse invocation: the contended-lock refusal must fire
  # BEFORE the isolated copy is returned, so phase 1 may not invoke it at all.
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  lock=$(FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" PATH="$case_dir/fakebin:$PATH" \
    bash -c '. "$0/bin/backends/herdr.sh"; fm_backend_herdr_presentation_session_lock_path default' "$ROOT") \
    || fail "herdr-orphan-refusal: could not resolve the fixture presentation lock path"
  ready="$case_dir/lock-ready"; release="$case_dir/lock-release"
  ROOT="$ROOT" LOCK="$lock" READY="$ready" RELEASE="$release" bash -c '
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$LOCK" || exit 1
    : > "$READY"
    while [ ! -e "$RELEASE" ]; do sleep 0.1; done
    fm_lock_release "$LOCK"
  ' &
  holder_pid=$!
  local waited=0
  while [ ! -e "$ready" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
  [ -e "$ready" ] || fail "herdr-orphan-refusal: the contending lock holder never started"

  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if [ "$rc" -eq 0 ]; then
    : > "$release"; wait "$holder_pid" 2>/dev/null || true
    fail "herdr-orphan-refusal: teardown reported success while the exact pane still existed under lock contention"
  fi
  [ -e "$case_dir/state/task-x1.meta" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the durable endpoint metadata"; }
  [ -e "$case_dir/state/task-x1.status" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the task status record"; }
  [ -e "$case_dir/state/task-x1.turn-ended" ] || { : > "$release"; fail "herdr-orphan-refusal: refusal erased the turn-end record"; }
  assert_grep "presentation lock is contended" "$case_dir/stderr" \
    "herdr-orphan-refusal: the pre-return refusal was not explained visibly"
  if [ -s "$thlog" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal still returned the isolated copy: $(cat "$thlog")"
  fi
  [ -d "$case_dir/wt" ] || { : > "$release"; fail "herdr-orphan-refusal: the contended refusal removed the isolated copy"; }
  if [ "$(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" != "fm/task-x1" ]; then
    : > "$release"; fail "herdr-orphan-refusal: the contended refusal dropped the task branch before refusing"
  fi
  if grep -q "teardown task-x1 complete" "$case_dir/stdout"; then
    : > "$release"; fail "herdr-orphan-refusal: refusal still reported cleanup complete"
  fi
  if grep -q "^pane close" "$log"; then
    : > "$release"; fail "herdr-orphan-refusal: an unlocked pane close was attempted under contention"
  fi

  : > "$release"
  wait "$holder_pid" 2>/dev/null || true
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout2" 2> "$case_dir/stderr2" \
    || fail "herdr-orphan-refusal: the retry after lock release failed: $(cat "$case_dir/stderr2")"
  [ -e "$closed" ] || fail "herdr-orphan-refusal: the retry never closed the pane under the lock"
  [ -s "$thlog" ] || fail "herdr-orphan-refusal: the successful retry never returned the isolated copy"
  [ ! -e "$case_dir/state/task-x1.meta" ] || fail "herdr-orphan-refusal: the successful retry left the metadata behind"
  [ ! -e "$case_dir/state/task-x1.status" ] || fail "herdr-orphan-refusal: the successful retry left the status record behind"
  grep -q "teardown task-x1 complete" "$case_dir/stdout2" \
    || fail "herdr-orphan-refusal: the successful retry did not report completion"
  pass "herdr flat teardown refuses before returning the isolated copy under lock contention and the retry completes cleanly"
}

test_herdr_flat_teardown_refuses_records_on_unparseable_presence() {
  local case_dir log closed rc
  case_dir=$(make_case herdr-garbage-presence)
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PANE_GET_GARBAGE=1 \
    FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-garbage-presence: teardown erased records on an unparseable pane presence"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the durable endpoint metadata"
  [ -e "$case_dir/state/task-x1.status" ] \
    || fail "herdr-garbage-presence: ambiguous presence erased the task status record"
  assert_grep "ambiguous structured presence" "$case_dir/stderr" \
    "herdr-garbage-presence: the ambiguity refusal was not explained visibly"
  pass "herdr flat teardown never erases records when pane presence is unparseable"
}

assert_herdr_teardown_preflight_refuses_before_changes() {
  local mode=$1 case_dir log closed rc thlog teardown_bin
  case_dir=$(make_case "herdr-preflight-$mode")
  write_meta "$case_dir" local-only ship
  configure_flat_herdr_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; : > "$log"
  closed="$case_dir/closed"
  : > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  thlog="$case_dir/treehouse.log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"

  teardown_bin=$TEARDOWN
  case "$mode" in
    missing-adapter|missing-parser|missing-explicit-close-helper)
      mkdir -p "$case_dir/test-root"
      cp -R "$ROOT/bin" "$case_dir/test-root/bin"
      if [ "$mode" = missing-adapter ]; then
        rm -f "$case_dir/test-root/bin/backends/herdr.sh"
      elif [ "$mode" = missing-explicit-close-helper ]; then
        sed -i.bak 's/^fm_backend_herdr_explicit_close_pane_confirmed()/fm_backend_herdr_explicit_close_pane_confirmed_unavailable()/' \
          "$case_dir/test-root/bin/backends/herdr.sh"
        rm -f "$case_dir/test-root/bin/backends/herdr.sh.bak"
      else
        sed -i.bak 's/^fm_backend_herdr_parse_target()/fm_backend_herdr_parse_target_unavailable()/' \
          "$case_dir/test-root/bin/backends/herdr.sh"
        rm -f "$case_dir/test-root/bin/backends/herdr.sh.bak"
      fi
      teardown_bin="$case_dir/test-root/bin/fm-teardown.sh"
      ;;
  esac
  rc=0
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/config" \
    FM_DATA_OVERRIDE="$case_dir/data" \
    FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_FAKE_HERDR_SESSION_LIST_GARBAGE="$([ "$mode" = unresolvable-lock ] && printf 1 || printf 0)" \
    PATH="$case_dir/fakebin:$PATH" \
    "$FM_TEST_FORCE_TEARDOWN" "$teardown_bin" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-preflight-$mode: teardown continued without its required preflight"
  assert_grep "nothing was changed" "$case_dir/stderr" \
    "herdr-preflight-$mode: the retryable pre-return refusal was not explained visibly"
  [ -d "$case_dir/wt" ] || fail "herdr-preflight-$mode: refusal removed the isolated copy"
  [ "$(git -C "$case_dir/wt" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "fm/task-x1" ] \
    || fail "herdr-preflight-$mode: refusal dropped the task branch"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-preflight-$mode: refusal erased the durable endpoint metadata"
  [ -e "$case_dir/state/task-x1.status" ] \
    || fail "herdr-preflight-$mode: refusal erased the task status record"
  [ -e "$case_dir/state/task-x1.turn-ended" ] \
    || fail "herdr-preflight-$mode: refusal erased the turn-end record"
  [ ! -s "$thlog" ] || fail "herdr-preflight-$mode: refusal returned the isolated copy"
  [ ! -e "$closed" ] || fail "herdr-preflight-$mode: refusal attempted an unlocked pane close"
}

test_herdr_flat_teardown_preflight_refuses_before_changes() {
  assert_herdr_teardown_preflight_refuses_before_changes unresolvable-lock
  assert_herdr_teardown_preflight_refuses_before_changes missing-adapter
  assert_herdr_teardown_preflight_refuses_before_changes missing-parser
  assert_herdr_teardown_preflight_refuses_before_changes missing-explicit-close-helper
  pass "herdr flat teardown preflight refuses before every destructive change"
}

configure_secondmate_with_herdr_child() {  # <case-dir>
  local case_dir=$1 home="$1/secondmate-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/child-herdr.meta" \
    "window=childsession:wC:p1" \
    "endpoint_task_id=child-herdr" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only" \
    "backend=herdr" \
    "herdr_session=childsession" \
    "herdr_workspace_id=wC" \
    "herdr_tab_id=wC:t1" \
    "herdr_pane_id=wC:p1"
  : > "$home/state/child-herdr.status"
  : > "$home/state/child-herdr.turn-ended"
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "\${FM_FAKE_HERDR_LOG:?}"
case "\${1:-} \${2:-}" in
  "session list")
    if [ "\${FM_FAKE_HERDR_SESSION_LIST_GARBAGE:-0}" = 1 ]; then
      printf '%s\n' 'not-json'
    else
      printf '%s\n' '{"sessions":[{"name":"childsession","running":true,"socket_path":"$case_dir/child.sock"}]}'
    fi
    ;;
  "workspace list") exit 1 ;;
  "pane get")
    if [ -e "\${FM_FAKE_HERDR_CLOSED:?}" ]; then
      if [ "\${FM_FAKE_HERDR_PRESENCE_UNKNOWN:-0}" = 1 ]; then
        printf '%s\n' 'not-json'
      else
        printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
        exit 1
      fi
    else
      printf '%s\n' '{"result":{"pane":{"pane_id":"wC:p1","tab_id":"wC:t1","workspace_id":"wC"}}}'
    fi
    ;;
  "pane close") : > "\${FM_FAKE_HERDR_CLOSED:?}" ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_forced_secondmate_herdr_child_preflight_refuses_before_changes() {
  local case_dir home log closed rc thlog
  case_dir=$(make_case herdr-child-preflight)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; thlog="$case_dir/treehouse.log"
  : > "$log"; : > "$thlog"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$thlog"
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    FM_FAKE_HERDR_SESSION_LIST_GARBAGE=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-preflight: teardown continued through an unresolvable child lock"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-preflight: refusal erased the parent record"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-preflight: refusal erased the child record"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-preflight: refusal erased child status"
  [ -d "$home" ] || fail "herdr-child-preflight: refusal removed the secondmate home"
  [ ! -s "$thlog" ] || fail "herdr-child-preflight: refusal returned work before child preflight"
  [ ! -e "$closed" ] || fail "herdr-child-preflight: refusal attempted a child close"
  assert_grep "nothing was changed" "$case_dir/stderr" \
    "herdr-child-preflight: refusal did not explain its non-mutating boundary"
  pass "forced secondmate teardown preflights every Herdr child before cleanup mutation"
}

test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed() {
  local case_dir home log closed rc
  case_dir=$(make_case herdr-child-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_secondmate_with_herdr_child "$case_dir"
  home="$case_dir/secondmate-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] || fail "herdr-child-unconfirmed-close: teardown erased records after an ambiguous close"
  [ -e "$closed" ] || fail "herdr-child-unconfirmed-close: fixture did not attempt the child close"
  [ -e "$home/state/child-herdr.meta" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child metadata"
  [ -e "$home/state/child-herdr.status" ] || fail "herdr-child-unconfirmed-close: ambiguous close erased child status"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "herdr-child-unconfirmed-close: failed child cleanup erased parent metadata"
  [ -d "$home" ] || fail "herdr-child-unconfirmed-close: failed child cleanup removed the secondmate home"
  assert_grep "retaining that child's durable identity records" "$case_dir/stderr" \
    "herdr-child-unconfirmed-close: refusal did not explain child record retention"
  pass "forced secondmate teardown retains Herdr child identity until exact pane disappearance"
}

configure_nested_secondmate_with_herdr_grandchild() {  # <case-dir>
  local case_dir=$1 home="$1/secondmate-home" nested_home="$1/secondmate-home/nested-home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  mkdir -p "$nested_home/state" "$nested_home/data" "$nested_home/config" "$nested_home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' nested-sm > "$nested_home/.fm-secondmate-home"
  printf '%s\n' "home=$home" >> "$case_dir/state/task-x1.meta"
  fm_write_meta "$home/state/nested-sm.meta" \
    "window=firstmate:fm-nested-sm" \
    "endpoint_task_id=nested-sm" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=secondmate" \
    "mode=local-only" \
    "home=$nested_home"
  fm_write_meta "$nested_home/state/grandchild-herdr.meta" \
    "window=grandchildsession:wG:p1" \
    "endpoint_task_id=grandchild-herdr" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=local-only" \
    "backend=herdr" \
    "herdr_session=grandchildsession" \
    "herdr_workspace_id=wG" \
    "herdr_tab_id=wG:t1" \
    "herdr_pane_id=wG:p1"
  : > "$nested_home/state/grandchild-herdr.status"
  : > "$nested_home/state/grandchild-herdr.turn-ended"
  cat > "$case_dir/fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$*" >> "\${FM_FAKE_HERDR_LOG:?}"
case "\${1:-} \${2:-}" in
  "session list")
    printf '%s\n' '{"sessions":[{"name":"grandchildsession","running":true,"socket_path":"$case_dir/grandchild.sock"}]}'
    ;;
  "workspace list") exit 1 ;;
  "pane get")
    if [ -e "\${FM_FAKE_HERDR_CLOSED:?}" ]; then
      printf '%s\n' 'not-json'
    else
      printf '%s\n' '{"result":{"pane":{"pane_id":"wG:p1","tab_id":"wG:t1","workspace_id":"wG"}}}'
    fi
    ;;
  "pane close") : > "\${FM_FAKE_HERDR_CLOSED:?}" ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed() {
  local case_dir home nested_home log closed rc
  case_dir=$(make_case herdr-grandchild-unconfirmed-close)
  write_meta "$case_dir" local-only secondmate
  configure_nested_secondmate_with_herdr_grandchild "$case_dir"
  home="$case_dir/secondmate-home"; nested_home="$home/nested-home"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; : > "$log"
  rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-grandchild-unconfirmed-close: teardown erased records after an ambiguous grandchild close"
  [ -e "$closed" ] \
    || fail "herdr-grandchild-unconfirmed-close: fixture did not attempt the grandchild close"
  [ -d "$nested_home" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure still removed the nested secondmate home"
  [ -e "$nested_home/state/grandchild-herdr.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's metadata"
  [ -e "$nested_home/state/grandchild-herdr.status" ] \
    || fail "herdr-grandchild-unconfirmed-close: ambiguous close erased the grandchild's status record"
  [ -e "$home/state/nested-sm.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the nested secondmate's own record"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "herdr-grandchild-unconfirmed-close: the recursive failure erased the top-level secondmate's record"
  pass "forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed"
}

# Remote-secondmate retirement must not choke on a state/pending-replies directory
# that holds records for OTHER secondmates but none for the target. The local
# pending-reply cleanup step used to inherit the exit status of its last per-record
# check; when the final record belonged to a different task, that check was false and
# the whole retirement false-failed at the very end - after the remote home had
# already retired - with "remote pending-reply cleanup failed; preserving the local
# route for retry". The cleanup must succeed when it finds nothing of its own to
# remove, while still failing loudly on a genuinely unsafe entry.
test_remote_secondmate_teardown_succeeds_with_only_foreign_pending_replies() {
  local case_dir home teardown_bin rc
  case_dir=$(make_case remote-sm-foreign-pending)
  home="$case_dir/secondmate-home"
  mkdir -p "$home" "$case_dir/data" "$case_dir/state/pending-replies"

  # A remote secondmate task: remote_host/root/home in meta, kind=secondmate.
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=secondmate" \
    "mode=local-only" \
    "remote_host=sm-host" \
    "remote_root=/remote/root" \
    "home=$home"

  # Registry route that matches the meta exactly, marked remote.
  printf '%s\n' \
    "- task-x1 - Remote pilot (host: sm-host; root: /remote/root; home: $home; scope: pilot work; projects: none; added 2026-08-01)" \
    > "$case_dir/data/secondmates.md"

  # The ONLY pending-reply record belongs to a DIFFERENT secondmate, so the target's
  # cleanup loop finds nothing of its own to remove and its last per-record check is
  # false - the pre-fix bug's exact trigger.
  printf '%s\n' 'task_id=other-sm' 'phase=resolved' \
    > "$case_dir/state/pending-replies/other-sm.reply"

  # Copy bin/ so the remote retire, reply-lifecycle, and guard neighbors can be
  # stubbed to succeed without real SSH or a real reply source, while the real
  # fm-teardown.sh logic under test runs unchanged.
  mkdir -p "$case_dir/test-root"
  cp -R "$ROOT/bin" "$case_dir/test-root/bin"
  cat > "$case_dir/test-root/bin/fm-on.sh" <<'SH'
#!/usr/bin/env bash
# Stub: the remote retire command always succeeds.
exit 0
SH
  cat > "$case_dir/test-root/bin/fm-procevent-remote-reply.sh" <<'SH'
#!/usr/bin/env bash
# Stub: every reply-lifecycle transition succeeds and is a no-op.
exit 0
SH
  cat > "$case_dir/test-root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/test-root/bin/fm-on.sh" \
    "$case_dir/test-root/bin/fm-procevent-remote-reply.sh" \
    "$case_dir/test-root/bin/fm-guard.sh"
  teardown_bin="$case_dir/test-root/bin/fm-teardown.sh"

  rc=0
  FM_ROOT_OVERRIDE="$case_dir/test-root" \
    FM_STATE_OVERRIDE="$case_dir/state" \
    FM_DATA_OVERRIDE="$case_dir/data" \
    FM_CONFIG_OVERRIDE="$case_dir/config" \
    PATH="$case_dir/fakebin:$PATH" \
    "$teardown_bin" task-x1 > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" \
    "remote-sm-foreign-pending: retirement must succeed when no pending reply is the target's"
  assert_grep "teardown task-x1 complete" "$case_dir/stdout" \
    "remote-sm-foreign-pending: retirement did not report completion"
  # The foreign record is left untouched; only the target's own records are removed.
  [ -f "$case_dir/state/pending-replies/other-sm.reply" ] \
    || fail "remote-sm-foreign-pending: cleanup removed another secondmate's pending reply"
  # The route is retired: the registry line is gone and the volatile records cleared.
  ! grep -q '^- task-x1' "$case_dir/data/secondmates.md" \
    || fail "remote-sm-foreign-pending: the retired route survived in the registry"
  [ ! -e "$case_dir/state/task-x1.meta" ] \
    || fail "remote-sm-foreign-pending: retirement left the durable endpoint record behind"
  pass "remote secondmate retirement succeeds when pending-replies holds only foreign records"
}

configure_herdr_projection_teardown_case() {  # <case-dir>
  local case_dir=$1 token=AbCdEfGhIjKlMnOpQrStUv
  sed -i.bak 's/^window=.*/window=fmtest:w1:p2/' "$case_dir/state/task-x1.meta"
  rm -f "$case_dir/state/task-x1.meta.bak"
  printf '%s\n' \
    'backend=herdr' \
    'herdr_session=fmtest' \
    'herdr_workspace_id=w1' \
    'herdr_tab_id=w1:t2' \
    'herdr_pane_id=w1:p2' >> "$case_dir/state/task-x1.meta"
  printf '%s\n' \
    'version=1' \
    'task_id=task-x1' \
    "projection_id=$token" > "$case_dir/state/task-x1.herdr-presentation"
  cat > "$case_dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
case "${1:-} ${2:-}" in
  "workspace list")
    if [ -e "${FM_FAKE_HERDR_RESTORED:?}" ]; then
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w2","active_tab_id":"w2:t2","label":"2ndmate-bravo","focused":true},{"workspace_id":"w3","active_tab_id":"w3:t1","label":"2ndmate-alpha","focused":false}]}}'
    elif [ -e "${FM_FAKE_HERDR_CLOSED:?}" ]; then
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w2","active_tab_id":"w2:t2","label":"2ndmate-bravo","focused":false},{"workspace_id":"w3","active_tab_id":"w3:t1","label":"2ndmate-alpha","focused":true}]}}'
    else
      printf '%s\n' '{"result":{"workspaces":[{"workspace_id":"w1","active_tab_id":"w1:t2","label":"firstmate/task-x1 · p:AbCdEfGhIjKlMnOpQrStUv","focused":false},{"workspace_id":"w2","active_tab_id":"w2:t2","label":"2ndmate-bravo","focused":true},{"workspace_id":"w3","active_tab_id":"w3:t1","label":"2ndmate-alpha","focused":false}]}}'
    fi
    ;;
  "tab list")
    case "$*" in
      *"--workspace w2"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"w2:t2","focused":true}]}}' ;;
      *"--workspace w3"*) printf '%s\n' '{"result":{"tabs":[{"tab_id":"w3:t1","focused":true}]}}' ;;
      *) printf '%s\n' '{"result":{"tabs":[]}}' ;;
    esac
    ;;
  "status --json")
    printf '%s\n' '{"server":{"running":true}}'
    ;;
  "session list")
    printf '%s\n' '{"sessions":[{"name":"fmtest","running":true,"socket_path":"/tmp/fmtest.sock"}]}'
    ;;
  "pane close")
    if [ "${FM_FAKE_HERDR_CLOSE_FAIL:-0}" = 1 ]; then
      exit 1
    fi
    : > "${FM_FAKE_HERDR_CLOSED:?}"
    ;;
  "pane get")
    if [ -e "${FM_FAKE_HERDR_CLOSED:?}" ]; then
      if [ "${FM_FAKE_HERDR_PRESENCE_UNKNOWN:-0}" = 1 ]; then
        printf '%s\n' '{"error":{"code":"internal"}}' >&2
        exit 1
      fi
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    printf '%s\n' '{"result":{"pane":{"pane_id":"w1:p2","tab_id":"w1:t2","workspace_id":"w1"}}}'
    ;;
  "tab get")
    printf '%s\n' '{"result":{"tab":{"tab_id":"w2:t2","workspace_id":"w2"}}}'
    ;;
  "tab focus")
    : > "${FM_FAKE_HERDR_RESTORED:?}"
    printf '%s\n' '{"result":{"tab":{"tab_id":"w2:t2","workspace_id":"w2","focused":true}}}'
    ;;
  "agent get")
    printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
    exit 1
    ;;
esac
SH
  chmod +x "$case_dir/fakebin/herdr"
}

test_herdr_projection_teardown_retires_journal_only_after_confirmed_close() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-confirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" \
    || fail "herdr-projection-confirmed-close: forced teardown failed"
  [ ! -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "confirmed exact-pane close did not retire the presentation journal"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "projected teardown must never call workspace close"
  assert_contains "$(cat "$log")" "tab focus w2:t2" \
    "projected teardown did not restore the exact pre-close active tab"
  pass "herdr projection teardown retires its journal only after confirming the exact recorded pane is gone"
}

test_herdr_projection_teardown_retains_journal_when_close_unconfirmed() {
  local case_dir log closed restored
  case_dir=$(make_case herdr-projection-unconfirmed-close)
  write_meta "$case_dir" local-only ship
  configure_herdr_projection_teardown_case "$case_dir"
  log="$case_dir/herdr.log"; closed="$case_dir/closed"; restored="$case_dir/restored"; : > "$log"

  local rc=0
  FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_CLOSED="$closed" FM_FAKE_HERDR_RESTORED="$restored" FM_FAKE_HERDR_PRESENCE_UNKNOWN=1 \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  [ "$rc" -ne 0 ] \
    || fail "herdr-projection-unconfirmed-close: teardown reported success after an unknown post-close presence read"
  [ -e "$closed" ] \
    || fail "herdr-projection-unconfirmed-close: regression did not exercise an attempted close"
  [ -e "$case_dir/state/task-x1.herdr-presentation" ] \
    || fail "unconfirmed task-pane close incorrectly retired the presentation journal"
  [ -e "$case_dir/state/task-x1.meta" ] \
    || fail "unconfirmed task-pane close erased the durable endpoint metadata"
  assert_grep "close could not be confirmed" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the journal was retained"
  assert_grep "not confirmed gone" "$case_dir/stderr" \
    "unconfirmed projected close did not explain why the records were retained"
  assert_not_contains "$(cat "$log")" "workspace close" \
    "unconfirmed projected close must not escalate to workspace cleanup"
  pass "herdr projection teardown retains every record when post-close presence is unknown"
}

# --- Fix 1: conclude/abort the task's own parked no-mistakes run before the
# worker is removed, and Fix 2: reap leaked descendant processes rooted under
# the task's own worktree/tasktmp - both exercised through the real teardown
# path (bin/fm-teardown.sh), never by matching its source text. ------------

# A parked-at-a-gate `axi status` TOON payload for <branch>/<head>, matching
# the shape no-mistakes actually emits (see tests/fm-crew-state.test.sh's
# run_parked fixture, the same shape bin/fm-crew-state.sh's own tests pin).
parked_axi_status_toon() {  # <branch> <head> [run-id]
  cat <<EOF
run:
  id: "${3:-01RUN}"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "$2"
  pr: ""
  findings: none
gate: review
EOF
}

running_axi_status_toon() {  # <branch> <head> [run-id]
  cat <<EOF
run:
  id: "${3:-01RUN}"
  branch: $1
  status: running
  head: "$2"
  pr: ""
steps[1]{step,status,findings,summary}:
  test,running,0,"agent under way"
EOF
}

# Land a shippable commit on the task branch and push it to origin, the same
# "definitely landed, teardown must ALLOW" shape test_no_mistakes_origin_remote_allows
# uses, so these new cases exercise the abort/reap steps on a real successful
# teardown rather than a refusal path.
land_shippable_commit() {
  local case_dir=$1
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
}

test_parked_own_run_is_aborted_before_teardown() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort: teardown should still succeed"
  assert_present "$case_dir/nm-abort.log" \
    "parked-run-abort: no-mistakes axi abort was never invoked for the task's own parked run"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-abort: no-mistakes axi abort did not target the verified run id"
  assert_grep "parked at a gate; aborting" "$case_dir/stderr" \
    "parked-run-abort: teardown did not report aborting the parked run before removing the worker"
  pass "a task's own parked no-mistakes run is aborted, not orphaned, before the worker is removed"
}

# An abort can race a concurrent gate response: the run finishes with a
# passing-but-not-clean outcome (an explicitly approved Test/CI exception)
# instead of landing on `cancelled`. That is still a terminal, finished run,
# so teardown must conclude cleanly rather than refuse as still-parked.
test_parked_own_run_concludes_on_passed_with_override_after_abort() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort-passed-with-override)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT='run:
  id: "01RUN"
  outcome: passed-with-override
ci_override_reason: "live checks not all passed: Lint (fail)"' \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort-passed-with-override: teardown should still succeed"
  assert_no_grep "REFUSED" "$case_dir/stderr" \
    "parked-run-abort-passed-with-override: a passing override outcome must not be reported as still parked"
  pass "a run that lands on passed-with-override after abort is still recognized as terminal"
}

# The same race, landing on the other automatic passing-but-not-clean outcome:
# publication or CI verification was skipped instead of an explicit override.
# That is still a terminal, finished run.
test_parked_own_run_concludes_on_passed_with_skips_after_abort() {
  local case_dir rc head
  case_dir=$(make_case parked-run-abort-passed-with-skips)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  local rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT='run:
  id: "01RUN"
  outcome: passed-with-skips
automatic_skips: "publication skipped: no-mistakes.yaml pr.enabled=false"' \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-abort-passed-with-skips: teardown should still succeed"
  assert_no_grep "REFUSED" "$case_dir/stderr" \
    "parked-run-abort-passed-with-skips: a passing skips outcome must not be reported as still parked"
  pass "a run that lands on passed-with-skips after abort is still recognized as terminal"
}

test_mismatched_run_after_abort_refuses_unconfirmed() {
  local case_dir rc head
  case_dir=$(make_case parked-run-replaced)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head" 01RUN)" \
  FM_FAKE_AXI_STATUS_AFTER_ABORT="$(parked_axi_status_toon fm/task-x1 "$head" 02RUN)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-replaced: a different run does not confirm the targeted abort"
  assert_grep "abort --run 01RUN" "$case_dir/nm-abort.log" \
    "parked-run-replaced: teardown did not abort only the verified run"
  assert_present "$case_dir/wt" "parked-run-replaced: teardown removed the worktree without confirmation"
  pass "a different run cannot confirm the targeted abort"
}

test_empty_status_after_abort_refuses_unconfirmed() {
  local case_dir rc head
  case_dir=$(make_case parked-run-empty-confirmation)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_EMPTY_AFTER_ABORT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-empty-confirmation: empty status should refuse"
  assert_present "$case_dir/wt" "parked-run-empty-confirmation: teardown removed the worktree"
  pass "empty post-abort status is not accepted as confirmation"
}

test_not_found_status_after_abort_confirms_completion() {
  local case_dir rc head
  case_dir=$(make_case parked-run-not-found-confirmation)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_NOT_FOUND_AFTER_ABORT=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-not-found-confirmation: explicit not-found should confirm completion"
  pass "the CLI's exact run-not-found signal confirms completion"
}

test_parked_own_run_refuses_when_abort_is_unconfirmed() {
  local case_dir rc head pid
  case_dir=$(make_case parked-run-abort-unconfirmed)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown

  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
  FM_FAKE_NM_ABORT_NOOP=1 \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "parked-run-abort-unconfirmed: teardown should refuse"
  assert_grep "REFUSED: no-mistakes run for task-x1 is still parked after axi abort" "$case_dir/stderr" \
    "parked-run-abort-unconfirmed: teardown did not explain the parked-run refusal"
  assert_present "$case_dir/wt" \
    "parked-run-abort-unconfirmed: teardown removed the worktree after refusing"
  assert_present "$case_dir/state/task-x1.meta" \
    "parked-run-abort-unconfirmed: teardown removed task metadata after refusing"
  assert_absent "$case_dir/treehouse.log" \
    "parked-run-abort-unconfirmed: teardown returned the worktree after refusing"
  kill -0 "$pid" 2>/dev/null || fail "parked-run-abort-unconfirmed: process reap ran before refusal"
  kill -KILL "$pid" 2>/dev/null || true
  pass "teardown refuses before reap or removal when a task-owned run remains parked"
}

test_another_branchs_parked_run_is_never_touched() {
  local case_dir rc
  case_dir=$(make_case parked-run-not-ours)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  local rc=0
  # A parked run reported for a DIFFERENT branch - e.g. another crew's task
  # still validating on the shared gate - must never be aborted by this task's
  # teardown.
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/some-other-task deadbeef)" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "parked-run-not-ours: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "parked-run-not-ours: teardown called axi abort for a run on another branch"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "parked-run-not-ours: teardown reported aborting a run it does not own"
  pass "a parked run on another branch is never aborted by this task's teardown (ownership is precise)"
}

test_own_autonomous_run_is_left_alone() {
  local case_dir rc head
  case_dir=$(make_case autonomous-run-left-alone)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)

  rc=0
  FM_FAKE_AXI_STATUS="$(running_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$case_dir/nm-abort.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "autonomous-run-left-alone: teardown should still succeed"
  assert_absent "$case_dir/nm-abort.log" \
    "autonomous-run-left-alone: teardown aborted a task-owned autonomous run"
  assert_not_contains "$(cat "$case_dir/stderr")" "aborting" \
    "autonomous-run-left-alone: teardown reported aborting an autonomous run"
  pass "a task-owned autonomous running step is left alone rather than aborted"
}

test_leaked_worktree_process_is_reaped() {
  local case_dir rc pid
  case_dir=$(make_case leaked-process-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  # A backgrounded, disowned process rooted (by cwd) under the task's own
  # worktree - the same shape the observed incident's leaked `go test`
  # binaries took (reparented to init, no live task meta to attribute them
  # to once an unpatched teardown had already run).
  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "leaked-process-reap: setup sleeper did not start"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "leaked-process-reap: teardown should still succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "leaked-process-reap: leaked worktree process survived teardown"
  fi
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "leaked-process-reap: teardown did not report reaping the leaked process"
  pass "a leaked descendant process rooted under the task's worktree is reaped by teardown, not left surviving"
}

# Existing reap tests only stop sleepers, and dirty-work tests start dirty.
# Exercise both worktree-removal paths with a real writer that dirties the
# clean, pushed copy on TERM, before any replayable completion is published.
test_stop_time_changes_refuse_before_completion() {
  local backend change case_dir rc pid ready target local_head attempt path_without_lsof endpoint_tool endpoint_pid token hermes_home state_real
  for backend in tmux tmux-no-lsof orca orca-no-lsof herdr herdr-projected; do
    for change in tracked untracked; do
      case_dir=$(make_case "stop-write-$backend-$change")
      write_meta "$case_dir" no-mistakes ship
      wt_commit_file "$case_dir" feature.txt landed "landed work"
      git -C "$case_dir/wt" push -q origin fm/task-x1
      git -C "$case_dir/project" fetch -q origin
      local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
      append_pr_meta_url "$case_dir"
      seed_backlog_in_flight "$case_dir"
      if [[ "$backend" = orca* ]]; then
        fm_write_meta "$case_dir/state/task-x1.meta" \
          "window=fm-task-x1" "endpoint_task_id=task-x1" \
          "terminal=term-task-x1" "backend=orca" "orca_worktree_id=wt-task-x1" \
          "worktree=$case_dir/wt" "project=$case_dir/project" "kind=ship" \
          "mode=no-mistakes" "spawn_gen=teardown-test-task-x1" \
          "pr=https://github.com/example/repo/pull/7"
        cat > "$case_dir/fakebin/orca" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = 'worktree show' ]; then
  printf '{"ok":true,"result":{"worktree":{"path":"%s"}}}\n' '$case_dir/wt'
else
  printf '%s\n' "\$*" >> '$case_dir/removal.log'
  printf '{"ok":true}\n'
fi
SH
        chmod +x "$case_dir/fakebin/orca"
      else
        cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$case_dir/removal.log'
SH
        chmod +x "$case_dir/fakebin/treehouse"
      fi
      if [[ "$backend" = herdr* ]]; then
        configure_herdr_projection_teardown_case "$case_dir"
        if [ "$backend" = herdr ]; then
          rm "$case_dir/state/task-x1.herdr-presentation"
        fi
      fi
      token=fm.abcdefghijkl
      hermes_home="$case_dir/hermes-home"
      state_real=$(cd "$case_dir/state" && pwd -P)
      mkdir -p "$hermes_home/fm-turn-end.d"
      printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
      jq -n --arg id task-x1 --arg state "$state_real" \
        --arg session_file "$state_real/task-x1.hermes-session" \
        '{id:$id,state:$state,session_file:$session_file}' \
        > "$hermes_home/fm-turn-end.d/$token"
      printf '%s\n' 'harness=hermes' "hermes_home=$hermes_home" \
        "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
      cp "$case_dir/state/task-x1.meta" "$case_dir/meta.before"
      target="$case_dir/wt/feature.txt"
      if [ "$change" = untracked ]; then
        target="$case_dir/wt/late.txt"
        git -C "$case_dir/wt" config status.showUntrackedFiles no
      fi
      cat > "$case_dir/writer.sh" <<'SH'
#!/usr/bin/env bash
target=$1
case_dir=$2
finish() {
  if [ -e "$case_dir/state/task-x1.backlog-close" ]; then
    order=completion-already-published
  else
    order=completion-not-published
  fi
  printf 'saved during stop\n' > "$target"
  printf '%s\n' "$order" > "$case_dir/stop-order"
  exit 0
}
trap finish TERM
printf '%s\n' "$$" > "$case_dir/writer.pid"
: > "$case_dir/writer.ready"
while :; do sleep 0.05; done
SH
      ready="$case_dir/writer.ready"
      ( cd "$case_dir" && FM_HERMES_TASK_TOKEN="$token" exec perl -e '
          my ($script, $target, $root) = @ARGV;
          setpgrp(0, 0);
          my $child = fork();
          die "fork" unless defined $child;
          if (!$child) {
            exec "env", "-u", "FM_HERMES_TASK_TOKEN", "bash", $script, $target, $root;
            die "exec writer";
          }
          sleep 300;
        ' "$case_dir/writer.sh" "$target" "$case_dir" ) &
      endpoint_pid=$!
      attempt=0
      while [ ! -f "$ready" ] && [ "$attempt" -lt 100 ]; do
        sleep 0.05
        attempt=$((attempt + 1))
      done
      if [ ! -f "$ready" ]; then
        kill -KILL "$endpoint_pid" 2>/dev/null || true
        wait "$endpoint_pid" 2>/dev/null || true
        fail "stop-write-$backend-$change: writer did not arm its TERM handler"
      fi

      pid=$(cat "$case_dir/writer.pid")
      case "$backend" in
        tmux*) endpoint_tool=tmux ;;
        orca*) endpoint_tool=orca ;;
        herdr*) endpoint_tool=herdr ;;
      esac
      mv "$case_dir/fakebin/$endpoint_tool" "$case_dir/fakebin/$endpoint_tool.original"
      cat > "$case_dir/fakebin/$endpoint_tool" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ] && [ "\${*: -1}" = '#{pane_pid}' ]; then
  [ ! -e '$case_dir/endpoint.closed' ] || exit 1
  kill -0 '$endpoint_pid' 2>/dev/null || exit 1
  printf '%s\n' '$endpoint_pid'
  exit 0
fi
case "\$*" in
  *kill-window*|*'terminal close'*|*'pane close'*)
    kill -TERM '$endpoint_pid'
    for ((i=0; i<100; i++)); do
      kill -0 '$endpoint_pid' 2>/dev/null || break
      sleep 0.05
    done
    : > '$case_dir/endpoint.closed'
    ;;
esac
exec '$case_dir/fakebin/$endpoint_tool.original' "\$@"
SH
      chmod +x "$case_dir/fakebin/$endpoint_tool"
      path_without_lsof=$PATH
      if [[ "$backend" = *-no-lsof ]]; then
        path_without_lsof=$(make_path_without_lsof "$case_dir")
      fi
      rc=0
      FM_FAKE_HERDR_LOG="$case_dir/herdr.log" \
      FM_FAKE_HERDR_CLOSED="$case_dir/closed" \
      FM_FAKE_HERDR_RESTORED="$case_dir/restored" \
      FM_TEARDOWN_TEST_PATH="$path_without_lsof" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      if [ "$backend" = orca-no-lsof ]; then
        assert_absent "$case_dir/endpoint.closed" \
          "stop-write-$backend-$change: unavailable ownership must refuse before closing"
        kill -0 "$endpoint_pid" 2>/dev/null \
          || fail "stop-write-$backend-$change: refusal lost the endpoint"
        kill -TERM "$pid"
        attempt=0
        while [ ! -e "$case_dir/stop-order" ] && [ "$attempt" -lt 100 ]; do
          sleep 0.05
          attempt=$((attempt + 1))
        done
      else
        assert_present "$case_dir/endpoint.closed" \
          "stop-write-$backend-$change: endpoint was not closed"
        ! kill -0 "$endpoint_pid" 2>/dev/null \
          || fail "stop-write-$backend-$change: endpoint identity survived closure"
      fi
      kill -KILL "$pid" "$endpoint_pid" 2>/dev/null || true
      wait "$endpoint_pid" 2>/dev/null || true
      assert_grep "saved during stop" "$target" \
        "stop-write-$backend-$change: writer did not save its change"
      expect_code 1 "$rc" "stop-write-$backend-$change: late work must refuse teardown"
      if [ "$backend" != orca-no-lsof ]; then
        assert_grep "uncommitted changes" "$case_dir/stderr" \
          "stop-write-$backend-$change: refusal did not name late work"
      fi
      assert_grep "completion-not-published" "$case_dir/stop-order" \
        "stop-write-$backend-$change: close marker was published before stopping writers"
      assert_absent "$case_dir/state/task-x1.backlog-close" \
        "stop-write-$backend-$change: refusal left a replayable completion"
      if [[ "$backend" = orca* ]]; then
        if [ -f "$case_dir/removal.log" ]; then
          ! grep -q 'worktree remove' "$case_dir/removal.log" \
            || fail "stop-write-$backend-$change: refusal reached worktree removal"
        fi
      else
        assert_absent "$case_dir/removal.log" \
          "stop-write-$backend-$change: refusal reached worktree removal"
      fi
      assert_equals "$local_head" "$(git -C "$case_dir/wt" rev-parse fm/task-x1)" \
        "stop-write-$backend-$change: refusal deleted or changed the task branch"
      cmp -s "$case_dir/meta.before" "$case_dir/state/task-x1.meta" \
        || fail "stop-write-$backend-$change: refusal changed the task record"
      if [ "$backend" = herdr-projected ]; then
        assert_present "$case_dir/state/task-x1.herdr-presentation" \
          "stop-write-$backend-$change: refusal retired the retry journal"
      fi
      assert_equals in_flight "$(backlog_row_state "$case_dir")" \
        "stop-write-$backend-$change: refusal closed the unfinished row"
    done
  done
  pass "stop-time tracked and hidden untracked writes preserve branch, records, and row on every endpoint shutdown path"
}

test_leaked_tasktmp_process_is_reaped() {
  local case_dir rc pid
  case_dir=$(make_case leaked-tasktmp-reap)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' "tasktmp=$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/tasktmp"
  land_shippable_commit "$case_dir"

  ( cd "$case_dir/tasktmp" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "leaked-tasktmp-reap: setup sleeper did not start"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "leaked-tasktmp-reap: teardown should still succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "leaked-tasktmp-reap: leaked tasktmp process survived teardown"
  fi
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "leaked-tasktmp-reap: teardown did not report reaping the leaked tasktmp process"
  pass "a leaked descendant process rooted under the task's per-task tasktmp is reaped by teardown too"
}

test_hermes_owner_marker_reaps_detached_tree_only() {
  local case_dir rc token hermes_home registry state_real pid_file owner_pid unrelated_pid
  local pid owned_survivors="" unrelated_survived=0 i
  case_dir=$(make_case hermes-owner-tree-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/owned.pids"

  FM_HERMES_TASK_TOKEN="$token" perl -MPOSIX -e '
    my ($pid_file, $worktree, $outside) = @ARGV;
    $SIG{TERM} = "IGNORE";
    my $gateway = fork();
    die "fork gateway" unless defined $gateway;
    if (!$gateway) {
      POSIX::setsid();
      delete $ENV{FM_HERMES_TASK_TOKEN};
      chdir $worktree or die "chdir worktree";
      my $watchdog = fork();
      die "fork watchdog" unless defined $watchdog;
      if (!$watchdog) {
        POSIX::setsid();
        chdir $outside or die "chdir outside";
        $SIG{TERM} = "IGNORE";
        open my $fh, ">>", $pid_file or die "open pids";
        print {$fh} "$$\n";
        close $fh;
        sleep 300;
        exit 0;
      }
      $SIG{TERM} = "IGNORE";
      open my $fh, ">>", $pid_file or die "open pids";
      print {$fh} "$$\n";
      close $fh;
      sleep 300;
      exit 0;
    }
    open my $fh, ">>", $pid_file or die "open pids";
    print {$fh} "$$\n";
    close $fh;
    sleep 300;
  ' "$pid_file" "$case_dir/wt" "$case_dir" &
  owner_pid=$!
  disown
  FM_HERMES_TASK_TOKEN=fm.unrelatedxyz perl -e '$SIG{TERM} = "IGNORE"; sleep 300' &
  unrelated_pid=$!
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -f "$pid_file" ] && [ "$(wc -l < "$pid_file")" -ge 3 ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if kill -0 "$pid" 2>/dev/null; then
      owned_survivors="$owned_survivors $pid"
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done < "$pid_file"
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$owner_pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-owner-tree-reap: teardown should succeed in one invocation"
  [ -z "$owned_survivors" ] \
    || fail "hermes-owner-tree-reap: owned detached processes survived:$owned_survivors"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-owner-tree-reap: teardown killed the unrelated Hermes-shaped process"
  assert_grep "reaping leaked worktree process" "$case_dir/stderr" \
    "hermes-owner-tree-reap: teardown did not report the owned process-tree reap"
  pass "a Hermes owner token reaps its detached descendant tree without touching an unrelated Hermes process"
}

test_hermes_inconsistent_owner_marker_refuses_without_signaling() {
  local case_dir rc token hermes_home pid survived=0
  case_dir=$(make_case hermes-owner-marker-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' fm.different123 > "$case_dir/state/task-x1.hermes-turnend-token"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"

  FM_HERMES_TASK_TOKEN="$token" sleep 300 &
  pid=$!
  disown
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true

  expect_code 1 "$rc" "hermes-owner-marker-refusal: inconsistent ownership must refuse"
  [ "$survived" -eq 1 ] \
    || fail "hermes-owner-marker-refusal: teardown signaled an unproven marker process"
  assert_grep "Hermes process ownership for task-x1 is missing or inconsistent" \
    "$case_dir/stderr" "hermes-owner-marker-refusal: refusal did not name ownership proof"
  assert_grep "--force cannot override ownership proof" "$case_dir/stderr" \
    "hermes-owner-marker-refusal: refusal did not say --force cannot bypass it"
  assert_grep "hermes-turnend-token" "$case_dir/stderr" \
    "hermes-owner-marker-refusal: refusal named no concrete recovery path"
  assert_present "$case_dir/state/task-x1.meta" \
    "hermes-owner-marker-refusal: refusal erased task metadata"
  pass "inconsistent Hermes ownership proof refuses without signaling the matching process"
}

test_hermes_orphaned_descendant_is_force_killed() {
  local case_dir rc token hermes_home registry state_real pid_file
  local pid owned_survivors="" i
  case_dir=$(make_case hermes-orphaned-descendant)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/owned.pids"

  # The token-bearing launcher dies on the first TERM, orphaning a setsid'd
  # child that carries no token and whose cwd is outside the worktree: after
  # the TERM pass nothing in a fresh ownership scan can still find that child,
  # so only the tracked set can carry it into the KILL escalation.
  FM_HERMES_TASK_TOKEN="$token" perl -MPOSIX -e '
    my ($pid_file, $outside) = @ARGV;
    my $watchdog = fork();
    die "fork watchdog" unless defined $watchdog;
    if (!$watchdog) {
      POSIX::setsid();
      chdir $outside or die "chdir outside";
      open my $fh, ">>", $pid_file or die "open pids";
      print {$fh} "$$\n";
      close $fh;
      exec "env", "-u", "FM_HERMES_TASK_TOKEN", "perl", "-e",
        q{$SIG{TERM} = "IGNORE"; sleep 300;}
        or die "exec watchdog";
    }
    open my $fh, ">>", $pid_file or die "open pids";
    print {$fh} "$$\n";
    close $fh;
    sleep 300;
  ' "$pid_file" "$case_dir" &
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -f "$pid_file" ] && [ "$(wc -l < "$pid_file")" -ge 2 ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  while IFS= read -r pid; do
    [ -n "$pid" ] || continue
    if kill -0 "$pid" 2>/dev/null; then
      owned_survivors="$owned_survivors $pid"
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done < "$pid_file"

  expect_code 0 "$rc" "hermes-orphaned-descendant: teardown should succeed in one invocation"
  [ -z "$owned_survivors" ] \
    || fail "hermes-orphaned-descendant: orphaned owned process survived:$owned_survivors"
  pass "a descendant orphaned by the TERM pass is still force-killed from the tracked set"
}

test_hermes_task_without_owner_token_falls_back_to_cwd_reap() {
  local case_dir rc pid unrelated_pid survived=0 unrelated_survived=0
  case_dir=$(make_case hermes-legacy-fallback)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$case_dir/hermes-home" >> "$case_dir/state/task-x1.meta"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN=fm.abcdefghijkl sleep 300 &
  unrelated_pid=$!
  disown
  sleep 0.3

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-legacy-fallback: a pre-token Hermes task must still tear down"
  [ "$survived" -eq 0 ] \
    || fail "hermes-legacy-fallback: the worktree-rooted process was not reaped"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-legacy-fallback: teardown signaled a token-bearing process it never proved"
  assert_grep "Hermes process-ownership proof for task-x1 is unavailable" \
    "$case_dir/stderr" "hermes-legacy-fallback: teardown did not warn about the fallback"
  pass "a Hermes task with no recorded owner token falls back to the worktree cwd reap"
}

test_hermes_missing_profile_registry_falls_back_to_cwd_reap() {
  local case_dir rc token pid unrelated_pid survived=0 unrelated_survived=0
  case_dir=$(make_case hermes-registry-absent-fallback)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  mkdir -p "$case_dir/hermes-home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$case_dir/hermes-home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN="$token" sleep 300 &
  unrelated_pid=$!
  disown
  sleep 0.3

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-registry-absent-fallback: a rotated profile must still tear down"
  [ "$survived" -eq 0 ] \
    || fail "hermes-registry-absent-fallback: the worktree-rooted process was not reaped"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-registry-absent-fallback: teardown signaled a token whose registry proof is gone"
  assert_grep "Hermes process-ownership proof for task-x1 is unavailable" \
    "$case_dir/stderr" "hermes-registry-absent-fallback: teardown did not warn about the fallback"
  pass "a Hermes task whose profile registry is gone falls back to the worktree cwd reap"
}

# Start a fake test browser session shaped like the real tools: a detached
# leader (chrome-devtools-axi's bridge script or agent-browser's daemon) whose
# cwd is outside every task root, plus its own browser child. The leader exits on
# TERM without closing the browser or removing the profile, so teardown must
# finish both. An empty <profile> starts an attached session with no browser of
# its own. Sets FAKE_LEADER and FAKE_BROWSER. Args: case_dir name tool profile
# [env entries...]
start_fake_browser_session() {
  local case_dir=$1 name=$2 tool=$3 profile=$4 dir argv0 script i=0
  shift 4
  dir="$case_dir/browser-$name"
  mkdir -p "$dir"
  case "$tool" in
    axi) argv0=node script="$dir/chrome-devtools-axi-bridge.js" ;;
    agent-browser) argv0="$dir/agent-browser-linux-x64" script="$dir/daemon" ;;
  esac
  cat > "$script" <<'SH'
trap 'exit 0' TERM
if [ -n "$1" ]; then
  mkdir -p "$1"
  ( exec -a chrome bash "$2/browser" "--user-data-dir=$1" ) &
  echo "$!" > "$2/browser.pid"
fi
echo "$$" > "$2/leader.pid"
while :; do sleep 0.1; done
SH
  printf '%s\n' 'trap "" TERM' 'while :; do sleep 0.1; done' > "$dir/browser"
  # shellcheck disable=SC2016  # expanded by the inner bash, which renames itself
  ( cd "$case_dir" && exec env -u FM_TASK_ID -u FM_TASK_INBOX "$@" \
      bash -c 'exec -a "$0" bash "$@"' "$argv0" "$script" "$profile" "$dir" ) \
    > /dev/null 2>&1 &
  disown
  while [ "$i" -lt 50 ] && [ ! -s "$dir/leader.pid" ]; do
    sleep 0.1
    i=$((i + 1))
  done
  FAKE_LEADER=$(cat "$dir/leader.pid" 2>/dev/null) || fail "$name: fake browser session did not start"
  FAKE_BROWSER=
  [ -z "$profile" ] || FAKE_BROWSER=$(cat "$dir/browser.pid")
  FAKE_BROWSER_PIDS="${FAKE_BROWSER_PIDS:-} $FAKE_LEADER $FAKE_BROWSER"
}

stop_fake_browser_sessions() {
  local pid
  for pid in $FAKE_BROWSER_PIDS; do
    kill -KILL "$pid" 2>/dev/null || true
  done
  FAKE_BROWSER_PIDS=
}

test_task_browser_sessions_are_stopped() {
  local case_dir rc inbox axi_profile ab_profile pid survivors=
  case_dir=$(make_case browser-session-stop)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  inbox="$(cd "$case_dir/state" && pwd -P)/task-x1.inbox"
  axi_profile="$case_dir/puppeteer_dev_chrome_profile-Ab12Cd"
  ab_profile="$case_dir/agent-browser-chrome-3f5ee887-f0b9-40af-a6b8-ddff1de656cb"
  start_fake_browser_session "$case_dir" axi axi "$axi_profile" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-run
  start_fake_browser_session "$case_dir" ab agent-browser "$ab_profile" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$inbox" AGENT_BROWSER_DAEMON=1 AGENT_BROWSER_SESSION=qa-run

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  for pid in $FAKE_BROWSER_PIDS; do
    ! kill -0 "$pid" 2>/dev/null || survivors="$survivors $pid"
  done
  stop_fake_browser_sessions
  expect_code 0 "$rc" "browser-session-stop: teardown should succeed"
  [ -z "$survivors" ] || fail "browser-session-stop: session processes survived teardown:$survivors"
  assert_absent "$axi_profile" "browser-session-stop: the chrome-devtools-axi temp profile was left behind"
  assert_absent "$ab_profile" "browser-session-stop: the agent-browser temp profile was left behind"
  pass "teardown stops the browser sessions its task started and removes their temp profiles"
}

test_unowned_browser_sessions_are_left_running() {
  local case_dir rc inbox state_real own_leader own_browser unowned pid name dead='' missing=''
  case_dir=$(make_case browser-session-scope)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  state_real=$(cd "$case_dir/state" && pwd -P)
  inbox="$state_real/task-x1.inbox"

  start_fake_browser_session "$case_dir" other-task axi "$case_dir/puppeteer_dev_chrome_profile-other1" \
    FM_TASK_ID=task-x10 "FM_TASK_INBOX=$state_real/task-x10.inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-run
  start_fake_browser_session "$case_dir" other-home axi "$case_dir/puppeteer_dev_chrome_profile-other2" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$case_dir/other-home/state/task-x1.inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-run
  start_fake_browser_session "$case_dir" shared agent-browser "$case_dir/agent-browser-chrome-3f5ee887-f0b9-40af-a6b8-ddff1de656cc" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$inbox" AGENT_BROWSER_DAEMON=1 AGENT_BROWSER_SESSION=default
  start_fake_browser_session "$case_dir" no-task axi "$case_dir/puppeteer_dev_chrome_profile-other3" \
    CHROME_DEVTOOLS_AXI_SESSION=qa-run
  start_fake_browser_session "$case_dir" lasting-profile axi "$case_dir/google-chrome" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-lasting
  # Attached to a browser somebody else runs: no browser child of its own.
  start_fake_browser_session "$case_dir" attached axi "" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-attached \
    CHROME_DEVTOOLS_AXI_BROWSER_URL=ws://127.0.0.1:9222/devtools/browser
  unowned=$FAKE_BROWSER_PIDS
  start_fake_browser_session "$case_dir" own axi "$case_dir/puppeteer_dev_chrome_profile-own123" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-own
  own_leader=$FAKE_LEADER
  own_browser=$FAKE_BROWSER

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  for pid in $unowned; do
    kill -0 "$pid" 2>/dev/null || dead="$dead $pid"
  done
  for name in puppeteer_dev_chrome_profile-other1 puppeteer_dev_chrome_profile-other2 \
    agent-browser-chrome-3f5ee887-f0b9-40af-a6b8-ddff1de656cc puppeteer_dev_chrome_profile-other3 google-chrome; do
    [ -d "$case_dir/$name" ] || missing="$missing $name"
  done
  pid=
  if kill -0 "$own_leader" 2>/dev/null || kill -0 "$own_browser" 2>/dev/null; then pid=alive; fi
  stop_fake_browser_sessions
  expect_code 0 "$rc" "browser-session-scope: teardown should succeed"
  [ -z "$pid" ] || fail "browser-session-scope: the task's own session survived, so the scope check proves nothing"
  [ -z "$dead" ] || fail "browser-session-scope: teardown stopped sessions it does not own:$dead (all:$unowned)"
  [ -z "$missing" ] || fail "browser-session-scope: teardown removed profiles it does not own:$missing"
  pass "teardown leaves other tasks', shared, attached, and lasting-profile browser sessions running"
}

test_browser_session_stop_failure_does_not_block_teardown() {
  local case_dir rc alive=0
  case_dir=$(make_case browser-session-stop-failure)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in *args=*) exit 1 ;; esac
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/ps"
  start_fake_browser_session "$case_dir" unlisted axi "$case_dir/puppeteer_dev_chrome_profile-Ab12Cd" \
    FM_TASK_ID=task-x1 "FM_TASK_INBOX=$(cd "$case_dir/state" && pwd -P)/task-x1.inbox" CHROME_DEVTOOLS_AXI_SESSION=qa-run

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  ! kill -0 "$FAKE_LEADER" 2>/dev/null || alive=1
  stop_fake_browser_sessions
  expect_code 0 "$rc" "browser-session-stop-failure: teardown should still succeed"
  [ "$alive" -eq 1 ] || fail "browser-session-stop-failure: the fixture did not make the stop fail"
  assert_grep "warning: could not stop every browser session" "$case_dir/stderr" \
    "browser-session-stop-failure: teardown did not report the leftover session"
  assert_absent "$case_dir/state/task-x1.meta" "browser-session-stop-failure: teardown kept the task record"
  pass "a browser session teardown cannot stop never blocks the teardown"
}

test_non_hermes_descendant_outside_worktree_is_left_alone() {
  local case_dir rc pid_file pid survived_child=0 parent_survived=0 i child_pid=""
  case_dir=$(make_case non-hermes-descendant-scope)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  pid_file="$case_dir/child.pid"

  ( cd "$case_dir/wt" && exec perl -MPOSIX -e '
      my ($pid_file, $outside) = @ARGV;
      my $child = fork();
      die "fork" unless defined $child;
      if (!$child) {
        POSIX::setsid();
        chdir $outside or die "chdir outside";
        $SIG{TERM} = "IGNORE";
        open my $fh, ">", $pid_file or die "open";
        print {$fh} "$$\n";
        close $fh;
        sleep 300;
        exit 0;
      }
      sleep 300;
    ' "$pid_file" "$case_dir" ) &
  pid=$!
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -s "$pid_file" ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  child_pid=$(cat "$pid_file" 2>/dev/null || true)
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    survived_child=1
    kill -KILL "$child_pid" 2>/dev/null || true
  fi
  if kill -0 "$pid" 2>/dev/null; then
    parent_survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi

  expect_code 0 "$rc" "non-hermes-descendant-scope: teardown should succeed"
  [ "$parent_survived" -eq 0 ] \
    || fail "non-hermes-descendant-scope: the worktree-rooted process survived"
  [ "$survived_child" -eq 1 ] \
    || fail "non-hermes-descendant-scope: teardown widened descendant signaling beyond Hermes"
  pass "a non-Hermes task never signals descendants whose cwd is outside its own roots"
}

test_hermes_legacy_state_token_without_meta_falls_back_to_cwd_reap() {
  local case_dir rc pid unrelated_pid survived=0 unrelated_survived=0
  case_dir=$(make_case hermes-legacy-state-token)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  # The exact on-disk shape a persistent-TUI task spawned before the owner
  # token existed leaves behind: the private lifecycle sidecar is present, the
  # metadata carries no hermes_owner_token line.
  printf '%s\n' fm.abcdefghijkl > "$case_dir/state/task-x1.hermes-turnend-token"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$case_dir/hermes-home" >> "$case_dir/state/task-x1.meta"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN=fm.abcdefghijkl sleep 300 &
  unrelated_pid=$!
  disown
  sleep 0.3

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-legacy-state-token: an in-flight pre-token Hermes task must still tear down"
  [ "$survived" -eq 0 ] \
    || fail "hermes-legacy-state-token: the worktree-rooted process was not reaped"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-legacy-state-token: teardown signaled a token-bearing process it never proved"
  assert_grep "Hermes process-ownership proof for task-x1 is unavailable" \
    "$case_dir/stderr" "hermes-legacy-state-token: teardown did not warn about the fallback"
  pass "a Hermes task with a lifecycle sidecar but no owner-token metadata still tears down"
}

test_defunct_survivor_does_not_block_teardown() {
  local case_dir rc supervisor child_file child_pid="" supervisor_survived=0
  case_dir=$(make_case defunct-survivor-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  child_file="$case_dir/child.pid"

  # The supervisor lives outside the task roots (never owned) and never reaps,
  # so the owned child it forked stays visible as a defunct entry after
  # teardown terminates it.
  perl -e '
    my ($file, $worktree) = @ARGV;
    my $child = fork();
    die "fork" unless defined $child;
    if (!$child) {
      chdir $worktree or die "chdir worktree";
      exec "sleep", "300" or die "exec";
    }
    open my $fh, ">", $file or die "open";
    print {$fh} "$child\n";
    close $fh;
    sleep 300;
  ' "$child_file" "$case_dir/wt" &
  supervisor=$!
  disown
  sleep 0.4
  child_pid=$(cat "$child_file" 2>/dev/null || true)
  [ -n "$child_pid" ] || fail "defunct-survivor-convergence: setup child never started"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$supervisor" 2>/dev/null; then
    supervisor_survived=1
    kill -KILL "$supervisor" 2>/dev/null || true
  fi
  wait "$supervisor" 2>/dev/null || true

  expect_code 0 "$rc" "defunct-survivor-convergence: an unreaped defunct child must not refuse teardown"
  ! grep -q "remain after 3 reap attempts" "$case_dir/stderr" \
    || fail "defunct-survivor-convergence: teardown counted a defunct process as a survivor"
  [ "$supervisor_survived" -eq 1 ] \
    || fail "defunct-survivor-convergence: teardown signaled the unowned supervisor"
  pass "a defunct child left by an unowned supervisor never blocks teardown convergence"
}

test_lsof_absent_hermes_still_reaps_tmux_process_group() {
  local case_dir rc pid token hermes_home registry state_real path_without_lsof
  case_dir=$(make_case lsof-absent-hermes-process-group)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  path_without_lsof=$(make_path_without_lsof "$case_dir")
  PATH="$path_without_lsof" command -v lsof >/dev/null 2>&1 \
    && fail "lsof-absent-hermes-process-group: fixture path unexpectedly exposes lsof"

  # A pane sibling that carries no owner token and descends from no
  # token-bearing root: only the backend process-group fallback can reach it.
  perl -e 'setpgrp(0, 0); chdir shift or die; exec "sleep", "300"' "$case_dir/wt" &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null \
    || fail "lsof-absent-hermes-process-group: setup sleeper did not start"
  cat > "$case_dir/fakebin/tmux" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ] && [ "\${*: -1}" = '#{pane_pid}' ]; then
  printf '%s\n' '$pid'
fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/tmux"

  rc=0
  FM_TEARDOWN_TEST_PATH="$path_without_lsof" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "lsof-absent-hermes-process-group: teardown should succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "lsof-absent-hermes-process-group: the pane process group survived a token-proven Hermes teardown"
  fi
  pass "a token-proven Hermes task keeps the tmux process-group fallback when lsof is missing"
}

test_hermes_without_jq_falls_back_instead_of_refusing() {
  local case_dir rc token hermes_home registry state_real path_without_jq
  local pid unrelated_pid survived=0 unrelated_survived=0
  case_dir=$(make_case hermes-no-jq-fallback)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  path_without_jq=$(make_path_excluding "$case_dir" without-jq jq)
  PATH="$path_without_jq" command -v jq >/dev/null 2>&1 \
    && fail "hermes-no-jq-fallback: fixture path unexpectedly exposes jq"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN="$token" sleep 300 &
  unrelated_pid=$!
  disown
  sleep 0.3

  rc=0
  FM_TEARDOWN_TEST_PATH="$path_without_jq" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-no-jq-fallback: an unverifiable registry must not refuse teardown"
  [ "$survived" -eq 0 ] \
    || fail "hermes-no-jq-fallback: the worktree-rooted process was not reaped"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-no-jq-fallback: teardown signaled a token it could not prove"
  assert_grep "Hermes process-ownership proof for task-x1 is unavailable" \
    "$case_dir/stderr" "hermes-no-jq-fallback: teardown did not report unavailable ownership proof"
  pass "a Hermes task teardown falls back rather than refusing when jq cannot verify the registry"
}

test_hermes_descendant_closure_starts_only_at_token_roots() {
  local case_dir rc token hermes_home registry state_real pid_file
  local pid child_pid="" parent_survived=0 child_survived=0 i
  case_dir=$(make_case hermes-closure-token-roots)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/child.pid"

  # A worktree-rooted process that carries no owner token: it is reaped by the
  # cwd rule, but the descendant closure starts only at token-bearing roots, so
  # its detached child outside the task roots is not a kill candidate.
  ( cd "$case_dir/wt" && exec perl -MPOSIX -e '
      my ($pid_file, $outside) = @ARGV;
      my $child = fork();
      die "fork" unless defined $child;
      if (!$child) {
        POSIX::setsid();
        chdir $outside or die "chdir outside";
        $SIG{TERM} = "IGNORE";
        open my $fh, ">", $pid_file or die "open";
        print {$fh} "$$\n";
        close $fh;
        sleep 300;
        exit 0;
      }
      sleep 300;
    ' "$pid_file" "$case_dir" ) &
  pid=$!
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -s "$pid_file" ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  child_pid=$(cat "$pid_file" 2>/dev/null || true)
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    child_survived=1
    kill -KILL "$child_pid" 2>/dev/null || true
  fi
  if kill -0 "$pid" 2>/dev/null; then
    parent_survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi

  expect_code 0 "$rc" "hermes-closure-token-roots: teardown should succeed"
  [ "$parent_survived" -eq 0 ] \
    || fail "hermes-closure-token-roots: the worktree-rooted process survived"
  [ "$child_survived" -eq 1 ] \
    || fail "hermes-closure-token-roots: the closure expanded from a cwd seed instead of a token root"
  pass "a token-proven Hermes closure expands from token roots only, not from every cwd-owned process"
}

test_hermes_marker_scan_without_proc_reaps_token_tree() {
  local case_dir rc token hermes_home registry state_real pid_file
  local pid unrelated_pid survived=0 unrelated_survived=0 i
  case_dir=$(make_case hermes-no-proc-marker-scan)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/owned.pid"

  # No /proc: ownership can only come from the process-environment listing, and
  # the token root has neither a controlling terminal nor a cwd under the task
  # roots, so a listing that omits environments finds nothing at all.
  FM_HERMES_TASK_TOKEN="$token" perl -MPOSIX -e '
    my ($pid_file, $outside) = @ARGV;
    POSIX::setsid();
    chdir $outside or die "chdir outside";
    open my $fh, ">", $pid_file or die "open";
    print {$fh} "$$\n";
    close $fh;
    sleep 300;
  ' "$pid_file" "$case_dir" &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN=fm.unrelatedxyz sleep 300 &
  unrelated_pid=$!
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -s "$pid_file" ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-no-proc-marker-scan: teardown should succeed"
  [ "$survived" -eq 0 ] \
    || fail "hermes-no-proc-marker-scan: the token-bearing root survived the environment scan"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-no-proc-marker-scan: teardown killed a process carrying a different token"
  pass "the process-environment ownership scan reaps the token tree when /proc is unavailable"
}

test_hermes_marker_scan_tries_every_environment_ps_form() {
  local case_dir rc token hermes_home registry state_real pid_file
  local pid unrelated_pid survived=0 unrelated_survived=0 i
  case_dir=$(make_case hermes-ps-env-candidates)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/owned.pid"

  # A Darwin-shaped ps: the bundled BSD form succeeds but prints no
  # environment (there `e` resolves to `-e`, "identical to -A"), and only the
  # SysV `-E` spelling shows it. Selecting on exit status alone never reaches
  # the second form.
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = axeww ]; then
  exec "$REAL_PS_FOR_TEST" -A -o pid=,command=
fi
if [ "${1:-}" = -A ] && [ "${2:-}" = -E ]; then
  exec "$REAL_PS_FOR_TEST" axeww -o pid=,command=
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/ps"

  FM_HERMES_TASK_TOKEN="$token" perl -MPOSIX -e '
    my ($pid_file, $outside) = @ARGV;
    POSIX::setsid();
    chdir $outside or die "chdir outside";
    open my $fh, ">", $pid_file or die "open";
    print {$fh} "$$\n";
    close $fh;
    sleep 300;
  ' "$pid_file" "$case_dir" &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN=fm.unrelatedxyz sleep 300 &
  unrelated_pid=$!
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -s "$pid_file" ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-ps-env-candidates: teardown should succeed"
  [ "$survived" -eq 0 ] \
    || fail "hermes-ps-env-candidates: the token root survived because only the first ps form was tried"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-ps-env-candidates: teardown killed a process carrying a different token"
  pass "the ownership scan keeps trying ps forms until one actually exposes the environment"
}

test_hermes_defunct_descendant_converges_without_ps_state_column() {
  local case_dir rc token hermes_home registry state_real pid_file
  local root_pid="" zombie_pid="" survived=0 i
  case_dir=$(make_case hermes-defunct-no-ps-state)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/tree.pids"

  # A ps whose bulk table has no state column, so the descendant closure cannot
  # tell a defunct child from a live one.
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -e ] && [ "${2:-}" = -o ] && [ "${3:-}" = 'pid=,ppid=,state=' ]; then
  exit 1
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/ps"

  # The token root outlives a child it never wait()s for, so that child stays
  # defunct in the marker-expanded set for as long as the root is alive.
  FM_HERMES_TASK_TOKEN="$token" perl -e '
    my ($pid_file, $outside) = @ARGV;
    chdir $outside or die "chdir outside";
    my $child = fork();
    die "fork" unless defined $child;
    exit 0 unless $child;
    open my $fh, ">", $pid_file or die "open";
    print {$fh} "$$\n$child\n";
    close $fh;
    sleep 300;
  ' "$pid_file" "$case_dir" &
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -f "$pid_file" ] && [ "$(wc -l < "$pid_file")" -ge 2 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  root_pid=$(sed -n 1p "$pid_file" 2>/dev/null || true)
  zombie_pid=$(sed -n 2p "$pid_file" 2>/dev/null || true)
  [ -n "$root_pid" ] && [ -n "$zombie_pid" ] \
    || fail "hermes-defunct-no-ps-state: setup did not record the token root and its child"
  i=0
  while [ "$i" -lt 50 ]; do
    case "$(sed -n 's/^State:[[:space:]]*//p' "/proc/$zombie_pid/status" 2>/dev/null)" in
      Z*) break ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$root_pid" 2>/dev/null; then
    survived=1
    kill -KILL "$root_pid" 2>/dev/null || true
  fi
  wait "$root_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-defunct-no-ps-state: a defunct descendant must not refuse teardown"
  [ "$survived" -eq 0 ] \
    || fail "hermes-defunct-no-ps-state: the token root survived teardown"
  ! grep -q REFUSED "$case_dir/stderr" \
    || fail "hermes-defunct-no-ps-state: teardown refused over a defunct descendant"
  pass "a defunct descendant of a token root converges even when the ps table has no state column"
}

test_unprovable_live_identity_refuses_instead_of_dropping() {
  local case_dir rc pid survived=0
  case_dir=$(make_case unprovable-identity-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3

  # No /proc and a ps that cannot answer any per-process query: the process is
  # demonstrably alive, but neither its birth identity nor its state can be
  # proven, which must refuse rather than silently clear the owned set.
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ]; then
  exit 1
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/ps" "$case_dir/fakebin/treehouse"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true

  expect_code 1 "$rc" "unprovable-identity-refusal: an unprovable live process must refuse teardown"
  [ "$survived" -eq 1 ] \
    || fail "unprovable-identity-refusal: teardown signaled a process it could not verify"
  assert_grep "cannot verify leaked process" "$case_dir/stderr" \
    "unprovable-identity-refusal: teardown did not report the unverifiable process"
  assert_present "$case_dir/wt" "unprovable-identity-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" \
    "unprovable-identity-refusal: teardown removed task metadata"
  assert_absent "$case_dir/treehouse.log" \
    "unprovable-identity-refusal: teardown returned the worktree"
  pass "a live process whose identity cannot be proven refuses teardown instead of being dropped"
}

test_hermes_marker_scan_falls_through_unreadable_proc() {
  local case_dir rc token hermes_home registry state_real fake_proc pid_file
  local pid unrelated_pid survived=0 unrelated_survived=0 i
  case_dir=$(make_case hermes-unreadable-proc)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  token=fm.abcdefghijkl
  hermes_home="$case_dir/hermes-home"
  registry="$hermes_home/fm-turn-end.d/$token"
  state_real=$(cd "$case_dir/state" && pwd -P)
  mkdir -p "$hermes_home/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.hermes-turnend-token"
  jq -n --arg id task-x1 --arg state "$state_real" \
    --arg session_file "$state_real/task-x1.hermes-session" \
    '{id:$id,state:$state,session_file:$session_file}' > "$registry"
  printf '%s\n' \
    'harness=hermes' \
    "hermes_home=$hermes_home" \
    "hermes_owner_token=$token" >> "$case_dir/state/task-x1.meta"
  pid_file="$case_dir/owned.pid"

  # A procfs that carries numeric pid directories but exposes no environ at
  # all, as a stripped mount or a non-Linux procfs does. It can prove nothing
  # about ownership, so an empty result from it must not read as "nothing owned".
  fake_proc="$case_dir/proc-no-environ"
  mkdir -p "$fake_proc/1" "$fake_proc/1234" "$fake_proc/5678"

  FM_HERMES_TASK_TOKEN="$token" perl -MPOSIX -e '
    my ($pid_file, $outside) = @ARGV;
    POSIX::setsid();
    chdir $outside or die "chdir outside";
    open my $fh, ">", $pid_file or die "open";
    print {$fh} "$$\n";
    close $fh;
    sleep 300;
  ' "$pid_file" "$case_dir" &
  pid=$!
  disown
  FM_HERMES_TASK_TOKEN=fm.unrelatedxyz sleep 300 &
  unrelated_pid=$!
  disown
  i=0
  while [ "$i" -lt 50 ]; do
    [ -s "$pid_file" ] && break
    sleep 0.1
    i=$((i + 1))
  done

  rc=0
  FM_PROC_ROOT_OVERRIDE="$fake_proc" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if kill -0 "$unrelated_pid" 2>/dev/null; then
    unrelated_survived=1
    kill -KILL "$unrelated_pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  wait "$unrelated_pid" 2>/dev/null || true

  expect_code 0 "$rc" "hermes-unreadable-proc: teardown should succeed"
  [ "$survived" -eq 0 ] \
    || fail "hermes-unreadable-proc: an unreadable procfs reported zero owned processes and the token tree survived"
  [ "$unrelated_survived" -eq 1 ] \
    || fail "hermes-unreadable-proc: teardown killed a process carrying a different token"
  pass "a procfs with no readable environ falls through to the portable environment scan"
}

test_lsof_absent_reaps_tmux_process_group() {
  local case_dir rc pid path_without_lsof
  case_dir=$(make_case lsof-absent-process-group-reap)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  path_without_lsof=$(make_path_without_lsof "$case_dir")
  PATH="$path_without_lsof" command -v lsof >/dev/null 2>&1 \
    && fail "lsof-absent-process-group-reap: fixture path unexpectedly exposes lsof"

  perl -e 'setpgrp(0, 0); chdir shift or die; exec "sleep", "300"' "$case_dir/wt" &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "lsof-absent-process-group-reap: setup sleeper did not start"
  cat > "$case_dir/fakebin/tmux" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = display-message ] && [ "\${*: -1}" = '#{pane_pid}' ]; then
  printf '%s\n' '$pid'
fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/tmux"

  rc=0
  FM_TEARDOWN_TEST_PATH="$path_without_lsof" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "lsof-absent-process-group-reap: teardown should succeed"
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "lsof-absent-process-group-reap: tmux process group survived teardown"
  fi
  assert_grep "reaping leaked worktree process group" "$case_dir/stderr" \
    "lsof-absent-process-group-reap: teardown did not use the process-group fallback"
  pass "missing lsof falls back to reaping the tmux pane process group"
}

test_lsof_error_refuses_before_removal() {
  local case_dir rc
  case_dir=$(make_case lsof-error-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'return\n' >> "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/treehouse"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "lsof-error-refusal: teardown should refuse"
  assert_grep "REFUSED: cannot determine leaked processes under $case_dir/wt for task-x1 (lsof failed)" "$case_dir/stderr" \
    "lsof-error-refusal: teardown did not explain the lsof refusal"
  assert_present "$case_dir/wt" "lsof-error-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" "lsof-error-refusal: teardown removed task metadata"
  assert_absent "$case_dir/treehouse.log" "lsof-error-refusal: teardown returned the worktree"
  pass "an erroring lsof scan refuses teardown and preserves the task"
}

test_reused_pid_identity_is_not_force_killed() {
  local case_dir rc pid
  case_dir=$(make_case reused-pid-identity)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"

  perl -e '$SIG{TERM} = "IGNORE"; sleep 300' &
  pid=$!
  disown
  sleep 0.2
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
count=0
[ ! -f '$case_dir/lsof-count' ] || count=\$(cat '$case_dir/lsof-count')
count=\$((count + 1))
printf '%s\n' "\$count" > '$case_dir/lsof-count'
if [ "\$count" -le 3 ]; then printf 'p%s\nfcwd\nn%s\n' '$pid' '$case_dir/wt'; fi
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_REUSED_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  count=0
  [ ! -f "$FM_FAKE_PS_COUNT" ] || count=$(cat "$FM_FAKE_PS_COUNT")
  count=$((count + 1))
  printf '%s\n' "$count" > "$FM_FAKE_PS_COUNT"
  if [ "$count" -le 2 ]; then printf 'Tue Aug  4 10:00:00 2026\n'
  else printf 'Tue Aug  4 10:00:01 2026\n'; fi
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_FAKE_REUSED_PID="$pid" FM_FAKE_PS_COUNT="$case_dir/ps-count" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "reused-pid-identity: teardown should skip the replacement process"
  if ! kill -0 "$pid" 2>/dev/null; then
    fail "reused-pid-identity: teardown force-killed a process whose start time changed"
  fi
  kill -KILL "$pid" 2>/dev/null || true
  pass "a reused pid with a different start time is never force-killed"
}

test_exec_changed_process_is_still_reaped() {
  local case_dir rc pid marker done_flag survived=0
  case_dir=$(make_case exec-changed-process)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  marker="$case_dir/exec-now"
  done_flag="$case_dir/exec-done"

  ( cd "$case_dir/wt" && exec perl -e '
      my ($marker, $done) = @ARGV;
      until (-e $marker) { select undef, undef, undef, 0.01; }
      open my $fh, ">", $done or die "open";
      close $fh;
      exec "perl", "-e", '\''$SIG{TERM} = "IGNORE"; sleep 300'\'';
    ' "$marker" "$done_flag" ) &
  pid=$!
  disown
  sleep 0.2
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_EXEC_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  out=$("$REAL_PS_FOR_TEST" "$@") || exit $?
  [ -e "$FM_FAKE_EXEC_MARKER" ] || : > "$FM_FAKE_EXEC_MARKER"
  printf '%s\n' "$out"
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
count=0
[ ! -f "$FM_FAKE_LSOF_COUNT" ] || count=$(cat "$FM_FAKE_LSOF_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FM_FAKE_LSOF_COUNT"
if [ "$count" -eq 2 ]; then
  i=0
  while [ "$i" -lt 100 ]; do
    [ ! -e "$FM_FAKE_EXEC_DONE" ] || break
    sleep 0.01
    i=$((i + 1))
  done
fi
exec "$REAL_LSOF_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/ps" "$case_dir/fakebin/lsof"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" \
  FM_FAKE_EXEC_PID="$pid" FM_FAKE_EXEC_MARKER="$marker" \
  FM_FAKE_EXEC_DONE="$done_flag" FM_FAKE_LSOF_COUNT="$case_dir/lsof-count" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if kill -0 "$pid" 2>/dev/null; then
    survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  expect_code 0 "$rc" "exec-changed-process: teardown should succeed"
  [ "$survived" -eq 0 ] || fail "exec-changed-process: exec-changed leaked process survived teardown"
  pass "an exec change preserves birth identity and the process is reaped"
}

test_process_spawned_during_grace_is_reaped_on_later_pass() {
  local case_dir rc pid child_file child_pid="" parent_survived=0 child_survived=0
  case_dir=$(make_case grace-spawn-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  child_file="$case_dir/child.pid"

  ( cd "$case_dir/wt" && exec perl -e '
      my $file = shift;
      $SIG{TERM} = sub {
        my $child = fork();
        die "fork" unless defined $child;
        if (!$child) { exec "sleep", "300"; }
        open my $fh, ">", $file or die "open";
        print {$fh} "$child\n";
        close $fh;
        exit 0;
      };
      sleep 300;
    ' "$child_file" ) &
  pid=$!
  disown
  sleep 0.2

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  if [ -f "$child_file" ]; then child_pid=$(cat "$child_file"); fi
  if [ -n "$child_pid" ] && kill -0 "$child_pid" 2>/dev/null; then
    child_survived=1
    kill -KILL "$child_pid" 2>/dev/null || true
  fi
  if kill -0 "$pid" 2>/dev/null; then
    parent_survived=1
    kill -KILL "$pid" 2>/dev/null || true
  fi
  expect_code 0 "$rc" "grace-spawn-convergence: teardown should converge"
  assert_present "$child_file" "grace-spawn-convergence: TERM handler did not spawn a child"
  [ "$child_survived" -eq 0 ] || fail "grace-spawn-convergence: spawned child survived"
  [ "$parent_survived" -eq 0 ] || fail "grace-spawn-convergence: original process survived"
  pass "a process spawned during grace is reaped on a later pass"
}

test_persistent_scan_refuses_after_bounded_retries() {
  local case_dir rc wt_path fake_pid=99999999
  case_dir=$(make_case persistent-reap-refusal)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_path=$(cd "$case_dir/wt" && pwd -P)
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'p%s\nfcwd\nn%s\n' '$fake_pid' '$wt_path'
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_PERSISTENT_PID:-}" ] \
   && [ "${3:-}" = -o ] && [ "${4:-}" = lstart= ]; then
  printf 'Tue Aug  4 10:00:00 2026\n'
  exit 0
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" FM_FAKE_PERSISTENT_PID="$fake_pid" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "persistent-reap-refusal: teardown should refuse"
  assert_grep "remain after 3 reap attempts" "$case_dir/stderr" \
    "persistent-reap-refusal: teardown did not report bounded non-convergence"
  assert_present "$case_dir/wt" "persistent-reap-refusal: teardown removed the worktree"
  assert_present "$case_dir/state/task-x1.meta" "persistent-reap-refusal: teardown removed task metadata"
  pass "persistent leaked processes refuse teardown after bounded retries"
}

test_process_exit_during_identity_lookup_does_not_refuse() {
  local case_dir rc wt_path fake_pid=99999998
  case_dir=$(make_case identity-exit-convergence)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  wt_path=$(cd "$case_dir/wt" && pwd -P)
  cat > "$case_dir/fakebin/lsof" <<EOF
#!/usr/bin/env bash
count=0
[ ! -f "$case_dir/lsof-count" ] || count=\$(cat "$case_dir/lsof-count")
count=\$((count + 1))
printf '%s\n' "\$count" > "$case_dir/lsof-count"
if [ "\$count" -eq 1 ]; then
  printf 'p%s\nfcwd\nn%s\n' '$fake_pid' '$wt_path'
fi
EOF
  cat > "$case_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${2:-}" = "${FM_FAKE_EXITED_PID:-}" ]; then
  exit 1
fi
exec "$REAL_PS_FOR_TEST" "$@"
SH
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
printf 'returned\n' > "$case_dir/treehouse.log"
EOF
  chmod +x "$case_dir/fakebin/lsof" "$case_dir/fakebin/ps" "$case_dir/fakebin/treehouse"

  rc=0
  FM_PROC_ROOT_OVERRIDE="$case_dir/no-proc" FM_FAKE_EXITED_PID="$fake_pid" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "identity-exit-convergence: teardown should succeed"
  assert_present "$case_dir/treehouse.log" \
    "identity-exit-convergence: teardown did not reach worktree return"
  ! grep -q REFUSED "$case_dir/stderr" || \
    fail "identity-exit-convergence: a disappeared process caused teardown refusal"
  pass "a process exiting during identity lookup does not block teardown"
}

test_run_abort_precedes_process_reap_precedes_worktree_removal() {
  local case_dir rc head pid abort_log
  case_dir=$(make_case abort-then-reap-then-remove-order)
  write_meta "$case_dir" no-mistakes ship
  land_shippable_commit "$case_dir"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  abort_log="$case_dir/nm-abort.log"

  ( cd "$case_dir/wt" && exec sleep 300 ) &
  pid=$!
  disown
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "abort-then-reap-then-remove-order: setup sleeper did not start"

  # A treehouse fake that snapshots, at the exact moment the destructive
  # worktree return runs, whether the run was already aborted and whether the
  # leaked process was already reaped - direct causal proof of ordering from
  # real observed state, not a source-text or line-number correlation.
  cat > "$case_dir/fakebin/treehouse" <<EOF
#!/usr/bin/env bash
if [ -s "$abort_log" ]; then echo "abort-already-happened" >> "$case_dir/order.log"; fi
if ! kill -0 $pid 2>/dev/null; then echo "reap-already-happened" >> "$case_dir/order.log"; fi
exit 0
EOF
  chmod +x "$case_dir/fakebin/treehouse"

  rc=0
  FM_FAKE_AXI_STATUS="$(parked_axi_status_toon fm/task-x1 "$head")" \
  FM_FAKE_NM_ABORT_LOG="$abort_log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "abort-then-reap-then-remove-order: teardown should still succeed"
  kill -0 "$pid" 2>/dev/null && { kill -KILL "$pid" 2>/dev/null || true; }

  assert_present "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the destructive worktree return was never invoked"
  assert_grep "abort-already-happened" "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the run was not yet aborted when the worktree return ran"
  assert_grep "reap-already-happened" "$case_dir/order.log" \
    "abort-then-reap-then-remove-order: the leaked process was not yet reaped when the worktree return ran"
  pass "the run abort and the leaked-process reap both complete before the destructive worktree return"
}

test_done_claim_requires_delivery_artifact() {
  local case_dir rc wt_head

  # (1) ship + local-only, work already landed on main: teardown would allow,
  # but a standing bare done: claim carries no artifact and must refuse.
  case_dir=$(make_case done-bare-local)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "landed work"
  wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
  printf 'done: finished\n' > "$case_dir/state/task-x1.status"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "bare local-only done: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "bare local-only done: no REFUSED line in stderr"
  grep -F 'ready in branch' "$case_dir/stderr" >/dev/null \
    || fail "bare local-only done: refusal did not name the branch marker"
  # The marker-bearing done: claim satisfies the gate.
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "marker-bearing local-only done: teardown should succeed"
  ! grep -q REFUSED "$case_dir/stderr" || fail "marker-bearing local-only done: printed a REFUSED line"

  # (2) ship + no-mistakes, HEAD reachable on origin: same refusal for a bare
  # done:, and a canonical PR URL satisfies it.
  case_dir=$(make_case done-bare-pr)
  write_meta "$case_dir" no-mistakes ship
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  printf 'done: all set\n' > "$case_dir/state/task-x1.status"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "bare PR-mode done: teardown should refuse"
  grep -F 'must carry the delivery PR URL' "$case_dir/stderr" >/dev/null \
    || fail "bare PR-mode done: refusal did not name the PR URL artifact"
  printf 'done: PR https://github.com/example/repo/pull/1 checks green\n' > "$case_dir/state/task-x1.status"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "PR-URL-bearing done: teardown should succeed"
  ! grep -q REFUSED "$case_dir/stderr" || fail "PR-URL-bearing done: printed a REFUSED line"

  # (3) scout: the report exists, the decision gate is satisfied, and a bare
  # done: still refuses - the report path is the scout delivery artifact.
  case_dir=$(make_case done-bare-scout)
  write_meta "$case_dir" '' scout
  printf 'decisions_reviewed=1\n' >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/data/task-x1"
  printf 'findings\n' > "$case_dir/data/task-x1/report.md"
  cat > "$case_dir/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then printf '0.2.4\n'; exit 0; fi
if [ "${1:-}" = update ] && [ "${2:-}" = --help ]; then
  printf 'usage: tasks-axi update <id> [flags]\n  --archive-body\n'
  exit 0
fi
if [ "${1:-}" = mv ] && [ "${2:-}" = --help ]; then
  printf 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>\n'
  exit 0
fi
if [ "${1:-}" = hold ] && [ "${2:-}" = --help ]; then
  printf 'usage: tasks-axi hold <id> --kind captain\n'
  exit 0
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/tasks-axi"
  printf 'done: investigation wrapped\n' > "$case_dir/state/task-x1.status"
  set +e
  FM_DATA_OVERRIDE="$case_dir/data" run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "bare scout done: teardown should refuse"
  grep -F 'must name its report path' "$case_dir/stderr" >/dev/null \
    || fail "bare scout done: refusal did not name the report path artifact"

  # (4) --force remains the explicit discard escape hatch: the same bare done:
  # does not block it.
  case_dir=$(make_case done-bare-force)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "unpushed work"
  printf 'done: finished\n' > "$case_dir/state/task-x1.status"
  set +e
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "--force should still discard a bare done: claim"
  pass "teardown refuses a standing done: claim that carries no delivery artifact"
}

test_no_mistakes_mirror_requires_real_remote
test_stop_time_changes_refuse_before_completion
test_local_only_fork_remote_allows
test_done_claim_requires_delivery_artifact
test_teardown_closes_the_backlog_item_itself
test_teardown_manual_backend_leaves_the_backlog_to_the_operator
test_local_only_truly_unpushed_refuses
test_local_only_merged_to_local_main_allows
test_no_mistakes_origin_remote_allows
test_no_mistakes_truly_unpushed_refuses
test_local_only_force_overrides_unpushed
test_force_requires_recorded_captain_words
test_teardown_missing_busy_sidecar_completes
test_herdr_teardown_clears_escalation_marker
test_herdr_flat_teardown_refuses_orphaning_records_then_retry_completes
test_herdr_flat_teardown_refuses_records_on_unparseable_presence
test_herdr_flat_teardown_preflight_refuses_before_changes
test_forced_secondmate_herdr_child_preflight_refuses_before_changes
test_forced_secondmate_herdr_child_retains_records_when_close_unconfirmed
test_forced_teardown_retains_nested_secondmate_home_when_grandchild_close_unconfirmed
test_remote_secondmate_teardown_succeeds_with_only_foreign_pending_replies
test_herdr_projection_teardown_retires_journal_only_after_confirmed_close
test_herdr_projection_teardown_retains_journal_when_close_unconfirmed
test_squash_merged_branch_deleted_allows
test_squash_merged_pr_allows_when_head_ancestor_of_pr_head
test_no_pr_recorded_discovers_merged_pr_by_branch_allows
test_squash_merged_pr_allows_replayed_unpushed_patch
test_hidden_untracked_work_refuses
test_patch_id_proof_preserves_whitespace
test_unavailable_containment_proofs_are_named
test_merged_pr_with_later_local_commit_refuses
test_pr_check_does_not_refresh_stale_pr_head
test_pr_check_records_remote_head_when_local_lags
test_content_in_default_fallback_allows
test_no_pr_landed_close_records_landed_note
test_content_fallback_refreshes_stale_origin_ref
test_dirty_worktree_refuses
test_gh_error_and_content_absent_refuses
test_stale_index_lock_cleared_and_teardown_succeeds
test_holderless_index_lock_age young-index-lock 946684803 08
test_holderless_index_lock_age future-index-lock 946681200 8
test_live_index_lock_is_never_removed_and_teardown_refuses
test_lsof_error_never_clears_index_lock
test_stale_index_lock_cleanup_rechecks_dirty_worktree
test_non_linked_index_lock_path_is_checked_from_worktree
test_index_lock_mtime_read_failure_refuses
test_transient_index_lock_clears_after_first_attempt_and_retry_succeeds
test_persistent_index_lock_exhausts_retries_and_refuses_loudly
test_empty_retry_wait_uses_default_without_aborting
test_fractional_legacy_retry_wait_refuses_without_arithmetic_error
test_parked_own_run_is_aborted_before_teardown
test_parked_own_run_concludes_on_passed_with_override_after_abort
test_parked_own_run_concludes_on_passed_with_skips_after_abort
test_parked_own_run_refuses_when_abort_is_unconfirmed
test_mismatched_run_after_abort_refuses_unconfirmed
test_empty_status_after_abort_refuses_unconfirmed
test_not_found_status_after_abort_confirms_completion
test_another_branchs_parked_run_is_never_touched
test_own_autonomous_run_is_left_alone
test_leaked_worktree_process_is_reaped
test_leaked_tasktmp_process_is_reaped
test_hermes_owner_marker_reaps_detached_tree_only
test_hermes_inconsistent_owner_marker_refuses_without_signaling
test_hermes_orphaned_descendant_is_force_killed
test_hermes_task_without_owner_token_falls_back_to_cwd_reap
test_hermes_missing_profile_registry_falls_back_to_cwd_reap
test_non_hermes_descendant_outside_worktree_is_left_alone
test_task_browser_sessions_are_stopped
test_unowned_browser_sessions_are_left_running
test_browser_session_stop_failure_does_not_block_teardown
test_hermes_legacy_state_token_without_meta_falls_back_to_cwd_reap
test_defunct_survivor_does_not_block_teardown
test_lsof_absent_hermes_still_reaps_tmux_process_group
test_hermes_without_jq_falls_back_instead_of_refusing
test_hermes_descendant_closure_starts_only_at_token_roots
test_hermes_marker_scan_without_proc_reaps_token_tree
test_hermes_marker_scan_tries_every_environment_ps_form
test_hermes_defunct_descendant_converges_without_ps_state_column
test_unprovable_live_identity_refuses_instead_of_dropping
test_hermes_marker_scan_falls_through_unreadable_proc
test_lsof_absent_reaps_tmux_process_group
test_lsof_error_refuses_before_removal
test_reused_pid_identity_is_not_force_killed
test_exec_changed_process_is_still_reaped
test_process_spawned_during_grace_is_reaped_on_later_pass
test_persistent_scan_refuses_after_bounded_retries
test_process_exit_during_identity_lookup_does_not_refuse
test_run_abort_precedes_process_reap_precedes_worktree_removal

test_turnend_registry_cleanup_uses_persisted_owner() {
  local case_dir persisted_grok persisted_kimi wrong_grok wrong_kimi token
  case_dir=$(make_case turnend-registry-owner)
  persisted_grok="$case_dir/persisted-grok"
  persisted_kimi="$case_dir/persisted-kimi"
  wrong_grok="$case_dir/wrong-grok"
  wrong_kimi="$case_dir/wrong-kimi"
  token=fm.aaaaaaaaaaaa
  write_meta "$case_dir" local-only ship
  printf 'grok_turnend_dir=%s\n' "$persisted_grok" >> "$case_dir/state/task-x1.meta"
  printf 'kimi_turnend_dir=%s\n' "$persisted_kimi" >> "$case_dir/state/task-x1.meta"
  mkdir -p "$persisted_grok" "$persisted_kimi" "$wrong_grok/hooks/fm-turn-end.d" "$wrong_kimi/.kimi-code/fm-turn-end.d"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.grok-turnend-token"
  printf '%s\n' "$token" > "$case_dir/state/task-x1.kimi-turnend-token"
  : > "$persisted_grok/$token"
  : > "$persisted_kimi/$token"
  GROK_HOME="$wrong_grok" HOME="$wrong_kimi" run_teardown "$case_dir" --force >/dev/null || fail "teardown failed in persisted registry ownership regression"
  assert_absent "$persisted_grok/$token" "grok teardown did not remove persisted registry token"
  assert_absent "$persisted_kimi/$token" "kimi teardown did not remove persisted registry token"
  assert_absent "$wrong_grok/hooks/fm-turn-end.d/$token" "grok teardown touched wrong environment registry"
  assert_absent "$wrong_kimi/.kimi-code/fm-turn-end.d/$token" "kimi teardown touched wrong environment registry"
}

test_turnend_registry_cleanup_uses_persisted_owner

# A park record belongs to the task's volatile state and must not outlive a
# teardown that removes the task's other records.
test_teardown_removes_control_park_record() {
  local case_dir
  case_dir=$(make_case control-park-cleanup)
  write_meta "$case_dir" local-only ship
  printf 'parked_at=1 outcome=stopped\n' > "$case_dir/state/task-x1.control-parked"
  run_teardown "$case_dir" --force >/dev/null || fail "teardown failed in control-park cleanup regression"
  assert_absent "$case_dir/state/task-x1.control-parked" "teardown kept the task's control-park record"
  pass "teardown removes the task's control-park record"
}

test_teardown_removes_control_park_record

# The PR-poll sidecar cleanup that teardown shares with bin/fm-landing.sh lives
# in bin/fm-pr-lib.sh; an ordinary task must still lose exactly its own sidecars
# and still refuse (preserving the task) when one of them is not an ordinary file.
test_ordinary_teardown_still_retires_its_own_poll_and_refuses_an_unsafe_one() {
  local case_dir rc poll_template=$ROOT/bin/fm-pr-poll.sh
  case_dir=$(make_case poll-cleanup)
  write_meta "$case_dir" no-mistakes ship
  append_pr_meta_url "$case_dir"
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  (
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_poll_prepare "$case_dir/state" task-x1 github https://github.com/example/repo/pull/7 github.com example/repo 7 "$poll_template" \
      && fm_pr_poll_publish_prepared
  ) || fail "poll-cleanup: could not arm the task's merge poll"
  mv "$case_dir/state/task-x1.pr-poll" "$case_dir/pr-poll.real"
  ln -s "$case_dir/pr-poll.real" "$case_dir/state/task-x1.pr-poll"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "poll-cleanup: teardown removed a task whose poll sidecar was a symlink"
  grep -q 'REFUSED: unsafe task PR-check artifact' "$case_dir/stderr" \
    || fail "poll-cleanup: the unsafe sidecar was not refused by name"
  assert_present "$case_dir/state/task-x1.meta" "poll-cleanup: a refused teardown dropped the task record"
  rm -f "$case_dir/state/task-x1.pr-poll"
  mv "$case_dir/pr-poll.real" "$case_dir/state/task-x1.pr-poll"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "poll-cleanup: teardown should succeed once the sidecar is ordinary"
  assert_absent "$case_dir/state/task-x1.check.sh" "poll-cleanup: the task's merge check survived teardown"
  assert_absent "$case_dir/state/task-x1.pr-poll" "poll-cleanup: the task's poll sidecar survived teardown"
  assert_absent "$case_dir/state/task-x1.pr-poll-registration" "poll-cleanup: the task's poll registration survived teardown"
  assert_absent "$case_dir/state/task-x1.meta" "poll-cleanup: the task record survived teardown"
  pass "AC4: ordinary teardown still retires its own PR poll and refuses an unsafe sidecar"
}

# A remote second mate may release a finished worker at PR-ready (its branch is
# on the remote, its PR still open) because main owns landing: the mate's
# teardown touches only its own home, and main's landing record keeps tracking
# the PR until the forge merges it.
test_second_mate_pr_ready_teardown_leaves_main_tracking_the_pr() {
  local case_dir main fakebin rc url=https://github.com/example/repo/pull/7 id out
  case_dir=$(make_case landing-owner)
  write_meta "$case_dir" no-mistakes ship
  append_pr_meta_url "$case_dir"
  wt_commit "$case_dir" "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  main="$case_dir/main"
  fakebin="$main/fakebin"
  mkdir -p "$main/data" "$main/state" "$main/config" "$fakebin"
  printf -- '- ios - iOS delivery (host: remote-mac; root: %s; home: %s/remote; scope: iOS work; projects: repo; added 2026-08-02)\n' \
    "$ROOT" "$main" > "$main/data/secondmates.md"
  printf '#!/usr/bin/env bash\ncat "%s/forge"\n' "$main" > "$fakebin/gh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/send"
  chmod +x "$fakebin/gh" "$fakebin/send"
  printf 'OPEN\n' > "$main/forge"
  landing_run() {
    FM_HOME="$main" FM_ROOT_OVERRIDE="$ROOT" FM_LANDING_SEND_BIN="$fakebin/send" \
      FM_LANDING_FLEET_SYNC_BIN="$fakebin/send" PATH="$fakebin:$PATH" "$ROOT/bin/fm-landing.sh" "$@"
  }
  IFS= read -r id < <(landing_run register ios "$url" | sed -n 's/^landing: //p')
  [ -n "$id" ] || fail "landing-owner: main did not file a landing record for the PR-ready report"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "landing-owner: the mate's teardown at PR-ready should succeed with the PR still open"
  assert_absent "$case_dir/state/task-x1.meta" "landing-owner: the mate's worker record survived its teardown"
  bash -c '. "$1/bin/fm-pr-lib.sh" && fm_pr_poll_artifacts_valid "$2" "$3" "$1/bin/fm-pr-poll.sh"' _ "$ROOT" "$main/state" "$id" \
    || fail "landing-owner: main lost its merge poll when the mate released the worker"
  [ -z "$(landing_run sweep)" ] || fail "landing-owner: an open PR was settled early"

  printf 'MERGED\n' > "$main/forge"
  out=$(landing_run sweep)
  case "$out" in *"landing-merged: $id"*) ;; *) fail "landing-owner: main did not settle the merge it tracked: $out" ;; esac
  assert_absent "$main/state/$id.meta" "landing-owner: the settled landing record survived"
  pass "AC2: a mate tears down its worker at PR-ready and main still tracks the PR to merge"
}


# --close-window is the guarded idle-window clear a deferred or abandoned
# captain call uses: every ordinary safety gate still runs, but the script stops
# after the endpoint close and keeps the worktree, branch, task record, and
# backlog row. These two cases pin both sides of that boundary.
test_close_window_closes_endpoint_and_keeps_records() {
  local case_dir rc
  case_dir=$(make_case close-window-allowed)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"

  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" --close-window > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 0 "$rc" "close-window: a landed, clean task should clear its window: $(cat "$case_dir/stderr")"
  assert_grep "close-window task-x1 complete" "$case_dir/stdout" "close-window: no completion line"
  assert_grep "worktree, branch, task record, and backlog row kept" "$case_dir/stdout" \
    "close-window: the completion line did not name what was kept"
  assert_present "$case_dir/state/task-x1.meta" "close-window: the task record was removed"
  assert_present "$case_dir/wt/feature.txt" "close-window: the worktree was removed"
  git -C "$case_dir/wt" rev-parse --verify refs/heads/fm/task-x1 >/dev/null 2>&1 \
    || fail "close-window: the task branch was deleted"
  grep -q 'kill-window' "$case_dir/tmux.log" \
    || fail "close-window: the endpoint was never closed"
  grep -F 'fm-task-x1' "$case_dir/tmux.log" >/dev/null \
    || fail "close-window: the endpoint close did not name the task's window"
  pass "--close-window closes the endpoint and keeps the worktree, branch, record, and row"
}

# The deferral mode skips the landed/dirty gate because it only stops an idle
# worker, and it refuses a worker that is provably mid-turn.
test_close_window_idle_allows_unlanded_and_refuses_busy() {
  local case_dir rc
  case_dir=$(make_case close-window-idle)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' "unlanded scratch" > "$case_dir/wt/scratch.txt"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"

  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" --close-window-idle > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "close-window-idle: unlanded work must not block an idle close: $(cat "$case_dir/stderr")"
  assert_grep "close-window task-x1 complete" "$case_dir/stdout" "close-window-idle: no completion line"
  assert_present "$case_dir/state/task-x1.meta" "close-window-idle: the task record was removed"
  assert_present "$case_dir/wt/scratch.txt" "close-window-idle: unlanded work was discarded"
  grep -q 'kill-window' "$case_dir/tmux.log" \
    || fail "close-window-idle: the endpoint was never closed"

  printf 'harness=claude\n' >> "$case_dir/state/task-x1.meta"
  printf 'gen-idle-1\n' > "$case_dir/state/task-x1.busy-gen"
  printf 'v1 gen=gen-idle-1 seq=1 state=busy source=claude-hook event=agent_start ts=1\n' \
    > "$case_dir/state/task-x1.busy-state"
  : > "$case_dir/tmux.log"
  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" --close-window-idle > "$case_dir/busy.out" 2> "$case_dir/busy.err"
  rc=$?
  set -e
  expect_code 1 "$rc" "close-window-idle: a mid-turn worker must refuse the close"
  assert_grep "mid-turn" "$case_dir/busy.err" "close-window-idle: the refusal did not name the mid-turn worker"
  assert_present "$case_dir/state/task-x1.meta" "close-window-idle: the busy refusal dropped the task record"
  if grep -q 'kill-window' "$case_dir/tmux.log" 2>/dev/null; then
    fail "close-window-idle: a mid-turn worker's pane was closed"
  fi
  pass "--close-window-idle clears an idle window over unlanded work and refuses a mid-turn worker"
}

test_close_window_refuses_unlanded_work() {
  local case_dir rc
  case_dir=$(make_case close-window-unlanded)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' "unlanded scratch" > "$case_dir/wt/scratch.txt"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"

  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" --close-window > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e

  expect_code 1 "$rc" "close-window: unlanded work must refuse the window clear"
  assert_grep REFUSED "$case_dir/stderr" "close-window: no REFUSED line in stderr"
  assert_grep "uncommitted changes" "$case_dir/stderr" "close-window: refusal did not cite uncommitted changes"
  assert_present "$case_dir/state/task-x1.meta" "close-window: refusal dropped the task record"
  assert_present "$case_dir/wt/scratch.txt" "close-window: refusal discarded unlanded work"
  if grep -q 'kill-window' "$case_dir/tmux.log" 2>/dev/null; then
    fail "close-window: the endpoint was closed despite unlanded work"
  fi
  pass "--close-window refuses and keeps everything when the worktree holds unlanded work"
}

teardown_test_mode() {  # <path>
  if [ "$(uname)" = Darwin ]; then
    stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

# Teardown archives worker harness session files and inbox messages under
# data/<id>/ with mode 0700 and verifies them before deleting the volatile
# copies, for ships and scouts, and never overwrites an earlier archive.
test_teardown_archives_sessions_and_inbox() {
  local case_dir rc found
  case_dir=$(make_case teardown-archive-ship)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/tasktmp/pi-sessions" \
    "$case_dir/tasktmp/sessions-20260101" "$case_dir/state/task-x1.inbox/handled"
  printf '{"session":"omp"}\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf '{"session":"pi"}\n' > "$case_dir/tasktmp/pi-sessions/p.jsonl"
  printf '{"session":"suffix"}\n' > "$case_dir/tasktmp/sessions-20260101/r.jsonl"
  printf 'omp same name\n' > "$case_dir/tasktmp/omp-sessions/same.jsonl"
  printf 'pi same name\n' > "$case_dir/tasktmp/pi-sessions/same.jsonl"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/s.jsonl" \
    "$case_dir/tasktmp/pi-sessions/p.jsonl" "$case_dir/tasktmp/sessions-20260101/r.jsonl" \
    "$case_dir/tasktmp/omp-sessions/same.jsonl" "$case_dir/tasktmp/pi-sessions/same.jsonl"
  printf 'steer correction\n' > "$case_dir/state/task-x1.inbox/001.msg"
  printf 'handled note\n' > "$case_dir/state/task-x1.inbox/handled/000.msg"

  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "teardown-archive-ship: plain teardown should succeed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl" "ship session archive missing omp session file"
  assert_present "$case_dir/data/task-x1/sessions/pi-sessions/p.jsonl" "ship session archive missing other harness session file"
  assert_present "$case_dir/data/task-x1/sessions/sessions-20260101/r.jsonl" "ship session archive missing sessions-* directory file"
  assert_equals 'omp same name' "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/same.jsonl")" \
    "same-named session file from one harness directory was overwritten by another"
  assert_equals 'pi same name' "$(cat "$case_dir/data/task-x1/sessions/pi-sessions/same.jsonl")" \
    "same-named session file from the second harness directory was not archived"
  assert_present "$case_dir/data/task-x1/inbox/001.msg" "ship inbox archive missing message"
  assert_present "$case_dir/data/task-x1/inbox/handled/000.msg" "ship inbox archive missing handled message"
  assert_equals '{"session":"omp"}' "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl")" \
    "ship session archive content mismatch"
  assert_equals 'steer correction' "$(cat "$case_dir/data/task-x1/inbox/001.msg")" \
    "ship inbox archive content mismatch"
  assert_absent "$case_dir/tasktmp" "ship teardown left tasktmp behind"
  assert_absent "$case_dir/state/task-x1.inbox" "ship teardown left the inbox behind"
  [ "$(teardown_test_mode "$case_dir/data/task-x1/sessions")" = 700 ] \
    || fail "ship session archive mode was not 0700"
  [ "$(teardown_test_mode "$case_dir/data/task-x1/sessions/omp-sessions")" = 700 ] \
    || fail "ship session archive subdirectory mode was not 0700"
  [ "$(teardown_test_mode "$case_dir/data/task-x1/inbox")" = 700 ] \
    || fail "ship inbox archive mode was not 0700"

  # Existing destination: never overwrite; timestamped suffix instead.
  case_dir=$(make_case teardown-archive-no-overwrite)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/data/task-x1/sessions" "$case_dir/data/task-x1/inbox" \
    "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'old session\n' > "$case_dir/data/task-x1/sessions/keep.jsonl"
  printf 'old inbox\n' > "$case_dir/data/task-x1/inbox/keep.msg"
  printf 'new session\n' > "$case_dir/tasktmp/omp-sessions/new.jsonl"
  printf 'new inbox\n' > "$case_dir/state/task-x1.inbox/new.msg"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/new.jsonl"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "teardown-archive-no-overwrite: teardown should succeed: $(cat "$case_dir/stderr")"
  assert_equals 'old session' "$(cat "$case_dir/data/task-x1/sessions/keep.jsonl")" \
    "existing session archive was overwritten"
  assert_equals 'old inbox' "$(cat "$case_dir/data/task-x1/inbox/keep.msg")" \
    "existing inbox archive was overwritten"
  found=$(find "$case_dir/data/task-x1" -mindepth 3 -maxdepth 3 -path '*/sessions.*/omp-sessions/new.jsonl' | head -1)
  assert_present "$found" "new session file did not land in a timestamped sessions sibling"
  found=$(find "$case_dir/data/task-x1" -mindepth 2 -maxdepth 2 -path '*/inbox.*/new.msg' | head -1)
  assert_present "$found" "new inbox message did not land in a timestamped inbox sibling"

  # Scouts preserve evidence too.
  case_dir=$(make_case teardown-archive-scout)
  write_meta "$case_dir" '' scout
  printf 'decisions_reviewed=1\n' >> "$case_dir/state/task-x1.meta"
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  mkdir -p "$case_dir/data/task-x1"
  printf 'findings\n' > "$case_dir/data/task-x1/report.md"
  printf 'done: report at data/task-x1/report.md\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'scout session\n' > "$case_dir/tasktmp/omp-sessions/scout.jsonl"
  printf 'scout msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/scout.jsonl"
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "teardown-archive-scout: plain scout teardown should succeed: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/data/task-x1/sessions/omp-sessions/scout.jsonl" "scout session archive missing"
  assert_present "$case_dir/data/task-x1/inbox/001.msg" "scout inbox archive missing"
  assert_absent "$case_dir/tasktmp" "scout teardown left tasktmp behind"
  assert_absent "$case_dir/state/task-x1.inbox" "scout teardown left the inbox behind"

  # A copy failure aborts before deleting either original.
  case_dir=$(make_case teardown-archive-copy-fail)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'keep session\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf 'keep msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/s.jsonl"
  cat > "$case_dir/fakebin/cp" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$case_dir/fakebin/cp"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"
  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "teardown-archive-copy-fail: teardown succeeded despite a copy failure"
  assert_grep 'could not archive session directory' "$case_dir/stderr" \
    "teardown-archive-copy-fail: refusal did not name the copy failure"
  assert_present "$case_dir/tasktmp/omp-sessions/s.jsonl" "copy failure deleted the session original"
  assert_present "$case_dir/state/task-x1.inbox/001.msg" "copy failure deleted the inbox original"
  assert_present "$case_dir/state/task-x1.meta" "copy failure dropped the task record"
  assert_present "$case_dir/wt/.git" "copy failure returned the worktree"
  assert_absent "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl" "copy failure left an unverified session archive"
  if grep -q 'kill' "$case_dir/tmux.log"; then
    fail "copy failure closed the pane: $(cat "$case_dir/tmux.log")"
  fi

  # An unwritable archive destination aborts before the pane close, worktree
  # return, or record removal.
  if [ "$(id -u)" != 0 ]; then
    case_dir=$(make_case teardown-archive-unwritable)
    write_meta "$case_dir" local-only ship
    printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
    wt_commit "$case_dir" "landed work"
    git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
    printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
    : > "$case_dir/state/task-x1.turn-ended"
    touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
    mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox" "$case_dir/data/task-x1"
    printf 'keep session\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
    printf 'keep msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
    touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/s.jsonl"
    chmod 555 "$case_dir/data/task-x1"
    cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
    chmod +x "$case_dir/fakebin/tmux"
    cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_TREEHOUSE_LOG"
exit 0
SH
    chmod +x "$case_dir/fakebin/treehouse"
    : > "$case_dir/tmux.log"
    : > "$case_dir/treehouse.log"
    set +e
    FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" FM_FAKE_TREEHOUSE_LOG="$case_dir/treehouse.log" \
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
    rc=$?
    set -e
    chmod 755 "$case_dir/data/task-x1"
    [ "$rc" -ne 0 ] || fail "teardown-archive-unwritable: teardown succeeded despite an unwritable archive"
    assert_grep 'could not create session archive' "$case_dir/stderr" \
      "teardown-archive-unwritable: refusal did not name the archive failure"
    assert_present "$case_dir/tasktmp/omp-sessions/s.jsonl" "unwritable archive deleted the session original"
    assert_present "$case_dir/state/task-x1.inbox/001.msg" "unwritable archive deleted the inbox original"
    assert_present "$case_dir/state/task-x1.meta" "unwritable archive dropped the task record"
    assert_present "$case_dir/wt/.git" "unwritable archive returned the worktree"
    if grep -q 'kill' "$case_dir/tmux.log"; then
      fail "unwritable archive closed the pane: $(cat "$case_dir/tmux.log")"
    fi
    [ ! -s "$case_dir/treehouse.log" ] || fail "unwritable archive returned the worktree: $(cat "$case_dir/treehouse.log")"
  fi
  pass "teardown archives and verifies session files and inbox before deleting, for ships and scouts"
}

# Writes that land after the first evidence snapshot (here, while the pane is
# being closed) still reach the archive before the originals are deleted; if
# that final sync fails, the originals are left in place and teardown completes.
test_teardown_archives_writes_after_first_snapshot() {
  local case_dir rc kept_tmp kept_inbox
  case_dir=$(make_case teardown-archive-late-writes)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'turn one\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf 'first msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/s.jsonl"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  kill-*)
    [ -z "${FM_FAKE_LOCK_ARCHIVE:-}" ] || chmod 500 "$FM_FAKE_LOCK_ARCHIVE"
    printf 'flushed on close\n' >> "$FM_FAKE_TASKTMP/omp-sessions/s.jsonl"
    printf 'late turn\n' > "$FM_FAKE_TASKTMP/omp-sessions/late.jsonl"
    printf 'late msg\n' > "$FM_FAKE_INBOX/002.msg"
    ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  set +e
  FM_FAKE_TASKTMP="$case_dir/tasktmp" FM_FAKE_INBOX="$case_dir/state/task-x1.inbox" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "teardown-archive-late-writes: teardown should succeed: $(cat "$case_dir/stderr")"
  assert_equals "$(printf 'turn one\nflushed on close')" \
    "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl")" \
    "a session write after the first snapshot was not archived"
  assert_equals 'late turn' "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/late.jsonl")" \
    "a session file created after the first snapshot was not archived"
  assert_equals 'late msg' "$(cat "$case_dir/data/task-x1/inbox/002.msg")" \
    "an inbox message delivered after the first snapshot was not archived"
  [ -z "$(find "$case_dir/data/task-x1" -mindepth 1 -maxdepth 1 -name 'sessions.*')" ] \
    || fail "the final sync opened a second session archive"
  assert_absent "$case_dir/tasktmp" "late-writes teardown left tasktmp behind"
  assert_absent "$case_dir/state/task-x1.inbox" "late-writes teardown left the inbox behind"

  # A --force teardown of a worker still appending to its session file while
  # the first snapshot is copied neither aborts nor loses the appended bytes.
  case_dir=$(make_case teardown-archive-live-append)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'turn one\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf 'first msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  {
    printf '#!/usr/bin/env bash\n'
    printf '%q "$@" || exit $?\n' "$(command -v cp)"
    cat <<'SH'
case "$*" in
  *omp-sessions/.*)
    if [ ! -e "$FM_FAKE_APPEND_ONCE" ]; then
      : > "$FM_FAKE_APPEND_ONCE"
      printf 'streamed after copy\n' >> "$FM_FAKE_TASKTMP/omp-sessions/s.jsonl"
    fi
    ;;
esac
exit 0
SH
  } > "$case_dir/fakebin/cp"
  chmod +x "$case_dir/fakebin/cp"
  set +e
  FM_FAKE_TASKTMP="$case_dir/tasktmp" FM_FAKE_APPEND_ONCE="$case_dir/appended" \
    run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "teardown-archive-live-append: a live append during the first snapshot must not abort --force: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/appended" "teardown-archive-live-append: the fake worker append never ran"
  assert_equals "$(printf 'turn one\nstreamed after copy')" \
    "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl")" \
    "bytes appended during the first snapshot were not archived"
  [ -z "$(find "$case_dir/data/task-x1" -mindepth 1 -maxdepth 1 -name 'sessions.*')" ] \
    || fail "the live-append teardown opened a second session archive"
  assert_absent "$case_dir/tasktmp" "live-append teardown left tasktmp behind"

  [ "$(id -u)" != 0 ] || { pass "teardown archives session and inbox writes made after the first snapshot"; return 0; }
  case_dir=$(make_case teardown-archive-late-sync-fail)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'turn one\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf 'first msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/s.jsonl"
  cp "$TMP_ROOT/teardown-archive-late-writes/fakebin/tmux" "$case_dir/fakebin/tmux"
  set +e
  FM_FAKE_TASKTMP="$case_dir/tasktmp" FM_FAKE_INBOX="$case_dir/state/task-x1.inbox" \
    FM_FAKE_LOCK_ARCHIVE="$case_dir/data/task-x1/sessions/omp-sessions" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  chmod 700 "$case_dir/data/task-x1/sessions/omp-sessions"
  expect_code 0 "$rc" "teardown-archive-late-sync-fail: teardown should finish despite a failed final sync: $(cat "$case_dir/stderr")"
  assert_grep 'WARNING: final evidence archive' "$case_dir/stderr" \
    "teardown-archive-late-sync-fail: no warning named the failed final sync"
  kept_tmp=$(find "$case_dir" -mindepth 1 -maxdepth 1 -name 'tasktmp.unarchived-*' | head -1)
  kept_inbox=$(find "$case_dir/state" -mindepth 1 -maxdepth 1 -name 'task-x1.inbox.unarchived-*' | head -1)
  [ -n "$kept_tmp" ] || fail "a failed final sync did not keep tasktmp under an unarchived name"
  [ -n "$kept_inbox" ] || fail "a failed final sync did not keep the inbox under an unarchived name"
  assert_grep "tasktmp=$kept_tmp inbox=$kept_inbox; archive: sessions=$case_dir/data/task-x1/sessions inbox=$case_dir/data/task-x1/inbox" \
    "$case_dir/stderr" "teardown-archive-late-sync-fail: warning did not name the kept originals and archive paths"
  assert_absent "$case_dir/tasktmp" "a failed final sync left tasktmp where a same-id spawn would reuse it"
  assert_absent "$case_dir/state/task-x1.inbox" "a failed final sync left the inbox where a same-id spawn would reuse it"
  assert_equals 'late turn' "$(cat "$kept_tmp/omp-sessions/late.jsonl")" \
    "a failed final sync lost the unarchived session file"
  assert_equals 'late msg' "$(cat "$kept_inbox/002.msg")" "a failed final sync lost the unarchived inbox message"
  assert_absent "$case_dir/state/task-x1.meta" "a failed final sync stopped the rest of teardown"
  pass "teardown archives session and inbox writes made after the first snapshot"
}

# A secondmate's supervision pane is routinely busy and its retirement has its
# own checks, so plain teardown of a secondmate is not refused by the busy-pane
# or session-activity check that guards crew tasks.
test_secondmate_teardown_skips_post_terminal_activity_refusal() {
  local case_dir home rc
  case_dir=$(make_case secondmate-activity-exempt)
  home="$case_dir/secondmate-home"
  mkdir -p "$home" "$case_dir/data"
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=secondmate" \
    "mode=local-only" \
    "harness=claude" \
    "home=$home" \
    "tasktmp=$case_dir/tasktmp"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '%s\n' task-x1 > "$home/.fm-secondmate-home"
  printf '%s\n' \
    "- task-x1 - Pilot (home: $home; scope: pilot work; projects: none; added 2026-08-01)" \
    > "$case_dir/data/secondmates.md"
  printf 'done: retired\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  printf 'gen-busy-1\n' > "$case_dir/state/task-x1.busy-gen"
  printf 'v1 gen=gen-busy-1 seq=1 state=busy source=claude-hook event=agent_start ts=1\n' \
    > "$case_dir/state/task-x1.busy-state"
  mkdir -p "$case_dir/tasktmp/omp-sessions"
  printf 'supervising\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  touch -t 202601010005 "$case_dir/tasktmp/omp-sessions/s.jsonl"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "secondmate-activity-exempt: plain secondmate teardown must not be refused by the activity check: $(cat "$case_dir/stderr")"
  assert_no_grep 'REFUSED' "$case_dir/stderr" "secondmate-activity-exempt: plain secondmate teardown printed a refusal"
  assert_equals 'supervising' "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl")" \
    "secondmate-activity-exempt: secondmate session file was not archived"
  assert_absent "$case_dir/state/task-x1.meta" "secondmate-activity-exempt: teardown kept the record"
  pass "plain secondmate teardown is not refused by the busy or session-activity check"
}

# Plain teardown refuses when a worker session file or the pane shows activity
# after the terminal status boundary; --force archives first and then proceeds.
test_teardown_refuses_post_terminal_activity_and_force_archives() {
  local case_dir rc session
  case_dir=$(make_case teardown-activity-refusal)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  session="$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf 'late session work\n' > "$session"
  printf 'late msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  touch -t 202601010005 "$session"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != display-message ] || exit 0
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"

  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "teardown-activity-refusal: plain teardown should refuse post-terminal session activity"
  assert_grep 'REFUSED' "$case_dir/stderr" "post-terminal refusal did not print REFUSED"
  assert_grep 'session file' "$case_dir/stderr" "post-terminal refusal did not name the session file activity"
  assert_grep 'after its terminal status' "$case_dir/stderr" \
    "post-terminal refusal did not say the activity came after the terminal status"
  assert_present "$case_dir/state/task-x1.meta" "post-terminal refusal dropped the task record"
  assert_present "$case_dir/wt" "post-terminal refusal removed the worktree"
  assert_present "$session" "post-terminal refusal removed the session file"
  assert_present "$case_dir/state/task-x1.inbox/001.msg" "post-terminal refusal removed the inbox"
  assert_absent "$case_dir/data/task-x1/sessions" "post-terminal refusal archived sessions instead of leaving everything intact"
  [ ! -s "$case_dir/tmux.log" ] || fail "post-terminal refusal touched the pane: $(cat "$case_dir/tmux.log")"

  set +e
  run_teardown "$case_dir" --force > "$case_dir/force.out" 2> "$case_dir/force.err"
  rc=$?
  set -e
  expect_code 0 "$rc" "--force should archive post-terminal evidence and proceed: $(cat "$case_dir/force.err")"
  assert_present "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl" "--force did not archive the session file first"
  assert_present "$case_dir/data/task-x1/inbox/001.msg" "--force did not archive the inbox first"
  assert_equals 'late session work' "$(cat "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl")" \
    "--force archived wrong session content"
  assert_absent "$case_dir/tasktmp" "--force left tasktmp behind"
  assert_absent "$case_dir/state/task-x1.inbox" "--force left the inbox behind"

  # A provably busy pane refuses plain teardown the same way.
  case_dir=$(make_case teardown-busy-refusal)
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  printf 'harness=claude\n' >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  printf 'gen-busy-1\n' > "$case_dir/state/task-x1.busy-gen"
  printf 'v1 gen=gen-busy-1 seq=1 state=busy source=claude-hook event=agent_start ts=1\n' \
    > "$case_dir/state/task-x1.busy-state"
  mkdir -p "$case_dir/tasktmp/omp-sessions" "$case_dir/state/task-x1.inbox"
  printf 'session\n' > "$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf 'msg\n' > "$case_dir/state/task-x1.inbox/001.msg"
  touch -t 202512312355 "$case_dir/tasktmp/omp-sessions/s.jsonl"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != display-message ] || exit "${FM_FAKE_TMUX_PANE_RC:-0}"
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CLOSE_LOG"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux"
  : > "$case_dir/tmux.log"
  set +e
  FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "teardown-busy-refusal: a busy pane must refuse plain teardown"
  assert_grep 'REFUSED' "$case_dir/stderr" "busy refusal did not print REFUSED"
  assert_grep 'busy' "$case_dir/stderr" "busy refusal did not name the busy pane activity"
  assert_present "$case_dir/state/task-x1.meta" "busy refusal dropped the task record"
  assert_present "$case_dir/tasktmp/omp-sessions/s.jsonl" "busy refusal removed the session file"
  assert_present "$case_dir/state/task-x1.inbox/001.msg" "busy refusal removed the inbox"
  assert_absent "$case_dir/data/task-x1/sessions" "busy refusal archived sessions instead of leaving everything intact"
  [ ! -s "$case_dir/tmux.log" ] || fail "busy refusal touched the pane: $(cat "$case_dir/tmux.log")"

  # A stale busy record for a pane that no longer exists is not activity.
  set +e
  FM_FAKE_TMUX_PANE_RC=1 FM_FAKE_TMUX_CLOSE_LOG="$case_dir/tmux.log" \
    run_teardown "$case_dir" > "$case_dir/gone.out" 2> "$case_dir/gone.err"
  rc=$?
  set -e
  expect_code 0 "$rc" "teardown-busy-refusal: a gone pane's stale busy record must not refuse plain teardown: $(cat "$case_dir/gone.err")"
  assert_present "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl" "gone-pane teardown did not archive the session file"
  assert_absent "$case_dir/state/task-x1.meta" "gone-pane teardown kept the task record"
  pass "teardown refuses post-terminal session or pane activity, and --force archives first then proceeds"
}

# Build a landed local-only ship case with a terminal boundary at
# 2026-01-01 00:00 local time and an empty omp-sessions directory.
make_finished_omp_activity_case() {  # <case-name> -> echoes case dir
  local case_dir
  case_dir=$(make_case "$1")
  write_meta "$case_dir" local-only ship
  printf 'tasktmp=%s\n' "$case_dir/tasktmp" >> "$case_dir/state/task-x1.meta"
  wt_commit "$case_dir" "landed work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf 'done: ready in branch fm/task-x1\n' > "$case_dir/state/task-x1.status"
  : > "$case_dir/state/task-x1.turn-ended"
  touch -t 202601010000 "$case_dir/state/task-x1.status" "$case_dir/state/task-x1.turn-ended"
  mkdir -p "$case_dir/tasktmp/omp-sessions"
  printf '%s\n' "$case_dir"
}

# Write an OMP JSONL session with pre-boundary entries followed by one raw line,
# then set its mtime after the boundary.
write_omp_session_with_after() {  # <case-dir> <after-line> -> echoes session path
  local case_dir=$1 after=$2 session
  session="$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf '%s\n%s\n%s\n' \
    '{"type":"session","version":3,"id":"test","timestamp":"2025-12-30T00:00:00.000Z"}' \
    '{"type":"message","id":"pre","timestamp":"2025-12-30T00:00:01.000Z","message":{"role":"assistant","content":[]}}' \
    "$after" > "$session"
  touch -t 202601010005 "$session"
  printf '%s\n' "$session"
}

assert_omp_bookkeeping_teardown_succeeds() {  # <case-name> <label> <after-line>
  local case_dir session rc
  case_dir=$(make_finished_omp_activity_case "$1")
  session=$(write_omp_session_with_after "$case_dir" "$3")
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 0 "$rc" "$2: plain teardown should proceed after bookkeeping-only entries: $(cat "$case_dir/stderr")"
  assert_present "$case_dir/data/task-x1/sessions/omp-sessions/s.jsonl" "$2: teardown did not archive the session file"
  assert_absent "$case_dir/tasktmp" "$2: teardown left tasktmp behind"
  assert_absent "$case_dir/state/task-x1.meta" "$2: teardown kept the task record"
}

assert_omp_post_boundary_refusal() {  # <case-dir> <session-file> <label>
  local case_dir=$1 session=$2 label=$3 rc
  set +e
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr"
  rc=$?
  set -e
  expect_code 1 "$rc" "$label: teardown should refuse post-boundary activity"
  assert_grep 'REFUSED' "$case_dir/stderr" "$label: refusal did not print REFUSED"
  assert_grep "$session" "$case_dir/stderr" "$label: refusal did not name the session file"
  assert_grep 'after its terminal status' "$case_dir/stderr" \
    "$label: refusal did not say the activity came after the terminal status"
  assert_present "$case_dir/state/task-x1.meta" "$label: refusal dropped the task record"
  assert_present "$session" "$label: refusal removed the session file"
  assert_absent "$case_dir/data/task-x1/sessions" "$label: refusal archived sessions instead of leaving everything intact"
}

test_teardown_allows_omp_bookkeeping_after_boundary() {
  assert_omp_bookkeeping_teardown_succeeds teardown-omp-model-usage \
    "omp-model-usage" \
    '{"type":"model_usage","id":"usage1","parentId":"pre","timestamp":"2026-01-02T00:00:00.000Z","purpose":"recap"}'
  assert_omp_bookkeeping_teardown_succeeds teardown-omp-session-exit \
    "omp-session-exit" \
    '{"type":"custom","customType":"session_exit","id":"exit1","parentId":"pre","timestamp":"2026-01-02T00:00:00.000Z","data":{"reason":"dispose","kind":"normal"}}'
  assert_omp_bookkeeping_teardown_succeeds teardown-omp-todo-hud \
    "omp-todo-hud-state" \
    '{"type":"custom","customType":"todo_hud_state","id":"hud1","parentId":"pre","timestamp":"2026-01-02T00:00:00.000Z","data":{}}'
  pass "teardown proceeds when only known OMP bookkeeping entries follow the terminal boundary"
}

test_teardown_refuses_omp_activity_after_boundary() {
  local case_dir session
  local -a names after_lines labels
  names=(user assistant tool-result tool-start unknown-entry missing-timestamp)
  labels=("user message" "assistant message" "tool result" "tool start" "unknown entry type" "missing timestamp")
  after_lines=(
    '{"type":"message","id":"a1","timestamp":"2026-01-02T00:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"hello"}]}}'
    '{"type":"message","id":"a2","timestamp":"2026-01-02T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"working"}]}}'
    '{"type":"message","id":"a3","timestamp":"2026-01-02T00:00:00.000Z","message":{"role":"toolResult","toolCallId":"c1","content":[{"type":"text","text":"ok"}]}}'
    '{"type":"custom","customType":"tool_execution_start","timestamp":"2026-01-02T00:00:00.000Z","data":{"toolName":"bash"}}'
    '{"type":"unexpected_worker_entry","timestamp":"2026-01-02T00:00:00.000Z","data":{}}'
    '{"type":"model_usage","id":"no-timestamp"}'
  )
  local i
  for i in "${!names[@]}"; do
    case_dir=$(make_finished_omp_activity_case "teardown-omp-refuse-${names[$i]}")
    session=$(write_omp_session_with_after "$case_dir" "${after_lines[$i]}")
    assert_omp_post_boundary_refusal "$case_dir" "$session" "${labels[$i]}"
  done

  # An unparseable/truncated last line is never ignorable, even when the file
  # has valid entries before it.
  case_dir=$(make_finished_omp_activity_case teardown-omp-refuse-truncated)
  session="$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf '%s\n%s\n%s' \
    '{"type":"session","version":3,"id":"test","timestamp":"2025-12-30T00:00:00.000Z"}' \
    '{"type":"message","id":"pre","timestamp":"2025-12-30T00:00:01.000Z","message":{"role":"assistant","content":[]}}' \
    '{"type":"model_usage","timestamp":"2026-01-02T00:00:00.000Z"' > "$session"
  touch -t 202601010005 "$session"
  assert_omp_post_boundary_refusal "$case_dir" "$session" "truncated last line"

  # A non-OMP session format keeps the old mtime refusal even when its content
  # looks like OMP bookkeeping.
  case_dir=$(make_finished_omp_activity_case teardown-omp-refuse-non-omp)
  mkdir -p "$case_dir/tasktmp/pi-sessions"
  session="$case_dir/tasktmp/pi-sessions/p.jsonl"
  printf '%s\n%s\n%s\n' \
    '{"type":"session","version":3,"id":"test","timestamp":"2025-12-30T00:00:00.000Z"}' \
    '{"type":"message","id":"pre","timestamp":"2025-12-30T00:00:01.000Z","message":{"role":"assistant","content":[]}}' \
    '{"type":"model_usage","id":"usage1","timestamp":"2026-01-02T00:00:00.000Z"}' > "$session"
  touch -t 202601010005 "$session"
  assert_omp_post_boundary_refusal "$case_dir" "$session" "non-OMP session file"
  pass "teardown refuses messages, tool starts, unknown types, malformed lines, missing timestamps, and non-OMP sessions after the boundary"
}

test_teardown_refuses_activity_before_omp_bookkeeping() {
  local case_dir session nested
  # Main session: real activity, then bookkeeping.
  case_dir=$(make_finished_omp_activity_case teardown-omp-activity-then-bookkeeping)
  session="$case_dir/tasktmp/omp-sessions/s.jsonl"
  printf '%s\n%s\n%s\n%s\n' \
    '{"type":"session","version":3,"id":"test","timestamp":"2025-12-30T00:00:00.000Z"}' \
    '{"type":"message","id":"pre","timestamp":"2025-12-30T00:00:01.000Z","message":{"role":"assistant","content":[]}}' \
    '{"type":"message","id":"live","timestamp":"2026-01-02T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"still working"}]}}' \
    '{"type":"model_usage","id":"usage1","timestamp":"2026-01-02T00:01:00.000Z","purpose":"recap"}' > "$session"
  touch -t 202601010005 "$session"
  assert_omp_post_boundary_refusal "$case_dir" "$session" "activity before main-session bookkeeping"

  # Nested subagent session: main session is bookkeeping-only, the nested file
  # carries real activity followed by session_exit.
  case_dir=$(make_finished_omp_activity_case teardown-omp-nested-activity)
  session=$(write_omp_session_with_after "$case_dir" \
    '{"type":"model_usage","id":"usage1","timestamp":"2026-01-02T00:00:00.000Z","purpose":"recap"}')
  mkdir -p "$case_dir/tasktmp/omp-sessions/sess1"
  nested="$case_dir/tasktmp/omp-sessions/sess1/Reviewer.jsonl"
  printf '%s\n%s\n%s\n%s\n' \
    '{"type":"session","version":3,"id":"nested","timestamp":"2025-12-30T00:00:00.000Z"}' \
    '{"type":"message","id":"pre","timestamp":"2025-12-30T00:00:01.000Z","message":{"role":"assistant","content":[]}}' \
    '{"type":"message","id":"live","timestamp":"2026-01-02T00:00:00.000Z","message":{"role":"assistant","content":[{"type":"text","text":"still working"}]}}' \
    '{"type":"custom","customType":"session_exit","timestamp":"2026-01-02T00:01:00.000Z","data":{"reason":"dispose"}}' > "$nested"
  touch -t 202601010005 "$nested"
  assert_omp_post_boundary_refusal "$case_dir" "$nested" "activity before nested-session bookkeeping"
  pass "teardown still refuses real activity followed by OMP bookkeeping in main and nested session files"
}

test_ordinary_teardown_still_retires_its_own_poll_and_refuses_an_unsafe_one
test_second_mate_pr_ready_teardown_leaves_main_tracking_the_pr
test_close_window_closes_endpoint_and_keeps_records
test_close_window_refuses_unlanded_work
test_close_window_idle_allows_unlanded_and_refuses_busy
test_teardown_archives_sessions_and_inbox
test_teardown_archives_writes_after_first_snapshot
test_secondmate_teardown_skips_post_terminal_activity_refusal
test_teardown_refuses_post_terminal_activity_and_force_archives
test_teardown_allows_omp_bookkeeping_after_boundary
test_teardown_refuses_omp_activity_after_boundary
test_teardown_refuses_activity_before_omp_bookkeeping
