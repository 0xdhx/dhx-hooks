#!/usr/bin/env bash
# dhx-test-gate.sh — Stop hook
# Patterns: HP-001, HP-002, HP-009, HP-020, HP-028, HP-045, HP-051, HP-059, HP-075, HP-076
# Blocks task completion if tests fail. Dual-guard prevents infinite loops.
#
# Block channel (2026-10-03): stdout {"decision":"block","reason":…} at exit 0
# (block_stop), never stderr + exit 2 — CC 2.1.288 downgrades a Stop exit 2
# whose stderr says "No such file"/"can't open" to non-blocking (HP-075).
# Verification target (2026-10-03): the checkout this turn's writes landed in,
# not CLAUDE_PROJECT_DIR, which stays the launch dir across EnterWorktree
# (HP-076) — see the `# --- Verification target` block.
#
# Cgroup wrap (2026-05-03): when systemd-run + active user@.service are
# present, the test runner is wrapped in `systemd-run --user --scope` with
# MemoryMax + MemorySwapMax=0 (cgroup OOM kill → 137 when the scope's main
# process is the kernel's victim, else 143 — see HP-045) and
# RuntimeMaxSec (SIGTERM at runtime cap → exit 143). Both fail open via the
# exit-code cascade so resource-exhausted gates don't block Stop. Falls back
# to bare invocation when host preconditions are absent. Plugin manifest's
# timeout: 300 stays as defense-in-depth.
#
# Logging is OPT-IN and the opt-in carries an obligation. The hook writes
# $CLAUDE_PROJECT_DIR/.claude/hooks/logs/test-gate.log only when that directory
# already exists; it never creates the directory and never writes a project's
# ignore rules. A project that opts in MUST gitignore `.claude/hooks/logs/`
# itself — otherwise the log shows as `??` in every `git status` there
# (measured 2026-09-20: sigil was the one live offender; forgefinder, alembic
# and statforge each carry their own rule). The log is self-capping: see
# LOG_MAX_BYTES / LOG_KEEP_LINES below.
#
# Per-project config: .claude/test-gate.json (all keys optional):
#   { "enabled": true,
#     "target": "tests/test_unit",
#     "memory_max": "4G",
#     "runtime_max_sec": 60,
#     "sweep": true }
#   `target` semantics (2026-05-29): a directory → the gate runs from that
#   dir's pytest rootdir (cd <rootdir> && pytest <rel-target>); a file /
#   node-id / glob → appended as a path arg with cwd = repo root.
#   `sweep` (2026-10-14, pytest only): false = the project accepts sampling — a
#   stop whose writes map to tests runs just those, and says so.
#
# pytest verdicts (2026-10-14): the tests named after this turn's writes run
# first, then the whole scope in the budget left (ONE deadline per stop, kept
# under the hook's own 300 s timeout); a failure the run record saw blocks even
# after a budget kill or an exit 0, and every stop that did not fully verify
# (killed, nothing ran, stopped early, sampled, observer off, an ambiguous
# record, writes the run cannot cover or never ran) carries one systemMessage
# notice. See `# --- pytest: selected tests, then the sweep`.
#
# Opt-out cascade (highest precedence first):
#   1. DHX_SKIP_TEST_GATE=1 env
#   2. .claude/skip-test-gate sentinel
#   3. .claude/test-gate.json {"enabled": false}
#
# Phase-aware skip (post-source-flag, pre-runner): defers the gate when the
# project's .planning/STATE.md shows mid-execute AND a HEAD-reachable PLAN.md
# contracts intentional RED commits AND HEAD is not the GREEN-flip commit.
# Fail-soft: any check error → run the gate normally.
#
# Guard 1: stop_hook_active boolean (official API — true on second+ firing)
# Guard 2: file-based counter keyed by session_id (handles edge cases where
#          stop_hook_active resets unexpectedly: compaction, crashes, #9602)
#
# Companion: dhx-source-write-flag.sh (PostToolUse) sets a dirty flag when
# source files are written. No flag = no source changes = skip tests.
#
# Test runner detection: cascade. Config files → project type indicators →
# subdir/monorepo config discovery → ambient tools → generic fallbacks. Fails
# open if no runner found. The ambient pytest run (no pytest config anywhere)
# skips the paths git ignores, and subdir discovery skips gitignored configs —
# see the `# --- Ambient pytest` block. The JS step runs the repo's declared package manager
# (resolve_js_package_manager; fails open with a systemMessage if it is not on
# PATH). Produces a TEST_RUNNER_ARGV array (no `eval`) that
# run_runner() composes with the cgroup prefix + optional target + extra args,
# invoked from RUN_CWD (pytest's rootdir for subdir layouts — see the
# 2026-05-29 subdir-layout decisions row).
#
# Interpreter: own .venv → a session checkout's .venv (the lane the session sits
# in or was launched from) → the primary checkout's .venv (git linked worktrees,
# with an editable-root PYTHONPATH remap) → bare python. Resolved just before
# runner detection — see the `# --- Resolve Python` block and the 2026-09-29 and
# 2026-11-03 decisions rows.

set -uo pipefail

# --- Own directory (before any cd; follows the ~/.claude/hooks symlink) ---
# The gate cd's into the project further down. Taken after that cd, a dirname
# of a RELATIVE invocation (`bash dhx/dhx-test-gate.sh`, scripts-reference's
# manual dry-run) resolved against the project, the cgroup cap lib was not
# found, and the runner ran UNCAPPED with no trace (found 2026-10-03).
# readlink -f lands on the real script in ~/repos/hooks/dhx/, so the lib loads
# beside it whether invoked via the symlink, a relative path or a worktree.
_SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")")
_SELF_DIR=$(cd "$_SELF_DIR" 2>/dev/null && pwd) || _SELF_DIR=""

# --- Temp directory (Windows-portable) ---
# Hoisted above the logging block on purpose: log()'s rotation writes its
# staging file here, and log() is CALLED before the old assignment site (the
# jq-missing WARN below), where `set -u` would abort on an unset $_TMPDIR.
# One resolution site, used by both the rotation and COUNTER_FILE.
_TMPDIR="${TMPDIR:-${TEMP:-/tmp}}"

# --- Logging (optional — only if project has .claude/hooks/logs/) ---
# Self-capping: the log is an unbounded append otherwise, and it was — measured
# 2026-09-20, forgefinder had reached 1.38 MB over ~14.9k firings. Before each
# append, a log over LOG_MAX_BYTES is rewritten to its last LOG_KEEP_LINES
# lines. Same shape as the manual hooks.log recipe in docs/troubleshooting.md.
# Every step is fail-soft: a failed stat, tail or mv leaves the log untouched
# and the append proceeds — this hook's contract is to not block Stop, and a
# logging problem must never become a gate problem. The threshold is BYTES and
# the retention is LINES, so the headroom is a ratio, not a guarantee: 2000
# lines measured 188-198 KB against the 256 KB cap on the live logs. If a
# future log line grows enough to push that past the cap, rotation runs on
# every firing — the file stays capped and retains 2000 lines either way, only
# the frequency moves. Rotation is in-place (no .1 generation): history beyond
# the last 2000 lines is dropped, deliberately.
LOG_DIR="${CLAUDE_PROJECT_DIR:-.}/.claude/hooks/logs"
LOG_MAX_BYTES=262144
LOG_KEEP_LINES=2000
if [ -d "$LOG_DIR" ]; then
  LOG_FILE="$LOG_DIR/test-gate.log"
  log() {
    local _size _stage
    _size=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
    if [ "$_size" -gt "$LOG_MAX_BYTES" ] 2>/dev/null; then
      _stage="$_TMPDIR/dhx-test-gate-rotate.$$"
      if tail -n "$LOG_KEEP_LINES" "$LOG_FILE" > "$_stage" 2>/dev/null; then
        mv -f "$_stage" "$LOG_FILE" 2>/dev/null || rm -f "$_stage"
      else
        rm -f "$_stage"
      fi
    fi
    echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $1" >> "$LOG_FILE"
  }
else
  log() { :; }
fi

# --- Project dir: resolved below, after input parse (# --- Verification target) ---
# The interpreter resolves later still, just before runner detection.

# --- Parse input ---
INPUT=$(cat)

if ! command -v jq &>/dev/null; then
  log "WARN: jq not found, allowing stop (fail open)"
  exit 0
fi

STOP_ACTIVE=$(echo "$INPUT" | jq -r '.stop_hook_active // false')
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"')

# --- Counter file (_TMPDIR resolved above the logging block) ---
COUNTER_FILE="$_TMPDIR/claude-stop-${SESSION_ID}.count"

log "Stop hook fired. session=$SESSION_ID stop_hook_active=$STOP_ACTIVE"

# --- Verification target (write-located, 2026-10-03) ---
# CLAUDE_PROJECT_DIR is fixed at launch, but a session moves: EnterWorktree
# switches it into a linked worktree mid-session. Keyed on the launch dir, the
# gate ran `pytest --last-failed` in the PRIMARY against main's stale cache
# while the session worked in the worktree (barca 2026-10-03: 18 red on main,
# the same tests green in the worktree). The target is the checkout this turn's
# source writes landed in — dhx-source-write-flag.sh appends each written path
# to the session flag. Every rule is scoped to checkouts sharing the launch
# dir's git common dir (worktrees of one repo); a non-git launch dir keeps
# CLAUDE_PROJECT_DIR unchanged.
#   - writes in one checkout → that checkout
#   - writes in several → the one holding the session cwd (stdin .cwd), else
#     the last-written; the rest are named in an advisory (TARGET_NOTE)
#   - an empty flag (pre-2026-10-03 producer, probes) → the stdin cwd's checkout
#   - writes only outside the repo → nothing to verify here, allow stop
#   - the launch dir's offset inside its checkout (a subproject session)
#     carries over. A counterpart that is missing, or resolves outside the
#     target checkout (a symlink back into the primary), is UNRESOLVED →
#     advisory, allow stop. Never fall back to the target's root (a different
#     project and policy) or to the launch checkout (the original bug).
# Stdin .cwd is the session's CURRENT cwd: CC builds it with the same call
# that stamps transcript entries' cwd (2.1.288). The opt-in log stays at the
# launch dir (LOG_DIR above). Outcomes act after the source flag is consumed.
LAUNCH_DIR="${CLAUDE_PROJECT_DIR:-.}"
PROJECT_DIR="$LAUNCH_DIR"
SOURCE_FLAG="$_TMPDIR/claude-source-dirty-${SESSION_ID}.flag"
TARGET_OUTCOME="launch"   # launch | retarget | foreign | unresolved
TARGET_NOTE=""
TARGET_MSG=""
# This turn's written paths (absolute) and the checkout each landed in; WRITTEN
# keeps those in the verified checkout — the pytest branch selects from them.
_W_PATHS=(); _W_TOPS=(); WRITTEN=()

