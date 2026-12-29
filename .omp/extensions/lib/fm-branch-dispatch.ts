import { randomUUID } from "node:crypto";
import { existsSync, lstatSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runCommandAsync } from "./fm-async-exec.ts";

// Shared wake-dispatch handshake between the OMP watcher adapter (the
// dispatcher) and the supervision-branch extension (the handler), carried over
// pi.events so neither extension imports the other.
//
// Contract: the watcher builds one offer per actionable wake and emits it on
// FM_BRANCH_DISPATCH_EVENT. A live, enabled branch extension calls accept()
// SYNCHRONOUSLY inside its handler (the event bus invokes handlers
// synchronously up to their first await), so after emit returns the watcher
// reads `accepted`: true means the branch owns handling the wake, and its
// settlement promise keeps the watcher outcome pending until handling finishes
// or rejects back to the watcher's consumption-acknowledged main path; false
// means no branch took it and the watcher delivers to main exactly as it did
// before the branch existed. Watcher-failure alarms are never offered - only
// main can repair the watcher cycle (fm_watch_arm_pi lives on main).

export const FM_BRANCH_DISPATCH_EVENT = "fm-branch-supervision:dispatch";

// Prefix of every routine fm-branch-merge note. A merge without it is a
// captain-facing delivery whose follow-up main turn is itself the
// captain-visible outcome (docs/omp-supervision-branch.md).
export const MERGE_NOTE_BOAT = "⛵";

/** One granted merge-landed row: the task to clean up and its merged PR. */
export interface BranchLanding {
  seq: string;
  task: string;
  url: string;
}

export type UnreadWakeScopeStatus = "safe" | "empty" | "unsafe";

export interface UnreadWakeScope {
  status: UnreadWakeScopeStatus;
  eligible: boolean;
  /** Exact project values touched by the currently eligible rows (context only). */
  projects: string[];
  /**
   * The exact durable-queue sequence numbers this scan proved safe for the
   * branch to drain and acknowledge right now (docs/omp-supervision-branch.md
   * "Per-actor acknowledgement" - the single owner of the consume contract
   * bin/fm-wake-drain.sh implements against this list). Empty whenever
   * `eligible` is false.
   */
  eligibleSeqs: string[];
  /** Exact task ids named by the signal, stale, or merge-landed rows granted to the branch. */
  eligibleTasks: string[];
  /** The merge-landed rows among eligibleSeqs, at most one per task; a second stays on main. */
  landings: BranchLanding[];
  /**
   * True only when this scan itself is untrustworthy: the queue or its
   * metadata could not be read, a line fails the structural tab-field check,
   * or an unresolvable signal/stale row was found. False whenever the scan
   * completed cleanly and simply found nothing (or nothing further) eligible
   * for the branch right now: status "unsafe" with corrupted false is the
   * ordinary "ordinary main-only content, nothing here for the branch" case,
   * not a fault, and callers should treat it as ordinary absence rather than
   * escalating. A check row is never a source of corruption in either mode.
   */
  corrupted: boolean;
  /**
   * The exact "key" field of every decision-owned signal or stale row this
   * scan excluded. Signal rows are marked by bin/fm-watch.sh; stale rows are
   * decision-owned when their task has an open needs-decision or its current
   * declaration is captain-held. fm-primary-omp.ts cross-references these
   * keys against the current trigger so its entire coalesced batch is forced
   * to main.
   */
  needsDecisionKeys: string[];
  taskByWakeKey: Record<string, string>;
}

const EMPTY_SCOPE: UnreadWakeScope = { status: "empty", eligible: false, projects: [], eligibleSeqs: [], eligibleTasks: [], landings: [], corrupted: false, needsDecisionKeys: [], taskByWakeKey: {} };
const UNSAFE_SCOPE: UnreadWakeScope = { status: "unsafe", eligible: false, projects: [], eligibleSeqs: [], eligibleTasks: [], landings: [], corrupted: true, needsDecisionKeys: [], taskByWakeKey: {} };

