#!/usr/bin/env bash
# Scaffold a crewmate brief or persistent secondmate charter at
# data/<task-id>/brief.md under the active firstmate home.
# For ordinary tasks, the standard Setup/Rules/Definition-of-done contract is
# filled in. Firstmate then replaces the {TASK} and every acceptance-criterion
# placeholder with the task description, concrete outcomes, and context, and may adjust other sections
# when the task genuinely deviates (e.g. working an existing external PR instead
# of shipping a new one).
# Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [--herdr-lab] [--orchestrate] [--screen-change] [--budget '<step> <duration> <stop>']...
#        fm-brief.sh <task-id> <repo-name> --scout [--herdr-lab] [--budget '<step> <duration> <stop>']...
#        fm-brief.sh <task-id> --secondmate {<project>...|--no-projects}
#        fm-brief.sh --render-ship-delivery <task-id> <no-mistakes|direct-PR|local-only> [<project>]
#        fm-brief.sh --mark-screen-change <task-id>
#   --budget marks a ship or scout task as live-ops: it is repeatable, takes one
#   step budget in the format bin/fm-budget.sh owns (everything after its
#   "Budget: " prefix), and refuses any value that parser refuses, so a budget
#   with no stop action cannot be scaffolded without the captain-approved
#   escalate-only marker. The brief gains a "# Live-ops budgets" section with
#   the Budget lines and the exact deadline-wrapper command for each step.
#   --scout writes the scout contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   --secondmate writes a persistent secondmate charter. The project list
#   is cloned into the secondmate home, while the natural-language scope
#   tells the main firstmate when to route work there; routine churn stays in its own home;
#   captain-relevant escalations and marked from-firstmate replies append to this
#   home's status file.
#   --orchestrate opts an ordinary ship task into native OMP orchestration: it
#   records the `orchestration: enabled` marker as front-matter at the top of the
#   brief and lets bin/fm-spawn.sh carry the exact lowercase `orchestrate` keyword
#   as a separate OMP launch message before the unchanged encoded brief. It is
#   refused on scout and secondmate briefs, which are not ship tasks.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   firstmate repo itself (its home is a firstmate worktree, its crews take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set FM_SECONDMATE_CHARTER='<charter>' to fill the charter text.
#   Set FM_SECONDMATE_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/fm-herdr-lab.sh.
#   The flag must be explicit because {TASK} is filled after scaffolding and the
#   caller-supplied repo string cannot be relied on to identify this repo for a
#   safety gate. Briefs made without it carry a loud declaration so an omitted
#   contract cannot be silent.
# The active home's private, gitignored config/brief-preamble.md is included
# verbatim, under its own "# Captain standing preferences" section, in every ship
# and scout brief this script scaffolds, so the captain's worker-relevant standing
# preferences need no manual paste. The section is emitted between the task
# instructions and the definition of done, after the task and acceptance criteria,
# so it cannot be mistaken for or overwrite the {TASK} and {ACCEPTANCE CRITERION}
# placeholders firstmate fills. An absent, empty, or whitespace-only file
# contributes nothing, leaving the brief byte-identical to one scaffolded without
# the file. A preamble carrying {TASK}, {ACCEPTANCE CRITERION}, a level-1
# "# Acceptance criteria" heading, or a "Delivery contract: mode=" line is refused
# with its line number, because firstmate's fill and the brief's single-occurrence
# checks would otherwise corrupt it, block the spawn, or reject the brief.
# Secondmate charters never carry the section, while a secondmate home receives its
# own copy through the inherited-local-material allowlist in
# bin/fm-config-inherit-lib.sh.
# For ship tasks, --mode is REQUIRED and shapes the definition of done. Firstmate
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never reads that posture:
#   no-mistakes  implement -> /no-mistakes pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via gh-axi (no pipeline) -> configured merge authority
#   local-only   implement on branch, stop and report "ready in branch" (no push/PR);
#                the configured merge authority approves, firstmate merges to local main
# no-mistakes-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line. bin/fm-spawn.sh reads that line and refuses
# to launch a ship task whose explicit --mode disagrees, so an adjusted brief and the
# recorded task metadata cannot drift apart.
# direct-PR and no-mistakes scaffolds also carry the PR-body and review-manifest
# contract that bin/fm-pr-check.sh and bin/fm-pr-merge.sh verify mechanically,
# so a worker never reports PR-ready on a body whose review follow-up exists only
# in prose. local-only briefs carry none of it: they open no PR.
# Every ship scaffold also declares stable acceptance-criterion ids in an exact
# "# Acceptance criteria" section and creates the append-only evidence ledger at
# data/<task-id>/evidence.jsonl. bin/fm-receipt-check.sh owns the section parser
# and the acceptance-evidence gate; receipts certify nothing about review, CI,
# No-Mistakes completion, or merge readiness.
# When the repo argument resolves to a directory whose git common dir equals
# this code root's git common dir (any worktree of it counts), the ship scaffold
# appends reserved criterion AC99 as the section's last line; keep it and use
# AC1..AC96 for task criteria. projects/<name> resolves under FM_HOME; unresolved
# names, non-git directories, and other repos get no extra criterion.
# AC99 requires bin/fm-test-run.sh --changed green and
# FM_LINT_JOBS=1 bin/fm-lint.sh clean, recorded as an evidence line naming the
# branch head before the implementation-complete report. No local full-suite run
# is required; broad regression is owned by the PR GitHub CI per .no-mistakes.yaml.
# For local-only, AC99 drops the CI clause and binds the branch-head evidence to
# reporting "ready in branch".
# --screen-change marks a ship task whose change alters what a screen shows:
# the scaffold also declares reserved criteria AC97 ("Screen change before:")
# and AC98 ("Screen change after:"), each satisfied only by a success receipt
# whose --artifact names a PNG, JPEG, GIF, or WebP screenshot copied under
# data/<task-id>/artifacts/; bin/fm-receipt-check.sh enforces that, so the task
# cannot reach PR-ready without both screenshots. --mark-screen-change adds the
# same two criteria to an existing ship brief through bin/fm-receipt-store.sh
# add-criteria, so Firstmate or the worker can mark a screen change found after
# dispatch; it is idempotent and refuses when AC97 or AC98 already means
# something else. Every ship brief tells its worker when to run it.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# --mode is refused on scout and secondmate scaffolds: a scout's deliverable is a
# report rather than a merge, and a charter is not a delivery contract.
# This script does read the project's registry switches (bin/fm-project-mode.sh
# owns their syntax), keyed by the basename of the repo argument, or of the
# optional <project> given to --render-ship-delivery:
#   draft-until-merge-word  direct-PR and no-mistakes definitions of done tell
#                           the worker to open the PR as a draft and keep it a
#                           draft, instead of marking it ready.
#   no-deploys              ship and scout briefs carry a "# Project rules"
#                           section saying deploys are the captain's, and
#                           --budget is refused through bin/fm-budget.sh
#                           project-check.
# A project with neither switch gets exactly the scaffold it got before.
# There is no --yolo flag here. The worker never owns merge decisions, so yolo is
# a spawn-time and firstmate-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (FM_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known external wait expected to clear on its own,
# blocked when firstmate must act.
# Every scaffold also carries the steering-inbox receive-and-ack section:
# process state/<id>.inbox/*.msg in order and acknowledge each by moving it to
# handled/ (record, doorbell, and ladder owned by bin/fm-task-inbox-lib.sh).
# Ship and scout scaffolds also carry the bounded read-only scouting
# delegation contract: delegate file maps, call paths, evidence gathering, and
# broad pattern searches to native read-only subagents (on OMP, the bundled
# `scout` agent from `omp agents unpack`), while edits, verification, and
# evidence receipts stay in the worker's main trajectory.
# Ship tasks include a project-memory section so durable project-intrinsic
# learnings can be committed to AGENTS.md through the project's delivery path;
# it carries the AGENTS.md authoring bar (widely useful knowledge only, pointers
# over copied detail) and has the crewmate add the fm-ensure-agents-md.sh
# self-governance section when a touched project AGENTS.md lacks it.
# Refuses to overwrite an existing brief.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
# The completion-reporting bound quoted into every crewmate brief; fm-watch.sh
# enforces it as the idle-with-open-work escalation and fm-classify-lib.sh owns
# the shared default.
IDLE_OPEN_BOUND=${FM_IDLE_OPEN_WORK_SECS:-$FM_IDLE_OPEN_WORK_SECS_DEFAULT}
case "$IDLE_OPEN_BOUND" in ''|0|*[!0-9]*) IDLE_OPEN_BOUND=$FM_IDLE_OPEN_WORK_SECS_DEFAULT ;; esac

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# The claim-confidence vocabulary, stated once here and carried by the ship
# evidence block and the scout report guidance. It names how a claim was
# established without adding a gate: the receipt checker still reads only
# outcome.
IFS= read -r -d '' CONFIDENCE_SECTION <<'EOF' || true
Every claim about a cause, a measurement, completion, or safety carries one confidence word: `ran` (observed directly: command output, a test run, a live check), `cited` (a named file:line, log, or artifact backs it), `inferred` (reasoned from evidence, not observed), or `guess`.
Call a claim `ran` or `cited` only when the evidence is named next to it; otherwise it is `inferred` or `guess`.
EOF
CONFIDENCE_SECTION=${CONFIDENCE_SECTION%$'\n'}

