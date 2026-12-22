"""Jira tools for agents, served over MCP stdio: read an issue, comment, move it through one of Jira's
transitions, assign it, edit its summary, description, priority or labels. Only issues assigned to the token's
account can be read or written. Approval belongs to the engine that calls: a call that arrives runs, unless
the owner turned agent writes off (`agent_writes` in the plugin's config.json). Every write lands in the
activity log, where the Jira pane can undo it. No tool deletes or archives an issue.
"""
import functools
import re

import backend
from backend import UserError
from mcp_stdio import Server, ToolError

RULES = (
    "jira_issue reads the user's Jira issues; jira_comment, jira_transition, jira_assign and jira_edit write to "
    "them in the user's name. Each write is shown to the user, who can undo it. Write only what the work or the "
    "user calls for: keep comments short and factual, never repeat one that is already there, and do not "
    "reassign an issue or rewrite its description unasked. Nothing deletes or archives an issue."
)

server = Server("jira", "0.3.0", instructions=RULES)

KEY = {"type": "string", "description": "The issue key, e.g. ABC-12. Only issues assigned to the user are allowed."}
SUMMARY_MAX = 255  # the longest summary Jira takes
COMMENTS = 8       # comments an agent reads with an issue: the most recent ones


def connect():
    """The Jira client of one call; the address and the token file are read anew, so a change needs no restart."""
    return backend.Jira(by="agent")


def tool(name, description, properties, required):
    def register(fn):
        @functools.wraps(fn)
        def run(**arguments):
            try:
                return fn(**arguments)
            except UserError as exc:
                raise ToolError(str(exc)) from None
        return server.tool(name, description, properties, required)(run)
    return register


def text_of(value, name):
    if not isinstance(value, str):
        raise ToolError(f'"{name}" must be a string.')
    return value


def issue_key(given):
    key = text_of(given, "key").strip().upper()
    if not backend.KEY.fullmatch(key):
        raise ToolError(f'"{given}" is not a Jira issue key, e.g. ABC-12.')
    return key


def writing(would):
    """Agent writes are the owner's to switch off: the call then says what it would have done and sends nothing."""
    if not backend.agent_writes():
        raise ToolError("The owner turned agent writes to Jira off (agent_writes in the plugin's config.json), "
                        f"so nothing was sent. This call would have done: {would}")


def transition_line(transition):
    return f"{transition['name']} → {transition['to']}"


@tool("jira_issue",
      "Read a Jira issue: summary, status, type, priority, assignee, labels, link, description, the most recent "
      "comments (Markdown) and the transitions Jira allows from its status now. Changes nothing.",
      {"key": KEY}, ["key"])
def jira_issue(key):
    jira = connect()
    found = jira.read(issue_key(key))
    offered = jira.offered(found["key"])
    head = [
        f"{found['key']}: {found['summary']}",
        f"Status: {found['status']} · Type: {found['issueType']}"
        + (f" · Priority: {found['priority']}" if found["priority"] else "")
        + (f" · Assignee: {found['assignee']}" if found["assignee"] else " · Unassigned"),
        *([f"Labels: {', '.join(found['labels'])}"] if found["labels"] else []),
        f"Link: {found['url']}",
        f"Transitions: {'; '.join(map(transition_line, offered)) or 'none from this status'}",
    ]
    comments = [f"Comment by {c['author']}, {c['created'][:10]}:\n{c['body']}" for c in found["comments"][-COMMENTS:]]
    return "\n\n".join(["\n".join(head), f"Description:\n{found['description'] or '(none)'}",
                        *(comments or ["No comments yet."])])


@tool("jira_comment",
      "Post a comment on a Jira issue in the user's name. Markdown (paragraphs, lists, code, links, bold). It is "
      "logged where the user can delete it again.",
      {"key": KEY, "text": {"type": "string", "description": "The comment, in Markdown."}}, ["key", "text"])
def jira_comment(key, text):
    key = issue_key(key)
    text = text_of(text, "text").strip()
    if not text:
        raise ToolError("The comment is empty.")
    writing(f"comment on {key}:\n\n{text}")
    jira = connect()
    added = jira.comment({"key": key, "text": text})
    link = f"{jira.site}/browse/{key}?focusedCommentId={added['id']}"
    if not added["posted"]:
        return f"{key} already has this comment, so nothing was posted: {link}"
    return f"Posted the comment on {key}: {link}"


