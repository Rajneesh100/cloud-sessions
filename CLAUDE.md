# CLAUDE.md

cloud-sessions is a Claude Code plugin. It backs up the user's Claude Code chats (`~/.claude`), encrypted, to two **private** GitHub repos in the user's own account, and restores them on a new machine. The whole implementation is one bash script, `bin/cloud-sessions`.

There are two jobs below: **setting it up for a user**, and **working on this repo**.

---

## Setting it up for a user

Follow these steps in order. Explain each step to the user in one plain sentence as you go.

### Safety rules (always)
- **Never print the data key or the recovery code into the chat.** That means `~/.cloud-sessions/dk`, the vault's `data-key`, and the output of `recovery-code`. The user runs `recovery-code` in their own terminal.
- **Never make the `claude-sessions-data` or `claude-sessions-vault` repos public.** Never use `setup --new-key` unless the user explicitly chooses to abandon an old backup.
- **Ask before** any of these:
  - creating GitHub repos (setup does this)
  - editing `~/.claude/settings.json`
  - installing software
- **On Windows,** run commands with Git Bash (your Bash tool), not PowerShell.
- **Shell variables don't survive between your Bash tool calls.** Every command below therefore spells out its full path.
- **Long commands:** give `setup`, `sync --wait` and `restore --apply` the Bash tool's maximum timeout (600000 ms).

### 1. Check prerequisites
```bash
git --version && gh --version && gh auth status
```
- **`gh` is missing:** offer to install it, and ask first:
  - Windows: `winget install GitHub.cli`
  - macOS: `brew install gh`
  - Linux: https://cli.github.com

  On Windows, a freshly installed `gh` isn't on PATH until VS Code (or the terminal) restarts. Ask the user to restart, then continue. In the meantime it is at `"/c/Program Files/GitHub CLI/gh.exe"`.
- **`gh` is not logged in:** ask the user to run `gh auth login` in their own terminal. It opens a browser, so you can't do it for them. Wait until `gh auth status` succeeds.
- **`gh` scopes:** the token needs the `repo` scope, shown in `gh auth status`. If it's missing, ask the user to run `gh auth refresh -s repo`.

### 2. Install the plugin
If a `claude` command works in the shell:
```bash
claude plugin marketplace add Rajneesh100/cloud-sessions && claude plugin install cloud-sessions@cloud-sessions
```
If not, which is common with the VS Code extension:
- **Windows:** use the program the extension ships:
  ```bash
  C=$(ls -td ~/.vscode/extensions/anthropic.claude-code-*/resources/native-binary/claude.exe | head -1); "$C" plugin marketplace add Rajneesh100/cloud-sessions && "$C" plugin install cloud-sessions@cloud-sessions
  ```
- **Otherwise:** ask the user to type `/plugin marketplace add Rajneesh100/cloud-sessions` and then `/plugin install cloud-sessions@cloud-sessions` in the chat.

### 3. Run setup
Tell the user what setup will do, and get a yes:
- create two private repos, `<user>/claude-sessions-data` and `<user>/claude-sessions-vault` (or reuse them if they already exist)
- add a deploy key for this machine
- add a 5-minute background timer: a Windows scheduled task, macOS LaunchAgent or cron job
- upload the first backup

Then run the installed copy directly (no new chat needed). Use a 600000 ms timeout:
```bash
CS=$(ls -td ~/.claude/plugins/cache/cloud-sessions/cloud-sessions/*/ 2>/dev/null | head -1)bin/cloud-sessions; [ -f "$CS" ] && bash "$CS" setup || echo "plugin not found: finish step 2 first"
```
Setup copies itself to `~/.cloud-sessions/bin/cloud-sessions`. **Use that path for every later command.** Below it is written as `bash ~/.cloud-sessions/bin/cloud-sessions …`.

