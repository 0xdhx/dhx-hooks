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
# Invariants (decisions.md 2026-11-05 janitor budget row):
#   - own files inside 7 days make a session live with no owner or transcript read, on exactly the
#     existing boundary, and retirement bookkeeping never counts as those files;
#   - a grep status other than 0 or 1, or a file `stat` did not report, leaves a candidate unknown
#     and untouched; an owner grep did name still counts; a torn pid-file hides no later owner;
#   - an overrun acts on what it reached and never stamps, and repeated overruns empty a set of gone
#     sessions, lock-held groups included; a retained group is no work;
#   - on a due run first-unresolved is written before any cache, pid-file or transcript read,
#     relay locks included, and a run killed before those reads return acts on nothing, locks
#     included; a not-due run never writes one and still runs the lock pass; the stamp survives
#     retries and a kill and goes on completion; sweeps.log holds bounded sweep-only rows.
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
    deferred) echo '{"schema_version":2,"cwd":"/repo","isolation":"worktree","dispatched_at":"x","tool_use_id":"t"}' > "$b.meta.json"
              echo '{"schema":1}' > "$b.deferred"; echo '{' > "$b.deferred.tmp.99"; echo '{}' > "$b.deferred.stale.98" ;;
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
rec "$G" 1000000007 $((10*D)) deferred
rec "$A" 1000000009 $((10*D)) deferred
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
none=1; for ns in 1000000001 1000000002 1000000003 1000000004 1000000005 1000000006 1000000007; do
  for f in "$CACHE/agent-leak-$G-$ns".*; do [[ -e "$f" ]] && none=0; done
done
(( none )) && check "[1e] gone session: v1, v2, claimed (with its .pre), malformed, temp, orphan and recheck-marker (.deferred, .tmp, .stale) records all removed" pass || check "[1e] gone session records remain: $(ls "$CACHE" | grep -c "agent-leak-$G-")" fail
there "$CACHE/agent-leak-$A-1000000009.deferred" && there "$CACHE/agent-leak-$A-1000000009.meta.json" \
  && check "[1e2] a live session's recheck marker is kept with its record" pass || check "[1e2] a live session's recheck marker or record was removed" fail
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

# =============================================================================================
# Helpers for [7]-[9]: fault injection by PATH shim, never by racing a clock
# =============================================================================================
REAL_STAT=$(type -P stat); REAL_GREP=$(type -P grep); REAL_TR=$(type -P tr); REAL_CAT=$(type -P cat)
SHIMS="$ROOT/shims"; mkdir -p "$SHIMS"
shim() {    # <name> <tool> <body> → SHIM, a dir to put first on PATH (set here: never call in $( ))
  mkdir -p "$SHIMS/$1" || { echo "FAIL fixture setup: shim dir"; exit 1; }
  printf '#!/bin/sh\n%s\n' "$3" > "$SHIMS/$1/$2"; chmod +x "$SHIMS/$1/$2"
  SHIM="$SHIMS/$1"
}
retry_ready() { printf '%s deadline\n' $(( NOW - 2*3600 )) > "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-failure"; }   # past the 1 h backoff
stamped() { [[ -s "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete" ]]; }
gone_rec() { local s=$(uuid "$1"); transcript "$s" $((10*D)); rec "$s" 1000000001 $((10*D)) v2; printf '%s' "$s"; }
last_row() { tail -n 1 "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/sweeps.log" 2>/dev/null; }

