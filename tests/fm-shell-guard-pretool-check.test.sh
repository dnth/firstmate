#!/usr/bin/env bash
# shellcheck disable=SC2016 # Fixture commands are data; nothing here expands them.
# Behavior tests for the primary-session shell guard (docs/shell-guard.md):
# the decision table for its four rules, its home-session scope, its transport
# contract, and every tracked harness adapter. No fixture command is executed.
# Which words name an item is tested in tests/fm-delete-authority.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_git_identity fmtest fmtest@example.invalid
unset FM_TASK_ID FM_HOME FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
TMP_ROOT=$(fm_test_tmproot fm-shell-guard)

install_guard() {  # <dir>
  mkdir -p "$1/bin" "$1/state" "$1/data"
  : > "$1/AGENTS.md"
  cp "$ROOT"/bin/fm-shell-guard-pretool-check.sh "$ROOT"/bin/fm-shell-guard-policy.mjs \
    "$ROOT"/bin/fm-arm-command-policy.mjs "$ROOT"/bin/fm-delete-authority.sh "$ROOT"/bin/fm-captain-words.sh \
    "$ROOT"/bin/fm-operational-input.sh "$ROOT"/bin/fm-timeout-lib.sh "$ROOT"/bin/fm-primary-scope-lib.sh "$1/bin/"
}

make_primary() {  # <dir>
  git init -q "$1"
  git -C "$1" commit -q --allow-empty -m init
  install_guard "$1"
}

PRIMARY="$TMP_ROOT/primary"
make_primary "$PRIMARY"
PRIMARY=$(cd "$PRIMARY" && pwd -P)
CHECK="$PRIMARY/bin/fm-shell-guard-pretool-check.sh"
WORKER="$TMP_ROOT/pool/worker"
mkdir -p "$PRIMARY/projects/web" "$PRIMARY/data/secrets" "$PRIMARY/data/task-a/scratch" "$WORKER"
printf 'window=x\nworktree=%s\nkind=ship\n' "$WORKER" > "$PRIMARY/state/task-a.meta"
ln -s "$PRIMARY/projects/web" "$TMP_ROOT/web-link"
ln -s /srv "$TMP_ROOT/srv-link"
WEB_TMP_LINK=$(mktemp -u /tmp/fm-shell-guard-web.XXXXXX)
ln -s "$PRIMARY/projects/web" "$WEB_TMP_LINK"
trap 'rm -f "$WEB_TMP_LINK"; fm_test_cleanup' EXIT

expect() {  # allow|<code> <command>...
  local want=$1 command err rc
  shift
  for command in "$@"; do
    err=$("$CHECK" --claude --command "$command" 2>&1)
    rc=$?
    if [ "$want" = allow ]; then
      [ "$rc" -eq 0 ] && [ -z "$err" ] || fail "must allow: $command -> $rc $err"
    else
      [ "$rc" -eq 2 ] || fail "must deny ($want): $command -> $rc $err"
      printf '%s' "$err" | jq -e --arg code "[$want]" '
        .hookSpecificOutput.permissionDecision == "deny" and (.systemMessage | startswith($code))' >/dev/null \
        || fail "wrong denial for: $command -> $err"
    fi
  done
}

test_filtered_drain() {
  expect filtered-drain \
    'bin/fm-wake-drain.sh | grep ack' \
    'bin/fm-wake-drain.sh 2>&1 | head -50' \
    'bin/fm-wake-drain.sh |& tail -5' \
    "FM_HOME=$PRIMARY $PRIMARY/bin/fm-wake-drain.sh | sed -n 1,20p" \
    'bash bin/fm-wake-drain.sh | awk 1' \
    '(bin/fm-wake-drain.sh; date) | head' \
    'out=$(bin/fm-wake-drain.sh); echo "$out" | head' \
    'bin/fm-wake-drain.sh > /tmp/d.txt; grep signal /tmp/d.txt' \
    'bin/fm-wake-drain.sh &> /tmp/d.txt; head /tmp/d.txt' \
    'bin/fm-wake-drain.sh > /tmp/d.txt; cat /tmp/d.txt | head' \
    'bin/fm-wake-drain.sh > /tmp/d.txt' \
    'bin/fm-wake-drain.sh 2>/dev/null'
  expect allow \
    'bin/fm-wake-drain.sh' \
    'bin/fm-wake-drain.sh 2>&1' \
    'bin/fm-wake-drain.sh > /tmp/d.txt 2>&1; cat /tmp/d.txt' \
    'bin/fm-wake-drain.sh &> /tmp/d.txt && cat /tmp/d.txt' \
    'bin/fm-wake-drain.sh --ack-through 9 --recovery-generation g.1.a 2>&1 | tail -3' \
    'grep -n marker bin/fm-wake-drain.sh | head' \
    'echo "bin/fm-wake-drain.sh | head"'
  pass "a drain is allowed only when its whole output is read"
}

