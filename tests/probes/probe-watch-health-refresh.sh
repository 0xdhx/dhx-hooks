#!/bin/bash
# Probe: scripts/watch-health-refresh.sh is the single owner of the watch-health cache (2026-11-21,
# SessionStart latency brief, operator ruling F3 "Single owner, locked").
#
# Bug class: the dispatcher ran the watch-health computer bare (no timeout, no sample), and its shared
# atomic-write helper used one fixed temp name, so two session starts writing at once could publish an
# empty file; a hung computer held every session's first prompt; a failed write exited 0.
#
# Contract (each against a fake computer named by DHX_WATCH_HEALTH_COMPUTER, a fixture cache path and
# a 1 s DHX_WATCH_HEALTH_TIMEOUT):
#   1. success: a complete verdict is promoted with refresh "ok"; rc 0
#   2. stall past the timeout: the cache is the PREVIOUS complete verdict (its computed_at unchanged)
#      plus refresh "timeout"; valid non-empty JSON; rc non-zero
#   3. garbage output: previous verdict kept, refresh "error"; rc non-zero
#   4. a stall with no previous verdict: a record of schema_version 1 + refresh "timeout" only
#   5. lock held by another refresh: exits 0 at once, cache byte-identical
#   6. no computer installed: exits 0, writes nothing
#   7. stdout is empty in every case (SessionStart stdout reaches the model)
#   8. no candidate or next-file temp is left beside the cache
#   9. WIRING: the dispatcher runs it as `_dhx_child watch-health`, and the bare computer line is gone
#
# Run: bash tests/probes/probe-watch-health-refresh.sh
# SAFE_FOR_LIVE: yes   (mktemp fixture cache and fake computers only; never touches the live cache)
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
W="${DHX_PROBE_HOOK:-$REPO/scripts/watch-health-refresh.sh}"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"

