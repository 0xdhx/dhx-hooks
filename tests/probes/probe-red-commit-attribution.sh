#!/bin/bash
# probe-red-commit-attribution.sh
#
# SAFE_FOR_LIVE: yes  (every case runs inside a throwaway `git init` repo under
#                      mktemp, carrying copies of the gate + runner + the
#                      commit-msg hook; the only $HOME read is
#                      ~/.claude/gsd-core/VERSION to satisfy check #8c inside
#                      the fixture; never mutates the live repo, index,
#                      history, or .git/hooks)
# RUNTIME: ~10s
#
# INVARIANT: DHX_RED_COMMIT=1 buys PERMISSION TO BE RED, never a general bypass,
# and never silence. It is honoured only when every probe in the tier's `red:`
# roster is a probe file THIS COMMIT STAGES — the mechanical statement of "a
# TDD-RED commit is red because of its own new assertion".
#
#   green parent shape (reds are all staged)  -> ALLOWED, no friction
#   inherited red (any red not staged)        -> REFUSED, naming the unattributed reds
#   no reason given                           -> REFUSED before the tier runs
#   commit-msg audit hook not wired           -> REFUSED fail-closed
#
# WHY ATTRIBUTION AND NOT A RECONSTRUCTED PARENT. The brief proposed running the
# tier against a `git archive HEAD` export. Measured 2026-08-23 at HEAD a074657,
# against a live tree that is green:
#     git archive HEAD                     -> 4 false reds
#     git worktree add --detach            -> VETOED by the XR-29 reftxn guard
#     git clone --shared                   -> 2 false reds
#     git clone --shared + install-hooks   -> 1 false red, IRREDUCIBLE
# The irreducible one is probe-v1-1-1-gate.sh: it is in the hermetic tier and
# shells out to verify-hooks.sh, which asserts that ~/.claude/hooks/* symlinks
# resolve into /home/dhx/repos/hooks/dhx/. No copy of the repo at any other path
# can satisfy that. Every parent-reconstruction design therefore has a false-red
# floor, and a gate that false-reds refuses LEGITIMATE TDD-RED commits — pushing
# people to `--no-verify`, which is wider AND equally untraceable. Attribution
# needs no reconstruction: it reads the roster of the run that already happened.
#
# Historical discrimination (both directions, real commits):
#   24afeee  staged session-start.sh + registry-prompt.sh + probe-schedule-wiring.sh;
#            reds were RAT-04 / RAT-01 / DRIFT-ALLOW-03 / gsd-diverging-files /
#            drift-detection — none staged  -> REFUSED (it is the one known misuse)
#   f8fbab1  staged two brand-new probe files; those two were the reds -> ALLOWED
#
# Backs: .planning/backlog/2026-08-23-red-commit-optout-is-a-general-untraceable-bypass.md
#
# Run: bash tests/probes/probe-red-commit-attribution.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../.." && pwd)"
# The sealed runner swaps in a pinned view of the delivery folder when it exists; point it at a path that
# does not, so no cell reads the live ~/.local/share/dhx-guards.
DHX_GUARDS_HOME="${TMPDIR:-/tmp}/probe-rca-no-delivery-folder-$$-$RANDOM"; export DHX_GUARDS_HOME   # never created
PASS=0
FAIL=0
TMPS=()
cleanup() { local t; for t in "${TMPS[@]:-}"; do [ -n "$t" ] && rm -rf "$t"; done; }
trap cleanup EXIT

assert() {
  local name="$1" cond="$2"
  if [[ "$cond" == "true" ]]; then echo "OK   $name"; PASS=$((PASS+1))
  else echo "FAIL $name"; FAIL=$((FAIL+1)); fi
}

