---
name: upstream-port
description: >-
  Upstream-port playbook for this fork: the value-ranked candidate survey with feature-presence checks, why-now reasons, and buttons, plus the procedure for porting an upstream kunchenguid/firstmate commit or PR into this fork.
  Use when the captain invokes `/upstream-port` or asks for an upstream port survey or the older backlog, before porting an upstream commit or PR, when deciding whether an upstream change is already ported, or on an `upstream-port-reminder` check wake.
user-invocable: true
metadata:
  internal: true
---

# upstream-port

A Firstmate-fork change starts from `kunchenguid/firstmate` upstream and current `main`.
The upstream remote is `upstream`.

## Candidate discovery

1. Run `git fetch upstream`.
2. Find candidates with `git log --oneline main..upstream/main`, or run `bin/fm-upstream-port-candidates.sh` for the filtered, de-duplicated, ranked digest.
   - The script's header owns its flags, fork-area filter, already-ported exclusion, ranking, and JSON schema.
   - The digest drops candidates already recorded as presented unless `--include-seen` adds them for an older-backlog survey; `--presence <sha>` prints the presence evidence for one upstream commit.
   - It keeps commits touching areas this fork runs: watcher, spawn and teardown, OMP, herdr, agy, the ext bridge and Discord, quota and dispatch, and second mates.
   - For a named upstream commit or PR, read `git show <sha>` and its touched files directly.

## Prove absence before porting

Before writing code, prove the change is absent from the fork:

- Start with `bin/fm-upstream-port-candidates.sh --presence <sha>` for machine-readable evidence: touched files with whether each exists at main, the SHA and normalized-subject marker verdicts, and added long flags, uppercase identifiers, and function names that also appear in main with `path:line` matches - then inspect what those matches actually implement.
- Grep the fork for its behavior and markers - flags, strings, filenames, or the observable behavior - not only its upstream PR number.
- Check the fork log for an earlier port, including the candidate script's marker and normalized-subject matches against fork-only commits (`main ^upstream/main`) and a hand check with `git log main --grep=<upstream-sha-prefix>`.
  A marker is the upstream full SHA or any abbreviation of 7 or more hex characters, bounded by non-hex characters, so cite the upstream SHA that way in a port's commit message.

A touched file existing or a token matching is a lead, not proof of presence.
If an equivalent change already exists, stop and report it with the evidence instead of duplicating it.
A change that was only partially ported names which behavior is still missing and why.

## Survey candidates by value

Run this survey both on demand - when the captain invokes `/upstream-port`, asks for an upstream port survey, or asks for "the older backlog" - and on a weekly reminder wake, which is a `check:` wake carrying `upstream-port: <keys> - weekly reminder to run the upstream port digest`.

1. Run `git fetch upstream` in this home's firstmate clone.
2. Run `bin/fm-upstream-port-candidates.sh` and read its JSON `candidates`.
   - Normally candidates already recorded as presented are excluded.
     When the captain asks for "the older backlog", run with `--include-seen` so those previously shown candidates are ranked alongside any new ones.
   - When `.total` is 0 on demand and the captain did not ask for the older backlog, say nothing new is waiting to port and stop without recording or buttons.
   - On a weekly reminder wake with 0 candidates, record nothing and acknowledge the reminder with `state/upstream-port-reminder.check.sh --ack`.
3. For every candidate, judge presence, value, effort, and risk before choosing what to present:
   - **Presence:** follow "Prove absence before porting" above, starting from the `--presence` report, and drop any candidate whose behavior this fork already has.
     Cite the evidence; for a partial port name what is still missing.
   - **Value to this fork:** rate high, medium, or low against concrete evidence from this home - recurring alarms or failures in its records, open board items, and the runtimes and backends this fork actually uses.
     Cite the evidence for every rating; a candidate with no evidence is low and labeled inferred or guess.
   - **Effort and risk:** give S, M, or L effort and low, medium, or high risk, naming the diverged fork areas the commit touches (watcher and OMP, herdr, ext bridge and Discord, remote second mates and runpod, quota and dispatch), the tests it needs, and any safety or authority consequence.
   - **Why now:** write one line tying the candidate to that evidence.
