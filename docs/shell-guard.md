# Shell guard PreToolUse seatbelt

This document is the authoritative human-readable contract for the shell guard PreToolUse seatbelt.
`bin/fm-shell-guard-policy.mjs` is the single decision owner.
`bin/fm-shell-guard-pretool-check.sh` is the stable harness transport, home-session scope, and output renderer.
`bin/fm-delete-authority.sh` owns whether the captain named the items a deletion would remove.
The tracked harness adapters forward command text without classifying it.

It belongs to the same family of primary-session guards as the watcher-arm seatbelt ([`arm-pretool-check.md`](arm-pretool-check.md)), the cd-guard ([`cd-guard.md`](cd-guard.md)), the Python runner guard ([`python-guard.md`](python-guard.md)), the subagent-shape guard ([`subagent-guard.md`](subagent-guard.md)), and the turn-end supervision guard ([`turnend-guard.md`](turnend-guard.md)).
Those owners remain authoritative for their own contracts.

## Purpose and boundary

Four rules kept being broken while they lived only in instructions, so the guard denies each one before the command runs.
Its threat model is agent mistakes, the same as the other guards in the family, not a deliberately obfuscated bypass.
It reads the submitted command and never evaluates, sources, or runs any byte of it.

## Scope: firstmate home sessions

The guard fires where `fm_primary_scope_matches` in `bin/fm-primary-scope-lib.sh` does: the primary checkout and every secondmate home, including a leased linked worktree that carries the secondmate marker.
It is a silent no-op for a crewmate or scout, which legitimately writes to its own project copy, and outside a firstmate checkout.
It has no opt-in file and no environment setting that turns it off.

## The four rules

| Code | Denied | Allowed |
| --- | --- | --- |
| `filtered-drain` | `bin/fm-wake-drain.sh` piped into anything, captured into a variable, or redirected to a file the same command does not then `cat` whole | A plain run, a redirect followed by `cat` of that file, and any `--ack-through` call |
| `project-git-write` | A git verb that is not a known read, aimed at a path under `projects/` or at a `worktree=` recorded in `state/*.meta` | Read verbs such as `log`, `show`, `diff`, `status`, and list forms of `branch`, `tag`, `remote`, `config`, `stash`, and `worktree`; the guarded `bin/fm-*.sh` scripts; git in the home itself |
| `project-git-unresolved` | A git write whose folder comes from a value the guard cannot read | The same command with the literal path |
| `unnamed-delete` | A recursive `rm` outside scratch, or a Docker `prune`, of items the captain has not named | The same command once the captain's words name every item |
| `delete-unresolved` | A recursive `rm` outside scratch whose target is a glob, a brace range, a brace word that opens a path such as `{a,b}/x`, an unknown variable, or `xargs` input | Literal paths; comma-list braces such as `/srv/{a,b}` count as their expanded paths |
| `secret-print` | A printing command such as `cat`, `head`, `tail`, `less`, or `grep` that sends a file under `data/secrets/` or a `.env` file to the terminal | Sourcing the file, capturing a value into a variable, redirecting to a file, piping into a command that does not echo, `grep -q`, `-l`, and `-c`, and `.env.example`-style templates |
| `secret-search` | A recursive `grep`, `egrep`, or `fgrep` that prints to the terminal from a folder holding the home's `.env` or `data/secrets/`: the home, `data`, or a parent of them, a glob such as `*` or `data/*` that matches one, and the current folder when none is named; `rg` over those folders only with `-u`, `--no-ignore`, `-uu`, or `--hidden` | `-l`, `-L`, `-c`, `-q`, other folders, captured or redirected output, plain `rg`, and `--exclude=.env` plus `--exclude-dir=secrets` (or `data`, for a plain folder above it) covering every secret the folder holds |

`git fetch` is a write, because it moves refs in the clone.
The git folder is found from `-C`, `--git-dir`, `--work-tree`, `GIT_DIR=`, `GIT_WORK_TREE=`, and an earlier `cd` in the same command.

Every rule also applies to the command a run wrapper starts: `nice`, `ionice`, `chrt`, `taskset`, `setsid`, `stdbuf`, `flock`, `watch`, `doas`, `time`, and `unbuffer`, including the command string of `flock -c` and `watch`.

Scratch is anything below `/tmp`, and `data/<id>/scratch` in the home.
A path counts as scratch only when both its written form and its symlink-resolved form are inside, and never when it is elsewhere in the home.
`/tmp` itself and `/tmp/*` are not scratch.
A target ending in `/` names the folder a symlink points to, because `rm -rf link/` empties it.

A path is resolved from literal text, `~`, `HOME`, `FM_HOME`, `TMPDIR`, `PWD`, `$(pwd)`, `$(mktemp ...)`, and variables or `for` lists assigned earlier in the same command.

## Named deletions

The [`bin/fm-delete-authority.sh`](../bin/fm-delete-authority.sh) header owns which recorded words name an item, the numbered cleanup offer, and how a Docker prune is expanded into the objects it would remove.
The words come from the captain's words record and pass the check that [`bin/fm-captain-words.sh`](../bin/fm-captain-words.sh) owns.
A prune is refused when Docker cannot list its targets.

## Filtered drains at run time

The pre-tool check cannot see a filter added inside a script, so `bin/fm-wake-drain.sh` also refuses for itself when another process reads its standard output as standard input, and then refuses acknowledgement until a whole presentation; its header owns that contract.
The two checks cover each other: OMP runs `head`, `grep`, and similar filters inside its own process, where the script cannot see them, and there the pre-tool check is the one that applies.

## Accepted non-goals

- A command run on another host through `ssh` or `bin/fm-on.sh`, or inside a script file, is not inspected.
- `find -delete`, `rsync --delete`, `docker rmi`, and a non-recursive `rm` are not covered.
- A harness file-reading tool is not a shell command, so it is not covered.
- A sequence of tool calls is not tracked: a value assigned in an earlier call is unknown, which denies a write or deletion that depends on it.
- Malformed or untokenizable syntax, including a one-line `case`, fails open, matching the sibling guards.

## Transport and output contract

The transport shapes, fail-open behavior, and deny output are identical to the cd-guard's, which [`cd-guard.md`](cd-guard.md) owns.
The prefilter hands the policy only commands that contain `git`, `rm`, `docker`, `fm-wake-drain`, `secrets`, `.env`, `grep`, `rg`, or a quoting-decoder marker.

## Harness wiring

| Harness | Entry |
| --- | --- |
| Claude | `.claude/settings.json` PreToolUse Bash hook with `--claude` |
| Codex | `.codex/hooks.json` PreToolUse hook |
| Grok | `.grok/hooks/fm-primary-shell-guard-check.json` |
| OpenCode | `.opencode/plugins/fm-primary-shell-guard-check.js` |
| Pi / pi-signed | `.pi/extensions/fm-primary-turnend-guard.ts` `tool_call` handler |
| OMP | `.omp/extensions/fm-primary-omp.ts` `tool_call` handler |

The OMP supervision branch runs its own shell without these hooks; there the drain's own run-time check applies.

## Automated validation

`tests/fm-shell-guard-pretool-check.test.sh` owns the decision table, the scope, and every adapter except OMP's, which `tests/fm-omp-primary.test.sh` covers.
`tests/fm-delete-authority.test.sh` owns the naming rules, offers, and prunes.
`tests/fm-wake-queue.test.sh` owns the drain's run-time refusal.
