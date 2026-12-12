#!/bin/bash
# probe-live-runtime-tier.sh — backs docs/decisions.md 2026-08-20
# "live-runtime probes move to an install-triggered tier".
#
# Three things must hold for the tier split to be safe rather than merely
# convenient, and each has bitten a comparable gate before:
#
#   1. ROSTER PARITY. Every `LIVE_RUNTIME: yes` probe is documented in
#      tests/probes/LIVE_RUNTIME.md and vice versa, and every declared
#      LIVE_SUBJECT path still exists. Classification rot is what turned the
#      SAFE_FOR_LIVE audit into a D-29 parity assertion; same failure mode here.
#   2. FAIL-TOWARD-RUNNING. An untagged probe must read as LIVE_RUNTIME:no, so a
#      new live probe that forgets its tag joins the tier that runs MORE often.
#      The opposite default would let a differential silently stop running —
#      the failure direction the 2026-08-20 decision names as the one that matters.
#   3. NO DEADLOCK. `--stamp` must write on FAIL as well as PASS. If the stamp
#      only recorded successes, a slow live red would leave it stale forever and
#      check #8c would block every commit until the multi-hour fix landed —
#      exactly the blast radius the split exists to remove.
#
#   4. KEYED ON CLAUDE CODE TOO (2026-10-30). The record's key is gsd-core VERSION, the
#      installed CC builds and the active one (scripts/lib/live-tier-record.sh). Section 4
#      moves each input alone and asserts 8c refuses; same-key controls pass.
#   5. A PASS CLEARS A RED (2026-10-30). A live probe green under 8b leaves the failing
#      list on BOTH arming paths — including an 8b-only commit, where 8c never runs — so the
#      NOTE stops replaying a fixed red; a still-red probe stays named and blocks only commits
#      staging its own subject (section 5).
#   6. ONE RECORD PER REPOSITORY (2026-12-12). The record describes the box, so a linked worktree
#      reads and writes its primary checkout's: 8c gives a commit there the primary's verdict, and
#      one --stamp run from any checkout clears the block for all of them (section 6).
#
# INVARIANT: the live tier cannot silently stop running. An install moves
# ~/.claude/gsd-core/VERSION or the CC builds; the stamp does not follow until the tier is
# actually executed; check #8c blocks while they disagree.
#
# Run: bash tests/probes/probe-live-runtime-tier.sh
# SAFE_FOR_LIVE: yes  (all behavioral cells run inside mktemp trees with a fake
#   $HOME and a throwaway git repo; reads the real repo only to grep tags/roster;
#   never writes to the live repo, the live stamp, or ~/.claude)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ROSTER="$REPO/tests/probes/LIVE_RUNTIME.md"
pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
chk() { if [ "$1" = "yes" ]; then ok "$2"; else bad "$2"; fi; }

