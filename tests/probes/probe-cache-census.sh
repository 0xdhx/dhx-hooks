#!/bin/bash
# Probe: scripts/cache-census.py — the hourly count of ~/.cache/dhx, its bound and the delegate-run prune
# hand-off (2026-11-21, SessionStart latency rulings F5 "Prune after run closeout" and F6 "Ceiling plus
# growth budget").
#
# Contract, on a mktemp cache root and state dir (DHX_CACHE_CENSUS_ROOT / _STATE, DHX_QUICK_RUN):
#   1. the total equals `find <root> | wc -l`, a symbolic link counting once and never followed
#   2. with no baseline or limits, check is healthy (rc 0, silent) and records history
#   3. baseline --write records once and refuses to overwrite
#   4. a new top-level directory is reported by name; the alert text is identical across two runs whose
#      counts differ (one breach, one alert key); accept takes it into the baseline and clears it
#   5. set-limits needs a source; over the ceiling is a breach
#   6. growth counts only growth: a baseline unit that shrinks or is removed earns no credit, a new run
#      directory counts in full; over the budget is a breach
#   7. an unreadable directory makes the verdict unknown (rc 3, no stdout), never healthy
#   8. a missing cache root is healthy at zero
#   9. the prune tool runs first and its summary line lands in prune.log; "none" records absent
#  10. a top-level name a known producer mints per run (gsd-install-<ts>.symlink-guard) is not "new"
#  11. a live delegate run (no run-closed.json, touched under 3 days ago) is out of growth but in the
#      total; the same run counts in full once closed (6 covers an open run idle for days, which counts)
#
# Run: bash tests/probes/probe-cache-census.sh
# SAFE_FOR_LIVE: yes   (mktemp root and state only; never reads the live cache or state)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CC="${DHX_PROBE_HOOK:-$REPO/scripts/cache-census.py}"
PASS=0; FAIL=0
check() { if [[ "$2" == 1 ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi; }
check_if() { local n="$1"; shift; if "$@"; then check "$n" 1; else check "$n" 0; fi; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
trap 'chmod -R u+rwx "${T:?}" 2>/dev/null; rm -rf "${T:?}"' EXIT
R="$T/cache"; S="$T/state"
mkdir -p "$R/store/a" "$R/quick-delegate/run1" "$R/quick-delegate/run2" "$R/other" "$T/outside/deep"
for i in 1 2 3; do echo x > "$R/store/a/f$i"; done
for i in $(seq 1 12); do echo x > "$R/quick-delegate/run2/f$i"; done
echo x > "$R/quick-delegate/runs.jsonl"; echo x > "$R/top.jsonl"; touch "$T/outside/deep/x"
ln -s "$T/outside" "$R/link-out"
cat > "$T/quick-run" <<'EOF'
#!/bin/bash
echo "OPEN run1 idle_days=3 entries=1"; echo "QUICK_RUN_PRUNE pruned=0 kept=0 open=1 entries_freed=0"
EOF
chmod +x "$T/quick-run"

cc() { DHX_CACHE_CENSUS_ROOT="$R" DHX_CACHE_CENSUS_STATE="$S" DHX_QUICK_RUN="${QR:-none}" python3 -I "$CC" "$@"; }
total() { jq -r .total "$S/latest.json"; }

# 1. count matches find, link not followed
QR=none cc check > "$T/o"; rc=$?
check_if "1. total $(total) equals find $(find "$R" | wc -l)" [ "$(total)" = "$(find "$R" | wc -l)" ]
# 2. healthy without baseline
check_if "2. no baseline: rc 0 ($rc), silent, history line" [ "$rc" = 0 -a ! -s "$T/o" -a "$(wc -l < "$S/history.jsonl")" = 1 ]
# 3. baseline once
cc baseline --write >/dev/null; rc1=$?; cc baseline --write >/dev/null; rc2=$?
check_if "3. baseline recorded (rc $rc1), second write refused (rc $rc2)" [ "$rc1" = 0 -a "$rc2" = 2 -a -f "$S/baseline.json" ]
# 4. new top-level dir: reported, stable text, accept clears
mkdir -p "$R/newstore"; echo x > "$R/newstore/1"
cc check > "$T/o1"; echo x > "$R/newstore/2"; cc check > "$T/o2"
check_if "4. new directory named in the alert" grep -q 'new top-level cache directories since the baseline: newstore' "$T/o1"
check_if "4. alert text identical across runs with different counts" cmp -s "$T/o1" "$T/o2"
cc accept newstore >/dev/null; cc check > "$T/o3"
check_if "4. accepted: healthy again" [ ! -s "$T/o3" ]
# 10. known producer's per-run top-level directory (not "new", but its entry is growth: 6 counts it)
mkdir -p "$R/gsd-install-20261123T040720Z.symlink-guard"; cc check > "$T/o10"
check_if "10. gsd-install-*.symlink-guard is not reported as new" [ ! -s "$T/o10" ]
# 5. limits
cc set-limits --ceiling 5 --growth 1000 --source '' >/dev/null 2>&1; rc=$?
check_if "5. set-limits without a source refused (rc $rc)" [ "$rc" = 64 -a ! -f "$S/limits.json" ]
cc set-limits --ceiling 5 --growth 1000 --source 'probe' >/dev/null; cc check > "$T/o5"
check_if "5. over the ceiling is a breach" grep -q 'over its entry ceiling (5,' "$T/o5"
# 6. growth without credit: run2 shrinks by 10, other removed, store grows by 4, new run3 has 3 entries
cc set-limits --ceiling 100000 --growth 6 --source 'probe' >/dev/null
rm -f "$R/quick-delegate/run2/f"{1..10}; rmdir "$R/other"
for i in 4 5 6 7; do echo x > "$R/store/a/f$i"; done
mkdir -p "$R/quick-delegate/run3"; echo x > "$R/quick-delegate/run3/a"; echo x > "$R/quick-delegate/run3/b"
touch -h -d '5 days ago' "$R/quick-delegate/run3"/* "$R/quick-delegate/run3"   # open, idle: left behind
cc check > "$T/o6"
check_if "6. growth = 4 + 3 + 1 (10's directory) = 8, no credit for the shrink or removal ($(jq -r .growth "$S/latest.json"))" [ "$(jq -r .growth "$S/latest.json")" = 8 ]
check_if "6. over the budget is a breach" grep -q 'grew past its budget (6 entries' "$T/o6"
# 11. live run: out of growth, in the total; closed, it counts in full (dir + 20 files + record = 22)
mkdir -p "$R/quick-delegate/run4"; for i in $(seq 1 20); do echo x > "$R/quick-delegate/run4/f$i"; done
cc check >/dev/null
check_if "11. live run out of growth ($(jq -r .growth "$S/latest.json") = 8)" [ "$(jq -r .growth "$S/latest.json")" = 8 ]
check_if "11. live run in the total and named live" [ "$(total)" = "$(find "$R" | wc -l)" -a "$(jq -r '.live_runs["quick-delegate/run4"]' "$S/latest.json")" = 21 ]
echo '{"schema":1}' > "$R/quick-delegate/run4/run-closed.json"; cc check >/dev/null
check_if "11. closed run counts in full ($(jq -r .growth "$S/latest.json") = 30)" [ "$(jq -r .growth "$S/latest.json")" = 30 ]
# 7. unreadable directory → unknown
mkdir -p "$R/store/locked"; echo x > "$R/store/locked/f"; chmod 000 "$R/store/locked"
cc check > "$T/o7" 2>/dev/null; rc=$?
chmod 755 "$R/store/locked"
check_if "7. unreadable directory: rc 3 ($rc), no stdout, verdict unknown" [ "$rc" = 3 -a ! -s "$T/o7" -a "$(jq -r .verdict "$S/latest.json")" = unknown ]
# 8. missing root
DHX_CACHE_CENSUS_ROOT="$T/nope" DHX_CACHE_CENSUS_STATE="$T/s2" DHX_QUICK_RUN=none python3 -I "$CC" check > "$T/o8"; rc=$?
check_if "8. missing root: rc 0 ($rc), silent, total 0" [ "$rc" = 0 -a ! -s "$T/o8" -a "$(jq -r .total "$T/s2/latest.json")" = 0 ]
# 9. prune hand-off
QR="$T/quick-run" cc check >/dev/null
check_if "9. prune summary recorded" grep -q ' ok QUICK_RUN_PRUNE pruned=0 kept=0 open=1' "$S/prune.log"
check_if "9. no tool recorded as absent" grep -q ' absent ' "$S/prune.log"

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
