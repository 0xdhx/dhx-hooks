#!/usr/bin/env bash
# probe-pytest-cgroup-cap-e2e.sh
#
# End-to-end cap-FIRES probe for dhx/dhx-pytest-cgroup-cap.sh (DHX-7). Proves the
# brief's acceptance criterion directly: a memory-hungry pytest run OUTSIDE the
# Stop-hook gate, wrapped by THIS hook's rewrite, is OOM-killed by the cgroup.
#
#   Scenario A — a `pytest` command whose (faked) pytest allocates 256 MB under a
#     DHX_PYTEST_CAP_MEM=64M cap → the rewrite runs it inside the scope →
#     cgroup OOM kill. This is the mid-session OOM the gate's Stop-time wrap
#     could never reach.
#
#     EXIT STATUS IS NOT THE PRIMARY EVIDENCE (widened 2026-08-12). Per HP-045 a
#     memory overrun surfaces as 137 in every controlled cell but has been
#     observed as 143 in the field, and the discriminating variable is not
#     isolated — so this probe accepts `137|143` and proves the cap fired from
#     the CGROUP instead:
#       - `memory.max` inside the scope equals the requested cap (67108864)
#       - the scope path is a NAMED transient `dhx-cap-*.scope`, not the caller's cgroup
#       - `memory.events` `oom_kill` rose across the run
#       - the scope sits in dhxcap.slice, the aggregate over every dhx-cap scope ([A5])
#     The first two are published BY THE WORKLOAD ITSELF before it allocates, so
#     they cannot race teardown. `oom_kill` is read INSIDE the scope after the
#     kill, by the shell that survives it; see the [A4] EVIDENCE comment.
#
#     Why this matters: a status-only assertion cannot tell "OOM-killed by the
#     cap" from "killed for some other reason while running UNCAPPED." The
#     `memory.max` check is what actually detects an un-capping regression.
#   Scenario B — exit-code preservation: a trivially-allocating `pytest` that
#     exits 7 under a generous 4G cap → the rewrite propagates exit 7 (the
#     HP-041 contract; `systemd-run --scope` returns the child's status).
#
# Host-gated: on a host where the memory controller is NOT delegated to the user
# manager (MemoryMax can't enforce), the scenarios soft-SKIP (exit 0) — mirrors
# probe-test-gate-cgroup.sh's HOST_HAS_CGROUP guard so the result is honest, not
# a false pass.
#
# Backs:
#   - docs/decisions.md — 2026-06-30 DHX-7 mid-session pytest cgroup-cap row
#   - docs/hook-patterns.md — HP-041 (exit-code preservation), HP-045 (137 OOM)
#   - .planning/backlog/shipped/2026-06-30-test-gate-cgroup-cap-mid-session-pytest-oom-design.md (AC: "a probe that runs a memory-hungry pytest OUTSIDE the gate and observes the cap fire")
#
# Run: bash tests/probes/probe-pytest-cgroup-cap-e2e.sh
#
# Controls (2026-10-09). PROBE_E2E_SEAM=<comma list> runs a deliberately broken
# variant under a SEAM banner; its result is a control, never a verdict.
#   empty-prefix  strip the cap helper from scenario A's rewrite (the HP-051
#                 un-capping regression): [A1]-[A4] must go red.
#   no-inscope    skip scenario A's in-scope post-kill read, leaving only the
#                 pre-kill baseline on disk (the stale-snapshot shape that failed
#                 [A4] under load): [A4] must come from the journal.
#   no-journal    skip the journal fallback. With no-inscope, [A4] must report
#                 SKIP "not asserted", never FAIL and never a counted pass.
#
# SAFE_FOR_LIVE: no   (executes real `systemd-run --user --scope` to enforce a
#                       cgroup MemoryMax on real subprocesses; the transient scope
#                       units land under live user@.service — self-cleaning on
#                       exit, not config drift. Mirrors probe-test-gate-cgroup.sh.
#                       Fixtures + fake pytest bins live under a per-run mktemp.)
# RUNTIME: ~5s

set -u

HOOK="/home/dhx/repos/hooks/dhx/dhx-pytest-cgroup-cap.sh"
TMP=$(mktemp -d /tmp/probe-pytest-cgroup-cap-e2e.XXXXXX)
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