// scopeForUnreadWake is the single owner of branch-eligibility classification
// (docs/omp-supervision-branch.md "Components and their owners" and
// "Per-actor acknowledgement"). bin/fm-wake-drain.sh never reclassifies a row
// itself - it only consumes the exact sequence-number snapshot this function
// (via writeEligibleRowsSnapshot) hands it.
//
// A check-kind row - Relay mentions, credential/auth failures, CI results, and
// every other legitimately main-only class - never vetoes a scan in either
// mode. It is simply excluded from eligibleSeqs and left queued for main, which
// is woken for it on that check's own watcher cycle, so nothing starves by
// being left behind.
//
// One check row is granted: the merge-landed row bin/fm-merge-outcome-lib.sh
// publishes, whose remaining work is task cleanup. landingForCheckRow owns
// which of those rows qualify, and landedTaskOfTrigger names the watcher
// trigger that belongs to one. Every other check trigger stays on main.
//
// A signal row whose payload is "needs-decision:"-prefixed, or a stale row
// for a task with an open needs-decision or a current captain-held declaration,
// gets the identical treatment: excluded from eligibleSeqs, never a scan veto,
// and forced to main on its own triggering close (fm-primary-omp.ts's
// offerWakeToBranch). Heartbeat handling remains independent.
//
// That applies to a heartbeat review too, and it is the whole point: a
// heartbeat used to be deferred to main merely because some unrelated check
// row happened to be sitting unread, which put a routine fleet review in the
// captain's chat for a reason that had nothing to do with the fleet. A
// permanently main-owned row is not fleet context the branch is missing, so it
// no longer rides the heartbeat into main (docs/omp-supervision-branch.md
// "Heartbeat routing").
//
// The heartbeat's all-or-nothing contract is unchanged in what it actually
// guarantees: a heartbeat review takes EVERY branch-ownable unread row or none
// of them. An unresolvable signal/stale row (unmapped project) still vetoes the
// whole scan in both modes, because that is a data/metadata problem this
// function cannot safely reason past, not an ordinary main-only event - though
// that veto is recorded and the scan continues so the returned needsDecisionKeys
// and taskByWakeKey stay complete for the caller's main-routing cross-reference.
// A row this repo's fm_wake_append could never have produced (an unknown kind, or a
// line that fails the structural tab-field check) also still vetoes the whole
// scan - that is queue corruption, not an everyday mixed queue.
function statusLineVerb(line: string): string {
  const beforeColon = line.split(":", 1)[0].split("[", 1)[0].trim();
  const words = beforeColon.split(/\s+/);
  if (!words.some((word) => word.startsWith("corr="))) return beforeColon;
  return words.filter((word, index) => index === 0 || !/^corr=[0-9a-f]{16}$/i.test(word)).join(" ");
}

function decisionKey(line: string): string | null {
  const colon = line.indexOf(":");
  const beforeColon = colon < 0 ? line : line.slice(0, colon);
  const beforeMatch = beforeColon.match(/\[key=([^\]]*)\]/);
  const noteMatch = beforeMatch || colon < 0 ? null : line.slice(colon + 1).trimStart().match(/^\[key=([^\]]*)\]/);
  const key = (beforeMatch ?? noteMatch)?.[1] ?? "default";
  return /^[A-Za-z0-9._-]+$/.test(key) ? key : null;
}

function statusLineNote(line: string): string {
  const colon = line.indexOf(":");
  if (colon < 0) return line;
  const note = line.slice(colon + 1).trimStart();
  if (/\[key=[^\]]*\]/.test(line.slice(0, colon))) return note;
  const match = note.match(/^\[key=([A-Za-z0-9._-]+)\]/);
  return match ? note.slice(match[0].length).trimStart() : note;
}

interface StaleDecisionCacheEntry {
  version: string;
  config: string;
  decisionOwned: boolean;
}

const staleDecisionCache = new Map<string, StaleDecisionCacheEntry>();

function statusFileVersion(path: string): string | null {
  try {
    const stat = lstatSync(path);
    if (stat.isSymbolicLink()) throw new Error("status path is a symbolic link");
    return `${stat.dev}:${stat.ino}:${stat.size}:${stat.mtimeMs}:${stat.ctimeMs}`;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return null;
    throw error;
  }
}

