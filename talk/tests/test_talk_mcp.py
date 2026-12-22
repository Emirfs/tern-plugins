"""The MCP server against a temporary data folder and a stand-in for the plugin's host half."""
import io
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

import talk_mcp  # noqa: E402

DIRECTORY = {
    "v": 1,
    "at": 1_800_000_000_000,
    "agents": [
        {"pane": "11", "handle": "docs", "title": "Docs", "folder": "C:/work/guide", "model": "sonnet", "state": "idle",
         "engine": "omp", "last_message": "The guide is current."},
        {"pane": "12", "handle": "tests", "title": "Tests", "folder": "C:/work/app", "model": "opus", "state": "working",
         "engine": "Claude Code", "last_message": "Running the suite."},
        {"pane": "13", "handle": "docs-review", "title": "Docs review", "folder": "C:/work/guide", "model": "", "state": "idle",
         "engine": "omp", "last_message": ""},
    ],
    "bots": [{"handle": "watchdog", "name": "Watchdog"}],
    "reserved": {},
    "undelivered": {"12": [{"to": "docs", "state": "failed", "note": "it stayed busy for ten minutes.", "at": 1_800_000_000_000}]},
}


class FakeHost(threading.Thread):
    """Takes requests out of the outbox as the host half does (removing the file) and answers with `answer(request)`;
    `None` leaves the sender without an answer."""

    def __init__(self, data: Path, answer) -> None:
        super().__init__(daemon=True)
        self.data, self.answer, self.taken, self.stopped = data, answer, [], threading.Event()

    def run(self) -> None:
        outbox = self.data / "outbox"
        while not self.stopped.is_set():
            for path in sorted(outbox.glob("*.json")) if outbox.is_dir() else []:
                request = json.loads(path.read_text(encoding="utf-8"))
                path.unlink()
                self.taken.append(request)
                answer = self.answer(request)
                if answer is not None:
                    results = self.data / "results"
                    results.mkdir(exist_ok=True)
                    # In place, as the host half writes it.
                    (results / f"{request['id']}.json").write_text(json.dumps({"v": 1, "id": request["id"], **answer}), encoding="utf-8")
            time.sleep(0.01)


class Case(unittest.TestCase):
    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.data = Path(folder.name)
        (self.data / "agents.json").write_text(json.dumps(DIRECTORY), encoding="utf-8")
        patch = mock.patch.dict(os.environ, {"TERN_PLUGIN_DATA": str(self.data)})
        patch.start()
        self.addCleanup(patch.stop)
        self.pane("12")
        wait = mock.patch.object(talk_mcp, "WAIT_S", 0.4)
        wait.start()
        self.addCleanup(wait.stop)

    def pane(self, value: str | None) -> None:
        """What the client put in TERN_PANE (`None`: nothing)."""
        if value is None:
            os.environ.pop("TERN_PANE", None)
        else:
            os.environ["TERN_PANE"] = value

    def host(self, answer) -> FakeHost:
        host = FakeHost(self.data, answer)
        host.start()
        self.addCleanup(host.join)
        self.addCleanup(host.stopped.set)
        return host

    def call(self, name: str, **arguments):
        """The tool's text and whether it failed, as the calling model gets them."""
        reply = talk_mcp.server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}})
        return reply["result"]["content"][0]["text"], reply["result"]["isError"]

    def outbox(self) -> list[Path]:
        folder = self.data / "outbox"
        return sorted(folder.iterdir()) if folder.is_dir() else []


