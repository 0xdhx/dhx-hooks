#!/usr/bin/env bash
# dhx-duplicate-launch.sh — UserPromptSubmit hook
# Patterns: HP-008 (.prompt / .session_id / .transcript_path / flat .cwd), HP-009 (advisory, exit 0),
#           HP-017 (plugin manifest), HP-046 (hookSpecificOutput.additionalContext reaches the model),
#           HP-055 (systemMessage RENDERS to the operator on UserPromptSubmit, and stays out of the
#           API request), HP-068 (model-visible hook text is a function of on-disk state, never the clock),
#           HP-072 (a transcript's mtime is not its last activity; read the newest .timestamp row)
#
# ONE ADVISORY LINE when the typed prompt names a `docs/prompts/…\.md` handoff that ANOTHER session
# is already executing. Never blocks, never asks, never exits non-zero on a hit. Ruling:
#   ~/repos/skills/docs/decisions/2026-09-19-duplicate-prompt-launch-surface-never-gate.md
#   (§ Decision item 4; § Overturn window names what re-opens it).
# Origin: 2026-09-19, two sessions launched on one handoff 91 min apart; the second found the
# first by hand in ~10 minutes (commit trailers, a transcript mtime, a growing evidence file).
#
# COST SHAPE. Six hooks already share this seam. The prefix test on the RAW stdin bytes runs before
# any jq, so a prompt that does not mention `docs/prompts/` exits in about a millisecond —
# dhx-routing.sh's shape. The row-source lookup is paid only on a matching turn, and once per
# (session, path): a marker under $DHX_DUP_LAUNCH_CACHE_DIR suppresses re-evaluation, so a session
# that keeps naming its own prompt (the closeout `git mv`, a re-read) pays nothing after the first.
# ONE DEADLINE ($DHX_DUP_LAUNCH_BUDGET_MS, 4000 against the manifest's 5s) bounds the whole lookup:
# the bg-jobs helper runs CONCURRENTLY with the transcript scan, and every child `timeout` is cut
# from what is left. Until 2026-09-25 the stages ran back to back with their own fixed timeouts
# (4s + up to 12x2s + 2s); at load 173 the helper alone took 3.9-4.3s and CC killed the hook at 5s
# (reports/2026-09-25-duplicate-launch-timeout-leaked-update-workers.md). Idle: helper ~1.6s.
#
# ROW SOURCES (both PRIMARY on-disk; no process table):
#   1. Background jobs — `~/repos/skills/scripts/dhx-history/enumerate-bg-jobs.sh` (working jobs from
#      ~/.ccs/instances/<lane>/jobs/<id>/state.json; column 11 = the prompt/command the job is on).
#      CALLED, never copied (distribution-copy drift class). Absent, exit 3, or timeout → no rows.
#   2. Interactive sessions — not in that list. Covered by the sessions beside this one's own
#      transcript (`dirname .transcript_path` = the cwd slug dir) whose last ACTIVITY is inside the
#      last $DHX_DUP_LAUNCH_WINDOW_MIN minutes (120), each live one read through
#      `extract-recent-signal.sh --file --signal-only` — the FIRST USER-TYPED turn, which skips
#      hook-injected rows. --signal-only (2026-10-17) stops at the first prose turn that settles it
#      and prints that one line; the default read made four whole-file passes per candidate, and
#      12 large candidates took 3.4-3.8 s of the 4 s deadline (0.7-1.5 s after; load 22-32).
#      Where the default read aborts on a row it cannot index, the flag still prints the real
#      signal, so the hook answers where it used to report unknown (skills
#      docs/decisions/2026-10-17-history-signal-only-stop-early-read.md). A worktree session on the same handoff lives under a different slug and is NOT seen
#      here (bg jobs are, across every cwd). Stated residual, not a bug.
#      LIVENESS IS THE LAST EVENT, NEVER THE MTIME (2026-10-02). CC appends untimestamped
#      `ai-title` / `agent-name` / `cost-state` / `last-prompt` / `bridge-session` rows to a
#      transcript long after its last turn, so the file's mtime said "active 1 min ago" of a
#      session idle for 19 h (10 of the 60 newest hooks-repo transcripts ran 1-73 h past their
#      last timestamped row). `find -mmin` stays as a cheap PREFILTER only — a row is written
#      no later than the file's mtime, so it never drops a live session — over the newest 48;
#      the window is applied to the read activity, and the cap of 12 counts LIVE sessions only,
#      so metadata-touched idle files cannot crowd a live one out.
#      A SESSION'S ACTIVITY INCLUDES ITS SUBAGENTS (2026-10-16). Subagents write
#      <uuid>/subagents/agent-*.jsonl, never <uuid>.jsonl, so a parent waiting on a busy subagent
#      read idle, and one quiet past the window was never listed (2 of 10 subagent-bearing sessions
#      on 2026-10-15). The prefilter lists subagent files too and collapses each to its parent
#      before the cap; activity is ONE call to the skills `last-active.sh` (main + subagents, each
#      file by its own last timestamped row), CALLED like the helper, never copied. Its partial and
#      unknown results, a failed listing, a failed signal or start read, and a signal read that
#      exits 0 with an empty signal all leave the run INCOMPLETE — none of them is "idle" or "on
#      another prompt".
#
# WHY NOT `grep -c <path> <transcript>`: the scheduled-work hook injects prompt paths as `source:`
# lines (transcript `attachment` rows) before the user types, so every session in the repo
# "mentions" every due prompt. Measured 2026-09-19: the naive grep tagged an unrelated session.
#
# THE DUP RULE, applied here rather than read from the helper's `same_prompt` column: the primary
# is the EARLIEST-started other session on the path; the line fires only when it started
# ≥ $DHX_DUP_LAUNCH_MIN_GAP seconds (600) before now. Same constant, same semantics as the helper's
# `dup:` / `fanout:` split (7 of 9 same-prompt overlaps in a 14-day census were same-minute
# fan-outs). Re-applied locally because on the LAUNCH turn this session may not yet be in the
# helper's set (state.json linkScanPath not yet written; interactive sessions never are), so its
# own row cannot be relied on to carry the classification. Start time: a job's `createdAt`; an
# interactive transcript's first timestamped row.
#
# SELF-EXCLUSION (four layers, any one suffices): a row whose uuid or transcript is this
# session's; a job whose dir is $CLAUDE_JOB_DIR; a job whose state.json sessionId is this
# session's; and the gap rule itself (a self row on the launch turn started seconds ago).
# A `/dhx:vet …` opener is a READER — excluded as a candidate, and a vet-shaped typed prompt
# exits before any lookup.
#
# THE LINE — one JSON object, two channels, two renderings of the same facts (2026-09-26):
#   systemMessage (operator; HP-055 renders it as one attributed line, and it is NOT sent to the API):
#     ⚠ docs/prompts/<file> is already running: job a/220bf73e started 91m ago, active 2m ago
#       (last commit 3e2b879 by that session) — continue anyway, or stop and check /dhx:history alive
#   additionalContext (model; request bytes, so HP-068 binds — absolute America/Chicago stamps, no
#   commit clause):
#     ⚠ docs/prompts/<file> is already running: job a/220bf73e started 2026-09-25 22:12 CDT,
#       last active 2026-09-25 23:40 CDT — continue anyway, or stop and check /dhx:history alive. Surface this…
# The trailer clause resolves the other session's `claude.ai/code/session_…` id from the head of
# its transcript and matches it against `Claude-Session:` trailers on this cwd's last 20 commits;
# absent either, the clause is dropped. It rides the operator line only: its lookup is budget-bounded,
# so its presence depends on invocation timing. The operator decides whether to stop; the model is
# told not to re-merge.
# An INCOMPLETE run (any read above did not finish) emits the operator line ALONE, naming what is
# uncertain — `…started 91m ago, activity unverified — check incomplete, an earlier session may
# exist; continue anyway, or stop and check /dhx:history alive` — and NO model line: the reads that
# did finish would otherwise reach the model naming a different session or time on the same disk
# state (HP-068). Nothing at all when no read established another session (operator ruling 2026-10-16).
#
# OUTPUT CONTRACT: exactly one JSON object on stdout, or nothing — both channels on a complete run,
# `systemMessage` alone on an incomplete one. Every error path exits 0 silently.
# A probe asserts what this EMITS; that CC RENDERS it is HP-055's observation, not this file's.
#
# TEST SEAMS (hermetic; production sets none):
#   DHX_SKIP_DUPLICATE_LAUNCH=1   kill switch
#   DHX_DUP_LAUNCH_HELPER=<path>  row-source helper (default ~/repos/skills/scripts/dhx-history/enumerate-bg-jobs.sh;
#                                 extract-recent-signal.sh and last-active.sh are resolved beside it)
#   DHX_DUP_LAUNCH_ACTIVE=<path>  session-activity reader (default last-active.sh beside the helper)
#   DHX_BG_JOBS_ROOT / DHX_BG_JOBS_NOW   pass through to the helper (fixture jobs root / clock)
#   DHX_DUP_LAUNCH_NOW=<epoch>    this hook's clock for the gap (default DHX_BG_JOBS_NOW, then date)
#   DHX_DUP_LAUNCH_TX_DIR=<dir>   interactive transcript dir (default dirname of .transcript_path)
#   DHX_DUP_LAUNCH_WINDOW_MIN / DHX_DUP_LAUNCH_MIN_GAP / DHX_DUP_LAUNCH_CACHE_DIR
#   DHX_DUP_LAUNCH_BUDGET_MS=<ms>   the whole-lookup deadline (default 4000)
#   DHX_DUP_LAUNCH_RETRY_SECS=<s>   how long an INCOMPLETE evaluation's marker suppresses (600)
#
# Source-of-truth: ~/repos/hooks/dhx/dhx-duplicate-launch.sh
# Symlinked to:    ~/.claude/hooks/dhx-duplicate-launch.sh
set -uo pipefail

