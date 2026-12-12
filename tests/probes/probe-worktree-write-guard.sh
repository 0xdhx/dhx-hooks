#!/usr/bin/env bash
# probe-worktree-write-guard.sh
#
# Regression probe for dhx/dhx-worktree-write-guard.sh.
#
# Invariant: PreToolUse:Edit|Write|MultiEdit emits a structured
#   permissionDecision:"deny" on stdout with exit 0 (D-03; fail-closed to exit 2
#   if the emit fails) when
#   (a) cwd is inside a Claude Code managed worktree (.claude/worktrees/),
#   (b) tool_input.file_path (relative ones joined to cwd, a leading ~ expanded)
#       is outside the enclosing worktree once symlinks are resolved, and
#   (c) it is not a scratch root (/tmp, this session's job dir), also resolved.
# All other paths exit 0 + silent (allow).
#
# Backs: docs/decisions.md 2026-04-19 worktree-write-guard row.
# Companion: probe-agent-leak-check.sh covers the subagent-side detector.
#
# Run: bash tests/probes/probe-worktree-write-guard.sh

# SAFE_FOR_LIVE: yes   (hook subshell test with synthetic stdin; assertions on hook exit code only)
set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

HOOK="${DHX_PROBE_HOOK:-$(cd "$(dirname "$0")/../.." && pwd)/dhx/dhx-worktree-write-guard.sh}"

if [[ ! -x "$HOOK" ]]; then
  echo "FAIL hook not found or not executable: $HOOK"
  exit 1
fi

PASS=0
FAIL=0

run() {
  local name="$1" input="$2" kind="$3"
  # kind=deny → D-03 contract: exit 0 + permissionDecision:"deny" on stdout.
  # kind=allow → exit 0 + silent. (The fail-closed exit-2 fallback is the D-09
  # emit-failure path, exercised in the adversarial node:test, not here.)
  local code=0 out
  out=$(echo "$input" | "$HOOK" 2>/dev/null) || code=$?
  case "$kind" in
    deny)
      if [[ "$code" == "0" ]] && [[ "$out" == *'"permissionDecision":"deny"'* ]]; then
        echo "OK   $name (deny: exit 0 + permissionDecision:deny)"; PASS=$((PASS+1))
      else
        echo "FAIL $name (expected exit 0 + deny-JSON, got exit=$code out=$out)"; FAIL=$((FAIL+1))
      fi ;;
    allow)
      if [[ "$code" == "0" ]] && [[ -z "$out" ]]; then
        echo "OK   $name (allow: exit 0 + silent)"; PASS=$((PASS+1))
      else
        echo "FAIL $name (expected exit 0 + silent, got exit=$code out=$out)"; FAIL=$((FAIL+1))
      fi ;;
    *) echo "FAIL $name (probe bug: unknown kind '$kind')"; FAIL=$((FAIL+1)) ;;
  esac
}

# --- Scenarios ---

# [1] Not in any worktree → allow
run "[1] cwd=main-repo, file=main-repo → allow" \
  '{"cwd":"/home/dhx/repos/hooks","tool_input":{"file_path":"/home/dhx/repos/hooks/dhx/x.sh"}}' \
  allow

# [2] In worktree, file inside same worktree → allow
run "[2] cwd=worktree, file=worktree → allow" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa/dhx/x.sh"}}' \
  allow

# [3] In worktree, file in main repo → BLOCK (primary leak signature)
run "[3] cwd=worktree, file=main-repo → BLOCK" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"/home/dhx/repos/hooks/dhx/x.sh"}}' \
  deny

# [4] In worktree, relative file_path → allow (joined to cwd, which is inside)
run "[4] cwd=worktree, file=relative → allow" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"dhx/x.sh"}}' \
  allow

# [5] cwd is worktree subdir, file is in worktree's docs dir → allow
run "[5] cwd=worktree/subdir, file=worktree root → allow" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa/dhx","tool_input":{"file_path":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa/docs/x.md"}}' \
  allow

# [6] Two different worktrees → BLOCK (cross-worktree write)
run "[6] cwd=worktree-A, file=worktree-B → BLOCK" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"/home/dhx/repos/hooks/.claude/worktrees/agent-bbb/x.md"}}' \
  deny

# [7] Malformed JSON → allow (defensive, never crash)
run "[7] malformed JSON → allow" \
  'not valid json' \
  allow

# [8] Missing file_path key → allow
run "[8] missing file_path → allow" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{}}' \
  allow

# [9] Empty cwd → allow
run "[9] empty cwd → allow" \
  '{"cwd":"","tool_input":{"file_path":"/anywhere/x.sh"}}' \
  allow

# [10] Writing to /tmp from worktree → ALLOW. FLIPPED 2026-09-25 (was BLOCK): /tmp is a
# sanctioned scratch root by operator ruling — 136 of this guard's 141 false denies in 90 days
# were scratch writes (reports/2026-09-25-guard-false-positive-census.md fix 3). The scratch
# allowance canonicalizes first; [15]-[25] below pin what it must still refuse.
run "[10] cwd=worktree, file=/tmp → allow (scratch root)" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"/tmp/scratch.txt"}}' \
  allow

