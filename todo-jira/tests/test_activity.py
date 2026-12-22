"""The activity log as a file: writers in several processes, a crash in the middle of a write, a damaged file."""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

PLUGIN = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PLUGIN))
import activity
import backend

WRITER = """
import sys
sys.path.insert(0, sys.argv[1])
import activity
log = activity.Log(sys.argv[2])
for n in range(int(sys.argv[4])):
    log.append("TASK-15", "comment", f"{sys.argv[3]}-{n}", "agent", {"kind": "comment", "commentId": str(n)}, {"body": "x"})
"""


class LogTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.path = pathlib.Path(self.tmp.name) / "data" / "activity.json"
        self.log = activity.Log(self.path)

    def tearDown(self):
        self.tmp.cleanup()

    def test_writers_in_separate_processes_lose_no_entry(self):
        each, names = 25, ("a", "b", "c")
        writers = [subprocess.Popen([sys.executable, "-B", "-c", WRITER, str(PLUGIN), str(self.path), name, str(each)],
                                    stderr=subprocess.PIPE) for name in names]
        for writer in writers:
            _, err = writer.communicate(timeout=120)
            self.assertEqual(writer.returncode, 0, err.decode(errors="replace"))
        entries = self.log.entries()
        self.assertEqual(sorted(e["text"] for e in entries), sorted(f"{name}-{n}" for name in names for n in range(each)))
        self.assertEqual(len({e["id"] for e in entries}), each * len(names))
        # Each writer's own entries kept their order.
        for name in names:
            own = [e["text"] for e in reversed(entries) if e["text"].startswith(name)]
            self.assertEqual(own, [f"{name}-{n}" for n in range(each)])

    def test_crash_in_the_middle_of_a_write_keeps_the_log_as_it_was(self):
        first = self.log.append("TASK-15", "move", "To Do", "you", {"kind": "move", "statusId": "3", "status": "In Progress"}, {})
        with mock.patch.object(activity.os, "replace", side_effect=OSError("power cut")):
            with self.assertRaises(OSError):
                self.log.append("TASK-15", "comment", "never logged", "agent", {"kind": "comment", "commentId": "1"}, {})
        self.assertEqual([e["id"] for e in self.log.entries()], [first["id"]])
        # What the crash left behind (a half-written temporary file) does not stop the next writer.
        self.path.with_suffix(".tmp").write_text('{"version": 1, "entr', encoding="utf-8")
        second = self.log.append("TASK-15", "comment", "logged", "agent", {"kind": "comment", "commentId": "2"}, {})
        self.assertEqual([e["id"] for e in self.log.entries()], [second["id"], first["id"]])

    def test_damaged_file_is_kept_aside_not_overwritten(self):
        self.path.parent.mkdir(parents=True)
        self.path.write_text("not json at all", encoding="utf-8")
        entry = self.log.append("TASK-15", "comment", "after the damage", "you", {"kind": "comment", "commentId": "3"}, {})
        self.assertEqual([e["id"] for e in self.log.entries()], [entry["id"]])
        aside = [p for p in self.path.parent.iterdir() if p.name.startswith("activity.unreadable-")]
        self.assertEqual([p.read_text(encoding="utf-8") for p in aside], ["not json at all"])

    def test_log_keeps_the_newest_entries_only(self):
        with mock.patch.object(activity, "KEEP", 3):
            for n in range(5):
                self.log.append("TASK-15", "comment", str(n), "you", {"kind": "comment", "commentId": str(n)}, {})
        self.assertEqual([e["text"] for e in self.log.entries()], ["4", "3", "2"])

    def test_claim_is_exclusive_until_released_and_final_once_done(self):
        entry = self.log.append("TASK-15", "comment", "x", "agent", {"kind": "comment", "commentId": "9"}, {})
        self.log.claim(entry["id"])
        with self.assertRaisesRegex(activity.Refused, "right now"):
            self.log.claim(entry["id"])
        self.log.release(entry["id"])
        self.log.claim(entry["id"])
        self.log.done(entry["id"])
        with self.assertRaisesRegex(activity.Refused, "already taken back"):
            self.log.claim(entry["id"])
        stored = json.loads(self.path.read_text(encoding="utf-8"))["entries"][0]
        self.assertNotIn("undoing", stored)

    def test_entry_is_unconfirmed_until_jira_answers_and_comes_back_if_taken_out_meanwhile(self):
        entry = self.log.append("TASK-15", "comment", "x", "agent", {"kind": "comment"}, {"body": "abc"})
        other = self.log.append("OPS-3", "comment", "y", "agent", {"kind": "comment"}, {"body": "def"})
        self.assertEqual([e["id"] for e in self.log.unconfirmed("TASK-15", "comment")], [entry["id"]])
        self.assertEqual(self.log.unconfirmed("TASK-15", "move"), [])
        self.log.confirm(entry, {"kind": "comment", "commentId": "7"})
        self.assertEqual(self.log.unconfirmed("TASK-15", "comment"), [])
        stored = self.log.entries()[1]
        self.assertEqual((stored["undo"], stored["written"]), ({"kind": "comment", "commentId": "7"}, {"body": "abc"}))
        # Another process judged the write lost while its reply was still on the way.
        self.log.remove(other["id"])
        self.log.confirm(other, {"kind": "comment", "commentId": "8"})
        back = self.log.entries()[0]
        self.assertEqual((back["id"], back["undo"]["commentId"], "unconfirmed" in back), (other["id"], "8", False))

    def test_an_undo_that_died_half_way_can_start_again_later(self):
        entry = self.log.append("TASK-15", "comment", "x", "agent", {"kind": "comment", "commentId": "9"}, {})
        self.log.claim(entry["id"])
        with mock.patch.object(activity.time, "time", return_value=activity.time.time() + activity.CLAIM_S + 1):
            self.assertEqual(self.log.claim(entry["id"])["id"], entry["id"])


class DataDirTests(unittest.TestCase):
    def test_data_directory_is_the_one_tern_names_else_the_config_directory(self):
        with mock.patch.dict(os.environ, {"TERN_PLUGIN_DATA": "/x/data", "TERN_CONFIG_DIR": "/x/config"}):
            self.assertEqual(backend.data_dir(), pathlib.Path("/x/data"))
            del os.environ["TERN_PLUGIN_DATA"]
            self.assertEqual(backend.data_dir(), pathlib.Path("/x/config/plugin-data/todo-jira"))
