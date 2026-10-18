#!/usr/bin/env bash
# probe-cold-return-gate.sh — regression probe for dhx/dhx-cold-return-gate.sh
# SAFE_FOR_LIVE: yes
# RUNTIME: ~5s
#
# Invariant exercised: the cold-return gate blocks ONLY on positive evidence of
# a dead cache over a large context, stages a copy of the prompt, and passes the
# immediate resend — and fails OPEN on every ambiguous transcript state, because
# a block costs the operator a resend.
#
# Block channel (2026-10-03, HP-075/HP-078): stdout {"decision":"block"} at exit
# 0, never stderr + exit 2. A block and an allow therefore BOTH exit 0, so no
# cell may assert on the exit code alone: every verdict comes from verdict(),
# which reads rc AND stdout (exactly one JSON object; .decision=="block" is a
# block, an empty stdout is an allow). An rc-only assertion would let an
# always-allow (or always-block) mutant pass.
#
# Backs: docs/decisions.md 2026-08-15 "cold-return advisory gate" row
#        (arc node N6, manifest Item B as amended by the N5 codex review), and the
#        2026-10-03 "cold-return gate blocks through JSON" row ([25]-[29]).
#
# Run: bash tests/probes/probe-cold-return-gate.sh
#
# Isolation: every case runs against a mktemp cache dir + mktemp transcript
# fixtures via DHX_COLD_RETURN_CACHE_DIR / DHX_COLD_RETURN_NOW; the hook is
# invoked as a subshell with synthetic stdin. Nothing reads or writes live
# ~/.cache/dhx, live transcripts, or any repo state.

# DHX_PROBE_HOOK: the hook-path seam, so [23]/[24] can be driven against a pre-fix copy.
HOOK="${DHX_PROBE_HOOK:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/dhx/dhx-cold-return-gate.sh}"
PASS=0
FAIL=0

TMPROOT=$(mktemp -d)
[[ -n "$TMPROOT" && -d "$TMPROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPROOT (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT

NOW=1780000000   # fixed clock; every fixture timestamp is derived from it

ok()   { PASS=$((PASS + 1)); printf 'OK   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check(){ if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 (expected $3, got $2)"; fi; }

# ISO 8601 with milliseconds — the exact shape CC writes (and the shape jq's
# fromdateiso8601 refuses without the hook's fractional-second strip).
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }

# assistant_entry <epoch> <read> <creation> <e1h> <e5m> [sidechain] [model]
assistant_entry() {
  local ts read crt e1h e5m side model
  ts=$(iso "$1"); read=$2; crt=$3; e1h=$4; e5m=$5; side=${6:-false}; model=${7:-claude-opus-5}
  printf '{"type":"assistant","isSidechain":%s,"timestamp":"%s","message":{"model":"%s","usage":{"input_tokens":4,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s,"cache_creation":{"ephemeral_1h_input_tokens":%s,"ephemeral_5m_input_tokens":%s},"output_tokens":50}}}\n' \
    "$side" "$ts" "$model" "$read" "$crt" "$e1h" "$e5m"
}

# user_entry <epoch> <content>
user_entry() {
  printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"%s"}}\n' "$(iso "$1")" "$2"
}

# verdict <rc> <stdout-file> — block | allow | advisory | rc=N | malformed | objects=N | other
verdict() {
  local rc=$1 out=$2 n
  [ "$rc" = 0 ] || { echo "rc=$rc"; return; }
  [ -s "$out" ] || { echo allow; return; }
  n=$(jq -s 'length' "$out" 2>/dev/null) || { echo malformed; return; }
  [ "$n" = 1 ] || { echo "objects=$n"; return; }
  jq -r 'if .decision == "block" then "block"
         elif (.systemMessage | type) == "string" and (has("decision") | not) then "advisory"
         else "other" end' "$out" 2>/dev/null || echo malformed
}

# run_case <name> <transcript-file> [extra env assignments...] — sets RC/OUT/ERR/V/REASON
run_case() {
  local name=$1 transcript=$2; shift 2
  CASE_DIR="$TMPROOT/$name"
  mkdir -p "$CASE_DIR"
  local prompt='do the thing\nline two — keep these bytes'
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"/tmp","prompt":"%s"}' \
    "$name" "$transcript" "$prompt" > "$CASE_DIR/in.json"
  OUT_F="$CASE_DIR/stdout"; ERR_F="$CASE_DIR/stderr"
  ( export DHX_COLD_RETURN_CACHE_DIR="$CASE_DIR/cache" DHX_COLD_RETURN_NOW="$NOW" "$@"
    bash "$HOOK" < "$CASE_DIR/in.json" > "$OUT_F" 2> "$ERR_F" )
  RC=$?
  OUT=$(cat "$OUT_F"); ERR=$(cat "$ERR_F")
  V=$(verdict "$RC" "$OUT_F")
  REASON=$(jq -r '.reason // empty' "$OUT_F" 2>/dev/null)
}

# run_raw <dir> <stdin-json> [env...] — inline cases: stdout/stderr to <dir>/out,err; sets V
run_raw() {
  local dir=$1 input=$2; shift 2
  mkdir -p "$dir"
  ( export DHX_COLD_RETURN_CACHE_DIR="$dir/cache" DHX_COLD_RETURN_NOW="$NOW" "$@"
    printf '%s' "$input" | bash "$HOOK" > "$dir/out" 2> "$dir/err" )
  V=$(verdict "$?" "$dir/out")
}

printf '=== dhx-cold-return-gate ===\n'

