#!/usr/bin/env bash
# probe-deletion-audit-leaf.sh
#
# Regression probe for the REPORT-ONLY deletion audit, ported to this repo 2026-09-14 and
# converted 2026-10-03:
#   scripts/hooks/pre-commit                          (run-parts dispatcher)
#   scripts/hooks/pre-commit.d/30-deletion-audit.sh   (the leaf under test)
#
# Invariant: every commit LANDS on its first attempt; a deletion-carrying candidate prints a
# one-line summary and the raw -U0 deletion set to stderr; no pass token and no first-sight
# sentinel exist; a capped surface's footer names refs that still work after the commit
# lands; addition-only candidates print nothing. Cases 10 and 11 are MUTATION CONTROLS: a
# broken oracle (no surface) and a refusing leaf (rc 1) must each make this probe RED.
# Cases 16-17: a private-index landing's candidate is read against DHX_LANDING_BASE when its
# base moved, and an unusable base is ignored with one warning line.
# Body mirrors ~/repos/skills/tests/probe-pre-commit-deletion-audit.sh cases 1-14 and 16-17;
# its case 15 (the git-safe consumer) is skills-owned and stays there.
#
# Backs: docs/decisions.md 2026-09-14 port row and its 2026-10-03 report-only row. Contract
# (skills-repo rulings): ~/repos/skills DEC-2026-10-21-deletion-audit-reads-the-landing-base;
#        ~/repos/skills DEC-2026-10-03-deletion-audit-report-only-conversion;
#        ~/repos/skills/docs/decisions/2026-09-07-pre-commit-deletion-audit-binds-at-the-candidate.md
#        ~/repos/skills/docs/decisions/2026-09-06-u0-patch-is-the-deletion-authority.md
#
# WHY THIS PROBE EXISTS. The leaf is the ONLY runtime surface of the deletion-naming floor in
# this repo. Check 4 in ~/repos/skills/dhx-shared/verification/hooks/modify.md asserts that
# PROSE EXISTS in dhx/hooks/SKILL.md — it cannot observe whether a commit's deletion set was
# shown. If this probe goes green while the leaf is broken, nothing else in the corpus reds.
#
# Strategy: throwaway `git init` repo under mktemp; copy ONLY the dispatcher + this leaf
# (a whole-chain copy would let 05-/10-/11-/20-/25-'s verdicts decide these exit codes); wire
# .git/hooks/pre-commit at the copied dispatcher; drive real `git commit`s.
#
# How to run: bash tests/probes/probe-deletion-audit-leaf.sh
#
# SAFE_FOR_LIVE: yes   (every commit lands in a mktemp fixture; never touches the live repo,
#                       its index, history, or .git/hooks)
# RUNTIME: ~5s

set -uo pipefail

PROBE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$PROBE_DIR/../.." && pwd)

# The suite may run as a grandchild of a real `git commit` (check #8 inside the pre-commit
# gate). run-probes.sh already clears these; repeat it so a direct invocation from inside
# a hook context does not point the fixture's git at the outer commit's temp index.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR

# scripts/run-probes.sh exports DHX_DELETION_AUDIT=off so fixtures stay quiet. THIS probe must
# watch the leaf fire, so it opts back in. Without this line every surface assertion below
# inverts and the probe greens on a leaf that never ran.
unset DHX_DELETION_AUDIT
# A landing's base (cases 16-17) is set per call only. An inherited one — this probe run from
# inside a landing's `git hook run` — would point every fixture commit at a foreign sha.
unset DHX_LANDING_BASE

PASS=0
FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; FAIL=$((FAIL+1)); }

LEAF="scripts/hooks/pre-commit.d/30-deletion-audit.sh"
for f in scripts/hooks/pre-commit "$LEAF"; do
  if [ -f "$REPO_ROOT/$f" ]; then ok "present: $f"; else bad "missing: $REPO_ROOT/$f"; echo "$PASS passed, $FAIL failed"; exit 1; fi
done
if [ -x "$REPO_ROOT/$LEAF" ]; then ok "leaf is executable (the dispatcher skips a non-exec leaf)"
else bad "leaf is not executable — the dispatcher would skip it"; fi

# The fixture opt-out for THIS repo's probe runner.
if grep -qE '^export DHX_DELETION_AUDIT=off' "$REPO_ROOT/scripts/run-probes.sh"; then
  ok "run-probes.sh exports DHX_DELETION_AUDIT=off (whole-chain fixtures stay quiet)"
