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
# ALLOWLIST (2026-10-13, docs/decisions.md "The worktree Bash guard admits three deliberate
# cross-tree writes (2026-10-13)"). Exactly these main-checkout files may be written from a lane,
# judged on the RESOLVED landing, never from a lane whose root is a link, never a file with a
# second hard link:
#   - <main>/.planning/worktree-holds/<name>.json and <name>.json.tmp (one path segment), any
#     write, when <name> is this lane's own branch or the file does not exist yet — the
#     /dhx:worktree hold-state files (`hold` from inside a lane; a hand-run `start` that cd's to
#     main). An existing PEER lane's hold stays denied: finish merges into its `target`.
#   - <main>/dhx/nicegui/references/nicegui-CAPTURE.md, APPENDS ONLY (`>>`, `N>>`, `&>>`,
#     tee -a) — the skills /dhx:test CAPTURE drain. `>`, sed -i, dd, install there still deny.
# Both rules honour it. The target check skips an admitted landing. The text rule is re-run with
# the characters of every admitted top-level redirect target blanked out (byte spans from the
# analyser, which proves each span re-tokenizes to its target): a main path spelled anywhere else
# in the command — a cp destination, an interpreter string, a nested bash -c body, a tee operand
# — still denies. So a literal hold path next to the `mv` that names it again still denies.
# The env -C branch below does not consult it (no caller uses env -C; operator ruling).
#
# VARIABLE TARGETS stay unjudged: `hold` still writes through $HOLD_FILE, so it passes by the
# run-time gap, not by the allowlist. The CAPTURE drain spells its target `~/repos/skills/…`
# (unquoted, so judged) since 2026-10-13. Closing the variable gap is now safe for the allowlisted
# files — they would land on the allowlist — but it is its own change and needs its own replay.
# Scope note: `git` is NOT a write-verb here, so git-safe / `git -C "$ROOT"` are unaffected.
# History: reports/done/2026-07-08-worktree-bash-guard-gap-is-loadbearing-for-deliberate-cross-tree-writes.md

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
# 1. TEXT RULE (2026-04-19). A write verb anywhere plus the literal main root anywhere. It is the
#    only cover for python3 -c and the writers the parser does not model, and it also denies text
#    that merely names a main path (239 of 365 recorded denials) — narrowing that is its own
#    change. The one exception is the ALLOWLIST (header): a hit naming an allowlisted file waits
#    for the target check, which blanks admitted targets and runs this rule again.
# ════════════════════════════════════════════════════════════════════════════
MAIN_ESC=$(printf '%s' "$MAIN_ROOT" | sed 's|[.[\*^$/]|\\&|g')
WT_ESC=$(printf '%s' "$WT_ROOT" | sed 's|[.[\*^$/]|\\&|g')
# The literal main-root hits in $1 that do not continue into .claude/worktrees/ (a lexical test;
# the target check judges real worktree membership on resolved paths), one per line. A token ends
# at whitespace or a quote; until 2026-10-13 this class was spelled `\x27`, which a bracket
# expression reads as the four characters \ x 2 7, so every hit stopped at the first x, 2 or 7
# (the `x` of `dhx`) — harmless for the old count, fatal for matching the allowlist.
text_hits() {
  { grep -oE "${MAIN_ESC}/[^[:space:]\"']*" <<< "$1" || true; } | { grep -vE "\.claude/worktrees/" || true; }
}
TEXT_HITS=""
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
  if grep -qE "(^|[[:space:]])env([[:space:]]+-[^[:space:]]*)*[[:space:]]+-C[[:space:]]+[\"']?${MAIN_ESC}[\"']?([[:space:]]|\$)" <<< "$CMD" \
     && ! grep -qE "(^|[[:space:]])env([[:space:]]+-[^[:space:]]*)*[[:space:]]+-C[[:space:]]+[\"']?${WT_ESC}" <<< "$CMD"; then
    REASON="text"
  elif grep -qF "$MAIN_ROOT/" <<< "$CMD"; then
    TEXT_HITS=$(text_hits "$CMD")
    # A hit that cannot name an allowlisted file denies now, as before (no parser run); the rest
    # wait for the target check below.
    if [[ -n "$TEXT_HITS" ]] \
       && grep -qvE "/\.planning/worktree-holds/[^/]+\.json(\.tmp)?\$|/dhx/nicegui/references/nicegui-CAPTURE\.md\$" <<< "$TEXT_HITS"; then
      REASON="text"
    fi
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
      (( ${#REC[@]} % 5 == 0 )) && ANALYSED=1
    fi
  fi

  # --- ALLOWLIST (header). $1 resolved landing, $2 kind (append|write), $3 flag.
  CAPTURE_C="$MAIN_C/dhx/nicegui/references/nicegui-CAPTURE.md"
  HOLDS_C="$MAIN_C/.planning/worktree-holds/"
  # This lane's branch, from its own .git file and HEAD (no git process); empty when unknown.
  own_branch() {
    local g="" h=""
    [[ -f "$WT_C/.git" ]] || return 0
    { IFS= read -r g < "$WT_C/.git"; } 2>/dev/null || [[ -n "$g" ]] || return 0
    g="${g#gitdir: }"
    [[ "$g" == /* ]] || g="$WT_C/$g"
    { IFS= read -r h < "$g/HEAD"; } 2>/dev/null || [[ -n "$h" ]] || return 0
    [[ "$h" == "ref: refs/heads/"* ]] && printf '%s' "${h#ref: refs/heads/}"
    return 0
  }
  allowed() {
    [[ "$INSIDE_OK" == "1" && "$3" != "multilink" ]] || return 1
    if [[ "$1" == "$CAPTURE_C" ]]; then [[ "$2" == "append" ]]; return; fi
    [[ "$1" == "$HOLDS_C"* ]] || return 1
    local n="${1#"$HOLDS_C"}"
    [[ "$n" != */* ]] || return 1
    n="${n%.tmp}"
    [[ "$n" == ?*.json ]] || return 1
    [[ ! -e "$1" && ! -L "$1" ]] && return 0
    [[ -n "${OWN_BRANCH+x}" ]] || OWN_BRANCH=$(own_branch)
    [[ -n "$OWN_BRANCH" && "${n%.json}" == "$OWN_BRANCH" ]]
  }

  # A span (one target word in the command) is admitted when EVERY landing it produced is admitted
  # or inside this worktree — after a cd one word lands in several directories.
  declare -A SPAN_OK=()
  if [[ "$ANALYSED" == "1" ]]; then
    for (( i = 0; i < ${#REC[@]}; i += 5 )); do
      L="${REC[i]}" FLAG="${REC[i+2]}" KIND="${REC[i+3]}" SPAN="${REC[i+4]}"
      [[ "$SPAN" =~ ^[0-9]+:[0-9]+$ ]] || continue
      OK=0
      if allowed "$L" "$KIND" "$FLAG"; then OK=1
      elif [[ "$INSIDE_OK" == "1" && "$FLAG" != "multilink" && ( "$L" == "$WT_C" || "$L" == "$WT_C"/* ) ]]; then OK=1
      fi
      [[ "${SPAN_OK[$SPAN]:-1}" == "1" ]] && SPAN_OK[$SPAN]=$OK
    done
  fi
  # The command with every admitted span blanked, byte for byte (the analyser counts bytes).
  mask_spans() {
    local LC_ALL=C out="$1" k s e pad
    for k in "${!SPAN_OK[@]}"; do
      [[ "${SPAN_OK[$k]}" == "1" ]] || continue
      s=${k%%:*} e=${k#*:}
      (( e > s && e <= ${#out} )) || continue
      printf -v pad '%*s' $((e - s)) ''
      out="${out:0:s}${pad}${out:e}"
    done
    printf '%s' "$out"
  }
  if [[ -n "$TEXT_HITS" ]]; then
    # Analysis down: the text rule's own reason stands, as before the allowlist.
    if [[ "$ANALYSED" != "1" ]] || [[ -n "$(text_hits "$(mask_spans "$CMD")")" ]]; then
      REASON="text"
    fi
  fi
fi

if [[ -z "$REASON" ]]; then
  if [[ "$ANALYSED" != "1" ]]; then
    REASON="Worktree-leak guard could not analyse this Bash command's write targets ($TARGETS_CLI failed, timed out or is missing), so a write from a worktree cwd is refused rather than left unchecked. Check that node runs and that file exists, then retry. cwd=$CWD command=$CMD"
  else
    for (( i = 0; i < ${#REC[@]}; i += 5 )); do
      L="${REC[i]}" W="${REC[i+1]}" FLAG="${REC[i+2]}" KIND="${REC[i+3]}"
      WHERE=""
      if [[ "$INSIDE_OK" == "1" && ( "$L" == "$WT_C" || "$L" == "$WT_C"/* ) ]]; then
        [[ "$FLAG" == "multilink" ]] && WHERE="a file in this worktree with a second hard link, whose other name can sit in the main checkout"
      elif allowed "$L" "$KIND" "$FLAG"; then
        :
      elif [[ "$L" == "$MAIN_C"/.claude/worktrees/* ]]; then
        WHERE="under $MAIN_C/.claude/worktrees/ (another lane, or the lanes folder itself)"
      elif [[ "$L" == "$MAIN_C" || "$L" == "$MAIN_C"/* ]]; then
        WHERE="inside the main checkout $MAIN_C"
        [[ "$L" == "$CAPTURE_C" ]] && WHERE+=" (that file takes appends only from a lane: \`>>\` or \`tee -a\`)"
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