# --- [1] warm anchor: inside TTL -> silent allow -----------------------------
T="$TMPROOT/warm.jsonl"
assistant_entry $((NOW - 600)) 200000 600 600 0 > "$T"
run_case warm "$T"
check '[1] warm anchor (10m old) -> allow' "$V" allow
check '[1] warm anchor -> silent stderr' "$([ -z "$ERR" ] && echo empty || echo noisy)" empty

# --- [2] cold + large context -> block, stage, message -----------------------
T="$TMPROOT/cold.jsonl"
{ user_entry $((NOW - 7300)) "hello"
  assistant_entry $((NOW - 7200)) 200000 600 600 0; } > "$T"
run_case cold "$T"
check '[2] cold anchor (2h) + 200k ctx -> BLOCK' "$V" block
check '[2] block exits 0 (the JSON channel, never exit 2)' "$RC" 0
check '[2] block writes nothing to stderr' "$([ -z "$ERR" ] && echo empty || echo leaked)" empty
check '[2] block suppresses CC'"'"'s echo of the prompt' \
  "$(jq -r '.hookSpecificOutput | "\(.hookEventName)/\(.suppressOriginalPrompt)"' "$OUT_F" 2>/dev/null)" UserPromptSubmit/true
STAGE="$TMPROOT/cold/cache/cold-return-stage-cold.txt"
check '[2] stage file exists' "$([ -f "$STAGE" ] && echo yes || echo no)" yes
check '[2] stage file mode 0600' "$(stat -c '%a' "$STAGE" 2>/dev/null)" 600
check '[2] stage preserves multiline prompt bytes' \
  "$(printf 'do the thing\nline two — keep these bytes' | cmp -s - "$STAGE" && echo exact || echo differs)" exact