# Canonical host-capability gate (same surface as probe-test-gate-cgroup.sh /
# probe-test-gate-host-preconditions.sh): memory controller delegated to the
# user manager. Absent → MemoryMax cannot enforce → soft-skip (honest, not a
# false pass).
CONTROLLERS="/sys/fs/cgroup/user.slice/user-${UID}.slice/user@${UID}.service/cgroup.controllers"
if [ ! -r "$CONTROLLERS" ] || ! grep -qw memory "$CONTROLLERS" 2>/dev/null; then
  echo "SKIP probe-pytest-cgroup-cap-e2e — memory controller not delegated to user manager"
  echo "     (path: $CONTROLLERS) — the rewrite shape is covered by probe-pytest-cgroup-cap.sh."
  echo "0 passed, 0 failed (skipped)"
  exit 0
fi

# A delegated controller is not a reachable manager: /sys can show `memory` while no user
# systemd answers (a sandbox with an empty /run/user, measured 2026-12-12). Every scenario
# needs the hook's rewrite, and the hook rewrites only when its own gate passes —
# dhx_cgroup_available from the cap lib beside it, plus busctl for the self-scope helper —
# so test exactly that gate. A lib that does not define the gate is a broken fixture, not
# an absent resource.
CAPLIB="$(dirname "$HOOK")/dhx-cgroup-cap.sh"
bash -c '. "$1" 2>/dev/null && declare -F dhx_cgroup_available' _ "$CAPLIB" >/dev/null 2>&1 \
  || { echo "FAIL fixture setup: $CAPLIB does not define dhx_cgroup_available"; exit 1; }
if ! bash -c '. "$1" 2>/dev/null && dhx_cgroup_available' _ "$CAPLIB" >/dev/null 2>&1 \
   || ! command -v busctl >/dev/null 2>&1; then
  UM_EV=$(systemctl --user is-active default.target 2>&1 | head -1)
  echo "SKIP [A] [B] [C]: user systemd manager unavailable — the hook's gate (dhx_cgroup_available + busctl) fails: systemctl --user is-active default.target: '${UM_EV:-no output}'; systemd-run: $(command -v systemd-run || echo missing); busctl: $(command -v busctl || echo missing)"
  echo "0 passed, 0 failed (skipped)"
  exit 0
fi

SEAM="${PROBE_E2E_SEAM:-}"
seam() { case ",$SEAM," in *",$1,"*) return 0 ;; esac; return 1; }
if [ -n "$SEAM" ]; then
  for s in ${SEAM//,/ }; do
    case "$s" in empty-prefix|no-inscope|no-journal) ;;
      *) echo "FAIL fixture: unknown PROBE_E2E_SEAM value '$s'"; exit 1 ;; esac
  done
  echo "SEAM PROBE_E2E_SEAM=$SEAM — a deliberately broken run; the result is a control, not a verdict"
fi

# Ask the hook to produce the rewrite for `pytest` with a given mem cap.
# Returns the rewritten command string on stdout (empty on no-op).
get_rewrite() {  # MEM
  # Payload carries the optional Bash fields (timeout / description /
  # run_in_background) like a real CC call would — updatedInput replaces the
  # whole tool_input, so the rewrite must re-emit them (asserted hermetically in
  # probe-pytest-cgroup-cap.sh; here they just ride along like production).
  local mem="$1"
  printf '%s' '{"tool_input":{"command":"pytest","timeout":600000,"description":"probe payload","run_in_background":true}}' \
    | env "DHX_PYTEST_CAP_MEM=$mem" bash "$HOOK" 2>/dev/null \
    | jq -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null
}

# ----------------------------------------------------------------------------
# Scenario A — cap fires: faked pytest allocates 256 MB under a 64 MB cap → 137.
# ----------------------------------------------------------------------------
FAKE_A="$TMP/bin-a"; mkdir -p "$FAKE_A"
EV="$TMP/evidence"; mkdir -p "$EV"

