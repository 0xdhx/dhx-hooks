#!/usr/bin/env bash
# tests/probes/probe-reviewer-payload-gate.sh — regression probe for the reviewer-payload routing leaf:
#   scripts/hooks/pre-commit                                  (run-parts dispatcher)
#   scripts/hooks/pre-commit.d/15-reviewer-payload-routing.sh (the leaf under test)
#
# WHY THIS PROBE EXISTS. A commit touching only reports/ carries its ancestor's tier verdict, so a payload
# failing scripts/reviewer-shell-routing.js used to reach `main` unchecked and red the tier on the next
# unrelated commit. The leaf refuses it at the commit that stages it. If the leaf silently passed
# everything, only that misattributed red would show it.
#
# Strategy: a throwaway repo carrying ONLY the dispatcher, this leaf, the checker and the checker's inputs
# (canonical-block doc, prior-blocks fixture, a small grandfather list), driven by real `git commit`s and
# by the private-index route (`GIT_INDEX_FILE` + `git hook run pre-commit`). Case 10 is a MUTATION
# CONTROL: it disables the checker's "shadow" token and asserts the refusal disappears, so a leaf that
# refuses for some other reason is detectable. Case 11 is the fail-open control (no checker at the base).
#
# SAFE_FOR_LIVE: yes   (every commit lands in a mktemp fixture; never touches the live repo)
# RUNTIME: ~3s

set -euo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# A suite run inside a real `git commit` would hand the fixture's git the OUTER commit's temp index.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR

LEAF="scripts/hooks/pre-commit.d/15-reviewer-payload-routing.sh"
CHK="scripts/reviewer-shell-routing.js"
DOC="docs/reviewer-shell-reproduction.md"
PRIOR="tests/fixtures/reviewer-shell-harness/prior-blocks.md"
MAN="tests/fixtures/reviewer-shell-harness/grandfathered-payloads.txt"
for f in scripts/hooks/pre-commit "$LEAF" "$CHK" "$DOC" "$PRIOR"; do
  [ -f "$REPO_ROOT/$f" ] || { echo "FAIL: $REPO_ROOT/$f not found" >&2; exit 1; }
done
[ -x "$REPO_ROOT/$LEAF" ] || { echo "FAIL: $LEAF is not executable — the dispatcher skips it" >&2; exit 1; }
command -v node >/dev/null 2>&1 || { echo "FAIL: node not found (the leaf would fail open; nothing to probe)" >&2; exit 1; }

FIXTURE=$(mktemp -d) || { echo "FATAL: mktemp failed" >&2; exit 99; }
trap 'rm -rf "$FIXTURE"' EXIT
F="$FIXTURE"

git init -q "$F"
git -C "$F" config maintenance.auto false
git -C "$F" config user.email probe@example.invalid
git -C "$F" config user.name  probe
mkdir -p "$F/scripts/hooks/pre-commit.d" "$F/docs" "$F/tests/fixtures/reviewer-shell-harness" "$F/reports/r"
cp "$REPO_ROOT/scripts/hooks/pre-commit" "$F/scripts/hooks/pre-commit"
cp "$REPO_ROOT/$LEAF" "$F/scripts/hooks/pre-commit.d/"
cp "$REPO_ROOT/$CHK" "$F/$CHK"
cp "$REPO_ROOT/$DOC" "$F/$DOC"
cp "$REPO_ROOT/$PRIOR" "$F/$PRIOR"
printf '# probe grandfather list\nreports/r/old.payload\n' > "$F/$MAN"
chmod +x "$F/scripts/hooks/pre-commit" "$F/scripts/hooks/pre-commit.d/"*
# The gate in the real repo runs HEAD's scripts/ from a snapshot; here the leaf runs from the worktree
# copy, which is the same bytes as the fixture's HEAD for every case but 10 and 11 (which change it on
# purpose).
ln -sf "$F/scripts/hooks/pre-commit" "$F/.git/hooks/pre-commit"

FAILED=0
note() { printf '  %s\n' "$*"; }
check() { if [ "$1" = "$2" ]; then note "ok   — $3"; else note "FAIL — $3 (expected rc=$1, got rc=$2)"; FAILED=1; fi; }
check_has() { if grep -qF -- "$2" "$1"; then note "ok   — $3"; else note "FAIL — $3 (missing: $2)"; FAILED=1; fi; }