function hasOpenNeedsDecision(
  lines: readonly string[],
  resolveVerb: string,
  heldVerb: string,
  reservedPrefixes: readonly string[],
): boolean {
  const open = new Map<string, "needs-decision" | "blocked">();
  for (const line of lines) {
    const verb = statusLineVerb(line);
    if (!["needs-decision", "blocked", resolveVerb, heldVerb].includes(verb)) continue;
    const key = decisionKey(line);
    if (!key) continue;
    const note = statusLineNote(line);
    const reservedPrefix = reservedPrefixes.find((prefix) => key.startsWith(prefix));
    if (reservedPrefix && !(note.startsWith(reservedPrefix) && note.slice(reservedPrefix.length).includes(":"))) continue;
    if (verb === "needs-decision" || verb === "blocked") open.set(key, verb);
    else open.delete(key);
  }
  return [...open.values()].includes("needs-decision");
}

// The watcher's close for a merge poll that found its PR merged.
export function landedTaskOfTrigger(message: string): string {
  return /^check: (?:[^\n]*\/)?([^/\s]+)\.check\.sh: merged$/.exec(message.trim())?.[1] ?? "";
}

// The landing a check row carries when the branch may clean up after it, else
// null. The branch never posts outside the home, so a task that still owes a
// linked requester its final reply stays on main, as do scouts, second mates'
// landing records, and tasks this home no longer has a record or status for.
function landingForCheckRow(fields: readonly string[], meta: ReadonlyMap<string, readonly string[]>): BranchLanding | null {
  const match = /^check: merge landed: (\S+) (https:\/\/\S+)$/.exec(fields[4]);
  if (!match || fields[3] !== `merged-${match[1]}-${match[2]}`) return null;
  const lines = meta.get(match[1]);
  if (!lines?.includes("kind=ship")) return null;
  if (lines.some((line) => /^(?:ext|x)_request=./.test(line))) return null;
  return { seq: fields[1], task: match[1], url: match[2] };
}

