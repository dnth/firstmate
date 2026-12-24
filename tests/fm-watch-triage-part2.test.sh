#!/usr/bin/env bash
# tests/fm-watch-triage-part2.test.sh - part 2 of the watcher wake-triage suite.
# tests/fm-watch-triage.test.sh defines every case and owns the part lists (its
# "parts" section); this script only selects part 2, so the suite's cases spread
# over separate portable serial CI shards.
set -u
FM_WATCH_TRIAGE_PART=2
# shellcheck source=tests/fm-watch-triage.test.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-triage.test.sh"
