"""MCP server `bots`: a bot's own tools. What its owner taught it (lessons) and the recipes it saves from
finished work, as files in the bot's folder `<data>/bots/<handle>/` that its next brief is built from:

    lessons.json          {"v": 1, "lessons": [{"id": "1f0c9a2e", "text": "...", "at": "2026-01-05T09:00:00Z"}]}
    skills/<name>.md      the recipe: front matter (name, description), then the steps
    skills/<name>.json    {"v": 1, "uses": 3, "successes": 2}

And what it says to its owner, for the host half of the plugin, which alone writes a bot's conversation,
activity and definition:

    <data>/told/<id>.json       {"v": 1, "id", "handle", "kind", "at", "text", ...}: `tell` and `ask`, and a
                                note for each lesson and recipe; the host half takes each file in and deletes it
    <data>/requests/<id>.json   {"v": 1, "id", "handle", "op", "routine"?, "routine_id"?}: a change to the bot's
                                routines; the host half answers in <data>/answers/<id>.json with
                                {"ok": true, "id", "text"} or {"ok": false, "error"}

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
# What a bot says to its owner in one go, a question, and one of its choices.
TELL_CHARS = 12_000
ASK_CHARS = 2_000
CHOICE_CHARS = 120
CHOICES = 9
# How long `routine` waits for the host half to answer; it looks every two seconds while Tern runs.
ANSWER_SECONDS = 20.0

INSTRUCTIONS = (
    "These are a bot's own tools. The owner reads a bot in Tern's Bots pane: say what the owner should know "
    "with tell, and put a question with ask, then end your turn (the answer wakes you). Make, change and stop "
    "your routines with routine when the owner asks for work at a time or on a condition. When the owner "
    "corrects you, call lesson. When a job worked, save how with skill_save; after following a recipe, call "
    "skill_used. An agent that is not a bot names the bot it means with `bot`."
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


def told(handle: str, kind: str, **fields: Any) -> str:
    """Leaves a note for the host half in `told/`; returns its id."""
    ident = uuid.uuid4().hex[:12]
    note = {"v": 1, "id": ident, "handle": handle, "kind": kind, "at": int(time.time()), **fields}
    write_json(data_dir() / "told" / f"{ident}.json", note)
    return ident


def routines_of(handle: str) -> list[dict[str, Any]]:
    """The bot's routines as its definition has them; a version 1 file's checks and schedules read the same."""
    stored = read_json(bot_dir(handle) / "bot.json")
    if not isinstance(stored, dict):
        return []
    if isinstance(stored.get("routines"), list):
        return [one for one in stored["routines"] if isinstance(one, dict)]
    listed: list[dict[str, Any]] = []
    for check in stored.get("checks") or []:
        if isinstance(check, dict):
            listed.append({"id": f"r{len(listed) + 1}", "what": "", "when": check})
    for schedule in stored.get("schedules") or []:
        if isinstance(schedule, dict):
            listed.append({"id": f"r{len(listed) + 1}", "what": schedule.get("prompt") or "", "at": schedule.get("spec")})
    return listed


def request(handle: str, op: str, routine: Any, routine_id: str | None) -> dict[str, Any]:
    """Asks the host half to change the bot's routines and waits for its answer."""
    data = data_dir()
    ident = uuid.uuid4().hex[:12]
    asked = data / "requests" / f"{ident}.json"
    answer = data / "answers" / f"{ident}.json"
    write_json(asked, {"v": 1, "id": ident, "handle": handle, "op": op, "routine": routine, "routine_id": routine_id})
    deadline = time.monotonic() + ANSWER_SECONDS
    while time.monotonic() < deadline:
        reply = read_json(answer) if answer.exists() else None
        if isinstance(reply, dict):
            answer.unlink(missing_ok=True)
            return reply
        time.sleep(0.1)
    asked.unlink(missing_ok=True)
    raise ToolError(
        f"Tern's Bots plugin did not answer within {ANSWER_SECONDS:g} seconds, so nothing was changed. "
        "It answers while Tern runs; try again, or tell the owner."
    )


