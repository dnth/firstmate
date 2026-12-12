#!/usr/bin/env bash
# fm-dispatch-resolve.sh - resolve one concrete crewmate or scout dispatch
# profile from a task brief with typesafe.ai's System One model (Jev), opt-in.
#
# Usage:
#   fm-dispatch-resolve.sh <brief-file> [--project <name>]
#
# Opt-in gate: TYPESAFE_API_KEY non-empty in this process environment, else a
#   TYPESAFE_API_KEY= line in $FM_HOME/.env read through bin/fm-jev-lib.sh.
#   The environment wins.
#   Absent in both: one "dispatch-resolve: off" line on stderr, nothing on
#   stdout, exit 0, no network call, so firstmate dispatches exactly as today.
#   The key lives in one shell variable and reaches curl as a header read from
#   a file descriptor, never on argv; nothing logs or writes it.
#
# What it does when on with at least one rule: one POST to
#   https://api.typesafe.ai/v1/systemone with the project name and the brief's
#   `# Task` and `# Acceptance criteria` sections, tagged when it is a scout
#   brief, as state (the unmodified whole brief when it has neither section).
#   It asks ONE Choice question whose options are every rule's `when` from
#   config/crew-dispatch.json plus one fixed generic none option. Jev returns
#   the matched rule, a probability per option, and a confidence. Everything
#   after that is jq: the confidence floor (0.6 on the answer confidence, or a
#   rule's declared `min_confidence` on that rule's probability, falling to the
#   most probable other option that clears its own floor), the rule's declared
#   `approval` and `floor`, each profile's declared `provider`, `floor`,
#   `quota_scope`, and `peak_pricing`, the quota rows from ONE quota-axi --json
#   snapshot, and the ranking-weight argmax over the eligible candidates. The
#   model never sees quota, catalogs, approvals, confidence floors, `why`, or
#   `use`. With no rules, it returns a non-clear result so firstmate keeps
#   using the existing intake.
#   docs/configuration.md "Crew dispatch profiles" owns the declared fields and
#   "Typed dispatch resolution" owns this tool's operator contract.
#
# Output (stdout, TOON-style block):
#   dispatch-resolve:
#     status: clear | ambiguous | escalate | error
#     model/latency_ms/tokens, rule (when excerpt) and confidence, probabilities
#     fallback: <runner-up rule taken when the picked rule missed its own floor>
#     reason: <why the status is not clear>
#     candidate: <harness>:<model> provider=.. [account=..] scope=.. remaining=..% spendPriority=.. [offpeak=xN] runway=.. -> eligible | eligible, unranked: <reason> | not eligible: <reason>
#     profile: --harness <h> [--model <m>] [--effort <e>] [--prewalk-into <t>]     (status clear only)
#   Task record: for <data>/<id>/brief.md, where <data> is FM_DATA_OVERRIDE,
#   else $FM_HOME/data, every run first removes
#   <data>/<id>/dispatch-resolution.json, then every outcome except exit 2
#   (including off) writes {"task", "status", "profile", "selection"} there.
#   status is clear, ambiguous, escalate, error, or off. On clear, profile holds
#   the bound launch axes harness, model, effort, and prewalk_into (each null
#   when unset) exactly as the profile line prints them, and selection is the
#   chosen candidate's evidence object verbatim: the declared profile (with its
#   provider, floor, quota_scope, peak_pricing, and account fields) plus the
#   provider, account, scope, pct, spendPriority, weight, adjustment (the
#   offpeak multiplier), runway, and bounds it ranked on. Both are null
#   otherwise. fm-spawn.sh binds the launch to profile and records selection.
#   clear     -> pass the profile line to fm-spawn.sh, or a reason to override as --dispatch-override <reason>
#   ambiguous -> confidence below the floor and no runner-up taken; decide as today
#   escalate  -> the rule requires captain approval, no candidate is rankable, or a genuine tie
#   error     -> API, network, response, or quota-axi failure; decide as today
#   Every outcome exits 0 so an intake is never blocked by this tool.
#   Exit 2 only for a usage or configuration error (unreadable brief, an
#   existing unreadable rules or account-lane file, malformed configuration,
#   or missing jq), which is
#   actionable, never selected around.
#
# Peak pricing: docs/configuration.md "Crew dispatch profiles" owns the optional
#   `peak_pricing` schema for declared UTC peak windows and their multiplier.
#   The resolver reads the UTC clock once per run and, for a declared candidate
#   outside every declared window - including days absent from its weekdays -
#   multiplies that candidate's ranking weight by `multiplier` before the argmax.
#   Inside a declared window it uses the unadjusted weight, so peak ranks and
#   prints exactly as a run with no declaration.
#   The ranking weight is exp(spendPriority): the positive, order-preserving
#   recoding of quota-axi's signed pace scalar, so a multiplier above 1 always
#   boosts the candidate instead of deepening a negative deficit. An adjusted
#   candidate line carries `offpeak=x<multiplier>`.
#   The adjustment never changes eligibility, floors, exhausted-runway
#   refusals, or approvals, which all read the same unadjusted evidence as an
#   undeclared run. Equal adjusted ranking weights still escalate as a genuine
#   tie. A malformed `peak_pricing` is an actionable configuration error (exit 2).
#   Tests pin the clock with FM_DISPATCH_CLOCK_UTC=YYYY-MM-DDTHH:MM:SSZ; the
#   override is test-only, malformed values exit 2, and unset means the system
#   UTC clock.
#
# Quota scopes: see `quota_scope` in docs/configuration.md "Crew dispatch profiles".
#
# Quota snapshot versions: quota-axi --json schemaVersion 5 and 6 are accepted
#   (fm_quota_json_valid owns the check); any other version is refused as an
#   invalid snapshot. Schema 6 is what quota-axi emits when output is
#   account-expanded (any provider row carries accountKey), otherwise it emits
#   5. The window and effectiveAvailability shape is identical; the difference
#   is that one provider may appear once per account lane. Schema 5 requires
#   unique providers; schema 6 requires non-empty accountKey strings and unique
#   (provider, accountKey) pairs. The shared readers use one lane per provider:
#   "default" if present, else the lane with the most headroom (the minimum
#   numeric effectivePercentRemaining across its windows, or -1 if unknown),
#   breaking ties by accountKey. Source: https://github.com/kunchenguid/quota-axi
#   (src/advice.ts).
#
# Account lanes: config/quota-account-lanes.json in the effective CONFIG dir is
#   an optional private mapping from a quota provider family to the concrete
#   provider ids that spend each of that family's accounts, shaped
#   {"providers": {"<quota provider>": {"<accountKey>": "<provider id>"}}}.
#   The file must contain exactly one JSON object; providers may be absent or
#   empty, but each mapped family needs a non-empty account map. Family names,
#   account keys, and provider ids must match ^[a-z0-9]+(-[a-z0-9]+)*\z.
#   Only harness omp uses these OMP provider ids; other harnesses keep their
#   declared model and single collapsed lane, with no account field.
#   When an OMP profile's provider family is mapped there, the tool expands that one
#   profile into one candidate per mapped account, reads each candidate's
#   evidence from that account's own lane row, and names the account on the
#   candidate line. A clear result then carries the chosen account in the
#   profile model as "<provider id>/<bare model>", so fm-spawn launches that
#   worker on the credential for that account. A family with no mapping, and a
#   profile whose family is unmapped, keep the single collapsed-lane behavior
#   above byte for byte, so single-lane providers are unchanged. Nothing here is
#   guessed: a mapped account that the snapshot does not carry, a snapshot lane
#   the mapping does not name, a mapped family whose profile names no model, a
#   malformed mapping, and a mapped provider id that the harness's own model
#   catalog does not offer that model are each reported on their own candidate
#   line or as an actionable configuration error. The catalog is read once, with
#   a bounded timeout, only when a mapping exists and only for harness omp; an
#   unreadable catalog, and a missing omp executable, leave mapped accounts
#   unverifiable, and a run with no mapping never reads it at all.
#   Expansion uses only the declared mapping, never a provider-name prefix.
#   The file names providers, never credentials,
#   so it holds no secret; the operator contract lives in docs/configuration.md
#   "Typed dispatch resolution", together with the OMP provider entries the ids
#   refer to.
#
# Environment:
#   TYPESAFE_API_KEY is the only resolver-specific credential setting.
#   FM_DISPATCH_CLOCK_UTC is the test-only UTC clock override described under
#   "Peak pricing".
#
# Authority: this tool never replaces firstmate's judgment, quota-array-dispatch,
#   the captain-approval gate, or fm-spawn.sh validation; it publishes one
#   inspectable answer plus every candidate's evidence, in code.
set -u

