#!/usr/bin/env bash
#
# dhx-pytest-cgroup-cap.sh — PreToolUse:Bash memory-cap interceptor (DHX-7).
# Patterns: HP-003, HP-041, HP-045, HP-059, HP-061
#
# Closes the DHX-7 OOM gap: dhx-test-gate.sh wraps pytest in a memory-capped
# cgroup, but ONLY at Stop-hook time around the gate's OWN runner. A subagent (or
# any mid-session tool call) that runs its OWN pytest — `pytest …`,
# `python -m pytest …`, `uv run pytest …`, a debugging one-off — does NOT pass
# through the gate, so it runs UNCAPPED and a runaway suite (memory-leak
# collection, a fork-bomb fixture, an xdist worker explosion) can OOM the whole
# WSL2 box mid-session.
#
# This hook intercepts such commands at the Bash tool call and REWRITES them to
# run inside a transient `--user` scope with the gate's MemoryMax +
# MemorySwapMax=0 (validation single-sourced via dhx-cgroup-cap.sh — no
# copy-drift). Since 2026-10-06 the rewrite PREPENDS `dhx-cgroup-selfscope.sh`,
# which moves the Bash tool's own shell into the capped scope, and leaves the
# original command top-level and byte-identical after a `;`. The previous
# `systemd-run … -- bash -c '<original>'` wrap hid the original inside a quoted
# argument, so CC's settings ask/deny rules — re-checked against the REWRITTEN
# input — stopped matching any pytest compound (HP-061 "Measured 2026-10-06").
# The cap then fires inside that scope (OOM SIGKILL of the runaway), so the blast
# radius is this one call, never the session.
#
# OOM semantics (OOMPolicy=continue, set by the helper): only the kernel's victim
# dies; the shell survives, bash prints its `Killed` line, and the call returns
# 137 when pytest ran last — the same visible result the bash -c wrap gave. A
# shape the cap no longer covers: none — every command this classifier matches
# is capped, compounds included, as before.
#
# EXIT-0 AFTER OOM — REPORTED, NOT CHANGED (2026-10-06): a COMPOUND original with
# a trailing non-pytest step (`pytest …; echo done`) lets the shell run the
# trailing step after pytest is OOM-killed, and the caller sees that step's
# status — **rc 0**. Under OOMPolicy=continue the scope then ends cleanly (no
# journal record at the user manager's default level, HP-081); the kill's only
# journal record is the per-kill line
# `A process of this unit has been killed by the OOM killer.` (MESSAGE_ID
# fe6faa94…). The gate's `137|143|124` cascade is STRUCTURALLY blind to that,
# because 0 is also what a passing suite returns. Do not try to widen the
# cascade. dhx-pytest-oom-reporter.sh (PostToolUse + PostToolUseFailure) reads
# that journal line for the scope carrying this call's `-t<token>` label and
# tells the model the status is not a test result; the exit code stays as is
# (operator ruling 2026-10-06, docs/decisions.md). (OOMPolicy=kill would close it for
# foreground calls but turns every OOM into CC's opaque "Exit code 1" with the
# output cut — measured 2026-10-06, refused.) PreToolUse:Bash
# fires for a SUBAGENT's Bash calls too (HP-003), which is exactly the executor /
# subagent pytest that the source incident OOM-killed.
#
# Memory-ONLY by default (no RuntimeMaxSec): the DHX-7 threat is OOM, not a hang,
# and CC's own Bash tool timeout already bounds a hung command — a runtime cap
# here would only break a legitimately-slow mid-session suite. Set
# DHX_PYTEST_CAP_RUNTIME=<sec> to opt into a runtime ceiling.
#
# Mechanism: HP-041 PreToolUse input-rewrite — hookSpecificOutput.updatedInput
# .command paired with permissionDecision "allow", applied on exit 0. The
# original's exit code is untouched because the original runs unwrapped in the
# tool's own shell; the helper only moved that shell first. A side effect, and a
# correction: `cd` and `exit` in the original now behave exactly as unhooked —
# the old inner `bash -c` silently discarded a `cd` and turned `exit N` into a
# plain status.
#
# Budget resolution — TRUSTED env > UNTRUSTED per-project config > default:
#   DHX_PYTEST_CAP_MEM      memory ceiling. Operator-set, so TRUSTED and
#                           UNBOUNDED — an explicit value wins outright and the
#                           project config is not consulted. Default 12G.
#   DHX_PYTEST_CAP_RUNTIME  runtime ceiling in seconds (default: none)
#   <cwd>/.claude/test-gate.json `.memory_max`  — the SAME key the Stop-hook gate
#                           reads (schema: docs/troubleshooting.md). Consulted
#                           only when DHX_PYTEST_CAP_MEM is unset. REPO-CONTROLLED
#                           and therefore untrusted: strictly validated and CLAMPED
#                           to MEM_CEILING. It can LOWER the cap freely; it cannot
#                           raise it past the ceiling. Closes the DHX-7 deferral.
#
# WHY THE VALIDATION IS A SECURITY CONTROL, NOT A NICETY: the rewrite below
# FLATTENS its tokens into a command STRING (`<helper> MemoryMax=… …; <original>`),
# unlike the gate which execs an argv ARRAY. So an unvalidated budget value is
# arbitrary command injection — `4G; rm -rf ~; echo` would land as executable
# shell in the command CC then runs. Measured 2026-08-07 before the validator
# existed. The gate's own pass-through (dhx-test-gate.sh) is safe ONLY because of
# that array/string difference; do not "simplify" this to match it.
#
# Directory resolution is stdin `.cwd` ONLY — deliberately NOT parsed out of the
# command. A `cd <dir> && pytest` parse was designed and REJECTED: the classifier
# splits on separators with a quote-blind sed, so quoted text can manufacture a
# fake `cd` candidate; and one Bash input can run pytest in two repos while this
# hook creates exactly ONE outer scope, so "first config wins" is an invented
# policy, not shell semantics. Consequence, accepted and documented: a
# cross-repo invocation (`cd /other/repo && pytest`, issued from a session whose
# .cwd is elsewhere) resolves the SESSION's config, not the target repo's — it
# falls back to the default, which is why the default is sized to cover a real
# suite rather than left at the old 4G.
#
# FAIL-OPEN: emits {} (run the command unchanged) on ANY error, missing dep,
# non-pytest command, already-wrapped command, or absent host cgroup support. A
# broken interceptor must NEVER block or corrupt a command — a missed cap leaves
# the command exactly as uncapped as it was before this hook existed.
#
set -uo pipefail

