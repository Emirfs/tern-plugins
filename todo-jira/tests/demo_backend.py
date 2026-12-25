"""The pane's backend over a made-up Jira, for the headless scenarios and the README's screenshot.

`TERN_TODO_BACKEND=tests/demo_backend.py` makes the plugin run this file instead of `backend.py`. Everything
`backend.py` does runs as it is (the board, the moves, the comments, the log, the card notes); only the HTTP
requests are answered, by `fake_jira.IssueServer`, from issues kept in the plugin's data folder, so a move is
still there at the next read. The card notes go to a folder beside them, never to a real vault. One run at a
time reads and writes those issues: the pane starts a process per operation, and two moves may overlap.
"""
import json
import os
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent))
import activity
import backend
import fake_jira
from backend import md_to_adf
from fake_jira import ME

fake_jira.STATUSES.update({"5": ("In Review", "indeterminate"), "9": ("Done", "done")})
fake_jira.PRIORITIES.update({"1": "Highest", "4": "Low"})
fake_jira.PROJECTS.update({"DEMO": "Thermostat firmware", "OPS": "Operations"})

FLOW = {"1": [("11", "Start", "3")], "3": [("21", "Send to review", "5"), ("22", "Stop", "1")],
        "5": [("31", "Approve", "9"), ("32", "Rework", "3")], "9": [("41", "Reopen", "3")]}
# Where an agent could work, for the picker of Hand to agent: folders made beside the issues, shown as if they
# were under C:/work so that no picture names a real folder, and a made-up GitHub account. Nothing is cloned and
# `gh` is never started.
CLONES = ("example/thermostat", "example/bench-tools", "example/release-notes")
GITHUB = [dict(name="example/thermostat", about="Firmware of the room thermostat", private=True),
          dict(name="example/ota-server", about="Serves firmware images to the boards", private=True),
          dict(name="example/display-fonts", about="Bitmap fonts for the display", private=False)]


def make_places(root):
    for repo in CLONES:
        (root / repo / ".git").mkdir(parents=True, exist_ok=True)
        (root / repo / ".git/config").write_text(f'[remote "origin"]\n\turl = https://github.com/{repo}.git\n', encoding="utf-8")
    scan = backend.places.folders
    backend.places.roots = lambda given: [root]
    backend.places.folders = lambda under: [dict(f, path=f["path"].replace(root.as_posix(), "C:/work")) for f in scan(under)]
    backend.places.projects = lambda: GITHUB

    def refuse(repo, folder):
        raise backend.places.PlaceError("The sample account clones nothing.")
    backend.places.clone = refuse


BOARD = dict(id=7, name="DEMO board", type="scrum", project="DEMO",
             columns=[("To Do", ["1"]), ("In Progress", ["3"]), ("In Review", ["5"]), ("Done", ["9"])],
             sprints={31: dict(name="Sprint 12", startDate="2026-12-14T08:00:00.000Z", endDate="2026-12-28T08:00:00.000Z",
                               keys=["DEMO-151", "DEMO-142", "DEMO-137", "DEMO-155", "DEMO-158", "DEMO-133", "DEMO-149",
                                     "DEMO-128", "DEMO-120"])})


def issue(number, summary, status, kind="Task", priority="3", labels=(), due=None, parent=None, description="",
          assignee=ME, resolved=None, updated="2026-12-20T10:00:00.000+0000"):
    return dict(id=str(10000 + number), summary=summary, status=status, issuetype=kind, priority=priority,
                labels=list(labels), duedate=due, parent=parent, assignee=assignee, resolved=resolved, updated=updated,
                description=md_to_adf(description) if description else None, comments=[])


def seed(server):
    server.flow = FLOW
    server.software = [BOARD]
    server.issues = {
        "DEMO-100": issue(100, "Over-the-air updates", "3", "Epic", assignee="acct-dana"),
        "DEMO-151": issue(151, "Wi-Fi reconnect loop after a router restart", "3", "Bug", "1", ["wifi", "field"], "2026-12-23",
                          description="After the router restarts the board joins, drops after 20 s and joins again.\n\n"
                                      "- Seen on three boards in the field\n- Not seen on the bench with the same router"),
        "DEMO-142": issue(142, "Retry the OTA download when the link drops", "3", "Story", "2", ["ota"], "2026-12-29", "DEMO-100",
                          "The download stops for good when the link drops once.\n\n**Done when**\n\n"
                          "- a dropped link is retried three times, 5 s apart\n- the display says what it is doing\n"
                          "- a failed update leaves the running image untouched"),
        "DEMO-137": issue(137, "Show the firmware version on the display", "1", "Task", "3", ["display"]),
        "DEMO-155": issue(155, "Unit tests for the retry timer", "1", "Sub-task", "3", [], None, "DEMO-142"),
        "DEMO-158": issue(158, "Measure flash wear after 1,000 updates", "1", "Task", "4", ["ota", "bench"], "2027-01-08"),
        "DEMO-133": issue(133, "Signal strength in the status reply", "5", "Story", "3", ["wifi"]),
        "DEMO-149": issue(149, "Write the release notes for 0.9", "5", "Task", "4"),
        "DEMO-128": issue(128, "Display flickers at low brightness", "9", "Bug", "2", ["display"], resolved="2026-12-18T15:00:00.000+0000"),
        "DEMO-120": issue(120, "Bench test: 48 h soak", "9", "Task", "3", ["bench"], resolved="2026-12-16T11:00:00.000+0000"),
        "DEMO-160": issue(160, "Factory reset from the display menu", "1", "Story", "3", ["display"]),
        "DEMO-161": issue(161, "Bluetooth provisioning spike", "1", "Task", "4"),
        "DEMO-163": issue(163, "Clean up the build warnings", "1", "Task", "4"),
        "OPS-12": issue(12, "Renew the signing certificate", "1", "Task", "2", [], "2027-01-15"),
    }
    server.add_comment("DEMO-142", "acct-dana", "The bench router drops the link on purpose every ten minutes now, use it for this.",
                       "2026-12-17T09:12:00.000+0000")
    server.add_comment("DEMO-142", ME, "Retry works on the bench: three drops in a row, the fourth attempt finished the download.\n\n"
                                       "Still open: the display text while it waits.", "2026-12-19T16:40:00.000+0000")
    server.add_comment("DEMO-133", "acct-dan", "Reviewed, one question about the unit in the reply.", "2026-12-20T08:05:00.000+0000")
    server.add_comment("DEMO-151", "acct-dana", "Two more reports from the field this morning.", "2026-12-21T07:30:00.000+0000")


def main():
    data = backend.data_dir()
    data.mkdir(parents=True, exist_ok=True)
    os.environ["TERN_HAFIZA_DIR"] = str(data / "vault")
    make_places(data / "projects")
    kept = data / "demo-jira.json"
    with open(data / "demo-jira.lock", "a+b") as lock:
        activity._lock(lock)
        try:
            server = fake_jira.IssueServer(data)
            seed(server)
            if kept.is_file():
                saved = json.loads(kept.read_text(encoding="utf-8"))
                server.issues, server.comment_ids = saved["issues"], saved["comment_ids"]
            backend.Jira = lambda by="you": server
            try:
                backend.main()
            finally:
                kept.write_text(json.dumps({"issues": server.issues, "comment_ids": server.comment_ids}), encoding="utf-8")
        finally:
            activity._unlock(lock)


if __name__ == "__main__":
    main()
