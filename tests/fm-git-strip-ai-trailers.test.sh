#!/usr/bin/env bash
# Behavior tests for the agent-trailer strip layer bin/fm-spawn.sh puts in
# front of every ship and scout worker's git hooks
# (bin/fm-git-strip-ai-trailers.sh).
#
# Some runtimes add their trailer after the worker types a clean message, so
# every case asserts the commit OBJECT, never the string passed to git. The
# layer is driven exactly as a worker's git sees it: the pre-push guard dir is
# installed first, the strip dir on top of it, and command-scope
# core.hooksPath names the strip dir. tests/fm-prepush-guard.test.sh covers
# the same layering through a real fm-spawn and fm-teardown.
set -u

# A worker pane carries its own command-scope hooksPath; these cases set one
# themselves, so drop any inherited block before the first git command.
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

STRIP="$ROOT/bin/fm-git-strip-ai-trailers.sh"
GUARD="$ROOT/bin/fm-prepush-guard.sh"
TMP_ROOT=$(fm_test_tmproot fm-git-strip-ai-trailers)

fm_git_identity 'Captain Tests' 'captain@example.invalid'

# make_worker <name>: a repo plus the guard and strip layers the spawn would
# install for it. Sets REPO and HOOKS (the effective hooksPath).
make_worker() {
  local base="$TMP_ROOT/$1"
  REPO="$base/repo"
  HOOKS="$base/state/task.git-hooks"
  fm_git_init_commit "$REPO" >/dev/null || fail "repo fixture failed for $1"
  mkdir -p "$base/state" || fail "state fixture failed for $1"
  "$GUARD" install "$REPO" "$base/prepush-guard" "$base/state" task || fail "guard install failed for $1"
  "$STRIP" install "$HOOKS" "$base/prepush-guard" || fail "strip install failed for $1"
}

worker_git() {  # <git args...>: git as the spawned worker runs it
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$HOOKS" git "$@"
}

worker_commit_file() {  # <message-file> [extra git commit args...]
  local msg=$1
  shift
  printf 'change %s\n' "$RANDOM" >> "$REPO/README.md" || return 1
  git -C "$REPO" add README.md || return 1
  worker_git -C "$REPO" commit -q -F "$msg" "$@"
}

