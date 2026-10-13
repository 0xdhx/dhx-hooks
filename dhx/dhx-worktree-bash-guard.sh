#!/usr/bin/env bash
# dhx-worktree-bash-guard.sh — PreToolUse hook (Bash matcher)
# Patterns: HP-003, HP-007, HP-009, HP-028
#
# Companion to dhx-worktree-write-guard.sh. Blocks Bash tool calls that write
# outside their worktree into the main checkout when cwd is inside a CC-managed worktree —
# closes the shell-fallback channel of anthropics/claude-code #36182 (third
# incident, 2026-04-19, reports/2026-04-19-worktree-leak-gh-36182-third-incident.md).
#
# The write-guard only covers Edit|Write|MultiEdit. When CC's read-before-edit
# enforcement rejects an Edit, agents fall back to `sed -i`, `tee`, `>`, etc.,
# which route through the Bash tool and bypass the write-guard entirely.
#
# ════════════════════════════════════════════════════════════════════════════
# SUBAGENT COVERAGE (HP-003 v2, verified 2026-04-21, CC 2.1.112+)
# ════════════════════════════════════════════════════════════════════════════
# PreToolUse:Bash propagates from subagents with full agent context
# (agent_id / agent_type populated). This guard now catches:
#   - user's own top-level Bash writes from a worktree cwd
#   - inline Skill (e.g. gsd-fast) Bash writes that escape the worktree
#   - subagent Bash writes (general-purpose / Explore / gsd-* etc.) —
#     same uniform enforcement path (no agent_id branching)
# The prior comment claimed "does NOT fire inside Agent subprocesses (HP-003)"
# — that pre-2026-04-21 reading is superseded by HP-003 v2. The hook code
# itself was already correct; only the scope-limitation comment was stale.
# Companion observers `dhx-agent-leak-{snapshot,check}.sh` (PostToolUse:Agent
# layer) remain useful for post-hoc filesystem visibility around subagent
# boundaries, but they are no longer the ONLY coverage path for this vector.
#
# TWO RULES, either one denies (docs/decisions.md "The worktree Bash guard judges resolved
# write targets (2026-10-13)"):
#   1. TEXT RULE (2026-04-19): a write verb anywhere (sed -i | tee | dd | install | > | >> |
#      python3? -c) plus the literal main root anywhere, not continuing into .claude/worktrees/.
#      Kept whole: it is the only cover for python3 -c and unmodelled writers. It also denies
#      text that only NAMES a main path (239 of 365 recorded denials, 2026-10-13).
#   2. TARGET CHECK (2026-10-13): dhx/lib/worktree-write-targets.js lists where each write lands
#      (redirects at any depth, tee / sed -i / dd of= / install operands), resolved through
#      symlinks, `~`, `..` and every directory a `cd` may leave the shell in. A landing outside
#      THIS worktree's canonical root and inside the main checkout (sibling worktrees included)
#      denies; so does an in-place write to a worktree file with a second hard link. If that
#      analysis cannot run, a write-shaped call is denied with the reason.
# Known gaps (stated, measured 2026-10-13):
#   - cp / mv / rsync / node|ruby|perl -e writes are seen only by the text rule
#   - a target completed at run time ($VAR, $(…), ~user) is not judged — see below
#   - a link this same command creates before writing through it (`ln -s … l; echo > l/x`)
#   - a link swapped in between this hook and the write (no PreToolUse hook closes that)
#   - a hard link to a main file written by a tool that is not redirect / tee / dd
# The resolver-level fix upstream is the proper solution; this is a band-aid.
#
# ⚠ LOAD-BEARING GAP — the target check skips any target completed at run time, and the
# text rule needs the literal main root. Do NOT start judging variables without an
# exemption path. A variable-held absolute path
# ($VAR) currently passes because the literal $MAIN_ROOT/ string is absent from the
# command text — the same escape shape as the D-05 env-C branch already closed. But
# the skills-repo `/dhx:test` CAPTURE-drain (REMED-07) DEPENDS on this gap: it does a
# DELIBERATE, correct worktree→main-repo append via `cat "$tmp" >> "$CAPTURE_ABS"`.
# Closing the variable gap would block that legitimate write (a false-positive on an
# intended cross-tree write). Before widening: allowlist the intended target, or give
# the drain a guard-approved cross-tree affordance. Scope note: `git` is NOT a write-
# verb here, so git-safe / `git -C "$ROOT"` are unaffected either way.
# Full analysis: reports/2026-07-08-worktree-bash-guard-gap-is-loadbearing-for-deliberate-cross-tree-writes.md

