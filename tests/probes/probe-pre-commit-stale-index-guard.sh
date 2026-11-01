#!/usr/bin/env bash
# tests/probes/probe-pre-commit-stale-index-guard.sh — PORT of
# ~/repos/skills/tests/probe-pre-commit-stale-index-guard.sh, plus two cells only a port needs.
#
# Regression probe for the stale shared-index residue guard:
#   scripts/hooks/pre-commit                            (run-parts dispatcher)
#   scripts/hooks/pre-commit.d/01-stale-index-guard.sh  (the leaf under test — a PORT; the body
#                                                        below `set -uo pipefail` is the skills one)
#
# Backs: docs/decisions.md 2026-10-15 stale-index guard port row.
# Contract (skills ruling): ~/repos/skills/docs/decisions/2026-10-15-stale-index-guard-and-recipe-heal.md
# Design record: ~/repos/cross-repo/docs/research/2026-10-14-stale-shared-index-residue.md
#
# WHY THIS PROBE EXISTS. The leaf is the only thing that stops a whole-index commit (bare, -a, -i)
# from committing the residue a private-index landing left in this shared tree's index, which
# reverts the landed commits. It is also the only thing that reds if the leaf starts refusing a
# legitimate flow — and a wrong refusal here blocks every session committing in this tree.
#
# Cells:
#   PARITY  — the body below `set -uo pipefail` must equal the skills canonical on skills `main`
#             (committed bytes, not the shared worktree a skills peer may be mid-edit in). Any
#             difference is RED: the fix is a re-port, or a canonical change first. A missing
#             canonical is RED too — parity that cannot be checked is not established.
#   WIRING  — a `git clone --shared` of THIS repo running its REAL committed chain (05- through
#             90-) with the worktree leaf dropped in: planted residue refuses a bare commit at 01-
#             before 05- runs; `git commit -- <other>` and the exact-path override pass the whole
#             chain (a 99- sentinel leaf proves the chain reached its end).
#   the rest — the skills probe's cells, verbatim in substance: residue forms, scoped immunity,
#             revert flows, false-negative shapes, exact-path override, non-goals, the landing
#             recipe's private-index hook run, awkward names, fail-open, real-history cost, and
#             three MUTATION CONTROLS that each remove one predicate clause.
#
# How to run: bash tests/probes/probe-pre-commit-stale-index-guard.sh
#
# SAFE_FOR_LIVE: yes   (every commit lands in a mktemp fixture or a mktemp `git clone --shared`
#                       of this repo; the live repo is only read — `git log`, `rev-parse`, a
#                       read-tree into a mktemp index — and ~/repos/skills is only read via
#                       `git show main:<leaf>`)
# RUNTIME: ~10s with no outstanding RED commit; see SUITE_TIMEOUT
# SUITE_TIMEOUT: 90  (2026-10-22: the two WIRING commits that pass the whole real chain each run
#                     check #8e, which re-runs the roster of every RED commit in the last 7 days.
#                     With one outstanding red probe that runs to its own 15 s bound
#                     (probe-run-probes-bounds.sh, between its RED and GREEN commits) this probe
#                     took 40-41 s, measured twice, so the 30 s default timed it out)

set -euo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
PROBE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$PROBE_DIR/../.." && pwd)
SKILLS_REPO="${DHX_SKILLS_REPO:-$HOME/repos/skills}"
# A suite run inside a real `git commit` would hand the fixture's git the OUTER commit's index.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR DHX_STALE_INDEX_OK

LEAF="scripts/hooks/pre-commit.d/01-stale-index-guard.sh"
for f in scripts/hooks/pre-commit "$LEAF"; do
  [ -f "$REPO_ROOT/$f" ] || { echo "FAIL: $REPO_ROOT/$f not found" >&2; exit 1; }
done
[ -x "$REPO_ROOT/$LEAF" ] || { echo "FAIL: $LEAF is not executable — the dispatcher skips it" >&2; exit 1; }

