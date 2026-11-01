#!/usr/bin/env bash
# probe-gsd-integrity-check.sh — scripts/lib/gsd-integrity.sh + its health.json wiring.
#
# Backs docs/decisions.md 2026-10-06 manifest-integrity row. The classifier answers "do the
# gsd-shipped files under ~/.claude/hooks/ + scripts/ still hold the bytes the installer
# wrote?" against gsd-file-manifest.json — the detection half the canonical-mirror gate
# cannot provide (a shell write such as the 2026-07-14 `ln -sf` clobber never reaches it).
#
# INVARIANTS pinned here:
#   - raw bytes FIRST; a single sym `gsd-hook-version:` stamp line is tolerated only on a
#     raw mismatch (an upstream-headered file must stay clean as shipped)
#   - a listed path that is a SYMLINK is flagged, never exempted
#   - an unparseable manifest / non-object `.files` is one UNPARSEABLE row, never "ok"
#   - an absent manifest is no rows (nothing to check), and out-of-scope keys are ignored
#   - dhx-health-check.sh publishes the summary as health.json `gsd_integrity`
#
# Run: bash tests/probes/probe-gsd-integrity-check.sh
# Negative control (2026-10-06): against a classifier mutated to strip the stamp line BEFORE
# the raw compare, [clean-headered] reds; with symlinks skipped, [symlink] reds; with the
# version check removed, [stale] reds — recorded in the decisions row.
#
# SAFE_FOR_LIVE: yes  (mktemp fixture roots + a sandbox HOME for the health-check run; never reads or writes the live ~/.claude or ~/.cache/dhx)
set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T10=$(probe_scaled 10)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${GI_LIB:-$REPO_ROOT/scripts/lib/gsd-integrity.sh}"
HEALTH_CHECK="$REPO_ROOT/dhx/dhx-health-check.sh"

TMP=$(mktemp -d)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
assert() { local n="$1"; shift; if "$@"; then echo "OK   $n"; PASS=$((PASS+1)); else echo "FAIL $n"; FAIL=$((FAIL+1)); fi; }

# shellcheck source=/dev/null
source "$LIB" || { echo "FAIL cannot source $LIB"; exit 1; }   # mkdir-gate: gi_classify / gi_summary only read and print — neither creates a directory
export -f gi_classify gi_summary   # the assertions run in bash -c children

# build_root DIR — a pristine install: a headerless hook, an upstream-headered hook, a
# scripts/ .cjs, an out-of-scope gsd-core file, and a manifest whose hashes match them.
build_root() {
  local r="$1"
  mkdir -p "$r/hooks/lib" "$r/scripts/lib" "$r/gsd-core"
  printf '#!/usr/bin/env node\nconsole.log("plain");\n' > "$r/hooks/gsd-plain.js"
  printf '#!/usr/bin/env node\n// gsd-hook-version: 9.9.9\nconsole.log("headered");\n' > "$r/hooks/gsd-headered.js"
  printf '#!/bin/sh\necho runner\n' > "$r/hooks/lib/gsd-runner.sh"
  printf 'module.exports = 1;\n' > "$r/scripts/lib/cli-exit.cjs"
  printf 'workflow\n' > "$r/gsd-core/x.md"
  echo 9.9.9 > "$r/gsd-core/VERSION"
  ( cd "$r" && jq -n --arg a "$(sha256sum hooks/gsd-plain.js | cut -d' ' -f1)" \
      --arg b "$(sha256sum hooks/gsd-headered.js | cut -d' ' -f1)" \
      --arg c "$(sha256sum hooks/lib/gsd-runner.sh | cut -d' ' -f1)" \
      --arg d "$(sha256sum scripts/lib/cli-exit.cjs | cut -d' ' -f1)" \
      '{version:"9.9.9", files:{"hooks/gsd-plain.js":$a, "hooks/gsd-headered.js":$b,
        "hooks/lib/gsd-runner.sh":$c, "scripts/lib/cli-exit.cjs":$d, "gsd-core/x.md":"0000"}}' \
      > gsd-file-manifest.json )
}
n=0
fresh() { n=$((n+1)); R="$TMP/root$n"; build_root "$R"; }
rows() { gi_classify "$R"; }

fresh
assert "[clean] pristine install → no rows" bash -c '[ -z "$1" ]' _ "$(rows)"
assert "[clean-headered] an upstream-headered hook is clean as shipped (raw compare first)" \
  bash -c '! grep -q "gsd-headered" <<<"$1"' _ "$(rows)"
assert "[scope] a gsd-core/ key with a wrong hash is ignored (out of scope)" \
  bash -c '! grep -q "gsd-core/x.md" <<<"$1"' _ "$(rows)"

