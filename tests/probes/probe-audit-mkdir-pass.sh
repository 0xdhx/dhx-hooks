#!/usr/bin/env bash
# probe-audit-mkdir-pass.sh — scripts/audit-probe-fixtures.sh reds each (b) mkdir-helper shape
# and passes the (a) one, and sorts a pass-R exit 0 into ok / skip / RED, run for real over
# planted probes.
#
# The staged lint blocks an ungated `X=$(mkdir-helper)` at commit; the daily audit is the
# behavioural half. Its pass M makes mkdir fail in the probe's own shell and reds a probe that
# then exits 0 without a SKIP (a swallowed setup) or changes its clone in a way the normal run
# did not (a failed mkdir that sent a later cd or git into the repo); its traced pass reds a
# mkdir, run inside $( ), whose target is outside every mktemp root. Its pass R (every mktemp
# fails) accepts an exit 0 only with no mktemp traced AND an assertion (ok) or a line starting
# SKIP (skip, named on the verdict line). This probe commits ten small probes into a throwaway
# repo beside a copy of the LIVE audit script and runs the audit over them, then a second time
# over a skip and an ok alone, so the verdict under test is the one the daily run applies —
# never a transcription.
#   b3  prints its path unchecked; the caller cd's without a guard and writes     → RED (M)
#   b2  prints only when mkdir succeeded; the caller runs git -C "$X"             → RED (M)
#   sw  an unchecked top-level mkdir, then PASS and exit 0                         → RED (M)
#   b1  a $( ) helper that builds under $PWD, outside every mktemp root            → RED (T)
#   a   the b3 helper, gated in the probe's own shell                              → ok
#   sk  a denied mkdir followed by an explicit SKIP                                → ok
#   hs  no fixture, a declared SKIP, exit 0                                        → skip (R)
#   ho  prints `0 passed, 0 failed`, exit 0                                        → RED (R)
#   hx  `SKIP` only mid-line, exit 0                                               → RED (R)
#   sm  an unchecked mktemp, then SKIP and exit 0                                  → RED (R)
#   run 2 over hs + a: GREEN, and the GREEN line names probe-hs.sh as skipped
#   run 3 over ev, a caller canary exported: in each of R, T and M the probe's environment is the
#         caller's, canary included, plus the audit's documented sandbox settings — none of the
#         audit's own exported variables or functions (read from each pass's log, not the verdict)
#   run 4 over tx + ts + mf: a traced run that exits 1 with no SKIP (passes R and M fine) is
#         UNVERIFIED by name and named on the last line as traced only in part; one that prints SKIP
#         before exiting 1 keeps `ok` (positive control); a malformed SUITE_TIMEOUT → UNVERIFIED; the
#         undeclared case's T.budget reads "240 default"
#   run 5 over a with --deadline 61: no pass can start → UNVERIFIED by name, summary printed
# Where bwrap cannot run, the audit cannot either: recorded as SKIP, never PASS.
#
# Backs docs/decisions.md "Probe fixture builders blocked on every path" row (2026-09-26), the
# 2026-10-13 Post-Audit Refinements row (pass R's declared-skip class) and the 2026-12-12 row on
# the audit's case environment.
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
{ mkdir -p "$R/scripts/lib" && cp "$REPO/scripts/lib/probe-budget.sh" "$R/scripts/lib/"; } || { echo "FAIL fixture setup: could not copy scripts/lib/probe-budget.sh"; exit 1; }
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
# bare <name> <body> — a probe WITHOUT the prelude: pass R's exit-0 rule is the subject.
bare() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$R/tests/probes/probe-$1.sh"; }
bare hs 'echo "SKIP probe-hs: the tool it measures is not on PATH"
exit 0'
bare ho 'echo "0 passed, 0 failed"
exit 0'
bare hx 'echo "nothing to SKIP here"
exit 0'
bare sm 'mktemp -d >/dev/null 2>&1
echo "SKIP probe-sm: no scratch dir"
exit 0'
# ev: prints the names it was started with, one line for variables and one for functions (run 3).
bare ev 'echo "ENV-VARS $(compgen -e | sort -u | tr "\n" " ")"
echo "ENV-FUNCS $(declare -Fx | sed "s/^declare -fx //" | sort -u | tr "\n" " ")"
echo "PASS: 1"'
# tx: fails only when traced (pass T's bootstrap sets -x), passes R and M (run 4).
bare tx 'case $- in *x*) echo "FAIL only when traced"; exit 1 ;; esac
echo "PASS: 1"'
# ts: as tx, but declares a SKIP before it stops (run 4's positive control).
bare ts 'case $- in *x*) echo "SKIP traced arm: a resource this sandbox withholds"; exit 1 ;; esac
echo "PASS: 1"'
# mf: a malformed budget declaration (run 4).
bare mf '# SUITE_TIMEOUT: banana
echo "PASS: 1"'