export function scopeForUnreadWake(state: string, heartbeat: boolean): UnreadWakeScope {
  let queue = "";
  try {
    queue = readFileSync(`${state}/.wake-queue`, "utf8");
  } catch {
    return UNSAFE_SCOPE;
  }

  const rows = queue.split(/\r?\n/).filter((line) => line.length > 0);
  if (rows.length === 0) return EMPTY_SCOPE;

  const projects = new Set<string>();
  const metadata = new Map<string, string>();
  const taskByKey = new Map<string, string>();
  const metaLines = new Map<string, readonly string[]>();
  try {
    for (const name of readdirSync(state)) {
      if (!name.endsWith(".meta")) continue;
      const task = name.slice(0, -5);
      const fields = readFileSync(`${state}/${name}`, "utf8").split(/\r?\n/);
      metaLines.set(task, fields);
      const project = fields.find((line) => line.startsWith("project="))?.slice(8) ?? "";
      const window = fields.find((line) => line.startsWith("window="))?.slice(7) ?? "";
      if (project) {
        metadata.set(task, project);
        taskByKey.set(task, task);
        taskByKey.set(`${task}.status`, task);
        taskByKey.set(`${task}.turn-ended`, task);
        if (window) {
          metadata.set(window, project);
          taskByKey.set(window, task);
        }
      }
    }
  } catch {
    return UNSAFE_SCOPE;
  }

  const eligibleSeqs: string[] = [];
  const eligibleTasks = new Set<string>();
  const needsDecisionKeys: string[] = [];
  const landings: BranchLanding[] = [];
  const decisionOwnership = new Map<string, boolean>();
  let vetoed = false;
  const resolveVerb = process.env.FM_CLASSIFY_RESOLVE_VERB || "resolved";
  const heldVerb = process.env.FM_CLASSIFY_CAPTAIN_HELD_VERB || "captain-held";
  const reservedPrefixes = (process.env.FM_CLASSIFY_RESERVED_KEY_PREFIXES || "pending-reply-")
    .split(/\s+/)
    .filter(Boolean);
  const decisionConfig = `${resolveVerb}${heldVerb}${reservedPrefixes.join("")}`;
  // Whether the task has an open needs-decision or a current captain-held
  // declaration; null when its status could not be read safely.
  const decisionOwned = (task: string): boolean | null => {
    const statusPath = `${state}/${task}.status`;
    const known = decisionOwnership.get(statusPath);
    if (known !== undefined) return known;
    let owned = false;
    try {
      const version = statusFileVersion(statusPath);
      const cached = staleDecisionCache.get(statusPath);
      if (!version) {
        staleDecisionCache.delete(statusPath);
      } else if (cached?.version === version && cached.config === decisionConfig) {
        owned = cached.decisionOwned;
      } else {
        const statusLines = readFileSync(statusPath, "utf8").split(/\r?\n/).filter((line) => /\S/.test(line));
        if (statusFileVersion(statusPath) !== version) return null;
        owned = hasOpenNeedsDecision(statusLines, resolveVerb, heldVerb, reservedPrefixes) ||
          statusLineVerb(statusLines.at(-1) ?? "") === heldVerb;
        staleDecisionCache.set(statusPath, { version, config: decisionConfig, decisionOwned: owned });
        if (staleDecisionCache.size > 512) {
          staleDecisionCache.delete(staleDecisionCache.keys().next().value!);
        }
      }
    } catch {
      return null;
    }
    decisionOwnership.set(statusPath, owned);
    return owned;
  };
  for (const line of rows) {
    const fields = line.split("\t");
    if (fields.length < 5 || !/^[0-9]+$/.test(fields[1])) {
      if (fields[2] === "signal" && fields[3] && /^needs-decision:/.test(fields[4] ?? "")) {
        needsDecisionKeys.push(fields[3]);
      }
      vetoed = true;
      continue;
    }
    const seq = fields[1];
    const kind = fields[2];
    const key = fields[3];
    if (kind === "heartbeat") {
      if (heartbeat) eligibleSeqs.push(seq);
      continue;
    }
    if (kind === "check") {
      // Main-owned unless it is a landing the branch may clean up after:
      // otherwise excluded from what the branch may claim, never a reason to
      // reject the rest of the queue and never a reason to send an
      // otherwise-eligible heartbeat review to main. A held or decision-owned
      // task, or one whose status cannot be read, keeps its landing on main.
      const landing = landingForCheckRow(fields, metaLines);
      const landedProject = landing ? metadata.get(landing.task) : undefined;
      if (!landing || !landedProject) continue;
      if (landings.some(({ task }) => task === landing.task)) continue;
      if (!existsSync(`${state}/${landing.task}.status`) || decisionOwned(landing.task) !== false) continue;
      landings.push(landing);
      projects.add(landedProject);
      eligibleTasks.add(landing.task);
      eligibleSeqs.push(seq);
      continue;
    }
    let project = "";
    let task = "";
    if (kind === "signal") {
      const payload = fields[4] ?? "";
      if (/^needs-decision:/.test(payload)) {
        // Main-owned exactly like a check-kind row above: a needs-decision
        // status append surfaced through the actionable signal path is
        // excluded from what the branch may claim without vetoing the scan
        // (docs/omp-supervision-branch.md "Components and their owners").
        needsDecisionKeys.push(key);
        continue;
      }
      task = key.replace(/\.(?:status|turn-ended)$/, "");
      project = metadata.get(task) ?? "";
    } else if (kind === "stale") {
      task = taskByKey.get(key) ?? taskByKey.get(key.replace(/^fm-/, "")) ?? "";
      project = metadata.get(key) ?? metadata.get(key.replace(/^fm-/, "")) ?? "";
      if (task) {
        const owned = decisionOwned(task);
        if (owned === null) return UNSAFE_SCOPE;
        if (owned) {
          needsDecisionKeys.push(key);
          continue;
        }
      }
    } else {
      // A kind fm_wake_append never emits: structural corruption, not an
      // ordinary main-only row.
      if (/^needs-decision:/.test(fields[4] ?? "")) needsDecisionKeys.push(key);
      vetoed = true;
      continue;
    }
    if (!project || !task) {
      // An unresolvable signal/stale row vetoes the whole offer, but the veto
      // is recorded and the scan continues: bailing here would hide every
      // decision-owned row the caller's main-routing cross-reference needs.
      vetoed = true;
      continue;
    }
    projects.add(project);
    eligibleTasks.add(task);
    eligibleSeqs.push(seq);
  }
  if (vetoed) {
    return { ...UNSAFE_SCOPE, needsDecisionKeys, taskByWakeKey: Object.fromEntries(taskByKey) };
  }
  const eligible = eligibleSeqs.length > 0;
  // Reached only after every row passed classification without a veto. A scan
  // that ends up ineligible simply found nothing the branch may claim - a
  // queue of purely main-only content, not a fault. (Before check rows stopped
  // vetoing a heartbeat, this point was unreachable for a heartbeat with an
  // empty eligible set, so reading eligibility off the claim set rather than
  // off the heartbeat flag changes no pre-existing outcome and keeps a
  // heartbeat from being offered with nothing to hand over.)
  return {
    status: eligible ? "safe" : "unsafe",
    eligible,
    projects: [...projects],
    eligibleSeqs,
    eligibleTasks: [...eligibleTasks],
    landings,
    corrupted: false,
    needsDecisionKeys,
    taskByWakeKey: Object.fromEntries(taskByKey),
  };
}

