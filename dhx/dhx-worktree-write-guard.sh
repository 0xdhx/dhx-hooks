#!/usr/bin/env bash
# dhx-worktree-write-guard.sh — PreToolUse hook (Edit|Write|MultiEdit matcher)
# Patterns: HP-003, HP-007, HP-009, HP-066
#
# Blocks Edit/Write/MultiEdit calls whose file_path, once symlinks are resolved,
# escapes the enclosing Claude Code managed worktree when cwd is inside one.
# Protects against the silent-write-to-main-repo class of issue
# anthropics/claude-code #36182. Two scratch roots pass, also resolved — /tmp and
# this session's job dir (2026-09-25; see the "Scratch roots" block below).
#
# ════════════════════════════════════════════════════════════════════════════
# SCOPE (HP-003 reframe, 2026-04-21): fires for parent AND subagent writes.
# ════════════════════════════════════════════════════════════════════════════
# PreToolUse:Write and PreToolUse:Edit propagate from Agent subprocesses to
# parent-registered hooks — subagent tool calls carry `agent_id`/`agent_type`
# in stdin and the subagent's worktree as `cwd`. The subagent leak vector
# reported in #36182 (Edit calls inside an isolation="worktree" agent writing
# to main-repo absolute paths) is therefore CAUGHT by this hook for Write and
# Edit. MultiEdit coverage is moot under current CC 2.1.112 — the tool is
# absent from both parent and general-purpose subagent tool surfaces per
# HP-003 campaign 2026-04-21, so the matcher is dormant until CC restores
# the tool. Matcher retained; no live invocations to observe.
#
# Audit decision 2026-04-21: parent+subagent uniform enforcement — a subagent
# write that escapes its worktree is the same violation as a top-level one.
# Neither context gets a relaxation; the hook does NOT branch on agent_id.
#
# Companion hooks retain independent value:
#   dhx/dhx-agent-leak-snapshot.sh  (PreToolUse:Agent, HP-011) — snapshots
#   dhx/dhx-agent-leak-check.sh     (PostToolUse:Agent, HP-011) — diffs
#   dhx/dhx-worktree-bash-guard.sh  (PreToolUse:Bash) — shell-fallback vector
# They cover tool classes outside Write|Edit|MultiEdit (Bash shell fallback,
# cp/mv/rsync, etc.) that this hook's matcher cannot see.
#
# This hook catches:
#   - user's own top-level Edit/Write/MultiEdit with cwd inside a worktree
#   - inline Skill (e.g. gsd-fast) writes that escape the worktree
#   - subagent Edit/Write inside isolation="worktree" dispatches (#36182)
#   - subagent MultiEdit (matcher dormant per HP-003 campaign 2026-04-21
#     — MultiEdit tool absent from current CC 2.1.112 invocable set)
#
# Prior art: @yurukusa's 2026-03-30 comment on #36182 proposed a git rev-parse
# --git-dir / --git-common-dir based detection. This implementation finds the
# worktree from the cwd string instead (no git spawn; we only care about
# CC-managed worktrees under .claude/worktrees/), then compares CANONICAL paths —
# the 2026-04-19 design's `realpath -m`, restored 2026-09-25 after a lexical
# prefix let symlinks out (see "Inside the worktree" below).

set -euo pipefail

INPUT=$(cat)

if ! command -v jq >/dev/null 2>&1; then exit 0; fi

