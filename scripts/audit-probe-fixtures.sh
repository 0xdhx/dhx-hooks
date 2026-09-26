#!/usr/bin/env bash
# audit-probe-fixtures.sh — behavioural audit of probe fixture setup (2026-09-25).
#
# Runs EVERY tests/probes/probe-*.sh twice, each run from the root of its own dirty
# `git clone --shared` of this repo's committed HEAD, under bwrap (--unshare-pid
# --die-with-parent --unshare-net, `/` read-only, only the clone writable):
#
#   Pass R (rotmp): /tmp read-only too and TMPDIR unset, so EVERY mktemp fails.
#     - the clone changed (HEAD, refs, local config, index, worktree, untracked) → RED:
#       the probe wrote into the repo it runs from;
#     - exit 0 → legitimate only if pass T shows the probe executed NO mktemp of its own
#       AND this run printed at least one assertion; otherwise RED (a swallowed setup
#       failure, or a hollow probe that asserts nothing). ALLOW below is the fallback.
#   Pass T (trace): a private writable /tmp; a BASH_ENV bootstrap turns on xtrace in the
#     probe's OWN shell only (never a child bash) with PS4 carrying BASH_SOURCE, LINENO,
#     BASH_SUBSHELL and FUNCNAME. A mktemp in probe or tests/probes/lib source is RED when
#     it cannot be stopped by a gate in the probe's own shell:
#       - its innermost function frame never ran a line at subshell depth 0 (the function
#         was entered inside $( ), a pipeline or ( ) — the `X=$(fn)` fixture builder,
#         including one that calls mktemp directly), or
#       - it ran at depth >= 2 (a nested subshell, with or without a function).
#     Bash does the parsing, so heredocs, nested braces and multi-line definitions need no
#     reader. The limit is coverage: only EXECUTED paths are seen (a SKIP branch is not).
#
# Verdict: exit 0 GREEN (every probe verified, no defect) · 1 RED (a defect, named) ·
#          3 UNVERIFIED (no defect found, but bwrap was unusable or a probe timed out —
#          never reported as green) · 2 usage.
# Runs daily from ~/repos/cross-repo/scripts/selftest/dhx-selftest-run.sh; ~4 min at -j 8.
# Backs docs/decisions.md "Probe mktemp residual gated" row. Reference: docs/scripts-reference.md.
#
# Usage: bash scripts/audit-probe-fixtures.sh [-j N] [--out DIR] [probe-basename ...]
#        bash scripts/audit-probe-fixtures.sh --trace-verdict TRACE [SRC-NAME ...]
#          (applies the pass-T rule to one trace file; SRC-NAMEs default to the tracked probes'
#           basenames — tests/probes/probe-audit-trace-verdict.sh drives this)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PAR=8 OUT="" ONLY=() TRACE_ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    -j) PAR="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,35p' "$0"; exit 0 ;;
    --trace-verdict) TRACE_ONLY="${2:-}"; shift 2; ONLY+=("$@"); set -- ;;
    -*) echo "audit-probe-fixtures: unknown flag $1" >&2; exit 2 ;;
    *) ONLY+=("$1"); shift ;;
  esac
done
[[ "$PAR" =~ ^[1-9][0-9]*$ ]] || { echo "audit-probe-fixtures: -j needs a positive integer" >&2; exit 2; }

# Exit-0-under-rotmp exemptions, probe -> reason. Empty on purpose: the default is
# behavioural (no mktemp executed + at least one assertion printed).
declare -A ALLOW=()

PER_PROBE_TIMEOUT=240
BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc)

# Capability check with the EXACT flag array the runs use — a check without --unshare-net
# once passed where the real run died (2026-09-25 close review, round 1).
if ! "${BW[@]}" true >/dev/null 2>&1; then
  echo "UNVERIFIED: bwrap cannot run with: ${BW[*]} — no probe was audited" >&2
  exit 3
fi

