# Runtime backend verification

Audience: maintainer verification.

This record contains reusable version-scoped evidence for active runtime guarantees.
The backend guides own current setup, safety boundaries, and limitations.
Exact task chronology, branch names, temporary homes, local paths, process ids, thread ids, and delivery transcripts remain in private reports or PR evidence.
Commands below are recorded as they ran on their dates; a re-run of any forced cleanup step now uses `bin/fm-teardown.sh <id> --force --captain-instruction "<the captain's recorded words naming <id>>"` (owner: [`bin/fm-captain-words.sh`](../../bin/fm-captain-words.sh)).

## tmux

Foreground-process behavior was verified on 2026-07-07 with tmux 3.6a on macOS.

```sh
tmux new-session -d -s fmtest -n testwin
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin 'sleep 30' Enter
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin C-c
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
```

Observed output:

```text
zsh
sleep
zsh
```

A persistent parent shell waiting for a child remained reported as the parent process, while a shell that directly execed a simple command changed identity with the process itself.
Pi and pi-signed 0.82.0 were reverified on 2026-07-27 through real isolated `fm-spawn.sh` launches.

Dead-endpoint relaunch was reverified on 2026-09-19 for tmux: `tests/fm-spawn-relaunch-dead-endpoint.test.sh` proved that a structurally missing endpoint recreates in the recorded worktree only after ownership checks, while live, ambiguous, foreign-worktree, and unverified states refuse; the complete command list and bounded output are recorded in [`verification/spawn-relaunch.md`](spawn-relaunch.md#dead-endpoint-relaunch-recovery-2026-09-19).

### Agent liveness name sources

The earlier record that every harness is observed under its own `#{pane_current_command}` no longer holds and has been replaced by the per-harness evidence below.
In this macOS run that reading reflected a rewritable process title rather than stable executable identity, so it is now one of two independent name sources rather than the sole basis of a verdict.

All seven verified adapters were relaunched on 2026-08-03 with tmux 3.6a on macOS 26.5.2 arm64, each on a private socket in an isolated lab.

```sh
tmux -L "$socket" new-window -d -t "$session:" -n "$harness" -c "$wt" -- "$bin"
tmux -L "$socket" display-message -p -t "$session:$harness" '#{pane_current_command}'
ps -t "${tty#/dev/}" -o pgid=,tpgid=,comm=      # rows where pgid = tpgid
```

Observed identities, and the resulting verdict:

| Harness | Version | `#{pane_current_command}` | Foreground `comm` | Verdict |
| --- | --- | --- | --- | --- |
| claude | 2.1.220 | `2.1.220` | `claude` | alive |
| codex | codex-cli 0.146.0 | `codex` | `codex` | alive |
| opencode | 1.18.11 | `opencode` | `opencode` | alive |
| pi | 0.82.0 | `pi-launcher` | `pi-signed`, `pi` | alive |
| pi-signed | 0.82.0 | `pi-launcher` | `pi-signed`, `pi` | alive |
| grok | 0.2.118 | `grok-0.2.118-ma` | `grok` | alive |
| kimi | 0.31.1 | `kimi` | `kimi` | alive |

Claude Code is the harness whose title no longer attributes it at all; every other adapter is currently attributed by both sources.
Codex reported `codex-aarch64-a` at 0.145.0 and `codex` at 0.146.0, and Kimi Code reported `kimi-code` as its foreground `comm` at 0.29.1 and `kimi` at 0.31.1, so these identities move between ordinary patch releases in both directions.
That is the evidence for treating any single process name as a surface under vendor control rather than a stable contract.

`#{pane_current_command}` and foreground `ps -o comm=` read different name fields, but which one preserves executable identity is platform-dependent.
On macOS the pane command reflected the rewritable title while the full install path could survive in `ps -o comm=`; in the Linux portable regression those roles reversed for the version-named native executable, with the identifying path retained in argv[0].
The classifier therefore accepts a harness basename first, then an exact harness path component in the full executable path, then the same component in argv[0], without depending on which field carries it on a given platform.

The portable regression is CI-enforced, while the real-harness drift guard is opt-in under the policy in `.agents/skills/firstmate-coding-guidelines/SKILL.md`.
Run the live guard after any harness upgrade and before trusting or refreshing the table above:

```sh
FM_HARNESS_LIVENESS_DRIFT=1 bin/fm-test-run.sh tests/fm-harness-liveness-drift-live-e2e.test.sh
```

Bounded output from the run that produced the table:

```text
ok - harness liveness: claude 2.1.220 (Claude Code) classifies alive
# claude 2.1.220 (Claude Code): title='2.1.220' foreground=[claude ]
# checked 7 installed harness(es)
```

Installed-wrapper checks:

```sh
basename "$(command -v pi-signed)"
pi-signed --version
pi --version
```

Observed bounded output:

```text
pi-signed
0.82.0
0.82.0
```

The isolated process and endpoint checks used:

```sh
tmux display-message -p -t "$target" '#{pane_current_command}'
ps -o comm= -p "$wrapper_pid"
ps -o comm= -p "$engine_pid"
FM_HOME="$fixture_home" bin/fm-crew-state.sh "$task_id"
```

Observed bounded shapes:

```text
pi-launcher
.../pi-signed
.../Pi Launcher.app/Contents/Resources/pi/pi
state: done ...
```

Both launches executed a submitted tool instruction and published the generated `turn_end` notification.
The pi-signed launch retained `harness=pi-signed`, while the plain comparison retained `harness=pi`.
The exact wrapper ancestry was `pi-signed` parent to Pi engine child, and the plain Pi Launcher path also traversed the signed wrapper on this installation.
That shared plain-Pi path is retained as disconfirming evidence against using ancestry as runtime-selection authority.
Firstmate therefore sets the exact `FM_PI_HARNESS` selection marker on both worker launch paths, while an unmarked Pi-family process remains `pi`.
Both recorded runtime identities now classify the exact `pi-launcher` foreground command as `alive`.

### Hermes crewmate mechanics

Hermes Agent v0.20.0 was verified on 2026-08-25 against `gpt-5.6-sol` through the OpenAI Codex provider.
The tmux E2E used a private `TMUX_TMPDIR`, a temporary mode-700 `HERMES_HOME`, a temporary Firstmate home, and disposable git worktrees.
The Herdr E2E used only the guarded `fm-herdr-lab.sh` interface and the named session `fm-lab-hermes-tui-adapt-1672570-30455`.
The lab helper's before-and-after tripwire preserved the running `default` session, and the pre-existing stray `default:w80:p2` pane was never addressed.

```sh
FM_HERMES_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-hermes-live-e2e.test.sh

FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-spawn.sh hermes-live-worker "$PROJECT" \
  --harness hermes --backend tmux --model gpt-5.6-sol --effort low \
  --mode local-only --yolo off

FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-send.sh hermes-live-worker \
  'Use terminal_tool to run sleep 5, then reply exactly HERMES-TUI-STEER-OK.'

FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-send.sh hermes-live-worker /fmnative

FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-send.sh hermes-live-worker --key C-c

FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-send.sh hermes-live-worker /exit
```

Observed bounded output:

```text
command: fm-spawn hermes-live-worker --harness hermes --backend tmux --model gpt-5.6-sol --effort low
output: persistent=yes session=20260825_022814_bd8c33 turn_end=published busy=idle hermes-hook
command: fm-send hermes-live-worker "Use terminal_tool to run sleep 5 ..."
output: submit=verified busy=busy hermes-hook idle=idle hermes-hook turn_end=published
command: fm-send hermes-live-worker /fmnative
output: native_skill=/fmnative send=0 busy=busy hermes-hook idle=idle hermes-hook turn_end=published
command: fm-send hermes-live-worker "sleep 20"; fm-send hermes-live-worker --key C-c
output: interrupt=C-c state=idle fm-interrupt turn_end=published
command: fm-send hermes-live-worker /exit
output: exit=0 foreground=shell
command: fm-spawn hermes-live-worker ... --resume 20260825_022814_bd8c33 (from task state)
output: same_session=yes context=HERMES-TUI-RESUME-825
command: fm-spawn hermes-live-scout --scout --harness hermes --backend tmux
output: scout_persistent=yes turn_end=published
ok - Hermes Agent v0.20.0 (2026.8.3) persistent Hermes TUI: crew/scout launch, composer steer, native skill turn, busy->idle, turn-end, interrupt, exit, and exact-session resume
```

The persistent-TUI and lifecycle facts remain current, while the ordinary-text transport shown in this dated transcript was superseded by the local steering inbox; [Local steering inbox](#local-steering-inbox) below owns the current general live record-to-ack proof, `tests/fm-hermes-harness.test.sh` covers Hermes routing deterministically, and the native skill remains the typed-composer proof.
The live busy surface had two independent positive signals: `Ctrl+C to interrupt…` in the composer and the status rule's `· <elapsed>` segment.
The structural `─ ready │` rule proved idle after both normal completion and interruption.
Those two rendered signals are what the missing-record fallback reads; they are not what the transcript above sampled. A valid trusted lifecycle record decides classification in both directions, and the rendered tail is captured only after the record read finds no valid record, so every sample above - taken once the bridge had already published a record - reports `hermes-hook` in both states. That ordering is what keeps a lagging busy redraw from letting `--key C-c` reach an already-idle TUI and exit it, and it is why no `hermes-tui` verdict appears in a record-backed sample.
A native profile skill (`$HERMES_HOME/skills/fmnative/SKILL.md`, typed as the bare `/fmnative`) started a real model turn: `fm-send` exited 0 on its `pre_llm_call` turn-start proof, the busy surface appeared, the per-generation turn-end notification fired, and the model spoke the skill's token.
That is the fail-closed contract holding for the native branch - a slash command that Hermes handled locally instead would have produced a `delivered-no-turn` failure rather than success.
The `firstmate-lifecycle` profile plugin forwarded `on_session_start`, `pre_llm_call`, and `on_session_end` from the TUI gateway worker into the guarded shell handler, which captured the exact durable session and published each turn-end notification through the per-generation contract.
Direct config shell hooks were disconfirming evidence for the TUI path: v0.20.0 logged them as registered in the wrapper process but did not invoke them from gateway turns.
The CLI `--reasoning low` value was also disconfirming by itself because v0.20.0's Python TUI launcher dropped it and initially rendered the profile's `high` value.
The session-scoped `/reasoning low` setup command changed the live footer to `gpt 5.6 sol low` without changing the global reasoning setting.
That local slash command does not start an agent turn, so its launch-time submission uses structural composer clearing instead of Herdr's ordinary working-state proof.
The tmux probe also proved that Hermes' busy placeholder must classify as empty composer content, because a false pending verdict sends a second empty Enter and Hermes interprets the double Enter as an interrupt.
The named Herdr lab ran once on 2026-08-25 under the earlier classification ordering and has not been rerun; its verdicts are recorded here as captured. It independently produced `spawned ... window=fm-lab-hermes-tui-adapt-1672570-30455:w1:p6`, `busy hermes-tui`, `idle hermes-tui` (both rendered verdicts predate the record-first precedence change - under the shipped ordering the same samples report `hermes-hook`, as the rerun tmux transcript above shows), `HERMES-HERDR-STEER-OK`, an `interrupted` transcript line after `C-c`, `HERDR-RESUME-825` after relaunch on `w1:p7`, and `HERMES-HERDR-SCOUT-OK` on `w1:p9`.
The Herdr `/exit` path required a bounded process-exit wait because the TUI can spend tens of seconds shutting down MCP and child resources after the slash command clears its composer.

### Hermes v0.23.1 provider and launch addendum

Hermes Agent v0.23.1 (2026.9.24) was verified on 2026-12-11 on tmux against Anthropic `claude-opus-5-5` at effort `high`.
The run used a private `TMUX_TMPDIR`, a temporary mode-700 `HERMES_HOME` copied from the live profile without its Firstmate hook markers, a temporary Firstmate home, and a throwaway git repository, all under `/tmp`, with the caller environment cleared (`env -i`) apart from `HOME`, `USER`, `PATH`, `TERM`, and `LANG`.

```sh
env -i HOME="$HOME" USER="$USER" PATH="$PATH" TERM=xterm-256color LANG=C.UTF-8 \
  TMUX_TMPDIR="$LAB/tmux" HERMES_HOME="$PROFILE" FM_HOME="$FMH" FM_SPAWN_NO_GUARD=1 \
  bin/fm-spawn.sh hermes-opus-proof "$PROJECT" --harness hermes --backend tmux \
  --model anthropic/claude-opus-5-5 --effort high --mode local-only --yolo off
env -i ... bin/fm-send.sh hermes-opus-proof /exit
env -i ... bin/fm-teardown.sh hermes-opus-proof --force
```

Observed bounded output:

```text
spawned hermes-opus-proof harness=hermes kind=ship mode=local-only yolo=off window=firstmate:fm-hermes-opus-proof
state: hermes-opus-proof.hermes-session
state: hermes-opus-proof.hermes-started
state: hermes-opus-proof.turn-ended.s1796975745.3502043.3400
hermes-session: local-d3f7f36131f3eedba653cf1a446d86bdac52412aeec8267feb7739c5d1978631
model=anthropic/claude-opus-5-5
effort=high
busy_state: idle hermes-hook
 ·  reasoning: high
 ┊  HERMES-OPUS-PROOF-OK
 ─ ready │ opus 5.5 high │ 20.6k/1M │ 17s
exit_rc=0
foreground: zsh
teardown_rc=0
```

Four v0.23.1 behaviors differ from the v0.20.0 record above.
The TUI launcher refuses `--reasoning` with `Error: Unsupported --tui options: --reasoning. No session was started.`, so the launch carries no CLI effort flag and the session-scoped `/reasoning` command alone sets the effort.
An interactive launch on a profile that never answered the shared-metrics question parks indefinitely on a `Help improve Hermes?` picker; `HERMES_NONINTERACTIVE=1` skips that offer without recording an answer.
Every TUI turn runs in one shared gateway process whose working directory is the Hermes install tree, not the session's directory, so the lifecycle plugin reads the turn's pinned cwd from `agent.runtime_cwd.resolve_agent_cwd()`; an instrumented plugin recorded `proc_cwd` `/home/dnth/.hermes/hermes-agent` beside the session's `--in` directory.
The installed launcher is a shell chain that execs `python3 -I -c <script> "$@"`, so the foreground argv no longer names the recorded executable and tmux liveness attributes the process by the task's own `chat --tui --in <worktree>` arguments instead.
A fresh `HERMES_HOME` also installs an isolated per-data-root dependency set (about 1.2 GB) on its first launch, which outlasts the 60 s ready gate, so the run reused a profile pre-warmed by one manual launch.
For the same reason `tests/fm-hermes-live-e2e.test.sh`, which creates a fresh profile, has not been rerun on v0.23.1; its `FM_HERMES_LIVE_MODEL` and `FM_HERMES_LIVE_EFFORT` variables select the provider-qualified model and effort for that run.

On 2026-12-11 the same Hermes Agent v0.23.1 install was verified on Herdr against the owner's real Hermes home (`~/.hermes`, with Discord and Telegram connected to its long-running `hermes-gateway` systemd user service), with a temporary Firstmate home, a throwaway repository, and the named lab session from `fm-herdr-lab.sh`.
The first real-home attempt had failed because that gateway was restarted before the first post-v0.23.1 spawn rewrote the lifecycle plugin, so it kept running the older plugin, which forwarded the gateway's own working directory (`~/.hermes`) and never matched a worktree.
The installer now refuses a spawn while the profile's `gateway.pid` names a live gateway that started before `plugin.yaml` or `__init__.py` was last written, or when that install run rewrote `config.yaml`.
A `config.yaml` rewrite refuses only on the install run that performs it, so a retry before the gateway restarts can pass.
Against a byte copy of that home with the live gateway record it printed `refused: the running Hermes gateway for <home> (pid 438296, started 2026-12-11T17:03:49+08:00) loaded an older Firstmate lifecycle plugin than <home>/plugins/firstmate-lifecycle/__init__.py (written 2026-12-11T17:05:11+08:00)` and wrote nothing.
After one gateway restart:

```sh
HERDR_SESSION="$HERDR_LAB_SESSION" FM_HOME="$FMH" FM_SPAWN_NO_GUARD=1 \
  bin/fm-spawn.sh "$ID" "$PROJECT" --harness hermes --backend herdr \
  --model anthropic/claude-opus-5-5 --effort high --mode local-only --yolo off
HERDR_SESSION="$HERDR_LAB_SESSION" FM_HOME="$FMH" bin/fm-send.sh "$ID" /exit
HERDR_SESSION="$HERDR_LAB_SESSION" FM_HOME="$FMH" bin/fm-teardown.sh "$ID" --force
```

```text
spawned hermes-realhome-2819403 harness=hermes kind=ship mode=local-only yolo=off window=fm-lab-fm-hermes-realho-2819444-26038:w1:p2
spawn_rc=0 elapsed=21s
hermes-session: local-0c32688a930122005402a4aac4c7f8467c1df40a603ec36f506ff5f5fe409cf2
hermes-started: local-0c32688a...09cf2:pre_llm_call:2883663:<nonce>
turn-ended: hermes-realhome-2819403.turn-ended.s1796981677.2823713.5019
busy_state: idle hermes-hook event=session-end
 ·  reasoning: high
 ┊  HERMES-REALHOME-OK
 ─ ready │ opus 5.5 high │ 30.5k/1M
exit_rc=0
teardown_rc=0
lab_teardown_rc=0
```

### Hermes task-owned process teardown

Hermes Agent v0.20.0 and Herdr 0.7.3 were verified on 2026-08-25 against the ownership selector at head `aa25fee3`.
Both probes ran from the no-mistakes gate worktree at that exact head, so the results below are the selector as it merges.
The commits after that head touch only documentation, tests, code comments, and two added stderr lines on the unproven-ownership warning path, so the ownership selector this record proves is unchanged.
The tmux verification used the live adapter test's private Hermes profile and tmux server, and tore down an active scout whose persistent TUI was still running.
The Herdr verification used only `fm-herdr-lab.sh` for session lifecycle, with the generated non-default session `fm-lab-fm-hermes-final-3715267-15309`.
The Herdr probe set the test-only `FM_GATE_REFUSE_BYPASS=1` because the code under test ran from the gate worktree.
The default Herdr session remained running with the same fleet identity before and after the probe.

```sh
FM_HERMES_LIVE_E2E=1 bin/fm-test-run.sh tests/fm-hermes-live-e2e.test.sh

HERDR_LAB_HELPER=/home/dnth/Desktop/firstmate/bin/fm-herdr-lab.sh
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-hermes-final)
trap '"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"' EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"

env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_WORKSPACE_ID -u HERDR_TAB_ID \
  -u HERDR_SOCKET_PATH HERDR_SESSION="$HERDR_LAB_SESSION" \
  FM_GATE_REFUSE_BYPASS=1 FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-spawn.sh hermes-herdr-final-live "$PROJECT" \
  --harness hermes --backend herdr --model gpt-5.6-sol --effort low \
  --mode local-only --yolo off

env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_WORKSPACE_ID -u HERDR_TAB_ID \
  -u HERDR_SOCKET_PATH HERDR_SESSION="$HERDR_LAB_SESSION" \
  FM_GATE_REFUSE_BYPASS=1 FM_HOME="$FM_LIVE_HOME" HERMES_HOME="$PROFILE" \
  bin/fm-teardown.sh hermes-herdr-final-live --force
```

Observed bounded output:

```text
tmux:
output: marker_scan_selfcheck=ok unreadable_procfs_fallthrough=ps
command: fm-teardown hermes-live-scout (persistent TUI still running, no /exit)
teardown: reaping leaked worktree process(es) for hermes-live-scout: 3589231 3589232 3590357 3590605 3590652 3591036 3591038 3591040 3591042 3591044 3591046 3591047 3591051 3591210 3591250 3591297 3591412 3591558 3591566 3591568 3591571 3591572 3591595 3591600 3591613 3591638 3591639
output: active_teardown=yes pane_root=3588600 owned_before=3588600 3588977 3589231 3589232 3590357 3590605 3590652 3591036 3591038 3591040 3591042 3591044 3591046 3591047 3591051 3591210 3591250 3591297 3591412 3591558 3591566 3591568 3591571 3591572 3591595 3591600 3591613 3591638 3591639 tracked_survivors=0 survivors=0
ok - Hermes Agent v0.20.0 (2026.8.3) persistent Hermes TUI: crew/scout launch, composer steer, native skill turn, busy->idle, turn-end, interrupt, exit, and exact-session resume
output: cleanup_owned_processes=0 cleanup_temp_dirs=0
FM_TEST_END ... exit=0 duration_ms=161567

Herdr:
spawned hermes-herdr-final-live ... window=fm-lab-fm-hermes-final-3715267-15309:w1:p2
output: active=yes marker_roots=3729447 3729989 3730043 3730100 3730101 owned_count=25 roles=MainThread,bun,chrome,git,git-remote-http,hermes,hound,python,python3,tradingview-mcp,uv
teardown: reaping leaked worktree process(es) for hermes-herdr-final-live: 3726376 3726377 3729447 3729989 3730043 3730100 3730101 3731196 3731198 3731201 3731204 3731220 3731221 3731223 3731227 3731505 3731549 3731744 3731941 3732033 3732042 3732044 3732047 3732048 3732071 3732076 3732117 3732141 3732142
output: captured_survivors=0 marker_survivors=0 personal_unchanged=4
output: session_state={"lab":[],"default":[{"name":"default","running":true}]}
ok - final-head guarded Herdr active teardown removed only the captured task tree
```

Both probes tore down a live persistent tree: neither sent `/exit` first, so the Python launcher, the Node `ui-tui` child, the gateway, the detached MCP watchdog and server branches, and their descendants were all running when teardown was invoked.
The owner set was derived from the exact `FM_HERMES_TASK_TOKEN` recorded in task metadata, expanded through the kernel parent tree from those token roots, and unioned with the flat set of processes whose cwd is the task worktree, before any signal was sent.
One teardown invocation removed every task-owned process on both backends without a `REFUSED` retry.
The tmux survivor proof is independent of that selector: it pins the birth identity of the pane-rooted tree while it is still intact and requires every captured identity to be gone the moment the single teardown invocation returns, with no settle window.
The Herdr probe reported `captured_survivors=0` and `marker_survivors=0` on the same immediate basis.
Four unrelated personal Hermes processes retained the same kernel start identity across the Herdr probe, proving the shared personal profile was never used as a kill selector.
The default Herdr session was still running with an unchanged fleet identity after the lab session was torn down, which is the tripwire for lab isolation.
The live tmux test's EXIT, INT, and TERM cleanup trap independently reaps the isolated profile and temp-root ownership set, then asserts zero owned processes and zero `/tmp/fm-hermes-live-e2e.*` directories before returning on both success and failure.
An explicit `Ctrl+C` during an earlier run on the same day returned 130 only after that same zero-process and zero-directory assertion printed, which proves the interrupt path rather than inferring it from the normal EXIT path.
The full personal MCP configuration produced 25 task-owned processes in the Herdr probe.
A smaller crew-specific MCP profile remains a follow-up because no supported isolated tool configuration was verified, and changing the captain's profile or silently removing crew tools is outside this fix.

### OMP lifecycle

The persistent-secondmate tmux lifecycle reran on 2026-10-26 against OMP 18.12.5 with `opencode-go-dnth-1/deepseek-v4.1-flash` and high thinking:

```sh
FM_TASK_ID='' FM_OMP_SECONDMATE_LIVE_E2E=1 \
  FM_OMP_SECONDMATE_LIVE_MODEL=opencode-go-dnth-1/deepseek-v4.1-flash \
  FM_OMP_SECONDMATE_LIVE_THINKING=high \
  bash tests/fm-omp-secondmate-live-e2e.test.sh
```

Observed bounded output:

```text
ok - real isolated tmux OMP secondmate launch, idle health, marked replies, exit, same-session resume, context, and duplicate refusal
```

This proves the complete isolated-home lifecycle on the installed Linux runtime; it does not establish macOS or Herdr compatibility for that version.
The deterministic launch guard in `tests/fm-omp-secondmate.test.sh` owns independent lock-PID, loaded-version, and session-pointer rejection checks and their named failure diagnostics.

#### OMP semantic busy state

`tests/fm-omp-busy-live-e2e.test.sh` is the live guard for OMP's semantic busy source (`omp-ext`).
It spawns through the real `fm-spawn` wiring against the installed OMP, runs one real turn through the generated per-task extension, and classifies the record with `bin/fm-busy-lib.sh`; rerun it after every OMP upgrade.
The guard ran on 2026-11-12 against OMP 18.18.6 on Linux:

```sh
omp --version
FM_OMP_BUSY_LIVE_E2E=1 bash tests/fm-omp-busy-live-e2e.test.sh
```

Observed output:

```text
omp/18.18.6
ok - omp/18.18.6: real omp reports 'busy omp-ext' during a turn and 'idle omp-ext' after it (never unknown)
```

The live guard requests a shell tool call and observes `busy omp-ext` during the run and `idle omp-ext` after it; it stops sampling once busy is observed, so it does not prove uninterrupted busy state across inner turn boundaries.
`tests/fm-busy-adapter-wiring.test.sh` pins the same extension portably in a plain Node host, including inner turn boundaries preserving state, `willContinue: true` keeping the record busy, and native child instances leaving the parent's record untouched.
The contract is armed at launch, so an OMP worker spawned before this wiring existed keeps classifying `unknown` until it is relaunched; no migration exists.

The native launch-error publisher was separately verified on OMP 18.12.5 against a disposable localhost HTTP 429 endpoint, using only a synthetic API key:

```sh
FM_OMP_LAUNCH_ERROR_LIVE_E2E=1 bash tests/fm-omp-launch-error-live-e2e.test.sh
```

Observed bounded output:

```text
omp/18.12.5
ok - real OMP published exact native 429 provider error/retry window under its own PID
```

The guard checks the real process PID and preserves the provider's exact `errorMessage`, including `retry-after-ms=363080000`.
`tests/fm-omp-primary.test.sh` additionally checks private journal publication and removal after provider recovery; `tests/fm-omp-secondmate.test.sh` checks that the ack refuses a foreign-PID journal and preserves all binding refusals.

The complete tmux role matrix reran on 2026-07-31 against OMP 17.1.8 using separate private tmux sockets, temporary homes, and disposable git worktrees:
The ordinary-text steering transport described in the dated OMP role-matrix records below was superseded by the local steering inbox; [Local steering inbox](#local-steering-inbox) owns the current record-to-ack proof, while slash commands, keys, explicit targets, and sends to a non-OMP remote secondmate retain the typed transport those records exercise, apart from the missing-endpoint `reconcile-send` inbox fallback in `bin/fm-remote-secondmate-control.sh`; ordinary text to an OMP remote secondmate lands in its canonical durable inbox.

```sh
omp --version
FM_OMP_PRIMARY_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh
FM_OMP_TMUX_LIVE_E2E=1 tests/fm-omp-worker-tmux-live-e2e.test.sh
FM_OMP_SECONDMATE_LIVE_E2E=1 tests/fm-omp-secondmate-live-e2e.test.sh
```

Observed bounded output:

```text
omp/17.1.8
ok - OMP omp/17.1.8 primary E2E proved fresh no-state and ordinary native discovery, exact ownership, once-only startup, guarded watcher startup, /new continuity, shutdown, resume, and away-mode delivery
ok - real tmux OMP worker/scout lifecycle: launch, exact identity, worker and scout idle/busy steering, interrupt, skill, exit, and resume
ok - real isolated tmux OMP secondmate launch, idle health, marked replies, exit, same-session resume, context, and duplicate refusal
```

The runs retained exact `harness=omp`, forwarded the selected model and thinking level, delivered each initial instruction once, and used `/skill:<name>` for the real skill turn.
Normal `/exit` stopped each OMP process without killing the private tmux server, exact session resume restored prior context, and cleanup removed every generated extension, session, task temp root, worktree, and socket-owned endpoint.
The guarded primary, worker/scout, and secondmate owners reran on 2026-08-01 at head `491bc809a38a84f5ea651fd051b509cb511149a1` and returned four green results.
The OMP 17.2.10 watcher-input regression passed on 2026-08-07 with the editable draft intact; the exact command and bounded output are recorded in [`supervision.md`](supervision.md#native-session-start-delivery).

OMP 17.3.8 standalone-executable compatibility was verified on 2026-08-20.

```sh
omp --version
bin/fm-omp-capabilities.sh --print-binary
FM_OMP_PRIMARY_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh
```

Observed relevant output:

```text
omp/17.3.8
ok - OMP omp/17.3.8 primary E2E proved fresh no-state and ordinary native discovery, exact ownership, once-only startup, guarded watcher startup, /new continuity, shutdown, resume, and away-mode delivery
ok - OMP omp/17.3.8 primary E2E proved watcher delivery with an intact editable draft
```

The capability probe returned the canonical selected executable path, which is omitted here because it is host-local.
The installed OMP was a Bun-compiled executable whose embedded `argv[1]` was not a filesystem object.
The live primary check loaded the tracked extension in an ordinary disposable Firstmate checkout, required the four-line marker to bind both runtime and entrypoint identities to the compiled executable, and then proved PID ownership, startup, watcher, restart, shutdown, resume, and away-delivery behavior.

The native Prewalk launch surface was checked on 2026-08-11 against OMP 17.2.11 without starting a model call:

```sh
omp --version
omp --prewalk --prewalk-into=openai-codex/gpt-5.6-luna:xhigh --help
omp models openai-codex --json | jq -r '.models[] | select(.selector == "openai-codex/gpt-5.6-luna") | [.selector, (.thinking | join(","))] | @tsv'
```

Observed relevant output:

```text
omp/17.2.11
      --prewalk                       Switch from the active model to a fast/cheap model at the first edit/write after the plan's todo list exists (default off; see prewalk.enabled)
      --prewalk-into=<value>          Target model for prewalk (default the "smol" role)
openai-codex/gpt-5.6-luna	low,medium,high,xhigh,max
```

The zero-exit help parse confirms that the CLI accepts the `:xhigh` effort suffix on the Prewalk target, while the model catalog independently confirms that GPT-5.6 Luna supports xhigh.
This evidence covers launch parsing and catalog validation only; it does not claim a live model handoff.
### OMP project-extension discovery

The project-extension launch surface was verified on 2026-08-12 against OMP 17.2.11.
The CLI identifies `--extension` as an explicit extension-file load and separately enables extension discovery unless `--no-extensions` is passed.
The installed source resolves project extension directories and project settings roots from the launch cwd, follows top-level extension-directory symlinks, and discovers supported non-hidden top-level files, one-level index entries, and declared extension manifests.
The source also resolves profile-scoped extensions from the OMP home, which is a separate surface from the project worktree.

```sh
omp --version
omp --help
OMP_PACKAGE=$(cd "$(dirname "$(readlink -f "$(command -v omp)")")/.." && pwd -P)
rg -n 'Direct files:|Subdirectory with index:|Subdirectory with package.json:|symlinked extension' "$OMP_PACKAGE/src/discovery/helpers.ts"
rg -n 'const result = await glob.*hidden: false' "$OMP_PACKAGE/src/discovery/helpers.ts"
rg -n 'Project `<cwd>/.omp/settings.json#extensions`|if \(!Array.isArray\(raw\)\)|return raw.filter' "$OMP_PACKAGE/src/discovery/omp-extension-roots.ts"
tests/fm-spawn-dispatch-profile.test.sh
tests/fm-omp-secondmate.test.sh
```

Observed bounded output:

```text
omp/17.2.11
--extension=<value>             Load an extension file (can be used multiple times)
--no-extensions                 Disable extension discovery (explicit -e paths still work)
625: * 1. Direct files: `extensions/*.ts` or `*.js` → load
626: * 2. Subdirectory with index: `extensions/<ext>/index.ts` or `index.js` → load
627: * 3. Subdirectory with package.json: `extensions/<ext>/package.json` with "omp"/"pi" field → load declared paths
640: // Detect top-level symlinked directories and synthesize the equivalent subdir matches
333:		const result = await glob({ pattern, path: dir, gitignore: true, hidden: false, fileType, recursive });
144:	if (!Array.isArray(raw)) return [];
145:	return raw.filter((entry): entry is string => typeof entry === "string" && entry.length > 0);
176: * 2. Project `<cwd>/.omp/settings.json#extensions`
ok - OMP refuses tracked project extensions without explicit opt-in
ok - OMP allows tracked project extensions only with an auditable opt-in
ok - OMP projects without tracked extensions launch unchanged
ok - non-OMP harnesses ignore tracked OMP project extensions
ok - OMP refuses tracked settings extension roots
ok - OMP refuses tracked extension-directory symlinks
ok - OMP root symlinks use the shared opt-in boundary
ok - OMP ignores hidden direct extension files
ok - OMP ignores unusable settings extension entries
ok - OMP ignores unsupported root extension manifests
ok - OMP restricts the primary adapter exemption to secondmate homes
ok - OMP secondmates trust exact primary, fleet, supervision, and compact-adviser extensions while inspecting staged code
ok - OMP secondmate launch and recovery use the isolated adapter and an exact home-owned session pointer
```

The deterministic spawn checks prove that an OMP launch refuses a git-tracked project extension without the explicit override, records the override when passed, and leaves projects without tracked extensions unchanged.
Raw-launch OMP refusals and direct non-OMP compatibility are covered by `tests/fm-spawn-dispatch-profile.test.sh`.
The secondmate integration checks prove that the exact Firstmate primary, fleet-hook, supervision-branch, and compact-adviser extensions remain permitted in the persistent home without allowing modified or unrelated tracked extension code.
Live firing of the fleet hook's `tool_result`, `todo_reminder`, `turn_end`, `session_switch`, and `session.compacting` handlers is PENDING firstmate scratch OMP verification before merge; deterministic extension and spawn tests do not claim OMP event delivery.

The Firstmate project todo policy was verified on 2026-09-12 against OMP 18.1.14 through OMP's effective-configuration interface:

```sh
omp --version
omp config get todo.reminders --json | jq -c
omp config get todo.enabled --json | jq -c
tests/fm-omp-fleet-hooks.test.sh
```

```text
omp/18.1.14
{"key":"todo.reminders","value":false,"type":"boolean","description":"Remind the agent to complete todos before stopping"}
{"key":"todo.enabled","value":true,"type":"boolean","description":"Enable the todo tool for task tracking"}
ok - OMP keeps normal todo operation while suppressing reminder-initiated turns
```

The extension surface for the session todo list was inspected on 2026-11-16 against OMP 18.18.6 in the installed `@oh-my-pi/pi-coding-agent` package; no extension API sets the list live.

```sh
omp --version
grep -n 'interface ExtensionAPI' -A 120 src/extensibility/extensions/types.ts
grep -n 'todo' src/extensibility/extensions/types.ts
grep -rn 'setTodos\|syncFromBranch()' src --include=*.ts
grep -rn 'appendEntry' src/modes/runtime-init.ts
```

```text
omp/18.18.6
src/extensibility/extensions/types.ts:1168  ExtensionAPI: no todo mutator (tools, commands, messages, flags, model/tool state only)
src/extensibility/extensions/types.ts:1238  only todo surface is `on("todo_reminder", ...)`, gated by `todo.reminders` (src/session/todo-tracker.ts:207)
src/modes/interactive-mode.ts:5133         setTodos lives on the TUI mode controller, not the extension context
src/modes/controllers/event-controller.ts:1628  todo UI state applies from a `todo` tool result's `details.phases`
src/modes/controllers/todo-command-controller.ts:462  `/todo` edits persist `user_todo_edit` custom entries
src/modes/runtime-init.ts:83                ExtensionAPI.appendEntry is sessionManager.appendCustomEntry; the todo tracker rehydrates it only through syncFromBranch on branch/rewind/session transition
```

`ExtensionAPI.appendEntry("user_todo_edit", { phases })` therefore persists a list that only rehydrates on a later branch or session transition, so it is not a live update.
The autosync behavior is owned by [configuration.md](../configuration.md#harness-support); `tests/fm-omp-fleet-hooks.test.sh` covers projection offers, deduplication, failure handling, superseded results, lock and session boundaries, and worker exclusion.

### OMP native orchestration opt-in

The agent-runtime launch and activation contract is owned by the [harness-adapters skill](../../.agents/skills/harness-adapters/SKILL.md); this page records its verification evidence without restating that contract.

The activation boundary was verified on 2026-09-10 against OMP 18.1.14. The live proof used an isolated `FM_HOME`, a disposable project, a private tmux socket, and the `tests/fm-omp-worker-tmux-live-e2e.test.sh` fixture shape:

```sh
omp --version
FM_HOME="$fixture_home" bin/fm-brief.sh <id> <project> --mode local-only --orchestrate
FM_HOME="$fixture_home" FM_BACKEND=tmux bin/fm-spawn.sh <id> <project> \
  --mode local-only --yolo off --harness omp --model openai-codex/gpt-5.6-luna --effort low
```

Observed bounded output:

```text
omp/18.1.14
spawned orch-live-worker harness=omp kind=ship mode=local-only yolo=off
status: done: ready in branch fm/orch-live-worker
session: orchestrate-notice injected; task toolCall dispatched CalcImplementation + GreetImplementation
subagent sessions: CalcImplementation.jsonl, GreetImplementation.jsonl
combined verification: python3 -m pytest tests/ 5 passed
```

The session file records one `orchestrate-notice` custom message, one `task` toolCall whose `tasks` array named two subagents (`CalcImplementation`, `GreetImplementation`), and the two corresponding `agent="task"` completion results. The worktree contains the committed `lib/calc.py` and `lib/greet.py` implementations, and the combined pytest suite passed.
The Herdr role matrix required each expected turn-end or routed-reply notification to reach the durable queue or the primary follow-up transcript before the fixture drained it.

The deterministic composer, tmux, and Herdr fixtures reran on 2026-08-26 and proved that the backend typed-submit primitive for an already-busy OMP target returns internal `queued-unconfirmed` only after Enter transport succeeds and the composer either clears or remains proven pending while native state is still working.
The same fixtures proved that a pending OMP composer after native state becomes idle returns `pending`, Enter transport failure returns `send-failed`, and initially idle editable input fails closed.
This is revision-bound source-fixture evidence for the source under review, using Bun 1.3.14 only for terminal-cell measurement; it does not invoke OMP or make an OMP runtime-version claim.

The deterministic fm-send turn-start fixture reran on 2026-09-04 and proved that an initially idle typed-plane OMP submit must become busy or advance its generated turn-start marker after the submit-time baseline before success, while `delivered-no-turn` exits distinctly, queues supervised recovery, and never kills the endpoint.
The same fixture proved bounded recovery wake-lock failure, required recovery-trigger persistence, distinct post-delivery persistence failure, the monotonic deadline, submit-time idle setup, Herdr post-submit check, confirmed busy and blocked compatibility, OMP exit compatibility, normal turn start, remote OMP routing, and unchanged non-OMP behavior.
It also proved that an already-busy OMP submit whose Enter transported with no native session event now exits 4 as unproven `delivered-no-turn` delivery, queues supervised recovery, and tells the caller not to resend, replacing the former zero-exit `queued-unconfirmed` acceptance.
The tested source is Git revision `f0ec61a16dce8b4a404446e504d9409dbe39f7b4` plus binary patch SHA-256 `b14a48b9a5969a603c407a9af693f1053e6f85d461a5310c08797140dd04c20f` over this exact file manifest and construction command:

```sh
git diff --binary f0ec61a16dce8b4a404446e504d9409dbe39f7b4 -- bin/fm-send.sh bin/fm-wake-lib.sh tests/fm-send-turn-start.test.sh | sha256sum
```

This evidence uses stubbed backend state and process identity only, does not invoke a live OMP runtime, and makes no live OMP claim.

```sh
tests/fm-send-turn-start.test.sh
```

Observed output:

```text
ok - fm-send: confirmed OMP delivery without a turn returns delivered-no-turn and wakes supervised recovery
ok - fm-send: marker persistence failure is distinct and never resends
ok - fm-send: wake persistence failure is distinct and never resends
ok - fm-send: unacquirable wake lock returns bounded failure
ok - fm-send: a real OMP turn start preserves normal success
ok - fm-send: delivered-no-turn never closes an answered decision
ok - fm-send: OMP session activity advancement proves a fast turn start
ok - fm-send: pre-submit activity cannot prove the submitted turn started
ok - fm-send: an already-busy OMP submit without a native receipt is unproven, never success
ok - fm-send: turn-start verification remains scoped to OMP targets
ok - fm-send: the monotonic deadline prevents post-expiry backend probes
ok - fm-send: OMP keys ignore text-only turn-start configuration
ok - fm-send: OMP /exit ignores turn-start-only setup
ok - fm-send: remote OMP metadata routing leaves non-OMP state unchanged
ok - fm-send: Herdr empty still requires post-submit OMP turn proof
ok - fm-send: busy and blocked Herdr ignore idle-only setup
```

```sh
bash -c '
set -e
evidence_dir=$(mktemp -d)
trap "rm -rf \"$evidence_dir\"" EXIT
bun --version > "$evidence_dir/actual.out"
tests/fm-composer-lib.test.sh > "$evidence_dir/composer.out"
tests/fm-tmux-submit-busy.test.sh > "$evidence_dir/tmux.out"
tests/fm-backend-herdr.test.sh > "$evidence_dir/herdr.out"
grep -hE "^(ok - (fm_composer_queued_enter_verdict: pending \+ busy returns empty|fm_composer_queued_enter_verdict: pending \+ idle/unknown stays pending|fm_tmux_submit_enter_core: idle pane \+ pending composer stays pending|fm_tmux_submit_enter_core: busy OMP Enter transport failure|busy OMP mixed Enter transport retains queued delivery|OMP tmux composer keeps queued busy submits|fm_backend_herdr_send_text_submit: busy OMP without proof|fm_backend_herdr_send_text_submit: an OMP steer left pending|fm_backend_herdr_send_text_submit: busy OMP Enter transport failure|fm_backend_herdr_send_text_submit: non-OMP working \+ pending stays pending|fm_backend_herdr_send_text_submit: typed idle-placeholder text stays pending))" "$evidence_dir/composer.out" "$evidence_dir/tmux.out" "$evidence_dir/herdr.out" >> "$evidence_dir/actual.out"
cat > "$evidence_dir/expected.out" <<EOF
1.3.14
ok - fm_composer_queued_enter_verdict: pending + busy returns empty (queued Enter)
ok - fm_composer_queued_enter_verdict: pending + idle/unknown stays pending
ok - fm_tmux_submit_enter_core: idle pane + pending composer stays pending (genuine swallow preserved)
ok - fm_tmux_submit_enter_core: busy OMP Enter transport failure returns send-failed
ok - busy OMP mixed Enter transport retains queued delivery
ok - OMP tmux composer keeps queued busy submits separate from unsubmitted input
ok - fm_backend_herdr_send_text_submit: busy OMP without proof is queued-unconfirmed
ok - fm_backend_herdr_send_text_submit: an OMP steer left pending after the pane becomes idle is not submitted
ok - fm_backend_herdr_send_text_submit: busy OMP Enter transport failure returns send-failed
ok - fm_backend_herdr_send_text_submit: non-OMP working + pending stays pending
ok - fm_backend_herdr_send_text_submit: typed idle-placeholder text stays pending
EOF
diff -u "$evidence_dir/expected.out" "$evidence_dir/actual.out"
cat "$evidence_dir/actual.out"
'
```

Observed bounded output:

```text
1.3.14
ok - fm_composer_queued_enter_verdict: pending + busy returns empty (queued Enter)
ok - fm_composer_queued_enter_verdict: pending + idle/unknown stays pending
ok - fm_tmux_submit_enter_core: idle pane + pending composer stays pending (genuine swallow preserved)
ok - fm_tmux_submit_enter_core: busy OMP Enter transport failure returns send-failed
ok - busy OMP mixed Enter transport retains queued delivery
ok - OMP tmux composer keeps queued busy submits separate from unsubmitted input
ok - fm_backend_herdr_send_text_submit: busy OMP without proof is queued-unconfirmed
ok - fm_backend_herdr_send_text_submit: an OMP steer left pending after the pane becomes idle is not submitted
ok - fm_backend_herdr_send_text_submit: busy OMP Enter transport failure returns send-failed
ok - fm_backend_herdr_send_text_submit: non-OMP working + pending stays pending
ok - fm_backend_herdr_send_text_submit: typed idle-placeholder text stays pending
```

The full OMP contract and both live backend matrices passed together in one clean-environment runner invocation on 2026-08-01 at head `491bc809a38a84f5ea651fd051b509cb511149a1`:

```sh
env -i \
  HOME="$HOME" USER="$USER" LOGNAME="$LOGNAME" PATH="$PATH" \
  LC_ALL=C TERM=dumb SHELL=/bin/bash \
  FM_OMP_PRIMARY_LIVE_E2E=1 \
  FM_OMP_TMUX_LIVE_E2E=1 \
  FM_OMP_SECONDMATE_LIVE_E2E=1 \
  FM_OMP_HERDR_LIVE_E2E=1 \
  FM_OMP_HERDR_EXIT_LIVE_E2E=1 \
  HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  bin/fm-test-run.sh \
    tests/fm-omp-harness.test.sh \
    tests/fm-pi-compatible-family.test.sh \
    tests/fm-omp-primary.test.sh \
    tests/fm-omp-secondmate.test.sh \
    tests/fm-backend-herdr.test.sh \
    tests/fm-spawn-dispatch-profile.test.sh \
    tests/fm-tmux-submit-busy.test.sh \
    tests/fm-bootstrap.test.sh \
    tests/fm-secondmate-liveness.test.sh \
    tests/fm-session-start.test.sh \
    tests/fm-send-strict.test.sh \
    tests/fm-fleet-snapshot-view.test.sh \
    tests/fm-omp-primary-live-e2e.test.sh \
    tests/fm-omp-worker-tmux-live-e2e.test.sh \
    tests/fm-omp-secondmate-live-e2e.test.sh \
    tests/fm-omp-herdr-live-e2e.test.sh \
    tests/fm-omp-herdr-exit-live-e2e.test.sh
```

Starting from `env -i` left `FM_BUSY_REGEX` unset.
Bounded output, from the run's first marker through the two Herdr live owners and the final summary:

```text
FM_TEST_BEGIN 2026-08-01T18:58:08Z tests/fm-omp-harness.test.sh family=pure-contract-unit expected_gate_skip=none
...
FM_TEST_BEGIN 2026-08-01T19:10:19Z tests/fm-omp-herdr-live-e2e.test.sh family=live-harness-optin expected_gate_skip=optin-env
ok - real Herdr OMP role matrix: primary, worker/scout idle and busy steering, blocked escalation, secondmate, normal exits, recovery, duplicate refusal, and guarded teardown
FM_TEST_END 2026-08-01T19:22:14Z tests/fm-omp-herdr-live-e2e.test.sh exit=0 duration_ms=715155 gate_skip=false
FM_TEST_BEGIN 2026-08-01T19:22:14Z tests/fm-omp-herdr-exit-live-e2e.test.sh family=live-harness-optin expected_gate_skip=optin-env
warning: herdr task kill could not acquire its session presentation lock; refusing an unlocked pane close
ok - real Herdr OMP /exit: exact native identity, post-offset normal session_exit, pane absence, and guarded tripwire teardown
FM_TEST_END 2026-08-01T19:22:26Z tests/fm-omp-herdr-exit-live-e2e.test.sh exit=0 duration_ms=12188 gate_skip=false
FM_TEST_SUMMARY total=17 failed=0 skipped_gate=0 duration_ms=1458352
FM_TEST_SUMMARY_FAMILY family=backend-dispatch count=3 duration_ms=391929 failed=0
FM_TEST_SUMMARY_FAMILY family=live-harness-optin count=4 duration_ms=861547 failed=0
FM_TEST_SUMMARY_FAMILY family=pure-contract-unit count=3 duration_ms=2106 failed=0
FM_TEST_SUMMARY_FAMILY family=secondmate count=2 duration_ms=41536 failed=0
FM_TEST_SUMMARY_FAMILY family=session-bootstrap count=2 duration_ms=41944 failed=0
FM_TEST_SUMMARY_FAMILY family=snapshot-bearings count=1 duration_ms=21763 failed=0
FM_TEST_SUMMARY_FAMILY family=watcher-wake-lock count=2 duration_ms=97033 failed=0
```

Every listed script ran at that head with no gate skip.
The isolated Herdr role matrix emitted no queued-wake warning.
The final run retained the fresh-beacon, pending-notification, queue-drain, and bounded-delivery assertions in the Herdr fixture.
At this 2026-08-01 head, the focused OMP adapter contract delivered watcher wakes as a custom steer with `triggerTurn`, preserving the editable draft while retaining idle wake and streaming delivery.
The tmux role fixtures emitted their expected task-copy worktree and missing-fixture-watcher notices.
The Herdr exit fixture refused an unlocked presentation close after proving normal process exit, then completed its named guarded teardown.

Backend applicability was reviewed across every spawn adapter.
Tmux needs the exact `pi-launcher`, `pi-signed`, `pi`, and `Pi` process identities for recovery-grade liveness.
Herdr uses native registered-agent state and needs no process-name branch.
Zellij has no verified recovery-grade agent process probe, while Orca and cmux do not support secondmate spawns, so those three retain their existing generic ordinary-launch semantics without a new liveness matcher.

### Guarded Treehouse entry

The Treehouse-backed ordinary acquisition integration was inspected on 2026-08-12 against the then-pinned Treehouse v2.1.1 contract.
The dated inspection applies to that release.
See the [checksum-verified CI installer](../../bin/fm-install-treehouse.sh) for the current pin and the [toolchain guide](../configuration.md#toolchain) for bootstrap compatibility.
Firstmate's spawn and teardown regression suites cover the integration.
Tmux, Zellij, and cmux submit the shared guarded acquisition command, then resolve the acquired worktree through their existing current-path adapter only after the wrapper enters its verified lease.
Herdr now uses the acquisition-owned ready-file handoff described in [`herdr-backend.md`](../herdr-backend.md#watching-and-task-containers), with portable coverage in `tests/fm-spawn-dispatch-profile.test.sh` and real-Herdr coverage in `tests/fm-backend-herdr-presentation-e2e.test.sh`.
Orca manages its own task worktree acquisition.

The command and output below preserve the original 2026-08-12 cross-adapter inspection as dated evidence that each adapter exposed a current-path primitive; the Herdr line no longer describes its allocation-authority path.

```sh
for backend in tmux herdr zellij cmux; do grep -q "fm_backend_${backend}_current_path" "bin/backends/$backend.sh" && printf '%s current-path adapter present\n' "$backend"; done
bash tests/fm-spawn-pool-base-freshen.test.sh
```

Bounded output:

```text
tmux current-path adapter present
herdr current-path adapter present
zellij current-path adapter present
cmux current-path adapter present
ok - spawn guards Treehouse reset before non-ancestor acquisition
# all fm-spawn-pool-base-freshen tests passed
```

The structural multi-row composer reader, Kimi pointer-delivery path, and OpenCode 1.18.4 busy-queue behavior are pinned by:

```sh
tests/fm-composer-ghost.test.sh
tests/fm-kimi-harness.test.sh
tests/fm-tmux-submit-busy.test.sh
```

Expected structural matrix: real text on any content row is pending; all-empty complete boxes are empty; unreadable, incomplete, or unsafe boxes are unknown; and non-bordered panes retain cursor-row compatibility.
Expected submit matrix: proven pending plus busy is accepted as queued; proven pending plus idle remains pending; ambiguous pending is never converted by the busy exception; and only a proven empty composer succeeds directly.

### Cleanup endpoint identity

The cleanup identity boundary was validated on 2026-07-28 with tmux 3.6a and metadata fixtures for every supported backend.

```sh
tests/fm-teardown-endpoint-safety.test.sh
tests/fm-teardown.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-orca.test.sh
tests/fm-backend-cmux.test.sh
```

Bounded output from the incident regression:

```text
ok - fm-teardown: missing, empty, malformed, ambiguous, and task-mismatched endpoints refuse before every mutation or runtime call
ok - cleanup identity: valid tmux, Herdr, Zellij, Orca, and cmux records validate while every empty backend target refuses
ok - tmux backend: direct empty target returns nonzero without invoking tmux
ok - process cleanup: creation-time PID identity removes only the exact child and preserves the control child
ok - fm-teardown: dedicated-socket invalid cleanup preserves target/control and valid cleanup removes only the exact target
```

The dedicated tmux cell removed ambient tmux variables, required a socket-bound wrapper, kept one target and one independent control window, and proved the wrapper was not called for invalid metadata or a direct empty target.
Valid cleanup removed only the exact task-bound target and left the control window live.
The metadata-only validation covers tmux, Herdr, Zellij, Orca, and cmux before backend dispatch.
Claude, Codex, OpenCode, Pi, pi-signed, Grok, Kimi, and the crewmate-only Hermes and Devin adapters share that backend cleanup boundary; their harness-specific hook files and token cleanup run only after it, so no harness needs a separate endpoint parser.

### OMP supervisor wait refusal

On 2026-12-29 the installed `omp` 19.8.15 binary, in its interactive mode on a private tmux socket, ran the tracked primary extension against a scripted local provider with no vendor credentials:

```sh
FM_OMP_WAIT_REFUSAL_LIVE_E2E=1 bash tests/fm-omp-wait-refusal-live-e2e.test.sh
```

Observed output:

```text
omp/19.8.15
ok - a supervisor's wait on a background command is refused and its result starts the next turn
ok - a wait on an answer an agent owes runs until that agent answers
ok - a task worker's wait on a background command ran and returned its result
```

The supervisor case proves that a `tool_call` handler can block `wait`, that the refusal reaches the model as the tool result, and that the running command's result starts a new turn after the refused one ended.
The owed-answer case replaces the delegation check with a no-op in its disposable copy only, because Firstmate denies its supervisor OMP's own subagents.
OMP print mode finishes background commands before the tool call returns, so only the interactive mode exercises this.
`tests/fm-omp-primary.test.sh` pins the same rules portably, including when the stop check stands aside for a running command.
Refresh this record with the command above after every OMP upgrade.

### OMP supervision branch

The OMP supervision-branch concurrency and delivery contract (docs/omp-supervision-branch.md) was verified on 2026-08-27 against @oh-my-pi/pi-coding-agent 17.3.4.
It drives the tracked extension behind a mocked ExtensionAPI host while branch-session creation uses the real createAgentSession and SessionManager SDK surfaces.

```sh
FM_OMP_BRANCH_LIVE_E2E=1 tests/fm-omp-branch-live-e2e.test.sh
```

Observed bounded output:

```text
ok - a broken branch degrades to wake-to-main with no lost wake (real SDK)
ok - a resident, re-promptable second session handles a wake without leaking into MAIN (real SDK)
ok - a captain-worthy wake opens exactly one follow-up turn on MAIN (real SDK)
ok - OMP supervision branch live guard passed against @oh-my-pi/pi-coding-agent 17.3.4
```

The guard proves a broken branch (an unresolvable model pin) falls the wake back to main through the primary adapter's custom steer with triggerTurn, not sendUserMessage, leaving the wake queue durable.
It proves a resident second AgentSession is created and remains re-promptable on a later wake without its turn output reaching main or replacing main's terminal resume breadcrumb, and that a routine verdict without an undelivered completion obligation opens no new main turn while a captain verdict opens exactly one follow-up turn.
The captain sub-check is skipped, not passed, on a run where the model judges the captain-worthy fixture routine.

The branch session is built with the native prompt-cache options providerPromptCacheKey and providerPromptCacheKeySource "explicit"; the belt-and-suspenders before_provider_request rewrite hook is retained but inert under OMP, whose extension-facing provider payload carries no prompt_cache_key field.
The committed live guard does not observe server-side cache-read token counts, which OMP does not expose to the extension surface, so no cache-hit-rate claim is made here.

Mid-flight branch replacement, model/effort hot-swap, and hung-branch live takeover are deliberately out of scope for this port (docs/omp-supervision-branch.md), so the guard exercises only the shipped surface: a resident branch with clean-boundary and kill-restart transitions.

#### OMP compact-adviser runtime API addendum

The attended-primary, hint-only compact-adviser adapter was re-verified on 2026-09-20 against `@oh-my-pi/pi-coding-agent` 18.2.6.
The verification covered the extension registration and event surface in `packages/coding-agent/src/extensibility/index.ts` and `packages/coding-agent/src/extensibility/types.ts`, the active transcript and session identity methods in `packages/coding-agent/src/session/session-manager.ts`, the context-usage and idle methods in `packages/coding-agent/src/extensibility/extension-context.ts`, and the person-only widget/status methods in `packages/coding-agent/src/ui/ui.ts`.
These are the runtime APIs consumed by `.omp/extensions/fm-compact-adviser-omp.ts` and `.omp/extensions/lib/compact-adviser/{adviser,context}.ts`.
The adapter's focused guard is `tests/fm-omp-compact-adviser.test.sh`; no `sendMessage` or compaction API is used for hints.

```sh
bash tests/fm-omp-compact-adviser.test.sh
```

The bounded guard output was `ok - compact-adviser adapter: gates, judge contract, snapshot, lifecycle`.

The event ordering behind the settled checkpoint was re-verified on 2026-10-13 against the installed OMP 18.10.1.
In that version, OMP emits its `agent_end` extension event before the owning prompt unwinds, so `ctx.isIdle()` is false inside that handler and true about 2 ms later; a synchronous `isIdle()` check therefore skipped every foreground-prompt checkpoint.
The adapter now defers the settled check to a macrotask, retries while busy with bounded delays of 50/250/1000 ms, drops the deferred run when a newer turn or session change bumps the generation, and still leaves `eligible()`'s idle and pending-message checks as the final guard after idle or retry exhaustion.
The shared `turn_start` boundary retires deferred checkpoints for agent-initiated notification turns, which do not emit `before_agent_start`.
`tests/fm-omp-compact-adviser.test.sh` pins that ordering with a fake context whose `isIdle()` is false during the synchronous `agent_end` call and true one macrotask later, and pins that a `before_agent_start`, `turn_start`, `input`, or session change arriving before idle retires the stale checkpoint without consuming it; the notification turn's own settled checkpoint can still produce a hint.
`tests/fm-omp-compact-adviser-live-e2e.test.sh` is the opt-in live guard for the harness-dependent half: it runs the shipped adviser against the real installed OMP in a disposable lab with a stubbed judge, asserts `idle:false` at `agent_end` and `idle:true` one macrotask later, and asserts the person-only hint is persisted and rendered as the themed sibling card (Compact header with live context use, heavy rail rows, ready badge, judged confidence, and the snooze and dismiss row).
It refuses to pass without a real OMP binary and names the harness version on failure.

```sh
FM_OMP_COMPACT_ADVISER_LIVE_E2E=1 bash tests/fm-omp-compact-adviser-live-e2e.test.sh
```

The bounded live-guard output on OMP 18.10.1 was `ok - compact-adviser live: omp/18.10.1 defers the settled check to idle and renders the Compact sibling card`.
The 2026-10-14 run rendered the card through the active theme's symbols and colour tokens, including that theme's own bracket characters, so the guard matches the badge text rather than a fixed bracket glyph.

The focused guard above exercises the OMP 19.4.1 theme shape and checks all five themed glyphs.
It also checks the card's fallback behavior when the symbol table returns an empty string or is absent ([OMP project extensions](../configuration.md#omp-project-extensions)).

The live card smoke used a scratch project with a copy of the shipped adviser and a lab extension that rendered `hintCard` at width 100 with the host's real theme.
Run from the repository root with OMP 19.4.1.

```sh
(
set -e
OMP=$(command -v omp)
LAB=$(mktemp -d /tmp/fmca.XXXXXX)
cleanup() {
  # Let OMP finish its shutdown writes before deleting the scratch home.
  tmux -S "$LAB/t" send-keys -t lab C-d 2>/dev/null || true
  for attempt in $(seq 1 40); do
    if ! tmux -S "$LAB/t" has-session -t lab 2>/dev/null; then
      rm -rf -- "$LAB"
      return
    fi
    sleep 0.1
  done
  tmux -S "$LAB/t" kill-server 2>/dev/null || true
  printf 'OMP did not shut down cleanly. Scratch files are in %s\n' "$LAB" >&2
  exit 1
}
trap cleanup EXIT
P="$LAB/project"
mkdir -p "$LAB/home" "$P/.omp/extensions/lib"
cp -R .omp/extensions/lib/compact-adviser "$P/.omp/extensions/lib/"
cat > "$LAB/config.yml" <<'YAML'
startup:
  checkUpdate: false
  setupWizard: false
update:
  auto: false
composer:
  predictions: false
marketplace:
  autoUpdate: 'off'
YAML
cat > "$P/.omp/extensions/lab-card.ts" <<'TS'
import { writeFileSync } from "node:fs";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";
import { hintCard } from "./lib/compact-adviser/adviser.ts";

export default function (omp: ExtensionAPI): void {
  omp.on("session_start", (_event, ctx) => {
    if (ctx.mode !== "tui" || !ctx.hasUI) return;
    ctx.ui.setWidget("lab-card", (_ui: unknown, theme: any) => {
      try {
        const rows = hintCard(theme, { tokens: 100_000, contextWindow: 200_000 }, 0.99).render(100);
        writeFileSync(`${process.env.CARD_LAB}/rows.txt`, rows.join("\n"));
        return rows;
      } catch (error) {
        writeFileSync(`${process.env.CARD_LAB}/rows.txt`, `ERROR: ${String(error)}`);
        return [`ERROR: ${String(error)}`];
      }
    });
  });
}
TS
HOME="$LAB/home" tmux -f /dev/null -S "$LAB/t" new-session -d -s lab -x 200 -y 45 -c "$P" \
  env -i HOME="$LAB/home" TMPDIR="$LAB" USER="$USER" LOGNAME="$LOGNAME" PATH="$PATH" \
  TERM=xterm-256color LANG="$LANG" SHELL=/bin/bash CARD_LAB="$LAB" \
  "$OMP" --config "$LAB/config.yml" --offline --no-extensions --no-skills \
  --no-rules --no-context-files --no-session -e "$P/.omp/extensions/lab-card.ts"
for i in $(seq 1 40); do [ -s "$LAB/rows.txt" ] && break; sleep 0.5; done
rows=$(cat "$LAB/rows.txt")
printf '%s\n' "$rows"
case $rows in
  ''|ERROR:*) exit 1 ;;
esac
)
```

The smoke produced these rows on `omp/19.4.1`.

```text
⟳ Compact 100K / 200K · 50% context
┃ ⟦ready⟧ Work looks finished (99% sure). /compact now to start lighter.
┃ /compact-adviser snooze · dismiss
```

The card smoke covers rendering only.
The opt-in ordering guard still rejects OMP 19.4.1's observed `idle:true` inside `agent_end`.

#### OMP main-fallback re-entry

The live OMP 18.0.10 observation on 2026-08-31 found the supervision branch unavailable while fallback notifications were handled by MAIN.
The claimed sequences progressed from rows 11 and 12 with `--ack-through 12`, through rows 11, 14, 15, and 16 with `--ack-through 16`, to rows 11, 14, 15, 16, and 17 with `--ack-through 17`.
The repeated drain command was `bin/fm-wake-drain.sh`, and the intervening report and current-state tools were skipped by pending operational input.
No queue row was lost during this observation.

The issue [#82](https://github.com/dnth/firstmate/issues/82) coalescing contract is now implemented in `bin/fm-primary-watch-core.ts` (design owner: `docs/omp-supervision-branch.md`).
On 2026-09-16 the deterministic burst regression ran under Node v25.2.1 against the tracked OMP primary extension, driving the real watcher-arm, delivery, consumption, and turn-boundary surfaces with the supervision branch absent:

```sh
bash tests/fm-omp-primary.test.sh
```

```text
ok - OMP unacknowledged wake delivery keeps the successor chain and delivers once per close
ok - OMP coalesces fallback wakes into one in-flight notification per handling episode
```

`test_native_omp_main_fallback_coalesces_burst` proves the branch-unavailable burst scenario: one fallback wake is injected, two higher-sequence rows (one signal, one stale) appended mid-handling stay durable without a second injection, a real captain message neither matches the wake text nor produces an operational wake, a drain that acknowledges through the latest sequence is followed by no successor, and an acknowledgement that leaves one higher-sequence row unread is followed by exactly one successor carrying that row's close.
`test_native_omp_unacknowledged_wake_keeps_successor_chain` proves the boundary path for a wake the runtime queued without consumption: the next close is coalesced and its single successor is delivered at the turn boundary while the queue row stays unread.
Issue [#82](https://github.com/dnth/firstmate/issues/82) is distinct from issue [#74](https://github.com/dnth/firstmate/issues/74), which covers stale advisory freshness after durable state supersedes prose rather than reentrant delivery of current valid operational notifications.

At base `2ec2c819` a turn boundary granted a successor only while `mainFallbackSuccessorGranted` was clear (`bin/fm-primary-watch-core.ts:1734`, synthetic successor at `:1753`), consumption cleared the in-flight marker but not the grant (`:801-821`), and only a boundary that found the queue empty reset it (`:1767`).
Every later close was therefore suppressed behind the open episode (`:915`), and an idle main has no turn boundary to recover at.
The current grant and baseline invariant is owned by [Main-fallback re-entry coalescing](../omp-supervision-branch.md#main-fallback-re-entry-coalescing).
On 2026-10-14 the deterministic regression ran under Node v25.2.1 against the tracked OMP primary extension:

```sh
bash tests/fm-omp-primary.test.sh
```

```text
ok - OMP coalesces fallback wakes into one in-flight notification per handling episode
ok - OMP delivers a mid-turn wake once main is idle, after further captain turns
```

`test_native_omp_mid_turn_wake_reaches_idle_main` uses a simplified delivery model: one `turn_start`/`turn_end` pair per model call, a hidden next-turn wake prompted through `before_agent_start` after the streaming run ends, and an idle send opening an agent-initiated turn.
A close that lands inside a successor's own handling turn, followed by two queued captain messages and a fresh captain prompt, must reach main as exactly one wake turn; at base it fails with `close 3, delivered mid-turn, never reached main after further captain turns`.
The same test proves that a consumed synthetic successor is not re-granted before its drain, that every `sent` line in the delivery ledger has `consumed` and `turn` lines, that a coalesced close reads `suppressed,covered` or `suppressed,granted,sent:successor,consumed,turn`, and that an oversized ledger is trimmed to its newest 2000 lines.

On 2026-11-27 the model-entry regression ran under Node v25.2.1 against the tracked OMP primary extension with a stub runtime that drives the adapter's event handlers:

```sh
bash tests/fm-omp-primary.test.sh
```

```text
ok - OMP forces a turn for a consumed hand-off that never entered its model turn
```

`test_native_omp_unentered_handoff_forces_turn_after_bound` checks an ordinary `nextTurn` wake staged at `before_agent_start`, followed by a non-terminal `agent_end` without entry, and observes a forced `followUp` with `triggerTurn: true` on the first close after the bound.
After the replacement is consumed, a close inside the renewed bound is suppressed `behind=episode`.
A late entry from the older wake leaves the replacement eligible for retirement past its own bound, and both `consumed by=unentered-bound` records name their original deliveries and closes.
A wake that enters its own turn keeps ordinary `behind=episode` suppression.
At base `078d185d` the same test fails with `timeout waiting for forced follow-up after the unentered bound`.
The bound and its ledger evidence are owned by [Main-fallback re-entry coalescing](../omp-supervision-branch.md#main-fallback-re-entry-coalescing).

The live guard ran the mid-turn phase on 2026-10-14 against OMP 18.10.1 on Linux x86_64 with `openai-codex/gpt-5.6-luna` at low effort:

```sh
FM_OMP_PRIMARY_LIVE_E2E=1 tests/fm-omp-primary-live-e2e.test.sh
```

```text
ok - OMP omp/18.10.1 primary E2E proved a wake delivered mid-turn gets its own handling turn and consumed and turn ledger records
ok - OMP omp/18.10.1 primary E2E proved fresh no-state and ordinary native discovery, exact ownership, once-only startup, guarded watcher startup, repeated /new continuity, shutdown, resume, and away-mode delivery
not ok - OMP omp/18.10.1 did not render the exact editable draft before the watcher wake
```

The phase fires a watcher close while a captain turn runs `sleep 20`; in the diagnostic runs the ledger recorded `consumed by=before_agent_start` 3-4 ms after `sent`, because OMP raises `before_agent_start` when it stages the hidden prompt, and the handling turn ran after the captain turn ended.
The draft-preservation failure reproduces identically at base `2ec2c819` on OMP 18.10.1: the composer capture reads the typed draft with one extra trailing character, so that assertion needs its own fix.
With only the two composer-draft assertions removed, the same run also passed `ok - OMP omp/18.10.1 primary E2E proved an idle session runs the watcher wake turn itself with an intact editable draft`.

#### OMP silent wake turns

Line references below are to `@oh-my-pi/pi-coding-agent` 18.12.3; 18.10.1 behaves the same except where noted.
`features.unexpectedStopDetection` is `none|mechanical|smart`, defaulting to `mechanical` (`src/session/settings.ts:1053-1056`).
The recovery handler (`src/session/turn-recovery.ts:1119-1207`, invoked at `src/session/agent-session.ts:4707-4711`) retries a final `stop` with no tool call, no visible text, and a signed thinking block (`src/session/unexpected-stop-classifier.ts:59-80`) in both mechanical and smart modes (`src/session/turn-recovery.ts:1134-1139,1185-1206`), up to 3 times (`:93`).
Since 18.11.1 a signature alone qualifies; 18.10.1 also required non-empty thinking text.
Signed thinking counts as actionable content (`src/session/messages.ts:545-559`), bypassing the empty-stop path.
It never retries a final message that has visible text in mechanical mode (`src/session/turn-recovery.ts:1139-1143`), and its chat view renders text made only of dots, ellipses, or blank space as nothing in every streamed frame (`pi-tui` `canonicalizeMessage`).
Smart mode's judge on `…` is unproven.
There is no supported per-turn silent stop in either version: the recovery setting is session-wide and not extension-settable, `acceptTerminalEmptyStop` is internal (absent from the extension `sendMessage` options, `src/extensibility/extensions/types.ts:1861-1864`) and handles empty stops rather than signed thinking-only stops, and `yield` is the subagent terminal protocol.
Rewriting text to empty through `assistant_message` restores the retried thinking-only shape.
From 18.12.1, `advisor.continueSeverity` defaults to `concern` (`src/advisor/settings.ts:65-71`), so an advisor concern after a final answer, `…` included, starts a continuation turn (`src/advisor/advise-tool.ts:118-137`) opened by a visible `advisor` custom message attributed to the agent (`src/session/session-advisors.ts:1853-1856`).
Firstmate's advisor opt-in is owned by [Configuration](../configuration.md#omp-advisor-ompsettingsjson-datawatchdog-captainmd).
The silent wake-turn marker `…` and the primary extension's backstop, captain guard, and advisor-continuation rule (owner: `installSilentWakeTurns` in `.omp/extensions/fm-primary-omp.ts`; agent rule: [OMP supervision protocol](../supervision-protocols/omp.md)) rely on these behaviors.
On 2026-10-20 the opt-in real-SDK regression ran under Bun 1.4.3 against `@oh-my-pi/pi-coding-agent` 18.12.3, the same version as the installed `omp` binary, installed into a scratch directory with `bun add @oh-my-pi/pi-coding-agent@18.12.3`:

```sh
FM_OMP_PACKAGE_DIR=<scratch>/node_modules/@oh-my-pi/pi-coding-agent bash tests/fm-omp-primary.test.sh
```

```text
ok - OMP primary silences only marker or no-change finals of wake-only episodes and re-asks silent captain turns
ok - real OMP: silent wake turns and their advisor continuations draw no retry and show nothing, captain turns and real outcomes stay visible
```

The real-SDK phase streams each reply in delayed chunks and renders every streamed frame through OMP's assistant message component.
It first asserts that a thinking-only wake turn is re-prompted, so it fails rather than passing vacuously once OMP stops retrying such stops.
Its advisor scenarios run OMP's own advisor runtime against a scripted `advise` concern: the continuation of a wake-only turn settles with its no-change line hidden, and the continuation of a captain turn that ends in `…` is re-asked and answered visibly.
The fixture writes a leaf `WATCHDOG.yml` because OMP reads advisor rosters from every ancestor directory and the nearest entry of a name wins, so an ancestor `default` entry could otherwise set the advisor model.
Without `FM_OMP_PACKAGE_DIR` it prints a skip line and only the portable episode-rule phase runs.
The portable phase also covers episode reset on assistant abort and session replacement, episode retention on errors for retries, and advisor continuations that keep the origin of the turn they review until the episode's own wake or captain input arrives.
The same day, the installed `omp` 18.12.3 binary, run as `omp -p --no-session --no-extensions -e <local-provider-extension> --model silent-probe/probe` with a throwaway agent directory, made 4 provider requests (3 carrying the unexpected-stop retry) for thinking-only replies and 1 request for a `…` reply.
OMP versions before 18.4.4 lack the `assistant_message` hook, so the marker remains usable but the backstop and captain guard are unavailable.
The backstop can briefly stream a no-change line before rewriting the settled message; only the marker path is proven invisible in every streamed frame.

## Herdr

The compatibility floor is protocol 14.
The presentation-projection suite's latest active verification uses Herdr 0.8.0 protocol 19 on macOS aarch64, every other section's latest uses Herdr 0.7.5 protocol 17 on macOS aarch64, and earlier 0.7.5 protocol-16, 0.7.4, protocol-14, and 0.7.3 evidence is retained where it defines current behavior or fallbacks.
Protocol 17 keeps every protocol-16 feature gate satisfied; the event and workspace-move floors remain 16.

Dead-endpoint relaunch was reverified on 2026-09-19 for Herdr: `tests/fm-spawn-relaunch-dead-endpoint.test.sh` covered `.server.running: false` recreation and one-shot drifted-shell `cd` recovery, with unreadable and non-returning shells refusing; the complete command list and bounded output are recorded in [`verification/spawn-relaunch.md`](spawn-relaunch.md#dead-endpoint-relaunch-recovery-2026-09-19).

Core read-only probes:

```sh
herdr --version
herdr status --json | jq -c '{client:.client.protocol,server:.server.protocol}'
herdr api schema --json | jq -c '.schemas.subscription_event["$defs"].SubscriptionEventKind.enum'
```

Observed retained protocol-16 compatibility shapes from the macOS aarch64 projection run:

```text
herdr 0.7.5
{"client":17,"server":17}
["pane.output_matched","pane.agent_status_changed","pane.scroll_changed"]
```

The CLI matrix was checked directly:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Explicit session routing | `herdr <verb> ... --session <name>` | Reached the named session even while another server was running. |
| Literal send | `herdr pane send-text <pane> <text> --session <name>` | Left text unsubmitted until Enter. |
| Keys | `herdr pane send-keys <pane> enter|escape|ctrl+c --session <name>` | Enter and Escape worked; Ctrl-C interrupted foreground work. |
| Capture | `herdr pane read <pane> --source recent --lines N` | Small N could return empty below viewport height; a 200-line request plus local trim was stable. |
| Native state | `herdr agent get <pane>` | For non-Devin harnesses, working and done transitions were visible; native `busy` remains positive activity evidence, while native `idle` cannot close a turn and the adapter's semantic lifecycle decides worker state. Devin's crew-only adapter is covered separately below. |
| Restart | guarded named-session stop then start | Workspace, tab, pane, and labels persisted; the agent process and registration did not. |
| Close | `herdr pane close <pane> --session <name>` | The exact one-pane task tab closed; closing a final tab could remove the workspace. |

All destructive verification used `bin/fm-herdr-lab.sh` with a non-default `fm-lab-` name and a byte-identical default-session tripwire.
No ambient `herdr server stop` command is a supported test operation.

### Prune and respawn

The real label-collision reproduction is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-prune-safety-e2e.test.sh
```

Observed guarantee: a pre-existing captain-owned workspace with a seed-shaped tab was adopted for routing but its tab was never eligible for prune because the current create call did not return that seed id.

Restart-husk replacement is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-respawn-idem-e2e.test.sh
```

Observed guarantee: a restored no-agent tab was replaced create-before-close, while a registered live agent caused refusal.

### Launcher workspace placement

Herdr exports its pane identity into every process it manages, checked on 2026-07-30 against Herdr 0.7.5 protocol 17 inside a guarded lab pane:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh
"$HERDR_LAB_HELPER" run "$LAB" pane run "$PANE" "sh -c 'env | grep ^HERDR | sort > /tmp/env.txt'"
```

```text
HERDR_ENV=1
HERDR_PANE_ID=w1:p1
HERDR_SESSION=fm-lab-fm-herdr-env-pro-65961-25535
HERDR_SOCKET_PATH=/Users/kunchen/.config/herdr/sessions/fm-lab-fm-herdr-env-pro-65961-25535/herdr.sock
HERDR_TAB_ID=w1:t1
HERDR_WORKSPACE_ID=w1
```

This complete injection shape is verified only for Herdr 0.7.5.
Firstmate requires both `HERDR_PANE_ID` and `HERDR_SOCKET_PATH` before accepting claimed launcher ancestry.

`pane get` reports the pane's current owning tab and workspace, which is what placement resolves from; the injected `HERDR_TAB_ID` and `HERDR_WORKSPACE_ID` are creation-time snapshots and are not read as current identity:

```sh
"$HERDR_LAB_HELPER" run "$LAB" pane get w1:p1 | jq -c '.result.pane | {pane_id,tab_id,workspace_id}'
```

```text
{"pane_id":"w1:p1","tab_id":"w1:t1","workspace_id":"w1"}
```

Placement is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-launcher-workspace-e2e.test.sh
```

Observed guarantees on 2026-07-30 against Herdr 0.7.5 protocol 17:

```text
ok - real herdr E2E: with one 'firstmate' workspace and no herdr parent, a crewmate still lands in this home's own workspace without stealing focus
ok - real herdr E2E: the normal unique-label path is unchanged when the launcher's own pane identifies the workspace
ok - real herdr E2E: presentation spaces still create the isolated child workspace and bind it under the launcher's exact parent, without stealing focus
ok - real herdr E2E: with two 'firstmate' workspaces, a worker spawned from inside the second one lands in that exact workspace
ok - real herdr E2E: the duplicate-labeled sibling workspace is left entirely untouched and focus is preserved
ok - real herdr E2E: with a duplicated home label, a projected worker still hangs off the launcher's exact workspace and the sibling stays untouched
ok - real herdr E2E: an ambiguous home label with no launcher identity refuses before any worker endpoint exists
ok - real herdr E2E: a launcher pane that no longer exists refuses before any worker endpoint exists
ok - real herdr E2E: a secondmate launching its own worker gets the same exact-workspace guarantee, and its same-labeled sibling is untouched
ok - real herdr E2E: a --secondmate launch still stands up that secondmate's own workspace instead of inheriting the launcher's
ok - real herdr E2E: teardown closes only the worker's own pane and leaves the launcher, its workspace, and the same-labeled sibling intact
```

That suite's headline case runs `bin/fm-spawn.sh` inside a real Herdr pane, so the parent identity comes from Herdr's own injection rather than a composed environment.
Cross-session and contradictory bindings are covered deterministically in `tests/fm-backend-herdr.test.sh`, which can script a second server's socket without provisioning one.

### Per-home and presentation topology

Per-home behavior is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-workspace-per-home-e2e.test.sh
```

Observed guarantee: the primary and secondmate used distinct home workspaces, a child launched by the secondmate stayed in that secondmate workspace, list-live remained home-scoped, and exact cleanup did not affect sibling homes.

The complete projection suite ran on 2026-07-21 against Herdr 0.7.4 protocol 16:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed guarantees included:

```text
ok - real Herdr lab: primary and two secondmate homes each own a top-level contiguous child block
ok - real Herdr lab: concurrent primary/A/B spawns stay session-locked with zero focus drift
ok - real Herdr lab: session lock contention from a secondmate home falls back flat with no journal
ok - real Herdr lab: legacy projection labels and flat secondmate tabs are left unmigrated
ok - real Herdr lab: multi-home exact-pane teardowns restore captain focus without workspace close authority
ok - real Herdr lab validation completed on Herdr 0.7.4 with the default-session tripwire intact
```

The suite also covers lost or failed move responses, active-tab refusal, restart husks, missing and duplicate tokens, manual renames, concurrent cleanup, and exact focus restoration.

The mandatory projection suite ran again on 2026-07-24 against Herdr 0.7.5 protocol 16:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed restart-reclaim guarantees:

```text
ok - real Herdr lab: Hi Bit and Wheelhouse-style same-identity restarts reclaim one nested space with exact focus and idempotence
ok - real Herdr lab: secondmate restart binding and reclaim stay isolated to the exact child home and parent
ok - real Herdr lab: concurrent cross-home recoveries replace exact husks under one session lock with no focus drift
ok - real Herdr lab: missing, renamed, and duplicate tokens trigger zero destructive or adoptive calls, and live duplicate risk refuses launch
ok - real Herdr lab validation completed on Herdr 0.7.5 with the default-session tripwire intact
```

The projection suite ran again on 2026-08-04 against Herdr 0.8.0 protocol 19 for the default-on flip, where an absent `config/herdr-presentation-spaces` enables the projection and only the value `off` opts out:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed default and opt-out guarantees:

```text
ok - real Herdr lab: an opted-out spawn retains the Stage 1 Herdr command sequence with zero ordering calls
ok - real Herdr lab: a home that configured nothing is projected by default
ok - real Herdr lab: the primary presentation setting inherits into real secondmate homes
ok - real Herdr lab validation completed on Herdr 0.8.0 with the default-session tripwire intact
```

The projected spawn in that run used the historical empty opt-in file, so a home that had already enabled the projection keeps it without any migration step.
One concurrent cross-home recovery case refused under contention on a loaded machine and passed on an immediate rerun; recovery-path presentation lock contention is a deliberate hard refusal rather than a flat fallback, which default-on now makes reachable from any Herdr home.

The restored-shell session-start cleanup ran on 2026-07-24 against Herdr 0.7.5 protocol 17:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-herdr-session-cleanup-e2e.test.sh
```

Observed guarantee: one exact home-local, journal-correlated, one-tab and one-pane childless idle shell was closed after restoration while the exact non-target focus and default fleet session remained unchanged, and a repeat run was a no-op.

### Pane display-agent label

Verified on 2026-11-17 against `herdr 0.9.5` (protocol 22) on linux x64, in named non-default lab sessions provisioned, driven, and torn down only through `bin/fm-herdr-lab.sh`, with the default-session tripwire intact.
`docs/herdr-backend.md` "Pane display-agent label" owns the contract this evidence supports.

The display-only surface itself was measured with the guarded helper:

```sh
HERDR_LAB_HELPER=/home/dnth/Desktop/firstmate/bin/fm-herdr-lab.sh
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-herdr-model-label)
trap '"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"' EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"
"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane report-metadata <pane> --source firstmate --display-agent 'omp · deepseek-v4.1-flash high'
"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane get <pane>
```

Observed guarantees from those runs:

```text
baseline pane:            {"display_agent":null}
firstmate report:         {"display_agent":"omp · A high"}
other-source report:      {"display_agent":"omp · B low"}
firstmate report again:   {"display_agent":"omp · A high"}
after pane report-agent:  {"display_agent":"omp · A high","agent":null}
after pane release-agent: {"display_agent":"omp · A high","agent":null}
other-source clear:       {"display_agent":"omp · A high"}
after 45 seconds:         {"display_agent":"omp · A high"}
after foreground exit:    {"display_agent":"omp · C xhigh"}
fresh pane:               {"display_agent":null}
closed pane:              {"error":{"code":"pane_not_found"}}
unknown subcommand exit:  2
```

The production spawn path was then exercised through the real `bin/fm-spawn.sh` against a real lab server, with a prepared git worktree published through a stub `treehouse` and a stub `claude` whose only job is to hold a foreground process; the label depends only on firstmate's recorded launch values and Herdr's real API, so the harness stub changes nothing about the verified surface:

```sh
env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_WORKSPACE_ID -u HERDR_TAB_ID -u HERDR_SOCKET_PATH \
  FM_HOME=<lab-home> FM_STATE_OVERRIDE=<lab-home>/state FM_DATA_OVERRIDE=<lab-home>/data \
  FM_CONFIG_OVERRIDE=<lab-home>/config FM_PROJECTS_OVERRIDE=<lab-home>/projects \
  FM_BACKEND=herdr HERDR_SESSION=<guarded-lab-session> FM_SPAWN_NO_GUARD=1 \
  bin/fm-spawn.sh label-live-worker <project> --harness claude \
    --model deepseek-v4.1-flash --effort high --mode no-mistakes --yolo off
"$HERDR_LAB_HELPER" run <guarded-lab-session> pane get <pane>
```

Observed:

```text
spawned label-live-worker harness=claude kind=ship mode=no-mistakes yolo=off window=<lab>:w1:p2 worktree=<pool>/17/proj
pane get w1:p2:        {"display_agent":"claude · deepseek-v4.1-flash high","agent":null}
after 20s of work:     {"display_agent":"claude · deepseek-v4.1-flash high"}
after agent Ctrl-C:    {"display_agent":"claude · deepseek-v4.1-flash high"}
after pane close:      {"error":{"code":"pane_not_found"}}
after --relaunch:      window=<lab>:w2:p2, {"display_agent":"claude · deepseek-v4.1-flash high"}
workspace list:        {"workspace_id":"w2","label":"firstmate"}
tab list:              {"tab_id":"w2:t2","label":"fm-label-live-worker"}
```

Reading: a live crewmate pane reports the launch values its metadata records; the label is not written by the harness's own agent lifecycle reports and survives the agent process exiting; a replacement pane starts unlabeled and the relaunch path re-reports it; workspace and tab labels keep the identity grammar unchanged.

Deterministic coverage owns composition, the CLI contract, and the never-fail-the-spawn behavior (`tests/fm-backend-herdr.test.sh`, `tests/fm-spawn-relaunch-dead-endpoint.test.sh`), which is what CI runs.
The live records above are dated empirical surface facts, not a per-release claim.

### OMP lifecycle

The focused Herdr submit guard ran on 2026-08-26 against OMP 18.0.4 and Herdr 0.8.2 in one guarded non-default lab session.
It suppressed the native session-event confirmation inside the production submit function, required the real OMP composer plus current native `working` state to return `queued-unconfirmed`, and independently required the exact steering event to appear afterward.
The fixture verifies the exact trailing `--session <name>` binding, routes the two bare read-only production client reads (`session list --json` and `api schema --json`) through the named lab helper binding so the event fast-path resolves its socket and capability instead of silently degrading to polling, rejects every other `session` subcommand and every `server` operation, and requires the helper's default-session tripwire to survive final teardown.
Every wrapper refusal - unbound, outside the lab session, `server`, and any non-`list` `session` subcommand - is recorded in the wrapper's callers log through one shared refusal path and fails the matrix, so a refused call can no longer pass unnoticed as a poll-path fallback.

```sh
bash -c '
set -e
evidence_dir=$(mktemp -d)
trap "rm -rf \"$evidence_dir\"" EXIT
omp --version > "$evidence_dir/actual.out"
herdr --version >> "$evidence_dir/actual.out"
env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
  HERDR_LAB_HELPER=/home/dnth/Desktop/firstmate/bin/fm-herdr-lab.sh \
  FM_OMP_HERDR_SUBMIT_LIVE_E2E=1 \
  bin/fm-test-run.sh tests/fm-omp-herdr-live-e2e.test.sh > "$evidence_dir/live.out"
grep -F "ok - real Herdr OMP submit fallback: missing native event used working composer queue proof" "$evidence_dir/live.out" >> "$evidence_dir/actual.out"
cat > "$evidence_dir/expected.out" <<EOF
omp/18.0.4
herdr 0.8.2
ok - real Herdr OMP submit fallback: missing native event used working composer queue proof
EOF
diff -u "$evidence_dir/expected.out" "$evidence_dir/actual.out"
cat "$evidence_dir/actual.out"
'
```

Observed bounded output:

```text
omp/18.0.4
herdr 0.8.2
ok - real Herdr OMP submit fallback: missing native event used working composer queue proof
```

The primary loaded the tracked OMP adapter, acquired its home session lock, completed a guarded turn, and kept its watcher live while the other roles ran.
The worker and scout used production `fm-spawn.sh`, real Treehouse isolation, exact `harness=omp` metadata, generated lifecycle extensions, task-owned native sessions, production `fm-send.sh`, and guarded cleanup of their extensions, task roots, and isolated copies.
Idle steering required an exact post-offset native user event with `steering:false`, and processing steering required the matching event with `steering:true`, for both worker and scout.
A real single-choice OMP question produced native `blocked`, and the watcher queued one escalation naming the exact worker target before the selection was resolved.
The fixture stopped its two exact watcher processes, drained both isolated evidence homes, and required both durable queues to be empty before final lab teardown.
Each normal `/exit` required a post-offset normal `session_exit`; the focused exit check also required an exact pre-send `agent=omp` plus native-session binding and an independent post-exit `pane get` result of `pane_not_found` rather than relying on server health.
The secondmate returned a correlated marked reply, exited, recovered the exact retained session, refused a duplicate live launch, and exited again.
The worker launch assertion observed the exact production call `session list --json --session <lab-session>` and matched the worker's recorded `herdr_workspace_id` to the primary pane's live workspace.
The deterministic adapter suite rejects duplicate matching running session entries before trusting the launcher pane, while preserving the existing missing, malformed, mismatched-socket, symlink-parent, and exact-parent cases.
The role-matrix run emitted queued-wake notices while the isolated evidence homes were being exercised, but it emitted no watcher-down warning, `verdict=unknown`, cleanup ambiguity, missing role, or helper-tripwire failure.
Native OMP Herdr probes remain intentionally quarantined by this fixture, so this record covers real OMP/Herdr Firstmate backend routing and lifecycle behavior rather than unwrapped native probe behavior.
The transcript above is the corrected fixture's isolated 01:41Z lab run: it finished green with an empty callers log, so no production Herdr command was refused, and the event fast-path resolved both its capability read and its control socket instead of degrading to the polling backstop.
Its queued-wake notice predates the event-bound notification drains; the head-bound green rerun of the same two Herdr owners is the combined runner record in the tmux OMP lifecycle section above, whose watcher notices are not evidence about this helper-isolated matrix.

Scope provenance: the OMP implementation and acceptance criteria are [`dnth/firstmate` issues #2-#7](https://github.com/dnth/firstmate/issues/7), while the same-numbered `kunchenguid/firstmate` issues are unrelated historical work.
The upstream [`kunchenguid/firstmate` issue #723](https://github.com/kunchenguid/firstmate/issues/723) is only the originating feature request; issue #7 requires publishing the implementation branch to `dnth/firstmate` without automatically opening an upstream pull request.

Blocked-state parsing, identical non-steering event rejection, unreadable-state preservation, and unsupported-backend preflight remain deterministic contract tests rather than claims about this live role-matrix run.

### Remote OMP update and restart

The remote OMP update-and-restart guard ran on 2026-10-13 against OMP 18.10.1 and Herdr 0.9.0 on Linux x86_64 in one guarded non-default lab session, with `openai-codex/gpt-5.6-luna` at low effort.
It launched a real remote OMP second mate through the production SSH entrypoint, remote job worker, and host-local control, published an update that changed its primary-extension closure, ran the real update, and restarted the mate with `bin/fm-secondmate-restart.sh`.
The real extension published, at load, exactly the committed closure version of the commit it started on.
After the update the superseded session refused ordinary requests with exit 9, the restart's persist request reached it, it answered on its parent channel while still running, and the relaunched session loaded the updated closure.

```sh
env -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SOCKET_PATH -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
  HERDR_LAB_HELPER=/home/dnth/Desktop/firstmate/bin/fm-herdr-lab.sh \
  FM_OMP_REMOTE_UPDATE_LIVE_E2E=1 \
  bin/fm-test-run.sh tests/fm-remote-omp-update-restart-live-e2e.test.sh
```

Observed bounded output:

```text
# harness: omp/18.10.1 (/home/dnth/.bun/bin/omp); herdr: herdr 0.9.0; model: openai-codex/gpt-5.6-luna
ok - omp/18.10.1 publishes the committed closure version it loaded
ok - the superseded live OMP session refuses ordinary requests after the update
restarted: omp-upd-live-1275263 on remote-mac (omp)
summary: 1 of 1 restarted, 0 nudged, 0 unreached
ok - the live restart persists the superseded session's open work, stops it, and relaunches on the new closure
ok - real remote OMP update and restart in a guarded Herdr lab (omp/18.10.1, herdr 0.9.0)
```

The same guard against the code before this binding rule existed failed at the restart with `the request to write down its open work could not be delivered: remote-omp-binding-refused: loaded OMP primary extension does not match its tracked closure` and `summary: 0 of 1 restarted, 0 nudged, 1 unreached`.
The remote control pins Herdr session `fm-remote`, so the disposable code root's herdr wrapper maps that name and the lab's own name to the lab through the guarded helper and refuses every other session, server, or session-lifecycle command.
Native OMP Herdr probes are quarantined, the SSH readiness doctor is answered by the deterministic boundary, and the parent's reply relay is modelled by copying the agent's own correlated reply into the parent status channel.
This record therefore covers the loaded-closure binding, delivery into the live session, its persist answer, and the relaunch, but not macOS host readiness or the reply relay.

### OMP in-session model switch

The recorded model-switch run used commit `c5f87a00` on 2026-11-23 against OMP 18.22.2 and Herdr 0.9.5 on Linux x86_64, with the Firstmate entry points and extension taken from that commit's archive in one guarded non-default lab session.
It used `opencode-go/deepseek-v4.1-flash` at low effort and `opencode-go/qwen3.8-flash` at medium effort.
It launched a real OMP worker through the production `fm-spawn.sh`, drove `fm-control.sh <id> switch-model` and `fm-send.sh` against it, resumed its session with the documented OMP resume command, and compared the global OMP `config.yml` and `models.yml` before and after.

To refresh the result, the current guard extracts one resolved Git commit and runs the Firstmate entry points and helpers from that archive.

```sh
FM_OMP_MODEL_SWITCH_LIVE_E2E=1 FM_OMP_MODEL_SWITCH_LIVE_REV=HEAD \
  bash tests/fm-omp-model-switch-live-e2e.test.sh
```

Observed bounded output, with the request ids and the lab session name shortened:

```text
ok - live OMP worker spawned on opencode-go/deepseek-v4.1-flash (low) with its model-switch channel active (omp/18.22.2)
ok - live OMP: an unknown model and a model without credentials are refused with typed reasons, meta unchanged
# switched ... model=opencode-go/deepseek-v4.1-flash->opencode-go/qwen3.8-flash effort=low->medium verified=extension-readback meta=updated(model=opencode-go/qwen3.8-flash effort=medium) backend=herdr
ok - live OMP: an idle worker switches opencode-go/deepseek-v4.1-flash -> opencode-go/qwen3.8-flash and low -> medium; the next turn runs on opencode-go/qwen3.8-flash; meta and the pane label follow; nothing is chat
# switched ... model=opencode-go/qwen3.8-flash->opencode-go/deepseek-v4.1-flash effort=medium->low verified=extension-readback meta=updated(model=opencode-go/deepseek-v4.1-flash effort=low) backend=herdr
ok - live OMP: the documented resume path (no --model) keeps the switched model opencode-go/qwen3.8-flash, and the resumed worker's channel is live again
ok - live OMP: the global OMP config files are byte-identical before and after
ok - live OMP model switch: guarded lab torn down with the default-session tripwire intact
```

The current guard uses a foreground `sleep 25` Bash call for its mid-task check.
It requires the old model to issue that call and the switch receipt to arrive while the call is still running.
It correlates the result by tool-call ID and checks the provider-qualified model for every later assistant request.
The timing evidence is bounded to a running tool call.

Print-mode probes on the same date established the following OMP behavior beyond the live guard's coverage.
`ctx.models.resolve` is fuzzy: a bare id resolves, and a trailing `:high` is dropped, so the extension accepts only an exact `provider/id` match.
`setThinkingLevel` clamps to the model's supported efforts without throwing (`medium` on a model supporting `low,high,max` read back `low`) and leaves the level unset for a string outside the vocabulary, so the extension validates the level and reads it back.
An explicit `--model` on resume overrides the session's recorded model, which is why the recorded `model=` in task meta must follow a switch.

The guard drives Herdr only.
The [portable extension test](../../tests/fm-omp-task-model-switch.test.sh) covers fuzzy resolution and clamped effort with a fake OMP host.
The [portable verb test](../../tests/fm-control-switch-model.test.sh) covers tmux with a fake terminal backend.
See the [verb header](../../bin/fm-control.sh) for the backend liveness requirements.

### Workspace-removal focus safety

The focus-flash regression ran on 2026-07-28 against Herdr 0.7.5 protocol 17 on macOS aarch64:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-focus-flash-e2e.test.sh
```

Observed output:

```text
ok - old path: the explicit last-pane close of a non-focused workspace stole focus (w3	w3:t1 -> w2	w2:t1)
ok - mitigation: every in-operation sample preserved exact focus while the doomed workspace was removed
ok - mitigation: no explicit close and no corrective focus were needed on the defective release
evidence: herdr=0.7.5 protocol=17 steal_live=1 default-session-tripwire=armed
```

Direct lab probes on the same day established the removal rules the emptying-close plan relies on, each verified with `workspace list` focus reads around one mutation in a guarded `fm-lab-` session:

- An explicit `pane close` that emptied a non-focused workspace moved focus off the focused workspace in both before-focus and after-focus geometries.
- Ending a workspace's lone shell preserved the focused workspace exactly when the dying workspace sat behind it or the focused workspace was last, and moved focus to the focused workspace's right neighbor otherwise.
- The production focus-preserving close in the dangerous geometry repositioned the doomed workspace, ended its proved shell, and left every concurrent focus sample on the exact anchor with no corrective `tab focus` issued.

Two real-hardware conditions were required for the pane-death path to engage and are now encoded in the adapter and its unit fixtures: BSD `ps` reports a login shell's `comm` as `-zsh`, and an idle shell transiently hosts a prompt helper (starship) as a second foreground process immediately after a `workspace.move` relayout, which the bounded settle window absorbs.

The rules match the v0.7.5 tag source (`close_selected_workspace` reassigns focus from the closing workspace's index; `handle_pane_died` only clamps the stale focused index), and the upstream default branch resolves both paths by workspace id (PR #1877, commit `165dca45`, for the explicit close; PR #1912, commit `a979916`, for pane death), so the plan degrades to a harmless reorder-then-remove once a release carries them.

The full projection and restored-shell suites were re-run the same day on the same version with the updated close path; the presentation suite completed with `real Herdr lab validation completed on Herdr 0.7.5 with the default-session tripwire intact`, and the restored-shell cleanup guarantee above was unchanged.

The teardown-level record-retention gate was verified on 2026-07-28 with metadata fixtures and a live contending lock holder:

```sh
tests/fm-teardown.test.sh
tests/fm-backend-herdr.test.sh
```

Observed guarantees: a contended presentation lock refused the teardown before the isolated copy was returned, with the task branch, every durable record, and the endpoint intact and no pane close attempted; the retry after the contention cleared returned the copy, closed the pane under the lock, and removed the records; an unknown structured-presence result after an attempted projected close retained the journal and every record with a nonzero exit; and every presence-gate mode accepted only a structured not-found as gone.

The same fixtures verified three further boundaries on 2026-07-29: missing or malformed endpoint identity and an unparseable pane presence refused record removal with everything retained; the SIGKILL escalation re-read the exact pane's process information and refused to signal when a different shell pid owned the pane, falling back to the plain close with the original process untouched; and a reposition whose removal then failed on every path restored the exact original workspace order through a second verified move and reported the close as failed.

The teardown fixture was re-run on 2026-07-31 after extending the same fail-closed boundary through forced secondmate cleanup, including recursive cleanup of a nested secondmate whose Herdr grandchild close remains unconfirmed.

Observed output:

```text
ok - forced secondmate teardown preflights every Herdr child before cleanup mutation
ok - forced secondmate teardown retains Herdr child identity until exact pane disappearance
ok - forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed
```

### Composer and operational input

Real captures verified these active distinctions:

- Claude and Codex use bare `❯` and `›` agent composers.
- OMC's empty Claude composer uses a lone `✻` prompt glyph, while text typed after that glyph remains pending.
- Pi uses content between complete separator rows and requires exact native Pi identity.
- Dim or faint suggestion text is ghost content, while normally styled text is pending input.
- Grok dark truecolor placeholders are ghost content, while bright truecolor typed input remains pending.
- A bare shell prompt has no safe agent-composer container and is unknown.

`tests/fm-composer-ghost.test.sh`, `tests/fm-composer-lib.test.sh`, and the Herdr composer cases pin the exact captured ANSI bytes.
The U+2063 operational and routed-request separators were exercised through a real Pi-on-Herdr path; the byte-exact active regression is:

```sh
FM_SEND_MARKER_HERDR_E2E=1 \
  tests/fm-send-secondmate-marker-herdr-e2e.test.sh
```

### Native blocked event

The protocol-16 event path was measured on 2026-07-11 with Herdr 0.7.3 and Python 3.13:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-eventwait-smoke.test.sh
```

Observed output:

```text
ok - real herdr: events.subscribe capability gate passes
ok - real herdr: a driven idle->blocked transition returns the blocked record in 0.129s
ok - real herdr: the watcher fast-path enqueues a stale wake naming the task window
```

Polling remained active and is covered as the fallback for capability, connect, subscribe, and repeated reader failure.

### Away-mode transport

The Pi/Herdr return and injection path was reverified on Herdr 0.7.3 and Pi 0.80.7:

```sh
FM_AFK_PI_HERDR_E2E=1 HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-afk-pi-herdr-return-e2e.test.sh
```

Observed guarantees: pending composer input refused injection and raised one alert; idle Pi accepted one marked escalation; the return gate refused ordinary work while a live blocker remained; resolving the blocker allowed the return flow.
The dedicated Herdr daemon workspace topology is covered by `tests/fm-afk-launch.test.sh` and preserves the captain tab's pane count.

## OMP applicability outside tmux and Herdr

Zellij, Orca, and cmux were inspected on 2026-07-30 without claiming live OMP execution.
Zellij's submit verifier has only plain content-delta acknowledgement and no ANSI composer or native agent-state signal.
Orca and cmux use generic bordered composer readers, expose no native OMP state, and already refuse secondmate spawns.
None can establish OMP's exact busy-steering event, normal-exit event, blocked-state, or recovery contract.
`fm-spawn.sh` therefore uses an explicit `tmux|herdr` OMP allowlist and rejects all three before backend runtime checks, endpoint creation, metadata, or launch delivery.

```sh
tests/fm-spawn-dispatch-profile.test.sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-orca.test.sh
tests/fm-backend-cmux.test.sh
```

The focused OMP refusal cases verify zero endpoint calls and no launch text for every unsupported backend.
This is source and contract inspection only, not live OMP verification.

## Zellij

The current compatibility floor and latest verification are Zellij 0.44.0 with `jq` on macOS aarch64.
All real tests use a uniquely named session and `tests/zellij-test-safety.sh`; they never touch a session named `firstmate` or call all-session deletion.

Dead-endpoint relaunch was reverified on 2026-09-19 for Zellij: `tests/fm-spawn-relaunch-dead-endpoint.test.sh` proved structural session-and-pane absence recreates the tab in the recorded worktree, while live or unreadable endpoint shapes refuse; the complete command list and bounded output are recorded in [`verification/spawn-relaunch.md`](spawn-relaunch.md#dead-endpoint-relaunch-recovery-2026-09-19).

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Headless session | `zellij attach -b <name>` without a TTY | Created a persistent background session and returned. |
| Session list | `zellij list-sessions --short --no-formatting` | Returned one plain name per line without starting a session. |
| Create tab | `zellij action new-tab --cwd <dir> --name <title>` | Returned a numeric tab id and focused the new tab when a client was attached. |
| Pane discovery | `zellij action list-panes --json` | Included terminal pane id, tab id, plugin flag, and top-level `pane_cwd`. |
| Literal send | `zellij action paste --pane-id <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-keys --pane-id <id> Enter`, `Esc`, and one argument `Ctrl c` | All three shared operations worked. |
| Capture | `dump-screen --pane-id <id>` or `--full` | Worked with no attached client; no line-bound flag exists. |
| Close | `close-tab-by-id <id>` | Removed the live task pane and tab together. |
| Failure exit | actions against missing targets | Returned exit 0, requiring structural preflight and output-shape validation. |

`pane_cwd` stayed frozen when a foreground subshell changed directory.
The marker-delimited `pwd` probe returned the live nested cwd and is covered by the real smoke.
The focus mitigation restored the previously active tab after `new-tab`, with the unavoidable narrow race documented in the operator guide.

```sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-zellij-smoke.test.sh
```

The real lifecycle smoke proved spawn, metadata, nested-subshell worktree discovery, send, capture, unlanded-work refusal, approved local landing, exact tab cleanup, and session cleanup without retaining task-specific ids or branch names here.

## Orca

Real readiness was verified against `/usr/local/bin/orca` with `/Applications/Orca.app` bundle version 1.4.116.

```sh
orca status --json
```

Observed fields:

```text
result.runtime.reachable=true
result.runtime.state=ready
```

`orca terminal create --json` returned `result.terminal.handle`.
`orca worktree create` returned `result.worktree.id` and `result.worktree.path`.
Speculative bare ids and nested terminal fields were deliberately rejected.

```sh
tests/fm-backend-orca.test.sh
tests/fm-backend.test.sh
tests/fm-bootstrap.test.sh
```

The fake-Orca suite covers readiness, registration, create response parsing, metadata routing, popup-safe submit, and path-matched release refusal.

## cmux

The current compatibility floor is cmux 0.64, and the active live evidence uses 0.64.17 build 97 on macOS aarch64.
Real tests use only exact `fm-test-` workspaces guarded by `tests/cmux-test-safety.sh` and never quit or relaunch the captain's app.

Dead-endpoint relaunch was reverified on 2026-09-19 for cmux: `tests/fm-spawn-relaunch-dead-endpoint.test.sh` proved structural workspace-or-surface absence recreates inside the recorded worktree, while live or unreadable endpoint shapes refuse; the complete command list and bounded output are recorded in [`verification/spawn-relaunch.md`](spawn-relaunch.md#dead-endpoint-relaunch-recovery-2026-09-19).

```sh
cmux version
cmux ping
```

Observed version:

```text
cmux 0.64.17 (97) [9ed29d81a]
```

Source and live checks established the five control modes:

- `off` starts no listener.
- `cmuxOnly` rejects an external Firstmate process by ancestry.
- `automation` uses an owner-only 0600 socket with no handshake.
- `password` uses the same 0600 socket plus `auth <password>`.
- `allowAll` uses a 0666 socket with no authentication.

The live default rejection was `Access denied - only processes started inside cmux can connect`.
The live password challenge was `Authentication required - send auth <password> first`.
The app configuration writer did not retain a hand-added socket password, which is why the operator guide requires Settings and a local Firstmate password source.

Current active CLI findings:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Create | `new-workspace --name <title> --cwd <dir> --focus false --id-format uuids` | Created one workspace with one surface without focusing it. |
| Fresh readiness | `list-panes --workspace <id> --json --id-format uuids` | Found a brand-new surface before content existed. |
| Fresh read counterexample | `read-screen` before any write | Returned `internal_error: Failed to read terminal text`. |
| Literal send | `send --workspace <id> --surface <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-key ... enter|escape|ctrl-c` | All shared key operations worked. |
| Nested cwd | `current_directory` plus foreground subshell | Structured cwd froze; the marker-delimited `pwd` probe found the live cwd. |
| Last surface | `close-surface` on the only surface | Refused with `invalid_state: Cannot close the last surface`. |
| Last workspace | `close-workspace` on the only workspace in a window | Printed success but left the workspace present. |

The last-workspace workaround was reverified on 2026-07-10 in Automation mode.
After creating one unfocused unnamed sibling in the same window, `close-workspace` removed the exact task workspace and left only cmux's default sibling.
A selected non-last workspace closed directly, proving that window cardinality rather than selection is the trigger.

Source inspection confirmed each workspace constructor creates a new UUID with no restored-id input.
Recovery therefore remains title-based.
The bundled Claude wrapper was observed stripping `CMUX_*` variables on its failed socket-probe path while retaining the app bundle id, supporting the macOS-only bundle-id and ancestry fallbacks.

```sh
tests/fm-backend-cmux.test.sh
tests/fm-backend-cmux-smoke.test.sh
```

The real smoke proves socket access, fresh readiness, current-path probing, send and keys, bounded capture, title identity, and guarded exact cleanup.

## Local steering inbox

The durable local steering-inbox path was verified live on 2026-08-28 against Codex CLI 0.149.1 and OMP 18.0.4 in isolated neutral-project tmux sessions.
For each harness, `fm-send.sh` published an ordinary steer as a sequenced `state/<id>.inbox/*.msg` record and submitted only the constant doorbell to the terminal at that revision.
The real worker read the record, performed the requested file action, and acknowledged delivery by moving the record into `state/<id>.inbox/handled/`.
This acceptance guard is scoped to the required Codex and OMP proof; adapter-specific compatibility remains owned by each harness's existing live guard.

```sh
FM_SEND_INBOX_LIVE_E2E=1 \
  FM_SEND_INBOX_LIVE_HARNESSES='codex omp' \
  FM_SEND_INBOX_LIVE_TIMEOUT=180 \
  bash tests/fm-send-inbox-doorbell-live-e2e.test.sh
```

Observed result:

```text
ok - codex (codex-cli 0.149.1): real worker acted on and acknowledged the durable record
ok - omp (omp/18.0.4): real worker acted on and acknowledged the durable record
ok - live steering-inbox doorbell guard: 2 harnesses verified
```

The OMP wake transport was changed on 2026-08-30 from terminal submission to an acknowledged programmatic extension request on tmux and Herdr, and on 2026-09-04 that native request became OMP's only transport: the composer fallback was removed and every OMP steer now reports one bounded outcome.
The deterministic fixtures reran on 2026-09-04 and cover canonical counted requests, `triggerTurn=true`, post-retirement signal safety, exact-identity revalidation for pending retries, ambiguous-claim inbox anchoring without resend, ordinary non-OMP composer routing, ordinary worker wiring, and secondmate wiring through the primary extension.
They also drive the public `fm-send.sh` over tmux and Herdr against a real task-bound extension process and prove that a received steer reports `omp-native-received` with the exact task, endpoint, session process, native queue entry and durable record while nothing reaches the terminal; that a mate with no live adapter, an unproven session binding, and an unacknowledged request each exit nonzero with a named non-resend-inviting outcome; and that no `/exit` is appended to resolve one.

```sh
set -o pipefail
tests/fm-omp-task-inbox-doorbell.test.sh
tests/fm-omp-primary.test.sh | grep -F 'ok - OMP primary extension binds secondmate doorbells after session readiness'
```

Observed result:

```text
ok - OMP extension drains canonical counted requests and safely retires signal readiness
ok - doorbell routing keeps OMP on its native adapter and preserves the non-OMP composer branch
ok - OMP pending retries revalidate identity while ambiguous claims suppress resend
ok - fm-send and both tmux/Herdr adapters preserve task-bound OMP programmatic doorbells
ok - fm-send: an OMP steer is received natively over tmux and Herdr with no composer transport
ok - fm-send: refused and unacknowledged OMP steers stay bounded, durable and non-resend-inviting
ok - fm-send: an unproven OMP session binding is refused, never redirected to the terminal
ok - OMP primary extension binds secondmate doorbells after session readiness
```

The deferred live OMP-under-Herdr smoke ran on 2026-10-17 against OMP 18.10.1 and Herdr 0.9.3 on Linux x86_64, inside one guarded non-default lab session created by `bin/fm-herdr-lab.sh`, with `opencode-go-neuralengine-1/deepseek-v4.1-flash` at low effort.
It spawned a real worker through `bin/fm-spawn.sh`, let that worker invoke one native `task` subagent and dispose of it normally, and then steered the parent through `bin/fm-send.sh`.
The steer reported `omp-native-received` bound to the session process the ready marker names, and the marker was still present afterwards, so the worker stayed reachable across a native subagent's full lifecycle.
The ownership invariant lives in [`architecture.md`](../architecture.md#event-driven-supervision), and `tests/fm-omp-task-inbox-doorbell.test.sh` covers duplicate-child retirement, delivery through the owner alone, owner retirement, and successor takeover.

The command shapes and result summary below retain placeholders rather than the exact invocation and raw output.

```sh
# Guarded non-default lab session: every lifecycle call goes through the helper,
# and the pane's own herdr is a wrapper that refuses any call not bound to it.
omp --version
HERDR_LAB_HELPER=/home/dnth/Desktop/firstmate/bin/fm-herdr-lab.sh
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-omp-doorbell)
"$HERDR_LAB_HELPER" provision "fm-lab-fm-omp-doorbell-956971-29708"
bin/fm-spawn.sh omp-doorbell-ac3 <project> --harness omp --model opencode-go-neuralengine-1/deepseek-v4.1-flash --effort low --mode direct-PR --yolo off
# the worker runs one native `task` subagent, which then disposes normally
bin/fm-send.sh omp-doorbell-ac3 'Live AC3 check: reply exactly ac3-steer-received and stop.'
"$HERDR_LAB_HELPER" teardown "fm-lab-fm-omp-doorbell-956971-29708"
```

Observed result:

```text
omp/18.10.1
child exit record: session_exit","data":{"reason":"dispose","kind":"normal
fm-send: omp-native-received: the bound OMP session acknowledged the request (task=omp-doorbell-ac3 endpoint=herdr:fm-lab-fm-omp-doorbell-956971-29708:w2:p2 session-pid=960819 request=<lab-home>/state/omp-doorbell-ac3.omp-doorbell-ready.requests/request.001.msg record=<lab-home>/state/omp-doorbell-ac3.inbox/001.msg message-bytes=58)
marker intact after the steer: 960819
lab teardown ok: fm-lab-fm-omp-doorbell-956971-29708 deleted, default-session tripwire unchanged
```

## Codex App host tools

A reusable Desktop host-tool smoke ran on 2026-07-06 against Codex Desktop bundle version 26.623.101652, build 4674, bundle id `com.openai.codex`.
Local paths and task-specific ids are intentionally not retained here.

The host-tool sequence was:

1. list a saved project;
2. create a Desktop-owned worktree thread;
3. recover and read the thread while active and after completion;
4. verify the thread appended a Firstmate status line and wrote its report;
5. send a follow-up to the same thread;
6. read the completed follow-up;
7. archive the exact thread;
8. read the archived transcript with state `notLoaded`.

Observed guarantee: a Desktop-owned thread can write Firstmate lifecycle files when the prompt provides an authorized absolute path, and create, send, read, and archive work at the Desktop host-tool layer.
The missing guarantee remains a supported shell-callable bridge that lets Firstmate perform those operations against the same visible Desktop endpoint.
App-server partial methods and raw socket experiments do not satisfy that bridge contract.

## Devin Herdr crew lifecycle

The opt-in live guard [`tests/fm-devin-herdr-live-e2e.test.sh`](../../tests/fm-devin-herdr-live-e2e.test.sh) records a real Devin crew's Herdr-backed `working` and `done` states, verifies the native project-local Stop registration, and requires the generation-bound turn-end marker.
Run it with `FM_DEVIN_LIVE_E2E=1 FM_DEVIN_LIVE_TASK=<task-id> tests/fm-devin-herdr-live-e2e.test.sh` after preparing a Devin scout task; the guard fails when Devin or Herdr is absent and never reports a skipped live check as evidence.
Devin CLI 3000.6.14's bundled `extensibility/hooks/overview.mdx` identifies `.devin/hooks.v1.json`, `.devin/config.json`, and `.devin/config.local.json` as native project hook sources and does not list `~/.devin/hooks/*.json`.
On 2026-09-08, a direct `devin --permission-mode dangerous --prompt-file <brief>` run loaded a probe from `.devin/hooks.v1.json` and emitted `SessionStart` followed by `Stop`; its Stop payload omitted `cwd`, while the hook environment set `DEVIN_PROJECT_DIR` to the project root.
The same command with only the former `~/.devin/hooks/fm-turn-end.json` registration completed the turn without a marker, reproducing the hands-off failure.
The corrected adapter was then installed into a scratch worktree and the same direct command returned `PROBE_DONE` between `CAPTURED_MARKER_ABSENT_BEFORE` and `CAPTURED_MARKER_PRESENT_AFTER`.
The final stat line named the exact generation-bound `captured.turn-ended.captured` marker with size zero.
Deterministic coverage on the same date passed `FM_GATE_REFUSE_BYPASS=1 bash tests/fm-devin-adapter.test.sh` and `FM_GATE_REFUSE_BYPASS=1 bash tests/fm-busy-state.test.sh`.

## agy crew lifecycle

Verified on 2026-12-02 with Antigravity CLI (`agy --version`: `1.5.21`) on Linux, Herdr 0.9.5, and a private tmux socket.
The opt-in live guard [`tests/fm-agy-live-e2e.test.sh`](../../tests/fm-agy-live-e2e.test.sh) refreshes the vendor-signal half of this record; run `FM_AGY_LIVE_E2E=1 tests/fm-agy-live-e2e.test.sh` after every agy upgrade.
It fails naming the agy version, fails when agy is absent, and printed this on 2026-12-02:

```text
ok - agy 1.5.21: session trust, title-command busy/idle and turn end, background-task busy, framed composer, and /exit with resumable conversation TRIAL-1
```

Model and effort selection, run as `agy -p 'Reply with exactly the word PONG and nothing else.' <flags> --output-format json`:

```text
--model gemini-4-neon-low                 status SUCCESS
--model gemini-4-neon --effort low        status SUCCESS
--model claude-opus-5-5 --effort high     status SUCCESS
--model claude-opus-5-5 --effort xhigh    invalid model selection: claude-opus-5-5 has no "xhigh" effort (available: low, medium, high)
--model gemini-4-neon --effort max        invalid model selection: gemini-4-neon has no "max" effort (available: low, medium, high, xhigh)
--model gemini-4-neon-low --effort high   invalid model selection: --model gemini-4-neon-low conflicts with --effort=high
--model nonexistent-model-x               invalid model selection: model nonexistent-model-x is not recognized ...
--effort bogus                            invalid --effort "bogus" (valid: low, medium, high, xhigh, max)
```

These outputs establish the vendor's selection rules in print mode.
The current managed launch uses an empty stream for its [selection preflight](../../bin/fm-spawn.sh), whose refusal path is covered by the [portable agy regression](../../tests/fm-agy-harness.test.sh).

`agy models` (run in a scratch directory, exit 0) printed exactly:

```text
Fetching available models...
gemini-4-neon-high Gemini 4 Neon (High)
gemini-4-neon-xhigh Gemini 4 Neon (XHigh)
gemini-4-neon-medium Gemini 4 Neon (Medium)
gemini-4-neon-low Gemini 4 Neon (Low)
gemini-4-carbon-medium Gemini 4 Carbon (Medium)
gemini-4-carbon-high Gemini 4 Carbon (High)
gemini-4-carbon-low Gemini 4 Carbon (Low)
gemini-4-hydrogen-high Gemini 4 Hydrogen (High)
gemini-4-hydrogen-xhigh Gemini 4 Hydrogen (XHigh)
gemini-4-hydrogen-medium Gemini 4 Hydrogen (Medium)
gemini-4-hydrogen-low Gemini 4 Hydrogen (Low)
gemini-pro-orchestrator-neon Orchestrator (Neon)
gemini-pro-orchestrator Orchestrator (Carbon)
gemini-pro-orchestrator-argon Orchestrator (Argon)
claude-opus-5-5-low Claude Opus 5.5 (Low)
claude-opus-5-5-medium Claude Opus 5.5 (Medium)
claude-opus-5-5-high Claude Opus 5.5 (High)
claude-sonnet-5-5-low Claude Sonnet 5.5 (Low)
claude-sonnet-5-5-medium Claude Sonnet 5.5 (Medium)
claude-sonnet-5-5-high Claude Sonnet 5.5 (High)
```

In a private tmux socket (`/tmp/agy-probe/repo2`, untrusted), `agy --dangerously-skip-permissions --model gemini-4-neon --effort low --settings '{"title":{"command":"/tmp/agy-probe/title.sh"}}' -i '...'` showed:

```text
Antigravity CLI requires permission to read, edit, and execute files here.

> Yes, I trust this folder
No, exit

↑/↓ Navigate · enter Confirm
```

Choosing `No, exit` (Down, Enter) exits agy.
In the Herdr lab session `fm-lab-fm-agy-harness-a-2309114-31595`, the raw launch used the scratch home and backend settings below:

```sh
bin/fm-spawn.sh agyraw1 /tmp/agy-trial/agyproj "agy --dangerously-skip-permissions --model gemini-4-neon --effort low -i read-and-follow-exactly-the-brief-file:/tmp/agy-trial/data/agyraw1/brief.md" --scout
```

```text
Accessing workspace:
/home/dnth/.treehouse/agyproj-f3772d/1/agyproj
Do you trust the contents of this project?
Antigravity CLI requires permission to read, edit, and execute files here.
> Yes, I trust this folder
No, exit
↑/↓ Navigate · enter Confirm
```

`herdr agent get w1:p2 --session fm-lab-fm-agy-harness-a-2309114-31595` reported `"agent":"agy","agent_status":"blocked"`.
Session trust naming only the parent directory still showed the dialog, and naming the exact worktree started the turn without it.
The captain's saved `~/.gemini/antigravity-cli/settings.json` (`"trustedWorkspaces": ["/home/dnth"]`) was unchanged by every session-settings run.

With a fresh empty HOME (no ~/.gemini/antigravity-cli state) in a private tmux socket, `agy --dangerously-skip-permissions --model gemini-4-neon-low --settings '{"trustedWorkspaces":["<repo>"]}' --prompt-interactive 'Reply only with the word READY.'` first showed a `Choose your color scheme:` picker (terminal, light, solarized light, colorblind-friendly light, dark, solarized dark, colorblind-friendly dark, tokyo night; `[Next]`), and after Enter a data-collection consent screen (`[x] Yes, I agree to help improve Antigravity CLI by allowing Google to collect and use my Interactions data ...` with `[Previous] [Done]`, Enter toggles).
The probe was stopped there without answering because that consent belongs to the captain's account.
The captain's home records `"onboardingComplete": true` in `~/.gemini/antigravity-cli/cache/onboarding.json`.
Workers launched under a home with unfinished onboarding park on these screens and fail the first-turn gate.
`agy -p 'Reply only OK.' --model gemini-4-neon-low --output-format json` with an empty HOME still authenticated (status SUCCESS).
A first launch also showed a dismissible announcement banner (`Introducing Gemini 4 Neon ... esc to dismiss`) that does not block the prompt.

Lifecycle feed: with `--settings '{"title":{"command":"<logger>"}}'`, agy ran the command on every state change with session-state JSON on stdin.
Counted `agent_state` values per run:

```text
one-shot turn:            authenticating, idle x2, working x14, idle
typed second turn:        idle x2, working x15, idle x2
Escape during sleep 45:   idle x2, working x6, idle x2   (sleep process gone)
backgrounded sleep 40:    authenticating, idle x4, working x8, working+task_count=1 x2, idle+task_count=1 x2, working x2, idle
```

The idle values before the first `working` precede the launch prompt's turn, and the `idle` with `task_count=1` is agy waiting on its own background command, after which it resumed the agent and printed the reply without any input.

The supervised ship trial ran in Herdr lab session `fm-lab-fm-agy-harness-a-2309114-31595` with `FM_STATE_OVERRIDE=/tmp/agy-trial/state`, `FM_DATA_OVERRIDE=/tmp/agy-trial/data`, and `FM_CONFIG_OVERRIDE=/tmp/agy-trial/config`.
The scratch `config/backend` contained `herdr`, and `HERDR_SESSION` was set to that lab session.

```sh
bin/fm-spawn.sh agyship1 /tmp/agy-trial/agyproj --mode no-mistakes --yolo off --harness agy --model gemini-4-neon --effort medium
bin/fm-send.sh agyship1 'Additional requirement: also create NOTES.md containing exactly the single line `steer received`, and include it in your commit (amend if you already committed). Then append `working: steer applied` to the status file.'
bin/fm-send.sh agyship1 /no-mistakes
# In the worker:
no-mistakes init && no-mistakes axi run --intent "Add a tiny greeting script to this throwaway project so a harness verification can watch a real worker: 1. Create hello.sh at the repository root: a POSIX sh script that prints 'hello, <name>' where <name> is its first argument, or 'hello, world' when no argument is given, and make it executable. 2. Create test_hello.sh at the repository root that runs ./hello.sh and ./hello.sh agy and exits non-zero unless the outputs are exactly 'hello, world' and 'hello, agy', make it executable, and run it. 3. Per a follow-up steering requirement, also create NOTES.md at the repository root containing exactly the single line 'steer received' and include it in the commit on branch fm/agyship1 with the message 'feat: add hello greeting script'."
bin/fm-send.sh agyship1 'New instruction (no status line needed): write a 1500-word essay about the history of lighthouses directly in your reply, not in a file.'
bin/fm-control.sh agyship1 interrupt
bin/fm-control.sh agyship1 exit
bin/fm-control.sh agyship1 relaunch --note 'Relaunch check: append `working: relaunch ok` to the status file and stop; do nothing else.'
bin/fm-spawn.sh agysm1 --harness agy --secondmate
bin/fm-teardown.sh agyship1 --force
```

1. spawn returned after the bridge recorded `state=busy source=agy-title event=agent-state-working`;
2. the worker appended `working: setup done` to its status file from the worktree;
3. `fm-send.sh <id> '<new requirement>'` during the turn rang the doorbell, which agy queued (`Press up to edit queued messages`) and ran as a new user turn, and the worker moved `001.msg` to `handled/`, appended `working: steer applied`, and committed the extra file;
4. the busy record advanced busy, idle, busy, idle, and the generation-bound `turn-ended.<spawn_gen>` marker appeared;
5. `fm-send.sh <id> /no-mistakes` submitted through the typed plane, agy loaded the user-level `no-mistakes` skill, ran the combined command above as a background task, and resumed when the run parked;
6. run `01M8TRCNYW0ZB5TXTEK9W6Z9ZA` stopped at `review` with `awaiting_approval` and one ask-user finding (`greeting-test-exact-output`), and the worker appended a `needs-decision:` status without answering the gate;
7. `fm-control.sh <id> interrupt` during a long generation printed `interrupt-delivered <id> harness=agy backend=herdr verified=agent-alive cancel=unconfirmed`, the pane showed `Interrupted · What should Antigravity CLI do instead?`, and the bridge recorded `idle agy-title`;
8. `fm-control.sh <id> exit` printed `stopped ...`, agy printed `agy --conversation=<id>`, and that id matched the bridge's retained conversation pointer;
9. resuming conversation `TRIAL-RESUME` and asking for the earlier commit message returned that message;
10. `fm-control.sh <id> relaunch --note '...'` printed `relaunched <id> harness=agy from=agy ...`, rewrote the settings with the new busy generation, and the fresh worker appended the note's status line;
11. `fm-spawn.sh <id> --harness agy --secondmate` refused with `harness=agy is verified for crewmates and scouts only; secondmate support is permanently refused`.

The accepted evidence for primary refusal is portable only: a copy of Bash named `agy` exercises the innermost-ancestry check in `fm-harness.sh`, the spawn refusal in `fm-spawn.sh`, the session-lock refusal in `fm-lock.sh`, and its startup caller `fm-session-start.sh`.
The live trial did not start a Firstmate primary inside agy.
The supervised trial exercised the secondmate refusal.
In the lab, `ps -o comm=` reported `agy`, and Herdr process-info reported the name `agy` and argv[0] `/home/dnth/.local/bin/agy`.
Firstmate accepts this narrower verification record. The tmux classifier's `agy` → `alive` branch and the literal `swarm` delegation stem were not observed live against the installed agy version.
The current Herdr composer frame reader and typed-command precheck have portable fixture coverage only.
The live Herdr steer and `/no-mistakes` send predate both checks.

The same named Herdr lab session also ran this raw launch using exact-worktree trust in the settings argument:

```sh
agy --dangerously-skip-permissions --model gemini-4-neon --effort low --settings "$exact_worktree_settings" -i read-and-follow-exactly-the-brief-file:/tmp/agy-trial/data/agyraw3/brief.md
```

The worker read the brief outside the worktree, appended `working: raw trial cwd=/home/dnth/.treehouse/agyproj-f3772d/1/agyproj`, and replied `RAW-TRIAL-DONE`.
That probe established that agy can follow a first-turn file pointer.
Managed launches now pass an encoded pointer to the mode-0600 `state/<id>.agy-brief.md` copy.
The portable launch regression checks the current pointer format and confirms the brief body stays out of argv.

The run was cancelled afterwards with `no-mistakes axi abort`.

In scratch directory X, `agy -p 'Remember the codeword ZEBRA-SEVEN for later. Reply only OK.' --model gemini-4-neon-low --output-format json` returned `OK` in conversation `CONTINUE-X`.
In X, `agy -c -p 'What codeword did I ask you to remember? Reply only the codeword.' --model gemini-4-neon-low --output-format json` returned `ZEBRA-SEVEN` in the same conversation (`CONTINUE-X`).
In a different directory Y, the same `-c` probe asking for the codeword or `NONE` returned `NONE` in new conversation `CONTINUE-Y`.
`--continue` (`-c`) resumes only the current directory's most recent conversation.
In the interactive trial, `fm-control.sh agyship1 exit` printed `agy --conversation=TRIAL-RESUME`.
The interactive resume returned `feat: add hello greeting script`, the earlier commit message.
The printed ID and the matching generation-specific conversation pointer identify that exact transcript.
For a manual transcript check, set `conversation_id` to the printed or saved ID and run from the trial worktree:

```sh
agy --conversation="$conversation_id" --model gemini-4-neon --effort low --prompt-interactive 'Resume check: reply with only the exact commit message you used earlier in this conversation.'
```

Do not reuse the task's settings file for a manual resume, because it can route callbacks to the current worker's generation.
For supervised recovery, `fm-control.sh <id> relaunch` starts a fresh conversation with a new busy generation and the recovery note.

The trial's background run predates the bridge's background-task mapping, so that mapping rests on the backgrounded-sleep counts above and on the live guard, whose second turn runs `sleep 40` as an agy background task and fails if the record goes idle before agy's reply.
When the bridge supplies no first-turn proof, spawn records `agy never reported a started turn through its lifecycle bridge` and attempts to stop the endpoint, because the brief may already be running.
An unconfirmed stop preserves the task binding and session settings.

Deterministic coverage on the same date passed `bash tests/fm-agy-harness.test.sh`, the agy rows of `tests/fm-bootstrap.test.sh`, and the `swarm` rows of `tests/fm-subagent-pretool-check.test.sh`.

### agy swarm delegation probe

On 2026-12-02, agy auto-updated in the background from 1.5.21 at the supervised trial to 1.5.22 at this probe.
`agy --version` printed `1.5.22`, and `~/.gemini/antigravity-cli/updater/update_status.json` reported `Already on the latest version.`
Rerun the opt-in live guard after an agy update.
Herdr lab session `fm-lab-fm-agy-harness-a-3290634-17408` was provisioned and torn down through `/home/dnth/Desktop/firstmate/bin/fm-herdr-lab.sh` (teardown exit status 0).
The scratch repository carried this `.agents/hooks.json`:

```json
{"fm-probe":{"PreToolUse":[{"matcher":"*","hooks":[{"type":"command","command":"/tmp/agy-probe/pretool.sh"}]}]}}
```

`pretool.sh` logged `.toolCall.name` and denied names containing `swarm` or `subagent`.
The lab pane ran:

```sh
agy --dangerously-skip-permissions --model gemini-4-neon --effort low --settings '{"trustedWorkspaces":["/tmp/agy-probe/swarmrepo"]}' --prompt-interactive '/swarm Two workers each reply with one word: hello. Keep it minimal.'
```

The banner read `Antigravity CLI 1.5.22`.
The hook logged exactly:

```text
invoke_subagent
invoke_subagent
```

Agy reported `Both subagent delegation calls (invoke_subagent) were blocked by a pre-tool hook ... Unable to spawn the two workers.`
The existing delegation stems cover `invoke_subagent`.
The literal `swarm` stem rests on upstream vendor observations on agy 1.5.18 and 1.5.19 in `kunchenguid/firstmate#8838` and the local classification test in [`tests/fm-subagent-pretool-check.test.sh`](../../tests/fm-subagent-pretool-check.test.sh).
There is no version-matched local live trial of a tool named `swarm`.
