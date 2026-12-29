// Firstmate primary integration for OMP.
// OMP-native session, stop, tool-call, and shutdown events stay in this adapter.
import { spawn, spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type {
  BeforeAgentStartEventResult,
  ExtensionAPI,
  ExtensionContext,
  SessionStopEvent,
  SessionStopEventResult,
} from "@oh-my-pi/pi-coding-agent";
import { createPrimaryWatchCore, ompNativeProcessIdentity, type WakeDeliveryEvidence } from "../../bin/fm-primary-watch-core.ts";
import {
  createBranchDispatchOffer,
  FM_BRANCH_DISPATCH_EVENT,
  landedTaskOfTrigger,
  MERGE_NOTE_BOAT,
  scopeForUnreadWake,
} from "./lib/fm-branch-dispatch.ts";
import { runCommandAsync } from "./lib/fm-async-exec.ts";
import { installTaskInboxDoorbell } from "./lib/fm-task-inbox-doorbell.ts";

const extensionFile = fileURLToPath(import.meta.url);
const root = resolve(dirname(extensionFile), "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const config = process.env.FM_CONFIG_OVERRIDE || `${fmHome}/config`;
const marker = `${state}/.omp-primary-extension-loaded`;
const operationalInputScript = `${fmRoot}/bin/fm-operational-input.sh`;

type ProcessResult = {
  code: number;
  stderr: string;
};

function encodeOperationalInput(kind: "session-start" | "watcher" | "turn-end-guard", content: string): string {
  const result = spawnSync(operationalInputScript, ["encode", kind], {
    encoding: "utf8",
    input: content,
    maxBuffer: 1024 * 1024,
  });
  if (result.status !== 0) throw new Error(`could not encode Firstmate operational input kind ${kind}`);
  return result.stdout;
}

function primaryIntegrationApplies(): boolean {
  // An fm-spawn ordinary task worker's launch env carries FM_TASK_ID (set on
  // the launch command for every non-secondmate kind), so whatever the
  // worktree's path-level scope answer is - including a reused pool slot still
  // carrying a retired secondmate's marker - a worker is never a primary.
  if (process.env.FM_TASK_ID) return false;
  const result = spawnSync(
    "bash",
    [
      "-c",
      `
        . "$1/bin/fm-gate-refuse-lib.sh"
        . "$1/bin/fm-primary-scope-lib.sh"
        ! fm_is_gate_agent "$1" || exit 1
        fm_primary_scope_matches "$1" "$2" && exit 0
        # Only the native OMP owner admits a first plain launch before its
        # canonical state directory exists. Generic hooks remain silent.
        [ "$2" = "$1/state" ] && [ ! -e "$2" ] && [ ! -L "$2" ] || exit 1
        [ -f "$1/AGENTS.md" ] && [ -d "$1/bin" ] || exit 1
        git_dir=$(git -C "$1" rev-parse --git-dir 2>/dev/null) || exit 1
        git_common_dir=$(git -C "$1" rev-parse --git-common-dir 2>/dev/null) || exit 1
        [ "$git_dir" = "$git_common_dir" ]
      `,
      "fm-omp-primary-scope",
      fmRoot,
      state,
    ],
    { stdio: "ignore" },
  );
  return result.status === 0;
}

function publishNativeProcessIdentity(): void {
  const { bunPath, ompPath } = ompNativeProcessIdentity();
  process.env.FM_OMP_PROCESS_EXPECTED_BUN = bunPath;
  process.env.FM_OMP_PROCESS_EXPECTED_BIN = ompPath;
}

// Sink predicate for check closes: the local Communication Officer's inbox is
// the only check sink this adapter can re-read, so every other check keeps the
// covered path. bin/fm-ext-lib.sh owns the record and presentation-note rules.
function extCheckStillPending(payload: string, sinceMs: number): boolean {
  const result = spawnSync(
    "bash",
    [
      "-c",
      '. "$1/bin/fm-ext-lib.sh"; fm_ext_check_still_pending "$2" "$3"',
      "fm-ext-check-pending",
      fmRoot,
      payload,
      String(Math.floor(sinceMs / 1000)),
    ],
    {
      encoding: "utf8",
      timeout: 5000,
      maxBuffer: 64 * 1024,
      env: { ...process.env, FM_HOME: fmHome, FM_ROOT_OVERRIDE: fmRoot, FM_STATE_OVERRIDE: state },
    },
  );
  return result.status === 0;
}

function publishSecondmateSession(ctx: ExtensionContext): void {
  const pointer = process.env.FM_OMP_SESSION_POINTER;
  if (!pointer || !isAbsolute(pointer)) return;
  const sessionFile = ctx.sessionManager.getSessionFile();
  if (!sessionFile || !isAbsolute(sessionFile)) return;
  const temp = `${pointer}.tmp.${process.pid}`;
  try {
    writeFileSync(temp, `${sessionFile}\n`, { mode: 0o600 });
    renameSync(temp, pointer);
  } catch {
    try {
      unlinkSync(temp);
    } catch {
      // The temporary file may not have been created.
    }
    // Session persistence must never break the live OMP conversation.
  }
}

function publishTaskTurnStarted(): void {
  const marker = process.env.FM_OMP_TASK_TURN_STARTED;
  if (!marker || !isAbsolute(marker)) return;
  const temporary = `${marker}.tmp.${process.pid}.${randomUUID()}`;
  try {
    mkdirSync(dirname(marker), { recursive: true });
    writeFileSync(temporary, `${process.pid}\n`, { mode: 0o600 });
    renameSync(temporary, marker);
  } catch {
    try {
      unlinkSync(temporary);
    } catch {
      // The temporary file may not have been created.
    }
  }
}

function runSessionstartNudge(forceForNativeSwitch = false): string {
  if (forceForNativeSwitch) {
    if (!primaryIntegrationApplies()) return "";
    return encodeOperationalInput(
      "session-start",
      "Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.",
    );
  }
  const result = spawnSync(`${fmRoot}/bin/fm-sessionstart-nudge.sh`, [], {
    encoding: "utf8",
    env: {
      ...process.env,
      FM_HOME: fmHome,
      FM_ROOT_OVERRIDE: fmRoot,
      FM_STATE_OVERRIDE: state,
      FM_CONFIG_OVERRIDE: config,
    },
  });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function durableWakeQueueHasRows(): boolean {
  let queue = "";
  try {
    queue = readFileSync(`${state}/.wake-queue`, "utf8");
  } catch {
    return false;
  }
  return queue.split("\n").some((line) =>
    /^(?:[^\t]*)\t[0-9]+\t(?:signal|stale|check|heartbeat)\t[^\t]*\t[^\t]*$/.test(line),
  );
}

// Work this main session still owes at a turn boundary: unread main-owned wake
// rows (fm_wake_actor_pending_count in bin/fm-wake-lib.sh) and Communication
// Officer requests still owed an answer (fm_ext_owed_requests in
// bin/fm-ext-overdue-lib.sh, which owns the reply and live-task rules).
// OMP drops a session_stop result past its 30 s handler deadline, so the
// handler stops WAITING after PENDING_WORK_BUDGET_MS and reports the scan as
// inconclusive rather than clear. The scan itself is never killed: its
// live-task lookup runs bin/fm-crew-state.sh, which can be recording an
// accepted local head in task metadata, so it finishes on its own and its late
// result is discarded. A nonzero scan-process exit or malformed output also
// yields an inconclusive result.
type PendingWork = { rows: number; owed: number; unreplied: number; inconclusive: boolean };
const PENDING_WORK_BUDGET_MS = 15000;
const PENDING_WORK_SCRIPT = [
  'rows=$(. "$1/bin/fm-wake-lib.sh" && fm_wake_actor_pending_count main) || rows=0',
  'owed="0 0"',
  'if . "$1/bin/fm-ext-overdue-lib.sh" 2>/dev/null; then owed=$(fm_ext_owed_requests "$2" "$3") || owed="0 0"; fi',
  'printf "%s %s\\n" "$rows" "$owed"',
].join("\n");
const INCONCLUSIVE_WORK: PendingWork = { rows: 0, owed: 0, unreplied: 0, inconclusive: true };
async function pendingWork(): Promise<PendingWork> {
  const scan = runCommandAsync("bash", ["-c", PENDING_WORK_SCRIPT, "fm-pending-work", fmRoot, fmHome, state], {
    env: { ...process.env, FM_HOME: fmHome, FM_ROOT_OVERRIDE: fmRoot, FM_STATE_OVERRIDE: state },
  });
  let timer: NodeJS.Timeout | undefined;
  const budget = new Promise<null>((resolveBudget) => {
    timer = setTimeout(() => resolveBudget(null), PENDING_WORK_BUDGET_MS);
  });
  const result = await Promise.race([scan, budget]);
  clearTimeout(timer);
  if (!result || result.status !== 0) return INCONCLUSIVE_WORK;
  const fields = result.stdout.trim().split(/\s+/).map(Number);
  if (fields.length !== 3 || !fields.every((value) => Number.isInteger(value) && value >= 0)) return INCONCLUSIVE_WORK;
  const [rows, owed, unreplied] = fields;
  return { rows, owed, unreplied, inconclusive: false };
}

// Captain- and model-facing phrase for owed work, or "" when nothing is owed.
function pendingWorkSummary(work: PendingWork): string {
  if (work.inconclusive) {
    return `owed work it could not count within ${PENDING_WORK_BUDGET_MS / 1000} s (check the drain and EXT REQUESTS AWAITING ANSWER)`;
  }
  const parts: string[] = [];
  if (work.rows > 0) parts.push(`${work.rows} unacknowledged main wake row(s)`);
  if (work.owed > 0) parts.push(`${work.owed} Communication Officer request(s) still owed an answer`);
  return parts.join(" and ");
}

function runChecker(script: string, flag: "--command" | "--tool", value: string): Promise<ProcessResult> {
  return new Promise((resolveResult) => {
    const child = spawn(`${fmRoot}/bin/${script}`, [flag, value], {
      env: {
        ...process.env,
        FM_HOME: fmHome,
        FM_ROOT_OVERRIDE: fmRoot,
        FM_STATE_OVERRIDE: state,
        FM_CONFIG_OVERRIDE: config,
      },
      stdio: ["ignore", "ignore", "pipe"],
    });
    let stderr = "";
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolveResult({ code: 0, stderr: "" }));
    child.on("close", (code) => resolveResult({ code: code ?? 0, stderr }));
  });
}

function runGuard(event: SessionStopEvent): Promise<ProcessResult> {
  return new Promise((resolveResult) => {
    const child = spawn(`${fmRoot}/bin/fm-turnend-guard.sh`, {
      env: {
        ...process.env,
        FM_HOME: fmHome,
        FM_ROOT_OVERRIDE: fmRoot,
        FM_STATE_OVERRIDE: state,
        FM_CONFIG_OVERRIDE: config,
      },
      stdio: ["pipe", "ignore", "pipe"],
    });
    let stderr = "";
    let settled = false;
    const settle = (result: ProcessResult): void => {
      if (settled) return;
      settled = true;
      event.signal.removeEventListener("abort", abort);
      resolveResult(result);
    };
    const abort = (): void => {
      child.kill("SIGTERM");
      settle({ code: 0, stderr: "" });
    };
    if (event.signal.aborted) {
      abort();
      return;
    }
    event.signal.addEventListener("abort", abort, { once: true });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => settle({ code: 0, stderr: "" }));
    child.on("close", (code) => settle({ code: code ?? 0, stderr }));
    // A guard that exits before reading its payload must not crash the session.
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify({
      session_id: event.session_id,
      stop_hook_active: event.stop_hook_active,
    }));
  });
}

