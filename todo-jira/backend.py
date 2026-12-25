"""Stdin/stdout JSON adapter for the Tern plugin, and the Jira client its MCP server (`jira_mcp.py`) shares.
No credentials in argv, in output or in the activity log."""
import base64
from datetime import datetime, timezone
import hashlib
import json
from http.client import HTTPException
import os
from pathlib import Path
import re
import sys
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

import activity
from brief import issue_brief
import places
import vault

PLUGIN = "todo-jira"
KEY = re.compile(r"[A-Z][A-Z0-9_]*-[1-9][0-9]*")
COMMENT_ROUTE = re.compile(r"/issue/[A-Z][A-Z0-9_]*-[1-9][0-9]*/comment/[0-9]+")
FIELDS = "summary,status,duedate,assignee"
READ_FIELDS = "summary,status,issuetype,priority,assignee,labels,description"
# What a card on the pane's board and its issue sheet show, on top of FIELDS.
CARD_FIELDS = "issuetype,priority,labels,project,parent,reporter,created,updated,resolutiondate,comment,description"
EDITABLE = "summary,description,priority,labels,assignee"
LANES = {"new": "Todo", "indeterminate": "Doing", "done": "Done"}
CATEGORY_ORDER = {"new": 0, "indeterminate": 1, "done": 2}
MINE_JQL = "assignee = currentUser()"
# What a kanban board shows: everything not done, and what was done in the last two weeks.
KANBAN_JQL = "statusCategory != Done OR resolved >= -14d"
KANBAN_DAYS = 14
# How long a logged write without an answer counts as still being sent (a request waits 12 s for its reply).
SENDING_S = 60


class UserError(Exception):
    pass


class JiraHttp(UserError):
    def __init__(self, status, detail):
        super().__init__(f"Jira HTTP {status}; the operation was not confirmed. {detail[:240]}".strip())
        self.status = status


class NoReply(UserError):
    """The request went out and no answer came back: a write may or may not have reached Jira."""


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def required(pattern, value):
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise UserError("Invalid Jira issue key.")
    return value


def data_dir():
    """The plugin's data directory. Tern names it for the processes it starts and the MCP registration names it
    for the server; without either it is where Tern keeps it on this system."""
    given = os.environ.get("TERN_PLUGIN_DATA")
    if given:
        return Path(given)
    if os.environ.get("TERN_CONFIG_DIR"):
        base = Path(os.environ["TERN_CONFIG_DIR"])
    elif os.name == "nt":
        base = Path(os.environ.get("LOCALAPPDATA") or Path.home() / "AppData/Local") / "Tern"
    elif sys.platform == "darwin":
        base = Path.home() / "Library/Application Support/Tern"
    else:
        base = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "tern"
    return base / "plugin-data" / PLUGIN


def config():
    try:
        raw = json.loads((data_dir() / "config.json").read_text(encoding="utf-8-sig"))
    except (OSError, ValueError):
        return {}
    return raw if isinstance(raw, dict) else {}


def agent_writes():
    """`agent_writes` in config.json: "allow" (also when absent) lets the MCP tools write; any other value refuses."""
    return config().get("agent_writes", "allow") == "allow"


def activity_log():
    return activity.Log(data_dir() / "activity.json")


def board_summary(summary):
    return " ".join(summary.strip().splitlines())


def issue_view(issue):
    f = issue["fields"]
    category = f["status"]["statusCategory"]["key"]
    return dict(key=required(KEY, issue["key"]), id=issue["id"],
                title=board_summary(f["summary"]), due=f.get("duedate") or "",
                status=f["status"]["id"], status_name=f["status"]["name"], lane=LANES.get(category, "Todo"))


def now():
    return datetime.now(timezone.utc)


def card_view(f):
    """The facts of an issue its card and its sheet show, from the CARD_FIELDS of a search."""
    name = lambda field, of="name": (f.get(field) or {}).get(of) or ""
    parent = f.get("parent") or {}
    return dict(type=name("issuetype"), subtask=bool((f.get("issuetype") or {}).get("subtask")),
                priority=name("priority"), labels=list(f.get("labels") or []),
                project=name("project", "key"), project_name=name("project"),
                parent={"key": parent["key"], "title": board_summary((parent.get("fields") or {}).get("summary") or "")}
                if parent.get("key") else None,
                reporter=name("reporter", "displayName"), assignee=name("assignee", "displayName"),
                category=f["status"]["statusCategory"]["key"],
                created=local_time(f.get("created")) if f.get("created") else "",
                resolved=(f.get("resolutiondate") or "")[:10])


INLINE_MARKS = {"strong": "**", "em": "*", "strike": "~~", "code": "`"}


def adf_inline(nodes):
    out = []
    for node in nodes or ():
        kind, attrs = node.get("type"), node.get("attrs") or {}
        if kind == "text":
            text = node.get("text", "")
            for mark in node.get("marks", ()):
                wrap = INLINE_MARKS.get(mark.get("type"))
                if wrap:
                    text = wrap + text + wrap
                elif mark.get("type") == "link" and (mark.get("attrs") or {}).get("href"):
                    text = f"[{text}]({mark['attrs']['href']})"
            out.append(text)
        elif kind == "hardBreak":
            out.append("  \n")
        elif kind in ("mention", "emoji", "status"):
            out.append(attrs.get("text") or attrs.get("shortName") or "")
        elif kind in ("inlineCard", "blockCard"):
            out.append(attrs.get("url", ""))
        elif kind == "date" and str(attrs.get("timestamp", "")).isdigit():
            out.append(datetime.fromtimestamp(int(attrs["timestamp"]) / 1000, timezone.utc).strftime("%Y-%m-%d"))
        else:
            out.append(adf_inline(node.get("content")))
    return "".join(out)


