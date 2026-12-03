#!/usr/bin/env bash
# Usage: source bin/fm-composer-lib.sh, then call its composer classification or width helpers.
# bin/fm-composer-lib.sh - the ONE fleet-wide owner of composer-content
# classification, shared by every session-provider adapter: the tmux path
# through bin/fm-tmux-lib.sh, and bin/backends/{herdr,orca,cmux}.sh directly.
#
# WHY THIS EXISTS (task fm-composer-shellglyph-safety): the four adapters each
# carried their own copy of the "is this composer row empty / pending / not an
# agent composer" decision, and the copies drifted. The dangerous drift: a BARE
# shell prompt glyph (`>`, `$`, `%`, `#`) - what a pane shows once its agent has
# exited to a plain login shell - was treated as an empty, ready-to-inject
# AGENT composer. The away-mode escalation injector (bin/fm-supervise-daemon.sh)
# reads composer-emptiness to decide whether a pane is a safe injection target,
# so a dead-shell pane misread as "empty" meant an escalation could be typed
# into (and, worst case, executed by) that shell. Consolidating the one decision
# here means the safety rule cannot silently drift across adapters again.
#
# THE SAFETY RULE this owner enforces: a bare shell prompt glyph is a genuine
# empty agent composer ONLY when it appears INSIDE a real agent-composer
# container - a bordered composer box, where the harness draws its own prompt
# glyph (e.g. claude's older `| > ... |`). On a bare, unstructured row it is a
# dead-shell prompt and is NEVER "empty"; it classifies as `unknown` (not a safe
# injection target). The AGENT prompt glyphs `❯` (claude) and `›` (codex) are a
# genuine empty agent composer either way, bordered or bare.
#
# GHOST/PLACEHOLDER TEXT is the other half of this owner (task
# afk-herdr-false-pending): a harness fills an otherwise-empty composer with
# de-emphasized ghost text - claude's rotating prompt suggestion, codex's idle
# suggestion, grok's placeholder - which a plain capture cannot tell apart from
# text a human typed, so the away-mode injector reads the idle pane as "pending
# input" and defers every escalation (the overnight wedge that motivated this
# consolidation). fm_composer_strip_ghost is the ONE ANSI-aware extractor of
# "real typed content": it drops every de-emphasized run - dim/faint (SGR 2, how
# claude and codex render ghost text) AND a dark/muted TRUECOLOR foreground (how
# grok renders placeholder/hint text) - and keeps only normal-intensity,
# normally-coloured text. Consolidating it here means the two ANSI-capable
# adapters (tmux via bin/fm-tmux-lib.sh, herdr via bin/backends/herdr.sh) cannot
# drift into per-harness one-off strips again; the previous herdr-only faint
# byte-pattern check missed claude's own dim ghost (its prompt glyph is not
# bold-wrapped) and no adapter covered grok's truecolor placeholder at all.
#
# Each adapter still owns its own CAPTURE and structural row-finding, because
# those use genuinely different primitives (tmux's visible-pane box scan,
# herdr's ANSI tail scan, orca/cmux's plain read-screen). Once an adapter has a
# candidate composer row it hands the RAW styled row to
# fm_composer_strip_ghost for the real-typed-content extraction, strips the box
# borders, trims, and hands the result plus a <bordered> flag to
# fm_composer_classify_content for the shared
# empty|pending|unknown verdict. orca/cmux read a plain (unstyled) screen so
# they have no ghost styling to strip and rely on the idle-placeholder match
# below. Re-sourcing is a cheap idempotent redefinition, so this file needs no
# include guard (matching bin/fm-tmux-lib.sh).

# Plain-capture fallback for verified idle placeholders. ANSI-capable readers
# normally remove these dim/muted runs through fm_composer_strip_ghost first;
# the exact list prevents a degraded plain capture from treating the Hermes
# v0.20.0 composer as pending without making arbitrary `Try "..."` user text
# disappear. OMC's lone `✻` empty prompt glyph and Grok's existing placeholder
# are retained in this same owner.
FM_COMPOSER_IDLE_RE=${FM_COMPOSER_IDLE_RE:-'^(Type a message\.\.\.|Ask me anything…|Try "explain this codebase"|Try "write a test for…"|Try "refactor the auth module"|Try "/help" for commands|Try "fix the lint errors"|Try "how does the config loader work\?"|Ctrl\+C to interrupt…|✻)$'}

