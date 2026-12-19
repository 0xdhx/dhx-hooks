#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes
# probe-drift-dark-notice.sh — assertions for dhx/dhx-drift-dark-notice.sh, the SessionStart
# reader of the skills drift detector's durable "I am dark" markers.
#
# BACKS: docs/decisions.md 2026-10-01 drift-dark-notice row. Operator ruling 2026-10-01: the
# skills suite (tests/run.sh, via tests/lib/drift-dark-marker.sh) WRITES
# ${XDG_STATE_HOME:-$HOME/.local/state}/dhx-drift/*/STUCK; this leaf PRINTS it. The two halves
# meet only at that path and that file shape, so the arms below pin both from the reader side:
#   [a] no marker dir           -> silent, rc 0 (with a positive twin: same root, marker planted,
#                                  prints — so silence is the reader's, not a dead harness)
#   [b] one marker               -> its lines, verbatim, rc 0 (a finding never trips the
#                                  dispatcher's child-failure surface)
#   [c] 6-line marker            -> only the first 4
#   [d] two pool dirs            -> both printed, in glob order
#   [e] empty / unreadable / binary / CRLF / no trailing newline / no newline at all /
#       FIFO or dir named STUCK  -> never crash, never block, never leak control bytes; each
#                                  run beside a good marker that must still print
#   [f] PATH POSITIVE CONTROL    -> the root the reader globs is exactly the contract's:
#                                  XDG_STATE_HOME wins over HOME; unset or empty XDG falls back to
#                                  $HOME/.local/state; a STUCK at the wrong depth is not read
#   [g] suppression + dispatcher wiring (static)
#   [h] contract round-trip      -> a marker produced by the WRITER's own library prints
#                                  byte-for-byte (SKIP, named, when ~/repos/<skills-monorepo> is absent)
#   [i] --session (the dispatcher's form, design note F6 2026-11-21): a skills session (or a
#       lane sharing its git common dir) -> ONE line; another repo -> silent; a cwd git cannot
#       place, no cwd, or a skills repo git cannot place -> ONE line; two markers -> one line
#       with (+1 more markers); no marker -> silent; nothing written; and opsband's call (no
#       flag, no stdin) still prints every marker whole. git is a PATH shim answering from a
#       fixture map (never the real git); a call log proves the shim was reached.
# Every case points XDG_STATE_HOME (or HOME) at a mktemp root — the live ~/.local/state is never
# read or written.
#
# Run: bash tests/probes/probe-drift-dark-notice.sh

set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T10=$(probe_scaled 10)

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="${HOOK:-$REPO/dhx/dhx-drift-dark-notice.sh}"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
WRITER_LIB="${DHX_DRIFT_WRITER_LIB:-$HOME/repos/<skills-monorepo>/tests/lib/drift-dark-marker.sh}"
PASS=0; FAIL=0
ok()  { printf 'OK   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf 'FAIL %s\n     %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }

