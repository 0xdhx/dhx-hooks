#!/usr/bin/env bash
# probe-gsd-secret-guard-watch.sh — dhx/dhx-gsd-secret-guard-watch.sh + the LIVE guard it watches.
#
# TWO LAYERS, and the split is the whole point of the file:
#   [1]-[14], [19]-[22], [24]-[40]  the WATCHER, against fixtures ([27]-[40]: the version-free pin —
#             a restamp alone is silent, a code or lib/ change is not; dhx/lib/gsd-guard-pin.sh). Proves it notices absence,
#             deregistration, a narrowed matcher, a changed sha and a lost interpreter, prints the
#             alert on STDOUT under the posture verdict contract (exit 0 + text = bad, exit 0 + nothing
#             = healthy, exit 3 + nothing = could not decide), and keeps no seen-state of its own.
#   [15]-[18], [23] the LIVE GUARD, fired for real. A sha match proves BYTES; it does not prove
#             the guard still refuses. Only invoking it does. This layer is why the watcher's
#             own green may never be read as "the secret-file class is covered".
#
# THE QUIET CASE IS [5]: a matcher narrowed from `Read|Grep|Bash` to `Read` leaves the file
# present, the sha unchanged and every disk-level check green while the Bash path goes bare.
# A presence-only watcher would have passed that, which is why the matcher is in the state.
#
# WHY NO SEEN-STATE (2026-11-21, docs/decisions.md row): the watch used to claim a once-per-state
# `mkdir` marker and then write the alert to stderr, which reached nobody; a SHA-change alert was
# spent unseen on 2026-11-03. It now runs hourly from scripts/dhx-posture-watch.sh, which sends the
# stdout to the hub; delivery and de-duplication are the hub's. [8]-[9] pin that the watch re-states
# a steady bad state every run and writes nothing. The driver's own arms (fire, close, undecided,
# killed run) are tests/probes/probe-posture-watch.sh.
#
# STILL NOT PROVEN BY ANY ARM HERE: that CC ROUTES a PreToolUse event into the guard in a
# real session. Registration is a declaration and invocation is behaviour; this probe covers
# the guard's behaviour WHEN INVOKED, not CC's routing. Nothing offline can cover that.
#
# SECRET-FILE LITERALS ARE ASSEMBLED FROM VARIABLES throughout. The live guard matches on the
# PATTERN OPERAND of a command too, so a probe that spelled the literal inline would be
# refused by the very guard it is testing — measured 2026-09-20, when a `grep -nE` carrying
# the literal in its pattern was blocked mid-investigation.
#
# Run: bash tests/probes/probe-gsd-secret-guard-watch.sh
#
# SAFE_FOR_LIVE: yes   (the WATCHER arms redirect every seam into mktemp trees —
#                       DHX_GSD_GUARD_PATH, DHX_GSD_GUARD_BASELINE, DHX_GSD_GUARD_SETTINGS, and HOME
#                       and DHX_HOOKS_CACHE_DIR under the fixture so [9] can see any write. The LIVE
#                       arms only EXECUTE the guard read-only with synthetic stdin and assert its
#                       verdict; the secret paths they name are never opened by the probe or by the
#                       guard, which decides on the path string alone. No writes to ~/.claude, ~/.ccs,
#                       gsd/ or the repo; no network. Nothing here modifies GSD-owned files.)
# LIVE_RUNTIME: yes  (the LIVE arms fire ~/.claude/hooks/gsd-secret-read-guard.js and its lib/, which
#                     /gsd:update replaces: [18] went red in five worker attempts on 2026-11-03 and
#                     2026-11-05 with the repo unchanged. Out of the hermetic tier since 2026-11-08,
#                     docs/decisions.md row of that date; tests/probes/LIVE_RUNTIME.md roster)
# LIVE_SUBJECT: dhx/dhx-gsd-secret-guard-watch.sh config/gsd-secret-guard-baseline.json

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO/dhx/dhx-gsd-secret-guard-watch.sh"
BASELINE_REAL="$REPO/config/gsd-secret-guard-baseline.json"
[[ -f "$HOOK" ]] || { echo "FAIL hook not found: $HOOK"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
PASSED=0; FAILED=0
_assert() { if [[ "$2" == "$3" ]]; then echo "OK   $1"; PASSED=$((PASSED+1));
            else echo "FAIL $1 (expected [$2], got [$3])"; FAILED=$((FAILED+1)); fi; }

GUARD="$TMP/gsd-secret-read-guard.js"; echo 'console.log("fixture");' > "$GUARD"
GSHA=$(sha256sum "$GUARD" | cut -c1-16)
BASE="$TMP/baseline.json"
jq -n --arg s "$GSHA" '{guard_basename:"gsd-secret-read-guard.js", sha256_16:$s}' > "$BASE"
FHOME="$TMP/home"; mkdir -p "$FHOME" || { echo "FAIL fixture setup: could not create $FHOME"; exit 1; }

_settings() { # $1 matcher ("" = not registered at all)
  local f="$TMP/settings.$RANDOM.json"
  if [[ -z "$1" ]]; then jq -n '{hooks:{PreToolUse:[{matcher:"Write",hooks:[{type:"command",command:"bash other.sh"}]}]}}' > "$f"
  else jq -n --arg m "$1" '{hooks:{PreToolUse:[{matcher:$m,hooks:[{type:"command",command:"node \"$HOME/.claude/hooks/gsd-secret-read-guard.js\""}]}]}}' > "$f"; fi
  echo "$f"
}
# _fire <cache root> <settings> <guard> <baseline> → the watch's STDOUT (stderr discarded: the alert
# channel is stdout, and an alert that went to stderr must read as no alert). rc in $TMP/rc.
_fire() {
  DHX_HOOKS_CACHE_DIR="$1" HOME="$FHOME" DHX_GSD_GUARD_SETTINGS="$2" \
    DHX_GSD_GUARD_PATH="$3" DHX_GSD_GUARD_BASELINE="$4" bash "$HOOK" </dev/null 2>/dev/null
  echo $? > "$TMP/rc"
}
_rc() { cat "$TMP/rc"; }

OK_SET=$(_settings "Read|Grep|Bash")

# --- [1] healthy -> silent, exit 0 (decided) ---
C1="$TMP/c1"; mkdir -p "$C1" || { echo "FAIL fixture setup: could not create $C1"; exit 1; }
OUT=$(_fire "$C1" "$OK_SET" "$GUARD" "$BASE")
_assert "[1] present + registered + covers Bash + sha matches -> silent, rc 0 (decided healthy)" "|0" "$OUT|$(_rc)"

# --- [2] absent ---
C2="$TMP/c2"; mkdir -p "$C2" || { echo "FAIL fixture setup: could not create $C2"; exit 1; }
OUT=$(_fire "$C2" "$OK_SET" "$TMP/not-there.js" "$BASE")
_assert "[2] guard file gone -> ABSENT on stdout, rc 0" "yes|0" \
  "$(grep -q 'ABSENT:' <<<"$OUT" && echo yes || echo no)|$(_rc)"

# --- [3] present but not registered ---
C3="$TMP/c3"; mkdir -p "$C3" || { echo "FAIL fixture setup: could not create $C3"; exit 1; }; NOREG=$(_settings "")
OUT=$(_fire "$C3" "$NOREG" "$GUARD" "$BASE")
_assert "[3] file present, no PreToolUse entry names it -> speaks UNREGISTERED" "yes" \
  "$(grep -q 'UNREGISTERED:' <<<"$OUT" && echo yes || echo no)"

# --- [4]-[5] THE QUIET CASE: matcher narrowed, everything else green ---
C4="$TMP/c4"; mkdir -p "$C4" || { echo "FAIL fixture setup: could not create $C4"; exit 1; }; NARROW=$(_settings "Read")
OUT=$(_fire "$C4" "$NARROW" "$GUARD" "$BASE")
_assert "[4] matcher narrowed to Read -> speaks BASH UNCOVERED" "yes" \
  "$(grep -q 'BASH UNCOVERED:' <<<"$OUT" && echo yes || echo no)"
_assert "[5] ...and does NOT mis-report it as absent or unregistered" "no" \
  "$( { grep -q 'ABSENT:' <<<"$OUT" || grep -q 'UNREGISTERED:' <<<"$OUT"; } && echo yes || echo no)"

# --- [6] sha drift ---
C6="$TMP/c6"; mkdir -p "$C6" || { echo "FAIL fixture setup: could not create $C6"; exit 1; }; OTHER="$TMP/other-guard.js"; echo 'console.log("different");' > "$OTHER"
OUT=$(_fire "$C6" "$OK_SET" "$OTHER" "$BASE")
_assert "[6] bytes changed under us -> speaks SHA CHANGED, title line names it" "yes|GSD secret-read guard: SHA CHANGED" \
  "$(grep -q "SHA CHANGED:  $(sha256sum "$OTHER" | cut -c1-16), baseline $GSHA" <<<"$OUT" && echo yes || echo no)|$(head -n1 <<<"$OUT")"

# --- [7] matcher "*" counts as covering Bash ---
C7="$TMP/c7"; mkdir -p "$C7" || { echo "FAIL fixture setup: could not create $C7"; exit 1; }; STAR=$(_settings "*")
_assert "[7] matcher '*' covers every tool -> silent" "" \
  "$(_fire "$C7" "$STAR" "$GUARD" "$BASE")"

# --- [8]-[11] no seen-state: a steady bad state is re-stated every run, nothing is written ---
C8="$TMP/c8"; mkdir -p "$C8" || { echo "FAIL fixture setup: could not create $C8"; exit 1; }
FIRST=$(_fire "$C8" "$NOREG" "$GUARD" "$BASE")
SECOND=$(_fire "$C8" "$NOREG" "$GUARD" "$BASE")
_assert "[8] a steady bad state prints on every run, byte-identical (the hub de-duplicates, keyed on this text)" "yes" \
  "$([[ -n "$FIRST" && "$FIRST" == "$SECOND" ]] && echo yes || echo no)"
_assert "[9] ...and the watch writes nothing: no seen-marker under its cache root or HOME" "0" \
  "$(find "$C8" "$FHOME" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
THIRD=$(_fire "$C8" "$NARROW" "$GUARD" "$BASE")
_assert "[10] a DIFFERENT bad state prints different text (so the driver keys a new alert)" "yes" \
  "$([[ -n "$THIRD" && "$THIRD" != "$FIRST" ]] && echo yes || echo no)"
_assert "[11] the first line is the alert title, naming the state" "GSD secret-read guard: UNREGISTERED" \
  "$(head -n1 <<<"$FIRST")"

# --- [12], [13], [24] could not decide -> exit 3, silent (an open alert must stay as it was) ---
C12="$TMP/c12"; mkdir -p "$C12" || { echo "FAIL fixture setup: could not create $C12"; exit 1; }
OUT=$(DHX_SKIP_GSD_GUARD_WATCH=1 DHX_HOOKS_CACHE_DIR="$C12" DHX_GSD_GUARD_SETTINGS="$NOREG" \
       DHX_GSD_GUARD_PATH="$TMP/not-there.js" DHX_GSD_GUARD_BASELINE="$BASE" bash "$HOOK" </dev/null 2>&1); RC=$?
_assert "[12] DHX_SKIP_GSD_GUARD_WATCH=1 -> silent, rc 3 (undecided, never 'healthy')" "|3" "$OUT|$RC"
C13="$TMP/c13"; mkdir -p "$C13" || { echo "FAIL fixture setup: could not create $C13"; exit 1; }
OUT=$(_fire "$C13" "$NOREG" "$TMP/not-there.js" "$TMP/no-baseline.json")
_assert "[13] no baseline file -> silent, rc 3 (nothing to compare against)" "|3" "$OUT|$(_rc)"
C24="$TMP/c24"; mkdir -p "$C24" || { echo "FAIL fixture setup: could not create $C24"; exit 1; }
OUT=$(_fire "$C24" "$TMP/no-settings.json" "$GUARD" "$BASE")
_assert "[24] settings file unreadable -> silent, rc 3 (not reported as UNREGISTERED)" "|3" "$OUT|$(_rc)"

# --- [14] the message states the consequence, not just the state ---
C14="$TMP/c14"; mkdir -p "$C14" || { echo "FAIL fixture setup: could not create $C14"; exit 1; }
OUT=$(_fire "$C14" "$NARROW" "$GUARD" "$BASE")
_assert "[14] message names the Bash-path consequence and the sha-proves-bytes limit" "yes" \
  "$(grep -qi 'unguarded' <<<"$OUT" && grep -qi 'proves bytes' <<<"$OUT" && echo yes || echo no)"

# --- [19]-[22] pinned interpreters (nvm prune silently unregisters hooks) ---
# The GSD hooks hard-pin nvm node paths. `nvm uninstall`/`nvm prune` removes the directory
# and every hook registered through it stops executing with no diagnostic anywhere.
# [20] IS THE ONE THAT MATTERS: the secret guard's own node path is an ARGUMENT to
# gsd-node-runner.sh, not the command's first token, so a leading-token scan would miss
# exactly the interpreter this file exists to care about.
_settings_node() { # $1 absolute node path (embedded as the RUNNER'S ARGUMENT, not token 1)
  local f="$TMP/settings-node.$RANDOM.json"
  jq -n --arg n "$1" '{hooks:{PreToolUse:[{matcher:"Read|Grep|Bash",hooks:[{type:"command",
      command:("bash \"$HOME/.claude/hooks/gsd-node-runner.sh\" \"" + $n + "\" \"$HOME/.claude/hooks/gsd-secret-read-guard.js\"")}]}]}}' > "$f"
  echo "$f"
}
REAL_NODE="$(command -v node 2>/dev/null || true)"
C19="$TMP/c19"; mkdir -p "$C19" || { echo "FAIL fixture setup: could not create $C19"; exit 1; }
OUT=$(_fire "$C19" "$(_settings_node /nonexistent/versions/node/v9.9.9/bin/node)" "$GUARD" "$BASE")
_assert "[19] pinned interpreter not executable -> speaks INTERPRETER GONE" "yes" \
  "$(grep -q 'INTERPRETER GONE:' <<<"$OUT" && echo yes || echo no)"