fm_composer_agy_placeholder() {  # <raw-row of a verified agy composer>
  local row=$1 placeholder=$'\033[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)'
  # Herdr serializes the same bright-black foreground as indexed color 8.
  row=${row//$'\033[38;5;8m'/$'\033[90m'}
  row="${row%"${row##*[![:space:]]}"}"
  case "$row" in
    *"$placeholder"|*"$placeholder"$'\033[39m'|*"$placeholder"$'\033[0m')
      row=$(printf '%s\n' "${row%"$placeholder"*}" | fm_composer_strip_ansi)
      [[ "$row" =~ ^[[:space:]]*\>[[:space:]]*$ ]]
      ;;
    *) return 1 ;;
  esac
}

fm_composer_agy_frame_state() {  # <styled-pane> [one-based-cursor-row]
  local pane=$1 cursor=${2:-0} frame top lines row plain
  frame=$(printf '%s\n' "$pane" | fm_composer_strip_ansi | awk -v cursor="$cursor" '
    {
      row = $0
      sub(/^[[:space:]]+/, "", row)
      sub(/[[:space:]]+$/, "", row)
      prompt[NR] = row ~ /^>( |$)/
      width = length(row)
      if (width && gsub(/─/, "", row) && row == "") {
        rule[NR] = width
        closing_width = width
      }
    }
    END {
      for (i = 1; i <= NR; i++) {
        if (!(i in rule)) continue
        if (rule[i] > closing_width) {
          if (prompt[i + 1]) wider_open[rule[i]] = 1
          else delete wider_open[rule[i]]
        }
        if (rule[i] != closing_width) continue
        if (opening) {
          if (closing) exit
          closing = i
        }
        if (prompt[i + 1]) {
          if (opening) exit
          opening = i
        }
      }
      for (width in wider_open) exit
      if (closing && (!cursor || (opening < cursor && cursor < closing)))
        print opening, closing - opening - 1
    }
  ')
  if [ -z "$frame" ]; then
    printf 'unknown'
    return
  fi
  read -r top lines <<< "$frame"
  if [ "$lines" -ne 1 ]; then
    printf 'pending'
    return
  fi
  row=$(printf '%s\n' "$pane" | sed -n "$((top + 1))p")
  plain=$(printf '%s\n' "$row" | fm_composer_strip_ansi)
  plain="${plain#"${plain%%[![:space:]]*}"}"
  plain="${plain%"${plain##*[![:space:]]}"}"
  if [ "$plain" = '>' ] || fm_composer_agy_placeholder "$row"; then
    printf 'empty'
  else
    printf 'pending'
  fi
}

# FM_COMPOSER_UNICODE_SPACES: the Unicode whitespace a terminal capture can
# carry that a byte-level ASCII comparison must still treat as space (the
# pre-Enter payload proof in bin/backends/herdr.sh compares read-back composer
# content against the typed payload). Built from octal escapes rather than
# written literally so each entry stays reviewable in source instead of being
# an invisible character:
#   U+0085 NEXT LINE                  U+00A0 NO-BREAK SPACE
#   U+1680 OGHAM SPACE MARK           U+2000..U+200A EN QUAD..HAIR SPACE
#   U+2028 LINE SEPARATOR             U+2029 PARAGRAPH SEPARATOR
#   U+202F NARROW NO-BREAK SPACE      U+205F MEDIUM MATHEMATICAL SPACE
#   U+3000 IDEOGRAPHIC SPACE
# ASCII whitespace is absent because POSIX `[[:space:]]` already covers it.
# U+200B ZERO WIDTH SPACE is deliberately absent: Unicode gives it
# White_Space=No (a format character), so listing it would substitute this
# owner's own guess for the property it claims to follow.
FM_COMPOSER_UNICODE_SPACES=()
for _fm_composer_space_octal in \
  '\0302\0205' '\0302\0240' '\0341\0232\0200' \
  '\0342\0200\0200' '\0342\0200\0201' '\0342\0200\0202' '\0342\0200\0203' \
  '\0342\0200\0204' '\0342\0200\0205' '\0342\0200\0206' '\0342\0200\0207' \
  '\0342\0200\0210' '\0342\0200\0211' '\0342\0200\0212' \
  '\0342\0200\0250' '\0342\0200\0251' '\0342\0200\0257' \
  '\0342\0201\0237' '\0343\0200\0200'; do
  printf -v _fm_composer_space_utf8 '%b' "$_fm_composer_space_octal"
  FM_COMPOSER_UNICODE_SPACES+=("$_fm_composer_space_utf8")
done
unset -v _fm_composer_space_octal _fm_composer_space_utf8

# fm_composer_normalize_spaces_var: the ONE Unicode-whitespace mapping.
# Replaces in place through the named variable so no caller needs a subshell.
# Substitution, never deletion: deleting would silently join "foo<NBSP>bar"
# into one token, while a space preserves the separation the harness drew.
fm_composer_normalize_spaces_var() {  # <varname>
  local __fmns_name=$1 __fmns_text=${!1} __fmns_space
  for __fmns_space in "${FM_COMPOSER_UNICODE_SPACES[@]}"; do
    __fmns_text=${__fmns_text//"$__fmns_space"/ }
  done
  printf -v "$__fmns_name" '%s' "$__fmns_text"
}

fm_composer_strip_braille() {
  LC_ALL=C awk '
    {
      out = ""
      for (i = 1; i <= length($0);) {
        if (i + 2 <= length($0) \
            && substr($0, i, 1) == "\342" \
            && substr($0, i + 1, 1) ~ /^[\240-\243]$/ \
            && substr($0, i + 2, 1) ~ /^[\200-\277]$/) {
          i += 3
        } else {
          out = out substr($0, i, 1)
          i++
        }
      }
      print out
    }
  '
}


# Keep the Node program's heredoc outside command substitution: stock Bash
# 3.2 misparses that nesting and reports a later, unrelated case terminator.
fm_composer_node_width() {  # <canonical-node> <row>
  "$1" - "$2" 2>/dev/null <<'JS'
const input = process.argv[2];
if (input === undefined || /[\u0000-\u001f\u007f-\u009f]/u.test(input)) process.exit(1);

const isFullwidth = codePoint => codePoint >= 0x1100 && (
  codePoint <= 0x115f ||
  codePoint === 0x2329 ||
  codePoint === 0x232a ||
  (codePoint >= 0x2e80 && codePoint <= 0x303e) ||
  (codePoint >= 0x3040 && codePoint <= 0xa4cf) ||
  (codePoint >= 0xac00 && codePoint <= 0xd7a3) ||
  (codePoint >= 0xf900 && codePoint <= 0xfaff) ||
  (codePoint >= 0xfe10 && codePoint <= 0xfe19) ||
  (codePoint >= 0xfe30 && codePoint <= 0xfe6f) ||
  (codePoint >= 0xff00 && codePoint <= 0xff60) ||
  (codePoint >= 0xffe0 && codePoint <= 0xffe6) ||
  (codePoint >= 0x1b000 && codePoint <= 0x1b001) ||
  (codePoint >= 0x1f200 && codePoint <= 0x1f251) ||
  (codePoint >= 0x20000 && codePoint <= 0x3fffd)
);

const isEmojiPresentation = /\p{Emoji_Presentation}/u;
const isEmoji = /\p{Emoji}/u;
const isEmojiModifier = /\p{Emoji_Modifier}/u;
const isEmojiModifierBase = /\p{Emoji_Modifier_Base}/u;
const isJoinedEmoji = /\p{Extended_Pictographic}[\p{Mark}\p{Emoji_Modifier}\ufe0e\ufe0f]*\u200d\p{Extended_Pictographic}/u;
const isRegionalIndicator = /\p{Regional_Indicator}/u;
const isRegionalIndicatorFlag = /^(?:\p{Regional_Indicator}){2}$/u;
const isKeycapBase = /^[#*0-9]$/u;
const isKeycapSequence = /^[#*0-9]\ufe0f?\u20e3$/u;
const isMarkOrFormat = /[\p{Mark}\p{Cf}\ufe0e\ufe0f]/u;
// Node's Unicode 17 property data exposes reserved emoji slots that the
// OMP 17.3.8 / Bun 1.3.14 width table keeps narrow unless VS16 is present.
const isBunNarrowEmojiOverride = codePoint =>
  codePoint === 0x1f6d8 ||
  (codePoint >= 0x1fa89 && codePoint <= 0x1fa8a) ||
  (codePoint >= 0x1fa8e && codePoint <= 0x1fa8f) ||
  codePoint === 0x1fabe ||
  codePoint === 0x1fac6 ||
  codePoint === 0x1fac8 ||
  codePoint === 0x1facd ||
  codePoint === 0x1fadc ||
  codePoint === 0x1fadf ||
  (codePoint >= 0x1fae9 && codePoint <= 0x1faea) ||
  codePoint === 0x1faef;
const isEmojiPresentationBase = character =>
  isEmojiPresentation.test(character) &&
  !isBunNarrowEmojiOverride(character.codePointAt(0)) &&
  !isEmojiModifier.test(character) &&
  !isRegionalIndicator.test(character);
const componentWidth = character => {
  if (isBunNarrowEmojiOverride(character.codePointAt(0))) return 1;
  if (isEmojiModifier.test(character)) return 2;
  if (isRegionalIndicator.test(character)) return 1;
  if (isEmojiPresentation.test(character)) return 2;
  return isFullwidth(character.codePointAt(0)) ? 2 : 1;
};
const segmenter = new Intl.Segmenter("en", { granularity: "grapheme" });
const stringWidth = value => {
  let width = 0;
  for (const { segment } of segmenter.segment(value)) {
    const components = [...segment].filter(character => !isMarkOrFormat.test(character));
    if (components.length === 0) continue;
    const base = components[0];
    const hasVS16 = /[\ufe0f]/u.test(segment);
    const hasEmojiBase =
      isEmojiPresentationBase(base) ||
      isEmojiModifierBase.test(base) ||
      (hasVS16 && isEmoji.test(base) && !isEmojiModifier.test(base) && !isKeycapBase.test(base));
    const hasOnlyEmojiModifiers =
      components.length > 1 &&
      components.slice(1).every(character => isEmojiModifier.test(character));
    const hasDanglingEmojiJoiner =
      /\u200d$/u.test(segment) &&
      isEmoji.test(base) &&
      !isBunNarrowEmojiOverride(base.codePointAt(0));
    if (
      isRegionalIndicatorFlag.test(segment) ||
      isKeycapSequence.test(segment) ||
      isJoinedEmoji.test(segment) ||
      hasDanglingEmojiJoiner ||
      (hasEmojiBase && hasOnlyEmojiModifiers)
    ) {
      width += 2;
    } else if (hasVS16 && isEmoji.test(base) && !isEmojiModifier.test(base) && !isKeycapBase.test(base)) {
      width += 2;
    } else {
      width += components.reduce((total, character) => total + componentWidth(character), 0);
    }
  }
  return width;
};
const compatibilityFixtures = [
  ["0\ufe0f", 1],
  ["1\u20e3", 2],
  ["✍🏻", 2],
  ["하", 3],
  ["\u{1fae9}", 1],
  ["👩‍👩‍👧‍👦", 2],
];
if (compatibilityFixtures.some(([value, expected]) => stringWidth(value) !== expected)) process.exit(1);
process.stdout.write(String(stringWidth(input)));
JS
}

# fm_composer_terminal_width: print the terminal-cell width of one OMP
# structural row through the task-bound runtime and entrypoint identities.
# Legacy Bun-script OMP uses Bun.stringWidth. Standalone OMP uses a Node
# fallback behaviorally pinned by compiled OMP 17.3.8 / Bun 1.3.14 fixtures;
# it never passes OMP's `-e` extension flag as Bun evaluation or relies on
# locale-sensitive `fold`/`wc` behavior.
# Missing, relative, non-executable, or malformed support returns nonzero so
# callers classify the candidate as unknown.
fm_composer_terminal_width() {  # <row> [canonical-runtime] [canonical-omp]
  local bun=${2:-${FM_OMP_BUN:-}} omp=${3:-${FM_OMP_BIN:-}} out node_bin runtime_kind
  case "$bun" in /*) ;; *) return 1 ;; esac
  [ -x "$bun" ] || return 1
  # A standalone compiled OMP entrypoint is not an evaluable Bun runtime.
  # Select the local Node-compatible width path before probing it with `-e`.
  if [ -n "$omp" ] && [ "$bun" = "$omp" ]; then
    node_bin=$(command -v node 2>/dev/null) || return 1
    case "$node_bin" in /*) ;; *) return 1 ;; esac
    [ -x "$node_bin" ] || return 1
    out=$(fm_composer_node_width "$node_bin" "$1") || return 1
    case "$out" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s' "$out"
    return 0
  fi
  # Standalone OMP records a Node-compatible runtime separately from its
  # entrypoint in some remote launches.  Select the locale-independent Node
  # width path for that canonical runtime too; only actual Bun runtimes use
  # Bun.stringWidth.
  runtime_kind=
  case "${bun##*/}" in
    node|nodejs) runtime_kind=node ;;
  esac
  if [ -z "$runtime_kind" ]; then
    runtime_kind=$(
      "$bun" -e 'process.stdout.write(typeof Bun === "object" ? "bun" : "node")' 2>/dev/null
    ) || runtime_kind=
  fi
  case "$runtime_kind" in
    node) out=$(fm_composer_node_width "$bun" "$1") || return 1 ;;
    *)
      out=$("$bun" -e 'try { const width = Bun.stringWidth(process.argv[1]); if (!Number.isSafeInteger(width) || width < 0) process.exit(1); process.stdout.write(String(width)); } catch { process.exit(1); }' "$1" 2>/dev/null) || return 1
      ;;
  esac
  case "$out" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$out"
}

# fm_composer_strip_ansi: drop every CSI escape sequence, leaving plain text.
# Used for STRUCTURAL row/shape detection, where ghost text must be KEPT so the
# composer box border or bare prompt glyph is still visible; content extraction
# uses fm_composer_strip_ghost instead. Reads the styled text on stdin and prints
# plain text (stdin-only, matching fm_composer_strip_ghost). The character class
# includes ':' so an ITU colon-form SGR (38:2::r:g:b) is stripped whole, not left
# with a dangling tail.
fm_composer_strip_ansi() {
  local esc; esc=$(printf '\033')
  LC_ALL=C sed "s/${esc}\\[[0-9;:?]*[[:alpha:]]//g"
}

# fm_composer_strip_ghost: the ONE fleet-wide ANSI-aware extractor of "real typed
# content" from a captured, styled composer row. Reads the styled line on stdin
# (from `tmux capture-pane -e` or `herdr pane read --format ansi`) and prints the
# plain, non-ghost text on stdout, dropping:
#   - dim/faint runs (SGR 2): how claude and codex render ghost/suggestion text.
#     A reset (SGR 0) or normal-intensity (SGR 22) ends a dim run.
#   - dark/muted TRUECOLOR foreground runs (SGR 38;2;r;g;b or the colon form
#     38:2::r:g:b) whose perceived luminance (0.299R + 0.587G + 0.114B) is below
#     FM_COMPOSER_GHOST_LUMA_MAX (default 128): how grok renders its placeholder
#     and hint text. A reset (SGR 0), a default-foreground (SGR 39), any base
#     foreground colour (30-37 / 90-97), or a lighter 38;2 foreground ends the
#     dark-foreground run. This assumes a DARK terminal theme, the firstmate
#     fleet reality, where real typed input is bright and only de-emphasised UI
#     is dark; the SGR-2 signal above stays theme-independent. A 256-colour
#     foreground (38;5;n) is NOT luminance-tested - it is palette-dependent and
#     no fleet harness uses it for ghost text, so it is kept (real text wins:
#     under-stripping merely defers, which the max-defer alarm surfaces, while
#     over-stripping would inject over real input).
# The dim/faint and dark-foreground states are tracked together as "de-emphasis";
# codes are processed left to right within a sequence, so "ESC[0;2m" reads as dim.
# LC_ALL=C makes awk walk bytes, so multibyte glyphs (e.g. ❯) and de-emphasised
# runs alike pass through or drop intact without locale-dependent classes.
fm_composer_strip_ghost() {
  LC_ALL=C awk -v lumamax="${FM_COMPOSER_GHOST_LUMA_MAX:-128}" '
    function sgr_code(v, b) {
      b = v
      sub(/:.*/, "", b)
      if (b == "") b = "0"
      return b
    }
    function skip_color_payload(a, p, k, mode, code) {
      if (index(a[p], ":") > 0) return p
      if (p >= k) return p
      mode = a[p + 1]
      code = sgr_code(mode)
      if (index(mode, ":") > 0) return p + 1
      if (code == "5") return p + 2
      if (code == "2") return p + 4
      return p + 1
    }
    # fg38_is_dark: 1 when the SGR 38 foreground starting at param p is a
    # TRUECOLOR (38;2 / 38:2) whose luminance is below lumamax; 0 otherwise
    # (a 38;5 palette colour, a bright truecolor, or a malformed run).
    function fg38_is_dark(a, p, k, lumamax,   spec, nf, f, r, g, b) {
      spec = a[p]
      if (index(spec, ":") > 0) {           # colon form: whole colour in a[p]
        nf = split(spec, f, ":")
        if (f[2] != "2" || nf < 5) return 0
        r = f[nf - 2] + 0; g = f[nf - 1] + 0; b = f[nf] + 0
        return ((299*r + 587*g + 114*b) / 1000 < lumamax) ? 1 : 0
      }
      if (p + 1 > k || a[p + 1] != "2" || p + 4 > k) return 0
      r = a[p + 2] + 0; g = a[p + 3] + 0; b = a[p + 4] + 0
      return ((299*r + 587*g + 114*b) / 1000 < lumamax) ? 1 : 0
    }
    {
      line = $0; out = ""; dim = 0; darkfg = 0; n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (c == "\033") {            # ESC: consume a CSI ... final-byte sequence
          j = i + 1
          if (substr(line, j, 1) == "[") {
            j++; params = ""
            while (j <= n) {
              cc = substr(line, j, 1)
              if (cc ~ /[@-~]/) break
              params = params cc; j++
            }
            if (j <= n && substr(line, j, 1) == "m") {   # SGR: update de-emphasis
              if (params == "") params = "0"
              k = split(params, a, ";")
              for (p = 1; p <= k; p++) {
                v = a[p]; code = sgr_code(v)
                if (code == "38") {
                  darkfg = fg38_is_dark(a, p, k, lumamax)
                  p = skip_color_payload(a, p, k)
                } else if (code == "48" || code == "58") {
                  p = skip_color_payload(a, p, k)
                } else if (code == "2") dim = 1
                else if (code == "0") { dim = 0; darkfg = 0 }
                else if (code == "22") dim = 0
                else if (code == "39") darkfg = 0
                else if (code + 0 >= 30 && code + 0 <= 37) darkfg = 0
                else if (code + 0 >= 90 && code + 0 <= 97) darkfg = 0
              }
            }
            if (j <= n) { i = j + 1; continue }
          }
          i = i + 1; continue          # lone/other ESC: drop the ESC byte only
        }
        if (dim == 0 && darkfg == 0) out = out c   # keep only non-de-emphasised bytes
        i++
      }
      print out
    }
  '
}
# fm_composer_classify_content: the single shared composer-content verdict.
#   <bordered> 1 when <content> came from a genuine agent-composer container (a
#              bordered composer box, or a structurally-identified bare AGENT
#              prompt row); 0 for a bare, unstructured row (e.g. tmux's raw
#              cursor line that carried no box border).
#   <content>  the candidate composer content, already border-stripped and
#              whitespace-trimmed by the caller.
#   [idle_re]  optional per-harness idle-placeholder regex (e.g. grok's
#              "Type a message...") that reads as empty; matched both before and
#              after a leading prompt glyph is stripped, so a pattern written
#              with or without the glyph both land.
fm_composer_idle_matches() {
  local content=$1 idle_re=$2 idle_case=${3:-sensitive}
  [ -n "$idle_re" ] || return 1
  case "$idle_case" in
    insensitive) printf '%s' "$content" | grep -qiE "$idle_re" ;;
    *) printf '%s' "$content" | grep -qE "$idle_re" ;;
  esac
}