# [11] Nested worktree directory with trailing slash variation
run "[11] cwd=worktree no trailing slash, file=worktree nested → allow" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa/deep/nested/file.md"}}' \
  allow

# [12]-[14] the 2026-09-25 NUL-framed parse (docs/decisions.md 2026-09-25 row). ALL THREE ARE
# CHARACTERIZATION — green against the c76e949b `@tsv` copy too, measured, and never teeth.
# The old parse's collapse fired only on an EMPTY cwd, and with no cwd this guard has nothing
# to anchor a deny on, so the shifted fields reached the same `allow` (verdict-neutral over a
# 7-payload pre/post matrix). They pin the new parse's contract: positions hold, exact bytes
# survive, and a NUL inside a field keeps the old verdict. [14] is the exception to "never teeth"
# against the INTERMEDIATE draft: a reject-NUL parse emptied both fields and ALLOWED it.
run "[12] empty cwd, file path inside a worktree → allow (no cwd, no anchor)" \
  '{"cwd":"","tool_input":{"file_path":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa/x.sh"}}' \
  allow
run "[13] cwd=worktree, newline-bearing file path outside → BLOCK (exact bytes, no @tsv escape)" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa","tool_input":{"file_path":"/etc/a\nb"}}' \
  deny
run "[14] NUL inside a worktree cwd → BLOCK, as the @tsv parse did (a guard never loosens)" \
  '{"cwd":"/home/dhx/repos/hooks/.claude/worktrees/agent-aaa\u0000x","tool_input":{"file_path":"/etc/x"}}' \
  deny

# --- [15]-[25]: scratch roots (2026-09-25) — /tmp and THIS session's job dir, canonicalized ---
# The job dir is the one whose state.json names hook stdin's session_id as the job's LIVE id,
# `(.resumeSessionId // .sessionId)` — never $CLAUDE_JOB_DIR, which is settable to anything ([18]),
# and never the dir NAME: a dir is named after the BIRTH id, and 85 of 193 job dirs on this host
# had rotated away from it (2026-09-25, `resumeSessionId != sessionId` over
# ~/.ccs/instances/*/jobs/*/state.json) — [26]-[33] pin that. Fixtures live OUTSIDE /tmp (FIX, below) so the
# job-dir cells cannot pass on the /tmp rule by accident. The hardlink cell is a real attack
# here: /tmp and $HOME share one filesystem on this host (df, 2026-09-25).
WT='/home/dhx/repos/hooks/.claude/worktrees/agent-aaa'
FIX=""; TFIX=""
trap 'rm -rf "${FIX:-}" "${TFIX:-}"' EXIT
TFIX="$(mktemp -d /tmp/probe-wwg.XXXXXX)"
[[ -n "$TFIX" && -d "$TFIX" ]] || { echo "FAIL fixture setup: mktemp -d under /tmp failed for TFIX (read-only /tmp?)"; exit 1; }
ln -s /home/dhx/repos/hooks "$TFIX/main-alias"
printf 'x' > "$TFIX/linked"; ln "$TFIX/linked" "$TFIX/linked2"
# Setup is load-bearing, so a failed fixture is a FAIL, never a quiet pass: with TFIX empty, [19]'s
# path becomes /main-alias/… and [21]'s /linked, and both deny for the wrong reason (outside /tmp).
# Found by the close review 2026-09-25, whose sandbox mounts /tmp read-only: the probe printed 53/0.
if ! [[ -n "$TFIX" && -L "$TFIX/main-alias" && "$(stat -c %h -- "$TFIX/linked" 2>/dev/null)" == 2 ]]; then
  echo "FAIL fixture setup: TFIX='$TFIX' — the /tmp fixtures did not build, so [19]-[21] would not test what they name"
  exit 1
fi
_p() { jq -nc --arg c "$WT" --arg f "$1" --arg s "${2-}" \
  'if $s == "" then {cwd:$c,tool_input:{file_path:$f}} else {session_id:$s,cwd:$c,tool_input:{file_path:$f}} end'; }
# [19]-[22] and [24] need no fixture outside /tmp, so they run before FIX is chosen and run even
# where no such directory can be had.
run "[19] /tmp symlink alias into the main repo → BLOCK (canonicalized)" \
  "$(_p "$TFIX/main-alias/dhx/x.sh")" deny
run "[20] /tmp/../ traversal into the main repo → BLOCK" \
  "$(_p "/tmp/../home/dhx/repos/hooks/dhx/x.sh")" deny
run "[21] existing /tmp target with a second hard link → BLOCK" \
  "$(_p "$TFIX/linked")" deny
run "[22] \$HOME dotfile → BLOCK (not a scratch root)" \
  "$(_p "/home/dhx/.bashrc")" deny
run "[24] /tmpfoo prefix spoof → BLOCK" \
  "$(_p "/tmpfoo/x.txt")" deny