set -euo pipefail

INPUT=$(cat)

if ! command -v jq >/dev/null 2>&1; then exit 0; fi

# TWO INDEPENDENT READS — do NOT "simplify" this back to `jq … | @tsv` + `read`. `@tsv`
# escapes a real newline/tab into the TWO characters `\`+`n` / `\`+`t`, so the character
# immediately preceding a line-start write verb became the letter `n` (or `t` under tab
# indentation) — which IS `[[:alnum:]_]`, defeating the `(^|[^[:alnum:]_])` anchors at the
# write-verb detector below. Measured 2026-08-03: `tee`, `sed -i` and `python3 -c` at the
# start of a continuation line ALL escaped this guard silently. A SPACE-indented line-2
# call matched correctly even before the fix, so the predicate is the escaped whitespace
# character, not "multi-line". Separately, tab is IFS-whitespace, so `read` collapses a
# leading empty field and an empty `.cwd` shifts the command into $CWD.
# `$(…)` strips trailing newlines only; interior newlines survive — which the anchors need,
# and which the `>`/`>>` redirection arm needs too (`[[:space:]]` includes a real newline).
# Same defect, same fix, same commit: dhx-plugin/…/pre-tool-use-gh-issue-write.sh.
# Prior art for the field-collapse half: dhx/dhx-read-dedup.sh:120.
CWD=$(jq -r '.cwd // ""'                <<<"$INPUT" 2>/dev/null || true)
CMD=$(jq -r '.tool_input.command // ""' <<<"$INPUT" 2>/dev/null || true)

# Fast exit: not in a CC-managed worktree
[[ "$CWD" == *".claude/worktrees/"* ]] || exit 0

# Empty command — nothing to inspect
[[ -n "$CMD" ]] || exit 0

# Derive worktree root: everything up through the agent-ID segment
WT_ROOT=$(echo "$CWD" | sed -E 's|(.*\.claude/worktrees/[^/]+).*|\1|')

# Derive main-repo root: strip the trailing .claude/worktrees/<id> (3 levels up)
# <main>/.claude/worktrees/<id>  →  <main>
MAIN_ROOT=$(dirname "$(dirname "$(dirname "$WT_ROOT")")")

# --- Detect write-verb ---
# Grep is line-unfriendly for shell pipelines but fine here — CMD is a single
# command string. Anchored token matches to cut false positives (e.g., `sed`
# without `-i` is a read operation, so we require the `-i`).
HAS_WRITE_VERB=0
if grep -qE '(^|[^[:alnum:]_])sed[[:space:]]+(-[[:alnum:]]*i|[^-][^[:space:]]*[[:space:]]+-[[:alnum:]]*i)' <<< "$CMD"; then
  HAS_WRITE_VERB=1
elif grep -qE '(^|[^[:alnum:]_])(tee|dd|install)[[:space:]]' <<< "$CMD"; then
  HAS_WRITE_VERB=1
elif grep -qE '[[:space:]]>>?[[:space:]]*[^[:space:]|&;]' <<< "$CMD"; then
  # > or >> redirection targeting a path (not >| process sub or >& fd)
  HAS_WRITE_VERB=1
elif grep -qE '(^|[^[:alnum:]_])python3?[[:space:]]+-c' <<< "$CMD"; then
  HAS_WRITE_VERB=1
fi

# --- Write-shaped? The text rule below needs a write verb; the target check also wants every
#     other `>` (`echo x>f` has no space — measured passing this guard with the main path spelled
#     out, 2026-10-13) and `exec > f`. A `>&N` duplication and a /dev/null-class target are not
#     writes and do not wake the parser (37.6% of recorded worktree Bash calls do).
WRITE_SHAPED=$HAS_WRITE_VERB
if [[ "$WRITE_SHAPED" != "1" ]]; then
  STRIPPED=$(sed -E 's#[0-9&]?>>?[[:space:]]*(&[0-9-]|/dev/(null|stdout|stderr|tty)([^[:alnum:]_/]|$))##g' <<< "$CMD")
  [[ "$STRIPPED" == *">"* ]] && WRITE_SHAPED=1
fi
[[ "$WRITE_SHAPED" == "1" ]] || exit 0

