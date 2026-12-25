from datetime import datetime, timedelta, timezone
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from urllib.error import HTTPError, URLError

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import backend
import vault
from backend import Jira, NoReply, UserError, adf_markdown, adf_plain, md_to_adf
from brief import issue_brief
import fake_jira
from fake_jira import DataDirCase, IssueServer


class JiraWriteTests(DataDirCase):
    """The board's write-back (Changes, Fill): stale values are not written, each write is logged with its undo."""
    issue = {"id": "10015", "key": "TASK-15"}

    def setUp(self):
        super().setUp()
        self.jira = IssueServer(self.data)
        self.card = self.jira.issues["TASK-15"]

    def test_stale_title_and_reassigned_issue_are_not_written(self):
        change = dict(self.issue, field="title", before="Old title", value="Board title")
        self.card["summary"] = "Someone else's edit"
        with self.assertRaisesRegex(UserError, "changed in Jira"):
            self.jira.change(change)
        self.card.update(summary="Old title", assignee="acct-dana")
        with self.assertRaisesRegex(UserError, "no longer assigned to this Jira account"):
            self.jira.change(change)
        self.assertEqual(self.jira.writes, [])
        self.assertFalse((self.data / "activity.json").exists())

    def test_title_and_available_transition_are_applied_to_the_exact_issue(self):
        self.assertEqual(self.jira.change(dict(self.issue, field="title", before="Old title", value="New title"))["title"], "New title")
        with self.assertRaisesRegex(UserError, "no longer available"):
            self.jira.change(dict(self.issue, field="status", before="3", value="8", lane="Todo"))
        self.assertEqual(self.jira.change(dict(self.issue, field="status", before="3", value="8", lane="Done"))["status"], "9")
        self.assertEqual(self.jira.writes, [("PUT", "/issue/TASK-15"), ("POST", "/issue/TASK-15/transitions")])

    def test_identical_reviewed_memory_is_not_posted_twice(self):
        payload = dict(self.issue, text="Power-loss scenario verified.")
        first, again = self.jira.comment(payload), self.jira.comment(payload)
        self.assertEqual((first["posted"], again["posted"], again["id"]), (True, False, first["id"]))
        self.assertEqual([adf_plain(c["body"]) for c in self.card["comments"]], [payload["text"]])
        self.assertEqual(len(self.entries()), 1)

    def test_board_writes_are_logged_as_yours_and_undo_puts_the_old_values_back(self):
        self.jira.change(dict(self.issue, field="title", before="Old title", value="New title"))
        self.jira.change(dict(self.issue, field="due", before="", value="2026-12-31"))
        self.jira.change(dict(self.issue, field="status", before="3", value="5", lane="Todo"))
        title, due, moved = self.entries()
        self.assertEqual([(e["by"], e["kind"]) for e in (title, due, moved)], [("you", "edit"), ("you", "edit"), ("you", "move")])
        for entry in (moved, due, title):
            self.jira.undo(entry["id"])
        self.assertEqual((self.card["summary"], self.card["duedate"], self.card["status"]), ("Old title", None, "3"))

    def test_only_a_comment_route_may_be_deleted(self):
        for route in ("/issue/TASK-15", "/issue/TASK-15/comment", "/project/TASK"):
            with self.assertRaisesRegex(UserError, "Nothing in Jira is deleted"):
                self.jira.api(route, method="DELETE")
        self.assertEqual(self.jira.calls, [])


