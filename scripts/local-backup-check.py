#!/usr/bin/env python3
"""local-backup-check.py — the posture checks `local-backup` and `local-backup-weekly`.

Judges the local restic backup of WSL home state (personal repo backup/local-backup.sh, daily
local-backup.timer + weekly local-prune.timer, repository on the E: USB drive) from two small files
only, so the hourly posture pass never touches the drive and never runs the backup's own code.
Run by scripts/dhx-posture-watch.sh under its verdict contract:
  exit 0, no stdout  healthy (also: not enrolled here, or enrollment retired)
  exit 0, stdout     bad; line 1 is the alert title. The text names only instants already
                     recorded (never a running age or a per-retry error), so one standing bad state
                     keeps one alert key — the runner keys alerts on a digest of the text.
  exit 3             could not decide (an unreadable or invalid file, a failed systemd query);
                     the reason goes to stderr and the open alert stays as it was.

Usage:  local-backup-check.py fresh | weekly

WHAT EACH CHECKS (operator rulings 2026-11-29, reports/2026-11-29-presteer-posture-local-backup-
evidence/: versioned status file, explicit enrollment, 36 h, a separate weekly check):
  enrollment  ${DHX_POSTURE_CONFIG_DIR:-${XDG_CONFIG_HOME:-~/.config}/dhx-posture}/local-backup.json.
              Missing, or status "retired": silent (this machine is not set up, or was decommissioned
              on purpose). Unreadable or malformed: could not decide.
  fresh       the backup program exists and is executable; the daily timer is loaded, enabled and
              active (`systemctl --user show`); the status file exists and records a success; the
              last success is under 36 h old.
  weekly      the weekly timer is loaded, enabled and active; the last actual data check passed
              (a failure stays open until a later check passes); the last weekly attempt did not
              fail early (drive unreachable, forget failed); and a weekly attempt has ended within
              8 days of the previous one (of install, for the first): one missed Sunday plus a day.
              A missing status file is left to `fresh`, so one cause raises one alert.
  status file <state_dir>/status-v1.json; shape in local-backup.sh's header. Any field out of
              shape, an unknown version, or a timestamp in the future (beyond 5 min of skew) is
              could-not-decide, never healthy.

Env seams (the probe's): DHX_POSTURE_CONFIG_DIR, DHX_POSTURE_SYSTEMCTL (the systemctl program),
DHX_POSTURE_NOW (an ISO-8601 instant standing in for now).
Probe: tests/probes/probe-posture-watch.sh; the shared sample status document both repos test
against is tests/probes/fixtures/local-backup-status-v1.json.
"""
import json
import os
import subprocess
import sys
from datetime import datetime, timedelta, timezone

FRESH_LIMIT = timedelta(hours=36)
WEEKLY_LIMIT = timedelta(days=8)
SKEW = timedelta(minutes=5)
STEPS = ("reach", "forget", "check")
OUTCOMES = ("ok", "partial", "unreachable", "failed")


class Undecided(Exception):
    pass


def now():
    v = os.environ.get("DHX_POSTURE_NOW")
    return parse_ts(v, "DHX_POSTURE_NOW", allow_future=True) if v else datetime.now(timezone.utc)


def parse_ts(v, what, allow_future=False):
    if not isinstance(v, str) or not v:
        raise Undecided(f"{what} is not a timestamp: {v!r}")
    try:
        t = datetime.fromisoformat(v)
    except ValueError:
        raise Undecided(f"{what} is not ISO-8601: {v!r}")
    if t.tzinfo is None:
        raise Undecided(f"{what} carries no UTC offset: {v!r}")
    if not allow_future and t > now() + SKEW:
        raise Undecided(f"{what} is in the future: {v}")
    return t


def load_json(path, what):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError) as e:
        raise Undecided(f"{what} unreadable ({path}): {e}")


def enrollment():
    base = os.environ.get("DHX_POSTURE_CONFIG_DIR") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config"),
        "dhx-posture")
    path = os.path.join(base, "local-backup.json")
    if not os.path.lexists(path):
        return None
    e = load_json(path, "enrollment")
    if not isinstance(e, dict) or e.get("version") != 1:
        raise Undecided(f"enrollment {path}: not version 1")
    if e.get("status") == "retired":
        return None
    if e.get("status") != "active":
        raise Undecided(f"enrollment {path}: status {e.get('status')!r}")
    for k in ("program", "state_dir", "timer", "weekly_timer"):
        if not isinstance(e.get(k), str) or not e[k]:
            raise Undecided(f"enrollment {path}: field {k!r} missing")
    return e


