#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (read-only grep of in-repo hooks.json / both shims / dispatcher /
#   registry hook; behavioural smoke drives each shim with synthetic stdin against a mktemp
#   cache root and a deliberately absent renderer path — no live cache writes, no mutation.
#   The B15/B17b/B24 group kills signal a `setsid` hook's own group, never this probe's.)
# LIVE_RUNTIME: no  (asserts in-repo source only; needs no installed symlink or live session)
#
# Exercises the /dhx:schedule DELIVERY-LEG wiring (cross-repo phase 40):
#
#   A. UserPromptSubmit leg — dhx/dhx-schedule-prompt.sh, registered in the plugin manifest.
#   B. SessionStart leg     — dhx/dhx-schedule-context.sh, invoked as the CHILD of
#                             dhx-plugin/.../hooks/session-start-schedule.sh, which is its own
#                             registered SessionStart hook beside the advisory dispatcher
#                             session-start.sh (2026-10-06), so the due list rides an attachment
#                             of its own (HP-080). The shim itself is deliberately NOT registered:
#                             that would run it twice.
#   C. Two event-correlated reference writers, one per leg's reference hook, each writing ONE
#      immutable record per occurrence (schema_version 2, cross-repo design note
#      2026-08-23-dhx-schedule-beat-record-layout-and-gc-design.md §1-§2) under
#      `$DHX_HOOKS_CACHE_DIR/<leg>/<session16>/<event16|none>.<fired_ms>.<pid>.<nonce>.json`,
#      carrying an `event_hash` digest of the identical stdin it received. No flat
#      `<session16>.json` is ever written again; "how many" is the directory's cardinality.
#
# WHY event correlation and not a timestamp comparison: docs/hook-dev-guide.md § Execution
# Model states hooks on one event run IN PARALLEL with no inter-hook communication. A beat
# written by a perfectly healthy leg can therefore be OLDER than the reference beat for the
# same event, so a newer-or-older rule would false-alarm on roughly half of all healthy
# sessions. Each hook holds its own copy of the same bytes, so both digests arrive at the
# same value independently, with no shared state.
#
# ⚠ THIS PROBE MUST NOT ASSERT ANYTHING ABOUT MANIFEST ORDERING. Entries on one event execute
# concurrently; array position provides neither sequencing nor cost suppression, so an
# ordering assertion would pin a property the platform does not provide and would go red on
# any harmless reshuffle.
#
# The single most damaging mistake this probe exists to catch: the reference beat in
# dhx-session-registry-prompt.sh being placed BELOW that hook's `grep -qF -- "$MATCH"`
# idempotency exit. There it would fire exactly once per session, and the per-session
# liveness comparison would report the schedule leg dead in every session past its first
# turn — the precise inversion the comparison exists to prevent. [A9] asserts the ordering.
#
# The second: the record's field set drifting from cross-repo's `validateRecord`. Every record
# the writers produce in the B cells is validated by THAT function (B12), never by a local
# re-derivation — a probe that agrees with itself proves nothing.
#
# RESIDUAL (not closable from this repository): a probe can assert what a hook EMITS, never
# that Claude Code RENDERS it. See HP-055's "Why this is an observation" for the standing note.
#
# Backs docs/decisions.md 2026-08-22 "/dhx:schedule delivery legs wired" row.
# B9-B11 back the 2026-08-22 "One digest-tool policy at every /dhx:schedule computing site" row.
# A10-A11, A13, B6, B7b, B12-B14 back the 2026-08-23 "reference writers emit per-occurrence
# records (schema_version 2)" row. A4 (repinned) + B15 back the 2026-09-14 "schedule child runs
# directly under the reference record, emitted later" row. B17 backs the 2026-09-25 "one
# schedule cache-root rule across the two roots" row. B18-B18b back the 2026-10-02 "context shim
# forwards the SessionStart source" row. B15 (retargeted to a group kill), B24 and B17b's
# termination cell back the 2026-11-01 "session-start termination record" row; B24j-s the same
# date's "occurrence stamp" row. The `kind:"undigested"` arm is NOT behaviourally reachable
# from a probe: both keys share one digest chain, so with no digest tool the session key is
# empty and the guarded block is skipped before the arm is reached (B9-B11 cover the chain).
# Run: bash tests/probes/probe-schedule-wiring.sh

set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T60=$(probe_scaled 60); _T120=$(probe_scaled 120)
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOKS_JSON="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"
DISPATCHER="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/session-start.sh"
# The SessionStart PAIR hook: reference record, then the schedule child, then its list — split out
# of DISPATCHER on 2026-10-06. Override seam so a mutant copy can be driven as a negative control.
SCHED_HOOK="${DHX_PROBE_SCHED_HOOK_OVERRIDE:-$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/session-start-schedule.sh}"
# DHX_PROBE_*_OVERRIDE: the hook-path seam, so [B16] can be driven against a pre-fix copy.
PROMPT_SHIM="${DHX_PROBE_PROMPT_SHIM_OVERRIDE:-$REPO_ROOT/dhx/dhx-schedule-prompt.sh}"
CTX_SHIM="$REPO_ROOT/dhx/dhx-schedule-context.sh"
REGISTRY_HOOK="${DHX_PROBE_REGISTRY_HOOK_OVERRIDE:-$REPO_ROOT/dhx/dhx-session-registry-prompt.sh}"

PASS=0; FAIL=0
check(){ if [ "$2" = ok ]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1${3:+ ($3)}"; FAIL=$((FAIL+1)); fi; }

echo "=== A. Wiring (in-repo source) ==="

# A1 — manifest registration. Position is deliberately NOT asserted (see header).
if command -v jq >/dev/null 2>&1 && [ -f "$HOOKS_JSON" ]; then
  jq -e '[.hooks.UserPromptSubmit[].hooks[]
          | select(.command | test("dhx-schedule-prompt\\.sh"))] | length == 1' \
     "$HOOKS_JSON" >/dev/null 2>&1 \
    && check "[A1] hooks.json registers dhx-schedule-prompt.sh under UserPromptSubmit (exactly once)" ok \
    || check "[A1] hooks.json registers dhx-schedule-prompt.sh under UserPromptSubmit (exactly once)" fail

  jq -e '[.hooks.UserPromptSubmit[].hooks[]
          | select(.command | test("dhx-schedule-prompt\\.sh"))
          | select(.timeout == 5)] | length == 1' \
     "$HOOKS_JSON" >/dev/null 2>&1 \
    && check "[A2] that entry carries \"timeout\": 5 (parity with its neighbours)" ok \
    || check "[A2] that entry carries \"timeout\": 5" fail

  # The context leg is session-start-schedule.sh's CHILD. A registration would run it twice.
  jq -e '[.hooks.SessionStart[]?.hooks[]?
          | select(.command | test("dhx-schedule-context\\.sh"))] | length == 0' \
     "$HOOKS_JSON" >/dev/null 2>&1 \
    && check "[A3] dhx-schedule-context.sh is NOT registered under SessionStart (child, not hook — would double-fire)" ok \
    || check "[A3] dhx-schedule-context.sh is NOT registered under SessionStart" fail

  # A3b — the pair hook IS registered, once. Position is not asserted (concurrent execution).
  jq -e '[.hooks.SessionStart[]?.hooks[]?
          | select(.command | test("hooks/session-start-schedule\\.sh"))] | length == 1' \
     "$HOOKS_JSON" >/dev/null 2>&1 \
    && check "[A3b] session-start-schedule.sh is registered under SessionStart (exactly once — its own attachment)" ok \
    || check "[A3b] session-start-schedule.sh is registered under SessionStart exactly once" fail
else
  check "[A1-A3] hooks.json present + jq available" fail "missing"
fi

# A4 — the pair hook's child line, hardcoded absolute path form. Retargeted 2026-10-06 from
# session-start.sh to session-start-schedule.sh, the line itself unchanged. Repinned
# 2026-09-03 when the SESSION key joined the event digest on this line; pinning the whole line
# is the point — it is why adding a forwarded value cannot pass silently.
# Repinned again 2026-09-14: the line is now a command substitution into `_SCH_CTX_OUT` — the
# child RUNS directly under the reference record and its stdout is EMITTED later (see [B15]).
# Repinned 2026-11-01: `|| true` dropped and `$?` captured straight after, because the termination
# record reports the child's status and `|| true` made that read 0 whatever happened. The same day
# the occurrence id joined the line, because it is how the hook names its own beat.
grep -qE '^_SCH_CTX_OUT=\$\(printf .%s. "\$INPUT" \| DHX_SCHEDULE_EVENT_HASH="\$_SCH_EV_KEY" DHX_SCHEDULE_SESSION_KEY="\$_SCH_HB_KEY" DHX_SCHEDULE_OCCURRENCE="\$_SCH_OCC" bash /home/dhx/\.claude/hooks/dhx-schedule-context\.sh\)$' "$SCHED_HOOK" 2>/dev/null \
  && awk '/^_SCH_CTX_OUT=/ { getline n; f = (n == "_SCH_CHILD_RC=$?") } END { exit !f }' "$SCHED_HOOK" 2>/dev/null \
  && grep -qE '^if \[ -n "\$_SCH_CTX_OUT" \]; then printf .%s\\n. "\$_SCH_CTX_OUT"; fi$' "$SCHED_HOOK" 2>/dev/null \
  && check "[A4] session-start-schedule.sh dispatches dhx-schedule-context.sh (absolute path + the three forwarded values; captured, status read straight after, then emitted)" ok \
  || check "[A4] session-start-schedule.sh dispatches dhx-schedule-context.sh (absolute path + the three forwarded values; captured, status read straight after, then emitted)" fail

# A3c — the advisory dispatcher no longer runs the schedule child or writes the reference record.
# Either one back in session-start.sh is a second schedule invocation (a surplus record the health
# verb reads as MISSING-REFERENCE) or a second reference beat (a deficit it reads as DEAD) — and
# a list back in the shared attachment is the persisted-preview loss [B19] measures. Code lines
# only: comments there may name the pair hook.
# One process, no pipe: a `grep -v … | grep -q …` under pipefail is the SIGPIPE false-negative
# shape probe-sigpipe-pipefail-shapes.sh rejects.
if awk '!/^[[:space:]]*#/ && /dhx-schedule-context\.sh|_dhx_sch_record|_SCH_CTX_OUT/ {f=1} END {exit !f}' "$DISPATCHER"; then
  check "[A3c] session-start.sh runs neither the schedule child nor the reference record" fail "found a schedule-pair code line"
else
  check "[A3c] session-start.sh runs neither the schedule child nor the reference record (the pair lives in session-start-schedule.sh)" ok
fi

# A5-A6 — both shims are structurally unable to break their event.
for pair in "PROMPT_SHIM:dhx-schedule-prompt.sh" "CTX_SHIM:dhx-schedule-context.sh"; do
  var="${pair%%:*}"; name="${pair##*:}"; f="${!var}"
  [ -f "$f" ] && [ -x "$f" ] \
    && check "[A5:$name] present and executable" ok \
    || check "[A5:$name] present and executable" fail
  grep -q '^# Patterns:' "$f" 2>/dev/null \
    && check "[A6:$name] carries a # Patterns: header (verify-hook-patterns check #2)" ok \
    || check "[A6:$name] carries a # Patterns: header" fail
  grep -qE '^\[ -e "\$RENDERER" \] \|\| exit 0$' "$f" 2>/dev/null \
    && check "[A7:$name] guards the provisioned renderer ([ -e \$RENDERER ] || exit 0)" ok \
    || check "[A7:$name] guards the provisioned renderer" fail
  grep -qE '^exit 0$' "$f" 2>/dev/null \
    && check "[A8:$name] is exit 0-terminated (fail-open)" ok \
    || check "[A8:$name] is exit 0-terminated" fail
done

# A9 — THE ORDERING ASSERTION. The beat must sit ABOVE the idempotency exit, or it fires
# once per session and the liveness comparison inverts. This is the one that matters.
BEAT_LINE=$(grep -n '_SCH_HB_DIR=' "$REGISTRY_HOOK" 2>/dev/null | head -1 | cut -d: -f1)
IDEM_LINE=$(grep -n 'grep -qF -- "\$MATCH"' "$REGISTRY_HOOK" 2>/dev/null | head -1 | cut -d: -f1)
if [ -n "$BEAT_LINE" ] && [ -n "$IDEM_LINE" ] && [ "$BEAT_LINE" -lt "$IDEM_LINE" ]; then
  check "[A9] registry beat sits ABOVE the idempotency exit (line $BEAT_LINE < $IDEM_LINE) — fires every turn" ok
else
  check "[A9] registry beat sits ABOVE the idempotency exit" fail "beat=${BEAT_LINE:-none} idem=${IDEM_LINE:-none} — below means one record per session and the leg reads DEAD in every long session"
fi

# A10-A11 — both reference writers emit the schema_version-2 record through the retrying
# transaction function, resolve the reader's three-case root rule (hooks override, else
# `$DHX_SCHEDULE_CACHE_DIR/.hooks`, else the default — [B20] pins its behaviour), and never write
# the legacy flat slot (a `count` field or `last_fire_at` is the tell that the old printf came back).
for pair in "A10:REGISTRY_HOOK:dhx-session-registry-prompt.sh" "A11:SCHED_HOOK:session-start-schedule.sh"; do
  id="${pair%%:*}"; rest="${pair#*:}"; var="${rest%%:*}"; name="${rest##*:}"; f="${!var}"
  if grep -q '"schema_version":2,"kind":"%s","leg":"%s","fired_at":"%s","event_hash":%s,"session_hash_stdin":"%s","session_hash_env":"%s"' "$f" \
     && grep -q '^_dhx_sch_record()' "$f" \
     && grep -q '_dhx_sch_record || _dhx_sch_record' "$f" \
     && grep -qF '_SCH_HB_ROOT="$DHX_HOOKS_CACHE_DIR"' "$f" \
     && grep -qF '_SCH_HB_ROOT="$DHX_SCHEDULE_CACHE_DIR/.hooks"' "$f" \
     && grep -qF '_SCH_HB_ROOT="$HOME/.cache/dhx/hooks"' "$f" \
     && ! grep -q '"count"\|last_fire_at' "$f"; then
    check "[$id] $name writes the v2 record shape via _dhx_sch_record (retry once, three-case root rule, no flat-file fields)" ok
  else
    check "[$id] $name writes the v2 record shape via _dhx_sch_record" fail
  fi
done
# A13 — eligibility parity: the registry writer applies the shim's predicate (skip on a
# non-empty agent_id / empty session_id). This used to ALSO grep for the literal
# `@tsv` extraction line — a spelling assertion that pinned the field-collapse defect in place
# (docs/decisions.md 2026-09-25 row). The extraction is now asserted by BEHAVIOUR, [B16].
if grep -q '\[ -z "\${_SCH_AGENT:-}" \] && \[ -n "\${_SCH_SID:-}" \]' "$REGISTRY_HOOK"; then
  check "[A13] registry writer gates its record on the shim's eligibility predicate (agent_id empty, session_id non-empty)" ok
else
  check "[A13] registry writer gates its record on the shim's eligibility predicate" fail
fi

# A12 — the never-emit-JSON rule for the context child. Its parent prints the captured text as
# plain session context, so a JSON emission would reach the model as a raw object.
if grep -qE "jq -n|hookSpecificOutput|systemMessage|printf '\{" "$CTX_SHIM" 2>/dev/null; then
  check "[A12] dhx-schedule-context.sh emits no JSON (plain-text-only child)" fail "found a JSON emission shape"
else
  check "[A12] dhx-schedule-context.sh emits no JSON (plain-text-only child)" ok
fi

echo "=== B. Behavioural smoke — graceful absence (mktemp cache root, absent renderer) ==="

SB=$(mktemp -d); trap 'rm -rf "$SB"' EXIT
[[ -n "$SB" && -d "$SB" ]] || { echo "FAIL fixture setup: mktemp -d failed for SB (TMPDIR='${TMPDIR-}')"; exit 1; }
PAYLOAD='{"session_id":"probe-sched-0001","transcript_path":"/probe/probe-sched-0001.jsonl","cwd":"/probe","prompt":"probe"}'
ABSENT="$SB/definitely-not-provisioned.cjs"

for pair in "PROMPT_SHIM:dhx-schedule-prompt.sh" "CTX_SHIM:dhx-schedule-context.sh"; do
  var="${pair%%:*}"; name="${pair##*:}"; f="${!var}"
  OUT="$SB/out-$name"
  printf '%s' "$PAYLOAD" | env DHX_SCHEDULE_CACHE_DIR="$SB/cache" DHX_SCHEDULE_RENDERER="$ABSENT" \
    bash "$f" >"$OUT" 2>/dev/null
  RC=$?
  [ "$RC" -eq 0 ] \
    && check "[B1:$name] exits 0 with an absent renderer (graceful absence)" ok \
    || check "[B1:$name] exits 0 with an absent renderer" fail "rc=$RC"
  [ ! -s "$OUT" ] \
    && check "[B2:$name] emits nothing with an absent renderer (zero context tokens)" ok \
    || check "[B2:$name] emits nothing with an absent renderer" fail "non-empty stdout"
done

# B3 — the prompt shim must never slow a subagent turn (half of the eligibility symmetry rule).
SUB='{"session_id":"probe-sched-0001","transcript_path":"/probe/subagents/x.jsonl","agent_id":"agent-9","prompt":"p"}'
OUT="$SB/out-subagent"
printf '%s' "$SUB" | env DHX_SCHEDULE_CACHE_DIR="$SB/cache" DHX_SCHEDULE_RENDERER="$ABSENT" \
  bash "$PROMPT_SHIM" >"$OUT" 2>/dev/null
RC=$?
if [ "$RC" -eq 0 ] && [ ! -s "$OUT" ]; then
  check "[B3] prompt shim exits 0 + silent on a non-empty agent_id (subagent guard)" ok
else
  check "[B3] prompt shim exits 0 + silent on a non-empty agent_id" fail "rc=$RC"
fi

# B4 — malformed stdin must never break a prompt.
OUT="$SB/out-malformed"
printf '%s' 'not json at all {{{' | env DHX_SCHEDULE_CACHE_DIR="$SB/cache" DHX_SCHEDULE_RENDERER="$ABSENT" \
  bash "$PROMPT_SHIM" >"$OUT" 2>/dev/null
RC=$?
if [ "$RC" -eq 0 ] && [ ! -s "$OUT" ]; then
  check "[B4] prompt shim exits 0 + silent on unparseable stdin" ok
else
  check "[B4] prompt shim exits 0 + silent on unparseable stdin" fail "rc=$RC"
fi

