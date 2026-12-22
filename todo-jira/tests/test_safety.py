"""Undo never overwrites what changed in Jira since the write, and a write whose reply is lost stays in the log."""
import json
from unittest import mock

import backend
from backend import UserError, md_to_adf
from fake_jira import ME, ToolCase

CHANGED = "TASK-15 was changed in Jira since this write; change it there."


class UndoAfterLaterChangeTests(ToolCase):
    def left_alone(self, entry, message):
        """The undo is refused with `message`, sends no write, and the entry can still be undone later."""
        with self.assertRaises(UserError) as caught:
            self.undo(entry)
        self.assertEqual(str(caught.exception), message)
        self.assertEqual(self.jira.writes, [])
        stored = next(e for e in self.entries() if e["id"] == entry["id"])
        self.assertNotIn("undone_at", stored)
        self.assertNotIn("undoing", stored)

    def test_move_is_not_taken_back_once_the_issue_moved_on_or_left_the_account(self):
        self.ok("jira_transition", key="TASK-15", to="To Do")
        (entry,) = self.entries()
        self.assertEqual(entry["written"], {"statusId": "1"})
        self.card["status"] = "9"   # someone resolved it meanwhile
        self.left_alone(entry, CHANGED)
        self.assertEqual(self.card["status"], "9")
        self.card.update(status="1", assignee="acct-dana")
        self.left_alone(entry, "TASK-15 is no longer assigned to this Jira account; change it in Jira.")
        self.assertEqual(self.card["status"], "1")
        # As the write left it, and ours again: now it goes back.
        self.card["assignee"] = ME
        self.undo(entry)
        self.assertEqual(self.card["status"], "3")

    def test_edit_is_not_taken_back_over_a_later_edit_of_any_of_its_fields(self):
        self.ok("jira_edit", key="TASK-15", summary="Resume the download", labels=["ota"])
        (entry,) = self.entries()
        self.card["labels"] = ["ota", "customer"]   # someone added a label meanwhile
        self.left_alone(entry, CHANGED)
        self.assertEqual((self.card["summary"], self.card["labels"]), ("Resume the download", ["ota", "customer"]))
        self.card.update(labels=["ota"], assignee="acct-dana")
        self.left_alone(entry, "TASK-15 is no longer assigned to this Jira account; change it in Jira.")
        self.assertEqual(self.card["summary"], "Resume the download")

    def test_assignment_goes_back_out_of_scope_but_not_over_a_later_assignment(self):
        self.ok("jira_assign", key="TASK-15", assignee="Dana Example")
        (entry,) = self.entries()
        self.assertEqual(entry["written"], {"accountId": "acct-dana"})
        self.card["assignee"] = "acct-dan"   # Dana handed it on
        self.left_alone(entry, CHANGED)
        self.assertEqual(self.card["assignee"], "acct-dan")
        self.card["assignee"] = "acct-dana"
        self.undo(entry)
        self.assertEqual(self.card["assignee"], ME)

    def test_comment_edited_since_it_was_posted_is_not_deleted(self):
        self.ok("jira_comment", key="TASK-15", text="Bench test passed.")
        (entry,) = self.entries()
        self.card["comments"][0]["body"] = md_to_adf("Bench test passed. Field test still open.")
        self.left_alone(entry, "The comment on TASK-15 was edited in Jira since it was posted; delete it there.")
        self.assertEqual(len(self.card["comments"]), 1)

    def test_board_write_back_is_guarded_the_same_way(self):
        change = {"id": "10015", "key": "TASK-15", "field": "title", "before": "Old title", "value": "New title"}
        self.jira.change(change)
        (entry,) = self.entries()
        self.card["summary"] = "Renamed in Jira"
        self.left_alone(entry, CHANGED)
        self.assertEqual(self.card["summary"], "Renamed in Jira")


