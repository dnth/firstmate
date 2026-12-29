#!/usr/bin/env bash
# tests/fm-window-lookup.test.sh - resolving a recorded window or terminal to
# its task record: fm_backend_meta_for_window (bin/fm-backend.sh) and
# window_to_task (bin/fm-classify-lib.sh).
#
# The watcher resolves every window several times per cycle, so a lookup must
# not start a process per record, and it must answer from the records as they
# are now: a record that appears between two lookups can change the answer.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-window-lookup-tests)

# expect <state> <target> <task-of-record-or-empty> [<window_to_task answer>]:
# both lookups name the same record; window_to_task alone has a fallback.
expect() {
  local state=$1 target=$2 task=$3 named=${4-$3} want='' got
  [ -z "$task" ] || want="$state/$task.meta"
  got=$(fm_backend_meta_for_window "$target" "$state")
  [ "$got" = "$want" ] || fail "record for '$target' is '$got', expected '$want'"
  got=$(window_to_task "$target" "$state")
  [ "$got" = "$named" ] || fail "task for '$target' is '$got', expected '$named'"
}

test_lookup_rules() {
  local state="$TMP_ROOT/rules"
  mkdir -p "$state"
  fm_write_meta "$state/alpha.meta" window=sess:w1:p1 kind=ship
  fm_write_meta "$state/bravo.meta" window=sess:w1:p2 terminal=term-bravo kind=ship
  fm_write_meta "$state/charlie.meta" window=sess:old:p9 kind=ship window=sess:w2:p3
  fm_write_meta "$state/delta.meta" window=sess:dup:p4 kind=ship
  fm_write_meta "$state/echo.meta" window=sess:dup:p4 kind=scout
  fm_write_meta "$state/foxtrot.meta" window=sess:w6:p6 terminal=shared
  fm_write_meta "$state/golf.meta" window=shared terminal=term-old terminal=term-golf
  printf 'kind=ship\nwindow=sess:a=b:p7' > "$state/hotel.meta"
  ln -s "$state/missing" "$state/india.meta"

  expect "$state" sess:w1:p1 alpha
  expect "$state" term-bravo bravo
  # The last recorded value wins, and a superseded one no longer resolves.
  expect "$state" sess:w2:p3 charlie
  expect "$state" sess:old:p9 '' p9
  expect "$state" term-golf golf
  expect "$state" term-old '' term-old
  # The first matching record wins, whichever field matches.
  expect "$state" sess:dup:p4 delta
  expect "$state" shared foxtrot
  # A value may contain "=", and the last line may lack a newline.
  expect "$state" sess:a=b:p7 hotel
  # An unknown target falls back to the task named by its own shape.
  expect "$state" sess:fm-zulu '' zulu
  # An empty target never names a record, but window_to_task has always answered
  # it with the first record that lacks a window or a terminal.
  expect "$state" '' '' alpha
  expect "$TMP_ROOT/absent" sess:w1:p1 '' p1
  pass "windows and terminals resolve to the first record whose last value matches"
}

test_lookup_follows_changed_records() {
  local state="$TMP_ROOT/changes"
  mkdir -p "$state"
  fm_write_meta "$state/bravo.meta" window=sess:w1:p1
  fm_write_meta "$state/charlie.meta" window=sess:w1:p2
  expect "$state" sess:w1:p1 bravo
  expect "$state" sess:w1:p2 charlie

  # The product writes a record to a temp file and renames it into place, so
  # the new record can be older than an earlier lookup. It still sorts first.
  fm_write_meta "$TMP_ROOT/alpha.tmp" window=sess:w1:p1
  touch -t 200001010000 "$TMP_ROOT/alpha.tmp"
  mv -f "$TMP_ROOT/alpha.tmp" "$state/alpha.meta"
  expect "$state" sess:w1:p1 alpha

  fm_write_meta "$state/alpha.meta" window=sess:moved:p7
  expect "$state" sess:moved:p7 alpha
  expect "$state" sess:w1:p1 bravo
  rm -f "$state/charlie.meta"
  expect "$state" sess:w1:p2 '' p2
  pass "a lookup answers from the records as they are now"
}

