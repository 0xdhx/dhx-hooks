#!/usr/bin/env bash
# probe-recovery-net-observer-wiring.sh — the recovery-net observer's notice reaches the session
# THROUGH the real SessionStart dispatcher (decisions.md 2026-10-20 recovery-net observer row).
#
# SAFE_FOR_LIVE: yes   (group A is a read-only grep of the in-repo dispatcher; every group-B run is
#                       inside bwrap with `/` bound READ-ONLY, a fresh tmpfs over /tmp, no network and
#                       its own pid namespace; the observer's repos root, trigger, manifest, stamp,
#                       notice log and cache live in one mktemp dir bound into the sandbox, removed on
#                       exit, and RN_OBS_NO_PRUNE=1 keeps the pruner from launching — the live
#                       ~/.local/state/dhx/recovery-net-* and ~/.cache/dhx/recovery-net.json are never
#                       read or written)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (4 sandboxed dispatcher runs, ~4 s)
# SUITE_TIMEOUT: 120
# CC-STDERR-EXEMPT: spawns no Claude Code child — the same env as probe-git-version-observer-wiring.sh
#   (`env -i`, HOME=/tmp/probe-home with no ~/.local/bin/claude, no CLAUDE_CODE_EXECPATH,
#   DHX_KM_ACCEPTANCE_DISABLE=1); the greps read dispatcher STDOUT for the observer's strings only.
#
# WHY. The observer (cross-repo scripts/fleet/recovery-net-observer.sh, 668ca5c09) owns its behaviour
# and its own probe (cross-repo scripts/fleet/tests/probe-recovery-net-ops.sh). What only this repo can
# break is DELIVERY: the dispatcher line that runs it and anything around it that swallows stdout. So,
# as for the git-version observer, group B runs the REAL dispatcher, not the observer.
#
#   A. WIRING (unconditional): the line invokes the observer through ~/.claude/dhx-tools/, behind an
#      [ -e ] guard, under _dhx_child, with < /dev/null and a trailing || true, after the
#      git-version-observer line, with stdout NOT redirected, and without a ~/repos/cross-repo path.
#   B. DELIVERY (conditional on an installed observer link at ~/.claude/dhx-tools/): THIS tree's
#      dispatcher in the sandbox, the link copied into the fake HOME (readlink -f resolves into
#      cross-repo exactly as in production), the session attended, every RN_* seam on fixtures: a
#      repos root holding `clean` (enrolled) and `wired` (enrolled, core.fsmonitor = the fixture
#      trigger, HookVersion 2), a fixture trigger whose sha256 the fixture manifest pins
#      (RN_ALLOW_NONROOT=1: the fixture cannot be root-owned), and a host identity uid_map
#      (RN_UID_MAP: bwrap is a guest user namespace, where the observer exits silently since
#      cross-repo 6eba36bb6 — without it the observer never runs and group B measures nothing).
#        B1 baseline — no observer line on stdout; the cache reads enrolled 2, wired 1, no faults
#        B2 a planted fail event in `wired`'s events.log — the FAILURES notice on stdout
#        B3 a planted fault (extensions.worktreeConfig on `clean`) — the wiring-fault notice on stdout
#        B4 NEGATIVE CONTROL — a second fault through a dispatcher copy whose observer line ends in
#           >/dev/null (bind-mounted over the real path, repo untouched): the stamp DOES advance and
#           the cache carries both faults (the observer ran) but no notice reaches stdout — proof B2
#           and B3 measure delivery.
set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T60=$(probe_scaled 60)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
PASS=0
FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