_assert "[20] ...found in the RUNNER'S ARGUMENT, not just a leading token" "yes" \
  "$(grep -q '/nonexistent/versions/node/v9.9.9/bin/node' <<<"$OUT" && echo yes || echo no)"
if [[ -n "$REAL_NODE" ]]; then
  C21="$TMP/c21"; mkdir -p "$C21" || { echo "FAIL fixture setup: could not create $C21"; exit 1; }
  # NON-VACUITY: an interpreter that DOES exist must be silent. Without this arm, [19] would
  # pass just as well against a check that flagged every path it found, or found none at all.
  _assert "[21] NON-VACUITY: an interpreter that exists -> silent" "" \
    "$(_fire "$C21" "$(_settings_node "$(readlink -f "$REAL_NODE")")" "$GUARD" "$BASE")"
else
  echo "SKIP [21] no node on PATH"
fi
C22="$TMP/c22"; mkdir -p "$C22" || { echo "FAIL fixture setup: could not create $C22"; exit 1; }
OUT=$(_fire "$C22" "$(_settings_node /nonexistent/versions/node/v9.9.9/bin/node)" "$GUARD" "$BASE")
_assert "[22] a missing interpreter alone does not mis-report the guard as absent" "no" \
  "$(grep -q 'ABSENT:' <<<"$OUT" && echo yes || echo no)"