# B5 — the correlation property itself: both legs, handed the SAME bytes, independently
# derive the SAME digest. This is what makes the liveness comparison possible without any
# inter-hook communication. Driven against a fake $HOME so no live cache is touched.
if command -v sha256sum >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  FH="$SB/home"; mkdir -p "$FH/.claude"
  REC="$SB/rec.txt"; : > "$REC"
  cat > "$SB/render.cjs" <<'JSEOF'
const a=process.argv.slice(2);
const i=a.indexOf('--event-hash');
require('fs').appendFileSync(process.env.REC,(i>=0?a[i+1]:'<none>')+'\n');
JSEOF
  if command -v node >/dev/null 2>&1; then
    printf '%s' "$PAYLOAD" | env HOME="$FH" REC="$REC" DHX_SCHEDULE_RENDERER="$SB/render.cjs" \
      bash "$PROMPT_SHIM" >/dev/null 2>&1
    # A REAL FIRE carries its own session id in the environment too; without it the live-root
    # hand-run gate ([B25]) withholds the record, which is not what this cell measures.
    printf '%s' "$PAYLOAD" | env HOME="$FH" CLAUDE_CODE_SESSION_ID=probe-sched-0001 bash "$REGISTRY_HOOK" >/dev/null 2>&1
    printf '%s' "$PAYLOAD" | env HOME="$FH" CLAUDE_CODE_SESSION_ID=probe-sched-0001 bash "$REGISTRY_HOOK" >/dev/null 2>&1
    A=$(head -1 "$REC" 2>/dev/null)
    SESS_DIR=$(ls -d "$FH"/.cache/dhx/hooks/prompt/*/ 2>/dev/null | head -1)
    BEAT=$(ls "$SESS_DIR"*.json 2>/dev/null | head -1)
    B=$(sed -n 's/.*"event_hash":"\([^"]*\)".*/\1/p' "$BEAT" 2>/dev/null)
    if [ -n "$A" ] && [ "$A" = "$B" ]; then
      check "[B5] both legs derive the SAME event digest from identical stdin ($A)" ok
    else
      check "[B5] both legs derive the same event digest" fail "shim=${A:-none} beat=${B:-none}"
    fi
    # Runtime companion to [A9], and THE REPEATED-EVENT CASE: two byte-identical prompts must
    # yield two DISTINCT record files in one session directory, both named by the same
    # <event16>, no flat `<session16>.json` beside the directory.
    N=$(ls "$SESS_DIR"*.json 2>/dev/null | wc -l | tr -d ' ')
    NH=$(ls "$SESS_DIR" 2>/dev/null | sed -n 's/^\([0-9a-f]\{16\}\)\..*\.json$/\1/p' | sort -u | wc -l | tr -d ' ')
    FLAT=$(ls "$FH"/.cache/dhx/hooks/prompt/*.json 2>/dev/null | wc -l | tr -d ' ')
    if [ "${N:-0}" -eq 2 ] && [ "${NH:-0}" -eq 1 ] && [ "${FLAT:-0}" -eq 0 ]; then
      check "[B6] two identical prompts -> two distinct records sharing one <event16>, no legacy flat slot (fires every turn, not once)" ok
    else
      check "[B6] two identical prompts -> two distinct records sharing one <event16>" fail "records=${N:-0} hashes=${NH:-0} flat=${FLAT:-0} — one record means the writer is below the idempotency exit"
    fi
    # B12 — every record the registry writer produced passes cross-repo's validateRecord
    # (the closed validator the health reader applies), checked by THAT function. Skipped
    # when the store is not on this host; its absence is a different repo's concern.
    STORE="$HOME/repos/cross-repo/scripts/schedule/dhx-schedule-store.cjs"
    if [ -r "$STORE" ] && node -e 'if(typeof require(process.argv[1]).validateRecord!=="function")process.exit(1)' "$STORE" 2>/dev/null; then
      V=$(node -e '
const s=require(process.argv[1]),fs=require("fs"),p=require("path");
const root=process.argv[2];let n=0,bad=0;
for(const leg of ["prompt","session-start"]){const d=p.join(root,leg);if(!fs.existsSync(d))continue;
  for(const k of fs.readdirSync(d)){const sd=p.join(d,k);if(!fs.statSync(sd).isDirectory())continue;
    for(const f of fs.readdirSync(sd)){n++;let doc=null;
      try{doc=JSON.parse(fs.readFileSync(p.join(sd,f),"utf8"));}catch(e){}
      const pr=s.validateRecord(doc,{leg,sessionKey:k,fileName:f});
      if(pr.length){bad++;console.error(leg+"/"+k+"/"+f+": "+pr.join("; "));}}}}
console.log(n+" "+bad);' "$STORE" "$FH/.cache/dhx/hooks" 2>"$SB/v-err")
      VN="${V%% *}"; VB="${V##* }"
      if [ "${VN:-0}" -ge 2 ] && [ "${VB:-1}" -eq 0 ]; then
        check "[B12] all $VN registry records pass cross-repo validateRecord byte-for-byte ([] problems)" ok
      else
        check "[B12] registry records pass cross-repo validateRecord" fail "records=${VN:-0} problems=${VB:-?} $(head -c 300 "$SB/v-err" 2>/dev/null)"
      fi
    else
      echo "SKIP [B12] validateRecord cross-check — cross-repo store absent on this host"
    fi
    # B13 — ELIGIBILITY PARITY (design §1): a non-empty agent_id must produce NO reference
    # record, exactly as the shim writes nothing; likewise an empty session_id. Anything else
    # is one unpaired occurrence that the multiset reader scores DEAD.
    FH5="$SB/home5"; mkdir -p "$FH5/.claude"
    SUBP='{"session_id":"probe-sched-0001","transcript_path":"/probe/x.jsonl","agent_id":"agent-9","cwd":"/probe","prompt":"p"}'
    # Real-fire environment ids, so the predicate, not the [B25] hand-run gate, is what withholds.
    printf '%s' "$SUBP" | env HOME="$FH5" CLAUDE_CODE_SESSION_ID=probe-sched-0001 bash "$REGISTRY_HOOK" >/dev/null 2>&1
    NOSID='{"transcript_path":"/probe/probe-sched-0002.jsonl","cwd":"/probe","prompt":"p"}'
    printf '%s' "$NOSID" | env HOME="$FH5" CLAUDE_CODE_SESSION_ID=probe-sched-0002 bash "$REGISTRY_HOOK" >/dev/null 2>&1
    SUBN=$(find "$FH5/.cache/dhx/hooks" -type f 2>/dev/null | wc -l | tr -d ' ')
    if [ "${SUBN:-0}" -eq 0 ]; then
      check "[B13] registry writer emits NO record on a non-empty agent_id or an empty session_id (parity with the shim)" ok
    else
      check "[B13] registry writer emits NO record on a non-empty agent_id / empty session_id" fail "records=$SUBN"
    fi
    # B13b — QW_CELL=1 (a measured quota cell's client session, 2026-09-23, N9 B R-B12): nothing
    # any of these hooks prints reaches the cell's cached prompt, and every record stays true.
    # The prompt shim prints nothing and the registry writes no prompt-leg beat (the pair stays
    # whole: neither side). The dispatcher AND the schedule pair hook print NOTHING, yet the pair
    # hook still writes its session-start reference beat — the settings-channel observer
    # dhx-guard-load-assert.sh keys on that beat, and the first version of this guard (in the
    # dispatcher, before the 2026-10-06 split) exited before it, so the observer injected "the dhx
    # plugin did not load" naming the per-session beat path (proof pair 2026-09-23, read 26,812).
    # So the observer is run on the same session and must print nothing. POSITIVE control: the
    # same eligible prompt payload without the term writes a prompt-leg record.
    FH6="$SB/home6"; mkdir -p "$FH6/.claude"; CC6="$SB/cache6"
    GLA="$REPO_ROOT/dhx/dhx-guard-load-assert.sh"
    printf '%s' "$PAYLOAD" | env HOME="$FH6" DHX_HOOKS_CACHE_DIR="$CC6" QW_CELL=1 bash "$REGISTRY_HOOK" >"$SB/b13b-reg.out" 2>&1
    printf '%s' "$PAYLOAD" | env HOME="$FH6" DHX_HOOKS_CACHE_DIR="$CC6" QW_CELL=1 bash "$PROMPT_SHIM" >"$SB/b13b-shim.out" 2>/dev/null
    # The dispatcher's mods-scan child reads CC's debug log for this session id and, finding none, would
    # leave a detached 15 s --log-pass behind the probe: no live debug-log dir, and a 1 ms log wait.
    printf '{"session_id":"probe-sched-0001","source":"startup"}' | env -u CLAUDE_CODE_DEBUG_LOGS_DIR HOME="$FH6" DHX_HOOKS_CACHE_DIR="$CC6" QW_CELL=1 DHX_MODS_LOG_WAIT_MS=1 timeout "$_T120" bash "$DISPATCHER" >"$SB/b13b-disp.out" 2>/dev/null
    printf '{"session_id":"probe-sched-0001","source":"startup"}' | env HOME="$FH6" DHX_HOOKS_CACHE_DIR="$CC6" QW_CELL=1 timeout "$_T120" bash "$SCHED_HOOK" >"$SB/b13b-sched.out" 2>/dev/null
    printf '%s' "$PAYLOAD" | env HOME="$FH6" DHX_HOOKS_CACHE_DIR="$CC6" QW_CELL=1 bash "$GLA" >"$SB/b13b-gla.out" 2>&1
    NPROMPT=$(find "$CC6/prompt" -type f 2>/dev/null | wc -l | tr -d ' ')
    NSS=$(find "$CC6/session-start" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
    O13B=$(cat "$SB/b13b-reg.out" "$SB/b13b-shim.out" "$SB/b13b-disp.out" "$SB/b13b-sched.out" "$SB/b13b-gla.out" | wc -c | tr -d ' ')
    CC7="$SB/cache7"; printf '%s' "$PAYLOAD" | env HOME="$FH6" DHX_HOOKS_CACHE_DIR="$CC7" bash "$REGISTRY_HOOK" >/dev/null 2>&1
    P13B=$(find "$CC7" -type f 2>/dev/null | wc -l | tr -d ' ')
    if [ "${NPROMPT:-1}" -eq 0 ] && [ "${NSS:-0}" -ge 1 ] && [ "${O13B:-1}" -eq 0 ] && [ "${P13B:-0}" -ge 1 ]; then
      check "[B13b] QW_CELL=1: shim / registry / dispatcher / schedule pair hook / guard-load observer print 0 bytes; no prompt-leg record; the pair hook's beat still written ($NSS); unset control writes $P13B" ok
    else
      check "[B13b] QW_CELL=1 silences the prompt, keeps the pair hook's beat, observer silent" fail "prompt-records=${NPROMPT:-?} session-start-records=${NSS:-?} bytes=${O13B:-?} control=${P13B:-?} gla='$(head -c 120 "$SB/b13b-gla.out")'"
    fi
    # B14 — DHX_HOOKS_CACHE_DIR is honoured (the reader's HOOKS_CACHE_ENV) and the writer
    # re-runs its whole transaction when the session directory vanishes mid-write: a stub
    # `mv` that deletes the target directory on its first call models the GC's quarantine
    # rename; the record must still land on the retry.
    RR="$SB/root14"; mkdir -p "$SB/fakemv"
    cat > "$SB/fakemv/mv" <<'MVEOF'
#!/bin/sh
# First call: model the GC renaming the session directory away under the writer.
if [ ! -e "$DHX_PROBE_MV_ONCE" ]; then : > "$DHX_PROBE_MV_ONCE"; rm -rf "$(dirname "$2")"; fi
exec /bin/mv "$@"
MVEOF
    chmod +x "$SB/fakemv/mv"
    printf '%s' "$PAYLOAD" | env HOME="$FH5" PATH="$SB/fakemv:$PATH" DHX_PROBE_MV_ONCE="$SB/mv-once" \
      DHX_HOOKS_CACHE_DIR="$RR" bash "$REGISTRY_HOOK" >/dev/null 2>&1
    R14=$(find "$RR/prompt" -name '*.json' -type f 2>/dev/null | wc -l | tr -d ' ')
    T14=$(find "$RR" -name '*.tmp.*' 2>/dev/null | wc -l | tr -d ' ')
    if [ -e "$SB/mv-once" ] && [ "${R14:-0}" -eq 1 ] && [ "${T14:-0}" -eq 0 ]; then
      check "[B14] DHX_HOOKS_CACHE_DIR honoured; record lands on the retried transaction after the session dir vanished mid-write, no temp orphan" ok
    else
      check "[B14] DHX_HOOKS_CACHE_DIR honoured + whole-transaction retry" fail "mv-called=$([ -e "$SB/mv-once" ] && echo yes || echo no) records=${R14:-0} temps=${T14:-0}"
    fi
  else
    echo "SKIP [B5-B6] correlation smoke — node absent"
  fi
else
  echo "SKIP [B5-B6] correlation smoke — sha256sum/jq absent"
fi

# B7 — THE CONTEXT LEG'S DIGEST, END TO END, THROUGH THE REAL PAIR HOOK (session-start-schedule.sh;
# the session-start.sh dispatcher until 2026-10-06).
# This is the assertion whose absence let the leg ship inert: [B5] above exercises the PROMPT
# pair only, so a context leg that passed no digest at all stayed green for a full phase.
#
# It is deliberately BEHAVIOURAL, not a source-level re-derivation. Re-implementing the hash in
# the probe would only prove the probe agrees with itself; what matters is that the value the
# pair hook WROTE to its reference beat is the value the renderer RECEIVED. The hook invokes its
# child as `bash <abs-path>`, so a fake `bash` earlier on PATH runs the real schedule child (and
# would no-op anything else) — the hook's own interpreter is pinned as /bin/bash below, so it is
# unaffected.
if command -v sha256sum >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
   && command -v node >/dev/null 2>&1 && [ -e "$HOME/.claude/hooks/dhx-schedule-context.sh" ]; then
  FH2="$SB/home2"; mkdir -p "$FH2/.claude"
  REC2="$SB/rec2.txt"; : > "$REC2"
  cat > "$SB/render2.cjs" <<'JS2EOF'
const a=process.argv.slice(2);
const i=a.indexOf('--event-hash');
const j=a.indexOf('--session-key');
const fs=require('fs');
fs.appendFileSync(process.env.REC,(i>=0?a[i+1]:'<none>')+'\n');
if(process.env.REC_SK)fs.appendFileSync(process.env.REC_SK,(j>=0&&a[j+1]!==''?a[j+1]:'<none>')+'\n');
const k=a.indexOf('--source');
if(process.env.REC_SRC)fs.appendFileSync(process.env.REC_SRC,(k<0?'<none>':a[k+1]===''?'<empty>':a[k+1])+'\n');
JS2EOF
  mkdir -p "$SB/fakebin"
  cat > "$SB/fakebin/bash" <<'FBEOF'
#!/bin/sh
case "$*" in
  *dhx-schedule-context.sh*) exec /bin/bash "$@" ;;
  *) cat >/dev/null 2>&1; exit 0 ;;
esac
FBEOF
  chmod +x "$SB/fakebin/bash"
  # The payload carries the shapes that could plausibly break canonicalisation: a percent sign
  # (data under printf '%s', never a format), multibyte UTF-8, and TRAILING NEWLINES that
  # `$(cat)` must strip identically on both sides.
  P2='{"session_id":"probe-ctx-0001","source":"startup","note":"100% - cafe UTF8 check"}'
  REC2SK="$SB/rec2sk.txt"; : > "$REC2SK"
  REC2SRC="$SB/rec2src.txt"; : > "$REC2SRC"
  printf '%s\n\n\n' "$P2" | env PATH="$SB/fakebin:$PATH" HOME="$FH2" REC="$REC2" REC_SK="$REC2SK" REC_SRC="$REC2SRC" \
    DHX_SCHEDULE_RENDERER="$SB/render2.cjs" DHX_SCHEDULE_CACHE_DIR="$SB/cache2" \
    /bin/bash "$SCHED_HOOK" >/dev/null 2>&1
  CTX_SEEN=$(head -1 "$REC2" 2>/dev/null)
  # The pair hook runs with ONLY the schedule root redirected, so its beat lands under the
  # derived reference root `$DHX_SCHEDULE_CACHE_DIR/.hooks` ([B20] pins the rule).
  BEAT2=$(ls "$SB/cache2"/.hooks/session-start/*/*.json 2>/dev/null | head -1)
  CTX_REF=$(sed -n 's/.*"event_hash":"\([^"]*\)".*/\1/p' "$BEAT2" 2>/dev/null)
  if [ -n "$CTX_SEEN" ] && [ "$CTX_SEEN" != "<none>" ] && [ "$CTX_SEEN" = "$CTX_REF" ]; then
    check "[B7] context leg: the pair hook's reference digest reaches the renderer verbatim ($CTX_SEEN)" ok
  else
    check "[B7] context leg: the pair hook's reference digest reaches the renderer" fail \
      "renderer=${CTX_SEEN:-none} reference=${CTX_REF:-none}"
  fi
  # B7b — THE REPEATED-EVENT CASE on the SessionStart leg: the same payload fired again
  # (compact storms are byte-identical) must add a SECOND record under the same <event16>,
  # and every record in the session directory must pass cross-repo's validateRecord.
  printf '%s\n\n\n' "$P2" | env PATH="$SB/fakebin:$PATH" HOME="$FH2" REC="$REC2" \
    DHX_SCHEDULE_RENDERER="$SB/render2.cjs" DHX_SCHEDULE_CACHE_DIR="$SB/cache2" \
    /bin/bash "$SCHED_HOOK" >/dev/null 2>&1
  SD2=$(dirname "$BEAT2")
  N2=$(ls "$SD2"/*.json 2>/dev/null | wc -l | tr -d ' ')
  NH2=$(ls "$SD2" 2>/dev/null | sed -n 's/^\([0-9a-f]\{16\}\)\..*\.json$/\1/p' | sort -u | wc -l | tr -d ' ')
  FLAT2=$(ls "$SB/cache2"/.hooks/session-start/*.json 2>/dev/null | wc -l | tr -d ' ')
  STORE="$HOME/repos/cross-repo/scripts/schedule/dhx-schedule-store.cjs"
  V2=""
  if [ -r "$STORE" ]; then
    V2=$(node -e '
const s=require(process.argv[1]),fs=require("fs"),p=require("path");
const sd=process.argv[2],k=p.basename(sd);let bad=0;
for(const f of fs.readdirSync(sd)){let doc=null;try{doc=JSON.parse(fs.readFileSync(p.join(sd,f),"utf8"));}catch(e){}
  const pr=s.validateRecord(doc,{leg:"session-start",sessionKey:k,fileName:f});if(pr.length){bad++;console.error(f+": "+pr.join("; "));}}
console.log(String(bad));' "$STORE" "$SD2" 2>/dev/null)
  fi
  if [ "${N2:-0}" -eq 2 ] && [ "${NH2:-0}" -eq 1 ] && [ "${FLAT2:-0}" -eq 0 ] && [ "${V2:-0}" = 0 ]; then
    check "[B7b] SessionStart repeated event -> two distinct records, one <event16>, no flat slot, both pass validateRecord" ok
  else
    check "[B7b] SessionStart repeated event -> two distinct valid records under one <event16>" fail "records=${N2:-0} hashes=${NH2:-0} flat=${FLAT2:-0} invalid=${V2:-?}"
  fi
  # B8 — the shim must REFUSE a forged or malformed digest rather than forward it. The variable
  # is environment-sourced, so a non-digest value must degrade to the pre-forwarding floor
  # (empty -> isDigestKey() null), never reach the beat as if it were real.
  : > "$REC2"
  printf '%s' "$P2" | env HOME="$FH2" REC="$REC2" DHX_SCHEDULE_RENDERER="$SB/render2.cjs" \
    DHX_SCHEDULE_CACHE_DIR="$SB/cache2" DHX_SCHEDULE_EVENT_HASH='not-a-digest; rm -rf /' \
    /bin/bash "$CTX_SHIM" >/dev/null 2>&1
  FORGED=$(head -1 "$REC2" 2>/dev/null)
  if [ -z "$FORGED" ] || [ "$FORGED" = "<none>" ]; then
    check "[B8] context shim rejects a malformed forwarded digest (empty, not forwarded)" ok
  else
    check "[B8] context shim rejects a malformed forwarded digest" fail "forwarded=${FORGED}"
  fi
  # B12 — THE SESSION KEY, END TO END, AND AGAINST THE RIGHT TARGET (2026-09-03).
  # The assertion is NOT "a value arrived". It is that the key the renderer received is the
  # DIRECTORY NAME the pair hook filed its own reference beat under, because that directory is
  # what cross-repo's classifier groups the two trees by. A beat placed anywhere else is not a
  # weaker match — it leaves the reference session DEAD and adds a MISSING-REFERENCE row.
  # Reads the B7 pair-hook run above; no second dispatch.
  CTX_SK=$(head -1 "$REC2SK" 2>/dev/null)
  REF_DIR=$(basename "$(dirname "$BEAT2")" 2>/dev/null)
  if [ -n "$CTX_SK" ] && [ "$CTX_SK" != "<none>" ] && [ "$CTX_SK" = "$REF_DIR" ]; then
    check "[B12] context leg: the renderer is handed the SAME session key the reference beat is filed under ($CTX_SK)" ok
  else
    check "[B12] context leg: the renderer's session key matches the reference beat's directory" fail \
      "renderer=${CTX_SK:-none} reference-dir=${REF_DIR:-none}"
  fi
  # B18 — THE SessionStart `source`, END TO END (2026-10-02). The renderer withholds the due list
  # on source=startup and source=clear (cross-repo 3a0f92624 / 4191b2a6e) but can only do so if
  # this shim forwards the payload's `source` as `--source`; before that it ignored the flag and
  # every startup got the list twice. Reads the B7 pair-hook run above (P2 carries "startup").
  CTX_SRC=$(head -1 "$REC2SRC" 2>/dev/null)
  if [ "$CTX_SRC" = startup ]; then
    check "[B18] context leg: the payload's source reaches the renderer as --source (startup)" ok
  else
    check "[B18] context leg: the payload's source reaches the renderer as --source startup" fail "renderer=${CTX_SRC:-none}"
  fi
  # B18b — the second withheld source, and the fail-open floor: a value that is not lowercase
  # letters only (here `CLEAR`) and an absent `source` both reach the renderer as an EMPTY
  # --source, which renders. Withholding on a value the renderer does not know would be a loss.
  SRC_SEEN=""
  for _p in '{"session_id":"probe-ctx-0001","source":"clear"}' \
            '{"session_id":"probe-ctx-0001","source":"CLEAR"}' \
            '{"session_id":"probe-ctx-0001"}'; do
    : > "$REC2SRC"
    printf '%s' "$_p" | env HOME="$FH2" REC="$REC2" REC_SRC="$REC2SRC" DHX_SCHEDULE_RENDERER="$SB/render2.cjs" \
      DHX_SCHEDULE_CACHE_DIR="$SB/cache2" /bin/bash "$CTX_SHIM" >/dev/null 2>&1
    SRC_SEEN="$SRC_SEEN$(head -1 "$REC2SRC" 2>/dev/null)/"
  done
  if [ "$SRC_SEEN" = "clear/<empty>/<empty>/" ]; then
    check "[B18b] context shim forwards clear verbatim; CLEAR and an absent source forward empty (renders)" ok
  else
    check "[B18b] context shim: clear verbatim, CLEAR and absent -> empty" fail "seen=${SRC_SEEN:-none} (want clear/<empty>/<empty>/)"
  fi
  # B13 — the forgery floor, same contract as B8. This variable picks a whole session DIRECTORY
  # rather than one filename, so a non-digest value must degrade to empty and let the renderer
  # fall back to its own derivation — never be honoured as a place to file records.
  : > "$REC2"; : > "$REC2SK"
  printf '%s' "$P2" | env HOME="$FH2" REC="$REC2" REC_SK="$REC2SK" DHX_SCHEDULE_RENDERER="$SB/render2.cjs" \
    DHX_SCHEDULE_CACHE_DIR="$SB/cache2" DHX_SCHEDULE_SESSION_KEY='../../etc; rm -rf /' \
    /bin/bash "$CTX_SHIM" >/dev/null 2>&1
  FORGED_SK=$(head -1 "$REC2SK" 2>/dev/null)
  if [ -z "$FORGED_SK" ] || [ "$FORGED_SK" = "<none>" ]; then
    check "[B13] context shim rejects a malformed forwarded session key (empty, not forwarded)" ok
  else
    check "[B13] context shim rejects a malformed forwarded session key" fail "forwarded=${FORGED_SK}"
  fi
  # B15 — A KILL BETWEEN THE REFERENCE RECORD AND THE BEAT LEAVES A SCHEDULE-SIDE RECORD (2026-09-14;
  # retargeted 2026-10-06 and 2026-11-01). CC's shutdown SIGTERMs a still-running hook's whole process
  # GROUP (HP-103) and the health verb pairs the reference record with the schedule record, so a
  # kill in that gap reads DEAD for 7 days unless something is left behind. Until 2026-11-01 this cell
  # signalled the parent pid alone, with a stub that wrote its record before stdout. That is the one
  # shape that always passed: the child outlived its parent and finished. It missed the 2026-10-25
  # miss outright. So: the GROUP, as CC sends it, with a stub whose emit PRECEDES its record, stopped
  # between the two. Negative control: the pre-change hook, driven through
  # DHX_PROBE_SCHED_HOOK_OVERRIDE, FAILS on schedule=0.
  #
  # Synchronised, not timed: a PATH-local `bash` intercepts the child launch and counts the
  # reference records on disk AT THAT INSTANT (it IS the launch, so there is no race); the stub
  # names its pid once it has emitted, and only then is the group killed. Its stall is a synchronous
  # wait: that is the renderer's real shape, `runContextMode` being synchronous, so this also shows
  # the signal is not held off (criterion 2: the renderer is gone inside the bound, and the stall
  # was 30 s). Negative control for the launch half (2026-10-06): the reference block moved below
  # the child FAILS on reference-at-launch=0.
  tr_gone() {  # tr_gone <pid>: absent or a zombie. Field 3 of /proc/<pid>/stat, never kill -0.
    local st=""; { read -r st < "/proc/$1/stat"; } 2>/dev/null || return 0
    st="${st##*) }"; [ "${st%% *}" = Z ]
  }
  tr_wait_gone() {  # tr_wait_gone <pid> <max polls at 0.02 s>
    local n=0; while ! tr_gone "$1"; do n=$((n+1)); [ "$n" -ge "$2" ] && return 1; sleep 0.02; done
  }
  tr_wait_file() {  # tr_wait_file <path> <max polls at 0.02 s>
    local n=0; until [ -e "$1" ]; do n=$((n+1)); [ "$n" -ge "$2" ] && return 1; sleep 0.02; done
  }
  # tr_start <payload> <VAR=value>...: the hook in its own session and group, as CC spawns it.
  tr_start() {
    local tp="$1"; shift
    printf '%s' "$tp" | env "$@" setsid /bin/bash "$SCHED_HOOK" >/dev/null 2>"${TR_ERR:-/dev/null}" &
    TR_PID=$!
  }
  # tr_kill <pid> [signal]: the group, as CC sends it. Waits for the hook, then clears the group.
  tr_kill() {
    kill "-${2:-TERM}" -- "-$1" 2>/dev/null
    tr_wait_gone "$1" "$(probe_scaled 250)"; wait "$1" 2>/dev/null; kill -9 -- "-$1" 2>/dev/null
  }
  # tr_stem <dir>: the file stem of the one record there, which is that occurrence's id.
  tr_stem() { local f; f=$(ls "$1"/*.json 2>/dev/null | head -1); f="${f##*/}"; printf '%s' "${f%.json}"; }
  # tr_oneone <reference dir> <schedule dir>: every record names one reference, each exactly once.
  tr_oneone() {
    local a b
    a=$(ls "$1" 2>/dev/null | sed 's/\.json$//' | LC_ALL=C sort)
    b=$(jq -r '.occurrence' "$2"/*.json 2>/dev/null | LC_ALL=C sort)
    [ -n "$a" ] && [ "$a" = "$b" ]
  }
  tr_n() { ls "$1"/*.json 2>/dev/null | wc -l | tr -d ' '; }
  tr_term() { grep -l '"result":"terminated:' "$1"/*.json 2>/dev/null | wc -l | tr -d ' '; }
  _TR_PID_POLLS=$(probe_scaled 500)   # 10 s for the child to reach its stall at f=1.
  _TR_DEATH_MS=$(probe_scaled 1000)   # the renderer, kill to gone.
  _TR_HOOK_MS=$(probe_scaled 1500)    # the hook, kill to exit: CC's SIGKILL backstop.
  XR15="${DHX_PROBE_XR_ROOT:-$HOME/repos/cross-repo}"
  R15="$XR15/scripts/schedule/dhx-schedule-render.cjs"
  S15="$XR15/scripts/schedule/dhx-schedule-store.cjs"
  L15="$XR15/scripts/schedule/dhx-schedule-lib.cjs"

  FH15="$SB/home15"; mkdir -p "$FH15/.claude"
  MARK15="$SB/mark15"; rm -f "$MARK15"; RAL15="$SB/ref-at-launch15"; rm -f "$RAL15"
  STALL15="$SB/stall15"; rm -f "$STALL15"
  mkdir -p "$SB/fakebin15"
  cat > "$SB/fakebin15/bash" <<FB15EOF
#!/bin/sh
case "\$*" in
  *dhx-schedule-context.sh*)
    ls "$SB/cache15"/.hooks/session-start/*/*.json 2>/dev/null | wc -l > "$RAL15"
    : > "$MARK15"; exec /bin/bash "\$@" ;;
  *) cat >/dev/null 2>&1; exit 0 ;;
esac
FB15EOF
  chmod +x "$SB/fakebin15/bash"
  # Stub renderer: emits, stops, and only then would file its record.
  cat > "$SB/render15.cjs" <<'JS15EOF'
const a=process.argv.slice(2),fs=require('fs'),p=require('path');
fs.writeSync(1,'due\n');
fs.writeFileSync(process.env.STALL15,String(process.pid));
Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,30000);
const j=a.indexOf('--session-key');const k=(j>=0&&a[j+1])||'nokey';
const d=p.join(process.env.DHX_SCHEDULE_CACHE_DIR,'health','session-start',k);
fs.mkdirSync(d,{recursive:true});fs.writeFileSync(p.join(d,'stub.json'),'{}\n');
JS15EOF
  P15='{"session_id":"probe-ctx-kill-0001","source":"resume"}'
  K15=$(printf '%s' "probe-ctx-kill-0001" | sha256sum | cut -c1-16)
  TR_ERR="$SB/err15" tr_start "$P15" PATH="$SB/fakebin15:$PATH" HOME="$FH15" STALL15="$STALL15" \
    DHX_SCHEDULE_RENDERER="$SB/render15.cjs" DHX_SCHEDULE_CACHE_DIR="$SB/cache15"
  DPID15=$TR_PID
  SEEN15=0; tr_wait_file "$STALL15" "$_TR_PID_POLLS" && SEEN15=1
  RPID15=$(cat "$STALL15" 2>/dev/null)
  T015=$(date +%s%3N)
  kill -TERM -- "-$DPID15" 2>/dev/null
  DEAD15=0; [ -n "$RPID15" ] && tr_wait_gone "$RPID15" "$(probe_scaled 250)" && DEAD15=$(( $(date +%s%3N) - T015 ))
  HOOK15=-1; tr_wait_gone "$DPID15" "$(probe_scaled 250)" && HOOK15=$(( $(date +%s%3N) - T015 ))
  wait "$DPID15" 2>/dev/null
  kill -9 -- "-$DPID15" 2>/dev/null
  RAL=$(tr -d ' ' < "$RAL15" 2>/dev/null)
  SD15="$SB/cache15/health/session-start/$K15"
  SCH15=$(tr_n "$SD15"); F15=$(ls "$SD15"/*.json 2>/dev/null | head -1)
  RES15=$(jq -r '.result // ""' "$F15" 2>/dev/null); EL15=$(jq -r '.elapsed_ms // ""' "$F15" 2>/dev/null); CS15=$(jq -r '.child_status // ""' "$F15" 2>/dev/null)
  EV15=$(jq -r '.event_hash // ""' "$F15" 2>/dev/null)
  REFEV15=$(jq -r '.event_hash // ""' "$(ls "$SB/cache15/.hooks/session-start/$K15"/*.json 2>/dev/null | head -1)" 2>/dev/null)
  OC15=$(jq -r '.occurrence // ""' "$F15" 2>/dev/null); ST15=$(tr_stem "$SB/cache15/.hooks/session-start/$K15")
  if [ "$SEEN15" = 1 ] && [ "${RAL:-0}" -ge 1 ] && [ "${SCH15:-0}" -eq 1 ] && [ "$RES15" = "terminated:SIGTERM" ] \
     && [ "$CS15" = 143 ] && [[ "$EL15" =~ ^[0-9]+$ ]] && [ -n "$EV15" ] && [ "$EV15" = "$REFEV15" ] \
     && [ -n "$OC15" ] && [ "$OC15" = "$ST15" ]; then
    check "[B15] reference record on disk at child launch ($RAL), and a group SIGTERM between the child's emit and its record leaves one terminated:SIGTERM record for that event (elapsed ${EL15} ms, child ${CS15})" ok
  else
    check "[B15] reference record precedes the child launch; a group kill between emit and record leaves a schedule-side record" fail \
      "stub-reached=$SEEN15 reference-at-launch=${RAL:-0} schedule=${SCH15:-0} result='$RES15' elapsed='$EL15' child='$CS15' event='$EV15' ref-event='$REFEV15' occurrence='$OC15' reference-stem='$ST15'"
  fi
  # The hook's stderr reaches CC. An unmatched glob read as a path would print here (the only thing
  # that tells a dropped nullglob from a loop that merely finds nothing).
  if [ ! -s "$SB/err15" ]; then
    check "[B15d] a group kill leaves the hook's stderr empty" ok
  else
    check "[B15d] a group kill leaves the hook's stderr empty" fail "$(head -c 200 "$SB/err15")"
  fi
  if [ "$DEAD15" -gt 0 ] && [ "$DEAD15" -le "$_TR_DEATH_MS" ] && [ "$HOOK15" -ge 0 ] && [ "$HOOK15" -le "$_TR_HOOK_MS" ]; then
    check "[B15b] the group SIGTERM ends a synchronous render at the kill ($DEAD15 ms, bound $_TR_DEATH_MS) and the hook inside CC's 1.5 s backstop ($HOOK15 ms)" ok
  else
    check "[B15b] the trap does not hold the render or the hook past the kill" fail "renderer=${DEAD15} ms (bound $_TR_DEATH_MS) hook=${HOOK15} ms (bound $_TR_HOOK_MS)"
  fi
  # B15c — no inner layer (operator ruling 2026-10-28): neither the renderer nor the shim handles it.
  if [ -r "$R15" ] && ! grep -qE "process\.on\(['\"]SIG|process\.once\(['\"]SIG" "$R15" && ! grep -qE '^[[:space:]]*trap ' "$CTX_SHIM"; then
    check "[B15c] the termination handling is the outer bash layer's alone: no signal handler in the renderer or the context shim" ok
  elif [ -r "$R15" ]; then
    check "[B15c] the termination handling is the outer bash layer's alone" fail "a signal handler appeared in the renderer or the shim"
  else
    echo "SKIP [B15c] no-inner-layer check — cross-repo renderer absent on this host"
  fi

  # tr_classify <cache root>: "<problems> <sessions> <verdict>" from the store's tree reader and the
  # lib's classifier. The clock sits past the grace window, so an unpaired occurrence says DEAD
  # rather than pending.
  tr_classify() {
    node -e '
const [S,L,refDir,schDir]=process.argv.slice(1);
const store=require(S),lib=require(L);
const r=store.readLegRecordTree(refDir,"session-start"),s=store.readLegRecordTree(schDir,"session-start");
const d=lib.classifyLegsDetailed({referenceTree:r,scheduleTree:s,terminationApplies:true,nowMs:Date.now()+lib.DEFAULT_PENDING_GRACE_MS+1000,pendingGraceMs:lib.DEFAULT_PENDING_GRACE_MS});
const k=Object.keys(d.sessions);
console.log([r.problems.length+s.problems.length,k.length,k.length?d.sessions[k[0]].verdict:"none"].join(" "));' \
      "$S15" "$L15" "$1/.hooks/session-start" "$1/health/session-start"
  }
  # B15r — THE SAME KILL AGAINST THE REAL RENDERER AND THE REAL READ PATH. A preload stops the real
  # renderer at the instant its real store opens the beat's temp file: past its real emit, short of
  # its real record, which is the 2026-10-25 gap and needs no timing. The hook's real bytes then go
  # through the store's tree reader (which runs validateRecord) and the lib's classifier, so a
  # record the consumer would refuse fails HERE, not on the health row a week later.
  if [ -r "$R15" ] && [ -r "$S15" ] && [ -r "$L15" ]; then
    FH15R="$SB/home15r"; mkdir -p "$FH15R/.claude"; STALL15R="$SB/stall15r"; rm -f "$STALL15R"
    cat > "$SB/stall15r.cjs" <<'JS15REOF'
const fs=require('fs'),open=fs.openSync;
fs.openSync=function(f,...r){
  if(String(f).includes('/health/session-start/')){
    fs.writeFileSync(process.env.STALL15R,String(process.pid));
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,30000);
  }
  return open.call(fs,f,...r);
};
JS15REOF
    K15R=$(printf '%s' "probe-ctx-kill-real" | sha256sum | cut -c1-16)
    tr_start '{"session_id":"probe-ctx-kill-real","source":"resume"}' HOME="$FH15R" STALL15R="$STALL15R" \
      NODE_OPTIONS="--require $SB/stall15r.cjs" DHX_SCHEDULE_RENDERER="$R15" DHX_SCHEDULE_CACHE_DIR="$SB/cache15r"
    DPID15R=$TR_PID
    SEEN15R=0; tr_wait_file "$STALL15R" "$_TR_PID_POLLS" && SEEN15R=1
    RPID15R=$(cat "$STALL15R" 2>/dev/null); T015R=$(date +%s%3N)
    kill -TERM -- "-$DPID15R" 2>/dev/null
    DEAD15R=0; [ -n "$RPID15R" ] && tr_wait_gone "$RPID15R" "$(probe_scaled 250)" && DEAD15R=$(( $(date +%s%3N) - T015R ))
    tr_wait_gone "$DPID15R" "$(probe_scaled 250)"
    wait "$DPID15R" 2>/dev/null
    kill -9 -- "-$DPID15R" 2>/dev/null
    V15R=$(tr_classify "$SB/cache15r" 2>"$SB/v15r-err")
    if [ "$SEEN15R" = 1 ] && [ "$DEAD15R" -gt 0 ] && [ "$DEAD15R" -le "$_TR_DEATH_MS" ] && [ "$V15R" = "0 1 terminated" ] \
       && tr_oneone "$SB/cache15r/.hooks/session-start/$K15R" "$SB/cache15r/health/session-start/$K15R"; then
      check "[B15r] the real renderer, killed between emit and record: dead at the kill ($DEAD15R ms), and the hook's bytes pass the real tree reader and pair as the consumer's 'terminated' verdict" ok
    else
      check "[B15r] the real renderer, killed between emit and record, dies at the kill and pairs as 'terminated'" fail \
        "stopped-at-beat=$SEEN15R renderer=${DEAD15R} ms (bound $_TR_DEATH_MS; a JS handler cannot run inside a synchronous render, so one reads as never) problems/sessions/verdict='$V15R' $(head -c 200 "$SB/v15r-err" 2>/dev/null)"
    fi
  else
    echo "SKIP [B15r] real-renderer group kill — cross-repo renderer/store/lib absent on this host"
  fi

  # B24 — THE TRAP'S NEGATIVE SPACE (2026-11-01). The cells above prove a record lands; these prove
  # nothing else changed. Each one has run red against a named mutant, reported in the decisions row.
  #   a  no signal: the normal beat and no termination record.
  #   b  a renderer that exits non-zero by itself, c  an absent renderer (the shim's early `exit 0`):
  #      a run that leaves no beat is not a termination. B15 is their positive control.
  #   d  an earlier occurrence's beat for the SAME event must not read as this occurrence's: repeated
  #      byte-identical events share one <event16> by design.
  #   e  a kill inside the reference transaction's `date`: bash now SURVIVES the group SIGTERM, so
  #      the stamp comes back empty, where it used to die with it. No malformed reference may land.
  #   f  the same kill when the retry fails too: no reference, so no child and no termination record.
  #      Either beat would have no partner, which reads MISSING-REFERENCE and FAILS the row.
  #   g  a kill inside the file-name clock: the fallback must still leave a pairable occurrence.
  #   h  a kill inside the EVENT digest, above the trap: the hook still dies at it, leaving nothing.
  #      A trap armed up there would survive, write an `undigested` record for a healthy event, and
  #      run the renderer with no digest.
  #   j  a kill after this occurrence's OWN beat, with a prior PAIRED occurrence of the same event:
  #      the stamped beat is found, so nothing is written.
  #   k  a TWIN (2026-11-01 close review, the real renderer): occurrence A stalled before its beat,
  #      byte-identical B runs to completion, A is group-killed. B's beat must not stand in for A's
  #      record; `health` would otherwise count 2 references, 1 schedule record, and read DEAD.
  #   l  a writer's orphaned `.tmp.<pid>` is no beat, even stamped with this occurrence's id, and
  #      another event's beat in the same session directory is not ours.
  #   m  the other side of l: another event in the session does not hide this occurrence's own beat,
  #      so a kill after it still writes nothing.
  #   n  the id the hook sends is the reference's file stem and passes the store's regex, or the store
  #      records null, and the hook would then never recognise a beat of its own.
  #   o  no reference on disk, no signal: nothing that could be stamped is sent.
  #   p  a kill after this occurrence's own beat with a byte-identical twin still in flight: no
  #      record (the count wrote a surplus here).
  #   q  that twin then finishes and a third occurrence is killed before its beat: it gets its own
  #      record, naming it (the surplus above made the count read it as paired).
  #   r  a kill after a repeat's own beat beside an OLDER DEAD occurrence of the event: no record,
  #      and the session stays DEAD (the count filled the deficit and read TERMINATED).
  #   s  beats for this event carrying a longer id, another id, null, or no field are not ours.
  #   i  a SIGTERM to the hook's pid ALONE (earlyoom's shape, and what [B15] sent until 2026-11-01): the
  #      trap waits out the child, whose normal beat lands, so no termination record.
  cat > "$SB/render24.cjs" <<'JS24EOF'
const a=process.argv.slice(2),fs=require('fs'),p=require('path');
const g=(n)=>{const i=a.indexOf(n);return i>=0?a[i+1]:''};
const ev=g('--event-hash'),own=process.env.DHX_SCHEDULE_OCCURRENCE||null;
const d=p.join(process.env.DHX_SCHEDULE_CACHE_DIR,'health','session-start',g('--session-key'));
if(process.env.EXIT24)process.exit(Number(process.env.EXIT24));
if(process.env.DECOY24){
  fs.mkdirSync(d,{recursive:true});
  [{occurrence:own+'7'},{occurrence:`${ev}.1.1.1`},{occurrence:null},{}].forEach((o,i)=>{
    fs.writeFileSync(p.join(d,`${ev}.${i+1}.1.0.json`),JSON.stringify({...o,result:'rendered:stub'})+'\n');});
}
if(process.env.ORPHAN24){
  fs.mkdirSync(d,{recursive:true});
  fs.writeFileSync(p.join(d,`${ev}.9.1.0.json.tmp.1`),JSON.stringify({occurrence:own,result:'rendered:stub'})+'\n');
}
if(process.env.STALL24){fs.writeFileSync(process.env.STALL24,String(process.pid));Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,Number(process.env.STALL24_MS||30000));}
fs.mkdirSync(d,{recursive:true});
fs.writeFileSync(p.join(d,`${ev}.${Date.now()}.${process.pid}.0.json`),JSON.stringify({occurrence:own,result:'rendered:stub'})+'\n');
if(process.env.AFTER24){fs.writeFileSync(process.env.AFTER24,String(process.pid));Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,30000);}
JS24EOF
  # b24run <name> <payload-sid> <VAR=value>...: to completion, no signal. Sets B24R/B24S.
  b24run() {
    local name="$1" sid="$2"; shift 2
    local k; k=$(printf '%s' "$sid" | sha256sum | cut -c1-16)
    mkdir -p "$SB/home24-$name/.claude"
    printf '{"session_id":"%s","source":"resume"}' "$sid" | env HOME="$SB/home24-$name" \
      DHX_SCHEDULE_CACHE_DIR="$SB/cache24-$name" "$@" timeout "$_T60" /bin/bash "$SCHED_HOOK" >/dev/null 2>&1
    B24R="$SB/cache24-$name/.hooks/session-start/$k"; B24S="$SB/cache24-$name/health/session-start/$k"
  }
  # A real beat when the real renderer is here, the stub's otherwise.
  R24A="$SB/render24.cjs"; [ -r "$R15" ] && R24A="$R15"
  b24run a probe-b24-a DHX_SCHEDULE_RENDERER="$R24A"
  if [ "$(tr_n "$B24R")" = 1 ] && [ "$(tr_n "$B24S")" = 1 ] && [ "$(tr_term "$B24S")" = 0 ]; then
    check "[B24a] no signal: one reference, one normal beat, no termination record" ok
  else
    check "[B24a] no signal: one reference, one normal beat, no termination record" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S")"
  fi
  b24run b probe-b24-b DHX_SCHEDULE_RENDERER="$SB/render24.cjs" EXIT24=3
  if [ "$(tr_n "$B24R")" = 1 ] && [ "$(tr_n "$B24S")" = 0 ]; then
    check "[B24b] a renderer that exits non-zero by itself leaves no termination record" ok
  else
    check "[B24b] a renderer that exits non-zero by itself leaves no termination record" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S")"
  fi
  b24run c probe-b24-c DHX_SCHEDULE_RENDERER="$SB/absent24.cjs"
  if [ "$(tr_n "$B24R")" = 1 ] && [ "$(tr_n "$B24S")" = 0 ]; then
    check "[B24c] an absent renderer (the shim's early exit 0) leaves no termination record" ok
  else
    check "[B24c] an absent renderer (the shim's early exit 0) leaves no termination record" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S")"
  fi
  # d: the same payload twice, into one session directory; the second run is killed mid-child.
  b24run d probe-b24-d DHX_SCHEDULE_RENDERER="$SB/render24.cjs"
  STALL24D="$SB/stall24d"; rm -f "$STALL24D"
  tr_start '{"session_id":"probe-b24-d","source":"resume"}' HOME="$SB/home24-d" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-d" \
    DHX_SCHEDULE_RENDERER="$SB/render24.cjs" STALL24="$STALL24D"
  DPID24=$TR_PID; tr_wait_file "$STALL24D" "$_TR_PID_POLLS"
  kill -TERM -- "-$DPID24" 2>/dev/null
  tr_wait_gone "$DPID24" "$(probe_scaled 250)"; wait "$DPID24" 2>/dev/null; kill -9 -- "-$DPID24" 2>/dev/null
  HASH24D=$(ls "$B24S" 2>/dev/null | sed -n 's/^\([0-9a-f]\{16\}\)\..*\.json$/\1/p' | sort -u | wc -l | tr -d ' ')
  if [ "$(tr_n "$B24R")" = 2 ] && [ "$(tr_n "$B24S")" = 2 ] && [ "$(tr_term "$B24S")" = 1 ] && [ "$HASH24D" = 1 ]; then
    check "[B24d] an earlier occurrence's beat for the same event does not absorb this occurrence's group kill" ok
  else
    check "[B24d] an earlier occurrence's beat for the same event does not absorb this occurrence's group kill" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S") event-hashes=$HASH24D"
  fi
  # e/f/g: a PATH-local `date` that stops on one argument, once, and is group-killed there.
  mkdir -p "$SB/fakedate24"
  cat > "$SB/fakedate24/date" <<FD24EOF
#!/bin/sh
if [ "\$1" = "\$DATE24_ARG" ]; then
  if mkdir "\$DATE24.lock" 2>/dev/null; then : > "\$DATE24.mark"; exec sleep 30; fi
  [ -n "\${DATE24_FAIL:-}" ] && exit 1
fi
exec $(command -v date) "\$@"
FD24EOF
  chmod +x "$SB/fakedate24/date"
  # b24date <name> <argument to stop on> [VAR=value...]: run, group-kill at the stop, wait. Sets B24R/B24S.
  b24date() {
    local name="$1" arg="$2" k; shift 2
    k=$(printf '%s' "probe-b24-$name" | sha256sum | cut -c1-16)
    mkdir -p "$SB/home24-$name/.claude"
    tr_start "{\"session_id\":\"probe-b24-$name\",\"source\":\"resume\"}" PATH="$SB/fakedate24:$PATH" \
      HOME="$SB/home24-$name" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-$name" DHX_SCHEDULE_RENDERER="$SB/render24.cjs" \
      DATE24="$SB/date24-$name" DATE24_ARG="$arg" "$@"
    local pid=$TR_PID
    tr_wait_file "$SB/date24-$name.mark" "$_TR_PID_POLLS"
    kill -TERM -- "-$pid" 2>/dev/null
    tr_wait_gone "$pid" "$(probe_scaled 250)"; wait "$pid" 2>/dev/null; kill -9 -- "-$pid" 2>/dev/null
    B24R="$SB/cache24-$name/.hooks/session-start/$k"; B24S="$SB/cache24-$name/health/session-start/$k"
  }
  b24date e -u
  ST24E=$(jq -r '.fired_at // ""' "$(ls "$B24R"/*.json 2>/dev/null | head -1)" 2>/dev/null)
  if [ "$(tr_n "$B24R")" = 1 ] && [[ "$ST24E" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
     && [ "$(tr_n "$B24S")" = 1 ] && [ "$(tr_term "$B24S")" = 0 ]; then
    check "[B24e] a group kill inside the reference's fired_at stamp: the retry writes a well-formed reference and the child beats normally" ok
  else
    check "[B24e] a group kill inside the reference's fired_at stamp lands no malformed reference" fail "reference=$(tr_n "$B24R") fired_at='$ST24E' schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S")"
  fi
  b24date f -u DATE24_FAIL=1
  if [ -z "$(ls -A "$B24R" 2>/dev/null)" ] && [ "$(tr_n "$B24S")" = 0 ]; then
    check "[B24f] a kill that costs the reference record runs no child and writes no termination record (no file with no partner)" ok
  else
    check "[B24f] a kill that costs the reference record leaves nothing" fail "reference-dir='$(ls -A "$B24R" 2>/dev/null | head -3 | tr '\n' ' ')' schedule=$(tr_n "$B24S")"
  fi
  b24date g '+%s%3N'
  if [ "$(tr_n "$B24R")" = 1 ] && [ "$(tr_n "$B24S")" = 1 ] && [ "$(tr_term "$B24S")" = 0 ]; then
    check "[B24g] a group kill inside the file-name clock falls back and the occurrence pairs normally" ok
  else
    check "[B24g] a group kill inside the file-name clock falls back and the occurrence pairs normally" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S")"
  fi
  # j: the same payload twice again; the second run is killed AFTER its own beat landed.
  b24run j probe-b24-j DHX_SCHEDULE_RENDERER="$SB/render24.cjs"
  AFTER24J="$SB/after24j"; rm -f "$AFTER24J"
  tr_start '{"session_id":"probe-b24-j","source":"resume"}' HOME="$SB/home24-j" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-j" \
    DHX_SCHEDULE_RENDERER="$SB/render24.cjs" AFTER24="$AFTER24J"
  DPID24J=$TR_PID; tr_wait_file "$AFTER24J" "$_TR_PID_POLLS"
  kill -TERM -- "-$DPID24J" 2>/dev/null
  tr_wait_gone "$DPID24J" "$(probe_scaled 250)"; wait "$DPID24J" 2>/dev/null; kill -9 -- "-$DPID24J" 2>/dev/null
  if [ -e "$AFTER24J" ] && [ "$(tr_n "$B24R")" = 2 ] && [ "$(tr_n "$B24S")" = 2 ] && [ "$(tr_term "$B24S")" = 0 ]; then
    check "[B24j] a kill after this occurrence's own beat, a prior paired occurrence present: its stamped beat is found, so nothing is written" ok
  else
    check "[B24j] a kill after this occurrence's own beat writes no termination record" fail "own-beat-reached=$([ -e "$AFTER24J" ] && echo 1 || echo 0) reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S")"
  fi
  # k: the reviewer's shape. stall15r.cjs is B15r's preload: A stops at its real beat's temp file.
  if [ -r "$R15" ] && [ -r "$S15" ] && [ -r "$L15" ] && [ -e "$SB/stall15r.cjs" ]; then
    FH24K="$SB/home24-k"; mkdir -p "$FH24K/.claude"; STALL24K="$SB/stall24k"; rm -f "$STALL24K"
    P24K='{"session_id":"probe-b24-k","source":"resume"}'
    K24K=$(printf '%s' "probe-b24-k" | sha256sum | cut -c1-16)
    tr_start "$P24K" HOME="$FH24K" STALL15R="$STALL24K" NODE_OPTIONS="--require $SB/stall15r.cjs" \
      DHX_SCHEDULE_RENDERER="$R15" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-k"
    DPID24K=$TR_PID; tr_wait_file "$STALL24K" "$_TR_PID_POLLS"
    printf '%s' "$P24K" | env HOME="$FH24K" DHX_SCHEDULE_RENDERER="$R15" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-k" \
      timeout "$_T60" /bin/bash "$SCHED_HOOK" >/dev/null 2>&1
    kill -TERM -- "-$DPID24K" 2>/dev/null
    tr_wait_gone "$DPID24K" "$(probe_scaled 250)"; wait "$DPID24K" 2>/dev/null; kill -9 -- "-$DPID24K" 2>/dev/null
    R24K="$SB/cache24-k/.hooks/session-start/$K24K"; S24K="$SB/cache24-k/health/session-start/$K24K"
    V24K=$(tr_classify "$SB/cache24-k" 2>"$SB/v24k-err")
    if [ -e "$STALL24K" ] && [ "$(tr_n "$R24K")" = 2 ] && [ "$(tr_n "$S24K")" = 2 ] && [ "$(tr_term "$S24K")" = 1 ] \
       && tr_oneone "$R24K" "$S24K" && [ "$V24K" = "0 1 terminated" ]; then
      check "[B24k] a twin that completes while A is stalled before its beat does not suppress A's record: 2 references, 2 schedule records, one terminated, the classifier reads 'terminated'" ok
    else
      check "[B24k] a twin that completes while A is stalled before its beat does not suppress A's record" fail \
        "A-stopped=$([ -e "$STALL24K" ] && echo 1 || echo 0) reference=$(tr_n "$R24K") schedule=$(tr_n "$S24K") terminated=$(tr_term "$S24K") problems/sessions/verdict='$V24K' $(head -c 200 "$SB/v24k-err" 2>/dev/null)"
    fi
  else
    echo "SKIP [B24k] twin occurrence — cross-repo renderer/store/lib absent on this host"
  fi
  # b24other <name> <VAR=file> [VAR=value...]: a `resume` run to completion, then a `compact` run of
  # the same session, a different event, group-killed at that file. Sets B24R/B24S.
  b24other() {
    local name="$1" pk="$2" wait="${2#*=}"; shift 2
    b24run "$name" "probe-b24-$name" DHX_SCHEDULE_RENDERER="$SB/render24.cjs"
    local pc="{\"session_id\":\"probe-b24-$name\",\"source\":\"compact\"}"
    rm -f "$wait"
    tr_start "$pc" HOME="$SB/home24-$name" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-$name" DHX_SCHEDULE_RENDERER="$SB/render24.cjs" "$pk" "$@"
    local pid=$TR_PID; tr_wait_file "$wait" "$_TR_PID_POLLS"
    kill -TERM -- "-$pid" 2>/dev/null
    tr_wait_gone "$pid" "$(probe_scaled 250)"; wait "$pid" 2>/dev/null; kill -9 -- "-$pid" 2>/dev/null
  }
  b24other l STALL24="$SB/stall24l" ORPHAN24=1
  if [ "$(tr_n "$B24R")" = 2 ] && [ "$(tr_n "$B24S")" = 2 ] && [ "$(tr_term "$B24S")" = 1 ]; then
    check "[B24l] another event's beat and an orphaned temp file stamped with this id are not this occurrence's beat" ok
  else
    check "[B24l] another event's beat and an orphaned temp file stamped with this id are not this occurrence's beat" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S")"
  fi
  b24other m AFTER24="$SB/after24m"
  if [ "$(tr_n "$B24R")" = 2 ] && [ "$(tr_n "$B24S")" = 2 ] && [ "$(tr_term "$B24S")" = 0 ]; then
    check "[B24m] another event in the session does not hide this occurrence's own beat: a kill after it writes nothing" ok
  else
    check "[B24m] another event in the session does not hide this occurrence's own beat" fail "reference=$(tr_n "$B24R") schedule=$(tr_n "$B24S") terminated=$(tr_term "$B24S")"
  fi
  # n: B24a's records, the real renderer's when it is on this host.
  b24run n probe-b24-n DHX_SCHEDULE_RENDERER="$R24A"
  ST24N=$(tr_stem "$B24R"); OC24N=$(jq -r '.occurrence // ""' "$(ls "$B24S"/*.json 2>/dev/null | head -1)" 2>/dev/null)
  RE24N=0
  if [ -r "$S15" ]; then
    RE24N=$(node -e 'console.log(require(process.argv[1]).RECORD_OCCURRENCE_RE.test(process.argv[2])?1:0)' "$S15" "$ST24N" 2>/dev/null)
  else
    RE24N=1; echo "SKIP [B24n] regex half — cross-repo store absent on this host"
  fi
  if [ -n "$ST24N" ] && [ "$OC24N" = "$ST24N" ] && [ "$RE24N" = 1 ]; then
    check "[B24n] the id the hook sends is its reference's file stem, passes the store's RECORD_OCCURRENCE_RE and comes back stamped on the beat" ok
  else
    check "[B24n] the id the hook sends is its reference's file stem and passes the store's regex" fail "stem='$ST24N' stamped='$OC24N' regex=$RE24N"
  fi
  # o: a regular file where the hooks root should be, so the reference cannot land.
  : > "$SB/notadir24"
  b24run o probe-b24-o DHX_SCHEDULE_RENDERER="$SB/render24.cjs" DHX_HOOKS_CACHE_DIR="$SB/notadir24"
  OC24O=$(jq -r '.occurrence' "$(ls "$B24S"/*.json 2>/dev/null | head -1)" 2>/dev/null)
  if [ "$(tr_n "$B24S")" = 1 ] && [ "$OC24O" = null ]; then
    check "[B24o] no reference on disk: the child is sent no id" ok
  else
    check "[B24o] no reference on disk: the child is sent no id" fail "schedule=$(tr_n "$B24S") stamped='$OC24O'"
  fi
  # s: the stub files four decoy beats for this event, then stops short of its own.
  STALL24S="$SB/stall24s"; rm -f "$STALL24S"; mkdir -p "$SB/home24-s/.claude"
  K24S=$(printf '%s' "probe-b24-s" | sha256sum | cut -c1-16)
  tr_start '{"session_id":"probe-b24-s","source":"resume"}' HOME="$SB/home24-s" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-s" \
    DHX_SCHEDULE_RENDERER="$SB/render24.cjs" STALL24="$STALL24S" DECOY24=1
  DPID24S=$TR_PID; tr_wait_file "$STALL24S" "$_TR_PID_POLLS"; tr_kill "$DPID24S"
  S24S="$SB/cache24-s/health/session-start/$K24S"
  if [ -e "$STALL24S" ] && [ "$(tr_n "$S24S")" = 5 ] && [ "$(tr_term "$S24S")" = 1 ]; then
    check "[B24s] beats for this event carrying a longer id, another id, null or no field are not ours: the kill still writes its record" ok
  else
    check "[B24s] beats for this event carrying a longer id, another id, null or no field are not ours" fail "stub-reached=$([ -e "$STALL24S" ] && echo 1 || echo 0) schedule=$(tr_n "$S24S") terminated=$(tr_term "$S24S")"
  fi
  # p, q, r: the close review's shapes, the real renderer stopped either side of its real beat.
  if [ -r "$R15" ] && [ -r "$S15" ] && [ -r "$L15" ]; then
    cat > "$SB/pause24.cjs" <<'JS24PEOF'
const fs=require('fs');
function pause(){fs.writeFileSync(process.env.MARK24,String(process.pid));while(!fs.existsSync(process.env.RELEASE24)){Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,10);}}
const op=fs.openSync;fs.openSync=function(f,...a){if(process.env.PHASE24==='before'&&String(f).includes('/health/session-start/'))pause();return op.call(fs,f,...a);};
const rn=fs.renameSync;fs.renameSync=function(f,t,...a){const r=rn.call(fs,f,t,...a);if(process.env.PHASE24==='after'&&String(t).includes('/health/session-start/'))pause();return r;};
JS24PEOF
    mkdir -p "$SB/home24-real/.claude"
    # b24pause <tag> <before|after> <cache root> <payload>: starts it, returns at the pause. Sets TR_PID.
    b24pause() {
      tr_start "$4" HOME="$SB/home24-real" DHX_SCHEDULE_RENDERER="$R15" DHX_SCHEDULE_CACHE_DIR="$3" \
        NODE_OPTIONS="--require $SB/pause24.cjs" PHASE24="$2" MARK24="$3.$1.mark" RELEASE24="$3.$1.release"
      tr_wait_file "$3.$1.mark" "$_TR_PID_POLLS"
    }
    C24="$SB/cache24-pq"; P24P='{"session_id":"probe-b24-pq","source":"resume"}'
    K24P=$(printf '%s' "probe-b24-pq" | sha256sum | cut -c1-16)
    R24P="$C24/.hooks/session-start/$K24P"; S24P="$C24/health/session-start/$K24P"
    b24pause A before "$C24" "$P24P"; PA24=$TR_PID
    b24pause B after "$C24" "$P24P"; PB24=$TR_PID
    tr_kill "$PB24"
    if [ -e "$C24.B.mark" ] && [ "$(tr_n "$R24P")" = 2 ] && [ "$(tr_n "$S24P")" = 1 ] && [ "$(tr_term "$S24P")" = 0 ]; then
      check "[B24p] a kill after this occurrence's own beat with a byte-identical twin in flight writes nothing: the id finds its beat" ok
    else
      check "[B24p] a kill after this occurrence's own beat with a twin in flight writes nothing" fail "at-beat=$([ -e "$C24.B.mark" ] && echo 1 || echo 0) reference=$(tr_n "$R24P") schedule=$(tr_n "$S24P") terminated=$(tr_term "$S24P")"
    fi
    : > "$C24.A.release"; tr_wait_gone "$PA24" "$(probe_scaled 250)"; wait "$PA24" 2>/dev/null; kill -9 -- "-$PA24" 2>/dev/null
    b24pause C before "$C24" "$P24P"; PC24=$TR_PID
    tr_kill "$PC24"
    V24Q=$(tr_classify "$C24" 2>"$SB/v24q-err")
    if [ -e "$C24.C.mark" ] && [ "$(tr_n "$R24P")" = 3 ] && [ "$(tr_n "$S24P")" = 3 ] && [ "$(tr_term "$S24P")" = 1 ] \
       && tr_oneone "$R24P" "$S24P" && [ "$V24Q" = "0 1 terminated" ]; then
      check "[B24q] the twin finishes, a third occurrence is killed before its beat: 3 references, 3 schedule records one to one, its own termination record, the classifier reads 'terminated'" ok
    else
      check "[B24q] a third occurrence killed before its beat gets its own termination record" fail \
        "at-beat=$([ -e "$C24.C.mark" ] && echo 1 || echo 0) reference=$(tr_n "$R24P") schedule=$(tr_n "$S24P") terminated=$(tr_term "$S24P") problems/sessions/verdict='$V24Q' $(head -c 200 "$SB/v24q-err" 2>/dev/null)"
    fi
    C24R="$SB/cache24-r"; P24R='{"session_id":"probe-b24-r","source":"resume"}'
    K24R=$(printf '%s' "probe-b24-r" | sha256sum | cut -c1-16)
    R24R="$C24R/.hooks/session-start/$K24R"; S24R="$C24R/health/session-start/$K24R"
    b24pause X before "$C24R" "$P24R"; PX24=$TR_PID; tr_kill "$PX24" KILL
    b24pause Y after "$C24R" "$P24R"; PY24=$TR_PID; tr_kill "$PY24"
    V24R=$(tr_classify "$C24R" 2>"$SB/v24r-err")
    if [ -e "$C24R.Y.mark" ] && [ "$(tr_n "$R24R")" = 2 ] && [ "$(tr_n "$S24R")" = 1 ] && [ "$(tr_term "$S24R")" = 0 ] && [ "$V24R" = "0 1 dead" ]; then
      check "[B24r] a kill after a repeat's own beat beside an older DEAD occurrence writes nothing, and the session stays DEAD" ok
    else
      check "[B24r] a kill after a repeat's own beat beside an older DEAD occurrence writes nothing, and the session stays DEAD" fail \
        "at-beat=$([ -e "$C24R.Y.mark" ] && echo 1 || echo 0) reference=$(tr_n "$R24R") schedule=$(tr_n "$S24R") terminated=$(tr_term "$S24R") problems/sessions/verdict='$V24R' $(head -c 200 "$SB/v24r-err" 2>/dev/null)"
    fi
  else
    echo "SKIP [B24p-r] close-review shapes — cross-repo renderer/store/lib absent on this host"
  fi
  STALL24I="$SB/stall24i"; rm -f "$STALL24I"; mkdir -p "$SB/home24-i/.claude"
  K24I=$(printf '%s' "probe-b24-i" | sha256sum | cut -c1-16)
  tr_start '{"session_id":"probe-b24-i","source":"resume"}' HOME="$SB/home24-i" DHX_SCHEDULE_CACHE_DIR="$SB/cache24-i" \
    DHX_SCHEDULE_RENDERER="$SB/render24.cjs" STALL24="$STALL24I" STALL24_MS=300
  DPID24I=$TR_PID; tr_wait_file "$STALL24I" "$_TR_PID_POLLS"
  kill -TERM "$DPID24I" 2>/dev/null
  tr_wait_gone "$DPID24I" "$(probe_scaled 250)"; wait "$DPID24I" 2>/dev/null; kill -9 -- "-$DPID24I" 2>/dev/null
  S24I="$SB/cache24-i/health/session-start/$K24I"
  if [ "$(tr_n "$S24I")" = 1 ] && [ "$(tr_term "$S24I")" = 0 ]; then
    check "[B24i] a SIGTERM to the hook's pid alone: the child finishes, its normal beat lands, no termination record" ok
  else
    check "[B24i] a SIGTERM to the hook's pid alone: the child finishes, its normal beat lands, no termination record" fail "schedule=$(tr_n "$S24I") terminated=$(tr_term "$S24I")"
  fi
  mkdir -p "$SB/fakesha24" "$SB/home24-h/.claude"
  cat > "$SB/fakesha24/sha256sum" <<FS24EOF
#!/bin/sh
n=\$(ls -d "$SB/sha24".* 2>/dev/null | wc -l)
mkdir "$SB/sha24.\$n"
if [ "\$n" -eq 1 ]; then : > "$SB/sha24-mark"; exec sleep 30; fi
exec $(command -v sha256sum) "\$@"
FS24EOF
  chmod +x "$SB/fakesha24/sha256sum"
  K24H=$(printf '%s' "probe-b24-h" | sha256sum | cut -c1-16)
  tr_start '{"session_id":"probe-b24-h","source":"resume"}' PATH="$SB/fakesha24:$PATH" HOME="$SB/home24-h" \
    DHX_SCHEDULE_CACHE_DIR="$SB/cache24-h" DHX_SCHEDULE_RENDERER="$SB/render24.cjs"
  DPID24H=$TR_PID; tr_wait_file "$SB/sha24-mark" "$_TR_PID_POLLS"
  kill -TERM -- "-$DPID24H" 2>/dev/null
  tr_wait_gone "$DPID24H" "$(probe_scaled 250)"; wait "$DPID24H" 2>/dev/null; kill -9 -- "-$DPID24H" 2>/dev/null
  N24H=$(find "$SB/cache24-h" -type f 2>/dev/null | wc -l | tr -d ' ')
  if [ -e "$SB/sha24-mark" ] && [ "$N24H" = 0 ]; then
    check "[B24h] a group kill inside the event digest, above the trap, leaves no record of either kind" ok
  else
    check "[B24h] a group kill inside the event digest, above the trap, leaves no record of either kind" fail "digest-reached=$([ -e "$SB/sha24-mark" ] && echo 1 || echo 0) files=$N24H"
  fi
else
  echo "SKIP [B7-B8,B12-B13,B15,B24] context-leg forwarding smoke — sha256sum/jq/node or the installed shim absent"
fi

# B9-B11 — DIGEST-TOOL PORTABILITY (cross-repo brief 2026-08-23 "schedule digest tool policy").
# Policy: every computing site runs ONE chain, `sha256sum` then `shasum -a 256`, for BOTH the
# session key and the event key (the dhx/dhx-poll-guard.sh SESSION_HASH precedent). Before this,
# a shasum-only host (macOS) produced NO reference beat at all — the guarded block was skipped
# on an empty session key — while the renderer still wrote its own beat, so health reported
# MISSING-REFERENCE and FAILed. Driven with a PATH that holds every tool EXCEPT sha256sum.
# The expected values come from the real sha256sum, so this also pins that the two tools
# agree byte-for-byte on the same canonicalised input.
if command -v sha256sum >/dev/null 2>&1 && command -v shasum >/dev/null 2>&1 \
   && command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  # Build a PATH that has no sha256sum on it. Only the dirs that actually CARRY
  # sha256sum need a sanitised mirror; every other dir passes through untouched.
  #
  # This used to mirror the WHOLE PATH — 9289 files across 28 dirs, one
  # $(basename) fork and up to one ln -s each. Profiled 2026-08-23: ~28k of the
  # probe's 63k traced commands, and the dominant term in a 20.2s runtime against
  # a 30s D-16 cap. On this host exactly 2 of 28 PATH dirs carry sha256sum
  # (/usr/bin, /bin), so the mirror shrinks by ~83% and the forks go to zero.
  # ${f##*/} is the fork-free spelling of basename.
  NSDIR="$SB/nosha"; mkdir -p "$NSDIR"
  IFS=: read -r -a _PDIRS <<<"$PATH"
  _NSPATH=()
  for d in "${_PDIRS[@]}"; do
    [ -d "$d" ] || continue
    if [ ! -e "$d/sha256sum" ]; then
      _NSPATH+=("$d")
      continue
    fi
    for f in "$d"/*; do
      b=${f##*/}
      [ "$b" = sha256sum ] && continue
      [ -x "$f" ] && [ ! -e "$NSDIR/$b" ] && ln -s "$f" "$NSDIR/$b" 2>/dev/null
    done
    _NSPATH+=("$NSDIR")
  done
  # $NS stays the PATH STRING the cells below consume, so their `PATH="$NS"` uses
  # are unchanged. Dir order is preserved, so shadowing precedence is too.
  NS=$(IFS=:; printf '%s' "${_NSPATH[*]}")
  if env PATH="$NS" sh -c 'command -v sha256sum' >/dev/null 2>&1; then
    echo "SKIP [B9-B11] could not build a sha256sum-less PATH"
  else
    P3='{"session_id":"probe-nosha-0001","transcript_path":"/probe/probe-nosha-0001.jsonl","cwd":"/probe","prompt":"100% - cafe"}'
    EXP_EV=$(printf '%s' "$P3" | sha256sum | cut -c1-16)
    EXP_SK=$(printf '%s' "probe-nosha-0001" | sha256sum | cut -c1-16)
    # B9 — registry hook (prompt leg reference beat)
    FH3="$SB/home3"; mkdir -p "$FH3/.claude"
    printf '%s' "$P3" | env PATH="$NS" HOME="$FH3" CLAUDE_CODE_SESSION_ID=probe-nosha-0001 bash "$REGISTRY_HOOK" >/dev/null 2>&1
    B9F=$(ls "$FH3/.cache/dhx/hooks/prompt/$EXP_SK/$EXP_EV".*.json 2>/dev/null | head -1)
    B9E=$(sed -n 's/.*"event_hash":"\([^"]*\)".*/\1/p' "$B9F" 2>/dev/null)
    if [ -n "$B9F" ] && [ -f "$B9F" ] && [ "$B9E" = "$EXP_EV" ]; then
      check "[B9] registry reference beat written via shasum fallback; session key + event digest identical to sha256sum's ($EXP_SK/$EXP_EV)" ok
    else
      check "[B9] registry reference beat written via shasum fallback with sha256sum-identical keys" fail \
        "beat=$( [ -n "$B9F" ] && [ -f "$B9F" ] && echo present || echo ABSENT ) event=${B9E:-none} want=$EXP_EV"
    fi
    # B10 — the pair hook (session-start leg reference beat + forwarded digest)
    FH4="$SB/home4"; mkdir -p "$FH4/.claude"
    REC4="$SB/rec4.txt"; : > "$REC4"
    cat > "$SB/render4.cjs" <<'JS4EOF'
