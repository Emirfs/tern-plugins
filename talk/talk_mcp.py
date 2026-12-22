"""Talk's tools for agents, over MCP stdio: agent_list, agent_read and agent_send.

The server is one process per calling agent. Who calls is the pane it runs in: `TERN_PANE`, which the
registration hands over as `${TERN_PANE:-}`. A caller without a pane (outside Tern, or under a client that does
not expand that variable) lists and reads but cannot send.

Nothing is decided here. The directory is `<data>/agents.json`, written by the plugin's host half; a message is
handed to the host half as a file in `<data>/outbox/`, and what became of it is read from `<data>/results/`.

    python -B talk_mcp.py              serves the tools on stdin/stdout
    python -B talk_mcp.py put PATH     writes stdin to PATH through a temporary file and a rename
                                       (the host half's way to write a file another plugin reads)
"""
from __future__ import annotations

import json
import os
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

from mcp_stdio import Server, ToolError

PLUGIN = "talk"
# The loop guard's limits, for the tool's description; the host half applies them (lib/guard.luau).
PAIR_PER_MINUTE = 6
WITHOUT_OWNER = 12
# The longest message, in characters.
MAX_TEXT = 8000
# The longest message `agent_read` shows whole, in characters.
READ_MAX_TEXT = 4000
# How long `agent_send` waits to hear what became of its message.
WAIT_S = 8.0
POLL_S = 0.1

RULES = (
    "- agent_list, agent_send and agent_read reach the user's other agents by handle. Another agent's message "
    'arrives as "[talk] Message from @name; …" followed by "@name (engine) says: …": answer it only when it asks '
    "for something, with agent_send to its handle; no thanks or acknowledgements. "
    '"[talk] Message from the owner …" is the user. A send refused with "Held: …" waits for the user: do not '
    "retry it."
)

server = Server("talk", "0.1.0", instructions=RULES)


def data_dir() -> Path:
    """The plugin's data folder: where Tern says, else where Tern keeps it on this system."""
    given = os.environ.get("TERN_PLUGIN_DATA")
    if given:
        return Path(given)
    config = os.environ.get("TERN_CONFIG_DIR")
    if config:
        return Path(config) / "plugin-data" / PLUGIN
    if sys.platform == "win32":
        base = os.environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
        return Path(base) / "Tern" / "plugin-data" / PLUGIN
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "Tern" / "plugin-data" / PLUGIN
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
    return Path(state) / "tern" / "plugin-data" / PLUGIN


def caller_pane() -> str | None:
    """The pane the calling agent runs in. Anything but digits (unset, empty, an unexpanded `${TERN_PANE:-}`)
    is no pane."""
    pane = os.environ.get("TERN_PANE", "").strip()
    return pane if pane.isascii() and pane.isdigit() else None


def write_atomic(path: Path, data: bytes) -> None:
    """Readers see the old file or the whole new one."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp")
    tmp.write_bytes(data)
    for attempt in range(5):
        try:
            os.replace(tmp, path)
            return
        except PermissionError:  # Windows: a reader has the old file open
            if attempt == 4:
                raise
            time.sleep(0.05)


def read_json(path: Path) -> Any:
    """The file's JSON, `None` when it is missing. The host half writes in place (Tern's file API has no
    rename), so a read that lands in a write is tried again."""
    for attempt in range(5):
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            return None
        except (OSError, ValueError):
            if attempt == 4:
                return None
            time.sleep(0.03)
    return None


def directory() -> dict[str, Any]:
    doc = read_json(data_dir() / "agents.json")
    return doc if isinstance(doc, dict) else {}


def _rows(doc: dict[str, Any], key: str) -> list[dict[str, Any]]:
    rows = doc.get(key)
    return [row for row in rows if isinstance(row, dict)] if isinstance(rows, list) else []


def own_handle(doc: dict[str, Any], pane: str | None) -> str | None:
    """The handle the caller is written to by: its pane's agent, or the bot whose pane it is."""
    if pane is None:
        return None
    for row in _rows(doc, "agents") + _rows(doc, "bots"):
        if row.get("pane") == pane and isinstance(row.get("handle"), str):
            return row["handle"]
    return None