# _checkout_of PATH — print the checkout toplevel holding PATH (its nearest
# existing ancestor: a written file's dir can be gone by Stop) when that
# checkout belongs to the launch repo; fail otherwise.
_checkout_of() {
  local d="$1" c
  while [ -n "$d" ] && [ ! -d "$d" ]; do
    [ "$d" = "${d%/*}" ] && return 1
    d="${d%/*}"
  done
  [ -n "$d" ] || return 1
  c=$(git -C "$d" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  [ "$c" = "$_L_COMMON" ] || return 1
  git -C "$d" rev-parse --show-toplevel 2>/dev/null
}

_L_COMMON=$(git -C "$LAUNCH_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || _L_COMMON=""
if [ -n "$_L_COMMON" ]; then
  _L_TOP=$(git -C "$LAUNCH_DIR" rev-parse --show-toplevel 2>/dev/null)
  _L_PFX=$(git -C "$LAUNCH_DIR" rev-parse --show-prefix 2>/dev/null)
  _CWD=$(jq -r '.cwd // empty' <<< "$INPUT" 2>/dev/null)
  _CWD_TOP=""
  [ -n "$_CWD" ] && _CWD_TOP=$(_checkout_of "$_CWD")
  _TOPS=()        # written checkouts, deduped, ordered by LAST write
  _SAW_PATH=0
  if [ -s "$SOURCE_FLAG" ]; then
    # Records are NUL-PREFIXED (dhx-source-write-flag.sh, 2026-10-07): a path may
    # hold a newline, never a NUL. The text before the first NUL is the legacy
    # newline-delimited format (a producer from before the upgrade, probes),
    # split on newlines; every record after a NUL is one path, byte-exact.
    _RECS=()
    _seg0=1
    while IFS= read -r -d '' _r || [ -n "$_r" ]; do
      if [ "$_seg0" = 1 ]; then
        _seg0=0
        while IFS= read -r _l; do _RECS+=("$_l"); done <<< "$_r"
      else
        _RECS+=("$_r")
      fi
    done < "$SOURCE_FLAG"
    for _p in "${_RECS[@]}"; do
      [ -n "$_p" ] || continue
      _SAW_PATH=1
      case "$_p" in /*) ;; *) _p="${_CWD:-$LAUNCH_DIR}/$_p" ;; esac
      _t=$(_checkout_of "${_p%/*}") || continue
      _W_PATHS+=("$_p"); _W_TOPS+=("$_t")
      _keep=()
      for _k in "${_TOPS[@]}"; do [ "$_k" = "$_t" ] || _keep+=("$_k"); done
      _TOPS=("${_keep[@]}" "$_t")
    done
  fi
  _TARGET=""
  if [ "${#_TOPS[@]}" -gt 0 ]; then
    _TARGET="${_TOPS[${#_TOPS[@]}-1]}"
    for _k in "${_TOPS[@]}"; do [ "$_k" = "$_CWD_TOP" ] && _TARGET="$_k"; done
    for _k in "${_TOPS[@]}"; do
      [ "$_k" = "$_TARGET" ] || TARGET_NOTE="${TARGET_NOTE:+$TARGET_NOTE, }$_k"
    done
  elif [ "$_SAW_PATH" = 1 ]; then
    TARGET_OUTCOME="foreign"
  elif [ -n "$_CWD_TOP" ]; then
    _TARGET="$_CWD_TOP"
  fi
  if [ -n "$_TARGET" ] && [ "$_TARGET" != "$_L_TOP" ]; then
    _cand="$_TARGET${_L_PFX:+/${_L_PFX%/}}"
    _real=$(realpath -e -- "$_cand" 2>/dev/null) || _real=""
    _rtop=""
    [ -d "$_real" ] && _rtop=$(git -C "$_real" rev-parse --show-toplevel 2>/dev/null)
    if [ -n "$_rtop" ] && [ "$_rtop" = "$(realpath -e -- "$_TARGET" 2>/dev/null)" ]; then
      PROJECT_DIR="$_real"
      TARGET_OUTCOME="retarget"
    else
      TARGET_OUTCOME="unresolved"
      TARGET_MSG="[stop-hook] Skipping test-gate: this turn wrote to $_TARGET, but the session's project dir (${_L_PFX%/}) has no counterpart inside that checkout (missing, or a symlink out of it). Run its tests there by hand."
    fi
  fi
  _i=0
  while [ "$_i" -lt "${#_W_PATHS[@]}" ]; do
    [ "${_W_TOPS[$_i]}" = "${_TARGET:-$_L_TOP}" ] && WRITTEN+=("${_W_PATHS[$_i]}")
    _i=$((_i + 1))
  done
  log "Target: outcome=$TARGET_OUTCOME project_dir=$PROJECT_DIR cwd=${_CWD:-<none>} written_checkouts=${#_TOPS[@]}${TARGET_NOTE:+ unverified=$TARGET_NOTE}"
fi

# The exit advisory — ONE systemMessage object (two objects on one stdout would
# not parse), emitted on exit unless a JSON object already went to stdout.
# Two parts, either may be empty:
#   - GATE_NOTICE: what this run did not verify (2026-10-14) — a run the budget
#     stopped with no failure recorded, a run that executed no test, a sampled
#     stop, written files the run cannot cover. Reasons join with "; ".
#   - the sibling checkouts this turn also wrote to (armed just before the runner
#     fires). block_stop folds that one into its reason instead.
JSON_EMITTED=0
TARGET_NOTE_ARMED=0
GATE_NOTICE=""
GATE_HINT=""
FLAG_TAKEN=0
VERIFYING=0   # 1 from the first runner of a stop until its verdict
_notice() { GATE_NOTICE="${GATE_NOTICE:+$GATE_NOTICE; }$1"; }
_emit_target_note() {
  local msg=""
  rm -f "$_TMPDIR/dhx-test-gate-obs.$$".* 2>/dev/null
  if [ "$FLAG_TAKEN" = 1 ] && [ "$VERIFYING" = 0 ]; then rm -f "$SOURCE_FLAG"; fi
  [ "$JSON_EMITTED" = 0 ] || return 0
  if [ -n "$GATE_NOTICE" ]; then
    msg="[stop-hook] test-gate did not fully verify this turn: $GATE_NOTICE. Allowing stop.${GATE_HINT:+ $GATE_HINT}"
  fi
  if [ "$TARGET_NOTE_ARMED" = 1 ] && [ -n "$TARGET_NOTE" ]; then
    if [ -n "$GATE_NOTICE" ]; then
      msg="${msg:+$msg }[stop-hook] test-gate ran only in $PROJECT_DIR; this turn also wrote to: $TARGET_NOTE (not verified)."
    else
      msg="${msg:+$msg }[stop-hook] test-gate verified $PROJECT_DIR only; this turn also wrote to: $TARGET_NOTE (not verified)."
    fi
  fi
  if [ -n "$msg" ]; then
    jq -nc --arg msg "$msg" '{systemMessage:$msg}'
  fi
}
trap '_emit_target_note' EXIT

# --- Opt-out cascade (env → sentinel → JSON config) ---
if [ "${DHX_SKIP_TEST_GATE:-}" = "1" ]; then
  log "DHX_SKIP_TEST_GATE=1 → allowing stop"
  rm -f "$COUNTER_FILE"
  exit 0
fi

if [ -f "$PROJECT_DIR/.claude/skip-test-gate" ]; then
  log ".claude/skip-test-gate sentinel present → allowing stop"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# --- Per-project config (target, memory cap, runtime cap) ---
TEST_TARGET=""
# Initialized explicitly: read later as `[ "$MEM_FROM_CFG" = 1 ]`, and an INHERITED
# environment variable of that name would otherwise activate the DHX-7c clamp with
# no config present (found in post-implementation review, 2026-08-11).
MEM_FROM_CFG=0
TEST_BUDGET_MEM="${DHX_TEST_GATE_MEM:-4G}"
TEST_BUDGET_TIME="${DHX_TEST_GATE_RUNTIME:-60}"
SWEEP=1
CFG="$PROJECT_DIR/.claude/test-gate.json"
if [ -f "$CFG" ]; then
  # NOTE: read `.enabled` directly — `jq '.enabled // true'` is wrong because
  # jq's `//` operator treats `false` as null and falls through to the default.
  # We need to distinguish "absent" (default true) from "explicitly false."
  CFG_ENABLED=$(jq -r '.enabled' "$CFG" 2>/dev/null)
  if [ "$CFG_ENABLED" = "false" ]; then
    log ".claude/test-gate.json .enabled=false → allowing stop"
    rm -f "$COUNTER_FILE"
    exit 0
  fi
  CFG_TARGET=$(jq -r '.target // ""' "$CFG" 2>/dev/null)
  CFG_MEM=$(jq -r --arg fb "$TEST_BUDGET_MEM" '.memory_max // $fb' "$CFG" 2>/dev/null)
  CFG_TIME=$(jq -r --argjson fb "$TEST_BUDGET_TIME" '.runtime_max_sec // $fb' "$CFG" 2>/dev/null)
  # Presence is read SEPARATELY from the value, and keys on the field being a
  # USABLE STRING — not merely present-and-non-null. `.memory_max // $fb` falls back
  # to the env, so CFG_MEM is non-empty whenever the file exists; keying the DHX-7c
  # clamp off CFG_MEM alone would clamp a TRUSTED `DHX_TEST_GATE_MEM` merely because
  # an unrelated test-gate.json was present. And `has() and != null` is not enough
  # either: `{"memory_max": false}` satisfies it while jq's `//` substitutes the
  # trusted env into CFG_MEM — clamping 16G to 8G on a config that set no memory at
  # all. Type-check matches the interceptor's `if type == "string"` reader.
  CFG_MEM_PRESENT=$(jq -r 'if (.memory_max | type) == "string" then "1" else "0" end' \
                      "$CFG" 2>/dev/null)
  # `"sweep": false` — the project accepts sampling: a pytest stop whose writes
  # map to tests runs only those (announced as sampled). Read `.sweep` directly
  # for the same `//`-eats-false reason as `.enabled` above.
  [ "$(jq -r '.sweep' "$CFG" 2>/dev/null)" = "false" ] && SWEEP=0
  [ -n "$CFG_TARGET" ] && TEST_TARGET="$CFG_TARGET"
  [ -n "$CFG_MEM" ]    && { TEST_BUDGET_MEM="$CFG_MEM"
                            [ "$CFG_MEM_PRESENT" = "1" ] && MEM_FROM_CFG=1; }
  [ -n "$CFG_TIME" ]   && TEST_BUDGET_TIME="$CFG_TIME"
fi

# --- Guard 1: official boolean ---
if [ "$STOP_ACTIVE" = "true" ]; then
  log "stop_hook_active=true → allowing stop (primary guard)"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# --- Guard 2: file-based counter ---
# The file exists only between a block and the next firing: block_stop writes
# it, every allow path removes it. It used to be written HERE, before the run —
# so a gate the hook's own 300 s timeout killed mid-run left it behind, and the
# next stop allowed silently on "Counter=2" with a fresh failing test in the
# tree (2026-10-14 review, reproduced). Same loop guard, written only on a block.
COUNT=$(cat "$COUNTER_FILE" 2>/dev/null || echo "0")
if [ "$COUNT" -ge 1 ] 2>/dev/null; then
  log "Counter=$COUNT: this session's last firing blocked → allowing stop (secondary guard)"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# --- Skip if no source files written this turn (SOURCE_FLAG set at the target block) ---
if [ ! -f "$SOURCE_FLAG" ]; then
  log "No source files written this turn → skipping tests"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# Flag exists → source was written. It is consumed when the gate exits with a
# verdict (the EXIT trap, _emit_target_note), never mid-verification: a gate
# killed between its first runner and its verdict keeps it, so the next stop
# still runs the tests this turn's writes owe (SIGTERM runs the trap with
# VERIFYING=1 — between the selection and the sweep too; SIGKILL runs nothing).
FLAG_TAKEN=1
log "Source files written this turn → running tests"

# --- Verification-target outcomes (resolved at # --- Verification target) ---
case "$TARGET_OUTCOME" in
  foreign)
    log "Every write this turn is outside $_L_TOP's repo → nothing to verify here, allowing stop"
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
  unresolved)
    log "Verification target unresolved → advisory, allowing stop"
    jq -nc --arg msg "$TARGET_MSG" '{systemMessage:$msg}'
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
esac

# --- Phase-aware skip: defer gate during intentional-RED phase windows ---
# When a multi-plan phase is mid-execute and a HEAD-reachable PLAN.md
# contracts intentional RED commits (D-05(v) bisectable RED→GREEN), the Stop
# hook fires between Wave-1 RED and Wave-2 GREEN-flip and reports
# RED-by-design tests as failures. Skip when ALL THREE conditions hold; the
# user's `/dhx:test {phase}` is the structured verification path. Defense-in-
# depth alongside any plan-side `it.fails()`-style convention.
#
# Fail-soft: any check that errors → don't skip → run the gate normally. The
# skip path must NOT be more trusted than the alarm path.
PHASE_SKIP_REASON=""
PHASE_SKIP_PHASE=""
STATE_FILE="$PROJECT_DIR/.planning/STATE.md"
if [ -f "$STATE_FILE" ] && \
   grep -qiE '^status:[[:space:]]*executing' "$STATE_FILE" 2>/dev/null; then
  # HEAD-reachable PLAN.md walk. `git log -50` narrows search; sort -u dedupes
  # plans modified across multiple commits. Any pipeline error → empty list.
  PLAN_FILES=$(cd "$PROJECT_DIR" 2>/dev/null && \
    git log -50 --pretty=format: --name-only 2>/dev/null \
      | grep -E '^\.planning/phases/.+/.+-PLAN\.md$' | sort -u || true)
  if [ -n "$PLAN_FILES" ]; then
    while IFS= read -r plan; do
      [ -z "$plan" ] && continue
      plan_content=$(cd "$PROJECT_DIR" 2>/dev/null && git show "HEAD:$plan" 2>/dev/null) || continue
      if grep -qE '(RED|D-05\(v\)|intentional.*failure|expected.*failure|bisectable)' <<< "$plan_content" 2>/dev/null; then
        PHASE_SKIP_PHASE=$(echo "$plan" | sed -nE 's|.*/phases/([^/]+)/.*|\1|p')
        PHASE_SKIP_REASON="phase contracts intentional RED at $plan"
        break
      fi
    done <<< "$PLAN_FILES"
  fi
  # Override: if HEAD's commit subject names GREEN/flip, the user wants the
  # gate to run and verify the flip — clear the skip reason.
  if [ -n "$PHASE_SKIP_REASON" ]; then
    HEAD_MSG=$(cd "$PROJECT_DIR" 2>/dev/null && git log -1 --format=%s HEAD 2>/dev/null) || HEAD_MSG=""
    if grep -qiE '\b(green|flip)\b|\(GREEN\)' <<< "$HEAD_MSG" 2>/dev/null; then
      log "Phase-aware: HEAD subject names GREEN/flip ('$HEAD_MSG') → running gate"
      PHASE_SKIP_REASON=""
    fi
  fi
fi

if [ -n "$PHASE_SKIP_REASON" ]; then
  PHASE_DISPLAY="${PHASE_SKIP_PHASE:-the active phase}"
  SKIP_MSG="[stop-hook] Skipping test-gate: $PHASE_SKIP_REASON. Re-run /dhx:test $PHASE_DISPLAY for verification."
  log "Phase-aware skip: $PHASE_SKIP_REASON (phase=$PHASE_DISPLAY)"
  # Stop schema rejects hookSpecificOutput (validator allows it only for
  # Pre/PostToolUse/UserPromptSubmit/PostToolBatch). systemMessage is the
  # universal top-level advisory channel and matches the non-blocking,
  # exit-0 intent of this skip path.
  jq -nc --arg msg "$SKIP_MSG" '{systemMessage:$msg}'
  rm -f "$COUNTER_FILE"
  exit 0
fi

# --- Detect test runner (cascade → TEST_RUNNER_ARGV array) ---
cd "$PROJECT_DIR" || exit 0

# --- Resolve Python (venv-aware, cross-platform, worktree-aware, run-folder-aware) ---
# The interpreter is chosen for the folder the tests run from (RUN_CWD), not only
# the session's checkout root. `resolve_python DIR` sets PYTHON / PYTHON_TIER and
# logs the tier; every call first restores the PYTHONPATH the session inherited
# (set vs unset kept), so a remap made for an earlier pick never leaks into the
# next. First executable wins; each candidate checks the Windows
# `Scripts/python.exe` twin before `bin/python`.
#   DIR = the checkout root (PROJECT_DIR):
#     1. its own .venv
#     2. in a git linked worktree without one: <primary>/<offset>/.venv, plus the
#        editable-root remap. Primary = <git-common-dir>/.., accepted only when the
#        common dir is named `.git`: above a bare repo or a --separate-git-dir
#        gitdir sits some other directory, whose .venv belongs to something else.
#        <offset> = the folder's --show-prefix inside its worktree.
#     3. bare `python` — CI, venv-less repos, and any git failure (fail open).
#   DIR = a sub-folder of it (a discovered pytest rootdir or a `target` dir):
#     a. DIR's own .venv, when DIR is an independent project (it carries its own
#        uv.lock / poetry.lock / pdm.lock / Pipfile.lock) or the root has none.
#        A uv workspace member never has its own lockfile (measured 2026-11-03:
#        `uv lock` run in a member writes only the workspace root's), so a stray
#        member .venv never outranks the workspace's.
#     b. independent DIR in a linked worktree: the primary's same-folder .venv,
#        before the worktree's root .venv, which belongs to something else.
#     c. the checkout root's own .venv.
#     d. the primary's same-folder .venv, then tier 2 for the session's folder,
#        then bare python.
#   A DIR whose resolved path is not inside the checkout (`..`, a symlink out)
#   is resolved as the checkout root. A borrow needs DIR and PROJECT_DIR to share
#   one worktree top, so a nested repository borrows nothing.
# Session checkouts (2026-11-03): immediately before EVERY primary borrow above,
# at that borrow's offset and boundary, the gate tries the same .venv in a
# checkout the session itself sits in — the stdin-cwd checkout, then the launch
# checkout (CLAUDE_PROJECT_DIR stays the launch dir across EnterWorktree,
# HP-076). That is how an executor worktree with no .venv, branched from a lane
# that has one, runs under the lane's environment rather than the primary's
# (statforge 2026-11-03). A candidate is skipped when it is the target, the
# primary (its own tier follows), or nested inside the target (its editable
# roots would all sit under the target, so the remap would keep the candidate's
# source — a wrong green). Every relative order above holds. When neither
# session checkout has one (the session sits in the target itself), the sibling
# worktree whose merge-base with the target is fewest commits behind its HEAD
# answers (`ancestor worktree .venv`; 2026-11-03 close review); two different
# interpreters at that distance borrow nothing, and a failing run says so.
# Every borrow logs a dependency-file comparison (pyproject.toml + the four
# lockfiles, from the run folder up to the checkout root, owner vs target); a
# failing run whose files differ names them in the block, neutrally — the
# comparison never changes a verdict. Residual: a child process started with
# `-I` or a scrubbed environment ignores PYTHONPATH and imports the owner's
# editable source (.planning/backlog/2026-11-03-test-gate-child-processes-import-
# the-borrowed-venv-owners-source.md).
# The borrowing tiers remap editable roots. A primary venv's editable installs
# point at the PRIMARY's source: flat layouts survive (`python -m` puts cwd
# first), but a src layout imports the primary's src/ and reports the primary's
# result as the worktree's (measured 2026-09-29, ttsfilter). So every root the
# borrowed interpreter imports from inside the primary — sys.path entries and
# setuptools finder MAPPING dirs — is mapped to its worktree counterpart and,
# where that exists, prepended to PYTHONPATH.
# Called below every early exit, so its spawns run only when tests do, and again
# at cascade step 7 when discovery moves the run folder. See docs/decisions.md
# 2026-09-29 and 2026-11-03 rows.

: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-03-presteer-test-gate-rootdir-venv-evidence/presteer-release-1.json
presteer-evidence: reports/2026-11-03-presteer-test-gate-session-venv-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

# _venv_python DIR — echo DIR's venv interpreter (Windows twin first); 1 if none.
_venv_python() {
  if [ -x "$1/.venv/Scripts/python.exe" ]; then printf '%s\n' "$1/.venv/Scripts/python.exe"
  elif [ -x "$1/.venv/bin/python" ]; then printf '%s\n' "$1/.venv/bin/python"
  else return 1
  fi
}

# argv: <worktree toplevel> <owner toplevel>... Prints the worktree counterparts
# of the interpreter's owner-rooted import roots (each owner's .venv and its own
# prefix excluded), joined with os.pathsep (so a Windows interpreter gets `;`). A
# root under several owners (a lane nested in the primary) maps from the most
# specific one. Any failure prints nothing.
read -r -d '' _REMAP_PY <<'PY'
import ast, glob, os, re, site, sys
norm = lambda p: os.path.normcase(os.path.realpath(p))
wt = norm(sys.argv[1])
owners = sorted({norm(p) for p in sys.argv[2:]}, key=len, reverse=True)
# The interpreter's own install prefix is never a source root: a borrowed
# <primary>/<sub>/.venv would otherwise map its site-packages to the worktree.
venvs = [os.path.join(o, ".venv") for o in owners] + [norm(sys.prefix)]
def under(p, root):
    return p == root or p.startswith(root + os.sep)
roots = [p for p in sys.path if p]
try:
    sps = list(site.getsitepackages()) + [site.getusersitepackages()]
except Exception:
    sps = []
for sp in sps:
    for f in glob.glob(os.path.join(sp, "__editable__*finder.py")):
        try:
            with open(f, encoding="utf-8") as fh:
                m = re.search(r"^MAPPING[^=]*=\s*(\{.*?\})\s*$", fh.read(), re.S | re.M)
            roots += [os.path.dirname(v) for v in ast.literal_eval(m.group(1)).values()]
        except Exception:
            pass
out = []
for r in roots:
    r = norm(r)
    if under(r, wt) or any(under(r, v) for v in venvs):
        continue
    own = next((o for o in owners if under(r, o)), None)
    if own is None:
        continue
    c = os.path.normpath(os.path.join(wt, os.path.relpath(r, own)))
    if os.path.isdir(c) and c not in out:
        out.append(c)
print(os.pathsep.join(out))
PY

_TG_PP_SET=${PYTHONPATH+x}
_TG_PP_ORIG=${PYTHONPATH-}

# _restore_pythonpath — PYTHONPATH exactly as the session inherited it.
_restore_pythonpath() {
  if [ -n "$_TG_PP_SET" ]; then export PYTHONPATH="$_TG_PP_ORIG"; else unset PYTHONPATH; fi
}

# _has_own_lockfile DIR — DIR declares itself an independent project.
_has_own_lockfile() {
  [ -f "$1/uv.lock" ] || [ -f "$1/poetry.lock" ] || [ -f "$1/pdm.lock" ] || [ -f "$1/Pipfile.lock" ]
}

# _primary_venv DIR [SESSION_TOP] — when DIR sits in a git linked worktree whose
# primary has a .venv at DIR's offset, set _BORROW_PY / _BORROW_PRIMARY /
# _BORROW_WT and return 0. With SESSION_TOP given (even empty), DIR's worktree
# top must equal it. Sets globals, so call it directly, never inside $( ).
_primary_venv() {
  local lines=() common top prefix prim
  mapfile -t lines < <(git -C "$1" rev-parse --path-format=absolute \
                         --git-common-dir --show-toplevel --show-prefix 2>/dev/null)
  common="${lines[0]-}"; top="${lines[1]-}"; prefix="${lines[2]-}"; prefix="${prefix%/}"
  [ "${common##*/}" = ".git" ] && [ -n "$top" ] || return 1
  prim="${common%/*}"
  [ "$prim" != "$top" ] || return 1
  if [ $# -ge 2 ] && [ "$top" != "$2" ]; then return 1; fi
  _BORROW_PY=$(_venv_python "$prim${prefix:+/$prefix}") || return 1
  _BORROW_PRIMARY="$prim"; _BORROW_WT="$top"; _BORROW_OWNERS=("$prim"); _BORROW_KIND="primary"
}

# _session_venv DIR [SESSION_TOP] — _primary_venv's twin for the checkouts the
# session sits in: the stdin-cwd checkout (_CWD_TOP), then the launch checkout
# (_L_TOP), each with a .venv at DIR's offset. Same guards as _primary_venv (a
# linked worktree, a `.git` common dir, SESSION_TOP boundary); a candidate is
# skipped when it is the target, the primary, nested inside the target, or of
# another repository. Sets _BORROW_* (owners: the candidate, then the primary,
# whose editables a lane venv may also carry) and _BORROW_SRC; call directly.
_session_venv() {
  local lines=() common top prefix prim rprim rtop c rc src
  mapfile -t lines < <(git -C "$1" rev-parse --path-format=absolute \
                         --git-common-dir --show-toplevel --show-prefix 2>/dev/null)
  common="${lines[0]-}"; top="${lines[1]-}"; prefix="${lines[2]-}"; prefix="${prefix%/}"
  [ "${common##*/}" = ".git" ] && [ -n "$top" ] || return 1
  prim="${common%/*}"
  [ "$prim" != "$top" ] || return 1
  if [ $# -ge 2 ] && [ "$top" != "$2" ]; then return 1; fi
  rtop=$(realpath -e -- "$top" 2>/dev/null) || return 1
  rprim=$(realpath -e -- "$prim" 2>/dev/null) || rprim="$prim"
  for src in cwd launch; do
    if [ "$src" = cwd ]; then c="${_CWD_TOP:-}"
    else c="${_L_TOP:-}"; [ "$c" = "${_CWD_TOP:-}" ] && continue
    fi
    [ -n "$c" ] || continue
    rc=$(realpath -e -- "$c" 2>/dev/null) || continue
    [ "$rc" != "$rtop" ] && [ "$rc" != "$rprim" ] || continue
    case "$rc/" in "$rtop"/*) continue ;; esac   # nested inside the target
    [ "$(git -C "$c" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" = "$common" ] || continue
    _BORROW_PY=$(_venv_python "$c${prefix:+/$prefix}") || continue
    _BORROW_PRIMARY="$c"; _BORROW_WT="$top"; _BORROW_OWNERS=("$c" "$prim"); _BORROW_KIND="session checkout"
    if [ "$src" = cwd ]; then _BORROW_SRC="the session's current checkout"; else _BORROW_SRC="the launch checkout"; fi
    return 0
  done
  # Neither session checkout has one (the session sits in the target itself, or
  # elsewhere): the sibling worktree, with a .venv at DIR's offset, whose
  # merge-base with the target is fewest commits behind the target's HEAD — the
  # lane an executor branched from, even after the lane advanced (operator ruling
  # at the 2026-11-03 close review). Same skips as above. Candidates whose .venv
  # directories resolve to one path (an executor symlinking its lane's .venv) are
  # one candidate; two distinct venvs at the nearest distance are ambiguous and
  # borrow nothing.
  local -a wts=() heads=()
  local line h tgt_head mb n py rpy best="" best_py="" best_rpy="" best_n="" tie=0 i tied=""
  tgt_head=$(git -C "$top" rev-parse -q --verify HEAD 2>/dev/null) || return 1
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) wts+=("${line#worktree }"); heads+=("") ;;
      "HEAD "*) [ "${#heads[@]}" -gt 0 ] && heads[${#heads[@]}-1]="${line#HEAD }" ;;
    esac
  done < <(git -C "$top" worktree list --porcelain 2>/dev/null)
  for i in "${!wts[@]}"; do
    c="${wts[$i]}"; h="${heads[$i]}"
    [ -n "$h" ] || continue
    rc=$(realpath -e -- "$c" 2>/dev/null) || continue
    [ "$rc" != "$rtop" ] && [ "$rc" != "$rprim" ] || continue
    case "$rc/" in "$rtop"/*) continue ;; esac   # nested inside the target
    if [ $# -ge 2 ]; then
      # the boundary DIR obeys: the candidate's own copy of the offset must
      # belong to the candidate, not to a repository nested inside it
      [ "$(git -C "$c${prefix:+/$prefix}" rev-parse --show-toplevel 2>/dev/null)" = "$c" ] || continue
    fi
    py=$(_venv_python "$c${prefix:+/$prefix}") || continue
    mb=$(git -C "$top" merge-base "$h" "$tgt_head" 2>/dev/null) || continue
    n=$(git -C "$top" rev-list --count "$mb..$tgt_head" 2>/dev/null) || continue
    # one candidate per .venv DIRECTORY: an executor's .venv symlinked to its
    # lane's resolves to the lane's; two venvs built from one base python do
    # NOT (their bin/python resolves to the same binary — the round-2 defect)
    rpy=$(realpath -e -- "$c${prefix:+/$prefix}/.venv" 2>/dev/null) || rpy="$py"
    if [ -z "$best_n" ] || [ "$n" -lt "$best_n" ]; then
      best="$c"; best_py="$py"; best_rpy="$rpy"; best_n="$n"; tie=0; tied="$c"
    elif [ "$n" = "$best_n" ] && [ "$rpy" != "$best_rpy" ]; then
      tie=1; tied="$tied, $c"
    fi
  done
  if [ -n "$best" ] && [ "$tie" = 1 ]; then
    log "Ancestor worktree .venv: two or more worktrees at $best_n commits behind the target hold different interpreters → none borrowed"
    _TIE_NOTE="worktrees $tied hold different .venv interpreters at the same ancestry distance, so none of them was used"
    return 1
  fi
  [ -n "$best" ] || return 1
  _BORROW_PY="$best_py"; _BORROW_PRIMARY="$best"; _BORROW_WT="$top"; _BORROW_OWNERS=("$best" "$prim")
  _BORROW_KIND="ancestor worktree"
  _BORROW_SRC="the nearest ancestor worktree, merge-base $best_n commit(s) behind the target"
  return 0
}

# _apply_borrow — run under _BORROW_PY and prepend its remapped editable roots.
_apply_borrow() {
  local remap sep
  PYTHON="$_BORROW_PY"; _BORROWED=1
  remap=$("$PYTHON" -c "$_REMAP_PY" "$_BORROW_WT" "${_BORROW_OWNERS[@]}" 2>/dev/null) || remap=""
  if [ -n "$remap" ]; then
    case "$PYTHON" in *.exe) sep=';' ;; *) sep=':' ;; esac
    export PYTHONPATH="$remap${PYTHONPATH:+$sep$PYTHONPATH}"
    log "PYTHONPATH prepend ($_BORROW_KIND editable roots → worktree): $remap"
  fi
}

# _compare_manifests DIR — after a borrow: compare pyproject.toml and the four
# lockfiles between the venv's owner checkout and the target, in DIR and every
# parent folder up to the target's top (so a governing workspace root is
# compared, locked or not). Logs one line; on a difference sets BORROW_BLOCK_NOTE
# for block_stop. Never changes a verdict: identical files do not prove identical
# installs, and different files do not prove why a run failed.
_compare_manifests() {
  local rtop d rel f name a b rc same=() diff=() unread=() ld=() bd=() e sum=""
  BORROW_BLOCK_NOTE=""
  rtop=$(cd "$_BORROW_WT" 2>/dev/null && pwd -P) || return 0
  d=$(cd "$1" 2>/dev/null && pwd -P) || d="$rtop"
  case "$d/" in "$rtop"/*) rel="${d#"$rtop"}"; rel="${rel#/}" ;; *) rel="" ;; esac
  while :; do
    for f in pyproject.toml uv.lock poetry.lock pdm.lock Pipfile.lock; do
      name="${rel:+$rel/}$f"; a="$_BORROW_PRIMARY/$name"; b="$_BORROW_WT/$name"
      if [ ! -e "$a" ] && [ ! -e "$b" ]; then continue
      elif [ ! -e "$a" ]; then diff+=("$name|target")
      elif [ ! -e "$b" ]; then diff+=("$name|owner")
      else
        rc=0; cmp -s -- "$a" "$b" 2>/dev/null || rc=$?
        case "$rc" in 0) same+=("$name") ;; 1) diff+=("$name|both") ;; *) unread+=("$name") ;; esac
      fi
    done
    [ -n "$rel" ] || break
    case "$rel" in */*) rel="${rel%/*}" ;; *) rel="" ;; esac
  done
  for e in "${diff[@]}"; do
    case "${e##*|}" in
      target) ld+=("${e%|*} (only in target)"); bd+=("${e%|*} (only in this checkout)") ;;
      owner)  ld+=("${e%|*} (only in owner)");  bd+=("${e%|*} (only in $_BORROW_PRIMARY)") ;;
      *)      ld+=("${e%|*}"); bd+=("${e%|*}") ;;
    esac
  done
  _join() { local IFS=,; local s="$*"; printf '%s' "${s//,/, }"; }
  [ "${#same[@]}" -gt 0 ] && sum="identical: $(_join "${same[@]}")"
  [ "${#ld[@]}" -gt 0 ] && sum="${sum:+$sum; }different: $(_join "${ld[@]}")"
  [ "${#unread[@]}" -gt 0 ] && sum="${sum:+$sum; }unreadable: $(_join "${unread[@]}")"
  log "Dependency files ($_BORROW_PRIMARY vs $_BORROW_WT, run folder up to the checkout root): ${sum:-none found} — identical files do not prove identical installs"
  if [ "${#bd[@]}" -gt 0 ]; then
    BORROW_BLOCK_NOTE="Borrowed environment: $PYTHON from $_BORROW_PRIMARY; its dependency files differ from this checkout's: $(_join "${bd[@]}"). This comparison does not establish why the run failed."
  fi
}
_BORROWED=0; BORROW_BLOCK_NOTE=""; _BORROW_OWNERS=(); _BORROW_KIND=""; _BORROW_SRC=""; _TIE_NOTE=""