fresh; printf '// local edit\n' >> "$R/hooks/gsd-plain.js"
assert "[mismatch] edited hook → MISMATCH row" bash -c 'grep -qxF "MISMATCH	hooks/gsd-plain.js" <<<"$1"' _ "$(rows)"
fresh; printf '// x\n' >> "$R/scripts/lib/cli-exit.cjs"
assert "[mismatch] edited scripts/ .cjs → MISMATCH row" bash -c 'grep -qxF "MISMATCH	scripts/lib/cli-exit.cjs" <<<"$1"' _ "$(rows)"

fresh; sed -i '1a\// gsd-hook-version: 9.9.9' "$R/hooks/gsd-plain.js"
assert "[stamp] one sym-stamp line on a headerless hook → still clean" bash -c '[ -z "$1" ]' _ "$(rows)"
fresh; sed -i '1a\// gsd-hook-version: 9.9.9' "$R/hooks/gsd-plain.js"; printf '// edit\n' >> "$R/hooks/gsd-plain.js"
assert "[stamp+edit] a stamp does not launder a real edit → MISMATCH" bash -c 'grep -qF "MISMATCH	hooks/gsd-plain.js" <<<"$1"' _ "$(rows)"
fresh; sed -i '1a\// gsd-hook-version: 9.9.9' "$R/hooks/gsd-headered.js"
assert "[stamp-twice] a second header line on a headered hook → MISMATCH" bash -c 'grep -qF "MISMATCH	hooks/gsd-headered.js" <<<"$1"' _ "$(rows)"

fresh; rm "$R/hooks/lib/gsd-runner.sh"
assert "[missing] deleted listed file → MISSING row" bash -c 'grep -qxF "MISSING	hooks/lib/gsd-runner.sh" <<<"$1"' _ "$(rows)"

fresh; cp "$R/hooks/gsd-plain.js" "$TMP/fossil.js"; ln -sf "$TMP/fossil.js" "$R/hooks/gsd-plain.js"
assert "[symlink] a listed path turned symlink is flagged even with identical bytes" \
  bash -c 'grep -qF "SYMLINK	hooks/gsd-plain.js	" <<<"$1"' _ "$(rows)"

fresh; echo 9.9.8 > "$R/gsd-core/VERSION"
assert "[stale] manifest .version != gsd-core/VERSION → STALE_MANIFEST row" \
  bash -c 'grep -qxF "STALE_MANIFEST	9.9.9	9.9.8" <<<"$1"' _ "$(rows)"

fresh; printf '{"files":' > "$R/gsd-file-manifest.json"
assert "[unparseable] truncated manifest → a lone UNPARSEABLE row" \
  bash -c '[ "$(grep -c . <<<"$1")" = "1" ] && grep -q "^UNPARSEABLE	" <<<"$1"' _ "$(rows)"
fresh; jq -n '{files:["hooks/gsd-plain.js"]}' > "$R/gsd-file-manifest.json"
assert "[unparseable] .files an array → UNPARSEABLE (never ok)" bash -c 'grep -q "^UNPARSEABLE	" <<<"$1"' _ "$(rows)"

fresh; rm "$R/gsd-file-manifest.json"
assert "[absent] no manifest → no rows, rc 0" bash -c 'out=$(gi_classify "$1"); rc=$?; [ -z "$out" ] && [ "$rc" = 0 ]' _ "$R"

assert "[summary] no rows → ok" bash -c '[ "$(gi_summary "")" = ok ]'
assert "[summary] two file rows + stale → DRIFT:2 (file damage outranks version skew)" \
  bash -c '[ "$(gi_summary "$(printf "MISMATCH\ta\nMISSING\tb\nSTALE_MANIFEST\t1\t2")")" = "DRIFT:2" ]'
assert "[summary] stale only → STALE_MANIFEST" bash -c '[ "$(gi_summary "$(printf "STALE_MANIFEST\t1\t2")")" = STALE_MANIFEST ]'
assert "[summary] unparseable → UNPARSEABLE" bash -c '[ "$(gi_summary "$(printf "UNPARSEABLE\t/x")")" = UNPARSEABLE ]'

# ---- wiring: dhx-health-check.sh publishes the summary into health.json ----
H="$TMP/home"; mkdir -p "$H/.cache/dhx"; build_root "$H/.claude"
printf '// clobbered\n' >> "$H/.claude/hooks/gsd-plain.js"
HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" bash "$HEALTH_CHECK" <<<'{"session_id":"probe-gi"}' >/dev/null 2>&1
assert "[wiring] health.json gsd_integrity == DRIFT:1 for one clobbered hook" \
  bash -c '[ "$(jq -r ".gsd_integrity // \"ABSENT\"" "$1")" = "DRIFT:1" ]' _ "$H/.cache/dhx/health.json"