PASS=0; FAIL=0
check() {
  local name="$1" got="$2"
  if [[ "$got" == "1" ]]; then echo "OK   $name"; PASS=$((PASS+1));
  else echo "FAIL $name"; FAIL=$((FAIL+1)); fi
}
check_if() {  # <name> <command…>: the command runs in this shell; its status is the verdict
  local name="$1"; shift
  if "$@"; then check "$name" 1; else check "$name" 0; fi
}
jqok() { jq -e "$1" "$2" >/dev/null 2>&1; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "${T:?}"' EXIT
C="$T/cache/dhx-watch-health.json"
mkdir -p "$T/cache" || { echo "FAIL fixture setup: mkdir $T/cache"; exit 1; }

# Fake computers: each honours `--out <path>` the way the real one does.
cat > "$T/good.cjs" <<'EOF'
const fs = require('fs'); const i = process.argv.indexOf('--out');
fs.writeFileSync(process.argv[i + 1], JSON.stringify({ schema_version: 1, computed_at: new Date().toISOString(), timer_stale: false, failing_items: [] }));
EOF
cat > "$T/stall.cjs" <<'EOF'
setTimeout(() => {}, 30000);
EOF
cat > "$T/garbage.cjs" <<'EOF'
const fs = require('fs'); const i = process.argv.indexOf('--out'); fs.writeFileSync(process.argv[i + 1], 'not json');
EOF

run() {  # <computer> → sets RC and OUT
  OUT=$(DHX_WATCH_HEALTH_CACHE="$C" DHX_WATCH_HEALTH_COMPUTER="$1" DHX_WATCH_HEALTH_TIMEOUT=1 bash "$W" 2>/dev/null); RC=$?
}
PREV='{"schema_version":1,"computed_at":"2026-11-21T00:00:00.000Z","timer_stale":false,"failing_items":[]}'
SILENT=1

# 1. success
rm -f "$C"; run "$T/good.cjs"; [[ -z "$OUT" ]] || SILENT=0
check_if "1. success: rc 0" [ "$RC" = 0 ]
check_if "1. success: verdict promoted with refresh ok" jqok '.schema_version == 1 and .refresh == "ok" and (.refresh_at | type) == "string" and (.computed_at | type) == "string"' "$C"

# 2. stall past the timeout, previous verdict present
printf '%s' "$PREV" > "$C"
s=$SECONDS; run "$T/stall.cjs"; el=$((SECONDS - s)); [[ -z "$OUT" ]] || SILENT=0
check_if "2. stall: rc non-zero (rc=$RC)" [ "$RC" != 0 ]
check_if "2. stall: bounded by the timeout (${el}s, want < 5)" [ "$el" -lt 5 ]
check_if "2. stall: previous verdict kept, its computed_at unchanged, refresh timeout" \
  jqok '.computed_at == "2026-11-21T00:00:00.000Z" and .refresh == "timeout" and .failing_items == []' "$C"
check_if "2. stall: cache is non-empty valid JSON" jqok 'type == "object"' "$C"

# 3. garbage output
printf '%s' "$PREV" > "$C"; run "$T/garbage.cjs"; [[ -z "$OUT" ]] || SILENT=0
garbage_ok() { [ "$RC" != 0 ] && jqok '.computed_at == "2026-11-21T00:00:00.000Z" and .refresh == "error"' "$C"; }
check_if "3. garbage: rc non-zero, previous kept, refresh error" garbage_ok

# 4. stall with no previous verdict
rm -f "$C"; run "$T/stall.cjs"; [[ -z "$OUT" ]] || SILENT=0
check_if "4. no previous verdict: record is schema_version 1 + refresh timeout only" \
  jqok '.schema_version == 1 and .refresh == "timeout" and (has("computed_at") | not)' "$C"

# 5. lock held by another refresh
printf '%s' "$PREV" > "$C"; before=$(sha256sum "$C")
flock "$C.lock" sleep 4 & HOLDER=$!
sleep 0.5
s=$SECONDS; run "$T/good.cjs"; el=$((SECONDS - s)); [[ -z "$OUT" ]] || SILENT=0
kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
lock_ok() { [ "$RC" = 0 ] && [ "$el" -lt 2 ] && [ "$(sha256sum "$C")" = "$before" ]; }
check_if "5. lock held: rc 0 at once (${el}s), cache byte-identical" lock_ok

# 6. no computer
rm -f "$C"; run "$T/absent.cjs"; [[ -z "$OUT" ]] || SILENT=0
absent_ok() { [ "$RC" = 0 ] && [ ! -e "$C" ]; }
check_if "6. no computer: rc 0, nothing written" absent_ok

# 7. silent
check "7. stdout empty in every case" "$SILENT"

# 7b. mode
printf '%s' "$PREV" > "$C"; chmod 644 "$C"; run "$T/good.cjs"
check_if "7b. promoted cache keeps mode 644" [ "$(stat -c %a "$C")" = 644 ]

# 8. no temps left
LEFT=$(find "$T/cache" -name 'dhx-watch-health.json.cand.*' -o -name 'dhx-watch-health.json.next.*' | wc -l)
check_if "8. no candidate or next-file temps left ($LEFT)" [ "$LEFT" = 0 ]

# 10. records_elsewhere (2026-12-17, cross-repo services-split item 5) passes through unchanged: the status line and
# the digest key their "records live on the box" notice on it, so a refresh that dropped it would show a frozen
# copy's verdict as current. Promoted on success; kept with the previous verdict on a failed refresh.
cat > "$T/away.cjs" <<'EOF'
const fs = require('fs'); const i = process.argv.indexOf('--out');
fs.writeFileSync(process.argv[i + 1], JSON.stringify({ schema_version: 1, computed_at: new Date().toISOString(), timer_stale: true, failing_items: [],
  records_elsewhere: { reason: 'not-owner', owner: 'dhx-x870e', alias: 'x870e', host: 'h', text: 'records live on dhx-x870e' } }));
EOF
AWAY='.records_elsewhere == {reason: "not-owner", owner: "dhx-x870e", alias: "x870e", host: "h", text: "records live on dhx-x870e"}'
# Its own cache file: case 5's lock holder (`sleep 4`) can outlive the kill and still hold "$C.lock".
C10="$T/cache/away.json"
run10() { DHX_WATCH_HEALTH_CACHE="$C10" DHX_WATCH_HEALTH_COMPUTER="$1" DHX_WATCH_HEALTH_TIMEOUT=1 bash "$W" >/dev/null 2>&1; }
run10 "$T/away.cjs"
check_if "10. records_elsewhere promoted unchanged with refresh ok" jqok "$AWAY and .refresh == \"ok\"" "$C10"
run10 "$T/garbage.cjs"
check_if "10. records_elsewhere kept with the previous verdict on a failed refresh" jqok "$AWAY and .refresh == \"error\"" "$C10"

# 9. wiring
check_if "9. dispatcher runs it as _dhx_child watch-health" \
  grep -qE '^\[ -e ~/\.claude/dhx-tools/dhx-watch-health\.cjs \] && _dhx_child watch-health bash "\$_DHX_ROOT/scripts/watch-health-refresh\.sh" < /dev/null \|\| true$' "$DISPATCHER"
bare_gone() { [ "$(awk '!/^[[:space:]]*#/ && index($0, "node ~/.claude/dhx-tools/dhx-watch-health.cjs") {n++} END {print n+0}' "$DISPATCHER")" = 0 ]; }
check_if "9. the bare computer line is gone" bare_gone

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
