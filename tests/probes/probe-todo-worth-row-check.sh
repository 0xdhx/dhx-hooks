#!/usr/bin/env bash
# probe-todo-worth-row-check.sh
#
# Regression probe for dhx/dhx-todo-worth-row-check.sh (PostToolUse Write|Edit|MultiEdit).
#
# Invariants:
#   F1-F4  FIRES (rc 0; stderr ⚠ advisory; stdout JSON hookSpecificOutput.hookEventName
#          PostToolUse with additionalContext naming the todo, worth-bar.md § The row and the
#          real-evidence demand) on a rowless, unfiled top-level .planning/todos/pending/*.md
#          in a repo running skills leaf 14 — dispatcher shape (executable leaf), framework
#          shape (.pre-commit-config.yaml registering worth-verdict-rows-gate), an Edit
#          payload, and with the session cwd in a repo WITHOUT the leaf (the repo is the
#          written file's, never the cwd's).
#   S*     SILENT (rc 0, both channels empty), each beside a control C* that changes ONE
#          thing and fires — so every silent arm is proven able to fire:
#            a  the todo has `## Worth`                 (C: same todo, heading only inside a fence)
#            b  repo without leaf 14 / non-executable leaf / framework repo not registering it
#                                                        (C: F1/F2 — same todo, leaf installed)
#            c  completed/, pending/<sub>/, .planning/backlog/, a non-.md, a nested
#               non-toplevel .planning/                  (C: F1 — same bytes at pending/x.md)
#            d  the todo is already filed at HEAD (pending/ or completed/)
#                                                        (C: same file before the commit)
#            e  cwd in the leaf-14 repo, file in a repo without it
#            f  a `<x>.md<LF>` path (byte-exact parse)  (C: `<x>.md`)
#   P      FAST PATH: a payload naming no pending todo runs no jq and no git (PATH-stub call
#          log), while a pending-todo payload does (control); malformed JSON exits 0 silent.
#
# Backs: docs/decisions.md 2026-11-24 todo worth-row write-time advisory row + skills brief
# .planning/backlog/2026-11-24-gsd-native-todo-writers-lack-the-worth-row-leaf-14-requires.md.
#
# Run: bash tests/probes/probe-todo-worth-row-check.sh
#      DHX_PROBE_HOOK=<path> bash tests/probes/probe-todo-worth-row-check.sh   (drive a mutant)
#
# SAFE_FOR_LIVE: yes  (every fixture repo is `git init` under one trap-cleaned mktemp root and
#                      committed to only after its toplevel is proven to be that dir; the hook
#                      runs with synthetic stdin; no live repo, config or cache is read or written)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${DHX_PROBE_HOOK:-$REPO/dhx/dhx-todo-worth-row-check.sh}"
[[ -r "$HOOK" ]] || { echo "FAIL hook not readable: $HOOK"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP jq not on PATH"; exit 0; }

# A pre-commit hook exports GIT_DIR/GIT_INDEX_FILE; left set, fixture git calls would hit the
# real repo.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

ROOT=$(mktemp -d)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT
ROOT=$(cd "$ROOT" && pwd -P)
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: cannot resolve the mktemp root"; exit 1; }

PASS=0; FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL $1"; FAIL=$((FAIL+1)); }
LF=$'\n'
LEAF_REL=scripts/hooks/pre-commit.d/14-worth-verdict-rows.sh

# mkrepo <dir> <dispatcher|framework|framework-unregistered|noexec|none>: a git repo at <dir>
# (created here, in the probe's own shell — never via $( )) carrying the requested leaf-14 shape.
mkrepo() {
  local _mr_d="$1" _mr_k="$2"
  mkdir -p "$_mr_d/.planning/todos/pending" "$_mr_d/.planning/todos/completed" \
           "$_mr_d/.planning/backlog" "$_mr_d/scripts/hooks/pre-commit.d" \
    || { echo "FAIL fixture setup: mkdir under $_mr_d"; exit 1; }
  git -C "$_mr_d" init -q || { echo "FAIL fixture setup: git init $_mr_d"; exit 1; }
  [[ "$(git -C "$_mr_d" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$_mr_d" && pwd -P)" ]] \
    || { echo "FAIL fixture setup: $_mr_d is not its own git toplevel"; exit 1; }
  git -C "$_mr_d" config user.email probe@probe; git -C "$_mr_d" config user.name probe
  case "$_mr_k" in
    dispatcher|framework|framework-unregistered|noexec)
      printf '#!/usr/bin/env bash\nexit 0\n' > "$_mr_d/$LEAF_REL" || { echo "FAIL fixture setup: leaf"; exit 1; } ;;
  esac
  case "$_mr_k" in
    dispatcher|framework|framework-unregistered) chmod +x "$_mr_d/$LEAF_REL" ;;
    noexec) chmod -x "$_mr_d/$LEAF_REL" ;;
  esac
  case "$_mr_k" in
    framework) printf 'repos:\n- repo: local\n  hooks:\n  - id: backlog-strict-yaml-gate\n    entry: x\n  - id: worth-verdict-rows-gate\n    entry: %s\n' "$LEAF_REL" > "$_mr_d/.pre-commit-config.yaml" ;;
    framework-unregistered) printf 'repos:\n- repo: local\n  hooks:\n  - id: backlog-strict-yaml-gate\n    entry: x\n' > "$_mr_d/.pre-commit-config.yaml" ;;
  esac
  printf 'seed\n' > "$_mr_d/README.md"
  if ! { git -C "$_mr_d" add -A && git -C "$_mr_d" commit -q -m init; }; then
    echo "FAIL fixture setup: initial commit in $_mr_d"; exit 1
  fi
}