# Whether <project> carries registry switch <switch> in the registry under
# <data-dir>; bin/fm-project-mode.sh owns the syntax.
project_switch_on() {  # <data-dir> <switch> <project-name|project-path>
  [ -n "$3" ] || return 1
  FM_DATA_OVERRIDE="$1" "$SCRIPT_DIR/fm-project-mode.sh" --has "$2" "$3"
}

# The no-deploys rule, one owner for its brief text: ship briefs carry it in
# their delivery block, so a promoted scout gets it too, and scout briefs carry
# it before their setup. Ends with a blank line.
no_deploys_section() {
  cat <<'EOF'
# Project rules
This project is registered `no-deploys`: deploys are the captain's.
Do not deploy, release, roll out, or promote this project to any environment, and do not run its deploy or release scripts; firstmate's live-ops wrapper refuses every budgeted step for it.
If the task looks like it needs a deploy, append `needs-decision:` naming that deploy and stop.

EOF
}

render_ship_delivery() {
  local task_id=$1 delivery_mode operational_home data_dir artifact_dir project=${3:-}
  local draft=0 dpr_open dpr_readback dpr_paused nm_readback nm_paused draft_rule
  delivery_mode=$2
  operational_home=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || return 1
  if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
    data_dir=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || return 1
  else
    data_dir="$operational_home/data"
  fi
  artifact_dir="$data_dir/$task_id/artifacts"
  case "$delivery_mode" in
    no-mistakes|direct-PR|local-only) ;;
    *) echo "error: delivery renderer requires no-mistakes, direct-PR, or local-only" >&2; return 1 ;;
  esac
  if [ "$delivery_mode" != local-only ] && project_switch_on "$data_dir" draft-until-merge-word "$project"; then
    draft=1
  fi
  if [ "$draft" -eq 1 ]; then
    draft_rule="Never mark it ready yourself: PR registration accepts the draft, and firstmate marks it ready only after the captain's merge approval, just before merging."
    dpr_open="When it is implemented and committed, push your branch and open a draft PR with \`gh-axi pr create --draft\`: this project is registered \`draft-until-merge-word\`, so its PRs stay draft until the captain's merge word."
    dpr_readback="Before you report done, read the PR back with \`gh-axi pr view <number> --fields isDraft\`; if it is not a draft, convert it back with \`gh-axi pr ready <number> --undo\`. $draft_rule"
    dpr_paused=
    nm_readback="After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), read the PR back with \`gh-axi pr view <number> --fields isDraft\`; if it is not a draft, convert it to one with \`gh-axi pr ready <number> --undo\`: this project is registered \`draft-until-merge-word\`, so its PRs stay draft until the captain's merge word. $draft_rule"
    nm_paused=
  else
    dpr_open="When it is implemented and committed, push your branch and open a PR with \`gh-axi\` that is ready for review, not a draft."
    dpr_readback="Before you report done, read the PR back with \`gh-axi pr view <number> --fields isDraft\`; if it is a draft, mark it ready with \`gh-axi pr ready <number>\`, because a draft cannot be merged and PR registration refuses one."
    dpr_paused="
