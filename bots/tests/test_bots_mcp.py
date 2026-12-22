"""The bots MCP server over a temporary data folder: who the caller is, and what lands in the bot's files."""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import bots_mcp  # noqa: E402


class Case(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.data = Path(folder.name)
        for handle in ("reviewer", "watcher"):
            (self.data / "bots" / handle).mkdir(parents=True)
            (self.data / "bots" / handle / "bot.json").write_text(json.dumps({"handle": handle}), encoding="utf-8")
        # As the host half writes it: the reviewer's agent runs in pane 41.
        state = {"v": 1, "bots": {"reviewer": {"pane": 41, "pending": []}, "watcher": {"pending": []}}}
        (self.data / "state.json").write_text(json.dumps(state), encoding="utf-8")
        self.server = bots_mcp.build()

    def call(self, pane, tool, **arguments):
        """One tool call from an agent in `pane` (None: the engine handed no pane over): (text, failed)."""
        env = {"TERN_PLUGIN_DATA": str(self.data)}
        if pane is not None:
            env["TERN_PANE"] = str(pane)
        with mock.patch.dict(os.environ, env):
            if pane is None:
                os.environ.pop("TERN_PANE", None)
            reply = self.server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                        "params": {"name": tool, "arguments": arguments}})
        return reply["result"]["content"][0]["text"], reply["result"]["isError"]

    def lessons(self, handle):
        path = self.data / "bots" / handle / "lessons.json"
        return json.loads(path.read_text(encoding="utf-8")) if path.exists() else None