# resolve_python DIR — choose PYTHON for tests run from DIR (tiers above).
resolve_python() {
  local dir="$1" py rootpy="" stop real_dir real_proj sub=0 indep=0 why=""
  _restore_pythonpath
  PYTHON="python"; PYTHON_TIER="bare python"; _BORROWED=0; BORROW_BLOCK_NOTE=""; _TIE_NOTE=""
  if [ "$dir" != "$PROJECT_DIR" ]; then
    real_dir=$(cd "$dir" 2>/dev/null && pwd -P) || real_dir=""
    real_proj=$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P) || real_proj=""
    if [ -n "$real_dir" ] && [ -n "$real_proj" ] && [[ "$real_dir" == "$real_proj"/* ]]; then
      sub=1
    else
      log "Run folder '$dir' resolves outside the checkout → interpreter chosen for the checkout root"
    fi
  fi
  if [ "$sub" = 1 ]; then
    _has_own_lockfile "$dir" && indep=1
    rootpy=$(_venv_python "$PROJECT_DIR") || rootpy=""
    if py=$(_venv_python "$dir") && { [ "$indep" = 1 ] || [ -z "$rootpy" ]; }; then
      PYTHON="$py"; PYTHON_TIER="run-folder .venv"
      if [ "$indep" = 1 ]; then why="run folder has its own lockfile"; else why="checkout root has no .venv"; fi
    else
      stop=$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --show-toplevel 2>/dev/null) || stop=""
      if [ "$indep" = 1 ] && _session_venv "$dir" "$stop"; then
        _apply_borrow; PYTHON_TIER="$_BORROW_KIND run-folder .venv"
        why="$_BORROW_SRC; run folder has its own lockfile; the worktree has no .venv there"
      elif [ "$indep" = 1 ] && _primary_venv "$dir" "$stop"; then
        _apply_borrow; PYTHON_TIER="primary checkout run-folder .venv"
        why="run folder has its own lockfile; the worktree has no .venv there"
      elif [ -n "$rootpy" ]; then
        PYTHON="$rootpy"; PYTHON_TIER="own .venv"
        [ -n "$(_venv_python "$dir")" ] && why="run folder .venv skipped: no lockfile of its own, so the root's .venv owns it"
      elif _session_venv "$dir" "$stop"; then
        _apply_borrow; PYTHON_TIER="$_BORROW_KIND run-folder .venv"; why="$_BORROW_SRC"
      elif _primary_venv "$dir" "$stop"; then
        _apply_borrow; PYTHON_TIER="primary checkout run-folder .venv"
      elif _session_venv "$PROJECT_DIR"; then
        _apply_borrow; PYTHON_TIER="$_BORROW_KIND .venv"; why="$_BORROW_SRC"
      elif _primary_venv "$PROJECT_DIR"; then
        _apply_borrow; PYTHON_TIER="primary checkout .venv"
      fi
    fi
  elif py=$(_venv_python "$PROJECT_DIR"); then
    PYTHON="$py"; PYTHON_TIER="own .venv"
  elif _session_venv "$PROJECT_DIR"; then
    _apply_borrow; PYTHON_TIER="$_BORROW_KIND .venv"; why="$_BORROW_SRC"
  elif _primary_venv "$PROJECT_DIR"; then
    _apply_borrow; PYTHON_TIER="primary checkout .venv"
  fi
  log "Interpreter: $PYTHON_TIER ($PYTHON)${why:+ — $why}"
  if [ "$_BORROWED" = 1 ]; then
    if [ "$sub" = 1 ]; then _compare_manifests "$dir"; else _compare_manifests "$PROJECT_DIR"; fi
  fi
  # an ambiguous ancestry search left the run on another interpreter: a failing
  # run says which one ran, and why no lane .venv was used
  if [ -n "$_TIE_NOTE" ]; then
    BORROW_BLOCK_NOTE="${BORROW_BLOCK_NOTE:+$BORROW_BLOCK_NOTE }Interpreter used: $PYTHON ($PYTHON_TIER); $_TIE_NOTE."
  fi
}

# Subdir/monorepo layout helpers (2026-05-29). A repo can keep its pytest
# config (pytest.ini / pyproject[tool.pytest] / setup.cfg / tox.ini) in a
# subdirectory rather than at the repo root. pytest resolves rootdir by walking
# UP from its args/cwd, so bare pytest from the repo root never sees a subdir
# config — its addopts/markers are silently dropped and a broader/wrong
# selection runs. These helpers let the gate anchor on the config dir (= pytest
# rootdir) and run from there. See docs/decisions.md 2026-05-29 row.

# _has_pytest_cfg DIR — true if DIR holds a recognized pytest config.
_has_pytest_cfg() {
  local d="$1"
  [ -f "$d/pytest.ini" ] && return 0
  [ -f "$d/pyproject.toml" ] && grep -qE '^\[tool\.pytest' "$d/pyproject.toml" 2>/dev/null && return 0
  [ -f "$d/setup.cfg" ] && grep -q '^\[tool:pytest\]' "$d/setup.cfg" 2>/dev/null && return 0
  [ -f "$d/tox.ini" ] && grep -q '^\[pytest\]' "$d/tox.ini" 2>/dev/null && return 0
  return 1
}

# walk_up_for_pytest_config START — echo the nearest ancestor (incl. START)
# holding a pytest config, walking up to PROJECT_DIR ('.'). START is relative
# to PROJECT_DIR. Echo nothing + return 1 if none found.
walk_up_for_pytest_config() {
  local d="${1#./}"
  while :; do
    if _has_pytest_cfg "$d"; then printf '%s\n' "$d"; return 0; fi
    [ "$d" = "." ] && break
    d=$(dirname "$d")
  done
  return 1
}

# discover_subdir_pytest_rootdir — bounded-depth search for a pytest config in
# a SUBDIRECTORY (repo root already handled by the cascade). Echo the single
# unambiguous config dir (relative, no leading ./) + return 0; on zero or
# multiple matches echo nothing + return 1 (logging the ambiguous case). Only
# reached when no root config/runner matched, so the find cost is bounded to
# the already-misfiring layouts. Gitignored, untracked candidates are skipped.
discover_subdir_pytest_rootdir() {
  local f dir _ci_rc _IN_WORK_TREE
  local -a dirs=()
  _IN_WORK_TREE=$(git rev-parse --is-inside-work-tree 2>/dev/null)
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    dir=$(dirname "$f"); dir="${dir#./}"
    [ "$dir" = "." ] && continue
    # A gitignored, untracked config is scratch (a fixture repo under tmp/), not
    # the project's: never anchor on it (2026-10-14). check-ignore exits 0 for an
    # ignored path and 1 for one it does not ignore (a tracked file counts as not
    # ignored). The project's repository answers first — it also reads a plain
    # nested repo's .gitignore and ignores a nested repo under an ignored dir. A
    # gitlink (submodule) makes it fail ("is in submodule"), so the repository
    # owning the candidate's directory answers next. Any other exit keeps the
    # candidate, logged when the project is a work tree (outside one every
    # candidate errors).
    _ci_rc=0; git check-ignore -q -- "$f" 2>/dev/null || _ci_rc=$?
    if [ "$_ci_rc" -gt 1 ]; then
      _ci_rc=0; git -C "${f%/*}" check-ignore -q -- "${f##*/}" 2>/dev/null || _ci_rc=$?
    fi
    if [ "$_ci_rc" -eq 0 ]; then
      log "Subdir pytest config skipped (gitignored): ${f#./}"
      continue
    elif [ "$_ci_rc" -ne 1 ] && [ "$_IN_WORK_TREE" = "true" ]; then
      log "Subdir pytest config ${f#./}: git check-ignore failed (rc $_ci_rc), kept"
    fi
    case "$(basename "$f")" in
      pytest.ini)     dirs+=("$dir") ;;
      pyproject.toml) grep -qE '^\[tool\.pytest' "$f" 2>/dev/null && dirs+=("$dir") ;;
      setup.cfg)      grep -q '^\[tool:pytest\]' "$f" 2>/dev/null && dirs+=("$dir") ;;
      tox.ini)        grep -q '^\[pytest\]' "$f" 2>/dev/null && dirs+=("$dir") ;;
    esac
  done < <(find . -maxdepth 3 \
             \( -name .git -o -name node_modules -o -name .venv -o -name venv \
                -o -name dist -o -name build -o -name .tox -o -name '*.egg-info' \) -prune -o \
             -type f \( -name pytest.ini -o -name pyproject.toml \
                        -o -name setup.cfg -o -name tox.ini \) -print 2>/dev/null)
  [ "${#dirs[@]}" -eq 0 ] && return 1
  local uniq
  uniq=$(printf '%s\n' "${dirs[@]}" | sort -u)
  if [ "$(printf '%s\n' "$uniq" | wc -l)" -eq 1 ]; then
    printf '%s\n' "$uniq"
    return 0
  fi
  log "Multiple subdir pytest configs found (ambiguous): $(printf '%s ' $uniq)→ not anchoring; running from repo root"
  return 1
}

