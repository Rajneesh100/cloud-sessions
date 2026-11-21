# Adversarial review of the session-sync final design

## Facts checked on this machine (read-only)
- **Old transcripts are close to deletion.** Three transcripts in `projects/c--Users-dell-Desktop-iot/` were last modified on **2026-10-31**: `a4c50e34…` (8.5 MB), `b7cf5014…` and `c2c0f748…`. `cleanupPeriodDays` is **not set** in `~/.claude/settings.json`, and `.last-cleanup` is 2026-11-21T03:41Z. If cleanup works by mtime with the 30-day default, these three are deleted at the first Claude start after about **2026-11-30**, which is 9 days away. That is before M1 could ship.
- No session id appears in two project directories today.
- Every `.jsonl` ends with `\n`.
- The current session folder already holds 23 files (subagents and workflows).
- The longest path under `projects/` is 152 characters.
- `HOME=/c/Users/dell`, `USERPROFILE=C:\Users\dell`, `CLAUDE_CONFIG_DIR` is not set.
- **There is no `setsid`** in Git Bash, and stock macOS doesn't have it either.

## BLOCKERS

**B1. The restore mtime clamp deletes restored sessions about a day later.**
- Step 7 of §2.11 limits mtime to `now − (cleanupPeriodDays−1)` days. The next day those files are past the cutoff, and Claude's startup cleanup deletes them.
- Fix: before restore writes anything, require `cleanupPeriodDays` to be raised (setup does this). If the user declines, set mtime to now; picker order matters less than keeping the data.
- Setup must reject `cleanupPeriodDays: 0`. On recent versions 0 is documented, as far as I know, as "delete all transcripts and disable persistence". M0 should confirm this. Use a large value such as 3650.

**B2. Data is being lost now, so the "do it now" step can't wait for a release.**
- Decision 3.2 should not be a decision. It is a step for today, and it needs to land before about 2026-11-30.
- Also add a one-time `session-sync import <dir>` for a recovered `~/.claude`. Time Machine includes `~/.claude` by default, so ask the user whether the Mac had a Time Machine or other backup, or whether its SSD can be read at a repair shop.
- The design's line that lost sessions are unrecoverable is too absolute. Without such a backup they are gone; with one, they may be recoverable.

**B3. `find -newer stamp` never sees files with old mtimes.**
- This covers imported or recovered folders, `cp -p` / `tar -x` copies, and files restored by `restore` itself, whose mtimes are set to the past.
- On a machine set up after the fact, anything copied in with preserved mtimes is never backed up.
- Fix: run a full reconcile at setup, after restore, and once a day. Compare local sizes from `wc -c` against `ls-tree -l` ends for every allowlisted file, and ignore mtime. Use mtime only as the fast path.

**B4. Duplicate session ids break the per-session-id layout.**
- The same `<sid>.jsonl` can exist in two project folders. The design's own `restore --here` places a second copy while the first remains, and resume or fork across directories may copy files.
- Both copies map to `claude/s/<ab>/<sid>/main`. Each cycle sees the other one's prefix as wrong, so it deletes and re-segments the stream every time. Pushes become full re-uploads, and the tip keeps only one copy.
- Fix: in the single awk pass, find duplicate session ids. Store the extra copies under `claude/s/<ab>/<sid>@<pkeyhash>/`. Never write two copies of the same id locally: `--here` should move the file, not copy it.

**B5. The rewrite check only covers the open segment.**
- A file whose closed segments (before `k0·1MiB`) changed while its size still grew passes the check. The vault then holds old early segments joined to a new tail, and `--resume` fails to parse it or replays the wrong history.
- Fix: also hash a 4 KB anchor at offset 0 and the last 4 KB before `k0·2^20`, and compare them against the vault blobs. Batch this with one `git cat-file --batch` and `cmp -n`, with no extra git processes per stream. Weekly `verify` does a full `cmp`.

## MAJOR

**M1. A rewritten stream (`D` plus re-segment) drops the old version from every tip, and `squash` then destroys it.**
- Restore uses `--depth 1`, so content that lives only in history is invisible to restore.
- Fix: never `D` a stream. Move the old version to `…/<sid>/gen<N>/` in the tree, which costs nothing because the blobs are already stored. Forbid `squash` (or cut it).
- Diverged copies (forks) must also be **pushed**, as `…/<sid>/fork-<mid>/`, not just written to local `forks/`.

