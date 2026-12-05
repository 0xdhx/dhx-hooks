#!/usr/bin/env bash
# probe-read-dedup.sh — verify dhx-read-dedup.sh content-dedup re-read MEASUREMENT (Phase 1, log-only).
#
# Backs the 2026-05-25 decisions.md BUILD row (read-once restoration, brief option 2).
# dhx-read-dedup.sh is a PreToolUse:Read + PostToolUse:Read hook: the Post fire records each
# Read's DELIVERED line-range per session (record on success, 2026-10-10); the Pre fire
# detects overlapping re-reads of UNCHANGED files, classifies them into the cross-repo
# spike's bands, logs one event per re-read to a durable stats file, and runs the Guard-2 deny.
# It is LOG-ONLY: emits nothing to Claude (zero context cost + no observer effect on the
# very re-read behavior it measures). See the hook header + the measurement doc.
#
#   STATE: <cache>/read-dedup/<session_id>.jsonl   {"path","start","end","mtime","size","ts","seq"[,"lines"]}  (ephemeral — reapable)
#   STATS: <data>/read-dedup-stats.jsonl           {ts,path,session,event,range,overlap_lines,overlap_tokens,band,
#          gap_s,gap_reads,compaction_since_prior[,full_tokens,diff_tokens,prior_full,prior_snapshot_available]}
#          (durable — XDG_DATA_HOME, NOT the cache dir; relocated 2026-06-09, see decisions.md)
#   event ∈ strict | broad | new | changed ;  band ∈ strict | broad | none
#   Phase-2a (2026-06-25 council telemetry): gap_s/gap_reads/compaction_since_prior on every event;
#     the changed-only quad (full_tokens/diff_tokens/prior_full/prior_snapshot_available) sizes the
#     diff-substitute guard. Companion: dhx-read-dedup-compact-marker.sh (PreCompact) writes the markers.
#
# Asserts:
#   V-LOG-ONLY       every invocation: empty stdout, exit 0 (no advisory, never blocks)
#   V-FIRST-NOOP     first read of a path → NO stats event (not a re-read)
#   V-STRICT         full→full unchanged re-read → event=strict, range=[1,2001],
#                    overlap_lines clamped to file length, overlap_tokens ≈ size/4 (spike basis)
#   V-BROAD          overlapping partial re-read of unchanged file → event=broad
#   V-NEW            re-read of a NON-overlapping region → event=new, overlap 0 (new content)
#   V-CHANGED        re-read after content change → event=changed (legitimate, not waste)
#   V-TTL-WINDOW     prior read older than TTL → not counted (compaction/scroll-out proxy)
#   V-SANITIZE       empty / path-separator / `..` session_id → exit 0, no file written (D-11)
#   V-STATE-RECORDED every processed read appends a state record (so future reads detect overlap)
#   V-REALPATH       a symlinked read path is recorded symlink-resolved (IN-02)
#   V-DURABLE-SPLIT  STATS lands in the durable data root (NOT the cache root) and SURVIVES a
#                    wipe of the cache dir — the invariant the 2026-06-09 relocation protects
#   V-LINECACHE-WRITE a re-read caches the file's line count into the state record (counted once
#                    per (session,version)); the first read carries no `lines` field
#   V-LINECACHE-HIT  a cached `lines` on a same-version prior is REUSED, not recounted — a
#                    poisoned sentinel surfaces in overlap clamping, proving the cache path
#   V-STATS-ROTATE   the durable stats log over DHX_READ_DEDUP_STATS_MAX_BYTES rotates to a
#                    single `.jsonl.1` backup during housekeeping; the current log resets
#   --- Phase-2a telemetry (2026-06-25 council; sizes the two substitutive guards) ---
#   V-SEQ-RECORD     each state record carries a 1-based session ordinal `seq`
#   V-GAP-S/READS    a re-read event carries gap_s (≥0) + gap_reads (cur_seq − prior_seq) + compaction_since_prior
#   V-CHANGED-SIZING a changed re-read with a cached prior snapshot logs full_tokens>0, real diff_tokens
#                    (< full_tokens — the substitute win), prior_full, prior_snapshot_available; overlap_tokens stays 0
#   V-CHANGED-NOSNAP a changed re-read over the snapshot cap → prior_snapshot_available:false, diff_tokens:-1
#                    (unsized), full_tokens still sized; no snapshot file written
#   V-COMPACT-MARKER the PreCompact companion writes {ts,trigger}; defaults absent trigger→"unknown";
#                    sanitizes empty/path-sep/`..` session_id (D-11); log-only (empty stdout, exit 0)
#   V-COMPACT-EVENT  each line carries event pre|post|unknown from hook_event_name; ts stays first + numeric;
#                    the writer is registered on PreCompact AND PostCompact (HP-104, 2026-11-04)
#   V-COMPACT-SINCE-POST a "pre" line older than the prior read misses the compaction; the PostCompact
#                    writer's "post" line after it → compaction_since_prior:true (the precompute shape)
#   V-COMPACT-SAME-SECOND a swap in the prior read's own second: "pre" alone → false (the pre-fix miss);
#                    the manifest-registered PostCompact writer a second later → true; a "post" in the
#                    same second → false (the accepted strict-`<` residual)
#   V-REAP-COMPACT   housekeeping keeps compaction markers 30 days, reaps other session state at 1 day
#   V-COMPACT-SINCE  a marker with ts in (prior_read_ts, now] → compaction_since_prior:true; a marker
#                    predating the prior read → false (the cross-process INVARIANT between the two hooks)
#   --- Guard-2 short-TTL strict deny + per-agent keying (2026-07-22 check-in SHIP verdict) ---
#   V-DENY-FIRES     in-window (<120s) full→full unchanged re-read, same agent → structured
#                    permissionDecision:"deny" (reason points at existing context), stats event=deny
#                    (band stays strict), agent attributed
#   V-DENY-NOT-RECORDED  a denied read appends NO state record (recording would refresh the
#                    window past actual context residency)
#   V-DENY-GAP/COMPACT/PARTIAL/CHANGED-ALLOWS  outside the window / compaction-marker-since /
#                    partial / changed → allow + log exactly as Phase 1 (observed, not enforced)
#   V-DENY-KILLSWITCH  DHX_READ_DEDUP_DENY_DISABLED=1 → allow, logs strict
#   V-AGENT-SPLIT    parent read then in-window subagent read (agent_id, HP-003) → NOT denied;
#                    per-agent stores (<sid>.jsonl vs <sid>.agent-<id>.jsonl)
#   V-AGENT-WITHIN   the SAME agent's in-window repeat → denied, stats agent=<id>
#   V-AGENT-BADID    unsafe agent_id (path-sep / `..`) → reject-and-disable, nothing written (D-11)
#   --- file_path read byte-exact (2026-10-07 file_path newline row) ---
#   V-NEWLINE-NAME   a Read of an existing file named `<name><LF>` records `<name><LF>`, never
#                    `<name>`; a following in-window read of the DISTINCT file `<name>` is NOT
#                    denied as its re-read (reds against dd4e67f1's `$(jq -r …)` extraction)
#   V-NEWLINE-REREAD the newline-named file's own in-window re-read IS denied (prefilter key)
#   V-NEWLINE-NOCROSS a first read of `<b><LF>` after a read of `<a>` (same size) is NOT denied:
#                    a raw LF split the `grep -F` prefilter into a `"` pattern matching every record
#   V-QUOTE-REREAD   a `"`-named file's in-window re-read IS denied (jq-escaped prefilter key)
#   V-NEWLINE-BADID  a control char in session_id → reject-and-disable (the compaction marker
#                    keys on the id's first line, so a split key must never deny)
#   --- record on success (2026-10-10, CC 2.1.296 `allow_large`; HP-086) ---
#   V-FAILED-RETRY   a whole read with no PostToolUse (refused: byte cap → PostToolUseFailure),
#                    then its `allow_large` retry and a plain whole retry → neither denied, no record
#                    (reds against the record-at-PreToolUse hook: both retries denied, as live)
#   V-PARTIAL-RETRY  a token-cap partial view (1-270 of 1084, truncatedByTokenCap) then the
#                    `allow_large` retry → not denied, logged broad:270 (reds pre-fix: denied)
#   V-PARTIAL-RECORD the record is the DELIVERED range ([1,271); an unflagged short delivery too)
#   V-WHOLE-STILL-DENIES a whole read that arrived, then an in-window `allow_large` re-read → denied
#   V-PDF-PAGES      two `pages` reads of one PDF (type pdf) → not recorded, not denied
#   V-UNCHANGED-STUB CC's `file_unchanged` result → not recorded (no window refresh). LEGACY:
#                    CC <= 2.1.316 only; 2.1.317 removed the stub (an unchanged re-read returns
#                    `text`, recorded like any full read — HP-086). Kept while those builds run.
#   V-PENDING        the Pre fire's re-read line count reaches the record via a per-tool_use_id
#                    pending file, which the Post fire consumes
#   V-POST-SILENT / V-POST-NOTUID / V-POST-BADTUID  Post is silent; records without a
#                    tool_use_id; an unsafe tool_use_id is dropped, never a path
#   HARNESS: every legacy cell drives a read through read_cycle (the Pre fire, then — unless
#   denied — the Post fire reporting the range delivered whole), the success path CC runs.
#   Against a pre-2026-10-10 hook the legacy cells go red on the harness itself (that hook
#   treats the Post envelope as a second read); judge such a run by the record-on-success
#   cells, whose reds are the deny.
#   DHX_PROBE_HOOK overrides the hook under test (drive a pre-fix copy to see the reds).
#   NOTE: legacy measurement sections above run with DHX_READ_DEDUP_DENY_DISABLED=1 (they assert
#   Phase-1 log-only semantics, which the kill-switch preserves exactly).
#
# INVARIANT: token magnitude uses the spike's flat chars/4 proxy (overlap bytes ÷ 4) so the
# live bands are directly comparable to docs/research .../2026-05-24-read-once-token-waste-
# measurement.md. A "full read" models [1,2001) but overlap is clamped to actual file lines.
#
# Run directly: bash tests/probes/probe-read-dedup.sh
# Exit 0 = all pass. Nonzero = at least one [FAIL].
#
# SAFE_FOR_LIVE: yes   (mktemp cache+data via DHX_READ_DEDUP_STATE_DIR + DHX_READ_DEDUP_DATA_DIR;
#                       all writes contained in $SBX — both roots are mktemp subdirs)
# SUITE_TIMEOUT: 90  (172 cells; 2026-12-05: 50.8 s wall / 20.8 CPU-s standalone at load 48 on
#                     32 cores, and 32-35 s in the validation worker at load ~13. On the 30 s default
#                     it timed out whenever the load was too low for the runner to extend the budget:
#                     three of the seven worker attempts that ran it on 2026-12-05, none of which
#                     touched read-dedup)
set -uo pipefail