# Single jq pass, NUL-framed — NOT `@tsv` + `IFS=$'\t' read`. TAB is IFS *whitespace*, so
# `read` collapsed an EMPTY `.cwd` and shifted the file path into CWD, leaving FILE empty.
# Here that was verdict-NEUTRAL, measured (docs/decisions.md 2026-09-25 row): with no cwd the
# guard has nothing to anchor a deny on, so both bindings reached the same allow. The parse is
# fixed so it stays honest, not because it misfired. NUL follows every field, so an empty one
# still has its delimiter. A NUL INSIDE a field is escaped to the two characters `\0` — exactly how
# `@tsv` rendered it — NOT rejected as the non-guard parses do: rejecting empties both fields,
# which ALLOWS, and the old parse DENIED a worktree cwd carrying one (probe [14]). A guard does
# not loosen, even on input no kernel path can produce; both values are compared, never keyed.
{ IFS= read -r -d '' CWD; IFS= read -r -d '' FILE; } < <(jq -j '
  def f: (. // "") | tostring | gsub("\u0000"; "\\0");
  (.cwd | f), "\u0000", (.tool_input.file_path | f), "\u0000"' <<<"$INPUT" 2>/dev/null) || { CWD=""; FILE=""; }

# Fast exit: not in a CC-managed worktree
[[ "$CWD" == *".claude/worktrees/"* ]] || exit 0

# No file_path (some tool variants pass different shapes) — let through
[[ -n "$FILE" ]] || exit 0

# Derive worktree root: everything up through the agent-ID segment. A bash regex, greedy like the
# `sed` it replaced (one fork fewer); on a cwd containing a newline it keeps the root, where the
# line-oriented sed kept the tail of the second line too.
if [[ "$CWD" =~ ^(.*\.claude/worktrees/[^/]+) ]]; then WT_ROOT=${BASH_REMATCH[1]}; else WT_ROOT=$CWD; fi

# --- Inside the worktree → OK, decided on RESOLVED paths (2026-09-25) ---
# The allow used to be lexical, `[[ $FILE == $WT_ROOT/* ]]`, and a symlink inside a worktree carried
# a write wherever it pointed. Measured on CC 2.1.282 through a headless `claude -p`, this guard
# loaded: Write and Edit via `<wt>/link/…` (link -> the repo) changed the main checkout, and an Edit
# of a FINAL-component symlink wrote through it ([45], [46]). So both paths are canonicalized with
# one `realpath -m` and compared ([47] keeps a link that stays inside allowed). Faster than the
# lexical version it replaces: 4.0-4.3 vs 4.9 ms per allow (300 calls x2, 2026-09-25), because the
# `echo | sed` above cost more than this one fork. A hard link inside the worktree is not a leak:
# CC writes temp + rename, which breaks the link (measured the same day).
# Input shapes. CC 2.1.282 hands hooks an absolute, lexically normalized path — `~` expanded, `..`
# collapsed, a relative path joined to cwd (`backfillObservableInput`; hook stdin captured live
# 2026-09-25 against raw `sub/rel.txt`, `…/sub/../dd.txt`, `~/.cache/…`). The guard does not rely
# on it: a relative path is joined to cwd ([48]), a leading `~` is expanded ([50]), and a `..`
# component that survives is refused outright ([49]) — seeing one means CC's normalization
# regressed, and resolving it physically could disagree with the lexical write CC then makes
# (`<wt>/link/../../x`, found by the pre-steer review).
# If the worktree root, its `.claude/worktrees` or its `.claude` is itself a symlink, nothing counts
# as inside: a root aliased onto the main checkout would otherwise admit all of it ([51]). None is
# on this host (2026-09-25). realpath failing is a deny, never an exit. A symlink LOOP is not a
# failure: `realpath -m` stops resolving and returns the rest as written, which may read as inside,
# and the kernel refuses the same chain (ELOOP), so the write cannot land anywhere.
[[ "$FILE" == "~" || "$FILE" == "~/"* ]] && FILE="$HOME${FILE:1}"
[[ "$FILE" == /* ]] || FILE="$CWD/$FILE"
REAL=""
DOTDOT=0
[[ "/$FILE/" == */../* ]] && DOTDOT=1
WT_LINKED=0
[[ -L "$WT_ROOT" || -L "${WT_ROOT%/*}" || -L "${WT_ROOT%/*/*}" ]] && WT_LINKED=1
if [[ "$DOTDOT" == 0 ]]; then
  mapfile -d '' -t RP < <(realpath -m -z -- "$WT_ROOT" "$FILE" 2>/dev/null)
  if [[ ${#RP[@]} -eq 2 && "${RP[0]}" == /* && "${RP[1]}" == /* ]]; then
    REAL=${RP[1]}
    [[ "$WT_LINKED" == 0 && "$REAL" == "${RP[0]}"/* ]] && exit 0
  fi
fi

# --- Scratch roots: /tmp and THIS session's job dir (2026-09-25, operator ruling) ---
# 136 of this guard's 141 false denies in 90 days were worktree agents writing scratch files
# (private report 2026-09-25-guard-false-positive-census fix 3). Those two roots are not the leak
# #36182 is about, so they pass — but only after canonicalizing, because every lexical version
# of this allowance was broken by an adversarial pass before it shipped:
#   - `realpath -m` FIRST: a /tmp symlink aliased onto the main repo, and a `/tmp/../` path,
#     both resolve out of /tmp and fall through to the deny (probe [19], [20]).
#   - realpath failing is a DENY, never an exit: under `set -e` a bare failing assignment exits
#     1, and exit 1 does not block (HP-009) — the `if` form keeps it errexit-exempt ([23]).
#   - an EXISTING target with more than one hard link is refused: /tmp and $HOME share one
#     filesystem on this host, so a scratch-path hardlink onto a repo file is reachable, and
#     realpath keeps the scratch name ([21]). Static case only; a link created between this
#     check and the write is a race this hook cannot close.
#   - the job dir is the one whose state.json names hook STDIN's session_id as the job's LIVE id,
#     `(.resumeSessionId // .sessionId)` — never $CLAUDE_JOB_DIR, which is settable to anything
#     including the main checkout ([18]). NOT the dir NAME: a job dir is named after the BIRTH id
#     (`jobs/<first 8 of sessionId>`), and STDIN carries the LIVE id, which moves on /clear, on
#     /branch and rewind, on an in-session /resume, and on a resume that mints a new id (never on
#     /compact in 2.1.282). 85 of 193 job dirs on this host had rotated away from their name
#     (2026-09-25, `resumeSessionId != sessionId` over ~/.ccs/instances/*/jobs/*/state.json), and
#     the name-keyed version false-denied every one of them ([26]). CC 2.1.282 rewrites the field
#     at once only on /clear; /branch, rewind and /resume switch the id without touching it, and
#     the per-turn state classifier records it later — on the turn's first assistant message, or
#     only at turn end while the job is `blocked` (HP-066). Live id only, not "either id": the
#     birth id after a rotation is a dead conversation, and admitting it would outlive the job's
#     own addressing ([27]).
#   - FORK-LINEAGE fallback, for the window before the classifier records a /branch or rewind
#     (captured 2026-09-25: the next Write was denied; the latest rotation of 45 of 88 rotated job
#     dirs here was a fork). Only when no state.json names the stdin id: the job dir named by
#     $CLAUDE_JOB_DIR is admitted iff it is a direct child of <config>/jobs with a regular
#     state.json AND that state.json's live id appears as a `forkedFrom` parent in the session's
#     OWN transcript (stdin transcript_path, canonical, directly under <config>/projects/<slug>/,
#     named <stdin id>.jsonl). Neither input admits alone: the variable is settable ([18]), and a
#     lineage names a conversation, not a job — a branch of another job's conversation stays
#     denied ([36]); a nested `claude` that inherited the variable has no such parent ([35]).
#     Any record's own `forkedFrom` counts, no ordering assumption: a branch of a branch carries
#     its grandparent's marker first (7 of 35 fork transcripts here carry two parents) ([34]); the
#     same bytes nested inside a record do not ([43]).
#     Hardening: session_id must be a full UUID; state.json must be a regular file, not a
#     symlink ([29]); an id found only in another field (fork parents, intent text) does not
#     count — grep -F prefilters, jq decides ([28]); the dir must canonicalize to a DIRECT child
#     of <config>/jobs ([30]). A state.json the session edits can only widen admission into
#     that same dir, which it could already write.
# $HOME, sibling repos and other sessions' job dirs stay denied ([16], [22]).
SESSION_ID=$(jq -r '.session_id // ""' <<<"$INPUT" 2>/dev/null || true)
# One resolution feeds the admission AND the deny text, so the message names exactly what the
# verdict used. Lazy: only a write outside the worktree and outside /tmp pays for it (~4 ms over
# 59 state files, measured 2026-09-25).
JOB_DIRS=()
JOBS_RESOLVED=0
LINEAGE_TRIED=0
LINEAGE_DIR=""
LINEAGE_JD=""
LINEAGE_LIVE=""
# One line per fallback run in <config>/dhx-state/write-guard-lineage.jsonl (2026-09-25): an admit
# proves CC still lags after /branch; a `none` names the check that stopped it, so a CC change to
# forkedFrom, stdin transcript_path or $CLAUDE_JOB_DIR shows up by step. Built and appended inside
# ONE error-absorbing group: under `set -e` a failed jq, mkdir or append must never exit 1 (hook exit
# 1 does not block). Only a regular file or an absent path is written; a FIFO would block the open
# ([56]). DHX_WRITE_GUARD_LINEAGE_LOG overrides the path (the .inactive observer's replay uses
# /dev/null, which the regular-file check skips).
lineage_log() {  # $1 = admit|none, $2 = step
  { local log line in_job=false
    log=${DHX_WRITE_GUARD_LINEAGE_LOG:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/dhx-state/write-guard-lineage.jsonl}
    [[ -n "$LINEAGE_JD" && "$REAL" == "$LINEAGE_JD"/* ]] && in_job=true
    line=$(jq -cn --arg ts "$(date -u +%FT%T.%3NZ)" --arg cc "${AI_AGENT:-}" --arg o "$1" --arg st "$2" \
      --arg sid "$SESSION_ID" --arg job "${CLAUDE_JOB_DIR:-}" --arg live "$LINEAGE_LIVE" --argjson in "$in_job" \
      '{ts:$ts, cc:$cc, outcome:$o, step:$st, session_id:$sid, job:$job, live_id:$live, target_in_job:$in}') \
      && mkdir -p -- "${log%/*}" \
      && [[ ! -L "$log" ]] && { [[ ! -e "$log" ]] || [[ -f "$log" ]]; } \
      && printf '%s\n' "$line" >> "$log"
  } 2>/dev/null || true
}
resolve_job_dirs() {
  [[ "$JOBS_RESOLVED" == 1 ]] && return 0
  JOBS_RESOLVED=1
  [[ "$SESSION_ID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || return 0
  local cfg_jobs state d
  cfg_jobs=$(realpath -e -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/jobs" 2>/dev/null || true)
  [[ -n "$cfg_jobs" ]] || return 0
  while IFS= read -r -d '' state; do
    [[ -f "$state" && ! -L "$state" ]] || continue
    jq -e --arg s "$SESSION_ID" '(.resumeSessionId // .sessionId) == $s' "$state" >/dev/null 2>&1 || continue
    if d=$(realpath -e -- "${state%/state.json}" 2>/dev/null) && [[ "$d" == "$cfg_jobs"/* && "${d#"$cfg_jobs"/}" != */* ]]; then
      JOB_DIRS+=("$d")
    fi
  done < <(grep -l -Z -F -- "$SESSION_ID" "$cfg_jobs"/*/state.json 2>/dev/null)
  [[ ${#JOB_DIRS[@]} -eq 0 && -n "${CLAUDE_JOB_DIR:-}" ]] || return 0
  # Fork-lineage fallback (see the block comment above). Every step fails toward "no dir".
  LINEAGE_TRIED=1
  local live tp tpr projects rel jrc=0
  d=$(realpath -e -- "$CLAUDE_JOB_DIR" 2>/dev/null) || { lineage_log none jobdir-missing; return 0; }
  [[ "$d" == "$cfg_jobs"/* && "${d#"$cfg_jobs"/}" != */* ]] || { lineage_log none jobdir-outside-jobs; return 0; }
  LINEAGE_JD=$d
  state="$d/state.json"
  [[ -f "$state" && ! -L "$state" ]] || { lineage_log none state-not-regular; return 0; }
  live=$(jq -r '(.resumeSessionId // .sessionId) // ""' "$state" 2>/dev/null) || { lineage_log none state-parse; return 0; }
  [[ "$live" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || { lineage_log none live-id; return 0; }
  LINEAGE_LIVE=$live
  tp=$(jq -r '.transcript_path // ""' <<<"$INPUT" 2>/dev/null) || tp=""
  [[ -n "$tp" ]] || { lineage_log none transcript-path; return 0; }
  projects=$(realpath -e -- "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" 2>/dev/null) || { lineage_log none projects-root; return 0; }
  tpr=$(realpath -e -- "$tp" 2>/dev/null) || { lineage_log none transcript-missing; return 0; }
  rel=${tpr#"$projects"/}
  [[ "$tpr" == "$projects"/* && "$rel" == */"$SESSION_ID.jsonl" && "${rel%/*}" != */* && -f "$tpr" ]] || { lineage_log none transcript-location; return 0; }
  # The match must be a RECORD's own top-level `forkedFrom`, not the same bytes nested inside one
  # (a tool result can carry a structured object that says anything) ([43]). grep -F only narrows
  # the lines jq has to parse; jq decides. Process substitution, not a pipe: under pipefail, grep's
  # SIGPIPE when jq's `any` stops early would turn every hit into a failure.
  # jq -e exits 1 on a clean miss (no candidate, or none is a record's own forkedFrom) and 2+ when
  # a candidate line does not parse: logged apart, since a changed transcript format is exactly what
  # the log exists to catch ([55]).
  jq -n -e --arg l "$live" 'any(inputs; (.forkedFrom | objects | .sessionId) == $l)' \
    < <(grep -F -- "\"forkedFrom\":{\"sessionId\":\"$live\"" "$tpr" 2>/dev/null) >/dev/null 2>&1 || jrc=$?
  if [[ "$jrc" != 0 ]]; then
    if [[ "$jrc" == 1 ]]; then lineage_log none no-fork-parent; else lineage_log none transcript-parse; fi
    return 0
  fi
  JOB_DIRS+=("$d"); LINEAGE_DIR=$d
  lineage_log admit ok
  return 0
}
if [[ "$REAL" == /* ]]; then
  SCRATCH_OK=0
  [[ "$REAL" == /tmp/* ]] && SCRATCH_OK=1
  if [[ "$SCRATCH_OK" == 0 ]]; then
    resolve_job_dirs
    for JD in "${JOB_DIRS[@]}"; do
      [[ "$REAL" == "$JD"/* ]] && { SCRATCH_OK=1; break; }
    done
  fi
  if [[ "$SCRATCH_OK" == 1 ]]; then
    LINKS=$(stat -c %h -- "$REAL" 2>/dev/null || echo 1)
    [[ "$LINKS" == 1 ]] && exit 0
  fi
fi

# INVARIANT: fires for parent AND subagent Write|Edit calls (HP-003 verified
# 2026-04-21). Uniform enforcement intended — a subagent escape is the same
# violation as a top-level escape. Do NOT add an agent_id short-circuit.
# File outside worktree → BLOCK
# --- D-03: structured fail-closed deny (parity with dhx-worktree-bash-guard.sh) ---
# CC processes JSON only on exit 0; a non-zero exit AFTER emitting deny-JSON is the
# fail-open trap. Emit-then-exit-0 inside the `if` condition (errexit-exempt); fall
# CLOSED to exit 2 if the emit fails (still hard-blocks). Nothing runs between a
# successful printf and exit 0.
# The reason names what the guard RESOLVED, not the rule: on 2026-09-25 a deny that promised
# "$CLAUDE_JOB_DIR" (never read) hid a resolution that had come out empty.
resolve_job_dirs
if [[ "$SESSION_ID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then SID_SHOW="${SESSION_ID:0:8}"; else SID_SHOW="none"; fi
JOB_SHOW="none"
[[ ${#JOB_DIRS[@]} -gt 0 && -z "$LINEAGE_DIR" ]] && JOB_SHOW="${JOB_DIRS[*]}"
# The fallback's own result, only when it ran: `none` there means no job's recorded id is a fork
# parent of this session (or the job dir failed a check), not that the lookup was skipped.
[[ "$LINEAGE_TRIED" == 1 ]] && JOB_SHOW="$JOB_SHOW; fork lineage: ${LINEAGE_DIR:-none}"
# The reason names what the path RESOLVED to when that differs from what was asked, and drops the
# "use a worktree-rooted path" advice when a symlink is the reason: every spelling through the link
# gets the same deny ([52]). The extra `realpath -s` runs on the deny path only, and reads
# `-z` like the resolution above: a `$( )` capture stripped a trailing newline, so a plain
# target named `x<LF>` compared unequal to its own REAL and was labelled a symlink ([60]).
_LEX=""
IFS= read -r -d '' _LEX < <(realpath -m -s -z -- "$FILE" 2>/dev/null) || _LEX=""
RESOLVED=""
ADVICE="use a worktree-rooted absolute path or a cwd-relative path."
if [[ "$DOTDOT" == 1 ]]; then
  RESOLVED=" (contains a '..' component; CC normalizes those away before hooks run, so one arriving here is refused, not resolved)"
elif [[ -z "$REAL" ]]; then
  RESOLVED=" (could not be resolved)"
elif [[ "$REAL" != "$_LEX" ]]; then
  RESOLVED=" (goes through a symlink and resolves to $REAL)"
  ADVICE="the symlink leads out of the worktree, so no spelling through it is allowed; edit the real target from a session rooted in its own repo."
fi
[[ "$WT_LINKED" == 1 ]] && RESOLVED="$RESOLVED (the worktree root, its .claude/worktrees or its .claude is a symlink, so nothing counts as inside the worktree)"
REASON="Worktree-leak guard: Edit/Write file_path escapes the worktree boundary (issue #36182). cwd=$CWD file_path=$FILE$RESOLVED worktree=$WT_ROOT — $ADVICE Scratch writes may go to /tmp or this session's job dir; job dir resolved from hook stdin session_id=$SID_SHOW via <config>/jobs/*/state.json (live id): $JOB_SHOW. The worktree, /tmp and the job dir are all checked after resolving symlinks, and a scratch target with a second hard link is refused."
if DENY_JSON=$(jq -cn --arg r "$REASON" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' 2>/dev/null) \
   && printf '%s\n' "$DENY_JSON"; then
  exit 0
fi
echo "BLOCKED (fallback): worktree-leak write-guard could not emit structured deny; hard-blocking." >&2
exit 2
