#!/usr/bin/env bash
# Opt-in real OMP proof that fm-primary-omp.ts refuses a supervisor's `wait` on
# background commands; localhost only, no credentials.
set -u
if [ "${FM_OMP_WAIT_REFUSAL_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_OMP_WAIT_REFUSAL_LIVE_E2E=1 to verify the real OMP wait refusal"
  exit 0
fi
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v bun >/dev/null 2>&1 || fail "bun not found"
command -v tmux >/dev/null 2>&1 || fail "tmux not found"
OMP_BIN=$("$ROOT/bin/fm-omp-capabilities.sh" --print-binary) || fail "OMP capability check failed"
OMP_VERSION=$("$OMP_BIN" --version) || fail "OMP version check failed"
LAB=$(fm_test_tmproot fm-omp-wait-refusal-live)
printf '%s\n' "$OMP_VERSION"

probe() {  # <role>
  local home="$LAB/$1"
  mkdir -p "$home/agent" "$home/state" "$home/config" "$home/data"
  cp -R "$ROOT/bin" "$ROOT/.omp" "$ROOT/AGENTS.md" "$home/"
  git -C "$home" init -q -b main
  printf 'wait-probe\n' > "$home/.fm-secondmate-home"
  # Firstmate denies its supervisor OMP's own subagents, and the owed-answer case
  # needs one, so only this disposable copy lets the delegation through.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$home/bin/fm-subagent-pretool-check.sh"
  FM_OMP_PROBE_HOME="$home" FM_OMP_PROBE_BIN="$OMP_BIN" FM_OMP_PROBE_ROLE="$1" \
    bun "$ROOT/tests/fm-omp-wait-refusal-live.mjs"
}

probe supervisor > "$LAB/supervisor.log" 2>&1 & supervisor=$!
probe worker > "$LAB/worker.log" 2>&1 & worker=$!
status=0
wait "$supervisor" || status=1
wait "$worker" || status=1
cat "$LAB/supervisor.log" "$LAB/worker.log"
[ "$status" = 0 ] || fail "real OMP wait refusal failed on $OMP_VERSION"