else
  bad "run-probes.sh does not export DHX_DELETION_AUDIT=off — whole-chain fixtures would print surfaces"
fi
if grep -qE '^unset DHX_LANDING_BASE$' "$REPO_ROOT/scripts/run-probes.sh"; then
  ok "run-probes.sh clears DHX_LANDING_BASE (a landing's base does not leak into fixture commits)"
else
  bad "run-probes.sh does not clear DHX_LANDING_BASE — probes run inside a landing's chain inherit its base"
fi

FIXTURE=$(mktemp -d) || { echo "FATAL: mktemp failed" >&2; exit 99; }
trap 'rm -rf "$FIXTURE"' EXIT

git init -q "$FIXTURE"
git -C "$FIXTURE" config user.email probe@example.invalid
git -C "$FIXTURE" config user.name  probe
git -C "$FIXTURE" config commit.gpgsign false

mkdir -p "$FIXTURE/scripts/hooks/pre-commit.d"
cp "$REPO_ROOT/scripts/hooks/pre-commit" "$FIXTURE/scripts/hooks/pre-commit"
cp "$REPO_ROOT/$LEAF"                    "$FIXTURE/scripts/hooks/pre-commit.d/"
chmod +x "$FIXTURE/scripts/hooks/pre-commit" "$FIXTURE/scripts/hooks/pre-commit.d/"*
ln -sf "$FIXTURE/scripts/hooks/pre-commit" "$FIXTURE/.git/hooks/pre-commit"

check() { # check <expected-rc> <actual-rc> <label>
  if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (expected rc=$1, got rc=$2)"; fi
}
check_has()   { if grep -qF -- "$2" "$1"; then ok "$3"; else bad "$3 (missing: $2)"; fi; }
check_lacks() { if grep -qF -- "$2" "$1"; then bad "$3 (unexpectedly present: $2)"; else ok "$3"; fi; }

# The surface's first line. Every deletion-carrying commit prints it; nothing else does.
SURFACE='deletion audit (report-only, the commit proceeds)'
SENT_RE='^DHX-DELETION-AUDIT-FIRST-SIGHT '
ERR="$FIXTURE/.probe-stderr"
COMMIT_RC=0
LANDED=0
commit_run() { # commit_run <msg> [pathspec...] — sets COMMIT_RC and LANDED (1 if HEAD moved)
  local msg="$1"; shift
  local before; before=$(git -C "$FIXTURE" rev-parse -q --verify HEAD 2>/dev/null || true)
  if [ "$#" -gt 0 ]; then
    git -C "$FIXTURE" commit -q -m "$msg" -- "$@" >/dev/null 2>"$ERR"
  else
    git -C "$FIXTURE" commit -q -m "$msg" >/dev/null 2>"$ERR"
  fi
  COMMIT_RC=$?
  local after; after=$(git -C "$FIXTURE" rev-parse -q --verify HEAD 2>/dev/null || true)
  if [ -n "$after" ] && [ "$after" != "$before" ]; then LANDED=1; else LANDED=0; fi
}
lands_first_time() { # lands_first_time <label> — rc 0 AND HEAD moved on this ONE attempt
  check 0 "$COMMIT_RC" "$1: lands on the FIRST attempt (rc 0)"
  check 1 "$LANDED"    "$1: ...and HEAD actually moved"
}

# --- Case 1: seed. An initial commit has no HEAD; the leaf must not fire. -----------
printf 'alpha\nbeta\ngamma\n' > "$FIXTURE/a.txt"
git -C "$FIXTURE" add a.txt
commit_run 'seed'
lands_first_time "case 1: initial commit (no HEAD)"
check_lacks "$ERR" "$SURFACE" "case 1: ...and is not audited"

# --- Case 2: an addition-only candidate deletes nothing and passes silently ---------
printf 'one\ntwo\n' > "$FIXTURE/b.txt"
git -C "$FIXTURE" add b.txt
commit_run 'add b'
lands_first_time "case 2: deletion-free candidate"
check_lacks "$ERR" "$SURFACE" "case 2: ...and emits no audit surface"

