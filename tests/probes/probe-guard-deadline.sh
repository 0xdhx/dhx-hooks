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
#   allocation is system time too). It is input too when the whole group's CPU — each live process's
#   own CPU (its live threads' on-CPU time or its own ticks, whichever is larger), the children live
#   members already waited for, and the group's zombies; never a child the supervisor itself reaped —
#   reached 1.5 s with >= 30% of it user time (GROUP CPU, operator ruling 2026-10-30: work spread over many
#   short children). Everything else is a host stall (allow). Run-queue wait, major faults, pressure and
#   poll lateness never decide — they are traced.
#
# Sections: R — the rule as a pure function (`classify`), host-independent; C — the probe seam's floor
#   (a planted cut shorter than the rule can reach is clamped to 2.0 s); T — real processes under the
#   CLI: an eight-thread busy stub is input, a sleeper and a 1 s reaped helper are stalls, parallel loops
#   of short busy children are input (T7), the trace carries the ruled fields, the watched command starts with SIGPIPE and SIGXFSZ at default (T5), and a
#   cold file read before compute stays input (T6);
#   S — the sampler reads a process's own fault counters, not its children's, and its reaped children's
#   CPU (cutime / cstime) beside its own (a fake /proc);
#   K — a supervisor killed before its verdict (SIGTERM or SIGKILL, CLI or supervise_fork) takes its
#   whole watched group down;
#   F — the size floor (2026-11-01): at a cut an input of INPUT_BYTES or more is input-caused whatever X
#   says, the count arriving by argv or from the CLI's own stdin, and a large regular-file stdin reaches
#   the child as that same descriptor, unread;
#   L — the cut log (2026-10-30): a cut appends exactly one line with the ruled fields and no command
#   text (CLI and supervise_fork), a finished run appends none, a symlinked directory, file or $HOME and
#   a directory outside $HOME get nothing, an unwritable directory leaves the verdict and its timing
#   unchanged, a full log moves to `.1`, and a log write that hangs delays neither entry point's verdict
#   (L8: the writer is a child nobody waits for, holding no descriptor of the supervisor's); on the CLI
#   path the record names the watched command, never the supervisor's own group leader, unless the
#   leader is the group's last live process, and the verdict is unchanged (L9, L10; R18-R20 pure);
#   M — the override cut mark (2026-11-12): a command that wrote the token on DHX_GUARD_MARK_FD before the
#   cut exits 96 whatever the rule reads (a stall or an input), a finished run keeps its status, other text
#   is no mark, a nested process's mark counts, an inherited DHX_GUARD_MARK_FD is replaced, and the cut
#   log keeps the rule's outcome beside "mark".
#   Every other cell runs with XDG_STATE_HOME outside $HOME, so it never writes the operator's log.
#
# Tooth: the pre-ruling candidate (demand = run + run-queue wait over window >= 0.75) reds R5, R6, R8
#   and T3 (a reaped helper's CPU and queue wait count there) and C1 (its floor was 0.5 s). The CLI
#   before 2026-10-22, which reset only SIGTERM before its exec, reds both T5 legs. The lib before the
#   2026-10-29 minor-fault escape reds R11 and R13, and T2 and T6 (its trace carries no fault counts);
#   a major-fault veto (the round's refuted first V) reds R16 and T6. The lib before the cut log reds
#   L1, L1i, L6 and L7 (it writes no record); a log that follows symlinks or ignores $HOME reds L3, L3f,
#   L3h or L4; a log written in the supervisor itself, or by a child still holding its stdout, reds L8.
#   The lib before the leader's exclusion (2026-10-30) reds R18-R20 (classify takes no exclusion) and
#   L9 (the leader out-runs sleep, so the record names python3; unpatched, L1 reds the same way about a
#   third of the time). The lib before GROUP CPU (2026-10-30) reds R21-R26 (classify takes no
#   group), S2 (no cutime / cstime), T5c (SIGCHLD inherited ignored), T5d (every exit status 0 under that
#   ignore; T5e is a PIN, green there), T7 (the fork-spread loops read as a
#   stall, rc 98), and L1 (the cut record carries no group).
#   The lib before the size floor reds F1-F6, F8-F12, F14 (no `size`, no --bytes, a pipe-fed child), F15 (a
#   reap that waits for a descendant out of the group) and L1 (no `bytes` in the record); F7 and F13 are
#   green there.
#
# Backs: docs/decisions.md 2026-10-15 "Every Bash guard that runs the extractor fails closed on its own
#   deadline" row; docs/decisions.md 2026-10-22 "guard_deadline's CLI resets SIGPIPE and SIGXFSZ before
#   it execs the guarded command"; docs/decisions.md 2026-10-29 "the user-share veto gains a minor-fault
#   escape"; docs/decisions.md 2026-10-30 "guard_deadline records every cut"; docs/decisions.md 2026-10-30
#   "the CLI's cut log never names the guard's own group leader"; docs/decisions.md 2026-10-30 "the
#   deadline counts the whole group's CPU"; docs/decisions.md 2026-11-01 "size floor"; HP-091.
# Run:   bash tests/probes/probe-guard-deadline.sh
#
# SUITE_TIMEOUT: 60  (82 cells; most CLI cells wait out a real 2.0-2.6 s cut, serially (L runs in parallel),
#                     so the cost is waiting, not CPU, and barely moves with load: 29-35 s in the worker's tier at
#                     75 cells; 42-47 s at load 16-100 and 52 s at load 194 once M1-M7 landed (c3cc1be8,
#                     2026-11-13); 41 s standalone at load 14-25, 2026-11-17. The runner's load extension
#                     is 1 up to load 16 on 32 cores, so the 30 s default killed it in 10 of 40 attempts.)
# SAFE_FOR_LIVE: yes   (spawns only node / sleep / bash children in their own process group, each
#                       killed at a 2.0 s cut; writes one trace file and the L cells' cut logs under
#                       a gated mktemp dir; the operator's own cut log is never reached)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${DHX_GUARD_DEADLINE_LIB:-$REPO/dhx/lib/guard_deadline.py}"
[[ -f "$LIB" ]] || { echo "FAIL lib not found: $LIB"; exit 1; }
STUB="$REPO/tests/fixtures/guard-deadline/stub-busy.js"
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
# The probe's own wall bounds scale with the runner's load reading (AC-2; 1 by hand): the outer
# `timeout 8` backstops (expiry fails a cell), the K/L wait loops' iteration caps, and the L5 elapsed
# bound; L8 asserts an order instead of a time. The cut under test (DHX_GUARD_DEADLINE_S=2.0,2.6) and the 1.5 s CPU line are NOT scaled.
_T8=$(probe_scaled 8)
PASSED=0; FAILED=0
ok()   { echo "OK   $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1"; FAILED=$((FAILED + 1)); }

