#!/usr/bin/env node
// Semantic policy for the primary-session shell guard: filtered wake drains,
// git writes in project folders, unnamed deletions, and printed secret files.
// docs/shell-guard.md owns the full contract and the accepted non-goals.
//
// The shell tokenizer and command-position analysis are imported from
// bin/fm-arm-command-policy.mjs, the sole owner of firstmate's shell
// classification. This policy never evaluates, sources, or runs any byte of
// the submitted command. A deletion outside scratch is not decided here: the
// exact items it would remove go to bin/fm-delete-authority.sh, the only owner
// of whether the captain named them.
//
// Usage: fm-shell-guard-policy.mjs --command <cmd> --home <fm-home> [--state <dir>]
// Output: "allow", or "deny<TAB><code><TAB><reason>".

import {
  Lexer, splitProgram, commandPosition, shellInvocation, shellHeredocPayloads, shellHereStringPayloads, evalPayload,
} from "./fm-arm-command-policy.mjs";
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync, realpathSync } from "node:fs";
import { basename, dirname, isAbsolute, join, normalize, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const REASONS = {
  "filtered-drain":
    "bin/fm-wake-drain.sh must be read whole: a pipe, capture, or unread redirect hides rows that are never printed again. Run it alone, or redirect it and cat the whole file in the same command: bin/fm-wake-drain.sh > /tmp/drain.txt 2>&1; cat /tmp/drain.txt",
  "project-git-write":
    "firstmate never writes to a project folder or a worker's copy, and git fetch counts as a write. Read with git log, show, diff, or status; refresh a clone with bin/fm-fleet-sync.sh; leave every other change to that task's worker.",
  "project-git-unresolved":
    "this git write names its folder through a value the guard cannot read, so it may be a project folder. Write the literal path in the same command.",
  "delete-unresolved":
    "a recursive delete must name its literal paths: this target comes from a value, glob, or stdin the guard cannot resolve to exact items. Write each path out in the command.",
  "secret-print":
    "this would print a secrets file into the transcript. Source it inside the script that needs it, capture the value into a variable, or redirect it to a file; list data/secrets/ to see names only.",
  "secret-search":
    "this recursive search would print the home's .env or data/secrets/ files into the transcript. Search with rg, which skips hidden and ignored files by default, name only the folders you need, or add --exclude=.env and --exclude-dir=secrets.",
};

const SHELL_KEYWORDS = new Set(["if", "then", "else", "elif", "do", "while", "until", "time", "!"]);
const DECLARATIONS = new Set(["export", "declare", "local", "readonly", "typeset"]);

// Commands whose output repeats their input, so a secret reaching one of them
// at the end of a pipeline still reaches the terminal.
const PRINTERS = new Set([
  "cat", "tac", "head", "tail", "less", "more", "bat", "batcat", "nl", "strings", "xxd", "od", "hexdump", "base64",
  "grep", "egrep", "fgrep", "rg", "sed", "awk", "cut", "sort", "uniq", "tr", "column", "jq", "yq", "tee",
]);
// Printers whose first operand is a pattern or program, not a file.
const PATTERN_FIRST = new Set(["grep", "egrep", "fgrep", "rg", "sed", "awk", "jq", "yq", "tr"]);
const GREPS = new Set(["grep", "egrep", "fgrep", "rg"]);
const GREP_VALUED_LONG = /^--(?:regexp|file|exclude|exclude-dir|exclude-from|include|directories|devices|max-count|after-context|before-context|context|label|binary-files|group-separator)$/;
const RG_VALUED_LONG = /^--(?:regexp|file|glob|iglob|type|type-not|type-add|type-clear|max-count|max-depth|max-filesize|max-columns|after-context|before-context|context|replace|threads|encoding|engine|sort|sortr|path-separator|pre|pre-glob|color|colors|context-separator|ignore-file)$/;

// Commands that run their arguments as a command the shared classifier does
// not unwrap.
const RUN_WRAPPERS = new Set(["nice", "ionice", "chrt", "taskset", "setsid", "stdbuf", "flock", "watch", "doas", "time", "unbuffer"]);
const WRAPPED = new Set(["rm", "git", "docker", "find", "xargs", "fm-wake-drain.sh", "sh", "bash", "zsh", ...PRINTERS, ...RUN_WRAPPERS]);

const GIT_READ_VERBS = new Set([
  "log", "show", "diff", "status", "rev-parse", "rev-list", "ls-files", "ls-tree", "ls-remote", "cat-file", "describe",
  "blame", "annotate", "grep", "shortlog", "whatchanged", "merge-base", "for-each-ref", "show-ref", "show-branch",
  "name-rev", "count-objects", "diff-tree", "diff-index", "diff-files", "check-ignore", "check-attr",
  "check-ref-format", "cherry", "range-diff", "var", "version", "help", "verify-commit", "verify-tag", "archive", "fsck",
]);
const GIT_OPTIONS_WITH_VALUE = new Set(["-c", "--namespace", "--super-prefix", "--config-env", "--attr-source"]);
const LIST_FLAGS = /^(?:-l|--list|--contains|--no-contains|--merged|--no-merged|--points-at)(?:=|$)/;
const BRANCH_READ_FLAGS = /^(?:-[arvqi]+|--all|--remotes|--verbose|--show-current|--sort|--format|--column|--no-column|--color|--no-color|--abbrev|--no-abbrev|--ignore-case|--omit-empty)(?:=|$)/;
const TAG_READ_FLAGS = /^(?:-n\d*|-i|--sort|--format|--column|--no-column|--color|--ignore-case|--omit-empty)(?:=|$)/;
const CONFIG_WRITE = /^(?:--add|--replace-all|--unset|--unset-all|--rename-section|--remove-section|--edit|-e)$/;

const DOCKER_OPTIONS_WITH_VALUE = new Set([
  "-c", "--context", "-H", "--host", "--config", "-l", "--log-level", "--tlscacert", "--tlscert", "--tlskey",
]);
const PRUNE_KINDS = new Set(["system", "image", "container", "volume", "network", "builder", "buildx"]);

const VARIABLE = /\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))/g;
const GLOB = /[*?[\]{}]/;
const MAX_VALUES = 64;

