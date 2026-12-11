"""One native slash command per user-invocable Firstmate skill.

At registration the plugin reads every ``.agents/skills/*/SKILL.md`` and
``skills/*/SKILL.md`` under the Firstmate checkout and registers ``/<name>`` for
each skill whose frontmatter says ``user-invocable: true``. The frontmatter is
the only list: adding, removing, or flipping a skill changes the commands at the
next gateway restart. Each command files ``/<name> <text>`` through the same
intake as ``/fm`` (see ``intake.handle_skill_command``).
"""

from __future__ import annotations

import functools
import logging
import re
from pathlib import Path

try:
    from .intake import firstmate_root, handle_skill_command, set_skill_commands
except ImportError:  # loaded from sys.path in hermetic tests
    from intake import firstmate_root, handle_skill_command, set_skill_commands

logger = logging.getLogger(__name__)

# Discord caps an application command description at 100 UTF-16 code units.
DISCORD_DESCRIPTION_LIMIT = 100
# Discord command names: 1-32 lowercase letters, digits, hyphens, underscores.
_DISCORD_NAME = re.compile(r"^[a-z0-9_-]{1,32}$")
_SKILL_DIRS = (".agents/skills", "skills")
ARGS_HINT = "optional text"
# Slash commands Hermes's Discord adapter registers on its own tree that are not
# in Hermes's command registry (its /skill picker and /thread). Every other
# native Discord command mirrors a registry command, which resolve_command sees.
_DISCORD_ADAPTER_COMMANDS = frozenset({"skill", "thread"})


def _frontmatter(path: Path) -> dict:
    import yaml

    text = path.read_text(encoding="utf-8")
    if not text.startswith("---\n"):
        return {}
    end = text.find("\n---", 3)
    if end < 0:
        return {}
    data = yaml.safe_load(text[4:end])
    return data if isinstance(data, dict) else {}


def user_invocable_skills(root: Path) -> list[tuple[str, str]]:
    """(name, description) for every user-invocable skill, first name wins.

    ``.agents/skills`` is read before ``skills``, so Firstmate's own runtime copy
    of a skill shadows the same-named public installer copy.
    """
    found: dict[str, str] = {}
    for folder in _SKILL_DIRS:
        for path in sorted((root / folder).glob("*/SKILL.md")):
            try:
                fields = _frontmatter(path)
            except Exception as err:
                logger.warning("firstmate-comms: skill frontmatter unreadable in %s: %s", path, err)
                continue
            if fields.get("user-invocable") is not True:
                continue
            name = str(fields.get("name") or path.parent.name).strip()
            found.setdefault(name, " ".join(str(fields.get("description") or "").split()))
    return list(found.items())


def _utf16_len(text: str) -> int:
    return len(text.encode("utf-16-le")) // 2


def discord_description(text: str, name: str) -> str:
    """The skill description, whitespace-collapsed and cut to Discord's limit.
    A cut ends on a word boundary with an ellipsis."""
    text = " ".join((text or "").split()) or f"Send /{name} to Firstmate"
    if _utf16_len(text) <= DISCORD_DESCRIPTION_LIMIT:
        return text
    budget = DISCORD_DESCRIPTION_LIMIT - 1
    cut = ""
    for char in text:
        if _utf16_len(cut + char) > budget:
            break
        cut += char
    word_end = cut.rfind(" ")
    if word_end > budget // 2:
        cut = cut[:word_end]
    return cut.rstrip(" ,;:-") + "…"


def _taken_by(name: str, ctx) -> str:
    """What already owns ``/<name>`` in this gateway, or ""."""
    try:
        from hermes_cli.commands import resolve_command
    except ImportError:
        resolve_command = None
    if resolve_command is not None and resolve_command(name) is not None:
        return "a built-in Hermes command"
    if name in _DISCORD_ADAPTER_COMMANDS:
        return "a native Discord gateway command"
    commands = getattr(getattr(ctx, "_manager", None), "_plugin_commands", None)
    entry = commands.get(name) if isinstance(commands, dict) else None
    if entry is not None:
        owner = entry.get("plugin") if isinstance(entry, dict) else None
        # A reload re-registers this plugin's own commands over themselves.
        if owner != getattr(getattr(ctx, "manifest", None), "name", None):
            return f"a plugin command ({owner or 'unknown plugin'})"
    return ""


def register_skill_commands(ctx, root: Path | None = None) -> list[str]:
    """Register one slash command per user-invocable skill; return the names.
    A name that is not a valid Discord command name, or that already belongs to
    Hermes, the Discord gateway, or another plugin command (``/fm`` included),
    is skipped with one log line naming it.
    """
    root = root or firstmate_root()
    try:
        import yaml  # noqa: F401  (Hermes ships PyYAML; absent means no skill commands)
    except ImportError:
        logger.warning("firstmate-comms: skill commands skipped: PyYAML is not importable")
        return []
    registered: list[str] = []
    for name, description in user_invocable_skills(root):
        if not _DISCORD_NAME.fullmatch(name):
            logger.warning("firstmate-comms: skill command /%s skipped: not a valid Discord command name", name)
            continue
        owner = "the /fm command" if name == "fm" else _taken_by(name, ctx)
        if owner:
            logger.warning("firstmate-comms: skill command /%s skipped: name taken by %s", name, owner)
            continue
        ctx.register_command(
            name,
            handler=functools.partial(handle_skill_command, name),
            description=discord_description(description, name),
            args_hint=ARGS_HINT,
        )
        registered.append(name)
    set_skill_commands(registered)
    if registered:
        logger.info("firstmate-comms: registered skill commands: %s", " ".join(f"/{n}" for n in registered))
    return registered
