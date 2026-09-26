#!/usr/bin/env bash
# probe-audit-mkdir-pass.sh — scripts/audit-probe-fixtures.sh reds each (b) mkdir-helper shape
# and passes the (a) one, run for real over planted probes.
#
# The staged lint blocks an ungated `X=$(mkdir-helper)` at commit; the daily audit is the
# behavioural half. Its pass M makes mkdir fail in the probe's own shell and reds a probe that
# then exits 0 without a SKIP (a swallowed setup) or changes its clone in a way the normal run
# did not (a failed mkdir that sent a later cd or git into the repo); its traced pass reds a
# mkdir, run inside $( ), whose target is outside every mktemp root. This probe commits six
# small probes into a throwaway repo beside a copy of the LIVE audit script and runs the audit
# over them, so the verdict under test is the one the daily run applies — never a transcription.
#   b3  prints its path unchecked; the caller cd's without a guard and writes     → RED (M)
#   b2  prints only when mkdir succeeded; the caller runs git -C "$X"             → RED (M)
#   sw  an unchecked top-level mkdir, then PASS and exit 0                         → RED (M)
#   b1  a $( ) helper that builds under $PWD, outside every mktemp root            → RED (T)
#   a   the b3 helper, gated in the probe's own shell                              → ok
#   sk  a denied mkdir followed by an explicit SKIP                                → ok
# Where bwrap cannot run, the audit cannot either: recorded as SKIP, never PASS.
#
# Backs docs/decisions.md "Probe fixture builders blocked on every path" row (2026-09-26).
# SAFE_FOR_LIVE: yes   (everything runs in a mktemp repo; the audit clones THAT repo under bwrap)
# HERMETIC_TIER: yes   (~10 s wall, measured 2026-09-26)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
AUDIT="$REPO/scripts/audit-probe-fixtures.sh"
PASS=0 FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL + 1)); }

BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc)
if ! type -P bwrap >/dev/null || ! "${BW[@]}" true 2>/dev/null; then
  echo "SKIP probe-audit-mkdir-pass: bwrap cannot run here, so the audit it exercises cannot either"
  exit 0
fi

W=$(mktemp -d)
[[ -n "$W" && -d "$W" ]] || { echo "FAIL fixture setup: mktemp -d failed for W (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$W"' EXIT
R="$W/repo"
mkdir -p "$R/scripts" "$R/tests/probes" "$R/docs" || { echo "FAIL fixture setup: could not lay out $R"; exit 1; }
cp "$AUDIT" "$R/scripts/" || { echo "FAIL fixture setup: could not copy $AUDIT"; exit 1; }
printf 'x\n' > "$R/docs/backlog.md"; printf 'x\n' > "$R/docs/troubleshooting.md"

# planted <name> <body> — a probe with the shared prelude (a gated mktemp root T).
planted() {
  { printf '#!/usr/bin/env bash\nset -uo pipefail\n'
    printf 'T=$(mktemp -d) || { echo "FAIL fixture setup: mktemp"; exit 1; }\n'
    printf '%s\n' "$2"; } > "$R/tests/probes/probe-$1.sh"
}
planted b3 'mkfx() { local d="$T/$1"; mkdir -p "$d"; printf "%s" "$d"; }
X=$(mkfx a)
cd "$X"; echo leak > planted-leak.txt
echo "PASS: 1"'
planted b2 'mkc() { local d="$T/$1"; mkdir -p "$d" && printf "%s" "$d"; }
X=$(mkc a)
git -C "$X" config --local planted.leak yes 2>/dev/null
echo "PASS: 1"'
planted sw 'mkdir -p "$T/needed"
echo "PASS: 1"'
planted b1 'mk() { mkdir -p "$PWD/escape-dir"; printf "%s" "$PWD/escape-dir"; }
X=$(mk)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mk"; exit 1; }
echo "PASS: 1"'
planted a 'mkfx() { local d="$T/$1"; mkdir -p "$d"; printf "%s" "$d"; }
X=$(mkfx a)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx a"; exit 1; }
cd "$X" && echo inside > f
echo "PASS: 1"'
planted sk 'mkdir -p "$T/needs" 2>/dev/null || { echo "SKIP probe-sk: cannot create a scratch dir"; exit 0; }
echo "PASS: 1"'

( cd "$R" && git init -q && git config user.email probe@example.invalid && git config user.name probe \
  && git add -A && git commit -q -m planted ) || { echo "FAIL fixture setup: could not commit the planted repo"; exit 1; }

OUT="$W/out"
( cd "$R" && bash scripts/audit-probe-fixtures.sh -j 6 --out "$OUT" \
    probe-b3.sh probe-b2.sh probe-sw.sh probe-b1.sh probe-a.sh probe-sk.sh ) > "$W/audit.log" 2>&1
rc=$?
[[ -s "$OUT/summary.txt" ]] || { echo "FAIL fixture setup: the audit wrote no summary (rc $rc)"; sed 's/^/     /' "$W/audit.log"; exit 1; }

verdict() { grep -E "^(ok|RED|UNVERIFIED) probe-$1\.sh:" "$OUT/summary.txt" || true; }
expect() { # expect <name> <RED|ok> <substring of the reason> <label>
  local v; v=$(verdict "$1")
  if [[ "$v" == "$2 "* && "$v" == *"$3"* ]]; then ok "[$1] $4"
  else bad "[$1] $4" "want: $2 … $3" "got:  ${v:-<no verdict line>}"; fi
}
[[ "$rc" -eq 1 ]] && ok "the audit exits 1 (RED) over the planted set" || bad "the audit exit code" "want 1, got $rc"
expect b3 RED "changed its clone only when mkdir failed: > ?? planted-leak.txt" "unchecked print + unguarded cd: pass M reds the write into the clone"
expect b2 RED "changed its clone only when mkdir failed: > planted.leak=yes" "print-only-on-success + git -C: pass M reds the empty path landing in the repo"
expect sw RED "swallowed"                              "unchecked setup mkdir then exit 0: the stop oracle reds it"
expect b1 RED "mkdir-outside-root="                    "a \$( ) helper building under \$PWD: the traced pass reds it"
expect a  ok  "clone untouched"                        "(a) the same helper gated in the probe's shell passes"
expect sk ok  "clone untouched"                        "a denied mkdir that SKIPs out is not a swallowed setup"

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
