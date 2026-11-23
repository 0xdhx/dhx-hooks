#!/usr/bin/env bash
# probe-dirty-tree-attribution-gate.sh — dirty-tree attribution allowlist gate +
# strict fail-open wrapper regression probe.
# SAFE_FOR_LIVE: yes
#
# Exercises: (1) a non-allowlisted repo emits the pre-enrichment bare-count line
# BYTE-IDENTICAL with NO helper invocation; (2) helper absent / hung / malformed /
# `--version`-rc-nonzero / zero-byte each degrade to the byte-identical bare line
# SILENTLY (the TRANSIENT class); (3) the three PERMANENT degrades each earn the
# bare line PLUS exactly one factual notice line — exit 3 (dhx-who serialization
# canary), protocol mismatch, and over-cap payload (the 2048-byte session-start cap,
# 2026-11-21: passed as --max-bytes and backstopped at the same value, boundary
# relayed at 2048 / discarded at 2049); (4) the enriched path emits the
# payload INSTEAD of the bare line and passes --repo <toplevel> + --self
# <session_id> (HP-015); (5) clean-tree and DHX_SKIP_DIRTY_CHECK=1 paths stay
# silent exit-0; (6) no banned action verb and no relative-age token reaches stdout
# in any scenario; (7) the OUTCOME LOG (2026-09-18): one TSV line per allowlisted run
# with the right outcome for every exit path, stdout byte-identical with and without it,
# fail-open on an unwritable path, rotation past 1 MiB, and hermetic — off under any
# seam, with a positive control that the default path IS written when no seam is set.
# Control-tested 2026-09-18 via DHX_DIRTY_TREE_HOOK_UNDER_TEST (null mutant GREEN):
# hermetic branch removed → RED · payload/version 124 split collapsed → RED each ·
# rotation removed → RED · ok-line dropped → RED · a log that echoes to stdout → RED.
#
# The transient/permanent split is the load-bearing invariant here, not an
# implementation detail: both defective guards fused a transient cause with a
# permanent one in a single `||`, so the permanent cause inherited the transient
# one's silence. The ANTI-NOISE arms (timeout, zero-byte, helper-absent,
# non-allowlisted) are what prove silence was not traded for spam.
# Backs: docs/decisions.md 2026-07-28 dirty-tree attribution enrichment row
#        + 2026-07-30 non-silent-degrade row + 2026-09-18 outcome-log section.
# Run: bash tests/probes/probe-dirty-tree-attribution-gate.sh
#
# All fixtures live in mktemp; the helper is always a local stub (the hook's
# DHX_DIRTY_TREE_WHO / _ALLOWLIST / _WHO_TIMEOUT seams) — the live transcript
# store, live pid-files, and the real dhx-who are never touched.
# DHX_DIRTY_TREE_HOOK_UNDER_TEST overrides the hook path (control-testing seam).
set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

HOOK="${DHX_DIRTY_TREE_HOOK_UNDER_TEST:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/dhx/dhx-dirty-tree.sh}"

PASS=0; FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; FAIL=$((FAIL+1)); }
check_eq() { # label, got, want
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — expected [$3], got [$2]"; fi
}

TMP=$(mktemp -d)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — the fixture repos would be /fixture-repo and /clean-repo"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
# Defence in depth for the OUTCOME LOG: even a hook whose hermetic branch is broken (a
# mutant, a regression) writes its default log under $TMP, never the operator's real one.
export XDG_STATE_HOME="$TMP/state"
# The budget columns key on the hook SETTING DHX_WHO_STATS=1 for the payload run; an inherited
# value would let a hook that forgot to set it pass, so it is cleared for every run below.
unset DHX_WHO_STATS

# ---- fixture repos ---------------------------------------------------------
REPO="$TMP/fixture-repo"
git init -q "$REPO"
[[ "$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$REPO" && pwd -P)" ]] \
  || { echo "FAIL fixture setup: $REPO is not its own git repo — refusing to commit"; exit 1; }
git -C "$REPO" -c user.email=p@e -c user.name=p commit -q --allow-empty -m init
echo tracked > "$REPO/a.txt"
git -C "$REPO" add a.txt
git -C "$REPO" -c user.email=p@e -c user.name=p commit -q -m add
echo changed > "$REPO/a.txt"          # 1 modified
echo new > "$REPO/b.txt"              # 1 untracked
REPO_TOP=$(git -C "$REPO" rev-parse --show-toplevel)
BARE="Working tree has 2 uncommitted changes (1 modified, 1 untracked)"

CLEAN="$TMP/clean-repo"
git init -q "$CLEAN"
git -C "$CLEAN" -c user.email=p@e -c user.name=p commit -q --allow-empty -m init
CLEAN_TOP=$(git -C "$CLEAN" rev-parse --show-toplevel)
# "clean tree emits nothing" is silent for a MISSING dir too, so the arm must start from a
# real, clean repo (2026-09-25 fixture-setup sweep).
[[ -n "$CLEAN_TOP" && "$CLEAN_TOP" == "$(cd "$CLEAN" 2>/dev/null && pwd -P)" && -z "$(git -C "$CLEAN" status --porcelain 2>/dev/null)" ]] \
  && git -C "$CLEAN" rev-parse -q --verify HEAD >/dev/null \
  || { echo "FAIL fixture setup: $CLEAN did not build as a clean committed repo"; exit 1; }

STDIN_JSON=$(printf '{"cwd":"%s","session_id":"probe-uuid-1234"}' "$REPO")

# ---- helper stubs ----------------------------------------------------------
CALLLOG="$TMP/calls.log"

mk_stub() { # name, payload-mode
  local f="$TMP/stub-$1.sh"
  cat > "$f" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CALLLOG"
if [ "\${1:-}" = "--version" ]; then
  case "$2" in
    wrongver) echo "dhx-who protocol 2"; exit 0 ;;
    verfail)  echo "helper blew up before printing a version"; exit 7 ;;
    *)        echo "dhx-who protocol 1"; exit 0 ;;
  esac