# The workload publishes its OWN cgroup identity, applied cap and memory.events
# baseline BEFORE it allocates. Everything written here is immune to the teardown
# race — by the time the kill happens these files are already on disk.
cat > "$FAKE_A/pytest" <<'EOF'
#!/usr/bin/env bash
CG=$(awk -F: '$1=="0"{print $3}' /proc/self/cgroup 2>/dev/null)
cat "/sys/fs/cgroup$CG/memory.max"      > "$DHX_EV/memory.max"      2>/dev/null
cat "/sys/fs/cgroup$CG/memory.swap.max" > "$DHX_EV/memory.swap.max" 2>/dev/null
cat "/sys/fs/cgroup$CG/memory.events"   > "$DHX_EV/events.pre"      2>/dev/null
printf '%s\n' "$CG" > "$DHX_EV/cgpath"
exec /usr/bin/python3 -c '
data = bytearray(256 * 1024 * 1024)
for i in range(0, len(data), 4096):
    data[i] = 1
'
EOF
chmod +x "$FAKE_A/pytest"

# [A4] EVIDENCE — read the kill counter INSIDE the scope, after the kill (2026-10-09).
#
# The kernel raises memory.events `oom_kill` BEFORE it sends the victim SIGKILL
# (mm/oom_kill.c __oom_kill_process: "Raise event before sending signal: task
# reaper must see this"), so a process that has reaped the victim reads a count
# that already includes the kill, at any host load. Scenario A's own shell is that
# reaper: the self-scope helper moved it into the scope, OOMPolicy=continue keeps it
# alive after the kill ([C2] asserts that), and while it lives the scope cannot be
# collected. This script runs as its child after the reap, so the read cannot race
# teardown. [A4] takes the delta against the workload's pre-allocation baseline, so
# a long-lived cgroup's old kills (the un-capping regression's cgroup) never count.
#
# 2026-10-09: the out-of-cgroup poller this replaced raced teardown. Its post-`done`
# read seldom ran (the scope was usually collected first: 0/5 runs at idle, 1/5 at
# load ~50), so [A4] rested on one poll landing between the kill and the removal.
# Under load it kept a pre-kill snapshot and failed `oom_kill=0` on runs whose
# journal records the kill (docs/decisions.md 2026-10-09). Keep this read in-scope.
cat > "$TMP/read-events-post" <<'EOF'
#!/usr/bin/env bash
CG=$(awk -F: '$1=="0"{print $3}' /proc/self/cgroup 2>/dev/null)
[ -n "$CG" ] || exit 0
cat "/sys/fs/cgroup$CG/memory.events" > "$DHX_EV/events.post" 2>/dev/null || exit 0
printf '%s\n' "$CG" > "$DHX_EV/cgpath.post"
EOF
chmod +x "$TMP/read-events-post"

# [A4] FALLBACK, positive-only: with no usable in-scope read (the shell died with
# the workload, or ran in another cgroup than the workload), the user journal's
# per-kill record for the unit (HP-081) still proves the kill, because it outlives
# the scope. Query by MESSAGE_ID, then match USER_UNIT exactly (HP-081: a `-u` glob
# costs seconds). A missing record proves nothing, so it never fails [A4].
J_KILL=fe6faa94e7774663a0da52717891d8ef   # "A process of this unit has been killed by the OOM killer."
J_FAILED=d9b373ed55a64feb8242e02dbe79a49c # "Failed with result ..." (OOMPolicy=stop)
# No clean-end record is asked for: "Deactivated successfully" (7ad2d189…) is LOG_DEBUG in a
# user manager, so at the default level a clean end is unjournaled (HP-081 2026-12-12) and
# a scope that ended without a kill simply polls to the bound below, ~2 s, then "not asserted".
journal_kill() {  # UNIT SINCE_EPOCH → 0 when the unit's per-kill record is journaled
  local unit="$1" since="$2" rows _try
  [ -n "$unit" ] || return 1
  command -v journalctl >/dev/null 2>&1 || return 1
  for _try in 1 2 3 4 5 6 7 8 9 10; do
    rows=$(timeout 5 journalctl --user --since "@$since" "MESSAGE_ID=$J_KILL" \
             "MESSAGE_ID=$J_FAILED" -o json --no-pager 2>/dev/null \
           | jq -r --arg u "$unit" 'select(.USER_UNIT == $u) | .MESSAGE_ID' 2>/dev/null)
    grep -qx "$J_KILL" <<< "$rows" && return 0
    [ -n "$rows" ] && return 1   # the unit ended and journaled no kill before it
    sleep 0.2
  done
  return 1
}

