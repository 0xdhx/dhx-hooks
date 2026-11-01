#!/usr/bin/env bash
# probe-agent-leak-cache-gc.sh
#
# Regression probe for scripts/agent-leak-cache-gc.sh (the agent-leak cache janitor, run as a
# SessionStart dispatcher child) and the .abandoned restore in dhx/dhx-agent-leak-relay.sh.
#
# Invariants (decisions.md 2026-10-28 janitor row):
#   - a session is live when a guarded pid-file names it (sessionId + procStart == /proc stat
#     field 22) or when its transcripts or its own agent-leak files moved within 7 days; an id no
#     transcript names gets 30 days; an unreadable pid-file dir or projects root touches nothing;
#   - nothing of a live or unknown session is touched, except a relay lock dir over 1 hour old;
#   - a gone session's record pairs go as one group (claimed sidecar included), its .confirmed,
#     .undelivered, temp files and orphaned .attempts go, and each pending .txt becomes
#     .abandoned with its .attempts kept, both removed 7 days after the rename (ctime);
#   - a verdict whose relay lock is held is left alone; unparsed names are left alone;
#   - the full sweep runs at most once per 6 h, under a non-waiting flock, stamps only a complete
#     sweep, records a failure (deadline) instead, and a dry run writes nothing;
#   - the relay renames its own session's .abandoned back to .txt and delivers it;
#   - the dispatcher runs the janitor through _dhx_child under timeout; a run prints nothing.
#
# Run: bash tests/probes/probe-agent-leak-cache-gc.sh

# SAFE_FOR_LIVE: yes   (HOME, the cache, the config roots and the /proc fixture are all mktemp)
# HERMETIC_TIER: yes   (~2 s wall, measured 2026-10-28)
# LIVE_RUNTIME: no
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
GC="$REPO/scripts/agent-leak-cache-gc.sh"
RELAY="$REPO/dhx/dhx-agent-leak-relay.sh"
DISPATCH="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"

ROOT=""
cleanup() { [[ -n "${ROOT:-}" ]] && { chmod -R u+rwx "$ROOT" 2>/dev/null; rm -rf "$ROOT"; }; }
trap cleanup EXIT
ROOT=$(mktemp -d)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }

PASS=0; FAIL=0
check() { if [[ "$2" == pass ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi; }
there() { [[ -e "$1" ]]; }

NOW=$(date +%s)
D=86400
ago() { echo "@$(( NOW - $1 ))"; }   # touch -d stamp N seconds ago: an epoch, never local wall time (a local stamp is ambiguous in the repeated DST hour; red 2026-11-01 01:xx CST)

# One scenario = one HOME, one cache, one config root, one /proc fixture.
setup() {
  S="$ROOT/$1"; mkdir -p "$S"
  export HOME="$S/home"
  CACHE="$HOME/.cache/dhx"; mkdir -p "$CACHE"
  CFG="$S/cfg"; mkdir -p "$CFG/sessions" "$CFG/projects/-repo"
  PROCD="$S/proc"; mkdir -p "$PROCD"
  export DHX_AGENT_LEAK_MAILBOX_DIR="$CACHE" DHX_HOOKS_CACHE_DIR="$HOME/.cache/dhx/hooks"
  export DHX_AGENT_LEAK_GC_CONFIG_ROOTS="$CFG" DHX_AGENT_LEAK_GC_PROC="$PROCD"
  unset DHX_AGENT_LEAK_GC_NOW
  # A generous budget: the commit tier runs under peer load (load 20+ measured), and only [2d]
  # tests the deadline itself, by setting it to 0. The production default stays 2 s.
  export DHX_AGENT_LEAK_GC_DEADLINE_MS=60000
}
gc() { [[ -f "$GC" ]] || { echo "(janitor absent: $GC)" >&2; return 127; }; bash "$GC" "$@" 2>/dev/null; }
uuid() { printf '%08x-0000-4000-8000-%012x' "$1" "$1"; }
transcript() { local f="$CFG/projects/-repo/$1.jsonl"; echo '{}' > "$f"; touch -d "$(ago "$2")" "$f"; }
owner() {   # <sid> <pid> <procStart-in-file> <procStart-in-/proc>
  printf '{"pid":%s,"sessionId":"%s","procStart":"%s","kind":"interactive"}\n' "$2" "$1" "$3" > "$CFG/sessions/$2.json"
  mkdir -p "$PROCD/$2"
  # fields 1-21 then starttime (22): comm carries a space, as real ones can
  printf '%s (2.1.312 x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 %s 0 0\n' "$2" "$4" > "$PROCD/$2/stat"
}
rec() {     # <sid> <ns> <age> [v1|v2|claimed|malformed|tmp]
  local b="$CACHE/agent-leak-$1-$2"
  echo "" > "$b.pre"
  case "${4:-v2}" in
    v1) echo '{"schema_version":1,"cwd":"/repo","isolation":"worktree","dispatched_at":"x"}' > "$b.meta.json" ;;
    v2) echo '{"schema_version":2,"cwd":"/repo","isolation":"worktree","dispatched_at":"x","tool_use_id":"t"}' > "$b.meta.json" ;;
    claimed) echo '{"schema_version":2}' > "$b.meta.json.claimed.4242" ;;
    malformed) echo '{not json' > "$b.meta.json" ;;
    tmp) echo '{' > "$b.meta.json.tmp" ;;
  esac
  touch -d "$(ago "$3")" "$b".*
}
ver() {     # <sid> <sha16> <state> <age> [attempts]
  local b="$CACHE/agent-leak-verdict-$1-$2"
  echo "⚠ verdict text $2" > "$b.$3"
  [[ -n "${5:-}" ]] && printf 'aid\t/t\t0\n' > "$b.attempts"
  touch -d "$(ago "$4")" "$b.$3"; [[ -e "$b.attempts" ]] && touch -d "$(ago "$4")" "$b.attempts"
  return 0
}
lockdir() { mkdir -p "$CACHE/agent-leak-verdict-$1-$2.lock"; touch -d "$(ago "$3")" "$CACHE/agent-leak-verdict-$1-$2.lock"; }

