#!/usr/bin/env bash
# Per-working-copy pre-push guard for spawned firstmate workers.
#
# bin/fm-spawn.sh runs `install <worktree> <dir>` for every ship and scout
# working copy, placing <dir> under the task's temp root (/tmp/fm-<id>/). The
# worker's git reaches it through the agent-trailer strip layer
# (bin/fm-git-strip-ai-trailers.sh, state/<id>.git-hooks), which command-scope
# GIT_CONFIG_* environment on the launch command names as core.hooksPath and
# whose wrappers exec this dir's wrapper of the same name. The guard therefore
# binds the worker's process tree only: nothing is written to the repository's
# shared config or common hooks dir, sibling worktrees are byte-identical
# before and after install, and fm-teardown's tasktmp removal retires the
# hooks dir with the task.
#
# install <worktree> <dir> <state-dir> <task-id>
#   Records the worktree's canonical git common dir in <dir>/common-dir, the
#   home's state dir in <dir>/state-dir, and the task in <dir>/task-id, then
#   emits one wrapper for every known git hook name, each execing
#   `dispatch <dir> <name>`. A full wrapper set is required because an
#   effective core.hooksPath replaces the repository's whole hooks directory:
#   without pass-through wrappers, project hooks (pre-commit, commit-msg, ...)
#   would silently stop running inside the worker.
#
# dispatch <dir> <name> [git's hook args]
#   Runs as the hook itself. Two duties:
#   1. For pre-push, when the pushed repository's canonical git common dir
#      matches the recorded one, inspect every destination ref on stdin and
#      refuse main, master, and the pushed remote's resolved default branch
#      (refs/remotes/<remote>/HEAD, falling back to origin/HEAD and
#      init.defaultBranch). A refusal prints the rule and the deliberate
#      bypass. Every other ref is then checked for the three pushes that need
#      the captain's word (APPROVED PUSHES below). The common-dir match means the guard also holds for sibling
#      worktrees and the primary checkout of that same repository when a push
#      runs under the worker's environment, while unrelated repositories -
#      scratch repos, test fixtures, other clones - are never guarded.
#   2. Chain to the repository's OWN hook for <name>: the repo's configured
#      core.hooksPath (--local, which ignores this command-scope injection) or
#      the default <common-dir>/hooks location. Chaining preserves whatever
#      hooks the project already had instead of shadowing them.
#
# APPROVED PUSHES. Each is refused unless state/<task>.allow-<action> approves
# that action for exactly that ref:
#   rewrite    the ref exists on the remote and its remote commit is not an
#              ancestor of the pushed one: a force-push, a deletion, or a remote
#              commit this copy does not have, which cannot be proven kept.
#   bitbucket  any ref pushed to a bitbucket.org URL (or its altssh host).
#   branch     a branch the task did not create: neither fm/<task> nor a
#              push_branch= line in state/<task>.meta. Tags are not branches.
# Only bin/fm-push-approve.sh writes a marker, from the captain's recorded
# words; its header owns the marker format. One push can need several markers.
# A marker is used up when the push leaves this guard, after the repository's
# own hook accepted it, so a push that then fails on the network, or a
# --dry-run, has still used it. An approved push that creates a branch adds the
# push_branch= line, so the task's later pushes to its own branch need no new
# word. A guard installed without a task record, by a spawn older than these
# checks, applies rewrite and bitbucket with no approval path and skips branch;
# relaunching the task reinstalls it.
#
# This is an accident guard, not a security boundary: `git push --no-verify`
# or an explicit hooksPath/env override bypasses it by design. That bypass is
# the sanctioned escape for a deliberately captain-approved default-branch
# push; server-side rulesets remain the authoritative protection.
set -u

SELF_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SELF="$SELF_DIR/$(basename -- "${BASH_SOURCE[0]}")"

usage() {
  printf '%s\n' \
    'usage: fm-prepush-guard.sh install <worktree> <dir> <state-dir> <task-id>' \
    '       fm-prepush-guard.sh dispatch <dir> <hook-name> [args]' >&2
  exit 2
}

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

