#!/usr/bin/env bash
# tests/probes/probe-empty-file-guard.sh — PORT of ~/repos/skills/tests/probe-pre-commit-empty-file-guard.sh
#
# Regression probe for the empty-file guard:
#   scripts/hooks/pre-commit                          (run-parts dispatcher)
#   scripts/hooks/pre-commit.d/25-empty-file-guard.sh (the leaf under test)
#
# Contract: ~/repos/skills/docs/decisions/2026-10-03-landing-blob-contract-and-truncated-audit-withholds-token.md
#
# WHY THIS PROBE EXISTS. The leaf is the only thing that stops a commit turning a tracked
# non-empty file EMPTY — the shape of skills 0286ebf8a, which emptied a 7,986-line file through a
# private-index landing whose content pipeline failed silently. If this probe goes green while the
# leaf is broken, nothing else in the corpus reds: the deletion audit SURFACES such a commit and
# then passes its rerun.
#
# Strategy: a throwaway repo carrying ONLY the dispatcher and this leaf (a whole-chain copy would
# let other leaves decide the exit codes), driven by real `git commit`s and by the incident's own
# route — a private GIT_INDEX_FILE run through `git hook run pre-commit`. Case 9 is a MUTATION
# CONTROL: it breaks the leaf's empty-blob constant and asserts the refusal disappears, so a future
# false green (a leaf that refuses for some other reason) is detectable.
#
# SAFE_FOR_LIVE: yes   (every commit lands in a mktemp fixture; never touches the live repo)
# RUNTIME: ~4s

set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# A suite run inside a real `git commit` would hand the fixture's git the OUTER commit's temp index.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR

LEAF="scripts/hooks/pre-commit.d/25-empty-file-guard.sh"
for f in scripts/hooks/pre-commit "$LEAF"; do
  [ -f "$REPO_ROOT/$f" ] || { echo "FAIL: $REPO_ROOT/$f not found" >&2; exit 1; }
done
[ -x "$REPO_ROOT/$LEAF" ] || { echo "FAIL: $LEAF is not executable — the dispatcher skips it" >&2; exit 1; }

FIXTURE=$(mktemp -d) || { echo "FATAL: mktemp failed" >&2; exit 99; }
trap 'rm -rf "$FIXTURE"' EXIT
unset DHX_ALLOW_EMPTY

git init -q "$FIXTURE"
git -C "$FIXTURE" config maintenance.auto false
git -C "$FIXTURE" config user.email probe@example.invalid
git -C "$FIXTURE" config user.name  probe
mkdir -p "$FIXTURE/scripts/hooks/pre-commit.d"
cp "$REPO_ROOT/scripts/hooks/pre-commit" "$FIXTURE/scripts/hooks/pre-commit"
cp "$REPO_ROOT/$LEAF"                    "$FIXTURE/scripts/hooks/pre-commit.d/"
chmod +x "$FIXTURE/scripts/hooks/pre-commit" "$FIXTURE/scripts/hooks/pre-commit.d/"*
ln -sf "$FIXTURE/scripts/hooks/pre-commit" "$FIXTURE/.git/hooks/pre-commit"

FAILED=0
note() { printf '  %s\n' "$*"; }
check() { if [ "$1" = "$2" ]; then note "ok   — $3"; else note "FAIL — $3 (expected rc=$1, got rc=$2)"; FAILED=1; fi; }
check_has() { if grep -qF -- "$2" "$1"; then note "ok   — $3"; else note "FAIL — $3 (missing: $2)"; FAILED=1; fi; }
check_lacks() { if grep -qF -- "$2" "$1"; then note "FAIL — $3 (unexpectedly present: $2)"; FAILED=1; else note "ok   — $3"; fi; }

ERR="$FIXTURE/.probe-stderr"
commit_run() { # commit_run <msg> [pathspec...]
  local msg="$1"; shift
  set +e
  if [ "$#" -gt 0 ]; then git -C "$FIXTURE" commit -q -m "$msg" -- "$@" >/dev/null 2>"$ERR"
  else git -C "$FIXTURE" commit -q -m "$msg" >/dev/null 2>"$ERR"; fi
  COMMIT_RC=$?
  set -e
}
seed() { # seed <path> <lines> — commit a non-empty tracked file
  seq 1 "$2" | sed 's/^/line /' > "$FIXTURE/$1"
  git -C "$FIXTURE" add -- "$1"; commit_run "seed $1"
}

# --- Case 1: an initial commit (no HEAD) is never refused ------------------------------------
: > "$FIXTURE/init-empty.txt"; git -C "$FIXTURE" add init-empty.txt; commit_run 'initial'
check 0 "$COMMIT_RC" "case 1: initial commit passes (no HEAD to empty against)"