# =============================================================================================
# [1] the main sweep: every class, each session kind
# =============================================================================================
setup main
A=$(uuid 1)   # live by owner, everything old
B=$(uuid 2)   # pid-file names it, but the pid was reused (procStart mismatch), old → gone
C=$(uuid 3)   # no owner, transcript 2 d old → live by activity
G=$(uuid 4)   # no owner, transcript 10 d old, every file 10 d old → gone
F=$(uuid 5)   # transcript 10 d old, one cache record 2 d old → live by activity
H=$(uuid 6)   # gone, but one verdict's relay lock is held (fresh)
P=probe-77              # no transcript, files 10 d old → kept (30-day floor)
Q=0123456789abcdef      # no transcript (cwd-hash id), files 40 d old → gone
owner "$A" 1111 500 500
owner "$B" 2222 600 999
transcript "$A" $((30*D)); transcript "$B" $((10*D)); transcript "$C" $((2*D))
transcript "$G" $((10*D)); transcript "$F" $((10*D)); transcript "$H" $((10*D))
for s in "$A" "$C" "$F"; do rec "$s" 1000000001 $((10*D)) v1; ver "$s" aaaaaaaaaaaaaaaa txt $((10*D)) att; ver "$s" bbbbbbbbbbbbbbbb confirmed $((10*D)) att; done
rec "$F" 1000000002 $((2*D)) v2
rec "$B" 1000000001 $((10*D)) v1
rec "$G" 1000000001 $((10*D)) v1
rec "$G" 1000000002 $((10*D)) v2
rec "$G" 1000000003 $((10*D)) claimed
rec "$G" 1000000004 $((10*D)) malformed
rec "$G" 1000000005 $((10*D)) tmp
echo "" > "$CACHE/agent-leak-$G-1000000006.pre"; touch -d "$(ago $((10*D)))" "$CACHE/agent-leak-$G-1000000006.pre"   # orphan .pre
ver "$G" 1111111111111111 txt $((10*D)) att
ver "$G" 2222222222222222 confirmed $((10*D)) att
ver "$G" 3333333333333333 undelivered $((10*D))
echo x > "$CACHE/agent-leak-verdict-$G-4444444444444444.tmp.123"; touch -d "$(ago $((10*D)))" "$CACHE/agent-leak-verdict-$G-4444444444444444.tmp.123"
ver "$H" 5555555555555555 txt $((10*D)) att; lockdir "$H" 5555555555555555 60
ver "$H" 6666666666666666 txt $((10*D))
lockdir "$A" cccccccccccccccc $((2*3600))          # stale lock in a LIVE session → reclaimed
lockdir "$A" dddddddddddddddd 300                  # 5-minute lock → kept
rec "$P" 1000000001 $((10*D)) v2
rec "$Q" 1000000001 $((40*D)) v2
echo x > "$CACHE/agent-leak-unparseable"; touch -d "$(ago $((90*D)))" "$CACHE/agent-leak-unparseable"

