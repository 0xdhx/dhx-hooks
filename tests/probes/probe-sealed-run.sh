#!/bin/bash
# probe-sealed-run.sh
#
# SAFE_FOR_LIVE: yes  (every cell runs against a mktemp fixture "primary" repo; the jail binds over
#                      that fixture's path only, inside a private mount namespace; the delivery folder
#                      is a fixture DHX_GUARDS_HOME; never reads or writes the live repo,
#                      ~/.claude, ~/.ccs or ~/.local/share/dhx-guards)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes
# RUNTIME: ~3s idle (twenty-two runs at ~0.1s each, one of them sleeping 1s; four --trace runs of one cat)
#
# INVARIANT: scripts/sealed-run.sh runs a command against EXACTLY a candidate's bytes, at the
# primary's real path (2026-10-31, commit-tier arc step 1):
#   (a) a break planted only in the candidate is what the command sees — the jail's copy of the
#       file carries the plant and the primary's copy does not;
#   (b) a dirty edit only in the primary's worktree does not leak into the jail;
#   (c) with --trace, a successful open that reaches files outside the candidate exits 3 and names the
#       path: through a second mount of the primary (--escape-root), and through a symlink into it
#       (judged by its resolved target); a read of the candidate at the real path, and a read through
#       the delivery folder (a candidate view, below), exit 0;
#   (d) the delivery folder (DHX_GUARDS_HOME) is a pinned candidate view inside the run: a changed file
#       reads the candidate's bytes, an added one is present, one only the old deploy has is absent,
#       older deployment folders are hidden, the root files (cutover.tsv) are present, the stamp names
#       the candidate tree and the checksum file verifies, the real folder is untouched, and a deploy
#       repointing `current` during the run does not reach it;
#   (e) HEAD is the base and the index is the candidate, so `git diff --cached HEAD` is the
#       candidate's staged set, and DHX_SEALED_STAGED names a file holding the same set;
#   (f) .planning/, reports/, docs/prompts/ and docs/research/ are absent from the worktree, tests/
#       and plain docs/ are present, and `git status` reports no unstaged change;
#   (g) the primary's objects are read-only: an object written in the jail never lands in the
#       primary's store;
#   (h) git hooks point at the candidate's own scripts/hooks/ at the jail path, and no
#       reference-transaction hook is installed;
#   (i) a missing candidate is a usage refusal (exit 2), and nothing runs;
#   (j) scripts/worktree-tier.sh in a linked worktree under the primary (2026-12-12): a command naming the
#       primary's path reads the worktree's committed bytes, the staged set is every commit of its branch, and
#       the worktree is left clean; an untracked file there, or an edit git status cannot see, is refused by
#       name (exit 2), and so is a current directory in another checkout, nothing run;
#   (k) scripts/lane-gate.py, the per-brief check of a /dhx:quick lane (2026-12-12), never reads green having
#       tested nothing: a hook broken in the lane reds through the probe that names it, and reads green once
#       repaired with the lane left clean; a path no probe names runs the whole tier and takes its status; a
#       probe run that counted no probe is red; a slow probe is left to the tier only when another probe covers
#       the path. A change under a folder the jail never holds runs nothing and says so.
#
# Backs: docs/decisions.md 2026-10-31 "sealed-run.sh: a same-path jail runs a command against a
#        candidate's exact bytes"; launcher docs/prompts/2026-10-21-hooks-commit-tier-design-prompt.md
#        step 1; reports/2026-10-22-commit-tier-design-round/README.md findings 1, 4, 7, 8.
#        (j): docs/decisions.md 2026-12-12 "The hermetic tier can test a linked worktree".
#        (k): docs/decisions.md 2026-12-12 "A light per-brief check for /dhx:quick lanes".
#
# DHX_PROBE_SEALED_RUN=<path> runs the cells against a candidate runner (AGENTS.md: probe the scratch
# copy before the mv); DHX_PROBE_WORKTREE_TIER=<path> does the same for (j), DHX_PROBE_LANE_GATE=<path> for (k).
# Red before the change: the runner does not exist, so every cell fails.
#
# Run: bash tests/probes/probe-sealed-run.sh
#
# CC-STDERR-EXEMPT: spawns no Claude Code child; every capture is the runner's output over a fixture repo.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
RUNNER="${DHX_PROBE_SEALED_RUN:-$REPO_DIR/scripts/sealed-run.sh}"
WTIER="${DHX_PROBE_WORKTREE_TIER:-$REPO_DIR/scripts/worktree-tier.sh}"
LGATE="${DHX_PROBE_LANE_GATE:-$REPO_DIR/scripts/lane-gate.py}"
PASS=0
FAIL=0
assert() {
  if [[ "$2" == "true" ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi
}
# Static command words only (the fixture-builder lint treats a function that runs "$@" as a builder).
tt() { if test "$@"; then echo true; else echo false; fi; }
tg() { if grep "$@"; then echo true; else echo false; fi; }
tc() { if cmp "$@"; then echo true; else echo false; fi; }

unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
ROOT=$(mktemp -d -t probe-sealed-run.XXXXXX) || { echo "FAIL fixture setup: mktemp"; exit 1; }
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT
# Fixture delivery folder: current -> d1 (an "old deploy" holding h.sh and gone.sh), an older d0, cutover.tsv.
DD="$ROOT/guards"; export DHX_GUARDS_HOME="$DD"
mkdir -p "$DD/d1/dhx" "$DD/d0/dhx"
echo 'echo deployed; exit 0' > "$DD/d1/dhx/h.sh"
echo 'old' > "$DD/d1/dhx/gone.sh"
echo 'older' > "$DD/d0/dhx/h.sh"
echo 'cutover' > "$DD/cutover.tsv"
ln -s d1 "$DD/current"

# ----- fixture primary -----
P="$ROOT/primary"
g() { git -C "$P" -c user.name=probe -c user.email=probe@invalid -c commit.gpgsign=false "$@"; }
mkdir -p "$P"/{dhx,tests/probes,docs/prompts,docs/research,.planning,reports,scripts/hooks}
git init -q -b main "$P"
echo 'echo clean; exit 0' > "$P/dhx/h.sh"
echo 'x' > "$P/tests/probes/t.txt"
echo 'x' > "$P/docs/plain.md"
for d in docs/prompts docs/research .planning reports; do echo x > "$P/$d/f.md"; done
printf '#!/bin/bash\nexit 0\n' > "$P/scripts/hooks/pre-commit"
printf '#!/bin/bash\nexit 0\n' > "$P/scripts/hooks/commit-msg"
chmod +x "$P/scripts/hooks/"*
g add -A && g commit -q -m base || { echo "FAIL fixture setup: base commit"; exit 1; }
BASE=$(g rev-parse HEAD)
echo 'echo plant; exit 1' > "$P/dhx/h.sh"
echo 'new' > "$P/dhx/added.sh"
g add -A && g commit -q -m candidate || { echo "FAIL fixture setup: candidate commit"; exit 1; }
CAND=$(g rev-parse HEAD)
CTREE=$(g rev-parse "HEAD^{tree}")
g reset -q --hard "$BASE"            # the primary sits at the base, clean
run() { bash "$RUNNER" --primary "$P" "$@"; }

[[ -f "$RUNNER" ]] || echo "(runner $RUNNER missing — every cell below is red)"

# (a) planted break visible in the jail only
OUT=$(run --tree "$CTREE" --base "$BASE" -- bash "$P/dhx/h.sh" 2>&1); RC=$?
assert "(a) the command ran the candidate's planted file (rc 1, 'plant')" "$(tt "$RC" -eq 1 -a "$OUT" = plant)"
assert "(a) the primary's own copy is unchanged" "$(tg -q clean "$P/dhx/h.sh")"

# (b) dirty primary does not leak
echo 'echo dirty; exit 7' > "$P/dhx/h.sh"
OUT=$(run --tree "$BASE" --base "$BASE" -- bash "$P/dhx/h.sh" 2>&1); RC=$?
assert "(b) a dirty primary edit does not reach the jail (rc 0, 'clean')" "$(tt "$RC" -eq 0 -a "$OUT" = clean)"
g checkout -q -- dhx/h.sh

# (c) a read outside the candidate is failed under --trace; a read of the candidate is not
A="$ROOT/alias"; mkdir -p "$A"
R="$ROOT/esc.txt"
ln -s "$A/dhx/h.sh" "$ROOT/via-link"
if command -v strace >/dev/null 2>&1 && command -v bwrap >/dev/null 2>&1; then
  OUT=$(bwrap --dev-bind / / --bind "$P" "$A" -- bash "$RUNNER" --primary "$P" --commit "$CAND" \
        --trace "$R" --escape-root "$A" -- cat "$A/dhx/h.sh" 2>&1); RC=$?
  assert "(c) an open through a second mount of the primary exits 3" "$(tt "$RC" -eq 3)"
  assert "(c) the report names the path" "$(tg -qF "[ESCAPE] (runner) — $A/dhx/h.sh" "$R")"
  OUT=$(bwrap --dev-bind / / --bind "$P" "$A" -- bash "$RUNNER" --primary "$P" --commit "$CAND" \
        --trace "$R" --escape-root "$A" -- cat "$ROOT/via-link" 2>&1); RC=$?
  assert "(c) an open through a symlink INTO the second mount exits 3 (judged by its target)" "$(tt "$RC" -eq 3)"
  OUT=$(bwrap --dev-bind / / --bind "$P" "$A" -- bash "$RUNNER" --primary "$P" --commit "$CAND" \
        --trace "$R" --escape-root "$A" -- cat "$P/dhx/h.sh" 2>&1); RC=$?
  assert "(c) a read of the candidate at the real path exits 0" "$(tt "$RC" -eq 0)"
  OUT=$(run --commit "$CAND" --trace "$R" -- cat "$DD/current/dhx/h.sh" 2>&1); RC=$?
  assert "(c) a read through the delivery folder is a candidate read under --trace (exit 0)" "$(tt "$RC" -eq 0)"
else
  assert "(c) strace and bwrap are installed (read-tracing needs both)" false
fi

# (d) the delivery folder is a pinned candidate view
OUT=$(run --commit "$CAND" -- bash -c '
  cat "$1/current/dhx/h.sh"
  [ -f "$1/current/dhx/added.sh" ] && echo added:y || echo added:n
  [ -e "$1/current/dhx/gone.sh" ] && echo gone:y || echo gone:n
  [ -e "$1/d0" ] && echo older:y || echo older:n
  [ -f "$1/cutover.tsv" ] && echo cutover:y || echo cutover:n
  sed -n "s/^sha=//p" "$1/current/.dhx-deploy"
  (cd "$1/current" && sha256sum --quiet --strict -c .dhx-deploy.sha256 >/dev/null 2>&1 \
    && [ "$(find . -type f ! -name .dhx-deploy.sha256 | wc -l)" = "$(wc -l < .dhx-deploy.sha256)" ]) && echo sums:ok || echo sums:bad
' _ "$DD" 2>&1)
assert "(d) a changed file reads the candidate's bytes" "$(tt "$(sed -n 1p <<<"$OUT")" = 'echo plant; exit 1')"
assert "(d) a file the candidate adds is present" "$(tg -qx added:y <<<"$OUT")"
assert "(d) a file only the old deploy has is absent" "$(tg -qx gone:n <<<"$OUT")"
assert "(d) older deployment folders are hidden" "$(tg -qx older:n <<<"$OUT")"
assert "(d) the delivery root files (cutover.tsv) are present" "$(tg -qx cutover:y <<<"$OUT")"
assert "(d) the stamp names the candidate tree" "$(tg -qx "$CTREE" <<<"$OUT")"
assert "(d) the checksum file verifies the view's content, file count included" "$(tg -qx sums:ok <<<"$OUT")"
assert "(d) the real delivery folder is untouched" "$(tt "$(readlink "$DD/current")" = d1 -a -f "$DD/d1/dhx/gone.sh")"
( sleep 0.3; ln -sfn d0 "$DD/current" ) &
OUT=$(run --commit "$CAND" -- bash -c 'sleep 1; cat "$1/current/dhx/h.sh"' _ "$DD" 2>&1)
wait
assert "(d) a deploy repointing current during the run does not reach it" "$(tt "$OUT" = 'echo plant; exit 1')"
ln -sfn d1 "$DD/current"

# (e) HEAD = base, index = candidate, staged set exported
OUT=$(run --commit "$CAND" -- bash -c 'git rev-parse HEAD; git diff --cached --name-only HEAD | tr "\n" " "; echo; tr "\n" " " < "$DHX_SEALED_STAGED"' 2>&1)
assert "(e) HEAD in the jail is the base" "$(tt "$(sed -n 1p <<<"$OUT")" = "$BASE")"
assert "(e) git diff --cached HEAD is the candidate's staged set" "$(tt "$(sed -n 2p <<<"$OUT")" = "dhx/added.sh dhx/h.sh ")"
assert "(e) DHX_SEALED_STAGED holds the same set" "$(tt "$(sed -n 3p <<<"$OUT")" = "dhx/added.sh dhx/h.sh ")"

# (f) excluded folders, kept folders, clean status
OUT=$(run --commit "$CAND" -- bash -c 'for d in .planning reports docs/prompts docs/research tests docs; do [ -e "$d" ] && echo "$d:y" || echo "$d:n"; done | tr "\n" " "; echo; git status --porcelain | wc -l' 2>&1)
assert "(f) the four non-code folders are absent; tests/ and docs/ are present" \
  "$(tg -qF '.planning:n reports:n docs/prompts:n docs/research:n tests:y docs:y' <<<"$OUT")"
assert "(f) git status reports nothing outside the staged set" "$(tt "$(tail -1 <<<"$OUT")" = 2)"

# (g) objects written in the jail stay out of the primary
OBJ=$(run --commit "$CAND" -- bash -c 'echo sealed-probe-object | git hash-object -w --stdin' 2>/dev/null)
assert "(g) an object written in the jail is not in the primary's store" \
  "$(tt -n "$OBJ" -a ! -e "$P/.git/objects/${OBJ:0:2}/${OBJ:2}")"

# (h) git hooks
OUT=$(run --commit "$CAND" -- bash -c 'readlink .git/hooks/pre-commit; readlink .git/hooks/commit-msg; [ -e .git/hooks/reference-transaction ] && echo reftxn || echo none' 2>&1)
assert "(h) pre-commit and commit-msg point at the candidate's scripts/hooks at the jail path" \
  "$(tt "$(sed -n 1,2p <<<"$OUT" | tr '\n' ' ')" = "$P/scripts/hooks/pre-commit $P/scripts/hooks/commit-msg ")"
assert "(h) no reference-transaction hook" "$(tt "$(sed -n 3p <<<"$OUT")" = none)"

# (i) usage refusal
OUT=$(run -- bash -c 'touch "$0"' "$ROOT/ran" 2>&1); RC=$?
assert "(i) no candidate: exit 2 and the command never ran" "$(tt "$RC" -eq 2 -a ! -e "$ROOT/ran")"

# (j) the worktree command: the primary's path holds the worktree's commit, and nothing else is accepted
WL="$P/.claude/worktrees/lane"
g worktree add -q -b lane "$WL" "$BASE" || { echo "FAIL fixture setup: worktree add"; exit 1; }
cp "$RUNNER" "$WL/scripts/sealed-run.sh"; cp "$WTIER" "$WL/scripts/worktree-tier.sh"
echo 'echo lane; exit 5' > "$WL/dhx/h.sh"
git -C "$WL" add -A && git -C "$WL" -c user.name=probe -c user.email=probe@invalid -c commit.gpgsign=false commit -q -m lane \
  || { echo "FAIL fixture setup: lane commit"; exit 1; }
OUT=$(cd "$WL" && bash scripts/worktree-tier.sh -- bash "$P/dhx/h.sh" 2>/dev/null); RC=$?
assert "(j) the primary's path reads the worktree's commit (rc 5, 'lane'); the primary's file does not change" \
  "$(tt "$RC" -eq 5 -a "$OUT" = lane -a "$(cat "$P/dhx/h.sh")" = 'echo clean; exit 0')"
git -C "$WL" -c user.name=probe -c user.email=probe@invalid -c commit.gpgsign=false commit -q --allow-empty -m later \
  || { echo "FAIL fixture setup: second lane commit"; exit 1; }
OUT=$(cd "$WL" && bash scripts/worktree-tier.sh -- bash -c 'git rev-parse HEAD; tr "\n" " " < "$DHX_SEALED_STAGED"' 2>/dev/null)
assert "(j) the base is where the branch left the primary, so the staged set spans both its commits" \
  "$(tt "$(sed -n 1p <<<"$OUT")" = "$BASE" -a "$(sed -n 2p <<<"$OUT")" = "dhx/h.sh scripts/sealed-run.sh scripts/worktree-tier.sh ")"
assert "(j) the worktree is left clean" "$(tt -z "$(git -C "$WL" status --porcelain --untracked-files=all)")"
OUT=$(cd "$P" && bash "$WL/scripts/worktree-tier.sh" -- touch "$ROOT/ran" 2>&1); RC=$?
assert "(j) a current directory in another checkout is refused for that reason, nothing run" \
  "$(tt "$RC" -eq 2 -a ! -e "$ROOT/ran" -a "$(grep -cF "current directory is in $P;" <<<"$OUT")" = 1)"
git -C "$WL" update-index --skip-worktree dhx/h.sh; echo 'echo hidden; exit 6' > "$WL/dhx/h.sh"
OUT=$(cd "$WL" && bash scripts/worktree-tier.sh -- touch "$ROOT/ran" 2>&1); RC=$?
assert "(j) an edit git status does not report (skip-worktree) is refused by name, nothing run" \
  "$(tt "$RC" -eq 2 -a ! -e "$ROOT/ran" -a "$(grep -cx 'S dhx/h.sh' <<<"$OUT")" = 1)"
echo x > "$WL/dhx/untracked.sh"
OUT=$(cd "$WL" && bash scripts/worktree-tier.sh -- touch "$ROOT/ran" 2>&1); RC=$?
assert "(j) with an untracked file beside it, one refusal names both, nothing run" \
  "$(tt "$RC" -eq 2 -a ! -e "$ROOT/ran" -a "$(grep -cxE 'S dhx/h.sh|[?][?] dhx/untracked.sh' <<<"$OUT")" = 2)"

# (k) the lane check. The runner and the tier are stand-ins: what is under test is which probes are picked, that the
# lane's bytes are the ones judged, and that nothing picked never reads green. The primary gets the tools first, so a
# lane's own change is the only change.
cp "$RUNNER" "$P/scripts/sealed-run.sh"; cp "$WTIER" "$P/scripts/worktree-tier.sh"; cp "$LGATE" "$P/scripts/lane-gate.py"
cat > "$P/scripts/run-probes.sh" <<'STUB'
while [ $# -gt 0 ]; do [ "$1" = --only ] && n="$2"; shift; done
[ "$n" = probe-mute.sh ] && exit 0
if bash "tests/probes/$n"; then echo "Probes: 1 passed, 0 failed"; else echo "Probes: 0 passed, 1 failed"; exit 1; fi
STUB
echo 'echo WHOLE-TIER; exit 7' > "$P/scripts/tier-run.sh"
TAG='# SAFE_FOR_LIVE: yes'
printf '%s\nbash "%s/dhx/h.sh"\n' "$TAG" "$P" > "$P/tests/probes/probe-any.sh"
printf '%s\n: h.sh lone.sh\n' "$TAG" > "$P/tests/probes/probe-bash-scope-guard.sh"
printf '%s\n# a comment names orphan.sh\n: mute.txt\n' "$TAG" > "$P/tests/probes/probe-mute.sh"
g add -- dhx scripts tests && g commit -q -m tools || { echo "FAIL fixture setup: tools commit"; exit 1; }
KL="$P/.claude/worktrees/klane"
g worktree add -q -b klane "$KL" main || { echo "FAIL fixture setup: worktree add (k)"; exit 1; }
kc() { git -C "$KL" add -A && git -C "$KL" -c user.name=probe -c user.email=probe@invalid -c commit.gpgsign=false commit -q -m k; }
kgate() { (cd "$KL" && SUITE_QUEUE=off python3 -I scripts/lane-gate.py 2>/dev/null); }
echo x > "$KL/.planning/new.md"; kc || { echo "FAIL fixture setup: (k) planning commit"; exit 1; }
OUT=$(kgate); RC=$?
assert "(k) a change only under .planning/ runs nothing, says so by path, and exits 0" \
  "$(tt "$RC" -eq 0 -a "$(grep -cE 'nothing to run for .planning/new.md| 0 probe.s. to run' <<<"$OUT")" = 2)"
echo 'echo broken; exit 3' > "$KL/dhx/h.sh"; kc || { echo "FAIL fixture setup: (k) break commit"; exit 1; }
OUT=$(kgate); RC=$?
assert "(k) a hook broken in the lane alone is red, by the probe that names it" \
  "$(tt "$RC" -eq 1 -a "$(grep -cE '1 failed: probe-any.sh;' <<<"$OUT")" = 1 -a "$(cat "$P/dhx/h.sh")" = 'echo clean; exit 0')"
assert "(k) the slow probe also named for that path is left to the tier, by name" \
  "$(tg -qF 'left to the full tier: probe-bash-scope-guard.sh' <<<"$OUT")"
echo 'echo mended; exit 0' > "$KL/dhx/h.sh"; echo x > "$KL/dhx/lone.sh"; kc || { echo "FAIL fixture setup: (k) mend commit"; exit 1; }
OUT=$(kgate); RC=$?
assert "(k) mended, it is green; the slow probe runs when it alone covers a path; the lane is left clean" \
  "$(tt "$RC" -eq 0 -a "$(grep -cF '2 passed, 0 failed; 0 left' <<<"$OUT")" = 1 -a -z "$(git -C "$KL" status --porcelain --untracked-files=all)")"
echo x > "$KL/dhx/mute.txt"; kc || { echo "FAIL fixture setup: (k) mute commit"; exit 1; }
OUT=$(kgate); RC=$?
assert "(k) a probe run that counted no probe is red" "$(tt "$RC" -eq 1 -a "$(grep -cF '1 failed: probe-mute.sh;' <<<"$OUT")" = 1)"
echo x > "$KL/dhx/orphan.sh"; kc || { echo "FAIL fixture setup: (k) orphan commit"; exit 1; }
OUT=$(kgate); RC=$?
assert "(k) a path only a comment names runs the whole tier and takes its status" \
  "$(tt "$RC" -eq 7 -a "$(grep -cE 'UNMAPPED dhx/orphan.sh|^WHOLE-TIER' <<<"$OUT")" = 2)"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