resolve_push_defaults() {  # <remote>
  local remote=$1 urls url default_ref default_branch resolved=''
  urls=$(git remote get-url --push --all "$remote" 2>/dev/null) || return 1
  [ -n "$urls" ] || return 1
  while IFS= read -r url; do
    [ -n "$url" ] || return 1
    default_ref=$(git ls-remote --symref "$url" HEAD 2>/dev/null) || return 1
    default_ref=$(printf '%s\n' "$default_ref" |
      awk '$1 == "ref:" && $3 == "HEAD" { print $2; exit }')
    case "$default_ref" in
      refs/heads/*) default_branch=${default_ref#refs/heads/} ;;
      *) return 1 ;;
    esac
    case " $resolved " in
      *" $default_branch "*) ;;
      *) resolved="$resolved $default_branch" ;;
    esac
  done <<EOF
$urls
EOF
  PUSH_DEFAULT_BRANCHES=$resolved
}

# Every hook name git may look up in hooksPath (githooks(5)), so the private
# dir can stand in for the repository's hooks dir without dropping any hook.
HOOK_NAMES=(
  applypatch-msg pre-applypatch post-applypatch
  pre-commit pre-merge-commit prepare-commit-msg commit-msg post-commit
  pre-rebase post-checkout post-merge pre-push
  pre-receive update proc-receive post-receive post-update
  reference-transaction push-to-checkout pre-auto-gc post-rewrite
  sendemail-validate fsmonitor-watchman
  p4-changelist p4-prepare-changelist p4-post-changelist p4-pre-submit
  post-index-change
)

write_record() {  # <dir> <name> <value>
  local path="$1/$2"
  if [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
    echo "error: pre-push guard $2 entry must be a regular file: $path" >&2
    return 1
  fi
  if [ -e "$path" ] && ! rm -f "$path"; then
    echo "error: pre-push guard could not replace $path" >&2
    return 1
  fi
  printf '%s\n' "$3" > "$path" || {
    echo "error: pre-push guard could not record the $2 in $1" >&2
    return 1
  }
}

cmd_install() {  # <worktree> <dir> <state-dir> <task-id>
  local wt=$1 dir=$2 state=$3 task=$4 common name self_q dir_q
  [ -d "$wt" ] || {
    echo "error: pre-push guard install worktree does not exist: $wt" >&2
    return 1
  }
  common=$(git -C "$wt" rev-parse --git-common-dir 2>/dev/null) || {
    echo "error: pre-push guard install target is not a git worktree: $wt" >&2
    return 1
  }
  case "$common" in
    /*) ;;
    *) common="$wt/$common" ;;
  esac
  common=$(cd "$common" 2>/dev/null && pwd -P) || {
    echo "error: pre-push guard could not canonicalize the git common dir for $wt" >&2
    return 1
  }
  state=$(cd "$state" 2>/dev/null && pwd -P) || {
    echo "error: pre-push guard state dir does not exist: $3" >&2
    return 1
  }
  [ -n "$task" ] || {
    echo "error: pre-push guard needs the task id" >&2
    return 1
  }
  if [ -L "$dir" ]; then
    echo "error: pre-push guard dir must not be a symlink: $dir" >&2
    return 1
  fi
  if [ -e "$dir" ] && [ ! -d "$dir" ]; then
    echo "error: pre-push guard dir exists and is not a directory: $dir" >&2
    return 1
  fi
  mkdir -p "$dir" || {
    echo "error: pre-push guard could not create dir: $dir" >&2
    return 1
  }
  write_record "$dir" common-dir "$common" || return 1
  write_record "$dir" state-dir "$state" || return 1
  write_record "$dir" task-id "$task" || return 1
  self_q=$(shell_quote "$SELF")
  dir_q=$(shell_quote "$dir")
  for name in "${HOOK_NAMES[@]}"; do
    if [ -L "$dir/$name" ] || { [ -e "$dir/$name" ] && [ ! -f "$dir/$name" ]; }; then
      echo "error: pre-push guard wrapper entry must be a regular file: $dir/$name" >&2
      return 1
    fi
    if [ -e "$dir/$name" ] && ! rm -f "$dir/$name"; then
      echo "error: pre-push guard could not replace wrapper $dir/$name" >&2
      return 1
    fi
    printf '#!/bin/sh\nexec %s dispatch %s %s "$@"\n' "$self_q" "$dir_q" "$name" > "$dir/$name" || {
      echo "error: pre-push guard could not write wrapper $dir/$name" >&2
      return 1
    }
    chmod +x "$dir/$name" || {
      echo "error: pre-push guard could not mark wrapper executable: $dir/$name" >&2
      return 1
    }
  done
}

# Canonicalize <path> (may be relative to $2, the dir the path was reported
# from). Prints the physical path, or nothing when it cannot be resolved.
canon_dir() {  # <path> <base>
  local p=$1 base=$2
  case "$p" in
    /*) ;;
    *) p="$base/$p" ;;
  esac
  cd "$p" 2>/dev/null && pwd -P
}

# Whether <url> is served by Bitbucket Cloud. Handles scheme URLs and the
# scp-like [user@]host:path form; a local path has no host.
is_bitbucket_url() {  # <url>
  local host=$1
  case "$host" in
    *://*) host=${host#*://}; host=${host%%/*}; host=${host##*@} ;;
    *:*) host=${host%%:*}; host=${host##*@} ;;
    *) return 1 ;;
  esac
  host=$(printf '%s' "${host%%:*}" | tr '[:upper:]' '[:lower:]')
  case "$host" in
    bitbucket.org|altssh.bitbucket.org) return 0 ;;
  esac
  return 1
}

is_zero_sha() {
  case "$1" in *[!0]*) return 1 ;; esac
}

# require_approval <action> <ref> <why>: note the marker that approves <action>
# on <ref>, or print the refusal. Uses cmd_dispatch's state, task, remote_name,
# and appends to its markers and refused.
require_approval() {
  local action=$1 ref=$2 why=$3 marker="$state/$task.allow-$1" branch_arg=''
  if [ -n "$task" ] && [ -f "$marker" ] && [ ! -L "$marker" ] &&
    jq -se --arg action "$action" --arg task "$task" --arg ref "$ref" '
      length == 1 and (.[0] | .schema == "fm-push-approval.v1" and .action == $action
        and .task == $task and .ref == $ref)' "$marker" >/dev/null 2>&1; then
    markers+=("$action")
    return 0
  fi
  refused=1
  printf '%s\n' "fm-prepush-guard: refused push to '$ref' on remote '$remote_name': $why." >&2
  if [ -z "$task" ]; then
    printf '%s\n' "This working copy's guard has no task record, so the push cannot be approved here; relaunch the task to reinstall the guard." >&2
    return 0
  fi
  [ "$ref" = "refs/heads/fm/$task" ] || branch_arg=" --branch ${ref#refs/heads/}"
  printf '%s\n' \
    "Rule: this needs the captain's own words. Worker: report needs-decision and stop. Firstmate, once the captain has said it: bin/fm-push-approve.sh $task $action$branch_arg --captain-instruction \"<the captain's exact words>\" (good for one push)" >&2
}

# The task created <branch> with an approved push; record it so its later
# pushes need no new word. A lost record only means asking again.
record_push_branch() (  # <state-dir> <task> <branch>
  STATE=$1
  meta="$STATE/$2.meta"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SELF_DIR/fm-wake-lib.sh"
  lock=$(fm_meta_lock_path "$meta") && fm_lock_acquire_wait "$lock" || exit 1
  rc=0
  if [ ! -f "$meta" ] || ! printf 'push_branch=%s\n' "$3" >> "$meta"; then rc=1; fi
  fm_lock_release "$lock"
  exit "$rc"
)

cmd_dispatch() {  # <dir> <hook-name> [git's hook args]
  local dir=$1 name=$2 common='' hooks_dir cand cand_dir
  shift 2
  local hook_args=("$@")
  dir=$(canon_dir "$dir" "$PWD") || exit 0

  # Resolve the pushed repository's canonical common dir (the scope key) once;
  # it also supplies the default hooks location below.
  common=$(git rev-parse --git-common-dir 2>/dev/null || true)
  if [ -n "$common" ]; then
    common=$(canon_dir "$common" "$PWD" || true)
  fi

  # The repository's own hook for <name>: its repo-configured core.hooksPath
  # (--local reads the repo config file only, never this command-scope
  # injection), else the default common-dir hooks location.
  hooks_dir=$(git config --local --get core.hooksPath 2>/dev/null || true)
  if [ -n "$hooks_dir" ]; then
    hooks_dir=$(canon_dir "$hooks_dir" "$PWD" || true)
  elif [ -n "$common" ]; then
    hooks_dir="$common/hooks"
  fi
  cand=
  if [ -n "$hooks_dir" ] && [ -d "$hooks_dir" ]; then
    cand="$hooks_dir/$name"
    # A candidate inside this guard's own dir, or resolving back to this
    # script, is not a repository hook: chaining it would recurse.
    case "$cand" in
      "$dir"/*) cand= ;;
    esac
    if [ -n "$cand" ] && [ -e "$cand" ]; then
      cand_dir=$(canon_dir "$(dirname -- "$cand")" "$PWD" || true)
      [ "$cand_dir" = "$dir" ] && cand=
      [ -n "$cand" ] && [ "$cand" -ef "$SELF" ] && cand=
    fi
  fi

  if [ "$name" = pre-push ]; then
    local remote_name=${1:-} remote_url=${2:-} recorded default_branch input line
    local blocked='' local_sha remote_ref remote_sha ref_name
    local state task bitbucket=0 refused=0 action hook_rc=0
    local markers=() created=()
    recorded=$(cat "$dir/common-dir" 2>/dev/null || true)
    if [ -n "$common" ] && [ -n "$recorded" ] && [ "$common" = "$recorded" ]; then
      # Resolve the pushed remote's current default branch. main/master are
      # always protected regardless.
      PUSH_DEFAULT_BRANCHES=
      if [ -n "$remote_name" ]; then
        resolve_push_defaults "$remote_name" || true
      fi
      default_branch=$PUSH_DEFAULT_BRANCHES
      input=$(cat)
      if [ -z "$default_branch" ]; then
        printf '%s\n' \
          "fm-prepush-guard: refused push on remote '$remote_name' because its default branch could not be resolved." \
          "Rule: a spawned working copy may not push when the repository's default branch is unknown - push a task branch (fm/<task>) only after the remote is available." \
          "Deliberate bypass for a captain-authorized push: git push --no-verify <remote> <refspec>" >&2
        exit 1
      fi
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        # stdin records: <local ref> <local sha> <remote ref> <remote sha>.
        # Ref names cannot contain spaces or glob characters, so word
        # splitting is the intended parse here.
        # shellcheck disable=SC2086
        set -- $line
        remote_ref=${3:-}
        ref_name=${remote_ref#refs/heads/}
        [ -n "$ref_name" ] || continue
        case " main master $default_branch " in
          *" $ref_name "*) blocked=$remote_ref; break ;;
        esac
      done <<EOF
$input
EOF
      if [ -n "$blocked" ]; then
        printf '%s\n' \
          "fm-prepush-guard: refused push to '$blocked' on remote '$remote_name'." \
          "Rule: a spawned working copy may not push to main, master, or the repository's default branch - push a task branch (fm/<task>) and open a PR instead." \
          "Deliberate bypass for a captain-authorized push: git push --no-verify <remote> <refspec>" >&2
        exit 1
      fi
      state=$(cat "$dir/state-dir" 2>/dev/null || true)
      task=$(cat "$dir/task-id" 2>/dev/null || true)
      is_bitbucket_url "$remote_url" && bitbucket=1
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        # shellcheck disable=SC2086
        set -- $line
        local_sha=${2:-} remote_ref=${3:-} remote_sha=${4:-}
        if [ "$bitbucket" = 1 ]; then
          require_approval bitbucket "$remote_ref" 'the push goes to bitbucket.org'
        fi
        if ! is_zero_sha "$remote_sha" &&
          ! git merge-base --is-ancestor "$remote_sha" "$local_sha" 2>/dev/null; then
          require_approval rewrite "$remote_ref" 'it rewrites or deletes history already on the remote'
        fi
        case "$remote_ref" in
          refs/heads/*) ref_name=${remote_ref#refs/heads/} ;;
          *) continue ;;
        esac
        [ -n "$task" ] && [ "$ref_name" != "fm/$task" ] || continue
        grep -Fqx -- "push_branch=$ref_name" "$state/$task.meta" 2>/dev/null && continue
        require_approval branch "$remote_ref" "this task did not create that branch (its own is fm/$task)"
        if is_zero_sha "$remote_sha"; then created+=("$ref_name"); fi
      done <<EOF
$input
EOF
      [ "$refused" = 0 ] || exit 1
      # Allowed push: replay the captured records into the repo's own hook.
      if [ -n "$cand" ] && [ -x "$cand" ]; then
        if [ -n "$input" ]; then
          printf '%s\n' "$input" | "$cand" ${hook_args[@]+"${hook_args[@]}"} || hook_rc=$?
        else
          "$cand" ${hook_args[@]+"${hook_args[@]}"} </dev/null || hook_rc=$?
        fi
        [ "$hook_rc" = 0 ] || exit "$hook_rc"
      fi
      # Use up each marker. Removal without -f fails when a concurrent push
      # already took it, so one approval never lets two pushes out.
      for action in ${markers[@]+"${markers[@]}"}; do
        rm -- "$state/$task.allow-$action" || {
          echo "fm-prepush-guard: refused push: the $action approval for $task was already used" >&2
          exit 1
        }
      done
      for ref_name in ${created[@]+"${created[@]}"}; do
        record_push_branch "$state" "$task" "$ref_name" ||
          echo "fm-prepush-guard: warning: could not record $ref_name as $task's own branch; its next push needs approval again" >&2
      done
      exit 0
    fi
  fi
  # Out of scope, or a non-push hook: chain through with inherited stdin.
  if [ -n "$cand" ] && [ -x "$cand" ]; then
    exec "$cand" ${hook_args[@]+"${hook_args[@]}"}
  fi
  exit 0
}

case "${1:-}" in
  install)
    [ "$#" -eq 5 ] || usage
    cmd_install "$2" "$3" "$4" "$5"
    ;;
  dispatch)
    [ "$#" -ge 3 ] || usage
    cmd_dispatch "$2" "$3" "${@:4}"
    ;;
  *) usage ;;
esac