BASE=$(mktemp -d) || { echo "FATAL: mktemp failed" >&2; exit 99; }
trap 'rm -rf "$BASE"' EXIT
ERR="$BASE/stderr"

FAILED=0; N=0
note() { printf '  %s\n' "$*"; }
check() { N=$((N + 1)); if [ "$1" = "$2" ]; then note "ok   — $3"; else note "FAIL — $3 (expected rc=$1, got rc=$2)"; FAILED=$((FAILED + 1)); fi; }
check_has() { N=$((N + 1)); if grep -qF -- "$2" "$1"; then note "ok   — $3"; else note "FAIL — $3 (missing: $2)"; FAILED=$((FAILED + 1)); fi; }
check_lacks() { N=$((N + 1)); if grep -qF -- "$2" "$1"; then note "FAIL — $3 (unexpectedly present: $2)"; FAILED=$((FAILED + 1)); else note "ok   — $3"; fi; }
fail() { N=$((N + 1)); note "FAIL — $*"; FAILED=$((FAILED + 1)); }
pass() { N=$((N + 1)); note "ok   — $*"; }

body_of() { # body_of FILE — from the first `set -uo pipefail` line to EOF
  awk 'f || /^set -uo pipefail$/ { f = 1; print }' "$1"
}

echo "--- PARITY: the ported body is byte-identical to the skills canonical on main"
CANON="$BASE/canonical"
if git -C "$SKILLS_REPO" show "main:$LEAF" > "$CANON" 2>/dev/null && [ -s "$CANON" ]; then
  body_of "$CANON" > "$BASE/canon.body"; body_of "$REPO_ROOT/$LEAF" > "$BASE/port.body"
  if [ ! -s "$BASE/canon.body" ] || [ ! -s "$BASE/port.body" ]; then
    fail "PARITY: a \`set -uo pipefail\` line is missing from the canonical or the port — no body to compare"
  elif cmp -s "$BASE/canon.body" "$BASE/port.body"; then
    pass "PARITY: body below \`set -uo pipefail\` matches skills main:$LEAF ($(wc -l < "$BASE/port.body") lines)"
  else
    fail "PARITY: the port's body DIFFERS from skills main:$LEAF — re-port it (a body change lands in skills first):"
    diff "$BASE/canon.body" "$BASE/port.body" > "$BASE/parity.diff" || true
    sed -n '1,20s/^/        /p' "$BASE/parity.diff"
  fi
  # Positive control on the comparator itself: one changed body byte must read as a difference.
  sed '$ s/exit 1$/exit 2/' "$BASE/port.body" > "$BASE/port.mut"
  if cmp -s "$BASE/port.body" "$BASE/port.mut"; then fail "PARITY control: the mutation did not plant (last line moved)"
  elif cmp -s "$BASE/canon.body" "$BASE/port.mut"; then fail "PARITY control: a one-byte body change still compared equal"
  else pass "PARITY control: a one-byte body change is detected"; fi
else
  fail "PARITY: cannot read the canonical (git -C $SKILLS_REPO show main:$LEAF) — parity unproven"
fi

