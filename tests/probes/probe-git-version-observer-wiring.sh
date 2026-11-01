#!/usr/bin/env bash
# probe-git-version-observer-wiring.sh — the host git version-CHANGE observer's notice reaches the
# session THROUGH the real SessionStart dispatcher (decisions.md 2026-10-19 git-version-observer row).
#
# SAFE_FOR_LIVE: yes   (group A is a read-only grep of the in-repo dispatcher; every group-B run is
#                       inside bwrap with `/` bound READ-ONLY, a fresh tmpfs over /tmp, no network and
#                       its own pid namespace; the observer's stamp, notice log and version fixture
#                       live in one mktemp dir bound into the sandbox, removed on exit — the live
#                       ~/.local/state/dhx/git-version-seen is never read or written)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (3 sandboxed dispatcher runs, ~3 s)
# SUITE_TIMEOUT: 90
# CC-STDERR-EXEMPT: spawns no Claude Code child — the env is the byte-identity probe's measured
#   allowlist (2026-09-25): `env -i`, HOME=/tmp/probe-home with no ~/.local/bin/claude, no
#   CLAUDE_CODE_EXECPATH, DHX_KM_ACCEPTANCE_DISABLE=1, so dhx-km-acceptance.sh and
#   cc-check-update.js both exit before any spawn; the greps here read dispatcher STDOUT for the
#   observer's fixture strings only.
#
# WHY. The observer (cross-repo scripts/fleet/git-version-observer.sh) owns its nine behaviours and
# its own probe (cross-repo scripts/fleet/tests/probe-git-version-observer.sh). What only this repo can
# break is DELIVERY: the dispatcher line that runs it, and anything around that line that swallows
# stdout. Running the observer directly proves the observer, not the delivery — so group B runs the
# REAL dispatcher (operator steer 2026-10-19, pre-steer evidence
# reports/2026-10-19-presteer-git-version-observer-wiring-evidence/).
#
#   A. WIRING (unconditional): the line invokes the observer through ~/.claude/dhx-tools/, behind an
#      [ -e ] guard, under _dhx_child, with < /dev/null and a trailing || true, after the
#      cc-version-observer line, with stdout NOT redirected, and without a ~/repos/cross-repo path.
#   B. DELIVERY (conditional on an installed observer link at ~/.claude/dhx-tools/): the dispatcher
#      from THIS tree runs in the sandbox with the installed link copied into the fake HOME (so
#      readlink -f resolves into cross-repo exactly as in production), the session pinned attended,
#      QW_CELL absent (env -i), and the observer's git/manifest/stamp/log seams pointed at fixtures:
#        B1 first run (git 2.54.0) — baseline; no observer line on stdout
#        B2 git 2.55.0 — the notice, the self-test command and the keyed fixture brief on stdout
#        B3 NEGATIVE CONTROL — the same change through a dispatcher copy whose observer line ends in
#           >/dev/null (bind-mounted over the real path, repo untouched): the stamp DOES advance (the
#           observer ran) and the notice does NOT reach stdout — proof B2 measures delivery.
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
# INVARIANT: stdout must not be redirected on this line — the notice IS the deliverable.
if [[ "$L" != *'>/dev/null'* && "$L" != *'> /dev/null'* && "$L" != *'&>'* && "$L" != *'1>'* ]]; then
  ok "A5 stdout not redirected (the notice is the deliverable)"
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
BW=(bwrap --unshare-net --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp)
if ! command -v bwrap >/dev/null 2>&1 || ! "${BW[@]}" true 2>/dev/null; then
  fail "B capability: bwrap cannot build the read-only / no-network sandbox" "group B has nothing else to run"
  finish
