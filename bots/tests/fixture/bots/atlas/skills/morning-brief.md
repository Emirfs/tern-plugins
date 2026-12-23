---
name: morning-brief
description: "Write the weekday morning brief of what needs the owner today."
---

1. List the Jira cards assigned to the owner that changed since yesterday (`jira_issue` for each key).
2. Ask the boxes server for boxes with a fault or without a heartbeat.
3. List the owner's open pull requests and the ones that wait on the owner's review.
4. Write two parts, **Needs you today** and **Can wait**, a line per item, and send them with `tell`.

Pitfalls:

- A card that only got a comment from a bot did not change.
- A box that came back by itself goes under Can wait.
