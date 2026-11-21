# session-sync: zero-dependency design for syncing Claude Code and Codex sessions to a private GitHub repo

The plugin is a Claude Code plugin made of one POSIX bash script (`bin/session-sync`, roughly 450 lines), a `hooks.json`, and four slash-command prompt files. It needs only bash and git. `gh` and ssh-keygen are optional; setup uses them if they are present.

I checked a few things read-only. Git Bash here has `git 2.56`, `ssh`, `ssh-keygen`, `tail`, `head`, `awk`, `sed`, `cksum`, `find`, `timeout`, `nohup`, `cygpath`, `gzip` and `openssl`, but no `setsid`. `~/.claude/projects` holds `c--Users-dell-Desktop-cloud-sessions` and `c--Users-dell-Desktop-iot`. I created, changed and deleted nothing. I ignored the plan-file prompt because the task forbids writing files.

---

## 1. Architecture and components

```
 Claude Code (CLI / VS Code)            Codex CLI (optional)
   │ Stop, SubagentStop, PreCompact,       │ Stop / SessionEnd hook in ~/.codex/hooks.json
   │ SessionStart, SessionEnd (hooks)      │ (or notify=)
   ▼                                       ▼
 bin/session-sync hook <evt>   ── ~5 ms: touch dirty marker, start worker if no lock ──┐
                                                                                        ▼
                                     bin/session-sync worker  (detached with nohup, single instance by mkdir-lock)
                                       loop: scan (find -newer stamp, allowlisted roots)
                                             → segment new bytes → git hash-object
                                             → update-index → write-tree → commit-tree → update-ref
                                             → push own branch refs/heads/m/<machine-id>  (debounced)
                                       exits after 2 min of no changes
                                                │ ssh deploy key, BatchMode
                                                ▼
                                  GitHub PRIVATE repo  <you>/claude-sessions
                                    refs/heads/m/<machine-A>, m/<machine-B>, ...
```

The components:
- **Hook shim** (the `hook` subcommand). It never parses JSON, never touches git and always exits 0. It drains stdin, marks the state dirty and starts the worker if none is running.
- **Worker** (the `worker` subcommand). It is the only process that writes the repo. It uses a bare repo with its own index, git plumbing only, no working tree, and never runs `git add` or `git status` over `~/.claude`.
- **CLI** (`setup | status | sync | restore | doctor | uninstall`). The slash commands call it through the Bash tool, since `bin/` is on PATH while the plugin is enabled.
- **Claude itself as the UI and JSON tool.** No jq exists on this machine. Interactive steps such as merging `settings.json` or picking a mapping for an unmatched project are done by Claude inside the slash command. Background code never needs JSON.

### Plugin file tree (plugin code repo, public, no secrets)

```
session-sync/                          # marketplace repo <you>/session-sync
├── .claude-plugin/
│   ├── plugin.json                    # {"name":"session-sync","version":"0.1.0","description":"..."}
│   └── marketplace.json               # single-plugin marketplace pointing at "./"
├── hooks/
│   └── hooks.json
├── bin/
│   └── session-sync                   # the whole implementation, bash 3.2-compatible
├── commands/
│   ├── setup.md                       # /session-sync:setup [owner/repo]
│   ├── status.md                      # /session-sync:status
│   ├── sync.md                        # /session-sync:sync   (flush now, wait for push)
│   └── restore.md                     # /session-sync:restore [owner/repo] [--project X]
├── codex/
│   └── hooks.json.snippet             # installed into ~/.codex/hooks.json by setup if Codex is present
├── tests/
│   └── run.sh                         # pure-bash tests with a file:// bare repo as the "remote"
└── README.md
```

The name `session-sync` avoids the reserved `claude-` and `anthropic-` prefixes.

### hooks/hooks.json

```json
{
  "description": "session-sync: back up Claude Code sessions to your private GitHub repo",
  "hooks": {
    "SessionStart": [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook start" }] }],
    "Stop": [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook turn" }] }],
    "SubagentStop": [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook turn" }] }],
    "PreCompact": [{ "hooks": [{ "type": "command", "async": true,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook turn" }] }],
    "SessionEnd": [{ "hooks": [{ "type": "command", "timeout": 1,
      "command": "bash \"${CLAUDE_PLUGIN_ROOT}/bin/session-sync\" hook end" }] }]
  }
}
```