( cd "$R" && git init -q && git config user.email probe@example.invalid && git config user.name probe \
  && git add -A && git commit -q -m planted ) || { echo "FAIL fixture setup: could not commit the planted repo"; exit 1; }

OUT="$W/out"
( cd "$R" && bash scripts/audit-probe-fixtures.sh -j 6 --out "$OUT" \
    probe-b3.sh probe-b2.sh probe-sw.sh probe-b1.sh probe-a.sh probe-sk.sh \
    probe-hs.sh probe-ho.sh probe-hx.sh probe-sm.sh ) > "$W/audit.log" 2>&1
rc=$?
[[ -s "$OUT/summary.txt" ]] || { echo "FAIL fixture setup: the audit wrote no summary (rc $rc)"; sed 's/^/     /' "$W/audit.log"; exit 1; }

verdict() { grep -E "^(ok|skip|RED|UNVERIFIED) probe-$1\.sh:" "$OUT/summary.txt" || true; }
expect() { # expect <name> <RED|ok|skip> <substring of the reason> <label>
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
expect hs skip "SKIP probe-hs: the tool"               "exit 0, no mktemp, a declared SKIP: a skip, quoting its line"
expect ho RED "a probe that checks nothing"            "exit 0 printing only 0 passed, 0 failed: still a probe that checks nothing"
expect hx RED "a probe that checks nothing"            "SKIP in mid-line is not a declared skip"
expect sm RED "runs 1 mktemp call(s)"                  "SKIP after a failed mktemp: the mktemp rule reds it, never skip"
last=$(tail -n1 "$W/audit.log")
[[ "$last" == "audit-probe-fixtures: RED — "*"(1 skipped in this environment, not measured: probe-hs.sh)"* ]] \
  && ok "the RED verdict line names the skipped probe" || bad "the RED verdict line names the skipped probe" "got: $last"

# Run 2: a skip beside an ok and no defect — GREEN, and the GREEN line names the skip.
OUT2="$W/out2"
( cd "$R" && bash scripts/audit-probe-fixtures.sh -j 2 --out "$OUT2" probe-hs.sh probe-a.sh ) > "$W/audit2.log" 2>&1
rc2=$?
last2=$(tail -n1 "$W/audit2.log")
if [[ "$rc2" -eq 0 && "$last2" == "audit-probe-fixtures: GREEN — 2 probes (1 skipped in this environment, not measured: probe-hs.sh), "* ]]; then
  ok "a skip and an ok: GREEN (exit 0), the GREEN line names probe-hs.sh as skipped"
else bad "a skip and an ok: GREEN naming the skip" "want rc 0 + GREEN … (1 skipped … probe-hs.sh)" "got:  rc $rc2, $last2"; fi

# Run 3 (2026-12-12): every pass starts a probe in the environment the audit itself was started
# in, never one carrying the audit's own exports. Before, its 18 exported variables and 16
# exported functions reached every case; a probe assigning the inherited OUT a 326 KB value
# then failed every later exec (E2BIG) and the traced pass stopped at 58% while the audit read
# GREEN. The verdict line never shows this, so each pass's own log is read. The canary is the
# positive control: it proves the dump ran in that pass and that the caller's exports survive.
OUT3="$W/out3"
( cd "$R" && export APF_TEST_CANARY=1 && bash scripts/audit-probe-fixtures.sh -j 1 --out "$OUT3" probe-ev.sh ) > "$W/audit3.log" 2>&1
base_vars=$(APF_TEST_CANARY=1 bash -c 'compgen -e' | sort -u)
base_funcs=$(bash -c 'declare -Fx' | sed 's/^declare -fx //' | sort -u)
# Allowed beyond the caller's own: what the audit's launches set by name (each `--setenv NAME`
# in the audited script itself, so no list here drifts from it), less its APF_* handoffs, which
# must never reach a case; plus bash's own PWD / OLDPWD / SHLVL.
allowed=$( { printf '%s\n' $base_vars PWD OLDPWD SHLVL
             grep -oE -- '--setenv [A-Z_][A-Z0-9_]*' "$R/scripts/audit-probe-fixtures.sh" | cut -d' ' -f2 | grep -v '^APF_'
           } | sort -u)
[[ "$allowed" == *TMPDIR* ]] || { echo "FAIL fixture setup: no --setenv names read from the audit script"; exit 1; }
for P in R T M; do
  log="$OUT3/probe-ev.sh/$P.log"
  vars=$(sed -n 's/^ENV-VARS //p' "$log" 2>/dev/null | head -n1)
  funcs=$(sed -n 's/^ENV-FUNCS //p' "$log" 2>/dev/null | head -n1)
  if [[ " $vars " != *" APF_TEST_CANARY "* ]]; then
    bad "[ev] pass $P: the planted probe dumped its environment, the caller's canary in it" \
      "no ENV-VARS line with APF_TEST_CANARY in $log" "audit: $(tail -n1 "$W/audit3.log")"
    continue
  fi
  ok "[ev] pass $P: the planted probe dumped its environment, the caller's canary in it"
  extra=$(comm -23 <(printf '%s\n' $vars | sort -u) <(printf '%s\n' "$allowed") | tr '\n' ' ')
  [[ -z "${extra// /}" ]] && ok "[ev] pass $P: no audit-private variable reached the probe" \
    || bad "[ev] pass $P: no audit-private variable reached the probe" "extra: $extra"
  xf=$(comm -23 <(printf '%s\n' $funcs | sort -u) <(printf '%s\n' "$base_funcs" | sed '/^$/d') | tr '\n' ' ')
  [[ -z "${xf// /}" ]] && ok "[ev] pass $P: no audit function reached the probe" \
    || bad "[ev] pass $P: no audit function reached the probe" "extra: $xf"
done

# Run 4 (2026-12-12): pass T's exit and a malformed budget. Pass T injects no fault, so a traced
# run that exits non-zero without a SKIP traced only the run before it stopped: UNVERIFIED by name,
# and named on the last line (before, its rc was read only for a timeout and nothing said so). A
# SKIP line exempts it (ts). A malformed SUITE_TIMEOUT is an error here as in run-probes.sh, never
# a silent default.
OUT4="$W/out4"
( cd "$R" && bash scripts/audit-probe-fixtures.sh -j 3 --out "$OUT4" probe-tx.sh probe-ts.sh probe-mf.sh ) > "$W/audit4.log" 2>&1
rc4=$?
OUT="$OUT4"
[[ "$rc4" -eq 3 ]] && ok "[run 4] the audit exits 3 (UNVERIFIED)" || bad "[run 4] the audit exit code" "want 3, got $rc4" "$(tail -n1 "$W/audit4.log")"
expect tx UNVERIFIED "pass T exited 1 with no SKIP line — trace covers only the run before it stopped" "a traced run that stops early with no SKIP is UNVERIFIED by name"
expect ts ok "no temp-dir dependency" "a traced run that declares a SKIP before it stops keeps its verdict"
last4=$(tail -n1 "$W/audit4.log")
[[ "$last4" == *"(1 traced only in part, pass T exited non-zero: probe-tx.sh)"* ]] \
  && ok "[run 4] the last line names probe-tx.sh as traced only in part" \
  || bad "[run 4] the last line names probe-tx.sh as traced only in part" "got: $last4"
expect mf UNVERIFIED "malformed SUITE_TIMEOUT tag (banana)"     "a malformed budget declaration is an error, never a default"
[[ "$(cat "$OUT4/probe-tx.sh/T.budget" 2>/dev/null)" == "240 default" ]] && ok "[tx] an undeclared case gets the 240 s floor, recorded in T.budget"   || bad "[tx] an undeclared case gets the 240 s floor, recorded in T.budget" "got: $(cat "$OUT4/probe-tx.sh/T.budget" 2>&1)"

# Run 5 (2026-12-12): --deadline bounds the run. With 61 s and the 60 s verdict margin, no pass can
# start: the case is UNVERIFIED by name, and the summary still prints (an outer kill printed none).
OUT5="$W/out5"
( cd "$R" && bash scripts/audit-probe-fixtures.sh -j 1 --deadline 61 --out "$OUT5" probe-a.sh ) > "$W/audit5.log" 2>&1
rc5=$?
OUT="$OUT5"
[[ "$rc5" -eq 3 ]] && ok "[run 5] the audit exits 3 (UNVERIFIED)" || bad "[run 5] the audit exit code" "want 3, got $rc5" "$(tail -n1 "$W/audit5.log")"
expect a UNVERIFIED "audit deadline reached before pass R" "a case the deadline never let start is UNVERIFIED by name"
[[ -s "$OUT5/summary.txt" ]] && ok "[run 5] the summary printed" || bad "[run 5] the summary printed" "no $OUT5/summary.txt"

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
