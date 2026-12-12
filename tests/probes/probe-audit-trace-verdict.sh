#!/usr/bin/env bash
# probe-audit-trace-verdict.sh — the pass-T rule of scripts/audit-probe-fixtures.sh, on real traces.
#
# The audit's traced pass flags a probe-source mktemp that a gate in the probe's own shell cannot
# stop: its innermost function frame never ran a line at subshell depth 0 (entered inside $( ), a
# pipeline or ( )), or it ran at depth >= 2 — and, since 2026-09-26, a probe-source mkdir in such
# a frame whose target is not under a directory a traced mktemp returned. This probe traces small scripts with the audit's
# OWN BASH_ENV bootstrap (extracted from the live script, never transcribed) and checks the verdict
# for each shape, so a regression in the frame bookkeeping or the command match reds here instead
# of silently shrinking what the daily audit can see. Shapes include the two the 2026-09-25/26
# close reviews found: a function calling mktemp DIRECTLY under $( ) (depth alone misses it) and a
# `command mktemp` / path-qualified spelling (the first command match missed both).
#
# It also pins the audit's auto output dir (no --out) to its contract (2026-10-09): every
# --trace-verdict call and a no-probes UNVERIFIED run leave no audit-probe-fixtures.* dir in their
# TMPDIR (each trace call used to leave one, empty — 2,212 across seven lane TMPDIRs), while a RED
# run keeps its dir with the summary in it. The two whole-audit cases need bwrap; without it they
# print SKIP. Since 2026-10-19 both also leave no RAM-scratch mount point
# (audit-probe-fixtures-ram.*) in their TMPDIR: the RAM-side twin of the out-dir leak check.
#
# Backs docs/decisions.md "Probe mktemp residual gated" row (2026-09-25).
# SAFE_FOR_LIVE: yes   (runs synthetic scripts whose mktemp calls land in a probe-owned TMPDIR)
# HERMETIC_TIER: yes   (2.8 s standalone at load 1.0 on 2026-10-19; the 42 s at load 14 on 2026-10-18 was the engine's
#                      start-up socket scan, 2.2 s per call x 14 calls, fixed 2026-10-19 — so the runner's 30 s default)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
AUDIT="$REPO/scripts/audit-probe-fixtures.sh"
PASS=0 FAIL=0 CALLS=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL + 1)); }