class BoardTests(DataDirCase):
    """The pane's board: where the account's issues sit on the project's Jira Software board, and its own moves."""

    def setUp(self):
        super().setUp()
        self.jira = IssueServer(self.data)
        self.jira.issues.update({
            "TASK-16": dict(self.jira.issues["TASK-15"], id="10016", summary="Next up", status="1", comments=[]),
            "TASK-17": dict(self.jira.issues["TASK-15"], id="10017", summary="Later", status="1", comments=[]),
            "TASK-18": dict(self.jira.issues["TASK-15"], id="10018", summary="Shipped", status="9", comments=[],
                            resolved="2026-12-18T15:00:00.000+0000"),
            "TASK-19": dict(self.jira.issues["TASK-15"], id="10019", summary="Shipped long ago", status="9", comments=[],
                            resolved="2026-11-02T15:00:00.000+0000", updated="2026-11-02T15:00:00.000+0000"),
            "TASK-20": dict(self.jira.issues["TASK-15"], id="10020", summary="A colleague's", status="3", comments=[],
                            assignee="acct-dana"),
            "OTHER-8": dict(self.jira.issues["OTHER-7"], id="10008", summary="Mine elsewhere", assignee=fake_jira.ME),
        })
        self.jira.software[0]["sprints"][31]["keys"] = ["TASK-16", "TASK-15", "TASK-18", "TASK-20"]
        self.today = mock.patch.object(backend, "now", lambda: datetime(2026, 12, 22, 12, tzinfo=timezone.utc))
        self.today.start()

    def tearDown(self):
        self.today.stop()
        super().tearDown()

    def board(self, project=None):
        return self.jira.board(self.jira.overview(), project)

    def test_scrum_board_shows_the_running_sprint_in_the_boards_columns_and_the_backlog_apart(self):
        view = self.board()
        self.assertEqual((view["project"], view["agile"], view["board"]), ("TASK", True, {"id": 7, "name": "TASK board", "type": "scrum"}))
        self.assertEqual(view["projects"], [{"key": "OTHER", "name": "Other Things"}, {"key": "TASK", "name": "Task Tracker"}])
        self.assertEqual(view["columns"], [{"name": "To Do", "statuses": ["1"]}, {"name": "Doing", "statuses": ["3"]},
                                           {"name": "Done", "statuses": ["9"]}])
        self.assertEqual(view["sprints"], [{"id": 31, "name": "Sprint 12", "start": "2026-12-14", "end": "2026-12-28"}])
        # The sprint's order, without the colleague's issue; what is in no sprint and not done is the backlog.
        self.assertEqual((view["keys"], view["backlog"]), (["TASK-16", "TASK-15", "TASK-18"], ["TASK-17"]))
        self.assertEqual(self.jira.writes, [])

    def test_a_board_without_sprints_shows_what_is_not_done_and_what_was_done_lately(self):
        self.jira.software[0].update(type="kanban", sprints=None)
        view = self.board()
        self.assertEqual((view["sprints"], view["backlog"]), ([], []))
        self.assertEqual(view["keys"], ["TASK-15", "TASK-16", "TASK-17", "TASK-18"])
        # A team-managed board is neither scrum nor kanban: Jira answers 400 for its sprints.
        self.jira.software[0]["type"] = "simple"
        self.assertEqual(self.board()["keys"], ["TASK-15", "TASK-16", "TASK-17", "TASK-18"])

    def test_without_jira_software_or_a_board_the_issues_are_shown_by_status(self):
        view = self.board("OTHER")
        self.assertEqual((view["project"], view["agile"], view["board"], view["keys"]), ("OTHER", True, None, ["OTHER-8"]))
        self.jira.software = None
        view = self.board()
        self.assertEqual((view["agile"], view["board"], view["backlog"]), (False, None, []))
        # One column per status name, in Jira's order by category; what was done over two weeks ago is left out.
        self.assertEqual(view["columns"], [{"name": "To Do", "statuses": ["1"]}, {"name": "In Progress", "statuses": ["3"]},
                                           {"name": "Resolved", "statuses": ["9"]}])
        self.assertEqual(view["keys"], ["TASK-15", "TASK-16", "TASK-17", "TASK-18"])

    def test_the_project_is_the_one_asked_for_else_the_configured_one_else_the_busiest(self):
        self.assertEqual(self.board("OTHER")["project"], "OTHER")
        self.assertEqual(self.board("NOPE")["project"], "TASK")
        (self.data / "config.json").write_text(json.dumps({"project": "OTHER"}), encoding="utf-8")
        self.assertEqual(self.board()["project"], "OTHER")

    def test_the_configured_board_of_a_project_wins_over_its_first_scrum_board(self):
        self.jira.software.append(dict(id=9, name="Releases", type="kanban", project="TASK", sprints=None,
                                       columns=[("Waiting", ["1", "3"]), ("Out", ["9"])]))
        self.assertEqual(self.board()["board"]["id"], 7)
        (self.data / "config.json").write_text(json.dumps({"boards": {"TASK": 9}}), encoding="utf-8")
        view = self.board()
        self.assertEqual((view["board"]["name"], [c["name"] for c in view["columns"]]), ("Releases", ["Waiting", "Out"]))

    def test_the_pane_reads_the_board_and_every_card_in_one_operation(self):
        os.environ["TERN_HAFIZA_DIR"] = str(self.data / "vault")
        self.addCleanup(os.environ.pop, "TERN_HAFIZA_DIR")
        self.jira.add_comment("TASK-15", "acct-dana", "Looks right.")
        with mock.patch.object(backend, "Jira", lambda by="you": self.jira):
            reply = backend.dispatch({"op": "board"})
        self.assertEqual((reply["site"], reply["me"], reply["board"]["project"]), ("https://example.atlassian.net", "Sam Owner", "TASK"))
        card = next(issue for issue in reply["issues"] if issue["key"] == "TASK-15")
        self.assertEqual({name: card[name] for name in ("title", "type", "priority", "labels", "project", "status_name", "category",
                                                         "reporter", "assignee", "parent")},
                         dict(title="Old title", type="Task", priority="Medium", labels=["firmware"], project="TASK",
                              status_name="In Progress", category="indeterminate", reporter="Dana Example",
                              assignee="Sam Owner", parent=None))
        self.assertEqual([(c["author"], c["mine"], c["text"]) for c in card["comments"]], [("Dana Example", False, "Looks right.")])
        self.assertTrue(card["note"].endswith("TASK-15.md"))
        self.assertNotIn("TASK-20", [issue["key"] for issue in reply["issues"]])
        self.assertEqual(self.jira.writes, [])

    def test_a_card_dropped_on_a_column_moves_through_a_transition_into_it_and_can_be_undone(self):
        with mock.patch.object(backend, "Jira", lambda by="you": self.jira):
            self.assertEqual(backend.dispatch({"op": "offered", "key": "TASK-15"}),
                             [{"id": "8", "name": "Resolve", "to": "Resolved", "status": "9", "category": "done"},
                              {"id": "5", "name": "Stop", "to": "To Do", "status": "1", "category": "new"}])
            moved = backend.dispatch({"op": "move", "key": "TASK-15", "id": "10015", "statuses": ["9"], "to": "Done"})
            self.assertEqual(moved, {"to": "Resolved", "status": "9", "category": "done", "written": True})
            # Already in the column: nothing is sent and nothing is logged.
            again = backend.dispatch({"op": "move", "key": "TASK-15", "statuses": ["9"], "to": "Done"})
            self.assertEqual(again, {"to": "Resolved", "status": "9", "category": "done", "written": False})
            with self.assertRaisesRegex(UserError, r'no transition to "Doing" for TASK-15 now\. It offers: none\.'):
                backend.dispatch({"op": "move", "key": "TASK-15", "statuses": ["3"], "to": "Doing"})
            with self.assertRaisesRegex(UserError, "names no status and no column"):
                backend.dispatch({"op": "move", "key": "TASK-15"})
            with self.assertRaisesRegex(UserError, "not among the Jira issues assigned"):
                backend.dispatch({"op": "move", "key": "TASK-20", "statuses": ["9"]})
        self.assertEqual(self.jira.writes, [("POST", "/issue/TASK-15/transitions")])
        (entry,) = self.entries()
        self.assertEqual((entry["by"], entry["kind"], entry["text"]), ("you", "move", "Resolved"))
        self.jira.flow["9"] = [("6", "Reopen", "3")]
        self.assertEqual(self.jira.undo(entry["id"]), 'Moved TASK-15 back to "In Progress".')