# =============================================================================================
# [7] an overrun makes progress and never stamps (work-limit seam, no clock)
# =============================================================================================
setup overrun
L=$(uuid 20); owner "$L" 3333 700 700; rec "$L" 1000000001 $((10*D)) v1; transcript "$L" $((10*D))
G1=$(gone_rec 21); G2=$(gone_rec 22); G3=$(gone_rec 23)
for i in 1 2 3; do g=$(uuid $((20+i))); ver "$g" "${i}${i}${i}${i}${i}${i}${i}${i}aaaaaaaa" txt $((10*D)); done
DHX_AGENT_LEAK_GC_WORK_LIMIT=2 gc >/dev/null
left=$(ls "$CACHE" | grep -c -E "agent-leak-.*($G1|$G2|$G3).*\.(meta\.json|txt)$")
[[ "$left" -eq 4 ]] && ! stamped && [[ -s "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-failure" ]] \
  && [[ "$(wc -l < "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/visited")" -eq 2 ]] \
  && check "[7a] an overrun acts on the groups it reached, records a failure and writes no stamp" pass \
  || check "[7a] expected 4 of 6 groups left, no stamp (left=$left stamped=$(stamped && echo y || echo n))" fail
runs=1
while ! stamped && (( runs < 12 )); do
  retry_ready; DHX_AGENT_LEAK_GC_WORK_LIMIT=1 gc >/dev/null; runs=$((runs+1))
done
left=$(ls "$CACHE" | grep -c -E "agent-leak-.*($G1|$G2|$G3).*\.(meta\.json|pre|txt)$")
[[ "$left" -eq 0 ]] && stamped && [[ $runs -eq 5 ]] && ! there "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/visited" \
  && there "$CACHE/agent-leak-$L-1000000001.meta.json" \
  && check "[7b] repeated overruns empty the gone sessions, one group a run, then stamp; the live session keeps its files" pass \
  || check "[7b] expected empty at run 5 (left=$left runs=$runs stamped=$(stamped && echo y || echo n))" fail

setup overrun-stuck
# Seven held verdicts and one removable one, in one hash-ordered list: records sort ahead of
# verdicts, so only a verdict can sit behind a held verdict. Whichever comes first, one group a run
# reaches the removable one by run 8, and without the visited list a held group would keep the turn.
for i in 1 2 3 4 5 6 7; do g=$(uuid $((30+i))); transcript "$g" $((10*D)); ver "$g" "${i}${i}${i}${i}${i}${i}${i}${i}bbbbbbbb" txt $((10*D)); lockdir "$g" "${i}${i}${i}${i}${i}${i}${i}${i}bbbbbbbb" 60; done
g=$(uuid 38); transcript "$g" $((10*D)); ver "$g" 8888888888888888 txt $((10*D))
for r in 1 2 3 4 5 6 7 8; do
  [[ $r -gt 1 ]] && retry_ready
  DHX_AGENT_LEAK_GC_WORK_LIMIT=1 gc >/dev/null
done
held=$(ls "$CACHE" | grep -c -E '\.txt$')
there "$CACHE/agent-leak-verdict-$g-8888888888888888.abandoned" && [[ "$held" -eq 7 ]] && ! stamped \
  && check "[7c] lock-held groups cannot starve the rest: each attempted group yields its turn; they stay, no stamp" pass \
  || check "[7c] expected the removable verdict retired and 7 held verdicts kept (held=$held)" fail

setup overrun-retained
K=$(uuid 40); transcript "$K" $((10*D)); ver "$K" cccccccccccccccc txt $((10*D)) att
gc >/dev/null
rm -f "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete"
G4=$(gone_rec 41); G5=$(gone_rec 42)
DHX_AGENT_LEAK_GC_WORK_LIMIT=1 gc >/dev/null
read -r _ _ outcome _ _ acted <<<"$(last_row)"
[[ "$outcome" == deadline && "$acted" == 1 ]] && there "$CACHE/agent-leak-verdict-$K-cccccccccccccccc.abandoned" \
  && check "[7d] a retained .abandoned is no work: the limit is spent on a group with something due" pass \
  || check "[7d] expected deadline after one acted group (row: $(last_row))" fail

