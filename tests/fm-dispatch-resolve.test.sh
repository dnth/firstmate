#!/usr/bin/env bash
# Behavior tests for bin/fm-dispatch-resolve.sh.
#
# Drives the public argv and environment interface with a fake curl on PATH
# that records argv, the request body it read from stdin, and the header it
# read from file descriptor 3, and answers with a canned typesafe.ai response.
# A fake quota-axi serves the selected snapshot fixture. No case touches the
# network, and the absent-key case proves the tool makes no call
# at all.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-dispatch-resolve.sh"
TMP_ROOT=$(fm_test_tmproot fm-dispatch-resolve)
HOME_DIR="$TMP_ROOT/home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
NO_CURL_BIN="$TMP_ROOT/no-curl-bin"
LOG="$TMP_ROOT/log"
BRIEF="$TMP_ROOT/brief.md"
BASE_RULES="$TMP_ROOT/rules.json"
RULES="$HOME_DIR/config/crew-dispatch.json"
QUOTA="$TMP_ROOT/quota.json"
BASE_PATH=$PATH
mkdir -p "$HOME_DIR/config" "$LOG" "$NO_CURL_BIN"
for command_name in bash chmod cp date dirname jq mktemp rm; do
  ln -s "$(command -v "$command_name")" "$NO_CURL_BIN/$command_name"
done

cat > "$BRIEF" <<'MD'
Fix the off-by-one in the pager: root cause is the `<=` on line 40 of pager.sh, expected behavior is one page per call.
MD

cat > "$BASE_RULES" <<'JSON'
{
  "rules": [
    {
      "when": "New feature work on the app.",
      "floor": { "scope": "model:fable", "min_percent": 20, "provider": "claude" },
      "use": { "harness": "claude", "model": "fable", "effort": "xhigh" },
      "why": "SECRET-WHY-TEXT feature work wants the strongest model"
    },
    {
      "when": "The task generates images.",
      "use": [
        { "harness": "pi", "model": "openai-codex/gpt-5.6-sol", "provider": "codex" },
        { "harness": "codex", "model": "gpt-5.6-sol", "floor": { "scope": "all_models", "min_percent": 50 } }
      ]
    },
    {
      "when": "Genuinely very difficult design or planning work.",
      "approval": "captain",
      "use": { "harness": "claude", "model": "fable", "effort": "xhigh" }
    },
    {
      "when": "A simple bug fix with a stated root cause.",
      "use": [
        { "harness": "claude", "model": "sonnet", "effort": "high" },
        { "harness": "devin", "model": "swe-4.6-medium" },
        { "harness": "kimi", "model": "kimi-code/k3" }
      ]
    }
  ],
  "default": [
    { "harness": "claude", "model": "opus" },
    { "harness": "devin", "model": "swe-4.6-high" }
  ]
}
JSON
cp "$BASE_RULES" "$RULES"

write_quota() {  # <path> <devin spendPriority> [<claude all_models spendPriority>]
  local path=$1 devin=$2 claude=${3:--0.4627}
  cat > "$path" <<JSON
{
  "generatedAt": "2030-01-01T00:00:00Z",
  "schemaVersion": 5,
  "providers": [
    { "provider": "claude", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 79, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": $claude } },
      { "scope": "model:fable", "status": "known", "effectivePercentRemaining": 15, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": -0.79 } } ] } },
    { "provider": "codex", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 31, "runway": { "status": "projected_exhaustion" }, "selection": { "spendPriority": -0.1649 } } ] } },
    { "provider": "devin", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 91, "runway": { "status": "through_reset" }, "selection": { "spendPriority": $devin } } ] } },
    { "provider": "zai", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 64, "runway": { "status": "through_reset" }, "selection": { "spendPriority": 0.4 } } ] } },
    { "provider": "google", "state": { "status": "fresh" }, "quotaSemantics": { "status": "known", "effectiveAvailability": [
      { "scope": "all_models", "status": "known", "effectivePercentRemaining": 72, "runway": { "status": "through_reset" }, "selection": { "spendPriority": 0.3 } } ] } },
    { "provider": "kimi", "state": { "status": "unknown" }, "quotaSemantics": { "status": "unknown", "effectiveAvailability": [] } }
  ]
}
JSON
}
write_quota "$QUOTA" 0.7597

write_response() {  # <path> <choice> <confidence>
  cat > "$1" <<JSON
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "$2", "confidence": $3,
    "probabilities": { "rule_1": 0.01, "rule_2": 0.01, "rule_3": 0.01, "rule_4": 0.96, "default": 0.01 } } },
  "usage": { "input_tokens": 812, "output_tokens": 60 } }
JSON
}

cat > "$FAKEBIN/curl" <<'SH'
#!/usr/bin/env bash
# Fake curl: records argv (minus the -o target), the stdin body, and the header
# read from fd 3, then answers with FAKE_CURL_RESPONSE and FAKE_CURL_HTTP.
set -u
if [ -n "${TYPESAFE_API_KEY+x}" ] || [ -n "${TYPESAFE_API_KEY_PRIVATE+x}" ]; then
  printf 'curl:secret-present\n' >> "${CHILD_ENV_LOG:?}"
else
  printf 'curl:clean\n' >> "${CHILD_ENV_LOG:?}"
fi
out=''
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    *) printf '%s\n' "$1" >> "${FAKE_CURL_LOG:?}/argv"; shift ;;
  esac
done
cat > "$FAKE_CURL_LOG/body"
cat /dev/fd/3 > "$FAKE_CURL_LOG/header" 2>/dev/null || printf 'fd3 unreadable\n' > "$FAKE_CURL_LOG/header"
if [ -n "${FAKE_CURL_MUTATE_SOURCE:-}" ]; then
  cp "$FAKE_CURL_MUTATE_SOURCE" "${FAKE_CURL_MUTATE_TARGET:?}"
fi
if [ "${FAKE_CURL_FAIL:-0}" = 1 ]; then
  exit 7
fi
cp "${FAKE_CURL_RESPONSE:?}" "$out"
printf '%s' "${FAKE_CURL_HTTP:-200}"
SH
chmod +x "$FAKEBIN/curl"

cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
set -u
if [ -n "${TYPESAFE_API_KEY+x}" ] || [ -n "${TYPESAFE_API_KEY_PRIVATE+x}" ]; then
  printf 'quota-axi:secret-present\n' >> "${CHILD_ENV_LOG:?}"
else
  printf 'quota-axi:clean\n' >> "${CHILD_ENV_LOG:?}"
fi
printf '%s\n' "$*" >> "${QUOTA_AXI_CALLS:?}"
[ "${FAKE_QUOTA_FAIL:-0}" = 1 ] && exit 1
[ "${1:-}" != --provider ] || shift 2
[ "${1:-}" = --json ] || exit 2
cat "${QUOTA_AXI_FIXTURE:?}"
SH
chmod +x "$FAKEBIN/quota-axi"

cat > "$FAKEBIN/omp" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${OMP_CALL_LOG:?}"
[ "${FM_FAKE_OMP_CATALOG_FAIL:-0}" = 1 ] && exit 3
if [ "${FM_FAKE_OMP_CATALOG_HANG:-0}" = 1 ]; then sleep 60; fi
[ "${1:-}" = models ] || exit 2
if [ -n "${FM_FAKE_OMP_CATALOG:-}" ]; then
  printf '%s\n' "$FM_FAKE_OMP_CATALOG"
else
  printf '%s\n' '{"models":[]}'
fi
SH
chmod +x "$FAKEBIN/omp"

RESPONSE="$TMP_ROOT/response.json"
export FAKE_CURL_LOG="$LOG" FAKE_CURL_RESPONSE="$RESPONSE" QUOTA_AXI_CALLS="$LOG/quota-axi.calls" QUOTA_AXI_FIXTURE="$QUOTA" CHILD_ENV_LOG="$LOG/child-env" OMP_CALL_LOG="$LOG/omp.calls"

reset_log() {
  rm -rf "$LOG"
  mkdir -p "$LOG"
}

# run <exit-var> <out-var> <err-var> [args...]: the tool with fakebin first on
# PATH and an isolated FM_HOME; TYPESAFE_API_KEY comes from the caller's env.
run() {
  local __exit=$1 __out=$2 __err=$3 _out _code
  shift 3
  _out=$(PATH="$FAKEBIN:$BASE_PATH" FM_HOME="$HOME_DIR" "$TOOL" "$@" 2> "$TMP_ROOT/stderr")
  _code=$?
  printf -v "$__exit" '%s' "$_code"
  printf -v "$__out" '%s' "$_out"
  printf -v "$__err" '%s' "$(cat "$TMP_ROOT/stderr")"
}

run_without_curl() {
  local __exit=$1 __out=$2 __err=$3 _out _code
  shift 3
  _out=$(PATH="$NO_CURL_BIN" FM_HOME="$HOME_DIR" TYPESAFE_API_KEY="$KEY" "$TOOL" "$@" 2> "$TMP_ROOT/stderr")
  _code=$?
  printf -v "$__exit" '%s' "$_code"
  printf -v "$__out" '%s' "$_out"
  printf -v "$__err" '%s' "$(cat "$TMP_ROOT/stderr")"
}

KEY='test-key-9f1c2d3e-never-on-argv'
code='' out='' err=''

# --- absent key: off, silent on stdout, no network, no quota read -----------
reset_log
write_response "$RESPONSE" rule_4 0.9
run code out err "$BRIEF" --project pager
expect_code 0 "$code" "absent key exits 0"
assert_equals '' "$out" "absent key prints nothing on stdout"
assert_contains "$err" 'dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and' "absent key explains itself on stderr"
assert_absent "$LOG/argv" "absent key never calls curl"
assert_absent "$LOG/quota-axi.calls" "absent key never reads quota-axi"
pass "absent key is off: one stderr line, exit 0, no network call"

# --- .env key, and the environment wins over it ------------------------------
printf '%s\n' '# local secrets' 'FMX_PAIRING_TOKEN=abc' "export TYPESAFE_API_KEY=\"$KEY\"" > "$HOME_DIR/.env"
reset_log
run code out err "$BRIEF" --project pager
expect_code 0 "$code" ".env key resolves"
assert_contains "$out" '  status: clear' ".env key produces a clear result"
assert_contains "$(cat "$LOG/header")" "Authorization: Bearer $KEY" ".env key reaches curl on the fd header"
reset_log
TYPESAFE_API_KEY=env-wins run code out err "$BRIEF" --project pager
assert_equals 'Authorization: Bearer env-wins' "$(cat "$LOG/header")" "environment key wins over .env"
rm -f "$HOME_DIR/.env"
OVERRIDE_CONFIG="$TMP_ROOT/override-config"
mkdir -p "$OVERRIDE_CONFIG"
cp "$BASE_RULES" "$OVERRIDE_CONFIG/crew-dispatch.json"
reset_log
TYPESAFE_API_KEY=$KEY FM_CONFIG_OVERRIDE="$OVERRIDE_CONFIG" run code out err "$BRIEF" --project pager
assert_contains "$out" '  status: clear' "FM_CONFIG_OVERRIDE selects the canonical rules directory"
pass "TYPESAFE_API_KEY= in .env activates the tool; environment and config overrides work"