case "$REASON" in *"$STAGE"*) ok '[2] reason names the stage path' ;; *) bad '[2] reason names the stage path' ;; esac
case "$REASON" in *"≈401k"*) ok '[2] reason states the ~2x cold cost (401k)' ;; *) bad "[2] reason states the ~2x cold cost — got: $REASON" ;; esac
case "$REASON" in *"/clear"*"/compact"*) ok '[2] reason states both fork options' ;; *) bad '[2] reason states both fork options' ;; esac
case "$REASON" in *"observed write bucket"*) ok '[2] TTL labelled observed' ;; *) bad '[2] TTL labelled observed' ;; esac
case "$REASON" in *"Draft still in the box? Press Enter again to send it."*"Box empty? Try ↑, or recover the saved copy"*) ok '[2] reason gives both resend paths (draft kept / box empty)' ;; *) bad '[2] reason gives both resend paths (draft kept / box empty)' ;; esac
case "$REASON" in *erased*) bad '[2] reason no longer claims the prompt was erased' ;; *) ok '[2] reason no longer claims the prompt was erased' ;; esac
# Renderer ceiling: <=76 cols, no emoji/PUA (terminal-constraints.md). Width is
# measured with the fixture root shortened to /T: the stage path's length is the
# caller's $TMPDIR, not the hook's wording (a lane TMPDIR redded this cell,
# 2026-10-14). Shortening never lengthens a line, so over-long wording still reds.
# The path itself is exempt by design: production's
# ~/.cache/dhx/cold-return-stage-<uuid>.txt runs ~80 cols, so the hook puts it
# alone on its own line, copyable — pinned by the cell before the width check.
printf '%s\n' "$REASON" > "$TMPROOT/cold/reason"
check '[2] stage path sits alone on its own line' "$(grep -cxF -- "$STAGE" "$TMPROOT/cold/reason")" 1
WIDE=$(R="$TMPROOT" awk 'BEGIN { r = ENVIRON["R"] }
  { while ((i = index($0, r)) > 0) $0 = substr($0, 1, i - 1) "/T" substr($0, i + length(r)) }
  length($0) > 76 { c++ } END { print c + 0 }' "$TMPROOT/cold/reason")
check '[2] every reason line <= 76 cols (fixture root as /T)' "$WIDE" 0
check '[2] no emoji / PUA in reason' \
  "$(LC_ALL=C grep -cP '[\x{1F300}-\x{1FAFF}\x{E000}-\x{F8FF}]' "$TMPROOT/cold/reason" 2>/dev/null || echo 0)" 0

# --- [3] marker consume: the immediate resend passes -------------------------
( export DHX_COLD_RETURN_CACHE_DIR="$TMPROOT/cold/cache" DHX_COLD_RETURN_NOW="$NOW"
  bash "$HOOK" < "$TMPROOT/cold/in.json" > "$TMPROOT/cold/stdout2" 2> "$TMPROOT/cold/stderr2" )
check '[3] resend consumes marker -> allow' "$(verdict "$?" "$TMPROOT/cold/stdout2")" allow
check '[3] resend is silent' "$([ -s "$TMPROOT/cold/stderr2" ] && echo noisy || echo empty)" empty
check '[3] marker removed on consume' \
  "$([ -f "$TMPROOT/cold/cache/cold-return-marker-cold.json" ] && echo present || echo gone)" gone
check '[3] stage file removed on consume' "$([ -f "$STAGE" ] && echo present || echo gone)" gone

# --- [4] cooldown: no second block inside the window -------------------------
( export DHX_COLD_RETURN_CACHE_DIR="$TMPROOT/cold/cache" DHX_COLD_RETURN_NOW=$((NOW + 300))
  bash "$HOOK" < "$TMPROOT/cold/in.json" > "$TMPROOT/cold/stdout3" 2> "$TMPROOT/cold/stderr3" )
check '[4] second cold prompt inside cooldown -> allow' "$(verdict "$?" "$TMPROOT/cold/stdout3")" allow
# ...and blocks again once the cooldown has expired (state is not a permanent mute)
( export DHX_COLD_RETURN_CACHE_DIR="$TMPROOT/cold/cache" DHX_COLD_RETURN_NOW=$((NOW + 1000))
  bash "$HOOK" < "$TMPROOT/cold/in.json" > "$TMPROOT/cold/stdout4" 2> /dev/null )
check '[4] cold prompt after cooldown -> BLOCK again' "$(verdict "$?" "$TMPROOT/cold/stdout4")" block

# --- [5] deadband: over threshold but under the arm level --------------------
T="$TMPROOT/deadband.jsonl"
assistant_entry $((NOW - 7200)) 155000 600 600 0 > "$T"
run_case deadband "$T"
check '[5] 155k ctx (>150k, <165k arm) -> allow' "$V" allow

# --- [6] anchoring on a cold WRITE, not only on reads ------------------------
# The read-only predicate in readCacheAnchor is the source of its one-turn lag;
# a completed cache_creation means the server just wrote a warm prefix.
T="$TMPROOT/writeanchor.jsonl"
assistant_entry $((NOW - 7200)) 0 220000 220000 0 > "$T"
run_case writeanchor "$T"
check '[6] read=0 + 220k creation anchors -> BLOCK' "$V" block

# --- [7] sidechain entries never anchor the main conversation ----------------
T="$TMPROOT/sidechain.jsonl"
{ assistant_entry $((NOW - 7200)) 200000 600 600 0
  assistant_entry $((NOW - 60)) 190000 500 0 500 true; } > "$T"
run_case sidechain "$T"
check '[7] fresh sidechain read does not refresh anchor -> BLOCK' "$V" block

# --- [8] HP-019 file-order/timestamp disorder -> fail open -------------------
T="$TMPROOT/disorder.jsonl"
{ assistant_entry $((NOW - 7200)) 200000 600 600 0
  assistant_entry $((NOW - 20000)) 200000 600 600 0; } > "$T"
run_case disorder "$T"
check '[8] late-flushed out-of-order entry -> allow (fail open)' "$V" allow

# --- [9] HP-027 /model + /login observed after the anchor -> fail open -------
T="$TMPROOT/modelswitch.jsonl"
{ assistant_entry $((NOW - 7200)) 200000 600 600 0
  user_entry $((NOW - 300)) '<command-name>/model</command-name>'; } > "$T"
run_case modelswitch "$T"
check '[9] /model after anchor -> allow (anchor invalidated)' "$V" allow
T="$TMPROOT/loginswitch.jsonl"
{ assistant_entry $((NOW - 7200)) 200000 600 600 0
  user_entry $((NOW - 300)) '<command-name>/login</command-name>'; } > "$T"
run_case loginswitch "$T"
check '[9] /login after anchor -> allow (anchor invalidated)' "$V" allow
# A /model BEFORE the anchor is history, not invalidation.
T="$TMPROOT/modelbefore.jsonl"
{ user_entry $((NOW - 9000)) '<command-name>/model</command-name>'
  assistant_entry $((NOW - 7200)) 200000 600 600 0; } > "$T"
run_case modelbefore "$T"
check '[9] /model BEFORE anchor -> still BLOCK' "$V" block

# --- [10] future-dated anchor -> fail open -----------------------------------
T="$TMPROOT/future.jsonl"
assistant_entry $((NOW + 7200)) 200000 600 600 0 > "$T"
run_case future "$T"
check '[10] anchor dated in the future -> allow' "$V" allow

# --- [11] TTL source: 5m bucket observed -------------------------------------
# 20 minutes idle is warm under 1h and dead under 5m — the bucket read decides.
T="$TMPROOT/ttl5m.jsonl"
assistant_entry $((NOW - 1200)) 200000 60000 0 60000 > "$T"
run_case ttl5m "$T"
check '[11] 20m idle on an observed 5m bucket -> BLOCK' "$V" block
case "$REASON" in *"TTL 5m"*) ok '[11] message reports TTL 5m' ;; *) bad "[11] message reports TTL 5m — got: $REASON" ;; esac
T="$TMPROOT/ttl1h.jsonl"
assistant_entry $((NOW - 1200)) 200000 600 600 0 > "$T"
run_case ttl1h "$T"
check '[11] 20m idle on an observed 1h bucket -> allow' "$V" allow

# --- [12] TTL unreadable -> 3600 assumed, and the message says so ------------
T="$TMPROOT/ttlassumed.jsonl"
printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-opus-5","usage":{"input_tokens":4,"cache_read_input_tokens":200000,"cache_creation_input_tokens":0,"output_tokens":50}}}\n' \
  "$(iso $((NOW - 7200)))" > "$T"
run_case ttlassumed "$T"
check '[12] no write bucket in tail -> BLOCK on assumed 1h' "$V" block
case "$REASON" in *"assumed"*) ok '[12] message flags the TTL as assumed' ;; *) bad "[12] message flags the TTL as assumed — got: $REASON" ;; esac
case "$REASON" in *"overage"*) ok '[12] assumed branch carries the overage caveat' ;; *) bad '[12] assumed branch carries the overage caveat' ;; esac

# --- [13] no anchor candidate in the window -> fail open ---------------------
T="$TMPROOT/noanchor.jsonl"
{ user_entry $((NOW - 7200)) "hello"
  assistant_entry $((NOW - 7200)) 0 900 900 0; } > "$T"   # creation below CRT_MIN
run_case noanchor "$T"
check '[13] no read + sub-threshold creation -> allow' "$V" allow