# FIX: the first candidate that is a writable directory and does not resolve under /tmp. The
# operator's cache dir first; /dev/shm where $HOME is read-only (a sandbox that bind-mounts / read-only
# and gives the probe a private /tmp). The check is the capability itself — `-w` on the resolved
# directory — taken before the mktemp, so a mktemp that then fails is a FAIL fixture setup.
for _fp in "${XDG_CACHE_HOME:-$HOME/.cache}" /dev/shm; do
  _fpr=$(realpath -e -- "$_fp" 2>/dev/null) || continue
  [[ -d "$_fpr" && -w "$_fpr" && "$_fpr/" != /tmp/* ]] || continue
  FIX="$(mktemp -d "$_fpr/probe-wwg.XXXXXX")"
  [[ -n "$FIX" && -d "$FIX" ]] || { echo "FAIL fixture setup: mktemp -d under $_fpr failed for FIX (the directory tested writable)"; exit 1; }
  break
done
if [[ -z "$FIX" ]]; then
  echo "SKIP [15]-[18] [23] [25]-[60]: a writable directory outside /tmp unavailable — neither ${XDG_CACHE_HOME:-$HOME/.cache} nor /dev/shm is a writable directory that resolves outside /tmp"
  echo ""
  echo "$PASS passed, $FAIL failed"
  [[ $FAIL -eq 0 ]]
  exit
fi
CFG="$FIX/cfg"; mkdir -p "$CFG/jobs/abcd1234/tmp" "$CFG/jobs/ffff0000/tmp" "$FIX/fakebin"
SID='abcd1234-0000-4000-8000-000000000000'
_state() { jq -nc --arg s "$2" --arg r "${3-}" 'if $r == "" then {sessionId:$s} else {sessionId:$s,resumeSessionId:$r} end' > "$1/state.json"; }
_state "$CFG/jobs/abcd1234" "$SID" "$SID"
_state "$CFG/jobs/ffff0000" 'ffff0000-0000-4000-8000-000000000000' 'ffff0000-0000-4000-8000-000000000000'
printf '#!/bin/sh\nexit 1\n' > "$FIX/fakebin/realpath"; chmod +x "$FIX/fakebin/realpath"
if ! [[ -x "$FIX/fakebin/realpath" && -f "$CFG/jobs/abcd1234/state.json" ]]; then
  echo "FAIL fixture setup: FIX='$FIX' — the job-dir fixtures did not build, so the arms below would not test what they name"
  exit 1
fi
# Per-arm gate for a fixture an arm builds for itself: every such arm expects a deny, and a missing
# symlinked state file or transcript is denied too, for a different reason (probe sweep 2026-09-25).
_fx() { local tag=$1; shift; test "$@" || { echo "FAIL fixture setup $tag: test $*"; exit 1; }; }
run_env() { # $1 env assignment(s) as one string, then run's args
  local envs="$1"; shift
  local name="$1" input="$2" kind="$3" code=0 out
  out=$(echo "$input" | env $envs "$HOOK" 2>/dev/null) || code=$?
  case "$kind" in
    deny)  if [[ "$code" == "0" && "$out" == *'"permissionDecision":"deny"'* ]]; then echo "OK   $name"; PASS=$((PASS+1));
           else echo "FAIL $name (expected deny, got exit=$code out=$out)"; FAIL=$((FAIL+1)); fi ;;
    allow) if [[ "$code" == "0" && -z "$out" ]]; then echo "OK   $name"; PASS=$((PASS+1));
           else echo "FAIL $name (expected allow, got exit=$code out=$out)"; FAIL=$((FAIL+1)); fi ;;
  esac
}
run_env "CLAUDE_CONFIG_DIR=$CFG" "[15] this session's job dir → allow" \
  "$(_p "$CFG/jobs/abcd1234/tmp/x.txt" "$SID")" allow
run_env "CLAUDE_CONFIG_DIR=$CFG" "[16] ANOTHER session's job dir → BLOCK" \
  "$(_p "$CFG/jobs/ffff0000/tmp/x.txt" "$SID")" deny
run_env "CLAUDE_CONFIG_DIR=$CFG" "[17] job-dir path but no session_id on stdin → BLOCK" \
  "$(_p "$CFG/jobs/abcd1234/tmp/x.txt")" deny
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=/home/dhx/repos/hooks" "[18] CLAUDE_JOB_DIR aimed at main is ignored → BLOCK" \
  "$(_p "/home/dhx/repos/hooks/dhx/x.sh" "$SID")" deny
# A fixed PATH, not "$FIX/fakebin:$PATH": run_env word-splits its env string and this host's
# PATH carries "/mnt/c/Program Files/…" (WSL), which split it into a command -> exit 127.
run_env "PATH=$FIX/fakebin:/usr/local/bin:/usr/bin:/bin" "[23] realpath fails → BLOCK (structured deny, never exit 1)" \
  "$(_p "/tmp/scratch2.txt")" deny
run_env "CLAUDE_CONFIG_DIR=$CFG" "[25] session with no job dir (interactive) → BLOCK" \
  "$(_p "$CFG/jobs/eeee1111/tmp/x.txt" "eeee1111-0000-4000-8000-000000000000")" deny

# --- [26]-[33]: session-id ROTATION (2026-09-25 follow-up) — the job dir is found through its
# state.json's LIVE id, not its name. A job dir is named after the BIRTH id; after /clear (or a
# resume that mints, or /branch) hook stdin carries a NEW id and CC rewrites
# `resumeSessionId` to it. The name-keyed guard looked for jobs/<new 8>, found nothing and denied
# the session its own scratch dir ([26] reds on that guard, naming the rotation; [27] reds too,
# because the name-keyed guard kept admitting the dead birth id).
ROT_BIRTH='b1b1b1b1-0000-4000-8000-000000000000'; ROT_LIVE='9999aaaa-0000-4000-8000-000000000000'
mkdir -p "$CFG/jobs/b1b1b1b1/tmp" "$CFG/jobs/f0f0f0f0" "$CFG/jobs/c0c0c0c0" "$CFG/jobs/d0d0d0d0" "$FIX/outside" "$CFG/jobs/e0e0e0e0/tmp"
_state "$CFG/jobs/b1b1b1b1" "$ROT_BIRTH" "$ROT_LIVE"
run_env "CLAUDE_CONFIG_DIR=$CFG" "[26] rotated session (/clear): live id finds its birth-named job dir → allow" \
  "$(_p "$CFG/jobs/b1b1b1b1/tmp/x.py" "$ROT_LIVE")" allow
run_env "CLAUDE_CONFIG_DIR=$CFG" "[27] rotated session's dead BIRTH id → BLOCK (live id only)" \
  "$(_p "$CFG/jobs/b1b1b1b1/tmp/x.py" "$ROT_BIRTH")" deny
# The id appears in the file, so grep's prefilter hits — only in fields that are not the job's live id.
jq -nc --arg s "$SID" '{sessionId:"f0f0f0f0-0000-4000-8000-000000000000",resumeSessionId:"f0f0f0f0-0000-4000-8000-000000000000",forkParentSessionId:$s,intent:("resume " + $s)}' > "$CFG/jobs/f0f0f0f0/state.json"
run_env "CLAUDE_CONFIG_DIR=$CFG" "[28] id only in fork-parent / intent fields → BLOCK" \
  "$(_p "$CFG/jobs/f0f0f0f0/x.txt" "$SID")" deny
jq -nc --arg s "$SID" '{sessionId:$s,resumeSessionId:$s}' > "$FIX/borrowed-state.json"
ln -s "$FIX/borrowed-state.json" "$CFG/jobs/c0c0c0c0/state.json"
_fx '[29]' -L "$CFG/jobs/c0c0c0c0/state.json" -a -s "$FIX/borrowed-state.json"
run_env "CLAUDE_CONFIG_DIR=$CFG" "[29] symlinked state.json naming this session → BLOCK" \
  "$(_p "$CFG/jobs/c0c0c0c0/x.txt" "$SID")" deny
_state "$FIX/outside" "$SID" "$SID"; rmdir "$CFG/jobs/d0d0d0d0"; ln -s "$FIX/outside" "$CFG/jobs/d0d0d0d0"
_fx '[30]' -L "$CFG/jobs/d0d0d0d0" -a -s "$FIX/outside/state.json"
run_env "CLAUDE_CONFIG_DIR=$CFG" "[30] job dir symlinked OUTSIDE <config>/jobs → BLOCK" \
  "$(_p "$CFG/jobs/d0d0d0d0/x.txt" "$SID")" deny
_state "$CFG/jobs/e0e0e0e0" 'e0e0e0e0-0000-4000-8000-000000000000'
run_env "CLAUDE_CONFIG_DIR=$CFG" "[31] legacy state.json without resumeSessionId → sessionId is the live id → allow" \
  "$(_p "$CFG/jobs/e0e0e0e0/tmp/x.txt" 'e0e0e0e0-0000-4000-8000-000000000000')" allow
# [32] the full-UUID gate is what stops an EMPTY id: `grep -F ""` matches every state file, and a
# state.json whose ids are "" would then satisfy the jq equality. (A bare 8-hex prefix is already
# refused by jq's full-string compare, so that shape is not what this arm guards.)
mkdir -p "$CFG/jobs/a0a0a0a0/tmp"
printf '{"sessionId":"","resumeSessionId":""}' > "$CFG/jobs/a0a0a0a0/state.json"
run_env "CLAUDE_CONFIG_DIR=$CFG" "[32] empty session_id vs a state.json whose ids are empty → BLOCK (full UUID required)" \
  "$(jq -nc --arg c "$WT" --arg f "$CFG/jobs/a0a0a0a0/tmp/x.txt" '{session_id:"",cwd:$c,tool_input:{file_path:$f}}')" deny
# [33] the deny names what was RESOLVED, not the rule. The 2026-09-25 false deny promised
# "$CLAUDE_JOB_DIR" — a variable the guard never reads — and so hid an empty resolution.
_deny_text() { printf '%s' "$1" | env "CLAUDE_CONFIG_DIR=$CFG" "$HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null; }
R1=$(_deny_text "$(_p "/home/dhx/repos/hooks/dhx/x.sh" "$ROT_LIVE")")
R2=$(_deny_text "$(_p "/home/dhx/repos/hooks/dhx/x.sh" "eeee1111-0000-4000-8000-000000000000")")
REAL_ROT=$(realpath -e -- "$CFG/jobs/b1b1b1b1")
if [[ "$R1" == *"session_id=9999aaaa"*": $REAL_ROT."* && "$R2" == *"session_id=eeee1111"*": none."* && "$R1$R2" != *'CLAUDE_JOB_DIR'* ]]; then
  echo "OK   [33] deny text names the resolved job dir (rotated → its dir; no job → none), never \$CLAUDE_JOB_DIR"; PASS=$((PASS+1))
else
  echo "FAIL [33] deny text does not name the resolution (R1=$R1 | R2=$R2)"; FAIL=$((FAIL+1))
fi

# --- [34]-[44]: FORK-LINEAGE fallback (2026-09-25, /dhx:hooks modify, operator steer) — the window
# after /branch or rewind, before CC's state classifier records the new id: stdin carries the new
# id S, state.json still names the old one L. Captured live: the next Write was denied, and on a
# `blocked` job the whole next turn was (HP-066). Admitted iff $CLAUDE_JOB_DIR is a direct child of
# <config>/jobs with a regular state.json AND its live id L is a `forkedFrom` parent in S's OWN
# transcript. The projects root is a symlink, as on this host (CCS shared root).
mkdir -p "$FIX/shared-projects/-wt-slug" "$CFG/jobs/10101010/tmp" "$CFG/jobs/20202020/tmp" "$CFG/jobs/30303030/tmp"
ln -s "$FIX/shared-projects" "$CFG/projects"
LIN_L='10101010-0000-4000-8000-000000000000'; LIN_S='5e5e5e5e-0000-4000-8000-000000000000'
OTH_L='20202020-0000-4000-8000-000000000000'; GP='6a6a6a6a-0000-4000-8000-000000000000'
_state "$CFG/jobs/10101010" "$LIN_L" "$LIN_L"
_state "$CFG/jobs/20202020" "$OTH_L" "$OTH_L"
TR="$FIX/shared-projects/-wt-slug/$LIN_S.jsonl"
_fork() { printf '{"type":"user","sessionId":"%s","forkedFrom":{"sessionId":"%s","messageUuid":"m"}}\n' "$LIN_S" "$1"; }
{ printf '{"type":"attachment","sessionId":"%s","forkedFrom":null}\n' "$LIN_S"; _fork "$GP"; _fork "$LIN_L"; } > "$TR"
_pl() { jq -nc --arg c "$WT" --arg f "$1" --arg s "$2" --arg t "$3" '{session_id:$s,transcript_path:$t,cwd:$c,tool_input:{file_path:$f}}'; }
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[34] /branch before the classifier: job's live id is a fork parent (grandparent marker first) → allow" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")" allow
NEST_S='7c7c7c7c-0000-4000-8000-000000000000'
printf '{"type":"user","sessionId":"%s","forkedFrom":null}\n' "$NEST_S" > "$FIX/shared-projects/-wt-slug/$NEST_S.jsonl"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[35] inherited CLAUDE_JOB_DIR, no fork lineage (nested claude) → BLOCK" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$NEST_S" "$CFG/projects/-wt-slug/$NEST_S.jsonl")" deny
X_S='8d8d8d8d-0000-4000-8000-000000000000'
printf '{"type":"user","sessionId":"%s","forkedFrom":{"sessionId":"%s","messageUuid":"m"}}\n' "$X_S" "$OTH_L" > "$FIX/shared-projects/-wt-slug/$X_S.jsonl"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[36] fork parent is ANOTHER job's live id → its dir BLOCK (lineage names a conversation, not a job)" \
  "$(_pl "$CFG/jobs/20202020/tmp/x.txt" "$X_S" "$CFG/projects/-wt-slug/$X_S.jsonl")" deny
_state "$FIX/outside" "$LIN_L" "$LIN_L"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$FIX/outside" "[37] CLAUDE_JOB_DIR outside <config>/jobs, lineage valid → BLOCK" \
  "$(_pl "$FIX/outside/x.txt" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")" deny
OWN_S='9e9e9e9e-0000-4000-8000-000000000000'
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[38] transcript_path names ANOTHER session's transcript → BLOCK" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$OWN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")" deny
cp "$TR" "$TFIX/$OWN_S.jsonl"; ln -s "$TFIX/$OWN_S.jsonl" "$FIX/shared-projects/-wt-slug/$OWN_S.jsonl"
_fx '[39]' -L "$FIX/shared-projects/-wt-slug/$OWN_S.jsonl" -a -s "$TFIX/$OWN_S.jsonl"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[39] transcript symlinked in from outside <config>/projects → BLOCK" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$OWN_S" "$CFG/projects/-wt-slug/$OWN_S.jsonl")" deny
mv "$CFG/jobs/30303030" "$FIX/j3"; mkdir -p "$CFG/jobs/30303030/tmp"; _state "$FIX/j3" "$LIN_L" "$LIN_L"
ln -s "$FIX/j3/state.json" "$CFG/jobs/30303030/state.json"
_fx '[40]' -L "$CFG/jobs/30303030/state.json" -a -s "$FIX/j3/state.json"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/30303030" "[40] job dir's state.json is a symlink → BLOCK" \
  "$(_pl "$CFG/jobs/30303030/tmp/x.txt" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")" deny
mkdir -p "$CFG/jobs/40404040/tmp"; printf '{"sessionId":"","resumeSessionId":""}' > "$CFG/jobs/40404040/state.json"
E_S='4f4f4f4f-0000-4000-8000-000000000000'
printf '{"type":"user","sessionId":"%s","forkedFrom":{"sessionId":"","messageUuid":"m"}}\n' "$E_S" > "$FIX/shared-projects/-wt-slug/$E_S.jsonl"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/40404040" "[41] empty live id vs an empty forkedFrom parent → BLOCK (full UUID required)" \
  "$(_pl "$CFG/jobs/40404040/tmp/x.txt" "$E_S" "$CFG/projects/-wt-slug/$E_S.jsonl")" deny
# [43] the lineage must be a RECORD's own top-level `forkedFrom`. A tool result can carry a
# structured object, so the same bytes nested inside a record — whose own forkedFrom is null —
# must not admit (found by the close-gate review, 2026-09-25: a raw fixed-string grep matched it).
NEST2_S='3a3a3a3a-0000-4000-8000-000000000000'
printf '{"type":"user","sessionId":"%s","forkedFrom":null,"toolUseResult":{"data":{"forkedFrom":{"sessionId":"%s","messageUuid":"m"}}}}\n' "$NEST2_S" "$LIN_L" > "$FIX/shared-projects/-wt-slug/$NEST2_S.jsonl"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[43] forkedFrom nested inside a record, not the record's own → BLOCK" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$NEST2_S" "$CFG/projects/-wt-slug/$NEST2_S.jsonl")" deny
# [44] a hit in a LARGE transcript still admits. The check reads grep's output from a process
# substitution: piped instead, jq's `any` exits at the first hit, grep takes SIGPIPE, and pipefail
# turns the hit into a failure — measured 5/5 denies at 1,000 lines (360 KB) with the pipe form.
# 2,000 lines keeps grep writing well past the 64 KB pipe buffer; awk builds it in milliseconds.
BIG_S='2b2b2b2b-0000-4000-8000-000000000000'
awk -v s="$BIG_S" -v l="$LIN_L" 'BEGIN{p=sprintf("%0200d",0); for(i=0;i<2000;i++) printf "{\"type\":\"user\",\"sessionId\":\"%s\",\"forkedFrom\":{\"sessionId\":\"%s\",\"messageUuid\":\"%d\"},\"pad\":\"%s\"}\n", s, l, i, p}' \
  > "$FIX/shared-projects/-wt-slug/$BIG_S.jsonl"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[44] lineage hit in a 2,000-line transcript → allow (no SIGPIPE false deny)" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$BIG_S" "$CFG/projects/-wt-slug/$BIG_S.jsonl")" allow
# [42] a deny after the fallback ran names ITS result, so a `none` here reads as "no job's recorded
# id is a fork parent", not as a lookup that was skipped. The live-id clause keeps its old shape.
_deny_env() { printf '%s' "$2" | env "CLAUDE_CONFIG_DIR=$CFG" "CLAUDE_JOB_DIR=$1" "$HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null; }
REAL_LIN=$(realpath -e -- "$CFG/jobs/10101010")
R3=$(_deny_env "$CFG/jobs/10101010" "$(_pl "/home/dhx/repos/hooks/dhx/x.sh" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")")
R4=$(_deny_env "$CFG/jobs/10101010" "$(_pl "/home/dhx/repos/hooks/dhx/x.sh" "$NEST_S" "$CFG/projects/-wt-slug/$NEST_S.jsonl")")
if [[ "$R3" == *"(live id): none; fork lineage: $REAL_LIN."* && "$R4" == *"(live id): none; fork lineage: none."* && "$R3$R4" != *'CLAUDE_JOB_DIR'* ]]; then
  echo "OK   [42] deny text names the fork-lineage result when the fallback ran (dir / none)"; PASS=$((PASS+1))
else
  echo "FAIL [42] deny text does not name the fork-lineage result (R3=$R3 | R4=$R4)"; FAIL=$((FAIL+1))
fi

# --- [45]-[52]: RESOLVED in-worktree test (2026-09-25, /dhx:hooks modify, operator steer) ---
# The allow used to be lexical. Measured on CC 2.1.282 through a headless print-mode session with the guard
# loaded: Write and Edit via `<wt>/link/…` (link -> the repo) changed the main checkout; an Edit of a
# final-component symlink wrote through it. Every BLOCK arm here reds against the lexical guard.
# Fixture repo under $FIX (not /tmp), so no arm can pass on the /tmp rule.
LR="$FIX/lr"; LW="$LR/.claude/worktrees/w1"
mkdir -p "$LW/sub" && : > "$LR/main.txt"
ln -s "$LR" "$LW/out"; ln -s "$LR/main.txt" "$LW/fl.txt"; ln -s sub "$LW/in"
[[ -L "$LW/out" && -L "$LW/fl.txt" && -L "$LW/in" && -f "$LR/main.txt" ]] \
  || { echo "FAIL fixture setup for [45]-[52]: symlinks under $LW did not build"; exit 1; }
_lx() { jq -nc --arg c "$1" --arg f "$2" '{cwd:$c,tool_input:{file_path:$f}}'; }
run "[45] symlinked dir inside the worktree leads to the main checkout → BLOCK" "$(_lx "$LW" "$LW/out/main.txt")" deny
run "[46] final-component symlink onto a main-checkout file → BLOCK" "$(_lx "$LW" "$LW/fl.txt")" deny
run "[47] symlink that stays inside the worktree → allow" "$(_lx "$LW" "$LW/in/a.txt")" allow
run "[47b] plain in-worktree file, same fixture → allow" "$(_lx "$LW" "$LW/sub/a.txt")" allow
run "[48] relative path through the outward symlink → BLOCK" "$(_lx "$LW" "out/main.txt")" deny
# [49] CC collapses `..` before hooks run (stdin captured live 2026-09-25), so one arriving here means
# that normalization regressed; refuse it rather than resolve it physically, which can disagree with
# the lexical write CC makes (`<wt>/link/../../x` with link pointing deeper inside).
run "[49] '..' component, even one that normalizes inside → BLOCK" "$(_lx "$LW" "$LW/sub/../a.txt")" deny
run "[50] leading ~ expands to \$HOME, outside the worktree → BLOCK" "$(_lx "$LW" "~/x.txt")" deny
# [51] a worktree root that is itself a symlink onto the repo would make the whole checkout "inside".
LR2="$FIX/lr2"; mkdir -p "$LR2/.claude/worktrees"; : > "$LR2/main.txt"; ln -s "$LR2" "$LR2/.claude/worktrees/w2"
[[ -L "$LR2/.claude/worktrees/w2" ]] || { echo "FAIL fixture setup for [51]: $LR2/.claude/worktrees/w2 did not build"; exit 1; }
run "[51] worktree root is a symlink onto the repo → BLOCK" "$(_lx "$LR2/.claude/worktrees/w2" "$LR2/.claude/worktrees/w2/main.txt")" deny
# [52] the reason names the resolved target and drops the worktree-rooted-path advice for a symlink.
R5=$(printf '%s' "$(_lx "$LW" "$LW/out/main.txt")" | "$HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null)
REAL_LR=$(realpath -e -- "$LR")
if [[ "$R5" == *"goes through a symlink and resolves to $REAL_LR/main.txt"* && "$R5" == *"no spelling through it is allowed"* && "$R5" != *"use a worktree-rooted absolute path"* ]]; then
  echo "OK   [52] deny text names the symlink's real target and the right advice"; PASS=$((PASS+1))
else
  echo "FAIL [52] deny text does not name the symlink target (R5=$R5)"; FAIL=$((FAIL+1))
fi

# --- [53]-[59]: fallback LOG (2026-09-25, /dhx:hooks modify, operator steer) — one line per
# fork-lineage fallback run in <config>/dhx-state/write-guard-lineage.jsonl, so the fallback retires by
# observation: an admit proves CC still lags after /branch; a `none` names the check that stopped it.
# The log must never move a verdict: under `set -e` a failed log build or append must not exit 1
# (hook exit 1 does not block), and a FIFO at the log path must not hang the open.
LOG="$CFG/dhx-state/write-guard-lineage.jsonl"
_last() { tail -n 1 "$LOG" 2>/dev/null | jq -r "$1" 2>/dev/null; }
_n() { if [[ -f "$LOG" ]]; then wc -l < "$LOG"; else echo 0; fi; }
_logchk() { # $1 name, $2 lines before, $3 jq test on the last line
  if [[ $(( $(_n) - $2 )) -eq 1 && "$(_last "$3")" == true ]]; then echo "OK   $1"; PASS=$((PASS+1));
  else echo "FAIL $1 (lines added=$(( $(_n) - $2 )) last=$(tail -n 1 "$LOG" 2>/dev/null))"; FAIL=$((FAIL+1)); fi; }
N0=$(_n)
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010 AI_AGENT=claude-code_9-9-9_agent" "[53a] fallback admit still allows" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")" allow
_logchk "[53] an admit logs one line: outcome admit, step ok, the live id, target in job, cc from AI_AGENT" "$N0" \
  '.outcome == "admit" and .step == "ok" and .live_id == "'"$LIN_L"'" and .target_in_job == true and .cc == "claude-code_9-9-9_agent" and .session_id == "'"$LIN_S"'"'
N0=$(_n)
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[54a] fallback with no fork parent still denies" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$NEST_S" "$CFG/projects/-wt-slug/$NEST_S.jsonl")" deny
_logchk "[54] a clean miss logs outcome none, step no-fork-parent" "$N0" '.outcome == "none" and .step == "no-fork-parent"'
BAD_S='1c1c1c1c-0000-4000-8000-000000000000'
printf '{"type":"user","sessionId":"%s","forkedFrom":{"sessionId":"%s","messageUuid":"m"\n' "$BAD_S" "$LIN_L" > "$FIX/shared-projects/-wt-slug/$BAD_S.jsonl"
_fx '[55]' -s "$FIX/shared-projects/-wt-slug/$BAD_S.jsonl"
N0=$(_n)
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[55a] malformed candidate line → BLOCK" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$BAD_S" "$CFG/projects/-wt-slug/$BAD_S.jsonl")" deny
_logchk "[55] a candidate that does not parse logs step transcript-parse, not no-fork-parent" "$N0" '.outcome == "none" and .step == "transcript-parse"'
# [56] a FIFO at the log path: `|| true` catches errors, not a blocked open. Bounded by timeout 5.
mkfifo "$FIX/fifo.jsonl"
_fx '[56]' -p "$FIX/fifo.jsonl"
_T5=$(probe_scaled 5)
code=0; out=$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl" \
  | timeout "$_T5" env "CLAUDE_CONFIG_DIR=$CFG" "CLAUDE_JOB_DIR=$CFG/jobs/10101010" "DHX_WRITE_GUARD_LINEAGE_LOG=$FIX/fifo.jsonl" "$HOOK" 2>/dev/null) || code=$?
if [[ "$code" == 0 && -z "$out" ]]; then echo "OK   [56] FIFO at the log path: no hang, admit unchanged"; PASS=$((PASS+1));
else echo "FAIL [56] FIFO at the log path (exit=$code out=$out; 124 = hung past ${_T5}s)"; FAIL=$((FAIL+1)); fi
# [57] the log's jq build fails (a jq shim that fails only on it): the verdicts must not move — an
# admit stays allow, and a deny still emits its JSON with exit 0 rather than a fail-open exit 1.
# A literal PATH: run_env word-splits its env string, and this host's PATH carries Windows dirs with spaces.
mkdir -p "$FIX/jqfail"; RJQ=$(command -v jq)
printf '#!/bin/bash\n[[ "$*" == *target_in_job* ]] && exit 3\nexec %q "$@"\n' "$RJQ" > "$FIX/jqfail/jq"; chmod +x "$FIX/jqfail/jq"
_fx '[57]' -x "$FIX/jqfail/jq"
N0=$(_n)
run_env "PATH=$FIX/jqfail:/usr/bin:/bin CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[57a] log build fails → admit still allows" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$LIN_S" "$CFG/projects/-wt-slug/$LIN_S.jsonl")" allow
run_env "PATH=$FIX/jqfail:/usr/bin:/bin CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010" "[57b] log build fails → deny still denies (no fail-open exit 1)" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$NEST_S" "$CFG/projects/-wt-slug/$NEST_S.jsonl")" deny
if [[ $(_n) -eq $N0 ]]; then echo "OK   [57] a failed log build writes nothing"; PASS=$((PASS+1));
else echo "FAIL [57] a failed log build still wrote a line"; FAIL=$((FAIL+1)); fi
# [58] the main lookup (state.json names the session) never reaches the fallback, so logs nothing.
N0=$(_n)
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/abcd1234" "[58a] live id in state.json → allow" \
  "$(_p "$CFG/jobs/abcd1234/tmp/x.txt" "$SID")" allow
if [[ $(_n) -eq $N0 ]]; then echo "OK   [58] the main lookup writes no log line"; PASS=$((PASS+1));
else echo "FAIL [58] the main lookup wrote a log line"; FAIL=$((FAIL+1)); fi
# [59] an unwritable log dir: the deny is unchanged. (Skipped as root, where 555 does not bind.)
mkdir -p "$FIX/rolog"; chmod 555 "$FIX/rolog"
run_env "CLAUDE_CONFIG_DIR=$CFG CLAUDE_JOB_DIR=$CFG/jobs/10101010 DHX_WRITE_GUARD_LINEAGE_LOG=$FIX/rolog/sub/l.jsonl" "[59] unwritable log dir → deny unchanged" \
  "$(_pl "$CFG/jobs/10101010/tmp/x.txt" "$NEST_S" "$CFG/projects/-wt-slug/$NEST_S.jsonl")" deny
chmod 755 "$FIX/rolog"

# [60] (2026-10-07) a PLAIN out-of-worktree target named `x<LF>` is not labelled a symlink. The
# reason-builder compared REAL (read `-z`, byte-exact) with a `$(realpath -m -s …)` capture that
# stripped the trailing newline, so the two differed and the deny said "goes through a symlink"
# with the symlink advice. Verdict unaffected (message only). Red on cf1e976f; [52] is the control.
R60=$(printf '%s' "$(_lx "$LW" "$LR/x"$'\n')" | "$HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.permissionDecisionReason // ""' 2>/dev/null)
if [[ -n "$R60" && "$R60" != *"goes through a symlink"* && "$R60" == *"use a worktree-rooted absolute path"* ]]; then
  echo "OK   [60] plain <x><LF> target: deny text has no symlink label and keeps the worktree-path advice"; PASS=$((PASS+1))
else
  echo "FAIL [60] plain <x><LF> target mislabelled or not denied (R60=$R60)"; FAIL=$((FAIL+1))
fi

echo ""
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
