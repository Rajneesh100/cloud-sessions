# Research report: cutting data size and delay when syncing Claude Code session JSONL to a private GitHub repo

I did not change anything (read-only inspection and web research only). The numbers below come from measurements on this machine (`C:\Users\dell\.claude`), the git and GitHub docs, and reasoning from how git's pack format works.

## 0. What the data looks like on this machine

| Item | Value |
|---|---|
| `~/.claude/projects` | 13 MB, 11 `*.jsonl` files (two larger than 1 MB), plus `<session>/subagents/`, `<session>/workflows/`, `memory/*.md` |
| Largest session | `a4c50e34-….jsonl`: 8.49 MB, 1,522 lines. Line size: median 1.6 KB, p90 3.7 KB, p99 128 KB, max 314 KB |
| Base64 images in that file | 34 images, 3.45 MB (40% of the file) |
| Whole file compressed (gzip -6) | 4.42 MB (52%). Lines without images compress to 21% (3.26 MB → 0.70 MB). Another session: 1.72 MB → 0.39 MB (23%) |
| Last 5 KB of the file, compressed alone | **2,170 B (43%)**. Last 20 KB → 7,260 B. Last 100 KB → 36,202 B |
| `git hash-object` on the 8.5 MB file | 145 ms, of which about 80 ms is just starting the git process on this Windows box |
| `gzip -1` on 8.5 MB (git's loose-object level) | 0.54 s, output 4.63 MB |
| Other directories | `file-history` 162 KB (rewind snapshots, written once and never changed), `plugins` 3 MB, `skills` 4.3 MB, `backups` 640 KB, `~/.claude.json` 166 KB (changes every time Claude Code starts) |
| Never sync | `.credentials.json`, `sessions/*.key` and `sessions/*.json` (live process registry), `session-env/`, `shell-snapshots/`, `cache/`, `ide/` |
| Tools | git 2.56, gh 2.103 (logged in through the keyring), openssl at `/ucrt64/bin`, gpg, xz. **No zstd, no age, no jq, no node, no python.** `~/.codex` does not exist |
| Data growth | About 13 MB raw in 3 weeks, so roughly 0.6 MB/day raw and 0.3 MB/day compressed |

Starting a process is the main fixed cost on Windows, at about 80 ms per git call. The amount of data per sync is small by comparison.

## 1. Plain git: what `git push` sends when you append to a file

- **How it works.** `git push` sends a thin pack by default (`--thin` is passed to send-pack). `pack-objects --thin` "omit[s] the common objects between a sender and a receiver" and can build deltas against objects the remote already has. The receiver repairs the pack with `index-pack --fix-thin`. Git's delta format for an append is one *copy(0, oldlen)* instruction of a few bytes plus *insert(new bytes)*. Each object is then zlib-compressed. Default delta window is 10 and depth 50; files larger than `core.bigFileThreshold` (512 MiB) are never deltified.
- **Estimate for appending 5 KB to a 10 MB JSONL file:**
  - New blob as a delta: about 2.2 KB (the inserted bytes compress at about 43%, as measured above).
  - Commit object: about 0.2 KB.
  - Changed trees (root, `projects/`, the project directory, the session directory), each a delta against the old tree: about 0.1–0.3 KB.
  - Pack header and trailer: 32 B.
  - **Total pack: about 2.5–3 KB.**
  - Fixed cost per push: TLS handshake with GitHub's certificate chain (about 5–7 KB), ref advertisement (a few hundred bytes for a handful of branches), HTTP headers (about 1–2 KB). Over SSH, about 3–5 KB of key exchange instead.
  - **Real total: about 10–15 KB per push, and 70–80% of it is connection overhead.** Batching several turns into one push therefore saves more than shrinking the payload.
- **Local cost (the hidden problem with copying the file as-is).**
  - Every `git add` or `hash-object -w` of the 10 MB file writes a **complete new loose object**. `core.looseCompression` defaults to 1, so that is about 2.5–5 MB each time (4.63 MB measured for the 8.5 MB file) and about 0.5 s of CPU.
  - 100 syncs of one long session produce 250–500 MB of loose objects. `gc.auto` only triggers at about 6,700 loose objects, which is far too late, so the tool would need to run `git repack -d` itself.
  - At push time, `pack-objects` has to decompress the old and new 10 MB versions to compute the delta: about 0.1–0.3 s and 30–60 MB of RAM. This grows with file size, not with the size of the change.
- **GitHub side.**
  - Git warns above 50 MiB. GitHub **blocks files above 100 MiB** (only Git LFS can store larger ones). It recommends repos stay under 1 GB and "strongly recommends" under 5 GB.
  - Your 50 MB target sessions would therefore cause warnings, then rejected pushes. Copying session files as-is is not viable over the long run.
  - After GitHub repacks the repo, an append-only history costs about the compressed final file plus small deltas per version, with an occasional extra full copy when the delta depth limit is reached.

## 2. Comparing file layouts (per sync: append 5 KB to a 10 MB session)

| Layout | Pack sent per sync | Local CPU / disk per sync | Long-term repo growth | 100 MB limit | Restore |
|---|---|---|---|---|---|
| **(a) Copy file as-is** | ~2.5 KB (delta) | Hash + compress the whole 10 MB (0.2–0.6 s), +2.5–5 MB of loose objects until repack | ~+2.2 KB per sync after repack | **Fails at 100 MB** | Trivial |
| **(b1) Fixed 1 MiB segments split on line breaks; only the last segment is rewritten** | ~2.5 KB (delta against the previous last segment) | At most 1 MiB to hash and compress (under 60 ms), at most about 0.3–0.5 MB loose | Same as (a) | Never reached | `cat seg-*` in order |
| **(b2) Immutable chunk per sync (only the new bytes)** | ~2.4–2.7 KB (blob has no delta, but it is only the new bytes) | About 5 KB to hash; nothing for repack to fix | Exactly the compressed new bytes, ~2.2 KB per sync | Never reached | Concatenate chunks in offset order; file count grows with the number of syncs |
| **(c) gzip/zstd each file before commit** | **The whole compressed file every time: 2.5–5 MB (about 1,000–2,000× worse)** | Compress 10 MB | Full copy per sync, no deltas | Delays the limit | Decompress |
| (c′) `gzip --rsyncable` / `zstd --rsyncable` | Partial deltas | Same as (c) | Varies | — | Fragile, and the flag is not available on every platform (macOS gzip is uncertain, and there is no zstd here). Rejected |
| **(d) Encrypt each file as-is** | **The whole file every time: 2.5–10 MB** | Encrypt 10 MB | Full copy per sync | Fails | Decrypt |
| **(d′) Encrypt immutable chunks: gzip each new chunk, then age** | ~2.2 KB plus about 0.2 KB of age header, about 2.5 KB | About 5 KB | ~2.4 KB per sync. About 1.7–2× that if small chunks are later merged into sealed 1 MiB segments | Never reached | Decrypt and gunzip each chunk, then `cat` |

**Why (c) and (d) fail.** Compressed or encrypted output looks random, and one appended byte changes all output after it (and for encryption, everything because of the nonce or IV). Git can no longer find a delta. git-crypt behaves the same way: its IV is an HMAC of the whole file, so an append changes the entire ciphertext. Git already zlib-compresses every object, so compressing first only removes git's own optimisation.

**Recommendation:**
- **Without encryption: (b1).** Store each session as `sessions/<proj>/<uuid>/seg-<12-digit start offset>.jsonl`, splitting at 1 MiB on line boundaries (a single line larger than 1 MiB gets its own segment). Do not compress these files; git does it.
  - On the wire it costs the same as copying the file as-is.
  - Local work is bounded at 1 MiB per sync.
  - Files can never hit the 100 MB limit.
  - There are only about 50 files for a 50 MB session.
- **With encryption: (d′).** Each sync writes `chunk-<start offset>.jsonl.gz.age`. When small chunks add up to 1 MiB or more, or there are more than 64 of them, replace them with one sealed `seg-<offset>.jsonl.gz.age`.
  - Optionally, squash history now and then: create an orphan commit with the same tree and force-push it. This sends almost nothing because every blob is already on the server, though GitHub frees unreachable objects only lazily.
- **Safety check in both modes.** Keep local state per file: the last synced offset plus a hash of the 4 KB before it.
  - If the file got shorter or that hash no longer matches, treat the file as rewritten and start a new generation directory.
  - Only sync up to the last `\n`, because the docs say the transcript "is written asynchronously and may lag the current turn".
- **Other files.** Small whole files (`file-history/*`, `memory/*.md`, `settings.json`, `CLAUDE.md`, `skills/`, `agents/`, `commands/`, the plugin manifests) are stored as plain blobs. Git skips unchanged content automatically because identical content has the same hash.
- **`~/.claude.json`.** Sync it as one file (a change costs about a 1 KB delta). Do not restore it blindly: it holds machine-specific fields and may hold MCP secrets in `env`. Merge only selected keys on restore. There is no jq here, so Claude itself could do that merge as part of a restore command.

## 3. Fast commits, batching pushes, concurrency, offline use, several machines

- **Separate git directory and no working tree.** Use a bare repo at `~/.claude-sync/repo.git` and its own `GIT_INDEX_FILE`. Never point `GIT_WORK_TREE` at `~/.claude`: `git add -A` or `git status` would scan everything, and on Windows each file check is slow. Steps per sync:
  1. `git hash-object -w --stdin` (fed by `tail -c +N | head -c L`), or `--stdin-paths` for whole files. Reading from stdin means no end-of-line conversion is applied.
  2. Pass all path changes in one batch to `git update-index --index-info`.
  3. `git write-tree`.
  4. `git commit-tree -p <tip>`.
  5. `git update-ref refs/heads/m/<machine> <new> <old>`, which only succeeds if the branch still points at `<old>`.

  That is about 5–6 process starts, roughly 0.4–0.5 s on this Windows machine and under 50 ms on mac or Linux.
- **One-process alternative.** `git fast-import` can do a whole commit in a single process. It writes a small pack per run, so run `git repack -d` or `git maintenance run --task=incremental-repack` every ~100 commits (`gc.autoPackLimit` is 50).
- **Required repo settings.** `core.autocrlf=false` and a `.gitattributes` containing `* -text`. Git for Windows defaults to converting line endings, which would corrupt JSONL on checkout or `git archive`. Also `GIT_TERMINAL_PROMPT=0`, `GCM_INTERACTIVE=never`, and ssh `-o BatchMode=yes`, so a background job never hangs waiting for a prompt.
- **Triggers.**
  - A `Stop` hook ("When Claude finishes responding") and a `SubagentStop` hook, both with `"async": true` ("runs in the background without blocking"; no timeout is enforced on async hooks). Each just creates `~/.claude-sync/dirty/<session_id>` holding `transcript_path`. That is idempotent and needs no file appends.
  - `PreCompact` and `SessionEnd`. `SessionEnd` hooks share a **1.5 s** budget, so they must only start a detached worker, never push themselves.
  - A full scan on `SessionStart`, and every few minutes, for memory, file-history and settings, using `find -newer <stamp>`.
- **Batching.** A single worker takes a lock with `mkdir ~/.claude-sync/lock`, which is atomic on NTFS, APFS and ext4 and needs no `flock`. The lock directory holds a pid file; the lock is taken over if that pid is dead or the lock is older than 10 minutes. Worker loop:
  1. Delete each dirty marker *before* processing it, so a new append recreates it.
  2. Commit.
  3. Push after 10–15 s with no new changes, or at most every 60 s.
  4. Push straight away on `SessionEnd`.

  If the laptop dies you lose at most about one minute. At 200 pushes a day that is about 2–3 MB of total traffic.
- **Concurrent sessions.** Only the worker touches the repo, so git's own `index.lock` never conflicts. A leftover `index.lock` is deleted only while the worker holds our lock.
- **Offline.** Always commit locally. A failed push leaves the branch ahead of the remote and the next run sends everything in one thin pack. Use a timeout on push (`http.lowSpeedLimit`/`lowSpeedTime`, or ssh `ConnectTimeout`).
- **Several machines.** Each machine pushes **only its own branch**, `refs/heads/m/<machine-id>`.
  - Every push is a fast-forward, so nothing needs to be fetched first: one round trip, no merges, no conflicts.
  - When a new machine is restored, its branch starts from the restored tip, so it is a complete snapshot from the start.
  - A resumed session continues from the same offsets, so the segment and chunk names line up.
  - Restore takes the union of all branches. For each session, use the longest version whose content matches. For shared files (memory, settings, CLAUDE.md, skills), use the version from the newest commit.
  - Project directory names encode absolute paths (`c--Users-dell-Desktop-iot` versus a Mac's `-Users-<you>-…`), so restore needs a path-mapping step. That belongs in the restore design, not the sync design.
- **Codex CLI.** `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` is also append-only, so the same layout works.

## 4. Restore speed

- **Recommended:** `git clone --depth 1 --no-single-branch --no-checkout <repo> ~/.claude-sync/repo.git`. This fetches only the tip of every machine branch; identical content is downloaded once. Then write files out with `git archive <branch> <paths> | tar -x -C ~/.claude` or `git checkout-index`, with `core.autocrlf=false`.
  - Transfer is about the compressed size of the current data: roughly 4–7 MB for this user today, a few seconds.
  - Pushing from this shallow clone works because GitHub already has the parent commits.
- **To also keep history:** `--filter=blob:none` (partial clone) downloads all commits and trees but only the file contents that are checked out. Missing contents are fetched in batches during checkout. Do not call `cat-file` once per file, because that triggers one fetch per file.
- **Partial restore:** `git sparse-checkout set sessions/<proj>/` for one project.
- **Fallback without git:** `gh api repos/<o>/<r>/tarball/m/<id>` downloads a tarball.

## 5. Authentication: one SSH deploy key per machine, with write access

- **Why a deploy key:**
  - It is limited to one repo, has no expiry, and needs no credential helper, keychain or GUI prompt.
  - `ssh-keygen` and ssh ship with macOS, Linux, Windows OpenSSH and Git for Windows.
- **Setup:**
  - Generate `~/.claude-sync/id_ed25519` (never synced).
  - Set `core.sshCommand = ssh -i <key> -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=<pinned github host key>`.
  - Register the key with `gh repo deploy-key add key.pub --allow-write --title <machine>`. You are already logged in to gh as Rajneesh100, so this is one command. Otherwise, print the key and a link to the repo's deploy-key settings.
  - If port 22 is blocked, fall back to `ssh.github.com:443`.
- **Lost or stolen device:** delete that machine's deploy key on GitHub.
- **Alternatives:**
  - `gh auth setup-git` is zero-friction, but its OAuth token has the `repo` scope, which covers all your repos. Fine as a quick-start fallback.
  - A fine-grained PAT limited to Contents read/write on one repo is equally narrow. No expiry has been allowed for personal fine-grained PATs since October 2024, but organisations default to a 366-day maximum. It also needs a credential helper on each OS (GCM, osxkeychain or libsecret).

## 6. Secrets in transcripts

- **GitHub will not block these pushes in the default setup.**
  - Push protection on private repos requires the paid **GitHub Secret Protection** add-on, which is aimed at Team or Enterprise organisations.
  - The free per-user push protection only covers **public** repos.
  - So a personal private repo will normally accept transcripts containing secrets, and those secrets then stay in git history permanently.
- **If the repo belongs to an org that has push protection on:** a push with a detected secret is rejected (`GH013` / "push declined due to … secret"). Because every later push includes that commit, sync stays stuck. The worker should recognise that message, stop retrying, and alert the user with three options:
  1. Use GitHub's bypass link and retry.
  2. Switch to encrypted mode.
  3. Rewrite the local branch. This is a last resort and breaks faithful restore.
- **Redaction before commit: rejected as a default.** It breaks exact restore, because `/resume` would replay altered content. At most, offer it as an opt-in list of patterns.
- **Encryption: use age with an X25519 recipient.**
  - The machine only needs the **public** key to encrypt, so a background job never handles the secret key. The secret key is needed only on restore.
  - Streaming authenticated encryption, about 200 B of header.
  - Encrypted content is never matched by secret scanning.
  - Costs: it needs one extra download (age is a single binary, not installed here), and losing the key means losing the backup. Setup must show the `AGE-SECRET-KEY` once and tell the user to store it in a password manager.
  - Fallbacks: `openssl enc` has no authenticated modes (no GCM). `gpg --batch --recipient-file` works on Windows and Linux but is not on stock macOS.
- **Recommended default:**
  1. Plaintext in a **private** repo. The tool checks `gh api repos/{o}/{r} --jq .private` at setup and before pushing, and refuses if the repo is public.
  2. Credential and key files are always excluded.
  3. No redaction.
  4. A local warning, without changing the data, when new chunks match high-confidence patterns (`AKIA`, `ghp_`/`github_pat_`, `sk-ant-`, `sk-`, `xox[bp]-`, `-----BEGIN … PRIVATE KEY`).
  5. An `--encrypt` setup option (layout d′) that is strongly suggested to anyone who pastes `.env` contents or uses an org-owned repo.

  The layout keeps the costs close: encrypted mode is about 2.5 KB per sync, the same as plaintext.

## Recommended design

- **Unencrypted (default):**
  - 1 MiB line-aligned segments, with only the last one rewritten.
  - A bare repo written with plumbing commands, no working tree.
  - One branch per machine, push only (no fetch).
  - Async `Stop`/`SubagentStop` hooks mark dirty, one worker commits, and pushes are batched (10–15 s quiet, at most every 60 s, immediately on `SessionEnd`).
  - Periodic `git repack -d`.
  - **About 2.5–3 KB of payload and 10–15 KB on the wire per push.** Repo growth is about the compressed content: roughly 110 MB a year for this user, and about 1 GB a year even at 10× the usage, which is still within GitHub's recommendation. A yearly history squash keeps it there if needed.
- **Encrypted:** immutable gzip+age chunk per sync, merged into sealed 1 MiB segments. About 2.5 KB per sync and about 1.7–2× the repo growth of plaintext.
- **Auth:** an SSH deploy key per machine, registered through gh.
- **Restore:** `clone --depth 1 --no-single-branch`, union of branches, files written with `autocrlf=false`, then remap project paths.

Sources:
- [GitHub: About large files on GitHub](https://docs.github.com/en/repositories/working-with-files/managing-large-files/about-large-files-on-github)
- [GitHub: About push protection](https://docs.github.com/en/code-security/secret-scanning/introduction/about-push-protection)
- [GitHub: Push protection for users](https://docs.github.com/en/code-security/how-tos/secure-your-secrets/prevent-future-leaks/push-protection-for-users)
- [GitHub: Choosing GitHub Secret Protection](https://docs.github.com/en/enterprise-cloud@latest/code-security/securing-your-organization/understanding-your-organizations-exposure-to-leaked-secrets/choosing-github-secret-protection)
- [GitHub blog: Push protection free for public repos](https://github.blog/news-insights/product-news/push-protection-is-generally-available-and-free-for-all-public-repositories/)
- [GitHub changelog: Optional expiration for fine-grained PATs (Oct 2024)](https://github.blog/changelog/2024-10-18-new-pat-rotation-policies-preview-and-optional-expiration-for-fine-grained-pats/)
- [GitHub: Managing your personal access tokens](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)
- [git-pack-objects (--thin, --window/--depth, delta reuse)](https://git-scm.com/docs/git-pack-objects)
- [git-config (gc.auto, core.bigFileThreshold, core.looseCompression, receive.unpackLimit)](https://git-scm.com/docs/git-config)
- [Claude Code hooks reference (Stop/SessionEnd, async, 1.5 s SessionEnd budget, transcript lag)](https://code.claude.com/docs/en/hooks)

These points come from my knowledge and were not fetched in this session:
- `git push` uses `--thin` by default ([git-push](https://git-scm.com/docs/git-push)).
- How partial clone fetches missing objects ([partial-clone](https://git-scm.com/docs/partial-clone)).
- `hash-object --stdin` applies no line-ending conversion ([git-hash-object](https://git-scm.com/docs/git-hash-object)).
- `openssl enc` has no authenticated modes ([openssl-enc](https://docs.openssl.org/master/man1/openssl-enc/)).
- age's format ([age spec](https://age-encryption.org/v1)).
