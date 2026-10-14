#!/usr/bin/env bash
# probe-mini-orphan-guard.sh
#
# Regression probe for dhx/dhx-mini-orphan-guard.sh (+ its .py analyzer and the
# shared parser dhx/dhx_orphan_scan.py), PreToolUse:AskUserQuestion.
#
# Invariant: the hook emits `permissionDecision:"deny"` (exit 0) exactly when a
# widget question opening `F<n>` is routed by no row of the turn's latest sweep
# (an orphan), or no sweep is in the turn while the widget's own entry is on
# disk — and only the FIRST time for a given session + question set, at most
# twice per turn. It is silent (exit 0, no stdout) for every other widget:
# routed forks, CONFIRM / non-mini widgets, a sweep it cannot parse, a widget
# whose own entry never reached the transcript (HP-090), bad input.
#
# Fixtures: tests/probes/fixtures/orphan-scan/ — six real orphans (the five of
# the 2026-10-13 ruling plus 7d4274bb, hand-checked) and nine real negatives,
# among them the cross-message shape (88527f94) and the wrapped-fence shape
# (3dbe3151, e66f9e87). Cut by fixtures/orphan-scan/extract.py: assistant text
# and the widget only. This probe never reads ~/.ccs: every transcript it hands
# the hook is a copy under its own mktemp dir, and HOME points there too.
#
# Tooth: assertions are on the emitted DECISION and the logged ACTION. A
# liveness canary must deny before any silent arm counts, so a dead harness
# cannot pass them.
#
# Backs: docs/decisions.md 2026-10-13 dhx-mini-orphan-guard row; HP-090.
# Run:   bash tests/probes/probe-mini-orphan-guard.sh
#        PROBE_HOOK_OVERRIDE=<mutant.sh> bash tests/probes/probe-mini-orphan-guard.sh
#
# SAFE_FOR_LIVE: yes   (fixture copies under one trap-cleaned mktemp dir; HOME and
#                       DHX_MINI_ORPHAN_LOG point inside it; reads no live transcript)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${PROBE_HOOK_OVERRIDE:-$REPO/dhx/dhx-mini-orphan-guard.sh}"
FIX="$REPO/tests/probes/fixtures/orphan-scan"
[[ -f "$HOOK" ]] || { echo "FAIL hook not found: $HOOK"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP python3 not on PATH"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "SKIP jq not on PATH"; exit 0; }

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" || { echo "FAIL fixture setup: mkdir home"; exit 1; }
# WATCH_S=1: a timeout spawns a detached watcher; keep it from outliving the probe.
export HOME="$T/home" DHX_MINI_ORPHAN_LOG="$T/guard-log.jsonl" DHX_MINI_ORPHAN_WAIT_S=0.3 DHX_MINI_ORPHAN_WATCH_S=1

PASS=0; FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }

# payload <transcript> <session> [jq filter applied to the widget input] [tool_use_id override]
payload() {
  local tr="$1" sess="$2" filt="${3:-.}" tid="${4:-}"
  local blk; blk=$(tail -n 1 "$tr" | jq -c '[.message.content[] | select(.name=="AskUserQuestion")][-1]')
  [[ -n "$tid" ]] || tid=$(jq -r '.id' <<<"$blk")
  jq -nc --arg p "$tr" --arg s "$sess" --arg id "$tid" --argjson b "$blk" \
    '{hook_event_name:"PreToolUse", tool_name:"AskUserQuestion", session_id:$s, transcript_path:$p,
      tool_use_id:$id, cwd:"/tmp", tool_input:($b.input | '"$filt"')}'
}
run() { OUT=$(bash "$HOOK" <<<"$1" 2>/dev/null); RC=$?; }
denied() { jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 <<<"$OUT"; }
reason() { jq -r '.hookSpecificOutput.permissionDecisionReason // ""' <<<"$OUT" 2>/dev/null; }
last_action() { tail -n 1 "$DHX_MINI_ORPHAN_LOG" 2>/dev/null | jq -r '.action // ""'; }
copy() { cp "$FIX/$1" "$T/$1" || { echo "FAIL fixture setup: copy $1"; exit 1; }; }

for f in "$FIX"/pos-*.jsonl "$FIX"/neg-*.jsonl; do copy "$(basename "$f")"; done
[[ $(ls "$T"/pos-*.jsonl | wc -l) -eq 6 && $(ls "$T"/neg-*.jsonl | wc -l) -eq 9 ]] \
  || { echo "FAIL fixture setup: expected 6 pos + 9 neg fixtures"; exit 1; }