const TERMINAL = { kind: "terminal" };
const CAPTURED = { kind: "captured" };

function inside(root, path) {
  return path === root || path.startsWith(root === "/" ? "/" : `${root}/`);
}

function real(path) {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
}

// The physical spelling of a path whose tail may not exist. The last component
// is followed only on request, because rm removes a symlink rather than its
// target unless the path ends in a slash.
function physical(path, followLast) {
  const parts = path.split("/").filter((part) => part && part !== ".");
  let current = "/";
  parts.forEach((part, index) => {
    if (part === "..") current = dirname(current);
    else if (index === parts.length - 1 && !followLast) current = join(current, part);
    else current = real(join(current, part));
  });
  return current;
}

function recordedWorktrees(state, home) {
  let names;
  try {
    names = readdirSync(state).filter((name) => name.endsWith(".meta"));
  } catch {
    return [];
  }
  const found = [];
  for (const name of names) {
    let text;
    try {
      text = readFileSync(join(state, name), "utf8");
    } catch {
      continue;
    }
    for (const [, value] of text.matchAll(/^worktree=(\/.*)$/gm)) {
      // A record naming this home or one of its parents never makes the home a
      // worker copy.
      for (const path of new Set([normalize(value).replace(/\/+$/, ""), real(value)])) {
        if (path && !inside(path, home) && !inside(path, real(home))) found.push(path);
      }
    }
  }
  return found;
}

function buildSettings({ home, state, projects, userHome, tmpdir }) {
  const root = resolve(home);
  return {
    home: root,
    homes: [...new Set([root, real(root)])],
    projects: resolve(projects || join(root, "projects")),
    state: state || join(root, "state"),
    userHome: userHome ?? process.env.HOME ?? "",
    tmpdir: tmpdir ?? process.env.TMPDIR ?? "",
    scratch: [...new Set(["/tmp", real("/tmp")])],
    worktrees: null,
  };
}

function isProjectFolder(settings, dir) {
  settings.worktrees ??= recordedWorktrees(settings.state, settings.home);
  const protectedRoots = [settings.projects, real(settings.projects), ...settings.worktrees];
  return [normalize(dir), physical(dir, true)].some((path) => protectedRoots.some((root) => inside(root, path)));
}

function isScratch(settings, path) {
  for (const home of settings.homes) {
    if (!inside(home, path)) continue;
    return inside(join(home, "data"), path) && /^[^/]+\/scratch(?:\/|$)/.test(path.slice(home.length + "/data/".length));
  }
  return settings.scratch.some((root) => path !== root && inside(root, path));
}

function isSecret(settings, cwd, value) {
  const raw = absolute(cwd ?? settings.home, value);
  return [normalize(raw), physical(raw, true)].some((path) => {
    if (/\/data\/secrets(?:\/|$)/.test(path)) return true;
    const name = basename(path);
    return /^\.env(?:\*|\..+)?$/.test(name) && !/\.(?:example|sample|template|dist)$/.test(name);
  });
}

function absolute(cwd, value) {
  return isAbsolute(value) ? value : `${cwd}/${value}`;
}

// The temporary path `$(mktemp ...)` would print, or null when unreadable.
function mktempValue(content, state) {
  const lexed = new Lexer(content).tokenize();
  if (lexed.error) return null;
  const { nodes } = splitProgram(lexed.tokens);
  if (nodes.length !== 1) return null;
  const position = commandPosition(nodes[0]);
  if (position.command?.value !== "mktemp") return null;
  let template = "";
  let inTmp = false;
  for (const word of position.words.slice(position.index + 1)) {
    if (!word.literal) return null;
    const value = word.value;
    if (value === "-p" || value.startsWith("--tmpdir=")) return null;
    if (value === "-t" || value === "--tmpdir") inTmp = true;
    else if (!value.startsWith("-")) template = value;
  }
  if (inTmp || !template) return ["/tmp/mktemp"];
  if (isAbsolute(template)) return [template];
  return state.cwd ? [join(state.cwd, template)] : null;
}