setup overrun-torn
G6=$(gone_rec 43); G7=$(gone_rec 44)
mkdir -p "$DHX_HOOKS_CACHE_DIR/agent-leak-gc"
printf '%s' "$CACHE/agent-leak-$G6-10000" > "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/visited"     # a killed append: no newline, half a key
gc >/dev/null
! there "$CACHE/agent-leak-$G6-1000000001.meta.json" && ! there "$CACHE/agent-leak-$G7-1000000001.meta.json" && stamped \
  && check "[7e] a torn visited line reads as not visited" pass || check "[7e] a torn line changed the sweep" fail

# =============================================================================================
# [8] the prune and incomplete reads never turn a session gone
# =============================================================================================
setup prune
export DHX_AGENT_LEAK_GC_NOW=$NOW
printf '{"pid":9000,"sessionId":"someone-else","procStart":"1"}\n' > "$CFG/sessions/9000.json"   # so the owner read runs
FRESH_S=$(uuid 50); transcript "$FRESH_S" $((40*D)); rec "$FRESH_S" 1000000001 $((2*D)) v2      # own files fresh, transcript 40 d old, no owner
EDGE=$(uuid 51); transcript "$EDGE" $((40*D)); rec "$EDGE" 1000000001 $((7*D)) v2                # own files exactly 7 d old: the rule's <= boundary
PAST=$(uuid 52); transcript "$PAST" $((40*D)); rec "$PAST" 1000000001 $((7*D + 1)) v2            # one second past it
RET=$(uuid 53); transcript "$RET" $((40*D)); ver "$RET" dddddddddddddddd abandoned 60 att          # fresh .abandoned + .attempts, bookkeeping only
touch -d "$(ago $((10*D)))" "$CACHE/agent-leak-verdict-$RET-dddddddddddddddd.attempts"; touch "$CACHE/agent-leak-verdict-$RET-dddddddddddddddd.abandoned"
OUT=$(gc --dry-run)
grep -q "$FRESH_S live" <<<"$OUT" && grep -q "$EDGE live" <<<"$OUT" && grep -q "$PAST gone" <<<"$OUT" && grep -q "$RET gone" <<<"$OUT" \
  && check "[8a] pruned on the rule's own boundary: fresh and exactly-7-day own files live; a second past, or retirement bookkeeping alone, gone" pass \
  || check "[8a] verdicts: $(tr '\n' '|' <<<"$OUT" | cut -c1-300)" fail
shim nofail grep 'exit 2'; NOFAIL=$SHIM
OUT=$(PATH="$NOFAIL:$PATH" gc --dry-run)
grep -q "$FRESH_S live" <<<"$OUT" && ! grep -q "$FRESH_S gone" <<<"$OUT" && grep -q "$PAST unknown" <<<"$OUT" \
  && check "[8b] a pruned session stays live, never gone, while the owner read fails" pass || check "[8b] $(tr '\n' '|' <<<"$OUT" | cut -c1-300)" fail
PATH="$NOFAIL:$PATH" gc >/dev/null
there "$CACHE/agent-leak-$FRESH_S-1000000001.meta.json" && there "$CACHE/agent-leak-$PAST-1000000001.meta.json" \
  && check "[8c] grep rc 2 with no hits: every candidate is unknown, nothing removed" pass || check "[8c] removed under an incomplete owner read" fail
rm -f "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete"
shim weird grep 'exit 255'; WEIRD=$SHIM
OUT=$(PATH="$WEIRD:$PATH" gc --dry-run)
grep -q "$PAST unknown" <<<"$OUT" && check "[8d] a status that is neither 0 nor 1 reads incomplete: the guard is exact, not a <= 1 test" pass || check "[8d] rc 255 read as complete" fail