HOME="$H" CLAUDE_CONFIG_DIR="$H/.claude" DHX_GSD_INTEGRITY_LIB="$TMP/no-such-lib.sh" bash "$HEALTH_CHECK" <<<'{"session_id":"probe-gi2"}' >/dev/null 2>&1
assert "[wiring] an unloadable classifier reads LIB_MISSING, never ok" \
  bash -c '[ "$(jq -r ".gsd_integrity" "$1")" = "LIB_MISSING" ]' _ "$H/.cache/dhx/health.json"

# ---- render: statusline-wrapper.js gsdIntegrityToken + an end-to-end spawn ----
WRAPPER="$REPO_ROOT/dhx/statusline-wrapper.js"
tok() { node -e 'const t=require(process.argv[1]).gsdIntegrityToken; process.stdout.write(t(process.argv[2]==="__undef__"?undefined:process.argv[2]).replace(/\x1b\[[0-9;]*m/g,""))' "$WRAPPER" "$1"; }
assert "[token] ok → no token (silent on a clean install)" bash -c '[ -z "$1" ]' _ "$(tok ok)"
assert "[token] no field (legacy health.json) → no token" bash -c '[ -z "$1" ]' _ "$(tok __undef__)"
assert "[token] DRIFT:3 → names the count and the runnable classifier" \
  bash -c '[ "$1" = "⚠ gsd-files:3 — ~/repos/hooks/scripts/lib/gsd-integrity.sh" ]' _ "$(tok DRIFT:3)"
assert "[token] STALE_MANIFEST / UNPARSEABLE / LIB_MISSING / unknown each render, never silence" \
  bash -c '[ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ "$4" = "⚠ gsd-files:?" ]' _ "$(tok STALE_MANIFEST)" "$(tok UNPARSEABLE)" "$(tok LIB_MISSING)" "$(tok whatever)"
assert "[token] no fault token carries the tier's '/dhx:sym repair' suffix (it does not restore gsd files)" \
  bash -c '! printf "%s\n" "$@" | grep -q "/dhx:sym repair"' _ "$(tok DRIFT:3)" "$(tok STALE_MANIFEST)" "$(tok UNPARSEABLE)" "$(tok LIB_MISSING)"
assert "[token] worst case (DRIFT:9999, STALE) stays inside the 76-char ceiling" \
  bash -c '[ "${#1}" -le 76 ] && [ "${#2}" -le 76 ]' _ "$(tok DRIFT:9999)" "$(tok STALE_MANIFEST)"
assert "[token] the classifier the token names is executable as printed" test -x "$LIB"
# _make-fake-home.js plants the real renderer the wrapper requires from $HOME/.claude/hooks/;
# DHX_KEEP_FAKE_HOME=1 stops its exit handler deleting the home as this one-shot node exits —
# the EXIT trap below owns the cleanup instead.
E=$(DHX_KEEP_FAKE_HOME=1 node -e 'process.stdout.write(require(process.argv[1]).makeFakeHome("probe-gi-render-"))' "$REPO_ROOT/tests/probes/_make-fake-home.js")
[[ -n "$E" && -d "$E" ]] || { echo "FAIL fixture setup: makeFakeHome"; exit 1; }
trap 'rm -rf "$TMP" "$E"' EXIT
mkdir -p "$E/.claude" "$E/.cache/dhx"
jq -n '{gsd_integrity:"DRIFT:2", hooks_wiring:"ok", settings_chain:"ok", checked:0}' > "$E/.cache/dhx/health.json"
OUT=$(printf '%s' '{"session_id":"probe-gi-render","version":"2.1.292"}' | HOME="$E" CLAUDE_CONFIG_DIR="$E/.claude" \
  timeout "$_T10" node "$WRAPPER" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g')
assert "[e2e] a planted DRIFT:2 renders 'gsd-files:2' on the real statusline (even from a stale reading)" \
  bash -c 'grep -qF "gsd-files:2 — ~/repos/hooks/scripts/lib/gsd-integrity.sh" <<<"$1"' _ "$OUT"
jq -n '{gsd_integrity:"ok", hooks_wiring:"ok", settings_chain:"ok", checked:0}' > "$E/.cache/dhx/health.json"
OUT=$(printf '%s' '{"session_id":"probe-gi-render2","version":"2.1.292"}' | HOME="$E" CLAUDE_CONFIG_DIR="$E/.claude" \
  timeout "$_T10" node "$WRAPPER" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g')
assert "[e2e] gsd_integrity ok → no gsd token on the real statusline (positive control for silence)" \
  bash -c '[ -n "$1" ] && ! grep -q "gsd-files\|gsd-manifest" <<<"$1"' _ "$OUT"

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
