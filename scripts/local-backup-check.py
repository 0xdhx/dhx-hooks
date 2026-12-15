#!/usr/bin/env python3
"""local-backup-check.py — the posture checks on enrolled restic backups: `local-backup`,
`local-backup-weekly`, and the pair `backup-<name>` / `backup-<name>-weekly` for every other enrollment.

Judges each enrolled backup job from two small files only, so the hourly posture pass never touches a
repository and never runs a backup's own code. The first job enrolled was the local restic backup of
WSL home state (personal repo backup/local-backup.sh, repository on the E: USB drive, 2026-11-29); since
2026-12-07 the same rule judges the R2 nightly + weekly prune (backup.sh, prune.sh) and the OneDrive
mirror (mirror.sh), each enrolled by the personal repo's backup/posture-enroll.sh.
Run by scripts/dhx-posture-watch.sh under its verdict contract:
  exit 0, no stdout  healthy (also: not enrolled here, or enrollment retired)
  exit 0, stdout     bad; line 1 is the alert title. The text names only instants already
                     recorded (never a running age or a per-retry error), so one standing bad state
                     keeps one alert key — the runner keys alerts on a digest of the text.
  exit 3             could not decide (an unreadable or invalid file, a failed systemd query);
                     the reason goes to stderr and the open alert stays as it was.

Usage:  local-backup-check.py fresh | weekly [<enrollment>]    (default: local-backup)
        local-backup-check.py list    the extra enrollments, one per line: the name, then `fresh-only`
                                      (a snapshots-dir enrollment: no weekly check) and `severity=high`
                                      when they apply; exit 3 (after printing the valid ones) when a file
                                      is badly named or the dir unreadable

ENROLLMENTS (operator rulings 2026-11-29, reports/2026-11-29-presteer-posture-local-backup-evidence/:
versioned status file, explicit enrollment, 36 h, a separate weekly check; 2026-12-07, reports/
2026-12-07-presteer-posture-backup-enrollments-evidence/: one check pair per enrollment file under a
reserved `backup-` prefix, deletion never closes an alert, retire does):
  dir         ${DHX_POSTURE_CONFIG_DIR:-${XDG_CONFIG_HOME:-~/.config}/dhx-posture}/. Every <name>.json is an
              enrollment. local-backup.json is judged as `local-backup` / `local-backup-weekly` and keeps
              its 2026-11-29 alert text byte for byte (its alert keys are digests of that text); any other
              name must match [a-z0-9][a-z0-9-]* and not end in -weekly, and is judged by the runner as
              `backup-<name>` / `backup-<name>-weekly`, titled "backup <name> …".
  file        {"version": 1, "status": "active"|"retired", "program", "state_dir", "timer", "weekly_timer"}
              plus, optional: "weekly_program" (the weekly job's script, when it is not `program`),
              "service" / "weekly_service" (default: the timer's name with .service), "retire_command"
              (the hint an alert prints). A leading ~ in a path is expanded. Missing, or status "retired":
              silent (this machine is not set up, or the job was retired on purpose; a retired job's
              checks keep running and read silent, which is what closes its open alerts). Unreadable or
              malformed: could not decide. A DELETED file's open alert is left open by the runner: an
              empty or misread folder must never look like a recovery. Retire, then delete.
  fresh       the program exists and is executable; the daily timer is loaded, enabled and active
              (`systemctl --user show`); the status file exists and records a success; the last
              success is under 36 h old.
  weekly      the weekly program (when named) exists; the weekly timer is loaded, enabled and active;
              the last actual data check passed (a failure stays open until a later check passes); the
              last weekly attempt did not fail early (repository unreachable, forget failed; an extra
              enrollment's title carries the exit code, so a restic lock failure reads "(rc 11)"); and
              a weekly attempt has ended within 8 days of the previous one (of install, for the first):
              one missed Sunday plus a day. A missing status file is left to `fresh`, so one cause raises
              one alert. A weekly-only job (no daily program) cannot be enrolled yet.
  kind        (2026-12-15) "kind": "status-file" (the default, everything above) or "snapshots-dir":
              {"version": 1, "status", "kind": "snapshots-dir", "repo"} plus, optional, "hint" (the alert's
              second line) and "retire_command". Judged on the RECEIVING side, for a host that backs up into
              a repository here and has no hub of its own (X870E into DhxZ790's append-only rest-server):
              healthy iff the newest regular file in <repo>/snapshots has an mtime under 36 h old. An empty
              snapshots dir alerts ("has never received a snapshot"); a repo or snapshots dir that is
              missing or unreadable (the E: drive detached), or a newest mtime in the future beyond 5 min,
              is could-not-decide. Fresh only: `list` marks it `fresh-only`, so the runner judges just
              `backup-<name>`, and `weekly` on it is silent. The title names the repo, the 36 h bound and
              the newest snapshot's instant, never a running age, so a standing state keeps one key.
              It reads one directory listing, never the repository's contents.
  severity    (2026-12-15) optional, any kind: "normal" (default) or "high"; `list` prints `severity=high`
              and the runner fires the enrollment's checks at that severity.
  status file <state_dir>/status-v1.json; shape in local-backup.sh's header (writers: local-backup.sh, and
              the personal repo's backup/status-v1.sh for backup.sh, prune.sh, mirror.sh). Any field out
              of shape, an unknown version, or a timestamp in the future (beyond 5 min of skew) is
              could-not-decide, never healthy.

Env seams (the probe's): DHX_POSTURE_CONFIG_DIR, DHX_POSTURE_SYSTEMCTL (the systemctl program),
DHX_POSTURE_NOW (an ISO-8601 instant standing in for now).
Probe: tests/probes/probe-posture-watch.sh; the shared sample status document both repos test
against is tests/probes/fixtures/local-backup-status-v1.json.
"""
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