# --- Case 3: a deletion LANDS and its deletion set is on stderr ---------------------
printf 'alpha\ngamma\n' > "$FIXTURE/a.txt"          # 'beta' removed
git -C "$FIXTURE" add a.txt
_git4_before=$(ls -A "$FIXTURE/.git")
commit_run 'delete beta'
_git4_after=$(ls -A "$FIXTURE/.git")
lands_first_time "case 3: a deletion-carrying candidate"
check_has "$ERR" "$SURFACE"                    "case 3: the report-only surface is emitted"
check_has "$ERR" "1 deleted line(s) across 1 file(s)" "case 3: the summary line counts the deletion"
check_has "$ERR" "-beta"                       "case 3: the removed line appears in the raw -U0 patch"
check_has "$ERR" "-- scope: every path in the candidate --" "case 3: the per-file stat section is on the surface"
check_has "$ERR" "a.txt | 1 -"                 "case 3: ...and names the file with its deletion count"
# The summary LEADS: a landed commit's output is skimmed, and the first line is what a skim reads.
_first3=$(grep -m1 . "$ERR" || true)
if grep -qF -- "$SURFACE" <<<"$_first3"; then ok "case 3: the summary line is the FIRST non-empty line"
else bad "case 3: the first non-empty stderr line is not the summary ($_first3)"; fi

# --- Case 4: no refusal machinery survives — no sentinel, no token directory --------
_s4=$(grep -c -- "$SENT_RE" "$ERR" || true)
if [ "${_s4:-0}" = "0" ]; then ok "case 4: no first-sight sentinel is emitted"
else bad "case 4: a first-sight sentinel was emitted ($_s4)"; fi
if [ ! -e "$FIXTURE/.git/dhx-deletion-audit" ]; then ok "case 4: no pass-token directory is created"
else bad "case 4: .git/dhx-deletion-audit exists — the token store came back"; fi
# Any name: a seeded repo's commit adds no top-level .git entry, so a new one is a store.
if [ "$_git4_before" = "$_git4_after" ]; then ok "case 4: the commit added no top-level .git entry (no token store under ANY name)"
else bad "case 4: new .git entries: $(comm -13 <(printf '%s\n' "$_git4_before") <(printf '%s\n' "$_git4_after") | tr '\n' ' ')"; fi

# --- Case 5: every deletion-carrying commit is surfaced, not just the first ----------
printf 'alpha\n' > "$FIXTURE/a.txt"                 # 'gamma' removed too
git -C "$FIXTURE" add a.txt
commit_run 'delete gamma'
lands_first_time "case 5: a second deletion commit"
check_has "$ERR" "-gamma" "case 5: ...and its deletion is shown too"

# --- Case 6: the `---` trap. A deleted '---' must survive to the patch --------------
# Every filter shape loses a DIFFERENT deletion, silently: `^---` (no space) eats a deleted
# `---` (rendered `----`), while `^--- ` (with space) keeps that one but eats a deleted line
# starting `-- ` (rendered `--- <rest>`). This is why the leaf emits the patch RAW.
printf -- '---\ntitle: x\n---\nbody\n' > "$FIXTURE/c.md"
git -C "$FIXTURE" add c.md
commit_run 'seed frontmatter'
lands_first_time "case 6: the addition-only seed"
printf 'title: x\nbody\n' > "$FIXTURE/c.md"          # both --- lines removed
git -C "$FIXTURE" add c.md
commit_run 'strip frontmatter'
lands_first_time "case 6: a deleted '---'"
check_has "$ERR" "----" "case 6: the deleted '---' survives raw into the patch as '----'"

# --- Case 6b: the OTHER collision — a deleted `-- ` line renders as `--- <rest>` -------
printf -- '-- sql comment\nkeep\n' > "$FIXTURE/e.sql"
git -C "$FIXTURE" add e.sql
commit_run 'seed sql'
printf 'keep\n' > "$FIXTURE/e.sql"                   # the `-- ` line removed
git -C "$FIXTURE" add e.sql
commit_run 'delete sql comment'
lands_first_time "case 6b: a deleted '-- ' line"
check_has "$ERR" "--- sql comment" \
  "case 6b: it renders as '--- sql comment' — the shape '^--- ' eats and '^---' also eats"