fi
case "$2" in
  zerobyte)  : ;;   # protocol-clean helper, empty payload
  good)
    printf '[shared-tree state] fixture-repo: 2 uncommitted (1 modified, 1 untracked). Snapshot 07-28 00:00Z\n'
    printf 'peer "probe peer" (CCS a) - LIVE, session busy; last observed edit 07-28 00:00Z\n'
    printf '  M a.txt (mtime 07-28 00:00Z)\n'
    ;;
  hang)      [ "\${DHX_WHO_STATS:-}" = "1" ] && echo "dhx-who stats: expanded=1 dir_gate_skips=0 cache_hits=0 budget_ms=6000 elapsed_ms=10 budget=ok pending=0 refresh=none" >&2
             sleep 60 ;;
  malformed) printf 'not a payload at all\n' ;;
  exit3)     exit 3 ;;
  oversize)  printf '[shared-tree state] '; head -c 20000 /dev/zero | tr '\0' x; printf '\n' ;;
  atcap)     printf '[shared-tree state] '; head -c 2027 /dev/zero | tr '\0' x; printf '\n' ;;
  overcap1)  printf '[shared-tree state] '; head -c 2028 /dev/zero | tr '\0' x; printf '\n' ;;
esac
exit 0
EOF
  chmod +x "$f"
  echo "$f"
}

S_GOOD=$(mk_stub good good)
S_HANG=$(mk_stub hang hang)
S_MALF=$(mk_stub malformed malformed)
S_WVER=$(mk_stub wrongver wrongver)
S_EX3=$(mk_stub exit3 exit3)
S_BIG=$(mk_stub oversize oversize)
S_ATCAP=$(mk_stub atcap atcap)
S_OVER1=$(mk_stub overcap1 overcap1)
S_VFAIL=$(mk_stub verfail verfail)
S_ZERO=$(mk_stub zerobyte zerobyte)

run_hook() { # stdin-json, then env overrides as leading VAR=val words via env
  printf '%s' "$1" | bash "$HOOK"
}

# ---- 1. non-allowlisted repo: bare line, zero helper invocations -----------
: > "$CALLLOG"
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="/nonexistent-shared-tree" DHX_DIRTY_TREE_WHO="$S_GOOD" \
      run_hook "$STDIN_JSON")
check_eq "non-allowlisted repo emits byte-identical bare line" "$OUT" "$BARE"
if [ ! -s "$CALLLOG" ]; then ok "non-allowlisted repo never invokes the helper"; \
  else bad "helper was invoked for a non-allowlisted repo: $(cat "$CALLLOG")"; fi

# ---- 2. helper absent -------------------------------------------------------
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$TMP/no-such-helper" \
      run_hook "$STDIN_JSON")
check_eq "helper absent degrades to bare line" "$OUT" "$BARE"

# ---- 3. helper hung: timeout fires ------------------------------------------
T0=$SECONDS
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_HANG" \
      DHX_DIRTY_TREE_WHO_TIMEOUT=1 run_hook "$STDIN_JSON")
ELAPSED=$((SECONDS - T0))
check_eq "helper hung degrades to bare line" "$OUT" "$BARE"
_B5=$(probe_scaled 5)
if [ "$ELAPSED" -le "$_B5" ]; then ok "hung helper bounded by timeout (${ELAPSED}s, bound ${_B5}s)"; \
  else bad "hook blocked ${ELAPSED}s despite 1s timeout (bound ${_B5}s)"; fi
# ANTI-NOISE ARM (2026-07-30 ruling): a timeout is TRANSIENT — a per-run race on
# a fleet whose legitimate cold range (3.5-6.3s) sits close under the 8s bound.
# It must stay silent even though protocol/ceiling now speak.
check_eq "timeout stays silent — no degrade notice (transient)" \
  "$(echo "$OUT" | wc -l | tr -d ' ')" "1"

# ---- 4. malformed payload ----------------------------------------------------
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_MALF" \
      run_hook "$STDIN_JSON")
check_eq "malformed payload degrades to bare line" "$OUT" "$BARE"

# ---- 5. wrong protocol version: degrade + SPEAK, payload never requested -----
# PERMANENT arm (2026-07-30): a helper that answered with a protocol this hook
# does not speak never self-heals — it earns one notice line.
: > "$CALLLOG"
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_WVER" \
      run_hook "$STDIN_JSON")
check_eq "wrong protocol version first line is the bare count" \
  "$(echo "$OUT" | head -1)" "$BARE"
if grep -q 'protocol mismatch' <<<"$(sed -n 2p <<<"$OUT")"; then \
  ok "wrong protocol version emits the mismatch notice"; \
  else bad "protocol-mismatch notice missing/wrong: [$(echo "$OUT" | sed -n 2p)]"; fi
if grep -qF 'dhx-who protocol 2' <<<"$(sed -n 2p <<<"$OUT")"; then \
  ok "mismatch notice reports the OBSERVED protocol string"; \
  else bad "notice omits observed string: [$(echo "$OUT" | sed -n 2p)]"; fi
