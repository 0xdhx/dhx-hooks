#!/usr/bin/env bash
# dhx-drift-dark-notice.sh — print the skills drift detector's durable "I am dark" markers,
# so a dark detector reaches the operator (opsband's band row and toast) and a skills session's
# model, not just whoever happened to read run.sh's health line.
# Patterns: HP-009, HP-015
# (HP-009: exit 0 on EVERY path — a finding is not a broken child, so this must never
#  trip the dispatcher's child-failure surface. HP-015: SessionStart fires on
#  startup|resume|clear|compact, which is the cadence the notice wants. Plain stdout
#  reaching model context is the session-start.sh dispatcher's own stated contract.)
#
# WHY: ~/repos/<skills-monorepo>' drift detector (the CPU-regression tripwire `bash tests/run.sh`
# runs) went dark for FIFTEEN days in Sept 2026, and the only surface that said so was
# a health line printed to whoever ran the suite. Brief:
# ~/repos/<skills-monorepo>/.planning/backlog/2026-08-21-drift-store-expiry-is-announced-only-to-whoever-reads-the-health-line.md
# Operator ruling 2026-10-01: run.sh WRITES a machine-local marker; this leaf READS it.
#
# THE FILE CONTRACT (writer: ~/repos/<skills-monorepo>/tests/lib/drift-dark-marker.sh):
#   ${XDG_STATE_HOME:-$HOME/.local/state}/dhx-drift/*/STUCK — zero or more files, one
#   per (machine, repo) pool dir. Plain text, at most 4 lines, each complete and ready
#   to print; the first starts "DRIFT DETECTOR DARK". Lifecycle is the WRITER's: it
#   writes atomically (tmp + mv) after >= 2 dark days and deletes the file on the next
#   live-ARMED run. This reader NEVER writes, deletes, or ages a marker — so the notice
#   repeats every session until the detector is re-armed, which is the point: a dark
#   tripwire is a standing condition, not a one-shot event.
#
# OUTPUT: silent when no marker exists (the healthy case). Per marker, its lines
# verbatim, at most 4. Hardening, none of which changes a well-formed marker:
#   - LC_ALL=C: bytewise matching, so invalid UTF-8 can never make a pattern error out,
#     and multibyte UTF-8 (bytes >= 0x80) passes through untouched.
#   - control bytes stripped (CR from CRLF, ESC, NUL); a tab becomes a space. A marker
#     file cannot smuggle a terminal escape into the session.
#   - each read is capped at 1024 bytes, so a file with no newlines yields at most
#     4 KiB, never an unbounded read into the context.
#   - a non-empty marker whose first line does not start "DRIFT DETECTOR DARK" is
#     reported as one line naming its path instead of being printed — garbage stays
#     out of the context, and a format change on the writer side still surfaces
#     (louder, not silent).
#   - only regular, readable files are opened: a FIFO/dir named STUCK, or one this
#     user cannot read, is skipped rather than blocking or erroring.
# Cost (no flag): one glob and a builtin read loop per file — no subprocess at all.
#
# TWO CALLERS (design note F6, operator ruling 2026-11-21):
#   dhx-drift-dark-notice.sh            every marker, its lines verbatim (above). opsband runs this
#                                       form on each refresh, with no stdin, for its band row and its
#                                       once-per-marker toast, in every session.
#   dhx-drift-dark-notice.sh --session  the SessionStart dispatcher's form: the hook payload on stdin.
#                                       At most ONE line for the model, and only when the session is
#                                       in the skills repo or its repo cannot be identified (running
#                                       the suite is then the model's own work); silent elsewhere.
#                                       The line is the first marker's head line, plus
#                                       ` (+N more markers)` when there are more. It writes no seen
#                                       state: the line repeats each skills session while dark.
#   "In the skills repo" is judged exactly as opsband's skillsPlace does: the git common directory
#   of the payload's `cwd` against that of ~/repos/<skills-monorepo> (DHX_DRIFT_SKILLS_REPO overrides), each from
#   `git -C <dir> rev-parse --path-format=absolute --git-common-dir` under a 2 s bound. Equal is
#   inside; both answered and different is outside; anything else (no cwd, no jq, a failed or slow
#   git call) is unidentifiable and prints. Only the --session form spawns anything.
#
# Suppression: DHX_SKIP_DRIFT_DARK=1
# Probe:          tests/probes/probe-drift-dark-notice.sh
# Source-of-truth: ~/repos/hooks/dhx/dhx-drift-dark-notice.sh
# Symlinked to:   ~/.claude/hooks/dhx-drift-dark-notice.sh

