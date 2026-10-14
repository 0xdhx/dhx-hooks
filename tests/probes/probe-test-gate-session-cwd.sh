#!/usr/bin/env bash
# probe-test-gate-session-cwd.sh
#
# Regression probe for dhx/dhx-test-gate.sh's verification target (write-located,
# 2026-10-03) and dhx/dhx-source-write-flag.sh's path-appending flag. Backs the
# docs/decisions.md 2026-10-03 write-located-target row.
#
# INVARIANT: the gate verifies the checkout this turn's source writes landed in,
# not the launch dir. CLAUDE_PROJECT_DIR is fixed at launch; EnterWorktree moves
# a session into a linked worktree mid-session, and the old gate then ran the
# PRIMARY's stale --last-failed cache (barca 2026-10-03). Scope: checkouts that
# share the launch dir's git common dir; a non-git launch dir is unchanged. A
# launch-relative subproject with no counterpart in the target — missing, or a
# symlink out of it — is UNRESOLVED: advisory, allow stop, never a fallback to
# the target's root or to the launch checkout.
#
# Covers:
#   [1]  launch=primary, write in worktree, cwd=worktree → worktree
#   [2]  launch=primary, write in primary, cwd=worktree → primary (write beats cwd)
#   [3]  writes in both, cwd=primary → primary; advisory names the worktree
#   [3b] writes in both, no cwd → last-written (worktree); advisory names primary
#   [4]  empty flag (legacy producer), cwd=worktree → worktree
#   [5]  empty flag, no cwd → launch dir
#   [6]  launch=primary/svc, write in worktree/svc → worktree/svc (offset carries)
#   [7]  launch=primary/svc, worktree lacks svc → advisory, runner NOT invoked
#   [8]  launch=primary/svc, worktree/svc is a symlink into primary → advisory, NOT invoked
#   [9]  writes only in an unrelated repo → runner NOT invoked, log says outside
#   [10] launch dir outside git → launch dir, flag paths ignored
#   [11] end-to-end barca shape: worktree red, primary green → JSON block
#   [12] the producer appends each source path, NUL-prefixed; a non-source write appends nothing
#   [13] producer → gate: a path with an interior newline is ONE record (worktree only)
#   [14] a flag a pre-upgrade producer began (newline head) + NUL records → both read
#
# Run: bash tests/probes/probe-test-gate-session-cwd.sh
#      DHX_TEST_GATE_HOOK_UNDER_TEST=<gate> DHX_SOURCE_WRITE_FLAG_UNDER_TEST=<producer> \
#        bash tests/probes/probe-test-gate-session-cwd.sh
#
# SAFE_FOR_LIVE: yes  (mktemp + HOME / TMPDIR / CLAUDE_PROJECT_DIR / PATH overrides;
#                      per-fixture `git init` + `git worktree add` confine git state
#                      to the sandbox; the interpreter is a stub that records its
#                      cwd — no real pytest; no live writes.)
# RUNTIME: ~3s

set -u

