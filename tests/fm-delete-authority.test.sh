#!/usr/bin/env bash
# Behavior tests for bin/fm-delete-authority.sh: which recorded captain words
# name an item for deletion, how a numbered cleanup offer is answered, and what
# a Docker prune must have named. The guard that asks this script is tested in
# tests/fm-shell-guard-pretool-check.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

AUTHORITY="$ROOT/bin/fm-delete-authority.sh"
TMP_ROOT=$(fm_test_tmproot fm-delete-authority)
CASE=0

new_home() {
  CASE=$((CASE + 1))
  HOME_DIR="$TMP_ROOT/home-$CASE"
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state"
}

say() {  # <text> [<channel>] [<seconds ago>]
  printf '%s' "$1" | FM_DATA_OVERRIDE="$HOME_DIR/data" "$ROOT/bin/fm-captain-words.sh" record \
    --channel "${2:-terminal}" --author captain --at-epoch "$(($(date +%s) - ${3:-0}))" \
    || fail "could not record: $1"
}

authority() {
  FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' "$AUTHORITY" "$@"
}

names() {  # <words> <item>...
  local words=$1 args=() item
  shift
  new_home
  say "$words"
  for item in "$@"; do args+=(--item "$item"); done
  authority check "${args[@]}" 2>/dev/null
}

test_words_must_name_the_exact_path() {
  names "Delete /srv/cache/old" /srv/cache/old || fail "an exact path was refused"
  names "ok, please remove \`/srv/cache/old/\` and ~/junk." /srv/cache/old "$HOME/junk" || fail "two exact paths were refused"
  names $'Delete these 2 folders:\n- /srv/a\n- /srv/b' /srv/a /srv/b || fail "a listed deletion was refused"
  names "Looks good. Delete /srv/a. Merge PR 7." /srv/a || fail "one whole sentence of a message was refused"
  names "delete data/old-report" "$HOME_DIR/data/old-report" && fail "a relative path matched another home"
  new_home; say "delete data/old-report"
  authority check --item "$HOME_DIR/data/old-report" || fail "a path relative to the home was refused"

  local refused
  for refused in "Delete /srv/cache" "Delete /srv/cache/old/sub" "Delete /srv/cache/OLD" "clean up done work" \
    "Don't delete /srv/cache/old" "Delete everything except /srv/cache/old" "Delete /srv/cache/old if it is empty" \
    "Delete /srv/cache/old?" "How big is /srv/cache/old" "Delete /srv/x but keep /srv/cache/old"; do
    ! names "$refused" /srv/cache/old || fail "words that do not order this deletion were accepted: $refused"
  done
  ! names "Delete /srv/a" /srv/a /srv/b || fail "one named path covered a second"
  new_home; say "Delete /srv/a" terminal 90000
  ! authority check --item /srv/a 2>/dev/null || fail "words older than 24 hours were accepted"
  new_home
  ! authority check --item /srv/a 2>/dev/null || fail "an absent words record authorized a deletion"
  pass "only a whole recorded sentence that orders the exact path's deletion names it"
}

test_offer_is_answered_by_number() {
  local out
  new_home
  out=$(authority offer --item /srv/a --item /srv/b/ --item 0123456789ab) || fail "offer failed"
  assert_contains "$out" "Delete offer 1" "the offer must print the words that approve it"
  ! authority check --item /srv/a 2>/dev/null || fail "an unanswered offer authorized its items"
  say "yes, delete offer 1 items 1 and 3"
  authority check --item /srv/a --item 0123456789ab || fail "the numbered items were refused"
  ! authority check --item /srv/b 2>/dev/null || fail "an item the captain did not number was accepted"
  say "⭐ Delete offer 1" discord-button
  authority check --item /srv/a --item /srv/b || fail "a full button label did not approve the whole offer"
  ! authority check --item /srv/c 2>/dev/null || fail "an item outside the offer was accepted"
  authority offer --item /srv/d >/dev/null || fail "second offer failed"
  ! authority check --item /srv/d 2>/dev/null || fail "approval of offer 1 covered offer 2"

  new_home
  authority offer --item /srv/a --item /srv/b --item /srv/c --item /srv/d >/dev/null
  say "Delete offer 1 items 2-3"
  authority check --item /srv/b --item /srv/c || fail "an item range was refused"
  ! authority check --item /srv/d 2>/dev/null || fail "an item past the range was accepted"
  for out in "don't delete offer 1" "Delete offer 1 except item 4" "Delete offer 1 tomorrow" "Is offer 1 safe to delete?"; do
    say "$out"
    ! authority check --item /srv/d 2>/dev/null || fail "words that do not approve the offer were accepted: $out"
  done
  pass "a numbered offer authorizes exactly the items the captain approved"
}

