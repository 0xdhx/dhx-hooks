#!/usr/bin/env bash
# dhx-posture-watch.sh — the hourly machine-posture timer: runs three security-posture checks and the
# cache census, and fires or closes ONE hub alert per condition under the hub producer `posture`.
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
# Open alerts are read from the producer's outbox file (`<outbox>/posture.jsonl`) by the rule hub-emit's
# own scanFile applies: per key the highest lifetime `#n`, open when its last transition is `fired`,
# `snooze_expired` or `unsnoozed`. Rebuilt every run, so lost or stale state cannot strand an alert.
# A run killed anywhere leaves at worst a fire or a close not yet made, which the next run makes.
# Accepted (ruling): a fault that clears unaided between two runs is never alarmed.
#
# HEALTH. Every run sends `heartbeat --status ok|degraded` (degraded = a check undecided, an emit that
# failed, or an outbox file it could not read). The routes registry gives `posture` keepalive_hours 3,
# so the router alarms (producer `hub`) when no heartbeat lands for 4.5 h — a dead timer, a missing
# emitter — and when two degraded heartbeats come in a row.
#
# Usage:
#   dhx-posture-watch.sh [run]      one pass: checks, fires/closes, heartbeat (what the timer runs)
#   dhx-posture-watch.sh check      the four verdicts only, printed; no hub writes (the census still prunes)
#   dhx-posture-watch.sh install    write + enable ~/.config/systemd/user/dhx-posture-watch.{service,timer}
#   dhx-posture-watch.sh uninstall  disable + remove them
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

# verdict <name> → sets V_STATE (ok|bad|undecided), V_OUT, V_RC
verdict() {
  local t=${DHX_POSTURE_CHECK_TIMEOUT:-300}
  case "$1" in
    gsd-secret-guard)      V_OUT=$(timeout -k 10 "$t" bash "$ROOT/dhx/dhx-gsd-secret-guard-watch.sh" </dev/null) ;;
    key-coverage)          V_OUT=$(timeout -k 10 "$t" bash "$ROOT/dhx/dhx-key-coverage-audit.sh" </dev/null) ;;
    global-canon-coverage) V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/dhx/dhx-global-claude-md-write-ask.py" --audit </dev/null) ;;
    cache-census)          V_OUT=$(timeout -k 10 "$t" python3 -B "$ROOT/scripts/cache-census.py" check </dev/null) ;;
  esac
  V_RC=$?
  if [ "$V_RC" -ne 0 ]; then V_STATE=undecided
  elif [ -z "$V_OUT" ]; then V_STATE=ok
  else V_STATE=bad; fi
}

CHECKS=(gsd-secret-guard key-coverage global-canon-coverage cache-census)
severity_of() { case "$1" in gsd-secret-guard) echo high ;; *) echo normal ;; esac; }
actor_of()    { case "$1" in gsd-secret-guard) echo human ;; *) echo either ;; esac; }
source_of() {
  case "$1" in
    gsd-secret-guard)      echo "$ROOT/dhx/dhx-gsd-secret-guard-watch.sh" ;;
    key-coverage)          echo "$ROOT/dhx/dhx-key-coverage-audit.sh" ;;
    global-canon-coverage) echo "$ROOT/dhx/dhx-global-claude-md-write-ask.py" ;;
    cache-census)          echo "$ROOT/scripts/cache-census.py" ;;
  esac
}

cmd_check() {
  local c
  for c in "${CHECKS[@]}"; do
    verdict "$c"
    printf '%s: %s (rc %s)\n' "$c" "$V_STATE" "$V_RC"
    [ "$V_STATE" = bad ] && printf '%s\n' "$V_OUT" | sed 's/^/    /'
  done
  return 0
}

cmd_run() {
  resolve_emitter
  local open read_ok=1 c key title body k bad=0 undecided=0 fails=0 summary=()
  open=$(open_keys) || { read_ok=0; open=""; say "cannot read $OUTBOX/$PRODUCER.jsonl; no alert will be closed this run"; }
  for c in "${CHECKS[@]}"; do
    verdict "$c"
    case "$V_STATE" in
      undecided)
        undecided=$((undecided + 1)); summary+=("$c=undecided(rc=$V_RC)"); continue ;;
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
          fails=$((fails + 1)); summary+=("$c=bad($key, fire failed)")
        fi ;;
    esac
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
    --counts "{\"bad\":$bad,\"undecided\":$undecided,\"emit_failures\":$fails}" || return 1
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

case "${1:-run}" in
  run)        cmd_run ;;
  check)      cmd_check ;;
  install)    cmd_install ;;
  uninstall)  cmd_uninstall ;;
  -h|--help)  sed -n '2,/^set -uo/p' "$SELF" | sed '$d' ;;
  *)          say "usage: $0 [run|check|install|uninstall]"; exit 64 ;;
esac