setup prune-partial
O1=$(uuid 54); O2=$(uuid 55)
owner "$O1" 4444 800 800
transcript "$O1" $((40*D)); transcript "$O2" $((40*D)); rec "$O1" 1000000001 $((40*D)) v2; rec "$O2" 1000000001 $((40*D)) v2
shim partial grep "\"$REAL_GREP\" \"\$@\"; exit 2"; PARTIAL=$SHIM
OUT=$(PATH="$PARTIAL:$PATH" gc --dry-run)
grep -q "$O1 live (owner)" <<<"$OUT" && grep -q "$O2 unknown" <<<"$OUT" \
  && check "[8e] grep rc 2 beside a real hit: the owner still counts, the other candidate is unknown" pass || check "[8e] $(tr '\n' '|' <<<"$OUT" | cut -c1-300)" fail

setup stat-drop
TR=$(uuid 56); transcript "$TR" $((40*D)); rec "$TR" 1000000001 $((40*D)) v2
CF=$(uuid 57); transcript "$CF" $((40*D)); rec "$CF" 1000000001 $((40*D)) v2
shim dropt stat "\"$REAL_STAT\" \"\$@\" | \"$REAL_TR\" '\\0' '\\n' | \"$REAL_GREP\" -v -- '$TR.jsonl' | \"$REAL_TR\" '\\n' '\\0'"; DROPT=$SHIM
OUT=$(PATH="$DROPT:$PATH" gc --dry-run)
PATH="$DROPT:$PATH" gc >/dev/null
grep -q "$TR unknown" <<<"$OUT" && there "$CACHE/agent-leak-$TR-1000000001.meta.json" && grep -q "$CF gone" <<<"$OUT" \
  && check "[8f] a transcript stat did not report: that session is unknown and kept, the other still judged" pass || check "[8f] $(tr '\n' '|' <<<"$OUT" | cut -c1-300)" fail
rm -f "$DHX_HOOKS_CACHE_DIR/agent-leak-gc/last-complete"
setup stat-drop-own
FF=$(uuid 58); transcript "$FF" $((40*D)); rec "$FF" 1000000001 $((2*D)) v2; ver "$FF" eeeeeeeeeeeeeeee txt $((2*D))
shim dropo stat "\"$REAL_STAT\" \"\$@\" | \"$REAL_TR\" '\\0' '\\n' | \"$REAL_GREP\" -v -- 'agent-leak-' | \"$REAL_TR\" '\\n' '\\0'"; DROPO=$SHIM
OUT=$(PATH="$DROPO:$PATH" gc --dry-run)
PATH="$DROPO:$PATH" gc >/dev/null
grep -q "$FF unknown" <<<"$OUT" && there "$CACHE/agent-leak-$FF-1000000001.meta.json" && there "$CACHE/agent-leak-verdict-$FF-eeeeeeeeeeeeeeee.txt" \
  && check "[8g] the cache's own stat reported nothing: fresh files never read as old, the session is unknown and kept" pass || check "[8g] $(tr '\n' '|' <<<"$OUT" | cut -c1-300)" fail

setup owner-shapes
TORN=$(uuid 59); LNK=$(uuid 60); NEST=$(uuid 61)
printf '{"sessionId":"%s", torn' "$TORN" > "$CFG/sessions/1000.json"     # sorts first, and names the session
owner "$TORN" 5555 900 900
mkdir -p "$S/elsewhere" "$CFG/sessions/sub"
printf '{"pid":6666,"sessionId":"%s","procStart":"901"}\n' "$LNK" > "$S/elsewhere/link.json"; ln -s "$S/elsewhere/link.json" "$CFG/sessions/6666.json"
mkdir -p "$PROCD/6666"; printf '6666 (x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 901 0 0\n' > "$PROCD/6666/stat"
printf '{"pid":7777,"sessionId":"%s","procStart":"902"}\n' "$NEST" > "$CFG/sessions/sub/7777.json"
mkdir -p "$PROCD/7777"; printf '7777 (x) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 902 0 0\n' > "$PROCD/7777/stat"
for s in "$TORN" "$LNK" "$NEST"; do transcript "$s" $((40*D)); rec "$s" 1000000001 $((40*D)) v2; done
OUT=$(gc --dry-run)
grep -q "$TORN live (owner)" <<<"$OUT" && grep -q "$LNK live (owner)" <<<"$OUT" && grep -q "$NEST gone" <<<"$OUT" \
  && check "[8h] pid-file reach is the top-level list: a torn file hides no later owner, a symlink counts, a nested file does not" pass || check "[8h] $(tr '\n' '|' <<<"$OUT" | cut -c1-300)" fail