test_project_git_writes() {
  expect project-git-write \
    'git -C projects/web fetch' \
    "git -C $PRIMARY/projects/web fetch origin --prune" \
    'git -C "$FM_HOME/projects/web" pull --ff-only' \
    'git -C projects -C web commit -m x' \
    'git -c core.pager=cat --no-pager -C projects/web checkout main' \
    "git -C $WORKER push --force-with-lease" \
    "git -C $TMP_ROOT/web-link reset --hard" \
    'git --git-dir=projects/web/.git fetch' \
    'GIT_DIR=projects/web/.git git fetch' \
    'cd projects/web && git fetch' \
    '(cd projects/web && git stash)' \
    "cd $WORKER; git status; git add -A" \
    'bash -c "cd projects/web && git rebase main"' \
    'for p in projects/*; do git -C "$p" fetch; done' \
    'if true; then git -C projects/web merge x; fi' \
    'wt=projects/web; git -C "$wt" clean -fd' \
    'git -C projects/web branch -D old' \
    'git -C projects/web branch new' \
    'git -C projects/web tag v1' \
    'git -C projects/web remote add up url' \
    'git -C projects/web config user.name x' \
    'git -C projects/web worktree remove x' \
    'x=$(git -C projects/web fetch 2>&1)' \
    '{ git -C projects/web fetch; }' \
    'f() { git -C projects/web fetch; }; f' \
    'git -C projects/{web,api} fetch' \
    'cd projects/web && nice git push' \
    "watch 'git -C projects/web fetch'"
  expect project-git-unresolved 'git -C "$SOMEWHERE" fetch' 'watch git -C "$SOMEWHERE" fetch' 'cd "$SOMEWHERE" && git fetch' \
    'git -C {projects/web,projects/api} fetch'
  expect allow \
    'git -C projects/web log --oneline -5' \
    'git -C projects/web status --porcelain' \
    'git -C projects/web diff main...HEAD | head' \
    "git -C $WORKER rev-parse HEAD" \
    "cd $WORKER && git show HEAD:README.md" \
    'git -C "$SOMEWHERE" log' \
    'git -C projects/web branch -a' \
    'git -C projects/web branch --list "fm/*"' \
    'git -C projects/web branch -r --contains abc123' \
    'git -C projects/web tag -l "v*"' \
    'git -C projects/web remote -v' \
    'git -C projects/web config --get remote.origin.url' \
    'git -C projects/web stash list' \
    'git -C projects/web worktree list' \
    'bin/fm-fleet-sync.sh projects/web' \
    'bin/fm-pr-merge.sh task-a --pr https://github.com/x/y/pull/1' \
    'bin/fm-teardown.sh task-a' \
    'git fetch upstream' \
    '(cd projects/web && ls); git fetch' \
    'git commit -m "git -C projects/web fetch"' \
    'nice git -C projects/web log' \
    'git log --grep rm -r' \
    'echo git -C projects/web fetch'
  pass "git writes in projects and recorded copies are denied; reads, guarded scripts, and the home itself pass"
}

record_words() {
  printf '%s' "$1" | FM_DATA_OVERRIDE="$PRIMARY/data" "$PRIMARY/bin/fm-captain-words.sh" record \
    --channel terminal --author captain || fail "could not record words"
}