class Lessons(Case):
    def test_a_lesson_from_a_bots_pane_lands_in_that_bots_file(self):
        text, failed = self.call(41, "lesson", text="  Do not restart the box; call the owner.  ")
        self.assertFalse(failed, text)
        stored = self.lessons("reviewer")
        self.assertEqual(stored["v"], 1)
        self.assertEqual(len(stored["lessons"]), 1)
        lesson = stored["lessons"][0]
        self.assertEqual(lesson["text"], "Do not restart the box; call the owner.")
        self.assertRegex(lesson["id"], r"^[0-9a-f]{8}$")
        self.assertRegex(lesson["at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
        self.assertIsNone(self.lessons("watcher"), "the lesson went to another bot too")

    def test_lessons_are_kept_in_the_order_they_were_taught_and_can_be_removed(self):
        self.call(41, "lesson", text="First rule.")
        self.call(41, "lesson", op="add", text="Second rule.")
        listed, failed = self.call(41, "lesson", op="list")
        self.assertFalse(failed)
        self.assertEqual([one["text"] for one in json.loads(listed)], ["First rule.", "Second rule."])
        first = json.loads(listed)[0]["id"]
        self.assertEqual(self.call(41, "lesson", op="remove", id=first), ("Removed.", False))
        self.assertEqual([one["text"] for one in self.lessons("reviewer")["lessons"]], ["Second rule."])
        text, failed = self.call(41, "lesson", op="remove", id=first)
        self.assertTrue(failed)
        self.assertIn("removed already", text)

    def test_an_empty_or_endless_lesson_is_refused(self):
        self.assertTrue(self.call(41, "lesson", text="   ")[1])
        text, failed = self.call(41, "lesson", text="x" * 1001)
        self.assertTrue(failed)
        self.assertIn("under 1000 characters", text)
        self.assertIsNone(self.lessons("reviewer"))


class Callers(Case):
    def test_a_caller_that_is_no_bot_and_names_none_is_refused(self):
        for pane in (7, None):
            text, failed = self.call(pane, "lesson", text="A rule.")
            self.assertTrue(failed)
            self.assertIn("say which bot you mean", text)
            self.assertIn("reviewer, watcher", text)
        self.assertIsNone(self.lessons("reviewer"))
        self.assertIsNone(self.lessons("watcher"))

    def test_a_caller_that_is_no_bot_names_the_bot(self):
        text, failed = self.call(7, "lesson", text="A rule.", bot="@watcher")
        self.assertFalse(failed, text)
        self.assertEqual(len(self.lessons("watcher")["lessons"]), 1)
        text, failed = self.call(7, "lesson", text="A rule.", bot="nobody")
        self.assertTrue(failed)
        self.assertIn("There is no bot @nobody", text)
        text, failed = self.call(7, "lesson", text="A rule.", bot="../reviewer")
        self.assertTrue(failed)

    def test_a_pane_variable_the_client_did_not_expand_is_no_pane(self):
        # Claude Code may hand the entry's text over as it is; "41" inside it must not make it pane 41.
        for literal in ("${TERN_PANE:-}", "${TERN_PANE:-41}", "pane 41", "41.0", "-41", ""):
            text, failed = self.call(literal, "lesson", text="A rule.")
            self.assertTrue(failed, literal)
            self.assertIn("say which bot you mean", text)
        self.assertIsNone(self.lessons("reviewer"))
        text, failed = self.call("${TERN_PANE:-}", "lesson", text="A rule.", bot="reviewer")
        self.assertFalse(failed, text)

    def test_a_bot_cannot_use_the_tools_as_another_bot(self):
        text, failed = self.call(41, "lesson", text="A rule.", bot="watcher")
        self.assertTrue(failed)
        self.assertIn("You are @reviewer", text)
        self.assertIsNone(self.lessons("watcher"))
        self.assertFalse(self.call(41, "lesson", text="A rule.", bot="reviewer")[1])

    def test_the_data_folder_is_found_without_the_variable(self):
        with mock.patch.dict(os.environ, {"TERN_CONFIG_DIR": "/somewhere/tern"}):
            os.environ.pop("TERN_PLUGIN_DATA", None)
            self.assertEqual(bots_mcp.data_dir(), Path("/somewhere/tern") / "plugin-data" / "bots")


class Recipes(Case):
    def test_a_recipe_is_saved_as_a_file_and_its_uses_are_counted(self):
        text, failed = self.call(41, "skill_save", name="restart-offline-box",
                                 description='When a box stays\n"offline" after a power cut.', steps="1. Ask it.\n2. Wait.")
        self.assertFalse(failed, text)
        path = self.data / "bots" / "reviewer" / "skills" / "restart-offline-box.md"
        self.assertEqual(text, f"Saved to {path}.")
        self.assertEqual(
            path.read_text(encoding="utf-8"),
            "---\nname: restart-offline-box\ndescription: \"When a box stays 'offline' after a power cut.\"\n---\n\n1. Ask it.\n2. Wait.\n",
        )
        self.assertEqual(self.call(41, "skill_used", name="restart-offline-box", worked=True), ("Counted.", False))
        self.call(41, "skill_used", name="restart-offline-box", worked=False)
        self.call(41, "skill_used", name="restart-offline-box", worked=True)
        counts = json.loads(path.with_suffix(".json").read_text(encoding="utf-8"))
        self.assertEqual(counts, {"v": 1, "uses": 3, "successes": 2})
        # Saving again replaces the recipe and keeps its counts.
        self.call(41, "skill_save", name="restart-offline-box", description="Shorter.", steps="1. Ask it.")
        self.assertIn("1. Ask it.\n", path.read_text(encoding="utf-8"))
        self.assertEqual(json.loads(path.with_suffix(".json").read_text(encoding="utf-8"))["uses"], 3)
        leftovers = [entry.name for entry in path.parent.iterdir() if entry.name.endswith(".tmp")]
        self.assertEqual(leftovers, [])

    def test_a_bad_recipe_name_and_an_unknown_recipe_are_refused(self):
        text, failed = self.call(41, "skill_save", name="../Escape", description="x", steps="y")
        self.assertTrue(failed)
        self.assertIn("lowercase letters, digits and dashes", text)
        self.assertFalse((self.data / "bots" / "Escape.md").exists())
        text, failed = self.call(41, "skill_used", name="never-saved", worked=True)
        self.assertTrue(failed)
        self.assertIn("no recipe named never-saved", text)

    def test_the_server_offers_the_three_tools(self):
        listed = self.server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        self.assertEqual([tool["name"] for tool in listed["result"]["tools"]], ["lesson", "skill_save", "skill_used"])


if __name__ == "__main__":
    unittest.main()