HOOK="${DHX_TEST_GATE_HOOK_UNDER_TEST:-/home/dhx/repos/hooks/dhx/dhx-test-gate.sh}"
PRODUCER="${DHX_SOURCE_WRITE_FLAG_UNDER_TEST:-/home/dhx/repos/hooks/dhx/dhx-source-write-flag.sh}"
TMP=$(mktemp -d /tmp/probe-test-gate-sesscwd.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
HOOK_STDOUT=""
HOOK_EXIT=0
RECORD="$TMP/runner-cwd.log"
BAREBIN="$TMP/barebin"

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------

# The interpreter stub records the cwd the gate ran it from. It FAILS when a
# `.red` marker sits in that cwd — so [11] can make one checkout red.
mkdir -p "$BAREBIN" || { echo "FAIL fixture setup: cannot create $BAREBIN"; exit 1; }
cat > "$BAREBIN/python" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--version"*) echo "pytest 0.0.0 (probe stub)"; exit 0 ;; esac
[ "\${1-}" = "-c" ] && exit 0
pwd -P >> "$RECORD"
# The run record the gate's observer plugin writes under real pytest (2026-10-14).
if [ -e .red ]; then
  [ -n "\${DHX_TEST_GATE_OBS:-}" ] && printf 'start\\nran\\nfail tests/test_wt.py::test_new\\nend 1\\n' >> "\$DHX_TEST_GATE_OBS"
  echo "FAILED tests/test_wt.py::test_new - AssertionError"; exit 1
fi
[ -n "\${DHX_TEST_GATE_OBS:-}" ] && printf 'start\\ncollected 1\\nran\\nend 0\\n' >> "\$DHX_TEST_GATE_OBS"
echo "1 passed"
exit 0
EOF
chmod +x "$BAREBIN/python"

git_q() { git -c user.email=probe@example -c user.name=probe -c commit.gpgsign=false "$@"; }

# new_pair NAME [with-svc] — primary + linked worktree, a committed pytest
# config (and svc/ subproject when asked). Sets P and W.
new_pair() {
  local name="$1" svc="${2-}"
  P="$TMP/$name/primary"; W="$TMP/$name/wt"
  mkdir -p "$P" || { echo "FAIL fixture setup: cannot create $P"; exit 1; }
  (
    cd "$P" || exit 1
    git_q init -q
    printf '[tool.pytest.ini_options]\n' > pyproject.toml
    if [ -n "$svc" ]; then
      mkdir -p svc && printf '[tool.pytest.ini_options]\n' > svc/pyproject.toml
    fi
    git_q add -A && git_q commit -qm baseline
    git_q worktree add -q "$W" 2>/dev/null
  ) || { echo "FAIL fixture setup: $name did not build as primary + worktree"; exit 1; }
  [ -f "$W/pyproject.toml" ] || { echo "FAIL fixture setup: worktree $W missing"; exit 1; }
  mkdir -p "$P/.claude/hooks/logs"
  [ -n "$svc" ] && mkdir -p "$P/svc/.claude/hooks/logs"
  return 0
}

# fire LAUNCH SID CWD [flag-line ...] — CWD "" omits .cwd from stdin. No flag
# lines → an EMPTY flag (the pre-2026-10-03 producer's touch). Flag lines are
# written NEWLINE-delimited, the pre-2026-10-07 producer's format, so [1]-[11]
# keep pinning that a legacy flag still reads; [12]-[14] cover the NUL format.
fire() {
  local launch="$1" sid="$2" cwd="$3"; shift 3
  local flag="$TMP/claude-source-dirty-$sid.flag"
  : > "$flag"
  local l; for l in "$@"; do printf '%s\n' "$l" >> "$flag"; done
  gate "$launch" "$sid" "$cwd"
}

# gate LAUNCH SID CWD — run the gate on whatever flag the session already has.
gate() {
  local launch="$1" sid="$2" cwd="$3"
  : > "$RECORD"
  rm -f "$TMP"/claude-stop-*.count
  local stdin
  if [ -n "$cwd" ]; then
    stdin=$(jq -nc --arg s "$sid" --arg c "$cwd" '{session_id:$s, stop_hook_active:false, cwd:$c}')
  else
    stdin=$(jq -nc --arg s "$sid" '{session_id:$s, stop_hook_active:false}')
  fi
  HOOK_EXIT=0
  HOOK_STDOUT=$(env -u PYTHONPATH "HOME=$TMP" "TMPDIR=$TMP" "CLAUDE_PROJECT_DIR=$launch" \
    "PATH=$BAREBIN:$PATH" bash "$HOOK" <<< "$stdin" 2>/dev/null) || HOOK_EXIT=$?
}

ran_in() { tail -n 1 "$RECORD" 2>/dev/null; }
runs()   { grep -c . "$RECORD" 2>/dev/null || true; }

assert_eq() {
  local got="$1" want="$2" label="$3"
  if [ "$got" = "$want" ]; then echo "OK   $label"; PASS=$((PASS+1))
  else echo "FAIL $label (want '$want', got '$got'; exit $HOOK_EXIT; stdout: $(head -c 160 <<<"$HOOK_STDOUT"))"; FAIL=$((FAIL+1)); fi
}

assert_msg_has() {   # NEEDLE LABEL — stdout carries a systemMessage containing NEEDLE
  if jq -e --arg n "$1" '.systemMessage | contains($n)' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
    echo "OK   $2"; PASS=$((PASS+1))
  else echo "FAIL $2 (stdout: $(head -c 200 <<<"$HOOK_STDOUT"))"; FAIL=$((FAIL+1)); fi
}

assert_log() {       # LOGDIR-OWNER PATTERN LABEL
  if grep -qF -- "$2" "$1/.claude/hooks/logs/test-gate.log" 2>/dev/null; then echo "OK   $3"; PASS=$((PASS+1))
  else echo "FAIL $3 (pattern '$2' not in $1/.claude/hooks/logs/test-gate.log)"; FAIL=$((FAIL+1)); fi
}

# ----------------------------------------------------------------------------
# [1]-[5] target selection
# ----------------------------------------------------------------------------
new_pair s1
fire "$P" s1 "$W" "$W/src/a.py"
assert_eq "$(ran_in)" "$W" "[1] write in worktree, cwd=worktree → runner in worktree"
assert_log "$P" "outcome=retarget" "[1] log names the retarget (log stays at launch dir)"

fire "$P" s2 "$W" "$P/src/a.py"
assert_eq "$(ran_in)" "$P" "[2] write in primary, cwd=worktree → primary (write beats cwd)"

fire "$P" s3 "$P" "$P/x.py" "$W/y.py"
assert_eq "$(ran_in)" "$P" "[3] writes in both, cwd=primary → primary"
assert_msg_has "$W" "[3] advisory names the unverified worktree"

fire "$P" s3b "" "$P/x.py" "$W/y.py"
assert_eq "$(ran_in)" "$W" "[3b] writes in both, no cwd → last-written checkout"
assert_msg_has "$P" "[3b] advisory names the unverified primary"

fire "$P" s4 "$W"
assert_eq "$(ran_in)" "$W" "[4] empty flag (legacy producer), cwd=worktree → worktree"

fire "$P" s5 ""
assert_eq "$(ran_in)" "$P" "[5] empty flag, no cwd → launch dir"

# ----------------------------------------------------------------------------
# [6]-[8] launch-relative subproject
# ----------------------------------------------------------------------------
new_pair s6 with-svc
fire "$P/svc" s6 "$W/svc" "$W/svc/a.py"
assert_eq "$(ran_in)" "$W/svc" "[6] launch=primary/svc → worktree/svc (offset carries)"

new_pair s7
mkdir -p "$P/svc/.claude/hooks/logs" && printf '[tool.pytest.ini_options]\n' > "$P/svc/pyproject.toml"
fire "$P/svc" s7 "$W" "$W/a.py"
assert_eq "$(runs)" "0" "[7] worktree lacks svc → runner NOT invoked"
assert_eq "$HOOK_EXIT" "0" "[7] unresolved target allows stop"
assert_msg_has "Skipping test-gate" "[7] advisory says the gate was skipped"

new_pair s8 with-svc
rm -rf "$W/svc" && ln -s "$P/svc" "$W/svc"
fire "$P/svc" s8 "$W" "$W/a.py"
assert_eq "$(runs)" "0" "[8] worktree/svc symlinked into primary → runner NOT invoked"
assert_msg_has "Skipping test-gate" "[8] symlink escape is unresolved, not followed"

# ----------------------------------------------------------------------------
# [9]-[10] scope boundary
# ----------------------------------------------------------------------------
new_pair s9
U="$TMP/s9/unrelated"; mkdir -p "$U" && git -C "$U" init -q
fire "$P" s9 "$P" "$U/z.py"
assert_eq "$(runs)" "0" "[9] writes only in an unrelated repo → runner NOT invoked"
assert_log "$P" "outside" "[9] log says the writes are outside this repo"

new_pair s10
N="$TMP/s10/nongit"; mkdir -p "$N" && printf '[tool.pytest.ini_options]\n' > "$N/pyproject.toml"
fire "$N" s10 "$W" "$W/a.py"
assert_eq "$(ran_in)" "$N" "[10] non-git launch dir → launch dir unchanged"

# ----------------------------------------------------------------------------
# [11] end-to-end: the worktree is red, the primary green
# ----------------------------------------------------------------------------
new_pair s11
touch "$W/.red"
fire "$P" s11 "$W" "$W/src/new.py"
assert_eq "$(ran_in)" "$W" "[11] runner ran in the red worktree"
if jq -e '.decision == "block" and (.reason | contains("test_wt.py::test_new"))' <<< "$HOOK_STDOUT" >/dev/null 2>&1; then
  echo "OK   [11] the worktree's failure blocks (JSON decision:block)"; PASS=$((PASS+1))
else echo "FAIL [11] no JSON block for the worktree failure (exit $HOOK_EXIT; stdout: $(head -c 200 <<<"$HOOK_STDOUT"))"; FAIL=$((FAIL+1)); fi

# ----------------------------------------------------------------------------
# [12] producer appends the written path
# ----------------------------------------------------------------------------
_prod() {
  jq -nc --arg p "$1" '{session_id:"s12", tool_input:{file_path:$p}}' \
    | env "HOME=$TMP" "TMPDIR=$TMP" bash "$PRODUCER" >/dev/null 2>&1
}
rm -f "$TMP/claude-source-dirty-s12.flag"
_prod "$TMP/a/one.py"; _prod "$TMP/b/two.ts"; _prod "$TMP/c/notes.md"
assert_eq "$(tr '\0\n' '|~' < "$TMP/claude-source-dirty-s12.flag" 2>/dev/null)" \
  "|$TMP/a/one.py|$TMP/b/two.ts" "[12] producer appends source paths NUL-prefixed, in order; .md appends nothing"

# ----------------------------------------------------------------------------
# [13]-[14] record framing (2026-10-07): a path may hold a newline, never a NUL
# ----------------------------------------------------------------------------
# [13] red on cf1e976f: the newline-delimited flag split `$W/d<LF>sub/a.py` into
# `$W/d` (the worktree) and `sub/a.py` (cwd-relative → the primary), and the
# cwd rule then verified the PRIMARY, naming the worktree as unverified.
new_pair s13
rm -f "$TMP/claude-source-dirty-s13.flag"
jq -nc --arg p "$W/d"$'\n'"sub/a.py" '{session_id:"s13", tool_input:{file_path:$p}}' \
  | env "HOME=$TMP" "TMPDIR=$TMP" bash "$PRODUCER" >/dev/null 2>&1
gate "$P" s13 "$P"
assert_eq "$(ran_in)" "$W" "[13] producer → gate: an interior-newline path is one record → worktree only"
assert_eq "$(jq -r '.systemMessage // ""' <<< "$HOOK_STDOUT" 2>/dev/null)" "" "[13] no advisory naming a phantom checkout"
# [14] upgrade compatibility: a session flag begun newline-delimited (a live
# session's pre-upgrade producer), then continued NUL-prefixed. Red on cf1e976f:
# the pre-fix consumer drops the NUL record (measured), which is also why the
# consumer must be installed before the producer.
new_pair s14
printf '%s\n' "$P/x.py" > "$TMP/claude-source-dirty-s14.flag"
printf '\0%s' "$W/y.py" >> "$TMP/claude-source-dirty-s14.flag"
gate "$P" s14 ""
assert_eq "$(ran_in)" "$W" "[14] legacy head + NUL record, no cwd → last-written (worktree)"
assert_msg_has "$P" "[14] advisory names the legacy-head primary"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