test_unnamed_deletions() {
  local fake
  rm -f "$PRIMARY/data/captain-words.jsonl" "$PRIMARY"/state/cleanup-offer-*.json
  expect unnamed-delete \
    'rm -rf /srv/cache' \
    'sudo rm -r /srv/cache' \
    'rm --recursive --force -- /srv/cache' \
    'rm -rf projects/web' \
    'rm -rf data/task-a' \
    'rm -rf /tmp' \
    'rm -rf /tmp/../srv/cache' \
    "rm -rf $TMP_ROOT/srv-link/cache" \
    'rm -rf /tmp/x /srv/cache' \
    'cd /srv && rm -rf cache' \
    'd=/srv/cache; rm -rf "$d"' \
    'for d in /tmp/a /srv/cache; do rm -rf "$d"; done' \
    'find /srv/cache -name x -exec rm -rf {} +' \
    'find -name node_modules -exec rm -rf {} +' \
    'find -L /srv/cache -name x -exec rm -rf {} +' \
    'find -O3 -P /srv/cache -exec rm -rf {} +' \
    'find -- /srv/cache -exec rm -rf {} +' \
    'cd projects/web && rm -rf {node_modules,dist}' \
    'rm -rf {a,b}' \
    'rm -rf /srv/{a,b}' \
    "rm -rf $WEB_TMP_LINK/" \
    "rm -rf $WEB_TMP_LINK/." \
    'nice rm -rf /srv/x' \
    'nice -n 10 rm -rf /srv/x' \
    'stdbuf -oL rm -rf /srv/x' \
    'flock /tmp/l rm -rf /srv/x' \
    "flock /tmp/l -c 'rm -rf /srv/x'" \
    'flock /tmp/git rm -rf /srv/x' \
    'flock -w 5 /tmp/l rm -rf /srv/x'
  expect delete-unresolved \
    'rm -rf {a,b}/x' \
    'rm -rf /tmp/{1..3}' \
    'cd "$SOMEWHERE" && find -name x -exec rm -rf {} +' \
    'rm -rf "$SOMEWHERE"' \
    'rm -rf /srv/*' \
    'rm -rf /tmp/*' \
    'rm -rf /tmp/x*/../../srv' \
    'ls /srv | xargs rm -rf'
  expect allow \
    'rm -rf /tmp/build-x' \
    "rm -rf $WEB_TMP_LINK" \
    'nice rm -rf /tmp/x' \
    'flock /tmp/git rm -rf /tmp/x' \
    'echo rm -rf /srv/x' \
    'rm -rf /tmp/build-*' \
    'rm -rf /tmp/{a,b}' \
    'cd /tmp && rm -rf build-x' \
    'cd /tmp/build-x && find -name obj -exec rm -rf {} +' \
    'find -- /tmp/build-x -exec rm -rf {} +' \
    "rm -rf $PRIMARY/data/task-a/scratch/out" \
    'T=$(mktemp -d); touch "$T/x"; rm -rf "$T"' \
    'rm -f /srv/one-file' \
    'echo "rm -rf /srv/cache"' \
    'bin/fm-teardown.sh task-a'
  record_words "Delete /srv/cache"
  expect allow 'rm -rf /srv/cache' 'cd /srv && rm -rf ./cache/'
  expect unnamed-delete 'rm -rf /srv/cache/sub' 'rm -rf /srv/cache /srv/other'
  FM_HOME="$PRIMARY" "$PRIMARY/bin/fm-delete-authority.sh" offer --item /srv/other >/dev/null || fail "offer failed"
  expect unnamed-delete 'rm -rf /srv/other'
  record_words "Delete offer 1"
  expect allow 'rm -rf /srv/cache /srv/other'

  fake=$(fm_fakebin "$TMP_ROOT/docker")
  cat > "$fake/docker" <<'SH'
#!/usr/bin/env bash
# Only the "ctx" context has a dangling image, so losing the caller's global
# options would list nothing and wrongly allow the prune.
[ "${1:-} ${2:-}" = '--context ctx' ] || exit 1
shift 2
case "$1" in images) echo sha256:4444444444444444444444444444444444444444444444444444444444444444 ;; ps) ;; *) exit 9 ;; esac
SH
  chmod +x "$fake/docker"
  PATH="$fake:$PATH" expect unnamed-delete 'docker --context ctx image prune -af' 'docker system prune -f' 'docker builder prune'
  record_words "Delete image 444444444444"
  PATH="$fake:$PATH" expect allow 'docker --context ctx image prune -af' 'docker image prune --help' 'docker image ls'
  pass "deletions outside scratch pass only for items the captain named or approved in an offer"
}