# mk NAME [leaf-source] — fresh repo with a, b, c tracked and 3 commits of history on a
mk() {
  R="$BASE/$1"; local src="${2:-$REPO_ROOT/$LEAF}"
  git init -q -b main "$R"
  git -C "$R" config user.email probe@example.invalid; git -C "$R" config user.name probe
  git -C "$R" config commit.gpgsign false; git -C "$R" config maintenance.auto false
  git -C "$R" config core.hooksPath "$R/.git/hooks"     # isolate from any fleet dispatcher
  mkdir -p "$R/scripts/hooks/pre-commit.d"
  cp "$REPO_ROOT/scripts/hooks/pre-commit" "$R/scripts/hooks/pre-commit"
  cp "$src" "$R/scripts/hooks/pre-commit.d/01-stale-index-guard.sh"
  chmod +x "$R/scripts/hooks/pre-commit" "$R/scripts/hooks/pre-commit.d/01-stale-index-guard.sh"
  ln -sf "$R/scripts/hooks/pre-commit" "$R/.git/hooks/pre-commit"
  printf 'scripts/\n' > "$R/.git/info/exclude"
  printf 'a1\n' > "$R/a.txt"; printf 'b1\n' > "$R/b.txt"; printf 'c1\n' > "$R/c.txt"
  git -C "$R" add -A; git -C "$R" commit -qm c1 --no-verify
  printf 'a2\n' > "$R/a.txt"; git -C "$R" commit -qam c2 --no-verify
  printf 'a3\n' > "$R/a.txt"; git -C "$R" commit -qam c3 --no-verify
}
# land OP... — a private-index landing of the CURRENT disk state of the named paths (a path absent
# from disk lands as a removal). The shared .git/index is never written: that is the residue.
land() {
  local idx="$R/.git/index.land.$$" p old new
  old=$(git -C "$R" rev-parse HEAD)
  ( cd "$R"; export GIT_INDEX_FILE="$idx"
    git read-tree "$old"
    for p in "$@"; do
      if [ -e "$p" ] || [ -L "$p" ]; then git update-index --add --chmod=-x -- "$p" >/dev/null
        [ -x "$p" ] && [ ! -L "$p" ] && git update-index --chmod=+x -- "$p"
      else git update-index --force-remove -- "$p"; fi
    done
    new=$(git commit-tree "$(git write-tree)" -p "$old" -m "land $*")
    git update-ref HEAD "$new" "$old" )
  rm -f "$idx"
}
# commit_run [git-commit-args...] — a real commit from the shared index; rc in COMMIT_RC
commit_run() {
  set +e; git -C "$R" commit -q -m probe "$@" >/dev/null 2>"$ERR"; COMMIT_RC=$?; set -e
}
peer_add() { printf 'peer\n' > "$R/q.txt"; git -C "$R" add -- q.txt; }

echo "--- WIRING: this repo's real chain, in a scratch clone"
R="$BASE/clone"
if git -c core.hooksPath=/nonexistent clone -q --shared "$REPO_ROOT" "$R" 2>"$ERR" && [ -f "$R/scripts/hooks/pre-commit" ]; then
  git -C "$R" config user.email probe@example.invalid; git -C "$R" config user.name probe
  git -C "$R" config commit.gpgsign false; git -C "$R" config maintenance.auto false
  git -C "$R" config core.hooksPath "$R/.git/hooks"     # the clone's own chain, not the fleet dispatcher
  ln -sf "$R/scripts/hooks/pre-commit" "$R/.git/hooks/pre-commit"
  cp "$REPO_ROOT/$LEAF" "$R/$LEAF"; chmod +x "$R/$LEAF"  # the worktree leaf under test
  SENT="$BASE/chain-reached-end"
  printf '#!/bin/sh\n: > "%s"\n' "$SENT" > "$R/scripts/hooks/pre-commit.d/99-probe-sentinel.sh"
  chmod +x "$R/scripts/hooks/pre-commit.d/99-probe-sentinel.sh"
  printf '%s\n' "$LEAF" scripts/hooks/pre-commit.d/99-probe-sentinel.sh >> "$R/.git/info/exclude"
  WP=$(git -C "$R" ls-files -- AGENTS.md)
  if [ "$WP" = AGENTS.md ]; then
    printf 'landed by the probe\n' >> "$R/AGENTS.md"; land AGENTS.md
    printf 'peer\n' > "$R/peer.txt"; git -C "$R" add -- peer.txt
    rm -f "$SENT"; commit_run
    check 1 "$COMMIT_RC" "WIRING: a bare commit carrying planted residue (AGENTS.md, landed via a private index) is refused"
    check_has "$ERR" "pre-commit: blocked by 01-stale-index-guard.sh (exit 1)" "WIRING: ...by 01- through the real dispatcher"
    check_has "$ERR" "(a) AGENTS.md" "WIRING: ...naming the residue path"
    [ ! -e "$SENT" ] && pass "WIRING: ...before any later leaf ran (05-'s probe tier never started)" \
      || fail "WIRING: the chain ran past 01- on a refused candidate"
    rm -f "$SENT"; commit_run -- peer.txt
    check 0 "$COMMIT_RC" "WIRING: git commit -- <other path> passes the whole real chain"
    [ -e "$SENT" ] && pass "WIRING: ...and the chain reached its end (99- sentinel ran)" || fail "WIRING: the scoped commit never reached the end of the chain"
    [ "$(git -C "$R" show HEAD:AGENTS.md | tail -n 1)" = "landed by the probe" ] \
      && pass "WIRING: ...and the landed AGENTS.md edit survived it" || fail "WIRING: the scoped commit reverted the landing"
    printf 'peer2\n' > "$R/peer2.txt"; git -C "$R" add -- peer2.txt
    DHX_STALE_INDEX_OK='AGENTS.mdx' commit_run
    check 1 "$COMMIT_RC" "WIRING: an override naming a near-miss path is still refused"
    rm -f "$SENT"; DHX_STALE_INDEX_OK='AGENTS.md' commit_run
    check 0 "$COMMIT_RC" "WIRING: the exact-path override DHX_STALE_INDEX_OK=AGENTS.md passes the whole real chain"
    [ -e "$SENT" ] && pass "WIRING: ...and the chain reached its end (99- sentinel ran)" || fail "WIRING: the override commit never reached the end of the chain"
  else
    fail "WIRING: AGENTS.md is not tracked in the clone — cannot plant residue"
  fi
