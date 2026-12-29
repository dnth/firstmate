// Firstmate supervision branch for OMP (docs/omp-supervision-branch.md).
//
// A second AgentSession - the supervision BRANCH - inside the same
// OMP process as the captain's MAIN session, living for exactly one main
// session: every main session boundary (cold start, /new, /resume, /fork,
// reload) opens a NEW branch conversation, so the branch reasons from today's
// generated prompt and the current main dialog instead of an older thread's
// accumulated memory. The durable outcome store, not that conversation, is
// what carries unacknowledged captain-facing outcomes across the boundary. The
// watcher adapter offers each
// actionable wake here (lib/fm-branch-dispatch.ts); the branch handles it with
// real tools and reports through the fm_branch_report custom tool, which
// writes the durable outcome store FIRST (bin/fm-branch-outcome.sh) and then
// merges an append-only note to main's tail. Main's captain/assistant dialog
// is mirrored into the branch as read-only fm-main-mirror context at main's
// turn_end. OMP-only by construction: this file lives in .omp/extensions, so no
// other harness ever loads it. Supervision is default-on for every task once
// this OMP session owns the fleet lock: no captain grant file is required.
// Away mode (or a broken branch) keeps today's wake-to-main behavior
// untouched regardless.
//
// This is a focused fork of the Pi supervision-branch extension. The bash
// layer (fm-lease*.sh, fm-branch-outcome.sh, fm-branch-prompt.sh,
// fm-wake-grant.sh, the fm-wake-drain.sh per-actor additions) and
// lib/fm-branch-dispatch.ts are harness-agnostic and shared verbatim; only the
// coding-agent SDK surface differs. The localized deltas from the Pi original:
//   - Model resolution uses OMP's ModelRegistry (find/hasConfiguredAuth) taken
//     from the live extension context, not Pi's ModelRuntime.
//   - Reasoning-effort vocabulary comes from OMP's Effort catalog + the shim's
//     clampThinkingLevel, not Pi's getSupportedThinkingLevels.
//   - The branch session is built with OMP-native createAgentSession options
//     (systemPrompt, disableExtensionDiscovery, restricted tool set, native
//     providerPromptCacheKey) rather than Pi's DefaultResourceLoader form.
//   - The /supervision-model picker uses the portable ctx.ui.select dialog, so
//     the port needs no pi-tui component surface (and no DynamicBorder).
//
// Prefix stability (the cache contract, owner: bin/fm-branch-prompt.sh
// header): the branch's system prompt is the generator's byte-stable output,
// the tool set is BRANCH_TOOL_NAMES in that fixed order on every spawn, and
// one shared per-home providerPromptCacheKey is set for the branch session -
// main keeps OMP's default per-session key. Wakes, mirrored dialog, and merge
// notes are all appends at a tail.
//
// Session-lock ownership: every branch side-effect boundary re-evaluates the
// current extension generation and lock ownership LAZILY, the same way the
// watcher adapter evaluates ownership at arm time. A cold OMP start acquires
// the lock only when the session runs fm-session-start.sh, so latching
// ownership once at session_start would leave the branch inert for the whole
// process; and a secondary read-only OMP session that never owns the lock must
// never write markers, clean leases, or accept wakes.
//
// Failure direction: every accepted path that cannot reach a working branch
// rejects its settlement to the watcher, which retains delivery ownership and
// routes the wake to MAIN through its consumption-acknowledged path. A broken
// branch declines later offers, so they take that same watcher path directly.
// The wake queue itself stays durable until the handler runs the drain's
// acknowledgement, so a branch that dies mid-handling re-presents its rows at
// the next drain exactly as a mid-handling main crash always has.
//
// OMP-context marker: fm-lease-lib.sh gates lease liveness on the ambient
// coding-agent marker PI_CODING_AGENT. The Pi runtime sets it natively; OMP
// does not, so this extension sets it at load. That is the single OMP-side
// adaptation that lets the byte-identical bash lease layer recognize both the
// main and branch actors under OMP.
//
// Threat model (captain-decided): the branch's actor identity is
// CONFUSED-AGENT-GRADE - deterministic spawnHook env injection plus a
// readonly-variable shell prelude so an accidental override fails loudly
// inside the branch's own shell. bin/fm-lease-lib.sh documents the grade and
// its deliberate limits.
import { spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  createAgentSession,
  type ExtensionFactory,
  SessionManager,
  type AgentSession,
  type ExtensionAPI,
  type ExtensionCommandContext,
  type ExtensionContext,
  type ModelRegistry,
  type ToolDefinition,
} from "@oh-my-pi/pi-coding-agent";
import { createBashToolDefinition, Type } from "@oh-my-pi/pi-coding-agent/extensibility/legacy-pi-coding-agent-shim";
import { clampThinkingLevel } from "@oh-my-pi/pi-coding-agent/extensibility/legacy-pi-ai-shim";
import type { Model } from "@oh-my-pi/pi-ai";
import type { Effort } from "@oh-my-pi/pi-catalog/effort";
import {
  activateEligibleRowsOwner,
  captureTaskStatusSnapshot,
  BRANCH_ELIGIBLE_STATUS_FILE,
  FM_BRANCH_DISPATCH_EVENT,
  MERGE_NOTE_BOAT,
  releaseEligibleRowsSnapshot,
  rollbackEligibleRowsOwnerActivation,
  scopeForUnreadWake,
  writeEligibleRowsSnapshot,
  type BranchDispatchOffer,
  type BranchLanding,
  type BranchStatusSnapshotEntry,
} from "./lib/fm-branch-dispatch.ts";
import { buildBranchModelItems, FOLLOW_MAIN_VALUE } from "./lib/fm-branch-model-picker.ts";
import { bashToolOperations, runCommandAsync } from "./lib/fm-async-exec.ts";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const config = process.env.FM_CONFIG_OVERRIDE || `${fmHome}/config`;
const afkFlag = join(state, ".afk");
const sessionsDir = join(state, "branch-session");
const sessionPointer = join(state, ".branch-session");
const mirrorCursorFile = join(state, ".branch-mirror-cursor");
const promptScript = join(fmRoot, "bin", "fm-branch-prompt.sh");
const outcomeScript = join(fmRoot, "bin", "fm-branch-outcome.sh");
const leaseScript = join(fmRoot, "bin", "fm-lease.sh");
const wakeGrantScript = join(fmRoot, "bin", "fm-wake-grant.sh");
const loadedMarker = join(state, ".omp-branch-extension-loaded");
const branchExtensionVersion = `sha256:${createHash("sha256")
  .update(readFileSync(extensionFile))
  .update(readFileSync(join(extensionDir, "lib", "fm-branch-dispatch.ts")))
  .update(readFileSync(join(extensionDir, "lib", "fm-async-exec.ts")))
  .update(readFileSync(join(extensionDir, "lib", "fm-branch-model-picker.ts")))
  .digest("hex")}`;
const modelPinFile = join(config, "supervision-branch-model");
const effortPinFile = join(config, "supervision-branch-effort");

// The ambient coding-agent-context marker fm-lease-lib.sh reads. The Pi runtime
// sets it natively; OMP does not, so establish it here. It is set
// UNCONDITIONALLY to "true": an inherited empty or "false" value would make the
// lease-liveness gate treat a live branch lease as stale, letting a main-side
// fm-send delete it and mutate the same task concurrently. The marker's whole
// purpose is to prove the coding-agent context, so it must always be present.
process.env.PI_CODING_AGENT = "true";
process.env.FM_SUPERVISION_ACTOR = "main";

// Same tool set in the same order on every request (part of the cached
// prefix). "bash" resolves to the customTools override below, which injects
// the branch actor identity deterministically into every shell command.
const BRANCH_TOOL_NAMES = ["read", "bash", "fm_branch_report"] as const;

// One shared prompt_cache_key per home for ALL branch sessions, derived only
// from the home path so it survives restarts; main keeps its own session key.
const branchCacheKey = `fm-branch-${createHash("sha256").update(fmHome).digest("hex").slice(0, 24)}`;

const MIRROR_MESSAGE_CAP = 4000;
// One provider failure falls back immediately but leaves room for a transient
// outage to recover on the next wake. A second consecutive provider failure
// latches the branch off. While latched, main keeps every wake except one
// branch recovery probe after each exponentially backed-off cooldown.
const PROVIDER_ERROR_LATCH_THRESHOLD = 2;
const PROVIDER_REPROBE_BASE_MS = 5 * 60 * 1000;
const PROVIDER_REPROBE_MAX_MS = 60 * 60 * 1000;
type MirrorItem = { tag: "captain" | "main"; text: string };
type MirrorCursor = { file: string; index: number };
type Verdict = "routine" | "captain";
type LockOwnership = "owned" | "other" | "missing";
type ProviderRecovery = {
  cooldownMs: number;
  retryNotBefore: number;
  probeInFlight: boolean;
};

// A settled branch prompt whose last new assistant message carries stopReason
// "error" is a provider failure the throw path never sees: OMP records the
// error on the message and settles the turn instead of rejecting prompt().
// Scan only the entries appended since the prompt began.
function settledPromptProviderError(sessionManager: ReadonlyEntries, entryOffset: number): string | null {
  const entries = sessionManager.getEntries();
  for (let index = entries.length - 1; index >= entryOffset; index -= 1) {
    const entry = entries[index];
    if (entry.type !== "message") continue;
    const message = (entry as { message?: { role?: string; stopReason?: string; errorMessage?: string } }).message;
    if (message?.role !== "assistant") continue;
    if (message.stopReason !== "error") return null;
    return message.errorMessage?.trim() || "assistant settled with stopReason error";
  }
  return null;
}

const scriptEnv = {
  ...process.env,
  FM_HOME: fmHome,
  FM_ROOT_OVERRIDE: fmRoot,
  FM_STATE_OVERRIDE: state,
  FM_CONFIG_OVERRIDE: config,
};

// One model the registry can hand back, and OMP's own reasoning-effort
// vocabulary. clampThinkingLevel (the shim) accepts and returns exactly
// Effort | "off", which is the branch's own effort domain.
type BranchModel = Model;
type BranchEffort = Effort | "off";
type PinnedBranchModel = { model: BranchModel };
type BranchModelResolution = { ok: true; selection: PinnedBranchModel } | { ok: false; reason: string };

