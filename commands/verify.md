---
description: Check that the backup matches your local sessions byte for byte
allowed-tools: Bash(cloud-sessions:*)
---

Run `cloud-sessions verify` and report the summary line. If there are mismatches or never-sync violations, list them and suggest `cloud-sessions sync --wait` followed by another verify.