# --- Case 7: pathspec commit audits the TEMP INDEX candidate, not the whole index ---
printf 'one\n' > "$FIXTURE/b.txt"                    # 'two' removed  -> pathspec'd
printf 'zeta\n' > "$FIXTURE/d.txt"                   # unrelated, staged but NOT committed
git -C "$FIXTURE" add d.txt
commit_run 'pathspec delete' b.txt
lands_first_time "case 7: a pathspec commit"
check_has  "$ERR" "-two"  "case 7: the pathspec'd deletion is in the candidate"
check_lacks "$ERR" "d.txt" "case 7: a path outside the pathspec is NOT in the temp-index candidate"

# --- Case 8: the fixture opt-out disables the leaf entirely ------------------------
git -C "$FIXTURE" rm -q --cached d.txt >/dev/null 2>&1 || true
printf 'alpha-only\n' > "$FIXTURE/a.txt"
git -C "$FIXTURE" add a.txt
DHX_DELETION_AUDIT=off git -C "$FIXTURE" commit -q -m 'opt-out' -- a.txt >/dev/null 2>"$ERR"
RC=$?
check 0 "$RC" "case 8: DHX_DELETION_AUDIT=off passes a deletion-carrying candidate"
check_lacks "$ERR" "$SURFACE" "case 8: ...and emits nothing"

# --- Case 10: MUTATION CONTROL on the deletion oracle ------------------------------
# Force the gate to see zero deletions and assert the surface goes MISSING for a real
# deletion — so cases 3/5/6/7's surface assertions are shown able to go red.
MUT="$FIXTURE/scripts/hooks/pre-commit.d/30-deletion-audit.sh"
cp "$MUT" "$FIXTURE/.leaf.bak"
sed -i 's/^TEXT_DELETIONS=0$/TEXT_DELETIONS=0; DHX_MUTANT=1/; s/^if \[ "\$TEXT_DELETIONS" -eq 0 \]/if [ -n "${DHX_MUTANT:-}" ] || [ "$TEXT_DELETIONS" -eq 0 ]/' "$MUT"
printf 'alpha-only\nsurvivor\n' > "$FIXTURE/a.txt"
git -C "$FIXTURE" add a.txt
commit_run 'mutant seed'
printf 'alpha-only\n' > "$FIXTURE/a.txt"            # a real deletion
git -C "$FIXTURE" add a.txt
commit_run 'mutant: deletion must NOT be shown'
if [ "$COMMIT_RC" = "0" ] && ! grep -qF -- "$SURFACE" "$ERR"; then
  ok "case 10: mutation control — a broken oracle shows nothing for a real deletion (the surface arms CAN go red)"
else
  bad "case 10: mutation control did not take effect (rc=$COMMIT_RC); the surface assertions may be inert"
fi
cp "$FIXTURE/.leaf.bak" "$MUT"

# --- Case 11: MUTATION CONTROL on report-only itself -------------------------------
# A leaf that refuses again (its final `exit 0` turned into `exit 1`) must turn the
# lands-first-time arms RED: the regression this conversion exists to prevent.
sed -i 's/^exit 0$/exit 1/' "$MUT"
_n11=$(grep -c '^exit 1$' "$MUT" || true)
printf 'm1\nm2\n' > "$FIXTURE/mut11.txt"; git -C "$FIXTURE" add mut11.txt
DHX_DELETION_AUDIT=off commit_run 'mut11 seed'
printf 'm1\n' > "$FIXTURE/mut11.txt"; git -C "$FIXTURE" add mut11.txt
commit_run 'mut11 refuse'
if [ "${_n11:-0}" -ge 1 ] && [ "$COMMIT_RC" = "1" ] && [ "$LANDED" = "0" ]; then
  ok "case 11: mutation control — a refusing leaf blocks the commit, so the rc-0 arms CAN go red"
else
  bad "case 11: mutation control did not bite (edits=$_n11 rc=$COMMIT_RC landed=$LANDED)"
fi
cp "$FIXTURE/.leaf.bak" "$MUT"
git -C "$FIXTURE" reset -q --mixed >/dev/null 2>&1 || true
git -C "$FIXTURE" checkout -q -- mut11.txt 2>/dev/null || true

