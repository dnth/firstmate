---
name: patch-review
description: >-
  Captain-invocable weekly and on-demand review of the areas one project kept patching over the last 7 days, turning each structural cause into a proposal shown as a before/after SVG pair and one Discord button set for which proposals to take.
  Use when the captain invokes /patch-review or asks to review repeated patches, or on a `patch-review` weekly reminder check wake.
user-invocable: true
metadata:
  internal: true
---

# patch-review

`/patch-review` reads one project's last 7 days of merged `main`, ranks the areas that kept getting patched, and proposes one structural fix per real recurring cause as a before/after SVG pair.
The captain picks which proposals to take from one button set, and each pick becomes ordinary ship work.
The review is project-agnostic: the project comes from the captain's request, or from `config/patch-review-reminder` on a reminder wake, never from this skill.

## 1. Scope the run

- **Project** - on `/patch-review` or a repeated-patch request, resolve the project as AGENTS.md section 7 intake requires and name it in plain language.
  On a `patch-review` weekly reminder wake, run once for every project the wake names.
- **Window** - the last 7 days of merged `main`: `git log --since='7 days ago' --first-parent origin/main` plus the merged PR bodies in that range.
  Keep the window fixed at dispatch; the fixed span catches a patch that recurs across review boundaries.
- **Decided proposals** - read `data/patch-review/ledger.md` and carry every line for the project into the scout brief so the scout skips those proposals.
  The ledger path and line format are documented in `docs/configuration.md` under "Patch review reminder".
  When the same cause returns after a skip, say it was decided before instead of re-proposing it.
- **Review directory** - `data/patch-review/<YYYY-MM-DD>-<project-slug>/`, where the slug is the project name lowercased with runs of non-alphanumeric characters replaced by `-`.
  The report and `artifacts/` are copied there when the scout finishes, so every week keeps its own record.
- **Task** - one read-only scout dispatched through the normal lifecycle (AGENTS.md sections 7 and 11): file the backlog item, scaffold with `bin/fm-brief.sh <task-id> <project> --scout`, replace `{TASK}` with the completed template below, and spawn with `bin/fm-spawn.sh`.
  A review never edits project files, opens PRs, issues, or comments, or ships code.
- **Reminder ack** - on a reminder wake, run `state/patch-review-reminder.check.sh --ack` as soon as every named project's scout is filed and spawned.
  The spawned scout tasks then own the in-flight review; an unacked reminder re-wakes firstmate on every check sweep and invites a duplicate review.

## 2. Scout brief template

Replace every `<...>` placeholder, keep the rest as written, and pass the filled block as `{TASK}`.
The scout writes to the report directory the generated Definition of done names (`data/<task-id>/`), with `artifacts/` beside the report.

