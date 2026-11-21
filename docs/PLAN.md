# Plan: `cloud-sessions`: back up Claude Code sessions to a private GitHub repo

## Context
The user lost a Mac to a hardware failure and with it every local Claude Code session, along with memory, settings and skills. Claude Code keeps all of this only on the local disk, in `~/.claude/`. It also deletes transcripts older than 30 days by default (`cleanupPeriodDays`).

Goal: a Claude Code plugin, light and fast, that pushes every change in session data to the user's **private** GitHub repo. Each push should be small. On a new machine, even one with a different OS or username, signing in to GitHub plus one restore command must bring back everything so that `/resume` works as before. Codex CLI follows later, through an adapter.

A research and design workflow informed this plan: 4 researchers, 3 competing designs, a judge, and an adversarial critic. The judge picked **bash + git, with nothing else to install** (Git Bash already ships with git, openssl and ssh, and Claude Code requires it on Windows). It borrowed the storage model and restore ideas from the Go-binary and restore-first designs. The full write-ups go into `docs/` in the repo.

## User decisions (confirmed)
- Scope: Claude Code in v1. Codex is a later milestone, through an adapter.
- **Encryption on by default.** The GitHub login is the root of trust; there is no passphrase to forget.
- Sync: transcripts + subagent logs, memory, plans, todos, settings, skills, agents, commands, CLAUDE.md. **Skip `file-history/`.**
- Everything for this project lives in `C:\Users\dell\Desktop\cloud-sessions`. Code repo: **`Rajneesh100/cloud-sessions` (private)**, created with the existing `gh` login (scopes include `repo`).

## Step 0: what happens right after approval
1. `git init` in `cloud-sessions/`. Copy this plan to `docs/PLAN.md`. Copy the research, judge and critique write-ups to `docs/research/*.md` and `docs/DESIGN.md`. Add `.gitignore` (with `.tmp/` for test sandboxes, so no test data ever leaves the folder).
2. `gh repo create Rajneesh100/cloud-sessions --private --source . --push`.
3. Start M0, then M1.

The one change outside the folder, which needs the user's OK at that point: set `"cleanupPeriodDays": 3650` in `~/.claude/settings.json`, so this machine stops deleting transcripts before the plugin exists.

## Architecture
```
Claude Code hooks ──► bin/cloud-sessions hook <event>   (async, ~130 ms: touch a marker, start the worker if it isn't running)
                           │
                           ▼
              worker (one instance: mkdir lock + heartbeat; polls every 5 s)
                due = 10 s since the last change | 60 s since the last push | flush marker
                → scan changed files → encrypt new bytes as chunks → one `git fast-import` commit
                → `git push` its own branch m/<machine-id> (SSH deploy key) → exits after 120 s idle
                           │
                           ▼
  GitHub PRIVATE  <user>/claude-sessions-data   (ciphertext only; one branch per machine, fast-forward only)
  GitHub PRIVATE  <user>/claude-sessions-vault  (the data key; read only with `gh` login, at setup and restore)
```

### Plugin file tree (in this repo)
```
.claude-plugin/plugin.json, marketplace.json   # the repo is its own marketplace
hooks/hooks.json                               # SessionStart (sync, 5 s), Stop/SubagentStop/PreCompact (async), SessionEnd (1 s)
bin/cloud-sessions                             # the whole implementation, bash 3.2 compatible, ~700 lines
commands/{setup,status,sync,restore,pause,doctor}.md   # /cloud-sessions:setup etc.; Claude is the UI
FORMAT.md   SECURITY.md   README.md
tests/run.sh  tests/fixtures/                  # sandboxed HOME under ./.tmp, file:// remotes
docs/PLAN.md  docs/DESIGN.md  docs/research/
```
Hook rules:
- Always exit 0.
- Print nothing except an optional `{"systemMessage":…}` on SessionStart, so the model's context stays clean.
- The worker runs from a stable copy in `~/.cloud-sessions/bin/`, so a plugin update can't break a running worker.

### What is synced
An **allowlist**, with a never-sync check over every repo path before each commit:

