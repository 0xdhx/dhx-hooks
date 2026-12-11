#!/usr/bin/env bash
# probe-cc-leak-check-wording-pin.sh
#
# Backs the docs/decisions.md 2026-10-28 row for scripts/verify-cc-leak-check-wording.sh: the pin over
# the Claude Code code regions dhx/dhx-agent-leak-check.sh's live_background_work reads.
#
# Invariants:
#   - the whole literal set of each region is compared, so a reworded literal AND a literal ADDED
#     beside the pinned ones both red, each naming its region;
#   - a region that cannot be read (anchor gone) or a structural field gone is EMPTY / drift, exit 2,
#     never a pass; --print refuses to write a baseline from such a snapshot;
#   - identical bundle copies are one site, a copy that differs is a drift, build-hashed chunk paths
#     never are, and a hit outside lexable source (the binary's string pool) is skipped;
#   - the cache holds the snapshot, never the verdict: a drift re-reports on the cached run;
#   - the banner hook dhx/dhx-cc-wording-banner.sh is registered on SessionStart, turns a drift
#     into a systemMessage and is silent on a match.
#
# Not here since 2026-11-26: the committed baseline against the INSTALLED build (cell [14] until then).
# It is tests/probes/probe-cc-leak-check-wording-live.sh, LIVE_RUNTIME: yes (docs/decisions.md 2026-11-26
# installed-build-cells row): a Claude Code update flipped it with the repo unchanged, which
# in the hermetic tier held back delivery of every later commit. Every cell left here reads synthetic
# files only.
#
# The fixture is a JavaScript module this probe writes itself around the anchor literals — the
# shapes of CC 2.1.312's four regions, none of its code — placed between NULs the way a Bun
# executable stores a module.
#
# Run: bash tests/probes/probe-cc-leak-check-wording-pin.sh
#
# SAFE_FOR_LIVE: yes   (every cell reads synthetic files under mktemp, with baseline and cache
#                       redirected there)
# RUNTIME: ~6s
#
# CC-STDERR-EXEMPT: no Claude Code process is invoked; the installed binary is read as bytes by
#   scripts/lib/cc-region-literals.js. Convention: tests/probes/README.md § "A classifier's INPUT is a
#   surface too".

set -uo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
PIN="$REPO/scripts/verify-cc-leak-check-wording.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/probe-lcw.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

PASSED=0 FAILED=0
ck() {  # <rc: 0 = pass> <label>
  if [ "$1" -eq 0 ]; then echo "OK   $2"; PASSED=$((PASSED + 1)); else echo "FAIL $2"; FAILED=$((FAILED + 1)); fi
}

