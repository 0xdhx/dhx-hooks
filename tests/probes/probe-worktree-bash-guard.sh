#!/usr/bin/env bash
# probe-worktree-bash-guard.sh
#
# Regression probe for dhx/dhx-worktree-bash-guard.sh (PreToolUse:Bash).
#
# Invariant: blocks Bash tool calls that include a write-verb targeting a
# main-repo absolute path when cwd is inside a CC-managed worktree.
# Silent (allow) on: reads, write-verbs scoped to worktree, cwd outside any
# worktree, missing inputs.
#
# Backs: docs/decisions.md 2026-04-19 worktree-bash-guard row (co-row with
# dhx-stale-worktree-sweep).
#
# Companion: probe-worktree-write-guard.sh (Edit|Write|MultiEdit matcher).
#
# Run: bash tests/probes/probe-worktree-bash-guard.sh

# SAFE_FOR_LIVE: yes   (hook subshell test with synthetic stdin; no real writes (write-attempt strings are blocked by hook before execution))
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$REPO/dhx/dhx-worktree-bash-guard.sh"

if [[ ! -x "$HOOK" ]]; then
  echo "FAIL hook not found or not executable: $HOOK"
  exit 1
fi

PASSED=0
FAILED=0

WT_CWD="/home/dhx/repos/forgefinder/.claude/worktrees/agent-test/"
WT_PATH="/home/dhx/repos/forgefinder/.claude/worktrees/agent-test/scripts/hub.js"
MAIN_PATH="/home/dhx/repos/forgefinder/scripts/hub.js"
MAIN_CWD="/home/dhx/repos/forgefinder"

# Run hook and capture rc + stdout
_run() {
  local cwd="$1" cmd="$2"
  local input
  input=$(jq -cn --arg c "$cwd" --arg x "$cmd" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | bash "$HOOK" 2>&1)
  RC=$?
}

