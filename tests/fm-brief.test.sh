#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issues
# #166, #958, #1069). Building a variable with `VAR=$(cat <<EOF ... EOF)` is
# unsafe on Bash 3.2 (macOS /bin/bash): the lexer scans for the matching `)` of
# the command substitution textually and tracks quote state through the heredoc
# body, so a single apostrophe, unbalanced quote, or unbalanced paren anywhere
# in that body breaks parsing of the *entire rest of the script* - `bash -n`
# fails, not just the generated brief. The DOD and Herdr-section builders now
# use `IFS= read -r -d '' VAR <<EOF || true` instead, which removes the `$(...)`
# wrapper and eliminates the whole defect class regardless of future prose.
# test_no_heredoc_in_command_substitution guards that structure directly.
# Ambient `bash -n` here is Bash 5 and cannot see the bug, so the real
# cross-version enforcement lives in the macos-stock-bash CI job.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse under the ambient bash. That is Bash 5 in
# CI and locally, where the issue #958/#1069 parser bug does not fire, so this
# is a weak guard on its own; test_no_heredoc_in_command_substitution and the
# macos-stock-bash CI job carry the real cross-version enforcement.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

# Structural class guard (issues #166, #958, #1069): never build a variable by
# wrapping a heredoc in a command substitution (`VAR=$(cat <<EOF ... EOF)`).
# That construct is what breaks Bash 3.2 parsing, and pinning one historical
# apostrophe phrase (as the old test did) missed the #945 reintroduction. This
# guards the *shape* directly against the whole file, so any future DOD or
# section builder that reintroduces the class fails here regardless of prose.
test_no_heredoc_in_command_substitution() {
  local unsafe safe
  unsafe="$TMP_ROOT/heredoc-in-substitution.sh"
  safe="$TMP_ROOT/plain-heredoc.sh"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'value=$(' '  cat <<EOF' 'body' 'EOF' ')' > "$unsafe"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'cat <<EOF' '$(' '  cat <<INNER' 'INNER' ')' 'EOF' > "$safe"
  if no_heredoc_in_command_substitution "$unsafe"; then
    fail "structural guard accepted a multiline heredoc nested in a command substitution"
  fi
  no_heredoc_in_command_substitution "$safe" \
    || fail "structural guard treated heredoc body prose as shell structure"
  no_heredoc_in_command_substitution "$ROOT/bin/fm-brief.sh" \
    || fail "fm-brief.sh wraps a heredoc in a command substitution (breaks Bash 3.2 parsing)"
  pass "fm-brief.sh: no heredoc is nested inside a command substitution (Bash 3.2 parse-safe)"
}

no_heredoc_in_command_substitution() {
  perl - "$1" <<'PERL'
use strict;
use warnings;

my $path = shift;
open my $source, '<', $path or die "$path: $!\n";
my @frames;
my @heredocs;
my $quote = '';
my $line_number = 0;

while (my $line = <$source>) {
  $line_number++;
  if (@heredocs) {
    my $candidate = $line;
    $candidate =~ s/\r?\n\z//;
    $candidate =~ s/^\t+// if $heredocs[0]{strip_tabs};
    shift @heredocs if $candidate eq $heredocs[0]{delimiter};
    next;
  }

  my $length = length $line;
  for (my $i = 0; $i < $length; $i++) {
    my $char = substr($line, $i, 1);
    if ($quote eq "'") {
      $quote = '' if $char eq "'";
      next;
    }
    if ($char eq '\\') {
      $i++;
      next;
    }
    if ($quote eq '"' && $char eq '"') {
      $quote = '';
      next;
    }
    if ($char eq "'" && $quote eq '') {
      $quote = "'";
      next;
    }
    if ($char eq '"' && $quote eq '') {
      $quote = '"';
      next;
    }
    if ($char eq '#' && $quote eq '' && ($i == 0 || substr($line, $i - 1, 1) =~ /[\s;|&()]/)) {
      last;
    }
    if ($char eq '$' && substr($line, $i + 1, 1) eq '(') {
      push @frames, { depth => 1, quote => $quote };
      $quote = '';
      $i++;
      next;
    }
    if (@frames && $quote eq '' && $char eq '(') {
      $frames[-1]{depth}++;
      next;
    }
    if (@frames && $quote eq '' && $char eq ')') {
      $frames[-1]{depth}--;
      if ($frames[-1]{depth} == 0) {
        my $frame = pop @frames;
        $quote = $frame->{quote};
      }
      next;
    }
    next unless $quote eq '' && $char eq '<' && substr($line, $i + 1, 1) eq '<';
    if (@frames) {
      print STDERR "$path:$line_number\n";
      exit 1;
    }

    my $j = $i + 2;
    my $strip_tabs = substr($line, $j, 1) eq '-';
    $j++ if $strip_tabs;
    $j++ while substr($line, $j, 1) =~ /[ \t]/;
    my $delimiter = '';
    my $delimiter_quote = '';
    for (; $j < $length; $j++) {
      my $token = substr($line, $j, 1);
      if ($delimiter_quote) {
        if ($token eq $delimiter_quote) {
          $delimiter_quote = '';
        } elsif ($token eq '\\' && $delimiter_quote eq '"') {
          $j++;
          $delimiter .= substr($line, $j, 1);
        } else {
          $delimiter .= $token;
        }
        next;
      }
      if ($token eq "'" || $token eq '"') {
        $delimiter_quote = $token;
        next;
      }
      if ($token eq '\\') {
        $j++;
        $delimiter .= substr($line, $j, 1);
        next;
      }
      last if $token =~ /[\s;|&()<>]/;
      $delimiter .= $token;
    }
    push @heredocs, { delimiter => $delimiter, strip_tabs => $strip_tabs };
    $i = $j - 1;
  }
}

exit 0;
PERL
}

test_help_includes_entire_header() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief." "fm-brief.sh --help omitted its header terminator"
  pass "fm-brief.sh: --help renders the complete header"
}

# Registry with one project per delivery mode. fm-brief.sh no longer reads it -
# the ship mode arrives as an explicit flag - so this fixture exists to prove the
# scaffold ignores the registered posture (test_ship_mode_is_explicit_not_registry).
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id mode brief status out
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_mode in "brief-nomistakes-a1:no-mistakes" "brief-directpr-a2:direct-PR" "brief-localonly-a3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" 2>&1); status=$?
    expect_code 0 "$status" "fm-brief.sh $id --mode $mode should exit 0"
    assert_contains "$out" "replace {TASK} and every {ACCEPTANCE CRITERION}" \
      "$id: scaffold success omitted required placeholder replacements"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    assert_grep "# Acceptance criteria" "$brief" "$id: ship brief missing stable acceptance criteria section"
    assert_grep "- AC1: {ACCEPTANCE CRITERION}" "$brief" "$id: ship brief missing the AC1 scaffold"
    assert_present "$home/data/$id/evidence.jsonl" "$id: ship evidence ledger was not created"
    assert_present "$home/data/$id/.evidence.lock" "$id: ship evidence lock was not created"
    [ ! -s "$home/data/$id/evidence.jsonl" ] || fail "$id: new evidence ledger was not empty"
    assert_grep '--outcome <success|failure|negative|zero|skipped|empty|placeholder|weak|accepted-blocked>' "$brief" \
      "$id: generated receipt contract omitted the structured outcomes"
    assert_grep "Only \`--outcome success\` evidences a criterion" "$brief" \
      "$id: generated receipt contract did not identify its sole affirmative outcome"
    assert_grep "\`accepted-blocked\` requires a non-empty \`--captain-exception" "$brief" \
      "$id: generated receipt contract omitted the accepted-blocked captain-exception requirement"
    assert_grep 'never auto-merged' "$brief" \
      "$id: generated receipt contract omitted the accepted-blocked merge policy"
    assert_grep "copy it into \`$home/data/$id/artifacts/\`" "$brief" \
      "$id: generated receipt contract omitted the durable-artifact copy instruction"
    assert_grep "worktree-relative paths die with the worktree" "$brief" \
      "$id: generated receipt contract omitted why worktree artifacts are unsafe"
    grep -qx "Delivery contract: mode=$mode" "$brief" \
      || fail "$id: brief did not record its machine-readable delivery contract line"
    assert_grep "{TASK}" "$brief" "$id: brief missing the {TASK} placeholder"
    assert_grep "mid-task \`working:\` line (including setup complete) is nonterminal" "$brief" \
      "$id: brief missing nonterminal working:/setup-complete gate protection"
    assert_grep "certify nothing about review, CI, No-Mistakes completion, or merge readiness" "$brief" \
      "$id: brief did not state the accounting-only scope of receipts"
    assert_grep "record a \`--outcome failure\` receipt for it, fix, and record a fresh \`--outcome success\`" "$brief" \
      "$id: brief omitted the receipt invalidation rule"
    case "$(grep -o 'fm-receipt-check.sh [^ ]* --[a-z-]*' "$brief" || true)" in
      '') ;;
      *) fail "$id: brief still instructs a removed receipt-check action: $(grep -o 'fm-receipt-check.sh [^ ]* --[a-z-]*' "$brief")" ;;
    esac
    assert_no_grep "Firstmate-Validation-Generation" "$brief" "$id: brief still carries the plan generation"
    case "$mode" in
      direct-PR)
        assert_grep "canonical PR-ready helper registers the PR" "$brief" "$id: direct-PR brief omitted PR registration"
        ;;
      local-only)
        assert_grep "done: ready in branch fm/$id" "$brief" "$id: local-only brief omitted its ready report"
        ;;
      no-mistakes)
        assert_grep "Firstmate will then start full No-Mistakes validation on this worker" "$brief" "$id: no-mistakes brief omitted the full-validation handoff"
        assert_grep "fix ordinary findings only after Firstmate directs" "$brief" "$id: no-mistakes brief narrowed original-worker fixes"
        assert_grep "branch, PR URL, full head SHA, and outcome" "$brief" "$id: no-mistakes brief omitted how PR-ready proves the run"
        ;;
    esac
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
  done
  custom_data="$TMP_ROOT/ship-custom-data"
  mkdir -p "$custom_data"
  FM_HOME="$home" FM_DATA_OVERRIDE="$custom_data" \
    "$ROOT/bin/fm-brief.sh" brief-custom-data-a4 some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "fm-brief.sh did not scaffold with FM_DATA_OVERRIDE"
  brief="$custom_data/brief-custom-data-a4/brief.md"
  assert_present "$brief" "FM_DATA_OVERRIDE brief was not scaffolded in the override data root"
  assert_grep "copy it into \`$custom_data/brief-custom-data-a4/artifacts/\`" "$brief" \
    "durable-artifact instruction ignored FM_DATA_OVERRIDE"
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

