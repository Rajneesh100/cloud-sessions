---
description: Turn the background timer on or off. It backs up every Claude Code chat (terminal, IDE panel, desktop app) every 5 minutes, even when hooks don't fire
argument-hint: "[on | off | status]"
allowed-tools: Bash(cloud-sessions:*)
---

Run `cloud-sessions schedule ${ARGUMENTS:-status}` and report the result in one line.

The timer is a per-user OS job: a Windows scheduled task, a macOS LaunchAgent, or a cron line on Linux. It runs `cloud-sessions tick`, which does nothing unless a chat changed since the last backup. It catches chats where the plugin's hooks never ran: sessions opened before the plugin was installed, or Claude Code windows that don't load plugins. Setup turns it on by default.