T=$(mktemp -d "${TMPDIR:-/tmp}/probe-gd.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'chmod -R u+rwX "$T" 2>/dev/null; rm -rf "$T"' EXIT
# Outside $HOME, so the cut log's own path rule refuses it: no cell but L writes the operator's log.
export XDG_STATE_HOME=/nonexistent/probe-guard-deadline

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
_rule "R6 rule: without a group total, three processes of 1.0 s each -> stall (the per-process rule alone)" stall '[{"run":1.0,"wait":0,"utime":1.0,"stime":0},{"run":1.0,"wait":0,"utime":1.0,"stime":0},{"run":1.0,"wait":0,"utime":1.0,"stime":0}]'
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
# The CLI's own leader is out of the pick (2026-10-30): classify(procs, exclude=pid) names the busiest
# OTHER live process, and the leader only when it is the group's last live one.
_pick() {  # label expected-"kind pid" exclude procs-json
  local got
  got=$(python3 -B -I - "$LIB" "$3" "$4" <<'PY' 2>&1
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
kind, c = gd.classify(json.loads(sys.argv[3]), exclude=int(sys.argv[2]))
print(kind, None if c is None else c["pid"])
PY
)
  [[ "$got" == "$2" ]] && ok "$1" || fail "$1 — expected $2, got: $got"
}
_pick "R18 pick: the excluded leader out-running a stalled command is not the culprit -> stall, the command" "stall 2" 1 '[{"pid":1,"run":0.002,"wait":0,"utime":0,"stime":0},{"pid":2,"run":0.001,"wait":0,"utime":0,"stime":0}]'
_pick "R19 pick: the excluded leader alone is still the culprit -> stall, the leader" "stall 1" 1 '[{"pid":1,"run":0.002,"wait":0,"utime":0,"stime":0}]'
_pick "R20 pick: an exclusion matching no process leaves the pick alone -> input, the busiest" "input 2" 9 '[{"pid":1,"run":0.002,"wait":0,"utime":0,"stime":0},{"pid":2,"run":1.8,"wait":0,"utime":1.8,"stime":0}]'

# GROUP CPU (2026-10-30): classify(procs, group={cpu, utime, stime}) — the whole watched group, reaped
# children included. Input at >= 1.5 s with >= 30% user: fork-spread inputs ran 38-75% user in the cut's
# window (pass 17's GIT_DIR shape the lowest, its bash faulting in its own strings), reclaim and fault churn 14-22%.
_grp() {  # label expected procs-json group-json
  local got
  got=$(python3 -B -I - "$LIB" "$3" "$4" <<'PY' 2>&1
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
print(gd.classify(json.loads(sys.argv[2]), group=json.loads(sys.argv[3]))[0])
PY
)
  [[ "$got" == "$2" ]] && ok "$1" || fail "$1 — expected $2, got: $got"
}
_q='[{"run":0.13,"wait":0,"utime":0.07,"stime":0.05}]'
_grp "R21 group: 3.59 s over many short children at 75% user, busiest 0.13 s -> input" input "$_q" '{"cpu":3.59,"utime":2.68,"stime":0.9}'
_grp "R22 group: 1.49 s at 100% user -> stall (just under the line)" stall "$_q" '{"cpu":1.49,"utime":1.49,"stime":0}'
_grp "R23 group: 1.50 s at 30% user -> input (on both lines)" input "$_q" '{"cpu":1.50,"utime":0.45,"stime":1.05}'
_grp "R23b group: 3.66 s at 29% user -> stall (just under the share line)" stall "$_q" '{"cpu":3.66,"utime":1.06,"stime":2.60}'
_grp "R23c group: 3.66 s at 45% user (pass 17's GIT_DIR shape in its window) -> input" input "$_q" '{"cpu":3.66,"utime":1.66,"stime":1.99}'
_grp "R24 group: 2.68 s at 22% user (fault churn's share) -> stall (the group's reclaim veto)" stall "$_q" '{"cpu":2.68,"utime":0.58,"stime":2.09}'
_grp "R25 group: 3.0 s with no tick of utime or stime -> stall" stall "$_q" '{"cpu":3.0,"utime":0,"stime":0}'
_grp "R26 group: the per-process rule still decides first (X 1.8 s at 97% user, group under the bar) -> input" input '[{"run":1.8,"wait":0,"utime":1.75,"stime":0.05}]' '{"cpu":1.8,"utime":0.5,"stime":1.3}'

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
print(p["comm"], p["minflt"], p["majflt"], round(p["run"], 1), "|", p.get("cutime"), p.get("cstime"))
PY2
)
[[ "${got%% |*}" == "x) y 111111 333 2.0" ]] && ok "S1 sample: a process's own minflt / majflt (fields 10, 12), not its children's (11, 13)" \
  || fail "S1 sample: a process's own minflt / majflt (fields 10, 12), not its children's (11, 13) — got: $got"
