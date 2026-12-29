#!/usr/bin/env bash
# OMP primary identity and native extension behavior tests.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-primary)
trap 'rm -rf "$TMP_ROOT"' EXIT
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

make_process_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
self_dir=$(cd "$(dirname "$0")" && pwd)
expected_bun=${FM_TEST_EXPECTED_BUN:-$self_dir/bun}
expected_omp=${FM_TEST_EXPECTED_OMP:-$self_dir/omp}
if [ -n "${FM_TEST_OWNER_PID:-}" ] && [ "$pid" = "$FM_TEST_OWNER_PID" ]; then
  case "$field" in
    comm=) printf '%s\n' bun ;;
    args=) printf '%s %s\n' "$expected_bun" "$expected_omp --model openai-codex/gpt-5.6-luna" ;;
    ppid=) printf '%s\n' 1 ;;
  esac
  exit 0
fi
omp_pid=${FM_TEST_OMP_PID:-2147483647}
if [ "$pid" = "$omp_pid" ]; then
  case "$field" in
    comm=) printf '%s\n' "${FM_TEST_OMP_COMM:-bun}" ;;
    args=)
      case "${FM_TEST_OMP_SHAPE:-exact}" in
        exact) printf '%s %s\n' "$expected_bun" "$expected_omp --model openai-codex/gpt-5.6-luna" ;;
        helper) printf '%s %s\n' "$expected_bun" "$self_dir/omp-helper --model test" ;;
        prefixed) printf '%s %s\n' "$expected_bun" "$self_dir/xomp --model test" ;;
        incidental) printf '%s %s\n' "$expected_bun" "$self_dir/tool.js --label omp" ;;
      esac
      ;;
    ppid=) printf '%s\n' 1 ;;
  esac
  exit 0
fi
case "$pid:$field" in
  500:comm=) printf '%s\n' "${FM_TEST_NESTED_COMM:-claude}" ;;
  500:args=) printf '%s\n' "${FM_TEST_NESTED_COMM:-claude} --resume" ;;
  500:ppid=) printf '%s\n' 2147483647 ;;
  *:comm=) printf '%s\n' bash ;;
  *:args=) printf '%s\n' 'bash -c firstmate-tool' ;;
  *:ppid=) printf '%s\n' "${FM_TEST_HARNESS_PARENT:-2147483647}" ;;
esac
SH
  chmod +x "$fakebin/ps"
  cat > "$fakebin/lsof" <<'SH'
#!/usr/bin/env bash
self_dir=$(cd "$(dirname "$0")" && pwd)
printf 'n%s\n' "${FM_TEST_EXPECTED_BUN:-$self_dir/bun}"
SH
  chmod +x "$fakebin/lsof"
  for name in bun omp omp-helper xomp tool.js; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$fakebin/$name"
    chmod +x "$fakebin/$name"
  done
  printf '%s\n' "$fakebin"
}

test_resolve_path_uses_node_when_readlink_f_is_unavailable() {
  local fixture fakebin expected resolved
  fixture="$TMP_ROOT/resolve-path"
  fakebin=$(fm_fakebin "$fixture")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/target"
  chmod +x "$fixture/target"
  ln -s "$fixture/target" "$fixture/link"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/readlink"
  chmod +x "$fakebin/readlink"
  expected=$(fm_test_realpath "$fixture/link")
  resolved=$(PATH="$fakebin:$(dirname "$(command -v node)"):$BASE_PATH" \
    bash -c '. "$0/bin/fm-omp-process-lib.sh"; fm_omp_process_resolve_path "$1"' \
      "$ROOT" "$fixture/link") || fail "Node realpath fallback did not resolve a symlink"
  [ "$resolved" = "$expected" ] \
    || fail "Node realpath fallback returned '$resolved', expected '$expected'"
  pass "OMP path resolution stays canonical when readlink -f is unavailable"
}

test_exact_bun_omp_primary_identity() {
  local fakebin got shape
  fakebin=$(make_process_fakebin "$TMP_ROOT/process")
  export FM_OMP_PROCESS_EXPECTED_BUN="$fakebin/bun"
  export FM_OMP_PROCESS_EXPECTED_BIN="$fakebin/omp"
  unset FM_OMP_BUN FM_OMP_BIN

  got=$(PATH="$fakebin:$BASE_PATH" bash -c \
    '. "$0/bin/fm-session-lock-lib.sh"; fm_harness_ancestry_pid' "$ROOT")
  [ "$got" = 2147483647 ] || fail "exact bun-launched OMP ancestry resolved '$got', expected 2147483647"
  PATH="$fakebin:$BASE_PATH" bash -c \
    '. "$0/bin/fm-session-lock-lib.sh"; kill() { return 0; }; fm_harness_pid_alive 2147483647' "$ROOT" \
    || fail "exact bun-launched OMP lock owner was rejected"

  got=$(PATH="$fakebin:$BASE_PATH" PI_CODING_AGENT=true CLAUDECODE=1 "$ROOT/bin/fm-harness.sh")
  [ "$got" = omp ] || fail "exact OMP ancestry did not outrank inherited foreign markers: $got"

  got=$(PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp bash -c \
    '. "$0/bin/fm-session-lock-lib.sh"; fm_harness_ancestry_pid' "$ROOT")
  [ "$got" = 2147483647 ] || fail "OMP process-title comm with exact Bun argv resolved '$got', expected 2147483647"
  PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp bash -c \
    '. "$0/bin/fm-session-lock-lib.sh"; kill() { return 0; }; fm_harness_pid_alive 2147483647' "$ROOT" \
    || fail "OMP process-title comm with exact Bun argv was rejected"

  for shape in helper prefixed incidental; do
    if PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_SHAPE="$shape" bash -c \
      '. "$0/bin/fm-session-lock-lib.sh"; kill() { return 0; }; fm_harness_pid_alive 2147483647' "$ROOT"; then
      fail "inexact bun OMP shape was accepted: $shape"
    fi
    got=$(PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_SHAPE="$shape" \
      PI_CODING_AGENT=true CLAUDECODE=1 "$ROOT/bin/fm-harness.sh")
    [ "$got" != omp ] || fail "inexact OMP ancestry was classified as OMP: $shape"
    if PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp FM_TEST_OMP_SHAPE="$shape" bash -c \
      '. "$0/bin/fm-session-lock-lib.sh"; kill() { return 0; }; fm_harness_pid_alive 2147483647' "$ROOT"; then
      fail "OMP process-title comm bypassed the Bun argv boundary: $shape"
    fi
  done
  unset FM_OMP_PROCESS_EXPECTED_BUN FM_OMP_PROCESS_EXPECTED_BIN
  pass "OMP primary identity requires launch-bound Bun and OMP realpaths plus the exact argv boundary"
}

test_standalone_omp_primary_identity() {
  local fakebin got
  fakebin=$(make_process_fakebin "$TMP_ROOT/standalone-process")
  export FM_OMP_PROCESS_EXPECTED_BUN="$fakebin/omp"
  export FM_OMP_PROCESS_EXPECTED_BIN="$fakebin/omp"

  got=$(PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp FM_TEST_EXPECTED_BUN="$fakebin/omp" \
    bash -c '. "$0/bin/fm-session-lock-lib.sh"; fm_harness_ancestry_pid' "$ROOT")
  [ "$got" = 2147483647 ] || fail "standalone OMP ancestry resolved '$got', expected 2147483647"
  PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp FM_TEST_EXPECTED_BUN="$fakebin/omp" \
    bash -c '. "$0/bin/fm-session-lock-lib.sh"; kill() { return 0; }; fm_harness_pid_alive 2147483647' "$ROOT" \
    || fail "standalone OMP lock owner was rejected"

  if PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp FM_TEST_EXPECTED_BUN="$fakebin/xomp" \
    bash -c '. "$0/bin/fm-session-lock-lib.sh"; kill() { return 0; }; fm_harness_pid_alive 2147483647' "$ROOT"; then
    fail "standalone OMP accepted a PID running a different executable"
  fi
  if PATH="$fakebin:$BASE_PATH" FM_TEST_OMP_COMM=omp FM_TEST_EXPECTED_BUN="$fakebin/omp" \
    bash -c '. "$0/bin/fm-omp-process-lib.sh"; fm_omp_process_matches omp "omp --model test"' "$ROOT"; then
    fail "standalone OMP identity was accepted without a PID"
  fi

  unset FM_OMP_PROCESS_EXPECTED_BUN FM_OMP_PROCESS_EXPECTED_BIN
  pass "standalone OMP identity requires the launch-bound PID executable"
}

test_nested_foreign_harness_keeps_its_own_identity() {
  local fakebin got
  fakebin=$(make_process_fakebin "$TMP_ROOT/nested")
  export FM_OMP_PROCESS_EXPECTED_BUN="$fakebin/bun"
  export FM_OMP_PROCESS_EXPECTED_BIN="$fakebin/omp"

  got=$(PATH="$fakebin:$BASE_PATH" FM_TEST_HARNESS_PARENT=500 \
    env -u PI_CODING_AGENT -u GROK_AGENT CLAUDECODE=1 "$ROOT/bin/fm-harness.sh")
  [ "$got" = claude ] \
    || fail "claude nested inside an OMP tree resolved '$got', expected claude"

  got=$(PATH="$fakebin:$BASE_PATH" FM_TEST_HARNESS_PARENT=500 FM_TEST_NESTED_COMM=codex \
    env -u PI_CODING_AGENT -u CLAUDECODE -u GROK_AGENT "$ROOT/bin/fm-harness.sh")
  [ "$got" = codex ] \
    || fail "markerless codex nested inside an OMP tree resolved '$got', expected codex"

  got=$(PATH="$fakebin:$BASE_PATH" \
    env -u PI_CODING_AGENT -u CLAUDECODE -u GROK_AGENT "$ROOT/bin/fm-harness.sh")
  [ "$got" = omp ] || fail "direct OMP ancestry resolved '$got', expected omp"

  unset FM_OMP_PROCESS_EXPECTED_BUN FM_OMP_PROCESS_EXPECTED_BIN
  got=$(PATH="$fakebin:$BASE_PATH" FM_STATE_OVERRIDE="$TMP_ROOT/nested/no-state" \
    env -u FM_OMP_HARNESS -u FM_OMP_BUN -u FM_OMP_BIN \
      -u FM_OMP_PROCESS_EXPECTED_BUN -u FM_OMP_PROCESS_EXPECTED_BIN \
      -u PI_CODING_AGENT -u GROK_AGENT CLAUDECODE=1 "$ROOT/bin/fm-harness.sh")
  [ "$got" = claude ] \
    || fail "absent OMP identity evidence resolved '$got', expected claude"
  pass "exact-OMP ancestry stops at the innermost foreign harness ancestor"
}

test_primary_scope_requires_canonical_state() {
  local fixture external out
  fixture="$TMP_ROOT/fresh-primary-scope"
  external="$TMP_ROOT/external-state"
  mkdir -p "$fixture/bin" "$external"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  if FM_TEST_ROOT="$fixture" FM_TEST_STATE="$fixture/state" bash -c \
    '. "$0/bin/fm-primary-scope-lib.sh"; fm_primary_scope_matches "$FM_TEST_ROOT" "$FM_TEST_STATE"' "$ROOT"; then
    fail "generic primary scope admitted a checkout with absent canonical state"
  fi
  [ ! -e "$fixture/state" ] || fail "primary scope predicate created state instead of leaving creation to the extension core"
  if FM_TEST_ROOT="$fixture" FM_TEST_STATE="$external/missing" bash -c \
    '. "$0/bin/fm-primary-scope-lib.sh"; fm_primary_scope_matches "$FM_TEST_ROOT" "$FM_TEST_STATE"' "$ROOT"; then
    fail "primary scope accepted an absent state override outside the checkout"
  fi
  ln -s "$external" "$fixture/state"
  if FM_TEST_ROOT="$fixture" FM_TEST_STATE="$fixture/state" bash -c \
    '. "$0/bin/fm-primary-scope-lib.sh"; fm_primary_scope_matches "$FM_TEST_ROOT" "$FM_TEST_STATE"' "$ROOT"; then
    fail "primary scope accepted a symlinked canonical state path"
  fi
  rm "$fixture/state"
  mkdir -p "$fixture/.omp/extensions" "$fixture/state"
  printf 'marker-target-must-stay-unchanged\n' > "$external/marker-target"
  ln -s "$external/marker-target" "$fixture/state/.omp-primary-extension-loaded"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  mkdir -p "$fixture/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$fixture/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$fixture/bin/fm-gate-refuse-lib.sh"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" node --input-type=module 2>&1 <<'JS'
import { lstatSync, readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
process.argv[1] = process.execPath;
let registrations = 0;
const api = {
  zod: { object: () => ({}) },
  on() { registrations += 1; },
  registerCommand() { registrations += 1; },
  registerTool() { registrations += 1; },
  sendUserMessage() {},
};
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?fresh=${Date.now()}`);
extension.default(api);
const marker = `${process.env.FM_STATE_OVERRIDE}/.omp-primary-extension-loaded`;
const lines = readFileSync(marker, "utf8").trim().split("\n");
if (registrations < 8) throw new Error(`fresh extension registered only ${registrations} lifecycle surfaces`);
if (lines.length !== 4 || lines[1] !== String(process.pid)) throw new Error(`fresh marker shape ${lines.join("|")}`);
if (!lstatSync(marker).isFile() || lstatSync(marker).isSymbolicLink()) throw new Error("primary marker remained a symlink");
if (readFileSync(`${process.env.FM_HOME}/../external-state/marker-target`, "utf8") !== "marker-target-must-stay-unchanged\n") {
  throw new Error("primary marker publication overwrote the symlink target");
}

console.log("fresh-lifecycle-ok");
JS
  ) || fail "fresh plain-checkout OMP primary lifecycle did not initialize: $out"
  assert_contains "$out" fresh-lifecycle-ok "fresh OMP lifecycle did not publish its four-line identity marker"
  pass "OMP fresh primary lifecycle creates canonical state and atomically replaces a marker symlink without following it"
}

test_primary_adapter_refuses_task_worker_env() {
  # A linked worktree that still carries a retired secondmate's
  # .fm-secondmate-home marker passes every path-level scope check; only the
  # fm-spawn launch-env identity (FM_TASK_ID) keeps an ordinary OMP task worker
  # from activating the primary integration.
  local base fixture out status=0
  base="$TMP_ROOT/worker-base"
  fixture="$TMP_ROOT/worker-marked-wt"
  fm_git_worktree "$base" "$fixture" fm/worker-marked-slot
  mkdir -p "$fixture/.omp/extensions" "$fixture/.omp/extensions/lib" "$fixture/bin" "$fixture/state"
  : > "$fixture/AGENTS.md"
  printf 'retired-mate\n' > "$fixture/.fm-secondmate-home"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$fixture/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$fixture/bin/fm-gate-refuse-lib.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    FM_TASK_ID=ordinary-task FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    FM_STATE_OVERRIDE="$fixture/state" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
import { existsSync } from "node:fs";
let registrations = 0;
const api = {
  zod: { object: () => ({}) },
  on() { registrations += 1; },
  registerCommand() { registrations += 1; },
  registerTool() { registrations += 1; },
  sendUserMessage() {},
};
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?fresh-worker=${Date.now()}`);
extension.default(api);
if (registrations !== 0) throw new Error(`task-worker env registered ${registrations} primary lifecycle surfaces`);
if (existsSync(`${process.env.FM_STATE_OVERRIDE}/.omp-primary-extension-loaded`)) {
  throw new Error("task-worker env published the primary loaded marker");
}
console.log("worker-env-inert");
JS
  ) || status=$?
  expect_code 0 "$status" "OMP adapter under a task-worker environment"
  assert_contains "$out" worker-env-inert "OMP adapter activated the primary integration under FM_TASK_ID"
  pass "OMP primary adapter stays inert for an fm-spawn task worker even in a marked worktree"
}

test_native_omp_fresh_checkout_nudges_once() {
  local fixture out status=0
  fixture="$TMP_ROOT/native-fresh"
  mkdir -p "$fixture/.omp/extensions" "$fixture/bin" "$fixture/config"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  mkdir -p "$fixture/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$fixture/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$fixture/bin/fm-gate-refuse-lib.sh"
  cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-sessionstart-nudge.sh" "$fixture/bin/fm-sessionstart-nudge.sh"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  chmod +x "$fixture/bin/"*.sh

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" \
    node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const handlers = new Map();
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendUserMessage() {},
};
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?fresh-native=${Date.now()}`);
extension.default(api);
const context = { sessionManager: { getSessionFile: () => "" } };
await handlers.get("session_start")({ type: "session_start" }, context);
const first = await handlers.get("before_agent_start")({ type: "before_agent_start" }, {});
const second = await handlers.get("before_agent_start")({ type: "before_agent_start" }, {});
if (first?.message?.customType !== "firstmate-sessionstart-nudge" || !first.message.content.includes("fm-session-start.sh")) {
  throw new Error(`fresh native OMP did not receive its startup instruction: ${JSON.stringify(first)}`);
}
if (second !== undefined) throw new Error("fresh native OMP repeated its startup instruction");
console.log("fresh-native-nudge-once");
JS
  ) || status=$?
  expect_code 0 "$status" "fresh native OMP startup"
  assert_contains "$out" fresh-native-nudge-once "fresh native OMP did not deliver exactly one startup instruction"
  pass "native OMP alone admits a fresh plain checkout and delivers one startup instruction"
}

test_native_identity_handles_virtual_entrypoint() {
  local out status=0
  out=$(CORE="$ROOT/bin/fm-primary-watch-core.ts" node --input-type=module 2>&1 <<'JS'
import { realpathSync } from "node:fs";
import { pathToFileURL } from "node:url";
const { ompNativeProcessIdentity } = await import(`${pathToFileURL(process.env.CORE).href}?identity=${Date.now()}`);
const original = process.argv[1];
try {
  process.argv[1] = process.env.CORE;
  const legacy = ompNativeProcessIdentity();
  if (legacy.bunPath !== realpathSync(process.execPath) || legacy.ompPath !== realpathSync(process.env.CORE)) {
    throw new Error(`physical OMP identity changed: ${JSON.stringify(legacy)}`);
  }
  process.argv[1] = "/$bunfs/root/packages/coding-agent/src/cli.js";
  const standalone = ompNativeProcessIdentity();
  if (standalone.bunPath !== realpathSync(process.execPath) || standalone.ompPath !== standalone.bunPath) {
    throw new Error(`standalone OMP identity was not executable-bound: ${JSON.stringify(standalone)}`);
  }
  process.argv[1] = "/firstmate-missing-legacy-omp-entrypoint";
  let missingRejected = false;
  try {
    ompNativeProcessIdentity();
  } catch {
    missingRejected = true;
  }
  if (!missingRejected) {
    throw new Error("missing physical OMP entrypoint was downgraded to standalone identity");
  }
  console.log("native-identity-shapes-ok");
} finally {
  process.argv[1] = original;
}
JS
  ) || status=$?
  expect_code 0 "$status" "OMP native process identity shapes"
  assert_contains "$out" native-identity-shapes-ok "OMP identity did not support both physical and virtual entrypoints"
  pass "OMP native identity supports physical Bun scripts and known compiled virtual entrypoints"
}

test_primary_marker_refuses_whitespace_identity() {
  local fixture entry out
  fixture="$TMP_ROOT/whitespace-primary"
  entry="$fixture/omp entry.ts"
  mkdir -p "$fixture/.omp/extensions" "$fixture/bin" "$fixture/state"
  cp "$ROOT/AGENTS.md" "$fixture/AGENTS.md"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  mkdir -p "$fixture/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$fixture/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$fixture/bin/fm-gate-refuse-lib.sh"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  : > "$entry"
  git init -q -b main "$fixture"
  set +e
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" OMP_ENTRY="$entry" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" \
    node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
process.argv[1] = process.env.OMP_ENTRY;
const api = {
  zod: { object: () => ({}) },
  on() {},
  registerCommand() {},
  registerTool() {},
  sendUserMessage() {},
};
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?space=${Date.now()}`);
extension.default(api);
JS
  )
  rc=$?
  # Restore the suite's own mode. Leaving errexit on here would make every later
  # test's command substitution abort the whole script silently instead of
  # reporting its own "not ok" line.
  set +e
  [ "$rc" -ne 0 ] || fail "OMP primary marker accepted a whitespace-bearing entrypoint"
  assert_contains "$out" 'OMP primary identity paths containing whitespace are unsupported' \
    "OMP primary whitespace refusal was not actionable"
  [ ! -e "$fixture/state/.omp-primary-extension-loaded" ] \
    || fail "OMP primary published a marker for a whitespace-bearing identity"
  pass "OMP primary refuses whitespace-bearing identity before marker publication"
}