def adf_markdown(node, indent=""):
    """Jira's ADF as Markdown: enough for comments and descriptions; unknown blocks keep their text."""
    kind, attrs, content = node.get("type"), node.get("attrs") or {}, node.get("content") or []
    if kind == "doc" or kind in ("panel", "layoutSection", "layoutColumn", "nestedExpand", "expand"):
        blocks = [adf_markdown(child, indent) for child in content]
        if kind in ("expand", "nestedExpand") and attrs.get("title"):
            blocks.insert(0, f"**{attrs['title']}**")
        return "\n\n".join(b for b in blocks if b)
    if kind == "paragraph":
        return adf_inline(content)
    if kind == "heading":
        return "#" * min(max(int(attrs.get("level", 1)), 1), 6) + " " + adf_inline(content)
    if kind in ("bulletList", "orderedList"):
        lines = []
        for n, item in enumerate(content, int(attrs.get("order", 1))):
            bullet = f"{n}. " if kind == "orderedList" else "- "
            body = "\n".join(adf_markdown(child, indent + "  ") for child in item.get("content") or [])
            lines.append(indent + bullet + body.lstrip())
        return "\n".join(lines)
    if kind == "codeBlock":
        return f"```{attrs.get('language') or ''}\n{adf_inline(content)}\n```"
    if kind == "blockquote":
        inner = "\n\n".join(adf_markdown(child) for child in content)
        return "\n".join("> " + line for line in inner.splitlines())
    if kind == "rule":
        return "---"
    if kind == "table":
        rows = [[" ".join(adf_markdown(block) for block in cell.get("content") or []).replace("\n", " ").replace("|", "\\|")
                 for cell in row.get("content") or []] for row in content]
        if not rows:
            return ""
        width = max(len(row) for row in rows)
        rows = [row + [""] * (width - len(row)) for row in rows]
        lines = ["| " + " | ".join(rows[0]) + " |", "|" + " --- |" * width]
        return "\n".join(lines + ["| " + " | ".join(row) + " |" for row in rows[1:]])
    if kind in ("mediaSingle", "mediaGroup", "media"):
        return "*[attachment]*"
    return adf_inline(content) if content else ""


def adf_plain(node):
    """The text a reader sees, for comparing a stored comment with what was sent (Jira adds attrs on read)."""
    if node.get("type") == "text":
        return node.get("text", "")
    parts = [adf_plain(child) for child in node.get("content") or []]
    return ("\n" if node.get("type") == "doc" else "").join(parts)


def body_hash(adf):
    """A comment as a reader sees it, as a digest: enough to tell whether it was edited since it was posted."""
    return hashlib.sha256(adf_plain(adf or {}).encode()).hexdigest()


def differing(now, want):
    """The first field of `want` that an issue's raw fields `now` do not hold; None when they all match.
    Jira adds attrs to stored ADF, so a description is compared as read; a priority by the id or name given."""
    for name, value in want.items():
        got = now.get(name)
        if name == "description":
            same = adf_plain(got or {}) == adf_plain(value or {})
        elif name == "priority":
            same = (got is None) == (value is None) and all(
                str((got or {}).get(k, "")).lower() == str(v).lower() for k, v in (value or {}).items())
        elif name == "labels":
            same = sorted(got or []) == sorted(value or [])
        else:
            same = (got or None) == (value or None)
        if not same:
            return name
    return None


UNVERIFIED = ("The log does not say what this write to {key} wrote, so it cannot be verified that nothing "
              "changed since; change it in Jira.")


def comment_view(comment, me, url):
    author = comment.get("author") or {}
    return dict(id=comment["id"], author=author.get("displayName") or "?", mine=author.get("accountId") == me,
                created=comment["created"][:16].replace("T", " "), edited=comment.get("updated", comment["created"]) != comment["created"],
                text=adf_markdown(comment.get("body") or {}), url=f"{url}?focusedCommentId={comment['id']}")


