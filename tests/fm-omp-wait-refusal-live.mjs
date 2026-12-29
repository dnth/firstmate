// Real installed OMP in its interactive mode against a scripted local provider;
// no vendor credentials. The "model" starts a background command and calls
// `wait`; what comes back is OMP's own answer under the tracked extension.
import { writeFileSync } from "node:fs";
import { resolve } from "node:path";

const home = resolve(process.env.FM_OMP_PROBE_HOME);
const worker = process.env.FM_OMP_PROBE_ROLE === "worker";
const seen = { refusal: "", nextTurn: "", owedWait: "", answeredWait: "", workerWait: "" };
let phase = 0;
let sub = 0;
let calls = 0;
let waits = 0;
let agent = "";
let settle;
const done = new Promise((r) => { settle = r; });

const chunk = (delta, finish = null) =>
  `data: ${JSON.stringify({ id: "x", object: "chat.completion.chunk", created: 1, model: "probe", choices: [{ index: 0, delta, finish_reason: finish }] })}\n\n`;
const text = (t) => chunk({ role: "assistant", content: t }) + chunk({}, "stop") + "data: [DONE]\n\n";
const call = (name, args) =>
  chunk({ role: "assistant", tool_calls: [{ index: 0, id: `call_${++calls}`, type: "function", function: { name, arguments: JSON.stringify(args) } }] }) +
  chunk({}, "tool_calls") + "data: [DONE]\n\n";
const flat = (message) => typeof message?.content === "string" ? message.content : JSON.stringify(message?.content ?? "");
const background = (seconds, label) => call("bash", { i: label, command: `{ sleep ${seconds}; echo ${label}; } &` });

// The asked agent answers its parent once, then finishes.
function subReply() {
  sub += 1;
  if (sub === 1) return call("bash", { i: "settle", command: "sleep 3" });
  if (sub === 2) return call("write", { i: "answer", path: "agent://Main", content: "ANSWER-FROM-AGENT" });
  return text("agent finished");
}

function mainReply(body) {
  const last = body.messages.at(-1);
  const body_ = flat(last);
  const isTool = last.role === "tool";
  if (phase === 0) { phase = 1; return background(4, "BG-ONE"); }
  if (phase === 1 && isTool) { phase = 2; return call("wait", {}); }
  if (phase === 2 && isTool) {
    if (worker) { seen.workerWait = body_; settle(); return text("done"); }
    seen.refusal = body_; phase = 3; return text("ending the turn");
  }
  if (phase === 3 && !isTool && body_.includes("BG-ONE")) {
    seen.nextTurn = body_; phase = 4;
    return call("task", { i: "ask", ...taskArgs(body) });
  }
  if (phase === 4 && isTool) {
    agent = /agent:\/\/([A-Za-z0-9_-]+)/.exec(body_)?.[1] ?? "Scout";
    phase = 5;
    return call("write", { i: "question", path: `agent://${agent}`, content: "Which route?" });
  }
  if (phase === 5 && isTool) { phase = 6; return background(25, "BG-TWO"); }
  if (phase === 6 && isTool) { phase = 7; return call("wait", {}); }
  if (phase === 7) {
    // The answer follows the wait's own result as a separate message.
    seen.owedWait ||= flat(body.messages.findLast((m) => m.role === "tool"));
    waits += 1;
    if (JSON.stringify(body.messages).includes("ANSWER-FROM-AGENT")) phase = 8;
    else if (waits > 5) { settle(); return text("the agent never answered"); }
    return call("wait", {});
  }
  if (phase === 8 && isTool) { seen.answeredWait = body_; settle(); phase = 9; }
  return text("idle");
}

function taskArgs(body) {
  const params = body.tools.find((t) => t.function.name === "task").function.parameters;
  const item = { name: "Scout", agent: "task", task: "SUB-MARK: answer the parent.", description: "Scout" };
  return params.properties.tasks ? { context: "SUB-MARK", tasks: [item] } : item;
}

