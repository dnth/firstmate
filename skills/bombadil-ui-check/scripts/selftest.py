# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///
"""Prove the rules on this machine: each planted fault trips its own rule, a clean page trips none.

    uv run selftest.py

About 5 minutes. Run it after changing the rules or the Bombadil version. Exit code 0 means proven.
"""

from __future__ import annotations

import http.server
import sys
import tempfile
import threading
from pathlib import Path

import run

# Everything here is correct but looks like a fault to a careless rule.
CLEAN = """<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Demo</title>
<meta name="viewport" content="width=device-width"><style>
*{box-sizing:border-box} body{margin:0;font:16px sans-serif} main{padding:16px}
button,input,select,summary,nav a,.pick{min-height:44px;min-width:44px} nav a,.pick{display:inline-flex;align-items:center}
.skip{position:absolute;left:-999px} .skip:focus{left:0;padding:14px}
.sr-only{position:absolute;width:1px;height:1px;overflow:hidden}
.wide{overflow-x:auto} .wide table{width:1200px}
.closed{height:0;overflow:hidden}
.drawer{position:fixed;top:0;left:0;width:260px;transform:translateX(-100%)}
.icon{position:relative;min-width:0;min-height:0;width:20px;height:20px;padding:0;border:0;margin:14px}
.icon::after{content:"";position:absolute;inset:-12px}
.pick input{position:absolute;opacity:0;min-width:0;min-height:0;width:1px;height:1px}
@media (min-width:700px){main{padding:32px}}
</style></head><body>
<a class="skip" href="#main">Skip to content</a>
<nav><a href="/PAGE#one">One</a> <a href="/PAGE#two">Two</a> <button id="logout">Log out</button></nav>
<div class="drawer" inert><button>Hidden menu item</button></div>
<main id="main"><h1>Demo</h1>
<p>Read the <a href="#notes">notes</a> before you start.</p>
<form id="find"><input type="search" aria-label="Find"><button>Find</button></form><p id="state" role="status"></p>
<input type="text" aria-label="Your name"> <button class="icon" aria-label="Help">?</button>
<label class="pick"><input type="checkbox">Only mine</label> <input type="file" aria-label="Attach">
<div class="closed"><button>In a collapsed section</button></div>
<div class="wide"><table><tr><td>Row</td><td style="text-align:right"><button>Edit row</button></td></tr></table></div>
<details><summary>More</summary><p id="notes">The word <code>undefined</code> as code.</p></details>
</main><script>
logout.onclick = () => { throw new Error("the clicker logged itself out") };
find.onsubmit = async (event) => {
  event.preventDefault();
  state.textContent = "Searching…";
  await new Promise((done) => setTimeout(done, 800));
  await fetch("/refused");
  state.textContent = "No matches";
};
</script>FAULT</body></html>"""

# Page -> (what is planted, the pass that looks at it, its seconds, the one rule that must fail).
FAULTS = {
    "off-screen": ('<div style="position:absolute;top:300px;left:-60px"><button style="width:200px">Send feedback</button></div>', "phone", 15, "controlsReachable"),
    "cut-off": ('<div style="overflow:hidden;width:120px"><button style="width:300px">Save changes</button></div>', "phone", 15, "controlsReachable"),
    "small-target": ('<button style="min-height:0;height:20px">Tiny</button>', "phone", 15, "touchTargets"),
    "stuck-loading": ("<p>Loading reports…</p>", "settle", 45, "busyStateSettles"),
    "server-error": ('<script>setInterval(() => fetch("/broken"), 1000)</script>', "any-width", 15, "noBrokenOutput"),
    "broken-text": ("<p>Total: NaN</p>", "any-width", 15, "noBrokenOutput"),
    "page-error": ('<script>setInterval(() => { throw new Error("planted") }, 1000)</script>', "any-width", 15, "noUncaughtExceptions"),
}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        page = self.path.split("?")[0].strip("/")
        known = page == "clean" or page in FAULTS
        status = 200 if known else {"broken": 500, "refused": 422}.get(page, 404)
        fault = FAULTS[page][0] if page in FAULTS else ""
        body = CLEAN.replace("PAGE", page).replace("FAULT", fault).encode() if known else b""
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        pass


def main() -> int:
    binary = run.fetch()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    root = Path(tempfile.mkdtemp(prefix="bombadil-selftest-"))
    checks = [(page, spec, seconds, {rule}) for page, (_, spec, seconds, rule) in FAULTS.items()]
    checks += [("clean", spec, 40, set()) for spec in run.PASSES]
    failed = 0
    for page, spec, seconds, expected in checks:
        out = root / f"{page}-{spec}"
        out.mkdir()
        run.prepare(out, None, "", run.AVOID, 44)
        hits: dict[tuple[str, str], run.Hit] = {}
        early = run.run_pass(binary, spec, seconds, f"http://127.0.0.1:{server.server_port}/{page}", out, [], hits)
        fired = {rule for rule, _ in hits}
        ok = fired == expected and not early
        failed += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {page} ({spec}, {seconds} s): expected {sorted(expected) or 'no hits'}, got {sorted(fired) or 'no hits'}", flush=True)
        for hit in hits.values():
            print(f"       {hit}")
        if early:
            print(f"       {early}")
    print(f"{len(checks) - failed} of {len(checks)} proven. Logs: {root}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