class Jira:
    _me = None

    def __init__(self, by="you"):
        """`by`: who the writes of this client are logged for, "you" (the pane) or "agent" (the MCP tools)."""
        raw = config().get("jira_url") or os.environ.get("TERN_JIRA_URL")
        url = urlsplit(raw if isinstance(raw, str) else "")
        if (url.scheme != "https" or not url.hostname or not url.hostname.endswith(".atlassian.net")
                or url.netloc != url.hostname or url.path not in ("", "/") or url.query or url.fragment):
            raise UserError('The Jira address must look like https://<site>.atlassian.net: set "jira_url" in the '
                            "plugin's config.json, or TERN_JIRA_URL.")
        self.site = "https://" + url.hostname
        self.root = self.site + "/rest/api/3"
        account = Path(os.environ.get("TERN_JIRA_CREDENTIAL_FILE", str(Path.home() / ".jira_token.txt")))
        try:
            email, token = (line.strip() for line in account.read_text(encoding="utf-8-sig").splitlines() if line.strip())
        except (OSError, ValueError):
            raise UserError("The Jira credential file must hold the e-mail and the API token on separate lines.") from None
        if not email or not token:
            raise UserError("The Jira credential file is incomplete.")
        self.auth = "Basic " + base64.b64encode(f"{email}:{token}".encode()).decode("ascii")
        self.opener = build_opener(NoRedirect())
        self.by = by
        self.log = activity_log()

    def api(self, route, *, method="GET", body=None):
        # No issue is ever deleted or archived: the one DELETE there is takes back a comment from the log.
        if method == "DELETE" and not COMMENT_ROUTE.fullmatch(route):
            raise UserError("Nothing in Jira is deleted from here but a comment this plugin posted.")
        return self.request(route, method, body)

    def agile(self, route):
        """One read of Jira Software's own API (boards, sprints, backlogs); nothing is ever written there."""
        return self.request(route, "GET", None, agile=True)

    def agile_all(self, route, name):
        """Every item of an Agile API list (`values` or `issues`), page by page."""
        found = []
        join = "&" if "?" in route else "?"
        while True:
            page = self.agile(f"{route}{join}startAt={len(found)}&maxResults=100") or {}
            items = page.get(name) or []
            found.extend(items)
            total = page.get("total")
            if not items or page.get("isLast") is True or (isinstance(total, int) and len(found) >= total):
                return found

    def request(self, route, method, body, agile=False):
        request = Request((self.site + "/rest/agile/1.0" if agile else self.root) + route, method=method,
                          headers={"Authorization": self.auth, "Accept": "application/json",
                                   "Content-Type": "application/json"},
                          data=json.dumps(body).encode() if body is not None else None)
        try:
            with self.opener.open(request, timeout=12) as response:
                data = response.read()
                return json.loads(data) if data else None
        except HTTPError as exc:
            try:
                reply = json.loads(exc.read() or b"{}")
                detail = " ".join([*reply.get("errorMessages", []), *map(str, (reply.get("errors") or {}).values())])
            except (ValueError, OSError, AttributeError):
                detail = ""
            raise JiraHttp(exc.code, detail) from None
        except (OSError, HTTPException):
            # URLError, timeout and a connection dropped while reading the reply: the request may have reached Jira.
            raise NoReply("No reply from Jira. Refresh the card before sending again; the write may have gone through.") from None

    def me(self):
        if self._me is None:
            self._me = self.api("/myself")
        return self._me

    def search(self, fields):
        issues = []
        search = dict(jql="assignee = currentUser() ORDER BY updated DESC", fields=fields, maxResults=100)
        tokens = set()
        while True:
            page = self.api("/search/jql", method="POST", body=search)
            issues.extend(page["issues"])
            token = page.get("nextPageToken")
            if page.get("isLast") or not token:
                return issues
            if token in tokens:
                raise UserError("The Jira search page repeated; the board was not changed.")
            tokens.add(token)
            search["nextPageToken"] = token

    def assigned(self):
        return [issue_view(issue) for issue in self.search(FIELDS.split(","))]

    def comments(self, key, inline=None):
        """Every comment, oldest first. Search returns them inline but may stop short of `total`."""
        found = list((inline or {}).get("comments") or [])
        total = inline.get("total", 0) if inline is not None else None
        while total is None or len(found) < total:
            page = self.api(f"/issue/{key}/comment?" + urlencode({"startAt": len(found), "maxResults": 100, "orderBy": "created"}))
            total = page["total"]
            if not page["comments"]:
                break
            found.extend(page["comments"])
        return found

    def overview(self):
        """Every issue assigned to the account, as a card and its sheet show it: its facts, its description
        and every comment as Markdown."""
        me = self.me()["accountId"]
        issues = []
        for raw in self.search(FIELDS.split(",") + CARD_FIELDS.split(",")):
            view = issue_view(raw)
            url = f"{self.site}/browse/{view['key']}"
            fields = raw["fields"]
            view.update(card_view(fields))
            view.update(url=url, updated=(fields.get("updated") or "")[:16].replace("T", " "),
                        description=adf_markdown(fields["description"]) if fields.get("description") else "",
                        comments=[comment_view(c, me, url) for c in self.comments(view["key"], fields.get("comment") or {})])
            issues.append(view)
        return issues

    def boards(self, project):
        """The project's Jira Software boards; None on a site without Jira Software."""
        try:
            found = self.agile_all("/board?" + urlencode({"projectKeyOrId": project}), "values")
        except JiraHttp as exc:
            if exc.status not in (403, 404):
                raise
            return None
        return [{"id": b["id"], "name": b.get("name") or f"Board {b['id']}", "type": b.get("type") or "kanban"}
                for b in found if isinstance(b.get("id"), int)]

    def columns(self, board_id):
        """The board's columns in its order, each with the ids of the statuses it holds."""
        config = self.agile(f"/board/{board_id}/configuration") or {}
        return [{"name": c.get("name") or "", "statuses": [s["id"] for s in c.get("statuses") or [] if s.get("id")]}
                for c in (config.get("columnConfig") or {}).get("columns") or []]

    def active_sprints(self, board_id):
        """The board's running sprints; None for a board that has no sprints (Jira answers 400)."""
        try:
            found = self.agile_all(f"/board/{board_id}/sprint?state=active", "values")
        except JiraHttp as exc:
            if exc.status != 400:
                raise
            return None
        return [{"id": s["id"], "name": s.get("name") or f"Sprint {s['id']}",
                 "start": (s.get("startDate") or "")[:10], "end": (s.get("endDate") or "")[:10]}
                for s in found if s.get("state") == "active" and isinstance(s.get("id"), int)]

    def listed(self, route, jql):
        """The keys of the account's issues an Agile list holds, in its order (a board's order is its rank)."""
        return [required(KEY, issue["key"]) for issue in
                self.agile_all(route + "?" + urlencode({"fields": "status", "jql": jql}), "issues")]

    def statuses(self, project):
        """A project's statuses as Jira lists them per issue type, merged in Jira's order: one column each."""
        seen = {}
        for kind in self.api(f"/project/{project}/statuses") or []:
            for status in kind.get("statuses") or []:
                name = status.get("name")
                if name:
                    column = seen.setdefault(name, {"name": name, "statuses": [], "category": status["statusCategory"]["key"]})
                    if status["id"] not in column["statuses"]:
                        column["statuses"].append(status["id"])
        return list(seen.values())

    def board(self, issues, project=None):
        """Where the account's issues (`issues`, as `overview` gives them) sit on a project's board: the board
        Jira Software has for the project (the one config.json's `boards` names for it, else its first scrum
        board, else its first), its columns in its order, the issues of its running sprints (a board without
        sprints: what is not done, and what was done in the last two weeks) and its backlog, which is never in
        the columns. A site without Jira Software, or a project without a board, gets a column per status."""
        names, open_count = {}, {}
        for issue in issues:
            names[issue["project"]] = issue["project_name"] or issue["project"]
            open_count[issue["project"]] = open_count.get(issue["project"], 0) + (issue["category"] != "done")
        view = dict(projects=[{"key": key, "name": names[key]} for key in sorted(names)], project="", agile=False,
                    boards=[], board=None, sprints=[], columns=[], keys=[], backlog=[])
        if not names:
            return view
        if project not in names:
            wanted = config().get("project")
            # The project the account has the most open issues in.
            project = wanted if wanted in names else max(sorted(names), key=lambda key: open_count[key])
        view["project"] = project
        mine = [issue for issue in issues if issue["project"] == project]
        boards = self.boards(project)
        if boards:
            stored = (config().get("boards") or {}).get(project)
            board = (next((b for b in boards if b["id"] == stored), None)
                     or next((b for b in boards if b["type"] == "scrum"), None) or boards[0])
            sprints = self.active_sprints(board["id"]) if board["type"] != "kanban" else None
            if sprints is None:
                keys = self.listed(f"/board/{board['id']}/issue", f"{MINE_JQL} AND ({KANBAN_JQL})")
            else:
                keys = [key for sprint in sprints for key in self.listed(f"/sprint/{sprint['id']}/issue", MINE_JQL)]
            try:
                backlog = self.listed(f"/board/{board['id']}/backlog", MINE_JQL)
            except JiraHttp as exc:
                if exc.status not in (400, 404):
                    raise
                backlog = []
            known = {issue["key"] for issue in mine}
            on_board = [key for key in dict.fromkeys(keys) if key in known]
            view.update(agile=True, boards=boards, board=board, sprints=sprints or [], columns=self.columns(board["id"]),
                        keys=on_board, backlog=[key for key in dict.fromkeys(backlog) if key in known and key not in on_board])
            return view
        view["agile"] = boards is not None
        columns = self.statuses(project)
        for issue in mine:
            if not any(issue["status"] in column["statuses"] for column in columns):
                columns.append({"name": issue["status_name"], "statuses": [issue["status"]], "category": issue["category"]})
        order = sorted(range(len(columns)), key=lambda i: (CATEGORY_ORDER.get(columns[i]["category"], 1), i))
        view["columns"] = [{"name": columns[i]["name"], "statuses": columns[i]["statuses"]} for i in order]
        since = datetime.fromtimestamp(now().timestamp() - KANBAN_DAYS * 86400, timezone.utc).strftime("%Y-%m-%d")
        view["keys"] = [issue["key"] for issue in mine
                        if issue["category"] != "done" or (issue["resolved"] or issue["updated"][:10]) >= since]
        return view

    def mine(self, item, fields=FIELDS):
        """The issue as Jira has it now, only while it is in scope: assigned to the token's account and, when the
        caller knows its id, still the same issue under that key. Every read for an agent and every write starts here."""
        key = required(KEY, item["key"])
        data = self.api(f"/issue/{key}?fields=" + fields)
        if ((data["fields"].get("assignee") or {}).get("accountId") != self.me()["accountId"]
                or item.get("id", data["id"]) != data["id"] or key != data["key"]):
            if "id" in item:
                raise UserError(f"{key} is no longer assigned to this Jira account or its key has changed.")
            raise UserError(f"{key} is not among the Jira issues assigned to this Jira account, so it cannot be used here.")
        return data

    def owned(self, item):
        return issue_view(self.mine(item))

    def read(self, key):
        """An issue in scope as an agent reads it: its fields and every comment (oldest first) as Markdown."""
        data = self.mine({"key": key}, READ_FIELDS)
        f = data["fields"]
        name = lambda field, of="name": (f.get(field) or {}).get(of) or ""
        return dict(key=data["key"], url=f"{self.site}/browse/{data['key']}", summary=f["summary"],
                    status=f["status"]["name"], issueType=name("issuetype"), priority=name("priority"),
                    assignee=name("assignee", "displayName"), labels=list(f.get("labels") or []),
                    description=adf_markdown(f["description"]) if f.get("description") else "",
                    comments=[dict(author=(c.get("author") or {}).get("displayName") or "Someone", created=c["created"],
                                   body=adf_markdown(c.get("body") or {})) for c in self.comments(data["key"])])

    def offered(self, key):
        """Where Jira lets the issue go from its status now."""
        return [{"id": t["id"], "name": t["name"], "to": t["to"]["name"], "status": t["to"]["id"],
                 "category": t["to"]["statusCategory"]["key"]}
                for t in self.api(f"/issue/{key}/transitions")["transitions"]]

    def transitions(self, issue, lane):
        return [{"id": t["id"], "name": t["to"], "action": t["name"], "status": t["status"]}
                for t in self.offered(issue["key"]) if LANES.get(t["category"]) == lane]

    def status(self, key):
        return self.api(f"/issue/{key}?fields=status")["fields"]["status"]["id"]

    def assignee(self, key):
        return self.api(f"/issue/{key}?fields=assignee")["fields"].get("assignee") or {}

    def send(self, key, kind, text, undo, written, route, method, body, complete=None):
        """One write to Jira. It is logged before it goes out, with what it writes and how to take it back, so a
        reply that never comes still leaves a trace: Jira's answer confirms the entry, a refusal removes it, and
        silence (or a gateway's 5xx) leaves it marked unconfirmed for `resolve` to decide later.
        `complete(reply)` adds to `undo` what only the answer tells (a new comment's id)."""
        try:
            entry = self.log.append(key, kind, text, self.by, undo, written)
        except OSError:
            raise UserError(f"The activity log cannot be written, so nothing was sent to {key}.") from None
        try:
            reply = self.api(route, method=method, body=body)
        except JiraHttp as exc:
            if exc.status < 500:
                self.log.remove(entry["id"])
            raise
        try:
            self.log.confirm(entry, dict(undo, **complete(reply)) if complete else undo)
        except OSError:
            raise UserError(f"The write to {key} reached Jira, but its log entry could not be updated and still says "
                            "unconfirmed; it is settled at the next undo or retry.") from None
        return reply

    def landed(self, entry):
        """Whether a write Jira never answered is there after all: its `undo`, or None when it never arrived."""
        key, kind, written, undo = entry["key"], entry["kind"], entry.get("written") or {}, entry.get("undo") or {}
        if kind == "comment":
            me = self.me()["accountId"]
            for found in reversed(self.comments(key)):
                if (found.get("author") or {}).get("accountId") == me and body_hash(found.get("body")) == written.get("body"):
                    return dict(undo, commentId=found["id"])
            return None
        if kind == "move":
            return undo if self.status(key) == written.get("statusId") else None
        if kind == "assign":
            return undo if self.assignee(key).get("accountId") == written.get("accountId") else None
        fields = written.get("fields") or {}
        now = self.api(f"/issue/{key}?fields=" + ",".join(fields))["fields"]
        return undo if fields and differing(now, fields) is None else None

    def resolve(self, entry):
        """Settles an unconfirmed entry by reading Jira: confirmed when the write is there, removed (None) when not."""
        undo = self.landed(entry)
        if undo is None:
            self.log.remove(entry["id"])
            return None
        return self.log.confirm(entry, undo)

    def settle(self, item, kind):
        """Before another write of this kind to the issue: decide the earlier ones Jira never answered, so a
        retry neither repeats a write that arrived nor logs its values as the old ones. Returns those that arrived.
        It reads Jira only for issues this log already wrote to, so it comes before the scope check, which then
        sees the issue as those writes left it."""
        key = required(KEY, item["key"])
        return [done for done in map(self.resolve, self.log.unconfirmed(key, kind)) if done]

    def apply(self, current, transition):
        self.send(current["key"], "move", transition["to"],
                  {"kind": "move", "statusId": current["status"], "status": current["status_name"]},
                  {"statusId": transition["status"]},
                  f"/issue/{current['key']}/transitions", "POST", {"transition": {"id": transition["id"]}})

    def change(self, data):
        """The board's write-back: one of title, due date or status, only if Jira still has the value the board saw."""
        field = data["field"]
        self.settle(data, "move" if field == "status" else "edit")
        raw = self.mine(data)
        current = issue_view(raw)
        if field not in ("title", "due", "status") or current[field] != data["before"]:
            raise UserError(f"{current['key']} changed in Jira. Run 'Refresh from Jira' first.")
        key = current["key"]
        value = data["value"]
        if field == "status":
            transition = next((t for t in self.offered(key)
                               if t["id"] == value and LANES.get(t["category"]) == data["lane"]), None)
            if transition is None:
                raise UserError("This status transition is no longer available.")
            self.apply(current, transition)
            value = transition["status"]
        else:
            name = "summary" if field == "title" else "duedate"
            sent = {name: value or None}
            text = f'summary "{value}"' if field == "title" else f"due date {value}" if value else "due date cleared"
            self.send(key, "edit", text, {"kind": "edit", "fields": {name: raw["fields"].get(name)}}, {"fields": sent},
                      f"/issue/{key}", "PUT", {"fields": sent})
        updated = self.owned(data)
        expected = board_summary(value) if field == "title" else value
        if updated[field] != expected:
            raise UserError("The Jira change could not be verified; refresh the card before sending again.")
        return updated

    def comment(self, data):
        """Posts `text` (Markdown) unless the issue already has that comment; returns its id and whether it was posted."""
        self.settle(data, "comment")
        key = self.owned(data)["key"]
        route = f"/issue/{key}/comment"
        adf = md_to_adf(data["text"])
        # Jira returns stored ADF with extra attrs (paragraph localId), so compare what a reader sees.
        sent = adf_plain(adf)
        for existing in self.comments(key):
            if adf_plain(existing.get("body") or {}) == sent:
                return {"id": existing["id"], "posted": False}
        added = self.send(key, "comment", data["text"], {"kind": "comment"}, {"body": body_hash(adf)},
                          route, "POST", {"body": adf}, lambda reply: {"commentId": reply["id"]})["id"]
        verified = self.api(route + "/" + added)
        if adf_plain(verified.get("body") or {}) != sent:
            raise UserError("The Jira comment was read back but did not match the preview; check the card.")
        return {"id": added, "posted": True}

    def move(self, item, to=None, statuses=None):
        """Moves the issue to the status, or through the transition, named `to` among those Jira offers now;
        with `statuses` (the status ids of a board column) into the first of them a transition leads to.
        Returns the status it is in and whether anything was written."""
        self.settle(item, "move")
        current = self.owned(item)
        key = current["key"]
        wanted = (to or "").lower()
        there = current["status"] in statuses if statuses is not None else current["status_name"].lower() == wanted
        if there:
            category = next((name for name, lane in LANES.items() if lane == current["lane"]), "new")
            return {"to": current["status_name"], "status": current["status"], "category": category, "written": False}
        offered = self.offered(key)
        if statuses is not None:
            chosen = next((t for t in offered if t["status"] in statuses), None)
            to = to or "that column"
        else:
            chosen = (next((t for t in offered if t["to"].lower() == wanted), None)
                      or next((t for t in offered if t["name"].lower() == wanted), None))
        if chosen is None:
            listed = "; ".join(f"{t['name']} → {t['to']}" for t in offered) or "none"
            raise UserError(f'Jira offers no transition to "{to}" for {key} now. It offers: {listed}.')
        self.apply(current, chosen)
        if self.owned(item)["status"] != chosen["status"]:
            raise UserError(f"The move of {key} could not be verified; read the issue again.")
        return {"to": chosen["to"], "status": chosen["status"], "category": chosen["category"], "written": True}

    def person(self, key, who):
        """The one assignable person a name or e-mail means; several or none is the caller's to sort out."""
        found = [u for u in self.api("/user/assignable/search?" + urlencode({"issueKey": key, "query": who, "maxResults": 20})) or []
                 if u.get("accountId")]
        wanted = who.lower()
        exact = [u for u in found if wanted in ((u.get("displayName") or "").lower(), (u.get("emailAddress") or "").lower())]
        chosen = exact[0] if len(exact) == 1 else found[0] if len(found) == 1 else None
        if chosen is None and not found:
            raise UserError(f'No one Jira lets {key} be assigned to matches "{who}".')
        if chosen is None:
            names = ", ".join(u.get("displayName") or u["accountId"] for u in found)
            raise UserError(f'Several people match "{who}": {names}. Give the full name or e-mail.')
        return {"accountId": chosen["accountId"], "name": chosen.get("displayName") or chosen["accountId"]}

    def assign(self, item, who):
        """`who`: None leaves the issue unassigned, "me" is the token's account, anything else a name or e-mail.
        Returns the new assignee and whether anything was written."""
        self.settle(item, "assign")
        raw = self.mine(item, "assignee")
        key = raw["key"]
        before = raw["fields"]["assignee"]
        if who is None:
            to = {"accountId": None, "name": "nobody"}
        elif who.lower() == "me":
            to = {"accountId": self.me()["accountId"], "name": self.me().get("displayName") or "you"}
        else:
            to = self.person(key, who)
        if to["accountId"] == before["accountId"]:
            return dict(to, written=False)
        self.send(key, "assign", to["name"],
                  {"kind": "assign", "accountId": before["accountId"], "name": before.get("displayName") or before["accountId"]},
                  {"accountId": to["accountId"]}, f"/issue/{key}/assignee", "PUT", {"accountId": to["accountId"]})
        if self.assignee(key).get("accountId") != to["accountId"]:
            raise UserError(f"The assignment of {key} could not be verified; read the issue again.")
        return dict(to, written=True)

    def confirm(self, key, sent):
        """Reads back the fields just written."""
        name = differing(self.api(f"/issue/{key}?fields=" + ",".join(sent))["fields"], sent)
        if name:
            raise UserError(f"The change to {key}'s {name} could not be verified; check the card in Jira.")

    def edit(self, item, fields):
        """Changes any of summary, description (Markdown), priority (a name) and labels; returns the change in
        words, or "" when this is the retry of an edit that reached Jira after all."""
        sent, changed = {}, []
        if "summary" in fields:
            sent["summary"] = fields["summary"]
            changed.append(f'summary "{fields["summary"]}"')
        if "priority" in fields:
            sent["priority"] = {"name": fields["priority"]}
            changed.append(f"priority {fields['priority']}")
        if "labels" in fields:
            sent["labels"] = fields["labels"]
            changed.append("labels " + (", ".join(fields["labels"]) or "none"))
        if "description" in fields:
            sent["description"] = md_to_adf(fields["description"]) if fields["description"] else None
            changed.append("description")
        arrived = self.settle(item, "edit")
        raw = self.mine(item, EDITABLE)
        key = raw["key"]
        if any(done["written"] == {"fields": sent} for done in arrived):
            return ""
        old = {}
        for name in sent:
            value = raw["fields"].get(name)
            # A priority goes back by its id: its name may be translated.
            old[name] = {"id": value["id"]} if name == "priority" and value else value
        self.send(key, "edit", ", ".join(changed), {"kind": "edit", "fields": old}, {"fields": sent},
                  f"/issue/{key}", "PUT", {"fields": sent})
        self.confirm(key, sent)
        return ", ".join(changed)

    def undo(self, entry_id):
        """Takes one logged write back and says what was done. An entry is taken back at most once."""
        try:
            entry = self.log.claim(entry_id)
        except activity.Refused as exc:
            raise UserError(str(exc)) from None
        try:
            if entry.get("unconfirmed"):
                entry = self.resolve(entry)
                if entry is None:
                    return "Jira never got this write, so there is nothing to take back; its entry was removed."
            done = self.take_back(required(KEY, entry.get("key")), entry.get("undo") or {}, entry.get("written"))
        except BaseException:
            self.log.release(entry_id)
            raise
        self.log.done(entry_id)
        return done

    def take_back(self, key, undo, written):
        """Undoes one write, only while Jira still holds what it wrote: a later change is never overwritten."""
        kind = undo.get("kind")
        since = UserError(f"{key} was changed in Jira since this write; change it there.")
        if kind == "comment":
            # Only a comment from the log, and only while it is still the account's own and reads as posted.
            route = f"/issue/{key}/comment/{undo['commentId']}"
            try:
                found = self.api(route)
            except JiraHttp as exc:
                if exc.status != 404:
                    raise
                return f"The comment on {key} was already gone."
            if (found.get("author") or {}).get("accountId") != self.me()["accountId"]:
                raise UserError(f"The comment on {key} is not this Jira account's; it was left alone.")
            if written and body_hash(found.get("body")) != written.get("body"):
                raise UserError(f"The comment on {key} was edited in Jira since it was posted; delete it there.")
            self.api(route, method="DELETE")
            return f"Deleted the comment on {key}."
        if kind not in ("move", "assign", "edit") or (kind == "edit" and not undo.get("fields")):
            raise UserError("This write cannot be taken back from here; change it in Jira.")
        if not written:
            raise UserError(UNVERIFIED.format(key=key))
        if kind == "assign":
            # Allowed out of scope: this write is what may have moved the issue out of it.
            if self.assignee(key).get("accountId") != written["accountId"]:
                raise since
            self.api(f"/issue/{key}/assignee", method="PUT", body={"accountId": undo["accountId"]})
            if self.assignee(key).get("accountId") != undo["accountId"]:
                raise UserError(f"The assignment of {key} could not be verified; check the card in Jira.")
            return f"{key} is unassigned again." if undo["accountId"] is None else f"Assigned {key} back to {undo['name']}."
        names = ["status"] if kind == "move" else list(undo["fields"])
        now = self.api(f"/issue/{key}?fields=" + ",".join(["assignee", *names]))["fields"]
        if (now.get("assignee") or {}).get("accountId") != self.me()["accountId"]:
            raise UserError(f"{key} is no longer assigned to this Jira account; change it in Jira.")
        if kind == "edit":
            if differing(now, written["fields"]):
                raise since
            self.api(f"/issue/{key}", method="PUT", body={"fields": undo["fields"]})
            self.confirm(key, undo["fields"])
            return f"Put back {key}'s {', '.join(undo['fields'])}."
        if now["status"]["id"] != written["statusId"]:
            raise since
        back = next((t for t in self.offered(key) if t["status"] == undo["statusId"] or t["to"] == undo["status"]), None)
        if back is None:
            raise UserError(f'Jira offers no transition back to "{undo["status"]}" for {key} now; move it in Jira.')
        self.api(f"/issue/{key}/transitions", method="POST", body={"transition": {"id": back["id"]}})
        if self.status(key) != back["status"]:
            raise UserError(f"The move of {key} back could not be verified; check the card in Jira.")
        return f'Moved {key} back to "{back["to"]}".'


