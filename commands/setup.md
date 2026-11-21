---
description: Set up cloud-sessions, an encrypted backup of your Claude Code sessions to your private GitHub repo
argument-hint: "[--repo owner/name] [--vault owner/name]"
allowed-tools: Bash(cloud-sessions:*), Bash(gh auth status:*)
---

Set up cloud-sessions for the user.

1. Run `gh auth status`. If the user is not logged in, tell them to run `gh auth login` in their own terminal (it opens a browser) and stop.
2. Run `cloud-sessions setup $ARGUMENTS`. It creates two private repos if they do not exist (`<user>/claude-sessions-data` for the encrypted backup, `<user>/claude-sessions-vault` for the key). It adds an SSH deploy key for this machine and uploads the first backup.
3. Report the result in plain words:
   - If it says an existing backup was found, this is a new machine. Offer to run `/cloud-sessions:restore`.
   - If it says it could not create the background timer, offer to run `cloud-sessions schedule on` again. Without the timer only chats that loaded the plugin are backed up.
   - If it printed a NOTE about two-factor authentication, explain that setup couldn't check it (a default gh login can't see it); it does not mean 2FA is off. Ask them to confirm at https://github.com/settings/security, since their GitHub login is what unlocks the backup.
   - Recommend adding `"cleanupPeriodDays": 3650` to `~/.claude/settings.json` if it is not already set, so Claude Code stops deleting old sessions locally. Ask before editing that file.
   - Mention that `cloud-sessions recovery-code`, run in their own terminal, prints a recovery key they can keep in a password manager. Never print it in the chat yourself.
