# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///
"""Click through a THROWAWAY copy of a web app at random and check generic UI rules.

    uv run run.py http://localhost:3000 --throwaway "fresh container, database made for this run"

Runs Bombadil three times (phone width, any width, waiting for loads), prints each rule
hit once, and leaves logs, recordings and summary.md in the output folder.

Exit codes: 0 no hits, 1 hits to check by hand, 2 bad arguments, 3 blocked or a run ended early.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import urlsplit

VERSION = "0.9.0"
# The sha256 of each release asset, by (system, machine).
BUILDS = {
    ("Linux", "x86_64"): ("bombadil-x86_64-linux", "8c5d4a2963a2856931f3251630c5627b8b5e84cd1c5f02f0198f6db23c00b7a4"),
    ("Linux", "aarch64"): ("bombadil-aarch64-linux", "8e3203b60dd072436373b087e6d6da889460052a0b173ef75400a051bfbd8ba7"),
    ("Darwin", "arm64"): ("bombadil-aarch64-darwin", "032a89982290e4170f04ef723b8773d452eae7b18e00eeb7c7befb3a1209a837"),
}
RULES = Path(__file__).resolve().parent.parent / "rules"
PASSES = {"phone": (390, 844), "any-width": (1024, 768), "settle": (1024, 768)}
AVOID = r"^(log|sign) ?(out|off)$"

class Blocked(Exception):
    pass


def fetch() -> Path:
    """The pinned binary, downloaded once and checked on every use."""
    build = BUILDS.get((platform.system(), platform.machine()))
    if not build:
        raise Blocked(f"Bombadil {VERSION} has no build for {platform.system()} {platform.machine()}")
    asset, expected = build
    cache = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "bombadil-ui-check"
    path = cache / f"{asset}-{VERSION}"
    if not path.exists():
        cache.mkdir(parents=True, exist_ok=True)
        url = f"https://github.com/antithesishq/bombadil/releases/download/v{VERSION}/{asset}"
        partial = cache / f"{path.name}.{os.getpid()}"
        with urllib.request.urlopen(url, timeout=300) as response, partial.open("wb") as file:
            shutil.copyfileobj(response, file)
        partial.replace(path)
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if digest != expected:
        path.unlink()
        raise Blocked(f"{asset} {VERSION} has checksum {digest}, expected {expected}")
    path.chmod(0o755)
    return path


def prepare(out: Path, app_rules: Path | None, ignore: str, avoid: str, min_target: int) -> Path:
    """Copy the rules to the output folder and write the settings they import."""
    rules = out / "rules"
    shutil.copytree(RULES, rules)
    (rules / "app.ts").write_text(app_rules.read_text(encoding="utf-8") if app_rules else "export {};\n", encoding="utf-8")
    uploads = {"note.txt": "A made-up note.\n", "empty.txt": "", "broken.json": "{"}
    for name, content in uploads.items():
        (rules / name).write_text(content, encoding="utf-8")
    settings = {
        "IGNORE": ignore,
        "AVOID": avoid,
        "MIN_TARGET": min_target,
        "UPLOADS": [str(rules / name) for name in uploads],  # Chrome accepts only absolute paths
    }
    lines = "".join(f"export const {key} = {json.dumps(value)};\n" for key, value in settings.items())
    (rules / "settings.ts").write_text(lines, encoding="utf-8")
    return rules


VIOLATION = re.compile(r"^(\w+) was violated:$")
STEP = re.compile(r"^\d+:\d\d\.\d{3} ")
PAGE = re.compile(r"(/\S*(?: @\d+x\d+)?): ")
VALUE = re.compile(r'\b\w+ = ("(?:[^"\\]|\\.)*")')


@dataclass
class Hit:
    """One fault, however often and on however many pages it was seen."""

    rule: str
    example: str
    count: int = 0
    pages: dict[str, None] = field(default_factory=dict)
    passes: list[str] = field(default_factory=list)

    def __str__(self) -> str:
        first = next(iter(self.pages), None)
        where = f" on {first}" if first else ""
        if len(self.pages) > 1:
            where += f" and {len(self.pages) - 1} more"
        return f"{self.rule}: {self.example} ({self.count} times{where}; {', '.join(self.passes)})"


def read_hits(log: str, spec: str, hits: dict[tuple[str, str], Hit]) -> None:
    """Add a log's hits. Two hits are the same when only the page or the numbers differ."""
    rule: str | None = None
    details: list[str] = []

    def close() -> None:
        if not rule:
            return
        for detail in details or ["no detail; read the log"]:
            try:
                detail = str(json.loads(detail))
            except ValueError:
                pass  # not a quoted string; keep it as it is
            text = " ".join(detail.split())
            page = PAGE.match(text)
            if page:
                text = text[page.end():]
            hit = hits.setdefault((rule, re.sub(r"-?\d+", "#", text)), Hit(rule, text))
            hit.count += 1
            if page:
                hit.pages.setdefault(page.group(1))
            if spec not in hit.passes:
                hit.passes.append(spec)

    for line in log.splitlines():
        started = VIOLATION.match(line)
        if started or STEP.match(line):
            close()
            rule, details = (started.group(1) if started else None), []
        elif rule and line.startswith("  - "):
            details.append(line[4:])
        elif rule and (value := VALUE.search(line)):
            details.append(value.group(1))
    close()