INLINE = re.compile(r"\*\*(.+?)\*\*|`([^`]+)`|\[([^\]]+)\]\((https?://[^)\s]+)\)")


def md_inline(text):
    out, at = [], 0
    for m in INLINE.finditer(text):
        if m.start() > at:
            out.append({"type": "text", "text": text[at:m.start()]})
        if m.group(1):
            out.append({"type": "text", "text": m.group(1), "marks": [{"type": "strong"}]})
        elif m.group(2):
            out.append({"type": "text", "text": m.group(2), "marks": [{"type": "code"}]})
        else:
            out.append({"type": "text", "text": m.group(3), "marks": [{"type": "link", "attrs": {"href": m.group(4)}}]})
        at = m.end()
    if at < len(text):
        out.append({"type": "text", "text": text[at:]})
    return out


def md_to_adf(text):
    """The Markdown a draft is written in, as Jira ADF: headings, lists, code fences, paragraphs."""
    blocks, lines, i = [], text.strip().splitlines(), 0
    while i < len(lines):
        line = lines[i]
        if not line.strip():
            i += 1
        elif line.startswith("```"):
            end = next((j for j in range(i + 1, len(lines)) if lines[j].startswith("```")), len(lines))
            code = "\n".join(lines[i + 1:end])
            block = {"type": "codeBlock", "content": [{"type": "text", "text": code}] if code else []}
            if line[3:].strip():
                block["attrs"] = {"language": line[3:].strip()}
            blocks.append(block)
            i = end + 1
        elif m := re.match(r"(#{1,6}) +(.*)", line):
            blocks.append({"type": "heading", "attrs": {"level": len(m.group(1))}, "content": md_inline(m.group(2))})
            i += 1
        elif re.match(r"([-*]|\d+\.) +", line):
            ordered = bool(re.match(r"\d+\.", line))
            items = []
            while i < len(lines) and (m := re.match(r"(?:[-*]|\d+\.) +(.*)", lines[i])):
                items.append({"type": "listItem", "content": [{"type": "paragraph", "content": md_inline(m.group(1))}]})
                i += 1
            blocks.append({"type": "orderedList" if ordered else "bulletList", "content": items})
        else:
            para = []
            while i < len(lines) and lines[i].strip() and not re.match(r"```|#{1,6} |[-*] |\d+\. ", lines[i]):
                if para:
                    para.append({"type": "hardBreak"})
                para.extend(md_inline(lines[i]))
                i += 1
            blocks.append({"type": "paragraph", "content": para})
    return {"type": "doc", "version": 1, "content": blocks}