// The text OMP carries in a user message_start: sendMessage wraps a string
// as one text part, so the joined text parts equal the sent content.
function userMessageText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const part of content) {
    if (
      typeof part === "object" && part !== null &&
      (part as { type?: unknown }).type === "text" &&
      typeof (part as { text?: unknown }).text === "string"
    ) {
      parts.push((part as { text: string }).text);
    }
  }
  return parts.join("\n");
}

// Silent wake turns (docs/supervision-protocols/omp.md). OMP re-prompts a final
// message whose only content is signed thinking ("You said you would continue
// ..."; features.unexpectedStopDetection, default "mechanical"), so a wake turn
// cannot end without text. In mechanical mode it never re-prompts a final
// message with text. Its chat view renders text made only of dots, ellipses,
// and blank space as nothing in every frame, so SILENT_WAKE_MARKER ends a wake turn
// silently. An episode ends on session replacement, an assistant abort, or a
// final assistant stop that carried text; errors keep the episode for retries.
// In an episode a watcher wake opened and no captain input or
// captain-facing branch merge joined, a whole-message no-change line is
// rewritten to the marker as a backstop; it streamed before the rewrite, so the
// marker stays the primary path. In an episode the captain joined, a dot-only
// final text is emptied so OMP asks for a visible answer as for any silent stop.
// An OMP advisor note that opens an episode continues the one that just ended
// (from OMP 18.12.1 a concern after a final answer starts that turn by default),
// so the episode takes that origin until its own wake or captain input replaces it.
export const SILENT_WAKE_MARKER = "\u2026";
const DOT_ONLY = /^[.\u2026 \t\r\n]+$/;
const NO_CHANGE_SENTENCE = "(?:captain,\\s+)?(?:aye|shipshape|standing by" +
  "|no (?:change|changes|news)(?: since my last (?:message|update))?" +
  "|no new (?:results|updates)(?: to report)?" +
  "|no (?:action|reply) (?:needed|required)" +
  "|nothing (?:new|changed|has changed)(?: (?:for you|needs you|to report|since my last (?:message|update)))?" +
  "|nothing needs you" +
  "|nothing was queued, so there(?:'|\u2019)s nothing new for you)" +
  "(?: right now)?(?:,\\s+captain)?[.!]?";