What to do with setup's output:
- **`Backed up. N commits … all pushed.`** It worked. Go to step 4.
- **The call timed out** (a big first upload): run `bash ~/.cloud-sessions/bin/cloud-sessions sync --wait` again, with the same timeout, until it prints `Backed up.`
- **`An existing backup was found`:** this is a new machine. Go to step 6.
- **`Could not create the background timer`:** run `bash ~/.cloud-sessions/bin/cloud-sessions schedule on`. If that still fails, tell the user that only chats which load the plugin will be backed up.
- **A NOTE about two-factor authentication:** setup could not check it, which does not mean 2FA is off. Ask the user to confirm at https://github.com/settings/security. Their GitHub login unlocks the backup.

### 4. Stop Claude Code deleting old chats
Claude Code deletes chats older than 30 days unless `cleanupPeriodDays` is set. If `~/.claude/settings.json` doesn't already have a value of 365 or more, ask the user, then add `"cleanupPeriodDays": 3650` as a top-level key. Keep the file valid JSON. Never use 0.

### 5. Confirm it works
```bash
bash ~/.cloud-sessions/bin/cloud-sessions status
```
- **Expect:** the `timer:` line says `on`, and the `last push:` line ends with `(ok)`.
- **Optionally:** run `bash ~/.cloud-sessions/bin/cloud-sessions verify`. It should end with `0 problems`.
- **Then tell the user:**
  - Every chat is now backed up: terminal, IDE panel and desktop app.
  - They should save their recovery code in a password manager. To print it, they run one of these in their own terminal, never in the chat:
    - Git Bash, macOS or Linux: `bash ~/.cloud-sessions/bin/cloud-sessions recovery-code`
    - Windows PowerShell: `& "C:\Program Files\Git\bin\bash.exe" "$HOME\.cloud-sessions\bin\cloud-sessions" recovery-code`

### 6. Restore on a new machine (only when setup found an existing backup)
1. Run `bash ~/.cloud-sessions/bin/cloud-sessions restore --plan`.
   - Each row shows an old project folder, the proposed new folder and a `key`.
   - Under each row are the git repos that lived there.
2. Show the user the table and ask them two things:
   - Is each folder right? For each one they want elsewhere, use `--map <key>=<absolute path>`.
   - Should the listed repos be cloned? If yes, add `--clone`.
3. Run `bash ~/.cloud-sessions/bin/cloud-sessions restore --apply [--clone] [--map …]` with a 600000 ms timeout.
4. Report what restore printed: restored files, cloned repos, and any "never pushed" notes.
   - **If `settings.json.restored` was written,** the new machine already had a `settings.json`. Offer to merge the old one in after showing a diff. Paths inside hooks may need fixing.
5. Do step 4 (`cleanupPeriodDays`) and step 5 (confirm it works).
6. Tell the user to open a project folder and use `/resume`.

### Troubleshooting
| Symptom | What to do |
|---|---|
| `last push: … FAILED` | Test the connection: `GIT_TERMINAL_PROMPT=0 git --git-dir ~/.cloud-sessions/repo.git ls-remote origin`. A timeout means SSH (port 22) is blocked on this network; tell the user. |
| "data key does not match", "differs from the vault's key", "already has a different data key" | There are two different keys. Don't delete anything; ask the user. |
| "on hold" | This machine found an existing backup. Run restore (step 6), or `bash ~/.cloud-sessions/bin/cloud-sessions resume` to back up without restoring. |
| "vault has no key" / "vault repo has history but no data-key" | Don't create a new key. Ask the user to save their recovery code in a file themselves (never paste it in the chat). Then run `bash "$(ls -td ~/.claude/plugins/cache/cloud-sessions/cloud-sessions/*/ | head -1)bin/cloud-sessions" setup --key-file <that file>`, and have them delete the file afterwards. |
| "this recovery code does not match the backup" | It is a code from a different or older backup. Nothing was changed; ask for the right code. |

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
  - `bash tests/drill.sh --clone` (bash 4+) restores the real backup from GitHub onto a pretend machine under `./.tmp/drill`, then byte-compares it with `~/.claude`.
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