emit_noop() { printf '{}'; exit 0; }

command -v jq >/dev/null 2>&1 || emit_noop

input=$(cat) || emit_noop
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null) || emit_noop
[ -n "$cmd" ] || emit_noop

# --- Fast path: no `pytest` substring → cannot classify as pytest. -------------
# INVARIANT: every head shape is_pytest accepts (below) contains the literal
# `pytest`, and every segment it inspects is a substring of $cmd, so a command
# without that substring can never classify. This exit changes no verdict; it
# only skips the work, and nearly every Bash call takes it. A new shape WITHOUT
# the literal (a `py.test` alias, say) must widen this glob in the same edit —
# probe cell [44] reds otherwise. Why it exists (2026-10-09): every Bash call
# used to pay the classifier, and the old one forked grep ~5x PER SEGMENT, so a
# 1,446-segment heredoc took 5.2 s on an idle host and blew the 5 s hook
# timeout — 371 timeouts in 30 days, none of them on a pytest call.
case "$cmd" in *pytest*) ;; *) emit_noop ;; esac

# Session cwd — the ONLY project-config resolution key (see header). Absent or
# unparseable is fine: the budget then falls back to the default.
cwd=$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null) || cwd=""

# --- Bypass: already cgroup-wrapped (avoid double-wrap / self-reference). ------
# The gate runs pytest as a Stop-hook subprocess, NOT via the Bash tool, so it
# never reaches this hook — but a manually-wrapped command (or our own rewrite,
# defensively) must pass through untouched. Our own rewrite — and any working
# dhx-cgroup-selfscope.sh call — carries `MemoryMax=`, so the MemoryMax arm
# already covers a self-scoped command. The helper's NAME is deliberately NOT an
# arm: a bare substring un-capped a pytest that merely mentions it (e.g.
# `--basetemp=…/dhx-cgroup-selfscope-x`), a shape the pre-2026-10-06 hook capped
# (close review 2026-10-06, probe cell [43]).
case "$cmd" in
  *"systemd-run"*|*"MemoryMax"*|*"dhx-pytest-cgroup-cap"*) emit_noop ;;
esac