The script is called as `bash "<path>"`, so it does not depend on the exec bit or shebang handling on Windows. `${CLAUDE_PLUGIN_ROOT}` expands with forward slashes in shell form. `SessionEnd` is synchronous because of its 1.5 s budget, but it only writes a flush marker and starts the worker, which takes about 30 ms.

### Hook shim (the whole hot path)

```bash
hook() {                                   # $1 = start|turn|end
  cat >/dev/null 2>&1                      # drain stdin JSON; we don't parse it
  [ -f "$D/config" ] || { [ "$1" = start ] && hint_once; exit 0; }
  : >"$D/dirty"; [ "$1" = end ] && : >"$D/flush"
  lock_alive || nohup bash "$SELF" worker </dev/null >/dev/null 2>&1 &
  exit 0
}
```

The shim ignores `transcript_path` and `session_id`. The worker finds changes itself with `find -newer <stamp>`. That removes JSON and path-escaping problems (Windows `C:\\...` in JSON versus `/c/...`) and also catches files that no hook fired for, such as Codex, crashes and Desktop-app sessions.

### Local state: `~/.session-sync/` (never synced; outside `CLAUDE_PLUGIN_DATA`, so it survives uninstall and plugin updates)

```
config              key=value lines, parsed with sed, never sourced: repo, remote, machine, mode, file_history, codex
id_ed25519(.pub)    per-machine deploy key
known_hosts         GitHub host keys pinned at setup (from `gh api meta`, or a fingerprint shown for confirmation)
repo.git/           bare repo; GIT_INDEX_FILE=repo.git/ss-index
state/<mirrored relpath>   one line per tracked source: "<seg_start> <synced_size> <cksum_of_512B_before_synced>"
stamp  dirty  flush  lock/pid  status  log (rotated to 200 lines)
```

State uses a mirrored file tree rather than a TSV or associative array because macOS ships bash 3.2, which has no `declare -A`, `mapfile` or `${x,,}`.

---

## 2. What is synced

Selection is an **allowlist** (roots relative to `~/.claude` and `~/.codex`) plus a hard **denylist** that is checked after it as a second guard.

| Synced (default) | Why |
|---|---|
| `projects/*/*.jsonl` | Session transcripts, which is what `--resume` reads |
| `projects/*/<sid>/**` (`subagents/**`, `workflows/**`, `tool-results/**`) | Needed for a full session restore. The transcript references these. |
| `projects/*/memory/**` | Auto-memory: tiny and valuable |
| `settings.json`, `CLAUDE.md`, `keybindings.json`, `agents/`, `commands/`, `output-styles/`, user `skills/` (excluding `skills/synced/`) | Your customisations. `settings.json` is scanned for secrets in `env` and `apiKeyHelper`. |
| `plans/`, `todos/` | Small. Part of resuming a session as it was. |
| `file-history/**` (on by default, `file_history=0` turns it off) | `/rewind` checkpoints. About 160 KB today. May contain copies of edited `.env` files, so it is scanned. |
| Codex: `sessions/**/rollout-*.jsonl`, `archived_sessions/**`, `history.jsonl`, `AGENTS.md`, `skills/`, `memories/` | Codex transcripts and user material |

| Never synced | Why |
|---|---|
| `.credentials.json`, `sessions/*.key`, `ide/*.lock`, Codex `auth.json` | **Secrets** (OAuth tokens, key material, IDE auth tokens) |
| `~/.claude.json`, `backups/` | Caches plus `machineID`, `userID` and `oauthAccount` PII, all regenerated at login. A Phase 3 option can extract user `mcpServers` through Claude with env values stripped. |
| `sessions/*.json`, `session-env/`, `shell-snapshots/` | Runtime and machine-specific. Shell snapshots can capture the environment. |
| `plugins/`, `skills/synced/`, `cache/`, `mcp-needs-auth-cache.json`, `.last-cleanup` | Regenerable. Plugin enablement already travels in `settings.json`. |
| Codex `state_5.sqlite*`, `log/`, `version.json` | A live database (copying the WAL can corrupt it). Codex rebuilds it from rollouts. |
| `%LOCALAPPDATA%`/`%TEMP%` Claude dirs, per-project `.claude/settings.local.json` | Logs and scratch. Project-local files belong in the project's own repo. |