unset _FM_JEV_KEY TYPESAFE_API_KEY_PRIVATE
_FM_JEV_KEY=${TYPESAFE_API_KEY:-}
unset TYPESAFE_API_KEY

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-jev-lib.sh
. "$SCRIPT_DIR/fm-jev-lib.sh"
fm_jev_load_key

# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-brief-heading-lib.sh
. "$SCRIPT_DIR/fm-brief-heading-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

CONFIDENCE_FLOOR=0.6
# The endpoint, model, and timeout are owned by bin/fm-jev-lib.sh.
TS_MODEL=$FM_JEV_MODEL
DEFAULT_WHEN="No listed rule applies to this task."

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
# record_task <status> [<profile json>] [<selection json>]: the task record the
# header describes; a no-op for a brief outside <data>/<id>/brief.md.
record_task() {
  [ -n "$TASK_RECORD" ] || return 0
  if ! { jq -cn --arg task "$TASK_ID" --arg status "$1" --argjson profile "${2:-null}" --argjson selection "${3:-null}" \
      '{task: $task, status: $status, profile: $profile, selection: $selection}' > "$TASK_RECORD.tmp.$$" \
      && mv -f -- "$TASK_RECORD.tmp.$$" "$TASK_RECORD"; } 2>/dev/null; then
    rm -f -- "$TASK_RECORD.tmp.$$"
    echo "dispatch-resolve: could not write $TASK_RECORD" >&2
    return 1
  fi
}
no_rules() {
  record_task escalate || true
  printf 'dispatch-resolve:\n  status: escalate\n  reason: no rules to match\n'
  exit 0
}
usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

BRIEF='' PROJECT='' RULES_PATH="$CONFIG/crew-dispatch.json" RULES=''
while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || die "--project needs a value"; PROJECT=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$BRIEF" ] || die "one brief file only"; BRIEF=$1; shift ;;
  esac
done

# ---- task record location --------------------------------------------------------
# Matched against the same data directory fm-brief.sh and fm-spawn.sh use, so a
# FM_DATA_OVERRIDE home records where fm-spawn.sh reads.
TASK_ID='' TASK_RECORD=''
task_dir=$(CDPATH='' cd -- "$(dirname -- "${BRIEF:-.}")" 2>/dev/null && pwd -P) || task_dir=''
data_dir=$(CDPATH='' cd -- "${FM_DATA_OVERRIDE:-$FM_HOME/data}" 2>/dev/null && pwd -P) || data_dir=''
if [ "$(basename -- "${BRIEF:-.}")" = brief.md ] && [ -n "$task_dir" ] && [ -n "$data_dir" ] \
  && [ "$(dirname -- "$task_dir")" = "$data_dir" ]; then
  TASK_ID=$(basename -- "$task_dir")
  TASK_RECORD="$task_dir/dispatch-resolution.json"
  if [ -e "$TASK_RECORD" ] || [ -L "$TASK_RECORD" ]; then
    rm -f -- "$TASK_RECORD" || die "could not clear the previous dispatch resolution: $TASK_RECORD"
  fi
fi

# ---- opt-in gate ---------------------------------------------------------------
if ! fm_jev_available; then
  echo "dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and $FM_HOME/.env)" >&2
  record_task off || true
  exit 0
fi