const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
  if (req.method !== "POST") return new Response("{}", { status: 404 });
  const body = await req.json();
  const all = JSON.stringify(body.messages);
  const last = flat(body.messages.at(-1));
  let reply = text("side");
  if ((body.tools ?? []).length > 0 && !/<title-request>|<composer-prediction>/.test(last)) {
    const isMain = body.messages.some((m) => m.role === "user" && flat(m).includes("GO-MAIN"));
    if (process.env.FM_OMP_PROBE_DEBUG) console.log(`[${isMain ? "main" : "sub"} phase=${phase}] ${body.messages.at(-1).role}: ${last.slice(0, 600)}`);
    if (isMain) reply = mainReply(body);
    else if (all.includes("SUB-MARK")) reply = subReply();
  }
  return new Response(reply, { headers: { "content-type": "text/event-stream" } });
} });

const provider = `${home}/probe-provider.ts`;
writeFileSync(provider, `export default function(pi) { pi.registerProvider('wait-probe', {baseUrl: 'http://127.0.0.1:${server.port}/v1', apiKey: 'disposable', api: 'openai-completions', models: [{id:'probe', name:'probe', reasoning:false,input:['text'],cost:{input:0,output:0,cacheRead:0,cacheWrite:0},contextWindow:128000,maxTokens:1000}]}); }\n`);

const socket = `fm-wait-refusal-${process.pid}`;
const tmux = (...args) => Bun.spawnSync(["tmux", "-L", socket, "-f", "/dev/null", ...args], { env: { ...process.env, TMUX: "" } });
const env = {
  FM_HOME: home, FM_ROOT_OVERRIDE: home, FM_STATE_OVERRIDE: `${home}/state`, FM_DATA_OVERRIDE: `${home}/data`,
  FM_CONFIG_OVERRIDE: `${home}/config`, PI_CODING_AGENT_DIR: `${home}/agent`, OMP_SKIP_SETUP: "1",
  FM_TASK_ID: worker ? "ordinary-task" : "",
};
const started = tmux("new-session", "-d", "-x", "160", "-y", "50", "-c", home, "env", ...Object.entries(env).map(([k, v]) => `${k}=${v}`),
  process.env.FM_OMP_PROBE_BIN, "--no-extensions", "--no-lsp", "--auto-approve", "--session-dir", `${home}/sessions`,
  "-e", `${home}/.omp/extensions/fm-primary-omp.ts`, "-e", provider, "--model", "wait-probe/probe", "GO-MAIN");
const need = (ok, label, evidence) => { if (!ok) throw new Error(`${label}: ${JSON.stringify(evidence)}`); };
let timer;
try {
  need(started.exitCode === 0, "tmux did not start", started.stderr.toString());
  const outcome = await Promise.race([done.then(() => "ok"), new Promise((r) => { timer = setTimeout(() => r("timeout"), 45000); })]);
  need(outcome === "ok", `the scripted run stopped at phase ${phase}`, { seen, pane: tmux("capture-pane", "-p").stdout.toString().slice(-1500) });
  if (worker) {
    need(seen.workerWait.includes("BG-ONE"), "a task worker's wait did not return the command's result", seen);
    console.log("ok - a task worker's wait on a background command ran and returned its result");
  } else {
    need(seen.refusal.includes("wait refused: background commands are still running"), "the supervisor's wait was not refused", seen);
    need(seen.nextTurn.includes("BG-ONE"), "the command's result did not start the next turn", seen);
    need(seen.owedWait.includes("Wait interrupted by message"), "a wait on an owed answer did not run until the answer", seen);
    need(seen.answeredWait.includes("wait refused"), "the wait stayed allowed after the agent answered", seen);
    console.log("ok - a supervisor's wait on a background command is refused and its result starts the next turn");
    console.log("ok - a wait on an answer an agent owes runs until that agent answers");
  }
} finally { clearTimeout(timer); tmux("kill-server"); server.stop(true); }
process.exit(0);