**M2. "Unmapped projects: `claude --resume <id>` still works" is probably wrong across operating systems.**
- When a session id belongs to another project's folder, Claude Code tells you to `cd <original cwd>` and does not resume. A Mac path like `/Users/raj/…` doesn't exist on Windows.
- Fix: rule 4 should place unmapped projects in a real local directory, for example `~/restored/<name>`, created and encoded the way Claude encodes it. Add an M0 test that resumes a Mac-origin session on Windows **from the mapped directory and from somewhere else**.

**M3. Process count grows with the number of changed streams, not the number of pushes.**
- Each stream starts `tail`, `head`, split, `git hash-object` (about 240 ms cold), `tail -c1`, awk, grep, cut and sort. That is roughly 10 processes per stream.
- A workflow turn here touches more than 20 subagent and journal files, so one sync costs 200+ processes and **5–15 s of CPU on Windows**. "About 20 per push, about 1 s" understates it by about 10×.
- Fix:
  - One `git cat-file --batch` for every open-segment prefix check.
  - One `hash-object --stdin-paths` over all extracted pieces.
  - Split with a single `dd`/`head` loop over pieces.
  - One secret-scan `grep` across all new-bytes files.
  - Skip streams whose size equals `end` before any work.

**M4. Windows command-line limit.**
- The first run passes thousands of paths as arguments to `wc -c f1 f2…`, `tar -cf - <files>`, and the never-sync awk. Windows' 32 KB command-line limit then gives "Argument list too long", and the initial import never finishes.
- Fix: use `tar -T listfile`, `wc -c < list`-style loops or `xargs`, and `--stdin-paths` everywhere.

**M5. The 90 s push watchdog can stall the queue forever.**
- The initial import is about 6 MB today, but a heavier user, or a slow or metered link, can need more than 90 s. Every retry is killed, and the backlog grows each time.
- Fix: base the watchdog on stalled progress (ssh `ServerAliveInterval` already covers dead links) and scale it with pack size. Make the initial import a series of commits, each about 20 MB, pushed one after another.
- Killing `git push` on Windows also leaves `ssh.exe` orphaned. Kill the process group.

**M6. The worker can die with its parent.**
- With `claude -p`, async hooks are killed at teardown. On POSIX that can be a kill of the whole process group, and `nohup … &` stays in that group.
- `setsid` is missing on macOS and in Git Bash.
- Fix: run `set -m` before the `&` (new process group) together with `nohup`, and redirect all fds.
- On Windows, Start-Process through PowerShell costs about 0.5–1 s of startup. Never use it in SessionEnd, which has a budget of about 1.5 s. SessionEnd should only `touch flush`, and the next SessionStart sweep is the safety net.

**M7. Two workers can run after sleep or resume.**
- If a laptop sleeps for more than 3 minutes, the heartbeat looks stale and a hook takes over the lock. The original worker wakes and keeps going.
- `fast-import`'s fast-forward check protects the ref, but `mv stamp.new stamp` from the losing worker can move the stamp forward past unsynced changes, and those changes are never picked up.
- Fix: after every sleep, the worker checks `lock/pid == $$` and exits if not. Advance the stamp only if `fast-import` exited 0 **and** the ref equals the new commit.

**M8. Hard-coded `~/.claude`.**
- Claude respects `CLAUDE_CONFIG_DIR`, and Git Bash's `$HOME` can differ from `USERPROFILE`, which is what Node's `os.homedir()` uses.
- Fix: take the root as `${CLAUDE_CONFIG_DIR:-<cygpath USERPROFILE>/.claude}`. Check it against `dirname(dirname(transcript_path))` from the SessionStart stdin.

**M9. Secrets in plaintext whole files.**
- `settings.json` is synced wholesale. Its `env` block (API keys, `ANTHROPIC_API_KEY`, proxy credentials) and `apiKeyHelper` go to git permanently. D2's redaction was dropped.
- `file-history` is on by default and copies edited `.env` files. The secret scan only covers new log bytes.
- Fix:
  - Run the secret scan over every emitted whole file.
  - Skip `settings.json` if it has an `env` key with secret-looking values, and warn.
  - Default `file-history` to on but exclude backups whose `trackingPath` basename matches `.env*`, `*.pem` or `*.key`. Map these through the transcript's `file-history-delta` records, or simply scan contents.
  - The secret scan only reads `seg.$k0`. It must scan **all** new pieces `k0..kN`.

