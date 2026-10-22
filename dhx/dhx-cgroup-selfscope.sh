#!/usr/bin/env bash
#
# dhx-cgroup-selfscope.sh — move the CALLING shell into a new memory-capped
# transient scope (NOT a hook; executed by the command dhx-pytest-cgroup-cap.sh
# rewrites to).
# Patterns: HP-045, HP-059, HP-061, HP-095
#
# Usage (as the rewrite emits it, always FIRST on the line and followed by `;`):
#   dhx-cgroup-selfscope.sh MemoryMax=<mem> [RuntimeMaxSec=<n>s] Label=<label>; <original command>
#
# WHY THIS EXISTS (2026-10-06). The interceptor used to rewrite a pytest command
# to `systemd-run --user --scope … -- bash -c '<original>'`. Claude Code re-checks
# its settings ask/deny rules against the REWRITTEN input, where the original is
# a quoted argument the Bash rule matcher never unwraps, so a pytest compound
# slipped every prefix rule (HP-061 "Measured 2026-10-06"). This helper caps the
# shell that is ABOUT to run the original instead, so the original stays a
# top-level command every rule still sees. Spike + decision:
# .planning/backlog/2026-10-06-pytest-cgroup-cap-rewrite-escapes-settings-rules.md
#
# What it moves: its PARENT ($PPID) — the Bash tool's own shell, which CC spawns
# fresh for every call and which `eval`s the command in place (measured on CC
# 2.1.292, run_in_background included). Moving it caps this call's command and
# every descendant; the next call starts in its original cgroup. It never takes
# a pid argument, so it cannot be pointed at an arbitrary process.
#
# Mechanism: StartTransientUnit over the user bus with PIDs=[$PPID] — the same
# call `systemd-run --scope` makes for its OWN pid before exec, so it needs
# exactly the permission today's wrap needed (the user manager must own the
# source cgroup; every claude-capped.sh launch qualifies).
#
# Properties, and why each:
#   MemoryMax / MemorySwapMax=0   the cap (HP-045: swap must be 0 or MemoryMax is advisory)
#   CollectMode=inactive-or-failed a failed (oom-kill) scope does not linger (HP-059)
#   OOMPolicy=continue            the CC tool shell is ALWAYS a non-main survivor in this
#                                 scope, so the user-manager default `stop` would SIGTERM it
#                                 after any OOM (CC reports exit 144) and `kill` would
#                                 SIGKILL the whole call (CC reports exit 1, output cut).
#                                 `continue` keeps the pre-2026-10-06 visible semantics: the
#                                 victim dies, bash prints its `Killed` line, the call
#                                 returns 137 when pytest ran last. Operator ruling
#                                 2026-10-06. The exit-0 case for compounds is reported to the
#                                 model by dhx-pytest-oom-reporter.sh (brief shipped:
#                                 .planning/backlog/shipped/2026-09-02-cgroup-oom-kill-can-surface-as-exit-0.md)
#   Slice=$DHX_CGROUP_SLICE       dhxcap.slice, the 16G aggregate over every dhx-cap
#                                 scope — a sibling of claude.slice, deliberately NOT
#                                 inside it (a slice breach kills its fattest member, so
#                                 there a test could kill a session). Was no Slice=
#                                 (app.slice, unbounded) until 2026-10-22; the reasoning
#                                 is at DHX_CGROUP_SLICE in dhx-cgroup-cap.sh.
# COUPLING: the first three properties and the slice mirror dhx_cgroup_prefix_tokens
# in dhx-cgroup-cap.sh (the gate's systemd-run wrap). Change one, change both.
#
# FAIL-OPEN: any failure prints ONE stderr line and exits non-zero; the rewrite
# joins with `;`, so the original still runs — uncapped, exactly as it would
# have without the hook. Never blocks, never alters the original.
set -u

warn() { printf 'dhx-cgroup-selfscope: cap not applied (%s); command runs uncapped\n' "$1" >&2; exit 1; }

mem="" runtime="" label=""
for a in "$@"; do
  case "$a" in
    MemoryMax=*)     mem="${a#MemoryMax=}" ;;
    RuntimeMaxSec=*) runtime="${a#RuntimeMaxSec=}"; runtime="${runtime%s}" ;;
    Label=*)         label="${a#Label=}" ;;
    *)               warn "unknown argument" ;;
  esac
done

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || warn "cannot resolve own directory"
# shellcheck source=/dev/null
. "$here/dhx-cgroup-cap.sh" 2>/dev/null || warn "cap factory missing"
declare -F dhx_cgroup_mem_bytes >/dev/null 2>&1 || warn "cap factory truncated"
declare -F dhx_cgroup_unit_label >/dev/null 2>&1 || warn "cap factory truncated"
[ -n "${DHX_CGROUP_SLICE:-}" ] || warn "cap factory truncated"

bytes=$(dhx_cgroup_mem_bytes "$mem") || warn "invalid MemoryMax '$mem'"
case "$runtime" in
  "") ;;
  *[!0-9]*) warn "invalid RuntimeMaxSec" ;;
esac
command -v busctl >/dev/null 2>&1 || warn "busctl not found"

pid=$PPID
[ "$pid" -gt 1 ] 2>/dev/null || warn "no parent shell"
unit="dhx-cap-$(dhx_cgroup_unit_label "$label")-$pid-${RANDOM}${RANDOM}.scope"

props=(PIDs au 1 "$pid"
       MemoryMax t "$bytes"
       MemorySwapMax t 0
       CollectMode s inactive-or-failed
       OOMPolicy s continue
       Slice s "$DHX_CGROUP_SLICE")
n=6
if [ -n "$runtime" ]; then props+=(RuntimeMaxUSec t "$((runtime * 1000000))"); n=7; fi

timeout -k 1 5 busctl --user --quiet call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
  org.freedesktop.systemd1.Manager StartTransientUnit 'ssa(sv)a(sa(sv))' \
  "$unit" fail "$n" "${props[@]}" 0 >/dev/null 2>&1 || warn "StartTransientUnit refused"

# The job is asynchronous: wait (bounded, ~1s) until the parent is really in the
# scope, then verify the cap that landed — not merely the cgroup's name.
cg=""
for _ in $(seq 1 50); do
  cg=$(awk -F: '$1=="0"{print $3}' "/proc/$pid/cgroup" 2>/dev/null)
  case "$cg" in */"$unit") break ;; esac
  cg=""; sleep 0.02
done
[ -n "$cg" ] || warn "parent not migrated within 1s"
[ "$(cat "/sys/fs/cgroup$cg/memory.max" 2>/dev/null)" = "$bytes" ] || warn "memory.max not applied"
[ "$(cat "/sys/fs/cgroup$cg/memory.swap.max" 2>/dev/null)" = "0" ] || warn "memory.swap.max not applied"
exit 0
