#!/usr/bin/env bash
# SAFE_FOR_LIVE: yes  (read-only grep of the in-repo dispatcher; behavioral smoke
#   runs the observer with CC_OBS_STATE_FILE / CC_BIN_LINK / CC_OBS_MANIFEST seams
#   and the hub seam OBS_HUB_ROOT pointed at a mktemp sandbox — never reads or
#   writes the live ~/.local/state/dhx/cc-version-seen, ~/.local/bin/claude or the
#   live hub outbox)
# SUITE_TIMEOUT: 90  (5.3 s wall / 8.1 CPU-s quiet, 18 s wall at load ~25, measured
#   2026-12-04: every observer run now spawns dhx-hub-emit for its heartbeat and its
#   fire/close, and T8 forks eight of them at once; the runner's default is 30 s)
#
# Exercises the SessionStart wiring of the fleet CC version-CHANGE observer
# (cross-repo scripts/fleet/cc-version-observer.sh), wired into the hooks-repo
# dispatcher (dhx-plugin/plugins/dhx/hooks/session-start.sh) via the
# ~/.claude/dhx-tools/ indirection — the same provisioning shape the sibling
# cc-version-guard.sh had (run by hand since 2026-11-21), NOT a direct ~/repos/cross-repo/ path.
#
# Sibling to probe-cc-version-guard-wiring.sh, and deliberately its inverse: the
# guard is a pin-LOCK whose correct behavior on an ordinary bump is SILENCE; the
# observer reports exactly once per CHANGE. Group B therefore asserts the opposite
# polarity from the guard probe's — no record on T3 is the failure mode, not the pass.
#
# THE CONTRACT (cross-repo 2026-12-04, brief .planning/backlog/2026-11-21-attended-only-
# fleet-observers-hand-their-notices-to-the-hub.md). The observer no longer prints its
# notice and no longer gates on CLAUDE_CODE_SESSION_ATTENDED: in ANY session mode it
# hands the hub ONE record per transition (producer `observers`; a bump with a keyed
# brief is the alert `cc-bump:<new>`, a `fire`, and the same run closes the previous
# bump's key), advances its stamp only after the append lands, and keeps stdout EMPTY.
# It prints ONE `hub handoff FAILED` line, and keeps its stamp, only when the append
# fails. A `fire` on an already-open key appends nothing, so a duplicate handoff leaves
# one alert; what it still costs is a second row in the local log beside the stamp
# (cc-version-notices.jsonl), which is how T8/T14/T16 count hand-offs.
#
# Two assertion groups:
#   A. WIRING (unconditional, self-contained — backs the decisions.md row):
#      the dispatcher invokes the observer through the dhx-tools install path,
#      behind an [ -e ] existence guard, with < /dev/null and a fail-open
#      || true, under the _dhx_child failure-surfacing wrapper (e8fb4189,
#      2026-09-14), and does NOT couple to cross-repo's private scripts/fleet/
#      layout by absolute working-tree path.
#      INVARIANT: stdout must NOT be redirected on this line. A failed hub handoff
#      prints its one line there, and that line is the only session-visible sign
#      that the hub never received the transition. _dhx_child captures stderr only,
#      so the wrapper is stdout-transparent; a future edit adding >/dev/null (as
#      dhx-watch-health.cjs carries) silently deletes that fallback while every
#      other assertion here stays green.
#   B. BEHAVIORAL SMOKE (conditional — runs only when the installed observer at
#      ~/.claude/dhx-tools/cc-version-observer.sh is present & executable), every run
#      but T17 with OBS_HUB_ROOT on a fixture hub, reset per cell:
#      T1 first-run baseline init records nothing, T2 no-change records nothing, T3 a
#      change hands off ONE alert that NAMES the keyed brief, T4 the re-run after a
#      hand-off appends nothing (once-per-change, not once-per-session), T5 an empty
#      stamp re-baselines silently, T6 a DAEMON-shaped consumer (attended=0) hands off
#      and advances the stamp, and the operator-facing consumer after it appends nothing,
#      T7 unset and empty attendedness behave exactly as 0 does, T8 eight concurrent
#      consumers leave one alert and ONE hand-off, T9 a stale claim is no obstacle and is
#      NOT mutated while a fresh one is respected, T10 an unwritable state dir still hands
#      off (the claim must never be able to silence the transition) and the failed stamp
#      keeps the retry without a second alert, T11/T12 the two claim RACES scheduled
#      deterministically with a `mkdir` shim — a peer finishing mid-claim, and a
#      non-owner never mutating the claim — neither of which T8's barrier can schedule,
#      T13/T14 the remaining two rows of the observer's claim-outcome table: a stale
#      claim that cannot be REMOVED must still hand off, and the indeterminate residue
#      deliberately hands off twice rather than going silent, T15/T15b/T16 the claim
#      owner's liveness, and T17 the failure line: a sandboxed stamp with NO OBS_HUB_ROOT
#      is refused the hub, prints its one line and keeps the stamp. Skipped (not failed)
#      when cross-repo hasn't provisioned the symlink, so the probe stays green in a bare
#      hooks clone — matching the dispatcher's own [ -e ] graceful no-op.
#
# T6 was the cell the 2026-09-17 lane-delivery fix owed (a daemon consumed the notice
# the operator never saw). Under the hub contract the daemon is a legitimate consumer:
# the hub, not the session, reaches the operator, so T6 now pins that a daemon HANDS
# OFF — the inverse of what it pinned before.
#
# T3b's naming assertion is the load-bearing one: per the originating brief
# (cross-repo 2026-08-23-cc-version-bump-has-no-trigger-firing-path), "A notice
# that says only 'CC bumped' reproduces the failure — the operator still has to
# know which briefs to go read."
#
# Backs docs/decisions.md 2026-09-17 "cc-version-observer SessionStart wiring
# (dhx-tools indirection, _dhx_child-wrapped)" row and the 2026-12-04 hub-handoff row.
# Run: bash tests/probes/probe-cc-version-observer-wiring.sh

