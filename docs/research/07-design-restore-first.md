# session-sync: restore-first design for syncing Claude Code and Codex sessions to a private GitHub repo

## 0. Scope, angle and tech choice

This design starts from one moment: a dead Mac, a brand-new Windows laptop with a different username, and `/resume` showing every old session within a few minutes. Every decision below follows from that moment.

Facts I checked read-only on this machine (not from the research):
- Project directories are `projects/c--Users-dell-Desktop-cloud-sessions` and `projects/c--Users-dell-Desktop-iot`. The drive letter is lowercase because this is the VS Code entrypoint.
- The current session already has `<sid>/subagents`, `<sid>/tool-results` and `<sid>/workflows`.
- `cwd` appears in three spellings in one file: `c:\…`, `C:\…` and `/c/…`. It also takes subdirectory values (`iot\deep-view`, `iot\santoni\…`) while the directory name stays fixed by the launch cwd. So the launch cwd must be **derived** by picking the `cwd` value whose encoding equals the directory name (case-insensitive). The first record's cwd is not reliable for this.
- `file-history/<sid>/<16hex>@v<N>` exists for 3 sessions. `.last-cleanup` exists, so cleanup is active.
- Available tools: ssh, ssh-keygen, openssl and gpg. Missing: age, zstd, jq, node and python.

**Tech: one static Go binary `ssync` (about 6–8 MB, no runtime). It uses the system `git` only for transport (thin-pack push and partial clone).** The rejected alternative is bash plus git. Reasons:
- Encryption needs age. Age is installed nowhere by default, and openssl has no AEAD in `enc`. `filippo.io/age` can be embedded.
- Restore needs real JSON handling: launch-cwd derivation, Codex `cwd` remapping, and `.codex/hooks.json` merging. jq is absent.
- Each process start costs about 80 ms on Windows. A bash worker that shells out to sed, grep and sha256sum would cost seconds per sync. Go does chunking, hashing (including a serialisable sha256 state), gzip, age, detaching and keychain access inside one process.
- Detaching from Claude's 1.5 s SessionEnd budget works the same way on all OSes (`DETACHED_PROCESS` on Windows, `setsid` on POSIX).
- Cost: a release pipeline and a binary-trust story (section 11).

## 1. Architecture

```
 Claude Code / Codex hooks ──► bin/ssync (sh launcher) ──► ~/.claude-sync/bin/<ver>/ssync[.exe]
   Stop/SubagentStop/PreCompact (async): write dirty marker, spawn worker if lock free, exit (<30 ms)
   SessionEnd (≤1 s): flush-now marker + detached worker, exit
   SessionStart (sync, ≤5 s): JIT-restore sessions for this cwd, run a sweep, warnings via systemMessage only
                                     │
                     single worker (mkdir lock) ──► stream engine (append-only chunks, sha256 prefix state)
                                     │                 ├─ age encrypt (public recipient only)
                                     │                 └─ git fast-import → refs/heads/m/<machine>
                                     └─ debounced `git push origin m/<machine>` (own branch only, never fetch)
 GitHub private repo  ◄─ union of all m/* branches ─► restore / verify / pull on any OS
```

Local home is `~/.claude-sync/` (`%USERPROFILE%\.claude-sync`). It is deliberately **not** `${CLAUDE_PLUGIN_DATA}`, because that directory is deleted on uninstall, and Codex shares this one. Contents:

- `config.toml`: repo, mode, debounce, includes, project search roots, path rules.
- `repo.git`: bare **partial clone** (`--filter=blob:none`). It holds commits and trees, so it can build new commits without the history blobs.
- `state/streams.json`: one entry per stream. This is a cache that can be rebuilt from the tree with `ssync reindex`.
- `state/machine.json`, `queue/dirty/<agent>-<session_id>`, `lock/`, `log/ssync.log` (rotates at 1 MB), `forks/`.
- `ssh/id_ed25519`: deploy key, mode 0600 or user-only ACL.
- `bin/<ver>/`, plus `bin/current/` as a stable path for Codex hooks.
- The age identity is kept in the OS keychain (Credential Manager, Keychain or libsecret through go-keyring). It is never stored in the plugin directory or in the repo in plaintext.

## 2. Plugin file tree

The plugin lives in a public repo, which doubles as its own marketplace. It contains no secrets.