module() {   # the fixture: three chunks as a Bun executable stores them; sed edits below doctor it
  cat <<'JS'
// @bun
var tu="task-notification",TN="task-id",A4="tool-use-id";var yw="status",s_="summary",u1="note";export{tu,TN,A4,yw,s_,u1};
JS
  printf '\0'
  cat <<'JS'
// @bun
import{tu,TN,yw}from"/$bunfs/root/chunk-c0n57abc.js";function Di({taskId:e,status:i,summary:t,body:u}){let d=[[TN,e],[yw,i]],o=`<${tu}>`;for(let[a,T]of d)if(T)o+=`
<${a}>${T}</${a}>`;return`${o}${u??""}
</${tu}>`}export{Di};
JS
  printf '\0'
  cat <<'JS'
// @bun
import{u1}from"/$bunfs/root/chunk-c0n57abc.js";import{Di}from"/$bunfs/root/chunk-5e71a112.js";
var pre=1;function zA({backgroundTaskId:e,outputPath:n,backgroundedByUser:r,timedOutAfterMs:y}){let Q=r?`Command was manually backgrounded by user with ID: ${e}. Output is being written to: ${n}.`:y!==void 0?`Command timed out and was moved to the background (ID: ${e}). Output is being written to: ${n}.`:`Command running in background with ID: ${e}. Output is being written to: ${n}.`;return Q+"You will be notified when it completes."}
function zB({taskId:e,status:s,pending:p}){let St=s==="completed"&&p,ht=St?"is waiting on its own background work":"stopped",pn=St?"This agent stopped with background work of its own still running.":"A task-notification fires each time this agent stops with no live background children.",mo=p>1?" The agent is being resumed with them and will notify again.":"";return Di({taskId:e,status:s,summary:ht,body:`
<${u1}>${pn}${mo}</${u1}>`})}
var zC={name:"Agent",mapToolResultToToolResultBlockParam(n,e){if(n.status==="async_launched"){let f=`Async agent launched successfully. agentId: ${n.agentId}`;return{tool_use_id:e,content:[{type:"text",text:f}]}}return{tool_use_id:e,content:"done"}}};
function zR(n){return`Resuming agent ${n}`}async function zD(n,a){let F=await import("/$bunfs/root/chunk-ab12cd34.js");if(a)return{data:{success:!1,message:`${n.agentName} is already being resumed, so this message was not delivered.`}};return F?{data:{success:!0,message:zR(n.agentName),resumedAgentId:n.agentId}}:{data:{success:!1}}}
var Mi={kind:"task-notification"},xi={kind:"task-notification",producer:"session-task"};function zE(e){return e?.kind==="task-notification"?{...e,producer:"session-task"}:e}
function zF(e,n){q.push({value:e,origin:{kind:"task-notification",producer:"session-task"}})}
function zG(e,n,r){let t=e??(n==="task-notification"?{kind:"task-notification"}:void 0);return r!==void 0&&t?{...t,runId:r}:t}var Ra=(e)=>e.mode==="task-notification"?{kind:"task-notification"}:void 0;
function zH(e){return{uuid:e.uuid,origin:zG(e.origin,e.mode,e.runId)}}function zI(e){return{isAsync:!0,status:"async_launched",agentId:e}}
JS
}
build() {   # <out> [copies]: a string-pool-like segment holding an anchor, then N copies of the chunks
  local out=$1 n=${2:-1} i
  { printf '\001\002\177 is already being resumed, so this message was not delivered.\003\004'; for ((i = 0; i < n; i++)); do printf '\0'; cat "$out.js"; done; printf '\0'; } > "$out"
}
run() {   # <binary>: rc and stderr of the pin against the probe baseline and cache
  ERR=$(CC_LCW_BASELINE="$TMP/base.txt" CC_LCW_CACHE_DIR="$TMP/cache" bash "$PIN" --binary "$1" 2>&1 >/dev/null); RC=$?
}

module > "$TMP/good.js"; build "$TMP/good" 2
CC_LCW_CACHE_DIR="$TMP/cache" bash "$PIN" --print --binary "$TMP/good" > "$TMP/base.txt" 2>"$TMP/print.err"
grep -q '^lit bash-background-renderer ' "$TMP/base.txt" && grep -q '^field sendmessage-resume resumedAgentId$' "$TMP/base.txt" \
  && grep -q '^const notification-serializer "task-id"$' "$TMP/base.txt" && [ "$(grep -c '^site origin-' "$TMP/base.txt")" -eq 5 ] \
  && grep -q '^caller origin-merge ' "$TMP/base.txt" && grep -q '^count field-sites ' "$TMP/base.txt" && ! grep -qE '^empty | ABSENT$' "$TMP/base.txt"
ck $? "[1] --print writes a baseline holding every region's literals, fields and constants, the origin sites, callers and field counts"

run "$TMP/good"; [ "$RC" -eq 0 ] && [ -z "$ERR" ]; ck $? "[2] the fixture matches its own baseline, silently (rc=$RC)"

doctor() {   # <name> <sed program> [copies]
  sed -e "$2" "$TMP/good.js" > "$TMP/$1.js"; build "$TMP/$1" "${3:-1}"
}
doctor reword 's/Command running in background with ID/Command now running in background with ID/'
run "$TMP/reword"; [ "$RC" -eq 1 ] && grep -q 'DRIFT .*region(s) bash-background-renderer ' <<<"$ERR"
ck $? "[3] a reworded launch template is a drift naming bash-background-renderer (rc=$RC)"

doctor added 's/:y!==void 0?/:r===2?`Command was paused (ID: ${e}).`:y!==void 0?/'
run "$TMP/added"; [ "$RC" -eq 1 ] && grep -q 'region(s) bash-background-renderer ' <<<"$ERR" && grep -q '^    + lit bash-background-renderer "`Command was paused' <<<"$ERR"
ck $? "[4] a launch template ADDED beside the pinned ones is a drift, the new line shown (rc=$RC)"

