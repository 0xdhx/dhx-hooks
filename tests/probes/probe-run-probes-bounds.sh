#!/bin/bash
# probe-run-probes-bounds.sh
#
# SAFE_FOR_LIVE: yes  (mktemp REPO-shaped trees holding copies of scripts/run-probes.sh and
#                      dhx/dhx-cgroup-cap.sh; fixture probes only sleep or allocate up to
#                      256 MiB; their transient dhx-cap-probe-fixture-* scopes are capped
#                      (64M for the OOM fixtures), self-collected and land in dhxcap.slice
#                      exactly like the scope the runner gives every probe; cell (i)'s
#                      launcher subshell raises only its OWN oom_score_adj, to 337, which
#                      only that case's runner copy and fixture inherit; never touches
#                      the live repo, ~/.claude, ~/.ccs or ~/.cache)
# RUNTIME: ~4s idle, about +3s for case (a)'s one sequential re-run (eleven case trees run in
#          parallel; the longest is a 1s budget + 2s grace; the re-run fires only when case (a)'s
#          fixture did not arm in its 1s budget); ~16s red against the pre-change runner, whose
#          cells (a) and (e) hang to their 15s bound
#
# INVARIANT: scripts/run-probes.sh bounds every probe's memory and hard-kills every
# process of a probe that outlives its budget (2026-10-22):
#   (a) capped hard kill: a SUITE_TIMEOUT: 1 probe that ignores TERM and starts a setsid'd
#       TERM-ignoring child (its own process group) has no surviving process once the
#       budget plus the kill grace has passed. The legacy [TIMED OUT] line is byte-identical,
#       the [KILLED] line says every process in its dhx-cap-probe scope was SIGKILLed (the
#       process-group-only fallback line does not count), and the next probe runs and passes.
#       The kill path is judged only on an attempt whose fixture armed (both pids in
#       hang.pids). A fixture that did not arm in its 1s budget is re-run once, alone, after
#       the other cases; one that arms in neither attempt is a single named FAIL. It is never
#       a pass and never judged by the kill-path assertions.
#   (b) OOM: a probe over its SUITE_MEMORY_MAX is a [FAIL] naming the cap, whatever its
#       exit status, 0 included (HP-045's exit-0 hole); never a pass, never a timeout; it
#       joins the red: roster and the next probe still runs.
#   (c) tag validation: a malformed or over-ceiling SUITE_MEMORY_MAX is a [FAIL] refusal
#       and the probe never runs; 512M and 12G run, and a declared cap always reports its
#       [MEMORY] peak.
#   (d) uncapped host (no systemd --user manager, or dhx/dhx-cgroup-cap.sh missing):
#       exactly one [WARN] line per run naming the cause; every probe still runs, and the
#       warning alone never fails the run.
#   (e) uncapped hard kill: a TERM-ignoring probe and its same-group TERM-ignoring child
#       both die once the budget plus the grace has passed; [KILLED] names the process group.
#   (f) fail-closed launch on a host that CAN cap (operator ruling 2026-10-22): a probe whose
#       scope prefix is malformed, or whose scope does not start (a real systemd-run rc 1 on an
#       unknown property), is a [FAIL] naming the cause; it never runs uncapped, there is no
#       uncapped [WARN], and the next probe meets the same lib and FAILs the same way.
#   (h) nested transient units (operator ruling 2026-11-11): a probe that starts its own
#       transient unit (a command-position systemd-run in .sh, a spawn of it in .js) without a
#       NESTED_SCOPE tag, or with an empty one, is a [FAIL] and never runs; a tagged one runs; a
#       probe that only NAMES systemd-run (a comment, a quoted string, a PATH-stub function, a
#       `command -v`) runs. The calls sit in never-taken branches, so no unit ever starts.
#   (i) probe and descendant (operator ruling 2026-11-13): the runner adds no oom_score_adj of its
#       own. Launched from a throwaway child that set its OWN adj to a baseline in (0, 900), a capped
#       probe and a fresh `bash -c` child of it both read exactly that baseline. Below 900 because
#       at 1000 a +100 raise is capped away and would pass; the child because a raise moved into
#       descendant launch code leaves the probe itself at the baseline. A host where the baseline
#       cannot be set reports the cell SKIP (unexercised), never a pass.
#   Every cell: the runner prints no bash job notice (`line N: PID Killed …`).
#
# Backs: docs/decisions.md 2026-10-22 "run-probes.sh bounds every probe: a memory-capped
#        dhx-cap-probe scope, and a hard kill after its grace"; brief
#        .planning/backlog/2026-10-21-probe-runner-bounds-no-probe-s-memory-and-its-timeout-cannot-kill.md
#        AC1 (cells a, e) and AC2 (cells b, f); the nested-unit exception ruled at its close
#        (cell h); docs/decisions.md 2026-11-13 "run-probes.sh no longer raises each probe's
#        oom_score_adj" (cell i); brief
#        2026-11-18-probe-run-probes-bounds-case-a-fixture-races-its-fixed-1-s-b.md AC2-AC3
#        (case (a) readiness gate).
#
# Method (black-box, the REAL loop): each case is a mktemp REPO-shaped tree holding a copy
# of scripts/run-probes.sh, the repo's own dhx/dhx-cgroup-cap.sh (except the no-lib case)
# and fixture probes. Seams: RUN_PROBES_LOADAVG_FILE (an idle line) and RUN_PROBES_NPROC=4,
# so every deadline is exactly the declared budget, and RUN_PROBES_KILL_GRACE=2. An
# uncapped host is simulated with a stub `systemctl` that exits 1, first on PATH.
# DHX_PROBE_RUN_PROBES=<path> runs the cases against a candidate (or the pre-change)
# runner instead of the live one (AGENTS.md: probe the scratch copy before the mv).
# DHX_PROBE_BOUNDS_A_ARM_DELAY='<s1> [<s2>]' (unset by default; each 0 up to, but not including,
# 10 seconds) inserts a `sleep` of s1 before case (a)'s `trap '' TERM` on attempt 1, and of s2
# (default s1) on the re-run. With '2', neither attempt arms (the named FAIL); with '2 0', the
# re-run arms.
#
# Process evidence follows the gotchas §10 rules: every TERM-ignoring fixture process
# records `pid pgid starttime` from its own /proc/self/stat (builtin read), and "alive"
# means /proc/<pid>/stat is readable, carries the same starttime, and is not state Z.
# No pgrep. Every such process sleeps at most 60s, and the EXIT trap SIGKILLs only the
# recorded PIDs still alive by that test, so a RED run against the old runner leaks nothing.
#
# Run: bash tests/probes/probe-run-probes-bounds.sh
#
# CC-STDERR-EXEMPT: spawns no Claude Code child. The copied runner's only CC call is
#   `claude --version 2>/dev/null` (stderr discarded at the call site), and every capture
#   classified here is run-probes.sh output over fixture probes that only sleep or allocate.
#   Measured 2026-10-22: no `claude -p` in this file.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
RUNNER="${DHX_PROBE_RUN_PROBES:-$REPO_DIR/scripts/run-probes.sh}"
LIB="$REPO_DIR/dhx/dhx-cgroup-cap.sh"
# shellcheck source=tests/probes/lib/load-factor.sh
. "$SCRIPT_DIR/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
PASS=0
FAIL=0

