#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (every seam the hook reads is redirected into a mktemp tree: jobs root
#   DHX_BG_JOBS_ROOT, transcript dir DHX_DUP_LAUNCH_TX_DIR, marker dir DHX_DUP_LAUNCH_CACHE_DIR,
#   clock DHX_DUP_LAUNCH_NOW/DHX_BG_JOBS_NOW, and `cwd` in the stdin payload is a throwaway git
#   repo; the live helper under ~/repos/skills/scripts/dhx-history/ is executed READ-ONLY against
#   those fixtures; nothing under ~/.ccs, ~/.cache/dhx or the live repo is read or written)
#
# Exercises dhx/dhx-duplicate-launch.sh — the UserPromptSubmit advisory that fires ONE line when
# the typed prompt names a docs/prompts/…\.md handoff another session is already executing.
# Ruling: ~/repos/skills/docs/decisions/2026-09-19-duplicate-prompt-launch-surface-never-gate.md
# (§ Decision item 4). Backs docs/decisions.md 2026-09-19 "duplicate-launch advisory line" row.
#
# Sections (each behavioural cell carries a positive control — the same fixture, one field moved):
#   A. wiring        — file, # Patterns:, hooks.json registration (timeout 5), reads .prompt
#   B. guards        — no-path prompt is silent and fast (best-of-10 ≤ max(10 ms, 6 × best-of-10
#                      `bash -c :` interleaved in the same loop), measured); bad JSON,
#                      agent_id, kill switch, helper absent, helper exit 3, vet-shaped prompt
#   C. bg jobs       — dup fires naming lane/job + 91m; same-minute fan-out silent; stopped job,
#                      vet-intent job, self-by-sessionId, self-by-CLAUDE_JOB_DIR all silent;
#                      primary is the EARLIEST across lanes
#   D. interactive   — dup fires naming session <uuid8>; a path present ONLY in a hook-injected
#                      `attachment` row + an isMeta row is silent (the naive-grep refutation);
#                      vet command opener, self transcript, outside the mtime window all silent;
#                      a transcript that is also a bg job's is counted once, as the job; last
#                      activity is the newest TIMESTAMPED row, not "now"
#   E. channels      — systemMessage + additionalContext on one object; the model line carries
#                      absolute America/Chicago stamps and no relative age; trailer clause present
#                      on the OPERATOR line with a fixture commit carrying the session's
#                      Claude-Session trailer, absent without, and never on the model line
#   F. marker        — second turn naming the same path in the same session is silent; another
#                      session is not
#   G. both sources  — earliest start wins across job + interactive
#   H. deadline      — (2026-09-25) a helper slower than DHX_DUP_LAUNCH_BUDGET_MS cannot hold the
#                      hook past it; the run is INCOMPLETE and its marker expires: suppressed inside
#                      DHX_DUP_LAUNCH_RETRY_SECS without re-running the helper, re-checked after it,
#                      permanent once an evaluation completes; an absent helper is incomplete, never
#                      complete; a legacy empty marker stays permanent; the clock accepts a
#                      decimal-comma EPOCHREALTIME; a SIGKILL mid-lookup leaves the expiring form.
#                      Backs docs/decisions.md 2026-09-25 duplicate-launch deadline row.
#   I. clock-free    — (2026-09-26, HP-068) additionalContext is byte-identical when both clocks
#                      advance 60 s (bg-job and interactive fixtures) and when the helper's clock
#                      is skewed 90 s from the hook's (the case that separates a direct last-activity
#                      read from `NOW - helper_age`); moving the other session's last activity
#                      changes it (negative control); the date repeats only across a local day.
#                      RED against the 54c74bbb hook. Backs docs/decisions.md 2026-09-26 row.
#                      (2026-10-02) I2-/I3b move the last TIMESTAMPED row, not the mtime; I2m: an
#                      untimestamped metadata append + fresh mtime leaves the bytes identical.
#   J. last event    — (2026-10-02) liveness and last activity come from the newest row carrying a
#                      .timestamp, read from the file's end — never the mtime, which CC's
#                      untimestamped ai-title / agent-name / cost-state / last-prompt / bridge-session
#                      appends move hours after the last turn. J1 is the live 2026-10-02 false
#                      positive (last event 19 h old, mtime 1 min) → silent; J1+ its control (one
#                      fresh timestamped row) fires; J2 a mid-write trailing line and J2c a malformed
#                      mid-file row do not hide the last event; J2b the window applies to that
#                      event; J3 a primary JOB's last activity ignores the same appends; J4 the line
#                      still never blocks; J5 more than 64 trailing untimestamped rows fall through
#                      to the whole-file read; J6 idle metadata-touched files cannot crowd a live
#                      one out of the 12-transcript cap; J7 out-of-order rows → the last timestamped
#                      row in FILE order wins, not the max; J8/J8b a read cut short by its deadline
#                      marks the run incomplete instead of reporting the prefix's stamp.
#                      (2026-10-03) J9 a torn write — <half-event><NUL run><intact event> on one
#                      physical line — still yields the intact event (NUL runs squeezed before the
#                      parse); J9r the fixture control (the raw-line parse loses that row); J9b the
#                      same tear past the 120-min window still fires; J9c a squeeze stage exiting
#                      non-zero marks the run incomplete. RED against the 419066df hook: J9 J9b J9c.
#                      Mutants: NULs deleted (`tr -d`) → J9 J9b J9c; status check back to
#                      PIPESTATUS[0] only → J9c.
#                      RED against the 9f2ed629 hook (mtime reader), 16 cells: D1 I2m I3b J1 J1+
#                      J2 J2c J2b J3 J3b J5 J6 J7 J8+ J8 J8b; J4 green on both.
#                      Mutants 2026-10-02: window check deleted → J1 J2b J6; strict `jq -r` → J2c;
#                      whole-file fallback deleted → J5 J8+ J8 J8b; primary-job re-read deleted →
#                      I3b J3 J3b J8+ J8; prefilter back to `head -12` → J6; a max (`sort`) reader
#                      → J7; reader status check deleted → J8 J8b (the 94671604 hook, which checked
#                      it only after accepting a stamp, reds the same two). Survivor:
#                      whole-file-only (no 64-line tail pass) — equivalent output, cost only.
#                      Backs docs/decisions.md 2026-10-02 duplicate-launch last-event row.
#   K. subagents     — (2026-10-16) a session's activity includes <uuid>/subagents/agent-*.jsonl, through the
#                      REAL skills last-active.sh: K1 a parent quiet 3h20m (past the window, so the old
#                      main-mtime discovery never listed it) whose subagent wrote 2 min ago fires with the
#                      subagent's time on both channels, K1+ its control without the subagent is silent; K2 a
#                      parent inside the window, K3 the job path; K4 one session with 60 fresh subagent files
#                      takes ONE of the 48 slots (collapsed to its parent before the cap).
#   L. reader codes  — (2026-10-16) a stub reader (DHX_DUP_LAUNCH_ACTIVE) produces each result exactly while
#                      the REAL files say live+exact: exact (L1, control) → full line + done; none (L2) → silent
#                      done; unknown (L3), partial-old (L5), a stall past the deadline that first records its call
#                      (L6), a duplicated or missing result line (L9, L9b) → silent + INCOMPLETE; partial-recent
#                      (L4), an unknown earlier session beside an exact later one (L7) and an unknown primary-job
#                      read (L8) → the OPERATOR line only, no model line, INCOMPLETE; a primary job with no
#                      stamped row (L8b) → its .updatedAt, full line. L10-L12 plant a failed signal read, a failed
#                      listing and a failed start read on the real reader → each INCOMPLETE.
#                      Backs docs/decisions.md 2026-10-16 duplicate-launch subagent-activity row.
#   M. signal call   — (2026-10-17) a stand-in signal reader (no jobs, one interactive candidate): M1 the call
#                      passes the candidate's file, --max-chars 200 and --signal-only; M2 one SIGNAL line naming
#                      the handoff → both channels + done (the stand-in names it only when the flag is passed);
#                      M3 only the FIRST SIGNAL line counts (handoff on TITLE and a later SIGNAL → silent, done);
#                      M4 a non-matching SIGNAL → silent, done (control); M5/M5b exit 0 with no output / an empty
#                      value → INCOMPLETE. M6/M7 the REAL reader on the two row shapes its default read aborts on
#                      (a non-object line after the prompt; a custom-title row with a non-object message) → full
#                      answer. Backs docs/decisions.md 2026-10-17 duplicate-launch --signal-only row.
#
# NEGATIVE CONTROLS RUN 2026-09-19 (mutant copies of the hook via DHX_PROBE_HOOK; section A reads
# the real file so it stays green under every mutant; each mutant reds exactly the cells named):
#   gap rule inverted (`-ge` → `-lt`)         15 red: B0 C1 C2 C7 D1 D2+ D6 E1 E3 E5 F0 F2 F3 G1 G2
#                                             (C2 is the fan-out control FIRING — the tooth)
#   vet exclusion on the signal deleted        2 red: C4 D3
#   SEEN_TX dedupe deleted                     2 red: D6 D6b — only after D6's fixture put the
#                                             transcript's first row BEFORE the job's createdAt;
#                                             with equal starts the job won on a sort tiebreak
#                                             and the cell was hollow (README § two layers)
# The attachment-row filter is the helper's own; D2+ is D2's positive control (same pre-rows,
# path moved into the prose opener → fires), which is what makes D2's silence an assertion.
# NEGATIVE CONTROLS RUN 2026-10-16 (sections K, L): the 51338046 hook (HEAD before this change) reds 19 —
#   K1 K1b K2 K3, L2-L12 and L8b (it ignores the stub and reads the files itself); K1+ K4 L1 L1b L8c stay
#   green. A mutant that keys a subagent hit on its own path instead of its parent (no collapse) reds K1 K1b
#   K4. (One old-hook run also red B5 at rc 141 — the kill switch exits before reading stdin, so the
#   fixture's printf can take SIGPIPE under load; B5 is unchanged and green on every new-hook run.)
#   Re-run with L8d (the job path's exhausted budget, added at the brief's close): 90 passed, 19 failed —
#   K1 K1b K2 K3 L2 L3 L4 L5 L6 L7 L7b L8 L8b L8d L9 L9b L10 L11 L12; L8d reds because that hook never
#   routes the primary job's read through the reader, so no deadline can cut it.
#   `oponly` also refuses a definitive activity time (close review 2026-10-16): the b858aeb2 hook, which
#   printed `active 2m ago` beside "check incomplete" when the primary's own read was exact, reds L7 L11.
#   L13-L16 (close review round 2: discovery's collapse/rank, the start read and a job's state.json read
#   are budgeted, and a failed collapse or state read is incomplete): the 9ac1064b hook reds all four —
#   L13 held 3,050 ms, L15 3,126 ms, L14 and L16 settled the permanent marker; L14+ L15+ L16+ stay green.
# NEGATIVE CONTROLS RUN 2026-10-17 (section M; 124 checks): the 1c5163fe hook (default read) reds 6 — M1 M2 M5
#   M5b M6 M7; flag deleted → M1 M2 M6 M7; whole output matched instead of the first SIGNAL line → D3 M3 M5b;
#   `head -1` → `tail -1` → M3; COMPLETE=0 after every read → 29 (M2 M3 M4 M6 M7 among them); empty-signal guard
#   deleted → M5 M5b. If skills hardens its default read to skip those rows, M6/M7 stay green but stop
#   separating a deleted flag; M1 still does.
#
# Run: bash tests/probes/probe-duplicate-launch.sh

