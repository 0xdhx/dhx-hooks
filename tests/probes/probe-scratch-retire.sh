#!/bin/bash
# Probe: scripts/scratch-retire/{manifest,move}.py — retire finished scratch trees from ~/.cache/dhx by
# rename plus a link at the old path, from a manifest approved by its sha256 (2026-11-21, SessionStart
# latency brief, operator ruling F4 "Archive now, delete by list").
#
# Contract, all on a mktemp fixture (cache root, retired root, one git repo of citing files):
#   1. manifest counts each tree as `find <tree> | wc -l` does, and classifies citations: a record-only
#      citation -> provenance, a live document -> unresolved, code -> required, an override -> its need
#      (with reason), a missing path -> absent; citations from this arc's own files are dropped
#   2. an override row without a reason is refused
#   3. plan changes nothing
#   4. apply with a wrong --approve is refused (rc 2) and moves nothing
#   5. apply moves trees in order, links the old paths, and STOPS (rc 3) at a tree changed since the
#      manifest, leaving that tree and every later one in place
#   6. a cited file opens through its old path after the move
#   7. restore puts a moved tree back as a directory; moves.jsonl records move and restore
#   8. a tree some process has as its cwd is refused (in use)
#   9. a clean full run: apply rc 0, verify rc 0, and the cache count no longer includes the trees
#  10. deletion-list: a tree cited only by records is delete-whole; a tree with a replay, required or
#      unresolved path keeps that path and lists only the uncited remainder; nothing is deleted
#  11. delete.py: a wrong --approve is refused with nothing written; apply writes an archive that lists
#      exactly the expected entries, then deletes only the listed paths (kept paths and the directories
#      above them stay), and removes a deleted tree's now-dangling cache link
#  12. a read-only directory inside a listed tree does not stop the delete; finish deletes only what the
#      recorded archive lists, keeping a file added after the archive, and matches a name carrying a
#      control character (0x1E) exactly
#
# Run: bash tests/probes/probe-scratch-retire.sh
# SAFE_FOR_LIVE: yes   (mktemp fixture only; never reads or moves the live cache)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
D="$REPO/scripts/scratch-retire"
PASS=0; FAIL=0
check() { if [[ "$2" == 1 ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi; }
check_if() { local n="$1"; shift; if "$@"; then check "$n" 1; else check "$n" 0; fi; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
SLEEPER=
trap '[[ -n "$SLEEPER" ]] && kill "$SLEEPER" 2>/dev/null; chmod -R u+rwx "${T:?}" 2>/dev/null; rm -rf "${T:?}"' EXIT
C="$T/cache"; R="$T/retired/2026-11-21"; P="$T/repos"
mkdir -p "$C/alpha/sub" "$C/beta" "$C/gamma" "$C/delta" "$P/r1/reports" "$P/r1/.planning/backlog" "$P/r1/scripts" "$T/mem"
echo a > "$C/alpha/cited.txt"; echo b > "$C/alpha/sub/x"; echo c > "$C/beta/data.jsonl"; echo d > "$C/gamma/g"
echo keep > "$C/unlisted"; echo z > "$C/delta/z"
git -C "$P/r1" init -q
echo 'see ~/.cache/dhx/alpha/cited.txt for the run' > "$P/r1/reports/r.md"
echo 'corpus at ~/.cache/dhx/alpha/sub' >> "$P/r1/reports/r.md"
echo 'ran in ~/.cache/dhx/delta' > "$P/r1/reports/d.md"
echo 'data: /home/x/.cache/dhx/beta/data.jsonl' > "$P/r1/.planning/backlog/open.md"
echo 'open("$HOME/.cache/dhx/gamma/g")' > "$P/r1/scripts/use.py"
echo 'old path ~/.cache/dhx/alpha/gone.txt' > "$P/r1/reports/gone.md"
echo 'self ~/.cache/dhx/beta/data.jsonl' > "$P/r1/docs-self.md"
mkdir -p "$P/r1/scripts/scratch-retire"; echo 'x ~/.cache/dhx/gamma/s' > "$P/r1/scripts/scratch-retire/n.txt"; echo s > "$C/gamma/s"
printf 'alpha\nbeta\ngamma\ndelta\n' > "$T/trees.txt"
printf '%s\treplay\tfixture corpus\n' "$C/alpha/sub" > "$T/ov.tsv"

mf() { python3 -I "$D/manifest.py" --trees "$T/trees.txt" --overrides "$T/ov.tsv" --cache "$C" --retired "$R" \
         --repos "$P" --memory "$T/mem" --out "$T/m" | sed -n 's/^MANIFEST_SHA256=//p'; }
mv_() { python3 -I "$D/move.py" "$@" --manifest "$T/m/manifest.json"; }
need() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print([c["need"] for c in d["cited"] if c["path"]==sys.argv[2]][0])' "$T/m/manifest.json" "$1"; }
entries() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print([t["entries"] for t in d["trees"] if t["name"]==sys.argv[2]][0])' "$T/m/manifest.json" "$1"; }

# 1. manifest
SHA=$(mf)
check_if "1. manifest prints a sha256" [ "${#SHA}" = 64 ]
check_if "1. alpha entries match find ($(entries alpha))" [ "$(entries alpha)" = "$(find "$C/alpha" | wc -l)" ]
check_if "1. record-only citation -> provenance" [ "$(need "$C/alpha/cited.txt")" = provenance ]
check_if "1. open brief citation -> unresolved" [ "$(need "$C/beta/data.jsonl")" = unresolved ]
check_if "1. code citation -> required" [ "$(need "$C/gamma/g")" = required ]
check_if "1. override -> replay" [ "$(need "$C/alpha/sub")" = replay ]
check_if "1. a path only this arc's own files cite is not a cited path" [ -z "$(need "$C/gamma/s" 2>/dev/null)" ]
check_if "1. missing cited path -> absent" [ "$(need "$C/alpha/gone.txt")" = absent ]

# 2. override without reason
printf '%s\treplay\t\n' "$C/alpha/sub" > "$T/bad.tsv"
python3 -I "$D/manifest.py" --trees "$T/trees.txt" --overrides "$T/bad.tsv" --cache "$C" --retired "$R" --repos "$P" --memory "$T/mem" --out "$T/mbad" >/dev/null 2>&1; rc=$?
check_if "2. override row without a reason is refused (rc=$rc)" [ "$rc" != 0 ]

# 3. plan changes nothing
mv_ plan >/dev/null
check_if "3. plan leaves every tree a directory" [ -d "$C/alpha" -a ! -L "$C/alpha" -a ! -e "$R" ]

# 4. wrong approval
mv_ apply --approve 0000 >/dev/null; rc=$?
check_if "4. wrong --approve: rc 2 ($rc), nothing moved" [ "$rc" = 2 -a ! -L "$C/alpha" ]

# 5. changed tree stops the run
echo new > "$C/beta/late"
mv_ apply --approve "$SHA" > "$T/out5"; rc=$?
check_if "5. stops with rc 3 ($rc)" [ "$rc" = 3 ]
check_if "5. alpha moved and linked" [ -L "$C/alpha" -a -d "$R/alpha" ]
check_if "5. beta (changed) and gamma (later) untouched" [ -d "$C/beta" -a ! -L "$C/beta" -a -d "$C/gamma" -a ! -L "$C/gamma" ]
check_if "5. the stop names the change" grep -q 'STOP  beta: tree changed' "$T/out5"

# 6. cited file opens through the old path
check_if "6. cited file reads through the link" [ "$(cat "$C/alpha/cited.txt" 2>/dev/null)" = a ]

# 7. restore
mv_ restore alpha >/dev/null; rc=$?
check_if "7. restore: alpha is a directory again (rc=$rc)" [ "$rc" = 0 -a -d "$C/alpha" -a ! -L "$C/alpha" -a ! -e "$R/alpha" ]
check_if "7. moves.jsonl records move then restore" [ "$(jq -r .op "$R/moves.jsonl" | tr '\n' ,)" = move,restore, ]

# 8. a tree in use
rm -f "$C/beta/late"; SHA=$(mf)
( cd "$C/alpha" && exec sleep 30 ) & SLEEPER=$!
sleep 0.3
mv_ apply --approve "$SHA" > "$T/out8"; rc=$?
kill "$SLEEPER" 2>/dev/null; wait "$SLEEPER" 2>/dev/null; SLEEPER=
check_if "8. tree held as a cwd is refused (rc=$rc)" [ "$rc" = 3 -a ! -L "$C/alpha" ]
check_if "8. the stop names the holder" grep -q 'STOP  alpha: in use by pid' "$T/out8"

# 9. clean full run
before=$(find "$C" | wc -l)
mv_ apply --approve "$SHA" >/dev/null; rc=$?
check_if "9. apply rc 0 ($rc)" [ "$rc" = 0 ]
check_if "9. every tree linked" [ -L "$C/alpha" -a -L "$C/beta" -a -L "$C/gamma" -a -L "$C/delta" ]
mv_ verify > "$T/out9"; rc=$?
check_if "9. verify rc 0 ($rc)" [ "$rc" = 0 ]
after=$(find "$C" | wc -l)
check_if "9. cache count drops to root + unlisted + 4 links ($before -> $after)" [ "$after" = 6 ]
check_if "9. unlisted entry untouched" [ -f "$C/unlisted" -a ! -L "$C/unlisted" ]

# 10. deletion list
python3 -I "$D/deletion-list.py" --manifest "$T/m/manifest.json" --out "$T/dl" >/dev/null; rc=$?
act() { jq -r --arg t "$1" '.rows[] | select(.tree == $t) | "\(.action) \(.entries)"' "$T/dl/deletion-list.json"; }
check_if "10. deletion-list rc 0 ($rc)" [ "$rc" = 0 ]
check_if "10. record-only tree is delete-whole ($(act delta))" [ "$(act delta)" = "delete-whole 2" ]
check_if "10. replay path kept, remainder is cited.txt only ($(act alpha))" [ "$(act alpha)" = "keep-part 1" ]
check_if "10. unresolved path kept, never listed ($(act beta))" [ "$(act beta)" = "keep-part 0" ]
check_if "10. nothing deleted" [ -f "$R/alpha/sub/x" -a -f "$R/delta/z" ]

# 11. archive then delete
DSHA=$(sha256sum "$T/dl/deletion-list.json" | cut -c1-64)
cp "$T/m/manifest.json" "$T/dl/manifest.json"
python3 -I "$D/delete.py" apply --list "$T/dl/deletion-list.json" --approve 00 --archive "$T/a.tar.zst" >/dev/null; rc=$?
check_if "11. wrong --approve refused (rc $rc), no archive" [ "$rc" = 2 -a ! -e "$T/a.tar.zst" -a ! -e "$T/a.tar.zst.part" ]
python3 -I "$D/delete.py" apply --list "$T/dl/deletion-list.json" --approve "$DSHA" --archive "$T/a.tar.zst" > "$T/out11"; rc=$?
check_if "11. apply rc 0 ($rc)" [ "$rc" = 0 ]
check_if "11. archive lists 4 entries (delta, delta/z, alpha/cited.txt, gamma/s)" [ "$(zstd -d -q -c "$T/a.tar.zst" | tar -tf - | wc -l)" = 4 ]
check_if "11. listed paths gone" [ ! -e "$R/delta" -a ! -e "$R/alpha/cited.txt" -a ! -e "$R/gamma/s" ]
check_if "11. kept path and its parent stay" [ -f "$R/alpha/sub/x" -a -d "$R/alpha" -a -f "$R/beta/data.jsonl" -a -f "$R/gamma/g" ]
check_if "11. deleted tree's dangling cache link removed; kept trees' links stay" [ ! -L "$C/delta" -a -L "$C/alpha" ]

# 12. read-only dir + finish (a second fixture tree set, its own manifest and list)
C2="$T/c2"; R2="$T/r2/2026-11-21"; P2="$T/p2"
mkdir -p "$C2/eps/ro/sub" "$C2/zet" "$P2/r/reports"; git -C "$P2/r" init -q
echo e > "$C2/eps/ro/sub/f"; echo z > "$C2/zet/z"; mkdir -p "$C2/zet/a"$'\x1e'"b"; echo r > "$C2/zet/a"$'\x1e'"b/r"; chmod 555 "$C2/eps/ro/sub" "$C2/eps/ro"
echo 'ran in ~/.cache/dhx/eps and ~/.cache/dhx/zet' > "$P2/r/reports/x.md"
printf 'eps\nzet\n' > "$T/trees2.txt"
S2=$(python3 -I "$D/manifest.py" --trees "$T/trees2.txt" --cache "$C2" --retired "$R2" --repos "$P2" --memory "$T/mem" --out "$T/m2" | sed -n 's/^MANIFEST_SHA256=//p')
python3 -I "$D/move.py" apply --manifest "$T/m2/manifest.json" --approve "$S2" >/dev/null
python3 -I "$D/deletion-list.py" --manifest "$T/m2/manifest.json" --out "$T/m2" >/dev/null
L2=$(sha256sum "$T/m2/deletion-list.json" | cut -c1-64)
python3 -I "$D/delete.py" apply --list "$T/m2/deletion-list.json" --approve "$L2" --archive "$T/b.tar.zst" >/dev/null 2>&1; rc=$?
check_if "12. read-only directory: apply rc 0 ($rc), tree gone" [ "$rc" = 0 -a ! -e "$R2/eps" -a ! -e "$R2/zet" ]
# finish: restore zet from the archive, add an unarchived file, then finish
zstd -d -q -c "$T/b.tar.zst" | tar -C "$R2" -xf - zet; echo late > "$R2/zet/late"
python3 -I "$D/delete.py" finish --list "$T/m2/deletion-list.json" --approve "$L2" --archive "$T/b.tar.zst" > "$T/out12"; rc=$?
check_if "12. finish keeps a tree holding an unarchived file (rc $rc)" [ "$rc" = 3 -a -f "$R2/zet/late" ] && grep -q 'KEPT (not wholly in the archive)' "$T/out12"
rm -f "$R2/zet/late"
python3 -I "$D/delete.py" finish --list "$T/m2/deletion-list.json" --approve "$L2" --archive "$T/b.tar.zst" >/dev/null; rc=$?
check_if "12. finish deletes what the archive holds (rc $rc)" [ "$rc" = 0 -a ! -e "$R2/zet" ]
python3 -I "$D/delete.py" finish --list "$T/m2/deletion-list.json" --approve 00 --archive "$T/b.tar.zst" >/dev/null; rc=$?
check_if "12. finish with a wrong --approve refused (rc $rc)" [ "$rc" = 2 ]

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
