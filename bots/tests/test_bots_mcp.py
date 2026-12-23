"""The bots MCP server over a temporary data folder: who the caller is, and what lands in the bot's files."""
import json
import os
import sys
import tempfile
import threading
import time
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

    def test_the_server_offers_its_six_tools(self):
        listed = self.server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        self.assertEqual([tool["name"] for tool in listed["result"]["tools"]], ["lesson", "skill_save", "skill_used", "tell", "ask", "routine"])


class Told(Case):
    """What a bot says to its owner is left in `told/` for the host half to take in."""

    def notes(self):
        folder = self.data / "told"
        if not folder.is_dir():
            return []
        read = [json.loads(path.read_text(encoding="utf-8")) for path in sorted(folder.glob("*.json"))]
        return sorted(read, key=lambda note: note["kind"])

    def test_tell_leaves_what_the_bot_said_for_its_own_conversation(self):
        text, failed = self.call(41, "tell", text="  The build is green again.  ")
        self.assertFalse(failed, text)
        (note,) = self.notes()
        self.assertEqual({key: note[key] for key in ("v", "handle", "kind", "text")},
                         {"v": 1, "handle": "reviewer", "kind": "tell", "text": "The build is green again."})
        self.assertEqual(note["id"] + ".json", next((self.data / "told").glob("*.json")).name)
        self.assertLessEqual(abs(note["at"] - time.time()), 5)
        self.assertEqual(list((self.data / "told").glob(".*")), [], "a temporary file was left behind")

    def test_tell_refuses_nothing_to_say_too_much_and_a_caller_that_is_no_bot(self):
        for arguments in ({"text": "   "}, {"text": "x" * (bots_mcp.TELL_CHARS + 1)}):
            text, failed = self.call(41, "tell", **arguments)
            self.assertTrue(failed, text)
        text, failed = self.call(7, "tell", text="Hello")
        self.assertTrue(failed)
        self.assertIn("say which bot you mean", text)
        self.assertEqual(self.notes(), [])
        text, failed = self.call(7, "tell", text="On its behalf.", bot="@watcher")
        self.assertFalse(failed, text)
        self.assertEqual(self.notes()[0]["handle"], "watcher")

    def test_ask_leaves_a_question_with_an_id_and_its_choices(self):
        text, failed = self.call(41, "ask", question="Revert the commit?", choices=["Revert it", " Leave it "])
        self.assertFalse(failed, text)
        self.assertIn("End your turn", text)
        (note,) = self.notes()
        self.assertEqual(note["kind"], "ask")
        self.assertEqual(note["text"], "Revert the commit?")
        self.assertEqual(note["choices"], ["Revert it", "Leave it"])
        self.assertRegex(note["id"], r"^[0-9a-f]{8}$")

    def test_an_open_question_has_no_choices(self):
        self.call(41, "ask", question="Which branch is the release cut from?")
        self.assertEqual(self.notes()[0]["choices"], [])

    def test_ask_refuses_what_is_no_question(self):
        too_many = [f"Choice {n}" for n in range(bots_mcp.CHOICES + 1)]
        for arguments in ({"question": " "}, {"question": "Which?", "choices": too_many},
                          {"question": "Which?", "choices": ["ok", 3]},
                          {"question": "Which?", "choices": ["x" * (bots_mcp.CHOICE_CHARS + 1)]},
                          {"question": "Which?", "choices": "this one"}):
            text, failed = self.call(41, "ask", **arguments)
            self.assertTrue(failed, f"{arguments}: {text}")
        self.assertEqual(self.notes(), [])

    def test_lessons_and_recipes_leave_a_note_for_the_activity(self):
        self.call(41, "lesson", text="Never push to main.")
        self.call(41, "skill_save", name="fix-build", description="When the build is red.", steps="1. Look.")
        self.call(41, "skill_used", name="fix-build", worked=True)
        notes = self.notes()
        self.assertEqual([note["kind"] for note in notes], ["lesson", "recipe", "used"])
        self.assertEqual(notes[0]["text"], "Never push to main.")
        self.assertEqual((notes[1]["name"], notes[1]["text"]), ("fix-build", "When the build is red."))
        self.assertEqual((notes[2]["name"], notes[2]["worked"]), ("fix-build", True))