def build() -> Server:
    server = Server("bots", "0.2.0", instructions=INSTRUCTIONS)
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
        told(handle, "lesson", text=rule)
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
        told(handle, "recipe", name=name, text=summary)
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
        told(handle, "used", name=name, worked=worked is True)
        return "Counted."

    @server.tool(
        "tell",
        "Say something to the owner: the answer to what they wrote, a result, progress worth knowing, something "
        "you found. It appears in your conversation in Tern's Bots pane, which is where the owner reads you (not "
        "your terminal). A few lines, Markdown allowed; say only what is new. Use it at least once in every turn "
        "the owner started.",
        {
            "text": {"type": "string", "description": "What the owner should read."},
            "bot": bot_arg,
        },
        required=["text"],
    )
    def tell(text: str, bot: str | None = None) -> str:
        handle = caller(bot)
        said = text.strip() if isinstance(text, str) else ""
        if said == "":
            raise ToolError("text is empty.")
        if len(said) > TELL_CHARS:
            raise ToolError(f"Keep it under {TELL_CHARS} characters; put long results in a file and name it.")
        told(handle, "tell", text=said)
        return "Told. The owner reads it in the Bots pane."

    @server.tool(
        "ask",
        "Put one question to the owner and end your turn: the answer wakes you with it. Ask when something is "
        "outside your job, or you are unsure and a mistake would be costly; never guess, and never wait in "
        "silence. Say what you need to know and why in a sentence or two; give choices when there are a few "
        "(the owner picks one with a key, or writes another answer). It shows under Needs you in the Bots pane.",
        {
            "question": {"type": "string", "description": "The question, with what the owner needs to decide it."},
            "choices": {
                "type": "array",
                "items": {"type": "string"},
                "description": f"Up to {CHOICES} short answers to pick from. Leave out for an open question.",
            },
            "bot": bot_arg,
        },
        required=["question"],
    )
    def ask(question: str, choices: list[str] | None = None, bot: str | None = None) -> str:
        handle = caller(bot)
        asked = question.strip() if isinstance(question, str) else ""
        if asked == "":
            raise ToolError("question is empty.")
        if len(asked) > ASK_CHARS:
            raise ToolError(f"Keep a question under {ASK_CHARS} characters; tell the details first, then ask.")
        if choices is not None and not isinstance(choices, list):
            raise ToolError("choices is a list of short answers.")
        picks = [one.strip() for one in choices or [] if isinstance(one, str) and one.strip()]
        if len(picks) != len(choices or []):
            raise ToolError("Every choice is a short text.")
        if len(picks) > CHOICES:
            raise ToolError(f"At most {CHOICES} choices; ask an open question instead.")
        if any(len(one) > CHOICE_CHARS for one in picks):
            raise ToolError(f"Keep a choice under {CHOICE_CHARS} characters.")
        ident = uuid.uuid4().hex[:8]
        told(handle, "ask", id=ident, text=asked, choices=picks)
        return "Asked. End your turn now: the owner's answer wakes you."

    @server.tool(
        "routine",
        "Your routines: work you start by yourself. op list (the default): each with its id. op add {routine}: "
        "make one when the owner asks for work at a time or on a condition. op change {id, routine}: only what "
        "you give changes. op pause {id}, op resume {id}, op stop {id}: stop removes it (do that once a "
        "routine's outcome is reached). A routine is {what, at | when, does?, until?}: `what` is the instruction "
        "in the owner's words; it starts `at` a time (\"weekdays 09:00\", \"daily 18:30\", \"mon,wed,fri 07:45\", "
        "\"every 15 minutes\", \"every 2 hours\", or a five-field cron line; local time) or `when` a check command "
        "reports something ({command, every_minutes, quiet?}: it runs in your folder; printing nothing, or what "
        "matches the regular expression `quiet`, means nothing new); `does` is \"act\" (the default) or \"tell\" "
        "(only tell the owner what you found); `until` is the outcome that ends it (leave out for one the owner "
        "stops). The owner sees each change in your conversation, as a sentence.",
        {
            "op": {
                "type": "string",
                "enum": ["list", "add", "change", "pause", "resume", "stop"],
                "description": "list (default), add, change, pause, resume or stop.",
            },
            "id": {"type": "string", "description": "change, pause, resume, stop: the routine's id, as list gives it."},
            "routine": {
                "type": "object",
                "description": "add, change: the routine.",
                "properties": {
                    "what": {"type": "string", "description": "The instruction."},
                    "at": {"type": "string", "description": "When it starts, e.g. weekdays 09:00."},
                    "when": {
                        "type": "object",
                        "description": "The check command that starts it.",
                        "properties": {
                            "command": {"type": "string"},
                            "every_minutes": {"type": "integer"},
                            "quiet": {"type": "string"},
                        },
                    },
                    "does": {"type": "string", "enum": ["act", "tell"]},
                    "until": {"type": "string", "description": "The outcome that ends it."},
                },
            },
            "bot": bot_arg,
        },
    )
    def routine(op: str = "list", id: str | None = None, routine: Any = None, bot: str | None = None) -> str:  # noqa: A002
        handle = caller(bot)
        if op == "list":
            listed = routines_of(handle)
            return json.dumps(listed, ensure_ascii=False) if listed else "You have no routines."
        if op not in ("add", "change", "pause", "resume", "stop"):
            raise ToolError("op is list, add, change, pause, resume or stop.")
        if op in ("add", "change") and not isinstance(routine, dict):
            raise ToolError("routine is needed: {what, at | when, does?, until?}.")
        if op != "add" and (not isinstance(id, str) or id.strip() == ""):
            raise ToolError("id is needed: the routine's id, as op list gives it.")
        reply = request(handle, op, routine if op in ("add", "change") else None, id.strip() if isinstance(id, str) else None)
        if reply.get("ok") is not True:
            raise ToolError(str(reply.get("error") or "The routine was not changed."))
        if op == "stop":
            return f"Stopped routine {reply.get('id')}."
        done = {"add": "Made", "change": "Changed", "pause": "Paused", "resume": "Resumed"}[op]
        return f"{done} routine {reply.get('id')}: {reply.get('text')}"

    return server


if __name__ == "__main__":
    build().serve()
