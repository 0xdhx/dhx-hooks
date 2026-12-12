#!/usr/bin/env bash
# probe-pytest-oom-reporter.sh
#
# End-to-end probe for dhx/dhx-pytest-oom-reporter.sh — the exit-0-after-OOM signal.
# Runs the REAL interceptor (dhx-pytest-cgroup-cap.sh) and helper under a 64M cap, executes
# the rewrite with a faked 256 MB pytest, then feeds the reporter the post-call payload CC
# would send (the REWRITTEN command, the same tool_use_id — HP-041 2026-10-06 paragraph).
#
#   [1] compound `pytest; echo trailing` → rc 0 → PostToolUse note: OOM, "NOT a test result"
#   [2] `pytest` last → rc 137 → PostToolUseFailure note: "not a test verdict"
#   [3] NEGATIVE — a non-OOM compound → silent. Liveness, journal-free: the fake pytest's own
#       cgroup names this call's scope, and the manager no longer holds it (ended); a planted
#       token that never ran reads no scope. Early exit: the reporter stops before its 10-query
#       bound once the scope is gone (counted by a journalctl shim).
#   [4] NEGATIVE — the same OOM compound rewritten by the PRE-CHANGE interceptor (pinned at
#       c91237fb, no call token in the label) → silent. Liveness: the kill IS journaled for
#       that scope, so the silence is the missing correlation, not a missing kill.
#   [5] NEGATIVE — isolation: a non-OOM call right after [1]'s OOM, same window → silent.
#   [6] NEGATIVE — the helper merely mentioned (not the prefix), and run_in_background → silent.
#   [7] label shape: the call token survives a 60-char repo name inside the 40-char bound,
#       and the `dhx-cap-pytest-<repo>-` stem is kept.
#   [8] NEGATIVE — two ids sharing a token tail in different repos: only the OOM'd call speaks
#       (the reporter matches the whole label, not the token alone).
# The "without the reporter" control is the e2e probe's [C2]: the same compound, rc 0, a
# `Killed` line, and nothing else.
#
# Backs:
#   - docs/decisions.md — 2026-10-06 exit-0 OOM reporter row
#   - docs/hook-patterns.md — HP-081 (journal record + timing), HP-041 / HP-074 2026-10-06 paragraphs
#   - .planning/backlog/shipped/2026-09-02-cgroup-oom-kill-can-surface-as-exit-0.md (AC 3: a probe
#     covers the compound shape under a cap)
#
# Host-gated like probe-pytest-cgroup-cap-e2e.sh: no delegated memory controller → soft-SKIP.
#
# Run: bash tests/probes/probe-pytest-oom-reporter.sh
#
# SAFE_FOR_LIVE: no   (executes real transient user scopes via busctl StartTransientUnit that
#                       OOM-kill a faked pytest, and reads the live user journal; scopes
#                       self-clean under live user@.service. Fixtures under a per-run mktemp.)
# RUNTIME: ~5s

set -u