test_native_primary_extension_contract() {
  local fixture inert out status
  fixture="$TMP_ROOT/extension"
  mkdir -p "$fixture/.omp/extensions" "$fixture/bin" "$fixture/home/state/secondmate.inbox" "$fixture/home/config"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  mkdir -p "$fixture/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  chmod +x "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  cat > "$fixture/bin/fm-gate-refuse-lib.sh" <<'SH'
fm_is_gate_agent() { [ "${FM_TEST_GATE_AGENT:-0}" = 1 ]; }
SH
  cat > "$fixture/bin/fm-primary-scope-lib.sh" <<'SH'
fm_primary_scope_matches() { [ "${FM_TEST_PRIMARY_SCOPE:-1}" = 1 ]; }
SH
  cat > "$fixture/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
kind=$2
content=$(cat)
printf 'encoded:%s:%s' "$kind" "$content"
SH
  cat > "$fixture/bin/fm-sessionstart-nudge.sh" <<'SH'
#!/usr/bin/env bash
[ -e "${FM_STATE_OVERRIDE:?}/.lock" ] || printf 'OMP_PRIMARY_STARTUP_NUDGE\n'
SH
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
[ ! -e "$state/watch-trigger-consumed" ] || : > "$state/watch-successor-ready"
while [ ! -e "$state/watch-ready" ]; do sleep 0.02; done
printf 'watcher: started pid=%s\n' "$$"
trap 'exit 0' TERM INT
if [ ! -e "$state/watch-trigger-consumed" ]; then
  while [ ! -e "$state/watch-trigger" ]; do sleep 0.02; done
  mv "$state/watch-trigger" "$state/watch-trigger-consumed"
  printf 'signal: omp-actionable\n'
  exit 0
fi
while :; do sleep 1; done
SH
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
payload=$(cat)
printf '%s\n' "$payload" >> "${FM_TEST_GUARD_PAYLOADS:?}"
printf 'guard says supervision is absent\n' >&2
exit 2
SH
  cat > "$fixture/bin/fm-subagent-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
[ "${2:-}" != task ] || { printf 'delegation denied\n' >&2; exit 2; }
exit 0
SH
  cat > "$fixture/bin/fm-cd-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in *'cd projects/'*) printf 'directory denied\n' >&2; exit 2 ;; esac
exit 0
SH
  cat > "$fixture/bin/fm-python-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in python3*|pip*|virtualenv*) printf 'python denied\n' >&2; exit 2 ;; esac
exit 0
SH
  cat > "$fixture/bin/fm-shell-guard-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in *'projects/web fetch'*) printf 'shell guard denied\n' >&2; exit 2 ;; esac
exit 0
SH
  cat > "$fixture/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in *fm-watch-arm.sh*) printf 'watcher arm denied\n' >&2; exit 2 ;; esac
exit 0
SH
  chmod +x "$fixture/bin/"*.sh

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FIXTURE="$fixture" \
    FM_HOME="$fixture/home" FM_ROOT_OVERRIDE="$fixture" \
    FM_STATE_OVERRIDE="$fixture/home/state" FM_CONFIG_OVERRIDE="$fixture/home/config" \
    FM_TEST_GUARD_PAYLOADS="$fixture/guard-payloads" FM_OMP_ARM_READY_TIMEOUT_MS=500 \
    FM_OMP_SESSION_POINTER="$fixture/home/state/.omp-session" \
    FM_OMP_TASK_INBOX_DIR="$fixture/home/state/secondmate.inbox" \
    FM_OMP_TASK_DOORBELL_READY="$fixture/home/state/secondmate.omp-doorbell-ready" \
    FM_OMP_TASK_TURN_STARTED="$fixture/home/state/secondmate.omp-started" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
const commands = new Map();
const tools = new Map();
const customMessages = [];
const watcherMessages = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand(name, value) { commands.set(name, value); },
  registerTool(value) { tools.set(value.name, value); },
  sendMessage(message, options) { watcherMessages.push({ message, options }); },
  sendUserMessage(content, options) { customMessages.push({ content, options }); },
};
async function waitForWatchCount(expected, label) {
  const file = `${process.env.FM_STATE_OVERRIDE}/watch-count`;
  for (let i = 0; i < 100; i += 1) {
    if (existsSync(file) && Number(readFileSync(file, "utf8").trim()) === expected) return;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  throw new Error(`timeout waiting for ${label}`);
}
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?test=${Date.now()}`);
await extension.default(api);
for (const required of ["session_start", "turn_start", "session_switch", "before_agent_start", "session_stop", "tool_call", "session_shutdown"]) {
  if (!handlers.has(required)) throw new Error(`missing OMP native handler ${required}`);
}
if (!commands.has("fm-watch-arm-omp") || !tools.has("fm_watch_arm_omp")) {
  throw new Error("OMP watcher arm command/tool was not registered");
}

const marker = `${process.env.FM_STATE_OVERRIDE}/.omp-primary-extension-loaded`;
let markerLines = readFileSync(marker, "utf8").trim().split("\n");
if (markerLines.length !== 4 || markerLines[1] !== String(process.pid)) {
  throw new Error(`invalid OMP primary marker ${markerLines.join("|")}`);
}
const extensionContext = { sessionManager: { getSessionFile: () => `${process.env.FIXTURE}/omp-session.jsonl` } };
const primaryRequest = `${process.env.FM_OMP_TASK_DOORBELL_READY}.requests/primary.pending`;
mkdirSync(`${process.env.FM_OMP_TASK_DOORBELL_READY}.requests`, { recursive: true });
writeFileSync(primaryRequest, `Firstmate instruction waiting: list ${process.env.FM_OMP_TASK_INBOX_DIR}/*.msg and, in numeric order, read and act on each, then mv each handled file to ${process.env.FM_OMP_TASK_INBOX_DIR}/handled/.`);
if (existsSync(process.env.FM_OMP_TASK_DOORBELL_READY)) {
  throw new Error("OMP primary doorbell published readiness before session initialization");
}
await handlers.get("session_start")({ type: "session_start" }, extensionContext);
if (readFileSync(process.env.FM_OMP_SESSION_POINTER, "utf8").trim() !== `${process.env.FIXTURE}/omp-session.jsonl`) {
  throw new Error("OMP primary integration did not publish the exact secondmate session pointer");
}
if (readFileSync(process.env.FM_OMP_TASK_DOORBELL_READY, "utf8") !== `${process.pid}\n`) {
  throw new Error("OMP primary integration did not publish secondmate doorbell readiness at session start");
}
// Exercise both the signal and filesystem drain triggers during startup.
writeFileSync(primaryRequest, readFileSync(primaryRequest, "utf8"));
process.emit("SIGUSR2");
await new Promise((resolve) => setTimeout(resolve, 200));
if (watcherMessages.length !== 0 || !existsSync(primaryRequest)) {
  throw new Error("OMP primary doorbell steered a pending request before the first turn_start");
}
await handlers.get("turn_start")({ type: "turn_start" }, extensionContext);
if (readFileSync(process.env.FM_OMP_TASK_TURN_STARTED, "utf8") !== `${process.pid}\n`) {
  throw new Error("OMP primary integration did not publish the task-bound turn-start marker");
}
if (existsSync(`${process.env.FM_STATE_OVERRIDE}/watch-count`)) {
  throw new Error("OMP turn_start armed the watcher before this session owned the lock");
}
if (
  watcherMessages.length !== 1 ||
  watcherMessages[0].message.customType !== "firstmate-task-inbox-doorbell" ||
  watcherMessages[0].options?.deliverAs !== "steer" ||
  watcherMessages[0].options?.triggerTurn !== true ||
  !existsSync(`${primaryRequest}.delivered`)
) {
  throw new Error(`OMP primary secondmate doorbell was not acknowledged exactly once: ${JSON.stringify(watcherMessages)}`);
}
process.emit("SIGUSR2");
if (watcherMessages.length !== 1) throw new Error("OMP primary doorbell re-delivered the settled startup request");
watcherMessages.length = 0;
const startup = await handlers.get("before_agent_start")({ type: "before_agent_start" }, {});
if (startup?.message?.customType !== "firstmate-sessionstart-nudge" || startup.message.content !== "OMP_PRIMARY_STARTUP_NUDGE" || startup.message.attribution !== "agent") {
  throw new Error(`startup nudge was not bound to the first provider turn: ${JSON.stringify(startup)}`);
}
if (await handlers.get("before_agent_start")({ type: "before_agent_start" }, {}) !== undefined) {
  throw new Error("startup nudge repeated within one OMP session");
}
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/.lock`, `${process.pid}\n`);
// A turn that starts while this session owns the lock but no arm child is live
// re-asserts the watcher cycle at once rather than riding the whole turn
// unsupervised. The re-arm is idempotent: a second turn_start while that arm
// child is still live must not create a second cycle.
await handlers.get("turn_start")({ type: "turn_start" }, extensionContext);
await waitForWatchCount(1, "OMP turn_start watcher re-arm with no live arm child");
await handlers.get("turn_start")({ type: "turn_start" }, extensionContext);
await new Promise((resolve) => setTimeout(resolve, 80));
if (Number(readFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-count`, "utf8").trim()) !== 1) {
  throw new Error("a second OMP turn_start created a second watcher cycle");
}
// A native switch re-arms the watcher at once, and OMP starts its first wake as
// an agent-initiated turn that never emits before_agent_start. The replacement
// nudge therefore has to land in the replacement session context at switch time,
// through sendMessage, and nothing may stay staged for a later before_agent_start.
const switchNudges = () => watcherMessages.filter((entry) => entry.message.customType === "firstmate-sessionstart-nudge");
async function expectSwitchNudge(label, expectedTotal) {
  const nudges = switchNudges();
  if (nudges.length !== expectedTotal) {
    throw new Error(`${label} did not append exactly one startup instruction (${nudges.length} total): ${JSON.stringify(nudges)}`);
  }
  const latest = nudges[nudges.length - 1];
  if (
    latest.message.content !== "encoded:session-start:Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions." ||
    latest.message.attribution !== "agent" ||
    latest.message.display !== false ||
    latest.options?.deliverAs !== "nextTurn" ||
    latest.options?.triggerTurn !== undefined
  ) {
    throw new Error(`${label} startup instruction was not appended as hidden agent context without a turn: ${JSON.stringify(latest)}`);
  }
  for (const attempt of [1, 2]) {
    if (await handlers.get("before_agent_start")({ type: "before_agent_start" }, {}) !== undefined) {
      throw new Error(`${label} staged its startup instruction for before_agent_start too (attempt ${attempt})`);
    }
  }
}
await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, extensionContext);
await waitForWatchCount(2, "in-process OMP /new automatic watcher arm");
await expectSwitchNudge("in-process OMP /new", 1);
// Regression: a second /new with no before_agent_start in between must still
// deliver its own nudge because the replacement turn was agent-initiated.
await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, extensionContext);
await waitForWatchCount(3, "in-process OMP second /new automatic watcher arm");
await expectSwitchNudge("in-process OMP second /new", 2);
await handlers.get("session_switch")({ type: "session_switch", reason: "resume" }, extensionContext);
await waitForWatchCount(4, "in-process OMP /resume automatic watcher arm");
await expectSwitchNudge("in-process OMP /resume", 3);
await handlers.get("session_switch")({ type: "session_switch", reason: "fork" }, extensionContext);
await waitForWatchCount(5, "in-process OMP /fork automatic watcher arm");
if (switchNudges().length !== 3 || await handlers.get("before_agent_start")({ type: "before_agent_start" }, {}) !== undefined) {
  throw new Error("in-process OMP /fork delivered a startup instruction while this session still holds the lock");
}
watcherMessages.length = 0;

const signal = new AbortController().signal;
const stop = await handlers.get("session_stop")({
  type: "session_stop",
  messages: [],
  turn_id: 1,
  session_id: "omp-session",
  stop_hook_active: false,
  signal,
});
if (stop?.continue !== true || !stop.additionalContext.includes("encoded:turn-end-guard:TURN WOULD END BLIND")) {
  throw new Error(`OMP session_stop did not request one guarded continuation: ${JSON.stringify(stop)}`);
}
const bounded = await handlers.get("session_stop")({
  type: "session_stop",
  messages: [],
  turn_id: 2,
  session_id: "omp-session",
  stop_hook_active: true,
  signal,
});
if (bounded !== undefined) throw new Error("OMP session_stop recursed after stop_hook_active");

const delegation = await handlers.get("tool_call")({ type: "tool_call", toolName: "task", input: {} });
if (delegation?.block !== true || !delegation.reason.includes("delegation denied")) {
  throw new Error("OMP delegation-shaped tool was not blocked");
}
const directory = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "cd projects/demo" } });
if (directory?.block !== true || !directory.reason.includes("directory denied")) {
  throw new Error("OMP persistent directory change was not blocked");
}
const python = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "python3 script.py" } });
if (python?.block !== true || !python.reason.includes("python denied")) {
  throw new Error("OMP bare python command was not blocked");
}
const projectWrite = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "git -C projects/web fetch" } });
if (projectWrite?.block !== true || !projectWrite.reason.includes("shell guard denied")) {
  throw new Error("OMP project git write was not blocked");
}
const foregroundArm = await handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command: "bin/fm-watch-arm.sh" } });
if (foregroundArm?.block !== true || !foregroundArm.reason.includes("watcher arm denied")) {
  throw new Error("OMP foreground watcher arm was not blocked");
}

let toolSettled = false;
const toolPromise = tools.get("fm_watch_arm_omp").execute().then((result) => {
  toolSettled = true;
  return result;
});
await new Promise(resolve => setTimeout(resolve, 80));
if (toolSettled) throw new Error("OMP watcher tool reported success before watcher readiness");
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-ready`, "ready\n");
const toolResult = await toolPromise;
if (!toolResult.details.ok || !toolResult.content[0].text.includes("OMP extension")) {
  throw new Error(`OMP watcher tool did not route through the shared core: ${JSON.stringify(toolResult)}`);
}
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-trigger`, "go\n");
for (let i = 0; i < 100 && watcherMessages.length === 0; i += 1) {
  await new Promise(resolve => setTimeout(resolve, 20));
}
if (watcherMessages.length !== 1 || !watcherMessages[0].message.content.includes("signal: omp-actionable")) {
  throw new Error(`OMP actionable watcher close was not delivered once: ${JSON.stringify(watcherMessages)}`);
}
if (
  watcherMessages[0].message.customType !== "firstmate-watcher-wake" ||
  watcherMessages[0].options?.deliverAs !== "nextTurn" ||
  watcherMessages[0].options?.triggerTurn !== true
) {
  throw new Error(`OMP watcher notification did not use hidden next-turn delivery: ${JSON.stringify(watcherMessages[0])}`);
}
if (!existsSync(`${process.env.FM_STATE_OVERRIDE}/watch-successor-ready`)) {
  throw new Error("OMP actionable notification arrived before successor readiness");
}
// The successor arm child restored by the actionable close is the one live
// cycle; a turn_start arriving while it is still live must stay a no-op.
const restoredCount = Number(readFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-count`, "utf8").trim());
await handlers.get("turn_start")({ type: "turn_start" }, extensionContext);
await new Promise((resolve) => setTimeout(resolve, 80));
if (Number(readFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-count`, "utf8").trim()) !== restoredCount) {
  throw new Error("OMP turn_start created a second watcher cycle alongside the restored successor");
}
await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
await new Promise(resolve => setTimeout(resolve, 80));
console.log(JSON.stringify({ startupMessages: 3, guarded: true, tools: tools.size, watcherMessages: watcherMessages.length, customMessages: customMessages.length }));
JS
)
  status=$?
  expect_code 0 "$status" "OMP native primary extension contract: $out"
  assert_contains "$out" '"startupMessages":3' "OMP primary runtime result lost once-only startup delivery across start, new, and resume"
  assert_contains "$out" '"guarded":true' "OMP primary runtime result lost stop guard evidence"
  assert_contains "$out" '"watcherMessages":1' "OMP watcher wake was not delivered exactly once"

  local contended_fakebin contended
  contended_fakebin=$(make_process_fakebin "$TMP_ROOT/contended-process")
  cat > "$contended_fakebin/kill" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$contended_fakebin/kill"
  printf 'owner-marker\n' > "$fixture/home/state/.omp-primary-extension-loaded"
  contended=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    FM_HOME="$fixture/home" FM_ROOT_OVERRIDE="$fixture" \
    FM_STATE_OVERRIDE="$fixture/home/state" FM_CONFIG_OVERRIDE="$fixture/home/config" \
    FM_TEST_PROJECT_ROOT="$ROOT" PATH="$contended_fakebin:$PATH" node --input-type=module 2>&1 <<'JS'
import { readFileSync, realpathSync, writeFileSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";
const api = { zod: { object: () => ({}) }, on() {}, registerCommand() {}, registerTool() {} };
const expectedBun = realpathSync(process.execPath);
const expectedBin = realpathSync(process.env.EXTENSION);
const owner = spawn(process.execPath, ["-e", "setInterval(() => {}, 60000)"], { stdio: "ignore" });
if (!owner.pid) throw new Error("could not start a real lock-holder process");
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/.lock`, `${owner.pid}\n`);
try {
  process.argv[1] = process.env.EXTENSION;
  const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?contended=${Date.now()}`);
  extension.default(api);
if (process.env.FM_OMP_PROCESS_EXPECTED_BUN !== expectedBun || process.env.FM_OMP_PROCESS_EXPECTED_BIN !== expectedBin) {
  throw new Error(`native OMP did not publish its process identity: ${process.env.FM_OMP_PROCESS_EXPECTED_BUN}|${process.env.FM_OMP_PROCESS_EXPECTED_BIN}`);
}
if (readFileSync(`${process.env.FM_STATE_OVERRIDE}/.omp-primary-extension-loaded`, "utf8") !== "owner-marker\n") {
  throw new Error("contended OMP replaced the live owner's canonical marker");
}
  const childEnv = {
  ...process.env,
  FM_ROOT_OVERRIDE: process.env.FM_TEST_PROJECT_ROOT,
  FM_TEST_OWNER_PID: String(owner.pid),
  FM_TEST_OMP_PID: "970000",
  FM_TEST_EXPECTED_BUN: expectedBun,
  FM_TEST_EXPECTED_OMP: expectedBin,
  CLAUDECODE: "1",
  PI_CODING_AGENT: "true",
  FM_TEST_HARNESS_PARENT: "970000",
};
  const direct = spawnSync(`${process.env.FM_TEST_PROJECT_ROOT}/bin/fm-harness.sh`, { env: childEnv, encoding: "utf8" });
if (direct.stdout.trim() !== "omp") throw new Error(`contended direct OMP resolved ${direct.stdout.trim()}`);
  const inner = spawnSync(`${process.env.FM_TEST_PROJECT_ROOT}/bin/fm-harness.sh`, {
  env: { ...childEnv, FM_TEST_HARNESS_PARENT: "500" }, encoding: "utf8",
});
if (inner.stdout.trim() !== "claude") throw new Error(`nearer Claude ancestor resolved ${inner.stdout.trim()}`);
  const lock = spawnSync(`${process.env.FM_TEST_PROJECT_ROOT}/bin/fm-lock.sh`, { env: childEnv, encoding: "utf8" });
  if (lock.status !== 1 || !lock.stderr.includes("another live firstmate session holds the lock")) {
    throw new Error(`contended OMP lock result ${lock.status}: ${lock.stderr}`);
  }
  if (readFileSync(`${process.env.FM_STATE_OVERRIDE}/.lock`, "utf8") !== `${owner.pid}\n`) {
    throw new Error("contended OMP changed the live owner's lock");
  }
  console.log("contended-native-identity-ok");
} finally {
  owner.kill();
}
JS
  ) || status=$?
  expect_code 0 "$status" "contended native OMP identity"
  assert_contains "$contended" contended-native-identity-ok "contended OMP did not preserve exact identity, nearest harness precedence, and lock refusal"

  rm -f "$fixture/home/state/.omp-primary-extension-loaded"
  inert=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_TEST_PRIMARY_SCOPE=0 \
    FM_HOME="$fixture/home" FM_ROOT_OVERRIDE="$fixture" \
    FM_STATE_OVERRIDE="$fixture/home/state" FM_CONFIG_OVERRIDE="$fixture/home/config" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
let handlers = 0;
let tools = 0;
const api = {
  zod: { object: () => ({}) },
  on() { handlers += 1; },
  registerCommand() { tools += 1; },
  registerTool() { tools += 1; },
};
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?inert=${Date.now()}`);
extension.default(api);
if (handlers !== 0 || tools !== 0) throw new Error(`out-of-scope adapter registered handlers=${handlers} tools=${tools}`);
if (existsSync(`${process.env.FM_STATE_OVERRIDE}/.omp-primary-extension-loaded`)) {
  throw new Error("out-of-scope adapter published a primary loaded marker");
}
console.log("inert-scope-ok");
JS
)
  status=$?
  expect_code 0 "$status" "OMP native extension primary-scope guard"
  assert_contains "$inert" "inert-scope-ok" "OMP linked-task scope did not stay inert"

  inert=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_TEST_GATE_AGENT=1 \
    FM_HOME="$fixture/home" FM_ROOT_OVERRIDE="$fixture" \
    FM_STATE_OVERRIDE="$fixture/home/state" FM_CONFIG_OVERRIDE="$fixture/home/config" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
let registrations = 0;
const api = {
  zod: { object: () => ({}) },
  on() { registrations += 1; },
  registerCommand() { registrations += 1; },
  registerTool() { registrations += 1; },
};
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?gate=${Date.now()}`);
extension.default(api);
if (registrations !== 0) throw new Error(`gate-agent adapter registered ${registrations} surfaces`);
if (existsSync(`${process.env.FM_STATE_OVERRIDE}/.omp-primary-extension-loaded`)) {
  throw new Error("gate-agent adapter published a primary loaded marker");
}
console.log("inert-gate-ok");
JS
)
  status=$?
  expect_code 0 "$status" "OMP native extension gate-agent guard"
  assert_contains "$inert" "inert-gate-ok" "OMP gate-agent scope did not stay inert"
  pass "OMP primary extension binds secondmate doorbells after session readiness"
}

# A handling turn that begins with no live arm child used to ride the whole turn
# unsupervised: the beacon aged past FM_GUARD_GRACE and fm-guard.sh reported
# WATCHER DOWN on a session that was actively handling. turn_start now
# re-asserts the extension-owned cycle. This test drives the REAL arm script,
# watcher, and guard (only the arm entrypoint is wrapped, for a controllable
# outage): session_start arms one cycle, a simulated arm outage plus a dead
# watcher exhausts the continuity retries, the beacon goes stale and the guard
# fires, and the next turn_start restores exactly one cycle that keeps the
# beacon fresh through a turn lasting several grace windows - a >300s turn at
# production scale.
test_omp_turn_start_rearm_survives_long_turn() {
  local fixture state out status=0
  fixture="$TMP_ROOT/turn-start-long-turn"
  state="$fixture/state"
  mkdir -p "$fixture/bin" "$state" "$fixture/config" "$state/task.inbox" \
    "$fixture/.omp/extensions/lib"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  local f base
  for f in "$ROOT"/bin/*; do
    base=$(basename "$f")
    [ "$base" = fm-watch-arm.sh ] && continue
    ln -s "$f" "$fixture/bin/$base"
  done
  # The outage shim wraps the real arm script through a fixture-local link so
  # SCRIPT_DIR inside the real scripts resolves to this fixture's bin/ - the
  # watcher then records watcher-path under the fixture, matching the path the
  # extension's turn-end guard and the fm-guard.sh call below compare against.
  ln -s "$ROOT/bin/fm-watch-arm.sh" "$fixture/bin/fm-watch-arm-real.sh"
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
fm_state="${FM_STATE_OVERRIDE:-${FM_HOME:?}/state}"
printf 'arm-invoked %s\n' "$*" >> "$fm_state/arm-invocations"
if [ -f "$fm_state/.arm-fails" ]; then
  printf 'watcher: FAILED - fixture arm outage\n' >&2
  exit 1
fi
exec "$(dirname "$0")/fm-watch-arm-real.sh" "$@"
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  # One in-flight task keeps FM_SUP_NEEDED true so the guard watches this home.
  # Its window deliberately resolves nowhere: capture fails and the pane loop
  # skips it, so the real watcher stays quiet for the test's whole run.
  fm_write_meta "$state/fixturecrew.meta" \
    "window=fmtest-nonexistent:fakecrew" \
    "harness=omp" \
    "kind=ship"

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" \
    FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_OMP_TASK_INBOX_DIR="$state/task.inbox" \
    FM_OMP_TASK_DOORBELL_READY="$state/task.omp-doorbell-ready" \
    FM_OMP_TASK_TURN_STARTED="$state/task.omp-started" \
    FM_SUPERVISION_MODEL=persistent \
    FM_GUARD_GRACE=8 FM_POLL=2 FM_SIGNAL_GRACE=1 \
    FM_HEARTBEAT=9999 FM_CHECK_INTERVAL=9999 \
    FM_ARM_CONFIRM_TIMEOUT=3 \
    FM_WATCH_REARM_RETRY_BASE_MS=50 FM_WATCH_REARM_RETRY_MAX_MS=150 \
    FM_OMP_ARM_READY_TIMEOUT_MS=30000 \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, statSync, writeFileSync, unlinkSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { pathToFileURL } from "node:url";

const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message) { wakes.push(String(message?.content ?? "")); },
  sendUserMessage() {},
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(pred, label, tries = 600) {
  for (let i = 0; i < tries; i += 1) {
    if (pred()) return;
    await sleep(100);
  }
  throw new Error(`timeout waiting for ${label}`);
}
const lockPid = () => {
  try { return readFileSync(`${state}/.watch.lock/pid`, "utf8").trim(); } catch { return ""; }
};
const pidAlive = (pid) => {
  if (!/^[0-9]+$/.test(pid)) return false;
  try { process.kill(Number(pid), 0); return true; } catch { return false; }
};
const beaconAgeMs = () => {
  try { return Date.now() - statSync(`${state}/.last-watcher-beat`).mtimeMs; } catch { return Infinity; }
};
const watcherHealthy = () => pidAlive(lockPid()) && beaconAgeMs() < 6000;
// Only the lock-holding watcher beats, so a fresh beacon means a live cycle
// exists; it stays true across a lawful successor handoff while lockPid()
// briefly reads empty between the old watcher's close and the successor's
// lock acquisition.
const beaconFresh = () => beaconAgeMs() < 6000;
const guard = () => spawnSync(`${process.env.FM_ROOT_OVERRIDE}/bin/fm-guard.sh`, [], {
  env: { ...process.env, FM_SUPERVISION_MODEL: "persistent" },
  encoding: "utf8",
});
const guardSaysDown = () => /WATCHER DOWN|watcher still down/.test(guard().stderr || "");
const armInvocations = () => existsSync(`${state}/arm-invocations`)
  ? readFileSync(`${state}/arm-invocations`, "utf8").trim().split("\n").length
  : 0;

process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?longturn=${Date.now()}`);
extension.default(api);
const context = { sessionManager: { getSessionFile: () => "" } };
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(watcherHealthy, "initial real watcher cycle");
if (guardSaysDown()) throw new Error("guard reported WATCHER DOWN with a live fresh watcher");
const firstWatcherPid = lockPid();

// Simulate the arm outage the lapse needs: break the arm seam, kill the live
// watcher, and let the bounded continuity retries all fail until the core
// surfaces the failure and gives up - the terminal blind state that used to
// last until the turn-end guard ran.
writeFileSync(`${state}/.arm-fails`, "1\n");
process.kill(Number(firstWatcherPid), "SIGKILL");
await waitFor(
  () => wakes.some((message) => message.includes("watcher: FAILED")),
  "continuity failure surface after the arm outage",
);
if (watcherHealthy()) throw new Error("a watcher stayed healthy through the simulated arm outage");
await waitFor(guardSaysDown, "fm-guard WATCHER DOWN during the blind window");

// The turn that opens on this blind session re-arms once the outage clears.
unlinkSync(`${state}/.arm-fails`);
await handlers.get("turn_start")({ type: "turn_start" }, context);
await waitFor(watcherHealthy, "turn_start watcher re-arm after the outage");
const healedPid = lockPid();
if (healedPid === firstWatcherPid) throw new Error("turn_start re-arm reported the dead watcher as the live cycle");

// Ride a turn spanning several grace windows: a live watcher cycle must keep
// the beacon advancing and the guard must never report WATCHER DOWN. The lock
// pid may legitimately change once - the watcher exits to deliver an
// actionable wake and the core instantly replaces it with a successor - but
// the beacon keeps advancing through that handoff because exactly one cycle
// is ever live.
let firstBeat = 0;
try { firstBeat = statSync(`${state}/.last-watcher-beat`).mtimeMs; } catch { firstBeat = 0; }
for (let i = 0; i < 7; i += 1) {
  await sleep(2000);
  if (guardSaysDown()) throw new Error(`guard reported WATCHER DOWN ${i + 1} grace-fractions into the handling turn`);
  if (!beaconFresh()) throw new Error("no live watcher cycle mid-turn");
}
if (statSync(`${state}/.last-watcher-beat`).mtimeMs <= firstBeat) {
  throw new Error("the live watcher's beacon never advanced during the turn");
}

// Further turn_starts inside a live cycle must not create another arm or
// watcher: the single-cycle invariant holds.
const armsBeforeExtraTurns = armInvocations();
await handlers.get("turn_start")({ type: "turn_start" }, context);
await handlers.get("turn_start")({ type: "turn_start" }, context);
await sleep(300);
if (armInvocations() !== armsBeforeExtraTurns) throw new Error("extra turn_starts spawned more watcher arms");
if (!watcherHealthy()) throw new Error("the live watcher cycle did not survive repeated turn_starts");

// The turn-end guard stays the backstop: healthy supervision lets the turn end.
const stop = await handlers.get("session_stop")({
  type: "session_stop",
  messages: [],
  turn_id: 1,
  session_id: "omp-session",
  stop_hook_active: false,
  signal: new AbortController().signal,
});
if (stop !== undefined) throw new Error(`a healthy turn end was blocked: ${JSON.stringify(stop)}`);
const finalPid = lockPid();
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
await waitFor(() => !pidAlive(finalPid), "watcher teardown at session shutdown", 100);
console.log("omp-turn-start-rearm-ok");
JS
  ) || status=$?
  # The fixture's watcher must not outlive the test even on a mid-run failure.
  if [ -f "$state/.watch.lock/pid" ]; then
    kill "$(cat "$state/.watch.lock/pid" 2>/dev/null)" 2>/dev/null || true
  fi
  expect_code 0 "$status" "OMP turn_start rearm across a long turn"
  assert_contains "$out" omp-turn-start-rearm-ok "OMP turn_start did not restore single-cycle supervision through a long turn: $out"
  pass "OMP turn_start re-arms a missing watcher and keeps the guard silent through a long turn"
}

# The shared core delivers the recovery handshake for every runtime bound to it,
# so OMP must confirm a handling delivery exactly like Pi and OpenCode do: start
# and verify the successor, run fm-watch-arm.sh --handling-delivered for the
# generation the successor reported, and only then deliver the wake notification.
# Upstream covers Pi and OpenCode; this pins the fork's OMP binding of the same
# contract so a future adapter change cannot silently drop it.
test_native_omp_confirms_recovery_handling_delivery() {
  local fixture out status=0
  fixture="$TMP_ROOT/native-handling-delivery"
  mkdir -p "$fixture/.omp/extensions" "$fixture/bin" "$fixture/config" "$fixture/state"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  mkdir -p "$fixture/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$fixture/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$fixture/bin/fm-gate-refuse-lib.sh"
  cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-sessionstart-nudge.sh" "$fixture/bin/fm-sessionstart-nudge.sh"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then
  printf 'confirmed generation=%s watcher=%s\n' "$2" "$4" >> "${FM_ARM_LOG:?}"
  exit 0
fi
printf 'arm=%s predecessor=%s\n' "$$" "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "${FM_ARM_LOG:?}"
count=$(grep -c '^arm=' "$FM_ARM_LOG")
if [ "$count" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  printf 'signal: synthetic actionable close\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=fixture-generation\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$FM_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$fixture/bin/"*.sh

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" \
    FM_ARM_LOG="$TMP_ROOT/native-handling-delivery.log" \
    FM_STOP_FILE="$TMP_ROOT/native-handling-delivery.stop" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const armRows = () => (existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n")
  : []);

let tool = null;
let steers = 0;
let rowsAtDelivery = -1;
let deliveryOptions = null;
const api = {
  zod: { object: () => ({}) },
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendMessage(_message, options) {
    steers += 1;
    deliveryOptions = options;
    rowsAtDelivery = armRows().filter((row) => row.startsWith("arm=")).length;
  },
};
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?handling=${Date.now()}`);
extension.default(api);
if (!tool) throw new Error("OMP did not register its watcher arm tool");
await tool.execute();
for (let i = 0; i < 400 && !armRows().some((row) => row.startsWith("confirmed ")); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 20));
}
const rows = armRows();
const arms = rows.filter((row) => row.startsWith("arm="));
if (arms.length !== 2) throw new Error(`expected one successor arm, got ${arms.length}: ${rows.join(" | ")}`);
if (steers !== 1) throw new Error(`expected exactly one wake steer, got ${steers}`);
if (deliveryOptions?.deliverAs !== "nextTurn" || deliveryOptions?.triggerTurn !== true) {
  throw new Error(`wake was not delivered as a turn-triggering hidden next-turn message: ${JSON.stringify(deliveryOptions)}`);
}
if (rowsAtDelivery !== 2) throw new Error(`wake delivery began before successor establishment (${rowsAtDelivery} arm rows)`);
const confirmations = rows.filter((row) => row.startsWith("confirmed "));
if (confirmations.length !== 1) {
  throw new Error(`handling delivery was not confirmed exactly once: ${rows.join(" | ")}`);
}
if (!confirmations[0].includes("generation=fixture-generation")) {
  throw new Error(`handling delivery confirmed the wrong generation: ${confirmations[0]}`);
}
if (rows.indexOf(confirmations[0]) < rows.lastIndexOf(arms[1])) {
  throw new Error(`handling delivery was confirmed before its successor arm: ${rows.join(" | ")}`);
}
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
console.log("omp-handling-delivery-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$TMP_ROOT/native-handling-delivery.stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP recovery handling delivery"
  assert_contains "$out" omp-handling-delivery-ok "OMP did not confirm its recovery handling delivery after the wake notification"
  pass "OMP confirms the recovery handling handshake after delivering its hidden next-turn wake"
}

# A refused handling handshake must be classified and surfaced exactly once
# rather than swallowed, or OMP would deliver a wake whose recovery episode was
# never handed off. Upstream pins this for Pi; the shared core makes the same
# guarantee OMP's, so pin it here too.
test_native_omp_refused_handling_delivery_is_typed_once() {
  local fixture out status=0
  fixture="$TMP_ROOT/native-handling-refused"
  mkdir -p "$fixture/.omp/extensions" "$fixture/bin" "$fixture/config" "$fixture/state"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  mkdir -p "$fixture/.omp/extensions/lib"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$fixture/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-gate-refuse-lib.sh" "$fixture/bin/fm-gate-refuse-lib.sh"
  cp "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-sessionstart-nudge.sh" "$fixture/bin/fm-sessionstart-nudge.sh"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --handling-delivered ]; then
  printf 'refused generation=%s watcher=%s\n' "$2" "$4" >> "${FM_ARM_LOG:?}"
  echo "watcher: invalid handling delivery confirmation" >&2
  exit 1
fi
printf 'arm=%s predecessor=%s\n' "$$" "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "${FM_ARM_LOG:?}"
count=$(grep -c '^arm=' "$FM_ARM_LOG")
if [ "$count" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  printf 'signal: synthetic actionable close\n'
  exit 0
fi
printf 'watcher: started pid=%s (beacon fresh) recovery-generation=fixture-generation\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$FM_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$fixture/bin/"*.sh

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" \
    FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" \
    FM_ARM_LOG="$TMP_ROOT/native-handling-refused.log" \
    FM_STOP_FILE="$TMP_ROOT/native-handling-refused.stop" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const armRows = () => (existsSync(process.env.FM_ARM_LOG)
  ? readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n")
  : []);

let tool = null;
let steer = "";
let steers = 0;
const api = {
  zod: { object: () => ({}) },
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendMessage(message) {
    steers += 1;
    steer += String(message?.content ?? "");
  },
};
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?refused=${Date.now()}`);
extension.default(api);
if (!tool) throw new Error("OMP did not register its watcher arm tool");
await tool.execute();
for (let i = 0; i < 400 && !steer.includes("handling delivery confirmation was rejected"); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 20));
}
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
if (!steer.includes("FIRSTMATE WATCHER WAKE")) throw new Error(`missing follow-up: ${steer}`);
if (!steer.includes("handling delivery confirmation was rejected")) {
  throw new Error(`refused handshake was swallowed: ${steer}`);
}
if (steers !== 1) throw new Error(`refused handshake was not a single typed steer, got ${steers}`);
const refusals = armRows().filter((row) => row.startsWith("refused "));
if (refusals.length < 1) throw new Error(`handling-delivered was never attempted: ${armRows().join(" | ")}`);
console.log("omp-refused-handshake-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$TMP_ROOT/native-handling-refused.stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP refused handling delivery"
  assert_contains "$out" omp-refused-handshake-ok "OMP swallowed a refused handling handshake"
  pass "OMP surfaces a refused handling handshake as one typed wake"
}

test_native_omp_session_switch_carries_inflight_actionable_close() {
  local fixture out status=0
  fixture="$TMP_ROOT/native-session-replacement"
  mkdir -p "$fixture/.omp/extensions/lib" "$fixture/bin" "$fixture/state" "$fixture/config"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cat > "$fixture/bin/fm-gate-refuse-lib.sh" <<'SH'
fm_is_gate_agent() { return 1; }
SH
  cat > "$fixture/bin/fm-primary-scope-lib.sh" <<'SH'
fm_primary_scope_matches() { return 0; }
SH
  cat > "$fixture/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
printf 'encoded:%s:%s' "$2" "$(cat)"
SH
  cat > "$fixture/bin/fm-sessionstart-nudge.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
if [ "$count" -eq 1 ]; then
  while [ ! -e "$state/watch-trigger" ]; do sleep 0.02; done
  printf 'signal: omp replacement in-flight actionable close\n'
  exit 0
fi
while [ ! -e "$state/watch-stop" ]; do sleep 0.02; done
SH
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  for script in fm-subagent-pretool-check.sh fm-cd-pretool-check.sh fm-python-pretool-check.sh fm-arm-pretool-check.sh; do
    cat > "$fixture/bin/$script" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  done
  chmod +x "$fixture/bin/"*.sh

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
const steers = [];
let withholdConsumption = true;
let rejectNextBranchOffer = true;
const api = {
  zod: { object: () => ({}) },
  events: {
    emit(name, offer) {
      if (name !== "fm-branch-supervision:dispatch" || !rejectNextBranchOffer) return;
      rejectNextBranchOffer = false;
      offer.accept(Promise.reject(new Error("synthetic branch settlement rejection")));
    },
  },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  // The runtime accepts each wake for an idle main: the injection opens an
  // agent-initiated turn, which emits turn_start and the custom message_start
  // message_start - never before_agent_start (see the switch-nudge note at the
  // native contract test). Withheld consumption models the runtime dropping
  // every one of those signals.
  sendMessage(message) {
    steers.push(String(message?.content ?? ""));
    if (withholdConsumption) {
      withholdConsumption = false;
      return;
    }
    handlers.get("turn_start")?.({ type: "turn_start" }, context);
    handlers.get("message_start")?.({
      type: "message_start",
      message: { role: "custom", customType: message.customType, content: message.content },
    });
  },
};
const count = () => existsSync(`${process.env.FM_STATE_OVERRIDE}/watch-count`)
  ? Number(readFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-count`, "utf8").trim())
  : 0;
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) {
    if (pred()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timeout waiting for ${label}`);
}

writeFileSync(`${process.env.FM_STATE_OVERRIDE}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?replacement=${Date.now()}`);
extension.default(api);
const context = { sessionManager: { getSessionFile: () => undefined } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial automatic OMP arm");
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-trigger`, "trigger\n");
await waitFor(() => steers.length === 1 && count() >= 2, "in-flight OMP delivery and successor");

await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
await waitFor(() => count() >= 3, "OMP /new replacement arm");
await waitFor(
  () => steers.filter((message) => message.includes("signal: omp replacement in-flight actionable close")).length === 2,
  "OMP replacement actionable replay",
);
const handoff = `${process.env.FM_STATE_OVERRIDE}/extensions/omp-primary-watch/session-replacement-actionable.json`;
await waitFor(() => !existsSync(handoff), "OMP replacement handoff cleanup");

for (const [reason, label] of [["resume", "/resume"], ["fork", "/fork"], ["resume", "reload"]]) {
  const before = count();
  await handlers.get("session_switch")({ type: "session_switch", reason }, context);
  await waitFor(() => count() > before, `OMP ${label} replacement arm`);
}
if (steers.filter((message) => message.includes("signal: omp replacement in-flight actionable close")).length !== 2) {
  throw new Error(`OMP replacement did not replay exactly once: ${steers.join(" | ")}`);
}
writeFileSync(`${process.env.FM_STATE_OVERRIDE}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-session-replacement-ok");
JS
  ) || status=$?
  expect_code 0 "$status" "OMP session-switch replacement continuity"
  assert_contains "$out" omp-session-replacement-ok "OMP replacement continuity test did not complete"
  pass "OMP /new /resume /fork and reload session_switch paths auto-arm and carry an in-flight actionable close"
}

# A wake that OMP queues into an already-running turn never starts a turn, so
# before_agent_start never acknowledges it. The shared core must bound that wait:
# the next actionable close still has to start its successor instead of parking
# the whole chain behind the first unacknowledged delivery, and its wake is
# coalesced into exactly one successor delivered at the next turn boundary
# while the queue row stays unread.
test_native_omp_unacknowledged_wake_keeps_successor_chain() {
  local fixture out status=0
  fixture="$TMP_ROOT/native-unacknowledged-wake"
  mkdir -p "$fixture/.omp/extensions/lib" "$fixture/bin" "$fixture/state" "$fixture/config"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  cp "$ROOT/bin/fm-wake-lib.sh" "$fixture/bin/fm-wake-lib.sh"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cat > "$fixture/bin/fm-gate-refuse-lib.sh" <<'SH'
fm_is_gate_agent() { return 1; }
SH
  cat > "$fixture/bin/fm-primary-scope-lib.sh" <<'SH'
fm_primary_scope_matches() { return 0; }
SH
  cat > "$fixture/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
printf 'encoded:%s:%s' "$2" "$(cat)"
SH
  cat > "$fixture/bin/fm-sessionstart-nudge.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'arm=%s predecessor=%s\n' "$$" "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "$state/arm-log"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
if [ "$count" -le 2 ]; then
  while [ ! -e "$state/watch-trigger-$count" ]; do sleep 0.02; done
  printf 'signal: omp unacknowledged wake %s\n' "$count"
  exit 0
fi
while [ ! -e "$state/watch-stop" ]; do sleep 0.02; done
SH
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  for script in fm-subagent-pretool-check.sh fm-cd-pretool-check.sh fm-python-pretool-check.sh fm-arm-pretool-check.sh; do
    cat > "$fixture/bin/$script" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  done
  chmod +x "$fixture/bin/"*.sh

  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_WATCH_WAKE_CONSUME_TIMEOUT_MS=300 node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
const steers = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  // The runtime queues every wake as a steer into a running turn: delivery
  // resolves, no turn starts, and before_agent_start is never invoked for it.
  sendMessage(message) {
    const content = String(message?.content ?? "");
    if (content.includes("omp unacknowledged wake")) steers.push(content);
  },
};
const state = process.env.FM_STATE_OVERRIDE;
const bound = Number(process.env.FM_WATCH_WAKE_CONSUME_TIMEOUT_MS);
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) {
    if (pred()) return;
    await sleep(10);
  }
  throw new Error(`timeout waiting for ${label}`);
}
const queue = `${state}/.wake-queue`;
const queueRow = "1\t1\tsignal\tcrew.turn-ended\tsignal: durable row\n";
writeFileSync(queue, queueRow);
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const extension = await import(`${pathToFileURL(process.env.EXTENSION).href}?unacknowledged=${Date.now()}`);
extension.default(api);
const context = { sessionManager: { getSessionFile: () => undefined } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial automatic OMP arm");
writeFileSync(`${state}/watch-trigger-1`, "trigger\n");
await waitFor(() => steers.length === 1 && count() === 2, "first OMP delivery and its successor");
writeFileSync(`${state}/watch-trigger-2`, "trigger\n");
await waitFor(() => count() === 3, "third OMP arm after the unacknowledged delivery");
await sleep(bound * 3);
if (steers.length !== 1) throw new Error(`the open episode was re-injected: ${steers.length}`);
if (count() !== 3) throw new Error(`expected exactly three arms, got ${count()}`);
if (!steers[0].includes("signal: omp unacknowledged wake 1")) throw new Error(`delivery did not match its close: ${steers[0]}`);
const armRows = readFileSync(`${state}/arm-log`, "utf8").trim().split("\n");
if (!/predecessor=[0-9]+$/.test(armRows[2])) throw new Error(`third arm lost its predecessor identity: ${armRows.join(" | ")}`);
if (readFileSync(queue, "utf8") !== queueRow) throw new Error("the durable wake queue row was altered by the bounded acknowledgement");
writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-unacknowledged-wake-ok");
JS
  ) || status=$?
  expect_code 0 "$status" "OMP unacknowledged wake continuity"
  assert_contains "$out" omp-unacknowledged-wake-ok "OMP unacknowledged-wake continuity test did not complete"
  pass "OMP unacknowledged wake delivery keeps the successor chain and delivers once per close"
}

# A supervision branch that is still handling an accepted wake must not hold
# the core's delivery loop: the next close still gets its successor arm, a
# main-only row reaches main while the branch works, a resolved branch wake is
# never re-delivered, and a rejected one reaches main exactly once.
test_native_omp_busy_branch_does_not_block_main_or_successors() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-busy-branch)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'arm=%s predecessor=%s\n' "$$" "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "$state/arm-log"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
case "$count" in
  1|3)
    while [ ! -e "$state/watch-trigger-$count" ]; do sleep 0.02; done
    printf 'signal: branch-eligible wake %s\n' "$count"
    exit 0
    ;;
  2)
    while [ ! -e "$state/watch-trigger-2" ]; do sleep 0.02; done
    printf 'check: ext-request main-only\n'
    exit 0
    ;;
esac
while [ ! -e "$state/watch-stop" ]; do sleep 0.02; done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  cat > "$fixture/branch-regression.mjs" <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const wakes = [];
const offers = [];
const handlers = new Map();
const api = {
  zod: { object: () => ({}) },
  // A branch double: it accepts every branch-eligible wake and holds its
  // settlement until the test resolves or rejects it.
  events: {
    emit(name, offer) {
      if (name !== "fm-branch-supervision:dispatch" || !offer.message.includes("branch-eligible")) return;
      let settle;
      const settlement = new Promise((resolve, reject) => { settle = { resolve, reject }; });
      offers.push({ message: offer.message, settle });
      offer.accept(settlement);
    },
  },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push(String(message.content));
  },
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8")) : 0;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}: wakes=${JSON.stringify(wakes)} arms=${count()} offers=${offers.length}`);
}
const delivered = (text) => wakes.filter((wake) => wake.includes(text)).length;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?busy-branch=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-busy" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");
writeFileSync(`${state}/watch-trigger-1`, "trigger\n");
await waitFor(() => offers.length === 1 && count() === 2, "branch acceptance and its successor arm");
// The branch is still busy with wake 1 when the main-only close lands.
writeFileSync(`${state}/watch-trigger-2`, "trigger\n");
await waitFor(() => delivered("check: ext-request main-only") === 1, "main-only row while the branch is busy");
await waitFor(() => count() === 3, "successor arm while the branch is busy");
const armRows = readFileSync(`${state}/arm-log`, "utf8").trim().split("\n");
if (!/predecessor=[0-9]+$/.test(armRows[2])) throw new Error(`busy-branch successor lost its predecessor: ${armRows.join(" | ")}`);
offers[0].settle.resolve();
await sleep(200);
if (delivered("branch-eligible wake 1") !== 0) throw new Error(`a branch-handled wake reached main: ${JSON.stringify(wakes)}`);
// Consume main's wake and close its episode so the rejected wake is not coalesced.
await handlers.get("turn_start")({ type: "turn_start" }, context);
await handlers.get("turn_end")({ type: "turn_end" }, context);
writeFileSync(`${state}/watch-trigger-3`, "trigger\n");
await waitFor(() => offers.length === 2 && count() === 4, "second branch acceptance and its successor");
offers[1].settle.reject(new Error("branch gave the wake back"));
await waitFor(() => delivered("branch-eligible wake 3") === 1, "rejected branch wake reaching main");
await sleep(300);
if (delivered("branch-eligible wake 3") !== 1) throw new Error(`rejected branch wake delivered ${delivered("branch-eligible wake 3")} times`);
if (offers.length !== 2) throw new Error(`a rejected wake was offered to the branch again: ${offers.length}`);
if (count() !== 4) throw new Error(`a rejected wake restored another successor arm: ${count()}`);
writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
console.log("omp-busy-branch-ok");
JS
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 < "$fixture/branch-regression.mjs"
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP busy branch: $out"
  assert_contains "$out" omp-busy-branch-ok "a busy branch blocked main or successor delivery: $out"
  pass "OMP busy branch neither blocks main-only rows nor successor arms, and settles each branch wake once"
}

test_native_omp_branch_handoff_regressions() {
  local mode
  for mode in suppressed suppressed-switch replacement-resolve replacement-reject; do
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-branch-$mode)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'arm=%s predecessor=%s\n' "$$" "${FM_WATCH_PREDECESSOR_ARM_PID:-none}" >> "$state/arm-log"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-trigger-$count" ]; do sleep 0.02; done
if [ "$count" = 1 ]; then
  printf 'signal: branch-eligible wake 1\n'
else
  printf 'check: ext-request main-only\n'
fi
exit 0
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  cat > "$fixture/branch-regression.mjs" <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const wakes = [];
const offers = [];
const handlers = new Map();
const api = {
  zod: { object: () => ({}) },
  // A branch double: it accepts every branch-eligible wake and holds its
  // settlement until the test resolves or rejects it.
  events: {
    emit(name, offer) {
      if (name !== "fm-branch-supervision:dispatch" || !offer.message.includes("branch-eligible")) return;
      let settle;
      const settlement = new Promise((resolve, reject) => { settle = { resolve, reject }; });
      offers.push({ message: offer.message, settle });
      offer.accept(settlement);
    },
  },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push(String(message.content));
  },
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8")) : 0;
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}: wakes=${JSON.stringify(wakes)} arms=${count()} offers=${offers.length}`);
}
const delivered = (text) => wakes.filter((wake) => wake.includes(text)).length;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?busy-branch=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-busy" } };
try {
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");
writeFileSync(`${state}/watch-trigger-1`, "trigger\n");
await waitFor(() => offers.length === 1 && count() === 2, "branch acceptance and its successor arm");
const mode = process.env.MODE;
const replacement = mode.startsWith("replacement-");
if (replacement) {
  await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
  await waitFor(() => count() === 3, "replacement arm while settlement is unresolved");
}
const mainArm = replacement ? 3 : 2;
writeFileSync(`${state}/watch-trigger-${mainArm}`, "trigger\n");
await waitFor(() => delivered("check: ext-request main-only") === 1, "main-only delivery before branch settlement");
await waitFor(() => count() === mainArm + 1, "main-only successor before branch settlement");
if (mode === "replacement-resolve") {
  offers[0].settle.resolve();
  await sleep(200);
  if (delivered("branch-eligible wake 1") !== 0) throw new Error("resolved branch wake reached main");
} else {
  offers[0].settle.reject(new Error("branch gave the wake back"));
  await sleep(200);
  if (delivered("branch-eligible wake 1") !== 0) throw new Error("rejected close bypassed the open main episode");
  if (offers.length !== 1) throw new Error("rejected close was re-offered before a boundary");
  execFileSync("bash", ["-c", '. "$FM_ROOT_OVERRIDE/bin/fm-wake-lib.sh"; fm_wake_append check returned.status "check: ext-request retained"']);
  await handlers.get("turn_start")({ type: "turn_start" }, context);
  if (mode === "suppressed-switch") {
    await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
    await waitFor(() => count() === mainArm + 2, "replacement of a suppressed returned close");
  } else {
    await handlers.get("turn_end")({ type: "turn_end" }, context);
  }
  await waitFor(() => delivered("branch-eligible wake 1") === 1, "returned close reaching main");
  await sleep(200);
  if (delivered("branch-eligible wake 1") !== 1) throw new Error("returned close reached main twice");
}
if (offers.length !== 1) throw new Error(`returned close was re-offered: ${offers.length}`);
const expectedArms = mainArm + (mode === "suppressed-switch" ? 2 : 1);
if (count() !== expectedArms) throw new Error(`returned close restored an extra arm: ${count()} expected ${expectedArms}`);
} finally {
  writeFileSync(`${state}/watch-stop`, "stop\n");
  await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
}
console.log("omp-busy-branch-ok");
JS
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    MODE="$mode" node --input-type=module 2>&1 < "$fixture/branch-regression.mjs"
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP busy branch: $out"
  assert_contains "$out" omp-busy-branch-ok "a busy branch blocked main or successor delivery: $out"
  pass "OMP branch handoff preserves single delivery and nonblocking replacement: $mode"
  done
}


test_native_omp_branch_settlement_retries_cleanup() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-branch-cleanup)
  write_queue_watcher "$fixture"
  cat > "$fixture/branch-regression.mjs" <<'JS'
import fs from "node:fs";
import { syncBuiltinESMExports } from "node:module";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handoffDir = `${state}/extensions/omp-primary-watch`;
const handoff = `${handoffDir}/session-replacement-actionable.json`;
const message = "signal: branch cleanup regression";
fs.mkdirSync(handoffDir, { recursive: true });
fs.writeFileSync(handoff, JSON.stringify({ version: 2, pending: [
  { version: 1, token: "999-999-1", message, predecessorArmPid: "" },
] }));
fs.writeFileSync(`${state}/.lock`, `${process.pid}\n`);
const handlers = new Map();
const wakes = [];
let resolveBranch;
let offers = 0;
const api = {
  zod: { object: () => ({}) },
  events: { emit(name, offer) {
    if (name !== "fm-branch-supervision:dispatch") return;
    offers += 1;
    offer.accept(new Promise((resolve) => { resolveBranch = resolve; }));
  } },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(wake) {
    if (wake?.customType === "firstmate-watcher-wake") wakes.push(String(wake.content));
  },
};
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
process.argv[1] = process.env.EXTENSION;
const module = await import(pathToFileURL(process.env.EXTENSION).href);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-cleanup" } };
const unlink = fs.unlinkSync;
let failedUnlinks = 0;
try {
  await handlers.get("session_start")({ type: "session_start" }, context);
  await waitFor(() => offers === 1, "replacement close accepted by branch");
  await sleep(100);
  fs.unlinkSync = (path) => {
    if (path === handoff && failedUnlinks === 0) {
      failedUnlinks += 1;
      throw Object.assign(new Error("transient handoff unlink failure"), { code: "EIO" });
    }
    return unlink(path);
  };
  syncBuiltinESMExports();
  resolveBranch();
  await waitFor(() => failedUnlinks === 1, "injected cleanup failure");
  await waitFor(() => !fs.existsSync(handoff), "cleanup retry without another close");
  await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
  await sleep(100);
  if (offers !== 1 || wakes.some((wake) => wake.includes(message))) {
    throw new Error("a handled branch wake was delivered again");
  }
} finally {
  fs.unlinkSync = unlink;
  syncBuiltinESMExports();
  fs.writeFileSync(`${state}/watch-stop`, "stop\n");
  await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
}
console.log("omp-branch-cleanup-ok");
JS
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 < "$fixture/branch-regression.mjs"
  ) || status=$?
  expect_code 0 "$status" "OMP branch settlement cleanup: $out"
  assert_contains "$out" omp-branch-cleanup-ok "branch settlement cleanup retry did not complete: $out"
  pass "OMP branch settlement retries transient handoff cleanup without another close"
}

make_omp_queue_fixture() {  # <name>
  local fixture=$TMP_ROOT/$1
  mkdir -p "$fixture/.omp/extensions/lib" "$fixture/bin" "$fixture/state" "$fixture/config"
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  cp "$ROOT/.omp/extensions/fm-primary-omp.ts" "$fixture/.omp/extensions/fm-primary-omp.ts"
  cp "$ROOT/.omp/extensions/lib/fm-branch-dispatch.ts" "$fixture/.omp/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.omp/extensions/lib/fm-async-exec.ts" "$fixture/.omp/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.omp/extensions/lib/fm-task-inbox-doorbell.ts" "$fixture/.omp/extensions/lib/fm-task-inbox-doorbell.ts"
  cp "$ROOT/bin/fm-primary-watch-core.ts" "$fixture/bin/fm-primary-watch-core.ts"
  cp "$ROOT/bin/fm-pi-compatible-runtimes" "$fixture/bin/fm-pi-compatible-runtimes"
  cp "$ROOT/bin/fm-wake-lib.sh" "$fixture/bin/fm-wake-lib.sh"
  # The check-close sink predicate runs through the Communication Officer's own
  # library, so fixture tests can seed a real inbox record.
  cp "$ROOT/bin/fm-ext-lib.sh" "$fixture/bin/fm-ext-lib.sh"
  cat > "$fixture/bin/fm-gate-refuse-lib.sh" <<'SH'
fm_is_gate_agent() { return 1; }
SH
  cat > "$fixture/bin/fm-primary-scope-lib.sh" <<'SH'
fm_primary_scope_matches() { return 0; }
SH
  cat > "$fixture/bin/fm-operational-input.sh" <<'SH'
#!/usr/bin/env bash
printf 'encoded:%s:%s' "$2" "$(cat)"
SH
  cat > "$fixture/bin/fm-sessionstart-nudge.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  for script in fm-subagent-pretool-check.sh fm-cd-pretool-check.sh fm-python-pretool-check.sh fm-arm-pretool-check.sh; do
    cat > "$fixture/bin/$script" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  done
  chmod +x "$fixture/bin/"*.sh
  printf '%s\n' "$fixture"
}

write_queue_watcher() {  # <fixture>
  cat > "$1/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do sleep 0.02; done
SH
  chmod +x "$1/bin/fm-watch-arm.sh"
}

test_native_omp_durable_queue_session_notifications() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-queue-session)
  write_queue_watcher "$fixture"
  FM_STATE_OVERRIDE="$fixture/state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal task-a.status "signal: task-a"' _ "$fixture" \
    || fail "the OMP queue fixture could not seed a durable wake row"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const wakes = [];
const handlers = new Map();
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message, options) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push({ message, options });
  },
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8")) : 0;
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await new Promise((r) => setTimeout(r, 10)); }
  throw new Error(`timeout waiting for ${label}`);
}
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?queue-session=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");
await waitFor(() => wakes.length === 1, "session-start durable wake");
if (wakes[0].options?.deliverAs !== "nextTurn" || wakes[0].options?.triggerTurn !== true) throw new Error("session-start wake used the wrong delivery mode");
const consume = async (wake) => {
  await handlers.get("before_agent_start")({ prompt: wake.message.content }, context);
  await handlers.get("message_start")({ message: { role: "custom", ...wake.message } }, context);
};
await consume(wakes[0]);
writeFileSync(`${state}/.wake-queue.seq`, "2\n");
appendFileSync(`${state}/.wake-queue`, "0\t2\tsignal\ttask-d.status\tneeds-decision: task-d.status\n");
await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
await waitFor(() => wakes.length === 2, "session-switch durable wake");
if (wakes.length !== 2) throw new Error(`expected two session-event notifications, got ${wakes.length}`);
if (wakes[1].options?.deliverAs !== "followUp" || wakes[1].options?.triggerTurn !== true) throw new Error("decision-owned session wake did not force a turn");
await consume(wakes[1]);
const retained = wakes.length;
for (let i = 0; i < 65; i += 1) {
  await handlers.get("session_start")({ type: "session_start" }, context);
  const wake = wakes[retained + i];
  if (!wake) throw new Error(`missing outstanding notification ${i}`);
  await handlers.get("before_agent_start")({ prompt: wake.message.content }, context);
}
for (const wake of wakes.slice(retained)) {
  await handlers.get("message_start")({ message: { role: "custom", ...wake.message } }, context);
}
const events = readFileSync(`${state}/extensions/omp-primary-watch/main-wake-deliveries.log`, "utf8")
  .trim().split("\n").map((line) => {
    const [at, event, ...fields] = line.split("\t");
    return { at: Number(at), event, ...Object.fromEntries(fields.map((field) => field.split("="))) };
  });
for (const wake of wakes) {
  const id = wake.message.details?.wakeId;
  const history = events.filter((event) => event.wake === id);
  if (!id || history.map((event) => event.event).join(",") !== "sent,consumed,turn" ||
      history.some((event) => event.after_ms !== undefined && !(Number(event.after_ms) >= 0))) {
    throw new Error(`direct delivery has incomplete evidence: ${JSON.stringify(history)}`);
  }
  const turn = history[2];
  const elapsed = turn.at - wake.message.details.sentAtMs;
  if (turn.close !== wake.message.details.close || !Number.isFinite(elapsed) ||
      elapsed - Number(turn.after_ms) < 0 || elapsed - Number(turn.after_ms) > 1000) {
    throw new Error(`turn lost its send metadata: ${JSON.stringify(turn)}`);
  }
}
if (wakes[0].message.details.wakeId === wakes[1].message.details.wakeId) throw new Error("session sends reused an identity");
writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
console.log("omp-durable-queue-session-notifications-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP durable queue session notifications"
  assert_contains "$out" omp-durable-queue-session-notifications-ok "session events did not re-notify queued durable wakes: $out"
  pass "OMP re-notifies durable wakes once on session start and switch"
}

test_native_omp_unowned_lock_preserves_startup_and_queue() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-queue-unowned)
  write_queue_watcher "$fixture"
  cp "$ROOT/bin/fm-sessionstart-nudge.sh" "$ROOT/bin/fm-operational-input.sh" "$fixture/bin/"
  printf 'needs-decision: choose startup path\n' > "$fixture/state/task-a.status"
  FM_STATE_OVERRIDE="$fixture/state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal task-a.status "needs-decision: task-a.status"' _ "$fixture" \
    || fail "the OMP unowned-lock fixture could not seed a durable decision row"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const queue = readFileSync(`${state}/.wake-queue`, "utf8");
const wakes = [];
const handlers = new Map();
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {}, registerTool() {},
  sendMessage(message) { if (message.customType === "firstmate-watcher-wake") wakes.push(message); },
};
// Prove the numeric holder is dead rather than depending on a fixture PID.
const stalePid = 2147483647;
try { process.kill(stalePid, 0); throw new Error("stale fixture PID is alive"); }
catch (error) { if (error.code !== "ESRCH") throw error; }
writeFileSync(`${state}/.lock`, `${stalePid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(pathToFileURL(process.env.EXTENSION).href);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined } };
await handlers.get("session_start")({ type: "session_start" }, context);
await new Promise((resolve) => setTimeout(resolve, 200));
if (wakes.length !== 0) throw new Error("unowned session_start sent a watcher wake");
const startup = await handlers.get("before_agent_start")({ prompt: "Read the launch brief" }, context);
if (startup?.message?.customType !== "firstmate-sessionstart-nudge" ||
    !startup.message.content.includes("Run `bin/fm-session-start.sh` now, exactly once")) {
  throw new Error(`unowned session_start lost the startup nudge: ${JSON.stringify(startup)}`);
}
if (await handlers.get("before_agent_start")({ prompt: "next prompt" }, context) !== undefined) {
  throw new Error("startup nudge was delivered twice");
}
for (const reason of ["new", "resume", "fork"]) {
  await handlers.get("session_switch")({ type: "session_switch", reason }, context);
  await new Promise((resolve) => setTimeout(resolve, 100));
  if (wakes.length !== 0) throw new Error(`unowned ${reason} switch sent a watcher wake`);
}
if (readFileSync(`${state}/.wake-queue`, "utf8") !== queue) throw new Error("unowned session event changed durable rows");
if (readFileSync(`${state}/.lock`, "utf8") !== `${stalePid}\n`) throw new Error("extension claimed the stale lock");
if (existsSync(`${state}/watch-count`)) throw new Error("unowned session event armed the watcher");
await handlers.get("session_shutdown")({}, context);
console.log("omp-unowned-lock-startup-and-queue-ok");
JS
  ) || status=$?
  expect_code 0 "$status" "OMP unowned-lock startup and queue preservation: $out"
  assert_contains "$out" omp-unowned-lock-startup-and-queue-ok "OMP unowned-lock startup evidence missing"
  pass "OMP leaves unowned queued decision wakes durable and stages the startup nudge"
}

test_native_omp_empty_queue_suppresses_session_notifications() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-queue-empty)
  write_queue_watcher "$fixture"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
let wakes = 0;
const handlers = new Map();
const api = { zod: { object: () => ({}) }, on(name, handler) { handlers.set(name, handler); }, registerCommand() {}, registerTool() {}, sendMessage(message) { if (message?.customType === "firstmate-watcher-wake") wakes += 1; } };
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?queue-empty=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
await new Promise((r) => setTimeout(r, 100));
if (wakes !== 0) throw new Error(`empty queue produced ${wakes} notifications`);
writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
console.log("omp-empty-queue-session-notifications-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP empty queue session notifications"
  assert_contains "$out" omp-empty-queue-session-notifications-ok "empty durable queue produced a session notification: $out"
  pass "OMP suppresses session notifications when the durable queue is empty"
}

test_native_omp_core_handoff_suppresses_queue_notification() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-queue-core-handoff)
  write_queue_watcher "$fixture"
  mkdir -p "$fixture/state/extensions/omp-primary-watch"
  printf '{"version":2,"pending":[{"version":1,"token":"1-2-3","message":"signal: core owned undelivered close","predecessorArmPid":""}]}\n' \
    > "$fixture/state/extensions/omp-primary-watch/session-replacement-actionable.json"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const wakes = [];
const handlers = new Map();
const api = { zod: { object: () => ({}) }, on(name, handler) { handlers.set(name, handler); }, registerCommand() {}, registerTool() {}, sendMessage(message, options) { if (message?.customType === "firstmate-watcher-wake") wakes.push({ message, options }); } };
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?queue-core=${Date.now()}`);
module.default(api);
await handlers.get("session_start")({ type: "session_start" }, { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } });
for (let i = 0; i < 300 && wakes.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
if (wakes.length !== 1 || !wakes[0].message.content.includes("core owned undelivered close")) throw new Error(`core handoff delivery was not exclusive: ${JSON.stringify(wakes)}`);
if (wakes[0].options?.deliverAs !== "nextTurn" || wakes[0].options?.triggerTurn !== true) throw new Error("core handoff used the wrong delivery mode");
writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
console.log("omp-core-handoff-queue-notification-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP core handoff queue notification"
  assert_contains "$out" omp-core-handoff-queue-notification-ok "core handoff was duplicated by queue notification: $out"
  pass "OMP core handoff suppresses duplicate durable queue notification"
}

# Issue #82: with the supervision branch unavailable, a burst of actionable
# closes during one claimed, unacknowledged main handling episode must not
# re-inject operational wakes that preempt the handler. The episode ends at a
# main turn boundary, which delivers zero or one successor depending on whether
# unread main-owned queue rows remain.
test_native_omp_main_fallback_coalesces_burst() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-fallback-coalesce)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    printf 'signal: burst-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  // The supervision branch is unavailable: no events surface accepts the offer,
  // so every ordinary actionable wake falls back to main.
  sendMessage(message) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push(String(message.content ?? ""));
  },
};
const queue = `${state}/.wake-queue`;
const seqFile = `${state}/.wake-queue.seq`;
let seq = 0;
const rows = new Map();
const appendRow = (kind, key) => {
  seq += 1;
  const line = `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}`;
  rows.set(seq, line);
  writeFileSync(seqFile, `${seq}\n`);
  appendFileSync(queue, `${line}\n`);
};
const ackThrough = (cutoff) => {
  for (const [s, line] of rows) if (s <= cutoff) rows.delete(s);
  writeFileSync(queue, [...rows.values()].map((line) => `${line}\n`).join(""));
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const consumeWake = (content) => handlers.get("message_start")({ message: { role: "user", content } });
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?coalesce=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// Steps 1-2: one task-local row falls back to main; main claims and starts
// handling it (consumes the wake) while the episode stays unacknowledged.
appendRow("signal", "crew-one.turn-ended");
writeFileSync(`${state}/wake-now-1`, "go\n");
await waitFor(() => wakes.length === 1 && count() === 2, "first fallback wake and its successor");
if (!wakes[0].includes("signal: burst-close-1")) throw new Error(`first wake mismatched its close: ${wakes[0]}`);
consumeWake(wakes[0]);

// Steps 3-4: two higher-sequence rows close their watcher cycles mid-episode.
// Both stay durable in the queue and neither may inject a second notification.
appendRow("signal", "crew-two.turn-ended");
writeFileSync(`${state}/wake-now-2`, "go\n");
await waitFor(() => count() === 3, "successor arm after the first burst row");
appendRow("stale", "default:w1:p2");
writeFileSync(`${state}/wake-now-3`, "go\n");
await waitFor(() => count() === 4, "successor arm after the second burst row");
await sleep(300);
if (wakes.length !== 1) throw new Error(`burst re-injected during the open episode: ${wakes.length} wakes`);

// Step 8: a real captain message during handling is not coalesced - it is a
// normal user message, never matched against the wake text or the episode.
consumeWake("captain: stop what you are doing and look at this");
await sleep(150);
if (wakes.length !== 1) throw new Error(`captain interjection produced an operational wake: ${wakes.length}`);

// Steps 5-6: the handler drains the aggregate once and acknowledges the latest
// sequence; with no unread main-owned rows the boundary delivers no successor.
ackThrough(3);
await handlers.get("turn_end")({});
await sleep(300);
if (wakes.length !== 1) throw new Error(`acknowledgement was followed by a redundant successor: ${wakes.length} wakes`);

// Step 7: a new close opens a second episode; acknowledging through it while
// leaving one higher-sequence row unread delivers exactly one successor.
appendRow("signal", "crew-three.turn-ended");
writeFileSync(`${state}/wake-now-4`, "go\n");
await waitFor(() => wakes.length === 2 && count() === 5, "second-episode fallback wake");
consumeWake(wakes[1]);
appendRow("signal", "crew-four.turn-ended");
writeFileSync(`${state}/wake-now-5`, "go\n");
await waitFor(() => count() === 6, "successor arm after the leftover row's close");
ackThrough(4);
await handlers.get("turn_end")({});
await waitFor(() => wakes.length === 3, "exactly one successor for the unread leftover row");
if (!wakes[2].includes("signal: burst-close-5")) throw new Error(`successor wake mismatched its close: ${wakes[2]}`);
await sleep(300);
if (wakes.length !== 3) throw new Error(`the leftover row was notified more than once: ${wakes.length} wakes`);

// Restart recovery: the granted successor is accepted but still unconsumed, so
// a session replacement must persist it and replay it exactly once under the
// new generation - no lost wake, no duplicate accepted turn.
await handlers.get("session_switch")({ type: "session_switch", reason: "new" }, context);
await waitFor(() => wakes.length === 4, "replacement replay of the unconsumed successor");
if (!wakes[3].includes("signal: burst-close-5")) throw new Error(`replacement replayed the wrong close: ${wakes[3]}`);
await sleep(300);
if (wakes.length !== 4) throw new Error(`replacement duplicated the replayed wake: ${wakes.length} wakes`);

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-fallback-coalesce-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP main-fallback burst coalescing"
  assert_contains "$out" omp-fallback-coalesce-ok "OMP fallback burst was not coalesced: $out"
  pass "OMP coalesces fallback wakes into one in-flight notification per handling episode"
}

# omp joins several queued follow-ups into one prompt or one text part
# separated by a blank line. A watcher wake carried inside such a merged
# message must finish the pending record exactly as an equal-text message
# does; text that does not carry the wake's full content must leave it alone.
# Our OMP extension coalesces main-fallback wakes so at most one watcher wake
# is unconsumed at once; merged text still carries that wake plus other text.
test_native_omp_merged_wakes_all_consumed() {
  local scenario fixture out status
  for scenario in merged-prompt merged-prepend merged-part exact duplicate-events no-match; do
    fixture=$(make_omp_queue_fixture "native-merged-$scenario")
    cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --handling-delivered ] && exit 0
printf 'watcher: started pid=%s (beacon 0s) recovery-generation=gen-1\n' "$$"
sleep 30
SH
    chmod +x "$fixture/bin/fm-watch-arm.sh"
    out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
      FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
      FM_OMP_ARM_READY_TIMEOUT_MS=3000 SCENARIO="$scenario" \
      node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
import { mkdirSync, writeFileSync, readFileSync, existsSync } from "node:fs";
const state = process.env.FM_STATE_OVERRIDE;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
const dir = `${state}/extensions/omp-primary-watch`;
const handoff = `${dir}/session-replacement-actionable.json`;
const scenarios = {
  "merged-prompt": { events: [["before_agent_start", (m) => `${m}\n\ncaptain queued follow-up`]], left: [] },
  "merged-prepend": { events: [["before_agent_start", (m) => `earlier queued follow-up\n\n${m}`]], left: [] },
  "merged-part": { events: [["message_start", (m) => [m, "second text part"].join("\n\n")]], left: [] },
  exact: { events: [["before_agent_start", (m) => m]], left: [] },
  "duplicate-events": { events: [["before_agent_start", (m) => `${m}\n\nextra`], ["message_start", (m) => `${m}\n\nextra`]], left: [] },
  "no-match": {
    events: [
      ["before_agent_start", () => "hi"],
      ["message_start", (m) => m.slice(1)],
      ["message_start", () => "signal: omp-merge-a"],
      ["before_agent_start", (m) => m.slice(0, -1)],
    ],
    left: ["a"],
  },
};
const scenario = scenarios[process.env.SCENARIO];
const seeded = [{ version: 1, token: "1-1-1", message: "signal: omp-merge-a", predecessorArmPid: "" }];
mkdirSync(dir, { recursive: true });
writeFileSync(handoff, `${JSON.stringify({ version: 2, pending: seeded })}\n`);
const handlers = new Map(); const sent = [];
const pi = {
  zod: { object: () => ({}) },
  on(e, h) { handlers.set(e, h); },
  registerCommand() {},
  registerTool() {},
  sendMessage(m) { if (m?.customType === "firstmate-watcher-wake") sent.push(String(m.content ?? "")); },
};
process.argv[1] = process.env.EXTENSION;
const mod = await import(pathToFileURL(process.env.EXTENSION).href);
mod.default(pi);
await handlers.get("session_start")({ type: "session_start" }, {});
for (let i = 0; i < 200 && sent.length < seeded.length; i += 1) await new Promise((r) => setTimeout(r, 20));
if (sent.length !== seeded.length) throw new Error(`expected ${seeded.length} replays, saw ${sent.length}: ${JSON.stringify(sent)}`);
for (const [event, build] of scenario.events) {
  const text = build(sent[0]);
  const payload = event === "before_agent_start"
    ? { type: event, prompt: text }
    : { type: event, message: { role: "user", content: [{ type: "text", text }] } };
  await handlers.get(event)(payload, {});
}
await handlers.get("session_shutdown")({}, {});
if (sent.length !== seeded.length) throw new Error(`consumption must not send more follow-ups: ${JSON.stringify(sent.slice(seeded.length))}`);
const left = existsSync(handoff) ? JSON.parse(readFileSync(handoff, "utf8")).pending.map((p) => p.message.replace("signal: omp-merge-", "")) : [];
if (left.join(",") !== scenario.left.join(",")) throw new Error(`${process.env.SCENARIO}: handoff kept [${left}], expected [${scenario.left}]`);
process.exit(0);
JS
)
    status=$?
    expect_code 0 "$status" "omp watch extension merged wakes ($scenario): $out"
    [ -z "$out" ] || fail "omp watch extension merged wakes test printed output ($scenario): $out"
  done
  pass "OMP consumes a wake carried in merged follow-up text, and a message without its full text consumes nothing"
}

# A suite run from inside an OMP worker inherits that worker's live inbox
# handshake paths. tests/lib.sh scrubs them, so a fixture that loads the
# primary extension cannot publish over and then retire the worker's real
# ready marker. This re-enters the suite in a child with a seeded inherited
# marker and runs the merged-wakes fixture, which activates the extension.
test_omp_primary_tests_preserve_inherited_doorbell_ready_marker() {
  local dir marker owner status=0 out
  dir="$TMP_ROOT/inherited-doorbell"; mkdir -p "$dir/inbox" "$dir/state"
  marker="$dir/state/worker.omp-doorbell-ready"
  sleep 30 & owner=$!
  printf '%s\n' "$owner" > "$marker"
  # shellcheck disable=SC2016  # expansion belongs to the inner bash
  out=$( env -u FM_TASK_ID \
    FM_OMP_TASK_INBOX_DIR="$dir/inbox" \
    FM_OMP_TASK_DOORBELL_READY="$marker" \
    FM_OMP_TASK_DOORBELL_FAILED="$dir/state/worker.omp-doorbell-failed" \
    FM_OMP_TASK_TURN_STARTED="$dir/state/worker.omp-started" \
    FM_OMP_PRIMARY_FUNCTIONS_ONLY=1 \
    bash -c '. "$1/tests/fm-omp-primary.test.sh"; test_native_omp_merged_wakes_all_consumed' _ "$ROOT" 2>&1 ) || status=$?
  kill "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  expect_code 0 "$status" "inherited-doorbell suite fixture run: $out"
  [ -f "$marker" ] || fail "an inherited FM_OMP_TASK_DOORBELL_READY file was deleted by an OMP primary test run"
  [ "$(cat "$marker")" = "$owner" ] || fail "an inherited FM_OMP_TASK_DOORBELL_READY file was rewritten by an OMP primary test run"
  pass "OMP primary tests scrub inherited FM_OMP_TASK_* handshake paths, so a worker's ready marker survives"
}

# A check close names a live condition, so unlike a one-shot signal its row can
# be acknowledged away without anyone presenting it - exactly what happens when
# a Communication Officer request arrives while main is inside a long handling
# episode. The covering episode must release it at the boundary that closes the
# episode, and must stay silent when the episode's own drain already presented
# it or when its inbox record is gone.
test_native_omp_suppressed_check_redelivers_at_episode_close() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-check-release)
  : > "$fixture/config/ext-bridge"
  printf 'test-secret\n' > "$fixture/config/ext-secret"
  chmod 600 "$fixture/config/ext-secret"
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    cat "$state/close-$count" 2>/dev/null || printf 'signal: close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  // No supervision branch: every ordinary actionable close falls back to main.
  sendMessage(message) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push(String(message.content ?? ""));
  },
};
const queue = `${state}/.wake-queue`;
const seqFile = `${state}/.wake-queue.seq`;
let seq = 0;
const rows = new Map();
const appendRow = (kind, key) => {
  seq += 1;
  const line = `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}`;
  rows.set(seq, line);
  writeFileSync(seqFile, `${seq}\n`);
  appendFileSync(queue, `${line}\n`);
};
const ackThrough = (cutoff) => {
  for (const [s, line] of rows) if (s <= cutoff) rows.delete(s);
  writeFileSync(queue, [...rows.values()].map((line) => `${line}\n`).join(""));
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const consumeWake = (content) => handlers.get("message_start")({ message: { role: "user", content } });
// Close the cycle that is live right now with <text>, and wait for its successor.
const closeNow = async (text) => {
  const live = count();
  writeFileSync(`${state}/close-${live}`, `${text}\n`);
  writeFileSync(`${state}/wake-now-${live}`, "go\n");
  await waitFor(() => count() > live, `successor arm after ${text}`);
};
const inbox = `${state}/ext-inbox`;
mkdirSync(inbox, { recursive: true, mode: 0o700 });
const pendingRequest = (slug) => writeFileSync(
  `${inbox}/${slug}.json`,
  JSON.stringify({ schema_version: 1, slug, request_id: `discord:1:2:3:${slug.slice(0, 12)}`, platform: "discord", recorded_at: 1700000000 }),
  { mode: 0o600 },
);
const slugReplay = "a".repeat(64);
const slugPresented = "b".repeat(64);
const slugAnswered = "c".repeat(64);
pendingRequest(slugReplay);

writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?checks=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// One signal close falls back to main and main starts handling it; the episode
// stays open until a turn boundary finds the queue drained.
appendRow("signal", "crew-one.turn-ended");
await closeNow("signal: fallback-close-one");
await waitFor(() => wakes.length === 1, "fallback wake for the handling episode");
consumeWake(wakes[0]);

// A request close arrives mid-episode: it must not preempt the handler.
appendRow("check", `ext-request:${slugReplay}`);
await closeNow(`check: ext-request ${slugReplay}`);
await sleep(300);
if (wakes.length !== 1) throw new Error(`the request preempted the open episode: ${wakes.length} wakes`);

// The unrelated acknowledgement empties the queue - the sequence that used to
// cover the request silently. The boundary must deliver it instead.
ackThrough(999);
await handlers.get("turn_end")({});
await waitFor(() => wakes.length === 2, "re-delivery after the covering episode closed");
if (!wakes[1].includes(`check: ext-request ${slugReplay}`)) throw new Error(`re-delivered the wrong close: ${wakes[1]}`);
consumeWake(wakes[1]);
mkdirSync(`${state}/.ext-presented`, { recursive: true, mode: 0o700 });
writeFileSync(`${state}/.ext-presented/${slugReplay}`, "");

// A request whose drain already presented it is finished, not repeated.
pendingRequest(slugPresented);
appendRow("check", `ext-request:${slugPresented}`);
await closeNow(`check: ext-request ${slugPresented}`);
await sleep(300);
if (wakes.length !== 2) throw new Error(`the presented request preempted the episode: ${wakes.length} wakes`);
mkdirSync(`${state}/.ext-presented`, { recursive: true, mode: 0o700 });
for (const slug of [slugReplay, slugPresented]) writeFileSync(`${state}/.ext-presented/${slug}`, "");
ackThrough(999);
await handlers.get("turn_end")({});
await sleep(300);
if (wakes.length !== 2) throw new Error(`a request already presented by the drain was repeated: ${wakes.length} wakes`);

// A request answered while it was suppressed is also finished, not repeated.
appendRow("signal", "crew-two.turn-ended");
await closeNow("signal: fallback-close-two");
await waitFor(() => wakes.length === 3, "second handling episode");
consumeWake(wakes[2]);
pendingRequest(slugAnswered);
appendRow("check", `ext-request:${slugAnswered}`);
await closeNow(`check: ext-request ${slugAnswered}`);
await sleep(300);
if (wakes.length !== 3) throw new Error(`the answered request preempted the episode: ${wakes.length} wakes`);
rmSync(`${inbox}/${slugAnswered}.json`);
for (const slug of [slugReplay, slugPresented]) writeFileSync(`${state}/.ext-presented/${slug}`, "");
ackThrough(999);
await handlers.get("turn_end")({});
await sleep(300);
if (wakes.length !== 3) throw new Error(`an already answered request was re-delivered: ${wakes.length} wakes`);

for (const [index, payload] of [
  `ext-request ${slugAnswered}; ext-request ${slugReplay}; +2 more (see EXT REQUESTS AWAITING ANSWER in the drain)`,
  `${state}/poll.check.sh: ext-request ${slugAnswered}; ext-request-overdue ${slugReplay} age=10m`,
].entries()) {
  rmSync(`${state}/.ext-presented/${slugReplay}`, { force: true });
  const before = wakes.length;
  appendRow("signal", `shape-${index}.turn-ended`);
  await closeNow(`signal: shape-${index}`);
  await waitFor(() => wakes.length === before + 1, "producer-shape handling episode");
  consumeWake(wakes[before]);
  appendRow("check", `ext-request:${slugReplay}`);
  await closeNow(`check: ${payload}`);
  await sleep(300);
  if (wakes.length !== before + 1) throw new Error("producer shape preempted the episode");
  ackThrough(999);
  await handlers.get("turn_end")({});
  await waitFor(() => wakes.length === before + 2, "producer-shape episode release");
  if (!wakes[before + 1].includes(payload)) throw new Error("wrong producer shape released");
  consumeWake(wakes[before + 1]);
  for (const slug of [slugReplay, slugPresented]) writeFileSync(`${state}/.ext-presented/${slug}`, "");
  await handlers.get("turn_end")({});
}

for (const [index, payload] of [
  `ext-request ${"d".repeat(64)}; ext-request ${"e".repeat(64)}; +1 more (see EXT REQUESTS AWAITING ANSWER in the drain)`,
  `${state}/poll.check.sh: ext-request ${"d".repeat(64)}\ncheck: ${state}/poll.check.sh: ext-request ${"f".repeat(64)}`,
].entries()) {
  const retained = ["d".repeat(64), "e".repeat(64)];
  const omitted = "f".repeat(64);
  for (const slug of [...retained, omitted]) pendingRequest(slug);
  rmSync(`${state}/.ext-presented/${omitted}`, { force: true });
  const before = wakes.length;
  appendRow("signal", `truncated-${index}.turn-ended`);
  await closeNow(`signal: truncated-${index}`);
  await waitFor(() => wakes.length === before + 1, "truncated handling episode");
  consumeWake(wakes[before]);
  appendRow("check", `ext-request:${omitted}`);
  await closeNow(`check: ${payload}`);
  await closeNow("check: unrelated PR poll");
  for (const slug of retained) rmSync(`${inbox}/${slug}.json`);
  await sleep(300);
  if (wakes.length !== before + 1) throw new Error("truncated payload preempted the episode");
  ackThrough(999);
  await handlers.get("turn_end")({});
  await waitFor(() => wakes.length === before + 2, "omitted request release");
  await sleep(300);
  if (wakes.length !== before + 2) throw new Error("boundary delivered more than one wake");
  if (!wakes[before + 1].includes(payload.split("\n")[0])) throw new Error("wrong truncated close released");
  consumeWake(wakes[before + 1]);
  for (const slug of [slugReplay, slugPresented, omitted]) writeFileSync(`${state}/.ext-presented/${slug}`, "");
  await handlers.get("turn_end")({});
  await sleep(300);
  if (wakes.length !== before + 2) throw new Error("unrelated check released for an ext request");
  rmSync(`${inbox}/${omitted}.json`);
}

{
  const pending = "9".repeat(64);
  pendingRequest(pending);
  const before = wakes.length;
  appendRow("signal", "path-check.turn-ended");
  await closeNow("signal: path-check-episode");
  await waitFor(() => wakes.length === before + 1, "path-check handling episode");
  consumeWake(wakes[before]);
  appendRow("check", "pr-merged");
  await closeNow("check: state/fm-ext-request-redeliver.check.sh: merged");
  await sleep(300);
  if (wakes.length !== before + 1) throw new Error("path check preempted the episode");
  ackThrough(999);
  await handlers.get("turn_end")({});
  await sleep(500);
  if (wakes.length !== before + 1) throw new Error("script path caused request redelivery");
  rmSync(`${inbox}/${pending}.json`);
}

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-check-release-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP suppressed check re-delivery at episode close"
  assert_contains "$out" omp-check-release-ok "OMP check release failed: $out"
  pass "OMP releases a suppressed check close when its episode closes, and only then"
}

# An idle-main injection opens an agent-initiated turn that emits no
# before_agent_start, so consumption must come from turn_start or the wake's
# own custom-role message_start. Regression for the wedge where one such send
# left mainFallbackWakeInFlight set forever and suppressed every later wake.
test_native_omp_idle_main_wake_consumption_and_stale_bound() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-idle-wake-consume)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    printf 'signal: idle-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const episodeFile = `${state}/extensions/omp-primary-watch/main-fallback-episode.state`;
const handlers = new Map();
const wakes = [];
// suppressConsume models the runtime surface that reports the wedge: the
// injection is accepted but no turn_start, message_start, or
// before_agent_start ever names it.
let suppressConsume = false;
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message) {
    if (message?.customType !== "firstmate-watcher-wake") return;
    wakes.push(String(message.content ?? ""));
    if (suppressConsume) return;
    // An idle main starts an agent-initiated turn: turn_start and the injected
    // custom-role message_start of that message fire, before_agent_start never
    // does.
    handlers.get("turn_start")?.({ type: "turn_start" }, context);
    handlers.get("message_start")?.({
      type: "message_start",
      message: { role: "custom", customType: "firstmate-watcher-wake", content: message.content },
    });
  },
};
const queue = `${state}/.wake-queue`;
const seqFile = `${state}/.wake-queue.seq`;
let seq = 0;
const rows = new Map();
const appendRow = (kind, key) => {
  seq += 1;
  const line = `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}`;
  rows.set(seq, line);
  writeFileSync(seqFile, `${seq}\n`);
  appendFileSync(queue, `${line}\n`);
};
const drainAll = () => {
  rows.clear();
  writeFileSync(queue, "");
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const episodeState = () => existsSync(episodeFile) ? readFileSync(episodeFile, "utf8") : "";
const episodeField = (name) => (episodeState().match(new RegExp(`^${name}=(.*)$`, "m")) || [])[1] ?? "";

writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?idle-consume=${Date.now()}`);
module.default(api);
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// Leg 1: an idle-main wake is consumed by its own turn boundary signals alone
// (no before_agent_start), and the episode mirror lands on disk.
appendRow("signal", "crew-a.turn-ended");
writeFileSync(`${state}/wake-now-1`, "go\n");
await waitFor(() => wakes.length === 1 && count() === 2, "idle-main fallback wake and successor");
if (!wakes[0].includes("signal: idle-close-1")) throw new Error(`first idle wake mismatched its close: ${wakes[0]}`);
await waitFor(() => episodeState() !== "", "persisted episode state");
if (episodeField("in_flight") !== "0") throw new Error(`idle wake was not consumed by turn_start: ${episodeState()}`);
if (Number(episodeField("in_flight_sent_at_ms")) <= 0 || Number(episodeField("last_consume_at_ms")) <= 0) {
  throw new Error(`episode state lost its send/consume timestamps: ${episodeState()}`);
}
drainAll();
await handlers.get("turn_end")({ type: "turn_end" }, context);
await sleep(100);

// Leg 2: wedge - the next idle send is accepted but every consumption signal
// is dropped. The first boundary counts it; the second must clear it and let
// the rows-outlived successor fire.
suppressConsume = true;
appendRow("signal", "crew-b.turn-ended");
writeFileSync(`${state}/wake-now-2`, "go\n");
await waitFor(() => wakes.length === 2 && count() === 3, "wedged idle-main fallback wake");
await sleep(50);
if (episodeField("in_flight") !== "1") throw new Error(`wedged wake was not persisted in-flight: ${episodeState()}`);
await handlers.get("turn_end")({ type: "turn_end" }, context);
await sleep(150);
if (wakes.length !== 2) throw new Error(`a successor fired before the stale bound: ${wakes.length}`);
if (episodeField("in_flight_turn_ends") !== "1") throw new Error(`boundary count was not persisted: ${episodeState()}`);
suppressConsume = false;
await handlers.get("turn_end")({ type: "turn_end" }, context);
await waitFor(() => wakes.length === 3, "stale in-flight bound did not release one successor");
if (!wakes[2].includes("wakes remain queued")) throw new Error(`stale-bound successor carried the wrong wake: ${wakes[2]}`);
drainAll();
await handlers.get("turn_end")({ type: "turn_end" }, context);
await sleep(150);
if (episodeField("in_flight") !== "0") throw new Error(`cleared marker still persisted in-flight: ${episodeState()}`);

// Leg 3: after the wedge clears, an ordinary close must inject again instead
// of staying suppressed behind the stale marker.
appendRow("signal", "crew-c.turn-ended");
writeFileSync(`${state}/wake-now-3`, "go\n");
await waitFor(() => wakes.length === 4 && count() === 4, "post-wedge close injection");
if (!wakes[3].includes("signal: idle-close-3")) throw new Error(`post-wedge wake mismatched its close: ${wakes[3]}`);
drainAll();
await handlers.get("turn_end")({ type: "turn_end" }, context);
await sleep(150);

// Leg 4: a wedged marker over a fully drained queue clears at a single
// boundary and the next close injects immediately.
suppressConsume = true;
appendRow("signal", "crew-d.turn-ended");
writeFileSync(`${state}/wake-now-4`, "go\n");
await waitFor(() => wakes.length === 5 && count() === 5, "second wedged idle-main wake");
drainAll();
await handlers.get("turn_end")({ type: "turn_end" }, context);
await sleep(150);
appendRow("signal", "crew-e.turn-ended");
writeFileSync(`${state}/wake-now-5`, "go\n");
await waitFor(() => wakes.length === 6, "close after a drained-queue wedge was still suppressed");
if (!wakes[5].includes("signal: idle-close-5")) throw new Error(`post-drain wake mismatched its close: ${wakes[5]}`);

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-idle-wake-consume-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP idle-main wake consumption"
  assert_contains "$out" omp-idle-wake-consume-ok "OMP idle-main wake stayed suppressed or unbounded: $out"
  pass "OMP idle-main wakes consume at turn_start and a stale in-flight marker is bounded"
}

# An accepted-but-never-consumed in-flight wake (OMP queues a hidden next-turn
# send while main is streaming and no turn ever starts for it) must not suppress
# later main-bound wakes forever: once the marker outlives
# FM_WATCH_MAIN_WAKE_INFLIGHT_BOUND_MS, the next main-bound close retires it and
# re-delivers through the turn-forcing follow-up path, at most one forced send
# per bound interval. No branch accepts offers here - this is the
# latched-branch equivalent where main owns every wake.
test_native_omp_unconsumed_inflight_wake_forces_turn_after_bound() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-inflight-bound)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    printf 'signal: bound-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_WATCH_MAIN_WAKE_INFLIGHT_BOUND_MS=2500 \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const episodeFile = `${state}/extensions/omp-primary-watch/main-fallback-episode.state`;
const handlers = new Map();
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  // No branch accepts dispatch offers, and this mock never emits turn_start or
  // message_start for a wake: it models a streaming main where OMP queues the
  // hidden next-turn send without starting a turn, so every consumption signal
  // is dropped while the in-flight marker stays set.
  sendMessage(message, options) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push({ content: String(message.content ?? ""), options });
  },
};
const queue = `${state}/.wake-queue`;
const seqFile = `${state}/.wake-queue.seq`;
let seq = 0;
const rows = new Map();
const appendRow = (kind, key) => {
  seq += 1;
  const line = `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}`;
  rows.set(seq, line);
  writeFileSync(seqFile, `${seq}\n`);
  appendFileSync(queue, `${line}\n`);
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const episodeState = () => existsSync(episodeFile) ? readFileSync(episodeFile, "utf8") : "";
const episodeField = (name) => (episodeState().match(new RegExp(`^${name}=(.*)$`, "m")) || [])[1] ?? "";
const deliverAs = (wake) => wake?.options?.deliverAs ?? "";
const triggersTurn = (wake) => wake?.options?.triggerTurn === true;

writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?inflight-bound=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// Close 1: the hidden next-turn wake is accepted and stays in flight forever
// because no consumption event ever surfaces.
appendRow("signal", "crew-a.turn-ended");
writeFileSync(`${state}/wake-now-1`, "go\n");
await waitFor(() => wakes.length === 1 && count() === 2, "first in-flight fallback wake");
if (!wakes[0].content.includes("signal: bound-close-1")) throw new Error(`first wake mismatched its close: ${wakes[0].content}`);
if (deliverAs(wakes[0]) !== "nextTurn" || !triggersTurn(wakes[0])) {
  throw new Error(`first wake did not use hidden next-turn delivery: ${JSON.stringify(wakes[0].options)}`);
}
await waitFor(() => episodeField("in_flight") === "1", "persisted in-flight marker");
const firstToken = episodeField("in_flight_token");
const firstSentAt = Number(episodeField("in_flight_sent_at_ms"));
if (!firstToken || !(firstSentAt > 0)) throw new Error(`episode state lost its in-flight evidence: ${episodeState()}`);

// Close 2 lands well inside the bound: coalescing is unchanged before it and
// stays suppressed behind the in-flight marker.
appendRow("signal", "crew-b.turn-ended");
writeFileSync(`${state}/wake-now-2`, "go\n");
await waitFor(() => count() === 3, "successor arm after the second close");
await sleep(300);
if (wakes.length !== 1) throw new Error(`a second wake was injected inside the bound: ${wakes.length}`);

// Close 3 lands after the bound: the unconsumed marker is stale, so the core
// retires it and re-delivers through the forced follow-up path.
await sleep(2800);
appendRow("signal", "crew-c.turn-ended");
writeFileSync(`${state}/wake-now-3`, "go\n");
await waitFor(() => wakes.length === 2 && count() === 4, "forced follow-up wake after the in-flight bound");
if (!wakes[1].content.includes("signal: bound-close-3")) throw new Error(`forced wake mismatched its close: ${wakes[1].content}`);
if (deliverAs(wakes[1]) !== "followUp" || !triggersTurn(wakes[1])) {
  throw new Error(`stale in-flight wake was not re-delivered as a forced follow-up: ${JSON.stringify(wakes[1].options)}`);
}
await waitFor(() => episodeField("in_flight") === "1" && episodeField("in_flight_token") !== firstToken, "replaced in-flight marker");
if (Number(episodeField("in_flight_sent_at_ms")) <= firstSentAt) {
  throw new Error(`the stale marker was not replaced by a newer send: ${episodeState()}`);
}

// Close 4 immediately after the forced send is suppressed again: at most one
// forced delivery per bound interval, never a re-send tight loop.
appendRow("signal", "crew-d.turn-ended");
writeFileSync(`${state}/wake-now-4`, "go\n");
await waitFor(() => count() === 5, "successor arm after the fourth close");
await sleep(300);
if (wakes.length !== 2) throw new Error(`a tight re-send loop fired inside the bound: ${wakes.length}`);

// Recovery is not one-shot: once the forced wake own bound also expires, the
// next close forces one more follow-up, so an episode can never wedge forever.
await sleep(2800);
appendRow("signal", "crew-e.turn-ended");
writeFileSync(`${state}/wake-now-5`, "go\n");
await waitFor(() => wakes.length === 3 && count() === 6, "second forced follow-up after the renewed bound");
if (!wakes[2].content.includes("signal: bound-close-5")) throw new Error(`renewed forced wake mismatched its close: ${wakes[2].content}`);
if (deliverAs(wakes[2]) !== "followUp" || !triggersTurn(wakes[2])) {
  throw new Error(`the renewed in-flight wake was not re-delivered as a forced follow-up: ${JSON.stringify(wakes[2].options)}`);
}

// Every durable queue row is untouched: rows leave only through a drain
// acknowledgement, never through marker bookkeeping.
const durableRows = readFileSync(queue, "utf8");
if (durableRows !== [...rows.values()].map((line) => `${line}\n`).join("")) {
  throw new Error(`in-flight bookkeeping rewrote the durable queue: ${durableRows}`);
}

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-inflight-bound-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP unconsumed in-flight wake bound"
  assert_contains "$out" omp-inflight-bound-ok "an unconsumed in-flight wake suppressed later wakes past its bound: $out"
  pass "OMP forces a turn after an unconsumed in-flight wake outlives its bound"
}

# 2026-11-27 wake stall: OMP staged a hidden next-turn wake behind a streaming
# run and raised before_agent_start 2 ms later, which the core recorded as
# consumption and used to clear the in-flight marker. The wake never entered a
# model turn and no terminal agent_end followed, so the episode stayed open and
# suppressed 34 later main-bound closes for 90 minutes: no escape hatch keyed on
# model entry. A hand-off consumed without its own message_start past the bound
# must force one turn-forcing follow-up; a hand-off that did enter a turn keeps
# today's suppression.
test_native_omp_unentered_handoff_forces_turn_after_bound() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-unentered-handoff)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    printf 'check: check-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_WATCH_MAIN_WAKE_INFLIGHT_BOUND_MS=2500 \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const episodeFile = `${state}/extensions/omp-primary-watch/main-fallback-episode.state`;
const ledgerFile = `${state}/extensions/omp-primary-watch/main-wake-deliveries.log`;
const handlers = new Map();
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  // The runtime accepts the hidden send and raises nothing on its own: the
  // driver decides which consumption events it emits, so the stranded path is
  // modeled exactly.
  sendMessage(message, options) {
    if (message?.customType === "firstmate-watcher-wake") {
      wakes.push({ content: String(message.content ?? ""), options, details: message.details });
    }
  },
};
const queue = `${state}/.wake-queue`;
const seqFile = `${state}/.wake-queue.seq`;
let seq = 0;
const appendRow = (kind, key) => {
  seq += 1;
  appendFileSync(queue, `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}\n`);
  writeFileSync(seqFile, `${seq}\n`);
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const episodeState = () => existsSync(episodeFile) ? readFileSync(episodeFile, "utf8") : "";
const episodeField = (name) => (episodeState().match(new RegExp(`^${name}=(.*)$`, "m")) || [])[1] ?? "";
const ledger = () => existsSync(ledgerFile) ? readFileSync(ledgerFile, "utf8") : "";
const ledgerRows = (event, ...fields) => ledger().split("\n").filter((line) => {
  const cells = line.split("\t");
  return cells[1] === event && fields.every((field) => cells.includes(field));
});
const deliverAs = (wake) => wake?.options?.deliverAs ?? "";
const triggersTurn = (wake) => wake?.options?.triggerTurn === true;
const enterTurn = (wake) => handlers.get("message_start")({
  type: "message_start",
  message: { role: "custom", customType: "firstmate-watcher-wake", content: wake.content, details: wake.details },
});
function expectRetirements(...retired) {
  const rows = ledgerRows("consumed", "by=unentered-bound");
  if (rows.length !== retired.length || retired.some(({ details }, i) => {
    const cells = rows[i].split("\t");
    return !details?.wakeId || !details?.close || !cells.includes(`wake=${details.wakeId}`) ||
      !cells.includes(`close=${details.close}`) || cells.some((cell) => /^(stranded_close|reason)=/.test(cell));
  })) throw new Error(`the ledger did not retire the stranded deliveries: ${ledger()}`);
}

writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?unentered-bound=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// Close 1 opens the episode through the ordinary hidden next-turn send.
appendRow("check", "crew-a.turn-ended");
writeFileSync(`${state}/wake-now-1`, "go\n");
await waitFor(() => wakes.length === 1 && count() === 2, "first fallback wake");
if (!wakes[0].content.includes("check: check-close-1")) throw new Error(`first wake mismatched its close: ${wakes[0].content}`);
if (deliverAs(wakes[0]) !== "nextTurn" || !triggersTurn(wakes[0])) {
  throw new Error(`first wake did not use hidden next-turn delivery: ${JSON.stringify(wakes[0].options)}`);
}

// The runtime stages the send and raises before_agent_start; the wake itself
// never enters a model turn (no message_start). Only a non-terminal agent_end
// follows, so main never goes idle.
await handlers.get("before_agent_start")({ prompt: wakes[0].content }, context);
if (episodeField("in_flight") !== "0") throw new Error(`the hand-off was not consumed: ${episodeState()}`);
if (!(Number(episodeField("last_consume_at_ms")) > 0)) throw new Error(`consumption time was not recorded: ${episodeState()}`);
await handlers.get("agent_end")({ willContinue: true }, context);

// Past the bound with no entered-turn evidence, the next check close must
// force a turn instead of hiding behind the open episode.
await sleep(2800);
appendRow("check", "crew-b.turn-ended");
writeFileSync(`${state}/wake-now-2`, "go\n");
await waitFor(() => wakes.length === 2 && count() === 3, "forced follow-up after the unentered bound");
if (!wakes[1].content.includes("check: check-close-2")) throw new Error(`forced wake mismatched its close: ${wakes[1].content}`);
if (deliverAs(wakes[1]) !== "followUp" || !triggersTurn(wakes[1])) {
  throw new Error(`the unentered hand-off was not re-delivered as a forced follow-up: ${JSON.stringify(wakes[1].options)}`);
}
expectRetirements(wakes[0]);

await handlers.get("before_agent_start")({ prompt: wakes[1].content }, context);
if (episodeField("in_flight") !== "0") throw new Error(`the forced hand-off was not consumed: ${episodeState()}`);
appendRow("check", "crew-c.turn-ended");
writeFileSync(`${state}/wake-now-3`, "go\n");
await waitFor(() => ledgerRows("suppressed", "reason=check: check-close-3", "behind=episode").length === 1,
  "third close suppressed behind the episode inside the renewed bound");
if (wakes.length !== 2) throw new Error(`a second forced send fired inside the renewed bound: ${wakes.length}`);
expectRetirements(wakes[0]);

await handlers.get("turn_start")({ type: "turn_start" }, context);
await enterTurn(wakes[0]);
if (ledgerRows("turn", `wake=${wakes[0].details.wakeId}`, `close=${wakes[0].details.close}`).length !== 1) {
  throw new Error(`the late entry was not attributed to the first delivery: ${ledger()}`);
}
await sleep(2800);
appendRow("check", "crew-d.turn-ended");
writeFileSync(`${state}/wake-now-4`, "go\n");
await waitFor(() => wakes.length === 3, "forced follow-up after a late entry by the older wake");
if (!wakes[2].content.includes("check: check-close-4") || deliverAs(wakes[2]) !== "followUp" || !triggersTurn(wakes[2])) {
  throw new Error(`the latest unentered wake did not force the fourth close through: ${JSON.stringify(wakes[2])}`);
}
expectRetirements(wakes[0], wakes[1]);

await enterTurn(wakes[2]);
if (episodeField("in_flight") !== "0") throw new Error(`the forced hand-off was not consumed on entry: ${episodeState()}`);
await sleep(2800);
appendRow("check", "crew-e.turn-ended");
writeFileSync(`${state}/wake-now-5`, "go\n");
await waitFor(() => ledgerRows("suppressed", "reason=check: check-close-5", "behind=episode").length === 1,
  "fifth close suppressed after the latest wake entered its own turn");
if (wakes.length !== 3) throw new Error(`a hand-off that entered its turn still forced a send: ${wakes.length}`);
expectRetirements(wakes[0], wakes[1]);

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-unentered-bound-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP unentered hand-off bound"
  assert_contains "$out" omp-unentered-bound-ok "an unentered hand-off suppressed later wakes past its bound: $out"
  pass "OMP forces a turn for a consumed hand-off that never entered its model turn"
}

# 2026-11-20 idle gap: a main-fallback episode opened by a wake main never
# acknowledged kept suppressing every later close - two Discord requests and
# their overdue reminders included - while main sat idle at the prompt. An idle
# main has no active handler for coalescing to protect, so the next close after
# a terminal agent_end must force a turn; while a run is live, coalescing holds.
test_native_omp_idle_main_hears_wake_behind_open_episode() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-idle-episode)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    printf 'signal: idle-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message, options) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push({ content: String(message.content ?? ""), options });
  },
};
let seq = 0;
const appendRow = (key) => {
  seq += 1;
  writeFileSync(`${state}/.wake-queue.seq`, `${seq}\n`);
  appendFileSync(`${state}/.wake-queue`, `0\t${seq}\tsignal\t${key}\tsignal: ${key}\n`);
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const forced = (wake) => wake?.options?.deliverAs === "followUp" && wake?.options?.triggerTurn === true;
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?idle-episode=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// The incident shape: OMP stages the hidden wake behind a streaming run and
// raises before_agent_start, the run ends, and nobody acknowledges the row.
appendRow("crew-one.turn-ended");
writeFileSync(`${state}/wake-now-1`, "go\n");
await waitFor(() => wakes.length === 1 && count() === 2, "first fallback wake");
await handlers.get("before_agent_start")({ prompt: wakes[0].content }, context);
await handlers.get("turn_start")({ type: "turn_start" }, context);
await handlers.get("turn_end")({ type: "turn_end" }, context);
await handlers.get("agent_end")({ type: "agent_end", messages: [], willContinue: false }, context);

// Main is idle with the episode still open: the next close must be heard.
appendRow("crew-two.turn-ended");
writeFileSync(`${state}/wake-now-2`, "go\n");
await waitFor(() => count() === 3, "successor arm after the idle close");
await waitFor(() => wakes.length === 2, "idle main hears the close behind the open episode");
if (!wakes[1].content.includes("signal: idle-close-2")) throw new Error(`idle wake mismatched its close: ${wakes[1].content}`);
if (!forced(wakes[1])) throw new Error(`idle wake did not force a turn: ${JSON.stringify(wakes[1].options)}`);

// Negative controls: while a run is live, or about to continue, coalescing
// still protects the active handler.
await handlers.get("turn_start")({ type: "turn_start" }, context);
appendRow("crew-three.turn-ended");
writeFileSync(`${state}/wake-now-3`, "go\n");
await waitFor(() => count() === 4, "successor arm after the busy close");
await sleep(300);
if (wakes.length !== 2) throw new Error(`a close preempted a live run: ${wakes.length} wakes`);
await handlers.get("turn_end")({ type: "turn_end" }, context);
await handlers.get("agent_end")({ type: "agent_end", messages: [], willContinue: true }, context);
appendRow("crew-four.turn-ended");
writeFileSync(`${state}/wake-now-4`, "go\n");
await waitFor(() => count() === 5, "successor arm after the continuing close");
await sleep(300);
if (wakes.length !== 2) throw new Error(`a close preempted a scheduled continuation: ${wakes.length} wakes`);

// The inverse order: closes coalesced during the run, which then ends with
// its rows unread and no further close arriving. Settlement itself must force
// exactly one delivery for the newest of them.
await handlers.get("agent_end")({ type: "agent_end", messages: [], willContinue: false }, context);
await waitFor(() => wakes.length === 3, "settlement force-delivers a close coalesced during the run");
if (!wakes[2].content.includes("signal: idle-close-4")) throw new Error(`settlement delivered the wrong close: ${wakes[2].content}`);
if (!forced(wakes[2])) throw new Error(`settlement delivery did not force a turn: ${JSON.stringify(wakes[2].options)}`);

// That forced turn also ends without acknowledging; with no close newer than
// the forced hand-off, a second settlement forces nothing.
await handlers.get("turn_start")({ type: "turn_start" }, context);
await handlers.get("turn_end")({ type: "turn_end" }, context);
await handlers.get("agent_end")({ type: "agent_end", messages: [], willContinue: false }, context);
await sleep(300);
if (wakes.length !== 3) throw new Error(`settlement re-forced an already presented batch: ${wakes.length} wakes`);

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-idle-episode-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP idle main behind an open episode"
  assert_contains "$out" omp-idle-episode-ok "an idle main stayed deaf behind an open fallback episode: $out"
  pass "OMP forces a turn for a close that arrives while main is idle behind an open episode"
}

# Settlement edges of the idle fix: a wake staged but never consumed before
# the run ended must not keep the next close suppressed; settlement delivers
# the newest coalesced close even when an older Communication Officer check is
# also waiting; and a settlement that lands while a delivery run restores a
# watcher for a close the branch then takes silently is replayed, not lost.
test_native_omp_settlement_edges() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-settlement-edges)
  : > "$fixture/config/ext-bridge"
  printf 'test-secret\n' > "$fixture/config/ext-secret"
  chmod 600 "$fixture/config/ext-secret"
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
if [ -e "$state/slow-$count" ]; then
  while [ ! -e "$state/release-$count" ]; do sleep 0.02; done
fi
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    cat "$state/close-$count" 2>/dev/null || printf 'signal: settle-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_OMP_ARM_READY_TIMEOUT_MS=20000 \
    node --input-type=module 2>&1 <<'JS'
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const wakes = [];
const offers = [];
const api = {
  zod: { object: () => ({}) },
  // A branch double that honours the dispatch contract: it may only take an
  // offer the adapter marked eligible, and it takes only the restoring close.
  events: {
    emit(name, offer) {
      if (name !== "fm-branch-supervision:dispatch" || !offer.eligible || !offer.message.includes("branch-eligible")) return;
      offers.push(offer.message);
      offer.accept(new Promise(() => {}));
    },
  },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message, options) {
    if (message?.customType === "firstmate-watcher-wake") wakes.push({ content: String(message.content ?? ""), options });
  },
};
let seq = 0;
const appendRow = (kind, key) => {
  seq += 1;
  writeFileSync(`${state}/.wake-queue.seq`, `${seq}\n`);
  appendFileSync(`${state}/.wake-queue`, `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}\n`);
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 1000; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}: ${JSON.stringify(wakes.map((wake) => wake.content.split("\n")[0]))}`);
}
const forced = (wake) => wake?.options?.deliverAs === "followUp" && wake?.options?.triggerTurn === true;
// Close the live watcher with the given line, then wait for its successor arm.
const closeWith = async (line) => {
  const live = count();
  if (line) writeFileSync(`${state}/close-${live}`, `${line}\n`);
  writeFileSync(`${state}/wake-now-${live}`, "go\n");
  await waitFor(() => count() > live, `successor arm after close ${live}`);
};
const turn = (name) => handlers.get(name)({ type: name }, context);
const settle = () => handlers.get("agent_end")({ type: "agent_end", messages: [], willContinue: false }, context);
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?settlement-edges=${Date.now()}`);
module.default(api);
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
// Every signal row maps to a task with a project, so offers are genuinely
// eligible under the scopeForUnreadWake contract.
for (const task of ["crew-a", "crew-b", "crew-c", "crew-d", "crew-e"]) {
  writeFileSync(`${state}/${task}.meta`, `project=demo\nwindow=default:w1:${task}\n`);
}
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// A: the first wake is staged but never consumed before the run ends.
appendRow("signal", "crew-a.turn-ended");
await closeWith("");
await waitFor(() => wakes.length === 1, "first fallback wake");
await settle();
appendRow("signal", "crew-b.turn-ended");
await closeWith("");
await waitFor(() => wakes.length === 2, "idle main hears a close behind an unconsumed wake");
if (!forced(wakes[1])) throw new Error(`idle close behind an in-flight wake was not forced: ${JSON.stringify(wakes[1].options)}`);
await turn("turn_start");

// B: an older check and a newer signal coalesce; settlement picks the newer.
const slug = "d".repeat(64);
mkdirSync(`${state}/ext-inbox`, { recursive: true, mode: 0o700 });
writeFileSync(`${state}/ext-inbox/${slug}.json`, JSON.stringify({ schema_version: 1, slug, request_id: "discord:1:2:3:4", platform: "discord", recorded_at: 1700000000 }), { mode: 0o600 });
appendRow("check", `ext-request:${slug}`);
await closeWith(`check: ext-request ${slug}`);
appendRow("signal", "crew-c.turn-ended");
await closeWith("signal: newest-signal");
await sleep(300);
if (wakes.length !== 2) throw new Error(`a close preempted the live run: ${wakes.length}`);
await turn("turn_end");
await settle();
await waitFor(() => wakes.length === 3, "settlement delivery for the mixed batch");
if (!wakes[2].content.includes("signal: newest-signal")) throw new Error(`settlement preferred an older close: ${wakes[2].content.split("\n")[0]}`);
await turn("turn_start");

// C: a newer close coalesces, then a branch-eligible close is mid-restore
// when the run settles; the branch takes it silently and the replayed
// settlement must still deliver the coalesced close.
appendRow("signal", "crew-d.turn-ended");
await closeWith("signal: coalesced-before-restore");
const slowArm = count() + 1;
writeFileSync(`${state}/slow-${slowArm}`, "slow\n");
appendRow("signal", "crew-e.turn-ended");
await closeWith("signal: branch-eligible restoring-close");
await turn("turn_end");
await settle();
await sleep(300);
if (wakes.length !== 3) throw new Error(`settlement delivered before restoration finished: ${wakes.length}`);
writeFileSync(`${state}/release-${slowArm}`, "go\n");
await waitFor(() => offers.length === 1, "branch takes the restored close");
await waitFor(() => wakes.length === 4, "replayed settlement delivers the coalesced close");
if (!wakes[3].content.includes("signal: coalesced-before-restore") || !forced(wakes[3])) {
  throw new Error(`replayed settlement sent the wrong close: ${wakes[3].content.split("\n")[0]} ${JSON.stringify(wakes[3].options)}`);
}

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-settlement-edges-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP settlement edges"
  assert_contains "$out" omp-settlement-edges-ok "an idle-fix settlement edge stayed silent: $out"
  pass "OMP idle fix retires unconsumed wakes, settles to the newest close, and replays settlement after restore"
}

# 2026-11-20 idle gap: a turn ended text-only on a fallback model after a
# provider refusal, with ten unacknowledged wake rows and two unanswered
# Discord requests, and the turn-end guard let it end because the watcher was
# healthy. Owed work - unacknowledged main-owned rows, or a request with no
# reply or only acks and no live task - must force one bounded continuation,
# ride a supervision continuation, and otherwise warn the captain.
test_native_omp_turn_end_with_unacked_wakes_continues_once() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-unacked-turn-end)
  write_queue_watcher "$fixture"
  cp "$ROOT/bin/fm-ext-overdue-lib.sh" "$ROOT/bin/fm-classify-lib.sh" "$ROOT/bin/fm-timeout-lib.sh" "$fixture/bin/"
  : > "$fixture/config/ext-bridge"
  printf 'test-secret\n' > "$fixture/config/ext-secret"
  chmod 600 "$fixture/config/ext-secret"
  cat > "$fixture/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
[ -e "${FM_STATE_OVERRIDE:?}/guard-down" ] || exit 0
printf 'guard says supervision is absent\n' >&2
exit 2
SH
  cat > "$fixture/bin/crew-state-stub.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
if [ -e "$state/slow-crew" ]; then
  sleep "$(cat "$state/slow-crew")"
  : > "$state/crew-finished"
fi
printf 'state: working (stub for %s)\n' "$1"
SH
  chmod +x "$fixture/bin/fm-turnend-guard.sh" "$fixture/bin/crew-state-stub.sh"
  FM_STATE_OVERRIDE="$fixture/state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_wake_append check ext-request:abc "ext-request abc"' _ "$fixture" \
    || fail "the OMP unacked fixture could not seed a durable wake row"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_CREW_STATE_BIN="$fixture/bin/crew-state-stub.sh" \
    node --input-type=module 2>&1 <<'JS'
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const notices = [];
const api = {
  zod: { object: () => ({}) },
  // OMP runs every handler registered for an event, as the adapter relies on.
  on(name, handler) { handlers.set(name, [...(handlers.get(name) ?? []), handler]); },
  registerCommand() {}, registerTool() {}, sendMessage() {},
};
const fire = async (name, event, ctx) => {
  let result;
  for (const handler of handlers.get(name) ?? []) result = await handler(event, ctx);
  return result;
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await new Promise((r) => setTimeout(r, 10)); }
  throw new Error(`timeout waiting for ${label}`);
}
const expectIncludes = (text, needles, label) => {
  for (const needle of needles) if (!String(text).includes(needle)) throw new Error(`${label} lacks ${needle}: ${text}`);
};
const slug = "a".repeat(64);
mkdirSync(`${state}/ext-inbox`, { recursive: true, mode: 0o700 });
mkdirSync(`${state}/ext-outbox`, { recursive: true, mode: 0o700 });
writeFileSync(`${state}/ext-inbox/${slug}.json`, JSON.stringify({ schema_version: 1, slug, request_id: "discord:1:2:3:4", platform: "discord", recorded_at: 1700000000 }), { mode: 0o600 });
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?unacked=${Date.now()}`);
module.default(api);
const context = {
  sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" },
  ui: { notify(message, level) { notices.push({ message, level }); } },
};
await fire("session_start", { type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");
const stop = (active) => fire("session_stop", {
  type: "session_stop", messages: [], turn_id: 1, session_id: "sess-one",
  stop_hook_active: active, signal: new AbortController().signal,
}, context);
const settle = () => fire("agent_end", { type: "agent_end", messages: [], willContinue: false }, context);

// A typed refusal, one unacknowledged row, and one request with no reply.
await fire("turn_start", { type: "turn_start" }, context);
await fire("message_end", { message: {
  role: "assistant", stopReason: "error", provider: "anthropic", model: "primary-model", content: [],
  errorMessage: "Cyber safeguards flagged this message.", stopDetails: { type: "refusal", category: "cyber" },
} }, context);
const first = await stop(false);
if (first?.continue !== true) throw new Error(`owed work let the turn end: ${JSON.stringify(first)}`);
expectIncludes(first.additionalContext, ["encoded:turn-end-guard:", "1 unacknowledged", "1 Communication Officer request", "bin/fm-wake-drain.sh", "A provider refusal occurred", "post a visible ack on any that has no reply yet"], "first continuation");
if (first.additionalContext.includes("Cyber") || first.additionalContext.includes("fallback")) {
  throw new Error(`continuation copied provider text or claimed a fallback: ${first.additionalContext}`);
}
if (notices.length !== 0) throw new Error(`the forced continuation warned early: ${JSON.stringify(notices)}`);

// The bounded second stop may end, but never silently; its own settle adds nothing.
if (await stop(true) !== undefined) throw new Error("the bounded second stop recursed");
if (notices.length !== 1 || notices[0].level !== "warning" || !notices[0].message.includes("1 unacknowledged")) {
  throw new Error(`the bounded stop with owed work was silent: ${JSON.stringify(notices)}`);
}
await settle();
if (notices.length !== 1) throw new Error(`a checked run warned twice: ${JSON.stringify(notices)}`);

// A settled run forgets its refusal, observed on the very next stop with the
// same never-replied request and no new assistant error.
await fire("turn_start", { type: "turn_start" }, context);
const later = await stop(false);
if (later?.continue !== true || later.additionalContext.includes("provider refusal")) {
  throw new Error(`a later run inherited a settled refusal: ${JSON.stringify(later)}`);
}
await settle();

// Ack-only request, empty queue, no live task: still owed.
writeFileSync(`${state}/.wake-queue`, "");
writeFileSync(`${state}/ext-outbox/${slug}.ack.1.receipt.json`, "{}\n", { mode: 0o600 });
await fire("turn_start", { type: "turn_start" }, context);
const ackOnly = await stop(false);
if (ackOnly?.continue !== true) throw new Error(`an ack-only request with no task let the turn end: ${JSON.stringify(ackOnly)}`);
expectIncludes(ackOnly.additionalContext, ["1 Communication Officer request"], "ack-only continuation");
if (ackOnly.additionalContext.includes("unacknowledged main wake")) throw new Error(`empty queue reported rows: ${ackOnly.additionalContext}`);

// The same ack with a live linked task is expected to stay unanswered.
writeFileSync(`${state}/task-x.meta`, `ext_request_slug=${slug}\n`);
if (await stop(false) !== undefined) throw new Error("an ack with a live linked task blocked the turn end");
rmSync(`${state}/task-x.meta`);

// Supervision down and work owed: the one continuation carries both.
writeFileSync(`${state}/guard-down`, "down\n");
const both = await stop(false);
if (both?.continue !== true) throw new Error(`watcher-down stop did not continue: ${JSON.stringify(both)}`);
expectIncludes(both.additionalContext, ["TURN WOULD END BLIND", "guard says supervision is absent", "1 Communication Officer request"], "combined continuation");
rmSync(`${state}/guard-down`);
await settle();

// A scan that outlives its budget after a refusal stays owed and keeps the
// visible-ack instruction, and the scan is left to finish instead of being
// killed mid-way through the live-task lookup.
writeFileSync(`${state}/slow-crew`, "17\n");
writeFileSync(`${state}/task-x.meta`, `ext_request_slug=${slug}\n`);
await fire("turn_start", { type: "turn_start" }, context);
await fire("message_end", { message: {
  role: "assistant", stopReason: "error", provider: "anthropic", model: "primary-model", content: [],
  errorMessage: "Cyber safeguards flagged this message.", stopDetails: { type: "refusal", category: "cyber" },
} }, context);
const slowStop = await stop(false);
if (slowStop?.continue !== true) throw new Error(`an unfinished scan let the turn end: ${JSON.stringify(slowStop)}`);
expectIncludes(slowStop.additionalContext, ["could not count", "A provider refusal occurred", "post a visible ack on any that has no reply yet"], "timed-out continuation");
for (let i = 0; i < 600 && !existsSync(`${state}/crew-finished`); i += 1) await new Promise((r) => setTimeout(r, 10));
if (!existsSync(`${state}/crew-finished`)) throw new Error("the timed-out scan was killed before its live-task lookup finished");
rmSync(`${state}/crew-finished`);
await settle();

// Away mode that starts while the scan runs hands delivery to the daemon:
// the stale result neither continues the turn nor warns.
{
  writeFileSync(`${state}/slow-crew`, "2\n");
  writeFileSync(`${state}/.wake-queue`, "0\t9\tsignal\tcrew-z.status\tsignal: crew-z.status\n");
  await fire("turn_start", { type: "turn_start" }, context);
  const raced = stop(false);
  await new Promise((r) => setTimeout(r, 500));
  writeFileSync(`${state}/.afk`, "afk\n");
  const beforeRace = notices.length;
  if (await raced !== undefined) throw new Error("a scan result outlived the session's custody");
  if (await stop(true) !== undefined || notices.length !== beforeRace) throw new Error("away-mode custody still warned");
  rmSync(`${state}/.afk`);
  rmSync(`${state}/slow-crew`);
  rmSync(`${state}/crew-finished`, { force: true });
  rmSync(`${state}/task-x.meta`);
  writeFileSync(`${state}/.wake-queue`, "");
  await settle();
}

// A terminal agent_end that no stop check preceded warns instead of ending silently.
await fire("turn_start", { type: "turn_start" }, context);
const beforeTerminal = notices.length;
await settle();
if (notices.length !== beforeTerminal + 1 || !notices.at(-1).message.includes("without its stop check")) {
  throw new Error(`terminal end without a stop check was silent: ${JSON.stringify(notices)}`);
}

// Away mode owns delivery; a session that does not own the lock cannot drain.
writeFileSync(`${state}/.afk`, "afk\n");
if (await stop(false) !== undefined) throw new Error("the guard competed with away-mode delivery");
rmSync(`${state}/.afk`);
const holder = spawn("sleep", ["30"], { stdio: "ignore" });
writeFileSync(`${state}/.lock`, `${holder.pid}\n`);
if (await stop(false) !== undefined) throw new Error("a lock-refused session was sent to drain");
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
holder.kill();

// `wait` holds the turn open while a background command runs, so messages queue
// behind it. The supervisor session is refused; an answer an agent owes is not.
{
  const bash = { id: "sh-2", type: "bash", status: "running", label: "bin/fm-wake-drain.sh" };
  const agentJob = { id: "Scout", type: "task", status: "running", label: "Scout" };
  const wait = (running, extra = {}) => fire("tool_call", { type: "tool_call", toolName: "wait", input: {} }, {
    ...context, agent: { kind: "main" }, getAsyncJobSnapshot: () => ({ running, recent: [] }), ...extra,
  });
  const send = (path, isError = false) =>
    fire("tool_result", { type: "tool_result", toolName: "write", input: { path, content: "hi" }, isError }, context);
  const reply = (from, details = {}) => fire("message_start", {
    message: { role: "custom", customType: "irc:incoming", content: "reply", details: { from, ...details } },
  }, context);
  const refused = async (label, running, extra) => {
    const result = await wait(running, extra);
    if (result?.block !== true) throw new Error(`${label}: wait was not refused: ${JSON.stringify(result)}`);
    return result.reason;
  };
  const allowed = async (label, running, extra) => {
    const result = await wait(running, extra);
    if (result?.block) throw new Error(`${label}: wait was refused: ${result.reason}`);
  };
  await fire("turn_start", { type: "turn_start" }, context);
  await allowed("nothing running", []);
  await allowed("only an agent running", [agentJob]);
  await allowed("no job snapshot", [], { getAsyncJobSnapshot: () => null });
  await allowed("a subagent's own command", [bash], { agent: { kind: "sub" } });
  // A command left running can leave its row unacknowledged, so the stop check
  // lets the turn end - once per command, or whenever a wait was refused.
  writeFileSync(`${state}/.wake-queue`, "0\t9\tsignal\tcrew-w.status\tsignal: crew-w.status\n");
  const running = { ...context, getAsyncJobSnapshot: () => ({ running: [bash], recent: [] }) };
  const stopWith = (ctx) => fire("session_stop", {
    type: "session_stop", messages: [], turn_id: 1, session_id: "sess-one",
    stop_hook_active: false, signal: new AbortController().signal,
  }, ctx);
  if (await stopWith(running) !== undefined) throw new Error("the stop check forced a turn a running command will resume");
  if ((await stopWith(running))?.continue !== true) throw new Error("one endless command hid owed work twice");
  expectIncludes(await refused("a background command", [bash]), ["End the turn now", "starts your next turn", "answer an agent owes you"], "wait refusal");
  await refused("a runtime without agent identity", [bash], { agent: undefined });
  if (await stopWith(running) !== undefined) throw new Error("the stop check forced a turn the wait refusal ended");
  if ((await stopWith(context))?.continue !== true) throw new Error("a finished command still hid owed work");
  await settle();
  if ((await stopWith(running))?.continue !== true) throw new Error("a wait refusal outlived its run");
  writeFileSync(`${state}/.wake-queue`, "");
  await settle();
  // An answer an agent owes keeps the wait allowed until that agent replies.
  await send("agent://Scout");
  await allowed("an owed answer", [bash]);
  await reply("Other");
  await reply("Scout", { progress: true });
  await reply("Scout", { broadcast: true });
  await allowed("an answer still owed", [bash]);
  await reply("Scout");
  await refused("an answered question", [bash]);
  await send("agent://Scout", true);
  await send("agent://all");
  await send("agent://Scout?progress");
  await send("notes/agent.md");
  await refused("no question asked", [bash]);
  await send("agent://Scout");
  await settle();
  await refused("a question from an earlier run", [bash]);
  await settle();
}

// Nothing owed: nothing forced, nothing warned on any path.
rmSync(`${state}/ext-inbox/${slug}.json`);
const before = notices.length;
await fire("turn_start", { type: "turn_start" }, context);
if (await stop(false) !== undefined || await stop(true) !== undefined) throw new Error("a clear turn end was blocked");
await fire("turn_start", { type: "turn_start" }, context);
await settle();
if (notices.length !== before) throw new Error(`a clear turn end warned: ${JSON.stringify(notices.slice(before))}`);
writeFileSync(`${state}/watch-stop`, "stop\n");
await fire("session_shutdown", { type: "session_shutdown" }, context);
console.log("omp-unacked-turn-end-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP turn end with owed work"
  assert_contains "$out" omp-unacked-turn-end-ok "a turn ended silently with owed work: $out"
  pass "OMP continues once for owed wakes or requests, rides supervision repair, warns otherwise, and refuses a wait on background commands"
}

test_native_omp_delivered_handoff_does_not_suppress_queue_notification() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-queue-delivered-handoff)
  write_queue_watcher "$fixture"
  mkdir -p "$fixture/state/extensions/omp-primary-watch"
  printf '{"version":2,"pending":[{"version":1,"token":"1-2-3","message":"signal: already delivered","predecessorArmPid":"","delivered":true}]}\n' \
    > "$fixture/state/extensions/omp-primary-watch/session-replacement-actionable.json"
  FM_STATE_OVERRIDE="$fixture/state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal task-a.status "signal: task-a"' _ "$fixture" \
    || fail "the delivered-handoff fixture could not seed a durable wake row"
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module 2>&1 <<'JS'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const wakes = [];
const handlers = new Map();
const api = { zod: { object: () => ({}) }, on(name, handler) { handlers.set(name, handler); }, registerCommand() {}, registerTool() {}, sendMessage(message, options) { if (message?.customType === "firstmate-watcher-wake") wakes.push({ message, options }); } };
writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?queue-delivered-handoff=${Date.now()}`);
module.default(api);
await handlers.get("session_start")({ type: "session_start" }, { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } });
for (let i = 0; i < 300 && wakes.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
if (wakes.length !== 1) throw new Error(`delivered handoff suppressed or duplicated the queue wake: ${wakes.length}`);
if (wakes[0].options?.deliverAs !== "nextTurn" || wakes[0].options?.triggerTurn !== true) throw new Error("queue wake used the wrong delivery mode");
writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, {});
console.log("omp-delivered-handoff-queue-notification-ok");
JS
  ) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  expect_code 0 "$status" "OMP delivered handoff queue notification"
  assert_contains "$out" omp-delivered-handoff-queue-notification-ok "delivered handoff suppressed durable queue notification: $out"
  pass "OMP ignores already-delivered handoffs when notifying queued wakes"
}

# A close that lands while main is mid-turn must still reach main once main is
# idle, even after further captain turns. Regression for the 2026-10-12 and
# 2026-10-14 drops: a granted successor's handling turn acknowledged its rows,
# a new row landed before the turn ended, and the spent grant then suppressed
# every later close until a captain-prompted drain emptied the queue.
test_native_omp_mid_turn_wake_reaches_idle_main() {
  local fixture out status=0
  fixture=$(make_omp_queue_fixture native-mid-turn-wake)
  cat > "$fixture/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
state=${FM_STATE_OVERRIDE:?}
count=$(cat "$state/watch-count" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s\n' "$count" > "$state/watch-count"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "$state/watch-stop" ]; do
  if [ -e "$state/wake-now-$count" ]; then
    printf 'signal: mid-turn-close-%s\n' "$count"
    exit 0
  fi
  sleep 0.02
done
SH
  chmod +x "$fixture/bin/fm-watch-arm.sh"
  # Keep this heredoc outside command substitution for the Bash 3.2 parser.
  cat > "$fixture/mid-turn-wake.mjs" <<'JS'
import { appendFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const state = process.env.FM_STATE_OVERRIDE;
const handlers = new Map();
const context = { sessionManager: { getSessionFile: () => undefined, getSessionId: () => "sess-one" } };
// A minimal model of OMP 18.x delivery (pi-coding-agent session/agent-session.ts):
// a hidden next-turn send while a run streams is prompted once that run ends,
// through before_agent_start with the wake text; a send while idle starts an
// agent-initiated run that emits no before_agent_start. A run emits one
// turn_start/turn_end pair per model call, not one per prompt.
let streaming = false;
const pendingPrompts = [];
const wakes = [];
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { handlers.set(name, handler); },
  registerCommand() {},
  registerTool() {},
  sendMessage(message, options) {
    if (message?.customType !== "firstmate-watcher-wake") return;
    const content = String(message.content ?? "");
    wakes.push({ content, options, details: message.details });
    pendingPrompts.push({ content, details: message.details, idle: !streaming });
  },
};
const queue = `${state}/.wake-queue`;
const seqFile = `${state}/.wake-queue.seq`;
let seq = 0;
const rows = new Map();
const appendRow = (kind, key) => {
  seq += 1;
  const line = `0\t${seq}\t${kind}\t${key}\t${kind}: ${key}`;
  rows.set(seq, line);
  writeFileSync(seqFile, `${seq}\n`);
  appendFileSync(queue, `${line}\n`);
};
// The model's drain presents every main-owned row; its acknowledgement retires
// exactly the presented rows, so a row appended after the drain stays unread.
const drain = () => Math.max(0, ...rows.keys());
const ackThrough = (cutoff) => {
  for (const s of [...rows.keys()]) if (s <= cutoff) rows.delete(s);
  writeFileSync(queue, [...rows.values()].map((line) => `${line}\n`).join(""));
};
const count = () => existsSync(`${state}/watch-count`) ? Number(readFileSync(`${state}/watch-count`, "utf8").trim()) : 0;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function waitFor(pred, label) {
  for (let i = 0; i < 500; i += 1) { if (pred()) return; await sleep(10); }
  throw new Error(`timeout waiting for ${label}`);
}
const emit = async (name, event = {}) => {
  const handler = handlers.get(name);
  if (handler) await handler({ type: name, ...event }, context);
};
// A watcher close lands mid-call: its row is appended, the watcher cycle ends,
// and the core restores a successor arm and delivers or coalesces the close.
let closes = 0;
const closeLands = async (key) => {
  closes += 1;
  appendRow("signal", key);
  writeFileSync(`${state}/wake-now-${closes}`, "go\n");
  await waitFor(() => count() === closes + 1, `successor arm after close ${closes}`);
  await sleep(250);
};
// One OMP run. Each step is one model call; a step may carry a captain message
// the TUI queued while the run streamed.
async function run(opening, steps) {
  streaming = true;
  if (opening.beforeAgentStart !== undefined) await emit("before_agent_start", { prompt: opening.beforeAgentStart });
  for (let i = 0; i < steps.length; i += 1) {
    await emit("turn_start");
    if (i === 0) await emit("message_start", { message: opening.message });
    if (steps[i].user) await emit("message_start", { message: { role: "user", content: steps[i].user } });
    await steps[i].act?.();
    await emit("turn_end");
    await sleep(250);
  }
  streaming = false;
}
const wakeMessage = (content, details) => ({ role: "custom", customType: "firstmate-watcher-wake", content, details });
const captainRun = (text, steps) => run({ beforeAgentStart: text, message: { role: "user", content: text } }, steps);
const closeStep = (key) => ({ act: () => closeLands(key) });
const userStep = (text) => ({ user: text });
// Idle main: OMP prompts each wake waiting for it, in order. Each wake turn
// follows its script; "drain" presents every unread row and "ack" retires
// exactly the rows that drain presented. Unscripted wake turns drain, ack, and
// reply.
async function idle(scripts = []) {
  await sleep(250);
  while (pendingPrompts.length > 0) {
    const { content, details, idle: idleSend } = pendingPrompts.shift();
    let presented = 0;
    const steps = (scripts.shift() ?? ["drain", "ack", {}]).map((step) =>
      step === "drain" ? { act: () => { presented = drain(); } }
        : step === "ack" ? { act: () => ackThrough(presented) }
          : step);
    await run(idleSend ? { message: wakeMessage(content, details) } : { beforeAgentStart: content, message: wakeMessage(content, details) }, steps);
    await sleep(250);
  }
}
const wakeFor = (close) => wakes.filter((wake) => wake.content.includes(`signal: mid-turn-close-${close}\n`));
const wakeList = () => wakes.map((wake) => (wake.content.match(/signal: [^\n]*/) || [""])[0]).join(" | ");
// The delivery ledger: one tab-separated event per line, at_ms and event name
// first, then key=value fields.
const ledgerFile = `${state}/extensions/omp-primary-watch/main-wake-deliveries.log`;
const ledger = () => (existsSync(ledgerFile) ? readFileSync(ledgerFile, "utf8") : "").split("\n").filter(Boolean)
  .map((line) => {
    const [at, event, ...fields] = line.split("\t");
    return { at: Number(at), event, ...Object.fromEntries(fields.map((field) => [field.slice(0, field.indexOf("=")), field.slice(field.indexOf("=") + 1)])) };
  });