// OMP owns the effort vocabulary. clampThinkingLevel takes and returns exactly
// Effort | "off", so this array exists for one job the type system cannot do
// at runtime: rejecting a hand-edited pin token OMP would not recognize. The
// bidirectional assertion below fails the tracked strict typecheck against the
// INSTALLED @oh-my-pi packages (tests/fm-omp-branch-types.test.sh) the moment
// OMP adds or removes an Effort level in either direction, so the list cannot
// drift into a stale Firstmate catalog.
const BRANCH_EFFORT_LEVELS = ["off", "minimal", "low", "medium", "high", "xhigh", "max"] as const;
type DeclaredBranchEffort = (typeof BRANCH_EFFORT_LEVELS)[number];
// OMP's Effort is a string enum; its members are nominal, so coerce the branch
// effort domain to its underlying string values before the pin. The check then
// fails the strict typecheck the moment OMP's Effort union gains or loses a
// member in either direction.
type BranchEffortString = `${BranchEffort}`;
const ompOwnsTheEffortVocabulary: [DeclaredBranchEffort] extends [BranchEffortString]
  ? [BranchEffortString] extends [DeclaredBranchEffort]
    ? true
    : never
  : never = true;
void ompOwnsTheEffortVocabulary;

function isBranchEffort(level: unknown): level is BranchEffort {
  return typeof level === "string" && (BRANCH_EFFORT_LEVELS as readonly string[]).includes(level);
}

// The supervision-branch model pin, owned operator-side by
// docs/configuration.md: one "<provider>/<model-id>" line under this home's
// config/. An absent, unreadable, or unparseable file means no pin, and the
// branch then follows main's own model. Only the FIRST "/" separates the two
// halves, so a provider-qualified model id such as
// openrouter/anthropic/claude survives.
function readModelPin(): { provider: string; modelId: string } | null {
  let stored: string;
  try {
    stored = readFileSync(modelPinFile, "utf8");
  } catch {
    return null;
  }
  const line = (stored.split("\n")[0] ?? "").trim();
  const separator = line.indexOf("/");
  if (separator <= 0 || separator >= line.length - 1) return null;
  return { provider: line.slice(0, separator), modelId: line.slice(separator + 1) };
}

// The supervision-branch effort pin, owned operator-side by the same
// docs/configuration.md section: one OMP thinking-level line under this home's
// config/, independent of the model pin. An absent, unreadable, or
// unrecognized file means no pin, and the branch then follows main's own
// effort.
function readEffortPin(): BranchEffort | null {
  let stored: string;
  try {
    stored = readFileSync(effortPinFile, "utf8");
  } catch {
    return null;
  }
  const line = (stored.split("\n")[0] ?? "").trim();
  return isBranchEffort(line) ? line : null;
}

// Replaces a pin atomically so a failed write leaves the current choice
// intact rather than claiming persistence (the config/calm precedent).
function writePinFile(pinFile: string, selection: string): void {
  mkdirSync(dirname(pinFile), { recursive: true });
  const temporaryPath = `${pinFile}.${process.pid}.${randomUUID()}.tmp`;
  try {
    writeFileSync(temporaryPath, `${selection}\n`, { encoding: "utf8", flag: "wx", mode: 0o600 });
    renameSync(temporaryPath, pinFile);
  } finally {
    rmSync(temporaryPath, { force: true });
  }
}

function clearPinFile(pinFile: string): void {
  rmSync(pinFile, { force: true });
}

function modelLabel(model: { provider: string; id: string }): string {
  return `${model.provider}/${model.id}`;
}

function afkActive(): boolean {
  return existsSync(afkFlag);
}

function offerEligible(offer: BranchDispatchOffer): boolean {
  return offer.eligible === true;
}