#
# CC-STDERR-EXEMPT: spawns no Claude Code child. `$SB/bin/claude` is a symlink
#   PASSED to the dhx observer and never executed; the classified strings are
#   `$SB/out` / `$SB/err`, the observer script's own streams.
#   Convention: tests/probes/README.md § "A classifier's INPUT is a surface too".
#

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DISPATCHER="$REPO_ROOT/dhx-plugin/plugins/dhx/hooks/session-start.sh"
INSTALLED_OBS="$HOME/.claude/dhx-tools/cc-version-observer.sh"

PASS=0
FAIL=0
check() {
  local name="$1" cond="$2"
  if [ "$cond" = "ok" ]; then echo "OK   $name"; PASS=$((PASS + 1))
  else echo "FAIL $name${3:+ ($3)}"; FAIL=$((FAIL + 1)); fi
}

echo "=== A. SessionStart dispatcher wiring (cc-version-observer) ==="

if [ ! -f "$DISPATCHER" ]; then
  check "dispatcher present at $DISPATCHER" "fail" "file missing"
  echo "---"; echo "$PASS passed, $FAIL failed"; exit 1
fi

# Pull the single non-comment line that invokes the observer.
OBS_LINE=$(grep -nE '(^|[^#].*)cc-version-observer\.sh' "$DISPATCHER" | grep -v '^[0-9]*:[[:space:]]*#' || true)

[ -n "$OBS_LINE" ] && check "dispatcher invokes cc-version-observer.sh" ok \
  || check "dispatcher invokes cc-version-observer.sh" "fail" "no non-comment invocation found"

grep -qE '\[ -e ~/\.claude/dhx-tools/cc-version-observer\.sh \]' "$DISPATCHER" \
  && check "invocation gated by [ -e ~/.claude/dhx-tools/cc-version-observer.sh ] existence guard" ok \
  || check "invocation gated by [ -e ~/.claude/dhx-tools/cc-version-observer.sh ] existence guard" "fail"

grep -qE 'bash ~/\.claude/dhx-tools/cc-version-observer\.sh' "$DISPATCHER" \
  && check "observer invoked via ~/.claude/dhx-tools/ (dhx-tools indirection, like the sibling guard)" ok \
  || check "observer invoked via ~/.claude/dhx-tools/ (dhx-tools indirection, like the sibling guard)" "fail"

grep -qE '< */dev/null' <<<"$OBS_LINE" \
  && check "observer invoked with < /dev/null (no stdin dependency)" ok \
  || check "observer invoked with < /dev/null (no stdin dependency)" "fail"

grep -qE '\|\| *true *$' <<<"$OBS_LINE" \
  && check "observer invocation is fail-open (trailing || true)" ok \
  || check "observer invocation is fail-open (trailing || true)" "fail"

# Failure-surfacing wrapper: the repo convention since e8fb4189 (2026-09-14).
grep -qE '_dhx_child +cc-version-observer ' <<<"$OBS_LINE" \
  && check "observer runs under _dhx_child (child-failure first-sight surface)" ok \
  || check "observer runs under _dhx_child (child-failure first-sight surface)" "fail"

# INVARIANT (see header): a failed hub handoff's one line is the session-visible
# fallback. Any stdout redirect on this line deletes it silently. stderr redirects
# are _dhx_child's business.
if grep -qE '(^|[^2])> */dev/null|&> */dev/null' <<<"$OBS_LINE"; then
  check "observer stdout is NOT redirected (the handoff-failure line must reach the session)" "fail" \
    "found a stdout redirect on the invocation line"
else
  check "observer stdout is NOT redirected (the handoff-failure line must reach the session)" ok
fi

if grep -qE '/repos/cross-repo/.*cc-version-observer' "$DISPATCHER"; then
  check "dispatcher does NOT hardcode a ~/repos/cross-repo/ path for the observer" "fail" \
    "found direct cross-repo working-tree coupling"
else
  check "dispatcher does NOT hardcode a ~/repos/cross-repo/ path for the observer" ok
fi

echo "=== B. Behavioral smoke via override seams (sandboxed) ==="

if [ ! -e "$INSTALLED_OBS" ] || [ ! -x "$(readlink -f "$INSTALLED_OBS" 2>/dev/null)" ]; then
  echo "SKIP behavioral smoke — $INSTALLED_OBS not provisioned (run cross-repo install-dhx-tools.sh)"
else
  SB=$(mktemp -d)
  [[ -n "$SB" && -d "$SB" ]] || { echo "FAIL fixture setup: mktemp -d failed for SB (TMPDIR='${TMPDIR-}')"; exit 1; }
  trap 'rm -rf "$SB"' EXIT
  mkdir -p "$SB/versions" "$SB/bin" "$SB/state" "$SB/fleet/repo-x/.planning/backlog"
  : > "$SB/versions/2.1.273"
  : > "$SB/versions/2.1.275"
  STAMP="$SB/state/cc-version-seen"
  LINK="$SB/bin/claude"

  # A keyed brief the record must NAME, and a decoy that must not be named.
  cat > "$SB/fleet/repo-x/.planning/backlog/keyed-brief.md" <<'BRIEF'