check_eq "wrong protocol version emits exactly two lines" \
  "$(echo "$OUT" | wc -l | tr -d ' ')" "2"
check_eq "wrong version stops at --version (no payload call)" "$(cat "$CALLLOG")" "--version"

# ---- 5b. --version probe FAILS (rc!=0): transient, stays silent --------------
# This is the split that matters: the old guard fused rc!=0 with a wrong string
# in one ||, so protocol drift inherited the silence of a broken probe.
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_VFAIL" \
      run_hook "$STDIN_JSON")
check_eq "--version rc!=0 stays silent (transient, no notice)" "$OUT" "$BARE"

# ---- 6. exit 3: the loud canary degrade --------------------------------------
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_EX3" \
      run_hook "$STDIN_JSON")
check_eq "exit-3 first line is the bare count" "$(echo "$OUT" | head -1)" "$BARE"
if grep -q "canary failed (helper exit 3" <<<"$(sed -n 2p <<<"$OUT")"; then \
  ok "exit-3 second line is the factual canary notice"; \
  else bad "exit-3 canary line missing/wrong: [$(echo "$OUT" | sed -n 2p)]"; fi
check_eq "exit-3 emits exactly two lines" "$(echo "$OUT" | wc -l | tr -d ' ')" "2"

# ---- 7. good payload: emitted INSTEAD of bare line, correct argv --------------
: > "$CALLLOG"
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" \
      run_hook "$STDIN_JSON")
check_eq "enriched path first line is the payload header" \
  "$(echo "$OUT" | head -1 | cut -c1-19)" "[shared-tree state]"
if grep -qF "$BARE" <<<"$OUT"; then \
  bad "enriched path also emitted the bare line (payload must replace it)"; \
  else ok "enriched path emits payload instead of bare line"; fi
if grep -qF -- "--repo $REPO_TOP --self probe-uuid-1234" "$CALLLOG"; then \
  ok "helper invoked with --repo <toplevel> --self <session_id>"; \
  else bad "helper argv wrong: $(cat "$CALLLOG")"; fi

# ---- 8. oversize payload: degrade + SPEAK, never truncates ---------------------
# PERMANENT arm (2026-07-30): an over-cap payload discards the one thing the
# design says is NOT re-derivable (the owner map), and persists while the tree
# stays this dirty. Derive the expected byte count from the stub itself so the
# assertion proves the notice reports the ACTUAL size, not a constant.
EXPECT_BIG=$(bash "$S_BIG" --repo "$REPO_TOP" 2>/dev/null | wc -c | tr -d ' ')
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_BIG" \
      run_hook "$STDIN_JSON")
check_eq "oversize payload first line is the bare count" \
  "$(echo "$OUT" | head -1)" "$BARE"
if grep -qF "$EXPECT_BIG bytes vs 2048 limit" <<<"$(sed -n 2p <<<"$OUT")"; then \
  ok "over-cap notice reports actual bytes vs the cap ($EXPECT_BIG > 2048)"; \
  else bad "over-cap notice missing/wrong: [$(echo "$OUT" | sed -n 2p)]"; fi
if grep -q 'discarded whole, not truncated' <<<"$(sed -n 2p <<<"$OUT")"; then \
  ok "over-cap notice states the payload was discarded, not truncated"; \
  else bad "over-cap notice omits the discard-vs-truncate fact"; fi
check_eq "oversize payload emits exactly two lines" \
  "$(echo "$OUT" | wc -l | tr -d ' ')" "2"

# ---- 8a. the session-start cap (2026-11-21, design note § 4a row 3 / F4) ---------
# The hook owns the cap: it passes --max-bytes 2048 to the helper, and the same 2048 is
# its backstop, tested `>` on the emitted file. Boundary: a 2048-byte payload is relayed
# whole, a 2049-byte one is discarded whole with the over-cap notice.
: > "$CALLLOG"
DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" run_hook "$STDIN_JSON" >/dev/null
CAPN=$(awk '!/^--version/ && /--max-bytes 2048( |$)/{n++} END{print n+0}' "$CALLLOG")
check_eq "cap: the payload run passes --max-bytes 2048" "$CAPN" "1"
check_eq "cap: the --version probe carries no --max-bytes" \
  "$(awk '/^--version/ && /--max-bytes/{n++} END{print n+0}' "$CALLLOG")" "0"
check_eq "cap: fixture emits exactly 2048 bytes" "$(bash "$S_ATCAP" | wc -c | tr -d ' ')" "2048"
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_ATCAP" run_hook "$STDIN_JSON")
check_eq "cap: a payload of exactly 2048 bytes is relayed whole" \
  "$(printf '%s\n' "$OUT" | wc -c | tr -d ' ')" "2048"
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_OVER1" run_hook "$STDIN_JSON")
check_eq "cap: a 2049-byte payload yields the bare count first" "$(echo "$OUT" | head -1)" "$BARE"
if grep -qF "2049 bytes vs 2048 limit" <<<"$(sed -n 2p <<<"$OUT")"; then \
  ok "cap: ...and the over-cap notice names 2049 vs 2048"; \
  else bad "cap: over-cap notice at 2049 missing/wrong: [$(echo "$OUT" | sed -n 2p)]"; fi

# ---- 8b. zero-byte payload: transient, stays silent ---------------------------
# A protocol-clean helper that printed nothing is indistinguishable from a
# partial write under the documented two-file skew (F3) — same transient class.
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_ZERO" \
      run_hook "$STDIN_JSON")
check_eq "zero-byte payload stays silent (transient, no notice)" "$OUT" "$BARE"