const a=process.argv.slice(2);
const i=a.indexOf('--event-hash');
require('fs').appendFileSync(process.env.REC,(i>=0?a[i+1]:'<none>')+'\n');
JS4EOF
    mkdir -p "$SB/fakebin4"
    cat > "$SB/fakebin4/bash" <<'FB4EOF'
#!/bin/sh
case "$*" in
  *dhx-schedule-context.sh*) exec /bin/bash "$@" ;;
  *) cat >/dev/null 2>&1; exit 0 ;;
esac
FB4EOF
    chmod +x "$SB/fakebin4/bash"
    printf '%s' "$P3" | env PATH="$SB/fakebin4:$NS" HOME="$FH4" REC="$REC4" \
      DHX_SCHEDULE_RENDERER="$SB/render4.cjs" DHX_SCHEDULE_CACHE_DIR="$SB/cache4" \
      /bin/bash "$SCHED_HOOK" >/dev/null 2>&1
    B10F=$(ls "$SB/cache4/.hooks/session-start/$EXP_SK/$EXP_EV".*.json 2>/dev/null | head -1)
    B10E=$(sed -n 's/.*"event_hash":"\([^"]*\)".*/\1/p' "$B10F" 2>/dev/null)
    if [ -n "$B10F" ] && [ -f "$B10F" ] && [ "$B10E" = "$EXP_EV" ]; then
      check "[B10] pair-hook reference beat written via shasum fallback; session key + event digest identical to sha256sum's" ok
    else
      check "[B10] pair-hook reference beat written via shasum fallback with sha256sum-identical keys" fail \
        "beat=$( [ -n "$B10F" ] && [ -f "$B10F" ] && echo present || echo ABSENT ) event=${B10E:-none} want=$EXP_EV"
    fi
    # B11 — prompt shim (already had the fallback; pinned so the chain stays symmetric)
    : > "$REC4"
    printf '%s' "$P3" | env PATH="$NS" HOME="$FH4" REC="$REC4" DHX_SCHEDULE_RENDERER="$SB/render4.cjs" \
      DHX_SCHEDULE_CACHE_DIR="$SB/cache4" bash "$PROMPT_SHIM" >/dev/null 2>&1
    B11=$(head -1 "$REC4" 2>/dev/null)
    if [ "$B11" = "$EXP_EV" ]; then
      check "[B11] prompt shim event digest via shasum fallback identical to sha256sum's" ok
    else
      check "[B11] prompt shim event digest via shasum fallback identical to sha256sum's" fail "got=${B11:-none} want=$EXP_EV"
    fi
  fi
