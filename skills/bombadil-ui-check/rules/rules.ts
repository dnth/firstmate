// Generic rules for any web UI. Bombadil checks each one after every random action.
import { always, eventually, now } from "@antithesishq/bombadil";
import { isAction } from "@antithesishq/bombadil/actions";
import { actions, extract, type ActionTemplate } from "@antithesishq/bombadil/browser";
import * as defaults from "@antithesishq/bombadil/browser/defaults/actions";
// Written beside this file by scripts/run.py from its options.
import { AVOID, IGNORE, MIN_TARGET, UPLOADS } from "./settings.ts";

// ---------- helpers (they run in the page) ----------
const CONTROLS =
  "button,a[href],input:not([type=hidden]),select,textarea,summary,[role=button],[role=switch],[role=tab],[role=menuitem]";
const HIDDEN = ["[inert]", "[aria-hidden=true]", ".sr-only", ".visually-hidden", IGNORE].filter(Boolean).join(",");

export const shown = (e: Element): boolean =>
  !e.closest(HIDDEN) && e.checkVisibility({ opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true });
export const name = (e: Element): string =>
  (e.getAttribute("aria-label") || (e as HTMLElement).innerText || e.getAttribute("placeholder") || e.id || e.tagName)
    .trim().replace(/\s+/g, " ").slice(0, 60);
// The page a hit is on. "#section" is a place on a page, "#/route" is a page.
export const view = (d: Document): string => d.location.pathname + (d.location.hash.startsWith("#/") ? d.location.hash.slice(0, 40) : "");

// Positions mean nothing halfway through a transition. Endless animations (spinners) do not count.
const moving = (d: Document) =>
  d.getAnimations().some((a) => a.playState === "running" && a.effect?.getComputedTiming().iterations !== Infinity);
// Clicking a label presses its radio, checkbox or file input, so the larger of the two that show is judged.
const area = (e: Element) => e.getBoundingClientRect().width * e.getBoundingClientRect().height;
const target = (e: Element): Element => {
  if (!e.matches("input[type=radio],input[type=checkbox],input[type=file]")) return e.closest("label") ?? e;
  const label = (e as HTMLInputElement).labels?.[0];
  return label && shown(label) && (!shown(e) || area(label) > area(e)) ? label : e;
};

// Why a person cannot bring this control into view, or null.
function unreachable(win: Window, el: Element): string | null {
  const r = el.getBoundingClientRect();
  if (r.width < 2 || r.height < 2) return null;
  const b = { l: r.left, r: r.right, t: r.top, b: r.bottom };
  let position = win.getComputedStyle(el).position;
  for (let p = el.parentElement; p && p !== el.ownerDocument.body && position !== "fixed"; p = p.parentElement) {
    const s = win.getComputedStyle(p), q = p.getBoundingClientRect();
    // An absolutely placed box is not clipped by an ancestor it is not placed against.
    if (position === "absolute" && s.position === "static" && s.transform === "none") continue;
    position = s.position;
    const by = `<${p.tagName.toLowerCase()}${p.classList[0] ? " ." + p.classList[0] : ""}>`;
    if (s.overflowX !== "visible" || s.overflowY !== "visible") {
      if (q.width < 2 || q.height < 2) return null; // a collapsed section: nobody sees the control
    }
    if (/auto|scroll/.test(s.overflowX) && p.scrollWidth > p.clientWidth) { b.l = q.left; b.r = q.right; }
    else if (s.overflowX !== "visible" && (b.r > q.right + 3 || b.l < q.left - 3)) return `cut off sideways by ${by}`;
    if (/auto|scroll/.test(s.overflowY) && p.scrollHeight > p.clientHeight) { b.t = q.top; b.b = q.bottom; }
    else if (s.overflowY !== "visible" && (b.b > q.bottom + 3 || b.t < q.top - 3)) return `cut off vertically by ${by}`;
  }
  const w = win.innerWidth, h = win.innerHeight;
  // A skip link waits off screen until it has the keyboard focus.
  if (el.matches("a[href^='#']") && (b.r <= 0 || b.b <= 0)) return null;
  if (b.r > w + 1 || b.l < -1) return `off screen sideways (${Math.round(b.l)}..${Math.round(b.r)} of ${w})`;
  if (position === "fixed" && (b.b > h + 1 || b.t < -1)) return `off screen vertically (${Math.round(b.t)}..${Math.round(b.b)} of ${h})`;
  if (position !== "fixed" && b.t + win.scrollY < -1) return `above the top of the page (${Math.round(b.t + win.scrollY)})`;
  return null;
}

// ---------- 1. every visible control can be reached ----------
const lost = extract((s) => {
  if (!s.document.body || moving(s.document)) return [];
  const out = new Set<string>();
  for (const e of s.document.querySelectorAll(CONTROLS)) {
    const t = target(e);
    const why = shown(t) ? unreachable(s.window, t) : null;
    if (why) out.add(`${view(s.document)} @${s.window.innerWidth}x${s.window.innerHeight}: "${name(t)}" ${why}`);
  }
  return [...out].slice(0, 20);
});
export const controlsReachable = always(() => lost.current.length === 0);