```
session-sync/
  .claude-plugin/plugin.json
  .claude-plugin/marketplace.json        # {"name":"session-sync","plugins":[{"name":"session-sync","source":"./"}]}
  hooks/hooks.json
  bin/ssync                              # POSIX sh launcher (runs in Git Bash on Windows)
  bin/ssync.cmd                          # for cmd/PowerShell terminals
  bin/checksums.txt                      # pinned sha256 per os/arch for this plugin version
  skills/{setup,restore,status,verify,map,push,pause,forget}/SKILL.md
  codex/hooks.fragment.json              # merged into ~/.codex/hooks.json by `ssync codex enable`
  README.md  SECURITY.md  LICENSE
src/ (Go module): cmd/ssync; internal/{agent/claude,agent/codex,stream,crypt,vault,remap,restore,verify,hook,lock,keyring,scan}
.github/workflows/release.yml            # goreleaser: darwin/linux/windows × amd64/arm64, cosign signatures + SLSA provenance
```

The name `session-sync` avoids the reserved `claude-` prefix, so commands appear as `/session-sync:setup` and so on.

`plugin.json`: `{"name":"session-sync","version":"0.1.0","description":"Encrypted append-only backup of Claude Code/Codex sessions to your private GitHub repo; restore on any OS"}`. Hooks are found automatically at `hooks/hooks.json` and are not declared again. There is no `userConfig`: configuration lives in `~/.claude-sync/config.toml` so Codex and the CLI can share it.

The launcher's fast path is `exec "$HOME/.claude-sync/bin/$VER/ssync" "$@"`. If the binary is missing:
- A `hook …` invocation exits 0 silently. A hook never downloads anything.
- Any other invocation downloads the release asset with curl, checks it against `checksums.txt`, and then runs it. The four binaries are not shipped inside the plugin, because every plugin update would otherwise pull about 30 MB.

`hooks/hooks.json`:

```json
{
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/bin/ssync\" hook --agent claude session-start", "timeout": 5 }] }],
    "Stop":         [{ "hooks": [{ "type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/bin/ssync\" hook --agent claude stop", "async": true }] }],
    "SubagentStop": [{ "hooks": [{ "type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/bin/ssync\" hook --agent claude stop", "async": true }] }],
    "PreCompact":   [{ "hooks": [{ "type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/bin/ssync\" hook --agent claude precompact", "async": true }] }],
    "SessionEnd":   [{ "hooks": [{ "type": "command", "command": "\"${CLAUDE_PLUGIN_ROOT}/bin/ssync\" hook --agent claude session-end", "timeout": 1 }] }]
  }
}
```

Hook rules:
- Every hook exits 0, never 2, and writes nothing to stdout except an optional `{"systemMessage":…}`.
- Hooks never use `additionalContext`, so the model's context stays clean.
- If ssync is not configured, every hook is a no-op.

## 3. What is synced

The policy is an allowlist, plus a hard-coded denylist that is checked again on every tree path before commit.

| Source | Treated as | Reason |
|---|---|---|
| `projects/*/<sid>.jsonl` | **stream** | Main transcript; append-only |
| `projects/*/<sid>/subagents/**/*.jsonl`, `…/workflows/**/journal.jsonl` | **stream** | Needed for full-fidelity resume |
| `projects/*/<sid>/**` (other files: `agent-*.meta.json`, `workflows/scripts/*.js`, `tool-results/*`) | **whole file** (written once; split into parts above 50 MiB) | The transcript references them |
| `projects/*/memory/**` | whole file, mapped to project id | High value, tiny |
| `file-history/<sid>/*` | whole file, written once | `/rewind` checkpoints. Default on; may contain `.env` copies, which is why encryption is the default |
| `settings.json`, `CLAUDE.md`, `keybindings.json`, `agents/`, `commands/`, user `skills/` (not `skills/synced/`), `output-styles/`, `plans/`, `todos/` | whole file | User customisation |
| `plugins/known_marketplaces.json` plus `enabledPlugins` (already in settings) | whole file | Lets restore reinstall plugins. Caches are not synced |
| `~/.claude.json`: allowlisted extraction only (top-level `mcpServers`, legacy `projects.*.{allowedTools,mcpServers,history}`) | derived file | Everything else there is caches, `machineID`, `userID` or `oauthAccount`. The extraction is not present in this version but is handled if it appears |
| Codex `sessions/**/rollout-*.jsonl`, `archived_sessions/*` | stream | Append-only, one writer |
| Codex `history.jsonl` | stream per machine (`codex/history/<mid>/`) | Not strictly append-only, so truncation is detected |
| Codex `config.toml`, `AGENTS.md`, `skills/`, `memories/` | whole file | Optional |