# ── 0. liveness canary ───────────────────────────────────────────────────────
run "$(payload "$T/pos-11d2b593-L1983.jsonl" canary)"
if [[ $RC -eq 0 ]] && denied; then ok "canary: a known orphan is denied (hook runs)"
else echo "PROBE ERROR: canary not denied (rc=$RC, out=${OUT:0:200}) — harness dead, stopping"; exit 1; fi

# ── 1. every real orphan is denied, naming its orphan id ─────────────────────
declare -A ORPH=([ab7404aa-L724]=3 [4e61b0fe-L567]=4 [11e4d857-L449]=2 [ec2b212b-L2431]=2 [11d2b593-L1983]=1 [7d4274bb-L1887]=3)
for k in "${!ORPH[@]}"; do
  run "$(payload "$T/pos-$k.jsonl" "s-pos-$k")"
  if denied && grep -q "F${ORPH[$k]} is on this widget" <<<"$(reason)"; then ok "orphan $k: denied naming F${ORPH[$k]}"
  else bad "orphan $k: expected deny naming F${ORPH[$k]}, got rc=$RC out=${OUT:0:160}"; fi
  [[ "$(last_action)" == refuse ]] && ok "orphan $k: logged refuse" || bad "orphan $k: log action '$(last_action)'"
done
# the false-zero line is named where the brief printed one, and only there
run "$(payload "$T/pos-4e61b0fe-L567.jsonl" s-zero)"
grep -q 'orphan-scan` line reads 0' <<<"$(reason)" && ok "false orphan-scan 0 is named" || bad "false orphan-scan 0 not named"
run "$(payload "$T/pos-ab7404aa-L724.jsonl" s-nozero)"
grep -q 'orphan-scan` line reads 0' <<<"$(reason)" && bad "ab7404aa (no line) wrongly told its line reads 0" || ok "a brief with no orphan-scan line is not told it read 0"
grep -q 'split a `settled` row' <<<"$(reason)" && grep -q 're-home' <<<"$(reason)" && ok "deny names both repairs (split, re-home)" \
  || bad "deny does not name the repairs"

# ── 2. every real negative is silent ─────────────────────────────────────────
for f in "$T"/neg-*.jsonl; do
  k=$(basename "$f" .jsonl)
  run "$(payload "$f" "s-$k")"
  [[ $RC -eq 0 && -z "$OUT" ]] && ok "negative $k: silent" || bad "negative $k: rc=$RC out=${OUT:0:160}"
done
# CONFIRM / non-mini widgets are not even logged (skip happens before the log)
n_before=$(wc -l < "$DHX_MINI_ORPHAN_LOG")
run "$(payload "$T/neg-c683f175-L1940.jsonl" s-skip)"; run "$(payload "$T/neg-abb28d0c-L313.jsonl" s-skip)"
[[ $(wc -l < "$DHX_MINI_ORPHAN_LOG") -eq $n_before ]] && ok "no-F widgets (CONFIRM, Q-numbered) are not logged" \
  || bad "no-F widgets were logged"

# ── 3. refuse once per widget; a reworded widget is checked afresh; cap per turn ─
P=$(payload "$T/pos-ec2b212b-L2431.jsonl" s-once)
run "$P"; denied && ok "once: first ask denied" || bad "once: first ask not denied"
run "$P"; [[ -z "$OUT" && "$(last_action)" == allow-after-refusal ]] && ok "once: identical re-ask allowed, logged allow-after-refusal" \
  || bad "once: identical re-ask out=${OUT:0:120} action=$(last_action)"
for n in 1 2 3; do
  run "$(payload "$T/pos-ec2b212b-L2431.jsonl" s-cap ".questions[0].question |= . + \" v$n\"")"
  A[$n]="$(last_action):$(denied && echo deny || echo silent)"
done
[[ "${A[1]}" == refuse:deny && "${A[2]}" == refuse:deny && "${A[3]}" == allow-turn-cap:silent ]] \
  && ok "cap: two rewordings denied, the third allowed (allow-turn-cap)" || bad "cap: got ${A[1]} ${A[2]} ${A[3]}"
# a different session is a different widget
run "$(payload "$T/pos-ec2b212b-L2431.jsonl" s-once-other)"; denied && ok "once is keyed per session" || bad "other session not denied"