def resolve(doc: dict[str, Any], asked: str, pane: str | None) -> dict[str, Any]:
    """Finds another agent by its handle (a leading @ is fine), its pane id, or its title when unambiguous."""
    others = [agent for agent in _rows(doc, "agents") if agent.get("pane") != pane]
    name = asked.strip().removeprefix("@").strip()
    if not name:
        raise ToolError("agent is empty.")  # an empty name would match an agent whose pane has no title
    lower = name.lower()
    for match in (
        lambda a: a.get("handle") == lower,
        lambda a: a.get("pane") == name,
        lambda a: str(a.get("title", "")).lower() == lower,
    ):
        found = [agent for agent in others if match(agent)]
        if found:
            return found[0]
    named = [agent for agent in others if lower in str(agent.get("title", "")).lower()]
    if len(named) == 1:
        return named[0]
    if len(named) > 1:
        handles = ", ".join(str(agent.get("handle")) for agent in named)
        raise ToolError(f'"{asked}" matches more than one agent; use its handle: {handles}.')
    if any(bot.get("handle") == lower for bot in _rows(doc, "bots")):
        raise ToolError(f"@{lower} is a bot without a pane: it has no conversation to read. agent_send reaches it.")
    listed = ", ".join(f"{agent.get('handle')} ({agent.get('title', '')})" for agent in others) or "none"
    raise ToolError(f'No agent called "{asked}". Agents: {listed}.')


