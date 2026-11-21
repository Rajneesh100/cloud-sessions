# session-vault: design for a Go binary that syncs Claude Code and Codex sessions to a private GitHub repo (performance and robustness angle)

> Planning output only. I created, modified and deleted no files. The only command I ran was a read-only listing. It confirmed that the Claude Code project directories are named `c--Users-dell-Desktop-cloud-sessions` and `c--Users-dell-Desktop-iot`. The VS Code entrypoint gives a lowercase drive letter, and each name uses a 1:1 `[^A-Za-z0-9]→-` encoding. `projects/` is now 16 MB and `file-history/` is 162 KB. Go, Rust, age and zstd are not installed; git 2.56 is.

---

## 0. Decisions

| Decision | Choice | Why |
|---|---|---|
| Language | **Go** (CGO off). Not Rust. | Cross-compiling to 6 targets is one command in CI. `filippo.io/age` is the reference age implementation. File locks (`LockFileEx`/`flock`) are easy, and detached process spawning is trivial. Rust would give a smaller binary but needs heavier cross-compile tooling, and its age crate is less mature. |
| Local repo writes | **`git fast-import`**: one process per commit, writing to a bare repo with no working tree. Move to an in-process object writer in M5. | Writing a commit takes one process start (~80–100 ms on Windows). Git builds the trees, which avoids hand-rolled tree-sorting bugs. It refuses a non-fast-forward without `--force`, so correctness comes from git itself. |
| Network | **The system `git push` / `git fetch` CLI.** go-git transport is an optional fallback later. | Gives thin packs with deltas against objects the remote already has. Reuses the credentials the user already has (deploy key, `gh auth setup-git`, GCM, ssh-agent), plus proxies, corporate CAs and `http.lowSpeedLimit`. go-git push walks the whole reachable history on every push and has no thin packs. |
| Storage model | **An append-only chunk log per transcript file**: an immutable blob holding exactly bytes `[off, off+len)`. Plaintext and encrypted mode use the same layout. | No large blob is rewritten, so there is no loose-object bloat and no repack pressure. No file can approach GitHub's 100 MB limit. Each chunk costs about the compressed size of the new bytes. Encryption plugs in with no change to the layout. |
| Triggers | Hooks only drop **hints**. A single short-lived worker **scans** for changes and does the work. No permanent daemon by default. | Correctness does not depend on hook payloads or on hooks firing. The next scan after a missed or killed hook still catches everything. |
| Branching | **One branch per machine** (`refs/heads/m/<machineId>`). Push only, never fetch, during normal operation. | Every push is a fast-forward and takes one round trip, with no merge conflicts. Restore takes the union of all branches. |
| Source of truth | The **tip tree of the repo**. Local `state.json` is only a cache and can be rebuilt. | A crash at any point converges correctly on the next run. |

---

## 1. Architecture and components

```
 Claude Code / Codex                 ~/.session-vault/ (machine-local, never synced)
 ┌──────────────┐  hook (async)      ┌─────────────────────────────────────────────┐
 │ Stop,        │ ─► hook.sh ──────► │ dirty/claude, dirty/codex, dirty/flush     │
 │ SubagentStop │    (touch marker,  │ bin/svault-<ver>[.exe]                      │
 │ PreCompact   │     exec svault    │ worker.lock   (OS file lock)                │
 │ SessionStart │     kick)          │ state.json    (cache: offsets, hashes)      │
 │ SessionEnd   │                    │ repo.git/     (bare, autocrlf=false)        │
 └──────────────┘                    │ config.toml, machine-id, id_ed25519(.pub)   │
                                     │ log/svault.log (rotated, 1 MB)              │
                                     └──────────────┬──────────────────────────────┘
       svault kick ──(no lock held?)──► spawn detached `svault worker` ──┐
                                                                         ▼
           worker: scan → chunk/encrypt → fast-import commit → debounce → git push
```

The pieces are:
1. **Plugin**, in a public repo. It holds only shims, hook config and slash commands: no binaries and no secrets.
2. **`svault` binary**. It is downloaded from GitHub Releases on first use, checked against a SHA-256 that the plugin pins, and cached at `~/.session-vault/bin/`. It lives there rather than in `${CLAUDE_PLUGIN_DATA}` so Codex hooks can use it and it survives a plugin uninstall.
3. **Data repo**, a private GitHub repo owned by the user.
4. **Adapters**: `claude`, `codex`, and later others. Each adapter says which roots to scan, how to classify each file (append-log, whole-file or never), and how to compute the portable project key.

---

## 2. Plugin file tree

The plugin is named `session-vault` and the binary `svault`. Plugin names that start with `claude-` are reserved.

