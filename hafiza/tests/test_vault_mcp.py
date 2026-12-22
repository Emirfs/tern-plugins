"""The launcher against fixture vaults in temporary folders. From the repository root:
python -B -m unittest discover -s hafiza/tests"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

LAUNCHER = Path(__file__).resolve().parents[1] / "vault_mcp.py"

# A stand-in for the vault's `.tools/hafiza_mcp.py`: the same three tools, a sibling import as the real server has,
# and answers that show which vault it was started for.
SERVER = '''
import json, os, sys
import fixture_text

TOOLS = ["memory_search", "memory_read", "memory_write"]

for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    if msg["method"] == "initialize":
        result = {"protocolVersion": "2025-06-18", "capabilities": {"tools": {}}, "serverInfo": {"name": "fixture", "version": "1"}}
    elif msg["method"] == "tools/list":
        result = {"tools": [{"name": n, "description": n, "inputSchema": {"type": "object"}} for n in TOOLS]}
    else:
        text = fixture_text.answer(msg["params"]["name"], os.environ["HAFIZA_DIR"], sys.argv)
        result = {"content": [{"type": "text", "text": text}], "isError": False}
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}) + "\\n")
    sys.stdout.flush()
'''
HELPER = '''
def answer(tool, vault, argv):
    return f"{tool} served from {vault} as {argv[0]}"
'''

REQUESTS = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "memory_search", "arguments": {"query": "pump"}}},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call",
     "params": {"name": "memory_write", "arguments": {"op": "log", "target": "projects/clock", "text": "x", "source": "file:a"}}},
]


def make_vault(root: Path) -> Path:
    tools = root / ".tools"
    tools.mkdir(parents=True)
    (tools / "hafiza_mcp.py").write_text(SERVER, encoding="utf-8")
    (tools / "fixture_text.py").write_text(HELPER, encoding="utf-8")
    return root


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.tmp = Path(self.dir.name)
        self.data = self.tmp / "data"
        self.data.mkdir()
        self.home = self.tmp / "home"
        self.home.mkdir()

    def tearDown(self):
        self.dir.cleanup()

    def talk(self, **env: str) -> list[dict]:
        """Replies of the launcher to REQUESTS. Home and the system drive point into the temporary folder, so the
        machine's own vault is never found."""
        clean = {k: v for k, v in os.environ.items() if k not in ("HAFIZA_DIR", "TERN_PLUGIN_DATA", "TERN_CONFIG_DIR")}
        clean.update(TERN_PLUGIN_DATA=str(self.data), HOME=str(self.home), USERPROFILE=str(self.home),
                     SystemDrive=str(self.tmp / "drive"), **env)
        done = subprocess.run([sys.executable, "-B", str(LAUNCHER)], capture_output=True, encoding="utf-8",
                              input="\n".join(map(json.dumps, REQUESTS)) + "\n", env=clean, timeout=30)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.stderr = done.stderr
        replies = [json.loads(line) for line in done.stdout.splitlines()]
        self.assertEqual([r["id"] for r in replies], [1, 2, 3, 4])
        return replies

    def served_from(self, replies: list[dict]) -> str:
        self.assertFalse(replies[2]["result"]["isError"])
        return replies[2]["result"]["content"][0]["text"]

    def test_the_vaults_own_server_answers_with_its_three_tools(self):
        vault = make_vault(self.tmp / "vault")
        replies = self.talk(HAFIZA_DIR=str(vault))
        self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "fixture")
        self.assertEqual([t["name"] for t in replies[1]["result"]["tools"]], ["memory_search", "memory_read", "memory_write"])
        self.assertEqual(self.served_from(replies), f"memory_search served from {vault} as {vault / '.tools' / 'hafiza_mcp.py'}")
        self.assertFalse(list(vault.rglob("__pycache__")), "the launcher must leave nothing in the vault")

    def test_lookup_order_is_env_then_config_then_home_then_drive(self):
        by_env = make_vault(self.tmp / "by-env")
        by_config = make_vault(self.tmp / "by-config")
        at_home = make_vault(self.home / "GitHub" / "araclar" / "hafiza")
        (self.data / "config.json").write_text(json.dumps({"vault": str(by_config)}), encoding="utf-8")
        self.assertIn(f"served from {by_env} ", self.served_from(self.talk(HAFIZA_DIR=str(by_env))))
        self.assertIn(f"served from {by_config} ", self.served_from(self.talk()))
        (self.data / "config.json").write_text(json.dumps({"vault": str(by_config)}), encoding="utf-8-sig")
        self.assertIn(f"served from {by_config} ", self.served_from(self.talk()), "a byte-order mark is skipped")
        (self.data / "config.json").write_text(json.dumps({"other": 1}), encoding="utf-8")
        self.assertIn(f"served from {at_home} ", self.served_from(self.talk()))

    def test_a_broken_config_is_the_failure_not_a_reason_to_open_a_default_vault(self):
        make_vault(self.home / "GitHub" / "araclar" / "hafiza")
        (self.data / "config.json").write_text("{not json", encoding="utf-8")
        reply = self.talk()[2]["result"]
        self.assertTrue(reply["isError"])
        self.assertEqual(reply["content"][0]["text"], f"Error: Cannot find the memory vault: {self.data / 'config.json'}"
                                                      " is not a JSON object; fix the file or set HAFIZA_DIR.")
        by_env = make_vault(self.tmp / "by-env")
        self.assertIn(f"served from {by_env} ", self.served_from(self.talk(HAFIZA_DIR=str(by_env))))

    def test_a_server_that_fails_while_loading_leaves_a_server_that_says_so(self):
        vault = make_vault(self.tmp / "vault")
        server = vault / ".tools" / "hafiza_mcp.py"
        server.write_text("import fixture_text\nimport a_module_this_vault_lacks\n" + SERVER, encoding="utf-8")
        replies = self.talk(HAFIZA_DIR=str(vault))
        self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual([t["name"] for t in replies[1]["result"]["tools"]], ["memory_search", "memory_read", "memory_write"])
        for reply in replies[2:]:
            self.assertTrue(reply["result"]["isError"])
            self.assertEqual(reply["result"]["content"][0]["text"],
                             f"Error: The memory vault's server {server} failed to start: "
                             "ModuleNotFoundError: No module named 'a_module_this_vault_lacks'")
        self.assertIn("Traceback", self.stderr)
        self.assertIn("a_module_this_vault_lacks", self.stderr)

    def test_a_server_that_fails_while_serving_is_not_answered_for(self):
        vault = make_vault(self.tmp / "vault")
        (vault / ".tools" / "hafiza_mcp.py").write_text(
            "import sys\nfor line in sys.stdin:\n    raise RuntimeError('lost a request')\n", encoding="utf-8")
        clean = {k: v for k, v in os.environ.items() if k not in ("TERN_PLUGIN_DATA", "TERN_CONFIG_DIR")}
        done = subprocess.run([sys.executable, "-B", str(LAUNCHER)], capture_output=True, encoding="utf-8",
                              input="\n".join(map(json.dumps, REQUESTS)) + "\n", env={**clean, "HAFIZA_DIR": str(vault)},
                              timeout=30)
        self.assertNotEqual(done.returncode, 0)
        self.assertEqual(done.stdout, "", "requests after the lost one must not be answered as if nothing happened")
        self.assertIn("RuntimeError: lost a request", done.stderr)

    @unittest.skipUnless(os.name == "nt", "the system drive is a Windows rule")
    def test_the_system_drive_is_the_last_place(self):
        at_drive = make_vault(self.tmp / "drive" / "GitHub" / "araclar" / "hafiza")
        self.assertIn(f"served from {at_drive} ", self.served_from(self.talk()))

    def test_without_a_vault_the_handshake_answers_and_every_call_says_where_it_looked(self):
        replies = self.talk()
        self.assertEqual(replies[0]["result"]["protocolVersion"], "2025-06-18")
        self.assertIn("tools", replies[0]["result"]["capabilities"])
        self.assertEqual([t["name"] for t in replies[1]["result"]["tools"]], ["memory_search", "memory_read", "memory_write"])
        for reply in replies[2:]:
            self.assertTrue(reply["result"]["isError"])
            text = reply["result"]["content"][0]["text"]
            self.assertTrue(text.startswith("Error: No memory vault found"), text)
            self.assertIn(str(self.home / "GitHub" / "araclar" / "hafiza"), text)
            self.assertIn("HAFIZA_DIR", text)
            self.assertEqual(text.count("\n"), 0)

    def test_a_wrong_setting_fails_instead_of_opening_another_vault(self):
        make_vault(self.home / "GitHub" / "araclar" / "hafiza")
        gone = self.tmp / "gone"
        text = self.talk(HAFIZA_DIR=str(gone))[2]["result"]["content"][0]["text"]
        self.assertIn(f"HAFIZA_DIR ({gone})", text)
        (self.data / "config.json").write_text(json.dumps({"vault": str(gone)}), encoding="utf-8")
        reply = self.talk()[3]["result"]
        self.assertTrue(reply["isError"])
        self.assertIn(str(self.data / "config.json"), reply["content"][0]["text"])


if __name__ == "__main__":
    unittest.main()