AUTO_OUT=0
if [ -z "$OUT" ]; then
  OUT=$(mktemp -d "${TMPDIR:-/tmp}/audit-probe-fixtures.XXXXXX") \
    || { echo "UNVERIFIED: cannot create an output dir" >&2; exit 3; }
  AUTO_OUT=1   # removed on GREEN; kept on RED/UNVERIFIED so the named defects can be read
fi
mkdir -p "$OUT" || { echo "UNVERIFIED: cannot create $OUT" >&2; exit 3; }
WORK=$(mktemp -d "$OUT/work.XXXXXX") || { echo "UNVERIFIED: cannot create a work dir under $OUT" >&2; exit 3; }
trap 'rm -rf "$WORK"' EXIT

if [ "${#ONLY[@]}" -gt 0 ]; then PROBES=("${ONLY[@]}")
else mapfile -t PROBES < <(git -C "$REPO" ls-files -- 'tests/probes/probe-*.sh' | xargs -r -n1 basename)
fi
# An empty set must not read as a clean audit (and printf on an empty array still emits
# one blank line, which xargs would run as a probe named "").
[ "${#PROBES[@]}" -gt 0 ] || { echo "UNVERIFIED: no probes found under $REPO/tests/probes" >&2; exit 3; }
# Source files whose mktemp calls are the probe's own (probes + shared probe libs).
SRC_NAMES=$(git -C "$REPO" ls-files -- 'tests/probes/*.sh' | xargs -n1 basename | tr '\n' ' ')

cat > "$WORK/trace-env.sh" <<'TRACEENV'
# BASH_ENV bootstrap: traces ONLY the probe's own shell and its subshells; unsets itself so
# no child bash (a hook under test) reads it; the trace fd is not exported either.
unset BASH_ENV
exec 219>>"$PROBE_TRACE_FILE"; unset PROBE_TRACE_FILE
BASH_XTRACEFD=219
PS4='+|${BASH_SOURCE[0]##*/}|${LINENO}|${BASH_SUBSHELL}|${FUNCNAME[*]-}| '
set -x
TRACEENV

snap() {
  local c="$1"
  echo "== HEAD"; git -C "$c" rev-parse HEAD
  echo "== REFS"; git -C "$c" for-each-ref --format='%(refname) %(objectname)'
  echo "== CONFIG"; git -C "$c" config --local --list
  echo "== STATUS"; git -C "$c" status --porcelain=v1 --untracked-files=all
  echo "== CACHED"; git -C "$c" diff --cached
  echo "== WORKTREE"; git -C "$c" diff
  echo "== UNTRACKED"; ( cd "$c" && git ls-files -o --exclude-standard -z | xargs -0 -r sha256sum )
}

# dirty_clone <dir> — a --shared clone of HEAD carrying all four kinds of peer work.
dirty_clone() {
  git clone -q --shared "$REPO" "$1/hooks" || return 1
  local c="$1/hooks"
  echo "peer unstaged edit" >> "$c/docs/backlog.md"
  echo "peer staged edit" >> "$c/docs/troubleshooting.md"; git -C "$c" add docs/troubleshooting.md
  echo "peer staged new" > "$c/peer-staged.txt"; git -C "$c" add peer-staged.txt
  echo "peer untracked" > "$c/peer-untracked.txt"
}

