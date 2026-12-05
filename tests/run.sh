#!/usr/bin/env bash
# End-to-end tests. Everything runs in a sandbox under ./.tmp/tests with
# file:// remotes. Nothing outside the project folder is touched: even the
# session cwd values point into the sandbox.
#   bash tests/run.sh

set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CS="bash $ROOT/bin/cloud-sessions"
SB=$ROOT/.tmp/tests
PASS=0; FAIL=0
export CLOUD_SESSIONS_NO_SCHEDULE=1   # never create a real OS timer from the tests

ok()   { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }
check() { local name=$1; shift; if "$@" >/dev/null 2>&1; then ok "$name"; else bad "$name"; fi; }
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

machine() {  # machine <n>: switch env to sandbox machine n
  export CLOUD_SESSIONS_HOME=$SB/m$1/cs CLAUDE_CONFIG_DIR=$SB/m$1/claude CLOUD_SESSIONS_USER_HOME=$SB/m$1/home
  mkdir -p "$CLAUDE_CONFIG_DIR" "$CLOUD_SESSIONS_USER_HOME"
}
mid() { sed -n 's/^mid=//p' "$CLOUD_SESSIONS_HOME/config"; }
remote_tree() { git --git-dir="$SB/data.git" ls-tree -r --name-only "m/$(mid)"; }
in_tree() { remote_tree | grep -q "$1"; }
stop_workers() { local f; for f in "$SB"/m*/cs/lock/pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null; done; return 0; }
gitq() { git -c user.name=t -c user.email=t@t -c init.defaultBranch=main "$@"; }

stop_workers; sleep 1
rm -rf "$SB"; mkdir -p "$SB"
git init -q --bare "$SB/data.git"; git init -q --bare "$SB/vault.git"
SETUP_ARGS=(--no-gh --yes --remote "file://$SB/data.git" --vault-remote "file://$SB/vault.git")

# The project folder of machine 1, with a few git repos in it.
WS1=$SB/m1/home/Desktop/myapp
mkdir -p "$WS1" "$SB/remotes"
for r in app lib; do
  gitq init -q --bare "$SB/remotes/$r.git"
  gitq init -q "$WS1/$r"; echo "$r" > "$WS1/$r/README"; gitq -C "$WS1/$r" add -A; gitq -C "$WS1/$r" commit -qm init
  gitq -C "$WS1/$r" remote add origin "file://$SB/remotes/$r.git"; gitq -C "$WS1/$r" push -q -u origin HEAD:main 2>/dev/null
done
gitq -C "$WS1/app" checkout -q -b feature; echo f >> "$WS1/app/README"; gitq -C "$WS1/app" commit -qam f; gitq -C "$WS1/app" push -q -u origin feature 2>/dev/null
echo local >> "$WS1/lib/README"; gitq -C "$WS1/lib" commit -qam local     # never pushed
gitq init -q "$WS1/scratch"                                                # no remote
CWD_JSON=$(native "$WS1" | sed 's/\\/\\\\\\\\/g')
line() { printf '{"type":"user","cwd":"%s","timestamp":"2026-11-%02dT10:00:00.000Z","n":%d,"pad":"%s"}\n' "$CWD_JSON" "$1" "$1" "$(head -c 300 /dev/zero | tr '\0' x)"; }