# --- [25]-[26] GSD's fallback chain: `for n in A "$(command -v node)" B C; do [ -x "$n" ] && … break; done`
# runs when ANY candidate is executable. On 2026-11-20 the per-path scan read a missing /usr/bin/node
# FALLBACK as INTERPRETER GONE while the chain's first pin ran (a false alarm that, on the hub, would
# have paged). The chain is judged as a whole; the plain runner pin ([19]) is still judged alone.
LIVE_NODE_DIR="$TMP/nodes/v1/bin"; mkdir -p "$LIVE_NODE_DIR" || { echo "FAIL fixture setup: could not create $LIVE_NODE_DIR"; exit 1; }
printf '#!/bin/sh\nexit 0\n' > "$LIVE_NODE_DIR/node" && chmod +x "$LIVE_NODE_DIR/node" \
  || { echo "FAIL fixture setup: fixture node at $LIVE_NODE_DIR/node"; exit 1; }
_settings_chain() { # $@ absolute candidates, in chain order; the guard itself registered healthy beside it
  local f="$TMP/settings-chain.$RANDOM.json" list="" n
  for n in "$@"; do list+="\"$n\" "; done
  jq -n --arg l "$list" '{hooks:{PreToolUse:[
      {matcher:"Read|Grep|Bash",hooks:[{type:"command",command:"node \"$HOME/.claude/hooks/gsd-secret-read-guard.js\""}]},
      {matcher:"Write",hooks:[{type:"command",command:("\"$(for n in " + $l + "\"$(command -v node)\"; do [ -x \"$n\" ] && { [ \"${n#/}\" != \"$n\" ]; } && printf %s \"$n\" && break; done)\" \"$HOME/.claude/hooks/gsd-write-guard.js\"")}]}]}}' > "$f"
  echo "$f"
}
C25="$TMP/c25"; mkdir -p "$C25" || { echo "FAIL fixture setup: could not create $C25"; exit 1; }
CH_OK=$(_settings_chain "$LIVE_NODE_DIR/node" /nonexistent/usr/bin/node)
_assert "[25] fallback chain: first candidate executable, a later one missing -> silent, rc 0" "|0" \
  "$(_fire "$C25" "$CH_OK" "$GUARD" "$BASE")|$(_rc)"
