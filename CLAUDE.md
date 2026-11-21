# CLAUDE.md

cloud-sessions is a Claude Code plugin. It backs up the user's Claude Code chats (`~/.claude`), encrypted, to two **private** GitHub repos in the user's own account, and restores them on a new machine. The whole implementation is one bash script, `bin/cloud-sessions`.

There are two jobs below: **setting it up for a user**, and **working on this repo**.

---

## Setting it up for a user

Follow these steps in order. Explain each step to the user in one plain sentence as you go.

### Safety rules (always)
- **Never print the data key or the recovery code into the chat.** That means `~/.cloud-sessions/dk`, the vault's `data-key`, and the output of `cloud-sessions recovery-code`. The user runs `recovery-code` in their own terminal.
- **Never make the `claude-sessions-data` or `claude-sessions-vault` repos public.** Never use `setup --new-key` unless the user explicitly chooses to abandon an old backup.
- **Ask before** any of these:
  - creating GitHub repos (setup does this)
  - editing `~/.claude/settings.json`
  - installing software
- **On Windows,** run commands with Git Bash (your Bash tool), not PowerShell.

### 1. Check prerequisites
```bash
git --version && gh --version && gh auth status
```
- **`gh` is missing:** offer to install it (Windows `winget install GitHub.cli`, macOS `brew install gh`, Linux https://cli.github.com), and ask first.
- **`gh` is not logged in:** ask the user to run `gh auth login` in their own terminal. It opens a browser, so you can't do it for them. Wait until `gh auth status` succeeds.
- **`gh` scopes:** the login needs the `repo` scope. `gh auth status` lists the token scopes. If `repo` is missing, ask the user to run `gh auth refresh -s repo`.

### 2. Install the plugin
If a `claude` command is available in the shell:
```bash
claude plugin marketplace add Rajneesh100/cloud-sessions
claude plugin install cloud-sessions@cloud-sessions
```
If there is no `claude` command (common with the VS Code extension):
- **Windows:** the extension ships the program at `~/.vscode/extensions/anthropic.claude-code-*/resources/native-binary/claude.exe`. Run the same two commands with that path.
- **Anywhere:** you can also ask the user to type `/plugin marketplace add Rajneesh100/cloud-sessions` and then `/plugin install cloud-sessions@cloud-sessions` in the chat.

### 3. Run setup
Tell the user what setup will do, and get a yes:
- create two private repos, `<user>/claude-sessions-data` and `<user>/claude-sessions-vault` (or reuse them if they already exist)
- add a deploy key for this machine
- add a 5-minute background timer: a Windows scheduled task, macOS LaunchAgent or cron job
- upload the first backup

Then run the installed copy directly, which works without starting a new chat:
```bash
CS=$(ls -d ~/.claude/plugins/cache/cloud-sessions/cloud-sessions/*/ | tail -1)bin/cloud-sessions
bash "$CS" setup
```
- It ends with `Backed up. N commits … all pushed.` on success.
- **"An existing backup was found":** this is a new machine. Go to step 6.
- **"Could not create the background timer":** retry with `bash "$CS" schedule on`. If that still fails, say that only chats that load the plugin will be backed up.
- **2FA note:** if setup prints a 2FA note, tell the user to turn on two-factor authentication at https://github.com/settings/security. Their GitHub login unlocks the backup.

### 4. Stop Claude Code deleting old chats
Claude Code deletes chats older than 30 days unless `cleanupPeriodDays` is set. If `~/.claude/settings.json` doesn't already have a value of 365 or more, ask the user, then add `"cleanupPeriodDays": 3650` as a top-level key. Keep the file valid JSON. Never use 0.

### 5. Confirm it works
```bash
bash ~/.cloud-sessions/bin/cloud-sessions status
```
- Expect `timer: on` and `last push: … (ok)`.
- Optionally run `bash ~/.cloud-sessions/bin/cloud-sessions verify`, which should end with `0 problems`.
- Then tell the user two things:
  - Every chat is now backed up: terminal, IDE panel and desktop app.
  - They should run `bash ~/.cloud-sessions/bin/cloud-sessions recovery-code` in their own terminal and save the output in a password manager.

### 6. Restore on a new machine (only when setup found an existing backup)
1. Run `bash "$CS" restore --plan`.
   - Each row shows an old project folder, the proposed new folder and a `key`.
   - Under each row are the git repos that lived there.
2. Show the user the table and ask them two things:
   - Is each folder right? For each one they want elsewhere, use `--map <key>=<absolute path>`.
   - Should the listed repos be cloned? If yes, add `--clone`.
3. Run `bash "$CS" restore --apply [--clone] [--map …]` with a long timeout. It can take minutes.
4. Report what restore printed: restored files, cloned repos, and any "never pushed" notes.
   - **If `settings.json.restored` was written,** offer to merge it into `settings.json` after showing a diff. Paths inside hooks may need fixing.
5. Tell the user to open a project folder and use `/resume`.

### Troubleshooting
| Symptom | What to do |
|---|---|
| `status` shows `push … FAILED` | Run `bash ~/.cloud-sessions/bin/cloud-sessions doctor`. Some networks block SSH (port 22). |
| "data key does not match" | Another key is on this machine. Don't delete anything; ask the user. |
| "on hold" | This machine found an existing backup. Run restore (step 6), or `resume` to back up without restoring. |
| "vault has no key" but a backup exists | The user needs their recovery code: `setup --key-file <file containing the code>`. |

---

## Working on this repo

- **Layout:**
  - `bin/cloud-sessions`: the whole implementation, in portable bash (3.2+).
  - `hooks/hooks.json`: hook wiring.
  - `commands/*.md`: the `/cloud-sessions:*` commands. Claude is the UI.
  - `FORMAT.md`: the repo format contract.
  - `SECURITY.md`: the threat model.
- **Tests:**
  - `bash tests/run.sh` takes about 3 minutes, runs in a sandbox under `./.tmp` with `file://` remotes, and must end with `failed: 0`.
  - `bash tests/drill.sh --clone` restores the real backup from GitHub onto a pretend machine under `./.tmp/drill`, then byte-compares it with `~/.claude`.
- **Hook rules:**
  - Hooks always exit 0.
  - Print nothing, except an optional `{"systemMessage": …}` on SessionStart.
  - Never block a turn: hooks only touch a marker file and start the worker.
- **Format rules:**
  - Never break the format in `FORMAT.md`.
  - Never sync anything on the never-sync list (`SECURITY.md`).
- **Windows quirks:**
  - The native `openssl` prints CRLF (strip `\r`) and can't open paths over 260 characters (pipe through stdin).
  - Git Bash mangles `/flags` for Windows programs (use `MSYS_NO_PATHCONV=1`).
- **Releasing a change:**
  1. Bump the version in both `.claude-plugin/plugin.json` and `CS_VERSION` in `bin/cloud-sessions`.
  2. Add a `CHANGELOG.md` entry.
  3. Commit and push.
  4. Installed copies update with `claude plugin marketplace update cloud-sessions` then `claude plugin update cloud-sessions@cloud-sessions`. Claude Code runs a cached copy of the plugin, not this folder.