FRESH_LIMIT = timedelta(hours=36)
WEEKLY_LIMIT = timedelta(days=8)
SKEW = timedelta(minutes=5)
STEPS = ("reach", "forget", "check")
KINDS = ("status-file", "snapshots-dir")
SEVERITIES = ("normal", "high")
OUTCOMES = ("ok", "partial", "unreachable", "failed")
LEGACY = "local-backup"          # the first enrollment: fixed check names, its 2026-11-29 alert text
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")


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


def config_dir():
    return os.environ.get("DHX_POSTURE_CONFIG_DIR") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config"),
        "dhx-posture")


def valid_name(n):
    return bool(NAME_RE.match(n)) and not n.endswith("-weekly")


def list_flags(name):
    """The words `list` prints after a name: `fresh-only` for a snapshots-dir enrollment, `severity=high`.
    Read leniently: an unreadable or malformed file gets no flags, so the runner judges the full pair and
    each check reports it could not decide (the open alerts stay as they were)."""
    try:
        with open(os.path.join(config_dir(), name + ".json"), encoding="utf-8") as f:
            e = json.load(f)
    except (OSError, ValueError):
        return []
    if not isinstance(e, dict):
        return []
    return (["fresh-only"] if e.get("kind") == "snapshots-dir" else []) + \
           (["severity=high"] if e.get("severity") == "high" else [])


def listing():
    """The extra enrollments: every <name>.json in the config dir but local-backup.json, which the
    runner always judges under its two fixed check names. → (valid names, invalid names), sorted."""
    base = config_dir()
    if not os.path.lexists(base):
        return [], []
    try:
        entries = sorted(os.listdir(base))
    except OSError as e:
        raise Undecided(f"enrollment dir {base} unreadable: {e}")
    names, bad = [], []
    for f in entries:
        if not f.endswith(".json") or f == LEGACY + ".json":
            continue
        n = f[:-len(".json")]
        (names if valid_name(n) else bad).append(n)
    return sorted(names), sorted(bad)


