# cloud-sessions

**Encrypted, automatic backup of your Claude Code chats to a private GitHub repo you own. Restore them on any machine.**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Version](https://img.shields.io/badge/version-0.3.4-informational)
![Claude Code plugin](https://img.shields.io/badge/Claude%20Code-plugin-d97757)
![Platforms](https://img.shields.io/badge/tested-Windows%2011-success)

Claude Code keeps every conversation only on your computer, in `~/.claude`, and deletes conversations older than 30 days. If the laptop dies, your chats, project memory and settings go with it.

cloud-sessions is a Claude Code plugin that backs all of that up in the background:
- **Encrypted:** your chats are encrypted before they leave your machine.
- **Small:** each reply adds a few kilobytes to the backup.
- **Restorable:** on a new laptop, one command brings everything back, and `/resume` picks up where you left off.

## Features

- **Automatic.** It backs up after every reply, plus a 5-minute safety-net timer. That covers the terminal, the VS Code panel, the desktop app, and sessions that were already open.
- **Private by design.** Your data lives in your own private GitHub repos, AES-256 encrypted, with the key kept in a separate repo. Setup refuses to use a public repo.
- **Low footprint.** Chats only grow, so each backup uploads only the new part, about 1–4 KB per reply. Nothing ever blocks your session.
- **Faithful restore.** Restored files are byte-identical to the originals and keep their dates. Restore maps each project to its new folder, and can `git clone` the repos that lived in your project folders.
- **Never loses history.** Deletions never propagate, so Claude Code's local cleanup can't erase the backup.
- **No extra software.** It needs only `bash`, `git`, `openssl` and `ssh`, which ship with Git, plus the GitHub CLI for setup.

## Quick start

**Requirements:** [Claude Code](https://claude.com/claude-code), Git, and the [GitHub CLI](https://cli.github.com) (`gh`).

| | Windows | macOS | Linux |
|---|---|---|---|
| Git | included with Git for Windows (required by Claude Code) | `xcode-select --install` | your package manager |
| GitHub CLI | `winget install GitHub.cli`, then restart VS Code or your terminal | `brew install gh` | [cli.github.com](https://cli.github.com) |

1. **Sign in to GitHub** once, in a terminal:
   ```bash
   gh auth login
   ```
2. **Install the plugin** from any Claude Code chat:
   ```
   /plugin marketplace add Rajneesh100/cloud-sessions
   /plugin install cloud-sessions@cloud-sessions
   ```
3. **Open a new chat** so the plugin loads, then run:
   ```
   /cloud-sessions:setup
   ```
   This creates two private repos, `claude-sessions-data` and `claude-sessions-vault`, uploads the first backup and turns on the timer.
4. **Check it works:**
   ```
   /cloud-sessions:status
   ```
   The `timer:` line should say `on`, and the `last push:` line should end with `(ok)`.

> **Let Claude do it:** paste this into Claude Code:
> *Set up the cloud-sessions plugin for me by following https://github.com/Rajneesh100/cloud-sessions/blob/main/CLAUDE.md*

## Restoring on a new machine

Run steps 1–3 of the quick start. Setup detects the existing backup and pauses syncing until you restore. Then run:

```
/cloud-sessions:restore
```

Restore shows a plan and asks you to confirm it.

| | What happens |
|---|---|
| Project folders | Each goes back to the same path under your home folder if that folder exists, otherwise to `~/restored/<name>`. You can choose any folder per project. |
| Repositories | Optionally `git clone`d into place on their original branch. Commits that were never pushed are reported, since they can't be recreated. |
| Settings | If the new machine already has a `settings.json`, the old one is saved as `settings.json.restored`, and Claude offers to merge them. |

Then open a project folder and use `/resume`, or the past-conversations list in VS Code. Plugins are not restored; reinstall the ones you use.

## What is backed up

| Backed up | Never backed up |
|---|---|
| All conversations, including subagent conversations and tool output | Your Claude login (`.credentials.json`) |
| Per-project memory | `~/.claude.json` (MCP servers, per-project trust) |
| `settings.json`, `CLAUDE.md`, keybindings | `*.local.json`, `.env*`, private keys |
| Agents, commands, skills, hooks, rules, output styles, plans, todos | `/rewind` checkpoints (`file-history`), caches |
| The git repos in each project folder (path, branch, commit, remote URL) | Your project files (they live in their own git repos) |
| The list of plugin marketplaces you added | Installed plugins |

## Commands

| Command | Description |
|---|---|
| `/cloud-sessions:setup` | First-time setup, or connect a new machine to an existing backup |
| `/cloud-sessions:status` | Last backup, timer state, warnings |
| `/cloud-sessions:sync` | Back up now and wait for it to reach GitHub |
| `/cloud-sessions:verify` | Decrypt the backup and check it matches your local conversations |
| `/cloud-sessions:restore` | Restore a backup onto this machine |
| `/cloud-sessions:pause` / `/cloud-sessions:resume` | Stop or restart uploads. Anything written while paused is uploaded on resume |
| `/cloud-sessions:schedule` | Turn the 5-minute timer `on` or `off`, or show its `status` |

All commands also work from a terminal after setup:

```bash
bash ~/.cloud-sessions/bin/cloud-sessions status        # macOS, Linux, Git Bash
```
```powershell
& "C:\Program Files\Git\bin\bash.exe" "$HOME\.cloud-sessions\bin\cloud-sessions" status   # Windows PowerShell
```

## How it works

```mermaid
flowchart LR
    A["Claude Code<br/>(terminal, IDE, desktop app)"] -- "hooks after each reply" --> W
    T["OS timer<br/>every 5 min"] -- "only if something changed" --> W
    W["Background worker<br/>encrypts only the new bytes"] -- "git push (SSH deploy key)" --> D[("claude-sessions-data<br/>private, encrypted")]
    V[("claude-sessions-vault<br/>private, holds the key")] -. "fetched with your gh login<br/>at setup and restore" .-> W
```

1. **Hooks fire.** Claude Code runs the plugin's hooks at session start, on each prompt, and when Claude finishes. A hook only marks that something changed and starts a background worker, then returns immediately.
2. **The worker batches changes.** It waits for 10 seconds of quiet, or at most 60 seconds.
3. **Only new bytes are encrypted.** For each changed conversation, the worker encrypts only the bytes added since the last backup: gzip, then AES-256-CTR, then HMAC-SHA256. They are stored as an immutable chunk.
4. **One commit, one push.** The worker writes one commit with `git fast-import` and pushes it to its machine's own branch, `m/<machine-id>`. A per-machine SSH deploy key can write only to the data repo.
5. **The timer is the safety net.** A Windows scheduled task, macOS LaunchAgent or cron job runs the same check every 5 minutes. It catches sessions where hooks never fired.
6. **Restore reassembles everything.** It merges every machine's branch, decrypts, rebuilds each file, and maps old project folders to new ones.

The on-disk format is specified in [FORMAT.md](FORMAT.md). cloud-sessions is backup and restore; it is not live two-way sync between machines that are in use at the same time.

## Security

- **Two separate private repos.** Your conversations live in `claude-sessions-data`, encrypted. The key lives in `claude-sessions-vault`.
- **Your GitHub login is the root of trust.** It unlocks the vault on a new machine, so there is no passphrase to lose. **Enable [two-factor authentication](https://github.com/settings/security).**
- **What a leak would expose.** If the data repo leaked on its own, conversation contents would stay unreadable. File names, project folder paths, sizes and timestamps are visible.
- **Recovery code.** Save it in a password manager. Print it in your own terminal, never in a chat:
  ```bash
  bash ~/.cloud-sessions/bin/cloud-sessions recovery-code
  ```
  If the vault repo is ever lost, `setup --key-file <file>` restores access.
- **Not independently audited.** The encryption uses standard primitives through the `openssl` command line.

The full threat model and known limitations are in [SECURITY.md](SECURITY.md). Report vulnerabilities privately through the repo's **Security → Report a vulnerability** page.

### If a machine is lost or stolen

1. **Revoke its access to the backup.** In `claude-sessions-data`, open Settings → Deploy keys and delete the key named `cloud-sessions <machine>`.
2. **Revoke its GitHub login.** Revoke **GitHub CLI** at [github.com/settings/applications](https://github.com/settings/applications), and sign out other sessions at [github.com/settings/sessions](https://github.com/settings/sessions).
3. **Treat its local conversations as exposed.** Claude Code stores them unencrypted on disk.

## Testing

```bash
bash tests/run.sh           # end-to-end suite, about 3 min, fully sandboxed (file:// remotes)
bash tests/drill.sh --clone # recovery drill against your real backup (bash 4+)
```

- **`run.sh`** runs 69 checks. They cover:
  - byte-identical round trips and the size of each push
  - files that are never synced, and confirming GitHub only ever sees encrypted data
  - concurrency and crash recovery
  - wrong keys and recovery codes
  - Windows path handling, and restoring onto a second machine with repo cloning
- **`drill.sh`** first runs a normal backup. It then downloads the backup from GitHub and restores it onto a pretend new machine under `.tmp/drill`. Finally it compares every file with your live `~/.claude`. It ends with `DRILL PASSED`. Delete `.tmp/drill` afterwards, because it holds unencrypted copies.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `/cloud-sessions:*` commands not found | Start a new chat after installing the plugin. |
| `last push: … FAILED` | Run `/cloud-sessions:status`. Some networks block SSH (port 22). |
| `timer: OFF` | `/cloud-sessions:schedule on` |
| Status says **on hold** | An existing backup was found on this machine: run `/cloud-sessions:restore`. |
| `gh` not found on Windows | Restart VS Code or your terminal after installing the GitHub CLI. |

## Uninstall

```
/cloud-sessions:schedule off
/plugin uninstall cloud-sessions@cloud-sessions
/plugin marketplace remove cloud-sessions
```

- **Local files:** delete `~/.cloud-sessions`.
- **This machine's key:** remove its deploy key in `claude-sessions-data` → Settings → Deploy keys.
- **The backup:** it stays on GitHub. Delete both repos to remove it completely.

## Project structure

```
cloud-sessions/
├── bin/cloud-sessions          # the implementation: a single portable bash script
├── hooks/hooks.json            # Claude Code hook wiring (session start, prompt, stop, compact, end)
├── commands/*.md               # the /cloud-sessions:* slash commands (Claude is the UI)
├── .claude-plugin/
│   ├── plugin.json             # plugin manifest
│   └── marketplace.json        # lets this repo act as its own plugin marketplace
├── tests/
│   ├── run.sh                  # sandboxed end-to-end test suite
│   └── drill.sh                # recovery drill against your real backup
├── CLAUDE.md                   # setup guide for Claude agents, plus contributor notes
├── FORMAT.md                   # repository format specification (v1)
├── SECURITY.md                 # threat model and known limitations
└── CHANGELOG.md
```

## Status and roadmap

| Platform | Status |
|---|---|
| Windows 11 (Git Bash) | Tested: backup, timer, restore, recovery drill |
| macOS | Supported in code, not yet tested |
| Linux | Supported in code, not yet tested |

Planned:
- support for the Codex CLI
- keeping the key in the OS keychain instead of a protected file
- passing keys to `openssl` through pipes instead of command-line arguments

## Contributing

Issues and pull requests are welcome.
- **Before opening a PR,** run `bash tests/run.sh` and make sure it ends with `failed: 0`.
- **Read the contributor notes** in [CLAUDE.md](CLAUDE.md#working-on-this-repo). They cover hook rules, Windows quirks and how to release a change.

## License

[MIT](LICENSE)