else
  fail "WIRING: git clone --shared of $REPO_ROOT failed: $(head -c 300 "$ERR")"
fi

echo "--- the harm forms: residue refused under bare, -a and -i commits"
mk m1; printf 'a4\n' > "$R/a.txt"; land a.txt; peer_add
commit_run
check 1 "$COMMIT_RC" "bare commit with M residue (a.txt staged at an older committed blob) is refused"
check_has "$ERR" "STALE-INDEX GUARD" "...the refusal is attributed to this leaf"
check_has "$ERR" "(a) a.txt" "...and names the residue path under clause (a)"
check_lacks "$ERR" "q.txt" "...and does not name the peer's genuine new file"
check_has "$ERR" "dhx-index-heal --drain" "...names the heal"
check_has "$ERR" "DISCARDS that path's staged entry" "...warns that restore --staged discards a staged entry"
check_has "$ERR" "DHX_STALE_INDEX_OK=" "...names the exact-path override"
[ "$(git -C "$R" show HEAD:a.txt)" = a4 ] && pass "HEAD still carries the landed a4" || fail "the landing was reverted"

mk d1; printf 'n1\n' > "$R/new.txt"; land new.txt; peer_add
commit_run -a
check 1 "$COMMIT_RC" "-a commit with D residue (landed add, still on disk) is refused"
check_has "$ERR" "(b) new.txt" "...naming it under clause (b)"
commit_run -i -- q.txt
check 1 "$COMMIT_RC" "-i commit with D residue is refused"
commit_run --allow-empty
check 1 "$COMMIT_RC" "--allow-empty bare commit with D residue is refused"

echo "--- scoped commits never see residue"
commit_run -- q.txt
check 0 "$COMMIT_RC" "git commit -- <other path> passes (the --only index holds HEAD + q.txt; residue invisible)"
[ -n "$(git -C "$R" ls-tree HEAD -- new.txt)" ] && pass "the landed new.txt survived the peer's commit" || fail "new.txt left HEAD"