# --- [14] torn first line in the tail window is dropped, not fatal -----------
T="$TMPROOT/torn.jsonl"
{ printf '{"type":"assistant","timestamp":"trunc\n'
  assistant_entry $((NOW - 7200)) 200000 600 600 0; } > "$T"
run_case torn "$T"
check '[14] torn leading record -> still BLOCK on the valid anchor' "$V" block

# --- [15] malformed / missing payloads -> fail open --------------------------
CASE_DIR="$TMPROOT/malformed"
run_raw "$CASE_DIR" 'not json at all'
check '[15] non-JSON stdin -> allow' "$V" allow
run_raw "$CASE_DIR" ''
check '[15] empty stdin -> allow' "$V" allow
run_raw "$CASE_DIR" '{"session_id":"x","prompt":"hi"}'
check '[15] missing transcript_path -> allow' "$V" allow
run_raw "$CASE_DIR" '{"session_id":"x","transcript_path":"/nonexistent/nope.jsonl","prompt":"hi"}'
check '[15] unreadable transcript -> allow' "$V" allow

# --- [16] subagent payload -> never blocked ----------------------------------
T="$TMPROOT/agent.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
run_raw "$TMPROOT/agentcase" "$(printf '{"session_id":"a1","agent_id":"ag-1","transcript_path":"%s","prompt":"hi"}' "$T")"
check '[16] payload carrying agent_id -> allow' "$V" allow

# --- [17] kill switch --------------------------------------------------------
T="$TMPROOT/kill.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
run_case killswitch "$T" DHX_COLD_RETURN_DISABLE=1
check '[17] DHX_COLD_RETURN_DISABLE=1 -> allow' "$V" allow

# --- [18] session_id sanitization: no path escape ----------------------------
T="$TMPROOT/traversal.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
CASE_DIR="$TMPROOT/traversal"; mkdir -p "$CASE_DIR/cache" "$CASE_DIR/outside"
run_raw "$CASE_DIR" "$(printf '{"session_id":"../outside/evil","transcript_path":"%s","prompt":"hi"}' "$T")"
check '[18] traversal session_id still evaluates' "$V" block
check '[18] nothing written outside the cache dir' \
  "$(find "$CASE_DIR/outside" -type f | wc -l)" 0
check '[18] stage lands inside the cache dir' \
  "$(find "$CASE_DIR/cache" -name 'cold-return-stage-*' | wc -l)" 1

# --- [20] synthetic input takes the ADVISORY lane, never the block lane ------
# Regression anchor for the 2026-08-15 live-fire finding: the first production
# fire blocked a `<task-notification>` for a restarted background agent. The
# manifest's structural-exclusion argument ("a queue implies an active agent
# implies API calls within the TTL") is refuted by detached background tasks,
# which run for hours making zero parent-session API calls. Machine input must
# never be erased — its recovery story ("the operator resends") does not exist.
synth_case() {
  local name=$1 prompt=$2
  local dir="$TMPROOT/$name"; mkdir -p "$dir/cache"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"/tmp","prompt":%s}' \
    "$name" "$COLD_T" "$prompt" > "$dir/in.json"
  ( export DHX_COLD_RETURN_CACHE_DIR="$dir/cache" DHX_COLD_RETURN_NOW="$NOW"
    bash "$HOOK" < "$dir/in.json" > "$dir/out" 2> "$dir/err" )
  SRC=$?; SOUT=$(cat "$dir/out"); SERR=$(cat "$dir/err"); SDIR="$dir"
  SV=$(verdict "$SRC" "$dir/out")
}
COLD_T="$TMPROOT/cold.jsonl"

synth_case notif '"<task-notification>\n<task-id>abc</task-id>\n</task-notification>"'
check '[20] task-notification -> advisory, never a block' "$SV" advisory
check '[20] task-notification -> stderr silent' "$([ -s "$SDIR/err" ] && echo noisy || echo empty)" empty
check '[20] advisory rides systemMessage JSON' \
  "$(printf '%s' "$SOUT" | jq -r 'if (.systemMessage|type)=="string" then "yes" else "no" end' 2>/dev/null)" yes
case "$SOUT" in *"Cold cache"*) ok '[20] advisory carries the cost fork' ;; *) bad '[20] advisory carries the cost fork' ;; esac
case "$SOUT" in *"NOT blocked"*) ok '[20] advisory says it did not block' ;; *) bad '[20] advisory says it did not block' ;; esac
check '[20] advisory writes NO stage file (nothing was erased)' \
  "$(find "$SDIR/cache" -name 'cold-return-stage-*' | wc -l)" 0
check '[20] advisory writes NO marker (nothing to override)' \
  "$(find "$SDIR/cache" -name 'cold-return-marker-*' | wc -l)" 0
check '[20] advisory still records state for the cooldown' \
  "$(find "$SDIR/cache" -name 'cold-return-state-*' | wc -l)" 1
check '[20] state records the advisory lane' \
  "$(jq -r '.lane' "$SDIR/cache/cold-return-state-notif.json" 2>/dev/null)" advisory

