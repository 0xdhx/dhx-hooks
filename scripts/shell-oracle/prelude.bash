# prelude.bash — BASH_ENV for every non-interactive bash the shell oracle runs (the Bash call's
# own `bash -c`, and every `bash -c` / bash-script / stdin bash it starts), and sourced first by
# the startup files of an interactive or login bash (oracle.js RC_HOOK). Turns on xtrace into
# the oracle's log on a private descriptor, so each simple command bash runs — builtins and
# not-found commands included, AFTER expansion — is recorded with the $BASHPID that ran it and
# the file it came from.
# dash (`sh -c`) ignores BASH_ENV; its external commands are seen through execve instead.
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
# BASH_SOURCE[0]: '' for the -c string, 'environment' for a function it defines, the file
# for a sourced file or a script — the extractor's stated residual (analyze.js `origin`).
# FUNCNAME[0]: the function the record runs in — a function runtime eval text defined is that
# text, wherever the string calls it. BASH_SUBSHELL: tells a `$( )` child from a pipeline stage
# at the same xtrace depth (analyze.js `markRuntime`). The first word of BASH_COMMAND: inside a
# trap action it stays the command the trap interrupted (analyze.js `inTrap`).
PS4=$'+\x01${BASHPID}\x03${BASH_SOURCE[0]-}\x04${FUNCNAME[0]-}\x05${BASH_SUBSHELL}\x06${BASH_COMMAND%%[[:space:]]*}\x02 '
set -x