# --- Case 2: emptying a tracked non-empty file is refused, and the path is named -------------
seed a.txt 40
: > "$FIXTURE/a.txt"; git -C "$FIXTURE" add a.txt; commit_run 'empty a'
check 1 "$COMMIT_RC" "case 2: emptying a tracked 40-line file is refused"
check_has "$ERR" "EMPTY-FILE GUARD" "case 2: the refusal is attributed to this leaf"
check_has "$ERR" "a.txt   (40 line(s) at HEAD -> 0)" "case 2: the path and its HEAD size are named"
check_has "$ERR" "DHX_ALLOW_EMPTY=" "case 2: the refusal names the per-path override"
check_lacks "$ERR" "DHX-DELETION-AUDIT-FIRST-SIGHT" "case 2: no retry sentinel — a scripted committer must not auto-retry"

# --- Case 3: the identical rerun is refused again (no first-sight token here) -----------------
commit_run 'empty a'
check 1 "$COMMIT_RC" "case 3: an identical rerun is refused again — a rerun clears nothing"

# --- Case 4: an override naming a DIFFERENT path does not clear it ----------------------------
DHX_ALLOW_EMPTY='other.txt' commit_run 'empty a'
check 1 "$COMMIT_RC" "case 4: DHX_ALLOW_EMPTY naming another path does not clear a.txt"
DHX_ALLOW_EMPTY='a.tx' commit_run 'empty a'
check 1 "$COMMIT_RC" "case 4: a PREFIX of the path does not clear it (exact match only)"

# --- Case 5: naming the exact path clears it, alone or in a multi-line list -------------------
DHX_ALLOW_EMPTY=$'other.txt\na.txt' commit_run 'empty a'
check 0 "$COMMIT_RC" "case 5: DHX_ALLOW_EMPTY listing a.txt (multi-line) lets the commit through"

# --- Case 6: what the leaf deliberately leaves alone -----------------------------------------
: > "$FIXTURE/new-empty.txt"; git -C "$FIXTURE" add new-empty.txt; commit_run 'add empty'
check 0 "$COMMIT_RC" "case 6: ADDING a new empty file passes (an addition, not an emptying)"
seed b.txt 10
git -C "$FIXTURE" rm -q b.txt; commit_run 'rm b'
check 0 "$COMMIT_RC" "case 6: DELETING a tracked file passes (the deletion audit's domain)"
seed c.txt 10
printf 'x' > "$FIXTURE/c.txt"; git -C "$FIXTURE" add c.txt; commit_run 'shrink c'
check 0 "$COMMIT_RC" "case 6: shrinking to ONE byte passes (stated non-goal — partial output is the recipe's job)"
printf 'refilled\n' > "$FIXTURE/new-empty.txt"; git -C "$FIXTURE" add new-empty.txt; commit_run 'fill'
check 0 "$COMMIT_RC" "case 6: an empty file gaining content passes"

# --- Case 7: an awkward name — spaces and a newline — is caught and named; pairing holds -----
NL_NAME=$'odd\nname.txt'
seed 'sp ace.txt' 5; seed "$NL_NAME" 5; seed z-after.txt 5
: > "$FIXTURE/sp ace.txt"; : > "$FIXTURE/$NL_NAME"; : > "$FIXTURE/z-after.txt"
git -C "$FIXTURE" add -- 'sp ace.txt' "$NL_NAME" z-after.txt; commit_run 'empty odd'
check 1 "$COMMIT_RC" "case 7: emptying files with awkward names is refused"
check_has "$ERR" 'sp\ ace.txt' "case 7: a spaced path is named"
check_has "$ERR" "z-after.txt" "case 7: the entry AFTER a newline-bearing path is still paired and named"
git -C "$FIXTURE" reset -q --hard HEAD