echo "--- revert flows are spared by the worktree clause"
mk r1; printf 'a4\n' > "$R/a.txt"; git -C "$R" commit -qam c4 --no-verify
printf 'x1\n' > "$R/x.txt"; git -C "$R" add x.txt; git -C "$R" commit -qm c5 --no-verify
git -C "$R" revert --no-commit HEAD HEAD~1 >/dev/null 2>&1
commit_run
check 0 "$COMMIT_RC" "git revert --no-commit of an edit + an add, then a bare commit, passes (gsd undo.md shape)"
[ "$(git -C "$R" show HEAD:a.txt)" = a3 ] && pass "the revert landed a3 (an older committed blob) as intended" || fail "revert did not land"
git -C "$R" checkout -q HEAD~5 -- a.txt   # c1: a1, older than HEAD's a3
commit_run
check 0 "$COMMIT_RC" "git checkout <old-rev> -- path, then a bare commit, passes (index and disk both old)"

echo "--- false-negative shapes the first-draft predicate missed"
mk mo1; chmod +x "$R/b.txt"; land b.txt; peer_add
commit_run
check 1 "$COMMIT_RC" "mode-only residue (landed chmod +x; shared index still 100644) is refused"
check_has "$ERR" "(a) b.txt" "...naming b.txt"

mk de1; printf 'n1\n' > "$R/new.txt"; land new.txt; printf 'n2 edited after landing\n' > "$R/new.txt"; peer_add
commit_run
check 1 "$COMMIT_RC" "D residue whose path was EDITED after landing (disk != HEAD) is refused"

mk rn1; git -C "$R" mv b.txt b2.txt; git -C "$R" restore --staged -- b.txt b2.txt 2>/dev/null || git -C "$R" reset -q -- b.txt b2.txt
land b.txt b2.txt; peer_add
commit_run
check 1 "$COMMIT_RC" "a landed RENAME (old path left as A, new path as D) is refused"
check_has "$ERR" "(a) b.txt" "...the old path is named under (a) — it is not on disk"
check_has "$ERR" "(b) b2.txt" "...the new path is named under (b)"

mk dl1; rm "$R/c.txt"; land c.txt; peer_add
commit_run
check 1 "$COMMIT_RC" "a landed DELETION (path left staged as A, absent from disk) is refused"

echo "--- the override is exact-path only"
mk ov1; printf 'n1\n' > "$R/n1.txt"; printf 'n2\n' > "$R/n2.txt"; land n1.txt n2.txt; peer_add
DHX_STALE_INDEX_OK='n1.txt' commit_run
check 1 "$COMMIT_RC" "an override naming ONE of two residue paths still refuses"
check_lacks "$ERR" "(b) n1.txt" "...and no longer names the overridden path"
check_has "$ERR" "(b) n2.txt" "...but still names the other"
for ov in '*' 'n*.txt' '1' 'all' 'n1.tx' './n1.txt' 'n1.txt n2.txt'; do
  DHX_STALE_INDEX_OK="$ov" commit_run
  check 1 "$COMMIT_RC" "DHX_STALE_INDEX_OK='$ov' clears nothing"
done
DHX_STALE_INDEX_OK='n2.txt:n1.txt' commit_run
check 0 "$COMMIT_RC" "naming both paths (colon-separated) lets the commit through"

echo "--- what the leaf leaves alone"
mk ok1; printf 'brand new\n' > "$R/fresh.txt"; git -C "$R" add fresh.txt
printf 'a4\n' > "$R/a.txt"; git -C "$R" add a.txt
commit_run
check 0 "$COMMIT_RC" "a peer's genuine new file and a genuine edit pass"
git -C "$R" rm -q b.txt; commit_run
check 0 "$COMMIT_RC" "an ordinary git rm (file gone from disk) passes"
printf 'staged\n' > "$R/c.txt"; git -C "$R" add c.txt; printf 'then edited\n' > "$R/c.txt"
commit_run
check 0 "$COMMIT_RC" "an MM path whose staged blob was NEVER committed passes (not residue)"
mk ln1; ln -s a.txt "$R/lnk"; git -C "$R" add lnk; git -C "$R" commit -qm lnk --no-verify
ln -sfn b.txt "$R/lnk"; git -C "$R" add lnk; commit_run
check 0 "$COMMIT_RC" "re-pointing a tracked symlink passes"
ln -sfn a.txt "$R/lnk"; git -C "$R" add lnk; commit_run
check 0 "$COMMIT_RC" "restoring a symlink's OLD target (staged == disk) passes — symlink blob compared as link text"