ERR="$F/.probe-stderr"
commit_run() { # commit_run <msg> [pathspec...]
  local msg="$1"; shift
  set +e
  if [ "$#" -gt 0 ]; then git -C "$F" commit -q -m "$msg" -- "$@" >/dev/null 2>"$ERR"
  else git -C "$F" commit -q -m "$msg" >/dev/null 2>"$ERR"; fi
  COMMIT_RC=$?
  set -e
}
reset_index() { git -C "$F" reset -q; }   # unstage a refused candidate (fixture only)

BAD_TEXT='# Review

Run it under the cache-hold shadow mode first.
'
CLEAN_TEXT='# Review

Review the diff for correctness; cite file and line.
'
BLOCK="$(node -e 'const R=require(process.argv[1]);process.stdout.write(R.templateBlock(require("fs").readFileSync(process.argv[2],"utf8")))' "$F/$CHK" "$F/$DOC")"
PRIOR_BLOCK="$(node -e 'const R=require(process.argv[1]);process.stdout.write(R.allBlocks(require("fs").readFileSync(process.argv[2],"utf8"))[0]||"")' "$F/$CHK" "$F/$PRIOR")"
[ -n "$BLOCK" ] && [ -n "$PRIOR_BLOCK" ] || { echo "FAIL: could not read the canonical or a prior block" >&2; exit 1; }

# --- Case 0: seed (initial commit; root commits are never judged) --------------------------------------
git -C "$F" add -A; commit_run 'seed'
check 0 "$COMMIT_RC" "case 0: the seed commit lands"

# --- Case 1: a clean payload passes ---------------------------------------------------------------------
printf '%s' "$CLEAN_TEXT" > "$F/reports/r/round-1.payload"; git -C "$F" add reports/r/round-1.payload; commit_run 'clean'
check 0 "$COMMIT_RC" "case 1: a payload with no vocabulary passes"

# --- Case 2: a payload using "shadow" in another sense is refused, path:line named ---------------------
printf '%s' "$BAD_TEXT" > "$F/reports/r/round-2.payload"; git -C "$F" add reports/r/round-2.payload; commit_run 'bad'
check 1 "$COMMIT_RC" "case 2: a payload using 'shadow mode' is refused"
check_has "$ERR" "REVIEWER-PAYLOAD ROUTING" "case 2: the refusal is attributed to this leaf"
check_has "$ERR" "reports/r/round-2.payload:3: shadow" "case 2: the path, line and token are named"
check_has "$ERR" "$MAN" "case 2: the refusal names the grandfather list as the evidence way out"

# --- Case 3: the same payload passes when its grandfather line is staged in the same commit ------------
printf '%s' "$BAD_TEXT" > "$F/reports/r/round-2.payload"
printf 'reports/r/round-2.payload\n' >> "$F/$MAN"
git -C "$F" add reports/r/round-2.payload "$MAN"; commit_run 'bad + grandfather'
check 0 "$COMMIT_RC" "case 3: a payload grandfathered in the same commit (candidate index list) passes"

# --- Case 4: the canonical block between markers, and a superseded one, pass ---------------------------
printf '# Review\n\nReview the diff.\n\n<!-- reviewer-shell-block:start -->\n%s\n<!-- reviewer-shell-block:end -->\n\nCite file and line.\n' "$BLOCK" > "$F/reports/r/payload-4.md"
printf '# Review\n\n%s\n' "$PRIOR_BLOCK" > "$F/reports/r/discuss-codex-4-prompt.md"
git -C "$F" add reports/r/payload-4.md reports/r/discuss-codex-4-prompt.md; commit_run 'blocks'
check 0 "$COMMIT_RC" "case 4: the current block (markers) and a superseded block (bare paragraph) pass"

# --- Case 5: the block with one byte changed is refused -------------------------------------------------
printf '# Review\n\n%s\n' "${BLOCK/containment/Containment}" > "$F/reports/r/payload-5.md"
git -C "$F" add reports/r/payload-5.md; commit_run 'altered block'
check 1 "$COMMIT_RC" "case 5: a block altered by one byte is not cut, so its own words refuse it"
reset_index; rm -f "$F/reports/r/payload-5.md"

