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
#     "runtime_max_sec": 60 }
#   `target` semantics (2026-05-29): a directory → the gate runs from that
#   dir's pytest rootdir (cd <rootdir> && pytest <rel-target>); a file /
#   node-id / glob → appended as a path arg with cwd = repo root.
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
# Interpreter: own .venv → the primary checkout's .venv (git linked worktrees,
# with an editable-root PYTHONPATH remap) → bare python. Resolved just before
# runner detection — see the `# --- Resolve Python` block and the 2026-09-29
# worktree-interpreter decisions row.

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
  log "Target: outcome=$TARGET_OUTCOME project_dir=$PROJECT_DIR cwd=${_CWD:-<none>} written_checkouts=${#_TOPS[@]}${TARGET_NOTE:+ unverified=$TARGET_NOTE}"
fi

# Advisory for sibling checkouts this turn also wrote to. Armed just before the
# runner fires; emitted on exit unless a JSON object already went to stdout
# (two objects on one stdout would not parse). block_stop folds it into its
# reason instead.
JSON_EMITTED=0
TARGET_NOTE_ARMED=0
_emit_target_note() {
  if [ "$TARGET_NOTE_ARMED" = 1 ] && [ "$JSON_EMITTED" = 0 ] && [ -n "$TARGET_NOTE" ]; then
    jq -nc --arg msg "[stop-hook] test-gate verified $PROJECT_DIR only; this turn also wrote to: $TARGET_NOTE (not verified)." \
      '{systemMessage:$msg}'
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
COUNT=$(cat "$COUNTER_FILE" 2>/dev/null || echo "0")
COUNT=$((COUNT + 1))
echo "$COUNT" > "$COUNTER_FILE"

if [ "$COUNT" -ge 2 ]; then
  log "Counter=$COUNT ≥ 2 → allowing stop (secondary guard)"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# --- Skip if no source files written this turn (SOURCE_FLAG set at the target block) ---
if [ ! -f "$SOURCE_FLAG" ]; then
  log "No source files written this turn → skipping tests"
  rm -f "$COUNTER_FILE"
  exit 0
fi

# Flag exists → source was written. Consume it.
rm -f "$SOURCE_FLAG"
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

# --- Resolve Python (venv-aware, cross-platform, worktree-aware) ---
# Tiers, first executable wins; each checks the Windows `Scripts/python.exe`
# twin before `bin/python`:
#   1. this checkout's own .venv
#   2. the primary checkout's .venv — a git linked worktree has none of its own.
#      Primary = <git-common-dir>/.., accepted only when the common dir is named
#      `.git`: above a bare repo or a --separate-git-dir gitdir sits some other
#      directory, whose .venv belongs to something else. The session's offset
#      inside its worktree (--show-prefix) carries over, so a subproject session
#      takes the primary's same subproject.
#   3. bare `python` — CI, venv-less repos, and any git failure (fail open).
# Tier 2 also remaps editable roots. The primary venv's editable installs point
# at the PRIMARY's source: flat layouts survive (`python -m` puts cwd first), but
# a src layout imports the primary's src/ and reports the primary's result as
# the worktree's (measured 2026-09-29, ttsfilter). So every root that venv
# imports from inside the primary checkout — sys.path entries and setuptools
# finder MAPPING dirs, the venv itself excluded — is mapped to its worktree
# counterpart and, where that exists, prepended to PYTHONPATH.
# Placed here, below every early exit, so the spawns run only when tests do.
# See docs/decisions.md 2026-09-29 row.

# _venv_python DIR — echo DIR's venv interpreter (Windows twin first); 1 if none.
_venv_python() {
  if [ -x "$1/.venv/Scripts/python.exe" ]; then printf '%s\n' "$1/.venv/Scripts/python.exe"
  elif [ -x "$1/.venv/bin/python" ]; then printf '%s\n' "$1/.venv/bin/python"
  else return 1
  fi
}

# argv: <primary toplevel> <worktree toplevel>. Prints the worktree counterparts
# of the interpreter's primary-rooted import roots, joined with os.pathsep (so a
# Windows interpreter gets `;`). Any failure prints nothing.
read -r -d '' _REMAP_PY <<'PY'
import ast, glob, os, re, site, sys
prim, wt = (os.path.normcase(os.path.realpath(p)) for p in sys.argv[1:3])
venv = os.path.join(prim, ".venv")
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
    r = os.path.normcase(os.path.realpath(r))
    if not under(r, prim) or under(r, venv) or under(r, wt):
        continue
    c = os.path.normpath(os.path.join(wt, os.path.relpath(r, prim)))
    if os.path.isdir(c) and c not in out:
        out.append(c)
print(os.pathsep.join(out))
PY

PYTHON_TIER="own .venv"
if ! PYTHON=$(_venv_python "$PROJECT_DIR"); then
  PYTHON="python"
  PYTHON_TIER="bare python"
  _git_lines=()
  mapfile -t _git_lines < <(git -C "$PROJECT_DIR" rev-parse --path-format=absolute \
                              --git-common-dir --show-toplevel --show-prefix 2>/dev/null)
  _common="${_git_lines[0]-}"
  _wt_top="${_git_lines[1]-}"
  _prefix="${_git_lines[2]-}"
  _prefix="${_prefix%/}"
  if [ "${_common##*/}" = ".git" ] && [ -n "$_wt_top" ]; then
    _primary_top="${_common%/*}"
    if [ "$_primary_top" != "$_wt_top" ] && \
       _primary_py=$(_venv_python "$_primary_top${_prefix:+/$_prefix}"); then
      PYTHON="$_primary_py"
      PYTHON_TIER="primary checkout .venv"
      _remap=$("$PYTHON" -c "$_REMAP_PY" "$_primary_top" "$_wt_top" 2>/dev/null) || _remap=""
      if [ -n "$_remap" ]; then
        case "$PYTHON" in *.exe) _sep=';' ;; *) _sep=':' ;; esac
        export PYTHONPATH="$_remap${PYTHONPATH:+$_sep$PYTHONPATH}"
        log "PYTHONPATH prepend (primary editable roots → worktree): $_remap"
      fi
    fi
  fi
