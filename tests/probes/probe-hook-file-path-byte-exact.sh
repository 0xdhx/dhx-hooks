#!/usr/bin/env bash
# probe-hook-file-path-byte-exact.sh
#
# Backs the docs/decisions.md 2026-10-07 file_path newline row (backlog brief
# 2026-10-07-hook-file-path-newline-strip-siblings). `$(jq -r '.tool_input.file_path …')`
# drops trailing newlines, so a hook handed a DISTINCT file named `<name><LF>` judged
# `<name>` instead. Each hook below now reads file_path from one NUL-framed `jq -j`
# parse (and any parent dir / repo root without a `$( )` strip). Per hook, a distinct
# `<name><LF>` target is driven next to a positive control on `<name>`:
#
#   poll-guard          `t.output<LF>` is not a task output: no deny, no shared cooldown;
#                       a NUL in session_id is dropped, never escaped onto a literal `\0` id;
#                       stats.jsonl lines stay valid JSON for a path with `"` `\` TAB
#                       (2026-10-07 residuals row), the printf shape kept for others
#   memory-scope-guard  `new.md<LF>` is not a memory .md: no reminder
#   artifact-coverage   `r.md<LF>` is not observed; a repo root `ac<LF>` is not `ac`
#   assessed-guard      `01-CONTEXT.md<LF>` is not gated (and a NUL is still DROPPED)
#   backlog-vocab       `b.md<LF>` is not checked; a NUL REJECTS (no check)
#   source-write-flag   `x.py<LF>` is not a source write: no flag
#   context-gate        `01-CONTEXT.md<LF>` is not gated: no exit-2 block
#   roadmap gate        `ROADMAP.md<LF>` and `.planning<LF>/ROADMAP.md` are not the
#                       roadmap; a two-envelope stream never blocks
#   lint                no dhx/*.sh reads file_path through `$(… jq -r …)` again
#
# dhx-read-cache.sh and dhx-read-dedup.sh carry their own cases in probe-read-cache.sh
# and probe-read-dedup.sh. DHX_PROBE_HOOK_DIR overrides the hook dir (drive the
# dd4e67f1 copies to see the reds).
#
# Run: bash tests/probes/probe-hook-file-path-byte-exact.sh
#
# SAFE_FOR_LIVE: yes   (hook subshells with synthetic stdin against mktemp fixtures only:
#                       HOME, TMPDIR, POLL_GUARD_DIR and DHX_TOOLS all point into one
#                       trap-cleaned mktemp dir; fixture git repos are `git init` there and
#                       never committed to; no live repo, config or cache writes.)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
HD="${DHX_PROBE_HOOK_DIR:-$REPO/dhx}"

TMP="$(mktemp -d)"
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT
TMP=$(realpath "$TMP")
LF=$'\n'

