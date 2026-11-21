---
description: Pause or resume background backup (for example before pasting something sensitive)
argument-hint: "[resume]"
allowed-tools: Bash(cloud-sessions:*)
---

If the argument is "resume", run `cloud-sessions resume`. Otherwise run `cloud-sessions pause`. Report the result in one line. Note: while paused nothing is uploaded, but the local transcript still contains everything; it will be backed up after resuming.