doctor note 's/will notify again/will report again/'
run "$TMP/note"; [ "$RC" -eq 1 ] && grep -q 'region(s) agent-notification-builder ' <<<"$ERR"
ck $? "[5] a reworded interim note is a drift naming agent-notification-builder (rc=$RC)"

doctor anchor 's/A task-notification fires each time this agent/A notification fires whenever this agent/'
run "$TMP/anchor"; [ "$RC" -eq 2 ] && grep -q 'EMPTY EXTRACTION .*agent-notification-builder' <<<"$ERR"
ck $? "[6] an anchor removed is EMPTY (exit 2) naming agent-notification-builder, never a pass (rc=$RC)"

doctor field 's/agentId: ${n.agentId}`/agentRef: ${n.agentRef}`/'
run "$TMP/field"; [ "$RC" -eq 1 ] && grep -q 'DRIFT .*async-agent-launch-result.* no longer hold a field' <<<"$ERR" && grep -q 'field async-agent-launch-result agentId ABSENT' <<<"$ERR"
ck $? "[7] a structural field gone from its region is a drift naming the field, never a pass (rc=$RC)"

doctor tag 's/u1="note"/u1="memo"/'
run "$TMP/tag"; [ "$RC" -eq 1 ] && grep -q 'agent-notification-builder' <<<"$ERR" && grep -q 'const agent-notification-builder "note" ABSENT' <<<"$ERR"
ck $? "[7b] the <note> tag constant renamed outside the builder is a drift naming the builder (rc=$RC)"

doctor ser 's/let d=\[\[TN,e\],\[yw,i\]\]/let d=[[TN,e],[s_,i]]/'
run "$TMP/ser"; [ "$RC" -eq 1 ] && grep -q 'notification-serializer' <<<"$ERR" && grep -q 'const notification-serializer "status" ABSENT' <<<"$ERR"
ck $? "[7c] the serializer no longer writing the status tag is a drift naming the serializer (rc=$RC)"

doctor origin 's/xi={kind:"task-notification",producer:"session-task"}/xi={kind:"task-event",producer:"session-task"}/'
run "$TMP/origin"; [ "$RC" -eq 1 ] && grep -q 'origin-session-task' <<<"$ERR"
ck $? "[7d] one origin site changed while another identical one stays is a drift naming the inventory (rc=$RC)"

doctor merge 's/n==="task-notification"?{kind:"task-notification"}:void 0);return r!==void 0&&t?{...t,runId:r}:t/n==="task-notification"?{kind:"task-notification"}:void 0);return t/'
run "$TMP/merge"; [ "$RC" -eq 1 ] && grep -q 'origin-merge' <<<"$ERR"
ck $? "[7e] a changed origin merge (runId no longer added) is a drift naming it (rc=$RC)"

doctor caller 's/origin:zG(e.origin,e.mode,e.runId)/origin:zG(e.origin,e.mode)/'
run "$TMP/caller"; [ "$RC" -eq 1 ] && grep -q '^    - caller origin-merge ' <<<"$ERR"
ck $? "[7g] a merge call site that stops passing the runId is a drift naming the merge (rc=$RC)"

doctor producer 's/status:"async_launched",agentId:e/status:"queued",agentId:e/'
run "$TMP/producer"; [ "$RC" -ne 0 ] && grep -q 'field-sites' <<<"$ERR"
ck $? "[7h] a producer that stops setting a launch field the hook reads is not a pass (rc=$RC)"

doctor launchonly 's/You will be notified when it completes./You will hear when it completes./'
run "$TMP/launchonly"; [ "$RC" -eq 1 ] && grep -q "launch wording only" <<<"$ERR"
ck $? "[7f] a drift in launch wording alone says the launch rules do not read it (rc=$RC)"

doctor chunk 's/chunk-ab12cd34/chunk-zz99yy88/' 2
run "$TMP/chunk"; [ "$RC" -eq 0 ]; ck $? "[8] a renamed build-hashed chunk path is not a drift (rc=$RC)"

{ printf '\0'; cat "$TMP/good.js"; printf '\0'; cat "$TMP/reword.js"; printf '\0'; } > "$TMP/split"
run "$TMP/split"; [ "$RC" -eq 1 ] && grep -q 'bash-background-renderer' <<<"$ERR"
ck $? "[9] two bundle copies that disagree are a drift (rc=$RC)"