# A ship task's delivery mode is firstmate's per-task decision, so a missing or
# unusable value must stop the scaffold instead of silently defaulting. The
# no-mistakes-prod-only row is the conditional registry policy: it is never a task
# mode, and its refusal must say to classify the task's surface first.
test_ship_mode_is_required_and_closed_set() {
  local home id out status label flag expect
  home="$TMP_ROOT/mode-required-home"
  mkdir -p "$home/data"
  id=0
  while IFS='|' read -r label flag expect; do
    [ -n "$label" ] || continue
    id=$((id + 1))
    # shellcheck disable=SC2086  # flag is an intentional word-split arg list (may be empty)
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-required-$id" some-proj $flag 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/data/brief-required-$id/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
missing --mode||ship briefs require --mode
empty --mode value|--mode|requires a value
unknown mode value|--mode nope|must be one of no-mistakes, direct-PR, local-only
conditional policy is not a task mode|--mode no-mistakes-prod-only|classify this task's surface
ROWS
  pass "fm-brief.sh: ship --mode is required and closed-set validated"
}

# The registry is the captain's standing posture, not this task's answer: the
# scaffold must follow the explicit flag even when the project is registered
# with a different mode, and must not consult the registry at all.
test_ship_mode_is_explicit_not_registry() {
  local home brief
  home="$TMP_ROOT/explicit-over-registry-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a5 direct-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "explicit no-mistakes brief on a direct-PR project should scaffold"
  brief="$home/data/brief-explicit-a5/brief.md"
  grep -qx "Delivery contract: mode=no-mistakes" "$brief" \
    || fail "registered direct-PR posture overrode the explicit --mode"
  assert_grep "Firstmate will then start full No-Mistakes validation on this worker" "$brief" \
    "explicit no-mistakes brief did not render the full-validation handoff"

  # An unregistered project is not a blocker either, because nothing is looked up.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a6 never-registered --mode local-only >/dev/null 2>&1 \
    || fail "unregistered project should still scaffold from the explicit mode"
  grep -qx "Delivery contract: mode=local-only" "$home/data/brief-explicit-a6/brief.md" \
    || fail "unregistered project did not honour the explicit --mode"
  pass "fm-brief.sh: the explicit ship mode wins over the registered posture"
}

# yolo is firstmate's merge authority and never reaches the worker, and a scout
# or charter carries no delivery contract. Each must refuse rather than accept and
# discard the flag, which would look recorded but change nothing.
test_delivery_flags_are_refused_where_they_do_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/refused-flags-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
  done <<'ROWS'
yolo on a ship brief|brief-refused-b1 some-proj --mode direct-PR --yolo on|--yolo is not a brief input
yolo=value form on a ship brief|brief-refused-b2 some-proj --mode direct-PR --yolo=off|--yolo is not a brief input
mode on a scout brief|brief-refused-b3 some-proj --scout --mode direct-PR|--mode applies only to ship briefs
mode on a secondmate charter|brief-refused-b4 --secondmate --no-projects --mode no-mistakes|--mode applies only to ship briefs
orchestrate on a scout brief|brief-refused-b5 some-proj --scout --orchestrate|--orchestrate applies only to ship briefs
orchestrate on a secondmate charter|brief-refused-b6 --secondmate --no-projects --orchestrate|--orchestrate applies only to ship briefs
screen change on a scout brief|brief-refused-b7 some-proj --scout --screen-change|--screen-change applies only to ship briefs
screen change on a secondmate charter|brief-refused-b8 --secondmate --no-projects --screen-change|--screen-change applies only to ship briefs
ROWS
  pass "fm-brief.sh: --yolo, scout/secondmate --mode, and non-ship --orchestrate or --screen-change are refused, never silently dropped"
}