_tk=$(getconf CLK_TCK)
[[ "${got#*| }" == "$(python3 -c "print(7 / $_tk, 8 / $_tk)")" ]] && ok "S2 sample: its reaped children's CPU, cutime / cstime (fields 16, 17)" \
  || fail "S2 sample: its reaped children's CPU, cutime / cstime (fields 16, 17) — got: $got"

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
    timeout "$_T8" python3 -B "$LIB" run -- "$@" </dev/null >/dev/null 2>&1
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
  # A reaped helper's CPU counts in the group (2026-10-30), so it is 1.0 s here: under the 1.5 s line.
  _cli bash -c "timeout 1.0 node -e 'for(;;){}'; exec sleep 30"
  if [[ "$RC" == 98 && "$(jq -r '.outcome' <<<"$LINE")" == stall ]] && jq -e '.x.run < 0.5 and .cpu < 1.5' <<<"$LINE" >/dev/null 2>&1; then
    ok "T3 cli: a 1.0 s busy helper already reaped, then a sleeper -> stall (group under 1.5 s)"
  else
    fail "T3 cli: a 1.0 s busy helper already reaped, then a sleeper -> stall (group under 1.5 s) — rc $RC, trace $LINE"
  fi
  # GROUP CPU: four loops of 0.2 s busy children, none near 1.5 s, the group well past it.
  _cli bash -c "for i in 1 2 3 4; do (while :; do timeout 0.2 node -e 'for(;;){}'; done) & done; wait"
  if [[ "$RC" == 97 && "$(jq -r '.outcome' <<<"$LINE")" == input ]] && jq -e '.x.run < 1.5 and .cpu >= 1.5 and (.group.utime >= .group.stime)' <<<"$LINE" >/dev/null 2>&1; then
    ok "T7 cli: parallel loops of short busy children (no process near 1.5 s) are input-caused (rc 97)"
  else
    fail "T7 cli: parallel loops of short busy children (no process near 1.5 s) are input-caused (rc 97) — rc $RC, trace $LINE"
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
  [[ ${2:-} == wrapped ]] && wrap=(timeout "$_T8" python3 -B "$LIB" run --)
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

# GROUP CPU (2026-10-30): a child of a process that ignores SIGCHLD is reaped by the kernel and leaves no
# CPU anywhere the cut can read, and an ignore the supervisor's parent had survives exec. Both entry points
# start their watched work with SIGCHLD at default (bit 17 of SigIgn: 0x10000). The ignore goes INSIDE
# `timeout`, which handles SIGCHLD itself (a handled signal resets on exec). The bare read is the control.
_chld_bare=$(env --ignore-signal=CHLD grep '^SigIgn:' /proc/self/status 2>/dev/null); _chld_bare=${_chld_bare##*[[:space:]]}
_chld_cli=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S \
  timeout "$_T8" env --ignore-signal=CHLD python3 -B "$LIB" run -- grep '^SigIgn:' /proc/self/status </dev/null 2>/dev/null); _chld_cli=${_chld_cli##*[[:space:]]}
_chld_fork=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S \
  timeout "$_T8" env --ignore-signal=CHLD python3 -B -I - "$LIB" <<'PY' 2>/dev/null
import importlib.util, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
def fn(latch):
    with open("/proc/self/status") as f:
        latch([l.split()[1] for l in f if l.startswith("SigIgn:")][0])
oc = gd.supervise_fork(fn, label="probe")
print(oc.records[0] if oc.records else "")
PY
)
if [[ ! $_chld_bare =~ ^[0-9a-f]{16}$ ]] || (( (0x$_chld_bare & 0x10000) == 0 )); then
  fail "T5c: PROBE ERROR — the parent's SIGCHLD ignore did not take (bare SigIgn '$_chld_bare')"
elif [[ $_chld_cli =~ ^[0-9a-f]{16}$ && $_chld_fork =~ ^[0-9a-f]{16}$ ]] && (( (0x$_chld_cli & 0x10000) == 0 && (0x$_chld_fork & 0x10000) == 0 )); then
  ok "T5c: under a parent that ignores SIGCHLD, the CLI's command and supervise_fork's child start with it at default"
else
  fail "T5c: under a parent that ignores SIGCHLD, the CLI's command and supervise_fork's child start with it at default — cli '$_chld_cli', fork '$_chld_fork'"
fi

# The supervisor itself also resets an inherited SIGCHLD ignore: under one, the kernel reaped the watched
# command unseen, its waitpid failed (ECHILD) and every exit status read 0 — a guard's block (2) included.
_st=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S \
  timeout "$_T8" env --ignore-signal=CHLD python3 -B "$LIB" run -- bash -c 'exit 7' </dev/null >/dev/null 2>&1; echo $?)
[[ "$_st" == 7 ]] && ok "T5d: under a parent that ignores SIGCHLD, the CLI still returns the command's own exit status (7)" \
  || fail "T5d: under a parent that ignores SIGCHLD, the CLI still returns the command's own exit status (7) — got $_st"

# PIN: the reset touches an IGNORE only, from the main thread only, and supervise_fork restores it after:
# called from a worker thread it still runs (signal.signal raises off the main thread), and a caller's own
# SIGCHLD handler is left in place (round 4 of the 2026-10-30 review, both regressions of a draft).
_got=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_DEADLINE_S timeout "$_T8" python3 -B -I - "$LIB" <<'PY' 2>&1
import importlib.util, signal, sys, threading
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
res = {}
def w():
    try:
        res["k"] = gd.supervise_fork(lambda latch: None, label="probe").kind
    except Exception as e:  # noqa: BLE001
        res["k"] = type(e).__name__