set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${DHX_PROBE_HOOK:-$REPO_ROOT/dhx/dhx-duplicate-launch.sh}"
HOOKS_JSON="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/hooks.json"
HELPER="$HOME/repos/skills/scripts/dhx-history/enumerate-bg-jobs.sh"

PASS=0; FAIL=0
ok(){ echo "OK   $1"; PASS=$((PASS+1)); }
bad(){ echo "FAIL $1${2:+ ($2)}"; FAIL=$((FAIL+1)); }
chk(){ if [ "$2" = ok ]; then ok "$1"; else bad "$1" "${3:-}"; fi; }

command -v jq >/dev/null 2>&1 || { echo "PROBE ERROR: jq missing"; exit 2; }
[ -f "$HELPER" ] || { echo "PROBE ERROR: helper missing at $HELPER (skills repo not checked out)"; exit 2; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
NOW=$(date +%s)
JOBS="$TMP/jobs"; TXD="$TMP/tx"; CACHE="$TMP/cache"; CWD="$TMP/repo"
mkdir -p "$JOBS" "$TXD" "$CACHE" "$CWD"
KEY="docs/prompts/2026-09-19-fixture-handoff-prompt.md"
KEY2="docs/prompts/2026-09-19-other-handoff-prompt.md"
SELF="11111111-1111-4111-8111-111111111111"
SELF_TX="$TXD/$SELF.jsonl"
SURL="claude.ai/code/session_01FIXTUREAAAABBBBCCCCDDDD"

iso(){ date -u -d "@$1" +%Y-%m-%dT%H:%M:%S.000Z; }

# --- fixture builders ----------------------------------------------------------------------
# mk_job <lane> <id> <created_epoch> <intent> [sessionId] [state] [linkScanPath]
mk_job(){
  local d="$JOBS/$1/jobs/$2"; mkdir -p "$d"
  jq -n --arg st "${6:-working}" --arg c "$(iso "$3")" --arg u "$(iso "$NOW")" --arg i "$4" \
        --arg sid "${5:-$2-0000-4000-8000-000000000000}" --arg l "${7:-}" \
        '{state:$st, tempo:"active", intent:$i, createdAt:$c, updatedAt:$u, sessionId:$sid,
          cwd:"/fixture", name:"fx"} + (if $l != "" then {linkScanPath:$l} else {} end)' > "$d/state.json"
}
# mk_tx <path> <first_epoch> <opener_content> [pre_rows_file]  — a transcript whose first
# timestamped row is a user prose turn; optional pre-rows (attachment / isMeta) inserted before it.
mk_tx(){
  local p="$1" t="$2" c="$3" pre="${4:-}"
  { printf '%s\n' '{"type":"last-prompt","sessionId":"x"}' '{"type":"mode","sessionId":"x"}'
    [ -n "$pre" ] && cat "$pre"
    jq -nc --arg ts "$(iso "$t")" --arg c "$c" '{type:"user",timestamp:$ts,isMeta:null,message:{role:"user",content:$c}}'
    jq -nc --arg ts "$(iso "$((t+5))")" '{type:"assistant",timestamp:$ts,message:{role:"assistant",content:[{type:"text",text:"ok"}]}}'
  } > "$p"
}
# mk_tx_cmd <path> <first_epoch> <cmd> <args>  — opener is a slash-command row (no prose turn)
mk_tx_cmd(){
  local c; c=$(printf '<command-message>%s</command-message>\n<command-name>%s</command-name>\n<command-args>%s</command-args>' "${3#/}" "$3" "$4")
  mk_tx "$1" "$2" "$c"
}
reset_fixtures(){ rm -rf "$JOBS" "$TXD" "$CACHE"; mkdir -p "$JOBS" "$TXD" "$CACHE"; }
# add_row <path> <epoch>  — append one TIMESTAMPED assistant row (a real event)
add_row(){ jq -nc --arg ts "$(iso "$2")" '{type:"assistant",timestamp:$ts,message:{role:"assistant",content:[{type:"text",text:"later"}]}}' >> "$1"; }
# add_meta <path>  — append CC's untimestamped metadata rows, the shapes observed trailing a real
# transcript 14 h after its last turn (2026-10-02): none carries .timestamp, every one moves the mtime.
add_meta(){ printf '%s\n' '{"type":"cost-state","sessionId":"x","startTime":1790000000000,"totalCostUSD":1.5}' \
  '{"type":"ai-title","aiTitle":"fixture","sessionId":"x"}' '{"type":"agent-name","agentName":"fx","sessionId":"x"}' \
  '{"type":"bridge-session","bridgeSessionId":"b","lastSequenceNum":3,"sessionId":"x"}' \
  '{"type":"last-prompt","sessionId":"x"}' >> "$1"; }

# fire <prompt> [session_id] [extra jq object]  → stdout of the hook; sets RC
# FIRE_ENV is word-split on purpose (it carries several VAR=val words); a PATH value must not
# ride it — a PATH entry with a space (WSL: /mnt/c/Program Files/...) splits into a command
# word and `env` exits 127. FIRE_PATH=<dir> prepends <dir> to PATH as ONE word instead.
# The budget is pinned at 30 s: the logic cells test logic, not speed, and on the hook's 4 s default
# a loaded pre-commit tier cut J5's lookup once (rc=0, empty stdout — the designed fail-open). The
# deadline cells (H1, L6, L13, J8, J8b) pin their own budget in FIRE_ENV, later on the env line, so
# theirs wins; the per-stage slices (L8d, L15) are capped at 1-2 s by the hook whatever the budget.
fire(){
  local sid="${2:-$SELF}" extra="${3:-{\}}"
  local payload; payload=$(jq -nc --arg p "$1" --arg s "$sid" --arg t "$TXD/$sid.jsonl" --arg c "$CWD" --argjson x "$extra" \
    '{prompt:$p, session_id:$s, transcript_path:$t, cwd:$c} + $x')
  OUT=$(printf '%s' "$payload" | env -u CLAUDE_JOB_DIR DHX_BG_JOBS_ROOT="$JOBS" DHX_BG_JOBS_NOW="$NOW" \
        DHX_DUP_LAUNCH_NOW="$NOW" DHX_DUP_LAUNCH_TX_DIR="$TXD" DHX_DUP_LAUNCH_CACHE_DIR="$CACHE" \
        DHX_DUP_LAUNCH_BUDGET_MS=30000 \
        ${FIRE_PATH:+"PATH=$FIRE_PATH:$PATH"} ${FIRE_ENV:-} bash "$HOOK" 2>/dev/null); RC=$?
}
msg(){ printf '%s' "$OUT" | jq -r '.systemMessage // ""' 2>/dev/null; }
ctx(){ printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null; }
# The hook's model-line stamp form, rendered here independently of the hook.
stamp(){ TZ=America/Chicago date -d "@$1" "+$2"; }
# silent <label>: rc 0 and empty stdout
silent(){ if [ "$RC" -eq 0 ] && [ -z "$OUT" ]; then ok "$1"; else bad "$1" "rc=$RC out=${OUT:0:80}"; fi; }
# fires <label> <substring...>: rc 0, systemMessage contains every substring
fires(){ local l="$1"; shift; local m; m=$(msg)
  if [ "$RC" -ne 0 ] || [ -z "$m" ]; then bad "$l" "rc=$RC out=${OUT:0:80}"; return; fi
  for s in "$@"; do case "$m" in *"$s"*) ;; *) bad "$l" "missing '$s' in: $m"; return ;; esac; done; ok "$l"; }

echo "=== A. Wiring ==="
[ -f "$REPO_ROOT/dhx/dhx-duplicate-launch.sh" ] && ok "A1 dhx/dhx-duplicate-launch.sh present" || bad "A1 hook present"
grep -q '^# Patterns:' "$REPO_ROOT/dhx/dhx-duplicate-launch.sh" && ok "A2 # Patterns: header" || bad "A2 # Patterns: header"
jq -e '[.hooks.UserPromptSubmit[].hooks[] | select(.command | test("dhx-duplicate-launch\\.sh")) | .timeout] == [5]' "$HOOKS_JSON" >/dev/null 2>&1 \
  && ok "A3 hooks.json registers it under UserPromptSubmit with timeout 5" || bad "A3 hooks.json registration (timeout 5)"
grep -qE "jq -r '\.prompt // \"\"'" "$REPO_ROOT/dhx/dhx-duplicate-launch.sh" && ok "A4 reads .prompt (HP-008), not .user_prompt" || bad "A4 reads .prompt"