| Local | Repo path |
|---|---|
| `projects/<enc>/<sid>.jsonl` | `s/<ab>/<sid>/main/` (chunked log) |
| `projects/<enc>/<sid>/**` (subagents, tool-results, workflow journals) | `s/<ab>/<sid>/x/…` (`*.jsonl` chunked) or `f/…` (whole file) |
| `projects/<enc>/memory/**` | `p/<pkey>/memory/…` |
| SessionStart `cwd` + git remote of the project | `p/<pkey>/origin/<mid>` (used to remap paths on restore) |
| `settings.json`, `CLAUDE.md`, `keybindings.json`, `agents/`, `commands/`, `output-styles/`, `plans/`, `todos/`, `skills/` (not `skills/synced`), `plugins/known_marketplaces.json` | `home/…` |

**Never synced:**
- `.credentials.json`, `sessions/` (pid files and `*.key`), `ide/`, `~/.claude.json`
- `backups/`, `shell-snapshots/`, `session-env/`, `cache/`, `plugins/` (except the marketplaces list), `file-history/`
- `*.local.json`, `.env*`, `*.pem`, `id_*`, `~/.cloud-sessions/**`

### Encryption and keys (GitHub login = root of trust)
- **Data key (DK):** 32 random bytes, generated at setup and stored in the **vault repo**. Devices cache it in `~/.cloud-sessions/dk` (0600). Moving the cache into the OS keychain is a later hardening step.
- **Cipher:** `openssl` (present in Git Bash, macOS and Linux) with AES-256-CTR and HMAC-SHA256, encrypt-then-MAC. The encryption and MAC keys are derived from the DK, and every chunk gets a random IV. Verified working here (OpenSSL 3.5.9). macOS LibreSSL compatibility is checked in M0.
- **New machine:** `gh auth login` → `/cloud-sessions:restore` → the vault is cloned with gh, then the DK is cached. Tokens and SSH keys can expire or rotate without consequence.
- **Recovery code** (the DK, shown once at setup) is optional, for the case where the GitHub account itself is lost.
- **Trade-off documented in SECURITY.md:** whoever controls the GitHub account can decrypt the data, so setup checks that 2FA is on. What encryption still guarantees:
  - GitHub push protection never blocks a push because of a pasted secret.
  - A data repo that leaks, is forked or is made public stays unreadable, because the key is in the separate vault repo.
  - No plaintext transcripts sit on github.com.
- File names leak only random session UUIDs and encoded project folder names. Optional HMAC'd project keys come in a later milestone.

### Low data footprint per push
- Logs are append-only. Each cycle encrypts only the **new bytes** `[end, size)` as an immutable chunk: gzip, then encrypt. Its name is `<12-digit start offset>-<end>`. Trailing partial lines are held back until complete.
- **On the wire:** about the gzip of the turn's new bytes plus about 4 KB of SSH and protocol overhead. That is roughly **6–15 KB for a normal turn**, and about 20 KB for 5 batched turns. Encrypted chunks defeat git delta compression, which is why chunking matters.
- **Compaction:** once a session has more than about 64 small chunks, they are re-sealed into one ≤1 MiB chunk. This is rare, amortised, and keeps the tree small.
- Batching (10 s quiet / 60 s max) and one commit per push. Only the machine's own ref is pushed, with no fetch.
- **Rewritten or truncated file** (detected because the size shrank or the HMAC of the last chunk's plaintext doesn't match): re-chunk from 0. Git history keeps the old version.
- **No deletions ever propagate.** Claude's 30-day cleanup can never erase the backup.

### Multi-machine and concurrency
- One branch per machine, `m/<mid>`, fast-forward only, so there are never merge conflicts.
- The worker lock is `mkdir` plus a heartbeat file (stale after 3 minutes or a dead pid).
- `fast-import` is atomic: on any crash the ref doesn't move and the next run redoes the work (idempotent).
- **Offline:** commits pile up locally and go out in one push later. Backoff runs from 30 s to 30 min; any hook event resets it.