t = threading.Thread(target=w); t.start(); t.join()
h = lambda *a: None
signal.signal(signal.SIGCHLD, h)
gd.supervise_fork(lambda latch: None, label="probe")
print(res.get("k"), signal.getsignal(signal.SIGCHLD) is h)
PY
)
[[ "$_got" == "done True" ]] && ok "T5e: supervise_fork runs from a worker thread and leaves a caller's SIGCHLD handler in place" \
  || fail "T5e: supervise_fork runs from a worker thread and leaves a caller's SIGCHLD handler in place — got: $_got"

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
_KN60=$(probe_scaled 60); _KN20=$(probe_scaled 20)  # 50 ms polls: 3 s for the pgid, 1 s for the group to go (x f)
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
  for ((i = 0; i < _KN60; i++)); do [[ -s "$pg" ]] && break; sleep 0.05; done
  g=$(tr -dc 0-9 < "$pg" 2>/dev/null)
  if [[ -z "$g" ]]; then
    kill -KILL "$sup" 2>/dev/null; wait "$sup" 2>/dev/null
    fail "$1 — PROBE ERROR: the watched group never reported its pgid (waited $_KN60 x 50 ms)"; return
  fi
  before=$(_live_in "$g")
  kill -"$2" "$sup" 2>/dev/null; wait "$sup" 2>/dev/null
  for ((i = 0; i < _KN20; i++)); do after=$(_live_in "$g"); [[ "$after" == 0 ]] && break; sleep 0.05; done
  if [[ "$before" -ge 2 && "$after" == 0 ]]; then
    ok "$1 (group $g: $before live before, 0 after)"
  else
    fail "$1 — group $g: $before live before, $after after (waited $_KN20 x 50 ms)"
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

# ── F: the size floor ────────────────────────────────────────────────────
_size() {  # label expected size procs-json
  local got
  got=$(python3 -B -I - "$LIB" "$3" "$4" <<'PY' 2>&1
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
print(gd.classify(json.loads(sys.argv[3]), size=int(sys.argv[2]))[0])
PY
)
  [[ "$got" == "$2" ]] && ok "$1" || fail "$1 — expected $2, got: $got"
}
_size "F1 floor: 524,288 bytes, a stall-shaped sample -> input (on the line)" input 524288 "$_q"
_size "F2 floor: no live process at all -> input (the host decides how far a large input got)" input 40000000 '[]'
_size "F3 floor: 524,287 bytes, a stall-shaped sample -> stall (just under the line)" stall 524287 "$_q"
_fcli() {  # stdin-file(-) args… → RC, LINE
  local in=$1; shift
  : > "$TR"
  [[ $in == - ]] && in=/dev/null
  env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_GUARD_TRACE="$TR" \
    timeout "$_T8" python3 -B "$LIB" run "$@" <"$in" >"$T/F.out" 2>/dev/null
  RC=$?
  LINE=$(tail -n 1 "$TR")
}
_fcli - --bytes 524287 -- sleep 30
[[ $RC == 98 ]] && ok "F4 floor: a cut sleeper with --bytes 524287 stays a stall (rc 98)" \
  || fail "F4 floor: a cut sleeper with --bytes 524287 stays a stall (rc 98) — rc $RC, trace $LINE"
_fcli - --bytes 524288 -- sleep 30
[[ $RC == 97 ]] && jq -e '.outcome == "input" and .bytes == 524288 and .x.run < 1.5' <<<"$LINE" >/dev/null 2>&1 \
  && ok "F5 floor: a cut sleeper with --bytes 524288 is input-caused (rc 97) with X far under the line" \
  || fail "F5 floor: a cut sleeper with --bytes 524288 is input-caused (rc 97) with X far under the line — rc $RC, trace $LINE"
_fcli - --bytes 99999999 -- true
[[ $RC == 0 ]] && ok "F6 floor: a run that finishes keeps its own status whatever --bytes says" \
  || fail "F6 floor: a run that finishes keeps its own status whatever --bytes says — rc $RC"
_fcli - --bytes 1x -- true; a=$RC
_fcli - --bytes; b=$RC
[[ $a == 2 && $b == 2 ]] && ok "F7 cli: a malformed --bytes is a usage error (rc 2), never a silent 0" \
  || fail "F7 cli: a malformed --bytes is a usage error (rc 2), never a silent 0 — rc $a, $b"
head -c 524288 /dev/zero | tr '\0' 'x' > "$T/F.in"
_fcli "$T/F.in" -- sleep 30
[[ $RC == 97 ]] && jq -e '.bytes == 524288' <<<"$LINE" >/dev/null 2>&1 \
  && ok "F8 stdin: a regular file of 524,288 bytes reaches the floor with no --bytes" \
  || fail "F8 stdin: a regular file of 524,288 bytes reaches the floor with no --bytes — rc $RC, trace $LINE"
: > "$TR"
env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_GUARD_TRACE="$TR" \
  timeout "$_T8" python3 -B "$LIB" run -- sleep 30 < <(cat "$T/F.in") >/dev/null 2>&1
RC=$?; LINE=$(tail -n 1 "$TR")
[[ $RC == 97 ]] && jq -e '.bytes == 524288' <<<"$LINE" >/dev/null 2>&1 \
  && ok "F9 stdin: the same bytes on a pipe reach the same floor" \
  || fail "F9 stdin: the same bytes on a pipe reach the same floor — rc $RC, trace $LINE"