const NO_CHANGE_LINE = new RegExp(`^${NO_CHANGE_SENTENCE}(?:\\s+${NO_CHANGE_SENTENCE})?$`, "i");

type EpisodeOrigin = { wake: boolean; captain: boolean };
const NO_ORIGIN: EpisodeOrigin = { wake: false, captain: false };

export function installSilentWakeTurns(omp: Pick<ExtensionAPI, "on">): void {
  let wakeOpened = false;
  let captainJoined = false;
  let episodeStarted = false;
  let advisorResumed = false;
  let endedOrigin = NO_ORIGIN;
  const endEpisode = (ended: EpisodeOrigin) => {
    wakeOpened = false;
    captainJoined = false;
    episodeStarted = false;
    advisorResumed = false;
    endedOrigin = ended;
  };
  omp.on("session_switch", () => endEpisode(NO_ORIGIN));
  omp.on("message_start", (event) => {
    const message = event.message;
    const attribution = "attribution" in message ? message.attribution : undefined;
    const customType = "customType" in message ? message.customType : undefined;
    const opensEpisode = !episodeStarted;
    episodeStarted = true;
    if (customType === "advisor" && opensEpisode) {
      ({ wake: wakeOpened, captain: captainJoined } = endedOrigin);
      advisorResumed = true;
      return;
    }
    const wakeInput = customType === "firstmate-watcher-wake";
    const captainInput = message.role === "user" || attribution === "user" ||
      (customType === "fm-branch-merge" && "content" in message &&
        !userMessageText(message.content).startsWith(MERGE_NOTE_BOAT));
    if (!wakeInput && !captainInput) return;
    if (advisorResumed) {
      wakeOpened = false;
      captainJoined = false;
      advisorResumed = false;
    }
    wakeOpened ||= wakeInput;
    captainJoined ||= captainInput;
  });
  omp.on("assistant_message", (event) => {
    const { content, stopReason } = event.message;
    if (stopReason !== "stop" || content.some((block) => block.type === "toolCall")) return undefined;
    const spoken = content.flatMap((block, index) => block.type === "text" && block.text.trim() ? [index] : []);
    if (spoken.length !== 1) return undefined;
    const target = content[spoken[0]];
    const text = target.type === "text" ? target.text.trim() : "";
    let replacement: string;
    if (captainJoined && DOT_ONLY.test(text)) {
      replacement = "";
    } else if (wakeOpened && !captainJoined && NO_CHANGE_LINE.test(text)) {
      replacement = SILENT_WAKE_MARKER;
    } else {
      return undefined;
    }
    return {
      content: content.map((block, index) =>
        index === spoken[0] && block.type === "text" ? { ...block, text: replacement } : block
      ),
    };
  });
  omp.on("message_end", (event) => {
    const message = event.message;
    if (message.role !== "assistant") return;
    if (message.stopReason !== "aborted" &&
      !(message.stopReason === "stop" &&
        message.content.some((block) => block.type === "text" && block.text.trim()))) return;
    endEpisode({ wake: wakeOpened, captain: captainJoined });
  });
}