else
  echo "SKIP [B9-B11] digest-tool portability — sha256sum/shasum/jq/node absent"
fi

# B16 — ELIGIBILITY PARITY, BY BEHAVIOUR, INCLUDING EMPTY LEADING/MIDDLE FIELDS (2026-09-25).
# Both legs must agree, payload by payload, on whether this prompt is eligible: the shim
# "fires" when it reaches its renderer, the registry "fires" when it writes a prompt record.
# The two collapse cases are the teeth: `@tsv` + `IFS=$'\t' read` collapsed an EMPTY
# session_id (registry: agent id became the session key and a record was written) and an
# EMPTY transcript_path (shim: agent_id shifted into TRANSCRIPT, the subagent ran as a main
# session). Each is RED against the c76e949b copies via the *_OVERRIDE seam above.
if command -v sha256sum >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  printf '%s\n' "require('fs').appendFileSync(process.env.REC,'x\\n');" > "$SB/render16.cjs"
  b16() {  # b16 <label> <expect-eligible yes|no> <payload>
    local d="$SB/b16-$1"; mkdir -p "$d/h/.claude"; : > "$d/rec"
    printf '%s' "$3" | env HOME="$d/h" REC="$d/rec" DHX_SCHEDULE_CACHE_DIR="$d/sc" \
      DHX_SCHEDULE_RENDERER="$SB/render16.cjs" bash "$PROMPT_SHIM" >/dev/null 2>&1
    printf '%s' "$3" | env HOME="$d/h" DHX_HOOKS_CACHE_DIR="$d/hc" DHX_REGISTRY_SKIP_PANE_BACKFILL=1 \
      bash "$REGISTRY_HOOK" >/dev/null 2>&1
    local shim=no reg=no
    [ -s "$d/rec" ] && shim=yes
    [ -n "$(ls "$d/hc/prompt" 2>/dev/null)" ] && reg=yes
    if [ "$shim" = "$2" ] && [ "$reg" = "$2" ]; then
      check "[B16:$1] shim=$shim registry=$reg (expected eligible=$2)" ok
    else
      check "[B16:$1] shim and registry both eligible=$2" fail "shim=$shim registry=$reg"
    fi
  }
  # Positive control first: a dead harness (no renderer call, no record) would satisfy every
  # "no" row below, so the "yes" row proves both legs RAN before the others are believed.
  b16 main yes '{"session_id":"s16","transcript_path":"/p/s16.jsonl","cwd":"/p","prompt":"x"}'
  b16 subagent no '{"session_id":"s16","transcript_path":"/p/s16.jsonl","agent_id":"a16","cwd":"/p","prompt":"x"}'
  b16 no-session-id no '{"agent_id":"a16","transcript_path":"/p/s16.jsonl","cwd":"/p","prompt":"x"}'
  b16 no-transcript no '{"session_id":"s16","agent_id":"a16","cwd":"/p","prompt":"x"}'
  b16 empty-session-id no '{"session_id":"","transcript_path":"/p/s16.jsonl","cwd":"/p","prompt":"x"}'