fi
log "Interpreter: $PYTHON_TIER ($PYTHON)"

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

# --- Resolve effective working directory + target arg (subdir/monorepo) ---
# RUN_CWD = directory the runner is invoked from (pytest's rootdir when a config
# lives there). RUN_TARGET = optional path arg, relative to RUN_CWD. Reproduces
# the canonical `cd <config-dir> && <runner> [rel-target]`: `python -m` puts cwd
# on sys.path, addopts/markers load, .pytest_cache anchors at the rootdir.
# See docs/decisions.md 2026-05-29 row.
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
elif [ -n "$DISCOVERED_ROOTDIR" ]; then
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
# PYTHONPATH, so the --last-failed run carries it. See the decisions.md row.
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
# graceful fallback to bare invocation. Outer `timeout` deliberately not
# layered on top: RuntimeMaxSec is the systemd-native bound; double-killing
# would obscure which surface fired. Plugin manifest's `timeout: 300` is the
# defense-in-depth layer for hosts where neither cgroup nor RuntimeMaxSec
# applies.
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

# --- Helper: compose argv with cgroup prefix + runner + optional target +
# extra args; invoke directly via "${argv[@]}" — no eval, no string fragility.
run_runner() {
  local extra=("$@")
  local argv=("${CGROUP_PREFIX[@]}" "${TEST_RUNNER_ARGV[@]}")
  if [ -n "$RUN_TARGET" ]; then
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
  ( cd "$RUN_CWD" && "${argv[@]}" 2>&1 )
}