**M10. A real-time "sync" expectation.**
- The user said "sync". The design is backup plus a one-time restore. A second live machine never pulls the first machine's later sessions.
- Fix: say this plainly in the README and the setup output. A `pull` command (fetch other `m/*`, union, materialise only missing or longer sessions) is cheap to add in M2 and covers the "new laptop while the old one still works" case.

## MINOR

1. **Interrupted turns.** `Stop` does not fire on Esc or API errors. Add an async `UserPromptSubmit` kick, which costs about 130 ms off the turn path.
2. **Encoding with `LC_ALL=C.UTF-8 sed`.** macOS has no `C.UTF-8` locale, so it falls back to per-byte replacement. Node replaces per UTF-16 code unit (an astral character becomes `--`). Prefer names Claude created itself (`origins/`, `--here`). Treat computed names as a fallback and log them.
3. **Permission prompts.** Slash commands run `session-sync` through the Bash tool, so every `/session-sync:status` prompts. Add `allowed-tools: Bash(session-sync:*)` frontmatter to each command.
4. **`self-install` while a worker is reading.** Write to a temp file and `mv` it into place (atomic), or use versioned filenames. Don't overwrite in place.
5. **Bare clone has no fetch refspec.** Duplicate-id handling and `pull` must pass an explicit `+refs/heads/m/*:refs/remotes/o/m/*`.
6. **`git archive` runs EOL filters.** It is safe only because of `autocrlf=false` and `* -text`, while Git for Windows sets `autocrlf=true` at system level. Materialise with `git cat-file --batch` instead, so restore cannot depend on attributes.
7. **Deploy-key file permissions.** Git Bash ssh can reject the key with "UNPROTECTED PRIVATE KEY" on `noacl` mounts. Add this to the M0 questions.
8. **Prompt suppression.** Also set `-c core.askPass=` and `SSH_ASKPASS=` to prevent GUI prompts, alongside `GIT_TERMINAL_PROMPT=0`.
9. **Local pack growth.** Each `fast-import` writes the full open segment (up to about 0.5 MB compressed) into a new pack. Fifty pushes add about 25 MB before repack. Repack every 20 commits or when packs exceed 50 MB.
10. **Resume behaviour.** If `--resume` copies history into a new session file, as older versions did, each resume uploads the full transcript again. M0 question 7 must also measure the bytes.
11. **Deleted memory files come back.** Deletions are never synced, so deleted `memory/*.md` reappear on restore. Note this in the docs.
12. **Write deploy key can wipe the backup.** It can force-push or delete branches, and free private repos have no rulesets. Mention this in SECURITY.md. The mitigation is revoking that machine's key.

## Factual claims: confirmed or to recheck
- These match the research and docs:
  - Hook events, async semantics, stdin fields.
  - SessionEnd budget of about 1.5 s.
  - SessionStart stdout becoming context, and `systemMessage` going to the user.
  - `bin/` added to PATH.
  - Commands namespaced as `/plugin:cmd`.
  - `gh repo deploy-key add --allow-write`.
  - `gh api meta .ssh_keys`.
  - Path encoding rule `[^A-Za-z0-9] → -`.
  - Append-only transcripts.
- **Not verified and to test in M0:**
  - Cleanup keys on mtime.
  - The meaning of `cleanupPeriodDays: 0`.
  - Cross-directory `--resume <id>` behaviour (M2 above).
  - Plugin hooks firing in VS Code. This session runs in VS Code, so M0 can test it directly.

## Cut from MVP (over-engineered)
- Duplicate machine id detection and new `mid`.
- `squash` (dangerous, see M1).
- Codex `--codex-cwd-rewrite` with offset deltas. It also breaks byte-exactness and conflicts with the prefix checks.
- `verify --drill` in M1. Keep plain `verify`.
- The SessionStart "N vault sessions belong here" hint, plus the restore stage index.
- The daily public-repo probe. Run it at setup and on any auth-class push error instead.
- GH013 handling with three options. A personal private repo won't hit it, so classify, block and print the message.
- The `<ab>` fan-out directory. Harmless, but not needed at this scale.
- Plugin and MCP reinstall proposals (move to M2+).

Keep the following: fixed 1 MiB segments, the session-id layout with B4's duplicate handling, one branch per machine, `fast-import`, the deploy key, `self-install`, never-delete, and the never-sync check before commit.