out=$(CC_LCW_CACHE_DIR="$TMP/cache" bash "$PIN" --print --binary "$TMP/anchor" 2>&1 >/dev/null); rc=$?
[ "$rc" -eq 2 ] && grep -q 'nothing printed' <<<"$out"; ck $? "[10] --print refuses a snapshot with an EMPTY region (rc=$rc)"

run "$TMP/reword"; n1=$(find "$TMP/cache" -name '*.snap' | wc -l); run "$TMP/reword"
[ "$RC" -eq 1 ] && [ "$n1" -ge 1 ]; ck $? "[11] the cached snapshot still re-reports the drift on the next run (rc=$RC, entries=$n1)"
n2=$(find "$TMP/cache" -name '*.snap' | wc -l); run "$TMP/anchor"; n3=$(find "$TMP/cache" -name '*.snap' | wc -l)
[ "$n3" -eq "$n2" ]; ck $? "[12] an EMPTY snapshot is never cached ($n2 → $n3 entries)"

jq -e '[.hooks.SessionStart[].hooks[].command] | any(test("/\\.claude/hooks/dhx-cc-wording-banner\\.sh"))' "$REPO/dhx-plugin/plugins/dhx/hooks/hooks.json" >/dev/null 2>&1 \
  && grep -qF 'PIN="$ROOT/scripts/verify-cc-leak-check-wording.sh"' "$REPO/dhx/dhx-cc-wording-banner.sh" \
  && grep -qF 'bash "$PIN" --banner' "$REPO/dhx/dhx-cc-wording-banner.sh"
ck $? "[13] the banner hook is registered on SessionStart and runs the pin with --banner"
out=$(echo '{}' | CC_LCW_BASELINE="$TMP/base.txt" CC_LCW_CACHE_DIR="$TMP/cache" CLAUDE_CODE_EXECPATH="$TMP/note" bash "$REPO/dhx/dhx-cc-wording-banner.sh" 2>/dev/null); rc=$?
[ "$rc" -eq 0 ] && jq -e '.systemMessage | test("DRIFT on CC note") and test("agent-notification-builder")' <<<"$out" >/dev/null 2>&1
ck $? "[13b] the banner hook turns a drift into a systemMessage naming the region, exit 0 (rc=$rc)"
out=$(echo '{}' | CC_LCW_BASELINE="$TMP/base.txt" CC_LCW_CACHE_DIR="$TMP/cache" CLAUDE_CODE_EXECPATH="$TMP/good" bash "$REPO/dhx/dhx-cc-wording-banner.sh" 2>/dev/null); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ]; ck $? "[13c] ...and stays silent on a matching build (rc=$rc)"

# A build compiled ahead of time (docs/decisions.md 2026-12-10): $TMP/aot wraps the good fixture in a
# module table whose one JavaScript module is empty, so every anchor is in the file and only the build
# kind stops the read. Every fixture above has no table (kind `unknown`) and still extracts.
node "$REPO/tests/probes/lib/synth-cc-exe.js" "$TMP/aot" aot --prefix "$TMP/good" 2>/dev/null
run "$TMP/aot"
[ "$RC" -eq 4 ] && grep -q 'UNMEASURED on aot — compiled ahead of time' <<<"$ERR" && ! grep -qE 'DRIFT|EMPTY' <<<"$ERR"
ck $? "[14] a compiled build: exit 4, one named UNMEASURED, no region read (rc=$RC)"
out=$(CC_LCW_CACHE_DIR="$TMP/cache" bash "$PIN" --print --binary "$TMP/aot" 2>"$TMP/print.err"); rc=$?
[ "$rc" -eq 4 ] && [ -z "$out" ] && grep -q 'compiled ahead of time' "$TMP/print.err"
ck $? "[14b] --print on a compiled build refuses with exit 4 and prints nothing (rc=$rc)"
out=$(echo '{}' | CC_LCW_BASELINE="$TMP/base.txt" CC_LCW_CACHE_DIR="$TMP/cache" CLAUDE_CODE_EXECPATH="$TMP/aot" bash "$REPO/dhx/dhx-cc-wording-banner.sh" 2>/dev/null); rc=$?
[ "$rc" -eq 0 ] && [ -z "$out" ]; ck $? "[14c] the banner hook stays silent on a compiled build: no systemMessage every session start (rc=$rc)"

echo "---"
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
