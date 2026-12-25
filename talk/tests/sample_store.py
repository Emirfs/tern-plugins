"""Made-up threads for the pane's scenario and the README's screenshot (`threads.txt`): writes the message store
into the data folder a headless Tern gives the plugin (`plugins load`), as `lib/store.luau` keeps it."""
import json
from pathlib import Path
import tempfile
import time

RATE = "More than 6 messages in a minute between these two agents."
NAMES = {"pane:1": "ota-server", "pane:2": "thermostat", "pane:3": "release-notes", "bot:atlas": "atlas"}
# Minutes ago, sender, receiver, text; the threads one after the other, each oldest first.
THREADS = [
    [(94, "pane:3", "bot:atlas", "Which cards went into 0.9? I have DEMO-128 and DEMO-120."),
     (92, "bot:atlas", "pane:3", "Those two and DEMO-133. DEMO-149 is still in review, leave it out.")],
    [(41, "owner", "pane:1", "The bench router is free until 15:00.")],
    [(3.9, "pane:2", "pane:1", "Which port does the dev server use? The board gets no answer on 8080."),
     (3.8, "pane:1", "pane:2", "It is **8443** since this morning: plain HTTP is gone. Ask for `GET /manifest.json` first."),
     (3.6, "pane:2", "pane:1", "The manifest arrives."),
     (3.5, "pane:1", "pane:2", "Then the image, in blocks of 4 KB with a `Range` header."),
     (3.3, "pane:2", "pane:1", "The image arrives and its hash matches. One block came twice after a dropped link."),
     (3.2, "pane:1", "pane:2", "That is on purpose: write it over the first one.")],
]
HELD = (3.1, "pane:2", "pane:1", "Done. Shall I cut the link in the middle of a block next?")


def rows(now):
    out = []

    def add(ago, thread, **fields):
        out.append({"id": len(out) + 1, "at": now - int(ago * 60000), "thread": thread, "kind": "message", "state": "delivered", **fields})

    def message(ago, sender, receiver, text, **fields):
        sides = {"from": NAMES.get(sender, sender), "to": NAMES[receiver], "to_agent": receiver}
        if sender != "owner":
            sides["from_agent"] = sender
        add(ago, "|".join(sorted((sender, receiver))), text=text, **sides, **fields)

    for thread in THREADS:
        for entry in thread:
            message(*entry)
    message(*HELD, state="held", note=RATE)
    add(HELD[0], "|".join(sorted(HELD[1:3])), kind="notice", to="", note="held:rate", **{"from": "talk"},
        text=f"Talk held this conversation: {RATE} It goes on when the owner lets it.")
    return out


if __name__ == "__main__":
    data = Path(tempfile.gettempdir()) / "tern-plugins-load/data/talk"
    data.mkdir(parents=True, exist_ok=True)
    for name in ("messages.jsonl.new", "state.json", "agents.json"):
        (data / name).unlink(missing_ok=True)
    lines = rows(int(time.time() * 1000))
    text = "".join(json.dumps(line) + "\n" for line in [*lines, {"rows": len(lines)}])
    (data / "messages.jsonl").write_text(text, encoding="utf-8", newline="\n")