class OlderEntryTests(ToolCase):
    """Entries logged before writes recorded their values (and those carried over from another tool)."""

    def older(self, kind, text, undo):
        entry = {"id": f"old-{kind}", "at": "2026-11-30T08:00:00.000Z", "key": "TASK-15", "kind": kind, "text": text,
                 "by": "agent", "undo": undo}
        path = self.data / "activity.json"
        entries = self.entries() if path.exists() else []
        path.write_text(json.dumps({"version": 1, "entries": [*entries, entry]}), encoding="utf-8")
        return entry

    def test_a_move_an_assignment_and_an_edit_without_recorded_values_are_refused(self):
        self.card.update(status="9", summary="Newer title")
        older = [self.older("move", "Resolved", {"kind": "move", "statusId": "3", "status": "In Progress"}),
                 self.older("assign", "Sam Owner", {"kind": "assign", "accountId": "acct-dana", "name": "Dana Example"}),
                 self.older("edit", "summary", {"kind": "edit", "fields": {"summary": "Old title"}})]
        for entry in older:
            with self.assertRaisesRegex(UserError, "cannot be verified that nothing changed since"):
                self.undo(entry)
            self.assertEqual(self.jira.calls, [])
        self.assertEqual((self.card["status"], self.card["assignee"], self.card["summary"]), ("9", ME, "Newer title"))
        # The pane does not offer Undo for them.
        self.assertEqual([row["back"] for row in backend.dispatch({"op": "activity"})], ["", "", ""])

    def test_a_comment_without_a_recorded_body_is_still_deleted_while_it_is_the_accounts_own(self):
        mine = self.jira.add_comment("TASK-15", ME, "Posted before the change.")
        theirs = self.jira.add_comment("TASK-15", "acct-dana", "Seen on three field units.")
        entry = self.older("comment", "Posted before the change.", {"kind": "comment", "commentId": mine["id"]})
        self.assertIn("Deletes the comment", backend.dispatch({"op": "activity"})[0]["back"])
        self.undo(entry)
        self.assertEqual(self.jira.writes, [("DELETE", f"/issue/TASK-15/comment/{mine['id']}")])
        self.assertEqual(self.card["comments"], [theirs])


