"""The MCP tools against the fake Jira: what reaches Jira, what lands in the log, and what Undo sends."""
import io
import json

import backend
import jira_mcp
from backend import UserError, adf_plain
from fake_jira import ME, ToolCase


class WriteTests(ToolCase):
    def test_comment_is_posted_once_and_undo_deletes_exactly_that_comment(self):
        theirs = self.jira.add_comment("TASK-15", "acct-dana", "Seen on three field units.")
        text = self.ok("jira_comment", key="task-15", text="Block-level resume works on the bench.")
        self.assertEqual(self.jira.writes, [("POST", "/issue/TASK-15/comment")])
        posted = self.card["comments"][-1]
        self.assertIn(f"https://example.atlassian.net/browse/TASK-15?focusedCommentId={posted['id']}", text)
        (entry,) = self.entries()
        self.assertEqual((entry["key"], entry["kind"], entry["by"], entry["text"]),
                         ("TASK-15", "comment", "agent", "Block-level resume works on the bench."))
        self.undo(entry)
        self.assertEqual(self.jira.writes, [("DELETE", f"/issue/TASK-15/comment/{posted['id']}")])
        self.assertEqual(self.card["comments"], [theirs])
        self.assertTrue(self.entries()[0]["undone_at"])

    def test_same_comment_again_posts_nothing_and_logs_nothing(self):
        self.ok("jira_comment", key="TASK-15", text="Bench test passed.")
        text = self.ok("jira_comment", key="TASK-15", text="Bench test passed.")
        self.assertIn("nothing was posted", text)
        self.assertEqual(self.jira.writes, [("POST", "/issue/TASK-15/comment")])
        self.assertEqual(len(self.entries()), 1)

    def test_undo_leaves_a_comment_alone_that_is_gone_or_not_the_accounts_own(self):
        self.ok("jira_comment", key="TASK-15", text="Bench test passed.")
        (entry,) = self.entries()
        self.card["comments"][0]["author"] = {"accountId": "acct-dana", "displayName": "Dana Example"}
        with self.assertRaisesRegex(UserError, "left alone"):
            self.undo(entry)
        self.assertEqual(self.jira.writes, [])
        self.card["comments"].clear()
        self.assertIn("already gone", self.undo(entry))
        self.assertEqual(self.jira.writes, [])
        self.assertTrue(self.entries()[0]["undone_at"])

    def test_transition_is_sent_once_and_undo_moves_back_through_an_offered_transition(self):
        self.assertEqual(self.ok("jira_transition", key="TASK-15", to="to do"), "Moved TASK-15 to To Do.")
        self.assertEqual(self.jira.writes, [("POST", "/issue/TASK-15/transitions")])
        self.assertEqual(self.card["status"], "1")
        (entry,) = self.entries()
        self.assertEqual((entry["kind"], entry["text"], entry["by"]), ("move", "To Do", "agent"))
        self.undo(entry)
        # From To Do the fake offers one transition, "Start" (id 4), and it leads back to In Progress.
        self.assertEqual([(m, r, b) for m, r, b in self.jira.calls if m != "GET"],
                         [("POST", "/issue/TASK-15/transitions", {"transition": {"id": "4"}})])
        self.assertEqual(self.card["status"], "3")

    def test_transition_by_its_own_name_and_an_unknown_one_lists_what_jira_offers(self):
        text = self.refused("jira_transition", key="TASK-15", to="Deployed")
        self.assertIn('no transition to "Deployed"', text)
        self.assertIn("Resolve → Resolved; Stop → To Do", text)
        self.assertEqual(self.jira.writes, [])
        self.ok("jira_transition", key="TASK-15", to="resolve")
        self.assertEqual(self.card["status"], "9")

    def test_undo_of_a_transition_says_so_when_none_leads_back_and_can_be_tried_again(self):
        self.ok("jira_transition", key="TASK-15", to="Resolved")
        (entry,) = self.entries()
        with self.assertRaisesRegex(UserError, 'Jira offers no transition back to "In Progress" for TASK-15 now'):
            self.undo(entry)
        self.assertEqual(self.jira.writes, [])
        self.assertEqual(self.card["status"], "9")
        self.assertNotIn("undone_at", self.entries()[0])
        # The workflow gains a way back: the same entry can still be taken back.
        self.jira.flow["9"] = [("11", "Reopen", "3")]
        self.undo(entry)
        self.assertEqual(self.card["status"], "3")

    def test_assign_to_a_person_by_name_nobody_and_me(self):
        self.assertEqual(self.ok("jira_assign", key="TASK-15", assignee="Dana Example"), "Assigned TASK-15 to Dana Example.")
        self.assertEqual(self.jira.writes, [("PUT", "/issue/TASK-15/assignee")])
        self.assertEqual(self.card["assignee"], "acct-dana")
        (entry,) = self.entries()
        self.assertEqual((entry["kind"], entry["text"], entry["by"]), ("assign", "Dana Example", "agent"))
        # The card left the scope with that write; the undo still brings it back.
        self.undo(entry)
        self.assertEqual(self.jira.writes, [("PUT", "/issue/TASK-15/assignee")])
        self.assertEqual(self.card["assignee"], ME)

        self.assertEqual(self.ok("jira_assign", key="TASK-15", assignee="nobody"), "TASK-15 is unassigned now.")
        self.assertIsNone(self.card["assignee"])
        self.undo(self.entries()[-1])
        self.assertEqual(self.card["assignee"], ME)

        self.jira.calls.clear()
        self.assertIn("already assigned", self.ok("jira_assign", key="TASK-15", assignee="me"))
        self.assertEqual(self.jira.writes, [])

    def test_assign_refuses_a_name_that_means_several_people_or_nobody(self):
        self.assertIn("Several people match", self.refused("jira_assign", key="TASK-15", assignee="Dan"))
        self.assertIn("No one", self.refused("jira_assign", key="TASK-15", assignee="Nobody Known"))
        self.assertEqual(self.jira.writes, [])
        self.assertEqual(self.card["assignee"], ME)

    def test_edit_is_one_write_and_undo_puts_every_old_value_back(self):
        text = self.ok("jira_edit", key="TASK-15", summary="  Resume the\n download ", priority="High",
                       labels=["ota", "ota", " wifi "], description="# Plan\n\n- resume by block")
        self.assertEqual(text, 'Changed TASK-15\'s summary "Resume the download", priority High, labels ota, wifi, description.')
        self.assertEqual(self.jira.writes, [("PUT", "/issue/TASK-15")])
        self.assertEqual((self.card["summary"], self.card["priority"], self.card["labels"]),
                         ("Resume the download", "2", ["ota", "wifi"]))
        self.assertEqual(adf_plain(self.card["description"]), "Plan\nresume by block")
        (entry,) = self.entries()
        self.assertEqual((entry["kind"], entry["by"]), ("edit", "agent"))
        self.undo(entry)
        self.assertEqual(self.jira.writes, [("PUT", "/issue/TASK-15")])
        self.assertEqual((self.card["summary"], self.card["priority"], self.card["labels"]),
                         ("Old title", "3", ["firmware"]))
        self.assertEqual(adf_plain(self.card["description"]), "Old description")

    def test_edit_changes_only_what_was_given_and_refuses_bad_input_before_asking_jira(self):
        self.ok("jira_edit", key="TASK-15", labels=[])
        self.assertEqual((self.card["labels"], self.card["summary"]), ([], "Old title"))
        self.assertEqual(self.entries()[0]["undo"], {"kind": "edit", "fields": {"labels": ["firmware"]}})
        self.jira.calls.clear()
        for arguments in ({}, {"summary": "  "}, {"summary": "x" * 256}, {"labels": ["two words"]}, {"labels": "ota"}):
            self.refused("jira_edit", key="TASK-15", **arguments)
        self.assertEqual(self.jira.calls, [])