def run_pass(
    binary: Path, spec: str, seconds: int, url: str, out: Path, extra: list[str], hits: dict[tuple[str, str], Hit]
) -> str | None:
    """One Bombadil run. Adds its hits; returns why it ended early, or None."""
    width, height = PASSES[spec]
    log_path = out / f"{spec}.log"
    command = [
        *(str(binary), "browser", "test", "--headless", "--time-limit", f"{seconds}s"),
        *("--width", str(width), "--height", str(height), "--output-path", str(out / f"{spec}.bin")),
        *(*extra, url, f"{spec}.ts"),
    ]
    started = time.monotonic()
    timed_out = False
    with log_path.open("w", encoding="utf-8") as log:
        process = subprocess.Popen(command, cwd=out / "rules", stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            process.wait(timeout=seconds + 120)
        except subprocess.TimeoutExpired:
            timed_out = True
        finally:
            if process.poll() is None:
                # Chrome runs in a process group of its own. Bombadil closes it on an interrupt, not when killed.
                previous = {sig: signal.signal(sig, signal.SIG_IGN) for sig in (signal.SIGINT, signal.SIGTERM)}
                try:
                    process.send_signal(signal.SIGINT)
                    try:
                        process.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                finally:
                    for sig, handler in previous.items():
                        signal.signal(sig, handler)
    elapsed = time.monotonic() - started
    text = log_path.read_text(encoding="utf-8", errors="replace")
    read_hits(text, spec, hits)
    if timed_out:
        return f"{spec} did not stop {seconds + 120} s after it started"
    if elapsed < seconds:
        return f"{spec} ended after {elapsed:.0f} of {seconds} s: {''.join(text.strip().splitlines()[-1:])}"
    return None


def loopback(url: str) -> str:
    host = urlsplit(url).hostname or ""
    if urlsplit(url).scheme not in {"http", "https"} or not (
        host in {"localhost", "::1"} or host.endswith(".localhost") or re.fullmatch(r"127(\.\d{1,3}){3}", host)
    ):
        raise argparse.ArgumentTypeError(f"{url} is not on this machine; run a throwaway copy here")
    return url


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="Options after -- go to `bombadil browser test`, for example: -- --cookie 'session=VALUE'",
    )
    parser.add_argument("url", type=loopback, help="start page of the throwaway copy, on this machine")
    parser.add_argument("--throwaway", required=True, metavar="WHY", help="what makes the app AND its data disposable; kept in the summary")
    parser.add_argument("--minutes", type=float, default=20, help="total clicking time, split evenly over the passes (default 20)")
    parser.add_argument("--app-rules", type=Path, metavar="FILE", help="TypeScript file with this app's own rules and actions")
    parser.add_argument("--ignore", default="", metavar="CSS", help="elements the rules skip")
    parser.add_argument("--avoid", default=AVOID, metavar="REGEX", help="names never clicked (default: log out, sign out)")
    parser.add_argument("--min-target", type=int, default=44, metavar="PX", help="smallest touch target on a phone (default 44)")
    parser.add_argument("--out", type=Path, help="new folder for logs and recordings (default: in the system temp folder)")
    # Everything after "--" goes to Bombadil. argparse cannot split it off after a positional argument.
    split = sys.argv.index("--") if "--" in sys.argv else len(sys.argv)
    args, extra = parser.parse_args(sys.argv[1:split]), sys.argv[split + 1 :]
    if not args.throwaway.strip():
        parser.error("--throwaway needs a reason")
    if args.app_rules and not args.app_rules.is_file():
        parser.error(f"no such file: {args.app_rules}")
    if args.out and args.out.exists():
        parser.error(f"{args.out} exists; name a new folder")

    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    if args.out:
        out = args.out.resolve()
        out.mkdir(parents=True)
    else:
        out = Path(tempfile.mkdtemp(prefix="bombadil-ui-check-"))
    address = urlsplit(args.url)
    try:
        port = address.port or (443 if address.scheme == "https" else 80)
        socket.create_connection((address.hostname, port), timeout=10).close()
        binary = fetch()
    except (Blocked, OSError) as error:
        print(f"blocked: {error}", file=sys.stderr)
        return 3
    prepare(out, args.app_rules, args.ignore, args.avoid, args.min_target)

    seconds = max(1, round(args.minutes * 60 / len(PASSES)))
    hits: dict[tuple[str, str], Hit] = {}
    early = []
    for spec in PASSES:
        print(f"Running {spec} for {seconds} s", flush=True)
        problem = run_pass(binary, spec, seconds, args.url, out, extra, hits)
        if problem:
            early.append(problem)

    lines = [
        f"Distinct hits: {len(hits)} on {args.url}, {seconds} s per pass, Bombadil {VERSION}.",
        f"Throwaway because: {args.throwaway}",
        f"Ignored: {args.ignore or 'nothing'}. Never clicked: {args.avoid or 'nothing'}.",
        f"Logs and recordings: {out}",
        f"Bombadil binary: {binary}",
        *(f"- {hit}" for _, hit in sorted(hits.items())),
        *(f"- ENDED EARLY: {problem}" for problem in early),
    ]
    summary = "\n".join(lines) + "\n"
    (out / "summary.md").write_text(summary, encoding="utf-8")
    print(summary, end="")
    return 3 if early else 1 if hits else 0


if __name__ == "__main__":
    raise SystemExit(main())
