# Codex CLI session storage and sync hooks: research report (November 2026)

Codex was not installed, so nothing here was checked against a real `~/.codex` folder. Most facts come from the official docs at learn.chatgpt.com (developers.openai.com now redirects there). Some come only from third-party tools and blogs, and those are marked as such.

## 1. Where Codex keeps its data

The whole store lives under **`$CODEX_HOME`**, which defaults to `~/.codex` (on Windows, `%USERPROFILE%\.codex`). [[config-advanced]](https://learn.chatgpt.com/docs/config-file/config-advanced.md)

| Path | What it is | Sync? |
|---|---|---|
| `sessions/YYYY/MM/DD/rollout-<ISO-ts>-<uuid>.jsonl` | The full transcript for each session. The first line is a `session_meta` header. Later lines are `response_item`, `event_msg`, `turn_context` (includes `cwd`), `compacted` and similar records. [[lin-guanguo]](https://lin-guanguo.github.io/llm-memory-research/agent-cli/codex-session-files/) [[pkg.go.dev rawclaw]](https://pkg.go.dev/github.com/MoonCaves/rawclaw@v0.6.1/internal/source/codex) | **Yes. This is the main data.** |
| `archived_sessions/` | Archived rollouts in one flat folder (third-party source) [[toolpath-codex]](https://docs.rs/crate/toolpath-codex/0.5.0/source/src/paths.rs) | Yes |
| `history.jsonl` | Prompt history across all sessions, one entry per prompt: `{session_id, ts, text}`. Codex can compact it when `history.max_bytes` is set, so it is **not strictly append-only**. Turned off with `[history] persistence="none"`. [[config-advanced]](https://learn.chatgpt.com/docs/config-file/config-advanced.md) | Yes (small) |
| `state_5.sqlite` (plus `-wal`/`-shm`). The desktop app uses `sqlite/state_5.sqlite`. Moved by `sqlite_home` / `CODEX_SQLITE_HOME`. | The thread index and metadata, plus goals and memory state. Newer builds (around 26.609+) **rebuild it from the rollout files at startup** and track that in a `backfill_state` table. [[codex-threadripper]](https://docs.rs/crate/codex-threadripper/0.3.3/source/src/state_db.rs) [[NFS doc]](https://learn.chatgpt.com/docs/environments/network-file-systems) | **No.** It is a live database and a copied WAL file can corrupt it ([issue #21750](https://github.com/openai/codex/issues/21750)). Let Codex rebuild it. At most, export it with `sqlite3 .backup` |
| `config.toml` | Settings, plus trust entries keyed by absolute path (`[projects."/abs/path"]`) | Optional, with path rewriting |
| `AGENTS.md`, `hooks.json`, `skills/`, `memories/` | User instructions and extensions | Optional |
| `auth.json` | **Login credentials (secret)** | **Never** |
| `log/` (`codex-tui.log`, moved by `log_dir`), `version.json`, caches | Belong to this machine only | No |

**How rollout files are written.** Exactly one process writes each rollout file, and it writes by appending, so a sync tool can safely copy whatever is new at the end of the file. The NFS doc says: "one process writes each rollout at a time" ([NFS doc](https://learn.chatgpt.com/docs/environments/network-file-systems)). Resuming or forking a session either appends to the original file or creates a new rollout file. Either way, the old bytes never change, which makes these files a good fit for git delta storage.

**Paths inside the data.** Each rollout stores absolute `cwd` values in `session_meta` and `turn_context`. Tool calls also contain absolute paths such as `workdir`. **Folder names do not depend on the project path**: sessions are filed by date, not by project as Claude Code does with `~/.claude/projects/<encoded-cwd>`. A restored rollout therefore lands in a valid place on any machine.

**How `codex resume` finds sessions.** It looks at every session in the home folder, but **by default the picker and `--last` only show sessions whose stored cwd matches the current directory**. `--all` removes that filter and adds a CWD column. `--include-non-interactive` also shows `codex exec` runs. You can resume by id or name with `codex resume <id|name>`. [[simplified.guide]](https://www.simplified.guide/_export/xhtml/codex/session-resume-last) [[inventivehq]](https://inventivehq.com/knowledge-base/openai/how-to-resume-sessions)

What this means for the sync tool:
- Restoring the files is enough for `--all` or resume-by-id to work.
- For the default per-directory picker to work, either put the project at the same absolute path on the new machine, or rewrite `cwd` in `session_meta`/`turn_context` when restoring (for example `/Users/x/proj` to `C:\Users\dell\proj`).
- After restoring, start Codex once so it rebuilds `state_5.sqlite` from the rollouts. On older builds with no backfill, restored sessions may not appear in the index. This needs a test.

## 2. Ways to trigger a sync

**a) Lifecycle hooks (best option, official, current).** [[hooks doc]](https://learn.chatgpt.com/docs/hooks.md)
- Hooks go in `$CODEX_HOME/hooks.json`, under `[hooks]` in `config.toml`, or in a plugin's `hooks/hooks.json`. They are on by default, and `[features] hooks=false` turns them off.
- Events: `SessionStart` (source `startup|resume|clear|compact|fork`), `UserPromptSubmit`, `Pre/PostToolUse`, `PermissionRequest`, `Pre/PostCompact`, `SubagentStart/Stop`, **`Stop` (end of each turn)**, `Interrupt`, **`SessionEnd`**.
- Codex sends JSON on stdin with common fields `session_id`, **`transcript_path`** (may be null), `cwd`, `hook_event_name`, `model`, `turn_id`. Because `transcript_path` names the exact rollout file, the tool knows which file to stage.
- **`"async": true`** runs a hook in the background without blocking the turn, with up to 8 at once per session. This is the right mode for a push after each turn.
- `SessionEnd` **always runs synchronously, with a 1s default timeout and a 3s maximum**. That hook should only start a detached background process (`nohup … &` / `start /b`) and return at once.
- Only `type: "command"` hooks run. **`commandWindows` / `command_windows`** sets a separate command for Windows.
- Catch: hooks that are not managed by policy **must be reviewed and trusted with `/hooks` before they run**. Trust is tied to a hash of the hook, so changing a hook means trusting it again. One extra step for the user at install time.

**b) The `notify` setting (older, still supported).** Set `notify = ["cmd","arg"]` at the top level of `config.toml`. It fires only on `agent-turn-complete`, and Codex passes a JSON payload **as argv[1]** with `type`, `thread-id`, `turn-id`, `cwd`, `input-messages`, `last-assistant-message` ([config-advanced](https://learn.chatgpt.com/docs/config-file/config-advanced.md)). It needs no trust step. Its limits: a single command slot that the user may already use for desktop alerts (so it would need chaining), no session-end event, and no transcript path (look the file up by `thread-id` instead).

**c) Plugins.** A plugin is `.codex-plugin/plugin.json` plus `hooks/hooks.json`, `skills/`, and `.mcp.json`. Plugins install from a marketplace that can point at a GitHub repo (`codex plugin marketplace add owner/repo`). [[build plugins]](https://developers.openai.com/codex/plugins/build.md) [[D. Vaughan]](https://codex.danielvaughan.com/2026/05/04/codex-cli-plugin-ecosystem-building-distributing-marketplace-plugins/) The official docs say plugin lifecycle hooks may apply only to manually installed or desktop plugins. Writing directly to `~/.codex/hooks.json` is more dependable for the CLI.

**d) MCP.** Not suitable. An MCP server only does something when the model calls one of its tools, so it gives no lifecycle trigger. It could provide manual `sync_now` / `restore` commands at most.

**Recommendation.** Install an **async `Stop` hook** that adds the rollout at `transcript_path`, commits, and pushes with debouncing. Add a **`SessionEnd` hook** that starts a detached final flush. Add a **`SessionStart` hook (source=startup)** that runs a quick `pull --ff-only` and sends nothing back to the model. If trust prompts are a problem, fall back to `notify`. In every case, keep a periodic safety sweep (a scheduled task, or the next session's start) that commits any rollout that changed. That catches crashes and `SessionEnd` timeouts, and it also covers Codex Desktop, which writes to the same home folder.

## 3. Existing tools

| Tool | Agents covered | Notes |
|---|---|---|
| [convx](https://github.com/pascalwhoop/convx) | Codex, Claude, Cursor, Gemini | Python. Converts sessions to Markdown plus normalized JSON in a git repo (`convx backup`). Skips unchanged sessions by SHA-256 hash and redacts secrets by default. **Does not restore sessions in a form the agents can resume**, so it is an archive only. Runs manually or from a pre-commit hook. |
| [claude-code-sync](https://github.com/perfectra1n/claude-code-sync) | Claude only | Rust binary. Syncs raw JSONL through git, rewrites paths to `__HOME__` placeholders, merges by message UUID, supports optional LFS, age and size filters, and has a fixed denylist for credentials. Manual or cron. The closest existing design for Claude. |
| [threadline](https://github.com/armaan-25/threadline) | Claude, Codex | Uses rclone, not git. |
| [claude-session-sync](https://pypi.org/project/claude-session-sync/), [claude-session-backup](https://pypi.org/project/claude-session-backup/) | Claude | Python, private GitHub repo, path placeholders. |
| [syncestra](https://pypi.org/project/syncestra/1.19.1/) | Claude (plus other tools) | Uses one branch per tool in a private GitHub repo. |
| [codexSync](https://github.com/kroxiksut/codexSync), [codex-claude-transfer](https://pkg.go.dev/github.com/ahmojo/codex-claude-transfer) | Codex | Copy state between machines; not git-based. |

What none of them do: hook-triggered git sync with **no runtime dependency** (all bash and git), covering **both** Claude and Codex, that leaves sessions **resumable** after restore. Most need Python, which this machine does not have.

## 4. Other agent CLIs (low priority, for an adapter design)

- **Gemini CLI:** `~/.gemini/tmp/<project_hash>/chats/session-*.json`. The folder name is a hash of the project path, so a moved project needs re-hashing, as with Claude Code. [[docs]](https://geminicli.com/docs/cli/session-management/)
- **opencode:** a single SQLite database at `$XDG_DATA_HOME/opencode/opencode.db` (older builds used JSON files under `storage/`). Back it up with an SQLite snapshot, not file copies; `opencode db path` shows the location. [[deepwiki]](https://deepwiki.com/sst/opencode/2.9-storage-and-database)
- **Cursor CLI (cursor-agent):** I could not confirm this. From memory, each chat is a SQLite `store.db` under `~/.cursor/chats/<cwd-hash>/<chatId>/`. Treat it as SQLite with a path-hashed folder.

The pattern for adapters: Claude and Codex are append-only JSONL and work well with git diffs. Gemini uses one JSON file per session. opencode and Cursor use SQLite and need a snapshot-and-export step.
