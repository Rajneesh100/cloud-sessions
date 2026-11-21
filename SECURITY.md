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

Lost the GitHub account itself? Run `cloud-sessions recovery-code` (in your own terminal, never in a chat) and keep the printed key in a password manager.

## Known limits (v0.1)
- **The data key is cached in plain form** at `~/.cloud-sessions/dk` (mode 600). Moving it to the OS keychain is planned.
- **Path names are not encrypted.** The repo's paths show session UUIDs and Claude's project folder names (for example `c--Users-you-Desktop-myproject`). File contents are encrypted.
- **A write deploy key can force-push its machine's branch.** Personal private repos can't protect branches. Keep backups of important machines' branches, or revoke keys of lost machines quickly.
- **Pausing (`cloud-sessions pause`) stops uploads only.** The local transcript still contains whatever you pasted.
