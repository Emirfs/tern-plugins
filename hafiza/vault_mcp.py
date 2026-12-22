"""Launcher of the memory vault's MCP server, so an agent's MCP configuration needs no vault path.

Finds the vault by the plugin's rule (the pane uses the same one, `lib/vault.luau`):

1. `HAFIZA_DIR`, when set;
2. `vault` in `<plugin data>/config.json`, when set;
3. `~/GitHub/araclar/hafiza`, when it holds `.tools/hafiza_mcp.py`;
4. `C:\\GitHub\\araclar\\hafiza` (the system drive, Windows only), when it holds `.tools/hafiza_mcp.py`.

A setting (1, 2) is taken as given and never skipped, and a `config.json` that exists but cannot be read stops
the lookup at step 2. The vault's own `.tools/hafiza_mcp.py` then runs in this process on this stdio and serves
`memory_search`, `memory_read` and `memory_write`. Without a vault, or when that server fails while loading, this
file answers the MCP handshake itself and fails every call with one sentence that says where it looked or what
the server raised.

Standard library only; run as `python -B vault_mcp.py`.
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import runpy
import sys
import traceback

PLUGIN_ID = "hafiza"
SERVER = Path(".tools") / "hafiza_mcp.py"
TOOLS = ("memory_search", "memory_read", "memory_write")
PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")


def data_dir() -> Path:
    """The plugin's data directory: `TERN_PLUGIN_DATA`, else where Tern keeps it on this system."""
    env = os.environ
    if env.get("TERN_PLUGIN_DATA"):
        return Path(env["TERN_PLUGIN_DATA"])
    if env.get("TERN_CONFIG_DIR"):
        return Path(env["TERN_CONFIG_DIR"]) / "plugin-data" / PLUGIN_ID
    if os.name == "nt":
        base = Path(env.get("LOCALAPPDATA") or Path.home() / "AppData" / "Local") / "Tern"
    elif sys.platform == "darwin":
        base = Path.home() / "Library" / "Application Support" / "Tern"
    else:
        base = Path(env.get("XDG_STATE_HOME") or Path.home() / ".local" / "state") / "tern"
    return base / "plugin-data" / PLUGIN_ID


def configured() -> tuple[str, str]:
    """(`vault` of `<data>/config.json`, "") with "" for a missing file or key, or ("", what is wrong with the
    file). A leading byte-order mark is skipped."""
    file = data_dir() / "config.json"
    try:
        text = file.read_text(encoding="utf-8-sig")
    except FileNotFoundError:
        return "", ""
    except (OSError, ValueError) as exc:
        return "", f"{file} could not be read ({type(exc).__name__})"
    try:
        config = json.loads(text)
    except ValueError:
        config = None
    if not isinstance(config, dict):
        return "", f"{file} is not a JSON object"
    vault = config.get("vault")
    if vault is None:
        return "", ""
    if not isinstance(vault, str):
        return "", f"{file} has a \"vault\" that is not a string"
    return vault.strip(), ""


def find_vault() -> tuple[Path | None, str]:
    """(vault, "") or (None, the sentence that says where it was looked for)."""
    setting = os.environ.get("HAFIZA_DIR", "").strip()
    if setting:
        looked = [f"HAFIZA_DIR ({setting})"]
        candidates = [Path(setting)]
    else:
        setting, problem = configured()
        if problem:
            return None, f"Cannot find the memory vault: {problem}; fix the file or set HAFIZA_DIR."
        if setting:
            looked = [f"vault in {data_dir() / 'config.json'} ({setting})"]
            candidates = [Path(setting)]
        else:
            candidates = [Path.home() / "GitHub" / "araclar" / "hafiza"]
            if os.name == "nt":
                candidates.append(Path((os.environ.get("SystemDrive") or "C:") + "\\GitHub\\araclar\\hafiza"))
            looked = [str(c) for c in candidates]
    for candidate in candidates:
        if (candidate / SERVER).is_file():
            return candidate, ""
    return None, ("No memory vault found: looked for " + SERVER.as_posix() + " under " + ", then ".join(looked)
                  + "; set HAFIZA_DIR or \"vault\" in " + str(data_dir() / "config.json") + ".")


class _Watched:
    """Standard input that remembers whether anything was asked of it, so a server that failed before its first
    read can be told from one that failed while serving."""

    def __init__(self, stream) -> None:
        self._stream, self.used = stream, False

    def __getattr__(self, name: str):
        if name.startswith("read"):
            self.used = True
        return getattr(self._stream, name)

    def __iter__(self):
        return self

    def __next__(self) -> str:
        self.used = True
        return next(self._stream)


def serve_missing(reason: str) -> None:
    """The handshake and the tool list still answer; every call fails with `reason`."""
    for stream in (sys.stdin, sys.stdout):
        stream.reconfigure(encoding="utf-8", newline="\n")
    tools = [{"name": name, "description": "Unavailable. " + reason, "inputSchema": {"type": "object"}} for name in TOOLS]
    for line in sys.stdin:
        if not line.strip():
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if not isinstance(msg, dict) or "id" not in msg or not isinstance(msg.get("method"), str):
            continue  # a notification, or nothing this server can answer
        method, params = msg["method"], msg.get("params")
        error = None
        if method == "initialize":
            asked = params.get("protocolVersion") if isinstance(params, dict) else None
            result: dict = {"protocolVersion": asked if asked in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
                            "capabilities": {"tools": {}}, "serverInfo": {"name": PLUGIN_ID, "version": "0.2.0"},
                            "instructions": reason}
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": tools}
        elif method == "tools/call":
            result = {"content": [{"type": "text", "text": "Error: " + reason}], "isError": True}
        else:
            error = {"code": -32601, "message": f"unknown method {method}"}
        reply = {"jsonrpc": "2.0", "id": msg["id"], **({"error": error} if error else {"result": result})}
        sys.stdout.write(json.dumps(reply, ensure_ascii=False, separators=(",", ":")) + "\n")
        sys.stdout.flush()


def main() -> None:
    vault, reason = find_vault()
    if vault is None:
        serve_missing(reason)
        return
    server = vault / SERVER
    os.environ["HAFIZA_DIR"] = str(vault)  # the server and the lookup must agree on the vault
    sys.dont_write_bytecode = True  # nothing may appear in the vault's working tree
    sys.path.insert(0, str(server.parent))  # the server imports its sibling modules
    sys.argv = [str(server)]
    stdin, stdout = sys.stdin, sys.stdout
    watched = sys.stdin = _Watched(stdin)
    try:
        runpy.run_path(str(server), run_name="__main__")
    except Exception as exc:
        sys.stdin, sys.stdout = stdin, stdout
        if watched.used:
            raise  # it was serving: the client has lost a request, a second server cannot answer it
        traceback.print_exc(file=sys.stderr)
        what = " ".join(f"{type(exc).__name__}: {exc}".split())
        serve_missing(f"The memory vault's server {server} failed to start: {what}")


if __name__ == "__main__":
    main()