# Monotonic-enough wall clock in microseconds from $EPOCHREALTIME, taken before stdin is read so the
# budget counts everything CC's timer counts. A locale with a decimal COMMA renders it `1790381513,755080`
# (probe-session-start-child-timing.sh pins that input), so both separators are accepted; an unset or
# unparseable value falls back to whole seconds from `date`.
_now_us() { local t="${EPOCHREALTIME:-}"
  if [[ "$t" =~ ^([0-9]+)[.,]([0-9]{1,6}) ]]; then local f="${BASH_REMATCH[2]}000000"
    printf '%s' $(( ${BASH_REMATCH[1]} * 1000000 + 10#${f:0:6} ))
  else printf '%s' $(( $(date +%s) * 1000000 )); fi; }
T0_US=$(_now_us)
BUDGET_MS="${DHX_DUP_LAUNCH_BUDGET_MS:-4000}"
[[ "$BUDGET_MS" =~ ^[0-9]+$ ]] || BUDGET_MS=4000
_remaining_ms() { printf '%s' $(( BUDGET_MS - ( $(_now_us) - T0_US ) / 1000 )); }
# `timeout` takes a decimal duration; always emit a `.` separator, whatever the locale.
_ms_to_s() { printf '%d.%03d' $(( $1 / 1000 )) $(( $1 % 1000 )); }

[ "${DHX_SKIP_DUPLICATE_LAUNCH:-0}" = "1" ] && exit 0

INPUT=$(cat)
# Prefix gate on the RAW bytes, before jq: the seam's cost shape. Anything else exits here.
case "$INPUT" in *docs/prompts/*) ;; *) exit 0 ;; esac
command -v jq >/dev/null 2>&1 || exit 0

# One parse for the scalar fields, NUL-framed (the dhx-schedule-prompt.sh shape). NOT `@tsv` +
# `IFS=$'\t' read`: TAB is IFS whitespace, so an EMPTY transcript_path collapsed and every later
# field shifted left — agent_id landed in CWD and a subagent payload ran as a main session
# (docs/decisions.md 2026-09-25 row). A field carrying NUL makes jq error; a failed parse exits.
# The prompt is parsed separately: it CAN contain newlines.
{ IFS= read -r -d '' SESSION_ID; IFS= read -r -d '' TRANSCRIPT; IFS= read -r -d '' CWD; IFS= read -r -d '' AGENT_ID; } < <(printf '%s' "$INPUT" | jq -j '
  def f: (. // "") | tostring | if (explode | index(0)) != null then error("NUL in field") else . end;
  (.session_id | f), "\u0000", (.transcript_path | f), "\u0000", (.cwd | f), "\u0000", (.agent_id | f), "\u0000"' 2>/dev/null) || exit 0
# Subagents fire no UserPromptSubmit (dhx-schedule-prompt.sh, defense in depth). Never slow one.
[ -n "$AGENT_ID" ] && exit 0
PROMPT=$(printf '%s' "$INPUT" | jq -r '.prompt // ""' 2>/dev/null) || exit 0

# A vet-shaped typed prompt is a reader of the handoff, not an executor.
case "$PROMPT" in /dhx:vet*) exit 0 ;; esac
# The handoff this turn names: the first docs/prompts/…\.md path form (the helper's own regex,
# widened to stop at quotes/backticks/angle brackets a prose prompt wraps a path in).
KEY=$(command grep -oE 'docs/prompts/[^[:space:]"'"'"'`<>]*\.md' <<<"$PROMPT" 2>/dev/null | head -1)
[ -n "$KEY" ] || exit 0

# Once per (session, path), with an expiry for evaluations that could not finish. A COMPLETED
# evaluation (every row source answered inside the budget) writes a permanent marker whether or not
# the line fires — a later launcher of the same handoff is the one that needs telling, and it gets
# its own turn. An INCOMPLETE one (helper timed out, failed or absent; transcript scan cut short)
# writes `incomplete <epoch>`, which expires after $DHX_DUP_LAUNCH_RETRY_SECS (600): a later turn
# naming the same path re-checks, at most once per window. Until 2026-09-25 the marker was written
# BEFORE the lookup, so one overloaded turn (helper killed by its own timeout, zero job rows) hid a
# live duplicate for the rest of the session — measured: the hook ran 4.8s and printed nothing while
# job a/1e026510 was executing the named handoff. The incomplete marker is also written FIRST, so a
# SIGKILL from CC's 5s hook timeout (no trap runs) still leaves the expiring form, never nothing.
# An empty marker (the pre-2026-09-25 format) reads as permanent.
CACHE_DIR="${DHX_DUP_LAUNCH_CACHE_DIR:-$HOME/.cache/dhx/duplicate-launch}"
KEY_HASH=$(printf '%s' "$KEY" | md5sum 2>/dev/null | cut -c1-12)
MARK="$CACHE_DIR/${SESSION_ID:-nosession}.${KEY_HASH:-nokey}"
NOW="${DHX_DUP_LAUNCH_NOW:-${DHX_BG_JOBS_NOW:-$(date +%s)}}"
RETRY_SECS="${DHX_DUP_LAUNCH_RETRY_SECS:-600}"
[[ "$RETRY_SECS" =~ ^[0-9]+$ ]] || RETRY_SECS=600
if [ -e "$MARK" ]; then
  _m=$(head -c 64 "$MARK" 2>/dev/null)
  case "$_m" in
    incomplete\ *) _t=${_m#incomplete }; _t=${_t%%[!0-9]*}
                   [[ "$_t" =~ ^[0-9]+$ ]] && [ $(( NOW - _t )) -lt "$RETRY_SECS" ] && exit 0 ;;
    *) exit 0 ;;
  esac
fi
mkdir -p "$CACHE_DIR" 2>/dev/null && printf 'incomplete %s\n' "$NOW" > "$MARK" 2>/dev/null
COMPLETE=1
# Normal exits past this point settle the marker; a SIGKILL leaves the `incomplete` form above.
_settle_marker() { [ "$COMPLETE" = 1 ] && printf 'done\n' > "$MARK" 2>/dev/null; return 0; }
trap _settle_marker EXIT

MIN_GAP="${DHX_DUP_LAUNCH_MIN_GAP:-600}"
[[ "$MIN_GAP" =~ ^[0-9]+$ ]] || MIN_GAP=600
HELPER="${DHX_DUP_LAUNCH_HELPER:-$HOME/repos/skills/scripts/dhx-history/enumerate-bg-jobs.sh}"
SIGNAL="$(dirname "$HELPER")/extract-recent-signal.sh"
LAST_ACTIVE="${DHX_DUP_LAUNCH_ACTIVE:-$(dirname "$HELPER")/last-active.sh}"
JOBS_ROOT="${DHX_BG_JOBS_ROOT:-$HOME/.ccs/instances}"
SELF_JOB_DIR="${CLAUDE_JOB_DIR:-}"; SELF_JOB_DIR="${SELF_JOB_DIR%/}"

# Candidates: start_epoch <TAB> label <TAB> uuid <TAB> transcript <TAB> last_active_epoch (or empty)
#   <TAB> act — `exact` when last_active is an established time (or a job's recorded .updatedAt),
#   `partial` when the reader could only give the newest COMPLETED stamp (shown as unverified)
# last_active is READ from the primary record — the transcript's newest timestamped row, else the
# job's .updatedAt — never the transcript's mtime (untimestamped metadata appends move it; see ROW
# SOURCES 2) and never `NOW - age`: the helper's age column is `helper_now − <its last-activity
# read>`, so subtracting it from this hook's NOW couples two clocks that differ by the helper's
# runtime (HP-068; probe section I3). A job's last activity is read once, for the PRIMARY only
# (below the dup rule).
CANDS=()
SEEN_TX=()

_iso_epoch() { date -d "$1" +%s 2>/dev/null; }
# Split one TAB-framed row into _F, keeping EMPTY fields in place. `mapfile -d` splits on the
# delimiter byte itself; `IFS=$'\t' read` does not — TAB is IFS whitespace, so read collapses an
# empty leading/middle field and shifts the rest left. The row is never re-framed onto another
# byte (a field carrying that byte would then split). The here-string's newline rides the last
# element and is stripped.
_split_tab() { mapfile -t -d $'\t' _F <<<"$1"; _F[-1]=${_F[-1]%$'\n'}; }
# _read_active <budget_ms> <main transcript>... → ONE call to the skills `last-active.sh` (a
# session's last activity: the max over the main transcript and its <uuid>/subagents/agent-*.jsonl,
# each file by its own last timestamped row in file order — never an mtime, HP-072). Called, never
# copied: the rule (tail span, NUL squeeze, torn-line tolerance, the stage-status discipline) is
# that script's, ruled in skills DEC-2026-10-15-history-session-activity-includes-subagents and
# DEC-2026-10-16-last-stamp-batch-failed-stage-credits-nothing-and-last-active-entry. Fills
# LA_RC[i] / LA_EP[i] for input index i: rc 0 exact · 1 no timestamped row anywhere · 2 unknown ·
# 3 partial (the newest COMPLETED stamp while some read did not finish — it can only overstate
# idleness); LA_EP is the epoch for rc 0 and 3. Returns 0 only when the call finished inside the
# budget (`timeout`, so a cut call prints nothing) AND every index got exactly one valid line; an
# index with a missing, duplicated or malformed line stays unset — NOT READ, never idle — and the
# caller marks the run incomplete.
_read_active() {
  local b=$1; shift
  local n=$# out rc row i r e bad=0
  local -A seen=()
  LA_RC=(); LA_EP=()
  [ "$b" -ge 100 ] && [ -f "$LAST_ACTIVE" ] || return 1
  out=$(printf '%s\0' "$@" | timeout "$(_ms_to_s "$b")" bash "$LAST_ACTIVE" 2>/dev/null
        printf '\037%s' "${PIPESTATUS[1]}")
  rc=${out##*$'\037'}; out=${out%$'\037'*}
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    _split_tab "$row"
    i=${_F[0]-}; r=${_F[1]-}; e=${_F[2]-}
    if ! [[ "$i" =~ ^[0-9]+$ ]] || [ "$i" -ge "$n" ]; then bad=1; continue; fi
    if [ -n "${seen[$i]+x}" ]; then unset 'LA_RC[i]' 'LA_EP[i]'; bad=1; continue; fi
    seen[$i]=1
    case "$r" in
      0|3) [[ "$e" =~ ^[0-9]+$ ]] || { bad=1; continue; } ;;
      1|2) e="" ;;
      *) bad=1; continue ;;
    esac
    LA_RC[$i]=$r; LA_EP[$i]=$e
  done <<<"$out"
  [ "$rc" = 0 ] && [ "$bad" = 0 ] && [ "${#seen[@]}" -eq "$n" ]
}

# --- source 1: background jobs, STARTED NOW and read after source 2 ------------------------
# Process substitution, not a temp file: nothing to clean if CC SIGKILLs the hook. `timeout` is
# the remaining budget less a 300ms tail reserve, so the child can never outlive the deadline by
# more than that. Its exit status rides the stream as a final `__DHX_RC__<n>` line. rc 3 is the
# helper's "no jobs directory here" — a complete answer (no rows), not a failure. Residual: rows
# beyond the ~64KB pipe buffer block the helper until read, i.e. until source 2 is done — that is
# several hundred working jobs; the worst case is a timeout, which marks the run incomplete.
HELPER_FD=""
_hb=$(( $(_remaining_ms) - 300 ))
if [ -f "$HELPER" ] && [ "$_hb" -gt 100 ]; then
  exec {HELPER_FD}< <(timeout "$(_ms_to_s "$_hb")" bash "$HELPER" 2>/dev/null; printf '__DHX_RC__%s\n' "$?")
else
  COMPLETE=0
fi

# --- source 2: interactive transcripts beside this session's own (runs concurrently) -------
TX_DIR="${DHX_DUP_LAUNCH_TX_DIR:-}"
[ -z "$TX_DIR" ] && [ -n "$TRANSCRIPT" ] && TX_DIR=$(dirname "$TRANSCRIPT")
WINDOW="${DHX_DUP_LAUNCH_WINDOW_MIN:-120}"
[[ "$WINDOW" =~ ^[0-9]+$ ]] || WINDOW=120
ICANDS=()
LIVE_N=0
if [ -n "$TX_DIR" ] && [ -d "$TX_DIR" ]; then
  if [ ! -f "$SIGNAL" ] || [ ! -f "$LAST_ACTIVE" ]; then COMPLETE=0
  else
    # DISCOVERY counts subagent writes (2026-10-16). A session's subagents write
    # <uuid>/subagents/agent-*.jsonl, never <uuid>.jsonl, so a parent waiting on a busy subagent has
    # a quiet main file; keyed on the main's mtime alone, a parent quiet for over the window was
    # never listed at all (backlog 2026-10-15-duplicate-launch-reads-a-session-waiting-on-a-subagent-as-idle).
    # One `find` lists both, each subagent hit collapses to its PARENT main BEFORE the cap, and a
    # session ranks once by its newest qualifying mtime — so one prolific session cannot take many of
    # the 48 slots. The mtime is still a PREFILTER only: a row is written no later than its file's
    # mtime, so it never drops a live session; liveness is read below. The listing's status is
    # taken from the complete output, never through `| head` (pass-2: a healthy `sort | head -48`
    # exits 0 141 0 — SIGPIPE — so a status check there would mark every turn incomplete). A failed
    # or cut-short listing marks the run incomplete: a partial listing is not an empty directory.
    _fb=$(( $(_remaining_ms) - 800 )); [ "$_fb" -gt 1500 ] && _fb=1500
    CAND_TX=()
    if [ "$_fb" -lt 100 ]; then COMPLETE=0
    else
      _ls=$(timeout "$(_ms_to_s "$_fb")" find "$TX_DIR" -mindepth 1 -maxdepth 3 -name '*.jsonl' -mmin "-$WINDOW" \
              -printf '%T@\t%P\n' 2>/dev/null; printf '\037%s' "$?")
      _lst=${_ls##*$'\037'}; _ls=${_ls%$'\037'*}
      [ "$_lst" = 0 ] || COMPLETE=0
      # COLLAPSE then RANK, each its own budgeted stage with its own status (close review 2026-10-16:
      # the pipeline after `find` ran unbounded, and inside `< <(…)` a failed awk read as an empty
      # candidate set that settled the permanent marker). No `| head`: the top 48 are taken in bash, so
      # no stage exits 141 on a healthy run.
      _cl=""; _rk=""
      _cb=$(( $(_remaining_ms) - 800 ))
      if [ "$_cb" -lt 100 ]; then COMPLETE=0
      else
        _cl=$(timeout "$(_ms_to_s "$_cb")" env LC_ALL=C awk -F'\t' -v d="$TX_DIR" '
                 { k = "" }
                 $2 ~ /^[^\/]+\.jsonl$/ { k = $2 }
                 $2 ~ /^[^\/]+\/subagents\/agent-[^\/]*\.jsonl$/ { k = $2; sub(/\/.*$/, "", k); k = k ".jsonl" }
                 k != "" && (!(k in t) || $1 + 0 > t[k] + 0) { t[k] = $1 }
                 END { for (k in t) printf "%s\t%s/%s\n", t[k], d, k }' <<<"$_ls" 2>/dev/null; printf '\037%s' "$?")
        [ "${_cl##*$'\037'}" = 0 ] || COMPLETE=0; _cl=${_cl%$'\037'*}
        _cb=$(( $(_remaining_ms) - 800 ))
        if [ "$_cb" -lt 100 ]; then COMPLETE=0
        else
          _rk=$(timeout "$(_ms_to_s "$_cb")" env LC_ALL=C sort -t$'\t' -k1,1rn <<<"$_cl" 2>/dev/null; printf '\037%s' "$?")
          [ "${_rk##*$'\037'}" = 0 ] || COMPLETE=0; _rk=${_rk%$'\037'*}
        fi
      fi
      mapfile -t -n 48 _top <<<"$_rk"
      for tx in "${_top[@]}"; do
        tx=${tx#*$'\t'}
        [ -n "$tx" ] && [ -f "$tx" ] || continue
        [ -n "$TRANSCRIPT" ] && [ "$tx" = "$TRANSCRIPT" ] && continue
        [ "$(basename "$tx" .jsonl)" = "$SESSION_ID" ] && continue
        CAND_TX+=("$tx")
      done
    fi
    # LIVENESS from ONE read of every candidate (the skills reader, budgeted; it costs less than the
    # old main-only per-file loop: 64-73 ms for 20 sessions at load 11, 807-1,628 ms at load 108).
    # A reserve stays for the signal reads that follow. Results are walked in rank order and the
    # walk stops at the 13th live session, as before, so a result past that point settles nothing.
    # rc 0 inside the window → live; rc 3 (partial) inside the window → live, but the run is
    # incomplete (a partial value can only overstate idleness, so "live" is sound; its time is not
    # exact); rc 3 outside the window, rc 2 or no valid line → unknown, incomplete; rc 1 → not live.
    if [ "${#CAND_TX[@]}" -gt 0 ]; then
      _read_active $(( $(_remaining_ms) - 900 )) "${CAND_TX[@]}" || COMPLETE=0
      for i in "${!CAND_TX[@]}"; do
        tx=${CAND_TX[$i]}; uuid=$(basename "$tx" .jsonl)
        r=${LA_RC[$i]-}; last=${LA_EP[$i]-}; act=exact
        case "$r" in
          0) [ $(( NOW - last )) -lt $(( WINDOW * 60 )) ] || continue ;;
          3) COMPLETE=0; act=partial
             [ $(( NOW - last )) -lt $(( WINDOW * 60 )) ] || continue ;;
          1) continue ;;
          *) COMPLETE=0; continue ;;
        esac
        LIVE_N=$(( LIVE_N + 1 )); [ "$LIVE_N" -gt 12 ] && break
        _tb=$(( $(_remaining_ms) - 400 ))
        [ "$_tb" -gt 2000 ] && _tb=2000
        if [ "$_tb" -lt 100 ]; then COMPLETE=0; break; fi
        # A failed or cut signal read is UNKNOWN, never "on a different prompt": until 2026-10-16 its
        # status was unread, so a timed-out read settled the permanent marker (pass-1 reproduced it).
        # An empty signal on exit 0 is unknown too (2026-10-17): the reader prints a fallback for a
        # transcript with no prompt, so empty means its output contract broke, not another prompt.
        _sg=$(timeout "$(_ms_to_s "$_tb")" bash "$SIGNAL" --file "$tx" --max-chars 200 --signal-only 2>/dev/null; printf '\037%s' "$?")
        if [ "${_sg##*$'\037'}" != 0 ]; then COMPLETE=0; continue; fi
        sig=$(sed -n 's/^SIGNAL: //p' <<<"${_sg%$'\037'*}" | head -1)
        if [ -z "$sig" ]; then COMPLETE=0; continue; fi
        case "$sig" in /dhx:vet*) continue ;; esac
        case "$sig" in *"$KEY"*) ;; *) continue ;; esac
        # Start = the first timestamped row of the MAIN transcript (the leading last-prompt/mode rows
        # carry none; subagent activity is never the session's start). Read tolerantly — a torn line
        # is skipped, not fatal — and a read or parse failure is unknown, never "no start".
        # Each stage runs under the budget's slice; a cut one exits 124, which no accepted status
        # below contains, so the read is unknown (close review 2026-10-16: it ran unbounded).
        _tb=$(( $(_remaining_ms) - 400 )); [ "$_tb" -gt 1000 ] && _tb=1000
        if [ "$_tb" -lt 100 ]; then COMPLETE=0; break; fi
        _tt=$(_ms_to_s "$_tb")
        _st=$(timeout "$_tt" env --default-signal=PIPE head -n 80 -- "$tx" 2>/dev/null \
                | timeout "$_tt" env --default-signal=PIPE tr -s '\0' '\n' \
                | timeout "$_tt" jq -nRr 'first(inputs | fromjson? | .timestamp? // empty | strings)' 2>/dev/null
              printf '\037%s %s %s' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}" "${PIPESTATUS[2]}")
        start=${_st%$'\037'*}; start=${start%$'\n'}
        # jq's status decides: `first(…)` exits on the first stamp, which can SIGPIPE (141) the head
        # and tr still writing a large row — a healthy read, not a failure (`timeout` passes the 141 on).
        # Both producers run under `env --default-signal=PIPE`: git runs every hook with SIGPIPE ignored
        # and a shell cannot restore it, so an inherited ignore turned that 141 into an EPIPE exit 1,
        # which this whitelist reads as unknown (2026-10-22; probe E9).
        case "${_st##*$'\037'}" in "0 0 0"|"141 0 0"|"0 141 0"|"141 141 0") ;; *) COMPLETE=0; continue ;; esac
        [ -n "$start" ] || continue
        if ! sepoch=$(_iso_epoch "$start"); then COMPLETE=0; continue; fi
        ICANDS+=("$sepoch"$'\t'"session ${uuid:0:8}"$'\t'"$uuid"$'\t'"$tx"$'\t'"$last"$'\t'"$act")
      done
    fi
  fi
fi

# --- source 1, read: rows from the helper started above ------------------------------------
if [ -n "$HELPER_FD" ]; then
  ROWS=$(cat <&"$HELPER_FD" 2>/dev/null); exec {HELPER_FD}<&-
  RC=$(sed -n 's/^__DHX_RC__//p' <<<"$ROWS" | tail -1)
  ROWS=$(command grep -v '^__DHX_RC__' <<<"$ROWS")
  case "$RC" in 0|3) ;; *) COMPLETE=0; ROWS="" ;; esac
  if [ -n "$ROWS" ]; then
    while IFS= read -r _row; do
      _split_tab "$_row"
      lane=${_F[0]-} job=${_F[1]-} uuid=${_F[4]-} tx=${_F[5]-} sig=${_F[10]-}
      [ -n "${job:-}" ] || continue
      [ "$uuid" = "$SESSION_ID" ] && continue
      [ -n "$TRANSCRIPT" ] && [ "$tx" = "$TRANSCRIPT" ] && continue
      case "$sig" in /dhx:vet*) continue ;; esac
      case "$sig" in *"$KEY"*) ;; *) continue ;; esac
      JOB_DIR="$JOBS_ROOT/$lane/jobs/$job"
      [ -n "$SELF_JOB_DIR" ] && [ "$JOB_DIR" = "$SELF_JOB_DIR" ] && continue
      # A job ON THE PATH whose state cannot be read (failed, or cut by the budget) is unknown, never
      # "no such job" (close review 2026-10-16: it was skipped and the run settled complete).
      _jb=$(( $(_remaining_ms) - 300 )); [ "$_jb" -gt 1000 ] && _jb=1000
      if [ "$_jb" -lt 100 ]; then COMPLETE=0; break; fi
      { IFS= read -r -d '' created; IFS= read -r -d '' sid; IFS= read -r -d '' updated; } < <(timeout "$(_ms_to_s "$_jb")" jq -j '
        def f: (. // "") | tostring | if (explode | index(0)) != null then error("NUL in field") else . end;
        (.createdAt | f), "\u0000", (.sessionId | f), "\u0000", (.updatedAt | f), "\u0000"' "$JOB_DIR/state.json" 2>/dev/null) || { COMPLETE=0; continue; }
      [ -n "$created" ] || continue
      [ -n "$SESSION_ID" ] && [ "$sid" = "$SESSION_ID" ] && continue
      cepoch=$(_iso_epoch "$created") || continue
      # .updatedAt here is the FALLBACK; a primary job with a transcript re-reads its last event
      # below. A job's liveness is its state (`working`, the helper's set), not this time.
      last=""
      [ -n "$updated" ] && { last=$(_iso_epoch "$updated") || last=""; }
      CANDS+=("$cepoch"$'\t'"job $lane/$job"$'\t'"$uuid"$'\t'"$tx"$'\t'"$last"$'\t'"exact")
      [ "$tx" != "-" ] && SEEN_TX+=("$tx")
    done <<<"$ROWS"
  fi
fi

# An interactive transcript that is also a job's transcript is counted once, as the job.
for _c in "${ICANDS[@]+"${ICANDS[@]}"}"; do
  _split_tab "$_c"
  skip=0; for s in "${SEEN_TX[@]+"${SEEN_TX[@]}"}"; do [ "$s" = "${_F[3]-}" ] && { skip=1; break; }; done
  [ "$skip" -eq 1 ] || CANDS+=("$_c")
done

[ "${#CANDS[@]}" -gt 0 ] || exit 0

# The primary is the earliest start. Fan-out (primary younger than MIN_GAP) → no line.
PRIMARY=$(printf '%s\n' "${CANDS[@]}" | LC_ALL=C sort -t$'\t' -k1,1n | head -1)
_split_tab "$PRIMARY"
P_START=${_F[0]-} P_LABEL=${_F[1]-} P_UUID=${_F[2]-} P_TX=${_F[3]-} P_LAST=${_F[4]-} P_ACT=${_F[5]-}
[[ "$P_START" =~ ^[0-9]+$ ]] || exit 0
GAP=$(( NOW - P_START ))
# A once-per-state-change clock comparison (HP-068 allows it): the line appears when the gap first
# reaches MIN_GAP and stays; it never re-renders text as the clock moves.
[ "$GAP" -ge "$MIN_GAP" ] || exit 0
# A primary JOB with a transcript: last activity is the SESSION's (main + subagents, one read through
# the skills reader); .updatedAt only when no file holds a timestamped row. A partial, unknown or
# cut-short read leaves the activity UNVERIFIED and the run incomplete — never the .updatedAt
# fallback, which would show a time the read did not establish.
case "$P_LABEL" in job\ *)
  if [ "$P_TX" != "-" ] && [ -f "$P_TX" ]; then
    _tb=$(( $(_remaining_ms) - 200 )); [ "$_tb" -gt 1000 ] && _tb=1000
    if _read_active "$_tb" "$P_TX"; then
      case "${LA_RC[0]}" in
        0) P_LAST=${LA_EP[0]} ;;
        1) ;;
        *) COMPLETE=0; P_ACT=unverified ;;
      esac
    else COMPLETE=0; P_ACT=unverified; fi
  fi ;;
esac
[ "$P_ACT" = exact ] || P_LAST=""
[[ "$P_LAST" =~ ^[0-9]+$ ]] || P_LAST=""

# Minutes below two hours (the incident reads "91m"), hours+minutes above.
_fmt_age() { local s=$1; [ "$s" -lt 0 ] && s=0
  if [ "$s" -lt 7200 ]; then printf '%dm' $(( s / 60 )); else printf '%dh%02dm' $(( s / 3600 )) $(( (s % 3600) / 60 )); fi; }
# Absolute stamps for the MODEL channel. The zone is fixed HERE, not taken from the process: a
# `claude -p` fan-out under `env -i` and an interactive session can carry different TZ, and the
# same epoch must render the same bytes in both (HP-068). A NAMED zone, so CDT/CST follows DST;
# the operator is in US Central time (docs/decisions.md 2026-09-26 row).
_stamp() { TZ=America/Chicago date -d "@$1" "+$2" 2>/dev/null; }

# OPERATOR line: relative ages, read at a glance. systemMessage stays out of the API request
# (measured 2026-09-26, CC 2.1.282 + 2.1.283, docs/hook-patterns.md HP-055), so its clock text
# costs no prompt bytes.
ACTIVE="still active"
[ "$P_ACT" = exact ] || ACTIVE="activity unverified"
if [ -n "$P_LAST" ]; then
  _a=$(( NOW - P_LAST )); [ "$_a" -lt 0 ] && _a=0
  if [ "$_a" -lt 60 ]; then ACTIVE="active now"; else ACTIVE="active $(_fmt_age "$_a") ago"; fi
fi
# MODEL line: a function of the other session's recorded times only. Every stamp carries its date,
# `YYYY-MM-DD HH:MM <abbrev>`, the same day or not (operator ruling 2026-09-26, stamp convergence:
# one convention across the digest, /dhx:schedule and this line; no stamp borrows its neighbour's date).
S_DAY=$(_stamp "$P_START" '%Y-%m-%d'); S_HM=$(_stamp "$P_START" '%H:%M %Z')
M_ACTIVE="still active"
if [ -n "$P_LAST" ]; then
  L_DAY=$(_stamp "$P_LAST" '%Y-%m-%d'); L_HM=$(_stamp "$P_LAST" '%H:%M %Z')
  M_ACTIVE="last active $L_DAY $L_HM"
fi

# Last commit carrying that session's Claude-Session trailer (skip the clause if none).
COMMIT_CLAUSE=""
if [ -n "$CWD" ] && [ -f "$P_TX" ] && [ -d "$CWD" ]; then
  # Display only (the clause is dropped when short of budget, never a liveness answer); both reads bounded.
  SURL=""; _sb=$(( $(_remaining_ms) - 200 )); [ "$_sb" -gt 500 ] && _sb=500
  [ "$_sb" -gt 100 ] && SURL=$(timeout "$(_ms_to_s "$_sb")" head -c 400000 "$P_TX" 2>/dev/null \
    | command grep -oE 'claude\.ai/code/session_[A-Za-z0-9]+' 2>/dev/null | head -1)
  _gb=$(( $(_remaining_ms) - 100 ))
  [ "$_gb" -gt 2000 ] && _gb=2000
  if [ -n "$SURL" ] && [ "$_gb" -gt 100 ]; then
    H=$(timeout "$(_ms_to_s "$_gb")" git -C "$CWD" log --format='%h %(trailers:key=Claude-Session,valueonly)' -20 2>/dev/null \
        | command grep -F "$SURL" 2>/dev/null | head -1 | cut -d' ' -f1)
    [ -n "$H" ] && COMMIT_CLAUSE=" (last commit $H by that session)"
  fi
fi

# INCOMPLETE RUN → OPERATOR LINE ONLY (operator ruling 2026-10-16). Some read did not finish — the
# helper, a listing, a liveness, signal or start read, or the primary's own activity — so another
# session may have started earlier, or this one's activity may be newer than shown. The reads that
# did finish still establish that the named session is running this path, so the operator is told,
# with the uncertainty named; the MODEL is told nothing this turn, because the same files on disk
# would otherwise reach it naming a different session, or a different time, depending on which
# reads finished (HP-068; pass-1 reproduced the session swap). The expiring marker stays, so a later
# turn naming the path re-checks and can give the full two-channel line.
# Its activity is always `activity unverified` here, even when the primary's own read was exact: the
# run as a whole did not finish, and the ruled option marks the activity unverified — a time printed
# beside "check incomplete" reads as established (close review, 2026-10-16).
if [ "$COMPLETE" != 1 ]; then
  LINE="⚠ $KEY is already running: $P_LABEL started $(_fmt_age "$GAP") ago, activity unverified$COMMIT_CLAUSE — check incomplete, an earlier session may exist; continue anyway, or stop and check /dhx:history alive"
  jq -nc --arg m "$LINE" '{systemMessage: $m}' 2>/dev/null
  exit 0
fi
LINE="⚠ $KEY is already running: $P_LABEL started $(_fmt_age "$GAP") ago, $ACTIVE$COMMIT_CLAUSE — continue anyway, or stop and check /dhx:history alive"
# No commit clause here: its lookup is skipped when the budget runs short, so on identical state a
# loaded invocation would drop it and an idle one print it — invocation-timed text (HP-068).
MODEL="⚠ $KEY is already running: $P_LABEL started $S_DAY $S_HM, $M_ACTIVE — continue anyway, or stop and check /dhx:history alive. Surface this to the operator before starting; do not duplicate or re-merge that session's work."

jq -nc --arg m "$LINE" --arg c "$MODEL" \
  '{systemMessage: $m, hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}' 2>/dev/null
exit 0