ROWLESS=$'---\ncreated: 2026-11-24T00:00:00.000Z\ntitle: "x"\narea: general\n---\n\n## Problem\n\nSomething.\n\n## Solution\n\nTBD\n'
WITH_WORTH="$ROWLESS"$'\n## Worth\n\n```worth\nW1 x as of r@no-commit\nverdict: unsure\n```\n'
FENCED_WORTH="$ROWLESS"$'\n```markdown\n## Worth\n```\n'

# run_hook <file_path> [tool_name] [cwd] [extra env…]: sets RC, OUT, ERR. Payload JSON-encodes the
# path with jq so a trailing LF survives as \n.
run_hook() {
  local _rh_p="$1" _rh_t="${2:-Write}" _rh_c="${3:-$ROOT}" _rh_payload
  _rh_payload=$(jq -cn --arg p "$_rh_p" --arg t "$_rh_t" \
    '{session_id:"probe",hook_event_name:"PostToolUse",tool_name:$t,tool_input:{file_path:$p,content:"x"},tool_response:{success:true}}')
  ( cd "$_rh_c" && env "${@:4}" bash "$HOOK" <<<"$_rh_payload" >"$ROOT/.out" 2>"$ROOT/.err" ); RC=$?
  OUT=$(<"$ROOT/.out"); ERR=$(<"$ROOT/.err")
}
fired() {   # fired <label> <basename>
  local why=""
  [[ "$RC" == 0 ]] || why+=" rc=$RC"
  [[ "$ERR" == *"⚠ worth-row: $2 has no '## Worth' section"* ]] || why+=" stderr-headline"
  printf '%s' "$OUT" | jq -e '.hookSpecificOutput.hookEventName == "PostToolUse"' >/dev/null 2>&1 || why+=" stdout-envelope"
  local ctx; ctx=$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext // ""' 2>/dev/null)
  [[ "$ctx" == *"$2"* ]] || why+=" ctx-basename"
  [[ "$ctx" == *"worth-bar.md"* && "$ctx" == *"§ The row"* ]] || why+=" ctx-worth-bar-pointer"
  [[ "$ctx" == *"REAL evidence"* && "$ctx" == *"not a placeholder"* ]] || why+=" ctx-evidence-demand"
  [[ "$ctx" == *"leaf 14"* ]] || why+=" ctx-leaf"
  if [[ -z "$why" ]]; then ok "$1"; else bad "$1 — missing:$why (rc=$RC err='${ERR:0:120}' out='${OUT:0:120}')"; fi
}
silent() {  # silent <label>
  if [[ "$RC" == 0 && -z "$OUT" && -z "$ERR" ]]; then ok "$1"; else bad "$1 — expected silent rc 0, got rc=$RC err='${ERR:0:120}' out='${OUT:0:120}'"; fi
}