# shellcheck disable=SC2016  # the inner bash expands these
_fcli "$T/F.in" --bytes 524288 -- bash -c 'readlink /proc/self/fd/0; wc -c'
read -r f_link < "$T/F.out"; f_count=$(tail -n 1 "$T/F.out")
[[ $RC == 0 && $f_link == "$T/F.in" && $f_count == 524288 ]] \
  && ok "F10 --bytes: stdin reaches the child as that same descriptor, whole, read by nobody else" \
  || fail "F10 --bytes: stdin reaches the child as that same descriptor, whole, read by nobody else — rc $RC, link $f_link, count $f_count"
_fork() {  # size → kind
  env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_GUARD_DEADLINE_S=2.0,2.6 timeout "$_T8" python3 -B -I - "$LIB" "$1" 2>/dev/null <<'PY'
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
print(gd.supervise_fork(lambda latch: time.sleep(30), size=int(sys.argv[2])).kind)
PY
}
_fork 524288 > "$T/F.k1" & _fork 524287 > "$T/F.k2" & wait
k1=$(<"$T/F.k1"); k2=$(<"$T/F.k2")
[[ $k1 == input ]] && ok "F11 fork: supervise_fork(size=524288) reads a cut sleeper as input" \
  || fail "F11 fork: supervise_fork(size=524288) reads a cut sleeper as input — got $k1"
[[ $k2 == stall ]] && ok "F12 fork: supervise_fork(size=524287) reads it as a stall" \
  || fail "F12 fork: supervise_fork(size=524287) reads it as a stall — got $k2"
if grep -Eq 'environ[^#]*(BYTES|SIZE)' "$LIB"; then fail "F13 floor: the byte count never comes from the environment"
else ok "F13 floor: the byte count never comes from the environment"; fi
# Under --bytes the CLI never reads stdin, so one that stays open and silent cannot hold it back.
exec 8< <(exec sleep 20)
_f14=$!
_f0=$EPOCHREALTIME
_fcli /dev/fd/8 --bytes 524288 -- sleep 30
_fe=$(python3 -B -I -c "print(round($EPOCHREALTIME - $_f0, 3))")
exec 8<&-
kill -KILL "$_f14" 2>/dev/null
awk -v e="$_fe" -v b="$(probe_scaled_dec 3.0)" 'BEGIN { exit !(e < b) }' && [[ $RC == 97 ]] \
  && ok "F14 --bytes: a stdin that stays open and silent does not hold the CLI ($_fe s, rc $RC)" \
  || fail "F14 --bytes: a stdin that stays open and silent does not hold the CLI — $_fe s, rc $RC"
# A descendant that left the group survives the kill; the verdict does not wait for it. The cut is at 2.0 s
# and the verdict limit here 3.5 s, so a reap that waits for it runs to 3.35 s.
: > "$T/F.pid"
_f0=$EPOCHREALTIME
env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_GUARD_DEADLINE_S=2.0,3.5 F_PID="$T/F.pid" \
  timeout "$_T8" python3 -B "$LIB" run -- bash -c 'setsid sleep 20 </dev/null >/dev/null 2>&1 & echo $! > "$F_PID"; sleep 30' </dev/null >/dev/null 2>&1
RC=$?
_fe=$(python3 -B -I -c "print(round($EPOCHREALTIME - $_f0, 3))")
read -r _fp < "$T/F.pid" && kill -KILL "$_fp" 2>/dev/null
awk -v e="$_fe" -v b="$(probe_scaled_dec 3.0)" 'BEGIN { exit !(e < b) }' && [[ $RC == 98 ]] \
  && ok "F15 reap: a descendant that left the group does not hold the verdict ($_fe s, rc $RC)" \
  || fail "F15 reap: a descendant that left the group does not hold the verdict — $_fe s, rc $RC"