If you deliberately keep the PR a draft, append \`paused: {why the draft is held}\` instead of done."
    nm_readback="After /no-mistakes reports CI green (the CI-ready return point - do not wait for it to keep monitoring in the background until merge), read the PR back with \`gh-axi pr view <number> --fields isDraft\`; if it is a draft, mark it ready with \`gh-axi pr ready <number>\`, because a draft cannot be merged and PR registration refuses one."
    nm_paused=$dpr_paused
  fi
  if project_switch_on "$data_dir" no-deploys "$project"; then
    no_deploys_section
  fi
  cat <<EOF
# Acceptance evidence
Before reporting implementation complete, record at least one compact receipt for every acceptance criterion with \`$FM_ROOT/bin/fm-receipt.sh $task_id <criterion> <type> <summary> <result> --outcome <success|failure|negative|zero|skipped|empty|placeholder|weak|accepted-blocked> [options]\`.
Only \`--outcome success\` evidences a criterion; \`accepted-blocked\` requires a non-empty \`--captain-exception "<text>"\` (the date plus the captain's own words or the board key that holds them) and accounts for the criterion without evidencing it; every other structured outcome records an unevidenced negative or inconclusive result.
A task with any accepted-blocked criterion is never auto-merged; state those criteria and their exception references plainly in the PR description.
$CONFIDENCE_SECTION
Run \`$FM_ROOT/bin/fm-receipt-check.sh $task_id\` and do not append \`done:\` unless its JSON status is \`complete\`.
The latest receipt per criterion decides it: when a finding or a later test shows a criterion unsatisfied, record a \`--outcome failure\` receipt for it, fix, and record a fresh \`--outcome success\`.
Receipts establish that you accounted for every declared criterion; they certify nothing about review, CI, No-Mistakes completion, or merge readiness, so keep summaries and results compact and point to commands or artifacts when useful.
When a cited artifact lives inside this scratch worktree (for example \`.qa/evidence/<run_id>/report.json\`), copy it into \`$artifact_dir/\` (gitignored, survives teardown) before \`done:\` and cite the copied path; worktree-relative paths die with the worktree.
If your change alters what any screen shows and the acceptance criteria above have no \`Screen change before:\` and \`Screen change after:\` lines, run \`$FM_ROOT/bin/fm-brief.sh --mark-screen-change $task_id\` to add them; each is satisfied only by a success receipt whose \`--artifact\` names a PNG, JPEG, GIF, or WebP screenshot copied into \`$artifact_dir/\`.

EOF
  case "$delivery_mode" in
    direct-PR)
      cat <<EOF
# PR body and review manifest
Rewrite the PR body with the \`pr\` skill at \`~/.agents/skills/pr/SKILL.md\`: \`## Summary\` with the smallest diagram, diff, or tree that makes the change clear, \`## Evidence\` with the before/after result, and \`## Merge Danger\` with the door and the blast radius.
While you work after that rewrite - another commit, a re-run, a review follow-up - rewrite the body the same way before you report PR-ready.
When the pull request has any review or any unresolved review thread, add a \`## Review follow-up\` table with one row per item: \`| <key> | "<quoted item>" | <disposition> |\`.
The key is exactly one canonical \`pullrequestreview-<id>\` or thread node id; a review id mentioned only in prose proves nothing.
A disposition is \`fixed <sha>\` with a commit reachable from the PR head, \`declined: <reason>\`, or \`deferred: <issue url>\` with an issue URL that resolves.
Reviews from any account count, including comments posted from your own account; skip only tool-generated notes carrying \`no-mistakes-pipeline-attestation\`, \`no-mistakes-pr-appendix\`, or \`fm-worker-note\`.
Firstmate's PR-ready check verifies all of this mechanically and refuses with the review URL or the missing section, so do the rewrite before you append \`done:\`.
Do not reply publicly to a review unless this brief authorizes public comments.

# Definition of done
Delivery contract: mode=direct-PR
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch and every declared acceptance criterion has a receipt.
$dpr_open
$dpr_readback
Then append \`done: PR {url}\` to the status file and stop; Firstmate's canonical PR-ready helper registers the PR.
That \`done:\` is accepted only when your latest commit is pushed to the PR branch; the check tests that exact commit, so push every fix before you report.$dpr_paused
The \`done:\` line must carry the PR URL - it is the delivery artifact - and PR registration and teardown refuse a \`done:\` that names none.
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
      ;;
    local-only)
      cat <<EOF
# Definition of done
Delivery contract: mode=local-only
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`fm/$task_id\` and every declared acceptance criterion has a receipt. Do NOT push, do NOT open a PR, do NOT merge.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented, committed, and ready in the branch, append \`done: ready in branch fm/$task_id\` to the status file and stop.
That \`done:\` is accepted only when your latest commit is on branch \`fm/$task_id\` in the project, not only in a detached or separate copy.
The \`done:\` line must carry the \`ready in branch\` marker - it is the delivery artifact - and teardown refuses a \`done:\` that names none.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
      ;;
    no-mistakes)
      cat <<EOF
# PR body and review manifest
After the final No-Mistakes pass, rewrite the PR body with the \`pr\` skill at \`~/.agents/skills/pr/SKILL.md\`: \`## Summary\` with the smallest diagram, diff, or tree that makes the change clear, \`## Evidence\` with the before/after result, and \`## Merge Danger\` with the door and the blast radius.
Keep No-Mistakes' \`## Pipeline\` section, its attestation comment, and its test table byte for byte; never edit, reorder, or drop them, because firstmate verifies that the attestation still names the PR head.
While you work after that rewrite - a re-run, a review follow-up, any new commit - rewrite the body the same way and keep the pipeline section verbatim before you report PR-ready.
When the pull request has any review or any unresolved review thread, add a \`## Review follow-up\` table with one row per item: \`| <key> | "<quoted item>" | <disposition> |\`.
The key is exactly one canonical \`pullrequestreview-<id>\` or thread node id; a review id mentioned only in prose proves nothing.
A disposition is \`fixed <sha>\` with a commit reachable from the PR head, \`declined: <reason>\`, or \`deferred: <issue url>\` with an issue URL that resolves.
Reviews from any account count, including comments posted from your own account; skip only tool-generated notes carrying \`no-mistakes-pipeline-attestation\`, \`no-mistakes-pr-appendix\`, or \`fm-worker-note\`.
Firstmate's PR-ready check verifies all of this mechanically and refuses with the review URL or the missing section, so do the rewrite before you append \`done: PR {url} checks green\`.
Do not reply publicly to a review unless this brief authorizes public comments.

# Definition of done
Delivery contract: mode=no-mistakes
The task is complete only when committed on your branch and every declared acceptance criterion has a receipt.
When you believe it is complete, append \`done: {summary}\` to the status file and stop.
Firstmate will then start full No-Mistakes validation on this worker.
That first \`done:\` is the handoff that starts the pipeline, which owns the push; never push from this copy.

You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, make \`--intent\` preserve all relevant content from this brief's \`# Task\` section plus every later accepted Firstmate requirement, clarification, constraint, exclusion, and supersession, carrying only each requirement's current accepted form; retain direct requirements instead of substituting a diff summary, and exclude generic operational, status, delivery, and other scaffold boilerplate unless it is task-specific.
Do not hand-edit, commit, or fix findings yourself while a run is active; fix ordinary findings only after Firstmate directs the supported abort and branch-custody return sequence, and when a finding shows a criterion unsatisfied, record its failure receipt before the fix and a fresh success after it.
Firstmate's PR-ready helper reads No-Mistakes' own status for your run - branch, PR URL, full head SHA, and outcome - so never push foreign commits over the pipeline's head.
The pipeline owns the pull request: this worker's environment refuses \`gh pr create\` and \`gh-axi pr create\`, so run the pipeline and let it create the PR instead of opening one yourself.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate (rule 6) and stop.
  Report each parked gate as \`needs-decision [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,...\` naming every ask-user finding id the gate presents; PR registration and done acceptance refuse any recorded ask-user resolution that lacks a matching firstmate \`resolved [key=nm-<run>-<step>]\` record.
  Firstmate applies \`ask-user-authority\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- Avoid \`--yes\`: it would silently bypass firstmate's authority check and any required captain escalation.

$nm_readback
Then append \`done: PR {url} checks green\` to the status file and stop. You are finished.
That CI-ready \`done:\` names the head the run pushed, so commit nothing after the run.$nm_paused
The \`done:\` line must carry the PR URL - it is the delivery artifact - and PR registration and teardown refuse a \`done:\` that names none.
EOF
      ;;
  esac
}

# The reserved screen-change criteria, one owner for their exact text: the
# scaffold flag and --mark-screen-change both print them from here, and
# bin/fm-receipt-check.sh recognizes them by their "Screen change before:" and
# "Screen change after:" prefixes.
screen_change_criteria() {
  local task_id=$1
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks are literal brief text
  printf -- '- AC97: Screen change before: a screenshot of the affected screen before this change, copied under `data/%s/artifacts/` and recorded as this criterion'"'"'s success receipt with `--artifact` naming that PNG, JPEG, GIF, or WebP copy.\n' "$task_id"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks are literal brief text
  printf -- '- AC98: Screen change after: a screenshot of the same screen after this change, copied under `data/%s/artifacts/` and recorded as this criterion'"'"'s success receipt with `--artifact` naming that PNG, JPEG, GIF, or WebP copy.\n' "$task_id"
}

if [ "${1:-}" = --render-ship-delivery ]; then
  [ "$#" -eq 3 ] || [ "$#" -eq 4 ] || { echo "error: --render-ship-delivery requires <task-id> <mode> [<project>]" >&2; exit 1; }
  case "$2" in ''|.|..|*[!A-Za-z0-9._-]*|[._-]*) echo "error: invalid task id: $2" >&2; exit 1 ;; esac
  render_ship_delivery "$2" "$3" "${4:-}"
  exit $?
fi

if [ "${1:-}" = --mark-screen-change ]; then
  [ "$#" -eq 2 ] || { echo "error: --mark-screen-change requires <task-id>" >&2; exit 1; }
  case "$2" in ''|.|..|*[!A-Za-z0-9._-]*|[._-]*) echo "error: invalid task id: $2" >&2; exit 1 ;; esac
  FM_RECEIPT_ADD_CRITERIA=$(screen_change_criteria "$2") \
    "$FM_ROOT/bin/fm-receipt-store.sh" "$2" add-criteria "$FM_ROOT/bin/fm-receipt-check.sh"
  exit $?
fi

FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
KIND=ship
HERDR_LAB=0
NO_PROJECTS=0
ORCHESTRATE=0
SCREEN_CHANGE=0
BUDGET_LINES=
MODE=
MODE_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      budget) BUDGET_LINES="${BUDGET_LINES}Budget: $a"$'\n' ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --orchestrate) ORCHESTRATE=1 ;;
    --screen-change) SCREEN_CHANGE=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --budget) want_value=budget ;;
    --budget=*) BUDGET_LINES="${BUDGET_LINES}Budget: ${a#--budget=}"$'\n' ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    # yolo never reaches the worker: it is firstmate's merge authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's merge posture" >&2; exit 1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship briefs require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
ID=${POS[0]}

if [ "$KIND" = secondmate ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to crewmate ship or scout briefs" >&2
  exit 1
fi

if [ "$ORCHESTRATE" -eq 1 ] && [ "$KIND" != ship ]; then
  echo "error: --orchestrate applies only to ship briefs; a scout delivers a report and a secondmate is not a delivery task" >&2
  exit 1
fi

if [ "$SCREEN_CHANGE" -eq 1 ] && [ "$KIND" != ship ]; then
  echo "error: --screen-change applies only to ship briefs; a scout or secondmate has no acceptance criteria to mark" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != secondmate ]; then
  echo "error: --no-projects applies only to --secondmate charters" >&2
  exit 1
fi

if [ -n "$BUDGET_LINES" ]; then
  [ "$KIND" != secondmate ] || { echo "error: --budget applies only to crewmate ship or scout briefs" >&2; exit 1; }
  printf '%s' "$BUDGET_LINES" | "$SCRIPT_DIR/fm-budget.sh" parse - >/dev/null || {
    echo "error: --budget refused; see bin/fm-budget.sh --help for the Budget line format" >&2
    exit 1
  }
  FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-budget.sh" project-check "${POS[1]:-}" || exit 1
fi

BRIEF="$DATA/$ID/brief.md"
umask 077
BRIEF_COMMITTED=0
if [ "$KIND" != ship ]; then
  [ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
  mkdir -p "$DATA/$ID"
  BRIEF_TOKEN=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  [ "${#BRIEF_TOKEN}" -eq 32 ] || { echo "error: brief claim identity could not be created" >&2; exit 1; }
  BRIEF_OWNER="$DATA/$ID/.brief.owner.$BRIEF_TOKEN"
  if ! ( set -C; : > "$BRIEF_OWNER" ) 2>/dev/null || ! ln "$BRIEF_OWNER" "$BRIEF" 2>/dev/null; then
    rm -f "$BRIEF_OWNER"
    echo "error: $BRIEF already exists" >&2
    exit 1
  fi
  cleanup_brief_claim() {
    if [ "$BRIEF_COMMITTED" -ne 1 ] && [ -e "$BRIEF_OWNER" ] && [ "$BRIEF" -ef "$BRIEF_OWNER" ]; then
      rm -f "$BRIEF"
    fi
    rm -f "$BRIEF_OWNER"
  }
  trap cleanup_brief_claim EXIT
  trap 'exit 1' HUP INT TERM
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")
INBOX_DIR=$(shell_quote "$STATE/$ID.inbox")

# The receive-and-ack half of the steering-inbox contract, included in every
# scaffold kind. The record format, doorbell line, and re-ring ladder are
# owned by bin/fm-task-inbox-lib.sh. The doorbell names the inbox as
# "$FM_TASK_INBOX", which bin/fm-spawn.sh exports into every launch; the full
# path here remains the fallback for a worker launched without that export,
# plus the natural-checkpoint habit.
IFS= read -r -d '' INBOX_SECTION <<EOF || true
# Firstmate instruction inbox
Firstmate steers you through durable message files in $INBOX_DIR.
When a terminal message says an instruction is waiting there - and at any natural checkpoint when you are unsure - list $INBOX_DIR/*.msg, read and act on each message in numeric order, then acknowledge each handled message by moving it: \`mv $INBOX_DIR/NNN.msg $INBOX_DIR/handled/\`.
The move IS the acknowledgement: without it firstmate rings again and eventually treats you as stuck. An empty or absent inbox needs no action.
EOF
INBOX_SECTION=${INBOX_SECTION%$'\n'}

# The bounded read-only scouting delegation contract, stated once here and
# carried by every ship and scout scaffold. OMP workers get the bundled
# subagent names; other harnesses get honest wording that claims no surface
# the harness may not have. Edits, verification, and receipts always stay in
# the worker's own main trajectory.
IFS= read -r -d '' SUBAGENT_SECTION <<'EOF' || true
# Delegating read-only scouting
When the task benefits from bounded read-only scouting - mapping files, tracing call paths, gathering evidence, or broad pattern searches - delegate that scouting to native subagents instead of grinding through it solo.
On OMP, `omp agents unpack` ships the `scout`/`task`/`reviewer`/`security-reviewer`/`sonic` subagents; `scout` is read-only, `@smol`, and built for parallel search - prefer it for this work.
On other harnesses, use the read-only subagent surface the harness provides; where it provides none, do the scouting yourself.
Subagents scout only: keep every edit, verification run, and evidence receipt in your own main trajectory. You stay accountable for integrating and verifying their output and for recording the receipts your deliverable requires.
EOF
SUBAGENT_SECTION=${SUBAGENT_SECTION%$'\n'}

if [ "$KIND" = secondmate ]; then
SECONDMATE_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  SECONDMATE_PROJECTS="${SECONDMATE_PROJECTS}${SECONDMATE_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$SECONDMATE_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$SECONDMATE_PROJECTS" ] || { echo "error: --secondmate requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
SECONDMATE_CHARTER=${FM_SECONDMATE_CHARTER:-"{TASK}"}
SECONDMATE_SCOPE=${FM_SECONDMATE_SCOPE:-${FM_SECONDMATE_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the firstmate repo this home lives in, so it needs no separate clones under \`projects/\`; its crews take pooled worktrees of that firstmate repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the firstmate repo this home lives in, and its crews take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$SECONDMATE_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.

# Charter
$SECONDMATE_CHARTER

# Routing scope
$SECONDMATE_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated firstmate home. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own crewmates with the normal firstmate lifecycle: brief, spawn, status, watcher, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main firstmate routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# Requests from the main firstmate
You are a firstmate in your own home, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main firstmate is tagged with a leading \`$FM_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main firstmate does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/fm-secondmate-report.sh\` can append a correlated status line for you, but a plain \`echo\` that includes the same \`corr=<id>\` is equally valid - do not depend on the helper being present.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your home's \`data/\` and append a status line that points to that doc - the scout-report pattern - so the main firstmate is woken and can read it.
Before treating an investigation or visual review as complete, load \`captain-hold-lifecycle\` from this home's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the captain typing directly into your pane: treat it as authoritative captain intervention and stay conversational exactly as you would for any captain message; do not force it onto the status path.
A request arriving through the instruction inbox below follows the same marker and reply rules.

$INBOX_SECTION

# Escalation to main firstmate
Handle routine work yourself.
Report only true captain-relevant outcomes or a declared external wait by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own; use \`blocked:\` when you are stuck and need firstmate to act.
Use this only for material phase changes, a captain decision, a real blocker, a failure, work ready for review, or work you landed.
Work you landed includes a merge you performed yourself under standing merge authority and one the captain merged on the forge: under that authority nothing is ever \"ready for review\", so a landed merge that goes unreported reaches the captain as silence.
This is also how you return the answer to a marked from-firstmate request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main firstmate's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main firstmate, append \`resolved: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and crewmate churn stay inside your own home and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal firstmate bootstrap and recovery through \`bin/fm-session-start.sh\` for your own home, but only to RECONCILE work that is already yours: in-flight crewmates, tracked backlog items, and durable watches recorded in this home.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main firstmate to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked: {why}\` or \`failed: {why}\` to the main status file and stop.
EOF
BRIEF_COMMITTED=1
if [ "$SECONDMATE_CHARTER" = "{TASK}" ]; then
echo "scaffolded: $BRIEF (secondmate charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (secondmate charter)"
fi
exit 0
fi

# The header owns the preamble contract. Refuse collisions rather than escaping
# the captain's words: spawn rejects remaining {TASK} tokens, the criteria parser
# reads every level-1 acceptance heading, and delivery checks require one contract.
# The sentinel preserves trailing newlines that command substitution would strip.
BRIEF_PREAMBLE_FILE="$FM_HOME/config/brief-preamble.md"
PREAMBLE_SECTION=
if [ -f "$BRIEF_PREAMBLE_FILE" ]; then
  if ! PREAMBLE_BODY=$(cat -- "$BRIEF_PREAMBLE_FILE" && printf '.'); then
    echo "error: could not read $BRIEF_PREAMBLE_FILE" >&2
    exit 1
  fi
  PREAMBLE_BODY=${PREAMBLE_BODY%.}
  if printf '%s' "$PREAMBLE_BODY" | grep -q '[^[:space:]]'; then
    PREAMBLE_OFFENSE=
    for PREAMBLE_TOKEN in '{TASK}' '{ACCEPTANCE CRITERION}'; do
      PREAMBLE_HIT=$(grep -nF -- "$PREAMBLE_TOKEN" "$BRIEF_PREAMBLE_FILE" | head -n 1 || true)
      if [ -n "$PREAMBLE_HIT" ]; then
        PREAMBLE_OFFENSE="line ${PREAMBLE_HIT%%:*}: contains the scaffold fill token $PREAMBLE_TOKEN"
        break
      fi
    done
    if [ -z "$PREAMBLE_OFFENSE" ]; then
      PREAMBLE_HIT=$(grep -nE '^# Acceptance criteria[[:space:]]*$' "$BRIEF_PREAMBLE_FILE" | head -n 1 || true)
      [ -z "$PREAMBLE_HIT" ] \
        || PREAMBLE_OFFENSE="line ${PREAMBLE_HIT%%:*}: repeats the exclusive '# Acceptance criteria' heading"
    fi
    if [ -z "$PREAMBLE_OFFENSE" ]; then
      PREAMBLE_HIT=$(grep -nE '^Delivery contract: mode=' "$BRIEF_PREAMBLE_FILE" | head -n 1 || true)
      [ -z "$PREAMBLE_HIT" ] \
        || PREAMBLE_OFFENSE="line ${PREAMBLE_HIT%%:*}: repeats the exclusive 'Delivery contract:' line"
    fi
    if [ -n "$PREAMBLE_OFFENSE" ]; then
      echo "error: $BRIEF_PREAMBLE_FILE $PREAMBLE_OFFENSE; firstmate fills, parses, and checks that scaffold line after it scaffolds, so rephrase it" >&2
      exit 1
    fi
    IFS= read -r -d '' PREAMBLE_NOTE <<'EOF' || true
# Captain standing preferences
This section is carried verbatim from this home's private `config/brief-preamble.md`, the captain's worker-relevant standing preferences. Apply them to this task. Do not edit or fill anything inside this section.
EOF
    PREAMBLE_NOTE=${PREAMBLE_NOTE%$'\n'}
    PREAMBLE_SECTION="$PREAMBLE_NOTE
$PREAMBLE_BODY"
  fi
fi

REPO=${POS[1]}

# True when the ship task's repo argument resolves to a checkout (main checkout
# or any worktree) of the same git repository as this code root. This is a
# best-effort convenience for pre-filling the AC99 verification criterion, not
# a safety gate: a repo string that does not resolve to a directory - the
# common bare project-name case - simply gets the plain scaffold.
repo_is_firstmate_code_root() {
  local dir=$1 dir_common root_common
  case "$dir" in
    projects/*) dir="$FM_HOME/projects/${dir#projects/}" ;;
  esac
  [ -d "$dir" ] || return 1
  dir_common=$(cd "$dir" 2>/dev/null && common_dir=$(git rev-parse --git-common-dir 2>/dev/null) && cd "$common_dir" 2>/dev/null && pwd -P) || return 1
  root_common=$(cd "$FM_ROOT" 2>/dev/null && common_dir=$(git rev-parse --git-common-dir 2>/dev/null) && cd "$common_dir" 2>/dev/null && pwd -P) || return 1
  [ -n "$dir_common" ] && [ -n "$root_common" ] && [ "$dir_common" = "$root_common" ]
}

# Reserved acceptance criterion, appended last so task criteria AC1..AC96 never
# collide. The wording follows .no-mistakes.yaml: targeted local verification,
# CI owns broad regression, no local full-suite run.
FIRSTMATE_VERIFICATION_AC=
if repo_is_firstmate_code_root "$REPO"; then
  case "$MODE" in
    local-only)
      # shellcheck disable=SC2016  # single quotes are deliberate: the backticks are literal brief text
      FIRSTMATE_VERIFICATION_AC='- AC99: changed tests green via `bin/fm-test-run.sh --changed` and `FM_LINT_JOBS=1 bin/fm-lint.sh` clean, recorded as an evidence line with the branch head before reporting ready in branch; no local full-suite run is required.'
      ;;
    *)
      # shellcheck disable=SC2016  # single quotes are deliberate: the backticks are literal brief text
      FIRSTMATE_VERIFICATION_AC='- AC99: changed tests green via `bin/fm-test-run.sh --changed` and `FM_LINT_JOBS=1 bin/fm-lint.sh` clean, recorded as an evidence line naming the branch head before the implementation-complete report; no local full-suite run is required; broad regression is owned by the PR GitHub CI per .no-mistakes.yaml.'
      ;;
  esac
fi
SCREEN_CHANGE_AC=
if [ "$SCREEN_CHANGE" -eq 1 ]; then
  SCREEN_CHANGE_AC=$(screen_change_criteria "$ID")
fi

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_LAB_HELPER=$(shell_quote "$FM_ROOT/bin/fm-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
'A named non-`default` session plus a trailing `--session <name>` on every call is the only viable local isolation.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install `trap '\''"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"'\'' EXIT` before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper appends the required trailing `--session "$HERDR_LAB_SESSION"`; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'6. The helper records the live default session before provisioning and verifies the identical fleet state after teardown.' \
'   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The captain fleet uses the running `default` session.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

# Live-ops budget section: the Budget lines exactly as bin/fm-budget.sh parses
# them, plus the wrapper command that enforces them. Empty without --budget.
BUDGET_SECTION=
if [ -n "$BUDGET_LINES" ]; then
  BUDGET_ENV="FM_HOME=$(shell_quote "$FM_HOME")"
  [ -z "${FM_DATA_OVERRIDE:-}" ] || BUDGET_ENV="$BUDGET_ENV FM_DATA_OVERRIDE=$(shell_quote "$DATA")"
  [ -z "${FM_STATE_OVERRIDE:-}" ] || BUDGET_ENV="$BUDGET_ENV FM_STATE_OVERRIDE=$(shell_quote "$STATE")"
  BUDGET_HELPER=$(shell_quote "$FM_ROOT/bin/fm-budget.sh")
  IFS= read -r -d '' BUDGET_SECTION <<EOF || true
# Live-ops budgets
This is a live-ops task: each long step below has a budget the captain enforces, and \`$FM_ROOT/bin/fm-budget.sh\` owns the line format.
${BUDGET_LINES}
Run each budgeted step under the deadline wrapper, never bare, including a step you only wait on: wrap the wait, and the declared stop action stops the real work.
\`$BUDGET_ENV $BUDGET_HELPER run $ID <step> -- <command...>\`
If your tool cannot wait that long, start that command in the background with its output in a log; it enforces the budget either way.
At the budget the wrapper runs the step's declared stop action and appends \`blocked [key=budget-<step>]: <step> over budget <n>s; <outcome>\` to the status file, even while the step is still progressing, then exits 124.
When that happens, stop: do not restart or work around the step, and do not resolve that key yourself; firstmate takes it to the captain and replies with the decision.
Firstmate's watcher also escalates a step past its budget on its own, so losing the wrapper does not lose the escalation, but nothing stops the step then; report that.
A long live step without a Budget line here is not budgeted; append \`needs-decision:\` before starting it.

EOF
fi

if [ "$KIND" = scout ]; then
PROJECT_RULES_SECTION=
if project_switch_on "$DATA" no-deploys "$REPO"; then
  PROJECT_RULES_SECTION=$(no_deploys_section; printf x)
  PROJECT_RULES_SECTION=${PROJECT_RULES_SECTION%x}
fi
cat > "$BRIEF" <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

# Task
{TASK}

${PROJECT_RULES_SECTION}${BUDGET_SECTION}$HERDR_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.
This is a SCOUT task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
   Whenever a turn ends while the task's board row is still in flight, the last status line
   must be terminal (\`done:\`, \`failed:\`, \`needs-decision:\`, \`blocked:\`) or \`$PAUSED_VERB:\`,
   landing within ${IDLE_OPEN_BOUND}s of turn-end - never end on silence or a bare \`working:\`.
   Firstmate's watcher escalates a pane left idle past that bound with its row still in
   flight as \`idle-with-open-work\`. A \`done:\` is the delivery claim and must name the
   report path; teardown refuses a \`done:\` that carries none.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own (an upstream release, a rate-limit reset):
   firstmate then leaves your idle pane alone and rechecks it on a long cadence instead of
   treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
5. If you hit the same obstacle twice, append \`blocked: {why}\` and stop; firstmate will help.
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs. On ANY no-mistakes
   daemon error, append \`blocked: {the daemon error}\` and stop; only firstmate manages the daemon.
8. Commit only with the repository's configured git identity: never override the author or committer via \`git -c user.name=\`/\`user.email\`, \`--author\`, \`GIT_AUTHOR_*\`/\`GIT_COMMITTER_*\` environment variables, or an agent name as author or co-author.

$INBOX_SECTION

$SUBAGENT_SECTION

${PREAMBLE_SECTION:+$PREAMBLE_SECTION

}# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
$CONFIDENCE_SECTION
Before reporting done, read and follow \`$FM_ROOT/.agents/skills/captain-hold-lifecycle/SKILL.md\` and pass its shared completion gate for the report and any visual review.
When the report is complete, append \`done: {one-line conclusion} - report at data/$ID/report.md\` to the status file and stop.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.
EOF
BRIEF_COMMITTED=1
echo "scaffolded: $BRIEF (scout; replace {TASK})"
exit 0
fi

# Ship task: shape Setup / Rule 1 / Definition of done by this task's explicit
# delivery mode, validated above. The generated DOD opens with the fixed
# "Delivery contract: mode=<mode>" line that bin/fm-spawn.sh checks against its own
# explicit --mode before launching.
case "$MODE" in
  direct-PR)
    SETUP2=""
    RULE1='1. Never push to the default branch (push only your `fm/'"$ID"'` branch). Never merge a PR.'
    ;;
  local-only)
    SETUP2=""
    RULE1="1. Never push to any remote and never open a PR. Work only on your \`fm/$ID\` branch; firstmate handles the merge into local \`main\`."
    ;;
  *)  # no-mistakes
    SETUP2="
2. Run \`no-mistakes doctor\`; if it reports the repo is not initialized here, run \`no-mistakes init\`."
    RULE1='1. Never push to the default branch. Never merge a PR.'
    ;;
esac
DOD=$(render_ship_delivery "$ID" "$MODE" "$REPO")

ORCHESTRATION_FRONTMATTER=""
ORCHESTRATION_SECTION=""
if [ "$ORCHESTRATE" -eq 1 ]; then
  IFS= read -r -d '' ORCHESTRATION_FRONTMATTER <<'EOF' || true
---
orchestration: enabled
---

EOF
  IFS= read -r -d '' ORCHESTRATION_SECTION <<'EOF' || true
# Orchestration
This task was opted into native `task` subagent orchestration because it contains 2+ substantial independent workstreams that can execute in parallel, each worth roughly one meaningful agent assignment.
Use orchestration ONLY for 2+ substantial independent workstreams that can execute in parallel, each worth roughly one meaningful agent assignment. Good candidates include multi-component features across separate areas, large refactors or migrations, research plus implementation plus validation, broad audits or reviews, and independent investigation that materially reduces wall-clock time.
Do NOT orchestrate simple bug fixes, small or localized edits, mostly-sequential tasks, overlapping same-file work, or cases where delegation overhead exceeds direct work.
Key question: can you identify at least two substantial pieces that can proceed independently right now? If yes, orchestrate; if no, do the work directly.
Split the work into bounded, non-overlapping assignments and delegate them in parallel; keep integration in your own main trajectory, verify each subagent's results before accepting them, and run the final integration and tests after merging their output.
You remain accountable for integrating and verifying their output.

EOF
fi

IFS= read -r -d '' SHIP_BRIEF <<EOF || true
${ORCHESTRATION_FRONTMATTER:+$ORCHESTRATION_FRONTMATTER}You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

# Task
{TASK}

# Acceptance criteria
- AC1: {ACCEPTANCE CRITERION}${SCREEN_CHANGE_AC:+
$SCREEN_CHANGE_AC}${FIRSTMATE_VERIFICATION_AC:+
$FIRSTMATE_VERIFICATION_AC}

${ORCHESTRATION_SECTION:+$ORCHESTRATION_SECTION}${BUDGET_SECTION}$HERDR_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked: launched in primary checkout, not an isolated worktree\` to the status file and stop.

1. First action: create your branch: \`git checkout -b fm/$ID\`$SETUP2

# Rules
$RULE1
2. Stay inside this worktree; modify nothing outside it.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   firstmate reads your pane for that.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the
   turn after it; continue the same stage until a defined \`done:\` gate under Definition of done.
   Whenever a turn ends while the task's board row is still in flight, the last status line
   must be terminal (\`done:\`, \`failed:\`, \`needs-decision:\`, \`blocked:\`) or \`$PAUSED_VERB:\`,
   landing within ${IDLE_OPEN_BOUND}s of turn-end - never end on silence or a bare \`working:\`.
   Firstmate's watcher escalates a pane left idle past that bound with its row still in
   flight as \`idle-with-open-work\`. A \`done:\` is the delivery claim and must name the
   artifact the Definition of done requires; completion recording and teardown refuse a
   \`done:\` that carries none.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own (an upstream release, a rate-limit reset,
   a scheduled window): firstmate then leaves your idle pane alone and rechecks it on a long
   cadence instead of treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
5. If you hit the same obstacle twice, append \`blocked: {why}\` and stop; firstmate will help.
6. If a decision belongs above the implementation worker (product choices, destructive actions, ask-user findings),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs. On ANY no-mistakes
   daemon error, append \`blocked: {the daemon error}\` and stop; only firstmate manages the daemon.
8. Commit only with the repository's configured git identity: never override the author or committer via \`git -c user.name=\`/\`user.email\`, \`--author\`, \`GIT_AUTHOR_*\`/\`GIT_COMMITTER_*\` environment variables, or an agent name as author or co-author.
9. Gateway checks must use foreground \`hermes gateway run\` through \`bin/fm-hermes-sandbox.sh\`, whose header owns the sandbox contract. Never use gateway service-control subcommands in validation; the sandbox disconnects the real user manager.

$INBOX_SECTION

$SUBAGENT_SECTION

# Project memory
If \`AGENTS.md\` or \`CLAUDE.md\` already exists, or if this task produced durable project-intrinsic knowledge, run \`$FM_ROOT/bin/fm-ensure-agents-md.sh .\` in the worktree.
Record only project knowledge useful to almost every future session.
For anything the codebase already shows, prefer a pointer to the authoritative file, command, or doc over copying the detail.
If you touch a project \`AGENTS.md\` that lacks \`## Maintaining this file\`, add that short self-governance section from \`$FM_ROOT/bin/fm-ensure-agents-md.sh\` in the same pass.
Keep it proportionate: skip \`AGENTS.md\` edits for trivial tasks that produced no durable project knowledge.

${PREAMBLE_SECTION:+$PREAMBLE_SECTION

}$DOD
EOF
if ! FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" \
  FM_RECEIPT_SCAFFOLD_BRIEF="$SHIP_BRIEF" "$FM_ROOT/bin/fm-receipt-store.sh" "$ID" scaffold; then
  echo "error: could not atomically scaffold ship task: $DATA/$ID" >&2
  exit 1
fi
BRIEF_COMMITTED=1
SCAFFOLD_NOTES=
[ -z "$SCREEN_CHANGE_AC" ] || SCAFFOLD_NOTES="; AC97 and AC98 are the screen-change screenshot criteria and must be kept"
[ -z "$FIRSTMATE_VERIFICATION_AC" ] || SCAFFOLD_NOTES="$SCAFFOLD_NOTES; AC99 is pre-filled with the firstmate verification criterion and must be kept"
echo "scaffolded: $BRIEF (ship, mode=$MODE; replace {TASK} and every {ACCEPTANCE CRITERION}$SCAFFOLD_NOTES)"