// The captain's words record (owner: bin/fm-captain-words.sh): every user
// message in this primary session goes to its recorder, which refuses
// Firstmate's own operational inputs, so FIRSTMATE_OP injections, nudges, and
// from-firstmate routing never count as the captain's words. The message's own
// timestamp is kept, so a replayed message never looks newer than it was.
// Recording runs before the model sees the message, so words the captain just
// typed are on record by the time any script checks them; a failed record only
// means those words cannot authorize anything.
export function installCaptainWordsRecord(
  omp: Pick<ExtensionAPI, "on">,
  recorder: string,
  env: NodeJS.ProcessEnv,
): void {
  omp.on("message_start", (event) => {
    const message = event.message;
    if (message.role !== "user") return;
    const text = userMessageText(message.content);
    if (!text.trim()) return;
    const stamp = "timestamp" in message ? message.timestamp : undefined;
    const args = ["record", "--channel", "terminal", "--author", "captain"];
    if (typeof stamp === "number" && Number.isFinite(stamp) && stamp > 0) {
      args.push("--at-epoch", String(Math.floor(stamp / 1000)));
    }
    spawnSync(recorder, args, { input: text, stdio: ["pipe", "ignore", "ignore"], timeout: 5000, env });
  });
}

// Refusing `wait` on background commands (docs/supervision-protocols/omp.md).
// OMP's `wait` holds the turn open until a job settles, and a captain message
// that arrives meanwhile queues behind the whole turn. A background command's
// result starts the supervisor's next turn by itself, so ending the turn loses
// nothing. A wait that only agents can end stays allowed.
export const WAIT_REFUSAL =
  "wait refused: background commands are still running, and waiting on them keeps the captain's messages queued. " +
  "End the turn now; each command's result starts your next turn. " +
  "wait is allowed only for an answer an agent owes you, or while only agents are running.";

type WaitContext = Partial<Pick<ExtensionContext, "getAsyncJobSnapshot">> & { agent?: { kind?: string } };

function backgroundCommands(ctx: WaitContext | undefined): string[] {
  return (ctx?.getAsyncJobSnapshot?.()?.running ?? []).filter((job) => job.type !== "task").map((job) => job.id);
}