// Pre-seed an oversized ledger: the first new event must trim it to its newest
// lines rather than letting it grow without bound.
mkdirSync(`${state}/extensions/omp-primary-watch`, { recursive: true });
writeFileSync(ledgerFile, Array.from({ length: 2600 }, (_, n) => `0\tseed\tn=${n}\tpad=${"x".repeat(200)}\n`).join(""));

writeFileSync(`${state}/.lock`, `${process.pid}\n`);
process.argv[1] = process.env.EXTENSION;
const module = await import(`${pathToFileURL(process.env.EXTENSION).href}?mid-turn=${Date.now()}`);
module.default(api);
await handlers.get("session_start")({ type: "session_start" }, context);
await waitFor(() => count() === 1, "initial arm");

// Close 1 lands while the captain's turn streams, so its wake waits for main
// to go idle. Close 2 lands inside that wake turn after its drain, so the turn
// boundary grants it one successor wake. Close 3 lands inside the successor's
// own wake turn after its drain - main is mid-turn - and the captain then
// queues two more messages, with close 4 landing between them.
await captainRun("captain: ship the release", [closeStep("crew-a.turn-ended"), {}, {}]);
await idle([
  ["drain", closeStep("crew-b.turn-ended"), "ack", {}],
  [
    "drain", closeStep("crew-c.turn-ended"), "ack", {},
    userStep("captain: anything from discord?"), closeStep("crew-d.turn-ended"), userStep("captain: and the build?"),
  ],
]);
if (wakeFor(1).length !== 1 || wakeFor(2).length !== 1) {
  throw new Error(`closes 1 and 2 did not each reach main once: ${wakeList()}`);
}
// The captain then starts a fresh prompt, and main goes idle afterwards.
await captainRun("captain: status?", [{}, {}]);
await idle();

