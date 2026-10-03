#!/usr/bin/env bash
#
# dhx-pkg-install-filter.sh — PostToolUse:Bash output-reducer.
# Patterns: HP-040, HP-074
#
# After a package-manager INSTALL (npm/pnpm/yarn install|add|ci, pip/pip3
# install, python -m pip install, uv pip install) SUCCEEDS, replaces what the
# model sees of the tool result with the install's summary. A FAILED install is
# never touched. This cuts Claude's tool-output context cost on a frequent,
# noisy, universal command class.
#
# Mechanism: CC's PostToolUse output-replacement contract (HP-074) —
# hookSpecificOutput.updatedToolOutput, a SCHEMA-MATCHING Bash output object
# ({stdout, stderr, interrupted, isImage, noOutputExpected, …}); CC replaces the
# result before it enters the transcript. A plain string, or any object the Bash
# output schema rejects, is not applied. This hook therefore re-emits the
# ORIGINAL tool_response with only .stdout (the summary) and .stderr (cleared,
# because it was folded into the summary's input) overridden.
#
# Failure passthrough is STRUCTURAL, not coded: a non-zero exit routes to the
# PostToolUseFailure event, which this hook is not registered on and where CC
# drops any updatedToolOutput anyway (HP-074, re-confirmed CC 2.1.288). So a
# failed install's cause — a version conflict, a native wheel / node-gyp build
# traceback, an arbitrary block that no signature can describe (HP-040) —
# always reaches the model in full. The hook additionally emits {} for any
# payload that is not a PostToolUse event, so a stale PreToolUse registration
# in a not-yet-reloaded session is inert rather than harmful.
#
# History: until 2026-10-02 this hook was a PreToolUse:Bash COMMAND rewriter
# (it wrapped the install in a capture that branched on ${PIPESTATUS[0]}). That
# made it one of two PreToolUse:Bash updatedInput producers, which CC resolves
# in completion order — the race and whole-object field-drop classes in
# .planning/backlog/shipped/2026-08-18-*. On the output side it touches no
# command and no tool_input field, so neither class can reach it. See
# docs/decisions.md "pkg-install reducer moves to PostToolUse".
#
# FAIL-OPEN: emits {} (the raw result stands) on any error, missing dep,
# non-candidate command, background / interrupted / image / persisted-to-disk
# result, or summarizer failure. A broken reducer must never hide output.
#
set -uo pipefail

emit_noop() { printf '{}'; exit 0; }

command -v jq >/dev/null 2>&1 || emit_noop

input=$(cat) || emit_noop

# One jq call: the structural gate AND the command. Empty output = not ours.
#  - PostToolUse only (a PreToolUse or PostToolUseFailure payload is inert).
#  - a real foreground result: not backgrounded (the result is a task notice,
#    not install output), not interrupted, not an image, and not persisted to
#    disk (the model then holds a path + preview, not the output).
cmd=$(printf '%s' "$input" | jq -r '
  if .hook_event_name == "PostToolUse" and .tool_name == "Bash"
     and (.tool_response | type) == "object"
     and (.tool_response.stdout | type) == "string"
     and .tool_response.interrupted != true
     and .tool_response.isImage != true
     and .tool_response.persistedOutputPath == null
     and .tool_response.backgroundTaskId == null
     and .tool_input.run_in_background != true
  then .tool_input.command // empty else empty end' 2>/dev/null) || emit_noop
[ -n "$cmd" ] || emit_noop

# --- Bypass: anything already output-shaped or compound. ---------------------
# Compound commands are bypassed because the summarizer only models install
# output — compacting `npm install && npm run build` would feed the build's
# output through the summarizer and eat it. Separators: `&&`/`||`/`;`/`|`, bare
# `&`, `(`, `)`, backticks, and NEWLINE (a newline separates commands exactly
# like `;`, and ~half of all Bash calls are multi-line). Redirections bail too:
# `npm install 2>&1` / `> log` is the caller shaping output themselves, and is
# the documented way to get an install's raw output past this hook.
case "$cmd" in
  *"|"*|*">"*|*"<"*|*";"*|*"&"*|*"("*|*")"*|*'`'*|*$'\n'*) emit_noop ;;
  *"--json"*|*"--silent"*|*"--quiet"*|*" -q"*|*"--no-progress"*|*"--dry-run"*|*"--help"*|*" -h"*) emit_noop ;;
esac

