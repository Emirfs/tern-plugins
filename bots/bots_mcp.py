"""MCP server `bots`: a bot's own tools. What its owner taught it (lessons) and the recipes it saves from
finished work, as files in the bot's folder `<data>/bots/<handle>/` that its next brief is built from:

    lessons.json          {"v": 1, "lessons": [{"id": "1f0c9a2e", "text": "...", "at": "2026-01-05T09:00:00Z"}]}
    skills/<name>.md      the recipe: front matter (name, description), then the steps
    skills/<name>.json    {"v": 1, "uses": 3, "successes": 2}

The calling bot is the one whose agent pane `state.json` names: the engine hands this server the pane it runs
in as `TERN_PANE`. A caller that is no bot's pane (a shell, another agent, a client that passes no pane) must
name the bot with `bot`, and is refused when it names none.

Standard library only; `mcp_stdio.py` beside this file is the copy of `shared/mcp_stdio.py`.
"""
from __future__ import annotations

import json
import os
import re
import sys
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from mcp_stdio import Server, ToolError  # noqa: E402

PLUGIN_ID = "bots"
HANDLE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")
# A recipe's file name.
SKILL_NAME = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
LESSON_CHARS = 1_000

INSTRUCTIONS = (
    "These are a bot's own tools. When the owner corrects you, call lesson. When a job worked, save how with "
    "skill_save; after following a recipe, call skill_used. An agent that is not a bot names the bot it means "
    "with `bot`."
)


def data_dir() -> Path:
    """The plugin's data directory: where Tern says, else where Tern keeps it on this platform."""
    given = os.environ.get("TERN_PLUGIN_DATA")
    if given:
        return Path(given)
    config = os.environ.get("TERN_CONFIG_DIR")
    if config:
        return Path(config) / "plugin-data" / PLUGIN_ID
    home = Path.home()
    if os.name == "nt":
        base = Path(os.environ.get("LOCALAPPDATA") or home / "AppData" / "Local") / "Tern"
    elif sys.platform == "darwin":
        base = home / "Library" / "Application Support" / "Tern"
    else:
        base = Path(os.environ.get("XDG_STATE_HOME") or home / ".local" / "state") / "tern"
    return base / "plugin-data" / PLUGIN_ID


def read_json(path: Path) -> Any:
    """The file's JSON, or None when there is none. The host half writes `state.json` in place (Tern's plugin
    API has no rename), so a read that catches it half written is tried again."""
    for attempt in range(4):
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return None
        except (OSError, ValueError):
            if attempt == 3:
                return None
            time.sleep(0.05)
    return None


