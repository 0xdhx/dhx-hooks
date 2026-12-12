#!/usr/bin/env bash
# probe-recovery-net-observer-wiring.sh — the recovery-net observer runs THROUGH the real SessionStart
# dispatcher and hands its alert to the hub (decisions.md 2026-10-20 recovery-net observer row;
# hub-handoff contract 2026-12-04).
#
# SAFE_FOR_LIVE: yes   (group A is a read-only grep of the in-repo dispatcher; every group-B run is
#                       inside bwrap with `/` bound READ-ONLY, a fresh tmpfs over /tmp, no network and
#                       its own pid namespace; the observer's repos root, trigger, manifest, stamp,
#                       notice log, cache and fixture hub (OBS_HUB_ROOT) live in one mktemp dir bound
#                       into the sandbox, removed on exit, and RN_OBS_NO_PRUNE=1 keeps the pruner from
#                       launching — the live ~/.local/state/dhx/recovery-net-*, ~/.cache/dhx/recovery-net.json
#                       and the live hub outbox are never read or written)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (5 sandboxed dispatcher runs, ~5 s)
# SUITE_TIMEOUT: 120
# CC-STDERR-EXEMPT: spawns no Claude Code child — the same env as probe-git-version-observer-wiring.sh
#   (`env -i`, HOME=/tmp/probe-home with no ~/.local/bin/claude, no CLAUDE_CODE_EXECPATH,
#   DHX_KM_ACCEPTANCE_DISABLE=1); the greps read dispatcher STDOUT for the observer's strings only.
#
# WHY. The observer (cross-repo scripts/fleet/recovery-net-observer.sh, 668ca5c09) owns its behaviour
# and its own probe (cross-repo scripts/fleet/tests/probe-recovery-net-ops.sh). What only this repo can
# break is the dispatcher line that runs it and anything around it that swallows stdout. So, as for
# the git-version observer, group B runs the REAL dispatcher, not the observer.
#
# THE CONTRACT (cross-repo 2026-12-04, brief .planning/backlog/2026-11-21-attended-only-fleet-
# observers-hand-their-notices-to-the-hub.md): in ANY session mode a worsening is a hub ALERT of
# producer `observers`, key `rnet:<12 hex>` (outbox <OBS_HUB_ROOT>/watch/outbox/observers.jsonl), and
# the observer's stdout stays EMPTY; it prints ONE `hub handoff FAILED` line, and keeps its stamp, only
# when a hub call fails. That line is the session-visible fallback, which is why stdout must still
# reach the session. A sandboxed RN_OBS_STATE_DIR with no OBS_HUB_ROOT refuses the hub (the observer
# lib's SANDBOX RULE), which is how B4/B5 provoke the failure line without touching a hub.
#
#   A. WIRING (unconditional): the line invokes the observer through ~/.claude/dhx-tools/, behind an
#      [ -e ] guard, under _dhx_child, with < /dev/null and a trailing || true, after the
#      git-version-observer line, with stdout NOT redirected, and without a ~/repos/cross-repo path.
#   B. DELIVERY (conditional on an installed observer link at ~/.claude/dhx-tools/): THIS tree's
#      dispatcher in the sandbox, the link copied into the fake HOME (readlink -f resolves into
#      cross-repo exactly as in production), the session pinned UNATTENDED
#      (CLAUDE_CODE_SESSION_ATTENDED=0: the hand-off must not depend on a person being present), every
#      RN_* seam on fixtures: a repos root holding `clean` (enrolled) and `wired` (enrolled,
#      core.fsmonitor = the fixture trigger, HookVersion 2), a fixture trigger whose sha256 the fixture
#      manifest pins (RN_ALLOW_NONROOT=1: the fixture cannot be root-owned), and a host identity
#      uid_map (RN_UID_MAP: bwrap is a guest user namespace, where the observer exits silently since
#      cross-repo 6eba36bb6 — without it the observer never runs and group B measures nothing).
#        B1 baseline — nothing in the hub, no observer line on stdout; the cache reads enrolled 2,
#           wired 1, no faults
#        B2 a planted fail event in `wired`'s events.log — ONE open `rnet:` alert naming wired=1
#        B3 a planted fault (extensions.worktreeConfig on `clean`) — a new open `rnet:` alert naming
#           the wiring fault, the B2 alert closed, stdout clean
#        B4 no OBS_HUB_ROOT, a second fault — the refused handoff's FAILURE line reaches the
#           dispatcher's stdout and the stamp stays
#        B5 NEGATIVE CONTROL — the same failure plus a second fail event, through a dispatcher copy
#           whose observer line ends in >/dev/null (bind-mounted over the real path, repo untouched):
#           the observer ran (the cache counts 2 fail events) and the stamp stayed, but the failure
#           line did NOT reach stdout — proof B4 measures delivery.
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
# INVARIANT: stdout must not be redirected on this line — a failed hub handoff prints its one line
# there, and it is the only session-visible sign that the hub never received the alert.
if [[ "$L" != *'>/dev/null'* && "$L" != *'> /dev/null'* && "$L" != *'&>'* && "$L" != *'1>'* ]]; then
  ok "A5 stdout not redirected (the handoff-failure line must reach the session)"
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
# The tmpfs over /tmp would hide this tree when it lives under /tmp (a clone in $TMPDIR); re-binding
# it read-only at its own path restores the view a run from anywhere else gets through `/`, nothing more.
BW=(bwrap --unshare-net --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp
    --ro-bind "$REPO" "$REPO")