// Close 3, delivered mid-turn, must have reached main as exactly one wake
// turn, whose drain also covered close 4; nothing stays unread or repeats.
if (wakeFor(3).length !== 1) {
  throw new Error(
    `close 3, delivered mid-turn, never reached main after further captain turns: ` +
    `wakes [${wakeList()}], unread rows ${[...rows.keys()].join(",")}`,
  );
}
if (rows.size !== 0) throw new Error(`rows stayed unread after the wake turn: ${[...rows.keys()].join(",")}`);
await sleep(300);
if (wakes.length !== 3 || wakeFor(4).length !== 0) {
  throw new Error(`expected exactly one wake per handling turn, got [${wakeList()}]`);
}

// Rows that outlive every close record earn one synthetic successor. When it
// is consumed while the granting turn still runs, the next boundary must not
// grant a second one before its own drain retires those rows.
await closeLands("crew-e.turn-ended");
await idle([["drain", { act: () => appendRow("check", "inbox-note-1") }, "ack", {}, {}]]);
const synthetic = wakes.filter((wake) => wake.content.includes("signal: watcher wakes remain queued"));
if (wakeFor(5).length !== 1 || synthetic.length !== 1 || wakes.length !== 5) {
  throw new Error(`expected one wake for close 5 and one synthetic successor, got [${wakeList()}]`);
}
if (rows.size !== 0) throw new Error(`synthetic successor left rows unread: ${[...rows.keys()].join(",")}`);