_assert_block() {
  local name="$1"
  # D-03 contract: a block now emits structured permissionDecision:"deny" on stdout
  # with exit 0 (was: bare "BLOCKED" text + exit 2). The fail-closed fallback is
  # exit 2, exercised separately by the D-09 emit-failure test, not here.
  if [[ "$RC" == "0" ]] && [[ "$OUT" == *'"permissionDecision":"deny"'* ]]; then
    echo "OK   $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $name — expected exit 0 + permissionDecision:deny, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

_assert_allow() {
  local name="$1"
  if [[ "$RC" == "0" ]] && [[ -z "$OUT" ]]; then
    echo "OK   $name"; PASSED=$((PASSED + 1))
  else
    echo "FAIL $name — expected exit 0 + silent, got rc=$RC"
    echo "     output: $OUT"
    FAILED=$((FAILED + 1))
  fi
}

# ── Leak vectors: MUST BLOCK ────────────────────────────────────────────────
_run "$WT_CWD" "sed -i s/foo/bar/ $MAIN_PATH"
_assert_block "1: sed -i on main path from worktree cwd"

_run "$WT_CWD" "echo hi | tee $MAIN_PATH"
_assert_block "2: tee to main path"

_run "$WT_CWD" "echo hi | tee -a $MAIN_PATH"
_assert_block "3: tee -a to main path"

_run "$WT_CWD" "echo test >> $MAIN_PATH"
_assert_block "4: >> redirect to main path"

_run "$WT_CWD" "printf 'x\\n' > $MAIN_PATH"
_assert_block "5: printf > to main path"

_run "$WT_CWD" "python3 -c \"open('$MAIN_PATH','w').write('y')\""
_assert_block "6: python3 -c writing main path"

_run "$WT_CWD" "python -c \"open('$MAIN_PATH','w').write('y')\""
_assert_block "7: python -c (no 3) writing main path"

_run "$WT_CWD" "dd if=/dev/zero of=$MAIN_PATH bs=1 count=1"
_assert_block "8: dd of= to main path"

_run "$WT_CWD" "install -m 644 /tmp/x $MAIN_PATH"
_assert_block "9: install to main path"

_run "$WT_CWD" "cat <<EOF > $MAIN_PATH
content
EOF"
_assert_block "10: heredoc > main path"

# ── Safe operations: MUST ALLOW (silent) ────────────────────────────────────
_run "$WT_CWD" "sed -i s/foo/bar/ $WT_PATH"
_assert_allow "11: sed -i on worktree path (scoped correctly)"

_run "$WT_CWD" "echo hi > $WT_PATH"
_assert_allow "12: > redirect to worktree path"

_run "$WT_CWD" "cat $MAIN_PATH"
_assert_allow "13: cat (read) main path"

_run "$WT_CWD" "git -C $MAIN_CWD log"
_assert_allow "14: git log referencing main path (no write verb)"

_run "$WT_CWD" "grep -r foo $MAIN_CWD"
_assert_allow "15: grep (read) main repo"

_run "$WT_CWD" "ls $MAIN_CWD/scripts/"
_assert_allow "16: ls main repo (read)"

# cwd outside any worktree → silent
_run "$MAIN_CWD" "sed -i s/foo/bar/ $MAIN_PATH"
_assert_allow "17: sed -i on main path with cwd in main (no worktree context)"

_run "/tmp" "sed -i s/foo/bar/ /tmp/x"
_assert_allow "18: cwd entirely unrelated to worktrees"

# Worktree cwd, write-verb, but no main path reference → silent
_run "$WT_CWD" "sed -i s/foo/bar/ /tmp/unrelated.txt"
_assert_allow "19: sed -i on unrelated /tmp path (no main-repo hit)"

# ── Malformed input: silent (never crash) ────────────────────────────────
OUT=$(echo "not json" | bash "$HOOK" 2>&1); RC=$?
_assert_allow "20: malformed JSON — silent 0"

OUT=$(echo '{}' | bash "$HOOK" 2>&1); RC=$?
_assert_allow "21: empty object — silent 0"

OUT=$(echo '{"cwd":""}' | bash "$HOOK" 2>&1); RC=$?
_assert_allow "22: empty cwd — silent 0"

OUT=$(echo "{\"cwd\":\"$WT_CWD\",\"tool_input\":{}}" | bash "$HOOK" 2>&1); RC=$?
_assert_allow "23: worktree cwd + missing command — silent 0"

# ── Edge cases ───────────────────────────────────────────────────────────
# Command substring includes sed without -i → no write verb, allow
_run "$WT_CWD" "sed s/foo/bar/ $MAIN_PATH | cat"
_assert_allow "24: sed without -i is read-only → allow"

# Legitimate redirect to /dev/null should not panic the hook
_run "$WT_CWD" "git -C $MAIN_CWD log > /dev/null"
_assert_allow "25: redirect to /dev/null → allow"

# ── Stdin-parse shape arms (2026-08-03) ──────────────────────────────────
# The write-verb detector was correct; the INPUT PATH was starving it. The old
# `jq … | @tsv` + `read` parse escaped a real newline/tab into `\`+`n` / `\`+`t`, so the
# character preceding a line-start write verb was the ALNUM letter `n`/`t` and the
# `(^|[^[:alnum:]_])` anchors could never fire — `tee`, `sed -i` and `python3 -c` at the
# start of a continuation line ALL escaped this guard silently. Same defect and same commit
# as dhx-plugin/…/pre-tool-use-gh-issue-write.sh (probe arms [74]-[80] there).
# Assert the SHAPE, not the verb: one shape across three verbs beats one multi-line arm per
# verb. BITE-TESTED — 26/27/28 each measured SILENT against the pre-fix @tsv parse.
#
# PAYLOAD NOTE — the leading fixture line is `export D=/tmp`, not the errexit-DISABLE directive.
# verify-hook-patterns.sh's probe set-flag discipline lint greps ADDED LINES for that directive and
# cannot tell a shell directive from a quoted fixture payload (it would flag this comment for
# naming it, hence the description rather than the token). Its only exemption is a line-anchored
# errexit ENABLE, which a probe must not carry — errexit would abort the suite on the first failing
# assertion. Only the SHAPE is under test: a line, then the verb at line-start. Do NOT reintroduce
# the disable directive as fixture data, and do NOT add an errexit enable to silence the lint.
# Same note in probe-gh-issue-write.sh.
NL=$'\n'; TAB=$'\t'
_run "$WT_CWD" "export D=/tmp${NL}tee $MAIN_PATH"
_assert_block "26: BITE — tee at START of line 2 → block"

_run "$WT_CWD" "cd /tmp${NL}${TAB}sed -i s/foo/bar/ $MAIN_PATH"
_assert_block "27: BITE — sed -i on line 2, TAB-indented → block"

_run "$WT_CWD" "export D=/tmp${NL}python3 -c \"open('$MAIN_PATH','w').write('y')\""
_assert_block "28: BITE — python3 -c at START of line 2 → block"

# NON-VACUITY / CHARACTERIZATION, not a bite test: already blocked pre-fix. Pins the real
# predicate — the ESCAPED WHITESPACE CHARACTER before the verb, not "multi-line". A
# space-indented line-2 call always matched, because @tsv leaves a real space alone.
_run "$WT_CWD" "export D=/tmp${NL}  tee $MAIN_PATH"
_assert_block "29: CHAR (pre-existing) — tee line 2, SPACE-indented → block"

# The fix must not over-fire: a worktree-local write stays allowed on a multi-line command.
_run "$WT_CWD" "export D=/tmp${NL}tee $WT_PATH"
_assert_allow "30: worktree-local tee at START of line 2 → allow (scoping survives)"

# ── Resolved write targets (2026-10-13) ─────────────────────────────────
# .planning/backlog/2026-09-25-worktree-bash-guard-symlink-path-bypass.md and the
# docs/decisions.md section "The worktree Bash guard judges resolved write targets (2026-10-13)".
# The guard used to decide on the literal string "<main>/" alone, so a write spelled through a
# symlink, `~`, `..` or a `cd` landed in the main checkout unseen. These cells run against a REAL
# fixture (links must exist to resolve). Cells marked RED-2026-10-13 allowed on the guard before
# this change. HOME is pointed at the fixture so `~/` spellings resolve into it.
FX=$(mktemp -d)
[[ -n "$FX" && -d "$FX" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "${FX:?}"' EXIT
FX=$(realpath "$FX")
[[ -n "$FX" && -d "$FX" ]] || { echo "FAIL fixture setup: realpath of the fixture"; exit 1; }
FMAIN="$FX/repo"
FWT="$FMAIN/.claude/worktrees/w1"
mkdir -p "$FWT/a/b/c" "$FWT/sub" "$FMAIN/.claude/worktrees/w2" "$FMAIN/sub"
echo m > "$FMAIN/main.txt"
ln -s "$FMAIN" "$FWT/link"                    # a link inside the worktree onto the main checkout
ln -s "$FMAIN/main.txt" "$FWT/flink"          # a final-component link onto a main file
ln -s ../w1/sub "$FWT/inlink"                 # a link that stays inside the worktree
ln "$FMAIN/main.txt" "$FWT/hl"                # a hard link to a main file
ln -s "$FMAIN" "$FMAIN/.claude/worktrees/w3"  # a worktree root that IS a link onto main
ln -s "$FMAIN/sub" "$FWT/deep"                # a link onto a directory INSIDE main

_runf() {   # cwd, command — HOME is the fixture
  local input
  input=$(jq -cn --arg c "$1" --arg x "$2" '{cwd:$c,tool_input:{command:$x}}')
  OUT=$(echo "$input" | HOME="$FX" bash "$HOOK" 2>&1)
  RC=$?
}

# AC-1: the brief's two spellings through `link -> <main root>`.
_runf "$FWT" "echo x > $FWT/link/main.txt"
_assert_block "31: RED-2026-10-13 — redirect via link, absolute → block"
_runf "$FWT" "echo x > link/main.txt"
_assert_block "32: RED-2026-10-13 — redirect via link, relative → block"
_runf "$FWT" "echo x | tee -a link/main.txt"
_assert_block "33: RED-2026-10-13 — tee via link → block"
_runf "$FWT" "sed -i s/m/n/ link/main.txt"
_assert_block "34: RED-2026-10-13 — sed -i via link → block"
_runf "$FWT" "dd if=/dev/null of=link/main.txt count=0"
_assert_block "35: RED-2026-10-13 — dd of= via link → block"
_runf "$FWT" "install -m 644 /etc/hostname link/new.txt"
_assert_block "36: RED-2026-10-13 — install via link → block"
_runf "$FWT" "echo x > flink"
_assert_block "37: RED-2026-10-13 — redirect onto a final-component link → block"
_runf "$FWT" "echo x > ../../../main.txt"
_assert_block "38: RED-2026-10-13 — relative .. spelling → block"
_runf "$FWT" "echo x > $FWT/../../../main.txt"
_assert_block "39: RED-2026-10-13 — absolute .. spelling (continues into .claude/worktrees/) → block"
_runf "$FWT" "echo x > ~/repo/main.txt"
_assert_block "40: RED-2026-10-13 — ~ spelling → block"
_runf "$FWT" "echo x>$FMAIN/main.txt"
_assert_block "41: RED-2026-10-13 — no-space redirect, literal main path → block"
_runf "$FWT" "echo x>link/main.txt"
_assert_block "42: RED-2026-10-13 — no-space redirect via link → block"
_runf "$FWT" "{ echo x; } > link/main.txt"
_assert_block "43: RED-2026-10-13 — group redirect via link → block"
_runf "$FWT" "exec > link/main.txt"
_assert_block "44: RED-2026-10-13 — exec redirect via link → block"
_runf "$FWT" "bash -c 'echo x > link/main.txt'"
_assert_block "45: RED-2026-10-13 — redirect inside bash -c → block"
_runf "$FWT" "env -C link tee x </dev/null"
_assert_block "46: RED-2026-10-13 — tee run by env -C link → block"

# cd: every directory the shell may be in counts (operator ruling F2, 2026-10-13).
_runf "$FWT" "cd link && echo x > main.txt"
_assert_block "47: RED-2026-10-13 — cd through link, then relative write → block"
_runf "$FWT" "cd link && echo x > ../repo/main.txt"
_assert_block "47b: RED-2026-10-13 — cd through a link, then .. → block"
_runf "$FWT" "echo x > deep/../main.txt"
_assert_block "47c: RED-2026-10-13 — .. after a link is physical (the kernel's walk), not lexical → block"
_runf "$FWT" "cd $FMAIN && echo x > main.txt"
_assert_block "48: RED-2026-10-13 — cd into the main checkout, then relative write → block"
_runf "$FWT" "cd /nonexistent-dhx-probe; echo x > ../../../main.txt"
_assert_block "49: RED-2026-10-13 — failed cd, relative write runs from the old cwd → block"
# Accepted price of F2: the pre-cd directory stays a candidate even after `&&` (4 such calls in
# 13,962 recorded worktree writes). Pinned so a change to it is a decision, not a drift.
_runf "$FWT" "cd a/b/c && echo x > ../../../x"
_assert_block "50: PRICE — cd a/b/c && write ../../../x also judged from the old cwd → block"

# A directory an isolated reading reaches joins the shell that runs it (the extractor's DIRECTORY
# JOINS, put back into the analyser's own sequence of commands and redirects — 2026-11-10,
# .planning/backlog/2026-11-05-worktree-write-guard-rebuilds-the-command-list-and-drops-directory-joins.md).
# Cells marked RED-2026-11-10 allowed before it.
_runf "$FWT" "X='a; cd $FMAIN'; cd $FWT; eval \"echo \$X\"; echo hi > f"
_assert_block "171: RED-2026-11-10 — a cd pasted into an eval body moves the next redirect into main → block"
if [[ "$OUT" == *"resolves to $FMAIN/f"* ]]; then echo "OK   171b: the deny names the main-checkout landing"; PASSED=$((PASSED + 1))
else echo "FAIL 171b: the deny names the main-checkout landing — got: $OUT"; FAILED=$((FAILED + 1)); fi
# The analyser itself reports both landings: the lane's (the eval's cd may fail) and main's.
_TARGETS="${DHX_WORKTREE_TARGETS_CLI:-$REPO/dhx/lib/worktree-write-targets.js}"
_lands=$(HOME="$FX" node "$_TARGETS" --cwd "$FWT" --home "$FX" <<< "X='a; cd $FMAIN'; cd $FWT; eval \"echo \$X\"; echo hi > f" | tr '\0' '\n' | awk 'NR % 5 == 1')
if grep -qxF "$FMAIN/f" <<< "$_lands" && grep -qxF "$FWT/f" <<< "$_lands"; then
  echo "OK   172: RED-2026-11-10 — the analyser reports the write under main as well as the lane"; PASSED=$((PASSED + 1))
else echo "FAIL 172: RED-2026-11-10 — the analyser reports the write under main as well as the lane — got: $_lands"; FAILED=$((FAILED + 1)); fi
_lands=$(HOME="$FX" node "$_TARGETS" --cwd "$FWT" --home "$FX" <<< "X='a'; cd $FWT; eval \"echo \$X\"; echo hi > f" | tr '\0' '\n' | awk 'NR % 5 == 1')
if [[ "$_lands" == "$FWT/f" ]]; then
  echo "OK   173: control — without the pasted cd the analyser reports the lane only"; PASSED=$((PASSED + 1))
else echo "FAIL 173: control — without the pasted cd the analyser reports the lane only — got: $_lands"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "X='a'; cd $FWT; eval \"echo \$X\"; echo hi > f"
_assert_allow "174: control — the same eval with no pasted cd → allow"
_runf "$FWT" "source /dev/stdin <<< 'cd $FMAIN'; echo hi > f"
_assert_block "175: RED-2026-11-10 — a cd in a sourced stdin script moves the next redirect into main → block"
_runf "$FWT" "X='a; cd $FMAIN'; eval \"echo \$X\"; cd /nonexistent-dhx-probe; echo hi > f"
_assert_block "176: RED-2026-11-10 — the joined directory stays when a later cd may fail → block"
_runf "$FWT" "X='a; cd $FMAIN'; eval \"echo \$X\"; tee g </dev/null"
_assert_block "177: RED-2026-11-10 — a joined directory moves a command's file operand too (tee) → block"
_runf "$FWT" "X='a; cd $FMAIN'; (eval \"echo \$X\"); echo hi > f"
_assert_allow "178: control — the reading in a subshell leaves this shell where it was → allow"
_runf "$FWT" "X='a; cd $FMAIN'; eval \"echo \$X\" & echo hi > f"
_assert_allow "179: control — the reading in the background leaves this shell where it was → allow"
_runf "$FWT" "X='cd $FMAIN'; eval \"\$X\" > f"
_assert_allow "180: control — the eval's own redirect opens before its body runs → allow"
# Accepted price (2026-11-10): a redirect on a group enclosing the reading, and a function body's
# reading, gain the joined directory although bash opens the redirect first / never calls the body —
# as an in-place cd there already does. Pinned so a change to it is a decision, not a drift.
_runf "$FWT" "X='a; cd $FMAIN'; { eval \"echo \$X\"; } > f"
_assert_block "181: PRICE-2026-11-10 — a group's redirect also judged in the directory its reading reaches → block"
_runf "$FWT" "X='a; cd $FMAIN'; f() { eval \"echo \$X\"; }; echo hi > f"
_assert_block "182: PRICE-2026-11-10 — an uncalled function's reading also joins → block"
# Past 64 candidate directories a joined scope gains an unknown directory, which drops relative
# targets: the analysis fails instead (the extractor's fail-closed contract), and the guard denies.
_runf "$FWT" "source /dev/stdin <<< 'cd a; cd b; cd c; cd d; cd e; cd f; cd $FMAIN'; echo hi > out"
_assert_block "183: RED-2026-11-10 — a join past its 64-directory cap fails closed → block"
if [[ "$OUT" == *"could not analyse"* ]]; then echo "OK   183b: the cap deny names the analysis failure"; PASSED=$((PASSED + 1))
else echo "FAIL 183b: the cap deny names the analysis failure — got: $OUT"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "source /dev/stdin <<< 'cd a; cd b; cd c; cd d; cd e; cd $FMAIN'; echo hi > out"
_assert_block "184: RED-2026-11-10 — below the cap (33 directories) the joined main checkout is still judged → block"
if [[ "$OUT" == *"resolves to $FMAIN/out"* ]]; then echo "OK   184b: the deny names the main-checkout landing"; PASSED=$((PASSED + 1))
else echo "FAIL 184b: the deny names the main-checkout landing — got: $OUT"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "cd \"\$Y\"; source /dev/stdin <<< 'cd a; cd b; cd c; cd d; cd e; cd f; cd $FMAIN'; echo hi > out"
_assert_block "185: RED-2026-11-10 — the cap fails closed when the scope already holds a run-time directory → block"
# The boundary: exactly 64 candidate directories is not past the cap (judged by landing).
_runf "$FWT" "source /dev/stdin <<< 'cd $FMAIN; cd a; cd b; cd c; cd d; cd e'; echo hi > out"
if [[ "$OUT" == *"resolves to $FMAIN/"* && "$OUT" != *"could not analyse"* ]]; then
  echo "OK   186: RED-2026-11-10 — at exactly 64 directories the join is judged, not refused as past the cap"; PASSED=$((PASSED + 1))
else echo "FAIL 186: RED-2026-11-10 — at exactly 64 directories the join is judged, not refused as past the cap — got: $OUT"; FAILED=$((FAILED + 1)); fi
# A top-level run-time head naming cd (deny-rules.js commandCwds RUN-TIME HEAD, 2026-11-10): bash runs `cd <main>`.
_runf "$FWT" "H=cd; \$H $FMAIN; echo hi > m"
_assert_block "187: RED-2026-11-10 — H=cd; \$H <main> moves the next redirect into main → block"
_lands=$(HOME="$FX" node "$_TARGETS" --cwd "$FWT" --home "$FX" <<< "H=cd; \$H $FMAIN; echo hi > m" | tr '\0' '\n' | awk 'NR % 5 == 1')
if grep -qxF "$FMAIN/m" <<< "$_lands" && grep -qxF "$FWT/m" <<< "$_lands"; then
  echo "OK   188: RED-2026-11-10 — the analyser reports the write under main as well as the lane"; PASSED=$((PASSED + 1))
else echo "FAIL 188: RED-2026-11-10 — the analyser reports the write under main as well as the lane — got: $_lands"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "H=echo; \$H $FMAIN; echo hi > m"
_assert_allow "189: control — a value naming another command moves nothing → allow"
_runf "$FWT" "for H in cd; do \$H $FMAIN; done; tee m </dev/null"
_assert_block "190: RED-2026-11-10 — a loop variable's value names cd: read as a cd too → block"
_runf "$FWT" "(H=cd; \$H $FMAIN); echo hi > m"
_assert_allow "191: control — in a subshell it leaves this shell where it was → allow"
_runf "$FWT" "cd /; c\$(:)d ${FMAIN#/}; echo hi > m"
_assert_block "192: PIN-2026-11-10 — a literal cd with a substitution inside the word, relative operand: still that cd → block"
_runf "$FWT" "cd /; X=; cd\$X ${FMAIN#/}; echo hi > m"
_assert_block "193: RED-2026-11-10 — a cd head glued to an empty name, relative operand: read as that cd → block"

# Own worktree only (operator ruling F3): a sibling lane is outside.
_runf "$FWT" "echo x > $FMAIN/.claude/worktrees/w2/f"
_assert_block "51: RED-2026-10-13 — write into a sibling worktree → block"
_runf "$FMAIN/.claude/worktrees/w3" "echo x > f"
_assert_block "52: RED-2026-10-13 — worktree root is a link onto main → nothing is inside → block"

# Hard link: an in-place writer through a second link to a main file.
_runf "$FWT" "echo x >> hl"
_assert_block "53: RED-2026-10-13 — append to a hard-linked file → block"

# AC-2 and the allowed side.
_runf "$FWT" "echo x > inlink/f"
_assert_allow "54: link that stays inside the worktree → allow"
_runf "$FWT" "echo x > out.txt; echo y | tee $FWT/sub/t"
_assert_allow "55: ordinary worktree writes (relative + absolute) → allow"
_runf "$FWT" "sed -i s/m/n/ flink"
_assert_allow "56: sed -i on a final link replaces the link, not main → allow"
_runf "$FWT" "sed -i --follow-symlinks s/m/n/ flink"
_assert_block "57: RED-2026-10-13 — sed -i --follow-symlinks through a final link → block"
_runf "$FWT" "sed -i s/m/n/ hl"
_assert_allow "58: sed -i on a hard link replaces it (rename), main unchanged → allow"
_runf "$FWT" "env -C link echo x > x"
_assert_allow "59: env -C link echo > x — the redirect opens in the outer shell (worktree) → allow"
_runf "$FWT" "printf '%s' 'a -> link/main.txt' > out.txt"
_assert_allow "60: a '>' inside a quoted string is data → allow"
_runf "$FWT" "cat > out.txt <<'EOF'
echo x > link/main.txt
EOF"
_assert_allow "61: a redirect inside a quoted heredoc body is data → allow"
_runf "$FWT" "cat \"\$tmp\" >> \"\$CAPTURE_ABS\""
_assert_allow "62: RESIDUAL (load-bearing) — a \$VAR target is not judged → allow"
_runf "$FWT" "echo x > \"\$(true)link/main.txt\""
_assert_allow "63: RESIDUAL — a target built by \$( ) is not judged, even when it leaks → allow"
# A literal `$` or backtick in a quoted or escaped name is a file name, not an expansion
# (close-review finding, 2026-10-13: these wrote into main past the target check).
_runf "$FWT" "echo x > 'link/\$lit.txt'"
_assert_block "63b: quoted literal \$ in a redirect target via link → block"
_runf "$FWT" "echo x | tee 'link/\`b\`.txt'"
_assert_block "63c: quoted literal backtick in a tee target via link → block"
_runf "$FWT" "echo x > link/\\\$esc.txt"
_assert_block "63d: escaped \\\$ in a redirect target via link → block"
_runf "$FWT" "echo x > link/\$X"
_assert_allow "63e: RESIDUAL — an unquoted \$X in the target is still not judged → allow"
_runf "$FWT" "ls link/ 2>/dev/null; cat link/main.txt"
_assert_allow "64: reads through the link, no write → allow"

# Parser unavailable (operator ruling F5): a flagged write is denied with the reason; a call
# the cheap pre-check does not flag is not affected.
OUT=$(jq -cn --arg c "$FWT" --arg x "echo x > out.txt" '{cwd:$c,tool_input:{command:$x}}' \
  | HOME="$FX" DHX_WORKTREE_TARGETS_CLI=/nonexistent/worktree-write-targets.js bash "$HOOK" 2>&1); RC=$?
_assert_block "65: parser missing + flagged write → block"
if [[ "$OUT" == *"could not analyse"* ]]; then echo "OK   66: deny names the analysis failure"; PASSED=$((PASSED + 1))
else echo "FAIL 66: deny names the analysis failure — got: $OUT"; FAILED=$((FAILED + 1)); fi
OUT=$(jq -cn --arg c "$FWT" --arg x "ls -la" '{cwd:$c,tool_input:{command:$x}}' \
  | HOME="$FX" DHX_WORKTREE_TARGETS_CLI=/nonexistent/worktree-write-targets.js bash "$HOOK" 2>&1); RC=$?
_assert_allow "67: parser missing + no write → allow"

# The deny names what it resolved, and no longer advertises a cd escape.
_runf "$FWT" "echo x > link/main.txt"
if [[ "$OUT" == *"resolves to $FMAIN/main.txt"* && "$OUT" != *"cd into the target repo"* ]]; then
  echo "OK   68: deny names the resolved landing, no cd advice"; PASSED=$((PASSED + 1))
else echo "FAIL 68: deny names the resolved landing, no cd advice — got: $OUT"; FAILED=$((FAILED + 1)); fi

# The F2 price, explained (operator re-ask 2026-10-13, "every cwd + clearer deny"): a relative
# target after a cd says the pre-cd directory is judged too; other denies do not carry the note.
_cd_note() {   # name, want (yes|no)
  local has=no
  [[ "$OUT" == *"before the cd is judged too"* ]] && has=yes
  if [[ "$OUT" == *'"permissionDecision":"deny"'* && "$has" == "$2" ]]; then
    echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — want note=$2, got: $OUT"; FAILED=$((FAILED + 1)); fi
}
_runf "$FWT" "cd a/b/c && echo x > ../../../x"
_cd_note "69: cd + relative target → deny explains the pre-cd directory" yes
_runf "$FWT" "pushd a/b/c && echo x > ../../../x"
_cd_note "70: pushd + relative target → same note" yes
_runf "$FWT" "cd a && echo x > $FWT/link/main.txt"
_cd_note "71: cd + absolute target (via link, so the target check speaks) → no note" no
_runf "$FWT" "echo x > link/main.txt"
_cd_note "72: relative target, no cd → no note" no
_runf "$FWT" "echo x > $FMAIN/.claude/worktrees/w2/f"
if [[ "$OUT" == *"under $FMAIN/.claude/worktrees/ (another lane, or the lanes folder itself)"* ]]; then
  echo "OK   73: a lanes-folder landing is named as such"; PASSED=$((PASSED + 1))
else echo "FAIL 73: a lanes-folder landing is named as such — got: $OUT"; FAILED=$((FAILED + 1)); fi

# ── ALLOWLIST (2026-10-13): three deliberate cross-tree writers ────────────────
# docs/decisions.md "The worktree Bash guard admits three deliberate cross-tree writes
# (2026-10-13)". Each entry: a motivating allow and a counter-case; Codex's reproduced overwrites
# (reports/2026-10-13-presteer-worktree-bash-guard-cross-tree-allowlist-evidence/) all deny.
CAP_REL="dhx/nicegui/references/nicegui-CAPTURE.md"
CAP="$FMAIN/$CAP_REL"
HOLDS="$FMAIN/.planning/worktree-holds"
GD="$FMAIN/.git/worktrees/w1"                    # this lane's git admin folder, as git lays it out
mkdir -p "$FMAIN/dhx/nicegui/references" "$HOLDS" "$GD" "$FMAIN/.git/worktrees/w2" "$FMAIN/.git/hooks"
echo c > "$CAP"
echo '{}' > "$HOLDS/w1.json"                      # this lane's own hold (branch w1)
echo '{}' > "$HOLDS/peer.json"                    # another lane's hold
ln -s "$FMAIN/main.txt" "$HOLDS/lnk.json"         # a hold name that is a link onto a main file
printf 'ref: refs/heads/w1\n' > "$GD/HEAD"
printf '%s\n' "$FWT/.git" > "$GD/gitdir"          # git's back-link from the admin folder to the lane
printf 'gitdir: %s\n' "$GD" > "$FWT/.git"
printf 'ref: refs/heads/peer\n' > "$FMAIN/.git/worktrees/w2/HEAD"   # lane w2 is on branch peer
printf '%s\n' "$FMAIN/.claude/worktrees/w2/.git" > "$FMAIN/.git/worktrees/w2/gitdir"
printf 'gitdir: %s\n' "$FMAIN/.git/worktrees/w2" > "$FMAIN/.claude/worktrees/w2/.git"

# The CAPTURE file: appends only.
_runf "$FWT" 'cat "$tmp" >> "$CAPTURE_ABS"; rm -f "$tmp"'
_assert_allow "74: the drain's variable shape → allow (run-time target, unjudged)"
_runf "$FWT" "cat x >> ~/repo/$CAP_REL; rm -f x"
_assert_allow "75: the drain's ~ spelling, append → allow (judged, admitted)"
_runf "$FWT" "cat x >> $CAP"
_assert_allow "76: literal absolute append → allow (its own characters are masked for the text rule)"
_runf "$FWT" "echo x | tee -a ~/repo/$CAP_REL"
_assert_allow "77: tee -a via ~ → allow"
_runf "$FWT" "echo x > ~/repo/$CAP_REL"
_assert_block "78: overwrite of the CAPTURE file → block"
if [[ "$OUT" == *"takes appends only from a lane"* ]]; then echo "OK   79: the overwrite deny says the file takes appends only"; PASSED=$((PASSED + 1))
else echo "FAIL 79: the overwrite deny says the file takes appends only — got: $OUT"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "sed -i s/c/d/ ~/repo/$CAP_REL"
_assert_block "80: sed -i on the CAPTURE file → block"
_runf "$FWT" "strace -o ~/repo/$CAP_REL ls > out.txt"
_assert_block "81: a file a wrapper writes is not an append (write-shaped call) → block"
_runf "$FWT" "echo x | tee -- ~/repo/$CAP_REL -a"
_assert_block "82: tee -- f -a overwrites f → block"
_runf "$FWT" "cat x >> $FMAIN/main.txt"
_assert_block "83: counter-case — the same append to a non-allowlisted main file → block"
_runf "$FWT" "echo x | tee -a $CAP"
_assert_block "84: residual — a literal tee operand earns no text credit → block"

# Codex's reproduced overwrites against the drafts (string matching, not source positions).
_runf "$FWT" "cp /tmp/src \"$CAP\"; cat /dev/null >> ../../../$CAP_REL"
_assert_block "85: literal cp overwrite beside a relative append → block"
HALF="${FMAIN:0:$(( ${#FMAIN} - 2 ))}" TAIL="${FMAIN: -2}"
_runf "$FWT" "cp /tmp/src $CAP; cat /dev/null >> \"$HALF\"\"$TAIL/$CAP_REL\""
_assert_block "86: literal cp overwrite beside a quote-split append → block"
_runf "$FWT" "tee /dev/null </dev/null; cp /tmp/src $FMAIN/sub/x;#/../../.planning/worktree-holds/a.json"
_assert_block "87: cp into main hidden behind a comment that resolves to a hold path → block"
_runf "$FWT" "cp /tmp/src $CAP ; bash -c \$'cat /dev/null >> ${FMAIN%/repo}/r\\x65po/$CAP_REL'"
_assert_block "88: literal cp overwrite beside a decoded bash -c append → block"
_runf "$FWT" "cp /tmp/src $CAP.bak; cat x >> $CAP"
_assert_block "89: a longer main token sharing the admitted target's prefix → block"
_runf "$FWT" "cp /tmp/src $HOLDS/w1.json.tmp ; echo '{}' > $HOLDS/w1.json"
_assert_block "89b: an allowlist-shaped cp destination sharing the admitted target's prefix → block"
_runf "$FWT" "cat x >> $CAP; cat $FMAIN/main.txt"
_assert_block "90: an admitted append does not excuse naming another main path → block"

# Hold files: own name or not yet existing.
_runf "$FWT" "echo '{}' > $HOLDS/w1.json"
_assert_allow "91: this lane's own hold → allow"
_runf "$FWT" "echo '{}' > $HOLDS/newlane.json"
_assert_allow "92: a new hold name (hand-run start) → allow"
_runf "$FWT" "echo '{}' > $HOLDS/w1.json.tmp"
_assert_allow "93: own hold .tmp → allow"
_runf "$FWT" "cd $FMAIN && echo '{}' > .planning/worktree-holds/newlane2.json"
_assert_allow "94: the 2026-10-13 replay case — cd <main> then a relative new hold → allow"
_runf "$FWT" "echo '{}' > $HOLDS/peer.json"
_assert_block "95: an existing peer lane's hold → block"
_runf "$FWT" "echo '{}' > $HOLDS/a/b.json"
_assert_block "96: a nested hold path → block"
_runf "$FWT" "echo x > $HOLDS/x.sh"
_assert_block "97: a non-.json name in the holds folder → block"
_runf "$FWT" "echo x > $HOLDS/lnk.json"
_assert_block "98: a hold name that is a link onto a main file → block"
_runf "$FWT" "jq . x > $HOLDS/newlane.json.tmp && mv $HOLDS/newlane.json.tmp $HOLDS/newlane.json"
_assert_block "99: residual — a literal hold path the mv names again → block"
_runf "$FMAIN/.claude/worktrees/w3" "cat x >> $CAP"
_assert_block "100: a lane root that is a link onto main admits nothing → block"
_runf "$FWT" "env -C $FMAIN sh -c 'cat x >> $CAP_REL'"
_assert_block "101: env -C <main> does not consult the allowlist → block"
OUT=$(jq -cn --arg c "$FWT" --arg x "cat x >> $CAP" '{cwd:$c,tool_input:{command:$x}}' \
  | HOME="$FX" DHX_WORKTREE_TARGETS_CLI=/nonexistent/worktree-write-targets.js bash "$HOOK" 2>&1); RC=$?
_assert_block "102: analysis down + allowlisted literal → block"
if [[ "$OUT" == *"Bash write-verb targets a main-repo path"* ]]; then echo "OK   103: …with the text rule's reason"; PASSED=$((PASSED + 1))
else echo "FAIL 103: …with the text rule's reason — got: $OUT"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "echo '{}' > ~/repo/.planning/worktree-holds/a/b.json"
_assert_block "105: a nested hold path spelled with ~ (the target check, not the text shape) → block"
_runf "$FWT" "echo x > ~/repo/.planning/worktree-holds/x.sh"
_assert_block "106: a non-.json hold name spelled with ~ → block"
# A word only gets text credit when EVERY place it can land is admitted or inside this lane: after
# `cd /tmp/q && cd /` the target below lands in /tmp/q (neither), so its literal main path still counts.
mkdir -p "$FX/q"
_runf "$FWT" "cd $FX/q && cd / && echo '{}' > .$HOLDS/new3.json"
_assert_block "107: a word with one landing outside both main and the lane earns no text credit → block"
# Only admitted words are blanked: a holds folder that is a link out of main makes the landing
# outside main (the target check is silent), so the literal main path must still deny.
FMAIN2="$FX/repo2"; mkdir -p "$FMAIN2/.claude/worktrees/w1" "$FMAIN2/.planning" "$FX/outside"
ln -s "$FX/outside" "$FMAIN2/.planning/worktree-holds"
_runf "$FMAIN2/.claude/worktrees/w1" "echo '{}' > $FMAIN2/.planning/worktree-holds/a.json"
_assert_block "108: a hold-shaped literal whose landing leaves main is not blanked → block"

# ── GSD lane-state files (2026-10-13, later): the commit ledger and the drift sentinel ─────────
# .planning/backlog/shipped/2026-09-25-worktree-bash-guard-denies-gsd-executor-drift-sentinel.md
# and reports/2026-10-13-presteer-worktree-bash-guard-gsd-lane-state-evidence/. The lane's own
# git admin folder counts only when it is a real folder directly under <main>/.git/worktrees/, the
# lane's .git file names it, and its gitdir file names the lane back. The ledger is create-only.
_hint() {   # name, want (yes|no) — the deny carries the "how to write it" sentence
  local has=no
  [[ "$OUT" == *"give the literal path as the redirect target"* ]] && has=yes
  if [[ "$OUT" == *'"permissionDecision":"deny"'* && "$has" == "$2" ]]; then
    echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 — want hint=$2, got: $OUT"; FAILED=$((FAILED + 1)); fi
}
echo base > "$GD/gsd-plan-head-before-9-9"        # a ledger this lane already wrote
echo "$FWT" > "$GD/gsd-spawn-toplevel"            # and its sentinel
for f in HEAD commondir index config.worktree; do [[ -e "$GD/$f" ]] || echo x > "$GD/$f"; done
_runf "$FWT" "git rev-parse HEAD > $GD/gsd-plan-head-before-1-2"
_assert_allow "109: a new commit ledger, literal path (the agents' retry shape) → allow"
_runf "$FWT" "echo abc > $GD/gsd-plan-head-before-1-3; git rev-parse --show-toplevel > $GD/gsd-spawn-toplevel"
_assert_allow "110: ledger + sentinel in one command (40 of the 70 recorded denies) → allow"
_runf "$FWT" "echo abc > ~/repo/.git/worktrees/w1/gsd-plan-head-before-1-4"
_assert_allow "111: a new ledger spelled with ~ (the target check) → allow"
_runf "$FWT" "echo $FWT > $GD/gsd-spawn-toplevel"
_assert_allow "112: the existing sentinel, rewritten → allow (any write)"
_runf "$FWT" "echo abc > $GD/gsd-plan-head-before-9-9"
_assert_block "113: an existing ledger, rewritten → block (create-only: GSD keeps the first base)"
if [[ "$OUT" == *"already exists"* ]]; then echo "OK   114: …and the deny says the ledger already exists"; PASSED=$((PASSED + 1))
else echo "FAIL 114: …and the deny says the ledger already exists — got: $OUT"; FAILED=$((FAILED + 1)); fi
_runf "$FWT" "echo abc >> ~/repo/.git/worktrees/w1/gsd-plan-head-before-9-9"
_assert_block "115: an append to the existing ledger, spelled with ~ → block"
for f in HEAD commondir gitdir config.worktree index; do
  _runf "$FWT" "echo x > $GD/$f"
  _assert_block "116: the lane's own git admin file $f → block"
done
_runf "$FWT" "echo x > $GD/../../hooks/pre-commit"
_assert_block "117: <id>/../../hooks/pre-commit → block"
_runf "$FWT" "echo x > $GD/gsd-other"
_assert_block "118: any other gsd-* name → block"
_runf "$FWT" "echo x > ~/repo/.git/worktrees/w1/gsd-other"
_assert_block "118b: any other gsd-* name, spelled with ~ (the target check) → block"
_runf "$FWT" "echo x > $GD/gsd-plan-head-before-a/b"
_assert_block "119: a nested ledger path → block"
# An admin folder must sit DIRECTLY under .git/worktrees/: a folder below one does not count, even
# with a matching back-link (fixture-made; a lane cannot create one there).
W8="$FMAIN/.claude/worktrees/w8"; mkdir -p "$W8" "$FMAIN/.git/worktrees/w2/x"
printf 'gitdir: %s\n' "$FMAIN/.git/worktrees/w2/x" > "$W8/.git"
printf '%s\n' "$W8/.git" > "$FMAIN/.git/worktrees/w2/x/gitdir"
_runf "$W8" "echo x > ~/repo/.git/worktrees/w2/x/gsd-spawn-toplevel"
_assert_block "119b: an admin folder nested below another lane's → block"
_runf "$FWT" "echo x > $FMAIN/.git/worktrees/w2/gsd-spawn-toplevel"
_assert_block "120: another lane's sentinel → block"
_runf "$FWT" "echo x > $GD/gsd-spawn-toplevel; echo y > $FMAIN/main.txt"
_assert_block "121: an admitted sentinel beside a main write → block"
_runf "$FWT" "echo x > $GD/gsd-spawn-toplevel; cat $FMAIN/main.txt"
_assert_block "122: an admitted sentinel does not excuse naming another main path → block"
# Lane identity. Each lane below claims a peer's identity a different way; none may write the
# peer's hold (branch peer) or its git admin files. 123 and 125 ALLOWED on the hold rule shipped
# earlier on 2026-10-13, which trusted the lane's own .git file.
W4="$FMAIN/.claude/worktrees/w4"; mkdir -p "$W4/fake"
printf 'gitdir: %s\n' "$W4/fake" > "$W4/.git"; printf '%s\n' "$W4/.git" > "$W4/fake/gitdir"
printf 'ref: refs/heads/peer\n' > "$W4/fake/HEAD"
_runf "$W4" "echo '{}' > $HOLDS/peer.json"
_assert_block "123: an admin folder the lane made inside itself, naming the peer's branch → block"
_runf "$W4" "echo x > $FMAIN/.git/worktrees/w2/gsd-spawn-toplevel"
_assert_block "123b: …and a GSD file in any real admin folder → block"
W5="$FMAIN/.claude/worktrees/w5"; mkdir -p "$W5"; ln -s "$FMAIN/.claude/worktrees/w2/.git" "$W5/.git"
_runf "$W5" "echo x > $FMAIN/.git/worktrees/w2/gsd-spawn-toplevel"
_assert_block "124: a lane whose .git is a link onto the peer's .git → block (git admin file)"
_runf "$W5" "echo '{}' > $HOLDS/peer.json"
_assert_block "125: …and the peer's hold → block"
W6="$FMAIN/.claude/worktrees/w6"; mkdir -p "$W6"; printf 'gitdir: %s\n' "$FMAIN/.git/worktrees/w2" > "$W6/.git"
_runf "$W6" "echo x > $FMAIN/.git/worktrees/w2/gsd-spawn-toplevel"
_assert_block "126: a lane whose .git names the peer's admin folder (back-link disagrees) → block"
_runf "$W6" "echo '{}' > $HOLDS/peer.json"
_assert_block "127: …and the peer's hold → block"
# git worktree repair --relative-paths: the lane's pointer is relative to the lane, the back-link
# relative to the admin folder (Codex reproduction, pre-steer pass).
W7="$FMAIN/.claude/worktrees/w7"; mkdir -p "$W7" "$FMAIN/.git/worktrees/w7"
printf 'gitdir: ../../../.git/worktrees/w7\n' > "$W7/.git"
printf '../../../.claude/worktrees/w7/.git\n' > "$FMAIN/.git/worktrees/w7/gitdir"
_runf "$W7" "echo x > $FMAIN/.git/worktrees/w7/gsd-spawn-toplevel"
_assert_allow "128: relative pointer and back-link, resolved from their own folders → allow"
# The scoped hint: only for this lane's own GSD files.
_runf "$FWT" "L=$GD/gsd-plan-head-before-5-5; [ -f \"\$L\" ] || git rev-parse HEAD > \"\$L\""
_hint "129: a ledger path held in a variable → deny says how to write it" yes
_runf "$FWT" "echo abc > $GD/gsd-plan-head-before-5-6 && cat $GD/gsd-plan-head-before-5-6"
_hint "130: a ledger written and read back in one command → deny says how to write it" yes
_runf "$FWT" "echo x > $GD/HEAD"
_hint "131: the lane's own HEAD → no hint" no
_runf "$FWT" "echo x > $FMAIN/.git/worktrees/w2/gsd-plan-head-before-1-1"
_hint "132: a peer's ledger → no hint" no
# The admitted shape is a top-level output redirection whose target is spelled absolute (quoted or
# not) or with ~; the same file written any other way still denies, as for the other entries
# (close review round 1, reports/2026-10-13-close-review-2026-09-25-worktree-bash-guard-denies-gsd-executor-drift-sentinel-evidence/).
for shape in ">|" "1>" "&>"; do
  _runf "$FWT" "echo x $shape $GD/gsd-spawn-toplevel"
  _assert_allow "138: sentinel via $shape → allow"
done
_runf "$FWT" "{ echo x; } > $GD/gsd-spawn-toplevel && (echo y) > $GD/gsd-plan-head-before-2-2"
_assert_allow "139: a group and a subshell redirect → allow"
_runf "$FWT" "echo x > \"$GD/gsd-spawn-toplevel\"; echo y > '$GD/gsd-plan-head-before-2-3'"
_assert_allow "140: quoted targets → allow"
_runf "$FWT" "exec > $GD/gsd-spawn-toplevel"
_assert_allow "141: exec redirect → allow"
_runf "$FWT" "echo x | tee $GD/gsd-spawn-toplevel"
_assert_block "142: residual — a tee operand earns no text credit → block"
_runf "$FWT" "cd $GD && echo x > gsd-spawn-toplevel"
_assert_block "143: residual — a relative target after cd into the admin folder → block"
_runf "$FWT" "bash -c 'echo x > $GD/gsd-spawn-toplevel'"
_assert_block "144: residual — a nested bash -c body → block"
# 142-144 deny only because the literal main path is in the text. Spelled with ~ there is no text
# hit, and the target check admits the landing — an admitted file, so a pass, not a leak (close
# review round 2). The rest of the admin folder denies in either spelling.
_runf "$FWT" "echo x | tee ~/repo/.git/worktrees/w1/gsd-spawn-toplevel"
_assert_allow "145: a tee operand spelled with ~ → allow (admitted landing)"
_runf "$FWT" "bash -c 'echo x > ~/repo/.git/worktrees/w1/gsd-spawn-toplevel'"
_assert_allow "146: a nested bash -c body spelled with ~ → allow (admitted landing)"
for f in HEAD commondir gitdir config.worktree index; do
  _runf "$FWT" "echo x | tee ~/repo/.git/worktrees/w1/$f"
  _assert_block "147: tee to the lane's own $f spelled with ~ → block"
done
# Every writer the guard models, onto the lane's own HEAD, both spellings (close review round 3).
# cp / mv / rsync onto it: cells 150-155 below.
for sp in "$GD" "~/repo/.git/worktrees/w1"; do
  for w in "sed -i s/a/b/ $sp/HEAD" "dd if=/dev/null of=$sp/HEAD" "install -m 644 /etc/hostname $sp/HEAD" "echo x 2>> $sp/HEAD"; do
    _runf "$FWT" "$w"
    _assert_block "148: ${w%% *} onto the lane's own HEAD ($([[ "$sp" == \~* ]] && echo '~' || echo absolute)) → block"
  done
done
# A `;` written straight after an admitted target ran on into the text rule's token, which then
# matched no allowlist entry and denied before the analyser ran (110 and this one were RED).
_runf "$FWT" "echo '{}' > $HOLDS/w1.json; echo done"
_assert_allow "135: an admitted target followed directly by ; → allow"
_runf "$FWT" "cp /tmp/src $HOLDS/w1.json; echo '{}' > $HOLDS/w1.json"
_assert_block "136: …but a cp naming the same path is still a main mention → block"
_runf "$FWT" "echo x > $FMAIN/main.txt; echo done"
_assert_block "137: a non-allowlisted target followed by ; → block"
# ── Copy / move / link / remove / create (2026-10-13, docs/decisions.md "The worktree Bash guard
# judges cp, mv, rsync and the other file-changing commands (2026-10-13)"). Every cell marked
# RED-bare allowed on the guard before this change: a command whose only writer was one of these
# verbs exited before either rule. The tree-copy and hard-link cells are the pre-steer pass's
# executed escapes (reports/2026-10-13-presteer-worktree-bash-guard-bare-cp-evidence/).
echo p > "$FX/payload"
mkdir -p "$FX/src/sub"; echo s > "$FX/src/sub/x"
mkdir -p "$FWT/dst/src/sub"; ln -s "$FMAIN/main.txt" "$FWT/dst/src/sub/x"     # a link on the copy's path
mkdir -p "$FWT/dst2/src/sub"; ln -s "$FMAIN" "$FWT/dst2/unrelated"             # a link off the copy's path
mkdir -p "$FWT/dst3/src/sub"; ln "$FMAIN/main.txt" "$FWT/dst3/src/sub/x"       # a hard link on the path
mkdir -p "$FWT/dst4/sub"; ln "$FMAIN/main.txt" "$FWT/dst4/sub/x"
mkdir -p "$FWT/dst5"; ln -s "$FMAIN/sub" "$FWT/dst5/sub"                       # a folder link on rsync's path
echo x > "$GD/gsd-spawn-toplevel"
for sp in "$FMAIN" "~/repo"; do
  s=$([[ "$sp" == \~* ]] && echo '~' || echo absolute)
  for v in cp mv rsync; do
    _runf "$FWT" "$v $FX/payload $sp/main.txt"
    _assert_block "150: RED-bare $v onto a main file ($s) → block"
  done
  _runf "$FWT" "rm $sp/main.txt";               _assert_block "151: RED-bare rm of a main file ($s) → block"
  _runf "$FWT" "mkdir $sp/newdir";              _assert_block "152: RED-bare mkdir in main ($s) → block"
  _runf "$FWT" "touch $sp/new.txt";             _assert_block "153: RED-bare touch in main ($s) → block"
  _runf "$FWT" "ln -sf $FX/payload $sp/main.txt"; _assert_block "154: RED-bare ln -sf over a main file ($s) → block"
done
_runf "$FWT" "cp $FX/payload $GD/HEAD";          _assert_block "155: RED-bare cp onto the lane's own admin HEAD → block"
_runf "$FWT" "cp $FX/payload ~/repo/.git/worktrees/w1/HEAD"; _assert_block "155: …spelled with ~ → block"
_runf "$FWT" "cp $FMAIN/main.txt /tmp/dhx-probe-x"; _assert_allow "156: cp FROM main (a read) → allow"
_runf "$FWT" "cp $FX/payload ./local";           _assert_allow "156: cp into the worktree → allow"
_runf "$FWT" "git mv a b";                       _assert_allow "156: git mv is not modelled → allow"
# Removals (operator ruling F2).
_runf "$FWT" "mv $FMAIN/main.txt $FWT/moved"
_assert_block "157: RED-bare mv of a main file INTO the worktree (the source is removed) → block"
[[ "$OUT" == *"moves or deletes"* ]] && { echo "OK   157: …and the deny says it moves or deletes"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL 157: removal deny wording — $OUT"; FAILED=$((FAILED + 1)); }
_runf "$FWT" "rm -rf link/";                     _assert_block "157: rm -rf link/ empties the main folder the link names → block"
_runf "$FWT" "rm link";                          _assert_allow "157: rm link removes the worktree's own link → allow"
_runf "$FWT" "rmdir $FMAIN/sub";                 _assert_block "157: rmdir of a main folder → block"
_runf "$FWT" "unlink ~/repo/main.txt";           _assert_block "157: unlink of a main file → block"
_runf "$FWT" "rm -rf a/b ./local";               _assert_allow "157: rm inside the worktree → allow"
_runf "$FWT" "rm $HOLDS/w1.json";                _assert_allow "158: removing this lane's own hold file → allow"
_runf "$FWT" "rm $HOLDS/peer.json";              _assert_block "158: removing a peer lane's hold file → block"
_runf "$FWT" "rm ~/repo/$CAP_REL";               _assert_block "158: removing the CAPTURE file (append-only) → block"
_runf "$FWT" "rm $GD/gsd-spawn-toplevel";        _assert_block "158: removing GSD's drift sentinel → block"
_runf "$FWT" "mv $FX/payload $HOLDS/w1.json";    _assert_allow "158: mv onto this lane's own hold file → allow"
_runf "$FWT" "mv $FX/payload deep";             _assert_block "158: mv into a worktree link onto a main folder → block"
# mkdir -p onto a folder that stands changes nothing.
_runf "$FWT" "mkdir -p $FMAIN/sub";              _assert_allow "159: mkdir -p of an existing main folder → allow"
_runf "$FWT" "mkdir -p link/sub";                _assert_allow "159: …reached through a link → allow"
_runf "$FWT" "mkdir -p link/newdir";             _assert_block "159: mkdir -p of a new folder through a link into main → block"
_runf "$FWT" "mkdir -p ./new/deeper";            _assert_allow "159: mkdir -p inside the worktree → allow"
# ln: the link NAME is the write; the link target is only text.
_runf "$FWT" "ln -s $FMAIN/main.txt ./l";        _assert_allow "160: ln -s naming a main file as its target → allow"
_runf "$FWT" "ln -sfn $FX/payload ./deep";       _assert_allow "160: ln -sfn replaces the worktree's own link → allow"
_runf "$FWT" "ln -sf $FX/payload ./deep";        _assert_block "160: ln -sf without -n enters the link's main folder → block"
# chmod / truncate change the inode: a second hard link carries it into main.
_runf "$FWT" "chmod +x ~/repo/main.txt";         _assert_block "161: chmod of a main file → block"
_runf "$FWT" "chmod +x hl";                      _assert_block "161: chmod of a worktree file hard-linked to main → block"
_runf "$FWT" "chmod -x ./a";                     _assert_allow "161: chmod -x (a mode that looks like an option) inside → allow"
_runf "$FWT" "truncate -s 0 hl";                 _assert_block "161: truncate of a hard-linked file → block"
_runf "$FWT" "perl -pi -e s/m/n/ $FMAIN/main.txt"; _assert_block "162: perl -i on a main file → block"
_runf "$FWT" "perl -pi -e 's|~/repo/x|y|' ./out"; _assert_allow "162: perl -i inside, a ~ main path only as data → allow"
_runf "$FWT" "perl -e 'print 1'";                _assert_allow "162: perl without -i → allow"
# A quoted or escaped head is the same command to the shell.
_runf "$FWT" "'cp' $FX/payload $FMAIN/main.txt"; _assert_block "163: 'cp' (quoted head) → block"
_runf "$FWT" "c\"\"p $FX/payload $FMAIN/main.txt"; _assert_block "163: c\"\"p (split head) → block"
_runf "$FWT" "\\cp $FX/payload $FMAIN/main.txt"; _assert_block "163: \\cp → block"
# Through a final link / a second hard link (cp follows and writes in place; rsync replaces).
_runf "$FWT" "cp $FX/payload hl";                _assert_block "164: cp onto a hard link to a main file → block"
_runf "$FWT" "cp --remove-destination $FX/payload hl"; _assert_allow "164: cp --remove-destination replaces it → allow"
_runf "$FWT" "cp $FX/payload flink";             _assert_block "164: cp through a final link onto a main file → block"
_runf "$FWT" "rsync $FX/payload flink";          _assert_allow "164: rsync replaces a final link → allow"
_runf "$FWT" "rsync --inplace $FX/payload hl";   _assert_block "164: rsync --inplace onto a hard link → block"
# rsync's own options: -t is --times; --temp-dir / --log-file / --remove-source-files write.
_runf "$FWT" "rsync -t $FX/payload ./r";         _assert_allow "165: rsync -t (preserve times) → allow"
_runf "$FWT" "rsync --temp-dir=$FMAIN/t $FX/payload ./r"; _assert_block "165: rsync --temp-dir in main → block"
_runf "$FWT" "rsync --log-file=~/repo/log $FX/payload ./r"; _assert_block "165: rsync --log-file in main → block"
_runf "$FWT" "rsync --remove-source-files $FMAIN/main.txt host:/x"; _assert_block "165: rsync --remove-source-files of a main file, remote destination → block"
_runf "$FWT" "rsync -a $FX/payload host:/x";     _assert_allow "165: rsync to another host → allow"
# xargs / find -exec place arguments at run time.
_runf "$FWT" "ls | xargs cp -t $FMAIN/";         _assert_block "166: xargs cp -t <main> → block"
_runf "$FWT" "ls | xargs cp $FMAIN/main.txt";    _assert_allow "166: xargs cp with main only as a source → allow"
_runf "$FWT" "ls | xargs mv $FMAIN/main.txt";    _assert_block "166: xargs mv moving a main file away → block"
_runf "$FWT" "find . -name z -exec cp {} $FMAIN/ \;"; _assert_block "166: find -exec cp {} <main>/ → block"
_runf "$FWT" "ls | xargs -I{} cp {} ./d";        _assert_allow "166: xargs -I{} cp into the worktree → allow"
_runf "$FWT" "cp $FX/payload \"\$D\"";           _assert_allow "166: a destination known only at run time is not judged → allow"
# Recursive copies (operator ruling F4): only entries on the copy's own path count.
_runf "$FWT" "cp -r $FX/src dst";                _assert_block "167: cp -r through a link standing on the copy's path → block"
_runf "$FWT" "cp -r --remove-destination $FX/src dst"; _assert_allow "167: …with --remove-destination the link is replaced → allow"
_runf "$FWT" "cp -r $FX/src dst2";               _assert_allow "167: cp -r with a main link elsewhere in the destination → allow"
_runf "$FWT" "cp -a $FX/src dst3";               _assert_block "167: cp -a onto a hard link on the copy's path → block"
_runf "$FWT" "rsync -a $FX/src/ dst4/";          _assert_block "167: rsync -a onto a hard link (permissions carry) → block"
_runf "$FWT" "rsync -a $FX/src/ dst5/";          _assert_allow "167: rsync -a replaces a folder link → allow"
_runf "$FWT" "rsync -aK $FX/src/ dst5/";         _assert_block "167: rsync -aK enters a folder link into main → block"
_runf "$FWT" "rsync -a --delete $FX/src/ dst2/"; _assert_allow "167: rsync --delete walks the whole destination; a link it would replace → allow"
_runf "$FWT" "cp -r \"\$S\" dst2";               _assert_block "167: cp -r of a run-time source walks the whole destination → block"
_runf "$FWT" "cp -r $FX/src link/newdir";        _assert_block "167: a fresh destination behind a link into main → block"
_runf "$FWT" "cp -r $FX/src ./fresh";            _assert_allow "167: cp -r into a fresh folder → allow"
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "cp -r $FX/src dst2"
_assert_block "167: a destination past the walk budget → block"
[[ "$OUT" == *"could not be checked in full"* ]] && { echo "OK   167: …and the deny says the tree could not be checked"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL 167: unverified deny wording — $OUT"; FAILED=$((FAILED + 1)); }
# ── Source links the copy follows, and path-keeping copy modes (2026-10-13, docs/decisions.md "The
# recursive-copy walk enters source links the copy follows; path-keeping copies are refused").
# Cells marked RED-deref allowed on the guard at 851633e5. Every cp verdict matches what GNU cp 9.4
# did to the main file on the same fixture (measured 2026-10-13, evidence dir
# reports/2026-10-13-presteer-worktree-bash-guard-deref-walk-evidence/). The rsync `hdst/` cells deny
# the class, not this fixture: rsync 3.2.7 replaces a differing file (x here is not main's bytes, so
# main is unchanged) and changes a hard-linked main in place only when its quick-check matches
# (`rsync -rLpt`, mode 644 -> 600, same inode) — reports/2026-10-13-close-review-2026-10-13-worktree-
# bash-guard-recursive-copy-walk-skips-followed-source-symlinks-evidence/ac1-fixture-measure.out.
mkdir -p "$FX/out"; echo o > "$FX/out/x"
mkdir -p "$FX/lsrc"; ln -s "$FX/out" "$FX/lsrc/sub"                              # a source folder that is a link
mkdir -p "$FWT/ldst/lsrc/sub"; ln -s "$FMAIN/main.txt" "$FWT/ldst/lsrc/sub/x"     # a main link under the followed path
mkdir -p "$FX/rsrc/sub"; echo r > "$FX/rsrc/sub/x"                                # the same tree with a real folder
mkdir -p "$FWT/rdst/rsrc/sub"; ln -s "$FMAIN/main.txt" "$FWT/rdst/rsrc/sub/x"
mkdir -p "$FWT/hdst/sub"; ln "$FMAIN/main.txt" "$FWT/hdst/sub/x"                 # a hard link under rsync's followed path
mkdir -p "$FX/dsrc"; ln -s "$FX/nothing-here" "$FX/dsrc/sub"                     # a source link that names nothing
mkdir -p "$FWT/ddst/dsrc/sub"; ln -s "$FMAIN/main.txt" "$FWT/ddst/dsrc/sub/x"
mkdir -p "$FWT/pa/b"; echo p > "$FWT/pa/b/x"; echo b/x > "$FWT/plist"
_runf "$FWT" "cp -RL $FX/lsrc ldst";             _assert_block "168: RED-deref — cp -RL follows a source folder link onto a main link → block"
_runf "$FWT" "cp -R $FX/rsrc rdst";              _assert_block "168: …the same tree with a real source folder → block"
_runf "$FWT" "cp -R $FX/lsrc ldst";              _assert_allow "168: cp -R copies the source link itself (cp: cannot overwrite directory) → allow"
_runf "$FWT" "cp -RH $FX/lsrc ldst";             _assert_allow "168: cp -RH follows command-line operands only → allow"
_runf "$FWT" "cp -La $FX/lsrc ldst";             _assert_allow "168: cp -La — the later -a turns following off → allow"
_runf "$FWT" "cp -RLP $FX/lsrc ldst";            _assert_allow "168: cp -RLP — the later -P wins → allow"
_runf "$FWT" "cp -RLH $FX/lsrc ldst";            _assert_allow "168: cp -RLH — the later -H wins → allow"
_runf "$FWT" "cp -RL --no-deref $FX/lsrc ldst";  _assert_allow "168: cp -RL --no-deref (abbreviated, later) → allow"
_runf "$FWT" "cp -aL $FX/lsrc ldst";             _assert_block "168: RED-deref — cp -aL, the later -L wins → block"
_runf "$FWT" "cp -RPL $FX/lsrc ldst";            _assert_block "168: RED-deref — cp -RPL → block"
_runf "$FWT" "cp -RdL $FX/lsrc ldst";            _assert_block "168: RED-deref — cp -RdL → block"
_runf "$FWT" "cp -R --deref $FX/lsrc ldst";      _assert_block "168: RED-deref — cp -R --deref (abbreviated) → block"
_runf "$FWT" "cp -RL --preserve=links $FX/lsrc ldst"; _assert_block "168: RED-deref — --preserve=links leaves following on → block"
_runf "$FWT" "cp -RL --remove-destination $FX/lsrc ldst"; _assert_allow "168: cp -RL --remove-destination replaces the link → allow"
_runf "$FWT" "cp -RL $FX/dsrc ddst";             _assert_allow "168: a source link that names nothing is skipped by cp → allow"
_runf "$FWT" "rsync -rL $FX/lsrc/ hdst/";        _assert_block "168: RED-deref — rsync -rL onto a hard link under the followed folder → block"
_runf "$FWT" "rsync -ak $FX/lsrc/ hdst/";        _assert_block "168: RED-deref — rsync -ak (--copy-dirlinks) → block"
_runf "$FWT" "rsync -a --copy-links $FX/lsrc/ hdst/"; _assert_block "168: RED-deref — rsync --copy-links → block"
_runf "$FWT" "rsync -a --copy-unsafe-links $FX/lsrc/ hdst/"; _assert_block "168: RED-deref — rsync --copy-unsafe-links (every link followed) → block"
_runf "$FWT" "rsync -a $FX/lsrc/ hdst/";         _assert_allow "168: rsync -a copies the source link itself → allow"
_runf "$FWT" "cp -R --parents pa/b ./pdst";      _assert_block "168: RED-deref — cp -R --parents → block"
[[ "$OUT" == *"keeps the source's path or changes the copy's depth"* ]] && { echo "OK   168: …and the deny names the copy mode"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL 168: unplaced deny wording — $OUT"; FAILED=$((FAILED + 1)); }
_runf "$FWT" "cp --parents pa/b/x ./pdst";       _assert_block "168: RED-deref — single-file cp --parents → block"
_runf "$FWT" "cp --parents -t ./pdst pa/b/x";    _assert_block "168: RED-deref — cp --parents -t DIR → block"
_runf "$FWT" "rsync -aR pa/b/ ./pdst/";          _assert_block "168: RED-deref — rsync -R → block"
_runf "$FWT" "rsync -a --relative pa/b/ ./pdst/"; _assert_block "168: RED-deref — rsync --relative → block"
_runf "$FWT" "rsync -dp pa/ ./pdst/";            _assert_block "168: RED-deref — rsync -d → block"
_runf "$FWT" "rsync -p --dirs pa/ ./pdst/";      _assert_block "168: RED-deref — rsync --dirs → block"
_runf "$FWT" "rsync -p --old-dirs pa/ ./pdst/";  _assert_block "168: RED-deref — rsync --old-dirs → block"
_runf "$FWT" "rsync -p --old-d pa/ ./pdst/";     _assert_block "168: RED-deref — rsync --old-d → block"
_runf "$FWT" "rsync -p --files-from=plist pa/ ./pdst/"; _assert_block "168: RED-deref — rsync --files-from → block"
_runf "$FWT" "rsync -aR pa/b/ host:/x/";         _assert_allow "168: rsync -R to another host → allow"
# A flagged landing OUTSIDE both the lane and main (operator rulings F1 + F2, flagged-landings change,
# 2026-10-13): a hard link's other name, or a link deep in the tree, carries the write into main
# from anywhere. RED-flagged cells allowed on the guard before this change.
mkdir -p "$FX/ext/src/sub" "$FX/ext2/src/sub" "$FX/ext-empty" "$FWT/in-empty"
ln "$FMAIN/main.txt" "$FX/ext/hl"                # an outside hard link to a main file
ln "$FMAIN/main.txt" "$FX/ext2/src/sub/x"        # …on a recursive copy's path
ln -s "$FMAIN/main.txt" "$FX/ext/src/sub/x"      # an outside symlink onto main, on the copy's path
echo o > "$FX/ext/plain"
mkdir -p "$FX/src2"; echo a > "$FX/src2/a"; echo b > "$FX/src2/b"   # two source entries: past budget 1 if counted
_runf "$FWT" "cp $FX/payload $FX/ext/hl";        _assert_block "169: RED-flagged — cp onto an outside hard link to main → block"
[[ "$OUT" == *"second hard link"* && "$OUT" == *"cp --remove-destination"* ]] && { echo "OK   169: …and the deny names the hard link and the remedy"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL 169: outside multilink deny wording — $OUT"; FAILED=$((FAILED + 1)); }
_runf "$FWT" "truncate -s0 $FX/ext/hl";          _assert_block "169: RED-flagged — truncate of an outside hard link → block"
_runf "$FWT" "chmod 600 $FX/ext/hl";             _assert_block "169: RED-flagged — chmod of an outside hard link → block"
_runf "$FWT" "echo x >> $FX/ext/hl";             _assert_block "169: RED-flagged — a redirect onto an outside hard link → block"
_runf "$FWT" "rsync -a $FX/payload $FX/ext/hl";  _assert_block "169: RED-flagged — rsync onto an outside hard link (permissions carry) → block"
_runf "$FWT" "cp -r $FX/src $FX/ext2";           _assert_block "169: RED-flagged — cp -r onto an outside hard link on the copy's path → block"
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "cp -r $FX/src $FX/ext"
_assert_block "169: RED-flagged — an outside destination past the walk budget → block"
[[ "$OUT" == *"could not be checked in full"* ]] && { echo "OK   169: …and the deny says the tree could not be checked"; PASSED=$((PASSED + 1)); } \
  || { echo "FAIL 169: outside unverified deny wording — $OUT"; FAILED=$((FAILED + 1)); }
_runf "$FWT" "cp -r $FX/src $FX/ext";            _assert_block "169: an outside symlink onto main on the copy's path (within budget) → block"
_runf "$FWT" "cp --remove-destination $FX/payload $FX/ext/hl"; _assert_allow "169: cp --remove-destination onto the outside hard link → allow"
_runf "$FWT" "mv $FX/payload2 $FX/ext/hl";       _assert_allow "169: mv a fresh file over the outside hard link → allow"
_runf "$FWT" "cp $FX/payload $FX/ext/plain";     _assert_allow "169: cp onto an outside file with one link → allow"
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "cp -r $FX/src $FX/ext-fresh"
_assert_allow "169: an outside recursive copy into a fresh folder, budget 1 → allow"
# The budget is spent only on destination entries that already stand (ruling F1).
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "cp -rT $FX/src2 ./in-empty"
_assert_allow "169: RED-flagged — cp -rT into an existing EMPTY folder, budget 1 (source entries not counted) → allow"
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "rsync -a $FX/src2/ $FX/ext-empty/"
_assert_allow "169: rsync into an existing empty outside folder, budget 1 → allow"
# A flagged deny closes with its own fix, once, and nothing else (operator rulings of the deny-tail
# change, 2026-10-13, evidence dir reports/2026-10-13-presteer-worktree-bash-guard-flagged-deny-tail-
# evidence/). Before it, all four ended "Write inside this worktree, or make the change from a session
# whose cwd is the main checkout.", and the in-lane two called the lane file outside the lane.
# Location denies keep that ending (the two controls).
FIX_ML='Write a new file instead: `cp --remove-destination`, or `mv` a fresh file over it (an `rm` earlier in the same command does not count).'
FIX_UV='Copy into a fresh folder, or name the files.'
_closing() {   # label, the exact closing sentence, 1 = also refuse "outside this session's worktree"
  local r rest n=0 bad=""
  r=$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' <<< "$OUT" 2>/dev/null)
  r="${r% cwd=*}"
  rest="$r"; while [[ "$rest" == *"$2"* ]]; do rest="${rest#*"$2"}"; n=$((n + 1)); done
  [[ "$r" == *" $2" ]] || bad+=" does-not-end-with-the-fix"
  [[ "$n" == "1" ]] || bad+=" fix-appears-${n}-times"
  [[ "$r" == *"Write inside this worktree"* ]] && bad+=" generic-first-half"
  [[ "$r" == *"session whose cwd is the main checkout"* ]] && bad+=" generic-second-half"
  [[ "$3" == "1" && "$r" == *"outside this session's worktree"* ]] && bad+=" in-lane-called-outside"
  if [[ -z "$bad" ]]; then echo "OK   $1"; PASSED=$((PASSED + 1))
  else echo "FAIL $1 —$bad — $r"; FAILED=$((FAILED + 1)); fi
}
_runf "$FWT" "cp $FX/payload hl"
_closing "170: in-lane hard link → closes with the write-a-new-file fix only" "$FIX_ML" 1
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "cp -r $FX/src dst2"
_closing "170: in-lane unchecked copy → closes with the fresh-folder fix only" "$FIX_UV" 1
_runf "$FWT" "cp $FX/payload $FX/ext/hl"
_closing "170: outside hard link → closes with the write-a-new-file fix only" "$FIX_ML" 0
DHX_WT_WALK_BUDGET=1 _runf "$FWT" "cp -r $FX/src $FX/ext"
_closing "170: outside unchecked copy → closes with the fresh-folder fix only" "$FIX_UV" 0
_ends() {   # label, the exact closing sentence a control keeps
  local r
  r=$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' <<< "$OUT" 2>/dev/null)
  r="${r% cwd=*}"
  [[ "$r" == *" $2" ]] && { echo "OK   $1"; PASSED=$((PASSED + 1)); } \
    || { echo "FAIL $1 — $r"; FAILED=$((FAILED + 1)); }
}
_runf "$FWT" "cp $FX/payload $FMAIN/x.txt"
_ends "170: control — a main-checkout location deny keeps its ending" \
  "Write inside this worktree, or make the change from a session whose cwd is the main checkout."
_runf "$FWT" "chmod +x ~/repo/main.txt"   # main.txt has hard links: a flag, but the location decides
_ends "170: control — a multi-link file inside main keeps the location ending (replacing it is refused too)" \
  "Write inside this worktree, or make the change from a session whose cwd is the main checkout."
_runf "$FWT" "cp -R --parents pa/b ./pdst"
_ends "170: control — a path-keeping copy deny keeps its ending" \
  "Copy without that option into an explicit destination folder (mkdir -p it first), or make the change from a session whose cwd is the main checkout."
rm -f "$GD/gsd-spawn-toplevel"; ln -s "$FMAIN/main.txt" "$GD/gsd-spawn-toplevel"
_runf "$FWT" "echo x > $GD/gsd-spawn-toplevel"
_assert_block "133: a sentinel that is a link onto a main file → block"
ln -s "$FMAIN/main.txt" "$GD/gsd-plan-head-before-7-7"
_runf "$FWT" "echo x > ~/repo/.git/worktrees/w1/gsd-plan-head-before-7-7"
_assert_block "134: a ledger name that is a link onto a main file → block"

ln "$CAP" "$FMAIN/sub/caplink"                    # last: the CAPTURE file gains a second hard link
_runf "$FWT" "cat x >> ~/repo/$CAP_REL"
_assert_block "104: an append to a CAPTURE file with a second hard link → block"

# ── Summary ──────────────────────────────────────────────────────────────
echo ""
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]] && exit 0 || exit 1