# --- Command head: strip env assignments and COMMAND-PREFIX wrappers. ---------
# The install must be the command HEAD, after peeling (repeatably, in any
# order): leading whitespace, `NAME=value` assignments, and the wrapper set
#   sudo [opts]  · timeout [opts] DURATION · time [-p] (and /usr/bin/time -o/-f)
#   env [opts]   · nice [-n N|-N]          · nohup · command [-p]
#   stdbuf -oL / -o L                       · poetry run · uv run [opts]
# each with its own argument grammar (an option that takes a value consumes the
# next word). Anything else stops the peel, and an install token in ARGUMENT
# position (`echo pip install six`) is not an install.
#
# Head-anchoring here is about correctness of the summary (only install output
# goes through the summarizer), no longer about producer disjointness: this
# hook emits no updatedInput, so it cannot race the PreToolUse:Bash input
# producers. The wrapper set was dropped from 2026-08-23 to 2026-10-02 only
# because, on the input side, every stripped wrapper was a new way to collide
# with dhx-pytest-cgroup-cap.sh.
#
# Deliberately NOT stripped: `xargs` (the install is built from stdin, so its
# output shape is not the summarizer's), LOOKUP modes that exit 0 without running
# the command (`command -v/-V`, `sudo -l/-ll/-V/-v/-K`, `sudo -e` (sudoedit), any
# wrapper's `--version` or an abbreviation of it, `time -V`, `uv run -V`),
# `env -S` / `--split-string` (re-splits a string),
# and wrapper options outside the grammar below (the peel stops, the hook emits
# {}: a lost optimization, never a wrong one).

W=""; R=""
peel() { # split $c into its first shell WORD W (raw, quotes kept) and the rest R (left-trimmed)
  # Quote-aware: '...' is literal, "..." honours backslash escapes, and an unquoted
  # backslash escapes the next character, so `-f "%e seconds"` is two words, not
  # three. An unterminated quote or a trailing backslash is not a word: fail.
  local s="${c#"${c%%[![:space:]]*}"}" i=0 n q="" ch
  n=${#s}; [ "$n" -gt 0 ] || return 1
  while [ "$i" -lt "$n" ]; do
    ch=${s:i:1}
    if [ -n "$q" ]; then
      if [ "$ch" = "$q" ]; then q=""
      elif [ "$q" = '"' ] && [ "$ch" = '\' ]; then i=$((i + 1)); fi
    else
      case "$ch" in
        [[:space:]]) break ;;
        "'"|'"') q=$ch ;;
        '\') i=$((i + 1)) ;;
      esac
    fi
    i=$((i + 1))
  done
  [ -z "$q" ] && [ "$i" -le "$n" ] || return 1
  W=${s:0:i}; R=${s:i}; R="${R#"${R%%[![:space:]]*}"}"
}

# lmatch <given long name> <a|b|c> — true when the given name is one of the
# names or an abbreviation of one: GNU getopt_long accepts any unambiguous prefix
# (`--ver` is `--version`, `--form` is `--format`).
lmatch() {
  local g="$1" n IFS='|'
  [ -n "$g" ] && [ -n "$2" ] || return 1
  for n in $2; do [[ $n == "$g"* ]] && return 0; done
  return 1
}

# skip_opts <short letters taking a value> <long names taking a value, a|b>
#           [rejected long names, a|b] [rejected short letters]
# Peels option words off $c until a non-option word. `--` ends options. A long
# option that names or abbreviates a rejected name, or a short option LETTER in
# the reject set (lookup modes: `sudo -l`, `--version`, `command -v`), makes the
# command unclassifiable; a long option that names or abbreviates a value-taking
# name takes the next word unless it carries `=value`.
# A short-option cluster is read the way getopt reads it, letter by letter: the
# first letter that takes a value takes the rest of the word as that value
# (`stdbuf -oL`, `sudo -uroot`), or the NEXT word when it ends the cluster
# (`sudo -Eu root`, `/usr/bin/time -po FILE`).
skip_opts() {
  local short="$1" long="$2" rejlong="${3:-}" rejl="${4:-}" rest ch g
  while peel; do
    case "$W" in
      --) c=$R; return 0 ;;
      --*)
        c=$R; g=${W#--}; g=${g%%=*}
        lmatch "$g" "$rejlong" && return 1
        if [[ $W != *=* ]] && lmatch "$g" "$long"; then peel || return 1; c=$R; fi ;;
      -[0-9]*) c=$R ;;                       # nice -10
      -?*)
        c=$R; rest=${W#-}
        while [ -n "$rest" ]; do
          ch=${rest:0:1}; rest=${rest:1}
          if [ -n "$rejl" ] && [[ $rejl == *"$ch"* ]]; then return 1; fi
          if [ -n "$short" ] && [[ $short == *"$ch"* ]]; then
            if [ -z "$rest" ]; then peel || return 1; c=$R; fi
            break
          fi
        done ;;
      *) return 0 ;;
    esac
  done
  return 0
}

