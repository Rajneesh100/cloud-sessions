#!/usr/bin/env bash
# Recovery drill: restore your REAL backup from GitHub onto a pretend new
# machine under ./.tmp/drill, then compare every restored file with your live
# ~/.claude. Step 1 is a normal backup (a push to your data repo, like any
# sync). After that GitHub, ~/.claude and ~/.cloud-sessions are only read: the
# pretend machine pushes to a local copy of the backup repo.
#   bash tests/drill.sh            # sessions, memory, settings
#   bash tests/drill.sh --clone    # ...and git-clone the workspace repos too
# The sandbox holds plain copies of your chats; delete it with: rm -rf .tmp/drill
# Needs bash 4+ (macOS: brew install bash).

set -u
[ "${BASH_VERSINFO[0]}" -ge 4 ] || { echo "drill: needs bash 4 or newer (macOS: brew install bash, then run it with that bash)" >&2; exit 1; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CS="bash $ROOT/bin/cloud-sessions"
D=$ROOT/.tmp/drill
REAL=${CLOUD_SESSIONS_HOME:-$HOME/.cloud-sessions}
CLONE=; [ "${1:-}" = --clone ] && CLONE=--clone
die() { printf 'drill: %s\n' "$*" >&2; exit 1; }
cfg() { sed -n "s/^$1=//p" "$REAL/config"; }
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
gh_git() { git -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }

[ -f "$REAL/config" ] || die "cloud-sessions is not set up on this machine"
REPO=$(cfg repo) VAULT=$(cfg vault) R=$(cfg root)
[ -n "$REPO" ] && [ -n "$VAULT" ] || die "no GitHub repos in $REAL/config"

echo "1/5 Backing up the latest changes"
$CS sync --wait | tail -1 || die "sync failed"

echo "2/5 Downloading $REPO and $VAULT from GitHub"
rm -rf "$D"; mkdir -p "$D/remote" "$D/home"
gh_git clone -q --mirror "https://github.com/$REPO.git" "$D/remote/data.git" || die "could not download $REPO"
gh_git clone -q --mirror "https://github.com/$VAULT.git" "$D/remote/vault.git" || die "could not download $VAULT"

echo "3/5 Setting up a pretend new machine in $D"
export CLOUD_SESSIONS_HOME=$D/cs CLAUDE_CONFIG_DIR=$D/claude CLOUD_SESSIONS_USER_HOME=$D/home CLOUD_SESSIONS_NO_SCHEDULE=1
mkdir -p "$CLAUDE_CONFIG_DIR"
$CS setup --no-gh --yes --remote "file://$D/remote/data.git" --vault-remote "file://$D/remote/vault.git" > "$D/setup.txt" 2>&1 ||
  die "setup failed: $(tail -3 "$D/setup.txt")"

echo "4/5 Restoring ${CLONE:+(with repo clones) }"
$CS restore --plan > "$D/plan.txt" 2>&1 || die "restore --plan failed: $(tail -3 "$D/plan.txt")"
$CS restore --apply $CLONE > "$D/restore.txt" 2>&1 || die "restore failed: $(tail -3 "$D/restore.txt")"
grep -E '^(Restored|Repos:)' "$D/restore.txt" | sed 's/^/    /'

echo "5/5 Comparing every restored file with your live files"
# restored project folder name -> original one, from the plan rows
#   "  [rule] OLD  ->  NEW   (N sessions; key KEY)"
declare -A ORIG NEWDIR
while IFS=$'\t' read -r key new; do
  ORIG[$($CS __encode "$(native "$new")")]=$key; NEWDIR[$key]=$new
done < <(sed -n 's/^  \[[a-z]*\] .*  ->  \(.*\)   ([0-9]* sessions; key \(.*\))$/\2\t\1/p' "$D/plan.txt")
S=$D/claude; same=0 grow=0 bad=0 miss=0 dated=0 logs=0; : > "$D/report.txt"
while IFS= read -r -d '' f; do
  rel=${f#$S/}; real=$R/$rel
  if [[ $rel == projects/* ]]; then e=${rel#projects/}; e=${e%%/*}; real=$R/projects/${ORIG[$e]:-?}/${rel#projects/$e/}; fi
  if cmp -s "$f" "$real"; then same=$((same + 1))
  elif [ -f "$real" ] && n=$(wc -c < "$f") && [ "$n" -gt 0 ] && cmp -s -n "$n" "$f" "$real"; then
    grow=$((grow + 1)); echo "STILL GROWING (restored part identical) $rel" >> "$D/report.txt"
  else bad=$((bad + 1)); echo "DIFFERENT $rel" >> "$D/report.txt"; fi
  if [[ $rel == projects/*.jsonl ]]; then logs=$((logs + 1))
    [ "$(date -r "$f" +%Y%m%d)" = "$(date -r "$real" +%Y%m%d)" ] && dated=$((dated + 1)); fi
done < <(find "$S" -type f ! -name '*.restored' -print0)
for key in "${ORIG[@]}"; do
  [ -d "$R/projects/$key" ] || continue
  e=$($CS __encode "$(native "${NEWDIR[$key]}")")
  while IFS= read -r -d '' f; do
    rel=${f#$R/projects/$key/}
    [ -f "$S/projects/$e/$rel" ] || { miss=$((miss + 1)); echo "MISSING projects/$key/$rel" >> "$D/report.txt"; }
  done < <(find "$R/projects/$key" -type f -print0)
done
# workspace repos: each clone must be on the recorded branch and contain the
# recorded commit (the branch may have moved on since)
reps=0 repok=0
if [ -n "$CLONE" ]; then
  for ws in "$REAL"/ws/*.txt; do
    key=$(basename "$ws" .txt); [ -n "${NEWDIR[$key]:-}" ] || continue
    while IFS=$'\t' read -r tag rel br sha unp dirty remotes; do
      [ "$tag" = repo ] && [ -n "$remotes" ] || continue
      reps=$((reps + 1)); dir=${NEWDIR[$key]}; [ "$rel" = . ] || dir=$dir/$rel
      cur=$(git -C "$dir" symbolic-ref -q --short HEAD 2>/dev/null)
      if [ "$cur" = "$br" ] && git -C "$dir" merge-base --is-ancestor "$sha" HEAD 2>/dev/null; then repok=$((repok + 1))
      else echo "REPO $key/$rel: clone on '${cur:-missing}', old machine on '$br' at ${sha:0:12} (unpushed commits: $unp)" >> "$D/report.txt"; fi
    done < "$ws"
  done
fi

echo
echo "  identical:            $same files"
echo "  still growing:        $grow (live chats written after the backup; the restored part is identical)"
echo "  different:            $bad"
echo "  missing:              $miss"
echo "  original dates kept:  $dated of $logs transcripts"
[ -n "$CLONE" ] && echo "  repos cloned:         $repok of $reps"
[ -s "$D/report.txt" ] && { echo; sed 's/^/  /' "$D/report.txt"; }
echo
echo "Sandbox kept for you to look at: $D   (delete with: rm -rf \"$D\")"
if [ $bad -eq 0 ] && [ $miss -eq 0 ] && { [ -z "$CLONE" ] || [ $repok -eq $reps ]; }; then
  echo "DRILL PASSED"; exit 0
fi
echo "DRILL FAILED"; exit 1