# --- Case 13: TRUNCATION — capped surface, footer that survives the landing ----------
# The commit LANDS right after the leaf, so the footer must name refs that are still valid
# afterwards: the parent sha and the candidate tree. A `git diff --cached … HEAD` recipe is
# EMPTY by then — the premise arm asserts exactly that, so the fixed-ref footer is shown to
# be load-bearing rather than cosmetic.
seq 1 60 | sed 's/^/tline /' > "$FIXTURE/trunc13.txt"
git -C "$FIXTURE" add trunc13.txt
commit_run 'c13 seed'
printf 'tline 1\n' > "$FIXTURE/trunc13.txt"      # 59 deletions
git -C "$FIXTURE" add trunc13.txt
DHX_DELETION_AUDIT_CAP=3 commit_run 'c13 trunc' trunc13.txt
lands_first_time "case 13: a TRUNCATED candidate"
check_has "$ERR" "TRUNCATED at 3 of" "case 13: the truncation is stated"
_cmd13=$(grep -o 'git diff --no-color --no-ext-diff --no-textconv --unified=0 [0-9a-f]\{40\} [0-9a-f]\{40\}' "$ERR" || true)
_cmd13="${_cmd13%%$'\n'*}"
if [ -n "$_cmd13" ]; then
  _full=$(cd "$FIXTURE" && $_cmd13 2>/dev/null | grep -c '^-tline' || true)
  if [ "$_full" = "59" ]; then ok "case 13: the footer's fixed-ref command, run AFTER the commit landed, returns all 59 deletions"
  else bad "case 13: the footer command returned $_full deletion line(s), want 59"; fi
else
  bad "case 13: no fixed-ref footer command (parent sha + tree) on the surface"
fi
_stale=$(git -C "$FIXTURE" diff --cached --no-color --unified=0 HEAD | grep -c '^-tline' || true)
if [ "$_stale" = "0" ]; then ok "case 13 premise: the old '--cached … HEAD' recipe is EMPTY after landing (why the footer names fixed refs)"
else bad "case 13 premise: the --cached recipe still shows $_stale line(s); the premise moved"; fi
# The DEFAULT cap (1,500 lines) — the incident's own size class.
seq 1 1700 | sed 's/^/dline /' > "$FIXTURE/trunc13d.txt"
git -C "$FIXTURE" add trunc13d.txt
commit_run 'c13d seed'
printf 'dline 1\n' > "$FIXTURE/trunc13d.txt"     # 1699 deletions -> patch > 1500 lines
git -C "$FIXTURE" add trunc13d.txt
( unset DHX_DELETION_AUDIT_CAP; commit_run 'c13d trunc' trunc13d.txt; echo "$COMMIT_RC $LANDED" > "$FIXTURE/.rc13d" )
read -r _rc13d _ld13d < "$FIXTURE/.rc13d"
check 0 "$_rc13d" "case 13-default: a candidate over the DEFAULT cap lands on the first attempt"
check 1 "$_ld13d" "case 13-default: ...and HEAD moved"
check_has "$ERR" "TRUNCATED at 1500 of" "case 13-default: ...truncated at the default cap of 1500"
check_has "$ERR" "-dline 1000" "case 13-default: a deletion INSIDE the cap is printed (truncation keeps the head of the patch)"
check_lacks "$ERR" "-dline 1600" "case 13-default: ...and one past the cap is not"
# The boundary: a patch of exactly CAP lines is whole, CAP+1 is not. CAP is measured from the
# same command the leaf runs, so the arm pins the comparison, not a guessed header count.
printf 'b1\nb2\nb3\nb4\n' > "$FIXTURE/bound13.txt"
git -C "$FIXTURE" add bound13.txt
commit_run 'c13b seed'
printf 'b1\n' > "$FIXTURE/bound13.txt"
git -C "$FIXTURE" add bound13.txt
_n13b=$(git -C "$FIXTURE" diff --cached --no-color --no-ext-diff --no-textconv --unified=0 HEAD | wc -l)
DHX_DELETION_AUDIT_CAP="$_n13b" commit_run 'c13b at cap' bound13.txt
lands_first_time "case 13-boundary: a patch of exactly CAP ($_n13b) lines"
check_has  "$ERR" "-b4"       "case 13-boundary: ...prints the whole patch"
check_lacks "$ERR" "TRUNCATED" "case 13-boundary: ...and does NOT claim truncation"
printf 'b1\nb2\nb3\nb4\n' > "$FIXTURE/bound13.txt"
git -C "$FIXTURE" add bound13.txt
DHX_DELETION_AUDIT=off commit_run 'c13b reseed'
printf 'b1\n' > "$FIXTURE/bound13.txt"
git -C "$FIXTURE" add bound13.txt
DHX_DELETION_AUDIT_CAP="$((_n13b - 1))" commit_run 'c13b over cap' bound13.txt
check_has "$ERR" "TRUNCATED at $((_n13b - 1)) of $_n13b" "case 13-boundary: CAP+1 lines is truncated"