fm_composer_classify_content() {  # <bordered> <content> [idle_re] [idle_case] [plain_content]
  local bordered=$1 content=$2 idle_re=${3:-} idle_case=${4:-sensitive} plain_content
  plain_content=${5:-$content}
  if [ "$bordered" != 1 ] && [ -z "$content" ] && [ -n "$plain_content" ]; then
    case "$plain_content" in
      '❯'|'›') printf 'empty'; return 0 ;;
      *) printf 'unknown'; return 0 ;;
    esac
  fi
  # A bare prompt glyph on its own row.
  case "$content" in
    '❯'|'›')
      # Agent prompt glyph: a genuine empty agent composer, bordered or bare.
      printf 'empty'; return 0 ;;
    '>'|'$'|'%'|'#')
      # Shell prompt glyph: empty ONLY inside a composer box (the harness's own
      # prompt). Bare, it is a dead-shell prompt - never a safe injection target.
      if [ "$bordered" = 1 ]; then printf 'empty'; else printf 'unknown'; fi
      return 0 ;;
  esac
  # Nothing on the row = empty composer.
  [ -n "$content" ] || { printf 'empty'; return 0; }
  # Known idle placeholder (matched before a leading glyph is stripped).
  if fm_composer_idle_matches "$content" "$idle_re" "$idle_case"; then
    printf 'empty'; return 0
  fi
  # Strip a leading prompt glyph, then re-judge the remainder.
  case "$content" in
    '❯ '*) content=${content#'❯ '} ;;
    '› '*) content=${content#'› '} ;;
    '> '*) content=${content#'> '} ;;
    '$ '*) content=${content#'$ '} ;;
    '% '*) content=${content#'% '} ;;
    '# '*) content=${content#'# '} ;;
    '❯'*) content=${content#'❯'} ;;
    '›'*) content=${content#'›'} ;;
    '>'*) content=${content#'>'} ;;
    '$'*) content=${content#'$'} ;;
    '%'*) content=${content#'%'} ;;
    '#'*) content=${content#'#'} ;;
  esac
  content="${content#"${content%%[![:space:]]*}"}"
  content="${content%"${content##*[![:space:]]}"}"
  [ -n "$content" ] || { printf 'empty'; return 0; }
  # Known idle placeholder (matched again after the leading glyph was stripped,
  # e.g. "❯ Type a message...").
  if fm_composer_idle_matches "$content" "$idle_re" "$idle_case"; then
    printf 'empty'; return 0
  fi
  # Real, unsubmitted content remains.
  printf 'pending'; return 0
}

# fm_composer_queued_enter_verdict: the ONE busy-queued-Enter policy.
# After the Enter retry budget is spent, convert a structurally proven pending
# composer given a delivery-busy signal from the adapter:
#   pending + busy    -> empty   (Enter was accepted and queued; do not re-send)
#   pending + idle    -> pending (genuine swallow; caller must not assume delivery)
#   pending + unknown -> pending (unreadable busy is not proof of a queue)
# Every other composer verdict is returned unchanged, so empty and unknown
# never receive this conversion.
# Adapters supply their own busy primitive; this function does not read a pane.
fm_composer_queued_enter_verdict() {  # <composer-state> <busy|idle|unknown>
  local state=$1 busy=${2:-}
  [ "$state" = pending ] || { printf '%s' "$state"; return 0; }
  if [ "$busy" = busy ]; then
    printf 'empty'
  else
    printf 'pending'
  fi
}