def enrollment(name):
    if name != LEGACY and not valid_name(name):
        raise Undecided(f"enrollment name {name!r}: not [a-z0-9-] or ends in -weekly")
    path = os.path.join(config_dir(), name + ".json")
    if not os.path.lexists(path):
        return None
    e = load_json(path, "enrollment")
    if not isinstance(e, dict) or e.get("version") != 1:
        raise Undecided(f"enrollment {path}: not version 1")
    if e.get("status") == "retired":
        return None
    if e.get("status") != "active":
        raise Undecided(f"enrollment {path}: status {e.get('status')!r}")
    kind = e.get("kind", "status-file")
    if kind not in KINDS or (kind != "status-file" and name == LEGACY):
        raise Undecided(f"enrollment {path}: kind {kind!r}")
    if e.get("severity", "normal") not in SEVERITIES:
        raise Undecided(f"enrollment {path}: severity {e.get('severity')!r}")
    e["_kind"], e["_name"], e["_path"] = kind, name, path
    if kind == "snapshots-dir":
        if not isinstance(e.get("repo"), str) or not e["repo"]:
            raise Undecided(f"enrollment {path}: field 'repo' missing")
        for k in ("hint", "retire_command"):
            if k in e and (not isinstance(e[k], str) or not e[k]):
                raise Undecided(f"enrollment {path}: field {k!r} is not a non-empty string")
        e["repo"] = os.path.expanduser(e["repo"])
        return e
    for k in ("program", "state_dir", "timer", "weekly_timer"):
        if not isinstance(e.get(k), str) or not e[k]:
            raise Undecided(f"enrollment {path}: field {k!r} missing")
    for k in ("weekly_program", "service", "weekly_service", "retire_command"):
        if k in e and (not isinstance(e[k], str) or not e[k]):
            raise Undecided(f"enrollment {path}: field {k!r} is not a non-empty string")
    for k in ("program", "weekly_program", "state_dir"):
        if k in e:
            e[k] = os.path.expanduser(e[k])
    return e


def service_of(timer):
    return timer[:-len(".timer")] + ".service" if timer.endswith(".timer") else timer


def words(e):
    """The alert wording for one enrollment. local-backup.json keeps its 2026-11-29 text byte for byte:
    the alert key is a digest of the text, so a reworded title would close and re-fire a standing alert."""
    legacy = e["_name"] == LEGACY
    # local-backup.json names its services as the 2026-11-29 text did, whatever its timers (the host
    # profile's are host-backup/host-weekly): deriving them would re-key a standing alert there.
    svc = "local-backup.service" if legacy else (e.get("service") or service_of(e["timer"]))
    return {
        "label": "local backup" if legacy else f"backup {e['_name']}",
        "svc": svc,
        "wsvc": "local-prune.service" if legacy else (e.get("weekly_service") or service_of(e["weekly_timer"])),
        "legacy": legacy,
        "run": f"{e['program']} backup" if legacy else f"systemctl --user start {svc}",
        "retire": "local-backup.sh retire" if legacy else (
            e.get("retire_command") or f'set "status": "retired" in {e["_path"]}'),
        "what": "snapshot" if legacy else "success",
        "where": "; is the E: USB drive attached at /mnt/e?" if legacy else "",
        "reach": "the repository was not reachable (E: drive detached?)" if legacy
                 else "the repository was not reachable",
        "rc": (lambda rc: "") if legacy else (lambda rc: f" (rc {rc})"),
    }