await captainRun("captain: continue while notifications wait", [
  closeStep("crew-overlap.turn-ended"),
  { act: async () => {
    const initial = pendingPrompts.shift();
    await emit("before_agent_start", { prompt: initial.content });
    await emit("message_start", { message: wakeMessage(initial.content, initial.details) });
    ackThrough(drain());
    appendRow("check", "overlap-a");
  } },
  { act: async () => {
    await emit("before_agent_start", { prompt: pendingPrompts[0].content });
    ackThrough(drain());
    appendRow("check", "overlap-b");
  } },
  { act: async () => {
    await emit("before_agent_start", { prompt: pendingPrompts[1].content });
    ackThrough(drain());
  } },
]);
if (pendingPrompts.length !== 2 || pendingPrompts[0].content !== pendingPrompts[1].content) {
  throw new Error("fixture did not stage overlapping identical notifications");
}
const overlapping = pendingPrompts.map((wake) => wake.details?.wakeId);
if (!overlapping[0] || overlapping[0] === overlapping[1]) throw new Error("identical sends reused a delivery identity");
pendingPrompts.reverse();
await idle();
const entered = ledger().filter((event) => event.event === "turn" && overlapping.includes(event.wake));
if (entered.length !== 2 || entered[0].wake !== overlapping[1] || entered[1].wake !== overlapping[0]) {
  throw new Error(`overlapping deliveries lost their turn identities: ${JSON.stringify(entered)}`);
}