# The opt-in marker is explicit task data: a ship brief carries
# `orchestration: enabled` only when --orchestrate was passed, and the same
# scaffold without the flag stays byte-free of the marker.
test_orchestrate_opt_in_adds_marker_only_on_ship() {
  local home brief out status
  home="$TMP_ROOT/orchestrate-home"
  mkdir -p "$home/data"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-orch-c1 some-proj --mode direct-PR --orchestrate 2>&1)
  status=$?
  expect_code 0 "$status" "fm-brief.sh ship --orchestrate should exit 0"
  assert_contains "$out" "replace {TASK} and every {ACCEPTANCE CRITERION}" \
    "orchestrate scaffold success omitted required placeholder replacements"
  brief="$home/data/brief-orch-c1/brief.md"
  assert_present "$brief" "orchestrate brief was not scaffolded"
  assert_grep "# Orchestration" "$brief" "orchestrate brief missing the Orchestration section"
  [ "$(head -n 3 "$brief")" = $'---\norchestration: enabled\n---' ] \
    || fail "orchestrate brief did not record the front-matter orchestration marker"
  # shellcheck disable=SC2016
  assert_grep 'native `task` subagent orchestration' "$brief" \
    "orchestrate brief missing the native subagent boundary statement"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-plain-c2 some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "plain ship brief should scaffold"
  brief="$home/data/brief-plain-c2/brief.md"
  assert_no_grep "orchestration: enabled" "$brief" "plain ship brief leaked the orchestration marker"
  assert_no_grep "# Orchestration" "$brief" "plain ship brief leaked the Orchestration section"
  # The standard scouting-delegation section is expected on every ship brief;
  # only the orchestration opt-in wording must stay absent.
  assert_no_grep "independent workstreams" "$brief" "plain ship brief leaked the orchestration opt-in wording"

  pass "fm-brief.sh: --orchestrate adds the ship marker only when opted in"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  assert_no_grep "make \`--intent\` preserve all relevant content from this brief" "$home/data/$id/brief.md" \
    "local-only brief must not include the no-mistakes --intent contract"
  id="brief-direct-intent-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  assert_no_grep "make \`--intent\` preserve all relevant content from this brief" "$home/data/$id/brief.md" \
    "direct-PR brief must not include the no-mistakes --intent contract"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "no-mistakes itself provides for the mechanics" "$brief" \
    "no-mistakes DOD lost its guidance-reference sentence"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`no-mistakes axi run --help`' "$brief" \
    "no-mistakes DOD must render literal backticks around the help command"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`help`' "$brief" \
    "no-mistakes DOD must render literal backticks around help"
  assert_grep "make \`--intent\` preserve all relevant content from this brief" "$brief" \
    "no-mistakes DOD must require --intent to retain the accepted task contract"
  assert_grep "carrying only each requirement's current accepted form" "$brief" \
    "no-mistakes DOD must replace superseded requirements with their current accepted form"
  assert_grep "retain direct requirements instead of substituting a diff summary" "$brief" \
    "no-mistakes DOD must keep direct requirements and exclude generic scaffold boilerplate from --intent"
  assert_grep "exclude generic operational, status, delivery, and other scaffold boilerplate unless it is task-specific" "$brief" \
    "no-mistakes DOD must exclude non-task-specific scaffold boilerplate from --intent"
  # The apostrophe in "firstmate's authority check" is now structurally safe
  # (no `$(...)` wrapper around the heredoc), so it renders verbatim instead of
  # being reworded or escaped away. test_no_heredoc_in_command_substitution
  # guards the structure that makes it safe.
  assert_grep "firstmate's authority check" "$brief" \
    "no-mistakes DOD lost the apostrophe prose that the structural fix makes parse-safe"
  pass "fm-brief.sh: no-mistakes DOD keeps its apostrophe prose, now parse-safe"
}

test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "Record only project knowledge useful to almost every future session." "$brief" \
    "project-memory contract lost the durable-knowledge bar"
  assert_grep "prefer a pointer to the authoritative file, command, or doc over copying the detail" "$brief" \
    "project-memory contract lost pointer-over-copy guidance"
  assert_grep "lacks \`## Maintaining this file\`, add that short self-governance section" "$brief" \
    "project-memory contract lost the self-governance add-in-same-pass rule"
  pass "fm-brief.sh: ship project-memory wording carries the AGENTS.md authoring bar"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required trailing \`--session \"\$HERDR_LAB_SESSION\"\`" "$brief" \
    "Herdr lab brief missing the per-call trailing session contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  assert_grep "records the live default session before provisioning" "$brief" \
    "Herdr lab brief missing the before tripwire"
  assert_grep "verifies the identical fleet state after teardown" "$brief" \
    "Herdr lab brief missing the after tripwire"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

# Regression (issue #2575): AGENTS.md section 11 and this script's own help tell
# firstmate to replace EVERY `{TASK}` placeholder. The unguarded Herdr gate used
# to quote `{TASK}` in its own prose, so that documented global replace spliced
# the whole task body into the middle of the gate's sentence - silently
# destroying the one contract that exists precisely because the scaffold cannot
# see the task text. The placeholder must exist only at the genuine fill site,
# so the documented fill leaves the gate intact and the body appears once.
test_documented_global_replace_leaves_the_herdr_gate_intact() {
  local home id brief kind count content filled body
  home="$TMP_ROOT/task-fill-site-home"
  mkdir -p "$home/data"
  body='Restart the herdr session, then profile it'
  for kind in ship scout; do
    id="brief-fill-site-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind brief was not scaffolded"
    count=$(grep -c -F '{TASK}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {TASK} fill site, found $count"
    content=$(cat "$brief")
    filled=${content//'{TASK}'/$body}
    count=$(printf '%s\n' "$filled" | grep -c -F "$body")
    [ "$count" = 1 ] \
      || fail "$kind brief: the documented global {TASK} replace duplicated the task body $count times"
    printf '%s\n' "$filled" | grep -qF 'this scaffold cannot inspect the task text' \
      || fail "$kind brief: the Herdr safety gate did not survive the documented global replace"
  done
  pass "fm-brief.sh: the documented {TASK} fill cannot corrupt the Herdr safety gate"
}

test_secondmate_no_projects_charter() {
  local home brief status
  home="$TMP_ROOT/no-projects-home"
  mkdir -p "$home/data"

  # The deliberate --no-projects signal scaffolds a valid project-less charter for
  # a domain whose subject is the firstmate repo itself (no clones needed).
  FM_HOME="$home" FM_SECONDMATE_CHARTER='firstmate self-development' \
    FM_SECONDMATE_SCOPE='firstmate repo work' \
    "$ROOT/bin/fm-brief.sh" fdev --secondmate --no-projects >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "--no-projects secondmate brief should exit 0"
  brief="$home/data/fdev/brief.md"
  assert_present "$brief" "project-less charter was not scaffolded"
  assert_grep "# Project clones" "$brief" "project-less charter dropped the Project clones heading"
  assert_grep "None. This is a project-less domain" "$brief" \
    "project-less charter did not render a sensible no-clones note"
  assert_grep "its crews take pooled worktrees of that repo" "$brief" \
    "project-less charter operating model lost the pooled-worktree note"
  assert_no_grep "The projects above are local clones" "$brief" \
    "project-less charter kept the with-projects operating-model line"
  assert_grep 'working [key=<work-slug>]' "$brief" \
    "secondmate charter did not key material routed-work phases"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter did not close a quietly ended routed-work phase"
  assert_grep 'use the same key on its later' "$brief" \
    "secondmate charter did not supersede working phases with later states"
  if grep -nE '^-[[:space:]]*$' "$brief" >/dev/null; then
    fail "project-less charter left a stray empty project bullet"
  fi

  # Accidental omission (no projects, no signal) still fails loudly, writing nothing.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops --secondmate >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "secondmate brief with no projects and no --no-projects must fail"
  assert_absent "$home/data/oops/brief.md" "loud-failure secondmate brief still wrote a file"

  # --no-projects is mutually exclusive with a project list.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops2 --secondmate --no-projects alpha >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects combined with a project list must fail"

  # --no-projects applies only to secondmate charters, never a ship/scout brief.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oops3 somerepo --no-projects >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects on a ship brief must fail"

  pass "fm-brief.sh: --no-projects scaffolds a project-less charter and guards misuse"
}

test_secondmate_marked_request_reporting_contract() {
  local home brief
  home="$TMP_ROOT/marked-request-reporting-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=paused \
    FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" marked-request-reporting --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/marked-request-reporting/brief.md"

  assert_grep 'A marked request requires one correlated answer after the work' "$brief" \
    "secondmate charter did not require the correlated answer after the work"
  assert_grep 'does not require a separate receipt or start acknowledgement' "$brief" \
    "secondmate charter did not reject a separate receipt/start acknowledgement"
  assert_grep "Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started." "$brief" \
    "secondmate charter did not forbid a generic working acknowledgement"
  assert_no_grep "Give every routed-work phase a stable key: open it with \`working" "$brief" \
    "secondmate charter retained the unconditional working opener"
  assert_grep 'When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above' "$brief" \
    "secondmate charter did not limit keyed phases to reportable material changes"
  assert_grep "If its first reportable event is \`working [key=<work-slug>]: {material phase}\`" "$brief" \
    "secondmate charter lost keyed working syntax for a reportable material phase"
  assert_grep "use the same key on its later \`paused\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event" "$brief" \
    "secondmate charter lost same-key closure for a reportable material phase"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter lost resolved closure for a keyed material phase"

  assert_grep 'include that exact token in your parent status reply' "$brief" \
    "secondmate charter lost correlated parent results"
  assert_grep 'For a terse result, a status line is the whole answer.' "$brief" \
    "secondmate charter lost terse result reporting"
  assert_grep 'append a status line that points to that doc' "$brief" \
    "secondmate charter lost detailed document pointers"
  assert_grep 'Report only true captain-relevant outcomes or a declared external wait' "$brief" \
    "secondmate charter lost declared external waits"
  assert_grep 'a captain decision, a real blocker, a failure, work ready for review, or work you landed' "$brief" \
    "secondmate charter lost decisions, blockers, failures, ready outcomes, or landed work"
  # Under standing merge authority nothing is ever "ready for review", so the
  # landed merge is the trigger a charter without this line silently omits.
  assert_grep 'a merge you performed yourself under standing merge authority and one the captain merged on the forge' "$brief" \
    "secondmate charter did not name a landed merge as a reporting trigger"
  assert_grep 'States: working, needs-decision, blocked, paused, done, failed.' "$brief" \
    "secondmate charter changed the preserved status vocabulary"
  pass "fm-brief.sh: marked requests avoid generic acknowledgements and preserve material reporting"
}

# The steering doorbell names "$FM_TASK_INBOX" and the short inbox name, so the
# generated brief's full inbox path is the fallback for a worker launched
# without that export: every scaffold kind must keep it, with the same
# list/ack-by-mv contract the doorbell states.
test_inbox_section_stays_consistent_with_the_doorbell() {
  local home id kind brief state
  home="$TMP_ROOT/inbox-section-home"
  write_registry "$home"
  mkdir -p "$home/state"; state="$home/state"
  for kind in ship scout secondmate; do
    id="inbox-$kind-a1"
    case "$kind" in
      ship) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1 ;;
      scout) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null 2>&1 ;;
      secondmate) FM_HOME="$home" FM_SECONDMATE_CHARTER=x "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1 ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind: brief was not scaffolded"
    assert_grep "durable message files in '$state/$id.inbox'" "$brief" "$kind: brief lost the full inbox path fallback"
    assert_grep "list '$state/$id.inbox'/*.msg" "$brief" "$kind: brief lost the list instruction"
    assert_grep "numeric order" "$brief" "$kind: brief lost the ordered-processing rule"
    assert_grep "mv '$state/$id.inbox'/NNN.msg '$state/$id.inbox'/handled/" "$brief" "$kind: brief lost the handled/ acknowledgement"
  done
  pass "fm-brief.sh: every scaffold keeps the full inbox path and ack contract the doorbell relies on"
}

test_secondmate_directory_paths_are_absolute_and_output_is_stable() {
  local root home data_override state_override brief baseline err status
  root="$TMP_ROOT/relative-directory-inputs"
  mkdir -p "$root"
  root=$(cd "$root" && pwd -P)
  home="$root/home"
  data_override="$root/data-override"
  state_override="$root/state-override"
  mkdir -p "$home/data" "$home/state" "$data_override" "$state_override" \
    "$root/cdpath/home/data" "$root/cdpath/home/state" \
    "$root/cdpath/data-override" "$root/cdpath/state-override"

  brief="$home/data/relative-home/brief.md"
  FM_HOME="$home" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-home-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME=home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_HOME changed charter bytes compared with the same absolute home"
  assert_grep ">> '$home/state/relative-home.status'" "$brief" \
    "relative FM_HOME did not render an absolute secondmate status path"

  brief="$home/data/relative-state/brief.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-state-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_STATE_OVERRIDE=state-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_STATE_OVERRIDE changed charter bytes compared with the same absolute state directory"
  assert_grep ">> '$state_override/relative-state.status'" "$brief" \
    "relative FM_STATE_OVERRIDE did not render an absolute secondmate status path"

  brief="$data_override/relative-data/brief.md"
  FM_HOME="$home" FM_DATA_OVERRIDE="$data_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-data-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_DATA_OVERRIDE=data-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_DATA_OVERRIDE changed charter bytes compared with the same absolute data directory"
  assert_grep ">> '$home/state/relative-data.status'" "$brief" \
    "relative FM_DATA_OVERRIDE changed the absolute default status path"

  err="$root/unresolved.err"
  (
    cd "$root" || exit 1
    FM_HOME=missing-home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-home --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_HOME must fail"
  assert_grep "FM_HOME directory cannot be resolved: missing-home" "$err" \
    "unresolved relative FM_HOME did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_STATE_OVERRIDE=missing-state FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-state --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_STATE_OVERRIDE must fail"
  assert_grep "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" "$err" \
    "unresolved relative FM_STATE_OVERRIDE did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_DATA_OVERRIDE=missing-data FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-data --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_DATA_OVERRIDE must fail"
  assert_grep "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" "$err" \
    "unresolved relative FM_DATA_OVERRIDE did not fail loudly"

  pass "fm-brief.sh: relative directory inputs ignore CDPATH, render stable absolute charter paths, or fail loudly"
}

test_herdr_lab_contract_applies_to_scouts_but_not_secondmates() {
  local home brief status=0
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"

  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops "$ROOT/bin/fm-brief.sh" herdr-secondmate --secondmate firstmate --herdr-lab >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "secondmate --herdr-lab must be rejected"
  assert_absent "$home/data/herdr-secondmate/brief.md" \
    "rejected secondmate --herdr-lab still wrote a brief"
  pass "fm-brief.sh: Herdr lab contract covers scouts and rejects secondmate misuse"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship scout secondmate; do
    id="brief-pause-verb-$kind"
    case "$kind" in
      ship)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
      secondmate)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
      "$kind brief did not render the configured pause verb in its states list"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
    assert_grep 'a blocker or wait clears' "$brief" \
      "$kind brief did not require durable resolution when a blocker clears"
    assert_grep 'even when the answer is what started that work' "$brief" \
      "$kind brief did not warn that an answer-started done/working never closes a decision"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_scout_and_secondmate_load_captain_hold_policy() {
  local home scout charter
  home="$TMP_ROOT/captain-hold-policy-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" sample-investigation sample --scout >/dev/null 2>&1
  scout="$home/data/sample-investigation/brief.md"
  assert_grep "$ROOT/.agents/skills/captain-hold-lifecycle/SKILL.md" "$scout" \
    "scout brief did not load the unresolved-decision policy before done"
  assert_grep "pass its shared completion gate for the report and any visual review" "$scout" \
    "scout brief did not cross-reference visual-review completion"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SECONDMATE_CHARTER='sample reviews' \
    "$ROOT/bin/fm-brief.sh" sample-mate --secondmate --no-projects >/dev/null 2>&1
  charter="$home/data/sample-mate/brief.md"
  assert_grep "load \`captain-hold-lifecycle\`" "$charter" \
    "secondmate charter did not load the shared decision policy for detailed investigations"
  pass "fm-brief.sh: investigation and visual-review completions load the shared decision policy"
}

# Every scaffold that tells a worker to commit must pin the repository's own git
# identity and forbid overriding author or committer, so a worker cannot leak an
# agent name into a delivered commit. Ship briefs deliver commits and scout
# briefs make scratch commits; a secondmate charter is not a task brief.
test_commit_identity_rule_in_briefs() {
  local home id mode brief count
  home="$TMP_ROOT/commit-identity-home"
  mkdir -p "$home/data"
  for id_mode in "brief-ident-nm-c1:no-mistakes" "brief-ident-dpr-c2:direct-PR" "brief-ident-lo-c3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "$mode: ship scaffold exited non-zero"
    brief="$home/data/$id/brief.md"
    count=$(grep -cF "Commit only with the repository's configured git identity" "$brief" || true)
    [ "$count" -eq 1 ] || fail "$mode: commit-identity rule appeared $count times, expected exactly once"
    assert_grep "never override the author or committer" "$brief" \
      "$mode: commit-identity rule omitted the author/committer prohibition"
    assert_grep "\`GIT_AUTHOR_*\`/\`GIT_COMMITTER_*\`" "$brief" \
      "$mode: commit-identity rule omitted the environment-variable overrides"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ident-scout-c4 alpha --scout >/dev/null 2>&1 \
    || fail "scout scaffold exited non-zero"
  brief="$home/data/brief-ident-scout-c4/brief.md"
  assert_grep "make scratch commits freely" "$brief" "scout brief no longer permits scratch commits"
  count=$(grep -cF "Commit only with the repository's configured git identity" "$brief" || true)
  [ "$count" -eq 1 ] || fail "scout: commit-identity rule appeared $count times, expected exactly once"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-ident-sm-c5 --secondmate alpha >/dev/null 2>&1 \
    || fail "secondmate scaffold exited non-zero"
  assert_no_grep "Commit only with the repository's configured git identity" \
    "$home/data/brief-ident-sm-c5/brief.md" \
    "secondmate charter must not carry the crewmate commit rule"
  pass "fm-brief: commit-identity rule is present once in every commit-capable scaffold"
}

# Scout and secondmate paths still scaffold well-formed briefs.
test_scout_and_secondmate_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"
  assert_no_grep "# Acceptance criteria" "$brief" "scout brief must not gain the ship evidence contract"
  assert_absent "$BRIEF_HOME/data/brief-scout-q6/evidence.jsonl" "scout scaffold created a ship evidence ledger"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-sm-q6 --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-sm-q6/brief.md"
  assert_present "$brief" "secondmate charter was not scaffolded"
  assert_grep "persistent second mate" "$brief" \
    "secondmate charter must declare its role"
  pass "fm-brief: scout and secondmate code paths still scaffold well-formed briefs"
}
# The bounded read-only scouting delegation contract is standard on ship and
# scout scaffolds (one shared section), names the bundled OMP scout agent, and
# keeps edits, verification, and receipts in the worker's main trajectory. A
# secondmate charter is not a task brief and stays free of it.
test_scouting_delegation_section_in_ship_and_scout() {
  local home brief
  home="$TMP_ROOT/scouting-section/home"
  mkdir -p "$home/data"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-scoutsec-s1 alpha --mode direct-PR >/dev/null 2>&1 \
    || fail "ship scaffold for scouting section exited non-zero"
  brief="$home/data/brief-scoutsec-s1/brief.md"
  assert_grep "# Delegating read-only scouting" "$brief" \
    "ship brief missing the scouting delegation section"
  assert_grep "omp agents unpack" "$brief" \
    "ship brief missing the bundled OMP subagent surface"
  assert_grep "\`scout\` is read-only" "$brief" \
    "ship brief missing the read-only scout agent name"
  assert_grep "keep every edit, verification run, and evidence receipt in your own main trajectory" "$brief" \
    "ship brief missing the main-trajectory accountability contract"
  assert_grep "integrating and verifying their output" "$brief" \
    "ship brief missing the worker-accountability statement"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-scoutsec-s2 alpha --scout >/dev/null 2>&1 \
    || fail "scout scaffold for scouting section exited non-zero"
  brief="$home/data/brief-scoutsec-s2/brief.md"
  assert_grep "# Delegating read-only scouting" "$brief" \
    "scout brief missing the scouting delegation section"
  assert_grep "integrating and verifying their output" "$brief" \
    "scout brief missing the worker-accountability statement"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-scoutsec-s3 --secondmate alpha >/dev/null 2>&1 \
    || fail "secondmate scaffold for scouting section exited non-zero"
  assert_no_grep "# Delegating read-only scouting" "$home/data/brief-scoutsec-s3/brief.md" \
    "secondmate charter leaked the task scouting section"

  pass "fm-brief: ship and scout briefs carry the scouting delegation contract; charters do not"
}


test_concurrent_ship_scaffold_has_one_owner() {
  local home id=brief-concurrent-owner target first second successes=0 leftovers
  home="$TMP_ROOT/concurrent-owner/home"
  target="$home/data/$id"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR \
    > "$home/first.out" 2>&1 &
  first=$!
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR \
    > "$home/second.out" 2>&1 &
  second=$!
  if wait "$first"; then successes=$((successes + 1)); fi
  if wait "$second"; then successes=$((successes + 1)); fi
  [ "$successes" -eq 1 ] || fail "concurrent ship scaffolds did not produce exactly one owner"
  assert_present "$target/brief.md" "winning scaffold lost its brief"
  assert_present "$target/evidence.jsonl" "winning scaffold lost its evidence ledger"
  assert_present "$target/.evidence.lock" "winning scaffold lost its evidence lock"
  assert_grep 'Delivery contract: mode=direct-PR' "$target/brief.md" "winning scaffold brief was incomplete"
  leftovers=$(find "$target" -name '.brief.owner.*' -print)
  [ -z "$leftovers" ] || fail "completed scaffold retained brief ownership artifacts: $leftovers"
  pass "fm-brief: concurrent ship scaffolds preserve one complete owner"
}

test_ship_scaffold_rejects_destination_swap_and_retries_cleanly() {
  local home id=brief-destination-swap modules ready release outside pid rc leftovers
  home="$TMP_ROOT/destination-swap/home"
  modules="$TMP_ROOT/destination-swap/modules"
  ready="$TMP_ROOT/destination-swap/ready"
  release="$TMP_ROOT/destination-swap/release"
  outside="$TMP_ROOT/destination-swap/outside"
  mkdir -p "$home/data" "$modules" "$outside"
  printf 'sentinel\n' > "$outside/keep"
  cat > "$modules/HoldScaffoldRename.pm" <<'PERL'
package HoldScaffoldRename;
use strict;
use warnings;
BEGIN {
  *CORE::GLOBAL::rename = sub ($$) {
    if (defined($ENV{FM_SCAFFOLD_DEST}) && $_[1] eq $ENV{FM_SCAFFOLD_DEST} && $_[0] =~ /^\./) {
      open(my $ready, ">", $ENV{FM_SCAFFOLD_READY}) or die "ready: $!";
      close($ready) or die "ready close: $!";
      select(undef, undef, undef, 0.01) until -e $ENV{FM_SCAFFOLD_RELEASE};
    }
    return CORE::rename($_[0], $_[1]);
  };
}
1;
PERL
  PERL5LIB="$modules" PERL5OPT=-MHoldScaffoldRename FM_SCAFFOLD_DEST="$id" \
    FM_SCAFFOLD_READY="$ready" FM_SCAFFOLD_RELEASE="$release" FM_HOME="$home" \
    "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR > "$home/swap.out" 2> "$home/swap.err" &
  pid=$!
  while [ ! -e "$ready" ]; do
    kill -0 "$pid" 2>/dev/null || fail "ship scaffold exited before its atomic publication boundary"
  done
  ln -s "$outside" "$home/data/$id"
  : > "$release"
  set +e
  wait "$pid"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "ship scaffold published through a replaced destination"
  [ "$(cat "$outside/keep")" = sentinel ] || fail "ship scaffold changed the redirected destination"
  [ "$(find "$outside" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" -eq 1 ] \
    || fail "ship scaffold created evidence through the redirected destination"
  leftovers=$(find "$home/data" -maxdepth 1 -name ".$id.scaffold.*" -print)
  [ -z "$leftovers" ] || fail "refused ship scaffold left staging artifacts"
  rm "$home/data/$id"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR >/dev/null \
    || fail "ship scaffold retry failed after an interrupted publication"
  assert_present "$home/data/$id/brief.md" "ship scaffold retry did not publish the brief"
  assert_present "$home/data/$id/evidence.jsonl" "ship scaffold retry did not publish the ledger"
  assert_present "$home/data/$id/.evidence.lock" "ship scaffold retry did not publish the lock"
  pass "fm-brief: ship evidence publication is atomic and retryable"
}

# The completion-reporting contract (AC1): every generated ship and scout brief
# must carry the bounded terminal/paused status requirement, name the
# idle-with-open-work escalation the watcher enforces, and pin the
# artifact-bearing done: shape for its delivery mode. FM_IDLE_OPEN_WORK_SECS
# overrides the emitted bound in both the brief and the watcher.
test_completion_boundary_contract_in_briefs() {
  local home id mode brief bound
  home="$TMP_ROOT/boundary-home"
  write_registry "$home"

  for id_mode in "brief-bound-nm:no-mistakes" "brief-bound-dpr:direct-PR" "brief-bound-lo:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1 \
      || fail "$id: ship brief did not scaffold"
    brief="$home/data/$id/brief.md"
    bound=$(sed -n 's/.*landing within \([0-9][0-9]*\)s of turn-end.*/\1/p' "$brief")
    case "$bound" in ''|*[!0-9]*) fail "$id: brief did not emit a numeric completion-reporting bound" ;; esac
    assert_grep "landing within ${bound}s of turn-end" "$brief" \
      "$id: brief did not quote its completion-reporting bound"
    assert_grep "never end on silence or a bare \`working:\`" "$brief" \
      "$id: brief omitted the no-silent-turn-end rule"
    assert_grep "idle-with-open-work" "$brief" \
      "$id: brief did not name the watcher's escalation reason"
    assert_grep "teardown refuse a" "$brief" \
      "$id: brief omitted the artifact enforcement consequence"
    assert_grep "that carries none" "$brief" \
      "$id: brief omitted the artifact enforcement consequence"
    case "$mode" in
      local-only)
        assert_grep "must carry the \`ready in branch\` marker" "$brief" \
          "$id: local-only brief did not pin the branch marker as the artifact"
        ;;
      *)
        assert_grep "must carry the PR URL" "$brief" \
          "$id: $mode brief did not pin the PR URL as the artifact"
        ;;
    esac
  done

  # The scout brief carries the same boundary contract, with the report path as
  # its delivery artifact.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-bound-scout alpha --scout >/dev/null 2>&1 \
    || fail "scout brief did not scaffold"
  brief="$home/data/brief-bound-scout/brief.md"
  bound=$(sed -n 's/.*landing within \([0-9][0-9]*\)s of turn-end.*/\1/p' "$brief")
  case "$bound" in ''|*[!0-9]*) fail "scout brief did not emit a numeric completion-reporting bound" ;; esac
  assert_grep "landing within ${bound}s of turn-end" "$brief" \
    "scout brief did not quote its completion-reporting bound"
  assert_grep "idle-with-open-work" "$brief" \
    "scout brief did not name the watcher's escalation reason"
  assert_grep "must name the" "$brief" \
    "scout brief did not pin the report path as the artifact"
  assert_grep "report path" "$brief" \
    "scout brief did not pin the report path as the artifact"
  assert_grep "done: {one-line conclusion} - report at data/brief-bound-scout/report.md" "$brief" \
    "scout brief's done: instruction did not carry the report path"

  # FM_IDLE_OPEN_WORK_SECS flows into the quoted bound so an operator-tuned
  # watcher and its briefs cannot drift apart.
  FM_HOME="$home" FM_IDLE_OPEN_WORK_SECS=432 "$ROOT/bin/fm-brief.sh" \
    brief-bound-tuned some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "tuned-bound brief did not scaffold"
  assert_grep "landing within 432s of turn-end" "$home/data/brief-bound-tuned/brief.md" \
    "FM_IDLE_OPEN_WORK_SECS did not reach the generated brief"
  pass "fm-brief.sh: ship and scout briefs carry the bounded completion contract"
}

# When the ship task's repo argument resolves to a checkout of the same git
# repository as this code root, the scaffold appends the reserved AC99
# verification criterion (targeted local tests plus lint, CI owns broad
# regression - per .no-mistakes.yaml) as the last criterion; every other repo's
# scaffold stays free of it. fm-receipt-check.sh must parse the result.
# The PR-body and review-manifest contract bin/fm-review-manifest.sh verifies
# must reach every worker that opens a PR, and only those.
test_ship_brief_carries_the_pr_body_contract() {
  local home id brief mode
  home="$TMP_ROOT/pr-body-home"
  write_registry "$home"
  for mode in direct-PR no-mistakes; do
    id="brief-pr-body-${mode}"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode "$mode" >/dev/null 2>&1 \
      || fail "$mode brief scaffold failed"
    brief="$home/data/$id/brief.md"
    assert_grep "the \`pr\` skill at \`~/.agents/skills/pr/SKILL.md\`" "$brief" \
      "$mode brief lost the pr-skill rewrite step"
    assert_grep "## Review follow-up" "$brief" \
      "$mode brief lost the review follow-up table"
    assert_grep "fixed <sha>" "$brief" \
      "$mode brief lost the fixed-sha disposition"
    assert_grep "declined: <reason>" "$brief" \
      "$mode brief lost the declined disposition"
    assert_grep "deferred: <issue url>" "$brief" \
      "$mode brief lost the deferred disposition"
    assert_grep "pullrequestreview-<id>" "$brief" \
      "$mode brief lost the review key format"
    assert_grep "a review id mentioned only in prose proves nothing" "$brief" \
      "$mode brief lost the prose-is-not-coverage rule"
    assert_grep "Do not reply publicly to a review unless this brief authorizes public comments." "$brief" \
      "$mode brief lost the public-reply boundary"
  done
  id="brief-pr-body-no-mistakes"
  brief="$home/data/$id/brief.md"
  assert_grep "Keep No-Mistakes' \`## Pipeline\` section" "$brief" \
    "no-mistakes brief lost the verbatim pipeline-section rule"
  id="brief-pr-body-local"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_no_grep "## Review follow-up" "$brief" \
    "local-only brief carried a PR review manifest it never opens a PR for"
  assert_no_grep "pr\` skill" "$brief" \
    "local-only brief carried the PR-body rewrite step"
  pass "fm-brief.sh: PR modes carry the PR-body and review-manifest contract, local-only does not"
}

test_firstmate_repo_ship_brief_prefills_verification_criterion() {
  local home brief filled criteria out status other_repo mode non_git_root
  home="$TMP_ROOT/firstmate-ac99-home"
  mkdir -p "$home/data"

  for mode in no-mistakes direct-PR; do
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-fm-ac99-$mode" "$ROOT" --mode "$mode" 2>&1); status=$?
    expect_code 0 "$status" "firstmate-repo $mode brief should scaffold"
    assert_contains "$out" "AC99 is pre-filled" \
      "firstmate-repo scaffold did not announce the pre-filled AC99"
    assert_contains "$out" "replace {TASK} and every {ACCEPTANCE CRITERION}" \
      "firstmate-repo scaffold dropped the placeholder-replacement instruction"
    brief="$home/data/brief-fm-ac99-$mode/brief.md"
    # shellcheck disable=SC2016 # Literal backticks must remain unexpanded.
    assert_grep '- AC99: changed tests green via `bin/fm-test-run.sh --changed` and `FM_LINT_JOBS=1 bin/fm-lint.sh` clean, recorded as an evidence line naming the branch head before the implementation-complete report;' "$brief" \
      "firstmate-repo AC99 cannot be evidenced before PR creation"
    assert_grep 'broad regression is owned by the PR GitHub CI per .no-mistakes.yaml' "$brief" \
      "firstmate-repo AC99 did not identify CI as the broad regression owner"
    assert_no_grep 'checks-green PR-ready gate' "$brief" \
      "firstmate-repo AC99 claimed CI enforcement across all PR paths"
    assert_grep 'no local full-suite run is required' "$brief" \
      "firstmate-repo AC99 did not exclude local full-suite runs"
    assert_no_grep 'CI run URL' "$brief" \
      "firstmate-repo AC99 still requires a pre-validation CI receipt"
    [ "$(grep -oE '^- AC[0-9]+' "$brief" | tail -1)" = "- AC99" ] \
      || fail "AC99 is not the last acceptance criterion in the firstmate-repo brief"
    [ "$(grep -n -- '- AC1:' "$brief" | head -1 | cut -d: -f1)" -lt \
      "$(grep -n -- '- AC99:' "$brief" | cut -d: -f1)" ] \
      || fail "AC99 did not appear after the AC1 scaffold line"

    filled="$TMP_ROOT/brief-fm-ac99-$mode-filled.md"
    sed 's/{ACCEPTANCE CRITERION}/the change works as specified/' "$brief" > "$filled"
    "$ROOT/bin/fm-receipt-check.sh" --parse-criteria "$filled" --require AC99 >/dev/null 2>&1 \
      || fail "fm-receipt-check --require AC99 rejected the filled firstmate brief"
    criteria=$("$ROOT/bin/fm-receipt-check.sh" --parse-criteria "$filled") \
      || fail "fm-receipt-check could not parse the filled firstmate brief"
    printf '%s\n' "$criteria" | cut -f1 | grep -Fx AC1 >/dev/null \
      || fail "parsed criteria lost AC1"
    printf '%s\n' "$criteria" | cut -f1 | grep -Fx AC99 >/dev/null \
      || fail "parsed criteria lost AC99"
  done

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-fm-ac99-lo "$ROOT" --mode local-only 2>&1); status=$?
  expect_code 0 "$status" "firstmate-repo local-only brief should scaffold"
  brief="$home/data/brief-fm-ac99-lo/brief.md"
  # shellcheck disable=SC2016 # Literal backticks must remain unexpanded.
  assert_grep '- AC99: changed tests green via `bin/fm-test-run.sh --changed`' "$brief" \
    "firstmate-repo local-only brief missing the AC99 verification criterion"
  assert_grep 'ready in branch' "$brief" \
    "local-only AC99 did not bind evidence to the branch-ready report"
  assert_no_grep 'GitHub CI' "$brief" \
    "local-only AC99 referenced CI that a local-only delivery never runs"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-fm-ac99-bare some-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "bare-name ship brief did not scaffold"
  assert_no_grep 'AC99' "$home/data/brief-fm-ac99-bare/brief.md" \
    "bare project name gained the firstmate-only AC99 criterion"

  other_repo="$TMP_ROOT/unrelated-repo"
  mkdir -p "$other_repo"
  git -C "$other_repo" init -q
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-fm-ac99-other "$other_repo" --mode no-mistakes >/dev/null 2>&1 \
    || fail "foreign-repo ship brief did not scaffold"
  assert_no_grep 'AC99' "$home/data/brief-fm-ac99-other/brief.md" \
    "a checkout of a different repository gained the firstmate-only AC99 criterion"

  non_git_root="$TMP_ROOT/non-git-code-root"
  mkdir -p "$non_git_root"
  cp -R "$ROOT/bin" "$non_git_root/bin"
  GIT_CEILING_DIRECTORIES="$TMP_ROOT" FM_HOME="$home" FM_ROOT_OVERRIDE="$non_git_root" \
    "$non_git_root/bin/fm-brief.sh" brief-fm-ac99-non-git "$non_git_root" --mode no-mistakes >/dev/null 2>&1 \
    || fail "non-git code-root ship brief did not scaffold"
  assert_no_grep 'AC99' "$home/data/brief-fm-ac99-non-git/brief.md" \
    "physical equality without Git identity gained the firstmate-only AC99 criterion"

  pass "fm-brief.sh: firstmate-repo ship briefs pre-fill AC99, other repos stay unchanged"
}

# A screen-change task cannot reach PR-ready without before and after
# screenshots: the flag declares the two reserved criteria the receipt check
# enforces, and --mark-screen-change adds the same two lines to a brief that was
# scaffolded without it, once, without overriding a task's own AC97 or AC98.
test_screen_change_criteria_are_declared_and_markable() {
  local home brief out status before
  home="$TMP_ROOT/screen-change-home"
  mkdir -p "$home/data" "$home/state"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-screen-s1 "$ROOT" --mode no-mistakes --screen-change 2>&1); status=$?
  expect_code 0 "$status" "a --screen-change ship brief should scaffold"
  assert_contains "$out" "AC97 and AC98 are the screen-change screenshot criteria" \
    "the scaffold did not announce the screen-change criteria"
  brief="$home/data/brief-screen-s1/brief.md"
  assert_grep '- AC97: Screen change before: ' "$brief" "the marked brief lacks the before criterion"
  assert_grep '- AC98: Screen change after: ' "$brief" "the marked brief lacks the after criterion"
  [ "$(grep -oE '^- AC[0-9]+' "$brief" | tail -1)" = "- AC99" ] \
    || fail "AC99 must stay the last criterion in a marked firstmate brief"
  sed -i.bak 's/{ACCEPTANCE CRITERION}/the change works/' "$brief"
  "$ROOT/bin/fm-receipt-check.sh" --parse-criteria "$brief" --require AC98 >/dev/null \
    || fail "the receipt check must parse the marked brief"
  fm_write_meta "$home/state/brief-screen-s1.meta" "kind=ship" "mode=no-mistakes"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --mark-screen-change brief-screen-s1)
  [ "$out" = unchanged ] || fail "marking an already marked brief must change nothing (got: $out)"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-screen-s2 some-proj --mode direct-PR >/dev/null || fail "plain brief should scaffold"
  brief="$home/data/brief-screen-s2/brief.md"
  assert_no_grep '- AC97: Screen change before:' "$brief" "an unmarked brief must not carry screen-change criteria"
  assert_grep 'fm-brief.sh --mark-screen-change brief-screen-s2' "$brief" \
    "every ship brief must tell its worker how to mark a screen change"
  sed -i.bak 's/{ACCEPTANCE CRITERION}/the change works/' "$brief"
  fm_write_meta "$home/state/brief-screen-s2.meta" "kind=ship" "mode=direct-PR"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --mark-screen-change brief-screen-s2) || fail "marking a plain brief must work"
  [ "$out" = "added AC97 AC98" ] || fail "marking must add both criteria (got: $out)"
  [ "$(grep -c '^- AC9[78]: Screen change ' "$brief")" = 2 ] || fail "the marked brief must declare both criteria once"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-screen-s3 some-proj --mode direct-PR >/dev/null || fail "plain brief should scaffold"
  brief="$home/data/brief-screen-s3/brief.md"
  awk '$0 == "- AC1: {ACCEPTANCE CRITERION}" { print "- AC1: the change works"; print "- AC97: the task owns this id"; next } { print }' \
    "$brief" > "$brief.new" && mv "$brief.new" "$brief"
  fm_write_meta "$home/state/brief-screen-s3.meta" "kind=ship" "mode=direct-PR"
  before=$(cat "$brief")
  status=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --mark-screen-change brief-screen-s3 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "marking must refuse a brief whose AC97 means something else"
  assert_contains "$out" "AC97 is already declared with different text" "the conflict refusal must name the id"
  [ "$(cat "$brief")" = "$before" ] || fail "a refused mark must leave the brief unchanged"
  pass "fm-brief.sh: --screen-change declares the screenshot criteria and --mark-screen-change adds them once"
}

# A live-ops brief declares each long step's budget through --budget: the
# scaffold writes the Budget lines bin/fm-budget.sh parses plus the wrapper
# command that enforces them, and refuses a budget with no stop action unless
# it carries the captain-approved escalate-only marker.
test_live_ops_budget_scaffold_and_refusal() {
  local home brief out status rows
  home="$TMP_ROOT/budget-home"
  mkdir -p "$home/data" "$home/state"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-budget-s1 some-proj --mode direct-PR \
    --budget 'redis 30m stop-command systemctl stop redis-rebuild' \
    --budget='release 20m escalate-only 2026-12-11 captain: "no supported abort, let it finish"' 2>&1); status=$?
  expect_code 0 "$status" "a ship brief with valid budgets should scaffold: $out"
  brief="$home/data/brief-budget-s1/brief.md"
  assert_grep '# Live-ops budgets' "$brief" "the live-ops brief lacks its budget section"
  rows=$("$ROOT/bin/fm-budget.sh" parse "$brief") || fail "the scaffolded Budget lines must parse"
  assert_equals "redis	1800	command	systemctl stop redis-rebuild
release	1200	escalate-only	2026-12-11 captain: \"no supported abort, let it finish\"" "$rows" \
    "the scaffolded brief must declare exactly the requested budgets"
  assert_grep "fm-budget.sh' run brief-budget-s1 <step> -- <command...>" "$brief" \
    "the live-ops brief must name the deadline wrapper command"

  status=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-budget-s2 some-proj --scout --budget 'redis 30m' 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a budget with no stop action must be refused"
  assert_contains "$out" "names no stop action" "the refusal must say the stop action is missing"
  assert_absent "$home/data/brief-budget-s2/brief.md" "a refused budget must leave no brief behind"
  pass "fm-brief.sh: --budget scaffolds parseable live-ops budgets and refuses one with no stop action"
}

# Release-family brief templates (--template): InfoConnect's four release steps
# scaffold from tracked data files instead of hand-copied briefs. The fixture
# profile carries values no real release ever had, so the size-block assertions
# prove the numbers came from the project clone's qa/dev-size-profile.json read
# at scaffold time, not from the template files.
make_release_template_home() {  # <home>
  local home=$1
  mkdir -p "$home/data" "$home/state" "$home/projects/infoconnect-search-engine/qa"
  cat > "$home/projects/infoconnect-search-engine/qa/dev-size-profile.json" <<'EOF'
{
  "schema": "ic-qa/size-profile-v1",
  "measured_at": "2026-12-11",
  "release": "v0.12.0 fixture",
  "manifests": 411,
  "points": {"content": 1111, "fuzzy": 2222, "metadata": 3333, "manifest": 411},
  "points_total": 7077,
  "measured_steps_seconds": {"build": 1883, "cutover_drain": 363, "backup": 1540, "payload_indexes": 23, "cutover": 75, "outage": 2006}
}
EOF
}

# AC1: one command scaffolds each of the four InfoConnect release briefs, with
# the size and step-time block filled from qa/dev-size-profile.json.
test_release_templates_scaffold_all_four_with_size_profile() {
  local home brief out status template rows
  home="$TMP_ROOT/release-templates-ac1"
  make_release_template_home "$home"
  for template in ic-dev-deploy ic-prod-deploy ic-boat-qa ic-tag; do
    if [ "$template" = ic-dev-deploy ] || [ "$template" = ic-prod-deploy ]; then
      out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-tpl-$template" --template "$template" \
        --budget 'cutover 40m stop-signal TERM' 2>&1); status=$?
    else
      out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-tpl-$template" infoconnect-search-engine \
        --template "$template" 2>&1); status=$?
    fi
    expect_code 0 "$status" "template $template should scaffold: $out"
    assert_contains "$out" "scout template $template" "the scaffold must name the template it used"
    brief="$home/data/brief-tpl-$template/brief.md"
    assert_present "$brief" "template $template left no brief.md"
    assert_grep '# Size and step-time profile' "$brief" "template $template lacks the size block"
    assert_grep 'Manifests: 411' "$brief" "template $template did not fill Manifests from the profile"
    assert_grep 'content 1111, fuzzy 2222, metadata 3333, manifest 411 (total 7077)' "$brief" \
      "template $template did not fill per-lane points from the profile"
    assert_grep 'cutover_drain 363, backup 1540, outage 2006' "$brief" \
      "template $template did not fill drain, backup and outage times from the profile"
    assert_no_grep '{{' "$brief" "template $template left an unexpanded placeholder"
    [ "$(grep -cF '{TASK}' "$brief")" = 1 ] \
      || fail "template $template must keep exactly one {TASK} fill site"
    if [ "$template" = ic-dev-deploy ] || [ "$template" = ic-prod-deploy ]; then
      assert_grep '# Live-ops budgets' "$brief" "deploy template $template lacks its budget section"
      rows=$("$ROOT/bin/fm-budget.sh" parse "$brief") || fail "deploy template $template Budget lines must parse"
      assert_equals "cutover	2400	signal	TERM" "$rows" \
        "deploy template $template must declare exactly the requested budget"
    fi
  done
  assert_grep 'worktree of infoconnect-search-engine' "$home/data/brief-tpl-ic-dev-deploy/brief.md" \
    "an omitted repo must default to the manifest project"
  pass "fm-brief.sh: --template scaffolds all four release briefs with the profile-filled size block"
}

# AC2: deploy and Boat QA templates always carry the Console three-scope smoke
# section, with a fresh page load per scope, before/after screenshots, and the
# rollback trigger.
test_release_deploy_and_qa_templates_require_console_three_scope_smoke() {
  local home brief out status template scope
  home="$TMP_ROOT/release-templates-ac2"
  make_release_template_home "$home"
  for template in ic-dev-deploy ic-prod-deploy ic-boat-qa; do
    if [ "$template" = ic-boat-qa ]; then
      out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-smoke-$template" infoconnect-search-engine \
        --template "$template" 2>&1); status=$?
    else
      out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-smoke-$template" --template "$template" \
        --budget 'cutover 40m stop-signal TERM' 2>&1); status=$?
    fi
    expect_code 0 "$status" "template $template should scaffold: $out"
    brief="$home/data/brief-smoke-$template/brief.md"
    assert_grep '# Console three-scope smoke' "$brief" "template $template lacks the smoke section"
    for scope in Content Metadata Both; do
      assert_grep "$scope" "$brief" "template $template smoke section must name the $scope scope"
    done
  # shellcheck disable=SC2016 # Literal backticks must remain unexpanded.
    assert_grep 'headless `chrome-devtools-axi`' "$brief" \
      "template $template must drive the scopes through headless chrome-devtools-axi"
    assert_grep 'Fresh page load per scope' "$brief" \
      "template $template must require a fresh page load per scope"
    assert_grep 'appends text' "$brief" "template $template must state the reused-page append hazard"
    assert_grep 'before/after screenshots' "$brief" "template $template must require before/after screenshots"
    assert_grep 'Rollback trigger' "$brief" "template $template must carry the rollback trigger"
  done
  pass "fm-brief.sh: deploy and Boat QA templates carry the Console three-scope smoke section"
}

# AC3 (deploy half): a deploy template refuses to scaffold without at least one
# --budget, so budgets can never again be dropped by a hand-copied brief.
test_release_deploy_templates_refuse_missing_budget() {
  local home brief out status template
  home="$TMP_ROOT/release-templates-ac3"
  make_release_template_home "$home"
  for template in ic-dev-deploy ic-prod-deploy; do
    brief="$home/data/brief-nobudget-$template/brief.md"
    status=0
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-nobudget-$template" \
      --template "$template" 2>&1) || status=$?
    [ "$status" -ne 0 ] || fail "template $template scaffolded a deploy brief without --budget"
    assert_contains "$out" "requires at least one --budget" "the refusal must name the missing budget"
    assert_absent "$brief" "a refused deploy template must leave no brief behind"
  done
  pass "fm-brief.sh: deploy templates refuse to scaffold without --budget"
}

# AC3 (tag half): the tag template tags the QA'd commit only, after checking it
# is an ancestor of origin/main - never main HEAD - with post-QA docs fixes on
# main only.
test_release_tag_template_pins_qa_commit() {
  local home brief out status
  home="$TMP_ROOT/release-templates-tag"
  make_release_template_home "$home"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-tag-inv infoconnect-search-engine \
    --template ic-tag 2>&1); status=$?
  expect_code 0 "$status" "the tag template should scaffold without --budget: $out"
  brief="$home/data/brief-tag-inv/brief.md"
  assert_grep '# Tag invariant' "$brief" "the tag template lacks the tag invariant"
  assert_grep 'git merge-base --is-ancestor <qa-sha> origin/main' "$brief" \
    "the tag template must check the QA commit is an ancestor of origin/main"
  assert_grep "Tag the QA'd commit \`<qa-sha>\` only" "$brief" \
    "the tag template must tag the QA'd commit only"
  # shellcheck disable=SC2016 # Literal backticks must remain unexpanded.
  assert_grep 'Never tag `main` HEAD' "$brief" "the tag template must forbid tagging main HEAD"
  assert_grep 'origin/main` HEAD' "$brief" "the tag template must forbid tagging origin/main HEAD"
  # shellcheck disable=SC2016 # Literal backticks must remain unexpanded.
  assert_grep 'Post-QA docs fixes go to `main` only' "$brief" \
    "post-QA docs fixes must go to main only"
  pass "fm-brief.sh: the tag template pins the QA'd commit and forbids tagging main"
}