echo "T1 first backup on machine 1"
machine 1
P=$CLAUDE_CONFIG_DIR/projects/c--Users-you-Desktop-myapp
S1=11111111-1111-1111-1111-111111111111
mkdir -p "$P/$S1/subagents" "$P/memory" "$CLAUDE_CONFIG_DIR/sessions" "$CLAUDE_CONFIG_DIR/ide" "$CLAUDE_CONFIG_DIR/file-history/$S1" "$CLAUDE_CONFIG_DIR/agents"
for i in 1 2 3; do line $i; done > "$P/$S1.jsonl"
printf '{"a":1}\n' > "$P/$S1/subagents/agent-a.jsonl"
echo '{"agentType":"x"}' > "$P/$S1/subagents/agent-a.meta.json"
echo '# memory' > "$P/memory/MEMORY.md"
echo '{"model":"opus"}' > "$CLAUDE_CONFIG_DIR/settings.json"
echo 'agent' > "$CLAUDE_CONFIG_DIR/agents/helper.md"
echo 'spaced' > "$CLAUDE_CONFIG_DIR/agents/my agent.md"
mkdir -p "$CLAUDE_CONFIG_DIR/skills/myskill"; echo 'skill' > "$CLAUDE_CONFIG_DIR/skills/myskill/SKILL.md"
gitq init -q "$CLAUDE_CONFIG_DIR/skills/myskill"                            # nested .git (review blocker #1)
# never-sync plants
echo SECRET > "$CLAUDE_CONFIG_DIR/.credentials.json"; echo k > "$CLAUDE_CONFIG_DIR/sessions/9.abc.key"
echo '{"authToken":"x"}' > "$CLAUDE_CONFIG_DIR/ide/1.lock"; echo x > "$CLAUDE_CONFIG_DIR/settings.local.json"
echo x > "$CLAUDE_CONFIG_DIR/file-history/$S1/abc@v1"; echo 'K=1' > "$P/$S1/.env"
$CS setup "${SETUP_ARGS[@]}" > "$SB/setup1.out" 2>&1
check "setup succeeds" grep -q 'all pushed' "$SB/setup1.out"
check "transcript stream in repo" in_tree "^s/$S1/t/000000000000-"
check "head and tail anchors in repo" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^s/$S1/t/a' && git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^s/$S1/t/z'"
check "key check value in repo" in_tree '^K/'
check "subagent log in repo" in_tree "s/$S1/d/subagents/agent-a.jsonl/"
check "memory, settings, agents in repo" sh -c "git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^p/.*/memory/MEMORY.md/' && git --git-dir='$SB/data.git' ls-tree -r --name-only m/$(mid) | grep -q '^h/settings.json/'"
check "file with a space in its name backed up" in_tree '^h/agents/my agent.md/='
check "skill inside a nested git repo backed up" in_tree '^h/skills/myskill/SKILL.md/='
if in_tree '\.git/'; then bad "nested .git contents excluded"; else ok "nested .git contents excluded"; fi
check "workspace manifest in repo" in_tree '^p/c--Users-you-Desktop-myapp/ws/'

echo "T3 never-sync"
if remote_tree | grep -Eq 'credentials|\.key|/ide/|settings\.local|file-history|\.env'; then bad "secret paths excluded"; else ok "secret paths excluded"; fi

echo "T7 ciphertext only"
leak=0
for s in $(git --git-dir="$SB/data.git" ls-tree -r "m/$(mid)" | awk '{print $3}'); do
  git --git-dir="$SB/data.git" cat-file -p "$s" | grep -aq -e '"type"' -e 'memory' -e 'opus' -e 'remotes' && leak=1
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

echo "T8 rewritten file (truncated) is kept, never deleted"
head -n 2 "$P/$S1.jsonl" > "$P/x" && mv "$P/x" "$P/$S1.jsonl"
line 99 >> "$P/$S1.jsonl"
$CS sync --wait >/dev/null 2>&1
check "old version moved to .g1" in_tree "^s/$S1/t.g1/"
check "new version verifies" $CS verify

echo "T8 same-size edit before the synced end is detected (tail anchor)"
sz=$(wc -c < "$P/$S1.jsonl")
sed '$ s/"n":99/"n":98/' "$P/$S1.jsonl" > "$P/x" && mv "$P/x" "$P/$S1.jsonl"
line 100 >> "$P/$S1.jsonl"
$CS sync --wait >/dev/null 2>&1
check "edited version moved to .g2" in_tree "^s/$S1/t.g2/"
check "verify after in-place edit" $CS verify

echo "T8 local delete does not delete backup"
S2=22222222-2222-2222-2222-222222222222
line 1 > "$P/$S2.jsonl"; $CS sync --wait >/dev/null 2>&1
rm "$P/$S2.jsonl"; : > "$CLOUD_SESSIONS_HOME/reconcile"; $CS sync --wait >/dev/null 2>&1
check "deleted session still in backup" in_tree "^s/$S2/t/"

echo "T11 SessionStart records the launch folder"
printf '{"session_id":"x","transcript_path":"%s","cwd":"%s","hook_event_name":"SessionStart"}' \
  "$(native "$P/$S1.jsonl" | sed 's/\\/\\\\/g')" "$(native "$WS1" | sed 's/\\/\\\\/g')" | $CS hook start > "$SB/hook.out"
check "origin recorded" grep -qF "$(native "$WS1")" "$CLOUD_SESSIONS_HOME/origins/c--Users-you-Desktop-myapp"
check "hook output is empty or valid JSON" sh -c "[ ! -s '$SB/hook.out' ] || grep -q '^{\"systemMessage\":' '$SB/hook.out'"
stop_workers; sleep 1; rm -rf "$CLOUD_SESSIONS_HOME/lock"