// The words a comma-list brace expansion yields, innermost first. A strict
// expansion is null for a range or an unmatched brace; a lenient one keeps them.
function braceExpand(text, strict) {
  const pending = [text.replace(/\$\{([^{}]*)\}/g, "\uE002$1\uE003")];
  const done = [];
  while (pending.length > 0) {
    const item = pending.pop();
    const match = /\{([^{}]*)\}/.exec(item);
    if (!match) {
      if (strict && item.includes("{")) return null;
      done.push(item);
      continue;
    }
    const [head, tail] = [item.slice(0, match.index), item.slice(match.index + match[0].length)];
    if (!match[1].includes(",")) {
      if (strict && match[1].includes("..")) return null;
      pending.push(`${head}\uE000${match[1]}\uE001${tail}`);
      continue;
    }
    pending.push(...match[1].split(",").map((alternative) => head + alternative + tail));
    if (pending.length + done.length > MAX_VALUES) return null;
  }
  return done.map((item) => item.replace(/\uE000|\uE002/g, (mark) => (mark === "\uE000" ? "{" : "${")).replace(/[\uE001\uE003]/g, "}"));
}

// The texts a word's braces expand to: quoted braces stay literal, and a word
// mixing quoted and unquoted parts cannot be split reliably.
function braceShapes(word, text, strict) {
  if (word.opaque) return strict ? null : braceExpand(text.replace(/['"\\]/g, ""), false);
  if (!text.replace(/\$\{[^{}]*\}/g, "").includes("{")) return [text];
  if (word.quoted) return word.unquotedExpansion ? (strict ? null : braceExpand(text, false)) : [text];
  return braceExpand(text, strict);
}

// Every value a word can take, or null when it depends on something this
// policy cannot read.
function expand(word, state, settings, text = word.value) {
  if (word.subs.length > 0) {
    if (word.subs.length !== 1 || text !== "" || word.subs[0].kind !== "command") return null;
    if (/^\s*pwd\s*$/.test(word.subs[0].content)) return state.cwd ? [state.cwd] : null;
    return mktempValue(word.subs[0].content, state);
  }
  const shapes = braceShapes(word, text, true);
  if (shapes === null) return null;
  const values = [];
  for (const shape of shapes) {
    const found = expandText(word, state, settings, shape);
    if (found === null) return null;
    values.push(...found);
  }
  return values.length > MAX_VALUES ? null : values;
}

function expandText(word, state, settings, text) {
  let value = text;
  if (value.startsWith("~") && !word.firstProtected) {
    if (!settings.userHome || (value !== "~" && !value.startsWith("~/"))) return null;
    value = settings.userHome + value.slice(1);
  }
  if (word.literal || !value.includes("$")) return [value];
  let values = [""];
  let last = 0;
  for (const match of value.matchAll(VARIABLE)) {
    const known = variable(match[1] ?? match[2], state, settings);
    if (known === null) return null;
    const before = value.slice(last, match.index);
    values = values.flatMap((prefix) => known.map((item) => prefix + before + item));
    if (values.length > MAX_VALUES) return null;
    last = match.index + match[0].length;
  }
  const rest = value.slice(last);
  if (rest.includes("$") || value.slice(0, last).replace(VARIABLE, "").includes("$")) return null;
  return values.map((prefix) => prefix + rest);
}

function variable(name, state, settings) {
  if (state.vars.has(name)) return state.vars.get(name);
  const known = { HOME: settings.userHome, FM_HOME: settings.home, TMPDIR: settings.tmpdir, PWD: state.cwd }[name];
  return known ? [known] : null;
}

function assign(words, state, settings) {
  for (const word of words) {
    const match = /^([A-Za-z_][A-Za-z0-9_]*)=/.exec(word.value);
    if (match) state.vars.set(match[1], expand(word, state, settings, word.value.slice(match[0].length)));
  }
}

function copy(state) {
  return { cwd: state.cwd, vars: new Map(state.vars) };
}

function parse(source) {
  const lexed = new Lexer(source).tokenize();
  if (lexed.error) return null;
  const { nodes, separators } = splitProgram(lexed.tokens);
  // The lexer reads `cmd &> file` as `cmd &` followed by a bare redirection.
  for (let index = 0; index < nodes.length - 1; index += 1) {
    if (separators[index] !== "&" || nodes[index + 1][0].type !== "redir") continue;
    nodes.splice(index, 2, [...nodes[index], ...nodes[index + 1]]);
    separators.splice(index, 1);
  }
  return {
    separators,
    nodes: nodes.map((tokens) => {
      let start = 0;
      while (tokens[start]?.type === "word" && !tokens[start].quoted && SHELL_KEYWORDS.has(tokens[start].value)) start += 1;
      return braceArguments(tokens.slice(start));
    }),
  };
}

// The lexer reads every leading `{` as a command group, but after the first
// word it is a brace-expansion argument, unless it opens a function body. The
// lexer ends that word at its closing brace, so `{a,b}/x` arrives as two words:
// `next` keeps the word that may have been joined to it.
function braceArguments(tokens) {
  const converted = tokens.map((token, index) => {
    if (token.type !== "group" || token.kind !== "brace" || index === 0) return token;
    const before = tokens[index - 1];
    if ((before.type === "group" && before.kind === "subshell" && before.content.trim() === "") || tokens[0].value === "function") return token;
    const dynamic = token.content.includes("$");
    return {
      type: "word", value: `{${token.content}}`, literal: !dynamic, subs: [], quoted: false, firstProtected: false,
      unquotedVariable: dynamic, unquotedExpansion: true, opaque: /[\s'"\\`;&|<>()]/.test(token.content), braceContent: token.content,
    };
  });
  converted.forEach((token, index) => {
    if (token.braceContent !== undefined && converted[index + 1]?.type === "word") token.next = converted[index + 1];
  });
  return converted;
}

function redirections(tokens) {
  const found = [];
  tokens.forEach((token, index) => {
    if (token.type !== "redir" || token.inlineTarget) return;
    const target = tokens[index + 1];
    if (target?.type === "word") found.push({ fd: token.fd, input: token.value.startsWith("<"), value: token.value, target });
  });
  return found;
}

function isPipe(separator) {
  return separator === "|" || separator === "|&";
}

function commandName(position) {
  return position.command ? basename(position.command.value) : "";
}

function argumentsOf(position) {
  return position.words.slice(position.index + 1);
}

// The command a run wrapper such as nice or flock starts, with any command
// string it hands to a shell in runPayloads.
function unwrap(position) {
  let current = { ...position, runPayloads: [] };
  while (RUN_WRAPPERS.has(commandName(current))) {
    const name = commandName(current);
    const args = argumentsOf(current);
    if (name === "watch") {
      let start = 0;
      while (args[start]?.value.startsWith("-")) start += /^(?:-[nq]|--interval|--equexit)$/.test(args[start].value) ? 2 : 1;
      const rest = args.slice(start);
      if (rest.length === 0) break;
      if (rest.every((word) => word.literal)) {
        current.runPayloads.push(rest.map(({ value }) => value).join(" "));
        break;
      }
      const index = current.index + 1 + start;
      current = { ...current, index, command: current.words[index] };
      continue;
    }
    let from = 0;
    if (name === "flock") {
      while (args[from]?.value.startsWith("-") && !/^(?:-c|--command)$/.test(args[from].value)) {
        from += /^(?:-[wE]|--wait|--timeout|--conflict-exit-code)$/.test(args[from].value) ? 2 : 1;
      }
      if (!/^(?:-c|--command)$/.test(args[from]?.value ?? "")) from += 1;
      if (/^(?:-c|--command)$/.test(args[from]?.value ?? "")) {
        if (args[from + 1]?.literal) current.runPayloads.push(args[from + 1].value);
        break;
      }
    }
    const found = args.findIndex(({ value }, index) => index >= from && WRAPPED.has(basename(value)));
    if (found === -1) break;
    const index = current.index + 1 + found;
    current = { ...current, index, command: current.words[index] };
  }
  return current;
}

function positionOf(tokens) {
  return unwrap(commandPosition(tokens));
}

function quietGrep(name, args) {
  if (!GREPS.has(name)) return false;
  const [quiet, valued] = name === "rg" ? ["qcl", "efmABCEgjMrtT"] : ["qclL", "efmABCdD"];
  return args.some(({ value }) => {
    if (/^--(?:quiet|silent|count|files-with-matches|files-without-match)$/.test(value)) return true;
    if (!/^-[A-Za-z]/.test(value)) return false;
    for (const letter of value.slice(1)) {
      if (valued.includes(letter)) return false;
      if (quiet.includes(letter)) return true;
    }
    return false;
  });
}

// Where a command's own output ends up.
function outputOf(program, index, outer) {
  const file = redirections(program.nodes[index]).filter(({ fd, input }) => fd === 1 && !input).at(-1);
  if (file && !/^\/dev\/(?:stdout|stderr|tty)$/.test(file.target.value)) return { kind: "file" };
  if (!isPipe(program.separators[index])) return outer;
  const next = positionOf(program.nodes[index + 1] ?? []);
  const rest = outputOf(program, index + 1, outer);
  const name = commandName(next);
  return { kind: "pipe", printed: PRINTERS.has(name) && !quietGrep(name, argumentsOf(next)) && reachesTerminal(rest) };
}

function reachesTerminal(output) {
  return output.kind === "terminal" || output.printed === true;
}

function checkDrain(program, index, position, output, report) {
  const shell = shellInvocation(position);
  const script = shell?.kind === "script" ? shell.payload : position.command;
  if (!script || basename(script.value) !== "fm-wake-drain.sh") return;
  const args = position.words.slice(position.words.indexOf(script) + 1);
  if (args.some(({ value }) => value === "--ack-through" || value === "--help" || value === "-h")) return;
  const targets = redirections(program.nodes[index]).filter(({ input }) => !input);
  if (output.kind === "pipe" || output.kind === "captured" || (output.kind === "file" && targets.length === 0)) {
    report.deny("filtered-drain");
    return;
  }
  for (const { target } of targets) {
    const readWhole = program.nodes.slice(index + 1).some((tokens, offset) => {
      const later = positionOf(tokens);
      return commandName(later) === "cat"
        && argumentsOf(later).some((word) => word.value === target.value && word.subs.length === 0)
        && outputOf(program, index + 1 + offset, report.output).kind === "terminal";
    });
    if (!readWhole) report.deny("filtered-drain");
  }
}

function gitWrites(verb, args) {
  const values = args.map(({ value }) => value);
  const operands = values.filter((value) => !value.startsWith("-"));
  if (GIT_READ_VERBS.has(verb)) return false;
  switch (verb) {
    case "branch":
      return !values.some((value) => LIST_FLAGS.test(value))
        ? operands.length > 0 || values.some((value) => !BRANCH_READ_FLAGS.test(value))
        : values.some((value) => value.startsWith("-") && !LIST_FLAGS.test(value) && !BRANCH_READ_FLAGS.test(value));
    case "tag":
      return !values.some((value) => LIST_FLAGS.test(value) || /^-n\d*$/.test(value))
        ? operands.length > 0 || values.some((value) => !TAG_READ_FLAGS.test(value))
        : values.some((value) => value.startsWith("-") && !LIST_FLAGS.test(value) && !TAG_READ_FLAGS.test(value));
    case "remote": return operands.length > 0 && !["show", "get-url"].includes(operands[0]);
    case "config":
      if (values.some((value) => CONFIG_WRITE.test(value))) return true;
      return !values.some((value) => /^(?:--get.*|--list|-l)$/.test(value))
        && !["get", "list"].includes(operands[0]) && operands.length !== 1;
    case "stash": return !["list", "show"].includes(operands[0]);
    case "worktree": return operands[0] !== "list";
    case "reflog": return ["expire", "delete", "drop", "write"].includes(operands[0]);
    case "notes": return operands.length > 0 && !["list", "show"].includes(operands[0]);
    case "submodule": return operands.length > 0 && !["status", "summary"].includes(operands[0]);
    case "symbolic-ref": return operands.length !== 1 || values.includes("-d") || values.includes("--delete");
    default: return true;
  }
}

function checkGit(position, state, settings, report) {
  const args = argumentsOf(position);
  let dirs = state.cwd === null ? null : [state.cwd];
  const extra = [];
  const move = (word, text) => {
    const values = word.next ? null : expand(word, state, settings, text);
    if (values === null || dirs === null) {
      const fixed = values?.every((value) => isAbsolute(value));
      dirs = fixed ? values : null;
      return;
    }
    dirs = dirs.flatMap((dir) => values.map((value) => absolute(dir, value)));
  };
  const point = (word, text) => {
    const values = word.next ? null : expand(word, state, settings, text);
    extra.push(...(values ?? [null]));
  };
  for (const word of position.words.slice(0, position.index)) {
    const match = /^GIT_(?:DIR|WORK_TREE)=/.exec(word.value);
    if (match) point(word, word.value.slice(match[0].length));
  }
  let index = 0;
  for (; index < args.length; index += 1) {
    const value = args[index].value;
    if (!value.startsWith("-")) break;
    if (value === "-C") {
      index += 1;
      if (args[index]) move(args[index]);
    } else if (value === "--git-dir" || value === "--work-tree") {
      index += 1;
      if (args[index]) point(args[index]);
    } else if (/^--(?:git-dir|work-tree)=/.test(value)) {
      point(args[index], value.slice(value.indexOf("=") + 1));
    } else if (GIT_OPTIONS_WITH_VALUE.has(value)) {
      index += 1;
    }
  }
  const verb = args[index]?.value;
  if (!verb || !gitWrites(verb, args.slice(index + 1))) return;
  const folders = dirs === null ? [null] : [...dirs, ...extra.map((path) => (path === null ? null : absolute(dirs[0], path)))];
  if (folders.some((dir) => dir !== null && isProjectFolder(settings, dir))) report.deny("project-git-write");
  else if (folders.includes(null)) report.deny("project-git-unresolved");
}

function isRecursiveRm(words) {
  const end = words.findIndex(({ value }) => value === "--");
  return words.slice(0, end === -1 ? undefined : end).some(({ value }) => /^-[A-Za-z]*[rR]/.test(value) || value === "--recursive");
}

function checkTargets(words, state, settings, report) {
  for (const word of words) {
    const values = expand(word, state, settings);
    if (word.next) report.deny("delete-unresolved");
    if (values === null) {
      report.deny("delete-unresolved");
      continue;
    }
    for (const value of values) {
      if (value === "") continue;
      if (!isAbsolute(value) && state.cwd === null) {
        report.deny("delete-unresolved");
        continue;
      }
      const raw = absolute(state.cwd, value);
      const glob = GLOB.test(raw);
      // A glob is bounded only by its fixed leading text; the wildcard part
      // must not climb back out of it.
      const fixed = glob ? raw.slice(0, raw.search(GLOB)) : raw;
      const climbs = glob && raw.slice(fixed.length).split("/").includes("..");
      const lexical = normalize(fixed).replace(/(.)\/+$/, "$1");
      const kept = physical(fixed, false);
      const removed = !glob && /\/\.?$/.test(raw) ? physical(fixed, true) : kept;
      const scratch = !climbs && isScratch(settings, lexical) && isScratch(settings, removed);
      if (scratch) continue;
      if (glob || /[\r\n\t]/.test(lexical)) report.deny("delete-unresolved");
      else report.items.add(removed === kept ? lexical : removed);
    }
  }
}

function checkDelete(position, state, settings, report) {
  const name = commandName(position);
  const args = argumentsOf(position);
  if (name === "rm") {
    if (!isRecursiveRm(args)) return;
    const end = args.findIndex(({ value }) => value === "--");
    checkTargets(args.filter((word, index) => (end !== -1 && index > end) || !word.value.startsWith("-")), state, settings, report);
    return;
  }
  const nested = args.findIndex(({ value }) => basename(value) === "rm");
  if (nested === -1 || !isRecursiveRm(args.slice(nested + 1))) return;
  if (name === "xargs") report.deny("delete-unresolved");
  if (name === "find" && /^-(?:exec|execdir|ok|okdir)$/.test(args[nested - 1]?.value ?? "")) {
    let start = 0;
    while (/^-(?:[HLP]|O\d*|D)$/.test(args[start]?.value ?? "")) start += args[start].value === "-D" ? 2 : 1;
    if (args[start]?.value === "--") start += 1;
    const firstTest = args.findIndex(({ value }, index) => index >= start && /^[-(!]/.test(value));
    const paths = args.slice(start, firstTest);
    checkTargets(paths.length > 0 ? paths : [{ value: ".", literal: true, subs: [], firstProtected: false }], state, settings, report);
  }
}

function checkPrune(position, report) {
  if (commandName(position) !== "docker") return;
  const args = argumentsOf(position);
  let index = 0;
  while (args[index]?.value.startsWith("-")) index += DOCKER_OPTIONS_WITH_VALUE.has(args[index].value) ? 2 : 1;
  const [kind, verb] = [args[index]?.value, args[index + 1]?.value];
  if (!PRUNE_KINDS.has(kind) || verb !== "prune") return;
  const options = args.slice(index + 2).map(({ value }) => value);
  if (options.includes("--help") || options.includes("-h")) return;
  if (args.slice(0, index).some((word) => !word.literal)) {
    report.deny("delete-unresolved");
    return;
  }
  report.prunes.push([
    "--prune", kind === "buildx" ? "builder" : kind,
    ...(options.some((value) => value === "--all" || /^-[a-z]*a/.test(value)) ? ["--all"] : []),
    ...(options.some((value) => value.startsWith("--volumes")) ? ["--volumes"] : []),
    "--", ...args.slice(0, index).map(({ value }) => value),
  ]);
}

function checkSecret(tokens, position, output, state, settings, report) {
  const name = commandName(position);
  const args = argumentsOf(position);
  if (!PRINTERS.has(name) || !reachesTerminal(output) || quietGrep(name, args)) return;
  if (name === "sed" && args.some(({ value }) => /^(?:-i|--in-place)/.test(value))) return;
  const operands = args.filter(({ value }) => !value.startsWith("-") || value.includes("/"));
  if (PATTERN_FIRST.has(name) && !args.some(({ value }) => /^(?:-[ef]|--regexp|--file|--expression|--from-file)/.test(value))) operands.shift();
  const files = [...operands, ...redirections(tokens).filter(({ input, value }) => input && value === "<").map(({ target }) => target)];
  for (const word of files) {
    // An unreadable value still shows its literal text, such as "$X/data/secrets/key".
    const values = expand(word, state, settings) ?? braceShapes(word, word.value, false) ?? [word.value];
    const joined = word.next ? values.map((value) => value + word.next.value) : [];
    if ([...values, ...joined].some((value) => value && isSecret(settings, state.cwd, value))) report.deny("secret-print");
  }
  checkSearch(name, args, state, settings, report);
}

function globMatches(glob, name) {
  const pattern = glob.replace(/[.+^${}()|\\]/g, "\\$&").replace(/\*/g, ".*").replace(/\?/g, ".");
  try {
    return new RegExp(`^${pattern}$`).test(name);
  } catch {
    return false;
  }
}

// Whether a path, whose components may be shell patterns, names an entry on
// the way to target or at or below it. `*` and `?` never match a leading dot,
// and a pattern this cannot read counts as a match.
function onPathTo(path, target) {
  const parts = path.split("/").filter(Boolean);
  const goal = target.split("/").filter(Boolean);
  return parts.slice(0, goal.length).every((part, index) => {
    if (!GLOB.test(part)) return part === goal[index];
    if (/\[[:=.]/.test(part)) return true;
    if (goal[index].startsWith(".") && !part.startsWith(".")) return false;
    const pattern = part.replace(/[.+^$(){}|\\]/g, "\\$&").replace(/\[!/g, "[^").replace(/\*/g, ".*").replace(/\?/g, ".");
    try {
      return new RegExp(`^${pattern}$`).test(goal[index]);
    } catch {
      return true;
    }
  });
}

// A search tool's options as [name, value] pairs, and its file operands.
function searchArguments(name, args) {
  const [valued, long] = name === "rg" ? ["efmABCEgjMrtT", RG_VALUED_LONG] : ["efmABCdD", GREP_VALUED_LONG];
  const options = [];
  const operands = [];
  for (let index = 0; index < args.length; index += 1) {
    const value = args[index].value;
    if (value === "--") {
      operands.push(...args.slice(index + 1));
      break;
    }
    if (/^--[^=]+=/.test(value)) options.push([value.slice(0, value.indexOf("=")), value.slice(value.indexOf("=") + 1)]);
    else if (value.startsWith("--")) options.push([value, long.test(value) ? (args[++index]?.value ?? "") : ""]);
    else if (/^-./.test(value)) {
      for (let at = 1; at < value.length; at += 1) {
        if (!valued.includes(value[at])) {
          options.push([`-${value[at]}`, ""]);
          continue;
        }
        options.push([`-${value[at]}`, at + 1 < value.length ? value.slice(at + 1) : (args[++index]?.value ?? "")]);
        break;
      }
    } else operands.push(args[index]);
  }
  if (!options.some(([option]) => /^(?:-[ef]|--regexp|--file)$/.test(option))) operands.shift();
  return { options, operands };
}

// A recursive search over a folder that holds the home's .env or data/secrets.
function checkSearch(name, args, state, settings, report) {
  if (!GREPS.has(name)) return;
  const { options, operands } = searchArguments(name, args);
  const given = (...names) => options.some(([option]) => names.includes(option));
  let reaches;
  let dataSkipped = false;
  if (name === "rg") {
    const unrestricted = options.filter(([option]) => option === "-u").length;
    const noIgnore = unrestricted >= 1 || given("--no-ignore");
    reaches = { env: noIgnore && (unrestricted >= 2 || given("--hidden", "-.")), secrets: noIgnore };
  } else {
    const recursive = given("-r", "-R", "--recursive", "--dereference-recursive")
      || options.some(([option, value]) => (option === "-d" || option === "--directories") && value === "recurse");
    if (!recursive) return;
    const excluded = (option, names) => options.some(([key, value]) => key === option && names.some((item) => globMatches(value, item)));
    reaches = { env: !excluded("--exclude", [".env"]), secrets: !excluded("--exclude-dir", ["secrets"]) };
    dataSkipped = excluded("--exclude-dir", ["data"]);
  }
  const folders = operands.length > 0
    ? operands.flatMap((word) => expand(word, state, settings) ?? [word.value])
    : state.cwd === null ? [] : [state.cwd];
  for (const value of folders) {
    const raw = normalize(absolute(state.cwd ?? settings.home, value));
    const fixed = raw.slice(0, raw.search(GLOB) === -1 ? undefined : raw.lastIndexOf("/", raw.search(GLOB)));
    const paths = [raw, physical(fixed || "/", true) + raw.slice(fixed.length)];
    const holds = (target) => paths.some((path) => settings.homes.some((home) => onPathTo(path, join(home, target))));
    const aboveData = !GLOB.test(raw) && paths.every((path) => {
      const folder = path.replace(/(.)\/+$/, "$1");
      return settings.homes.some((home) => folder !== join(home, "data") && inside(folder, join(home, "data")));
    });
    const secrets = reaches.secrets && !(dataSkipped && aboveData);
    if ((reaches.env && holds(".env")) || (secrets && holds("data/secrets"))) report.deny("secret-search");
  }
}

function changeDirectory(position, state, settings) {
  const operands = argumentsOf(position).filter(({ value }) => value !== "--" && !/^-[LPe@]+$/.test(value));
  if (commandName(position) === "popd") state.cwd = null;
  else if (operands.length === 0) state.cwd = settings.userHome || null;
  else {
    const values = operands.length === 1 ? expand(operands[0], state, settings) : null;
    const value = values?.length === 1 && values[0] !== "-" ? values[0] : null;
    state.cwd = value === null || (!isAbsolute(value) && state.cwd === null) ? null : absolute(state.cwd, value);
  }
}

function walk(source, state, settings, output, report, depth = 0) {
  // Fail open on syntax this classifier cannot tokenize, like the sibling
  // guards: the threat model is agent mistakes, not deliberate obfuscation.
  const program = depth > 12 ? null : parse(source);
  if (program === null) return;
  program.nodes.forEach((tokens, index) => {
    const position = positionOf(tokens);
    const forked = isPipe(program.separators[index]) || isPipe(program.separators[index - 1]) || program.separators[index] === "&";
    const local = forked ? copy(state) : state;
    const out = outputOf(program, index, output);
    const name = commandName(position);
    report.output = output;

    const substituted = name === "echo" || name === "printf" ? out : CAPTURED;
    for (const token of tokens) {
      if (token.type === "group") walk(token.content, token.kind === "brace" ? local : copy(local), settings, out, report, depth + 1);
      if (token.type !== "word") continue;
      if (token.opaque) walk(token.braceContent, copy(local), settings, CAPTURED, report, depth + 1);
      for (const sub of token.subs) walk(sub.content, copy(local), settings, sub.kind === "command" ? substituted : CAPTURED, report, depth + 1);
    }
    report.output = output;

    if (name === "for" && position.words[position.index + 2]?.value === "in") {
      const values = position.words.slice(position.index + 3).map((word) => (word.next ? null : expand(word, local, settings)));
      local.vars.set(position.words[position.index + 1].value, values.includes(null) ? null : values.flat());
      return;
    }
    if (!position.command || DECLARATIONS.has(name)) assign(position.words, local, settings);
    if (name === "read") argumentsOf(position).forEach(({ value }) => local.vars.set(value, null));

    const shell = shellInvocation(position);
    const nested = [...position.wrapperPayloads, ...position.runPayloads, ...shellHeredocPayloads(tokens, position), ...shellHereStringPayloads(tokens, position)];
    if (shell?.kind === "command" && shell.payload?.literal) nested.push(shell.payload.value);
    for (const payload of nested) walk(payload, copy(local), settings, out, report, depth + 1);
    const evaluated = evalPayload(position);
    if (evaluated !== null) walk(evaluated, local, settings, out, report, depth + 1);
    report.output = output;
    if (position.commandQuery) return;

    checkDrain(program, index, position, out, report);
    if (name === "git") checkGit(position, local, settings, report);
    checkDelete(position, local, settings, report);
    checkPrune(position, report);
    checkSecret(tokens, position, out, local, settings, report);
    if (name === "cd" || name === "pushd" || name === "popd") changeDirectory(position, local, settings);
  });
}

// Pure classification: the first denial, plus every deletion that needs the
// captain's authority.
function classify(command, options) {
  const settings = buildSettings(options);
  const report = {
    denial: "", items: new Set(), prunes: [], output: TERMINAL,
    deny(code) { this.denial ||= code; },
  };
  walk(command, { cwd: settings.home, vars: new Map() }, settings, TERMINAL, report);
  return { denial: report.denial, items: [...report.items], prunes: report.prunes };
}

function oneLine(text) {
  return text.replace(/\s+/g, " ").trim();
}

function authorize(args) {
  const script = join(dirname(fileURLToPath(import.meta.url)), "fm-delete-authority.sh");
  const result = spawnSync(script, ["check", ...args], { encoding: "utf8", stdio: ["ignore", "ignore", "pipe"] });
  if (result.status === 0) return "";
  return oneLine(result.stderr || "") || "bin/fm-delete-authority.sh could not confirm that the captain named these items.";
}

function decision(command, options) {
  const { denial, items, prunes } = classify(command, options);
  if (denial) return { decision: "deny", code: denial, reason: REASONS[denial] };
  const checks = prunes.slice();
  if (items.length > 0) checks.unshift(items.flatMap((item) => ["--item", item]));
  for (const args of checks) {
    const refusal = authorize(args);
    if (refusal) return { decision: "deny", code: "unnamed-delete", reason: refusal };
  }
  return { decision: "allow" };
}

function parseArguments(argv) {
  const result = { command: "", home: "", state: "" };
  for (let index = 0; index < argv.length; index += 2) {
    const name = argv[index].replace(/^--/, "");
    if (!Object.hasOwn(result, name) || index + 1 >= argv.length) throw new Error(`unknown or incomplete argument: ${argv[index]}`);
    result[name] = argv[index + 1];
  }
  return result;
}

if (process.argv[1] && real(process.argv[1]) === real(fileURLToPath(import.meta.url))) {
  try {
    const args = parseArguments(process.argv.slice(2));
    if (!args.home) throw new Error("--home is required");
    const result = decision(args.command, { home: args.home, state: args.state, projects: process.env.FM_PROJECTS_OVERRIDE });
    process.stdout.write(result.decision === "allow" ? "allow\n" : `deny\t${result.code}\t${result.reason}\n`);
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}

export { classify, decision };