echo "--- the landing recipe's own hook run (private index) is never refused"
mk pi1; printf 'peer hunk\n' >> "$R/a.txt"      # a peer's uncommitted hunk on disk
B=$(printf 'a3\nmine\n' | git -C "$R" hash-object -w --stdin)
set +e
( cd "$R"; export GIT_INDEX_FILE="$R/.git/index.priv"; git read-tree HEAD
  git update-index --cacheinfo "100644,$B,a.txt"; git hook run --ignore-missing pre-commit ) >/dev/null 2>"$ERR"
PRC=$?; set -e
check 0 "$PRC" "a private index holding HEAD + a never-committed blob (staged != disk: the peer-held blob() override) passes"

echo "--- awkward names stay paired and nameable"
mk aw1; for nm in 'sp ace.txt' 'br[k].txt' 'd$ollar.txt' $'nl\nname.txt' 'z-after.txt'; do printf 'x\n' > "$R/$nm"; done
land 'sp ace.txt' 'br[k].txt' 'd$ollar.txt' $'nl\nname.txt' 'z-after.txt'; peer_add
commit_run
check 1 "$COMMIT_RC" "D residue on awkward names is refused"
check_has "$ERR" 'sp\ ace.txt' "...a spaced path is named"
check_has "$ERR" 'br\[k\].txt' "...a bracketed path is named"
check_has "$ERR" 'z-after.txt' "...the entry AFTER a newline-bearing path is still paired and named"
DHX_STALE_INDEX_OK='sp ace.txt:br[k].txt:d$ollar.txt:z-after.txt' commit_run
check 1 "$COMMIT_RC" "...overriding all but the newline path still refuses (it cannot be named)"
check_lacks "$ERR" 'br\[k\].txt' "...and the bracketed path was cleared by its exact name"

echo "--- fail-open when git itself errors"
mk fo1; printf 'n1\n' > "$R/new.txt"; land new.txt
printf 'not an index' > "$R/.git/index.corrupt"
set +e; (cd "$R" && GIT_INDEX_FILE="$R/.git/index.corrupt" "$R/scripts/hooks/pre-commit.d/01-stale-index-guard.sh") >/dev/null 2>"$ERR"; FRC=$?; set -e
check 0 "$FRC" "an index git cannot read: the leaf exits 0 (fail-open), never bricks commits"
check_has "$ERR" "NOT checked for stale-index residue (fail-open)" "...and says on stderr that it did not check"
mkdir -p "$BASE/shim"; printf '#!/bin/sh\ncase "$1 $2" in "--literal-pathspecs log") echo "fatal: shim" >&2; exit 128;; esac\nexec %s "$@"\n' "$(command -v git)" > "$BASE/shim/git"; chmod +x "$BASE/shim/git"
printf 'a4\n' > "$R/a.txt"; land a.txt
set +e; (cd "$R" && PATH="$BASE/shim:$PATH" "$R/scripts/hooks/pre-commit.d/01-stale-index-guard.sh") >/dev/null 2>"$ERR"; FRC=$?; set -e
check 0 "$FRC" "a failing history scan: fail-open rc 0"
check_has "$ERR" "git log over the staged paths failed" "...naming the failed step"

