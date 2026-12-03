---
name: colab-operator
description: >-
  Operate Google Colab GPU/TPU runtimes via the `colab` CLI. Use when asked to
  run workloads on Colab compute, provision or stop GPU/TPU sessions, execute
  Python/shell/notebooks on a remote Colab VM, sync files, check compute-unit
  usage, or export session history.
---

# Colab CLI Operator

**Modified by Firstmate.** This distribution adds the provenance and license notices and no operational changes.
Adapted from [googlecolab/google-colab-cli at 5448102](https://github.com/googlecolab/google-colab-cli/blob/5448102f77f977ce64cfae71627943246831fc94/skills/colab-operator/SKILL.md).
See [LICENSE.md](./LICENSE.md) for licensing and attribution.

Operate Google Colab compute via the `colab` CLI (`google-colab-cli`, installed via `uv tool install google-colab-cli`).

## Mental model
- **Session = live Jupyter kernel on a billable VM.** `colab new` allocates a VM; `colab stop` releases it. Sessions stay alive while active and burn compute units until stopped.
- **Kernel state persists across `colab exec` calls** in the same session: imports, variables, and functions survive between invocations. Reset state with `colab restart-kernel -s <name>` or `colab stop -s <name>`.
- **Working directory is `/content`.** Every `exec`/`run`/`ssh` starts there; prefer absolute paths (`/content/...`) for remote file operations.
- **Fire-and-forget commands:** each `colab` invocation authenticates, performs one action, and exits.

## Authentication & Environment
- Default auth is `--auth=oauth2` (cached in OS keyring; verified via `colab usage` or `colab sessions`). Pass `--auth=adc` before the subcommand if using Application Default Credentials (`gcloud auth application-default login` with scopes `openid`, `cloud-platform`, `userinfo.email`, `colaboratory`).
- `colab` writes logs and session state to `~/.config/colab-cli/` and makes outbound HTTPS requests.
- For 401/403 CLI errors, run `colab whoami` to inspect active identity/scopes. `colab auth` is only for injecting VM-side GCP credentials into a running kernel (for in-VM GCS/BigQuery), not CLI auth.

## Workflow

### 1. Ephemeral one-shot jobs (preferred for self-contained scripts)
```bash
colab run --gpu L4 script.py [args...]
```
- Combines `new` + `exec` + `stop`, automatically tearing down the VM on exit or error (add `--keep` to retain the VM).
- Propagates exit codes and separates streams (`[colab]` status goes to `stderr`, script output to `stdout`).
- Validates that the local script path exists before allocating a VM.

### 2. Persistent sessions (iterative work)
- **Create:** `colab new -s <name> [--gpu T4|L4|G4|A100|H100 | --tpu v5e1|v6e1]`
  - Always pass `-s <name>` so later commands have a deterministic handle.
  - Gotcha: an unrecognized `--gpu` value silently falls back to `A100`. A `400` means that accelerator is unavailable/unentitled—fall back to `--gpu T4` or CPU (omit the flag).
- **Execute local Python or notebook:**
  - `colab exec -s <name> -f script.py` (reads local file and runs on kernel; no upload needed).
  - `colab exec -s <name> -f nb.ipynb` (executes cells and writes `<basename>_output.ipynb` locally).
  - `echo "import torch; print(torch.cuda.is_available())" | colab exec -s <name>`
  - Save plot/image outputs with `--output-image <path>`.
- **Install packages:** `colab install -s <name> pkg1 pkg2` or `colab install -s <name> -r requirements.txt` (uses `uv pip install --system`, falling back to `pip`).
- **Sync files:** `colab upload -s <name> <local> <remote>`, `colab download -s <name> <remote> <local>`, `colab ls -s <name> [path]`, `colab rm -s <name> <remote>`.
- **One-shot shell commands:**
  - Preferred: `colab ssh -s <name> -- '<cmd>'` (runs in `/content`, exits with command status; add `</dev/null` when running from a terminal tool). Pass untrusted arguments as separate argv tokens after `--`.
  - Fallback (when SSH is unavailable or hits 429 concurrent-connection limit): pipe IPython `!` or `%%bash` to `colab exec -s <name>` (use non-interactive flags like `apt-get -y`, and pass untrusted data via `--env NAME=VALUE` + Python `subprocess.run`).
- **Interactive commands are human-only:** `colab repl`, bare `colab ssh -s <name>`, `colab auth`, and `colab drivemount` require a TTY and will hang if invoked non-interactively.

### 3. Inspect, export & clean up
- `colab usage` — compute-unit balance, burn rate, and active assignments.
- `colab sessions` — list active server-side runtimes and prune stale local entries.
- `colab status -s <name>` — hardware, IDLE/BUSY state, and last execution.
- `colab log -s <name> [-n 20]` — inspect recent structured events; `-o summary.ipynb` (or `.md`/`.txt`/`.jsonl`) exports session history.
- `colab url -s <name>` — print a browser URL attached to the existing CLI runtime.
- `colab stop -s <name>` — **always stop sessions when finished** to avoid burning compute units.

## Isolation & Recovery
- **Parallel runs:** isolate session state with global `--config /tmp/<job>.json` before the subcommand.
- **Pruned VM (404 / "Session not found"):** `colab sessions` cleans up stale local state; recreate with `colab new -s <name>`.
- **Wedged kernel / timeout:** run `colab restart-kernel -s <name>` (keeps the VM) or `colab stop` then `colab new`.
- Run `colab help <cmd>` for full flags on any subcommand.