set -uo pipefail

[ "${DHX_SKIP_DRIFT_DARK:-0}" = "1" ] && exit 0

export LC_ALL=C
shopt -s nullglob

_dd_root="${XDG_STATE_HOME:-$HOME/.local/state}/dhx-drift"
[ -d "$_dd_root" ] || exit 0

_dd_prefix='DRIFT DETECTOR DARK'
_dd_session=0
if [ "${1:-}" = "--session" ]; then
  _dd_session=1
  _dd_input=$(cat 2>/dev/null || true)
fi
_dd_heads=()
for _dd_f in "$_dd_root"/*/STUCK; do
  [ -f "$_dd_f" ] && [ -r "$_dd_f" ] || continue
  _dd_out=()
  _dd_n=0
  while [ "$_dd_n" -lt 4 ]; do
    _dd_line=
    IFS= read -r -n 1024 _dd_line || [ -n "$_dd_line" ] || break
    _dd_n=$((_dd_n + 1))
    _dd_line=${_dd_line//$'\t'/ }
    _dd_line=${_dd_line//[[:cntrl:]]/}
    [ -n "$_dd_line" ] && _dd_out+=("$_dd_line")
  done 2>/dev/null < "$_dd_f"
  [ "${#_dd_out[@]}" -gt 0 ] || continue
  if [ "${_dd_out[0]#"$_dd_prefix"}" = "${_dd_out[0]}" ]; then
    _dd_bad=$(printf '⚠ drift-dark: unrecognised marker %s (first line does not start "%s") — inspect it' \
      "$_dd_f" "$_dd_prefix")
    if [ "$_dd_session" = 1 ]; then _dd_heads+=("$_dd_bad"); else printf '%s\n' "$_dd_bad"; fi
    continue
  fi
  if [ "$_dd_session" = 1 ]; then _dd_heads+=("${_dd_out[0]}"); else printf '%s\n' "${_dd_out[@]}"; fi
done

[ "$_dd_session" = 1 ] && [ "${#_dd_heads[@]}" -gt 0 ] || exit 0

# --session: is this session outside the skills repo, known for certain? Then stay silent.
_dd_common() {  # <dir> -> its git common dir, absolute, canonical; empty on any failure
  local d
  [ -n "$1" ] && [ -d "$1" ] || return 0
  d=$(timeout -k 1 2 git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  case "$d" in /*) ;; *) return 0 ;; esac
  # Lexical, as opsband's canonDir: `.` steps and repeated or trailing slashes dropped, `..` applied,
  # no symlink resolved.
  realpath -m -s -- "${d%%$'\n'*}" 2>/dev/null || return 0
}
_dd_cwd=""
command -v jq >/dev/null 2>&1 && _dd_cwd=$(printf '%s' "$_dd_input" | jq -r '.cwd // empty | strings' 2>/dev/null)
_dd_mine=$(_dd_common "$_dd_cwd")
_dd_skills=$(_dd_common "${DHX_DRIFT_SKILLS_REPO:-$HOME/repos/<skills-monorepo>}")
if [ -n "$_dd_mine" ] && [ -n "$_dd_skills" ] && [ "$_dd_mine" != "$_dd_skills" ]; then exit 0; fi
if [ "${#_dd_heads[@]}" -gt 1 ]; then
  printf '%s (+%d more markers)\n' "${_dd_heads[0]}" "$(( ${#_dd_heads[@]} - 1 ))"
else
  printf '%s\n' "${_dd_heads[0]}"
fi
exit 0