if ! command -v bwrap >/dev/null 2>&1 || ! "${BW[@]}" true 2>/dev/null; then
  fail "B capability: bwrap cannot build the read-only / no-network sandbox" "group B has nothing else to run"
  finish
fi

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-rno-wiring-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tools" "$T/fx/repos" "$T/state" "$T/hub" || { echo "FAIL fixture setup: dirs"; exit 1; }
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
# run <out> [dispatcher-override] [nohub] — runs THIS tree's dispatcher in the sandbox; prints its rc.
# The fixture hub is always bound; OBS_HUB_ROOT names it unless $3 is "nohub".
run() {
  local extra=() hub=(OBS_HUB_ROOT=/tmp/probe-hub)
  [ -n "${2:-}" ] && extra=(--ro-bind "$2" "$DISPATCHER")
  [ "${3:-}" = nohub ] && hub=()
  printf '%s' "$STDIN" | timeout "$_T60" "${BW[@]}" "${extra[@]}" \
    --dir /tmp/probe-home --dir /tmp/probe-home/.claude --ro-bind "$T/tools" /tmp/probe-home/.claude/dhx-tools \
    --bind "$T/fx" /tmp/probe-fx --bind "$T/state" /tmp/probe-state --bind "$T/hub" /tmp/probe-hub \
    --dir /tmp/probe-work --dir /tmp/probe-cache --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 CLAUDE_CODE_SESSION_ATTENDED=0 "${hub[@]}" \
      GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
      RN_REPOS_ROOT=/tmp/probe-fx/repos RN_TRIGGER="$FT" RN_ROOT_MANIFEST=/tmp/probe-fx/manifest.json \
      RN_ALLOW_NONROOT=1 RN_UID_MAP=/tmp/probe-fx/uid_map RN_OBS_NO_PRUNE=1 RN_OBS_STATE_DIR=/tmp/probe-state \
      RN_OBS_CACHE_FILE=/tmp/probe-state/recovery-net.json \
      bash "$DISPATCHER" > "$1" 2> "$1.err"
  echo $?
}
cache() { jq -c "$1" "$T/state/recovery-net.json" 2>/dev/null; }
stamp() { cat "$T/state/recovery-net-seen" 2>/dev/null; }

OUTBOX="$T/hub/watch/outbox/observers.jsonl"
# alerts — the observers' alert records in the fixture outbox, one compact JSON per line.
alerts() { jq -c 'select(type == "object" and .kind == "alert")' "$OUTBOX" 2>/dev/null; }
# open_rnet — the rnet keys whose last record is `fired` (bare key, no producer prefix or #n).
open_rnet() {
  alerts | jq -rs 'map(select(.dedupe_key | startswith("observers:rnet:")))
    | group_by(.dedupe_key | sub("#[0-9]+$"; "")) | map(last) | map(select(.transition == "fired"))
    | .[].dedupe_key' 2>/dev/null
}
fired_body() { alerts | jq -rs --arg k "$1" 'map(select(.dedupe_key == $k and .transition == "fired")) | last | .body // ""'; }

