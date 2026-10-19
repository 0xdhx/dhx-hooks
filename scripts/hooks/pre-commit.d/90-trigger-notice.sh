#!/usr/bin/env bash
# pre-commit.d/90-trigger-notice.sh — executable-triggers commit leaf shim (Phase 43, D-29).
#
# CANONICAL COPY. This file lives in cross-repo; the hooks repo (plan 43-17) and the skills repo
# (plan 43-18) carry BYTE-IDENTICAL copies. Nothing here may depend on cross-repo beyond the leaf
# resolution order below — edit this copy and re-roll the others, never fork one.
#
# WHAT: when a commit stages a file that an active backlog brief's own `trigger_when` names, print
# that brief's notice on stderr, which git passes through to whoever ran the commit (an agent's
# Bash tool result). The work lives in triggers-leaf.cjs; this shim gates, bounds and contains it.
#
# WHY WARN, NEVER BLOCK: the notice is relevance, not a verdict. The dispatcher
# (scripts/hooks/pre-commit) blocks the commit on the FIRST non-zero leaf, so an advisory leaf must
# never propagate a failure. The `90-` prefix runs it LAST, so a commit an earlier leaf blocks
# prints nothing from here.
#
# FAIL MODE: open on every path of a WHOLE copy (a truncated copy is the D-65 case below: it runs
# nothing, but a cut inside `main` is a parse error the dispatcher reports as a block). Canary state file absent -> exit 0 before any node spawn (the
# trial ships dark, D-03; DHX_TRIGGERS_SENTINEL=1 is the only bypass). No leaf, no node, or no
# `timeout` binary -> exit 0. The leaf runs under `timeout -k 0.5 1` (the 1 s deadline covers node
# startup; the dispatcher has no per-leaf timeout, so the leaf owns its deadline), its exit status
# is never propagated, and this script ends `exit 0`.
#
# A KILLED LEAF STILL LEAVES A TRACE (D-60): when `timeout` ends the leaf (status 124, or 137 after
# the KILL), this shim appends ONE telemetry line itself — caller `commit`, outcome `timeout`,
# error_class `shim-kill`, with the committing repo, the session and `staged_n`/`staged_sha` — so
# the CAN-08 sweep can attribute the commit instead of reading it as silent. It is the one bash
# writer of the plan 43-05 Telemetry schema: one `>>` printf of one line, `transport` written as
# `http` literally, `trial` and `epoch` taken from state.json by the `read` builtin (the first
# `"trial_id":"t<N>"` and the FIRST `"epoch":<N>` match — the state writers keep `epoch` before
# `epochs`). Every value interpolated into the line is either a number, a sha256 hex, or an id that
# passed the validId rule AND holds only [A-Za-z0-9._-], so printf needs no JSON escaping; anything
# else is written as null. Every step is guarded: the shim still ends `exit 0`.
#
# THE KILL LINE NEVER HOLDS A COMMIT (D-134, its bounds D-137): it reads state.json only when that is a
# regular, readable file (`-f` and `-r`; a FIFO there reads as no state: trial null, epoch 0), appends
# only to a regular file or an absent path (a FIFO, a directory or a dangling symlink at today's file is
# skipped), and creates no file of its own (the staged list is read from a pipe into an array). Three
# bounds: `git rev-parse` runs under `timeout --foreground -k 0.2 1.0`, the staged diff under
# `timeout --foreground -k 0.2 0.5`, and the WHOLE call as one child under `timeout -k 0.2 2.5`, so an
# entry swapped in between a test and its open, a git that never returns or a blocked append is ended by
# a bound: a commit waits at most about 4.2 s on this shim (the leaf's 1.5 s, then the kill line's 2.7 s).
# The line is sweep-matchable (`repo` and `staged_sha` both set, so the CAN-08 sweep maps the kill to its
# commit) whenever `rev-parse` answers in under 1.0 s and the diff in under 0.5 s, however the two add
# up; past either bound that field is written null and the sweep reads the commit `silent` (residual
# T-43-529). The hooks and skills copies are byte copies of this file, rolled after each change here
# (D-29).
#
# WHY THE WHOLE BODY IS ONE FUNCTION (D-65): bash reads a function definition whole before it runs
# any of it. A copy of this file truncated anywhere inside `main() { … }` is a parse error, and one
# truncated after the closing brace defines `main` without calling it — either way it runs nothing,
# never a prefix of the body. The parse error exits 2, so the dispatcher BLOCKS that commit, naming
# this leaf, until the file is whole again (a save in progress on the live primary); the cut after
# the brace exits 0. The last line is the only call. Plan 43-18 cuts these bytes at several
# offsets and plans 43-17/43-18 copy them byte for byte.
#
# LEAF RESOLUTION, in order: $DHX_TRIGGERS_LEAF; this shim's own repo
# scripts/triggers/triggers-leaf.cjs (three levels above the shim's real path); then
# $HOME/.claude/dhx-tools/triggers-leaf.cjs (the provisioned symlink the skills and hooks copies use).
#
# ESCAPE HATCH: `git commit --no-verify` skips every leaf (standard git). To silence only this one,
# stop the canary (`canary stop`), which removes the state file.

set -u