**Never synced, even if the allowlist is misconfigured:**
- `.credentials.json`, `sessions/` (including `*.key`), `ide/*.lock`, `~/.claude.json` (raw), `backups/`.
- `shell-snapshots/`, `session-env/`, `cache/`, `plugins/{cache,store,synced,…}`, `skills/synced/`, `mcp-needs-auth-cache.json`, `.last-cleanup`, `statsig/`, `debug/`, `logs/`.
- Codex `auth.json`, `*.sqlite*`, `log/`, `version.json`.
- Any `settings.local.json`, `.env*`, `id_*`, `*.pem`.
- `~/.claude-sync/**` itself.

## 4. Repo layout and index

**Principle: the tree is the index.** Chunk file names describe themselves, so a push never rewrites a shared manifest. Branches stay conflict-free, and an append never touches more than one directory chain.

```
VAULT.json                         plaintext: {format:1, enc:"age-x25519"|"none", recipients:[age1…], created, min_ssync}
.gitattributes                     "* -text -diff -merge"
keys/identity.age                  the age secret identity, encrypted to a PASSPHRASE (age scrypt recipient)
machines/<mid>.json[.age]          {label, os, home, user, created} (written once at init)
projects/<pid>.json[.age]          {pid, alias, remote:"github.com/raj/iot", subpath:"deep-view", paths:{<mid>:"/Users/raj/code/iot/deep-view"}, origin_encoded:{<mid>:"-Users-raj-code-iot-deep-view"}}
claude/s/<ab>/<sid>/meta.json[.age]               {sid, pid, origin_mid, launch_cwd, title, created, last_ts} (rewritten only when title or project changes)
claude/s/<ab>/<sid>/m/<gen>/<start>-<end>-<h>.c   main-transcript chunks
claude/s/<ab>/<sid>/x/<relpath>/<gen>/<start>-<end>-<h>.c   sub-streams (subagents/…/agent-x.jsonl)
claude/s/<ab>/<sid>/f/<relpath>[.age]             whole files inside the session dir
claude/fh/<sid>/<16hex>@v<N>[.age]                file-history
claude/mem/<pid>/<name>[.age]                     project memory
claude/user/<relpath>[.age]                       settings, CLAUDE.md, agents, commands, skills, plans, plugin list, mcp extraction
codex/s/<YYYY>/<MM>/<DD>/<rollout-name>/<gen>/<start>-<end>-<h>.c
codex/history/<mid>/<gen>/…   codex/user/…
tombstones/<sid>                                  user-requested forgets only
```

Notes:
- `<ab>` is the first two hex digits of the session id (256 shards). Sessions are stored by id, not by project path, so **path remapping never moves blobs**. Project membership is one field in `meta.json`.
- **Chunk names:**
  - `start` and `end` are 12-hex byte offsets in *vault coordinates*.
  - `h` is the first 16 hex digits of `sha256(stream[0:end])`, the hash of the whole prefix. It is computed incrementally, with the sha256 state saved in local state through `MarshalBinary`.
  - Because `h` does not depend on chunk boundaries, verify can check chunks without decrypting them, compaction can merge chunks under the same end hash, and forks show up as two chunks with the same `start` but different `h`.
  - `.c` is raw JSONL in plaintext mode, so git zlib-compresses it. In encrypted mode it is gzip-6 (zstd with a dictionary later) followed by age.
- `<gen>` is `g0`, or `g<unixts>-<mid>` when a local file was truncated or rewritten. Older generations are kept. Restore uses the newest generation.
- `<pid>`:
  - Plaintext mode: `<slug>-<6hex>`.
  - Encrypted mode: `p<12 random hex>`, so names do not leak.
  - A pid never changes once assigned. A new local project dir reuses an existing pid when the normalised git remote and subpath match.
- Local derived index: `ssync` builds `state/index.json` from `git ls-tree -r` (one process) plus decrypted `meta` files. It drives `ls`, `restore` and `status`, and is never committed.

## 5. Sync engine and triggers

**Hook path (Stop, SubagentStop, PreCompact):**
1. Parse the stdin JSON.
2. Atomically write `queue/dirty/claude-<session_id>` containing `transcript_path` and `cwd`.
3. Try `mkdir lock`. If that succeeds, spawn a detached worker and exit.

This takes about 20–40 ms on Windows, and the hook is async, so the turn never waits.

**Worker** (single instance, lock directory with a pid file; taken over if the pid is dead or the lock is older than 10 minutes):
1. Loop. Collect dirty markers, deleting each marker *before* processing it so a new append recreates it. Every 10 minutes, and at SessionStart, also run a sweep: a stat-walk of the allowlist comparing (size, mtime) against state. The sweep catches crashes, Codex, and sessions with no hooks.
2. For each changed stream:
   - Read `[synced_local_offset, last '\n')`. Sync only up to the last newline, because the transcript is written asynchronously and can lag.
   - Check the stored sha256 of the 4 KB before the offset. On mismatch, or if the file shrank, start a new generation.
   - A pending tail larger than 4 MiB is split into several chunks. Mid-line splits are allowed for giant lines.