# ── L: the cut log ────────────────────────────────────────────────────────
# Each cell runs one command under the CLI with HOME (and XDG_STATE_HOME, or none) of its own; the
# cells run in parallel, a sleeper's cut costs 2.0 s of wall and no CPU.
LOGN=guard-deadline-cuts.jsonl
SECRET=4242.0123456789  # in the sleeper's argv: a record that carried command text would show it
_lcell() {  # name home xdg(-|path) argv… → $T/L.<name>: "rc elapsed"
  local name=$1 home=$2 xdg=$3 t0 rc; shift 3
  local xe=(-u XDG_STATE_HOME); [[ $xdg == - ]] || xe=(XDG_STATE_HOME="$xdg")
  t0=$EPOCHREALTIME
  env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_TRACE "${xe[@]}" HOME="$home" \
    DHX_GUARD_DEADLINE_S=2.0,2.6 timeout "$_T8" python3 -B "$LIB" run -- "$@" </dev/null >/dev/null 2>&1
  rc=$?
  echo "$rc $(python3 -c "print(round($EPOCHREALTIME - $t0, 3))")" > "$T/L.$name"
}
L=$T/L; mkdir -p "$L"/{h1,h1i,h2,h3/real,h3f/.local/state/dhx,h3r,h4,h5/.local/state/dhx,h6/.local/state/dhx,h7,h9,h10}
ln -s real "$L/h3/link"; ln -s h3r "$L/h3h"
: > "$L/h3f/target"; ln -s ../../../target "$L/h3f/.local/state/dhx/$LOGN"
chmod 0500 "$L/h5/.local/state/dhx"
python3 -c 'import sys; open(sys.argv[1], "w").write(("x" * 1023 + "\n") * 1024)' "$L/h6/.local/state/dhx/$LOGN"
_lcell L1 "$L/h1" - sleep "$SECRET" &
_lcell L2 "$L/h2" - true &
_lcell L3 "$L/h3" "$L/h3/link" sleep 30 &
_lcell L3f "$L/h3f" - sleep 30 &
_lcell L3h "$L/h3h" - sleep 30 &
_lcell L4 "$L/h4" "$T/outside" sleep 30 &
_lcell L5 "$L/h5" - sleep 30 &
_lcell L6 "$L/h6" - sleep 30 &
command -v node >/dev/null 2>&1 && _lcell L1i "$L/h1i" - node "$STUB" &
# L7 / L8: the supervise_fork entry point, and a writer that hangs 30 s (the walk patched to sleep) under
# both entry points; the CLI leg runs inside $( ), so a writer still holding its stdout would hold it.
# L8 asserts an ORDER, not a time (tier-load AC-2, 2026-11-02): the writer records its pid, then sleeps 30 s,
# and the cell passes only when that writer is still alive once the verdict is back. A verdict that waited
# on it — in-process, or through a held stdout — cannot come back before it dies, at any load.
# L9 / L10: the CLI's sample patched so the pick is no coin flip — the leader (pid == pgid) at 0.05 s of
# CPU and every other process at 0 (L9), or the leader as the group's only live process (L10).
_LW60=$(probe_scaled 60)
_lpy() {  # name home mode(fork|hang-fork|hang-cli|lead-out-cli|lead-only-cli) → $T/L.<name>: "rc-or-kind elapsed alive"
  local t0 out rc alive=- p st w
  t0=$EPOCHREALTIME
  out=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_TRACE -u XDG_STATE_HOME HOME="$2" \
    DHX_GUARD_DEADLINE_S=2.0,2.6 timeout "$_T8" python3 -B -I - "$LIB" "$3" "$T/$1.pids" 2>/dev/null <<'PY'
import importlib.util, os, sys, time
spec = importlib.util.spec_from_file_location("gd", sys.argv[1])
gd = importlib.util.module_from_spec(spec); spec.loader.exec_module(gd)
if sys.argv[2].startswith("hang"):
    def hang():  # the writer records its pid first, so the probe can reap it once L8 is read
        with open(sys.argv[3], "a") as f:
            f.write(f"{os.getpid()}\n")
        time.sleep(30)
    gd._cutlog_dir_fd = hang
if sys.argv[2].startswith("lead"):
    real = gd._sample
    def fake(pgid):
        procs, kids = real(pgid)
        if sys.argv[2] == "lead-only-cli":
            procs = [p for p in procs if p["pid"] == pgid]
        for p in procs:
            p["run"] = 0.05 if p["pid"] == pgid else 0.0
        return procs, kids
    gd._sample = fake
if sys.argv[2].endswith("cli"):
    sys.exit(gd.main(["run", "--", "sleep", "30"]))
print(gd.supervise_fork(lambda latch: time.sleep(30)).kind)
PY
  )
  rc=$?
  if [[ $3 == hang-* ]]; then
    # alive: every recorded writer still runs (state not Z) and is python3; none: it never recorded
    alive=none
    for ((w = 0; w < _LW60; w++)); do [[ -s $T/$1.pids ]] && break; sleep 0.05; done
    if [[ -s $T/$1.pids ]]; then
      alive=yes
      while read -r p; do
        st=$(awk '{ print $3 }' "/proc/$p/stat" 2>/dev/null)
        [[ -n $st && $st != Z && $(cat "/proc/$p/comm" 2>/dev/null) == python3 ]] || alive=no
      done < "$T/$1.pids"
    fi
  fi
  echo "${out:-$rc} $(python3 -c "print(round($EPOCHREALTIME - $t0, 3))") $alive" > "$T/L.$1"
}
_lpy L7 "$L/h7" fork &
_lpy L8f "$L/h7" hang-fork &
_lpy L8c "$L/h7" hang-cli &
_lpy L9 "$L/h9" lead-out-cli &
_lpy L10 "$L/h10" lead-only-cli &
wait
_lfile() { printf '%s/.local/state/dhx/%s' "$1" "$LOGN"; }
_lines() { [[ -f $1 ]] && wc -l < "$1" || echo 0; }
# The writer is asynchronous: wait for each expected record, then a margin before any absence is read.
_LN60=$(probe_scaled 60)
for _h in h1 h1i h6 h7 h9 h10; do
  for ((i = 0; i < _LN60; i++)); do [[ -s $(_lfile "$L/$_h") ]] && break; sleep 0.05; done
done
sleep 0.5
read -r rc1 el1 < "$T/L.L1"
f=$(_lfile "$L/h1")
if [[ $rc1 == 98 && $(_lines "$f") == 1 ]] \
   && jq -e '(keys == ["bytes","cut","group","guard","load1","outcome","ts","wall","x"]) and .outcome == "stall" and .cut == 2
             and (.x | keys == ["comm","majflt","minflt","run","stime","utime","wait"]) and .x.comm == "sleep"
             and (.group | keys == ["cpu","procs","stime","utime"])' "$f" >/dev/null 2>&1 \
   && [[ $(stat -c %a "$f") == 600 ]] && ! grep -q "$SECRET" "$f"; then
  ok "L1 log: a stall cut appends exactly one 0600 line with the ruled fields and no command text"
else
  fail "L1 log: a stall cut appends exactly one 0600 line with the ruled fields and no command text — rc $rc1, $(_lines "$f") lines, mode $(stat -c %a "$f" 2>/dev/null): $(head -c 400 "$f" 2>/dev/null)"
fi
if [[ ! -f $T/L.L1i ]]; then
  echo "SKIP L1i: no node on PATH"
else
  read -r rc el < "$T/L.L1i"; f=$(_lfile "$L/h1i")
  if [[ $rc == 97 && $(_lines "$f") == 1 ]] && jq -e '.outcome == "input" and .x.run >= 1.5 and (.x.minflt | type) == "number"' "$f" >/dev/null 2>&1; then
    ok "L1i log: an input cut appends one line carrying the culprit's run and fault counts"
  else
    fail "L1i log: an input cut appends one line carrying the culprit's run and fault counts — rc $rc, $(_lines "$f") lines: $(head -c 400 "$f" 2>/dev/null)"
  fi