# --- Case 6: a non-payload path is not judged -----------------------------------------------------------
printf '%s' "$BAD_TEXT" > "$F/reports/r/notes.md"; git -C "$F" add reports/r/notes.md; commit_run 'notes'
check 0 "$COMMIT_RC" "case 6: reports/r/notes.md (not a payload pathspec) is not judged"

# --- Case 7: a pathspec commit (`git commit -- <path>`, git's temp index) is judged too ---------------
printf '%s' "$BAD_TEXT" > "$F/reports/r/round-7.payload"; git -C "$F" add reports/r/round-7.payload
commit_run 'pathspec' reports/r/round-7.payload
check 1 "$COMMIT_RC" "case 7: a pathspec commit of a failing payload is refused"
reset_index

# --- Case 8: the private-index route (GIT_INDEX_FILE + git hook run) is judged -------------------------
PIDX="$F/.git/probe-private-index"
GIT_INDEX_FILE="$PIDX" git -C "$F" read-tree HEAD
BLOB="$(git -C "$F" hash-object -w "$F/reports/r/round-7.payload")"
GIT_INDEX_FILE="$PIDX" git -C "$F" update-index --add --cacheinfo "100644,$BLOB,reports/r/payload-8.md"
set +e; ( cd "$F" && GIT_INDEX_FILE="$PIDX" git hook run pre-commit ) >/dev/null 2>"$ERR"; RC=$?; set -e
check 1 "$RC" "case 8: a failing payload staged only in a private index is refused (git hook run)"
check_has "$ERR" "reports/r/payload-8.md:3" "case 8: the private-index path is the one named"
rm -f "$PIDX"

# --- Case 9: a deletion passes; a rename of a grandfathered payload to a new path is judged -------------
git -C "$F" rm -q reports/r/round-2.payload; commit_run 'delete grandfathered'
check 0 "$COMMIT_RC" "case 9a: deleting a payload is not judged"
printf '%s' "$BAD_TEXT" > "$F/reports/r/old.payload"; git -C "$F" add reports/r/old.payload; commit_run 'old (grandfathered)'
check 0 "$COMMIT_RC" "case 9b: a grandfathered path passes though it fails the rule"
git -C "$F" mv reports/r/old.payload reports/r/new.payload; commit_run 'rename'
check 1 "$COMMIT_RC" "case 9c: renaming it to a non-grandfathered path is judged as an add and refused"
git -C "$F" mv reports/r/new.payload reports/r/old.payload

# --- Case 10: MUTATION CONTROL — no "shadow" token, no refusal --------------------------------------
cp "$F/$CHK" "$F/.chk.orig"
sed -i "s/\['shadow', \/\\\\bshadow\\\\w\*\/i\]/['shadow', \/(?!)\/]/" "$F/$CHK"
if grep -qF "['shadow', /(?!)/]" "$F/$CHK"; then
  printf '%s' "$BAD_TEXT" > "$F/reports/r/round-10.payload"; git -C "$F" add reports/r/round-10.payload; commit_run 'mutant'
  check 0 "$COMMIT_RC" "case 10: with the checker's shadow token disabled the same payload passes (the refusal is the checker's)"
  reset_index; rm -f "$F/reports/r/round-10.payload"
else
  note "FAIL — case 10: the mutation did not apply (the checker's shadow token changed shape; update this probe)"; FAILED=1
fi
cp "$F/.chk.orig" "$F/$CHK"

# --- Case 11: FAIL-OPEN — no checker beside the leaf (a base before it landed) ------------------------
mv "$F/$CHK" "$F/.chk.away"
printf '%s' "$BAD_TEXT" > "$F/reports/r/round-11.payload"; git -C "$F" add reports/r/round-11.payload
set +e; ( cd "$F" && git hook run pre-commit ) >/dev/null 2>"$ERR"; RC=$?; set -e
check 0 "$RC" "case 11: with no checker in the snapshot the leaf passes (fail open)"
reset_index; mv "$F/.chk.away" "$F/$CHK"

if [ "$FAILED" -eq 0 ]; then echo "PASS: probe-reviewer-payload-gate"; exit 0; fi
echo "FAIL: probe-reviewer-payload-gate"; exit 1