---
title: "A brief keyed on a CC version change"
trigger_when: >
  on any Claude Code minor bump, because CC owns the contract
status: captured
---
BRIEF
  cat > "$SB/fleet/repo-x/.planning/backlog/decoy-brief.md" <<'BRIEF'
---
title: "A brief keyed on something else entirely"
trigger_when: "when the tmux pane-capture format changes"
status: captured
---
BRIEF
  MANIFEST="$SB/fleet/manifest.json"
  printf '{"repos":[{"path":"%s"}]}\n' "$SB/fleet/repo-x" > "$MANIFEST"

  # THE FIXTURE HUB. Every run below names it through OBS_HUB_ROOT except T17, which omits it on
  # purpose. The hub env is PINNED, never inherited: an inherited DHX_HUB_ROUTES would swap the
  # producer registry under --root, and an inherited OBS_HUB_ROOT would make T17 measure nothing.
  unset OBS_HUB_ROOT DHX_HUB_ROUTES DHX_WATCH_DIR DHX_HUB_EMIT_LOCK_WAIT
  HUB="$SB/hub"
  OUTBOX="$HUB/watch/outbox/observers.jsonl"
  NLOG="$SB/state/cc-version-notices.jsonl"   # the observer's local log: one row per hand-off
  reset_hub() { rm -rf "$HUB"; }
  # records — the observers' alert and notice records (heartbeats and the file header excluded).
  records() { jq -c 'select(type == "object" and (.kind == "alert" or .kind == "notice"))' "$OUTBOX" 2>/dev/null; }
  nrec() { records | grep -c .; }
  # fired275 — how many `fired observers:cc-bump:2.1.275#1` alerts the hub holds.
  fired275() {
    records | jq -c 'select(.kind == "alert" and .transition == "fired" and .dedupe_key == "observers:cc-bump:2.1.275#1")' \
      | grep -c .
  }
  nlog() { cat "$NLOG" 2>/dev/null | grep -c .; }
  stamp() { cat "$STAMP" 2>/dev/null; }

  # $1 = the value CLAUDE_CODE_SESSION_ATTENDED should carry, or "unset" to remove it.
  # PINNED, never inherited: this probe runs from whatever session invokes it, and a background
  # session exports CLAUDE_CODE_SESSION_ATTENDED=0. The observer no longer reads it (T6/T7 pin
  # that), but a probe of an environment-sensitive surface reports on its runner when unpinned.
  run_obs_as() {
    local att="${1:-unset}"
    if [ "$att" = "unset" ]; then
      env -u CLAUDE_CODE_SESSION_ATTENDED OBS_HUB_ROOT="$HUB" \
        CC_OBS_STATE_FILE="$STAMP" CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" \
        bash "$INSTALLED_OBS" < /dev/null >"$SB/out" 2>"$SB/err"; echo "$?"
    else
      CLAUDE_CODE_SESSION_ATTENDED="$att" OBS_HUB_ROOT="$HUB" \
        CC_OBS_STATE_FILE="$STAMP" CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" \
        bash "$INSTALLED_OBS" < /dev/null >"$SB/out" 2>"$SB/err"; echo "$?"
    fi
  }
  run_obs() { run_obs_as unset; }

  # T1: no stamp -> silent baseline init, stamp created at the current version, nothing handed off.
  rm -f "$STAMP"; reset_hub; ln -sfn "$SB/versions/2.1.273" "$LINK"
  rc=$(run_obs); outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(stamp)" = "2.1.273" ] && [ "$(nrec)" -eq 0 ] \
    && check "[T1] first run -> silent baseline init (rc=0, no stdout, no hub record, stamp=2.1.273)" ok \
    || check "[T1] first run -> silent baseline init (rc=0, no stdout, no hub record, stamp=2.1.273)" "fail" \
             "rc=$rc outsz=$outsz records=$(nrec) stamp=$(stamp)"

  # T2: stamp == current -> nothing (the common case, every session start).
  rc=$(run_obs); outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(nrec)" -eq 0 ] \
    && check "[T2] no change -> silent, no hub record (no per-session cost)" ok \
    || check "[T2] no change -> silent, no hub record (no per-session cost)" "fail" "rc=$rc outsz=$outsz records=$(nrec)"

  # T3: a real bump -> ONE alert naming the transition, stdout empty, stamp advances.
  ln -sfn "$SB/versions/2.1.275" "$LINK"
  rc=$(run_obs); outsz=$(wc -c < "$SB/out")
  if [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(stamp)" = "2.1.275" ] && [ "$(fired275)" -eq 1 ] \
     && [ "$(nrec)" -eq 1 ] && records | jq -e 'select(.title | contains("2.1.273 -> 2.1.275"))' >/dev/null; then
    check "[T3] change -> ONE hub alert (fired observers:cc-bump:2.1.275#1) naming the transition, stdout empty, stamp advances" ok
  else
    check "[T3] change -> ONE hub alert (fired observers:cc-bump:2.1.275#1) naming the transition, stdout empty, stamp advances" "fail" \
          "rc=$rc outsz=$outsz stamp=$(stamp) fired=$(fired275) records=$(nrec) out=$(head -c 120 "$SB/out")"
  fi

  # T3b: the record NAMES the keyed brief and not the decoy. This is the whole point — "CC bumped"
  # alone reproduces the failure the observer exists to fix. Requires jq for the manifest walk;
  # without it the observer takes its documented "scan unavailable" branch, so assert that instead.
  if command -v jq >/dev/null 2>&1; then
    _body=$(records | jq -r 'select(.dedupe_key == "observers:cc-bump:2.1.275#1") | .body')
    if grep -q 'keyed-brief\.md' <<<"$_body" && ! grep -q 'decoy-brief\.md' <<<"$_body"; then
      check "[T3b] the record NAMES the keyed brief and skips the non-keyed decoy" ok
    else
      check "[T3b] the record NAMES the keyed brief and skips the non-keyed decoy" "fail" \
            "body=$(head -c 200 <<<"$_body")"
    fi
  else
    grep -q 'keyed-brief scan was unavailable' "$OUTBOX" 2>/dev/null \
      && check "[T3b] jq absent -> the record says the keyed-brief scan was unavailable (not a silent pass)" ok \
      || check "[T3b] jq absent -> the record says the keyed-brief scan was unavailable (not a silent pass)" "fail"
  fi

  # T4: re-run right after a hand-off -> nothing appended. Once per CHANGE, not per session.
  rc=$(run_obs); outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(nrec)" -eq 1 ] && [ "$(stamp)" = "2.1.275" ] \
    && check "[T4] re-run after a hand-off -> appends nothing (once per change, not once per session)" ok \
    || check "[T4] re-run after a hand-off -> appends nothing (once per change, not once per session)" "fail" \
             "rc=$rc outsz=$outsz records=$(nrec) stamp=$(stamp)"

  # T5: empty stamp -> silent re-baseline (not a spurious hand-off against "").
  : > "$STAMP"
  rc=$(run_obs); outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(stamp)" = "2.1.275" ] && [ "$(nrec)" -eq 1 ] \
    && check "[T5] empty stamp -> silent re-baseline (no hand-off against an empty last-seen)" ok \
    || check "[T5] empty stamp -> silent re-baseline (no hand-off against an empty last-seen)" "fail" \
             "rc=$rc outsz=$outsz records=$(nrec) stamp=$(stamp)"

  # ── T6: THE TWO-CONSUMER CELL, inverted by the hub contract ──────────────────
  # Until 2026-12-04 a DAEMON-shaped consumer had to stay silent and leave the stamp, because the
  # notice was session stdout and a daemon transcript has no reader (the 2026-09-17 production
  # miss). The hub reaches the operator whatever the session mode, so the daemon now HANDS OFF and
  # advances the stamp, and the operator-facing consumer that follows appends nothing.
  # RED against the pre-hub observer (cross-repo 41430f131): the daemon left the stamp at 2.1.273
  # and handed nothing to the hub.
  printf '2.1.273\n' > "$STAMP"; reset_hub; ln -sfn "$SB/versions/2.1.275" "$LINK"
  rc_d=$(run_obs_as 0); out_d=$(wc -c < "$SB/out"); stamp_d=$(stamp); fired_d=$(fired275)
  if [ "$rc_d" = "0" ] && [ "$out_d" -eq 0 ] && [ "$stamp_d" = "2.1.275" ] && [ "$fired_d" -eq 1 ]; then
    check "[T6a] unattended (daemon) consumer -> HANDS OFF (one alert) and advances the stamp" ok
  else
    check "[T6a] unattended (daemon) consumer -> HANDS OFF (one alert) and advances the stamp" "fail" \
          "rc=$rc_d outsz=$out_d stamp=$stamp_d fired=$fired_d (expected rc=0, 0 bytes, stamp 2.1.275, 1 alert)"
  fi

  rc_o=$(run_obs_as 1); out_o=$(wc -c < "$SB/out"); stamp_o=$(stamp)
  if [ "$rc_o" = "0" ] && [ "$out_o" -eq 0 ] && [ "$(nrec)" -eq 1 ] && [ "$stamp_o" = "2.1.275" ]; then
    check "[T6b] operator-facing consumer AFTER the daemon -> appends nothing (the hub already holds it)" ok
  else
    check "[T6b] operator-facing consumer AFTER the daemon -> appends nothing (the hub already holds it)" "fail" \
          "rc=$rc_o outsz=$out_o records=$(nrec) stamp=$stamp_o out=$(head -c 120 "$SB/out")"
  fi

  # T7: the attendedness signal is no longer read at all — 0 (T6a), unset and empty all hand off.
  for _att in unset ""; do
    _lbl="[T7] CLAUDE_CODE_SESSION_ATTENDED unset -> behaves as 0 does (hands off, stamp advances)"
    [ -z "$_att" ] && _lbl="[T7b] empty-string attendedness -> behaves as 0 does (hands off, stamp advances)"
    printf '2.1.273\n' > "$STAMP"; reset_hub
    rc=$(run_obs_as "$_att"); outsz=$(wc -c < "$SB/out")
    [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(fired275)" -eq 1 ] && [ "$(stamp)" = "2.1.275" ] \
      && check "$_lbl" ok \
      || check "$_lbl" "fail" "rc=$rc outsz=$outsz fired=$(fired275) stamp=$(stamp) out=$(head -c 120 "$SB/out")"
  done

  # T8: concurrent consumers. The read-compare-write the observer used through 228ff809c is not
  # atomic, so N sessions starting together all emitted: measured 12 of 12, three trials of three.
  # Since the hub contract a racing duplicate `fire` appends nothing, so the alert count alone can no
  # longer see the claim; the local log can — one row per hand-off. The mkdir claim (same shape as
  # the dispatcher's _dhx_child marker) must still leave exactly ONE. A barrier file synchronises
  # the racers past the read; without it they serialise by luck. The producer-lock wait is raised to
  # 10 s for the racers only, so eight heartbeats queueing on one lock cannot fail the winner's
  # append on a loaded runner — that lock is dhx-hub-emit's business, not this wiring's.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  _log0=$(nlog)
  BAR="$SB/race-go"; rm -f "$BAR" "$SB"/race.out.*
  for i in 1 2 3 4 5 6 7 8; do
    ( while [ ! -e "$BAR" ]; do :; done
      CLAUDE_CODE_SESSION_ATTENDED=1 OBS_HUB_ROOT="$HUB" DHX_HUB_EMIT_LOCK_WAIT=10 CC_OBS_STATE_FILE="$STAMP" \
        CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" bash "$INSTALLED_OBS" < /dev/null \
        > "$SB/race.out.$i" 2>/dev/null ) &
  done
  sleep 0.3; touch "$BAR"; wait
  talkers=$(find "$SB" -maxdepth 1 -name 'race.out.*' -size +0 2>/dev/null | wc -l)
  handoffs=$(( $(nlog) - _log0 ))
  claims=$(find "$SB/state" -maxdepth 1 -name 'cc-version-seen.claim.*' 2>/dev/null | wc -l)
  if [ "$(fired275)" -eq 1 ] && [ "$handoffs" -eq 1 ] && [ "$claims" -eq 0 ] && [ "$talkers" -eq 0 ]; then
    check "[T8] 8 concurrent consumers -> ONE alert, EXACTLY one hand-off, claim released, no stdout" ok
  else
    check "[T8] 8 concurrent consumers -> ONE alert, EXACTLY one hand-off, claim released, no stdout" "fail" \
          "alerts=$(fired275) handoffs=$handoffs (expected 1) leaked_claims=$claims stdout_writers=$talkers"
  fi

  # T9: a claim abandoned mid-handoff must not silence the version forever. CC terminates a
  # still-running SessionStart hook when the session exits, so this is a real path, not a
  # theoretical one. A claim older than the 300s staleness bound stops being an obstacle -- it is
  # ignored and the stamp decides. It is NEVER stolen: the steal was deleted at 0cda8beb9, and
  # this cell's own assertion below requires the claim's inode to be unchanged afterwards.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  STALE_CLAIM="$STAMP.claim.2.1.275"
  mkdir -p "$STALE_CLAIM" 2>/dev/null
  touch -d '2 hours ago' "$STALE_CLAIM" 2>/dev/null || touch -t 200001010000 "$STALE_CLAIM" 2>/dev/null
  _pre_inode=$(stat -c %i "$STALE_CLAIM" 2>/dev/null)
  rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
  _post_inode=$(stat -c %i "$STALE_CLAIM" 2>/dev/null)
  # NOT "stolen" — since 2026-09-18 the observer never mutates a claim it did not create.
  # A stale claim is simply not an obstacle: it is left exactly where it is and the decision
  # falls through to the stamp re-read. Asserting the inode is UNCHANGED is what pins the
  # no-mutation invariant; four separate races traced to acting on this path from a stale read.
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(fired275)" -eq 1 ] && [ "$(stamp)" = "2.1.275" ] \
    && [ -n "$_pre_inode" ] && [ "$_pre_inode" = "$_post_inode" ] \
    && check "[T9] a STALE abandoned claim does not block the hand-off, and is NOT mutated (same inode after)" ok \
    || check "[T9] a STALE abandoned claim does not block the hand-off, and is NOT mutated (same inode after)" "fail" \
             "rc=$rc outsz=$outsz fired=$(fired275) stamp=$(stamp) inode $_pre_inode -> $_post_inode"

  # T9b: the owner-UNKNOWABLE branch. A claim carrying NO pid cannot be judged by /proc, so the
  # observer falls back to age alone and a FRESH one is respected. This is ALSO the inverse of
  # T8 — without it T8's guarantee is vacuous. It is NOT the owner-ALIVE cell: that is T15b,
  # which records a real pid. Mislabelling the two is what put a false branch mapping into the
  # round-7/8 close payloads.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  # Build a FRESH claim deliberately: T9 leaves its stale one in place now, and `mkdir -p` on an
  # existing directory does NOT refresh the mtime the age test reads.
  rmdir "$STALE_CLAIM" 2>/dev/null; mkdir -p "$STALE_CLAIM" 2>/dev/null; touch "$STALE_CLAIM" 2>/dev/null
  rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(stamp)" = "2.1.273" ] && [ "$(nrec)" -eq 0 ] \
    && check "[T9b] claim present, owner UNKNOWABLE (no pid) + fresh -> nothing handed off, stamp untouched (T8 not vacuous)" ok \
    || check "[T9b] claim present, owner UNKNOWABLE (no pid) + fresh -> nothing handed off, stamp untouched (T8 not vacuous)" "fail" \
             "rc=$rc outsz=$outsz records=$(nrec) stamp=$(stamp)"
  rmdir "$STALE_CLAIM" 2>/dev/null

  # ── T10: the claim must never be able to SILENCE the transition ──────────────
  # The claim directory lives beside the stamp, so an unwritable state dir fails BOTH the
  # stamp write and the `mkdir` claim. A shape that reads every mkdir failure as "a peer is
  # handing off" then goes quiet — measured 2026-09-17 at 0 bytes where the pre-claim observer
  # emitted 342. Delivery beats de-duplication. The hub lives elsewhere, so the hand-off lands.
  # Skipped under a uid that ignores the mode bits, rather than passing vacuously.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  chmod 0555 "$SB/state" 2>/dev/null
  # `touch`, not `printf >file`: bash applies redirections BEFORE 2>/dev/null takes effect, so
  # the redirect form leaks "Permission denied" to the probe's own stderr. touch reports its own.
  if touch "$SB/state/.writetest" 2>/dev/null; then
    rm -f "$SB/state/.writetest" 2>/dev/null; chmod 0755 "$SB/state" 2>/dev/null
    echo "SKIP [T10] unwritable-state-dir cells — this uid writes through mode 0555 (root?)"
  else
    rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
    if [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(fired275)" -eq 1 ]; then
      check "[T10] unwritable state dir -> STILL hands off (a failed claim can never silence the transition)" ok
    else
      check "[T10] unwritable state dir -> STILL hands off (a failed claim can never silence the transition)" "fail" \
            "rc=$rc outsz=$outsz fired=$(fired275) — the claim went quiet instead of failing open"
    fi
    # T10b: and the retry survives. The stamp could not be written, so the transition is NOT
    # recorded as handed off and the next start hands it off again; the hub's fire on the open key
    # appends nothing, so the retry costs no second alert. The unconditional claim release buys this.
    rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
    [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(stamp)" = "2.1.273" ] && [ "$(nrec)" -eq 1 ] \
      && check "[T10b] stamp write failed -> retry kept (stamp still 2.1.273), and the retry adds no second alert" ok \
      || check "[T10b] stamp write failed -> retry kept (stamp still 2.1.273), and the retry adds no second alert" "fail" \
               "rc=$rc stamp=$(stamp) records=$(nrec) outsz=$outsz"
    chmod 0755 "$SB/state" 2>/dev/null
  fi

  # ── T11/T12: the claim RACES, scheduled deterministically ───────────────────
  # T8's barrier proves one-of-N under natural scheduling, but it cannot schedule the two
  # interleavings that actually break the contract, so it stayed green against both of them.
  # A `mkdir` shim on PATH interposes at exactly the moment the observer tries to claim —
  # after it has read the stamp — which is the window both races live in. Same technique the
  # close-gate reviewer used to reproduce them (2026-09-17, round 3).
  SHIM="$SB/shim"; mkdir -p "$SHIM"

  # T11: the WINNER FINISHED while we were failing to claim. Both sessions read the old stamp;
  # A takes the claim, hands off, stamps, releases. B's mkdir fails and B then finds NO claim
  # directory. An implementation that infers "nobody holds one, so hand off" repeats a transition
  # A already handed off. The shim IS lane A: it advances the stamp, then fails our mkdir.
  # RED against cross-repo da2bbd61e (fell through and emitted a duplicate).
  cat > "$SHIM/mkdir" <<SHIMEOF
#!/usr/bin/env bash
printf '2.1.275\n' > "$STAMP"
exit 1
SHIMEOF
  chmod +x "$SHIM/mkdir"
  printf '2.1.273\n' > "$STAMP"; reset_hub
  rc=$(PATH="$SHIM:$PATH" CLAUDE_CODE_SESSION_ATTENDED=1 OBS_HUB_ROOT="$HUB" CC_OBS_STATE_FILE="$STAMP" \
       CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" \
       bash "$INSTALLED_OBS" </dev/null >"$SB/out" 2>/dev/null; echo $?)
  outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(nrec)" -eq 0 ] \
    && check "[T11] a peer finished mid-claim -> nothing handed off (no duplicate hand-off)" ok \
    || check "[T11] a peer finished mid-claim -> nothing handed off (no duplicate hand-off)" "fail" \
             "rc=$rc outsz=$outsz records=$(nrec) — handed off a transition a peer had already handed off"

  # T12: the ABA PRECONDITION IS STRUCTURALLY ABSENT. The round-5 refutation reproduced two
  # processes that had both classified one claim as stale, each removing the OTHER's freshly
  # created claim and both emitting — an ABA on the pathname, because `rmdir` names a path and
  # not the inode you inspected. The repair deleted the steal rather than hardening it, so the
  # property to pin is that a non-owner performs no mutation at all: run against a stale claim
  # and require that the claim survives untouched and that no second claim was created.
  # RED against cross-repo 351e67c2f, which removed and recreated it.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  STALE2="$STAMP.claim.2.1.275"; /bin/rmdir "$STALE2" 2>/dev/null; /bin/mkdir -p "$STALE2"
  touch -d '2 hours ago' "$STALE2" 2>/dev/null || touch -t 200001010000 "$STALE2" 2>/dev/null
  _ino2=$(stat -c %i "$STALE2" 2>/dev/null)
  _mt2=$(stat -c %Y "$STALE2" 2>/dev/null)
  rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
  _ino2b=$(stat -c %i "$STALE2" 2>/dev/null)
  _mt2b=$(stat -c %Y "$STALE2" 2>/dev/null)
  _nclaims=$(find "$SB/state" -maxdepth 1 -name 'cc-version-seen.claim.*' 2>/dev/null | wc -l)
  if [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$_ino2" = "$_ino2b" ] && [ "$_mt2" = "$_mt2b" ] && [ "$_nclaims" -eq 1 ]; then
    check "[T12] a non-owner never mutates the claim path (no remove, no recreate -> no ABA)" ok
  else
    check "[T12] a non-owner never mutates the claim path (no remove, no recreate -> no ABA)" "fail" \
          "outsz=$outsz inode $_ino2->$_ino2b mtime $_mt2->$_mt2b claims=$_nclaims (want 1, unchanged)"
  fi
  /bin/rmdir "$STALE2" 2>/dev/null; rm -rf "$SHIM"

  # ── T13/T14: the last two rows of the claim-outcome table ───────────────────
  # The claim point asks one question — "is another process going to hand this off?" — and the
  # filesystem answers it in exactly six ways (see the observer's CLAIM header). T6-T12 cover
  # four. These are the other two, and both were wrong at some point in this arc BECAUSE the
  # code inferred an answer instead of observing one.
  SHIM="$SB/shim"; mkdir -p "$SHIM"

  # T13: the stale claim could not be REMOVED. "mkdir failed and a directory is there" also
  # describes the claim we failed to remove, not only a competitor that recreated it — and its
  # owner is already dead, so treating it as a live owner means NOBODY hands off, forever.
  # RED against cross-repo a21880ac2: 0 bytes on every invocation.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  STALE3="$STAMP.claim.2.1.275"; /bin/mkdir -p "$STALE3"
  touch -d '2 hours ago' "$STALE3" 2>/dev/null || touch -t 200001010000 "$STALE3" 2>/dev/null
  chmod 0555 "$SB/state" 2>/dev/null
  if touch "$SB/state/.wt" 2>/dev/null; then
    rm -f "$SB/state/.wt" 2>/dev/null; chmod 0755 "$SB/state" 2>/dev/null
    echo "SKIP [T13] unremovable-stale-claim cell — this uid writes through mode 0555 (root?)"
  else
    rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
    chmod 0755 "$SB/state" 2>/dev/null
    [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(fired275)" -eq 1 ] \
      && check "[T13] stale claim + unwritable state dir -> still hands off (a dead owner must not silence forever)" ok \
      || check "[T13] stale claim + unwritable state dir -> still hands off (a dead owner must not silence forever)" "fail" \
               "rc=$rc outsz=$outsz fired=$(fired275) — a dead claim was treated as a live owner"
  fi
  /bin/rmdir "$STALE3" 2>/dev/null

  # T14: THE RESIDUE POLICY, pinned deliberately. When no claim can be taken and none exists,
  # the outcome is indeterminate by construction — you cannot serialise without a serialising
  # primitive — and it admits exactly two policies: hand off (twice) or exit (zero times). This
  # observer hands off, because the brief rules a missed transition the defect and a duplicate mere
  # noise. Two claimless runs against an unadvanced stamp must BOTH hand off: two local-log rows.
  # Since the hub contract the duplicate costs nothing the operator sees — the second fire on the
  # open key appends nothing — so the pair leaves ONE alert. This cell exists so the policy cannot
  # be quietly flipped to silence by someone "fixing" a duplicate report without reading why.
  cat > "$SHIM/mkdir" <<'SHIMEOF'
#!/usr/bin/env bash
exit 1
SHIMEOF
  chmod +x "$SHIM/mkdir"
  reset_hub; _log0=$(nlog)
  printf '2.1.273\n' > "$STAMP"
  PATH="$SHIM:$PATH" CLAUDE_CODE_SESSION_ATTENDED=1 OBS_HUB_ROOT="$HUB" CC_OBS_STATE_FILE="$STAMP" \
       CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" bash "$INSTALLED_OBS" </dev/null >"$SB/r1" 2>/dev/null
  printf '2.1.273\n' > "$STAMP"
  PATH="$SHIM:$PATH" CLAUDE_CODE_SESSION_ATTENDED=1 OBS_HUB_ROOT="$HUB" CC_OBS_STATE_FILE="$STAMP" \
       CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" bash "$INSTALLED_OBS" </dev/null >"$SB/r2" 2>/dev/null
  handoffs=$(( $(nlog) - _log0 )); s1=$(wc -c < "$SB/r1"); s2=$(wc -c < "$SB/r2")
  [ "$handoffs" -eq 2 ] && [ "$(fired275)" -eq 1 ] && [ "$s1" -eq 0 ] && [ "$s2" -eq 0 ] \
    && check "[T14] no claim takeable -> BOTH claimless consumers hand off (the documented residue), ONE alert" ok \
    || check "[T14] no claim takeable -> BOTH claimless consumers hand off (the documented residue), ONE alert" "fail" \
             "handoffs=$handoffs (want 2) alerts=$(fired275) (want 1) stdout=$s1/$s2 — the fail-open residue was flipped to silence"
  rm -rf "$SHIM"

  # ── T15: a claim whose OWNER DIED must not hold the transition for 300s ─────
  # "Fresh" was standing in for "the owner is still working", and the two come apart exactly
  # where it matters: Claude Code terminates a still-running SessionStart hook when the session
  # exits, so a hook can create the claim and die before handing off. Every session arriving in
  # the next five minutes then exits against a claim nobody owns. Reproduced by the close-gate
  # reviewer with a real process that claimed and exited (output_bytes=0, stamp unmoved,
  # claim_age_seconds=0). Liveness is now OBSERVED via /proc/<pid>, which is a READ of a foreign
  # claim and so keeps the no-mutation rule.
  # RED against cross-repo 0cda8beb9.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  DEADC="$STAMP.claim.2.1.275"; rm -rf "$DEADC"
  # A real short-lived process creates the claim and records its own pid, then exits.
  bash -c 'mkdir -p "$1"; printf "%s\n" "$$" > "$1/pid"' _ "$DEADC"
  _dpid=$(cat "$DEADC/pid" 2>/dev/null)
  _dage=$(( $(date +%s) - $(stat -c %Y "$DEADC" 2>/dev/null || echo 0) ))
  if [ -r "/proc/$_dpid/stat" ]; then
    echo "SKIP [T15] dead-owner cell — pid $_dpid was recycled before the check"
  else
    rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
    [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(fired275)" -eq 1 ] && [ "$(stamp)" = "2.1.275" ] \
      && check "[T15] claim whose owner DIED -> hands off immediately, no 300s wait (age ${_dage}s)" ok \
      || check "[T15] claim whose owner DIED -> hands off immediately, no 300s wait (age ${_dage}s)" "fail" \
               "rc=$rc outsz=$outsz fired=$(fired275) stamp=$(stamp) — a dead owner held the transition on freshness alone"
  fi
  rm -rf "$DEADC"

  # T15b: the inverse, or T15 would license ignoring every claim. A LIVE owner is still
  # respected: this shell claims, stays alive across the run, and the observer must hand off nothing.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  LIVEC="$STAMP.claim.2.1.275"; rm -rf "$LIVEC"; mkdir -p "$LIVEC"
  printf '%s\n' "$$" > "$LIVEC/pid"
  rc=$(run_obs_as 1); outsz=$(wc -c < "$SB/out")
  [ "$rc" = "0" ] && [ "$outsz" -eq 0 ] && [ "$(stamp)" = "2.1.273" ] && [ "$(nrec)" -eq 0 ] \
    && check "[T15b] claim whose owner is ALIVE -> still respected, nothing handed off (T15 did not license ignoring claims)" ok \
    || check "[T15b] claim whose owner is ALIVE -> still respected, nothing handed off (T15 did not license ignoring claims)" "fail" \
             "rc=$rc outsz=$outsz records=$(nrec) stamp=$(stamp)"
  rm -rf "$LIVEC"

  # ── T16: the THIRD residue window — a FRESH claim whose owner is DEAD ───────
  # Found by close-gate round 9, and created by this observer's own repair: once a dead owner
  # frees its claim IMMEDIATELY (T15), a fresh dead-owner claim stops blocking, so two sessions
  # can both fall through to the stamp re-read and both hand off. The fall-through set is exactly
  # three, derived from the observer's branches: (1) nothing creatable, (2) an ancient claim,
  # (3) a fresh claim with a numerically dead owner. T14 pins (1), this cell pins (3). Same
  # policy, same reason: a duplicate beats silence — and under the hub it leaves ONE alert.
  # RED against cross-repo 0cda8beb9, where a fresh dead-owner claim still blocked on age.
  DEADC2="$STAMP.claim.2.1.275"; rm -rf "$DEADC2"
  bash -c 'mkdir -p "$1"; printf "%s\n" "$$" > "$1/pid"' _ "$DEADC2"
  _d2pid=$(cat "$DEADC2/pid" 2>/dev/null)
  _d2age=$(( $(date +%s) - $(stat -c %Y "$DEADC2" 2>/dev/null || echo 0) ))
  if [ -r "/proc/$_d2pid/stat" ]; then
    echo "SKIP [T16] fresh dead-owner residue — pid $_d2pid was recycled before the check"
  else
    # Both consumers read the OLD stamp before either records the hand-off: reset it between runs,
    # exactly as T14 does. The claim itself is left alone — no cell may mutate a foreign claim.
    reset_hub; _log0=$(nlog)
    printf '2.1.273\n' > "$STAMP"
    rc=$(run_obs_as 1); s1=$(wc -c < "$SB/out")
    printf '2.1.273\n' > "$STAMP"
    rc=$(run_obs_as 1); s2=$(wc -c < "$SB/out")
    handoffs=$(( $(nlog) - _log0 ))
    [ "$handoffs" -eq 2 ] && [ "$(fired275)" -eq 1 ] && [ "$s1" -eq 0 ] && [ "$s2" -eq 0 ] \
      && check "[T16] FRESH claim, owner DEAD (age ${_d2age}s) -> BOTH consumers hand off (third residue window), ONE alert" ok \
      || check "[T16] FRESH claim, owner DEAD (age ${_d2age}s) -> BOTH consumers hand off (third residue window), ONE alert" "fail" \
               "handoffs=$handoffs (want 2) alerts=$(fired275) (want 1) stdout=$s1/$s2 — window 3 was flipped to silence"
  fi
  rm -rf "$DEADC2"

  # ── T17: the FAILURE line — the one thing the observer still prints ──────────
  # A sandboxed stamp (CC_OBS_STATE_FILE) with NO OBS_HUB_ROOT is refused the hub by the observer
  # lib's SANDBOX RULE, so a probe can never append fake transitions to the live outbox. A refused
  # hand-off is a failed one: ONE line on stdout naming the transition, and the stamp stays so the
  # next start retries. Group A's stdout invariant exists for exactly this line.
  printf '2.1.273\n' > "$STAMP"; reset_hub
  rc=$(env -u CLAUDE_CODE_SESSION_ATTENDED -u OBS_HUB_ROOT \
         CC_OBS_STATE_FILE="$STAMP" CC_BIN_LINK="$LINK" CC_OBS_MANIFEST="$MANIFEST" \
         bash "$INSTALLED_OBS" < /dev/null >"$SB/out" 2>"$SB/err"; echo "$?")
  nlines=$(grep -c . "$SB/out")
  if [ "$rc" = "0" ] && [ "$nlines" -eq 1 ] && [ "$(stamp)" = "2.1.273" ] && [ ! -e "$OUTBOX" ] \
     && grep -q '^\[cc-version-observer\] hub handoff FAILED for Claude Code 2\.1\.273 -> 2\.1\.275' "$SB/out"; then
    check "[T17] no OBS_HUB_ROOT + sandboxed stamp -> hub refused: ONE failure line on stdout, stamp kept at 2.1.273" ok
  else
    check "[T17] no OBS_HUB_ROOT + sandboxed stamp -> hub refused: ONE failure line on stdout, stamp kept at 2.1.273" "fail" \
          "rc=$rc lines=$nlines stamp=$(stamp) out=$(head -c 160 "$SB/out")"
  fi
fi

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