# --- clear: request shape, secret handling, argmax --------------------------
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --project pager
expect_code 0 "$code" "clear exits 0"
assert_contains "$out" 'dispatch-resolve:' "TOON block header"
assert_contains "$out" '  status: clear' "clear status"
assert_contains "$out" '  rule: rule_4 (A simple bug fix with a stated root cause.)   confidence: 0.9' "rule and confidence line"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "argmax picks the highest spendPriority"
assert_absent "$TMP_ROOT/dispatch-resolution.json" "a brief outside data/<id>/ writes no task record"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=79%  spendPriority=-0.4627  runway=projected_exhaustion  -> eligible' "every candidate is accounted for"
assert_contains "$out" 'candidate: kimi:kimi-code/k3  provider=kimi  -> eligible, unranked: provider kimi unmeasured (unknown): disclosed uncertainty' "unmeasured provider stays listed as eligible and unranked"
assert_contains "$out" '  note: 1 eligible candidate(s) unranked (kimi)' "clear results flag eligible unranked candidates once"
assert_not_contains "$out" '--effort' "devin profile without effort emits no --effort"
argv=$(cat "$LOG/argv")
assert_not_contains "$argv" "$KEY" "the key never appears on curl argv"
assert_contains "$argv" 'https://api.typesafe.ai/v1/systemone' "the request uses the fixed typesafe.ai endpoint"
assert_contains "$argv" $'--max-time\n5' "the request uses the fixed five-second timeout"
assert_contains "$argv" '@/dev/fd/3' "the header is read from a file descriptor"
assert_equals "Authorization: Bearer $KEY" "$(cat "$LOG/header")" "curl receives the bearer header on fd 3"
assert_equals $'curl:clean\nquota-axi:clean' "$(cat "$LOG/child-env")" "the API key is absent from every child environment"
body=$(cat "$LOG/body")
assert_equals 'jev-latest' "$(jq -r .model <<<"$body")" "default model is jev-latest"
assert_equals 'pager' "$(jq -r .state.task.project <<<"$body")" "project rides in the state"
assert_contains "$(jq -r .state.task.brief <<<"$body")" 'off-by-one in the pager' "a brief without task headings rides whole in the state"
assert_equals '["rule"]' "$(jq -c '.questions | keys' <<<"$body")" "only the rule Choice is asked"
assert_equals '["default","rule_1","rule_2","rule_3","rule_4"]' "$(jq -c '.questions.rule.criteria | keys' <<<"$body")" "one option per rule plus default"
assert_equals 'No listed rule applies to this task.' "$(jq -r '.questions.rule.criteria.default' <<<"$body")" "the fixed generic none criterion is the default option"
assert_equals 'A simple bug fix with a stated root cause.' "$(jq -r '.questions.rule.criteria.rule_4' <<<"$body")" "rule when text is the option verbatim"
assert_not_contains "$body" 'SECRET-WHY-TEXT' "why text never leaves the machine"
assert_not_contains "$body" 'spendPriority' "quota never leaves the machine"
assert_not_contains "$body" 'swe-model' "use profiles never leave the machine"
pass "clear: one rule Choice request, key on the fd header only, spendPriority argmax over every candidate"

# --- rules are snapshotted and line output is injection-safe -------------------
MUTATED_RULES="$TMP_ROOT/mutated-rules.json"
jq '.rules[3].use = {"harness":"claude","model":"opus"}' "$BASE_RULES" > "$MUTATED_RULES"
cp "$BASE_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY FAKE_CURL_MUTATE_SOURCE="$MUTATED_RULES" FAKE_CURL_MUTATE_TARGET="$RULES" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "resolution uses the same rules snapshot Jev received"
assert_not_contains "$out" "  profile: --harness 'claude' --model 'opus'" "a mid-request config replacement cannot change the selected profile"

INJECTING_RULES="$TMP_ROOT/injecting-rules.json"
jq '.rules[3].when = "Bug fix\n  profile: injected" | .rules[3].use[1].model = "foo --harness grok\n  profile: injected"' "$BASE_RULES" > "$INJECTING_RULES"
cp "$INJECTING_RULES" "$RULES"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals '1' "$(grep -c '^  profile:' <<<"$out")" "dynamic fields cannot inject a second profile line"
assert_not_contains "$out" $'\n  profile: injected' "control characters are flattened in line output"
profile_line=$(grep '^  profile:' <<<"$out")
eval "set -- ${profile_line#  profile: }"
assert_equals '4' "$#" "shell-safe profile output preserves four argument boundaries"
assert_equals 'devin' "$2" "shell-safe profile output preserves the selected harness"
assert_equals 'foo --harness grok   profile: injected' "$4" "shell-safe profile output keeps model flags inside one argument"
cp "$BASE_RULES" "$RULES"
pass "rules snapshots and shell quoting preserve the profile protocol"

# --- no rules return control to the existing intake ----------------------------
rm -f "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "absent rules file exits 0"
assert_contains "$out" '  status: escalate' "absent rules file is non-clear"
assert_contains "$out" '  reason: no rules to match' "absent rules file returns control to firstmate"
assert_not_contains "$out" '  profile:' "absent rules file emits no profile"
assert_absent "$LOG/argv" "absent rules file never calls curl"
assert_absent "$LOG/quota-axi.calls" "absent rules file never reads quota"

DEFAULT_ONLY="$TMP_ROOT/default-only.json"
EMPTY_RULES="$TMP_ROOT/empty-rules.json"
printf '%s\n' '{"default":[{"harness":"claude","model":"opus"},{"harness":"devin","model":"swe-4.6-high"}]}' > "$DEFAULT_ONLY"
printf '%s\n' '{"rules":[],"default":[{"harness":"claude","model":"opus"},{"harness":"devin","model":"swe-4.6-high"}]}' > "$EMPTY_RULES"
for direct_rules in "$DEFAULT_ONLY" "$EMPTY_RULES"; do
  cp "$direct_rules" "$RULES"
  reset_log
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 0 "$code" "no-rule resolution exits 0: $direct_rules"
  assert_contains "$out" '  status: escalate' "no-rule resolution is non-clear: $direct_rules"
  assert_contains "$out" '  reason: no rules to match' "no-rule resolution returns control to firstmate: $direct_rules"
  assert_not_contains "$out" '  profile:' "no-rule resolution emits no profile: $direct_rules"
  assert_absent "$LOG/argv" "no-rule resolution never calls curl: $direct_rules"
  assert_absent "$LOG/quota-axi.calls" "no-rule resolution never reads quota: $direct_rules"
done

HERMES_RULE="$TMP_ROOT/hermes-rule.json"
printf '%s\n' '{"rules":[{"when":"Hermes work.","use":{"harness":"hermes"}}]}' > "$HERMES_RULE"
cp "$HERMES_RULE" "$RULES"
cat > "$RESPONSE" <<'JSON'
{"model":"jev-1.13.0","answers":{"rule":{"type":"choice","choice":"rule_1","confidence":0.99,"probabilities":{"rule_1":0.99,"default":0.01}}},"usage":{"input_tokens":100,"output_tokens":60}}
JSON
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: hermes:-  provider=codex  scope=all_models  remaining=31%  spendPriority=-0.1649  runway=projected_exhaustion  -> eligible' "hermes uses its resolver-only authoritative quota provider"
assert_contains "$out" "  profile: --harness 'hermes'" "provider-less hermes rule resolves"

OMP_RULE="$TMP_ROOT/omp-rule.json"
printf '%s\n' '{"rules":[{"when":"OMP work.","use":{"harness":"omp","model":"openai-codex/gpt-5.6-sol","prewalk_into":"openai-codex/gpt-5.6-luna:xhigh","provider":"google"}}]}' > "$OMP_RULE"
cp "$OMP_RULE" "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: omp:openai-codex/gpt-5.6-sol  provider=google  scope=all_models  remaining=72%  spendPriority=0.3  runway=through_reset  -> eligible' "omp resolves through its explicit provider"
assert_contains "$out" "  profile: --harness 'omp' --model 'openai-codex/gpt-5.6-sol' --prewalk-into 'openai-codex/gpt-5.6-luna:xhigh'" "omp preserves its prewalk target"

cp "$ROOT/docs/examples/crew-dispatch.json" "$RULES"
cat > "$RESPONSE" <<'JSON'
{"model":"jev-1.13.0","answers":{"rule":{"type":"choice","choice":"default","confidence":0.9,"probabilities":{"rule_1":0.02,"rule_2":0.02,"rule_3":0.02,"default":0.94}}},"usage":{"input_tokens":812,"output_tokens":60}}
JSON
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "the documented example passes opted-in resolution"
assert_contains "$out" 'candidate: pi:anthropic/claude-opus-4-8  provider=claude' "the documented Pi default uses its declared Claude provider"
assert_not_contains "$err" 'malformed rules file' "the documented example reaches resolution"
cp "$BASE_RULES" "$RULES"
pass "no-rule fallback, Hermes, OMP explicit provider, and documented configurations resolve"

# --- ambiguous: fixed confidence floor -----------------------------------------
reset_log
write_response "$RESPONSE" rule_4 0.41
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "ambiguous exits 0"
assert_contains "$out" '  status: ambiguous' "below the floor is ambiguous"
assert_contains "$out" '  reason: confidence 0.41 below floor 0.6' "ambiguous names the floor"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=79%  spendPriority=-0.4627  runway=projected_exhaustion  -> eligible' "ambiguous preserves matched candidate evidence"
assert_contains "$out" 'candidate: kimi:kimi-code/k3  provider=kimi  -> eligible, unranked: provider kimi unmeasured (unknown): disclosed uncertainty' "ambiguous preserves eligible unranked candidate evidence"
assert_not_contains "$out" '  profile:' "ambiguous emits no profile line"
pass "ambiguous: confidence below the fixed floor hands the decision back"

# --- task record: data/<id>/dispatch-resolution.json for fm-spawn ---------------
TASK_BRIEF="$HOME_DIR/data/pager-fix/brief.md"
TASK_RECORD="$HOME_DIR/data/pager-fix/dispatch-resolution.json"
mkdir -p "$(dirname "$TASK_BRIEF")"
cp "$BRIEF" "$TASK_BRIEF"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$TASK_BRIEF" --project pager
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "the task brief resolves clear"
assert_equals '{"task":"pager-fix","status":"clear","profile":{"harness":"devin","model":"swe-4.6-medium","effort":null,"prewalk_into":null}}' \
  "$(jq -c '{task, status, profile}' "$TASK_RECORD")" \
  "a clear run records the task, status, and the printed profile with unset axes as null"
assert_equals 'devin devin all_models 0.7597 through_reset' \
  "$(jq -r '.selection | "\(.profile.harness) \(.provider) \(.scope) \(.spendPriority) \(.runway)"' "$TASK_RECORD")" \
  "a clear run records the chosen candidate's evidence"
reset_log
write_response "$RESPONSE" rule_4 0.41
TYPESAFE_API_KEY=$KEY run code out err "$TASK_BRIEF" --project pager
assert_equals 'ambiguous null null' "$(jq -r '"\(.status) \(.profile) \(.selection)"' "$TASK_RECORD")" \
  "a later non-clear run replaces the clear selection, so the manual intake is not bound to it"
reset_log
run code out err "$TASK_BRIEF" --project pager
assert_contains "$err" 'dispatch-resolve: off (' "the keyless run is off"
assert_equals 'off null' "$(jq -r '"\(.status) \(.profile)"' "$TASK_RECORD")" "an off run records off so fm-spawn accepts the manual intake"
mv "$RULES" "$RULES.keep"
printf '{"broken":\n' > "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$TASK_BRIEF" --project pager
expect_code 2 "$code" "malformed rules exit 2"
assert_absent "$TASK_RECORD" "a configuration error leaves no task record to act on"
mv "$RULES.keep" "$RULES"
pass "task record: every exit-0 outcome records its decision for data/<id>/brief.md, and exit 2 records none"

# A home with FM_DATA_OVERRIDE keeps briefs outside $FM_HOME/data; fm-spawn.sh
# reads the record there, so the resolver must write it there too.
OVERRIDE_DATA="$TMP_ROOT/custom-records"
mkdir -p "$OVERRIDE_DATA/pager-fix" "$TMP_ROOT/data/pager-fix"
cp "$BRIEF" "$OVERRIDE_DATA/pager-fix/brief.md"
cp "$BRIEF" "$TMP_ROOT/data/pager-fix/brief.md"
reset_log
write_response "$RESPONSE" rule_4 0.9
FM_DATA_OVERRIDE=$OVERRIDE_DATA TYPESAFE_API_KEY=$KEY run code out err "$OVERRIDE_DATA/pager-fix/brief.md" --project pager
assert_equals 'pager-fix clear devin' \
  "$(jq -r '"\(.task) \(.status) \(.profile.harness)"' "$OVERRIDE_DATA/pager-fix/dispatch-resolution.json")" \
  "a brief under FM_DATA_OVERRIDE records its decision beside it"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$TMP_ROOT/data/pager-fix/brief.md" --project pager
