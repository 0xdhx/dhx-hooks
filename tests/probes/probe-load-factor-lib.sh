#!/bin/bash
# probe-load-factor-lib.sh
#
# SAFE_FOR_LIVE: yes  (sources tests/probes/lib/load-factor.sh and requires lib/load-factor.js under
#                      fixed DHX_PROBE_LOAD_FACTOR values; no files written, no live state read)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes
# RUNTIME: ~1s idle
#
# INVARIANT: the in-probe timing helpers scale an upper bound by the runner's launch-time load factor
# (the load brief's AC-2, 2026-10-31), identically in bash and node:
#   (a) unset or malformed DHX_PROBE_LOAD_FACTOR reads as 1, so a hand run keeps the declared bound;
#   (b) the factor is clamped to [1, 4] (the runner's own cap);
#   (c) integer bounds round UP; decimal bounds keep three decimals;
#   (d) bash and node agree on every case.
# The runner half (each probe starts with DHX_PROBE_LOAD_FACTOR) is case I of
# probe-run-probes-load-budget.sh.
#
# Backs: docs/decisions.md 2026-10-31 "validated activation" row (AC-2 half).

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=tests/probes/lib/load-factor.sh
. "$SCRIPT_DIR/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
PASS=0 FAIL=0
assert() { if [[ "$2" == "$3" ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1 — got '$2', want '$3'"; FAIL=$((FAIL+1)); fi; }
js() { node -e "const l=require(process.argv[1]); const [fn,a]=process.argv.slice(2); const v=fn==='lf'?l.loadFactor():fn==='s'?l.scaled(Number(a)):l.scaledDec(Number(a)); console.log(fn==='lf'?v.toFixed(2):fn==='d'?v.toFixed(3):String(v))" "$SCRIPT_DIR/lib/load-factor.js" "$@"; }

for spec in "unset|1.00|1500|1500|4.800" "|1.00|1500|1500|4.800" "banana|1.00|1500|1500|4.800" "0.5|1.00|1500|1500|4.800" \
            "1.16|1.16|1500|1740|5.568" "2.333|2.33|1500|3500|11.198" "9|4.00|1500|6000|19.200"; do
  IFS='|' read -r v lf s d <<<"${spec%|*}"; d2=${spec##*|}; s_want=$d
  if [[ "$v" == unset ]]; then unset DHX_PROBE_LOAD_FACTOR; else export DHX_PROBE_LOAD_FACTOR="$v"; fi
  label="factor '${v}'"
  assert "$label: bash probe_lf" "$(probe_lf)" "$lf"
  assert "$label: bash probe_scaled 1500" "$(probe_scaled 1500)" "$s_want"
  assert "$label: bash probe_scaled_dec 4.8" "$(probe_scaled_dec 4.8)" "$d2"
  assert "$label: node loadFactor agrees" "$(js lf)" "$lf"
  assert "$label: node scaled(1500) agrees" "$(js s 1500)" "$s_want"
  assert "$label: node scaledDec(4.8) agrees" "$(js d 4.8)" "$d2"
done
unset DHX_PROBE_LOAD_FACTOR
assert "a non-integer bound to probe_scaled is refused (rc 1)" "$(probe_scaled 1.5 2>/dev/null; echo "rc=$?")" "$(printf '1.5\nrc=1')"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