fi
read -r rc el < "$T/L.L2"
[[ $rc == 0 && ! -e $(_lfile "$L/h2") ]] && ok "L2 log: a finished run appends nothing" \
  || fail "L2 log: a finished run appends nothing — rc $rc, $(_lines "$(_lfile "$L/h2")") lines"
read -r rc el < "$T/L.L3"
[[ $rc == 98 && -z $(find "$L/h3/real" -mindepth 1 -print -quit) ]] \
  && ok "L3 log: XDG_STATE_HOME through a symlink under \$HOME writes nothing" \
  || fail "L3 log: XDG_STATE_HOME through a symlink under \$HOME writes nothing — rc $rc, found: $(find "$L/h3/real" -mindepth 1 | head -3)"
read -r rc el < "$T/L.L3f"
[[ $rc == 98 && ! -s $L/h3f/target ]] && ok "L3f log: a symlink in the log file's place is not followed" \
  || fail "L3f log: a symlink in the log file's place is not followed — rc $rc, target $(wc -c < "$L/h3f/target") bytes"
read -r rc el < "$T/L.L3h"
[[ $rc == 98 && -z $(find "$L/h3r" -mindepth 1 -print -quit) ]] && ok "L3h log: a symlinked \$HOME writes nothing" \
  || fail "L3h log: a symlinked \$HOME writes nothing — rc $rc, found: $(find "$L/h3r" -mindepth 1 | head -3)"
read -r rc el < "$T/L.L4"
[[ $rc == 98 && ! -e $T/outside ]] && ok "L4 log: XDG_STATE_HOME outside \$HOME writes nothing (and creates nothing)" \
  || fail "L4 log: XDG_STATE_HOME outside \$HOME writes nothing (and creates nothing) — rc $rc, $(find "$T/outside" 2>/dev/null | head -3)"
read -r rc5 el5 < "$T/L.L5"
_B03=$(probe_scaled_dec 0.3); _B30=$(probe_scaled_dec 3.0)
if [[ -w $L/h5/.local/state/dhx ]]; then
  echo "SKIP L5: the 0500 directory is writable here (root?)"
elif [[ $rc5 == 98 && ! -e $(_lfile "$L/h5") ]] && python3 -c "import sys; sys.exit(not (abs($el5 - $el1) < $_B03 and $el5 < $_B30))"; then
  ok "L5 log: an unwritable directory leaves the verdict (rc 98) and its timing (${el5}s vs ${el1}s) unchanged"
else
  fail "L5 log: an unwritable directory leaves the verdict (rc 98) and its timing unchanged — rc $rc5, ${el5}s vs ${el1}s (bounds: |diff| < ${_B03}s, < ${_B30}s)"
fi
read -r rc el < "$T/L.L6"
f=$(_lfile "$L/h6")
[[ $rc == 98 && $(_lines "$f") == 1 && $(wc -c < "$f.1") == 1048576 ]] && jq -e '.outcome == "stall"' "$f" >/dev/null 2>&1 \
  && ok "L6 log: a full log (1 MB) moves to .1 and the cut starts a fresh file" \
  || fail "L6 log: a full log (1 MB) moves to .1 and the cut starts a fresh file — rc $rc, $(_lines "$f") lines, .1 $(wc -c < "$f.1" 2>/dev/null) bytes"
read -r k el < "$T/L.L7"; f=$(_lfile "$L/h7")
[[ $k == stall ]] && jq -se 'length == 1 and .[0].guard == "scope" and .[0].outcome == "stall"' "$f" >/dev/null 2>&1 \
  && ok "L7 log: a supervise_fork cut (the scope guard's path) appends one record" \
  || fail "L7 log: a supervise_fork cut (the scope guard's path) appends one record — $k, $(_lines "$f") lines: $(head -c 300 "$f" 2>/dev/null)"
# L8 is an order, not a bound (see L7 / L8 above): the verdict is back while the 30 s writer still runs.
# The elapsed figure is printed, never judged.
read -r k el al < "$T/L.L8f"
[[ $k == stall && $al == yes ]] \
  && ok "L8 log: a log write that hangs leaves supervise_fork's verdict ahead of the writer (stall in ${el}s, writer alive)" \
  || fail "L8 log: a log write that hangs leaves supervise_fork's verdict ahead of the writer — $k in ${el}s, writer $al"
read -r k el al < "$T/L.L8c"
[[ $k == 98 && $al == yes ]] \
  && ok "L8 log: a log write that hangs leaves the CLI's verdict and its stdout ahead of the writer (rc 98 in ${el}s, writer alive)" \
  || fail "L8 log: a log write that hangs leaves the CLI's verdict and its stdout ahead of the writer — rc $k in ${el}s, writer $al"
# L8's writers sleep out the rest of their 30 s hang after the verdict: reap them by recorded pid
# (comm-checked), or they outlive the probe.
while read -r pid; do
  [[ $(cat "/proc/$pid/comm" 2>/dev/null) == python3 ]] && kill "$pid" 2>/dev/null
done < <(cat "$T/L8f.pids" "$T/L8c.pids" 2>/dev/null)
read -r k el < "$T/L.L9"; f=$(_lfile "$L/h9")
[[ $k == 98 ]] && jq -se 'length == 1 and .[0].outcome == "stall" and .[0].x.comm == "sleep"' "$f" >/dev/null 2>&1 \
  && ok "L9 log: a CLI stall whose leader out-runs the command names the command, verdict unchanged (rc 98)" \
  || fail "L9 log: a CLI stall whose leader out-runs the command names the command, verdict unchanged — rc $k, $(_lines "$f") lines: $(head -c 300 "$f" 2>/dev/null)"