echo "T4 concurrent hooks -> one worker"
line 50 >> "$P/$S1.jsonl"
before=$(grep -c 'worker start' "$CLOUD_SESSIONS_HOME/log" 2>/dev/null); before=${before:-0}
for i in $(seq 20); do $CS hook turn & done; wait
for _ in $(seq 30); do sleep 1; [ -d "$CLOUD_SESSIONS_HOME/lock" ] && break; done
sleep 3
cnt=$(( $(grep -c 'worker start' "$CLOUD_SESSIONS_HOME/log") - before ))
[ "$cnt" -eq 1 ] && ok "exactly one worker started by 20 hooks" || bad "exactly one worker started by 20 hooks ($cnt)"

echo "T12 sync --wait while a worker holds the lock"
line 51 >> "$P/$S1.jsonl"
t0=$SECONDS
if $CS sync --wait >/dev/null 2>&1; then ok "sync --wait succeeds ($((SECONDS - t0)) s)"; else bad "sync --wait succeeds"; fi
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

echo "T13 wrong local key never writes"
cp "$CLOUD_SESSIONS_HOME/dk" "$SB/dk1"
openssl rand -hex 32 | tr -d '\r' > "$CLOUD_SESSIONS_HOME/dk"
line 61 >> "$P/$S1.jsonl"
if $CS sync --wait >/dev/null 2>&1; then bad "sync refuses a mismatched key"; else ok "sync refuses a mismatched key"; fi
cp "$SB/dk1" "$CLOUD_SESSIONS_HOME/dk"
check "sync works again with the right key" $CS sync --wait

echo "T14 setup never replaces a key"
mv "$SB/vault.git" "$SB/vault.bak"; git init -q --bare "$SB/vault.git"
$CS setup "${SETUP_ARGS[@]}" > "$SB/setup1b.out" 2>&1
check "empty vault is refilled with the existing key" cmp "$SB/dk1" "$CLOUD_SESSIONS_HOME/dk"
rm -rf "$SB/vault.git"; mv "$SB/vault.bak" "$SB/vault.git"

echo "T1 restore on machine 2 (different home, clone workspace)"
machine 2
echo '{"model":"sonnet"}' > "$CLAUDE_CONFIG_DIR/settings.json"
$CS setup "${SETUP_ARGS[@]}" > "$SB/setup2.out" 2>&1
check "machine 2 sees existing backup" grep -q 'existing backup' "$SB/setup2.out"
check "same data key" cmp "$SB/m1/cs/dk" "$SB/m2/cs/dk"
$CS restore --plan > "$SB/plan2.out" 2>&1
check "plan lists workspace repos" sh -c "grep -q 'repo app (feature)' '$SB/plan2.out' && grep -q 'unpushed' '$SB/plan2.out'"
WS2=$SB/m2/home/work/myapp
$CS restore --apply --clone --map "c--Users-you-Desktop-myapp=$WS2" > "$SB/restore2.out" 2>&1
ENC2=$($CS __encode "$(native "$WS2")")
R=$CLAUDE_CONFIG_DIR/projects/$ENC2
check "restored into remapped project folder" test -f "$R/$S1.jsonl"
check "transcript byte-identical" cmp "$SB/m1/claude/projects/c--Users-you-Desktop-myapp/$S1.jsonl" "$R/$S1.jsonl"
check "subagent byte-identical" cmp "$SB/m1/claude/projects/c--Users-you-Desktop-myapp/$S1/subagents/agent-a.jsonl" "$R/$S1/subagents/agent-a.jsonl"
check "deleted-on-m1 session restored" test -f "$R/$S2.jsonl"
check "memory restored" test -f "$R/memory/MEMORY.md"
check "local settings kept, old saved aside" sh -c "grep -q sonnet '$CLAUDE_CONFIG_DIR/settings.json' && grep -q opus '$CLAUDE_CONFIG_DIR/settings.json.restored'"
check "agents restored, including name with space" sh -c "test -f '$CLAUDE_CONFIG_DIR/agents/helper.md' && test -f '$CLAUDE_CONFIG_DIR/agents/my agent.md'"
check "repo app cloned on its branch" sh -c "[ \"\$(git -C '$WS2/app' symbolic-ref --short HEAD)\" = feature ]"
check "repo lib cloned" test -d "$WS2/lib/.git"
check "repo without remote not cloned" test ! -e "$WS2/scratch/.git"
check "unpushed commit reported" grep -q 'never pushed' "$SB/restore2.out"
t1=$(git --git-dir="$SB/data.git" rev-parse "m/$(mid)^{tree}" 2>/dev/null)
check "machine 2 branch pushed" test -n "$t1"
stop_workers