# --- Case 14: binary pathnames in EVERY byte class git quotes or the shell mangles ----------
# git's quote_c_style set — non-ASCII, `"`, `\`, control bytes (TAB, LF), DEL — plus a leading
# space, each in BOTH shapes a binary can carry a deletion: modified, and purely renamed (R100).
# Pass rule: the commit lands AND the binary is named on the surface (control-byte names in
# bash $'…' form, others raw). Control: an ADDED quoted-name binary is a pure addition and
# emits no surface.
C14_NAMES=( 'café.bin' 'q"uote.bin' 'back\slash.bin' $'tab\tname.bin' $'new\nline.bin' ' lead-space.bin' $'del\x7fbyte.bin' )
mkdir -p "$FIXTURE/sub14"
for _nm in "${C14_NAMES[@]}"; do
  _lbl="$(printf '%q' "$_nm")"
  case "$_nm" in *[[:cntrl:]]*) _want="$(printf '%q' "$_nm")" ;; *) _want="$_nm" ;; esac
  printf 'a\0b' > "$FIXTURE/$_nm"
  git -C "$FIXTURE" add -- "$_nm"
  commit_run "c14 seed $_lbl"
  printf 'a\0c' > "$FIXTURE/$_nm"
  git -C "$FIXTURE" add -- "$_nm"
  commit_run "c14 modify $_lbl" "$_nm"
  lands_first_time "case 14 modify $_lbl"
  check_has "$ERR" "$_want (M)" "case 14 modify $_lbl: named on the binary-path surface"
  git -C "$FIXTURE" mv -- "$_nm" "sub14/$_nm"
  case "$_nm" in *[[:cntrl:]]*) _wantd="$(printf '%q' "sub14/$_nm")" ;; *) _wantd="sub14/$_nm" ;; esac
  commit_run "c14 rename $_lbl"
  lands_first_time "case 14 rename $_lbl"
  check_has "$ERR" "$_wantd (R100)" "case 14 rename $_lbl: the DESTINATION is named with its rename status"
done
printf 'n\0"q' > "$FIXTURE/"'new "q".bin'
git -C "$FIXTURE" add -- 'new "q".bin'
commit_run 'c14 add quoted binary' 'new "q".bin'
lands_first_time "case 14 control: an ADDED binary with a quoted name"
check_lacks "$ERR" "$SURFACE" "case 14 control: ...emits no surface"

