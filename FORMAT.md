# cloud-sessions repo format, version 1

This is the contract for the data repo (`<user>/claude-sessions-data`). Any implementation, such as a future native binary, must read and write exactly this.

## Branches
- `refs/heads/m/<machine-id>`: one branch per machine. Only that machine writes it, and only by fast-forward.
- On restore, a new machine's first commit has the **union** tree of all branches. For logs, the longest stream wins. For whole files, the newest branch wins. The union's objects already exist on the remote, so its push is nearly empty.

## Tree
Each logical file `L` is a **directory** in the tree. Its leaves say what it holds:

| Leaf | Meaning |
|---|---|
| `<12-digit start>-<12-digit end>` | Encrypted chunk with bytes `[start, end)` of an append-only log. Chunks are contiguous from 0, and the stream's length is the largest `end`. |
| `a<len>-<16 hex>` | Empty blob. Anchor = keyed hash (NK) of the log's first `len` bytes, used to detect rewritten files. |
| `=<16 hex>` | Encrypted whole file. The name is the keyed hash (NK) of the plaintext. |

| Logical path | Local source |
|---|---|
| `FORMAT` | plaintext `cloud-sessions 1` |
| `s/<sid>/t` | `projects/<enc>/<sid>.jsonl` (log) |
| `s/<sid>/d/<rest>` | `projects/<enc>/<sid>/<rest>`: `*.jsonl` = log, else whole |
| `s/<sid>/p/<enc>` | empty marker: the session lived in project folder `<enc>` |
| `s/<sid>@<enc>/…` | second copy of a session id that exists in two project folders |
| `s/…/t.g<N>` | earlier version of a log that was rewritten or truncated locally (never deleted) |
| `p/<enc>/memory/<rest>` | `projects/<enc>/memory/<rest>` (whole) |
| `h/<rest>` | allowlisted files under `~/.claude` (whole) |

`<enc>` is Claude Code's project folder name: the launch path with every character outside `[A-Za-z0-9]` replaced by `-`.

Deletions are never propagated. Whole files are replaced by deleting the directory `L` and writing a new `=` leaf; git history keeps the old one.

## Encryption
- **Data key `DK`:** 64 hex chars, stored as `data-key` in the vault repo.
- **Subkeys** (each `HMAC-SHA256(key = DK as ASCII, msg)`, hex):
  - `EK = HMAC(DK, "cloud-sessions enc v1")`
  - `MK = HMAC(DK, "cloud-sessions mac v1")`
  - `NK = HMAC(DK, "cloud-sessions name v1")`
- **Chunk / whole-file blob:**
  ```
  "CS1:" <32 hex IV> "\n"  ||  AES-256-CTR(key=EK, iv=IV, gzip(plaintext))  ||  MAC
  MAC = HMAC-SHA256(key = MK as ASCII, leafname "\n" || header line || ciphertext)   (32 raw bytes)
  ```
  The MAC is checked before decrypting. A wrong key or a tampered blob fails the MAC.
- **Names:** `NK` names are the first 16 hex chars of `HMAC-SHA256(key = NK as ASCII, data)`.

## Logs are synced in whole lines
A sync uploads only up to the last `\n`, so every stream end falls on a line boundary and restored files are always valid JSONL.
