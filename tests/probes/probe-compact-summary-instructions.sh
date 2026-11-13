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
#   V-CLASS   `classify` labels rows main / subagent / unknown / ambiguous from fixture transcripts —
#             including a boundary timestamped after post's truncated second, and a row with no
#             transcript_path via the projects-root fallback — and never writes the log. A row with
#             a non-empty agent_id (CC 2.1.323+) is subagent with no boundary in reach; an empty
#             agent_id, or agent_type alone (a main thread run as an agent), still takes the join.
#   V-CLASS-MOVE  a transcript moved by EnterWorktree / ExitWorktree (payload path absent, or a
#             bridge-session stub) is found in its sibling project dir; one boundary seen in two
#             copies, or one file reached twice through a symlinked root, is not ambiguous; two
#             uuid-less boundaries in the same second and side stay ambiguous.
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
[[ -n "$SBX" && -d "$SBX" ]] || { echo "FAIL fixture setup: mktemp -d failed for SBX (TMPDIR='${TMPDIR-}')"; exit 1; }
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
WANT_PRE='Never refer to the analysis block: it is deleted before the summary is used, so copy anything you need from it into the summary.
End the summary with the line [dhx:precompact-v2] on its own.'
chk "V-PRE exact instruction text" "$PRE" "$WANT_PRE"
QW=$(printf '{}' | QW_CELL=1 bash "$SCRIPT" pre); RC=$?
chk "V-PRE QW_CELL=1 silent" "${QW:-<empty>}" "<empty>"
chk "V-PRE QW_CELL=1 exit-0" "$RC" "0"
OFF=$(printf '{}' | DHX_COMPACT_INSTR_OFF=1 bash "$SCRIPT" pre); RC=$?
chk "V-PRE DHX_COMPACT_INSTR_OFF=1 silent" "${OFF:-<empty>}" "<empty>"
chk "V-PRE DHX_COMPACT_INSTR_OFF=1 exit-0" "$RC" "0"
NOSTDIN=$(bash "$SCRIPT" pre </dev/null | wc -l)
chk "V-PRE no stdin still prints 2 lines" "$NOSTDIN" "2"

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
chk "V-CHECK five misses → one warning line" "$(printf '%s\n' "$W" | grep -c '^⚠ compaction summaries: the last 5 lack \[dhx:precompact-v2\]')" "1"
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

# --- V-CLASS: read-side main/subagent labelling from the transcripts' compact_boundary rows ---
export DHX_COMPACT_INSTR_STATE_DIR="$SBX/class" DHX_COMPACT_PROJECTS_DIR="$SBX/proj"
mkdir -p "$SBX/class" "$SBX/proj/p1/S1/subagents" || { echo "FAIL fixture setup: V-CLASS dirs"; exit 1; }
T0=$(( $(date +%s) - 1000 ))
bnd() { printf '{"type":"system","subtype":"compact_boundary","timestamp":"%s","isSidechain":%s}\n' "$(date -u -d "@$1" +%Y-%m-%dT%H:%M:%S).600Z" "$2"; }
MAIN="$SBX/proj/p1/S1.jsonl"; SUB="$SBX/proj/p1/S1/subagents/agent-x.jsonl"
{ bnd "$T0" false; bnd $((T0+200)) false; bnd $((T0+300)) false; } > "$MAIN"
{ bnd $((T0+100)) true; bnd $((T0+302)) true; } > "$SUB"
[ -s "$MAIN" ] && [ -s "$SUB" ] || { echo "FAIL fixture setup: V-CLASS transcripts"; exit 1; }
row() { printf '{"ts":%s,"trigger":"auto","sentinel":true,"has_summary":true,"optout":false,"session_id":"S1","transcript_path":"%s","id":"%s"}\n' "$1" "$MAIN" "$2"; }
{ row $((T0+1)) A; row $((T0+102)) B; row $((T0+199)) C; row $((T0+500)) D; row $((T0+303)) E
  printf '{"ts":%s,"trigger":"manual","sentinel":false,"has_summary":true,"id":"F"}\n' $((T0+2))
  printf '{"ts":%s,"trigger":"auto","sentinel":true,"session_id":"S1","transcript_path":"%s","agent_id":"a5fd3b6a","agent_type":"general-purpose","id":"P"}\n' $((T0+500)) "$MAIN"
  printf '{"ts":%s,"trigger":"auto","sentinel":true,"session_id":"S1","transcript_path":"%s","agent_id":"","id":"Q"}\n' $((T0+500)) "$MAIN"
  printf '{"ts":%s,"trigger":"auto","sentinel":true,"session_id":"S1","transcript_path":"%s","agent_id":null,"agent_type":"assumption-auditor","id":"R"}\n' $((T0+1)) "$MAIN"
  printf '{"ts":1,"trig\n'; } > "$SBX/class/log.jsonl"