// The exact state-relative filename bin/fm-wake-drain.sh reads for a
// FM_SUPERVISION_ACTOR=branch drain or ack (its header is the single owner of
// the consume-side contract). Written atomically, immediately before every
// branch prompt, by writeEligibleRowsSnapshot below.
export const BRANCH_ELIGIBLE_ROWS_FILE = ".branch-eligible-rows";

// The granting-time status identity snapshot bin/fm-branch-outcome.sh reads
// when recording an outcome's covered event span: one
// "task<TAB>endpoint<TAB>dev:inode" row per granted task, captured at publish
// so an outcome can never stamp a fresh EOF over events the branch never saw.
export const BRANCH_ELIGIBLE_STATUS_FILE = ".branch-eligible-status";

// One granting-time status identity row: the task's status file identity and
// the byte endpoint bounding the events this grant hands to the branch.
export interface BranchStatusSnapshotEntry {
  task: string;
  endpoint: number;
  ident: string;
  advisoryKind?: "decision" | "status";
  advisoryKey?: string;
}

// Capture the status identity and stable EOF for one granted task. The
// double read rejects a file that rotated or grew between the two stats, so a
// snapshot row never mixes identity from one file with an endpoint from
// another. Returns null when the file is absent, unreadable, or unstable.
export function captureTaskStatusSnapshot(state: string, task: string): BranchStatusSnapshotEntry | null {
  const path = join(state, `${task}.status`);
  try {
    const first = lstatSync(path);
    if (!first.isFile()) return null;
    const second = lstatSync(path);
    if (!second.isFile()) return null;
    if (first.dev !== second.dev || first.ino !== second.ino || first.size !== second.size) return null;
    const bytes = readFileSync(path);
    const afterRead = lstatSync(path);
    if (!afterRead.isFile() || afterRead.dev !== second.dev || afterRead.ino !== second.ino || afterRead.size !== second.size) return null;
    const lines = bytes.subarray(0, first.size).toString("utf8").split(/\r?\n/);
    let advisoryKind: "decision" | "status" = "status";
    let advisoryKey = "-";
    let lastEvent = "";
    for (const line of lines) {
      const verb = statusLineVerb(line);
      if (["needs-decision", "blocked", "working", "done", "failed", "paused", "resolved", "captain-held"].includes(verb)) {
        lastEvent = verb;
        if (verb === "needs-decision" || verb === "blocked") advisoryKey = decisionKey(line) ?? "default";
      }
    }
    if (lastEvent === "needs-decision" || lastEvent === "blocked") advisoryKind = "decision";
    return { task, endpoint: first.size, ident: `${first.dev}:${first.ino}`, advisoryKind, advisoryKey };
  } catch {
    return null;
  }
}