# ── 4. no sweep in the turn: refused once, only when the widget's entry is on disk ─
NS="$T/nosweep.jsonl"
{ echo '{"type":"user","uuid":"u-ns","message":{"role":"user","content":"[operator prompt elided]"}}'
  echo '{"type":"assistant","message":{"role":"assistant","id":"m1","content":[{"type":"tool_use","id":"toolu_ns1","name":"AskUserQuestion","input":{"questions":[{"question":"F1 · Which? Basis: x → a. Call: yours.","header":"H","options":[{"label":"a","description":"a"},{"label":"b","description":"b"}],"multiSelect":false}]}}]}}'
} > "$NS"
run "$(payload "$NS" s-ns)"
denied && grep -q 'no assumption sweep' <<<"$(reason)" && ok "nosweep: denied, says no sweep" || bad "nosweep: out=${OUT:0:160}"
run "$(payload "$NS" s-ns-gone "." toolu_not_on_disk)"
[[ -z "$OUT" ]] && grep -q 'not on disk' <<<"$(tail -n 1 "$DHX_MINI_ORPHAN_LOG")" && ok "nosweep, widget entry never on disk: allowed and logged (HP-090)" \
  || bad "nosweep with entry absent: out=${OUT:0:160}"
run "$(payload "$T/pos-11d2b593-L1983.jsonl" s-gone "." toolu_not_on_disk)"
[[ -z "$OUT" ]] && ok "orphan, widget entry never on disk: allowed (never judge an unseen sweep)" || bad "orphan with entry absent was denied"

# ── 4b. timeout diagnostics: the record says what was on disk; a detached watcher logs the landing ─
LATE="$T/late.jsonl"; head -n -1 "$T/pos-ec2b212b-L2431.jsonl" > "$LATE"
P=$(payload "$T/pos-ec2b212b-L2431.jsonl" s-late | jq -c --arg p "$LATE" '.transcript_path=$p')
OUT=$(DHX_MINI_ORPHAN_WATCH_S=3 bash "$HOOK" <<<"$P" 2>/dev/null)
tail -n 1 "$T/pos-ec2b212b-L2431.jsonl" >> "$LATE"
REC=$(grep '"session_id": "s-late"' "$DHX_MINI_ORPHAN_LOG" | grep -v '"watch"' | tail -n 1)
[[ -z "$OUT" ]] && jq -e '.diag.at_entry.size > 0 and .diag.at_giveup.last.type == "assistant" and .waited_ms >= 250' >/dev/null 2>&1 <<<"$REC" \
  && ok "timeout: allowed, record carries diag (size, last entry) and waited_ms" || bad "timeout diag: out=${OUT:0:80} rec=${REC:0:200}"
P=$(payload "$T/pos-ec2b212b-L2431.jsonl" s-never "." toolu_never_lands)
DHX_MINI_ORPHAN_WATCH_S=1 bash "$HOOK" <<<"$P" >/dev/null 2>&1
for _ in $(seq 1 40); do [[ $(grep '"action": "watch"' "$DHX_MINI_ORPHAN_LOG" | grep -c '"s-never"') -ge 1 ]] && break; sleep 0.1; done
W1=$(grep '"action": "watch"' "$DHX_MINI_ORPHAN_LOG" | grep '"s-late"' | tail -n 1)
W2=$(grep '"action": "watch"' "$DHX_MINI_ORPHAN_LOG" | grep '"s-never"' | tail -n 1)
jq -e '.landed_ms != null and .landed_ms < 3000' >/dev/null 2>&1 <<<"$W1" && ok "watcher logs landed_ms for an entry that lands after the hook" || bad "watcher landed: ${W1:0:200}"
jq -e '.landed_ms == null' >/dev/null 2>&1 <<<"$W2" && ok "watcher logs landed_ms null for an entry that never lands" || bad "watcher never: ${W2:0:200}"
P=$(payload "$T/pos-11d2b593-L1983.jsonl" s-ontime)
bash "$HOOK" <<<"$P" >/dev/null 2>&1
jq -e '.waited_ms != null and (has("diag") | not)' >/dev/null 2>&1 <<<"$(tail -n 1 "$DHX_MINI_ORPHAN_LOG")" \
  && ok "an entry already on disk: waited_ms logged, no diag" || bad "on-time record: $(tail -n 1 "$DHX_MINI_ORPHAN_LOG" | cut -c1-160)"

