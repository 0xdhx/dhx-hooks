#!/usr/bin/env bash
# probe-pytest-cgroup-cap.sh
#
# Deterministic regression probe for dhx/dhx-pytest-cgroup-cap.sh (DHX-7
# mid-session pytest OOM cap). Covers, with NO real systemd-run invocation:
#   - classifier — pytest-as-command (positive) vs pytest-as-argument (negative)
#   - rewrite shape (2026-10-06) — `<dhx-cgroup-selfscope.sh> MemoryMax=… Label=…; `
#     PREPENDED to the ORIGINAL command, which stays top-level and byte-identical
#     (so CC's settings ask/deny rules still see its segments — HP-061), NO
#     RuntimeMaxSec by default (memory-only). Cells [40]-[42] fail on the pre-fix
#     `systemd-run … bash -c '<original>'` hook (negative-controlled 2026-10-06).
#   - quoting — a single-quoted -k expression survives (rewrite parses)
#   - config — DHX_PYTEST_CAP_MEM overrides the ceiling; DHX_PYTEST_CAP_RUNTIME
#     opts a runtime cap back in
#   - fail-open — empty command / bad JSON / already-wrapped / host lacks
#     systemd-run  → emits {} (run unchanged)
#   - latency (2026-10-09) — [44] the fast path's INVARIANT (every head shape
#     carries the literal `pytest`); [45]-[47] a 2,000-segment command classifies
#     at a CONSTANT grep/sed exec count (counted by a PATH shim): 0 without
#     `pytest`, 1-4 with it, and a deep invocation is still rewritten; [48] wall
#     time under 2.5 s. The pre-fix per-segment hook fails [44]-[46] and [48]
#     (10,001 execs, ~13 s per call; negative-controlled 2026-10-09).
#
# The cap actually FIRING (exit 137 on a real memory-hungry pytest) is the
# companion e2e probe (probe-pytest-cgroup-cap-e2e.sh, SAFE_FOR_LIVE: no).
#
# Backs:
#   - docs/decisions.md — 2026-06-30 DHX-7 mid-session pytest cgroup-cap row
#   - docs/hook-patterns.md — HP-003 (PreToolUse:Bash fires for subagent calls),
#     HP-041 (updatedInput rewrite), HP-045 (cgroup MemoryMax → 137), HP-061
#     (rules are re-checked on the rewritten input — why the original stays top-level)
#   - docs/decisions.md — 2026-10-06 self-scope rewrite row
#   - docs/decisions.md — 2026-10-09 classifier latency row
#   - .planning/backlog/shipped/2026-06-30-test-gate-cgroup-cap-mid-session-pytest-oom-design.md
#
# Run: bash tests/probes/probe-pytest-cgroup-cap.sh
#
# SAFE_FOR_LIVE: yes  (no real systemd-run: a PATH stub satisfies the
#                      availability check so only the rewritten STRING is
#                      asserted, never executed; fixtures + stub bins live under
#                      a per-run mktemp dir; never reads/writes live ~/.cache/dhx,
#                      ~/.claude, or any user systemd state.)
# RUNTIME: ~1s

set -u
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

