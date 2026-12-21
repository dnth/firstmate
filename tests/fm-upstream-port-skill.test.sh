#!/usr/bin/env bash
# Contract tests for the captain-invocable upstream-port skill's frontmatter and inventory registration.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SKILLS_DIR="$ROOT/.agents/skills"
UPSTREAM_PORT="$SKILLS_DIR/upstream-port/SKILL.md"
INVENTORY="$ROOT/docs/documentation-audiences.json"

test_upstream_port_lives_under_agents_skills() {
  assert_present "$UPSTREAM_PORT" ".agents/skills/upstream-port/SKILL.md is missing"
  [ -f "$UPSTREAM_PORT" ] && [ ! -L "$UPSTREAM_PORT" ] || fail "upstream-port SKILL.md is not a regular file"
  [ "$(dirname "$UPSTREAM_PORT")" = "$SKILLS_DIR/upstream-port" ] \
    || fail "upstream-port skill is not under .agents/skills/upstream-port"
  pass "upstream-port SKILL.md is a real file under .agents/skills/upstream-port"
}

test_upstream_port_frontmatter() {
  local front
  front=$(awk 'NR == 1 && $0 == "---" { inside = 1; next } inside && $0 == "---" { exit } inside { print }' "$UPSTREAM_PORT")
  printf '%s\n' "$front" | grep -Fxq 'name: upstream-port' \
    || fail "frontmatter name is not upstream-port"
  printf '%s\n' "$front" | grep -Fxq 'user-invocable: true' \
    || fail "upstream-port must be user-invocable"
  printf '%s\n' "$front" | grep -Fxq '  internal: true' \
    || fail "upstream-port must be marked internal"
  pass "upstream-port frontmatter is captain-invocable and internal"
}

test_upstream_port_registration_surfaces() {
  jq -e '[.surfaces[] | select(.path == ".agents/skills/upstream-port/SKILL.md" and .audience == "agent-runtime")] | length == 1' \
    "$INVENTORY" >/dev/null \
    || fail "upstream-port must have one agent-runtime inventory entry"

  "$ROOT/bin/fm-doc-audience-check.sh" >/dev/null \
    || fail "documentation audience check rejected the upstream-port registration"
  pass "upstream-port inventory classification passes the documentation audience check"
}

test_upstream_port_lives_under_agents_skills
test_upstream_port_frontmatter
test_upstream_port_registration_surfaces