def timer_problem(unit, label):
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
        return (f"{label} timer {unit} is not running "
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
    if e["_kind"] == "snapshots-dir":
        return snapshots_fresh(e)
    w, prog = words(e), e["program"]
    if not (os.path.isfile(prog) and os.access(prog, os.X_OK)):
        return [f"{w['label']} is enrolled but its program is missing: {prog}",
                f"Reinstall it, or retire the enrollment: {w['retire']}"]
    p = timer_problem(e["timer"], w["label"])
    if p:
        return [p, f"Check: systemctl --user status {e['timer']}; re-enable with systemctl --user enable --now {e['timer']}"]
    s, path = status(e)
    if s is None:
        return [f"{w['label']} has never succeeded: no status file at {path}",
                f"Run: {w['run']}"]
    if s["_success"] is None:
        return [f"{w['label']} has never succeeded since install at {s['installed_at']}",
                f"Check: journalctl --user -u {w['svc']}; run {w['run']}"]
    if now() - s["_success"] >= FRESH_LIMIT:
        return [f"{w['label']} stale: no {w['what']} since {s['last_success']}",
                f"Check: systemctl --user status {w['svc']}{w['where']}"]
    return None


def snapshots_fresh(e):
    """A snapshots-dir enrollment: the newest regular file in <repo>/snapshots must be under 36 h old.
    restic writes one file per snapshot there and never rewrites one, so the newest mtime is when the
    last snapshot arrived on this host."""
    label, repo = f"backup {e['_name']}", e["repo"]
    snaps = os.path.join(repo, "snapshots")
    if not os.path.isdir(repo):
        raise Undecided(f"repository {repo} is not there (is its drive attached?)")
    newest = None
    try:
        with os.scandir(snaps) as it:
            for ent in it:
                if ent.is_file(follow_symlinks=False):
                    m = ent.stat(follow_symlinks=False).st_mtime
                    newest = m if newest is None or m > newest else newest
    except OSError as x:
        raise Undecided(f"snapshots dir {snaps} unreadable: {x}")
    hint = e.get("hint") or (f"Check the host that backs up into {repo} (its backup job and timer), "
                             f"and that this host still receives (its repository server)")
    if newest is None:
        return [f"{label}: {repo} has never received a snapshot", hint]
    t = datetime.fromtimestamp(newest, timezone.utc)
    stamp = t.astimezone().isoformat(timespec="seconds")
    if t > now() + SKEW:
        raise Undecided(f"newest snapshot in {snaps} is stamped in the future: {stamp}")
    if now() - t > FRESH_LIMIT:
        return [f"{label}: no new snapshot for over 36 h in {repo} (newest {stamp})", hint]
    return None


def weekly(e):
    if e["_kind"] == "snapshots-dir":
        return None   # fresh only: `list` marks it, so the runner never asks; asked by hand, silent
    w = words(e)
    wprog = e.get("weekly_program")
    if wprog and not (os.path.isfile(wprog) and os.access(wprog, os.X_OK)):
        return [f"{w['label']} is enrolled but its weekly program is missing: {wprog}",
                f"Reinstall it, or retire the enrollment: {w['retire']}"]
    p = timer_problem(e["weekly_timer"], w["label"])
    if p:
        return [p, f"Check: systemctl --user status {e['weekly_timer']}; re-enable with systemctl --user enable --now {e['weekly_timer']}"]
    s, _ = status(e)
    if s is None:
        return None   # `fresh` alerts on a missing status file; one cause, one alert
    c, a = s["_check"], s["_attempt"]
    why = None
    if a and a["rc"] != 0:
        why = {"reach": w["reach"],
               "forget": "retention forget/prune failed before the data check"}.get(a["step"], a["step"])
    if c and c["rc"] != 0:
        title = f"{w['label']} data check failed at {c['ended']} (rc {c['rc']})"
        # An extra enrollment's title also names a LATER early-step failure (a held lock, say), so
        # the new failure re-keys and fires instead of hiding behind the standing check alert
        # (close review 2026-12-07, round 1). local-backup.json keeps its 2026-11-29 text.
        if why and not w["legacy"] and a["_ended"] > c["_ended"]:
            title += f"; weekly maintenance failed again at {a['ended']}: {why}{w['rc'](a['rc'])}"
        return [title,
                f"Check: journalctl --user -u {w['wsvc']}; a failed restic check can mean repository damage. It clears when a later weekly check passes."]
    if why:
        return [f"{w['label']} weekly maintenance failed at {a['ended']}: {why}{w['rc'](a['rc'])}",
                f"Check: journalctl --user -u {w['wsvc']}"]
    ref, label = (a["_ended"], a["ended"]) if a else (s["_installed"], s["installed_at"])
    if now() - ref > WEEKLY_LIMIT:
        return [f"{w['label']} weekly maintenance has not run since {label}",
                f"Check: systemctl --user status {e['weekly_timer']} {w['wsvc']}"]
    return None


def main(argv):
    verb = argv[1] if len(argv) > 1 else ""
    if verb == "list" and len(argv) == 2:
        try:
            names, bad = listing()
        except Undecided as u:
            print(f"local-backup-check: {u}", file=sys.stderr)
            return 3
        if names:
            print("\n".join(" ".join([n] + list_flags(n)) for n in names))
        if bad:
            print(f"local-backup-check: enrollment names not judged (want [a-z0-9-], not ending -weekly): "
                  f"{', '.join(bad)}", file=sys.stderr)
            return 3
        return 0
    if verb not in ("fresh", "weekly") or len(argv) > 3:
        print("usage: local-backup-check.py fresh|weekly [<enrollment>] | list", file=sys.stderr)
        return 64
    try:
        e = enrollment(argv[2] if len(argv) == 3 else LEGACY)
        if e is None:
            return 0
        out = (fresh if verb == "fresh" else weekly)(e)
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
presteer-evidence: reports/2026-12-07-presteer-posture-backup-enrollments-evidence/presteer-release-1.json
'''
