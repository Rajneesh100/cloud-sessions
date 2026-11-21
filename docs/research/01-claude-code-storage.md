# Claude Code on-disk state inventory (Windows 11, Claude Code 2.1.314, VS Code entrypoint)

Everything here was inspected read-only. I wrote nothing and printed no secret values. The only paths in this report are `C:\Users\dell\.claude\` and `C:\Users\dell\.claude.json`.

## 1. `~/.claude` tree: classification

Total is about 21 MB. `projects/` holds 13 MB of it.

| Path | Purpose | Size here | Class |
|---|---|---|---|
| `projects/<enc-cwd>/<sessionId>.jsonl` | **Session transcripts**, one file per session. `--resume` and `/resume` read these. | 6 files, 225 KB to 8.5 MB, about 12 MB total | **MUST-SYNC** |
| `projects/<enc-cwd>/<sessionId>/subagents/**/agent-<id>.jsonl` + `agent-<id>.meta.json` (keys: agentType, description, isBuiltIn, requestNonInteractive, requestShape, spawnDepth, workflowPhase) and `subagents/workflows/<wf>/journal.jsonl` | Subagent and sidechain transcripts for that session | 2.2 MB for the current session | **MUST-SYNC**, so the full session restores |
| `projects/<enc-cwd>/<sessionId>/workflows/scripts/*.js` | Workflow scripts belonging to the session | small | MUST-SYNC (it sits in the same session subdir) |
| `projects/<enc-cwd>/<sessionId>/tool-results/` | Large tool outputs spilled out of the transcript. None exist on this machine, but other versions create them. | n/a | MUST-SYNC if present: the transcript may reference them |
| `projects/<enc-cwd>/memory/*.md` (`MEMORY.md` index plus topic files) | Per-project auto-memory | 4 files, about 4.4 KB | **MUST-SYNC**, high value and tiny |
| `file-history/<sessionId>/<16-hex>@v<N>` | Pre-edit backups of files Claude edited, used for /rewind checkpoints. The 16-hex part is a hash of the absolute file path (the same hash `60a2a1ede47ced56` shows up in two sessions). `<N>` is the version. Transcript records `file-history-delta`/`snapshot` point at these through `backupFileName`. | 162 KB, 3 sessions | NICE-TO-HAVE. It holds copies of project files, which could include `.env`. |
| `settings.json` | User settings (model, effort, and so on). Can hold hooks, permissions, env. | 168 B | **MUST-SYNC**, but scan it: the `env` key can hold secrets |
| `CLAUDE.md`, `agents/`, `commands/`, `skills/` (user-authored), `keybindings.json`, `output-styles/` | User customisations | none present | MUST-SYNC if present |
| `skills/synced/<bucket>/` | Skills synced from the claude.ai account | 4.3 MB | NEVER-SYNC (re-downloaded at login) |
| `plugins/` (`synced/`, `store/`, `plugin-directory-cache-v2.json`, `.last_inuse_sweep`) | Plugin cache and marketplace sync | 3.0 MB | NEVER-SYNC (regenerable). At most sync the list of installed plugins and marketplaces. |
| `todos/`, `plans/` | Todo and plan state. `todos/` is absent. `plans/` does not exist yet, but the plan-mode file is expected at `~/.claude/plans/<slug>.md`. | none / small | NICE-TO-HAVE, plans especially |
| `session-env/<sessionId>/` | Per-session env scratch. All 5 dirs here are empty. | 0 | NEVER-SYNC |
| `shell-snapshots/snapshot-bash-<ts>-<rand>.sh` | Captured shell functions, aliases and PATH | about 2 KB each | NEVER-SYNC (machine-specific, can capture env) |
| `sessions/<pid>.json` | Live process registry. Keys: pid, sessionId, cwd, startedAt, procStart, version, kind, entrypoint, pidDomain, messagingSocketPath (named pipe), name, status, updatedAt… | about 600 B each | NEVER-SYNC (runtime, per-PID) |
| `sessions/<pid>.<sha256>.key` | Per-process key material | 113 B each | **NEVER-SYNC (SECRET)** |
| `ide/<port>.lock` | IDE bridge locks. Keys: pid, workspaceFolders, ideName, transport, runningInWindows, **authToken** | about 190 B | **NEVER-SYNC (SECRET)** |
| `.credentials.json` | OAuth tokens. Keys: `claudeAiOauth{accessToken, refreshToken, expiresAt, scopes, subscriptionType, rateLimitTier…}` and `mcpOAuth{<server>{accessToken, refreshToken, clientId, …}}` | 4.5 KB | **NEVER-SYNC (SECRET)** |
| `mcp-needs-auth-cache.json` | Timestamps of MCP servers that need auth | 353 B | NEVER-SYNC |
| `cache/model-catalog/*.json` | Model catalog cache | 20 KB | NEVER-SYNC |
| `backups/.claude.json.backup.<ts>` | Rolling copies of `~/.claude.json` (5 kept) | 640 KB | NEVER-SYNC (PII, machineID) |
| `.last-cleanup` | ISO timestamp of the last cleanup run | 24 B | NEVER-SYNC. **It does matter:** Claude Code's cleanup deletes transcripts older than `cleanupPeriodDays` (default 30). The sync must never propagate local deletions to the repo, and it should advise raising `cleanupPeriodDays` in settings.json. |

Related locations outside `~/.claude`, all NEVER-SYNC:
- `%LOCALAPPDATA%\claude-cli-nodejs\Cache\<enc-cwd>\mcp-logs-*`: MCP logs.
- `%LOCALAPPDATA%\Claude\logs`: desktop app logs.
- `%TEMP%\claude\...`: scratchpads and bash-edit-diff git dirs.
- Per-repo `<project>/.claude/settings.local.json` (in `iot`, keys `permissions.allow`): this lives in the project tree, not `~/.claude`. Optional NICE-TO-HAVE.
- `~/.codex` is absent: Codex CLI is not installed here.

Prompt history: there is **no `~/.claude/history.jsonl`, and `.claude.json` has no `projects` key** in this version, nor in any of the 5 backups dating back to Oct 31. The last prompt per session is stored inside the transcript as `last-prompt` records.

## 2. Project directory naming scheme

- `c:\Users\dell\Desktop\cloud-sessions` becomes `c--Users-dell-Desktop-cloud-sessions`, and `c:\Users\dell\Desktop\iot` becomes `c--Users-dell-Desktop-iot`.
- **Rule:** every character outside `[A-Za-z0-9]` is replaced by `-`. That covers `:`, `\`, `/`, `.`, `_` and space. The replacement is 1:1 with no collapsing, which is why `c:\` gives `c--`.
  - On macOS/Linux, `/Users/raj/code/iot` would give `-Users-raj-code-iot`.
  - The same encoding is used for `%TEMP%\claude\<enc>` and `claude-cli-nodejs\Cache\<enc>`.
- Very long paths (over about 200 chars): newer versions are believed to truncate and append a hash suffix. I did not verify this on this machine, so the tool should treat the directory name as opaque and read the real `cwd` from the transcript.
- **Drive-letter case:** the VS Code entrypoint passes a lowercase `c:`. Inside transcripts the cwd shows up as `c:\…`, `C:\…` and `/c/…` (Git Bash). From a terminal the CLI would likely produce `C--Users-…`. That is harmless on case-insensitive NTFS and APFS but would split into two directories on Linux.
- **The project directory is fixed by the launch cwd.** Sessions in `iot` `cd`'d into `iot\deep-view`, `iot\santoni\…` and `iot\platform-tools`, and all of them stayed under `c--Users-dell-Desktop-iot`.
- **Consequence for restore:** a new machine with a different home or OS gets a different encoded name, and `/resume` from the new cwd will not list the old sessions. The sync tool needs a **path-mapping layer**:
  - Store sessions in the repo under a portable key: the original absolute cwd plus a user-chosen alias, or the git remote URL of the project.
  - On restore, map each project to its new local path and write the files into `~/.claude/projects/<encode(newPath)>/`.
  - A git-remote-URL match is the most robust automatic key.

## 3. Transcript (`.jsonl`) structure

- One JSON object per line, UTF-8.
- **Append-only:** I hashed the first 505,701 bytes of the live session file, it then grew to 505,870, and the prefix hash was unchanged. No compaction or summary rewrite markers (`compact_boundary` / `isCompactSummary`) appear in any file. Compaction appends records rather than rewriting the file.
- That makes per-push deltas naturally small: git stores only the new tail. Byte-offset tracking per file also works for change detection.
- Timestamps are almost monotonic (21 of 1207 out of order), so ordering should rely on `parentUuid` chains, not timestamps.

**Message records**: the first key is `parentUuid`, and `type` is `user`, `assistant` or `attachment`.
- Common fields: `parentUuid`, `isSidechain`, `type`, `message{role, content[]}`, `uuid`, `timestamp`, `userType`, `entrypoint`, **`cwd`**, **`sessionId`**, `version`, **`gitBranch`**, `slug`.
- `user` also has `promptId`, `permissionMode`, `origin`, `promptSource`, `turnIndex`, `toolUseResult` (211 occurrences in the large file), and so on.
- `assistant` also has `requestId`, `requestedModel`, `effort`, `thinkingDurationMs`, `context_management`, and so on.
- `attachment` also has **`workingDirectory`**, **`scratchpadDirectory`**, `platform`, `shell`, `osVersion`, `isGitRepo`, `additionalWorkingDirectories`.

**Metadata records**: the first key is `type`, and every one carries `sessionId`.
- `ai-title{aiTitle}` is the session name shown in the picker.
- `last-prompt{lastPrompt, leafUuid}` marks the resume leaf.
- `queue-operation`, `atis-latch`, `tools-used`, `mode`, `cost-state{totalCostUSD, modelUsage…}`.
- `api-request{id, querySource, shapeHash, params, model, betas}` and `api-request-shape{shapeHash, shape.system…}` (about 100 KB each, only 1 or 2 per file).
- `api-request-blob{hash, message}` is content-addressed.
- `file-history-snapshot{messageId, snapshot.trackedFileBackups, isSnapshotUpdate}` and `file-history-delta{messageId, snapshotMessageId, **trackingPath**, backup{backupFileName, version, backupTime, **realParentDir**}}`.

**Fields that embed absolute paths:**
- Per record: `cwd`, `workingDirectory`, `scratchpadDirectory`, `trackingPath`, `realParentDir`, and `trackedFileBackups` keys.
- Inside tool calls and results: `file_path`, `filePath`, `path` (1,100 hits), `notebook_path`, plus free text in Bash commands and outputs.
- Counts in the 8.5 MB file: `C:\\Users\\dell` 1,705, `c:\\Users\\dell` 710, `/c/Users/dell` 386.
- **Recommendation: do not rewrite transcripts.** Rewriting is lossy, risky, and breaks append-only deltas. `--resume` keys on the directory and `sessionId`, not on each record's `cwd`. Old paths inside history are just text to the model. Restore needs only correct directory placement. If a cwd rewrite ever proves necessary, do it at restore time on a local copy, never in the repo.

**Sizes and growth:**
- Large file: 1,522 lines; line length min 82 B, median 1.6 KB, p95 6.3 KB, max 314 KB.
- Bytes are dominated by `user` records carrying tool results and **34 base64 images** (4.8 MB of the 8.5 MB), plus `api-request-blob` (1.3 MB).
- Growth: 8.5 MB in about 3h20m on an image-heavy session (about 2.5 MB/h). Typical text sessions run 0.2 to 1.7 MB per session.

**Compressibility (gzip -6):**
- Text sessions shrink 3 to 4x (1.72 MB to 393 KB).
- The image-heavy file shrinks only 1.9x (8.5 MB to 4.4 MB).
- `projects/` plus `file-history/` tar+gz: 13 MB to 6.06 MB.
- **Implications for a low data footprint:**
  - Git zlib-compresses objects already.
  - Appends make each commit a new blob, but pack deltas keep pushes near the size of the appended bytes. To keep that true, avoid squashing or re-hashing whole files.
  - Batch and debounce commits (for example on the Stop/SessionEnd hook, or every N seconds while idle).
  - Optionally, split base64 images into content-addressed side files.

## 4. `~/.claude.json` (166 KB)

**Top-level keys:**
- Feature caches: `cachedFeatureFlags` (61 KB), `cachedGrowthBookFeatures` (62 KB), `cachedGrowthBookFeaturesAt`, `cachedFeatureFlagsAt`, `cachedExperimentFeatures`, `cachedExperimentData`.
- Install metadata: `firstStartTime`, `firstStartVersion`, `claudeCodeFirstTokenDate`, `migrationVersion`, `opusProMigrationComplete`, `sonnet1m45MigrationComplete`, `hasResetAutoModeOptInForDefaultOffer`.
- Device and account identifiers: **`machineID`**, **`userID`**, **`oauthAccount`**.
- `pluginUsage`, `clientDataCacheSlots`.
- Model caches: `additionalModelOptionsCache`, `additionalModelOptionsAnsweredAt`, `additionalModelCostsCache`, `modelAccessCache`, `orgModelDefaultCache`, `autoCompactWindowsCache`.
- Usage and eligibility caches: `cachedUsageUtilization`, `cachedArtifactRoster`, `groveConfigCache`, `groveChoiceSeenAt`, `passesEligibilityCache`, `cachedExtraUsageDisabledReason`, `metricsStatusCacheByPrincipal`.
- Misc: `claudeAiMcpEverConnected`, `feedbackSurveyState`, `seenNotifications`.

**`oauthAccount` sub-keys** (PII, not tokens): accountUuid, emailAddress, organizationUuid, organizationName, displayName, fullName, billingType, seatTier, rate-limit tiers, and similar.

**No `projects` key exists** in this version, so there is no per-project history, trust flag or MCP config here. A sync tool must not depend on `projects.<path>.history` and should treat that key as optional legacy data.
- If an older version or another machine has it, the useful parts would be `projects.<path>.{allowedTools, mcpServers, hasTrustDialogAccepted, history}`. Those would need path remapping, and `mcpServers` env values would need a secret scan.
- User-scope MCP server definitions (a top-level `mcpServers`) are also absent here. If present, they are NICE-TO-HAVE after a secret scan.

**Verdict: NEVER-SYNC the file as a whole.** It is caches plus `machineID`, `userID` and `oauthAccount`, all of which are machine- or account-specific and regenerated at login. Only an allowlisted extraction would be worth syncing (user `mcpServers`, legacy `projects.*`), with secrets stripped.

## 5. Secrets inventory: never sync, hard-exclude by allowlist

1. `~/.claude/.credentials.json`: Claude OAuth access and refresh tokens, plus MCP OAuth tokens per server. On macOS these live in Keychain instead.
2. `~/.claude/sessions/*.key`: per-process key material.
3. `~/.claude/ide/*.lock`: `authToken` for the IDE bridge.
4. `~/.claude.json` and `~/.claude/backups/.claude.json.backup.*`: account PII, machineID and userID. Any `mcpServers.*.env` or headers in them may hold API keys.
5. `~/.claude/shell-snapshots/*.sh`: captured shell environment. No token patterns were found here, but by design these can hold secrets.
6. Conditional risks:
   - `settings.json` `env` / `apiKeyHelper` entries.
   - `file-history/**`, which copies edited project files and could include `.env`.
   - The transcripts themselves (pasted secrets, tool output).
   - A scan for `ghp_`, `gho_`, `sk-ant-`, `AKIA…`, `tskey-` and PEM private keys found **0 hits** in the current transcripts. The tool should still run this pre-push regex scan or redaction, and offer optional encryption (git-crypt or age) even for a private repo.

## Design implications for the sync tool

- **Use an allowlist:**
  - `projects/*/*.jsonl`
  - `projects/*/<uuid>/**`
  - `projects/*/memory/**`
  - `settings.json`, `CLAUDE.md`, `agents/`, `commands/`, user `skills/`
  - optionally `file-history/`, `plans/`, `todos/`
- **Store by portable project identity:** the original cwd plus git remote. Re-encode the directory name on restore with `[^A-Za-z0-9] → '-'`.
- **Never propagate deletions**, because the 30-day cleanup deletes local transcripts. Restore should merge without overwriting: transcripts are append-only, so for the same `sessionId` keep the longer file.
- **Commit on hooks** (Stop, SessionEnd, PostCompact) with debounce. Append-only plus git's delta packs keep each push small. The whole current corpus is about 6 MB gzipped.
