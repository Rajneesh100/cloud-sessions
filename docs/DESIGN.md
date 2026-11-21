# Session sync: judging three designs and the recommended final design

Nothing was created or changed. The only command I ran was a read-only check of the tools in Git Bash:
- Present: `timeout`, `od`, `/dev/urandom`, `git fast-import`, OpenSSH 10.6, and an awk that counts bytes under `LC_ALL=C`.
- Cost of starting a process: `bash` about 127 ms, `git` about 240 ms (cold).
- No credential files were opened.
- The research text was flagged for settings.json and permissions patterns. Those are only descriptions of config keys. I found no embedded instructions and acted on none.

**No design can bring back the sessions lost with the Mac.** Protection starts the day the plugin is installed. Claude's 30-day cleanup is still deleting local transcripts on this machine every day.

---

## 1. Scores

| Criterion | D1 minimal-bash | D2 single-binary (Go) | D3 restore-first (Go, encrypted) |
|---|---|---|---|
| **Install friction** | **9**: plugin only, no download. Needs git and bash, which Claude on Windows already uses. | **6**: downloads a binary on first run, plus a checksum, possible antivirus flags, and a trust question. | **5**: binary, plus a passphrase step in a separate console window, plus a keychain. |
| **Runtime overhead / speed** | **6**: about 12–15 process starts per sync, roughly 1–1.5 s of background CPU on Windows. Invisible to the user, but not elegant. | **9**: scans in-process, one `fast-import`, an OS file lock. | **8**: same engine as D2. SessionStart can do on-demand restore work for up to 5 s. |
| **Per-push data footprint** | **9**: 1 MiB segments, and the open segment is sent as a thin-pack delta. About 6–12 KB on the wire. Repo grows about 1× the compressed data. | **8**: immutable chunks are compressed on their own. About 12–20 KB per push. Sealing chunks later re-uploads data. | **7**: encrypted by default, so each chunk is gzipped alone and can never be stored as a delta. Repo grows about 1.3–2×. |
| **Restore fidelity** | **6**: repo is organised by project directory and depends on lowercasing the drive letter. The working directory comes from transcript heuristics. Remapping is reasonable. | **8**: sessions are stored by session id, so remapping never moves data. Project key comes from the git remote. Sets file mtimes. | **9**: works out the launch directory, limits mtimes so cleanup can't delete restored files, restores on demand using Claude's own folder naming, has a restore rehearsal (`--drill`), and reinstalls plugins and MCP servers. |
| **Robustness** | **7**: idempotent, one branch per machine, prefix checks. But the lock is a 10-minute `mkdir` heuristic, and `timeout` doesn't exist on macOS. | **9**: OS lock that the kernel releases on crash, the git tree is the source of truth (`reindex`), a fix for the lost-wakeup race, version handoff on upgrade. | **8**: prefix-hash chain makes `verify` strong. Partial clone combined with `fast-import`, plus the on-demand restore, add more moving parts. |
| **Security** | **5**: plaintext by default. Encryption would need `age`, which breaks the no-dependency goal. Deploy keys and a privacy probe are good. | **8**: optional `age` encryption with the passphrase-wrapped key stored in the repo. Redacts `settings.json` in plaintext mode. | **9**: encrypted by default, key in the keychain, passphrase never passes through chat. The catch: lose the passphrase and you lose the backup. |
| **Maintainability / code size** | **8**: about 450 lines of bash in one file, tests in plain bash. Must stay compatible with bash 3.2 and BSD tools. | **6**: a Go module, releases for 6 platforms, a format spec. | **4**: the largest surface: keychain, console spawning, on-demand restore, saved sha256 state, about 10 commands. |
| **Raw total** | **50** | **54** | **50** |
| **Weighted total** (×2 for install, footprint, restore and maintainability, the user's stated priorities) | **82** | **82** | **75** |

**Verdict: build on D1 (bash + git).** The weighted scores tie D1 and D2, so the choice comes down to which weaknesses can be fixed:
- D2's main cost is permanent: shipping a binary, earning trust in it, antivirus flags, and a release pipeline.
- D2's main advantage, speed, happens in a background process the user never waits on.
- D1's weak spots (restore fidelity, lock robustness, layout) are all fixable inside bash by borrowing D2's storage model and D3's restore ideas. That is what the final design below does.
- The repo format is written down in `FORMAT.md`, so a Go binary could replace the script later without migrating any data. D2 itself suggests this.

---

## 2. Recommended design: `session-sync` (bash + git, nothing else to install)

### 2.0 What was borrowed from each design, and what changed

| From | Idea |
|---|---|
| D1 | One bash script with no runtime. Claude acts as the UI and does any JSON work interactively. Deploy key added through `gh`. Anonymous `ls-remote` check that the repo is private. 1 MiB segments where only the last one is rewritten (thin-pack delta). Local state in `~/.session-sync`, outside the plugin folders. |
| D2 | **Sessions stored by session id, not by project path.** **The git tree is the only offset state**: offsets are derived with `ls-tree`, so there is no state cache to go stale. **One `fast-import` call per commit, made only at push time.** Lost-wakeup check when the worker exits. A versioned `FORMAT.md`. In a later milestone, an `age` key wrapped with a passphrase and stored in the repo. |
| D3 | SessionStart records the launch directory together with Claude's own encoded folder name. On restore, mtimes are limited so cleanup won't delete restored sessions. Confirmed path mappings are written back to the repo. The never-sync list is checked against every path in the tree before each commit. `pause`, `verify` and `verify --drill` commands. Plugin list restored. Passphrase never typed into chat. |
| New | **Segment boundaries at fixed byte offsets (k × 1 MiB).** No awk pass over lines. The open segment is checked by comparing its blob hash with the local prefix. A portable watchdog replaces `timeout`. The lock uses a heartbeat file. The script copies itself to a stable path, so plugin updates and Codex hooks can't break a running worker. SessionStart runs synchronously, so warnings appear immediately. |

### 2.1 Architecture

```
Claude Code hooks ─┐                         ~/.session-sync/  (never synced)
Codex hooks (M3) ──┼─► session-sync hook <ev>   ── touch dirty/flush, spawn worker if no live lock (≈130 ms, async)
                   │
                   └─► session-sync worker  (single instance: mkdir lock + heartbeat)
                          poll 5 s: dirty marker or `find -newer stamp` (every 20 s) → pending
                          due? (10 s quiet | 60 s since push | flush marker)
                             → scan → segment / whole-file → one `git fast-import` commit
                             → `git push origin m/<mid>` (own branch only, thin pack, ssh deploy key)
                          exits after 120 s idle with nothing unpushed
                                          ▼
                     GitHub PRIVATE repo <user>/claude-sessions: refs/heads/m/<mid> per machine
```

### 2.2 Plugin file tree

The plugin repo is public, holds no secrets, and is also its own marketplace.

```
session-sync/
├── .claude-plugin/
│   ├── plugin.json            {"name":"session-sync","version":"0.1.0","description":"Back up Claude Code/Codex sessions to your private GitHub repo; restore on any OS"}
│   └── marketplace.json       {"name":"session-sync","owner":{"name":"<you>"},"plugins":[{"name":"session-sync","source":"./"}]}
├── hooks/hooks.json
├── bin/session-sync           # the whole implementation, about 600 lines, bash 3.2 compatible, all code inside functions, `main "$@"; exit` on the last line
├── commands/
│   ├── setup.md               # /session-sync:setup [owner/repo]
│   ├── status.md              # /session-sync:status
│   ├── sync.md                # /session-sync:sync   (flush and wait for the push)
│   ├── restore.md             # /session-sync:restore [owner/repo] [--here] [--dry-run]
│   ├── pause.md               # /session-sync:pause | resume  (before pasting something sensitive)
│   └── doctor.md
├── codex/hooks.snippet.json   # merged into ~/.codex/hooks.json by Claude during setup (M3)
├── FORMAT.md                  # repo format v1: the contract any future binary must follow
├── tests/run.sh  tests/fixtures/
└── README.md  SECURITY.md
```

### 2.3 `hooks/hooks.json`

```json
{
  "description": "session-sync: back up sessions to your private GitHub repo",
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "timeout": 5,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook start" }] }],
    "Stop":         [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook turn" }] }],
    "SubagentStop": [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook turn" }] }],
    "PreCompact":   [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook flush" }] }],
    "SessionEnd":   [{ "hooks": [{ "type": "command", "timeout": 1,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook end" }] }]
  }
}
```

Rules for every hook:
- Always exit 0, never exit 2.
- Write nothing to stdout except, on SessionStart only, `{"systemMessage":"session-sync: …"}` when there is a warning. That keeps the model's context clean, because plain SessionStart stdout becomes context.
- SessionStart runs synchronously, but only reads small files, so it takes about 150 ms.

### 2.4 Script responsibilities (`bin/session-sync` subcommands)

| Subcommand | Does |
|---|---|
| `hook start\|turn\|flush\|end [--agent codex]` | **start:** reads stdin and pulls out `cwd` and `transcript_path` with `sed`, turning `\\` back into `\`. Writes `origins/<lowercase(basename(dirname(transcript_path)))>` = `cwd`. That pairs Claude's own encoded folder name with the real launch directory. Prints any pending warning as a systemMessage. **turn / flush / end:** drains stdin, touches `dirty`, and on flush or end also touches `flush`. **All events:** start the worker unless a live lock exists. If no config exists, do nothing (except one setup hint on `start`). If `paused` exists, do nothing. |
| `worker` | The only process that writes the repo (section 2.8). |
| `setup`, `restore`, `status`, `sync [--wait]`, `verify [--drill]`, `doctor`, `pause`/`resume`, `squash`, `uninstall` | User commands. The slash commands call these through the Bash tool, because `bin/` is on the PATH. |
| `self-install` | Copies the script to `~/.session-sync/bin/session-sync` when it differs (`cmp`). Workers and Codex hooks always run that stable copy, so a plugin update can't delete a script bash is still reading. |

**Starting the worker detached.** POSIX uses `nohup bash "$D/bin/session-sync" worker </dev/null >/dev/null 2>&1 &`. On Windows, M0 decides whether `nohup` survives Claude or VS Code exiting. If it doesn't, the fallback is `powershell -NoProfile -WindowStyle Hidden -Command "Start-Process -WindowStyle Hidden '<bash.exe>' -ArgumentList '<script>','worker'"`, which starts the worker outside Claude's process tree.

### 2.5 Local state: `~/.session-sync/` (never synced)

```
config          key=value (read with sed, never sourced): repo=owner/name remote=git@github.com:o/r.git mid=<host-slug>-<8hex> mode=plain file_history=1 codex=0
id_ed25519(.pub)  known_hosts   repo.git/ (bare)   bin/session-sync
origins/<pkey>  launch cwd for that encoded dir (from SessionStart)
stamp  dirty  flush  paused  lock/{pid,hb}  status  warn  log (last 500 lines)
forks/  stage/ (restore scratch)
```

There is **no offset cache.** Each commit cycle starts by caching `git ls-tree -r -l m/<mid>` into `$T/tree`. Offsets come from that: the last segment's name plus its size.

### 2.6 What is synced

**Allowlist** (paths under each root, mapped to repo paths with one awk pass):

| Local | Repo path | Kind |
|---|---|---|
| `~/.claude/projects/<enc>/<sid>.jsonl` | `claude/s/<ab>/<sid>/main/` | log |
| `~/.claude/projects/<enc>/<sid>/**/*.jsonl` (subagents, workflow journals) | `claude/s/<ab>/<sid>/x/<rel>/` | log |
| `~/.claude/projects/<enc>/<sid>/**` other files (`*.meta.json`, `workflows/scripts/*.js`, `tool-results/*`) | `claude/s/<ab>/<sid>/f/<rel>` | whole file (skip and warn above 50 MiB) |
| *(derived)* project key of the session | `claude/s/<ab>/<sid>/proj` = `<pkey>` | written once |
| `~/.claude/projects/<enc>/memory/**` | `claude/p/<pkey>/memory/<rel>` | whole file |
| `origins/<pkey>` + git remote | `claude/p/<pkey>/origin/<mid>` (`cwd=`, `remote=`, `subpath=`, `os=`, `home=`) | whole file |
| `file-history/<sid>/*` (default on) | `claude/fh/<sid>/<name>` | whole file, written once |
| `settings.json`, `CLAUDE.md`, `keybindings.json`, `agents/**`, `commands/**`, `output-styles/**`, `plans/**`, `todos/**`, `skills/**` except `skills/synced/`, `plugins/known_marketplaces.json` | `claude/home/<rel>` | whole file |
| Codex (M3): `sessions/YYYY/MM/DD/rollout-*.jsonl`, `archived_sessions/*` | `codex/s/<Y>/<M>/<D>/<name>/`, `codex/a/<name>/` | log |
| Codex: `history.jsonl` | `codex/home/history.<mid>.jsonl` | whole file, one per machine |
| Codex: `AGENTS.md`, `memories/**`, `skills/**`, `config.toml` | `codex/home/<rel>` | whole file |

Notes:
- `<ab>` is the first 2 hex characters of the session id.
- `pkey` is the encoded directory name in lowercase. It is used only for project metadata and memory; session data is never stored under it.

**Never synced.** The allowlist enforces this, and an awk check over every repo-bound path runs again before each commit. A hit aborts the commit and logs the bug.
- `.credentials.json`
- `sessions/` (the pid registry and `*.key` files)
- `ide/` (lock files with auth tokens)
- `~/.claude.json`
- `backups/`
- `shell-snapshots/`, `session-env/`, `cache/`, `plugins/` (except `known_marketplaces.json`), `skills/synced/`
- `mcp-needs-auth-cache.json`, `.last-cleanup`, `statsig/`, `debug/`, `logs/`
- Anything named `settings.local.json`, `.env*`, `*.key`, `*.pem`, `id_*`
- Codex `auth.json`, `*.sqlite*`, `log/`, `version.json`
- `~/.session-sync/**`

`%LOCALAPPDATA%` and `%TEMP%` are outside the scanned roots entirely.

### 2.7 Repo layout (format v1)

The git tree is the manifest. There is no index file to go stale or to conflict between machines.

```
FORMAT                  "session-sync 1"
.gitattributes          "* -text -diff"
README.md               written once: what this repo is
machines/<mid>          host=… os=win home=C:\Users\dell created=…
claude/s/<ab>/<sid>/proj
claude/s/<ab>/<sid>/main/000000000000      bytes [0, 1 MiB)
claude/s/<ab>/<sid>/main/000001048576      bytes [1 MiB, 2 MiB): only the last segment is ever rewritten
claude/s/<ab>/<sid>/x/subagents/agent-x.jsonl/000000000000
claude/s/<ab>/<sid>/f/subagents/agent-x.meta.json
claude/p/<pkey>/origin/<mid>   claude/p/<pkey>/memory/MEMORY.md
claude/p/<pkey>/map/<mid>      confirmed restore target path for machine <mid>
claude/fh/<sid>/<16hex>@v<N>   claude/home/settings.json …
codex/s/2026/11/21/rollout-…jsonl/000000000000   codex/home/…
```

Stream invariants:
- Segment `k` holds bytes `[k·2^20, min((k+1)·2^20, end))`.
- The name is the start offset written as 12 zero-padded digits, so `cat main/*` reassembles the file in the right order.
- `end` = last segment's offset + its blob size.

### 2.8 Sync algorithm

**Worker loop.** Every `sleep` is 5 s. Checks use the bash `[ -e ]` builtin, which starts no process.

1. **Take the lock.** `mkdir "$D/lock"`, then write the pid.
   - The lock is stale if `kill -0 pid` fails, or if `find "$D/lock/hb" -mmin +3` matches (no heartbeat for 3 minutes).
   - To take over a stale lock, rename it to `lock.stale.$$`, remove it, and retry the `mkdir`.
2. **Repeat each loop:**
   - `touch lock/hb`.
   - If `dirty` exists: `rm dirty`, set `pending=1`, and record `last_change` as now.
   - Every 20 s: `find $ROOTS -newer stamp -type f -print -quit` (one process). A match sets `pending=1` and `last_change` to now. This catches long agent turns, Codex, and sessions that crashed.
3. **Due check.** Commit when `pending`, the backoff time has passed, and one of these holds:
   - 10 s since the last change,
   - 60 s since the last push,
   - the `flush` marker exists.

   Then commit and push (steps 4–12).
4. `touch $T/stamp.new`. Run `find $ROOTS ( -path '*/skills/synced' -prune ) -o -newer stamp -type f -print` (the first run, with no stamp, finds everything). Then `git ls-tree -r -l m/$MID > $T/tree`.
5. **One awk pass** reads `$T/tree` and the candidate list. It maps each local path to its repo path (or drops it), applies the never-sync check, and prints `kind  local  repo  end  open_seg_sha` for each candidate.
6. **Logs.**
   - Get sizes for all logs with a single `wc -c f1 f2 …` call.
   - For each log, let `S` be the local size, `k0 = end>>20`, and `P = end − k0·2^20`:
     - If `S < end`, the file was **rewritten**.
     - Extract the open region: `tail -c +$((k0*2^20+1)) f | head -c $((S-k0*2^20)) > $T/seg`, then split it at 1 MiB boundaries into `$T/seg.<k>`.
     - **Prefix check:** if `P>0`, `head -c $P $T/seg.$k0 | git hash-object --stdin` must equal `open_seg_sha`. If it doesn't, treat the file as rewritten.
     - **Partial line:** if `tail -c 1` of the last piece is not `\n`, trim the partial line. The length to trim comes from `LC_ALL=C awk 'END{print length($0)}'`. The trimmed bytes sync next cycle.
     - **Secret scan** on the new bytes only: `tail -c +$((P+1)) $T/seg.$k0 | LC_ALL=C grep -Eo '<patterns>' | cut -c1-6 | sort -u`. Only the pattern type is written to `warn`, never the value.
     - **Rewritten file:** emit `D <stream dir>` and re-segment the whole file from offset 0. Git history keeps the old version, and `warn` notes it.
7. **Whole files.**
   - Copy them to the scratch dir with `tar -cf - <files> | tar -xf - -C $T/w`, so a file that changes mid-copy can't break the `data <n>` byte count.
   - Hash them with `git hash-object --no-filters --stdin-paths` (one call) and compare against the tree. Only changed files are emitted.
   - Add `proj` for sessions new to the tree, and `origin/<mid>` when it changed. The remote is read once per project with `git config -f <root>/.git/config --get remote.origin.url`, walking up from `cwd` to find the repo root.
8. If nothing is emitted, `mv stamp.new stamp`, set `pending=0`, and continue.
9. **Commit** by piping one stream into `git fast-import --quiet`:
   ```
   commit refs/heads/m/$MID
   committer session-sync <ss@localhost> $now +0000
   data <n>
   s <files> <bytes>
   from refs/heads/m/$MID^0        # omitted on the very first commit
   M 100644 inline claude/s/a4/a4c5…/main/000008388608
   data 104202
   <bytes from cat $T/seg.8>
   …
   ```
   - `fast-import` refuses a non-fast-forward, which acts as a compare-and-swap on the branch.
   - It is one process and atomic: on failure the ref doesn't move and nothing is lost, because the source files are still on disk.
10. `mv stamp.new stamp`. Every 50 commits, run `git repack -d -q --geometric=2` (cheap, incremental).
11. **Push.** `git push --quiet --no-follow-tags origin refs/heads/m/$MID:refs/heads/m/$MID`.
    - Environment: `GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never`.
    - ssh options: `-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=10 -o ServerAliveCountMax=3`.
    - A portable watchdog replaces `timeout`, which macOS lacks: `( sleep 90; kill $pid ) & wd=$!; wait $pid; kill $wd`.
    - **On success:** `git update-ref refs/ss/pushed HEAD`, `rm flush`, set `pending=0`, record `last_push`, write `status`.
    - **On failure:** classify (section 2.16) and back off 30 s → 1 m → 5 m → 15 m → 30 m. Any hook kick resets the backoff.
    - **Offline:** the branch simply moves ahead of `refs/ss/pushed`. The next push sends everything in one thin pack.
12. **Exit.** After 120 s with no change and nothing unpushed: `rmdir lock`. Then, if `dirty` exists, take the lock again and keep running (closes the lost-wakeup race). Otherwise exit.

**Process starts per typical push on Windows:** about 20, roughly 1 s of background CPU. On macOS/Linux it is under 100 ms.

### 2.9 Data footprint

How the footprint stays small:
- Raw JSONL is stored, so git's own compression and thin-pack deltas work. No gzip or encryption is applied per file, because either one would turn every push into a full re-upload.
- Only one commit is made per push.
- The tree is shallow and short.
- Only the machine's own ref is pushed, with no fetch first.
- Batching: about 70% of each push is connection overhead, so batching saves the most.

| Turn | Raw appended | Pack | Wire (SSH) |
|---|---|---|---|
| Chat or small edit | 3–15 KB | 1.5–7 KB | **6–12 KB** |
| Tool-heavy | 50–150 KB | 15–50 KB | 20–55 KB |
| Screenshot (base64) | ~200 KB | ~150 KB | ~155 KB |
| 5 turns batched | 40 KB | ~15 KB | ~20 KB |

- One-time import of today's data: about 6 MB.
- Steady state: about 2–3 MB a day.
- Repo growth: about 110 MB a year at today's usage.
- Local cost per sync is at most 1 MiB, however long the session gets.
- A future option for POSIX systems is ssh `ControlPersist=5m`, which skips the 3–5 KB key exchange during bursts. It is unreliable on Windows OpenSSH.

### 2.10 Multiple machines

- Each machine pushes **only** `refs/heads/m/<mid>`. Every push is a fast-forward, so there are no merges.
- **A newly restored machine:** its first commit has all fetched tips as parents and the union tree as its content. Every object is already on GitHub, so that push is about 1 KB. Later pushes are stored as deltas against those objects.
- **Union rule, decided per stream, never per segment:**
  - Pick the tip whose stream ends furthest.
  - Check that every other tip's stream is a prefix of it: `git cat-file blob <winner seg at their last offset> | head -c <their size> | git hash-object --stdin` must equal their blob id.
  - If not, the stream **diverged**. The newest commit wins, and the other version is written to `~/.session-sync/forks/<sid>.<mid>.jsonl` and reported.
  - Whole files: the tip with the newest commit wins.
- **Duplicate machine id** (a cloned disk): the push is rejected as non-fast-forward. The worker fetches that one ref. If its own tip is not a descendant, it creates a new `mid` from the union and warns.

### 2.11 Restore algorithm (`session-sync restore [--plan|--apply] [--map pkey=path]… [--here] [--dry-run]`)

1. **Auth** works the same as in setup (section 2.13). Then `git clone --bare --depth 1 --no-single-branch <remote> ~/.session-sync/repo.git` fetches only the branch tips (about 6 MB today) and writes the repo config.
2. **Union tree.** Run `git ls-tree -r -l` for each `m/*` tip, apply the section 2.10 rules in awk, then use `fast-import` with `merge` lines and `M 100644 <sha> <path>` to build the union commit on the new `m/<newmid>`.
3. **Mapping plan** (`--plan` prints a TSV). For each `pkey`, read `origin/*` and `map/*`. The first rule that matches wins:
   1. An explicit `--map`, or an earlier confirmed `map/<mid>`.
   2. A home-prefix rule: old `home=` maps to the new `$HOME`. Separators and drive letters are converted (`cygpath -w` on Windows). The rule applies if the resulting directory exists.
   3. **Git-remote match:** search `~ ~/Desktop ~/code ~/src ~/dev ~/projects ~/repos` to depth 3 for `.git/config` files (read with awk). Compare normalised remotes (strip the scheme, turn `git@host:` into `host/`, drop `.git`, lowercase), then append `subpath`.
   4. **Unmapped:** keep the original encoded directory name. `claude --resume <id>` still finds the session by id.

   Projects from different machines that share a remote are grouped onto one target.
4. The `/session-sync:restore` command has **Claude show the table and confirm it with the user** through AskUserQuestion. For a project whose repo is missing, Claude offers `git clone <remote>`. Then it runs `--apply --map …`, and the confirmed rows are saved as `claude/p/<pkey>/map/<newmid>`.
5. **Target folder name.**
   - Prefer Claude's own encoded name from `origins/` if this machine has already launched there.
   - Otherwise compute `printf %s "$path" | LC_ALL=C.UTF-8 sed 's/[^A-Za-z0-9]/-/g'`.
   - If a different-case version of the folder already exists, write into that one.
   - Paths that are non-ASCII or longer than about 200 characters get a warning to use `--here` later (step 9).
6. **Materialise.** Run `git archive <union> claude/s claude/p claude/fh claude/home | tar -x -C stage` (with no line-ending conversion, because of `* -text`). For each session, `cat stage/…/main/* > tmp` and move it into `~/.claude/projects/<enc>/<sid>.jsonl`. Subfiles from `f/` and `x/` go to `<sid>/…`.
   - **Never overwrite:**
     - Local file missing: write it.
     - Local file is a prefix of the vault copy: replace it with the longer vault copy.
     - Vault copy is a prefix of the local file: skip.
     - They diverged: keep the local file and write the vault copy to `forks/`.
   - Trim a trailing partial line from restored files only. This never touches offsets in the repo.
7. **mtime.** `touch -t` sets each file to the timestamp of its last record (`tail -c 65536 | grep -o '"timestamp":"[^"]*"' | tail -1`). Unless `cleanupPeriodDays` has been raised, the time is **limited to `now − (cleanupPeriodDays−1)` days**, so Claude's cleanup doesn't delete the restored sessions on its next start.
8. **Home files.**
   - `memory/`, `agents/`, `commands/`, `skills/`, `plans/`, `file-history/`: copied only where no local file exists.
   - `settings.json` is written as `settings.json.restored`. Claude merges it after showing a diff, flagging old-home paths in hooks, `statusLine` and `apiKeyHelper`.
   - `known_marketplaces.json` together with `enabledPlugins` becomes proposed `claude plugin marketplace add` and `install` commands.
9. **Push the union branch** (about 1 KB).
   - No offset seeding is needed: repo paths depend only on the session id, so the worker derives offsets from the tree, and appends after `--resume` continue the same segments.
   - **Restore hint:** at each SessionStart, if `stage/index` lists not-yet-restored sessions whose project remote matches this directory, the hook shows "N vault sessions belong here, run `/session-sync:restore --here`". `--here` then places them using `dirname(transcript_path)`, which is Claude's own encoding for this directory.
10. **Report.** Sessions and projects restored, unmapped projects, forks, and `claude --resume <sid>` examples.

**Transcript contents are never rewritten.** `--resume` locates sessions by folder and session id. Old absolute paths inside the history are just text to the model.

### 2.12 Commands and user experience

**First machine:** run `claude plugin marketplace add <you>/session-sync`, then `claude plugin install session-sync@session-sync`, then `/session-sync:setup`. Setup does the following:
1. `doctor`: checks git, ssh and ssh-keygen. gh is optional. Prints the Git Bash path.
2. Repo:
   - If it doesn't exist: `gh repo create <user>/claude-sessions --private`.
   - If it exists and already has `m/*` branches: switch to restore.
3. Privacy check (section 2.14).
4. Machine id and deploy key (section 2.13).
5. `git init --bare` with this config: `core.autocrlf=false`, `core.longpaths=true`, `gc.auto=0`, `pack.compression=9`, and `core.sshCommand="ssh -i ~/.session-sync/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=~/.session-sync/known_hosts"`.
6. Initial import and push, with progress shown (about 6 MB).
7. With the user's consent:
   - set `cleanupPeriodDays: 3650` (Claude edits settings.json),
   - file-history on or off,
   - Codex hooks (M3).

**Other commands:**
- `/session-sync:status`: mid, repo, last commit and push (age and result), unpushed count (`git rev-list --count refs/ss/pushed..m/$MID`), repo size, whether the worker is running, backoff or blocked state, secret warnings, other machines and when each was last seen.
- `/session-sync:sync`: flush and wait up to 60 s for the push result.
- `/session-sync:pause` and `resume`: hooks skip their work while paused. Commands that read files still work.
- `verify`: for each local stream, `cmp <(cat segs) <(head -c end local)`. Also checks `ls-remote` against `refs/ss/pushed`, the privacy check, and that the never-sync list has no matches in the tree.
- `verify --drill`: clones into a temporary directory, restores into a sandbox `HOME`, and compares sha256 for every session. Status nags if no drill has passed in 30 days.
- `squash`: makes an orphan commit with the same tree and force-pushes it to the machine's own branch.
- `uninstall`: removes local state and asks before deleting the deploy key.

### 2.13 Authentication

- **Default: one SSH deploy key with write access per machine.**
  - Created with `ssh-keygen -t ed25519 -N '' -f ~/.session-sync/id_ed25519 -C session-sync-$MID`.
  - Registered with `gh repo deploy-key add ~/.session-sync/id_ed25519.pub -R o/r --allow-write --title session-sync-$MID`. Without gh, setup prints the public key and the repo's `/settings/keys/new` link.
  - Host keys are pinned from `gh api meta --jq '.ssh_keys[]'`, or from `ssh-keyscan` after the user compares fingerprints with GitHub's published ones.
  - If port 22 is blocked, fall back to `ssh.github.com:443`.
  - Why: the key covers one repo, never expires, and needs no credential helper, so a background job can never trigger a GCM popup.
- **Fallback:** `gh auth setup-git` over HTTPS. Less friction, but its token can access all of the user's repos.
- **Lost machine:** `session-sync doctor --revoke <mid>` deletes that machine's deploy key.
- **Known risk:** a write deploy key can force-push any branch, and a free personal repo can't protect branches. Per-machine keys and `verify --drill` limit the damage.

### 2.14 Security and the encryption decision

- **Private repo enforced.**
  - At setup and daily in the worker: `GIT_TERMINAL_PROMPT=0 git -c credential.helper= ls-remote https://github.com/o/r.git`. If that succeeds, the repo is **public**: pushing stops, `blocked=public` is set, and SessionStart shows an alert.
  - `gh api repos/o/r --jq .private` runs as well when gh is available.
- **Secret warnings:** the new-bytes scan in step 6 looks for `AKIA[0-9A-Z]{16}`, `gh[pousr]_[A-Za-z0-9]{36}`, `github_pat_`, `sk-ant-`, `sk-[A-Za-z0-9]{20,}`, `xox[bpa]-`, `tskey-`, and `-----BEGIN [A-Z ]*PRIVATE KEY`. It records only the pattern type. **No redaction**, because redaction breaks exact `--resume`.
- **GH013 (push protection on org repos):** when push stderr contains `GH013` or `push declined`, the worker sets `blocked=secret`, stops retrying, keeps committing locally, and offers three options: the bypass URL, encrypted mode, or `drop-unpushed`.
- **Encryption: off by default for the MVP; the layout leaves room for it.** Reasons:
  1. `age` isn't installed on any stock OS, so turning it on breaks the no-dependency goal.
  2. The disaster this tool exists for is losing a device. Encryption adds a new single point of failure, the passphrase.
  3. The cost per push is the same either way, so this is purely a security-versus-convenience choice that can be flipped later.
  4. A personal private repo will **not** block secrets, so anything pasted stays in git history. Setup says this plainly.
- **M4 encrypted mode** (D2/D3 approach, used only if `age` is on the PATH):
  - Logs become immutable `…/main/<off>-<end>.age` chunks (gzip, then age to an X25519 public recipient), sealed into 1 MiB segments.
  - `keys/identity.age` is wrapped with a passphrase (age scrypt). The passphrase is typed in a terminal, never in chat.
  - The `AGE-SECRET-KEY` is shown once, for a password manager.

### 2.15 Codex adapter (M3)

- **Roots:** listed in section 2.6. The worker's scan includes `~/.codex` whenever it runs, so Codex activity is caught even without Codex hooks.
- **Hooks:** during setup, Claude merges `codex/hooks.snippet.json` into `~/.codex/hooks.json`:
  - async `Stop` → `bash ~/.session-sync/bin/session-sync hook turn --agent codex`
  - `SessionEnd` with a 1 s timeout → `hook end`
  - `commandWindows` uses the full `bash.exe` path.
  - The user approves the hooks once with `/hooks` in Codex. If they decline, fall back to chaining onto `notify`.
- **Restore:**
  - Rollouts go back to the same date path, so nothing needs remapping. `codex resume <id>` or `--all` works.
  - Start Codex once so it rebuilds `state_5.sqlite` (to verify in M0).
  - Opt-in `--codex-cwd-rewrite` uses sed on the `"cwd":"…"` values in `session_meta` and `turn_context` lines, in the local copy only. It records `delta/<stream>` = bytes added, and the worker subtracts that when mapping later appends to repo offsets.
  - `history.jsonl` is restored as the union of every `history.<mid>.jsonl`, deduplicated and sorted by `ts` in awk.

### 2.16 Failure modes

| Failure | Handling |
|---|---|
| Offline or GitHub down | Commit locally, back off, send one thin pack later. `status` shows the unpushed count. |
| Auth revoked | `blocked=auth`. Commits continue. Daily SessionStart message. `doctor` re-keys. |
| Repo made public | Pushes stop and an alert is shown. |
| GH013 | `blocked=secret`, three options (section 2.14). |
| Worker killed or machine sleeps | `fast-import` is atomic and the ref moves last. The next hook or SessionStart sweep reprocesses, and it is idempotent. |
| Stale lock | Dead pid, or heartbeat older than 3 minutes: take it over. |
| Transcript rewritten or truncated | Size shrank or prefix hash mismatch: `D` the stream and re-segment. History keeps the old version. A warning is shown. |
| 30-day cleanup | Deletions never propagate (no `D` except on a rewrite). Setup offers `cleanupPeriodDays`. |
| Diverged session across machines | Newest wins. The other goes to `forks/`. |
| Huge files | Logs are segmented. Whole files over 50 MiB are skipped and listed. |
| Line-ending corruption | `hash-object --stdin/--no-filters`, `* -text`, `autocrlf=false`, `git archive`. |
| Plugin update mid-run | The worker runs from the stable copy in `~/.session-sync/bin`. |

### 2.17 Milestones

| Phase | Scope | Exit criteria |
|---|---|---|
| **M0 spike (1–2 days)** | Answer 8 questions, listed below the table. | Written answers; design adjusted. |
| **M1 MVP** | Claude only, plaintext, one machine: `hook`, `worker` (steps 1–12), `setup` (gh plus deploy key), `status`, `sync`, `pause`, `verify`, `restore` (mapping rules 1, 2 and 4, explicit `--map`, mtime limit), secret warnings, never-sync check, `tests/run.sh`. | A turn reaches GitHub within about 15 s. Restore into a fresh `HOME` is byte-identical and resumable. Median push ≤ 12 KB on the wire. |
| **M2 Multi-machine and fidelity** | Union and fork handling, remote matching, Claude-driven mapping and `map/` write-back, `--here` and the SessionStart hint, settings, plugin and MCP proposals, `doctor`, `verify --drill`, duplicate-id handling, `squash`. | Two simulated machines plus a restore to a third give the correct union. A Mac-path vault restores on Windows. |
| **M3 Codex** | Roots, hooks merge, history union, optional cwd rewrite with offset delta. | `codex resume <id>` works after restore. |
| **M4 Security** | GH013 flow, opt-in `age` mode (chunk layout), `revoke`. | Planted tokens are reported. A public repo blocks pushes. Encrypted round-trip passes. |
| **M5 Hardening** | POSIX ControlPersist, repack tuning, curl bootstrap, optional Go binary that implements `FORMAT.md` if Windows CPU turns out to matter. | Windows background CPU per sync under 0.5 s. |

M0 questions:
1. Does a worker started from an async hook survive Claude exiting on Windows, in both the CLI and VS Code? Compare `nohup` with `Start-Process`.
2. Do `/resume` and `claude --resume <id>` find a session placed in a re-encoded folder whose records hold a different `cwd`?
3. Does the picker sort by mtime, and does cleanup delete by mtime?
4. Do plugin hooks fire in VS Code?
5. Thin-push byte counts on real data.
6. Encoding of long and non-ASCII paths.
7. Does `--resume` append to the same file?
8. Does Codex backfill its sqlite index from restored rollouts?

### 2.18 Verification plan

All tests run in `tests/run.sh` with a temporary `HOME` and a `file://` bare remote. CI runs on ubuntu, macOS (`/bin/bash` 3.2) and Windows (Git Bash).

```bash
# T1: round-trip, byte-exact, cross-path remap
export HOME=$(mktemp -d); R=$(mktemp -d)/v.git; git init -q --bare "$R"
mkdir -p "$HOME/.claude/projects/c--w-iot" && cp tests/fixtures/big.jsonl "$HOME/.claude/projects/c--w-iot/$SID.jsonl"
session-sync setup --remote "file://$R" --no-gh --yes && session-sync sync --wait
H2=$(mktemp -d); HOME=$H2 session-sync restore --remote "file://$R" --apply --map "c--w-iot=/w/iot" --yes
cmp "$HOME/.claude/projects/c--w-iot/$SID.jsonl" "$H2/.claude/projects/-w-iot/$SID.jsonl"

# T2: footprint. 20 appends of 5 KB, print pack bytes per push
for i in $(seq 20); do head -c 5000 tests/fixtures/text.jsonl >> "$F"; session-sync sync --wait --progress 2>&1 | grep -o 'Writing objects.*'; done
# against real GitHub:
GIT_SSH_COMMAND="ssh -v -i ~/.session-sync/id_ed25519" git -C ~/.session-sync/repo.git push origin m/$MID 2>&1 | grep -E 'Transferred|Writing objects'

# T3: never-sync. Plant secrets, expect an empty result
touch ~/.claude/.credentials.json ~/.claude/sessions/1.abc.key ~/.claude/ide/1.lock; session-sync sync --wait
git -C ~/.session-sync/repo.git ls-tree -r --name-only m/$MID | grep -E 'credentials|\.key$|/ide/|auth\.json|\.claude\.json|shell-snapshots' && exit 1

# T4: 50 concurrent hooks give one worker and a consistent repo
for i in $(seq 50); do echo '{}' | session-sync hook turn & done; wait; session-sync sync --wait
git -C ~/.session-sync/repo.git fsck --connectivity-only && session-sync verify

# T5: crash mid-commit
session-sync worker & sleep 1; kill -9 $!; session-sync sync --wait && session-sync verify

# T6: offline, then online in one push
git -C ~/.session-sync/repo.git remote set-url origin file:///nonexistent; append 5 times; session-sync status | grep unpushed
git -C ~/.session-sync/repo.git remote set-url origin "file://$R"; session-sync sync --wait; session-sync status | grep 'unpushed=0'
```

More cases:
- **Segmentation:** exactly 1 MiB, a single 3 MiB line, a trailing partial line, a truncated file (expects a re-segment and a warning), a local delete (expects no deletion in the tree).
- **Union:** two machines, one fork, restore to a third. Assert the longest stream wins and the fork lands in `forks/`.
- **Encoding goldens:** `c:\Users\dell\Desktop\iot` → `c--Users-dell-Desktop-iot`, `/Users/raj/code/iot` → `-Users-raj-code-iot`.
- **Line endings:** on Windows, `sha256sum` of original and restored files must match.
- **End to end (nightly, with an API key):** `cd /w/iot && claude --resume $SID -p "Reply with exactly OK"` loads the full history. `/rewind` checkpoints are present.
- **Manual drill on this machine:**
  1. Use it for a day.
  2. Move `~/.claude/projects` aside.
  3. Run `/session-sync:restore`.
  4. `/resume` three sessions and keep chatting.
  5. Confirm the new machine branch picks up the appends.

---

## 3. Decisions for the user (max 4)

1. **Encrypt the backup?** **Recommended: no for v1** (plaintext in a private repo, with secret warnings). Add opt-in `age` encryption in M4. Choose yes if you paste `.env` contents or keys into Claude, or if the repo belongs to an organisation. If you do, you must store the passphrase in a password manager, because losing it loses the backup.
2. **Raise `cleanupPeriodDays` to 3650 in `~/.claude/settings.json`?** **Recommended: yes, now**, even before the plugin exists. Claude deletes transcripts older than 30 days, and this machine is already losing them.
3. **Sync `file-history/` (the `/rewind` checkpoints)?** **Recommended: on.** It is small (about 160 KB today), but it holds copies of files Claude edited, which can include `.env`.
4. **Cover Codex in v1?** **Recommended: Claude only in M1, Codex in M3.** Codex isn't installed here, and its hooks need a one-time `/hooks` approval. The repo layout already has room for it.