// ---------- 2. controls are big enough to tap on a phone ----------
const small = extract((s) => {
  if (!s.document.body || s.window.innerWidth >= 768 || moving(s.document)) return [];
  const out = new Set<string>();
  for (const e of s.document.querySelectorAll(CONTROLS)) {
    const t = target(e);
    if (!shown(t)) continue;
    // A link inside a sentence is as tall as its line.
    const around = (t.parentElement?.textContent ?? "").trim().length > (t.textContent ?? "").trim().length;
    if (t.tagName === "A" && around && s.window.getComputedStyle(t).display === "inline") continue;
    const r = t.getBoundingClientRect(), enough = MIN_TARGET - 0.5;
    if (r.right <= 0 || r.left >= s.window.innerWidth) continue; // off screen is rule 1
    if (r.width < 2 || r.height < 2 || (r.width >= enough && r.height >= enough)) continue;
    // A placed pseudo-element can extend the target past the drawn control.
    const extended = ["::before", "::after"].some((p) => {
      const c = s.window.getComputedStyle(t, p);
      return c.content !== "none" && c.position === "absolute" && parseFloat(c.width) >= enough && parseFloat(c.height) >= enough;
    });
    if (!extended) out.add(`${view(s.document)}: "${name(t)}" <${t.tagName.toLowerCase()}> ${Math.round(r.width)}x${Math.round(r.height)}px`);
  }
  return [...out].slice(0, 40);
});
export const touchTargets = always(() => small.current.length === 0);

// ---------- 3. nothing stays "Loading" ----------
const BUSY = /^(loading|please wait|(loading|searching|checking|retrying|saving|deleting|sending|working|uploading|processing|please wait)\b.{0,40}(…|\.{3}))$/i;
export const busy = extract((s) => {
  const d = s.document;
  if (!d.body) return "";
  const region = [...d.querySelectorAll("[aria-busy=true]")].find(shown);
  if (region) return `${view(d)}: aria-busy "${name(region)}"`;
  const text = [...d.body.querySelectorAll("*")].find(
    (e) => e.childElementCount <= 1 && BUSY.test((e.textContent ?? "").trim()) && shown(e));
  return text ? `${view(d)}: "${name(text)}"` : "";
});
export const calm = () => busy.current === "";
export const busyStateSettles = always(now(() => !calm()).implies(eventually(calm).within(20, "seconds")));

// ---------- 4. no server error or broken text ----------
const BROKEN = /^null$|\[object \w+\]|\bundefined\b|\bNaN\b|Invalid Date|\b(Type|Reference|Syntax|Range)Error\b|Traceback|\uFFFD|<!DOCTYPE/;
const broken = extract((s) => {
  const perf = s.window.performance;
  const out = (perf.getEntriesByType("resource") as PerformanceResourceTiming[])
    .filter((e) => e.responseStatus >= 500)
    .map((e) => `HTTP ${e.responseStatus} ${new URL(e.name).pathname}`);
  perf.clearResourceTimings(); // the browser keeps only 250 entries
  const text = [...(s.document.body?.querySelectorAll("*") ?? [])]
    .filter((e) => e.childElementCount === 0 && !e.closest("pre,code,textarea,script,style") && BROKEN.test((e.textContent ?? "").trim()) && shown(e))
    .map((e) => `${view(s.document)}: "${(e.textContent ?? "").trim().slice(0, 120)}"`);
  return [...new Set([...out, ...text])].slice(0, 10);
});
export const noBrokenOutput = always(() => broken.current.length === 0);

// ---------- actions ----------
// Everything clickable except names that match --avoid, such as "Log out".
const avoid = new RegExp(AVOID || "(?!)", "i");
export const clicks = defaults.clicks.filter((a) => {
  if (!isAction(a, "Click")) return true;
  const { accessibleName, textContent } = a.Click.fingerprint;
  return !avoid.test((accessibleName ?? textContent ?? "").trim());
});

// Bombadil never types in a search box or picks a file by itself.
const inSearch = extract((s) => !!s.document.activeElement?.matches("input[type=search]"));
export const typeSearch = actions((): ActionTemplate[] =>
  inSearch.current
    ? [{ TypeText: { text: { Regexp: "[a-z]{1,8}( [a-z0-9]{1,6})?" } } }, { PressKey: { code: 13 } }, { PressKey: { code: 8 } }]
    : []);
const emptyPicker = extract((s) => {
  const input = s.document.querySelector<HTMLInputElement>("input[type=file]");
  return !!input && !input.disabled && !input.files?.length;
});
export const pickFile = actions((): ActionTemplate[] =>
  emptyPicker.current ? UPLOADS.map((file) => ({ SetFileInputFiles: { selector: "input[type=file]", files: [file] } })) : []);

// Always possible: without it Bombadil stops with "no actions available" on some screens.
export const idle = actions((): ActionTemplate[] => ["Wait"]);