class LostReplyTests(ToolCase):
    def unanswered(self, name, **arguments):
        """A call whose write Jira never answers; returns the entry it left in the log."""
        self.assertIn("No reply from Jira", self.refused(name, key="TASK-15", **arguments))
        (entry,) = self.entries()
        self.assertTrue(entry["unconfirmed"])
        (row,) = backend.dispatch({"op": "activity"})
        self.assertTrue(row["unconfirmed"])
        self.assertIn("Jira never answered this write", row["back"])
        self.jira.calls.clear()
        return entry

    def test_edit_that_arrived_is_not_sent_again_and_keeps_the_true_old_values(self):
        self.jira.fail = "lost"
        entry = self.unanswered("jira_edit", summary="Resume the download", labels=["ota"])
        self.assertEqual(entry["undo"], {"kind": "edit", "fields": {"summary": "Old title", "labels": ["firmware"]}})
        self.assertEqual(self.card["summary"], "Resume the download")
        # The agent tries again: the first attempt is found in Jira and nothing is sent twice.
        self.assertIn("nothing was sent again", self.ok("jira_edit", key="TASK-15", summary="Resume the download", labels=["ota"]))
        self.assertEqual(self.jira.writes, [])
        (settled,) = self.entries()
        self.assertNotIn("unconfirmed", settled)
        self.assertEqual((settled["id"], settled["undo"]), (entry["id"], entry["undo"]))
        self.undo(settled)
        self.assertEqual((self.card["summary"], self.card["labels"]), ("Old title", ["firmware"]))

    def test_edit_that_never_arrived_is_sent_by_the_retry_and_logged_once(self):
        self.jira.fail = "dropped"
        self.unanswered("jira_edit", summary="Resume the download")
        self.assertEqual(self.card["summary"], "Old title")
        self.ok("jira_edit", key="TASK-15", summary="Resume the download")
        self.assertEqual(self.jira.writes, [("PUT", "/issue/TASK-15")])
        (entry,) = self.entries()
        self.assertNotIn("unconfirmed", entry)
        self.assertEqual(entry["undo"], {"kind": "edit", "fields": {"summary": "Old title"}})

    def test_a_different_edit_after_one_that_arrived_takes_the_arrived_values_as_old(self):
        self.jira.fail = "lost"
        self.unanswered("jira_edit", summary="Resume the download")
        self.ok("jira_edit", key="TASK-15", summary="Resume the OTA download")
        first, second = self.entries()
        self.assertEqual((first["undo"]["fields"], second["undo"]["fields"]),
                         ({"summary": "Old title"}, {"summary": "Resume the download"}))
        self.assertNotIn("unconfirmed", first)

    def test_comment_that_arrived_is_found_again_and_can_be_deleted(self):
        self.jira.fail = "lost"
        entry = self.unanswered("jira_comment", text="Bench test passed.")
        self.assertEqual(entry["undo"], {"kind": "comment"})
        self.assertIn("nothing was posted", self.ok("jira_comment", key="TASK-15", text="Bench test passed."))
        self.assertEqual(self.jira.writes, [])
        (settled,) = self.entries()
        posted = self.card["comments"][0]["id"]
        self.assertEqual(settled["undo"], {"kind": "comment", "commentId": posted})
        self.undo(settled)
        self.assertEqual(self.card["comments"], [])

    def test_move_and_assignment_that_arrived_are_settled_by_the_retry(self):
        self.jira.fail = "lost"
        self.unanswered("jira_transition", to="To Do")
        self.assertEqual(self.ok("jira_transition", key="TASK-15", to="To Do"), "TASK-15 is already in To Do; nothing was changed.")
        self.assertEqual(self.jira.writes, [])
        (moved,) = self.entries()
        self.assertNotIn("unconfirmed", moved)
        self.undo(moved)
        self.assertEqual(self.card["status"], "3")

        self.jira.fail = "lost"
        self.refused("jira_assign", key="TASK-15", assignee="Dana Example")
        self.jira.calls.clear()
        # The card went to Dana with the write nobody answered: the retry is told it left the account.
        self.assertIn("not among the Jira issues assigned", self.refused("jira_assign", key="TASK-15", assignee="Dana Example"))
        self.assertEqual(self.jira.writes, [])
        assigned = self.entries()[-1]
        self.assertEqual((assigned["kind"], "unconfirmed" in assigned), ("assign", False))
        self.undo(assigned)
        self.assertEqual(self.card["assignee"], ME)

    def test_undo_of_a_write_that_never_arrived_removes_its_entry_and_sends_nothing(self):
        self.jira.fail = "dropped"
        entry = self.unanswered("jira_transition", to="To Do")
        self.assertIn("Jira never got this write", self.undo(entry))
        self.assertEqual(self.jira.writes, [])
        self.assertEqual((self.entries(), self.card["status"]), ([], "3"))

    def test_undo_of_a_write_that_arrived_unanswered_takes_it_back(self):
        self.jira.fail = "lost"
        entry = self.unanswered("jira_transition", to="To Do")
        self.undo(entry)
        self.assertEqual(self.card["status"], "3")
        (stored,) = self.entries()
        self.assertTrue(stored["undone_at"])
        self.assertNotIn("unconfirmed", stored)

    def test_a_write_jira_refuses_leaves_no_entry(self):
        self.jira.fail = 400
        self.assertIn("Jira HTTP 400", self.refused("jira_edit", key="TASK-15", summary="Resume the download"))
        self.assertEqual(self.entries(), [])
        self.assertEqual(self.card["summary"], "Old title")

    def test_board_write_back_whose_reply_is_lost_is_logged_and_settled_by_the_next_one(self):
        change = {"id": "10015", "key": "TASK-15", "field": "title", "before": "Old title", "value": "New title"}
        self.jira.fail = "lost"
        with self.assertRaisesRegex(UserError, "No reply from Jira"):
            self.jira.change(change)
        self.assertTrue(self.entries()[0]["unconfirmed"])
        # The board still shows the old title and sends again: Jira has moved on, so nothing is written twice.
        self.jira.calls.clear()
        with self.assertRaisesRegex(UserError, "changed in Jira"):
            self.jira.change(change)
        self.assertEqual(self.jira.writes, [])
        (entry,) = self.entries()
        self.assertNotIn("unconfirmed", entry)
        self.assertEqual(entry["undo"], {"kind": "edit", "fields": {"summary": "Old title"}})

    def test_nothing_is_sent_when_the_log_cannot_be_written(self):
        with mock.patch.object(self.jira.log, "append", side_effect=OSError("disk full")):
            self.assertIn("nothing was sent", self.refused("jira_comment", key="TASK-15", text="Bench test passed."))
        self.assertEqual(self.jira.writes, [])
        self.assertEqual(self.card["comments"], [])