# Every synthetic wrapper class, not just the one that bit us.
for pair in 'caveat:<local-command-caveat>Caveat: ...' 'cmdname:<command-name>/compact</command-name>' \
            'sysrem:<system-reminder>note</system-reminder>' 'cmdout:<local-command-stdout>x</local-command-stdout>'; do
  nm=${pair%%:*}; body=${pair#*:}
  synth_case "$nm" "$(jq -Rn --arg b "$body" '$b')"
  check "[20] ${nm} wrapper -> advisory, never a block" "$SV" advisory
done

# Non-vacuity: a human prompt that merely MENTIONS the tag still blocks.
synth_case mentions '"please read the <task-notification> format docs"'
check '[20] human prompt merely citing the tag still BLOCKS' "$SV" block

# --- [21] cooldown applies to the advisory lane too --------------------------
( export DHX_COLD_RETURN_CACHE_DIR="$TMPROOT/notif/cache" DHX_COLD_RETURN_NOW=$((NOW + 300))
  bash "$HOOK" < "$TMPROOT/notif/in.json" > "$TMPROOT/notif/out2" 2>/dev/null )
check '[21] second notification inside cooldown -> allow' "$(verdict "$?" "$TMPROOT/notif/out2")" allow
check '[21] ...and emits nothing (no advisory spam)' \
  "$([ -s "$TMPROOT/notif/out2" ] && echo noisy || echo empty)" empty

# --- [19] happy path writes no state at all ----------------------------------
check '[19] allow path leaves no marker/stage behind' \
  "$(find "$TMPROOT/warm/cache" -type f 2>/dev/null | wc -l)" 0

# --- [23]/[24] EMPTY leading / middle payload field keeps later fields in place ----------
# `@tsv` + `IFS=$'\t' read` collapsed an empty field (TAB is IFS whitespace) and shifted the
# rest left (docs/decisions.md 2026-09-25 row). Both cases are RED against the c76e949b copy.
# [23] middle: a subagent payload with NO transcript_path. Collapsed, agent_id landed in
# TRANSCRIPT, AGENT_ID read empty, and the hook ran as the MAIN session — consuming that
# session's one-shot override marker, so the operator's real resend would then be blocked.
MDIR="$TMPROOT/mid-empty/cache"; mkdir -p "$MDIR"
printf '{"expires_at_epoch":%s}' $((NOW + 600)) > "$MDIR/cold-return-marker-m1.json"
( export DHX_COLD_RETURN_CACHE_DIR="$MDIR" DHX_COLD_RETURN_NOW="$NOW"
  printf '{"session_id":"m1","agent_id":"ag-1","cwd":"/tmp","prompt":"hi"}' | bash "$HOOK" > "$TMPROOT/mid-empty/out" 2>/dev/null )
check '[23] subagent payload without transcript_path -> allow' "$(verdict "$?" "$TMPROOT/mid-empty/out")" allow
check '[23] ...and leaves the main session override marker unconsumed' \
  "$([ -f "$MDIR/cold-return-marker-m1.json" ] && echo present || echo consumed)" present
# [24] leading: an EMPTY session_id over a COLD transcript — CHARACTERIZATION, green on BOTH
# sides, never a tooth. Collapsed, the transcript path became the session id but the (empty)
# agent slot then became TRANSCRIPT, so nothing was readable and the hook allowed anyway. It
# pins the post-fix contract (no session id -> no gate, no state) directly; [23] is the tooth.
T="$TMPROOT/lead-empty.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
LDIR="$TMPROOT/lead-empty/cache"; mkdir -p "$LDIR"
( export DHX_COLD_RETURN_CACHE_DIR="$LDIR" DHX_COLD_RETURN_NOW="$NOW"
  printf '{"session_id":"","transcript_path":"%s","cwd":"/tmp","prompt":"hi"}' "$T" | bash "$HOOK" > "$TMPROOT/lead-empty/out" 2>/dev/null )
check '[24] CHARACTERIZATION: empty session_id over a cold transcript -> allow (no session, no gate)' "$(verdict "$?" "$TMPROOT/lead-empty/out")" allow
check '[24] ...and writes no state' "$(find "$LDIR" -type f 2>/dev/null | wc -l)" 0


# --- [25] HP-075: stderr text cannot downgrade the block ----------------------------------
# CC drops a plugin UserPromptSubmit exit 2 whose stdout is empty and whose stderr matches
# /no such file|can't open/i ("Hook script appears to be missing"); the stage path in the
# message comes from DHX_COLD_RETURN_CACHE_DIR. Reproduced live 2026-10-03 (HP-078): such a
# hook at exit 2 let the prompt through and billed the turn. RED against the af44cb17 copy
# (rc=2, the path on stderr) — the contract here is the output shape CC's check never reads.
T="$TMPROOT/cantopen.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
run_case cantopen "$T" "DHX_COLD_RETURN_CACHE_DIR=$TMPROOT/cantopen/can't open"
check "[25] cache dir containing \"can't open\" -> still a JSON BLOCK" "$V" block
check '[25] ...at exit 0' "$RC" 0
check '[25] ...with empty stderr (nothing for the missing-script check to match)' \
  "$([ -z "$ERR" ] && echo empty || echo leaked)" empty
case "$REASON" in *"can't open/cold-return-stage-cantopen.txt"*) ok "[25] reason names the can't-open stage path" ;;
  *) bad "[25] reason names the can't-open stage path — got: $REASON" ;; esac

# --- [26] block JSON cannot be serialized -> fail open, nothing armed ----------------------
# A jq shim fails only the block serialization (the one jq call carrying
# suppressOriginalPrompt); every other jq call reaches the real binary.
SHIM="$TMPROOT/jqshim"; mkdir -p "$SHIM"
REAL_JQ=$(command -v jq)
printf '#!/usr/bin/env bash\ncase "$*" in *suppressOriginalPrompt*) exit 1 ;; esac\nexec %q "$@"\n' "$REAL_JQ" > "$SHIM/jq"
chmod +x "$SHIM/jq"
run_case jqfail "$TMPROOT/cold.jsonl" "PATH=$SHIM:$PATH"
check '[26] block serialization fails -> allow (fail open)' "$V" allow
check '[26] ...and writes no marker, stage or state' "$(find "$TMPROOT/jqfail/cache" -type f 2>/dev/null | wc -l)" 0

