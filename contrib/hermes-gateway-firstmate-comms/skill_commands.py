"""One native slash command per user-invocable skill.

At registration the plugin reads, in precedence order, every
``.agents/skills/*/SKILL.md`` and ``skills/*/SKILL.md`` under the Firstmate
checkout, then every ``*/SKILL.md`` in the global skill folders named by
``FM_EXT_GLOBAL_SKILL_DIRS`` (default ``~/.agents/skills``). A Firstmate skill
qualifies with ``user-invocable: true``; a global skill qualifies with
``user-invocable: true`` or ``disable-model-invocation: true``. The first folder
to name a skill wins. The frontmatter is the only list: adding, removing, or
flipping a skill changes the commands at the next gateway restart. Names in
``FM_EXT_HIDDEN_SKILLS`` get no slash command from any folder, while their
slots go to the next skill. Each command files ``/<name> <text>`` through the
same intake as ``/fm`` (see ``intake.handle_skill_command``).

Hermes dispatches a plugin command before its own ``/<skill>`` commands, so a
name both this plugin and a Hermes skill claim reaches Firstmate; Hermes keeps
``/skill <name>`` for its own agent. Registration logs every registered,
dropped, and skipped command with its reason, including the commands past
Discord's 100-command cap.
"""

from __future__ import annotations

import functools
import logging
import os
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
_FIRSTMATE_SKILL_DIRS = (".agents/skills", "skills")
GLOBAL_SKILL_DIRS_ENV = "FM_EXT_GLOBAL_SKILL_DIRS"
HIDDEN_SKILLS_ENV = "FM_EXT_HIDDEN_SKILLS"
DEFAULT_GLOBAL_SKILL_DIRS = ("~/.agents/skills",)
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


def global_skill_dirs() -> list[Path]:
    """The global skill folders from ``FM_EXT_GLOBAL_SKILL_DIRS``.

    The value is a ``os.pathsep``-separated folder list with ``~`` expanded;
    unset means ``~/.agents/skills`` and an empty value turns global skills off.
    """
    raw = os.environ.get(GLOBAL_SKILL_DIRS_ENV)
    entries = DEFAULT_GLOBAL_SKILL_DIRS if raw is None else raw.split(os.pathsep)
    return [Path(os.path.expanduser(entry.strip())) for entry in entries if entry.strip()]


def hidden_skill_names() -> set[str]:
    """The skill names from ``FM_EXT_HIDDEN_SKILLS`` hidden from Discord's command list.

    The value is an ``os.pathsep``-separated name list; unset or empty hides nothing.
    """
    raw = os.environ.get(HIDDEN_SKILLS_ENV) or ""
    return {entry.strip() for entry in raw.split(os.pathsep) if entry.strip()}


def _user_only(fields: dict, global_folder: bool) -> bool:
    if fields.get("user-invocable") is True:
        return True
    return global_folder and fields.get("disable-model-invocation") is True


def skill_sources(root: Path, global_dirs: list[Path] | None = None) -> list[tuple[str, list[Path]]]:
    """``(label, folders)`` in precedence order: Firstmate's own folders, then global."""
    sources = [(folder, [root / folder]) for folder in _FIRSTMATE_SKILL_DIRS]
    dirs = global_skill_dirs() if global_dirs is None else global_dirs
    if dirs:
        sources.append(("global", list(dirs)))
    return sources


def user_invocable_skills(root: Path, global_dirs: list[Path] | None = None) -> list[tuple[str, str, str]]:
    """``(name, description, source)`` for every qualifying skill, first name wins.

    ``.agents/skills`` is read before ``skills``, so Firstmate's own runtime copy
    of a skill shadows the same-named public installer copy, and both shadow a
    global skill of the same name. A shadowed copy is logged, not returned.
    """
    found: dict[str, tuple[str, str]] = {}
    for label, folders in skill_sources(root, global_dirs):
        for folder in folders:
            for path in sorted(folder.glob("*/SKILL.md")):
                try:
                    fields = _frontmatter(path)
                except Exception as err:
                    logger.warning("firstmate-comms: skill frontmatter unreadable in %s: %s", path, err)
                    continue
                if not _user_only(fields, label == "global"):
                    continue
                name = str(fields.get("name") or path.parent.name).strip()
                if name in found:
                    logger.info(
                        "firstmate-comms: skill command /%s from %s skipped: shadowed by the %s copy",
                        name, label, found[name][1])
                    continue
                found[name] = (" ".join(str(fields.get("description") or "").split()), label)
    return [(name, description, label) for name, (description, label) in found.items()]


def known_skill_names(root: Path, global_dirs: list[Path] | None = None) -> set[str]:
    """Every skill name in the skill folders, whether or not it qualifies for a command."""
    names: set[str] = set()
    for _label, folders in skill_sources(root, global_dirs):
        for folder in folders:
            for path in sorted(folder.glob("*/SKILL.md")):
                try:
                    fields = _frontmatter(path)
                except Exception:
                    fields = {}
                names.add(str(fields.get("name") or path.parent.name).strip())
    return names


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


def _plugin_commands(ctx) -> dict:
    commands = getattr(getattr(ctx, "_manager", None), "_plugin_commands", None)
    return commands if isinstance(commands, dict) else {}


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
    entry = _plugin_commands(ctx).get(name)
    if entry is not None:
        owner = entry.get("plugin") if isinstance(entry, dict) else None
        # A reload re-registers this plugin's own commands over themselves.
        if owner != getattr(getattr(ctx, "manifest", None), "name", None):
            return f"a plugin command ({owner or 'unknown plugin'})"
    return ""