// Atomically publish the exact row set a branch turn may drain and
// acknowledge. One sequence number per line - an opaque handoff, never
// reclassified by the consumer. A main-owned result means the competing main
// turn won the queue-lock claim and already owns presentation; error means no
// actor acquired the requested rows. statusSnapshot, when supplied, is
// installed beside the rows as the granting-time identity contract.
export type EligibleRowsSnapshotResult = "published" | "main-owned" | "error";

async function runGrantScript(
  state: string,
  grantScript: string,
  args: readonly string[],
): Promise<number | null> {
  const result = await runCommandAsync("bash", [grantScript, ...args], {
    env: {
      ...process.env,
      FM_STATE_OVERRIDE: state,
      FM_WAKE_QUEUE: `${state}/.wake-queue`,
      FM_WAKE_QUEUE_LOCK: `${state}/.wake-queue.lock`,
    },
  });
  return result.status;
}

export async function activateEligibleRowsOwner(
  state: string,
  grantScript: string,
  ownerPid: number,
  generation: string,
): Promise<boolean> {
  return (await runGrantScript(state, grantScript, ["activate", String(ownerPid), generation])) === 0;
}

export async function writeEligibleRowsSnapshot(
  state: string,
  seqs: readonly string[],
  grantScript: string,
  generation: string,
  statusSnapshot: readonly BranchStatusSnapshotEntry[] = [],
): Promise<EligibleRowsSnapshotResult> {
  if (seqs.length === 0 || seqs.some((seq) => !/^[0-9]+$/.test(seq))) return "error";
  let snapshotPath: string | null = null;
  const args: string[] = ["publish", generation];
  if (statusSnapshot.length > 0) {
    snapshotPath = join(state, `.branch-eligible-status.in.${process.pid}.${randomUUID()}`);
    try {
      writeFileSync(
        snapshotPath,
        statusSnapshot.map((entry) => `${entry.task}\t${entry.endpoint}\t${entry.ident}`).join("\n") + "\n",
        { mode: 0o600 },
      );
    } catch {
      return "error";
    }
    args.push("--status-snapshot", snapshotPath);
  }
  try {
    const status = await runGrantScript(state, grantScript, [...args, ...seqs]);
    if (status === 0) return "published";
    if (status === 3) return "main-owned";
    return "error";
  } finally {
    if (snapshotPath) rmSync(snapshotPath, { force: true });
  }
}

export async function releaseEligibleRowsSnapshot(
  state: string,
  grantScript: string,
  generation: string,
): Promise<boolean> {
  return (await runGrantScript(state, grantScript, ["release", generation])) === 0;
}

export async function rollbackEligibleRowsOwnerActivation(
  state: string,
  grantScript: string,
  ownerPid: number,
  generation: string,
): Promise<boolean> {
  return (await runGrantScript(state, grantScript, ["rollback-activation", String(ownerPid), generation])) === 0;
}

export interface BranchDispatchOffer {
  /** The watcher's actionable close message (the wake reason line(s)). */
  message: string;
  /**
   * Exact project values from the unread task metadata this wake will drain.
   * Empty means the wake is fleet-wide or could not be scoped safely.
   */
  projects: readonly string[];
  /** True when the watcher classified this wake as a fleet-wide heartbeat scan. */
  heartbeat: boolean;
  /** True only when at least one currently unread row is safe for branch handling. */
  eligible: boolean;
  /** Set by accept(); read by the watcher after emit returns. */
  accepted: boolean;
  settlement: Promise<void>;
  accept(settlement?: Promise<void>): void;
}

export function createBranchDispatchOffer(
  message: string,
  projects: readonly string[] = [],
  heartbeat = false,
  eligible = false,
): BranchDispatchOffer {
  const offer: BranchDispatchOffer = {
    message,
    projects: [...projects],
    heartbeat,
    eligible,
    accepted: false,
    settlement: Promise.resolve(),
    accept(settlement = Promise.resolve()) {
      offer.accepted = true;
      offer.settlement = settlement;
    },
  };
  return offer;
}
