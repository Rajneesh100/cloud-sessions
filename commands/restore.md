---
description: Restore your backed-up sessions onto this machine
argument-hint: "[--map <key>=<path> ...]"
allowed-tools: Bash(cloud-sessions:*), Bash(gh auth status:*)
---

Restore the user's cloud-sessions backup onto this machine.

1. If `cloud-sessions status` says "not set up", run `/cloud-sessions:setup` steps first (it fetches the data key from the user's private vault repo using their `gh` login).
2. Run `cloud-sessions restore --plan $ARGUMENTS`. It prints one row per project: old folder, proposed new folder, and the rule used.
3. Show the user the table and ask with AskUserQuestion whether the folders are right. For any project they want elsewhere, collect the absolute path and pass `--map <key>=<path>` (the key is shown in each row).
4. Run `cloud-sessions restore --apply` with the confirmed `--map` options.
5. Report what was restored. If `settings.json.restored` was written, offer to merge it into `~/.claude/settings.json` after showing a diff (paths in hooks or statusLine may need fixing). Tell them to `cd` into a project folder and use `/resume` to continue an old session.
