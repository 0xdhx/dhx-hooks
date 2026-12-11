#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes
# probe-cc-grep-operand-extractor.sh
#
# 1. Invariant: CC's grep-family path-operand extractor — the code that decides WHICH operands
#    a `grep`/`rg` segment is charged with reading — behaves as the committed 2.1.259 fixture
#    records, and the claims that retired dhx-cd-compound-read-allow.sh hold against the fixture
#    (the newest INSTALLED build is checked by probe-cc-grep-operand-extractor-live.sh):
#      (a) on 2.1.259 a ` -- -` marker appended AFTER the pattern does NOT suppress rg's `["."]`
#          default — it adds two operands (`--`, `-`) and keeps the `.` (ARM 2 was
#          classifier-inert on the build it was written for; 2.1.261 already differs — census;
#          2.1.270 rewrote the extractor to `return s.length>0?s:r` and the grep arrow to an
#          exact-token `-r`/`-R`/`--recursive` test, so a bundled `-rn` no longer implies `.`
#          either — census, not a break: (a)–(c) below still hold there);
#      (b) a non-recursive grep with no operand extracts `[]` — nothing to suppress (ARM 2 had
#          no domain there);
#      (c) post-pattern options (`-A12`, `--include=*.sh`) are extracted AS OPERANDS — the two
#          upstream shapes recorded as hook-unfixable.
#    The hook that answered this circuit is retired: this probe also pins that its source and
#    its installed ~/.claude/hooks/ symlink are DELETED (see § 3), and that the disjointness
#    corpus no longer counts it a producer.
# 2. Backs: docs/decisions.md "dhx-cd-compound-read-allow — RETIRED" row (2026-09-04) + HP-060,
#    and HP-063 (the nearest-preceding selection rule + span ceiling this probe now enforces).
# 3. Run: bash tests/probes/probe-cc-grep-operand-extractor.sh
#
# Two oracles, deliberately separate (the 2026-09-04 prompt § 3.2), in two files since 2026-12-10:
#   FIXTURE  tests/fixtures/cc/2.1.259-grep-operand-extractor.js — the extractor lifted
#            verbatim from 2.1.259, committed so the evidence keeps running after that build
#            is uninstalled. These cells never touch an installed binary. Evaluated here against
#            tests/fixtures/cc/grep-operand-vectors.json by tests/probes/lib/grep-operand-run.js.
#   LIVE     tests/probes/probe-cc-grep-operand-extractor-live.sh (LIVE_RUNTIME: yes): the same
#            vectors against a copy lifted from the newest installed build. It left this file
#            because a Claude Code install flipped it with the repo unchanged — 2.1.341, the first
#            ahead-of-time-compiled build, has no JavaScript to lift — and that held back delivery
#            of every later commit (docs/decisions.md 2026-12-10 row; the 2026-11-26 row named the
#            split). Its selection history (nearest-preceding rule, per-copy pairing) moved with it.
#
# The execution-fidelity cells at the end are kept on purpose and labelled NON-LOAD-BEARING:
# they prove ` -- -` does not change what RUNS, which is true, and which is exactly the claim
# that stood in for "does not change what the CLASSIFIER sees" for a day. Never again.
#
# Read-only: reads the fixture, the shared vectors, the
# manifest, the disjointness probe and SAFE_FOR_LIVE.md, and stats the deleted stub path and its
# former ~/.claude/hooks/ symlink to assert both are absent. Writes only under mktemp.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FIXTURE="$REPO/tests/fixtures/cc/2.1.259-grep-operand-extractor.js"
STUB="$REPO/dhx/dhx-cd-compound-read-allow.sh"   # DELETED 2026-09-08 — § 3 asserts its absence
PLUGIN_HOOKS="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
DISJOINT_PROBE="$REPO/tests/probes/probe-updatedinput-producer-disjointness.sh"

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
note(){ echo "NOTE $1"; }
ck()  { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
command -v node >/dev/null 2>&1 || { bad "node is required (the fixture cells are JS)"; echo "---"; echo "$pass passed, $fail failed"; exit 1; }

# --- The vectors and their runner are shared with the live probe (2026-12-10 split) -----------------
# Expected values are what the 2.1.259 fixture MUST produce; they are the measured 2026-09-04 outputs.
VECF="$REPO/tests/fixtures/cc/grep-operand-vectors.json"
RUNJS="$REPO/tests/probes/lib/grep-operand-run.js"


echo "--- 1. FIXTURE (2.1.259, committed — independent of any installed build) ---"
[ -f "$FIXTURE" ]; ck $? "fixture present at tests/fixtures/cc/2.1.259-grep-operand-extractor.js"
grep -q '^// SHA-256:' "$FIXTURE"; ck $? "fixture records its source executable SHA-256"
grep -q 'function Rst(e,n,r=\[\]){' "$FIXTURE"; ck $? "fixture carries the verbatim 2.1.259 extractor head"
FIX_OUT=$(node "$RUNJS" "$FIXTURE" "$VECF" 2>&1)
i=0
# `mapfile -d` splits on the TAB itself, NOT `IFS=$'\t' read`: TAB is IFS whitespace, so read
# collapses an empty field and shifts the rest left (hooks docs/decisions.md 2026-09-25 row).
while IFS= read -r _row; do
  mapfile -t -d $'\t' _f <<<"$_row"; _f[-1]=${_f[-1]%$'\n'}; idx=${_f[0]-} label=${_f[1]-} got=${_f[2]-}
  want=$(jq -c ".[$idx][3]" "$VECF")
  if [ "$got" = "$want" ]; then ok "fixture: $label -> $got"; else bad "fixture: $label -> $got (want $want)"; fi
  i=$((i+1))
done <<< "$FIX_OUT"
[ "$i" -eq 9 ]; ck $? "fixture ran all 9 vectors"

# INVARIANT (the ARM 2 falsification): the rg marker cell must show `.` SURVIVING the marker.
grep -q '"\."\]$' < <(printf '%s\n' "$FIX_OUT" | awk -F'\t' '$1==1')
ck $? "fixture: \`--\` after the pattern never suppresses rg's \`.\` default (ARM 2 falsified)"

# --- 2. moved 2026-12-10 → tests/probes/probe-cc-grep-operand-extractor-live.sh (LIVE_RUNTIME: yes). ---
# It reads the newest INSTALLED Claude Code build, so a Claude Code install flipped it with this repo
# unchanged and held back delivery (2.1.341, the first ahead-of-time-compiled build, carries no
# JavaScript to lift). docs/decisions.md 2026-12-10 row; the 2026-11-26 row named this split.

echo "--- 3. the hook is RETIRED: source deleted, unregistered, out of the producer roster ---"
# 2026-09-08 — § 3.1 step 6 executed. The inert stub and its ~/.claude/hooks/ symlink are GONE,
# removed once pre-7e39fe2 registrations had drained (measured: zero live sessions predating the
# 2026-09-04 17:40 retirement commit). The seven cells that exercised the stub's body and header,
# and the symlink cell's live branch, are DELETED rather than skipped: a skip-when-absent branch
# would let a re-created stub pass silently, which is precisely the state the retirement prompt
# refuses ("Do not 'leave it on disk' as a retired executable"). Absence is now ASSERTED, so this
# probe actively defends the deletion instead of merely tolerating it.
[ ! -e "$STUB" ]
ck $? "production source dhx/dhx-cd-compound-read-allow.sh is deleted (not an inert stub)"
[ ! -e "$HOME/.claude/hooks/dhx-cd-compound-read-allow.sh" ] \
  && [ ! -L "$HOME/.claude/hooks/dhx-cd-compound-read-allow.sh" ]
ck $? "installed ~/.claude/hooks/ symlink is removed (no dangling hook entry)"
! grep -q 'cd-compound-read-allow' "$PLUGIN_HOOKS"; ck $? "plugin hooks.json no longer registers the hook"
grep -q 'RETIRED producer' "$DISJOINT_PROBE"; ck $? "disjointness corpus keeps the cd shapes as NEGATIVE rows (retired producer)"
grep -q 'probe-cc-grep-operand-extractor.sh' "$REPO/tests/probes/SAFE_FOR_LIVE.md"; ck $? "SAFE_FOR_LIVE.md carries this probe's row"
! grep -q 'probe-dhx-cd-compound-read-allow.sh' "$REPO/tests/probes/SAFE_FOR_LIVE.md"; ck $? "SAFE_FOR_LIVE.md no longer lists the retired probe name"

echo "--- 4. execution fidelity (NON-LOAD-BEARING — proves what RUNS, never what the classifier sees) ---"
eqx() {
  local a b ra rb
  a=$(cd "$REPO" && eval "$1" 2>&1); ra=$?
  b=$(cd "$REPO" && eval "$2" 2>&1); rb=$?
  if [ "$a" = "$b" ] && [ "$ra" -eq "$rb" ]; then ok "$3"; else bad "$3 (rc $ra vs $rb)"; fi
}
eqx "ls | grep -H 'docs'"     "ls | grep -H 'docs' -- -"     "grep -H: \` -- -\` is execution-identical (and classifier-inert, see § 1)"
eqx "ls | grep 'zzznomatch'"  "ls | grep 'zzznomatch' -- -"  "no-match exit code preserved by \` -- -\`"
if command -v rg >/dev/null 2>&1; then
  eqx "ls | rg -v 'docs' | head -3" "ls | rg -v 'docs' -- - | head -3" "rg -v: \` -- -\` is execution-identical (and adds two classifier operands, see § 1)"
fi

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