def _hermes_skill_names() -> frozenset[str]:
    """Names Hermes's own agent registers as ``/<skill>`` commands, if readable."""
    try:
        from agent.skill_commands import get_skill_commands

        return frozenset(key.lstrip("/") for key in get_skill_commands())
    except Exception:
        return frozenset()


def discord_picker_slots(ctx) -> tuple[int | None, str]:
    """``(free slots, "")`` Hermes's Discord adapter leaves for commands this plugin
    registers next, or ``(None, reason)`` when the adapter cannot be read.

    Hermes fills Discord's command tree in order - its native commands, its
    gateway-available registry commands, then plugin commands in registration
    order - and keeps one of the 100 slots for ``/skill``. The plugin commands
    already registered (``/fm`` and other plugins) come before this plugin's
    skill commands, so the slots left are exactly what the skill commands get.
    """
    try:
        from hermes_cli.commands import COMMAND_REGISTRY, _is_gateway_available, _resolve_config_gates
        from plugins.platforms.discord.adapter import _DISCORD_MAX_APP_COMMANDS, _NATIVE_SLASH_COMMAND_SPECS
    except Exception as err:
        return None, f"Hermes's Discord adapter is not importable ({type(err).__name__})"
    gates = _resolve_config_gates()
    taken = {spec[0] for spec in _NATIVE_SLASH_COMMAND_SPECS}
    taken |= {cmd.name.lower()[:32] for cmd in COMMAND_REGISTRY if _is_gateway_available(cmd, gates)}
    own = getattr(getattr(ctx, "manifest", None), "name", None)
    # Plugin commands registered before these skill commands: /fm and other
    # plugins'. This plugin's own skill commands left from a reload are not.
    taken |= {name.lower()[:32] for name, entry in _plugin_commands(ctx).items()
              if name == "fm" or not isinstance(entry, dict) or entry.get("plugin") != own}
    return max(_DISCORD_MAX_APP_COMMANDS - 1 - len(taken), 0), ""


def register_skill_commands(ctx, root: Path | None = None) -> list[str]:
    """Register one slash command per qualifying skill; return the names.

    A name that is not a valid Discord command name, or that already belongs to
    Hermes, the Discord gateway, or another plugin command (``/fm`` included),
    is skipped. A command past Discord's 100-command cap is still registered
    with Hermes, so typed ``/<name>`` text keeps reaching Firstmate, but Discord's
    command picker will not list it. Every outcome is logged with its reason.
    """
    root = root or firstmate_root()
    try:
        import yaml  # noqa: F401  (Hermes ships PyYAML; absent means no skill commands)
    except ImportError:
        logger.warning("firstmate-comms: skill commands skipped: PyYAML is not importable")
        return []
    hermes_skills = _hermes_skill_names()
    hidden = hidden_skill_names()
    if hidden:
        known = known_skill_names(root)
        for missing in sorted(hidden - known):
            logger.warning(
                "firstmate-comms: hidden skill /%s matched no skill: check %s",
                missing, HIDDEN_SKILLS_ENV)
    slots, unchecked = discord_picker_slots(ctx)
    if slots is None:
        logger.warning("firstmate-comms: Discord's 100-command cap not checked: %s", unchecked)
    registered: list[str] = []
    listed: list[str] = []
    dropped: list[str] = []
    skipped: list[str] = []
    hidden_listed: list[str] = []
    for name, description, source in user_invocable_skills(root):
        if name in hidden:
            hidden_listed.append(name)
            continue
        if not _DISCORD_NAME.fullmatch(name):
            logger.warning("firstmate-comms: skill command /%s skipped: not a valid Discord command name", name)
            skipped.append(name)
            continue
        owner = "the /fm command" if name == "fm" else _taken_by(name, ctx)
        if owner:
            logger.warning("firstmate-comms: skill command /%s skipped: name taken by %s", name, owner)
            skipped.append(name)
            continue
        ctx.register_command(
            name,
            handler=functools.partial(handle_skill_command, name),
            description=discord_description(description, name),
            args_hint=ARGS_HINT,
        )
        registered.append(name)
        if name in hermes_skills:
            logger.info(
                "firstmate-comms: skill command /%s (%s) takes the name over from Hermes's own skill; "
                "Hermes keeps /skill %s", name, source, name)
        if slots is not None and len(listed) >= slots:
            logger.warning(
                "firstmate-comms: skill command /%s (%s) dropped from Discord's command picker: "
                "over Discord's 100-command cap", name, source)
            dropped.append(name)
        else:
            listed.append(name)
    set_skill_commands(registered)
    summary = (
        "firstmate-comms: skill commands registered %d: %s; dropped at Discord's cap %d: %s; skipped %d: %s"
        % (len(listed), _names(listed), len(dropped), _names(dropped), len(skipped), _names(skipped)))
    if hidden_listed:
        summary += "; hidden %d: %s" % (len(hidden_listed), _names(hidden_listed))
    logger.info("%s", summary)
    return registered


def _names(names: list[str]) -> str:
    return " ".join(f"/{name}" for name in names) or "none"
