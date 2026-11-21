# cloud-sessions

**Lose your laptop, keep your Claude Code chats.**

Claude Code keeps every chat only on your computer, in `~/.claude`, and deletes chats older than 30 days. cloud-sessions quietly copies them, **encrypted**, to a **private GitHub repo that you own**. On a new laptop you install it, run two commands, and `/resume` shows your old chats again.

> **Status: early (v0.3.4).** Tested on Windows 11. macOS and Linux are supported by the code but not tested yet. Issues and feedback are welcome.

## Quick start (about 5 minutes)

You need **Claude Code**, **Git**, and the **GitHub CLI** (`gh`):

| | Windows | macOS | Linux |
|---|---|---|---|
| Git | already there (Claude Code needs Git for Windows) | `xcode-select --install` | your package manager |
| GitHub CLI | `winget install GitHub.cli` | `brew install gh` | [cli.github.com](https://cli.github.com) |

On Windows, restart VS Code (or your terminal) after installing `gh`, so it can be found.

1. **Sign in to GitHub** once, in any terminal: `gh auth login` (choose GitHub.com, then Login with a web browser).
2. **Install the plugin** by typing these in any Claude Code chat:
   ```
   /plugin marketplace add Rajneesh100/cloud-sessions
   /plugin install cloud-sessions@cloud-sessions
   ```
3. **Open a new chat** (so the plugin loads) and run:
   ```
   /cloud-sessions:setup
   ```
4. **Check it works:**
   ```
   /cloud-sessions:status
   ```
   The `timer:` line should say `on`, and the `last push:` line should end with `(ok)`.

That's it. From now on every chat is backed up within seconds of each reply, or within 5 minutes at most. That covers chats in the terminal, the VS Code panel, the desktop app, and chats that were already open.

**Prefer to let Claude do it?** Paste this into Claude Code:
> Set up the cloud-sessions plugin for me by following https://github.com/Rajneesh100/cloud-sessions/blob/main/CLAUDE.md

## On a new laptop

Do steps 1 to 3 above. Setup finds your existing backup. Then run:

```
/cloud-sessions:restore
```

It shows where each project will go and asks you to confirm.
- **Where projects go:** back to the same path under your home folder if that folder already exists, otherwise `~/restored/<name>`. You can pick any folder per project before confirming.
- **Repos:** it can also `git clone` the repos that were in your project folders.
- **Settings:** if the new laptop already has a `settings.json`, your old one is saved next to it as `settings.json.restored`, and Claude offers to merge them.

Then open a project folder and type `/resume` (or use the past-conversations list in VS Code) to continue an old chat. Plugins aren't restored; reinstall the ones you use.

## What is backed up

| Backed up | Not backed up |
|---|---|
| every chat, including subagent chats and tool output | your Claude login and any `.credentials.json` |
| per-project memory | `~/.claude.json` (MCP servers, per-project trust) |
| `settings.json`, `CLAUDE.md`, keybindings | `*.local.json`, `.env*`, keys |
| your agents, commands, skills, hooks, rules, output styles, plans, todos | `/rewind` checkpoints (`file-history`), caches |
| which git repos were in each project folder (branch + remote URL) | your project files themselves (they live in your own git repos) |
| the list of plugin marketplaces you added | installed plugins (reinstall them on a new laptop) |

## Commands

| In Claude Code | What it does |
|---|---|
| `/cloud-sessions:status` | is it working? last backup, timer, warnings |
| `/cloud-sessions:sync` | back up right now |
| `/cloud-sessions:verify` | download and decrypt the backup, and check it matches your chats |
| `/cloud-sessions:pause` / `/cloud-sessions:resume` | stop or restart uploads. Anything written while paused is uploaded when you resume |
| `/cloud-sessions:schedule` | turn the 5-minute timer `on` or `off` |
| `/cloud-sessions:restore` | bring a backup onto this machine |

In a terminal, the same commands are available after setup:

```bash
bash ~/.cloud-sessions/bin/cloud-sessions status            # macOS, Linux, Git Bash
```
```powershell
& "C:\Program Files\Git\bin\bash.exe" "$HOME\.cloud-sessions\bin\cloud-sessions" status   # Windows PowerShell
```

## Is my data safe?

- **Two private repos:**
  - `claude-sessions-data` holds your files encrypted. File and folder names stay readable.
  - `claude-sessions-vault` holds the key.
  - Setup refuses to use a repo that isn't private.
- **Your GitHub login unlocks both repos.** Turn on [two-factor authentication](https://github.com/settings/security).
- **What the encryption protects against:** if the data repo is ever leaked, forked or made public, what your chats say stays unreadable without the separate vault. Project folder paths, file names, sizes and times are visible.
- **Recovery code:** print it in your own terminal, never in a chat, and save it in a password manager:
  - Git Bash, macOS or Linux: `bash ~/.cloud-sessions/bin/cloud-sessions recovery-code`
  - Windows PowerShell: `& "C:\Program Files\Git\bin\bash.exe" "$HOME\.cloud-sessions\bin\cloud-sessions" recovery-code`

  If the vault repo is ever lost, save the code in a file and run `/cloud-sessions:setup --key-file <that file>`.

Details, including what an attacker could see, are in [SECURITY.md](SECURITY.md). The encryption uses standard tools (openssl AES-256-CTR + HMAC-SHA256) but has not been independently audited.

## Lost a laptop?

1. **Cut the laptop off from GitHub:**
   - Open `claude-sessions-data` → Settings → Deploy keys, and delete the key named `cloud-sessions <that machine>`.
   - Revoke **GitHub CLI** at [github.com/settings/applications](https://github.com/settings/applications), and sign out other sessions at [github.com/settings/sessions](https://github.com/settings/sessions). Its `gh` login could otherwise still reach both repos.
2. **Treat the chats on it as exposed.** That laptop's disk holds your chats unencrypted, like any Claude Code install.
3. On the new laptop, follow [On a new laptop](#on-a-new-laptop).

## Test your backup for real

The recovery drill first runs a normal backup. Then it downloads that backup from GitHub and restores it onto a pretend new machine inside the repo's `.tmp` folder, and compares every file with your real ones.
- It doesn't touch your real `~/.claude`.
- Apart from that first backup, it doesn't write to GitHub.
- It needs bash 4+ (macOS: `brew install bash`).

```bash
gh repo clone Rajneesh100/cloud-sessions
cd cloud-sessions
bash tests/drill.sh --clone        # ends with DRILL PASSED
```
In Windows PowerShell, run the last line as `& "C:\Program Files\Git\bin\bash.exe" tests/drill.sh --clone`. The sandbox holds unencrypted copies of your chats, so delete `.tmp/drill` when you're done.

## Uninstall

```
/cloud-sessions:schedule off
/plugin uninstall cloud-sessions@cloud-sessions
/plugin marketplace remove cloud-sessions
```
- **Local files:** delete `~/.cloud-sessions` (PowerShell: `Remove-Item -Recurse -Force $HOME\.cloud-sessions`).
- **This machine's key:** on GitHub, delete its deploy key in `claude-sessions-data` → Settings → Deploy keys.
- **The backup itself:** it stays on GitHub. Delete the two repos there if you want it gone.

## How it works

- **After each reply,** Claude Code runs the plugin's hooks. They start a small background job, so your chat never waits.
- **Only new text is uploaded.** Chats only grow, so each backup encrypts just what was added since the last one, about 1–4 KB per reply. Nothing is ever deleted from the backup, even when Claude Code cleans up old chats locally.
- **A 5-minute timer is the safety net.** It is a Windows scheduled task, a macOS LaunchAgent, or a cron job. It does nothing unless a chat changed. On macOS it never looks inside your project folders, so it won't trigger privacy prompts.
- **Each machine writes to its own branch,** so two laptops never conflict.
- **Requirements:** `bash`, `git`, `openssl`, `gzip` and `ssh`, which come with Git (Git Bash on Windows). `gh` is needed for setup and restore.

This is backup and restore. It is not live two-way sync between two machines in use at the same time. The repo format is in [FORMAT.md](FORMAT.md).

## Development

```bash
bash tests/run.sh        # about 3 min; sandboxed under ./.tmp; ends with "passed: N  failed: 0"
```
Claude Code runs an installed copy of the plugin. After changing the code, bump the version in `.claude-plugin/plugin.json` and `bin/cloud-sessions`, then run `claude plugin marketplace update cloud-sessions` and `claude plugin update cloud-sessions@cloud-sessions`, then start a new chat. [CHANGELOG.md](CHANGELOG.md) lists changes.

## License

MIT, see [LICENSE](LICENSE).