REASON=""

# ════════════════════════════════════════════════════════════════════════════
# 1. TEXT RULE (unchanged since 2026-04-19; operator ruling 2026-10-13: the target check below
#    only ADDS denials). A write verb anywhere plus the literal main root anywhere. It is the only
#    cover for python3 -c and the writers the parser does not model, and it also denies text that
#    merely names a main path (239 of 365 recorded denials) — narrowing that is its own change.
# ════════════════════════════════════════════════════════════════════════════
if [[ "$HAS_WRITE_VERB" == "1" ]]; then
  # --- D-05: env -C <main-root-exact> escape (bare/quoted cwd, relative target) ---
  # The main-root-hit grep below needs "$MAIN_ROOT/"; `env -C <root>` is followed by
  # a SPACE (and the target is relative), so a relative-target write under
  # `env -C <root>` never produces "$MAIN_ROOT/" and evaded detection. Catch
  # `env -C <MAIN_ROOT>` as a bare/quoted directory token (incl. `env -i -C` and
  # multi-space), provided it is NOT the WT_ROOT form. The trailing space|quote|end
  # boundary keeps a sibling repo (/repos/forge vs /repos/forgefinder) from
  # false-matching, and an `env -C <root>/subpath` absolute form stays on the
  # existing path (already caught via the literal "$MAIN_ROOT/").
  MAIN_ESC=$(printf '%s' "$MAIN_ROOT" | sed 's|[.[\*^$/]|\\&|g')
  WT_ESC=$(printf '%s' "$WT_ROOT" | sed 's|[.[\*^$/]|\\&|g')
  if grep -qE "(^|[[:space:]])env([[:space:]]+-[^[:space:]]*)*[[:space:]]+-C[[:space:]]+[\"']?${MAIN_ESC}[\"']?([[:space:]]|\$)" <<< "$CMD" \
     && ! grep -qE "(^|[[:space:]])env([[:space:]]+-[^[:space:]]*)*[[:space:]]+-C[[:space:]]+[\"']?${WT_ESC}" <<< "$CMD"; then
    REASON="text"
  elif grep -qF "$MAIN_ROOT/" <<< "$CMD"; then
    # A hit counts unless it continues into .claude/worktrees/ (a lexical test; the target check
    # below judges real worktree membership on resolved paths).
    NON_WT_HITS=$(echo "$CMD" \
      | grep -oE "${MAIN_ESC}/[^[:space:]\"\x27]*" \
      | grep -vcE "\.claude/worktrees/" || true)
    [[ "$NON_WT_HITS" -gt 0 ]] && REASON="text"
  fi
fi