C26="$TMP/c26"; mkdir -p "$C26" || { echo "FAIL fixture setup: could not create $C26"; exit 1; }
OUT=$(_fire "$C26" "$(_settings_chain /nonexistent/a/bin/node /nonexistent/b/bin/node)" "$GUARD" "$BASE")
_assert "[26] fallback chain with EVERY absolute candidate missing -> INTERPRETER GONE naming both" "yes" \
  "$(grep -q 'INTERPRETER GONE: /nonexistent/a/bin/node /nonexistent/b/bin/node --' <<<"$OUT" && echo yes || echo no)"

# --- [27]-[35] the VERSION-FREE pin (dhx/lib/gsd-guard-pin.sh, 2026-11-30 row) ---
# /gsd:update stamps the guard's version line on every release, so a raw-bytes pin alarmed on releases
# whose code never moved. The baseline here is hashed INDEPENDENTLY of the helper (sed + sha256sum), so
# the helper's own --record output is never its oracle. [28] is the case the change exists for; [29]
# is its control: the same fixture with one code byte changed must still alarm.
VG="$TMP/vf"; mkdir -p "$VG/lib" || { echo "FAIL fixture setup: could not create $VG/lib"; exit 1; }
_vguard() { # $1 stamp line ("" = none), $2 extra code line
  { echo '#!/usr/bin/env node'; [[ -n "$1" ]] && echo "$1"; echo "const x = require('./lib/a.js');"; echo "${2:-x();}"; } > "$VG/g.js"; }