class List(Case):
    def test_the_others_with_what_they_are_and_the_callers_own_handle(self):
        text, failed = self.call("agent_list")
        self.assertFalse(failed)
        out = json.loads(text)
        self.assertEqual(out["you"], "tests")
        self.assertEqual([agent["handle"] for agent in out["agents"]], ["docs", "docs-review"])
        self.assertEqual(
            out["agents"][0],
            {"handle": "docs", "title": "Docs", "folder": "C:/work/guide", "model": "sonnet", "state": "idle", "engine": "omp"},
        )
        self.assertEqual(out["bots"], [{"handle": "watchdog", "name": "Watchdog"}])
        self.assertEqual(out["undelivered"][0]["note"], "it stayed busy for ten minutes.")

    def test_a_file_caught_in_the_middle_of_a_write_is_read_again(self):
        path = self.data / "agents.json"
        whole = path.read_text(encoding="utf-8")
        path.write_text(whole[: len(whole) // 2], encoding="utf-8")
        threading.Timer(0.04, lambda: path.write_text(whole, encoding="utf-8")).start()
        self.assertEqual(json.loads(self.call("agent_list")[0])["you"], "tests")


class Identity(Case):
    def test_a_caller_without_a_pane_lists_and_reads_but_cannot_send(self):
        host = self.host(lambda request: {"ok": True, "state": "delivered", "text": "Sent."})
        # Unset, empty, and what a client that does not expand `${TERN_PANE:-}` hands over.
        for value in (None, "", "${TERN_PANE:-}", "12a", "-12"):
            with self.subTest(TERN_PANE=value):
                self.pane(value)
                text, failed = self.call("agent_send", to="docs", text="Hello")
                self.assertTrue(failed)
                self.assertIn("outside a Tern pane", text)
                listing = json.loads(self.call("agent_list")[0])
                self.assertIsNone(listing["you"])
                self.assertEqual(len(listing["agents"]), 3)
                self.assertIn("not send", listing["note"])
                with mock.patch.object(talk_mcp, "run_tern", return_value=(0, json.dumps([{"role": "assistant", "text": "Hi", "tools": []}]))):
                    self.assertEqual(self.call("agent_read", agent="docs"), ("assistant: Hi", False))
        time.sleep(0.05)
        self.assertEqual(host.taken, [], "nothing reached the host half")
        self.assertEqual(self.outbox(), [])

    def test_an_unexpanded_placeholder_is_not_passed_on_to_tern(self):
        self.pane("${TERN_PANE:-}")
        with mock.patch.object(talk_mcp.subprocess, "run") as run:
            run.return_value = mock.Mock(returncode=0, stdout=b"[]")
            self.call("agent_read", agent="docs")
        self.assertNotIn("TERN_PANE", run.call_args.kwargs["env"])


class Send(Case):
    def test_the_request_names_the_callers_pane_and_the_answer_is_the_hosts(self):
        host = self.host(lambda request: {"ok": True, "state": "delivered", "text": "Sent to @docs; it reads it once its current turn ends."})
        text, failed = self.call("agent_send", to="@docs", text="  Is the guide current?  ")
        self.assertEqual((text, failed), ("Sent to @docs; it reads it once its current turn ends.", False))
        self.assertEqual(len(host.taken), 1, "one request, once")
        request = host.taken[0]
        self.assertEqual(
            {key: request[key] for key in ("v", "from_pane", "to", "text")},
            {"v": 1, "from_pane": "12", "to": "docs", "text": "Is the guide current?"},
        )
        self.assertRegex(request["id"], r"^\d+-[0-9a-f]{8}$")
        self.assertLess(abs(request["at"] - time.time() * 1000), 5000)
        self.assertEqual(list((self.data / "results").iterdir()), [], "the answer is taken out once read")

    def test_a_busy_receiver_is_reported_as_queued(self):
        self.host(lambda request: {"ok": True, "state": "queued", "text": "Queued for @docs: it is busy and gets your message when its turn ends."})
        text, failed = self.call("agent_send", to="docs", text="Hello")
        self.assertFalse(failed)
        self.assertIn("gets your message when its turn ends", text)

    def test_a_held_message_tells_its_sender_not_to_retry(self):
        held = "Held: More than 6 messages in a minute between these two agents. The owner has to let this conversation go on. Do not retry."
        self.host(lambda request: {"ok": False, "state": "held", "text": held})
        self.assertEqual(self.call("agent_send", to="docs", text="Again"), (f"Error: {held}", True))

    def test_an_unknown_handle_is_refused_with_the_hosts_list(self):
        refusal = 'No agent called "nobody". Agents: docs (Docs), docs-review (Docs review).'
        self.host(lambda request: {"ok": False, "state": "failed", "text": refusal})
        self.assertEqual(self.call("agent_send", to="nobody", text="Hello"), (f"Error: {refusal}", True))

    def test_without_a_host_half_nothing_is_left_behind_to_be_delivered_later(self):
        text, failed = self.call("agent_send", to="docs", text="Hello")
        self.assertTrue(failed)
        self.assertIn("Nothing was sent", text)
        self.assertEqual(self.outbox(), [], "the request is taken back")

    def test_a_request_the_host_took_but_no_window_confirmed_is_queued(self):
        host = self.host(lambda request: None)
        text, failed = self.call("agent_send", to="docs", text="Hello")
        self.assertFalse(failed)
        self.assertIn("Queued for docs", text)
        self.assertEqual(len(host.taken), 1)

    def test_empty_text_is_refused_before_anything_is_queued(self):
        self.assertEqual(self.call("agent_send", to="docs", text="   "), ("Error: text is empty.", True))
        self.assertEqual(self.outbox(), [])

    def test_an_empty_to_is_refused_before_anything_is_queued(self):
        for to in ("", "   ", "@", " @ "):
            with self.subTest(to=to):
                self.assertEqual(self.call("agent_send", to=to, text="Hello"), ("Error: to is empty.", True))
        self.assertEqual(self.outbox(), [])

    def test_a_long_message_is_cut_to_the_limit(self):
        host = self.host(lambda request: {"ok": True, "state": "delivered", "text": "Sent."})
        self.call("agent_send", to="docs", text="ş" * (talk_mcp.MAX_TEXT + 50))
        self.assertEqual(host.taken[0]["text"], "ş" * talk_mcp.MAX_TEXT)


class Read(Case):
    def test_the_transcripts_last_messages_in_order(self):
        messages = [
            {"role": "user", "text": "Is the guide current?", "tools": []},
            {"role": "assistant", "text": "", "tools": [{"name": "read"}]},
            {"role": "assistant", "text": "Checking chapter two.", "tools": []},
            {"role": "user", "text": "[talk] Message from @tests; …", "tools": []},
            {"role": "assistant", "text": "Yes, it is current.", "tools": []},
        ]
        with mock.patch.object(talk_mcp, "run_tern", return_value=(0, json.dumps(messages))) as run:
            text, failed = self.call("agent_read", agent="docs", last=4)
        self.assertFalse(failed)
        run.assert_called_once_with(["agents", "transcript", "11", "--last", "4", "--json"])
        self.assertEqual(
            text,
            "user: Is the guide current?\n\nassistant: Checking chapter two.\n\nuser: [talk] Message from @tests; …\n\nassistant: Yes, it is current.",
        )

    def test_twenty_messages_unless_asked_and_a_title_finds_the_agent(self):
        with mock.patch.object(talk_mcp, "run_tern", return_value=(0, "[]")) as run:
            self.call("agent_read", agent="Docs review")
        run.assert_called_once_with(["agents", "transcript", "13", "--last", "20", "--json"])

    def test_an_agent_without_a_transcript_gives_its_last_message(self):
        for answer in ((0, "[]"), (1, ""), (-1, "tern not found"), (0, "not json")):
            with self.subTest(tern=answer), mock.patch.object(talk_mcp, "run_tern", return_value=answer):
                text, failed = self.call("agent_read", agent="docs")
                self.assertFalse(failed)
                self.assertEqual(text, "(Tern has no transcript of @docs; this is its last message.)\n\nassistant: The guide is current.")
        with mock.patch.object(talk_mcp, "run_tern", return_value=(0, "[]")):
            self.assertEqual(self.call("agent_read", agent="docs-review"), ("Nothing said there yet.", False))

    def test_an_unknown_handle_is_refused_with_the_handles(self):
        self.assertEqual(
            self.call("agent_read", agent="nobody"),
            ('Error: No agent called "nobody". Agents: docs (Docs), docs-review (Docs review).', True),
        )
        self.assertEqual(
            self.call("agent_read", agent="doc"),
            ('Error: "doc" matches more than one agent; use its handle: docs, docs-review.', True),
        )
        self.assertIn("is a bot without a pane", self.call("agent_read", agent="watchdog")[0])
        self.assertEqual(self.call("agent_read", agent="docs", last=0), ("Error: last must be a positive integer.", True))

    def test_an_empty_name_does_not_read_the_agent_whose_pane_has_no_title(self):
        doc = json.loads(json.dumps(DIRECTORY))
        doc["agents"].append({"pane": "14", "handle": "omp", "title": "", "folder": "", "model": "", "state": "idle",
                              "engine": "omp", "last_message": "Not for you."})
        (self.data / "agents.json").write_text(json.dumps(doc), encoding="utf-8")
        for agent in ("", "  ", "@"):
            with self.subTest(agent=agent):
                self.assertEqual(self.call("agent_read", agent=agent), ("Error: agent is empty.", True))


class Put(Case):
    def test_put_writes_the_whole_file_and_leaves_no_temporary_one(self):
        target = self.data / "bots" / "wake" / "talk-1-2.json"
        payload = json.dumps({"v": 1, "id": "talk-1-2", "handle": "watchdog", "text": "[talk] …", "from": "tests"}).encode("utf-8")
        target.parent.mkdir(parents=True)
        target.write_bytes(b"an older file of the same name")
        with mock.patch.object(sys, "stdin", mock.Mock(buffer=io.BytesIO(payload))):
            self.assertEqual(talk_mcp.main(["put", str(target)]), 0)
        self.assertEqual([path.name for path in target.parent.iterdir()], ["talk-1-2.json"])
        self.assertEqual(target.read_bytes(), payload)


class DataFolder(unittest.TestCase):
    def test_tern_names_the_folder_else_it_is_under_terns_own(self):
        with mock.patch.dict(os.environ, {"TERN_PLUGIN_DATA": "/given/talk", "TERN_CONFIG_DIR": "/config"}):
            self.assertEqual(talk_mcp.data_dir(), Path("/given/talk"))
            del os.environ["TERN_PLUGIN_DATA"]
            self.assertEqual(talk_mcp.data_dir(), Path("/config/plugin-data/talk"))


if __name__ == "__main__":
    unittest.main()