# sandbox <out-var> [wire_audit_hook:yes|no] -> sets <out-var> to the tmp repo path
# OUT-VAR, never `X=$(sandbox …)`: a builder run inside $( ) is a subshell, so its setup
# gate's `exit 1` would stop only the subshell, the caller would carry on with an empty path
# into `git -C ""` (= the real repo), and `TMPS+=` would be discarded (the sandbox leaked).
# 2026-09-25 fixture-setup brief.
sandbox() {
  local _out="$1" wire="${2:-yes}" t
  t=$(mktemp -d)
  [[ -n "$t" && -d "$t" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — refusing to build the sandbox in the real repo"; exit 1; }
  TMPS+=("$t")
  mkdir -p "$t/scripts/hooks" "$t/tests/probes" "$t/docs" "$t/dhx"
  cp "$REPO/scripts/verify-hook-patterns.sh" "$t/scripts/"
  bash "$REPO/tests/probes/lib/gate-fixture-libs.sh" "$REPO" "$t"   # the gate's staged-lint detectors (#5, #5b); it fails CLOSED without them
  cp "$REPO/scripts/run-probes.sh" "$t/scripts/"
  # 2026-10-31 (validated activation): 8d runs the staged probes through the sealed runner beside the
  # verifier, so the fixture carries it too.
  cp "$REPO/scripts/sealed-run.sh" "$t/scripts/"
  cp "$REPO/scripts/verify-multi-cc-results.sh" "$t/scripts/"
  cp "$REPO/scripts/hooks/commit-msg" "$t/scripts/hooks/" 2>/dev/null || true
  chmod +x "$t/scripts/verify-hook-patterns.sh" "$t/scripts/verify-multi-cc-results.sh" \
           "$t/scripts/hooks/commit-msg" 2>/dev/null || true
  : > "$t/docs/hook-patterns.md"
  : > "$t/docs/decisions.md"
  # check #8c: seed a live-tier stamp matching the installed gsd-core so the
  # freshness branch is satisfied and cannot masquerade as this probe's verdict.
  mkdir -p "$t/tests/probes/.results/live-tier"
  # Fresh by construction: the record lib writes the installed key (gsd-core + Claude Code), so this
  # fixture never re-derives the record format (2026-10-30).
  bash "$REPO/scripts/lib/live-tier-record.sh" fresh > "$t/tests/probes/.results/live-tier/status.json"
  git -C "$t" init -q
  [[ "$(git -C "$t" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$t" && pwd -P)" ]] \
    || { echo "FAIL fixture setup: $t is not its own git toplevel — refusing git config/add/commit"; exit 1; }
  git -C "$t" config user.email p@example.invalid
  git -C "$t" config user.name Probe
  git -C "$t" add -A >/dev/null 2>&1
  git -C "$t" commit -q -m base --no-verify >/dev/null 2>&1
  if [ "$wire" = "yes" ] && [ -f "$t/scripts/hooks/commit-msg" ]; then
    ln -sf "$t/scripts/hooks/commit-msg" "$t/.git/hooks/commit-msg"
  fi
  printf -v "$_out" '%s' "$t"
}

# write_probe <repo> <name> <exit-rc>
write_probe() {
  printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# LIVE_RUNTIME: no\nexit %s\n' "$3" \
    > "$1/tests/probes/$2"
  chmod +x "$1/tests/probes/$2"
}

echo "=== check #8d: attribution ==="

# ---- CASE 1: every red is staged -> ALLOWED ---------------------------------
sandbox T1 yes
write_probe "$T1" probe-fixture-mine.sh 1          # red, and staged below
git -C "$T1" add -f tests/probes/probe-fixture-mine.sh >/dev/null 2>&1
write_probe "$T1" probe-fixture-peer-unsaved.sh 1  # a peer's red left on disk, NOT staged (AC-4)
OUT1=$(cd "$T1" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="red half of a pair" \
        bash scripts/verify-hook-patterns.sh 2>&1); RC1=$?
assert "1: red caused ONLY by a staged probe -> allowed (exit 0)" \
  "$([[ "$RC1" -eq 0 ]] && echo true || echo false)"
assert "1: says the opt-out was honoured" \
  "$(grep -q 'DHX_RED_COMMIT=1 honoured' < <(printf '%s' "$OUT1") && echo true || echo false)"
assert "1: names the red it attributed to this commit" \
  "$(grep -q 'attributed red: probe-fixture-mine.sh' < <(printf '%s' "$OUT1") && echo true || echo false)"
assert "1: the staged probes ran in a sealed copy of the commit's bytes (2026-10-31)" \
  "$(grep -q 'in a sealed copy of this commit' < <(printf '%s' "$OUT1") && echo true || echo false)"
assert "1: a red probe left unstaged on disk never runs (the commit's bytes, not the worktree's)" \
  "$(grep -q 'probe-fixture-peer-unsaved.sh' < <(printf '%s' "$OUT1") && echo false || echo true)"

# ---- CASE 2: an inherited red is not the flagged commit's concern -----------
# The shape of 24afeee: a probe IS staged, but the red is somewhere else. Until 2026-10-31 the
# whole tier ran here and refused it. Under validated activation (ruling F1) the flagged commit
# runs ONLY its staged probes, sealed; the inherited red is the worker's, and the revision never
# goes live while it is red. So: allowed, the opt-out reads unnecessary, the inherited red is
# never attributed (and never even run here).
sandbox T2 yes
write_probe "$T2" probe-fixture-mine.sh 0          # staged, and green
write_probe "$T2" probe-fixture-inherited.sh 1     # red, NOT staged
git -C "$T2" add -f tests/probes/probe-fixture-inherited.sh >/dev/null 2>&1
git -C "$T2" commit -q -m "pre-existing red" --no-verify >/dev/null 2>&1
git -C "$T2" add -f tests/probes/probe-fixture-mine.sh >/dev/null 2>&1
OUT2=$(cd "$T2" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="trying it on" \
        bash scripts/verify-hook-patterns.sh 2>&1); RC2=$?
assert "2: only the staged (green) probe runs -> allowed (exit 0)" \
  "$([[ "$RC2" -eq 0 ]] && echo true || echo false)"
assert "2: the inherited red is never run at commit (the worker's job)" \
  "$(grep -q 'probe-fixture-inherited.sh' < <(printf '%s' "$OUT2") && echo false || echo true)"
assert "2: says the opt-out was unnecessary (its staged probe is green)" \
  "$(grep -q 'was unnecessary' < <(printf '%s' "$OUT2") && echo true || echo false)"
assert "2: points at diagnosis, never at a wider bypass" \
  "$(grep -qi 'no-verify' < <(printf '%s' "$OUT2") && echo false || echo true)"
assert "2: does NOT name the staged-but-green probe as unattributed" \
  "$(grep -q 'unattributed red: probe-fixture-mine.sh' < <(printf '%s' "$OUT2") && echo false || echo true)"

# ---- CASE 3: no reason -> REFUSED, and before the tier runs -----------------
sandbox T3 yes
write_probe "$T3" probe-fixture-mine.sh 1
git -C "$T3" add -f tests/probes/probe-fixture-mine.sh >/dev/null 2>&1
OUT3=$(cd "$T3" && DHX_RED_COMMIT=1 bash scripts/verify-hook-patterns.sh 2>&1); RC3=$?
assert "3: no DHX_RED_COMMIT_REASON -> REFUSED" \
  "$([[ "$RC3" -ne 0 ]] && echo true || echo false)"
assert "3: the refusal names the missing reason" \
  "$(grep -q 'DHX_RED_COMMIT_REASON' < <(printf '%s' "$OUT3") && echo true || echo false)"
assert "3: refuses BEFORE paying for the tier run" \
  "$(grep -q 'Running hermetic probe tier' < <(printf '%s' "$OUT3") && echo false || echo true)"

# ---- CASE 4: audit hook not wired -> REFUSED fail-closed --------------------
sandbox T4 no
write_probe "$T4" probe-fixture-mine.sh 1
git -C "$T4" add -f tests/probes/probe-fixture-mine.sh >/dev/null 2>&1
OUT4=$(cd "$T4" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="red half" \
        bash scripts/verify-hook-patterns.sh 2>&1); RC4=$?
assert "4: commit-msg audit hook unwired -> REFUSED (fail closed)" \
  "$([[ "$RC4" -ne 0 ]] && echo true || echo false)"
assert "4: the refusal prints the installer command" \
  "$(grep -q 'install-hooks.sh' < <(printf '%s' "$OUT4") && echo true || echo false)"

# ---- CASE 5: opt-out set but the tier is green -> allowed, and says so ------
sandbox T5 yes
write_probe "$T5" probe-fixture-mine.sh 0
git -C "$T5" add -f tests/probes/probe-fixture-mine.sh >/dev/null 2>&1
OUT5=$(cd "$T5" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="belt and braces" \
        bash scripts/verify-hook-patterns.sh 2>&1); RC5=$?
assert "5: green tier under the opt-out -> allowed" \
  "$([[ "$RC5" -eq 0 ]] && echo true || echo false)"
assert "5: tells the operator the opt-out was unnecessary" \
  "$(grep -q 'was unnecessary' < <(printf '%s' "$OUT5") && echo true || echo false)"

echo
echo "=== check #8b: a LIVE probe under the opt-out (2026-10-30) ==="
# 8b runs every LIVE_RUNTIME: yes probe whose own file or LIVE_SUBJECT is staged.
# Until 2026-10-30 it never read DHX_RED_COMMIT, so the RED half of a live probe
# could not be committed at all. The honour rule is 8d's, restated for a live
# probe: red is permitted only when the probe FILE is staged and none of its
# LIVE_SUBJECT files are (a red live probe whose subject is staged is a fix
# commit, and a fix commit must be green). These cells drive a REAL `git commit`
# through the wired gate + commit-msg, so "lands with the trailer" is read back
# out of history, not inferred from a pending file.

# write_live_probe <repo> <name> <exit-rc> <subject>
write_live_probe() {
  printf '#!/bin/bash\n# SAFE_FOR_LIVE: yes\n# LIVE_RUNTIME: yes\n# LIVE_SUBJECT: %s\nexit %s\n' "$4" "$3" \
    > "$1/tests/probes/$2"
  chmod +x "$1/tests/probes/$2"
}

# live_sandbox <out-var>: a sandbox with the gate wired as pre-commit and a
# committed live subject, so a cell stages exactly what it means to stage.
live_sandbox() {
  local _o="$1" _t
  sandbox _t yes
  printf '#!/bin/bash\nexec bash "$(git rev-parse --show-toplevel)/scripts/verify-hook-patterns.sh"\n' \
    > "$_t/.git/hooks/pre-commit"
  chmod +x "$_t/.git/hooks/pre-commit"
  printf '#!/bin/bash\n// fixture live subject\n' > "$_t/dhx/fixture-subject.js"
  git -C "$_t" add -f dhx/fixture-subject.js >/dev/null 2>&1
  git -C "$_t" commit -q --no-verify -m "fixture subject" >/dev/null 2>&1
  printf -v "$_o" '%s' "$_t"
}

roster_of() { git -C "$1" log -1 --format='%(trailers:key=DHX-Red-Probes,valueonly)' 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//'; }

# ---- CASE 12: live-only RED -> lands, trailer names the live probe ----------
live_sandbox T12
write_live_probe "$T12" probe-fixture-live.sh 1 dhx/fixture-subject.js
git -C "$T12" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
H12=$(git -C "$T12" rev-parse HEAD)
OUT12=$(cd "$T12" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="live red half" \
         git commit -q -m "test(fixture): live red half" 2>&1); RC12=$?
assert "12: red live probe staged alone under the opt-out -> the commit LANDS" \
  "$([[ "$RC12" -eq 0 ]] && [ "$(git -C "$T12" rev-parse HEAD)" != "$H12" ] && echo true || echo false)"
assert "12: 8b prints the same attributed-red line 8d prints" \
  "$(grep -q 'attributed red: probe-fixture-live.sh' < <(printf '%s' "$OUT12") && echo true || echo false)"
assert "12: the DHX-Red-Probes trailer in history names the live probe" \
  "$([ "$(roster_of "$T12")" = "probe-fixture-live.sh" ] && echo true || echo false)"
assert "12: does not claim the opt-out was unnecessary when 8b used it" \
  "$(grep -q 'was unnecessary' < <(printf '%s' "$OUT12") && echo false || echo true)"

# ---- CASE 13: red live probe + its staged SUBJECT under the flag -> refused --
live_sandbox T13
write_live_probe "$T13" probe-fixture-live.sh 1 dhx/fixture-subject.js
echo "// the fix" >> "$T13/dhx/fixture-subject.js"
git -C "$T13" add -f tests/probes/probe-fixture-live.sh dhx/fixture-subject.js >/dev/null 2>&1
H13=$(git -C "$T13" rev-parse HEAD)
OUT13=$(cd "$T13" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="sneaking a fix past a red" \
         git commit -q -m "fix(fixture): subject" 2>&1); RC13=$?
assert "13: red live probe with its LIVE_SUBJECT staged -> REFUSED under the flag" \
  "$([[ "$RC13" -ne 0 ]] && [ "$(git -C "$T13" rev-parse HEAD)" = "$H13" ] && echo true || echo false)"
assert "13: the refusal names the probe and the leg that failed (subject staged)" \
  "$(grep -qE 'unattributed red: probe-fixture-live\.sh.*subject.*staged' < <(printf '%s' "$OUT13") && echo true || echo false)"
assert "13: and names the staged subject file on its own line" \
  "$(grep -qx '    staged subject: dhx/fixture-subject.js' < <(printf '%s' "$OUT13") && echo true || echo false)"

# ---- CASE 14: only the SUBJECT staged, probe red, flag set -> refused --------
# The probe file is not in this commit, so its red cannot be this commit's own
# new assertion — the live shape of an inherited red.
live_sandbox T14
write_live_probe "$T14" probe-fixture-live.sh 1 dhx/fixture-subject.js
git -C "$T14" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
git -C "$T14" commit -q --no-verify -m "pre-existing live red" >/dev/null 2>&1
echo "// a change" >> "$T14/dhx/fixture-subject.js"
git -C "$T14" add -f dhx/fixture-subject.js >/dev/null 2>&1
OUT14=$(cd "$T14" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="riding an old red" \
         bash scripts/verify-hook-patterns.sh 2>&1); RC14=$?
assert "14: red live probe armed by its subject alone -> REFUSED under the flag" \
  "$([[ "$RC14" -ne 0 ]] && grep -q 'unattributed red: probe-fixture-live.sh' < <(printf '%s' "$OUT14") && echo true || echo false)"

# ---- CASE 15: no flag -> 8b refuses a red live probe exactly as before -------
live_sandbox T15
write_live_probe "$T15" probe-fixture-live.sh 1 dhx/fixture-subject.js
git -C "$T15" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
OUT15=$(cd "$T15" && bash scripts/verify-hook-patterns.sh 2>&1); RC15=$?
assert "15: without the flag a red live probe -> REFUSED" \
  "$([[ "$RC15" -ne 0 ]] && echo true || echo false)"
assert "15: with the pre-existing 8b FAILED line, unchanged" \
  "$(grep -q 'FAILED: probe-fixture-live.sh (staged subject: tests/probes/probe-fixture-live.sh)' < <(printf '%s' "$OUT15") && echo true || echo false)"
assert "15: and leaves no roster handoff behind" \
  "$([ -f "$T15/.git/dhx-red-probes.pending" ] && echo false || echo true)"

# ---- CASE 16: hermetic red + live red in one commit -> ONE trailer, both -----
# 8d writes the roster first; 8b must merge into it, never clobber it.
live_sandbox T16
write_probe "$T16" probe-fixture-mine.sh 1
write_live_probe "$T16" probe-fixture-live.sh 1 dhx/fixture-subject.js
git -C "$T16" add -f tests/probes/probe-fixture-mine.sh tests/probes/probe-fixture-live.sh >/dev/null 2>&1
OUT16=$(cd "$T16" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="both halves red" \
         git commit -q -m "test(fixture): hermetic + live red" 2>&1); RC16=$?
R16=" $(roster_of "$T16") "
assert "16: hermetic + live red, both staged -> the commit lands" \
  "$([[ "$RC16" -eq 0 ]] && echo true || echo false)"
assert "16: the trailer names the hermetic red" \
  "$([[ "$R16" == *" probe-fixture-mine.sh "* ]] && echo true || echo false)"
assert "16: the trailer names the live red" \
  "$([[ "$R16" == *" probe-fixture-live.sh "* ]] && echo true || echo false)"

# ---- CASE 17: a STALE handoff (stamp != HEAD) is replaced, not appended to ---
live_sandbox T17
printf '%s\nprobe-stale-leftover.sh\n' "0000000000000000000000000000000000000000" \
  > "$T17/.git/dhx-red-probes.pending"
write_live_probe "$T17" probe-fixture-live.sh 1 dhx/fixture-subject.js
git -C "$T17" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
( cd "$T17" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="live red half" \
    git commit -q -m "test(fixture): live red over a stale drop" ) >/dev/null 2>&1
assert "17: a stale drop's names never reach the trailer" \
  "$([ "$(roster_of "$T17")" = "probe-fixture-live.sh" ] && echo true || echo false)"

# ---- CASE 18: a probe that names ITSELF as its LIVE_SUBJECT -> refused -------
# Its own file is one of its declared subjects, so staging it stages a subject:
# the declaration says it can never be RED-committed. Found by the close review
# of this change (round 1, 2026-10-30), which landed exactly this commit.
live_sandbox T18
write_live_probe "$T18" probe-fixture-self.sh 1 tests/probes/probe-fixture-self.sh
git -C "$T18" add -f tests/probes/probe-fixture-self.sh >/dev/null 2>&1
H18=$(git -C "$T18" rev-parse HEAD)
OUT18=$(cd "$T18" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="self-subject red half" \
         git commit -q -m "test(fixture): self-subject red" 2>&1); RC18=$?
assert "18: red probe whose LIVE_SUBJECT is itself -> REFUSED under the flag" \
  "$([[ "$RC18" -ne 0 ]] && [ "$(git -C "$T18" rev-parse HEAD)" = "$H18" ] && echo true || echo false)"
assert "18: names it as a subject-staged unattributed red" \
  "$(grep -q 'unattributed red: probe-fixture-self.sh (subject staged)' < <(printf '%s' "$OUT18") && echo true || echo false)"

# ---- CASE 19: a red live probe check 8e could not re-check -> refused --------
# 8e re-runs a rostered name with --filter SAFE_FOR_LIVE=yes, so honouring a
# probe tagged otherwise would land a RED whose GREEN pair nothing enforces.
# Found by the close review of this change (round 2, 2026-10-30).
live_sandbox T19
printf '#!/bin/bash\n# SAFE_FOR_LIVE: no\n# LIVE_RUNTIME: yes\n# LIVE_SUBJECT: dhx/fixture-subject.js\nexit 1\n' \
  > "$T19/tests/probes/probe-fixture-unsafe.sh"
chmod +x "$T19/tests/probes/probe-fixture-unsafe.sh"
git -C "$T19" add -f tests/probes/probe-fixture-unsafe.sh >/dev/null 2>&1
H19=$(git -C "$T19" rev-parse HEAD)
OUT19=$(cd "$T19" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="unsafe live red half" \
         git commit -q -m "test(fixture): unsafe live red" 2>&1); RC19=$?
assert "19: red live probe not SAFE_FOR_LIVE: yes -> REFUSED under the flag" \
  "$([[ "$RC19" -ne 0 ]] && [ "$(git -C "$T19" rev-parse HEAD)" = "$H19" ] && echo true || echo false)"
assert "19: the refusal names the 8e leg" \
  "$(grep -q 'unattributed red: probe-fixture-unsafe.sh (not SAFE_FOR_LIVE: yes, so check 8e could not re-check it)' < <(printf '%s' "$OUT19") && echo true || echo false)"

# ---- CASE 20: a subject that LOOKS like a trailer still gets a parsed roster --
# "test: live red" matches a trailer's shape, but git never parses a lone
# subject as a trailer block; commit-msg must still separate the trailers from
# it. Found by the close review of this change (round 2, 2026-10-30).
live_sandbox T20
write_live_probe "$T20" probe-fixture-live.sh 1 dhx/fixture-subject.js
git -C "$T20" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
( cd "$T20" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="live red half" \
    git commit -q -m "test: live red" ) >/dev/null 2>&1; RC20=$?
assert "20: a trailer-shaped subject still lands" \
  "$([[ "$RC20" -eq 0 ]] && echo true || echo false)"
assert "20: and git parses its DHX-Red-Probes trailer" \
  "$([ "$(roster_of "$T20")" = "probe-fixture-live.sh" ] && echo true || echo false)"
assert "20: and its DHX-Red-Commit trailer" \
  "$([ "$(git -C "$T20" log -1 --format='%(trailers:key=DHX-Red-Commit,valueonly)' | head -1)" = "live red half" ] && echo true || echo false)"

# ---- 8b ARMS ON ITS OWN: a LIVE_SUBJECT outside dhx/*.js and tests/probes/* ----
# Check #8 arms on dhx/*.js or tests/probes/*. Until 2026-10-30 8b sat inside
# that arming, so a commit staging only a subject outside it (5 of 8 live probes
# declare one) never ran the live probe guarding it. 8b now arms on its own:
# any staged live probe file or LIVE_SUBJECT runs 8b, without the hermetic tier
# (8a) or the live-tier freshness check (8c), which stay on check #8's arming.
# The subject here is a config file, the shape of config/cc-matcher-routing.tsv;
# a dhx/*.sh subject would also trip checks #1-#7, which judge hook scripts.

# nonjs_sandbox <out-var> <probe-rc>: a wired sandbox whose live probe guards
# config/fixture-subject.tsv; probe and subject are both already committed.
nonjs_sandbox() {
  local _o="$1" _t
  sandbox _t yes
  printf '#!/bin/bash\nexec bash "$(git rev-parse --show-toplevel)/scripts/verify-hook-patterns.sh"\n' \
    > "$_t/.git/hooks/pre-commit"
  chmod +x "$_t/.git/hooks/pre-commit"
  mkdir -p "$_t/config"
  printf 'key\tvalue\n' > "$_t/config/fixture-subject.tsv"
  write_live_probe "$_t" probe-fixture-live.sh "$2" config/fixture-subject.tsv
  git -C "$_t" add -f config/fixture-subject.tsv tests/probes/probe-fixture-live.sh >/dev/null 2>&1
  git -C "$_t" commit -q --no-verify -m "fixture subject + live probe" >/dev/null 2>&1
  printf 'k2\tv2\n' >> "$_t/config/fixture-subject.tsv"
  git -C "$_t" add -f config/fixture-subject.tsv >/dev/null 2>&1
  printf -v "$_o" '%s' "$_t"
}

# ---- CASE 21: non-js subject staged alone, probe red, no flag -> refused -----
nonjs_sandbox T21 1
H21=$(git -C "$T21" rev-parse HEAD)
OUT21=$(cd "$T21" && git commit -q -m "chore: edit the subject" 2>&1); RC21=$?
assert "21: a non-js LIVE_SUBJECT staged alone runs its live probe" \
  "$(grep -q 'Running live probe probe-fixture-live.sh' < <(printf '%s' "$OUT21") && echo true || echo false)"
assert "21: and the red live probe REFUSES the commit" \
  "$([[ "$RC21" -ne 0 ]] && [ "$(git -C "$T21" rev-parse HEAD)" = "$H21" ] && grep -q 'FAILED: probe-fixture-live.sh (staged subject: config/fixture-subject.tsv)' < <(printf '%s' "$OUT21") && echo true || echo false)"
assert "21: without running the hermetic tier" \
  "$(grep -q 'Running hermetic probe tier' < <(printf '%s' "$OUT21") && echo false || echo true)"

# ---- CASE 22: same, probe green -> lands, still no hermetic tier -------------
nonjs_sandbox T22 0
H22=$(git -C "$T22" rev-parse HEAD)
OUT22=$(cd "$T22" && git commit -q -m "chore: edit the subject" 2>&1); RC22=$?
assert "22: a green live probe armed by a non-js subject lets the commit LAND" \
  "$([[ "$RC22" -eq 0 ]] && [ "$(git -C "$T22" rev-parse HEAD)" != "$H22" ] && grep -q 'Running live probe probe-fixture-live.sh' < <(printf '%s' "$OUT22") && echo true || echo false)"
assert "22: without running the hermetic tier" \
  "$(grep -q 'Running hermetic probe tier' < <(printf '%s' "$OUT22") && echo false || echo true)"

# ---- CASE 23: non-js subject alone under the flag -> unattributed red --------
nonjs_sandbox T23 1
H23=$(git -C "$T23" rev-parse HEAD)
OUT23=$(cd "$T23" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="riding an old red" \
         git commit -q -m "chore: edit the subject" 2>&1); RC23=$?
assert "23: red live probe armed by a non-js subject alone -> REFUSED under the flag" \
  "$([[ "$RC23" -ne 0 ]] && [ "$(git -C "$T23" rev-parse HEAD)" = "$H23" ] && grep -q 'unattributed red: probe-fixture-live.sh (probe file not staged; subject staged)' < <(printf '%s' "$OUT23") && echo true || echo false)"

# ---- CASE 24: the flag's preconditions still bind when 8b arms alone ---------
# 8b honours the flag only under 8d's reason + wired-commit-msg preconditions;
# arming 8b without check #8 must not arm it without them.
nonjs_sandbox T24 1
OUT24=$(cd "$T24" && DHX_RED_COMMIT=1 bash scripts/verify-hook-patterns.sh 2>&1); RC24=$?
assert "24: the flag with no reason is refused when 8b arms alone" \
  "$([[ "$RC24" -ne 0 ]] && grep -q 'DHX_RED_COMMIT=1 requires DHX_RED_COMMIT_REASON' < <(printf '%s' "$OUT24") && echo true || echo false)"

# ---- CASE 25: nothing a live probe owns is staged -> no live probe runs ------
nonjs_sandbox T25 1
git -C "$T25" reset -q -- config/fixture-subject.tsv
echo "notes" > "$T25/docs/notes.md"
git -C "$T25" add -f docs/notes.md >/dev/null 2>&1
OUT25=$(cd "$T25" && bash scripts/verify-hook-patterns.sh 2>&1); RC25=$?
assert "25: no live probe file or LIVE_SUBJECT staged, check #8 unarmed -> no live probe runs" \
  "$([[ "$RC25" -eq 0 ]] && ! grep -q 'Running live probe' < <(printf '%s' "$OUT25") && echo true || echo false)"

# ---- CASE 26: 8c stays on check #8's arming (operator ruling 2026-10-30) -----
# A stale live-tier stamp blocks a commit that arms check #8, never one that
# arms 8b alone: 8b runs the staged probe directly, whatever the stamp says.
nonjs_sandbox T26 0
printf '{"gsd_version":"0.0.0-stale","ran_at":"1970-01-01T00:00:00Z","passed":0,"failing":[]}\n' \
  > "$T26/tests/probes/.results/live-tier/status.json"
OUT26=$(cd "$T26" && bash scripts/verify-hook-patterns.sh 2>&1); RC26=$?
assert "26: a stale live-tier stamp does not block a commit that arms 8b alone" \
  "$([[ "$RC26" -eq 0 ]] && ! grep -q 'live-runtime probe tier has not run' < <(printf '%s' "$OUT26") && echo true || echo false)"

# ---- CASE 27: a PEER's unstaged red copy of a live probe does not red a correct fix ----
# Tier-load brief AC-4 cell (1), 2026-11-02: 8b ran the WORKTREE copy of a live probe armed by a
# staged subject, so a peer's uncommitted red edit to that probe refused a correct commit. 8b now
# runs the probe sealed against this commit's index. Pair: case 28 (the other direction).
live_sandbox T27
write_live_probe "$T27" probe-fixture-live.sh 0 dhx/fixture-subject.js
git -C "$T27" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
git -C "$T27" commit -q --no-verify -m "fixture live probe, green" >/dev/null 2>&1
write_live_probe "$T27" probe-fixture-live.sh 1 dhx/fixture-subject.js   # the peer's red edit, never staged
echo "// a correct change" >> "$T27/dhx/fixture-subject.js"
git -C "$T27" add -f dhx/fixture-subject.js >/dev/null 2>&1
H27=$(git -C "$T27" rev-parse HEAD)
OUT27=$(cd "$T27" && git commit -q -m "fix(fixture): subject" 2>&1); RC27=$?
assert "27: a peer's unstaged red copy of the live probe does not refuse a commit staging its subject" \
  "$([[ "$RC27" -eq 0 ]] && [ "$(git -C "$T27" rev-parse HEAD)" != "$H27" ] && echo true || echo false)"
assert "27: the live probe still ran (sealed), armed by the staged subject" \
  "$(grep -q 'Running live probe probe-fixture-live.sh .*sealed' < <(printf '%s' "$OUT27") && echo true || echo false)"

# ---- CASE 28: the STAGED live probe is judged, not its disk copy ------------------
live_sandbox T28
write_live_probe "$T28" probe-fixture-live.sh 0 dhx/fixture-subject.js
git -C "$T28" add -f tests/probes/probe-fixture-live.sh >/dev/null 2>&1
git -C "$T28" commit -q --no-verify -m "fixture live probe, green" >/dev/null 2>&1
write_live_probe "$T28" probe-fixture-live.sh 1 dhx/fixture-subject.js
echo "// a change" >> "$T28/dhx/fixture-subject.js"
git -C "$T28" add -f tests/probes/probe-fixture-live.sh dhx/fixture-subject.js >/dev/null 2>&1
write_live_probe "$T28" probe-fixture-live.sh 0 dhx/fixture-subject.js   # disk green; the index keeps the red
H28=$(git -C "$T28" rev-parse HEAD)
OUT28=$(cd "$T28" && git commit -q -m "fix(fixture): subject" 2>&1); RC28=$?
assert "28: a red STAGED live probe refuses the commit although its disk copy is green" \
  "$([[ "$RC28" -ne 0 ]] && [ "$(git -C "$T28" rev-parse HEAD)" = "$H28" ] && grep -q 'FAILED: probe-fixture-live.sh' < <(printf '%s' "$OUT28") && echo true || echo false)"

echo
echo "=== commit-msg: the bypass leaves a trace in history ==="

# msg_case <repo> <env-reason|""> <message-body> -> MRC / MOUT / MFILE contents
MRC=0; MOUT=""; MBODY=""
msg_case() {
  local t="$1" reason="$2" body="$3" f
  f="$t/.git/COMMIT_EDITMSG_probe"
  printf '%s\n' "$body" > "$f"
  if [ -n "$reason" ]; then
    MOUT=$(cd "$t" && DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON="$reason" bash scripts/hooks/commit-msg "$f" 2>&1); MRC=$?
  else
    MOUT=$(cd "$t" && DHX_RED_COMMIT=1 bash scripts/hooks/commit-msg "$f" 2>&1); MRC=$?
  fi
  MBODY=$(cat "$f")
}

sandbox T6 yes
msg_case "$T6" "" "test(x): a RED probe"
assert "6: DHX_RED_COMMIT=1 with no trailer and no reason -> REFUSED" \
  "$([[ "$MRC" -ne 0 ]] && echo true || echo false)"
assert "6: the refusal names the required trailer" \
  "$(grep -q 'DHX-Red-Commit:' < <(printf '%s' "$MOUT") && echo true || echo false)"

msg_case "$T6" "target machinery does not exist yet" "test(x): a RED probe"
assert "7: a reason in the env APPENDS the trailer and passes" \
  "$([[ "$MRC" -eq 0 ]] && echo true || echo false)"
assert "7: the trailer carries the reason verbatim" \
  "$(grep -q '^DHX-Red-Commit: target machinery does not exist yet$' < <(printf '%s' "$MBODY") && echo true || echo false)"

msg_case "$T6" "" "test(x): a RED probe

DHX-Red-Commit: hand-written reason"
assert "8: an already-present trailer passes untouched" \
  "$([[ "$MRC" -eq 0 ]] && echo true || echo false)"
assert "8: the trailer is not duplicated" \
  "$([[ "$(printf '%s' "$MBODY" | grep -c '^DHX-Red-Commit:')" -eq 1 ]] && echo true || echo false)"

msg_case "$T6" "" "DHX-Red-Commit:   "
assert "9: an EMPTY trailer reason is refused (a blank reason is not a reason)" \
  "$([[ "$MRC" -ne 0 ]] && echo true || echo false)"

# no opt-out at all -> the hook is inert
MF="$T6/.git/COMMIT_EDITMSG_probe"
printf 'chore: ordinary commit\n' > "$MF"
OUT10=$(cd "$T6" && bash scripts/hooks/commit-msg "$MF" 2>&1); RC10=$?
assert "10: without DHX_RED_COMMIT the hook is a silent no-op" \
  "$([[ "$RC10" -eq 0 ]] && [ -z "$OUT10" ] && echo true || echo false)"
assert "10: and it does not inject a trailer" \
  "$(grep -q 'DHX-Red-Commit' "$MF" && echo false || echo true)"

# ---- CASE 11: greppability — the whole point of the trailer ----------------
assert "11: the trailer shape is git-log --grep-able" \
  "$(grep -qE '^DHX-Red-Commit: .+$' < <(printf 'x\n\nDHX-Red-Commit: why\n') && echo true || echo false)"

echo "---"
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
