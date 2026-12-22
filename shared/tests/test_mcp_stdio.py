import io
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from mcp_stdio import INVALID_PARAMS, METHOD_NOT_FOUND, PARSE_ERROR, PROTOCOL_VERSIONS, Server, ToolError  # noqa: E402


def make() -> Server:
    server = Server("sample", "1.2.3", instructions="Use echo.")

    @server.tool("echo", "Says it back.", {"text": {"type": "string"}, "times": {"type": "integer"}}, required=["text"])
    def echo(text: str, times: int = 1) -> str:
        if times > 3:
            raise ToolError("at most 3 times")
        if times < 0:
            raise RuntimeError("negative")
        return text * times

    return server


def call(server: Server, name: str, arguments=None, mid=7):
    return server.handle({"jsonrpc": "2.0", "id": mid, "method": "tools/call", "params": {"name": name, "arguments": arguments}})


class Handshake(unittest.TestCase):
    def test_a_known_version_is_kept_and_an_unknown_one_gets_the_newest(self):
        server = make()
        old = server.handle({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}})
        self.assertEqual(old["result"]["protocolVersion"], "2024-11-05")
        self.assertEqual(old["result"]["serverInfo"], {"name": "sample", "version": "1.2.3"})
        self.assertEqual(old["result"]["instructions"], "Use echo.")
        new = server.handle({"jsonrpc": "2.0", "id": 2, "method": "initialize", "params": {"protocolVersion": "2099-01-01"}})
        self.assertEqual(new["result"]["protocolVersion"], PROTOCOL_VERSIONS[0])

    def test_notifications_and_stray_responses_get_no_reply(self):
        server = make()
        self.assertIsNone(server.handle({"jsonrpc": "2.0", "method": "notifications/initialized"}))
        self.assertIsNone(server.handle({"jsonrpc": "2.0", "id": 4, "result": {}}))

    def test_unknown_method_is_a_protocol_error(self):
        reply = make().handle({"jsonrpc": "2.0", "id": 3, "method": "resources/list"})
        self.assertEqual(reply["error"]["code"], METHOD_NOT_FOUND)

    def test_list_carries_the_argument_schema(self):
        tools = make().handle({"jsonrpc": "2.0", "id": 5, "method": "tools/list"})["result"]["tools"]
        self.assertEqual(tools[0]["name"], "echo")
        self.assertEqual(tools[0]["inputSchema"]["required"], ["text"])
        self.assertIn("times", tools[0]["inputSchema"]["properties"])


class Calls(unittest.TestCase):
    def test_a_call_returns_the_tools_text(self):
        result = call(make(), "echo", {"text": "ab", "times": 2})["result"]
        self.assertEqual(result, {"content": [{"type": "text", "text": "abab"}], "isError": False})

    def test_a_tool_error_reaches_the_model_as_a_failed_call(self):
        result = call(make(), "echo", {"text": "a", "times": 9})["result"]
        self.assertTrue(result["isError"])
        self.assertEqual(result["content"][0]["text"], "Error: at most 3 times")

    def test_a_missing_or_unknown_argument_never_reaches_the_tool(self):
        missing = call(make(), "echo", {})["result"]
        self.assertTrue(missing["isError"])
        self.assertIn("needs text", missing["content"][0]["text"])
        unknown = call(make(), "echo", {"text": "a", "loud": True})["result"]
        self.assertTrue(unknown["isError"])
        self.assertIn("unknown argument loud", unknown["content"][0]["text"])

    def test_a_bug_in_a_tool_is_one_line_for_the_model(self):
        stderr, sys.stderr = sys.stderr, io.StringIO()
        try:
            result = call(make(), "echo", {"text": "a", "times": -1})["result"]
            logged = sys.stderr.getvalue()
        finally:
            sys.stderr = stderr
        self.assertTrue(result["isError"])
        self.assertEqual(result["content"][0]["text"], "Internal error in echo: RuntimeError: negative")
        self.assertIn("Traceback", logged)

    def test_an_unknown_tool_is_a_protocol_error(self):
        self.assertEqual(call(make(), "nope")["error"]["code"], INVALID_PARAMS)

    def test_registering_a_name_twice_or_requiring_an_undeclared_argument_fails_at_start(self):
        server = make()
        with self.assertRaises(ValueError):
            server.tool("echo", "again")(lambda: "")
        with self.assertRaises(ValueError):
            server.tool("other", "x", {"a": {"type": "string"}}, required=["b"])


class Stream(unittest.TestCase):
    def test_one_reply_line_per_request_and_bad_json_does_not_end_the_server(self):
        lines = [
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}),
            "",
            "{not json",
            json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "echo", "arguments": {"text": "ığ"}}}),
        ]
        out = io.StringIO()
        make().serve(io.StringIO("\n".join(lines) + "\n"), out)
        replies = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual([reply.get("id") for reply in replies], [1, None, 2])
        self.assertEqual(replies[1]["error"]["code"], PARSE_ERROR)
        self.assertEqual(replies[2]["result"]["content"][0]["text"], "ığ")
        self.assertIn("ığ", out.getvalue())  # written as text, not as \u escapes

    def test_a_batch_is_answered_as_a_batch(self):
        batch = [{"jsonrpc": "2.0", "id": 1, "method": "ping"}, {"jsonrpc": "2.0", "method": "notifications/x"}]
        self.assertEqual(make().handle(batch), [{"jsonrpc": "2.0", "id": 1, "result": {}}])


if __name__ == "__main__":
    unittest.main()