def timer_problem(unit):
    prog = os.environ.get("DHX_POSTURE_SYSTEMCTL") or "systemctl"
    try:
        r = subprocess.run([prog, "--user", "show", "-p", "LoadState", "-p", "UnitFileState",
                            "-p", "ActiveState", unit], capture_output=True, text=True, timeout=20)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Undecided(f"systemctl query for {unit} failed: {e}")
    if r.returncode != 0:
        raise Undecided(f"systemctl query for {unit} exited {r.returncode}: {r.stderr.strip()[:200]}")
    props = dict(l.split("=", 1) for l in r.stdout.splitlines() if "=" in l)
    if not all(k in props for k in ("LoadState", "UnitFileState", "ActiveState")):
        raise Undecided(f"systemctl query for {unit} returned no unit state")
    if (props["LoadState"], props["UnitFileState"], props["ActiveState"]) != ("loaded", "enabled", "active"):
        return (f"local backup timer {unit} is not running "
                f"(load={props['LoadState']}, enabled={props['UnitFileState']}, active={props['ActiveState']})")
    return None


def run_rec(v, what, fields):
    if v is None:
        return None
    if not isinstance(v, dict):
        raise Undecided(f"status: {what} is not an object")
    v = dict(v)
    v["_ended"] = parse_ts(v.get("ended"), f"status {what}.ended")
    if not isinstance(v.get("rc"), int) or isinstance(v.get("rc"), bool):
        raise Undecided(f"status: {what}.rc is not an integer")
    for k, allowed in fields.items():
        if v.get(k) not in allowed:
            raise Undecided(f"status: {what}.{k} is {v.get(k)!r}")
    return v


def status(e):
    path = os.path.join(e["state_dir"], "status-v1.json")
    if not os.path.lexists(path):
        return None, path
    s = load_json(path, "status file")
    if not isinstance(s, dict) or s.get("version") != 1:
        raise Undecided(f"status file {path}: unsupported version {s.get('version') if isinstance(s, dict) else s!r}")
    s["_installed"] = parse_ts(s.get("installed_at"), "status installed_at")
    ls = s.get("last_success")
    s["_success"] = None if ls is None else parse_ts(ls, "status last_success")
    run_rec(s.get("last_run"), "last_run", {"outcome": OUTCOMES})
    w = s.get("weekly")
    if not isinstance(w, dict):
        raise Undecided("status: weekly is not an object")
    s["_attempt"] = run_rec(w.get("last_attempt"), "weekly.last_attempt", {"step": STEPS})
    s["_check"] = run_rec(w.get("last_check"), "weekly.last_check", {})
    return s, path


def fresh(e):
    prog = e["program"]
    if not (os.path.isfile(prog) and os.access(prog, os.X_OK)):
        return [f"local backup is enrolled but its program is missing: {prog}",
                "Reinstall it, or retire the enrollment: local-backup.sh retire"]
    p = timer_problem(e["timer"])
    if p:
        return [p, f"Check: systemctl --user status {e['timer']}; re-enable with systemctl --user enable --now {e['timer']}"]
    s, path = status(e)
    if s is None:
        return [f"local backup has never succeeded: no status file at {path}",
                f"Run: {prog} backup"]
    if s["_success"] is None:
        return [f"local backup has never succeeded since install at {s['installed_at']}",
                f"Check: journalctl --user -u local-backup.service; run {prog} backup"]
    if now() - s["_success"] >= FRESH_LIMIT:
        return [f"local backup stale: no snapshot since {s['last_success']}",
                "Check: systemctl --user status local-backup.service; is the E: USB drive attached at /mnt/e?"]
    return None


def weekly(e):
    p = timer_problem(e["weekly_timer"])
    if p:
        return [p, f"Check: systemctl --user status {e['weekly_timer']}; re-enable with systemctl --user enable --now {e['weekly_timer']}"]
    s, _ = status(e)
    if s is None:
        return None   # `fresh` alerts on a missing status file; one cause, one alert
    c, a = s["_check"], s["_attempt"]
    if c and c["rc"] != 0:
        return [f"local backup data check failed at {c['ended']} (rc {c['rc']})",
                "Check: journalctl --user -u local-prune.service; a failed restic check can mean repository damage. It clears when a later weekly check passes."]
    if a and a["rc"] != 0:
        why = {"reach": "the repository was not reachable (E: drive detached?)",
               "forget": "retention forget/prune failed before the data check"}.get(a["step"], a["step"])
        return [f"local backup weekly maintenance failed at {a['ended']}: {why}",
                "Check: journalctl --user -u local-prune.service"]
    ref, label = (a["_ended"], a["ended"]) if a else (s["_installed"], s["installed_at"])
    if now() - ref > WEEKLY_LIMIT:
        return [f"local backup weekly maintenance has not run since {label}",
                f"Check: systemctl --user status {e['weekly_timer']} local-prune.service"]
    return None


def main(argv):
    if len(argv) != 2 or argv[1] not in ("fresh", "weekly"):
        print("usage: local-backup-check.py fresh|weekly", file=sys.stderr)
        return 64
    try:
        e = enrollment()
        if e is None:
            return 0
        out = (fresh if argv[1] == "fresh" else weekly)(e)
    except Undecided as u:
        print(f"local-backup-check: {u}", file=sys.stderr)
        return 3
    if out:
        print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

r'''
presteer-evidence: reports/2026-11-29-presteer-posture-local-backup-evidence/presteer-release-1.json
'''