```
session-vault/                                  (public GitHub repo = marketplace + plugin + Go source)
├── .claude-plugin/
│   ├── marketplace.json                        {"name":"session-vault","plugins":[{"name":"session-vault","source":"./plugin"}]}
├── plugin/
│   ├── .claude-plugin/plugin.json              {"name":"session-vault","version":"0.1.0","description":"...", "userConfig":{...optional repo slug...}}
│   ├── hooks/hooks.json
│   ├── scripts/hook.sh                         POSIX sh hook entry (≈15 lines)
│   ├── scripts/bootstrap.sh                    download + sha256 verify + atomic rename
│   ├── checksums.txt                           "0.1.0 <target> <sha256>" × 6 targets
│   ├── bin/svault                              sh shim → exec real binary (bin/ is on the Bash tool PATH, so slash commands can call it)
│   ├── commands/setup.md   status.md   restore.md   sync-now.md   doctor.md
│   └── skills/session-vault/SKILL.md           how Claude should drive svault (restore mapping Q&A etc.)
├── cmd/svault/main.go
├── internal/{scan,chunk,crypt,gitio,lock,remap,adapter/claude,adapter/codex,secrets,state}/
├── docs/FORMAT.md                              versioned repo format spec (the contract)
└── .github/workflows/release.yml               GOOS/GOARCH matrix, -trimpath -ldflags "-s -w", attestations
```