**Deletions never propagate.** The index persists across runs, and the worker only adds or modifies entries. When Claude's 30-day cleanup deletes a local transcript, the repo is unaffected. Setup also offers to set `cleanupPeriodDays` to 3650 (Claude edits `settings.json` with your consent).

### Repo layout (each machine branch has the same shape)

```
.gitattributes                      "* -text -diff"   (no end-of-line conversion; no giant diffs in the web UI)
README.md                           what the repo is; written once
claude/projects/<P>/<sid>.jsonl/000000000000      transcript segment starting at byte 0
claude/projects/<P>/<sid>.jsonl/000001048890      next segment (name = 12-digit start offset)
claude/projects/<P>/<sid>/subagents/agent-x.jsonl/000000000000   (any *.jsonl is segmented)
claude/projects/<P>/<sid>/subagents/agent-x.meta.json            (other files stored whole)
claude/projects/<P>/memory/MEMORY.md
claude/projects/<P>/_origin/<machine-id>    "cwd=C:\Users\dell\Desktop\iot\nremote=git@github.com:x/iot.git\nos=win\nhome=C:\Users\dell"
claude/home/settings.json, CLAUDE.md, agents/..., plans/..., file-history/<sid>/<hash>@vN
codex/sessions/2026/11/21/rollout-...-<uuid>.jsonl/000000000000
codex/home/history.jsonl, AGENTS.md
machines/<machine-id>               hostname, os, created; written once at setup
```

- `<P>` is Claude's encoded directory name. Windows drive letters are lowercased (`C--` becomes `c--`) so terminal and VS Code launches don't split one project in two.
- **The git tree is the manifest.** `git ls-tree -r -l` gives every path, blob and size, so no separate index file exists to go stale or conflict. The `_origin` files give each project a portable identity (absolute cwd plus git remote URL), captured once per project per machine.
- Restoring a transcript means concatenating its segments in name order. A file of N bytes is complete when the last segment's offset plus its size equals N.

---

## 3. Trigger strategy

| Event | Action |
|---|---|
| `Stop`, `SubagentStop`, `PreCompact` (async) | Mark dirty and make sure the worker is running |
| `SessionStart` (async) | Same, plus a full sweep, which also catches crashes and Codex/Desktop activity. Emits a `systemMessage` only when something is wrong (not set up, push failing for more than 1 h, secret warning, repo turned public). Silent otherwise, so no context tokens are spent. |
| `SessionEnd` (sync, ≤1 s) | Write the flush marker and start the worker, so the push happens right away with no debounce |

**Worker loop:**
1. Take the lock with `mkdir "$D/lock"` (atomic on NTFS, APFS and ext4) and write a pid file. A lock is stale when `kill -0 pid` fails or it is more than 10 min old.
2. `rm dirty`, then `touch stamp.new` *before* scanning. Scan with `find <allowlisted roots> -newer stamp -type f`. On success, rename `stamp.new` to `stamp`. The overlap window between scans is harmless because every check is idempotent against the offset state.
3. For each changed file, segment or hash it (section 4). Feed all changes in one batch to `update-index --index-info`, then `write-tree`. If the tree equals HEAD's tree, skip the commit. Otherwise `commit-tree -p HEAD`, `update-ref refs/heads/m/<id> <new> <old>`, and only then write the state files (crash-safe; a re-run produces identical objects).
4. **Push rule:** push when there is an unpushed commit and either (a) 10 s have passed with no new dirty marker, (b) 60 s have passed since the last push, or (c) the flush marker exists. Command: `timeout 60 git push -q origin m/<id>:m/<id>`.
5. **Linger:** poll every 20 s (sleep plus one `find`). Exit after 2 minutes with no changes and nothing unpushed. A long agentic turn therefore keeps getting backed up between `Stop` events, without a per-tool `PostToolUse` hook.