class DemoTests(DataDirCase):
    """The made-up Jira of the headless scenarios runs the real backend and remembers what it was told."""

    def run_demo(self, request):
        out = subprocess.run([sys.executable, "-B", str(pathlib.Path(__file__).with_name("demo_backend.py"))],
                             input=json.dumps(request), capture_output=True, encoding="utf-8", timeout=60,
                             env=dict(os.environ, TERN_PLUGIN_DATA=str(self.data), PYTHONIOENCODING="utf-8"))
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)

    def test_a_move_is_still_there_at_the_next_read_and_notes_stay_out_of_any_real_vault(self):
        board = self.run_demo({"op": "board"})["data"]
        self.assertEqual((board["board"]["project"], len(board["board"]["columns"]), len(board["board"]["backlog"])), ("DEMO", 4, 3))
        self.assertTrue(all(issue["note"].startswith(str(self.data / "vault")) for issue in board["issues"]))
        self.assertTrue(self.run_demo({"op": "move", "key": "DEMO-137", "statuses": ["3"], "to": "In Progress"})["data"]["written"])
        again = self.run_demo({"op": "board"})["data"]
        self.assertEqual(next(i for i in again["issues"] if i["key"] == "DEMO-137")["status_name"], "In Progress")
        self.assertIn("error", self.run_demo({"op": "move", "key": "DEMO-137", "to": "Done"}))
        self.assertEqual([row["key"] for row in self.run_demo({"op": "activity"})["data"]], ["DEMO-137"])


