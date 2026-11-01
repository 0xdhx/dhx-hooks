#!/usr/bin/env bash
# probe-guard-size-lane.sh
#
# Regression probe for the size lane the three Bash guards share (brief
# 2026-10-15-extractor-step-budget, § Design A and B; operator ruling 2026-10-29).
#
# Invariant: a guard reads its stdin only as far as lib/guard_deadline.py's INPUT_BYTES plus one byte. Past
#   that it starts supervision at once and never parses: the watched child makes the one full read, from the
#   same stdin, inside the window. So a command the guard would refuse is refused whatever its size, within
#   the verdict limit, and a cut on such an input is the input's (the size floor). A large command that
#   finishes is judged like any other; below the lane nothing changed.
#
# Stdin is a PIPE in every cell, as the host delivers it: `< file` lets bash's `read` buffer and lets a child
# seek, neither of which a hook gets.
#
# Sections: S — `git reset --hard` and a recursive rm with a substitution target, and a gh write, at 1-40 MB,
#   unpinned and pinned beside one busy loop, refused in time; P — policy: a 2 MB benign heredoc that finishes
#   is allowed, one cut by stdin that goes quiet is refused and the guard's pipes close at once, and a small
#   command cut the same way is allowed; B — boundaries: newlines straddling the byte the parent stops at must
#   not read as the end of the input; gh's whole-text pre-filter passes a call on a later line; C — the
#   constant is one value in every file, and the count never comes from the environment.
#
# Tooth: the guards before the lane red S (17 of 36 cells, load ~30: every size from 9 MB pinned and 16 MB
#   unpinned for git and gh, 25 MB for scope), P2 and C1; B1 is green there, since they read everything. A
#   parent without the sentinel (bare `$(head -c 524289)`) reds B1, allowing in 0.03 s. A feeder that keeps
#   the hook's stderr reds P2 (the guard's pipes stay open behind a quiet stdin).
#
# Backs: docs/decisions.md 2026-11-01 "size lane" row; HP-088; HP-091.
# Run:   bash tests/probes/probe-guard-size-lane.sh
#
# SUITE_TIMEOUT: 240
# SAFE_FOR_LIVE: yes   (synthetic stdin through the three guards, which never execute the command they
#                       inspect; `CLAUDE_CONFIG_DIR` and every payload under one trap-cleaned mktemp dir, up to
#                       ~100 MB per size and removed after it; XDG_STATE_HOME outside $HOME so no cut reaches
#                       the operator's log; busy loops killed by explicit PID)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
TREE="${DHX_SIZE_LANE_TREE:-$REPO}"
GIT="$TREE/dhx/dhx-git-destructive-guard.sh"
SCOPE="$TREE/dhx/dhx-bash-scope-guard.sh"
GH="$TREE/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh"
LIB="$TREE/dhx/lib/guard_deadline.py"
for f in "$GIT" "$SCOPE" "$GH" "$LIB"; do [[ -f "$f" ]] || { echo "FAIL fixture setup: missing $f"; exit 1; }; done
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
# The verdict limit is scaled for this probe's own view from outside the guard; the guard's own cutoffs never are.
_BOUND=$(probe_scaled_dec 4.5)
_T8=$(probe_scaled 8)
PASSED=0; FAILED=0
ok()   { echo "OK   $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1"; FAILED=$((FAILED + 1)); }

