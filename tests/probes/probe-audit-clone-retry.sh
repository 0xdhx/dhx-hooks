#!/usr/bin/env bash
# probe-audit-clone-retry.sh — scripts/audit-probe-fixtures.sh retries a failed per-case clone once,
# into a fresh clone dir, before the pass is UNVERIFIED, and its last line names every retry.
#
# A `git` shim first on PATH fails the clones it is told to (by ordinal across the run, or all of
# them) and counts every clone; everything else goes to the real git. One planted bash case in a
# planted repo, audited with -j 1, clones in a fixed order: the scratch-sizing clone (2026-10-19),
# then pass R, T, M, each retry right after its failure.
#   run 1  no clone fails (control)  → GREEN, 4 clones, no retry named: the shim is transparent
#                                       and the note is not printed unconditionally
#   run 2  clones 2 and 5 fail once  → GREEN (rc 0), 6 clones: pass R and pass M each retried
#                                       once, the case `ok`, and the GREEN line names both retries
#   run 3  clones 2 and 3 fail       → UNVERIFIED (rc 3), 3 clones: the sizing clone, pass R's
#                                       clone and its one retry; the case never ran, T and M never
#                                       cloned, and the UNVERIFIED line names the retry
#   run 4  every clone fails         → UNVERIFIED (rc 3), 2 clones: the sizing clone and its one
#                                       retry; no case ran, and the line says the sizing clone failed
# Backs docs/decisions.md 2026-10-15 "a failed per-case clone is retried once" row (cross-repo's
# daily selftest went RED on one bad pack read in one clone of 233).
# Mutant hook: PROBE_AUDIT_OVERRIDE=<path> runs that audit script instead of the live one.
# Where bwrap cannot run, the audit cannot either: recorded as SKIP, never PASS.
# SAFE_FOR_LIVE: yes   (everything runs in mktemp repos; the audit clones THOSE under bwrap)
# HERMETIC_TIER: yes   (~5 s wall, measured 2026-10-15)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
AUDIT="${PROBE_AUDIT_OVERRIDE:-$REPO/scripts/audit-probe-fixtures.sh}"
PASS=0 FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL + 1)); }

BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc)
if ! type -P bwrap >/dev/null || ! "${BW[@]}" true 2>/dev/null; then
  echo "SKIP probe-audit-clone-retry: bwrap cannot run here, so the audit it exercises cannot either"
  exit 0
fi
REAL_GIT=$(type -P git) || { echo "FAIL fixture setup: no git on PATH"; exit 1; }