setup spawn-count
S1=$(uuid 62); transcript "$S1" $((40*D)); rec "$S1" 1000000001 $((40*D)) v2
for i in 1 2 3 4 5; do printf '{"pid":%s,"sessionId":"other-%s","procStart":"1"}\n' "$((8000+i))" "$i" > "$CFG/sessions/$((8000+i)).json"; done
COUNT="$S/jq.count"; JQ=$(type -P jq)
shim count jq "printf x >> '$COUNT'; exec \"$JQ\" \"\$@\""; CNT=$SHIM
PATH="$CNT:$PATH" gc --dry-run >/dev/null
[[ ! -s "$COUNT" ]] && check "[8i] pid-files naming no candidate cost no jq: the pattern list holds no empty line" pass || check "[8i] jq ran $(wc -c < "$COUNT") times" fail

setup quiet-cd
mkdir -p "$S/cdpath/cfg/sessions" "$S/cdpath/cfg/projects"     # a hit: `cd` would print it and land there
R1=$(uuid 63); transcript "$R1" $((10*D)); rec "$R1" 1000000001 $((10*D)) v2
OUT=$(cd "$S" && CDPATH="$S/cdpath" DHX_AGENT_LEAK_GC_CONFIG_ROOTS="cfg:cfg" bash "$GC" 2>&1); RC=$?
[[ $RC -eq 0 && -z "$OUT" ]] && ! there "$CACHE/agent-leak-$R1-1000000001.meta.json" \
  && check "[8j] relative roots resolve from the start dir and a CDPATH prints nothing" pass || check "[8j] rc=$RC out=${OUT:0:80}" fail

# =============================================================================================
# [9] the unresolved stamp and sweep-only rows
# =============================================================================================
setup stamp
SD="$DHX_HOOKS_CACHE_DIR/agent-leak-gc"
X=$(gone_rec 70)
OUT=$(gc --dry-run)
! there "$SD/first-unresolved" && ! there "$SD/sweeps.log" && check "[9a] a dry run writes neither the stamp nor a row" pass || check "[9a] dry run wrote state" fail
DHX_AGENT_LEAK_GC_NOW=$(( NOW - 5*3600 )) DHX_AGENT_LEAK_GC_DEADLINE_MS=0 gc >/dev/null
FIRST=$(cat "$SD/first-unresolved" 2>/dev/null); read -r _ _ o0 _ < "$SD/sweeps.log"
[[ "$FIRST" == $(( NOW - 5*3600 )) && "$o0" == deadline ]] && check "[9b] a failed sweep leaves first-unresolved and a deadline row" pass || check "[9b] stamp=$FIRST row=$(cat "$SD/sweeps.log" 2>/dev/null)" fail
DHX_AGENT_LEAK_GC_NOW=$(( NOW - 3*3600 )) DHX_AGENT_LEAK_GC_DEADLINE_MS=0 gc >/dev/null
[[ "$(cat "$SD/first-unresolved")" == "$FIRST" && "$(cut -d' ' -f1 "$SD/last-failure")" == $(( NOW - 3*3600 )) ]] \
  && check "[9c] a retry moves last-failure and keeps the original first-unresolved" pass || check "[9c] retry restarted the clock" fail
gc >/dev/null
read -r e ms o rs _ < <(last_row)
! there "$SD/first-unresolved" && [[ "$o" == complete && "$ms" =~ ^[0-9]+$ && "$rs" -ge 1 ]] \
  && check "[9d] a completed sweep removes the stamp and writes a sweep row with its own duration" pass || check "[9d] row=$(last_row) stamp=$(cat "$SD/first-unresolved" 2>/dev/null)" fail