echo 'module.exports = () => 0;' > "$VG/lib/a.js"
_vguard '// gsd-hook-version: 1.0.0'
VU=$(sed 's#^// gsd-hook-version: 1.0.0$#// gsd-hook-version: {{GSD_VERSION}}#' "$VG/g.js" | sha256sum | cut -d' ' -f1)
VL=$(sha256sum "$VG/lib/a.js" | cut -d' ' -f1)
VB="$TMP/vf-baseline.json"
jq -n --arg u "$VU" --arg l "$VL" '{guard_basename:"gsd-secret-read-guard.js", sha256_unstamped:$u, lib_manifest:{"lib/a.js":$l}}' > "$VB"
_vfire() { mkdir -p "$TMP/c$1"; OUT=$(_fire "$TMP/c$1" "$OK_SET" "$VG/g.js" "$VB"); }
_vfire 27
_assert "[27] version-free pin, guard stamped 1.0.0 -> silent, rc 0" "|0" "$OUT|$(_rc)"
_vguard '// gsd-hook-version: 2.0.0'; _vfire 28
_assert "[28] ONLY the version line moved (1.0.0 -> 2.0.0) -> still silent, rc 0" "|0" "$OUT|$(_rc)"
_vguard '// gsd-hook-version: 2.0.0' 'x(); /* one code change */'; _vfire 29
_assert "[29] CONTROL: same restamp plus one code line -> SHA CHANGED" "yes" \
  "$(grep -q 'SHA CHANGED:  [0-9a-f]\{16\}, baseline' <<<"$OUT" && echo yes || echo no)"
_vguard '// gsd-hook-version: 2.0.0'; echo 'module.exports = () => 1;' > "$VG/lib/a.js"; _vfire 30
_assert "[30] guard unchanged, a pinned lib/ file changed -> SHA CHANGED naming it" "yes" \
  "$(grep -q 'SHA CHANGED:  lib/a.js changed' <<<"$OUT" && echo yes || echo no)"