# --- Case 16: a private-index landing whose base MOVED reads its candidate against DHX_LANDING_BASE ---
# The landing builds its candidate on OLD16 in a private index and runs the chain itself, as
# ~/repos/skills/docs/git-peer-safe-landing.md does; a peer commit lands in between. Against the
# live HEAD the candidate "deletes" the peer's additions and "un-deletes" its removals (the
# 2026-10-03 hooks landing: 9 files / 89 deletions surfaced for 16). Against the base it is exactly
# the landing's own change. Every candidate read is pinned by a cell that reds when THAT read goes
# back to HEAD: numstat (count), name-only (file count), --stat and -U0 (m2/m3 absent), name-status
# -z (r16.bin, which the peer removed, still named M), numstat -z (s16.bin, which the peer set to
# the same bytes, still named), and the truncation footer (names the base and returns only the
# landing's deletion).
printf 'a\nb\nc\n' > "$FIXTURE/m1.txt"; printf 'x\ny\n' > "$FIXTURE/m2.txt"; printf 'k\n' > "$FIXTURE/m3.txt"
printf 'r\0one' > "$FIXTURE/r16.bin"; printf 's\0one' > "$FIXTURE/s16.bin"
git -C "$FIXTURE" add m1.txt m2.txt m3.txt r16.bin s16.bin
DHX_DELETION_AUDIT=off commit_run 'c16 seed'
OLD16=$(git -C "$FIXTURE" rev-parse HEAD)
PRIV16="$FIXTURE/.git/index.land.c16"
GIT_INDEX_FILE="$PRIV16" git -C "$FIXTURE" read-tree "$OLD16"
_stage16() { local b; b=$(git -C "$FIXTURE" hash-object -w --stdin) && GIT_INDEX_FILE="$PRIV16" git -C "$FIXTURE" update-index --add --cacheinfo 100644,"$b","$1"; }
printf 'a\nc\n'    | _stage16 m1.txt      # the landing's ONE text deletion: 'b'
printf 'r\0mine'   | _stage16 r16.bin     # its own binary modification (the peer removes this path)
printf 's\0two'    | _stage16 s16.bin     # its own binary modification (the peer commits the same bytes)
printf 'x\nz\nw\n' > "$FIXTURE/m2.txt"; printf 'k\nk2\n' > "$FIXTURE/m3.txt"; printf 's\0two' > "$FIXTURE/s16.bin"
git -C "$FIXTURE" rm -q r16.bin; git -C "$FIXTURE" add m2.txt m3.txt s16.bin
DHX_DELETION_AUDIT=off commit_run 'c16 peer commit while the landing runs its chain'
HEAD16=$(git -C "$FIXTURE" rev-parse HEAD)
HOOK_RC=0
hook16() { # hook16 [VAR=value ...] — run the chain on the private index the way the recipe does
  env GIT_INDEX_FILE="$PRIV16" "$@" git -C "$FIXTURE" hook run --ignore-missing pre-commit >/dev/null 2>"$ERR"; HOOK_RC=$?
}
hook16 DHX_LANDING_BASE="$OLD16"
check 0 "$HOOK_RC" "case 16: the chain passes on a moved base (report-only)"
check_has   "$ERR" "1 deleted line(s) across 3 file(s)" "case 16: the summary counts ONLY the landing's own deletion and files (numstat + name-only read the base)"
check_has   "$ERR" "-b"                     "case 16: ...and its deleted line is in the -U0 patch"
check_lacks "$ERR" "m2.txt"                 "case 16: the peer's m2.txt change is not in the --stat or the -U0 patch"
check_lacks "$ERR" "m3.txt"                 "case 16: ...nor its m3.txt addition, shown reversed as a deletion"
check_has   "$ERR" "r16.bin (M)"            "case 16: a binary the peer REMOVED is still named as this landing's modification (name-status -z reads the base)"
check_has   "$ERR" "s16.bin (M)"            "case 16: a binary the peer set to the same bytes is still named (numstat -z reads the base)"
check_has   "$ERR" "parent base    $OLD16"  "case 16: the surface names the base it read"
check_has   "$ERR" "live HEAD      $HEAD16 (1 commit(s) past the base" "case 16: ...and the live HEAD that moved past it"
check_lacks "$ERR" "DHX_LANDING_BASE="      "case 16: a usable base prints no warning"
hook16 DHX_LANDING_BASE="$OLD16" DHX_DELETION_AUDIT_CAP=1
_cmd16=$(grep -o 'git diff --no-color --no-ext-diff --no-textconv --unified=0 [0-9a-f]\{40\} [0-9a-f]\{40\}' "$ERR" || true)
_cmd16="${_cmd16%%$'\n'*}"
if [ -n "$_cmd16" ] && [ "$(set -- $_cmd16; echo "$7")" = "$OLD16" ]; then
  _f16=$(cd "$FIXTURE" && $_cmd16 2>/dev/null)
  _d16=$(grep -v '^--- ' <<<"$_f16" | grep -c '^-' || true)
  if [ "$_d16" = "1" ] && ! grep -q 'm2.txt' <<<"$_f16"; then ok "case 16: the truncation footer names the base and returns exactly the landing's 1 deletion"
  else bad "case 16: the footer command returned $_d16 deletion line(s) or touched m2.txt"; fi
else
  bad "case 16: the truncation footer does not name the base $OLD16 (got: ${_cmd16:-none})"