# --- Classify: is pytest the COMMAND being run (not merely an argument)? -------
# Anchored at command-segment HEADS so `pip install pytest`, `grep pytest …`,
# `echo pytest`, `cat pytest.ini`, and a commit message mentioning pytest do NOT
# match — only an actual pytest invocation does. Segments are split on shell
# command separators; within each, leading whitespace + env-assignments
# (FOO=bar ) are stripped before the head is matched. A shape that slips the
# classifier (a Makefile target, an aliased/scripted pytest, a conftest that
# forks its own subprocesses) falls through UNCAPPED — fail-safe: no worse than
# the pre-hook status quo. All matches use here-strings (`<<<`), never a pipe
# into grep -q, per HP-028.
#
# ONE pass over ALL segments, constant forks at any command size (2026-10-09):
# sed #1 splits on separators, sed #2 trims each line's leading whitespace and
# strips its leading env-assignments — `:a … ta` repeats the strip until it no
# longer matches, exactly as the old per-segment `while grep; do sed; done` did —
# and ONE grep tests every segment against the four head shapes. The old loop
# forked grep ~5x per segment. Same GNU sed/grep, same regexes, same verdict —
# byte-identical hook output on 7,500 payloads and identical per-segment verdicts
# on all 14,261 distinct pytest-bearing segments of the transcript corpus
# (2026-10-09). The two diverge only on invalid UTF-8 (the old bash-glob trim
# then fell back to bytes), which never reaches here: `jq -r` emits U+FFFD for
# any bad byte. Probe cells [46]/[47] pin the exec count and the verdict on a
# 2,000-segment command.
is_pytest() {
  local norm
  norm=$(printf '%s' "$1" | sed -E 's/(\|\||&&|[;|&()])/\n/g' \
           | sed -E -e 's/^[[:space:]]+//' \
                    -e ':a' -e 's/^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+//' -e 'ta')
  # Head shapes, one -e each. Every one carries the literal `pytest` (the fast
  # path's INVARIANT above):
  #   bare / path-prefixed pytest     (pytest, /x/.venv/bin/pytest, ./pytest)
  #   python[3][.x] -m pytest
  #   poetry|uv run pytest            (also path-prefixed pytest after run)
  #   poetry|uv run python -m pytest
  grep -Eq \
    -e '^([^[:space:]]*/)?pytest([[:space:]]|$)' \
    -e '^([^[:space:]]*/)?python[0-9.]*[[:space:]]+-m[[:space:]]+pytest([[:space:]]|$)' \
    -e '^([^[:space:]]*/)?(poetry|uv)[[:space:]]+run[[:space:]]+([^[:space:]]*/)?pytest([[:space:]]|$)' \
    -e '^([^[:space:]]*/)?(poetry|uv)[[:space:]]+run[[:space:]]+([^[:space:]]*/)?python[0-9.]*[[:space:]]+-m[[:space:]]+pytest([[:space:]]|$)' \
    <<< "$norm"
}
is_pytest "$cmd" || emit_noop

# --- Source the single-sourced cap factory (same wrap the gate builds). --------
hook_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || emit_noop
cap_lib="$hook_dir/dhx-cgroup-cap.sh"
[ -f "$cap_lib" ] || emit_noop
# shellcheck source=/dev/null
. "$cap_lib" 2>/dev/null || emit_noop
# Functions must exist after sourcing (truncated lib → fail open, run uncapped).
declare -F dhx_cgroup_available >/dev/null 2>&1 || emit_noop
declare -F dhx_cgroup_unit_label >/dev/null 2>&1 || emit_noop

# Host can't honor the cap → run unchanged (uncapped, same as the gate's bare
# fallback). Capping is defense-in-depth, never a hard gate on the command.
dhx_cgroup_available || emit_noop

# --- Budget resolution (see header § Budget resolution + § security note). -----
# Default sized from a MEASURED peak: statforge's FULL suite, cgroup-summed and
# uncensored (bench slice, memory.events all-zero), peaks at 6.87 GiB serial and
# 9.44 GiB under `-n 4 --dist loadfile` (the repo's wired `make test-parallel`;
# measured 2026-08-13/14 @ statforge 0a343412). The previous 8G default — sized
# against the 4.92 GiB test_render peak — sat BELOW the parallel demand and would
# OOM-kill a legitimate `-n 4` run outright (the same bare-"Terminated" symptom
# that killed the old 4G default three times at 86%). 12G is ~27% headroom over
# the parallel peak and still ~3x below the ~37 GB runaway DHX-7 exists to
# contain.
DEFAULT_MEM="12G"
# Applies ONLY to the untrusted repo-controlled config, never to the trusted env.
MEM_CEILING="12G"

