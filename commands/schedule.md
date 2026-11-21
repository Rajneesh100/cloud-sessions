---
description: Turn the 5-minute background timer on or off. It backs up every Claude Code chat (terminal, IDE panel, desktop app), even where hooks don't fire
argument-hint: "on | off | status"
allowed-tools: Bash(cloud-sessions:*)
---

The user's argument is: "$ARGUMENTS"

Run `cloud-sessions schedule on`, `cloud-sessions schedule off` or `cloud-sessions schedule status` to match that argument. Use `status` if it is empty. Report the result in one line.

The timer is a per-user OS job: a Windows scheduled task, a macOS LaunchAgent, or a cron line on Linux. It runs `cloud-sessions tick`, which does nothing unless a chat changed since the last backup. It catches chats where the plugin's hooks never ran: sessions opened before the plugin was installed, or Claude Code windows that don't load plugins. Setup turns it on by default.
