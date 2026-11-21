---
description: Pause background backup (for example before pasting something sensitive)
allowed-tools: Bash(cloud-sessions:*)
---

Run `cloud-sessions pause` and report the result in one line. Tell the user that `/cloud-sessions:resume` starts it again. While paused nothing is uploaded, but the local transcript still has everything, and it will be backed up after resuming.