echo "=== B. Guards ==="
reset_fixtures
fire "please summarise the last commit"; silent "B1 [pre-state: guard] prompt without a docs/prompts path is silent"
# B2 backs the 2026-09-19 ruling (§ Decision item 4) that the no-match path stays about one bash
# start. A fixed 10 ms bound FAILed at 32/64/128 busy loops on a 32-core box (best 15 112 /
# 12 031 / 13 248 us) with nothing wrong in the hook, so the bound scales with `bash -c :`
# best-of-10 measured interleaved in the same loop: hook ≤ max(10 000, 6 × calib) us. Calibration
# (docs/prompts/done/2026-10-10-probe-speed-check-under-load-operator-relay.md, census
# reports/2026-10-10-probe-tier-load-census/): hook/bash ratio 1.7–1.8× idle, 2.8–5.0× at 128
# loops, so K = 6 clears load and the 10 ms floor governs at idle (6 × ~1.4 ms). Same move as
# probe-plugin-registry-heal.sh § "8. happy path", which measured that hook against `bash -c :`.
best=999999; calib=999999
for i in 1 2 3 4 5 6 7 8 9 10; do
  s=$(date +%s%N); printf '%s' '{"prompt":"hello","session_id":"x"}' | bash "$HOOK" >/dev/null 2>&1; e=$(date +%s%N)
  d=$(( (e-s)/1000 )); [ "$d" -lt "$best" ] && best=$d
  s=$(date +%s%N); bash -c : >/dev/null 2>&1; e=$(date +%s%N)
  d=$(( (e-s)/1000 )); [ "$d" -lt "$calib" ] && calib=$d
done
bound=$(( 6 * calib )); [ "$bound" -lt 10000 ] && bound=10000
[ "$best" -le "$bound" ] && ok "B2 no-path exit best-of-10 = ${best}us, bash -c : best-of-10 = ${calib}us, bound max(10000, 6x) = ${bound}us" \
  || bad "B2 no-path exit too slow" "best-of-10 ${best}us > bound ${bound}us (bash -c : best-of-10 ${calib}us)"
