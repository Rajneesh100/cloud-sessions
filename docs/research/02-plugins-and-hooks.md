# Claude Code sync plugin: technical findings (as of 2026-11-21)

**Bottom line**
- A plugin can run the whole sync loop with hooks. Use `Stop` (async) after each turn, `SessionStart` for a restore check, and `SessionEnd` only to detach a process, because its budget is 1.5 seconds.
- Nothing recovers the sessions already lost with the Mac. Local transcripts are deleted after 30 days by default, and the docs don't describe plain local CLI transcripts being stored on Anthropic's side. The plugin only protects sessions from now on.
- Claude Code has no official cross-machine session sync. Third-party tools exist, but they are manual or daemon-based, not hook-driven.

## 1. Plugin structure, data directories, distribution, config

- **Manifest:** `.claude-plugin/plugin.json`. Only `name` is required, in kebab-case. Names starting with `claude-` or `anthropic-` fail validation as reserved, so avoid names like `claude-session-sync`. ([manifest reference](https://code.claude.com/docs/en/plugins/manifest-reference))
- **Layout:** `hooks/hooks.json`, `skills/`, `commands/`, `agents/`, and `bin/`. Files in `bin/` go on the Bash tool's PATH while the plugin is enabled. Scripts can live in your own `scripts/` folder. ([manifest reference](https://code.claude.com/docs/en/plugins/manifest-reference))
- **Variables:**
  - `${CLAUDE_PLUGIN_ROOT}` is the installed version directory. It changes on update, so don't write state there.
  - `${CLAUDE_PLUGIN_DATA}` is `~/.claude/plugins/data/<id>/`. It survives updates and is deleted on uninstall from the last scope unless `--keep-data` is used.
  - Hook processes also receive `CLAUDE_PROJECT_DIR` and `CLAUDE_PLUGIN_OPTION_<KEY>`. ([manifest reference](https://code.claude.com/docs/en/plugins/manifest-reference), [hooks](https://code.claude.com/docs/en/hooks.md))
- **User config:** `userConfig` prompts on enable. Types are string, number, boolean, directory, and file. Fields with `sensitive: true` go to the OS secure store, and other values go to `pluginConfigs` in settings. Hooks read them as `$CLAUDE_PLUGIN_OPTION_<KEY>`. ([manifest reference](https://code.claude.com/docs/en/plugins/manifest-reference))
- **Distribution:** a marketplace is a repo with `.claude-plugin/marketplace.json`. Users run `claude plugin marketplace add owner/repo`, then `claude plugin install plugin@marketplace`. ([create a marketplace](https://code.claude.com/docs/en/plugins/create-marketplace.md))
- **Private repos:** `marketplace.json` has no token field. Claude Code uses the machine's own git credentials, either an SSH key in the agent or `gh auth login` followed by `gh auth setup-git`. Background auto-update uses the same credential and fails quietly without one. ([host a marketplace](https://code.claude.com/docs/en/plugins/host-marketplace.md))
- **Suggested split:** keep the plugin code in a public repo, since it holds no secrets, and keep session data in a separate private repo. A new laptop then needs `gh` auth only for the data repo. This is a design suggestion, not a documented requirement.

## 2. Hook events

| Event | When it fires | Use for sync |
|---|---|---|
| `SessionStart` | Session begins or resumes | Check for restore on a new machine |
| `UserPromptSubmit` | A prompt is submitted | Not needed; default timeout 30 s |
| `Stop` | Claude finishes responding, so after every turn | Main trigger. Never exit 2, which prevents stopping |
| `SubagentStop` | A subagent finishes | Optional extra trigger |
| `PreCompact` | Before compaction | Optional snapshot before summarizing |
| `SessionEnd` | Session ends. `reason` is `clear`, `resume`, `logout`, `prompt_input_exit`, or `other` | Only detach a process. Default budget is 1.5 s for all SessionEnd hooks, and a plugin's own timeout does not raise it |

Source: [hooks reference](https://code.claude.com/docs/en/hooks.md).

- **Stdin fields:** `session_id`, `transcript_path`, `cwd`, `permission_mode`, `hook_event_name`, plus `scratchpad_dir` and `prompt_id`. Subagent contexts add `agent_id` and `agent_type`.
- **Default timeouts:** 600 s for command hooks, 30 s for prompt hooks, 60 s for agent hooks. A command hook with `"async": true` runs in the background, and Claude Code does not enforce its timeout. ([async hooks](https://code.claude.com/docs/en/hooks.md#run-hooks-in-the-background))
- **Async limits:** async hooks are available on command hooks only. Their `decision`, `permissionDecision`, and `continue` fields have no effect. Their `additionalContext` and `systemMessage` reach Claude on the next turn. With `-p`, async hooks still running at teardown are killed and marked `cancelled`.
- **Exit codes:** 0 is success. 2 is blocking, and its effect depends on the event. Other codes are non-blocking errors. ([hooks reference](https://code.claude.com/docs/en/hooks.md))

## 3. Windows behavior

- Command hooks run in **Git Bash** by default. The `shell` field accepts `"bash"` or `"powershell"`, and it defaults to `powershell` when Git Bash is not installed. `CLAUDE_CODE_GIT_BASH_PATH` points to a non-standard Git Bash. ([hooks reference](https://code.claude.com/docs/en/hooks.md))
- Exec form (`args`) needs a real `.exe` on Windows. `.cmd` and `.bat` files require shell form.
- `${CLAUDE_PLUGIN_ROOT}` expands with forward slashes, such as `C:/Users/...`. It keeps backslashes in exec form and in PowerShell hooks. The `tool_input` paths arrive with backslashes even under Git Bash. ([manifest reference](https://code.claude.com/docs/en/plugins/manifest-reference), [hooks reference](https://code.claude.com/docs/en/hooks.md))
- **Path encoding:** transcripts go under `~/.claude/projects/<cwd with non-alphanumerics replaced by ->/`. For `C:\Users\dell\Desktop\cloud-sessions`, that gives `C--Users-dell-Desktop-cloud-sessions`, which matches this session's own tool-results folder name. Restore must write to the encoded path on the new machine. ([sessions](https://code.claude.com/docs/en/sessions.md))
- **No Node or Python:** write the sync logic in bash, which needs Git for Windows on the new laptop, or in PowerShell with `"shell": "powershell"`, which works without Git Bash. `git` and `gh` are needed either way.

## 4. Session types and subagents

- The hooks page says the same events fire in terminal, IDE extension, Desktop app, and cloud sessions. Cloud sessions do not read local `~/.claude/settings.json`, so a local plugin won't see them. I did not verify plugin hook loading in VS Code or Desktop specifically. ([hooks reference](https://code.claude.com/docs/en/hooks.md))
- Hooks run for tool events inside subagents, and `SubagentStart` and `SubagentStop` fire. ([hooks reference](https://code.claude.com/docs/en/hooks.md))
- Subagent transcripts are at `projects/<project>/<session>/subagents/`. A sync that copies only top-level `*.jsonl` misses them. `tool-results/` and `file-history/` are also inside the session folder and can be large. ([application data](https://code.claude.com/docs/en/claude-directory.md#application-data))

## 5. Existing tools

- **Official:** none. The sessions docs describe local per-project storage with no cross-machine feature. ([sessions](https://code.claude.com/docs/en/sessions.md))
- **[claude-code-sync](https://github.com/perfectra1n/claude-code-sync)** (verified from its README): a Rust CLI that syncs through a git repo.
  - It syncs `projects/*.jsonl`, attachments, and selected config categories.
  - A never-sync denylist covers credentials, `settings.local.json`, `.claude.json`, `.env`, and key files.
  - It remaps paths with `--map-project` and `__HOME__` placeholders.
  - It is manual, with a cron example, and does not redact or encrypt content.
  - It supports Windows, and it has conflict handling and a purge option.
- **Other tools seen in search, not verified beyond their listings:**
  - [claude-session-sync](https://pypi.org/project/claude-session-sync/) (private GitHub repo, background daemon)
  - [claude-sync](https://github.com/tawanorg/claude-sync) (syncs projects, plans, tasks, and history)
  - [claude-session-backup](https://pypi.org/project/claude-session-backup/) (local git backup with restore)
  - [cync-cli](https://pypi.org/project/cync-cli) (GitHub sign-in, push and pull of JSONL)
  - [claude-history-backup](https://pypi.org/project/claude-history-backup/) (zip archives to a local folder)
- **Shared gaps:** most are manual or daemon-based rather than hook-driven, transcripts are stored in plaintext, and none covers Codex. Read the source before giving any of them GitHub access.

## 6. Anthropic-side sync

- **Cloud sessions** (`claude.ai/code`, `claude --cloud`) run on Anthropic VMs. Anthropic stores the transcript so you can return later. ([cloud sessions](https://code.claude.com/docs/en/claude-code-on-the-web.md))
- **`--teleport`** pulls a cloud session into your terminal. It is one-way and needs the same claude.ai account, a checkout of the same repo, a pushed branch, and a clean git state. It does not pull local CLI sessions. `--resume` reads only local history. ([cloud sessions](https://code.claude.com/docs/en/claude-code-on-the-web.md))
- **Remote Control** runs the session locally, but while connected the transcript is stored on Anthropic servers to sync devices. ([Remote Control](https://code.claude.com/docs/en/remote-control.md))
- **Plain local CLI sessions:** the docs describe plaintext transcripts stored locally for 30 days by default. The data-usage page does not say local-only transcripts are uploaded. Upload paths like `/feedback`, `/bug`, `/share`, and the survey follow-up are user-initiated and are not a backup. Plan as if local transcripts are not recoverable from Anthropic. ([data usage](https://code.claude.com/docs/en/data-usage.md))
- **Retention:** `cleanupPeriodDays` defaults to 30 days, and older transcripts are deleted automatically. A sync only saves what it copies before deletion. ([claude directory](https://code.claude.com/docs/en/claude-directory.md#cleaned-up-automatically))

## Design notes for the plan

- **Triggers:** `Stop` as an async hook with a lock in `${CLAUDE_PLUGIN_DATA}` to debounce. `SessionStart` for restore checks. `SessionEnd` only to detach.
- **Footprint:** keep a manifest of path, size, and mtime, and commit only changed files. Skip `tool-results/`, `file-history/`, `debug/`, `paste-cache/`, `image-cache/`, `shell-snapshots/`, `sessions/`, `backups/`, and `logs/`. The GitHub 100 MiB per-file limit is general knowledge, not from these docs.
- **Never sync** `.credentials.json` or `~/.claude.json`. Transcripts can contain `.env` contents printed by tools. Consider encrypting before commit, since a private repo keeps history forever.
- **Restore flow:** install the plugin, run `gh auth login`, write the JSONL into the encoded project path, then run `claude --resume <session-id>`. The session-ID lookup searches other projects and works when exactly one matches. ([sessions](https://code.claude.com/docs/en/sessions.md))
- **Decisions needed:** public or private plugin repo, whether to encrypt, which config files to sync, whether to cover Codex, and whether Windows is the only target.

I did not create the plan file that the plan-mode reminder mentioned, because this task prohibits creating files. This report is the full output.