HOOK="${DHX_PROBE_HOOK:-/home/dhx/repos/hooks/dhx/dhx-read-dedup.sh}"
SBX=$(mktemp -d)
[[ -n "$SBX" && -d "$SBX" ]] || { echo "FAIL fixture setup: mktemp -d failed for SBX (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$SBX"' EXIT
# Split roots (2026-06-09 relocation): STATE stays in the cache root, STATS moves to the data
# root. Sibling subdirs under one mktemp $SBX so assertions can PROVE the separation.
export DHX_READ_DEDUP_STATE_DIR="$SBX/cache"
export DHX_READ_DEDUP_DATA_DIR="$SBX/data"
STATS="$SBX/data/read-dedup-stats.jsonl"
# Guard-2 (2026-07-22): the legacy sections below assert the Phase-1 MEASUREMENT semantics
# (strict/broad events, log-only stdout). With the deny live-by-default, an in-window strict
# re-read would emit deny JSON and log event:"deny" — so measurement assertions run with the
# kill-switch on. The V-DENY / V-AGENT sections at the bottom re-enable it explicitly.
export DHX_READ_DEDUP_DENY_DISABLED=1

PASS=0; FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }
chk()  { if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1 — expected [$3] got [$2]"; fi; }

SID="probe-sid"
# NB: ${2-$SID} (no colon) so an explicitly-empty 2nd arg stays empty (tests empty session_id);
# only an UNSET 2nd arg falls back to the default $SID.
mk()   { printf '{"tool_name":"Read","session_id":"%s","tool_input":{"file_path":"%s"%s}}' "${2-$SID}" "$1" "${3:-}"; }
last() { tail -1 "$STATS" 2>/dev/null; }
field(){ last | jq -r "$1" 2>/dev/null; }

# read_cycle: ONE Read as CC delivers it (2026-10-10 record-on-success split). Feeds the
# PreToolUse envelope on stdin to the hook; unless that fire denied, feeds the matching
# PostToolUse envelope (same tool_use_id, hook_event_name, a text tool_response reporting the
# requested range delivered whole) — the success path. Prints both fires' stdout, returns the
# Pre fire's rc. Cells that need a FAILED or PARTIAL read drive pre_fire / post_fire directly.
# Env prefix assignments (VAR=x read_cycle) reach both fires: bash exports them to the
# function's children.
# with_tx (2026-11-03 witness): a deny now also reads the agent's OWN transcript back to the
# witness read's tool_result line (its tool_use_id) and allows on a compaction boundary before it,
# or on no anchor / unreadable / over the cap. CC always sends transcript_path and writes one
# tool_result line per read; probe envelopes did neither. So every envelope gets a sandbox
# transcript (a subagent's derived file <stem>/subagents/agent-<id>.jsonl for agent_id), and each
# PostToolUse fire appends its anchor line there. Cells testing the check build their own.
PROBE_TX="$SBX/tx/probe-main.jsonl"
# Allocated once here, never inside with_tx: with_tx runs inside $( ) (read_cycle), where a
# directory it created would be invisible to the gate that checks fixtures.
mkdir -p "${PROBE_TX%.jsonl}/subagents"; : > "$PROBE_TX"
[[ -f "$PROBE_TX" && -d "${PROBE_TX%.jsonl}/subagents" ]] || { echo "FAIL fixture setup: probe transcript"; exit 1; }
with_tx() {
  local env aid tp ev tu f
  env=$(cat)
  tp=$(printf '%s' "$env" | jq -r '.transcript_path // ""' 2>/dev/null)
  aid=$(printf '%s' "$env" | jq -r '.agent_id // ""' 2>/dev/null)
  case "$aid" in */*|*..*) aid="" ;; esac
  if [ -z "$tp" ]; then
    tp="$PROBE_TX"
    env=$(printf '%s' "$env" | jq -c --arg tp "$tp" '. + {transcript_path:$tp}' 2>/dev/null || printf '%s' "$env")
  fi
  # A PostToolUse fire means the read arrived: append its tool_result anchor line to the agent's
  # own transcript, as CC does, so a later deny's read-back can find where the witness entered.
  ev=$(printf '%s' "$env" | jq -r '.hook_event_name // ""' 2>/dev/null)
  tu=$(printf '%s' "$env" | jq -r '.tool_use_id // ""' 2>/dev/null)
  if [ "$ev" = "PostToolUse" ] && [ -n "$tu" ]; then
    f="$tp"; [ -n "$aid" ] && f="${tp%.jsonl}/subagents/agent-$aid.jsonl"
    printf '{"type":"user","message":{"content":[{"tool_use_id":"%s","type":"tool_result"}]}}\n' "$tu" >> "$f"
  fi
  printf '%s' "$env"
}
RC_SEQ=0
read_cycle() {
  local env tuid out rc post_out
  env=$(with_tx)
  RC_SEQ=$((RC_SEQ+1))
  tuid="toolu_probe_${BASHPID}_${RC_SEQ}_${RANDOM}"
  env=$(printf '%s' "$env" | jq -c --arg t "$tuid" '. + {tool_use_id:$t}' 2>/dev/null) || {
    printf '%s' "$env" | bash "$HOOK"; return $?; }
  out=$(printf '%s' "$env" | bash "$HOOK"); rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  case "$out" in *'"permissionDecision":"deny"'*) return $rc ;; esac
  post_out=$(printf '%s' "$env" | post_env_whole | with_tx | bash "$HOOK")
  [ -n "$post_out" ] && printf '%s\n' "$post_out"
  return $rc
}
# post_env_whole: stdin = a PreToolUse envelope → its PostToolUse twin, tool_response reporting
# the requested [offset, offset+limit) delivered whole (clamped to the file's lines, as CC does).
# Prints nothing if the file does not exist (CC would have errored: PostToolUseFailure).
post_env_whole() {
  local env p off lim tot n
  env=$(cat)
  p=$(printf '%s' "$env" | jq -j '.tool_input.file_path // ""' 2>/dev/null; printf x); p=${p%x}
  [ -f "$p" ] || return 0
  off=$(printf '%s' "$env" | jq -r '.tool_input.offset // 1'); lim=$(printf '%s' "$env" | jq -r '.tool_input.limit // 2000')
  tot=$(wc -l < "$p"); n=$(( tot - off + 1 )); [ "$n" -gt "$lim" ] && n=$lim; [ "$n" -lt 0 ] && n=0
  post_env "$env" text "$off" "$n" "$tot" false
}
# post_env <pre-envelope> <type> <startLine> <numLines> <totalLines> <truncatedByTokenCap>
# content is what CC delivers, read from disk NOW (2026-11-03, measured on real transcripts):
# delivered to EOF → the remaining text exactly; a shorter delivery → its lines joined by "\n",
# no trailing newline; CRLF arrives as LF. Build the envelope before a mutation to model a
# writer landing between delivery and the PostToolUse fire.
post_env() {
  python3 -I -c '
import sys, json
env = json.loads(sys.argv[1]); ty = sys.argv[2]
s, n, t = int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
p = (env.get("tool_input") or {}).get("file_path", "")
try:
    txt = open(p, encoding="utf-8", errors="replace", newline="").read().replace("\r\n", "\n")
except OSError:
    txt = ""
L = txt.split("\n")
last = len(L) - (1 if txt.endswith("\n") else 0)
c = "\n".join(L[s - 1:]) if s - 1 + n >= last else "\n".join(L[s - 1:s - 1 + n])
f = {"filePath": p, "content": c if ty == "text" else "", "numLines": n, "startLine": s, "totalLines": t}
if sys.argv[6] == "true":
    f["truncatedByTokenCap"] = True
env.update(hook_event_name="PostToolUse", tool_response={"type": ty, "file": f})
print(json.dumps(env, separators=(",", ":")))' "$1" "$2" "$3" "$4" "$5" "$6"
}

# Fixture file: 300 lines.
TF="$SBX/sample.md"; printf 'line%s\n' $(seq 1 300) > "$TF"
SIZE=$(stat -c %s "$TF"); LINES=$(wc -l < "$TF")
EXP_TOK=$(python3 -c "print(int(round($LINES*($SIZE/$LINES)/4)))")

# --- V-LOG-ONLY + V-FIRST-NOOP: first full read ---
OUT=$(mk "$TF" | read_cycle); RC=$?
chk "V-LOG-ONLY stdout-empty (1st read)" "${OUT:-<empty>}" "<empty>"
chk "V-LOG-ONLY exit-0 (1st read)" "$RC" "0"
N1=$(wc -l < "$STATS" 2>/dev/null || echo 0)
chk "V-FIRST-NOOP no stats event on first read" "${N1:-0}" "0"
chk "V-STATE-RECORDED state file has 1 record" "$(wc -l < "$SBX/cache/read-dedup/$SID.jsonl" 2>/dev/null || echo 0)" "1"

# --- V-STRICT: second full read, unchanged ---
OUT=$(mk "$TF" | read_cycle)
chk "V-LOG-ONLY stdout-empty (re-read)" "${OUT:-<empty>}" "<empty>"
chk "V-STRICT event"   "$(field '.event')" "strict"
chk "V-STRICT band"    "$(field '.band')"  "strict"
chk "V-STRICT range"   "$(field '.range|@csv')" "1,2001"
chk "V-STRICT overlap_lines clamped to file" "$(field '.overlap_lines')" "$LINES"
chk "V-STRICT overlap_tokens ≈ size/4 (spike basis)" "$(field '.overlap_tokens')" "$EXP_TOK"

# --- V-BROAD: overlapping partial re-read [10,30) ⊂ prior full (same session) ---
mk "$TF" "$SID" ',"offset":10,"limit":20' | read_cycle
chk "V-BROAD event" "$(field '.event')" "broad"
chk "V-BROAD overlap_lines" "$(field '.overlap_lines')" "20"

# --- V-NEW: re-read of a region never seen [3000,3050) (no overlap with [1,2001)) ---
mk "$TF" "$SID" ',"offset":3000,"limit":50' | read_cycle
chk "V-NEW event" "$(field '.event')" "new"
chk "V-NEW overlap" "$(field '.overlap_lines')" "0"

# --- V-CHANGED: mutate the file, then full read ---
sleep 1; printf 'CHANGED%s\n' $(seq 1 400) > "$TF"
mk "$TF" | read_cycle
chk "V-CHANGED event" "$(field '.event')" "changed"

# --- V-TTL-WINDOW: prior read older than TTL → not waste ---
SBX_T="$SBX/ttl"; mkdir -p "$SBX_T/cache/read-dedup"
TF2="$SBX/aged.md"; printf 'x%s\n' $(seq 1 100) > "$TF2"
MT=$(stat -c %Y "$TF2"); SZ=$(stat -c %s "$TF2"); OLD=$(( $(date +%s) - 5000 ))
printf '{"path":"%s","start":1,"end":2001,"mtime":"%s","size":"%s","ts":%s}\n' "$TF2" "$MT" "$SZ" "$OLD" \
  > "$SBX_T/cache/read-dedup/sidttl.jsonl"
DHX_READ_DEDUP_STATE_DIR="$SBX_T/cache" mk "$TF2" "sidttl" | DHX_READ_DEDUP_STATE_DIR="$SBX_T/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_T/data" read_cycle
chk "V-TTL-WINDOW aged-out prior → no event" "$(wc -l < "$SBX_T/data/read-dedup-stats.jsonl" 2>/dev/null || echo 0)" "0"

# --- V-SANITIZE: unsafe session_ids write nothing, exit 0 ---
SBX_S="$SBX/san"; export_save="$DHX_READ_DEDUP_STATE_DIR"
for bad_sid in "" "a/b" ".." "x/../y"; do
  rm -rf "$SBX_S"; mkdir -p "$SBX_S/cache"
  OUT=$(DHX_READ_DEDUP_STATE_DIR="$SBX_S/cache" mk "$TF" "$bad_sid" | DHX_READ_DEDUP_STATE_DIR="$SBX_S/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_S/data" read_cycle); RC=$?
  WROTE=$(find "$SBX_S/cache/read-dedup" -type f 2>/dev/null | wc -l)
  if [ "$RC" = "0" ] && [ "${OUT:-}" = "" ] && [ "$WROTE" = "0" ]; then
    ok "V-SANITIZE rejected unsafe session_id [${bad_sid:-<empty>}]"
  else
    bad "V-SANITIZE leaked on [${bad_sid:-<empty>}] (rc=$RC out=[$OUT] files=$WROTE)"
  fi
done
export DHX_READ_DEDUP_STATE_DIR="$export_save"

# --- V-REALPATH: symlinked read path recorded resolved ---
SBX_R="$SBX/rp"; mkdir -p "$SBX_R/cache"
LN="$SBX/link.md"; ln -sf "$TF" "$LN"; RP=$(realpath "$LN")
DHX_READ_DEDUP_STATE_DIR="$SBX_R/cache" mk "$LN" "siderp" | DHX_READ_DEDUP_STATE_DIR="$SBX_R/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_R/data" read_cycle
REC_PATH=$(tail -1 "$SBX_R/cache/read-dedup/siderp.jsonl" 2>/dev/null | jq -r '.path' 2>/dev/null)
chk "V-REALPATH path symlink-resolved" "$REC_PATH" "$RP"

# --- V-EOF-CLAMP (drain MED-1): a partial read crossing EOF counts only real lines ---
# [250,450) on a 300-line file overlaps a prior full read only on real lines 250..300 = 51,
# NOT the raw interval 200. Guards the pre-fix overcount that inflated the BROAD band.
SBX_E="$SBX/eof"; mkdir -p "$SBX_E/cache"
TFE="$SBX/eof.md"; printf 'e%s\n' $(seq 1 300) > "$TFE"
runE(){ DHX_READ_DEDUP_STATE_DIR="$SBX_E/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_E/data" read_cycle; }
printf '{"tool_name":"Read","session_id":"sideof","tool_input":{"file_path":"%s"}}' "$TFE" | runE
printf '{"tool_name":"Read","session_id":"sideof","tool_input":{"file_path":"%s","offset":250,"limit":200}}' "$TFE" | runE
EOF_EV=$(tail -1 "$SBX_E/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-EOF-CLAMP event" "$(echo "$EOF_EV" | jq -r '.event')" "broad"
chk "V-EOF-CLAMP overlap clamped to real lines (51, not raw 200)" "$(echo "$EOF_EV" | jq -r '.overlap_lines')" "51"

# --- V-DURABLE-SPLIT (2026-06-09 relocation): STATS lives in the durable data root and survives
# a wipe of the cache dir. This is the whole point of the relocation — a reap of the cache dir
# (skills probe-dhx-sym-parity.sh's unconditional rm -rf, XDG cleanupPeriodDays sweeps) must NOT
# take the durable measurement dataset with it.
SBX_D="$SBX/durable"
TFD="$SBX/durable.md"; printf 'd%s\n' $(seq 1 120) > "$TFD"
runD(){ DHX_READ_DEDUP_STATE_DIR="$SBX_D/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_D/data" read_cycle; }
mkD()  { printf '{"tool_name":"Read","session_id":"sidd","tool_input":{"file_path":"%s"}}' "$TFD"; }
mkD | runD                         # 1st read → STATE only, no event
mkD | runD                         # full re-read of unchanged file → STATS event in the DATA root
chk "V-DURABLE-SPLIT STATS in data root, not cache root" \
    "$([ -s "$SBX_D/data/read-dedup-stats.jsonl" ] && [ ! -e "$SBX_D/cache/read-dedup-stats.jsonl" ] && echo yes || echo no)" "yes"
rm -rf "$SBX_D/cache"              # simulate the skills probe's unconditional cache wipe
chk "V-DURABLE-SPLIT STATS survives a cache-dir wipe" \
    "$([ -s "$SBX_D/data/read-dedup-stats.jsonl" ] && echo survived || echo gone)" "survived"

# --- V-LINECACHE-WRITE: a re-read caches the file's line count into the state record ---
SBX_LC="$SBX/linecache"; mkdir -p "$SBX_LC/cache"
TFL="$SBX/lc.md"; printf 'l%s\n' $(seq 1 250) > "$TFL"
LC_LINES=$(wc -l < "$TFL")
runLC(){ DHX_READ_DEDUP_STATE_DIR="$SBX_LC/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_LC/data" read_cycle; }
mkLC(){ printf '{"tool_name":"Read","session_id":"sidlc","tool_input":{"file_path":"%s"}}' "$TFL"; }
mkLC | runLC                       # 1st read → state record, NO lines field
mkLC | runLC                       # re-read → computes + caches lines
LC_STATE="$SBX_LC/cache/read-dedup/sidlc.jsonl"
chk "V-LINECACHE-WRITE first-read record carries no lines" \
    "$(sed -n '1p' "$LC_STATE" 2>/dev/null | jq -r '.lines // "none"')" "none"
chk "V-LINECACHE-WRITE re-read record caches real line count" \
    "$(tail -1 "$LC_STATE" 2>/dev/null | jq -r '.lines')" "$LC_LINES"

# --- V-LINECACHE-HIT: a cached `lines` on a same-version prior is REUSED, not recounted ---
# Poison a prior record with a deliberately wrong count (999 on a 300-line file) at the file's
# real mtime/size; a full re-read must clamp overlap to the CACHED 999, not recount the real 300.
# (overlap_lines surfacing 999 can ONLY happen if the cache was consulted — teeth for the reuse.)
SBX_HIT="$SBX/lchit"; mkdir -p "$SBX_HIT/cache/read-dedup"
TFH="$SBX/lchit.md"; printf 'h%s\n' $(seq 1 300) > "$TFH"
HMT=$(stat -c %Y "$TFH"); HSZ=$(stat -c %s "$TFH"); HNOW=$(date +%s)
printf '{"path":"%s","start":1,"end":2001,"mtime":"%s","size":"%s","ts":%s,"lines":999}\n' \
    "$TFH" "$HMT" "$HSZ" "$HNOW" > "$SBX_HIT/cache/read-dedup/sidhit.jsonl"
printf '{"tool_name":"Read","session_id":"sidhit","tool_input":{"file_path":"%s"}}' "$TFH" \
  | DHX_READ_DEDUP_STATE_DIR="$SBX_HIT/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_HIT/data" read_cycle
HIT_EV=$(tail -1 "$SBX_HIT/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-LINECACHE-HIT overlap uses cached 999, not recounted 300" \
    "$(echo "$HIT_EV" | jq -r '.overlap_lines')" "999"

# --- V-STATS-ROTATE: durable stats log over the size cap rotates to a single .1 backup ---
SBX_RO="$SBX/rotate"; mkdir -p "$SBX_RO/cache/read-dedup"
TFRO="$SBX/ro.md"; printf 'r%s\n' $(seq 1 100) > "$TFRO"
runRO(){ DHX_READ_DEDUP_STATE_DIR="$SBX_RO/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_RO/data" \
         DHX_READ_DEDUP_STATS_MAX_BYTES=50 read_cycle; }
mkRO(){ printf '{"tool_name":"Read","session_id":"sidro","tool_input":{"file_path":"%s"}}' "$TFRO"; }
mkRO | runRO                       # 1st read (state only; housekeeping writes the marker)
mkRO | runRO                       # re-read → strict event (~130 B > the 50-B cap)
rm -f "$SBX_RO/cache/read-dedup/.last-cleanup"   # force housekeeping to re-run next read
mkRO | runRO                       # housekeeping sees STATS > cap → rotate to .1, then append fresh
chk "V-STATS-ROTATE .1 backup created when stats exceed cap" \
    "$([ -s "$SBX_RO/data/read-dedup-stats.jsonl.1" ] && echo yes || echo no)" "yes"
chk "V-STATS-ROTATE current log reset to a fresh post-rotation event" \
    "$(wc -l < "$SBX_RO/data/read-dedup-stats.jsonl" 2>/dev/null || echo 0)" "1"

# ============================ Phase-2a telemetry (2026-06-25 council) ============================

# --- V-SEQ-RECORD + V-GAP-S/READS: state records carry seq; re-read events carry the gap fields ---
SBX_SQ="$SBX/seq"; mkdir -p "$SBX_SQ/cache"
TFS="$SBX/seq.md"; printf 's%s\n' $(seq 1 150) > "$TFS"
runSQ(){ DHX_READ_DEDUP_STATE_DIR="$SBX_SQ/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_SQ/data" read_cycle; }
mkSQ(){ printf '{"tool_name":"Read","session_id":"sidsq","tool_input":{"file_path":"%s"}}' "$TFS"; }
mkSQ | runSQ; sleep 1; mkSQ | runSQ      # read 1 (seq 1, no event) → read 2 (seq 2, strict event)
SQ_STATE="$SBX_SQ/cache/read-dedup/sidsq.jsonl"
chk "V-SEQ-RECORD first record seq=1"  "$(sed -n '1p' "$SQ_STATE" 2>/dev/null | jq -r '.seq')" "1"
chk "V-SEQ-RECORD second record seq=2" "$(sed -n '2p' "$SQ_STATE" 2>/dev/null | jq -r '.seq')" "2"
SQ_EV=$(tail -1 "$SBX_SQ/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-GAP-S present on strict event (≥0)" \
    "$(echo "$SQ_EV" | jq -r 'if (.gap_s != null and .gap_s >= 0) then "yes" else "no" end')" "yes"
chk "V-GAP-READS strict re-read gap_reads=1" "$(echo "$SQ_EV" | jq -r '.gap_reads')" "1"
chk "V-GAP compaction_since_prior false (no marker)" "$(echo "$SQ_EV" | jq -r '.compaction_since_prior')" "false"

# --- V-CHANGED-SIZING: changed re-read with a cached prior snapshot → full + real diff sized ---
SBX_CS="$SBX/chsize"; mkdir -p "$SBX_CS/cache"
TFC="$SBX/chsize.md"; printf 'orig%s\n' $(seq 1 200) > "$TFC"
runCS(){ DHX_READ_DEDUP_STATE_DIR="$SBX_CS/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_CS/data" read_cycle; }
mkCS(){ printf '{"tool_name":"Read","session_id":"sidcs","tool_input":{"file_path":"%s"}}' "$TFC"; }
mkCS | runCS                              # full read v1 → snapshot cached
sleep 1; printf 'orig%s\n' $(seq 1 205) > "$TFC"   # +5 lines → small diff vs full
mkCS | runCS                              # changed re-read → sized
CS_EV=$(tail -1 "$SBX_CS/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-CHANGED-SIZING event"                       "$(echo "$CS_EV" | jq -r '.event')" "changed"
chk "V-CHANGED-SIZING full_tokens > 0"             "$(echo "$CS_EV" | jq -r 'if .full_tokens > 0 then "yes" else "no" end')" "yes"
chk "V-CHANGED-SIZING prior_snapshot_available"    "$(echo "$CS_EV" | jq -r '.prior_snapshot_available')" "true"
chk "V-CHANGED-SIZING prior_full"                  "$(echo "$CS_EV" | jq -r '.prior_full')" "true"
chk "V-CHANGED-SIZING diff_tokens sized & < full (the substitute win)" \
    "$(echo "$CS_EV" | jq -r 'if (.diff_tokens >= 0 and .diff_tokens < .full_tokens) then "yes" else "no" end')" "yes"
chk "V-CHANGED-SIZING overlap_tokens stays 0 (additive: zero UNCHANGED overlap)" \
    "$(echo "$CS_EV" | jq -r '.overlap_tokens')" "0"

# --- V-CHANGED-NOSNAP: changed re-read over the snapshot cap → unsized diff, full still sized ---
SBX_NS="$SBX/nosnap"; mkdir -p "$SBX_NS/cache"
TFN="$SBX/nosnap.md"; printf 'big%s\n' $(seq 1 200) > "$TFN"
runNS(){ DHX_READ_DEDUP_STATE_DIR="$SBX_NS/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_NS/data" \
         DHX_READ_DEDUP_SNAPSHOT_MAX_BYTES=10 read_cycle; }   # 10 B cap → every file skipped
mkNS(){ printf '{"tool_name":"Read","session_id":"sidns","tool_input":{"file_path":"%s"}}' "$TFN"; }
mkNS | runNS                              # full read v1 → snapshot SKIPPED (over cap)
sleep 1; printf 'big%s\n' $(seq 1 210) > "$TFN"
mkNS | runNS                              # changed re-read → no snapshot to diff
NS_EV=$(tail -1 "$SBX_NS/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-CHANGED-NOSNAP prior_snapshot_available false (over cap)" "$(echo "$NS_EV" | jq -r '.prior_snapshot_available')" "false"
chk "V-CHANGED-NOSNAP diff_tokens unsized sentinel -1"           "$(echo "$NS_EV" | jq -r '.diff_tokens')" "-1"
chk "V-CHANGED-NOSNAP full_tokens still sized (>0)"              "$(echo "$NS_EV" | jq -r 'if .full_tokens > 0 then "yes" else "no" end')" "yes"
chk "V-CHANGED-NOSNAP no content snapshot written (over cap)"    "$(find "$SBX_NS/cache/read-dedup/content" -type f 2>/dev/null | wc -l)" "0"

# --- V-COMPACT-MARKER: the PreCompact companion writes {ts,trigger}; defaults + sanitizes ---
MARKER="/home/dhx/repos/hooks/dhx/dhx-read-dedup-compact-marker.sh"
SBX_CM="$SBX/cmark"; mkdir -p "$SBX_CM/cache"
runCM(){ DHX_READ_DEDUP_STATE_DIR="$SBX_CM/cache" bash "$MARKER"; }
OUT=$(printf '{"session_id":"sidcm","trigger":"manual","hook_event_name":"PreCompact"}' | runCM); RC=$?
chk "V-COMPACT-MARKER stdout-empty (PreCompact stdout = summariser instructions, HP-067)" "${OUT:-<empty>}" "<empty>"
chk "V-COMPACT-MARKER exit-0" "$RC" "0"
CM_FILE="$SBX_CM/cache/read-dedup/compaction/sidcm.jsonl"
chk "V-COMPACT-MARKER trigger recorded" "$(tail -1 "$CM_FILE" 2>/dev/null | jq -r '.trigger')" "manual"
chk "V-COMPACT-MARKER ts numeric"       "$(tail -1 "$CM_FILE" 2>/dev/null | jq -r 'if (.ts|type)=="number" then "yes" else "no" end')" "yes"
printf '{"session_id":"sidcm2"}' | runCM   # absent trigger → "unknown"
chk "V-COMPACT-MARKER absent trigger → unknown" "$(tail -1 "$SBX_CM/cache/read-dedup/compaction/sidcm2.jsonl" 2>/dev/null | jq -r '.trigger')" "unknown"
for bad_sid in "" "a/b" ".."; do
  rm -rf "$SBX_CM/cache/read-dedup/compaction"
  printf '{"session_id":"%s","trigger":"auto"}' "$bad_sid" | runCM
  chk "V-COMPACT-MARKER sanitize [${bad_sid:-<empty>}] writes nothing" \
      "$(find "$SBX_CM/cache/read-dedup/compaction" -type f 2>/dev/null | wc -l)" "0"
done

# --- V-COMPACT-EVENT: each line says which side of the compaction it marks (HP-104, 2026-11-04) ---
# PreCompact fires when a (pre)computed summary STARTS; PostCompact at the context swap. `ts` stays the
# FIRST key and numeric — cross-repo triggers-dedupe.cjs lastCompactionTs() reads only the last line's ts.
rm -rf "$SBX_CM/cache/read-dedup/compaction"
printf '{"session_id":"sidev","trigger":"auto","hook_event_name":"PreCompact"}'  | runCM
OUT=$(printf '{"session_id":"sidev","trigger":"auto","hook_event_name":"PostCompact"}' | runCM); RC=$?
printf '{"session_id":"sidev","trigger":"auto"}' | runCM
EV_FILE="$SBX_CM/cache/read-dedup/compaction/sidev.jsonl"
chk "V-COMPACT-EVENT events in order (pre, post, absent→unknown)" "$(jq -r '.event' "$EV_FILE" 2>/dev/null | tr '\n' ',')" "pre,post,unknown,"
chk "V-COMPACT-EVENT PostCompact run is silent + exit 0" "${OUT:-<empty>}|$RC" "<empty>|0"
chk "V-COMPACT-EVENT ts stays the first key, numeric" \
    "$(jq -r '(keys_unsorted[0]) + ":" + (.ts|type)' "$EV_FILE" 2>/dev/null | sort -u | tr '\n' ',')" "ts:number,"
MANIFEST="${DHX_PROBE_READ_DEDUP_MANIFEST:-/home/dhx/repos/hooks/dhx-plugin/plugins/dhx/hooks/hooks.json}"   # override: positive control against a pre-fix manifest
for evn in PreCompact PostCompact; do
  chk "V-COMPACT-EVENT writer registered on $evn" \
      "$(jq -r --arg e "$evn" '[.hooks[$e][]?.hooks[]?.command | select(test("dhx-read-dedup-compact-marker\\.sh"))] | length' "$MANIFEST" 2>/dev/null)" "1"
done

# --- V-COMPACT-SINCE-POST: the precompute shape — the summary STARTED before the prior read (its "pre"
# line predates it) and the context swapped after it. Without the "post" line the reader misses the
# compaction (the 2026-11-03 join's 8 precomputed misses); the PostCompact writer's line closes it.
for arm in without with; do
  SBX_CP="$SBX/cpost-$arm"; mkdir -p "$SBX_CP/cache/read-dedup/compaction"
  TFCP="$SBX/cpost-$arm.md"; printf 'p%s\n' $(seq 1 120) > "$TFCP"
  printf '{"ts":%s,"trigger":"auto","event":"pre"}\n' "$(( $(date +%s) - 300 ))" \
    > "$SBX_CP/cache/read-dedup/compaction/sidcp$arm.jsonl"      # summary started 5 min ago
  runCP(){ DHX_READ_DEDUP_STATE_DIR="$SBX_CP/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_CP/data" read_cycle; }
  mkCP(){ printf '{"tool_name":"Read","session_id":"sidcp%s","tool_input":{"file_path":"%s"}}' "$arm" "$TFCP"; }
  mkCP | runCP                                                     # prior read, after the summary started
  sleep 1
  [ "$arm" = with ] && printf '{"session_id":"sidcp%s","trigger":"auto","hook_event_name":"PostCompact"}' "$arm" \
    | DHX_READ_DEDUP_STATE_DIR="$SBX_CP/cache" bash "$MARKER"     # the swap lands
  sleep 1; mkCP | runCP                                            # re-read
  CP_EV=$(tail -1 "$SBX_CP/data/read-dedup-stats.jsonl" 2>/dev/null)
  want=false; [ "$arm" = with ] && want=true
  chk "V-COMPACT-SINCE-POST $arm the post line → compaction_since_prior:$want" "$(echo "$CP_EV" | jq -r '.compaction_since_prior')" "$want"
done

# --- V-COMPACT-SAME-SECOND: the one attributed 2026-11-03 baseline miss (2026-10-14 08:46:11, a subagent
# swap in the prior read's own second). Markers are whole seconds and the reader takes prior_ts < mts, so a
# "pre" line in that second never counts (the pre-fix path's miss). The delivered PostCompact writer closes it
# only when its line lands a later second — measured for subagents (post lands 4.9–280 s after the boundary
# stamp, read-dedup re-join 2026-11-18). A post line in the same second, the main-agent shape (~0.7 s early),
# stays a miss: the strict `<` is the accepted residual of the 2026-11-04 decision, pinned here.
for arm in pre-only post-later post-same; do
  SBX_SS="$SBX/csame-$arm"; mkdir -p "$SBX_SS/cache/read-dedup/compaction"
  TFSS="$SBX/csame-$arm.md"; printf 's%s\n' $(seq 1 120) > "$TFSS"
  SS_SID="sidss${arm//-/}"; SS_MK="$SBX_SS/cache/read-dedup/compaction/$SS_SID.jsonl"
  runSS(){ DHX_READ_DEDUP_STATE_DIR="$SBX_SS/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_SS/data" read_cycle; }
  mkSS(){ printf '{"tool_name":"Read","session_id":"%s","tool_input":{"file_path":"%s"}}' "$SS_SID" "$TFSS"; }
  mkSS | runSS >/dev/null                                          # prior read
  SS_PRIOR=$(tail -1 "$SBX_SS/cache/read-dedup/$SS_SID.jsonl" 2>/dev/null | jq -r '.ts // empty')
  printf '{"ts":%s,"trigger":"auto","event":"pre"}\n' "${SS_PRIOR:-0}" > "$SS_MK"     # pre in the prior read's second
  [ "$arm" = post-same ] && printf '{"ts":%s,"trigger":"auto","event":"post"}\n' "${SS_PRIOR:-0}" >> "$SS_MK"
  sleep 1
  # The swap: the writer runs only if the manifest registers it on PostCompact — the pre-fix path did not.
  SS_REG=$(jq -r '[.hooks.PostCompact[]?.hooks[]?.command | select(test("dhx-read-dedup-compact-marker\\.sh"))] | length' "$MANIFEST" 2>/dev/null)
  [ "$arm" = post-later ] && [ "${SS_REG:-0}" -ge 1 ] && printf '{"session_id":"%s","trigger":"auto","hook_event_name":"PostCompact"}' "$SS_SID" \
    | DHX_READ_DEDUP_STATE_DIR="$SBX_SS/cache" bash "$MARKER"      # the real writer, a later second
  sleep 1; mkSS | runSS >/dev/null                                 # re-read
  SS_EV=$(tail -1 "$SBX_SS/data/read-dedup-stats.jsonl" 2>/dev/null)
  want=false; [ "$arm" = post-later ] && want=true
  chk "V-COMPACT-SAME-SECOND prior_ts read from state" "$([ -n "$SS_PRIOR" ] && echo yes || echo no)" "yes"
  chk "V-COMPACT-SAME-SECOND $arm → compaction_since_prior:$want" "$(echo "$SS_EV" | jq -r '.compaction_since_prior')" "$want"
done

# --- V-REAP-COMPACT: housekeeping keeps compaction markers 30 days, other session state 1 day ---
SBX_RP="$SBX/reapc"; RPD="$SBX_RP/cache/read-dedup"; mkdir -p "$RPD/compaction"
printf '{"ts":1,"trigger":"auto","event":"pre"}\n' > "$RPD/compaction/sid3d.jsonl";  touch -d '3 days ago'  "$RPD/compaction/sid3d.jsonl"
printf '{"ts":1,"trigger":"auto","event":"pre"}\n' > "$RPD/compaction/sid40d.jsonl"; touch -d '40 days ago' "$RPD/compaction/sid40d.jsonl"
printf '{"path":"/x","start":1,"end":2,"ts":1}\n'  > "$RPD/sidstale.jsonl";          touch -d '3 days ago'  "$RPD/sidstale.jsonl"
TFRP="$SBX/reapc.md"; printf 'q%s\n' $(seq 1 10) > "$TFRP"
printf '{"tool_name":"Read","session_id":"sidrp","tool_input":{"file_path":"%s"}}' "$TFRP" \
  | DHX_READ_DEDUP_STATE_DIR="$SBX_RP/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_RP/data" read_cycle >/dev/null   # no .last-cleanup → housekeeping runs
chk "V-REAP-COMPACT 3-day-old marker kept"        "$([ -f "$RPD/compaction/sid3d.jsonl" ] && echo kept || echo reaped)" "kept"
chk "V-REAP-COMPACT 40-day-old marker reaped"     "$([ -f "$RPD/compaction/sid40d.jsonl" ] && echo kept || echo reaped)" "reaped"
chk "V-REAP-COMPACT 3-day-old session state reaped" "$([ -f "$RPD/sidstale.jsonl" ] && echo kept || echo reaped)" "reaped"

# --- V-COMPACT-SINCE: the cross-process INVARIANT — marker in (prior_ts, now] flips the flag ---
SBX_CSN="$SBX/csince"; mkdir -p "$SBX_CSN/cache/read-dedup/compaction"
TFCS="$SBX/csince.md"; printf 'c%s\n' $(seq 1 120) > "$TFCS"
runCSN(){ DHX_READ_DEDUP_STATE_DIR="$SBX_CSN/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_CSN/data" read_cycle; }
mkCSN(){ printf '{"tool_name":"Read","session_id":"sidcsn","tool_input":{"file_path":"%s"}}' "$TFCS"; }
mkCSN | runCSN                            # 1st read at T1
sleep 1; printf '{"ts":%s,"trigger":"auto"}\n' "$(date +%s)" > "$SBX_CSN/cache/read-dedup/compaction/sidcsn.jsonl"  # marker T2
sleep 1; mkCSN | runCSN                   # re-read at T3 → marker T2 ∈ (T1,T3]
CSN_EV=$(tail -1 "$SBX_CSN/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-COMPACT-SINCE marker between prior read and now → true" "$(echo "$CSN_EV" | jq -r '.compaction_since_prior')" "true"
# negative teeth: a marker PREDATING the prior read must NOT count
SBX_CN2="$SBX/csince2"; mkdir -p "$SBX_CN2/cache/read-dedup/compaction"
TFC2="$SBX/csince2.md"; printf 'c%s\n' $(seq 1 120) > "$TFC2"
printf '{"ts":%s,"trigger":"manual"}\n' "$(( $(date +%s) - 100 ))" > "$SBX_CN2/cache/read-dedup/compaction/sidcn2.jsonl"
runCN2(){ DHX_READ_DEDUP_STATE_DIR="$SBX_CN2/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_CN2/data" read_cycle; }
mkCN2(){ printf '{"tool_name":"Read","session_id":"sidcn2","tool_input":{"file_path":"%s"}}' "$TFC2"; }
mkCN2 | runCN2                            # 1st read AFTER the stale marker
sleep 1; mkCN2 | runCN2                   # re-read → stale marker predates prior read → false
CN2_EV=$(tail -1 "$SBX_CN2/data/read-dedup-stats.jsonl" 2>/dev/null)
chk "V-COMPACT-SINCE marker predating prior read → false" "$(echo "$CN2_EV" | jq -r '.compaction_since_prior')" "false"

# ============================ Guard-2 short-TTL strict deny (2026-07-22) ============================
# The check-in's SHIP verdict: full->full unchanged re-read, same agent, gap < 120s, no
# compaction since prior → permissionDecision:"deny" (content still in context; the reason is
# the substitute). Everything outside the gate allows + logs as before. Denied reads are NOT
# recorded (recording would refresh the window past actual context residency).

runDN(){ DHX_READ_DEDUP_STATE_DIR="$SBX_DN/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_DN/data" \
         DHX_READ_DEDUP_DENY_DISABLED=0 read_cycle; }
mkDN(){ printf '{"tool_name":"Read","session_id":"siddn","tool_input":{"file_path":"%s"%s}%s}' "$TFDN" "${1:-}" "${2:-}"; }
DN_STATS(){ tail -1 "$SBX_DN/data/read-dedup-stats.jsonl" 2>/dev/null; }

# --- V-DENY-FIRES: full read, then in-window full re-read → structured deny, stats deny, not recorded ---
SBX_DN="$SBX/deny"; mkdir -p "$SBX_DN/cache"
TFDN="$SBX/deny.md"; printf 'd%s\n' $(seq 1 200) > "$TFDN"
mkDN | runDN                                 # 1st full read → record only
OUT=$(mkDN | runDN); RC=$?
chk "V-DENY-FIRES exit-0" "$RC" "0"
chk "V-DENY-FIRES permissionDecision=deny" "$(echo "$OUT" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" "deny"
chk "V-DENY-FIRES reason points at existing context" \
    "$(echo "$OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' 2>/dev/null | grep -c 'already in your context')" "1"
chk "V-DENY-FIRES stats event=deny" "$(DN_STATS | jq -r '.event')" "deny"
chk "V-DENY-FIRES stats band stays strict" "$(DN_STATS | jq -r '.band')" "strict"
chk "V-DENY-FIRES stats agent=main" "$(DN_STATS | jq -r '.agent')" "main"
chk "V-DENY-NOT-RECORDED denied read appends no state record" \
    "$(wc -l < "$SBX_DN/cache/read-dedup/siddn.jsonl" 2>/dev/null || echo 0)" "1"

# --- V-DENY-GAP-ALLOWS: prior full read OUTSIDE the 120s window (but inside TTL) → allow, strict ---
SBX_DN="$SBX/denygap"; mkdir -p "$SBX_DN/cache/read-dedup"
TFDN="$SBX/denygap.md"; printf 'g%s\n' $(seq 1 150) > "$TFDN"
GMT=$(stat -c %Y "$TFDN"); GSZ=$(stat -c %s "$TFDN"); GOLD=$(( $(date +%s) - 300 ))
printf '{"path":"%s","start":1,"end":2001,"mtime":"%s","size":"%s","ts":%s,"seq":1}\n' \
    "$TFDN" "$GMT" "$GSZ" "$GOLD" > "$SBX_DN/cache/read-dedup/siddn.jsonl"
OUT=$(mkDN | runDN)
chk "V-DENY-GAP-ALLOWS stdout empty at gap=300s" "${OUT:-<empty>}" "<empty>"
chk "V-DENY-GAP-ALLOWS logs strict (observed, not enforced)" "$(DN_STATS | jq -r '.event')" "strict"

# --- V-DENY-COMPACT-ALLOWS: in-window BUT a compaction marker since the prior read → allow ---
SBX_DN="$SBX/denycmp"; mkdir -p "$SBX_DN/cache/read-dedup/compaction"
TFDN="$SBX/denycmp.md"; printf 'c%s\n' $(seq 1 150) > "$TFDN"
mkDN | runDN; sleep 1                        # 1st read at T1
printf '{"ts":%s,"trigger":"auto"}\n' "$(date +%s)" > "$SBX_DN/cache/read-dedup/compaction/siddn.jsonl"
sleep 1
OUT=$(mkDN | runDN)
chk "V-DENY-COMPACT-ALLOWS stdout empty (marker in window)" "${OUT:-<empty>}" "<empty>"
chk "V-DENY-COMPACT-ALLOWS compaction_since_prior true" "$(DN_STATS | jq -r '.compaction_since_prior')" "true"

# --- V-DENY-PARTIAL-ALLOWS: in-window partial re-read → broad, never denied ---
SBX_DN="$SBX/denypart"; mkdir -p "$SBX_DN/cache"
TFDN="$SBX/denypart.md"; printf 'p%s\n' $(seq 1 150) > "$TFDN"
mkDN | runDN
OUT=$(mkDN ',"offset":10,"limit":20' | runDN)
chk "V-DENY-PARTIAL-ALLOWS stdout empty" "${OUT:-<empty>}" "<empty>"
chk "V-DENY-PARTIAL-ALLOWS logs broad" "$(DN_STATS | jq -r '.event')" "broad"

# --- V-DENY-CHANGED-ALLOWS: in-window re-read of a CHANGED file → allow (legitimate re-read) ---
SBX_DN="$SBX/denychg"; mkdir -p "$SBX_DN/cache"
TFDN="$SBX/denychg.md"; printf 'h%s\n' $(seq 1 150) > "$TFDN"
mkDN | runDN; sleep 1; printf 'h%s\n' $(seq 1 160) > "$TFDN"
OUT=$(mkDN | runDN)
chk "V-DENY-CHANGED-ALLOWS stdout empty" "${OUT:-<empty>}" "<empty>"
chk "V-DENY-CHANGED-ALLOWS logs changed" "$(DN_STATS | jq -r '.event')" "changed"

# --- V-DENY-KILLSWITCH: same in-window strict shape with the kill-switch → allow, logs strict ---
SBX_DN="$SBX/denykill"; mkdir -p "$SBX_DN/cache"
TFDN="$SBX/denykill.md"; printf 'k%s\n' $(seq 1 150) > "$TFDN"
runKILL(){ DHX_READ_DEDUP_STATE_DIR="$SBX_DN/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_DN/data" \
           DHX_READ_DEDUP_DENY_DISABLED=1 read_cycle; }
mkDN | runKILL
OUT=$(mkDN | runKILL)
chk "V-DENY-KILLSWITCH stdout empty" "${OUT:-<empty>}" "<empty>"
chk "V-DENY-KILLSWITCH logs strict (observed)" "$(DN_STATS | jq -r '.event')" "strict"

# ============================ Guard-2 per-agent keying (2026-07-22) ============================
# HP-003: subagent tool calls carry the parent's session_id + their own agent_id. STATE keys
# per (session, agent) so a parent-then-subagent pair is NOT a strict double-read (the
# subagent's context lacks the file — denying it is the blind-work FP class), while a repeat
# WITHIN one agent's context still denies. Parent store keeps the un-suffixed name.

# --- V-AGENT-SPLIT: parent read, then in-window subagent read of the same path → allow ---
SBX_AG="$SBX/agent"; mkdir -p "$SBX_AG/cache"
TFAG="$SBX/agent.md"; printf 'a%s\n' $(seq 1 150) > "$TFAG"
runAG(){ DHX_READ_DEDUP_STATE_DIR="$SBX_AG/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_AG/data" \
         DHX_READ_DEDUP_DENY_DISABLED=0 read_cycle; }
mkAG(){ printf '{"tool_name":"Read","session_id":"sidag","tool_input":{"file_path":"%s"}%s}' "$TFAG" "${1:-}"; }
mkAG | runAG                                 # parent full read
OUT=$(mkAG ',"agent_id":"agentA"' | runAG)   # subagent's FIRST read, in-window
chk "V-AGENT-SPLIT subagent first read not denied" "${OUT:-<empty>}" "<empty>"
chk "V-AGENT-SPLIT subagent store created (.agent-agentA)" \
    "$([ -f "$SBX_AG/cache/read-dedup/sidag.agent-agentA.jsonl" ] && echo yes || echo no)" "yes"
chk "V-AGENT-SPLIT parent store un-suffixed, 1 record" \
    "$(wc -l < "$SBX_AG/cache/read-dedup/sidag.jsonl" 2>/dev/null || echo 0)" "1"

# --- V-AGENT-WITHIN: the SAME subagent's in-window full re-read → denied, agent attributed ---
OUT=$(mkAG ',"agent_id":"agentA"' | runAG)
chk "V-AGENT-WITHIN same-agent repeat denied" "$(echo "$OUT" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" "deny"
chk "V-AGENT-WITHIN stats agent=agentA" "$(tail -1 "$SBX_AG/data/read-dedup-stats.jsonl" 2>/dev/null | jq -r '.agent')" "agentA"

# --- V-AGENT-BADID: unsafe agent_id (filename component) → reject-and-disable, nothing written ---
SBX_AB="$SBX/agentbad"; mkdir -p "$SBX_AB/cache"
for bad_aid in "a/b" ".." 'x\y'; do
  OUT=$(printf '{"tool_name":"Read","session_id":"sidab","tool_input":{"file_path":"%s"},"agent_id":"%s"}' "$TFAG" "$bad_aid" \
    | DHX_READ_DEDUP_STATE_DIR="$SBX_AB/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_AB/data" DHX_READ_DEDUP_DENY_DISABLED=0 read_cycle); RC=$?
  WROTE=$(find "$SBX_AB/cache/read-dedup" -type f 2>/dev/null | wc -l)
  if [ "$RC" = "0" ] && [ "${OUT:-}" = "" ] && [ "$WROTE" = "0" ]; then
    ok "V-AGENT-BADID rejected unsafe agent_id [$bad_aid]"
  else
    bad "V-AGENT-BADID leaked on [$bad_aid] (rc=$RC out=[$OUT] files=$WROTE)"
  fi
done

# --- V-NEWLINE-*: file_path is read byte-exact (2026-10-07 file_path newline row) ---
SBX_NL="$SBX/newline"; mkdir -p "$SBX_NL/cache" "$SBX_NL/w"
runNL(){ DHX_READ_DEDUP_STATE_DIR="$SBX_NL/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_NL/data" \
         DHX_READ_DEDUP_DENY_DISABLED=0 read_cycle; }
mkNL(){ printf '{"tool_name":"Read","session_id":"%s","tool_input":{"file_path":%s}}' "${2:-sidnl}" \
          "$(jq -cn --arg p "$1" '$p')"; }   # JSON-encoded, so a trailing LF survives as \n
NLW=$(realpath "$SBX_NL/w")
printf 'plain\n' > "$NLW/n"; printf 'newline-named\n' > "$NLW/n"$'\n'
OUT=$(mkNL "$NLW/n"$'\n' | runNL)
chk "V-NEWLINE-NAME first read of <n><LF> not denied" "${OUT:-<empty>}" "<empty>"
chk "V-NEWLINE-NAME recorded path is <n><LF>, byte-exact" \
    "$(tail -1 "$SBX_NL/cache/read-dedup/sidnl.jsonl" 2>/dev/null | jq -r --arg p "$NLW/n"$'\n' '.path == $p')" "true"
OUT=$(mkNL "$NLW/n" | runNL)
chk "V-NEWLINE-NAME distinct <n> not denied as a re-read of <n><LF>" "${OUT:-<empty>}" "<empty>"
OUT=$(mkNL "$NLW/n"$'\n' | runNL)
chk "V-NEWLINE-REREAD <n><LF> own in-window re-read denied" \
    "$(echo "$OUT" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" "deny"
printf 'same\n' > "$NLW/a"; printf 'same\n' > "$NLW/b"$'\n'; touch -r "$NLW/a" "$NLW/b"$'\n'
mkNL "$NLW/a" sidnc | runNL >/dev/null
OUT=$(mkNL "$NLW/b"$'\n' sidnc | runNL)
chk "V-NEWLINE-NOCROSS first read of <b><LF> after <a> not denied" "${OUT:-<empty>}" "<empty>"
printf 'quoted\n' > "$NLW/q\"x"
mkNL "$NLW/q\"x" sidq | runNL >/dev/null
OUT=$(mkNL "$NLW/q\"x" sidq | runNL)
chk "V-QUOTE-REREAD a quote-named file's in-window re-read denied" \
    "$(echo "$OUT" | jq -r '.hookSpecificOutput.permissionDecision' 2>/dev/null)" "deny"
OUT=$(mkNL "$NLW/a" "sid"'\n'"x" | runNL); RC=$?
WROTE=$(find "$SBX_NL/cache/read-dedup" -maxdepth 1 -name 'sid*x*' 2>/dev/null | wc -l)
chk "V-NEWLINE-BADID control char in session_id → silent, nothing written" "$RC:${OUT:-<empty>}:$WROTE" "0:<empty>:0"

# ============================ Record on success (2026-10-10, CC 2.1.296 `allow_large`) ============================
# The PostToolUse fire records what ARRIVED (HP-086); PreToolUse never records. These cells drive
# the two fires by hand to model the paths read_cycle cannot: a read that FAILED (no PostToolUse —
# CC fires PostToolUseFailure), a token-cap PARTIAL view, and non-text results. The first two
# were denied live on 2026-10-10 under the record-at-PreToolUse hook (reports/2026-10-09-cc-2.1.296-
# version-triggers/README.md § "Read-dedup and Read's new `allow_large`"); against that hook
# (DHX_PROBE_HOOK=<pre-fix copy>) V-FAILED-RETRY and V-PARTIAL-RETRY go red on the deny itself.
SBX_RS="$SBX/recsuccess"; mkdir -p "$SBX_RS/cache"
runRS(){ with_tx | DHX_READ_DEDUP_STATE_DIR="$SBX_RS/cache" DHX_READ_DEDUP_DATA_DIR="$SBX_RS/data" \
         DHX_READ_DEDUP_DENY_DISABLED=0 bash "$HOOK"; }
# mkRS <file> <session> <tool_use_id> <extra tool_input JSON>
mkRS(){ jq -cn --arg f "$1" --arg s "$2" --arg t "$3" --argjson x "$4" \
          '{tool_name:"Read",session_id:$s,tool_use_id:$t,tool_input:({file_path:$f}+$x)}'; }
RS_REC(){ wc -l < "$SBX_RS/cache/read-dedup/$1.jsonl" 2>/dev/null || echo 0; }
RS_EV(){ tail -1 "$SBX_RS/data/read-dedup-stats.jsonl" 2>/dev/null; }
RS_DENY(){ [ -n "$1" ] || { echo allow; return; }
           printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecision // "allow"' 2>/dev/null || echo unparsed; }
TFRS="$SBX/oversized.md"; printf 'o%s\n' $(seq 1 1084) > "$TFRS"

# --- V-FAILED-RETRY: whole read refused (byte cap → PostToolUseFailure, no PostToolUse), then the
# `allow_large: true` retry CC recommends, then a plain whole retry → neither denied, nothing recorded.
OUT=$(mkRS "$TFRS" sidfail t1 '{}' | runRS)
chk "V-FAILED-RETRY first (failing) read not denied" "$(RS_DENY "$OUT")" "allow"
OUT=$(mkRS "$TFRS" sidfail t2 '{"allow_large":true}' | runRS)
chk "V-FAILED-RETRY allow_large retry of a failed read NOT denied" "$(RS_DENY "$OUT")" "allow"
OUT=$(mkRS "$TFRS" sidfail t3 '{}' | runRS)
chk "V-FAILED-RETRY plain whole retry of a failed read NOT denied" "$(RS_DENY "$OUT")" "allow"
chk "V-FAILED-RETRY no state record for reads that never arrived" "$(RS_REC sidfail)" "0"

# --- V-PARTIAL-RETRY: token-cap partial view (lines 1-270 of 1084, truncatedByTokenCap) recorded as
# what arrived; the allow_large retry is a broad re-read, not strict → not denied.
E1=$(mkRS "$TFRS" sidpart t1 '{}')
OUT=$(printf '%s' "$E1" | runRS)
chk "V-PARTIAL-RETRY first read not denied" "$(RS_DENY "$OUT")" "allow"
OUT=$(post_env "$E1" text 1 270 1084 true | runRS); RC=$?
chk "V-POST-SILENT PostToolUse fire: empty stdout, exit 0" "$RC:${OUT:-<empty>}" "0:<empty>"
chk "V-PARTIAL-RECORD records the delivered range [1,271), not [1,2001)" \
    "$(tail -1 "$SBX_RS/cache/read-dedup/sidpart.jsonl" 2>/dev/null | jq -r '[.start,.end]|@csv')" "1,271"
OUT=$(mkRS "$TFRS" sidpart t2 '{"allow_large":true}' | runRS)
chk "V-PARTIAL-RETRY allow_large retry of a partial view NOT denied" "$(RS_DENY "$OUT")" "allow"
chk "V-PARTIAL-RETRY retry logged broad (overlap = the 270 delivered lines)" \
    "$(RS_EV | jq -r '"\(.event):\(.overlap_lines)"')" "broad:270"
# a short delivery with no truncation flag (startLine+numLines short of min(end, totalLines+1)) is partial too
E2=$(mkRS "$TFRS" sidshort t1 '{}')
printf '%s' "$E2" | runRS >/dev/null; post_env "$E2" text 1 500 1084 false | runRS >/dev/null
chk "V-PARTIAL-RECORD unflagged short delivery records [1,501)" \
    "$(tail -1 "$SBX_RS/cache/read-dedup/sidshort.jsonl" 2>/dev/null | jq -r '[.start,.end]|@csv')" "1,501"

# --- V-WIT-POST-RACE / PREFIX / EMPTY (2026-11-03, the window brief's close review round 2): the
# witness hash must be of the bytes the read DELIVERED. A writer landing between delivery and the
# PostToolUse fire made a disk-only hash describe content the agent never saw, and a later deny
# called that changed file unchanged. The post envelope is built BEFORE the mutation (= what CC
# delivered), then the file is rewritten equal-length with its mtime restored.
RS_SHA(){ tail -1 "$SBX_RS/cache/read-dedup/$1.jsonl" 2>/dev/null | jq -r '.sha // "none"'; }
TFPR="$SBX/race.md"; printf 'r%s\n' $(seq 1 50) > "$TFPR"; PRMT=$(stat -c %Y "$TFPR"); PRSZ=$(stat -c %s "$TFPR")
E=$(mkRS "$TFPR" sidprace t1 '{}'); printf '%s' "$E" | runRS >/dev/null
P=$(post_env "$E" text 1 50 50 false)
sed -i 's/^r7$/s7/' "$TFPR"; touch -d "@$PRMT" "$TFPR"
chk "V-WIT-POST-RACE fixture keeps mtime+size" "$(stat -c '%Y %s' "$TFPR")" "$PRMT $PRSZ"
printf '%s' "$P" | runRS >/dev/null
chk "V-WIT-POST-RACE witness records no hash (delivered != disk)" "$(RS_SHA sidprace)" "none"
OUT=$(mkRS "$TFPR" sidprace t2 '{}' | runRS)
chk "V-WIT-POST-RACE re-read of the changed file allowed" "$(RS_DENY "$OUT")" "allow"
# control: a file longer than the default range, unchanged → the prefix delivery is hashed → denied
TFPB="$SBX/big.md"; printf 'b%s\n' $(seq 1 2500) > "$TFPB"
E=$(mkRS "$TFPB" sidpbig t1 '{}'); printf '%s' "$E" | runRS >/dev/null; post_env "$E" text 1 2000 2501 false | runRS >/dev/null
chk "V-WIT-PREFIX-DENIES prefix delivery recorded [1,2001) with a hash" \
    "$(tail -1 "$SBX_RS/cache/read-dedup/sidpbig.jsonl" 2>/dev/null | jq -r '"\(.start),\(.end),\(.sha|type)"')" "1,2001,string"
OUT=$(mkRS "$TFPB" sidpbig t2 '{}' | runRS)
chk "V-WIT-PREFIX-DENIES re-read of an unchanged long file denied" "$(RS_DENY "$OUT")" "deny"
# a change beyond the delivered lines while the read was in flight → PreToolUse and PostToolUse
# hashes differ → no hash → allowed
TFPB2="$SBX/big2.md"; printf 'b%s\n' $(seq 1 2500) > "$TFPB2"; PBMT=$(stat -c %Y "$TFPB2")
E=$(mkRS "$TFPB2" sidpbig2 t1 '{}'); printf '%s' "$E" | runRS >/dev/null
P=$(post_env "$E" text 1 2000 2501 false)
sed -i 's/^b2400$/c2400/' "$TFPB2"; touch -d "@$PBMT" "$TFPB2"
printf '%s' "$P" | runRS >/dev/null
chk "V-WIT-PREFIX-RACE witness records no hash (file changed during the read)" "$(RS_SHA sidpbig2)" "none"
OUT=$(mkRS "$TFPB2" sidpbig2 t2 '{}' | runRS)
chk "V-WIT-PREFIX-RACE re-read allowed" "$(RS_DENY "$OUT")" "allow"
# an empty delivered content is a prefix of every file: it must never be hashed
TFPE="$SBX/empty-content.md"; printf 'e%s\n' $(seq 1 30) > "$TFPE"
E=$(mkRS "$TFPE" sidpempty t1 '{}'); printf '%s' "$E" | runRS >/dev/null
post_env "$E" text 1 30 30 false | jq -c '.tool_response.file.content = ""' | runRS >/dev/null
chk "V-WIT-EMPTY-CONTENT witness records no hash" "$(RS_SHA sidpempty)" "none"
OUT=$(mkRS "$TFPE" sidpempty t2 '{}' | runRS)
chk "V-WIT-EMPTY-CONTENT re-read allowed" "$(RS_DENY "$OUT")" "allow"

# --- V-WHOLE-STILL-DENIES: a whole read that ARRIVED, then an allow_large re-read in-window → denied
# (allow_large is not an exemption: the content really is in context).
E3=$(mkRS "$TFRS" sidwhole t1 '{}')
printf '%s' "$E3" | runRS >/dev/null; post_env "$E3" text 1 1084 1084 false | runRS >/dev/null
chk "V-WHOLE-STILL-DENIES whole delivery recorded [1,2001)" \
    "$(tail -1 "$SBX_RS/cache/read-dedup/sidwhole.jsonl" 2>/dev/null | jq -r '[.start,.end]|@csv')" "1,2001"
OUT=$(mkRS "$TFRS" sidwhole t2 '{"allow_large":true}' | runRS)
chk "V-WHOLE-STILL-DENIES allow_large re-read of an arrived whole read denied" "$(RS_DENY "$OUT")" "deny"

# --- V-PDF-PAGES: two `pages` reads of one PDF (type pdf, not a line range) → never recorded, never denied ---
TFPDF="$SBX/doc.pdf"; printf '%%PDF-1.4\n%%fixture\n' > "$TFPDF"
E4=$(mkRS "$TFPDF" sidpdf t1 '{"pages":"1-5"}')
printf '%s' "$E4" | runRS >/dev/null; post_env "$E4" pdf 1 0 0 false | runRS >/dev/null
OUT=$(mkRS "$TFPDF" sidpdf t2 '{"pages":"6-10"}' | runRS)
chk "V-PDF-PAGES second pages range NOT denied as a full re-read" "$(RS_DENY "$OUT")" "allow"
chk "V-PDF-PAGES pdf result not recorded" "$(RS_REC sidpdf)" "0"

# --- V-UNCHANGED-STUB (legacy, CC <= 2.1.316): CC's own `file_unchanged` result delivers nothing new → no record
#     (no window refresh). 2.1.317 no longer emits it; the cell stays while an older installed build can run. ---
E5=$(mkRS "$TFRS" sidstub t1 '{}')
post_env "$E5" file_unchanged 1 0 0 false | runRS >/dev/null
chk "V-UNCHANGED-STUB file_unchanged result not recorded" "$(RS_REC sidstub)" "0"

# --- V-PENDING: the Pre fire's re-read line count reaches the record via the pending file, which is consumed ---
E6=$(mkRS "$TFRS" sidpend t1 '{}')
printf '%s' "$E6" | runRS >/dev/null; post_env "$E6" text 1 270 1084 true | runRS >/dev/null
E7=$(mkRS "$TFRS" sidpend t2 '{"allow_large":true}')
printf '%s' "$E7" | runRS >/dev/null
chk "V-PENDING Pre fire left a pending line count for its tool_use_id" \
    "$([ -f "$SBX_RS/cache/read-dedup/pending/sidpend.t2" ] && echo yes || echo no)" "yes"
post_env "$E7" text 1 1084 1084 false | runRS >/dev/null
chk "V-PENDING record carries the cached line count" \
    "$(tail -1 "$SBX_RS/cache/read-dedup/sidpend.jsonl" 2>/dev/null | jq -r '.lines')" "1084"
chk "V-PENDING pending file consumed" \
    "$([ -e "$SBX_RS/cache/read-dedup/pending/sidpend.t2" ] && echo left || echo consumed)" "consumed"

# --- V-POST-NOTUID / V-POST-BADTUID: Post with no tool_use_id still records (no line cache); an unsafe
# tool_use_id is dropped, never used as a filename ---
E8=$(jq -cn --arg f "$TFRS" '{tool_name:"Read",session_id:"sidnotuid",tool_input:{file_path:$f}}')
post_env "$E8" text 1 1084 1084 false | runRS >/dev/null
chk "V-POST-NOTUID recorded without a tool_use_id" "$(RS_REC sidnotuid)" "1"
E9=$(mkRS "$TFRS" sidbadtuid '../../escape' '{}')
printf '%s' "$E9" | runRS >/dev/null; post_env "$E9" text 1 1084 1084 false | runRS >/dev/null
chk "V-POST-BADTUID recorded, unsafe tool_use_id never a path" \
    "$(RS_REC sidbadtuid):$(find "$SBX_RS/cache" "$SBX" -maxdepth 2 -name 'escape*' 2>/dev/null | wc -l)" "1:0"

# ============================ Guard-2 full-read WITNESS + transcript check (2026-11-03) ============================
# The deny keys on ONE recorded read that delivered the whole file (the witness): its age; no
# compaction marker at/after it; and, in the agent's OWN transcript, no compact_boundary between
# the end of the file and the witness's tool_result line (its tool_use_id; api-request-blob copies
# of it do not count) — file order, never timestamps. Each V-WIT-* / V-TX-* "allowed" cell DENIED on the pre-witness hook
# (DHX_PROBE_HOOK=<pre-change copy> reds them). docs/decisions.md 2026-11-03 Guard-2 witness row.
W_NOW=$(date +%s)
# wsbx <name>: fresh sandbox + fixture file; sets W, WF, WMT, WSZ, WT (main transcript)
wsbx(){ W="$SBX/wit-$1"; mkdir -p "$W/cache/read-dedup/compaction" "$W/tx"; WF="$W/f.md"; WT="$W/tx/sidw.jsonl"
        printf 'w%s\n' $(seq 1 150) > "$WF"; WMT=$(stat -c %Y "$WF"); WSZ=$(stat -c %s "$WF"); }
# wrec <state-file-suffix> <ts> <start> <end> [tool_use_id] [nosha]: append a recorded read of WF,
# carrying the sha1 of WF's bytes now (as the PostToolUse fire records) unless the 6th arg is "nosha"
wrec(){ local sha=""; [ "${6:-}" = nosha ] || sha=$(sha1sum < "$WF" | awk '{print $1}')
        printf '{"path":"%s","start":%s,"end":%s,"mtime":"%s","size":"%s","ts":%s,"seq":1%s%s}\n' \
          "$WF" "$3" "$4" "$WMT" "$WSZ" "$2" "${5:+,\"tuid\":\"$5\"}" "${sha:+,\"sha\":\"$sha\"}" \
          >> "$W/cache/read-dedup/sidw$1.jsonl"; }
wmark(){ printf '{"ts":%s,"trigger":"auto"}\n' "$1" >> "$W/cache/read-dedup/compaction/sidw.jsonl"; }
# wtx <file> <line>...: write a transcript
wtx(){ local f="$1"; shift; mkdir -p "$(dirname "$f")"; : > "$f"; for l in "$@"; do printf '%s\n' "$l" >> "$f"; done; }
ANCH(){ printf '{"type":"user","message":{"content":[{"tool_use_id":"%s","type":"tool_result"}]}}' "$1"; }
BOUND='{"type":"system","subtype":"compact_boundary","content":"Conversation compacted"}'
# wpre [extra-json]: one PreToolUse fire for a FULL request of WF (main agent unless extra says otherwise)
wpre(){ local x="${1:-}"; [ -n "$x" ] || x='{}'
        jq -cn --arg f "$WF" --arg tp "$WT" --argjson x "$x" \
          '{tool_name:"Read",session_id:"sidw",transcript_path:$tp,tool_input:{file_path:$f}} * $x' \
        | DHX_READ_DEDUP_STATE_DIR="$W/cache" DHX_READ_DEDUP_DATA_DIR="$W/data" DHX_READ_DEDUP_DENY_DISABLED=0 \
          DHX_READ_DEDUP_TX_MAX_BYTES="${WCAP:-8388608}" bash "$HOOK"; }
WEV(){ tail -1 "$W/data/read-dedup-stats.jsonl" 2>/dev/null | jq -r "$1" 2>/dev/null; }
wdeny(){ local d; d=$(printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null); printf '%s' "${d:-allow}"; }

# --- V-WIT-PARTIAL-RESET: full 300 s ago, partial 10 s ago → the partial must not refresh the window ---
wsbx reset; wtx "$WT" "$(ANCH tu-r)"
wrec "" $((W_NOW-300)) 1 2001 tu-r; wrec "" $((W_NOW-10)) 10 20 tu-r2
OUT=$(wpre)
chk "V-WIT-PARTIAL-RESET allowed (witness 300s old)" "$(wdeny "$OUT")" "allow"
chk "V-WIT-PARTIAL-RESET witness_gap_s ≥ 300" "$([ "$(WEV '.witness_gap_s')" -ge 300 ] 2>/dev/null && echo yes || echo no)" "yes"
chk "V-WIT-PARTIAL-RESET gap_s keeps its meaning (latest read)" "$([ "$(WEV '.gap_s')" -le 12 ] 2>/dev/null && echo yes || echo no)" "yes"

# --- V-WIT-PARTIAL-HIDES-COMPACT: full 70 s ago, compaction marker 60 s ago, partial 10 s ago → allow ---
wsbx hide; wtx "$WT" "$(ANCH tu-h)"
wrec "" $((W_NOW-70)) 1 2001 tu-h; wmark $((W_NOW-60)); wrec "" $((W_NOW-10)) 10 20 tu-h2
OUT=$(wpre)
chk "V-WIT-PARTIAL-HIDES-COMPACT allowed" "$(wdeny "$OUT")" "allow"
chk "V-WIT-PARTIAL-HIDES-COMPACT compaction_since_witness" "$(WEV '.compaction_since_witness')" "true"
chk "V-WIT-PARTIAL-HIDES-COMPACT compaction_since_prior keeps its meaning" "$(WEV '.compaction_since_prior')" "false"

# --- V-WIT-UNION: two partial reads covering [1,2001) between them → no single full read → allow ---
wsbx union; wtx "$WT" "$(ANCH tu-u1)" "$(ANCH tu-u2)"
wrec "" $((W_NOW-30)) 1 1001 tu-u1; wrec "" $((W_NOW-20)) 1001 2001 tu-u2
OUT=$(wpre)
chk "V-WIT-UNION allowed (no individual full read)" "$(wdeny "$OUT")" "allow"
chk "V-WIT-UNION band still strict by the merged union" "$(WEV '.band')" "strict"
chk "V-WIT-UNION witness_gap_s null" "$(WEV '.witness_gap_s')" "null"

# --- V-WIT-SAME-SECOND: a compaction marker in the witness's own second disarms ---
wsbx samesec; wtx "$WT" "$(ANCH tu-ss)"
wrec "" $((W_NOW-30)) 1 2001 tu-ss; wmark $((W_NOW-30))
OUT=$(wpre)
chk "V-WIT-SAME-SECOND allowed" "$(wdeny "$OUT")" "allow"
chk "V-WIT-SAME-SECOND compaction_since_witness" "$(WEV '.compaction_since_witness')" "true"

# --- V-WIT-SAME-SECOND-EDIT: an equal-length rewrite that keeps mtime+size (whole-second mtime) → the
#     witness's sha1 no longer matches → allow (2026-11-03 close review reproduced the deny) ---
wsbx sse; wtx "$WT" "$(ANCH tu-e)"
wrec "" $((W_NOW-5)) 1 2001 tu-e
printf 'x%s\n' $(seq 1 150) > "$WF"; touch -d "@$WMT" "$WF"
chk "V-WIT-SAME-SECOND-EDIT fixture keeps mtime+size" "$(stat -c '%Y %s' "$WF")" "$WMT $WSZ"
OUT=$(wpre)
chk "V-WIT-SAME-SECOND-EDIT allowed (bytes changed)" "$(wdeny "$OUT")" "allow"
chk "V-WIT-SAME-SECOND-EDIT content_check" "$(WEV '.content_check')" "changed"

# --- V-WIT-NO-HASH: a witness recorded without a sha1 (a pre-2026-11-03 record) → allow ---
wsbx nohash; wtx "$WT" "$(ANCH tu-nh)"
wrec "" $((W_NOW-5)) 1 2001 tu-nh nosha
OUT=$(wpre)
chk "V-WIT-NO-HASH allowed" "$(wdeny "$OUT")" "allow"
chk "V-WIT-NO-HASH content_check" "$(WEV '.content_check')" "no-hash"

# --- V-WIT-EXPLICIT-RANGE: offset:1,limit:2000 is a ranged request → never denied (the message's escape) ---
wsbx range; wtx "$WT" "$(ANCH tu-rg)"
wrec "" $((W_NOW-30)) 1 2001 tu-rg
OUT=$(wpre '{"tool_input":{"offset":1,"limit":2000}}')
chk "V-WIT-EXPLICIT-RANGE allowed" "$(wdeny "$OUT")" "allow"
chk "V-WIT-EXPLICIT-RANGE logged strict" "$(WEV '.event')" "strict"

# --- V-WIT-STILL-DENIES (control): full 30 s ago, harmless partial 10 s ago → still denied, age from the witness ---
wsbx still; wtx "$WT" "$(ANCH tu-s)" "$(ANCH tu-s2)"
wrec "" $((W_NOW-30)) 1 2001 tu-s; wrec "" $((W_NOW-10)) 10 20 tu-s2
OUT=$(wpre)
chk "V-WIT-STILL-DENIES denied" "$(wdeny "$OUT")" "deny"
chk "V-WIT-STILL-DENIES transcript_check clear" "$(WEV '.transcript_check')" "clear"
chk "V-WIT-STILL-DENIES content_check same" "$(WEV '.content_check')" "same"
chk "V-WIT-STILL-DENIES reason reports the witness age" \
    "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | /usr/bin/grep -cE 'fully read 3[0-9]s ago')" "1"

# --- V-TX-COMPACTION: no marker, but a compact_boundary follows the witness's tool_result → allow ---
wsbx txc; wrec "" $((W_NOW-30)) 1 2001 tu-c
wtx "$WT" "$(ANCH tu-c)" "$BOUND" '{"type":"user","message":{"content":"after"}}'
OUT=$(wpre)
chk "V-TX-COMPACTION allowed" "$(wdeny "$OUT")" "allow"
chk "V-TX-COMPACTION transcript_check" "$(WEV '.transcript_check')" "compaction"

# --- V-TX-BLOB-AFTER-BOUNDARY: a compaction, then an api-request-blob line carrying a copy of the
#     witness's result (CC writes one per request; a preserved segment puts the result in it) → the
#     boundary still counts → allow (operator ruling F4: allow if a boundary appears after the read) ---
BLOB(){ printf '{"type":"api-request-blob","message":{"role":"user","content":[{"tool_use_id":"%s","type":"tool_result"}]}}' "$1"; }
wsbx txp; wrec "" $((W_NOW-30)) 1 2001 tu-p
wtx "$WT" "$(ANCH tu-p)" "$BOUND" "$(BLOB tu-p)"
OUT=$(wpre)
chk "V-TX-BLOB-AFTER-BOUNDARY allowed (a blob copy does not hide the boundary)" "$(wdeny "$OUT")" "allow"
chk "V-TX-BLOB-AFTER-BOUNDARY transcript_check" "$(WEV '.transcript_check')" "compaction"
# --- V-TX-BLOB-NO-BOUNDARY (control): blob copies with no boundary → the original line anchors → deny ---
wsbx txb; wrec "" $((W_NOW-30)) 1 2001 tu-b
wtx "$WT" "$(ANCH tu-b)" "$(BLOB tu-b)" "$(BLOB tu-b)"
OUT=$(wpre)
chk "V-TX-BLOB-NO-BOUNDARY denied" "$(wdeny "$OUT")" "deny"

# --- V-TX-QUOTED: the boundary text quoted inside a tool result (escaped) is not a boundary → deny ---
wsbx txq; wrec "" $((W_NOW-30)) 1 2001 tu-q
wtx "$WT" "$(ANCH tu-q)" '{"type":"user","content":"{\"subtype\":\"compact_boundary\"}"}'
OUT=$(wpre)
chk "V-TX-QUOTED denied (escaped text is not a boundary)" "$(wdeny "$OUT")" "deny"

# --- coverage not established → allow: no file, over the cap, anchor absent, witness without an id ---
wsbx txu; wrec "" $((W_NOW-30)) 1 2001 tu-x
OUT=$(wpre)
chk "V-TX-UNREADABLE allowed (no transcript file)" "$(wdeny "$OUT")" "allow"
chk "V-TX-UNREADABLE transcript_check" "$(WEV '.transcript_check')" "unreadable"
wsbx txs; wrec "" $((W_NOW-30)) 1 2001 tu-sh
wtx "$WT" "$(ANCH tu-sh)" "{\"type\":\"user\",\"pad\":\"$(printf 'x%.0s' $(seq 1 300))\"}"
OUT=$(WCAP=100 wpre)
chk "V-TX-SHORT allowed (read-back cap before the anchor)" "$(wdeny "$OUT")" "allow"
chk "V-TX-SHORT transcript_check" "$(WEV '.transcript_check')" "short"
wsbx txn; wrec "" $((W_NOW-30)) 1 2001 tu-missing; wtx "$WT" "$(ANCH tu-other)"
OUT=$(wpre)
chk "V-TX-UNANCHORED allowed (witness result not in the transcript)" "$(wdeny "$OUT")" "allow"
chk "V-TX-UNANCHORED transcript_check" "$(WEV '.transcript_check')" "unanchored"
wsbx txna; wrec "" $((W_NOW-30)) 1 2001; wtx "$WT" "$(ANCH tu-any)"
OUT=$(wpre)
chk "V-TX-NO-ANCHOR allowed (witness recorded without a tool_use_id)" "$(wdeny "$OUT")" "allow"
chk "V-TX-NO-ANCHOR transcript_check" "$(WEV '.transcript_check')" "no-anchor"

# --- V-TX-SUBAGENT-OWN / -COMPACT: a subagent's check reads ITS file, never the parent's ---
wsbx txa; wrec ".agent-agentT" $((W_NOW-30)) 1 2001 tu-a
wtx "$WT" "$(ANCH tu-a)" "$BOUND"
wtx "$W/tx/sidw/subagents/agent-agentT.jsonl" "$(ANCH tu-a)"
OUT=$(wpre '{"agent_id":"agentT"}')
chk "V-TX-SUBAGENT-OWN denied (parent's boundary is not the subagent's)" "$(wdeny "$OUT")" "deny"
wtx "$WT" "$(ANCH tu-a)"
wtx "$W/tx/sidw/subagents/agent-agentT.jsonl" "$(ANCH tu-a)" "$BOUND"
OUT=$(wpre '{"agent_id":"agentT"}')
chk "V-TX-SUBAGENT-COMPACT allowed (its own boundary)" "$(wdeny "$OUT")" "allow"

# --- V-TX-LATENCY: a ~6 MB tail read back to the anchor, timed (installed cost per deny candidate) ---
wsbx txl; wrec "" $((W_NOW-30)) 1 2001 tu-l
python3 -I - "$WT" <<'PYL'
import sys
with open(sys.argv[1], "w") as fh:
    fh.write('{"type":"user","message":{"content":[{"tool_use_id":"tu-l","type":"tool_result"}]}}\n')
    pad = "y" * 280
    for _ in range(20000):
        fh.write('{"type":"assistant","pad":"%s"}\n' % pad)
PYL
OUT=$(wpre)
TXMS=$(WEV '.transcript_ms')
chk "V-TX-LATENCY denied after a full read-back" "$(wdeny "$OUT")" "deny"
chk "V-TX-LATENCY read-back under 2000 ms (measured ${TXMS} ms)" "$([ "${TXMS:-99999}" -lt 2000 ] 2>/dev/null && echo yes || echo no)" "yes"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
