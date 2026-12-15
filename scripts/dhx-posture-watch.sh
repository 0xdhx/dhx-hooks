#!/usr/bin/env bash
# dhx-posture-watch.sh — the hourly machine-posture timer: runs four security-posture checks, the
# cache census and a fresh + weekly check per enrolled backup job, and fires or closes ONE hub alert per
# condition under the hub producer `posture`.
# Patterns: HP-073, HP-080 (why these alarms are not SessionStart text: a background session reads
#           ATTENDED=0 and its start text reaches no person, and past ~10 KB the model sees a 2 KB
#           preview — so session start could reach neither the operator nor, reliably, the model)
#
# WHY (docs/research/2026-11-21-sessionstart-content-and-channels-design-note.md § 5 "Operator alarms
# (F3)", operator ruling 2026-11-21). The three security checks used to be SessionStart children. Their alarms
# are aimed at the operator, who works mostly in background sessions, where no start text is read, and
# the guard watch spent a once-per-state marker on an alert written to stderr, which reaches nobody (a
# real SHA-change alert was lost that way on 2026-11-03). Here, the hub decides delivery (ntfy, desk
# toast, Pushover, the 07:30 digest, quiet hours, ack), whatever session mode the operator is in.
#
# THE CHECKS, run from the tree this file was delivered in (the validated deployed copy when the unit
# runs it), each under one verdict contract:
#   gsd-secret-guard       dhx/dhx-gsd-secret-guard-watch.sh            severity high,   actor human
#   key-coverage           dhx/dhx-key-coverage-audit.sh                severity normal, actor either
#   global-canon-coverage  dhx/dhx-global-claude-md-write-ask.py --audit severity normal, actor either
#   cache-census           scripts/cache-census.py check                 severity normal, actor either
#   cc-circuit-breakers    scripts/verify-cc-circuit-breakers.sh         severity normal, actor human
#   cc-bash-ask-volume     scripts/cc-bash-asks.py verdict               severity normal, actor human
#   cc-prompt-replay       scripts/cc-prompt-replay.py verdict           severity normal, actor human
#     (2026-12-12, decisions.md ask-log row: compiled Claude Code builds cannot be read for their permission
#      checks. cc-bash-ask-volume counts the bypass-mode Bash asks dhx-bash-rm-prompt-deny.sh logs over 48 h
#      against an operator-set threshold — unmeasured (exit 4) until one is set, undecided (exit 3) when the
#      log lost rows inside the window. cc-prompt-replay re-runs a fixed command set against every installed
#      build through CC's SDK permission channel, sandboxed, with a fake model API — drift against
#      config/cc-prompt-replay.json alerts; a build not yet replayed or a failed control is unmeasured. Its
#      first run on a new build costs ~8-17 s, cached after; never at session start.)
#   local-backup           scripts/local-backup-check.py fresh           severity normal, actor either
#   local-backup-weekly    scripts/local-backup-check.py weekly          severity normal, actor either
#   backup-<name>          scripts/local-backup-check.py fresh <name>   severity normal, actor either
#   backup-<name>-weekly   scripts/local-backup-check.py weekly <name>  severity normal, actor either
#     (2026-12-15: an enrollment of kind snapshots-dir is fresh-only — `list` prints `fresh-only` after its
#      name, so only backup-<name> is judged — and judged from the newest file in <repo>/snapshots: the
#      receiving side of a host with no hub of its own (X870E into DhxZ790's append-only rest-server,
#      enrollment `x870e-repo`). `severity=high` after a name fires that enrollment's checks high, as
#      x870e-repo does: no new snapshot for 36 h is the only alarm that host's backups have.)
#     (2026-12-07: one pair per extra enrollment file <name>.json in the posture config dir, listed once
#      per pass by `local-backup-check.py list` — on DhxZ790 the R2 nightly + weekly prune (`r2`) and the
#      OneDrive mirror (`r2-mirror`). The `backup-` prefix is reserved for them. A badly named file or an
#      unreadable dir makes the listing undecided (heartbeat degraded) while the valid ones are still
#      judged. A deleted enrollment's open alert stays open: retiring is what closes it.)
#     (2026-11-29: the personal repo's daily restic backup of home state to the E: USB drive. Judged
#      from its enrollment file and versioned status file only, never the drive and never the backup's
#      own code; silent where it is not enrolled or retired. fresh: program, daily timer, a success
#      under 36 h old. weekly: weekly timer, last data check, last attempt, a result within 8 days.
#      Two checks so neither alert can close the other. Measured under 10 ms per run.)
#     (2026-11-26: the installed Claude Code builds' bypass-immune registry, permission reducer and bypass
#      decision against config/cc-circuit-breakers.txt. Its other channel is a SessionStart dispatcher
#      child whose notice reaches one session per distinct failure, so a drift could go unread once its
#      cell left the validation tier. The monitor exits 1 on a DRIFT and 2 on an EMPTY extraction with the
#      diff on stderr; `cb-verdict` below turns both into an alert and reads "no installed build" (also
#      the monitor's exit 2) and its exit 3 as could-not-decide. Human: only the operator accepts a
#      baseline. Cached, a run reads one snapshot per build: 0.32 s; uncached, 24.9 s over four builds under
#      the unit's PATH, so a new build costs ~6 s once. Measured 2026-11-26.)
#     (2026-11-21, SessionStart latency rulings F5/F6: prunes delegate runs 14 days after their closeout
#      record, counts ~/.cache/dhx, and judges it against the operator's baseline and limits; its alert
#      text never carries the hourly count, so one standing breach keeps one key)
# Verdict: exit 0 and no stdout = healthy; exit 0 with stdout = a bad state, the stdout being the alert
# (line 1 its title); any other exit = could not decide.
#
# PER CHECK, PER RUN, judged afresh (no local state at all; the hub outbox is the only record):
#   healthy      close every open `<check>.*` alert
#   bad          fire `<check>.<digest12 of the alert text>` (a no-op when it is already open), then
#                close any other open `<check>.*` alert — so a DIFFERENT bad state is a new alert
#   undecided    touch nothing: an open alert stays open, a closed one stays closed
#   unmeasured   touch nothing, like undecided, but the heartbeat stays ok (2026-12-12): the check ran and
#                says the thing it watches cannot be read at all, a standing state with its own filed
#                replacement, not a fault of this run. Only cc-circuit-breakers, cc-bash-ask-volume and
#                cc-prompt-replay answer it (see their lines above; for cb-verdict:
#                exit 4, every installed build that went unread was compiled ahead of time)
# Open alerts are read from the producer's outbox file (`<outbox>/posture.jsonl`) by the rule hub-emit's
# own scanFile applies: per key the highest lifetime `#n`, open when its last transition is `fired`,
# `snooze_expired` or `unsnoozed`. Rebuilt every run, so lost or stale state cannot strand an alert.
# A run killed anywhere leaves at worst a fire or a close not yet made, which the next run makes.
# Accepted (ruling): a fault that clears unaided between two runs is never alarmed.
#
# HEALTH. Every run sends `heartbeat --status ok|degraded` (degraded = a check undecided, an emit that
# failed, or an outbox file it could not read; an unmeasured check is counted, never degraded: otherwise
# every compiled Claude Code build held the producer-health alarm open for good, and a real fault arrived
# under an alert already open). The routes registry gives `posture` keepalive_hours 3,
# so the router alarms (producer `hub`) when no heartbeat lands for 4.5 h — a dead timer, a missing
# emitter — and when two degraded heartbeats come in a row.
#
# Usage:
#   dhx-posture-watch.sh [run]      one pass: checks, fires/closes, heartbeat (what the timer runs)
#   dhx-posture-watch.sh check      the verdicts only, one line each (nine fixed + two per extra backup
#                                   enrollment, one for a fresh-only one); no hub writes (the census still prunes)
#   dhx-posture-watch.sh install    write + enable ~/.config/systemd/user/dhx-posture-watch.{service,timer}
#   dhx-posture-watch.sh uninstall  disable + remove them
#   dhx-posture-watch.sh cb-verdict the cc-circuit-breakers check alone, under the verdict contract (what
#                                   `verdict` runs, under the same timeout)
# Exit: 0 a pass completed (whatever it found); 1 the heartbeat did not land; 64 usage; 69 no emitter;
# 73 no outbox directory.
#
# Env (probe seams): DHX_POSTURE_OUTBOX_DIR (the outbox; default $DHX_WATCH_DIR/outbox, else beside the
# emitter's checkout: <checkout>/watch/outbox, the router's own resolution), DHX_POSTURE_CHECK_TIMEOUT
# (seconds per check, default 300), DHX_GUARDS_HOME (install). The emitter is `dhx-hub-emit` on PATH,
# else ~/.claude/dhx-tools/dhx-hub-emit. Each check keeps its own fixture seams (see their headers).
# Probe: tests/probes/probe-posture-watch.sh.