echo "--- real-history cost: this repo, a temp index with one residue entry"
P=scripts/hooks/pre-commit
OLDB=$(git -C "$REPO_ROOT" log -n 1 --skip 1 --format=%H -- "$P" 2>/dev/null || true)
if [ -n "$OLDB" ] && OLDBLOB=$(git -C "$REPO_ROOT" rev-parse -q --verify "$OLDB:$P" 2>/dev/null) \
   && [ "$OLDBLOB" != "$(git -C "$REPO_ROOT" rev-parse HEAD:$P)" ]; then
  TI="$BASE/real-index"
  GIT_INDEX_FILE="$TI" git -C "$REPO_ROOT" read-tree HEAD
  GIT_INDEX_FILE="$TI" git -C "$REPO_ROOT" update-index --cacheinfo "100755,$OLDBLOB,$P"
  t0=$(date +%s%N)
  set +e; (cd "$REPO_ROOT" && GIT_INDEX_FILE="$TI" "$REPO_ROOT/$LEAF") >/dev/null 2>"$ERR"; RRC=$?; set -e
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  check 1 "$RRC" "a residue entry against this repo's real history is refused (positive control)"
  _B3000=$(probe_scaled 3000)
  if [ "$ms" -lt "$_B3000" ]; then pass "ran in ${ms} ms on $(git -C "$REPO_ROOT" rev-list --count HEAD) commits (ceiling ${_B3000} ms under suite load)"
  else fail "took ${ms} ms on this repo's history (ceiling ${_B3000} ms)"; fi
else
  fail "real-history cell: no older committed version of $P resolvable (shallow clone?)"
fi

echo "--- refused-move leftovers: the fleet reftxn sub-hook's record (dhx-refused-move)"
# refuse_move REV — what a refused `git checkout REV` leaves: index AND files at REV, HEAD unmoved
# (git writes both before the ref update the guard refuses), plus the record the sub-hook writes.
refuse_move() {
  local h; T=$(git -C "$R" rev-parse "$1"); h=$(git -C "$R" rev-parse HEAD)
  git -C "$R" read-tree -m -u HEAD "$T"
  { echo "# probe-planted"; echo "version 1"; echo "target $T"; echo "head $h"; echo "ref HEAD"
    echo "command git checkout $1"; echo "worktree $R"; echo "written 2026-10-16T00:00:00Z"
    echo "restore git read-tree -m -u $T HEAD"
    git -C "$R" diff-tree -r --no-renames --name-only "$h" "$T" | sed 's/^/path /'; } > "$R/.git/dhx-refused-move"
}
REC_GONE() { [ ! -e "$R/.git/dhx-refused-move" ]; }
mk mv1; refuse_move HEAD~1; peer_add
commit_run
check 1 "$COMMIT_RC" "bare commit carrying a refused checkout's leftover (a.txt at HEAD~1, staged == disk) is refused"
check_has "$ERR" "REFUSED-MOVE LEFTOVERS" "...attributed to the refused-move record, not clause (a)"
check_has "$ERR" "  a.txt" "...naming the leftover path"
check_lacks "$ERR" "q.txt" "...and not the peer's new file"
check_has "$ERR" "git read-tree -m -u $T HEAD && rm -f" "...printing the restore + record-clear line"
check_has "$ERR" "ONLY if that was your own command" "...gated on the command being your own"
commit_run -a
check 1 "$COMMIT_RC" "-a commit with the leftover is refused"
commit_run -- q.txt
check 0 "$COMMIT_RC" "git commit -- <other path> passes (the --only index holds HEAD's a.txt)"
REC_GONE && fail "the record was removed while its leftover still stands" || pass "the record stands while a.txt is still the leftover"
DHX_STALE_INDEX_OK='a.txt' commit_run
check 0 "$COMMIT_RC" "the exact-path override lets the leftover through"
# pre-commit runs before HEAD moves, so that commit's own check still saw a live leftover; the
# record is lapsed now (HEAD holds the target's a.txt) and the NEXT check removes it.
commit_run --allow-empty
check 0 "$COMMIT_RC" "the next commit passes"
REC_GONE && pass "...and removes the record, lapsed once HEAD took the target's a.txt" \
  || fail "lapsed record still present after the next commit"

