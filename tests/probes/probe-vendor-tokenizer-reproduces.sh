#!/usr/bin/env bash
# probe-vendor-tokenizer-reproduces.sh — scripts/vendor-dhx-key-read-guard.py, rebuilt into a scratch
# dir, reproduces the committed dhx/dhx-key-read-guard.js and dhx/lib/shell-tokenize.js byte for byte.
#
# Both files are GENERATED ("do not hand-edit"). Commit 1b8c9c47 edited shell-tokenize.js by hand and the
# script stopped reproducing it; nothing noticed until a rebuild for the next parser change would have
# dropped the edit (found 2026-10-14, recorded as vendor transform K8). This probe makes that drift a red
# commit instead of a silent loss. Backs hooks docs/decisions.md, the 2026-10-13 runtime-writes section
# (its 2026-10-14 tokenizer row).
#
# The source is the gsd-core fork's release tag (the script's own TAG), read with `git show`; when that
# repo or tag is absent the probe says SKIP and exits 0 — it cannot judge, and it says so.
#
# SAFE_FOR_LIVE: yes   (writes only under a mktemp dir it removes; reads the fork with git show)
# LIVE_RUNTIME: no     (the source is a fixed tag; no install can change the verdict)
#
# Run: bash tests/probes/probe-vendor-tokenizer-reproduces.sh
set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASSED=0; FAILED=0
ok()   { echo "OK   $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1"; FAILED=$((FAILED + 1)); }

FORK="$HOME/repos/gsd-core-fork"
TAG=$(sed -n "s/^TAG = '\(.*\)'$/\1/p" "$REPO/scripts/vendor-dhx-key-read-guard.py")
if [[ -z "$TAG" ]]; then
  fail "the script's TAG line was not found (the probe's parse is stale)"
elif ! git -C "$FORK" rev-parse -q --verify "refs/tags/$TAG" >/dev/null 2>&1; then
  echo "SKIP $FORK has no tag $TAG — the rebuild cannot run here"
  echo ""; echo "0 passed, 0 failed (skipped)"; exit 0
else
  S=$(mktemp -d)
  [[ -n "$S" && -d "$S" ]] || { echo "FAIL fixture setup: mktemp -d gave no directory"; exit 1; }
  trap 'rm -rf "$S"' EXIT
  mkdir -p "$S/dhx" || { echo "FAIL fixture setup: could not create $S/dhx"; exit 1; }
  if python3 -I "$REPO/scripts/vendor-dhx-key-read-guard.py" --out "$S/dhx/dhx-key-read-guard.js" >"$S/log" 2>&1; then
    ok "the vendor script builds from $TAG"
  else
    fail "the vendor script failed: $(tail -3 "$S/log" | tr '\n' ' ')"
  fi
  for f in dhx/dhx-key-read-guard.js dhx/lib/shell-tokenize.js; do
    if [[ ! -s "$S/$f" ]]; then fail "$f: the rebuild wrote nothing"
    elif cmp -s "$S/$f" "$REPO/$f"; then ok "$f is what the script builds"
    else fail "$f differs from the script's build (hand-edited? put the change in a transform): $(diff "$S/$f" "$REPO/$f" | head -4 | tr '\n' ' ')"
    fi
  done
fi
echo ""
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