3. Run a lightweight secret scan on the new plaintext (section 9), then encrypt.
4. Make one `git fast-import` call per batch: commit on `refs/heads/m/<mid>` with `from` the current tip and `M` lines for every new chunk or file. This is one process and atomic.
5. Update `streams.json` after the ref moves (write a temp file, then rename). On a crash, the tree is the source of truth and `reindex` rebuilds state.
6. Push when there has been ≥15 s of quiet, ≥60 s since the last push, or a flush-now marker exists (SessionEnd or PreCompact):
   - `git push --no-follow-tags origin m/<mid>` with `GIT_TERMINAL_PROMPT=0` and ssh `-o BatchMode=yes -o ConnectTimeout=10 -o Compression=no`.
   - On failure, back off exponentially from 30 s to 30 minutes. Commits keep piling up locally as the offline queue, and the next push sends them all in one thin pack.
7. The worker exits after 2 minutes idle. There is no permanent daemon. Optionally, `ssync schedule enable` installs a 15-minute sweep through Task Scheduler, launchd or a systemd user timer for Codex-only use.
8. About every 100 commits, run `git repack -d --write-midx` locally. GitHub repacks on its side.

## 6. Data footprint per push

| Turn type | Bytes appended (raw) | Chunk on wire | Trees + commit (thin deltas) | Transport overhead (SSH kex + ref advertisement) | Total per push |
|---|---|---|---|---|---|
| Text-only turn | ~5–15 KB | ~2–5 KB (gzip on small chunks ≈ 35–45%) + 0.2 KB age header | ~0.6 KB (7 trees × ~60 B + 250 B commit) | ~4 KB | **~7–10 KB** |
| Tool-heavy turn (file reads, bash output) | ~50–150 KB | ~15–45 KB | ~0.7 KB | ~4 KB | **~20–50 KB** |
| Pasted screenshot (base64) | ~150–400 KB | ~110–300 KB (base64 compresses only to about 75%) | ~0.7 KB | ~4 KB | ~115–305 KB |
| Idle | 0 | 0 | 0 | 0 | 0 (no push) |

- Batching (one push per ≥15 s quiet or ≥60 s) amortises the fixed overhead. Expect **about 1–3 MB a day** of heavy use.
- The initial backfill is about 6 MB for the current 13 MB corpus.
- Plaintext mode costs about the same, because git zlib-compresses each new blob individually.
- Levers already in the design:
  - Thin packs against our own last-pushed tip, so trees cost only deltas.
  - No fetch before push.
  - One ref per machine and no tags, so the advertisement is about 100 B per machine.
  - No re-encryption of unchanged whole files (the plaintext sha is kept in state).
  - Immutable chunks, so nothing is ever re-sent.
- Later lever (M4): zstd with a 64 KB dictionary trained on Claude JSONL keys, embedded in the binary with a versioned dictionary id in the chunk header. Small chunks are expected to go from about 40% to about 20–25%. This must be measured before it ships.
- Compaction: only if a stream exceeds 512 chunks, which bounds tree size. Restore reads blobs through `cat-file --batch`, so chunk count otherwise costs almost nothing. Compaction never deletes history and only touches streams last written by this machine.

## 7. Multi-machine and concurrency

- **Each machine writes only `refs/heads/m/<label>-<mid>`.** Every push is a fast-forward of our own branch, with one round trip and no merges.
- **Union rule (restore and pull):**
  - Chunk paths: set union. Names are immutable and self-checking.
  - Whole files with differing blobs: the version from the newest commit touching that path wins (`git log -1 --format=%ct`, run only for conflicting paths). The losers are written locally as `*.conflict-<mid>`.
  - Write-once files (file-history, tool-results) never conflict.
  - `tombstones/` are applied last.
- **New machine:** it gets a new `mid`, and its branch starts at a union commit whose parents are all the existing tips. The old Mac branch stays as history.
- **Concurrent Claude sessions on one machine:** there is one worker and one marker per session, so `index.lock` never conflicts.
- **The same session resumed on two machines at once:** both write chunks with the same `start` and different `h`.
  - Restore picks the chain with the larger end (ties go to the newest commit) as the session.
  - The other fork is written to `~/.claude-sync/forks/<sid>-<mid>.jsonl` and reported. It is not silently merged.