# The size block is read at scaffold time: a missing or incomplete profile
# refuses loudly instead of emitting a brief with a stale or empty block.
test_release_templates_refuse_without_size_profile() {
  local home brief out status profile
  home="$TMP_ROOT/release-templates-noprofile"
  mkdir -p "$home/data" "$home/state" "$home/projects/infoconnect-search-engine/qa"
  brief="$home/data/brief-noprofile/brief.md"
  status=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-noprofile infoconnect-search-engine \
    --template ic-tag 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a template scaffolded without a size profile"
  assert_contains "$out" "size profile" "the refusal must name the missing size profile"
  assert_absent "$brief" "a refused template must leave no brief behind"

  profile="$home/projects/infoconnect-search-engine/qa/dev-size-profile.json"
  cat > "$profile" <<'EOF'
{"schema": "ic-qa/size-profile-v1", "measured_at": "2026-12-11", "release": "v0.12.0 fixture", "manifests": 411, "points": {"content": 1, "fuzzy": 2, "metadata": 3, "manifest": 411}, "points_total": 417, "measured_steps_seconds": {"build": 1, "cutover_drain": 1, "backup": 2, "payload_indexes": 3, "cutover": 4}}
EOF
  brief="$home/data/brief-badprofile/brief.md"
  status=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-badprofile infoconnect-search-engine \
    --template ic-tag 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a template scaffolded with an incomplete size profile"
  assert_contains "$out" "outage" "the refusal must name the missing profile field"
  assert_absent "$brief" "a refused template must leave no brief behind"
  pass "fm-brief.sh: templates refuse without a complete size profile"
}

