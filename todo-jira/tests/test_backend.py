import io
import json
import os
import pathlib
import sys
import tempfile
import unittest
from unittest import mock
from urllib.error import HTTPError, URLError

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import backend
import vault
from backend import Jira, UserError, adf_markdown, adf_plain, md_to_adf
from brief import issue_brief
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


class ActivityViewTests(DataDirCase):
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
