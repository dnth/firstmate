---
name: bombadil-ui-check
description: >-
  Random-click check of a web UI with Bombadil: clicks, types and resizes a throwaway copy and reports controls off screen, targets too small to tap, stuck "Loading" states, and errors.
  Use before releasing a change to a web UI, or when asked to fuzz, monkey-test or randomly click through one.
---

# Bombadil UI check

[Bombadil](https://github.com/antithesishq/bombadil) clicks, types, scrolls and resizes at random, and checks rules after every step.
It uses no AI model.
Run it by hand before a UI release.
Keep it out of CI and out of required checks: luck decides what a run meets, so a clean run proves little and a hit needs a person or agent to confirm it.

## Throwaway copies only

The clicker presses everything, including Delete, Send and Pay.
Run it only against a copy you can destroy, and confirm all three before the first run:

- The app runs on this machine, started for this check.
- Its database, files and queues were made for this check, with made-up data.
  An app on localhost that uses a shared development database is not a throwaway copy.
- Email, payments, webhooks and third-party writes are off or point at fakes.

If you cannot confirm one of them, stop and say which.
The script refuses addresses that are not on this machine, but it cannot see what the app is connected to.

## Run it

Needs Google Chrome or Chromium, and `uv` or Python 3.10 or later, on Linux or Apple silicon.
Commands are relative to this skill's folder.

1. Start the throwaway copy and add enough made-up data that lists scroll and pages fill.
   Include one very long name and one empty list.
   Raise or turn off rate limits on the copy, or the clicker spends its time on refusals.
2. Try the setup for one minute:

   ```bash
   uv run scripts/run.py http://localhost:3000 --minutes 1 \
     --throwaway "container and database made for this check"
   ```

   Read `phone.log` in the output folder: the clicks must reach the screens you care about, not circle on a sign-in page or an error.
   Give a signed-in session with `-- --cookie 'session=VALUE'` at the end of the command.
   If the clicker deletes the data the other screens need, add those buttons to `--avoid` for the full run, then do a short run without it.
   `--avoid` replaces the default pattern, so repeat it: `--avoid '^(log|sign) ?(out|off)$|^delete'`.
3. Add rules for this app if it shows counts, totals or states that must agree; see [Add rules for one app](#add-rules-for-one-app).
4. Run it in full: the same command with `--minutes 20`.
   The time is split over three passes: `phone` holds the width at 390px, `any-width` jumps around the page's breakpoints, and `settle` waits while the page is loading.
5. [Check every hit by hand](#check-every-hit-by-hand).
6. Destroy the copy, and delete the recordings once the report is written.
   They can reach hundreds of megabytes and hold screenshots of every screen.

Exit codes: `0` no hits, `1` hits to check, `2` wrong arguments, `3` blocked or a pass ended early.
A pass that ended early is not a clean pass; read the end of its log and run again.
`uv run scripts/run.py --help` lists every option.

## The rules

| Rule | It fails when |
|---|---|
| `controlsReachable` | A control is cut off, or off the screen where scrolling down cannot reach it |
| `touchTargets` | A control is under 44x44px on a screen narrower than 768px |
| `busyStateSettles` | The page still says "Loading…" or `aria-busy` after 20 seconds |
| `noBrokenOutput` | A request ends in a 5xx, or text such as `undefined`, `NaN` or `[object Object]` shows |

Bombadil's own rules run too: `noUncaughtExceptions`, `noUnhandledPromiseRejections`, `noConsoleErrors` and `noHttpErrorCodes`.

If the project states its own touch size, pass it with `--min-target`.
If `touchTargets` names nearly every control, the app was not built to 44px: report that once, and pass `--min-target 24`, the WCAG 2.2 AA minimum, to see the worst ones.
The busy and broken-text rules know English only, and no rule sees inside iframes or shadow roots; cover those with app rules.

## Add rules for one app

Keep the file in the project, for example `qa/ui-rules.ts`, and pass it with `--app-rules`.
Every exported property is checked and every exported action generator is used in all three passes.

```ts
import { always } from "@antithesishq/bombadil";
import { isAction } from "@antithesishq/bombadil/actions";
import { extract } from "@antithesishq/bombadil/browser";
import { calm, clicks, view } from "./rules.ts";

// The total in the heading matches the rows listed. Return the reason: it is what the summary shows.
const wrongTotal = extract((s) => {
  const total = s.document.querySelector("#total")?.textContent?.match(/\d+/)?.[0];
  const rows = s.document.querySelectorAll("#orders tbody tr").length;
  return total && Number(total) !== rows ? [`${view(s.document)}: heading says ${total}, ${rows} rows listed`] : [];
});
export const totalMatchesRows = always(() => wrongTotal.current.length === 0);

// Menu buttons get their own share of the clicks, so more screens are visited.
export const menu = clicks
  .filter((a) => isAction(a, "Click") && /^(Menu|Orders|Settings)$/.test(a.Click.fingerprint.accessibleName ?? ""))
  .when(calm);
```

- Code inside `extract` runs in the page and must return plain JSON.
- End every action generator with `.when(calm)`, or the `settle` pass stops waiting.
- Prove each new rule before trusting its silence: break the throwaway copy on purpose, see the rule fail, then undo it.

The binary holds the full guide: `skill show writing-specifications`, run with the path that `summary.md` names.

## Check every hit by hand

`summary.md` lists each hit once, however many pages it was on, with how often it was seen and in which passes.
Several controls with the same reason on the same page are usually one fault, such as an open menu that hangs off the edge: check them together.
Give every hit one verdict; you are done when none is left without one.

1. Find the hit's text in the pass's `.log`.
   The steps above it say how the clicker got there.
2. Repeat those steps in a normal browser at the same width.
   For a picture of the moment, run `<bombadil> trace --screenshots <new folder> <output folder>/phone.bin`.
3. Record the verdict:
   - **Real**: you saw it by hand. Report the steps, the width and a screenshot.
   - **False alarm**: the page is right. Say why, and pass `--ignore 'CSS'` for that element next time.
   - **Not repeated**: report it as seen by the clicker only, never as a confirmed fault.

Repeat by hand rather than with Bombadil's `--reproduce`: replays of real faults often fail to repeat them.

| Hit | Often means |
|---|---|
| `controlsReachable` on a menu wholly off screen | A closed drawer. Harmless to the eye, but Tab still reaches it unless it is `inert` or hidden |
| `controlsReachable` in a carousel | Off-stage slides. Check that the arrows reach them, then ignore the carousel |
| `noBrokenOutput` with a 503 | Real only if the page shows the failure; many apps retry it quietly |
| `noBrokenOutput` on text such as "undefined" | Sometimes ordinary words in an article |
| `noConsoleErrors` | A library's log line, or the server refusing the clicker's nonsense input |

In the report, name what was not covered: screens the clicker never reached, and any browser other than Chrome.

## Version

`VERSION` and `BUILDS` in `scripts/run.py` pin Bombadil and the sha256 of each build.
The script downloads the build once and checks it on every use.
To move to a new version, copy the checksums from the release's asset list on GitHub.

After a version or rule change, prove the rules again:

```bash
uv run scripts/selftest.py
```

It serves a page for each planted fault and a clean page, and passes only when each fault trips its own rule and the clean page trips none.