# A release template authorizes the side effects its step exists for: the tag
# push and the deploy and Boat QA remote changes, plus screenshots under the
# task's artifacts directory. The emitted brief must not also carry the plain
# scout rules that forbid them, while a plain scout keeps those rules.
test_release_template_rules_allow_release_side_effects() {
  local home brief out status
  home="$TMP_ROOT/release-templates-rules"
  make_release_template_home "$home"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-rules-tag infoconnect-search-engine \
    --template ic-tag 2>&1); status=$?
  expect_code 0 "$status" "the tag template should scaffold: $out"
  brief="$home/data/brief-rules-tag/brief.md"
  assert_no_grep 'Never push to any remote' "$brief" \
    "a release template brief must not forbid the push its step requires"
  assert_grep 'only where the release step above directs it' "$brief" \
    "a release template brief must scope pushes to the release step"
  assert_grep "files under \`$home/data/brief-rules-tag/artifacts/\`" "$brief" \
    "a release template brief must allow writes to the task's artifacts directory"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-rules-scout some-proj --scout >/dev/null 2>&1 \
    || fail "a plain scout should scaffold"
  assert_grep '1. Never push to any remote and never open a PR.' "$home/data/brief-rules-scout/brief.md" \
    "a plain scout brief must keep the no-push rule"
  pass "fm-brief.sh: release template briefs authorize their step's side effects; plain scouts do not"
}

