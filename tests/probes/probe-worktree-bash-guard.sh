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
# A bare cp / mv / rsync is not modelled at all: .planning/backlog/2026-10-13-worktree-bash-guard-misses-bare-cp-mv-rsync-into-main.md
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