else
  echo "SKIP [B16] eligibility parity — sha256sum/jq/node absent"
fi

# B17 — ONE CACHE-ROOT RULE ACROSS THE TWO ROOTS (2026-09-25). DHX_HOOKS_CACHE_DIR and
# DHX_SCHEDULE_CACHE_DIR are separately overridable, and the shims EXPORT the schedule root
# before Node runs, so a run that redirected only the hooks root wrote its reference beats to
# the temp root and its schedule records to the LIVE schedule root — the `dryrun-xyz` phantom
# health reported on 2026-09-20. Rule (cross-repo store.resolveCacheDir): schedule override,
# else `$DHX_HOOKS_CACHE_DIR/.schedule`, else ~/.cache/dhx/schedule.
#   B17a  the half-redirected pair hook AND prompt shim, real renderer, fake HOME: nothing
#         reaches the unredirected root (HOME's default), and — the POSITIVE control that makes
#         the zero mean something — records DO land under the derived root.
#   B17b  parity: both shims export the directory store.resolveCacheDir() resolves, for all
#         four set/unset combinations. The store is the cross-repo checkout's (B12's precedent).
#         The pair hook is a third site of the rule (2026-11-01): its termination record lands in
#         the directory the store resolves, for the same four combinations.
# The renderer is pinned explicitly: under a fake HOME the shims' default renderer path is
# absent, the shim exits before writing, and a leak check would pass vacuously.
# DHX_PROBE_XR_ROOT points B17 at a cross-repo LANE instead of the primary, so a
# renderer change can be proven against the real shims before it lands (2026-10-08). B17a is
# the end-to-end leg of the hook-origin marker: a renderer that requires it writes nothing
# unless the real shims supply it.
XR17="${DHX_PROBE_XR_ROOT:-$HOME/repos/cross-repo}"
R17="$XR17/scripts/schedule/dhx-schedule-render.cjs"
S17="$XR17/scripts/schedule/dhx-schedule-store.cjs"
if command -v sha256sum >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1 \
   && [ -r "$R17" ] && [ -r "$S17" ]; then
  FH17="$SB/home17"; HC17="$SB/hc17"; mkdir -p "$FH17/.claude"
  printf '{"session_id":"probe-sched-b17","source":"startup"}' \
    | env -u DHX_SCHEDULE_CACHE_DIR HOME="$FH17" DHX_HOOKS_CACHE_DIR="$HC17" DHX_SCHEDULE_RENDERER="$R17" \
      timeout "$_T120" bash "$SCHED_HOOK" >/dev/null 2>&1
  printf '{"session_id":"probe-sched-b17","transcript_path":"/p/b17.jsonl","cwd":"/p","prompt":"x"}' \
    | env -u DHX_SCHEDULE_CACHE_DIR HOME="$FH17" DHX_HOOKS_CACHE_DIR="$HC17" DHX_SCHEDULE_RENDERER="$R17" \
      bash "$PROMPT_SHIM" >/dev/null 2>&1
  LEAK17=$(find "$FH17/.cache/dhx/schedule" -type f 2>/dev/null | wc -l | tr -d ' ')
  DSS17=$(find "$HC17/.schedule/health/session-start" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  DPR17=$(find "$HC17/.schedule/health/prompt" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${LEAK17:-1}" -eq 0 ] && [ "${DSS17:-0}" -ge 1 ] && [ "${DPR17:-0}" -ge 1 ]; then
    check "[B17a] hooks-only redirection: 0 files under HOME's schedule root; session-start ($DSS17) and prompt ($DPR17) records under \$DHX_HOOKS_CACHE_DIR/.schedule" ok
  else
    check "[B17a] hooks-only redirection writes nothing under the unredirected schedule root" fail \
      "leaked=${LEAK17:-?} derived-session-start=${DSS17:-?} derived-prompt=${DPR17:-?} leaked-files='$(find "$FH17/.cache/dhx/schedule" -type f 2>/dev/null | head -2 | tr '\n' ' ')'"
  fi

  printf '%s\n' "require('fs').writeFileSync(process.env.OUT17, process.env.DHX_SCHEDULE_CACHE_DIR || '<unset>');" > "$SB/render17.cjs"
  # Signals its own group, so the hook's rule is reached the way only a kill reaches it. Safe only
  # under the `setsid` below: pid 0 is the caller's group.
  printf '%s\n' "process.kill(0,'SIGTERM');Atomics.wait(new Int32Array(new SharedArrayBuffer(4)),0,0,10000);" > "$SB/render17t.cjs"
  FH17B="$SB/home17b"; mkdir -p "$FH17B/.claude"
  b17() {  # b17 <label> <schedule-root|-> <hooks-root|->
    local label="$1" sc="$2" hc="$3" shim out want got envs=()
    [ "$sc" != - ] && envs+=("DHX_SCHEDULE_CACHE_DIR=$sc")
    [ "$hc" != - ] && envs+=("DHX_HOOKS_CACHE_DIR=$hc")
    want=$(env -u DHX_SCHEDULE_CACHE_DIR -u DHX_HOOKS_CACHE_DIR HOME="$FH17B" "${envs[@]}" \
      node -e 'process.stdout.write(require(process.argv[1]).resolveCacheDir())' "$S17" 2>/dev/null)
    for shim in context prompt; do
      out="$SB/b17-$label-$shim.out"; rm -f "$out"
      if [ "$shim" = context ]; then
        printf '{"session_id":"s17","source":"startup"}' | env -u DHX_SCHEDULE_CACHE_DIR -u DHX_HOOKS_CACHE_DIR \
          HOME="$FH17B" OUT17="$out" DHX_SCHEDULE_RENDERER="$SB/render17.cjs" "${envs[@]}" bash "$CTX_SHIM" >/dev/null 2>&1
      else
        printf '{"session_id":"s17","transcript_path":"/p/s17.jsonl","cwd":"/p","prompt":"x"}' | env -u DHX_SCHEDULE_CACHE_DIR -u DHX_HOOKS_CACHE_DIR \
          HOME="$FH17B" OUT17="$out" DHX_SCHEDULE_RENDERER="$SB/render17.cjs" "${envs[@]}" bash "$PROMPT_SHIM" >/dev/null 2>&1
      fi
      got=$(cat "$out" 2>/dev/null)
      # The shim exports the value as written; the store path.resolve()s it. Compare resolved.
      got=$(node -e 'process.stdout.write(require("path").resolve(process.argv[1]))' "${got:-<none>}")
      if [ -n "$want" ] && [ "$got" = "$want" ]; then
        check "[B17b:$label] $shim shim exports the root store.resolveCacheDir() resolves" ok
      else
        check "[B17b:$label] $shim shim and store.resolveCacheDir() agree" fail "shim=$got store=${want:-<store failed>}"
      fi
    done
    local tkey tdir tn
    tkey=$(printf '%s' "s17t-$label" | sha256sum | cut -c1-16)
    tdir="$want/health/session-start/$tkey"
    printf '{"session_id":"s17t-%s","source":"resume"}' "$label" | env -u DHX_SCHEDULE_CACHE_DIR -u DHX_HOOKS_CACHE_DIR \
      HOME="$FH17B" CLAUDE_CODE_SESSION_ID="s17t-$label" DHX_SCHEDULE_RENDERER="$SB/render17t.cjs" "${envs[@]}" timeout "$_T60" setsid -w /bin/bash "$SCHED_HOOK" >/dev/null 2>&1
    tn=$(grep -l '"result":"terminated:SIGTERM"' "$tdir"/*.json 2>/dev/null | wc -l | tr -d ' ')
    if [ -n "$want" ] && [ "${tn:-0}" -eq 1 ]; then
      check "[B17b:$label] pair hook's termination record lands under the root store.resolveCacheDir() resolves" ok
    else
      check "[B17b:$label] pair hook's termination record and store.resolveCacheDir() agree" fail "under-store-root=${tn:-0} store=${want:-<store failed>}"
    fi
  }
  b17 neither - -
  b17 schedule-only "$SB/sc17" -
  b17 hooks-only - "$SB/hc17b"
  b17 both "$SB/sc17" "$SB/hc17b"
else
  echo "SKIP [B17] cache-root rule — sha256sum/jq/node or the cross-repo renderer/store absent on this host"
fi

# B20 — THE REFERENCE ROOT, THE OTHER DIRECTION (2026-10-07). B17 made a HOOKS-only override
# safe; a SCHEDULE-only one still sent both reference beats to the LIVE ~/.cache/dhx/hooks,
# because the writers and the cross-repo reader keyed on DHX_HOOKS_CACHE_DIR alone. Three
# throwaway headless sessions on 2026-10-06 left reference beats with no schedule partner, and
# live health scored them DEAD for a week (cross-repo brief 2026-10-07-schedule-health-
# schedule-only-cache-redirect-leaks-reference). Rule, at every site: DHX_HOOKS_CACHE_DIR, else
# `$DHX_SCHEDULE_CACHE_DIR/.hooks`, else ~/.cache/dhx/hooks — applied by both reference writers,
# store.resolveHooksCacheDir(), and dhx-guard-load-assert.sh, which reads the same beats as its
# proof the plugin loaded (moving the writers without it injects a false SECURITY warning).
#   B20a  schedule-only, fake HOME, both writers + both shims (REAL renderer) + the guard:
#         ZERO files anywhere under HOME's hooks root; positive controls — both beats, the
#         guard's birth stamp and both schedule records land under the redirect; the guard
#         stays silent; and a beat-less negative control under the same env DOES warn, so the
#         silence means something.
#   B20b  parity, four combinations, a fresh HOME and session per cell: the directory each
#         writer's record lands in == the guard's birth-stamp root == store.resolveHooksCacheDir()
#         == a LITERAL expected root (so four identically wrong sites cannot agree their way green).
# DHX_PROBE_SCHEDULE_STORE / DHX_PROBE_GUARD_OVERRIDE are test-only seams: point them at a lane
# store or a pre-fix copy to run the negative control.
S20="${DHX_PROBE_SCHEDULE_STORE:-$HOME/repos/cross-repo/scripts/schedule/dhx-schedule-store.cjs}"
GUARD20="${DHX_PROBE_GUARD_OVERRIDE:-$REPO_ROOT/dhx/dhx-guard-load-assert.sh}"
if command -v sha256sum >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1 \
   && [ -r "$R17" ] && [ -r "$S20" ] && [ -r "$GUARD20" ]; then
  # Every inherited knob that could make a writer or the guard skip silently is cleared.
  b20env() { env -u DHX_SCHEDULE_CACHE_DIR -u DHX_HOOKS_CACHE_DIR -u QW_CELL -u DHX_GUARD_LOAD_ASSERT \
    -u DHX_GUARD_LOAD_ASSERT_WAIT_MS -u CLAUDE_CODE_SESSION_ID "$@"; }
  b20key() { printf '%s' "$1" | sha256sum | cut -c1-16; }
  b20ss() { printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"startup"}' "$1"; }
  b20up() { printf '{"session_id":"%s","transcript_path":"/p/%s.jsonl","hook_event_name":"UserPromptSubmit","cwd":"/p","prompt":"x"}' "$1" "$1"; }

  # --- B20a ---
  FH20="$SB/home20"; SC20="$SB/sc20"; mkdir -p "$FH20/.claude"; SID20=probe-sched-b20a; K20=$(b20key "$SID20")
  E20=(HOME="$FH20" DHX_SCHEDULE_CACHE_DIR="$SC20" DHX_SCHEDULE_RENDERER="$R17" DHX_GUARD_LOAD_ASSERT_WAIT_MS=300)
  b20ss "$SID20" | b20env "${E20[@]}" bash "$GUARD20" >/dev/null 2>&1
  b20ss "$SID20" | b20env "${E20[@]}" timeout "$_T120" bash "$SCHED_HOOK" >/dev/null 2>&1
  b20up "$SID20" | b20env "${E20[@]}" bash "$REGISTRY_HOOK" >/dev/null 2>&1
  b20up "$SID20" | b20env "${E20[@]}" bash "$PROMPT_SHIM" >/dev/null 2>&1
  G20=$(b20up "$SID20" | b20env "${E20[@]}" bash "$GUARD20" 2>/dev/null)
  LEAK20=$(find "$FH20/.cache/dhx/hooks" -type f 2>/dev/null | wc -l | tr -d ' ')
  RSS20=$(find "$SC20/.hooks/session-start/$K20" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  RPR20=$(find "$SC20/.hooks/prompt/$K20" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  BIRTH20=0; [ -s "$SC20/.hooks/guard-load-assert-state/$K20/birth" ] && BIRTH20=1
  SSS20=$(find "$SC20/health/session-start/$K20" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  SPR20=$(find "$SC20/health/prompt/$K20" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${LEAK20:-1}" -eq 0 ] && [ "${RSS20:-0}" -ge 1 ] && [ "${RPR20:-0}" -ge 1 ] && [ "$BIRTH20" -eq 1 ] \
     && [ "${SSS20:-0}" -ge 1 ] && [ "${SPR20:-0}" -ge 1 ] && [ -z "$G20" ]; then
    check "[B20a] schedule-only redirection: 0 files under HOME's hooks root; beats (session-start $RSS20, prompt $RPR20), guard birth and schedule records ($SSS20/$SPR20) under \$DHX_SCHEDULE_CACHE_DIR; guard silent" ok
  else
    check "[B20a] schedule-only redirection writes nothing under the unredirected hooks root" fail \
      "leaked=${LEAK20:-?} ref-ss=${RSS20:-?} ref-prompt=${RPR20:-?} birth=$BIRTH20 sched-ss=${SSS20:-?} sched-prompt=${SPR20:-?} guard-out=${G20:0:60} leaked-files='$(find "$FH20/.cache/dhx/hooks" -type f 2>/dev/null | sed "s|$FH20||" | head -3 | tr '\n' ' ')'"
  fi
  # Negative control: same env, no writers — the guard must warn, or its silence above is vacuous.
  SIDN20=probe-sched-b20a-nobeat
  b20ss "$SIDN20" | b20env "${E20[@]}" bash "$GUARD20" >/dev/null 2>&1
  GN20=$(b20up "$SIDN20" | b20env "${E20[@]}" bash "$GUARD20" 2>/dev/null)
  case "$GN20" in
    *'did not load'*) check "[B20a:control] beat-less session under the same env: the guard warns" ok ;;
    *) check "[B20a:control] beat-less session under the same env: the guard warns" fail "guard-out='${GN20:0:80}'" ;;
  esac

  # --- B20b ---
  b20() {  # b20 <label> <schedule-root|-> <hooks-root|-> <expected-root, literal>
    local label="$1" sc="$2" hc="$3" want="$4" h sid k envs=() store g rss rpr birth
    h="$SB/home20b-$label"; mkdir -p "$h/.claude"; sid="probe-sched-b20b-$label"; k=$(b20key "$sid")
    [ "$sc" != - ] && envs+=("DHX_SCHEDULE_CACHE_DIR=$sc")
    [ "$hc" != - ] && envs+=("DHX_HOOKS_CACHE_DIR=$hc")
    # CLAUDE_CODE_SESSION_ID = the payload id: a real fire, which the [B25] hand-run gate lets write.
    envs+=(HOME="$h" CLAUDE_CODE_SESSION_ID="$sid" DHX_SCHEDULE_RENDERER="$SB/absent-renderer-20.cjs" DHX_GUARD_LOAD_ASSERT_WAIT_MS=300)
    store=$(b20env "${envs[@]}" node -e 'process.stdout.write(require(process.argv[1]).resolveHooksCacheDir())' "$S20" 2>/dev/null)
    b20ss "$sid" | b20env "${envs[@]}" bash "$GUARD20" >/dev/null 2>&1
    b20ss "$sid" | b20env "${envs[@]}" timeout "$_T60" bash "$SCHED_HOOK" >/dev/null 2>&1
    b20up "$sid" | b20env "${envs[@]}" bash "$REGISTRY_HOOK" >/dev/null 2>&1
    g=$(b20up "$sid" | b20env "${envs[@]}" bash "$GUARD20" 2>/dev/null)
    rss=$(find "$want/session-start/$k" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
    rpr=$(find "$want/prompt/$k" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
    birth=0; [ -s "$want/guard-load-assert-state/$k/birth" ] && birth=1
    if [ "$store" = "$want" ] && [ "${rss:-0}" -ge 1 ] && [ "${rpr:-0}" -ge 1 ] && [ "$birth" -eq 1 ] && [ -z "$g" ]; then
      check "[B20b:$label] both writers, the guard and store.resolveHooksCacheDir() share the reference root" ok
    else
      check "[B20b:$label] both writers, the guard and store.resolveHooksCacheDir() share the reference root" fail \
        "want=$want store=${store:-<store failed>} ss-writer=$rss prompt-writer=$rpr guard-birth=$birth guard-out=${g:0:60} landed='$(find "$SB" -path "*/session-start/$k/*" -name '*.json' 2>/dev/null | sed "s|$SB/||" | head -2 | tr '\n' ' ')'"
    fi
  }
  b20 neither - - "$SB/home20b-neither/.cache/dhx/hooks"
  b20 hooks-only - "$SB/hc20b-h" "$SB/hc20b-h"
  b20 schedule-only "$SB/sc20b-s" - "$SB/sc20b-s/.hooks"
  b20 both "$SB/sc20b-b" "$SB/hc20b-b" "$SB/hc20b-b"
else
  echo "SKIP [B20] reference-root rule — sha256sum/jq/node, the cross-repo renderer/store, or the guard absent on this host"
fi

# B19 — THE DUE LIST RIDES ITS OWN ATTACHMENT, UNDER CC's PERSIST LINE (2026-10-06). Claude Code
# persists ONE hook's output over ~10 KB to a file and shows the model a 2 KB preview, and it
# judges each registered hook SEPARATELY (docs/hook-patterns.md HP-080). While the list was
# a child of session-start.sh it shared that hook's output with every advisory child, so a long
# advisory run hid it (cross-repo .planning/backlog/2026-10-06-schedule-sessionstart-output-own-
# hook-attachment.md; witness session 7d464d3e, list from char 12,138 of 16,138).
#
# Driven from the MANIFEST, the way CC runs it: every SessionStart command hooks.json registers
# runs as its own process with its own captured stdout — one attachment each. A fake `bash` on
# PATH passes the plugin's own hook scripts and the schedule child through and turns every
# `bash`-launched advisory child into 11,000 characters of filler (a fake `node` silences the
# node-launched ones), so whichever attachment carries the advisories
# is past the line. The cell needs BOTH: the list in exactly one attachment under 10,240
# characters, AND some attachment at or over 10,240 — the positive control that the filler
# arrived, without which "under the line" would pass on a run that printed nothing at all.
# Negative control (2026-10-06, pre-split wiring): FAIL — `list-attachments=1 list-size=178844
# largest=178844`, the list riding inside the dispatcher's own attachment.
if command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1 \
   && [ -e "$HOME/.claude/hooks/dhx-schedule-context.sh" ]; then
  FH19="$SB/home19"; mkdir -p "$FH19/.claude/hooks"
  # The manifest runs the plugin dir's dispatchers through $HOME/.claude/hooks links (delivery,
  # 2026-10-09): the fake home carries the same links, into this tree.
  for s19 in session-start.sh session-start-schedule.sh; do
    ln -s "$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/$s19" "$FH19/.claude/hooks/$s19"
  done
  mkdir -p "$SB/fakebin19"
  cat > "$SB/fakebin19/bash" <<'FB19EOF'
#!/bin/sh
case "$*" in
  */plugins/dhx/hooks/session-start*.sh*|*/.claude/hooks/session-start*.sh*|*dhx-schedule-context.sh*) exec /bin/bash "$@" ;;
  *) cat >/dev/null 2>&1; head -c 11000 /dev/zero | tr '\0' 'a'; echo; exit 0 ;;
esac
FB19EOF
  chmod +x "$SB/fakebin19/bash"
  # node-launched advisory children (mods-scan, roadmap vocab, cc-check-update) are stubbed too,
  # so this cell runs nothing real but the hook scripts, the shim and the stub renderer below.
  REALNODE19=$(command -v node)
  cat > "$SB/fakebin19/node" <<FN19EOF
#!/bin/sh
case "\$1" in
  "$SB/render19.cjs") exec "$REALNODE19" "\$@" ;;
  *) cat >/dev/null 2>&1; exit 0 ;;
