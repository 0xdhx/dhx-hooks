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
# Backs docs/decisions.md "Probe mktemp residual gated" row (2026-09-25).
# SAFE_FOR_LIVE: yes   (runs synthetic scripts whose mktemp calls land in a probe-owned TMPDIR)
# HERMETIC_TIER: yes   (~7 s wall, measured 2026-09-26)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
AUDIT="$REPO/scripts/audit-probe-fixtures.sh"
PASS=0 FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL + 1)); }

W=$(mktemp -d)
[[ -n "$W" && -d "$W" ]] || { echo "FAIL fixture setup: mktemp -d failed for W (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/tmp" || { echo "FAIL fixture setup: could not create $W/tmp"; exit 1; }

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
  v=$(bash "$AUDIT" --trace-verdict "$W/$name.trace" "case-$name.sh" 2>&1)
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

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