FIELD_WORDS = {"summary": "summary", "description": "description", "priority": "priority", "labels": "labels",
               "duedate": "due date"}


def back_text(entry):
    """What undoing the entry will do, for the question the pane asks first; empty when it cannot be undone."""
    undo, key = entry.get("undo") or {}, entry.get("key")
    kind = undo.get("kind")
    # Jira is read first either way: a write changed since, or one that never arrived, is left alone.
    first = "Jira never answered this write: Undo first checks whether it arrived. " if entry.get("unconfirmed") else ""
    if kind == "comment":
        return first + f"Deletes the comment this posted on {key}, unless it was edited since. Nothing else on the card changes."
    if not entry.get("written"):
        # Logged before writes recorded their values: nothing says whether the card changed since.
        return ""
    if kind == "move":
        return first + f'Moves {key} back to "{undo.get("status")}", through a transition Jira offers now.'
    if kind == "assign":
        return first + (f"Leaves {key} unassigned again." if undo.get("accountId") is None
                        else f"Assigns {key} back to {undo.get('name')}.")
    if kind == "edit" and isinstance(undo.get("fields"), dict) and undo["fields"]:
        parts = []
        for name, old in undo["fields"].items():
            word = FIELD_WORDS.get(name, name)
            if name == "summary":
                parts.append(f'{word} "{old}"')
            elif name == "labels":
                parts.append(f"{word} {', '.join(old or []) or 'none'}")
            elif name == "duedate":
                parts.append(f"{word} {old or 'none'}")
            else:
                parts.append(f"the old {word}")
        return first + f"Puts back on {key}: {'; '.join(parts)}."
    return ""