esac
FN19EOF
  chmod +x "$SB/fakebin19/node"
  cat > "$SB/render19.cjs" <<'JS19EOF'
process.stdout.write('Scheduled work is due (2):\n' + '- item '.repeat(400) + '\n');
JS19EOF
  P19='{"session_id":"probe-ctx-attach-0001","source":"resume"}'
  OUT19="$SB/out19"; mkdir -p "$OUT19"; n19=0
  while IFS= read -r cmd19; do
    n19=$((n19+1))
    printf '%s' "$P19" | env PATH="$SB/fakebin19:$PATH" HOME="$FH19" \
      CLAUDE_PLUGIN_ROOT="$REPO_ROOT/dhx-plugin/plugins/dhx" \
      DHX_HOOKS_CACHE_DIR="$SB/hc19" DHX_SCHEDULE_CACHE_DIR="$SB/sc19" \
      DHX_SCHEDULE_RENDERER="$SB/render19.cjs" \
      /bin/bash -c "$cmd19" > "$OUT19/$n19.out" 2>/dev/null
  done < <(jq -r '.hooks.SessionStart[].hooks[].command' "$HOOKS_JSON")
  WITH19=0; WSIZE19=""; MAX19=0
  for f19 in "$OUT19"/*.out; do
    s19=$(wc -c < "$f19" | tr -d ' ')
    [ "$s19" -gt "$MAX19" ] && MAX19=$s19
    if grep -q 'Scheduled work is due (' "$f19"; then WITH19=$((WITH19+1)); WSIZE19="$WSIZE19$s19 "; fi
  done
  if [ "$WITH19" -eq 1 ] && [ "${WSIZE19% }" -lt 10240 ] && [ "$MAX19" -ge 10240 ]; then
    check "[B19] advisory output past 10 KB, due list still arrives in its own attachment under the line (${WSIZE19% } chars; largest attachment $MAX19)" ok
  else
    check "[B19] due list arrives in one attachment under 10,240 chars while another crosses it" fail \
      "list-attachments=$WITH19 list-size=${WSIZE19:-none} largest=$MAX19 hooks=$n19"
  fi
else
  echo "SKIP [B19] own-attachment cell — jq/node or the installed context shim absent"
fi

# B21 — THE HOOK-ORIGIN MARKER (2026-10-08, cross-repo brief "digested hand run blames the reference
# hook"). The renderer writes a health record only when DHX_SCHEDULE_HOOK_ORIGIN=1 is in its
# environment, so both shims must set it — a shim that dropped it would make every real session
# read DEAD. B21a: a stub renderer reports the variable each shim handed it, and the caller's own
# environment is scrubbed of it first, so only the shim can be the source. Positive control: the
# stub must have RUN for both shims (a missing report is a fail, never a pass).
if command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  printf '%s\n' "require('fs').writeFileSync(process.env.OUT21, process.env.DHX_SCHEDULE_HOOK_ORIGIN || '<unset>');" > "$SB/render21.cjs"
  FH21="$SB/home21"; mkdir -p "$FH21/.claude"
  for shim21 in prompt context; do
    out21="$SB/b21-$shim21.out"; rm -f "$out21"
    if [ "$shim21" = context ]; then
      printf '{"session_id":"s21","source":"resume"}' | env -u DHX_SCHEDULE_HOOK_ORIGIN HOME="$FH21" OUT21="$out21" \
        DHX_SCHEDULE_CACHE_DIR="$SB/sc21" DHX_SCHEDULE_RENDERER="$SB/render21.cjs" bash "$CTX_SHIM" >/dev/null 2>&1
    else
      printf '{"session_id":"s21","transcript_path":"/p/s21.jsonl","cwd":"/p","prompt":"x"}' | env -u DHX_SCHEDULE_HOOK_ORIGIN \
        HOME="$FH21" OUT21="$out21" DHX_SCHEDULE_CACHE_DIR="$SB/sc21" DHX_SCHEDULE_RENDERER="$SB/render21.cjs" bash "$PROMPT_SHIM" >/dev/null 2>&1
    fi
    got21=$(cat "$out21" 2>/dev/null || echo '<renderer-not-run>')
    if [ "$got21" = 1 ]; then
      check "[B21a:$shim21] shim hands the renderer DHX_SCHEDULE_HOOK_ORIGIN=1" ok
    else
      check "[B21a:$shim21] shim hands the renderer DHX_SCHEDULE_HOOK_ORIGIN=1" fail "renderer saw '$got21'"
    fi
  done
  # B21a': the marker is set for the renderer invocation only — never exported into the shim's
  # own environment, where a child the shim might later gain would inherit it.
  if grep -qE '^export DHX_SCHEDULE_HOOK_ORIGIN' "$PROMPT_SHIM" "$CTX_SHIM"; then
    check "[B21a'] marker is a per-invocation prefix, not exported" fail "export found"
  else
    check "[B21a'] marker is a per-invocation prefix, not exported" ok
  fi
else
  echo "SKIP [B21a] hook-origin marker — jq/node absent"
fi

# [B22] THE TRANSCRIPT PATH AND OFFSET REACH THE RENDERER (2026-10-13, HP-089). The renderer's
# prompt-marker delivery check needs the payload's transcript_path and the shim's own measurement
# of the transcript's size (cross-repo render.cjs step 6a and EARLY_TRANSCRIPT_SIZE). A stub
# renderer records its argv as JSON; a checker asserts the exact flags per scenario, and requires
# the stub to have RUN (the shim swallows its child's failures, so a missing record is a fail,
# never a pass). STANDING MUTANTS: three scratch copies of the shim — forwarding dropped, the flag
# passed on an empty path, the path unquoted — must each FAIL the same checks; each mutation
# asserts its anchor matched exactly once, so a renamed line cannot turn a mutant into a no-op.
if command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  printf '%s\n' "require('fs').writeFileSync(process.env.OUT22, JSON.stringify(process.argv.slice(2)));" > "$SB/render22.cjs"
  cat > "$SB/check22.cjs" <<'C22EOF'
// argv: <scenario> <out-file> <expected path> <expected size>; exit 0 = holds, else prints why.
const fs = require('fs');
const [scen, out, p, size] = process.argv.slice(2);
let a;
try { a = JSON.parse(fs.readFileSync(out, 'utf8')); } catch (_) { console.log('renderer-not-run'); process.exit(1); }
const count = (f) => a.filter((x) => x === f).length;
const after = (f) => (a.includes(f) ? a[a.indexOf(f) + 1] : '<absent>');
const why = [];
// Every scenario's payload carries cwd "/p"; since 45.1-15 the shim appends `--cwd <cwd>` last, on
// every call ([B23] owns its semantics), so each argc below counts that pair.
if (count('--cwd') !== 1 || a[a.length - 2] !== '--cwd' || a[a.length - 1] !== '/p') why.push('cwd pair ' + JSON.stringify(a.slice(-2)));
if (a[0] !== 'prompt' || a[1] !== '--session-id' || a[2] !== 's22' || a[3] !== '--event-hash') why.push('base argv ' + JSON.stringify(a.slice(0, 4)));
if (scen === 'full') {
  if (count('--transcript-path') !== 1 || after('--transcript-path') !== p) why.push('path ' + JSON.stringify(after('--transcript-path')));
  if (count('--transcript-offset') !== 1 || after('--transcript-offset') !== size) why.push('offset ' + JSON.stringify(after('--transcript-offset')));
  if (a.length !== 11) why.push('argc ' + a.length);
} else if (scen === 'missing') {
  if (count('--transcript-path') !== 1 || after('--transcript-path') !== p) why.push('path ' + JSON.stringify(after('--transcript-path')));
  if (count('--transcript-offset') !== 0) why.push('offset passed for a missing file');
  if (a.length !== 9) why.push('argc ' + a.length);
} else {
  if (count('--transcript-path') !== 0 || count('--transcript-offset') !== 0) why.push('flag passed with no path');
  if (a.length !== 7) why.push('argc ' + a.length);
}
if (why.length) { console.log(why.join('; ')); process.exit(1); }
C22EOF
  mkdir -p "$SB/tx dir22" "$SB/home22/.claude"
  TX22="$SB/tx dir22/it's a
path.jsonl"
  printf '%s\n' '{"type":"user"}' '{"type":"assistant"}' > "$TX22"
  SZ22=$(wc -c < "$TX22" | tr -d ' ')
  b22payload() {
    case "$1" in
      full)    jq -cn --arg p "$TX22" '{session_id:"s22",transcript_path:$p,cwd:"/p",prompt:"x"}' ;;
      missing) jq -cn --arg p "$SB/tx dir22/absent.jsonl" '{session_id:"s22",transcript_path:$p,cwd:"/p",prompt:"x"}' ;;
      empty)   printf '%s' '{"session_id":"s22","transcript_path":"","cwd":"/p","prompt":"x"}' ;;
      omitted) printf '%s' '{"session_id":"s22","cwd":"/p","prompt":"x"}' ;;
    esac
  }
  # b22 <shim> <scenario> → stdout: checker's reason on failure; rc 0 when the scenario holds.
  b22() {
    local out="$SB/b22-$2.out" expect="$TX22"
    [ "$2" = missing ] && expect="$SB/tx dir22/absent.jsonl"
    rm -f "$out"
    b22payload "$2" | env -u DHX_SCHEDULE_HOOK_ORIGIN HOME="$SB/home22" OUT22="$out" DHX_SCHEDULE_CACHE_DIR="$SB/sc22" \
      DHX_SCHEDULE_RENDERER="$SB/render22.cjs" bash "$1" >/dev/null 2>&1
    node "$SB/check22.cjs" "$2" "$out" "$expect" "$SZ22"
  }
  for scen22 in full missing empty omitted; do
    why22=$(b22 "$PROMPT_SHIM" "$scen22") && check "[B22:$scen22] renderer argv carries exactly the transcript flags (case: $scen22)" ok \
      || check "[B22:$scen22] renderer argv carries exactly the transcript flags (case: $scen22)" fail "$why22"
  done
  # The standing mutants. mutate22 <name> <from> <to>: a copy of the shim with ONE exact edit.
  mutate22() {
    node -e '
      const fs = require("fs"); const [src, dst, from, to] = process.argv.slice(1);
      const s = fs.readFileSync(src, "utf8"); const n = s.split(from).length - 1;
      if (n !== 1) { console.log("anchor matched " + n + " times"); process.exit(1); }
      fs.writeFileSync(dst, s.replace(from, to));' "$PROMPT_SHIM" "$SB/mut22-$1.sh" "$2" "$3"
  }
  mut22() { # <name> <scenario that must fail> <from> <to>
    local why
    if ! why=$(mutate22 "$1" "$3" "$4"); then
      check "[B22m:$1] mutant fails the $2 check" fail "mutation not applied: $why"
    elif b22 "$SB/mut22-$1.sh" "$2" >/dev/null; then
      check "[B22m:$1] mutant fails the $2 check" fail "the broken shim PASSED — the check cannot fail"
    else
      check "[B22m:$1] mutant fails the $2 check" ok
    fi
  }
  mut22 no-forward full '  RENDER_ARGS+=(--transcript-path "$TRANSCRIPT")
' ''
  mut22 empty-flag empty 'if [ -n "${TRANSCRIPT:-}" ]; then
  RENDER_ARGS+=' 'if true; then
  RENDER_ARGS+='
  mut22 unquoted full 'RENDER_ARGS+=(--transcript-path "$TRANSCRIPT")' 'RENDER_ARGS+=(--transcript-path $TRANSCRIPT)'
else
  echo "SKIP [B22] transcript flags — jq/node absent"
fi

# [B23] THE SESSION'S cwd REACHES THE RENDERER FROM BOTH MODEL-FACING LEGS, ON EVERY CALL
# (cross-repo 45.1-15; D-02, D-51). The renderer (45.1-07) keys its mode on the flag's PRESENCE: no
# `--cwd` is the legacy list of every repository's due items; `--cwd` with any value, the empty
# string included, is the block scoped to the session's repository, and an unresolvable value fails
# closed to the count line plus `session repo unknown`. So a shim that sent the flag only when the
# payload had a cwd would hand a cwd-less payload every repository's items.
#   B23a  argv through a stub renderer: `--cwd` exactly once, last, carrying the payload's value byte
#         for byte (spaces, a quote, non-ASCII); `--cwd ''` for a payload with no cwd key.
#   B23b  end to end through the REAL cross-repo renderer (DHX_PROBE_XR_ROOT, B17's seam) over a
#         fixture store: a cwd inside the own repository lists only its claude/either items under
#         one count line; no cwd lists no item and says `session repo unknown`.
#   B23c  legacy control: the renderer called with NO flag lists every item, so B23b's filtering is
#         the flag's doing, not the fixture's.
#   B23m  standing mutants: a copy of each shim that omits the flag on an empty value must FAIL
#         B23a's no-cwd check; each mutation asserts its anchor matched exactly once.
if command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1; then
  printf '%s\n' "require('fs').writeFileSync(process.env.OUT23, JSON.stringify(process.argv.slice(2)));" > "$SB/render23.cjs"
  RS23=$(cd "$SB" && pwd -P)
  # The resolver walks `.git` markers in pure fs, so a directory marker is a primary checkout.
  OWN23="$RS23/b23 own"; OTHER23="$RS23/b23 other"; CWD23="$OWN23/it's a dïr ✓"
  mkdir -p "$RS23/home23/.claude" "$OWN23/.git" "$OTHER23/.git" "$CWD23"
  ST23="$RS23/schedule23.json"
  # b23payload <leg> <case>: `with` carries CWD23, `without` has no cwd key at all. The context leg
  # is a resume (startup and clear withhold the list), the prompt leg carries a prompt.
  b23payload() {
    local base='{session_id:"s23",prompt:"x"}'
    [ "$1" = context ] && base='{session_id:"s23",source:"resume"}'
    case "$2" in
      with)    jq -cn --arg c "$CWD23" "$base + {cwd:\$c}" ;;
      without) jq -cn "$base" ;;
      startup|clear) jq -cn --arg c "$CWD23" --arg s "$2" '{session_id:"s23",source:$s,cwd:$c}' ;;
    esac
  }
  # b23run <shim> <leg> <case> <renderer> <argv-out> <cache>: one shim run; stdout is the shim's.
  # The context leg's parent forwards the two digests; a 16-hex value of each stands in for it.
  b23run() {
    b23payload "$2" "$3" | env -u DHX_SCHEDULE_HOOK_ORIGIN HOME="$RS23/home23" OUT23="$5" \
      DHX_SCHEDULE_CACHE_DIR="$6" DHX_SCHEDULE_STORE="$ST23" DHX_SCHEDULE_RENDERER="$4" \
      DHX_SCHEDULE_EVENT_HASH=0123456789abcdef DHX_SCHEDULE_SESSION_KEY=fedcba9876543210 bash "$1" 2>/dev/null
  }
  # b23a <shim> <leg> <case> → stdout: why it failed; rc 0 when the argv holds.
  b23a() {
    local out="$RS23/b23a-$2-$3.out" want=""
    [ "$3" = with ] && want="$CWD23"
    rm -f "$out"
    b23run "$1" "$2" "$3" "$SB/render23.cjs" "$out" "$RS23/sc23a" >/dev/null
    node -e '
      const fs = require("fs"); const [out, want] = process.argv.slice(1); let a;
      try { a = JSON.parse(fs.readFileSync(out, "utf8")); } catch (_) { console.log("renderer-not-run"); process.exit(1); }
      const n = a.filter((x) => x === "--cwd").length;
      if (n !== 1 || a[a.length - 2] !== "--cwd" || a[a.length - 1] !== want) {
        console.log("--cwd x" + n + ", tail " + JSON.stringify(a.slice(-2))); process.exit(1); }' "$out" "$want"
  }
  # mutate23 <src> <dst> <from> <to>: a copy of a shim with ONE exact edit.
  mutate23() {
    node -e '
      const fs = require("fs"); const [src, dst, from, to] = process.argv.slice(1);
      const s = fs.readFileSync(src, "utf8"); const n = s.split(from).length - 1;
      if (n !== 1) { console.log("anchor matched " + n + " times"); process.exit(1); }
      fs.writeFileSync(dst, s.replace(from, to));' "$1" "$2" "$3" "$4"
  }
  # mut23 <shim> <leg> <from> <to>: the mutant must fail the no-cwd argv check.
  mut23() {
    local why dst="$SB/mut23-$2.sh"
    if ! why=$(mutate23 "$1" "$dst" "$3" "$4"); then
      check "[B23m:$2] a $2 shim that omits --cwd on an empty value fails the no-cwd check" fail "mutation not applied: $why"
    elif b23a "$dst" "$2" without >/dev/null; then
      check "[B23m:$2] a $2 shim that omits --cwd on an empty value fails the no-cwd check" fail "the broken shim PASSED — the check cannot fail"
    else
      check "[B23m:$2] a $2 shim that omits --cwd on an empty value fails the no-cwd check" ok
    fi
  }
  # b23text <leg> <shim stdout> → the model-facing text: the prompt leg's additionalContext, the
  # context leg's plain text as printed.
  b23text() { if [ "$1" = prompt ]; then printf '%s' "$2" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null; else printf '%s' "$2"; fi; }
  b23lists() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }

  XR23="${DHX_PROBE_XR_ROOT:-$HOME/repos/cross-repo}"
  R23="$XR23/scripts/schedule/dhx-schedule-render.cjs"; L23="$XR23/scripts/schedule/dhx-schedule-lib.cjs"
  B23E2E=0
  if [ -r "$R23" ] && [ -r "$L23" ]; then
    # Own/claude, own/either, own/human, other/claude — all long past due, so the real clock serves.
    if node - "$L23" "$ST23" "$OWN23" "$OTHER23" <<'N23EOF' 2>"$RS23/st23.err"; then B23E2E=1; fi
const fs = require('fs');
const [libPath, out, own, other] = process.argv.slice(2);
const lib = require(libPath);
const mk = (n, title, actor, repo) => {
  const id = `sch_B23${String(n).padStart(23, '0')}`;
  return { id, handle: `${lib.deriveHandleBase(title, repo)}-b23${n}`, title, status: 'open', due_on: '2026-01-01',
    due_at: null, timezone: 'America/Chicago', priority: 'normal', actor, tags: [], repo_root: repo, source: null,
    action: null, created_at: '2026-01-01T00:00:00.000Z', updated_at: '2026-01-01T00:00:00.000Z', closed: null };
};
const doc = { schema_version: lib.SCHEMA_VERSION, generation: 1, updated_at: '2026-01-01T00:00:00.000Z',
  config: { timezone: 'America/Chicago' }, items: [
    mk(1, 'B23 own claude item', 'claude', own), mk(2, 'B23 own either item', 'either', own),
    mk(3, 'B23 own human item', 'human', own), mk(4, 'B23 other claude item', 'claude', other)] };
lib.validateScheduleDoc(doc);
fs.writeFileSync(out, JSON.stringify(doc, null, 1) + '\n');
N23EOF
    [ "$B23E2E" = 1 ] || check "[B23b] fixture store builds and validates" fail "$(head -c 300 "$RS23/st23.err")"
  else
    echo "SKIP [B23b/B23c] end-to-end cells — cross-repo renderer absent at $XR23"
  fi
  # b23e2e <shim> <leg>: the scoped and the fail-closed render, through the real renderer.
  b23e2e() {
    local t
    t=$(b23text "$2" "$(b23run "$1" "$2" with "$R23" /dev/null "$RS23/sc23b-$2-with")")
    if b23lists "$t" 'B23 own claude item' && b23lists "$t" 'B23 own either item' \
       && ! b23lists "$t" 'B23 own human item' && ! b23lists "$t" 'B23 other claude item' \
       && [ "$(printf '%s\n' "$t" | /usr/bin/grep -c "left out of this session's list")" = 1 ] \
       && b23lists "$t" "2 scheduled items left out of this session's list (1 other repo, 1 human)"; then
      check "[B23b:$2:with] a cwd inside the own repo lists only its claude/either items under one count line" ok
    else
      check "[B23b:$2:with] a cwd inside the own repo lists only its claude/either items under one count line" fail "$(printf '%s' "$t" | head -c 300)"
    fi
    t=$(b23text "$2" "$(b23run "$1" "$2" without "$R23" /dev/null "$RS23/sc23b-$2-without")")
    if b23lists "$t" 'session repo unknown' && ! b23lists "$t" 'B23 own claude item' && ! b23lists "$t" 'B23 own either item' \
       && ! b23lists "$t" 'B23 own human item' && ! b23lists "$t" 'B23 other claude item' \
       && [ "$(printf '%s\n' "$t" | /usr/bin/grep -c "left out of this session's list")" = 1 ] \
       && b23lists "$t" "4 scheduled items left out of this session's list"; then
      check "[B23b:$2:without] a payload with no cwd fails closed: the count line, 'session repo unknown', no item line" ok
    else
      check "[B23b:$2:without] a payload with no cwd fails closed: the count line, 'session repo unknown', no item line" fail "$(printf '%s' "$t" | head -c 300)"
    fi
  }

  # Leg A — the prompt shim.
  for c23 in with without; do
    why23=$(b23a "$PROMPT_SHIM" prompt "$c23") && check "[B23a:prompt:$c23] the prompt shim passes --cwd once, last, byte for byte (case: $c23)" ok \
      || check "[B23a:prompt:$c23] the prompt shim passes --cwd once, last, byte for byte (case: $c23)" fail "$why23"
  done
  mut23 "$PROMPT_SHIM" prompt 'RENDER_ARGS+=(--cwd "${CWD:-}")' '[ -n "${CWD:-}" ] && RENDER_ARGS+=(--cwd "${CWD:-}")'
  if [ "$B23E2E" = 1 ]; then
    b23e2e "$PROMPT_SHIM" prompt
    t23=$(env -u DHX_SCHEDULE_HOOK_ORIGIN HOME="$RS23/home23" DHX_SCHEDULE_STORE="$ST23" DHX_SCHEDULE_CACHE_DIR="$RS23/sc23c" \
      node "$R23" prompt --session-id s23c --event-hash 0123456789abcdef 2>/dev/null </dev/null | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)
    if b23lists "$t23" 'B23 own claude item' && b23lists "$t23" 'B23 own either item' \
       && b23lists "$t23" 'B23 own human item' && b23lists "$t23" 'B23 other claude item'; then
      check "[B23c] legacy control: the renderer with no --cwd flag lists all four fixture items" ok
    else
      check "[B23c] legacy control: the renderer with no --cwd flag lists all four fixture items" fail "$(printf '%s' "$t23" | head -c 300)"
    fi
  fi
  # Leg B — the context shim, driven directly as session-start-schedule.sh's child would run it.
  for c23 in with without; do
    why23=$(b23a "$CTX_SHIM" context "$c23") && check "[B23a:context:$c23] the context shim passes --cwd once, last, byte for byte (case: $c23)" ok \
      || check "[B23a:context:$c23] the context shim passes --cwd once, last, byte for byte (case: $c23)" fail "$why23"
  done
  mut23 "$CTX_SHIM" context '--source "$SOURCE" --cwd "$CWD"' '--source "$SOURCE" ${CWD:+--cwd "$CWD"}'
  if [ "$B23E2E" = 1 ]; then
    b23e2e "$CTX_SHIM" context
    for s23 in startup clear; do
      t23=$(b23run "$CTX_SHIM" context "$s23" "$R23" /dev/null "$RS23/sc23b-context-$s23")
      [ -z "$t23" ] && check "[B23b:context:$s23] a $s23 payload carrying a cwd is still withheld (empty output)" ok \
        || check "[B23b:context:$s23] a $s23 payload carrying a cwd is still withheld (empty output)" fail "$(printf '%s' "$t23" | head -c 200)"
    done
  fi
else
  echo "SKIP [B23] cwd forwarding — jq/node absent"
fi

# [B25] THE HAND-RUN GATE (2026-11-11, docs/decisions.md row of that date). With neither cache
# variable set, both reference writers write into the LIVE root, and a hand run
# (`printf '<payload>' | bash <hook>`) used to land a record there: the prompt writer's partner is a
# separately registered hook a hand run never invokes, so health scored the session DEAD; the
# session-start writer scored DEAD wherever its renderer was absent. Each writer now writes on the
# live root only when CLAUDE_CODE_SESSION_ID is non-empty and digests to the stdin session key.
# Everything runs under fixture HOMEs with both cache variables unset — the exact hand-run shape —
# and the verdict is the cross-repo health verb's own, read through a preloaded clock shifted past
# its 120 s dispatch grace window so an unpaired record is scored instead of held PENDING.
# B25a/B25b are RED against the pre-fix writers (ec8f7104 copies via the *_OVERRIDE seams above):
# records land and health names the hand-run sessions DEAD. B25c/B25d are the controls: a real-fire
# environment still writes, and the same health read DOES see an unpaired prompt record as DEAD.
XR25="${DHX_PROBE_XR_ROOT:-$HOME/repos/cross-repo}"
R25="$XR25/scripts/schedule/dhx-schedule-render.cjs"; D25="$XR25/scripts/schedule/dhx-schedule-driver.cjs"
if command -v sha256sum >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v node >/dev/null 2>&1 \
   && [ -r "$R25" ] && [ -r "$D25" ]; then
  e25() { env -u DHX_HOOKS_CACHE_DIR -u DHX_SCHEDULE_CACHE_DIR -u QW_CELL -u CLAUDE_CODE_SESSION_ID \
    -u DHX_SCHEDULE_RENDERER DHX_REGISTRY_SKIP_PANE_BACKFILL=1 DHX_REGISTRY_SKIP_SYNC=1 "$@"; }
  k25() { printf '%s' "$1" | sha256sum | cut -c1-16; }
  up25() { printf '{"session_id":"%s","transcript_path":"","cwd":"/p","hook_event_name":"UserPromptSubmit","prompt":"hand run"}' "$1"; }
  ss25() { printf '{"session_id":"%s","cwd":"/p","hook_event_name":"SessionStart","source":"resume"}' "$1"; }
  home25() { mkdir -p "$1/.claude" "$1/.cache/dhx/schedule/health/prompt" "$1/.cache/dhx/schedule/health/session-start"; }
  printf '%s\n' "const s=Number(process.env.CLOCK25_SHIFT_MS)||0,n=Date.now;Date.now=()=>n()+s;" > "$SB/clock25.cjs"
  # health25 <home> <leg> -> that leg row's per-session lines, or ERR when the verb gave no row.
  health25() {
    e25 HOME="$1" CLOCK25_SHIFT_MS=300000 timeout "$_T60" node -r "$SB/clock25.cjs" "$D25" list --health --json 2>/dev/null \
      | jq -er --arg k "leg-$2" '[.rows[] | select(.key == $k)] | if length == 1 then .[0].lines | map(select(test("^  session "))) | join("\n") else error("no row") end' 2>/dev/null \
      || echo ERR
  }
  # --- the hand runs: a CC Bash tool (fresh stdin id, the agent's own id in the env) and a plain terminal (no env id)
  H25="$SB/home25"; home25 "$H25"
  up25 probe-b25-p-tool | e25 HOME="$H25" CLAUDE_CODE_SESSION_ID=probe-b25-agent bash "$REGISTRY_HOOK" >/dev/null 2>&1
  up25 probe-b25-p-term | e25 HOME="$H25" bash "$REGISTRY_HOOK" >/dev/null 2>&1
  ss25 probe-b25-s-tool | e25 HOME="$H25" CLAUDE_CODE_SESSION_ID=probe-b25-agent DHX_SCHEDULE_RENDERER="$SB/absent-renderer-25.cjs" \
    timeout "$_T60" bash "$SCHED_HOOK" >/dev/null 2>&1
  ss25 probe-b25-s-term | e25 HOME="$H25" DHX_SCHEDULE_RENDERER="$R25" timeout "$_T60" bash "$SCHED_HOOK" >/dev/null 2>&1
  REF25=$(find "$H25/.cache/dhx/hooks" -type f 2>/dev/null | wc -l | tr -d ' ')
  SCH25=$(find "$H25/.cache/dhx/schedule/health" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${REF25:-1}" -eq 0 ] && [ "${SCH25:-1}" -eq 0 ]; then
    check "[B25a] hand runs of both writers, neither cache variable set: no reference and no schedule record under HOME" ok
  else
    check "[B25a] hand runs of both writers write nothing into the unredirected roots" fail \
      "reference=${REF25:-?} schedule=${SCH25:-?} files='$(find "$H25/.cache/dhx" -type f -name '*.json' 2>/dev/null | sed "s|$H25/||" | head -3 | tr '\n' ' ')'"
  fi
  HP25=$(health25 "$H25" prompt); HS25=$(health25 "$H25" session-start)
  case "$HP25
$HS25" in *': DEAD '*|*': MISSING-REFERENCE '*) DEAD25=1 ;; *) DEAD25=0 ;; esac
  if [ "$HP25" != ERR ] && [ "$HS25" != ERR ] && [ "$DEAD25" -eq 0 ]; then
    check "[B25b] the health verb, past its grace window, scores no hand-run session DEAD or MISSING-REFERENCE on either leg" ok
  else
    check "[B25b] health scores no hand-run session DEAD" fail "prompt='$(printf '%s' "$HP25" | head -c 160)' session-start='$(printf '%s' "$HS25" | head -c 160)'"
  fi
  # --- the controls: a real fire (env id == stdin id) under the same unredirected fixture
  C25="$SB/home25c"; home25 "$C25"
  up25 probe-b25-p-fire | e25 HOME="$C25" CLAUDE_CODE_SESSION_ID=probe-b25-p-fire bash "$REGISTRY_HOOK" >/dev/null 2>&1
  ss25 probe-b25-s-fire | e25 HOME="$C25" CLAUDE_CODE_SESSION_ID=probe-b25-s-fire DHX_SCHEDULE_RENDERER="$R25" \
    timeout "$_T60" bash "$SCHED_HOOK" >/dev/null 2>&1
  KP25=$(k25 probe-b25-p-fire); KS25=$(k25 probe-b25-s-fire)
  CP25=$(find "$C25/.cache/dhx/hooks/prompt/$KP25" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  CS25=$(find "$C25/.cache/dhx/hooks/session-start/$KS25" -type f -name '*.json' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${CP25:-0}" -eq 1 ] && [ "${CS25:-0}" -eq 1 ]; then
    check "[B25c] control: a real-fire environment (env id == stdin id) still writes each writer's reference record" ok
  else
    check "[B25c] control: a real fire still writes its reference record" fail "prompt=${CP25:-?} session-start=${CS25:-?}"
  fi
  CHP25=$(health25 "$C25" prompt)
  case "$CHP25" in
    *"session $KP25: DEAD"*) check "[B25d] control: the same health read scores an unpaired real-fire prompt record DEAD (B25b is not vacuous)" ok ;;
    *) check "[B25d] control: health scores an unpaired prompt record DEAD" fail "prompt='$(printf '%s' "$CHP25" | head -c 200)'" ;;
  esac
else
  echo "SKIP [B25] hand-run gate — sha256sum/jq/node or the cross-repo renderer/driver absent on this host"
fi

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