# --- [27] the emit itself fails -> roll back marker, stage AND the prior cooldown record ---
# A prior state record dated in the future passes the cooldown check (NOW-LAST < 0) yet turns
# into a live cooldown once the clock reaches it — so a rollback must RESTORE it, not delete
# it. Two failure shapes: a pipe whose reader is gone (EPIPE, and SIGPIPE unless ignored —
# python makes the closed pipe deterministically, restoring default SIGPIPE in the child) and
# a closed stdout (EBADF).
emit_fail_case() {
  local name=$1 shape=$2 dir="$TMPROOT/$1"
  mkdir -p "$dir/cache"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"/tmp","prompt":"hi there"}' \
    "$name" "$TMPROOT/cold.jsonl" > "$dir/in.json"
  printf '{"blocked_at_epoch":%s,"lane":"prior"}\n' $((NOW + 60)) > "$dir/cache/cold-return-state-$name.json"
  cp "$dir/cache/cold-return-state-$name.json" "$dir/prior.json"
  if [ "$shape" = epipe ]; then
    EF_RC=$(DHX_COLD_RETURN_CACHE_DIR="$dir/cache" DHX_COLD_RETURN_NOW="$NOW" python3 -c '
import os, subprocess, sys
r, w = os.pipe(); os.close(r)
p = subprocess.run(["bash", sys.argv[1]], stdin=open(sys.argv[2]), stdout=w, stderr=subprocess.DEVNULL)
print(p.returncode)' "$HOOK" "$dir/in.json")
  else
    ( export DHX_COLD_RETURN_CACHE_DIR="$dir/cache" DHX_COLD_RETURN_NOW="$NOW"
      bash "$HOOK" < "$dir/in.json" >&- 2>/dev/null )
    EF_RC=$?
  fi
  check "[27] $shape: hook survives the failed emit (exit 0, not SIGPIPE)" "$EF_RC" 0
  check "[27] $shape: override marker un-armed" \
    "$([ -e "$dir/cache/cold-return-marker-$name.json" ] && echo armed || echo absent)" absent
  check "[27] $shape: staged copy removed" \
    "$([ -e "$dir/cache/cold-return-stage-$name.txt" ] && echo present || echo absent)" absent
  check "[27] $shape: prior cooldown record restored byte-for-byte" \
    "$(cmp -s "$dir/prior.json" "$dir/cache/cold-return-state-$name.json" && echo restored || echo changed)" restored
  check "[27] $shape: no temp files left behind" \
    "$(find "$dir/cache" -name '.cold-return-*' | wc -l)" 0
}
emit_fail_case efpipe epipe
emit_fail_case efclosed closed

# --- [28] machine input after a block never spends the human's override ------------------
# Block a human prompt, then a <task-notification> lands before the resend. It must leave the
# marker and the staged copy alone, and the human's resend must still pass and consume them.
T="$TMPROOT/synthafter.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
run_case synthafter "$T"
check '[28] human prompt -> BLOCK' "$V" block
SA_DIR="$TMPROOT/synthafter"
run_raw "$SA_DIR" "$(printf '{"session_id":"synthafter","transcript_path":"%s","cwd":"/tmp","prompt":"<task-notification>\\n<task-id>x</task-id>\\n</task-notification>"}' "$T")" \
  DHX_COLD_RETURN_NOW=$((NOW + 30))
check '[28] notification after the block -> allow (cooldown), not consumed as the resend' "$V" allow
check '[28] ...marker still armed for the human' \
  "$([ -f "$SA_DIR/cache/cold-return-marker-synthafter.json" ] && echo armed || echo consumed)" armed
check '[28] ...staged copy still on disk' \
  "$([ -f "$SA_DIR/cache/cold-return-stage-synthafter.txt" ] && echo present || echo deleted)" present
( export DHX_COLD_RETURN_CACHE_DIR="$SA_DIR/cache" DHX_COLD_RETURN_NOW=$((NOW + 60))
  bash "$HOOK" < "$SA_DIR/in.json" > "$SA_DIR/out2" 2>/dev/null )
check '[28] human resend -> allow' "$(verdict "$?" "$SA_DIR/out2")" allow
check '[28] ...and consumes the marker' \
  "$([ -f "$SA_DIR/cache/cold-return-marker-synthafter.json" ] && echo armed || echo consumed)" consumed

# --- [29] a planted symlink at the stage path is replaced, never written through ---------
T="$TMPROOT/symstage.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
mkdir -p "$TMPROOT/symstage/cache"; : > "$TMPROOT/symstage/victim"
ln -s "$TMPROOT/symstage/victim" "$TMPROOT/symstage/cache/cold-return-stage-symstage.txt"
run_case symstage "$T"
check '[29] block still fires' "$V" block
check '[29] symlink target untouched' "$([ -s "$TMPROOT/symstage/victim" ] && echo written || echo untouched)" untouched
SS="$TMPROOT/symstage/cache/cold-return-stage-symstage.txt"
check '[29] stage is now a regular 0600 file' \
  "$([ -f "$SS" ] && [ ! -L "$SS" ] && stat -c '%a' "$SS")" 600