lead=$(python3 -c 'print(open("/proc/self/comm").read().strip())')  # the supervisor's comm, which its forked leader keeps
read -r k el < "$T/L.L10"; f=$(_lfile "$L/h10")
[[ $k == 98 ]] && jq -se --arg c "$lead" 'length == 1 and .[0].outcome == "stall" and .[0].x.comm == $c' "$f" >/dev/null 2>&1 \
  && ok "L10 log: a CLI cut whose only live process is the leader still records it ($lead), verdict unchanged (rc 98)" \
  || fail "L10 log: a CLI cut whose only live process is the leader still records it ($lead), verdict unchanged — rc $k, $(_lines "$f") lines: $(head -c 300 "$f" 2>/dev/null)"

# ── M: the override cut mark (2026-11-12) ──────────────────────────────────
# decisions.md § "A deadline cut after the git guard meets a core.hooksPath override is refused (2026-11-12)". The
# CLI hands the watched command the write end of a pipe (DHX_GUARD_MARK_FD); a command that wrote MARK_TOKEN there
# before the cut exits RC_MARK (96) whatever classify reads, and the trace and the cut log keep classify's outcome
# beside "mark". The lib before this change fails M1, M2, M5, M6 and M7 (no such descriptor: the write fails).
_cli bash -c 'printf "hookspath\n" >&"$DHX_GUARD_MARK_FD"; exec sleep 30'
if [[ "$RC" == 96 ]] && jq -e '.outcome == "stall" and .mark == "hookspath"' <<<"$LINE" >/dev/null 2>&1; then
  ok "M1 mark: a sleeper that marked itself is refused at the cut (rc 96), the trace keeps the stall reading beside the mark"
else
  fail "M1 mark: a sleeper that marked itself is refused at the cut (rc 96) — rc $RC, trace $LINE"
fi
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP M2: no node on PATH"
else
  _cli bash -c 'printf "hookspath\n" >&"$DHX_GUARD_MARK_FD"; exec node "$0"' "$STUB"
  if [[ "$RC" == 96 ]] && jq -e '.outcome == "input" and .mark == "hookspath"' <<<"$LINE" >/dev/null 2>&1; then
    ok "M2 mark: an input-caused cut after the mark exits 96 too (the trace says input)"
  else
    fail "M2 mark: an input-caused cut after the mark exits 96 too — rc $RC, trace $LINE"
  fi
fi
_cli bash -c 'printf "hookspath\n" >&"$DHX_GUARD_MARK_FD"; exit 3'
[[ "$RC" == 3 ]] && ok "M3 mark: a run that finishes keeps its own status (3) after marking" \
  || fail "M3 mark: a run that finishes keeps its own status (3) after marking — rc $RC, trace $LINE"
_cli bash -c 'printf "other\n" >&"$DHX_GUARD_MARK_FD"; exec sleep 30'
if [[ "$RC" == 98 ]] && jq -e 'has("mark") | not' <<<"$LINE" >/dev/null 2>&1; then
  ok "M4 mark: text other than the token is no mark: the stall allows (rc 98)"
else
  fail "M4 mark: text other than the token is no mark: the stall allows (rc 98) — rc $RC, trace $LINE"
fi
_cli bash -c 'bash -c "printf \"hookspath\\n\" >&\"\$DHX_GUARD_MARK_FD\""; exec sleep 30'
[[ "$RC" == 96 ]] && ok "M5 mark: a nested process inherits the descriptor and its mark counts (rc 96)" \
  || fail "M5 mark: a nested process inherits the descriptor and its mark counts — rc $RC, trace $LINE"
: > "$TR"
env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_GUARD_MARK_FD=1 DHX_GUARD_DEADLINE_S=2.0,2.6 DHX_GUARD_TRACE="$TR" \
  timeout "$_T8" python3 -B "$LIB" run -- bash -c '[[ "$DHX_GUARD_MARK_FD" != 1 ]] && printf "hookspath\n" >&"$DHX_GUARD_MARK_FD"; exec sleep 30' \
  </dev/null >/dev/null 2>&1
RC=$?
[[ "$RC" == 96 ]] && ok "M6 mark: an inherited DHX_GUARD_MARK_FD is replaced by the CLI's own descriptor (rc 96)" \
  || fail "M6 mark: an inherited DHX_GUARD_MARK_FD is replaced by the CLI's own descriptor — rc $RC"
_MH=$T/mh; mkdir -p "$_MH"
env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 -u DHX_GUARD_TRACE -u XDG_STATE_HOME HOME="$_MH" DHX_GUARD_DEADLINE_S=2.0,2.6 \
  timeout "$_T8" python3 -B "$LIB" run -- bash -c 'printf "hookspath\n" >&"$DHX_GUARD_MARK_FD"; exec sleep 30' </dev/null >/dev/null 2>&1
RC=$?
f="$_MH/.local/state/dhx/$LOGN"
for ((i = 0; i < _LN60; i++)); do [[ -s $f ]] && break; sleep 0.05; done
if [[ "$RC" == 96 ]] && jq -se 'length == 1 and .[0].outcome == "stall" and .[0].mark == "hookspath"
     and (.[0] | keys == ["bytes","cut","group","guard","load1","mark","outcome","ts","wall","x"])' "$f" >/dev/null 2>&1; then
  ok "M7 log: a marked cut's record carries the mark beside the stall outcome"
else
  fail "M7 log: a marked cut's record carries the mark beside the stall outcome — rc $RC: $(head -c 300 "$f" 2>/dev/null)"
fi

echo
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" == 0 ]]