- **Machine-id clash** (a cloned disk or VM snapshot makes the push non-fast-forward): the worker fetches only that ref. If the remote has commits we don't, it re-forks to a new `mid` from the union and warns.
- **Two-way live pull** (several machines active at once) is M4: `ssync pull` on SessionStart every 6 hours, materialising only sessions that are not open locally.

## 8. Restore on a new machine (Mac to Windows)

**User flow:**
1. Install Git for Windows, gh and Claude Code, then run `gh auth login`.
2. Run `claude plugin marketplace add <pub>/session-sync`, then `claude plugin install session-sync@session-sync`.
3. Run `/session-sync:restore`.

**What `ssync restore` does:**
1. **Connect.**
   - Generate an ed25519 deploy key and run `gh repo deploy-key add --allow-write --title <label>`. Without gh, print the public key and the settings URL.
   - `git clone --bare --filter=blob:none --no-single-branch`, then fetch tip blobs only for the paths being restored (one batched fetch).
   - Expected transfer is about the compressed tip size, roughly 5–7 MB today.
2. **Unlock.**
   - Ask for the passphrase in a **separate console window** that ssync spawns: `start` on Windows, osascript Terminal on macOS, or x-terminal-emulator on Linux, with a fallback of printing "run `ssync unlock` in a terminal".
   - Decrypt `keys/identity.age` and store the identity in the OS keychain.
   - The passphrase and the key never pass through the Claude chat, so they cannot end up in a transcript and be synced.
3. **Plan the project mapping.** For each `projects/<pid>.json`, the first matching rule wins:
   1. An explicit `--map <pid|old-path>=<new>`, or a saved rule.
   2. A prefix rule (for example `/Users/raj` → `C:\Users\dell`, longest prefix wins, separators converted).
   3. **Git-remote match:** scan the search roots (`~`, `~/Desktop`, `~/code`, `~/src`, `~/dev`, `~/projects`, `~/repos`, depth 3), reading `.git/config` files directly with no git process. Match the normalised remote, then append `subpath`.
   4. **Home-relative:** `origin_home`-relative path under the new home, if it exists.
   5. Otherwise **unmapped**.

   The restore skill shows this table and confirms it with the user (conversationally, via AskUserQuestion). For a project whose repo is missing it can offer `git clone <remote> <path>`. Confirmed paths are written back into `projects/<pid>.json` under `paths[<new mid>]`, so later machines inherit them.
4. **Materialise.** Target directory: `~/.claude/projects/<encode(newPath)>/`, where `encode` replaces every `[^A-Za-z0-9]` character with `-`. Unmapped projects go to `encode(launch_cwd)`, where `claude --resume <id>` still finds them by id.
   - Reassemble each stream with `cat-file --batch`, then decrypt, decompress and concatenate in offset order, checking that `sha256(prefix)` equals `h` at every chunk end. Write a temp file, then rename.
   - **Never clobber:**
     - Local is a prefix of the vault version: extend it.
     - The vault version is a prefix of local: keep local.
     - They diverged: keep local and save the vault copy to `forks/`.
   - **Set mtime to the last record's timestamp**, so the picker sorts correctly, but **clamp it to `now − (cleanupPeriodDays − 1)` days** unless the user has raised `cleanupPeriodDays`. Otherwise Claude's own cleanup would delete restored old sessions on first launch.
   - Setup and restore offer to set `cleanupPeriodDays: 3650`, with consent and with a warning that `0` is dangerous.
   - Write memory, file-history and session subdirectories.
   - User config:
     - Written directly if no local copy exists.
     - Otherwise written as `*.restored` and merged by the skill with consent.
     - String values containing the old home path (hook commands, `statusLine`, `apiKeyHelper`) are flagged.
     - The plugin list becomes the `claude plugin marketplace add` / `install` commands, run with consent.
     - The MCP extraction becomes `claude mcp add …` proposals.
5. **Seed state.** Every restored stream gets `synced_offset = length`, plus its vault hash state and tail hash, so nothing is uploaded again. Appends after `claude --resume` continue the same chain at the right vault offset.
6. **Start this machine's branch.** Create `m/<label>-<newmid>` from the union commit and push it. The push is about 1 KB because the blobs already exist on the server.
7. **Verify.** Run a light verify automatically and print `claude --resume` hints and a summary.

**Just-in-time restore (SessionStart hook).** This catches anything that was unmapped or cloned later.
- When Claude starts in a cwd, `dirname(transcript_path)` is Claude's **own** encoding of that cwd. Using it sidesteps unknowns such as long-path truncation, drive-letter case and Unicode.
- If the cwd's repo root, remote and subpath, or a mapping rule, match a vault project whose sessions are not yet local, ssync materialises them there and shows `systemMessage: "session-sync: restored 4 sessions for this project, use /resume"`.
- If a session is larger than about 20 MB, the hook detaches the work and says that a restore is in progress.
- Limitation: this does not help `claude --resume` at launch, because the picker appears before SessionStart. Eager restore covers that case.