class UndoOnceTests(ToolCase):
    def test_second_undo_of_an_entry_is_refused_and_sends_nothing(self):
        self.ok("jira_comment", key="TASK-15", text="Bench test passed.")
        self.ok("jira_transition", key="TASK-15", to="To Do")
        for entry in self.entries():
            self.undo(entry)
            with self.assertRaisesRegex(UserError, "already taken back"):
                self.undo(entry)
            self.assertEqual(self.jira.calls, [])
        self.assertEqual((self.card["comments"], self.card["status"]), ([], "3"))

    def test_an_undo_another_process_is_in_the_middle_of_is_refused(self):
        self.ok("jira_comment", key="TASK-15", text="Bench test passed.")
        (entry,) = self.entries()
        self.jira.log.claim(entry["id"])
        with self.assertRaisesRegex(UserError, "being taken back right now"):
            self.undo(entry)
        self.assertEqual(self.jira.calls, [])
        self.assertEqual(len(self.card["comments"]), 1)

    def test_unknown_entry_is_refused(self):
        with self.assertRaisesRegex(UserError, "No such write"):
            self.jira.undo("0000")
        self.assertEqual(self.jira.calls, [])


class ScopeTests(ToolCase):
    WRITES = (("jira_comment", {"text": "Bench test passed."}), ("jira_transition", {"to": "In Progress"}),
              ("jira_assign", {"assignee": "me"}), ("jira_edit", {"summary": "Mine now"}))

    def test_key_outside_the_scope_is_refused_before_any_write(self):
        before = json.dumps(self.jira.issues["OTHER-7"], sort_keys=True)
        for name, arguments in (("jira_issue", {}), *self.WRITES):
            text = self.refused(name, key="OTHER-7", **arguments)
            self.assertIn("OTHER-7 is not among the Jira issues assigned to this Jira account", text)
        self.assertEqual(self.jira.writes, [])
        self.assertEqual(json.dumps(self.jira.issues["OTHER-7"], sort_keys=True), before)
        self.assertFalse((self.data / "activity.json").exists())

    def test_unknown_and_malformed_keys_are_refused(self):
        self.assertIn("404", self.refused("jira_comment", key="NONE-1", text="Bench test passed."))
        self.assertIn("is not a Jira issue key", self.refused("jira_comment", key="../myself", text="Bench test passed."))
        self.assertEqual(self.jira.writes, [])

    def test_agent_writes_refuse_sends_nothing_and_says_what_it_would_have_done(self):
        (self.data / "config.json").write_text('{"agent_writes": "refuse"}', encoding="utf-8")
        said = [self.refused(name, key="TASK-15", **arguments) for name, arguments in self.WRITES]
        for text, would in zip(said, ("comment on TASK-15:\n\nBench test passed.", 'move TASK-15 to "In Progress"',
                                      "assign TASK-15 to me", 'edit TASK-15: summary → "Mine now"')):
            self.assertIn("The owner turned agent writes to Jira off", text)
            self.assertIn(would, text)
        self.assertEqual(self.jira.calls, [])
        self.assertFalse((self.data / "activity.json").exists())
        # Reading stays allowed.
        self.assertIn("TASK-15: Old title", self.ok("jira_issue", key="TASK-15"))

    def test_agent_writes_is_on_unless_the_setting_says_otherwise_and_a_typo_does_not_allow(self):
        self.assertTrue(backend.agent_writes())
        for value, allowed in (('"allow"', True), ('"refuse"', False), ('"refused"', False), ("false", False)):
            (self.data / "config.json").write_text('{"agent_writes": %s}' % value, encoding="utf-8")
            self.assertEqual(backend.agent_writes(), allowed, value)