strip_head() {
  c="${1#"${1%%[![:space:]]*}"}"
  local guard=0
  while peel && [ "$guard" -lt 16 ]; do
    guard=$((guard + 1))
    case "$W" in
      *=*)               [[ $W =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || break
                         c=$R ;;
      sudo|*/sudo)       c=$R; skip_opts 'ugCDprtTUh' 'user|group|close-from|chdir|prompt|role|type|other-user|command-timeout|host' \
                           'list|version|validate|remove-timestamp|reset-timestamp|edit' 'lVvKe' || return 1 ;;
      timeout|*/timeout) c=$R; skip_opts 'ks' 'kill-after|signal' 'version' || return 1
                         peel || return 1
                         [[ $W =~ ^[0-9]+(\.[0-9]+)?[smhd]?$ ]] || return 1
                         c=$R ;;
      time|*/time)       c=$R; skip_opts 'of' 'output|format' 'version' 'V' || return 1 ;;
      env|*/env)         c=$R; skip_opts 'uC' 'unset|chdir' 'split-string|version' 'S' || return 1 ;;
      nice|*/nice)       c=$R; skip_opts 'n' 'adjustment' 'version' || return 1 ;;
      nohup|*/nohup)     c=$R; skip_opts '' '' 'version' || return 1 ;;
      command)           c=$R; skip_opts '' '' '' 'vV' || return 1 ;;   # any -v/-V (also -p -v, -pv) is a lookup
      stdbuf|*/stdbuf)   c=$R; skip_opts 'ioe' 'input|output|error' 'version' || return 1 ;;
      poetry)            peel_sub run || return 1 ;;
      uv)                [[ $R =~ ^run([[:space:]]|$) ]] || break
                         c=$R; peel; c=$R
                         skip_opts 'pw' 'with|with-editable|with-requirements|python|project|directory|package|extra|group|only-group|no-group|env-file|index|index-url|extra-index-url|find-links' \
                           'version' 'V' || return 1 ;;
      *) break ;;
    esac
  done
  return 0
}

peel_sub() { # `<tool> <sub>` — peel both words only when the subcommand matches
  [[ $R =~ ^$1([[:space:]]+|$)(.*)$ ]] || return 1
  c=${BASH_REMATCH[2]}
}

RE_NPM='^([^[:space:]]*/)?(npm|pnpm)[[:space:]]+(install|i|ci|add)([[:space:]]|$)'
RE_YARN='^([^[:space:]]*/)?yarn[[:space:]]+(install|add)([[:space:]]|$)'
RE_YARN_BARE='^yarn([[:space:]]+-{1,2}[^[:space:]]+)*[[:space:]]*$'   # bare yarn = install; path-prefixed bare yarn deliberately not matched
RE_PIP='^([^[:space:]]*/)?(pip|pip3)[[:space:]]+install([[:space:]]|$)'
RE_UVPIP='^([^[:space:]]*/)?uv[[:space:]]+pip[[:space:]]+install([[:space:]]|$)'
RE_PYPIP='^([^[:space:]]*/)?python[0-9.]*[[:space:]]+-m[[:space:]]+pip[[:space:]]+install([[:space:]]|$)'

is_install() {
  strip_head "$1" || return 1
  [[ $c =~ $RE_NPM || $c =~ $RE_YARN || $c =~ $RE_YARN_BARE || $c =~ $RE_PIP \
     || $c =~ $RE_UVPIP || $c =~ $RE_PYPIP ]]
}
is_install "$cmd" || emit_noop

# Absolute path to the summarizer, derived from this hook's own location
# (the symlink dir ~/.claude/hooks; the summarizer is symlinked alongside).
hook_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || emit_noop
summarizer="$hook_dir/dhx-pkg-install-summarize.sh"
[ -f "$summarizer" ] || emit_noop

# The install's whole output: stdout, then stderr (npm writes its warnings to
# stderr). Both go through the summarizer; the replacement carries the summary
# in .stdout and an empty .stderr.
combined=$(printf '%s' "$input" | jq -r '.tool_response
  | .stdout + (if (.stderr // "") == "" then ""
               elif .stdout == "" then .stderr
               else "\n" + .stderr end)' 2>/dev/null) || emit_noop
summary=$(printf '%s' "$combined" | bash "$summarizer" 2>/dev/null) || emit_noop
[ -n "$summary" ] || emit_noop

printf '%s' "$input" | jq -c --arg s "$summary" '{
  hookSpecificOutput: {
    hookEventName: "PostToolUse",
    updatedToolOutput: (.tool_response | .stdout = $s | .stderr = "")
  }
}' 2>/dev/null || emit_noop
