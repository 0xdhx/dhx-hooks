#!/usr/bin/env python3
"""dhx-mini-orphan-guard.py — analyzer behind dhx-mini-orphan-guard.sh (PreToolUse:AskUserQuestion).
Patterns: HP-009, HP-061, HP-090

Reads the PreToolUse payload on stdin, waits (up to WAIT_S) for the widget's
own tool_use entry to reach `transcript_path` — HP-090: at hook entry the
message being executed, text and tool_use alike, may not be on disk yet — then
reads the turn's assistant text backwards to the last human message, and asks dhx_orphan_scan.check()
whether every `F<n>` question on the widget is routed by a row of the latest
sweep. Prints a `permissionDecision:"deny"` JSON object to refuse, nothing to
allow. Exit 0 always (HP-061).

Policy:
  orphans      refuse ONCE per widget, naming each orphan and the repair; the
               refusal also names a brief whose orphan-scan line said 0.
               "Once" is keyed on session + the widget's question texts, so an
               identical re-ask goes through (allow-after-refusal), and a
               repaired re-ask with new wording is checked afresh. A turn is
               refused at most MAX_TURN_REFUSALS times, so a model that keeps
               rewording without repairing cannot loop.
  nosweep      refuse once, same keying — but only when the widget's own entry
               was seen on disk, so the text before it was too: then a missing
               sweep is a brief that never printed one (or printed it where the
               transcript stores no text). Unseen → allowed as unparseable.
  skip, ok, unparseable, no transcript, widget entry never on disk   allow.

Diagnostics (HP-090): every checked widget's record carries `waited_ms`, the time its own entry
took to reach the transcript. On a timeout the record also carries `diag` (path, and the file's
size, mtime and last entry at hook entry and at give-up), and a detached watcher (`--watch`,
same file, new session, stdio closed) appends an `action: watch` line with `landed_ms` once the
entry lands, or `null` after WATCH_S. Neither changes a verdict.

Every checked widget (any F-question) is logged, one JSON object per line, to
$DHX_MINI_ORPHAN_LOG (default ~/.cache/dhx/mini-orphan-guard.jsonl) — the file
the orphan-scan verify step reads. Actions: refuse, allow, allow-after-refusal,
allow-turn-cap.
"""
import hashlib
import json
import os
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import dhx_orphan_scan as scan  # noqa: E402 — the module sits beside this file's real path

LOG = os.environ.get("DHX_MINI_ORPHAN_LOG") or os.path.expanduser("~/.cache/dhx/mini-orphan-guard.jsonl")
MAX_TURN_REFUSALS = 2
WAIT_S = float(os.environ.get("DHX_MINI_ORPHAN_WAIT_S") or 2.0)
# After a timeout, a detached watcher records when the widget entry does land (HP-090: a bridged
# background session's entry was still absent after 2 s, 2026-10-14). Diagnostics only.
WATCH_S = float(os.environ.get("DHX_MINI_ORPHAN_WATCH_S") or 120.0)
REFUSE_ON = (scan.ORPHANS, scan.NOSWEEP)


def widget_key(session, tool_input):
    qs = [q.get("question", "") for q in (tool_input.get("questions") or []) if isinstance(q, dict)]
    h = hashlib.sha256(json.dumps(sorted(qs), ensure_ascii=False).encode()).hexdigest()[:16]
    return "%s:%s" % (session, h)


def prior(key, session, turn):
    """(refused this widget before?, refusals already spent in this turn)."""
    seen, spent = False, 0
    try:
        with open(LOG, encoding="utf-8", errors="replace") as f:
            for line in f:
                if session not in line or '"refuse"' not in line:
                    continue
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                if rec.get("action") != "refuse" or rec.get("session_id") != session:
                    continue
                if rec.get("key") == key:
                    seen = True
                if turn and rec.get("turn") == turn:
                    spent += 1
    except OSError:
        pass
    return seen, spent


def log(rec):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except OSError:
        pass


def file_state(path):
    """Size, mtime and the last JSON entry's shape — what the hook could see, for the log."""
    try:
        st = os.stat(path)
    except OSError as exc:
        return {"error": type(exc).__name__}
    last = None
    for raw in scan._reverse_lines(path):
        try:
            e = json.loads(raw)
        except ValueError:
            continue
        if isinstance(e, dict):
            last = {"type": e.get("type"), "timestamp": e.get("timestamp"), "uuid": e.get("uuid")}
            break
    return {"size": st.st_size, "mtime": round(st.st_mtime, 3), "last": last}