class ServerTests(ToolCase):
    def serve(self, *messages):
        out = io.StringIO()
        jira_mcp.server.serve(io.StringIO("".join(json.dumps(m) + "\n" for m in messages)), out)
        return [json.loads(line) for line in out.getvalue().splitlines()]

    def test_server_lists_the_five_tools_and_answers_a_jira_issue_call(self):
        self.jira.add_comment("TASK-15", "acct-dana", "Seen on three field units.", "2026-12-01T09:00:00.000+0000")
        hello, listing, answer = self.serve(
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "jira_issue", "arguments": {"key": "TASK-15"}}})
        self.assertEqual(hello["result"]["serverInfo"]["name"], "jira")
        self.assertIn("Nothing deletes or archives an issue", hello["result"]["instructions"])
        tools = {tool["name"]: tool["inputSchema"] for tool in listing["result"]["tools"]}
        self.assertEqual(sorted(tools), ["jira_assign", "jira_comment", "jira_edit", "jira_issue", "jira_transition"])
        self.assertEqual(tools["jira_comment"]["required"], ["key", "text"])
        self.assertEqual(sorted(tools["jira_edit"]["properties"]), ["description", "key", "labels", "priority", "summary"])
        self.assertFalse(answer["result"]["isError"])
        self.assertEqual(answer["result"]["content"][0]["text"], "\n\n".join([
            "TASK-15: Old title\n"
            "Status: In Progress · Type: Task · Priority: Medium · Assignee: Sam Owner\n"
            "Labels: firmware\n"
            "Link: https://example.atlassian.net/browse/TASK-15\n"
            "Transitions: Resolve → Resolved; Stop → To Do",
            "Description:\nOld description",
            "Comment by Dana Example, 2026-12-01:\nSeen on three field units.",
        ]))
        self.assertEqual(self.jira.writes, [])
