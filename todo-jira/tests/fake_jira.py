"""A Jira that lives in memory, for the tests: no network, no credential, made-up people and issues."""
import json
import os
import pathlib
import re
import sys
import tempfile
import unittest
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import activity
from backend import Jira, JiraHttp, NoReply, md_to_adf
import jira_mcp

ME = "acct-owner"
PEOPLE = {ME: "Sam Owner", "acct-dana": "Dana Example", "acct-dan": "Dan Sample"}
STATUSES = {"1": ("To Do", "new"), "3": ("In Progress", "indeterminate"), "9": ("Resolved", "done")}
PRIORITIES = {"2": "High", "3": "Medium"}


class IssueServer(Jira):
    """Answers the REST routes the plugin uses. `calls` holds every request, `writes` those that change Jira."""

    def __init__(self, data_dir, by="you"):
        self.site = "https://example.atlassian.net"
        self.by = by
        self.log = activity.Log(pathlib.Path(data_dir) / "activity.json")
        self.calls = []
        # status id -> [(transition id, its name, the status it leads to)]; nothing leads out of Resolved.
        self.flow = {"1": [("4", "Start", "3")], "3": [("8", "Resolve", "9"), ("5", "Stop", "1")], "9": []}
        self.issues = {
            "TASK-15": dict(id="10015", summary="Old title", status="3", assignee=ME, priority="3",
                            labels=["firmware"], description=md_to_adf("Old description"), duedate=None,
                            issuetype="Task", comments=[]),
            "OTHER-7": dict(id="10007", summary="Someone else's card", status="1", assignee="acct-dana", priority="3",
                            labels=[], description=None, duedate=None, issuetype="Bug", comments=[]),
        }
        self.comment_ids = 10040
        # What happens to the next write: "lost" (Jira takes it, the reply never comes), "dropped" (it never
        # arrives) or an HTTP status Jira refuses it with.
        self.fail = None

    @property
    def writes(self):
        return [(method, route) for method, route, _ in self.calls if method != "GET"]

    def add_comment(self, key, author, text, created="2026-12-01T09:00:00.000+0000"):
        self.comment_ids += 1
        body = md_to_adf(text)
        # Jira stores ADF with attrs it adds itself (paragraph localId), so a read never equals the request.
        for block in body["content"]:
            block["attrs"] = dict(block.get("attrs") or {}, localId=f"p{self.comment_ids}")
        comment = {"id": str(self.comment_ids), "author": {"accountId": author, "displayName": PEOPLE[author]},
                   "created": created, "body": body}
        self.issues[key]["comments"].append(comment)
        return comment

    def fields(self, issue, names):
        name, category = STATUSES[issue["status"]]
        who = issue["assignee"]
        every = {
            "summary": issue["summary"], "duedate": issue["duedate"], "labels": list(issue["labels"]),
            "description": issue["description"], "issuetype": {"name": issue["issuetype"]},
            "status": {"id": issue["status"], "name": name, "statusCategory": {"key": category}},
            "assignee": {"accountId": who, "displayName": PEOPLE[who]} if who else None,
            "priority": {"id": issue["priority"], "name": PRIORITIES[issue["priority"]]} if issue["priority"] else None,
        }
        return {name: every[name] for name in names}

    def request(self, route, method, body):
        self.calls.append((method, route, json.loads(json.dumps(body))))
        fail = None
        if method != "GET":
            fail, self.fail = self.fail, None
        if fail == "dropped":
            raise NoReply("No reply from Jira.")
        if isinstance(fail, int):
            raise JiraHttp(fail, "The fake refused this write.")
        reply = self.answer(route, method, body)
        if fail == "lost":
            raise NoReply("No reply from Jira.")
        return reply

    def answer(self, route, method, body):
        url = urlsplit(route)
        query = {name: values[0] for name, values in parse_qs(url.query).items()}
        if url.path == "/myself":
            return {"accountId": ME, "displayName": PEOPLE[ME]}
        if url.path == "/user/assignable/search":
            return [{"accountId": account, "displayName": name} for account, name in PEOPLE.items()
                    if query["query"].lower() in name.lower()]
        found = re.fullmatch(r"/issue/([A-Z]+-\d+)(?:/(transitions|assignee|comment)(?:/(\d+))?)?", url.path)
        issue = self.issues.get(found.group(1)) if found else None
        if issue is None:
            raise JiraHttp(404, "Issue does not exist or you do not have permission to see it.")
        part, comment_id = found.group(2), found.group(3)
        if part is None and method == "GET":
            return {"id": issue["id"], "key": found.group(1), "fields": self.fields(issue, query["fields"].split(","))}
        if part is None and method == "PUT":
            for name, value in body["fields"].items():
                if name == "priority" and value is not None:
                    by_name = {known.lower(): pid for pid, known in PRIORITIES.items()}
                    value = value.get("id") or by_name[value["name"].lower()]
                issue[name] = value
            return None
        if part == "assignee" and method == "PUT":
            issue["assignee"] = body["accountId"]
            return None
        if part == "transitions" and method == "GET":
            return {"transitions": [
                {"id": tid, "name": name, "to": {"id": to, "name": STATUSES[to][0], "statusCategory": {"key": STATUSES[to][1]}}}
                for tid, name, to in self.flow[issue["status"]]]}
        if part == "transitions" and method == "POST":
            issue["status"] = next(to for tid, _, to in self.flow[issue["status"]] if tid == body["transition"]["id"])
            return None
        if part == "comment" and comment_id is None and method == "GET":
            start = int(query["startAt"])
            return {"total": len(issue["comments"]), "comments": issue["comments"][start:start + int(query["maxResults"])]}
        if part == "comment" and comment_id is None and method == "POST":
            self.comment_ids += 1
            stored = json.loads(json.dumps(body["body"]))
            for block in stored["content"]:
                block["attrs"] = dict(block.get("attrs") or {}, localId=f"p{self.comment_ids}")
            comment = {"id": str(self.comment_ids), "author": {"accountId": ME, "displayName": PEOPLE[ME]},
                       "created": "2026-12-22T10:15:00.000+0000", "body": stored}
            issue["comments"].append(comment)
            return comment
        if part == "comment" and comment_id is not None:
            comment = next((c for c in issue["comments"] if c["id"] == comment_id), None)
            if comment is None:
                raise JiraHttp(404, "Can not find a comment for the id.")
            if method == "GET":
                return comment
            if method == "DELETE":
                issue["comments"].remove(comment)
                return None
        raise AssertionError(("the plugin sent a request the fake does not know", method, route, body))


