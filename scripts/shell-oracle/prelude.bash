# prelude.bash — BASH_ENV for every non-interactive bash the shell oracle runs (the Bash call's
# own `bash -c`, and every `bash -c` / bash-script / stdin bash it starts), and sourced first by
# the startup files of an interactive or login bash (oracle.js RC_HOOK). Turns on xtrace into
# the oracle's log on a private descriptor, so each simple command bash runs — builtins and
# not-found commands included, AFTER expansion — is recorded with the $BASHPID that ran it and
# the file it came from.
# dash (`sh -c`) ignores BASH_ENV; its external commands are seen through execve instead. So are a
# bash's that never loads this file (argv[0] `sh`, posix or privileged mode, BASH_ENV gone): the
# open of the log just below, in the image itself, is how analyze.js `traces` tells a bash that
# traces from one that does not — keep it the first thing this file does to the log.
[[ -n ${ORACLE_XT-} ]] || return 0
exec 247>>"$ORACLE_XT"
BASH_XTRACEFD=247
# Claude Code's shell snapshot turns extglob off; a seed can ask for it on. Only in the Bash call's
# own shell: a nested `bash -O extglob -c …` keeps what it asked for, and a shell the rc hook
# (oracle.js RC_HOOK) traces keeps what its startup files set.
if [[ -z ${ORACLE_RC_HOOK-} && -z ${ORACLE_EXTGLOB_SET-} ]]; then
  export ORACLE_EXTGLOB_SET=1
  if [[ ${ORACLE_EXTGLOB-} == 1 ]]; then shopt -s extglob; else shopt -u extglob; fi
fi
# The trap marker (analyze.js `inTrap`). This `trap` function shadows the builtin in every traced
# shell (forks inherit it, BASH_ENV and the rc hook bring it to the shells the string starts) and
# installs each action as
#   __oracle_trap=$((${__oracle_trap:-0}+1)) eval "${__oracle_trap_a[N]}${__oracle_trap_nl}__oracle_trap_r=\$?"
# so the marker PS4 prints is set while the action runs, in whatever spelling the action has, and
# nowhere else: a temporary assignment ends with the eval, at `return` and `break` too. The eval
# body sees the $?, $BASH_COMMAND, $LINENO and loop/function context the action would have seen.
# It ends in an assignment, so a failing last command fires ERR (and errexit) once, as unwrapped,
# not again for the eval. Only a DEBUG action's status is read by bash (extdebug skips the next
# command): `__oracle_trap_rc` hands it back from inside an && list, which neither ERR nor errexit
# sees. DEBUG and RETURN also fire for the shim's own commands (this function is traced, below,
# and `set -T` reaches the helper); their actions look up FUNCNAME[0] in `__oracle_trap_g` and do
# nothing there. `trap -p` and a bare `trap` print each action as it was given.
# How each departure is bounded, and which way it errs (a marker that misses errs toward hiding;
# analyze.js judges a shell image after a bypass instead): `builtin trap`, `command trap`,
# `unset -f trap` or posix mode skip the shim. With a DEBUG trap set, every other trap's action
# runs it twice more. Without errtrace, bash restores ERR when a function returns if ERR was unset
# inside it, so `trap - ERR` installs '' (no action, hidden from `trap -p`): an ERR trap set
# outside a function that resets ERR stays off after it returns. A trap that fires before the
# next command reads this function's last command as $BASH_COMMAND.
if [[ -z ${__oracle_trap_nl+x} ]]; then
  __oracle_trap_nl=$'\n'
  declare -ga __oracle_trap_a=()
  declare -gA __oracle_trap_g=([xtrap]=__oracle_trap_r=0 [x__oracle_trap_rc]=__oracle_trap_r=0)
  __oracle_trap_e=