PASS=0; FAIL=0
chk() { if [[ "$2" == "$3" ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1 — expected [$3] got [$2]"; FAIL=$((FAIL+1)); fi; }
js() { jq -cn --arg p "$1" '$p'; }    # JSON-encode a path: a trailing LF survives as \n
# env for every hook: nothing reaches the live HOME / TMPDIR
HENV=(HOME="$TMP/home" TMPDIR="$TMP/tmpdir" DHX_TOOLS="$TMP/tools")
mkdir -p "$TMP/home" "$TMP/tmpdir" "$TMP/tools"
runh() { # $1 hook basename, $2 payload, $3… extra env; sets R="rc|stdout" (an out-var, never
         # `$(runh …)`: the fixture-builder lint cannot see into the dynamic `env … bash`)
  local out rc
  out=$(env "${HENV[@]}" "${@:3}" bash "$HD/$1" <<<"$2" 2>/dev/null); rc=$?
  R="$rc|$out"
}

# Tool stubs: log argv NUL-separated, one invocation per file; exit 1 so an advisory fires.
cat > "$TMP/tools/artifact-coverage.cjs" <<'EOF'
const fs = require('fs'); const dir = process.env.STUB_LOG;
fs.writeFileSync(`${dir}/ac-${Date.now()}-${process.pid}`, process.argv.slice(2).join('\0'));
process.stderr.write('stub drift\n'); process.exit(1);
EOF
cat > "$TMP/tools/backlog-regen.cjs" <<'EOF'
const fs = require('fs'); const dir = process.env.STUB_LOG;
fs.writeFileSync(`${dir}/bv-${Date.now()}-${process.pid}`, process.argv.slice(2).join('\0'));
process.stderr.write('stub drift\n'); process.exit(1);
EOF
mkdir -p "$TMP/stub"; HENV+=(STUB_LOG="$TMP/stub")
stub_calls() { find "$TMP/stub" -type f -name "$1-*" | wc -l; }
stub_last_has() { # $1 prefix, $2 exact argv element → yes/no (callers reset first: one call)
  local -a fs=("$TMP/stub/$1-"*); local f=${fs[0]}
  [[ -f "$f" ]] || { echo no; return; }
  local -a a; mapfile -d '' -t a < "$f"
  local x; for x in "${a[@]}"; do [[ "$x" == "$2" ]] && { echo yes; return; }; done; echo no
}
stub_reset() { rm -f "$TMP/stub/"*; }

# --- poll-guard ---------------------------------------------------------------------------
PG=(POLL_GUARD_DIR="$TMP/pg" POLL_GUARD_NOW=1000000)
TOUT="$TMP/x/tasks/t.output"
pg() { local p; printf -v p '{"session_id":"pg1","tool_name":"Read","tool_input":{"file_path":%s}}' "$(js "$1")"
       runh dhx-poll-guard.sh "$p" "${PG[@]}"; }
pg "$TOUT"                                              # first read: state recorded
pg "$TOUT$LF"
chk "poll-guard: <t.output><LF> is not a task output (no deny, no shared cooldown)" "$R" "0|"
pg "$TOUT"; R=${R#*|}
chk "poll-guard: control — <t.output> re-read in cooldown is denied" \
    "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$R" 2>/dev/null)" "deny"
# session_id NUL policy is DROP, as the old `$( )`: an escape to `\0` made `s<NUL>x` and the
# literal `s\0x` one cooldown key (close review round 1) — each id's first read is its own.
pgs() { local p; printf -v p '{"session_id":%s,"tool_name":"Read","tool_input":{"file_path":%s}}' "$1" "$(js "$TOUT")"
        runh dhx-poll-guard.sh "$p" POLL_GUARD_DIR="$TMP/pgs" POLL_GUARD_NOW=1000000; }
pgs '"s\u0000x"'; pgs '"s\\0x"'
chk "poll-guard: session ids s<NUL>x and the literal s\\0x do not share a cooldown" "$R" "0|"
# stats.jsonl (2026-10-07): each line is built by jq. A raw printf wrote a path holding `"`, `\`
# or a control char unescaped — an invalid JSON line. Drive first_read, block, then allow (past
# the cooldown) on such a path: every line must parse and carry the path byte-exact (red on
# cf1e976f). The control pins the line SHAPE for an ordinary path: same fields, order and bytes
# as the printf form (characterization — green before and after, by design).
pgq() { local p; printf -v p '{"session_id":"pgq","tool_name":"Read","tool_input":{"file_path":%s}}' "$(js "$1")"
        runh dhx-poll-guard.sh "$p" POLL_GUARD_DIR="$2" POLL_GUARD_NOW="$3"; }
QP="$TMP/x/tasks/q\"b\\c"$'\t'"d.output"
pgq "$QP" "$TMP/pgq" 1000000; pgq "$QP" "$TMP/pgq" 1000000; pgq "$QP" "$TMP/pgq" 1000100
QS=$(jq -cR --arg p "$QP" 'fromjson? | select(.path == $p) | .event' "$TMP/pgq/stats.jsonl" 2>/dev/null | tr '\n' ',')
chk "poll-guard: stats lines for a path with \" \\ and TAB parse and carry it byte-exact" \
    "$(wc -l < "$TMP/pgq/stats.jsonl" 2>/dev/null | tr -d ' '):$QS" '3:"first_read","block","allow",'
QH=$(printf '%s' pgq | sha256sum | cut -c1-16)
pgq "$TOUT" "$TMP/pgc" 1000000; pgq "$TOUT" "$TMP/pgc" 1000000; pgq "$TOUT" "$TMP/pgc" 1000100
chk "poll-guard: control — an ordinary path's stats lines keep the printf shape byte-for-byte" \
    "$(cat "$TMP/pgc/stats.jsonl" 2>/dev/null)" \
    "{\"ts\":1000000,\"path\":\"$TOUT\",\"event\":\"first_read\",\"session\":\"$QH\"}
{\"ts\":1000000,\"path\":\"$TOUT\",\"event\":\"block\",\"cooldown\":15,\"block_count\":1,\"session\":\"$QH\"}
{\"ts\":1000100,\"path\":\"$TOUT\",\"event\":\"allow\",\"cooldown\":15,\"retry_gap\":100,\"block_count\":0,\"session\":\"$QH\"}"

# --- memory-scope-guard -------------------------------------------------------------------
MEM="$TMP/.ccs/instances/x/projects/p/memory"; mkdir -p "$MEM"
ms() { local p; printf -v p '{"tool_name":"Write","tool_input":{"file_path":%s,"content":"a note"}}' "$(js "$1")"
       runh dhx-memory-scope-guard.sh "$p"; }
ms "$MEM/new.md$LF"
chk "memory-scope-guard: <new.md><LF> is not a memory .md (silent)" "$R" "0|"
ms "$MEM/new.md"; R=${R#*|}
chk "memory-scope-guard: control — <new.md> birth gets the reminder" \
    "$(jq -r 'if .hookSpecificOutput.additionalContext then "context" else "none" end' <<<"$R" 2>/dev/null)" "context"

# --- artifact-coverage-check --------------------------------------------------------------
mkac() { mkdir -p "$1/.planning" "$1/reports"; git -C "$1" init -q; echo '{}' > "$1/.planning/artifact-coverage-cutover.json"; }
AC="$TMP/ac"; mkac "$AC"; printf 'x\n' > "$AC/reports/r.md"; printf 'y\n' > "$AC/reports/r.md$LF"
ac() { local p; printf -v p '{"session_id":"s","tool_name":"Write","tool_input":{"file_path":%s}}' "$(js "$1")"
       runh dhx-artifact-coverage-check.sh "$p"; }
stub_reset; ac "$AC/reports/r.md$LF"
chk "artifact-coverage: <r.md><LF> is not observed" "$(stub_calls ac)" "0"
stub_reset; ac "$AC/reports/r.md"
chk "artifact-coverage: control — <r.md> observed as reports/r.md" "$(stub_calls ac):$(stub_last_has ac reports/r.md)" "1:yes"
ACN="$TMP/ac$LF"; mkac "$ACN"; printf 'z\n' > "$ACN/reports/r.md"
stub_reset; ac "$ACN/reports/r.md"
chk "artifact-coverage: repo root <ac><LF> is passed byte-exact, not <ac>" \
    "$(stub_last_has ac "$ACN"):$(stub_last_has ac reports/r.md)" "yes:yes"

# --- assessed-guard -----------------------------------------------------------------------
PH="$TMP/.planning/phases/01-x"; mkdir -p "$PH"
printf '# ctx\n- [captured] a\n' > "$PH/01-CONTEXT.md"; printf '# ctx\n' > "$PH/01-CONTEXT.md$LF"
asg() { # $1 = file_path, already JSON-encoded; sets B = the hook's decision (none | block)
  local p; printf -v p '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":%s,"content":"# ctx\\n- [assessed] a\\n"}}' "$TMP/nocwd" "$1"
  runh dhx-assessed-guard.sh "$p"; local r=${R#*|}
  if [[ -z "$r" ]]; then B=none; else B=$(jq -r '.decision // "none"' <<<"$r" 2>/dev/null); fi
}
asg "$(js "$PH/01-CONTEXT.md$LF")"
chk "assessed-guard: <01-CONTEXT.md><LF> is not gated" "$B" "none"
asg "$(js "$PH/01-CONTEXT.md")"
chk "assessed-guard: control — <01-CONTEXT.md> self-mark blocks" "$B" "block"
asg "\"$PH/01-CONTEXT.md\\u0000\""
chk "assessed-guard: a NUL in file_path is DROPPED (still gated)" "$B" "block"

# --- backlog-vocab-check ------------------------------------------------------------------
BV="$TMP/bv"; mkdir -p "$BV/.planning/backlog"; git -C "$BV" init -q
printf -- '---\ntitle: a\n---\n' > "$BV/.planning/backlog/b.md"; printf 'n\n' > "$BV/.planning/backlog/b.md$LF"
bv() { local p; printf -v p '{"tool_name":"Write","tool_input":{"file_path":%s}}' "$1"; runh dhx-backlog-vocab-check.sh "$p"; }
stub_reset; bv "$(js "$BV/.planning/backlog/b.md$LF")"
chk "backlog-vocab: <b.md><LF> is not checked" "$(stub_calls bv)" "0"
stub_reset; bv "$(js "$BV/.planning/backlog/b.md")"
chk "backlog-vocab: control — <b.md> checked by its own path" \
    "$(stub_calls bv):$(stub_last_has bv "$BV/.planning/backlog/b.md")" "1:yes"
stub_reset; bv "\"$BV/.planning/backlog/b.md\\u0000\""
chk "backlog-vocab: a NUL in file_path REJECTS the parse (no check)" "$(stub_calls bv)" "0"

# --- source-write-flag --------------------------------------------------------------------
sw() { local p; printf -v p '{"session_id":"%s","tool_name":"Write","tool_input":{"file_path":%s}}' "$1" "$(js "$2")"
       runh dhx-source-write-flag.sh "$p"; }
sw swf1 "$TMP/src/x.py$LF"
chk "source-write-flag: <x.py><LF> is not a source write (no flag)" \
    "$([[ -e "$TMP/tmpdir/claude-source-dirty-swf1.flag" ]] && echo flag || echo none)" "none"
sw swf2 "$TMP/src/x.py"
chk "source-write-flag: control — <x.py> flags its own path (one NUL-prefixed record)" \
    "$(tr '\0' '|' < "$TMP/tmpdir/claude-source-dirty-swf2.flag" 2>/dev/null)" "|$TMP/src/x.py"

# --- context-gate -------------------------------------------------------------------------
CG_BODY='<decisions>\nnone\n</decisions>\n'                 # DHX-format, every other section missing
cg() { local p; printf -v p '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":%s,"content":"%s"}}' "$TMP" "$(js "$1")" "$CG_BODY"
       runh dhx-context-gate.sh "$p"; }
cg "$PH/01-CONTEXT.md$LF"
chk "context-gate: <01-CONTEXT.md><LF> is not gated (no block)" "${R%%|*}" "0"
cg "$PH/01-CONTEXT.md"
chk "context-gate: control — <01-CONTEXT.md> missing sections blocks (exit 2)" "${R%%|*}" "2"

# --- roadmap-verification-gate ------------------------------------------------------------
RM="$TMP/rm/.planning"; mkdir -p "$RM/phases/01-foo" "$TMP/rm/.planning$LF"
printf '# Roadmap\n- [ ] Phase 1: foo\n' > "$RM/ROADMAP.md"
rmg() { local p; printf -v p '{"tool_name":"Write","tool_input":{"file_path":%s,"content":"- [x] Phase 1: foo\\n"}}' "$(js "$1")"
        runh dhx-roadmap-verification-gate.sh "$p"; }
rmg "$RM/ROADMAP.md$LF"
chk "roadmap gate: <ROADMAP.md><LF> is not the roadmap (exit 0)" "${R%%|*}" "0"
rmg "$TMP/rm/.planning$LF/ROADMAP.md"
chk "roadmap gate: <.planning><LF>/ROADMAP.md does not borrow .planning/phases (exit 0)" "${R%%|*}" "0"
rmg "$RM/ROADMAP.md"
chk "roadmap gate: control — <ROADMAP.md> flip without VERIFICATION blocks (exit 2)" "${R%%|*}" "2"
ONE=$(printf '{"tool_name":"Write","tool_input":{"file_path":%s,"content":"- [x] Phase 1: foo\\n"}}' "$(js "$RM/ROADMAP.md")")
runh dhx-roadmap-verification-gate.sh "$ONE$LF$ONE"
chk "roadmap gate: a two-envelope stream never blocks (exit 0)" "${R%%|*}" "0"

# --- lint: the stripping extraction shape is gone from dhx/*.sh ---------------------------
# Any `$( … jq -r … .tool_input.file_path … )` on one line. Positive control first, so a
# pattern that stopped matching cannot pass as a clean tree.
LINT='\$\([^)]*jq -r[^)]*\.tool_input\.file_path'
SAMPLE="FILE_PATH=\$(echo \"\$INPUT\" | jq -r '.tool_input.file_path // empty')"
chk "lint: pattern matches the pre-fix shape (positive control)" \
    "$(grep -cE "$LINT" <<<"$SAMPLE")" "1"
HITS=$(grep -lE "$LINT" "$HD"/*.sh 2>/dev/null | sed "s#^$HD/##" | tr '\n' ' ')
chk "lint: no dhx/*.sh reads file_path through \$(jq -r …)" "${HITS:-none}" "none"

echo
echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