REW_A=$(get_rewrite "64M")
if seam empty-prefix && [ -n "$REW_A" ]; then
  # The HP-051 shape: an empty cap prefix, so the original runs in the CALLER's cgroup.
  REW_STRIPPED="${REW_A#*; }"
  [ "$REW_STRIPPED" != "$REW_A" ] || { echo "FAIL fixture: empty-prefix seam found no cap prefix in: $REW_A"; exit 1; }
  REW_A="$REW_STRIPPED"
fi
if [ -z "$REW_A" ]; then
  echo "FAIL [A] hook did not rewrite a bare 'pytest' command (cgroup available?)"; FAIL=$((FAIL+1))
else
  A_EXIT=0
  A_T0=$(date +%s)
  # The commands after the rewrite are load-bearing, not decoration.
  #
  # The self-scope helper moves THIS `bash -c` shell into the capped scope, and
  # pytest runs as its child. With commands following pytest, bash cannot exec
  # pytest in its own place, so bash itself reaps the killed pytest (its `Killed`
  # line goes to the /dev/null below) and exits 137 through `exit $rc`. Were pytest
  # exec'd, the probe's own shell would reap a killed direct child and print
  # "Killed  <full command line>" into otherwise-green output; stderr redirection
  # does not suppress that (measured 2026-08-12). Staying alive is also what lets
  # the shell run the in-scope [A4] read after the kill.
  A_CMD="$REW_A; rc=\$?"
  seam no-inscope || A_CMD="$A_CMD; $(printf '%q' "$TMP/read-events-post")"
  A_CMD="$A_CMD; exit \$rc"
  env "PATH=$FAKE_A:$PATH" "DHX_EV=$EV" bash -c "$A_CMD" >/dev/null 2>&1 || A_EXIT=$?

  A_CGPATH=$(cat "$EV/cgpath" 2>/dev/null)
  A_MEMMAX=$(cat "$EV/memory.max" 2>/dev/null)
  A_SWAPMAX=$(cat "$EV/memory.swap.max" 2>/dev/null)
  A_PRE=$(awk '$1 == "oom_kill" { print $2 }' "$EV/events.pre" 2>/dev/null)
  A_POST=$(awk '$1 == "oom_kill" { print $2 }' "$EV/events.post" 2>/dev/null)
  A_POSTCG=$(cat "$EV/cgpath.post" 2>/dev/null)

  # [A1] terminal status — 137 OR 143 (HP-045: the memory-kill status is not
  # categorical on this host). Anything else means the workload was not killed.
  case "$A_EXIT" in
    137|143)
      echo "OK   [A1] 256 MB pytest under 64 MB cap → killed (exit $A_EXIT; HP-045 allows 137|143)"
      PASS=$((PASS+1)) ;;
    *)
      echo "FAIL [A1] expected a kill status (137 or 143), got $A_EXIT"; FAIL=$((FAIL+1))
      echo "     rewrite: $REW_A" ;;
  esac

  # [A2] THE CAP WAS ACTUALLY APPLIED. This is the assertion that detects an
  # un-capping regression; a status check alone cannot.
  if [ "$A_MEMMAX" = "67108864" ] && [ "$A_SWAPMAX" = "0" ]; then
    echo "OK   [A2] workload ran under memory.max=67108864 (=64M) + memory.swap.max=0"
    PASS=$((PASS+1))
  else
    echo "FAIL [A2] cgroup did not carry the requested cap"; FAIL=$((FAIL+1))
    echo "     memory.max='${A_MEMMAX:-<unpublished>}' (want 67108864)"
    echo "     memory.swap.max='${A_SWAPMAX:-<unpublished>}' (want 0)"
  fi

  # [A3] it ran in a TRANSIENT SCOPE, not the caller's own cgroup. An empty
  # CGROUP_PREFIX regression (HP-051) leaves the workload in the probe's cgroup,
  # where memory.max is whatever the session cap happens to be.
  #
  # Re-anchored on the `dhx-cap-` prefix 2026-09-02 (was `run-*.scope`). The factory
  # names every scope it builds, so an anonymous `run-r<hex>.scope` reaching here
  # means the interceptor got a cap from somewhere OTHER than dhx-cgroup-cap.sh.
  case "$A_CGPATH" in
    */dhx-cap-[A-Za-z0-9]*.scope)
      echo "OK   [A3] scope cgroup is a NAMED transient scope: ${A_CGPATH##*/}"; PASS=$((PASS+1)) ;;
    *)
      echo "FAIL [A3] workload did not run in a transient dhx-cap-*.scope"; FAIL=$((FAIL+1))
      echo "     cgroup: '${A_CGPATH:-<unpublished>}'" ;;
  esac

  # [A5] the scope sits in dhxcap.slice, the 16G aggregate over every dhx-cap scope
  # (2026-10-22; DHX_CGROUP_SLICE in dhx-cgroup-cap.sh). The pre-change helper passed
  # no Slice=, so its scopes land in app.slice and fail here.
  case "$A_CGPATH" in
    */user@*.service/dhxcap.slice/dhx-cap-[A-Za-z0-9]*.scope)
      echo "OK   [A5] scope sits in the dhxcap.slice aggregate: ${A_CGPATH#*/user@*.service/}"; PASS=$((PASS+1)) ;;
    *)
      echo "FAIL [A5] scope is not in dhxcap.slice (the pre-2026-10-22 app.slice placement?)"; FAIL=$((FAIL+1))
      echo "     cgroup: '${A_CGPATH:-<unpublished>}'" ;;
  esac

  # [A4] the kill was the MEMORY controller's: oom_kill rose in the workload's own
  # cgroup, read inside it after the kill (see the [A4] EVIDENCE comment above). A
  # zero there is a real finding (killed while capped, but not by the memcg) and
  # fails. Without a usable in-scope read the journal may still prove the kill;
  # without either, [A4] is a SKIP, not asserted. [A2]+[A3] already prove the
  # cap applied, and a red that comes and goes with host load trains people to
  # ignore this assertion.
  A_UNIT="${A_CGPATH##*/}"
  if [ -n "$A_CGPATH" ] && [ "$A_POSTCG" = "$A_CGPATH" ] \
     && [[ "$A_PRE" =~ ^[0-9]+$ ]] && [[ "$A_POST" =~ ^[0-9]+$ ]]; then
    A_DELTA=$((A_POST - A_PRE))
    if [ "$A_DELTA" -gt 0 ]; then
      echo "OK   [A4] memory.events oom_kill +$A_DELTA in the workload's cgroup, read from inside it after the kill → the memory controller killed it"
      PASS=$((PASS+1))
    else
      echo "FAIL [A4] oom_kill +0 in the workload's cgroup, read from inside it after the workload ended — the memory controller killed nothing there"; FAIL=$((FAIL+1))
      echo "     before: $(tr '\n' ' ' < "$EV/events.pre" 2>/dev/null)"
      echo "     after:  $(tr '\n' ' ' < "$EV/events.post" 2>/dev/null)"
    fi
  else
    if [ -z "$A_POSTCG" ]; then A_WHY="no in-scope read after the kill"
    elif [ -z "$A_CGPATH" ]; then A_WHY="the workload never published its cgroup"
    else A_WHY="the in-scope read ran in '$A_POSTCG', not the workload's cgroup"; fi
    # Unobserved is a SKIP, never a counted pass (close review 2026-12-12, round 1): the
    # SKIP still keeps a load-dependent miss from reading red.
    if seam no-journal; then
      echo "SKIP [A4] oom_kill UNCAPTURED ($A_WHY; journal not consulted) — not asserted"
    elif journal_kill "$A_UNIT" "$((A_T0 - 2))"; then
      echo "OK   [A4] journal: $A_UNIT 'A process of this unit has been killed by the OOM killer.' ($A_WHY)"
      PASS=$((PASS+1))
    else
      echo "SKIP [A4] oom_kill UNCAPTURED ($A_WHY; no journal kill record) — not asserted"
    fi
  fi