# ---- 8c. ANTI-NOISE: expected absence never speaks ----------------------------
# The arm that proves silence was not traded for spam. A not-installed helper and
# a non-allowlisted repo are EXPECTED absence, not breakage.
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$TMP/no-such-helper" \
      run_hook "$STDIN_JSON")
check_eq "helper absent emits no notice (expected absence)" "$OUT" "$BARE"
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="/nonexistent-shared-tree" DHX_DIRTY_TREE_WHO="$S_WVER" \
      run_hook "$STDIN_JSON")
check_eq "non-allowlisted repo emits no notice even on a bad helper" "$OUT" "$BARE"

# ---- 9. clean tree stays silent even when allowlisted --------------------------
OUT=$(DHX_DIRTY_TREE_ALLOWLIST="$CLEAN_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" \
      run_hook "$(printf '{"cwd":"%s"}' "$CLEAN")")
check_eq "clean tree emits nothing" "$OUT" ""

# ---- 10. suppression env still silent -------------------------------------------
OUT=$(DHX_SKIP_DIRTY_CHECK=1 DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" \
      DHX_DIRTY_TREE_WHO="$S_GOOD" run_hook "$STDIN_JSON")
check_eq "DHX_SKIP_DIRTY_CHECK=1 emits nothing" "$OUT" ""

# ---- 11. wording guard over every captured output --------------------------------
ALL_OUT="$TMP/all-out.txt"
for stub in "$S_GOOD" "$S_MALF" "$S_EX3" "$S_WVER" "$S_BIG" "$S_VFAIL" "$S_ZERO" \
            "$TMP/no-such-helper"; do
  DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$stub" \
    run_hook "$STDIN_JSON" >> "$ALL_OUT"
done
if grep -Eiq 'abandoned|cleanup candidate|\bstale\b|safe to remove' "$ALL_OUT"; then \
  bad "banned action-suggestive vocabulary reached stdout"; \
  else ok "no banned action verb in any hook-owned output"; fi
if grep -Eq '[0-9]+ ?(s|m|h|d|min|mins|minutes|hours|days) ago' "$ALL_OUT"; then \
  bad "relative-age token reached stdout"; \
  else ok "no relative-age token in any hook-owned output"; fi

# ---- 12. OUTCOME LOG (2026-09-18): every allowlisted run is counted -------------
# The silent degrades stay silent to the session but not to the operator: one TSV
# line per allowlisted run, successes included (a rate needs its denominator).
LOGF="$TMP/who-outcomes.tsv"; : > "$LOGF"
last_outcome() { tail -1 "$LOGF" 2>/dev/null | cut -f3; }
logged() { # label, stub, want-outcome, [timeout], [want-budget want-pending]
  local n0; n0=$(wc -l < "$LOGF" 2>/dev/null || echo 0)
  DHX_DIRTY_TREE_LOG="$LOGF" DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$2" \
    DHX_DIRTY_TREE_WHO_TIMEOUT="${4:-8}" run_hook "$STDIN_JSON" >/dev/null
  check_eq "outcome log: $1 appends exactly one line" \
    "$(( $(wc -l < "$LOGF" 2>/dev/null || echo 0) - n0 ))" "1"
  check_eq "outcome log: $1 → $3" "$(last_outcome)" "$3"
  # Budget columns (2026-11-23): every row is eight columns wide, the six old ones in place.
  check_eq "outcome log: $1 row has 8 columns" "$(tail -1 "$LOGF" | awk -F'\t' '{print NF}')" "8"
  if [ -n "${5:-}" ]; then
    check_eq "outcome log: $1 → budget/pending" "$(tail -1 "$LOGF" | cut -f7,8)" "$5	$6"
  fi
}
logged "good payload" "$S_GOOD" ok "" unknown -
check_eq "outcome log: ok line carries toplevel, bytes and session id" \
  "$(tail -1 "$LOGF" | cut -f2,6)" "$REPO_TOP	probe-uuid-1234"
if [ "$(tail -1 "$LOGF" | cut -f5)" -gt 0 ]; then ok "outcome log: ok line records payload bytes"; \
  else bad "outcome log: ok line has no byte count: [$(tail -1 "$LOGF")]"; fi
if grep -Eq '^[0-9]+$' < <(tail -1 "$LOGF" | cut -f4); then ok "outcome log: elapsed ms is an integer"; \
  else bad "outcome log: elapsed ms malformed: [$(tail -1 "$LOGF")]"; fi
S_VHANG="$TMP/stub-version-hang.sh"
printf '#!/usr/bin/env bash\nsleep 60\n' > "$S_VHANG"; chmod +x "$S_VHANG"
logged "hung --version" "$S_VHANG" version-timeout 1 - -
logged "exit 3" "$S_EX3" canary "" unknown -
logged "oversize" "$S_BIG" over-cap "" unknown -
logged "zero-byte" "$S_ZERO" empty "" unknown -
logged "malformed" "$S_MALF" malformed "" unknown -
logged "wrong protocol" "$S_WVER" protocol-mismatch "" - -
logged "--version rc!=0" "$S_VFAIL" version-fail "" - -
logged "helper absent" "$TMP/no-such-helper" helper-absent "" - -
# The PAYLOAD run timing out (version answers, payload hangs) is the one a hot
# tree actually hits — distinct from a hung --version.
logged "payload timeout" "$S_HANG" timeout 1 unknown -
S_RC5="$TMP/stub-rc5.sh"
printf '#!/usr/bin/env bash\n[ "${1:-}" = "--version" ] && { echo "dhx-who protocol 1"; exit 0; }\nexit 5\n' > "$S_RC5"
chmod +x "$S_RC5"
logged "other nonzero exit" "$S_RC5" exit-5 "" unknown -
N=$(wc -l < "$LOGF")
DHX_DIRTY_TREE_LOG="$LOGF" DHX_DIRTY_TREE_ALLOWLIST="/nonexistent-shared-tree" \
  DHX_DIRTY_TREE_WHO="$S_GOOD" run_hook "$STDIN_JSON" >/dev/null
check_eq "outcome log: a non-allowlisted repo logs nothing" "$(wc -l < "$LOGF")" "$N"

# ---- 12b. BUDGET COLUMNS (2026-11-23): dhx-who's own budget report, per row ----------
# A run whose work budget expired exits 0 with a well-formed payload, so column 2 says ok;
# columns 7-8 carry what dhx-who reported on its DHX_WHO_STATS=1 stderr line. The stand-ins
# print that line on the PAYLOAD run only and only when the hook sets the variable (it is
# unset for the whole probe above), so a hook that stops setting it reads unknown here.
# Mutation controls, run 2026-11-23 through DHX_DIRTY_TREE_HOOK_UNDER_TEST on scratch copies
# (final set, after close-review rounds 1-3; red counts out of 217): `DHX_WHO_STATS=1` dropped 9;
# read_budget call replaced by `:` 34; exit-124 branch dropped so a killed run's stderr is read 2;
# duplicate-key guard 1; budget flag kept on a failed capture 1; inherited DHX_WHO_BUDGET_MS kept,
# capture-failure path 1, capture path 1; newline-terminated read replaced by grep 1; `none` under a
# passed budget 1; 1 MiB bound 1; NUL check 1; one-record rule 1; always-present counters 1;
# refresh value set 2; `ok` only with pending 0 1; budgeted field set 1; budget keys without
# budget 1. Null mutant 217/0. LC_ALL=C has no mutant: no installed locale here widens [A-Za-z].
mk_stats_stub() { # name, payload-mode (full|pending), stats-line ('' = none), [trailing stderr]
  local f="$TMP/stub-st-$1.sh"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'if [ "${1:-}" = "--version" ]; then echo "dhx-who protocol 1"; exit 0; fi\n'
    printf "printf '[shared-tree state] fixture-repo: 2 uncommitted (1 modified, 1 untracked). Snapshot 07-28 00:00Z\\\\n'\n"
    if [ "$2" = pending ]; then
      printf "printf '  M a.txt — attribution pending — the evidence scan did not finish inside the budget\\\\n'\n"
      printf "printf '  ?? b.txt — attribution pending — the evidence scan did not finish inside the budget\\\\n'\n"
    else
      printf "printf 'peer \"probe peer\" (CCS a) - LIVE, session busy\\\\n  M a.txt (mtime 07-28 00:00Z)\\\\n'\n"
    fi
    if [ -n "$3" ]; then printf '[ "${DHX_WHO_STATS:-}" = "1" ] && printf "%%s\\n" %q >&2\n' "$3"; fi
    if [ -n "${4:-}" ]; then printf 'printf "%%s\\n" %q >&2\n' "$4"; fi
    printf 'exit 0\n'
  } > "$f"
  chmod +x "$f"; echo "$f"
}
ST_HEAD="dhx-who stats: expanded=3 dir_gate_skips=0 cache_hits=2"
S_ST_OK=$(mk_stats_stub ok full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=none")
S_ST_PEND=$(mk_stats_stub pend pending "$ST_HEAD budget_ms=6000 elapsed_ms=4600 budget=expired:rg-scan pending=2 refresh=queued")
S_ST_EXP0=$(mk_stats_stub exp0 full "$ST_HEAD budget_ms=6000 elapsed_ms=4550 budget=expired:verification pending=0 refresh=not-queued")
S_ST_NOBUD=$(mk_stats_stub nobud full "$ST_HEAD")
S_ST_NONE=$(mk_stats_stub nostats full "")
S_ST_TAB=$(mk_stats_stub tab full "$(printf 'dhx-who stats: expanded=3\tbudget=ok pending=0')")
S_ST_NONINT=$(mk_stats_stub nonint full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=x refresh=none")
S_ST_NOPEND=$(mk_stats_stub nopend full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok refresh=none")
S_ST_DUP=$(mk_stats_stub dup full "dhx-who stats: budget=ok pending=0 budget=expired:rg-scan pending=2")
S_ST_DUPP=$(mk_stats_stub dupp full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=none pending=3")
# Records cut off mid-write: no final newline in the file, so not a record (grep would add one back).
mk_cut_stub() { # name, stats-text-without-newline
  local f="$TMP/stub-cut-$1.sh"
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = "--version" ]; then echo "dhx-who protocol 1"; exit 0; fi\nprintf "[shared-tree state] fixture-repo\\n"\n[ "${DHX_WHO_STATS:-}" = "1" ] && printf "%%s" %q >&2\nexit 0\n' "$2" > "$f"
  chmod +x "$f"; echo "$f"
}
S_CUT_TAIL=$(mk_cut_stub tail "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0")
S_CUT_HEAD=$(mk_cut_stub head "$ST_HEAD")
S_ST_HUGE="$TMP/stub-st-huge.sh"
printf '#!/usr/bin/env bash\nif [ "${1:-}" = "--version" ]; then echo "dhx-who protocol 1"; exit 0; fi\nprintf "[shared-tree state] fixture-repo\\n"\nhead -c 1100000 /dev/zero | tr "\\0" "w" >&2; echo >&2\n[ "${DHX_WHO_STATS:-}" = "1" ] && echo "%s budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=none" >&2\nexit 0\n' "$ST_HEAD" > "$S_ST_HUGE"; chmod +x "$S_ST_HUGE"
S_ST_NOISE=$(mk_stats_stub noise pending "$ST_HEAD budget_ms=6000 elapsed_ms=4600 budget=expired:store-walk pending=2 refresh=queued" "Exception ignored in: <function _cleanup at 0x7f>")
# Positive control on the stand-in itself: without the variable it prints no stats line,
# so the rows below can only carry an outcome if the HOOK set it.
check_eq "budget: stand-in is silent on stderr without DHX_WHO_STATS" \
  "$(bash "$S_ST_OK" --repo x 2>&1 >/dev/null)" ""
logged "budget fully attributed" "$S_ST_OK" ok "" ok 0
logged "budget expired, rows pending" "$S_ST_PEND" ok "" "expired:rg-scan" 2
logged "budget expired, nothing pending" "$S_ST_EXP0" ok "" "expired:verification" 0
# `none` needs the hook to have passed no budget: the same line under the default budget is a
# record cut short (close review round 2, 2026-11-23).
DHX_DIRTY_TREE_WHO_BUDGET_MS= logged "unbudgeted run" "$S_ST_NOBUD" ok "" none -
logged "budgeted run, line without budget fields" "$S_ST_NOBUD" ok "" unknown -
# With the hook's budget off, an inherited DHX_WHO_BUDGET_MS must not reach dhx-who either, or
# `none` could stand for a budgeted run (pre-round-3 self-check, 2026-11-23).
SPY3="$TMP/stub-spy3.sh"
cat > "$SPY3" <<EOF
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "dhx-who protocol 1"; exit 0; }
echo "\$* budget_env=\${DHX_WHO_BUDGET_MS:-unset}" >> "$TMP/spy3.log"
printf '[shared-tree state] fixture-repo\n'
EOF
chmod +x "$SPY3"; : > "$TMP/spy3.log"
DHX_WHO_BUDGET_MS=4000 DHX_DIRTY_TREE_WHO_BUDGET_MS= DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" \
  DHX_DIRTY_TREE_WHO="$SPY3" DHX_DIRTY_TREE_LOG= run_hook "$STDIN_JSON" >/dev/null
check_eq "budget: an inherited DHX_WHO_BUDGET_MS never reaches the payload run" \
  "$(grep -o 'budget_env=[^ ]*' "$TMP/spy3.log")" "budget_env=unset"
logged "no stats line" "$S_ST_NONE" ok "" unknown -
logged "stats line with a tab" "$S_ST_TAB" ok "" unknown -
logged "non-integer pending" "$S_ST_NONINT" ok "" unknown -
logged "budget without pending" "$S_ST_NOPEND" ok "" unknown -
# A record that names budget= or pending= twice contradicts itself (close review round 1, 2026-11-23).
logged "two budget/pending pairs" "$S_ST_DUP" ok "" unknown -
logged "pending named twice" "$S_ST_DUPP" ok "" unknown -
logged "record cut off after pending, no newline" "$S_CUT_TAIL" ok "" unknown -
logged "record cut off before the budget fields, no newline" "$S_CUT_HEAD" ok "" unknown -
logged "stderr over 1 MiB" "$S_ST_HUGE" ok "" unknown -
# bash `read` drops NUL silently, so `pending\0=0` would validate as `pending=0` (close review
# round 3): any NUL in the capture is unknown.
S_ST_NUL="$TMP/stub-st-nul.sh"
printf '#!/usr/bin/env bash\nif [ "${1:-}" = "--version" ]; then echo "dhx-who protocol 1"; exit 0; fi\nprintf "[shared-tree state] fixture-repo\\n"\n[ "${DHX_WHO_STATS:-}" = "1" ] && printf "%s budget_ms=6000 elapsed_ms=812 budget=ok pending\\000=0 refresh=none\\n" >&2\nexit 0\n' "$ST_HEAD" > "$S_ST_NUL"; chmod +x "$S_ST_NUL"
check_eq "budget: the NUL stand-in really writes a NUL" "$(DHX_WHO_STATS=1 bash "$S_ST_NUL" --repo x 2>&1 >/dev/null | tr -cd '\000' | wc -c | tr -d ' ')" "1"
logged "NUL inside the stats record" "$S_ST_NUL" ok "" unknown -
# The record is the producer's whole shape or unknown (pre-round-4 self-check, 2026-11-23):
S_ST_TWO=$(mk_stats_stub two full "$ST_HEAD budget_ms=6000 elapsed_ms=4600 budget=expired:rg-scan pending=2 refresh=queued" "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=none")
S_ST_NOREF=$(mk_stats_stub noref full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0")
S_ST_OKPEND=$(mk_stats_stub okpend full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=3 refresh=none")
S_ST_MSONLY=$(mk_stats_stub msonly full "$ST_HEAD budget_ms=6000")
S_ST_NOHEAD=$(mk_stats_stub nohead full "dhx-who stats: budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=none")
S_ST_BADREF=$(mk_stats_stub badref full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=maybe")
S_ST_EXTRA=$(mk_stats_stub extra pending "$ST_HEAD new_counter=7 budget_ms=6000 elapsed_ms=4600 budget=expired:ingest pending=02 refresh=queued")
logged "two stats records" "$S_ST_TWO" ok "" unknown -
logged "budgeted record without refresh" "$S_ST_NOREF" ok "" unknown -
logged "budget ok with rows pending" "$S_ST_OKPEND" ok "" unknown -
logged "budget_ms without budget" "$S_ST_MSONLY" ok "" unknown -
logged "record without the always-present counters" "$S_ST_NOHEAD" ok "" unknown -
logged "refresh value outside its set" "$S_ST_BADREF" ok "" unknown -
logged "an unknown extra counter is tolerated" "$S_ST_EXTRA" ok "" "expired:ingest" 2
# One case per rule that no other rule also catches, so each rule's own mutant reds:
S_ST_DUPOK=$(mk_stats_stub dupok full "$ST_HEAD budget_ms=6000 elapsed_ms=4600 budget=expired:rg-scan pending=0 refresh=none budget=ok")
S_CUT_FULL=$(mk_cut_stub full "$ST_HEAD budget_ms=6000 elapsed_ms=812 budget=ok pending=0 refresh=none")
S_ST_NOELAPSED=$(mk_stats_stub noelapsed full "$ST_HEAD budget_ms=6000 budget=ok pending=0 refresh=none")
logged "an expired record re-keyed budget=ok later" "$S_ST_DUPOK" ok "" unknown -
logged "a complete record missing only its final newline" "$S_CUT_FULL" ok "" unknown -
logged "budgeted record without elapsed_ms" "$S_ST_NOELAPSED" ok "" unknown -
DHX_DIRTY_TREE_WHO_BUDGET_MS= logged "budget_ms without budget, hook budget off" "$S_ST_MSONLY" ok "" unknown -
logged "stats line then trailing stderr" "$S_ST_NOISE" ok "" "expired:store-walk" 2
# The three rows the brief's criterion names differ in the recorded outcome, using only the row.
check_eq "budget: full / expired / timeout rows are told apart by column 7" \
  "$(awk -F'\t' '$3=="ok"&&$7=="ok"{a=1} $3=="ok"&&$7~/^expired:/{b=1} $3=="timeout"&&$7=="unknown"{c=1} END{print a+0 b+0 c+0}' "$LOGF")" "111"
# The variable reaches the payload run only — never the --version probe.
SPY="$TMP/stub-spy.sh"
cat > "$SPY" <<EOF
#!/usr/bin/env bash
echo "\$1 stats=\${DHX_WHO_STATS:-unset}" >> "$TMP/spy.log"
[ "\${1:-}" = "--version" ] && { echo "dhx-who protocol 1"; exit 0; }
printf '[shared-tree state] fixture-repo\n'
EOF
chmod +x "$SPY"; : > "$TMP/spy.log"
DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$SPY" DHX_DIRTY_TREE_LOG= run_hook "$STDIN_JSON" >/dev/null
check_eq "budget: DHX_WHO_STATS=1 reaches the payload run only" "$(cat "$TMP/spy.log")" "--version stats=unset
--repo stats=1"
# stdout is the helper's payload, byte for byte, with a stats line on stderr (saved files,
# so a trailing-newline difference cannot hide behind $( )).
DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_ST_PEND" DHX_DIRTY_TREE_LOG="$LOGF" \
  run_hook "$STDIN_JSON" > "$TMP/hook-out.bin"
DHX_WHO_STATS=1 bash "$S_ST_PEND" --repo x > "$TMP/want-out.bin" 2>/dev/null
if cmp -s "$TMP/hook-out.bin" "$TMP/want-out.bin"; then ok "budget: stdout is the payload byte for byte, stats line kept off it"; \
  else bad "budget: stdout differs from the payload: $(od -c "$TMP/hook-out.bin" | head -3)"; fi
# A stats capture that cannot be made never costs the payload, and never leaves an `ok` row
# that could hide an expired budget (operator ruling 2026-11-23, close review round 1): the
# second mktemp fails, so that one call runs with NO budget — no --budget-ms, and an inherited
# DHX_WHO_BUDGET_MS cleared — and the row reads ok / unknown, since no report was read (round 4).
MKBIN="$TMP/mkfail-bin"; mkdir -p "$MKBIN"; REAL_MKTEMP=$(command -v mktemp)
cat > "$MKBIN/mktemp" <<EOF
#!/usr/bin/env bash
n=\$(( \$(cat "$TMP/mk.count" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$TMP/mk.count"
[ "\$n" -ge 2 ] && exit 1
exec "$REAL_MKTEMP" "\$@"
EOF
chmod +x "$MKBIN/mktemp"; rm -f "$TMP/mk.count"
SPY2="$TMP/stub-spy2.sh"
cat > "$SPY2" <<EOF
#!/usr/bin/env bash
[ "\${1:-}" = "--version" ] && { echo "dhx-who protocol 1"; exit 0; }
echo "\$* budget_env=\${DHX_WHO_BUDGET_MS:-unset} stats=\${DHX_WHO_STATS:-unset}" >> "$TMP/spy2.log"
printf '[shared-tree state] fixture-repo\n'
EOF
chmod +x "$SPY2"; : > "$TMP/spy2.log"
OUT=$(PATH="$MKBIN:$PATH" DHX_WHO_BUDGET_MS=4000 DHX_DIRTY_TREE_LOG="$LOGF" DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" \
      DHX_DIRTY_TREE_WHO="$SPY2" run_hook "$STDIN_JSON"); RC=$?
check_eq "budget: failed stats capture — the mktemp stand-in was reached twice" "$(cat "$TMP/mk.count" 2>/dev/null)" "2"
check_eq "budget: failed stats capture — exit 0" "$RC" "0"
check_eq "budget: failed stats capture — payload still shown" "$(echo "$OUT" | head -1 | cut -c1-19)" "[shared-tree state]"
check_eq "budget: failed stats capture — the call carries no --budget-ms" \
  "$(awk '/--budget-ms/{n++} END{print n+0}' "$TMP/spy2.log")" "0"
check_eq "budget: failed stats capture — an inherited DHX_WHO_BUDGET_MS is cleared" \
  "$(grep -o 'budget_env=[^ ]*' "$TMP/spy2.log")" "budget_env=unset"
check_eq "budget: failed stats capture — row reads ok / unknown" "$(tail -1 "$LOGF" | cut -f3,7,8)" "ok	unknown	-"

# The log is not a voice: stdout is byte-identical with and without it.
for stub in "$S_GOOD" "$S_EX3" "$S_BIG" "$S_ZERO"; do
  A=$(DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$stub" run_hook "$STDIN_JSON")
  B=$(DHX_DIRTY_TREE_LOG="$LOGF" DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$stub" \
      run_hook "$STDIN_JSON")
  check_eq "outcome log leaves stdout byte-identical ($(basename "$stub"))" "$B" "$A"
done
# Fail-open: an unwritable log costs the line, never the output or the exit code.
OUT=$(DHX_DIRTY_TREE_LOG="/proc/no-such-dir/x.tsv" DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" \
      DHX_DIRTY_TREE_WHO="$S_GOOD" run_hook "$STDIN_JSON"); RC=$?
check_eq "unwritable log: exit 0" "$RC" "0"
check_eq "unwritable log: payload still emitted" "$(echo "$OUT" | head -1 | cut -c1-19)" "[shared-tree state]"
# Rotation past 1 MiB keeps the log bounded.
RLOG="$TMP/rot.tsv"; head -c 1100000 /dev/zero | tr '\0' x > "$RLOG"
DHX_DIRTY_TREE_LOG="$RLOG" DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" \
  run_hook "$STDIN_JSON" >/dev/null
check_eq "rotation: the full log moved to .1" "$(stat -c %s "$RLOG.1" 2>/dev/null)" "1100000"
check_eq "rotation: the fresh log holds just this run" "$(wc -l < "$RLOG" | tr -d ' ')" "1"

# Hermetic default. POSITIVE CONTROL first: with NO seam, a fake HOME whose
# default-allowlisted ~/repos/skills is the dirty repo logs helper-absent to the
# default path — so the negative below is not vacuous.
FH="$TMP/fakehome"; mkdir -p "$FH/repos" || { echo "FAIL fixture setup: could not create $FH/repos"; exit 1; }
git clone -q "$REPO" "$FH/repos/skills" 2>/dev/null
echo dirty > "$FH/repos/skills/c.txt"
DEF="$FH/.local/state/dhx/dirty-tree-who.tsv"
( unset XDG_STATE_HOME DHX_DIRTY_TREE_LOG DHX_DIRTY_TREE_WHO DHX_DIRTY_TREE_ALLOWLIST
  printf '{"cwd":"%s"}' "$FH/repos/skills" | HOME="$FH" bash "$HOOK" >/dev/null )
check_eq "hermetic control: no seam → default log written" "$(cut -f3 "$DEF" 2>/dev/null)" "helper-absent"
# NEGATIVE: a helper seam without DHX_DIRTY_TREE_LOG never touches the default log.
( unset XDG_STATE_HOME DHX_DIRTY_TREE_LOG DHX_DIRTY_TREE_ALLOWLIST
  printf '{"cwd":"%s"}' "$FH/repos/skills" | HOME="$FH" DHX_DIRTY_TREE_WHO="$S_GOOD" \
    bash "$HOOK" >/dev/null )
check_eq "hermetic: a WHO seam without the log seam writes no default log" "$(wc -l < "$DEF" | tr -d ' ')" "1"

# Work budget (skills DEC-2026-09-17 Amendment 7): the payload run passes
# --budget-ms, 6000 by default; an override passes its value; set-but-empty
# passes none. Negative control: deleting the hook's `SELF_ARGS+=(--budget-ms …)`
# line reds the first two checks (verified 2026-11-20).
: > "$CALLLOG"
DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" DHX_DIRTY_TREE_LOG= \
  run_hook "$STDIN_JSON" >/dev/null
BUD=$(awk '!/^--version/ && /--budget-ms 6000( |$)/{n++} END{print n+0}' "$CALLLOG")
check_eq "budget: the payload run passes --budget-ms 6000 by default" "$BUD" "1"
: > "$CALLLOG"
DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" DHX_DIRTY_TREE_LOG= \
  DHX_DIRTY_TREE_WHO_BUDGET_MS=2500 run_hook "$STDIN_JSON" >/dev/null
BUD=$(awk '!/^--version/ && /--budget-ms 2500( |$)/{n++} END{print n+0}' "$CALLLOG")
check_eq "budget: DHX_DIRTY_TREE_WHO_BUDGET_MS overrides the value" "$BUD" "1"
: > "$CALLLOG"
DHX_DIRTY_TREE_ALLOWLIST="$REPO_TOP" DHX_DIRTY_TREE_WHO="$S_GOOD" DHX_DIRTY_TREE_LOG= \
  DHX_DIRTY_TREE_WHO_BUDGET_MS= run_hook "$STDIN_JSON" >/dev/null
BUD=$(awk '/--budget-ms/{n++} END{print n+0}' "$CALLLOG")
check_eq "budget: set-but-empty passes no budget" "$BUD" "0"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