# ── 5. parser rules the corpus depends on, on synthetic sweeps ───────────────
synth() { # $1 file  $2 sweep text  → transcript ending in an F1+F2+F3 widget
  jq -nc '{type:"user",uuid:"u",message:{role:"user",content:"x"}}' > "$1"
  jq -nc --arg t "$2" '{type:"assistant",message:{role:"assistant",id:"m",content:[{type:"text",text:$t}]}}' >> "$1"
  jq -nc '{type:"assistant",message:{role:"assistant",id:"m",content:[{type:"tool_use",id:"toolu_s",name:"AskUserQuestion",
    input:{questions:[{question:"F1 · a"},{question:"F2 · b"},{question:"F3 · c"}]}}]}}' >> "$1"
}
synth "$T/wrap.jsonl" $'```\npremise         settled — x → F1\nlever           settled — one place; residual\n                → F2 (the wrapped tail)\ngeneralization  → F3\ntrigger         settled\ntopic-scope     settled\n```'
run "$(payload "$T/wrap.jsonl" s-wrap)"; [[ -z "$OUT" ]] && ok "a fork routed on a wrapped continuation line counts" || bad "wrapped row: out=${OUT:0:160}"
synth "$T/scanline.jsonl" $'premise         settled → F1\nlever           → F2\ngeneralization  settled\ntrigger         settled\ntopic-scope     settled\norphan-scan  F3 → lever (split)'
run "$(payload "$T/scanline.jsonl" s-scan)"; denied && grep -q 'F3 is on' <<<"$(reason)" && ok "the orphan-scan line itself never routes a fork" || bad "orphan-scan line routed F3"
for spell in '**orphan-scan** F3 → lever (split)' '- orphan-scan: F3 → lever (re-homed).'; do
  synth "$T/scanline2.jsonl" $'premise         settled → F1\nlever           → F2\ngeneralization  settled\ntrigger         settled\ntopic-scope     settled\n'"$spell"
  run "$(payload "$T/scanline2.jsonl" "s-scan-$spell")"
  denied && grep -q 'F3 is on' <<<"$(reason)" && ok "a decorated orphan-scan line never routes ($spell)" || bad "decorated orphan-scan line routed F3 ($spell)"
done
synth "$T/after.jsonl" $'premise         settled → F1\nlever           → F2\ngeneralization  settled\ntrigger         settled\ntopic-scope     settled\n\noption-set    F3: pass proposed x'
run "$(payload "$T/after.jsonl" s-after)"; denied && ok "an F-id after the sweep's blank line does not route (11d2b593 shape)" || bad "post-blank F3 counted"
synth "$T/notopic.jsonl" $'premise         settled → F1\nlever           → F2'
run "$(payload "$T/notopic.jsonl" s-notopic)"; [[ -z "$OUT" ]] && ok "a sweep with no topic-scope row is unparseable → allowed" || bad "truncated sweep denied"
synth "$T/latest.jsonl" $'premise         settled → F1\nlever → F2\ngeneralization → F3\ntrigger settled\ntopic-scope settled'
jq -nc --arg t $'premise         settled → F1\nlever → F2\ngeneralization settled\ntrigger settled\ntopic-scope settled' \
  '{type:"assistant",message:{role:"assistant",id:"m2",content:[{type:"text",text:$t}]}}' > "$T/l2"
{ head -n 2 "$T/latest.jsonl"; cat "$T/l2"; tail -n 1 "$T/latest.jsonl"; } > "$T/latest2.jsonl"
run "$(payload "$T/latest2.jsonl" s-latest)"; denied && grep -q 'F3 is on' <<<"$(reason)" && ok "the LATEST sweep of the turn is the one read" || bad "latest sweep: out=${OUT:0:160}"

# ── 6. fail open on bad input ────────────────────────────────────────────────
run 'not json'; [[ $RC -eq 0 && -z "$OUT" ]] && ok "bad stdin: silent exit 0" || bad "bad stdin: rc=$RC"
run "$(payload "$T/pos-11d2b593-L1983.jsonl" s-nofile | jq -c '.transcript_path="/nonexistent/x.jsonl"')"
[[ $RC -eq 0 && -z "$OUT" ]] && ok "missing transcript: silent exit 0" || bad "missing transcript: out=${OUT:0:120}"

# ── 7. the replay script runs the same parser to the same verdicts ───────────
R=$(python3 -I "$REPO/scripts/orphan-scan-replay.py" --since 2026-10-09T07:11 "$T"/pos-*.jsonl "$T"/neg-*.jsonl 2>&1 | head -n 1)
# 17, not the 13 fixture files: a turn ends only at a human message (a widget answer is a tool_result), so
# 84a6edae's turn holds three widgets, abb28d0c's three (F0, F1, then a Q-numbered skip),
# and neg-11d2b593-L1994 carries the orphaned L1983 widget it repairs (counted once,
# by tool_use id, with its pos- twin). 6 flagged = the six orphans.
[[ "$R" == "checked 17 flagged 6 (skip 2 nosweep 0 unparseable 0)" ]] && ok "replay over the fixtures: $R" || bad "replay: $R"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
