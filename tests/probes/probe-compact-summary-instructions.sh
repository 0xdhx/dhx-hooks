#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (fixture-only: mktemp state dirs via DHX_COMPACT_INSTR_STATE_DIR; reads the manifest
#                     and session-start.sh read-only; never touches ~/.cache/dhx/compact-instructions)
# probe-compact-summary-instructions.sh — hermetic regression probe for
# dhx/dhx-compact-summary-instructions.sh (PreCompact instruction + PostCompact sentinel log +
# session-start check). Backs docs/decisions.md 2026-09-25 D1 row and HP-067.
#
# What it pins (none of it needs a live CC — the live half, "does CC still hand PreCompact
# stdout to the summariser", is .inactive/probe-precompact-stdout-instructions.sh):
#   V-PRE     `pre` prints the exact instruction, exits 0; QW_CELL=1 or DHX_COMPACT_INSTR_OFF=1 print nothing.
#   V-INV     INVARIANT: the sentinel `pre` asks for is the one `post` detects — derived by
#             feeding pre's own output back as the summary, never by re-spelling the string here.
#   V-POST    `post` logs sentinel true/false from `compact_summary`, is silent, exits 0 on garbage.
#   V-CHECK   `check` is silent below 5 records and on any hit in the last 5; warns ONCE on five
#             misses; warns again only when a newer failing record lands.
#   V-OPTOUT  `post` tags rows optout:true under QW_CELL=1 / DHX_COMPACT_INSTR_OFF=1 (and still
#             writes them) and records the payload's identity fields + key list; `check` skips
#             optout rows both ways — seven opted-out misses after hits stay silent, and an
#             opted-out HIT does not rescue five real misses; one torn row drops only itself.
#   V-TRIM    the log is cut to 200 records once it passes 400.
#   V-EXIT    a half-saved script under the registered `2>/dev/null || true` wrapper exits 0 —
#             an exit 2 from a PreCompact hook would BLOCK the compaction.
#   V-WIRE    the manifest registers pre on PreCompact and post on PostCompact through that
#             wrapper; session-start.sh runs the check child.
#
# Run: bash tests/probes/probe-compact-summary-instructions.sh

set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$REPO/dhx/dhx-compact-summary-instructions.sh"
MANIFEST="$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json"
DISPATCH="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
SBX=$(mktemp -d "${TMPDIR:-/tmp}/probe-csi.XXXXXX")
trap 'rm -rf "$SBX"' EXIT
export DHX_COMPACT_INSTR_STATE_DIR="$SBX/state"
unset QW_CELL

pass=0; fail=0
chk() { if [ "$2" = "$3" ]; then echo "OK   $1"; pass=$((pass+1)); else echo "FAIL $1 — got [$2] want [$3]"; fail=$((fail+1)); fi; }

[ -f "$SCRIPT" ] || { echo "PROBE ERROR: $SCRIPT missing"; exit 2; }

# --- V-PRE ---
PRE=$(printf '{"hook_event_name":"PreCompact","trigger":"auto"}' | bash "$SCRIPT" pre); RC=$?
chk "V-PRE exit-0" "$RC" "0"
[ -n "$PRE" ] || { echo "PROBE ERROR: pre produced no output — every assertion below would be vacuous"; exit 2; }
WANT_PRE='Keep the exact commands, flags, file paths, schemas and config values the current step depends on verbatim in the summary.
Never refer to the analysis block: it is deleted before the summary is used, so copy anything you need from it into the summary.
End the summary with the line [dhx:precompact-v1] on its own.'
chk "V-PRE exact instruction text" "$PRE" "$WANT_PRE"
QW=$(printf '{}' | QW_CELL=1 bash "$SCRIPT" pre); RC=$?
chk "V-PRE QW_CELL=1 silent" "${QW:-<empty>}" "<empty>"
chk "V-PRE QW_CELL=1 exit-0" "$RC" "0"
OFF=$(printf '{}' | DHX_COMPACT_INSTR_OFF=1 bash "$SCRIPT" pre); RC=$?
chk "V-PRE DHX_COMPACT_INSTR_OFF=1 silent" "${OFF:-<empty>}" "<empty>"
chk "V-PRE DHX_COMPACT_INSTR_OFF=1 exit-0" "$RC" "0"
NOSTDIN=$(bash "$SCRIPT" pre </dev/null | wc -l)
chk "V-PRE no stdin still prints 3 lines" "$NOSTDIN" "3"