set -uo pipefail

PRODUCER=posture
UNIT=dhx-posture-watch
SELF=$(readlink -f "${BASH_SOURCE[0]}")
ROOT=$(cd "$(dirname "$SELF")/.." && pwd -P)
TAG="dhx-posture-watch"
BODY_CAP=3800   # hub-emit refuses a body over 4096 bytes (BODY_MAX_BYTES); margin for the marker

say() { printf '%s: %s\n' "$TAG" "$*" >&2; }

digest12() {
  if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$1" | sha256sum | cut -c1-12
  else printf '%s' "$1" | shasum -a 256 | cut -c1-12; fi
}

resolve_emitter() {
  EMIT=$(command -v dhx-hub-emit 2>/dev/null) || EMIT="$HOME/.claude/dhx-tools/dhx-hub-emit"
  [ -x "$EMIT" ] || { say "no dhx-hub-emit (PATH, or $HOME/.claude/dhx-tools/)"; exit 69; }
  if [ -n "${DHX_POSTURE_OUTBOX_DIR:-}" ]; then OUTBOX=$DHX_POSTURE_OUTBOX_DIR
  elif [ -n "${DHX_WATCH_DIR:-}" ]; then OUTBOX=$DHX_WATCH_DIR/outbox
  else OUTBOX=$(dirname "$(readlink -f "$EMIT")")/../../watch/outbox; fi
  OUTBOX=$(readlink -m "$OUTBOX")
  # Never create it: a wrong derivation would write where the router does not read.
  [ -d "$OUTBOX" ] || { say "outbox $OUTBOX is not a directory"; exit 73; }
}