class ActivityViewTests(DataDirCase):
    def test_a_write_without_an_answer_counts_as_being_sent_for_a_minute_then_as_unconfirmed(self):
        jira = IssueServer(self.data)
        jira.fail = "lost"
        with self.assertRaises(NoReply):
            jira.move({"key": "TASK-15"}, "resolved")
        (row,) = backend.dispatch({"op": "activity"})
        self.assertEqual((row["unconfirmed"], row["sending"]), (True, True))
        later = backend.now() + timedelta(minutes=2)
        with mock.patch.object(backend, "now", lambda: later):
            (row,) = backend.dispatch({"op": "activity"})
        self.assertEqual((row["unconfirmed"], row["sending"]), (True, False))

    def test_pane_sees_newest_first_who_wrote_and_what_undo_would_do(self):
        jira = IssueServer(self.data, by="agent")
        jira.comment({"key": "TASK-15", "text": "Bench test passed."})
        jira.move({"key": "TASK-15"}, "resolved")
        jira.by = "you"
        jira.undo(self.entries()[0]["id"])
        moved, comment = backend.dispatch({"op": "activity"})
        self.assertEqual((moved["key"], moved["kind"], moved["text"], moved["by"], moved["undone"]), ("TASK-15", "move", "Resolved", "agent", ""))
        self.assertIn('back to "In Progress"', moved["back"])
        self.assertEqual((comment["kind"], comment["text"], comment["back"]), ("comment", "Bench test passed.", ""))
        self.assertRegex(comment["undone"], r"^\d{4}-\d\d-\d\d \d\d:\d\d$")


