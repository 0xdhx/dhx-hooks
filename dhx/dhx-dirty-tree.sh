#!/usr/bin/env bash
# dhx-dirty-tree.sh — SessionStart hook
# Patterns: HP-009, HP-015, HP-080
# Reports uncommitted changes at session start. Read-only, non-blocking.
# Fires once per session. Silent on clean trees.
#
# On the two declared shared working trees (runtime allowlist — there is no
# per-repo hook; this one plugin hook fires in every repo, so scope is a
# runtime gate), the bare count is replaced by dhx-who's per-file attribution
# payload (who holds each dirty file), invoked through a strict fail-open
# wrapper:
#   - hard timeout      DHX_DIRTY_TREE_WHO_TIMEOUT, default 8s. Measured
#                       2026-10-07 (dirty-tree-who.tsv since 2026-09-24): ok
#                       runs p50 ~6.8s, max 7.97s; 234 of 443 runs (53%) hit
#                       the timeout; uncapped cross-repo 16.3s cold / 7.3s warm.
#                       The cost is dhx-who's full transcript-store scan, not
#                       this hook: the budget stays at 8s (docs/decisions.md
#                       2026-10-07 dirty-tree section) and the fix lives in skills
#                       .planning/backlog/2026-10-07-dhx-who-full-transcript-store-scan-dominates-sessionstart-budget.md
#                       Worst-case block is 2x timeout only when the helper
#                       hangs in BOTH the --version probe and the payload run
#   - work budget       DHX_DIRTY_TREE_WHO_BUDGET_MS, default 6000, passed as
#                       dhx-who --budget-ms (skills DEC-2026-09-17 Amendment 7;
#                       cache DEC-2026-10-23 Amendment 3). dhx-who stops its
#                       evidence scan inside the budget, renders unfinished rows
#                       as "attribution pending" and queues a background refresh,
#                       so a cold cache no longer burns the whole 8s kill and
#                       relays nothing. The timeout stays as the backstop. Set
#                       empty to pass no budget (pre-2026-11-20 behaviour)
#   - session-start cap CAP, 2048 bytes for the whole block, guidance included,
#                       passed as dhx-who --max-bytes: dhx-who fits its payload
#                       to it (guidance first, rows while they fit, then a
#                       `› full report: dhx-who --repo …` pointer). The same CAP
#                       is this hook's backstop: a payload over it is DISCARDED
#                       WHOLE rather than truncated. See SESSION-START CAP below
#   - protocol check    `--version` must print exactly WANT_PROTO
#   - shape check       payload must open with "[shared-tree state]"
# Every repo outside the allowlist pays NO helper invocation and no scan (the
# cost boundary the allowlist holds), and every degrade path emits today's
# bare-count line BYTE-IDENTICAL to the pre-enrichment hook.
#
# DEGRADE VOICE — which degrades speak, and why (2026-07-30)
# Fail-open is silent by default: a degrade notice on a fleet hook is noise on
# a path nobody can act on. The test for the exceptions is PERMANENCE — a
# degrade that never self-heals is one somebody must act on, so it says so
# once; a per-run race resolves itself before anyone could act, so it stays
# quiet. The permanence test is the RATIONALE; the set below is the MECHANISM,
# and it is CLOSED. Adding to it takes a fresh ruling, not an appeal to the
# principle.
#   SPEAKS (permanent — bare count + exactly one factual line):
#     - helper exit 3      dhx-who's serialization CANARY: a dead key form must
#                          never render as a clean ownership map
#     - protocol mismatch  `--version` answered with a protocol this hook does
#                          not speak. Nothing self-heals it and the symptom is a
#                          plausible bare count, so the feature can sit dark
#                          indefinitely with no other tell
#     - payload over cap   discards the owner map — the one thing the design
#                          says is NOT re-derivable from `git status`
#   SILENT (transient — bare count only, byte-identical):
#     - helper absent / repo outside allowlist   expected absence, not breakage
#     - `--version` exits nonzero                broken or mid-install helper
#     - timeout                                  ok runs sit just under the
#                                                bound and over half of runs
#                                                exceed it (2026-10-07, fix in
#                                                skills dhx-who), so a notice
#                                                here is the cry-wolf case
#     - zero-byte or malformed payload           indistinguishable from a partial
#                                                write under the F3 skew below
# Both guards that changed had the SAME defect: an `||` fusing a transient
# cause with a permanent one, so the permanent one inherited the silence.
#
# OUTCOME LOG (2026-09-18) — the silent degrades are silent to the SESSION, not
# to the operator. Every allowlisted run appends one TSV line to
# ${XDG_STATE_HOME:-~/.local/state}/dhx/dirty-tree-who.tsv:
#   utc  toplevel  outcome  elapsed_ms  payload_bytes  session_id  budget  pending
# outcome ∈ ok | timeout | canary | exit-N | empty | over-cap | malformed |
#           protocol-mismatch | version-timeout | version-fail | helper-absent
# budget, pending (appended 2026-11-23; rows before that have six columns, and the
# first six never move or change meaning — cross-repo's shipped-trigger evaluator
# reads columns 0 and 2): dhx-who's own report of its work budget, read from the
# `dhx-who stats: ` line it writes to stderr under DHX_WHO_STATS=1 (a contract since
# this date; skills scripts/dhx-history/dhx-who.sh header). outcome stays `ok` for a
# run whose budget expired — a run that rendered rows "attribution pending" is told
# apart by THIS column, never by column 2.
#   budget  ok | expired:<phase> | none (dhx-who ran unbudgeted: its line carries no
#           budget fields, or the stats capture could not be made and the hook passed
#           no budget — see below) | unknown (the payload run started but left no valid
#           line: killed by the timeout — never read, so a late line from the
#           orphaned python cannot land — exited before printing, or a malformed
#           line) | - (no payload run: helper-absent, version-*, protocol-mismatch)
#   pending rows dhx-who classified pending, counted BEFORE the session-start cap
#           (so it can exceed what the session saw); `-` unless budget is ok/expired
# The stats capture is a second temp FILE for the same reason as the payload's (see
# the capture-to-FILE comment below). If it cannot be made, stderr goes to /dev/null and
# that one call runs with NO budget (flag dropped, DHX_WHO_BUDGET_MS cleared), so an `ok`
# row can never hide an expired run whose report was lost: budget reads none, or the run
# meets the timeout (operator ruling 2026-11-23, close review round 1).
# Successes are logged too — a degrade RATE needs its denominator. Why: a timeout
# was the one degrade nobody could count, so "are SessionStart maps going
# missing?" had no answer but a hunch (skills DEC-2026-09-17-dhx-who-attribution-
# by-recorded-change-sets-stage-1, Amendment 1 cost). The log is not a voice:
# stdout stays byte-identical and the DEGRADE VOICE set above is untouched. It is
# fail-open (an unwritable log costs the line, never the output) and rotates to
# .1 past 1 MiB (~10k runs). Hermetic like dhx-who's codex seam: OFF whenever
# DHX_DIRTY_TREE_WHO or _ALLOWLIST is set without DHX_DIRTY_TREE_LOG, so no probe
# writes the real log.
#
# SESSION-START CAP — 2048 bytes, owned HERE and passed to the helper
# (2026-11-21; design note docs/research/2026-11-21-sessionstart-content-and-channels-
# design-note.md § 4a row 3 and § 5 F4; skills DEC-2026-09-17-dhx-who-attribution-by-
# recorded-change-sets-stage-1, Amendment 10). Why 2048: Claude Code shows a hook's
# output over ~10 KB to the model as a "Preview (first 2KB)" (HP-080), so 2 KB is what
# a session received of a large block before this cap. With the watch board and history
# leaving session start, nothing else pushes the dispatcher past 10 KB, so without the
# cap a dirty tree would deliver its whole map (up to the helper's 16384-byte ceiling,
# 14,966 bytes seen in a persisted start). The cap keeps every session at or under
# today's 2 KB. The helper lays the block out as: head line (counts and the recompute
# instruction), the imperative line (do not touch listed files; exclude a live peer's
# files from any pathspec), owner groups in priority order while they fit, the first
# that does not fit shortened to its first rows plus a counted rollup, the rest
# omitted, then one pointer line naming `dhx-who --repo <toplevel>`. A block that fits
# prints exactly as an uncapped run. dhx-who's received-launch stage records only the
# rows the cap kept.
#
# The cap is measured on the EMITTED bytes, the payload plus print()'s newline, which
# is the file this hook stats. Both sides test `> CAP` on that same quantity, so a
# payload of exactly CAP bytes is relayed (fixed producer-side 2026-07-30 for the
# older 16384 ceiling; the same emitted_bytes() reckoning now serves the cap).
#
# The backstop. A well-behaved helper never exceeds the cap (its one exception, a
# hand-edit alarm whose header alone outgrows it, is kept by design), so a trip of the
# over-cap notice below is a helper-side regression, NOT a dirty-tree signal.
# dhx-who keeps its own 16384-byte PAYLOAD_CEILING for runs without --max-bytes (an
# on-demand `dhx-who`, the full report the pointer names); this hook no longer depends
# on that number.
#
# Measured 2026-07-30 against the live helper, uncapped (the per-file cost the cap
# budgets against): 25 dirty files = 2,074 B, 100 = 6,877 B (~66 B/file); with
# provenance on generated files 25 = 5,385 B (215 B/file). Measured 2026-11-21: a
# 107-file fixture tree whose uncapped payload is 15,281 B renders 1,958 B capped
# (skills tests/probe-dhx-who-session-start-cap.sh).
#
# The helper is two files (dhx-who.sh + enumerate-ccs-sessions.sh); --version
# interrogates only the first, so a peer mid-edit can skew them briefly. By
# adjudication this rides the wrapper battery — the failure mode is "bare
# count for a few seconds, silently". Revisit deployment isolation only on a
# real incident where the wrapper degraded because of mid-edit tree state.
#
# Helper contract: ~/repos/skills/.planning/backlog/
#   2026-07-28-dirty-tree-attribution-session-start.md (criterion "Hook
#   boundary and scope") + docs/research/2026-07-28-dirty-tree-attribution-
#   codex-review.md §5 + M5/M6 (same repo).
#
# Suppression: DHX_SKIP_DIRTY_CHECK=1
# Source-of-truth: ~/repos/hooks/dhx/dhx-dirty-tree.sh
# Symlinked to:   ~/.claude/hooks/dhx-dirty-tree.sh
#
# TEST SEAMS (default-preserving; production sets none):
#   DHX_DIRTY_TREE_ALLOWLIST    colon-separated repo toplevels
#                               (default: ~/repos/skills:~/repos/cross-repo)
#   DHX_DIRTY_TREE_WHO          helper path
#                               (default: ~/.claude/dhx-tools/dhx-history/dhx-who.sh)
#   DHX_DIRTY_TREE_WHO_TIMEOUT  seconds (default: 8)
#   DHX_DIRTY_TREE_WHO_BUDGET_MS  milliseconds (default: 6000; set-but-empty = no budget)
#   DHX_DIRTY_TREE_LOG          outcome-log path; set-but-empty = off
#                               (default: see OUTCOME LOG — off under any seam)