test_agent_trailers_do_not_reach_the_commit_object() {
  local msg body expected author
  make_worker agent
  msg="$TMP_ROOT/agent/message"
  cat > "$msg" <<'EOF'
fix(bin): keep the typed message

Body line that stays.

🤖 Generated with [Claude Code](https://claude.com/claude-code)
Generated with [Devin](https://devin.ai)
Generated with Devin

Co-authored-by: Claude Opus 5.5 <noreply@anthropic.com>
Co-authored-by: claude[bot] <41898282+claude[bot]@users.noreply.github.com>
Co-Authored-By: Devin <158243242+devin-ai-integration[bot]@users.noreply.github.com>
Co-authored-by: Devin AI <158243242+devin-ai-integration[bot]@users.noreply.github.com>
Co-authored-by: Codex <noreply@openai.com>
Co-Authored-By: Codex <codex@openai.com>
Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>
Co-authored-by: copilot-swe-agent[bot] <198982749+Copilot@users.noreply.github.com>
Co-authored-by: Sisyphus <clio-agent@sisyphuslabs.ai>
Co-authored-by: Insource Hermes Bot <hermes-bot@insourcedata.ai>
Co-authored-by: firstmate <firstmate@local>
Co-authored-by: Kun firstmate <firstmate@local>
Co-authored-by: Secondmate <secondmate@local>
Co-authored-by: crewmate <crewmate@localhost>
Co-authored-by: firstmate-crewmate <crewmate@firstmate.local>
Co-authored-by: no-mistakes <no-mistakes@localhost>
Co-authored-by: firstmate-oss <firstmate-oss@kunchenguid.local>
Generated-by: Claude Code <noreply@anthropic.com>
Co-authored-by: OMP <noreply@omp.example>
Co-authored-by: Gemini 3 Pro <no-reply@google.example>
Co-authored-by: Kimi K2 <kimi-agent@noreply.moonshot.example>
Co-authored-by: gemini-code-assist[bot] <176961590+gemini-code-assist[bot]@users.noreply.github.com>
EOF
  # The Cursor trailer is added by git itself after the typed message, the way
  # a runtime appends one the worker never typed.
  worker_commit_file "$msg" --trailer 'Co-authored-by: Cursor <cursoragent@cursor.com>' \
    || fail "commit under the strip layer failed"
  body=$(git -C "$REPO" log -1 --format=%B)
  expected=$'fix(bin): keep the typed message\n\nBody line that stays.'
  printf '%s\n' '--- typed message (before) ---' "$(cat "$msg")" \
    '  + git --trailer: Co-authored-by: Cursor <cursoragent@cursor.com>' \
    '--- commit object (after) ---' "$body"
  assert_equals "$expected" "$body" "agent attribution reached the commit object"
  author=$(git -C "$REPO" log -1 --format='%an <%ae>|%cn <%ce>')
  assert_equals 'Captain Tests <captain@example.invalid>|Captain Tests <captain@example.invalid>' \
    "$author" "author or committer identity was rewritten"
  pass "agent co-author and generated-by lines, including unseen agent addresses, are stripped at the commit object"
}

test_human_coauthors_and_prose_are_kept() {
  local msg body
  make_worker human
  msg="$TMP_ROOT/human/message"
  cat > "$msg" <<'EOF'
docs: mixed trailers

A brief generated with config/wait-no-turns stays, as does Claude prose.

Co-authored-by: Jane Doe <jane@example.com>
Co-authored-by: Devin Smith <devin@example.com>
Co-authored-by: Claude Monet <claude.monet@example.com>
Co-authored-by: Claude <claude.dupont@example.fr>
Co-authored-by: Kimi <kimi@example.fi>
Co-authored-by: Claude <claude.smith@gmail.com>
Co-authored-by: Kimi <1234567+kimi-k@users.noreply.github.com>
Co-authored-by: Sam Roe <sam@anthropic.com>
Co-authored-by: dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>
Co-authored-by: Release Bot <noreply@example.com>
Co-authored-by: OMP
Co-authored-by: Claude <noreply@anthropic.com>
EOF
  worker_commit_file "$msg" || fail "mixed-trailer commit failed"
  body=$(git -C "$REPO" log -1 --format=%B)
  assert_contains "$body" 'A brief generated with config/wait-no-turns stays, as does Claude prose.' \
    "prose mentioning a product was stripped"
  assert_contains "$body" 'Co-authored-by: Jane Doe <jane@example.com>' "human co-author was stripped"
  assert_contains "$body" 'Co-authored-by: Devin Smith <devin@example.com>' "a human named Devin was stripped"
  assert_contains "$body" 'Co-authored-by: Claude Monet <claude.monet@example.com>' "a human named Claude was stripped"
  assert_contains "$body" 'Co-authored-by: Claude <claude.dupont@example.fr>' "a human named just Claude was stripped"
  assert_contains "$body" 'Co-authored-by: Kimi <kimi@example.fi>' "a human named just Kimi was stripped"
  assert_contains "$body" 'Co-authored-by: Claude <claude.smith@gmail.com>' \
    "a human named Claude with a personal address was stripped"
  assert_contains "$body" 'Co-authored-by: Kimi <1234567+kimi-k@users.noreply.github.com>' \
    "a human named Kimi with a GitHub user noreply address was stripped"
  assert_contains "$body" 'Co-authored-by: Sam Roe <sam@anthropic.com>' "a human at a vendor domain was stripped"
  assert_contains "$body" 'Co-authored-by: dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>' \
    "non-AI automation bot trailer was stripped"
  assert_contains "$body" 'Co-authored-by: Release Bot <noreply@example.com>' \
    "a non-agent noreply trailer was stripped"
  assert_contains "$body" 'Co-authored-by: OMP' "an agent name without any address was stripped"
  assert_not_contains "$body" 'noreply@anthropic.com' "the Claude bot trailer survived next to humans"
  pass "human co-authors, non-AI bots, and product-mentioning prose survive the strip"
}

test_project_commit_hooks_still_run() {
  local msg body common husky out
  make_worker project-hooks
  common=$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir) || fail "common dir"
  mkdir -p "$common/hooks" || fail "repo hooks dir"
  cat > "$common/hooks/pre-commit" <<EOF
#!/bin/sh
printf 'pre-commit\n' >> '$TMP_ROOT/project-hooks/ran'
EOF
  # The project's commit-msg sees the message after the strip and records it.
  cat > "$common/hooks/commit-msg" <<EOF
#!/bin/sh
printf 'commit-msg\n' >> '$TMP_ROOT/project-hooks/ran'
cat "\$1" > '$TMP_ROOT/project-hooks/seen-message'
EOF
  chmod +x "$common/hooks/pre-commit" "$common/hooks/commit-msg" || fail "hook chmod"
  msg="$TMP_ROOT/project-hooks/message"
  printf 'feat: hooks\n\nCo-authored-by: Claude <noreply@anthropic.com>\n' > "$msg"
  worker_commit_file "$msg" || fail "commit with project hooks failed"
  assert_grep 'pre-commit' "$TMP_ROOT/project-hooks/ran" "project pre-commit did not run"
  assert_grep 'commit-msg' "$TMP_ROOT/project-hooks/ran" "project commit-msg did not run"
  assert_no_grep 'noreply@anthropic.com' "$TMP_ROOT/project-hooks/seen-message" \
    "project commit-msg ran before the strip"
  body=$(git -C "$REPO" log -1 --format=%B)
  assert_equals 'feat: hooks' "$body" "commit object kept the agent trailer"

  # A project commit-msg that rejects the message still blocks the commit.
  printf '#!/bin/sh\necho "project policy: rejected" >&2\nexit 1\n' > "$common/hooks/commit-msg"
  if out=$(worker_commit_file "$msg" 2>&1); then
    fail "a rejecting project commit-msg did not block the commit"
  fi
  assert_contains "$out" 'project policy: rejected' "project commit-msg rejection was not surfaced"

  # A repo-configured core.hooksPath (husky style) is chained instead.
  husky="$TMP_ROOT/project-hooks/.husky"
  mkdir -p "$husky" || fail "husky dir"
  printf '#!/bin/sh\nprintf "husky-pre-commit\\n" >> %s\n' "'$TMP_ROOT/project-hooks/ran'" > "$husky/pre-commit"
  chmod +x "$husky/pre-commit" || fail "husky chmod"
  git -C "$REPO" config core.hooksPath "$husky" || fail "husky config"
  printf 'feat: husky\n' > "$msg"
  worker_commit_file "$msg" || fail "commit under a configured hooksPath failed"
  assert_grep 'husky-pre-commit' "$TMP_ROOT/project-hooks/ran" "configured core.hooksPath pre-commit did not run"
  pass "the project's pre-commit and commit-msg hooks run through the strip layer"
}

# No-Mistakes gates pushes with pre-receive and post-receive hooks in a local
# bare repository; a push to a local path runs those hooks with the worker's
# environment, so they must chain through this layer too.
test_local_bare_remote_receive_hooks_and_guard_still_run() {
  local bare out
  make_worker receive
  bare="$TMP_ROOT/receive/gate.git"
  git clone -q --bare "$REPO" "$bare" || fail "bare remote"
  git -C "$REPO" remote add gate "$bare" || fail "remote add"
  printf '#!/bin/sh\ncat >/dev/null\nprintf "pre-receive\\n" >> %s\n' "'$TMP_ROOT/receive/ran'" > "$bare/hooks/pre-receive"
  printf '#!/bin/sh\ncat >/dev/null\nprintf "post-receive\\n" >> %s\n' "'$TMP_ROOT/receive/ran'" > "$bare/hooks/post-receive"
  chmod +x "$bare/hooks/pre-receive" "$bare/hooks/post-receive" || fail "receive hook chmod"
  printf 'fix: push\n' > "$TMP_ROOT/receive/message"
  worker_commit_file "$TMP_ROOT/receive/message" || fail "commit failed"
  out=$(worker_git -C "$REPO" push -q gate HEAD:refs/heads/fm/task 2>&1) || fail "task-branch push failed: $out"
  assert_grep 'pre-receive' "$TMP_ROOT/receive/ran" "the remote's pre-receive did not run"
  assert_grep 'post-receive' "$TMP_ROOT/receive/ran" "the remote's post-receive did not run"
  if out=$(worker_git -C "$REPO" push gate HEAD:refs/heads/main 2>&1); then
    fail "the pre-push guard behind the strip layer let a main push through"
  fi
  assert_contains "$out" 'fm-prepush-guard' "main push refusal did not come from the guard"
  pass "receive hooks of a local bare remote and the pre-push guard still run"
}

test_agent_trailers_do_not_reach_the_commit_object
test_human_coauthors_and_prose_are_kept
test_project_commit_hooks_still_run
test_local_bare_remote_receive_hooks_and_guard_still_run
printf 'all agent-trailer strip tests passed\n'
