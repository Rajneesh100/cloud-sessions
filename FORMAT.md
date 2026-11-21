# cloud-sessions repo format, version 1

This is the contract for the data repo (`<user>/claude-sessions-data`). Any implementation, such as a future native binary, must read and write exactly this.

## Branches
- `refs/heads/m/<machine-id>`: one branch per machine. Only that machine writes it, and only by fast-forward.
- On restore, a new machine's first commit has the **union** tree of all branches:
  - For logs, the longest stream wins.
  - For whole files, the newest write time wins.
  - The union's objects already exist on the remote, so its push is nearly empty.

## Tree
Each logical file `L` is a **directory** in the tree. Its leaves say what it holds:

| Leaf | Meaning |
|---|---|
| `<12-digit start>-<12-digit end>` | Encrypted chunk with bytes `[start, end)` of an append-only log. Chunks are contiguous from 0, and the stream's length is the largest `end`. |
| `a<len>-<16 hex>` | Empty blob. Head anchor = keyed name (NK) of the log's first `len` (at most 4096) bytes. |
| `z<end>-<16 hex>` | Empty blob. Tail anchor = keyed name of the last at most 4096 bytes before `end`. A file whose already-synced bytes changed (truncated, rewritten, edited in place) is detected by either anchor. |
| `=<16 hex>-<epoch>` | Encrypted whole file. The name is the keyed name of the plaintext plus the time this machine stored it (`=<16 hex>` without epoch = time 0). |

| Logical path | Local source |
|---|---|
| `FORMAT` | plaintext `cloud-sessions 1` |
| `K/<16 hex>` | empty: key check value, `HMAC(NK, "cloud-sessions keycheck")[:16]`. Writers refuse to write with a key that doesn't match. |
| `s/<sid>/t` | `projects/<enc>/<sid>.jsonl` (log) |
| `s/<sid>/d/<rest>` | `projects/<enc>/<sid>/<rest>`: `*.jsonl` = log, else whole |
| `s/<sid>/p/<enc>` | empty marker: the session lived in project folder `<enc>` |
| `s/<sid>@<enc>/…` | second copy of a session id that exists in two project folders |
| `s/…/t.g<N>` | earlier version of a log that was rewritten locally or diverged on restore (never deleted) |
| `p/<enc>/memory/<rest>` | `projects/<enc>/memory/<rest>` (whole) |
| `p/<enc>/ws/<machine-id>` | workspace manifest of that project on that machine (whole, see below) |
| `h/<rest>` | allowlisted files under `~/.claude` (whole) |

`<enc>` is Claude Code's project folder name: the launch path with every UTF-16 code unit outside `[A-Za-z0-9]` replaced by `-`.

Deletions are never propagated. A whole file is replaced by deleting the directory `L` and writing a new `=` leaf; git history keeps the old one.

Path components that git cannot store (`.git`, trailing dot or space, `\`, `:`) are skipped with a warning.

## Workspace manifest
Plain text, tab separated:
```
cwd	<launch folder, native form>
repo	<path relative to cwd, or .>	<branch or ->	<HEAD sha or ->	<unpushed commits or ?>	<1 if uncommitted changes>	<name=url ...>
```

## Encryption
- **Data key `DK`:** 64 hex chars, stored as `data-key` in the vault repo.
- **Subkeys** (each `HMAC-SHA256(key = DK as ASCII, msg)`, hex):
  - `EK = HMAC(DK, "cloud-sessions enc v1")`
  - `MK = HMAC(DK, "cloud-sessions mac v1")`
  - `NK = HMAC(DK, "cloud-sessions name v1")`
- **Blob:**
  ```
  "CS1:" <32 hex IV> "\n"  ||  AES-256-CTR(key=EK, iv=IV, gzip(plaintext))  ||  MAC
  MAC = HMAC-SHA256(key = MK as ASCII, leafname "\n" || header line || ciphertext)   (32 raw bytes)
  ```
  The MAC is checked before decrypting. A wrong key or a tampered blob fails the MAC.
- **Names:** keyed names are the first 16 hex chars of `HMAC-SHA256(key = NK as ASCII, data)`.

## Logs are synced in whole lines
A sync uploads only up to the last `\n`, so every stream end falls on a line boundary and restored files are always valid JSONL.