**Transcripts are not rewritten by default.**
- `/resume` keys on directory and session id. The old paths inside records are just history text.
- An opt-in `--rewrite-paths` creates a **derived local copy**. It does a byte-preserving regex replacement of JSON-escaped values for `cwd`, `workingDirectory`, `trackingPath`, `realParentDir` and `trackedFileBackups` keys. It never touches free text.
- State records `offset_delta = local_len − vault_len`, so new local bytes map to vault offsets without opening a new generation. The vault always holds the original bytes plus the new machine's appends.
- This mode exists for `/rewind` file restores and for Codex.

**Codex adapter.**
- Rollouts restore to the same `sessions/YYYY/MM/DD/` relative path under the new `$CODEX_HOME`, so their location is portable.
- **Derived-copy cwd rewriting is on by default for Codex**, applied to `session_meta.cwd` and `turn_context.cwd` through the project map. Without it, the default per-cwd picker would hide the sessions.
- `history.jsonl` is the deduplicated union of all `codex/history/<mid>` streams, sorted by `ts`.
- `config.toml` `[projects."<path>"]` trust keys are remapped.
- `state_5.sqlite` is not synced. Codex backfills it from rollouts on its next start; M0 must verify that. The fallbacks are `codex resume <id>` and `--all`.
- Triggers: `ssync codex enable` merges `codex/hooks.fragment.json` into `~/.codex/hooks.json`:
  - Async `Stop`.
  - `SessionEnd` with a 1 s timeout that only detaches.
  - `SessionStart`.
  - It uses `command` and `commandWindows` pointing at `~/.claude-sync/bin/current/ssync`.
  - The user must trust the hooks once through `/hooks`.
  - Fallbacks: chain onto `notify`, or the scheduled sweep.

## 9. Setup, auth and security

**`/session-sync:setup`** (first machine). The skill runs, in order:
1. `ssync doctor`: checks git, gh auth, ssh and the Git Bash path.
2. `ssync init --repo <gh-user>/agent-vault`:
   - Creates the repo with `gh repo create --private` if it is absent. If it exists and is non-empty, setup switches to the restore flow.
   - Checks that the repo is private through an **anonymous** `GET api.github.com/repos/o/r`. A 404 means private. This needs no token and is re-checked every 24 hours.
   - Creates the deploy key and writes `VAULT.json`, `machines/<mid>.json` and the first commit.
3. The key ceremony in the spawned secure console:
   - Generate the age identity.
   - Ask for a passphrase. A generated 6-word diceware passphrase is the default, and the user is told to put it in a password manager.
   - Write `keys/identity.age` (age scrypt, work factor ≥ 2^18) and store the identity in the keychain.
4. Consent for `cleanupPeriodDays`.
5. Backfill the existing corpus.

**Other commands:**
- `/session-sync:status`: last push, commits ahead, pending bytes, unsynced streams, last verify and last drill, blocked reason, scan warnings.
- `/session-sync:push`: flush now.
- `/session-sync:pause` and `:resume`: stop syncing before pasting something sensitive.
- `/session-sync:map`: edit project mappings and re-place sessions.
- `/session-sync:forget <sid>`: tombstone the session in our branch.
- `/session-sync:verify`: see section 10.
- `ssync ls` and `ssync show <sid>`: browse or read old chats as Markdown without Claude.

**Auth:**
- Primary: one SSH deploy key per machine with write access. It is scoped to one repo, never expires and needs no credential helper. If port 22 is blocked, fall back to `ssh.github.com:443`.
- Fallback: HTTPS through `gh auth git-credential`. Its token is broader, with `repo` scope.
- Lost machine: run `ssync revoke <mid>`, which deletes that machine's deploy key through gh, then `ssync keys rotate`, which adds a new recipient for future chunks.

**Encryption is on by default** (age X25519):
- The background process only ever holds the *public* recipient.
- Encrypted content is invisible to GitHub push protection and secret scanning, so faithful transcripts containing pasted `.env` contents push normally.
- `--plaintext` is available. It has the same wire cost but leaks content to anyone who gets repo access.