# --- V-INV: pre's own output, handed back as the summary, must register as a hit ---
SUMMARY_WITH=$(printf 'Summary:\n1. stuff\n%s\n' "$(printf '%s\n' "$PRE" | tail -n 1 | sed -E 's/^End the summary with the line (.*) on its own\.$/\1/')")
printf '%s' "$SUMMARY_WITH" | jq -Rs '{hook_event_name:"PostCompact",trigger:"manual",compact_summary:.}' \
  | bash "$SCRIPT" post
chk "V-INV sentinel pre asks for is the one post detects" "$(tail -n 1 "$SBX/state/log.jsonl" 2>/dev/null | jq -r '.sentinel')" "true"

# --- V-POST ---
OUT=$(printf '%s' '{"hook_event_name":"PostCompact","trigger":"auto","compact_summary":"Summary: nothing here"}' | bash "$SCRIPT" post); RC=$?
chk "V-POST stdout-empty" "${OUT:-<empty>}" "<empty>"
chk "V-POST exit-0" "$RC" "0"
chk "V-POST miss recorded" "$(tail -n 1 "$SBX/state/log.jsonl" | jq -c '{trigger,sentinel,has_summary}')" '{"trigger":"auto","sentinel":false,"has_summary":true}'
N0=$(wc -l < "$SBX/state/log.jsonl")
OUT=$(printf 'not json' | bash "$SCRIPT" post); RC=$?
chk "V-POST garbage stdin exit-0" "$RC" "0"
chk "V-POST garbage stdin writes nothing" "$(wc -l < "$SBX/state/log.jsonl")" "$N0"
OUT=$(printf '{"trigger":"manual"}' | bash "$SCRIPT" post); RC=$?
chk "V-POST absent summary → has_summary false" "$(tail -n 1 "$SBX/state/log.jsonl" | jq -c '{sentinel,has_summary}')" '{"sentinel":false,"has_summary":false}'

# --- V-CHECK ---
export DHX_COMPACT_INSTR_STATE_DIR="$SBX/check"; mkdir -p "$SBX/check"
miss() { printf '{"ts":%s,"trigger":"auto","sentinel":false,"has_summary":true}\n' "$1" >> "$SBX/check/log.jsonl"; }
hit()  { printf '{"ts":%s,"trigger":"auto","sentinel":true,"has_summary":true}\n'  "$1" >> "$SBX/check/log.jsonl"; }
for t in 1 2 3 4; do miss $t; done
chk "V-CHECK four misses → silent" "$(bash "$SCRIPT" check)" ""
hit 5; for t in 6 7 8 9; do miss $t; done
chk "V-CHECK a hit inside the last five → silent" "$(bash "$SCRIPT" check)" ""
miss 10
W=$(bash "$SCRIPT" check); RC=$?
chk "V-CHECK five misses → one warning line" "$(printf '%s\n' "$W" | grep -c '^⚠ compaction summaries: the last 5 lack \[dhx:precompact-v1\]')" "1"
chk "V-CHECK exit-0 when warning" "$RC" "0"
chk "V-CHECK same newest record → no repeat" "$(bash "$SCRIPT" check)" ""
miss 11
chk "V-CHECK newer failing record → warns again" "$(bash "$SCRIPT" check | grep -c '^⚠')" "1"
chk "V-CHECK no log → silent" "$(DHX_COMPACT_INSTR_STATE_DIR="$SBX/none" bash "$SCRIPT" check)" ""

