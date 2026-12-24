#!/usr/bin/env bash
# fm-delete-authority.sh - did the captain name exactly these items for deletion?
#
# The primary-session shell guard (docs/shell-guard.md) asks this script before
# a recursive delete outside scratch or a Docker prune runs. It is also how
# firstmate records a numbered cleanup offer for the captain to answer.
#
# Usage:
#   fm-delete-authority.sh offer --item <item> [--item <item>...]
#   fm-delete-authority.sh check --item <item> [--item <item>...]
#   fm-delete-authority.sh check --prune system|image|container|volume|network|builder
#       [--all] [--volumes] [-- <docker global options>]
#
# An item is an absolute path (~/ is expanded, a trailing slash dropped), a full
# or 12+ character Docker image or container id, a Docker container, volume, or
# network name, or `build-cache` for Docker's build cache.
#
# offer: write <state>/cleanup-offer-<n>.json, the exact items numbered from 1,
#   and print them with the words that approve them. <n> is never reused while
#   the file exists.
#   {"schema":"fm-cleanup-offer.v1","offer":<n>,"items":[{"n":1,"item":"..."}]}
# check: exit 0 when the captain's recorded words name every item, else exit 1
#   with the reason on stderr. --prune first lists what that prune would remove
#   now, and every one of those must be named; a list that cannot be read
#   refuses. `system` and `builder` also need `build-cache` named, because
#   Docker removes the cache without naming entries.
# exit 2: bad usage. exit 3: the offer could not be written.
#
# Words that name an item (last 24 hours, one whole recorded message, sentence,
# line, or button label, listed by `fm-captain-words.sh units` and then passed
# through `fm-captain-words.sh check`):
#   - A plain deletion of listed items: a deletion verb, then only the items
#     and filler such as "please", "the", "and", "both", or "these 2 folders".
#     Any other word (don't, except, if, keep, ...) disqualifies the sentence.
#     A path must be the exact path, not its parent, child, or a glob.
#   - A deletion of a numbered offer and nothing else: "Delete offer 7", or
#     "Delete offer 7 items 1, 3-5". The offer file must list the item and must
#     not have changed after the captain spoke. A decision button works only
#     when its whole label is those words; a leading symbol is ignored.
# No environment setting skips the check.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
OFFER_SCHEMA=fm-cleanup-offer.v1
WINDOW=24h
DOCKER_TIMEOUT=3
DOCKER_GLOBALS=()

usage() {
  sed -n '2,/^# No environment setting/p' "$SCRIPT_DIR/fm-delete-authority.sh" | sed 's/^# \{0,1\}//'
}

usage_error() {
  printf 'fm-delete-authority: %s\n' "$1" >&2
  exit 2
}

refuse() {
  printf 'fm-delete-authority: refused: %s\n' "$1" >&2
  exit 1
}

normalize_item() {
  local item=$1
  # shellcheck disable=SC2088 # A literal ~/ prefix is matched and expanded here.
  case "$item" in '~/'*) item=$HOME/${item#??} ;; esac
  while [ "$item" != / ] && [ "${item%/}" != "$item" ]; do item=${item%/}; done
  printf '%s\n' "$item"
}

read_items() {  # <items...>: one normalized item per line
  local item
  for item in "$@"; do
    case "$item" in
      ''|*[$'\n\r\t']*) usage_error "an item is one non-empty line" ;;
    esac
    normalize_item "$item"
  done
}

docker_read() {
  fm_run_timed "$DOCKER_TIMEOUT" docker ${DOCKER_GLOBALS[@]+"${DOCKER_GLOBALS[@]}"} "$@" 2>/dev/null
}

docker_inspect() {  # <format> <newline-separated ids>
  local format=$1 ids=()
  while IFS= read -r id; do [ -z "$id" ] || ids+=("$id"); done <<< "$2"
  [ "${#ids[@]}" -gt 0 ] || return 0
  docker_read inspect -f "$format" "${ids[@]}"
}

# Print "<id or name>[<TAB><other name>]" for everything the prune would remove.
prune_items() {  # <kind> <all> <volumes>
  local kind=$1 all=$2 volumes=$3 stopped='' keep used images
  if [ "$kind" = system ] || [ "$kind" = container ]; then
    stopped=$(docker_read ps -a --no-trunc -f status=created -f status=exited -f status=dead \
      --format '{{.ID}}\t{{.Names}}') || return 1
    printf '%s\n' "$stopped"
    stopped=$(printf '%s\n' "$stopped" | cut -f1)
  fi
  if [ "$kind" = system ] || [ "$kind" = image ]; then
    # A system prune removes stopped containers first, so only live ones keep
    # their image.
    if [ "$kind" = system ]; then
      keep=$(docker_read ps -q --no-trunc) || return 1
    else
      keep=$(docker_read ps -aq --no-trunc) || return 1
    fi
    used=$(docker_inspect '{{.Image}}' "$keep") || return 1
    if [ "$all" = 1 ]; then
      images=$(docker_read images -q --no-trunc) || return 1
    else
      images=$(docker_read images -q --no-trunc -f dangling=true) || return 1
    fi
    printf '%s\n' "$images" | sort -u | awk -v used="$used" '
      BEGIN { n = split(used, ids, "\n"); for (i = 1; i <= n; i++) kept[ids[i]] = 1 }
      !($0 in kept)'
  fi
  if [ "$kind" = system ] || [ "$kind" = network ]; then
    docker_read network ls --no-trunc -f dangling=true --format '{{.ID}}\t{{.Name}}' || return 1
  fi
  if [ "$kind" = volume ] || { [ "$kind" = system ] && [ "$volumes" = 1 ]; }; then
    docker_read volume ls -q -f dangling=true || return 1
    docker_inspect '{{range .Mounts}}{{if .Name}}{{println .Name}}{{end}}{{end}}' "$stopped" || return 1
  fi
  case "$kind" in system|builder) printf 'build-cache\n' ;; esac
}

