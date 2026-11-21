# cloud-sessions

Lose your laptop, keep your Claude Code sessions.

cloud-sessions is a Claude Code plugin. It quietly backs up every local session to **your own private GitHub repo**, encrypted. Each turn adds only a few KB. On a new machine (even a different OS or username) you sign in to GitHub, run one command, and `/resume` works exactly as before.

**What is backed up:**
- transcripts and subagent logs
- per-project memory
- plans, todos
- a manifest of the git repos in each project folder (so restore can clone them back)
- `settings.json`, `CLAUDE.md`, keybindings, agents, commands, skills, output styles
- your plugin marketplaces list

## Install

```bash
gh auth login                                        # once per machine (browser sign-in)
claude plugin marketplace add Rajneesh100/cloud-sessions
claude plugin install cloud-sessions@cloud-sessions
```

Then, inside Claude Code:

```
/cloud-sessions:setup
```

Setup does five things:
1. Creates two **private** repos: `<you>/claude-sessions-data` (encrypted backup) and `<you>/claude-sessions-vault` (the key).
2. Adds an SSH deploy key for this machine.
3. Uploads the first backup.
4. From then on, backs up in the background after every turn.
5. Turns on a 5-minute background timer, so **every** Claude Code chat is backed up: terminal, VS Code or JetBrains panel, desktop app, and chats opened before the plugin was installed.

**Also do this:** Claude Code deletes sessions older than 30 days. Add this to `~/.claude/settings.json`:

```json
"cleanupPeriodDays": 3650
```

## New machine

```bash
gh auth login
claude plugin marketplace add Rajneesh100/cloud-sessions
claude plugin install cloud-sessions@cloud-sessions
```

```
/cloud-sessions:setup      # finds your existing backup and fetches the key from the vault
/cloud-sessions:restore    # shows where each project and repo will go, asks you, then restores (and clones repos)
```

Restore puts each project under the same path relative to your new home folder, if that folder exists (for example `/Users/raj/code/app` → `C:\Users\raj\code\app`). Otherwise it uses `~/restored/<name>`, and you can override any row with `--map`. Restore never overwrites a longer or different local file.

**Workspace repos too.** For every project folder, cloud-sessions records the git repos inside it: path, branch, commit and remotes. On restore it can `git clone` them all back into place on the same branch. Commits that were never pushed, and uncommitted changes, can't be recreated, so restore lists them.

## Commands

| Command | What it does |
|---|---|
| `/cloud-sessions:status` | last push, unpushed commits, warnings |
| `/cloud-sessions:sync` | back up now and wait |
| `/cloud-sessions:verify` | check the backup is byte-identical to local files |
| `/cloud-sessions:pause` / `resume` | stop or start background backup |
| `/cloud-sessions:schedule` | turn the 5-minute timer `on` or `off`, or show its `status` |
| `/cloud-sessions:restore` | restore onto this machine |

The same commands work in a terminal as `cloud-sessions <command>` (the script is `bin/cloud-sessions`).

## How it works

- Hooks (`Stop`, `UserPromptSubmit`, `SubagentStop`, `PreCompact`, `SessionStart`, `SessionEnd`) only touch a marker file and start a background worker if one isn't running. **Nothing blocks your turn.**
- **Every chat, from any window.** All Claude Code windows (terminal, IDE panels, desktop app) write to the same `~/.claude/projects`, and each sync covers all of it, not just the chat that fired the hook. A per-user timer runs `cloud-sessions tick` every 5 minutes as a safety net: a Windows scheduled task (hidden, also on battery), a macOS LaunchAgent, or a cron line on Linux. It catches chats whose hooks never ran, and when nothing changed it exits in well under a second.
- The worker waits for 10 s of quiet (at most 60 s), then for each changed transcript encrypts **only the new bytes** as an immutable chunk. It makes one commit with `git fast-import` and pushes its own branch `m/<machine-id>`.
- **Typical cost per turn:** a 4–9 KB turn becomes a 1–4 KB pack plus SSH overhead.
- **Nothing is ever deleted from the backup.** Local cleanup, deleted sessions and rewritten files all keep their old versions.
- **Requirements:** `bash`, `git`, `openssl`, `gzip`, `ssh` (all included with Git for Windows, macOS and Linux) and `gh` for setup and restore.

This is **backup + restore**. It is not live two-way sync between two machines that are both in use.

See [SECURITY.md](SECURITY.md) for the threat model, [FORMAT.md](FORMAT.md) for the repo format, and [docs/](docs/) for the plan, design and research.

## Development

```bash
bash tests/run.sh        # end-to-end tests in a sandbox under ./.tmp (file:// remotes)
```

Claude Code runs an installed **copy** of the plugin, not this folder. After changing the code, refresh the copy (then start a new chat):

```bash
claude plugin marketplace update cloud-sessions && claude plugin update cloud-sessions@cloud-sessions
```