# ── A. Wiring ──
LINE=$(grep -n 'recovery-net-observer\.sh' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#')
N=$(printf '%s\n' "$LINE" | grep -c . )
if [ "$N" = 1 ]; then ok "A1 exactly one executable line invokes recovery-net-observer.sh"
else fail "A1 exactly one executable line invokes recovery-net-observer.sh" "found $N"; finish; fi
LNO=${LINE%%:*}; L=${LINE#*:}
[[ "$L" == '[ -e ~/.claude/dhx-tools/recovery-net-observer.sh ] && '* ]] \
  && ok "A2 behind the [ -e ~/.claude/dhx-tools/… ] existence guard" || fail "A2 existence guard" "$L"
[[ "$L" == *'_dhx_child recovery-net-observer bash ~/.claude/dhx-tools/recovery-net-observer.sh'* ]] \
  && ok "A3 under _dhx_child, through the dhx-tools install path" || fail "A3 _dhx_child + dhx-tools path" "$L"
[[ "$L" == *'< /dev/null || true' ]] && ok "A4 stdin from /dev/null, fail-open || true" || fail "A4 < /dev/null || true" "$L"
# INVARIANT: stdout must not be redirected on this line — the notice IS the deliverable.
if [[ "$L" != *'>/dev/null'* && "$L" != *'> /dev/null'* && "$L" != *'&>'* && "$L" != *'1>'* ]]; then
  ok "A5 stdout not redirected (the notice is the deliverable)"
else fail "A5 stdout not redirected" "$L"; fi
[[ "$L" != *'repos/cross-repo'* ]] && ok "A6 no cross-repo working-tree path" || fail "A6 no cross-repo working-tree path" "$L"
GV=$(grep -n 'git-version-observer\.sh' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#' | sed -n 1p); GV=${GV%%:*}
if [ -n "$GV" ] && [ "$LNO" -gt "$GV" ]; then ok "A7 placed after the git-version-observer line ($GV < $LNO)"
else fail "A7 placed after the git-version-observer line" "gv=$GV rn=$LNO"; fi

# ── B. Delivery through the real dispatcher ──
LINK="$HOME/.claude/dhx-tools/recovery-net-observer.sh"
if [ ! -L "$LINK" ] || [ ! -r "$(readlink -f "$LINK")" ]; then
  echo "SKIP B: no installed observer link at $LINK (cross-repo scripts/install-dhx-tools.sh provisions it)"
  finish
fi
BW=(bwrap --unshare-net --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp)
if ! command -v bwrap >/dev/null 2>&1 || ! "${BW[@]}" true 2>/dev/null; then
  fail "B capability: bwrap cannot build the read-only / no-network sandbox" "group B has nothing else to run"
  finish
fi

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-rno-wiring-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tools" "$T/fx/repos" "$T/state" || { echo "FAIL fixture setup: dirs"; exit 1; }
cp -P "$LINK" "$T/tools/recovery-net-observer.sh" || { echo "FAIL fixture setup: copy link"; exit 1; }
# Fixture repos: git with no global or system config, so nothing outside the fixture sets a scope.
G=(env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git)
FT=/tmp/probe-fx/trigger
for r in clean wired; do
  "${G[@]}" init -q "$T/fx/repos/$r" && "${G[@]}" -C "$T/fx/repos/$r" config reftxn.enrolled true \
    || { echo "FAIL fixture setup: repo $r"; exit 1; }
done
"${G[@]}" -C "$T/fx/repos/wired" config core.fsmonitor "$FT" \
  && "${G[@]}" -C "$T/fx/repos/wired" config core.fsmonitorHookVersion 2 \
  && mkdir -p "$T/fx/repos/wired/.git/recovery-net" && : > "$T/fx/repos/wired/.git/recovery-net/events.log" \
  || { echo "FAIL fixture setup: wired repo"; exit 1; }
printf '#!/bin/sh\nexit 0\n' > "$T/fx/trigger" && chmod 755 "$T/fx/trigger"
printf '         0          0 4294967295\n' > "$T/fx/uid_map" || { echo "FAIL fixture setup: uid_map"; exit 1; }
printf '{\n  "fsmonitor_trigger": {\n    "sha256": "%s"\n  }\n}\n' "$(sha256sum "$T/fx/trigger" | awk '{print $1}')" \
  > "$T/fx/manifest.json"
sed 's#\(recovery-net-observer\.sh < /dev/null\) || true$#\1 >/dev/null || true#' "$DISPATCHER" > "$T/mut.sh"
grep -q 'recovery-net-observer\.sh < /dev/null >/dev/null || true' "$T/mut.sh" \
  || { echo "FAIL fixture setup: the negative-control mutation did not apply"; exit 1; }

STDIN='{"session_id":"probe-rno-wiring","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-work","hook_event_name":"SessionStart","source":"startup"}'
# run <out> [dispatcher-override] — runs THIS tree's dispatcher in the sandbox; prints its rc
run() {
  local extra=()
  [ -n "${2:-}" ] && extra=(--ro-bind "$2" "$DISPATCHER")
  printf '%s' "$STDIN" | timeout "$_T60" "${BW[@]}" "${extra[@]}" \
    --dir /tmp/probe-home --dir /tmp/probe-home/.claude --ro-bind "$T/tools" /tmp/probe-home/.claude/dhx-tools \
    --bind "$T/fx" /tmp/probe-fx --bind "$T/state" /tmp/probe-state \
    --dir /tmp/probe-work --dir /tmp/probe-cache --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 CLAUDE_CODE_SESSION_ATTENDED=1 \
      GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
      RN_REPOS_ROOT=/tmp/probe-fx/repos RN_TRIGGER="$FT" RN_ROOT_MANIFEST=/tmp/probe-fx/manifest.json \
      RN_ALLOW_NONROOT=1 RN_UID_MAP=/tmp/probe-fx/uid_map RN_OBS_NO_PRUNE=1 RN_OBS_STATE_DIR=/tmp/probe-state \
      RN_OBS_CACHE_FILE=/tmp/probe-state/recovery-net.json \
      bash "$DISPATCHER" > "$1" 2> "$1.err"
  echo $?
}
cache() { jq -c "$1" "$T/state/recovery-net.json" 2>/dev/null; }
stamp() { cat "$T/state/recovery-net-seen" 2>/dev/null; }

rc=$(run "$T/b1.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && [ -n "$(stamp)" ] && ! grep -q 'recovery-net-observer' "$T/b1.out" \
   && [ "$(cache '[.enrolled,.wired,.fail_events_7d,.trigger,(.faults|length)]')" = '[2,1,0,"ok",0]' ]; then
  ok "B1 baseline through the dispatcher: rc 0, stamp written, cache enrolled 2 / wired 1 / clean, no observer line"
else fail "B1 baseline through the dispatcher" "rc=$rc stamp=$(stamp) cache=$(cache .) err=$(head -c 300 "$T/b1.out.err")"; fi

printf '%s\tfail\tprobe planted\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$T/fx/repos/wired/.git/recovery-net/events.log"
rc=$(run "$T/b2.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && grep -q '^\[recovery-net-observer\] the recovery net' "$T/b2.out" \
   && grep -q 'snapshot FAILURES in the last 7 days: wired=1' "$T/b2.out" && [ "$(cache .fail_events_7d)" = 1 ]; then
  ok "B2 a planted fail event reaches the dispatcher's stdout: notice + FAILURES line naming wired=1"
else fail "B2 a planted fail event reaches the dispatcher's stdout" "rc=$rc stdout-tail=$(tail -c 400 "$T/b2.out" | tr '\n' '|')"; fi

"${G[@]}" -C "$T/fx/repos/clean" config extensions.worktreeConfig true
rc=$(run "$T/b3.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && grep -q 'wiring fault: clean: .*extensions.worktreeConfig true' "$T/b3.out" \
   && [ "$(cache '.faults|length')" = 1 ]; then
  ok "B3 a planted wiring fault (extensions.worktreeConfig) reaches the dispatcher's stdout"
else fail "B3 a planted wiring fault reaches the dispatcher's stdout" "rc=$rc stdout-tail=$(tail -c 400 "$T/b3.out" | tr '\n' '|') cache=$(cache .faults)"; fi

# Negative control: a second fault (a core.fsmonitor that is not the trigger), stdout swallowed.
before=$(stamp)
"${G[@]}" -C "$T/fx/repos/clean" config core.fsmonitor /bin/true
rc=$(run "$T/b4.out" "$T/mut.sh")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$(stamp)" != "$before" ] && [ "$(cache '.faults|length')" = 2 ] && ! grep -q 'recovery-net-observer' "$T/b4.out"; then
  ok "B4 negative control: with stdout discarded the observer still ran (stamp advanced, 2 faults cached) but nothing reached the session"
else fail "B4 negative control" "rc=$rc stamp-moved=$([ "$(stamp)" != "$before" ] && echo y || echo n) faults=$(cache '.faults|length') notice-on-stdout=$(grep -c 'recovery-net-observer' "$T/b4.out")"; fi

finish