HOOK="/home/dhx/repos/hooks/dhx/dhx-pytest-cgroup-cap.sh"
TMP=$(mktemp -d /tmp/probe-pytest-cgroup-cap.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

# --- Stub PATH where dhx_cgroup_available() returns true (no real systemd). ---
AVAIL_BIN="$TMP/avail-bin"
mkdir -p "$AVAIL_BIN"
printf '#!/usr/bin/env bash\nexit 0\n' > "$AVAIL_BIN/systemd-run"
printf '#!/usr/bin/env bash\nexit 0\n' > "$AVAIL_BIN/systemctl"
chmod +x "$AVAIL_BIN/systemd-run" "$AVAIL_BIN/systemctl"

# --- Stub PATH WITHOUT systemd-run (mirrors host tools, omits the one binary)
# so dhx_cgroup_available() returns false → fail-open. ---
NO_SYSTEMD_BIN="$TMP/no-systemd-bin"
mkdir -p "$NO_SYSTEMD_BIN"
for tool in jq bash sh sed grep tr cat env dirname printf head tail awk cut; do
  resolved=$(command -v "$tool" 2>/dev/null) || continue
  ln -sf "$resolved" "$NO_SYSTEMD_BIN/$tool"
done   # deliberately NOT linking systemd-run

# run_hook CMD_JSON [extra-env KEY=VAL ...] — fires the hook with the AVAIL stub
# prepended to PATH; captures HOOK_OUT. The first arg is a full stdin JSON string.
HOOK_OUT=""
run_hook() {
  local json="$1"; shift
  # Enrich every well-formed payload with the OPTIONAL Bash fields a real CC
  # call can carry (timeout / description / run_in_background): updatedInput
  # REPLACES the whole tool-input object (CC consumes `updatedInput ?? t`, no
  # merge — verified from CC 2.1.241 source), so a rewrite emitting {command}
  # alone silently drops them. Deliberately-invalid JSON fixtures pass through
  # untouched (jq fails → keep the original string).
  local enriched
  enriched=$(jq -c '.tool_input += {timeout:600000, description:"probe payload", run_in_background:true}' \
               <<< "$json" 2>/dev/null) || enriched="$json"
  [ -n "$enriched" ] || enriched="$json"
  local env_args=("PATH=$AVAIL_BIN:$PATH")
  [ "$#" -gt 0 ] && env_args+=("$@")
  HOOK_OUT=$(printf '%s' "$enriched" | env "${env_args[@]}" bash "$HOOK" 2>/dev/null)
}

# extract the rewritten command (empty if {} / no rewrite)
rewritten_cmd() { jq -r '.hookSpecificOutput.updatedInput.command // empty' <<< "$HOOK_OUT" 2>/dev/null; }

assert_rewritten() {  # LABEL  ORIGINAL_CMD
  local label="$1" orig="$2" rc
  rc=$(rewritten_cmd)
  if [ -z "$rc" ]; then
    echo "FAIL $label (expected a rewrite, got: $HOOK_OUT)"; FAIL=$((FAIL+1)); return
  fi
  local ok=1
  grep -Eq '/dhx-cgroup-selfscope\.sh MemoryMax=' <<< "$rc" || ok=0
  grep -Fq "bash -c '" <<< "$rc"                   && ok=0
  # The original is the byte-identical TAIL, after the helper's `; ` (top-level).
  [[ "$rc" == *"; $orig" ]]                        || ok=0
  # Preservation: updatedInput replaces the WHOLE tool_input, so the rewrite
  # must re-emit the caller's optional fields intact ({command} alone drops
  # them — the caller's 600000ms timeout reverts to the default and
  # run_in_background:true silently becomes false).
  [ "$(jq -r '.hookSpecificOutput.updatedInput.timeout // empty' <<< "$HOOK_OUT" 2>/dev/null)" = "600000" ] || ok=0
  [ "$(jq -r '.hookSpecificOutput.updatedInput.description // empty' <<< "$HOOK_OUT" 2>/dev/null)" = "probe payload" ] || ok=0
  [ "$(jq -r '.hookSpecificOutput.updatedInput.run_in_background // empty' <<< "$HOOK_OUT" 2>/dev/null)" = "true" ] || ok=0
  if [ "$ok" -eq 1 ]; then echo "OK   $label"; PASS=$((PASS+1))
  else echo "FAIL $label (rewrite missing an expected token or a preserved field): $HOOK_OUT"; FAIL=$((FAIL+1)); fi
}

assert_noop() {  # LABEL
  local label="$1"
  if [ "$HOOK_OUT" = "{}" ]; then echo "OK   $label"; PASS=$((PASS+1))
  else echo "FAIL $label (expected {}, got: $HOOK_OUT)"; FAIL=$((FAIL+1)); fi
}

# ----------------------------------------------------------------------------
# Positive — pytest is the command being run → rewrite.
# ----------------------------------------------------------------------------
run_hook '{"tool_input":{"command":"pytest"}}';                         assert_rewritten "[1] bare pytest" "pytest"
run_hook '{"tool_input":{"command":"pytest tests/ -n4"}}';              assert_rewritten "[2] pytest + xdist args" "pytest tests/ -n4"
run_hook '{"tool_input":{"command":"python -m pytest tests/test_x.py"}}'; assert_rewritten "[3] python -m pytest" "python -m pytest tests/test_x.py"
run_hook '{"tool_input":{"command":"python3 -m pytest"}}';              assert_rewritten "[4] python3 -m pytest" "python3 -m pytest"
run_hook '{"tool_input":{"command":".venv/bin/python -m pytest"}}';     assert_rewritten "[5] venv python -m pytest" ".venv/bin/python -m pytest"
run_hook '{"tool_input":{"command":".venv/bin/pytest -q"}}';            assert_rewritten "[6] path-prefixed pytest" ".venv/bin/pytest -q"
run_hook '{"tool_input":{"command":"uv run pytest -q"}}';               assert_rewritten "[7] uv run pytest" "uv run pytest -q"
run_hook '{"tool_input":{"command":"poetry run pytest"}}';              assert_rewritten "[8] poetry run pytest" "poetry run pytest"
run_hook '{"tool_input":{"command":"uv run python -m pytest"}}';        assert_rewritten "[9] uv run python -m pytest" "uv run python -m pytest"
run_hook '{"tool_input":{"command":"cd sub && pytest tests/"}}';        assert_rewritten "[10] cd subdir && pytest" "cd sub && pytest tests/"
run_hook '{"tool_input":{"command":"PYTHONPATH=. pytest"}}';            assert_rewritten "[11] env-prefixed pytest" "PYTHONPATH=. pytest"

# ----------------------------------------------------------------------------
# Negative — pytest appears only as an argument / substring → no-op.
# ----------------------------------------------------------------------------
run_hook '{"tool_input":{"command":"pip install pytest"}}';             assert_noop "[12] pip install pytest"
run_hook '{"tool_input":{"command":"pip install pytest-xdist"}}';       assert_noop "[13] pip install pytest-xdist"
run_hook '{"tool_input":{"command":"grep pytest foo.txt"}}';            assert_noop "[14] grep pytest"
run_hook '{"tool_input":{"command":"echo run pytest now"}}';            assert_noop "[15] echo pytest"
run_hook '{"tool_input":{"command":"cat pytest.ini"}}';                 assert_noop "[16] cat pytest.ini"
run_hook '{"tool_input":{"command":"git commit -m \"fix pytest flake\""}}'; assert_noop "[17] pytest in commit msg"
run_hook '{"tool_input":{"command":"npm test"}}';                       assert_noop "[18] npm test"
run_hook '{"tool_input":{"command":"make test"}}';                      assert_noop "[19] make test (Makefile-indirect — fail-safe uncapped)"

# ----------------------------------------------------------------------------
# Quoting — single-quoted -k expression survives the rewrite intact.
# ----------------------------------------------------------------------------
run_hook "{\"tool_input\":{\"command\":\"pytest -k 'foo or bar'\"}}"
RC=$(rewritten_cmd)
if [ -n "$RC" ] && bash -n <<< "$RC" 2>/dev/null; then
  echo "OK   [20] quoted -k expr → rewrite is syntactically valid"; PASS=$((PASS+1))
else
  echo "FAIL [20] quoted -k expr rewrite failed to parse: $RC"; FAIL=$((FAIL+1))
fi
# A non-pytest command that merely contains an uppercase PYTEST token in an
# argument is not rewritten (sanity — argv round-trip under a real cap is proven
# by the e2e probe).
run_hook '{"tool_input":{"command":"printf %s PYTEST_MARKER_42"}}'
assert_noop "[21] non-pytest printf is not rewritten (sanity)"

# ----------------------------------------------------------------------------
# Config — memory override + runtime opt-in.
# ----------------------------------------------------------------------------
run_hook '{"tool_input":{"command":"pytest"}}' "DHX_PYTEST_CAP_MEM=2G"
RC=$(rewritten_cmd)
if grep -Eq 'MemoryMax=2G' <<< "$RC"; then echo "OK   [22] DHX_PYTEST_CAP_MEM=2G honored"; PASS=$((PASS+1))
else echo "FAIL [22] mem override not applied: $RC"; FAIL=$((FAIL+1)); fi

run_hook '{"tool_input":{"command":"pytest"}}'
RC=$(rewritten_cmd)
if grep -Eq 'RuntimeMaxSec' <<< "$RC"; then echo "FAIL [23] default must NOT set RuntimeMaxSec: $RC"; FAIL=$((FAIL+1))
else echo "OK   [23] memory-only by default (no RuntimeMaxSec)"; PASS=$((PASS+1)); fi

run_hook '{"tool_input":{"command":"pytest"}}' "DHX_PYTEST_CAP_RUNTIME=30"
RC=$(rewritten_cmd)
if grep -Eq 'RuntimeMaxSec=30s' <<< "$RC"; then echo "OK   [24] DHX_PYTEST_CAP_RUNTIME=30 opts a runtime cap in"; PASS=$((PASS+1))
else echo "FAIL [24] runtime opt-in not applied: $RC"; FAIL=$((FAIL+1)); fi

# ----------------------------------------------------------------------------
# Fail-open.
# ----------------------------------------------------------------------------
run_hook '{"tool_input":{"command":""}}';                               assert_noop "[25] empty command → {}"
run_hook 'not valid json at all';                                       assert_noop "[26] bad JSON → {}"
run_hook '{"tool_input":{"command":"systemd-run --user --scope -- pytest"}}'; assert_noop "[27] already cgroup-wrapped → {}"
run_hook '{"tool_input":{"command":"MemoryMax-mention pytest"}}';       assert_noop "[28] MemoryMax substring bypass → {}"
run_hook '{"tool_input":{"command":"/x/dhx-cgroup-selfscope.sh MemoryMax=1G Label=x; pytest"}}'; assert_noop "[27c] already self-scoped → {} (no double move)"
# The helper's NAME inside an argument is not a wrap: still capped (the pre-fix
# hook capped it; a substring bypass on the name lost it — close review 2026-10-06).
run_hook '{"tool_input":{"command":"pytest --basetemp=/x/dhx-cgroup-selfscope-probe"}}'; assert_rewritten "[43] helper name as an argument → still rewritten" "pytest --basetemp=/x/dhx-cgroup-selfscope-probe"

# Host lacks systemd-run → even a real pytest command is left unchanged.
HOOK_OUT=$(printf '%s' '{"tool_input":{"command":"pytest"}}' \
  | env "PATH=$NO_SYSTEMD_BIN" bash "$HOOK" 2>/dev/null)
assert_noop "[29] no systemd-run on PATH → fail-open {}"

# systemd-run present but busctl absent → the helper could not move the shell, so
# the hook must not rewrite at all (fail-open, unchanged command).
HOOK_OUT=$(printf '%s' '{"tool_input":{"command":"pytest"}}' \
  | env "PATH=$AVAIL_BIN:$NO_SYSTEMD_BIN" bash "$HOOK" 2>/dev/null)
assert_noop "[29b] no busctl on PATH → fail-open {}"

# ----------------------------------------------------------------------------
# Per-project .claude/test-gate.json memory_max (2026-08-07 — DHX-7 deferral
# closed). Resolution key is stdin `.cwd` ONLY. The config is REPO-CONTROLLED
# and therefore untrusted: strictly validated, clamped to the ceiling, and a bad
# value falls back to the DEFAULT (never to an uncapped {} — a hostile config
# must not be able to un-cap the command).
# ----------------------------------------------------------------------------
PROJ="$TMP/proj"; mkdir -p "$PROJ/.claude"
cfg_run() {  # CONFIG_JSON_OR_EMPTY  → sets RC to the rewritten command
  if [ -n "$1" ]; then printf '%s' "$1" > "$PROJ/.claude/test-gate.json"
  else rm -f "$PROJ/.claude/test-gate.json"; fi
  run_hook "{\"tool_input\":{\"command\":\"pytest\"},\"cwd\":\"$PROJ\"}"
  RC=$(rewritten_cmd)
}
assert_mem() {  # LABEL  EXPECTED_MEM
  if grep -Eq "MemoryMax=$2( |\$)" <<< "$RC"; then echo "OK   $1"; PASS=$((PASS+1))
  else echo "FAIL $1 (expected MemoryMax=$2): $RC"; FAIL=$((FAIL+1)); fi
}

cfg_run '';                       assert_mem "[30] no project config → 12G default" "12G"
cfg_run '{"memory_max":"2G"}';    assert_mem "[31] config LOWERS the cap (2G)" "2G"
cfg_run '{"memory_max":"12G"}';   assert_mem "[32] config at the ceiling is honored" "12G"
cfg_run '{"memory_max":"64G"}';   assert_mem "[33] over-ceiling config is CLAMPED, not honored" "12G"
cfg_run '{"memory_max":"infinity"}'; assert_mem "[34] 'infinity' rejected → default" "12G"
cfg_run '{"memory_max":8}';       assert_mem "[35] non-string memory_max rejected → default" "12G"
cfg_run 'not json';               assert_mem "[36] unparseable config rejected → default" "12G"

# INJECTION BOUNDARY (the security assertion — the factory's tokens are flattened
# into a command STRING, so an unvalidated value is arbitrary command injection).
cfg_run '{"memory_max":"4G; touch '"$TMP"'/PWNED; echo"}'
if grep -Fq 'PWNED' <<< "$RC"; then
  echo "FAIL [37] injection-shaped memory_max reached the command: $RC"; FAIL=$((FAIL+1))
else echo "OK   [37] injection-shaped memory_max never reaches the command"; PASS=$((PASS+1)); fi
[ -e "$TMP/PWNED" ] && { echo "FAIL [37b] injection MARKER was created"; FAIL=$((FAIL+1)); } \
                    || { echo "OK   [37b] no injection marker created"; PASS=$((PASS+1)); }

# Trusted operator env outranks the untrusted config and is NOT ceiling-bound.
printf '%s' '{"memory_max":"2G"}' > "$PROJ/.claude/test-gate.json"
run_hook "{\"tool_input\":{\"command\":\"pytest\"},\"cwd\":\"$PROJ\"}" "DHX_PYTEST_CAP_MEM=16G"
RC=$(rewritten_cmd);              assert_mem "[38] trusted env outranks config, unbounded" "16G"

# --- DHX-7c: signed-64-bit overflow must not defeat the ceiling clamp ----------
# Regression lock for the 2026-08-11 find. Bash arithmetic is signed 64-bit and
# wraps SILENTLY, so the pre-fix `_mem_bytes` turned a repo-controlled value into a
# negative or zero byte count that passed `<= ceiling` and RAISED the cap:
#   "99999999999G" -> -3306282043331051520   "17179869184G" -> 0
# Both must now clamp to the 12G ceiling. [39a] is the exact reported exploit;
# [39b] is the zero-wrap variant (a different arithmetic path to the same bypass);
# [39c] is the plain over-ceiling case that needs NO overflow at all — the control
# proving the clamp itself works; [39d] pins that the suffixless path (which failed
# safe only by accident, via `[`'s "integer expression expected") is now handled
# deliberately rather than incidentally.
cfg_run '{"memory_max":"99999999999G"}'
assert_mem "[39a] signed-64 wrap NEGATIVE cannot raise the cap → clamped" "12G"
cfg_run '{"memory_max":"17179869184G"}'
assert_mem "[39b] signed-64 wrap to ZERO cannot raise the cap → clamped" "12G"
cfg_run '{"memory_max":"999G"}'
assert_mem "[39c] plain over-ceiling value → clamped (no overflow needed)" "12G"
cfg_run '{"memory_max":"99999999999999999999"}'
assert_mem "[39d] suffixless over-int64 literal → clamped, not honored" "12G"

# In-range values must be BYTE-IDENTICAL to pre-fix behavior. This is the
# acceptance criterion that matters: DHX-7b exists because a legitimate "8G" was
# ignored and OOM-killed three real pytest runs at 86%, surfacing as a bare
# "Terminated". A validator fix that rejects a good value repeats that incident
# with the sign flipped. "8G" was statforge's shipped value through 2026-08-14
# (now 12G); it stays a below-ceiling in-range check.
cfg_run '{"memory_max":"8G"}'
assert_mem "[39e] in-range 8G (statforge's pre-12G value) unchanged by the fix" "8G"
cfg_run '{"memory_max":"1K"}'
assert_mem "[39f] smallest suffixed value still honored" "1K"

# ----------------------------------------------------------------------------
# Rule visibility (2026-10-06, HP-061). CC re-checks its settings ask/deny rules on
# the REWRITTEN input, so the original must remain a TOP-LEVEL command: the rewrite
# is exactly `<helper> <tokens>; ` + the original, byte for byte. The pre-fix hook
# quoted the original inside `bash -c '…'` and fails all three cells below.
# ----------------------------------------------------------------------------
ORIG40='python3 -m pytest --version >/dev/null 2>&1; echo dhx-deny-token ran'
run_hook "$(jq -cn --arg c "$ORIG40" '{tool_input:{command:$c},cwd:"/tmp/repo-x"}')"
RC=$(rewritten_cmd)
PFX="${RC%"$ORIG40"}"
if [ -n "$RC" ] && [ "$PFX$ORIG40" = "$RC" ] && \
   grep -Eq '^/[A-Za-z0-9/._-]+/dhx-cgroup-selfscope\.sh MemoryMax=[0-9]+[KMGT]? Label=[A-Za-z0-9_-]+; $' <<< "$PFX"; then
  echo "OK   [40] original stays top-level: rewrite = helper prefix + original, byte-exact"; PASS=$((PASS+1))
else echo "FAIL [40] original is not a top-level tail of the rewrite: $RC"; FAIL=$((FAIL+1)); fi

# Trailing newline survives (jq appends .command; never round-tripped through $(…)).
run_hook "$(jq -cn --arg c $'pytest -q\n' '{tool_input:{command:$c}}')"
if [ "$(jq -r '.hookSpecificOutput.updatedInput.command | endswith("; pytest -q\n")' <<< "$HOOK_OUT" 2>/dev/null)" = "true" ]; then
  echo "OK   [41] original's trailing newline preserved byte-exact"; PASS=$((PASS+1))
else echo "FAIL [41] original not preserved byte-exact: $HOOK_OUT"; FAIL=$((FAIL+1)); fi

# The runtime ceiling now lands in the command string: digits only.
run_hook '{"tool_input":{"command":"pytest"}}' "DHX_PYTEST_CAP_RUNTIME=30; touch $TMP/PWNED42; echo"
RC=$(rewritten_cmd)
if [ -n "$RC" ] && ! grep -Fq 'PWNED42' <<< "$RC" && ! grep -Fq 'RuntimeMaxSec' <<< "$RC"; then
  echo "OK   [42] non-numeric DHX_PYTEST_CAP_RUNTIME dropped, never interpolated"; PASS=$((PASS+1))
else echo "FAIL [42] runtime value reached the command unvalidated: $RC"; FAIL=$((FAIL+1)); fi

# ----------------------------------------------------------------------------
# Latency (2026-10-09). Every Bash call reached the classifier, and it forked grep
# ~5x PER SEGMENT, so a 1,446-segment heredoc took 5.2 s on an idle host and blew
# the 5 s hook timeout (371 timeouts in 30 days, none on a pytest call). The gate
# is a COUNT of grep/sed execs through a PATH shim, which host load cannot move;
# wall time is a backstop at half the timeout. Negative-controlled 2026-10-09: the
# pre-fix hook fails [44], [45], [46] and [48]; [47] passes on both (it pins the
# verdict, not the speed).
# ----------------------------------------------------------------------------
# [44] INVARIANT behind the fast path: a command without the literal `pytest`
# exits before classification, which is only verdict-neutral while EVERY head
# shape is_pytest accepts carries that literal. A new shape without it (a
# `py.test` alias, say) must widen the hook's fast-path glob AND this cell.
SHAPES=$(awk '/^is_pytest\(\) \{/,/^\}/' "$HOOK" | awk '/grep -Eq/,/<<< "\$norm"/' \
           | sed -nE "s/^[[:space:]]*-e '([^']*)'.*/\1/p")
N_SHAPES=$(grep -c . <<< "$SHAPES")
if [ "$N_SHAPES" -ge 4 ] && ! grep -vqF 'pytest' <<< "$SHAPES" && \
   grep -Fq 'case "$cmd" in *pytest*) ;; *) emit_noop ;; esac' "$HOOK"; then
  echo "OK   [44] fast path present and all $N_SHAPES head shapes carry the literal 'pytest'"; PASS=$((PASS+1))
else echo "FAIL [44] fast-path invariant broken (shapes found: $N_SHAPES; a shape without 'pytest', or no fast path)"; FAIL=$((FAIL+1)); fi

COUNT_BIN="$TMP/count-bin"; COUNT_LOG="$TMP/count.log"
mkdir -p "$COUNT_BIN" || { echo "FAIL fixture setup: mkdir $COUNT_BIN"; exit 1; }
for tool in grep sed; do
  real=$(type -P "$tool") || real=""
  [ -n "$real" ] || { echo "FAIL fixture setup: no $tool binary on PATH"; exit 1; }
  printf '#!/bin/sh\necho %s >> "$DHX_PROBE_COUNT_LOG"\nexec %s "$@"\n' "$tool" "$real" > "$COUNT_BIN/$tool"
  chmod +x "$COUNT_BIN/$tool"
done
# 500 lines x 4 segments: the `mkdir`/`cd`/`printf | tee` chain shape the timed-out
# calls had. No `pytest` anywhere in it.
BIG=""
for ((i = 1; i <= 500; i++)); do
  BIG+="mkdir -p out/d$i && cd out/d$i; printf '%s\\n' \"row $i\" | tee -a log.txt >/dev/null"$'\n'
done
# run_counted LABEL CMD — fires the hook through the count shim; sets N_EXEC, ELAPSED.
MAX_ELAPSED=0; ELAPSED_LOG=""
run_counted() {
  : > "$COUNT_LOG"
  local t0=$EPOCHREALTIME
  run_hook "$(jq -cn --arg c "$2" '{tool_input:{command:$c},cwd:"/tmp/repo-x"}')" \
    "PATH=$COUNT_BIN:$AVAIL_BIN:$PATH" "DHX_PROBE_COUNT_LOG=$COUNT_LOG"
  local t1=$EPOCHREALTIME
  ELAPSED=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.3f", b - a }')
  N_EXEC=$(grep -c . "$COUNT_LOG")
  ELAPSED_LOG="$ELAPSED_LOG $1=${ELAPSED}s"
  awk -v e="$ELAPSED" -v m="$MAX_ELAPSED" 'BEGIN { exit !(e > m) }' && MAX_ELAPSED=$ELAPSED
}
# [45] no `pytest` substring → {} with ZERO classifier execs.
run_counted 45 "$BIG"
if [ "$HOOK_OUT" = "{}" ] && [ "$N_EXEC" -eq 0 ]; then
  echo "OK   [45] 2,000-segment non-pytest command → {} with 0 grep/sed execs"; PASS=$((PASS+1))
else echo "FAIL [45] expected {} and 0 grep/sed execs, got $N_EXEC execs: $HOOK_OUT"; FAIL=$((FAIL+1)); fi
# [46] the same command mentioning pytest as an ARGUMENT forces the classifier: it
# must stay {} at a constant exec count (2 sed + 1 grep). The >=1 floor is [45]'s
# liveness guard — it proves the shim is on PATH and counting.
run_counted 46 "$BIG"$'echo run pytest later\n'
if [ "$HOOK_OUT" = "{}" ] && [ "$N_EXEC" -ge 1 ] && [ "$N_EXEC" -le 4 ]; then
  echo "OK   [46] 2,000-segment command mentioning pytest → {} with $N_EXEC grep/sed execs (1-4)"; PASS=$((PASS+1))
else echo "FAIL [46] expected {} and 1-4 grep/sed execs, got $N_EXEC execs: $HOOK_OUT"; FAIL=$((FAIL+1)); fi
# [47] a real invocation as the LAST of 2,001 segments, behind an env-assignment,
# is still found by the one-pass classifier and rewritten.
ORIG47="$BIG"'PYTHONPATH=. python3 -m pytest -q tests/'
run_counted 47 "$ORIG47"
assert_rewritten "[47] pytest as segment 2,001 behind an env-assignment → rewritten" "$ORIG47"
# [48] wall-time backstop, well under the 5 s hook timeout.
_B2_5=$(probe_scaled_dec 2.5)
if awk -v m="$MAX_ELAPSED" -v b="$_B2_5" 'BEGIN { exit !(m < b) }'; then
  echo "OK   [48] large-command calls finished under ${_B2_5} s (${ELAPSED_LOG# })"; PASS=$((PASS+1))
else echo "FAIL [48] a large-command call took ${MAX_ELAPSED}s, budget ${_B2_5} s (${ELAPSED_LOG# })"; FAIL=$((FAIL+1)); fi

# ----------------------------------------------------------------------------
echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