def write_text(path: Path, text: str) -> None:
    """Through a temporary file and a rename: a reader never sees half a file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{uuid.uuid4().hex[:8]}.tmp")
    try:
        temporary.write_text(text, encoding="utf-8", newline="\n")
        os.replace(temporary, path)
    finally:
        if temporary.exists():
            temporary.unlink()


def write_json(path: Path, value: Any) -> None:
    write_text(path, json.dumps(value, ensure_ascii=False, indent="\t") + "\n")


def known_bots(data: Path) -> list[str]:
    try:
        return sorted(entry.name for entry in (data / "bots").iterdir() if (entry / "bot.json").is_file())
    except OSError:
        return []


def calling_pane() -> int | None:
    """The pane the caller runs in. A client that does not expand `${TERN_PANE:-}` hands over that text
    itself: anything that is not a number is no pane."""
    pane = os.environ.get("TERN_PANE", "").strip()
    return int(pane) if pane.isascii() and pane.isdigit() else None


def caller(bot: str | None) -> str:
    """The handle of the bot a call is for; refuses a caller that is no bot and names none."""
    data = data_dir()
    named = bot.strip().lstrip("@") if isinstance(bot, str) else ""
    pane = calling_pane()
    if pane is not None:
        state = read_json(data / "state.json")
        bots = state.get("bots") if isinstance(state, dict) else None
        for handle, entry in (bots.items() if isinstance(bots, dict) else ()):
            if isinstance(entry, dict) and entry.get("pane") == pane:
                if named and named != handle:
                    raise ToolError(f"You are @{handle}: you cannot use these tools as @{named}.")
                return handle
    known = known_bots(data)
    if not named:
        listed = ", ".join(known) if known else "none exists yet"
        raise ToolError(f"You are not one of the bots, so say which bot you mean with `bot` ({listed}).")
    if not HANDLE.match(named) or named not in known:
        listed = ", ".join(known) if known else "none exists yet"
        raise ToolError(f"There is no bot @{named} ({listed}).")
    return named


def bot_dir(handle: str) -> Path:
    return data_dir() / "bots" / handle


def lessons_of(handle: str) -> list[dict[str, Any]]:
    stored = read_json(bot_dir(handle) / "lessons.json")
    lessons = stored.get("lessons") if isinstance(stored, dict) else None
    return [one for one in lessons if isinstance(one, dict) and isinstance(one.get("text"), str)] if isinstance(lessons, list) else []


def build() -> Server:
    server = Server("bots", "0.1.0", instructions=INSTRUCTIONS)
    bot_arg = {"type": "string", "description": "The bot's handle. Only for a caller that is not that bot itself."}

    @server.tool(
        "lesson",
        'Remember something the owner taught you: a correction ("that is not important", "don\'t restart it, call me"), '
        "a preference, how they want a job done. Write it as a rule for next time, in one or two sentences. "
        "It is in your brief from the next time your agent starts, until the owner removes it. Use it every time "
        "the owner corrects you. op add {text} (the default); op list: every lesson with its id; "
        "op remove {id}: a lesson that no longer holds.",
        {
            "op": {"type": "string", "enum": ["add", "list", "remove"], "description": "add (default), list or remove."},
            "text": {"type": "string", "description": "add: the rule, as you will read it next time."},
            "id": {"type": "string", "description": "remove: the lesson's id, as list gives it."},
            "bot": bot_arg,
        },
    )
    def lesson(op: str = "add", text: str | None = None, id: str | None = None, bot: str | None = None) -> str:  # noqa: A002
        handle = caller(bot)
        path = bot_dir(handle) / "lessons.json"
        lessons = lessons_of(handle)
        if op == "list":
            return json.dumps(lessons, ensure_ascii=False) if lessons else "No lessons yet."
        if op == "remove":
            kept = [one for one in lessons if one.get("id") != id]
            if not isinstance(id, str) or len(kept) == len(lessons):
                raise ToolError("That lesson was removed already.")
            write_json(path, {"v": 1, "lessons": kept})
            return "Removed."
        if op != "add":
            raise ToolError("op is add, list or remove.")
        rule = text.strip() if isinstance(text, str) else ""
        if rule == "":
            raise ToolError("text is empty.")
        if len(rule) > LESSON_CHARS:
            raise ToolError(f"Keep a lesson under {LESSON_CHARS} characters.")
        at = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        lessons.append({"id": uuid.uuid4().hex[:8], "text": rule, "at": at})
        write_json(path, {"v": 1, "lessons": lessons})
        return "Remembered; it is in your brief from the next time your agent starts."

    @server.tool(
        "skill_save",
        "Save how you did a job as a recipe (a skill) once it worked, so next time you follow it instead of working "
        "it out again: the steps, the commands and tools with their arguments, what to check, what went wrong and "
        "how you got past it. Saving under an existing name replaces that recipe. Your brief lists your recipes; "
        "each is a Markdown file in your skills folder that you read before a job it fits.",
        {
            "name": {"type": "string", "description": "lowercase-with-dashes, e.g. restart-offline-box."},
            "description": {"type": "string", "description": "When to use it, in one sentence."},
            "steps": {"type": "string", "description": "The recipe in Markdown: numbered steps, checks, pitfalls."},
            "bot": bot_arg,
        },
        required=["name", "description", "steps"],
    )
    def skill_save(name: str, description: str, steps: str, bot: str | None = None) -> str:
        handle = caller(bot)
        name = name.strip() if isinstance(name, str) else ""
        if not SKILL_NAME.match(name):
            raise ToolError("name is lowercase letters, digits and dashes (at most 64).")
        description = description.strip() if isinstance(description, str) else ""
        steps = steps.strip() if isinstance(steps, str) else ""
        if description == "" or steps == "":
            raise ToolError("description and steps are needed.")
        summary = re.sub(r"\s+", " ", description).replace('"', "'")
        path = bot_dir(handle) / "skills" / f"{name}.md"
        write_text(path, f'---\nname: {name}\ndescription: "{summary}"\n---\n\n{steps}\n')
        return f"Saved to {path}."

    @server.tool(
        "skill_used",
        "After following one of your recipes, say whether it worked. The count shows the owner which recipes are "
        "reliable; fix a recipe with skill_save when it did not work.",
        {
            "name": {"type": "string", "description": "The recipe's name."},
            "worked": {"type": "boolean", "description": "Whether following it did the job."},
            "bot": bot_arg,
        },
        required=["name", "worked"],
    )
    def skill_used(name: str, worked: bool, bot: str | None = None) -> str:
        handle = caller(bot)
        name = name.strip() if isinstance(name, str) else ""
        skills = bot_dir(handle) / "skills"
        if not SKILL_NAME.match(name) or not (skills / f"{name}.md").is_file():
            raise ToolError(f"You have no recipe named {name}.")
        path = skills / f"{name}.json"
        counts = read_json(path)
        counts = counts if isinstance(counts, dict) else {}
        uses = counts.get("uses") if isinstance(counts.get("uses"), int) else 0
        successes = counts.get("successes") if isinstance(counts.get("successes"), int) else 0
        write_json(path, {"v": 1, "uses": uses + 1, "successes": successes + (1 if worked is True else 0)})
        return "Counted."

    return server


if __name__ == "__main__":
    build().serve()