// OMP counts an answer as owed from a direct message until that agent's first
// real reply, within one run; a progress note or a broadcast is neither.
function askedAgent(path: unknown): string {
  const match = /^agent:\/\/([^/?#]+)([^#]*)/.exec(typeof path === "string" ? path : "");
  return match && match[1] !== "all" && !/[?&]progress\b/.test(match[2]) ? match[1] : "";
}

export function installWaitRefusal(omp: Pick<ExtensionAPI, "on">): {
  refuse(ctx: WaitContext | undefined): string;
  turnResumesByItself(ctx: WaitContext | undefined): boolean;
} {
  const owedAnswers = new Set<string>();
  const leftRunning = new Set<string>();
  let refusedThisRun = false;
  omp.on("tool_result", (event) => {
    if (event.toolName !== "write" || event.isError) return;
    const agent = askedAgent((event.input as { path?: unknown } | undefined)?.path);
    if (agent) owedAnswers.add(agent);
  });
  omp.on("message_start", (event) => {
    const message = event.message as { customType?: unknown; details?: { from?: unknown; progress?: unknown; broadcast?: unknown } };
    if (message.customType !== "irc:incoming" || message.details?.progress || message.details?.broadcast) return;
    owedAnswers.delete(String(message.details?.from ?? ""));
  });
  omp.on("agent_end", (event) => {
    if (event.willContinue) return;
    owedAnswers.clear();
    refusedThisRun = false;
  });
  return {
    refuse(ctx) {
      // Runtimes without an agent identity only ever load this in the main agent.
      if (ctx?.agent?.kind !== undefined && ctx.agent.kind !== "main") return "";
      if (owedAnswers.size > 0 || backgroundCommands(ctx).length === 0) return "";
      refusedThisRun = true;
      return WAIT_REFUSAL;
    },
    // Ending the turn on a running command is what the refusal asks for, and
    // that command's result starts the turn whose stop check covers the owed
    // work. Each command excuses one such ending, or every one where a wait was
    // refused, so a command that never finishes cannot hide owed work for good.
    turnResumesByItself(ctx) {
      const running = backgroundCommands(ctx);
      const firstEnding = running.some((id) => !leftRunning.has(id));
      for (const id of running) leftRunning.add(id);
      return running.length > 0 && (refusedThisRun || firstEnding);
    },
  };
}

export default function (omp: ExtensionAPI) {
  if (!primaryIntegrationApplies()) return;
  publishNativeProcessIdentity();
  installCaptainWordsRecord(omp, `${fmRoot}/bin/fm-captain-words.sh`, {
    ...process.env,
    FM_HOME: fmHome,
    FM_ROOT_OVERRIDE: fmRoot,
  });
  // Attempt-private native error evidence for the secondmate launch ack. Read
  // only fresh message_end events, never errors replayed from a resumed pane.
  const launchErrorFile = process.env.FM_OMP_LAUNCH_ERROR;
  const journalLaunchErrors = Boolean(launchErrorFile && isAbsolute(launchErrorFile));
  // Whether a provider classifier refusal (typed stopDetails) happened in the
  // current run. The turn-end check names it, so an affected request gets a
  // visible reply instead of silence; a terminal agent_end forgets it.
  let providerRefused = false;
  // Whether session_stop ran after the latest model call; a terminal
  // agent_end without it took a path OMP's stop hook never saw.
  let stopCheckedThisRun = false;
  omp.on("message_end", (event) => {
    const message = event.message;
    if (message.role !== "assistant") return;
    const stopType = message.stopDetails?.type;
    if (message.stopReason === "error" && (stopType === "refusal" || stopType === "sensitive")) providerRefused = true;
    if (!journalLaunchErrors || !launchErrorFile) return;
    if (message.stopReason !== "error" || !message.errorMessage) {
      try { unlinkSync(launchErrorFile); } catch { /* No current error. */ }
      return;
    }
    const temporary = `${launchErrorFile}.tmp.${process.pid}.${randomUUID()}`;
    try {
      writeFileSync(temporary, JSON.stringify({
        version: 1, pid: process.pid, errorMessage: message.errorMessage,
        provider: message.provider, model: message.model,
      }) + "\n", { mode: 0o600, flag: "wx" });
      renameSync(temporary, launchErrorFile);
    } catch {
      try { unlinkSync(temporary); } catch { /* Reporting must not break OMP. */ }
    }
  });
  const taskInboxDoorbell = installTaskInboxDoorbell(omp, { observeTurns: false, deferUntilTurnStart: true });
  installSilentWakeTurns(omp);
  const waitRefusal = installWaitRefusal(omp);
  let pendingStartupNudge = "";

  // Hidden next-turn delivery with triggerTurn. OMP schedules an internal
  // continuation bound to the current prompt generation, so a wake that lands
  // while a turn is still unwinding still starts its handling turn instead of
  // stranding an idle session, and every notification queued during that turn
  // is consumed by the one continuation. The message never enters the editable
  // pending-message UI, so the captain's draft is untouched.
  const sendWakeNotification = (content: string, forceTurn = false, delivery?: WakeDeliveryEvidence): void => {
    // A forced send reserves deliverAs "followUp" for a hidden next-turn wake
    // that went unconsumed past its wall-clock bound, or a decision-owned wake
    // that would otherwise be coalesced behind one: OMP queues that send
    // without a turn while streaming or while agent-initiated turns are
    // deferred, whereas a follow-up join stays audible both ways - it rides
    // the agent follow-up queue while streaming and starts an agent-initiated
    // turn while idle (the branch's own merges use the same shape).
    omp.sendMessage(
      {
        customType: "firstmate-watcher-wake",
        content,
        display: false,
        attribution: "agent",
        details: { kind: "watcher", runtime: "omp", ...delivery },
      },
      forceTurn ? { deliverAs: "followUp", triggerTurn: true } : { deliverAs: "nextTurn", triggerTurn: true },
    );
  };

  // Durable rows are the whole persistence: only fm-wake-drain acknowledgement
  // removes them, so an interruption leaves the next session event able to
  // re-notify. At most one notification is sent per session event, and the
  // core remains the sole speaker while it owns an undelivered close.
  const notifyQueuedWake = (coreOwnsDelivery: boolean): void => {
    // An unowned startup must reach the launch prompt's staged nudge first;
    // the locked session-start path presents these durable rows itself.
    if (!watch.ownsLock() || coreOwnsDelivery || !durableWakeQueueHasRows()) return;
    const queuedScope = scopeForUnreadWake(state, false);
    watch.notifyWake(encodeOperationalInput(
      "watcher",
      "Durable watcher wakes are queued. Run `bin/fm-wake-drain.sh` first to present and acknowledge them.",
    ), queuedScope.needsDecisionKeys.length > 0);
  };

  // Supervision-branch dispatch handshake (docs/omp-supervision-branch.md).
  // Build one offer per ordinary actionable wake and emit it on the shared
  // event bus; a live, enabled branch extension calls accept() synchronously
  // inside its handler (EventBus.emit runs a synchronous handler to completion
  // before returning), so reading offer.accepted right after emit routes
  // branch-vs-main. A check-kind trigger (relay mentions, credential/auth
  // failures) is never offered - it stays main-owned - except a merged PR whose
  // landing row scopeForUnreadWake granted for task cleanup. With
  // no branch extension loaded no one accepts, so every wake falls through to
  // main exactly as before.
  // Whether one actionable-close message is decision-owned: a signal close
  // containing a needs-decision status file, or a stale close for a
  // captain-held task. A decision-owned trigger gets the identical main-only
  // treatment as a check-kind trigger - the offer's dispatch veto and the
  // core's coalescing bypass share this one computation. The cross-reference
  // deliberately includes every unread decision row: until that row is read,
  // a later signal or stale trigger for the same task stays on main. Other
  // tasks and heartbeat handling remain independent.
  const decisionOwnedTrigger = (message: string, scope: ReturnType<typeof scopeForUnreadWake>): boolean => {
    const triggerKeys = /^signal:/.test(message)
      ? message
        .slice("signal:".length)
        .split(/\s+/)
        .filter(Boolean)
        .map((path) => path.split("/").pop() ?? path)
      : /^stale:/.test(message)
        ? [message.slice("stale:".length).trim().split(/\s+/, 1)[0]].filter(Boolean)
        : [];
    const taskIdentity = (key: string): string =>
      scope.taskByWakeKey[key] ?? scope.taskByWakeKey[key.replace(/^fm-/, "")] ?? key;
    const needsDecisionTasks = new Set(scope.needsDecisionKeys.map(taskIdentity));
    return triggerKeys.some((key) => needsDecisionTasks.has(taskIdentity(key)));
  };

  const offerWakeToBranch = (message: string): Promise<void> | null => {
    const heartbeat = /^heartbeat($|:)/.test(message);
    const scope = scopeForUnreadWake(state, heartbeat);
    const landedTask = landedTaskOfTrigger(message);
    const mainOwnedCheck = /^check:/.test(message) && !scope.landings.some(({ task }) => task === landedTask);
    const eligible = !mainOwnedCheck && !decisionOwnedTrigger(message, scope) && scope.eligible;
    const offer = createBranchDispatchOffer(message, scope.projects, heartbeat, eligible);
    omp.events?.emit?.(FM_BRANCH_DISPATCH_EVENT, offer);
    return offer.accepted ? offer.settlement : null;
  };

  const watch = createPrimaryWatchCore({
    runtime: "omp",
    runtimeLabel: "OMP",
    extensionFile,
    marker,
    fmHome,
    fmRoot,
    state,
    config,
    armReadyTimeoutEnv: "FM_OMP_ARM_READY_TIMEOUT_MS",
    repairToolName: "fm_watch_arm_omp",
    encodeOperationalInput,
    sendFollowUp: (content, options) => sendWakeNotification(content, options?.forceTurn === true, options?.delivery),
    offerWakeToBranch,
    // Main-fallback burst coalescing (docs/omp-supervision-branch.md
    // "Main-fallback re-entry"): OMP reports main turn boundaries, so while one
    // fallback wake's handling episode is open no second operational injection
    // preempts the active handler, and each boundary delivers zero or one
    // successor depending on unread main-owned rows.
    coalesceMainFallbackWakes: true,
    // Decision-owned wakes bypass that same coalescing: they are never granted
    // to the branch, so suppressing one behind an in-flight fallback wake
    // would strand a captain-held task's only notification.
    isDecisionOwnedWake: (message: string) =>
      decisionOwnedTrigger(message, scopeForUnreadWake(state, /^heartbeat($|:)/.test(message))),
    checkStillPending: extCheckStillPending,
  });

  const deliverSessionstartNudge = (forceForNativeSwitch = false): void => {
    watch.markLoaded();
    const nudge = runSessionstartNudge(forceForNativeSwitch);
    if (!forceForNativeSwitch) {
      pendingStartupNudge = nudge;
      return;
    }
    // A native /new or /resume switch replaces the conversation while this
    // process still owns the lock, so the watcher re-arms immediately and its
    // first wake can start an agent-initiated turn. OMP never emits
    // before_agent_start for such a turn, nor for a captain prompt queued into
    // it, so a nudge staged for before_agent_start would stay parked past the
    // new session's first turn. Append the instruction to the replacement
    // session's context right now instead, ahead of any wake, and leave nothing
    // staged so the next before_agent_start cannot deliver it a second time.
    pendingStartupNudge = "";
    if (!nudge) return;
    omp.sendMessage(
      {
        customType: "firstmate-sessionstart-nudge",
        content: nudge,
        display: false,
        attribution: "agent",
        details: { kind: "session-start", runtime: "omp" },
      },
      { deliverAs: "nextTurn" },
    );
  };

  omp.on("session_start", (_event, ctx) => {
    taskInboxDoorbell.activate();
    // Read before sessionStart: activating the watch consumes the core's own
    // handoff, so asking afterwards could not tell who owns the redelivery.
    const coreOwnsDelivery = watch.hasPendingActionableHandoff();
    watch.sessionStart();
    publishSecondmateSession(ctx);
    deliverSessionstartNudge();
    notifyQueuedWake(coreOwnsDelivery);
  });

  omp.on("turn_start", () => {
    taskInboxDoorbell.notifyTurnStart();
    publishTaskTurnStarted();
    // An idle-main wake injection opens an agent-initiated turn that emits no
    // before_agent_start; this turn boundary is its consumption evidence.
    watch.turnStart();
    stopCheckedThisRun = false;
    // A turn can begin while no arm child is live - after an actionable close
    // whose successor restore failed, an exhausted continuity retry, or a lock
    // reclaimed without a follow-up arm - and only the turn-end guard would
    // notice while the beacon ages past grace mid-turn and fm-guard.sh reports
    // WATCHER DOWN on a session that is actually being handled. Re-asserting
    // the extension-owned cycle here is the same idempotent ensure the repair
    // tool performs: a live arm child or a scheduled retry returns
    // "unchanged", a lock this session does not own is refused, and the
    // home-scoped watcher singleton never lets a second cycle exist.
    watch.arm();
  });

  omp.on("turn_end", () => {
    taskInboxDoorbell.notifyTurnEnd();
    watch.turnEnd();
  });

  omp.on("session_switch", async (event, ctx) => {
    await watch.sessionShutdown(true);
    publishSecondmateSession(ctx);
    deliverSessionstartNudge(event.reason === "new" || event.reason === "resume");
    const coreOwnsDelivery = watch.hasPendingActionableHandoff();
    watch.sessionStart();
    notifyQueuedWake(coreOwnsDelivery);
  });

  omp.on("before_agent_start", (event): BeforeAgentStartEventResult | undefined => {
    watch.acknowledgeWake(event.prompt, "before_agent_start");
    if (!pendingStartupNudge) return undefined;
    const content = pendingStartupNudge;
    pendingStartupNudge = "";
    return {
      message: {
        customType: "firstmate-sessionstart-nudge",
        content,
        display: false,
        attribution: "agent",
        details: { kind: "session-start", runtime: "omp" },
      },
    };
  });

  omp.on("message_start", (event) => {
    const message = event.message;
    if (message.role === "user") {
      watch.acknowledgeWake(userMessageText(message.content), "message_start:user");
      return;
    }
    // An idle-main injection is delivered as this custom message inside an
    // agent-initiated turn that emits no before_agent_start, so its own
    // message_start is the consumption evidence when the text matches a wake.
    if (
      message.role === "custom" &&
      (message as { customType?: unknown }).customType === "firstmate-watcher-wake"
    ) {
      const details = (message as { details?: { wakeId?: unknown; close?: unknown; sentAtMs?: unknown } }).details;
      const deliveryId = typeof details?.wakeId === "string" ? details.wakeId : undefined;
      watch.acknowledgeWake(userMessageText(message.content), "message_start:custom", deliveryId);
      const evidence = deliveryId && typeof details?.close === "string" &&
        typeof details.sentAtMs === "number" && Number.isFinite(details.sentAtMs)
        ? { wakeId: deliveryId, close: details.close, sentAtMs: details.sentAtMs } : undefined;
      watch.wakeEnteredTurn(userMessageText(message.content), deliveryId, evidence);
    }
  });

  // Owed work is this session's to drain only while it owns the lock outside
  // away mode. The scan can take up to PENDING_WORK_BUDGET_MS, so custody is
  // checked before it starts and again before its result is acted on.
  const drainsHere = (): boolean => watch.ownsLock() && !existsSync(`${state}/.afk`);
  const owedWorkHere = async (): Promise<PendingWork | undefined> => {
    if (!drainsHere()) return undefined;
    const work = await pendingWork();
    return drainsHere() ? work : undefined;
  };

  // A terminal agent_end that no session_stop preceded (OMP skips the stop
  // hook on some terminal paths) cannot be continued from here, so owed work
  // gets the captain-visible warning instead of ending silently.
  omp.on("agent_end", async (event, ctx) => {
    if (event.willContinue) return;
    const refused = providerRefused;
    const checked = stopCheckedThisRun;
    providerRefused = false;
    stopCheckedThisRun = false;
    watch.mainSettled();
    if (checked) return;
    const work = await owedWorkHere();
    const summary = work ? pendingWorkSummary(work) : "";
    if (!summary) return;
    ctx?.ui?.notify?.(
      `Firstmate's turn ended without its stop check while ${summary}` +
        `${refused ? " after a provider refusal" : ""}. Run bin/fm-wake-drain.sh now.`,
      "warning",
    );
  });

  // Two turn-end checks share OMP's one-continuation bound (stop_hook_active):
  // missing supervision, then owed work (unacknowledged main-owned wake rows
  // or Communication Officer requests still owed an answer). Owed work is only
  // checked for the lock-owning session outside away mode, the only states in
  // which this session is the one that drains, and it rides along with a
  // supervision continuation so the single continuation carries both. Owed
  // work is left to the turn a running background command will start
  // (installWaitRefusal); the supervision check never is.
  omp.on("session_stop", async (event, ctx): Promise<SessionStopEventResult | undefined> => {
    stopCheckedThisRun = true;
    const guard = event.stop_hook_active ? undefined : await runGuard(event);
    const work = waitRefusal.turnResumesByItself(ctx) ? undefined : await owedWorkHere();
    const summary = work ? pendingWorkSummary(work) : "";
    if (event.stop_hook_active) {
      // The bound is spent; the turn may end, but never silently.
      if (summary) {
        ctx?.ui?.notify?.(
          `Firstmate ended a turn with ${summary} after one forced continuation. Run bin/fm-wake-drain.sh to inspect.`,
          "warning",
        );
      }
      return undefined;
    }
    const owedWork = summary
      ? `TURN WOULD END WITH ${summary}. ` +
        "Run `bin/fm-wake-drain.sh`, handle every row - answer each EXT REQUESTS AWAITING ANSWER entry with the ext-respond skill - " +
        "and run the printed `--ack-through` acknowledgement before ending the turn." +
        (providerRefused && (work?.inconclusive || (work?.unreplied ?? 0) > 0)
          ? "\n\nA provider refusal occurred during this run. " +
            "Check each request's reply state with the ext-respond skill and post a visible ack on any that has no reply yet, " +
            "saying only what is known about it, and phrase any brief for the work in its plain legitimate purpose."
          : "")
      : "";
    if (guard?.code === 2) {
      const additionalContext = encodeOperationalInput(
        "turn-end-guard",
        "TURN WOULD END BLIND - supervision is off. " +
          "The watcher cycle is missing, failed, or unhealthy. " +
          "Follow the OMP supervision recovery instruction below before ending the turn.\n\n" +
          guard.stderr +
          (owedWork ? `\n\n${owedWork}` : ""),
      );
      return { continue: true, additionalContext };
    }
    if (!owedWork) return undefined;
    return { continue: true, additionalContext: encodeOperationalInput("turn-end-guard", owedWork) };
  });

  omp.on("tool_call", async (event, ctx) => {
    if (event.toolName === "wait") {
      const reason = waitRefusal.refuse(ctx);
      return reason ? { block: true, reason } : {};
    }
    const delegation = await runChecker("fm-subagent-pretool-check.sh", "--tool", event.toolName);
    if (delegation.code === 2) {
      return { block: true, reason: delegation.stderr.trim() || "denied by the delegation-shape seatbelt" };
    }
    if (event.toolName !== "bash") return {};
    const command = String((event.input as { command?: unknown })?.command ?? "");
    if (!command) return {};
    const directory = await runChecker("fm-cd-pretool-check.sh", "--command", command);
    if (directory.code === 2) {
      return { block: true, reason: directory.stderr.trim() || "denied by the directory-change seatbelt" };
    }
    const python = await runChecker("fm-python-pretool-check.sh", "--command", command);
    if (python.code === 2) {
      return { block: true, reason: python.stderr.trim() || "denied by the python-runner seatbelt" };
    }
    const shellGuard = await runChecker("fm-shell-guard-pretool-check.sh", "--command", command);
    if (shellGuard.code === 2) {
      return { block: true, reason: shellGuard.stderr.trim() || "denied by the shell-guard seatbelt" };
    }
    const watcher = await runChecker("fm-arm-pretool-check.sh", "--command", command);
    if (watcher.code === 2) {
      return { block: true, reason: watcher.stderr.trim() || "denied by the watcher-arm seatbelt" };
    }
    return {};
  });

  omp.on("session_shutdown", async () => {
    taskInboxDoorbell.retire();
    await watch.sessionShutdown(false);
  });

  omp.registerCommand("fm-watch-arm-omp", {
    description: "Arm Firstmate watcher supervision through the OMP primary integration.",
    handler: async (_args, ctx) => {
      const result = await watch.armAndWait();
      ctx.ui.notify(result.message, result.ok ? "info" : "warning");
    },
  });

  omp.registerTool({
    name: "fm_watch_arm_omp",
    label: "Firstmate Watch Arm",
    description: "Start or repair the extension-owned Firstmate watcher cycle only when required.",
    parameters: omp.zod.object({}),
    approval: "exec",
    async execute() {
      const result = await watch.armAndWait();
      return {
        content: [{ type: "text", text: result.message }],
        details: result,
      };
    },
  });

  watch.markLoaded();
}
