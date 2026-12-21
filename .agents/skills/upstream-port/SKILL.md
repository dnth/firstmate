---
name: upstream-port
description: >-
  Agent-only playbook for porting upstream kunchenguid/firstmate changes into this fork and handling the weekly port-candidate digest wake.
  Load before porting an upstream commit or PR into this fork, when deciding whether an upstream change is already ported, or on an `upstream-port-reminder` check wake.
user-invocable: false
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
   - It keeps commits touching areas this fork runs: watcher, spawn and teardown, OMP, herdr, agy, the ext bridge and Discord, quota and dispatch, and second mates.
   - For a named upstream commit or PR, read `git show <sha>` and its touched files directly.

## Prove absence before porting

Before writing code, prove the change is absent from the fork:

- Grep the fork for its behavior and markers - flags, strings, filenames, or the observable behavior - not only its upstream PR number.
- Check the fork log for an earlier port, including the candidate script's marker and normalized-subject matches against fork-only commits (`main ^upstream/main`) and a hand check with `git log main --grep=<upstream-sha-prefix>`.
  A marker is the upstream full SHA or any abbreviation of 7 or more hex characters, bounded by non-hex characters, so cite the upstream SHA that way in a port's commit message.

If an equivalent change already exists, stop and report it with the evidence instead of duplicating it.
A change that was only partially ported names which behavior is still missing and why.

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

## Weekly digest wake

A `check:` wake carrying `upstream-port: <keys> - weekly reminder to run the upstream port digest` means the weekly reminder fired.

1. Run `git fetch upstream` in this home's firstmate clone.
2. Run `bin/fm-upstream-port-candidates.sh` and read its JSON `candidates` list, which is already filtered to fork-relevant areas, de-duplicated against ported changes, and ranked.
3. Present the top three candidates (or fewer) to the captain, each with its areas, short SHA, subject, and PR URL, and ask which to port with buttons to the captain's Firstmate thread.
   - With the local Communication Officer bridge enabled (`config/ext-bridge`), load `ext-respond` and follow its decision-button and opened-thread procedure: open or reuse the captain's Firstmate thread with `bin/fm-ext-open.sh` keyed `upstream-port-reminder`, and post the choice through the bridge's choice-post owner with one option per candidate.
   - Without the bridge, report the top three in chat and ask the captain which to port.
   - File any board hold the decision needs through `captain-hold-lifecycle`.
4. After the post or report, record exactly the presented candidates with `bin/fm-upstream-port-candidates.sh --record <sha>` (one `--record` per presented SHA), then acknowledge the reminder with `state/upstream-port-reminder.check.sh --ack` so the week settles.
   - Unpresented candidates stay unrecorded, so a candidate ranked fourth or lower comes back in a later digest.
   - An empty candidate list earns a no-new-candidates outcome; record nothing and acknowledge.