fi

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-gvo-wiring-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/tools" "$T/fx/repo/.planning/backlog" "$T/state" || { echo "FAIL fixture setup: dirs"; exit 1; }
cp -P "$LINK" "$T/tools/git-version-observer.sh" || { echo "FAIL fixture setup: copy link"; exit 1; }
printf '#!/bin/sh\necho "git version $(cat /tmp/probe-fx/ver)"\n' > "$T/fx/git" && chmod +x "$T/fx/git"
printf -- '---\ntitle: keyed\ntrigger_when: "the next host git upgrade"\n---\n' > "$T/fx/repo/.planning/backlog/gvo-keyed.md"
printf '{"repos":[{"name":"probe-fx","path":"/tmp/probe-fx/repo"}]}\n' > "$T/fx/manifest.json"
sed 's#\(git-version-observer\.sh < /dev/null\) || true$#\1 >/dev/null || true#' "$DISPATCHER" > "$T/mut.sh"
grep -q 'git-version-observer\.sh < /dev/null >/dev/null || true' "$T/mut.sh" \
  || { echo "FAIL fixture setup: the negative-control mutation did not apply"; exit 1; }

STDIN='{"session_id":"probe-gvo-wiring","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-work","hook_event_name":"SessionStart","source":"startup"}'
# run <out> [dispatcher-override] — runs THIS tree's dispatcher in the sandbox; prints its rc
run() {
  local extra=()
  [ -n "${2:-}" ] && extra=(--ro-bind "$2" "$DISPATCHER")
  printf '%s' "$STDIN" | timeout "$_T40" "${BW[@]}" "${extra[@]}" \
    --dir /tmp/probe-home --dir /tmp/probe-home/.claude --ro-bind "$T/tools" /tmp/probe-home/.claude/dhx-tools \
    --bind "$T/fx" /tmp/probe-fx --bind "$T/state" /tmp/probe-state \
    --dir /tmp/probe-work --dir /tmp/probe-cache --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 CLAUDE_CODE_SESSION_ATTENDED=1 \
      GIT_OBS_GIT=/tmp/probe-fx/git GIT_OBS_MANIFEST=/tmp/probe-fx/manifest.json \
      GIT_OBS_STATE_FILE=/tmp/probe-state/seen GIT_OBS_LOG_FILE=/tmp/probe-state/notices.jsonl \
      bash "$DISPATCHER" > "$1" 2> "$1.err"
  echo $?
}

echo 2.54.0 > "$T/fx/ver"
rc=$(run "$T/b1.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && [ "$(cat "$T/state/seen" 2>/dev/null)" = 2.54.0 ] && ! grep -q 'git-version-observer' "$T/b1.out"; then
  ok "B1 baseline through the dispatcher: rc 0, stamp 2.54.0, no observer line on stdout"
else fail "B1 baseline through the dispatcher" "rc=$rc stamp=$(cat "$T/state/seen" 2>/dev/null) err=$(head -c 300 "$T/b1.out.err")"; fi

echo 2.55.0 > "$T/fx/ver"
rc=$(run "$T/b2.out")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$rc" = 0 ] && grep -q 'host git changed: 2.54.0 -> 2.55.0' "$T/b2.out" \
   && grep -q 'git-upgrade-selftest.sh' "$T/b2.out" && grep -q 'probe-fx: .planning/backlog/gvo-keyed.md' "$T/b2.out"; then
  ok "B2 a git change reaches the dispatcher's stdout: notice + self-test command + keyed brief"
else fail "B2 a git change reaches the dispatcher's stdout" "rc=$rc stdout-tail=$(tail -c 400 "$T/b2.out" | tr '\n' '|')"; fi

# Negative control: rewind the stamp, swallow the line's stdout, change again.
echo 2.55.0 > "$T/state/seen"; echo 2.56.0 > "$T/fx/ver"
rc=$(run "$T/b3.out" "$T/mut.sh")  # mkdir-gate: prints the dispatcher rc, never a path
if [ "$(cat "$T/state/seen" 2>/dev/null)" = 2.56.0 ] && ! grep -q 'host git changed' "$T/b3.out"; then
  ok "B3 negative control: with stdout discarded the observer still ran (stamp 2.56.0) but nothing reached the session"
else fail "B3 negative control" "rc=$rc stamp=$(cat "$T/state/seen" 2>/dev/null) notice-on-stdout=$(grep -c 'host git changed' "$T/b3.out")"; fi

finish