@tool("jira_transition",
      "Move a Jira issue to another status through one of the transitions Jira allows now (jira_issue lists them). "
      "It is logged where the user can move it back.",
      {"key": KEY, "to": {"type": "string",
                          "description": 'The status to move to, or the transition\'s name, e.g. "In Progress".'}},
      ["key", "to"])
def jira_transition(key, to):
    key = issue_key(key)
    to = text_of(to, "to").strip()
    if not to:
        raise ToolError("Say where to: a status or a transition's name.")
    writing(f'move {key} to "{to}"')
    moved = connect().move({"key": key}, to)
    if not moved["written"]:
        return f"{key} is already in {moved['to']}; nothing was changed."
    return f"Moved {key} to {moved['to']}."


@tool("jira_assign",
      'Assign a Jira issue: "me" for the user, a person\'s name or e-mail as Jira knows them, or "nobody" to leave '
      "it unassigned. It is logged where the user can assign it back.",
      {"key": KEY, "assignee": {"type": "string", "description": '"me", a name or e-mail, or "nobody".'}},
      ["key", "assignee"])
def jira_assign(key, assignee):
    key = issue_key(key)
    given = text_of(assignee, "assignee").strip()
    if not given:
        raise ToolError('Say who: "me", a name or e-mail, or "nobody".')
    who = None if given.lower() == "nobody" else given
    writing(f"leave {key} unassigned" if who is None else f"assign {key} to {who}")
    to = connect().assign({"key": key}, who)
    if not to["written"]:
        return f"{key} is already assigned to {to['name']}; nothing was changed."
    return f"{key} is unassigned now." if to["accountId"] is None else f"Assigned {key} to {to['name']}."


@tool("jira_edit",
      "Change a Jira issue's summary, description (Markdown, replaces the whole description), priority or labels "
      "(replaces the whole list). Give only what changes. It is logged where the user can put the old values back.",
      {"key": KEY,
       "summary": {"type": "string", "description": "The new one-line summary."},
       "description": {"type": "string", "description": "The new description, in Markdown."},
       "priority": {"type": "string", "description": 'A priority\'s name as the site has it, e.g. "High".'},
       "labels": {"type": "array", "items": {"type": "string"}, "description": "Every label the issue should have."}},
      ["key"])
def jira_edit(key, summary=None, description=None, priority=None, labels=None):
    key = issue_key(key)
    fields, would = {}, []
    if summary is not None:
        summary = re.sub(r"\s+", " ", text_of(summary, "summary")).strip()
        if not summary or len(summary) > SUMMARY_MAX:
            raise ToolError(f"A summary is one line of 1 to {SUMMARY_MAX} characters.")
        fields["summary"] = summary
        would.append(f'summary → "{summary}"')
    if priority is not None and text_of(priority, "priority").strip():
        fields["priority"] = priority.strip()
        would.append(f"priority → {fields['priority']}")
    if labels is not None:
        if not isinstance(labels, list) or not all(isinstance(label, str) for label in labels):
            raise ToolError('"labels" must be a list of strings.')
        labels = [label.strip() for label in labels if label.strip()]
        # Jira refuses a label with a space in it.
        if any(re.search(r"\s", label) for label in labels):
            raise ToolError("A Jira label has no spaces.")
        fields["labels"] = list(dict.fromkeys(labels))
        would.append(f"labels → {', '.join(fields['labels']) or 'none'}")
    if description is not None:
        fields["description"] = text_of(description, "description").strip()
        would.append(f"description →\n\n{fields['description'] or '(empty)'}")
    if not fields:
        raise ToolError("Nothing to change: give a summary, description, priority or labels.")
    writing(f"edit {key}: {', '.join(would)}")
    changed = connect().edit({"key": key}, fields)
    if not changed:
        return f"{key} already has these values from the earlier call Jira never answered; nothing was sent again."
    return f"Changed {key}'s {changed}."


if __name__ == "__main__":
    server.serve()