**Secret scan:**
- New plaintext is scanned in-process for `AKIA`, `ghp_`/`github_pat_`, `sk-ant-`, `sk-`, `xox[bp]-`, PEM private-key headers and `tskey-`.
- In encrypted mode a hit is informational only.
- In plaintext mode it adds a status warning and a once-per-session `systemMessage`.
- Content is never redacted, because redaction breaks exact restore.

**Push protection (plaintext mode, org repos):** if stderr shows `GH013` or "push declined … secret", the worker marks the vault `blocked`, stops retrying (local commits continue), and offers three choices:
1. Use the bypass URL.
2. Migrate to encrypted mode, by re-encrypting tips into a fresh orphan branch.
3. Drop the commit locally (last resort).

**Leaked metadata, even when encrypted:** session UUIDs, chunk sizes and timing, file-history hash names, counts and machine labels (labels can be made opaque).

## 10. Failure modes

| Failure | Handling |
|---|---|
| Offline or GitHub down | Commit locally, back off, and send one thin pack later. Status shows commits ahead |
| Auth revoked or expired | `status=auth`, backoff up to 30 minutes, one systemMessage per day at SessionStart |
| Repo becomes public | Plaintext mode refuses to push. Encrypted mode warns |
| Laptop dies mid-session | Loses at most about 60 s (debounce) plus the unflushed SessionEnd. `push_max_interval` is configurable |
| Worker crashes mid-commit | fast-import is atomic, the ref moves last, and state is rebuilt from the tree (`reindex`) |
| Stale lock | Taken over if the pid is dead or the lock is older than 10 minutes |
| Partial last line | Never synced until the `\n` appears |
| File truncated or rewritten (a future compaction, a manual edit) | Tail-hash mismatch starts a new generation; the old one is kept |
| Claude's 30-day cleanup deletes local files | Never propagated; state marks the stream `local_gone` |
| A single line or tool-results file above 100 MB | Chunks are capped at 4 MiB and whole files above 50 MiB are split into parts, so GitHub's limit is never hit |
| Repo grows toward 1–5 GB | `ssync squash`: orphan commit of the tip, force-pushed to our own branch. It sends almost nothing, and GitHub frees space lazily |
| Same `mid` on two machines | Re-fork to a new `mid` (section 7) |
| Concurrent resume fork | Kept in `forks/` and reported |
| Unknown future record types or layout | Streams are treated as opaque bytes; only launch-cwd derivation parses JSON. `VAULT.json.min_ssync` gates readers; `verify --deep` flags JSONL that fails to parse |
| Passphrase lost | Data is unrecoverable unless a machine still has the keychain identity. `ssync keys export-paper` offers a second recipient stored offline |
| Windows replacing a running binary on upgrade | Rename the old exe, move the new one in, and remove the old one on the next start |

## 11. Verify

- **`ssync verify`** (fast, no decryption):
  - For each tracked local stream, hash the local bytes at each chunk boundary and compare with `h` in the tree names (applying `offset_delta` for derived copies).
  - Categories: `ok`, `pending` (local ahead), `diverged`, `local_gone` (fine), `missing_remote`.
  - Also checks that `git ls-remote` for `m/<mid>` matches the local tip, that the repo is private, and that no denylisted path appears in any tip tree.
- **`ssync verify --deep`**:
  - Fetch every tip blob, check the age AEAD, recompute the full prefix chain per stream, and check that every chunk except a giant-line split ends with `\n` and every line parses as JSON.
  - Check that each session has a meta file and a resolvable project, that no blob exceeds 50 MiB, and that fork and generation reports are consistent.
- **`ssync verify --drill [--passphrase-check]`**: the "lost laptop" rehearsal.
  - Clone into a temporary directory, decrypt `keys/identity.age` with the passphrase, restore into a sandbox config directory (using `CLAUDE_CONFIG_DIR` if M0 confirms it works), and compare sha256 per session with the live files.
  - Status nags if no drill has passed in 30 days.

## 12. Milestones

**M0, spike (2–3 days). Verify the assumptions this design depends on.**
1. `/resume` lists a session copied into another encoded directory whose records carry a foreign `cwd` (a Mac-style path on Windows).
2. Whether the picker sorts by mtime, and whether cleanup deletes by mtime.
3. Drive-letter case: `c--` versus `C--` in both VS Code and the terminal.
4. Encoding of long paths and non-ASCII paths.
5. Whether `--resume` appends to the same file or forks a new id.
6. Async Stop plus a detached worker survives Claude exiting in the CLI, VS Code and `-p`.
7. Thin push from a partial clone works without lazy blob fetches.
8. `CLAUDE_CONFIG_DIR` sandboxing works.
9. Codex sqlite backfill picks up restored rollouts.