# A record holding a NUL byte is corrupted, for example zero-filled by a crash.
# fm_meta_get reads no fields from it, so matching it would hand a caller a
# target whose other fields are empty.
test_lookup_refuses_a_record_with_a_nul_byte() {
  local state="$TMP_ROOT/nul"
  mkdir -p "$state"
  printf 'window=nul\0x:1\nterminal=after-nul\n' > "$state/alpha.meta"
  printf 'window=sess:w1:p1\nkind=ship\n\0\0\0' > "$state/bravo.meta"
  fm_write_meta "$state/charlie.meta" window=sess:w1:p1
  expect "$state" after-nul '' after-nul
  expect "$state" nulx:1 '' 1
  expect "$state" sess:w1:p1 charlie
  local empty i record
  i=0
  for record in 'window=x\0y\nterminal=\n' 'window=x\0y\nterminal=t\n' 'window=w1\nterminal=t1\n\0\0'; do
    i=$((i + 1))
    empty="$TMP_ROOT/nul-empty-$i"
    mkdir -p "$empty"
    printf '%b' "$record" > "$empty/a.meta"
    printf 'window=w2\n' > "$empty/b.meta"
    expect "$empty" '' '' a
    expect "$empty" w2 b
  done
  pass "a record holding a NUL byte has no fields: it matches only an empty target"
}

test_lookup_starts_no_process_per_record() {
  local state="$TMP_ROOT/many" i starts
  mkdir -p "$state"
  for ((i = 100; i < 140; i++)); do
    fm_write_meta "$state/t$i.meta" "window=sess:w$i:p1" "terminal=term-$i" kind=ship
  done
  # Every traced command in a forked child is a process the lookup started.
  PS4='+ $BASH_SUBSHELL ' bash -c '
    . "$1/bin/fm-backend.sh"; . "$1/bin/fm-classify-lib.sh"
    set -x
    fm_backend_meta_for_window term-139 "$2"
    window_to_task term-139 "$2"
  ' _ "$ROOT" "$state" > "$TMP_ROOT/out" 2> "$TMP_ROOT/trace" || fail "the traced lookups failed"
  [ "$(cat "$TMP_ROOT/out")" = "$state/t139.metat139" ] || fail "the traced lookups answered '$(cat "$TMP_ROOT/out")'"
  grep -q '^+ 0 ' "$TMP_ROOT/trace" || fail "the lookups left no trace to count"
  starts=$(awk '$1 ~ /^\++$/ && ($2 > 0 || $3 ~ /^(basename|cat|cut|grep|sed|tail)$/) { n++ } END { print n + 0 }' "$TMP_ROOT/trace")
  [ "$starts" -eq 0 ] || fail "two lookups over 40 records ran $starts commands in child processes"
  pass "a lookup starts no process per record"
}

# A recorded path may hold bytes that are not valid in the caller's locale, such
# as a multibyte character cut short. fm_meta_get (grep) reads lines as bytes,
# so the next line still resolves; a lookup must not merge it into the previous one.
test_lookup_reads_lines_as_bytes() {
  local state="$TMP_ROOT/bytes" loc
  mkdir -p "$state"
  printf 'worktree=/w/caf\303\nwindow=sess:w1:p1\n' > "$state/alpha.meta"
  printf 'home=/h/\360\237\232\nterminal=term-bravo\n' > "$state/bravo.meta"
  for loc in C.UTF-8 C.utf8 en_US.UTF-8 en_US.utf8; do
    LC_ALL=$loc bash -c 'case "$(locale charmap 2>/dev/null)" in UTF-8) exit 0 ;; esac; exit 1' 2>/dev/null && break
    loc=
  done
  [ -n "$loc" ] || { pass "a lookup reads lines as bytes (skipped: no UTF-8 locale)"; return 0; }
  [ "$(fm_meta_get "$state/alpha.meta" window)" = sess:w1:p1 ] || fail "fm_meta_get misread the window"
  LC_ALL=$loc expect "$state" sess:w1:p1 alpha
  LC_ALL=$loc expect "$state" term-bravo bravo
  pass "a lookup reads lines as bytes, whatever the locale"
}

test_lookup_rules
test_lookup_refuses_a_record_with_a_nul_byte
test_lookup_follows_changed_records
test_lookup_starts_no_process_per_record
test_lookup_reads_lines_as_bytes