# --- Case 8: the INCIDENT route — private GIT_INDEX_FILE + `git hook run pre-commit` ----------
seed big.txt 200
PRIV="$FIXTURE/.git/index.land.probe"
(
  cd "$FIXTURE"
  export GIT_INDEX_FILE="$PRIV"
  git read-tree HEAD
  # The incident ran WITHOUT pipefail, so the pipeline's status was hash-object's and the failed
  # producer went unnoticed. Reproduce that exactly: under this probe's own pipefail the assertion
  # would abort the subshell, which is the protection the incident lacked.
  set +o pipefail
  b=$(git cat-file blob HEAD:big.txt | python3 -c 'import sys; sys.stdin.read(); assert False' 2>/dev/null | git hash-object -w --stdin)
  set -o pipefail
  [ "$b" = e69de29bb2d1d6434b8b29ae775ad8c2e48c5391 ] || { echo "FAIL: case 8 fixture did not reproduce the empty blob (got $b)" >&2; exit 3; }
  git update-index --add --cacheinfo "100644,$b,big.txt"
  set +e; git hook run --ignore-missing pre-commit >/dev/null 2>"$ERR"; echo $? > "$FIXTURE/.hookrc"
)
check 1 "$(cat "$FIXTURE/.hookrc")" "case 8: the incident's private-index landing (failed producer -> empty blob) is refused"
check_has "$ERR" "big.txt   (200 line(s) at HEAD -> 0)" "case 8: ...naming the emptied file"
rm -f "$PRIV"

# --- Case 10: a SYMLINK replaced by an empty regular file (status T) is refused -------------
# cross-repo tracks symlinks; a lander writing 100644 + empty over one is the T shape.
ln -s target-of-link "$FIXTURE/lnk"; git -C "$FIXTURE" add lnk; commit_run 'seed link'
rm "$FIXTURE/lnk"; : > "$FIXTURE/lnk"; git -C "$FIXTURE" add lnk; commit_run 'link -> empty file'
check 1 "$COMMIT_RC" "case 10: a symlink turned into an EMPTY regular file (T) is refused"
git -C "$FIXTURE" reset -q --hard HEAD

# --- Case 11: the override is EXACT — no glob, no blanket value, no near-miss ----------------
seed e.txt 10
: > "$FIXTURE/e.txt"; git -C "$FIXTURE" add e.txt
for ae in '*' 'e.*' 'all' '1' '.' 'off' 'sub/e.txt' 'E.TXT' 'e.txt ' ' e.txt' 'e.txt.bak' './e.txt'; do
  DHX_ALLOW_EMPTY="$ae" commit_run 'empty e'
  check 1 "$COMMIT_RC" "case 11: DHX_ALLOW_EMPTY='$ae' does NOT clear e.txt"
done
git -C "$FIXTURE" reset -q --hard HEAD

# --- Case 12: an unreadable candidate fails CLOSED -------------------------------------------
printf 'not an index' > "$FIXTURE/.git/index.corrupt"
set +e; (cd "$FIXTURE" && GIT_INDEX_FILE="$FIXTURE/.git/index.corrupt" git hook run --ignore-missing pre-commit) >/dev/null 2>"$ERR"; RC12=$?; set -e
check 1 "$RC12" "case 12: a candidate git cannot read is refused (fail closed), never waved through"
check_has "$ERR" "could not read the candidate" "case 12: ...and says why"
rm -f "$FIXTURE/.git/index.corrupt"

# --- Case 13: a mode-only change on an already-EMPTY file passes ------------------------------
: > "$FIXTURE/zero.txt"; git -C "$FIXTURE" add zero.txt; commit_run 'add zero'
chmod +x "$FIXTURE/zero.txt"; git -C "$FIXTURE" add zero.txt; commit_run 'chmod zero'
check 0 "$COMMIT_RC" "case 13: chmod +x on an already-empty file passes (empty -> empty is not an emptying)"

# --- Case 9: MUTATION CONTROL — break the empty-blob constant, the refusal must vanish -------
sed -i 's/^EMPTY_BLOB=e69de29b/EMPTY_BLOB=00000000/' "$FIXTURE/$LEAF"
if grep -q '^EMPTY_BLOB=00000000' "$FIXTURE/$LEAF"; then
  seed d.txt 12
  : > "$FIXTURE/d.txt"; git -C "$FIXTURE" add d.txt; commit_run 'empty d (mutant)'
  if [ "$COMMIT_RC" = "0" ]; then
    note "ok   — case 9: mutation control — with the empty-blob test broken the emptying LANDS, so cases 2-8 are caused by that test"
  else
    note "FAIL — case 9: the mutant still refused (rc=$COMMIT_RC) — the refusals above may come from something else"; FAILED=1
  fi
else
  note "FAIL — case 9: mutation could not be planted (EMPTY_BLOB line moved) — the control is DEAD"; FAILED=1
fi

if [ "$FAILED" -ne 0 ]; then echo "FAIL: probe-pre-commit-empty-file-guard"; exit 1; fi
echo "PASS: all 13 cases (initial, refuse+name, rerun refused, wrong/prefix override, exact override, non-goals, awkward names + pairing, incident private-index route, mutation control, symlink T, exact-only override, fail-closed read, mode-only empty)"
