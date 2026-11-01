#!/usr/bin/env bash
# probe-git-tree-move-guard.sh
#
# Regression probe for dhx/dhx-git-destructive-guard.sh's WHOLE-TREE MOVES rule (2026-10-16):
# in a SHARED main checkout — the repo carries `reftxn.enrolled true` in its own .git/config, or
# declares a shared tree in .planning/config.json — checkout/switch to a commit, another branch,
# --detach, a forced whole-tree checkout, and reset to anything but HEAD are declined before they
# run; path forms, the current branch and `main` stay allowed; a target word completed at run
# time is declined unless the operation is provably a path form.
#
# Why the rule exists: git writes the index (and for checkout/switch/reset --keep the files)
# BEFORE its ref update, so where the fleet reference-transaction hook refuses the move the shared
# index is left reading as a staged revert of HEAD (cross-repo
# docs/git/reference-transaction-head-guard.md §8.9). Both real incidents came from agent shells.
# Rulings: cross-repo reports/2026-10-15-presteer-vetoed-detach-residue-evidence/resolution.md F4;
# scope + unreadable-target forks: reports/2026-10-16-presteer-whole-tree-move-guard-scope-evidence/.
#
# Fixtures are throwaway `git init` trees under a gated mktemp; the hook only runs read-only git
# plumbing against them. The last cell is a MUTANT control: a guard copy whose three arms skip the
# rule must ALLOW the decline cells' commands, so a decline here is the rule's, not another arm's.
#
# SAFE_FOR_LIVE: yes

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${DHX_GIT_GUARD_HOOK:-$REPO/dhx/dhx-git-destructive-guard.sh}"
[[ -x "$HOOK" ]] || { echo "FAIL hook not found or not executable: $HOOK"; exit 1; }

PASSED=0; FAILED=0
_run_with() {  # _run_with <hook> <cwd> <cmd>
  local input
  input=$(jq -cn --arg c "$2" --arg x "$3" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | bash "$1" 2>&1); RC=$?
}
_run() { _run_with "$HOOK" "$@"; }
_block() {
  if [[ "$RC" == 2 && "$OUT" == *"BLOCKED"* ]]; then echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — expected exit 2 + BLOCKED, got rc=$RC"; echo "     output: ${OUT:0:300}"; FAILED=$((FAILED + 1)); fi
}
_allow() {
  if [[ "$RC" == 0 && -z "$OUT" ]]; then echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — expected exit 0 + silent, got rc=$RC"; echo "     output: ${OUT:0:300}"; FAILED=$((FAILED + 1)); fi
}
_has() {
  if [[ "$OUT" == *"$2"* ]]; then echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — reason lacks: $2"; echo "     output: ${OUT:0:300}"; FAILED=$((FAILED + 1)); fi
}