# --- [30] a DIRECTORY squatting a fixed path never breaks the resend contract ------------
# Close review round 1 (2026-10-03): `mv -f tmp "$MARKER"` with a directory at $MARKER moved
# the marker INSIDE it, so the resend's `[ -f "$MARKER" ]` missed and the human's resend was
# blocked again, the stage never consumed. Every rename onto a fixed path is now `mv -T`.
# Marker path is a directory -> the rename fails -> fail open: no block, no stage left armed.
T="$TMPROOT/markerdir.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
mkdir -p "$TMPROOT/markerdir/cache/cold-return-marker-markerdir.json"
run_case markerdir "$T" DHX_COLD_RETURN_COOLDOWN=0
check '[30] directory at the marker path -> allow (fail open, never a block it cannot release)' "$V" allow
check '[30] ...no stage file left behind' \
  "$(find "$TMPROOT/markerdir/cache" -maxdepth 1 -name 'cold-return-stage-*' | wc -l)" 0
check '[30] ...nothing moved into the squatting directory' \
  "$(find "$TMPROOT/markerdir/cache/cold-return-marker-markerdir.json" -mindepth 1 | wc -l)" 0
# State path is a directory -> the block still fires and the resend still passes on the marker.
T="$TMPROOT/statedir.jsonl"
assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
mkdir -p "$TMPROOT/statedir/cache/cold-return-state-statedir.json"
run_case statedir "$T"
check '[30] directory at the state path -> still BLOCK' "$V" block
( export DHX_COLD_RETURN_CACHE_DIR="$TMPROOT/statedir/cache" DHX_COLD_RETURN_NOW="$NOW"
  bash "$HOOK" < "$TMPROOT/statedir/in.json" > "$TMPROOT/statedir/out2" 2>/dev/null )
check '[30] ...and the immediate resend passes' "$(verdict "$?" "$TMPROOT/statedir/out2")" allow
check '[30] ...nothing moved into the squatting state directory' \
  "$(find "$TMPROOT/statedir/cache/cold-return-state-statedir.json" -mindepth 1 | wc -l)" 0


# --- [31] the resend CONSUMES: marker and stage are gone afterwards, whatever the cache holds --
# Close review round 2 (2026-10-03): the consume renamed to the guessable "$MARKER.consumed.$$";
# a directory planted there (PID predicted via exec) made the rename fail, cleanup was skipped
# and the unexpired marker granted a second pass. The claim now goes into a fresh mktemp -d dir,
# falling back to a direct rm; the stage path is derived, never read from the marker.
consume_case() {   # <name> <how>: block once, then resend under <how>; sets CDIR, CV
  local name=$1 how=$2 T="$TMPROOT/$1.jsonl"
  assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
  run_case "$name" "$T"
  CDIR="$TMPROOT/$name"
  local mk="$CDIR/cache/cold-return-marker-$name.json"
  case "$how" in
    pidplant)   # the round-2 witness, verbatim: plant the old claim path for the PID the hook will have
      ( export DHX_COLD_RETURN_CACHE_DIR="$CDIR/cache" DHX_COLD_RETURN_NOW="$NOW"
        bash -c 'mkdir -p "$1.consumed.$$/$(basename "$1")"; exec bash "$2" < "$3"' _ "$mk" "$HOOK" "$CDIR/in.json" \
          > "$CDIR/out2" 2>/dev/null ) ;;
    noclaim)    # mktemp -d refused -> the direct-rm fallback
      mkdir -p "$CDIR/shim"
      printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" = -d ] && exit 1; done\nexec %q "$@"\n' "$(command -v mktemp)" > "$CDIR/shim/mktemp"
      chmod +x "$CDIR/shim/mktemp"
      ( export DHX_COLD_RETURN_CACHE_DIR="$CDIR/cache" DHX_COLD_RETURN_NOW="$NOW" PATH="$CDIR/shim:$PATH"
        bash "$HOOK" < "$CDIR/in.json" > "$CDIR/out2" 2>/dev/null ) ;;
    victim)     # the marker's stage_path names an unrelated file
      : > "$CDIR/victim"; printf 'keep me' > "$CDIR/victim"
      jq --arg v "$CDIR/victim" '.stage_path = $v' "$mk" > "$mk.tmp" && mv "$mk.tmp" "$mk"
      ( export DHX_COLD_RETURN_CACHE_DIR="$CDIR/cache" DHX_COLD_RETURN_NOW="$NOW"
        bash "$HOOK" < "$CDIR/in.json" > "$CDIR/out2" 2>/dev/null ) ;;
  esac
  CV=$(verdict "$?" "$CDIR/out2")
  check "[31] $how: first prompt -> BLOCK" "$V" block
  check "[31] $how: resend -> allow" "$CV" allow
  check "[31] $how: marker consumed" "$([ -e "$mk" ] && echo present || echo gone)" gone
  check "[31] $how: stage removed" \
    "$([ -e "$CDIR/cache/cold-return-stage-$name.txt" ] && echo present || echo gone)" gone
  check "[31] $how: no claim dir left behind" "$(find "$CDIR/cache" -maxdepth 1 -name '.cold-return-claim-*' | wc -l)" 0
}
consume_case cpid pidplant
consume_case cnoclaim noclaim
consume_case cvictim victim
check '[31] victim: the file the marker named is untouched' "$(cat "$TMPROOT/cvictim/victim" 2>/dev/null)" 'keep me'


