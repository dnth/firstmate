#!/usr/bin/env bash
# Shared fail-closed worktree predicates for evidence planning, implementation
# completion, terminal validation, and final ship-state checks: cleanliness, and
# the named-head gate on a ship done: report.

fm_worktree_is_clean() {
  local worktree=$1 status_output
  status_output=$(git -C "$worktree" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null) || return 1
  [ -z "$status_output" ]
}

# 0 when <sha> is contained in a ref under <namespace> in <repo>. --contains
# tests that exact commit, so a branch that moved to a different tip does not
# count.
fm_worktree_ref_contains() {  # <repo> <ref-namespace> <sha>
  local repo=$1 namespace=$2 sha=$3 hit
  [ -n "$repo" ] && [ -d "$repo" ] || return 1
  hit=$(git -C "$repo" for-each-ref --count=1 --format='%(refname)' --contains="$sha" "$namespace" 2>/dev/null) || return 1
  [ -n "$hit" ]
}

# The named-head gate: a direct-PR or local-only ship done: names the worker
# copy's HEAD, and is not ready while that commit exists only in the disposable
# copy. 0 when HEAD is contained in a remote-tracking ref of the copy or the
# project clone, or, for local-only, in a branch of the project clone; a
# direct-PR branch in the project does not count, because a linked worktree
# shares its branches with the project and only a push proves the commit left.
# 1 otherwise, printing a one-line reason that names the head.
fm_worktree_named_head_gate() {  # <worktree> <project> <mode>
  local worktree=$1 project=$2 mode=$3 head
  head=$(git -C "$worktree" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || {
    printf 'named head of the worker copy could not be resolved'
    return 1
  }
  fm_worktree_ref_contains "$worktree" refs/remotes "$head" && return 0
  fm_worktree_ref_contains "$project" refs/remotes "$head" && return 0
  if [ "$mode" = local-only ] && fm_worktree_ref_contains "$project" refs/heads "$head"; then
    return 0
  fi
  case "$mode" in
    local-only) printf 'named head %s exists only in the worker copy; commit it on branch fm/<id> in the project' "$head" ;;
    *) printf 'named head %s exists only in the worker copy; push it to the PR branch' "$head" ;;
  esac
  return 1
}