# open_keys → the producer's open alert keys, one per line; rc 1 when the file cannot be read.
open_keys() {
  local f="$OUTBOX/$PRODUCER.jsonl"
  [ -e "$f" ] || return 0
  [ -r "$f" ] || return 1
  local rows
  rows=$(jq -Rr --arg p "$PRODUCER:" 'fromjson? | select(type == "object" and .kind == "alert"
           and (.dedupe_key | type) == "string" and (.dedupe_key | startswith($p)))
         | "\(.dedupe_key) \(.transition // "-")"' "$f" 2>/dev/null) || return 1
  printf '%s\n' "$rows" | awk -v plen="$(( ${#PRODUCER} + 1 ))" '
    NF == 2 {
      dk = substr($1, plen + 1); h = 0
      for (i = length(dk); i > 0; i--) if (substr(dk, i, 1) == "#") { h = i; break }
      if (h < 2) next
      key = substr(dk, 1, h - 1); n = substr(dk, h + 1)
      if (n !~ /^[1-9][0-9]*$/) next
      n += 0; last[key, n] = $2
      if (!(key in top) || n > top[key]) top[key] = n
    }
    END { for (k in top) { t = last[k, top[k]]; if (t == "fired" || t == "snooze_expired" || t == "unsnoozed") print k } }'
}

emit() {  # <verb> [args…] → the emitter's rc. Its stdout (append records) is not needed, and its
  # stderr only on a failure: a fire on an open key or a heartbeat not due says so on every run.
  local err rc
  err=$("$EMIT" "$PRODUCER" "$@" --outbox-dir "$OUTBOX" 2>&1 >/dev/null); rc=$?
  [ "$rc" -eq 0 ] || say "emit $1 rc=$rc: ${err//$'\n'/ | }"
  return "$rc"
}

