#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (fixture-only: a mktemp state root via DHX_RESTART_HOLD_DIR and a `sleep`
#   child standing in for the Claude Code process, so CLAUDE_PID has a real /proc entry; no live
#   state is read or written)
#
# Exercises dhx-restart-hold.sh — the hook that holds the background subagents Claude Code restarts
# by itself at a resume after a long gap, until the turn the operator's first typed prompt opens has
# ended (HP-117, reports/2026-12-05-restart-hold-probe).
#
#   A. WIRING: registered under SessionStart, SubagentStart (timeout >= 3600, a statusMessage),
#      UserPromptSubmit and Stop; `# Patterns:` header names HP-117.
#   B. ARMING: SessionStart resume past MIN_GAP arms; under it disarms; `startup` writes nothing.
#   C. FRESH SPAWN: a SubagentStart carrying prompt_id passes at once, even armed.
#   D. HOLD → RELEASE: a restart (no prompt_id) is held; a prompt that OPENS with
#      `<task-notification>` (leading whitespace allowed) and its Stop release nothing; a typed
#      prompt lists the held agent by id and marks `prompted` even when it quotes
#      `<task-notification>` mid-text (RH-1, 2026-12-05); that turn's Stop releases, and the hold
#      returns rc 0 within 3 s with its held file gone.
#   E. NOT ARMED: a restart after a short gap passes at once.
#   F. CANCEL: SIGTERM (TaskStop, the manifest timeout) ends a hold, rc 0, held file removed.
#   G. CAP: DHX_RESTART_HOLD_MAX ends a hold.
#   H. NO DECISION: a restart with no SessionStart decision waits WAIT seconds, then passes.
#   I. FAIL-OPEN: malformed stdin, no CLAUDE_PID, a typed prompt with nothing held: rc 0, no stdout.
#   J. PRUNE: SessionStart removes the state of a process that has exited.
#
# Backs docs/decisions.md 2026-12-05 "restart hold" row; HP-117.
# Run: bash tests/probes/probe-restart-hold.sh

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${DHX_PROBE_HOOK:-$HERE/dhx/dhx-restart-hold.sh}"
MANIFEST="$HERE/dhx-plugin/plugins/dhx/hooks/hooks.json"
pass=0; fail=0
ok()  { echo "OK   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); }

[ -f "$HOOK" ] || { echo "FAIL hook missing: $HOOK"; exit 1; }
command -v jq >/dev/null || { echo "FAIL jq missing"; exit 1; }
TMP=$(mktemp -d) || { echo "FAIL mktemp"; exit 1; }
[ -d "$TMP" ] || { echo "FAIL fixture root"; exit 1; }
sleep 600 & CC=$!
cleanup() { kill "$CC" 2>/dev/null; jobs -p | xargs -r kill 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT
ticks() { local s; s=$(cat "/proc/$1/stat") || return 1; s=${s##*) }; set -- $s; printf '%s' "${20}"; }
ST="$TMP/state"; DIR="$ST/$CC-$(ticks "$CC")"
[ -n "$(ticks "$CC")" ] || { echo "FAIL fixture: no start ticks for $CC"; exit 1; }

run() { # run <json> [env...] → stdout; rc in $RC. Capped at MAX=5 s: no run() call should hold, and a mutant that holds must fail, not hang the tier
  local j=$1; shift
  OUT=$(printf '%s' "$j" | env CLAUDE_PID="$CC" DHX_RESTART_HOLD_DIR="$ST" DHX_RESTART_HOLD_WAIT=1 DHX_RESTART_HOLD_MAX=5 "$@" bash "$HOOK"); RC=$?
}
resume() { run "{\"hook_event_name\":\"SessionStart\",\"source\":\"resume\",\"session_id\":\"s1\",\"seconds_since_last_response\":$1}"; }
sub()    { printf '{"hook_event_name":"SubagentStart","session_id":"s1","agent_id":"%s","agent_type":"general-purpose"%s}' "$1" "${2:+,\"prompt_id\":\"$2\"}"; }
ups()    { jq -cn --arg p "$1" '{hook_event_name:"UserPromptSubmit",session_id:"s1",prompt:$p}'; }
STOPJ='{"hook_event_name":"Stop","session_id":"s1"}'
bghold() { # bghold <agent> [env...] → pid in $HP
  local a=$1; shift
  sub "$a" | env CLAUDE_PID="$CC" DHX_RESTART_HOLD_DIR="$ST" DHX_RESTART_HOLD_WAIT=1 "$@" bash "$HOOK" > "$TMP/hold-$a.out" 2>&1 &
  HP=$!
}
waitgone() { local i=0; while kill -0 "$1" 2>/dev/null && [ "$i" -lt "$2" ]; do sleep 0.2; i=$((i + 1)); done; ! kill -0 "$1" 2>/dev/null; }

# A. wiring
if [ -f "$MANIFEST" ]; then
  for ev in SessionStart SubagentStart UserPromptSubmit Stop; do
    n=$(jq --arg e "$ev" '[.hooks[$e][]?.hooks[]? | select(.command|test("dhx-restart-hold\\.sh"))] | length' "$MANIFEST")
    [ "$n" = 1 ] && ok "A $ev registered once" || bad "A $ev registered $n times"
  done
  t=$(jq '[.hooks.SubagentStart[]?.hooks[]? | select(.command|test("dhx-restart-hold\\.sh")) | .timeout][0] // 0' "$MANIFEST")
  [ "$t" -ge 3600 ] && ok "A SubagentStart timeout $t >= 3600" || bad "A SubagentStart timeout $t < 3600"
  m=$(jq -r '[.hooks.SubagentStart[]?.hooks[]? | select(.command|test("dhx-restart-hold\\.sh")) | .statusMessage][0] // ""' "$MANIFEST")
  [ -n "$m" ] && ok "A SubagentStart statusMessage set" || bad "A no statusMessage"
else bad "A manifest missing"; fi
grep -q '^# Patterns:.*HP-117' "$HOOK" && ok "A Patterns header names HP-117" || bad "A Patterns header"

# B. arming
run '{"hook_event_name":"SessionStart","source":"startup","session_id":"s1"}'
[ "$RC" = 0 ] && [ ! -e "$DIR/decision" ] && ok "B startup writes no decision" || bad "B startup rc=$RC decision=$(cat "$DIR/decision" 2>/dev/null)"
resume 100
[ "$(jq -r .armed "$DIR/decision" 2>/dev/null)" = false ] && ok "B gap 100 < 300 disarms" || bad "B gap 100: $(cat "$DIR/decision" 2>/dev/null)"
resume 600
[ "$(jq -r .armed "$DIR/decision" 2>/dev/null)" = true ] && [ -z "$OUT" ] && ok "B gap 600 arms, silent" || bad "B gap 600: $(cat "$DIR/decision" 2>/dev/null) out=$OUT"

# C. fresh spawn passes while armed
s=$(date +%s%N); run "$(sub afresh p-123)"; e=$(( ($(date +%s%N) - s) / 1000000 ))
[ "$RC" = 0 ] && [ "$e" -lt 900 ] && [ ! -e "$DIR/held/afresh" ] && ok "C fresh spawn passes (${e} ms)" || bad "C fresh spawn rc=$RC ${e} ms"

# D. hold → notification turn releases nothing → typed prompt → Stop releases
bghold arestart1; sleep 1.5
kill -0 "$HP" 2>/dev/null && [ -f "$DIR/held/arestart1" ] && ok "D restart held" || bad "D restart not held"
run "$(ups $'\n<task-notification><summary>x finished</summary></task-notification>')"
[ -z "$OUT" ] && [ ! -e "$DIR/prompted" ] && ok "D notification prompt: no context, not prompted" || bad "D notification prompt out=$OUT"
run "$STOPJ"; sleep 1.2
[ ! -e "$DIR/released" ] && kill -0 "$HP" 2>/dev/null && ok "D notification turn's Stop releases nothing" || bad "D released by a notification turn"
run "$(ups 'where were we? and why did the <task-notification> for x say waiting?')"
ctx=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
case "$ctx" in *arestart1*TaskStop*) ok "D typed prompt quoting <task-notification> mid-text lists the held agent and TaskStop (RH-1)";; *) bad "D typed prompt context (RH-1: a quoted tag read as a notification?): $OUT";; esac
[ -e "$DIR/prompted" ] && kill -0 "$HP" 2>/dev/null && ok "D still held during the operator's turn" || bad "D not held during the turn"
run "$STOPJ"
if waitgone "$HP" 15; then wait "$HP"; hr=$?; [ "$hr" = 0 ] && [ ! -e "$DIR/held/arestart1" ] && [ ! -s "$TMP/hold-arestart1.out" ] && ok "D Stop releases: rc 0, held file gone, silent" || bad "D release rc=$hr out=$(cat "$TMP/hold-arestart1.out")"; else bad "D hold did not return within 3 s of release"; fi
run "$(sub alate)"
[ "$RC" = 0 ] && [ ! -e "$DIR/held/alate" ] && ok "D after release a restart passes" || bad "D after release rc=$RC"

# E. not armed
resume 30; s=$(date +%s%N); run "$(sub ashort)"; e=$(( ($(date +%s%N) - s) / 1000000 ))
[ "$RC" = 0 ] && [ "$e" -lt 900 ] && ok "E short gap: restart passes (${e} ms)" || bad "E short gap rc=$RC ${e} ms"

# F. cancel by SIGTERM
resume 900; bghold acancel; sleep 1.2
kill -TERM "$HP" 2>/dev/null
if waitgone "$HP" 10; then wait "$HP"; hr=$?; [ "$hr" = 0 ] && [ ! -e "$DIR/held/acancel" ] && ok "F SIGTERM ends the hold, rc 0, held file removed" || bad "F SIGTERM rc=$hr held=$(ls "$DIR/held" 2>/dev/null)"; else bad "F SIGTERM did not end the hold"; fi

# G. cap
resume 900; bghold acap DHX_RESTART_HOLD_MAX=2
if waitgone "$HP" 25; then ok "G MAX=2 ends the hold"; else bad "G cap ignored"; kill "$HP" 2>/dev/null; fi

# H. no decision: waits WAIT then passes
rm -rf "$DIR"; s=$(date +%s%N); run "$(sub anodec)"; e=$(( ($(date +%s%N) - s) / 1000000 ))
[ "$RC" = 0 ] && [ "$e" -ge 900 ] && [ "$e" -lt 3000 ] && ok "H no decision: waited ${e} ms, passed" || bad "H no decision rc=$RC ${e} ms"

# I. fail-open
run 'not json'
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "I malformed stdin: rc 0, silent" || bad "I malformed rc=$RC out=$OUT"
OUT=$(sub anopid | env -u CLAUDE_PID DHX_RESTART_HOLD_DIR="$ST" bash "$HOOK"); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "I no CLAUDE_PID: rc 0, silent" || bad "I no CLAUDE_PID rc=$RC"
resume 900; run "$(ups 'hello')"
[ -z "$OUT" ] && [ ! -e "$DIR/prompted" ] && ok "I typed prompt with nothing held: silent, not prompted" || bad "I nothing held out=$OUT"

# J. prune a dead process's state
sleep 600 & DEAD=$!; DT=$(ticks "$DEAD"); kill "$DEAD"; wait "$DEAD" 2>/dev/null
mkdir -p "$ST/$DEAD-$DT" || { echo "FAIL fixture setup: mkdir $ST/$DEAD-$DT"; exit 1; }
resume 900
[ ! -e "$ST/$DEAD-$DT" ] && [ -d "$DIR" ] && ok "J dead process's state pruned, live kept" || bad "J prune"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