W=$(mktemp -d)
[[ -n "$W" && -d "$W" ]] || { echo "FAIL fixture setup: mktemp -d failed for W (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/tmp" "$W/atmp" || { echo "FAIL fixture setup: could not create $W/tmp and $W/atmp"; exit 1; }

# The bootstrap, cut from the live script between its heredoc markers.
sed -n "/<<'TRACEENV'\$/,/^TRACEENV\$/p" "$AUDIT" | sed '1d;$d' > "$W/boot.sh"
grep -q 'BASH_XTRACEFD=219' "$W/boot.sh" && grep -q 'unset BASH_ENV' "$W/boot.sh" \
  || { echo "FAIL fixture setup: could not extract the BASH_ENV bootstrap from $AUDIT"; exit 1; }
MKTEMP_BIN=$(type -P mktemp)
[[ -n "$MKTEMP_BIN" ]] || { echo "FAIL fixture setup: no mktemp binary on PATH"; exit 1; }

# case <name> <flag|clean> <script body>
case_() {
  local name="$1" want="$2" body="$3" f v flagged count
  f="$W/case-$name.sh"
  printf '%s\n' "$body" > "$f"
  : > "$W/$name.trace"
  ( cd "$W" && TMPDIR="$W/tmp" BASH_ENV="$W/boot.sh" PROBE_TRACE_FILE="$W/$name.trace" bash "$f" ) >/dev/null 2>&1
  v=$(TMPDIR="$W/atmp" bash "$AUDIT" --trace-verdict "$W/$name.trace" "case-$name.sh" 2>&1)
  CALLS=$((CALLS + 1))
  count=$(awk '/^MKTEMP_COUNT/ {print $2}' <<<"$v")
  flagged=$(grep -vc '^MKTEMP_COUNT' <<<"$v")
  if [[ "${count:-0}" -lt 1 ]]; then
    bad "[$name] the trace recorded no mktemp at all — the case did not exercise the rule" "verdict: $v"
  elif [[ "$want" == flag && "$flagged" -ge 1 ]] || [[ "$want" == clean && "$flagged" -eq 0 ]]; then
    ok "[$name] $want ($count mktemp traced)"
  else
    bad "[$name] expected $want" "verdict: $v"
  fi
}

case_ top-level      clean 't=$(mktemp -d)'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ plain-fn       clean 'mk() { local q; q=$(mktemp -d); }; mk'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ plain-fn-first clean 'mk() { q=$(mktemp -d); }; mk'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ builder-nested flag  'mk() { local d; d=$(mktemp -d); echo "$d"; }; X=$(mk)'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ builder-direct flag  'mk() { mktemp -d; }; X=$(mk)'
case_ pipeline       flag  'mk() { local d; d=$(mktemp -d); echo "$d"; }; mk | cat'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ subshell       flag  '( t=$(mktemp -d) )'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ command-spell  flag  'mk() { command mktemp -d; }; X=$(mk)'
case_ path-spell     flag  "mk() { $MKTEMP_BIN -d; }; X=\$(mk)"
# mkdir in a $( ) frame (2026-09-26): under a traced mktemp root is the gated-at-the-call-site
# shape the lint allows; outside every root (the repo, cwd-relative) is flagged wherever it runs.
case_ mkdir-under-root   clean 'R=$(mktemp -d); mk() { mkdir -p "$R/a"; echo "$R/a"; }; X=$(mk)'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ mkdir-outvar-root  clean 'mk() { local t; t=$(mktemp -d); printf -v "$1" %s "$t"; }; mk R; sub() { mkdir -p "$R/s"; echo "$R/s"; }; X=$(sub)'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ mkdir-outside-root flag  'R=$(mktemp -d); mk() { mkdir -p "$PWD/escape"; echo x; }; X=$(mk)'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ mkdir-relative     flag  'R=$(mktemp -d); mk() { mkdir -p -m 700 rel/x; echo x; }; X=$(mk)'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here
case_ mkdir-top-level    clean 'R=$(mktemp -d); mkdir -p "$PWD/top"'   # mktemp-gate: fixture text written into a throwaway script, not an allocation here

# --- the auto output dir (2026-10-09) ---------------------------------------------------------
# Every --trace-verdict call above ran with TMPDIR=$W/atmp and no --out, so any output dir it
# allocated is still there to count.
shopt -s nullglob
left=("$W/atmp"/audit-probe-fixtures.*)
if [[ "$CALLS" -lt 1 ]]; then bad "[out-dir] no --trace-verdict call ran"
elif [[ "${#left[@]}" -eq 0 ]]; then ok "[out-dir] $CALLS --trace-verdict calls left no audit-probe-fixtures.* dir"
else bad "[out-dir] $CALLS --trace-verdict calls left ${#left[@]} audit-probe-fixtures.* dir(s) behind" "${left[@]##*/}"
fi

# The whole audit, from a copy of the live script in a throwaway repo: first with no tracked probe
# (the UNVERIFIED "no probes found" exit), then over one committed probe that asserts nothing (RED).
E="$W/repo"
mkdir -p "$E/scripts" "$E/tests/probes" "$E/docs" "$W/etmp" "$W/rtmp" \
  || { echo "FAIL fixture setup: could not lay out $E"; exit 1; }
cp "$AUDIT" "$E/scripts/" || { echo "FAIL fixture setup: could not copy $AUDIT"; exit 1; }
{ mkdir -p "$E/scripts/lib" && cp "$REPO/scripts/lib/probe-budget.sh" "$E/scripts/lib/"; } || { echo "FAIL fixture setup: could not copy scripts/lib/probe-budget.sh"; exit 1; }
printf 'x\n' > "$E/docs/backlog.md"; printf 'x\n' > "$E/docs/troubleshooting.md"
git -C "$E" init -q || { echo "FAIL fixture setup: git init $E"; exit 1; }

v=$(TMPDIR="$W/etmp" bash "$E/scripts/audit-probe-fixtures.sh" 2>&1); rc=$?
v_np=$v
left=("$W/etmp"/audit-probe-fixtures.*)
if [[ "$v" == *"bwrap cannot run"* ]]; then
  echo "SKIP [no-probes] bwrap cannot run here, so the audit stops before its no-probes check"
elif [[ "$rc" -ne 3 || "$v" != *"no probes found"* ]]; then
  bad "[no-probes] expected UNVERIFIED (exit 3) naming no probes found" "rc $rc: $v"
elif [[ "${#left[@]}" -eq 0 ]]; then ok "[no-probes] the UNVERIFIED no-probes exit left no audit-probe-fixtures.* dir"
else bad "[no-probes] the UNVERIFIED no-probes exit left ${#left[@]} audit-probe-fixtures.* dir(s) holding no finding" "${left[@]##*/}"
fi

printf '#!/usr/bin/env bash\ntrue\n' > "$E/tests/probes/probe-hollow.sh"
{ git -C "$E" add -A && git -C "$E" -c user.email=probe@example.invalid -c user.name=probe commit -q -m planted; } \
  || { echo "FAIL fixture setup: could not commit the planted probe in $E"; exit 1; }
v=$(TMPDIR="$W/rtmp" bash "$E/scripts/audit-probe-fixtures.sh" 2>&1); rc=$?
left=("$W/rtmp"/audit-probe-fixtures.*)
if [[ "$v" == *"bwrap cannot run"* ]]; then
  echo "SKIP [red-keeps] bwrap cannot run here, so no RED run can be made"
elif [[ "$rc" -ne 1 ]]; then
  bad "[red-keeps] expected RED (exit 1) over a probe that asserts nothing" "rc $rc: $v"
elif [[ "${#left[@]}" -eq 1 && "$v" == *"(details: ${left[0]})"* ]] \
     && grep -q '^RED probe-hollow\.sh:' "${left[0]}/summary.txt" 2>/dev/null; then
  ok "[red-keeps] a RED run keeps its output dir, named on its last line, with the finding in summary.txt"
else bad "[red-keeps] a RED run must keep exactly one output dir holding its summary" "left: ${left[*]##*/}" "audit: $v"
fi
# The RAM scratch's mount point is the run's own, made and removed by the engine around its outer layer.
for t in etmp rtmp; do
  ram=("$W/$t"/audit-probe-fixtures-ram.*); vv=$v; [[ "$t" == etmp ]] && vv=$v_np
  if [[ "$vv" == *"bwrap cannot run"* ]]; then echo "SKIP [ram-left] bwrap cannot run here, so the ${t%tmp} run mounted no RAM scratch"
  elif [[ "${#ram[@]}" -eq 0 ]]; then ok "[ram-left] the ${t%tmp} run left no RAM-scratch mount point in its TMPDIR"
  else bad "[ram-left] the ${t%tmp} run left a RAM-scratch mount point" "${ram[@]##*/}"; fi
done
shopt -u nullglob

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