fi

# ----------------------------------------------------------------------------
# Scenario B — exit-code preservation: tiny pytest exits 7 under 4G → exit 7.
# ----------------------------------------------------------------------------
FAKE_B="$TMP/bin-b"; mkdir -p "$FAKE_B"
cat > "$FAKE_B/pytest" <<'EOF'
#!/usr/bin/env bash
/usr/bin/python3 -c 'b = bytearray(1024 * 1024)'
exit 7
EOF
chmod +x "$FAKE_B/pytest"

REW_B=$(get_rewrite "4G")
if [ -z "$REW_B" ]; then
  echo "FAIL [B] hook did not rewrite 'pytest' for the 4G case"; FAIL=$((FAIL+1))
else
  B_EXIT=0
  env "PATH=$FAKE_B:$PATH" bash -c "$REW_B" >/dev/null 2>&1 || B_EXIT=$?
  if [ "$B_EXIT" -eq 7 ]; then
    echo "OK   [B] non-OOM pytest exit 7 propagates through the cgroup wrap"; PASS=$((PASS+1))
  else
    echo "FAIL [B] expected exit 7 (preserved), got $B_EXIT"; FAIL=$((FAIL+1))
    echo "     rewrite: $REW_B"
  fi
fi

# ----------------------------------------------------------------------------
# ----------------------------------------------------------------------------
# Scenario C (2026-10-06) — the cap reaches pytest inside a COMPOUND command.
# Since the self-scope rewrite the original runs top-level in the calling shell
# (the helper moved that shell into the scope), so a pytest that is NOT the first
# segment must still land in the capped dhx-cap-*.scope. Reuses FAKE_A (it
# publishes its cgroup + memory.max into $DHX_EV, then allocates 256 MB). With
# OOMPolicy=continue the trailing step still runs after the kill — the visible
# semantics the bash -c wrap had; the exit-0 hole stays tracked in its own brief.
# The `sleep 0.5` makes [C2] discriminate the policy: under the default
# OOMPolicy=stop systemd SIGTERMs the surviving shell inside that window (the
# pre-fix wrap fails [C2] this way), an instant trailing step can win the race.
# ----------------------------------------------------------------------------
EVC="$TMP/evidence-c"; mkdir -p "$EVC"
REW_C=$(printf '%s' '{"tool_input":{"command":"true; pytest; sleep 0.5; echo trail-ran"}}' \
  | env "DHX_PYTEST_CAP_MEM=64M" bash "$HOOK" 2>/dev/null \
  | jq -r '.hookSpecificOutput.updatedInput.command // empty' 2>/dev/null)
