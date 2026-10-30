#!/usr/bin/env bash
# probe-guard-deadline.sh
#
# Regression probe for dhx/lib/guard_deadline.py's input-vs-host classifier (the whole-guard deadline
# the scope guard, the git guard and gh-issue-write share).
#
# Invariant (operator ruling 2026-10-15): at the analysis cutoff the supervisor SIGSTOPs the watched
#   group, then samples it. X = the largest on-CPU time (schedstat field 1, summed over its threads) of
#   any single LIVE process in the group. The cut is input-caused iff X >= 1.5 s AND that process's
#   utime >= 80% of its utime + stime OR it took >= 50,000 minor faults (2026-10-29: an input's own
#   allocation is system time too); everything else is a host stall (allow). Run-queue wait, the
#   group's summed CPU, major faults, pressure and poll lateness never decide — they are traced.
#
# Sections: R — the rule as a pure function (`classify`), host-independent; C — the probe seam's floor
#   (a planted cut shorter than the rule can reach is clamped to 2.0 s); T — real processes under the
#   CLI: an eight-thread busy stub is input, a sleeper and a reaped busy helper are stalls, the trace
#   carries the ruled fields, the watched command starts with SIGPIPE and SIGXFSZ at default (T5), and a
#   cold file read before compute stays input (T6);
#   S — the sampler reads a process's own fault counters, not its children's (a fake /proc);
#   K — a supervisor killed before its verdict (SIGTERM or SIGKILL, CLI or supervise_fork) takes its
#   whole watched group down.
#
# Tooth: the pre-ruling candidate (demand = run + run-queue wait over window >= 0.75) reds R5, R6, R8
#   and T3 (a reaped helper's CPU and queue wait count there) and C1 (its floor was 0.5 s). The CLI
#   before 2026-10-22, which reset only SIGTERM before its exec, reds both T5 legs. The lib before the
#   2026-10-29 minor-fault escape reds R11 and R13, and T2 and T6 (its trace carries no fault counts);
#   a major-fault veto (the round's refuted first V) reds R16 and T6.
#
# Backs: docs/decisions.md 2026-10-15 "Every Bash guard that runs the extractor fails closed on its own
#   deadline" row; docs/decisions.md 2026-10-22 "guard_deadline's CLI resets SIGPIPE and SIGXFSZ before
#   it execs the guarded command"; docs/decisions.md 2026-10-29 "the user-share veto gains a minor-fault
#   escape"; HP-091.
# Run:   bash tests/probes/probe-guard-deadline.sh
#
# SAFE_FOR_LIVE: yes   (spawns only node / sleep / bash children in their own process group, each
#                       killed at a 2.0 s cut; writes one trace file under a gated mktemp dir)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${DHX_GUARD_DEADLINE_LIB:-$REPO/dhx/lib/guard_deadline.py}"
[[ -f "$LIB" ]] || { echo "FAIL lib not found: $LIB"; exit 1; }
STUB="$REPO/tests/fixtures/guard-deadline/stub-busy.js"
PASSED=0; FAILED=0
ok()   { echo "OK   $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1"; FAILED=$((FAILED + 1)); }