ROWS=$(wc -l < "$SD/sweeps.log"); gc >/dev/null
[[ "$(wc -l < "$SD/sweeps.log")" == "$ROWS" ]] && check "[9e] the memo path writes no row, so the log reads sweeps alone" pass || check "[9e] memo path logged" fail
printf '%s\n' $(( NOW - 7*3600 )) > "$SD/last-complete"
printf '%s\n' $(( NOW - 9*3600 )) > "$SD/first-unresolved"      # a completion whose rm failed
DHX_AGENT_LEAK_GC_NOW=$NOW DHX_AGENT_LEAK_GC_DEADLINE_MS=0 gc >/dev/null
[[ "$(cat "$SD/first-unresolved")" == "$NOW" ]] && check "[9f] a stamp older than the last completion is resolved: the next due sweep starts a new one" pass || check "[9f] stale stamp kept" fail
for i in $(seq 1 41); do echo "1 1 complete 1 0 0"; done > "$SD/sweeps.log"
rm -f "$SD/last-complete" "$SD/last-failure"; gc >/dev/null
[[ "$(wc -l < "$SD/sweeps.log")" -eq 20 ]] && check "[9g] sweeps.log is bounded: trimmed to 20 past 40" pass || check "[9g] rows=$(wc -l < "$SD/sweeps.log")" fail

setup stamp-kill
SD="$DHX_HOOKS_CACHE_DIR/agent-leak-gc"
K1=$(gone_rec 71)
lockdir "$(uuid 72)" ffffffffffffffff $((2*3600))    # a verdict lock over 1 h old: the first read of a due run must not precede the stamp
PIDF="$S/gc.pid"
shim killer stat "kill -KILL \"\$(\"$REAL_CAT\" '$PIDF')\"; exit 1"; KILLER=$SHIM
PATH="$KILLER:$PATH" bash -c 'echo $$ > "$1"; exec bash "$2"' _ "$PIDF" "$GC" >/dev/null 2>&1; RC=$?
[[ $RC -eq 137 ]] && there "$SD/first-unresolved" && ! there "$SD/last-failure" && ! there "$SD/sweeps.log" && there "$CACHE/agent-leak-$K1-1000000001.meta.json" \
  && there "$CACHE/agent-leak-verdict-$(uuid 72)-ffffffffffffffff.lock" \
  && check "[9h] a sweep killed at its first read, a relay lock present, leaves first-unresolved, no failure, no row, and acts on nothing" pass \
  || check "[9h] rc=$RC stamp=$(there "$SD/first-unresolved" && echo y || echo n) failure=$(there "$SD/last-failure" && echo y || echo n) lock=$(there "$CACHE/agent-leak-verdict-$(uuid 72)-ffffffffffffffff.lock" && echo y || echo n)" fail

# A kill that lands on a LATER read: the transcript stat, then the lock read itself. The same stale
# lock proves neither acted first.
kill_on() {   # <name> <pattern in the stat arguments> → real stat otherwise
  shim "kill-$1" stat "case \"\$*\" in *$2*) kill -KILL \"\$(\"$REAL_CAT\" '$PIDF')\"; exit 1 ;; esac; exec \"$REAL_STAT\" \"\$@\""
}
killed_run() { PATH="$SHIM:$PATH" bash -c 'echo $$ > "$1"; exec bash "$2"' _ "$PIDF" "$GC" >/dev/null 2>&1; }
setup stamp-kill-late
SD="$DHX_HOOKS_CACHE_DIR/agent-leak-gc"; PIDF="$S/gc.pid"
K2=$(gone_rec 73); lockdir "$(uuid 74)" 1212121212121212 $((2*3600)); lockdir "$(uuid 75)" 3434343434343434 $((2*3600))
kill_on transcript .jsonl; killed_run; RC=$?
[[ $RC -eq 137 ]] && there "$SD/first-unresolved" && there "$CACHE/agent-leak-verdict-$(uuid 74)-1212121212121212.lock" \
  && there "$CACHE/agent-leak-$K2-1000000001.meta.json" \
  && check "[9i] killed on the transcript read: the stale locks are still there, nothing acted on before the reads returned" pass \
  || check "[9i] rc=$RC stamp=$(there "$SD/first-unresolved" && echo y || echo n) lock=$(there "$CACHE/agent-leak-verdict-$(uuid 74)-1212121212121212.lock" && echo y || echo n)" fail