# Without --template, ship and scout briefs still require a repo argument; a
# typo that drops it refuses instead of writing a brief for an empty repo.
test_ship_and_scout_refuse_missing_repo() {
  local home out status
  home="$TMP_ROOT/missing-repo-home"
  mkdir -p "$home/data" "$home/state"
  for args in "--scout" "--mode local-only"; do
    status=0
    # shellcheck disable=SC2086 # Word-split the flag pair on purpose.
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-norepo $args 2>&1) || status=$?
    [ "$status" -ne 0 ] || fail "fm-brief.sh brief-norepo $args scaffolded without a repo"
    assert_contains "$out" "require <repo-name>" "the refusal must name the missing repo"
    assert_absent "$home/data/brief-norepo/brief.md" "a refused scaffold must leave no brief behind"
  done
  pass "fm-brief.sh: ship and scout briefs refuse a missing repo"
}

# The captain's worker-relevant standing preferences live in the active home's
# private, gitignored config/brief-preamble.md. Every ship and scout scaffold
# carries them verbatim, once, under one labeled section appended after the task
# and acceptance-criteria placeholders firstmate fills, so the fill, the
# spawn-time {TASK} check, and the acceptance-criteria parser keep working.
assert_preamble_bytes() {
  local brief=$1 home=$2
  cat > "$home/expected-section.md" <<'EOF'
# Captain standing preferences
This section is carried verbatim from this home's private `config/brief-preamble.md`, the captain's worker-relevant standing preferences. Apply them to this task. Do not edit or fill anything inside this section.
EOF
  cat "$home/config/brief-preamble.md" >> "$home/expected-section.md"
  printf '\n\n' >> "$home/expected-section.md"
  sed -E -n '/^# Captain standing preferences$/,/^# (Acceptance evidence|Definition of done)$/ { /^# (Acceptance evidence|Definition of done)$/!p; }' \
    "$brief" > "$home/actual-section.md"
  cmp -s "$home/expected-section.md" "$home/actual-section.md" \
    || fail "captain preamble section changed bytes, including trailing newlines"
}