rc=$(run "$T/b1.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && [ -n "$(stamp)" ] && ! grep -q 'recovery-net-observer' "$T/b1.out" && [ -z "$(alerts)" ] \
   && [ "$(cache '[.enrolled,.wired,.fail_events_7d,.trigger,(.faults|length)]')" = '[2,1,0,"ok",0]' ]; then
  ok "B1 baseline through the dispatcher: rc 0, stamp written, cache enrolled 2 / wired 1 / clean, nothing in the hub, no observer line"
else fail "B1 baseline through the dispatcher" "rc=$rc stamp=$(stamp) alerts=$(alerts | wc -l) cache=$(cache .) err=$(head -c 300 "$T/b1.out.err")"; fi

printf '%s\tfail\tprobe planted\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$T/fx/repos/wired/.git/recovery-net/events.log"
rc=$(run "$T/b2.out")  # mkdir-gate: prints the dispatcher rc, never a path
K2=$(open_rnet)
if [ "$rc" = 0 ] && [ "$(grep -c . <<<"$K2")" = 1 ] && [[ "$K2" =~ ^observers:rnet:[0-9a-f]{12}#1$ ]] \
   && grep -q 'Snapshot FAILURES in the last 7 days: wired=1' <<<"$(fired_body "$K2")" \
   && [ "$(cache .fail_events_7d)" = 1 ] && ! grep -q 'recovery-net-observer' "$T/b2.out"; then
  ok "B2 a planted fail event through the dispatcher: ONE open rnet alert naming wired=1, stdout clean"
else fail "B2 a planted fail event hands the hub one rnet alert" "rc=$rc open=[$K2] body=$(fired_body "${K2%%$'\n'*}" | head -c 200) stdout-tail=$(tail -c 300 "$T/b2.out" | tr '\n' '|')"; fi

"${G[@]}" -C "$T/fx/repos/clean" config extensions.worktreeConfig true
rc=$(run "$T/b3.out")  # mkdir-gate: prints the dispatcher rc, never a path
K3=$(open_rnet)
if [ "$rc" = 0 ] && [ "$(grep -c . <<<"$K3")" = 1 ] && [ "$K3" != "$K2" ] && [[ "$K3" =~ ^observers:rnet:[0-9a-f]{12}#1$ ]] \
   && grep -q 'Wiring fault: clean: .*extensions.worktreeConfig true' <<<"$(fired_body "$K3")" \
   && [ "$(cache '.faults|length')" = 1 ] && ! grep -q 'recovery-net-observer' "$T/b3.out"; then
  ok "B3 a planted wiring fault (extensions.worktreeConfig): a new rnet alert names it, the B2 alert is closed, stdout clean"
else fail "B3 a planted wiring fault hands the hub a new rnet alert" "rc=$rc open=[$K3] was=[$K2] cache=$(cache .faults) stdout-tail=$(tail -c 300 "$T/b3.out" | tr '\n' '|')"; fi

# B4: no fixture hub -> the observer's sandbox rule refuses the handoff; its one line must reach stdout.
before=$(stamp); nalerts=$(alerts | wc -l)
"${G[@]}" -C "$T/fx/repos/clean" config core.fsmonitor /bin/true
rc=$(run "$T/b4.out" "" nohub)  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && [ "$(grep -c '^\[recovery-net-observer\] hub handoff FAILED' "$T/b4.out")" = 1 ] \
   && [ "$(stamp)" = "$before" ] && [ "$(cache '.faults|length')" = 2 ] && [ "$(alerts | wc -l)" = "$nalerts" ]; then
  ok "B4 a failed handoff's one line reaches the dispatcher's stdout, and the stamp stays"
else fail "B4 a failed handoff's line reaches the dispatcher's stdout" "rc=$rc stamp-moved=$([ "$(stamp)" != "$before" ] && echo y || echo n) faults=$(cache '.faults|length') stdout-tail=$(tail -c 300 "$T/b4.out" | tr '\n' '|')"; fi

# Negative control: the same failure (plus a second fail event, so the cache proves this run), the
# line's stdout swallowed.
printf '%s\tfail\tprobe planted 2\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$T/fx/repos/wired/.git/recovery-net/events.log"
rc=$(run "$T/b5.out" "$T/mut.sh" nohub)  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$(cache .fail_events_7d)" = 2 ] && [ "$(stamp)" = "$before" ] && ! grep -q 'recovery-net-observer' "$T/b5.out"; then
  ok "B5 negative control: with stdout discarded the observer still ran (cache counts 2 fail events) and failed, but no line reached the session"
else fail "B5 negative control" "rc=$rc fail_events=$(cache .fail_events_7d) stamp-moved=$([ "$(stamp)" != "$before" ] && echo y || echo n) line-on-stdout=$(grep -c 'recovery-net-observer' "$T/b5.out")"; fi

finish