rm -f "$SD/first-unresolved"
kill_on lock .lock; killed_run; RC=$?
[[ $RC -eq 137 ]] && there "$SD/first-unresolved" && there "$CACHE/agent-leak-verdict-$(uuid 74)-1212121212121212.lock" \
  && there "$CACHE/agent-leak-verdict-$(uuid 75)-3434343434343434.lock" && there "$CACHE/agent-leak-$K2-1000000001.meta.json" \
  && check "[9j] killed on the lock read itself (the reviewed case): stamp left, both locks and the session's files kept" pass \
  || check "[9j] rc=$RC stamp=$(there "$SD/first-unresolved" && echo y || echo n)" fail

# Not due: a recent completion, then inside the failure backoff. Lock pass yes, stamp never.
setup stamp-not-due
SD="$DHX_HOOKS_CACHE_DIR/agent-leak-gc"; mkdir -p "$SD"
printf '%s\n' $(( NOW - 3600 )) > "$SD/last-complete"
lockdir "$(uuid 76)" 5656565656565656 $((2*3600)); lockdir "$(uuid 76)" 7878787878787878 300
gc >/dev/null
! there "$SD/first-unresolved" && ! there "$CACHE/agent-leak-verdict-$(uuid 76)-5656565656565656.lock" \
  && there "$CACHE/agent-leak-verdict-$(uuid 76)-7878787878787878.lock" \
  && check "[9k] a not-due run with lock dirs reclaims the stale one, keeps the fresh one and leaves no stamp" pass \
  || check "[9k] stamp=$(there "$SD/first-unresolved" && echo y || echo n) stale-lock=$(there "$CACHE/agent-leak-verdict-$(uuid 76)-5656565656565656.lock" && echo present || echo gone)" fail
printf '%s\n' $(( NOW - 9*3600 )) > "$SD/last-complete"; printf '%s deadline\n' $(( NOW - 600 )) > "$SD/last-failure"
lockdir "$(uuid 77)" 9a9a9a9a9a9a9a9a $((2*3600))
gc >/dev/null
! there "$SD/first-unresolved" && ! there "$CACHE/agent-leak-verdict-$(uuid 77)-9a9a9a9a9a9a9a9a.lock" \
  && check "[9l] inside the failure backoff is not due: lock pass runs, no stamp" pass || check "[9l] backoff run stamped or skipped the lock pass" fail
printf '%s\n' $(( NOW - 2*3600 )) > "$SD/first-unresolved"
gc >/dev/null
[[ "$(cat "$SD/first-unresolved")" == $(( NOW - 2*3600 )) ]] && check "[9m] a not-due run leaves a standing stamp exactly as it found it" pass || check "[9m] stamp moved on a not-due run" fail
setup stamp-zero
lockdir "$(uuid 78)" bcbcbcbcbcbcbcbc $((2*3600))
DHX_AGENT_LEAK_GC_DEADLINE_MS=0 gc >/dev/null
! there "$CACHE/agent-leak-verdict-$(uuid 78)-bcbcbcbcbcbcbcbc.lock" && check "[9n] budget 0 is still a run: the lock pass runs" pass || check "[9n] budget 0 skipped the lock pass" fail
unset DHX_AGENT_LEAK_GC_NOW

echo ""
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