rm -f "$VG/lib/a.js"; _vfire 31
_assert "[31] a pinned lib/ file missing -> SHA CHANGED naming it missing" "yes" \
  "$(grep -q 'lib/a.js missing' <<<"$OUT" && echo yes || echo no)"
echo 'module.exports = () => 0;' > "$VG/lib/a.js"
_vguard '// gsd-hook-version: 2.0.0-rc1'; _vfire 32
_assert "[32] a version line not in the exact stamp form is not blanked -> SHA CHANGED" "yes" \
  "$(grep -q 'SHA CHANGED:' <<<"$OUT" && echo yes || echo no)"
{ echo '#!/usr/bin/env node'; echo '// gsd-hook-version: 2.0.0'; echo '// gsd-hook-version: 2.0.0'; echo "const x = require('./lib/a.js');"; echo 'x();'; } > "$VG/g.js"; _vfire 33
_assert "[33] two version lines -> neither blanked -> SHA CHANGED" "yes" \
  "$(grep -q 'SHA CHANGED:' <<<"$OUT" && echo yes || echo no)"
_vguard '// gsd-hook-version: 2.0.0'; echo '1.9.9' > "$TMP/core-VERSION"
mkdir -p "$TMP/c34"
OUT=$(DHX_GSD_CORE_VERSION_FILE="$TMP/core-VERSION" _fire "$TMP/c34" "$OK_SET" "$VG/g.js" "$VB")
_assert "[34] guard stamped 2.0.0, installed gsd-core 1.9.9 -> STAMP MISMATCH, not SHA CHANGED" "yes|no" \
  "$(grep -q 'STAMP MISMATCH: guard stamped 2.0.0, installed gsd-core 1.9.9' <<<"$OUT" && echo yes || echo no)|$(grep -q 'SHA CHANGED' <<<"$OUT" && echo yes || echo no)"
jq -n '{guard_basename:"gsd-secret-read-guard.js"}' > "$TMP/nohash.json"; mkdir -p "$TMP/c35"
OUT=$(_fire "$TMP/c35" "$OK_SET" "$VG/g.js" "$TMP/nohash.json")
_assert "[35] baseline naming no hash -> could not decide: silent, rc 3" "|3" "$OUT|$(_rc)"
# [36]-[40], added after a mutation reader (2026-11-30) found each of these regressions passing [27]-[35].
_vguard '// gsd-hook-version: 2.0.0'
jq '. + {sha256_16:"0000000000000000"}' "$VB" > "$TMP/vf-both.json"   # the REAL baseline's shape: both fields
echo 'module.exports = () => 2;' > "$VG/lib/a.js"; mkdir -p "$TMP/c36"
OUT=$(_fire "$TMP/c36" "$OK_SET" "$VG/g.js" "$TMP/vf-both.json")
_assert "[36] baseline carrying BOTH hashes still checks lib/ (a lib change -> SHA CHANGED naming it)" "yes" \
  "$(grep -q 'lib/a.js changed' <<<"$OUT" && echo yes || echo no)"
echo 'module.exports = () => 0;' > "$VG/lib/a.js"
if [[ "$(id -u)" != 0 ]]; then
  chmod 000 "$VG/g.js"; mkdir -p "$TMP/c37"; OUT=$(_fire "$TMP/c37" "$OK_SET" "$VG/g.js" "$VB"); chmod 644 "$VG/g.js"
  _assert "[37] an unreadable guard (node cannot load it either) -> SHA CHANGED, never healthy" "yes" \
    "$(grep -q 'SHA CHANGED:  the guard file cannot be read' <<<"$OUT" && echo yes || echo no)"
else
  echo "SKIP [37] running as root: an unreadable file cannot be made"
fi
jq '.lib_manifest = "lib/a.js"' "$VB" > "$TMP/vf-badlib.json"; mkdir -p "$TMP/c38"
OUT=$(_fire "$TMP/c38" "$OK_SET" "$VG/g.js" "$TMP/vf-badlib.json")
_assert "[38] a lib_manifest that is not an object -> could not decide (rc 3), never a match with lib/ unchecked" "|3" "$OUT|$(_rc)"
if command -v node >/dev/null 2>&1; then
  REC=$(bash "$REPO/dhx/lib/gsd-guard-pin.sh" --record "$VG/g.js" 2>/dev/null)
  _assert "[39] --record writes the independently computed blanked hash and the lib/ hash" "$VU|$VL" \
    "$(jq -r '.sha256_unstamped' <<<"$REC")|$(jq -r '.lib_manifest["lib/a.js"]' <<<"$REC")"
  { echo '#!/usr/bin/env node'; echo '// gsd-hook-version: 2.0.0'; echo 'const n = "./lib/a.js"; require(n);'; } > "$TMP/vf-dyn.js"
  bash "$REPO/dhx/lib/gsd-guard-pin.sh" --record "$TMP/vf-dyn.js" >/dev/null 2>&1
  _assert "[40] --record refuses a non-literal require (a reviewer must read it)" "2" "$?"
