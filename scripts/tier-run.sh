#!/usr/bin/env bash
# scripts/tier-run.sh — run the hermetic probe tier N probes at a time and classify every failure.
#
# The validation worker (scripts/deploy-dhx-hooks.sh worker; validated activation, 2026-10-31) runs this
# INSIDE scripts/sealed-run.sh, so --repo is the candidate mounted at the real repo path. It is the
# measured shape of reports/2026-10-31-commit-tier-hinge-measurement/ (one `run-probes.sh --only <probe>`
# per probe, xargs -P N: 209-238 s at 8 with no synthetic load, ~520 s loaded p90): run-probes.sh keeps
# every per-probe rule (budgets, memory caps, the load extension, the host-memory notes, the Convention A
# taxonomy) and this script only fans out and reads its lines.
#
# Every failure gets ONE kind (operator ruling F2, 2026-10-31):
#   timeout        a [TIMED OUT] line                                   — environmental
#   outside-kill   a [HOST-MEMORY] "earlyoom SIGTERMed N of its processes" line (the pid was recorded in the
#                  probe's own scope; "overlapped" and "inconclusive" lines do NOT count)   — environmental
#   oom            OOM-killed under its own memory cap, or no memory report (HP-045)        — blocking
#   assertion      any other counted failure                                               — blocking
#   runner-error   no `Probes:` summary, or run-probes exited other than 0/1             — blocking
# Verdict: green (no failure) · env (every failure environmental) · blocked (anything else).
#
# Usage: tier-run.sh --repo <dir> --runner <run-probes.sh> --out <dir> [--jobs N] [--progress <file>]
#   --runner   the run-probes.sh that judges (the worker passes the VALIDATED copy; RUN_PROBES_REPO points
#              it at --repo)
#   --progress one line is appended per finished probe (the worker's progress counter reads it)
# Writes <out>/p/<probe>.out|.rc, <out>/results.tsv (probe, kind, rc), <out>/verdict (one word) and
# <out>/summary.txt. Exit: 0 green, 1 blocked, 3 env, 2 usage.
# Companion: tests/probes/probe-validation-worker.sh.

set -uo pipefail
REPO="" RUNNER="" OUT="" JOBS=8 PROGRESS="" ONE=0
usage() { echo "tier-run: $1" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --runner) RUNNER="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    --jobs) JOBS="${2:-}"; shift 2 ;;
    --progress) PROGRESS="${2:-}"; shift 2 ;;
    --one) ONE=1; shift; break ;;
    *) usage "unknown argument '$1'" ;;
  esac
done

# Internal: one probe (`--one`, an ARGUMENT, never an env flag a probe could inherit and run a nested
# tier-run.sh under). Positional: <repo> <runner> <out> <progress> <probe-basename>
if [ "$ONE" = 1 ]; then
  R="$1" P="$2" O="$3" G="$4" n="$5"
  RUN_PROBES_REPO="$R" bash "$P" --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=no --filter HERMETIC_TIER=yes \
    --only "$n" > "$O/p/$n.out" 2>&1 </dev/null
  echo $? > "$O/p/$n.rc"
  [ -n "$G" ] && { flock "$G.lock" sh -c 'printf "%s\n" "$1" >> "$2"' _ "$n" "$G"; } 2>/dev/null
  exit 0
fi

[ -n "$REPO" ] && [ -d "$REPO/tests/probes" ] || usage "--repo must hold tests/probes/"
[ -n "$RUNNER" ] && [ -f "$RUNNER" ] || usage "--runner must name run-probes.sh"
[ -n "$OUT" ] || usage "--out is required"
case "$JOBS" in ''|*[!0-9]*|0) usage "--jobs must be a positive integer" ;; esac
mkdir -p "$OUT/p" || usage "cannot create $OUT/p"
SELF=$(readlink -f "${BASH_SOURCE[0]}")

( cd "$REPO/tests/probes" && ls probe-*.js probe-*.sh 2>/dev/null ) > "$OUT/roster"
[ -s "$OUT/roster" ] || usage "no probe-* under $REPO/tests/probes"
start=$(date +%s)
xargs -a "$OUT/roster" -P "$JOBS" -I{} bash "$SELF" --one "$REPO" "$RUNNER" "$OUT" "$PROGRESS" {}

# classify <probe> → prints "<kind>" (pass|skip|timeout|outside-kill|oom|assertion|runner-error)
classify() {
  local n="$1" f="$OUT/p/$1.out" rc s
  rc=$(cat "$OUT/p/$n.rc" 2>/dev/null || echo missing)
  s=$(grep -m1 -E '^Probes: [0-9]+ passed, [0-9]+ failed' "$f" 2>/dev/null || true)
  if [ -z "$s" ] || { [ "$rc" != 0 ] && [ "$rc" != 1 ]; }; then echo runner-error; return; fi
  if [[ "$s" =~ ^Probes:\ [0-9]+\ passed,\ 0\ failed ]]; then
    if grep -qE "^\[SKIP\] $n " "$f"; then echo skip; else echo pass; fi
    return
  fi
  if grep -qF "[TIMED OUT] $n " "$f"; then echo timeout
  elif grep -qE "^\[FAIL\] $n — (OOM-killed under its|exited [0-9]+ but its scope wrote no memory report)" "$f"; then echo oom
  elif grep -qE "^\[HOST-MEMORY\] $n — earlyoom SIGTERMed [0-9]+ of its processes" "$f"; then echo outside-kill
  else echo assertion; fi
}

: > "$OUT/results.tsv"
pass=0 skip=0 env=0 block=0
while IFS= read -r n; do
  k=$(classify "$n")
  printf '%s\t%s\t%s\n' "$n" "$k" "$(cat "$OUT/p/$n.rc" 2>/dev/null || echo -)" >> "$OUT/results.tsv"
  case "$k" in
    pass) pass=$((pass + 1)) ;;
    skip) skip=$((skip + 1)) ;;
    timeout|outside-kill) env=$((env + 1)) ;;
    *) block=$((block + 1)) ;;
  esac
done < "$OUT/roster"

if [ "$block" -gt 0 ]; then verdict=blocked rc=1
elif [ "$env" -gt 0 ]; then verdict=env rc=3
else verdict=green rc=0; fi
{
  echo "verdict $verdict"
  echo "passed $pass, filtered or skipped $skip, environmental $env, blocking $block; jobs $JOBS; $(( $(date +%s) - start )) s"
  awk -F'\t' '$2 != "pass" && $2 != "skip" { printf "  %s: %s (rc %s)\n", $2, $1, $3 }' "$OUT/results.tsv"
} > "$OUT/summary.txt"
printf '%s\n' "$verdict" > "$OUT/verdict"
cat "$OUT/summary.txt"
exit "$rc"