def local_time(at):
    try:
        return datetime.fromisoformat(at.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %H:%M")
    except (ValueError, AttributeError):
        return str(at)[:16].replace("T", " ")


def sending(entry):
    """Whether an unconfirmed write may simply be on its way still: it was logged under a minute ago."""
    try:
        sent = datetime.fromisoformat(str(entry.get("at")).replace("Z", "+00:00"))
    except ValueError:
        return False
    return bool(entry.get("unconfirmed")) and 0 <= (now() - sent).total_seconds() < SENDING_S


def activity_view(log, limit=200):
    """The log for the pane, newest first; `back` says what Undo would do and is empty when there is nothing to
    undo; `unconfirmed` marks a write whose reply never came, `sending` one that may still be on its way."""
    return [dict(id=e["id"], when=local_time(e.get("at")), key=str(e.get("key") or ""), kind=str(e.get("kind") or ""),
                 text=str(e.get("text") or "")[:400], by="agent" if e.get("by") == "agent" else "you",
                 undone=local_time(e["undone_at"]) if e.get("undone_at") else "", unconfirmed=bool(e.get("unconfirmed")),
                 sending=sending(e), back="" if e.get("undone_at") else back_text(e))
            for e in log.entries()[:limit]]


def dispatch(data):
    op = data["op"]
    if op == "activity":
        return activity_view(activity_log())
    if op == "memory":
        # Card notes in the vault: refreshed from Jira, committed, and their drafts returned.
        issues = Jira().overview()
        drafts, written = vault.sync(issues)
        warning = vault.commit(written, f"docs(jira): sync {len(written)} card notes from Jira")
        return {"drafts": drafts, "warning": warning, "vault": str(vault.root())}
    if op == "places":
        # Where an agent can work: the project folders on this computer, and the folders they are kept in.
        roots = places.roots(config().get("roots"))
        return {"roots": [r.as_posix() for r in roots], "folders": places.folders(roots)}
    if op == "github":
        return places.projects()
    if op == "clone":
        return {"folder": places.clone(data["repo"], data["folder"])}
    jira = Jira()
    if op == "assigned":
        return jira.assigned()
    if op == "board":
        # The pane: every issue of the account with its comments, and where each sits on the project's board.
        issues = jira.overview()
        _, written = vault.sync(issues)
        vault.commit(written, f"docs(jira): sync {len(written)} card notes from Jira")
        for issue in issues:
            issue["note"] = str(vault.note_path(issue["key"]))
        project = data.get("project")
        return {"site": jira.site, "me": jira.me().get("displayName") or "", "issues": issues,
                "board": jira.board(issues, project if isinstance(project, str) else None)}
    if op == "offered":
        # The statuses the issue can go to from where it is, for its sheet's status menu.
        return jira.offered(jira.owned(data)["key"])
    if op == "move":
        # The pane's own move: a card dropped on a column (`statuses`), or a status picked on the sheet (`to`).
        statuses, to = data.get("statuses"), data.get("to")
        if not isinstance(statuses, list) and not (isinstance(to, str) and to):
            raise UserError("The move names no status and no column.")
        return jira.move(data, to if isinstance(to, str) else None,
                         [str(s) for s in statuses] if isinstance(statuses, list) else None)
    if op == "brief":
        # What an agent handed this card starts from: the card as Jira has it now, not the board's one-line title.
        found = jira.read(data["key"])
        folder = data.get("folder") or ""
        return {"key": found["key"], "title": found["summary"],
                "brief": issue_brief(found, folder, agent_writes(), places.project_of(folder), data.get("note") or "")}
    if op == "transitions":
        issue = jira.owned(data)
        if issue["status"] != data["before"]:
            raise UserError(f"{issue['key']} changed in Jira. Run 'Refresh from Jira' first.")
        return jira.transitions(issue, data["lane"])
    if op == "change":
        return jira.change(data)
    if op == "comment":
        added = jira.comment(data)
        vault.clear_draft(data["key"], data["text"])
        return added
    if op == "undo":
        return {"text": jira.undo(data["id"])}
    raise UserError("Unknown Todo operation.")


def main():
    try:
        print(json.dumps({"data": dispatch(json.load(sys.stdin))}, ensure_ascii=True))
    except (UserError, places.PlaceError) as exc:
        print(json.dumps({"error": str(exc)}))
    except (ValueError, TypeError, KeyError, OSError) as exc:
        print(json.dumps({"error": f"Todo · Jira: could not read the data ({type(exc).__name__})."}))


if __name__ == "__main__":
    main()