**Offline queue:** commits always land locally. A failed push leaves the branch ahead of `origin`, and the next successful push sends everything in one thin pack. Retries back off (1 m, 5 m, 15 m) and are recorded in `status`. Nothing is lost locally.

**Background safety:** the worker sets `GIT_TERMINAL_PROMPT=0` and `GCM_INTERACTIVE=never`. The ssh command is `ssh -i ~/.session-sync/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o UserKnownHostsFile=~/.session-sync/known_hosts`. Repo config sets `core.autocrlf=false`, `core.longpaths=true` and `gc.auto=0`. The worker runs `repack -d -q` itself every 50 commits and `prune --expire=2.weeks.ago` monthly.

---

## 4. Data footprint per push

**Segmented append (layout b1).** Each `*.jsonl` is stored as line-aligned segments of about 1 MiB. Only the last, open segment is rewritten.

```bash
# per changed jsonl: state = seg_start synced cks
size=$(wc -c <"$f" | tr -d ' ')                      # portable; GNU and BSD stat differ
[ "$size" -lt "$synced" ] || tail_cks_mismatch && regenerate   # rewritten or truncated: re-segment from 0
tail -c +$((seg_start+1)) "$f" | LC_ALL=C awk -v max=1048576 -v partial=$(lastbyte_not_nl "$f") \
  '{n+=length($0)+1; if(n-s>=max){print n; s=n}} END{if(partial)n-=length($0)+1; print "end",n}'
# -> cut points relative to seg_start; each piece:  tail -c +A | head -c L | git hash-object -w --stdin
```

- Bytes are taken only up to the last `\n`, since the transcript can lag mid-write. A partial final line waits for the next run.
- `hash-object --stdin` applies no end-of-line conversion, so JSONL bytes are preserved exactly on Windows.
- Local work per sync is bounded at about 1 MiB however large the session grows. No file can approach GitHub's 100 MiB limit; a 50 MB session becomes about 50 files.
- The initial import of the existing 8.5 MB session splits into about 9 segments in the same pass.

**Why not gzip or encrypt each file?** Either one turns every append into a full re-upload of 2.5–10 MB, because git can no longer compute a delta. Git already zlib-compresses objects, and `git push` sends a **thin pack** in which the rewritten open segment is a delta against the copy the server already has.

**Other levers:**
- Shallow tree depth: about 5 changed trees per commit, roughly 0.4 KB.
- Tiny fixed commit messages (`s 3f 12.4KB`) and a fixed author, so a commit object is about 200 B.
- `pack.compression=9`.
- Debounce merges a burst of turns and subagent stops into one push.
- One ref per machine, so the ref advertisement stays small.
- Phase 5 adds ssh `ControlMaster`/`ControlPersist=5m`, which drops the 3–5 KB key exchange from pushes in a burst.

**Estimated bytes per push:**

| Turn type | Appended JSONL | Pack payload | On the wire (ssh) |
|---|---|---|---|
| Chat or small edit | 3–15 KB | 1.5–7 KB | **6–12 KB** |
| Tool-heavy (large reads or outputs) | 50–150 KB | 15–50 KB | 20–55 KB |
| Screenshot or image (base64 barely compresses) | ~200 KB | ~150 KB | ~155 KB |
| Debounced burst of 5 chat turns | 40 KB | ~15 KB | ~20 KB (overhead paid once) |

- A typical day of about 200 turns sends 2–3 MB.
- Repo growth is roughly the compressed content, about 0.3 MB/day for you today, or about 110 MB/year.
- The first full import of today's ~21 MB `~/.claude` is about 6 MB compressed.

**Local CPU per sync:**
- Windows: about 12–15 process spawns, roughly 1–1.5 s, all in the background.
- macOS/Linux: under 100 ms.
- Phase 5 can move blobs and commit into one `git fast-import` process if the Windows cost matters.

---

## 5. Multi-machine and concurrency

- **One branch per machine:** `refs/heads/m/<machine-id>`, where the id is `<hostname-slug>-<8 random hex>` generated at setup.
  - Every push is a fast-forward of your own branch, so there is no fetch-before-push, no merge and no conflict.
  - Concurrent Claude sessions on one machine share the single worker through the lock. Only the worker touches git, so `index.lock` cannot conflict.
