#!/usr/bin/env bash
# Contract tests for the captain-invocable upstream-port skill's registration surfaces.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SKILLS_DIR="$ROOT/.agents/skills"
UPSTREAM_PORT="$SKILLS_DIR/upstream-port/SKILL.md"
TRIGGER_INDEX="$SKILLS_DIR/agent-skill-trigger-index/SKILL.md"
INVENTORY="$ROOT/docs/documentation-audiences.json"
AGENTS="$ROOT/AGENTS.md"
README="$ROOT/README.md"

test_upstream_port_lives_under_agents_skills() {
  assert_present "$UPSTREAM_PORT" ".agents/skills/upstream-port/SKILL.md is missing"
  [ -f "$UPSTREAM_PORT" ] && [ ! -L "$UPSTREAM_PORT" ] || fail "upstream-port SKILL.md is not a regular file"
  [ "$(dirname "$UPSTREAM_PORT")" = "$SKILLS_DIR/upstream-port" ] \
    || fail "upstream-port skill is not under .agents/skills/upstream-port"
  pass "upstream-port SKILL.md is a real file under .agents/skills/upstream-port"
}

test_upstream_port_frontmatter() {
  local front description
  front=$(awk 'NR == 1 && $0 == "---" { inside = 1; next } inside && $0 == "---" { exit } inside { print }' "$UPSTREAM_PORT")
  printf '%s\n' "$front" | grep -Fxq 'name: upstream-port' \
    || fail "frontmatter name is not upstream-port"
  printf '%s\n' "$front" | grep -Fxq 'user-invocable: true' \
    || fail "upstream-port must be user-invocable"
  printf '%s\n' "$front" | grep -Fxq '  internal: true' \
    || fail "upstream-port must be marked internal"
  description=$(printf '%s\n' "$front" | awk '
    /^description:/ { inside = 1; next }
    inside && /^[^[:space:]]/ { exit }
    inside { print }
  ')
  printf '%s\n' "$description" | grep -Fq -- '/upstream-port' \
    || fail "upstream-port description is missing the /upstream-port trigger"
  printf '%s\n' "$description" | grep -Fq 'upstream port survey' \
    || fail "upstream-port description is missing the upstream port survey trigger"
  printf '%s\n' "$description" | grep -Fq 'older backlog' \
    || fail "upstream-port description is missing the older backlog trigger"
  pass "upstream-port frontmatter is captain-invocable, internal, and states its triggers"
}

test_upstream_port_registration_surfaces() {
  local agent_section trigger_lines captain_marker agent_only_part captain_part row_count
  agent_section=$(awk '
    /^## 6\./ { inside = 1; next }
    inside && /^## / { exit }
    inside { print }
  ' "$AGENTS")
  trigger_lines=$(printf '%s\n' "$agent_section" | grep '^When the captain invokes' \
    | grep -F '/upstream-port' || true)
  [ "$(printf '%s\n' "$trigger_lines" | grep -c . || true)" -eq 1 ] \
    || fail "AGENTS.md section 6 must expose one /upstream-port load trigger"
  printf '%s\n' "$trigger_lines" | grep -Eq 'load .upstream-port.' \
    || fail "AGENTS.md /upstream-port trigger does not load the upstream-port skill"

  captain_marker="## Captain-invocable skills"
  grep -Fq "$captain_marker" "$TRIGGER_INDEX" \
    || fail "trigger index is missing the captain-invocable skills section"
  agent_only_part=$(awk -v marker="$captain_marker" '$0 == marker { exit } { print }' "$TRIGGER_INDEX")
  captain_part=$(awk -v marker="$captain_marker" 'found { print } $0 == marker { found = 1 }' "$TRIGGER_INDEX")
  if printf '%s\n' "$agent_only_part" | grep -Eq '^- .upstream-port. -'; then
    fail "user-invocable upstream-port must not be in the agent-only trigger list"
  fi
  printf '%s\n' "$captain_part" | grep -Eq '^- .upstream-port. -' \
    || fail "upstream-port must be indexed in the captain-invocable skills section"

  row_count=$(awk '
    /^## Built-in skills$/ { inside = 1; next }
    inside && /^## / { exit }
    inside { print }
  ' "$README" | awk -F'|' 'NF >= 4 && $2 ~ /^[[:space:]]*`\/upstream-port`[[:space:]]*$/ && $3 ~ /[^[:space:]]/ { count++ } END { print count + 0 }')
  [ "$row_count" -eq 1 ] \
    || fail "README built-in skills must contain one non-empty /upstream-port row"

  jq -e '[.surfaces[] | select(.path == ".agents/skills/upstream-port/SKILL.md" and .audience == "agent-runtime")] | length == 1' \
    "$INVENTORY" >/dev/null \
    || fail "upstream-port must have one agent-runtime inventory entry"

  "$ROOT/bin/fm-doc-audience-check.sh" >/dev/null \
    || fail "documentation audience check rejected the upstream-port registration"
  pass "upstream-port registration, trigger pointers, index section, and inventory classification are valid"
}

test_upstream_port_lives_under_agents_skills
test_upstream_port_frontmatter
test_upstream_port_registration_surfaces