### Restore (`/cloud-sessions:restore`)
1. `gh auth login` → clone the vault (DK) → `git clone --bare --depth 1` the data repo (all `m/*` tips).
2. **Union across machines, per stream:** the longest stream wins. Any other copy must be its prefix; if one diverged, the newest wins and the other is saved to `forks/`.
3. **Path remapping.** For each project, in order:
   1. A mapping the user confirmed before.
   2. Swap the old home folder for the new one (fixing separators and drive letters).
   3. Find a local clone with the same **git remote** under `~`, `~/Desktop`, `~/code`, and so on.
   4. Otherwise keep the original folder name (`claude --resume <id>` still works by id).

   Claude shows the mapping table and confirms it with the user (AskUserQuestion). Confirmed mappings are saved to the repo.
4. Decrypt, join the chunks, and write `~/.claude/projects/<claude-encoded new path>/<sid>.jsonl` (each non-alphanumeric character becomes `-`, checked against real folder names).
   - It **never overwrites** a longer or diverged local file.
   - mtimes are set from each file's last record, but kept inside the cleanup window.
5. `home/` files are copied only where no local file exists. `settings.json` is written as `settings.json.restored`, and Claude merges it after showing a diff. Plugin and marketplace reinstall commands are proposed.
6. Transcript contents are never rewritten.
7. Machine identity is created again with a new `mid` and a new deploy key, and the worker continues the same streams.

### Auth for background sync
- **One SSH deploy key with write access per machine, on the data repo only**, added through `gh repo deploy-key add`. It never expires, can't reach any other repo (including the vault), and never triggers a credential popup.
- GitHub's SSH host keys are pinned from `gh api meta`.
- If port 22 is blocked, use `ssh.github.com:443`.
- `doctor --revoke <mid>` removes a lost machine's key.

### Safety checks
- Daily anonymous `ls-remote` check that the data repo is still private. If it went public, pushes stop and a SessionStart alert appears.
- `verify` compares the decrypted repo streams with the local files byte for byte.
- `verify --drill` does a full restore into a sandbox `HOME` and compares sha256 for every file.

## Fixes from the adversarial review (all in M1 unless noted)
- **Urgent (Step 0):** 3 transcripts in `iot` (one of them 8.5 MB) were last modified on 2026-10-31, and the 30-day cleanup deletes them around **2026-11-30**. Setting `cleanupPeriodDays: 3650` now is required. Never use 0, which disables persistence.
- **Restore mtimes:** restore refuses to backdate mtimes unless `cleanupPeriodDays` is already raised, so restored files can't be deleted the next day. Otherwise mtime is set to now.
- **Full reconcile at setup, after restore and daily:** compare local sizes with the repo's stream ends instead of relying on `find -newer`. That way files copied in with old mtimes still get backed up.
- **Never delete a stream:** a rewritten or diverged stream is moved to `s/<sid>/gen<N>/` or `fork-<mid>/` and **pushed**. `--depth 1` restore therefore still sees it. No `squash` command.
- **Rewrite detection beyond the tail:** each stream stores an HMAC of its first 4 KB and of the last 4 KB already synced. Both are checked on every cycle.
- **Duplicate session ids** (the same `<sid>.jsonl` in two project folders): the extra copy goes under `s/<sid>@<pkeyhash>/`.
- **Batching to cap process count on Windows:**
  - Skip any stream whose size equals its synced end.
  - One `git cat-file --batch` call.
  - Path lists go through list files or `--stdin-paths`, never argv, because of Windows' 32 KB command-line limit.
  - The initial import is split into commits of about 20 MB.
- **Worker lifetime and races:**
  - Start the worker with `set -m` + `nohup` + all fds redirected. SessionEnd only touches a flush marker.
  - After every sleep, the worker checks that `lock/pid == $$` and exits if not.
  - The stamp moves forward only once the ref equals the new commit.
  - The push watchdog is based on stalled progress, not a fixed 90 s.
- **Roots:**
  - Claude root = `${CLAUDE_CONFIG_DIR:-$(cygpath "$USERPROFILE")/.claude}`, checked against `transcript_path`.
  - Restore never rewrites line endings: it materialises with `git cat-file`, never through a checkout.
- **Unmapped projects** are restored into a real directory, `~/restored/<name>`, because cross-folder `--resume <id>` may refuse.
- **Extra trigger:** an async `UserPromptSubmit` kick, because `Stop` doesn't fire on Esc or errors.
- **Permission prompts:** command `.md` files carry `allowed-tools: Bash(cloud-sessions:*)`.
- **README states plainly** that this is backup + restore, plus a `pull` command (M2) for a second live machine. It is not real-time two-way sync.

