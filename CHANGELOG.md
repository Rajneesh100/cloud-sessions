# Changelog

## 0.3.5
- Plugin icon (`.claude-plugin/icon.png`).
- `plugin.json` declares the hosts the plugin contacts: `github.com` and `api.github.com`.
- The marketplace manifest has a description.
- Tests: T20 no longer uses `sed -i`, so the suite passes on macOS.

## 0.3.4
- `/cloud-sessions:schedule off` now really turns the timer off: the argument was not passed through before.
- Passwords or tokens inside git remote URLs (`https://user:token@host/...`) are never recorded in the workspace list.
- A new machine is put on hold before the timer is created, so it can never back itself up before restore.
- `setup --key-file` checks the recovery code against the backup before storing it, accepts the saved `recovery-code` output as is, and works on an emptied vault.
- On macOS the timer never looks inside project folders, so no privacy prompts.
- Clearer README and CLAUDE.md: Windows PowerShell commands, lost-laptop steps, what stays visible without the key.

## 0.3.3
- `setup --key-file` takes a recovery code, for when the vault repo is lost.
- `/cloud-sessions:resume` command.
- An older copy of the plugin never replaces a newer background worker.
- Simpler README, `CLAUDE.md` setup guide for Claude agents, MIT license.

## 0.3.2
- Files whose full path is over 260 characters are backed up on Windows. They were silently skipped before; this mostly affected Claude desktop app chats.
- Restore keeps original chat dates when the restored settings already raise `cleanupPeriodDays`.
- `tests/drill.sh`: restore your real backup onto a pretend new machine and compare every file.

## 0.3.1
- The installed plugin includes the `/cloud-sessions:schedule` command.

## 0.3.0
- Every chat is backed up, even where hooks don't fire, by a 5-minute background timer: a Windows scheduled task, macOS LaunchAgent, or cron. `/cloud-sessions:schedule`.

## 0.2.0
- Workspace repos: restore can `git clone` the repos that lived in each project folder (`--clone`).
- 33 fixes from an independent review.

## 0.1.0
- First version: encrypted, append-only backup of Claude Code sessions to a private GitHub repo; restore with path remapping.