- **Restored machine:** its first commit has as parents the tips of all branches it restored from, built with `commit-tree -p A -p B`. Its tree is the union of those branches, so:
  - the new branch is a complete snapshot from its first commit;
  - its pushes delta against objects GitHub already has;
  - a resumed session continues in the same segment paths at the same offsets.
- **Union rule at restore:**
  - Paths that exist on only one branch are taken as-is.
  - Segment paths: take the larger blob after checking that it is a prefix-extension. The check is `git cat-file blob <big> | head -c <small_size> | git hash-object --stdin` compared with the smaller blob's id.
  - Whole files (memory, settings, CLAUDE.md, skills): take the version from the branch with the newest commit.
  - Diverged transcripts (the same session continued on two machines after a fork) are reported, and the version from the newest commit wins in the restored tree. The other version stays intact in its own branch's history.
- **Duplicate machine id** (for example a cloned disk image): the push is rejected as non-fast-forward. The worker fetches that ref. If the ref is not an ancestor of its own tip, it mints a new id and continues.

---

## 6. Restore flow on a new machine

### Steps for the user

1. Install Git (on Windows, Git for Windows) and Claude Code.
2. Run `gh auth login` (optional but smoother).
3. Run `claude plugin marketplace add <you>/session-sync`, then `claude plugin install session-sync@session-sync`.
4. Start `claude` anywhere and run `/session-sync:restore <you>/claude-sessions`, or `/session-sync:setup`. Setup sees existing `m/*` branches and offers restore.

### What `restore` does

1. Set up auth exactly as setup does (section 7).
2. `git clone --bare --depth 1 --no-single-branch <remote> ~/.session-sync/repo.git`. Only branch tips are fetched (about 6 MB today), and identical blobs are downloaded once.
3. Build the union tree (section 5). `git archive <union-tree> | tar -x -C ~/.session-sync/stage`: one git process, no checkout, `* -text`, so no CRLF damage.
4. **Project path mapping.** For each `claude/projects/<P>`, read `_origin/*`, then try in order:
   - (a) the original cwd exists here: use it;
   - (b) replace the old home prefix with the new `$HOME`, converting between `\` and `/`, Windows and POSIX, with `cygpath -w` on Windows: use it if it exists;
   - (c) search `~`, `~/code`, `~/src`, `~/Desktop`, `~/projects` (depth ≤3) for a git repo whose `remote.origin.url` matches, after normalising ssh and https forms;
   - (d) otherwise list the unmatched projects. In the slash command, Claude asks you where each one lives, or you can keep it at its original encoded name.
5. Encode the target with Claude's rule: `printf '%s' "$newcwd" | sed 's/[^A-Za-z0-9]/-/g'` in a UTF-8 locale. Then write segments into `~/.claude/projects/<enc(newcwd)>/<sid>.jsonl` with `cat seg/* > tmp && mv tmp final`.
   - If a local file exists, keep whichever is longer when one is a prefix of the other, and report any divergence.
   - Transcript contents are **not rewritten**. `--resume` keys on the directory and the sessionId, and old absolute paths are just history text.
6. Home files:
   - Copy `memory/`, `agents/`, `commands/`, `skills/`, `plans/` and `file-history/` with no-clobber.
   - Write `settings.json` to `settings.json.restored`, then Claude merges it into the live one, showing you the diff. It contains hooks and `enabledPlugins`, which you should see before they take effect.
7. Write `state/` offsets for every restored file, so later appends extend the same segments instead of re-uploading.
8. Create the new machine branch (union commit) and push it. From then on, sync is automatic.
9. Report: N sessions in M projects restored, unmatched projects, and the command `claude --resume <id>`. `/resume` inside each project directory lists that project's sessions.

### Codex adapter

- **Sync:** the same segmenter is applied to `~/.codex/sessions/**/rollout-*.jsonl`, which is append-only with a single writer. `history.jsonl` is stored whole because Codex may compact it.
- **Triggers:**
  - The Claude-side worker's sweep includes `~/.codex` whenever it runs.
  - If `~/.codex` exists, setup offers to add async `Stop` and `SessionEnd` hooks to `~/.codex/hooks.json` that call the same `session-sync hook turn|end`. You must trust them once in Codex `/hooks`.
  - If you decline, a `notify` fallback is used.
- **Restore:**
  - Rollouts go back to their identical date paths, with no remap needed. `codex resume --all` or `codex resume <id>` works.
  - The default per-cwd picker needs the project at the same path. An optional `--rewrite-codex-cwd` edits `cwd` with sed in `session_meta`/`turn_context`, on local copies only, never in the repo.
  - Start Codex once afterwards so it rebuilds `state_5.sqlite`. Older builds without backfill may not index restored sessions; this is a test item.

---

## 7. Setup UX and auth

`/session-sync:setup [owner/repo]` is a prompt file. Claude runs `session-sync setup …` and talks you through the choices:
1. Check that `git`, `ssh` and `ssh-keygen` exist. `gh` is optional.
2. Repo: if it is missing and `gh` exists, run `gh repo create <name> --private`. Verify it is private with `gh api repos/o/r --jq .private`. `gh`'s built-in `--jq` stands in for jq.
3. Generate a machine id and `git init --bare`, then write the repo config (section 3).
4. **Auth: an SSH deploy key per machine.**
   - `ssh-keygen -t ed25519 -N '' -f ~/.session-sync/id_ed25519 -C session-sync-<machine>`.
   - Register it with `gh repo deploy-key add id_ed25519.pub --allow-write --title <machine>`. Without `gh`, setup prints the public key and the `https://github.com/<o>/<r>/settings/keys/new` link.
   - It is scoped to one repo, never expires, and needs no credential helper, so a background job can never trigger a GCM popup.
   - Port 22 blocked: fall back to `ssh.github.com:443`.
   - Lost laptop: delete that machine's deploy key on GitHub.
   - Fallback auth: existing HTTPS credentials via `gh auth setup-git`. It is broader (`repo` scope on all your repos), so it is offered but not the default.