# trace_verdict <trace> — prints one line per unstoppable probe-source mktemp, then a final
# "MKTEMP_COUNT <n>" (every probe-source mktemp executed, any depth).
trace_verdict() {
  awk -F'|' -v srcs="$SRC_NAMES" '
    BEGIN { n = split(srcs, a, " "); for (i = 1; i <= n; i++) SRC[a[i]] = 1; cn = 0 }
    function close_to(k,   j, e, m, parts) {
      for (j = cn; j > k; j--) {
        for (e = 1; e <= ne[j]; e++) {
          split(ev[j, e], parts, SUBSEP)
          if (minv[j] >= 1 || parts[3] >= 2)
            printf "%s:%s depth=%s frame=%s frame-min-depth=%s\n", parts[1], parts[2], parts[3], nm[j], minv[j]
        }
        ne[j] = 0
      }
      cn = k
    }
    /^\++\|/ {
      src = $2; ln = $3; d = $4 + 0; st = $5
      cmd = $0; sub(/^\++\|[^|]*\|[^|]*\|[^|]*\|[^|]*\| ?/, "", cmd)
      nf = split(st, fr, " ")
      # bottom-up comparison with the open instances; FUNCNAME lists innermost first
      common = 0
      for (k = 1; k <= nf && k <= cn; k++) { if (nm[k] != fr[nf - k + 1]) break; common = k }
      if (common < cn) close_to(common)
      for (k = cn + 1; k <= nf; k++) { nm[k] = fr[nf - k + 1]; minv[k] = d; ne[k] = 0 }
      cn = nf
      if (cn > 0 && d < minv[cn]) minv[cn] = d
      if (cmd ~ /^(command[ \t]+)?([^ \t]*\/)?mktemp([ \t]|$)/ && (src in SRC)) {
        total++
        if (cn == 0) { if (d >= 2) printf "%s:%s depth=%s frame=- frame-min-depth=0\n", src, ln, d }
        else { ne[cn]++; ev[cn, ne[cn]] = src SUBSEP ln SUBSEP d }
      }
    }
    END { close_to(0); printf "MKTEMP_COUNT %d\n", total + 0 }
  ' "$1" | sort -u
}

if [ -n "$TRACE_ONLY" ]; then
  [ -r "$TRACE_ONLY" ] || { echo "audit-probe-fixtures: cannot read trace $TRACE_ONLY" >&2; exit 2; }
  [ "${#ONLY[@]}" -gt 0 ] && SRC_NAMES="${ONLY[*]}"
  trace_verdict "$TRACE_ONLY"; exit 0
fi

ASSERT_RE='^[[:space:]]*(OK|PASS|ok|✓|✔)([^[:alnum:]]|$)|^\[?PASS\]?|[1-9][0-9]* passed|PASS: [1-9]'

audit_one() {
  # Separate statements: in `local p="$1" o="$OUT/$p"` every word is expanded BEFORE local
  # assigns anything, so $p would still be empty when o is built.
  local p="$1" o w c rc
  o="$OUT/$p"
  [ -n "$p" ] || return 0
  mkdir -p "$o"
  # --- pass R ---
  w=$(mktemp -d "$WORK/r.XXXXXX") || { echo "UNVERIFIED mktemp" > "$o/R.verdict"; return; }
  if ! dirty_clone "$w"; then echo "UNVERIFIED clone" > "$o/R.verdict"; rm -rf "$w"; return; fi
  c="$w/hooks"
  snap "$c" > "$o/R.before" 2>&1
  ( cd "$c" && timeout "$PER_PROBE_TIMEOUT" "${BW[@]}" --bind "$w" "$w" --unsetenv TMPDIR \
      --chdir "$c" bash "tests/probes/$p" ) > "$o/R.log" 2>&1
  rc=$?; echo "$rc" > "$o/R.rc"
  snap "$c" > "$o/R.after" 2>&1
  if ! cmp -s "$o/R.before" "$o/R.after"; then diff "$o/R.before" "$o/R.after" > "$o/R.diff"; fi
  rm -rf "$w"
  # --- pass T ---
  w=$(mktemp -d "$WORK/t.XXXXXX") || { echo "UNVERIFIED mktemp" > "$o/T.verdict"; return; }
  if ! dirty_clone "$w"; then echo "UNVERIFIED clone" > "$o/T.verdict"; rm -rf "$w"; return; fi
  c="$w/hooks"
  # the bootstrap goes inside $w: --tmpfs /tmp hides everything else under /tmp, which is
  # where $WORK lives by default
  cp "$WORK/trace-env.sh" "$w/trace-env.sh"
  ( cd "$c" && timeout "$PER_PROBE_TIMEOUT" "${BW[@]}" --tmpfs /tmp --bind "$w" "$w" \
      --setenv TMPDIR /tmp --setenv BASH_ENV "$w/trace-env.sh" --setenv PROBE_TRACE_FILE "$w/trace" \
      --chdir "$c" bash "tests/probes/$p" ) > "$o/T.log" 2>&1
  echo "$?" > "$o/T.rc"
  if [ -s "$w/trace" ]; then trace_verdict "$w/trace" > "$o/T.sites"; else echo "NO_TRACE" > "$o/T.sites"; fi
  rm -rf "$w"
}
export -f audit_one snap dirty_clone trace_verdict
export REPO OUT WORK SRC_NAMES PER_PROBE_TIMEOUT
export BW_STR="${BW[*]}"
# BW is an array; rebuild it inside the xargs children from the exported string (no spaces
# inside any element).
printf '%s\n' "${PROBES[@]}" | xargs -P "$PAR" -I{} bash -c 'read -ra BW <<<"$BW_STR"; audit_one "$1"' _ {}