TMPROOT="$(mktemp -d)"
[[ -n "$TMPROOT" && -d "$TMPROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPROOT (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT

# ═══ 1. Roster parity + subject liveness ════════════════════════════════════
if [ ! -f "$ROSTER" ]; then
  bad "roster missing: tests/probes/LIVE_RUNTIME.md"
else
  ok "roster present"
fi

shopt -s nullglob
TAGGED=()
for p in "$REPO"/tests/probes/probe-*.sh "$REPO"/tests/probes/probe-*.js; do
  grep -qE '^(# |// )LIVE_RUNTIME: yes\b' "$p" && TAGGED+=("$(basename "$p")")
done

# The tier is non-vacuous. A zero-length roster would make every assertion below
# trivially true — the "photograph, not a test" shape.
if [ "${#TAGGED[@]}" -ge 5 ]; then
  ok "live tier is non-vacuous (${#TAGGED[@]} tagged probes)"
else
  bad "live tier has only ${#TAGGED[@]} tagged probes — expected >= 5 (roster gutted?)"
fi

for base in "${TAGGED[@]}"; do
  if grep -qF "\`$base\`" "$ROSTER" 2>/dev/null; then
    ok "roster documents $base"
  else
    bad "roster missing a row for $base"
  fi

  src="$REPO/tests/probes/$base"
  if grep -qE '^(# |// )LIVE_SUBJECT:' "$src"; then
    ok "$base declares LIVE_SUBJECT"
  else
    bad "$base has LIVE_RUNTIME: yes but no LIVE_SUBJECT line"
    continue
  fi

  subjects=$(sed -nE 's|^(# \|// )LIVE_SUBJECT:[[:space:]]*(.*)$|\2|p' "$src")
  for sub in $subjects; do
    if [ -e "$REPO/$sub" ]; then
      ok "$base subject exists: $sub"
    else
      bad "$base declares a LIVE_SUBJECT that no longer exists: $sub"
    fi
  done
done

# An empty LIVE_SUBJECT is a deliberate statement (the red is cleared by a
# live-state action, never a repo edit), so at least one probe must carry one —
# otherwise someone has "helpfully" invented a subject for gate-6.
EMPTY_SUBJ=0
for base in "${TAGGED[@]}"; do
  s=$(sed -nE 's|^(# \|// )LIVE_SUBJECT:[[:space:]]*(.*)$|\2|p' "$REPO/tests/probes/$base")
  [ -z "${s// /}" ] && EMPTY_SUBJ=$((EMPTY_SUBJ+1))
done
if [ "$EMPTY_SUBJ" -ge 1 ]; then
  ok "at least one probe declares an EMPTY LIVE_SUBJECT (live-state-cleared red)"
else
  bad "no probe declares an empty LIVE_SUBJECT — gate-6's live-state-only red lost its marker"
fi

# ═══ 2. Runner: tier partition, untagged default, stamp-on-fail ═════════════
SB="$TMPROOT/sandbox"
mkdir -p "$SB/scripts" "$SB/tests/probes" "$SB/home/.claude/gsd-core"
cp "$REPO/scripts/run-probes.sh" "$SB/scripts/run-probes.sh"
mkdir -p "$SB/scripts/lib" && cp "$REPO/scripts/lib/live-tier-record.sh" "$REPO/scripts/lib/probe-budget.sh" "$SB/scripts/lib/"
echo "9.9.9" > "$SB/home/.claude/gsd-core/VERSION"
# A CC install for the key: two builds (sort -V order differs from lexical), a non-release
# name the enumeration must ignore, and the active link.
SBV="$SB/home/.local/share/claude/versions"
mkdir -p "$SBV" "$SB/home/.local/bin"
: > "$SBV/2.1.10"; : > "$SBV/2.1.5"; : > "$SBV/2.1.10.partial"
ln -s "$SBV/2.1.10" "$SB/home/.local/bin/claude"

# Fixture tag lines are EMITTED, never written as literals at column 0.
# A heredoc would put `# LIVE_RUNTIME: yes` at line-start inside THIS file, and
# run-probes.sh greps whole files for `^(# |// )LIVE_RUNTIME: yes` — so the
# fixtures would classify this probe itself into the live tier. Caught by this
# probe's own roster-parity assertion on its first run; kept as an emitted form
# so the trap cannot reopen. Same reasoning for the SAFE_FOR_LIVE literals.
_SFL='SAFE_FOR_LIVE'; _LRT='LIVE_RUNTIME'; _LSJ='LIVE_SUBJECT'
{ printf '#!/bin/bash\n'
  printf '# %s: yes\n' "$_SFL"
  printf 'echo "alpha ran"; exit 0\n'
} > "$SB/tests/probes/probe-alpha.sh"          # untagged for LIVE_RUNTIME → hermetic
{ printf '#!/bin/bash\n'
  printf '# %s: yes\n' "$_SFL"
  printf '# %s: yes\n' "$_LRT"
  printf '# %s: dhx/thing.js\n' "$_LSJ"
  printf 'echo "beta ran"; exit 1\n'
} > "$SB/tests/probes/probe-beta.sh"           # live tier, and it FAILS (stamp-on-fail cell)
{ printf '#!/bin/bash\n'
  printf '# %s: no\n' "$_SFL"
  printf 'echo "gamma ran"; exit 0\n'
} > "$SB/tests/probes/probe-gamma.sh"          # excluded from both tiers
{ printf '#!/bin/bash\n'
  printf '# %s: yes\n' "$_SFL"
  printf '# %s: yes\n' "$_LRT"
  printf '# %s: dhx/thing.js\n' "$_LSJ"
  printf ': > "$HOME/.local/share/claude/versions/2.1.99"; echo "installer ran"; exit 0\n'
} > "$SB/tests/probes/probe-installs-mid-run.sh"   # a CC install landing while the tier runs
chmod +x "$SB"/tests/probes/*.sh

run_sb() { OUT=$(cd "$SB" && HOME="$SB/home" bash scripts/run-probes.sh "$@" 2>&1); RC=$?; }

# Case A — hermetic tier: alpha (untagged → no) runs, beta does not.
run_sb --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=no
chk "$(grep -q 'alpha ran' <<<"$OUT" && echo yes || echo no)" \
    "[A] hermetic tier RUNS the untagged probe (fail-toward-running default)"
chk "$(grep -q 'beta ran' <<<"$OUT" && echo no || echo yes)" \
    "[A] hermetic tier EXCLUDES the LIVE_RUNTIME probe"
chk "$([ "$RC" -eq 0 ] && echo yes || echo no)" \
    "[A] hermetic tier exits 0 (beta's red does not reach it)"

# Case B — live tier + stamp, with a FAILING probe.
run_sb --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=yes --stamp
chk "$(grep -q 'beta ran' <<<"$OUT" && echo yes || echo no)" \
    "[B] live tier RUNS the LIVE_RUNTIME probe"
chk "$(grep -q 'alpha ran' <<<"$OUT" && echo no || echo yes)" \
    "[B] live tier EXCLUDES the hermetic probe"
chk "$([ "$RC" -ne 0 ] && echo yes || echo no)" \
    "[B] live tier propagates the red as a non-zero exit"

STAMP="$SB/tests/probes/.results/live-tier/status.json"
if [ -f "$STAMP" ]; then
  ok "[B] stamp WRITTEN despite the failure (no-deadlock invariant)"
  if command -v jq >/dev/null 2>&1; then
    chk "$([ "$(jq -r '.gsd_version' "$STAMP")" = "9.9.9" ] && echo yes || echo no)" \
        "[B] stamp records the gsd-core version it ran against"
    chk "$(jq -e '.failing | index("probe-beta.sh")' "$STAMP" >/dev/null 2>&1 && echo yes || echo no)" \
        "[B] stamp names the failing probe"
    chk "$([ "$(jq -c '.cc_builds' "$STAMP")" = '["2.1.5","2.1.10"]' ] && echo yes || echo no)" \
        "[B] stamp records the installed CC builds, release names only, sort -V order"
    chk "$([ "$(jq -r '.cc_active' "$STAMP")" = "2.1.10" ] && echo yes || echo no)" \
        "[B] stamp records the active CC build the claude link resolves to"
    chk "$(grep -q 'installer ran' <<<"$OUT" && [ -e "$SBV/2.1.99" ] && echo yes || echo no)" \
        "[B] (setup) a build was installed while the live tier ran"
    chk "$(jq -e '.cc_builds | index("2.1.99") | not' "$STAMP" >/dev/null 2>&1 && echo yes || echo no)" \
        "[B] stamp is keyed on the inputs captured BEFORE the run (mid-run install not credited)"
    chk "$(grep -qx 'STATE stale' <<<"$(HOME="$SB/home" bash "$SB/scripts/lib/live-tier-record.sh" status)" && echo yes || echo no)" \
        "[B] so the record reads stale after a mid-run install, and 8c will ask again"
  else
    echo "SKIP jq absent — stamp content not parsed"
  fi
else
  bad "[B] stamp NOT written on failure — a slow live red would deadlock every commit"
fi

# Case C — bare invocation must still run BOTH tiers (no silent coverage loss
# for health.sh --probes / sync-public-mirror.sh).
run_sb
chk "$(grep -q 'alpha ran' <<<"$OUT" && grep -q 'beta ran' <<<"$OUT" && echo yes || echo no)" \
    "[C] bare invocation still runs hermetic AND live probes"
chk "$(grep -q 'gamma ran' <<<"$OUT" && echo no || echo yes)" \
    "[C] bare invocation still honours SAFE_FOR_LIVE=yes (gamma excluded)"

# Case D — bad value is refused, not silently ignored.
run_sb --filter LIVE_RUNTIME=maybe
chk "$([ "$RC" -eq 2 ] && echo yes || echo no)" "[D] --filter LIVE_RUNTIME=maybe exits 2"

# ═══ 3. Gate: check #8c blocks on a stale stamp, passes on a fresh one ══════
GR="$TMPROOT/gaterepo"
mkdir -p "$GR/scripts" "$GR/tests/probes" "$GR/docs" "$GR/home/.claude/gsd-core"
cp "$REPO/scripts/verify-hook-patterns.sh" "$GR/scripts/"
bash "$REPO/tests/probes/lib/gate-fixture-libs.sh" "$REPO" "$GR"   # the gate's staged-lint detectors (#5, #5b); it fails CLOSED without them
cp "$REPO/scripts/run-probes.sh" "$GR/scripts/"
chmod +x "$GR"/scripts/*.sh
: > "$GR/docs/hook-patterns.md"
echo "9.9.9" > "$GR/home/.claude/gsd-core/VERSION"
cp "$SB/tests/probes/probe-alpha.sh" "$GR/tests/probes/"
git -C "$GR" init -q 2>/dev/null
git -C "$GR" config user.email probe@local >/dev/null 2>&1
git -C "$GR" config user.name probe >/dev/null 2>&1
# Stage a probe file only: arms check #8's trigger, no-ops checks 1-7. The scaffolding is
# committed first, so the gate's staged lints (#5, #5b) see only the probe — staging the
# scanner itself would make #5b judge every ALLOW entry against files this fixture lacks.
git -C "$GR" add -A -- . ':!tests/probes/probe-alpha.sh' >/dev/null 2>&1
git -C "$GR" commit -q --no-verify -m base >/dev/null 2>&1
git -C "$GR" add -A >/dev/null 2>&1

run_gate() { GOUT=$(cd "$GR" && HOME="$GR/home" bash scripts/verify-hook-patterns.sh 2>&1); GRC=$?; }

# 3a — no stamp at all reads as stale → block, and the message must name the fix.
run_gate
chk "$([ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[8c] absent stamp BLOCKS (self-bootstraps on a fresh clone)"
chk "$(grep -q -- '--filter LIVE_RUNTIME=yes --stamp' <<<"$GOUT" && echo yes || echo no)" \
    "[8c] block message prints the exact command that clears it"

# 3b — stamp matching the installed key → the gate passes. Records come from the lib, so the
# fixture never re-derives the format (GR's fake HOME: gsd-core 9.9.9, no CC install yet).
LIB="$GR/scripts/lib/live-tier-record.sh"
GREC="$GR/tests/probes/.results/live-tier/status.json"
mkdir -p "$GR/tests/probes/.results/live-tier"
fresh_rec() { HOME="$GR/home" bash "$LIB" fresh > "$GREC"; }
fresh_rec
run_gate
chk "$([ "$GRC" -eq 0 ] && echo yes || echo no)" "[8c] fresh stamp PASSES the gate"

# 3c — an outstanding live red is reported but does NOT block an unrelated commit.
# This is the whole point of the split: the 2026-08-19 incident, inverted.
fresh_rec; jq -c '.failing = ["probe-beta.sh"]' "$GREC" > "$GREC.t" && mv "$GREC.t" "$GREC"
run_gate
chk "$([ "$GRC" -eq 0 ] && echo yes || echo no)" \
    "[8c] outstanding live red does NOT block a commit that stages none of its subjects"
chk "$(grep -q 'probe-beta.sh' <<<"$GOUT" && echo yes || echo no)" \
    "[8c] outstanding live red is still SURFACED, not swallowed"

# 3d — installed version moves (an install happened) → stale again, block.
echo "9.9.10" > "$GR/home/.claude/gsd-core/VERSION"
run_gate
chk "$([ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[8c] a gsd-core install re-arms the block until the live tier re-runs"
echo "9.9.9" > "$GR/home/.claude/gsd-core/VERSION"

# ═══ 4. Gate: a Claude Code change re-arms 8c (2026-10-30) ══════════════════
GV="$GR/home/.local/share/claude/versions"; GL="$GR/home/.local/bin/claude"
mkdir -p "$GV" "$GR/home/.local/bin"
: > "$GV/2.1.1"; ln -s "$GV/2.1.1" "$GL"
fresh_rec
run_gate
chk "$([ "$GRC" -eq 0 ] && echo yes || echo no)" \
    "[4a] same CC builds and active build as recorded → PASSES (control)"

: > "$GV/2.1.2"   # an install: the build list moves, the active link does not
run_gate
chk "$([ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[4b] a new installed CC build BLOCKS until the live tier re-runs"
chk "$(grep -q 'Claude Code builds 2.1.1 2.1.2' <<<"$GOUT" && grep -q -- '--stamp' <<<"$GOUT" && echo yes || echo no)" \
    "[4b] the block names the installed CC builds and the one command"

fresh_rec; ln -sfn "$GV/2.1.2" "$GL"   # same build list, the link switches to the other build
run_gate
chk "$([ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[4c] switching the active link between installed builds BLOCKS (build list unchanged)"

fresh_rec; jq -c 'del(.cc_builds, .cc_active)' "$GREC" > "$GREC.t" && mv "$GREC.t" "$GREC"
run_gate
chk "$([ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[4d] a record from before the CC key (no CC fields) reads stale and BLOCKS once"

ln -sfn "$GV/9.9.99" "$GL"; fresh_rec   # a link that resolves nowhere
run_gate
chk "$([ "$(jq -r .cc_active "$GREC")" = unknown ] && [ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[4e] a dangling claude link records 'unknown', which never matches — BLOCKS even after a fresh run"

rm -f "$GL"; fresh_rec                   # no link at all: a stable observation
run_gate
chk "$([ "$(jq -r .cc_active "$GREC")" = none ] && [ "$GRC" -eq 0 ] && echo yes || echo no)" \
    "[4f] an absent claude link records 'none' and compares stably — PASSES"

mv "$GR/home/.claude/gsd-core/VERSION" "$GR/home/VERSION.off"
jq -c '.cc_builds = ["2.1.1"]' "$GREC" > "$GREC.t" && mv "$GREC.t" "$GREC"
run_gate
chk "$([ "$GRC" -ne 0 ] && echo yes || echo no)" \
    "[4g] with no gsd-core installed, a CC install alone still arms 8c (stale record BLOCKS)"
mv "$GR/home/VERSION.off" "$GR/home/.claude/gsd-core/VERSION"

# ═══ 5. Gate: a live probe green under 8b leaves the failing list (2026-10-30) ═
# Its own fixture repo: a live probe whose LIVE_SUBJECT sits outside dhx/*.js and
# tests/probes/*, so staging the subject alone arms 8b WITHOUT 8a or 8c — the path where
# clearing only in 8c would leave the red replayed forever. The probe passes iff
# $HOME/x-green exists.
G5="$TMPROOT/gate5"
# HOME sits OUTSIDE the fixture repo (2026-11-02): 8b runs the live probe sealed, and the jail mounts
# the candidate tree over the repo path, so an untracked file under it (x-green) would be invisible.
G5H="$TMPROOT/gate5-home"
mkdir -p "$G5/scripts" "$G5/tests/probes" "$G5/docs" "$G5/config" "$G5H/.claude/gsd-core"
cp "$REPO/scripts/verify-hook-patterns.sh" "$REPO/scripts/run-probes.sh" "$G5/scripts/"
cp "$REPO/scripts/sealed-run.sh" "$G5/scripts/"   # 8b runs the live probe sealed against the index (2026-11-02)
bash "$REPO/tests/probes/lib/gate-fixture-libs.sh" "$REPO" "$G5"
chmod +x "$G5"/scripts/*.sh
: > "$G5/docs/hook-patterns.md"
echo "9.9.9" > "$G5H/.claude/gsd-core/VERSION"
echo v1 > "$G5/config/x.tsv"
{ printf '#!/bin/bash\n'
  printf '# %s: yes\n' "$_SFL"
  printf '# %s: yes\n' "$_LRT"
  printf '# %s: config/x.tsv\n' "$_LSJ"
  printf '[ -e "$HOME/x-green" ] && { echo "live-x green"; exit 0; }; echo "live-x red"; exit 1\n'
} > "$G5/tests/probes/probe-live-x.sh"
cp "$SB/tests/probes/probe-alpha.sh" "$G5/tests/probes/"
chmod +x "$G5"/tests/probes/*.sh
git -C "$G5" init -q 2>/dev/null
git -C "$G5" config user.email probe@local >/dev/null 2>&1
git -C "$G5" config user.name probe >/dev/null 2>&1
git -C "$G5" add -A -- . ':!tests/probes/probe-alpha.sh' >/dev/null 2>&1
git -C "$G5" commit -q --no-verify -m base >/dev/null 2>&1
L5="$G5/scripts/lib/live-tier-record.sh"
R5="$G5/tests/probes/.results/live-tier/status.json"
mkdir -p "$G5/tests/probes/.results/live-tier"
red_rec() { HOME="$G5H" bash "$L5" fresh | jq -c '.failing = ["probe-live-x.sh"]' > "$R5"; }
gate5() { G5OUT=$(cd "$G5" && HOME="$G5H" bash scripts/verify-hook-patterns.sh 2>&1); G5RC=$?; }
stage_only() { git -C "$G5" restore --staged -- . >/dev/null 2>&1; git -C "$G5" add -- "$@" >/dev/null 2>&1; }
named() { jq -e '.failing | index("probe-live-x.sh")' "$R5" >/dev/null 2>&1 && echo yes || echo no; }

# 5a — the 8b-only path, probe green: the record drops the name.
red_rec; touch "$G5H/x-green"; echo v2 > "$G5/config/x.tsv"; stage_only config/x.tsv
gate5
chk "$([ "$G5RC" -eq 0 ] && grep -q 'live-x green' <<<"$G5OUT" && echo yes || echo no)" \
    "[5a] (setup) staging only the subject arms 8b alone, and the live probe passes"
chk "$(grep -q 'Running hermetic\|live tier ran against' <<<"$G5OUT" && echo no || echo yes)" \
    "[5a] (setup) neither the hermetic tier nor 8c ran on that commit"
chk "$([ "$(named)" = no ] && jq -e '.cleared[] | select(.probe == "probe-live-x.sh")' "$R5" >/dev/null 2>&1 && echo yes || echo no)" \
    "[5a] a green 8b on the 8b-only path moves the name from failing to cleared"
# … and the next check-#8-armed commit that does not stage the subject no longer names it.
stage_only tests/probes/probe-alpha.sh
gate5
chk "$([ "$G5RC" -eq 0 ] && ! grep -q 'red: probe-live-x.sh' <<<"$G5OUT" && echo yes || echo no)" \
    "[5a] the pre-commit NOTE no longer names the fixed probe"

# 5b — control: still red. 8b blocks the commit staging its subject and writes nothing …
red_rec; rm -f "$G5H/x-green"; stage_only config/x.tsv
gate5
chk "$([ "$G5RC" -ne 0 ] && grep -q 'FAILED: probe-live-x.sh' <<<"$G5OUT" && echo yes || echo no)" \
    "[5b] a still-red live probe BLOCKS a commit staging its own subject"
chk "$(named)" "[5b] … and stays named in the record (only a pass clears)"
# … while a commit that stages none of its subjects proceeds, with the red still in the NOTE.
stage_only tests/probes/probe-alpha.sh
gate5
chk "$([ "$G5RC" -eq 0 ] && grep -q 'red: probe-live-x.sh' <<<"$G5OUT" && echo yes || echo no)" \
    "[5b] the same red does NOT block an unrelated commit and is still named in the NOTE (no deadlock)"

# 5c — a green 8b against a STALE record clears nothing: that record is about to be re-run.
red_rec; jq -c '.gsd_version = "0.0.0-old"' "$R5" > "$R5.t" && mv "$R5.t" "$R5"
touch "$G5H/x-green"; stage_only config/x.tsv
gate5
chk "$(named)" "[5c] a green 8b does not touch a record whose key no longer matches the install"

# 5d — ordering: a full run that STARTED before a commit-time pass and finished after it
# cannot put the red back; a run that starts after it records a genuine red again.
red_rec
K5=$(HOME="$G5H" bash "$L5" key)
T0=$(HOME="$G5H" bash "$L5" now)
HOME="$G5H" bash "$L5" clear probe-live-x.sh >/dev/null
HOME="$G5H" bash "$L5" write --key "$K5" --started "$T0" --passed 0 -- probe-live-x.sh
chk "$([ "$(named)" = no ] && echo yes || echo no)" \
    "[5d] a full run that began before the clear does not resurrect the cleared red"
HOME="$G5H" bash "$L5" write --key "$K5" --started "$(HOME="$G5H" bash "$L5" now)" --passed 0 -- probe-live-x.sh
chk "$(named)" "[5d] a full run that began after the clear records the red again"

# 5e — the lock: a clear waits for a writer holding it, then applies.
red_rec
( flock "$G5/tests/probes/.results/live-tier/.lock" sleep 2 ) & _lk=$!
sleep 0.3
_t=$(date +%s%N)
HOME="$G5H" DHX_LIVE_TIER_LOCK_WAIT=10 bash "$L5" clear probe-live-x.sh >/dev/null
_ms=$(( ($(date +%s%N) - _t) / 1000000 ))
wait "$_lk" 2>/dev/null
chk "$([ "$_ms" -ge 1000 ] && [ "$(named)" = no ] && echo yes || echo no)" \
    "[5e] a clear serializes behind a lock holder (waited ${_ms} ms) and then applies"

# ═══ 6. A linked worktree uses the primary checkout's record (2026-12-12) ═══
# Reuses section 3's fixture repo as the primary. Every verdict is a REAL `git commit` through an
# installed hook: in a linked worktree git exports GIT_DIR to its hooks, which a bare gate run
# would not show. DHX_RED_COMMIT is unset so an armed outer commit cannot excuse a fixture's.
GREC_DIR="$GR/tests/probes/.results/live-tier"
rm -rf "$GREC_DIR"
printf '#!/bin/bash\nexec bash scripts/verify-hook-patterns.sh\n' > "$GR/.git/hooks/pre-commit"
chmod +x "$GR/.git/hooks/pre-commit"
WA="$TMPROOT/lane-a"; WB="$TMPROOT/lane-b"
git -C "$GR" worktree add -q -b lane-a "$WA" >/dev/null 2>&1
git -C "$GR" worktree add -q --detach "$WB" >/dev/null 2>&1   # as the checkout a prepared merge commits in
[ -f "$WA/.git" ] && [ -f "$WB/.git" ] || bad "[6] fixture setup: git worktree add failed"
commit6() { # <checkout> → C6OUT, C6=landed|refused (read from HEAD, never from the exit code alone)
  local before; before=$(git -C "$1" rev-parse HEAD)
  C6OUT=$(env -u DHX_RED_COMMIT HOME="$GR/home" git -C "$1" commit -qm six 2>&1)
  [ "$(git -C "$1" rev-parse HEAD)" = "$before" ] && C6=refused || C6=landed
}
block6() { grep -A8 '^BLOCKED: the live-runtime probe tier' <<<"$C6OUT"; }
# Each checkout stages a file that arms 8c: the primary and lane-a a probe, lane-b a hook.
mkdir -p "$WA/tests/probes"; cp "$SB/tests/probes/probe-alpha.sh" "$WA/tests/probes/"; git -C "$WA" add -- tests/probes/probe-alpha.sh
mkdir -p "$WB/dhx"; echo '// Patterns: none' > "$WB/dhx/dhx-six.js"; git -C "$WB" add -- dhx/dhx-six.js
git -C "$GR" add -- tests/probes/probe-alpha.sh

# 6a — no record in the primary: refused in the worktree with the primary's own block.
commit6 "$GR"; P6=$(block6)
for w in "$WA" "$WB"; do
  commit6 "$w"
  chk "$([ "$C6" = refused ] && [ -n "$P6" ] && [ "$(block6)" = "$P6" ] && echo yes || echo no)" \
      "[6a] absent record: ${w##*/} is refused with the same block as the primary"
done

# 6b — the writer, run from a worktree. beta reds, so the record names what THIS run saw.
cp "$SB/tests/probes/probe-beta.sh" "$WA/tests/probes/"
HOME="$GR/home" bash "$WA/scripts/run-probes.sh" --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=yes --stamp >/dev/null 2>&1
rm -f "$WA/tests/probes/probe-beta.sh"
chk "$(jq -e '.failing == ["probe-beta.sh"]' "$GREC_DIR/status.json" >/dev/null 2>&1 && echo yes || echo no)" \
    "[6b] --stamp run from a linked worktree writes the primary's tests/probes/.results/live-tier/status.json"
chk "$([ -e "$WA/tests/probes/.results/live-tier" ] && echo no || echo yes)" \
    "[6b] … and leaves no record in the worktree"

# 6c — that record gone stale (an install): refused everywhere, again with one block.
echo "9.9.11" > "$GR/home/.claude/gsd-core/VERSION"
commit6 "$GR"; P6=$(block6)
for w in "$WA" "$WB"; do
  commit6 "$w"
  chk "$([ "$C6" = refused ] && grep -q 'last ran: gsd-core 9.9.9;' <<<"$P6" && [ "$(block6)" = "$P6" ] && echo yes || echo no)" \
      "[6c] stale record: ${w##*/} is refused with the same block as the primary"
done
echo "9.9.9" > "$GR/home/.claude/gsd-core/VERSION"

# 6d — fresh again: the one run above clears every checkout, the one that ran nothing included.
for w in "$WA" "$WB" "$GR"; do
  commit6 "$w"
  chk "$([ "$C6" = landed ] && echo yes || echo no)" \
      "[6d] one live-tier run clears 8c in ${w##*/}: the commit lands"
done

echo
echo "$pass passed, $fail failed"
exit $((fail > 0 ? 1 : 0))