assert() {
  local name="$1" cond="$2"
  if [[ "$cond" == "true" ]]; then
    echo "OK   $name"; PASS=$((PASS+1))
  else
    echo "FAIL $name"; FAIL=$((FAIL+1))
  fi
}

[[ -f "$RUNNER" ]] || { echo "FAIL fixture setup: runner $RUNNER missing"; exit 1; }
[[ -f "$LIB" ]] || { echo "FAIL fixture setup: $LIB missing"; exit 1; }

# Case (a) arm-delay seam (test-only; unset by default). One or two numbers of seconds in
# [0, 10): a sleep of the first before case (a)'s TERM trap on attempt 1, and of the second
# (default: the first) on the re-run. Validated before any tree exists, on every host: each
# token is digits and one dot only, so nothing else can reach the fixture body it is written into.
_A_DELAY_RAW="${DHX_PROBE_BOUNDS_A_ARM_DELAY:-}"
_A_DELAYS=()
read -r -a _A_DELAYS <<<"$_A_DELAY_RAW"
_a_delay_ok=true
[[ ${#_A_DELAYS[@]} -le 2 ]] || _a_delay_ok=false
for _tok in "${_A_DELAYS[@]}"; do
  [[ "$_tok" =~ ^[0-9](\.[0-9]{1,3})?$ ]] || _a_delay_ok=false
done
[[ "$_a_delay_ok" == true ]] || {
  echo "FAIL fixture setup: DHX_PROBE_BOUNDS_A_ARM_DELAY='$_A_DELAY_RAW' must be one or two numbers of seconds in [0, 10): attempt 1 [attempt 2]"
  exit 1
}
A_DELAY1="${_A_DELAYS[0]:-}"
A_DELAY2="${_A_DELAYS[1]:-$A_DELAY1}"
[[ "$A_DELAY1" =~ ^0(\.0+)?$ ]] && A_DELAY1=""
[[ "$A_DELAY2" =~ ^0(\.0+)?$ ]] && A_DELAY2=""

# Host gate: cells (a) and (b) need a systemd --user manager to build a real scope.
CAPPED_HOST=false
# shellcheck source=../../dhx/dhx-cgroup-cap.sh
. "$LIB"
if declare -F dhx_cgroup_available >/dev/null && dhx_cgroup_available; then CAPPED_HOST=true; fi

ROOT=$(mktemp -d)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}') — the cases would run run-probes.sh from the real repo"; exit 1; }

# alive FILE — print the count of recorded processes in FILE that are still alive.
alive() {
  local f="$1" pid pg st n=0 s
  [[ -f "$f" ]] || { echo 0; return 0; }
  while read -r pid pg st; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    s=()
    read -r -a s 2>/dev/null < "/proc/$pid/stat" || continue
    [[ "${s[21]:-}" == "$st" && "${s[2]:-}" != Z ]] && n=$((n+1))
  done < "$f"
  echo "$n"
}

cleanup() {
  local f pid pg st s
  for f in "$ROOT"/*/mark/*.pids; do
    [[ -f "$f" ]] || continue
    while read -r pid pg st; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      s=()
      read -r -a s 2>/dev/null < "/proc/$pid/stat" || continue
      [[ "${s[21]:-}" == "$st" && "${s[2]:-}" != Z ]] && kill -KILL "$pid" 2>/dev/null
    done < "$f"
  done
  rm -rf "$ROOT"
}
trap cleanup EXIT

# mk_tree NAME MODE — build $ROOT/NAME as a REPO-shaped tree. MODE: capped (lib copied),
# stub (lib copied, a systemctl that exits 1 first on PATH), nolib (no dhx/ at all),
# badprefix / nostart (lib copied with dhx_cgroup_prefix_tokens redefined at its end: a
# non-systemd-run prefix, or a well-shaped one carrying a property systemd-run refuses).
mk_tree() {
  local name="$1" mode="$2" t="$ROOT/$1"
  mkdir -p "$t/scripts" "$t/tests/probes" "$t/mark" || { echo "FAIL fixture setup: mkdir in $t (case $name)"; exit 1; }
  cp "$RUNNER" "$t/scripts/run-probes.sh" || { echo "FAIL fixture setup: cannot copy $RUNNER (case $name)"; exit 1; }
  { mkdir -p "$t/scripts/lib" && cp "$REPO_DIR/scripts/lib/probe-budget.sh" "$t/scripts/lib/"; } || { echo "FAIL fixture setup: cannot copy scripts/lib/probe-budget.sh"; exit 1; }
  if [[ "$mode" != nolib ]]; then
    mkdir -p "$t/dhx" || { echo "FAIL fixture setup: mkdir $t/dhx (case $name)"; exit 1; }
    cp "$LIB" "$t/dhx/dhx-cgroup-cap.sh" || { echo "FAIL fixture setup: cannot copy $LIB (case $name)"; exit 1; }
  fi
  if [[ "$mode" == badprefix ]]; then
    printf '%s\n' 'dhx_cgroup_prefix_tokens() { echo not-a-prefix; }' >> "$t/dhx/dhx-cgroup-cap.sh" \
      || { echo "FAIL fixture setup: badprefix lib (case $name)"; exit 1; }
  elif [[ "$mode" == nostart ]]; then
    printf '%s\n' 'dhx_cgroup_prefix_tokens() { printf "%s\n" systemd-run --user --scope --quiet "--unit=dhx-cap-probe-fixture-nostart-$$-$RANDOM" -p NoSuchProperty=1 --; }' \
      >> "$t/dhx/dhx-cgroup-cap.sh" || { echo "FAIL fixture setup: nostart lib (case $name)"; exit 1; }
  elif [[ "$mode" == flaky ]]; then
    # (g): the first prefix asked for each probe label is the nostart one (a real systemd-run rc 1),
    # every later one is the real lib's. The worker's scope-start reds were that shape: one launch
    # failed while every other probe in the run started.
    {
      printf '%s\n' "eval \"\$(declare -f dhx_cgroup_prefix_tokens | sed '1s/^dhx_cgroup_prefix_tokens /_fixture_real_prefix_tokens /')\""
      printf '%s\n' "dhx_cgroup_prefix_tokens() {"
      printf '%s\n' "  local seen=\"$t/mark/first-launch.\${3:-none}\""
      printf '%s\n' "  if [ ! -e \"\$seen\" ]; then : > \"\$seen\""
      printf '%s\n' "    printf '%s\n' systemd-run --user --scope --quiet \"--unit=dhx-cap-probe-fixture-flaky-\$\$-\$RANDOM\" -p NoSuchProperty=1 --; return 0; fi"
      printf '%s\n' "  _fixture_real_prefix_tokens \"\$@\""
      printf '%s\n' "}"
    } >> "$t/dhx/dhx-cgroup-cap.sh" || { echo "FAIL fixture setup: flaky lib (case $name)"; exit 1; }
  fi
  if [[ "$mode" == stub ]]; then
    mkdir -p "$t/stubbin" || { echo "FAIL fixture setup: mkdir $t/stubbin (case $name)"; exit 1; }
    printf '#!/bin/sh\nexit 1\n' > "$t/stubbin/systemctl" && chmod +x "$t/stubbin/systemctl" \
      || { echo "FAIL fixture setup: stub systemctl (case $name)"; exit 1; }
  fi
  printf '1.00 1.00 1.00 1/500 9\n' > "$t/loadavg" || { echo "FAIL fixture setup: loadavg (case $name)"; exit 1; }
  echo "$mode" > "$t/mode"
}

# fixture CASE FILE TAG... — write tests/probes/FILE from stdin, headed by SAFE_FOR_LIVE
# and each TAG as a comment line (`//` for .js). Tags are passed as arguments so no tag
# line ever sits at column 0 of THIS file, where the runner would read it as our own.
fixture() {
  local name="$1" file="$2" c='#' f
  shift 2
  f="$ROOT/$name/tests/probes/$file"
  [[ "$file" == *.js ]] && c='//'
  {
    [[ "$file" == *.sh ]] && echo '#!/usr/bin/env bash'
    echo "$c SAFE_FOR_LIVE: yes"
    local tag; for tag in "$@"; do echo "$c $tag"; done
    cat
  } > "$f" || { echo "FAIL fixture setup: cannot write $f"; exit 1; }
}

# Wall-clock bounds (the probe's OWN, scaled by the load factor f of the run that started it). The
# runner under test reads an idle loadavg, so its deadline stays 1 s budget + 2 s grace = 3 s at every
# f; only the slack above that deadline scales. (a)/(e) "returned within": 3 + 9f s (12 s at f=1).
# Outer backstop: 3 + 12f s (15 s at f=1), always above the returned-within bound, so a runner that
# cannot kill on time still runs into the backstop and reds those cells; the fixtures' `sleep 60`
# outlasts the backstop plus its 2 s -k at f=4 (51 + 2 < 60), so that red is never a natural exit.
_RUNNER_DEADLINE=3
_B_RETURNED=$(( _RUNNER_DEADLINE + $(probe_scaled 9) ))
_T_OUTER=$(( _RUNNER_DEADLINE + $(probe_scaled 12) ))

# launch CASE [ADJ] — run the copied runner on CASE in the background, bounded by an outer
# timeout so a RED run against the old runner (whose watchdog cannot kill a TERM-ignoring
# probe) still ends. Writes out, rc and elapsed into the case dir. With ADJ, the throwaway
# subshell that launches the runner first writes ADJ to its OWN /proc/self/oom_score_adj
# (raising is unprivileged) and records what it reads back in adj.base; nothing else is touched.
launch() {
  local t="$ROOT/$1" adj="${2:-}" path="$PATH"
  [[ "$(cat "$t/mode")" == stub ]] && path="$t/stubbin:$PATH"
  (
    if [[ -n "$adj" ]]; then
      { printf '%s\n' "$adj" > /proc/self/oom_score_adj; } 2>/dev/null
      b=""; read -r b < /proc/self/oom_score_adj; printf '%s\n' "$b" > "$t/adj.base"
    fi
    s=$(date +%s)
    PATH="$path" RUN_PROBES_LOADAVG_FILE="$t/loadavg" RUN_PROBES_NPROC=4 RUN_PROBES_KILL_GRACE=2 \
      timeout -k 2 "$_T_OUTER" bash "$t/scripts/run-probes.sh" > "$t/out" 2>&1
    echo $? > "$t/rc"
    echo $(( $(date +%s) - s )) > "$t/elapsed"
  ) &
}

# Shared fixture bodies. Every body finds its marker dir from its own path, never cwd.
Z_AFTER='d="$(cd "$(dirname "$0")/../../mark" && pwd)"
: > "$d/z-after.ran"
exit 0'
MARK_RAN='d="$(cd "$(dirname "$0")/../../mark" && pwd)"
: > "$d/$(basename "$0" .sh).ran"
exit 0'

# Case (a)'s hang body. `read -d ''` returns non-zero at EOF; harmless, this probe runs without -e.
read -r -d '' A_HANG_BODY <<'EOF'
trap '' TERM
d="$(cd "$(dirname "$0")/../../mark" && pwd)"
read -r -a f < /proc/self/stat
echo "${f[0]} ${f[4]} ${f[21]}" >> "$d/hang.pids"
setsid bash -c 'read -r -a f < /proc/self/stat; echo "${f[0]} ${f[4]} ${f[21]}" >> "$1/hang.pids"; : > "$1/hang.child"; exec sleep 60' _ "$d" &
exec sleep 60
EOF

# setup_case_a NAME DELAY — build and launch one case (a) attempt in $ROOT/NAME. A non-empty
# DELAY (validated above) puts `sleep DELAY` after the tag header and before the TERM trap. The
# fixture is probe-fixture-hang.sh in every attempt, so the [TIMED OUT] line and the scope unit
# name do not change on a re-run. Called in the parent shell: a setup failure exits the probe.
setup_case_a() {
  local name="$1" delay="$2" body="$A_HANG_BODY"
  [[ -n "$delay" ]] && body="sleep $delay
$body"
  mk_tree "$name" capped
  fixture "$name" probe-fixture-hang.sh 'SUITE_TIMEOUT: 1' <<<"$body"
  fixture "$name" probe-fixture-z-after.sh <<<"$Z_AFTER"
  launch "$name"
}

# ---- (a) capped hard kill: TERM-ignoring parent + setsid'd TERM-ignoring child ----------
if [[ "$CAPPED_HOST" == true ]]; then
  setup_case_a a "$A_DELAY1"

  # ---- (b) OOM: self-allocating JS probe, and an exit-0 probe whose child is OOM-killed -----
  mk_tree b capped
  fixture b probe-fixture-oom-self.js 'SUITE_MEMORY_MAX: 64M' <<'EOF'
const fs = require('fs'), path = require('path');
const d = path.join(__dirname, '..', '..', 'mark');
fs.writeFileSync(path.join(d, 'oom-self.started'), '');
const a = [];
for (let i = 0; i < 256; i++) a.push(Buffer.alloc(1 << 20, 1));
fs.writeFileSync(path.join(d, 'oom-self.survived'), '');
EOF
  # The allocating child is a single-threaded python on purpose. A node child's worker threads
  # keep allocating after the victim is reaped and draw a SECOND kill (measured 2026-10-22: every
  # run with plain node, 1 in about 11 with `node --single-threaded`, 0 in 19 with python). It took
  # this probe's shell while the runner raised the probe above its wrapper, turning the exit-0 shape
  # under test into a 137; with no raise (2026-11-13) it can take the wrapper instead, a no-report
  # FAIL. Either way the exit-0 shape this cell needs is gone.
  fixture b probe-fixture-oom-exit0.sh 'SUITE_MEMORY_MAX: 64M' <<'EOF'
trap '' TERM
d="$(cd "$(dirname "$0")/../../mark" && pwd)"
: > "$d/oom-exit0.started"
python3 -c 'b = b"\x01" * (256 << 20)' &
wait "$!" 2>/dev/null
exit 0
EOF
  fixture b probe-fixture-z-after.sh <<<"$Z_AFTER"
  launch b

  # ---- (f) fail-closed launch: a malformed prefix, and a scope that does not start ---------
  for m in badprefix nostart; do
    mk_tree "f-$m" "$m"
    fixture "f-$m" probe-fixture-one.sh <<<"$MARK_RAN"
    fixture "f-$m" probe-fixture-two.sh <<<"$MARK_RAN"
    launch "f-$m"
  done

  # ---- (g) a scope that does not start on its first launch is relaunched once, capped ----
  mk_tree g flaky
  fixture g probe-fixture-one.sh <<<"$MARK_RAN"
  fixture g probe-fixture-two.sh <<<"$MARK_RAN"
  launch g

  # ---- (i) probe and descendant: the runner adds no oom_score_adj ------------------------
  # 337: inside (0, 900) and unlikely to be any process's inherited value by coincidence.
  I_ADJ=337
  mk_tree i capped
  fixture i probe-fixture-adj.sh <<'EOF'
d="$(cd "$(dirname "$0")/../../mark" && pwd)"
read -r c < /proc/self/cgroup
printf '%s\n' "$c" > "$d/adj.cgroup"
read -r a < /proc/self/oom_score_adj
printf '%s\n' "$a" > "$d/adj.probe"
bash -c 'read -r a < /proc/self/oom_score_adj; printf "%s\n" "$a" > "$1/adj.child"' _ "$d"
exit 0
EOF
  launch i "$I_ADJ"
else
  echo "SKIP (a)(b)(f)(g)(i): no systemd --user manager on this host, the capped cells cannot run"
fi

# ---- (c) SUITE_MEMORY_MAX tag validation ------------------------------------------------
mk_tree c capped
for spec in banana:banana 13g:13G 0g:0G 4g-lower:4g 64k:64K 512m:512M 12g:12G; do
  fixture c "probe-fixture-mem-${spec%%:*}.sh" "SUITE_MEMORY_MAX: ${spec#*:}" <<<"$MARK_RAN"
done
launch c

# ---- (d) uncapped host: stub systemctl; and a tree without dhx/ --------------------------
mk_tree d stub
fixture d probe-fixture-one.sh <<<"$MARK_RAN"
fixture d probe-fixture-two.sh <<<"$MARK_RAN"
launch d
mk_tree d2 nolib
fixture d2 probe-fixture-one.sh <<<"$MARK_RAN"
launch d2

# ---- (e) uncapped hard kill: TERM-ignoring parent + same-group TERM-ignoring child ------
mk_tree e stub
fixture e probe-fixture-hang-group.sh 'SUITE_TIMEOUT: 1' <<'EOF'
trap '' TERM
d="$(cd "$(dirname "$0")/../../mark" && pwd)"
read -r -a f < /proc/self/stat
echo "${f[0]} ${f[4]} ${f[21]}" >> "$d/hang-group.pids"
bash -c 'read -r -a f < /proc/self/stat; echo "${f[0]} ${f[4]} ${f[21]}" >> "$1/hang-group.pids"; : > "$1/hang-group.child"; exec sleep 60' _ "$d" &
exec sleep 60
EOF
fixture e probe-fixture-z-after.sh <<<"$Z_AFTER"
launch e

# ---- (h) nested transient units: the NESTED_SCOPE header lint ---------------------------
# Stub tree, so the cell runs on every host: the lint judges a probe before any scope exists.
mk_tree h stub
NESTED_CALL='if false; then systemd-run --user --scope --quiet -p MemoryMax=16M true; fi'
fixture h probe-fixture-nested-untagged.sh <<<"$NESTED_CALL
$MARK_RAN"
fixture h probe-fixture-nested-tagged.sh 'NESTED_SCOPE: fixture; the call sits in a never-taken branch' <<<"$NESTED_CALL
$MARK_RAN"
fixture h probe-fixture-nested-emptytag.sh 'NESTED_SCOPE:' <<<"$NESTED_CALL
$MARK_RAN"
fixture h probe-fixture-nested-mention.sh <<'EOF'
# systemd-run --user --scope true
systemd-run() { :; }
command -v systemd-run >/dev/null || :
echo "systemd-run --user --scope true" >/dev/null
d="$(cd "$(dirname "$0")/../../mark" && pwd)"
: > "$d/$(basename "$0" .sh).ran"
exit 0
EOF
fixture h probe-fixture-nested-spawn.js <<'EOF'
const fs = require('fs'), path = require('path');
if (false) require('child_process').spawnSync('systemd-run', ['--user', '--scope', 'true']);
fs.writeFileSync(path.join(__dirname, '..', '..', 'mark', 'probe-fixture-nested-spawn.ran'), '');
EOF
fixture h probe-fixture-nested-mention.js <<'EOF'
const fs = require('fs'), path = require('path');
const cmd = 'systemd-run --user --scope true';  // a string under test, never run
fs.writeFileSync(path.join(__dirname, '..', '..', 'mark', 'probe-fixture-nested-mention-js.ran'), cmd ? '' : '');
EOF
launch h

wait

# pids_lines FILE — the count of non-empty lines in FILE, 0 when it is missing.
pids_lines() {
  local n
  n=$(grep -c . "$1" 2>/dev/null)
  echo "${n:-0}"
}

# ---- (a) readiness gate: the kill path is judged only on an attempt whose fixture armed ----
# Armed = parent and setsid'd child both recorded themselves (2 lines in hang.pids). An attempt
# that did not arm in its 1s budget is re-run once, alone, now that every other case is reaped;
# one that arms in neither attempt is a single named FAIL below, never a kill-path verdict.
A_CASE=a
A_ARMED=false
if [[ "$CAPPED_HOST" == true ]]; then
  _a_lines=$(pids_lines "$ROOT/a/mark/hang.pids")
  if [[ "$_a_lines" -ge 2 ]]; then
    A_ARMED=true
  else
    echo "NOTE (a) fixture did not arm within its 1s budget on attempt 1 (hang.pids: $_a_lines lines); re-running once"
    setup_case_a a2 "$A_DELAY2"
    wait
    A_CASE=a2
    [[ "$(pids_lines "$ROOT/a2/mark/hang.pids")" -ge 2 ]] && A_ARMED=true
  fi
fi

out()  { cat "$ROOT/$1/out" 2>/dev/null; }
rc()   { cat "$ROOT/$1/rc" 2>/dev/null; }
secs() { cat "$ROOT/$1/elapsed" 2>/dev/null || echo 999; }
has()  { grep -qE -- "$2" <<<"$(out "$1")" && echo true || echo false; }
hasnt(){ grep -qE -- "$2" <<<"$(out "$1")" && echo false || echo true; }
count(){ grep -cE -- "$2" <<<"$(out "$1")"; }
NOTICE='line [0-9]+: +[0-9]+ (Killed|Terminated)'
RELAUNCH_RX='^\[RELAUNCH\] probe-fixture-[a-z]+\.sh — its memory-capped scope did not start \(exit [0-9]+\); relaunching it once, capped, in a new scope\.$'

# Field 2 (pgid) of the Nth line of a pids file.
pgid_of() { sed -n "${2}p" "$1" 2>/dev/null | awk '{print $2}'; }

# ---- (a) ---------------------------------------------------------------------------------
if [[ "$CAPPED_HOST" == true ]]; then
  # Judged on $A_CASE: attempt 1 (a), or the re-run (a2) when attempt 1 did not arm.
  A_P="$ROOT/$A_CASE/mark/hang.pids"
  assert "(a) liveness: the runner printed a Probes: line" "$(has "$A_CASE" '^Probes:')"
  if [[ "$A_ARMED" == true ]]; then
    assert "(a) liveness: parent and setsid'd child both recorded themselves" \
      "$([ "$(grep -c . "$A_P" 2>/dev/null)" = 2 ] && echo true || echo false)"
    _pa=$(pgid_of "$A_P" 1); _pc=$(pgid_of "$A_P" 2)
    assert "(a) the setsid'd child is in its own process group (the scope kill must reach past it)" \
      "$([ -n "$_pa" ] && [ -n "$_pc" ] && [ "$_pa" != "$_pc" ] && echo true || echo false)"
    assert "(a) no recorded process survives budget + grace" "$([ "$(alive "$A_P")" = 0 ] && echo true || echo false)"
  else
    # Red on purpose: a runner bug that stops the fixture starting must never turn green.
    assert "(a) fixture never armed (parent and setsid'd child never both recorded) within its 1s budget in 2 attempts — the kill path was not exercised" false
  fi
  assert "(a) the runner returned within ${_B_RETURNED}s" "$([ "$(secs "$A_CASE")" -le "$_B_RETURNED" ] && echo true || echo false)"
  assert "(a) legacy [TIMED OUT] line, byte for byte" \
    "$(has "$A_CASE" '^\[TIMED OUT\] probe-fixture-hang\.sh — exceeded 1s \(per-probe SUITE_TIMEOUT budget; default 30s\)$')"
  if [[ "$A_ARMED" == true ]]; then
    # The whole-scope line only. The runner's process-group-only fallback line names the scope
    # too (its kill of the scope failed), so a looser match stayed OK with the scope kill disabled.
    assert "(a) [KILLED] says every process in the probe's dhx-cap-probe scope was SIGKILLed" \
      "$(has "$A_CASE" '^\[KILLED\] probe-fixture-hang\.sh — .*SIGKILLed every process in its scope dhx-cap-probe-fixture-hang-[0-9]+-[0-9]+\.scope$')"
  fi
  assert "(a) the next probe ran and passed" \
    "$([ -f "$ROOT/$A_CASE/mark/z-after.ran" ] && [ "$(has "$A_CASE" '^Probes: 1 passed, 1 failed \(incl\. 1 timed out')" = true ] && echo true || echo false)"
  assert "(a) no bash job notice" "$(hasnt "$A_CASE" "$NOTICE")"

  # ---- (b) -------------------------------------------------------------------------------
  assert "(b) liveness: the runner printed a Probes: line" "$(has b '^Probes:')"
  assert "(b) liveness: both OOM fixtures started" \
    "$([ -f "$ROOT/b/mark/oom-self.started" ] && [ -f "$ROOT/b/mark/oom-exit0.started" ] && echo true || echo false)"
  assert "(b) the self-allocating probe is a [FAIL] naming its 64M cap" \
    "$(has b '^\[FAIL\] probe-fixture-oom-self\.js — OOM-killed under its 64M memory cap')"
  assert "(b) the exit-0 probe is a [FAIL] naming its 64M cap, and says it exited 0" \
    "$(has b '^\[FAIL\] probe-fixture-oom-exit0\.sh — OOM-killed under its 64M memory cap.*exited 0')"
  assert "(b) no [TIMED OUT] line" "$(hasnt b 'TIMED OUT')"
  assert "(b) summary: 1 passed, 2 failed, 0 timed out" \
    "$(has b '^Probes: 1 passed, 2 failed \(incl\. 0 timed out')"
  assert "(b) both OOM probes are in the red: roster" \
    "$([ "$(has b '^  red: probe-fixture-oom-self\.js$')" = true ] && [ "$(has b '^  red: probe-fixture-oom-exit0\.sh$')" = true ] && echo true || echo false)"
  assert "(b) the next probe ran" "$([ -f "$ROOT/b/mark/z-after.ran" ] && echo true || echo false)"
  assert "(b) no bash job notice" "$(hasnt b "$NOTICE")"

  # ---- (f) -------------------------------------------------------------------------------
  for m in badprefix nostart; do
    t="f-$m"
    case "$m" in
      badprefix) why='the memory-capped scope prefix was refused or malformed' ;;
      nostart)   why='its memory-capped scope did not start \(exit [0-9]+\), nor on its one relaunch \(exit [0-9]+\)' ;;
    esac
    assert "(f) $m: liveness, the runner printed a Probes: line" "$(has "$t" '^Probes:')"
    for n in one two; do
      assert "(f) $m: probe-fixture-$n is a [FAIL] naming the cause" \
        "$(has "$t" "^\[FAIL\] probe-fixture-${n}\.sh — ${why}; refusing to run it uncapped on a host that can cap\.$")"
      assert "(f) $m: probe-fixture-$n never ran" "$([ ! -f "$ROOT/$t/mark/probe-fixture-$n.ran" ] && echo true || echo false)"
    done
    if [[ $m == nostart ]]; then
      assert "(f) nostart: each probe was relaunched once before the refusal" \
        "$([ "$(count "$t" "$RELAUNCH_RX")" = 2 ] && echo true || echo false)"
    else
      assert "(f) badprefix: a refused prefix is never relaunched" "$(hasnt "$t" '^\[RELAUNCH\]')"
    fi
    assert "(f) $m: no uncapped [WARN] of any kind" "$(hasnt "$t" '^\[WARN\].*uncapped')"
    assert "(f) $m: summary 0 passed, 2 failed, and rc non-zero" \
      "$([ "$(has "$t" '^Probes: 0 passed, 2 failed')" = true ] && [ "$(rc "$t")" != 0 ] && echo true || echo false)"
    assert "(f) $m: no bash job notice" "$(hasnt "$t" "$NOTICE")"
  done

  # ---- (g) -------------------------------------------------------------------------------
  assert "(g) liveness: the runner printed a Probes: line" "$(has g '^Probes:')"
  assert "(g) each probe's first launch is named and relaunched once" \
    "$([ "$(count g "$RELAUNCH_RX")" = 2 ] && echo true || echo false)"
  for n in one two; do
    assert "(g) probe-fixture-$n ran on its relaunch" "$([ -f "$ROOT/g/mark/probe-fixture-$n.ran" ] && echo true || echo false)"
    assert "(g) probe-fixture-$n is not refused" "$(hasnt g "^\[FAIL\] probe-fixture-${n}\.sh")"
  done
  assert "(g) summary 2 passed, 0 failed, and rc 0" \
    "$([ "$(has g '^Probes: 2 passed, 0 failed')" = true ] && [ "$(rc g)" = 0 ] && echo true || echo false)"
  assert "(g) no uncapped [WARN] of any kind" "$(hasnt g '^\[WARN\].*uncapped')"
  assert "(g) no bash job notice" "$(hasnt g "$NOTICE")"

  # ---- (i) -------------------------------------------------------------------------------
  I_BASE=$(cat "$ROOT/i/adj.base" 2>/dev/null)
  if [[ "$I_BASE" == "$I_ADJ" ]]; then
    I_P=$(cat "$ROOT/i/mark/adj.probe" 2>/dev/null); I_C=$(cat "$ROOT/i/mark/adj.child" 2>/dev/null)
    assert "(i) liveness: summary 1 passed, 0 failed, and rc 0" \
      "$([ "$(has i '^Probes: 1 passed, 0 failed')" = true ] && [ "$(rc i)" = 0 ] && echo true || echo false)"
    assert "(i) the fixture ran inside its dhx-cap-probe scope (the wrapper's path)" \
      "$(grep -qE 'dhx-cap-probe-fixture-adj-[0-9]+-[0-9]+\.scope$' "$ROOT/i/mark/adj.cgroup" 2>/dev/null && echo true || echo false)"
    assert "(i) the probe's oom_score_adj equals the launcher's baseline $I_BASE (read: ${I_P:-none})" \
      "$([ "$I_P" = "$I_BASE" ] && echo true || echo false)"
    assert "(i) its bash -c child's oom_score_adj equals the baseline $I_BASE (read: ${I_C:-none})" \
      "$([ "$I_C" = "$I_BASE" ] && echo true || echo false)"
    assert "(i) no bash job notice" "$(hasnt i "$NOTICE")"
  else
    echo "SKIP (i): the launcher could not set its own oom_score_adj to $I_ADJ (read back: ${I_BASE:-nothing}); the cell is UNEXERCISED, not passed"
  fi
fi

# ---- (c) -----------------------------------------------------------------------------------
assert "(c) liveness: the runner printed a Probes: line" "$(has c '^Probes:')"
for spec in banana:banana 13g:13G 0g:0G 4g-lower:4g 64k:64K; do
  n="probe-fixture-mem-${spec%%:*}"; raw="${spec#*:}"
  assert "(c) tag '$raw' is a [FAIL] refusal" \
    "$(has c "^\[FAIL\] ${n}\.sh — malformed SUITE_MEMORY_MAX tag \(${raw}\)")"
  assert "(c) tag '$raw': the probe never ran" "$([ ! -f "$ROOT/c/mark/$n.ran" ] && echo true || echo false)"
done
for spec in 512m:512M 12g:12G; do
  n="probe-fixture-mem-${spec%%:*}"; raw="${spec#*:}"
  assert "(c) positive control '$raw' ran" "$([ -f "$ROOT/c/mark/$n.ran" ] && echo true || echo false)"
  if [[ "$CAPPED_HOST" == true ]]; then
    assert "(c) positive control '$raw' reports its [MEMORY] peak" \
      "$(has c "^\[MEMORY\] ${n}\.sh — peak [0-9]+ MiB of ${raw} ")"
  fi
done
assert "(c) summary: 2 passed, 5 failed" "$(has c '^Probes: 2 passed, 5 failed')"
assert "(c) no bash job notice" "$(hasnt c "$NOTICE")"

# ---- (d) -----------------------------------------------------------------------------------
assert "(d) liveness: the runner printed a Probes: line" "$(has d '^Probes:')"
assert "(d) liveness: both fixtures ran" \
  "$([ -f "$ROOT/d/mark/probe-fixture-one.ran" ] && [ -f "$ROOT/d/mark/probe-fixture-two.ran" ] && echo true || echo false)"
assert "(d) no systemd --user manager: exactly one [WARN] run-probes: line" \
  "$([ "$(count d '^\[WARN\] run-probes:')" = 1 ] && echo true || echo false)"
assert "(d) the [WARN] names the systemd --user cause" \
  "$(has d '^\[WARN\] run-probes: no systemd --user manager')"
assert "(d) summary: 2 passed, 0 failed, and rc 0" \
  "$([ "$(has d '^Probes: 2 passed, 0 failed')" = true ] && [ "$(rc d)" = 0 ] && echo true || echo false)"
assert "(d) no lib: liveness, the fixture ran" "$([ -f "$ROOT/d2/mark/probe-fixture-one.ran" ] && echo true || echo false)"
assert "(d) no lib: exactly one [WARN] run-probes: line, naming the missing lib" \
  "$([ "$(count d2 '^\[WARN\] run-probes:')" = 1 ] && [ "$(has d2 '^\[WARN\] run-probes: dhx/dhx-cgroup-cap\.sh missing')" = true ] && echo true || echo false)"
assert "(d) no lib: summary 1 passed, 0 failed, rc 0" \
  "$([ "$(has d2 '^Probes: 1 passed, 0 failed')" = true ] && [ "$(rc d2)" = 0 ] && echo true || echo false)"
assert "(d) no bash job notice" "$([ "$(hasnt d "$NOTICE")" = true ] && [ "$(hasnt d2 "$NOTICE")" = true ] && echo true || echo false)"

# ---- (e) -----------------------------------------------------------------------------------
E_P="$ROOT/e/mark/hang-group.pids"
assert "(e) liveness: the runner printed a Probes: line" "$(has e '^Probes:')"
assert "(e) liveness: parent and child both recorded themselves" \
  "$([ "$(grep -c . "$E_P" 2>/dev/null)" = 2 ] && echo true || echo false)"
_pa=$(pgid_of "$E_P" 1); _pc=$(pgid_of "$E_P" 2)
assert "(e) parent and child share one process group" \
  "$([ -n "$_pa" ] && [ "$_pa" = "$_pc" ] && echo true || echo false)"
assert "(e) no recorded process survives budget + grace" "$([ "$(alive "$E_P")" = 0 ] && echo true || echo false)"
assert "(e) the runner returned within ${_B_RETURNED}s" "$([ "$(secs e)" -le "$_B_RETURNED" ] && echo true || echo false)"
assert "(e) legacy [TIMED OUT] line, byte for byte" \
  "$(has e '^\[TIMED OUT\] probe-fixture-hang-group\.sh — exceeded 1s \(per-probe SUITE_TIMEOUT budget; default 30s\)$')"
assert "(e) [KILLED] names the process group" \
  "$(has e '^\[KILLED\] probe-fixture-hang-group\.sh — .*process group')"
assert "(e) the next probe ran and passed" \
  "$([ -f "$ROOT/e/mark/z-after.ran" ] && [ "$(has e '^Probes: 1 passed, 1 failed \(incl\. 1 timed out')" = true ] && echo true || echo false)"
assert "(e) no bash job notice" "$(hasnt e "$NOTICE")"

# ---- (h) -----------------------------------------------------------------------------------
NS_RX='starts its own transient unit without a NESTED_SCOPE tag \(line [0-9]+: '
assert "(h) liveness: the runner printed a Probes: line" "$(has h '^Probes:')"
assert "(h) untagged .sh call is a [FAIL] naming the line" \
  "$(has h "^\[FAIL\] probe-fixture-nested-untagged\.sh — ${NS_RX}if false; then systemd-run --user")"
assert "(h) untagged .sh call never ran" "$([ ! -f "$ROOT/h/mark/probe-fixture-nested-untagged.ran" ] && echo true || echo false)"
assert "(h) .js spawn of systemd-run is a [FAIL]" "$(has h "^\[FAIL\] probe-fixture-nested-spawn\.js — ${NS_RX}")"
assert "(h) .js spawn never ran" "$([ ! -f "$ROOT/h/mark/probe-fixture-nested-spawn.ran" ] && echo true || echo false)"
assert "(h) an empty NESTED_SCOPE tag is a [FAIL]" "$(has h '^\[FAIL\] probe-fixture-nested-emptytag\.sh — empty NESTED_SCOPE tag')"
assert "(h) empty-tag probe never ran" "$([ ! -f "$ROOT/h/mark/probe-fixture-nested-emptytag.ran" ] && echo true || echo false)"
for n in nested-tagged nested-mention nested-mention-js; do
  assert "(h) probe-fixture-$n ran" "$([ -f "$ROOT/h/mark/probe-fixture-$n.ran" ] && echo true || echo false)"
done
assert "(h) no [FAIL] for the tagged or mention-only probes" \
  "$(hasnt h '^\[FAIL\] probe-fixture-nested-(tagged|mention)')"
assert "(h) the three refusals join the red: roster" "$([ "$(count h '^  red: probe-fixture-nested-(untagged|spawn|emptytag)\.')" = 3 ] && echo true || echo false)"
assert "(h) summary: 3 passed, 3 failed" "$(has h '^Probes: 3 passed, 3 failed')"
assert "(h) no bash job notice" "$(hasnt h "$NOTICE")"

if [[ "$FAIL" -ne 0 ]]; then
  for c in a a2 b c d d2 e f-badprefix f-nostart g h i; do
    [[ -d "$ROOT/$c" ]] || continue
    echo "--- case $c (rc=$(rc "$c"), run $(secs "$c")s):"
    grep -vE '^---$' <<<"$(out "$c")" | sed 's/^/     /'
  done
fi
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