# verdict <name> → sets V_STATE (ok|bad|undecided|unmeasured), V_OUT, V_RC
verdict() {
  local t=${DHX_POSTURE_CHECK_TIMEOUT:-300}
  case "$1" in
    gsd-secret-guard)      V_OUT=$(timeout -k 10 "$t" bash "$ROOT/dhx/dhx-gsd-secret-guard-watch.sh" </dev/null) ;;
    key-coverage)          V_OUT=$(timeout -k 10 "$t" bash "$ROOT/dhx/dhx-key-coverage-audit.sh" </dev/null) ;;
    global-canon-coverage) V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/dhx/dhx-global-claude-md-write-ask.py" --audit </dev/null) ;;
    cache-census)          V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/cache-census.py" check </dev/null) ;;
    cc-circuit-breakers)   V_OUT=$(timeout -k 10 "$t" bash "$SELF" cb-verdict </dev/null) ;;
    cc-bash-ask-volume)    V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/cc-bash-asks.py" verdict </dev/null) ;;
    cc-prompt-replay)      V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/cc-prompt-replay.py" verdict </dev/null) ;;
    local-backup)          V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/local-backup-check.py" fresh </dev/null) ;;
    local-backup-weekly)   V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/local-backup-check.py" weekly </dev/null) ;;
    backup-*-weekly)       V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/local-backup-check.py" weekly "$(enrolled_name "$1")" </dev/null) ;;
    backup-*)              V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/local-backup-check.py" fresh "$(enrolled_name "$1")" </dev/null) ;;
  esac
  V_RC=$?
  # unmeasured is keyed on the check AND the code: a 4 from any other check stays undecided.
  if [ "$V_RC" -eq 4 ] && case "$1" in cc-circuit-breakers|cc-bash-ask-volume|cc-prompt-replay) true ;; *) false ;; esac
  then V_STATE=unmeasured
  elif [ "$V_RC" -ne 0 ]; then V_STATE=undecided
  elif [ -z "$V_OUT" ]; then V_STATE=ok
  else V_STATE=bad; fi
}

CHECKS=(gsd-secret-guard key-coverage global-canon-coverage cache-census cc-circuit-breakers cc-bash-ask-volume
        cc-prompt-replay local-backup local-backup-weekly)

# The extra backup enrollments (2026-12-07): every <name>.json in the posture config dir other than
# local-backup.json becomes the pair backup-<name> / backup-<name>-weekly, appended to CHECKS once per
# pass. The `backup-` prefix is reserved for them, so a fixed check added later can never collide with
# an enrollment. `local-backup-check.py list` prints the valid names and exits 3 when any file is
# badly named or the dir is unreadable: the valid ones are still judged, and the pass reports the
# listing undecided (heartbeat degraded) rather than silently skipping a job. A deleted enrollment's
# open alert is left open on purpose (an empty or wrong dir must not read as recovery); retiring the
# enrollment is what closes it.
# Each listed line is the name, then optional words (2026-12-15): `fresh-only` (no weekly check for it)
# and `severity=high` (its checks fire high).
LIST_RC=0
declare -A HIGH=()
load_enrollments() {
  local out n flags
  out=$(timeout -k 10 "${DHX_POSTURE_CHECK_TIMEOUT:-300}" python3 -B "$ROOT/scripts/local-backup-check.py" list </dev/null)
  LIST_RC=$?
  [ "$LIST_RC" -eq 0 ] || say "backup-enrollments: listing undecided (rc $LIST_RC)"
  while IFS=' ' read -r n flags; do
    [ -n "$n" ] || continue
    CHECKS+=("backup-$n")
    case " $flags " in *" fresh-only "*) ;; *) CHECKS+=("backup-$n-weekly") ;; esac
    case " $flags " in *" severity=high "*) HIGH["backup-$n"]=1; HIGH["backup-$n-weekly"]=1 ;; esac
  done <<<"$out"
}
enrolled_name() { local n=${1#backup-}; printf '%s' "${n%-weekly}"; }
severity_of() {
  case "$1" in gsd-secret-guard) echo high ;; *) [ -n "${HIGH[$1]:-}" ] && echo high || echo normal ;; esac
}
actor_of()    { case "$1" in gsd-secret-guard|cc-circuit-breakers|cc-bash-ask-volume|cc-prompt-replay) echo human ;; *) echo either ;; esac; }
source_of() {
  case "$1" in
    gsd-secret-guard)      echo "$ROOT/dhx/dhx-gsd-secret-guard-watch.sh" ;;
    key-coverage)          echo "$ROOT/dhx/dhx-key-coverage-audit.sh" ;;
    global-canon-coverage) echo "$ROOT/dhx/dhx-global-claude-md-write-ask.py" ;;
    cache-census)          echo "$ROOT/scripts/cache-census.py" ;;
    cc-circuit-breakers)   echo "$ROOT/scripts/verify-cc-circuit-breakers.sh" ;;
    cc-bash-ask-volume)    echo "$ROOT/scripts/cc-bash-asks.py" ;;
    cc-prompt-replay)      echo "$ROOT/scripts/cc-prompt-replay.py" ;;
    local-backup|local-backup-weekly|backup-*) echo "$ROOT/scripts/local-backup-check.py" ;;
  esac
}