# resolve_js_package_manager — sets JS_PM (npm|pnpm|yarn|bun) and JS_PM_SOURCE.
# A repo that declares a manager must not be tested with `npm test`: npm aborts
# on a devEngines runtime it cannot provision (EBADDEVENGINES) before any test
# runs. Order: package.json top-level `packageManager` (node's JSON parser; a
# regex only when node is absent) → exactly one non-npm lockfile with no
# package-lock.json → npm. Several lockfiles are ambiguous evidence: keep npm.
resolve_js_package_manager() {
  JS_PM=npm; JS_PM_SOURCE=default
  local field=""
  if command -v node >/dev/null 2>&1; then
    field=$(node -e 'try{const p=JSON.parse(require("fs").readFileSync("package.json","utf8")).packageManager;if(typeof p==="string")process.stdout.write(p)}catch{}' 2>/dev/null)
  else
    field=$(sed -n 's/.*"packageManager"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' package.json 2>/dev/null | head -n 1)
  fi
  case "$field" in
    npm@*|pnpm@*|yarn@*|bun@*) JS_PM="${field%%@*}"; JS_PM_SOURCE="packageManager field"; return 0 ;;
  esac
  local locks=()
  [ -f pnpm-lock.yaml ] && locks+=(pnpm)
  [ -f yarn.lock ] && locks+=(yarn)
  { [ -f bun.lock ] || [ -f bun.lockb ]; } && locks+=(bun)
  [ "${#locks[@]}" -eq 0 ] && return 0
  if [ "${#locks[@]}" -eq 1 ] && [ ! -f package-lock.json ] && [ ! -f npm-shrinkwrap.json ]; then
    JS_PM="${locks[0]}"; JS_PM_SOURCE="lockfile"
  else
    log "JS lockfiles ambiguous (${locks[*]}$( [ -f package-lock.json ] && printf ' npm')) → keeping npm"
  fi
}

