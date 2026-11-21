# cloud-sessions

A Claude Code plugin that backs up every local Claude Code session (transcripts, subagent logs, memory, plans, todos, settings, skills, agents, commands, CLAUDE.md) to **your own private GitHub repo**. The backup is **encrypted**, and each push stays small. On a new machine you sign in with `gh auth login`, run `/cloud-sessions:restore`, and `/resume` works as before.

> Status: in development (M0/M1). See [docs/PLAN.md](docs/PLAN.md) for the plan and [docs/DESIGN.md](docs/DESIGN.md) for the full design.

## How it works

- Claude Code hooks start a small background worker. The worker batches changes and pushes them to `<you>/claude-sessions-data`, one branch per machine.
- Only the **new bytes** of each transcript are pushed, gzipped and encrypted (AES-256-CTR + HMAC-SHA256). A typical turn costs about 6–15 KB.
- The data key lives in a second private repo, `<you>/claude-sessions-vault`. Your GitHub login is the only thing you need to restore. There is no passphrase to lose.
- Deletions are never synced, so Claude Code's 30-day cleanup can't erase your backup.

This is **backup + restore**, not real-time two-way sync between two machines that are both in use.

## Requirements

`bash`, `git`, `openssl`, `ssh` (all bundled with Git for Windows, macOS and Linux), plus the `gh` CLI for setup and restore.

## Recommended right now

Claude Code deletes transcripts older than 30 days by default. Add this to `~/.claude/settings.json`:

```json
"cleanupPeriodDays": 3650
```