SUM0=$(sha256sum < "$SBX/class/log.jsonl")
COUT=$(bash "$SCRIPT" classify); RC=$?
cls() { printf '%s\n' "$COUT" | jq -r --arg i "$1" 'select(.id == $i) | .class'; }
chk "V-CLASS exit-0" "$RC" "0"
chk "V-CLASS main-session boundary → main" "$(cls A)" "main"
chk "V-CLASS boundary in subagents/ (isSidechain) → subagent" "$(cls B)" "subagent"
chk "V-CLASS boundary timestamped after post's truncated second → still found" "$(cls C)" "main"
chk "V-CLASS no boundary in window → unknown" "$(cls D)" "unknown"
chk "V-CLASS two boundaries in window → ambiguous" "$(cls E)" "ambiguous"
chk "V-CLASS row without transcript_path → projects-root fallback" "$(cls F)" "main"
chk "V-CLASS non-empty agent_id → subagent, no boundary needed" "$(cls P)" "subagent"
chk "V-CLASS empty agent_id → transcript join (here: unknown)" "$(cls Q)" "unknown"
chk "V-CLASS agent_type without agent_id → transcript join (here: main)" "$(cls R)" "main"
chk "V-CLASS torn row skipped, the rest printed" "$(printf '%s\n' "$COUT" | grep -c .)" "9"
chk "V-CLASS never writes the log" "$(sha256sum < "$SBX/class/log.jsonl")" "$SUM0"

# --- V-CLASS-MOVE: EnterWorktree / ExitWorktree move a transcript (and its subagents/) to the new
# cwd's project dir; the payload's transcript_path keeps the launch-time dir, now absent or a
# one-row bridge-session stub. classify searches every same-named copy, reads each file once by
# realpath, and merges boundary rows only by uuid — a uuid-less row is never merged. ---
export DHX_COMPACT_INSTR_STATE_DIR="$SBX/mv" DHX_COMPACT_PROJECTS_DIR="$SBX/mvproj"
MV="$SBX/mvproj"
mkdir -p "$SBX/mv" "$MV/prim" "$MV/lane/S2/subagents" "$MV/other" || { echo "FAIL fixture setup: V-CLASS-MOVE dirs"; exit 1; }
ln -s "$MV" "$SBX/alias" || { echo "FAIL fixture setup: V-CLASS-MOVE alias"; exit 1; }
bndu() { printf '{"type":"system","subtype":"compact_boundary","uuid":"%s","timestamp":"%s","isSidechain":%s}\n' "$3" "$(date -u -d "@$1" +%Y-%m-%dT%H:%M:%S).600Z" "$2"; }
bnd "$T0" false > "$MV/lane/S2.jsonl"                                   # G: moved, $tp absent
bnd $((T0+100)) true > "$MV/lane/S2/subagents/agent-y.jsonl"            # H: moved subagents/
printf '{"type":"bridge-session","sessionId":"S3"}\n' > "$MV/prim/S3.jsonl"   # I: stub at $tp
bnd $((T0+200)) false > "$MV/lane/S3.jsonl"
bndu $((T0+300)) false U4 > "$MV/prim/S4.jsonl"; cp "$MV/prim/S4.jsonl" "$MV/lane/S4.jsonl"   # J: one uuid, two copies
bnd $((T0+400)) false > "$MV/prim/S5.jsonl"; bnd $((T0+400)) false > "$MV/lane/S5.jsonl"      # K: uuid-less, two copies
bnd $((T0+500)) false > "$MV/other/X.jsonl"; bnd $((T0+500)) false > "$MV/other/Y.jsonl"      # L: uuid-less, no-path fallback
bnd $((T0+600)) false > "$MV/lane/S7.jsonl"                             # N: $tp through a symlinked root
for f in "$MV/lane/S2.jsonl" "$MV/prim/S3.jsonl" "$MV/prim/S4.jsonl" "$MV/prim/S5.jsonl" "$MV/other/X.jsonl" "$MV/lane/S7.jsonl"; do
  [ -s "$f" ] || { echo "FAIL fixture setup: V-CLASS-MOVE $f"; exit 1; }
done
mrow() { printf '{"ts":%s,"trigger":"manual","sentinel":true,"has_summary":true,"optout":false,"session_id":"%s","transcript_path":"%s","id":"%s"}\n' "$1" "$2" "$3" "$4"; }
{ mrow $((T0+1)) S2 "$MV/prim/S2.jsonl" G; mrow $((T0+101)) S2 "$MV/prim/S2.jsonl" H
  mrow $((T0+201)) S3 "$MV/prim/S3.jsonl" I; mrow $((T0+301)) S4 "$MV/prim/S4.jsonl" J
  mrow $((T0+401)) S5 "$MV/prim/S5.jsonl" K
  printf '{"ts":%s,"trigger":"manual","sentinel":true,"has_summary":true,"id":"L"}\n' $((T0+501))
  mrow $((T0+601)) S7 "$SBX/alias/lane/S7.jsonl" N; } > "$SBX/mv/log.jsonl"
MOUT=$(bash "$SCRIPT" classify)
mcls() { printf '%s\n' "$MOUT" | jq -r --arg i "$1" 'select(.id == $i) | .class'; }
chk "V-CLASS-MOVE transcript moved, \$tp absent → found in sibling dir" "$(mcls G)" "main"
chk "V-CLASS-MOVE subagents/ moved with it → subagent" "$(mcls H)" "subagent"
chk "V-CLASS-MOVE \$tp a bridge-session stub → real copy found" "$(mcls I)" "main"
chk "V-CLASS-MOVE one uuid in two copies → main, not ambiguous" "$(mcls J)" "main"
chk "V-CLASS-MOVE two uuid-less boundaries, same second+side → stay ambiguous" "$(mcls K)" "ambiguous"
chk "V-CLASS-MOVE no-path fallback, two uuid-less boundaries → stay ambiguous" "$(mcls L)" "ambiguous"
chk "V-CLASS-MOVE \$tp via a symlinked root, same file globbed → read once" "$(mcls N)" "main"
unset DHX_COMPACT_PROJECTS_DIR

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