REPO="/home/dhx/repos/hooks"
CAP="$REPO/dhx/dhx-pytest-cgroup-cap.sh"
REP="$REPO/dhx/dhx-pytest-oom-reporter.sh"
PRE_CHANGE_SHA="c91237fb"
TMP=$(mktemp -d /tmp/probe-pytest-oom-reporter.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0 FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL $1"; FAIL=$((FAIL+1)); }

CONTROLLERS="/sys/fs/cgroup/user.slice/user-${UID}.slice/user@${UID}.service/cgroup.controllers"
if [ ! -r "$CONTROLLERS" ] || ! grep -qw memory "$CONTROLLERS" 2>/dev/null \
   || ! command -v journalctl >/dev/null 2>&1 || ! command -v busctl >/dev/null 2>&1; then
  echo "SKIP probe-pytest-oom-reporter — memory controller undelegated or journalctl/busctl missing"
  echo "0 passed, 0 failed (skipped)"
  exit 0
fi
# A delegated controller is not a reachable manager: /sys can show `memory` while no user
# systemd answers (a sandbox with an empty /run/user, measured 2026-12-12). Every cell needs
# the interceptor's rewrite ([6] reuses [1]'s, [7] reads its label), and the interceptor
# rewrites only when its gate dhx_cgroup_available (the cap lib beside it) passes, so test
# exactly that gate. A lib that does not define the gate is a broken fixture, not an absent
# resource.
CAPLIB="$REPO/dhx/dhx-cgroup-cap.sh"
bash -c '. "$1" 2>/dev/null && declare -F dhx_cgroup_available' _ "$CAPLIB" >/dev/null 2>&1 \
  || { echo "FAIL fixture setup: $CAPLIB does not define dhx_cgroup_available"; exit 1; }
if ! bash -c '. "$1" 2>/dev/null && dhx_cgroup_available' _ "$CAPLIB" >/dev/null 2>&1; then
  UM_EV=$(systemctl --user is-active default.target 2>&1 | head -1)
  echo "SKIP [1]-[8]: user systemd manager unavailable — the interceptor's gate dhx_cgroup_available fails: systemctl --user is-active default.target: '${UM_EV:-no output}'; systemd-run: $(command -v systemd-run || echo missing)"
  echo "0 passed, 0 failed (skipped)"
  exit 0
fi

BIN_OOM="$TMP/bin-oom"; BIN_OK="$TMP/bin-ok"; mkdir -p "$BIN_OOM" "$BIN_OK"
cat > "$BIN_OOM/pytest" <<'EOF'
#!/usr/bin/env bash
exec /usr/bin/python3 -c '
b = bytearray(256 * 1024 * 1024)
for i in range(0, len(b), 4096):
    b[i] = 1
'
EOF
# CGOUT (set by [3] only) receives the fake's own /proc/self/cgroup: the scope it ran in.
printf '#!/bin/sh\n[ -n "${CGOUT:-}" ] && cat /proc/self/cgroup > "$CGOUT"\necho small-pytest-ok\nexit 0\n' > "$BIN_OK/pytest"
chmod +x "$BIN_OOM/pytest" "$BIN_OK/pytest"

ID_OOM=fe6faa94e7774663a0da52717891d8ef
RUNID="$$${RANDOM}${RANDOM}000000000"
# mkid X → a tool_use_id whose 10-char token tail is unique per run AND per cell (real ids end
# in random characters; ids sharing a tail would share a token, which is not a real-world shape)
mkid() { printf 'toolu_01%s%s' "${RUNID:0:9}" "$1"; }

# rewrite HOOK ID CMD [CWD] → the interceptor's updatedInput.command
rewrite() {
  jq -nc --arg id "$2" --arg c "$3" --arg cwd "${4:-$REPO}" \
     '{tool_use_id:$id, cwd:$cwd, tool_input:{command:$c}}' \
    | env DHX_PYTEST_CAP_MEM=64M bash "$1" 2>/dev/null \
    | jq -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null
}
# report EVENT ID REWRITTEN [BG] → the reporter's stdout
report() {
  jq -nc --arg ev "$1" --arg id "$2" --arg c "$3" --argjson bg "${4:-false}" \
     '{hook_event_name:$ev, tool_use_id:$id, duration_ms:2000, tool_input:{command:$c, run_in_background:$bg}}' \
    | bash "$REP" 2>/dev/null
}
# oom_units FRAG → this run's scopes matching FRAG with a kill record.
# Retried for up to ~1 s: a query issued a few ms after the shell exits can beat the
# scope's end record into the journal (seen once, with the reporter stubbed out).
T_START=$(( $(date +%s) - 2 ))
# The retry cap scales with the runner's load factor (tier-load brief AC-2): a loaded host can delay
# the scope's end record past ~1 s as easily as a quick query can beat it.
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh"
_JQ_N10=$(probe_scaled 10)
_jq_units() {  # FRAG MESSAGE_ID…
  local frag="$1" out i; shift
  for i in $(seq 1 "$_JQ_N10"); do
    out=$(journalctl --user --since "@$T_START" "${@/#/MESSAGE_ID=}" -o json --no-pager 2>/dev/null \
            | jq -r '.USER_UNIT // empty' | grep -F -- "$frag")
    [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    sleep 0.1
  done
}
oom_units() { _jq_units "$1" "$ID_OOM"; }
# ran_scope CGFILE TOKEN → the dhx-cap scope a fake pytest recorded in CGFILE, when it carries
# TOKEN. Journal-free on purpose: a user manager writes a clean scope end ("Deactivated
# successfully", 7ad2d189…) only at LogLevel=debug, so no journal record proves it (HP-081
# 2026-12-12; cell [3] read that record until then and went red on 2026-11-08).
ran_scope() {
  local cg; cg=$(awk -F: '$1=="0"{print $3}' "$1" 2>/dev/null); cg="${cg##*/}"
  case "$cg" in dhx-cap-*-t"$2"-*.scope) printf '%s\n' "$cg" ;; esac
}
# still_loaded UNIT → the manager's line for UNIT while it holds it; empty once collected.
# Its exit status is the lookup's: a failed lookup prints nothing too, and must never read
# as "collected" (close review 2026-12-12, round 1) — [3] SKIPs on it instead.
still_loaded() { systemctl --user list-units --all --plain --no-legend "$1" 2>/dev/null; }
# A journalctl shim that counts the reporter's queries (the real binary does the work).
SHIM="$TMP/shim"; mkdir -p "$SHIM"; REAL_JCTL=$(command -v journalctl)
printf '#!/bin/sh\necho q >> "$JQ_LOG"\nexec %q "$@"\n' "$REAL_JCTL" > "$SHIM/journalctl"
chmod +x "$SHIM/journalctl"
ctx() { jq -r '.hookSpecificOutput.additionalContext // empty' <<< "$1" 2>/dev/null; }

# ---- [1] OOM compound, rc 0 → PostToolUse note ----------------------------------------
ID1=$(mkid A); TOK1="${ID1//[^A-Za-z0-9]/}"; TOK1="${TOK1: -10}"
R1=$(rewrite "$CAP" "$ID1" "pytest; echo trailing")
O1=$(env "PATH=$BIN_OOM:$PATH" bash -c "$R1" 2>&1); RC1=$?
OUT1=$(report PostToolUse "$ID1" "$R1"); C1=$(ctx "$OUT1")
if [ "$RC1" -eq 0 ] && grep -q Killed <<< "$O1" \
   && [ "$(jq -r '.hookSpecificOutput.hookEventName' <<< "$OUT1" 2>/dev/null)" = "PostToolUse" ] \
   && grep -q "OOM-killed 1 process" <<< "$C1" && grep -q "NOT a test result" <<< "$C1" \
   && grep -q -- "-t${TOK1}-" <<< "$C1"; then
  ok "[1] OOM compound exits 0 → PostToolUse note names this call's scope (-t$TOK1-) and says NOT a test result"
else bad "[1] rc=$RC1 out='$(tr '\n' ' ' <<< "$O1")' reporter='$OUT1'"; fi

# ---- [2] pytest last, rc 137 → PostToolUseFailure note --------------------------------
ID2=$(mkid B)
R2=$(rewrite "$CAP" "$ID2" "pytest")
{ env "PATH=$BIN_OOM:$PATH" bash -c "$R2" >/dev/null 2>&1; RC2=$?; } 2>/dev/null
OUT2=$(report PostToolUseFailure "$ID2" "$R2"); C2=$(ctx "$OUT2")
if [ "$RC2" -eq 137 ] && [ "$(jq -r '.hookSpecificOutput.hookEventName' <<< "$OUT2" 2>/dev/null)" = "PostToolUseFailure" ] \
   && grep -q "not a test verdict" <<< "$C2"; then
  ok "[2] OOM with pytest last exits 137 → PostToolUseFailure note (not a test verdict)"
else bad "[2] rc=$RC2 reporter='$OUT2'"; fi

# ---- [3] non-OOM compound → silent; liveness: the scope ran and ended ------------------
ID3=$(mkid C); TOK3="${ID3//[^A-Za-z0-9]/}"; TOK3="${TOK3: -10}"
PLANT3="${PROBE_OOM_REPORTER_PLANT3:-Zq${RUNID:0:8}}"   # a token no call of this run used
R3=$(rewrite "$CAP" "$ID3" "pytest; echo trailing")
env "PATH=$BIN_OK:$PATH" "CGOUT=$TMP/cg3" bash -c "$R3" >/dev/null 2>&1; RC3=$?
OUT3=$(jq -nc --arg id "$ID3" --arg c "$R3" \
         '{hook_event_name:"PostToolUse", tool_use_id:$id, duration_ms:2000, tool_input:{command:$c, run_in_background:false}}' \
       | env "PATH=$SHIM:$PATH" "JQ_LOG=$TMP/jq3" bash "$REP" 2>/dev/null)
NQ3=$(wc -l < "$TMP/jq3" 2>/dev/null || echo 0); NQ3="${NQ3// /}"
UNIT3=$(ran_scope "$TMP/cg3" "$TOK3")
LOADED3=""; LOOKUP3=ok
if [ -n "$UNIT3" ]; then LOADED3=$(still_loaded "$UNIT3") || LOOKUP3=failed; fi
# The SKIP covers only the unobservable end: rc, silence, the planted control and the kill
# check still decide, and the query bound is waived (the reporter's own lookup fails too).
if [ "$LOOKUP3" = failed ] && [ "$RC3" -eq 0 ] && [ -z "$OUT3" ] \
   && [ -z "$(ran_scope "$TMP/cg3" "$PLANT3")" ] && [ -z "$(oom_units "-t${TOK3}-")" ]; then
  echo "SKIP [3] no clean-end signal: the manager's unit table could not be read (systemctl --user list-units failed for $UNIT3), so its end is unobserved; rc 0, reporter silent, no kill"
elif [ "$LOOKUP3" = ok ] && [ "$RC3" -eq 0 ] && [ -z "$OUT3" ] && [ -n "$UNIT3" ] && [ -z "$LOADED3" ] \
   && [ -z "$(ran_scope "$TMP/cg3" "$PLANT3")" ] && [ -z "$(oom_units "-t${TOK3}-")" ] \
   && [ "$NQ3" -ge 1 ] && [ "$NQ3" -lt 10 ]; then
  ok "[3] non-OOM capped compound → silent; its scope $UNIT3 ran and ended with no kill; planted token unseen; reporter stopped after $NQ3 journal queries (bound 10)"
else bad "[3] rc=$RC3 reporter='$OUT3' scope_ran='$UNIT3' still_loaded='$LOADED3' planted='$(ran_scope "$TMP/cg3" "$PLANT3")' queries=$NQ3 cgroup='$(head -c 200 "$TMP/cg3" 2>/dev/null)'"; fi

# ---- [4] pre-change interceptor → no token → silent; liveness: the kill IS journaled ----
PRE="$TMP/pre"; mkdir -p "$PRE"
if git -C "$REPO" show "$PRE_CHANGE_SHA:dhx/dhx-pytest-cgroup-cap.sh" > "$PRE/dhx-pytest-cgroup-cap.sh" 2>/dev/null; then
  cp "$REPO/dhx/dhx-cgroup-cap.sh" "$REPO/dhx/dhx-cgroup-selfscope.sh" "$PRE/"
  ID4=$(mkid D)
  R4=$(rewrite "$PRE/dhx-pytest-cgroup-cap.sh" "$ID4" "pytest; echo trailing" "/x/prerun${RUNID}")
  env "PATH=$BIN_OOM:$PATH" bash -c "$R4" >/dev/null 2>&1; RC4=$?
  OUT4=$(report PostToolUse "$ID4" "$R4")
  if [ "$RC4" -eq 0 ] && [ -z "$OUT4" ] && [ -n "$(oom_units "pytest-prerun${RUNID}-")" ] \
     && ! grep -q -- "-t" <<< "$(grep -o 'Label=[^;]*' <<< "$R4")"; then
    ok "[4] pre-change interceptor ($PRE_CHANGE_SHA): kill journaled, no call token → reporter silent"
  else bad "[4] rc=$RC4 rewrite='$R4' reporter='$OUT4' kill='$(oom_units "pytest-prerun${RUNID}-")'"; fi
else bad "[4] cannot read the pre-change interceptor at $PRE_CHANGE_SHA"; fi

# ---- [5] isolation: a clean call after [1]'s OOM, same window → silent ------------------
ID5=$(mkid E)
R5=$(rewrite "$CAP" "$ID5" "pytest; echo trailing")
env "PATH=$BIN_OK:$PATH" bash -c "$R5" >/dev/null 2>&1
OUT5=$(report PostToolUse "$ID5" "$R5")
if [ -z "$OUT5" ] && [ -n "$C1" ]; then ok "[5] a clean call after another call's OOM → silent (no cross-talk)"
else bad "[5] reporter='$OUT5' (after [1]: '${C1:0:40}')"; fi

# ---- [6] mention-only and run_in_background → silent -------------------------------------
OUT6a=$(report PostToolUse "$ID1" "echo /x/dhx-cgroup-selfscope.sh MemoryMax=64M Label=y; pytest")
OUT6b=$(report PostToolUse "$ID1" "$R1" true)
if [ -z "$OUT6a" ] && [ -z "$OUT6b" ] && [ -n "$C1" ]; then
  ok "[6] helper mentioned but not the prefix → silent; run_in_background (same OOM'd id) → silent"
else bad "[6] mention='$OUT6a' bg='$OUT6b'"; fi

# ---- [7] label shape under a long repo name ----------------------------------------------
LONG="/x/$(printf 'r%.0s' $(seq 1 60))"
R7=$(jq -nc --arg cwd "$LONG" '{tool_use_id:"toolu_01ABCDEFGHIJKLMNOPQRSTUVWX", cwd:$cwd, tool_input:{command:"pytest"}}' \
      | env DHX_PYTEST_CAP_MEM=64M bash "$CAP" 2>/dev/null | jq -r '.hookSpecificOutput.updatedInput.command // empty')
L7=$(grep -o 'Label=[A-Za-z0-9_-]*' <<< "$R7"); L7="${L7#Label=}"
if [[ "$L7" == pytest-rrr*-tOPQRSTUVWX ]] && [ "${#L7}" -le 40 ]; then
  ok "[7] 60-char repo: label '$L7' (${#L7} chars) keeps the pytest-<repo>- stem and the full token"
else bad "[7] label '$L7' (${#L7} chars) from rewrite '$R7'"; fi

# ---- [8] same token tail, different repo → silent (close review 2026-10-06, round 1) -----
# Two ids whose last 10 alphanumerics agree share a token. The reporter must match the
# whole label from its own call's rewrite, not the token alone, or repo B's call reads
# repo A's kill. Liveness: repo A's own call DOES get the note.
TAIL8="${RUNID:0:9}H"
IDA="toolu_01AAAAAAAAAAAA${TAIL8}"; IDB="toolu_01BBBBBBBBBBBB${TAIL8}"
RA=$(rewrite "$CAP" "$IDA" "pytest; echo trailing" "/x/collideA${RUNID:0:6}")
RB=$(rewrite "$CAP" "$IDB" "pytest; echo trailing" "/x/collideB${RUNID:0:6}")
env "PATH=$BIN_OOM:$PATH" bash -c "$RA" >/dev/null 2>&1
env "PATH=$BIN_OK:$PATH" bash -c "$RB" >/dev/null 2>&1
OUTA=$(report PostToolUse "$IDA" "$RA"); OUTB=$(report PostToolUse "$IDB" "$RB")
if [ -n "$(ctx "$OUTA")" ] && [ -z "$OUTB" ]; then
  ok "[8] ids sharing a token tail in two repos: the OOM'd call gets its note, the other stays silent"
else bad "[8] A='${OUTA:0:60}' B='$OUTB'"; fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