```
**Patch-pattern review of <PROJECT>.**

The captain wants a review of the changes merged into `main` over the last 7 days: identify the areas that repeatedly received patches, assess whether each has a deeper architectural cause, and propose improvements that prevent the whole class of problems in a structural way.
Present every proposal as a pair of before/after SVG architectural diagrams with big pictures and few words, so the captain can decide which ones to take.

**Scope:** `<WINDOW_SINCE>` through the current `origin/main` head; start from `git log --since='7 days ago' --first-parent origin/main` and read the merged PR bodies in that range.
Read-only: no PRs, issues, comments, or project edits.

**Already decided proposals to skip:** <LEDGER_DECISIONS, or "none">.
Do not re-propose these; if this week's patches hit the same cause, note in one line that it was decided before.

**Method:**

1. **Hotspots:** group the week's commits and PRs by the area they patched: module, file cluster, or operator flow.
   Rank the areas by patch count and churn, and count follow-up fixes to the same area ("fix the fix").
   Verify every candidate against the code instead of assuming it.
2. **Root cause per hotspot:** for each of the top 3-5, decide whether the repeated patches share a deeper architectural cause: a missing abstraction, duplicated state, an implicit contract, a leaky boundary, blocking I/O in async code, or verification that only happens at release time.
   Cite the commits and `file:line` evidence.
   Say plainly when a hotspot is just a busy feature with no structural cause; do not invent one.
3. **Proposals:** for each real structural cause, propose one improvement that removes the whole class of problem.
   Give the before and after structure, the class of bug it removes, which of this week's patches it would have prevented, the rough size (S/M/L), and the risk.
   Check the project's existing ADRs so you neither contradict one nor re-propose a rejected one.
   When inspection finds concrete unfixed bugs on `main`, list them separately with `file:line` evidence, outside the proposals.
4. **Diagrams:** for each proposal, write a pair of self-contained SVGs, `P<n>-before.svg` and `P<n>-after.svg`.
   Use big boxes and arrows with few words (labels of 1-4 words), highlighting the problem in "before" and the change in "after".
   Read `~/.agents/skills/architecture-diagram/SKILL.md` for style, but output plain SVG files, not HTML.
   Keep client data, hostnames, IPs, internal URLs, and secrets out of every diagram.
   Render each pair side by side to `P<n>-pair.png` with a headless browser or `rsvg-convert` if available, and inspect every render.

**Deliverables** in the report directory:
- `report.md`: one line per proposal on top (`P1: <title> - prevents <class> - size - risk`), then the hotspot table, the root-cause evidence, the plain verdicts on non-structural hotspots, the proposals, and any separately found live bugs.
- `artifacts/P<n>-before.svg`, `artifacts/P<n>-after.svg`, and `artifacts/P<n>-pair.png` for each proposal, at most 5 proposals.

Tag every claim `ran`, `cited`, `inferred`, or `guess`.
```

## 3. Present and decide

Completion criterion for this stage: the captain has the proposal summary, the PNG pairs are attached on Discord after screening (or their paths are given when the bridge is off), and one button set asking which proposals to take is posted or asked.

1. Read the scout's `report.md` and confirm every proposal has its before, after, and pair PNG.
   Copy the report and `artifacts/` into the review directory.
   When the week has no real structural cause, relay that in one line, write no ledger line, and stop.
2. Relay the outcome in plain language: one line per proposal with its size and risk, any separately found live bugs, and the report path.
3. Attach the PNG pairs on Discord after media screening.
   - With the local bridge on (`config/ext-bridge`), load `ext-respond` and follow its thread, outbound media, and screening rules: reply in the captain's request thread for `/patch-review`, or open a review thread through `bin/fm-ext-open.sh` for a reminder wake, keyed by this review.
     Look at every `P<n>-pair.png`, screen it under the home's policy, and attach only clear files with `--media`; a post carries at most 4 images, so send any remaining pairs in a follow-up first.
   - Without the bridge, give the proposal summary and review directory path in chat.
4. Post one button set for which proposals to take.
   - With the bridge, make one `bin/fm-ext-ask.sh` call through `ext-respond`'s decision path, holding the decision under the review task.
     Put the recommendation first with `--recommended`: compact bundles of proposal ids, such as the quick wins, plus at most one or two alternatives such as all proposals.
     Say in the text that the captain can reply in words for a different mix, for example "P1 and P4".
     The ask appends `Save and defer` and `Abandon`; pass `--no-standard-options` only when the proposals alone fill all five button slots.
   - Without the bridge, ask the same question in chat and record the reply in words.
   - `captain-hold-lifecycle` owns the hold and the completion gate; do not close the review while its decision is open.
5. Record the captain's decision and file the work.
   - Append one line per decided proposal to `data/patch-review/ledger.md`: `- <YYYY-MM-DD> | <project> | <proposal title> | <taken|skipped> | <task-id or ->`.
   - `Save and defer` writes no ledger line; that proposal stays undecided and returns on the next run.
   - File each `taken` proposal as its own ordinary ship task through the normal lifecycle: a backlog item carrying the proposal title, class, size, risk, before/after structure, and the review directory's `artifacts/P<n>-pair.png` path; scaffold the ship brief with `bin/fm-brief.sh` at the task's delivery mode from AGENTS.md section 7; spawn with `bin/fm-spawn.sh`; then replace the ledger line's task column with the new task id.
   - The review itself never ships a proposal.