OUT=$(gc); RC=$?
[[ $RC -eq 0 && -z "$OUT" ]] && check "[1a] a sweep exits 0 and prints nothing" pass || check "[1a] rc=$RC stdout=${OUT:0:60}" fail

k=1; for s in "$A" "$C" "$F"; do
  there "$CACHE/agent-leak-$s-1000000001.meta.json" && there "$CACHE/agent-leak-verdict-$s-aaaaaaaaaaaaaaaa.txt" \
    && there "$CACHE/agent-leak-verdict-$s-bbbbbbbbbbbbbbbb.confirmed" && there "$CACHE/agent-leak-verdict-$s-bbbbbbbbbbbbbbbb.attempts" \
    && check "[1b.$k] live session ($s): v1 record, pending .txt, .confirmed and .attempts all kept" pass \
    || check "[1b.$k] live session ($s) lost a file" fail
  k=$((k+1))
done
there "$CACHE/agent-leak-$F-1000000002.meta.json" && check "[1c] a session live only by a fresh cache record keeps it" pass || check "[1c] fresh record removed" fail
! there "$CACHE/agent-leak-$B-1000000001.meta.json" && ! there "$CACHE/agent-leak-$B-1000000001.pre" \
  && check "[1d] a pid-file whose pid was reused (procStart mismatch) is no owner: gone" pass || check "[1d] reused pid kept the session live" fail
none=1; for ns in 1000000001 1000000002 1000000003 1000000004 1000000005 1000000006; do
  for f in "$CACHE/agent-leak-$G-$ns".*; do [[ -e "$f" ]] && none=0; done
done
(( none )) && check "[1e] gone session: v1, v2, claimed (with its .pre), malformed, temp and orphan records all removed" pass || check "[1e] gone session records remain: $(ls "$CACHE" | grep -c "agent-leak-$G-")" fail
there "$CACHE/agent-leak-verdict-$G-1111111111111111.abandoned" && ! there "$CACHE/agent-leak-verdict-$G-1111111111111111.txt" \
  && there "$CACHE/agent-leak-verdict-$G-1111111111111111.attempts" \
  && check "[1f] gone session: pending .txt retired to .abandoned, its .attempts kept beside it" pass || check "[1f] pending .txt not retired" fail
! there "$CACHE/agent-leak-verdict-$G-2222222222222222.confirmed" && ! there "$CACHE/agent-leak-verdict-$G-2222222222222222.attempts" \
  && ! there "$CACHE/agent-leak-verdict-$G-3333333333333333.undelivered" && ! there "$CACHE/agent-leak-verdict-$G-4444444444444444.tmp.123" \
  && check "[1g] gone session: .confirmed, its .attempts, .undelivered and a crashed .tmp removed" pass || check "[1g] gone session terminal files remain" fail
there "$CACHE/agent-leak-verdict-$H-5555555555555555.txt" && there "$CACHE/agent-leak-verdict-$H-5555555555555555.lock" \
  && there "$CACHE/agent-leak-verdict-$H-6666666666666666.abandoned" \
  && check "[1h] a verdict whose relay lock is held is left alone; its unlocked sibling is retired" pass || check "[1h] expected held-lock .txt + lock kept and its sibling .abandoned (txt=$(there "$CACHE/agent-leak-verdict-$H-5555555555555555.txt" && echo y || echo n) sibling-abandoned=$(there "$CACHE/agent-leak-verdict-$H-6666666666666666.abandoned" && echo y || echo n))" fail
! there "$CACHE/agent-leak-verdict-$A-cccccccccccccccc.lock" && there "$CACHE/agent-leak-verdict-$A-dddddddddddddddd.lock" \
  && check "[1i] a 2-hour lock is reclaimed even in a live session; a 5-minute lock is kept" pass || check "[1i] expected 2-hour lock gone, 5-minute lock kept (2h=$(there "$CACHE/agent-leak-verdict-$A-cccccccccccccccc.lock" && echo present || echo gone))" fail
there "$CACHE/agent-leak-$P-1000000001.meta.json" && ! there "$CACHE/agent-leak-$Q-1000000001.meta.json" \
  && check "[1j] an id no transcript names: kept at 10 d, removed at 40 d (30-day floor)" pass || check "[1j] expected 10-day unnamed id kept, 40-day removed (40d=$(there "$CACHE/agent-leak-$Q-1000000001.meta.json" && echo present || echo gone))" fail
there "$CACHE/agent-leak-unparseable" && check "[1k] a name the janitor cannot parse is left alone" pass || check "[1k] unparsed file removed" fail