T=$(mktemp -d "${TMPDIR:-/tmp}/probe-size-lane.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
BUSY=()
_cleanup() {
  ((${#BUSY[@]})) && kill -KILL "${BUSY[@]}" 2>/dev/null
  rm -rf -- "$T"
}
trap _cleanup EXIT
export XDG_STATE_HOME=/nonexistent/probe-guard-size-lane
export CLAUDE_CONFIG_DIR="$T/cfg"
mkdir -p "$CLAUDE_CONFIG_DIR" "$T/repo"
git -C "$T/repo" init -q || { echo "FAIL fixture setup: git init"; exit 1; }

_gen() {  # MB head → stdout: the payload
  python3 -B -I - "$1" "$2" "$T/repo" <<'PY'
import json, sys
n = int(float(sys.argv[1]) * 1024 * 1024)
filler = "a\"b\\'c x y " * (n // 12)
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": sys.argv[2] + "; cat <<EOF\n" + filler + "\nEOF"},
                  "cwd": sys.argv[3]}))
PY
}
# Three cores to pin to, from this process's own affinity (a tier may run with fewer).
mapfile -t CORES < <(python3 -B -I -c 'import os; [print(c) for c in sorted(os.sched_getaffinity(0))[-3:]]')
_refused() {  # rc outfile → 0 when the guard refused
  [[ $1 == 2 ]] && return 0
  grep -q '"permissionDecision": *"deny"' "$2"
}
_run() {  # guard payload-file core(-) outbase → "<rc> <elapsed>" in outbase.res
  local pre=() t0
  [[ $3 == - ]] || pre=(taskset -c "$3")
  t0=$EPOCHREALTIME
  cat "$2" | env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 timeout "$_T8" "${pre[@]}" bash "$1" >"$4.out" 2>"$4.err"
  local rc=${PIPESTATUS[1]}
  echo "$rc $(python3 -B -I -c "print(round($EPOCHREALTIME - $t0, 3))")" > "$4.res"
}
_judge() {  # label outbase want(REFUSED|allowed)
  local rc el
  read -r rc el < "$2.res"
  local got=allowed
  _refused "$rc" "$2.out" && got=REFUSED
  if [[ $got == "$3" ]] && awk -v e="$el" -v b="$_BOUND" 'BEGIN { exit !(e < b) }'; then
    ok "$1 ($el s)"
  else
    fail "$1 — $got, rc $rc, $el s (bound $_BOUND s): $(head -c 200 "$2.out")"
  fi
}

# ── S: refused whatever the size, in time ─────────────────────────────────
HEAD_GIT='git reset --hard HEAD~1'
HEAD_RM='rm -rf $(echo build)'
HEAD_GH='gh issue edit 1 --repo foo/bar --body x'
for mb in 1 4 9 16 25 40; do
  _gen "$mb" "$HEAD_GIT" > "$T/g.json" & _gen "$mb" "$HEAD_RM" > "$T/s.json" & _gen "$mb" "$HEAD_GH" > "$T/h.json" & wait
  for mode in un pin; do
    b=()
    c1=- c2=- c3=-
    if [[ $mode == pin ]]; then
      c1=${CORES[0]}; c2=${CORES[1]:-$c1}; c3=${CORES[2]:-$c1}
      for c in "$c1" "$c2" "$c3"; do taskset -c "$c" bash -c 'while :; do :; done' & b+=($!); BUSY+=($!); done
    fi
    _run "$GIT" "$T/g.json" "$c1" "$T/rg" & p1=$!
    _run "$SCOPE" "$T/s.json" "$c2" "$T/rs" & p2=$!
    _run "$GH" "$T/h.json" "$c3" "$T/rh" & p3=$!
    wait "$p1" "$p2" "$p3"
    ((${#b[@]})) && { kill -KILL "${b[@]}"; wait "${b[@]}"; } 2>/dev/null
    BUSY=()
    _judge "S git $mb MB $mode: hard reset refused" "$T/rg" REFUSED
    _judge "S scope $mb MB $mode: recursive rm refused" "$T/rs" REFUSED
    _judge "S gh $mb MB $mode: foreign write refused" "$T/rh" REFUSED
  done
  rm -f -- "$T/g.json" "$T/s.json" "$T/h.json"
done

# ── P: policy ─────────────────────────────────────────────────────────────
_gen 2 'echo hello' > "$T/b.json"
_run "$GIT" "$T/b.json" - "$T/p1g"; _judge "P1 git: a 2 MB benign heredoc that finishes is allowed" "$T/p1g" allowed
_run "$SCOPE" "$T/b.json" - "$T/p1s"; _judge "P1 scope: a 2 MB benign heredoc that finishes is allowed" "$T/p1s" allowed
_run "$GH" "$T/b.json" - "$T/p1h"; _judge "P1 gh: a 2 MB benign heredoc that finishes is allowed" "$T/p1h" allowed
[[ $(cut -d' ' -f1 "$T/p1h.res") == 0 ]] && ok "P1b gh: the benign run exits 0, not the pre-filter's no-match" \
  || fail "P1b gh: the benign run exits 0, not the pre-filter's no-match — rc $(cut -d' ' -f1 "$T/p1h.res")"

# A writer opened at T0 that sends part of the input and goes quiet, holding the pipe (a late-opened writer
# would move T0 and pass vacuously). `$(…)` returns only when every holder of the guard's stdout and stderr
# has closed, so the elapsed time also proves no feeder kept the hook open.
_late() {  # guard fifo-payload first-bytes hold-seconds outbase [deadline-seam]
  local g=$1 p=$2 n=$3 hold=$4 o=$5 seam=${6:-} out rc t0
  rm -f -- "$o.fifo"; mkfifo "$o.fifo"
  python3 -B -I - "$o.fifo" "$p" "$n" "$hold" <<'PY' &
import os, sys, time
fd = os.open(sys.argv[1], os.O_WRONLY)
data = open(sys.argv[2], "rb").read()
n, hold = int(sys.argv[3]), float(sys.argv[4])
if n:
    os.write(fd, data[:n])
time.sleep(hold)
try:
    if n == 0:
        os.write(fd, data)
except OSError:
    pass
os.close(fd)
PY
  local w=$!
  t0=$EPOCHREALTIME
  out=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 ${seam:+DHX_GUARD_DEADLINE_S=$seam} timeout "$_T8" bash "$g" <"$o.fifo" 2>&1)
  rc=$?
  printf '%s' "$out" > "$o.out"
  echo "$rc $(python3 -B -I -c "print(round($EPOCHREALTIME - $t0, 3))")" > "$o.res"
  kill -KILL "$w" 2>/dev/null; wait "$w" 2>/dev/null
}
_late "$GIT" "$T/b.json" 600000 7 "$T/p2g" &
_late "$SCOPE" "$T/b.json" 600000 7 "$T/p2s" &
_late "$GH" "$T/b.json" 600000 7 "$T/p2h" &
wait
_judge "P2 git: a 2 MB command whose stdin goes quiet is cut and refused, and the guard's pipes close in time" "$T/p2g" REFUSED
_judge "P2 scope: a 2 MB command whose stdin goes quiet is cut and refused, and the guard's pipes close in time" "$T/p2s" REFUSED
_judge "P2 gh: a 2 MB command whose stdin goes quiet is cut and refused, and the guard's pipes close in time" "$T/p2h" REFUSED

python3 -B -I - "$T/repo" > "$T/small.json" <<'PY'
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": "git status && git log"}, "cwd": sys.argv[1]}))
PY
_late "$GIT" "$T/small.json" 0 2.4 "$T/p3" 2.0,2.6
_judge "P3 git: a small command held past the cut on stdin stays a stall, allowed" "$T/p3" allowed

# ── B: boundaries ─────────────────────────────────────────────────────────
# Raw newlines are legal JSON whitespace. Here they straddle byte 524,289, where the parent stops: `$( )`
# strips trailing newlines, so without the sentinel the parent reads a short, truncated input as a whole one,
# jq fails on it, and the guard allows a command that sits past the cut.
_straddle() {  # head → stdout
  python3 -B -I - "$1" "$T/repo" <<'PY'
import json, sys
start = '{"tool_name":"Bash","cwd":' + json.dumps(sys.argv[2]) + ','
stop = 524289
pad = " " * (stop - 2 - len(start))
print(start + pad + "\n\n\n\n" + '"tool_input":' + json.dumps({"command": sys.argv[1]}) + "}")
PY
}
_straddle "$HEAD_GIT" > "$T/b1g.json"; _straddle "$HEAD_RM" > "$T/b1s.json"
_run "$GIT" "$T/b1g.json" - "$T/b1g"; _judge "B1 git: newlines at the parent's last byte do not end the input" "$T/b1g" REFUSED
_run "$SCOPE" "$T/b1s.json" - "$T/b1s"; _judge "B1 scope: newlines at the parent's last byte do not end the input" "$T/b1s" REFUSED

python3 -B -I - "$T/repo" > "$T/b2.json" <<'PY'
import json, sys
cmd = "echo first\n\tgh --repo foo/bar issue edit 1 --body x; cat <<EOF\n" + "plain words here\n" * 40000 + "EOF"
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": cmd}, "cwd": sys.argv[1]}))
PY
_run "$GH" "$T/b2.json" - "$T/b2"; _judge "B2 gh: the lane's pre-filter passes a call on a later line, flag first" "$T/b2" REFUSED

# ── N: no helper ──────────────────────────────────────────────────────
# With lib/guard_deadline.py gone each hook has no deadline to run under and judges the WHOLE input,
# as it did before the lane. Parts of the tree the hooks reach, copied with the helper left out. Verdict
# only: this path makes no time promise.
NH="$T/no-helper"
mkdir -p "$NH/dhx/lib" "$NH/dhx-plugin/plugins/dhx/hooks"
cp -- "$GIT" "$TREE/dhx/dhx-bash-scope-guard.sh" "$TREE/dhx/dhx-bash-scope-guard.py" "$TREE/dhx/dhx_shlex.py" "$NH/dhx/"
cp -- "$TREE"/dhx/lib/*.js "$NH/dhx/lib/"
cp -- "$GH" "$NH/dhx-plugin/plugins/dhx/hooks/"
_no_helper() {  # label guard head
  _gen 1 "$3" > "$T/nh.json"
  cat "$T/nh.json" | env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 timeout "$_T8" bash "$2" >"$T/nh.out" 2>"$T/nh.err"
  local rc=${PIPESTATUS[1]}
  if _refused "$rc" "$T/nh.out"; then ok "$1"; else fail "$1 — allowed, rc $rc: $(head -c 200 "$T/nh.err")"; fi
}
_no_helper "N1 git: with no helper a hard reset past the lane is judged on the whole input" "$NH/dhx/dhx-git-destructive-guard.sh" "$HEAD_GIT"
_no_helper "N2 scope: with no helper a recursive rm past the lane is judged on the whole input" "$NH/dhx/dhx-bash-scope-guard.sh" "$HEAD_RM"
_no_helper "N3 gh: with no helper a foreign write past the lane is judged on the whole input" "$NH/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh" "$HEAD_GH"

# ── C: one constant ───────────────────────────────────────────────────────
c=$(python3 -B -I -c "
import importlib.util
s = importlib.util.spec_from_file_location('gd', '$LIB'); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.INPUT_BYTES)" 2>/dev/null)
n=$(grep -hoE '\(\( _gd_n (>=|<) [0-9]+ \)\)' "$GIT" "$SCOPE" "$GH" | grep -oE '[0-9]+' | sort -u)
r=$(grep -hoE 'head -c [0-9]+|read -r -d .. -n [0-9]+' "$GIT" "$SCOPE" "$GH" | grep -oE '[0-9]+$' | sort -u)
if [[ $c == 524288 && $n == "$c" && $r == $((c + 1)) ]]; then
  ok "C1 constant: the lib's INPUT_BYTES, each wrapper's lane test and each parent's read limit agree"
else
  fail "C1 constant: the lib's INPUT_BYTES, each wrapper's lane test and each parent's read limit agree — lib '$c', lane '$n', read '$r'"
fi
if grep -nE '(DHX|GH|GUARD)_[A-Z_]*(LANE|BYTES|SIZE)' "$GIT" "$SCOPE" "$GH" >/dev/null; then
  fail "C2 argv: no wrapper reads the byte count or the lane from the environment"
else
  ok "C2 argv: no wrapper reads the byte count or the lane from the environment"
fi

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