def spawn_watcher(path, tid, session, t0):
    """Detached: poll for the widget entry up to WATCH_S, then log when (or that it never) landed.
    stdio closed and a new session, so neither the hook's pipe nor its process group holds it."""
    import subprocess
    try:
        subprocess.Popen(
            [sys.executable, "-B", os.path.realpath(__file__), "--watch", path, tid, session, repr(t0)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True)
    except OSError:
        pass


def watch(path, tid, session, t0):
    t0 = float(t0)
    landed = scan.wait_for_entry(path, tid, max(0.0, WATCH_S - (time.time() - t0)), step=0.1)
    log({"ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "session_id": session,
         "tool_use_id": tid, "action": "watch",
         "landed_ms": int((time.time() - t0) * 1000) if landed else None,
         "watched_s": WATCH_S, "file": file_state(path)})
    return 0


def ids(ns):
    return ", ".join("F%d" % n for n in ns)


def reason(r):
    if r.verdict == scan.NOSWEEP:
        return (
            "Mini-orphan guard: this widget asks %s, but no assumption sweep (the `premise` / `lever` / "
            "`generalization` / `trigger` / `topic-scope` rows) appears in this turn's text, so none of "
            "its forks can be traced to a sweep row. Print the brief's sweep block as ordinary text — "
            "every fork routed from a row (`→ F<n>`, `residual → F<n>`) — then call AskUserQuestion "
            "again. This guard refuses a given widget once; an identical re-ask goes through."
            % ids(r.fids))
    lines = [
        "Mini-orphan guard: %s %s on this widget but no row of the brief's latest sweep routes %s "
        "(the sweep routes %s). Every fork row must trace to a sweep row "
        "(discuss-mini.md, \"Every emitted fork row traces to a sweep row\")."
        % (ids(r.orphans), "is" if len(r.orphans) == 1 else "are",
           "it" if len(r.orphans) == 1 else "them", ids(r.routed) or "nothing"),
    ]
    if r.scan_says_zero:
        lines.append("The brief's `orphan-scan` line reads 0, so the scan did not run or missed this.")
    lines.append(
        "Repair, then re-ask: for each orphan, either split a `settled` row that was too narrow so its "
        "residue routes to it (`residual → F<n>`), or re-home the fork under the row whose class it "
        "belongs to. Print the corrected sweep block as text with the line "
        "`orphan-scan  F<n> → <class> (split|re-homed)` per repair, then call AskUserQuestion again. "
        "If the fork has no class, drop it from the widget instead. This guard refuses a given widget "
        "once; an identical re-ask goes through.")
    return " ".join(lines)


def main():
    try:
        payload = json.loads(sys.stdin.read() or "{}")
    except ValueError:
        return 0
    if not isinstance(payload, dict) or payload.get("tool_name") not in (None, "AskUserQuestion"):
        return 0
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return 0
    path = payload.get("transcript_path")
    session = payload.get("session_id") or ""
    if not path or not os.path.isfile(path):
        texts, turn, detail = [], None, "no transcript"
        r = scan.check(texts, tool_input)
        if r.verdict == scan.SKIP:
            return 0
        r = scan.Result(scan.UNPARSEABLE, r.fids, detail=detail)
    else:
        tid = payload.get("tool_use_id") or ""
        t0 = time.time()
        at_entry = file_state(path)
        on_disk = scan.wait_for_entry(path, tid, WAIT_S) if tid else False
        waited_ms = int((time.time() - t0) * 1000)
        texts, turn = scan.window_texts(path)
        r = scan.check(texts, tool_input)
        if r.verdict == scan.SKIP:
            return 0
        if not on_disk:
            # The widget's own entry never reached disk, so neither may the brief: what is
            # on disk is at best an EARLIER sweep of this turn (a repaired brief judged
            # against the one it repairs). Never refuse on a sweep we cannot see (HP-090).
            r = scan.Result(scan.UNPARSEABLE, r.fids, r.routed, r.orphans, r.scan_says_zero,
                            detail="widget entry not on disk after %.1fs (would be %s)" % (WAIT_S, r.verdict))
            diag = {"path": path, "at_entry": at_entry, "at_giveup": file_state(path)}
            if tid:
                spawn_watcher(path, tid, session, t0)
    key = widget_key(session, tool_input)
    rec = {
        "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "session_id": session, "tool_use_id": payload.get("tool_use_id"), "turn": turn,
        "key": key, "verdict": r.verdict, "fids": r.fids, "routed": r.routed,
        "orphans": r.orphans, "scan_says_zero": r.scan_says_zero, "detail": r.detail,
        "cwd": payload.get("cwd"),
    }
    if path and os.path.isfile(path):
        rec["waited_ms"] = waited_ms
        if not on_disk:
            rec["diag"] = diag
    action = "allow"
    if r.verdict in REFUSE_ON:
        seen, spent = prior(key, session, turn)
        if seen:
            action = "allow-after-refusal"
        elif spent >= MAX_TURN_REFUSALS:
            action = "allow-turn-cap"
        else:
            action = "refuse"
    rec["action"] = action
    log(rec)
    if action == "refuse":
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason(r),
        }}))
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 6 and sys.argv[1] == "--watch":
        try:
            sys.exit(watch(*sys.argv[2:6]))
        except Exception:
            sys.exit(0)
    try:
        sys.exit(main())
    except Exception:  # fail open: a crash here must never block a widget
        sys.exit(0)
