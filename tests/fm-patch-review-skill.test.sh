#!/usr/bin/env bash
# Contract tests for the internal /patch-review skill's loader-consumed
# frontmatter and its documentation inventory classification.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SKILLS_DIR="$ROOT/.agents/skills"
PATCH="$SKILLS_DIR/patch-review/SKILL.md"
INVENTORY="$ROOT/docs/documentation-audiences.json"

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
  pass "patch-review frontmatter is captain-invocable and internal"
}

test_patch_review_inventory_classification() {
  jq -e '[.surfaces[] | select(.path == ".agents/skills/patch-review/SKILL.md" and .audience == "agent-runtime")] | length == 1' \
    "$INVENTORY" >/dev/null \
    || fail "patch-review must have one agent-runtime inventory entry"
  pass "patch-review has one agent-runtime documentation inventory entry"
}

test_patch_review_lives_under_agents_skills
test_patch_review_frontmatter
test_patch_review_inventory_classification