fi
# Premise control: the SAME candidate with no base reproduces the defect, so the arms above can red.
hook16
check_has "$ERR" "m2.txt"           "case 16 control: with no DHX_LANDING_BASE the live-HEAD read shows the peer's commit reversed"
check_has "$ERR" "parent HEAD    $HEAD16" "case 16 control: ...against the moved HEAD"
# An ADDITION-only landing on a moved base stays silent. Against the live HEAD it would print the
# peer's added lines as its deletions (the 2026-10-03 workaround converged only because the peer
# added nothing the audit could read reversed).
PRIV16B="$PRIV16.add"; GIT_INDEX_FILE="$PRIV16B" git -C "$FIXTURE" read-tree "$OLD16"
_b16=$(printf 'new\n' | git -C "$FIXTURE" hash-object -w --stdin)
GIT_INDEX_FILE="$PRIV16B" git -C "$FIXTURE" update-index --add --cacheinfo 100644,"$_b16",add16.txt
GIT_INDEX_FILE="$PRIV16B" DHX_LANDING_BASE="$OLD16" git -C "$FIXTURE" hook run --ignore-missing pre-commit >/dev/null 2>"$ERR"
check_lacks "$ERR" "$SURFACE" "case 16: an addition-only landing on a moved base prints no surface"
rm -f "$PRIV16B"

# --- Case 17: a DHX_LANDING_BASE it cannot use is ignored LOUDLY, and the read falls back to HEAD ---
# Honoured only as a full object id naming HEAD or an ancestor of HEAD. Anything else would diff the
# candidate against an arbitrary tree, so it warns once and reads HEAD (the pre-2026-10-21 behaviour).
_blob17=$(git -C "$FIXTURE" rev-parse "$OLD16:m1.txt")
_orphan17=$(git -C "$FIXTURE" commit-tree "$(git -C "$FIXTURE" rev-parse "$OLD16^{tree}")" -m 'c17 orphan')
# A REF the length of a full id, resolving to the true base: honoured by name it would be right
# here and wrong whenever the ref moves, so the id form is the contract, not "anything rev-parse takes".
_ref17="refs/heads/c17-forty-character-ref-namex"; git -C "$FIXTURE" update-ref "$_ref17" "$OLD16"
[ "${#_ref17}" = 40 ] || bad "case 17 premise: the ref-name plant is ${#_ref17} chars, not 40"
# An ANNOTATED TAG's own id on the true base: `cat-file -e <id>^{commit}` peels it and passes, so the
# leaf printed a tag id as "the commit this candidate was built on" (close review round 2, 2026-10-21).
git -C "$FIXTURE" tag -a -m 'c17 tag' c17tag "$OLD16"; _tag17=$(git -C "$FIXTURE" rev-parse c17tag)
[ "$(git -C "$FIXTURE" cat-file -t "$_tag17")" = tag ] || bad "case 17 premise: c17tag is not an annotated tag object"
for _v17 in "abbrev:${OLD16:0:12}:not a full commit id" "ref:HEAD~1:not a full commit id" \
            "tag:$_tag17:names no commit in this repository" \
            "ref40:$_ref17:not a full commit id" \
            "blob:$_blob17:names no commit in this repository" \
            "orphan:$_orphan17:is not HEAD or an ancestor of HEAD $HEAD16"; do
  _lbl17="${_v17%%:*}"; _r17="${_v17#*:}"; _val17="${_r17%%:*}"; _why17="${_r17#*:}"
  hook16 DHX_LANDING_BASE="$_val17"
  check 0 "$HOOK_RC" "case 17 $_lbl17: the chain still passes"
  check_has "$ERR" "ignored ($_why17)" "case 17 $_lbl17: one warning names why the base was ignored"
  check_has "$ERR" "parent HEAD    $HEAD16" "case 17 $_lbl17: ...and the candidate is read against HEAD"
done
hook16 DHX_LANDING_BASE="$HEAD16"
check_lacks "$ERR" "DHX_LANDING_BASE=" "case 17 equal: a base equal to HEAD is used without a warning"
check_has   "$ERR" "parent HEAD    $HEAD16" "case 17 equal: ...and printed as the parent HEAD"
check_lacks "$ERR" "live HEAD"         "case 17 equal: ...with no moved-HEAD line"
# The warning fires even when the candidate deletes nothing (a caller error must not be silent).
GIT_INDEX_FILE="$PRIV16B" git -C "$FIXTURE" read-tree "$HEAD16"
GIT_INDEX_FILE="$PRIV16B" DHX_LANDING_BASE=nope git -C "$FIXTURE" hook run --ignore-missing pre-commit >/dev/null 2>"$ERR"
check_has   "$ERR" "DHX_LANDING_BASE=nope ignored (not a full commit id)" "case 17 silent-candidate: the warning prints for a deletion-free candidate"
check_lacks "$ERR" "$SURFACE" "case 17 silent-candidate: ...and no surface does"
rm -f "$PRIV16" "$PRIV16B"


echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