test_brief_preamble_reaches_ship_and_scout_briefs() {
  local home id mode brief count ac_line task_line heading_line dod_line filled
  home="$TMP_ROOT/preamble-home"
  mkdir -p "$home/data" "$home/config"
  cat > "$home/config/brief-preamble.md" <<'EOF'
Use uv for every Python invocation: `uv run`, `uv run --with <pkg>`, or `uvx`.
Keep worker replies short and evidence-first.
Placeholder-looking text such as {PLACEHOLDER} and {{name}} is literal and must survive.
EOF
  printf '\n\n\n' >> "$home/config/brief-preamble.md"

  for id_mode in "brief-preamble-nm:no-mistakes" "brief-preamble-dpr:direct-PR" "brief-preamble-lo:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode "$mode" >/dev/null 2>&1 \
      || fail "$mode: ship scaffold with a captain preamble exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_preamble_bytes "$brief" "$home"
    count=$(grep -cF '# Captain standing preferences' "$brief" || true)
    [ "$count" -eq 1 ] || fail "$mode: captain preamble section appeared $count times, expected exactly once"
    count=$(grep -cF 'Use uv for every Python invocation' "$brief" || true)
    [ "$count" -eq 1 ] || fail "$mode: captain preamble content appeared $count times, expected exactly once"
    assert_grep 'Placeholder-looking text such as {PLACEHOLDER} and {{name}} is literal and must survive.' "$brief" \
      "$mode: captain preamble content was not carried verbatim"
    assert_grep 'This section is carried verbatim from this home' "$brief" \
      "$mode: captain preamble section lost its provenance label"
    ac_line=$(grep -nF -- '- AC1: {ACCEPTANCE CRITERION}' "$brief" | cut -d: -f1)
    heading_line=$(grep -nF -- '# Captain standing preferences' "$brief" | cut -d: -f1)
    [ -n "$ac_line" ] && [ -n "$heading_line" ] && [ "$heading_line" -gt "$ac_line" ] \
      || fail "$mode: captain preamble section was placed at or before the acceptance-criteria fill site"
    dod_line=$(grep -nF -- '# Definition of done' "$brief" | cut -d: -f1)
    [ -n "$dod_line" ] && [ "$heading_line" -lt "$dod_line" ] \
      || fail "$mode: captain preamble section was not placed before the definition of done"
    # Firstmate's placeholder fill must leave no scaffold token and must not
    # touch the preamble; the criteria parser must still accept the result.
    filled="$home/data/$id/filled.md"
    sed -e 's/{TASK}/Do the requested work/' -e 's/{ACCEPTANCE CRITERION}/The change works/' "$brief" > "$filled"
    assert_no_grep '{TASK}' "$filled" "$mode: the filled brief still carries a {TASK} placeholder"
    assert_no_grep '{ACCEPTANCE CRITERION}' "$filled" \
      "$mode: the filled brief still carries an acceptance-criterion placeholder"
    assert_grep 'Use uv for every Python invocation' "$filled" \
      "$mode: the placeholder fill disturbed the captain preamble"
    "$ROOT/bin/fm-receipt-check.sh" --parse-criteria "$filled" >/dev/null 2>&1 \
      || fail "$mode: the captain preamble broke the acceptance-criteria parser"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-preamble-scout alpha --scout >/dev/null 2>&1 \
    || fail "scout scaffold with a captain preamble exited non-zero"
  brief="$home/data/brief-preamble-scout/brief.md"
  assert_preamble_bytes "$brief" "$home"
  count=$(grep -cF '# Captain standing preferences' "$brief" || true)
  [ "$count" -eq 1 ] || fail "scout: captain preamble section appeared $count times, expected exactly once"
  count=$(grep -cF 'Use uv for every Python invocation' "$brief" || true)
  [ "$count" -eq 1 ] || fail "scout: captain preamble content appeared $count times, expected exactly once"
  task_line=$(grep -nF -- '{TASK}' "$brief" | head -n 1 | cut -d: -f1)
  heading_line=$(grep -nF -- '# Captain standing preferences' "$brief" | cut -d: -f1)
  [ -n "$task_line" ] && [ -n "$heading_line" ] && [ "$heading_line" -gt "$task_line" ] \
    || fail "scout: captain preamble section was placed at or before the task placeholder"
  dod_line=$(grep -nF -- '# Definition of done' "$brief" | cut -d: -f1)
  [ -n "$dod_line" ] && [ "$heading_line" -lt "$dod_line" ] \
    || fail "scout: captain preamble section was not placed before the definition of done"
  filled="$home/data/brief-preamble-scout/filled.md"
  sed 's/{TASK}/Do the requested work/' "$brief" > "$filled"
  assert_no_grep '{TASK}' "$filled" "scout: the filled brief still carries a {TASK} placeholder"
  assert_grep 'Use uv for every Python invocation' "$filled" \
    "scout: the placeholder fill disturbed the captain preamble"
  pass "fm-brief: ship and scout scaffolds carry the captain preamble verbatim, once, after the fill sites"
}

