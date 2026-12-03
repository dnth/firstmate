---
name: colab-operator
description: >-
  Operate Google Colab GPU/TPU runtimes via the `colab` CLI. Use when asked to
  run workloads on Colab compute, provision or stop GPU/TPU sessions, execute
  Python/shell/notebooks on a remote Colab VM, sync files, check compute-unit
  usage, or export session history.
---

# Colab CLI Operator

**Modified by Firstmate.** See [LICENSE.md](./LICENSE.md) for licensing and attribution.

Operate Google Colab compute via the `colab` CLI (`google-colab-cli`, installed via `uv tool install google-colab-cli`).

## Mental model
- **Session = live Jupyter kernel on a billable VM.** `colab new` allocates a VM; `colab stop` releases it. Sessions stay alive while active and burn compute units until stopped.
- **Kernel state persists across `colab exec` calls** in the same session: imports, variables, and functions survive between invocations. Reset state with `colab restart-kernel -s <name>` or `colab stop -s <name>`.
- **Working directory is `/content`.** Every `exec`/`run`/`ssh` starts there; prefer absolute paths (`/content/...`) for remote file operations.
- **Fire-and-forget commands:** each `colab` invocation authenticates, performs one action, and exits.

## Authentication & Environment
- Default auth is `--auth=oauth2` (cached in the OS keyring).
  Pass `--auth=adc` before the subcommand if using Application Default Credentials (`gcloud auth application-default login` with scopes `openid`, `cloud-platform`, `userinfo.email`, `colaboratory`).
- Choose a distinct `--config` session-state file for each account before allocating or inspecting runtimes, even when switching accounts sequentially.
  Use the same account and repeat its global `--auth` and `--config` options before the subcommand on every call for a job, including diagnosis, export, and cleanup.
- `colab` writes logs and session state to `~/.config/colab-cli/` and makes outbound HTTPS requests.
- Use `colab whoami` to confirm the active identity and inspect scopes for 401/403 errors.
  `colab auth` injects VM-side GCP credentials into a running kernel for services such as GCS and BigQuery.
- Pass only non-secret configuration through `--env` or as arguments to a `colab run` script.
  Their values are recorded in execution history and can appear in `colab log -o` exports.
  For protected inputs, use a persistent session with `colab auth` for GCP credentials or upload a file using directories with restricted permissions locally and on the VM.
  Read protected values from the file without printing them.

## Workflow

Use a fresh `-s <name>` made of ASCII letters, digits, hyphens, and underscores for every allocation with `new` or `run`, including replacements and jobs using separate `--config` files.
In v0.8.0, a reused name can overwrite a live handle in the same config and mix history across configs.
Both `new` and `run` reject unsupported `--gpu` or `--tpu` values before allocation.
If the backend rejects a supported accelerator with HTTP 400, try another allowed accelerator or omit the accelerator flag for CPU.

### 1. Ephemeral one-shot jobs (preferred for self-contained scripts)
```bash
colab run -s <name> --gpu L4 script.py [args...]
```
- Attempts teardown after the script succeeds or fails unless `--keep` retains the VM for a later explicit stop.
  Follow the cleanup checks below in either case when the job is finished.
- Propagates exit codes and separates streams (`[colab]` status goes to `stderr`, script output to `stdout`).
- Validates that the local script path exists before allocating a VM.

### 2. Persistent sessions (iterative work)
- **Create:** `colab new -s <name> [--gpu T4|L4|G4|A100|H100 | --tpu v5e1|v6e1]`
- **Execute local Python or notebook:**
  - `colab exec -s <name> -f script.py` (reads local file and runs on kernel; no upload needed).
  - `colab exec -s <name> -f nb.ipynb` (executes cells and writes `<basename>_output.ipynb` locally).
  - `echo "import torch; print(torch.cuda.is_available())" | colab exec -s <name>`
  - Save plot/image outputs with `--output-image <path>`.
  - In v0.8.0, `exec` can exit zero after a kernel error.
    Inspect output for errors, including each code cell's output in the saved notebook, and verify the expected result or artifact before reporting success.
  - For a `%%bash` cell, put the magic on the first line and omit `--env`, which prepends Python code.
- **Install packages:** `colab install -s <name> pkg1 pkg2` or `colab install -s <name> -r requirements.txt` (uses `uv pip install --system`, falling back to `pip`).
  Check the installer output for successful completion or verify the required imports in the kernel before relying on the installation.
- **Sync files:** `colab upload -s <name> <local> <remote>`, `colab download -s <name> <remote> <local>`, `colab ls -s <name> [path]`, `colab rm -s <name> <remote>`.
- **One-shot shell commands:**
  - Preferred: `colab ssh -s <name> -- '<cmd>'` (runs in `/content`, exits with command status; add `</dev/null` when running from a terminal tool). Pass untrusted arguments as separate argv tokens after `--`.
  - Fallback when SSH is unavailable or hits the 429 concurrent-connection limit: use `colab exec -s <name>` with Python `subprocess.run([...], check=True)` and non-interactive command flags.
    Pass non-secret values through `--env NAME=VALUE`, use `os.environ["NAME"]` as a separate argument in the Python argv list, and verify the result as for other `exec` calls.
- **Interactive commands are human-only:** `colab repl`, bare `colab ssh -s <name>`, `colab auth`, and `colab drivemount` require a TTY and will hang if invoked non-interactively.
  Have the human operator verify that `auth` grants the intended access and that `drivemount` makes the expected files available.

### 3. Inspect, export & clean up
- `colab usage` — compute-unit balance, burn rate, and active assignments.
- `colab sessions` — list active server-side runtimes and prune stale local entries.
  Rely on the list only after a successful authenticated call under the intended account.
  Check both output streams for authentication errors, which in v0.8.0 can accompany an empty list and exit zero.
- `colab status -s <name>` — hardware, IDLE/BUSY state, and last execution.
- `colab log -s <name> [-n 20]` — inspect recent structured events; `-o summary.ipynb` (or `.md`/`.txt`/`.jsonl`) exports session history.
  Keep exports in a private directory and delete them when finished.
- `colab url -s <name>` — print a browser URL attached to the existing CLI runtime.
- `colab stop -s <name>` — **always stop persistent sessions and sessions retained with `--keep` when finished** to avoid burning compute units.
- Confirm the runtime endpoint is absent from a successful authenticated `colab sessions` listing after `stop` or after `run` without `--keep`.
  In v0.8.0, `run` can print “Session terminated” and remove the local name even if release fails.
  Look up the endpoint in the `session_created` event in `~/.config/colab-cli/history/<name>.jsonl` and check for it even under `?` in the listing.
  If `new` or `run` failed after allocation and history is missing, find the saved name and endpoint in the authenticated listing, then stop by that name and check the endpoint again.
  If the endpoint remains and the local handle is gone, terminate that runtime in Colab's session manager and recheck with the same authenticated listing.

## Isolation & Recovery
- **Parallel runs:** use a separate `--config` session-state file per job within the account for further isolation.
- **Missing VM (404 / "Session not found"):** confirm its endpoint is absent from a successful authenticated listing before recreating with a fresh name.
- **Wedged kernel / timeout:** run `colab restart-kernel -s <name>` to keep the VM, or stop it, verify release, and create a session with a fresh name.
- Run `colab help <cmd>` for full flags on any subcommand.