test_printed_secrets() {
  expect secret-print \
    'cat .env' \
    'cat data/secrets/api.env' \
    "head -5 $PRIMARY/data/secrets/key" \
    'tail -n 1 ./.env' \
    'less data/secrets/key' \
    'cat < .env' \
    'cat data/secrets/*' \
    'cd data/secrets && cat key' \
    'grep TOKEN .env' \
    'rg -L TOKEN .env' \
    'rg -tc TOKEN .env' \
    'grep -ecl .env' \
    'cat .env | rg -L TOKEN' \
    'sed -n 1p .env' \
    'cat .env | grep TOKEN | cut -d= -f2' \
    'echo "$(cat .env)"' \
    'cat "$SOMEWHERE/data/secrets/key"' \
    'cat .env > /dev/stderr' \
    'bash -c "cat .env"' \
    'cat {.env,README.md}' \
    'cat .env{,.local}' \
    'head {.env,x}' \
    'git status; cat {.e,x}nv' \
    'cat data/{secrets/key,x}' \
    'nice cat .env' \
    'cat .env | nice grep TOKEN'
  expect secret-search \
    'grep -rn TOKEN .' \
    'grep -r TOKEN data/' \
    'grep -rn TOKEN' \
    'cd data && grep -r TOKEN .' \
    'grep -r --exclude=.env TOKEN .' \
    'grep -R TOKEN ..' \
    'grep -d recurse TOKEN .' \
    'egrep --recursive TOKEN data' \
    'rg -uu TOKEN .' \
    'rg -u TOKEN data' \
    'rg --hidden --no-ignore TOKEN .' \
    'nice grep -rn TOKEN .' \
    'grep -rn TOKEN *' \
    'grep -rn TOKEN data/*' \
    'grep -rn TOKEN d*' \
    'grep -rn TOKEN data/s*' \
    'cd data && grep -r TOKEN *' \
    'rg -u TOKEN *' \
    'cd data && grep -r --exclude-dir=data TOKEN .' \
    'grep -rn --exclude-dir=data TOKEN data/*' \
    'grep -rn TOKEN [[:lower:]]*'
  expect allow \
    '. ./.env' \
    'set -a; source data/secrets/api.env; set +a; ./deploy.sh' \
    'bash -c "source .env && ./deploy.sh"' \
    'TOKEN=$(grep TOKEN .env | cut -d= -f2) ./deploy.sh' \
    'cat data/secrets/key | docker login --password-stdin' \
    'cat .env > /tmp/copy' \
    'grep -q TOKEN .env && echo set' \
    'grep -c = .env' \
    'grep -l TOKEN .env data/secrets/api.env' \
    'rg -l TOKEN .env' \
    'rg -c TOKEN .env' \
    'rg -q TOKEN .env' \
    'grep -rl TOKEN data/secrets' \
    'grep -qi token .env' \
    'wc -l .env' \
    'ls data/secrets' \
    'cat .env.example' \
    'grep -rn ".env" docs' \
    'grep -rln TOKEN .' \
    'grep -rc TOKEN .' \
    'grep -rn TOKEN bin docs' \
    'grep -rn TOKEN projects/web /tmp/x' \
    'grep -rn --exclude=.env --exclude-dir=secrets TOKEN .' \
    "grep -rn --exclude='.env*' --exclude-dir=data TOKEN ." \
    'grep -r --exclude-dir=secrets TOKEN data' \
    'grep -rn TOKEN . > /tmp/hits' \
    'x=$(grep -r TOKEN .)' \
    'grep -n TOKEN README.md' \
    'rg -n TOKEN .' \
    'rg --hidden TOKEN .' \
    'rg -u TOKEN bin' \
    'grep -rn TOKEN bin/*' \
    'grep -rn TOKEN docs/*.md' \
    'grep -rn TOKEN *.md' \
    'grep -rln TOKEN *' \
    'grep -rn --exclude-dir=secrets TOKEN data/*' \
    'cat README.md' \
    'cat {README.md,AGENTS.md}' \
    'echo {a,b}'
  pass "printing a secrets file is denied; sourcing, capturing, and checking it pass"
}

test_scope() {
  local worktree="$TMP_ROOT/linked" out
  out=$(FM_TASK_ID=task-a "$CHECK" --command 'cat .env' 2>&1) || fail "the guard fired in a task worker: $out"
  git -C "$PRIMARY" worktree add -q "$worktree" -b linked
  install_guard "$worktree"
  out=$("$worktree/bin/fm-shell-guard-pretool-check.sh" --command 'cat .env' 2>&1) || fail "the guard fired in a linked worktree: $out"
  printf 'sm-1\n' > "$worktree/.fm-secondmate-home"
  "$worktree/bin/fm-shell-guard-pretool-check.sh" --command 'cat .env' >/dev/null 2>&1
  expect_code 2 "$?" "the guard must cover a second mate's leased home"
  rm "$PRIMARY/AGENTS.md"
  out=$("$CHECK" --command 'cat .env' 2>&1) || fail "the guard fired outside a firstmate checkout: $out"
  : > "$PRIMARY/AGENTS.md"
  pass "the guard covers home sessions only: primary and second mate homes, never a worker"
}