T=$(mktemp -d "${TMPDIR:-/tmp}/probe-gd.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT

# ── R: the rule, pure ──────────────────────────────────────────────────────
# Each case: a JSON list of per-process samples, the expected kind. Seconds throughout.
_rule() {  # label expected procs-json
  local got
  got=$(python3 -B -I - "$LIB" "$3" <<'PY' 2>&1
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
print(gd.classify(json.loads(sys.argv[2]))[0])
PY
)
  [[ "$got" == "$2" ]] && ok "$1" || fail "$1 — expected $2, got: $got"
}
_rule "R1 rule: X 1.49 s, all user time -> stall (just under the line)" stall '[{"run":1.49,"wait":0,"utime":1.49,"stime":0}]'
_rule "R2 rule: X 1.50 s, all user time -> input (on the line)" input '[{"run":1.50,"wait":0,"utime":1.50,"stime":0}]'
_rule "R3 rule: X 3.0 s at 79% user time -> stall (the reclaim veto)" stall '[{"run":3.0,"wait":0,"utime":2.37,"stime":0.63}]'
_rule "R4 rule: X 3.0 s at 80% user time -> input" input '[{"run":3.0,"wait":0,"utime":2.40,"stime":0.60}]'
_rule "R5 rule: run-queue wait never counts (0.04 s on CPU, 50 s queued) -> stall" stall '[{"run":0.04,"wait":50,"utime":0.04,"stime":0}]'
_rule "R6 rule: the group's sum never counts (three processes of 1.0 s each) -> stall" stall '[{"run":1.0,"wait":0,"utime":1.0,"stime":0},{"run":1.0,"wait":0,"utime":1.0,"stime":0},{"run":1.0,"wait":0,"utime":1.0,"stime":0}]'
_rule "R7 rule: the veto is the busiest process's own (2.0 s system-bound beside 1.4 s user-bound) -> stall" stall '[{"run":1.4,"wait":0,"utime":1.4,"stime":0},{"run":2.0,"wait":0,"utime":0.2,"stime":1.8}]'
_rule "R8 rule: a busy process beside a queued one -> input" input '[{"run":0.01,"wait":9,"utime":0.01,"stime":0},{"run":1.8,"wait":0.2,"utime":1.75,"stime":0.05}]'
_rule "R9 rule: no tick of utime or stime (no accounting) -> stall" stall '[{"run":3.0,"wait":0,"utime":0,"stime":0}]'
_rule "R10 rule: no live process -> stall" stall '[]'
# The minor-fault escape (2026-10-29): an input's own allocation is system time, so a culprit under 80%
# user is still input when it took >= 50,000 minor faults. dense250 behind a reset, cut at 2.0 s: X 1.58-
# 1.91 s at 27-36% user with 440 K-874 K minor faults; on a benign call the extractor itself takes
# 4-5 K (the whole guard group at most 35 K, 60-day replay).
_rule "R11 rule: X 1.9 s at 27% user with 874,321 minor faults -> input (an input's own allocation)" input '[{"run":1.91,"wait":0,"utime":0.51,"stime":1.39,"minflt":874321,"majflt":0}]'
_rule "R12 rule: X 3.0 s at 20% user with 49,999 minor faults -> stall (just under the escape)" stall '[{"run":3.0,"wait":0,"utime":0.6,"stime":2.4,"minflt":49999,"majflt":0}]'
_rule "R13 rule: X 3.0 s at 20% user with 50,000 minor faults -> input (on the line)" input '[{"run":3.0,"wait":0,"utime":0.6,"stime":2.4,"minflt":50000,"majflt":0}]'
_rule "R14 rule: X 1.49 s with 1,000,000 minor faults -> stall (the escape still needs X)" stall '[{"run":1.49,"wait":0,"utime":0.2,"stime":1.29,"minflt":1000000,"majflt":0}]'
_rule "R15 rule: the escape is the busiest process's own (2.0 s system-bound at 1 K faults beside 1.4 s at 1 M) -> stall" stall '[{"run":1.4,"wait":0,"utime":0.2,"stime":1.2,"minflt":1000000,"majflt":0},{"run":2.0,"wait":0,"utime":0.2,"stime":1.8,"minflt":1000,"majflt":0}]'
_rule "R16 rule: major faults never veto (X 3.1 s at 98% user after 160 major faults: a cold read, then compute) -> input" input '[{"run":3.1,"wait":0,"utime":3.05,"stime":0.05,"minflt":1673,"majflt":160}]'
_rule "R17 rule: major faults never veto the fault branch either (X 3.0 s at 20% user, 400,000 minor beside 20,000 major) -> input" input '[{"run":3.0,"wait":0,"utime":0.6,"stime":2.4,"minflt":400000,"majflt":20000}]'

# ── S: the sampler reads the process's own counters ────────────────────────
# _sample against a fake /proc, inside this test (the module's `open` and `os` are swapped for the call):
# one process whose own and children's fault counts differ (fields 10-13: 111111 / 222222 / 333 / 444) and
# whose comm holds ") " — the sample must carry the process's own minflt and majflt, never the children's.
got=$(python3 -B -I - "$LIB" <<'PY2' 2>&1
import importlib.util, io, os, sys, types
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
tail = "S 1 777 777 0 -1 0 111111 222222 333 444 300 200 7 8 20 0 1 0 100 0 0"
files = {"/proc/uptime": "50.00 0.00\n", "/proc/4242/stat": "4242 (x) y) " + tail + "\n",
         "/proc/4242/task/4242/schedstat": "2000000000 5000000 9\n"}
dirs = {"/proc": ["4242", "self", "uptime"], "/proc/4242/task": ["4242"]}
fake = types.SimpleNamespace(**{k: getattr(os, k) for k in dir(os) if not k.startswith("__")})
fake.listdir = lambda d: dirs[d]
gd.os = fake
gd.open = lambda f, *a, **k: io.StringIO(files[f])
procs, _ = gd._sample(777)
p = procs[0]
print(p["comm"], p["minflt"], p["majflt"], round(p["run"], 1))
PY2
)
[[ "$got" == "x) y 111111 333 2.0" ]] && ok "S1 sample: a process's own minflt / majflt (fields 10, 12), not its children's (11, 13)" \
  || fail "S1 sample: a process's own minflt / majflt (fields 10, 12), not its children's (11, 13) — got: $got"

# ── C: the probe seam's floor ──────────────────────────────────────────────
# DHX_GUARD_DEADLINE_S is environment a settings `env` entry could plant; a cut shorter than X_MIN_S
# would rule every overrun a stall. It is clamped to analysis >= 2.0 s, verdict >= analysis + 0.3 s.
got=$(DHX_GUARD_T0=1000 DHX_GUARD_DEADLINE_S=0.5,0.8 python3 -B -I - "$LIB" <<'PY' 2>&1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
a, v = gd.cutoffs()
print(f"{a - 1000:.2f},{v - 1000:.2f}")
PY
)
[[ "$got" == "2.00,2.30" ]] && ok "C1 seam: a planted 0.5 s cut is clamped to 2.0 s (verdict 2.3 s)" \
  || fail "C1 seam: a planted 0.5 s cut is clamped to 2.0 s (verdict 2.3 s) — got: $got"

# ── T: real processes under the CLI ────────────────────────────────────────
TR="$T/trace.jsonl"
_cli() {  # → RC, LINE (the trace record)
  : > "$TR"
  env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_GUARD_TRACE="$TR" \
    timeout 8 python3 -B "$LIB" run -- "$@" </dev/null >/dev/null 2>&1
  RC=$?
  LINE=$(tail -n 1 "$TR")
}
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP T: no node on PATH"
else
  _cli node "$STUB"
  if [[ "$RC" == 97 && "$(jq -r '.outcome' <<<"$LINE")" == input ]] \
     && jq -e '.x.run >= 1.5' <<<"$LINE" >/dev/null 2>&1; then
    ok "T1 cli: an eight-thread busy stub is input-caused (rc 97, X >= 1.5 s)"
  else
    fail "T1 cli: an eight-thread busy stub is input-caused (rc 97, X >= 1.5 s) — rc $RC, trace $LINE"
  fi
  if jq -e '(.x | has("comm") and has("life") and has("run") and has("wait") and has("utime") and has("stime")
             and has("minflt") and has("majflt"))
            and has("cpu") and has("wall") and has("late_p95") and has("late_max") and (.psi | type == "object")' \
       <<<"$LINE" >/dev/null 2>&1; then
    ok "T2 trace: a cut records the culprit (comm, life, run, wait, utime, stime, minflt, majflt), group CPU, window, lateness, pressure"
  else
    fail "T2 trace: a cut records the ruled fields — trace $LINE"
  fi
  _cli bash -c "timeout 1.5 node -e 'for(;;){}'; exec sleep 30"
  if [[ "$RC" == 98 && "$(jq -r '.outcome' <<<"$LINE")" == stall ]] && jq -e '.x.run < 0.5' <<<"$LINE" >/dev/null 2>&1; then
    ok "T3 cli: a busy helper already reaped does not count (stall; the live sleeper's X < 0.5 s)"
  else
    fail "T3 cli: a busy helper already reaped does not count — rc $RC, trace $LINE"
  fi
  # A cold file read, then compute (the round's counterexample to a major-fault veto): 160 major faults,
  # then the eight-thread stub. The tooth is the major-fault count the trace must show beside `input`.
  # The stub writes its own major-fault count before its exec: under 100, the scratch filesystem kept the
  # pages cached and the cell cannot run (SKIP); otherwise the trace must show the same faults.
  : > "$T/majflt"
  _cli python3 -I "$REPO/tests/fixtures/guard-deadline/stub-cold-busy.py" "$T" "$STUB"
  _own=$(cat "$T/majflt" 2>/dev/null)
  if [[ ! "$_own" =~ ^[0-9]+$ || "$_own" -lt 100 ]]; then
    echo "SKIP T6 cli: the scratch filesystem kept the cold file cached (stub's own major faults: '${_own}')"
  elif [[ "$RC" == 97 && "$(jq -r '.outcome' <<<"$LINE")" == input ]] && jq -e --argjson n "$_own" '.x.majflt >= $n and .x.minflt >= 1000' <<<"$LINE" >/dev/null 2>&1; then
    ok "T6 cli: a cold file read ($_own major faults, in the trace) then compute is input-caused (rc 97)"
  else
    fail "T6 cli: a cold file read ($_own major faults, in the trace) then compute is input-caused (rc 97) — rc $RC, trace $LINE"
  fi