## Workspace manifest (user request, 2026-11-21)
- **What gets recorded:**
  - Each project's launch folder (`cwd`, taken from the SessionStart hook's stdin, and seeded from transcripts at setup).
  - Every git repo found under that folder, up to depth 4, skipping `node_modules` and `.venv`. For each repo: relative path, branch, HEAD sha, unpushed-commit count, uncommitted-changes flag, and all remote URLs.
- **Where it lives:** `~/.cloud-sessions/ws/<enc>.txt`, synced encrypted as `p/<enc>/ws/<mid>`.
- **When it is refreshed:** daily (with the reconcile) and whenever a new project folder appears.
- **On restore:**
  - The manifest's `cwd` drives the folder mapping.
  - `--clone` runs `git clone` for each repo into the remapped folder and checks out the same branch. It falls back to HTTPS with the gh login when SSH keys aren't set up yet.
  - Repos whose commit was never pushed, or which had uncommitted work, are reported: that work cannot be recreated.

## Milestones
| Phase | Scope | Exit criteria |
|---|---|---|
| **M0 spike** | Run in sandboxes under `./.tmp`. Answer 6 questions, listed below the table. | Answers recorded in `docs/M0.md`; design adjusted. |
| **M1 MVP** | Plugin skeleton, hooks, worker (scan, chunk, encrypt, fast-import, push), `setup` (creates the data and vault repos with gh, adds the deploy key, does the first import), `status`, `sync`, `pause`, `verify`, `restore` (home-prefix remap and explicit `--map`), never-sync guard, `tests/run.sh`. | A turn reaches GitHub within about 15 s. A sandbox restore is byte-identical and resumable. Median push ≤ 15 KB. |
| **M2 Multi-machine** | Union and forks, git-remote matching, Claude-driven mapping confirmation, `doctor`, `verify --drill`, settings and plugin restore, compaction. | Two simulated machines plus a restore to a third are correct. A Mac-path vault restores on Windows. |
| **M3 Codex** | Adapter for `~/.codex/sessions/**/rollout-*.jsonl`, `history.jsonl`, and Codex hooks or `notify`. | `codex resume` works after restore. |
| **M4 Hardening** | Keychain DK cache, HMAC'd project keys, POSIX `ControlPersist`, CI on Linux, macOS and Windows. | — |

M0 questions:
1. Does a worker started from an async hook survive Claude or VS Code exiting on Windows? Compare `nohup` with `Start-Process`.
2. Does `--resume` find a session placed in a re-encoded folder?
3. Is the order in the picker and in cleanup based on mtime?
4. Do plugin hooks fire in the VS Code extension?
5. Real thin-push byte counts.
6. Does LibreSSL on macOS accept the openssl flags we use?

## Verification
`tests/run.sh` runs with a temporary `HOME` under `./.tmp` and a `file://` bare remote:
- **T1 round-trip:** setup → sync → restore into a new `HOME` with `--map` → `cmp` is byte-identical.
- **T2 footprint:** 20 appends of 5 KB, recording pack bytes per push.
- **T3 never-sync:** plant credentials, `*.key`, `ide/`, `.claude.json` → none of them appear in the tree.
- **T4:** 50 concurrent hook calls produce one worker, and `git fsck` plus `verify` pass.
- **T5 crash:** `kill -9` mid-commit, then `sync` and `verify` pass.
- **T6 offline → online:** one push with `unpushed=0` afterwards.
- **T7 ciphertext only:** `git cat-file` on any blob shows no JSON. A wrong key fails the HMAC.
- **T8 segmentation edge cases:** partial line, truncation, a 3 MiB single line, local delete.

Then the real thing:
1. Install the plugin from `Rajneesh100/cloud-sessions` on this machine and run `/cloud-sessions:setup`.
2. Chat for a while, then check `/cloud-sessions:status`.
3. Move `~/.claude/projects` aside and run `/cloud-sessions:restore`.
4. `/resume` sessions and keep chatting.
5. Check on GitHub that only ciphertext and small pushes appear.