D="$ROOT/disp"; mkrepo "$D" dispatcher
F="$ROOT/fw";   mkrepo "$F" framework
N="$ROOT/none"; mkrepo "$N" none
X="$ROOT/noexec"; mkrepo "$X" noexec
U="$ROOT/fwunreg"; mkrepo "$U" framework-unregistered

# --- F: fires ---------------------------------------------------------------------------------
T1="$D/.planning/todos/pending/2026-11-24-add-todo-shape.md"; printf '%s' "$ROWLESS" > "$T1"
run_hook "$T1"; fired "F1 dispatcher repo: rowless new pending todo (Write) fires" "2026-11-24-add-todo-shape.md"
T2="$F/.planning/todos/pending/2026-11-24-add-todo-shape.md"; printf '%s' "$ROWLESS" > "$T2"
run_hook "$T2"; fired "F2 framework repo registering worth-verdict-rows-gate: fires" "2026-11-24-add-todo-shape.md"
run_hook "$T1" Edit; fired "F3 Edit payload on the same unfiled rowless todo fires" "2026-11-24-add-todo-shape.md"
run_hook "$T1" Write "$N"; fired "F4 cwd in a repo without leaf 14, file in a leaf-14 repo: fires (file's repo decides)" "2026-11-24-add-todo-shape.md"

# --- S-a: has `## Worth` ------------------------------------------------------------------------
Ta="$D/.planning/todos/pending/2026-11-24-has-worth.md"; printf '%s' "$WITH_WORTH" > "$Ta"
run_hook "$Ta"; silent "Sa todo with a '## Worth' section: silent"
printf '%s' "$WITH_WORTH" | sed 's/\r$//' > "$Ta.crlf.tmp" && sed 's/$/\r/' "$Ta.crlf.tmp" > "$Ta" && rm -f "$Ta.crlf.tmp"
run_hook "$Ta"; silent "Sa2 CRLF todo with '## Worth': silent"
printf '%s' "$FENCED_WORTH" > "$Ta"
run_hook "$Ta"; fired "Ca control: '## Worth' only inside a code fence (leaf 14 ignores it) fires" "2026-11-24-has-worth.md"
printf '%s' "$ROWLESS" > "$Ta"
run_hook "$Ta" Edit; fired "Ca2 control: Edit that removed the section (file on disk lacks it) fires" "2026-11-24-has-worth.md"

