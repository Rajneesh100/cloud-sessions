---
description: Restore your backed-up sessions (and optionally your workspace repos) onto this machine
argument-hint: "[--map <key>=<path> ...]"
allowed-tools: Bash(cloud-sessions:*), Bash(gh auth status:*)
---

Restore the user's cloud-sessions backup onto this machine.

1. If `cloud-sessions status` says "not set up", run the `/cloud-sessions:setup` steps first. Setup fetches the data key from the user's private vault repo using their `gh` login.
2. Run `cloud-sessions restore --plan $ARGUMENTS`. It prints one row per project: old folder, proposed new folder, and the rule used. Under each project it lists the git repos that were in that folder on the old machine, with their branch and remote. It also notes repos that had unpushed commits or uncommitted changes, which cannot be recreated.
3. Show the user the table. Ask with AskUserQuestion:
   - whether the folders are right. For any project they want elsewhere, collect the absolute path and pass `--map <key>=<path>` (the key is shown in each row).
   - whether to clone the listed repos into those folders. If yes, add `--clone`. Cloning uses the machine's git credentials and falls back to the `gh` login for GitHub repos.
4. Run `cloud-sessions restore --apply [--clone] [--map ...]` with the confirmed options. This can take a few minutes, so use a long Bash timeout.
5. Report what was restored and cloned, including any "never pushed" notes. If `settings.json.restored` was written, offer to merge it into `~/.claude/settings.json` after showing a diff (paths in hooks or statusLine may need fixing). Tell them to `cd` into a project folder and use `/resume` to continue an old session.