offers_json() {  # every readable offer, with its last change time
  local file mtime
  for file in "$STATE"/cleanup-offer-*.json; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    mtime=$(stat -c %Y "$file" 2>/dev/null || stat -f %m "$file" 2>/dev/null) || continue
    jq -c --arg schema "$OFFER_SCHEMA" --arg name "$(basename "$file")" --argjson mtime "$mtime" '
      select(.schema == $schema and "cleanup-offer-\(.offer).json" == $name) | . + {mtime: $mtime}' "$file" 2>/dev/null
  done
}

# Print "<item number><TAB><approving words>" for every wanted item a recorded
# unit names. <wanted> is one item per line: its spellings, tab-separated.
approvals() {  # <wanted>
  local units offers
  units=$("$SCRIPT_DIR/fm-captain-words.sh" units --within "$WINDOW") || return 1
  offers=$(offers_json)
  printf '%s\n' "$units" | jq -rn --arg wanted "$1" --arg home "$FM_HOME" --arg user "$HOME" \
    --argjson offers "$(printf '%s\n' "$offers" | jq -sc .)" '
    def set(words): (words | split(" ") | map({(.): true}) | add);
    set("please ok okay yes yep aye sure go ahead and then now just") as $lead
    | set("delete remove rm rmi erase wipe prune clean clear") as $verbs
    | set("the these this those that both all exactly just only also and plus up out off now please file files folder folders dir dirs directory directories path paths image images container containers volume volumes network networks docker item items permanently recursively sudo") as $filler
    | def path_of: if startswith("~/") then $user + .[1:] elif startswith("/") then . else $home + "/" + . end
        | if length > 1 then sub("/+$"; "") else . end;
      def hex: sub("^sha256:"; "") | select(test("^[0-9a-f]{12,64}$"));
      # The items a unit names for deletion, or null when it says anything else.
      def named($spellings): .text | gsub("(?i)\\bbuild cache\\b"; "build-cache")
        | [splits("[\\s,;\"`()<>\\[\\]\u2018\u2019\u201c\u201d\u0027]+") | sub("[.:!]+$"; "")
           | select(test("[A-Za-z0-9/]"))]
        | (map(ascii_downcase) | [.[] as $t | $lead[$t] // false] | index(false)) as $at
        | if $at == null or ($verbs[.[$at] | ascii_downcase] | not) then null
          else [.[$at + 1:][] | select(($filler[ascii_downcase] // test("^(?:-{1,2}[A-Za-z][A-Za-z-]*|[0-9]{1,3})$")) | not)]
            | if all(.[]; contains("/") or . == "build-cache" or ([hex] | length > 0) or $spellings[.] == true)
              then . else null end
          end;
      def one: "#?[0-9]+(?: ?- ?[0-9]+)?";
      def offered: .text | ascii_downcase | sub("^[^a-z0-9]+"; "") | sub("[.! ]+$"; "")
        | capture("^(?:(?:please|ok|okay|yes|yep|aye|sure|go ahead|and),? )*(?:delete|remove|erase|wipe|prune|clean up)(?: exactly)?(?: all of)?(?: cleanup)? offer #?(?<offer>[0-9]+)(?:[:,]? (?:items?|numbers?)? ?(?<list>" + one + "(?:(?:, ?and |, ?| and | ?& ?| )" + one + ")*))?$")
        | {offer: (.offer | tonumber),
           ranges: (if .list == null then null
             else [.list | scan("([0-9]+)(?: ?- ?([0-9]+))?") | map(select(. != null) | tonumber) | [first, last]] end)};
      ($wanted | split("\n") | map(select(. != "") | split("\t") | map(select(. != "")))) as $items
      | ([$items[][] | {(.): true}] | add // {}) as $spellings
      | [inputs] | reverse
      | [.[] | . as $unit | {unit: $unit, names: named($spellings), offer: ([offered] | first)}] as $read
      | range($items | length) as $i | $items[$i] as $aliases
      | first($read[] | . as $r | select(
          (($r.names // []) | any(.[]; . as $name
            | any($aliases[]; . as $alias | $alias == $name
              or (($alias | startswith("/")) and ($name | contains("/")) and ($name | path_of) == $alias)
              or any($name | hex; . as $id | any($alias | hex; startswith($id))))))
          or ($r.offer != null and any($offers[]; .offer == $r.offer.offer and .mtime <= $r.unit.epoch
            and any(.items[]; . as $item | (.item as $listed | any($aliases[]; . == $listed
                or any($listed | hex; . as $id | any($aliases[] | hex; startswith($id)))))
              and ($r.offer.ranges == null or any($r.offer.ranges[]; .[0] <= $item.n and $item.n <= .[1])))))
        ) | "\($i)\t\($r.unit.text)")'
}

write_offer() {  # <items...>
  local items number=0 file existing
  [ "$#" -gt 0 ] || usage_error "offer needs at least one --item"
  items=$(read_items "$@") || exit 2
  mkdir -p "$STATE" || exit 3
  for existing in "$STATE"/cleanup-offer-*.json; do
    existing=${existing##*/cleanup-offer-}
    existing=${existing%.json}
    case "$existing" in ''|*[!0-9]*) continue ;; esac
    [ "$existing" -le "$number" ] || number=$existing
  done
  while :; do
    number=$((number + 1))
    file=$STATE/cleanup-offer-$number.json
    # noclobber makes a concurrent offer take the next number.
    (umask 077; set -C; : > "$file") 2>/dev/null && break
    [ -e "$file" ] || { printf 'fm-delete-authority: cannot write %s\n' "$file" >&2; exit 3; }
  done
  printf '%s\n' "$items" | jq -Rn --arg schema "$OFFER_SCHEMA" --argjson offer "$number" '
    {schema: $schema, offer: $offer, items: ([inputs] | to_entries | map({n: (.key + 1), item: .value}))}' > "$file" \
    || { printf 'fm-delete-authority: cannot write %s\n' "$file" >&2; exit 3; }
  jq -r '"Cleanup offer \(.offer)", (.items[] | "  \(.n). \(.item)"),
    "Approve with exactly: Delete offer \(.offer)   (or: Delete offer \(.offer) items 1, 2)"' "$file"
}

check_items() {  # <wanted: one item per line, spellings tab-separated>
  local wanted=$1 found index=0 line words missing='' count=0
  [ -n "$wanted" ] || return 0
  found=$(approvals "$wanted") || refuse "the captain's words record could not be read"
  while IFS= read -r line; do
    words=$(printf '%s\n' "$found" | awk -F '\t' -v i="$index" '$1 == i { print substr($0, length($1) + 2); exit }')
    index=$((index + 1))
    if [ -n "$words" ] && "$SCRIPT_DIR/fm-captain-words.sh" check --words "$words" --within "$WINDOW" >/dev/null 2>&1; then
      continue
    fi
    count=$((count + 1))
    [ "$count" -gt 5 ] || missing="${missing:+$missing, }${line%%$'\t'*}"
  done <<< "$wanted"
  [ "$count" -gt 0 ] || return 0
  [ "$count" -le 5 ] || missing="$missing, and $((count - 5)) more"
  refuse "the captain has not named $missing for deletion in the last $WINDOW. Delete only named items: list the exact paths or ids with bin/fm-delete-authority.sh offer --item <item>, show the captain that numbered offer, and wait for his \"Delete offer <n>\""
}

COMMAND=${1:-}
[ "$#" -eq 0 ] || shift
case "$COMMAND" in
  -h|--help|help) usage; exit 0 ;;
  offer|check) ;;
  *) usage >&2; exit 2 ;;
esac

ITEMS=()
PRUNE='' ALL=0 VOLUMES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --item) [ "$#" -ge 2 ] || usage_error "--item needs a value"; ITEMS+=("$2"); shift 2 ;;
    --prune)
      [ "$COMMAND" = check ] && [ "$#" -ge 2 ] || usage_error "--prune needs a value and belongs to check"
      case "$2" in system|image|container|volume|network|builder) PRUNE=$2 ;; *) usage_error "unknown prune kind: $2" ;; esac
      shift 2 ;;
    --all) ALL=1; shift ;;
    --volumes) VOLUMES=1; shift ;;
    --) shift; DOCKER_GLOBALS=("$@"); break ;;
    *) usage_error "unknown argument: $1" ;;
  esac
done
command -v jq >/dev/null 2>&1 || refuse "jq is required to read the captain's words record"

if [ "$COMMAND" = offer ]; then
  write_offer ${ITEMS[@]+"${ITEMS[@]}"}
elif [ -n "$PRUNE" ]; then
  LISTED=$(prune_items "$PRUNE" "$ALL" "$VOLUMES") \
    || refuse "Docker could not list what this prune would remove; remove named items with docker image rm, docker volume rm, or docker rm instead"
  check_items "$(printf '%s\n' "$LISTED" | awk 'NF && !seen[$0]++')"
else
  [ "${#ITEMS[@]}" -gt 0 ] || usage_error "check needs --item or --prune"
  LISTED=$(read_items "${ITEMS[@]}") || exit 2
  check_items "$LISTED"
fi