echo "T9 wrong key cannot decrypt"
cp "$CLOUD_SESSIONS_HOME/dk" "$SB/dk.bak"
openssl rand -hex 32 | tr -d '\r' > "$CLOUD_SESSIONS_HOME/dk"
if $CS verify >/dev/null 2>&1; then bad "wrong key rejected"; else ok "wrong key rejected"; fi
cp "$SB/dk.bak" "$CLOUD_SESSIONS_HOME/dk"

echo "T15 Windows-style CLAUDE_CONFIG_DIR"
if command -v cygpath >/dev/null 2>&1; then
  machine 3
  mkdir -p "$CLAUDE_CONFIG_DIR/projects/c--w-x"; line 1 > "$CLAUDE_CONFIG_DIR/projects/c--w-x/33333333-3333-3333-3333-333333333333.jsonl"
  git init -q --bare "$SB/data3.git"; git init -q --bare "$SB/vault3.git"
  CLAUDE_CONFIG_DIR=$(cygpath -w "$CLAUDE_CONFIG_DIR") $CS setup --no-gh --yes --remote "file://$SB/data3.git" --vault-remote "file://$SB/vault3.git" > "$SB/setup3.out" 2>&1
  check "native-path root backs up sessions" sh -c "git --git-dir='$SB/data3.git' ls-tree -r --name-only m/\$(sed -n 's/^mid=//p' '$SB/m3/cs/config') | grep -q '^s/33333333'"
  stop_workers
else
  ok "native-path root (not Windows, skipped)"
fi

echo "T16 project folder name encoding"
[ "$($CS __encode 'c:\Users\you\Desktop\myapp')" = c--Users-you-Desktop-myapp ] && ok "windows path" || bad "windows path"
[ "$($CS __encode '/Users/you/code/my app')" = -Users-you-code-my-app ] && ok "mac path with space" || bad "mac path with space"
[ "$($CS __encode "/home/r/caf$(printf '\303\251')/x$(printf '\360\237\230\200')")" = -home-r-caf--x-- ] && ok "non-ASCII (UTF-16 units)" || bad "non-ASCII (UTF-16 units)"

echo "T10 crash mid-sync is recoverable"
machine 1
line 70 >> "$P/$S1.jsonl"
( $CS sync --wait >/dev/null 2>&1 & echo $! > "$SB/pid"; wait ) & sleep 1; kill -9 "$(cat "$SB/pid")" 2>/dev/null; wait 2>/dev/null
rm -rf "$CLOUD_SESSIONS_HOME/lock"
$CS sync --wait >/dev/null 2>&1
check "verify after crash" $CS verify

echo "T17 timer tick backs up without any hook"
machine 1
stop_workers; sleep 1; rm -rf "$CLOUD_SESSIONS_HOME/lock"
B=$(git --git-dir="$SB/data.git" rev-parse "m/$(mid)")
line 80 >> "$P/$S1.jsonl"
$CS tick >/dev/null 2>&1
[ "$(git --git-dir="$SB/data.git" rev-parse "m/$(mid)")" != "$B" ] && ok "tick pushed the new turn" || bad "tick pushed the new turn"
check "verify after tick" $CS verify
t0=$(date +%s); $CS tick >/dev/null 2>&1; t1=$(date +%s)
[ $((t1 - t0)) -le 3 ] && ok "tick with no changes is a quick no-op" || bad "tick with no changes is a quick no-op ($((t1 - t0)) s)"

echo "T18 files whose full path is over 260 characters"
machine 1
LP=$CLAUDE_CONFIG_DIR/projects/C--$(printf 'x%.0s' $(seq 1 200))
S5=55555555-5555-5555-5555-555555555555
mkdir -p "$LP/$S5/subagents"; line 1 > "$LP/$S5.jsonl"
printf '{"title":"long"}\n' > "$LP/$S5/custom-title.json"; printf '{"m":1}\n' > "$LP/$S5/subagents/agent-a.meta.json"
$CS sync --wait >/dev/null 2>&1
check "long-path session side file backed up" in_tree "^s/$S5/d/custom-title.json/="
check "long-path subagent meta backed up" in_tree "^s/$S5/d/subagents/agent-a.meta.json/="

