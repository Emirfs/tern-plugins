"""Stand-in for the vault's MCP server, for the pane's scenario and the README's screenshots: answers the pane's
one `memory_search` call with the made-up notes that hold every word of the query."""
import json
import sys

NOTES = [
    ("projects/ota-updater.md", "OTA updater", "Firmware downloads that survive a dropped link; block-level resume since 0.9."),
    ("jira/DEMO-142.md", "Retry the OTA download when the link drops", "In review: three retries, 5 s apart, then the running image stays."),
    ("cards/lesson/ota-power-cut-c-0421.md", "An OTA image needs its hash before the reboot", "A power cut left half an image marked as good."),
    ("devices/bench.md", "Bench", "The board on the desk: OTA target of every nightly build."),
    ("daily/2026-12-18.md", "2026-12-18", "OTA soak test ran 48 h without a failed block."),
    ("projects/status-page.md", "Status page", "Shows each board's firmware version, signal and last word."),
]

if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    call = json.loads(sys.stdin.readline())
    words = call["params"]["arguments"]["query"].lower().split()
    found = [f"- {path} · {title} — {summary}" for path, title, summary in NOTES
             if all(word in f"{path} {title} {summary}".lower() for word in words)]
    text = "\n".join(found) or "No notes match."
    print(json.dumps({"jsonrpc": "2.0", "id": call["id"], "result": {"content": [{"type": "text", "text": text}], "isError": False}}))