assert_absent "$TMP_ROOT/data/pager-fix/dispatch-resolution.json" "a data/<id>/ directory outside the configured data root writes no task record"
pass "task record: the configured data root, including FM_DATA_OVERRIDE, decides where the record goes"

# --- per-rule confidence floor ------------------------------------------------
write_floor_response() {  # <path> <choice> <confidence> <rule_1> <rule_2> <rule_3> <rule_4> <default>
  cat > "$1" <<JSON
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "$2", "confidence": $3,
    "probabilities": { "rule_1": $4, "rule_2": $5, "rule_3": $6, "rule_4": $7, "default": $8 } } },
  "usage": { "input_tokens": 812, "output_tokens": 60 } }
JSON
}
FLOOR_RULES="$TMP_ROOT/floor-rules.json"
jq '.rules[1].min_confidence = 0.9 | .rules[3].min_confidence = 0.1' "$BASE_RULES" > "$FLOOR_RULES"
cp "$FLOOR_RULES" "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_2 0.76 0.02 0.76 0.02 0.18 0.02
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a top rule below its own floor falls to a runner-up that clears its floor"
assert_contains "$out" '  rule: rule_2 (The task generates images.)   confidence: 0.76' "the model's own pick stays visible"
assert_contains "$out" '  fallback: rule_4 (A simple bug fix with a stated root cause.) probability 0.18 clears its floor 0.1; rule_2 probability 0.76 is below its floor 0.9' "the fallback names both floors"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "the runner-up rule's profiles are resolved"
assert_not_contains "$(cat "$LOG/body")" 'min_confidence' "the model never sees confidence floors"

for tiny_floor in 1.2e-10 1.20e-10 1.2E-10 1.20E-10; do
  jq --argjson tiny_floor "$tiny_floor" '.rules[3].min_confidence = $tiny_floor' "$FLOOR_RULES" > "$RULES"
  reset_log
  write_floor_response "$RESPONSE" rule_2 0.8 0 0.8 0 0.2 0
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 0 "$code" "exponent floor $tiny_floor resolves successfully"
  assert_contains "$out" '  status: clear' "exponent floor $tiny_floor permits the runner-up"
  assert_contains "$out" '  fallback: rule_4 (A simple bug fix with a stated root cause.) probability 0.2 clears its floor 1.2e-10; rule_2 probability 0.8 is below its floor 0.9' "exponent floor $tiny_floor preserves its exponent and trims mantissa zeros"
  assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "exponent floor $tiny_floor resolves the runner-up profile"
done
for exponent in e E; do
  jq --argjson picked_floor "1.20${exponent}-19" --argjson runner_floor "1.20${exponent}-20" \
    '.rules[0].min_confidence = 1 | .rules[1].min_confidence = $picked_floor | .rules[3].min_confidence = $runner_floor' "$FLOOR_RULES" > "$RULES"
  reset_log
  write_floor_response "$RESPONSE" rule_2 0.8 0.5 "1.20${exponent}-20" 0.5 "1.20${exponent}-18" 0
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 0 "$code" "exponent probabilities resolve successfully"
  assert_contains "$out" '  status: clear' "exponent probabilities permit the qualifying runner-up"
  assert_contains "$out" '  fallback: rule_4 (A simple bug fix with a stated root cause.) probability 1.2e-18 clears its floor 1.2e-20; rule_2 probability 1.2e-20 is below its floor 1.2e-19' "all four fallback fields preserve exponents and trim mantissa zeros"
  assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "exponent probabilities resolve the runner-up profile"
done
cp "$FLOOR_RULES" "$RULES"

reset_log
write_floor_response "$RESPONSE" rule_2 0.76 0.02 0.76 0.02 0.08 0.12
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "no runner-up clearing its own floor is ambiguous"
assert_contains "$out" '  reason: rule_2 probability 0.76 below its floor 0.9; no other option clears its own floor' "the undeclared default keeps the global floor as a runner-up"
assert_not_contains "$out" '  fallback:' "no fallback is reported when none is taken"
assert_not_contains "$out" '  profile:' "ambiguous per-rule floor emits no profile"

jq '.rules[0].min_confidence = 0.1' "$FLOOR_RULES" > "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_2 0.76 0.12 0.76 0.0 0.12 0.0
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "equally probable runner-ups never break by option order"
assert_contains "$out" '  reason: rule_2 probability 0.76 below its floor 0.9; runner-up tie' "a runner-up tie is named"

cp "$FLOOR_RULES" "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_4 0.45 0.01 0.01 0.01 0.45 0.52
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "a declared floor below the global floor lets the picked rule resolve"

# A declared floor needs the same support from a rule as the pick or as a runner-up
jq '.rules[3].min_confidence = 0.3' "$FLOOR_RULES" > "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_4 0.25 0.25 0.05 0.05 0.35 0.30
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a picked rule clears its declared floor on its own probability, not the answer confidence"
assert_not_contains "$out" '  fallback:' "a picked rule that clears its own floor takes no fallback"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "the picked rule resolves at probability 0.35 over floor 0.3"

reset_log
write_floor_response "$RESPONSE" rule_2 0.95 0.05 0.55 0.05 0.30 0.05
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a high answer confidence does not lift a picked rule over its own floor"
assert_contains "$out" '  fallback: rule_4 (A simple bug fix with a stated root cause.) probability 0.3 clears its floor 0.3; rule_2 probability 0.55 is below its floor 0.9' "the runner-up clears the same floor it would need as the pick"

reset_log
write_floor_response "$RESPONSE" rule_2 0.55 0.05 0.55 0.05 0.25 0.10
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "a runner-up below its own floor is not taken"
assert_contains "$out" '  reason: rule_2 probability 0.55 below its floor 0.9; no other option clears its own floor' "the missed runner-up floor is named"
cp "$BASE_RULES" "$RULES"

reset_log
write_floor_response "$RESPONSE" rule_2 0.55 0.01 0.55 0.01 0.42 0.01
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: ambiguous' "without declared floors a low pick stays ambiguous"
assert_contains "$out" '  reason: confidence 0.55 below floor 0.6' "without declared floors the global floor reason is unchanged"
assert_not_contains "$out" '  fallback:' "without declared floors no runner-up is taken"

# A rule keeps its quota floor and its confidence floor as separate gates
jq '.rules[0].min_confidence = 0.5' "$BASE_RULES" > "$RULES"
reset_log
write_floor_response "$RESPONSE" rule_1 0.9 0.55 0.05 0.05 0.30 0.05
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a rule with both floors clears its confidence floor and still resolves"
assert_contains "$out" '  note: rule rule_1 floor model:fable below 20%: fall through to default' "the quota floor still applies after the confidence floor clears"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-high'" "quota-floor fall-through resolves among the default profiles"
cp "$BASE_RULES" "$RULES"
pass "per-rule confidence floors fall to the most probable runner-up that clears its own floor"

# --- the model sees only the task-describing brief sections --------------------
SCAFFOLD_BRIEF="$TMP_ROOT/scaffold-brief.md"
cat > "$SCAFFOLD_BRIEF" <<'MD'
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

# Task
Port the capture helper to Windows and build a signed installer.
```sh
# Not a section: a fenced heading stays inside Task
```
TASK-TAIL-MARKER

# Acceptance criteria
- AC1: the installer installs on a clean VM

# Herdr lifecycle declaration - NOT ENABLED
BOILERPLATE-HERDR stop and regenerate the brief.

# Setup
BOILERPLATE-SETUP never push to the default branch.

# Rules
1. BOILERPLATE-RULES never merge a PR.

# Firstmate instruction inbox
BOILERPLATE-INBOX

# Delegating read-only scouting
BOILERPLATE-SCOUTING

# Project memory
BOILERPLATE-MEMORY

# Acceptance evidence
BOILERPLATE-EVIDENCE