# The budget/pending columns carry out this decision (/dhx:discuss mini pre-steer release; a no-op
# here-doc so the record line stands on its own, as the commit-time evidence gate reads it):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-23-presteer-dirty-tree-budget-column-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

set -uo pipefail

# Parse cwd from stdin (graceful — degrades to env var / pwd)
INPUT=$(cat)
CWD=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null)
if [ -z "$CWD" ]; then
  CWD="${CLAUDE_PROJECT_DIR:-.}"
fi

# Must be a git repo
if ! git -C "$CWD" rev-parse --is-inside-work-tree &>/dev/null; then
  exit 0
fi

# Suppression via env var
if [ "${DHX_SKIP_DIRTY_CHECK:-}" = "1" ]; then
  exit 0
fi

# Count changes
STATUS=$(git -C "$CWD" status --porcelain 2>/dev/null)
if [ -z "$STATUS" ]; then
  exit 0
fi

TOTAL=$(echo "$STATUS" | wc -l | tr -d ' ')
UNTRACKED=$(echo "$STATUS" | grep -c '^??' || true)
MODIFIED=$((TOTAL - UNTRACKED))
BARE="Working tree has $TOTAL uncommitted changes ($MODIFIED modified, $UNTRACKED untracked)"

# ---- attribution branch (allowlist-gated, strict fail-open) ----------------
TOPLEVEL=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null || true)
ALLOWLIST="${DHX_DIRTY_TREE_ALLOWLIST:-$HOME/repos/skills:$HOME/repos/cross-repo}"
IN_ALLOWLIST=0
if [ -n "$TOPLEVEL" ]; then
  IFS=':' read -ra ROOTS <<< "$ALLOWLIST"
  for r in "${ROOTS[@]}"; do
    if [ "$TOPLEVEL" = "$r" ]; then IN_ALLOWLIST=1; break; fi
  done