# --- S-b: repo without leaf 14 --------------------------------------------------------------------
for spec in "N:none" "X:noexec" "U:fwunreg"; do
  var=${spec%%:*}; name=${spec#*:}; dir=${!var}
  t="$dir/.planning/todos/pending/2026-11-24-add-todo-shape.md"; printf '%s' "$ROWLESS" > "$t"
  run_hook "$t"; silent "Sb repo '$name' (no runnable leaf 14): same rowless todo is silent (control F1/F2)"
done

# --- S-c: other paths in the leaf-14 repo, same bytes as F1 ---------------------------------------
mkdir -p "$D/.planning/todos/pending/sub" "$D/nested/.planning/todos/pending" \
  || { echo "FAIL fixture setup: mkdir path-gate dirs"; exit 1; }
for rel in .planning/todos/completed/2026-11-24-c.md .planning/todos/pending/sub/2026-11-24-c.md \
           .planning/backlog/2026-11-24-c.md .planning/todos/pending/2026-11-24-c.txt \
           nested/.planning/todos/pending/2026-11-24-c.md; do
  printf '%s' "$ROWLESS" > "$D/$rel"
  run_hook "$D/$rel"; silent "Sc path '$rel': silent (control F1, same bytes at pending/<x>.md)"
done

# --- S-d: already filed at HEAD ------------------------------------------------------------------
Td="$D/.planning/todos/pending/2026-11-24-filed.md"; printf '%s' "$ROWLESS" > "$Td"
run_hook "$Td"; fired "Cd control: before it is committed the todo fires" "2026-11-24-filed.md"
if ! { git -C "$D" add -- "$Td" && git -C "$D" commit -q -m filed -- "$Td"; }; then echo "FAIL fixture setup: commit filed todo"; exit 1; fi
printf '\nmore\n' >> "$Td"
run_hook "$Td" Edit; silent "Sd todo filed at HEAD (pending/), then edited: silent (leaf 14 judges added items only)"
Tc="$D/.planning/todos/completed/2026-11-24-done-before.md"; printf '%s' "$ROWLESS" > "$Tc"
if ! { git -C "$D" add -- "$Tc" && git -C "$D" commit -q -m completed -- "$Tc"; }; then echo "FAIL fixture setup: commit completed todo"; exit 1; fi
Tr="$D/.planning/todos/pending/2026-11-24-done-before.md"; printf '%s' "$ROWLESS" > "$Tr"
run_hook "$Tr"; silent "Sd2 basename filed under completed/ at HEAD (a reopen): silent"

# --- S-e: cwd in the leaf repo, file in a repo without it -----------------------------------------
Te="$N/.planning/todos/pending/2026-11-24-add-todo-shape.md"
run_hook "$Te" Write "$D"; silent "Se cwd in a leaf-14 repo, file in a repo without it: silent (control F4)"

# --- S-f: byte-exact path -------------------------------------------------------------------------
Tf="$D/.planning/todos/pending/2026-11-24-lf.md"; printf '%s' "$ROWLESS" > "$Tf"; printf '%s' "$ROWLESS" > "$Tf$LF"
run_hook "$Tf$LF"; silent "Sf path '<x>.md<LF>' is not '<x>.md': silent"
run_hook "$Tf"; fired "Cf control: '<x>.md' itself fires" "2026-11-24-lf.md"

# --- P: fast path -----------------------------------------------------------------------------------
STUB="$ROOT/stub"; mkdir -p "$STUB" || { echo "FAIL fixture setup: mkdir stub dir"; exit 1; }
REAL_JQ=$(command -v jq); REAL_GIT=$(command -v git)
printf '#!/usr/bin/env bash\necho jq >> "%s/calls"\nexec "%s" "$@"\n' "$ROOT" "$REAL_JQ" > "$STUB/jq"
printf '#!/usr/bin/env bash\necho git >> "%s/calls"\nexec "%s" "$@"\n' "$ROOT" "$REAL_GIT" > "$STUB/git"
chmod +x "$STUB/jq" "$STUB/git"
: > "$ROOT/calls"
run_hook "$D/src/app.py" Write "$ROOT" PATH="$STUB:$PATH"
n_unrel=$(wc -l < "$ROOT/calls")
: > "$ROOT/calls"
run_hook "$T1" Write "$ROOT" PATH="$STUB:$PATH"
n_todo=$(wc -l < "$ROOT/calls")
if [[ "$n_unrel" == 0 && "$n_todo" -ge 2 ]]; then
  ok "P unrelated path runs no jq/git (0 calls); control: pending todo ran $n_todo"
else
  bad "P fast path — unrelated=$n_unrel calls (want 0), pending todo=$n_todo (want >=2: proves the log records)"
fi
( cd "$ROOT" && printf 'not json todos pending' | bash "$HOOK" >"$ROOT/.out" 2>"$ROOT/.err" ); RC=$?
OUT=$(<"$ROOT/.out"); ERR=$(<"$ROOT/.err")
silent "P2 malformed JSON mentioning todos/pending: rc 0 silent"

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" == 0 ]]