test_transport_fails_open() {
  local out payload
  for payload in '' 'not json' '{"tool_input":{}}'; do
    out=$(printf '%s' "$payload" | "$CHECK" 2>&1) || fail "broken payload denied a command: $payload"
    [ -z "$out" ] || fail "broken payload produced output: $out"
  done
  "$CHECK" --command 'cat .env' "unclosed" >/dev/null 2>&1
  expect_code 2 "$?" "bad usage must be reported"
  expect allow 'cat .env "unclosed'
  pass "a broken payload or unreadable syntax never blocks the shell"
}

test_stdio_harness_hooks() {
  local entry config command payload hook blocked out rc
  mkdir -p "$PRIMARY/.claude" "$PRIMARY/.codex" "$PRIMARY/.grok/hooks"
  cp "$ROOT/.claude/settings.json" "$PRIMARY/.claude/"
  cp "$ROOT/.codex/hooks.json" "$PRIMARY/.codex/"
  cp "$ROOT/.grok/hooks/fm-primary-shell-guard-check.json" "$PRIMARY/.grok/hooks/"
  for entry in claude codex grok; do
    case "$entry" in
      claude) config="$PRIMARY/.claude/settings.json" ;;
      codex) config="$PRIMARY/.codex/hooks.json" ;;
      grok) config="$PRIMARY/.grok/hooks/fm-primary-shell-guard-check.json" ;;
    esac
    for command in 'cat .env' 'source .env'; do
      payload=$(jq -cn --arg c "$command" '{tool_input:{command:$c},toolInput:{command:$c}}')
      blocked=0
      while IFS= read -r hook; do
        out=$(cd "$PRIMARY" && printf '%s' "$payload" \
          | CLAUDE_PROJECT_DIR="$PRIMARY" GROK_WORKSPACE_ROOT="$PRIMARY" bash -c "$hook" 2>/dev/null)
        rc=$?
        [ "$rc" -eq 2 ] || continue
        blocked=1
        if [ "$entry" = claude ]; then
          [ -z "$out" ] || fail "Claude ignores a deny whose stdout is not empty: $out"
        else
          printf '%s' "$out" | jq -e '.decision == "deny"' >/dev/null || fail "$entry deny lacked its decision object: $out"
        fi
      done < <(jq -r '.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[].command | select(contains("shell-guard"))' "$config")
      [ "$command" = 'cat .env' ] && [ "$blocked" -eq 0 ] && fail "$entry hooks did not deny: $command"
      [ "$command" = 'source .env' ] && [ "$blocked" -eq 1 ] && fail "$entry hooks denied: $command"
    done
  done
  pass "the tracked Claude, Codex, and Grok hooks deny through the shell guard"
}

test_plugin_adapters() {
  local out script
  mkdir -p "$PRIMARY/.pi/extensions/lib"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$PRIMARY/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$PRIMARY/.pi/extensions/lib/"
  for script in fm-cd-pretool-check.sh fm-python-pretool-check.sh fm-arm-pretool-check.sh; do
    printf '#!/bin/sh\nexit 0\n' > "$PRIMARY/bin/$script"
    chmod +x "$PRIMARY/bin/$script"
  done
  out=$(PI="$PRIMARY/.pi/extensions/fm-primary-turnend-guard.ts" HOME_DIR="$PRIMARY" \
    OPENCODE="$ROOT/.opencode/plugins/fm-primary-shell-guard-check.js" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";
const load = (path) => import(pathToFileURL(path).href);
const handlers = new Map();
(await load(process.env.PI)).default({ on: (name, handler) => handlers.set(name, handler), sendMessage() {} });
const pi = (command) => handlers.get("tool_call")({ type: "tool_call", toolName: "bash", input: { command } });
const denied = await pi("cat .env");
if (denied?.block !== true || !denied.reason.includes("[secret-print]")) throw new Error(`pi: ${JSON.stringify(denied)}`);
if ((await pi("source .env"))?.block) throw new Error("pi blocked an allowed command");
const plugin = await (await load(process.env.OPENCODE)).FmPrimaryShellGuardCheck({ worktree: process.env.HOME_DIR });
const opencode = (command) => plugin["tool.execute.before"]({ tool: "bash" }, { args: { command } });
const message = await opencode("cat .env").then(() => "", (error) => error.message);
if (!message.includes("[secret-print]")) throw new Error(`opencode: ${message}`);
await opencode("source .env");
JS
  ) || fail "a plugin adapter did not surface the shell guard's decision: $out"
  pass "the Pi and OpenCode adapters block on the shell guard's denial and pass everything else"
}

test_filtered_drain
test_project_git_writes
test_unnamed_deletions
test_printed_secrets
test_scope
test_transport_fails_open
test_stdio_harness_hooks
test_plugin_adapters