[[ -f "$HOOK" ]] || { echo "PROBE ERROR: hook not found at $HOOK"; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/probe-drift-dark.XXXXXX") || exit 1
[[ -n "$WORK" && -d "$WORK" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

# plant <state_root> <pool> <printf-format> [args...] — write <state_root>/dhx-drift/<pool>/STUCK.
plant() {
  local root=$1 pool=$2; shift 2
  mkdir -p "$root/dhx-drift/$pool" || return 1
  # shellcheck disable=SC2059
  printf "$@" > "$root/dhx-drift/$pool/STUCK" || return 1
  [[ -f "$root/dhx-drift/$pool/STUCK" ]]
}

# run_xdg <state_root> — the hook with XDG_STATE_HOME pointed at the fixture; HOME pointed at an
# empty dir so a reader that ignored XDG could not find a marker by accident. Sets OUT, ERR, RC.
EMPTY_HOME="$WORK/empty-home"
mkdir -p "$EMPTY_HOME" || { echo "FAIL fixture setup: mkdir $EMPTY_HOME"; exit 1; }
run_xdg() {
  OUT=$(HOME="$EMPTY_HOME" XDG_STATE_HOME="$1" timeout "$_T10" bash "$HOOK" < /dev/null 2>"$WORK/err")
  RC=$?
  ERR=$(cat "$WORK/err")
}

GOOD1='DRIFT DETECTOR DARK 3d in /fixture/skills: no live-armed full suite run since 2026-09-27 08:00Z (now: store promotion=shadow).'
GOOD2='  2 transition certificate(s) refused since then; newest: /fixture/pool/certificates/x.refused'
GOOD3='  Next: run bash tests/run.sh there and follow its drift: regenerate: lines; promoting a reviewed candidate clears this.'
EXPECT3="$GOOD1"$'\n'"$GOOD2"$'\n'"$GOOD3"

# --- [a] no dir -> silent rc 0, then the positive twin on the SAME root ----------------------
R="$WORK/a"
mkdir -p "$R" || { echo "FAIL fixture setup: mkdir $R"; exit 1; }
run_xdg "$R"
[[ -z "$OUT" && $RC -eq 0 && -z "$ERR" ]] && ok "[a] no dhx-drift dir -> silent, rc 0, no stderr" \
  || bad "[a] no dhx-drift dir" "rc=$RC out=[$OUT] err=[$ERR]"
mkdir -p "$R/dhx-drift/m-r" || { echo "FAIL fixture setup: mkdir $R/dhx-drift/m-r"; exit 1; }
run_xdg "$R"
[[ -z "$OUT" && $RC -eq 0 ]] && ok "[a] pool dir with no STUCK -> silent, rc 0" \
  || bad "[a] pool dir with no STUCK" "rc=$RC out=[$OUT]"
plant "$R" m-r '%s\n' "$GOOD1" || { echo "FAIL fixture setup: plant [a] twin"; exit 1; }
run_xdg "$R"
[[ "$OUT" == "$GOOD1" ]] && ok "[a] positive twin: same root + a marker -> printed (silence above was the reader's)" \
  || bad "[a] positive twin" "out=[$OUT]"

# --- [b] one marker -> verbatim, rc 0 ---------------------------------------------------------
R="$WORK/b"
plant "$R" 96f78edb3b63-498745ae0022 '%s\n%s\n%s\n' "$GOOD1" "$GOOD2" "$GOOD3" || { echo "FAIL fixture setup: plant [b]"; exit 1; }
run_xdg "$R"
[[ "$OUT" == "$EXPECT3" ]] && ok "[b] one 3-line marker -> its 3 lines verbatim" \
  || bad "[b] one marker verbatim" "out=[$OUT]"
[[ $RC -eq 0 && -z "$ERR" ]] && ok "[b] a finding exits 0 with no stderr (cannot trip the child-failure surface)" \
  || bad "[b] rc/stderr on a finding" "rc=$RC err=[$ERR]"

# --- [c] 6 lines -> first 4 only --------------------------------------------------------------
R="$WORK/c"
plant "$R" m-c '%s\n' "$GOOD1" L2 L3 L4 L5 L6 || { echo "FAIL fixture setup: plant [c]"; exit 1; }
run_xdg "$R"
[[ "$OUT" == "$GOOD1"$'\nL2\nL3\nL4' ]] && ok "[c] 6-line marker -> exactly the first 4 lines" \
  || bad "[c] 4-line cap" "out=[$OUT]"

# --- [d] two pool dirs -> both, glob order ----------------------------------------------------
R="$WORK/d"
plant "$R" m-aaa '%s\n%s\n' "$GOOD1" "  first pool" || { echo "FAIL fixture setup: plant [d] 1"; exit 1; }
plant "$R" m-bbb '%s\n' "DRIFT DETECTOR DARK 9d in /fixture/other: second pool" || { echo "FAIL fixture setup: plant [d] 2"; exit 1; }
run_xdg "$R"
[[ "$OUT" == "$GOOD1"$'\n  first pool\nDRIFT DETECTOR DARK 9d in /fixture/other: second pool' ]] \
  && ok "[d] two markers in two pool dirs -> both printed, in glob order" \
  || bad "[d] two markers" "out=[$OUT]"

# --- [e] degenerate markers: each beside a good one that must still print ---------------------
GOODLINE='DRIFT DETECTOR DARK 2d in /fixture/good: control.'
e_case() {  # e_case <label> <expected-out>  (fixture already planted under $R, plus pool m-zz good)
  run_xdg "$R"
  if [[ $RC -eq 0 && "$OUT" == "$2" ]]; then ok "[e] $1"
  else bad "[e] $1" "rc=$RC out=[$(printf '%s' "$OUT" | cat -v)] err=[$ERR]"; fi
}

R="$WORK/e-empty"
plant "$R" m-aa '%s' '' || { echo "FAIL fixture setup: plant [e] empty"; exit 1; }
plant "$R" m-zz '%s\n' "$GOODLINE" || { echo "FAIL fixture setup: plant [e] good"; exit 1; }
[[ ! -s "$R/dhx-drift/m-aa/STUCK" ]] || { echo "FAIL fixture setup: [e] empty marker is not empty"; exit 1; }
e_case "empty marker -> nothing for it; the good marker beside it still prints" "$GOODLINE"

R="$WORK/e-unreadable"
plant "$R" m-aa '%s\n' "DRIFT DETECTOR DARK unreadable-should-not-print" || { echo "FAIL fixture setup: plant [e] unreadable"; exit 1; }
plant "$R" m-zz '%s\n' "$GOODLINE" || { echo "FAIL fixture setup: plant [e] good"; exit 1; }
chmod 000 "$R/dhx-drift/m-aa/STUCK"
if cat "$R/dhx-drift/m-aa/STUCK" >/dev/null 2>&1; then
  echo "FAIL fixture setup: chmod 000 did not make the marker unreadable (running as root?)"; exit 1
fi
e_case "unreadable marker -> skipped silently (no stderr), good marker still prints" "$GOODLINE"
[[ -z "$ERR" ]] || bad "[e] unreadable marker leaked stderr" "err=[$ERR]"

R="$WORK/e-binary"
mkdir -p "$R/dhx-drift/m-aa" || { echo "FAIL fixture setup: mkdir [e] binary"; exit 1; }
printf '\x00\x01\xff\xfe\x1b[31mJUNK\x00\n\x80\x81\x82\n' > "$R/dhx-drift/m-aa/STUCK" || { echo "FAIL fixture setup: [e] binary"; exit 1; }
plant "$R" m-zz '%s\n' "$GOODLINE" || { echo "FAIL fixture setup: plant [e] good"; exit 1; }
e_case "binary marker (NUL, ESC, invalid UTF-8) -> one 'unrecognised marker' line naming it, then the good one" \
  "⚠ drift-dark: unrecognised marker $R/dhx-drift/m-aa/STUCK (first line does not start \"DRIFT DETECTOR DARK\") — inspect it"$'\n'"$GOODLINE"
[[ "$OUT" != *$'\e'* && -z "$ERR" ]] && ok "[e] binary marker: no ESC byte reaches stdout, no stderr" \
  || bad "[e] binary marker leaked a control byte or stderr" "err=[$ERR]"

R="$WORK/e-crlf"
plant "$R" m-aa '%s\r\n%s\r\n' "$GOOD1" "$GOOD2" || { echo "FAIL fixture setup: plant [e] crlf"; exit 1; }
run_xdg "$R"
[[ $RC -eq 0 && "$OUT" == "$GOOD1"$'\n'"$GOOD2" ]] && ok "[e] CRLF marker -> CR stripped, lines otherwise verbatim" \
  || bad "[e] CRLF" "out=[$(printf '%s' "$OUT" | cat -v)]"

R="$WORK/e-utf8"
plant "$R" m-aa '%s\n%s\n' "$GOOD1" "  naïve — ⚠ tab:	end" || { echo "FAIL fixture setup: plant [e] utf8"; exit 1; }
run_xdg "$R"
[[ $RC -eq 0 && "$OUT" == "$GOOD1"$'\n'"  naïve — ⚠ tab: end" ]] && ok "[e] valid UTF-8 passes through byte-for-byte; a tab becomes a space" \
  || bad "[e] UTF-8 passthrough" "out=[$(printf '%s' "$OUT" | cat -v)]"

R="$WORK/e-nonl"
plant "$R" m-aa '%s\n%s' "$GOOD1" "  last line, no trailing newline" || { echo "FAIL fixture setup: plant [e] nonl"; exit 1; }
run_xdg "$R"
[[ $RC -eq 0 && "$OUT" == "$GOOD1"$'\n  last line, no trailing newline' ]] && ok "[e] last line without a trailing newline is still printed" \
  || bad "[e] no trailing newline" "out=[$OUT]"

R="$WORK/e-huge"
mkdir -p "$R/dhx-drift/m-aa" || { echo "FAIL fixture setup: mkdir [e] huge"; exit 1; }
{ printf 'DRIFT DETECTOR DARK '; head -c 200000 /dev/zero | tr '\0' 'x'; } > "$R/dhx-drift/m-aa/STUCK" || { echo "FAIL fixture setup: [e] huge"; exit 1; }
run_xdg "$R"
[[ $RC -eq 0 && "$OUT" == "DRIFT DETECTOR DARK"* && ${#OUT} -le 4200 ]] \
  && ok "[e] 200 KB marker with no newline -> bounded output (${#OUT} bytes <= 4 x 1024 + newlines)" \
  || bad "[e] unbounded read" "rc=$RC bytes=${#OUT}"

R="$WORK/e-special"
mkdir -p "$R/dhx-drift/m-fifo" "$R/dhx-drift/m-dir/STUCK" || { echo "FAIL fixture setup: mkdir [e] special"; exit 1; }
mkfifo "$R/dhx-drift/m-fifo/STUCK" || { echo "FAIL fixture setup: mkfifo"; exit 1; }
[[ -p "$R/dhx-drift/m-fifo/STUCK" ]] || { echo "FAIL fixture setup: STUCK is not a FIFO"; exit 1; }
plant "$R" m-zz '%s\n' "$GOODLINE" || { echo "FAIL fixture setup: plant [e] good"; exit 1; }
e_case "FIFO named STUCK and a dir named STUCK -> skipped without blocking; good marker prints" "$GOODLINE"

# --- [f] PATH POSITIVE CONTROL ----------------------------------------------------------------
# The reader must glob exactly ${XDG_STATE_HOME:-$HOME/.local/state}/dhx-drift/*/STUCK.
FH="$WORK/f-home"
plant "$FH/.local/state" m-home '%s\n' "DRIFT DETECTOR DARK via-HOME-default" || { echo "FAIL fixture setup: plant [f] home"; exit 1; }
FX="$WORK/f-xdg"
plant "$FX" m-xdg '%s\n' "DRIFT DETECTOR DARK via-XDG" || { echo "FAIL fixture setup: plant [f] xdg"; exit 1; }

OUT=$(env -u XDG_STATE_HOME HOME="$FH" bash "$HOOK" < /dev/null 2>/dev/null); RC=$?
[[ $RC -eq 0 && "$OUT" == "DRIFT DETECTOR DARK via-HOME-default" ]] \
  && ok "[f] XDG_STATE_HOME unset -> reads \$HOME/.local/state/dhx-drift/*/STUCK" \
  || bad "[f] HOME default path" "rc=$RC out=[$OUT]"
OUT=$(HOME="$FH" XDG_STATE_HOME="" bash "$HOOK" < /dev/null 2>/dev/null); RC=$?
[[ $RC -eq 0 && "$OUT" == "DRIFT DETECTOR DARK via-HOME-default" ]] \
  && ok "[f] XDG_STATE_HOME set but EMPTY -> same \$HOME default (the writer's :- expansion)" \
  || bad "[f] empty XDG default" "rc=$RC out=[$OUT]"
OUT=$(HOME="$FH" XDG_STATE_HOME="$FX" bash "$HOOK" < /dev/null 2>/dev/null); RC=$?
[[ $RC -eq 0 && "$OUT" == "DRIFT DETECTOR DARK via-XDG" ]] \
  && ok "[f] XDG_STATE_HOME set -> reads it and NOT the \$HOME default" \
  || bad "[f] XDG precedence" "rc=$RC out=[$OUT]"

R="$WORK/f-depth"
mkdir -p "$R/dhx-drift/m-x/deeper" || { echo "FAIL fixture setup: mkdir [f] depth"; exit 1; }
printf 'DRIFT DETECTOR DARK at-root\n'  > "$R/dhx-drift/STUCK" || { echo "FAIL fixture setup: [f] root STUCK"; exit 1; }
printf 'DRIFT DETECTOR DARK too-deep\n' > "$R/dhx-drift/m-x/deeper/STUCK" || { echo "FAIL fixture setup: [f] deep STUCK"; exit 1; }
printf 'DRIFT DETECTOR DARK wrong-name\n' > "$R/dhx-drift/m-x/STUCK.tmp.123" || { echo "FAIL fixture setup: [f] tmp"; exit 1; }
run_xdg "$R"
[[ $RC -eq 0 && -z "$OUT" ]] && ok "[f] STUCK at the root, two levels deep, or a writer's STUCK.tmp.<pid> -> none read" \
  || bad "[f] glob depth/name" "out=[$OUT]"
plant "$R" m-x '%s\n' "DRIFT DETECTOR DARK right-depth" || { echo "FAIL fixture setup: plant [f] right depth"; exit 1; }
run_xdg "$R"
[[ "$OUT" == "DRIFT DETECTOR DARK right-depth" ]] && ok "[f] twin: the same root with <pool>/STUCK -> exactly that one read" \
  || bad "[f] right-depth twin" "out=[$OUT]"

# --- [g] suppression + dispatcher wiring ------------------------------------------------------
R="$WORK/b"
OUT=$(DHX_SKIP_DRIFT_DARK=1 HOME="$EMPTY_HOME" XDG_STATE_HOME="$R" bash "$HOOK" < /dev/null 2>&1); RC=$?
[[ $RC -eq 0 && -z "$OUT" ]] && ok "[g] DHX_SKIP_DRIFT_DARK=1 -> silent even with a marker present" \
  || bad "[g] suppression" "rc=$RC out=[$OUT]"
if grep -qxF "printf '%s' \"\$INPUT\" | _dhx_child drift-dark bash /home/dhx/.claude/hooks/dhx-drift-dark-notice.sh --session" "$DISPATCHER"; then
  ok "[g] session-start.sh dispatches the leaf through _dhx_child (label drift-dark, --session, the hook payload on stdin)"
else bad "[g] dispatcher wiring" "no exact _dhx_child drift-dark line in $DISPATCHER"; fi
_wire=$(grep -n '_dhx_child drift-dark ' "$DISPATCHER" | cut -d: -f1); _slow=$(grep -n '^_dhx_child_slow_check$' "$DISPATCHER" | cut -d: -f1)
[[ -n "$_wire" && -n "$_slow" && "$_wire" -lt "$_slow" ]] && ok "[g] wired before _dhx_child_slow_check, so its wall time is judged" \
  || bad "[g] wiring order" "drift-dark line=$_wire slow-check line=$_slow"

# --- [i] --session: one line, only in skills or an unplaceable repo ---------------------------
SHIM="$WORK/shim"; mkdir -p "$SHIM" "$WORK/i-skills" "$WORK/i-lane" "$WORK/i-other" "$WORK/i-nogit" \
  || { echo "FAIL fixture setup: [i] dirs"; exit 1; }
GITMAP="$WORK/gitmap"; GITLOG="$WORK/gitlog"
printf '%s\n' "$WORK/i-skills $WORK/i-skills/.git" "$WORK/i-lane $WORK/i-skills/.git/worktrees/../" \
  "$WORK/i-other $WORK/i-other/.git" > "$GITMAP"
cat > "$SHIM/git" <<SHIMEOF
#!/usr/bin/env bash
# fixture git: answers only "-C <dir> rev-parse --path-format=absolute --git-common-dir" from $GITMAP
printf '%s\n' "\$*" >> "$GITLOG"
[ "\$1" = -C ] && [ "\$3 \$4 \$5" = "rev-parse --path-format=absolute --git-common-dir" ] || exit 129
while read -r d c; do [ "\$d" = "\$2" ] && { printf '%s\n' "\$c"; exit 0; }; done < "$GITMAP"
echo "fatal: not a git repository" >&2; exit 128
SHIMEOF
chmod +x "$SHIM/git" || { echo "FAIL fixture setup: [i] shim"; exit 1; }
# run_sess <state_root> <payload> [skills_repo] — the --session form. Sets OUT, ERR, RC.
run_sess() {
  OUT=$(printf '%s' "$2" | PATH="$SHIM:$PATH" HOME="$EMPTY_HOME" XDG_STATE_HOME="$1" DHX_DRIFT_SKILLS_REPO="${3:-$WORK/i-skills}" \
    timeout "$_T10" bash "$HOOK" --session 2>"$WORK/err")
  RC=$?
  ERR=$(cat "$WORK/err")
}
R="$WORK/i"
plant "$R" p1 '%s\n%s\n%s\n' "$GOOD1" "$GOOD2" "$GOOD3" || { echo "FAIL fixture setup: [i] plant"; exit 1; }
BEFORE=$(find "$WORK/i" "$WORK/i-skills" "$WORK/i-other" -printf '%p %s %T@\n' | sort)
run_sess "$R" "{\"cwd\":\"$WORK/i-skills\"}"
[[ $RC -eq 0 && "$OUT" == "$GOOD1" ]] && ok "[i] skills session -> exactly the marker's head line" || bad "[i] skills session" "rc=$RC out=[$OUT] err=[$ERR]"
[[ -s "$GITLOG" ]] && grep -q -- "-C $WORK/i-skills rev-parse" "$GITLOG" && ok "[i] control: the git shim answered the reader (the verdict is the reader's, not a dead harness)" \
  || bad "[i] git shim reached" "log=[$(cat "$GITLOG" 2>/dev/null)]"
run_sess "$R" "{\"cwd\":\"$WORK/i-lane\"}"
[[ $RC -eq 0 && "$OUT" == "$GOOD1" ]] && ok "[i] a lane sharing the skills common dir (lexically equal) -> one line" || bad "[i] skills lane" "rc=$RC out=[$OUT]"
run_sess "$R" "{\"cwd\":\"$WORK/i-other\"}"
[[ $RC -eq 0 && -z "$OUT" ]] && ok "[i] another repo -> silent" || bad "[i] other repo" "rc=$RC out=[$OUT]"
run_sess "$R" "{\"cwd\":\"$WORK/i-nogit\"}"
[[ $RC -eq 0 && "$OUT" == "$GOOD1" ]] && ok "[i] a cwd git cannot place -> one line" || bad "[i] unplaceable cwd" "rc=$RC out=[$OUT]"
run_sess "$R" '{"session_id":"x"}'
[[ $RC -eq 0 && "$OUT" == "$GOOD1" ]] && ok "[i] a payload with no cwd -> one line" || bad "[i] no cwd" "rc=$RC out=[$OUT]"
run_sess "$R" "{\"cwd\":\"$WORK/i-other\"}" "$WORK/i-nogit"
[[ $RC -eq 0 && "$OUT" == "$GOOD1" ]] && ok "[i] the skills repo itself unplaceable -> one line, even from another repo" || bad "[i] skills unplaceable" "rc=$RC out=[$OUT]"
AFTER=$(find "$WORK/i" "$WORK/i-skills" "$WORK/i-other" -printf '%p %s %T@\n' | sort)
[[ "$BEFORE" == "$AFTER" ]] && ok "[i] --session writes nothing (marker root and repos unchanged: no seen state)" || bad "[i] writes nothing" "$(diff <(echo "$BEFORE") <(echo "$AFTER") | head -4)"
plant "$R" p2 '%s\n' "$GOOD1" || { echo "FAIL fixture setup: [i] plant p2"; exit 1; }
run_sess "$R" "{\"cwd\":\"$WORK/i-skills\"}"
[[ $RC -eq 0 && "$OUT" == "$GOOD1 (+1 more markers)" ]] && ok "[i] two markers -> still one line, naming the other" || bad "[i] two markers" "out=[$OUT]"
OUT=$(HOME="$EMPTY_HOME" XDG_STATE_HOME="$R" timeout "$_T10" bash "$HOOK" < /dev/null 2>/dev/null); RC=$?
[[ $RC -eq 0 && "$OUT" == "$EXPECT3"$'\n'"$GOOD1" ]] && ok "[i] opsband's call (no flag, no stdin) still prints every marker whole" || bad "[i] opsband call" "out=[$OUT]"
run_sess "$WORK/i-empty-root" "{\"cwd\":\"$WORK/i-skills\"}"
[[ $RC -eq 0 && -z "$OUT" ]] && ok "[i] no marker -> silent in a skills session" || bad "[i] no marker" "out=[$OUT]"

# --- [h] contract round-trip through the WRITER's own library ----------------------------------
if [[ -r "$WRITER_LIB" ]]; then
  R="$WORK/h"
  POOL="$R/dhx-drift/96f78edb3b63-abcdefabcdef"
  mkdir -p "$POOL" || { echo "FAIL fixture setup: mkdir [h] pool"; exit 1; }
  NOW=1790000000; SINCE=$((NOW - 5*86400))
  printf '%s\n' "$SINCE" > "$POOL/last-armed" || { echo "FAIL fixture setup: [h] last-armed"; exit 1; }
  ( source "$WRITER_LIB" && drift_dark_marker_update "$POOL" false "$NOW" "store promotion=shadow" "/fixture/skills" ) >/dev/null 2>&1  # mkdir-gate: cross-repo writer lib, sourced only to call drift_dark_marker_update directly (never X=$(fn)); its mkdir targets the gated $POOL
  if [[ -s "$POOL/STUCK" ]]; then
    WANT=$(cat "$POOL/STUCK")
    run_xdg "$R"
    [[ $RC -eq 0 && "$OUT" == "$WANT" && "$OUT" == "DRIFT DETECTOR DARK 5d in /fixture/skills"* ]] \
      && ok "[h] a marker written by the writer's own drift_dark_marker_update prints byte-for-byte" \
      || bad "[h] writer round-trip" "want=[$WANT] got=[$OUT]"
    ( source "$WRITER_LIB" && drift_dark_marker_update "$POOL" true "$((NOW + 60))" "" "/fixture/skills" ) >/dev/null 2>&1  # mkdir-gate: same writer lib, direct call (never X=$(fn)); clears $POOL/STUCK
    run_xdg "$R"
    [[ ! -e "$POOL/STUCK" && $RC -eq 0 && -z "$OUT" ]] && ok "[h] after the writer's ARMED update deletes STUCK -> reader silent" \
      || bad "[h] writer clear" "stuck_exists=$([[ -e $POOL/STUCK ]] && echo yes || echo no) out=[$OUT]"
  else
    bad "[h] writer round-trip" "the writer library at $WRITER_LIB produced no STUCK for a 5-day dark pool — contract drift on the writer side?"
  fi
else
  echo "SKIP [h] writer round-trip — writer library not present at $WRITER_LIB (the reader-side arms above still pin the contract)"
fi

echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