class CredentialTests(DataDirCase):
    """The real client against a transport that never leaves the process: the token stays out of every message."""
    TOKEN = "made-up-token-0123456789"
    EMAIL = "sam.owner@example.com"

    def client(self, respond):
        account = self.data / "account.txt"
        account.write_text(f"{self.EMAIL}\n{self.TOKEN}\n", encoding="utf-8")
        env = {"TERN_JIRA_URL": "https://example.atlassian.net", "TERN_JIRA_CREDENTIAL_FILE": str(account)}
        with mock.patch.dict(os.environ, env):
            jira = Jira()
        sent = []

        class Transport:
            def open(self, request, timeout):
                sent.append(request)
                return respond(request)
        jira.opener = Transport()
        return jira, sent

    def test_token_is_sent_to_jira_only_and_never_shows_in_an_error(self):
        def refused(request):
            raise HTTPError(request.full_url, 401, "Unauthorized", {}, io.BytesIO(
                b'{"errorMessages": ["Client must be authenticated to access this resource."]}'))

        def unreachable(request):
            raise URLError("connection refused")

        for failure in (refused, unreachable):
            jira, sent = self.client(failure)
            with self.assertRaises(UserError) as caught:
                jira.comment({"key": "TASK-15", "text": "Bench test passed."})
            self.assertTrue(sent[0].get_header("Authorization").startswith("Basic "))
            self.assertTrue(sent[0].full_url.startswith("https://example.atlassian.net/rest/api/3/"))
            for secret in (self.TOKEN, self.EMAIL, sent[0].get_header("Authorization")):
                self.assertNotIn(secret, str(caught.exception))

    def test_write_and_undo_through_the_real_client_leave_no_credential_in_the_log(self):
        server = IssueServer(self.data / "unused")

        def respond(request):
            route = request.full_url.removeprefix("https://example.atlassian.net/rest/api/3")
            reply = server.request(route, request.get_method(), json.loads(request.data) if request.data else None)
            return io.BytesIO(json.dumps(reply).encode() if reply is not None else b"")

        jira, sent = self.client(respond)
        added = jira.comment({"key": "TASK-15", "text": "Bench test passed."})
        self.assertEqual([c["id"] for c in server.issues["TASK-15"]["comments"]], [added["id"]])
        (entry,) = self.entries()
        jira.undo(entry["id"])
        self.assertEqual(server.writes, [("POST", "/issue/TASK-15/comment"), ("DELETE", f"/issue/TASK-15/comment/{added['id']}")])
        log = (self.data / "activity.json").read_text(encoding="utf-8")
        self.assertIn("Bench test passed.", log)
        for secret in (self.TOKEN, self.EMAIL, sent[0].get_header("Authorization").split()[1]):
            self.assertNotIn(secret, log)

    def test_address_comes_from_the_plugin_config_and_must_be_an_atlassian_site(self):
        account = self.data / "account.txt"
        account.write_text(f"{self.EMAIL}\n{self.TOKEN}\n", encoding="utf-8")
        with mock.patch.dict(os.environ, {"TERN_JIRA_CREDENTIAL_FILE": str(account)}):
            os.environ.pop("TERN_JIRA_URL", None)
            (self.data / "config.json").write_text('{"jira_url": "https://example.atlassian.net"}', encoding="utf-8")
            self.assertEqual(Jira().root, "https://example.atlassian.net/rest/api/3")
            # The settings file wins over the environment.
            os.environ["TERN_JIRA_URL"] = "https://elsewhere.atlassian.net"
            self.assertEqual(Jira().root, "https://example.atlassian.net/rest/api/3")
            (self.data / "config.json").write_text("{}", encoding="utf-8")
            self.assertEqual(Jira().root, "https://elsewhere.atlassian.net/rest/api/3")
            del os.environ["TERN_JIRA_URL"]
            (self.data / "config.json").write_text('{"jira_url": "https://example.atlassian.net.evil.test"}', encoding="utf-8")
            with self.assertRaisesRegex(UserError, "atlassian.net"):
                Jira()