mk mv2; git -C "$R" read-tree -m -u HEAD "$(git -C "$R" rev-parse HEAD~1)"; peer_add
commit_run
check 0 "$COMMIT_RC" "CONTROL: the same leftover with NO record passes (staged == disk is a revert shape) — the refusal above is the record's"

mk mv3; refuse_move HEAD~1; git -C "$R" read-tree -m -u "$T" HEAD; peer_add
commit_run
check 0 "$COMMIT_RC" "after the restore alone (no rm), a commit passes"
REC_GONE && pass "...and the lapsed record was removed by the leaf" || fail "lapsed record not removed"

mk mv4; printf 'n\n' > "$R/n.txt"; git -C "$R" add n.txt; git -C "$R" commit -qm addn --no-verify
refuse_move HEAD~1; peer_add
commit_run
check 1 "$COMMIT_RC" "a leftover DELETION (n.txt absent at the target, gone from disk) is refused"
check_has "$ERR" "n.txt — staged as DELETED" "...named as a staged deletion"

mk mv5; refuse_move HEAD~1; printf 'peer edit\n' > "$R/a.txt"; git -C "$R" add a.txt
commit_run
check 0 "$COMMIT_RC" "a recorded path a peer re-staged with OTHER content is not the leftover — passes"

mk mv6; refuse_move HEAD~1; sed -i "s/^target .*/target not-a-commit/" "$R/.git/dhx-refused-move"; peer_add
commit_run -- q.txt
check 0 "$COMMIT_RC" "an unreadable record (target not a commit): fail-open on the record"
check_has "$ERR" "unreadable refused-move record" "...and says so on stderr"

echo "--- mutation controls: each clause decides its cells"
mutant() { # mutant NAME SED-EXPR — a leaf copy with one clause removed; fails loud if the plant missed
  local m="$BASE/leaf-$1"; sed "$2" "$REPO_ROOT/$LEAF" > "$m"
  if cmp -s "$m" "$REPO_ROOT/$LEAF"; then fail "mutation $1 did not plant (the line moved) — control is DEAD"; return 1; fi
  MUT="$m"
}
if mutant noworktree 's/ \] \&\& continue\( *# staged == disk\)/ ] \&\& true\1/'; then
  mk mu1 "$MUT"; printf 'a4\n' > "$R/a.txt"; git -C "$R" commit -qam c4 --no-verify
  git -C "$R" revert --no-commit HEAD >/dev/null 2>&1; commit_run
  check 1 "$COMMIT_RC" "MUTANT without the worktree clause refuses the revert flow — so the clause is what spares it"
fi
if mutant nomode 's/if \[ "\$SG_FM" = true \] \&\& \[ "\$sg_sm" != 120000 \]; then/if false; then/'; then
  mk mu2 "$MUT"; chmod +x "$R/b.txt"; land b.txt; peer_add; commit_run
  check 0 "$COMMIT_RC" "MUTANT that ignores disk mode passes mode-only residue — so the mode compare is what catches it"
fi
if mutant noD 's/{ \[ -f "\$sg_p" \] || \[ -L "\$sg_p" \]; } || continue/continue/'; then
  mk mu3 "$MUT"; printf 'n1\n' > "$R/new.txt"; land new.txt; peer_add; commit_run
  check 0 "$COMMIT_RC" "MUTANT without clause (b) passes D residue — so (b) is what refuses it"
fi

if mutant norecord 's/^if \[ -n "\$SG_REC" \] \&\& \[ -f "\$SG_REC" \]; then/if false; then/'; then
  mk mu4 "$MUT"; refuse_move HEAD~1; peer_add; commit_run
  check 0 "$COMMIT_RC" "MUTANT that skips the record passes the refused-move leftover — so the record check is what refuses it"
fi

echo "$((N - FAILED)) passed, $FAILED failed"
if [ "$FAILED" -ne 0 ]; then echo "FAIL: probe-pre-commit-stale-index-guard"; exit 1; fi
echo "PASS: probe-pre-commit-stale-index-guard — $N checks"