# An absent, empty, or whitespace-only preamble contributes no bytes: the
# scaffold is byte-identical to the same scaffold before this feature existed,
# so a home without the file keeps exactly its previous output. The section is
# also purely additive, so removing its labeled block restores those bytes.
test_brief_preamble_absent_or_empty_is_inert() {
  local home id mode variant brief reference
  home="$TMP_ROOT/preamble-inert"
  mkdir -p "$home/data"
  reference="$ROOT/tests/fixtures/fm-brief-pre-preamble"

  scaffold_inert_brief() {  # <id> <mode|--scout>
    if [ "$2" = --scout ]; then
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$home/data" FM_STATE_OVERRIDE="$home/state" \
        FM_CLASSIFY_PAUSED_VERB=paused FM_IDLE_OPEN_WORK_SECS=600 \
        "$ROOT/bin/fm-brief.sh" "$1" alpha --scout >/dev/null 2>&1
    else
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_DATA_OVERRIDE="$home/data" FM_STATE_OVERRIDE="$home/state" \
        FM_CLASSIFY_PAUSED_VERB=paused FM_IDLE_OPEN_WORK_SECS=600 \
        "$ROOT/bin/fm-brief.sh" "$1" alpha --mode "$2" >/dev/null 2>&1
    fi
  }

  normalize_inert_brief() {
    FM_SNAPSHOT_ROOT="$ROOT" FM_SNAPSHOT_HOME="$home" perl -0777 -pe \
      's/\Q$ENV{FM_SNAPSHOT_HOME}\E/\@FM_HOME\@/g; s/\Q$ENV{FM_SNAPSHOT_ROOT}\E/\@FM_ROOT\@/g' "$1"
  }

  for id_mode in "brief-inert-nm:no-mistakes" "brief-inert-dpr:direct-PR" \
                 "brief-inert-lo:local-only" "brief-inert-scout:--scout"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    rm -f "$home/config/brief-preamble.md"
    rm -rf "$home/data/$id"
    scaffold_inert_brief "$id" "$mode" || fail "$mode: scaffold without a preamble exited non-zero"
    brief="$home/data/$id/brief.md"
    assert_no_grep '# Captain standing preferences' "$brief" \
      "$mode: an absent preamble still emitted a section"
    normalize_inert_brief "$brief" > "$home/normalized.md"
    cmp -s "$reference/$id.md" "$home/normalized.md" \
      || fail "$mode: absent preamble changed the pre-change scaffold bytes"
    for variant in empty whitespace; do
      rm -rf "$home/data/$id"
      mkdir -p "$home/config"
      case "$variant" in
        empty) : > "$home/config/brief-preamble.md" ;;
        whitespace) printf '  \n\n\t\n' > "$home/config/brief-preamble.md" ;;
      esac
      scaffold_inert_brief "$id" "$mode" \
        || fail "$mode: scaffold with a $variant preamble exited non-zero"
      normalize_inert_brief "$home/data/$id/brief.md" > "$home/normalized.md"
      cmp -s "$reference/$id.md" "$home/normalized.md" \
        || fail "$mode: a $variant preamble changed the generated brief"
      assert_no_grep '# Captain standing preferences' "$home/data/$id/brief.md" \
        "$mode: a $variant preamble emitted a section"
    done
    # The section is purely additive: removing exactly its labeled block
    # restores the preamble-free bytes.
    rm -rf "$home/data/$id"
    printf 'Standing preference for every worker.\n' > "$home/config/brief-preamble.md"
    scaffold_inert_brief "$id" "$mode" || fail "$mode: scaffold with a present preamble exited non-zero"
    awk '
      /^# Captain standing preferences$/ { skipping = 1; next }
      skipping && /^# / { skipping = 0 }
      !skipping { print }
    ' "$home/data/$id/brief.md" > "$home/data/$id/stripped.md"
    normalize_inert_brief "$home/data/$id/stripped.md" > "$home/normalized.md"
    cmp -s "$reference/$id.md" "$home/normalized.md" \
      || fail "$mode: removing the labeled preamble section did not restore the preamble-free brief"
    rm -f "$home/config/brief-preamble.md"
  done
  pass "fm-brief: absent, empty, and whitespace-only preambles leave the scaffold byte-identical"
}

# The scaffold's own fill tokens and its exclusive single-occurrence lines are
# refused before any brief exists, rather than escaped: firstmate replaces every
# {TASK} and {ACCEPTANCE CRITERION} after scaffolding, bin/fm-spawn.sh refuses a
# brief that still contains {TASK}, and the criteria and delivery-contract checks
# each require exactly one of their scaffold lines. Other placeholder-looking
# text is carried verbatim.
test_brief_preamble_refuses_ambiguous_content() {
  local home token id out status
  home="$TMP_ROOT/preamble-refusal"
  mkdir -p "$home/data" "$home/config"
  for token in '{TASK}' '{ACCEPTANCE CRITERION}'; do
    id="brief-refuse-$(printf '%s' "$token" | tr -cd 'A-Za-z')"
    printf 'Standing rule mentioning %s literally.\n' "$token" > "$home/config/brief-preamble.md"
    status=0
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR 2>&1) || status=$?
    [ "$status" -ne 0 ] || fail "a preamble carrying $token was accepted"
    assert_contains "$out" "$token" "the refusal did not name the offending token $token"
    assert_contains "$out" "brief-preamble.md" "the refusal did not name the preamble file"
    assert_absent "$home/data/$id/brief.md" "a refused preamble scaffold published a brief"
  done
  printf '# Acceptance criteria\nStanding rule.\n' > "$home/config/brief-preamble.md"
  status=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-refuse-criteria alpha --mode direct-PR 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a preamble carrying a duplicate acceptance-criteria heading was accepted"
  assert_contains "$out" "# Acceptance criteria" \
    "the refusal did not name the duplicate acceptance-criteria heading"
  assert_absent "$home/data/brief-refuse-criteria/brief.md" \
    "a refused preamble scaffold published a brief"
  printf 'Delivery contract: mode=no-mistakes\nStanding rule.\n' > "$home/config/brief-preamble.md"
  status=0
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-refuse-contract alpha --mode direct-PR 2>&1) || status=$?
  [ "$status" -ne 0 ] || fail "a preamble carrying a delivery-contract line was accepted"
  assert_contains "$out" "Delivery contract:" \
    "the refusal did not name the duplicate delivery-contract line"
  assert_absent "$home/data/brief-refuse-contract/brief.md" \
    "a refused preamble scaffold published a brief"
  pass "fm-brief: an ambiguous preamble is refused before a broken brief exists"
}

# A persistent secondmate charter is not a task brief: it never carries the
# crewmate preamble, even when the home's preamble file is present. Secondmate
# homes receive their own copy through the inherited-local-material allowlist.
test_brief_preamble_skips_secondmate_charter() {
  local home charter
  home="$TMP_ROOT/preamble-charter"
  mkdir -p "$home/data" "$home/config"
  printf 'Use uv for every Python invocation.\n' > "$home/config/brief-preamble.md"
  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-preamble-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "secondmate scaffold with a captain preamble exited non-zero"
  charter="$home/data/brief-preamble-mate/brief.md"
  assert_no_grep '# Captain standing preferences' "$charter" \
    "a secondmate charter carried the crewmate preamble section"
  assert_no_grep 'Use uv for every Python invocation' "$charter" \
    "a secondmate charter carried the captain preamble content"
  pass "fm-brief: secondmate charters stay free of the captain worker preamble"
}

test_script_parses
test_no_heredoc_in_command_substitution
test_help_includes_entire_header
test_completion_boundary_contract_in_briefs
test_ship_modes_generate_clean_briefs
test_ship_mode_is_required_and_closed_set
test_ship_mode_is_explicit_not_registry
test_delivery_flags_are_refused_where_they_do_not_apply
test_orchestrate_opt_in_adds_marker_only_on_ship
test_faster_paths_use_configured_authority_without_stacked_review
test_no_mistakes_dod_wording
test_ship_project_memory_wording
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_documented_global_replace_leaves_the_herdr_gate_intact
test_herdr_lab_contract_applies_to_scouts_but_not_secondmates
test_secondmate_no_projects_charter
test_secondmate_marked_request_reporting_contract
test_secondmate_directory_paths_are_absolute_and_output_is_stable
test_inbox_section_stays_consistent_with_the_doorbell
test_scouting_delegation_section_in_ship_and_scout
test_pause_verb_override_renders_all_brief_scaffolds
test_scout_and_secondmate_load_captain_hold_policy
test_commit_identity_rule_in_briefs
test_scout_and_secondmate_scaffold
test_brief_preamble_reaches_ship_and_scout_briefs
test_brief_preamble_absent_or_empty_is_inert
test_brief_preamble_refuses_ambiguous_content
test_brief_preamble_skips_secondmate_charter
test_ship_brief_carries_the_pr_body_contract
test_firstmate_repo_ship_brief_prefills_verification_criterion
test_concurrent_ship_scaffold_has_one_owner
test_ship_scaffold_rejects_destination_swap_and_retries_cleanly
test_screen_change_criteria_are_declared_and_markable
test_live_ops_budget_scaffold_and_refusal
test_release_templates_scaffold_all_four_with_size_profile
test_release_deploy_and_qa_templates_require_console_three_scope_smoke
test_release_deploy_templates_refuse_missing_budget
test_release_tag_template_pins_qa_commit
test_release_templates_refuse_without_size_profile
test_release_template_rules_allow_release_side_effects
test_ship_and_scout_refuse_missing_repo