// The ledger stays bounded, records every hand-off with its consumption, and
// tells a coalesced close apart from a dropped one.
const events = ledger();
const seeds = events.filter((event) => event.event === "seed");
if (seeds.length !== 1999 || seeds[0].n !== "601") {
  throw new Error(`oversized ledger was not trimmed to its newest 2000 lines: ${seeds.length} seed lines from n=${seeds[0]?.n}`);
}
const sent = events.filter((event) => event.event === "sent");
if (sent.length !== wakes.length) throw new Error(`ledger recorded ${sent.length} hand-offs for ${wakes.length} wakes`);
for (const hand of sent) {
  const read = events.find((event) => event.event === "consumed" && event.wake === hand.wake && event.at >= hand.at);
  if (!read || !(Number(read.after_ms) >= 0) || !read.by) {
    throw new Error(`hand-off ${hand.wake} (${hand.reason}) has no consumption record: ${JSON.stringify(read)}`);
  }
  const turn = events.find((event) => event.event === "turn" && event.wake === hand.wake && event.at >= hand.at);
  if (!turn || turn.close !== hand.close || !(Number(turn.after_ms) >= 0)) {
    throw new Error(`hand-off ${hand.wake} (${hand.reason}) never recorded the turn that carried it: ${JSON.stringify(turn)}`);
  }
}
const history = (close) => {
  const first = events.find((event) => event.reason === `signal: mid-turn-close-${close}`);
  if (!first) throw new Error(`ledger never recorded close ${close}`);
  return events.filter((event) => event.close === first.close).map((event) =>
    event.event === "sent" ? `sent:${event.kind}` : event.event);
};
const expectHistory = (close, expected) => {
  const actual = history(close).join(",");
  if (actual !== expected) throw new Error(`close ${close} ledger history ${actual}, expected ${expected}`);
};
expectHistory(1, "sent:close,consumed,turn");
expectHistory(3, "suppressed,granted,sent:successor,consumed,turn");
expectHistory(4, "suppressed,covered");
if (!events.some((event) => event.event === "granted" && event.kind === "synthetic")) {
  throw new Error("ledger did not record the synthetic successor grant");
}