4. Rank survivors by value to this fork, not by the digest score, and present the top three (or fewer when fewer survive).
   For each, show its subject, short SHA, PR URL when one exists, areas, the why-now line, value with its cited evidence, and effort and risk, then ask which to port with one button per presented candidate.
   - With the local Communication Officer bridge enabled (`config/ext-bridge`), load `ext-respond` and follow its decision-button and thread procedure: on the weekly wake open or reuse the captain's Firstmate thread with `bin/fm-ext-open.sh` keyed `upstream-port-reminder`, on demand reply in the captain's request thread, and post the choice through `bin/fm-ext-ask.sh` with one `--option` per candidate, marking the top-value candidate `--recommended`.
   - Without the bridge, report the same top three in chat and ask the captain which to port.
   - File any board hold the decision needs through `captain-hold-lifecycle`.
5. After the post or report, record each presented candidate and each candidate dropped as already present with `bin/fm-upstream-port-candidates.sh --record <sha>` (one per SHA; an already recorded SHA is skipped, with or without `--include-seen`).
   - Record a candidate dropped as already present only with its presence evidence cited in the post or report, so it leaves later digests on that evidence.
   - Do not record a candidate dropped only for low value; it stays eligible so a later change in this fork's needs can surface it.
   - On the weekly reminder wake, acknowledge it with `state/upstream-port-reminder.check.sh --ack` so the week settles.
   - On an on-demand run, leave the reminder's pending state untouched.
   - Other unpresented candidates stay unrecorded, so a candidate ranked fourth or lower returns in a later digest.

## Map hunks onto the fork

Copy behavior, not diffs.
Read the fork's current implementation of every upstream-touched file before editing, because several areas have diverged and an upstream hunk usually needs adaptation:

- the OMP extension-owned watcher (`.omp/extensions/fm-fleet-hooks.ts` and `bin/fm-primary-watch-core.ts`) beside `bin/fm-watch.sh`;
- the herdr backend (`bin/backends/herdr.sh` and `bin/fm-herdr-*`);
- the Discord bridge (`bin/fm-ext-*` and `contrib/hermes-gateway-firstmate-comms/`);
- remote second mates (`bin/fm-secondmate-*`, `bin/fm-remote-*`, and `bin/fm-runpod*`).

For each upstream commit, list its touched files and map every hunk either to the fork's current code or to the reason it does not apply.
Record that mapping in the PR evidence so a reviewer can check the adaptation rather than compare diffs blindly.

## Brief shape: tests first

Write a ship brief that carries:

- the upstream commit or PR being ported and the fork-specific adaptation for each diverged area;
- acceptance criteria that require the upstream test cases ported and adapted to the fork's harness first - failing before the change and passing after;
- fork-specific negative cases for the diverged areas above, so the fork's own behavior is pinned as well as upstream's;
- the OMP worker constraints:
  - a port whose tests exercise the fork's tracked `.omp/extensions` is launched on OMP with `--allow-project-omp-extensions` under the explicit captain approval that flag requires;
  - when running OMP-related tests inside an OMP worker, unset `FM_TASK_ID` and every `FM_OMP_TASK_*` variable for the test process.

Keep the port's delivery mode on AGENTS.md section 7's classification: authoritative documentation, skills, and code go through no-mistakes, while eligible prose-only changes may go direct-PR.
A home's own stricter captain preference applies at intake and stays out of this procedure.

## After the merge

- Update this home through the `updatefirstmate` skill under its own authority; do not hand-run its commands.
- Restart second mates only through the `secondmate-provisioning` skill under its own authority, on the homes that skill says to restart.
- Keep private home paths, host names, and second-mate names out of tracked skill text and scripts.

The weekly reminder wake uses the same "Survey candidates by value" procedure above; firstmate handles that wake under this skill.