5. Pin GitHub's host keys from `gh api meta`. Test with `git ls-remote`.
6. If the remote already has `m/*` branches, offer restore. Otherwise do the initial import and push, with a progress note (about 6 MB for you).
7. Offers:
   - set `cleanupPeriodDays: 3650`;
   - install Codex hooks;
   - keep `file-history` on or turn it off.

**Other commands:**
- `/session-sync:status`: machine id, repo, last commit and push times with results, unpushed commit count, repo size, warnings, and the active lock or pid.
- `/session-sync:sync`: flush now and wait for the push result.
- `/session-sync:restore [repo] [--project <name>] [--dry-run]`.
- `session-sync doctor`: checks privacy, auth, host key, lock and repo health.
- `session-sync uninstall`: removes local state and asks before deleting the deploy key.

---

## 8. Security and secrets

- **Private-only, enforced.**
  - At setup and once a day in the worker, run an anonymous probe: `git -c credential.helper= ls-remote https://github.com/o/r` with `GIT_TERMINAL_PROMPT=0`. If it **succeeds**, the repo is public, so pushing stops and a `systemMessage` alert is raised. This needs no extra tools.
  - When `gh` is available, `gh api … --jq .private` also runs.
- **Never-sync list** (section 2) is enforced twice: allowlisted roots plus a denylist check on every path.
- **Secret scan (warn, don't alter).**
  - New bytes are already piped through the worker, so they are also passed through `grep -Eo` for high-confidence patterns: `AKIA[0-9A-Z]{16}`, `gh[pousr]_[A-Za-z0-9]{36}`, `github_pat_`, `sk-ant-`, `sk-[A-Za-z0-9]{20,}`, `xox[bpa]-`, `-----BEGIN [A-Z ]*PRIVATE KEY`.
  - A hit records the file and pattern type (never the value) in `status`, and the next `SessionStart` shows a one-line warning.
  - Redaction is **off by default** because it breaks faithful `/resume`. `scan=block` is opt-in and holds that file's sync until `session-sync allow <file>`.
- **GitHub push protection** (only on org repos with Secret Protection): if push stderr contains `GH013` or `push declined`, set `blocked`, stop retrying, and alert with three options: use GitHub's bypass link and retry, switch to encrypted mode, or rewrite the local branch (last resort).
- **Encryption (Phase 4, optional, breaks zero-dependency).** If `age` is on PATH:
  - Each sync writes an immutable `chunk-<off>.jsonl.gz.age` (layout d′). Chunks are sealed into ~1 MiB segments later.
  - The background job needs only the **public** recipient key.
  - The secret key is shown once at setup for your password manager and is needed only at restore.
  - This costs about the same per push as plaintext (~2.5 KB payload) and about twice the repo growth.
  - `openssl enc` was rejected (no authenticated encryption), and `gpg` was rejected (not on stock macOS).
- **Default: plaintext in a private repo.** Say this clearly at setup: GitHub staff access policies apply, and anything you paste stays in git history forever.

---

## 9. Failure modes

| Failure | Handling |
|---|---|
| Offline or GitHub down | Commit locally, push later with backoff. Status shows the unpushed count. |
| Auth revoked or key deleted | Push fails as permission denied: set `auth_error` and alert on next SessionStart. `doctor` re-registers the key. |
| Repo deleted or renamed | `ls-remote` fails: alert. Local repo intact. `setup --repo new` re-points it and pushes everything. |
| Repo made public | Anonymous probe succeeds: stop pushing and alert. |
| GH013 push protection | Stop retrying and alert with the three options in section 8. |
| Worker killed (machine sleeps, Claude exits on Windows) | State is written only after `update-ref`. A re-run is idempotent (same objects, tree unchanged, no commit). The next hook restarts it. |
| Stale lock | Dead pid or age over 10 min: take it over. `index.lock` is removed only while holding our lock. |
| Partial last line | Sync only up to the last `\n`. |
| Transcript rewritten or truncated (future Claude change) | Shorter size or 512-byte tail-checksum mismatch: re-segment the file from 0. History keeps the old version. |
| Local cleanup deletes old transcripts | Not propagated (index persists). Setup recommends raising `cleanupPeriodDays`. |
| Single huge line or file | Segments bound file size. A line over 100 MiB cannot be stored: skip it and warn. Not realistic. |
| Two machines share a machine id | Non-fast-forward: mint a new id (section 5). |
| Case-variant project dirs (`C--` and `c--`) | Drive letter normalised to lowercase in the repo key. |
| Long cwd (>200 chars, hash-suffixed dir name) or non-ASCII paths | Restore cannot trust `encode()`. It looks for an existing `~/.claude/projects/*` dir whose transcripts' `cwd` matches. Otherwise it asks, or keeps the original name, and resume by id still works. |
| CRLF corruption | `hash-object --stdin`, `* -text`, `autocrlf=false`, `git archive`. A test checks sha equality on Windows. |
| bash 3.2 on macOS, BSD tools | No bashisms beyond 3.2. Use `wc -c` instead of `stat`, plain `tail`/`head -c`. CI runs on macOS `/bin/bash`. |
| Plugin update or uninstall | State lives in `~/.session-sync`, not in plugin dirs. Hooks disappear on uninstall, local repo kept. |
| Git Bash missing on Windows | Claude Code requires it anyway. `doctor` checks. |

---

## 10. Milestones

| Phase | Scope | Exit criteria |
|---|---|---|
| **M0 spike (1 day)** | Validate the risky assumptions: (1) does a `nohup` worker started from an async hook survive Claude exit on Windows, macOS and Linux? (2) does `claude --resume <id>` and `/resume` work after placing the JSONL in a re-encoded dir on another OS or home? (3) do plugin hooks fire in the VS Code entrypoint? (4) does Claude care that the `cwd` inside the transcript differs? | Written findings. Design adjusted. |
| **M1 MVP** | Claude only, plaintext. `hook`, `worker` (scan, segment, commit, push, debounce, linger), `setup` (deploy key via `gh`), `status`, `sync`. Restore with remap rules (a) and (b). Single machine branch. | Real sessions back up within about 15 s of a turn. A fresh `HOME` restore is byte-identical and resumable. |
| **M2 Restore and multi-machine** | Union of branches, prefix checks, remote-URL matching, interactive mapping, `--project`, `--dry-run`, settings merge through Claude, duplicate-id handling | Two simulated machines plus a restore to a third produce the correct union. |
| **M3 Codex** | Codex roots in the sweep, hooks/notify installer, optional cwd rewrite at restore | `codex resume <id>` works after restore. |
| **M4 Security** | Secret scan warnings, privacy probe, GH013 handling, optional `age` mode | Planted fake tokens are reported. A public repo blocks pushes. |
| **M5 Hardening** | `fast-import` single-process commit, ssh ControlPersist, `repack`/`prune` maintenance, an optional "squash history" command, curl one-liner bootstrap, marketplace polish | Windows sync CPU under 0.5 s. Median push under 12 KB on the wire. |

### Test and verification plan

- **`tests/run.sh`** is pure bash. The remote is a `file://` bare repo and `HOME` is a temporary dir. Cases:
  - append, sync and restore, then `cmp` the result byte-for-byte;
  - segment boundaries at 1 MiB exactly and with a single 3 MiB line;
  - partial trailing line;
  - truncate or rewrite detection;
  - local deletion is not propagated;
  - a storm of 50 concurrent `hook turn` calls yields exactly one worker and a consistent repo;
  - a kill -9 mid-commit, then a re-run, stays consistent;
  - offline, then online, pushes all commits;
  - two machines plus a restore give the correct union;
  - a diverged session is detected;
  - golden encode tests: `c:\Users\dell\Desktop\iot` → `c--Users-dell-Desktop-iot`, `/Users/raj/code/iot` → `-Users-raj-code-iot`;
  - never-sync: plant `.credentials.json`, `*.key` and `auth.json` and assert they are absent from every tree.
- **CI matrix:** GitHub Actions on ubuntu, macos (`/bin/bash` 3.2) and windows (Git Bash).
- **Footprint check:** `GIT_TRACE_PACKET`/`GIT_TRACE2_EVENT` on push to record bytes per push for scripted text, tool and image appends. Assert median ≤12 KB on the wire for chat turns, and that no push re-uploads a sealed segment.
- **End-to-end on real machines:**
  1. Use Claude on this Windows box for a day.
  2. Move `~/.claude/projects` aside.
  3. Restore with `HOME` pointed elsewhere, and also on a Linux VM.
  4. `claude --resume` 3 sessions, check that history, subagents, memory and `/rewind` behave, then continue chatting and confirm the new machine branch picks up the appends.

---

## 11. Weaknesses of this design

1. **Nothing already lost comes back.** The dead Mac's sessions are gone. This only protects sessions from install time on, and Claude's 30-day cleanup means anything older than 30 days on this machine is already deleted.
2. **Bash on Windows is slow.** About 80 ms per process gives roughly 1–1.5 s of CPU per sync. It is invisible because it runs in the background, but not elegant. Staying portable to bash 3.2 and BSD tools also limits the code style.
3. **No JSON parsing.** The design relies on mtime and size heuristics and offloads JSON merges to Claude in interactive commands. A change to Claude's storage format (for example compaction that rewrites files) is only detected, not understood.
4. **Path remapping is heuristic.** Non-ASCII and very long paths may not encode the way Claude does. `/rewind` checkpoints point at old absolute paths, so rewind across a path change is limited. Old paths stay inside transcript text.
5. **Plaintext by default.** Anything you or your tools print, `.env` contents included, goes to GitHub history forever. Encryption needs `age`, which breaks the zero-dependency goal.
6. **Hooks only fire while Claude or Codex runs.** Activity from other tools is caught only at the next session's sweep. Whether a detached worker survives exit on Windows is unverified (M0); at worst the last up-to-60 s are pushed at the next session start, and the data is still on local disk.
7. **Codex needs a one-time `/hooks` trust step**, plus a rebuild of the sqlite index after restore that is unverified on older builds.
8. **The repo grows without bound** (about 110 MB/year for you today; far more with heavy image use). Shrinking it needs a history squash and force-push, and GitHub frees space lazily.
9. **Diverged edits to the same session on two machines** don't merge. One wins in the restored tree, and the other survives only in its branch history.
10. **The user still has to do things**: install Git, authenticate `gh` (or paste a deploy key), and run setup once per machine. Uninstalling leaves the deploy key on GitHub until it is removed.