class DataDirCase(unittest.TestCase):
    """A test with its own plugin data directory, so the machine's settings and log are never read or written."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.data = pathlib.Path(self.tmp.name)
        self.saved = os.environ.get("TERN_PLUGIN_DATA")
        os.environ["TERN_PLUGIN_DATA"] = self.tmp.name

    def tearDown(self):
        if self.saved is None:
            del os.environ["TERN_PLUGIN_DATA"]
        else:
            os.environ["TERN_PLUGIN_DATA"] = self.saved
        self.tmp.cleanup()

    def entries(self):
        return json.loads((self.data / "activity.json").read_text(encoding="utf-8"))["entries"]


class ToolCase(DataDirCase):
    """The MCP tools on the fake Jira, as an agent's client calls them."""

    def setUp(self):
        super().setUp()
        self.jira = IssueServer(self.data, by="agent")
        self.card = self.jira.issues["TASK-15"]
        self.connect = jira_mcp.connect
        jira_mcp.connect = lambda: self.jira

    def tearDown(self):
        jira_mcp.connect = self.connect
        super().tearDown()

    def call(self, name, **arguments):
        """One tools/call as a client sends it: (the text the model reads, whether it is an error)."""
        reply = jira_mcp.server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                        "params": {"name": name, "arguments": arguments}})
        return reply["result"]["content"][0]["text"], reply["result"]["isError"]

    def ok(self, name, **arguments):
        text, failed = self.call(name, **arguments)
        self.assertFalse(failed, text)
        return text

    def refused(self, name, **arguments):
        text, failed = self.call(name, **arguments)
        self.assertTrue(failed, text)
        return text

    def undo(self, entry):
        """The pane's Undo: the owner's own client on the same Jira and the same log."""
        self.jira.calls.clear()
        return self.jira.undo(entry["id"])