# --- [32] cross-session, agent and other machine openings: warn, never hold ----------------
# 2026-10-16: the gate held a `[Cross-session idle notice]` and a `<cross-session-message>`
# in two sessions and nobody resent either (docs/decisions.md 2026-10-17 row). Every opening
# added then is checked twice: fresh (warning lane, nothing staged) and arriving between a
# hold and the operator's resend ([28]'s sequence — the classifier runs before the marker
# consume, so a miss here spends the human's override).
NEW_OPENINGS=(
  'idle|[Cross-session idle notice] "Lane X", which you asked to be notified about, is idle now.'
  'delivery|[Cross-session delivery notice] Your message to another session was held by that session.'
  'xsmsg|<cross-session-message from="uds:/run/x.sock" from-name="Lane X">\nHandover: hi\n</cross-session-message>'
  'agentmsg|<agent-message from="a3c6">\nDone.\n</agent-message>'
  'leadxs|Another Claude session sent a message:\n<cross-session-message from="uds:/x">\nhi\n</cross-session-message>'
  'leadwork|Another Claude session sent a message while you were working:\n<agent-message from="a1">\nhi\n</agent-message>'
  'leadpeer|A peer session sent a message while you were working:\n<cross-session-message from="u">hi</cross-session-message>'
  'ups|<user-prompt-submit-hook>note</user-prompt-submit-hook>'
  'bashout|<bash-stdout>ok</bash-stdout><bash-stderr></bash-stderr>'
  'basherr|<bash-stderr>boom</bash-stderr>'
  'wake|<wake reason="loop">tick</wake>'
  'activity|Activity was observed in the bound conversation:\nan edit'
)
# jstr <text with literal \n> -> a JSON string carrying real newlines
jstr() { printf '%b' "$1" | jq -Rs .; }
for entry in "${NEW_OPENINGS[@]}"; do
  nm=${entry%%|*}; body=${entry#*|}
  synth_case "o32$nm" "$(jstr "$body")"
  check "[32] $nm: fresh -> advisory, never a block" "$SV" advisory
  check "[32] $nm: fresh -> no stage file" "$(find "$SDIR/cache" -name 'cold-return-stage-*' | wc -l)" 0
  check "[32] $nm: fresh -> no marker" "$(find "$SDIR/cache" -name 'cold-return-marker-*' | wc -l)" 0

  T="$TMPROOT/r32$nm.jsonl"; RD="$TMPROOT/r32$nm"
  assistant_entry $((NOW - 7200)) 200000 600 600 0 > "$T"
  run_case "r32$nm" "$T"
  check "[32] $nm: human prompt first -> BLOCK" "$V" block
  run_raw "$RD" "$(jq -nc --arg s "r32$nm" --arg t "$T" --argjson p "$(jstr "$body")" \
    '{session_id:$s,transcript_path:$t,cwd:"/tmp",prompt:$p}')" DHX_COLD_RETURN_NOW=$((NOW + 30))
  check "[32] $nm: between hold and resend -> allow, not taken as the resend" "$V" allow
  check "[32] $nm: ...marker still armed" \
    "$([ -f "$RD/cache/cold-return-marker-r32$nm.json" ] && echo armed || echo consumed)" armed
  check "[32] $nm: ...held copy still on disk" \
    "$([ -f "$RD/cache/cold-return-stage-r32$nm.txt" ] && echo present || echo deleted)" present
  ( export DHX_COLD_RETURN_CACHE_DIR="$RD/cache" DHX_COLD_RETURN_NOW=$((NOW + 60))
    bash "$HOOK" < "$RD/in.json" > "$RD/out2" 2>/dev/null )
  check "[32] $nm: human resend -> allow" "$(verdict "$?" "$RD/out2")" allow
  check "[32] $nm: ...consumes the marker" \
    "$([ -f "$RD/cache/cold-return-marker-r32$nm.json" ] && echo armed || echo consumed)" consumed
  check "[32] $nm: ...and the held copy" \
    "$([ -f "$RD/cache/cold-return-stage-r32$nm.txt" ] && echo present || echo deleted)" deleted
done

# Human prompts that must still be HELD.
synth_case n32cite "$(jstr 'what does this mean: [Cross-session idle notice] "x" is idle now')"
check '[32] human prompt citing a notice mid-sentence still BLOCKS' "$SV" block
synth_case n32lead "$(jstr 'Another Claude session sent a message:\nplease review my plan')"
check '[32] a lead-in with no peer tag after it still BLOCKS' "$SV" block
synth_case n32cmdmsg "$(jstr '<command-message>dhx:hooks</command-message>\n<command-name>/dhx:hooks</command-name>')"
check '[32] <command-message> (an operator-typed slash command) still BLOCKS' "$SV" block

# Accepted behaviour, pinned so a change to it is a decision rather than a drift.
synth_case a32board "$(jstr '<cross-session-messageboard>x</cross-session-messageboard>')"
check '[32] accepted: a family look-alike takes the warning lane' "$SV" advisory
synth_case a32paste "$(jstr '[Cross-session idle notice] "x" is idle now -- what is this?')"
check '[32] accepted: a human prompt opening with a pasted notice is warned, not held' "$SV" advisory
run_raw "$SDIR" "$(jq -nc --arg t "$COLD_T" '{session_id:"a32paste",transcript_path:$t,cwd:"/tmp",prompt:"a real follow-up"}')" \
  DHX_COLD_RETURN_NOW=$((NOW + 60))
check '[32] accepted: ...and its quiet period lets the next human prompt through unheld' "$V" allow

# Non-vacuity for the 96-char read: a copy reading 32 chars must MISS the 61-char lead-in.
H32="$TMPROOT/gate-read32.sh"
sed 's/| \.\[0:96\]'"'"'/| .[0:32]'"'"'/' "$HOOK" > "$H32"
check '[32] width mutant: exactly one read site rewritten' "$(grep -c '\.\[0:32\]' "$H32")" 1
synth_hook_save=$HOOK; HOOK=$H32
synth_case m32width "$(jstr 'Another Claude session sent a message while you were working:\n<agent-message from="a1">\nhi\n</agent-message>')"
HOOK=$synth_hook_save
check '[32] width mutant: the 61-char lead-in is held at a 32-char read' "$SV" block

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