# =============================================================================================
# [2] memo, retry, dry run, flock
# =============================================================================================
G2=$(uuid 7); transcript "$G2" $((10*D)); rec "$G2" 1000000001 $((10*D)) v2
gc >/dev/null
there "$CACHE/agent-leak-$G2-1000000001.meta.json" && check "[2a] a second run inside 6 h does not sweep" pass || check "[2a] memo ignored" fail
printf '%s\n' $(( NOW - 7*3600 )) > "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete"
OUT=$(gc --dry-run)
there "$CACHE/agent-leak-$G2-1000000001.meta.json" && grep -q "gone" <<<"$OUT" && grep -q "$G2" <<<"$OUT" \
  && [[ $(cat "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete" 2>/dev/null) == $(( NOW - 7*3600 )) ]] \
  && check "[2b] --dry-run reports the gone session, removes nothing, writes no stamp" pass || check "[2b] dry run wrote or did not report" fail
mkdir -p "$DHX_HOOKS_CACHE_DIR/agent-leak-gc"
# The holder marks the lock as held, and the run starts only after that mark (bounded wait, scaled):
# a fixed 0.3 s head start assumed the holder was in by then, which a loaded host need not honour
# (reports/2026-10-31-validated-activation/ac2-cells.md, Adjacent). The hold scales too, so a run
# slowed by load still meets the lock rather than a released one.
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh"
_HOLD15=$(probe_scaled_dec 1.5); _HELD_N250=$(probe_scaled 250)
( exec 8>>"$DHX_HOOKS_CACHE_DIR/agent-leak-gc/sweep.lock"; flock 8; : > "$ROOT/2c.held"; sleep "$_HOLD15" ) & HOLDER=$!
for _i in $(seq 1 "$_HELD_N250"); do [[ -e "$ROOT/2c.held" ]] && break; sleep 0.02; done
[[ -e "$ROOT/2c.held" ]] || check "[2c] fixture: the lock holder never took the lock" fail
gc >/dev/null
there "$CACHE/agent-leak-$G2-1000000001.meta.json" && check "[2c] a run while another holds the sweep lock skips without waiting" pass || check "[2c] swept under a held lock" fail
wait "$HOLDER" 2>/dev/null
DHX_AGENT_LEAK_GC_DEADLINE_MS=0 gc >/dev/null
there "$CACHE/agent-leak-$G2-1000000001.meta.json" && [[ -s "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-failure" ]] \
  && [[ $(cat "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete" 2>/dev/null) == $(( NOW - 7*3600 )) ]] \
  && check "[2d] a sweep out of time records a failure and never stamps completion" pass || check "[2d] deadline not honoured" fail
gc >/dev/null
there "$CACHE/agent-leak-$G2-1000000001.meta.json" && check "[2e] within 1 h of a recorded failure the sweep is not retried" pass || check "[2e] retried too soon" fail
printf '%s deadline\n' $(( NOW - 2*3600 )) > "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-failure"
gc >/dev/null
STAMP=$(cat "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete" 2>/dev/null)
! there "$CACHE/agent-leak-$G2-1000000001.meta.json" && [[ "$STAMP" =~ ^[0-9]+$ ]] && (( STAMP >= NOW )) \
  && ! there "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-failure" \
  && check "[2f] a due sweep runs, stamps completion and clears the failure" pass || check "[2f] due sweep did not complete" fail

# =============================================================================================
# [3] unknown: an unreadable pid-file dir touches nothing
# =============================================================================================
setup unknown
U=$(uuid 8); transcript "$U" $((40*D)); rec "$U" 1000000001 $((40*D)) v1; ver "$U" 7777777777777777 txt $((40*D))
lockdir "$U" 8888888888888888 $((2*3600))
chmod 000 "$CFG/sessions"
gc >/dev/null
chmod 755 "$CFG/sessions"
there "$CACHE/agent-leak-$U-1000000001.meta.json" && there "$CACHE/agent-leak-verdict-$U-7777777777777777.txt" \
  && ! there "$CACHE/agent-leak-verdict-$U-8888888888888888.lock" \
  && check "[3] an unreadable pid-file dir makes every session unknown: nothing touched but the stale lock" pass || check "[3] expected unknown session untouched and the stale lock reclaimed (record=$(there "$CACHE/agent-leak-$U-1000000001.meta.json" && echo y || echo n) txt=$(there "$CACHE/agent-leak-verdict-$U-7777777777777777.txt" && echo y || echo n) lock=$(there "$CACHE/agent-leak-verdict-$U-8888888888888888.lock" && echo present || echo gone))" fail