class Routines(Case):
    """`routine` reads the bot's definition itself and asks the host half for every change."""

    def host(self, answer):
        """Stands in for the host half once: answers the first request it finds with `answer(request)`."""
        seen = []

        def serve():
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                for path in (self.data / "requests").glob("*.json") if (self.data / "requests").is_dir() else ():
                    asked = json.loads(path.read_text(encoding="utf-8"))
                    seen.append(asked)
                    reply = answer(asked)
                    (self.data / "answers").mkdir(exist_ok=True)
                    temporary = self.data / "answers" / f".{path.name}.tmp"
                    temporary.write_text(json.dumps({"v": 1, "request": asked["id"], **reply}), encoding="utf-8")
                    os.replace(temporary, self.data / "answers" / path.name)
                    path.unlink()
                    return
                time.sleep(0.02)

        thread = threading.Thread(target=serve)
        thread.start()
        self.addCleanup(thread.join)
        return seen

    def test_list_reads_the_definition_and_a_version_1_file_reads_the_same(self):
        text, failed = self.call(41, "routine")
        self.assertFalse(failed, text)
        self.assertEqual(text, "You have no routines.")
        definition = {"version": 2, "handle": "reviewer", "routines": [
            {"id": "r1", "what": "Write the brief.", "at": "weekdays 09:00", "does": "tell"}]}
        (self.data / "bots" / "reviewer" / "bot.json").write_text(json.dumps(definition), encoding="utf-8")
        text, failed = self.call(41, "routine", op="list")
        self.assertEqual(json.loads(text), definition["routines"])
        old = {"handle": "watcher", "checks": [{"command": "./news.sh", "every_minutes": 15}],
               "schedules": [{"spec": "daily 18:00", "prompt": "Close the day."}]}
        (self.data / "bots" / "watcher" / "bot.json").write_text(json.dumps(old), encoding="utf-8")
        text, failed = self.call(7, "routine", bot="watcher")
        self.assertEqual(json.loads(text), [
            {"id": "r1", "what": "", "when": {"command": "./news.sh", "every_minutes": 15}},
            {"id": "r2", "what": "Close the day.", "at": "daily 18:00"}])

    def test_add_asks_the_host_half_and_says_what_it_made(self):
        seen = self.host(lambda asked: {"ok": True, "id": "r2", "text": "Weekdays at 09:00: Check the build."})
        wanted = {"what": "Check the build.", "at": "weekdays 09:00"}
        text, failed = self.call(41, "routine", op="add", routine=wanted)
        self.assertFalse(failed, text)
        self.assertEqual(text, "Made routine r2: Weekdays at 09:00: Check the build.")
        (asked,) = seen
        self.assertEqual({key: asked[key] for key in ("v", "handle", "op", "routine", "routine_id")},
                         {"v": 1, "handle": "reviewer", "op": "add", "routine": wanted, "routine_id": None})
        self.assertEqual(list((self.data / "answers").glob("*.json")), [], "the answer was left behind")

    def test_what_the_host_half_refuses_is_the_tools_error(self):
        seen = self.host(lambda asked: {"ok": False, "error": 'routine.at: "whenever" is no time.'})
        text, failed = self.call(41, "routine", op="change", id="r1", routine={"at": "whenever"})
        self.assertTrue(failed)
        self.assertIn('"whenever" is no time.', text)
        self.assertEqual((seen[0]["op"], seen[0]["routine_id"]), ("change", "r1"))

    def test_stop_names_the_routine_and_sends_none(self):
        seen = self.host(lambda asked: {"ok": True, "id": asked["routine_id"], "text": "Stopped."})
        text, failed = self.call(41, "routine", op="stop", id=" r3 ")
        self.assertFalse(failed, text)
        self.assertEqual(text, "Stopped routine r3.")
        self.assertEqual((seen[0]["routine"], seen[0]["routine_id"]), (None, "r3"))

    def test_without_an_answer_nothing_is_left_waiting(self):
        with mock.patch.object(bots_mcp, "ANSWER_SECONDS", 0.3):
            text, failed = self.call(41, "routine", op="pause", id="r1")
        self.assertTrue(failed)
        self.assertIn("did not answer", text)
        self.assertEqual(list((self.data / "requests").glob("*.json")), [], "the request would be applied later")

    def test_a_change_needs_its_parts(self):
        for arguments in ({"op": "add"}, {"op": "change", "id": "r1"}, {"op": "pause"}, {"op": "stop", "id": " "},
                          {"op": "sometimes"}):
            text, failed = self.call(41, "routine", **arguments)
            self.assertTrue(failed, f"{arguments}: {text}")
        self.assertFalse((self.data / "requests").exists(), "a refused call still asked the host half")


if __name__ == "__main__":
    unittest.main()