W=$(mktemp -d)
[[ -n "$W" && -d "$W" ]] || { echo "FAIL fixture setup: mktemp -d failed for W (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$W"' EXIT
F="$W/planted"
mkdir -p "$F/checks" "$W/bin" || { echo "FAIL fixture setup: could not lay out $W"; exit 1; }
printf '# planted\n' > "$F/README.md"
printf '#!/usr/bin/env bash\necho "PASS: 1"\n' > "$F/checks/probe-ok.sh"
( cd "$F" && git init -q && git config user.email probe@example.invalid && git config user.name probe \
  && git add -A && git commit -q -m planted ) || { echo "FAIL fixture setup: could not commit $F"; exit 1; }

cat > "$W/bin/git" <<'SHIM'
#!/usr/bin/env bash
if [ "${1:-}" = clone ]; then
  n=$(( $(cat "$SHIM_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$SHIM_COUNT"
  case " $SHIM_FAIL_AT " in *" $n "*|*" all "*) echo "fatal: injected clone failure #$n" >&2; exit 128 ;; esac
fi
exec "$SHIM_REAL_GIT" "$@"
SHIM
chmod +x "$W/bin/git" || { echo "FAIL fixture setup: could not chmod the git shim"; exit 1; }

# audit <run> <fail-at> — one audit of the planted case through the shim; sets rc, last, count, sum.
audit() {
  local n="$1"
  PATH="$W/bin:$PATH" SHIM_REAL_GIT="$REAL_GIT" SHIM_FAIL_AT="$2" SHIM_COUNT="$W/count$n" \
    bash "$AUDIT" --repo "$F" -j 1 --out "$W/out$n" checks/probe-ok.sh > "$W/audit$n.log" 2>&1
  rc=$?; last=$(tail -n1 "$W/audit$n.log"); count=$(cat "$W/count$n" 2>/dev/null || echo 0)
  sum=$(grep -E '^(ok|skip|partial|RED|UNVERIFIED) checks/probe-ok.sh:' "$W/out$n/summary.txt" 2>/dev/null || true)
}

audit 1 ""
[[ "$count" -eq 4 ]] || { echo "FAIL fixture setup: the git shim saw $count clones, not 4 — it is not on the audit's PATH"; sed 's/^/     /' "$W/audit1.log"; exit 1; }
if [[ "$rc" -eq 0 && "$last" == "audit-probe-fixtures: GREEN — 1 probes, "* && "$last" != *"clone retried"* ]]; then
  ok "[control] no clone fails: GREEN through the shim, 4 clones (sizing + R, T, M), no retry named"
else bad "[control] no clone fails" "got: rc $rc, $count clones, $last"; fi

audit 2 "2 5"
[[ "$rc" -eq 0 && "$sum" == "ok checks/probe-ok.sh:"* ]] \
  && ok "[once] a clone that fails once in pass R and once in pass M: the case is ok, the audit GREEN (rc 0)" \
  || bad "[once] one failed clone per pass is retried, not UNVERIFIED" "got: rc $rc, ${sum:-<no verdict line>}" "$(tail -n3 "$W/audit2.log")"
[[ "$count" -eq 6 ]] && ok "[once] exactly one retry per failed clone: 6 clones for sizing, 3 passes and 2 failures" \
  || bad "[once] clone count" "want 6, got $count"
[[ "$last" == "audit-probe-fixtures: GREEN — 1 probes (clone retried: checks/probe-ok.sh pass R,M), "* ]] \
  && ok "[once] the GREEN line names the case and both passes whose clone was retried" \
  || bad "[once] the GREEN line names the retries" "got: $last"

audit 3 "2 3"
[[ "$rc" -eq 3 && "$sum" == "UNVERIFIED checks/probe-ok.sh: UNVERIFIED clone, failed on its retry too"* ]] \
  && ok "[always] a clone that fails on its retry too: UNVERIFIED (rc 3), saying so" \
  || bad "[always] a persistent clone failure stays UNVERIFIED" "got: rc $rc, ${sum:-<no verdict line>}"
[[ "$count" -eq 3 && ! -e "$W/out3/checks/probe-ok.sh/R.log" ]] \
  && ok "[always] one retry, then stop: 3 clones (sizing, R, its retry), the case never ran, T and M never cloned" \
  || bad "[always] a persistent failure is retried once and the case not run" "got: $count clones, R.log $( [ -e "$W/out3/checks/probe-ok.sh/R.log" ] && echo present || echo absent)"
[[ "$last" == "audit-probe-fixtures: UNVERIFIED — 0 defects, 1 of 1 probes not verified (clone retried: checks/probe-ok.sh pass R) "* ]] \
  && ok "[always] the UNVERIFIED line names the retry too" \
  || bad "[always] the UNVERIFIED line names the retry" "got: $last"

audit 4 all
[[ "$rc" -eq 3 && "$last" == "UNVERIFIED: the sizing clone failed on its retry too"*"no probe was audited"* && "$count" -eq 2 \
   && ! -e "$W/out4/checks/probe-ok.sh/R.log" ]] \
  && ok "[sizing] the scratch-sizing clone is retried once, then the run is UNVERIFIED (rc 3) naming it, no case run" \
  || bad "[sizing] a sizing clone that fails twice" "got: rc $rc, $count clones, $last"

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