# cb-verdict: scripts/verify-cc-circuit-breakers.sh under the verdict contract. The monitor is silent with
# exit 0 on a match, writes its diff to stderr with exit 1 (DRIFT) or 2 (EMPTY), and exits 3 on usage or a
# missing baseline. It ALSO exits 2 when there is no versions dir or no executable in it ("nothing was
# inspected"), which is no verdict at all, so that case is tested here first, the way
# tests/probes/probe-cc-circuit-breakers-live.sh tests it, and answered undecided (exit 3). Exit 4 (2026-12-10)
# means no readable build differs but some build was not measured — compiled ahead of time, or (2026-12-12)
# every installed build older than the baseline build, so none was compared: answered with
# exit 4, which verdict maps to unmeasured (2026-12-12; undecided, exit 3, before) — never ok, because an
# ok closes this check's open alert while the newest build was never measured, and never undecided,
# because every build from 2.1.339 on is compiled and undecided would degrade every heartbeat for good.
cmd_cb_verdict() {
  local vd=${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions} err rc
  ls "$vd"/* >/dev/null 2>&1 || { say "cc-circuit-breakers: no installed build under $vd"; return 3; }
  err=$(bash "$ROOT/scripts/verify-cc-circuit-breakers.sh" 2>&1 >/dev/null); rc=$?
  case "$rc" in
    0) return 0 ;;
    1|2)
      printf '%s\n' "$err"
      printf '%s\n' "Review: bash ~/repos/hooks/scripts/verify-cc-circuit-breakers.sh --no-cache. Accept only in a commit whose docs/decisions.md row records the operator's acceptance, re-cutting config/cc-circuit-breakers.txt with --print."
      return 0 ;;
    4) say "cc-circuit-breakers: build(s) not measured, no readable build differs: ${err%%$'\n'*}"; return 4 ;;
    *) say "cc-circuit-breakers: monitor exit $rc: ${err%%$'\n'*}"; return "$rc" ;;
  esac
}

cmd_check() {
  local c
  load_enrollments
  for c in "${CHECKS[@]}"; do
    verdict "$c"
    printf '%s: %s (rc %s)\n' "$c" "$V_STATE" "$V_RC"
    [ "$V_STATE" = bad ] && printf '%s\n' "$V_OUT" | sed 's/^/    /'
  done
  [ "$LIST_RC" -eq 0 ] || printf 'backup-enrollments: undecided (rc %s)\n' "$LIST_RC"
  return 0
}

cmd_run() {
  resolve_emitter
  local open read_ok=1 c key title body k bad=0 undecided=0 unmeasured=0 fails=0 fire_failed=0 summary=()
  open=$(open_keys) || { read_ok=0; open=""; say "cannot read $OUTBOX/$PRODUCER.jsonl; no alert will be closed this run"; }
  load_enrollments
  if [ "$LIST_RC" -ne 0 ]; then undecided=$((undecided + 1)); summary+=("backup-enrollments=undecided(rc=$LIST_RC)"); fi
  for c in "${CHECKS[@]}"; do
    verdict "$c"
    fire_failed=0
    case "$V_STATE" in
      undecided)
        undecided=$((undecided + 1)); summary+=("$c=undecided(rc=$V_RC)"); continue ;;
      unmeasured)
        unmeasured=$((unmeasured + 1)); summary+=("$c=unmeasured(rc=$V_RC)"); continue ;;
      ok)
        key=""; summary+=("$c=ok") ;;
      bad)
        bad=$((bad + 1))
        key="$c.$(digest12 "$V_OUT")"
        title=${V_OUT%%$'\n'*}; title=${title#"${title%%[![:space:]]*}"}; title=${title#⚠}
        title=${title#"${title%%[![:space:]]*}"}
        [ "${#title}" -gt 200 ] && title="${title:0:199}…"
        body=$V_OUT
        if [ "$(printf '%s' "$body" | LC_ALL=C wc -c)" -gt "$BODY_CAP" ]; then
          body="$(printf '%s' "$body" | head -c "$BODY_CAP" | iconv -c -f UTF-8 -t UTF-8 2>/dev/null)"$'\n'"… (truncated; run: bash ~/repos/hooks/scripts/dhx-posture-watch.sh check)"
        fi
        if emit fire "$key" "--title=$title" "--severity=$(severity_of "$c")" --repo=hooks \
             "--actor=$(actor_of "$c")" "--url=file://$(source_of "$c")" "--body=$body"; then
          summary+=("$c=bad($key)")
        else
          fails=$((fails + 1)); fire_failed=1; summary+=("$c=bad($key, fire failed)")
        fi ;;
    esac
    # A failed fire keeps this check's open alerts: closing them would leave a still-bad check with
    # no open alert until a later run fires (2026-12-05 close review, round 1 MINOR).
    [ "$fire_failed" = 1 ] && continue
    # Close every other open alert of this check (all of them when healthy).
    while IFS= read -r k; do
      [ -n "$k" ] || continue
      case "$k" in "$c".*) ;; *) continue ;; esac
      [ "$k" = "$key" ] && continue
      emit close "$k" || fails=$((fails + 1))
    done <<<"$open"
  done
  local status=ok
  [ "$undecided" -gt 0 ] || [ "$fails" -gt 0 ] || [ "$read_ok" = 0 ] && status=degraded
  say "${summary[*]} -> heartbeat $status"
  emit heartbeat --status "$status" \
    --counts "{\"bad\":$bad,\"undecided\":$undecided,\"unmeasured\":$unmeasured,\"emit_failures\":$fails}" || return 1
  return 0
}

UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
cmd_install() {
  local home="${DHX_GUARDS_HOME:-$HOME/.local/share/dhx-guards}" exe
  exe="$home/current/scripts/dhx-posture-watch.sh"
  [ -f "$exe" ] || { say "install: $exe is not there — this script reaches the deployed copy once its commit is validated"; return 1; }
  mkdir -p "$UNIT_DIR" || { say "install: cannot create $UNIT_DIR"; return 1; }
  cat > "$UNIT_DIR/$UNIT.service.tmp" <<UNITEOF
[Unit]
Description=dhx posture watch: GSD secret guard, key coverage, global-file coverage -> hub alerts
Documentation=file://$HOME/repos/hooks/docs/scripts-reference.md

[Service]
Type=oneshot
# dhx-tools first (dhx-hub-emit); /usr/local/bin for the node shim the emitter's shebang finds.
Environment=PATH=$HOME/.claude/dhx-tools:/usr/local/bin:/usr/bin:/bin
ExecStart=/usr/bin/env bash $exe run
Nice=10
IOSchedulingClass=idle
# The key-coverage walk of ~/repos is the slow check (seconds); 15 min bounds a hung read well
# inside the hourly cadence. A run killed here sends no heartbeat, which the router alarms at 4.5 h.
TimeoutStartSec=15min
UNITEOF
  cat > "$UNIT_DIR/$UNIT.timer.tmp" <<UNITEOF
[Unit]
Description=dhx posture watch, hourly and at boot

[Timer]
OnBootSec=3min
OnUnitActiveSec=1h
AccuracySec=1min
Unit=$UNIT.service

[Install]
WantedBy=timers.target
UNITEOF
  mv -f "$UNIT_DIR/$UNIT.service.tmp" "$UNIT_DIR/$UNIT.service" && mv -f "$UNIT_DIR/$UNIT.timer.tmp" "$UNIT_DIR/$UNIT.timer" \
    || { say "install: cannot write the units"; return 1; }
  systemctl --user daemon-reload && systemctl --user enable --now "$UNIT.timer" >/dev/null 2>&1 \
    || { say "install: systemctl --user could not enable $UNIT.timer"; return 1; }
  echo "$TAG: installed $UNIT_DIR/$UNIT.{service,timer} (timer enabled)"
}

cmd_uninstall() {
  systemctl --user disable --now "$UNIT.timer" >/dev/null 2>&1 || true
  rm -f "$UNIT_DIR/$UNIT.service" "$UNIT_DIR/$UNIT.timer"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  echo "$TAG: removed (the producer's heartbeats stop; remove \`posture\` from cross-repo scripts/signals/hub-routes.json too, or the router alarms its silence)"
}

# A no-op here, ABOVE the dispatch: anything after `esac` would replace the script's exit status.
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-29-presteer-posture-local-backup-evidence/presteer-release-1.json
presteer-evidence: reports/2026-12-07-presteer-posture-backup-enrollments-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

case "${1:-run}" in
  run)        cmd_run ;;
  check)      cmd_check ;;
  install)    cmd_install ;;
  uninstall)  cmd_uninstall ;;
  cb-verdict) cmd_cb_verdict ;;
  -h|--help)  sed -n '2,/^set -uo/p' "$SELF" | sed '$d' ;;
  *)          say "usage: $0 [run|check|install|uninstall]"; exit 64 ;;
esac