class BriefTests(DataDirCase):
    def test_brief_holds_the_card_and_its_latest_comments_and_no_credential(self):
        jira = IssueServer(self.data)
        jira.auth = "Basic made-up-credential"
        for n in range(1, 11):
            jira.add_comment("TASK-15", "acct-dana", f"Field note {n}", f"2026-12-{n:02d}T08:30:00.000+0000")
        with mock.patch.object(backend, "Jira", lambda: jira):
            reply = backend.dispatch({"op": "brief", "key": "TASK-15", "folder": "C:/work/firmware"})
        text = reply["brief"]
        self.assertEqual((reply["key"], reply["title"]), ("TASK-15", "Old title"))
        for part in ("TASK-15", "Old title", "In Progress", "Old description", "Work in this folder: C:/work/firmware",
                     "(the latest 8 of 10)", "### Dana Example, 2026-12-10 08:30\nField note 10", "Field note 3"):
            self.assertIn(part, text)
        self.assertNotIn("Field note 2", text)
        self.assertNotIn("made-up-credential", text)
        self.assertNotIn("Authorization", text)
        self.assertEqual(jira.writes, [])

    def test_brief_names_the_github_project_and_what_the_owner_asks(self):
        clone = self.data / "thermostat"
        for args in (["init", "-q", str(clone)], ["-C", str(clone), "remote", "add", "origin", "git@github.com:acme/thermostat.git"]):
            subprocess.run(["git", *args], check=True)
        (clone / "src").mkdir()
        with mock.patch.object(backend, "Jira", lambda: IssueServer(self.data)):
            text = backend.dispatch({"op": "brief", "key": "TASK-15", "folder": str(clone / "src"), "note": " Only find the cause. "})["brief"]
        self.assertIn("the GitHub project acme/thermostat (https://github.com/acme/thermostat)", text)
        self.assertIn("## What the owner asks\nOnly find the cause.\n", text)
        self.assertLess(text.index("Only find the cause."), text.index("## Description"))

    def test_brief_is_refused_for_a_card_of_someone_else(self):
        jira = IssueServer(self.data)
        with mock.patch.object(backend, "Jira", lambda: jira), self.assertRaisesRegex(UserError, "not among the Jira issues assigned"):
            backend.dispatch({"op": "brief", "key": "OTHER-7", "folder": ""})

    def test_brief_tells_the_agent_not_to_write_while_agent_writes_are_off(self):
        issue = dict(key="TASK-15", summary="Old title", url="https://example.atlassian.net/browse/TASK-15", status="To Do",
                     issueType="Task", priority="", description="", comments=[])
        self.assertIn("jira_comment", issue_brief(issue, "", True))
        off = issue_brief(issue, "", False)
        self.assertIn("You cannot write to Jira from here", off)
        self.assertNotIn("jira_comment", off)
        self.assertIn("(no description)", off)


class AdfTests(unittest.TestCase):
    def test_comment_structure_survives_as_markdown(self):
        text = lambda t, *marks: {"type": "text", "text": t, "marks": list(marks)}
        doc = {"type": "doc", "version": 1, "content": [
            {"type": "heading", "attrs": {"level": 3, "localId": "h"}, "content": [text("Root cause")]},
            {"type": "bulletList", "content": [
                {"type": "listItem", "content": [{"type": "paragraph", "content": [text("ST-LINK", {"type": "strong"}), text(" gets stuck")]}]},
                {"type": "listItem", "content": [{"type": "paragraph", "content": [
                    text("report", {"type": "link", "attrs": {"href": "https://example.com/r"}})]}]},
            ]},
            {"type": "table", "content": [
                {"type": "tableRow", "content": [{"type": "tableHeader", "content": [{"type": "paragraph", "content": [text("Code")]}]},
                                                 {"type": "tableHeader", "content": [{"type": "paragraph", "content": [text("Meaning")]}]}]},
                {"type": "tableRow", "content": [{"type": "tableCell", "content": [{"type": "paragraph", "content": [text("STM-C01")]}]},
                                                 {"type": "tableCell", "content": [{"type": "paragraph", "content": [text("a|b")]}]}]},
            ]},
            {"type": "mediaSingle", "content": [{"type": "media", "attrs": {"id": "x"}}]},
        ]}
        self.assertEqual(adf_markdown(doc), "\n\n".join([
            "### Root cause",
            "- **ST-LINK** gets stuck\n- [report](https://example.com/r)",
            "| Code | Meaning |\n| --- | --- |\n| STM-C01 | a\\|b |",
            "*[attachment]*",
        ]))
        self.assertEqual(adf_plain(doc).splitlines()[0], "Root cause")