writeFileSync(`${state}/watch-stop`, "stop\n");
await handlers.get("session_shutdown")({ type: "session_shutdown" }, context);
console.log("omp-mid-turn-wake-ok");
JS
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    node --input-type=module < "$fixture/mid-turn-wake.mjs" 2>&1) || status=$?
  printf 'stop\n' > "$fixture/state/watch-stop" 2>/dev/null || true
  assert_contains "$out" omp-mid-turn-wake-ok "a wake delivered mid-turn never reached idle main"
  expect_code 0 "$status" "OMP mid-turn wake delivery"
  pass "OMP delivers a mid-turn wake once main is idle, after further captain turns"
}

# fm-guard.sh reads the persisted episode mirror and must warn exactly when an
# in-flight wake has outlived a recorded turn boundary.
test_fm_guard_warns_on_stale_omp_inflight_wake() {
  local fixture state out
  fixture="$TMP_ROOT/guard-stale-inflight"
  state="$fixture/state"
  mkdir -p "$fixture/bin" "$state/extensions/omp-primary-watch" "$fixture/config"
  for f in "$ROOT"/bin/*; do ln -s "$f" "$fixture/bin/$(basename "$f")"; done
  : > "$fixture/AGENTS.md"
  git init -q -b main "$fixture"
  fm_write_meta "$state/fixturecrew.meta" \
    "window=fmtest-nonexistent:fakecrew" \
    "harness=omp" \
    "kind=ship"
  local episode_state="$state/extensions/omp-primary-watch/main-fallback-episode.state"
  printf '%s\n' \
    'version=1' \
    'generation=1' \
    'episode=1' \
    'in_flight=1' \
    'in_flight_token=0123456789abcdef' \
    'in_flight_sent_at_ms=1000' \
    'in_flight_turn_ends=1' \
    'last_consume_at_ms=0' \
    'last_turn_start_at_ms=1500' \
    'last_turn_end_at_ms=2000' \
    'updated_at_ms=2000' > "$episode_state"
  replace_episode_field() {
    local field=$1 value=$2 tmp="${episode_state}.tmp"
    awk -v field="$field" -v value="$value" \
      "index(\$0, field \"=\") == 1 { print field \"=\" value; next } { print }" \
      "$episode_state" > "$tmp" && mv "$tmp" "$episode_state"
  }
  out=$(FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$state" \
    FM_CONFIG_OVERRIDE="$fixture/config" "$fixture/bin/fm-guard.sh" 2>&1)
  assert_contains "$out" "main-fallback wake stayed in-flight" \
    "fm-guard did not warn on an in-flight wake older than a turn"
  # A marker with no turn boundary after its send is still within its bound.
  replace_episode_field in_flight_sent_at_ms 3000
  out=$(FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$state" \
    FM_CONFIG_OVERRIDE="$fixture/config" "$fixture/bin/fm-guard.sh" 2>&1)
  assert_not_contains "$out" "stayed in-flight" \
    "fm-guard warned on an in-flight wake younger than a turn"
  # A cleared marker never warns.
  replace_episode_field in_flight 0
  out=$(FM_HOME="$fixture" FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$state" \
    FM_CONFIG_OVERRIDE="$fixture/config" "$fixture/bin/fm-guard.sh" 2>&1)
  assert_not_contains "$out" "stayed in-flight" \
    "fm-guard warned on a cleared in-flight marker"
  pass "fm-guard warns only when an OMP in-flight wake outlives a turn boundary"
}

# Silent wake turns: which episodes may lose their final text, driven through
# the extension's own handlers in OMP event order.
test_silent_wake_turn_episode_rules() {
  local out status
  out=$(EXTENSION="$ROOT/.omp/extensions/fm-primary-omp.ts" node --input-type=module 2>&1 <<'JS'
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";
const { installSilentWakeTurns, SILENT_WAKE_MARKER } = await import(pathToFileURL(process.env.EXTENSION).href);

function session() {
  const handlers = new Map();
  installSilentWakeTurns({ on(name, handler) { handlers.set(name, [...(handlers.get(name) ?? []), handler]); } });
  const emit = (name, message) => (handlers.get(name) ?? []).map((handler) => handler({ type: name, message }));
  return {
    start: (message) => emit("message_start", message),
    switch: (reason) => {
      for (const handler of handlers.get("session_switch") ?? []) handler({ type: "session_switch", reason });
    },
    // An assistant message as OMP finalizes it: rewrite hook, then message_end.
    answer(content, stopReason = "stop") {
      let message = { role: "assistant", stopReason, content };
      for (const result of emit("assistant_message", structuredClone(message))) {
        if (result?.content) message = { ...message, content: result.content };
      }
      emit("message_end", message);
      return message.content.filter((block) => block.type === "text").map((block) => block.text).join("");
    },
  };
}
const thinking = { type: "thinking", thinking: "Nothing new.", thinkingSignature: "sig" };
const say = (text) => [thinking, { type: "text", text }];
const wake = { role: "custom", customType: "firstmate-watcher-wake", content: "WAKE: heartbeat", display: false, attribution: "agent" };
const captain = (text) => ({ role: "user", content: [{ type: "text", text }], attribution: "user" });
const merge = (content) => ({ role: "custom", customType: "fm-branch-merge", content, display: false, attribution: "agent" });
const advisor = { role: "custom", customType: "advisor", content: "<advisory severity=\"concern\">Recheck CI.</advisory>", display: true, attribution: "agent" };
const asyncResult = { role: "custom", customType: "async-result", content: "job done", attribution: "agent" };
const answered = (text) => ({ answered: text });

function finalText(label, inputs, text) {
  const s = session();
  for (const input of inputs) {
    if (input === "thinking-only") s.answer([thinking]);
    else if (input === "tool-step") s.answer([thinking, { type: "toolCall", id: "t1", name: "bash", arguments: {} }], "toolUse");
    else if (input.answered !== undefined) s.answer(say(input.answered));
    else s.start(input);
  }
  return s.answer(say(text));
}

const hidden = [
  ["marker after a wake", [wake, "tool-step"], SILENT_WAKE_MARKER],
  ["no-change line after a wake", [wake], "Captain, standing by."],
  ["two no-change sentences", [wake], "Captain, aye. Nothing new since my last update."],
  ["routine branch note beside a wake", [wake, merge("\u26f5 aceh: still loading")], "Nothing new needs you."],
  ["retry after a thinking-only stop", [wake, "thinking-only"], "Captain, nothing has changed."],
  ["advisor continuation of a wake-only turn", [wake, answered(SILENT_WAKE_MARKER), advisor], "Captain, standing by."],
  ["second advisor continuation of a wake-only turn", [wake, answered(SILENT_WAKE_MARKER), advisor, answered("Nothing new needs you."), advisor], "Captain, aye."],
  ["wake after an advisor note on a captain turn", [captain("status?"), answered("Captain, CI is green."), advisor, wake], SILENT_WAKE_MARKER],
];
for (const [label, inputs, text] of hidden) {
  assert.equal(finalText(label, inputs, text), SILENT_WAKE_MARKER, `${label} was not hidden`);
}

// A dot-only answer in an episode the captain joined is emptied, so OMP treats
// it as a silent stop and asks for a visible answer.
const reasked = [
  ["marker on a captain turn", [captain("status?")], SILENT_WAKE_MARKER],
  ["ascii dots on a captain turn", [captain("status?")], "..."],
  ["captain skill during a wake", [wake, { role: "custom", customType: "skill-prompt", content: "skill", attribution: "user" }], SILENT_WAKE_MARKER],
  ["captain turn retried after a thinking-only stop", [captain("status?"), "thinking-only"], SILENT_WAKE_MARKER],
  ["marker on an advisor continuation of a captain turn", [captain("status?"), answered("Captain, CI is green."), advisor], SILENT_WAKE_MARKER],
];
for (const [label, inputs, text] of reasked) {
  assert.equal(finalText(label, inputs, text), "", `${label} kept a silent answer`);
}

const outcome = "Captain, the fix is ready for review: https://github.com/example/repo/pull/7";
const kept = [
  ["real outcome after a wake", [wake], outcome],
  ["no-change opener with a fact", [wake], "Captain, no change. The Mac is waiting on your #532 call."],
  ["captain turn", [captain("status?")], "Captain, standing by."],
  ["dot-only answer without captain or wake", [asyncResult], SILENT_WAKE_MARKER],
  ["captain steer during a wake", [wake, "tool-step", captain("also check CI")], "Nothing new needs you."],
  ["captain-facing branch merge", [wake, merge("kcc-audit: The audit is complete.")], "Captain, standing by."],
  ["agent input without a wake", [asyncResult], "Captain, standing by."],
  ["no-change line on an advisor continuation of a captain turn", [captain("status?"), answered("Captain, CI is green."), advisor], "Captain, standing by."],
  ["captain input after an advisor note on a wake-only turn", [wake, answered(SILENT_WAKE_MARKER), advisor, captain("anything?")], "Captain, standing by."],
  ["advisor note inside a turn without a wake", [wake, answered(SILENT_WAKE_MARKER), asyncResult, advisor], "Captain, standing by."],
  ["advisor note opening a fresh session", [advisor], "Captain, standing by."],
];
for (const [label, inputs, text] of kept) {
  assert.equal(finalText(label, inputs, text), text, `${label} lost its text`);
}

// A text answer closes the episode, so captain input does not leak into the
// next wake-only episode and a wake does not leak into the next captain turn.
const s = session();
s.start(captain("hello"));
assert.equal(s.answer(say("Captain, here it is.")), "Captain, here it is.");
s.start(wake);
assert.equal(s.answer(say("Captain, standing by.")), SILENT_WAKE_MARKER, "captain input leaked past its answered episode");
s.start(captain("anything?"));
assert.equal(s.answer(say("Captain, standing by.")), "Captain, standing by.", "a wake leaked into the next captain turn");
for (const stopReason of ["aborted", "error"]) {
  const captainEpisode = session();
  captainEpisode.start(captain("status?"));
  captainEpisode.answer([thinking], stopReason);
  captainEpisode.start(wake);
  assert.equal(captainEpisode.answer(say(SILENT_WAKE_MARKER)), stopReason === "aborted" ? SILENT_WAKE_MARKER : "",
    `${stopReason} mishandled the captain episode boundary`);

  const wakeEpisode = session();
  wakeEpisode.start(wake);
  wakeEpisode.answer([thinking], stopReason);
  assert.equal(wakeEpisode.answer(say("Captain, standing by.")), stopReason === "aborted" ? "Captain, standing by." : SILENT_WAKE_MARKER,
    `${stopReason} mishandled the wake episode boundary`);
}

for (const reason of ["new", "resume", "fork"]) {
  const captainEpisode = session();
  captainEpisode.start(captain("status?"));
  captainEpisode.switch(reason);
  captainEpisode.start(wake);
  assert.equal(captainEpisode.answer(say(SILENT_WAKE_MARKER)), SILENT_WAKE_MARKER,
    `${reason} retained the previous session's captain input`);

  const wakeEpisode = session();
  wakeEpisode.start(wake);
  wakeEpisode.switch(reason);
  assert.equal(wakeEpisode.answer(say("Captain, standing by.")), "Captain, standing by.",
    `${reason} retained the previous session's wake`);

  const advisedAfterSwitch = session();
  advisedAfterSwitch.start(wake);
  advisedAfterSwitch.answer(say(SILENT_WAKE_MARKER));
  advisedAfterSwitch.switch(reason);
  advisedAfterSwitch.start(advisor);
  assert.equal(advisedAfterSwitch.answer(say("Captain, standing by.")), "Captain, standing by.",
    `${reason} let an advisor note continue the previous session's wake`);
}
console.log("silent-wake-rules-ok");
JS
  )
  status=$?
  assert_contains "$out" silent-wake-rules-ok "silent wake-turn episode rules failed: $out"
  expect_code 0 "$status" "silent wake-turn episode rules"
  pass "OMP primary silences only marker or no-change finals of wake-only episodes and re-asks silent captain turns"
}

# Opt-in real-SDK check of OMP's own recovery and chat rendering; the provider
# is local and uses no credentials.
test_silent_wake_turn_with_real_sdk() {
  local package_dir fixture
  package_dir=${FM_OMP_PACKAGE_DIR:-}
  if [ -z "$package_dir" ]; then
    echo "skip: set FM_OMP_PACKAGE_DIR for the real-SDK silent wake-turn regression"
    return 0
  fi
  command -v bun >/dev/null 2>&1 || fail "bun is required for the real-SDK silent wake-turn regression"
  [ -f "$package_dir/package.json" ] || fail "OMP SDK package is missing: $package_dir"
  fixture="$TMP_ROOT/silent-wake-sdk"
  mkdir -p "$fixture"
  cp "$ROOT/tests/fm-omp-silent-wake-sdk.mjs" "$fixture/driver.mjs"
  ln -s "$(cd "$package_dir/../.." && pwd)" "$fixture/node_modules"
  env -u FM_TASK_ID FM_HOME="$fixture" PI_CODING_AGENT_DIR="$fixture/agent" FM_OMP_PACKAGE_DIR="$package_dir" \
    EXTENSION_PATH="$ROOT/.omp/extensions/fm-primary-omp.ts" \
    bun "$fixture/driver.mjs" || fail "real-SDK silent wake-turn regression failed"
}

test_native_omp_launch_error_journal() {
  local fixture out
  fixture=$(make_omp_queue_fixture native-launch-error)
  out=$(EXTENSION="$fixture/.omp/extensions/fm-primary-omp.ts" FM_HOME="$fixture" \
    FM_ROOT_OVERRIDE="$fixture" FM_STATE_OVERRIDE="$fixture/state" FM_CONFIG_OVERRIDE="$fixture/config" \
    FM_OMP_LAUNCH_ERROR="$fixture/launch-error.json" node --input-type=module 2>&1 <<'JS'
import { existsSync, readFileSync, statSync } from "node:fs";
import { pathToFileURL } from "node:url";
const handlers = new Map();
const api = {
  zod: { object: () => ({}) },
  on(name, handler) { const list = handlers.get(name) || []; list.push(handler); handlers.set(name, list); },
  registerCommand() {}, registerTool() {}, sendMessage() {},
};
process.argv[1] = process.env.EXTENSION;
(await import(pathToFileURL(process.env.EXTENSION).href)).default(api);
const file = process.env.FM_OMP_LAUNCH_ERROR;
if (existsSync(file)) throw new Error("startup fabricated a provider failure");
const errorMessage = "429 Go usage limit exceeded retry-after-ms=363080000";
const emit = async (message) => {
  for (const handler of handlers.get("message_end") || []) await handler({ message });
};
await emit({ role: "assistant", stopReason: "error", errorMessage, provider: "opencode-go", model: "deepseek-v4.1-flash", content: [] });
const value = JSON.parse(readFileSync(file, "utf8"));
if (value.pid !== process.pid || value.errorMessage !== errorMessage || value.provider !== "opencode-go") throw new Error("native provider error or runtime identity lost");
if ((statSync(file).mode & 0o777) !== 0o600) throw new Error("journal not private");
await emit({ role: "assistant", stopReason: "stop", content: [{ type: "text", text: "recovered" }] });
if (existsSync(file)) throw new Error("recovered provider retained a stale failure");
console.log("native-launch-error-journal-ok");
JS
  ) || fail "native OMP launch failure journal failed: $out"
  assert_contains "$out" native-launch-error-journal-ok "native error journal did not complete"
  pass "OMP journals fresh native provider errors with exact retry windows and clears recovered errors"
}

# A nested suite run (the inherited-doorbell guard test) loads this file for
# its fixture functions and runs one named test, so it sets
# FM_OMP_PRIMARY_FUNCTIONS_ONLY=1 to skip the full list.
if [ "${FM_OMP_PRIMARY_FUNCTIONS_ONLY:-0}" != 1 ]; then

test_native_omp_launch_error_journal
test_resolve_path_uses_node_when_readlink_f_is_unavailable
test_exact_bun_omp_primary_identity
test_standalone_omp_primary_identity
test_nested_foreign_harness_keeps_its_own_identity
test_primary_scope_requires_canonical_state
test_primary_adapter_refuses_task_worker_env
test_native_identity_handles_virtual_entrypoint
test_native_omp_fresh_checkout_nudges_once
test_primary_marker_refuses_whitespace_identity
test_native_primary_extension_contract
test_omp_turn_start_rearm_survives_long_turn
test_native_omp_confirms_recovery_handling_delivery
test_native_omp_refused_handling_delivery_is_typed_once
test_native_omp_session_switch_carries_inflight_actionable_close
test_native_omp_unacknowledged_wake_keeps_successor_chain
test_native_omp_busy_branch_does_not_block_main_or_successors
test_native_omp_branch_handoff_regressions
test_native_omp_branch_settlement_retries_cleanup
test_native_omp_durable_queue_session_notifications
test_native_omp_unowned_lock_preserves_startup_and_queue
test_native_omp_empty_queue_suppresses_session_notifications
test_native_omp_core_handoff_suppresses_queue_notification
test_native_omp_main_fallback_coalesces_burst
test_native_omp_merged_wakes_all_consumed
test_omp_primary_tests_preserve_inherited_doorbell_ready_marker
test_native_omp_suppressed_check_redelivers_at_episode_close
test_native_omp_idle_main_wake_consumption_and_stale_bound
test_native_omp_unconsumed_inflight_wake_forces_turn_after_bound
test_native_omp_unentered_handoff_forces_turn_after_bound
test_native_omp_idle_main_hears_wake_behind_open_episode
test_native_omp_settlement_edges
test_native_omp_turn_end_with_unacked_wakes_continues_once
test_native_omp_delivered_handoff_does_not_suppress_queue_notification
test_native_omp_mid_turn_wake_reaches_idle_main
test_fm_guard_warns_on_stale_omp_inflight_wake
test_silent_wake_turn_episode_rules
test_silent_wake_turn_with_real_sdk

fi
