#!/usr/bin/env bash
# tests/fm-teardown-force.sh - run a forced teardown in a test fixture with the
# captain's words on record.
#
# Usage: tests/fm-teardown-force.sh <fm-teardown.sh path> <task-id>
#
# bin/fm-teardown.sh --force needs --captain-instruction words found in the
# captain's words record (bin/fm-captain-words.sh). Suites that exercise what a
# forced teardown does, rather than its authority check, call this wrapper: it
# files "discard <task-id>" in the data dir that teardown itself resolves
# (FM_DATA_OVERRIDE, else FM_HOME, else FM_ROOT_OVERRIDE, else the script's own
# checkout), then runs <fm-teardown.sh> <task-id> --force --captain-instruction
# "discard <task-id>" under the caller's environment.
# It refuses to file anything outside a fm_test_tmproot fixture (a directory
# carrying .fm-test-fixture), so a test can never put words into a real home.
# The authority check itself is pinned in tests/fm-teardown.test.sh.
set -u

[ "$#" -eq 2 ] || { echo "usage: fm-teardown-force.sh <fm-teardown.sh> <task-id>" >&2; exit 2; }
teardown=$1
id=$2
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script_root="$(cd "$(dirname "$teardown")/.." && pwd)"
root="${FM_ROOT_OVERRIDE:-$script_root}"
home="${FM_HOME:-${FM_ROOT_OVERRIDE:-$root}}"
data="${FM_DATA_OVERRIDE:-$home/data}"

dir=$data
while :; do
  [ ! -e "$dir/.fm-test-fixture" ] || break
  parent=$(dirname "$dir")
  if [ "$parent" = "$dir" ]; then
    echo "fm-teardown-force: refusing: $data is not inside a test fixture" >&2
    exit 2
  fi
  dir=$parent
done

printf 'discard %s' "$id" | FM_DATA_OVERRIDE="$data" "$here/bin/fm-captain-words.sh" record \
  --channel terminal --author captain >/dev/null || exit 2
exec "$teardown" "$id" --force --captain-instruction "discard $id"
