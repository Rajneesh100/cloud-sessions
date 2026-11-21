#!/usr/bin/env bash
# End-to-end tests. Everything runs in a sandbox under ./.tmp/tests with
# file:// remotes. Nothing outside the project folder is touched.
#   bash tests/run.sh

set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CS="bash $ROOT/bin/cloud-sessions"
SB=$ROOT/.tmp/tests
PASS=0; FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }

machine() {  # machine <n>: switch env to sandbox machine n
  export CLOUD_SESSIONS_HOME=$SB/m$1/cs CLAUDE_CONFIG_DIR=$SB/m$1/claude CLOUD_SESSIONS_USER_HOME=$SB/m$1/home
  mkdir -p "$CLAUDE_CONFIG_DIR" "$CLOUD_SESSIONS_USER_HOME"
}
mid() { sed -n 's/^mid=//p' "$CLOUD_SESSIONS_HOME/config"; }
remote_tree() { git --git-dir="$SB/data.git" ls-tree -r --name-only "m/$(mid)"; }
line() { printf '{"type":"user","cwd":"c:\\\\Users\\\\dell\\\\Desktop\\\\iot","timestamp":"2026-11-%02dT10:00:00.000Z","n":%d,"pad":"%s"}\n' "$1" "$1" "$(head -c 300 /dev/zero | tr '\0' x)"; }
stop_workers() { local f; for f in "$SB"/m*/cs/lock/pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done; return 0; }

stop_workers; sleep 1
rm -rf "$SB"; mkdir -p "$SB"
git init -q --bare "$SB/data.git"; git init -q --bare "$SB/vault.git"
SETUP_ARGS=(--no-gh --remote "file://$SB/data.git" --vault-remote "file://$SB/vault.git")

echo "T1 first backup on machine 1"
machine 1
P=$CLAUDE_CONFIG_DIR/projects/c--Users-dell-Desktop-iot
S1=11111111-1111-1111-1111-111111111111
mkdir -p "$P/$S1/subagents" "$P/memory" "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/ide" "$CLAUDE_CONFIG_DIR/file-history/$S1" "$CLAUDE_CONFIG_DIR/agents"
for i in 1 2 3; do line $i; done > "$P/$S1.jsonl"
printf '{"a":1}\n' > "$P/$S1/subagents/agent-a.jsonl"
echo '{"agentType":"x"}' > "$P/$S1/subagents/agent-a.meta.json"
echo '# memory' > "$P/memory/MEMORY.md"
echo '{"model":"opus"}' > "$CLAUDE_CONFIG_DIR/settings.json"
echo 'agent' > "$CLAUDE_CONFIG_DIR/agents/helper.md"
# never-sync plants
echo SECRET > "$CLAUDE_CONFIG_DIR/.credentials.json"; echo k > "$CLAUDE_CONFIG_DIR/sessions/9.abc.key"
echo '{"authToken":"x"}' > "$CLAUDE_CONFIG_DIR/ide/1.lock"; echo x > "$CLAUDE_CONFIG_DIR/settings.local.json"
echo x > "$CLAUDE_CONFIG_DIR/file-history/$S1/abc@v1"; echo 'K=1' > "$P/$S1/.env"
$CS setup "${SETUP_ARGS[@]}" > "$SB/setup1.out" 2>&1
check "setup succeeds" grep -q 'all pushed' "$SB/setup1.out"
check "transcript stream in repo" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^s/$S1/t/000000000000-'"
check "subagent log in repo" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q 's/$S1/d/subagents/agent-a.jsonl/'"
check "memory, settings, agents in repo" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^p/.*/memory/MEMORY.md/' && git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^h/settings.json/' && git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^h/agents/helper.md/'"

echo "T3 never-sync"
if remote_tree | grep -Eq 'credentials|\.key|/ide/|settings\.local|file-history|\.env'; then bad "secret paths excluded"; else ok "secret paths excluded"; fi

echo "T7 ciphertext only"
leak=0
for s in $(git --git-dir="$SB/data.git" ls-tree -r "m/$(mid)" | awk '{print $3}'); do
  git --git-dir="$SB/data.git" cat-file -p "$s" | grep -aq -e '"type"' -e 'memory' -e 'opus' && leak=1
done
[ $leak = 0 ] && ok "no plaintext in any blob" || bad "no plaintext in any blob"

echo "T2 append footprint"
old=$(git --git-dir="$CLOUD_SESSIONS_HOME/repo.git" rev-parse "m/$(mid)")
for i in 4 5 6 7 8 9 10 11 12 13 14 15; do line $i; done >> "$P/$S1.jsonl"   # ~4 KB turn
$CS sync --wait >/dev/null 2>&1
pk=$(printf 'm/%s\n^%s\n' "$(mid)" "$old" | git --git-dir="$CLOUD_SESSIONS_HOME/repo.git" pack-objects --stdout --thin --revs -q | wc -c)
echo "       4 KB turn -> $pk byte pack"
[ "$pk" -lt 3000 ] && ok "push pack under 3 KB" || bad "push pack under 3 KB ($pk)"
check "verify byte-identical" $CS verify

