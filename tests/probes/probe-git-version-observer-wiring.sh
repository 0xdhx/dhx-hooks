#!/usr/bin/env bash
# probe-git-version-observer-wiring.sh — the host git version-CHANGE observer runs THROUGH the real
# SessionStart dispatcher and hands its notice to the hub (decisions.md 2026-10-19 git-version-observer
# row; hub-handoff contract 2026-12-04).
#
# SAFE_FOR_LIVE: yes   (group A is a read-only grep of the in-repo dispatcher; every group-B run is
#                       inside bwrap with `/` bound READ-ONLY, a fresh tmpfs over /tmp, no network and
#                       its own pid namespace; the observer's stamp, notice log, version fixture and
#                       fixture hub (OBS_HUB_ROOT) live in one mktemp dir bound into the sandbox, removed
#                       on exit — the live ~/.local/state/dhx/git-version-seen and the live hub outbox are
#                       never read or written)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (4 sandboxed dispatcher runs, ~4 s)
# SUITE_TIMEOUT: 90
# CC-STDERR-EXEMPT: spawns no Claude Code child — the env is the byte-identity probe's measured
#   allowlist (2026-09-25): `env -i`, HOME=/tmp/probe-home with no ~/.local/bin/claude, no
#   CLAUDE_CODE_EXECPATH, DHX_KM_ACCEPTANCE_DISABLE=1, so dhx-km-acceptance.sh and
#   cc-check-update.js both exit before any spawn; the greps here read dispatcher STDOUT for the
#   observer's fixture strings only.
#
# WHY. The observer (cross-repo scripts/fleet/git-version-observer.sh) owns its behaviours and its own
# probe (cross-repo scripts/fleet/tests/probe-git-version-observer.sh). What only this repo can break
# is the dispatcher line that runs it, and anything around that line that swallows stdout — so group B
# runs the REAL dispatcher, not the observer (operator steer 2026-10-19, pre-steer evidence
# reports/2026-10-19-presteer-git-version-observer-wiring-evidence/).
#
# THE CONTRACT (cross-repo 2026-12-04, brief .planning/backlog/2026-11-21-attended-only-fleet-
# observers-hand-their-notices-to-the-hub.md): in ANY session mode the observer appends one `notice`
# to the hub (producer `observers`, outbox <OBS_HUB_ROOT>/watch/outbox/observers.jsonl) and its
# stdout stays EMPTY; it prints ONE `hub handoff FAILED` line, and keeps its stamp, only when the
# append fails. That failure line is the session-visible fallback, which is why stdout must still
# reach the session. A sandboxed GIT_OBS_STATE_FILE with no OBS_HUB_ROOT refuses the hub (the
# observer lib's SANDBOX RULE), which is how B3/B4 provoke the failure line without touching a hub.
#
#   A. WIRING (unconditional): the line invokes the observer through ~/.claude/dhx-tools/, behind an
#      [ -e ] guard, under _dhx_child, with < /dev/null and a trailing || true, after the
#      cc-version-observer line, with stdout NOT redirected, and without a ~/repos/cross-repo path.
#   B. DELIVERY (conditional on an installed observer link at ~/.claude/dhx-tools/): the dispatcher
#      from THIS tree runs in the sandbox with the installed link copied into the fake HOME (so
#      readlink -f resolves into cross-repo exactly as in production), QW_CELL absent (env -i), the
#      session pinned UNATTENDED (CLAUDE_CODE_SESSION_ATTENDED=0: the hand-off must not depend on a
#      person being present), and the observer's git/manifest/stamp/log/hub seams on fixtures:
#        B1 first run (git 2.54.0) — baseline; nothing in the hub, no observer line on stdout
#        B2 git 2.55.0 — ONE hub notice naming the transition, the self-test command and the keyed
#           fixture brief; stamp advanced; no observer line on stdout
#        B3 no OBS_HUB_ROOT, git 2.56.0 — the refused handoff's FAILURE line reaches the dispatcher's
#           stdout and the stamp stays at 2.55.0
#        B4 NEGATIVE CONTROL — the same failure through a dispatcher copy whose observer line ends in
#           >/dev/null (bind-mounted over the real path, repo untouched): the observer ran (the
#           fixture git counted a call) and the stamp stayed, but the failure line did NOT reach
#           stdout — proof B3 measures delivery.
set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T40=$(probe_scaled 40)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
PASS=0
FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

