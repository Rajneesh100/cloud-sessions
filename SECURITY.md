# Security model

## What protects your sessions
- **Two private repos.**
  - `claude-sessions-data` holds only ciphertext: AES-256-CTR plus HMAC-SHA256, gzip inside.
  - `claude-sessions-vault` holds the data key.
  - Setup refuses to use a repo that is not private.
- **Your GitHub login is the root of trust.** On a new machine, `gh auth login` gives access to the vault, and the vault gives the key. There is no passphrase to forget, and token or SSH-key rotation never matters.
- **Background sync uses a per-machine SSH deploy key** that can reach only the data repo. It cannot read the vault or any other repo. Revoke a lost machine's key in the data repo's Settings → Deploy keys.
- **Never synced:**
  - `.credentials.json`, `~/.claude.json`, `sessions/` (including `*.key`), `ide/` (auth tokens)
  - `*.local.json`, `.env*`, `*.pem`, `*.key`, `id_*`
  - `file-history/`, shell snapshots, caches
  - Plugin data, apart from the list of marketplaces

## The trade-off you accept
Anyone who takes over your GitHub account can read your backed-up sessions. That is the same exposure as a plain private repo. **Turn on GitHub 2FA**; setup warns if it can't confirm it.

What the encryption still buys you:
- If the data repo is ever made public, forked or shared, it is unreadable without the separate vault.
- GitHub never stores readable transcripts, and secret scanning or push protection never blocks a push because you pasted a key into a chat.

Keep a recovery code: run `bash ~/.cloud-sessions/bin/cloud-sessions recovery-code` in your own terminal (never in a chat) and save it in a password manager. If the vault repo is ever lost or emptied, `setup --key-file <file>` takes the code back and refills the vault. The code can't help if the data repo itself is lost.

## What a reader of the data repo can see without the key
File contents (transcripts, memory, settings, workspace manifests) are encrypted. The tree and commit metadata are not:
- **Session UUIDs**, and the project folder names each session belonged to. These names encode the absolute path, for example `c--Users-you-Desktop-myproject`.
- **Names of the files in each session folder**, for example `subagents/agent-<id>.jsonl` and `tool-results/...`.
- **Under `h/`, the names of your agents, commands, skills, plans and todos files**, for example `h/agents/reviewer.md`.
- **Machine ids** (derived from the hostname) and the times of every sync.
- **Approximate sizes:** stream byte offsets are in the chunk names, so how much you wrote per session over time is visible.

## Known limits
- **The data key is cached in plain form** at `~/.cloud-sessions/dk` (mode 600). Moving it to the OS keychain is planned.
- **The derived keys are passed to `openssl` as command-line arguments** (`-K`, `-hmac`). Other processes of the same user, or an administrator, can see them in the process list while a sync runs. Feeding keys through pipes instead is planned.
- **The blob MAC binds the leaf name but not the full path.** Someone who can write to the data repo, meaning one of your own machines' deploy keys, could move a valid blob to another path.
- **A write deploy key can force-push its machine's branch.** Personal private repos can't protect branches. Keep backups of important machines' branches, or revoke keys of lost machines quickly.
- **The background timer** runs `~/.cloud-sessions/bin/cloud-sessions tick` as you, with no extra privileges. It is a scheduled task named `cloud-sessions` on Windows, `com.github.cloud-sessions` in LaunchAgents on macOS, or a tagged crontab line on Linux. `cloud-sessions schedule off` removes it.
- **Pausing (`cloud-sessions pause`) stops uploads only.** The local transcript still contains whatever you pasted.

## Encryption, honestly
The encryption is built from standard primitives with the `openssl` command line (AES-256-CTR, HMAC-SHA256, encrypt-then-MAC; see FORMAT.md). It has not been independently audited.

## Reporting a problem
Please report security issues privately through GitHub: the repo's Security tab → "Report a vulnerability". Don't open a public issue.