async function parentPid(pid: string): Promise<string> {
  const result = await runCommandAsync("ps", ["-o", "ppid=", "-p", pid]);
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function parentPidSync(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

let ownedLockPid = "";

// Same ownership read as the watcher adapter's lockOwnership(): the lock names
// the harness pid, and this process owns it when that pid appears in its own
// ancestry. The awaited form keeps delivery off OMP's event-loop thread; the
// synchronous form is only for the offer handshake and shell spawn hook, both
// of which must decide without waiting.
const LOCK_ANCESTRY_DEPTH = 8;

function readLockPid(): { lockPid: string; verdict: LockOwnership | null } {
  ownedLockPid = "";
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return { lockPid: "", verdict: "missing" };
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return { lockPid, verdict: "other" };
  return { lockPid, verdict: null };
}

function ownershipVerdict(lockPid: string, ancestryMatched: boolean): LockOwnership {
  if (ancestryMatched) {
    ownedLockPid = lockPid;
    return "owned";
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

async function lockOwnership(): Promise<LockOwnership> {
  const { lockPid, verdict } = readLockPid();
  if (verdict) return verdict;
  let pid = String(process.pid);
  for (let i = 0; i < LOCK_ANCESTRY_DEPTH; i += 1) {
    if (pid === lockPid) {
      const current = readLockPid();
      if (current.verdict || current.lockPid !== lockPid) return current.verdict ?? "other";
      return ownershipVerdict(lockPid, true);
    }
    pid = await parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return ownershipVerdict(lockPid, false);
}

function lockOwnershipSync(): LockOwnership {
  const { lockPid, verdict } = readLockPid();
  if (verdict) return verdict;
  let pid = String(process.pid);
  for (let i = 0; i < LOCK_ANCESTRY_DEPTH; i += 1) {
    if (pid === lockPid) return ownershipVerdict(lockPid, true);
    pid = parentPidSync(pid);
    if (!pid || pid === "1") break;
  }
  return ownershipVerdict(lockPid, false);
}

function textOfContent(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content
      .map((part) => {
        const p = part as { type?: string; text?: string };
        return p && p.type === "text" && typeof p.text === "string" ? p.text : "";
      })
      .filter((piece) => piece.length > 0)
      .join("\n");
  }
  return "";
}

// Operational injections (watcher wakes, away-supervisor escalations, launch
// briefs) are fleet machinery, not captain dialog; mirroring them would feed
// the branch its own supervision traffic back. Current injections start with
// the U+2063 operational prefix; the plain legacy form starts with FIRSTMATE.
function isOperationalUserText(text: string): boolean {
  return text.startsWith("⁣") || /^FIRSTMATE[ _]/.test(text);
}

function capMirrorText(text: string): string {
  if (text.length <= MIRROR_MESSAGE_CAP) return text;
  return `${text.slice(0, MIRROR_MESSAGE_CAP)}\n[mirror truncated at ${MIRROR_MESSAGE_CAP} characters]`;
}

function readMirrorCursor(): MirrorCursor {
  try {
    const parsed = JSON.parse(readFileSync(mirrorCursorFile, "utf8")) as Partial<MirrorCursor>;
    if (typeof parsed.file === "string" && typeof parsed.index === "number" && parsed.index >= 0) {
      return { file: parsed.file, index: Math.floor(parsed.index) };
    }
  } catch {
    // Absent or torn cursor: re-mirror the current main session from its
    // start. Idempotent context, so over-mirroring is safe; dropping is not.
  }
  return { file: "", index: 0 };
}

function writeMirrorCursor(cursor: MirrorCursor): void {
  mkdirSync(state, { recursive: true });
  writeFileSync(mirrorCursorFile, `${JSON.stringify(cursor)}\n`);
}

type ReadonlyEntries = {
  getSessionFile(): string | undefined;
  getEntries(): Array<{ type: string }>;
};

// Volatile mirror-collection state. Instance-scoped and cleared at the
// process boundary. A fresh branch re-anchors to the current main session's
// start rather than inheriting the previous branch's delivered frontier, so
// dialog collected but not yet delivered re-mirrors rather than dropping.
type MirrorCollectionState = {
  collectAnchor: MirrorCursor | null;
  pendingCursor: MirrorCursor | null;
  // Completed replies captured from turn_end before OMP persists them.
  unpersistedReplies: Set<number>;
  // Set at every main session boundary (session_start, session_switch), where
  // the branch conversation is replaced too (createBranch). The durable cursor
  // records what the PREVIOUS branch conversation already received, so the
  // first collection of a new main session ignores it and re-anchors to that
  // session's start; otherwise a /resume or reload, which keeps main's own
  // session file, would leave the fresh branch blind to dialog main itself
  // still has. The reset is bounded by the current main session and costs only
  // re-delivered read-only context, which is idempotent.
  reanchor: boolean;
};

function collectMainDialog(sessionManager: ReadonlyEntries, collection: MirrorCollectionState, completedReply?: { role?: string; content?: unknown; timestamp: number }): MirrorItem[] {
  const file = sessionManager.getSessionFile() ?? "";
  const entries = sessionManager.getEntries();
  const anchor = collection.collectAnchor ?? readMirrorCursor();
  const start = collection.reanchor || anchor.file !== file ? 0 : Math.min(anchor.index, entries.length);
  collection.reanchor = false;
  const items: MirrorItem[] = [];
  for (const entry of entries.slice(start)) {
    if (entry.type !== "message") continue;
    const message = (entry as { message?: { role?: string; content?: unknown; timestamp?: number } }).message;
    if (!message) continue;
    if (message.role === "assistant" && typeof message.timestamp === "number" && collection.unpersistedReplies.delete(message.timestamp)) continue;
    if (message.role !== "user" && message.role !== "assistant") continue;
    const text = textOfContent(message.content).trim();
    if (!text) continue;
    if (message.role === "user" && isOperationalUserText(text)) continue;
    items.push({ tag: message.role === "user" ? "captain" : "main", text: capMirrorText(text) });
  }
  // The event owns the completed reply even when message_end persistence is
  // still pending. OMP preserves its message timestamp through persistence.
  // Keep the cursor on real entries; suppress this same reply
  // when a later snapshot first observes its persisted entry.
  if (completedReply?.role === "assistant" && !entries.some((entry) =>
    entry.type === "message" && (entry as { message?: { role?: string; timestamp?: number } }).message?.role === "assistant" &&
      (entry as { message?: { timestamp?: number } }).message?.timestamp === completedReply.timestamp)) {
    const text = textOfContent(completedReply.content).trim();
    if (text && !collection.unpersistedReplies.has(completedReply.timestamp)) {
      items.push({ tag: "main", text: capMirrorText(text) });
      collection.unpersistedReplies.add(completedReply.timestamp);
    }
  }
  collection.collectAnchor = { file, index: entries.length };
  collection.pendingCursor = collection.collectAnchor;
  return items;
}

export default function (pi: ExtensionAPI) {
  // A process inside an fm-spawn task worker's launch environment (FM_TASK_ID,
  // set by bin/fm-spawn.sh for every non-secondmate kind) is never a firstmate
  // home owner: the supervision branch is a primary-session component, so a
  // project-loaded copy in a worker's worktree installs nothing.
  if (process.env.FM_TASK_ID) return;
  let branch: { session: AgentSession; sessionManager: SessionManager } | null = null;
  let branchBroken = "";
  let consecutiveProviderErrors = 0;
  let providerRecovery: ProviderRecovery | null = null;
  // A revision advances only after the report tool has appended and merged
  // successfully, so a settled prompt can prove it produced a durable outcome
  // for the wake rows it claimed.
  let durableReportRevision = 0;
  // During a signal or stale prompt, reports are restricted to the tasks named
  // by that prompt's granted rows. Heartbeat reviews remain unscoped.
  let wakeTaskScope: { rows: string[]; tasks: Set<string> } | null = null;
  // The merged PRs granted to the open prompt, heartbeats included, and which
  // of them it has reported. Cleanup removes the task's own records, so this is
  // what still guarantees that main hears about each landing.
  let wakeLandings = new Map<string, string>();
  const reportedLandings = new Set<string>();
  // The granting-time status identity snapshot published beside the eligible
  // rows: task -> {endpoint, ident}. Outcome appends bind their covered event
  // span to it, and the settle check uses it to prove every granted
  // completion is recorded or delivered before the wake may settle.
  let grantStatusSnapshot: Map<string, BranchStatusSnapshotEntry> | null = null;
  // Completion-delivery contract state. inflightCompletions holds
  // "task|ident|endpoint" identities whose merge send is queued or in flight;
  // pendingDeliveryContent maps each sent merge's exact content to those
  // identities so main's consumption events can retire the in-flight marker;
  // redeliveryAttempted bounds the post-settle re-delivery pass to one extra
  // send per identity per generation.
  const inflightCompletions = new Set<string>();
  const pendingDeliveryContent = new Map<string, string[]>();
  const redeliveryAttempted = new Set<string>();
  // Advisory freshness (issue #74): the branch producer's source generation,
  // minted once per extension instance and recorded on every outcome row's
  // advisory identity - deliberately a different axis from the branch-process
  // `generation` counter and the watcher recovery generation. wakeAdvisoryKind
  // marks the wake reason class of the currently-settling prompt ("worker" for
  // a stale-pane wake) so the outcome names what its advisory claims; "" lets
  // the outcome store derive the kind from the covered status span.
  const advisoryGeneration = `adv-${process.pid}-${randomUUID().slice(0, 8)}`;
  let wakeAdvisoryKind = "";
  let mainStreaming = false;
  let shuttingDown = false;
  // Advanced once per main session boundary (session_start and session_switch):
  // a new main session means a new branch conversation (branchSessionGeneration),
  // so anything in flight bound to the previous generation is cancelled by its
  // own recheck. A fresh process re-arms from zero with fresh in-memory state.
  let generation = 0;
  // One-time per-generation activation work (marker write + stray branch
  // lease cleanup); ownership itself is re-read lazily at every boundary.
  let activatedGeneration = -1;
  // The branch CONVERSATION is scoped to one main session. This records which
  // extension generation the current branch conversation belongs to, and only
  // a record from the CURRENT generation is ever reopened, so every main
  // session boundary - cold start, /new, /resume, /fork, reload - starts the
  // branch on a new conversation instead of dragging an older thread's memory
  // into today's supervision rules. The starting -1 makes a process's first
  // build new even if this instance never sees a session_start of its own.
  let branchSessionGeneration = -1;
  let branchSessionFile = "";
  // Serializes branch work: mirror appends and wake turns run strictly in
  // dispatch order, one at a time (the branch runs drain -> handle -> ack
  // serially by design).
  let branchChain: Promise<void> = Promise.resolve();
  // Store writes, cursor advances, ownership reads, and visible merges are
  // one ordered delivery stream. Awaiting subprocesses lets OMP repaint and
  // accept input while a delivery runs; this queue preserves the ordering the
  // old synchronous calls provided implicitly.
  let deliveryChain: Promise<void> = Promise.resolve();

  function enqueueDelivery<T>(unit: () => Promise<T>): Promise<T> {
    const queued = deliveryChain.then(unit);
    deliveryChain = queued.then(
      () => {},
      () => {},
    );
    return queued;
  }
  const pendingMirror: MirrorItem[] = [];
  // The first branch conversation of a process is new (see
  // branchSessionGeneration), so its first collection re-anchors too, even if
  // this instance never sees a session_start of its own.
  const mirrorCollection: MirrorCollectionState = { collectAnchor: null, pendingCursor: null, unpersistedReplies: new Set(), reanchor: true };
  // Main's own current model and its live registry, tracked from the contexts
  // OMP already hands this extension, because createBranch runs at wake time
  // with no context of its own. mainModel is what "follow main" applies;
  // mainModelRegistry resolves both a pin and the followed model against the
  // credentials this home already holds - reads only, so main never moves.
  let mainModel: { provider: string; id: string } | null = null;
  let mainModelRegistry: ModelRegistry | null = null;

  function wakeScopeRefusal(task: string): string {
    if (!wakeTaskScope || wakeTaskScope.tasks.has(task)) return "";
    const named = [...wakeTaskScope.tasks].sort().join(", ");
    const rows = wakeTaskScope.rows.join(", ");
    return `report refused: the wake being handled (row ${rows}) names ${named}, not ${task}; report only that task, never fleet or a task from memory`;
  }

  // Main's own current effort needs no such tracking: OMP answers it directly
  // on demand, including at wake time. A value that is not one of the branch's
  // pinnable levels ("inherit", the auto sentinel, or undefined) means "follow
  // main's default" - no explicit override - never a refused wake.
  function mainEffort(): BranchEffort | undefined {
    try {
      const level = pi.getThinkingLevel?.();
      return isBranchEffort(level) ? level : undefined;
    } catch {
      return undefined;
    }
  }

  function rememberMainContext(ctx?: ExtensionContext): void {
    if (!ctx) return;
    if (ctx.modelRegistry) mainModelRegistry = ctx.modelRegistry;
    if (ctx.model) mainModel = { provider: ctx.model.provider, id: ctx.model.id };
  }

  // Resolves one model against main's live model registry using only the
  // credentials that registry already holds - the branch runs in the same home
  // and same user as main, so stored credentials keep their own semantics
  // (OAuth stays OAuth, an API key stays an API key) and nothing is ever
  // installed, converted, derived, or overwritten here. The lookups are pure
  // reads, so resolving the branch's model never perturbs main's own model.
  function resolveBranchModel(provider: string, modelId: string): BranchModelResolution {
    const label = `${provider}/${modelId}`;
    const registry = mainModelRegistry;
    if (!registry) return { ok: false, reason: `${label} cannot be resolved yet: the model registry is not known` };
    const model = registry.find(provider, modelId) as BranchModel | undefined;
    if (!model) return { ok: false, reason: `${label} is unavailable to the branch model registry` };
    if (!registry.hasConfiguredAuth(model)) {
      return { ok: false, reason: `${label} has no configured credentials in the branch model registry` };
    }
    return { ok: true, selection: { model } };
  }

  function preparePinnedBranchModel(pin: { provider: string; modelId: string }): PinnedBranchModel {
    const resolved = resolveBranchModel(pin.provider, pin.modelId);
    if (!resolved.ok) {
      throw new Error(`supervision model pin ${resolved.reason} (config/supervision-branch-model)`);
    }
    return resolved.selection;
  }

  // The pin file's CURRENT state decides the model on every branch build,
  // create and reopen alike, and it overrides any model a reopened branch
  // session recorded. With a pin, that model. With no pin, main's own model is
  // applied EXPLICITLY - otherwise clearing the pin would report that the
  // branch follows main while the reopened session quietly restored the model
  // an earlier pin left behind. Only when main's model is genuinely unknown,
  // or the registry cannot run it, does the build fall back to passing no
  // override at all, which is the pre-feature behavior; an unpinned branch is
  // never refused over model choice alone.
  function branchModelSelection(): PinnedBranchModel | undefined {
    const pin = readModelPin();
    if (pin) return preparePinnedBranchModel(pin);
    if (!mainModel) return undefined;
    const resolved = resolveBranchModel(mainModel.provider, mainModel.id);
    return resolved.ok ? resolved.selection : undefined;
  }

  // The effort pin file's CURRENT state decides the branch's reasoning effort
  // on every branch build, create and reopen alike, on exactly the model-pin
  // contract above and for exactly the same reason: a reopened branch session
  // records the effort it last ran under, so an unpinned branch must apply
  // main's own effort EXPLICITLY or clearing a pin would silently restore the
  // level that pin left behind. OMP owns the clamp, so a level the branch's
  // model does not support becomes that model's nearest supported level rather
  // than a refusal - the branch is never refused over effort. Only when main's
  // own effort is unknowable too does the build fall back to passing no effort
  // override at all, which is the behavior from before this file existed.
  function branchEffortSelection(model: BranchModel | undefined): BranchEffort | undefined {
    const chosen = readEffortPin() ?? mainEffort();
    if (chosen === undefined) return undefined;
    return model ? clampThinkingLevel(model, chosen) : chosen;
  }

  async function generationOwnsLock(expectedGeneration: number): Promise<boolean> {
    if (shuttingDown || expectedGeneration !== generation) return false;
    const ownership = await lockOwnership();
    return !shuttingDown && expectedGeneration === generation && ownership === "owned";
  }

  function generationOwnsLockSync(expectedGeneration: number): boolean {
    if (shuttingDown || expectedGeneration !== generation) return false;
    return lockOwnershipSync() === "owned";
  }

  async function markLoaded(): Promise<void> {
    if ((await lockOwnership()) === "other") return;
    const temporary = `${loadedMarker}.tmp.${process.pid}.${randomUUID()}`;
    try {
      mkdirSync(state, { recursive: true });
      writeFileSync(temporary, `${branchExtensionVersion}\n${process.pid}\n`, { encoding: "utf8", flag: "wx", mode: 0o600 });
      renameSync(temporary, loadedMarker);
    } catch {
      // Diagnostic marker only; never block activation on it.
    } finally {
      rmSync(temporary, { force: true });
    }
  }

  // Clear any stray branch leases before a cold-start generation begins work.
  // One bulk release runs per generation, at activation.
  async function releaseBranchLeases(expectedGeneration: number): Promise<boolean> {
    if (!(await generationOwnsLock(expectedGeneration))) return false;
    const result = await runCommandAsync("bash", [leaseScript, "release-actor", "--actor", "branch"], {
      cwd: fmRoot,
      env: { ...scriptEnv, FM_SUPERVISION_ACTOR: "branch" },
    });
    return result.status === 0;
  }

  // Lazy, per-action ownership evaluation (see the header). Returns true only
  // when this session owns the fleet lock right now; the first true evaluation
  // of a generation also writes the diagnostic marker and clears stray branch
  // leases from a prior generation.
  async function actingAsOwner(expectedGeneration = generation): Promise<boolean> {
    if (!(await generationOwnsLock(expectedGeneration))) return false;
    if (activatedGeneration !== expectedGeneration) {
      if (!(await releaseBranchLeases(expectedGeneration))) return false;
      if (!(await generationOwnsLock(expectedGeneration))) return false;
      if (!(await activateEligibleRowsOwner(state, wakeGrantScript, process.pid, String(expectedGeneration)))) {
        return false;
      }
      if (!(await generationOwnsLock(expectedGeneration))) {
        await rollbackEligibleRowsOwnerActivation(state, wakeGrantScript, process.pid, String(expectedGeneration));
        return false;
      }
      await markLoaded();
      activatedGeneration = expectedGeneration;
    }
    return generationOwnsLock(expectedGeneration);
  }

  async function runOutcomeScript(args: string[]): Promise<{ ok: boolean; stdout: string; detail: string }> {
    const result = await runCommandAsync("bash", [outcomeScript, ...args], {
      cwd: fmRoot,
      env: scriptEnv,
    });
    if (result.status === 0) return { ok: true, stdout: (result.stdout || "").trim(), detail: "" };
    return {
      ok: false,
      stdout: "",
      detail: `fm-branch-outcome.sh exited ${result.status ?? "none"}: ${(result.stderr || "").trim()}`,
    };
  }

  // Append-only merge into main. The store row is already durable when this
  // runs; the note is a cache of it at main's tail. Delivery modes per the
  // design: routine+idle appends now with no turn, routine+busy appends after
  // the captain's next prompt, captain-relevant triggers exactly one turn
  // (queued as a follow-up while main is busy) - that follow-up turn is itself
  // the captain-visible outcome, so the captain-facing note is delivered
  // silently (display: false) rather than rendered a second time; routine
  // notes stay rendered except an explicitly silent no-change heartbeat.
  //
  // Delivery idempotency: the durable handoff cursor advances BEFORE the visible
  // delivery, not after. A captain follow-up that is accepted but whose cursor
  // advance then fails must never be re-delivered on a report retry or
  // re-surfaced by session-start replay - both would double-open a captain turn.
  // The opposite risk, a cursor that advanced but a delivery that failed, leaves
  // the outcome durable in the store and recoverable through main's
  // Returns "delivered" when the merge note was sent, "suppressed" when the
  // advisory was retired by the freshness reconcile, false on failure.
  async function mergeIntoMain(
    expectedGeneration: number,
    seq: string,
    task: string,
    verdict: Verdict,
    summary: string,
    silent: boolean,
    completionIds: readonly string[] = [],
  ): Promise<"delivered" | "suppressed" | false> {
    if (!(await actingAsOwner(expectedGeneration))) return false;
    // Advance the cursor first so the outcome can never be delivered twice.
    if (/^[0-9]+$/.test(seq) && !(await runOutcomeScript(["handoff-next", "--seq", seq])).ok) {
      return false;
    }
    // Freshness reconcile at the last preventable delivery boundary (issue
    // #74, tightened by #188): the advisory identity recorded at report time
    // is re-checked against current durable state AFTER the cursor handoff
    // and the send below runs with no further awaited operation in between,
    // so no status transition can slip into the gap. An outcome carrying
    // completion obligations still forces delivery - the owed events are
    // facts, not advisory prose. The identical-repeat check (relay-noise
    // fix) runs BEFORE the reconcile: a routine outcome with no completion
    // obligation whose (task, statusIdent, statusEndpoint, verdict) matches
    // the task's previously stored outcome stays durable but merges
    // silently. Repeat-first ordering keeps the reconcile last, so no
    // awaited operation sits between it and the send; a resolution landing
    // inside the repeat check is still caught by the reconcile that follows.
    // Captain verdicts and completions still force a follow-up turn; changed
    // routine identities still render.
    let repeatSilenced = false;
    if (verdict === "routine" && completionIds.length === 0 && /^[0-9]+$/.test(seq)) {
      const prior = await runOutcomeScript(["repeat-prior", "--seq", seq]);
      if (prior.ok && prior.stdout.startsWith("repeat")) {
        repeatSilenced = true;
      }
    }
    let superseded = false;
    if (completionIds.length === 0 && /^[0-9]+$/.test(seq)) {
      const check = await runOutcomeScript(["reconcile", "--seq", seq]);
      superseded = check.ok && check.stdout.startsWith("suppressed");
    }
    if (superseded) {
      await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "suppressed"]);
      return "suppressed";
    }
    // The completion-delivery contract: an outcome covering an undelivered
    // captain-facing event owes a main turn regardless of the model's verdict,
    // so completionIds forces the captain delivery shape. The turn is the
    // notification attempt; the obligation itself discharges only when main
    // records the delivery receipt, and the redelivery pass plus the main
    // drain backstop retry anything this send loses.
    if (verdict === "captain" || completionIds.length > 0) {
      const content = `${task}: ${summary}`;
      const message = { customType: "fm-branch-merge", content, display: false };
      try {
        pi.sendMessage(message, { triggerTurn: true, deliverAs: "followUp" });
      } catch {
        await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "failed"]);
        return false;
      }
      await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "accepted"]);
      for (const id of completionIds) inflightCompletions.add(id);
      if (completionIds.length > 0) {
        const bucket = pendingDeliveryContent.get(content) ?? [];
        bucket.push(...completionIds);
        pendingDeliveryContent.set(content, bucket);
      }
    } else {
      const message = {
        customType: "fm-branch-merge",
        content: `${MERGE_NOTE_BOAT} ${task}: ${summary}`,
        display: !(task === "fleet" && silent) && !repeatSilenced,
      };
      try {
        if (mainStreaming) {
          pi.sendMessage(message, { deliverAs: "nextTurn" });
        } else {
          pi.sendMessage(message, {});
        }
      } catch {
        await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "failed"]);
        return false;
      }
      await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "accepted"]);
    }
    return "delivered";
  }

  // Branch health notes ride the same merge message the report tool uses, but
  // carry no outcome seq - they describe the branch's own operating state.
  function deliverBranchHealthNote(text: string): void {
    const message = { customType: "fm-branch-merge", content: `${MERGE_NOTE_BOAT} ${text}`, display: true };
    if (mainStreaming) {
      pi.sendMessage(message, { deliverAs: "nextTurn" });
    } else {
      pi.sendMessage(message, {});
    }
  }

  // Merge-advisory replay (issue #74): a merge note whose send provably
  // failed before acceptance is replayable - once per generation per seq -
  // but only while its advisory is still current. A superseded replayable row
  // records a suppressed receipt instead of resending obsolete prose, and a
  // cursor-advanced row without any receipt stays untouched: indeterminate,
  // possibly delivered, never replayed.
  async function replayFailedMerges(expectedGeneration: number): Promise<void> {
    const replayable = await runOutcomeScript(["merge-replay"]);
    if (!replayable.ok || !replayable.stdout) return;
    for (const line of replayable.stdout.split("\n")) {
      if (!line) continue;
      let record: {
        seq?: number;
        task?: string;
        verdict?: string;
        summary?: string;
        silent?: boolean;
        statusIdent?: string;
        statusEndpoint?: number;
      };
      try {
        record = JSON.parse(line) as typeof record;
      } catch {
        continue;
      }
      const seq = String(record.seq ?? "");
      if (!/^[0-9]+$/.test(seq) || !record.task || !record.summary) continue;
      const replayKey = `merge:${seq}`;
      if (redeliveryAttempted.has(replayKey)) continue;
      redeliveryAttempted.add(replayKey);
      if (!(await actingAsOwner(expectedGeneration))) return;
      const task = record.task;
      const summary = record.summary;
      // Recover the completion obligations this outcome's covered span still
      // owes: merge-replay returns the stored statusIdent/statusEndpoint, and
      // the same completions scan the live report runs rebuilds the in-flight
      // identities this send must carry - so a replayed completion-bearing
      // outcome keeps its captain delivery shape and the pending-completion
      // pass below can recognize it as already in flight. When the original
      // status identity is no longer readable the scan fails and the replay
      // keeps the pre-existing advisory behavior; the durable backstop still
      // owns that obligation.
      let completionIds: string[] = [];
      const statusIdent = typeof record.statusIdent === "string" ? record.statusIdent : "";
      const statusEndpoint = typeof record.statusEndpoint === "number" ? record.statusEndpoint : 0;
      if (statusIdent && statusEndpoint > 0) {
        const scan = await runOutcomeScript([
          "completions",
          "--task",
          task,
          "--status-ident",
          statusIdent,
          "--through",
          String(statusEndpoint),
        ]);
        if (scan.ok && scan.stdout) {
          completionIds = scan.stdout
            .split("\n")
            .filter((row) => /\t(?:pending|recorded)\t/.test(row))
            .map((row) => `${task}|${statusIdent}|${row.split("\t", 1)[0]}`);
        }
      }
      // Same identical-repeat rule as the live merge, evaluated BEFORE the
      // freshness reconcile so the reconcile stays the last awaited
      // operation before the send.
      const captain = record.verdict === "captain" || completionIds.length > 0;
      let replayRepeatSilenced = false;
      if (!captain && completionIds.length === 0) {
        const prior = await runOutcomeScript(["repeat-prior", "--seq", seq]);
        if (prior.ok && prior.stdout.startsWith("repeat")) {
          replayRepeatSilenced = true;
        }
      }
      // Same freshness rule as live merge: only a completion-free replay may
      // be retired on advisory staleness; an undelivered completion
      // obligation is an owed fact, not advisory prose.
      if (completionIds.length === 0) {
        const check = await runOutcomeScript(["reconcile", "--seq", seq]);
        if (check.ok && check.stdout.startsWith("suppressed")) {
          await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "suppressed"]);
          continue;
        }
      }
      const content = captain ? `${task}: ${summary}` : `${MERGE_NOTE_BOAT} ${task}: ${summary}`;
      const message = captain
        ? { customType: "fm-branch-merge", content, display: false }
        : {
            customType: "fm-branch-merge",
            content,
            display: !(task === "fleet" && record.silent === true) && !replayRepeatSilenced,
          };
      try {
        if (captain) {
          pi.sendMessage(message, { triggerTurn: true, deliverAs: "followUp" });
        } else if (mainStreaming) {
          pi.sendMessage(message, { deliverAs: "nextTurn" });
        } else {
          pi.sendMessage(message, {});
        }
      } catch {
        await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "failed"]);
        continue;
      }
      await runOutcomeScript(["merge-receipt", "--seq", seq, "--state", "accepted"]);
      for (const id of completionIds) inflightCompletions.add(id);
      if (completionIds.length > 0) {
        const bucket = pendingDeliveryContent.get(content) ?? [];
        bucket.push(...completionIds);
        pendingDeliveryContent.set(content, bucket);
      }
    }
  }

  // The completion-delivery contract's branch-side retry: any obligation still
  // without a delivery receipt is re-sent to main once per generation, batched
  // into one turn. Identities already in flight are skipped; the durable
  // receipt, not this send, is what discharges the obligation, so a lost send
  // is retried by the next wake and by main's own drain backstop.
  async function deliverPendingCompletions(expectedGeneration: number): Promise<void> {
    try {
      if (!(await actingAsOwner(expectedGeneration))) return;
      await replayFailedMerges(expectedGeneration);
      const pending = await runOutcomeScript(["undelivered"]);
      if (!pending.ok || !pending.stdout) return;
      const rows = pending.stdout.split("\n").filter((line) => line.length > 0);
      const fresh = rows.filter((line) => {
        const [task, ident, endpoint] = line.split("\t");
        const id = `${task}|${ident}|${endpoint}`;
        return !inflightCompletions.has(id) && !redeliveryAttempted.has(id);
      });
      if (fresh.length === 0) return;
      const ids = fresh.map((line) => {
        const [task, ident, endpoint] = line.split("\t");
        return `${task}|${ident}|${endpoint}`;
      });
      const content = `Undelivered completions await relay:\n${fresh
        .map((line) => {
          const [task, , , eventLine] = line.split("\t");
          return `${task}: ${eventLine}`;
        })
        .join("\n")}`;
      const message = { customType: "fm-branch-merge", content, display: false };
      try {
        pi.sendMessage(message, { triggerTurn: true, deliverAs: "followUp" });
      } catch {
        return;
      }
      for (const id of ids) {
        inflightCompletions.add(id);
        redeliveryAttempted.add(id);
      }
      const bucket = pendingDeliveryContent.get(content) ?? [];
      bucket.push(...ids);
      pendingDeliveryContent.set(content, bucket);
    } catch {
      // Redelivery is best-effort; the durable ledger and the main drain
      // backstop retry anything this pass loses.
    }
  }

  // Main's runtime consumed a queued merge: a new turn starting consumes every
  // queued follow-up, and a user message streaming in consumes the one whose
  // content matches. Consumption retires only the in-flight marker - the
  // obligation itself discharges when main records the delivery receipt.
  function noteMainConsumption(consumedContent?: string): void {
    if (consumedContent === undefined) {
      inflightCompletions.clear();
      pendingDeliveryContent.clear();
      return;
    }
    const ids = pendingDeliveryContent.get(consumedContent);
    if (!ids) return;
    for (const id of ids) inflightCompletions.delete(id);
    pendingDeliveryContent.delete(consumedContent);
  }

  function recordSettledProviderError(detail: string): void {
    consecutiveProviderErrors += 1;
    if (consecutiveProviderErrors < PROVIDER_ERROR_LATCH_THRESHOLD && !providerRecovery) return;
    const previousCooldownMs = providerRecovery?.cooldownMs;
    const firstLatch = previousCooldownMs === undefined;
    const cooldownMs = firstLatch
      ? PROVIDER_REPROBE_BASE_MS
      : Math.min(PROVIDER_REPROBE_MAX_MS, previousCooldownMs * 2);
    branchBroken = detail;
    providerRecovery = {
      cooldownMs,
      retryNotBefore: Date.now() + cooldownMs,
      probeInFlight: false,
    };
    if (firstLatch) {
      deliverBranchHealthNote(
        "Supervision branch paused after repeated provider errors; main will handle wakes while it cools down.",
      );
    }
  }

  function recordDurableBranchReport(reportGeneration: number): void {
    if (reportGeneration !== generation) return;
    consecutiveProviderErrors = 0;
    const wasRecovering = providerRecovery !== null;
    branchBroken = "";
    providerRecovery = null;
    if (wasRecovering) {
      deliverBranchHealthNote("Supervision branch recovered after a successful cooldown probe.");
    }
  }

  function finishProviderProbe(probeGeneration: number): void {
    if (probeGeneration !== generation || !providerRecovery) return;
    providerRecovery.probeInFlight = false;
    if (branchBroken && providerRecovery.retryNotBefore <= Date.now()) {
      providerRecovery.retryNotBefore = Date.now() + providerRecovery.cooldownMs;
    }
  }

  function createReportTool(toolGeneration: number): ToolDefinition {
    return {
      name: "fm_branch_report",
      label: "Report supervision outcome",
      description:
        "Record the outcome of one handled fleet event: write it durably to the outcome store, then merge an append-only note into the captain-facing main conversation. verdict captain surfaces it to the captain in one turn; routine notes render unless silent marks a no-change heartbeat.",
      parameters: Type.Object({
        task: Type.String({ description: "The task id the event belongs to (or 'fleet' for fleet-wide events)" }),
        verdict: Type.Union([Type.Literal("routine"), Type.Literal("captain")], {
          description: "captain only for what a human must see; routine otherwise",
        }),
        summary: Type.String({
          description:
            "One or two sentences in captain outcome language; include the full https:// PR URL when a PR is involved",
        }),
        wake: Type.Optional(Type.String({ description: "The wake reason line this outcome answers" })),
        silent: Type.Optional(
          Type.Boolean({
            description:
              "True only when a fleet-wide heartbeat review found literally nothing worth reporting; omit or use false whenever any action was taken or any routine result is worth a note",
          }),
        ),
      }),
      execute: async (_toolCallId, params) => {
        const task = String((params as { task: unknown }).task || "").trim();
        const verdictRaw = String((params as { verdict: unknown }).verdict || "");
        let summary = String((params as { summary: unknown }).summary || "").trim();
        const wake = String((params as { wake?: unknown }).wake ?? "").trim();
        const silent = (params as { silent?: unknown }).silent === true;
        if (
          !task ||
          !summary ||
          (verdictRaw !== "routine" && verdictRaw !== "captain") ||
          (silent && (task !== "fleet" || verdictRaw !== "routine"))
        ) {
          return {
            content: [{ type: "text", text: "invalid report: task, verdict (routine|captain), and summary are required" }],
            details: undefined,
            isError: true,
          };
        }
        // A landing is a finished work product: it always reaches the captain,
        // with its link, whatever verdict the branch chose.
        const landedUrl = wakeLandings.get(task);
        const verdict: Verdict = landedUrl ? "captain" : verdictRaw as Verdict;
        if (landedUrl && !summary.includes(landedUrl)) summary = `${summary} ${landedUrl}`;
        const scopeRefusal = wakeScopeRefusal(task);
        if (scopeRefusal) {
          return { content: [{ type: "text", text: scopeRefusal }], details: undefined, isError: true };
        }
        return enqueueDelivery(async () => {
          if (!(await actingAsOwner(toolGeneration))) {
            return {
              content: [{ type: "text", text: "report refused: supervision session was replaced or lost lock ownership" }],
              details: undefined,
              isError: true,
            };
          }
          const appendArgs = ["append", "--task", task, "--verdict", verdict, "--summary", summary, "--silent", String(silent)];
          if (wake) appendArgs.push("--wake", wake);
          appendArgs.push("--advisory-gen", advisoryGeneration);
          if (wakeTaskScope && wakeTaskScope.rows.length > 0) {
            appendArgs.push("--advisory-wake-seqs", wakeTaskScope.rows.join(","));
          }
          const span = grantStatusSnapshot?.get(task);
          if (span) {
            // Cleanup removes the status log a worker or decision advisory is
            // re-checked against, which would suppress a landing's only note.
            const spanKind = wakeAdvisoryKind === "worker" ? "worker" : (span.advisoryKind ?? "status");
            appendArgs.push("--advisory-kind", landedUrl ? "status" : spanKind);
            appendArgs.push("--advisory-key", span.advisoryKey ?? "-");
            appendArgs.push("--advisory-endpoint", String(span.endpoint), "--advisory-ident", span.ident);
          }
          const appended = await runOutcomeScript(appendArgs);
          if (!appended.ok) {
            return {
              content: [{ type: "text", text: `outcome store append failed (nothing merged): ${appended.detail}` }],
              details: undefined,
              isError: true,
            };
          }
          // The outcome's covered span is the granting snapshot's endpoint for
          // the granted task - the same binding fm-branch-outcome.sh append
          // just recorded. Every undelivered
          // captain-facing event inside it (state recorded or pending) owes a
          // main turn, so the merge below takes the captain delivery shape
          // whenever the completions scan returns any.
          let completionIds: string[] = [];
          if (span) {
            const scan = await runOutcomeScript([
              "completions",
              "--task",
              task,
              "--status-ident",
              span.ident,
              "--through",
              String(span.endpoint),
            ]);
            if (scan.ok && scan.stdout) {
              completionIds = scan.stdout
                .split("\n")
                .filter((line) => /\t(?:pending|recorded)\t/.test(line))
                .map((line) => `${task}|${span.ident}|${line.split("\t", 1)[0]}`);
            }
          }
          const merged = await mergeIntoMain(toolGeneration, appended.stdout, task, verdict, summary, silent, completionIds);
          if (merged === false) {
            return {
              content: [{ type: "text", text: `recorded seq ${appended.stdout}, but merge refused after supervision replacement or lock loss` }],
              details: undefined,
              isError: true,
            };
          }
          durableReportRevision += 1;
          if (landedUrl) reportedLandings.add(task);
          return {
            content: [{
              type: "text",
              text: merged === "suppressed"
                ? `recorded seq ${appended.stdout}; advisory superseded before delivery - nothing merged`
                : `recorded seq ${appended.stdout} and merged [${verdict}] into main`,
            }],
            details: undefined,
          };
        });
      },
    };
  }

  // The belt-and-suspenders cache-key hook. OMP's native providerPromptCacheKey
  // option (set on createAgentSession) is the primary mechanism; this inline
  // extension additionally rewrites the provider payload's own prompt_cache_key
  // when it carries one, so the shared per-home key survives regardless of
  // which layer the provider client honors. Any payload without that field
  // passes through untouched.
  const cacheKeyExtension: ExtensionFactory = (branchPi: ExtensionAPI) => {
    branchPi.on("before_provider_request", (event) => {
      const payload = event.payload;
      if (payload && typeof payload === "object" && "prompt_cache_key" in payload) {
        return { ...(payload as Record<string, unknown>), prompt_cache_key: branchCacheKey };
      }
    });
  };

  async function createBranch(
    branchGeneration: number,
  ): Promise<{ session: AgentSession; sessionManager: SessionManager }> {
    // Resolved first, before any session file or prompt work: a model pin OMP
    // cannot honor must fail before this build leaves anything behind. Every
    // branch build goes through here on the first wake after a cold start, so
    // resolving the model and effort here makes the captain's current choices
    // authoritative whenever a fresh process creates or reopens the branch.
    const pinned = branchModelSelection();
    const effort = branchEffortSelection(pinned?.model);
    const prompt = await runCommandAsync("bash", [promptScript], {
      cwd: fmRoot,
      env: scriptEnv,
      maxBuffer: 4 * 1024 * 1024,
    });
    if (prompt.status !== 0 || !prompt.stdout || prompt.stdout.length < 1024) {
      throw new Error(
        `fm-branch-prompt.sh did not produce a usable branch prompt (status=${prompt.status ?? "none"}): ${(prompt.stderr || "").trim()}`,
      );
    }
    if (!(await actingAsOwner(branchGeneration))) throw new Error("supervision session was replaced or lost lock ownership");
    mkdirSync(sessionsDir, { recursive: true });
    let sessionManager: SessionManager | null = null;
    // Only this main session's own branch conversation is continued. The
    // recorded pointer is never reopened across a session boundary, so a
    // rebuild inside one session keeps today's thread while a new main
    // session always opens a new one (branchSessionGeneration).
    if (branchSessionGeneration === branchGeneration && branchSessionFile) {
      try {
        if (existsSync(branchSessionFile)) {
          sessionManager = await SessionManager.open(branchSessionFile, sessionsDir, undefined, { suppressBreadcrumb: true });
        }
      } catch {
        sessionManager = null;
      }
    }
    if (!sessionManager) {
      sessionManager = await SessionManager.inMemory(fmRoot).persistCopy({
        sessionDir: sessionsDir,
        suppressBreadcrumb: true,
      });
    }
    branchSessionGeneration = branchGeneration;
    branchSessionFile = sessionManager.getSessionFile() ?? "";
    if (!(await actingAsOwner(branchGeneration))) throw new Error("supervision session was replaced or lost lock ownership");
    const leaseHolderPid = ownedLockPid;
    // The operations seam is load-bearing: since OMP 18.3.0 the shim still
    // forwards the spawnHook's env into the native bash tool's execute, which
    // rejects it ("ready and env require a service name.") before spawning.
    // Executing through this runner keeps the injected actor env working on
    // 18.3.x and every earlier supported version alike.
    const bashTool = createBashToolDefinition(fmRoot, {
      operations: bashToolOperations,
      spawnHook: (context) => {
        if (activatedGeneration !== branchGeneration || !generationOwnsLockSync(branchGeneration)) {
          throw new Error("bash refused: supervision session was replaced or lost lock ownership");
        }
        return {
          ...context,
          // Loud accidental-override guard (captain-decided): the actor
          // variables are readonly inside the branch's own shell, so an
          // accidental in-shell reassignment fails loudly instead of silently
          // impersonating main. Confused-agent-grade by design; the threat
          // model lives in bin/fm-lease-lib.sh.
          command: `readonly FM_SUPERVISION_ACTOR FM_LEASE_HOLDER_PID
(
${context.command}
)`,
          env: {
            ...context.env,
            ...scriptEnv,
            FM_SUPERVISION_ACTOR: "branch",
            FM_LEASE_HOLDER_PID: leaseHolderPid,
          },
        };
      },
    });
    // Native OMP session build: the branch loads no project resources at all
    // (extensions off so it can never spawn its own branch; skills, context
    // files, and prompt templates off because they vary per home and would
    // destabilize the byte-stable prefix; MCP and LSP off). Its whole standing
    // context is the generator's prompt. Only the caller-supplied tools load,
    // and one belt-and-suspenders cache-key extension. The per-home
    // providerPromptCacheKey pins the shared cache key natively.
    const created = await createAgentSession({
      cwd: fmRoot,
      sessionManager,
      systemPrompt: prompt.stdout,
      disableExtensionDiscovery: true,
      extensions: [cacheKeyExtension],
      skills: [],
      contextFiles: [],
      promptTemplates: [],
      enableMCP: false,
      enableLsp: false,
      toolNames: [...BRANCH_TOOL_NAMES],
      restrictToolNames: true,
      allowRestrictedCustomTools: true,
      customTools: [bashTool as unknown as ToolDefinition, createReportTool(branchGeneration)],
      providerPromptCacheKey: branchCacheKey,
      providerPromptCacheKeySource: "explicit",
      // Main's live registry is the only read path to providers an extension
      // registered at run time; without it a pin or follow on such a provider
      // is invisible to a freshly discovered branch registry. The registry is
      // shared read-only - the branch never installs, converts, or overwrites
      // credentials or registrations.
      ...(mainModelRegistry ? { modelRegistry: mainModelRegistry } : {}),
      ...(pinned ? { model: pinned.model } : {}),
      ...(effort === undefined ? {} : { thinkingLevel: effort }),
    });
    if (!(await actingAsOwner(branchGeneration))) {
      try {
        await created.session.dispose();
      } catch {}
      throw new Error("supervision session was replaced or lost lock ownership");
    }
    try {
      writeFileSync(sessionPointer, `${sessionManager.getSessionFile()}\n`);
    } catch {
      // The pointer is a durable record of the branch's current conversation
      // for operators and for the effort picker's last-resort model lookup;
      // reopening reads the in-memory record above, so a failed write costs
      // neither the live session nor its replacement.
    }
    return { session: created.session, sessionManager };
  }

  async function ensureBranch(
    expectedGeneration: number,
    recoveryProbe = false,
  ): Promise<{ session: AgentSession; sessionManager: SessionManager }> {
    if (!(await actingAsOwner(expectedGeneration))) throw new Error("supervision session was replaced or lost lock ownership");
    if (branch) return branch;
    if (branchBroken && !(recoveryProbe && providerRecovery?.probeInFlight)) throw new Error(branchBroken);
    const created = await createBranch(expectedGeneration);
    if (!(await actingAsOwner(expectedGeneration))) {
      try {
        await created.session.dispose();
      } catch {}
      throw new Error("supervision session was replaced or lost lock ownership");
    }
    branch = created;
    return created;
  }

  async function flushMirror(session: AgentSession, expectedGeneration: number): Promise<void> {
    if (!(await actingAsOwner(expectedGeneration))) throw new Error("supervision session no longer owns the fleet lock");
    while (pendingMirror.length > 0) {
      const item = pendingMirror[0];
      if (!(await actingAsOwner(expectedGeneration))) throw new Error("supervision session no longer owns the fleet lock");
      await session.sendCustomMessage(
        { customType: "fm-main-mirror", content: `[${item.tag}] ${item.text}`, display: false },
        {},
      );
      if (!(await actingAsOwner(expectedGeneration))) throw new Error("supervision session was replaced during mirror delivery");
      pendingMirror.shift();
    }
    if (mirrorCollection.pendingCursor) {
      if (!(await actingAsOwner(expectedGeneration))) throw new Error("supervision session no longer owns the fleet lock");
      writeMirrorCursor(mirrorCollection.pendingCursor);
      mirrorCollection.pendingCursor = null;
    }
  }

  // A landing row the branch acknowledged without a report is gone from the
  // queue, so main would never learn of the merge: record and send it here. A
  // row still queued needs nothing, because the released grant returns it to
  // main. Returns every unreported landed task so the wake cannot settle.
  async function recoverUnreportedLandings(
    expectedGeneration: number,
    landings: readonly BranchLanding[],
  ): Promise<string[]> {
    const unreported = landings.filter(({ task }) => !reportedLandings.has(task));
    if (unreported.length === 0) return [];
    let queued = new Set<string>();
    try {
      queued = new Set(readFileSync(`${state}/.wake-queue`, "utf8").split(/\r?\n/).map((line) => line.split("\t")[1] ?? ""));
    } catch {
      // An unreadable queue proves nothing is left for main, so send the note.
    }
    for (const { task, url } of unreported.filter(({ seq }) => !queued.has(seq))) {
      const summary = `PR merged, but its cleanup was not reported; check whether the task is closed. ${url}`;
      await enqueueDelivery(async () => {
        if (!(await actingAsOwner(expectedGeneration))) return;
        const appended = await runOutcomeScript(["append", "--task", task, "--verdict", "captain", "--summary", summary, "--advisory-kind", "status"]);
        if (appended.ok) await mergeIntoMain(expectedGeneration, appended.stdout, task, "captain", summary, false);
      });
    }
    return unreported.map(({ task }) => task);
  }

  function enqueueWake(message: string, acceptedGeneration: number, recoveryProbe = false): Promise<void> {
    const delivery = branchChain
      .then(async () => {
        if (shuttingDown || acceptedGeneration !== generation) {
          throw new Error("supervision session was replaced before handling the accepted wake");
        }
        if (!(await enqueueDelivery(() => actingAsOwner(acceptedGeneration)))) {
          throw new Error("supervision session no longer owns the fleet lock");
        }
        const { session, sessionManager } = await ensureBranch(acceptedGeneration, recoveryProbe);
        await flushMirror(session, acceptedGeneration);
        if (!(await enqueueDelivery(() => actingAsOwner(acceptedGeneration)))) {
          throw new Error("supervision session no longer owns the fleet lock");
        }
        const heartbeat = /^heartbeat($|:)/.test(message);
        const scope = scopeForUnreadWake(state, heartbeat);
        // A newly-arrived main-owned check row never bounces this whole
        // recheck back to main - scopeForUnreadWake excludes it from
        // eligibleSeqs rather than vetoing the scan. A genuinely empty queue,
        // or one that simply has nothing (or nothing further) eligible for the
        // branch right now, is an ordinary quiet no-op - not a fault, so it is
        // never reported back to main. Only a scan scopeForUnreadWake itself
        // marks corrupted still falls back to main.
        if (scope.status === "empty" || (!scope.corrupted && scope.eligibleSeqs.length === 0)) return;
        if (scope.corrupted) {
          throw new Error("the unread wake queue could not be read safely");
        }
        const grantStatusEntries = scope.eligibleTasks.map((task) => captureTaskStatusSnapshot(state, task));
        if (grantStatusEntries.some((entry) => entry === null)) {
          throw new Error("could not capture a stable status snapshot for every granted task");
        }
        const stableGrantStatusEntries = grantStatusEntries as BranchStatusSnapshotEntry[];
        const grant = await writeEligibleRowsSnapshot(
          state,
          scope.eligibleSeqs,
          wakeGrantScript,
          String(acceptedGeneration),
          stableGrantStatusEntries,
        );
        if (grant === "main-owned") throw new Error("the wake rows are already claimed by main");
        if (grant !== "published") throw new Error("could not record the branch's eligible row snapshot");
        try {
          const publishedEntries = readFileSync(join(state, BRANCH_ELIGIBLE_STATUS_FILE), "utf8")
            .split(/\r?\n/)
            .filter(Boolean)
            .map((line) => {
              const [task, endpoint, ident] = line.split("\t");
              if (!task || !/^\d+$/.test(endpoint ?? "") || !/^\d+:\d+$/.test(ident ?? "")) throw new Error("invalid published status snapshot");
              return { task, endpoint: Number(endpoint), ident };
            });
          grantStatusSnapshot = new Map(
            publishedEntries.map((entry) => {
              const captured = stableGrantStatusEntries.find((candidate) => candidate.task === entry.task);
              return [entry.task, { ...entry, advisoryKind: captured?.advisoryKind, advisoryKey: captured?.advisoryKey }];
            }),
          );
          if (grantStatusSnapshot.size !== stableGrantStatusEntries.length) throw new Error("published status snapshot is incomplete");
        } catch {
          throw new Error("could not read the published status snapshot");
        }
        // A row can still arrive between this re-check and the model starting
        // the drain; that residual is accepted by the confused-agent-grade boundary.
        const reportRevisionBeforePrompt = durableReportRevision;
        const entryOffset = sessionManager.getEntries().length;
        wakeTaskScope = heartbeat ? null : { rows: [...scope.eligibleSeqs], tasks: new Set(scope.eligibleTasks) };
        // A stale-pane wake produces stopped-worker advisories; every other
        // reason lets the outcome store derive the advisory kind from the
        // covered status span (issue #74).
        wakeAdvisoryKind = /^stale[ :]/.test(message) ? "worker" : "";
        reportedLandings.clear();
        wakeLandings = new Map(scope.landings.map(({ task, url }) => [task, url]));
        try {
          await session.prompt(
            `FIRSTMATE SUPERVISION WAKE: ${message}\n\nHandle this per your operating procedure. Do not finish this turn until you have completed, in order: fm_branch_report, the exact WAKE_ACK_REQUIRED command, and release of every task lease you claimed.`,
          );
        } catch (error) {
          if (acceptedGeneration === generation) {
            const detail = `supervision branch provider rejected prompt: ${error instanceof Error ? error.message : String(error)}`;
            recordSettledProviderError(detail);
          }
          throw error;
        } finally {
          wakeTaskScope = null;
          wakeAdvisoryKind = "";
          wakeLandings = new Map();
        }
        const unreportedLandings = await recoverUnreportedLandings(acceptedGeneration, scope.landings);
        const providerError = settledPromptProviderError(sessionManager, entryOffset);
        if (providerError) {
          const detail = `supervision branch provider failed after construction: ${providerError}`;
          if (acceptedGeneration === generation) {
            recordSettledProviderError(detail);
          }
          throw new Error(detail);
        }
        if (durableReportRevision <= reportRevisionBeforePrompt) {
          throw new Error("supervision branch prompt settled but produced no durable outcome for its claimed wake rows");
        }
        if (unreportedLandings.length > 0) {
          throw new Error(`supervision branch prompt settled without reporting the merged PR of ${unreportedLandings.join(", ")}`);
        }
        // Per-completion coverage: every granted completion must be discharged
        // by a report (recorded) or a delivery receipt (delivered). A pending
        // row means the branch acknowledged a completion it never reported and
        // no receipt covers, so the wake can never settle silently.
        for (const [task, entry] of grantStatusSnapshot ?? new Map<string, BranchStatusSnapshotEntry>()) {
          // A reported landing whose cleanup ran has no status log left to scan.
          if (reportedLandings.has(task) && !existsSync(`${state}/${task}.status`)) continue;
          const scan = await enqueueDelivery(() =>
            runOutcomeScript([
              "completions",
              "--task",
              task,
              "--status-ident",
              entry.ident,
              "--through",
              String(entry.endpoint),
            ]),
          );
          if (!scan.ok || /\tpending\t/.test(scan.stdout)) {
            throw new Error(
              `supervision branch prompt settled but left an undelivered granted completion for ${task}: a report or delivery receipt is required before the wake can settle`,
            );
          }
        }
        recordDurableBranchReport(acceptedGeneration);
        if (!(await releaseEligibleRowsSnapshot(state, wakeGrantScript, String(acceptedGeneration)))) {
          throw new Error("could not release the branch's settled wake-row grant");
        }
        grantStatusSnapshot = null;
        await deliverPendingCompletions(acceptedGeneration);
      })
      .catch(async (error: unknown) => {
        grantStatusSnapshot = null;
        await releaseEligibleRowsSnapshot(state, wakeGrantScript, String(acceptedGeneration));
        throw error;
      })
      .finally(() => {
        if (recoveryProbe) finishProviderProbe(acceptedGeneration);
      });
    branchChain = delivery.catch(() => {});
    return delivery;
  }

  // A new main turn consumes every queued follow-up merge; a user message
  // streaming in consumes the merge whose content matches. Either way the
  // in-flight marker retires so the redelivery pass does not re-send a merge
  // main already has.
  pi.on?.("before_agent_start", () => {
    noteMainConsumption();
  });
  pi.on?.("message_start", (event) => {
    if (event.message.role !== "user") return;
    const content = event.message.content;
    let text = "";
    if (typeof content === "string") {
      text = content;
    } else if (Array.isArray(content)) {
      const parts: string[] = [];
      for (const part of content) {
        if (
          typeof part === "object" &&
          part !== null &&
          "type" in part &&
          part.type === "text" &&
          "text" in part &&
          typeof part.text === "string"
        ) {
          parts.push(part.text);
        }
      }
      text = parts.join("\n");
    }
    if (text) noteMainConsumption(text);
  });

  function enqueueMirrorFlush(): void {
    if (!branch || pendingMirror.length === 0) return;
    const flushGeneration = generation;
    const flushSession = branch.session;
    branchChain = branchChain
      .then(async () => {
        if (!(await actingAsOwner(flushGeneration))) return;
        await flushMirror(flushSession, flushGeneration);
      })
      .catch(() => {
        // Mirror items stay queued in pendingMirror on failure; the next wake
        // or flush retries them in order.
      });
  }

  pi.events?.on?.(FM_BRANCH_DISPATCH_EVENT, (data) => {
    const offer = data as BranchDispatchOffer;
    if (!offer || typeof offer.accept !== "function") return;
    // Check eligibility before ownership activation so an out-of-scope wake
    // gets neither branch routing nor branch-owned state/lease cleanup side
    // effects.
    if (!offerEligible(offer)) return;
    if (!generationOwnsLockSync(generation)) return; // cold start pre-lock, secondary session, or shutdown
    if (afkActive()) return; // the away daemon owns supervision while afk
    const recoveryProbe = Boolean(
      branchBroken &&
        providerRecovery &&
        !providerRecovery.probeInFlight &&
        Date.now() >= providerRecovery.retryNotBefore,
    );
    if (branchBroken && !recoveryProbe) return; // main owns every wake inside the cooldown window
    if (recoveryProbe && providerRecovery) providerRecovery.probeInFlight = true;
    offer.accept(enqueueWake(offer.message, generation, recoveryProbe));
  });

  pi.on?.("agent_start", () => {
    mainStreaming = true;
  });
  pi.on?.("agent_end", () => {
    mainStreaming = false;
  });

  // Mirror at main's turn_end: snapshot this turn's dialog synchronously -
  // ctx is not valid after the handler returns - then queue the
  // ownership-gated push and flush on the serialized branch chain without
  // awaiting it, so a busy delivery chain never holds main's turn end behind
  // OMP's 30 s handler cap. The batch still lands before any later wake
  // through that same chain, and the durable cursor still advances only in
  // flushMirror after the complete batch reaches the branch. A generation
  // change or lost ownership drops the batch, and the chain containment
  // below swallows the drop so no rejection escapes the handler.
  pi.on?.("turn_end", (event, ctx) => {
    rememberMainContext(ctx);
    const turnGeneration = generation;
    const completedReply = event.message;
    let snapshotFile: string;
    let snapshotEntries: Array<{ type: string }>;
    try {
      const manager = ctx.sessionManager as ReadonlyEntries | undefined;
      if (!manager || typeof manager.getSessionFile !== "function" || typeof manager.getEntries !== "function") return;
      snapshotFile = manager.getSessionFile() ?? "";
      snapshotEntries = manager.getEntries().slice();
    } catch {
      return;
    }
    const snapshotManager: ReadonlyEntries = {
      getSessionFile: () => snapshotFile,
      getEntries: () => snapshotEntries,
    };
    branchChain = branchChain
      .then(async () => {
        if (turnGeneration !== generation) return;
        if (!(await enqueueDelivery(() => actingAsOwner(turnGeneration)))) return;
        if (turnGeneration !== generation) return;
        let items: MirrorItem[];
        try {
          items = collectMainDialog(snapshotManager, mirrorCollection, completedReply);
        } catch {
          return;
        }
        if (items.length > 0) pendingMirror.push(...items);
        enqueueMirrorFlush();
      })
      .catch(() => {
        // A dropped batch must never reject the chain or the handler.
      });
  });

  // A synchronous live handoff from a branch, or hung-branch takeover, remains
  // out of scope (see docs/omp-supervision-branch.md). Terminal quit fires
  // session_shutdown and never a start.
  // session_start arms a fresh process. session_switch is the OMP replacement
  // boundary (/new, /resume, /fork, reload): the primary adapter retires and
  // re-arms its watcher generation around it, and here the same boundary is
  // what makes the branch conversation NEW for the new main session - the
  // recorded branch session belongs to the previous generation, so the next
  // wake builds a new one rather than reopening a thread whose accumulated
  // memory would compete with today's supervision prompt. The mirror re-anchors
  // with it, so the fresh branch receives the dialog of the main session it is
  // supervising from that session's start.
  const armSessionBoundary = (ctx?: ExtensionContext): void => {
    if (ctx) rememberMainContext(ctx);
    shuttingDown = false;
    branchBroken = "";
    consecutiveProviderErrors = 0;
    providerRecovery = null;
    generation += 1;
    pendingMirror.length = 0;
    grantStatusSnapshot = null;
    inflightCompletions.clear();
    pendingDeliveryContent.clear();
    redeliveryAttempted.clear();
    mirrorCollection.collectAnchor = null;
    mirrorCollection.pendingCursor = null;
    mirrorCollection.unpersistedReplies.clear();
    mirrorCollection.reanchor = true;
    // The previous generation's branch conversation is never reopened; drop the
    // live handle so nothing queued after this boundary can reuse it. In-flight
    // chain work bound to the old generation cancels itself on its rechecks.
    const stale = branch;
    branch = null;
    if (stale) {
      stale.session.beginDispose();
      void stale.session.dispose().catch(() => {
        // Already gone.
      });
    }
  };

  pi.on?.("session_start", (_event, ctx) => {
    armSessionBoundary(ctx);
    const startedGeneration = generation;
    // Same nonblocking treatment as turn_end: eagerly activating ownership
    // here only warms the one-time per-generation marker/lease work, so it
    // queues behind the chain instead of holding the handler past the cap.
    void enqueueDelivery(() => actingAsOwner(startedGeneration)).catch(() => {
      // Activation failure leaves ownership unevaluated; the next boundary
      // re-evaluates it lazily exactly as before.
    });
  });

  pi.on?.("session_switch", (_event, ctx) => {
    armSessionBoundary(ctx);
  });

  // Terminal quit: latch shutdown so no further wake or mirror turn starts. No
  // synchronous lock-based settlement runs here. Mid-flight ownership handoff
  // from a live or hung branch is deliberately out of scope: it would have to
  // acquire the shared wake-queue and lease-command locks the branch's own
  // in-flight work may hold, which can block the whole single-threaded process
  // (docs/omp-supervision-branch.md). On terminal quit the process is ending
  // anyway - its branch leases and wake-grant rows go stale on death and are
  // swept - and a hung branch is recovered by killing the process and letting a
  // fresh one re-arm, never by a live takeover.
  pi.on?.("session_shutdown", () => {
    shuttingDown = true;
    generation += 1;
    pendingMirror.length = 0;
    mirrorCollection.collectAnchor = null;
    mirrorCollection.pendingCursor = null;
    mirrorCollection.unpersistedReplies.clear();
    mirrorCollection.reanchor = true;
    const stale = branch;
    branch = null;
    if (stale) {
      stale.session.beginDispose();
      void stale.session.dispose().catch(() => {
        // Already gone.
      });
    }
  });

  // OMP keeps /model and its own thinking selector for the captain's own
  // conversation and exposes no hook an extension can open, so this is the
  // smallest supported equivalent: main's own registry (available models with
  // configured credentials) for the model step, then the branch model's
  // supported levels for the effort step, with no parallel Firstmate catalog.
  // Both steps use OMP's portable ctx.ui.select dialog. Pinning the branch only
  // writes the pin file: it never calls setModel (so it never moves main's own
  // conversation) and never swaps the live branch. A saved pin takes effect at
  // the next branch build and leaves an already-running branch unchanged because
  // mid-flight model/effort change is out of scope
  // (docs/omp-supervision-branch.md).
  pi.registerCommand?.("supervision-model", {
    description: "Pick the model and reasoning effort Firstmate's OMP supervision branch uses, or follow main's.",
    handler: async (_args, ctx) => {
      rememberMainContext(ctx);
      const pin = readModelPin();
      const current = pin ? `${pin.provider}/${pin.modelId}` : "follows main";
      const followMain = `Follow main${ctx.model ? ` (${modelLabel(ctx.model)})` : ""}`;
      let available: string[];
      try {
        available = ctx.modelRegistry
          .getAvailable()
          .filter((model) => ctx.modelRegistry.hasConfiguredAuth(model))
          .map(modelLabel);
      } catch (error) {
        ctx.ui.notify(
          `Could not read the supervision branch models: ${error instanceof Error ? error.message : String(error)}`,
          "error",
        );
        return;
      }
      const items = buildBranchModelItems(followMain, available, pin ? `${pin.provider}/${pin.modelId}` : null);
      const picked = await pickFromItems(ctx, `Supervision branch model (now: ${current})`, items);
      if (picked === undefined) return; // cancelled: the current choice stands
      let branchModel: BranchModel | undefined;
      try {
        if (picked === FOLLOW_MAIN_VALUE) {
          clearPinFile(modelPinFile);
        } else {
          const separator = picked.indexOf("/");
          if (separator <= 0 || separator >= picked.length - 1) throw new Error(`invalid model selection: ${picked}`);
          branchModel = preparePinnedBranchModel({ provider: picked.slice(0, separator), modelId: picked.slice(separator + 1) }).model;
          writePinFile(modelPinFile, picked);
        }
      } catch (error) {
        ctx.ui.notify(
          `Could not apply or save the supervision branch model: ${error instanceof Error ? error.message : String(error)}`,
          "error",
        );
        return;
      }
      let modelReport: { message: string; warning: boolean };
      if (picked !== FOLLOW_MAIN_VALUE) {
        modelReport = { message: `Supervision branch model pinned to ${picked}; it takes effect at the next branch build.`, warning: false };
      } else {
        // Clearing the pin only follows main if main's model can actually be
        // applied to the branch; say what will really happen at the next build.
        const following = mainModel ? resolveBranchModel(mainModel.provider, mainModel.id) : null;
        if (following?.ok) branchModel = following.selection.model;
        modelReport = following?.ok
          ? { message: `Supervision branch will follow main's model (${modelLabel(following.selection.model)}) at the next branch build.`, warning: false }
          : {
              message: `Supervision branch pin cleared, but main's model could not be applied (${following ? following.reason : "main's model is not known yet"}); it will retry at the next branch build.`,
              warning: true,
            };
      }

      // The model choice is already persisted, so a failing effort step must
      // never swallow it: the pin still stands and the captain still hears what
      // was saved and what was not. Neither choice touches the branch already
      // running for this session - both apply at the next branch build.
      let effortReport: { message: string; warning: boolean };
      try {
        effortReport = await pickBranchEffort(ctx, branchModel);
      } catch (error) {
        effortReport = {
          message: `The effort step failed (${error instanceof Error ? error.message : String(error)}); the branch keeps its current effort pin.`,
          warning: true,
        };
      }
      ctx.ui.notify(
        `${modelReport.message} ${effortReport.message}`,
        modelReport.warning || effortReport.warning ? "warning" : "info",
      );
    },
  });

  // Step one of /supervision-model, over OMP's portable select dialog. The rows
  // and their order (follow-main first, current marked) come from
  // lib/fm-branch-model-picker.ts; the dialog itself is OMP's own. Returns the
  // chosen item's value, or undefined when the captain cancels.
  async function pickFromItems(
    ctx: ExtensionCommandContext,
    title: string,
    items: ReturnType<typeof buildBranchModelItems>,
  ): Promise<string | undefined> {
    const labels = items.map((item) => (item.description ? `${item.label} (${item.description})` : item.label));
    const picked = await ctx.ui.select(title, labels);
    if (picked === undefined) return undefined;
    const index = labels.indexOf(picked);
    return index >= 0 ? items[index]?.value : undefined;
  }

  // Step two of /supervision-model, shown after the model pick and driven by
  // OMP's effort catalog for the model the branch will now use, so the menu is
  // the branch's own pinnable levels and keeps no parallel Firstmate catalog.
  // Cancelling leaves the current effort choice standing; the model pick
  // already made is still applied.
  async function pickBranchEffort(
    ctx: ExtensionCommandContext,
    selectedModel: BranchModel | undefined,
  ): Promise<{ message: string; warning: boolean }> {
    const branchModel = selectedModel;
    const currentPin = readEffortPin();
    const current = currentPin ?? "follows main";
    const main = mainEffort();
    const followMainEffort = `Follow main${main ? ` (${main})` : ""}`;
    const picked = await ctx.ui.select(`Supervision branch effort (now: ${current})`, [followMainEffort, ...BRANCH_EFFORT_LEVELS]);
    if (picked === undefined) {
      return { message: describeBranchEffort(currentPin, branchModel), warning: branchModel === undefined };
    }
    try {
      if (picked === followMainEffort) {
        clearPinFile(effortPinFile);
      } else if (isBranchEffort(picked)) {
        writePinFile(effortPinFile, picked);
      } else {
        throw new Error(`invalid effort selection: ${picked}`);
      }
    } catch (error) {
      return {
        message: `The effort choice could not be saved (${error instanceof Error ? error.message : String(error)}). ${describeBranchEffort(currentPin, branchModel)}`,
        warning: true,
      };
    }
    return { message: describeBranchEffort(readEffortPin(), branchModel), warning: branchModel === undefined };
  }

  // Reports the effort the branch will actually run at, never the raw choice:
  // OMP clamps a level the branch's model does not support, and an unpinned
  // branch follows main's own effort only when it can be determined.
  function describeBranchEffort(pin: BranchEffort | null, branchModel: BranchModel | undefined): string {
    if (!branchModel) {
      return "The effort level the branch will run at cannot be determined because its effective model could not be resolved.";
    }
    const chosen = pin ?? mainEffort();
    if (chosen === undefined) {
      return "Effort follows main, whose own effort is not known yet, so the branch keeps the effort its own session recorded until the next branch build.";
    }
    const applied = clampThinkingLevel(branchModel, chosen);
    if (pin === null) return `Effort follows main (${applied}).`;
    return applied === pin ? `Effort: ${pin}.` : `Effort: ${pin}, which this model runs at ${applied}.`;
  }

  pi.registerTool?.({
    name: "fm_branch_outcomes",
    label: "Read supervision branch outcomes",
    description:
      "Read the durable outcome store of the supervision branch: what fleet events it handled, each verdict, and each summary. Use when the captain asks what happened in the fleet.",
    parameters: Type.Object({
      recent: Type.Optional(Type.Number({ description: "How many most-recent outcomes to read (default 20)" })),
    }),
    execute: async (_toolCallId, params) => {
      const recentRaw = (params as { recent?: unknown }).recent;
      const recent = typeof recentRaw === "number" && recentRaw >= 1 ? String(Math.floor(recentRaw)) : "20";
      const listed = await enqueueDelivery(() => runOutcomeScript(["list", "--recent", recent]));
      if (!listed.ok) {
        return {
          content: [{ type: "text", text: `could not read the outcome store: ${listed.detail}` }],
          details: undefined,
          isError: true,
        };
      }
      return {
        content: [{ type: "text", text: listed.stdout || "(no branch outcomes recorded)" }],
        details: undefined,
      };
    },
  });
  void markLoaded();
}