### `hooks/hooks.json`

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command",
      "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/hook.sh\" session-start", "timeout": 5 }]}],
    "Stop": [{ "hooks": [{ "type": "command",
      "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/hook.sh\" stop", "async": true }]}],
    "SubagentStop": [{ "hooks": [{ "type": "command",
      "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/hook.sh\" subagent-stop", "async": true }]}],
    "PreCompact": [{ "hooks": [{ "type": "command",
      "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/hook.sh\" pre-compact", "async": true }]}],
    "SessionEnd": [{ "hooks": [{ "type": "command",
      "command": "\"${CLAUDE_PLUGIN_ROOT}/scripts/hook.sh\" session-end", "timeout": 1 }]}]
  }
}
```

### `scripts/hook.sh` (logic)

```sh
#!/bin/sh
V=0.1.0; H="$HOME/.session-vault"; B="$H/bin/svault-$V"; [ "$OS" = Windows_NT ] && B="$B.exe"
mkdir -p "$H/dirty" 2>/dev/null; : > "$H/dirty/claude"; [ "$1" = session-end ] && : > "$H/dirty/flush"
[ -x "$B" ] && exec "$B" hook "$1" --tool claude        # binary reads stdin (≤50 ms) for transcript_path hint, kicks worker, exits
( "${CLAUDE_PLUGIN_ROOT}/scripts/bootstrap.sh" "$V" "$B" >/dev/null 2>&1 & )   # first run: fetch binary in background
cat >/dev/null; exit 0                                   # never block, never exit 2
```

- The dirty marker is written before anything can fail, so nothing is missed while the binary is still downloading.
- `svault hook session-start` does no network work. It kicks a catch-up scan. When `state.json` says "repo has sessions from other machines not present locally", it emits a one-line `systemMessage`: *"session-vault: 42 sessions from 'mac-old' available. Run /session-vault:restore"*.
- **On Windows, Git for Windows (Git Bash) is required.** Claude Code's hooks default to Git Bash there, and git is needed for push anyway.

---

## 3. What gets synced

The selection is an **allowlist**. Anything not on it is never read.

### Claude (`~/.claude`)

| Local path | Repo class | Reason |
|---|---|---|
| `projects/<enc>/<sid>.jsonl` | **append-log** | The session transcripts that `--resume` reads. Append-only (verified by prefix hash). |
| `projects/<enc>/<sid>/subagents/**/*.jsonl`, `workflows/**/journal.jsonl` | append-log | Subagent and workflow transcripts, needed for a complete restore. |
| `projects/<enc>/<sid>/**` other files (`*.meta.json`, `workflows/scripts/*.js`, `tool-results/*`) | whole-file | Small or write-once. The transcript may reference them. |
| `projects/<enc>/memory/**` | whole-file | Per-project auto-memory. High value and tiny. |
| `settings.json`, `CLAUDE.md`, `keybindings.json`, `agents/**`, `commands/**`, `output-styles/**`, `skills/**` except `skills/synced/` | whole-file, `config/` | User customisation. `settings.json` is secret-scanned (`env`, `apiKeyHelper`). |
| `plans/**`, `todos/**` | whole-file | Small and useful. |
| `file-history/<sid>/*` | whole-file, **opt-in** (default on, 50 MB per-file cap) | Restores `/rewind`. Holds copies of project files that could include `.env`. |

**Never synced** (hard-coded, the user cannot override):
- `.credentials.json`
- `sessions/*` (pid registry and `*.key`)
- `ide/*.lock` (authToken)
- `~/.claude.json` and `backups/` (machineID, userID, oauthAccount, caches)
- `shell-snapshots/`, `session-env/`, `cache/`, `plugins/`, `skills/synced/`, `.last-cleanup`, `mcp-needs-auth-cache.json`, `debug/`, `logs/`
- anything matching `*.key`, `*.pem`, `id_*`, `.env*` at the top level

Codex rules are in §8.

### Repo layout (format v1)

```
vault.json                                   {"format":1,"created":"...","enc":{"mode":"none|age","recipients":["age1..."],"identity":"keys/identity.age"}}
.gitattributes                               * -text
machines/<machineId>.json                    {"host","os","home","created","pathMap":{"<projectKey>":"<abs path>"}}
keys/identity.age                            (encrypted mode) X25519 identity wrapped with passphrase (age scrypt)
claude/
  projects/<projectKey>/project.json         {"key","gitRemote","cwds":{"<machineId>":["c:\\Users\\dell\\Desktop\\iot"]},"encodedDirs":[...]}
  projects/<projectKey>/memory/MEMORY.md ...
  sessions/<sid[0:2]>/<sid>/meta.json        written once per generation: {"tool":"claude","sid","projectKey","encodedDir","cwd","machine","gen","created"}
  sessions/<sid[0:2]>/<sid>/main.log/g<gen>/b<bucket:04>/<off:012>.c[.age]
  sessions/<sid[0:2]>/<sid>/x/<path relative to <sid>/>            whole files
  sessions/<sid[0:2]>/<sid>/x/<rel>.jsonl.log/g<gen>/b<..>/<off>.c   subagent logs
  file-history/<sid>/<16hex>@v<N>[.age]
  config/settings.json, CLAUDE.md, agents/..., commands/..., skills/..., plans/...
codex/
  sessions/YYYY/MM/DD/<rollout-name>.log/g<gen>/b<..>/<off>.c[.age]
  archived_sessions/<rollout-name>.log/...
  history/<snapshot-gen>.jsonl.log/...       (see §8)
  config/AGENTS.md, skills/..., memories/..., config.toml (sanitized)
```

- **Chunk naming makes the files self-describing.** `<off>` is the starting byte offset in the original file. On restore, chunks are concatenated in offset order, and each next offset must equal the previous offset plus its length. A gap or an overlap is reported as an error, never patched silently.
- **Buckets**: `b<off / 64 MiB>`. They keep the trees that change on each push small, at ≤ a few hundred entries.
- **`gen`** is bumped when a file stops being a pure append (§4.3). Old generations are never deleted.
- **Sessions are keyed by `sessionId`, not project.** A wrong project mapping therefore never forces data to move, because project identity is only metadata.
- **`projectKey`** is the normalised git remote when one exists, read directly from `<cwd>/.git/config` with no git process (for example `gh-rajneesh100-iot`). Otherwise it is `local-<basename>-<sha8(first-seen encodedDir lowercased)>`.

### Local cache (`~/.session-vault/state.json`, written atomically by tmp+rename)

```json
{"v":1,"machine":"7f3c…","branch":"m/7f3c…","lastPushedTip":"<sha>","files":{
  "C:/Users/dell/.claude/projects/c--Users-dell-Desktop-iot/a4c5….jsonl":
    {"cls":"log","repo":"claude/sessions/a4/a4c5…/main.log","gen":1,"off":8494786,
     "size":8494786,"mtimeNs":…,"headH":"sha256(first 4K)","tailH":"sha256(4K before off)"}}}
```

`svault reindex` rebuilds this file from the tip tree: it takes the last chunk's offset plus its length for each log, and re-hashes the local prefixes.

---

## 4. Sync engine

### 4.1 Triggers and debounce
- **Hooks** touch a marker and run `svault kick`. `kick` tries a **non-blocking OS file lock** on `worker.lock`. If the lock is free, kick spawns `svault worker` detached and exits:
  - Windows: `DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB`
  - Unix: `setsid`
  
  If the lock is held, the marker alone is enough, because the running worker polls marker mtimes.
- **Worker loop**:
  1. Every 2 s, compare marker mtimes. Also do a 60 s safety rescan.
  2. On a change, **scan**: `os.ReadDir` walk of the allowlisted roots, comparing `(size, mtimeNs)` against state. For 2,000 files on NTFS this takes about 10 ms, with no per-file stat call.
  3. **Commit and push** once one of these holds:
     - `quiet ≥ 10 s` since the last detected change, or
     - `oldest unpushed change ≥ 60 s`, or
     - the `flush` marker is present (SessionEnd or PreCompact), which forces an immediate push.
  4. **Exit** after 90 s idle with nothing unpushed. Before exiting, release the lock, re-read the marker mtimes, and take the lock again if anything changed while exiting. That closes the lost-wakeup race.
- **One commit per push.** Local commits are not needed for crash safety, because the source files remain on disk. A single commit per push therefore minimises commit and tree objects.
- **Optional (M5)**: `svault service install` sets up a launchd agent, systemd user unit or Task Scheduler "at logon" task that runs `svault sweep` every 15 min. It covers Codex Desktop, Claude Desktop and crashed sessions. It is off by default, because the goal is "super light".

### 4.2 Locking and concurrency
- The **OS advisory lock** (`LockFileEx` / `flock`) is released by the kernel when the process dies, so stale-lock heuristics are not needed.
- Only the worker touches `repo.git`. Any number of concurrent Claude or Codex sessions simply touch markers.
- **Plugin upgrade while a worker runs**: a newer `kick` writes `want-version`. The old worker finishes its current push and exits. The newer kick, polling the lock for ≤3 s, then starts its own worker.

### 4.3 Reading append-logs correctly
For each changed log:
1. Open with shared read access. Go's default on Windows includes `FILE_SHARE_WRITE`, so this never blocks Claude.
2. Check `headH` and `tailH`.
   - **If they match and `size > off`**: read `[off, size)`, then **trim to the last `\n`**, because the transcript is written asynchronously and may hold a partial line. If no newline exists yet, wait.
   - **If they don't match, or `size < off`**: the file was rewritten or truncated. Bump `gen` and upload the whole file as a new generation. This is correct but costly, so it is logged and shown in `status`.
3. Run a secret scan on the new bytes only (§7) and emit a chunk.

**Whole files**: hash in-process. If the git blob id changes, stage the file.

**Deletions are never propagated**. Claude's 30-day cleanup is ignored, and a missing local file is marked `localMissing` in state. `svault forget <sid>` is the only way to drop something from the tip, and history still keeps it unless `svault purge` is run.

### 4.4 Committing
Build one `fast-import` stream:
- `commit refs/heads/m/<id>`
- `from <lastTip>`
- `M 100644 inline <path>` + `data <n>` for each new chunk or whole file

There are no `D` commands except in an explicit forget. fast-import refuses a non-fast-forward, which gives a compare-and-swap on the ref. Every 50 pushes, while idle, the worker runs `git repack -d -l` to merge fast-import's small packs.

### 4.5 Pushing and offline behaviour
- Command: `git push --quiet origin refs/heads/m/<id>` with a 30 s timeout, `GIT_TERMINAL_PROMPT=0`, `GCM_INTERACTIVE=never`, `ssh -o BatchMode=yes -o ConnectTimeout=10`, and `http.lowSpeedLimit=1000` / `lowSpeedTime=20`.
- **Offline** is not a special case. Commits pile up locally (the branch is ahead) and the next successful push sends everything in one thin pack. Retry backoff runs 15 s → 30 s → 1 m → … → 30 m (capped), and resets on any hook kick.
- Error classes are listed in §10.

---

## 5. Data footprint per push

**A typical text turn** (prompt, 2–4 tool calls with results, assistant reply) appends about 6–12 JSONL lines × 1.6 KB median, so **about 10–20 KB raw**.

| Item | Plaintext | Encrypted (age + flate, M3) |
|---|---|---|
| New chunk blob, zlib'd by git (~43% for small fresh text) | 4–9 KB | — |
| Same chunk, flate-compressed with the **previous 32 KB of the session as preset dictionary**, then age (+~200 B header) | — | **~2.5–6 KB** (dictionary context brings it near whole-file ratios of ~25%) |
| Commit object | ~0.25 KB | ~0.25 KB |
| ~7 changed trees, deltified by the thin pack against remote trees | ~0.4–0.7 KB | ~0.4–0.7 KB |
| `meta.json` | 0 (written once) | 0 |
| **Pack payload** | **~5–10 KB** | **~3–7 KB** |
| Connection overhead (TLS ~5–7 KB, ref advertisement, HTTP headers; SSH ~3–5 KB) | +7–10 KB | +7–10 KB |
| **Wire per push** | **~12–20 KB** | **~10–17 KB** |

- An image-heavy turn costs about 75% of the base64 image size per image. The data is already compressed, so nothing more can be saved.
- Batching matters most, because 60–70% of the bytes are connection overhead. The 10 s quiet / 60 s cap typically folds 2–5 turns into one push.
- Expected daily traffic for this user: ~0.3 MB of compressed data plus ~150 pushes × 12 KB ≈ **2–3 MB/day**.
- Repo growth: ~100–150 MB/year in plaintext and ~1.3× that encrypted. Encrypted growth is much better than "re-encrypt the whole file" thanks to the dictionary trick.
- **Rejected options**:
  - Compressing or encrypting whole files: each push resends the full file, 1,000–2,000× worse.
  - git-crypt: same problem.
  - `--rsyncable`: fragile, and the flag is missing on some platforms.
  - Splitting base64 images into side files: breaks byte-exact restore and saves almost nothing on the wire.
- **M5, persistent transport**: an in-worker go-git HTTPS transport with a keep-alive `http.Client` would skip the TLS handshake on pushes within ~60 s of each other, saving ~5–7 KB per push. It ships only if measurements justify the complexity.

---

## 6. Multiple machines

- **Identity**: `machine-id` is a random UUIDv4 chosen at setup. The branch is `m/<id>`, and `machines/<id>.json` records the host, OS, home directory and path map.
- **Normal operation is push-only.** No machine ever needs another machine's data.
- **New or restored machine**: `git clone --bare --depth 1 --no-single-branch` gets the tips of all `m/*` branches. The first commit on the new branch is a **merge commit whose parents are all fetched tips** and whose tree is the union. Every object is already on the server, so the push costs almost nothing, and the newest machine's branch becomes a complete snapshot.
- **Union rules**:
  - Logs: for each (session, file), take the chunk set that reaches the highest offset. Chunks at the same offset with different content mean the logs diverged.
  - Whole files: take the version from the newest commit, by committer time.
  - `project.json`: union of `cwds`.
- **Divergence** happens when the same session is resumed independently on two machines, so both append different bytes after offset X. The longer branch wins and is restored. The other is written to `~/.session-vault/conflicts/<sid>.<machine>.jsonl` and reported. The tool never splices transcripts.
- **Machine-id collision** (a cloned disk image or a copied `~/.session-vault`): the push is rejected as non-fast-forward. `svault` fetches the branch, sees commits it does not know, and stops. `doctor` then offers `svault reid`, which creates a new id whose first commit merges both tips.

---

## 7. Security and secrets

- **The repo must be private.** At setup, and then at most every 6 h before a push (result cached), `gh api repos/{o}/{r} --jq .private` runs, or an unauthenticated `GET` that returns 404 does the job. If the repo is public, pushes are refused and the reason is shown in `status`.
- **Auth.** The default is **one SSH deploy key with write access per machine**:
  - Setup generates it with `ssh-keygen -t ed25519 -N ""` as `~/.session-vault/id_ed25519`.
  - Setup registers it with `gh repo deploy-key add … --allow-write --title svault-<host>`.
  - The repo's `core.sshCommand = ssh -i <key> -o IdentitiesOnly=yes -o BatchMode=yes`.
  - Its scope is a single repo, with no expiry. A lost laptop is handled by deleting that one key on GitHub.
  - **Fallback**: existing git credentials via `gh auth setup-git`. This has the least friction but is scoped to all of the user's repos.
  - If port 22 is blocked, `ssh.github.com:443` is used.
- **Encryption** (age, M3). Setup asks; the recommended answer is **on**.
  - Background jobs encrypt to an X25519 **public** recipient, so a background process never holds the secret key.
  - **The secret identity is stored in the repo itself, wrapped with a user passphrase** (`keys/identity.age`, age scrypt). On a new machine the user needs only GitHub access and the passphrase, so losing the laptop does not mean losing the key.
  - Setup also shows `AGE-SECRET-KEY-…` once, for a password manager.
  - File names still leak session UUIDs and project keys. Optional `--hash-names` HMACs the project keys.
- **Plaintext mode**: no redaction, because redaction breaks exact `--resume`. Instead there is a **local warning** when new bytes match high-confidence patterns: `AKIA…`, `ghp_`/`github_pat_`, `sk-ant-`, `sk-…`, `xox[bp]-`, `-----BEGIN … PRIVATE KEY`. The warning is written to `status` and fed into the next SessionStart `systemMessage`, and it says encryption is recommended.
- **GitHub push protection** (org repos that have Secret Protection) shows up as a rejection containing `GH013` or `secret`. The worker:
  1. Stops retrying.
  2. Sets state to `BLOCKED_SECRET` and keeps committing locally.
  3. Shows three options:
     - (a) use GitHub's bypass URL from stderr and then `svault sync-now`;
     - (b) `svault encrypt --migrate`, which rewrites the *unpushed* commits into encrypted chunks;
     - (c) `svault drop-unpushed <sid>`.
- **`settings.json`**: if `env` or `apiKeyHelper` contains values that look like secrets, plaintext mode stores the file with those values replaced by `"__SVAULT_REDACTED__"`. This is the **one exception to no-redaction**, because settings are not replayed by resume. The full file is stored in encrypted mode.

---

## 8. Codex adapter

| Codex path | Class |
|---|---|
| `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` and `archived_sessions/*` | append-log (single writer, append-only) |
| `history.jsonl` | **snapshot-log**: append-log, but a shrink is expected when `history.max_bytes` compaction runs, so it bumps the gen quietly |
| `AGENTS.md`, `skills/`, `memories/`, `hooks.json` | whole-file |
| `config.toml` | whole-file. `[projects."<abs>"]` trust entries are kept as-is and remapped on restore |
| `auth.json`, `state_*.sqlite*`, `log/`, `version.json`, caches | **never synced** (the SQLite file is a live database; Codex rebuilds it from the rollouts) |

- **Trigger**: `svault setup --codex`, with the user's consent, *merges* async `Stop` and detached `SessionEnd` entries into `~/.codex/hooks.json`. It uses `commandWindows` pointing at the `.exe`, so no shell is needed on Windows. The user must then approve the hooks once with `/hooks` in Codex. The fallback is a chained `notify` entry if the user refuses the trust step. The M5 sweep service also covers Codex Desktop.
- **Restore**: rollouts go back to the same date path, which does not depend on the project path. The default `codex resume` picker filters by stored `cwd`, so restore offers **`--rewrite-cwd`** on the local copy (see §9). Otherwise it tells the user to run `codex resume --all` or resume by id. Then it runs Codex once so the state database is backfilled. Whether that backfill covers restored files needs a test (M0).

---

## 9. Restore on a new machine and path remapping

**User steps (about 3 minutes):**
1. Install Git (Windows), `gh`, and Claude Code, then run `gh auth login`.
2. `claude plugin marketplace add rajneesh100/session-vault` and `claude plugin install session-vault@session-vault`.
3. In Claude, run `/session-vault:restore`. Or from a shell: `svault restore --repo rajneesh100/claude-sessions`.

**What `restore` does:**
1. Bootstraps the binary.
2. Sets up auth: offers a deploy key, or falls back to gh credentials.
3. Clones the repo: `clone --bare --depth 1 --no-single-branch`, about 6 MB for this user today, a few seconds.
4. If encrypted, asks for the passphrase and unwraps the identity in memory.
5. **Builds the project map.** For each `projectKey`:
   - **Git-remote match**: walk configured code roots (`~/code`, `~/dev`, `~/Desktop`, `~/src`, `~/projects`, 2 levels deep) and read `.git/config` remotes directly. A normalised remote that matches the key maps the project automatically.
   - **Home-relative default**: `C:\Users\dell\Desktop\iot` becomes `$HOME/Desktop/iot` on the new OS.
   - The table is shown through the slash command. Claude drives a short Q&A via `SKILL.md`, and the user confirms or edits rows. Projects left unmapped are still restored under their original encoded directory, so they can be resumed by id.
   - The final map is saved to `machines/<newId>.json`.
6. **Writes each session file**:
   - Target: `~/.claude/projects/<encode(newPath)>/<sid>.jsonl`, where `encode` = every `[^A-Za-z0-9]` → `-`, 1:1.
   - Restored files go into the existing case variant of a directory if one exists.
   - Long paths (over ~200 characters) are a known gap. If the encoding hashes them, `doctor` checks that `/resume` finds them.
   - Assembly: concatenate the chunks, decrypting and inflating them in order when encrypted, write to a temporary file, check that the length equals the last offset plus its length, then rename.
   - **Never clobber**:
     - local file missing → write it;
     - local file is a strict prefix → extend it;
     - restored data is a prefix of the local file → skip;
     - the two diverge → write to `conflicts/`.
   - Session subdirectories, memory, `file-history`, and config go to their places. Config is merged only after showing a diff, and existing files are never overwritten silently.
7. Sets each file's mtime to the transcript's last timestamp, so `/resume` sorts sessions correctly. **Then it offers to raise `cleanupPeriodDays`** (for example to 3650) in `settings.json`, with consent. Without that, Claude's cleanup would delete restored sessions older than 30 days on its next run. They would still be in the vault, but missing locally.
8. Creates this machine's branch with the union merge commit (§6), seeds `state.json` with the offsets just written so nothing is re-uploaded, and starts syncing.
9. Prints `claude --resume <sid>` examples and the per-project counts.

**Transcript contents are not rewritten** (decision). `--resume` locates sessions by directory and `sessionId`, and old absolute paths are only text to the model.

**`--rewrite-cwd` is opt-in, and needed for the Codex picker.** It rewrites `cwd` and `workingDirectory` fields in the local copy only. `state.json` then records `{"localBase": L1, "repoBase": L0}`, so later appends map local offset `L1+k` to repo offset `L0+k`, and the repo prefix is never re-uploaded.

---

## 10. Setup UX and commands

| Command | Behaviour |
|---|---|
| `/session-vault:setup` (= `svault setup`) | 1. Checks git, gh and Git Bash. 2. Asks for a repo slug, or creates `gh repo create <user>/claude-sessions --private`. 3. Verifies the repo is private. 4. Deploy key. 5. Encryption yes/no plus passphrase. 6. Machine id. 7. **Initial import** of all existing sessions, with a progress bar; about 6 MB, under 30 s. 8. Offers `cleanupPeriodDays`. 9. Offers `--codex`. |
| `/session-vault:status` | Repo; branch; last push (age); unpushed bytes and changes; worker running?; backoff or error state; secret warnings; per-tool session counts; vault size; other machines and their last-seen time. |
| `/session-vault:sync-now` | Kick plus flush, waiting up to 30 s for the push result. |
| `/session-vault:restore` | §9. |
| `/session-vault:doctor` | Checks the binary checksum, lock, repo `fsck --connectivity-only`, auth (`git ls-remote`), repo privacy, state vs tree (`reindex --dry-run`), hook firing (last marker time), Codex hook trust, and whether the restored dirs resolve. |
| CLI only | `svault forget`, `purge`, `reid`, `encrypt --migrate`, `compact` (yearly history squash per branch), `service install/uninstall`, `uninstall [--purge]` |

---

## 11. Failure modes

| Failure | Handling |
|---|---|
| Hook not fired or killed, or the Claude process crashed | The next hook, SessionStart catch-up scan or optional sweep scans everything. Data is never lost while the file stays on disk. |
| Laptop dies mid-session | At most about 60 s (the push cap) plus the transcript's own write lag is lost. |
| Crash between fast-import and saving state | The tip tree is the truth. On start the worker compares state with the tree, recomputes offsets, and skips duplicates: chunk paths are deterministic, so a re-emitted chunk has the same path and content. |
| Partial last line | Data is synced only up to the last `\n`. |
| Transcript rewritten or truncated by a future Claude version | Hash mismatch → new `gen`, full upload, a warning in status. Correct, but expensive. |
| Claude's 30-day cleanup | Deletions are ignored. Restore offers to raise `cleanupPeriodDays`. |
| Offline or timeout | Commits accumulate locally and push later with backoff. |
| Auth revoked or deploy key deleted | `AUTH_FAILED` state. Pushes stop, commits continue, SessionStart shows a message, and `doctor` offers to re-key. |
| Non-fast-forward rejection | Machine-id collision → §6 reid flow. |
| GH013 push protection | `BLOCKED_SECRET` → §7 options. |
| Repo turned public | Pushes refused and an alert raised. |
| Repo approaching 1 GB | Status warns at 750 MB. `svault compact` squashes per branch: an orphan commit with the same tree, force-pushed to the user's own branch, costing near-zero bytes. |
| A single file over 50 MB (file-history, tool-results) | Skipped and listed in status. Transcripts are chunked and are never affected. |
| Binary download fails, AV quarantine, checksum mismatch | Markers keep accumulating. The shim retries with backoff, `doctor` explains, and a manual download URL is printed. A checksum mismatch is never executed. |
| Concurrent kicks (20 sessions) | The OS lock means a single worker. The rest just touch markers. |
| Disk full | fast-import fails cleanly, the ref is unchanged, and the error goes to status. |
| CRLF corruption | Bare repo with `core.autocrlf=false` and `* -text`. Restore writes bytes from `cat-file` / the Go reader, never through a checkout. |
| Clock skew | Irrelevant: ordering uses offsets, and union picks "newest commit" only for whole config files. |
| Plugin update while the worker runs | Version handoff (§4.2). |

---

## 12. Milestones

**M0, spike (1–2 days).** Verify the risky assumptions:
1. An async hook that spawns a detached process survives on Windows from Git Bash, including `CREATE_BREAKAWAY_FROM_JOB` and with VS Code closing.
2. `/resume` and `claude --resume <id>` list sessions placed into a *different* encoded directory with a stale internal `cwd`.
3. fast-import + thin-push byte counts on real data (`GIT_TRACE_PACKET`, `GIT_TRACE2_EVENT` pack sizes).
4. The plugin's `bin/` is on the Bash tool PATH, and `${CLAUDE_PLUGIN_ROOT}` expands in hook commands on Windows.

**M1, MVP: Claude only, plaintext, one machine.**
- Binary with scan, chunk-log, fast-import, push and debounce.
- Hooks, the bootstrap download, and `setup` (existing gh credentials plus the privacy check).
- `status`, `sync-now`, and `restore` with home-relative remap plus a manual map.
- Release CI for 6 targets.
- Acceptance: everything in §13 for single-machine use.

**M2, multi-machine and completeness.**
- Per-machine branches with union restore, conflicts and reid.
- Deploy keys and git-remote project matching.
- Memory, config, file-history and subagents.
- `doctor`, `forget`.

**M3, security.**
- age encryption with the passphrase-wrapped identity and flate-dictionary chunks.
- Secret-pattern warnings, GH013 handling, `encrypt --migrate`, `--hash-names`.

**M4, Codex adapter.**
- Hooks merge plus the trust guide, `notify` fallback, `--rewrite-cwd` with offset mapping, and a state-database backfill check.

**M5, optimisation and optional pieces.**
- In-process object writer (removes the fast-import spawn) and a go-git keep-alive transport (if measured worthwhile).
- Sweep service, cold sealing of idle sessions into one file per session, `compact`.
- PowerShell-only Windows support (exe hooks without Git Bash).

---

## 13. Test and verification plan

**Unit and property tests:**
- `encode()` produces exactly `c--Users-dell-Desktop-iot` / `-Users-raj-code-iot`.
- Chunk-log round trip: random append sizes, partial lines, interleaved truncations and rewrites → the reassembled bytes equal the source for every generation.
- Encrypted round trip, including the dictionary chain.
- Union and divergence rules on synthetic branches.
- Project-key normalisation of git remotes (ssh, https, `.git` suffix, case).

**Crash injection:**
- Kill the worker at each step: after reading, mid fast-import, after the ref update, before saving state, mid push.
- `reindex` must converge, and the tree must have no duplicate or missing bytes (checked with `svault verify`, which compares local files to the tree for every log).

**Concurrency:**
- 20 parallel kicks plus 3 live writers appending at 1 KB per 100 ms for 10 minutes.
- Exactly one worker at a time, a contiguous chunk chain, and no lost bytes.

**Footprint (against a local `file://` remote and a real private GitHub repo):**
- Replay this machine's 16 MB of real transcripts as their recorded turn-by-turn appends, using record timestamps compressed 100×.
- Measure the pack bytes and wire bytes for each push.
- **Acceptance**:
  - text-turn pack median ≤ 10 KB and wire ≤ 20 KB;
  - hook latency p95 ≤ 150 ms on Windows and ≤ 30 ms on macOS/Linux;
  - worker CPU ≤ 1% averaged over an active hour.

**Network and auth chaos:**
- Offline for 2 h then reconnect (one push carries everything).
- Revoke the deploy key mid-session.
- Make the repo public (pushes must stop).
- An org repo with push protection plus a planted `ghp_` test token (must reach `BLOCKED_SECRET`).

**Cross-OS end to end, CI matrix windows, macos and linux:**
- Machine A syncs, then machine B restores into a different home and OS.
- Then `claude --resume <id> -p "reply with OK"` must load full history, checked with a cheap model and a fixed prompt.
- `/rewind` file-history must be present.
- Codex: restore, then `codex resume <id>`, and the default picker after `--rewrite-cwd`.

**Manual dogfooding:** a 1-week soak on this Windows machine before the release candidate.

---

## 14. Honest weaknesses

1. **Distribution is the biggest cost.**
   - It needs a release pipeline for 6 targets, first-run download, checksum pinning and version handoff.
   - Unsigned Go binaries sometimes trip Windows Defender false positives, and signing costs money.
   - "The plugin downloads an executable" is a trust ask. Shipping binaries inside the plugin would make every update about 25 MB, which contradicts "super light".
   - The repo format (`docs/FORMAT.md`) is deliberately simple, so a bash+git implementation could produce identical repos if the binary route proves too heavy.
2. **It is not truly self-contained.** The MVP still needs system git, and on Windows Git Bash. A pure-Go transport (M5) could remove that later, at the cost of the thin-pack advantage.
3. **Protection is hook-driven.** Sessions in Claude Desktop or cloud sessions, and anything written while no hooked client is running, are covered only by the optional sweep service. The worst-case loss window is about 60 s.
4. **It relies on undocumented on-disk formats.** It assumes append-only JSONL and the directory encoding. If a version starts rewriting transcripts, generation bumps keep it correct but expensive. If storage moves to SQLite, the adapter must be rewritten. Long-path encoding is unverified.
5. **Path remapping is heuristic.** Unmatched non-git projects need user confirmation. How `/resume` and Codex pickers treat a stale internal `cwd` must be confirmed in M0.
6. **Chunk count grows** with the number of pushes per session: hundreds for a long session, tens of thousands of small files a year. Restoring on Windows NTFS slows (estimated ~30 s for 50k files) until cold sealing (M5) ships, and sealing re-uploads each session once.
7. **Encryption trade-offs.** If the passphrase is lost and the recovery key was not saved, the whole backup is lost. The repo can no longer be browsed on GitHub, and it grows about 1.3× faster.
8. **Plaintext mode keeps any pasted secret in GitHub history permanently.** The local warnings do not prevent it.
9. **Divergent edits to the same session across machines cannot be merged.** One copy is kept and the other goes to `conflicts/`.
10. **TLS and connection overhead dominates per-push bytes.** "Push on every change" therefore really means about 10–20 KB per push, with batching as the main lever.
11. **It cannot recover the sessions already lost with the Mac.** It protects from installation onward.