# ── A. Wiring ──
LINE=$(grep -n 'git-version-observer\.sh' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#')
N=$(printf '%s\n' "$LINE" | grep -c . )
if [ "$N" = 1 ]; then ok "A1 exactly one executable line invokes git-version-observer.sh"
else fail "A1 exactly one executable line invokes git-version-observer.sh" "found $N"; finish; fi
LNO=${LINE%%:*}; L=${LINE#*:}
[[ "$L" == '[ -e ~/.claude/dhx-tools/git-version-observer.sh ] && '* ]] \
  && ok "A2 behind the [ -e ~/.claude/dhx-tools/… ] existence guard" || fail "A2 existence guard" "$L"
[[ "$L" == *'_dhx_child git-version-observer bash ~/.claude/dhx-tools/git-version-observer.sh'* ]] \
  && ok "A3 under _dhx_child, through the dhx-tools install path" || fail "A3 _dhx_child + dhx-tools path" "$L"
[[ "$L" == *'< /dev/null || true' ]] && ok "A4 stdin from /dev/null, fail-open || true" || fail "A4 < /dev/null || true" "$L"
# INVARIANT: stdout must not be redirected on this line — a failed hub handoff prints its one line
# there, and it is the only session-visible sign that the hub never received the transition.
if [[ "$L" != *'>/dev/null'* && "$L" != *'> /dev/null'* && "$L" != *'&>'* && "$L" != *'1>'* ]]; then
  ok "A5 stdout not redirected (the handoff-failure line must reach the session)"
else fail "A5 stdout not redirected" "$L"; fi
[[ "$L" != *'repos/cross-repo'* ]] && ok "A6 no cross-repo working-tree path" || fail "A6 no cross-repo working-tree path" "$L"
CC=$(grep -n 'cc-version-observer\.sh' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#' | sed -n 1p); CC=${CC%%:*}
if [ -n "$CC" ] && [ "$LNO" -gt "$CC" ]; then ok "A7 placed after the cc-version-observer line ($CC < $LNO)"
else fail "A7 placed after the cc-version-observer line" "cc=$CC git=$LNO"; fi

# ── B. Delivery through the real dispatcher ──
LINK="$HOME/.claude/dhx-tools/git-version-observer.sh"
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

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-gvo-wiring-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tools" "$T/fx/repo/.planning/backlog" "$T/state" "$T/hub" || { echo "FAIL fixture setup: dirs"; exit 1; }
cp -P "$LINK" "$T/tools/git-version-observer.sh" || { echo "FAIL fixture setup: copy link"; exit 1; }
# The fixture git counts its calls: on the failure path the observer writes nothing, so B4's only
# proof that the observer RAN is this counter. Nothing but the observer calls GIT_OBS_GIT.
printf '#!/bin/sh\necho x >> /tmp/probe-fx/git-calls\necho "git version $(cat /tmp/probe-fx/ver)"\n' > "$T/fx/git" \
  && chmod +x "$T/fx/git"
printf -- '---\ntitle: keyed\ntrigger_when: "the next host git upgrade"\n---\n' > "$T/fx/repo/.planning/backlog/gvo-keyed.md"
printf '{"repos":[{"name":"probe-fx","path":"/tmp/probe-fx/repo"}]}\n' > "$T/fx/manifest.json"
sed 's#\(git-version-observer\.sh < /dev/null\) || true$#\1 >/dev/null || true#' "$DISPATCHER" > "$T/mut.sh"
grep -q 'git-version-observer\.sh < /dev/null >/dev/null || true' "$T/mut.sh" \
  || { echo "FAIL fixture setup: the negative-control mutation did not apply"; exit 1; }

STDIN='{"session_id":"probe-gvo-wiring","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-work","hook_event_name":"SessionStart","source":"startup"}'
# run <out> [dispatcher-override] [nohub] — runs THIS tree's dispatcher in the sandbox; prints its rc.
# The fixture hub is always bound; OBS_HUB_ROOT names it unless $3 is "nohub".
run() {
  local extra=() hub=(OBS_HUB_ROOT=/tmp/probe-hub)
  [ -n "${2:-}" ] && extra=(--ro-bind "$2" "$DISPATCHER")
  [ "${3:-}" = nohub ] && hub=()
  printf '%s' "$STDIN" | timeout "$_T40" "${BW[@]}" "${extra[@]}" \
    --dir /tmp/probe-home --dir /tmp/probe-home/.claude --ro-bind "$T/tools" /tmp/probe-home/.claude/dhx-tools \
    --bind "$T/fx" /tmp/probe-fx --bind "$T/state" /tmp/probe-state --bind "$T/hub" /tmp/probe-hub \
    --dir /tmp/probe-work --dir /tmp/probe-cache --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 CLAUDE_CODE_SESSION_ATTENDED=0 "${hub[@]}" \
      GIT_OBS_GIT=/tmp/probe-fx/git GIT_OBS_MANIFEST=/tmp/probe-fx/manifest.json \
      GIT_OBS_STATE_FILE=/tmp/probe-state/seen GIT_OBS_LOG_FILE=/tmp/probe-state/notices.jsonl \
      bash "$DISPATCHER" > "$1" 2> "$1.err"
  echo $?
}

OUTBOX="$T/hub/watch/outbox/observers.jsonl"
# notices [jq-filter] — the observers' notice records in the fixture outbox, one compact JSON per line.
notices() { jq -c 'select(type == "object" and .kind == "notice")' "$OUTBOX" 2>/dev/null; }
calls() { wc -l < "$T/fx/git-calls" 2>/dev/null || echo 0; }

echo 2.54.0 > "$T/fx/ver"
rc=$(run "$T/b1.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && [ "$(cat "$T/state/seen" 2>/dev/null)" = 2.54.0 ] && ! grep -q 'git-version-observer' "$T/b1.out" \
   && [ -z "$(notices)" ]; then
  ok "B1 baseline through the dispatcher: rc 0, stamp 2.54.0, nothing in the hub, no observer line on stdout"
else fail "B1 baseline through the dispatcher" "rc=$rc stamp=$(cat "$T/state/seen" 2>/dev/null) notices=$(notices | wc -l) err=$(head -c 300 "$T/b1.out.err")"; fi

echo 2.55.0 > "$T/fx/ver"
rc=$(run "$T/b2.out")  # mkdir-gate: prints the dispatcher rc, never a path
n=$(notices | wc -l)
rec=$(notices | jq -c 'select(.subject == "observers:git-version:2.55.0")')
if [ "$rc" = 0 ] && [ "$n" = 1 ] && [ -n "$rec" ] && [ "$(cat "$T/state/seen" 2>/dev/null)" = 2.55.0 ] \
   && jq -e '(.title | contains("2.54.0 -> 2.55.0")) and (.body | contains("git-upgrade-selftest.sh"))
             and (.body | contains("probe-fx: .planning/backlog/gvo-keyed.md"))' <<<"$rec" >/dev/null \
   && ! grep -q 'git-version-observer' "$T/b2.out"; then
  ok "B2 a git change through the dispatcher: ONE hub notice (transition + self-test + keyed brief), stamp 2.55.0, stdout clean"
else fail "B2 a git change through the dispatcher hands the hub one notice" \
  "rc=$rc notices=$n stamp=$(cat "$T/state/seen" 2>/dev/null) rec=$(head -c 200 <<<"$rec") stdout-tail=$(tail -c 300 "$T/b2.out" | tr '\n' '|')"; fi

# B3: no fixture hub -> the observer's sandbox rule refuses the handoff; its one line must reach stdout.
echo 2.56.0 > "$T/fx/ver"
rc=$(run "$T/b3.out" "" nohub)  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && [ "$(grep -c '^\[git-version-observer\] hub handoff FAILED for host git 2\.55\.0 -> 2\.56\.0' "$T/b3.out")" = 1 ] \
   && [ "$(cat "$T/state/seen" 2>/dev/null)" = 2.55.0 ] && [ "$(notices | wc -l)" = 1 ]; then
  ok "B3 a failed handoff's one line reaches the dispatcher's stdout, and the stamp stays at 2.55.0"
else fail "B3 a failed handoff's line reaches the dispatcher's stdout" \
  "rc=$rc stamp=$(cat "$T/state/seen" 2>/dev/null) notices=$(notices | wc -l) stdout-tail=$(tail -c 300 "$T/b3.out" | tr '\n' '|')"; fi

# Negative control: the same failure, the line's stdout swallowed.
c0=$(calls)
rc=$(run "$T/b4.out" "$T/mut.sh" nohub)  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$(calls)" -gt "$c0" ] && [ "$(cat "$T/state/seen" 2>/dev/null)" = 2.55.0 ] && ! grep -q 'git-version-observer' "$T/b4.out"; then
  ok "B4 negative control: with stdout discarded the observer still ran (fixture git called) and failed, but no line reached the session"
else fail "B4 negative control" "rc=$rc git-calls $c0 -> $(calls) stamp=$(cat "$T/state/seen" 2>/dev/null) line-on-stdout=$(grep -c 'git-version-observer' "$T/b4.out")"; fi

finish