if [ -z "$REW_C" ]; then
  echo "FAIL [C] hook did not rewrite the compound command"; FAIL=$((FAIL+1))
else
  C_OUT=$(env "PATH=$FAKE_A:$PATH" "DHX_EV=$EVC" bash -c "$REW_C" 2>&1)
  C_CG=$(cat "$EVC/cgpath" 2>/dev/null); C_MEM=$(cat "$EVC/memory.max" 2>/dev/null)
  case "$C_CG" in
    */dhx-cap-[A-Za-z0-9]*.scope)
      if [ "$C_MEM" = "67108864" ]; then
        echo "OK   [C1] compound: pytest (2nd segment) ran in ${C_CG##*/} under memory.max=64M"; PASS=$((PASS+1))
      else echo "FAIL [C1] compound: scope found but memory.max='$C_MEM' (want 67108864)"; FAIL=$((FAIL+1)); fi ;;
    *) echo "FAIL [C1] compound: pytest did not run in a dhx-cap-*.scope (cgroup '${C_CG:-<unpublished>}')"; FAIL=$((FAIL+1)) ;;
  esac
  if grep -q 'trail-ran' <<< "$C_OUT" && grep -q 'Killed' <<< "$C_OUT"; then
    echo "OK   [C2] OOMPolicy=continue: pytest killed, the shell survived and ran the trailing step"; PASS=$((PASS+1))
  else echo "FAIL [C2] expected a 'Killed' report AND the trailing step: $(tr '\n' ' ' <<< "$C_OUT")"; FAIL=$((FAIL+1)); fi
fi

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
