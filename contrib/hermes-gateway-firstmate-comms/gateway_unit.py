"""Record which service unit runs this gateway, for ``bin/fm-ext-gateway.sh``.

At registration the plugin writes ``state/ext-gateway.json`` in the Firstmate
home it serves, when that home has opted into the bridge. The record names the
systemd unit the gateway process runs in, read from the process's own cgroup,
so Firstmate restarts the gateway that actually loaded this plugin without a
hard-coded unit name. A gateway outside a systemd unit records an empty unit,
and the restart helper then skips with that reason.
"""

from __future__ import annotations

import json
import logging
import os
import re
import tempfile
import time
from pathlib import Path

logger = logging.getLogger(__name__)

RECORD_NAME = "ext-gateway.json"
_USER_MANAGER = re.compile(r"^user@[0-9]+\.service$")


def systemd_unit(cgroup_text: str) -> tuple[str, str]:
    """``(scope, unit)`` from ``/proc/<pid>/cgroup`` text, or ``("", "")``.

    ``scope`` is ``user`` for a unit under a user manager (``user@<uid>.service``)
    and ``system`` otherwise. The unified (cgroup v2) line wins over v1 lines.
    """
    paths = []
    for line in cgroup_text.splitlines():
        parts = line.split(":", 2)
        if len(parts) != 3:
            continue
        if parts[0] == "0" and parts[1] == "":
            paths.insert(0, parts[2])
        elif parts[1] == "name=systemd":
            paths.append(parts[2])
    for path in paths:
        parts = [part for part in path.split("/") if part]
        units = [i for i, part in enumerate(parts) if part.endswith(".service")]
        if not units:
            continue
        unit = parts[units[-1]]
        if _USER_MANAGER.match(unit):
            continue
        manager = any(_USER_MANAGER.match(part) for part in parts[:units[-1]])
        return ("user" if manager else "system"), unit
    return "", ""


def record_gateway(home: Path, hermes_home: Path | None) -> None:
    """Write ``state/ext-gateway.json`` for an opted-in home; never raises."""
    bridge = home / "config" / "ext-bridge"
    if bridge.is_symlink() or not bridge.is_file():
        return
    try:
        cgroup = Path("/proc/self/cgroup").read_text(encoding="utf-8")
    except OSError:
        cgroup = ""
    scope, unit = systemd_unit(cgroup)
    record = {
        "unit": unit,
        "scope": scope,
        "pid": os.getpid(),
        "hermes_home": str(hermes_home or ""),
        "recorded_at": int(time.time()),
    }
    state = home / "state"
    try:
        state.mkdir(mode=0o700, parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=state, prefix=f".{RECORD_NAME}.")
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(record, handle)
            handle.write("\n")
        os.replace(tmp, state / RECORD_NAME)
    except OSError as err:
        logger.warning("firstmate-comms: gateway record not written: %s", err)
        return
    logger.info("firstmate-comms: gateway recorded as %s", f"{scope} unit {unit}" if unit else "no systemd unit")