# --- Helper: block Stop with the runner's tail (HP-009 JSON form) ---
# JSON `decision:block` on stdout at exit 0, NOT stderr + exit 2: CC 2.1.288
# re-reads a Stop/SubagentStop exit 2 with empty stdout and stderr matching
# /no such file|can't open/i as "Hook script appears to be missing" and treats
# it as NON-blocking — so any failing suite whose output carried a
# FileNotFoundError silently stopped blocking (barca 2026-10-03, 5 fires). That
# check reads only exit 2; this path never reaches it. The reason is streamed
# into jq on stdin (a single output line over 128 KiB overflows a `--arg`) and
# byte-bounded. If serialization still fails, fall back to the old stderr +
# exit 2 rather than lose the block. The Guard 2 counter is deliberately left
# alone: the old exit-2 path kept it, so the second fire allows stop.
BLOCK_REASON_MAX_BYTES=16000
block_stop() {
  local out="$1" json
  json=$(
    {
      printf 'Test suite failed. Fix these failures before completing:\n'
      tail -n 60 <<< "$out" | tail -c "$BLOCK_REASON_MAX_BYTES"
      # an `if`, not `[ ] &&`: a false test as the group's last command would
      # fail the pipeline under pipefail and send every block to the fallback
      if [ -n "$TARGET_NOTE" ]; then
        printf '\nNot verified (this turn also wrote there): %s\n' "$TARGET_NOTE"
      fi
    } | jq -Rsc '{decision:"block", reason:.}' 2>/dev/null
  ) || json=""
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

# Runner is about to fire: from here, any exit reports unverified siblings.
TARGET_NOTE_ARMED=1

# --- pytest --last-failed branch (primary; no dead -x full-suite fallback) ---
if [ "$IS_PYTEST" = "1" ] && [ -d "$RUN_CWD/.pytest_cache" ]; then
  LF_EXIT=0
  LF_OUTPUT=$(run_runner --last-failed --last-failed-no-failures none) || LF_EXIT=$?

  case "$LF_EXIT" in
    0)
      if grep -q "no tests ran" <<< "$LF_OUTPUT"; then
        log "No previously-failed tests (suite was clean) → allowing stop"
      else
        log "Previously-failed tests now pass → allowing stop"
      fi
      rm -f "$COUNTER_FILE"
      exit 0
      ;;
    5)
      log "No tests collected (pytest exit 5) → allowing stop"
      rm -f "$COUNTER_FILE"
      exit 0
      ;;
    137|143|124)
      log "Test runner exceeded resource budget (exit $LF_EXIT, mem=$TEST_BUDGET_MEM, runtime=${TEST_BUDGET_TIME}s) → fail open. Tune via .claude/test-gate.json."
      rm -f "$COUNTER_FILE"
      exit 0
      ;;
    *)
      log "Last-failed tests still failing (exit $LF_EXIT) → blocking stop"
      block_stop "$LF_OUTPUT"
      ;;
  esac
fi

# --- Non-pytest fallback OR pytest with no .pytest_cache: bounded full suite ---
TEST_EXIT=0
TEST_OUTPUT=$(run_runner) || TEST_EXIT=$?

case "$TEST_EXIT" in
  0)
    log "Tests passed → allowing stop"
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
  5)
    if [ "$IS_PYTEST" = "1" ]; then
      log "No tests collected (pytest exit 5) → allowing stop"
      rm -f "$COUNTER_FILE"
      exit 0
    fi
    log "Tests FAILED (exit 5) → blocking stop"
    block_stop "$TEST_OUTPUT"
    ;;
  137|143|124)
    log "Test runner exceeded resource budget (exit $TEST_EXIT, mem=$TEST_BUDGET_MEM, runtime=${TEST_BUDGET_TIME}s) → fail open. Tune via .claude/test-gate.json."
    rm -f "$COUNTER_FILE"
    exit 0
    ;;
  *)
    log "Tests FAILED (exit $TEST_EXIT) → blocking stop"
    block_stop "$TEST_OUTPUT"
    ;;
esac