# Grammar + overflow-safe arithmetic are SINGLE-SOURCED in dhx-cgroup-cap.sh
# (DHX-7c) — `dhx_cgroup_mem_token_valid` / `dhx_cgroup_mem_bytes`. The mechanism
# moved; the POLICY below (trusted env > untrusted config > default, and the
# ceiling that only the untrusted path is clamped to) stays here, because it is
# this hook's trust model and not the gate's.
#
# THIS hook keeps the NARROW numeric grammar: it space-joins factory tokens into a
# command STRING, so `^[1-9][0-9]*[KMGT]?$` is its injection boundary. The gate
# uses the broader `dhx_cgroup_mem_spec_valid` (argv exec, accepts `infinity`/`%`).
# Do not "unify" the two — that conflation was the DHX-7c regression.

if [ -n "${DHX_PYTEST_CAP_MEM:-}" ]; then
  # Trusted operator override — wins outright, unbounded, config not consulted.
  MEM="$DHX_PYTEST_CAP_MEM"
else
  MEM="$DEFAULT_MEM"
  cfg="$cwd/.claude/test-gate.json"
  if [ -n "$cwd" ] && [ -f "$cfg" ] && [ -r "$cfg" ]; then
    # `if type == "string"` (not `// empty`) so a numeric/bool/null memory_max is
    # REJECTED rather than stringified into the command.
    cfg_mem=$(jq -r 'if (.memory_max | type) == "string" then .memory_max else empty end' \
                "$cfg" 2>/dev/null) || cfg_mem=""
    if [ -n "$cfg_mem" ]; then
      # Three-way status from the factory — DHX-7c. The old code compared two
      # byte outputs directly, so a signed-64-bit wrap ("99999999999G" →
      # -3306282043331051520) read as BELOW the ceiling and raised the cap. Status
      # is now branched on, and stdout is never used on a nonzero return:
      #   0 → in/over-range comparison decides;  1 → overflow, CLAMP;
      #   2 → malformed, keep DEFAULT_MEM.
      # Overflow clamps rather than defaulting on purpose: a well-formed value the
      # arithmetic cannot represent is unambiguously ABOVE the ceiling, and
      # defaulting would convert a finite-ceiling policy into a lower-cap policy
      # the moment DEFAULT_MEM and MEM_CEILING diverge (they are both 12G today).
      cfg_bytes=$(dhx_cgroup_mem_bytes "$cfg_mem"); cfg_rc=$?
      ceil_bytes=$(dhx_cgroup_mem_bytes "$MEM_CEILING"); ceil_rc=$?
      if [ "$cfg_rc" -eq 1 ]; then
        MEM="$MEM_CEILING"   # overflow → clamp (a repo cannot raise the cap)
      elif [ "$cfg_rc" -eq 0 ] && [ "$ceil_rc" -eq 0 ]; then
        if [ "$cfg_bytes" -le "$ceil_bytes" ]; then
          MEM="$cfg_mem"
        else
          MEM="$MEM_CEILING" # clamp: a repo may lower the cap, never raise it
        fi
      fi
      # cfg_rc=2 (malformed) or an unreadable ceiling → keep DEFAULT_MEM.
    fi
    # Malformed / hostile / non-string value → keep DEFAULT_MEM. NEVER emit {}
    # here: a bad config must not silently un-cap the command.
  fi
fi
TIME="${DHX_PYTEST_CAP_RUNTIME:-}"
# The runtime ceiling lands in the command STRING too (2026-10-06 — the old
# systemd-run token path never validated it): digits only, else drop it.
case "$TIME" in *[!0-9]*|0*) TIME="" ;; esac

# Belt-and-suspenders: whatever path produced MEM, it must satisfy the grammar
# before it is interpolated. An env override that fails this falls back to the
# default rather than injecting.
dhx_cgroup_mem_token_valid "$MEM" || MEM="$DEFAULT_MEM"