# Definition of done
Delivery contract: mode=no-mistakes
BOILERPLATE-DOD
MD
sed -i 's/^# Task$/# Task /; s/^# Acceptance criteria$/# Acceptance criteria /' "$SCAFFOLD_BRIEF"
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$SCAFFOLD_BRIEF"
sent=$(jq -r .state.task.brief "$LOG/body")
assert_contains "$sent" '# Task
Port the capture helper to Windows and build a signed installer.' "the task section is sent"
assert_contains "$sent" '# Acceptance criteria
- AC1: the installer installs on a clean VM' "the acceptance criteria section is sent"
assert_contains "$sent" '# Not a section: a fenced heading stays inside Task
```
TASK-TAIL-MARKER' "fenced lines stay inside the task section"
assert_not_contains "$sent" 'BOILERPLATE' "scaffold boilerplate is not sent"
assert_not_contains "$sent" 'Brief kind:' "a ship brief gets no kind line"
assert_not_contains "$sent" 'mode=' "a ship brief's delivery mode is not sent"

AC_ONLY_BRIEF="$TMP_ROOT/ac-only-brief.md"
printf '%s\n' '# Acceptance criteria' '- AC1: ship it' '# Rules' 'RULES-TEXT' > "$AC_ONLY_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$AC_ONLY_BRIEF"
assert_equals '# Acceptance criteria
- AC1: ship it' "$(jq -r .state.task.brief "$LOG/body")" "one recognized section is enough"

printf '%s\n' '# Task   ' 'Body text.' > "$AC_ONLY_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$AC_ONLY_BRIEF"
assert_equals '# Task
Body text.' "$(jq -r .state.task.brief "$LOG/body")" "a task heading with trailing blanks is recognized"

KIND_BRIEF="$TMP_ROOT/kind-brief.md"
cat > "$KIND_BRIEF" <<'MD'
# Task
Map where the pager drops the last line.

# Setup
You are in a disposable git worktree of pager.
This is a SCOUT task: the deliverable is a written report, not a PR.

# Rules
BOILERPLATE-RULES

# Definition of done
BOILERPLATE-DOD
MD
sed -i 's/^# Task$/# Task /' "$KIND_BRIEF"
reset_log
TYPESAFE_API_KEY=$KEY run code out err "$KIND_BRIEF"
sent=$(jq -r .state.task.brief "$LOG/body")
assert_contains "$sent" 'Brief kind: scout (report only)

# Task' "a scout brief's contract line names its kind"
assert_not_contains "$sent" 'This is a SCOUT task' "the scout contract line itself is not sent"
assert_not_contains "$sent" 'BOILERPLATE' "scout boilerplate is not sent"

reset_log
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_equals "$(cat "$BRIEF")" "$(jq -r .state.task.brief "$LOG/body")" "a brief with neither heading is sent whole"
pass "only the brief's task sections and scout tag reach the model, with a whole-brief fallback"

# --- escalate: captain approval ------------------------------------------------
reset_log
write_response "$RESPONSE" rule_3 0.95
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "escalate exits 0"
assert_contains "$out" '  status: escalate' "approval-gated rule escalates"
assert_contains "$out" "  reason: rule requires the captain's explicit approval before dispatch" "escalate names the approval gate"
assert_contains "$out" 'candidate: claude:fable  provider=claude  scope=model:fable  remaining=15%  spendPriority=-0.79  runway=projected_exhaustion  bounds=all_models:79%/projected_exhaustion,model:fable:15%/projected_exhaustion  -> eligible' "approval escalation preserves matched candidate evidence"
assert_not_contains "$out" '  profile:' "escalate emits no profile line"
pass "escalate: a rule declared approval: captain never yields a profile"

# --- rule floor fails: fall through to default -------------------------------
reset_log
write_response "$RESPONSE" rule_1 0.97
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "rule floor fall-through still resolves"
assert_contains "$out" '  note: rule rule_1 floor model:fable below 20%: fall through to default' "rule floor fall-through is explained"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-high'" "fall-through resolves among the default profiles"
assert_not_contains "$out" 'candidate: claude:fable' "the floored rule's own profile is not a candidate"

MISSING_RULE_FLOOR="$TMP_ROOT/missing-rule-floor.json"
jq '(.providers[] | select(.provider == "claude") | .quotaSemantics.effectiveAvailability) |= map(select(.scope != "model:fable"))' "$QUOTA" > "$MISSING_RULE_FLOOR"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$MISSING_RULE_FLOOR" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "an unverifiable rule floor escalates"
assert_contains "$out" '  reason: rule rule_1 floor claude/model:fable is unverifiable' "the unverifiable rule floor names its provider and scope"
assert_not_contains "$out" '  profile:' "an unverifiable rule floor never authorizes default routing"
pass "rule floor: known shortfall falls through while unavailable evidence escalates"

# --- declared provider and profile floor --------------------------------------
reset_log
write_response "$RESPONSE" rule_2 0.99
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: pi:openai-codex/gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%' "declared provider routes a Pi profile to the codex row"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%  spendPriority=-  runway=projected_exhaustion  -> not eligible: profile floor all_models below 50%' "profile floor makes a candidate ineligible with its reason"
assert_contains "$out" "  profile: --harness 'pi' --model 'openai-codex/gpt-5.6-sol'" "the remaining eligible candidate wins"

FLOOR_BOUNDS="$TMP_ROOT/floor-bounds.json"
jq '(.providers[] | select(.provider == "codex") | .quotaSemantics.effectiveAvailability) += [
  {"scope":"model:gpt-5.6-sol","status":"known","effectivePercentRemaining":10,"runway":{"status":"projected_exhaustion"},"selection":{"spendPriority":-0.9}}
]' "$QUOTA" > "$FLOOR_BOUNDS"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$FLOOR_BOUNDS" run code out err "$BRIEF"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%  spendPriority=-  runway=projected_exhaustion  bounds=all_models:31%/projected_exhaustion,model:gpt-5.6-sol:10%/projected_exhaustion  -> not eligible: profile floor all_models below 50%' "a failed profile floor reports its named row while retaining all bounds"

FLOOR_WITH_UNKNOWN="$TMP_ROOT/floor-with-unknown.json"
jq '(.providers[] | select(.provider == "codex") | .quotaSemantics) |= (.status = "partial" | .effectiveAvailability += [
  {"scope":"model:gpt-5.6-sol","status":"unknown","runway":{"status":"unknown"}}
])' "$QUOTA" > "$FLOOR_WITH_UNKNOWN"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$FLOOR_WITH_UNKNOWN" run code out err "$BRIEF"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=all_models  remaining=31%  spendPriority=-  runway=projected_exhaustion  bounds=all_models:31%/projected_exhaustion,model:gpt-5.6-sol:-%/unknown  -> not eligible: profile floor all_models below 50%' "a known profile-floor shortfall wins over unrelated unknown model evidence"

MISSING_PROFILE_FLOOR_RULES="$TMP_ROOT/missing-profile-floor-rules.json"
jq '.rules[1].use[1].floor.scope = "model:missing"' "$BASE_RULES" > "$MISSING_PROFILE_FLOOR_RULES"
cp "$MISSING_PROFILE_FLOOR_RULES" "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: codex:gpt-5.6-sol  provider=codex  scope=model:missing  remaining=-%  spendPriority=-  runway=-  -> eligible, unranked: profile floor model:missing is unverifiable: not rankable: disclosed uncertainty' "a missing profile floor remains eligible but unranked"
assert_not_contains "$out" 'profile floor model:missing below' "missing profile evidence is not described as a shortfall"
assert_contains "$out" "  profile: --harness 'pi' --model 'openai-codex/gpt-5.6-sol'" "another candidate may clear without misrepresenting missing floor evidence"
cp "$BASE_RULES" "$RULES"
pass "declared provider and profile floor evidence are applied in code"

# --- declared quota_scope: a profile ranks on the pool it spends --------------
# agy reports one row per pool (gemini, claude_gpt), never all_models, so a
# Gemini profile must declare the scope it spends. The declared scope joins the
# ordinary applicable rows; without it the candidate is unranked, as before.
SCOPED_QUOTA="$TMP_ROOT/scoped-quota.json"
jq '.providers += [
  {"provider":"agy","state":{"status":"fresh"},"quotaSemantics":{"status":"known","effectiveAvailability":[
    {"scope":"gemini","status":"known","effectivePercentRemaining":93,"runway":{"status":"projected_exhaustion"},"selection":{"spendPriority":0.98}},
    {"scope":"claude_gpt","status":"known","effectivePercentRemaining":99,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.99}} ]}}
]' "$QUOTA" > "$SCOPED_QUOTA"
SCOPED_RULES="$TMP_ROOT/scoped-rules.json"
cat > "$SCOPED_RULES" <<'JSON'
{
  "rules": [
    {
      "when": "Antigravity pilot work.",
      "use": [
        { "harness": "agy", "model": "gemini-4-neon", "effort": "high", "provider": "agy", "quota_scope": "gemini" },
        { "harness": "omp", "model": "claude-opus-5-5", "effort": "high", "provider": "claude" }
      ]
    }
  ],
  "default": { "harness": "claude", "model": "opus" }
}
JSON
cp "$SCOPED_RULES" "$RULES"
reset_log
cat > "$RESPONSE" <<'JSON'
{"model":"jev-1.13.0","answers":{"rule":{"type":"choice","choice":"rule_1","confidence":0.95,"probabilities":{"rule_1":0.95,"default":0.05}}},"usage":{"input_tokens":100,"output_tokens":60}}
JSON
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCOPED_QUOTA" run code out err "$BRIEF"
assert_contains "$out" '  status: clear' "a scoped agy candidate can win a mixed array"
assert_contains "$out" 'candidate: agy:gemini-4-neon  provider=agy  scope=gemini  remaining=93%  spendPriority=0.98  runway=projected_exhaustion  -> eligible' "the declared scope is the agy candidate's ranking evidence"
assert_contains "$out" "  profile: --harness 'agy' --model 'gemini-4-neon' --effort 'high'" "the higher spendPriority on the declared pool is chosen"
pass "quota_scope ranks an agy profile on its own pool"

SCOPED_LOW="$TMP_ROOT/scoped-low.json"
jq '(.providers[] | select(.provider == "agy") | .quotaSemantics.effectiveAvailability[] | select(.scope == "gemini")) |= (.effectivePercentRemaining = 20 | .selection.spendPriority = -0.9)' "$SCOPED_QUOTA" > "$SCOPED_LOW"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCOPED_LOW" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'omp' --model 'claude-opus-5-5' --effort 'high'" "a lower gemini spendPriority loses the argmax to the next candidate"
assert_contains "$out" 'candidate: agy:gemini-4-neon  provider=agy  scope=gemini  remaining=20%  spendPriority=-0.9  runway=projected_exhaustion  -> eligible' "the losing agy candidate still reports its pool evidence"

SCOPED_FLOORED_RULES="$TMP_ROOT/scoped-floored-rules.json"
jq '.rules[0].use[0].floor = {"scope":"gemini","min_percent":30}' "$SCOPED_RULES" > "$SCOPED_FLOORED_RULES"
cp "$SCOPED_FLOORED_RULES" "$RULES"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCOPED_LOW" run code out err "$BRIEF"
assert_contains "$out" '-> not eligible: profile floor gemini below 30%' "a floored gemini row makes the agy candidate ineligible"
assert_contains "$out" "  profile: --harness 'omp' --model 'claude-opus-5-5' --effort 'high'" "the next candidate is chosen when the declared pool is under its floor"
pass "a low or floored declared pool falls through to the next candidate"

SCOPED_UNDECLARED_RULES="$TMP_ROOT/scoped-undeclared-rules.json"
jq '.rules[0].use[0] |= del(.quota_scope)' "$SCOPED_RULES" > "$SCOPED_UNDECLARED_RULES"
cp "$SCOPED_UNDECLARED_RULES" "$RULES"
reset_log
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$SCOPED_QUOTA" run code out err "$BRIEF"
assert_contains "$out" 'candidate: agy:gemini-4-neon  provider=agy  -> eligible, unranked: no applicable quota row for provider agy: disclosed uncertainty' "without quota_scope the agy candidate stays unranked exactly as before"
assert_contains "$out" "  profile: --harness 'omp' --model 'claude-opus-5-5' --effort 'high'" "an unranked agy candidate never wins on its pool row"
cp "$BASE_RULES" "$RULES"
pass "absent quota_scope leaves applicability unchanged"

# --- malformed ranking evidence is never ordered -------------------------------
reset_log
NONNUMERIC="$TMP_ROOT/nonnumeric-spend-priority.json"
jq '(.providers[] | select(.provider == "devin") | .quotaSemantics.effectiveAvailability[] | select(.scope == "all_models") | .selection.spendPriority) = "high"' "$QUOTA" > "$NONNUMERIC"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$NONNUMERIC" run code out err "$BRIEF"
assert_contains "$out" 'candidate: devin:swe-4.6-medium  provider=devin  scope=all_models  remaining=91%  spendPriority=-  runway=through_reset  -> eligible, unranked: spendPriority missing or non-numeric at all_models: not rankable: disclosed uncertainty' "a nonnumeric spendPriority remains eligible but unranked"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high'" "numeric evidence wins without mixed-type ordering"
pass "nonnumeric spendPriority evidence is never ranked"

# --- partial providers retain their known row evidence --------------------------
reset_log
PARTIAL="$TMP_ROOT/partial.json"
jq '(.providers[] | select(.provider == "devin") | .quotaSemantics.status) = "partial"' "$QUOTA" > "$PARTIAL"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PARTIAL" run code out err "$BRIEF"
assert_contains "$out" 'candidate: devin:swe-4.6-medium  provider=devin  scope=all_models  remaining=91%  spendPriority=0.7597  runway=through_reset  -> eligible' "a known row from a partial provider remains rankable"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "partial provider evidence can win the argmax"

PARTIAL_UNKNOWN="$TMP_ROOT/partial-unknown.json"
jq '(.providers[] | select(.provider == "devin") | .quotaSemantics) |= (.status = "partial" | .effectiveAvailability += [
  {"scope":"model:swe-4.6-medium","status":"unknown","runway":{"status":"unknown"}}
])' "$QUOTA" > "$PARTIAL_UNKNOWN"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PARTIAL_UNKNOWN" run code out err "$BRIEF"
assert_contains "$out" 'candidate: devin:swe-4.6-medium  provider=devin  scope=model:swe-4.6-medium  remaining=-%  spendPriority=-  runway=-  bounds=all_models:91%/through_reset,model:swe-4.6-medium:-%/unknown  -> eligible, unranked: quota row model:swe-4.6-medium unknown: not rankable: disclosed uncertainty' "an unknown exact-model row preserves partial known evidence without ranking"
assert_contains "$out" '  note: 2 eligible candidate(s) unranked (devin, kimi)' "clear result lists every provider with unranked uncertainty"
assert_contains "$out" "  profile: --harness 'claude' --model 'sonnet' --effort 'high'" "another measured candidate can clear"

PARTIAL_EXHAUSTED="$TMP_ROOT/partial-exhausted.json"
jq '(.providers[] | select(.provider == "devin") | .quotaSemantics) |= (.status = "partial" | .effectiveAvailability += [
  {"scope":"model:swe-4.6-medium","status":"unknown","runway":{"status":"unknown"}}
] | .effectiveAvailability[] |= if .scope == "all_models" then .effectivePercentRemaining = 0 | .runway.status = "exhausted_now" else . end)' "$QUOTA" > "$PARTIAL_EXHAUSTED"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PARTIAL_EXHAUSTED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: devin:swe-4.6-medium  provider=devin  scope=all_models  remaining=0%  spendPriority=-  runway=exhausted_now  bounds=all_models:0%/exhausted_now,model:swe-4.6-medium:-%/unknown  -> not eligible: runway exhausted_now at all_models' "known exhaustion vetoes a candidate despite unknown exact-model evidence"
assert_contains "$out" '  note: 1 eligible candidate(s) unranked (kimi)' "an exhausted candidate is excluded from the unranked uncertainty note"

UNKNOWN_EXHAUSTED="$TMP_ROOT/unknown-exhausted.json"
jq '(.providers[] | select(.provider == "devin") | .quotaSemantics) = {
  "status":"unknown","effectiveAvailability":[
    {"scope":"all_models","status":"unknown","runway":{"status":"exhausted_now"}}
  ]
}' "$QUOTA" > "$UNKNOWN_EXHAUSTED"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$UNKNOWN_EXHAUSTED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: devin:swe-4.6-medium  provider=devin  scope=all_models  remaining=-%  spendPriority=-  runway=exhausted_now  -> not eligible: runway exhausted_now at all_models' "unknown provider semantics cannot mask concrete exhaustion"

NO_APPLICABLE="$TMP_ROOT/no-applicable.json"
jq '(.providers[] | select(.provider == "devin") | .quotaSemantics.effectiveAvailability) = [
  {"scope":"model:other","status":"known","effectivePercentRemaining":91,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.8}}
]' "$QUOTA" > "$NO_APPLICABLE"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$NO_APPLICABLE" run code out err "$BRIEF"
assert_contains "$out" 'candidate: devin:swe-4.6-medium  provider=devin  -> eligible, unranked: no applicable quota row for provider devin: disclosed uncertainty' "a candidate without an applicable row remains eligible but unranked"
assert_contains "$out" '  note: 2 eligible candidate(s) unranked (devin, kimi)' "no-applicable-row uncertainty appears in the clear-result note"
pass "partial and missing quota evidence remain eligible but unranked"

# --- provider-wide rows remain bounds beside exact model rows ------------------
reset_log
BOUNDED="$TMP_ROOT/bounded.json"
jq '(.providers[] | select(.provider == "claude") | .quotaSemantics.effectiveAvailability) += [
  {"scope":"model:sonnet","status":"known","effectivePercentRemaining":99,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.9}}
]' "$QUOTA" > "$BOUNDED"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$BOUNDED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=79%  spendPriority=-0.4627' "the limiting provider-wide row drives ranking"
assert_contains "$out" 'bounds=all_models:79%/projected_exhaustion,model:sonnet:99%/through_reset' "all applicable quota bounds are disclosed"

EXHAUSTED_WIDE="$TMP_ROOT/exhausted-wide.json"
jq '(.providers[] | select(.provider == "claude") | .quotaSemantics.effectiveAvailability[] | select(.scope == "all_models")) |= (.effectivePercentRemaining = 0 | .runway.status = "exhausted_now")' "$BOUNDED" > "$EXHAUSTED_WIDE"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$EXHAUSTED_WIDE" run code out err "$BRIEF"
assert_contains "$out" 'candidate: claude:sonnet  provider=claude  scope=all_models  remaining=0%' "the exhausted account-wide bound is the candidate evidence"
assert_contains "$out" '-> not eligible: runway exhausted_now at all_models' "a healthy exact row cannot bypass an exhausted account-wide bound"
pass "provider-wide and exact quota rows combine into one limiting candidate"

# --- default choice ------------------------------------------------------------
reset_log
write_response "$RESPONSE" default 0.88
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  rule: default (No listed rule applies to this task.)' "default names the fixed neutral none option"
assert_contains "$out" '  note: no rule matched' "default is explained"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-high'" "default resolves by argmax"
pass "default: no rule matched resolves among the default profiles"

# --- genuine tie escalates ---------------------------------------------------------
reset_log
TIE="$TMP_ROOT/tie.json"
write_quota "$TIE" 0.5 0.5
write_response "$RESPONSE" default 0.88
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$TIE" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "tie escalates"
assert_contains "$out" '  reason: genuine spendPriority tie' "tie is named"
pass "tie: equal spendPriority never breaks by array order"

# --- peak pricing: an off-peak boost that never changes eligibility ------------
# A profile may declare peak_pricing: the UTC clock windows when its provider
# costs more, and the cost multiplier. Outside those windows (weekday off-peak
# and all weekend) the resolver multiplies that candidate's ranking weight by
# the multiplier before the argmax; inside a peak window it ranks unadjusted.
# The clock is pinned through FM_DISPATCH_CLOCK_UTC so these cases never depend
# on when the suite runs.
PEAK_RULES="$TMP_ROOT/peak-rules.json"
cat > "$PEAK_RULES" <<'JSON'
{
  "rules": [
    {
      "when": "Work that a peak-priced provider serves.",
      "use": [
        {
          "harness": "omp",
          "model": "opencode-go/deepseek-v4.1-flash",
          "provider": "google",
          "peak_pricing": {
            "multiplier": 2,
            "windows": [
              { "weekdays": ["mon", "tue", "wed", "thu", "fri"], "start": "01:00", "end": "04:00" },
              { "weekdays": ["mon", "tue", "wed", "thu", "fri"], "start": "06:00", "end": "10:00" }
            ]
          }
        },
        { "harness": "omp", "model": "opencode-go/kimi-k3", "provider": "zai" }
      ]
    }
  ]
}
JSON
PEAK_PLAIN="$TMP_ROOT/peak-plain.json"
jq 'del(.rules[0].use[0].peak_pricing)' "$PEAK_RULES" > "$PEAK_PLAIN"

write_peak_response() {  # <path>
  cat > "$1" <<'JSON'
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "rule_1", "confidence": 0.9,
    "probabilities": { "rule_1": 0.95, "default": 0.05 } } },
  "usage": { "input_tokens": 812, "output_tokens": 60 } }
JSON
}

reset_log
cp "$PEAK_RULES" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T05:00:00Z TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "a weekday off-peak instant resolves"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/deepseek-v4.1-flash'" "off-peak boosts a below-leader weight past the leader"
assert_contains "$out" 'candidate: omp:opencode-go/deepseek-v4.1-flash  provider=google  scope=all_models  remaining=72%  spendPriority=0.3  offpeak=x2  runway=through_reset  -> eligible' "the off-peak boost shows on the adjusted candidate line"
assert_contains "$out" 'candidate: omp:opencode-go/kimi-k3  provider=zai  scope=all_models  remaining=64%  spendPriority=0.4  runway=through_reset  -> eligible' "an undeclared candidate keeps its unadjusted line"
assert_not_contains "$(grep 'candidate: omp:opencode-go/kimi-k3' <<<"$out")" 'offpeak=' "an undeclared candidate shows no adjustment"
pass "off-peak: a declared candidate more than half the leader's weight wins after the boost"

# The fork's Prewalk target and quota and peak-pricing evidence reach the task
# record fm-spawn.sh binds and copies, unchanged.
PEAK_TASK_BRIEF="$HOME_DIR/data/peak-fix/brief.md"
mkdir -p "$(dirname "$PEAK_TASK_BRIEF")"
cp "$BRIEF" "$PEAK_TASK_BRIEF"
reset_log
jq '.rules[0].use[0].prewalk_into = "openai-codex/gpt-5.6-luna:xhigh"' "$PEAK_RULES" > "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T05:00:00Z TYPESAFE_API_KEY=$KEY run code out err "$PEAK_TASK_BRIEF"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/deepseek-v4.1-flash' --prewalk-into 'openai-codex/gpt-5.6-luna:xhigh'" \
  "the off-peak OMP pick prints its Prewalk target"
assert_equals '{"harness":"omp","model":"opencode-go/deepseek-v4.1-flash","effort":null,"prewalk_into":"openai-codex/gpt-5.6-luna:xhigh"}' \
  "$(jq -c .profile "$HOME_DIR/data/peak-fix/dispatch-resolution.json")" "the record binds the printed Prewalk target"
assert_equals '{"provider":"google","scope":"all_models","pct":72,"spendPriority":0.3,"adjustment":"offpeak=x2","runway":"through_reset","multiplier":2,"prewalk_into":"openai-codex/gpt-5.6-luna:xhigh"}' \
  "$(jq -c '.selection | {provider, scope, pct, spendPriority, adjustment, runway, multiplier: .profile.peak_pricing.multiplier, prewalk_into: .profile.prewalk_into}' "$HOME_DIR/data/peak-fix/dispatch-resolution.json")" \
  "the record keeps the chosen quota, peak-pricing, and off-peak evidence under the resolver's own names"
pass "task record: Prewalk and quota and peak-pricing fields survive into the record unchanged"

reset_log
cp "$PEAK_RULES" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-14T02:00:00Z TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "a weekend instant resolves"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/deepseek-v4.1-flash'" "the weekend boost applies inside the clock window"
assert_contains "$out" 'spendPriority=0.3  offpeak=x2' "the weekend candidate line shows the boost"
pass "weekend: the same off-peak boost applies inside a declared clock window"

reset_log
cp "$PEAK_RULES" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T02:00:00Z TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
peak_out=$out
assert_contains "$peak_out" "  profile: --harness 'omp' --model 'opencode-go/kimi-k3'" "peak ranks by the unadjusted weight"
assert_not_contains "$peak_out" 'offpeak=' "peak output shows no adjustment"
reset_log
cp "$PEAK_PLAIN" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T02:00:00Z TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
plain_out=$out
assert_equals "$(grep -v 'latency_ms:' <<<"$peak_out")" "$(grep -v 'latency_ms:' <<<"$plain_out")" "peak output is identical to a run with no window declared"
pass "peak: ranking and output are identical to no declared window"

MIDNIGHT_RULES="$TMP_ROOT/midnight-rules.json"
jq '.rules[0].use[0].peak_pricing.windows = [{"weekdays": ["fri"], "start": "00:00", "end": "00:01"}]' "$PEAK_RULES" > "$MIDNIGHT_RULES"
cat > "$FAKEBIN/date" <<'SH'
#!/usr/bin/env bash
for format in "$@"; do :; done
case "$format" in
  +%u|+%H:%M|'+%u %H:%M')
    if [ -s "$FM_TEST_CLOCK_LOG" ]; then
      dow=6 hhmm=00:00
    else
      dow=5 hhmm=23:59
    fi
    printf '%s\n' sampled >> "$FM_TEST_CLOCK_LOG"
    case "$format" in
      +%u) printf '%s\n' "$dow" ;;
      +%H:%M) printf '%s\n' "$hhmm" ;;
      *) printf '%s %s\n' "$dow" "$hhmm" ;;
    esac
    ;;
  *) exec "$FM_TEST_REAL_DATE" "$@" ;;
esac
SH
chmod +x "$FAKEBIN/date"
export FM_TEST_REAL_DATE FM_TEST_CLOCK_LOG
FM_TEST_REAL_DATE=$(command -v date)
FM_TEST_CLOCK_LOG="$TMP_ROOT/clock-log"
for clock_override in '' 2026-11-13T23:59:59Z; do
  reset_log
  : > "$FM_TEST_CLOCK_LOG"
  cp "$MIDNIGHT_RULES" "$RULES"
  write_peak_response "$RESPONSE"
  FM_DISPATCH_CLOCK_UTC="$clock_override" TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 0 "$code" "a midnight-crossing clock resolves ($clock_override)"
  assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/deepseek-v4.1-flash'" "Friday 23:59 is off-peak; mixing Friday with Saturday 00:00 would select the other model"
  assert_contains "$out" 'spendPriority=0.3  offpeak=x2' "both clock fields describe the same off-peak instant"
  assert_equals "$(cat "$FM_TEST_CLOCK_LOG")" sampled "the UTC clock is sampled once ($clock_override)"
done
rm "$FAKEBIN/date"
pass "live and overridden clocks capture weekday and time together across midnight"

reset_log
PEAK_FLOOR="$TMP_ROOT/peak-floor.json"
jq '.rules[0].use[0].floor = {"scope": "all_models", "min_percent": 80}' "$PEAK_RULES" > "$PEAK_FLOOR"
cp "$PEAK_FLOOR" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T05:00:00Z TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" 'candidate: omp:opencode-go/deepseek-v4.1-flash  provider=google  scope=all_models  remaining=72%  spendPriority=-  runway=through_reset  -> not eligible: profile floor all_models below 80%' "an off-peak declared candidate below its floor stays ineligible"
assert_not_contains "$(grep 'candidate: omp:opencode-go/deepseek-v4.1-flash' <<<"$out")" 'offpeak=' "an ineligible candidate shows no adjustment"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/kimi-k3'" "the remaining candidate still resolves"

reset_log
PEAK_EXHAUSTED="$TMP_ROOT/peak-exhausted.json"
jq '(.providers[] | select(.provider == "google") | .quotaSemantics.effectiveAvailability[] | .runway.status) = "exhausted_now"' "$QUOTA" > "$PEAK_EXHAUSTED"
cp "$PEAK_RULES" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T05:00:00Z TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PEAK_EXHAUSTED" run code out err "$BRIEF"
assert_contains "$out" 'candidate: omp:opencode-go/deepseek-v4.1-flash  provider=google  scope=all_models  remaining=72%  spendPriority=-  runway=exhausted_now  -> not eligible: runway exhausted_now at all_models' "an off-peak declared candidate with exhausted runway stays ineligible"
assert_not_contains "$(grep 'candidate: omp:opencode-go/deepseek-v4.1-flash' <<<"$out")" 'offpeak=' "an exhausted candidate shows no adjustment"

reset_log
PEAK_TIE_RULES="$TMP_ROOT/peak-tie-rules.json"
jq '.rules[0].use[1].peak_pricing = .rules[0].use[0].peak_pricing' "$PEAK_RULES" > "$PEAK_TIE_RULES"
PEAK_TIE_QUOTA="$TMP_ROOT/peak-tie-quota.json"
jq '(.providers[] | select(.provider == "zai") | .quotaSemantics.effectiveAvailability[] | .selection.spendPriority) = 0.3' "$QUOTA" > "$PEAK_TIE_QUOTA"
cp "$PEAK_TIE_RULES" "$RULES"
write_peak_response "$RESPONSE"
FM_DISPATCH_CLOCK_UTC=2026-11-12T05:00:00Z TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$PEAK_TIE_QUOTA" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "an off-peak tie still escalates"
assert_contains "$out" '  reason: genuine spendPriority tie' "an off-peak tie is named"
assert_not_contains "$out" '  profile:' "an off-peak tie emits no profile"
pass "eligibility and ties read the same evidence with and without a declared window"

for bad_pricing in \
  '.rules[0].use[0].peak_pricing.multiplier = 1' \
  '.rules[0].use[0].peak_pricing.multiplier = 0.5' \
  '.rules[0].use[0].peak_pricing.multiplier = "2"' \
  '.rules[0].use[0].peak_pricing.windows = []' \
  '.rules[0].use[0].peak_pricing.windows[0].start = "24:00"' \
  '.rules[0].use[0].peak_pricing.windows[0].start = "1:00"' \
  '.rules[0].use[0].peak_pricing.windows[0].end = "04:00x"' \
  '.rules[0].use[0].peak_pricing.windows[0].start = "01:00\n"' \
  '.rules[0].use[0].peak_pricing.windows[0].end = "04:00\n"' \
  '.default = .rules[0].use | .default[0].peak_pricing.windows[0].start = "01:00\n"' \
  '.default = .rules[0].use | .default[0].peak_pricing.windows[0].end = "04:00\n"' \
  '.rules[0].use[0].peak_pricing.windows[0].start = "04:00"' \
  '.rules[0].use[0].peak_pricing.windows[0].weekdays = ["funday"]' \
  '.rules[0].use[0].peak_pricing.windows[0].weekdays = []' \
  '.rules[0].use[0].peak_pricing = "2x"'; do
  jq "$bad_pricing" "$PEAK_RULES" > "$RULES"
  reset_log
  TYPESAFE_API_KEY=$KEY FM_DISPATCH_CLOCK_UTC=2026-11-12T05:00:00Z run code out err "$BRIEF"
  expect_code 2 "$code" "malformed peak_pricing exits 2 ($bad_pricing)"
  assert_contains "$err" 'peak_pricing' "the malformed declaration names the field ($bad_pricing)"
  assert_absent "$LOG/argv" "malformed peak_pricing never reaches the network ($bad_pricing)"
done
cp "$BASE_RULES" "$RULES"
write_response "$RESPONSE" default 0.88
pass "a malformed peak_pricing declaration is an actionable configuration error"

# --- nothing rankable escalates -------------------------------------------------
reset_log
NONE="$TMP_ROOT/none.json"
jq '.providers |= map(if .provider == "devin" or .provider == "claude" then .quotaSemantics.effectiveAvailability |= map(.runway.status = "exhausted_now") else . end)' "$QUOTA" > "$NONE"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$NONE" run code out err "$BRIEF"
assert_contains "$out" '  status: escalate' "no rankable candidate escalates"
assert_contains "$out" '  reason: no rankable eligible candidate' "no-candidate reason"
assert_contains "$out" '-> not eligible: runway exhausted_now' "exhausted candidates keep their reason"
pass "no rankable candidate: the tool escalates instead of guessing"

# --- quota-axi is read exactly once --------------------------------------------
reset_log
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 0 "$code" "quota-axi path exits 0"
assert_equals '--json' "$(cat "$LOG/quota-axi.calls")" "quota-axi --json is called exactly once"
assert_contains "$out" "  profile: --harness 'devin' --model 'swe-4.6-medium'" "quota-axi snapshot drives the argmax"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_QUOTA_FAIL=1 run code out err "$BRIEF"
expect_code 0 "$code" "quota-axi failure exits 0"
assert_contains "$out" '  status: error' "quota-axi failure is an error outcome"
assert_contains "$out" '  reason: quota-axi --json failed' "quota-axi failure is named"
pass "quota evidence comes from one quota-axi --json read, and its failure is an error outcome"

# --- quota-axi schema versions: 5 and 6 accepted, anything else refused ---------
# Schema 6 is account-expanded: every row carries accountKey and a provider may
# repeat once per lane. The default lane must win over a rosier non-default lane.
V6="$TMP_ROOT/quota-v6.json"
jq '.schemaVersion = 6
  | .providers |= map(. + {accountKey: "default", accountKeys: ["default"]})
  | .providers += [
      {provider: "claude", accountKey: "alt", accountKeys: ["alt"], state: {status: "fresh"}, quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known", effectivePercentRemaining: 99, runway: {status: "through_reset"}, selection: {spendPriority: 0.99}},
        {scope: "model:fable", status: "known", effectivePercentRemaining: 95, runway: {status: "through_reset"}, selection: {spendPriority: 0.95}}]}},
      {provider: "devin", accountKey: "alt", accountKeys: ["alt"], state: {status: "fresh"}, quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known", effectivePercentRemaining: 99, runway: {status: "through_reset"}, selection: {spendPriority: 5}}]}}]' "$QUOTA" > "$V6"
for version_case in "5:$QUOTA" "6:$V6"; do
  version=${version_case%%:*}; fixture=${version_case#*:}
  reset_log
  cp "$BASE_RULES" "$RULES"
  write_response "$RESPONSE" rule_4 0.9
  TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$fixture" run code out err "$BRIEF"
  expect_code 0 "$code" "schema $version exits 0"
  assert_not_contains "$out" 'invalid snapshot' "schema $version is a valid snapshot"
  assert_contains "$out" '  status: clear' "schema $version resolves"
  assert_contains "$out" 'devin:swe-4.6-medium  provider=devin  scope=all_models  remaining=91%  spendPriority=0.7597' "schema $version reads the default lane's headroom and priority"
  write_response "$RESPONSE" rule_1 0.9
  TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$fixture" run code out err "$BRIEF"
  assert_contains "$out" 'rule rule_1 floor model:fable below 20%' "schema $version floor reads the default lane's model:fable window (15%)"
done
reset_log
V7="$TMP_ROOT/quota-v7.json"
jq '.schemaVersion = 7' "$V6" > "$V7"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$V7" run code out err "$BRIEF"
expect_code 0 "$code" "schema 7 exits 0"
assert_contains "$out" '  status: error' "schema 7 is an error outcome"
assert_contains "$out" '  reason: quota-axi --json returned an invalid snapshot' "schema 7 is refused as an invalid snapshot"
jq '.providers[-1].accountKey = "default"' "$V6" > "$V7"
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$V7" run code out err "$BRIEF"
assert_contains "$out" '  reason: quota-axi --json returned an invalid snapshot' "schema 6 with a duplicate provider lane is refused"
pass "schema 5 and 6 snapshots are read from the right lane and window; schema 7 is refused"

# --- account lanes: one profile expands to one candidate per mapped account ----
# config/quota-account-lanes.json maps a quota provider family to the concrete
# provider ids that spend each of its accounts. The resolver must rank each
# mapped lane on that lane's own quota row, emit the chosen account's provider
# in the profile model, report every unverifiable or unmapped account, and leave
# an unmapped family on the single collapsed lane exactly as before.
LANE_RULES="$TMP_ROOT/lane-rules.json"
cat > "$LANE_RULES" <<'JSON'
{
  "rules": [
    {
      "when": "Crew work that runs on the captain's OpenCode Go subscription.",
      "use": { "harness": "omp", "model": "opencode-go/deepseek-v4.1-flash", "effort": "high", "provider": "opencode-go" }
    }
  ],
  "default": [
    { "harness": "claude", "model": "sonnet", "effort": "high" }
  ]
}
JSON
cat > "$LANE_RULES.no-model" <<'JSON'
{
  "rules": [
    {
      "when": "Crew work on the captain's OpenCode Go subscription with no named model.",
      "use": { "harness": "omp", "effort": "high", "provider": "opencode-go" }
    }
  ]
}
JSON
LANES="$HOME_DIR/config/quota-account-lanes.json"
MISSING_LANE_RULES="$TMP_ROOT/lane-rules-missing.json"
jq '.rules[0].use.model = "opencode-go/muse-spark-1.3-contributor"' "$LANE_RULES" > "$MISSING_LANE_RULES"

write_lane_response() {  # <path> <choice> <confidence>
  cat > "$1" <<JSON
{ "model": "jev-1.13.0",
  "answers": { "rule": { "type": "choice", "choice": "$2", "confidence": $3,
    "probabilities": { "rule_1": 0.97, "default": 0.03 } } },
  "usage": { "input_tokens": 640, "output_tokens": 41 } }
JSON
}

# Schema 6 snapshot with three opencode-go lanes: the built-in credential's own
# "default" lane plus two mapped account lanes. <all> sets every lane's
# all_models and model-scope spendPriority for the account the caller names.
write_lane_quota() {  # <path> <default-priority> <acct-a-priority> <acct-b-priority>
  local path=$1 da=$2 pa=$3 pb=$4
  jq --argjson da "$da" --argjson pa "$pa" --argjson pb "$pb" '
    .schemaVersion = 6
    | .providers |= map(. + {accountKey: "default", accountKeys: ["default"]})
    | .providers |= map(select(.provider != "opencode-go"))
    | .providers += [
      {provider: "opencode-go", accountKey: "default", accountKeys: ["default"], state: {status: "fresh"}, quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known", effectivePercentRemaining: 88, runway: {status: "projected_exhaustion"}, selection: {spendPriority: $da}}]}},
      {provider: "opencode-go", accountKey: "acct-a", accountKeys: ["acct-a"], state: {status: "fresh"}, quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known", effectivePercentRemaining: 41, runway: {status: "projected_exhaustion"}, selection: {spendPriority: $pa}},
        {scope: "model:deepseek-v4.1-flash", status: "known", effectivePercentRemaining: 37, runway: {status: "projected_exhaustion"}, selection: {spendPriority: $pa}}]}},
      {provider: "opencode-go", accountKey: "acct-b", accountKeys: ["acct-b"], state: {status: "fresh"}, quotaSemantics: {status: "known", effectiveAvailability: [
        {scope: "all_models", status: "known", effectivePercentRemaining: 73, runway: {status: "through_reset"}, selection: {spendPriority: $pb}}]}}]' "$QUOTA" > "$path"
}
LANE_QUOTA="$TMP_ROOT/lane-quota.json"
# Avoid trailing zeroes: jq versions differ in preserving JSON number spelling.
write_lane_quota "$LANE_QUOTA" 0.95 0.3 0.9

# The lane provider ids are checked against the harness's own model catalog, so
# the stub answers with exactly the providers these cases map.
lane_catalog() {  # <path> <provider id>...
  local path=$1 first=1 p
  shift
  {
    printf '{"models":['
    for p in "$@"; do
      [ "$first" = 1 ] || printf ','
      first=0
      printf '{"provider":"%s","id":"deepseek-v4.1-flash","selector":"%s/deepseek-v4.1-flash"}' "$p" "$p"
      printf ',{"provider":"%s","id":"muse-spark-1.3-contributor","selector":"%s/muse-spark-1.3-contributor"}' "$p" "$p"
    done
    printf ']}'
  } > "$path"
}
LANE_CATALOG="$TMP_ROOT/lane-catalog.json"
lane_catalog "$LANE_CATALOG" opencode-go opencode-go-a opencode-go-b opencode-go-gone

cat > "$LANES" <<'JSON'
{
  "providers": {
    "opencode-go": {
      "acct-a": "opencode-go-a",
      "acct-b": "opencode-go-b"
    }
  }
}
JSON
reset_log
cp "$LANE_RULES" "$RULES"
write_lane_response "$RESPONSE" rule_1 0.93
FM_FAKE_OMP_CATALOG="$(cat "$LANE_CATALOG")" TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
expect_code 0 "$code" "account lanes exit 0"
assert_contains "$out" '  status: clear' "account lanes resolve"
assert_contains "$out" "  candidate: omp:opencode-go-a/deepseek-v4.1-flash  provider=opencode-go  account=acct-a  scope=all_models  remaining=41%  spendPriority=0.3  runway=projected_exhaustion" "the first mapped account is its own candidate on its own lane"
assert_contains "$out" "  candidate: omp:opencode-go-b/deepseek-v4.1-flash  provider=opencode-go  account=acct-b  scope=all_models  remaining=73%  spendPriority=0.9  runway=through_reset  -> eligible" "the second mapped account is ranked on its own lane"
assert_contains "$out" '  candidate: omp:opencode-go/deepseek-v4.1-flash  provider=opencode-go  account=default  -> not eligible: account lane default is not in the account mapping' "a snapshot lane the mapping does not name is reported, never used"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go-b/deepseek-v4.1-flash' --effort 'high'" "the profile names the chosen account's provider"
assert_not_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/deepseek-v4.1-flash'" "the built-in credential's lane is never chosen while the mapping omits it"
pass "a mapped family expands into one candidate per account, ranked on each lane's own row"

for harness in opencode pi pi-signed; do
  reset_log
  jq --arg harness "$harness" '.rules[0].use.harness = $harness | del(.rules[0].use.effort)' "$LANE_RULES" > "$RULES"
  FM_FAKE_OMP_CATALOG_FAIL=1 TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
  expect_code 0 "$code" "$harness on a mapped family exits 0"
  assert_contains "$out" '  status: clear' "$harness retains collapsed-lane resolution"
  assert_contains "$out" "candidate: $harness:opencode-go/deepseek-v4.1-flash  provider=opencode-go  scope=all_models  remaining=88%  spendPriority=0.95" "$harness reads the default collapsed lane"
  assert_contains "$out" "  profile: --harness '$harness' --model 'opencode-go/deepseek-v4.1-flash'" "$harness keeps its declared model"
  assert_not_contains "$out" 'account=' "$harness gains no account field or unmapped candidates"
  assert_absent "$LOG/omp.calls" "$harness never consults another harness catalog"
done
cp "$LANE_RULES" "$RULES"

EXHAUSTED_LANES="$TMP_ROOT/exhausted-lanes.json"
jq '(.providers[] | select(.provider == "opencode-go") | .quotaSemantics.effectiveAvailability[]) |= (.effectivePercentRemaining = 0 | .runway.status = "exhausted_now")' "$LANE_QUOTA" > "$EXHAUSTED_LANES"
for harness in omp opencode pi pi-signed; do
  reason=$(PATH="$FAKEBIN:$BASE_PATH" QUOTA_AXI_FIXTURE="$EXHAUSTED_LANES" bash -c '
    . "$1/bin/fm-quota-axi-lib.sh"
    fm_quota_profile_fallback_reason "$2" "$3"
  ' _ "$ROOT" "$harness" opencode-go-dnth/deepseek-v4.1-flash)
  assert_equals '' "$reason" "$harness account model has no predictive fallback from collapsed family quota"
done
reason=$(PATH="$FAKEBIN:$BASE_PATH" QUOTA_AXI_FIXTURE="$EXHAUSTED_LANES" bash -c '
  . "$1/bin/fm-quota-axi-lib.sh"
  fm_quota_profile_fallback_reason omp opencode-go/deepseek-v4.1-flash
' _ "$ROOT")
assert_equals quota_exhausted "$reason" "the built-in provider still has predictive fallback on exhausted quota"
pass "other harnesses preserve collapsed dispatch and account models skip predictive family fallback"

# A hermes profile spends the quota of the provider its model names: a bare
# model runs on the Codex plane, while anthropic/<model> must not fall back
# because Codex is unavailable.
HERMES_CODEX_DOWN="$TMP_ROOT/hermes-codex-down.json"
printf '%s\n' '{"providers":[{"provider":"codex","state":{"status":"auth_required"}},{"provider":"claude","quotaSemantics":{"effectiveAvailability":[{"scope":"all_models","effectivePercentRemaining":80}]}}]}' > "$HERMES_CODEX_DOWN"
for hermes_case in 'gpt-5.6-sol|provider_unavailable' 'anthropic/claude-opus-5-5|'; do
  reason=$(PATH="$FAKEBIN:$BASE_PATH" QUOTA_AXI_FIXTURE="$HERMES_CODEX_DOWN" bash -c '
    . "$1/bin/fm-quota-axi-lib.sh"
    fm_quota_profile_fallback_reason hermes "$2"
  ' _ "$ROOT" "${hermes_case%%|*}")
  assert_equals "${hermes_case#*|}" "$reason" "hermes model ${hermes_case%%|*} reads its own provider's quota for predictive fallback"
done
pass "hermes predictive fallback follows the provider its model names"

# The mapping may point a lane straight at the built-in provider id, and then
# that lane, not the account with the best headroom, carries the profile.
cat > "$LANES" <<'JSON'
{
  "providers": {
    "opencode-go": {
      "default": "opencode-go",
      "acct-a": "opencode-go-a"
    }
  }
}
JSON
reset_log
write_lane_response "$RESPONSE" rule_1 0.93
FM_FAKE_OMP_CATALOG="$(cat "$LANE_CATALOG")" TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go/deepseek-v4.1-flash' --effort 'high'" "a lane mapped to the built-in provider id keeps the built-in model"
assert_contains "$out" '  candidate: omp:opencode-go/deepseek-v4.1-flash  provider=opencode-go  account=default  scope=all_models  remaining=88%  spendPriority=0.95  runway=projected_exhaustion  -> eligible' "the built-in credential's lane is ranked on its own row"
assert_contains "$out" '  candidate: omp:opencode-go-a/deepseek-v4.1-flash  provider=opencode-go  account=acct-a  scope=all_models  remaining=41%  spendPriority=0.3  runway=projected_exhaustion' "the weaker mapped lane keeps its evidence"
assert_contains "$out" '  candidate: omp:opencode-go/deepseek-v4.1-flash  provider=opencode-go  account=acct-b  -> not eligible: account lane acct-b is not in the account mapping' "a lane with no mapping stays reported"
pass "the most-headroom lane wins even when it is not the account with the best headline number, and the mapping alone decides which provider id rides the profile"

# A mapped account the snapshot does not carry is reported, never guessed.
cat > "$LANES" <<'JSON'
{
  "providers": {
    "opencode-go": {
      "acct-a": "opencode-go-a",
      "acct-gone": "opencode-go-gone"
    }
  }
}
JSON
reset_log
write_lane_response "$RESPONSE" rule_1 0.93
FM_FAKE_OMP_CATALOG="$(cat "$LANE_CATALOG")" TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
assert_contains "$out" '  candidate: omp:opencode-go-gone/deepseek-v4.1-flash  provider=opencode-go  account=acct-gone  -> not eligible: account lane acct-gone is not in the quota snapshot' "a mapped account missing from the snapshot is reported"
assert_contains "$out" "  profile: --harness 'omp' --model 'opencode-go-a/deepseek-v4.1-flash' --effort 'high'" "the remaining mapped account still resolves"
pass "a mapped account with no snapshot lane is reported and never guessed"

# A mapped family whose profile names no model cannot be expanded.
cat > "$LANES" <<'JSON'
{
  "providers": {
    "opencode-go": {
      "acct-a": "opencode-go-a"
    }
  }
}
JSON
reset_log
cp "$LANE_RULES.no-model" "$RULES"
write_lane_response "$RESPONSE" rule_1 0.93
FM_FAKE_OMP_CATALOG="$(cat "$LANE_CATALOG")" TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
assert_contains "$out" '  candidate: omp:-  provider=opencode-go  -> not eligible: account mapping for provider opencode-go needs an explicit model on the profile' "a mapped family without a model is reported"
assert_contains "$out" '  status: escalate' "an unexpandable mapped profile escalates instead of dispatching"
cp "$LANE_RULES" "$RULES"
pass "a mapped family whose profile names no model is reported and never guessed"

# A mapped provider id the harness catalog does not offer is reported, and the
# run escalates rather than dispatching a model the worker cannot load.
cat > "$LANES" <<'JSON'
{"providers":{"opencode-go":{"acct-a":"opencode-go-typo"}}}
JSON
reset_log
cp "$LANE_RULES" "$RULES"
write_lane_response "$RESPONSE" rule_1 0.93
FM_FAKE_OMP_CATALOG="$(cat "$LANE_CATALOG")" TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
assert_contains "$out" '  candidate: omp:opencode-go-typo/deepseek-v4.1-flash  provider=opencode-go  account=acct-a  -> not eligible: mapped account acct-a names provider opencode-go-typo, which does not offer deepseek-v4.1-flash' "a mapped provider id the catalog does not offer is reported"
assert_contains "$out" '  status: escalate' "an unverifiable mapped provider never yields a profile"
assert_present "$LOG/argv" "an unverifiable mapped provider still makes the model request"
pass "a mapped provider id the harness catalog does not offer is reported and never dispatched"

# An unreadable catalog leaves every mapped account unverifiable.
cat > "$LANES" <<'JSON'
{"providers":{"opencode-go":{"acct-a":"opencode-go-a"}}}
JSON
reset_log
write_lane_response "$RESPONSE" rule_1 0.93
FM_FAKE_OMP_CATALOG_FAIL=1 TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
assert_contains "$out" '  candidate: omp:opencode-go-a/deepseek-v4.1-flash  provider=opencode-go  account=acct-a  -> not eligible: the OMP catalog could not be read, so account lane acct-a is unverifiable' "an unreadable catalog is reported"
assert_contains "$out" '  status: escalate' "an unverifiable catalog escalates instead of dispatching"
pass "an unreadable harness catalog leaves mapped accounts unverifiable"

reset_log
FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_FAKE_OMP_CATALOG_HANG=1 TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$LANE_QUOTA" run code out err "$BRIEF"
expect_code 0 "$code" "a catalog timeout remains a structured outcome"
assert_contains "$out" 'the OMP catalog could not be read, so account lane acct-a is unverifiable' "the portable timeout refuses the stalled catalog"
assert_contains "$out" '  status: escalate' "a timed-out catalog cannot dispatch an account"
assert_not_contains "$out" '  profile:' "a timed-out catalog emits no profile"
pass "a stalled catalog is bounded without an external timeout executable"

# An unmapped family keeps the single collapsed lane byte for byte.
rm -f "$LANES"
reset_log
cp "$BASE_RULES" "$RULES"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$V6" run code out err "$BRIEF"
expect_code 0 "$code" "an absent mapping file exits 0"
assert_not_contains "$out" 'account=' "an absent mapping file adds no account field"
assert_absent "$LOG/omp.calls" "an absent mapping file never reads the harness catalog"
reset_log
printf '%s\n' '{"providers":{}}' > "$LANES"
write_response "$RESPONSE" rule_4 0.9
TYPESAFE_API_KEY=$KEY QUOTA_AXI_FIXTURE="$V6" run code out err "$BRIEF"
expect_code 0 "$code" "an empty mapping exits 0"
assert_not_contains "$out" 'account=' "an empty mapping adds no account field"
pass "providers with no mapping keep the single collapsed lane exactly as before"

# A malformed mapping is an actionable configuration error.
reset_log
for bad in \
  '{"providers":{"opencode-go":{"acct-a":"Opencode-Go-A"}}}|each quota provider needs a non-empty map of accountKey to provider id' \
  '{"providers":{"opencode-go":{}}}|each quota provider needs a non-empty map of accountKey to provider id' \
  '{"providers":{"OpenCode-Go":{"acct-a":"opencode-go-a"}}}|each quota provider needs a non-empty map of accountKey to provider id' \
  '{"providers":"opencode-go"}|providers must be an object' \
  '[]|top-level value must be an object' \
  '{} {}|exactly one JSON object is required' \
  '{} {"providers":{"opencode-go":{"acct-a":"opencode-go-a"}}}|exactly one JSON object is required'; do
  printf '%s\n' "${bad%%|*}" > "$LANES"
  cp "$LANE_RULES" "$RULES"
  write_lane_response "$RESPONSE" rule_1 0.93
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 2 "$code" "malformed mapping exits 2: ${bad#*|}"
  assert_contains "$err" "malformed account lane file: $LANES - ${bad#*|}" "malformed mapping is named: ${bad#*|}"
done
printf '%s\n' '{"providers":' > "$LANES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "non-JSON mapping exits 2"
assert_contains "$err" 'not JSON' "non-JSON mapping is named"
rm -f "$LANES"
pass "a malformed account mapping is an actionable configuration error"

# --- API and response failures are error outcomes, exit 0 ----------------------
reset_log
run_without_curl code out err "$BRIEF"
expect_code 0 "$code" "missing curl exits 0"
assert_contains "$out" '  status: error' "missing curl is a structured error outcome"
assert_contains "$out" '  reason: curl not installed' "missing curl is named in the TOON block"
assert_contains "$err" 'dispatch-resolve: error (curl not installed)' "missing curl is also reported on stderr"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_CURL_HTTP=429 run code out err "$BRIEF"
expect_code 0 "$code" "http 429 exits 0"
assert_contains "$out" '  status: error' "http 429 is an error outcome"
assert_contains "$out" '  reason: http 429 after' "http status is reported"
assert_contains "$err" 'dispatch-resolve: error (http 429' "error also goes to stderr"
printf '%s\n' "$KEY" > "$RESPONSE"
TYPESAFE_API_KEY=$KEY FAKE_CURL_HTTP=429 run code out err "$BRIEF"
assert_not_contains "$out" "$KEY" "HTTP error bodies never reach stdout"
assert_not_contains "$err" "$KEY" "HTTP error bodies never reach stderr"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_CURL_FAIL=1 run code out err "$BRIEF"
expect_code 0 "$code" "curl failure exits 0"
assert_contains "$out" '  reason: http 000 after' "transport failure reads as http 000"
reset_log
printf '%s\n' '{"model":"jev","answers":{}}' > "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  reason: response is not a rule Choice answer' "a malformed answer is an error outcome"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.usage = "bad"' "$RESPONSE" > "$TMP_ROOT/malformed-usage.json"
mv "$TMP_ROOT/malformed-usage.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "malformed usage is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "malformed usage cannot break text rendering silently"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq 'del(.answers.rule.probabilities.default)' "$RESPONSE" > "$TMP_ROOT/malformed-probabilities.json"
mv "$TMP_ROOT/malformed-probabilities.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "missing probability choice is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "probabilities must name every offered choice"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.answers.rule.probabilities.rule_4 = "high"' "$RESPONSE" > "$TMP_ROOT/malformed-probabilities.json"
mv "$TMP_ROOT/malformed-probabilities.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "nonnumeric probability is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "probabilities must be numeric and bounded"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.answers.rule.probabilities[] = 0' "$RESPONSE" > "$TMP_ROOT/malformed-probabilities.json"
mv "$TMP_ROOT/malformed-probabilities.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "a zero-mass probability distribution is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "probabilities must sum to approximately one"
reset_log
write_response "$RESPONSE" rule_4 2
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "out-of-range confidence is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "out-of-range confidence is a malformed answer"
reset_log
write_response "$RESPONSE" rule_4 0.9
jq '.answers.rule.type = "freeform"' "$RESPONSE" > "$TMP_ROOT/malformed-type.json"
mv "$TMP_ROOT/malformed-type.json" "$RESPONSE"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "a non-Choice answer is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "answer type must be choice"
reset_log
write_response "$RESPONSE" bogus 0.41
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "an unknown choice is an error outcome even below the confidence floor"
assert_contains "$out" '  reason: response is not a rule Choice answer' "choice must be one of the offered options"
reset_log
write_response "$RESPONSE" rule_9 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "an unknown choice is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "unknown choices are malformed responses"
write_response "$RESPONSE" rule_0 0.9
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
assert_contains "$out" '  status: error' "rule zero is an error outcome"
assert_contains "$out" '  reason: response is not a rule Choice answer' "rule zero is not an offered choice"
reset_log
TYPESAFE_API_KEY=$KEY FAKE_CURL_HTTP=500 run code out err "$BRIEF"
assert_contains "$out" '  status: error' "http 500 is a TOON error outcome"
pass "API, transport, and response failures are error outcomes with exit 0"

# --- configuration errors exit 2 and select nothing ----------------------------------
reset_log
TYPESAFE_API_KEY=$KEY run code out err
expect_code 2 "$code" "missing brief exits 2"
assert_contains "$err" 'brief file required' "missing brief is named"
rm -f "$RULES"
ln -s "$TMP_ROOT/missing-rules-target.json" "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "broken canonical rules symlink exits 2"
assert_contains "$err" "rules file not readable: $RULES" "broken rules symlink is actionable"
rm -f "$RULES"
printf '%s\n' '{"rules":[' > "$RULES"
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
expect_code 2 "$code" "non-JSON rules exits 2"
assert_contains "$err" 'not JSON' "non-JSON rules is named"
for bad in \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"approval":"firstmate"}]}|approval must be "captain" when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"select":"mystery"}]}|unknown select: mystery' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"min_confidence":"high"}]}|min_confidence must be a number from 0 through 1 when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"min_confidence":1.5}]}|min_confidence must be a number from 0 through 1 when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"floor":{"scope":"model:fable","min_percent":20}}]}|rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z' \
  '{"rules":[{"when":"x","use":{"harness":"claude"},"floor":{"scope":"model:fable","min_percent":20,"provider":"CLAUDE"}}]}|rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z' \
  '{"rules":[{"when":"x","use":{"harness":"claude","provider":""}}]}|each use profile needs harness; model, effort, prewalk_into, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude","provider":" claude"}}]}|each use profile needs harness; model, effort, prewalk_into, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude","provider":"claude\n"}}]}|each use profile needs harness; model, effort, prewalk_into, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"codex","floor":{"scope":"all_models","min_percent":20,"provider":"claude"}}}]}|each use profile needs harness; model, effort, prewalk_into, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' \
  '{"rules":[{"when":"x","use":{"harness":"agy","model":"gemini-4-neon","provider":"agy","quota_scope":""}}]}|use profile quota_scope must be a non-empty string when present' \
  '{"rules":[{"when":"x","use":{"harness":"agy","model":"gemini-4-neon","provider":"agy","quota_scope":7}}]}|use profile quota_scope must be a non-empty string when present' \
  '{"rules":[{"when":"x","use":{"harness":"claude"}}],"default":{"harness":"agy","provider":"agy","quota_scope":false}}|default profile quota_scope must be a non-empty string when present' \
  '{"rules":[{"when":"x","use":[{"harness":"codex","model":"gpt-5.5","effort":"high"},{"harness":"codex","model":"gpt-5.5","effort":"high"}]}]}|each rule use must not contain duplicate harness, model, and effort profiles' \
  '{"rules":[{"when":"x","use":{"harness":"codex"}}],"default":[{"harness":"claude","model":"opus"},{"harness":"claude","model":"opus"}]}|default must not contain duplicate harness, model, and effort profiles' \
  '{"rules":[{"when":"x","use":{"harness":"spaceship"}}]}|each use profile must name a verified harness' \
  '{"rules":[{"when":"x","use":{"harness":"grok","effort":"max"}}]}|each use profile effort must be supported by its harness' \
  '{"rules":[{"when":"x","use":{"harness":"opencode","model":"anthropic/claude-sonnet-4-5"}}]}|use profiles whose harness lacks one authoritative provider family require provider: opencode' \
  '{"rules":[{"when":"x","use":{"harness":"pi","model":"anthropic/claude-sonnet-4-5"}}]}|use profiles whose harness lacks one authoritative provider family require provider: pi' \
  '{"rules":[{"when":"x","use":{"harness":"codex"}}],"default":{"harness":"pi","model":"anthropic/claude-opus-4-8"}}|default profiles whose harness lacks one authoritative provider family require provider: pi' \
  '{"rules":[{"when":"x","use":{"harness":"hermes","model":"anthropic/claude-opus-5-5"}}]}|use profiles with a provider-qualified hermes model require provider: hermes'; do
  printf '%s\n' "${bad%%|*}" > "$RULES"
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF"
  expect_code 2 "$code" "malformed rules exit 2: ${bad#*|}"
  assert_contains "$err" "malformed rules file: $RULES - ${bad#*|}" "malformed rules are named: ${bad#*|}"
done
assert_absent "$LOG/argv" "configuration errors never reach the network"
cp "$BASE_RULES" "$RULES"
for removed in --json --rules --quota; do
  TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" "$removed"
  expect_code 2 "$code" "removed option is rejected: $removed"
  assert_contains "$err" "unknown flag $removed" "removed option has no public path: $removed"
done
TYPESAFE_API_KEY=$KEY run code out err "$BRIEF" --bogus
expect_code 2 "$code" "unknown flag exits 2"
run code out err --help
expect_code 0 "$code" "--help exits 0"
assert_contains "$out" 'Usage:' "--help prints usage"
pass "configuration errors exit 2 before any network call"

printf '# all fm-dispatch-resolve tests passed\n'
