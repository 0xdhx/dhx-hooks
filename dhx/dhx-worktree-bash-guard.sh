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
#      Kept whole: it is the only cover for python3 -c. It also denies text that only NAMES a main
#      path (239 of 365 recorded denials, 2026-10-13). cp, mv, rm and the other verbs below are NOT
#      write verbs here: `cp <main>/x /tmp/x` reads main, so they are judged by where they land.
#   2. TARGET CHECK (2026-10-13): dhx/lib/worktree-write-targets.js lists where each write lands
#      (redirects at any depth; tee / sed -i / dd of= / install operands; and since the bare-cp
#      change, cp / mv / ln / link / rsync / rm / rmdir / unlink / mkdir / touch / truncate / chmod /
#      perl -i — its MODELLED list, an enumerated set, not a complete one), resolved through
#      symlinks, `~`, `..` and every directory a `cd` may leave the shell in. A landing outside
#      THIS worktree's canonical root and inside the main checkout (sibling worktrees included)
#      denies — a moved-away or deleted entry too (kind `remove`, operator ruling F2); so does an
#      in-place write to a file with a second hard link, wherever it lands (`multilink`: its other
#      name can sit in main). A recursive cp / rsync also checks the existing destination entries
#      on the copy's own path (F4), entering source links the copy follows (cp -L by last-wins,
#      rsync -L / -k / --copy-unsafe-links); past its entry budget (spent only on entries that
#      already stand) it reports `unverified` and denies wherever the destination is (rulings F1 +
#      F2 of the 2026-10-13 flagged-landings change). cp --parents and rsync -R / -d / --old-dirs /
#      --files-from to a local destination are refused whole (`unplaced`, ruling F3 of the
#      2026-10-13 source-link change). If the analysis cannot run, a write-shaped call is
#      denied with the reason. docs/decisions.md "The worktree Bash guard judges cp, mv, rsync and
#      the other file-changing commands (2026-10-13)".
# Known gaps (stated, measured 2026-10-13):
#   - node|ruby|perl -e and a ~-spelled python3 -c are not judged (operator ruling F3: matching ~
#     inside interpreter programs fired on 5 recorded lane calls, all perl substitution data)
#   - a verb outside the MODELLED list (tar -C, unzip -d, patch, …) is not judged
#   - a target completed at run time ($VAR, $(…), ~user, an xargs -I placeholder other than {}) is
#     not judged — see below
#   - a link this same command creates before writing through it (`ln -s … l; echo > l/x`)
#   - a link swapped in between this hook and the write (no PreToolUse hook closes that)
#   - a hard link inside a tree that chmod -R or touch changes (touch changes times only)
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
#   - GSD's two lane-state files in THIS lane's own git admin folder (2026-10-13, later; docs/decisions.md
#     "The worktree Bash guard admits GSD's two lane-state files (2026-10-13)"): gsd-spawn-toplevel,
#     any write; gsd-plan-head-before-<one segment>, CREATE-ONLY (GSD keeps the first base it
#     records; a deny on an existing one says so). Every other file there (HEAD, index, gitdir, …)
#     and every other lane's folder still deny.
# Lane identity (own_gitdir, both the hold and the GSD entries): the admin folder must be a real
# folder directly under <main>/.git/worktrees/, named by the lane's .git (a plain file) and naming
# the lane back in its gitdir file. The lane's .git alone is the lane's to rewrite.
# Both rules honour it. The target check skips an admitted landing. The text rule is re-run with
# the characters of every admitted top-level redirect target blanked out (byte spans from the
# analyser, which proves each span re-tokenizes to its target): a main path spelled anywhere else
# in the command — a cp destination, an interpreter string, a nested bash -c body, a tee operand
# — still denies. So a literal hold path next to the `mv` that names it again still denies. A text
# deny naming this lane's own GSD file says how to write it (literal redirect target, named once).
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
# Every head the analyser models (worktree-write-targets.js MODELLED) also wakes it, matched on a
# copy with quotes and backslashes removed: the shell runs `'cp'`, `c""p` and `\cp` as cp (2026-10-13,
# pre-steer pass: a quoted head slipped the old gate). The text rule above does not see these verbs —
# `cp <main>/x /tmp/x` is a read from main and is judged by where it lands.
if [[ "$WRITE_SHAPED" != "1" ]]; then
  DEQUOTED=$(tr -d "\"'\\\\" <<< "$CMD")
  if grep -qE '(^|[^[:alnum:]_-])(cp|mv|ln|link|rsync|rm|rmdir|unlink|mkdir|touch|truncate|chmod|perl|tee|dd|install)([[:space:]]|$)' <<< "$DEQUOTED" \
     || grep -qE '(^|[^[:alnum:]_])sed[[:space:]]+(-[[:alnum:]]*i|[^-][^[:space:]]*[[:space:]]+-[[:alnum:]]*i)' <<< "$DEQUOTED"; then
    WRITE_SHAPED=1
  fi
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
# Canonical lane root, main root and the main checkout's own git admin folder (.git/worktrees/),
# computed once. Shared by the target check and the deny wording at the end.
canon_roots() {
  [[ -n "${MAIN_C+x}" ]] && return 0
  local -a canon=()
  mapfile -d '' -t canon < <(realpath -m -z -- "$WT_ROOT" "$MAIN_ROOT" 2>/dev/null)
  WT_C="${canon[0]:-}" MAIN_C="${canon[1]:-}"
  ADMIN_C="$MAIN_C/.git/worktrees/"
  return 0
}
# This lane's git admin folder, proven without a git process: a real folder directly under the main
# checkout's own .git/worktrees/ (a lane cannot create one there), named by the lane's .git — a plain
# file, not a link — and naming this lane's .git back in its own gitdir file (git's back-link; a
# relative one is relative to the admin folder, `git worktree repair --relative-paths`). A lane's
# .git is its own to rewrite, so the pointer alone proves nothing: pointed at a peer's folder, the
# back-link disagrees; pointed at a folder the lane made, the folder is not under .git/worktrees/.
# Prints nothing when any part fails, so nothing is admitted on it. 2026-10-13 (Codex pre-steer
# pass: the hold rule shipped that morning trusted the pointer alone).
own_gitdir() {
  local g="" b="" gd=""
  [[ -n "$WT_C" && -f "$WT_C/.git" && ! -L "$WT_C/.git" ]] || return 0
  { IFS= read -r g < "$WT_C/.git"; } 2>/dev/null || [[ -n "$g" ]] || return 0
  [[ "$g" == "gitdir: "?* ]] || return 0
  g="${g#gitdir: }"
  [[ "$g" == /* ]] || g="$WT_C/$g"
  gd=$(realpath -e -- "$g" 2>/dev/null) || return 0
  [[ "$gd" == "$ADMIN_C"?* && "${gd#"$ADMIN_C"}" != */* && -d "$gd" ]] || return 0
  { IFS= read -r b < "$gd/gitdir"; } 2>/dev/null || [[ -n "$b" ]] || return 0
  [[ "$b" == /* ]] || b="$gd/$b"
  b=$(realpath -m -- "$b" 2>/dev/null) || return 0
  [[ "$b" == "$WT_C/.git" ]] && printf '%s' "$gd"
  return 0
}
# Sets OWN_GD once in this shell; true when this lane's admin folder is proven.
gitdir_ready() {
  [[ -n "${OWN_GD+x}" ]] || OWN_GD=$(own_gitdir)
  [[ -n "$OWN_GD" ]]
}
# GSD's two lane-state names in the admin folder (gsd-executor.md: the #3097 drift sentinel and
# the #3968 plan commit ledger). Git reads neither.
GSD_LEDGER_RE='^gsd-plan-head-before-[A-Za-z0-9._-]+$'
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
    # wait for the target check below. A token runs on through a `;`, `&`, `|` or `)` written
    # straight after the path (`> f; next`), so those are dropped from the end before matching —
    # this only decides whether to wait; the verdict is the masked re-run below, which blanks the
    # analyser's exact target bytes and nothing more (2026-10-13: `> <ledger>; next` denied here).
    if [[ -n "$TEXT_HITS" ]] \
       && grep -qvE "/\.planning/worktree-holds/[^/]+\.json(\.tmp)?\$|/dhx/nicegui/references/nicegui-CAPTURE\.md\$|/\.git/worktrees/[^/]+/gsd-(spawn-toplevel|plan-head-before-[A-Za-z0-9._-]+)\$" \
            <<< "$(sed -E 's/[;&|)]+$//' <<< "$TEXT_HITS")"; then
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
  canon_roots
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
  # This lane's branch, from the HEAD of its PROVEN admin folder (own_gitdir; no git process);
  # empty when unknown.
  own_branch() {
    local h=""
    [[ -n "$OWN_GD" ]] || return 0
    { IFS= read -r h < "$OWN_GD/HEAD"; } 2>/dev/null || [[ -n "$h" ]] || return 0
    [[ "$h" == "ref: refs/heads/"* ]] && printf '%s' "${h#ref: refs/heads/}"
    return 0
  }
  # $2 is 'remove' for a moved-away or deleted entry (operator ruling F2, 2026-10-13): only a lane's
  # own hold file may be removed; CAPTURE, the sentinel and the ledger may not.
  allowed() {
    [[ "$INSIDE_OK" == "1" && -z "$3" ]] || return 1
    if [[ "$1" == "$CAPTURE_C" ]]; then [[ "$2" == "append" ]]; return; fi
    if [[ "$1" == "$ADMIN_C"* ]]; then
      # GSD's lane-state files, in this lane's own admin folder only: the sentinel takes any
      # write; the ledger only a first one (GSD keeps the base it recorded first).
      [[ "$2" != "remove" ]] || return 1
      gitdir_ready && [[ "$1" == "$OWN_GD"/* ]] || return 1
      local f="${1#"$OWN_GD"/}"
      [[ "$f" == "gsd-spawn-toplevel" ]] && return 0
      [[ "$f" =~ $GSD_LEDGER_RE ]] || return 1
      [[ ! -e "$1" && ! -L "$1" ]]
      return
    fi
    [[ "$1" == "$HOLDS_C"* ]] || return 1
    local n="${1#"$HOLDS_C"}"
    [[ "$n" != */* ]] || return 1
    n="${n%.tmp}"
    [[ "$n" == ?*.json ]] || return 1
    [[ ! -e "$1" && ! -L "$1" ]] && return 0
    gitdir_ready || true
    [[ -n "${OWN_BRANCH+x}" ]] || OWN_BRANCH=$(own_branch)
    [[ -n "$OWN_BRANCH" && "${n%.json}" == "$OWN_BRANCH" ]]
  }
  # An existing ledger in this lane's own admin folder (create-only: say so in the deny).
  own_ledger_exists() {
    [[ "$1" == "$ADMIN_C"* ]] && gitdir_ready && [[ "$1" == "$OWN_GD"/* && "${1#"$OWN_GD"/}" =~ $GSD_LEDGER_RE ]] \
      && [[ -e "$1" || -L "$1" ]]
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
      elif [[ "$INSIDE_OK" == "1" && -z "$FLAG" && ( "$L" == "$WT_C" || "$L" == "$WT_C"/* ) ]]; then OK=1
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
    FIX_ML="Write a new file instead: \`cp --remove-destination\`, or \`mv\` a fresh file over it (an \`rm\` earlier in the same command does not count)."
    FIX_UV="Copy into a fresh folder, or name the files."
    for (( i = 0; i < ${#REC[@]}; i += 5 )); do
      L="${REC[i]}" W="${REC[i+1]}" FLAG="${REC[i+2]}" KIND="${REC[i+3]}"
      WHERE="" FIX="" OUTSIDE=", outside this session's worktree $WT_C"
      # A copy mode that keeps source path prefixes or changes depth (operator ruling F3,
      # 2026-10-13): where it lands is not modelled, so it is refused wherever the destination is.
      if [[ "$FLAG" == "unplaced" ]]; then
        REASON="Worktree-leak guard: this Bash command copies into \`$W\` (resolves to $L) with an option that keeps the source's path or changes the copy's depth (cp --parents; rsync -R/--relative, -d/--dirs, --old-dirs, --files-from), so the guard cannot check where it lands for links or hard links into the main checkout $MAIN_C. Copy without that option into an explicit destination folder (mkdir -p it first), or make the change from a session whose cwd is the main checkout. cwd=$CWD command=$CMD"
        break
      fi
      if [[ "$INSIDE_OK" == "1" && ( "$L" == "$WT_C" || "$L" == "$WT_C"/* ) ]]; then
        [[ "$FLAG" == "multilink" ]] && WHERE="a file in this worktree with a second hard link, whose other name can sit in the main checkout" FIX="$FIX_ML" OUTSIDE=""
        [[ "$FLAG" == "unverified" ]] && WHERE="a recursive copy into this worktree whose existing destination tree could not be checked in full (too many entries, or a folder it could not read) for links or hard links into the main checkout" FIX="$FIX_UV" OUTSIDE=""
      elif allowed "$L" "$KIND" "$FLAG"; then
        :
      elif [[ "$L" == "$MAIN_C"/.claude/worktrees/* ]]; then
        WHERE="under $MAIN_C/.claude/worktrees/ (another lane, or the lanes folder itself)"
      elif [[ "$L" == "$MAIN_C" || "$L" == "$MAIN_C"/* ]]; then
        WHERE="inside the main checkout $MAIN_C"
        [[ "$L" == "$CAPTURE_C" ]] && WHERE+=" (that file takes appends only from a lane: \`>>\` or \`tee -a\`)"
        own_ledger_exists "$L" && WHERE+=" (this lane's GSD commit ledger already exists, and GSD keeps the first base it recorded: read it, do not rewrite it)"
      # A flag on a landing outside both this lane and main denies too (operator rulings F1 + F2 of
      # the flagged-landings change, 2026-10-13): a hard link's other name, or a link deep in the
      # tree, can carry the write into main from anywhere.
      elif [[ "$FLAG" == "multilink" ]]; then
        WHERE="a file with a second hard link (a second name for the same file) that this command changes in place; the guard cannot see where the other name is, and in the main checkout $MAIN_C it would change too" FIX="$FIX_ML"
      elif [[ "$FLAG" == "unverified" ]]; then
        WHERE="a recursive copy into a folder whose existing tree could not be checked in full (too many entries, or a folder it could not read) for links or hard links into the main checkout $MAIN_C" FIX="$FIX_UV"
      fi
      if [[ -n "$WHERE" ]]; then
        # Operator ruling F2 (re-asked 2026-10-13): every cwd counts, so a relative target after a
        # cd is also judged from the directory before it. Say so, or the deny reads as wrong.
        CD_NOTE=""
        if [[ "$W" != /* && "$W" != "~"* ]] && grep -qE '(^|[^[:alnum:]_])(cd|pushd)([[:space:]]|$)' <<< "$CMD"; then
          CD_NOTE=" The directory the shell was in before the cd is judged too (a cd may fail), so a relative target counts from both; use an absolute path, or one without \`..\`."
        fi
        VERB="writes"
        [[ "$KIND" == "remove" ]] && VERB="moves or deletes"
        # A flagged landing closes with its own fix only (operator rulings of the deny-tail change,
        # 2026-10-13): the location remedy below would name a second fix, and inside the lane a wrong one.
        REASON="Worktree-leak guard: this Bash command $VERB \`$W\`, which resolves to $L — $WHERE$OUTSIDE (issue #36182 shell variant). The decision is made on the resolved path, so every spelling of it (absolute, through a symlink, ~, .., or after a cd) gets the same answer.$CD_NOTE ${FIX:-Write inside this worktree, or make the change from a session whose cwd is the main checkout.} cwd=$CWD command=$CMD"
        break
      fi
    done
  fi
fi

[[ -n "$REASON" ]] || exit 0
# A text-rule deny that names one of THIS lane's GSD state files says how to write it so it passes
# (operator ruling 2026-10-13: 35 of 70 recorded GSD ledger denies held the path in a variable or
# named it twice, and 67 of 70 agents never retried). Never for HEAD, other admin files, or a peer.
GSD_NOTE=""
if [[ "$REASON" == "text" && "$CMD" == *"/.git/worktrees/"* ]]; then
  canon_roots
  if [[ -n "$MAIN_C" ]] && gitdir_ready; then
    while IFS= read -r H; do
      H="${H%%[;)&|]*}"
      C=$(realpath -m -- "$H" 2>/dev/null) || continue
      N="${C#"$OWN_GD"/}"
      if [[ "$C" == "$OWN_GD"/* && "$N" =~ $GSD_LEDGER_RE ]] && [[ -e "$C" || -L "$C" ]]; then
        GSD_NOTE=" This lane's GSD commit ledger $C already exists, and GSD keeps the first base it recorded: read it in a separate call, do not rewrite it."
        break
      fi
      if { [[ "$C" == "$OWN_GD"/* ]] && [[ "$N" == "gsd-spawn-toplevel" || "$N" =~ $GSD_LEDGER_RE ]]; } \
         || { [[ "$C" == "$OWN_GD" ]] && [[ "$CMD" =~ /gsd-(spawn-toplevel|plan-head-before-) ]]; }; then
        GSD_NOTE=" This lane's GSD state files in $OWN_GD (gsd-spawn-toplevel, and a new gsd-plan-head-before-<phase>-<plan>) may be written from here: give the literal path as the redirect target (\`git rev-parse HEAD > <path>\`), name it nowhere else in that command, and read it back in a separate call."
      fi
    done < <(if [[ -n "$TEXT_HITS" ]]; then printf '%s\n' "$TEXT_HITS"; else text_hits "$CMD"; fi)
  fi
fi
[[ "$REASON" == "text" ]] && REASON="Worktree-leak guard: Bash write-verb targets a main-repo path from a worktree cwd (issue #36182 shell variant). cwd=$CWD worktree=$WT_ROOT main-root=$MAIN_ROOT command=$CMD — use a path inside this worktree, or make the change from a session whose cwd is the main checkout.$GSD_NOTE"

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