fi
if [ "$IN_ALLOWLIST" != "1" ]; then
  echo "$BARE"
  exit 0
fi

# ---- outcome log (see OUTCOME LOG in the header) --------------------------
if [ -n "${DHX_DIRTY_TREE_LOG+x}" ]; then
  LOG="$DHX_DIRTY_TREE_LOG"
elif [ -n "${DHX_DIRTY_TREE_WHO:-}${DHX_DIRTY_TREE_ALLOWLIST:-}" ]; then
  LOG=""
else
  LOG="${XDG_STATE_HOME:-$HOME/.local/state}/dhx/dirty-tree-who.tsv"
fi
now_us() { local t="${EPOCHREALTIME:-}"; if [ -n "$t" ]; then echo "${t//[.,]/}"; else date +%s%6N; fi; }
T0=$(now_us)
# HP-015: session_id is on SessionStart stdin; own files label "this session"
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null)
# Budget columns: `-` until the payload run starts (see OUTCOME LOG).
BUDGET_COL="-"; PENDING_COL="-"
log_outcome() { # outcome, payload-bytes — fail-open: never touches stdout or rc
  [ -n "$LOG" ] || return 0
  {
    local ms=$(( ($(now_us) - T0) / 1000 ))
    mkdir -p "$(dirname "$LOG")" || return 0
    if [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ]; then
      mv -f "$LOG" "$LOG.1"
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$TOPLEVEL" \
      "$1" "$ms" "${2:-0}" "$SESSION_ID" "$BUDGET_COL" "$PENDING_COL" >> "$LOG"
  } >/dev/null 2>&1
  return 0
}
# Read dhx-who's budget report from the captured stderr into BUDGET_COL/PENDING_COL. The
# record must be the producer's whole shape or it is unknown (skills dhx-who.sh header, the
# DHX_WHO_STATS contract): exactly ONE line starting `dhx-who stats: `, ending in a newline IN
# THE FILE (`read` never yields an unterminated final line, so a record cut off mid-write is not
# a record — grep would add the newline back); space-separated key=value tokens of
# [A-Za-z0-9_.:-]; every key once; expanded/dir_gate_skips/cache_hits integers; and either the
# full budgeted set (budget ok|expired:<phase>, budget_ms/elapsed_ms/pending integers, refresh
# queued|not-queued|none; `ok` only with pending 0) or none of those keys. Unknown extra counters
# are tolerated. `none` also needs the hook to have passed NO budget. `read -r` with an empty IFS
# keeps every byte but the newline and NUL, which it drops silently, so a capture holding any NUL
# is unknown; LC_ALL=C keeps the ranges byte ranges. Bounded at 1 MiB. (Close review rounds 1-3.)
read_budget() { # stats-file, budget-passed (1|0)
  local LC_ALL=C
  BUDGET_COL=unknown; PENDING_COL="-"
  [ -f "$1" ] || return 0
  local size; size=$(stat -c %s "$1" 2>/dev/null || echo 0)
  [ "$size" -le 1048576 ] || return 0
  [ "$(tr -d '\000' < "$1" 2>/dev/null | wc -c)" -eq "$size" ] || return 0
  local line="" l n=0
  while IFS= read -r l; do
    if [[ "$l" == "dhx-who stats: "* ]]; then line="$l"; n=$((n + 1)); fi
  done < "$1" 2>/dev/null
  [ "$n" -eq 1 ] || return 0
  [[ "$line" =~ ^dhx-who\ stats:(\ [a-z_]+=[A-Za-z0-9_.:-]+)+$ ]] || return 0
  local -A kv=()
  local tok key k int='^[0-9]{1,9}$'
  for tok in ${line#dhx-who stats: }; do   # charset above: no glob or IFS byte can occur
    key="${tok%%=*}"
    [ -z "${kv[$key]+x}" ] || return 0
    kv[$key]="${tok#*=}"
  done
  for k in expanded dir_gate_skips cache_hits; do [[ "${kv[$k]-}" =~ $int ]] || return 0; done
  if [ -n "${kv[budget]+x}" ]; then
    for k in budget_ms elapsed_ms pending; do [[ "${kv[$k]-}" =~ $int ]] || return 0; done
    [[ "${kv[refresh]-}" =~ ^(queued|not-queued|none)$ ]] || return 0
    case "${kv[budget]}" in
      ok) [[ "${kv[pending]}" =~ ^0+$ ]] || return 0 ;;
      expired:?*) [[ "${kv[budget]#expired:}" =~ ^[A-Za-z0-9_.-]+$ ]] || return 0 ;;
      *) return 0 ;;
    esac
    BUDGET_COL="${kv[budget]}"; PENDING_COL=$((10#${kv[pending]}))
  else
    for k in budget_ms elapsed_ms pending refresh; do [ -z "${kv[$k]+x}" ] || return 0; done
    [ "${2:-0}" = 1 ] && return 0
    BUDGET_COL=none
  fi
  return 0
}

WHO="${DHX_DIRTY_TREE_WHO:-$HOME/.claude/dhx-tools/dhx-history/dhx-who.sh}"
TIMEOUT_S="${DHX_DIRTY_TREE_WHO_TIMEOUT:-8}"
BUDGET_MS="${DHX_DIRTY_TREE_WHO_BUDGET_MS-6000}"
if [ ! -e "$WHO" ]; then
  log_outcome helper-absent
  echo "$BARE"
  exit 0
fi

# Capture to a FILE, never $( ). `timeout` kills only its direct child; the
# helper's python grandchild survives the kill, and if it held a $( ) pipe the
# hook would block on pipe-EOF past the timeout. A file has no reader to block;
# the orphan writes to an unlinked inode and exits on its own.
TMPOUT=$(mktemp)
trap 'rm -f "$TMPOUT"' EXIT

# Single-source the protocol string and the cap so a notice can never disagree
# with the guard that fired it.
WANT_PROTO="dhx-who protocol 1"
CAP=2048

timeout "$TIMEOUT_S" bash "$WHO" --version > "$TMPOUT" 2>/dev/null
RC=$?
# TRANSIENT: the probe itself failed — timeout, non-executable, mid-install tree
# state. Silent (DEGRADE VOICE above). `timeout` exits 124 when it fired.
if [ "$RC" -ne 0 ]; then
  if [ "$RC" -eq 124 ]; then log_outcome version-timeout; else log_outcome version-fail; fi
  echo "$BARE"
  exit 0
fi
# PERMANENT: the helper answered, with a protocol this hook does not speak.
# `tr -cd` because the helper's stdout is an UNTRUSTED channel and this text
# lands in every session's SessionStart context; head -c bounds the length.
VERSTR=$(head -c 64 "$TMPOUT" | tr -cd '[:print:]')
if [ "$VERSTR" != "$WANT_PROTO" ]; then
  log_outcome protocol-mismatch
  echo "$BARE"
  echo "dhx-who attribution protocol mismatch (helper reports \"$VERSTR\", this hook speaks \"$WANT_PROTO\"); showing bare count until the hook's expected protocol string is updated"
  exit 0
fi

# dhx-who's stderr, for its budget report only (OUTCOME LOG). A FILE like TMPOUT. A failed
# mktemp must never stop the payload run, and must never leave an `ok` row that could hide
# an expired budget: NO CAPTURE, NO BUDGET — the call then runs unbudgeted (flag dropped,
# DHX_WHO_BUDGET_MS cleared), so dhx-who cannot expire and a delivered payload is complete
# (logged `none`); a slow scan meets the timeout instead, as before 2026-11-20. Both calls
# clear an inherited DHX_WHO_BUDGET_MS, so the hook's --budget-ms is the only budget dhx-who
# can have, and `none` (the hook passed none) is true by construction.
STATSF=$(mktemp 2>/dev/null) || STATSF=""
if [ -n "$STATSF" ]; then trap 'rm -f "$TMPOUT" "$STATSF"' EXIT; fi

SELF_ARGS=()
if [ -n "$SESSION_ID" ]; then SELF_ARGS=(--self "$SESSION_ID"); fi
BUDGET_PASSED=0
if [ -n "$BUDGET_MS" ] && [ -n "$STATSF" ]; then SELF_ARGS+=(--budget-ms "$BUDGET_MS"); BUDGET_PASSED=1; fi
SELF_ARGS+=(--max-bytes "$CAP")

: > "$TMPOUT"
if [ -n "$STATSF" ]; then
  DHX_WHO_STATS=1 env -u DHX_WHO_BUDGET_MS timeout "$TIMEOUT_S" bash "$WHO" --repo "$TOPLEVEL" "${SELF_ARGS[@]}" > "$TMPOUT" 2>"$STATSF"
  RC=$?
  if [ "$RC" -eq 124 ]; then BUDGET_COL=unknown; PENDING_COL="-"; else read_budget "$STATSF" "$BUDGET_PASSED"; fi
else
  env -u DHX_WHO_BUDGET_MS timeout "$TIMEOUT_S" bash "$WHO" --repo "$TOPLEVEL" "${SELF_ARGS[@]}" > "$TMPOUT" 2>/dev/null
  RC=$?
  if [ "$RC" -eq 124 ]; then BUDGET_COL=unknown; else BUDGET_COL=none; fi
  PENDING_COL="-"
fi

if [ "$RC" -eq 3 ]; then
  # dhx-who's serialization canary — the one loud degrade (see header)
  log_outcome canary
  echo "$BARE"
  echo "dhx-who attribution canary failed (helper exit 3: tool-input serialization drift); showing bare count until dhx-who's key form is updated"
  exit 0
fi
if [ "$RC" -ne 0 ]; then
  if [ "$RC" -eq 124 ]; then log_outcome timeout; else log_outcome "exit-$RC"; fi
  echo "$BARE"
  exit 0
fi

SIZE=$(stat -c %s "$TMPOUT" 2>/dev/null || echo 0)
# TRANSIENT: nothing, or a partial write under the F3 two-file skew. Silent.
if [ "$SIZE" -eq 0 ]; then
  log_outcome empty
  echo "$BARE"
  exit 0
fi
# PERMANENT: a whole payload this hook refuses to relay. Persists while the tree
# stays this dirty, and what it drops is the non-re-derivable owner map.
if [ "$SIZE" -gt "$CAP" ]; then
  log_outcome over-cap "$SIZE"
  echo "$BARE"
  echo "dhx-who attribution payload over cap ($SIZE bytes vs $CAP limit; discarded whole, not truncated); showing bare count"
  exit 0
fi

case "$(head -c 19 "$TMPOUT")" in
  "[shared-tree state]") log_outcome ok "$SIZE"; cat "$TMPOUT" ;;
  *) log_outcome malformed "$SIZE"; echo "$BARE" ;;
esac
exit 0