**M1, MVP (Claude only; encryption included because it fixes the chunk format):**
- `init`, `doctor`, deploy key, the stream engine for main and subagent jsonl, whole files, memory and settings, the worker with debounce and own-branch push, the 4 hooks, `status`, `push`.
- `restore` with prefix rules, home-relative and explicit `--map`, mtime clamping, never-clobber, state seeding.
- Light `verify`.

**M2, fidelity:**
- Git-remote matching, JIT SessionStart restore, the `map` skill, `verify --deep` and `--drill`.
- Secret-scan warnings, GH013 handling, file-history, plugin and MCP restore helpers, `ls` and `show`, `revoke`, `keys rotate`, the compaction cap.

**M3, Codex:** adapter, hooks install and trust, history union, derived cwd rewrite, `config.toml` remap.

**M4:** two-way `pull` for several active machines, the zstd dictionary, the scheduled sweep, a PowerShell-only launcher, and adapters for Gemini and opencode (sqlite snapshot).

## 13. Test plan

**Unit tests:**
- The encode table (Windows, macOS, Linux, the three cwd spellings, Unicode, long paths, all compared against M0 ground truth).
- Launch-cwd derivation.
- Chunker: partial lines, giant lines, 4 MiB splits.
- sha256 state save and resume.
- Generation detection.
- Union and fork selection, including overlapping compacted and uncompacted intervals.
- Mapping rule precedence.
- Byte-preservation of the derived-copy rewrite.

**Property tests:**
- Random append sequences, random push points and random kill -9 points, across 1–3 simulated machines against a `file://` bare remote.
- Invariant: the restored bytes equal the original bytes, with no re-upload after restore.

**Cross-OS CI** (GitHub Actions, macOS, Ubuntu and Windows):
- Produce a vault on a macOS runner under `/Users/runner/...` and restore on a Windows runner with a different home.
- Check placement, mtimes and `verify --deep`.
- Nightly job with an API key: `claude -p --resume <id> "reply OK"` as a true end-to-end check.

**Footprint test:** synthetic 5 KB appends to a 10 MB stream. Measure pack bytes through `GIT_TRACE_PACKET` and the receive-pack sideband. Fail if a push exceeds 12 KB on the wire or the initial backfill exceeds 1.1× its compressed size.

**Latency test:** Stop hook p95 under 50 ms on Windows, and the SessionStart no-op under 100 ms.

**Security tests:**
- Plant `.credentials.json`, `*.key`, `.env` and `ide/*.lock` and assert they never appear in any tree.
- Plaintext push to a public repo is refused.
- After setup, grep all transcripts for the passphrase, the `AGE-SECRET-KEY` and the deploy private key, and expect zero hits.
- `verify --deep` passes with the keychain empty but the passphrase available.

**Manual drill:** wipe `~/.claude/projects` on a VM, run `/session-sync:restore`, then `/resume` every session.

## 14. Weaknesses of this design

- It **cannot recover the sessions already lost with the Mac**. Protection starts at install.
- It depends on **undocumented Claude Code internals**: the directory encoding, JSONL layout, session subdirectories, and how `/resume` and cleanup behave. M0 plus `verify --drill` detect breakage, but a Claude update can still require an ssync update.
- **Remapping only places files.** Old absolute paths stay inside transcripts. Code-level `/rewind` across machines needs the opt-in rewrite. The model may at first refer to `/Users/raj/...` paths.
- **Encryption is all-or-nothing.** If both the passphrase and every keychain copy are lost, the backup is lost. The passphrase-wrapped identity in the repo can be brute-forced if the repo leaks and the passphrase is weak.
- **Deploy keys with write access can force-push or delete any branch.** Free personal private repos can't use rulesets or branch protection to stop this, so one compromised machine can destroy history. Mitigations: per-machine keys, revocation, and `ssync export` to an offline bundle.
- There is a **window of up to about 60 s of data loss**, and crashed sessions sync only at the next start or sweep. Codex needs a one-time `/hooks` trust step or the scheduler.
- **Byte-exact storage cannot dedupe images**, which are about 40% of image-heavy sessions. History is append-only, so repo size only grows until a manual `squash`.
- **Concurrent forks of one session are not merged**, and whole-file LWW for memory or settings can drop a concurrent edit (a conflict copy is kept).
- **Encrypted mode still leaks metadata** (ids, sizes, timing). There is also more engineering than a bash script: a Go release pipeline, signing, a binary-download trust chain, macOS Gatekeeper edge cases, and Git for Windows as a hard requirement on Windows.
- **The JIT restore cannot help `claude --resume` at launch**, because the picker appears before SessionStart fires. Eager restore with confirmed mappings carries that case.