fi
__oracle_trap_rc() { return "${__oracle_trap_r:-0}"; }
trap() {
  local __ot_p= __ot_a __ot_s __ot_u __ot_n __ot_r=0 __ot_o __ot_l __ot_x __ot_q
  while [[ ${1-} == -?* && $1 != -- ]]; do
    if [[ $1 == -*[!p]* ]]; then builtin trap "$@"; return; fi
    __ot_p=1
    shift
  done
  if [[ ${1-} == -- ]]; then shift; fi
  if [[ -n $__ot_p || $# -eq 0 ]]; then
    if __ot_o=$(builtin trap -p -- "$@"); then :; else __ot_r=$?; fi
    while [[ -n $__ot_o ]]; do
      __ot_l=${__ot_o%%$'\n'*}
      __ot_o=${__ot_o:${#__ot_l}+1}
      __ot_x=${__ot_l#"trap -- '__oracle_trap=\$((\${__oracle_trap:-0}+1)) eval \"\${"}
      if [[ $__ot_x != "$__ot_l" ]]; then
        __ot_x=${__ot_x#'__oracle_trap_g[x${FUNCNAME[0]-}]-${'}
        __ot_x=${__ot_x#__oracle_trap_a[}
        __ot_n=${__ot_x%%]*}
        if [[ -n $__ot_n && $__ot_n != *[!0-9]* && -n ${__oracle_trap_a[__ot_n]+x} ]]; then
          __ot_q=${__oracle_trap_a[__ot_n]}
          __ot_l="trap -- '${__ot_q//\'/\'\\\'\'}' ${__ot_l##*\' }"
        fi
      elif [[ -n $__oracle_trap_e && $__ot_l == "trap -- '' ERR" ]]; then
        continue
      fi
      builtin printf '%s\n' "$__ot_l"
    done
    return "$__ot_r"
  fi
  if [[ $# -eq 1 ]]; then __ot_a=-; else __ot_a=$1; shift; fi
  # An all-digit first operand is a signal number: bash resets every operand.
  if [[ -n $__ot_a && $__ot_a != *[!0-9]* ]]; then builtin trap -- "$__ot_a" "$@"; return; fi
  __ot_n=${#__oracle_trap_a[@]}
  if [[ $__ot_a != - && -n $__ot_a ]]; then __oracle_trap_a[__ot_n]=$__ot_a; fi
  for __ot_s; do
    __ot_u=${__ot_s^^}
    __ot_u=${__ot_u#SIG}
    if [[ $__ot_u == ERR ]]; then __oracle_trap_e=; fi
    if [[ $__ot_a == - ]]; then
      if [[ $__ot_u == ERR && $- != *E* ]]; then
        builtin trap -- '' "$__ot_s" || __ot_r=$?
        __oracle_trap_e=1
      else
        builtin trap - "$__ot_s" || __ot_r=$?
      fi
    elif [[ -z $__ot_a ]]; then
      builtin trap -- '' "$__ot_s" || __ot_r=$?
    elif [[ $__ot_u == DEBUG ]]; then
      builtin trap -- '__oracle_trap=$((${__oracle_trap:-0}+1)) eval "${__oracle_trap_g[x${FUNCNAME[0]-}]-${__oracle_trap_a['"$__ot_n"']}${__oracle_trap_nl}__oracle_trap_r=\$?}";__oracle_trap_rc&&__oracle_trap_r=' "$__ot_s" || __ot_r=$?
    elif [[ $__ot_u == RETURN ]]; then
      builtin trap -- '__oracle_trap=$((${__oracle_trap:-0}+1)) eval "${__oracle_trap_g[x${FUNCNAME[0]-}]-${__oracle_trap_a['"$__ot_n"']}${__oracle_trap_nl}__oracle_trap_r=\$?}"' "$__ot_s" || __ot_r=$?
    else
      builtin trap -- '__oracle_trap=$((${__oracle_trap:-0}+1)) eval "${__oracle_trap_a['"$__ot_n"']}${__oracle_trap_nl}__oracle_trap_r=\$?"' "$__ot_s" || __ot_r=$?
    fi
  done
  return "$__ot_r"
}
# The trace attribute: bash saves DEBUG and RETURN on entry to any other function and restores
# them on return when they were reset inside, which would undo `trap - DEBUG`.
declare -ft trap
# BASH_SOURCE[0]: '' for the -c string, 'environment' for a function it defines, the file
# for a sourced file or a script — the extractor's stated residual (analyze.js `origin`).
# FUNCNAME[0]: the function the record runs in — a function runtime eval text defined is that
# text, wherever the string calls it. BASH_SUBSHELL: tells a `$( )` child from a pipeline stage
# at the same xtrace depth (analyze.js `markRuntime`). The trap marker (\x07): how many trap
# actions installed through the shim above are running, empty outside them. The first word of
# BASH_COMMAND: inside a trap action it stays the command the trap interrupted (analyze.js
# `inTrap`, the layer for an action the shim did not install). After the marker's \x02 terminator, the
# command field: \x0f, all of $BASH_COMMAND quoted by @Q (the simple command's own text, post-alias and
# pre-expansion; @Q writes no raw control byte), \x10. It rides after the marker, not inside it, so the
# marker stays short and always in the record's first write(2): a field over a write's size spans writes,
# and a neighbour's write can land inside it (analyze.js `recordBody`, `repairFields`), but it pushes no
# marker across a write. analyze.js `runtimeContext` reads the launching record's field, not the extractor's carriers by
# key, to judge a `-c` body or an eval operand runtime (per-shell carrier row, 2026-10-20).
PS4=$'+\x01${BASHPID}\x0e$$\x03${BASH_SOURCE[0]-}\x04${FUNCNAME[0]-}\x05${BASH_SUBSHELL}\x07${__oracle_trap-}\x06${BASH_COMMAND%%[[:space:]]*}\x02 \x0f${BASH_COMMAND@Q}\x10 '
# bash 5.3 names a function whose text is no file's after the shell, where 5.2 wrote `environment` (a -c body)
# or `main` (standard input). analyze.js reads the 5.2 names, so the shell's own name is mapped back as each
# record is written. A script's functions carry the script's path, not the shell's name (BASH_ENV runs while
# $0 is still the shell's), so they stay a file; `$-` has no `s` yet here, so it cannot tell stdin apart.
if (( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 503 )) && [[ -n $0 ]]; then
  __oracle_name=$0 __oracle_textsrc=main
  if [[ -n ${BASH_EXECUTION_STRING+x} ]]; then __oracle_textsrc=environment; fi
  PS4=${PS4/'${BASH_SOURCE[0]-}'/'${BASH_SOURCE[0]/#"$__oracle_name"/$__oracle_textsrc}'}
fi
set -x