echo "T8 partial line is held back"
printf '{"partial":' >> "$P/$S1.jsonl"
$CS sync --wait >/dev/null 2>&1
end=$(remote_tree | grep "^s/$S1/t/[0-9]" | sed 's/.*-//' | sort | tail -1)
full=$(($(wc -c < "$P/$S1.jsonl") - 11))
[ $((10#$end)) -eq $full ] && ok "stream ends at last newline" || bad "stream ends at last newline ($end vs $full)"
printf '1}\n' >> "$P/$S1.jsonl"
$CS sync --wait >/dev/null 2>&1
check "completed line synced, verify ok" $CS verify

echo "T8 rewritten file is kept, never deleted"
head -n 2 "$P/$S1.jsonl" > "$P/x" && mv "$P/x" "$P/$S1.jsonl"
line 99 >> "$P/$S1.jsonl"
$CS sync --wait >/dev/null 2>&1
check "old version moved to .g1" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^s/$S1/t.g1/'"
check "new version verifies" $CS verify

echo "T8 local delete does not delete backup"
S2=22222222-2222-2222-2222-222222222222
line 1 > "$P/$S2.jsonl"; $CS sync --wait >/dev/null 2>&1
rm "$P/$S2.jsonl"; : > "$CLOUD_SESSIONS_HOME/reconcile"; $CS sync --wait >/dev/null 2>&1
check "deleted session still in backup" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^s/$S2/t/'"

echo "T4 concurrent hooks -> one worker"
line 50 >> "$P/$S1.jsonl"
before=$(grep -c 'worker start' "$CLOUD_SESSIONS_HOME/log" 2>/dev/null); before=${before:-0}
for i in $(seq 20); do $CS hook turn & done; wait
for _ in $(seq 30); do sleep 1; [ -d "$CLOUD_SESSIONS_HOME/lock" ] && break; done
sleep 3
cnt=$(( $(grep -c 'worker start' "$CLOUD_SESSIONS_HOME/log") - before ))
[ "$cnt" -eq 1 ] && ok "exactly one worker started by 20 hooks" || bad "exactly one worker started by 20 hooks ($cnt)"
for _ in $(seq 60); do sleep 1; grep -q 'last_push_ok=1' "$CLOUD_SESSIONS_HOME/status" && ! git --git-dir="$CLOUD_SESSIONS_HOME/repo.git" rev-list --count "m/$(mid)" --not refs/cs/pushed | grep -qv '^0$' && break; done
stop_workers; sleep 1
check "fsck clean" git --git-dir="$CLOUD_SESSIONS_HOME/repo.git" fsck --connectivity-only
check "verify after concurrent hooks" $CS verify

echo "T6 offline then online"
git --git-dir="$CLOUD_SESSIONS_HOME/repo.git" remote set-url origin "file://$SB/nonexistent.git"
line 60 >> "$P/$S1.jsonl"
$CS sync --wait >/dev/null 2>&1
check "commit kept locally while offline" sh -c "git --git-dir='$CLOUD_SESSIONS_HOME/repo.git' rev-list --count m/$(mid) --not refs/cs/pushed | grep -qv '^0$'"
git --git-dir="$CLOUD_SESSIONS_HOME/repo.git" remote set-url origin "file://$SB/data.git"
$CS sync --wait >/dev/null 2>&1
check "pushed after reconnect" sh -c "[ \$(git --git-dir='$CLOUD_SESSIONS_HOME/repo.git' rev-list --count m/$(mid) --not refs/cs/pushed) = 0 ]"

echo "T1 restore on machine 2 (different home)"
machine 2
mkdir -p "$CLOUD_SESSIONS_USER_HOME/Desktop/iot"
echo '{"model":"sonnet"}' > "$CLAUDE_CONFIG_DIR/settings.json"
$CS setup "${SETUP_ARGS[@]}" > "$SB/setup2.out" 2>&1
check "machine 2 sees existing backup" grep -q 'existing backup' "$SB/setup2.out"
check "same data key" cmp "$SB/m1/cs/dk" "$SB/m2/cs/dk"
$CS restore --apply > "$SB/restore2.out" 2>&1
R=$(ls -d "$CLAUDE_CONFIG_DIR"/projects/*iot 2>/dev/null | head -1)
check "restored into remapped project folder" test -f "$R/$S1.jsonl"
check "transcript byte-identical" cmp "$SB/m1/claude/projects/c--Users-dell-Desktop-iot/$S1.jsonl" "$R/$S1.jsonl"
check "subagent byte-identical" cmp "$SB/m1/claude/projects/c--Users-dell-Desktop-iot/$S1/subagents/agent-a.jsonl" "$R/$S1/subagents/agent-a.jsonl"
check "deleted-on-m1 session restored" test -f "$R/$S2.jsonl"
check "memory restored" test -f "$R/memory/MEMORY.md"
check "local settings kept, old saved aside" sh -c "grep -q sonnet '$CLAUDE_CONFIG_DIR/settings.json' && grep -q opus '$CLAUDE_CONFIG_DIR/settings.json.restored'"
check "agents restored" test -f "$CLAUDE_CONFIG_DIR/agents/helper.md"
t1=$(git --git-dir="$SB/data.git" rev-parse "m/$(mid)^{tree}" 2>/dev/null)
check "machine 2 branch pushed" test -n "$t1"
stop_workers

echo "T9 wrong key cannot decrypt"
cp "$CLOUD_SESSIONS_HOME/dk" "$SB/dk.bak"
openssl rand -hex 32 | tr -d '\r' > "$CLOUD_SESSIONS_HOME/dk"
if $CS verify >/dev/null 2>&1; then bad "wrong key rejected"; else ok "wrong key rejected"; fi
cp "$SB/dk.bak" "$CLOUD_SESSIONS_HOME/dk"

echo "T10 crash mid-sync is recoverable"
machine 1
line 70 >> "$P/$S1.jsonl"
( $CS sync --wait >/dev/null 2>&1 & echo $! > "$SB/pid"; wait ) & sleep 1; kill -9 "$(cat "$SB/pid")" 2>/dev/null; wait 2>/dev/null
rm -rf "$CLOUD_SESSIONS_HOME/lock"
$CS sync --wait >/dev/null 2>&1
check "verify after crash" $CS verify

stop_workers
echo
echo "passed: $PASS  failed: $FAIL"
[ $FAIL -eq 0 ]
