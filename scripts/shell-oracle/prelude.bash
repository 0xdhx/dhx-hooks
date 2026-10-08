# prelude.bash — BASH_ENV for every non-interactive bash the shell oracle runs (the Bash call's
# own `bash -c`, and every `bash -c` / bash-script / stdin bash it starts). Turns on xtrace into
# the oracle's log on a private descriptor, so each simple command bash runs — builtins and
# not-found commands included, AFTER expansion — is recorded with the $BASHPID that ran it and
# the file it came from.
# dash (`sh -c`) ignores BASH_ENV; its external commands are seen through execve instead.
[[ -n ${ORACLE_XT-} ]] || return 0
exec 247>>"$ORACLE_XT"
BASH_XTRACEFD=247
# Claude Code's shell snapshot turns extglob off; a seed can ask for it on.
if [[ ${ORACLE_EXTGLOB-} == 1 ]]; then shopt -s extglob; else shopt -u extglob; fi
# BASH_SOURCE[0]: '' for the -c string, 'environment' for a function it defines, the file
# for a sourced file or a script — the extractor's stated residual (analyze.js `origin`).
PS4=$'+\x01${BASHPID}\x03${BASH_SOURCE[0]-}\x02 '
set -x