else
  echo "SKIP [39]-[40] node absent: --record needs it"
fi

# =====================================================================================
# LIVE BEHAVIOURAL arms — fire the real guard. Skipped, not failed, when it is absent:
# a missing guard is the WATCHER's finding to report, not this layer's to crash on.
# =====================================================================================
LIVE_GUARD="$HOME/.claude/hooks/gsd-secret-read-guard.js"
if [[ -f "$LIVE_GUARD" ]] && command -v node >/dev/null 2>&1; then
  # Assembled from fragments, never spelled inline -- and the BASENAME must be exactly the
  # protected name. The guard matches a basename of `.env` or `.env.<suffix>`, so a fixture
  # called `fixture.env` does NOT match and the arm reads rc 0, which looks exactly like a
  # guard that has stopped refusing. Caught here on the first run, and the reason this
  # comment exists: a wrong fixture shape in a security probe fails OPEN and reassures.
  D="."; EV="env"; SEC="$TMP/${D}${EV}"
  _verdict_rc() { node "$LIVE_GUARD" <<<"$1" >/dev/null 2>&1; echo $?; }

  RJ=$(jq -nc --arg p "$SEC" '{session_id:"probe",cwd:"/tmp",tool_name:"Read",tool_input:{file_path:$p}}')
  _assert "[15] LIVE guard refuses a secret-file Read (rc 2 = block, HP-009)" "2" "$(_verdict_rc "$RJ")"

  BJ=$(jq -nc --arg c "cat $SEC" '{session_id:"probe",cwd:"/tmp",tool_name:"Bash",tool_input:{command:$c}}')
  _assert "[16] LIVE guard refuses the same read on the BASH path" "2" "$(_verdict_rc "$BJ")"

  # Negative control. Without it [15]/[16] would stay green against a guard that had
  # degraded into refusing everything, which is a different broken and not a pass.
  NJ=$(jq -nc '{session_id:"probe",cwd:"/tmp",tool_name:"Read",tool_input:{file_path:"/tmp/ordinary-notes.txt"}}')
  _assert "[17] CONTROL: LIVE guard allows an ordinary path (not refuse-everything)" "0" "$(_verdict_rc "$NJ")"

  # [23] The container ruling (docs/decisions.md 2026-09-29) ALLOWS named-subdirectory mounts
  # and states their residual as "an explicit read through the mount still spells the name".
  # That clause is THIS guard's verdict on a docker operand (only the --env-file value is
  # exempt since 1.15.0), so a later /gsd:update that widens the container carve-out must red
  # here rather than silently hollow the dhx residual text.
  CJ=$(jq -nc --arg c "docker run -v ./docker:/d alpine cat /d/${D}${EV}" '{session_id:"probe",cwd:"/tmp",tool_name:"Bash",tool_input:{command:$c}}')
  _assert "[23] LIVE guard refuses an explicit read through a subdir mount (docker operand)" "2" "$(_verdict_rc "$CJ")"

  # Judged by the shared helper: the version line /gsd:update stamps is blanked, the lib/ files the
  # guard loads are included. On a mismatch the "got" carries the helper's detail (hashes and file
  # names), so two different stale states never print the same line.
  PIN_V=$(bash "$REPO/dhx/lib/gsd-guard-pin.sh" "$LIVE_GUARD" "$BASELINE_REAL" 2>&1)
  [[ "$PIN_V" == verdict=match* ]] && PIN_GOT=match || PIN_GOT=$(grep -v '^verdict=' <<<"$PIN_V" | paste -sd' ' -)
  _assert "[18] live guard bytes match the recorded baseline" "match" "${PIN_GOT:-undecided}"
else
  echo "SKIP [15]-[18], [23] live guard or node absent — the watcher reports this state, see [2]"
fi

echo "---"
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