OUT=$(printf '%s' '{not json' | bash "$HOOK" 2>/dev/null); RC=$?; silent "B3 unparseable stdin is silent, exit 0"
OUT=$(printf '%s' 'docs/prompts/x.md {not json' | bash "$HOOK" 2>/dev/null); RC=$?; silent "B3b unparseable stdin that passes the prefix gate is silent, exit 0"
# a live duplicate fixture, used by the remaining guard cells as their positive control
mk_job a j1 "$((NOW-5460))" "run $KEY"
fire "run $KEY"; fires "B0 [pre-state: control] the guard fixture DOES fire without a guard" "job a/j1"
rm -rf "$CACHE"/*
fire "run $KEY" "$SELF" '{"agent_id":"agent-xyz"}'; silent "B4 agent_id payload is silent"
rm -rf "$CACHE"/*
# B4b — an EMPTY middle field keeps the later ones in place (docs/decisions.md 2026-09-25 row).
# `@tsv` + `IFS=$'\t' read` collapsed the empty transcript_path (TAB is IFS whitespace): cwd
# landed in TRANSCRIPT, agent_id in CWD, AGENT_ID read empty, and the subagent got the warning.
# RED against the c76e949b copy (DHX_PROBE_HOOK); B0 above is its positive control.
fire "run $KEY" "$SELF" '{"agent_id":"agent-xyz","transcript_path":""}'; silent "B4b agent_id payload with an EMPTY transcript_path is still silent"
rm -rf "$CACHE"/*
FIRE_ENV="DHX_SKIP_DUPLICATE_LAUNCH=1" fire "run $KEY"; silent "B5 kill switch DHX_SKIP_DUPLICATE_LAUNCH=1 is silent"; FIRE_ENV=""
rm -rf "$CACHE"/*
FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$TMP/nonexistent/enumerate-bg-jobs.sh" fire "run $KEY"; silent "B6 [pre-state: guard] helper absent → exit 0, no output"; FIRE_ENV=""
rm -rf "$CACHE"/*
mkdir -p "$TMP/nojobs"; FIRE_ENV="DHX_BG_JOBS_ROOT=$TMP/nojobs" fire "run $KEY"; silent "B7 [pre-state: guard] helper exit 3 (no jobs dir) → exit 0, no output"; FIRE_ENV=""
rm -rf "$CACHE"/*
fire "/dhx:vet $KEY"; silent "B8 [pre-state: control] a /dhx:vet-shaped typed prompt is a reader → silent"

echo "=== C. Background jobs ==="
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
fire "run $KEY"; fires "C1 [pre-state: control] dup 91 min apart → line names the earlier job" "$KEY is already running" "job a/j1" "started 91m ago" "active now"
# The fixture job has no transcript, so last activity is its .updatedAt (= NOW); both stamps carry
# their date (stamp convergence, 2026-09-26).
_s=$((NOW-5460)); _l="$(stamp "$NOW" '%F %H:%M %Z')"
case "$(ctx)" in "⚠ $KEY is already running: job a/j1 started $(stamp "$_s" '%F %H:%M %Z'), last active $_l — "*) ok "C1b the model line stamps start (createdAt) and last activity (updatedAt) absolutely" ;;
  *) bad "C1b model-line stamps" "$(ctx)" ;; esac
reset_fixtures; mk_job a j1 "$((NOW-20))" "run $KEY"
fire "run $KEY"; silent "C2 [pre-state: control] same fixture, primary created 20s ago → fan-out, no line"
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY" "" stopped
fire "run $KEY"; silent "C3 a stopped job on the path is not a running duplicate"
reset_fixtures; mk_job a j1 "$((NOW-5460))" "/dhx:vet $KEY"
fire "run $KEY"; silent "C4 [pre-state: control] a job whose opener is /dhx:vet <path> is a reader → silent"
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY" "$SELF"
fire "run $KEY"; silent "C5 a job whose state.json sessionId is this session is self → silent"
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
FIRE_ENV="CLAUDE_JOB_DIR=$JOBS/a/jobs/j1" fire "run $KEY"; silent "C6 a job whose dir is \$CLAUDE_JOB_DIR is self → silent"; FIRE_ENV=""
reset_fixtures; mk_job a j1 "$((NOW-1800))" "run $KEY"; mk_job b j2 "$((NOW-7200))" "run ./$KEY"
fire "run $KEY"; fires "C7 primary is the EARLIEST start across lanes (b/j2 at 2h beats a/j1 at 30m)" "job b/j2" "started 2h00m ago"
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY2"
fire "run $KEY"; silent "C8 a job on a DIFFERENT handoff is not a duplicate"

echo "=== D. Interactive transcripts ==="
reset_fixtures; O="22222222-2222-4222-8222-222222222222"; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"
# mk_tx's last timestamped row is first+5 s, so last activity reads 90m — not "now", whatever the mtime.
fire "run $KEY"; fires "D1 [pre-state: control] an interactive session on the path 91 min ago → line names session <uuid8>" "session 22222222" "started 91m ago" "active 90m ago"
reset_fixtures
PRE="$TMP/pre.jsonl"
{ jq -nc --arg c "SessionStart:startup hook success: Scheduled work is due (1): source: /home/x/$KEY" \
     '{type:"attachment",attachment:{type:"hook_system_message",content:$c}}'
  jq -nc --arg ts "$(iso "$((NOW-5460))")" --arg c "context: source: /home/x/$KEY" \
     '{type:"user",timestamp:$ts,isMeta:true,message:{role:"user",content:[{type:"text",text:$c}]}}'; } > "$PRE"
mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY2" "$PRE"
fire "run $KEY"; silent "D2 [pre-state: control] path present ONLY in a hook-injected attachment row + isMeta row → silent (naive grep would tag it)"
rm -rf "$CACHE"/*; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY" "$PRE"
fire "run $KEY"; fires "D2+ positive control: the SAME pre-rows with the path in the prose opener → fires" "session 22222222"
reset_fixtures; mk_tx_cmd "$TXD/$O.jsonl" "$((NOW-5460))" "/dhx:vet" "$KEY"
fire "run $KEY"; silent "D3 [pre-state: control] a /dhx:vet <path> command opener in the other session → silent"
reset_fixtures; mk_tx "$SELF_TX" "$((NOW-5460))" "run $KEY"
fire "run $KEY"; silent "D4 this session's own transcript is never a candidate"
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; touch -d '3 hours ago' "$TXD/$O.jsonl"
fire "run $KEY"; silent "D5 a transcript outside the 120-min mtime window is not 'still active' → silent"
# The transcript's first row PREDATES the job's createdAt (a job resumed onto an existing
# transcript): without the dedupe the interactive candidate would be the earliest start and win
# the label — so this cell reds when the SEEN_TX dedupe is deleted, not on a sort tiebreak.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5500))" "run $KEY"; mk_job a j1 "$((NOW-5460))" "run $KEY" "" working "$TXD/$O.jsonl"
fire "run $KEY"; fires "D6 a transcript that is a bg job's linkScanPath is counted ONCE, as the job" "job a/j1"
if [ "$RC" -eq 0 ]; then case "$(msg)" in *"session 22222222"*) bad "D6b …and not also as an interactive session" ;; *) ok "D6b …and not also as an interactive session" ;; esac; fi

echo "=== E. Channels + trailer clause ==="
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"
fire "run $KEY"
printf '%s' "$OUT" | jq -e '.systemMessage and .hookSpecificOutput.hookEventName == "UserPromptSubmit" and .hookSpecificOutput.additionalContext' >/dev/null 2>&1 \
  && ok "E1 one JSON object carrying BOTH systemMessage (operator) and additionalContext (model)" || bad "E1 both channels" "${OUT:0:120}"
m=$(msg); c=$(ctx)
# E2 (2026-09-26): the channels split — relative ages for the operator, absolute stamps for the model.
S0=$(stamp "$((NOW-5460))" '%Y-%m-%d %H:%M %Z')
case "$c" in "⚠ $KEY is already running: session 22222222 started $S0, last active "*". Surface this to the operator before starting; do not duplicate or re-merge that session's work.")
  ok "E2 additionalContext names the same session with an absolute America/Chicago start stamp" ;; *) bad "E2 model-line shape" "$c" ;; esac
case "$c" in *" ago"*|*"active now"*) bad "E2b the model line carries no relative age" "$c" ;; *) ok "E2b the model line carries no relative age" ;; esac
case "$m" in "⚠ $KEY is already running:"*) ok "E3 operator line opens '⚠ <path> is already running:'" ;; *) bad "E3 line shape" "$m" ;; esac
case "$m" in *"last commit"*) bad "E4 no trailer clause when the transcript carries no session URL" "$m" ;; *) ok "E4 no trailer clause when the transcript carries no session URL" ;; esac
# fixture repo with a commit carrying that session's Claude-Session trailer, and the URL in the transcript head
( cd "$CWD" && git init -q . && git -c user.email=p@x -c user.name=p commit -q --allow-empty -m "$(printf 'fx: other session commit\n\nClaude-Session: https://%s' "$SURL")" ) 2>/dev/null
H=$(git -C "$CWD" log -1 --format=%h)
rm -rf "$CACHE"/*
{ jq -nc --arg ts "$(iso "$((NOW-5460))")" --arg c "attribution: Claude-Session: https://$SURL" \
     '{type:"user",timestamp:$ts,isMeta:true,message:{role:"user",content:[{type:"text",text:$c}]}}'; } > "$PRE"
mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY" "$PRE"
fire "run $KEY"; fires "E5 [pre-state: control] trailer clause names the last commit carrying that session's Claude-Session trailer" "(last commit $H by that session)"
# The clause's lookup is budget-bounded, so its presence is invocation-timed: operator line only (HP-068).
case "$(ctx)" in "") bad "E5b the commit clause stays off the model line" "no additionalContext" ;;
  *"last commit"*) bad "E5b the commit clause stays off the model line" "$(ctx)" ;; *) ok "E5b the commit clause stays off the model line" ;; esac

# E9 (2026-10-22): the start-stamp read under an INHERITED SIGPIPE ignore. git runs every hook with
# SIGPIPE ignored and a shell cannot restore it, so an early-closed `head`/`tr` exits 1 on EPIPE, not
# 141 — a status the read's whitelist calls unknown. The rows after the first stamp outlast the pipe
# buffers, so jq's first() really closes on producers still writing. Red before the producers ran
# under `env --default-signal=PIPE` (status "1 1 0" → the candidate dropped as unknown).
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"
for _i in $(seq 1 60); do jq -nc --arg ts "$(iso "$((NOW-5000))")" --arg t "$(printf 'x%.0s' $(seq 1 4000))" \
  '{type:"assistant",timestamp:$ts,message:{role:"assistant",content:[{type:"text",text:$t}]}}' >> "$TXD/$O.jsonl"; done
[ "$(head -n 80 "$TXD/$O.jsonl" | wc -c)" -gt 131072 ] || bad "E9 [pre-state] fixture head under 128 KiB — cannot outlast the pipe buffers"
trap '' PIPE; fire "run $KEY"; trap - PIPE
c=$(ctx)
case "$c" in "⚠ $KEY is already running: session 22222222 started $S0, last active "*)
  ok "E9 the start stamp is read under an inherited SIGPIPE ignore (git-hook parent)" ;; *) bad "E9 start stamp under ignored SIGPIPE" "rc=$RC ctx=${c:0:120}" ;; esac

echo "=== F. Once per (session, path) ==="
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"; mk_job a j3 "$((NOW-5460))" "run $KEY2"
fire "run $KEY"; fires "F0 first turn naming the path fires" "job a/j1"
fire "git mv $KEY docs/prompts/done/"; silent "F1 a later turn in the SAME session naming the same path is silent (marker)"
fire "run $KEY2"; fires "F2 …but a different path in the same session evaluates on its own" "job a/j3"
fire "run $KEY" "33333333-3333-4333-8333-333333333333"; fires "F3 …and another session naming the first path still gets its line" "job a/j1"

echo "=== G. Both sources ==="
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; mk_job a j1 "$((NOW-1800))" "run $KEY"
fire "run $KEY"; fires "G1 interactive at 91m beats job at 30m → the earliest start is named" "session 22222222" "started 91m ago"
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-1800))" "run $KEY"; mk_job a j1 "$((NOW-5460))" "run $KEY"
fire "run $KEY"; fires "G2 …and the other way round" "job a/j1" "started 91m ago"

echo "=== H. One deadline, expiring marker for incomplete runs ==="
# Stub helper: records that it ran, sleeps DHX_PROBE_HELPER_SLEEP, then execs the REAL helper
# (which resolves its own siblings). extract-recent-signal.sh is linked beside it because the hook
# resolves the signal extractor next to whatever helper it is handed.
SLOW="$TMP/slowhelper"; mkdir -p "$SLOW"
ln -s "$(dirname "$HELPER")/extract-recent-signal.sh" "$SLOW/extract-recent-signal.sh"
# The session reader resolves beside the helper too (2026-10-16); absent, every run is incomplete.
ln -s "$(dirname "$HELPER")/last-active.sh" "$SLOW/last-active.sh"
cat > "$SLOW/enumerate-bg-jobs.sh" <<STUB
#!/usr/bin/env bash
: > "\${DHX_PROBE_HELPER_CALLED:-/dev/null}"
sleep "\${DHX_PROBE_HELPER_SLEEP:-0}"
exec bash "$HELPER" "\$@"
STUB
CALLED="$TMP/helper-called"
mark(){ head -c 40 "$CACHE/$SELF".* 2>/dev/null; }
# H1/L13/L15 wall-clock bounds scale with load (the hook's 1500 ms budget stays fixed). The stub stall
# scales with them, so each bound stays below the stall it must beat (f=1: 2300/2500 ms vs 3 s).
_S3=$(probe_scaled 3); _B2300=$(probe_scaled 2300); _B2500=$(probe_scaled 2500)

reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
T0=$(date +%s%N)
FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$SLOW/enumerate-bg-jobs.sh DHX_PROBE_HELPER_SLEEP=$_S3 DHX_DUP_LAUNCH_BUDGET_MS=1500" fire "run $KEY"; FIRE_ENV=""
EL=$(( ($(date +%s%N) - T0) / 1000000 ))
if [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$EL" -lt "$_B2300" ]; then ok "H1 a helper slower than the 1500ms budget cannot hold the hook past it (${EL}ms < ${_B2300}ms, silent)"
else bad "H1 a helper slower than the 1500ms budget cannot hold the hook past it" "rc=$RC el=${EL}ms (bound ${_B2300}ms) out=${OUT:0:60}"; fi
case "$(mark)" in "incomplete $NOW"*) ok "H1b …and the run is marked INCOMPLETE with its epoch" ;; *) bad "H1b incomplete marker" "marker='$(mark)'" ;; esac
rm -f "$CALLED"
FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$SLOW/enumerate-bg-jobs.sh DHX_PROBE_HELPER_CALLED=$CALLED" fire "run $KEY"; FIRE_ENV=""
if [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ ! -e "$CALLED" ]; then ok "H2 inside the retry window the next turn is silent WITHOUT re-running the helper"
else bad "H2 retry window suppresses" "rc=$RC called=$([ -e "$CALLED" ] && echo yes || echo no) out=${OUT:0:60}"; fi
FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$SLOW/enumerate-bg-jobs.sh DHX_DUP_LAUNCH_NOW=$((NOW+601))" fire "run $KEY"; FIRE_ENV=""
fires "H3 after the 600s window the same session re-checks and the line fires" "job a/j1"
case "$(mark)" in done*) ok "H3b …and a completed evaluation makes the marker permanent" ;; *) bad "H3b done marker" "marker='$(mark)'" ;; esac
FIRE_ENV="DHX_DUP_LAUNCH_NOW=$((NOW+5000))" fire "run $KEY"; FIRE_ENV=""
silent "H4 a permanent marker suppresses however late the next turn"

reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$SLOW/enumerate-bg-jobs.sh" fire "run $KEY"; FIRE_ENV=""
fires "H1+ [pre-state: control] the same fixture with a fast helper fires inside the default budget" "job a/j1"

reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$TMP/nonexistent/enumerate-bg-jobs.sh" fire "run $KEY"; FIRE_ENV=""
case "$RC:$OUT:$(mark)" in "0::incomplete "*) ok "H5 an ABSENT helper is an incomplete evaluation, never a complete one" ;;
  *) bad "H5 absent helper → incomplete" "rc=$RC marker='$(mark)'" ;; esac

reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
KH=$(printf '%s' "$KEY" | md5sum | cut -c1-12); : > "$CACHE/$SELF.$KH"
fire "run $KEY"; silent "H6 a legacy EMPTY marker (pre-2026-09-25 format) stays permanent"

NOWUS=$(sed -n '/^_now_us()/,/fi; }$/p' "$HOOK")
if [ -n "$NOWUS" ]; then
  GOT=$(bash -c "$NOWUS"'
    unset EPOCHREALTIME; EPOCHREALTIME="1790381513,755080"; a=$(_now_us)
    EPOCHREALTIME="1790381513.7"; b=$(_now_us); echo "$a $b"')
  [ "$GOT" = "1790381513755080 1790381513700000" ] && ok "H7 the clock parses a decimal-comma and a short-fraction EPOCHREALTIME" \
    || bad "H7 clock parse" "got '$GOT'"
else bad "H7 clock parse" "_now_us() not found in the hook"; fi

reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
PAYLOAD=$(jq -nc --arg p "run $KEY" --arg s "$SELF" --arg t "$SELF_TX" --arg c "$CWD" '{prompt:$p, session_id:$s, transcript_path:$t, cwd:$c}')
# H8 timing scales as one unit (f=1: kill at 1 s, helper stall 3 s, budget 2500 ms). The KILL must land
# after the hook has written its first `incomplete` marker (which follows two jq parses, so a loaded host
# can push it late) yet while the hook is still inside the slow lookup: were the stall or the budget to
# end first, the hook would exit normally with COMPLETE=0 and leave the same marker without a SIGKILL,
# a hollow pass. Kill f s < min(stall 3f s, budget 2.5f s) at every f, so scaling keeps the order.
_H8_KILL=$(probe_scaled_dec 1); _H8_BUDGET_MS=$(probe_scaled 2500)
# The subshell's stderr swallows bash's own job-control "Killed" notice for the pipeline.
( printf '%s' "$PAYLOAD" | env -u CLAUDE_JOB_DIR DHX_BG_JOBS_ROOT="$JOBS" DHX_BG_JOBS_NOW="$NOW" DHX_DUP_LAUNCH_NOW="$NOW" \
  DHX_DUP_LAUNCH_TX_DIR="$TXD" DHX_DUP_LAUNCH_CACHE_DIR="$CACHE" DHX_DUP_LAUNCH_HELPER="$SLOW/enumerate-bg-jobs.sh" \
  DHX_PROBE_HELPER_SLEEP="$_S3" DHX_DUP_LAUNCH_BUDGET_MS="$_H8_BUDGET_MS" timeout -s KILL "$_H8_KILL" bash "$HOOK" >/dev/null 2>&1 ) 2>/dev/null
case "$(mark)" in "incomplete $NOW"*) ok "H8 a SIGKILL mid-lookup (CC's hook timeout) leaves the EXPIRING marker, never a permanent one" ;;
  *) bad "H8 SIGKILL leaves incomplete" "marker='$(mark)' (kill ${_H8_KILL}s, stall ${_S3}s, budget ${_H8_BUDGET_MS}ms)" ;; esac

echo "=== I. Model line is clock-free (HP-068) ==="
# ctx_at <extra env>: fire on a FRESH marker dir (the marker would otherwise silence the 2nd turn)
# and print additionalContext.
ctx_at(){ rm -rf "$CACHE"/*; FIRE_ENV="$1" fire "run $KEY"; FIRE_ENV=""; ctx; }
same(){ if [ -n "$2" ] && [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "a='${2:0:120}' b='${3:0:120}'"; fi; }
differs(){ if [ -n "$2" ] && [ -n "$3" ] && [ "$2" != "$3" ]; then ok "$1"; else bad "$1" "a='${2:0:120}' b='${3:0:120}'"; fi; }
T1="DHX_DUP_LAUNCH_NOW=$((NOW+60)) DHX_BG_JOBS_NOW=$((NOW+60))"

reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
A=$(ctx_at ""); B=$(ctx_at "$T1")
same "I1 [pre-state: control] bg job (last activity = .updatedAt): both clocks +60 s → additionalContext byte-identical" "$A" "$B"
jq --arg u "$(iso "$((NOW-600))")" '.updatedAt=$u' "$JOBS/a/jobs/j1/state.json" > "$TMP/st" && mv "$TMP/st" "$JOBS/a/jobs/j1/state.json"
C=$(ctx_at ""); differs "I1- negative control: the job's .updatedAt moved 10 min → additionalContext changes" "$A" "$C"

# The mtime is pinned to the last event first, so I2m's later touch is a real mtime move (an
# unpinned mtime lands in the same minute as NOW and the cell is hollow against an mtime reader).
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-900))"; touch -d "@$((NOW-900))" "$TXD/$O.jsonl"
A=$(ctx_at ""); B=$(ctx_at "$T1")
same "I2 [pre-state: control] interactive session (last activity = newest timestamped row): both clocks +60 s → byte-identical" "$A" "$B"
add_meta "$TXD/$O.jsonl"; touch -d "@$((NOW-30))" "$TXD/$O.jsonl"
M=$(ctx_at ""); same "I2m an untimestamped metadata append + fresh mtime → byte-identical (mtime is not activity)" "$A" "$M"
add_row "$TXD/$O.jsonl" "$((NOW-120))"
C=$(ctx_at ""); differs "I2- negative control: a newer TIMESTAMPED row (13 min later) → additionalContext changes" "$A" "$C"

# The helper's age is `helper_now − <its last-activity read>`. Skewing ONLY the helper's clock is
# what separates a direct last-activity read from `hook_now - helper_age` — advancing both clocks
# together cancels out.
reset_fixtures; mkdir -p "$TMP/jobtx"; mk_tx "$TMP/jobtx/j1.jsonl" "$((NOW-5460))" "run $KEY"
touch -d "@$((NOW-300))" "$TMP/jobtx/j1.jsonl"; mk_job a j1 "$((NOW-5460))" "run $KEY" "" working "$TMP/jobtx/j1.jsonl"
A=$(ctx_at ""); B=$(ctx_at "DHX_BG_JOBS_NOW=$((NOW+90))")
same "I3 bg job with a transcript: the helper's clock skewed +90 s from the hook's → byte-identical" "$A" "$B"
# mk_tx's last timestamped row is NOW-5455; the mtime (NOW-300) and .updatedAt (NOW) are both decoys.
case "$A" in *"last active $(stamp "$((NOW-5455))" '%F %H:%M %Z') — "*) ok "I3b …and last activity is the transcript's newest timestamped row, not its mtime or .updatedAt" ;;
  *) bad "I3b last activity from the newest timestamped row" "$A" ;; esac

# Day rule, on fixed epochs: the last-active stamp carries its own date across a local day AND within one.
DS=$(TZ=America/Chicago date -d '2026-09-26 23:40' +%s); DL=$(TZ=America/Chicago date -d '2026-09-27 01:05' +%s)
reset_fixtures; mk_job a j1 "$DS" "run $KEY"
jq --arg u "$(iso "$DL")" '.updatedAt=$u' "$JOBS/a/jobs/j1/state.json" > "$TMP/st" && mv "$TMP/st" "$JOBS/a/jobs/j1/state.json"
A=$(ctx_at "DHX_DUP_LAUNCH_NOW=$((DL+60)) DHX_BG_JOBS_NOW=$((DL+60))")
case "$A" in *"started 2026-09-26 23:40 CDT, last active 2026-09-27 01:05 CDT — "*) ok "I4 last activity on the next local day repeats its date" ;; *) bad "I4 day repeat" "$A" ;; esac
DL=$(TZ=America/Chicago date -d '2026-09-26 23:55' +%s)
jq --arg u "$(iso "$DL")" '.updatedAt=$u' "$JOBS/a/jobs/j1/state.json" > "$TMP/st" && mv "$TMP/st" "$JOBS/a/jobs/j1/state.json"
A=$(ctx_at "DHX_DUP_LAUNCH_NOW=$((DS+700)) DHX_BG_JOBS_NOW=$((DS+700))")
case "$A" in *"started 2026-09-26 23:40 CDT, last active 2026-09-26 23:55 CDT — "*) ok "I4b …and the same local day still prints the date (no elision)" ;; *) bad "I4b same-day form" "$A" ;; esac
# The zone is the hook's, not the caller's: a caller TZ must not leak into the bytes.
B=$(ctx_at "TZ=Asia/Tokyo DHX_DUP_LAUNCH_NOW=$((DS+700)) DHX_BG_JOBS_NOW=$((DS+700))")
same "I5 a caller TZ=Asia/Tokyo renders the same bytes (zone fixed inside the hook)" "$A" "$B"

echo "=== J. Last event, not mtime (2026-10-02) ==="
# J1 — the live false positive: the other session AUTHORED the handoff 19 h ago (its opener names
# the path), went idle, and CC's metadata appends kept its mtime fresh. Not a running duplicate.
H19=$((NOW-68400))
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$H19" "write $KEY"; add_meta "$TXD/$O.jsonl"; touch -d "@$((NOW-60))" "$TXD/$O.jsonl"
fire "run $KEY"; silent "J1 last timestamped row 19 h old + untimestamped metadata rows with a 1-min mtime → NOT live, silent"
rm -rf "$CACHE"/*; add_row "$TXD/$O.jsonl" "$((NOW-120))"; add_meta "$TXD/$O.jsonl"; touch -d "@$((NOW-60))" "$TXD/$O.jsonl"
fire "run $KEY"; fires "J1+ [pre-state: control] the SAME fixture with one timestamped row 2 min ago → fires, last active from that row" "session 22222222" "started 19h00m ago" "active 2m ago"
# J2 — a live session's final line can be mid-write when the hook reads it; it must not hide the event.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-180))"
printf '%s' '{"type":"assistant","timestamp":"2026-10-0' >> "$TXD/$O.jsonl"
fire "run $KEY"; fires "J2 a truncated trailing line (mid-write) → the last COMPLETE timestamped row is read" "session 22222222" "active 3m ago"
# J2c — a crash-truncated row in the MIDDLE (later rows after it) must not end the read early.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"
printf '%s\n' '{"type":"assistant","timestamp":"2026-10-0' >> "$TXD/$O.jsonl"; add_row "$TXD/$O.jsonl" "$((NOW-240))"
fire "run $KEY"; fires "J2c a malformed row mid-file → the timestamped row after it is still the last event" "session 22222222" "active 4m ago"
# J2b — a transcript with NO timestamped row past its 120-min window but only in the window by mtime.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-7300))" "run $KEY"; add_meta "$TXD/$O.jsonl"
fire "run $KEY"; silent "J2b last event 2h01m old, mtime fresh → outside the window, silent"
# J3 — a primary JOB: liveness is its state (working), so it fires; its last activity is the
# transcript's newest timestamped row, not the mtime the appends moved, nor .updatedAt.
reset_fixtures; mkdir -p "$TMP/jobtx"; mk_tx "$TMP/jobtx/j1.jsonl" "$H19" "run $KEY"; add_meta "$TMP/jobtx/j1.jsonl"
touch -d "@$((NOW-60))" "$TMP/jobtx/j1.jsonl"; mk_job a j1 "$H19" "run $KEY" "" working "$TMP/jobtx/j1.jsonl"
fire "run $KEY"; fires "J3 a working job whose transcript has fresh-mtime metadata appends → fires with its real last event" "job a/j1" "active 18h59m ago"
case "$(ctx)" in *"last active $(stamp "$((H19+5))" '%F %H:%M %Z') — "*) ok "J3b …and the model line stamps that last event" ;; *) bad "J3b model-line last event" "$(ctx)" ;; esac
# J5 — more than 64 trailing untimestamped rows: the tail pass finds nothing and the whole-file
# pass must still find the last event (a session resumed and re-titled many times).
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-300))"
for _i in $(seq 1 15); do add_meta "$TXD/$O.jsonl"; done
fire "run $KEY"; fires "J5 75 trailing untimestamped rows → the whole-file pass still reads the last event" "session 22222222" "active 5m ago"
# J6 — 13 idle transcripts whose metadata appends left them NEWER by mtime than a live one: the
# cap of 12 counts live transcripts, so the idle ones cannot push the live session out of the scan.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-1200))"; touch -d "@$((NOW-1200))" "$TXD/$O.jsonl"
for _i in $(seq 10 22); do _f="$TXD/aaaaaa$_i-0000-4000-8000-000000000000.jsonl"
  mk_tx "$_f" "$H19" "run $KEY2"; add_meta "$_f"; touch -d "@$((NOW-60))" "$_f"; done
fire "run $KEY"; fires "J6 13 idle transcripts touched by metadata appends after a live one → the live one is still found" "session 22222222" "active 20m ago"
# J7 — rows written out of order (seen on real transcripts, 2-4 s): last activity is the LAST
# timestamped row in file order — the brief's "reading the file tail backwards until one is found" —
# not the max. Fixture from the 2026-10-02 close review: a row at NOW-120 then one at NOW-300.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-120))"; add_row "$TXD/$O.jsonl" "$((NOW-300))"; add_meta "$TXD/$O.jsonl"
fire "run $KEY"; fires "J7 out-of-order final rows → the last timestamped row in FILE order is the last event (5m), not the max (2m)" "session 22222222" "active 5m ago"
# J8 — a read cut short by its deadline saw only a PREFIX of the file, so the last timestamp it saw
# is an earlier event; it must mark the run incomplete, never report that stamp (close review round 2:
# a timed-out whole-file read on a 537 MB transcript returned the opener's stamp as success). A PATH
# shim stands in for the slow disk: `cat -- <slow-*.jsonl>` prints the first 4 rows, then stalls;
# every other `cat` is the real one. The last 64 lines carry no timestamp, so the whole-file pass runs.
SHIM="$TMP/slowcat"; mkdir -p "$SHIM"; REALCAT=$(command -v cat)
cat > "$SHIM/cat" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = "--" ] && [[ "\${2:-}" == */slow-*.jsonl ]]; then "$REALCAT" -- "\$2" | head -n 4; sleep 10; exit 0; fi
exec "$REALCAT" "\$@"
SH
chmod +x "$SHIM/cat"
mk_slow(){ mk_tx "$1" "$((NOW-5460))" "run $KEY"; add_row "$1" "$((NOW-120))"; for _i in $(seq 1 15); do add_meta "$1"; done; }
reset_fixtures; mkdir -p "$TMP/jobtx"; rm -f "$TMP/jobtx/"*; mk_slow "$TMP/jobtx/slow-j1.jsonl"
mk_job a j1 "$((NOW-5460))" "run $KEY" "" working "$TMP/jobtx/slow-j1.jsonl"
fire "run $KEY"; fires "J8+ [pre-state: control] the slow-read fixture WITHOUT the shim → fires with the real last event" "job a/j1" "active 2m ago"
# J8/J8b pin the hook's 4 s default: the whole-file read takes all that is left of the budget (no
# per-stage cap), so only a budget under the shim's 10 s stall cuts it; fire()'s 30 s would not.
rm -rf "$CACHE"/*; FIRE_PATH="$SHIM" FIRE_ENV="DHX_DUP_LAUNCH_BUDGET_MS=4000" fire "run $KEY"; FIRE_PATH=""; FIRE_ENV=""
case "$RC:$OUT:$(mark)" in "0::incomplete $NOW"*) ok "J8 slow disk under a working job: the reads it cuts (the helper's own first) → silent + INCOMPLETE marker, never the prefix's stamp (the primary-job read alone is L8)" ;;
  *) bad "J8 truncated read → incomplete" "rc=$RC marker='$(mark)' out=${OUT:0:100}" ;; esac
reset_fixtures; mk_slow "$TXD/slow-$O.jsonl"
FIRE_PATH="$SHIM" FIRE_ENV="DHX_DUP_LAUNCH_BUDGET_MS=4000" fire "run $KEY"; FIRE_PATH=""; FIRE_ENV=""
case "$RC:$OUT:$(mark)" in "0::incomplete $NOW"*) ok "J8b interactive: the same cut-off read → silent + INCOMPLETE marker" ;;
  *) bad "J8b truncated read → incomplete" "rc=$RC marker='$(mark)' out=${OUT:0:100}" ;; esac
# J9 — a crash-time torn write leaves <half-event><NUL run><intact event> on ONE physical line. Raw,
# that line fails `fromjson?` whole and the intact event is lost, so an EARLIER stamp comes back;
# the reader squeezes NUL runs to a newline first (twin of skills 0899f9201). Fixture: a stale row
# (90m), then half-event + 512 NULs + an intact row at 2m — the brief's repro shape.
mk_torn(){ add_row "$1" "$2"; { printf '%s' '{"type":"assistant","timestamp":"2026-10-0'; head -c 512 /dev/zero
  jq -nc --arg ts "$(iso "$3")" '{type:"assistant",timestamp:$ts,message:{role:"assistant",content:[{type:"text",text:"intact"}]}}'; } >> "$1"; }
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; mk_torn "$TXD/$O.jsonl" "$((NOW-5400))" "$((NOW-120))"
fire "run $KEY"; fires "J9 an intact row after a NUL run on the torn line → it is the last event (2m), not the stale row before it (90m)" "session 22222222" "active 2m ago"
# J9r — the fixture still tears: the retired raw-line parse on the same file returns the stale
# stamp. If the fixture stops reproducing the tear, J9 above proves nothing — this cell reds.
_raw=$(jq -Rr 'fromjson? | .timestamp? // empty | strings' "$TXD/$O.jsonl" 2>/dev/null | tail -n 1)
[ "$_raw" = "$(iso "$((NOW-5400))")" ] && ok "J9r [fixture control] the raw-line parse of the J9 file loses the intact row (returns the stale 90m stamp)" \
  || bad "J9r fixture still tears" "raw parse returned '$_raw'"
# J9b — the window consequence: stale row 2h01m old, intact row after the NUL run 3 min old. A raw
# reader reads the session as idle past the 120-min window and stays silent on a live duplicate.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-7300))" "run $KEY"; mk_torn "$TXD/$O.jsonl" "$((NOW-7290))" "$((NOW-180))"
fire "run $KEY"; fires "J9b the same tear with the stale row past the 120-min window → still live, fires (active 3m)" "session 22222222" "active 3m ago"
# J9c — the squeeze stage's status is checked too: a `tr` that prints the right bytes and then fails
# is a read that did not finish → silent + INCOMPLETE marker, never the stamp it passed through.
# PATH shim: only the hook's piped squeeze fails (stdin a pipe); the skills signal extractor's own
# `tr -s '\0' '\n' < file` (stdin a regular file) and any other `tr` run the real one.
TRSHIM="$TMP/badtr"; mkdir -p "$TRSHIM"; REALTR=$(command -v tr)
cat > "$TRSHIM/tr" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = "-s" ] && [ "\${2:-}" = '\0' ] && [ -p /dev/stdin ]; then "$REALTR" "\$@"; exit 1; fi
exec "$REALTR" "\$@"
SH
chmod +x "$TRSHIM/tr"
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; mk_torn "$TXD/$O.jsonl" "$((NOW-5400))" "$((NOW-120))"
FIRE_PATH="$TRSHIM" fire "run $KEY"; FIRE_PATH=""
case "$RC:$OUT:$(mark)" in "0::incomplete $NOW"*) ok "J9c a squeeze stage that exits non-zero → silent + INCOMPLETE marker, not the stamp it passed through" ;;
  *) bad "J9c squeeze failure → incomplete" "rc=$RC marker='$(mark)' out=${OUT:0:100}" ;; esac
# J4 — surface, never gate (ruling 2026-09-19): every fire above exited 0, and the hook emits no
# decision/block field on its one object.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-60))"
fire "run $KEY"
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | jq -e 'has("systemMessage") and (has("decision")|not) and (has("continue")|not) and ((.hookSpecificOutput|has("permissionDecision"))|not)' >/dev/null 2>&1; then
  ok "J4 a firing line exits 0 and carries no decision / continue / permissionDecision field (advisory only)"
else bad "J4 advisory only" "rc=$RC out=${OUT:0:120}"; fi

echo "=== K. Session activity counts subagents (2026-10-16, real reader) ==="
# A session's subagents write <uuid>/subagents/agent-*.jsonl, never the main file. K1 is the brief's
# case: a parent whose main has been quiet past the 120-min window while its subagent writes — the
# old discovery never listed it (main-mtime prefilter); K2 a parent inside the window whose subagent
# is fresher than its main; K3 the job path; K4 discovery collapses a prolific session to ONE slot.
mk_sub(){ mkdir -p "${1%.jsonl}/subagents"; jq -nc --arg ts "$(iso "$3")" '{type:"assistant",timestamp:$ts,message:{role:"assistant",content:[{type:"text",text:"sub"}]}}' > "${1%.jsonl}/subagents/agent-$2.jsonl"; touch -d "@$3" "${1%.jsonl}/subagents/agent-$2.jsonl"; }
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-12000))" "run $KEY"; touch -d "@$((NOW-11995))" "$TXD/$O.jsonl"
fire "run $KEY"; silent "K1+ [pre-state: control] main quiet 3h20m, no subagent → not live, silent"
rm -rf "$CACHE"/*; mk_sub "$TXD/$O.jsonl" a1 "$((NOW-120))"
fire "run $KEY"; fires "K1 the same main with a subagent written 2 min ago → found and live, active from the subagent" "session 22222222" "started 3h20m ago" "active 2m ago"
case "$(ctx)" in *"last active $(stamp $((NOW-120)) '%Y-%m-%d') $(stamp $((NOW-120)) '%H:%M %Z')"*) ok "K1b …and the model line stamps the subagent's time" ;;
  *) bad "K1b model line stamps the subagent time" "ctx=$(ctx)" ;; esac
case "$(mark)" in done*) ok "K1c …and a complete evaluation settles the permanent marker" ;; *) bad "K1c done marker" "marker='$(mark)'" ;; esac
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-6010))" "run $KEY"; touch -d "@$((NOW-6005))" "$TXD/$O.jsonl"; mk_sub "$TXD/$O.jsonl" a1 "$((NOW-120))"
fire "run $KEY"; fires "K2 a main 100 min quiet inside the window, its subagent 2 min ago → active 2m ago, not 100m" "session 22222222" "active 2m ago"
reset_fixtures; mkdir -p "$TMP/jobtx"; rm -rf "$TMP/jobtx/"*; mk_tx "$TMP/jobtx/k3.jsonl" "$((NOW-5460))" "run $KEY"; touch -d "@$((NOW-5455))" "$TMP/jobtx/k3.jsonl"
mk_sub "$TMP/jobtx/k3.jsonl" exec "$((NOW-60))"; mk_job a j1 "$((NOW-5460))" "run $KEY" "" working "$TMP/jobtx/k3.jsonl"
fire "run $KEY"; fires "K3 a working job whose executor subagent wrote 1 min ago → active 1m ago, not its main's 90m" "job a/j1" "active 1m ago"
# K4 — one session with 60 fresh subagent files, on another prompt, ranks above the live session on
# the path; collapsed to its parent it takes one of the 48 slots, so the live one is still read.
reset_fixtures; A="33333333-3333-4333-8333-333333333333"; mk_tx "$TXD/$A.jsonl" "$((NOW-3000))" "run $KEY2"; touch -d "@$((NOW-2990))" "$TXD/$A.jsonl"
for _i in $(seq 1 60); do mk_sub "$TXD/$A.jsonl" "p$_i" "$((NOW-30))"; done
mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-600))"; touch -d "@$((NOW-600))" "$TXD/$O.jsonl"
fire "run $KEY"; fires "K4 60 fresh subagent files of one other session do not crowd the live session out of the 48 slots" "session 22222222" "active 10m ago"

echo "=== L. Controlled reader results (2026-10-16) ==="
# A stub stands in for the skills last-active.sh (DHX_DUP_LAUNCH_ACTIVE) and answers each path from
# a spec, so every result code the hook must handle is produced exactly. The REAL files say "live,
# exact" (O's last row 2 min ago, on the path), so the pre-change hook — which ignores the stub and
# reads the files itself — prints the full two-channel line in every cell below except the controls.
LA_STUB="$TMP/la-stub.sh"; SPEC="$TMP/la-spec"; LA_CALLED="$TMP/la-called"
cat > "$LA_STUB" <<'STUB'
#!/usr/bin/env bash
# Records the call, optionally stalls, then answers each NUL path from $DHX_PROBE_LA_SPEC lines
# "<basename>\t<rc>\t<epoch>"; an unlisted path answers rc 2. MODE dup repeats a line, drop omits it.
[ -n "${DHX_PROBE_LA_CALLED:-}" ] && : > "$DHX_PROBE_LA_CALLED"
sleep "${DHX_PROBE_LA_SLEEP:-0}"
i=0
while IFS= read -r -d '' p; do
  b=$(basename "$p"); line=$(awk -F'\t' -v b="$b" '$1 == b { print; exit }' "${DHX_PROBE_LA_SPEC:-/dev/null}")
  if [ -n "$line" ]; then rc=$(cut -f2 <<<"$line"); ep=$(cut -f3 <<<"$line"); else rc=2; ep=""; fi
  case "${DHX_PROBE_LA_MODE:-}" in
    drop) i=$((i+1)); continue ;;
    dup)  printf '%s\t%s\t%s\t\t%s\n' "$i" "$rc" "$ep" "$p" ;;
  esac
  printf '%s\t%s\t%s\t\t%s\n' "$i" "$rc" "$ep" "$p"; i=$((i+1))
done
STUB
chmod +x "$LA_STUB"
spec(){ : > "$SPEC"; while [ $# -ge 3 ]; do printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$SPEC"; shift 3; done; }
lfire(){ FIRE_ENV="DHX_DUP_LAUNCH_ACTIVE=$LA_STUB DHX_PROBE_LA_SPEC=$SPEC ${1:-}" fire "run $KEY"; FIRE_ENV=""; }
# oponly <label> <must-contain>… : operator line present, NO model line, marker INCOMPLETE.
oponly(){ local l="$1"; shift; local m c; m=$(msg); c=$(ctx)
  if [ "$RC" -ne 0 ] || [ -z "$m" ] || [ -n "$c" ]; then bad "$l" "rc=$RC msg=${m:0:80} ctx=${c:0:60}"; return; fi
  case "$(mark)" in "incomplete $NOW"*) ;; *) bad "$l" "marker='$(mark)' (want incomplete)"; return ;; esac
  # An incomplete run shows NO activity time as established, whichever read failed (close review 2026-10-16).
  case "$m" in *", activity unverified"*) ;; *) bad "$l" "activity not marked unverified: $m"; return ;; esac
  case "$m" in *"active now"*|*" ago, active "*|*"still active"*) bad "$l" "a definitive activity time on an incomplete run: $m"; return ;; esac
  for s in "$@"; do case "$m" in *"$s"*) ;; *) bad "$l" "missing '$s' in: $m"; return ;; esac; done; ok "$l"; }
# quiet_incomplete <label>: silent, marker INCOMPLETE.
quiet_incomplete(){ case "$RC:$OUT:$(mark)" in "0::incomplete $NOW"*) ok "$1" ;; *) bad "$1" "rc=$RC marker='$(mark)' out=${OUT:0:80}" ;; esac; }
lreset(){ reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TXD/$O.jsonl" "$((NOW-120))"; }
lreset; spec "$O.jsonl" 0 "$((NOW-120))"; lfire
fires "L1 [control] exact → the full line" "session 22222222" "active 2m ago"
[ -n "$(ctx)" ] && case "$(mark)" in done*) true ;; *) false ;; esac && ok "L1b [control] …with its model line, and the marker settles done" || bad "L1b exact two-channel + done" "ctx=$(ctx) marker='$(mark)'"
lreset; spec "$O.jsonl" 1 ""; lfire
case "$RC:$OUT:$(mark)" in "0::done"*) ok "L2 none (no timestamped row anywhere) → not live, silent, done" ;; *) bad "L2 none → silent done" "marker='$(mark)' out=${OUT:0:80}" ;; esac
lreset; spec "$O.jsonl" 2 ""; lfire; quiet_incomplete "L3 unknown → not counted live, silent, INCOMPLETE (never read as idle)"
lreset; spec "$O.jsonl" 3 "$((NOW-120))"; lfire
oponly "L4 partial with a recent stamp → live, operator line only, activity unverified, INCOMPLETE" "session 22222222" "activity unverified" "check incomplete"
lreset; spec "$O.jsonl" 3 "$((NOW-10000))"; lfire; quiet_incomplete "L5 partial with an old stamp → unknown, silent, INCOMPLETE"
lreset; spec "$O.jsonl" 0 "$((NOW-120))"; rm -f "$LA_CALLED"
lfire "DHX_PROBE_LA_SLEEP=3 DHX_PROBE_LA_CALLED=$LA_CALLED DHX_DUP_LAUNCH_BUDGET_MS=1500"
if [ -e "$LA_CALLED" ]; then quiet_incomplete "L6 a reader call stalled past the deadline → silent, INCOMPLETE"; else bad "L6 stalled reader" "the stub was never called — the deadline was not what silenced it"; fi
# L7 — the earlier-started session A is unknown, the later O exact: the model must not be told about
# O as if it were the earliest (the swap pass-1 reproduced); the operator is told, with the doubt.
lreset; mk_tx "$TXD/$A.jsonl" "$((NOW-7000))" "run $KEY"; add_row "$TXD/$A.jsonl" "$((NOW-90))"
spec "$A.jsonl" 2 "" "$O.jsonl" 0 "$((NOW-120))"; lfire
oponly "L7 earlier session unknown, later exact → operator line names the later one, no model line" "session 22222222" "an earlier session may exist"
case "$(msg)" in *"session 33333333"*) bad "L7b the unknown earlier session is not named" "msg=$(msg)" ;; *) ok "L7b …and the unknown earlier session is not named" ;; esac
# L8 — the primary JOB's own activity read: unknown → operator only, unverified; none → .updatedAt.
reset_fixtures; mkdir -p "$TMP/jobtx"; rm -rf "$TMP/jobtx/"*; mk_tx "$TMP/jobtx/l8.jsonl" "$((NOW-5460))" "run $KEY"; add_row "$TMP/jobtx/l8.jsonl" "$((NOW-120))"
mk_job a j1 "$((NOW-5460))" "run $KEY" "" working "$TMP/jobtx/l8.jsonl"
spec "l8.jsonl" 2 ""; lfire
oponly "L8 primary job's activity unknown → operator line only, activity unverified, INCOMPLETE" "job a/j1" "activity unverified"
rm -rf "$CACHE"/*; spec "l8.jsonl" 1 ""; lfire
fires "L8b primary job with no timestamped row anywhere → its .updatedAt, the full line" "job a/j1" "active now"
[ -n "$(ctx)" ] && ok "L8c …with its model line" || bad "L8c none → two-channel" "ctx empty"
# L8d — the job path's exhausted budget: the primary job's activity read stalls past its ≤1 s slice
# (the stub would answer "exact, 2 min ago" if it finished), so the time is NOT shown as established.
rm -rf "$CACHE"/*; spec "l8.jsonl" 0 "$((NOW-120))"; rm -f "$LA_CALLED"
lfire "DHX_PROBE_LA_SLEEP=3 DHX_PROBE_LA_CALLED=$LA_CALLED"
if [ -e "$LA_CALLED" ]; then oponly "L8d primary job's activity read stalled past the deadline → operator line only, activity unverified, INCOMPLETE" "job a/j1" "activity unverified"
else bad "L8d stalled primary-job read" "the stub was never called — the deadline was not what cut it"; fi
lreset; spec "$O.jsonl" 0 "$((NOW-120))"; lfire "DHX_PROBE_LA_MODE=dup"; quiet_incomplete "L9 a duplicated result line → that path NOT read: silent, INCOMPLETE"
lreset; spec "$O.jsonl" 0 "$((NOW-120))"; lfire "DHX_PROBE_LA_MODE=drop"; quiet_incomplete "L9b a missing result line → that path NOT read: silent, INCOMPLETE"
# L10-L12 — reads that used to be taken as complete (pass-1): a failed signal read, a failed
# listing, a failed start read. Real reader; each failure is planted at one stage.
SIGF="$TMP/sigfail"; mkdir -p "$SIGF"; ln -sf "$HELPER" "$SIGF/enumerate-bg-jobs.sh"; ln -sf "$(dirname "$HELPER")/last-active.sh" "$SIGF/last-active.sh"
printf '#!/usr/bin/env bash\necho "SIGNAL: run %s"\nexit 1\n' "$KEY" > "$SIGF/extract-recent-signal.sh"; chmod +x "$SIGF/extract-recent-signal.sh"
lreset; FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$SIGF/enumerate-bg-jobs.sh" fire "run $KEY"; FIRE_ENV=""
quiet_incomplete "L10 a signal read that fails → unknown, silent, INCOMPLETE — never 'on another prompt' with a permanent marker"
FSH="$TMP/findfail"; mkdir -p "$FSH"; REALFIND=$(command -v find)
printf '#!/usr/bin/env bash\ncase " $* " in *" -mindepth 1 -maxdepth 3 "*) "%s" "$@"; exit 1 ;; esac\nexec "%s" "$@"\n' "$REALFIND" "$REALFIND" > "$FSH/find"; chmod +x "$FSH/find"
lreset; FIRE_PATH="$FSH" fire "run $KEY"; FIRE_PATH=""
oponly "L11 a transcript listing that fails after printing → its sessions still warn the operator, INCOMPLETE" "session 22222222"
JSH="$TMP/jqfail"; mkdir -p "$JSH"; REALJQ=$(command -v jq)
printf '#!/usr/bin/env bash\ncase "$*" in *"first(inputs"*) "%s" "$@" >/dev/null; exit 5 ;; esac\nexec "%s" "$@"\n' "$REALJQ" "$REALJQ" > "$JSH/jq"; chmod +x "$JSH/jq"
lreset; FIRE_PATH="$JSH" fire "run $KEY"; FIRE_PATH=""
quiet_incomplete "L12 a start-time read that fails → unknown, silent, INCOMPLETE"
# L13-L14 — discovery's collapse stage (close review 2026-10-16): a shim matches ONLY the collapse
# program (its `k = k ".jsonl"`), so every other awk — the helper's, the reader's — runs untouched.
ASH="$TMP/awkshim"; mkdir -p "$ASH"; REALAWK=$(command -v awk)
printf '#!/usr/bin/env bash\ncase "$*" in *%s*) [ -n "${DHX_PROBE_AWK_FAIL:-}" ] && { cat >/dev/null; exit 1; }; sleep "${DHX_PROBE_AWK_SLEEP:-0}" ;; esac\nexec "%s" "$@"\n' \
  "'k = k \".jsonl\"'" "$REALAWK" > "$ASH/awk"; chmod +x "$ASH/awk"
lreset; T0=$(date +%s%N)
FIRE_PATH="$ASH" FIRE_ENV="DHX_PROBE_AWK_SLEEP=$_S3 DHX_DUP_LAUNCH_BUDGET_MS=1500" fire "run $KEY"; FIRE_PATH=""; FIRE_ENV=""
EL=$(( ($(date +%s%N) - T0) / 1000000 ))
if [ "$EL" -lt "$_B2300" ]; then quiet_incomplete "L13 a collapse stage stalled past a 1500ms budget cannot hold the hook past it (${EL}ms < ${_B2300}ms) → silent, INCOMPLETE"
else bad "L13 stalled collapse bounded by the budget" "el=${EL}ms (bound ${_B2300}ms) rc=$RC marker='$(mark)'"; fi
lreset; FIRE_PATH="$ASH" FIRE_ENV="DHX_PROBE_AWK_FAIL=1" fire "run $KEY"; FIRE_PATH=""; FIRE_ENV=""
quiet_incomplete "L14 a collapse stage that fails → not an empty directory: silent, INCOMPLETE, never the permanent marker"
lreset; FIRE_PATH="$ASH" fire "run $KEY"; FIRE_PATH=""
fires "L14+ [control] the same shim passing through → the full line" "session 22222222" "active 2m ago"
# L15 — the start read is budgeted too: a `head -n 80 --` that stalls 3 s is cut at its ≤1 s slice.
HSH="$TMP/headshim"; mkdir -p "$HSH"; REALHEAD=$(command -v head)
printf '#!/usr/bin/env bash\n[ "$1 $2 $3" = "-n 80 --" ] && sleep "${DHX_PROBE_HEAD_SLEEP:-0}"\nexec "%s" "$@"\n' "$REALHEAD" > "$HSH/head"; chmod +x "$HSH/head"
lreset; T0=$(date +%s%N)
FIRE_PATH="$HSH" FIRE_ENV="DHX_PROBE_HEAD_SLEEP=$_S3" fire "run $KEY"; FIRE_PATH=""; FIRE_ENV=""
EL=$(( ($(date +%s%N) - T0) / 1000000 ))
if [ "$EL" -lt "$_B2500" ]; then quiet_incomplete "L15 a start read stalled past its slice is cut (${EL}ms < ${_B2500}ms) → unknown, silent, INCOMPLETE"
else bad "L15 stalled start read bounded" "el=${EL}ms (bound ${_B2500}ms) rc=$RC marker='$(mark)'"; fi
lreset; FIRE_PATH="$HSH" fire "run $KEY"; FIRE_PATH=""
fires "L15+ [control] the same shim passing through → the full line" "session 22222222" "active 2m ago"
# L16 — a job ON THE PATH whose state.json read fails is unknown, not skipped as complete.
JQS="$TMP/jqstate"; mkdir -p "$JQS"
printf '#!/usr/bin/env bash\ncase "$*" in *".createdAt | f"*) [ -n "${DHX_PROBE_JQ_FAIL:-}" ] && exit 1 ;; esac\nexec "%s" "$@"\n' "$REALJQ" > "$JQS/jq"; chmod +x "$JQS/jq"
reset_fixtures; mk_job a j1 "$((NOW-5460))" "run $KEY"
FIRE_PATH="$JQS" FIRE_ENV="DHX_PROBE_JQ_FAIL=1" fire "run $KEY"; FIRE_PATH=""; FIRE_ENV=""
quiet_incomplete "L16 a job on the path whose state.json read fails → unknown, silent, INCOMPLETE, never the permanent marker"
rm -rf "$CACHE"/*; FIRE_PATH="$JQS" fire "run $KEY"; FIRE_PATH=""
fires "L16+ [control] the same shim passing through → the job's line" "job a/j1"

echo "=== M. Signal call: --signal-only, first SIGNAL line only, empty signal unknown ==="
# A stand-in signal reader beside the real bg-jobs helper and last-active reader; no jobs exist, so
# the interactive candidate O is the only row source and the stand-in's answer is the only signal.
MSG_D="$TMP/msig"; mkdir -p "$MSG_D"; MARGS="$TMP/msig-args"
ln -sf "$HELPER" "$MSG_D/enumerate-bg-jobs.sh"; ln -sf "$(dirname "$HELPER")/last-active.sh" "$MSG_D/last-active.sh"
cat > "$MSG_D/extract-recent-signal.sh" <<'STUB'
#!/usr/bin/env bash
# Records its arguments, then answers per DHX_PROBE_SIG_MODE. `contract` answers the handoff ONLY when
# --signal-only is passed (one line, as the flag does); without it, the default's two lines with the
# handoff on TITLE alone. `decoy` puts a non-matching SIGNAL first and the handoff on later lines.
printf '%s\n' "$*" >> "$DHX_PROBE_SIG_ARGS"
hit="run $DHX_PROBE_SIG_KEY"
case "$DHX_PROBE_SIG_MODE" in
  contract) case " $* " in *" --signal-only "*) printf 'SIGNAL: %s\n' "$hit" ;;
                           *) printf 'SIGNAL: an unrelated prompt\nTITLE: %s\n' "$hit" ;; esac ;;
  decoy)    printf 'SIGNAL: an unrelated prompt\nTITLE: %s\nSIGNAL: %s\n' "$hit" "$hit" ;;
  nomatch)  printf 'SIGNAL: an unrelated prompt\n' ;;
  emptysig) printf 'SIGNAL: \n' ;;
  silent)   ;;
esac
exit 0
STUB
chmod +x "$MSG_D/extract-recent-signal.sh"
mfire(){ : > "$MARGS"; FIRE_ENV="DHX_DUP_LAUNCH_HELPER=$MSG_D/enumerate-bg-jobs.sh DHX_PROBE_SIG_ARGS=$MARGS DHX_PROBE_SIG_KEY=$KEY DHX_PROBE_SIG_MODE=$1" fire "run $KEY"; FIRE_ENV=""; }
# full <label>: both channels AND the settled marker — `fires` alone reads only the operator line.
full(){ if [ -n "$(ctx)" ] && case "$(mark)" in done*) true ;; *) false ;; esac; then fires "$1" "session 22222222"; else bad "$1" "ctx=$(ctx | head -c 60) marker='$(mark)' msg=$(msg | head -c 60)"; fi; }
quiet_done(){ case "$RC:$OUT:$(mark)" in "0::done"*) ok "$1" ;; *) bad "$1" "rc=$RC marker='$(mark)' out=${OUT:0:80}" ;; esac; }
lreset; mfire contract
A_WANT="--file $TXD/$O.jsonl --max-chars 200 --signal-only"
[ "$(cat "$MARGS")" = "$A_WANT" ] && ok "M1 the one signal call gets the candidate's file, a 200-char cap and --signal-only" || bad "M1 signal call arguments" "got '$(cat "$MARGS")'"
full "M2 a single SIGNAL line naming the handoff → both channels, marker settles done"
lreset; mfire decoy; quiet_done "M3 only the FIRST SIGNAL line counts: a non-matching one first, the handoff on TITLE and a later SIGNAL → silent, done"
lreset; mfire nomatch; quiet_done "M4 [control] a non-matching SIGNAL → silent and complete (an always-incomplete read fails here)"
lreset; mfire silent; quiet_incomplete "M5 exit 0 with no output → unknown, silent, INCOMPLETE — never 'on another prompt'"
lreset; mfire emptysig; quiet_incomplete "M5b exit 0 with an empty SIGNAL value → unknown, silent, INCOMPLETE"
# M6-M7 — the REAL reader on the two row shapes its default read aborts on (skills DEC
# 2026-10-17-history-signal-only-stop-early-read, recorded exception): the hook answers. The pre-change
# hook (default read) is silent and INCOMPLETE on both.
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY"; echo '42' >> "$TXD/$O.jsonl"; add_row "$TXD/$O.jsonl" "$((NOW-120))"
fire "run $KEY"; full "M6 real reader, a non-object JSON line after the deciding prompt → the full answer"
printf '%s\n' '{"type":"custom-title","message":"x","sessionId":"x"}' > "$TMP/ct-pre"
reset_fixtures; mk_tx "$TXD/$O.jsonl" "$((NOW-5460))" "run $KEY" "$TMP/ct-pre"; add_row "$TXD/$O.jsonl" "$((NOW-120))"
fire "run $KEY"; full "M7 real reader, a custom-title row whose message is not an object, before the prompt → the full answer"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