# --- Rewrite: PREPEND the self-scope helper; the original stays top-level. ------
# `<helper> MemoryMax=… [RuntimeMaxSec=…s] Label=…; <original>`. The helper moves
# the Bash tool's own shell (its $PPID — CC spawns one per call and evals the
# command in it) into a new capped scope, then the original runs in that shell,
# so the cap covers the whole call exactly as the old `bash -c` wrap did — but
# the original is no longer a quoted argument. CC re-checks its settings ask/deny
# rules against the rewritten input (HP-061 "Measured 2026-10-06"); with the old
# wrap a pytest compound slipped every prefix rule. Now each of the original's
# segments is a top-level segment the rule matcher sees.
#
# `;`, not `&&`: a failed helper (it prints one stderr line) must fail OPEN —
# `&&` would skip the original's first pipeline instead. The original is never
# re-quoted or re-parsed: jq appends it to the prefix byte-for-byte (`$(…)` above
# strips trailing newlines, so it is never round-tripped through a shell string).
#
# Every token is shell-inert by construction: MEM passed the narrow grammar, TIME
# is digits, the label is `dhx_cgroup_unit_label`-sanitized ([A-Za-z0-9_-]), and
# the helper path is refused unless it is [A-Za-z0-9/._-] — the space-join hands
# the result to a shell this hook does not control.
#
# Scope LABEL — `dhx-cap-pytest-<repo>-…` (2026-09-02). The helper names the scope
# so an OOM kill in `journalctl --user` is attributable on sight. THIS consumer's
# kills are the ones a future investigation is most likely to misread: they
# happen during ordinary work, not during a probe run someone remembers starting.
helper="$hook_dir/dhx-cgroup-selfscope.sh"
[ -x "$helper" ] || emit_noop
case "$helper" in *[!A-Za-z0-9/._-]*) emit_noop ;; esac
command -v busctl >/dev/null 2>&1 || emit_noop
CAP_LABEL=$(dhx_cgroup_unit_label "pytest-${cwd##*/}") || emit_noop
# Call token (2026-10-06): `-t<token>` from this call's tool_use_id, so
# dhx-pytest-oom-reporter.sh can find THIS call's scope in the journal after the
# call returns (the scope is already collected by then). The repo part is cut to 27
# chars so the token always survives dhx_cgroup_unit_label's 40-char bound:
# 27 + `-t` + 10 = 39. The `dhx-cap-pytest-<repo>-` stem is unchanged — the e2e
# probe's [A3]/[C1] glob, cross-repo claude-scope-peaks.sh and the troubleshooting
# scope-name table all read it. No id, or a missing token function → today's label,
# still capped; the reporter just cannot correlate, so it stays silent.
call_tok=""
if declare -F dhx_cgroup_call_token >/dev/null 2>&1; then
  call_tok=$(dhx_cgroup_call_token "$(printf '%s' "$input" | jq -r '.tool_use_id // empty' 2>/dev/null)")
fi
if [ -n "$call_tok" ]; then
  CAP_LABEL="${CAP_LABEL:0:27}"; CAP_LABEL="${CAP_LABEL%-}-t$call_tok"
fi
prefix="$helper MemoryMax=$MEM"
[ -n "$TIME" ] && prefix="$prefix RuntimeMaxSec=${TIME}s"
prefix="$prefix Label=$CAP_LABEL; "

# updatedInput REPLACES the whole tool-input object — CC consumes it as
# `updatedInput ?? original`, never a merge (verified from CC 2.1.241 source;
# see docs/hook-patterns.md HP-041). Emitting {command} alone would silently
# drop the caller's timeout / description / run_in_background — the caller's
# 600000ms suite timeout reverts to the default (and auto-backgrounds), which
# defeats the header's "CC's own Bash tool timeout bounds a hung command"
# premise. So: re-emit the ORIGINAL tool_input with only .command overridden.
# $input parsed successfully above (cmd extraction gated on it), so this jq
# cannot fail on parse.
#
# permissionDecision stays "allow": `updatedInput` without a decision is IGNORED
# (HP-061). The allow no longer hides anything — CC's rule pass re-runs on the
# rewritten input, whose segments are the original's plus the helper's.
# CC 2.1.323 ("a check that errors after a PreToolUse allow is decided as if no
# hook had answered") keeps the rewrite: the crash makes the rule pass object and
# CC re-runs its full pipeline on the REWRITTEN input, whose bypass allow returns
# `updatedInput ?? <that input>` (bundle read 2026-11-13, CC 2.1.323).
printf '%s' "$input" | jq -c --arg prefix "$prefix" '{
  hookSpecificOutput: {
    hookEventName: "PreToolUse",
    permissionDecision: "allow",
    permissionDecisionReason: "dhx-pytest-cgroup-cap: moved this call into a MemoryMax cgroup scope (DHX-7 OOM cap); command unchanged",
    updatedInput: (.tool_input | .command = $prefix + .command)
  }
}'