# =============================================================================================
# [4] .abandoned ages from its retirement (ctime), not from the verdict's age
# =============================================================================================
setup abandoned
E=$(uuid 9); transcript "$E" $((10*D)); ver "$E" 9999999999999999 txt $((10*D)) att
gc >/dev/null
there "$CACHE/agent-leak-verdict-$E-9999999999999999.abandoned" && check "[4a] retired this sweep, kept" pass || check "[4a] not retired" fail
rm -f "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete"
DHX_AGENT_LEAK_GC_NOW=$(( NOW + 6*D )) gc >/dev/null
there "$CACHE/agent-leak-verdict-$E-9999999999999999.abandoned" && check "[4b] 6 days after retirement: still kept" pass || check "[4b] no .abandoned 6 days after retirement" fail
rm -f "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete"
DHX_AGENT_LEAK_GC_NOW=$(( NOW + 8*D )) gc >/dev/null
! there "$CACHE/agent-leak-verdict-$E-9999999999999999.abandoned" && ! there "$CACHE/agent-leak-verdict-$E-9999999999999999.attempts" \
  && check "[4c] 8 days after retirement: .abandoned and its .attempts removed together" pass || check "[4c] retired group not removed" fail

# =============================================================================================
# [5] the relay restores its own session's .abandoned and delivers it
# =============================================================================================
setup relay
R=$(uuid 10); O=$(uuid 11)
echo "⚠ AGENT-LEAK restored warning" > "$CACHE/agent-leak-verdict-$R-abababababababab.abandoned"
echo "older copy" > "$CACHE/agent-leak-verdict-$R-cdcdcdcdcdcdcdcd.abandoned"
echo "republished copy" > "$CACHE/agent-leak-verdict-$R-cdcdcdcdcdcdcdcd.txt"
echo "other session" > "$CACHE/agent-leak-verdict-$O-efefefefefefefef.abandoned"
PT="$S/parent.jsonl"; : > "$PT"
OUT=$(jq -n --arg s "$R" --arg tp "$PT" '{session_id:$s, hook_event_name:"UserPromptSubmit", transcript_path:$tp}' | bash "$RELAY" 2>/dev/null)
CTX=$(jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$OUT" 2>/dev/null)
grep -q "AGENT-LEAK restored warning" <<<"$CTX" && there "$CACHE/agent-leak-verdict-$R-abababababababab.txt" \
  && ! there "$CACHE/agent-leak-verdict-$R-abababababababab.abandoned" \
  && check "[5a] the relay renames its session's .abandoned back to .txt and delivers it" pass || check "[5a] .abandoned not restored or not delivered" fail
grep -q "republished copy" "$CACHE/agent-leak-verdict-$R-cdcdcdcdcdcdcdcd.txt" 2>/dev/null && ! there "$CACHE/agent-leak-verdict-$R-cdcdcdcdcdcdcdcd.abandoned" \
  && check "[5b] a re-published .txt wins over its .abandoned copy" pass || check "[5b] expected the re-published .txt kept and its .abandoned removed" fail
there "$CACHE/agent-leak-verdict-$O-efefefefefefefef.abandoned" && check "[5c] another session's .abandoned is not touched" pass || check "[5c] restored a foreign session's verdict" fail
setup relay-only-abandoned        # no .txt for any session: the relay's no-pending fast path must still open
echo "⚠ AGENT-LEAK lone retired warning" > "$CACHE/agent-leak-verdict-$R-1212121212121212.abandoned"
PT="$S/parent.jsonl"; : > "$PT"
OUT=$(jq -n --arg s "$R" --arg tp "$PT" '{session_id:$s, hook_event_name:"PostToolUse", transcript_path:$tp}' | bash "$RELAY" 2>/dev/null)
grep -q "lone retired warning" <<<"$(jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$OUT" 2>/dev/null)" \
  && check "[5d] with only an .abandoned on disk, the relay's fast path still restores and delivers it" pass || check "[5d] relay exited on its fast path with an .abandoned pending" fail

# =============================================================================================
# [6] dispatcher wiring
# =============================================================================================
grep -qE '_dhx_child agent-leak-gc timeout .*scripts/agent-leak-cache-gc\.sh' "$DISPATCH" \
  && check "[6] the SessionStart dispatcher runs the janitor through _dhx_child under timeout" pass || check "[6] janitor not wired into session-start.sh" fail

echo ""
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