class VaultTests(unittest.TestCase):
    issue = dict(key="TASK-15", id="10015", title="Recovery", status_name="Active", lane="Doing",
                 url="https://x.atlassian.net/browse/TASK-15", updated="2026-11-18 10:00",
                 comments=[dict(id="7", mine=True, created="2026-11-10 09:00", text="### First report\n\ndetails",
                                url="https://x.atlassian.net/browse/TASK-15?focusedCommentId=7"),
                           dict(id="8", mine=False, created="2026-11-11 09:00", text="someone else's", url="u")])

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        os.environ["TERN_HAFIZA_DIR"] = self.dir.name

    def tearDown(self):
        del os.environ["TERN_HAFIZA_DIR"]
        self.dir.cleanup()

    def test_user_sections_survive_and_jira_owned_parts_follow_jira(self):
        vault.sync([dict(self.issue)])
        path = vault.note_path("TASK-15")
        text = path.read_text(encoding="utf-8")
        self.assertIn("[7](https://x.atlassian.net/browse/TASK-15?focusedCommentId=7) · First report", text)
        self.assertNotIn("someone else's", text)
        edited = text.replace("## Log\n", "## Log\n\n- 2026-11-12 · hand-written line\n")
        edited = edited.replace("---\n", "---\nowner: emir\n", 1).replace("title: Recovery", "title: old")
        path.write_text(edited, encoding="utf-8")
        moved = dict(self.issue, title="Recovery test", comments=[])
        drafts, written = vault.sync([moved])
        after = path.read_text(encoding="utf-8")
        self.assertEqual((drafts, written), ([], [path]))
        self.assertIn("- 2026-11-12 · hand-written line", after)
        self.assertIn("owner: emir", after)
        self.assertIn("title: Recovery test", after)
        self.assertNotIn("title: old", after)
        self.assertNotIn("First report", after)
        self.assertEqual(vault.sync([moved])[1], [])

    def test_draft_is_offered_once_filled_and_cleared_only_if_unchanged(self):
        vault.sync([dict(self.issue)])
        path = vault.note_path("TASK-15")
        draft = "Recovery scenario passed.\n\n- power loss tried"
        text = path.read_text(encoding="utf-8")
        path.write_text(text.replace("## Jira draft\n", f"## Jira draft\n\n{draft}\n"), encoding="utf-8")
        drafts, _ = vault.sync([dict(self.issue)])
        self.assertEqual([d["text"] for d in drafts], [draft])
        vault.clear_draft("TASK-15", "other text")
        self.assertEqual(len(vault.sync([dict(self.issue)])[0]), 1)
        vault.clear_draft("TASK-15", draft)
        self.assertEqual(vault.sync([dict(self.issue)])[0], [])

    def test_markdown_draft_compares_equal_after_jira_adds_attrs(self):
        adf = md_to_adf("**Result** passed\nsecond line\n\n- a\n- b\n\n```c\nx = 1;\n```")
        self.assertEqual([b["type"] for b in adf["content"]], ["paragraph", "bulletList", "codeBlock"])
        stored = json.loads(json.dumps(adf))
        for block in stored["content"]:
            block["attrs"] = dict(block.get("attrs") or {}, localId="z")
        self.assertEqual(adf_plain(stored), adf_plain(adf))