_D=$(mktemp -d)
[[ -n "$_D" && -d "$_D" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — the enrolled/declared/solo fixtures below cannot be built"; exit 1; }
trap 'rm -rf "$_D"' EXIT

_mk() {  # _mk <dir> — main: c1 → c2 (a.txt); branch `other` at c2
  git init -q -b main "$1" 2>/dev/null
  git -C "$1" -c user.email=p@p -c user.name=p commit -q --allow-empty -m c1 2>/dev/null
  printf 'a\n' > "$1/a.txt"; git -C "$1" add a.txt
  git -C "$1" -c user.email=p@p -c user.name=p commit -q -m c2 2>/dev/null
  git -C "$1" branch other
}
_mk "$_D/enr";  git -C "$_D/enr" config reftxn.enrolled true            # enrolled, not declared (barca / hooks shape)
_mk "$_D/decl"; mkdir -p "$_D/decl/.planning"; printf '{"shared_primary": true}\n' > "$_D/decl/.planning/config.json"
_mk "$_D/legacy"; mkdir -p "$_D/legacy/.planning"; printf '{"primary_must_stay_on_main": true}\n' > "$_D/legacy/.planning/config.json"
_mk "$_D/solo"
git -C "$_D/enr" worktree add -q "$_D/lane" -b lanebr 2>/dev/null
mkdir -p "$_D/norepo"
for _r in enr decl legacy solo lane; do
  [[ "$(git -C "$_D/$_r" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$_D/$_r" && pwd -P)" ]] \
    || { echo "FAIL fixture setup: $_D/$_r did not build as its own git tree"; exit 1; }
done
E="$_D/enr"

echo "--- declined in a shared main checkout (enrolled)"
for c in 'git checkout HEAD~1' 'git checkout other' 'git checkout --detach' 'git checkout -f' \
         'git checkout -f main' 'git checkout refs/heads/main' 'git checkout HEAD~1 --' 'git checkout nosuch' \
         'git checkout --end-of-options other' 'git switch other' 'git switch -d HEAD~1' 'git switch --detach' \
         'git switch --discard-changes main' 'git reset --soft HEAD~1' 'git reset --keep HEAD~1' \
         'git reset --mixed HEAD~1' 'git reset HEAD~1' 'git reset HEAD~1 --' 'git -q reset --merge HEAD~1'; do
  _run "$E" "$c"; _block "decline: $c"
done
_run "$E" 'git checkout other'; _has "reason names the move and the current branch" "checkout to branch 'other' (the current branch is 'main')"
_run "$E" 'git checkout other'; _has "reason offers the lane route" "git worktree add -b <branch> <dir> <rev>"

echo "--- unreadable targets (run-time words)"
for c in 'git reset --mixed "$PARENT"' 'git reset $a' 'git checkout "$C"' 'git checkout -q $(cat /tmp/rev)' \
         'git switch -- "$b"' 'git switch "$b"'; do
  _run "$E" "$c"; _block "decline unreadable: $c"
done
_run "$E" 'git reset --mixed "$PARENT"'; _has "unreadable reason names the word and the rewrite" "target '\$PARENT' is completed at run time"
for c in 'git checkout "$C" -- a.txt' 'git checkout -- "$f"' 'git reset -- "$f"' 'git reset "$C" -- a.txt'; do
  _run "$E" "$c"; _allow "allow path form with an unreadable word: $c"
done

echo "--- allowed in a shared main checkout"
for c in 'git checkout main' 'git switch main' 'git checkout' 'git checkout HEAD' 'git checkout -- a.txt' \
         'git checkout HEAD~1 -- a.txt' 'git checkout HEAD~1 a.txt' 'git checkout a.txt' 'git checkout -p' \
         'git checkout --pathspec-from-file=list' 'git reset' 'git reset -q' 'git reset HEAD' 'git reset main' \
         'git reset HEAD~1 -- a.txt' 'git reset a.txt' 'git reset -p'; do
  _run "$E" "$c"; _allow "allow: $c"
done

echo "--- scope"
_run "$_D/decl" 'git checkout HEAD~1';            _block "declared shared tree (not enrolled): declined"
_run "$_D/legacy" 'git reset --soft HEAD~1';      _block "legacy primary_must_stay_on_main declaration: declined"
_run "$_D/solo" 'git checkout HEAD~1';            _allow "solo repo (neither): allowed"
_run "$_D/solo" 'git reset --soft HEAD~1';        _allow "solo repo reset: allowed"
_run "$_D/solo" 'git switch other';               _allow "solo repo switch: allowed"
_run "$_D/lane" 'git checkout HEAD~1';            _allow "linked worktree of an enrolled repo: allowed"
_run "$_D/lane" 'git reset --soft HEAD~1';        _allow "linked worktree reset: allowed"
_run "$_D/norepo" 'git checkout HEAD~1';          _allow "outside any repo: allowed"
_run "$E" 'git -c reftxn.enrolled=false checkout HEAD~1'; _block "-c reftxn.enrolled=false cannot switch the scope off"
_run "$_D/solo" "git -C $E checkout HEAD~1";      _block "-C into the enrolled primary: declined"
_run "$_D/solo" "cd $E && git reset HEAD~1";      _block "cd into the enrolled primary: declined"
_run "$_D/lane" "git -C $E switch other";         _block "from a lane, -C at the primary: declined"
_run "$_D/solo" 'git reset --hard';               _block "reset --hard keeps its global refusal (solo repo)"

echo "--- history operands"
git -C "$_D/decl" checkout -q other 2>/dev/null; git -C "$_D/decl" checkout -q main 2>/dev/null
_run "$_D/decl" 'git checkout -';                 _block "checkout - (previous branch 'other'): declined"
git -C "$_D/legacy" checkout -q other 2>/dev/null; git -C "$_D/legacy" checkout -q main 2>/dev/null
git -C "$_D/legacy" checkout -q other 2>/dev/null
_run "$_D/legacy" 'git checkout -';               _allow "checkout - back to main: allowed"
git -C "$_D/legacy" checkout -q main 2>/dev/null

echo "--- mutant control: arms that skip the rule allow the decline cells"
MUT="$_D/guard-mutant.sh"
sed -e 's/{ _tm_judge checkout "\$i"; return \$?; }/return 0/' \
    -e 's/{ _tm_judge switch "\$i"; return \$?; }/return 0/' \
    -e 's/{ _tm_judge reset "\$i"; return \$?; }/return 0/' \
    -e 's/_tm_judge reset "\$i" || return 1/:/' "$HOOK" > "$MUT"
if [[ $(grep -c '_tm_judge \(checkout\|switch\|reset\) "\$i"' "$MUT") -ne 0 ]] || cmp -s "$MUT" "$HOOK"; then
  echo "FAIL mutant: the plant missed (the arm lines moved) — control is DEAD"; FAILED=$((FAILED + 1))
else
  # Reset with a literal revision: a run-time one ("$PARENT") is refused by the reset arm's own
  # RESET: EVERY UNKNOWN ARGUMENT rule (2026-10-31) whether or not this rule runs.
  for c in 'git checkout HEAD~1' 'git switch other' 'git reset --mixed HEAD~1' 'git checkout -f'; do
    _run_with "$MUT" "$E" "$c"; _allow "mutant allows: $c"
  done
fi

echo ""
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]] || { echo "FAIL: probe-git-tree-move-guard"; exit 1; }
echo "PASS: probe-git-tree-move-guard — $PASSED checks"