main() {
  # safe_id <value>: the value when it passes validId (non-empty, no `/`, `\`, `..` or NUL) AND
  # holds only [A-Za-z0-9._-]; otherwise empty (written as null).
  safe_id() {
    case "$1" in
      ''|*..*) return 0 ;;
    esac
    [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]] && printf '%s' "$1"
    return 0
  }

  # shim_kill_line <data dir>: append the D-60 timeout line. Never fails the shim.
  shim_kill_line() {
    local data="$1" dir file ts line="" trial="null" epoch=0 route=normal common base repo sess n sha
    local -a staged=()
    dir="$data/telemetry"
    file="$dir/$(date +%Y-%m-%d).jsonl"
    ts="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" || return 0

    if [ -f "$data/state.json" ] && [ -r "$data/state.json" ]; then
      IFS= read -r line < "$data/state.json" || true
    fi
    if [[ "$line" =~ \"trial_id\":\"(t[0-9]+)\" ]]; then trial="\"${BASH_REMATCH[1]}\""; fi
    if [[ "$line" =~ \"epoch\":([0-9]+) ]]; then epoch="${BASH_REMATCH[1]}"; fi
    [ "${DHX_TRIGGERS_SENTINEL:-}" = "1" ] && route=sentinel

    common="$(timeout --foreground -k 0.2 1.0 git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
    base="${common##*/}"
    if [ "$base" = ".git" ]; then base="${common%/.git}"; base="${base##*/}"; else base="${base%.git}"; fi
    repo="$(safe_id "$base")"
    sess="$(safe_id "${CLAUDE_CODE_SESSION_ID:-}")"

    # staged_sha: the plan 43-05 definition — paths sorted BYTEWISE (LC_ALL=C), each followed by NUL.
    # ONE git call, bounded: a killed leaf most likely means slow git, so this path must not stack
    # two more unbounded diffs on top of it. Failure or timeout writes staged_n 0 and staged_sha null.
    # The list is read from a pipe into an array (no file), its status from `wait`; nothing staged
    # hashes the empty input.
    n=0; sha=""
    mapfile -d '' -t staged < <(timeout --foreground -k 0.2 0.5 git diff --cached -z --name-only --no-renames 2>/dev/null)
    if wait "$!"; then
      n=${#staged[@]}
      sha="$( { [ "$n" -eq 0 ] || printf '%s\0' "${staged[@]}"; } | LC_ALL=C sort -z | sha256sum | cut -d' ' -f1)" || sha=""
    fi
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || sha=""

    (umask 077; mkdir -p "$dir") || return 0
    # D-134: append only to a regular file or an absent, non-symlink path (a FIFO, a directory or a
    # dangling symlink is left alone, never opened).
    if ! { [ -f "$file" ] || { [ ! -e "$file" ] && [ ! -L "$file" ]; }; }; then return 0; fi
    (umask 077; printf '{"v":1,"ts":"%s","caller":"commit","transport":"http","epoch":%s,"trial":%s,"route":"%s","repo":%s,"session":%s,"outcome":"timeout","error_class":"shim-kill","briefs":[],"truncated":false,"staged_n":%s,"staged_sha":%s}\n' \
      "$ts" "$epoch" "$trial" "$route" \
      "$( [ -n "$repo" ] && printf '"%s"' "$repo" || printf null )" \
      "$( [ -n "$sess" ] && printf '"%s"' "$sess" || printf null )" \
      "$n" \
      "$( [ -n "$sha" ] && printf '"%s"' "$sha" || printf null )" >> "$file") || return 0
    return 0
  }

  local data leaf self root rc
  data="${DHX_TRIGGERS_DATA_DIR:-${HOME:-}/.local/share/dhx/triggers}"

  if [ "${DHX_TRIGGERS_SENTINEL:-}" != "1" ]; then
    [ -e "$data/state.json" ] || exit 0
  fi

  leaf="${DHX_TRIGGERS_LEAF:-}"
  if [ -z "$leaf" ]; then
    self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")"
    root="$(cd "$(dirname "$self")/../../.." 2>/dev/null && pwd)" || root=""
    if [ -n "$root" ] && [ -f "$root/scripts/triggers/triggers-leaf.cjs" ]; then
      leaf="$root/scripts/triggers/triggers-leaf.cjs"
    else
      leaf="${HOME:-}/.claude/dhx-tools/triggers-leaf.cjs"
    fi
  fi

  [ -f "$leaf" ] || exit 0
  command -v node >/dev/null 2>&1 || exit 0
  command -v timeout >/dev/null 2>&1 || exit 0

  timeout -k 0.5 1 node "$leaf" </dev/null
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
    # D-134, D-137: the whole kill line runs as ONE child under its own bound — the two function bodies
    # handed to `bash -c` by `declare -f`, under `set -u` — so no read, git call or append inside it can
    # hold the commit. This outer `timeout` (deliberately not `--foreground`) puts the child in a process
    # group of its own and signals that whole group; the two inner bounds run `--foreground`, so they and
    # their git stay in this group and its TERM and KILL reach them too (an inner `timeout` without that
    # flag leads a group of its own and outlives the outer kill, measured).
    timeout -k 0.2 2.5 bash -c "set -u; $(declare -f safe_id shim_kill_line); shim_kill_line \"\$1\"" _ "$data" 2>/dev/null || true
  fi
  exit 0
}

main "$@"