# --- verdict ---------------------------------------------------------------------------
red=0 unver=0
: > "$OUT/summary.txt"
for p in "${PROBES[@]}"; do
  o="$OUT/$p"; line=""
  if [ -f "$o/R.verdict" ] || [ -f "$o/T.verdict" ]; then
    line="UNVERIFIED $p: $(cat "$o/R.verdict" "$o/T.verdict" 2>/dev/null | tr '\n' ' ')"; unver=1
  else
    rrc=$(cat "$o/R.rc"); trc=$(cat "$o/T.rc")
    count=$(awk '/^MKTEMP_COUNT/ {print $2}' "$o/T.sites")
    sites=$(grep -v '^MKTEMP_COUNT' "$o/T.sites" | grep -v '^NO_TRACE' || true)
    if [ -f "$o/R.diff" ]; then line="RED $p: wrote into the clone it ran from under a failed mktemp (see $o/R.diff)"; red=1
    elif [ -n "$sites" ]; then
      line="RED $p: mktemp a gate cannot stop (inside \$( ), a pipeline or a subshell): $(tr '\n' ';' <<<"$sites")"; red=1
    elif [ "$rrc" = 124 ] || [ "$trc" = 124 ] || grep -q '^NO_TRACE' "$o/T.sites"; then
      line="UNVERIFIED $p: timed out or left no trace (R rc=$rrc, T rc=$trc)"; unver=1
    elif [ "$rrc" = 0 ]; then
      if [ -n "${ALLOW[$p]:-}" ]; then line="ok $p: exit 0 under rotmp, allowlisted — ${ALLOW[$p]}"
      elif [ "${count:-0}" -gt 0 ]; then
        line="RED $p: exit 0 under rotmp although it runs $count mktemp call(s) — a failed setup was swallowed"; red=1
      elif ! grep -qE "$ASSERT_RE" "$o/R.log"; then
        line="RED $p: exit 0 with no assertion printed — a probe that checks nothing"; red=1
      else line="ok $p: no temp-dir dependency (0 mktemp traced), asserts"
      fi
    else line="ok $p: exits $rrc under rotmp, clone untouched"
    fi
  fi
  echo "$line" >> "$OUT/summary.txt"
done
grep -E '^(RED|UNVERIFIED)' "$OUT/summary.txt" || true
total=${#PROBES[@]}
nred=$(grep -c '^RED' "$OUT/summary.txt"); nun=$(grep -c '^UNVERIFIED' "$OUT/summary.txt")
if [ "$red" -eq 1 ]; then
  echo "audit-probe-fixtures: RED — $nred of $total probes defective, $nun unverified (details: $OUT)"; exit 1
elif [ "$unver" -eq 1 ]; then
  echo "audit-probe-fixtures: UNVERIFIED — 0 defects, $nun of $total probes not verified (details: $OUT)"; exit 3
fi
echo "audit-probe-fixtures: GREEN — $total probes, no repo write, no swallowed setup, no unstoppable mktemp"
[ "$AUTO_OUT" -eq 1 ] && rm -rf "$OUT"
exit 0
