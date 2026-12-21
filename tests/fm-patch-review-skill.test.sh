#!/usr/bin/env bash
# Contract tests for the internal /patch-review skill's registration surfaces,
# its documented reminder config and ledger paths, and its project-agnostic
# procedure coverage.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SKILLS_DIR="$ROOT/.agents/skills"
PATCH="$SKILLS_DIR/patch-review/SKILL.md"
TRIGGER_INDEX="$SKILLS_DIR/agent-skill-trigger-index/SKILL.md"
INVENTORY="$ROOT/docs/documentation-audiences.json"
AGENTS="$ROOT/AGENTS.md"
README="$ROOT/README.md"
CONFIG_DOC="$ROOT/docs/configuration.md"
REMINDER="$ROOT/bin/fm-patch-review-reminder.sh"

test_patch_review_lives_under_agents_skills() {
  assert_present "$PATCH" ".agents/skills/patch-review/SKILL.md is missing"
  [ -f "$PATCH" ] && [ ! -L "$PATCH" ] || fail "patch-review SKILL.md is not a regular file"
  [ "$(dirname "$PATCH")" = "$SKILLS_DIR/patch-review" ] \
    || fail "patch-review skill is not under .agents/skills/patch-review"
  pass "patch-review SKILL.md is a real file under .agents/skills/patch-review"
}

test_patch_review_frontmatter() {
  local front
  front=$(awk 'NR == 1 && $0 == "---" { inside = 1; next } inside && $0 == "---" { exit } inside { print }' "$PATCH")
  printf '%s\n' "$front" | grep -Fxq 'name: patch-review' \
    || fail "frontmatter name is not patch-review"
  printf '%s\n' "$front" | grep -Fxq 'user-invocable: true' \
    || fail "patch-review must be user-invocable"
  printf '%s\n' "$front" | grep -Fxq '  internal: true' \
    || fail "patch-review must be marked internal"
  printf '%s\n' "$front" | grep -Fq '/patch-review' \
    || fail "patch-review description does not name the /patch-review trigger"
  pass "patch-review frontmatter is captain-invocable, internal, and trigger-bearing"
}

test_patch_review_trigger_registration() {
  local agent_section
  agent_section=$(awk '/^## 6\./ { inside = 1 } inside && /^## 7\./ { exit } inside { print }' "$AGENTS")
  printf '%s\n' "$agent_section" \
    | awk '/^When the captain invokes .*\/patch-review.*review repeated patches/ && /load .patch-review./ { count++ } END { exit (count == 1 ? 0 : 1) }' \
    || fail "AGENTS.md section 6 must expose one /patch-review load trigger"

  awk '/^## Captain-invocable skills/ { inside = 1 } inside && /^- .patch-review. -/ { found = 1 } END { exit found ? 0 : 1 }' "$TRIGGER_INDEX" \
    || fail "trigger index must list patch-review in the captain-invocable skills section"
  if awk '/^## Captain-invocable skills/ { exit } { print }' "$TRIGGER_INDEX" | grep -Eq '^- .patch-review. -'; then
    fail "user-invocable patch-review must not be in the agent-only trigger list"
  fi

  grep -Eq '^\| ./patch-review.[[:space:]]*\|[[:space:]]*[^|[:space:]]' "$README" \
    || fail "README built-in skills table must carry one non-empty /patch-review row"

  jq -e '[.surfaces[] | select(.path == ".agents/skills/patch-review/SKILL.md" and .audience == "agent-runtime")] | length == 1' \
    "$INVENTORY" >/dev/null \
    || fail "patch-review must have one agent-runtime inventory entry"
  pass "AGENTS trigger, trigger index, README row, and inventory classification are registered"
}

test_patch_review_procedure_and_docs() {
  local body
  body=$(cat "$PATCH")
  assert_contains "$body" "bin/fm-brief.sh" "skill does not name the scout brief scaffold"
  assert_contains "$body" "--scout" "skill does not cover the read-only scout brief template"
  assert_contains "$body" "git log --since='7 days ago' --first-parent origin/main" \
    "skill does not fix the 7-day window"
  assert_contains "$body" "data/patch-review/ledger.md" \
    "skill does not route decided proposals through the ledger"
  assert_contains "$body" "P<n>-pair.png" \
    "skill does not require rendered PNG pairs for Discord"
  assert_contains "$body" "bin/fm-ext-ask.sh" \
    "skill does not cover the single button set"

  assert_contains "$(cat "$CONFIG_DOC")" "config/patch-review-reminder" \
    "configuration docs do not document the reminder config path"
  assert_contains "$(cat "$CONFIG_DOC")" "data/patch-review/ledger.md" \
    "configuration docs do not document the decided-proposals ledger"
  assert_present "$REMINDER" "patch-review reminder script is missing"
  pass "skill covers the scout template, 7-day window, ledger, PNG pairs, and button set"
}

test_patch_review_lives_under_agents_skills
test_patch_review_frontmatter
test_patch_review_trigger_registration
test_patch_review_procedure_and_docs