# ════════════════════════════════════════════════════════════════════════════
# 2. TARGET CHECK (2026-10-13). dhx/lib/worktree-write-targets.js lists where each write lands —
#    redirects at any depth, tee / sed -i / dd of= / install operands — resolved in every
#    directory the shell may be in (a `cd` may fail, so the old one counts too) and through every
#    symlink, `~` and `..`. A landing counts as inside only when it is under THIS worktree's
#    canonical root (operator ruling: own worktree only, as the Edit/Write guard), and that root
#    is a real directory directly under the main checkout's .claude/worktrees/ (a root that is
#    itself a link onto main leaves nothing inside). A parser failure DENIES (operator ruling: a
#    containment guard does not go quiet when its analysis is down).
# ════════════════════════════════════════════════════════════════════════════
if [[ -z "$REASON" ]]; then
  mapfile -d '' -t CANON < <(realpath -m -z -- "$WT_ROOT" "$MAIN_ROOT" 2>/dev/null)
  WT_C="${CANON[0]:-}" MAIN_C="${CANON[1]:-}"
  INSIDE_OK=0
  if [[ -n "$WT_C" && -n "$MAIN_C" ]]; then
    LANE="${WT_C#"$MAIN_C"/.claude/worktrees/}"
    [[ "$LANE" != "$WT_C" && -n "$LANE" && "$LANE" != */* && ! -L "$WT_ROOT" ]] && INSIDE_OK=1
  fi
  SELF_DIR=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
  TARGETS_CLI="${DHX_WORKTREE_TARGETS_CLI:-$SELF_DIR/lib/worktree-write-targets.js}"
  REC=()
  ANALYSED=0
  # dhx-node-run.sh picks the first node that can start (a bare `node` on PATH can be the nvm
  # shim that exits 127 when nvm's default alias is broken; that file's header), so a broken PATH node does
  # not turn the fail-closed branch below into "deny every worktree write".
  NODE_RUN="$SELF_DIR/dhx-node-run.sh"
  if [[ -n "$MAIN_C" && -f "$NODE_RUN" && -f "$TARGETS_CLI" ]]; then
    mapfile -d '' -t REC < <(timeout 3 bash "$NODE_RUN" "$TARGETS_CLI" --cwd "$CWD" --home "${HOME:-/nonexistent}" <<< "$CMD" 2>/dev/null; printf '__rc=%s\0' "$?")
    if [[ ${#REC[@]} -gt 0 && "${REC[-1]}" == "__rc=0" ]]; then
      unset 'REC[-1]'
      (( ${#REC[@]} % 3 == 0 )) && ANALYSED=1
    fi
  fi
  if [[ "$ANALYSED" != "1" ]]; then
    REASON="Worktree-leak guard could not analyse this Bash command's write targets ($TARGETS_CLI failed, timed out or is missing), so a write from a worktree cwd is refused rather than left unchecked. Check that node runs and that file exists, then retry. cwd=$CWD command=$CMD"
  else
    for (( i = 0; i < ${#REC[@]}; i += 3 )); do
      L="${REC[i]}" W="${REC[i+1]}" FLAG="${REC[i+2]}"
      WHERE=""
      if [[ "$INSIDE_OK" == "1" && ( "$L" == "$WT_C" || "$L" == "$WT_C"/* ) ]]; then
        [[ "$FLAG" == "multilink" ]] && WHERE="a file in this worktree with a second hard link, whose other name can sit in the main checkout"
      elif [[ "$L" == "$MAIN_C"/.claude/worktrees/* ]]; then
        WHERE="under $MAIN_C/.claude/worktrees/ (another lane, or the lanes folder itself)"
      elif [[ "$L" == "$MAIN_C" || "$L" == "$MAIN_C"/* ]]; then
        WHERE="inside the main checkout $MAIN_C"
      fi
      if [[ -n "$WHERE" ]]; then
        # Operator ruling F2 (re-asked 2026-10-13): every cwd counts, so a relative target after a
        # cd is also judged from the directory before it. Say so, or the deny reads as wrong.
        CD_NOTE=""
        if [[ "$W" != /* && "$W" != "~"* ]] && grep -qE '(^|[^[:alnum:]_])(cd|pushd)([[:space:]]|$)' <<< "$CMD"; then
          CD_NOTE=" The directory the shell was in before the cd is judged too (a cd may fail), so a relative target counts from both; use an absolute path, or one without \`..\`."
        fi
        REASON="Worktree-leak guard: this Bash command writes \`$W\`, which resolves to $L — $WHERE, outside this session's worktree $WT_C (issue #36182 shell variant). The decision is made on the resolved path, so every spelling of it (absolute, through a symlink, ~, .., or after a cd) gets the same answer.$CD_NOTE Write inside this worktree, or make the change from a session whose cwd is the main checkout. cwd=$CWD command=$CMD"
        break
      fi
    done
  fi
fi

[[ -n "$REASON" ]] || exit 0
[[ "$REASON" == "text" ]] && REASON="Worktree-leak guard: Bash write-verb targets a main-repo path from a worktree cwd (issue #36182 shell variant). cwd=$CWD worktree=$WT_ROOT main-root=$MAIN_ROOT command=$CMD — use a path inside this worktree, or make the change from a session whose cwd is the main checkout."

# --- D-03: structured fail-closed deny (PreToolUse permissionDecision) ---
# CC processes JSON only on exit 0; a non-zero exit AFTER emitting deny-JSON would
# make CC discard the deny and let the tool THROUGH (the fail-open trap — strictly
# worse than exit 2). Build the JSON and printf BOTH inside the `if` condition
# (the test position is exempt from `set -e`), exit 0 immediately on a clean emit,
# and fall CLOSED to exit 2 if the emit fails (exit 2 still hard-blocks via stderr).
# Nothing executes between a successful printf and exit 0.
if DENY_JSON=$(jq -cn --arg r "$REASON" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' 2>/dev/null) \
   && printf '%s\n' "$DENY_JSON"; then
  exit 0
fi
echo "BLOCKED (fallback): worktree-leak guard could not emit structured deny; hard-blocking." >&2
exit 2