# --- Resolve effective working directory + target arg (subdir/monorepo) ---
# RUN_CWD = directory the runner is invoked from (pytest's rootdir when a config
# lives there). RUN_TARGET = optional path arg, relative to RUN_CWD. Reproduces
# the canonical `cd <config-dir> && <runner> [rel-target]`: `python -m` puts cwd
# on sys.path, addopts/markers load, .pytest_cache anchors at the rootdir.
# A `target` is resolved HERE, before runner detection, so the interpreter
# chosen for its folder is the one asked whether pytest exists (cascade step 8);
# a discovered subdir (step 7) moves RUN_CWD when it is found. A target moves
# the cwd only — root Cargo/Go/package.json runners still win the cascade.
# See docs/decisions.md 2026-05-29 and 2026-11-03 rows.
RUN_CWD="$PROJECT_DIR"
RUN_TARGET=""
if [ -n "$TEST_TARGET" ] && [[ "$TEST_TARGET" != /* ]] && [ -d "$TEST_TARGET" ]; then
  # Explicit target is a (relative) directory → anchor on its pytest rootdir.
  _cfgdir=$(walk_up_for_pytest_config "$TEST_TARGET" || true)
  if [ -n "$_cfgdir" ]; then
    RUN_CWD="$PROJECT_DIR/$_cfgdir"
    [ "$TEST_TARGET" != "$_cfgdir" ] && RUN_TARGET="${TEST_TARGET#"$_cfgdir"/}"
    log "Target '$TEST_TARGET' is a dir; pytest rootdir=$_cfgdir → cwd=$_cfgdir, target=${RUN_TARGET:-<none>}"
  else
    RUN_CWD="$PROJECT_DIR/$TEST_TARGET"
    log "Target '$TEST_TARGET' is a dir with no pytest config above it → cwd=$TEST_TARGET"
  fi
elif [ -n "$TEST_TARGET" ]; then
  # File / node-id / glob / absolute path → append as an arg, cwd = repo root.
  RUN_TARGET="$TEST_TARGET"
fi
resolve_python "$RUN_CWD"

IS_PYTEST=0
AMBIENT_PYTEST=0
DISCOVERED_ROOTDIR=""
TEST_RUNNER_ARGV=()
if [ -f "pytest.ini" ] || [ -f "pytest.toml" ] || [ -f ".pytest.toml" ]; then
  TEST_RUNNER_ARGV=("$PYTHON" -m pytest --tb=short -q)
  IS_PYTEST=1
elif [ -f "pyproject.toml" ] && grep -qE '^\[tool\.pytest' pyproject.toml 2>/dev/null; then
  TEST_RUNNER_ARGV=("$PYTHON" -m pytest --tb=short -q)
  IS_PYTEST=1
elif [ -f "setup.cfg" ] && grep -q '^\[tool:pytest\]' setup.cfg 2>/dev/null; then
  TEST_RUNNER_ARGV=("$PYTHON" -m pytest --tb=short -q)
  IS_PYTEST=1
elif [ -f "Cargo.toml" ]; then
  TEST_RUNNER_ARGV=(cargo test)
elif [ -f "go.mod" ]; then
  TEST_RUNNER_ARGV=(go test ./...)
elif [ -f "package.json" ] && grep -q '"test"' package.json 2>/dev/null && \
     ! grep -q 'no test specified' package.json 2>/dev/null; then
  resolve_js_package_manager
  if ! command -v "$JS_PM" >/dev/null 2>&1; then
    # Never fall back to `npm test` here — in a repo declaring another manager
    # that reproduces the false block this branch exists to avoid. Fail open,
    # but say so: a skipped gate must not read as a passing one.
    NO_PM_MSG="[stop-hook] test-gate could not run tests: this repo uses $JS_PM ($JS_PM_SOURCE) but $JS_PM is not on PATH. Allowing stop without running tests."
    log "$NO_PM_MSG"
    jq -nc --arg msg "$NO_PM_MSG" '{systemMessage:$msg}'
    rm -f "$COUNTER_FILE"
    exit 0
  fi
  [ "$JS_PM" != npm ] && log "JS package manager: $JS_PM ($JS_PM_SOURCE)"
  TEST_RUNNER_ARGV=("$JS_PM" test)
elif DISCOVERED_ROOTDIR=$(discover_subdir_pytest_rootdir) && [ -n "$DISCOVERED_ROOTDIR" ]; then
  # No root config matched, but a single unambiguous subdir pytest config
  # exists → anchor on it. run_runner cd's to $RUN_CWD (set below) so pytest
  # resolves rootdir from the config dir. Placed AFTER the package.json branch
  # so a real root npm suite still wins (preserves the 2026-04-14 cascade
  # ordering); fires only where the gate would otherwise fall to ambient/fail-open.
  # A `target` keeps its own run folder; otherwise the interpreter is chosen for
  # the discovered folder before the runner argv captures it.
  [ -z "$TEST_TARGET" ] && resolve_python "$PROJECT_DIR/$DISCOVERED_ROOTDIR"
  TEST_RUNNER_ARGV=("$PYTHON" -m pytest --tb=short -q)
  IS_PYTEST=1
  log "Subdir pytest config discovered at $DISCOVERED_ROOTDIR → cwd=$DISCOVERED_ROOTDIR"
elif "$PYTHON" -m pytest --version &>/dev/null 2>&1; then
  TEST_RUNNER_ARGV=("$PYTHON" -m pytest --tb=short -q)
  IS_PYTEST=1
  AMBIENT_PYTEST=1
elif ls tests/test_*.py &>/dev/null 2>&1 || ls test_*.py &>/dev/null 2>&1; then
  TEST_RUNNER_ARGV=("$PYTHON" -m unittest discover -v)
elif [ -f "Makefile" ] && grep -q '^test:' Makefile 2>/dev/null; then
  TEST_RUNNER_ARGV=(make test)
else
  log "No test runner detected → allowing stop (fail open)"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# Discovered subdir (cascade step 7) with no `target` → run from it; its
# interpreter was resolved when it was discovered.
if [ -z "$TEST_TARGET" ] && [ -n "$DISCOVERED_ROOTDIR" ]; then
  RUN_CWD="$PROJECT_DIR/$DISCOVERED_ROOTDIR"
fi

# --- Ambient pytest: skip what git ignores (2026-10-14) ---
# With no pytest config, pytest walks every directory its default norecursedirs
# does not name — gitignored scratch, fixture and plugin-cache trees included —
# and one unparseable file there interrupts collection and blocks the stop (a
# cross-repo worktree, 2026-10-14: 18 collection errors, all under gitignored
# tmp/). The run loads lib/pytest-plugin/dhx_test_gate_ignore.py, which asks git
# once for the ignored entries and answers pytest_ignore_collect from a set — see
# its docstring for why not `--ignore` flags (per-path cost x list length, the
# exec limit, symlinks, non-.py collectors). Eligible only when no `target` is
# set (any target is an explicit scope, even a directory one), no root config
# exists (incl. tox.ini [pytest], which the cascade's root checks skip), and
# RUN_CWD is in a git work tree; the plugin itself goes inert if pytest still
# resolves a config (an ancestor's). Not for a Windows interpreter: this dir's
# path would not import there. Rides TEST_RUNNER_ARGV and the exported
# PYTHONPATH, so every pytest run of this stop carries it. See the decisions.md row.
_TG_PLUGIN_DIR="$_SELF_DIR/lib/pytest-plugin"
if [ "$AMBIENT_PYTEST" = "1" ] && [ -z "$TEST_TARGET" ] && ! _has_pytest_cfg . && \
   [ "$(git -C "$RUN_CWD" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ]; then
  if [ ! -f "$_TG_PLUGIN_DIR/dhx_test_gate_ignore.py" ]; then
    log "WARNING: ambient pytest plugin not found at '$_TG_PLUGIN_DIR' → gitignored paths NOT excluded"
  else
    case "$PYTHON" in
      *.exe) log "Ambient pytest: Windows interpreter → gitignored paths not excluded" ;;
      *)
        export PYTHONPATH="$_TG_PLUGIN_DIR${PYTHONPATH:+:$PYTHONPATH}"
        TEST_RUNNER_ARGV+=(-p dhx_test_gate_ignore)
        log "Ambient pytest: excluding gitignored paths (-p dhx_test_gate_ignore)"
        ;;
    esac
  fi
fi

# --- Run record: every pytest run carries the observer (2026-10-14) ---
# lib/pytest-plugin/dhx_test_gate_observer.py appends each failure, each test
# that ran or skipped, and a start/end mark to $DHX_TEST_GATE_OBS as they
# happen, so the verdict below can see a failure the budget kill hid, and a run
# that executed nothing. Added only when the file is present: a `-p` naming a
# missing module exits 4, and the gate would then block every stop on its own
# argv. Same Windows-interpreter limit as the ambient plugin. Without the
# observer (OBS_ARMED=0, OBS_OFF says why) the verdict reads exit codes alone,
# and an exit 0 is `unverified`, never `pass`: the stop is allowed with a notice
# naming the reason (a broken observer must not manufacture a pass).
OBS_ARMED=0
OBS_OFF=""
if [ "$IS_PYTEST" = "1" ]; then
  if [ ! -f "$_TG_PLUGIN_DIR/dhx_test_gate_observer.py" ]; then
    OBS_OFF="its run-record plugin is missing"
    log "WARNING: run-record plugin not found at '$_TG_PLUGIN_DIR' → verdicts read exit codes only"
  else
    case "$PYTHON" in
      *.exe) OBS_OFF="the interpreter is a Windows one, which the run-record plugin cannot load into"
             log "Run record: Windows interpreter → verdicts read exit codes only" ;;
      *)
        case ":${PYTHONPATH:-}:" in
          *":$_TG_PLUGIN_DIR:"*) ;;
          *) export PYTHONPATH="$_TG_PLUGIN_DIR${PYTHONPATH:+:$PYTHONPATH}" ;;
        esac
        TEST_RUNNER_ARGV+=(-p dhx_test_gate_observer)
        OBS_ARMED=1
        ;;
    esac
  fi
fi

# --- Runtime budget: whole seconds, under the hook's own timeout (2026-10-14) ---
# Every run of this stop draws on ONE deadline (the pytest branch hands the sweep
# what the selection left), so the budget must be an integer the arithmetic can
# use and a value the cap honours. Unvalidated, `"runtime_max_sec": 60.0` came
# back from jq as `60.0` and skipped the shared deadline, `"2m"` reached systemd
# as RuntimeMaxSec=2ms and `"1h"` as an invalid unit (exit 1 → a false block).
# A positive number is floored (minimum 1: `timeout 0` disables its timer);
# anything else falls back to the default. The ceiling sits under the plugin
# manifest's `timeout: 300` with room for the kill grace and the gate's own
# overhead: a run the hook timeout kills leaves no notice at all. Applies to the
# trusted env too — the hook timeout binds whatever set the value.
TEST_GATE_TIME_DEFAULT=60
TEST_GATE_TIME_CEILING=270
if [[ "$TEST_BUDGET_TIME" =~ ^[0-9]{1,6}([.][0-9]*)?$ ]]; then
  _bt="${TEST_BUDGET_TIME%%.*}"; _bt=$((10#$_bt))
  [ "$_bt" -lt 1 ] && _bt=1
  if [ "$_bt" -gt "$TEST_GATE_TIME_CEILING" ]; then
    log "Runtime budget ${TEST_BUDGET_TIME}s exceeds ${TEST_GATE_TIME_CEILING}s (the hook's 300 s timeout) → clamped"
    _bt="$TEST_GATE_TIME_CEILING"
  fi
  TEST_BUDGET_TIME="$_bt"
else
  [[ "$TEST_BUDGET_TIME" =~ ^[0-9]{7,}$ ]] && _bt="$TEST_GATE_TIME_CEILING" || _bt="$TEST_GATE_TIME_DEFAULT"
  log "Runtime budget '$TEST_BUDGET_TIME' is not a number of seconds → using ${_bt}s"
  TEST_BUDGET_TIME="$_bt"
fi
RUN_SECS="$TEST_BUDGET_TIME"   # this run's cap; the sweep lowers it to what is left

# --- Cgroup wrap factory (single-sourced via dhx-cgroup-cap.sh) ---
# MemoryMax + MemorySwapMax=0 → cgroup OOM kill on overrun. The status is 137
# when the scope's MAIN process is the kernel's victim and 143 when it is not
# (systemd SIGTERMs the survivors under OOMPolicy=stop) — isolated 2026-09-03,
# HP-045; cap magnitude is not causal. The exit code still does NOT distinguish a
# memory kill from a runtime kill: for that, read the named scope's UNIT_RESULT
# (`oom-kill` vs `timeout`), not `$?`. (MemoryMax alone is advisory on hosts with swap available —
# verified empirically on this
# WSL2 host; see reports/2026-05-03-test-gate-collection-cost.md). RuntimeMaxSec
# is the systemd-native runtime ceiling (NOT TimeoutStopSec, which is the
# SIGTERM→SIGKILL grace period after stop is requested) — fires at the cap
# with SIGTERM/exit 143. Both 137 and 143 fail open via the exit-code cascade
# below. Empty array on hosts without systemd-run + active user@.service —
# graceful fallback to an invocation bounded by GNU `timeout -k 5 <secs>`
# (2026-10-14; before that it ran with NO runtime bound, and only the plugin
# manifest's `timeout: 300` stopped it, silently — see # --- Guard 2), or bare
# when no GNU `timeout` exists (Windows' System32 timeout.exe exits 1, which
# would read as a failing suite). Outer `timeout` deliberately not layered on
# top of a cgroup prefix: RuntimeMaxSec is the systemd-native bound;
# double-killing would obscure which surface fired.
#
# The cap construction lives in dhx-cgroup-cap.sh (sourced from this hook's own
# dir — the symlink dir in live, the repo dir under the probe) so the gate and
# the mid-session interceptor (dhx-pytest-cgroup-cap.sh, DHX-7) share ONE wrap
# source and can't copy-drift. The mapfile'd token array with the runtime budget
# present is byte-for-byte what this block built inline before the extraction.
# If the lib is absent/truncated or the host lacks support, CGROUP_PREFIX stays
# empty → bare invocation (unchanged fail-open behavior).
#
# DHX-7c (2026-08-11) — budget validation lives HERE, adjacent to the one place the
# value is used, and the lib is sourced ONCE for both validation and construction.
# The first cut put this before the guards; that ran arithmetic and a source on every
# second Stop firing and on turns with no source flag, and double-sourced the lib.
# Ceiling raised 8G -> 12G 2026-08-14: statforge's full suite measures 9.44 GiB
# under `-n 4 --dist loadfile` (cgroup-summed, uncensored; 6.87 GiB serial) — the
# 8G ceiling sat below legitimate demand. 12G keeps ~3x margin under the ~37 GB
# runaway class. Matches the interceptor's MEM_CEILING (dhx-pytest-cgroup-cap.sh).
TEST_GATE_MEM_CEILING="12G"
TEST_GATE_MEM_FALLBACK="4G"   # known-good; the pre-config default
CGROUP_PREFIX=()
_CAP_LIB="$_SELF_DIR/dhx-cgroup-cap.sh"   # _SELF_DIR: resolved at the top, before any cd
if [ -f "$_CAP_LIB" ] && . "$_CAP_LIB" 2>/dev/null && dhx_cgroup_available; then

  # (a) UNTRUSTED repo config is ceiling-clamped. `.claude/test-gate.json`
  # `.memory_max` reached `MemoryMax=` with no grammar and no ceiling before DHX-7c,
  # so `{"memory_max":"999G"}` raised the machine-safety cap outright. A repo may
  # lower the cap, never raise it. Non-numeric systemd forms (`infinity`, `50%`) are
  # NOT honored from a repo — they cannot be compared to a ceiling, and `infinity`
  # from an untrusted source is the bypass by another name; they fall back below.
  # `DHX_TEST_GATE_MEM` is operator-set: trusted, unbounded, never clamped (matching
  # the interceptor's `DHX_PYTEST_CAP_MEM`).
  if [ "$MEM_FROM_CFG" = "1" ] && declare -F dhx_cgroup_mem_bytes >/dev/null 2>&1; then
    _tg_bytes=$(dhx_cgroup_mem_bytes "$TEST_BUDGET_MEM"); _tg_rc=$?
    _tg_ceil=$(dhx_cgroup_mem_bytes "$TEST_GATE_MEM_CEILING"); _tg_ceil_rc=$?
    if [ "$_tg_ceil_rc" -ne 0 ]; then
      # The ceiling is a compile-time constant; if it will not convert, the clamp
      # cannot be evaluated at all. Refuse the repo value outright rather than
      # leaving it active — an unevaluable ceiling must never mean "no ceiling".
      log "DHX-7c: ceiling '$TEST_GATE_MEM_CEILING' unconvertible (rc=$_tg_ceil_rc) → refusing repo value, using $TEST_GATE_MEM_FALLBACK"
      TEST_BUDGET_MEM="$TEST_GATE_MEM_FALLBACK"
    elif [ "$_tg_rc" -eq 2 ]; then
      log "test-gate.json memory_max='$TEST_BUDGET_MEM' malformed → using ${DHX_TEST_GATE_MEM:-$TEST_GATE_MEM_FALLBACK}"
      TEST_BUDGET_MEM="${DHX_TEST_GATE_MEM:-$TEST_GATE_MEM_FALLBACK}"
    elif [ "$_tg_rc" -eq 1 ] || [ "$_tg_bytes" -gt "$_tg_ceil" ]; then
      log "test-gate.json memory_max='$TEST_BUDGET_MEM' exceeds ceiling → clamped to $TEST_GATE_MEM_CEILING"
      TEST_BUDGET_MEM="$TEST_GATE_MEM_CEILING"
    fi
  fi

  # (b) The EFFECTIVE value — whatever its source, including the trusted env — must
  # be a systemd spec the factory will accept. Without this an invalid value reaches
  # `dhx_cgroup_prefix_tokens`, which refuses and emits nothing, and `mapfile`
  # discards that refusal (HP-051) leaving an EMPTY prefix — i.e. the suite runs
  # UNCAPPED. Uncapped must never be a validation outcome.
  if declare -F dhx_cgroup_mem_spec_valid >/dev/null 2>&1 \
     && ! dhx_cgroup_mem_spec_valid "$TEST_BUDGET_MEM"; then
    log "DHX-7c: effective memory budget '$TEST_BUDGET_MEM' is not a valid systemd spec → using $TEST_GATE_MEM_FALLBACK"
    TEST_BUDGET_MEM="$TEST_GATE_MEM_FALLBACK"
  fi

  # (b2) Scope LABEL — `dhx-cap-testgate-<repo>-…` (2026-09-02). The factory names
  # every scope it builds so a `journalctl --user` OOM-kill record is attributable
  # without a session of forensics; the repo half answers WHICH suite, which a bare
  # consumer label cannot. `dhx_cgroup_unit_label` sanitizes and never refuses, so a
  # weird basename cannot become an empty prefix (i.e. an uncapped run). See that
  # function's header and `dhx_cgroup_prefix_tokens`' NAMING block.
  # `${x##*/}` not `basename`: this is on the Stop path and a fork per firing buys
  # nothing. A trailing slash or a bare `.` yields an empty/`.` tail, which the
  # sanitizer collapses to plain `testgate` — degraded, never broken.
  _TG_CAP_LABEL="testgate-${PROJECT_DIR##*/}"

  mapfile -t CGROUP_PREFIX < <(dhx_cgroup_prefix_tokens "$TEST_BUDGET_MEM" "$TEST_BUDGET_TIME" "$_TG_CAP_LABEL")

  # (c) HP-051 backstop. `mapfile` cannot report the producer's refusal, so assert
  # the OUTCOME instead of trusting the status. An empty array here means the factory
  # refused a value (b) thought was fine — a logic error, not a host-capability miss.
  # Retry once with the known-good fallback; if that also yields nothing, log loudly
  # and accept the bare invocation (the gate's contract is fail-open — it must not
  # block Stop — but the operator gets a breadcrumb instead of silence).
  if [ "${#CGROUP_PREFIX[@]}" -eq 0 ]; then
    log "DHX-7c/HP-051: factory emitted no prefix for mem='$TEST_BUDGET_MEM' → retrying with $TEST_GATE_MEM_FALLBACK"
    TEST_BUDGET_MEM="$TEST_GATE_MEM_FALLBACK"
    mapfile -t CGROUP_PREFIX < <(dhx_cgroup_prefix_tokens "$TEST_BUDGET_MEM" "$TEST_BUDGET_TIME" "$_TG_CAP_LABEL")
    [ "${#CGROUP_PREFIX[@]}" -eq 0 ] && \
      log "DHX-7c/HP-051: WARNING factory still emitted no prefix → runner will be UNCAPPED"
  fi
elif [ ! -f "$_CAP_LIB" ]; then
  # A host without cgroup delegation falls back silently by design; a MISSING lib
  # is an install defect, and its uncapped run must leave a breadcrumb.
  log "WARNING: cgroup cap lib not found at '${_CAP_LIB}' → runner will be UNCAPPED"
fi

# No cgroup prefix → bound each run with GNU `timeout` instead (see the factory
# comment above). `-k 5`: a suite that traps SIGTERM is KILLed 5 s later (exit
# 137) rather than running on until the hook itself is killed. timeout signals
# its own process group, so xdist workers go with it; 124/137 read as a budget
# kill below, and its own failure (125) as a wrapper failure, never a test one.
TIME_WRAP=0
if [ "${#CGROUP_PREFIX[@]}" -eq 0 ]; then
  if [[ "$(timeout --version 2>/dev/null)" == *"GNU coreutils"* ]]; then
    TIME_WRAP=1
  else
    log "WARNING: no cgroup cap and no GNU timeout → runner will be UNCAPPED"
  fi
fi

# --- Helper: compose argv with cgroup prefix (or the timeout wrap) + runner +
# optional target + extra args; invoke directly via "${argv[@]}" — no eval, no
# string fragility. RUN_SECS is this run's runtime cap.
run_runner() {
  local extra=("$@")
  local argv=()
  if [ "${#CGROUP_PREFIX[@]}" -gt 0 ]; then argv=("${CGROUP_PREFIX[@]}")
  elif [ "$TIME_WRAP" = 1 ]; then argv=(timeout -k 5 "$RUN_SECS")
  fi
  argv+=("${TEST_RUNNER_ARGV[@]}")
  if [ "$RUN_PATHS_SET" = 1 ]; then
    argv+=("${RUN_PATHS[@]}")           # the selection replaces the target, never overlaps it
  elif [ -n "$RUN_TARGET" ]; then
    argv+=("$RUN_TARGET")
  fi
  if [ "${#extra[@]}" -gt 0 ]; then
    argv+=("${extra[@]}")
  fi
  [ "$RUN_CWD" != "$PROJECT_DIR" ] && log "Runner cwd: $RUN_CWD"
  log "Running: ${argv[*]}"
  # Subshell cd so the runner resolves pytest's rootdir from the config dir
  # (addopts/markers, sys.path via `python -m`, .pytest_cache). RUN_CWD is
  # always a validated existing dir (PROJECT_DIR, a discovered config dir, or a
  # `-d`-checked target), so the cd does not fail in practice.
  # DHX_TEST_GATE_OBS names this run's record (empty → the observer is inert).
  # The redirect sits on the subshell so its own "Terminated" report, printed
  # when the budget SIGTERMs the runner, joins the captured output instead of
  # the hook's stderr.
  ( cd "$RUN_CWD" && DHX_TEST_GATE_OBS="$OBS_FILE" "${argv[@]}" ) 2>&1
}
RUN_PATHS=(); RUN_PATHS_SET=0; OBS_FILE=""

# --- Helper: block Stop with the runner's tail (HP-009 JSON form) ---
# JSON `decision:block` on stdout at exit 0, NOT stderr + exit 2: CC 2.1.288
# re-reads a Stop/SubagentStop exit 2 with empty stdout and stderr matching
# /no such file|can't open/i as "Hook script appears to be missing" and treats
# it as NON-blocking — so any failing suite whose output carried a
# FileNotFoundError silently stopped blocking (barca 2026-10-03, 5 fires). That
# check reads only exit 2; this path never reaches it. The reason is streamed
# into jq on stdin (a single output line over 128 KiB overflows a `--arg`) and
# byte-bounded. If serialization still fails, fall back to the old stderr +
# exit 2 rather than lose the block. Either way it writes the Guard 2 counter,
# so the second fire allows stop (the only writer since 2026-10-14).
BLOCK_REASON_MAX_BYTES=16000
block_stop() {
  local out="$1" json
  VERIFYING=0   # a verdict: the EXIT trap may consume the source flag
  json=$(
    {
      printf 'Test suite failed. Fix these failures before completing:\n'
      tail -n 60 <<< "$out" | tail -c "$BLOCK_REASON_MAX_BYTES"
      # an `if`, not `[ ] &&`: a false test as the group's last command would
      # fail the pipeline under pipefail and send every block to the fallback
      if [ -n "$TARGET_NOTE" ]; then
        printf '\nNot verified (this turn also wrote there): %s\n' "$TARGET_NOTE"
      fi
      # a borrowed interpreter ran the tests and its owner's dependency files
      # differ (_compare_manifests): name them, never as the cause
      if [ -n "$BORROW_BLOCK_NOTE" ] && [ "${TEST_RUNNER_ARGV[0]-}" = "$PYTHON" ]; then
        printf '\n%s\n' "$BORROW_BLOCK_NOTE"
      fi
    } | jq -Rsc '{decision:"block", reason:.}' 2>/dev/null
  ) || json=""
  echo 1 > "$COUNTER_FILE"   # Guard 2: the next firing allows (see # --- Guard 2)
  if [ -n "$json" ]; then
    JSON_EMITTED=1
    printf '%s\n' "$json"
    exit 0
  fi
  log "WARN: block JSON serialization failed → stderr + exit 2 fallback"
  echo "Test suite failed. Fix these failures before completing:" >&2
  tail -n 60 <<< "$out" >&2
  exit 2
}

# --- pytest: selected tests, then the sweep (2026-10-14) ---
# Replaces the 2026-05-03 `--last-failed` primary, which ran nothing once a run
# had passed (an empty `lastfailed` → pytest exit 5 → allow): alembic's gate log
# shows that on every one of 169 stops, 2026-06-15 → 10-12. Now, under ONE
# runtime budget:
#   1. SELECTED — the tests named after this turn's written files (see
#      _select_tests) plus the files holding remembered failures. A failure
#      blocks at once.
#   2. SWEEP — the whole effective scope (the whole suite, or the whole
#      configured target), remembered failures first (`--failed-first`, only when
#      a cache exists: the flag belongs to the cache plugin and is an unknown
#      argument where that plugin is disabled), in whatever budget is left.
# File names are a proxy: a change to foo.py can break test_bar.py, so the
# selection never stands in for the sweep. A project that accepts sampling sets
# `"sweep": false`: a stop whose writes map runs the selection only and says so;
# one whose writes map to nothing still runs the sweep. Every stop that did not
# fully verify carries a notice (GATE_NOTICE). Decisions row 2026-10-14
# (verification outcomes).

# _select_tests — fills SEL (RUN_CWD-relative files/dirs), SEL_MAPPED (writes
# that picked a test), UNMAPPED (.py writes that picked none) and UNCOVERED
# (writes this runner cannot test: not .py, or outside RUN_CWD). Sets
# SEL_SKIP=1 when the selection must not run: a file/node-id/glob target (runs
# as given), no git work tree, a written conftest.py at or above the scope root
# (it governs every test: the sweep covers it), or an outsize selection.
# Candidates come from `git ls-files --cached --others --exclude-standard` under
# the scope, so a gitignored file is never selected (an explicit path bypasses
# the ambient plugin's ignore hook) and the target bounds the candidate TESTS,
# never the writes. A tracked file deleted on disk is dropped (pytest exits 4 on
# a missing path). No file is passed beside a directory that holds it (pytest
# 6.x/7.x run both and duplicate the file).
SEL_MAX=300
_select_tests() {
  SEL=(); SEL_MAPPED=0; UNMAPPED=(); UNCOVERED=(); SEL_SKIP=0
  local scope="" rcwd p rel b d stem n f hit k shown
  local -A have=() byname=() picked=()
  if [ -n "$RUN_TARGET" ]; then
    if [ -d "$RUN_CWD/$RUN_TARGET" ]; then scope="${RUN_TARGET%/}"; else SEL_SKIP=1; fi
  fi
  rcwd=$(cd "$RUN_CWD" 2>/dev/null && pwd -P) || rcwd="$RUN_CWD"
  if [ "$(git -C "$RUN_CWD" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ]; then
    while IFS= read -r -d '' f; do
      have[$f]=1
      b="${f##*/}"
      case "$b" in test_*.py|*_test.py) byname[$b]+="$f"$'\x1f' ;; esac
    done < <(git -C "$RUN_CWD" ls-files -z --cached --others --exclude-standard -- ${scope:+"$scope"} 2>/dev/null)
  else
    SEL_SKIP=1
  fi
  _pick() { [ -n "${picked[$1]:-}" ] || { picked[$1]=1; SEL+=("$1"); }; }
  for p in "${WRITTEN[@]}"; do
    rel=""
    case "$p" in
      "$RUN_CWD"/*) rel="${p#"$RUN_CWD"/}" ;;
      "$rcwd"/*)    rel="${p#"$rcwd"/}" ;;
      *) f=$(realpath -m -- "$p" 2>/dev/null); case "$f" in "$rcwd"/*) rel="${f#"$rcwd"/}" ;; esac ;;
    esac
    b="${p##*/}"
    shown="${p#"$PROJECT_DIR"/}"
    case "$b" in *.py) ;; *) UNCOVERED+=("$shown"); continue ;; esac
    [ -n "$rel" ] || { UNCOVERED+=("$shown"); continue; }
    hit=0
    case "$b" in
      conftest.py)
        d="${rel%/*}"; [ "$d" = "$rel" ] && d="."
        if [ "$d" = "." ] || [ "$d" = "$scope" ] || { [ -n "$scope" ] && [[ "$scope/" == "$d/"* ]]; }; then
          SEL_SKIP=1; hit=1
        elif [ -n "${have[$rel]:-}" ] && [ -d "$RUN_CWD/$d" ]; then
          _pick "$d"; hit=1
        fi
        ;;
      test_*.py|*_test.py)
        if [ -n "${have[$rel]:-}" ] && [ -f "$RUN_CWD/$rel" ]; then _pick "$rel"; hit=1; fi
        ;;
      *)
        stem="${b%.py}"
        for n in "test_$stem.py" "${stem}_test.py"; do
          while IFS= read -r -d $'\x1f' f; do
            [ -f "$RUN_CWD/$f" ] && { _pick "$f"; hit=1; }
          done <<< "${byname[$n]:-}"
        done
        ;;
    esac
    if [ "$hit" = 1 ]; then SEL_MAPPED=$((SEL_MAPPED + 1)); else UNMAPPED+=("$rel"); fi
  done
  # Remembered failures: the file part of each `lastfailed` node id, kept only
  # when it is a live, in-scope, non-ignored file (a stale or renamed entry
  # names nothing and is dropped).
  if [ "$SEL_SKIP" = 0 ] && [ -f "$RUN_CWD/.pytest_cache/v/cache/lastfailed" ]; then
    while IFS= read -r k; do
      f="${k%%::*}"
      [ -n "${have[$f]:-}" ] && [ -f "$RUN_CWD/$f" ] && _pick "$f"
    done < <(jq -r 'keys[]' "$RUN_CWD/.pytest_cache/v/cache/lastfailed" 2>/dev/null)
  fi
  # Drop any path under a selected directory.
  local out=() q under
  for p in "${SEL[@]}"; do
    under=0
    for q in "${SEL[@]}"; do
      [ "$q" != "$p" ] && [ -d "$RUN_CWD/$q" ] && [[ "$p" == "$q/"* ]] && { under=1; break; }
    done
    [ "$under" = 1 ] || out+=("$p")
  done
  SEL=("${out[@]}")
  if [ "${#SEL[@]}" -gt "$SEL_MAX" ]; then
    log "Selection of ${#SEL[@]} paths exceeds $SEL_MAX → sweep only"
    SEL_SKIP=1
  fi
  [ "$SEL_SKIP" = 1 ] && SEL=()
  return 0
}

# _names ARR… — up to three entries, then "+N more".
_names() {
  local out="" i=0
  for f in "$@"; do
    i=$((i + 1)); [ "$i" -le 3 ] && out="${out:+$out, }$f"
  done
  [ "$i" -gt 3 ] && out="$out (+$((i - 3)) more)"
  printf '%s' "$out"
}

# _judge RC — read the exit code and this run's record. Sets RUN_VERDICT to
#   block      a failure: a nonzero test exit, or a failure the record holds —
#              which outranks a later budget kill AND an exit 0/5 (a plugin can
#              rewrite pytest's exit status; the record saw the failure)
#   pass       exit 0, one complete record, a test ran, every collected test
#              finished
#   killed     the budget stopped the run (124/137/143) with no failure recorded
#   empty      nothing ran (exit 5, or a record with no `ran`)
#   norecord   exit 0, the record has no start or no end
#   incomplete exit 0, but fewer tests finished than were collected (a
#              `pytest.exit(returncode=0)` mid-run, 2026-10-14 review)
#   unverified exit 0 with the observer off (OBS_OFF): the exit code alone
#   ambiguous  the record holds more than one pytest session (a test started
#              pytest WITH the gate's plugin, or a worker the observer failed to
#              recognise): its failures and counts cannot be told apart, so
#              they neither block nor pass — the stop is allowed with a notice
#   wrapfail   the timeout wrapper itself failed (exit 125), not the tests
# and RUN_FAILS (recorded failing node ids), RUN_RAN / RUN_SKIPPED / RUN_DESEL /
# RUN_COLLECTED / RUN_SESSIONS, RUN_ITEMS / RUN_MISSING (collected items / items
# with no matching teardown), RUN_BEGUN / RUN_DONE / RUN_OPEN (setup reports /
# teardown reports / setups with no matching teardown), and adds each recorded
# test file to RAN_FILES. Completion is by IDENTITY, as multisets (equal lines
# pair one for one, so a nodeid run twice needs two teardowns): every collected
# item must reach its teardown. Counting `ran` against `collected` was fooled
# twice — an extra call report (pytest-subtests) inflates `ran` — so it is only
# the fallback for a record with no `item` lines (an xdist controller, a stub).
# 2026-10-14 close review, rounds 2-4. A test that began
# and never finished is `incomplete` even when collected is unknown (an xdist
# controller) or matched by ran + skip — a pytest.exit(returncode=0) in a fixture
# teardown is that case (2026-10-14 close review, round 2).
declare -A RAN_FILES=()
_judge() {
  local rc="$1" ended=0 f
  RUN_FAILS=""; RUN_RAN=0; RUN_SKIPPED=0; RUN_DESEL=0; RUN_COLLECTED=""; RUN_SESSIONS=0
  RUN_BEGUN=0; RUN_DONE=0; RUN_OPEN=0; RUN_ITEMS=0; RUN_MISSING=0
  if [ "$OBS_ARMED" = 1 ] && [ -f "$OBS_FILE" ]; then
    RUN_SESSIONS=$(grep -c '^start$' "$OBS_FILE" 2>/dev/null) || RUN_SESSIONS=0
    ended=$(grep -c '^end ' "$OBS_FILE" 2>/dev/null) || ended=0
    RUN_RAN=$(grep -c '^ran$' "$OBS_FILE" 2>/dev/null) || RUN_RAN=0
    RUN_SKIPPED=$(grep -c '^skip$' "$OBS_FILE" 2>/dev/null) || RUN_SKIPPED=0
    RUN_DESEL=$(awk '/^deselected /{s+=$2} END{print s+0}' "$OBS_FILE" 2>/dev/null) || RUN_DESEL=0
    RUN_COLLECTED=$(sed -n 's/^collected //p' "$OBS_FILE" 2>/dev/null | tail -n 1)
    RUN_FAILS=$(sed -n 's/^fail //p' "$OBS_FILE" 2>/dev/null | head -n 20)
    while IFS= read -r f; do [ -n "$f" ] && RAN_FILES[$f]=1; done < <(sed -n 's/^file //p' "$OBS_FILE" 2>/dev/null)
    RUN_BEGUN=$(grep -c '^begin ' "$OBS_FILE" 2>/dev/null) || RUN_BEGUN=0
    RUN_DONE=$(grep -c '^done ' "$OBS_FILE" 2>/dev/null) || RUN_DONE=0
    # comm pairs equal lines one for one, so on sorted input WITH duplicates it is
    # a multiset difference: two `begin X` and one `done X` leave one `begin X`.
    RUN_OPEN=$(LC_ALL=C comm -23 <(sed -n 's/^begin //p' "$OBS_FILE" 2>/dev/null | LC_ALL=C sort) \
                             <(sed -n 's/^done //p' "$OBS_FILE" 2>/dev/null | LC_ALL=C sort) 2>/dev/null | grep -c .) || RUN_OPEN=0
    RUN_ITEMS=$(grep -c '^item ' "$OBS_FILE" 2>/dev/null) || RUN_ITEMS=0
    RUN_MISSING=$(LC_ALL=C comm -23 <(sed -n 's/^item //p' "$OBS_FILE" 2>/dev/null | LC_ALL=C sort) \
                                <(sed -n 's/^done //p' "$OBS_FILE" 2>/dev/null | LC_ALL=C sort) 2>/dev/null | grep -c .) || RUN_MISSING=0
  fi
  if [ "$rc" = 125 ] && [ "$TIME_WRAP" = 1 ]; then RUN_VERDICT=wrapfail; return 0; fi
  if [ "$RUN_SESSIONS" -gt 1 ]; then
    case "$rc" in
      0|5)         RUN_VERDICT=ambiguous ;;
      137|143|124) RUN_VERDICT=killed ;;
      *)           RUN_VERDICT=block ;;
    esac
    return 0
  fi
  case "$rc" in
    137|143|124)
      if [ -n "$RUN_FAILS" ]; then RUN_VERDICT=block; else RUN_VERDICT=killed; fi ;;
    0|5)
      if [ -n "$RUN_FAILS" ]; then RUN_VERDICT=block
      elif [ "$rc" = 5 ]; then RUN_VERDICT=empty
      elif [ "$OBS_ARMED" != 1 ]; then RUN_VERDICT=unverified
      elif [ "$RUN_SESSIONS" = 0 ] || [ "$ended" = 0 ]; then RUN_VERDICT=norecord
      elif [ "$RUN_RAN" = 0 ]; then RUN_VERDICT=empty
      elif [ "$RUN_MISSING" -gt 0 ] || [ "$RUN_OPEN" -gt 0 ]; then RUN_VERDICT=incomplete
      elif [[ "$RUN_COLLECTED" =~ ^[0-9]+$ ]] && [ "$RUN_COLLECTED" -gt 0 ] && \
           [ $((RUN_RAN + RUN_SKIPPED)) -lt "$RUN_COLLECTED" ]; then RUN_VERDICT=incomplete
      else RUN_VERDICT=pass; fi ;;
    *)
      RUN_VERDICT=block ;;
  esac
}

# _block_with OUTPUT RC — block, naming the recorded failures when the exit code
# does not show them: a budget kill cut the run short (the captured tail may not
# show them), or pytest exited 0/5 regardless.
_block_with() {
  local out="$1" rc="$2"
  case "$rc" in
    137|143|124)
      out="${out}"$'\n'"The run was then stopped at its resource budget (exit $rc). Failures recorded before it stopped:"$'\n'"$RUN_FAILS" ;;
    0|5)
      out="${out}"$'\n'"pytest exited $rc, but the gate's run record shows failures:"$'\n'"$RUN_FAILS" ;;
  esac
  block_stop "$out"
}

# _budget RC — the cap THIS run had: memory only under a cgroup prefix.
_budget() {
  if [ "${#CGROUP_PREFIX[@]}" -gt 0 ]; then printf 'exit %s; %s / %ss' "$1" "$TEST_BUDGET_MEM" "$RUN_SECS"
  else printf 'exit %s; %ss' "$1" "$RUN_SECS"; fi
}
# _kill_tail — how much a killed run's record can say.
_kill_tail() {
  if [ "$OBS_ARMED" = 1 ]; then printf 'with no failure recorded'
  else printf 'and any failure before that went unobserved (%s)' "$OBS_OFF"; fi
}
_BUDGET_HINT='Narrow it with target, raise runtime_max_sec, or set "sweep": false in .claude/test-gate.json.'

# _how VERDICT — what a selected run did, for the notices that follow it.
_how() {
  case "$1" in
    pass)       printf 'passed' ;;
    unverified) printf 'exited 0' ;;
    empty)      printf 'ran no test' ;;
    norecord)   printf 'left no complete run record' ;;
    incomplete) printf 'stopped before all of them finished, with exit 0' ;;
    ambiguous)  printf 'left a run record holding several pytest sessions' ;;
    *)          printf 'did not finish' ;;
  esac
}

# _unrun_writes — fills NOT_RUN: the test files this turn wrote (test_*.py,
# *_test.py) that no test in the run record came from, and each written
# conftest.py whose directory no recorded test file sits under. A written test
# file the scope never collects otherwise passes silently — a target, testpaths,
# an ignore, a deselection, or a conftest write that skipped the selection
# (2026-10-14 review: `tools/test_x.py` failing under `testpaths = tests`).
# The record is the oracle, not a path-prefix guess. Skipped: gitignored files
# (as _select_tests), files gone from disk, and writes outside RUN_CWD (already
# named as UNCOVERED). Call only after a run that finished.
_unrun_writes() {
  NOT_RUN=()
  local p b rel real d k hit rcwd
  rcwd=$(cd "$RUN_CWD" 2>/dev/null && pwd -P) || rcwd="$RUN_CWD"
  for p in "${WRITTEN[@]}"; do
    b="${p##*/}"
    case "$b" in test_*.py|*_test.py|conftest.py) ;; *) continue ;; esac
    [ -f "$p" ] || continue
    real=$(realpath -m -- "$p" 2>/dev/null) || real="$p"
    case "$p" in
      "$RUN_CWD"/*) rel="${p#"$RUN_CWD"/}" ;;
      *) case "$real" in "$rcwd"/*) rel="${real#"$rcwd"/}" ;; *) continue ;; esac ;;
    esac
    git -C "$RUN_CWD" check-ignore -q -- "$rel" 2>/dev/null && continue
    hit=0
    if [ "$b" = conftest.py ]; then
      d="${p%/*}"
      for k in "${!RAN_FILES[@]}"; do
        case "$k" in "$d"/*|"${real%/*}"/*) hit=1; break ;; esac
      done
    else
      { [ -n "${RAN_FILES[$p]:-}" ] || [ -n "${RAN_FILES[$real]:-}" ]; } && hit=1
    fi
    [ "$hit" = 1 ] && continue
    if [ "$SAMPLED" = 1 ]; then
      for k in "${UNMAPPED[@]}"; do [ "$k" = "$rel" ] && { hit=1; break; }; done
      [ "$hit" = 1 ] && continue   # the sampled notice already names it
    fi
    NOT_RUN+=("${p#"$PROJECT_DIR"/}")
  done
  return 0
}

# Runner is about to fire: from here, any exit reports unverified siblings.
TARGET_NOTE_ARMED=1

if [ "$IS_PYTEST" = "1" ]; then
  VERIFYING=1
  _T0=$SECONDS
  _select_tests
  _SCOPE_NAME="${RUN_TARGET:-the suite}"
  RUN_SWEEP=1; SAMPLED=0
  if [ "$SWEEP" = 0 ] && [ "$SEL_MAPPED" -gt 0 ] && [ "${#SEL[@]}" -gt 0 ]; then
    RUN_SWEEP=0; SAMPLED=1
  fi
  S1_PASSED=0; S1_VERDICT=""; UNOBSERVED=0; FINISHED=0
  log "Selection: ${#SEL[@]} path(s), ${SEL_MAPPED} write(s) mapped, ${#UNMAPPED[@]} unmapped, ${#UNCOVERED[@]} not coverable, skip=$SEL_SKIP, sweep=$RUN_SWEEP"

  if [ "${#SEL[@]}" -gt 0 ]; then
    RUN_PATHS=("${SEL[@]}"); RUN_PATHS_SET=1
    OBS_FILE="$_TMPDIR/dhx-test-gate-obs.$$.selected"; rm -f "$OBS_FILE"
    S1_EXIT=0
    S1_OUTPUT=$(run_runner) || S1_EXIT=$?
    RUN_PATHS_SET=0
    _judge "$S1_EXIT"
    S1_VERDICT="$RUN_VERDICT"
    case "$RUN_VERDICT" in
      block)
        log "Selected tests FAILED (exit $S1_EXIT) → blocking stop"
        _block_with "$S1_OUTPUT" "$S1_EXIT" ;;
      killed)
        log "Selected tests exceeded resource budget (exit $S1_EXIT, mem=$TEST_BUDGET_MEM, runtime=${RUN_SECS}s) → no sweep, allowing stop"
        _notice "the tests picked for this turn's edits were stopped at the resource budget ($(_budget "$S1_EXIT")) before finishing, $(_kill_tail), and the full suite did not run"
        GATE_HINT="$_BUDGET_HINT"; RUN_SWEEP=0; SAMPLED=0 ;;
      wrapfail)
        log "Selected tests: the timeout wrapper failed (exit 125) → no test ran, allowing stop"
        _notice "test-gate's timeout wrapper failed to start pytest (exit 125), so no test ran"
        RUN_SWEEP=0; SAMPLED=0 ;;
      pass)
        S1_PASSED=1
        log "Selected tests passed (${RUN_RAN:-?} ran)" ;;
      unverified)
        UNOBSERVED=1
        log "Selected tests exited 0 with the run record off ($OBS_OFF) → exit code only" ;;
      *)
        log "Selected tests: $RUN_VERDICT (exit $S1_EXIT, ${RUN_RAN} ran, ${RUN_SKIPPED} skipped, ${RUN_DESEL} deselected, collected ${RUN_COLLECTED:-?}, sessions $RUN_SESSIONS) → not counted as a pass"
        [ "$SAMPLED" = 1 ] && { RUN_SWEEP=1; SAMPLED=0; } ;;   # a sample that verified nothing is no sample
    esac

    # Shared deadline: the sweep gets what the selection left — under the cgroup
    # cap (rebuilt) or the timeout wrap (RUN_SECS). A cap that cannot be rebuilt
    # skips the sweep rather than hand it the full budget again.
    if [ "$RUN_SWEEP" = 1 ]; then
      _LEFT=$((TEST_BUDGET_TIME - (SECONDS - _T0)))
      if [ "$_LEFT" -lt 2 ]; then
        log "Selected tests used the budget (${_LEFT}s left) → no sweep"
        _notice "the tests picked for this turn's edits $(_how "$S1_VERDICT"), and too little of the ${TEST_BUDGET_TIME}s budget was left to run the full suite"
        GATE_HINT="$_BUDGET_HINT"; RUN_SWEEP=0
      else
        RUN_SECS="$_LEFT"
        if [ "${#CGROUP_PREFIX[@]}" -gt 0 ]; then
          mapfile -t _P2 < <(dhx_cgroup_prefix_tokens "$TEST_BUDGET_MEM" "$_LEFT" "$_TG_CAP_LABEL" 2>/dev/null)
          if [ "${#_P2[@]}" -gt 0 ]; then CGROUP_PREFIX=("${_P2[@]}")
          else
            log "Sweep: cap rebuild for ${_LEFT}s failed → no sweep"
            _notice "the tests picked for this turn's edits $(_how "$S1_VERDICT"), but the full run of $_SCOPE_NAME was skipped: its cap for the ${_LEFT}s left could not be built"
            RUN_SWEEP=0
          fi
        fi
      fi
    fi
  fi

  if [ "$RUN_SWEEP" = 1 ]; then
    _SW_ARGS=()
    [ -d "$RUN_CWD/.pytest_cache" ] && _SW_ARGS=(--failed-first)
    OBS_FILE="$_TMPDIR/dhx-test-gate-obs.$$.sweep"; rm -f "$OBS_FILE"
    TEST_EXIT=0
    TEST_OUTPUT=$(run_runner "${_SW_ARGS[@]}") || TEST_EXIT=$?
    _judge "$TEST_EXIT"
    # (an `if`, not "${S1_VERDICT:+…}": an apostrophe inside that expansion
    # opens a quote in bash, even within double quotes)
    _S1=""
    if [ -n "$S1_VERDICT" ]; then _S1="the tests picked for this turn's edits $(_how "$S1_VERDICT"), then "; fi
    case "$RUN_VERDICT" in
      block)
        case "$TEST_EXIT" in
          137|143|124) log "Failure recorded before the budget stopped the run (exit $TEST_EXIT) → blocking stop" ;;
          0|5) log "pytest exited $TEST_EXIT but the run record holds failures → blocking stop" ;;
          *) log "Tests FAILED (exit $TEST_EXIT) → blocking stop" ;;
        esac
        _block_with "$TEST_OUTPUT" "$TEST_EXIT" ;;
      pass)
        FINISHED=1
        log "Tests passed → allowing stop" ;;
      unverified)
        UNOBSERVED=1
        log "Tests exited 0 with the run record off ($OBS_OFF) → exit code only, notice" ;;
      killed)
        log "Test runner exceeded resource budget (exit $TEST_EXIT, mem=$TEST_BUDGET_MEM, runtime=${RUN_SECS}s) → fail open, notice. Tune via .claude/test-gate.json."
        _notice "${_S1}the ${_S1:+full }test run of $_SCOPE_NAME was stopped at its resource budget ($(_budget "$TEST_EXIT")) before finishing, $(_kill_tail)"
        GATE_HINT="$_BUDGET_HINT" ;;
      wrapfail)
        log "Sweep: the timeout wrapper failed (exit 125) → allowing stop, notice"
        _notice "${_S1}test-gate's timeout wrapper failed to start the ${_S1:+full }run of $_SCOPE_NAME (exit 125), so it did not run" ;;
      empty)
        if [ "$TEST_EXIT" = 5 ]; then
          log "No tests collected (pytest exit 5) → allowing stop, notice"
          _notice "pytest collected no tests in $_SCOPE_NAME (exit 5)"
        else
          log "No test ran (${RUN_SKIPPED} skipped, ${RUN_DESEL} deselected) → allowing stop, notice"
          _notice "no test in $_SCOPE_NAME ran (${RUN_SKIPPED} skipped, ${RUN_DESEL} deselected)"
        fi ;;
      norecord)
        log "Tests exit 0 but no complete run record → allowing stop, notice"
        _notice "pytest exited 0 but the gate's run record is missing or incomplete, so this is not proof the tests ran" ;;
      incomplete)
        # finished/of: collected items that reached teardown / the items, when the
        # record names them; else teardowns / begun (begin/done record), else
        # ran + skip / collected.
        _FIN=$((RUN_RAN + RUN_SKIPPED)); _OF="$RUN_COLLECTED"
        if [ "$RUN_ITEMS" -gt 0 ]; then _FIN=$((RUN_ITEMS - RUN_MISSING)); _OF=$RUN_ITEMS
        elif [ "$RUN_BEGUN" -gt 0 ]; then
          _FIN=$RUN_DONE; { [[ "$_OF" =~ ^[0-9]+$ ]] && [ "$_OF" -ge "$RUN_BEGUN" ]; } || _OF=$RUN_BEGUN
        fi
        log "Tests exit 0 after $_FIN of $_OF tests finished (ran+skip $((RUN_RAN + RUN_SKIPPED)), items $RUN_ITEMS, never torn down $RUN_MISSING, begun $RUN_BEGUN, torn down $RUN_DONE, collected ${RUN_COLLECTED:-?}) → allowing stop, notice"
        _notice "pytest exited 0 after only $_FIN of the $_OF tests it collected in $_SCOPE_NAME finished, so the run stopped early" ;;
      ambiguous)
        log "Run record holds $RUN_SESSIONS pytest sessions (exit $TEST_EXIT) → allowing stop, notice"
        _notice "the gate's run record holds $RUN_SESSIONS pytest sessions (a test that starts pytest with the gate's plugin loaded?), so it cannot tell this run's results apart; pytest exited $TEST_EXIT" ;;
    esac
  elif [ "$SAMPLED" = 1 ] && { [ "$S1_PASSED" = 1 ] || [ "$S1_VERDICT" = unverified ]; }; then
    [ "$S1_PASSED" = 1 ] && FINISHED=1
    log "Sweep off (.claude/test-gate.json) → sampled stop, notice"
    _notice "\"sweep\" is false in .claude/test-gate.json, so only the ${#SEL[@]} test path(s) picked for this turn's edits ran ($(_how "$S1_VERDICT")): $(_names "${SEL[@]}"); the rest of $_SCOPE_NAME did not run${UNMAPPED[0]:+; no test was picked for $(_names "${UNMAPPED[@]}")}"
  fi

  if [ "$UNOBSERVED" = 1 ]; then
    _notice "pytest exited 0, but the gate's run record was off because $OBS_OFF, so only the exit code was read and nothing confirms that tests ran"
  fi
  if [ "$FINISHED" = 1 ]; then
    _unrun_writes
    if [ "${#NOT_RUN[@]}" -gt 0 ]; then
      log "Written test files with no test in the run record: ${NOT_RUN[*]}"
      _notice "no test ran from $(_names "${NOT_RUN[@]}"), which this turn wrote"
    fi
  fi
  if [ "${#UNCOVERED[@]}" -gt 0 ]; then
    _notice "this runner does not cover $(_names "${UNCOVERED[@]}")"
  fi
  VERIFYING=0
  rm -f "$COUNTER_FILE"
  exit 0
fi

# --- Non-pytest runners: bounded full suite ---
TEST_EXIT=0
VERIFYING=1
TEST_OUTPUT=$(run_runner) || TEST_EXIT=$?
VERIFYING=0
[ "$TEST_EXIT" = 125 ] && [ "$TIME_WRAP" = 1 ] && TEST_EXIT=wrapfail

case "$TEST_EXIT" in
  0)
    log "Tests passed → allowing stop"
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
  wrapfail)
    log "The timeout wrapper failed (exit 125) → allowing stop, notice"
    _notice "test-gate's timeout wrapper failed to start the test run (exit 125), so it did not run"
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
  137|143|124)
    log "Test runner exceeded resource budget (exit $TEST_EXIT, mem=$TEST_BUDGET_MEM, runtime=${RUN_SECS}s) → fail open, notice. Tune via .claude/test-gate.json."
    _notice "the test run was stopped at its resource budget ($(_budget "$TEST_EXIT")) before finishing"
    GATE_HINT='Narrow it with target or raise runtime_max_sec in .claude/test-gate.json.'
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
  *)
    log "Tests FAILED (exit $TEST_EXIT) → blocking stop"
    block_stop "$TEST_OUTPUT"
    ;;
esac
