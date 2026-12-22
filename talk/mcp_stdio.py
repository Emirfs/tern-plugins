"""A Model Context Protocol server over stdio, tools only, standard library only.

One file so a plugin stays installable alone: the canonical copy is `shared/mcp_stdio.py`, every plugin that
serves tools keeps a byte-identical copy beside its server, and `lune run scripts/check.luau` fails when a copy
differs. Change the canonical file, then copy it over the others.

    server = Server("jira", "0.3.0", instructions="How to use these tools.")

    @server.tool("jira_issue", "Read one issue.", {"key": {"type": "string"}}, required=["key"])
    def issue(key: str) -> str:
        return "..."

    if __name__ == "__main__":
        server.serve()

A tool returns the text the model reads. `ToolError` is a failure the model should read too (an unknown key, a
refused write); any other exception is a bug: the model hears "Internal error" and the traceback goes to stderr.
"""
from __future__ import annotations

import json
import sys
import traceback
from typing import Any, Callable, Iterable, TextIO

# Newest first. A client that asks for one of these gets it; any other client gets the newest.
PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")

PARSE_ERROR, INVALID_REQUEST, METHOD_NOT_FOUND, INVALID_PARAMS = -32700, -32600, -32601, -32602


class ToolError(Exception):
    """A failed call whose message is meant for the calling model."""


class _Tool:
    __slots__ = ("name", "description", "properties", "required", "fn")

    def __init__(self, name: str, description: str, properties: dict[str, Any], required: tuple[str, ...],
                 fn: Callable[..., str]) -> None:
        self.name, self.description, self.properties, self.required, self.fn = name, description, properties, required, fn

    def listing(self) -> dict[str, Any]:
        schema: dict[str, Any] = {"type": "object", "properties": self.properties, "additionalProperties": False}
        if self.required:
            schema["required"] = list(self.required)
        return {"name": self.name, "description": self.description, "inputSchema": schema}


class Server:
    def __init__(self, name: str, version: str, instructions: str | None = None) -> None:
        self.name, self.version, self.instructions = name, version, instructions
        self._tools: dict[str, _Tool] = {}

    def tool(self, name: str, description: str, properties: dict[str, Any] | None = None,
             required: Iterable[str] = ()) -> Callable[[Callable[..., str]], Callable[..., str]]:
        """Registers `fn(**arguments) -> str` as tool `name`. `properties` is the JSON Schema of its arguments."""
        props = dict(properties or {})
        needed = tuple(required)
        missing = [key for key in needed if key not in props]
        if missing:
            raise ValueError(f"tool {name}: required {missing} not in properties")
        if name in self._tools:
            raise ValueError(f"tool {name} is registered twice")

        def register(fn: Callable[..., str]) -> Callable[..., str]:
            self._tools[name] = _Tool(name, description, props, needed, fn)
            return fn

        return register

    # ------------------------------------------------------------------ protocol

    def handle(self, msg: Any) -> Any:
        """Answers one decoded JSON-RPC message (or a batch); `None` when nothing is owed (a notification)."""
        if isinstance(msg, list):
            replies = [reply for reply in (self.handle(one) for one in msg) if reply is not None]
            return replies or None
        if not isinstance(msg, dict) or not isinstance(msg.get("method"), str):
            if isinstance(msg, dict) and "method" not in msg and ("result" in msg or "error" in msg):
                return None  # a response to a request this server never sends
            return _error(msg.get("id") if isinstance(msg, dict) else None, INVALID_REQUEST, "not a JSON-RPC request")
        if "id" not in msg:
            return None
        mid, method = msg["id"], msg["method"]
        params = msg.get("params")
        if params is None:
            params = {}
        if not isinstance(params, dict):
            return _error(mid, INVALID_PARAMS, "params must be an object")
        if method == "initialize":
            asked = params.get("protocolVersion")
            result: dict[str, Any] = {
                "protocolVersion": asked if asked in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0],
                "capabilities": {"tools": {}},
                "serverInfo": {"name": self.name, "version": self.version},
            }
            if self.instructions:
                result["instructions"] = self.instructions
            return _result(mid, result)
        if method == "ping":
            return _result(mid, {})
        if method == "tools/list":
            return _result(mid, {"tools": [tool.listing() for tool in self._tools.values()]})
        if method == "tools/call":
            tool = self._tools.get(params.get("name"))
            if tool is None:
                return _error(mid, INVALID_PARAMS, f"unknown tool {params.get('name')!r}")
            text, failed = self._call(tool, params.get("arguments"))
            return _result(mid, {"content": [{"type": "text", "text": text}], "isError": failed})
        return _error(mid, METHOD_NOT_FOUND, f"unknown method {method}")

    def _call(self, tool: _Tool, arguments: Any) -> tuple[str, bool]:
        if arguments is None:
            arguments = {}
        if not isinstance(arguments, dict):
            return "Error: arguments must be an object.", True
        unknown = sorted(key for key in arguments if key not in tool.properties)
        if unknown:
            known = ", ".join(tool.properties) or "none"
            return f"Error: unknown argument {', '.join(unknown)}. {tool.name} takes: {known}.", True
        missing = [key for key in tool.required if arguments.get(key) is None]
        if missing:
            return f"Error: {tool.name} needs {', '.join(missing)}.", True
        try:
            return str(tool.fn(**arguments)), False
        except ToolError as exc:
            return f"Error: {exc}", True
        except Exception as exc:  # a bug in the tool: the model gets one line, the log gets the rest
            traceback.print_exc(file=sys.stderr)
            return f"Internal error in {tool.name}: {type(exc).__name__}: {exc}", True

    def serve(self, stdin: TextIO | None = None, stdout: TextIO | None = None) -> None:
        """Reads one JSON-RPC message per line until the input ends. Only replies ever reach `stdout`."""
        source = stdin if stdin is not None else sys.stdin
        sink = stdout if stdout is not None else sys.stdout
        for stream in (source, sink):
            if hasattr(stream, "reconfigure"):
                stream.reconfigure(encoding="utf-8", newline="\n")
        if stdout is None:
            sys.stdout = sys.stderr  # a stray print in a tool must not corrupt the protocol stream
        for line in source:
            if not line.strip():
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError as exc:
                reply: Any = _error(None, PARSE_ERROR, f"invalid JSON: {exc.msg}")
            else:
                reply = self.handle(msg)
            if reply is not None:
                sink.write(json.dumps(reply, ensure_ascii=False, separators=(",", ":")) + "\n")
                sink.flush()


def _result(mid: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": mid, "result": result}


def _error(mid: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}}