echo "T19 recovery code restores access when the vault is lost"
machine 4
git init -q --bare "$SB/vault4.git"
$CS setup --no-gh --yes --remote "file://$SB/data.git" --vault-remote "file://$SB/vault4.git" --key-file "$SB/m1/cs/dk" > "$SB/setup4.out" 2>&1
check "setup accepts the recovery code" grep -q 'existing backup' "$SB/setup4.out"
check "empty vault refilled with it" sh -c "git --git-dir='$SB/vault4.git' show main:data-key | cmp -s - '$SB/m1/cs/dk'"
$CS restore --apply > "$SB/restore4.out" 2>&1
check "restore works with the recovery code" grep -q '^Restored' "$SB/restore4.out"
printf 'not-a-key\n' > "$SB/badkey"; rm -rf "$SB/m5"; machine 5
$CS setup --no-gh --yes --remote "file://$SB/data.git" --vault-remote "file://$SB/vault4.git" --key-file "$SB/badkey" > "$SB/setup5.out" 2>&1
check "garbage recovery code rejected" grep -q 'does not hold a recovery code' "$SB/setup5.out"
stop_workers

echo "T21 a wrong recovery code is rejected and nothing is stored"
rm -rf "$SB/m6"; machine 6
git init -q --bare "$SB/vault6.git"
openssl rand -hex 32 | tr -d '\r' > "$SB/wrongkey"
$CS setup --no-gh --yes --remote "file://$SB/data.git" --vault-remote "file://$SB/vault6.git" --key-file "$SB/wrongkey" > "$SB/setup6.out" 2>&1
check "wrong recovery code rejected" grep -q 'does not match the backup' "$SB/setup6.out"
check "vault left empty" sh -c "! git --git-dir='$SB/vault6.git' rev-parse -q --verify main"
check "wrong key not kept" sh -c "[ ! -e '$CLOUD_SESSIONS_HOME/dk' ]"
{ echo "Recovery code (the data key). Keep it in a password manager, NOT in a chat:"; cat "$SB/m1/cs/dk"; } > "$SB/savedcode"
rm -rf "$SB/m6"; machine 6
$CS setup --no-gh --yes --remote "file://$SB/data.git" --vault-remote "file://$SB/vault6.git" --key-file "$SB/savedcode" > "$SB/setup6b.out" 2>&1
check "saved recovery-code output accepted as is" grep -q 'existing backup' "$SB/setup6b.out"
stop_workers

echo "T22 credentials in workspace repo URLs are never recorded"
machine 1
gitq init -q "$WS1/tokrepo" && git -C "$WS1/tokrepo" remote add origin "https://someone:tok123secret@example.com/x.git"
: > "$CLOUD_SESSIONS_HOME/ws-dirty"
$CS sync --wait >/dev/null 2>&1
check "remote recorded without the token" grep -q 'origin=https://example.com/x.git' "$CLOUD_SESSIONS_HOME/ws/c--Users-you-Desktop-myapp.txt"
check "token not in manifest" sh -c "! grep -rq tok123secret '$CLOUD_SESSIONS_HOME/ws'"
rm -rf "$WS1/tokrepo"

echo "T20 an older plugin copy never replaces a newer worker"
machine 1
# no "sed -i": BSD (macOS) and GNU sed disagree on its syntax
sed 's/^CS_VERSION=.*/CS_VERSION=99.0.0/' "$CLOUD_SESSIONS_HOME/bin/cloud-sessions" > "$CLOUD_SESSIONS_HOME/bin/cloud-sessions.t20" \
  && cat "$CLOUD_SESSIONS_HOME/bin/cloud-sessions.t20" > "$CLOUD_SESSIONS_HOME/bin/cloud-sessions"; rm -f "$CLOUD_SESSIONS_HOME/bin/cloud-sessions.t20"
$CS resume >/dev/null 2>&1
check "newer worker kept" grep -q '^CS_VERSION=99.0.0' "$CLOUD_SESSIONS_HOME/bin/cloud-sessions"
stop_workers; rm -f "$CLOUD_SESSIONS_HOME/bin/cloud-sessions"

stop_workers
echo
echo "passed: $PASS  failed: $FAIL"
[ $FAIL -eq 0 ]