# --- V-OPTOUT ---
export DHX_COMPACT_INSTR_STATE_DIR="$SBX/optout"; mkdir -p "$SBX/optout"
PAY='{"hook_event_name":"PostCompact","trigger":"manual","session_id":"S1","transcript_path":"/t/S1.jsonl","compact_summary":"x"}'
printf '%s' "$PAY" | bash "$SCRIPT" post
chk "V-OPTOUT default row optout:false" "$(tail -n 1 "$SBX/optout/log.jsonl" | jq -r '.optout')" "false"
chk "V-OPTOUT identity fields recorded" "$(tail -n 1 "$SBX/optout/log.jsonl" | jq -c '{session_id,transcript_path,agent_id}')" '{"session_id":"S1","transcript_path":"/t/S1.jsonl","agent_id":null}'
chk "V-OPTOUT payload key list recorded" "$(tail -n 1 "$SBX/optout/log.jsonl" | jq -c '.keys')" '["compact_summary","hook_event_name","session_id","transcript_path","trigger"]'
printf '%s' "$PAY" | DHX_COMPACT_INSTR_OFF=1 bash "$SCRIPT" post
chk "V-OPTOUT DHX_COMPACT_INSTR_OFF=1 row written, optout:true" "$(tail -n 1 "$SBX/optout/log.jsonl" | jq -c '{sentinel,optout}')" '{"sentinel":false,"optout":true}'
printf '%s' "$PAY" | QW_CELL=1 bash "$SCRIPT" post
chk "V-OPTOUT QW_CELL=1 row optout:true" "$(tail -n 1 "$SBX/optout/log.jsonl" | jq -r '.optout')" "true"
: > "$SBX/optout/log.jsonl"; rm -f "$SBX/optout/warned"
ohit()  { printf '{"ts":%s,"trigger":"manual","sentinel":true,"has_summary":true,"optout":true}\n'  "$1" >> "$SBX/optout/log.jsonl"; }
omiss() { printf '{"ts":%s,"trigger":"manual","sentinel":false,"has_summary":true,"optout":true}\n' "$1" >> "$SBX/optout/log.jsonl"; }
rmiss() { printf '{"ts":%s,"trigger":"auto","sentinel":false,"has_summary":true,"optout":false}\n' "$1" >> "$SBX/optout/log.jsonl"; }
rhit()  { printf '{"ts":%s,"trigger":"auto","sentinel":true,"has_summary":true,"optout":false}\n'  "$1" >> "$SBX/optout/log.jsonl"; }
for t in 1 2 3 4 5; do rhit $t; done; for t in 6 7 8 9 10 11 12; do omiss $t; done
chk "V-OPTOUT seven opted-out misses after hits → silent" "$(bash "$SCRIPT" check)" ""
rmiss 13; rmiss 14; ohit 15; rmiss 16; rmiss 17; rmiss 18
chk "V-OPTOUT an opted-out hit does not rescue five real misses" "$(bash "$SCRIPT" check | grep -c '^⚠')" "1"
: > "$SBX/optout/log.jsonl"; rm -f "$SBX/optout/warned"
for t in 1 2 3 4; do rmiss $t; done; printf '{"ts":5,"trig\n' >> "$SBX/optout/log.jsonl"; rmiss 6
chk "V-OPTOUT a torn row drops only itself" "$(bash "$SCRIPT" check | grep -c '^⚠')" "1"

# --- V-TRIM ---
export DHX_COMPACT_INSTR_STATE_DIR="$SBX/trim"; mkdir -p "$SBX/trim"
for t in $(seq 1 400); do printf '{"ts":%s,"trigger":"auto","sentinel":true,"has_summary":true}\n' "$t"; done > "$SBX/trim/log.jsonl"
printf '{"trigger":"auto","compact_summary":"x"}' | bash "$SCRIPT" post
chk "V-TRIM 401 records → 200" "$(wc -l < "$SBX/trim/log.jsonl")" "200"
chk "V-TRIM keeps the newest" "$(tail -n 1 "$SBX/trim/log.jsonl" | jq -r '.has_summary')" "true"

# --- V-EXIT: half-saved script under the registered wrapper ---
head -c 400 "$SCRIPT" > "$SBX/half.sh"; printf '\ncase "$1" in\n  pre) printf x\n' >> "$SBX/half.sh"
bash -c "bash \"$SBX/half.sh\" pre 2>/dev/null || true" </dev/null >/dev/null; RC=$?
chk "V-EXIT truncated script under wrapper exits 0" "$RC" "0"

# --- V-WIRE ---
PRE_CMD=$(jq -r '[.hooks.PreCompact[].hooks[].command | select(test("dhx-compact-summary-instructions"))] | .[0] // ""' "$MANIFEST")
POST_CMD=$(jq -r '[.hooks.PostCompact[]?.hooks[].command | select(test("dhx-compact-summary-instructions"))] | .[0] // ""' "$MANIFEST")
chk "V-WIRE PreCompact registers pre via wrapper" "$PRE_CMD" 'bash "$HOME/.claude/hooks/dhx-compact-summary-instructions.sh" pre 2>/dev/null || true'
chk "V-WIRE PostCompact registers post via wrapper" "$POST_CMD" 'bash "$HOME/.claude/hooks/dhx-compact-summary-instructions.sh" post 2>/dev/null || true'
chk "V-WIRE PreCompact entry is matcher-less (manual+auto)" "$(jq -r '[.hooks.PreCompact[] | select(any(.hooks[]; .command | test("dhx-compact-summary-instructions"))) | has("matcher")] | .[0]' "$MANIFEST")" "false"
chk "V-WIRE session-start runs the check child" "$(grep -c '_dhx_child compact-instructions-check bash /home/dhx/.claude/hooks/dhx-compact-summary-instructions.sh check' "$DISPATCH")" "1"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
