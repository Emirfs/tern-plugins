"""Stand-in for the vault's `.tools/inbox.py`, for the pane's scenario and the README's screenshots: made-up
suggestions and a made-up note for today. It keeps nothing: accepting and rejecting are refused."""
from datetime import datetime
import json
import sys

DAY = datetime.now().strftime("%Y-%m-%d")
FILE = f"inbox/{DAY.replace('-', '')}-"
ITEMS = [
    dict(file=FILE + "091502-projects-ota-updater-decision.md", target="projects/ota-updater", kind="decision", when=f"{DAY} 09:15",
         text="OTA downloads resume block by block; every block is verified before it is written to flash.",
         why="How downloads resume decides the flash layout for every later release, so it belongs in the project's decisions.",
         source="commit:4f2a9c1"),
    dict(file=FILE + "104733-projects-status-page-lesson.md", target="projects/status-page", kind="lesson", when=f"{DAY} 10:47",
         text="Read the firmware version from the image header, not from the file name.",
         why="A renamed image showed the wrong version for a day.", source="session:example"),
    dict(file=FILE + "112008-rules-rule.md", target="rules", kind="rule", when=f"{DAY} 11:20",
         text="Run the hardware-in-the-loop suite before a release tag.", why="Two releases were tagged with a red bench.",
         source="jira:DEMO-120"),
]
TODAY = f"""# {DAY}

## Done

- OTA updater: block-level resume works on the bench (DEMO-142)
- Status page: firmware version read from the image header

## Open

- Power-cut test during a block write
- Pairing guide for installers (DEMO-129)
"""

if __name__ == "__main__":
    answers = {"list": ITEMS, "today": {"path": f"daily/{DAY}.md", "text": TODAY}}
    command = sys.argv[1] if len(sys.argv) > 1 else "list"
    print(json.dumps({"data": answers[command]} if command in answers else {"error": "The sample vault keeps nothing."}))
