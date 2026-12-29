"""Redraw one Discord message as replaced: a header, then its text struck through.

Discord's ``~~`` does not span lines, so each non-blank line is struck on its
own. A line's heading, list, or quote marker stays outside the strike, because
Discord only reads it at the start of the line. Text between a pair of ``` marks
is left as it was, since Discord shows ``~~`` literally there, and links work
inside a strike. ``~~`` already in a line is dropped, because it would end the
line's strike early.

Striking adds characters, so a message near the limit loses its tail, marked
``(trimmed)``. ``discord_split`` makes that cut on the original text, which
keeps code fences balanced and every strike closed.
"""

from __future__ import annotations

import re

try:
    from . import discord_split
except ImportError:  # loaded from sys.path in hermetic tests
    import discord_split

TRIMMED = "(trimmed)"
_CODE_BLOCK = re.compile(r"(```.+?```)", re.DOTALL)
_LINE_MARKER = re.compile(r"\s*(?:>>> |> )*\s*(?:(?:#{1,3}|-#|[-*+]|\d+[.)])\s+)*")


def _strike_line(line: str) -> str:
    marker = _LINE_MARKER.match(line).group()
    body = re.sub("~~+", "", line[len(marker):]).strip()
    return f"{marker}~~{body}~~" if body else marker


def strike(text: str) -> str:
    """Strike every non-blank line of ``text`` outside its code blocks."""
    parts = _CODE_BLOCK.split(text)
    for index in range(0, len(parts), 2):
        parts[index] = "\n".join(_strike_line(line) for line in parts[index].split("\n"))
    return "".join(parts)


def replaced_message(text: str, header: str, limit: int) -> str:
    """``header`` above the struck ``text``, within ``limit`` characters."""
    whole = f"{header}\n{strike(text)}"
    if len(whole) <= limit:
        return whole
    size = min(len(text), limit)
    while size > 0:
        kept = discord_split.split_discord(text, size, len(text))[:1]
        trimmed = "\n".join([header, *map(strike, kept), TRIMMED])
        if len(trimmed) <= limit:
            return trimmed
        size = size * 9 // 10
    return header