test_offer_changed_after_approval_is_refused() {
  new_home
  authority offer --item /srv/a >/dev/null
  say "Delete offer 1" terminal 60
  ! authority check --item /srv/a 2>/dev/null || fail "words older than the offer approved it"
  pass "words spoken before the offer's last change never approve it"
}

# A docker whose lists are fixed: image live1 is used by a running container,
# image held2 only by a stopped one, and image dang3 is dangling.
make_docker() {
  local bin
  bin=$(fm_fakebin "$HOME_DIR/fake")
  cat > "$bin/docker" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_DOCKER_DOWN:-}" ] || exit 1
live=sha256:1111111111111111111111111111111111111111111111111111111111111111
held=sha256:2222222222222222222222222222222222222222222222222222222222222222
dang=sha256:3333333333333333333333333333333333333333333333333333333333333333
case "$*" in
  'ps -a --no-trunc -f '*) printf 'cccccccccccccccc\tstopped-web\n' ;;
  'ps -q --no-trunc') echo aaaaaaaaaaaaaaaa ;;
  'ps -aq --no-trunc') printf 'aaaaaaaaaaaaaaaa\ncccccccccccccccc\n' ;;
  'inspect -f {{.Image}} aaaaaaaaaaaaaaaa') echo "$live" ;;
  'inspect -f {{.Image}} aaaaaaaaaaaaaaaa cccccccccccccccc') printf '%s\n' "$live" "$held" ;;
  'inspect -f {{range .Mounts}}'*) echo web_data ;;
  'images -q --no-trunc') printf '%s\n' "$live" "$held" "$dang" ;;
  'images -q --no-trunc -f dangling=true') echo "$dang" ;;
  'network ls '*) printf 'eeeeeeeeeeeeeeee\told_net\n' ;;
  'volume ls '*) echo loose_data ;;
  *) echo "unexpected docker $*" >&2; exit 9 ;;
esac
SH
  chmod +x "$bin/docker"
  FAKE_PATH="$bin:$PATH"
}

prune() {
  PATH="$FAKE_PATH" authority check --prune "$@"
}

test_prune_needs_every_removed_object_named() {
  local err
  new_home; make_docker
  err=$(prune image --all 2>&1) && fail "an unnamed image prune was accepted"
  assert_contains "$err" "sha256:3333" "the refusal must name what the prune would remove"
  assert_not_contains "$err" "sha256:1111" "an image a container uses is not a prune target"
  say "Delete image 333333333333"
  prune image || fail "a prune of the one named dangling image was refused"
  prune image --all || fail "image prune -a keeps images a stopped container uses, so one name was enough"
  ! prune system 2>/dev/null || fail "a system prune passed with only an image named"
  say "Delete stopped-web, old_net, 333333333333 and the build cache"
  prune system || fail "a system prune with every object named was refused"
  ! prune system --all 2>/dev/null || fail "system prune -a also removes the stopped container's unnamed image"
  ! prune system --volumes 2>/dev/null || fail "system prune --volumes removed unnamed volumes"
  authority offer --item web_data --item loose_data >/dev/null
  say "Delete offer 1"
  prune volume || fail "a volume prune fully covered by an approved offer was refused"
  ! FAKE_DOCKER_DOWN=1 prune image 2>/dev/null || fail "a prune whose targets could not be listed was accepted"
  pass "a Docker prune passes only when every object it would remove is named"
}

test_words_must_name_the_exact_path
test_offer_is_answered_by_number
test_offer_changed_after_approval_is_refused
test_prune_needs_every_removed_object_named
