#!/usr/bin/env python3
"""dhx-mini-orphan-guard.py — analyzer behind dhx-mini-orphan-guard.sh (PreToolUse:AskUserQuestion).
Patterns: HP-009, HP-061, HP-090

Checks a widget against the sweep its brief REGISTERED, never the transcript.
HP-090: with the real API the message that called AskUserQuestion reaches the
transcript only after this hook returns, so the brief text is unreadable here
however long the hook waits. `/dhx:discuss mini` therefore registers its sweep
rows and question texts first (`dhx_orphan_scan.py --register`, which rejects an
unrouted fork), and this hook reads the session's records and the widget's
`tool_input`: no transcript read, no wait.

Verdicts (dhx_orphan_scan.judge):
  ok           every question is one a record registered (routed at registration).
  defects      a registered widget (some question enrolled) carries a question
               whose text differs from its record, or one no record holds.
  unenrolled   no question matches any record: another skill's widget, a CONFIRM
               ask, or a mini widget whose brief never registered.

Policy:
  defects      refuse ONCE per widget, telling it to re-register. "Once" is keyed
               on session + the widget's question texts, so an identical re-ask
               goes through (allow-after-refusal), and a repaired re-ask with new
               wording is checked afresh. A turn (the payload's `prompt_id`, else
               the session) is refused at most MAX_TURN_REFUSALS times, so a model
               that keeps rewording without repairing cannot loop.
  unenrolled   allowed and logged, except (REFUSE_UNREGISTERED) an unenrolled
               widget with a question opening `F<n>` (the mini fork-id pin) is
               refused once the same way (verdict `unregistered`), to prompt the
               missing registration: a rejected register call does not stop the
               widget called in the same message. On since skills 4447c0972 made
               mini register; DHX_MINI_ORPHAN_REFUSE_UNREGISTERED=0/1 overrides.

Every widget is logged, one JSON object per line, to $DHX_MINI_ORPHAN_LOG
(default ~/.cache/dhx/mini-orphan-guard.jsonl), beside the helper's `register`
and `reject` lines. Actions: refuse, allow, allow-after-refusal, allow-turn-cap.
Prints a `permissionDecision:"deny"` JSON object to refuse, nothing to allow.
Exit 0 always (HP-061); fails open on anything it cannot read.
"""
import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
import dhx_orphan_scan as scan  # noqa: E402 — the module sits beside this file's real path

LOG = scan.LOG
MAX_TURN_REFUSALS = 2
REFUSE_UNREGISTERED = True
UNREGISTERED = "unregistered"
REGISTER_CMD = "python3 -B ~/.local/share/dhx-guards/current/dhx/dhx_orphan_scan.py --register"


def refuse_unregistered():
    v = os.environ.get("DHX_MINI_ORPHAN_REFUSE_UNREGISTERED")
    return REFUSE_UNREGISTERED if v not in ("0", "1") else v == "1"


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
                if rec.get("turn") == turn:
                    spent += 1
    except OSError:
        pass
    return seen, spent


def reason(verdict, defects, fids, brief):
    if verdict == UNREGISTERED:
        return (
            "Mini-orphan guard: this widget asks %s, but no sweep was registered for it in this session, "
            "so none of its forks can be traced to a sweep row. A /dhx:discuss mini brief registers its "
            "sweep rows and question texts before its widget: `%s` with "
            '{"sweep": "<the sweep block>", "questions": ["F1 · …", …]} on stdin. Register, print the '
            "sweep it accepted, then call AskUserQuestion with exactly the registered questions. If this "
            "is not a mini fork widget, re-ask it unchanged: this guard refuses a given widget once."
            % (", ".join("F%d" % n for n in fids), REGISTER_CMD))
    return (
        "Mini-orphan guard: this widget does not match the sweep registered for it (record %s): %s. "
        "Every question on a registered widget must be one the brief registered, and registration "
        "accepts a question only when a sweep row routes its id (`→ F<n>`, `residual → F<n>`). Repair "
        "the brief, register the corrected sweep and questions again (`%s`), print that sweep, then "
        "call AskUserQuestion with exactly the registered question texts. This guard refuses a given "
        "widget once; an identical re-ask goes through."
        % (brief, "; ".join(defects), REGISTER_CMD))


def main():
    try:
        payload = json.loads(sys.stdin.read() or "{}")
    except ValueError:
        return 0
    if not isinstance(payload, dict) or payload.get("tool_name") not in (None, "AskUserQuestion"):
        return 0
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict) or not isinstance(tool_input.get("questions"), list):
        return 0
    session = payload.get("session_id") or ""
    records = scan.load_records(session)
    verdict, brief, enrolled, defects = scan.judge(tool_input, records)
    fids = scan.widget_fids(tool_input) or []
    if verdict == scan.UNENROLLED and fids and refuse_unregistered():
        verdict = UNREGISTERED
    key = widget_key(session, tool_input)
    turn = payload.get("prompt_id") or "session"
    rec = {
        "ts": scan.now_iso(), "session_id": session, "tool_use_id": payload.get("tool_use_id"),
        "turn": turn, "key": key, "verdict": verdict, "brief": brief, "fids": fids,
        "ids": [scan.question_id(q.get("question", "")) for q in tool_input["questions"] if isinstance(q, dict)],
        "enrolled": enrolled, "defects": defects, "records": len(records), "cwd": payload.get("cwd"),
    }
    action = "allow"
    if verdict in (scan.DEFECTS, UNREGISTERED):
        seen, spent = prior(key, session, turn)
        if seen:
            action = "allow-after-refusal"
        elif spent >= MAX_TURN_REFUSALS:
            action = "allow-turn-cap"
        else:
            action = "refuse"
    rec["action"] = action
    scan.log(rec)
    if action == "refuse":
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason(verdict, defects, fids, brief),
        }}))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:  # fail open: a crash here must never block a widget
        sys.exit(0)