def run_tern(args: list[str]) -> tuple[int, str]:
    """Runs the `tern` program (`TERN_EXE`, else the one on PATH); its exit status and standard output."""
    env = dict(os.environ)
    if caller_pane() is None:
        env.pop("TERN_PANE", None)  # an unexpanded placeholder would name no pane's window
    program = os.environ.get("TERN_EXE") or shutil.which("tern") or "tern"
    try:
        done = subprocess.run(
            [program, *args],
            stdin=subprocess.DEVNULL,  # never the protocol stream
            capture_output=True,
            timeout=20,
            env=env,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return -1, str(exc)
    return done.returncode, done.stdout.decode("utf-8", "replace")


def transcript(pane: str, last: int) -> list[dict[str, Any]]:
    """The agent's last messages, oldest first; empty when Tern has no transcript of it (only omp has one)."""
    status, out = run_tern(["agents", "transcript", pane, "--last", str(last), "--json"])
    if status != 0:
        return []
    try:
        messages = json.loads(out)
    except ValueError:
        return []
    if isinstance(messages, dict):
        messages = messages.get("messages")
    return [m for m in messages if isinstance(m, dict)] if isinstance(messages, list) else []


@server.tool(
    "agent_list",
    "List the user's other agents you can write to, each with the handle you write to: the agents running in "
    "Tern panes (omp, Claude Code and others) and the bots (named teammates with a job, woken by a message). "
    "Each agent has a handle, title, folder, model, state and engine; `you` is your own handle. `undelivered` "
    "lists what you sent that has not arrived: on its way, held for the user, or failed with the reason.",
)
def agent_list() -> str:
    doc = directory()
    pane = caller_pane()
    you = own_handle(doc, pane)
    out: dict[str, Any] = {
        "you": you,
        "agents": [
            {key: agent.get(key, "") for key in ("handle", "title", "folder", "model", "state", "engine")}
            for agent in _rows(doc, "agents")
            if agent.get("pane") != pane
        ],
        "bots": [{"handle": bot.get("handle"), "name": bot.get("name")} for bot in _rows(doc, "bots") if bot.get("handle") != you],
    }
    waiting = doc.get("undelivered")
    if pane is not None and isinstance(waiting, dict) and isinstance(waiting.get(pane), list):
        out["undelivered"] = waiting[pane]
    if not doc:
        out["note"] = "Talk has no directory: Tern is not running, or its talk plugin is not loaded."
    elif pane is None:
        out["note"] = "You run outside a Tern pane: you can list and read, not send."
    elif you is None:
        out["note"] = "Tern lists no agent in your pane yet: you can list and read, not send."
    return json.dumps(out, ensure_ascii=False)


@server.tool(
    "agent_read",
    "Read the last messages of another agent's conversation (see agent_list), oldest first.",
    {
        "agent": {"type": "string", "description": "The agent's handle."},
        "last": {"type": "integer", "description": "How many messages (default 20)."},
    },
    required=["agent"],
)
def agent_read(agent: str, last: int = 20) -> str:
    if not isinstance(agent, str):
        raise ToolError("agent must be a string.")
    if isinstance(last, bool) or not isinstance(last, int) or last < 1:
        raise ToolError("last must be a positive integer.")
    target = resolve(directory(), agent, caller_pane())
    lines = []
    for message in transcript(str(target.get("pane")), min(last, 200)):
        text = str(message.get("text") or "").strip()
        if text:
            if len(text) > READ_MAX_TEXT:
                text = f"{text[:READ_MAX_TEXT]} [… {len(text) - READ_MAX_TEXT} characters cut]"
            lines.append(f"{message.get('role', 'assistant')}: {text}")
    if lines:
        return "\n\n".join(lines[-last:])
    latest = str(target.get("last_message") or "").strip()
    if latest:
        return f"(Tern has no transcript of @{target.get('handle')}; this is its last message.)\n\nassistant: {latest}"
    return "Nothing said there yet."


@server.tool(
    "agent_send",
    "Send a message to another agent (see agent_list) by its handle: an agent in a Tern pane or a bot. It gets "
    "it once its current turn ends and works on it with its own tools and approval mode. The answer says what "
    "became of your message: delivered, queued because the receiver is busy (it gets it when its turn ends), "
    "held, or failed with the reason. "
    f"Two agents may exchange at most {PAIR_PER_MINUTE} messages a minute and {WITHOUT_OWNER} without the user; "
    "past that the user decides whether they go on.",
    {
        "to": {"type": "string", "description": "The agent's handle, as agent_list shows it (no @ needed)."},
        "text": {"type": "string", "description": "What you want from it, with everything it needs."},
    },
    required=["to", "text"],
)
def agent_send(to: str, text: str) -> str:
    if not isinstance(to, str) or not isinstance(text, str):
        raise ToolError("to and text must be strings.")
    pane = caller_pane()
    if pane is None:
        raise ToolError(
            "You run outside a Tern pane (TERN_PANE names none), so there is no agent to send as. "
            "agent_list and agent_read still work."
        )
    name = to.strip().removeprefix("@").strip()
    if not name:
        raise ToolError("to is empty.")
    body = text.strip()[:MAX_TEXT]
    if not body:
        raise ToolError("text is empty.")
    data = data_dir()
    ref = f"{int(time.time() * 1000)}-{secrets.token_hex(4)}"
    request = {"v": 1, "id": ref, "at": int(time.time() * 1000), "from_pane": pane, "to": name, "text": body}
    outbox = data / "outbox" / f"{ref}.json"
    result = data / "results" / f"{ref}.json"
    write_atomic(outbox, json.dumps(request, ensure_ascii=False).encode("utf-8"))

    deadline = time.monotonic() + WAIT_S
    while time.monotonic() < deadline:
        answer = read_json(result) if result.exists() else None
        if isinstance(answer, dict) and isinstance(answer.get("text"), str):
            try:
                result.unlink()
            except OSError:
                pass
            if answer.get("ok") is True:
                return answer["text"]
            raise ToolError(answer["text"])
        time.sleep(POLL_S)
    try:
        # Taking the request back is the same act as the host half taking it: only one of the two succeeds.
        outbox.unlink()
    except OSError:
        return (
            f"Queued for {name}: Talk has your message, but no Tern window said within {WAIT_S:g} s that "
            "it was delivered. agent_list shows it under `undelivered` until it arrives or fails."
        )
    raise ToolError("Nothing was sent: Talk did not take the message. Is Tern running with its talk plugin loaded?")


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[0] == "put":
        write_atomic(Path(argv[1]), sys.stdin.buffer.read())
        return 0
    if argv:
        print("usage: talk_mcp.py [put PATH]", file=sys.stderr)
        return 2
    server.serve()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
