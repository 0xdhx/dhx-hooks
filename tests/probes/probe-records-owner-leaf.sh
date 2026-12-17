#!/usr/bin/env bash
# probe-records-owner-leaf.sh
#
# SAFE_FOR_LIVE: yes  (every commit lands in a mktemp fixture under a mktemp HOME: the fixture repo sits at
#                      <fake HOME>/repos/hooks, carrying copies of scripts/hooks/gate-loader.sh (installed as its
#                      pre-commit and pre-merge-commit), scripts/hooks/pre-commit and the 00- leaf; cross-repo's
#                      records-owner lib is COPIED to <fake HOME>/repos/cross-repo; the mark is a temp file named
#                      by DHX_RECORDS_OWNER_FILE and the host is forced by DHX_RECORDS_HOSTNAME. Never reads or
#                      writes the real mark, the live repo's .git or ~/.claude)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes
# RUNTIME: ~3s idle (about twenty fixture commits through the gate loader)
#
# CC-STDERR-EXEMPT: spawns no Claude Code child; every capture is git or fixture-script output.
#
# INVARIANT: scripts/hooks/pre-commit.d/00-records-owner.sh refuses, with exit 68, a commit or a one-step
# merge commit to the hooks repo's `main` on a machine that is not the records owner (or whose mark is
# malformed), reached through the same route a real commit takes (gate-loader copy in .git/hooks →
# snapshot of HEAD's scripts/ → dispatcher → leaves in glob order), and before any other leaf runs. It
# passes: no mark (silently), the owner, a branch that is not `main`, a detached HEAD, and a repository
# whose common git dir is outside $HOME/repos/hooks (a probe's mktemp clone on `main`). A missing
# cross-repo lib passes, silently with no mark and with one WARN line with a mark.
#
# Backs: docs/decisions.md 2026-12-17 row "hooks main refuses commits on a machine that is not the records
# owner"; contract: ~/repos/cross-repo/scripts/lib/records-owner.cjs header.
#
# MUTATION CONTROLS (in-probe): the leaf with its refusal verdict stubbed to allow lets the refused commit
# through; the leaf deciding on the mark alone (no target) refuses the mktemp clone, so the clone cell
# discriminates. Run against a scratch candidate with DHX_PROBE_RO_LEAF=<file>, and against another copy
# of the lib with DHX_PROBE_RO_LIB=<file>.
#
# Run: bash tests/probes/probe-records-owner-leaf.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
LEAF_SRC="${DHX_PROBE_RO_LEAF:-$REPO_DIR/scripts/hooks/pre-commit.d/00-records-owner.sh}"
LIB_SRC="${DHX_PROBE_RO_LIB:-$HOME/repos/cross-repo/scripts/lib/records-owner.sh}"
LOADER="$REPO_DIR/scripts/hooks/gate-loader.sh"
DISPATCHER="$REPO_DIR/scripts/hooks/pre-commit"
FLEET_DISPATCHER=/usr/local/libexec/fleet-machinery/dispatcher
LEAF_NAME=00-records-owner.sh

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
check() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected $1, got $2)"; fi; }
has()   { if grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3 (missing: $2)"; fi; }
finish() { echo "---"; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit; }

for f in "$LEAF_SRC" "$LOADER" "$DISPATCHER"; do
  [ -f "$f" ] || { bad "fixture setup: $f not found"; finish; }
done
if [ ! -f "$LIB_SRC" ]; then
  echo "SKIP UNMEASURED: cross-repo's records-owner lib is not at $LIB_SRC (pull cross-repo) — the leaf passes every commit there; nothing measured, not a pass"
  finish
fi

unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR
unset HOOK_EVENT DHX_RECORDS_LIVE_ROOTS INVOCATION_ID GIT_CONFIG_GLOBAL XDG_CONFIG_HOME
TMPR=$(mktemp -d -t probe-records-owner-leaf.XXXXXX) || { echo "FAIL fixture setup: mktemp"; exit 1; }
[[ -n "$TMPR" && -d "$TMPR" ]] || { echo "FAIL fixture setup: mktemp gave '$TMPR'"; exit 1; }
trap 'rm -rf "$TMPR"' EXIT

FH="$TMPR/home"
R="$FH/repos/hooks"
XLIB="$FH/repos/cross-repo/scripts/lib/records-owner.sh"
MARK="$TMPR/mark/records-owner"
SENT="$TMPR/sentinel-ran"
ERR="$TMPR/stderr"
mkdir -p "$TMPR/mark" "$(dirname "$XLIB")" "$R/scripts/hooks/pre-commit.d" || { echo "FAIL fixture setup: mkdir"; exit 1; }
cp "$LIB_SRC" "$XLIB" || { echo "FAIL fixture setup: copy lib"; exit 1; }
export HOME="$FH" DHX_RECORDS_OWNER_FILE="$MARK" DHX_RECORDS_HOSTNAME=DhxZ790

g() { git -C "$1" -c user.name=probe -c user.email=probe@example.invalid -c commit.gpgsign=false "${@:2}"; }
# install_gate <repo> — the loader COPIED in as pre-commit and pre-merge-commit (scripts/install-gate-loader.sh's shape)
install_gate() {
  cp "$LOADER" "$1/.git/hooks/pre-commit" && cp "$LOADER" "$1/.git/hooks/pre-merge-commit" \
    && chmod +x "$1/.git/hooks/pre-commit" "$1/.git/hooks/pre-merge-commit" \
    && git -C "$1" config core.hooksPath "$1/.git/hooks" && git -C "$1" config maintenance.auto false
}

git init -q -b main "$R" || { echo "FAIL fixture setup: git init"; exit 1; }
cp "$DISPATCHER" "$R/scripts/hooks/pre-commit"
cp "$LEAF_SRC" "$R/scripts/hooks/pre-commit.d/$LEAF_NAME"
# A leaf after ours that records it ran: a refused commit must stop before it.
printf '#!/bin/sh\n: > "%s"\n' "$SENT" > "$R/scripts/hooks/pre-commit.d/01-probe-sentinel.sh"
chmod +x "$R/scripts/hooks/pre-commit" "$R/scripts/hooks/pre-commit.d/"*
install_gate "$R" || { echo "FAIL fixture setup: install the gate loader"; exit 1; }
g "$R" add -A && g "$R" commit -q --no-verify -m base || { echo "FAIL fixture setup: base commit"; exit 1; }

RC=0
# commit_in <repo> <msg> — a real commit of one appended line; rc in RC, stderr in $ERR
commit_in() {
  printf '%s\n' "$2" >> "$1/a.txt"
  g "$1" add -- a.txt
  rm -f "$SENT"
  g "$1" commit -q -m "$2" >/dev/null 2>"$ERR"; RC=$?
}
head_of() { git -C "$1" rev-parse HEAD; }
NOT_OWNER=$'# the box owns the records\nDhx-X870E box\n'

echo "--- no mark, the owner"
rm -f "$MARK"
commit_in "$R" 'no mark'
check 0 "$RC" "[1] no mark: a commit on main passes"
check 0 "$(wc -c < "$ERR")" "[1] ...silently (nothing on stderr)"
[ -e "$SENT" ] && ok "[1] ...and the chain ran on to the next leaf" || bad "[1] the next leaf never ran"
printf 'dhxz790.tailnet.ts.net\n' > "$MARK"
commit_in "$R" 'owner'
check 0 "$RC" "[2] the owner (case and domain differ) commits on main"

echo "--- a non-owner on main: refused, by this leaf, first"
printf '%s' "$NOT_OWNER" > "$MARK"
H=$(head_of "$R")
commit_in "$R" 'refused'
check 1 "$RC" "[3] a non-owner's commit on main is refused (git exits 1; the leaf's 68 is below)"
check "$H" "$(head_of "$R")" "[3] main did not move"
has "$ERR" "pre-commit: blocked by $LEAF_NAME (exit 68)" "[3] the dispatcher attributes it to this leaf, exit 68"
has "$ERR" "the owner is Dhx-X870E" "[3] names the owner"
has "$ERR" "(DhxZ790)" "[3] names this host"
has "$ERR" "ssh box" "[3] gives the ssh command"
has "$ERR" "$MARK" "[3] names the mark"
has "$ERR" "the hooks repo's main in $R" "[3] names the checkout"
[ ! -e "$SENT" ] && ok "[3] no later leaf ran (00- runs first)" || bad "[3] a later leaf ran before the refusal"
g "$R" reset -q --hard HEAD

echo "--- a non-owner off main"
g "$R" checkout -q -b lane
commit_in "$R" 'lane work'
check 0 "$RC" "[4] a non-owner commits on a branch that is not main"
g "$R" checkout -q --detach
commit_in "$R" 'detached'
check 0 "$RC" "[4] a non-owner commits on a detached HEAD"
g "$R" checkout -q main

echo "--- pre-merge-commit: a one-step merge into main"
H=$(head_of "$R")
g "$R" merge -q --no-ff --no-edit lane >/dev/null 2>"$ERR"; MRC=$?
check 1 "$([ "$MRC" -ne 0 ] && echo 1 || echo 0)" "[5] git merge --no-ff lane into main fails on a non-owner"
has "$ERR" "pre-commit: blocked by $LEAF_NAME (exit 68)" "[5] ...refused by this leaf with exit 68"
check "$H" "$(head_of "$R")" "[5] main did not move"
g "$R" merge --abort 2>/dev/null || g "$R" reset -q --hard "$H"

echo "--- a malformed mark fails closed"
printf '# nobody yet\n' > "$MARK"
commit_in "$R" 'malformed'
check 1 "$RC" "[6] a malformed mark refuses a commit on main"
has "$ERR" "pre-commit: blocked by $LEAF_NAME (exit 68)" "[6] ...at the leaf's exit 68"
has "$ERR" "is malformed" "[6] ...saying the mark is malformed"
g "$R" reset -q --hard HEAD
printf '%s' "$NOT_OWNER" > "$MARK"

echo "--- worktrees of the repo are included; a clone outside it is not"
g "$R" checkout -q --detach
WT="$TMPR/wt"
g "$R" worktree add -q "$WT" main 2>/dev/null || bad "fixture setup: worktree add"
H=$(head_of "$WT")
commit_in "$WT" 'from a worktree'
check 1 "$RC" "[7] a non-owner's commit on main from a linked worktree outside the root is refused"
has "$ERR" "pre-commit: blocked by $LEAF_NAME (exit 68)" "[7] ...by this leaf"
check "$H" "$(head_of "$WT")" "[7] main did not move"
g "$WT" reset -q --hard HEAD
g "$R" worktree remove --force "$WT"
g "$R" checkout -q main
CL="$TMPR/clone"
git -c core.hooksPath=/dev/null clone -q --shared "$R" "$CL" && install_gate "$CL" || bad "fixture setup: clone"
check refs/heads/main "$(git -C "$CL" symbolic-ref -q HEAD)" "[8] the clone is on main (precondition)"
commit_in "$CL" 'clone on main'
check 0 "$RC" "[8] a non-owner's commit on main of a mktemp clone (common dir outside \$HOME/repos/hooks) passes"

echo "--- the fleet dispatcher route (core.hooksPath as configured on this machine)"
if [ -x "$FLEET_DISPATCHER/pre-commit" ] && [ -x "$FLEET_DISPATCHER/pre-merge-commit" ]; then
  git -C "$R" config core.hooksPath "$FLEET_DISPATCHER"
  H=$(head_of "$R")
  commit_in "$R" 'fleet route'
  check 1 "$RC" "[9] through $FLEET_DISPATCHER a non-owner commit on main is refused"
  has "$ERR" "blocked by $LEAF_NAME (exit 68)" "[9] ...by this leaf"
  g "$R" reset -q --hard HEAD
  g "$R" merge -q --no-ff --no-edit lane >/dev/null 2>"$ERR"; MRC=$?
  check 1 "$([ "$MRC" -ne 0 ] && echo 1 || echo 0)" "[9] through the fleet dispatcher a --no-ff merge into main is refused (pre-merge-commit reaches the leaf)"
  has "$ERR" "blocked by $LEAF_NAME (exit 68)" "[9] ...by this leaf"
  check "$H" "$(head_of "$R")" "[9] main did not move"
  g "$R" merge --abort 2>/dev/null || g "$R" reset -q --hard "$H"
  git -C "$R" config core.hooksPath "$R/.git/hooks"
else
  echo "NOTE [9] no fleet dispatcher at $FLEET_DISPATCHER: the chain route was measured through .git/hooks only"
fi

echo "--- a missing cross-repo lib passes"
mv "$XLIB" "$XLIB.away"
commit_in "$R" 'no lib, mark'
check 0 "$RC" "[10] no lib, a mark present: the commit passes"
has "$ERR" "WARN: $XLIB is missing" "[10] ...with one WARN line naming the lib"
rm -f "$MARK"
commit_in "$R" 'no lib, no mark'
check 0 "$RC" "[10] no lib, no mark: the commit passes"
check 0 "$(wc -c < "$ERR")" "[10] ...silently"
mv "$XLIB.away" "$XLIB"

echo "--- an incomplete cross-repo lib (half-saved) passes like a missing one"
cp "$XLIB" "$XLIB.full"
head -c 3000 "$XLIB.full" > "$XLIB"
commit_in "$R" 'cut lib, no mark'
check 0 "$RC" "[10b] cut lib, no mark: the commit passes"
check 0 "$(wc -c < "$ERR")" "[10b] ...silently"
printf '%s' "$NOT_OWNER" > "$MARK"
commit_in "$R" 'cut lib, mark'
check 0 "$RC" "[10b] cut lib, a mark present: the commit passes"
has "$ERR" "WARN: $XLIB is incomplete" "[10b] ...with one WARN line naming the lib"
mv "$XLIB.full" "$XLIB"
printf '%s' "$NOT_OWNER" > "$MARK"

echo "--- mutation controls"
LP="$R/scripts/hooks/pre-commit.d/$LEAF_NAME"
cp "$LP" "$TMPR/leaf.orig"
sed -i 's/^if DHX_RECORDS_LIVE_ROOTS="\$HOOKS_ROOT" records_owner_verdict "\$COMMON"; then$/if true; then/' "$LP"
if grep -qx 'if true; then' "$LP"; then
  g "$R" commit -q --no-verify -am 'mutant: verdict stubbed' >/dev/null
  commit_in "$R" 'mutant allow'
  check 0 "$RC" "[M1] with the refusal verdict stubbed to allow, the non-owner commit goes through"
else
  bad "[M1] the mutation did not apply (the leaf's verdict line moved)"
fi
cp "$TMPR/leaf.orig" "$LP"
sed -i 's/records_owner_verdict "\$COMMON"; then$/records_owner_verdict; then/' "$LP"
if grep -q 'records_owner_verdict; then$' "$LP"; then
  g "$R" commit -q --no-verify -am 'mutant: mark alone' >/dev/null
  CL2="$TMPR/clone2"
  git -c core.hooksPath=/dev/null clone -q --shared "$R" "$CL2" && install_gate "$CL2" || bad "fixture setup: clone2"
  commit_in "$CL2" 'mark alone'
  check 1 "$RC" "[M2] the leaf deciding on the mark alone refuses the mktemp clone, so [8] discriminates"
else
  bad "[M2] the mutation did not apply (the leaf's target call moved)"
fi

finish