fi
_cli sleep 30
if [[ "$RC" == 98 && "$(jq -r '.outcome' <<<"$LINE")" == stall ]]; then
  ok "T4 cli: a sleeping child is a host stall (rc 98)"
else
  fail "T4 cli: a sleeping child is a host stall (rc 98) — rc $RC, trace $LINE"
fi
# The watched command starts with SIGPIPE and SIGXFSZ at their defaults, whatever the supervisor's
# parent had. Python ignores both at startup and exec keeps an ignore, so before the reset every
# guarded command ran with them ignored (2026-10-22: SigIgn 0x1001000 under either parent), and an
# early-stopping pipeline exited 1 on EPIPE instead of 141, or never ended. The bare read is the
# control: it proves the parent disposition took. grep, not awk: gawk ignores SIGPIPE in itself.
_sigign() {  # --default-signal=PIPE|--ignore-signal=PIPE [wrapped] → that process's SigIgn, hex
  local wrap=() line
  [[ ${2:-} == wrapped ]] && wrap=(timeout 8 python3 -B "$LIB" run --)
  line=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S "$1" \
           "${wrap[@]}" grep '^SigIgn:' /proc/self/status </dev/null 2>/dev/null)
  printf '%s' "${line##*[[:space:]]}"
}
for _flag in --default-signal=PIPE --ignore-signal=PIPE; do
  _state=${_flag%%-signal=PIPE}; _state=${_state#--}
  _label="T5 cli: the watched command starts with SIGPIPE and SIGXFSZ at default (parent PIPE $_state)"
  _bare=$(_sigign "$_flag"); _wrapped=$(_sigign "$_flag" wrapped)
  _want=0; [[ $_state == ignore ]] && _want=1
  if [[ ! $_bare =~ ^[0-9a-f]{16}$ || ! $_wrapped =~ ^[0-9a-f]{16}$ ]] || (( (0x$_bare >> 12 & 1) != _want )); then
    fail "$_label — PROBE ERROR: bare '$_bare' (want PIPE bit $_want), wrapped '$_wrapped'"
  elif (( 0x$_wrapped & 0x1001000 )); then
    fail "$_label — SigIgn $_wrapped"
  else
    ok "$_label"
  fi
done

# ── K: a supervisor that dies takes its watched group with it ──────────────
# The watched group runs in its own process group (so the cut can stop and kill it); a kill aimed at
# the supervisor's group — a probe's `timeout`, CC's own kill of a hook past 5 s — never reaches it.
# Each cell starts a group of two sleepers, kills the supervisor before the cut, and counts the
# group's live members: before the fix both sleepers outlived it (2026-10-15: a tier `timeout` left
# a scope-guard child and its stub running for 70 minutes).
_live_in() {  # pgid → live (non-zombie) processes in it
  python3 -I -c '
import os, sys
n = 0
for p in os.listdir("/proc"):
    if not p.isdigit():
        continue
    try:
        st = open(f"/proc/{p}/stat").read()
    except OSError:
        continue
    f = st[st.rindex(")") + 2:].split()
    if f[2] == sys.argv[1] and f[0] not in ("Z", "X"):
        n += 1
print(n)' "$1"
}
_SH='cut -d" " -f5 /proc/$$/stat > "$1.tmp" && mv "$1.tmp" "$1"; sleep 300 & exec sleep 301'
_kill_cell() {  # label signal cli|fork
  local pg="$T/pgid.$2.$3" sup g before after i
  if [[ $3 == cli ]]; then
    env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S \
      python3 -B "$LIB" run -- sh -c "$_SH" sh "$pg" </dev/null >/dev/null 2>&1 &
  else
    env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S \
      python3 -B -I -c '
import importlib.util, subprocess, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
gd.supervise_fork(lambda latch: subprocess.run(["sh", "-c", sys.argv[3], "sh", sys.argv[2]]))' "$LIB" "$pg" "$_SH" </dev/null >/dev/null 2>&1 &
  fi
  sup=$!
  for ((i = 0; i < 60; i++)); do [[ -s "$pg" ]] && break; sleep 0.05; done
  g=$(tr -dc 0-9 < "$pg" 2>/dev/null)
  if [[ -z "$g" ]]; then
    kill -KILL "$sup" 2>/dev/null; wait "$sup" 2>/dev/null
    fail "$1 — PROBE ERROR: the watched group never reported its pgid"; return
  fi
  before=$(_live_in "$g")
  kill -"$2" "$sup" 2>/dev/null; wait "$sup" 2>/dev/null
  for ((i = 0; i < 20; i++)); do after=$(_live_in "$g"); [[ "$after" == 0 ]] && break; sleep 0.05; done
  if [[ "$before" -ge 2 && "$after" == 0 ]]; then
    ok "$1 (group $g: $before live before, 0 after)"
  else
    fail "$1 — group $g: $before live before, $after after"
    python3 -I -c '
import os, signal, sys
for p in os.listdir("/proc"):
    if p.isdigit():
        try:
            f = open(f"/proc/{p}/stat").read(); f = f[f.rindex(")") + 2:].split()
            if f[2] == sys.argv[1]: os.kill(int(p), signal.SIGKILL)
        except (OSError, ValueError): pass' "$g"
  fi
}
_kill_cell "K1 cli: a SIGTERMed supervisor leaves nothing of its watched group" TERM cli
_kill_cell "K2 cli: a SIGKILLed supervisor leaves nothing of its watched group" KILL cli
_kill_cell "K3 supervise_fork: a SIGTERMed supervisor leaves nothing of its watched group" TERM fork
_kill_cell "K4 supervise_fork: a SIGKILLed supervisor leaves nothing of its watched group" KILL fork

echo
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" == 0 ]]