# ---- inputs --------------------------------------------------------------------
[ -n "$BRIEF" ] || die "brief file required (see --help)"
[ -r "$BRIEF" ] || die "brief file not readable: $BRIEF"
[ -e "$RULES_PATH" ] || [ -L "$RULES_PATH" ] || no_rules
[ -r "$RULES_PATH" ] || die "rules file not readable: $RULES_PATH"
command -v jq >/dev/null 2>&1 || die "jq required"
RULES=$(mktemp) || die "mktemp failed"
LANES=$(mktemp) || { rm -f "$RULES"; die "mktemp failed"; }
CATALOG=$(mktemp) || { rm -f "$RULES" "$LANES"; die "mktemp failed"; }
trap 'rm -f "$RULES" "$LANES" "$CATALOG"' EXIT
printf '[]\n' > "$CATALOG" || die "could not create catalog snapshot"
cp "$RULES_PATH" "$RULES" || die "could not snapshot rules file: $RULES_PATH"
chmod 400 "$RULES" || die "could not protect rules snapshot"
# Optional private account-lane mapping; absent means every provider keeps the
# single collapsed-lane behavior the header describes.
LANES_PATH="$CONFIG/quota-account-lanes.json"
printf '{}\n' > "$LANES" || die "could not create account lane snapshot"
if [ -e "$LANES_PATH" ] || [ -L "$LANES_PATH" ]; then
  [ -r "$LANES_PATH" ] || die "account lane file not readable: $LANES_PATH"
  cp "$LANES_PATH" "$LANES" || die "could not snapshot account lane file: $LANES_PATH"
  chmod 400 "$LANES" || die "could not protect account lane snapshot"
  lanes_err=$(jq -rs --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" '
    def provider_id($p): ($p | type) == "string" and ($p | test($provider_re));
    def lanes_bad($v):
      ($v | type) != "object" or
      ($v | length) == 0 or
      any($v | to_entries[]; (provider_id(.key) | not) or (provider_id(.value) | not));
    def top_bad:
      any((.providers // {}) | to_entries[];
        (provider_id(.key) | not) or (lanes_bad(.value)));
    if length != 1 then "exactly one JSON object is required"
    else .[0] |
    if type != "object" then "top-level value must be an object"
    elif has("providers") and (.providers | type) != "object" then "providers must be an object"
    elif top_bad then "each quota provider needs a non-empty map of accountKey to provider id, and every id must match ^[a-z0-9]+(-[a-z0-9]+)*\\z"
    else empty end end
  ' "$LANES" 2>/dev/null) || die "malformed account lane file: $LANES_PATH (not JSON)"
  [ -z "$lanes_err" ] || die "malformed account lane file: $LANES_PATH - $lanes_err"
fi

VERIFIED_HARNESSES=$(fm_dispatch_harnesses | jq -Rsc 'split("\n") | map(select(length > 0))')

# The fields this tool consumes must be well formed; bootstrap owns the wider
# schema diagnostic, but an intake never selects around a malformed file.
# effort_ok mirrors the crew_dispatch_validate table in bin/fm-bootstrap.sh;
# prewalk_into follows the same omp-only rule bootstrap enforces.
rules_err=$(jq -r --argjson verified_harnesses "$VERIFIED_HARNESSES" --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" '
  def verified($h): $verified_harnesses | index($h);
  def provider_id($p): ($p | type) == "string" and ($p | test($provider_re));
  def effort_ok($h; $e):
    if $e == null then true
    elif ($e | type) != "string" then false
    elif $h == "claude" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "codex" then (["low","medium","high","xhigh"] | index($e)) != null
    elif $h == "grok" then (["low","medium","high"] | index($e)) != null
    elif $h == "pi" or $h == "pi-signed" or $h == "omp" or $h == "hermes" or $h == "devin" or $h == "agy" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "opencode" or $h == "kimi" then false
    else true end;
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def floor_bad($f; $need_provider):
    ($f | type) != "object"
    or (($f.scope | type) != "string") or (($f.scope | length) == 0)
    or (($f.min_percent | type) != "number") or ($f.min_percent < 0) or ($f.min_percent > 100)
    or (if $need_provider
        then (provider_id($f.provider) | not)
        else ($f | has("provider"))
        end);
  def clock_ok($t): ($t | type) == "string" and ($t | test("^([01][0-9]|2[0-3]):[0-5][0-9]\\z"));
  def weekday_ok($d): ($d | type) == "string" and (["mon","tue","wed","thu","fri","sat","sun"] | index($d)) != null;
  def pricing_window_bad($w):
    ($w | type) != "object"
    or (($w.weekdays | type) != "array") or (($w.weekdays | length) == 0)
    or any($w.weekdays[]; weekday_ok(.) | not)
    or (clock_ok($w.start) | not) or (clock_ok($w.end) | not)
    or ($w.start >= $w.end);
  def pricing_problem($p):
    if ($p | type) != "object" then "profile peak_pricing must be an object"
    elif (($p.multiplier | type) != "number") or ($p.multiplier <= 1) then "profile peak_pricing.multiplier must be a number above 1"
    elif (($p.windows | type) != "array") or (($p.windows | length) == 0) then "profile peak_pricing.windows must be a non-empty array"
    elif any($p.windows[]; pricing_window_bad(.)) then "each profile peak_pricing window needs weekdays from mon,tue,wed,thu,fri,sat,sun and an HH:MM start before its end"
    else empty end;
  def pricing_problems($items):
    [$items[] | select(has("peak_pricing")) | pricing_problem(.peak_pricing)] | first // null;
  def profile_bad($p):
    ($p | type) != "object"
    or (($p.harness | type) != "string") or (($p.harness | length) == 0)
    or ($p | has("model") and ((.model | type) != "string" or (.model | length) == 0))
    or ($p | has("effort") and ((.effort | type) != "string" or (.effort | length) == 0))
    or ($p | has("prewalk_into") and ((.prewalk_into | type) != "string" or (.prewalk_into | length) == 0))
    or ($p | has("provider") and (provider_id(.provider) | not))
    or ($p | has("floor") and floor_bad(.floor; false));
  def duplicate_profiles($items):
    ($items | map([.harness, (.model // null), (.effort // null)] | @json)) as $keys
    | ($keys | length) != ($keys | unique | length);
  if type != "object" then "top-level value must be an object"
  elif has("rules") and (.rules | type) != "array" then "rules must be an array"
  elif any((.rules // [])[]; type != "object") then "each rule must be an object"
  elif any((.rules // [])[]; (.when | type) != "string" or (.when | length) == 0) then "each rule needs non-empty when"
  elif any((.rules // [])[]; (profiles(.use) | length) == 0) then "each rule needs at least one use profile"
  elif any((.rules // [])[]; has("approval") and .approval != "captain") then "approval must be \"captain\" when present"
  elif any((.rules // [])[]; has("min_confidence") and ((.min_confidence | type) != "number" or .min_confidence < 0 or .min_confidence > 1)) then "min_confidence must be a number from 0 through 1 when present"
  elif any((.rules // [])[]; has("select") and ((.select | type) != "string" or (.select | length) == 0)) then "select must be a non-empty string"
  elif any((.rules // [])[]; has("select") and .select != "quota-balanced") then
    "unknown select: " + ([.rules[] | select(has("select") and .select != "quota-balanced") | .select] | unique | join(", "))
  elif any((.rules // [])[]; has("floor") and floor_bad(.floor; true)) then "rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\\z"
  elif pricing_problems([(.rules // [])[] | profiles(.use)[]]) != null then pricing_problems([(.rules // [])[] | profiles(.use)[]])
  elif any((.rules // [])[] | profiles(.use)[]; has("quota_scope") and ((.quota_scope | type) != "string" or (.quota_scope | length) == 0)) then "use profile quota_scope must be a non-empty string when present"
  elif any((.rules // [])[] | profiles(.use)[]; profile_bad(.)) then "each use profile needs harness; model, effort, prewalk_into, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif any((.rules // [])[]; duplicate_profiles(profiles(.use))) then "each rule use must not contain duplicate harness, model, and effort profiles"
  elif any((.rules // [])[] | profiles(.use)[]; (.prewalk_into != null and .harness != "omp")) then "prewalk_into requires harness=omp"
  elif any((.rules // [])[] | profiles(.use)[]; (verified(.harness) | not)) then "each use profile must name a verified harness"
  elif any((.rules // [])[] | profiles(.use)[]; (effort_ok(.harness; .effort) | not)) then "each use profile effort must be supported by its harness"
  elif has("default") and (profiles(.default) | length) == 0 then "default must be a profile object or non-empty profile array"
  elif has("default") and pricing_problems(profiles(.default)) != null then pricing_problems(profiles(.default))
  elif has("default") and any(profiles(.default)[]; has("quota_scope") and ((.quota_scope | type) != "string" or (.quota_scope | length) == 0)) then "default profile quota_scope must be a non-empty string when present"
  elif has("default") and any(profiles(.default)[]; profile_bad(.)) then "each default profile needs harness; model, effort, prewalk_into, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif has("default") and duplicate_profiles(profiles(.default)) then "default must not contain duplicate harness, model, and effort profiles"
  elif has("default") and any(profiles(.default)[]; (.prewalk_into != null and .harness != "omp")) then "prewalk_into requires harness=omp"
  elif has("default") and any(profiles(.default)[]; (verified(.harness) | not)) then "each default profile must name a verified harness"
  elif has("default") and any(profiles(.default)[]; (effort_ok(.harness; .effort) | not)) then "each default profile effort must be supported by its harness"
  else empty end
' "$RULES" 2>/dev/null) || die "malformed rules file: $RULES_PATH (not JSON)"
[ -z "$rules_err" ] || die "malformed rules file: $RULES_PATH - $rules_err"

missing_provider=$(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def qualified: if ((.model // "") | tostring | contains("/")) then "qualified" else "bare" end;
  ((.rules // [])[] | profiles(.use)[] | select(has("provider") | not) | "use\t\(.harness)\t\(qualified)"),
  (profiles(.default // null)[] | select(has("provider") | not) | "default\t\(.harness)\t\(qualified)")
' "$RULES" | while IFS=$'\t' read -r location harness model_shape; do
  if ! fm_quota_single_provider_for_harness "$harness" >/dev/null; then
    printf '%s\t%s\tmulti\n' "$location" "$harness"
    break
  fi
  # A provider-qualified hermes model leaves its single Codex quota family.
  if [ "$harness" = hermes ] && [ "$model_shape" = qualified ]; then
    printf '%s\t%s\tqualified\n' "$location" "$harness"
    break
  fi
done)
if [ -n "$missing_provider" ]; then
  IFS=$'\t' read -r location harness reason <<< "$missing_provider"
  if [ "$reason" = qualified ]; then
    die "malformed rules file: $RULES_PATH - $location profiles with a provider-qualified hermes model require provider: $harness"
  fi
  die "malformed rules file: $RULES_PATH - $location profiles whose harness lacks one authoritative provider family require provider: $harness"
fi

# ---- harness -> provider map, from the single owner in fm-quota-axi-lib.sh -----
PMAP='{}'
while IFS= read -r h; do
  [ -n "$h" ] || continue
  p=$(fm_quota_single_provider_for_harness "$h" 2>/dev/null) || p=''
  PMAP=$(jq -c --arg h "$h" --arg p "$p" '. + {($h): (if $p == "" then null else $p end)}' <<<"$PMAP")
done < <(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ([((.rules // [])[]) | profiles(.use)[]] + profiles(.default // null))
  | map(.harness) | unique | .[]' "$RULES")

RULE_COUNT=$(jq -r '(.rules // []) | length' "$RULES")

emit_error() {
  local reason=$1
  record_task error || true
  echo "dispatch-resolve: error ($reason)" >&2
  printf 'dispatch-resolve:\n  status: error\n  reason: %s\n' "$reason"
  exit 0
}

if [ "$RULE_COUNT" -eq 0 ]; then
  no_rules
fi

# ---- one UTC clock read for peak pricing --------------------------------------
# The clock is read once, here, and every declared window is evaluated against
# this single weekday and HH:MM. FM_DISPATCH_CLOCK_UTC pins it for tests.
UTC_DOW='' UTC_HHMM=''
if [ -n "${FM_DISPATCH_CLOCK_UTC:-}" ]; then
  case "$FM_DISPATCH_CLOCK_UTC" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ;;
    *) die "FM_DISPATCH_CLOCK_UTC must be YYYY-MM-DDTHH:MM:SSZ (UTC): $FM_DISPATCH_CLOCK_UTC" ;;
  esac
  UTC_CLOCK=$(date -u -d "$FM_DISPATCH_CLOCK_UTC" '+%u %H:%M' 2>/dev/null \
    || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$FM_DISPATCH_CLOCK_UTC" '+%u %H:%M' 2>/dev/null) \
    || die "FM_DISPATCH_CLOCK_UTC is not a valid UTC instant: $FM_DISPATCH_CLOCK_UTC"
else
  UTC_CLOCK=$(date -u '+%u %H:%M') || die "could not read the UTC clock"
fi
read -r UTC_DOW UTC_HHMM <<< "$UTC_CLOCK"

RESP_FILE=$(mktemp) || die "mktemp failed"
QUOTA=$(mktemp) || { rm -f "$RESP_FILE"; die "mktemp failed"; }
TASK_TEXT=$(mktemp) || { rm -f "$RESP_FILE" "$QUOTA"; die "mktemp failed"; }
trap 'rm -f "$RULES" "$LANES" "$CATALOG" "$RESP_FILE" "$QUOTA" "$TASK_TEXT"' EXIT

# Send Jev only the task-describing sections bin/fm-brief.sh scaffolds - the
# `# Task` body and, on ship briefs, the `# Acceptance criteria` - plus a scout
# tag from the scout contract line; the rest of a scaffolded brief is standard
# boilerplate whose safety language reads as high stakes on every task.
# A brief with neither section goes whole. When extracting sections, ship
# delivery mode is deliberately not sent: upstream live runs showed it pushing
# routine ship briefs to the top tier (docs/verification/dispatch-resolve.md).
brief_kind() {
  if grep -qxF 'This is a SCOUT task: the deliverable is a written report, not a PR.' "$BRIEF"; then
    printf 'Brief kind: scout (report only)\n\n'
  fi
}
task_sections() {
  local heading
  for heading in '# Task' '# Acceptance criteria'; do
    fm_brief_heading_present "$BRIEF" "$heading" || continue
    printf '%s\n%s\n\n' "$heading" "$(fm_brief_heading_body "$BRIEF" "$heading")"
  done
}
SECTIONS=$(task_sections)
if [ -n "$SECTIONS" ]; then
  { brief_kind; printf '%s\n' "$SECTIONS"; } > "$TASK_TEXT" || die "could not read brief: $BRIEF"
else
  cp "$BRIEF" "$TASK_TEXT" || die "could not read brief: $BRIEF"
fi
LAT_MS=null
command -v curl >/dev/null 2>&1 || emit_error "curl not installed"
  REQUEST=$(jq -n --rawfile brief "$TASK_TEXT" --arg project "$PROJECT" --arg model "$TS_MODEL" \
    --arg none_criterion "$DEFAULT_WHEN" --slurpfile rules "$RULES" '
    ($rules[0]) as $cfg |
    ($cfg.rules | to_entries | map({key: ("rule_" + ((.key + 1) | tostring)), value: .value.when}) | from_entries) as $criteria |
    {
      model: $model,
      state: {task: {project: $project, brief: $brief}},
      questions: {
        rule: {
          type: "choice",
          instructions: "Which ONE dispatch rule best fits `task` (read `task.brief` and `task.project`)? Each option is the rule'"'"'s own matching condition; pick `default` when no rule'"'"'s condition is met, including when a rule'"'"'s own exemption text excludes this task.",
          criteria: ($criteria + {default: $none_criterion})
        }
      }
    }')
  read -r HTTP LAT_MS <<< "$(fm_jev_post "$RESP_FILE" <<< "$REQUEST")"
  [ "$HTTP" = 200 ] || emit_error "http $HTTP after ${LAT_MS} ms"
jq -e --slurpfile rules "$RULES" '
    (($rules[0].rules | to_entries | map("rule_" + ((.key + 1) | tostring))) + ["default"] | sort) as $choices |
    .answers.rule.type == "choice" and
    (.answers.rule.choice | type) == "string" and
    ((.answers.rule.choice) as $choice | ($choices | index($choice)) != null) and
    (.answers.rule.confidence | type) == "number" and
    .answers.rule.confidence >= 0 and .answers.rule.confidence <= 1 and
    (.answers.rule.probabilities | type) == "object" and
    ((.answers.rule.probabilities | keys | sort) == $choices) and
    all(.answers.rule.probabilities[]; type == "number" and . >= 0 and . <= 1) and
    ((.answers.rule.probabilities | [.[]] | add) as $total | $total >= 0.99 and $total <= 1.01) and
    ((has("usage") | not) or
      ((.usage | type) == "object" and
       (.usage.input_tokens | type) == "number" and
       (.usage.output_tokens | type) == "number"))' \
  "$RESP_FILE" >/dev/null 2>&1 || emit_error "response is not a rule Choice answer"

# ---- quota evidence: one quota-axi --json snapshot -----------------------------
command -v quota-axi >/dev/null 2>&1 || emit_error "quota-axi not installed"
quota-axi --json > "$QUOTA" 2>/dev/null || emit_error "quota-axi --json failed"
fm_quota_json_valid < "$QUOTA" || emit_error "quota-axi --json returned an invalid snapshot"

# ---- account lane providers: the mapped ids must really exist -------------------
# A mapped account is dispatchable only when the provider id the mapping names
# really offers that model, so the mapped candidates are checked against the
# harness's own catalog. No mapping means no read at all, so the no-mapping path
# is byte-identical, and an unreadable catalog leaves mapped candidates
# unverifiable and reported rather than selected.
CATALOG_OK=false
if jq -e --slurpfile rules "$RULES" '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  (.providers // {}) as $mapped |
  any(((($rules[0].rules // [])[] | profiles(.use)[]), profiles($rules[0].default // null)[]) | select(.harness == "omp");
      $mapped[.provider] != null)
' "$LANES" >/dev/null 2>&1 && command -v omp >/dev/null 2>&1; then
  if catalog_raw=$(fm_run_timed 30 omp models --json 2>/dev/null) &&
     printf '%s' "$catalog_raw" | jq -e '.models | type == "array"' >/dev/null 2>&1; then
    if printf '%s' "$catalog_raw" |
      jq -c '[.models[]? | select((.provider | type) == "string" and (.id | type) == "string") |
              {provider, id, selector: (.selector // ((.provider) + "/" + (.id)))}]' > "$CATALOG"; then
      CATALOG_OK=true
    fi
  fi
fi

# ---- resolution: declared gates + quota evidence + argmax, all in jq ------------
RESULT=$(jq -n --arg floor "$CONFIDENCE_FLOOR" --argjson lat "$LAT_MS" --arg none_criterion "$DEFAULT_WHEN" --argjson pmap "$PMAP" \
  --argjson catalog_ok "$CATALOG_OK" --argjson dow "$UTC_DOW" --arg hhmm "$UTC_HHMM" \
  --slurpfile resp "$RESP_FILE" --slurpfile rules "$RULES" --slurpfile quota "$QUOTA" --slurpfile lanes "$LANES" --slurpfile catalog "$CATALOG" "$FM_QUOTA_LANES_JQ"'
  ($resp[0]) as $r | ($rules[0]) as $cfg | ($quota[0] | collapse_lanes) as $q | ($r.answers.rule) as $a |
  ($quota[0].providers // []) as $rawl | ($lanes[0].providers // {}) as $lmap | ($catalog[0]) as $cat |
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def day_name($n): ["mon","tue","wed","thu","fri","sat","sun"][$n - 1];
  # Peak pricing adjusts only the ranking weight: outside every declared window
  # (including days absent from their weekdays) the weight exp(spendPriority)
  # is multiplied by the declared cost multiplier; inside a window it is not.
  # exp is order-preserving with the signed scalar, so the multiplier boosts
  # rather than deepening a negative deficit, and eligibility never changes.
  def in_peak_window($pp):
    any($pp.windows[]; ((.weekdays | index(day_name($dow))) != null)
      and ($hhmm >= .start) and ($hhmm < .end));
  def rank_weight($sp; $pp):
    if $pp != null and (in_peak_window($pp) | not)
    then {weight: (($sp | exp) * $pp.multiplier), adjustment: "offpeak=x\($pp.multiplier)"}
    else {weight: ($sp | exp)} end;
  def prov($p): ([$q.providers[] | select(.provider == $p)] | first) // null;
  def bare($m): ($m | split("/") | last);
  def provider_of($c): ($c.provider // $pmap[$c.harness] // null);
  # Account lanes: the mapping names the provider ids that spend each account of
  # a quota provider family. An unmapped family, and a candidate without an
  # account, read exactly the single collapsed lane the header describes.
  def lane_map($p): ($lmap[$p] // null);
  def lane_keys($c):
    if $c.harness == "omp" then (lane_map(provider_of($c)) | if type == "object" then keys else [] end)
    else [] end;
  # A mapped account is dispatchable only when the provider id it names really
  # offers that model in the harness catalog; the catalog is only read when a
  # mapping exists, and an unreadable catalog leaves the lane unverifiable.
  def catalog_offers($pid; $m):
    any($cat[]; .provider == $pid and (.id == $m or .selector == ($pid + "/" + $m)));
  def lane_unverifiable($c):
    if ($c.account // null) == null then null
    elif ($catalog_ok | not) then "the OMP catalog could not be read, so account lane \($c.account) is unverifiable"
    elif (catalog_offers($c.accountProvider; bare($c.model // "")) | not)
      then "mapped account \($c.account) names provider \($c.accountProvider), which does not offer \(bare($c.model // ""))"
    else null end;
  def row_of($c):
    (provider_of($c)) as $p |
    if $c.account != null then
      ([$rawl[] | select(.provider == $p and (.accountKey // "") == $c.account)] | first) // null
    else prov($p) end;
  def rows_of($c): (row_of($c) | .quotaSemantics.effectiveAvailability // []);
  def measured_row($row):
    ($row != null and (["known", "partial"] | index($row.quotaSemantics.status)) != null);
  def applicable($c):
    (bare($c.model // "")) as $bare |
    ($c.quota_scope // "") as $declared |
    [rows_of($c)[] | select(
      .scope == "all_models" or .scope == "all_products" or
      (($c.model // "") != "" and (.scope == ("model:" + $bare) or .scope == ("product:" + $bare))) or
      ($declared != "" and .scope == $declared)
    )];
  def floor_state($f; $c):
    if $f == null then "none"
    else (row_of($c)) as $row
      | if $row == null or (measured_row($row) | not) then "unknown"
        else [$row.quotaSemantics.effectiveAvailability[] | select(.scope == $f.scope)] as $matches
          | if ($matches | length) == 0 or any($matches[]; .status != "known") then "unknown"
            elif any($matches[]; .effectivePercentRemaining < $f.min_percent) then "below"
            else "ok"
            end
        end
    end;
  def expand_accounts($c):
    (provider_of($c)) as $p |
    (lane_keys($c)) as $keys |
    if ($keys | length) == 0 then [$c]
    elif ($c.model // "") == "" then
      [$c + {laneError: "account mapping for provider \($p) needs an explicit model on the profile"}]
    else
      [$keys[] as $acct | $c + {
        model: ((lane_map($p)[$acct]) + "/" + (bare($c.model))),
        account: $acct,
        accountProvider: lane_map($p)[$acct] }]
    end;
  def unmapped_candidates($c):
    (provider_of($c)) as $p |
    (lane_keys($c)) as $keys |
    if ($keys | length) == 0 then []
    else
      ([$rawl[] | select(.provider == $p) | (.accountKey // "default")] - $keys | unique) as $extra |
      [$extra[] | {profile: $c, provider: $p, account: ., eligible: false,
                   reason: "account lane \(.) is not in the account mapping"}]
    end;
  def evidence($rows):
    $rows | map({scope, status, pct: (.effectivePercentRemaining // null), runway: (.runway.status // null), spendPriority: (.selection.spendPriority // null)});
  def evaluate($c):
    (provider_of($c)) as $p |
    (row_of($c)) as $row |
    if $c.laneError then {profile: $c, provider: $p, account: ($c.account // null), eligible: false, reason: $c.laneError}
    elif $p == null then {profile: $c, eligible: false, reason: "no provider family for harness \($c.harness); declare provider on the profile"}
    elif $row == null and $c.account != null then {profile: $c, provider: $p, account: $c.account, eligible: false, reason: "account lane \($c.account) is not in the quota snapshot"}
    elif lane_unverifiable($c) != null then {profile: $c, provider: $p, account: $c.account, eligible: false, reason: lane_unverifiable($c)}
    elif $row == null then {profile: $c, provider: $p, eligible: true, unranked: true, reason: "provider \($p) not in the quota snapshot"}
    else
      (applicable($c)) as $rows |
      (evidence($rows)) as $bounds |
      (floor_state($c.floor; $c)) as $profile_floor_state |
      if any($rows[]; (.runway.status // "") == "exhausted_now") then
        ($rows | map(select((.runway.status // "") == "exhausted_now")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: ($bad.effectivePercentRemaining // null), runway: $bad.runway.status, eligible: false, reason: "runway exhausted_now at \($bad.scope)"}
      elif any($rows[]; .status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0) then
        ($rows | map(select(.status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0)) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: false, reason: "0% remaining at \($bad.scope)"}
      elif $profile_floor_state == "below" then
        ([rows_of($c)[] | select(
          .scope == $c.floor.scope and
          .effectivePercentRemaining < $c.floor.min_percent
        )] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($floor_row.scope // $c.floor.scope), pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: false, reason: "profile floor \($c.floor.scope) below \($c.floor.min_percent)%"}
      elif (measured_row($row) | not) then
        ($rows | first) as $first_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($first_row.scope // null), pct: ($first_row.effectivePercentRemaining // null), runway: ($first_row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "provider \($p) unmeasured (\($row.quotaSemantics.status))"}
      elif ($rows | length) == 0 then
        {profile: $c, provider: $p, bounds: $bounds, eligible: true, unranked: true, unknown: true, reason: "no applicable quota row for provider \($p)"}
      elif $profile_floor_state == "unknown" then
        ([rows_of($c)[] | select(.scope == $c.floor.scope)] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: $c.floor.scope, pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "profile floor \($c.floor.scope) is unverifiable: not rankable"}
      elif any($rows[]; .status != "known") then
        ($rows | map(select(.status != "known")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, eligible: true, unranked: true, unknown: true, reason: "quota row \($bad.scope) unknown: not rankable"}
      elif any($rows[]; (.selection.spendPriority | type) != "number") then
        ($rows | map(select((.selection.spendPriority | type) != "number")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: true, unranked: true, reason: "spendPriority missing or non-numeric at \($bad.scope): not rankable"}
      else
        ($rows | min_by(.selection.spendPriority)) as $limiting |
        ($limiting.selection.spendPriority) as $sp |
        (rank_weight($sp; ($c.peak_pricing // null))) as $rank |
        {profile: $c, provider: $p, bounds: $bounds, scope: $limiting.scope, pct: $limiting.effectivePercentRemaining,
         spendPriority: $sp, weight: $rank.weight, adjustment: ($rank.adjustment // null),
         runway: $limiting.runway.status, eligible: true, reason: "ok"}
      end
    end
    | if ($c.account // null) != null then . + {account: $c.account} else . end;
  def candidates($list): ($list | map(expand_accounts(.)) | flatten | map(evaluate(.)))
    + ($list | map(unmapped_candidates(.)) | flatten);
  def rule_at($c):
    if $c == "default" then null
    elif ($c | test("^rule_[1-9][0-9]*$")) then
      ($c | ltrimstr("rule_") | tonumber) as $n |
      if $n <= (($cfg.rules // []) | length) then $cfg.rules[$n - 1] else null end
    else null end;
  def declared_confidence($c): rule_at($c) as $x | $x != null and ($x | has("min_confidence"));
  def confidence_floor($c): if declared_confidence($c) then rule_at($c).min_confidence else ($floor | tonumber) end;
  def canonical_number:
    tonumber | tostring | capture("^(?<mantissa>[^eE]+)(?<exponent>[eE].*)?$") |
    (.mantissa | if contains(".") then sub("0+$"; "") | sub("\\.$"; "") else . end) + (.exponent // "" | ascii_downcase);
  ($a.choice) as $picked |
  (confidence_floor($picked)) as $picked_floor |
  # A declared floor is checked against the probability of that option whether
  # it is the pick or a runner-up, so a runner-up never needs weaker support
  # than it would as the pick. Only a rule that declares its own floor falls
  # through to a runner-up, so a file with no declared floors keeps the single
  # global floor on the answer confidence exactly.
  (if declared_confidence($picked) | not then
     (if $a.confidence >= $picked_floor then {below: false} else {below: true, global: true} end)
   elif $a.probabilities[$picked] >= $picked_floor then {below: false}
   else
     ([$a.probabilities | to_entries[] | select(.key != $picked and .value >= confidence_floor(.key))]
       | sort_by(-.value)) as $ok |
     if ($ok | length) == 0 then {below: true, why: "no other option clears its own floor"}
     elif ($ok | length) > 1 and $ok[1].value == $ok[0].value then {below: true, why: "runner-up tie"}
     else {below: true, to: $ok[0].key, p: $ok[0].value, to_floor: confidence_floor($ok[0].key)} end
   end) as $fb |
  (if $fb.to then $fb.to else $picked end) as $choice |
  (rule_at($choice)) as $rule |
  (if $rule == null then "none" else floor_state($rule.floor; {provider: $rule.floor.provider}) end) as $rule_floor_state |
  (if $choice != "default" and $rule == null then []
   elif $rule == null then profiles($cfg.default // null)
   else profiles($rule.use)
   end) as $answer_use |
  (if $choice != "default" and $rule == null then {invalid: "rule \($choice) is not in the rules file"}
   elif $rule == null then {source: "default", use: profiles($cfg.default // null), note: "no rule matched"}
   elif ($rule.approval // "") == "captain" then {source: $choice, escalate: "rule requires the captain'"'"'s explicit approval before dispatch"}
   elif $rule_floor_state == "unknown" then {source: $choice, escalate: "rule \($choice) floor \($rule.floor.provider)/\($rule.floor.scope) is unverifiable"}
   elif $rule_floor_state == "below"
     then {source: "default", use: profiles($cfg.default // null), note: "rule \($choice) floor \($rule.floor.scope) below \($rule.floor.min_percent)%: fall through to default"}
   else {source: $choice, use: profiles($rule.use), note: "rule matched"} end) as $sel |
  def when_of($c): (if rule_at($c) == null then $none_criterion else rule_at($c).when end | .[0:60]);
  {
    model: $r.model, latency_ms: $lat, tokens: ($r.usage // null),
    rule: $picked,
    rule_when: when_of($picked),
    confidence: $a.confidence, probabilities: $a.probabilities
  }
  + (if $fb.to then {fallback: "\($choice) (\(when_of($choice))) probability \(($fb.p | canonical_number)) clears its floor \(($fb.to_floor | canonical_number)); \($picked) probability \(($a.probabilities[$picked] | canonical_number)) is below its floor \(($picked_floor | canonical_number))"} else {} end)
  as $ev |
  if $sel.invalid then $ev + {status: "error", reason: $sel.invalid}
  elif $fb.below and $fb.global then
    $ev + {status: "ambiguous", reason: "confidence \($a.confidence) below floor \($floor)", candidates: candidates($answer_use)}
  elif $fb.below and ($fb.to | not) then
    $ev + {status: "ambiguous", reason: "\($picked) probability \($a.probabilities[$picked]) below its floor \($picked_floor); \($fb.why)", candidates: candidates($answer_use)}
  elif $sel.escalate then
    $ev + {status: "escalate", reason: $sel.escalate, candidates: candidates($answer_use)}
  elif ($sel.use | length) == 0 then $ev + {status: "escalate", reason: "no profiles configured for \($sel.source)", note: $sel.note, candidates: []}
  else
    (candidates($sel.use)) as $cands |
    ([$cands[] | select(.eligible and ((.unranked // false) | not))]) as $elig |
    ([$cands[] | select(.unranked)]) as $unranked |
    if ($elig | length) == 0 then $ev + {status: "escalate", reason: "no rankable eligible candidate", note: $sel.note, candidates: $cands}
    else
      ($elig | max_by(.weight)) as $best |
      ([$elig[] | select(.weight == $best.weight)] | length) as $ties |
      if $ties > 1 then $ev + {status: "escalate", reason: "genuine spendPriority tie", note: $sel.note, candidates: $cands}
      else $ev + {status: "clear", note: $sel.note, candidates: $cands, chosen: $best}
        + (if ($unranked | length) > 0 then
             {unranked_note: "\($unranked | length) eligible candidate(s) unranked (\([$unranked[].provider] | unique | join(", ")))"}
           else {} end)
      end
    end
  end') || emit_error "resolution failed"

TEXT=$(jq -r '
  def flat: tostring | gsub("[\t\r\n]"; " ");
  def show($value): ($value // "-") | flat;
  def shell_arg: flat | @sh;
  "dispatch-resolve:",
  "  status: \(.status | flat)",
  "  model: \(show(.model))   latency_ms: \(show(.latency_ms))   tokens: \(show(.tokens.input_tokens))/\(show(.tokens.output_tokens))",
  "  rule: \(.rule | flat) (\(.rule_when | flat))   confidence: \(.confidence | flat)",
  "  probabilities: \([.probabilities | to_entries[] | "\(.key | flat)=\(.value | flat)"] | join(" "))",
  (if .fallback then "  fallback: \(.fallback | flat)" else empty end),
  (if .reason then "  reason: \(.reason | flat)" else empty end),
  (if .note then "  note: \(.note | flat)" else empty end),
  (if .unranked_note then "  note: \(.unranked_note | flat)" else empty end),
  (.candidates[]? | "  candidate: \(.profile.harness | flat):\(show(.profile.model))"
      + (if .provider then "  provider=\(.provider | flat)" else "" end)
      + (if .account then "  account=\(.account | flat)" else "" end)
      + (if .scope then "  scope=\(.scope | flat)  remaining=\(show(.pct))%  spendPriority=\(show(.spendPriority))"
          + (if .adjustment then "  \(.adjustment | flat)" else "" end)
          + "  runway=\(show(.runway))" else "" end)
      + (if (.bounds // [] | length) > 1 then "  bounds=" + ([.bounds[] | "\(.scope | flat):\(show(.pct))%/\((.runway // .status) | flat)"] | join(",")) else "" end)
      + "  -> " + (if .unranked then "eligible, unranked: \(.reason | flat): disclosed uncertainty" elif .eligible then "eligible" else "not eligible: \(.reason | flat)" end)),
  (if .chosen then "  profile: --harness \(.chosen.profile.harness | shell_arg)"
      + (if .chosen.profile.model then " --model \(.chosen.profile.model | shell_arg)" else "" end)
      + (if .chosen.profile.effort then " --effort \(.chosen.profile.effort | shell_arg)" else "" end)
      + (if .chosen.profile.prewalk_into then " --prewalk-into \(.chosen.profile.prewalk_into | shell_arg)" else "" end) else empty end)' <<<"$RESULT") || emit_error "output rendering failed"
# The record carries the same values the profile line prints, so fm-spawn.sh
# binds exactly what firstmate was handed, and the chosen evidence unchanged.
STATUS=$(jq -r '.status' <<<"$RESULT") || emit_error "status rendering failed"
PROFILE=$(jq -c 'if .status == "clear" then .chosen.profile | {harness, model: (.model // null), effort: (.effort // null), prewalk_into: (.prewalk_into // null)} else null end' <<<"$RESULT") \
  || emit_error "profile rendering failed"
SELECTION=$(jq -c 'if .status == "clear" then .chosen else null end' <<<"$RESULT") || emit_error "selection rendering failed"
record_task "$STATUS" "$PROFILE" "$SELECTION" || emit_error "could not record the dispatch resolution"
printf '%s\n' "$TEXT"
exit 0
