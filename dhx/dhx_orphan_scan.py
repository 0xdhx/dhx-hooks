"""dhx_orphan_scan — the mini sweep parser, and the registration helper the orphan guard checks against.
Patterns: HP-009, HP-061, HP-090

The contract it checks is `/dhx:discuss mini`'s, in
~/repos/<skills-monorepo>/dhx/discuss/references/discuss-mini.md: every fork row on the
DECIDE widget traces to a row of the brief's assumption sweep. The sweep is a
block of rows `premise`, `lever`, `generalization`, `trigger`, `topic-scope`;
each settles its class or routes a residue to fork ids (`→ F2`,
`residual → F2, F5`). A widget question whose id no row ROUTES is an ORPHAN.

A ROUTE is an id at the head of a comma-separated item after a `→` in a class
row (the item ends at `;`, `—`, the next `→` or the row's end). A mere mention
(`F3 is not this class's`) never routes, and neither does the `orphan-scan`
self-report line, which starts its own segment however it is spaced or decorated.

Two callers:

  --register (CLI, run by /dhx:discuss mini before its widget). HP-090: a
    PreToolUse hook cannot read the message that called its tool, so the brief
    hands its sweep and question texts over first. Reads JSON on stdin,
    {"sweep": "<the sweep block>", "questions": ["F1 · …", …]} (a question may
    also be an AskUserQuestion question object; only `.question` is read). It
    rejects, writing nothing, when a class row is missing, repeated or neither
    settles nor routes, or a question has no `<id> · ` opener, repeats an id, or
    is routed by no row. Otherwise it writes a private record (dir 0700, file
    0600) to RECORDS/<session>/<brief>.json, where the brief key hashes the
    question set, removes the session's older records that share an id with it
    (a re-registration supersedes), and prunes session dirs untouched for
    PRUNE_DAYS. The session is $CLAUDE_CODE_SESSION_ID (the Bash tool's env; the
    hook payload's session_id) or --session. Exit 0 registered, 1 rejected,
    2 unusable input.

  check() (scripts/orphan-scan-replay.py and the skills sweep-parse probe): the
    transcript-era verdict over a window of assistant texts, kept for the corpus
    replay. Verdicts `skip` (no F-questions), `nosweep`, `unparseable` (no full
    five-class region), `ok`, `orphans`.

The guard (dhx-mini-orphan-guard.py) reads the records through load_records()
and judges a widget with judge(); it never reads the transcript.
"""
import hashlib
import json
import os
import re
import sys
import time

SWEEP_START = re.compile(r"^[ \t]*premise\s+(settled|confirmed|corrected|refuted|REFUTED|→)", re.M)
# Registration takes the sweep it is handed, so any `premise` row starts it.
REG_START = re.compile(r"^\s*premise\b")
QID = re.compile(r"^\s*F(\d+)\b")
# A question's id: the text before its first ` · ` (`F3`, `Q5`, `Migration`, `F2 (re-opened)`).
QOPENER = re.compile(r"^\s*(\S.*?)\s+·\s")
CLASSES = ("premise", "lever", "generalization", "trigger", "topic-scope")
ROW_LABEL = re.compile(r"^\s*(premise|lever|generalization|trigger|topic-scope)\b")
RESOLVED = re.compile(r"\b(settled|confirmed|corrected|refuted)\b", re.I)
# The self-report line in every spelling the corpus shows (`orphan-scan  …`, `- orphan-scan: …`,
# `**orphan-scan** …`): it starts its own segment, so it is never read as a wrapped row's tail.
SCAN_LINE = re.compile(r"^[\s>*_`-]*orphan-scan\b", re.I)
FENCE = re.compile(r"^\s*(```|~~~)")
# Every spelling of the self-report seen in the corpus: `orphan-scan  0`,
# `- orphan-scan: 0.`, `**orphan-scan** 0`, inline `orphan-scan 0 ·`.
SCAN_ZERO = re.compile(r"orphan-scan[*:`\s]*0(?!\d)")
ARROW_SEG = re.compile(r"→([^→;—]*)")

SKIP, NOSWEEP, UNPARSEABLE, OK, ORPHANS = "skip", "nosweep", "unparseable", "ok", "orphans"
# judge() verdicts beyond OK
DEFECTS, UNENROLLED = "defects", "unenrolled"

RECORDS = os.environ.get("DHX_MINI_ORPHAN_RECORDS") or os.path.expanduser("~/.cache/dhx/mini-orphan-guard")
LOG = os.environ.get("DHX_MINI_ORPHAN_LOG") or os.path.expanduser("~/.cache/dhx/mini-orphan-guard.jsonl")
PRUNE_DAYS = 14
SESSION_OK = re.compile(r"^[A-Za-z0-9._-]{1,128}$")


class Result:
    __slots__ = ("verdict", "fids", "routed", "orphans", "scan_says_zero", "detail")

    def __init__(self, verdict, fids=(), routed=(), orphans=(), scan_says_zero=False, detail=""):
        self.verdict = verdict
        self.fids = list(fids)
        self.routed = sorted(routed)
        self.orphans = list(orphans)
        self.scan_says_zero = scan_says_zero
        self.detail = detail

    def as_dict(self):
        return {k: getattr(self, k) for k in self.__slots__}


# ── sweep grammar ───────────────────────────────────────────────────────────

def widget_fids(tool_input):
    """F-ids of a widget's questions in question order (duplicates kept), or None
    when the input is not a widget shape at all."""
    if not isinstance(tool_input, dict):
        return None
    qs = tool_input.get("questions")
    if not isinstance(qs, list):
        return None
    out = []
    for q in qs:
        text = q.get("question") if isinstance(q, dict) else None
        if isinstance(text, str):
            m = QID.match(text)
            if m:
                out.append(int(m.group(1)))
    return out


def region_from(lines):
    """`lines` from a sweep's first row through the line before the first blank or fence line."""
    out = [lines[0]]
    for line in lines[1:]:
        if line.strip() == "" or FENCE.match(line):
            break
        out.append(line)
    return out


def sweep_region(text):
    """The region of the LAST sweep start in `text`. None when `text` holds no sweep."""
    starts = list(SWEEP_START.finditer(text))
    if not starts:
        return None
    return region_from(text[starts[-1].start():].split("\n"))


def sweep_rows(region):
    """Split region lines into rows keyed by leading label; continuation lines
    join the row above. Returns [(label, text)]."""
    rows = []
    for line in region:
        m = ROW_LABEL.match(line)
        if SCAN_LINE.match(line):
            rows.append(["orphan-scan", line])
        elif m or not rows:
            rows.append([m.group(1) if m else "", line])
        else:
            rows[-1][1] += "\n" + line
    return [(label, text) for label, text in rows]


def route_items(row_text):
    """The routed items of one class row: each comma-separated item after a `→`, stripped."""
    out = []
    for seg in ARROW_SEG.findall(row_text.replace("\n", " ")):
        out.extend(i.strip() for i in seg.split(",") if i.strip())
    return out


def item_routes(item, qid):
    """True when route item `item` names `qid` at its head (`F2` routes `F2 (the tail)`, not `F21`)."""
    if not item.startswith(qid):
        return False
    rest = item[len(qid):]
    return rest == "" or not (rest[0].isalnum() or rest[0] in "_-")


def routing_row(rows, qid):
    """The class of the first row routing `qid`, else None."""
    for label, text in rows:
        if label in CLASSES and any(item_routes(i, qid) for i in route_items(text)):
            return label
    return None


def routed_fids(rows):
    routed = set()
    for label, text in rows:
        if label in CLASSES:
            for item in route_items(text):
                m = QID.match(item)
                if m:
                    routed.add(int(m.group(1)))
    return routed


def check(texts, tool_input):
    """`texts`: the window's assistant text blocks, oldest first. Returns Result."""
    try:
        fids = widget_fids(tool_input)
        if fids is None:
            return Result(UNPARSEABLE, detail="tool_input has no questions list")
        if not fids:
            return Result(SKIP)
        block = next((t for t in reversed(texts) if isinstance(t, str) and SWEEP_START.search(t)), None)
        if block is None:
            return Result(NOSWEEP, fids)
        rows = sweep_rows(sweep_region(block))
        missing = [c for c in CLASSES if c not in {label for label, _ in rows}]
        if missing:
            return Result(UNPARSEABLE, fids, detail="sweep region has no %s row" % "/".join(missing))
        routed = routed_fids(rows)
        orphans = []
        for n in fids:
            if n not in routed and n not in orphans:
                orphans.append(n)
        scan_zero = bool(SCAN_ZERO.search(block[list(SWEEP_START.finditer(block))[-1].start():]))
        if orphans:
            return Result(ORPHANS, fids, routed, orphans, scan_zero)
        return Result(OK, fids, routed, (), scan_zero)
    except Exception as exc:  # the replay fails open on anything this module cannot read
        return Result(UNPARSEABLE, detail="%s: %s" % (type(exc).__name__, exc))


# ── registration ────────────────────────────────────────────────────────────

def norm(text):
    return " ".join(text.split())


def question_id(text):
    m = QOPENER.match(text)
    return m.group(1) if m else None


def validate(sweep, questions):
    """Returns (rows, entries, defects). entries: [{"id", "text", "routed_by"}]."""
    defects = []
    lines = sweep.split("\n")
    start = next((k for k, line in enumerate(lines) if REG_START.match(line)), None)
    rows = [] if start is None else sweep_rows(region_from(lines[start:]))
    if start is None:
        defects.append("no `premise` row: the sweep must open with its five class rows")
    else:
        for c in CLASSES:
            texts = [t for label, t in rows if label == c]
            if not texts:
                defects.append("no `%s` row before the sweep's first blank line" % c)
            elif len(texts) > 1:
                defects.append("`%s` appears %d times" % (c, len(texts)))
            elif not route_items(texts[0]) and not RESOLVED.search(texts[0]):
                defects.append("the `%s` row neither settles nor routes (`settled — <reason>` or `→ F<n>`)" % c)
    entries, seen = [], set()
    if not questions:
        defects.append("no questions given")
    for k, text in enumerate(questions, 1):
        qid = question_id(text)
        if qid is None:
            defects.append("question %d has no `<id> · ` opener: %r" % (k, text[:60]))
            continue
        if qid in seen:
            defects.append("id %s opens two questions" % qid)
            continue
        seen.add(qid)
        by = routing_row(rows, qid)
        if by is None:
            mentioned = [label for label, t in rows if label in CLASSES and qid in t]
            defects.append("%s is asked but no sweep row routes it (`→ %s` or `residual → %s`)%s"
                           % (qid, qid, qid, "; the %s row mentions it without routing it" % mentioned[0]
                              if mentioned else ""))
        entries.append({"id": qid, "text": norm(text), "routed_by": by})
    return rows, entries, defects


def brief_key(entries):
    return hashlib.sha256(json.dumps(sorted(e["text"] for e in entries), ensure_ascii=False)
                          .encode()).hexdigest()[:16]


def session_dir(session):
    return os.path.join(RECORDS, session) if session and SESSION_OK.match(session) else None


def load_records(session):
    """The session's records, oldest first. [] when none or unreadable."""
    d = session_dir(session)
    out = []
    if not d:
        return out
    try:
        names = os.listdir(d)
    except OSError:
        return out
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(d, name), encoding="utf-8") as f:
                rec = json.load(f)
        except (OSError, ValueError):
            continue
        if isinstance(rec, dict) and isinstance(rec.get("questions"), list):
            out.append(rec)
    out.sort(key=lambda r: (r.get("registered_ns") or 0))
    return out


def log(rec):
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except OSError:
        pass


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def prune(keep):
    cutoff = time.time() - PRUNE_DAYS * 86400
    try:
        names = os.listdir(RECORDS)
    except OSError:
        return
    for name in names:
        p = os.path.join(RECORDS, name)
        if name == keep or not os.path.isdir(p):
            continue
        try:
            if os.path.getmtime(p) < cutoff:
                for f in os.listdir(p):
                    os.unlink(os.path.join(p, f))
                os.rmdir(p)
        except OSError:
            continue


def register(raw, session):
    """CLI body. Returns (exit code, output text)."""
    if not session or not SESSION_OK.match(session):
        return 2, ("orphan-guard: NOT registered: no usable session id (CLAUDE_CODE_SESSION_ID is unset; "
                   "pass --session <id>).")
    try:
        data = json.loads(raw)
    except ValueError as exc:
        return 2, "orphan-guard: NOT registered: stdin is not JSON (%s)." % exc
    sweep = data.get("sweep") if isinstance(data, dict) else None
    qs = data.get("questions") if isinstance(data, dict) else None
    if not isinstance(sweep, str) or not isinstance(qs, list):
        return 2, 'orphan-guard: NOT registered: expected {"sweep": "<text>", "questions": [...]}.'
    texts = [q.get("question") if isinstance(q, dict) else q for q in qs]
    if not all(isinstance(t, str) for t in texts):
        return 2, "orphan-guard: NOT registered: every question must be a string (or an object with .question)."
    rows, entries, defects = validate(sweep, texts)
    ids = [e["id"] for e in entries]
    if defects:
        log({"ts": now_iso(), "session_id": session, "action": "reject", "ids": ids, "defects": defects,
             "cwd": os.getcwd()})
        return 1, "\n".join(["orphan-guard: REJECTED, nothing registered:"] + ["- " + d for d in defects] + [
            "Fix the sweep or the questions, register again, and call AskUserQuestion only after it "
            "prints `registered`."])
    key = brief_key(entries)
    d = os.path.join(RECORDS, session)
    rec = {"v": 1, "session_id": session, "brief": key, "registered_at": now_iso(),
           "registered_ns": time.time_ns(), "cwd": os.getcwd(), "questions": entries,
           "rows": [[label, text] for label, text in rows if label in CLASSES]}
    try:
        os.makedirs(d, mode=0o700, exist_ok=True)
        for old in load_records(session):
            if old.get("brief") != key and set(ids) & {q.get("id") for q in old["questions"]}:
                try:
                    os.unlink(os.path.join(d, "%s.json" % old.get("brief")))
                except OSError:
                    pass
        tmp = os.path.join(d, ".%s.%d.tmp" % (key, os.getpid()))
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(rec, f, ensure_ascii=False)
        os.replace(tmp, os.path.join(d, "%s.json" % key))
    except OSError as exc:
        return 2, "orphan-guard: NOT registered: cannot write the record (%s)." % exc
    prune(session)
    log({"ts": now_iso(), "session_id": session, "action": "register", "brief": key, "ids": ids,
         "cwd": os.getcwd()})
    return 0, "orphan-guard: registered %s · %d question%s (%s), each routed by its sweep row." % (
        key, len(ids), "" if len(ids) == 1 else "s", ", ".join(ids))


# ── the guard's judgment ────────────────────────────────────────────────────

def judge(tool_input, records):
    """Match a widget against the session's records. Returns
    (verdict, brief, enrolled ids, defects): OK / DEFECTS / UNENROLLED.

    A question is ENROLLED when its text (whitespace-normalised) is one a record
    registered, or its id is one the newest record holding that id registered
    (then its text differs: a defect). A widget with any enrolled question is a
    registered widget, so a co-asked question no record holds is a defect too."""
    qs = [q.get("question") for q in (tool_input.get("questions") or []) if isinstance(q, dict)]
    qs = [q for q in qs if isinstance(q, str)]
    by_text, by_id = {}, {}
    for rec in records:  # oldest first, so the newest wins
        for q in rec["questions"]:
            if isinstance(q, dict):
                by_text[q.get("text")] = rec
                by_id[q.get("id")] = (rec, q)
    enrolled, defects, briefs, loose = [], [], [], []
    for text in qs:
        qid = question_id(text)
        if norm(text) in by_text:
            enrolled.append(qid or text[:20])
            briefs.append(by_text[norm(text)].get("brief"))
        elif qid is not None and qid in by_id:
            rec, q = by_id[qid]
            enrolled.append(qid)
            briefs.append(rec.get("brief"))
            defects.append("%s differs from the text registered for it" % qid)
        else:
            loose.append(qid or repr(text[:40]))
    if not enrolled:
        return UNENROLLED, None, [], []
    for name in loose:
        defects.append("%s is not in the registered brief, so no sweep row routes it" % name)
    return (DEFECTS if defects else OK), briefs[-1], enrolled, defects


# ── transcript entries (scripts/orphan-scan-replay.py) ──────────────────────

def is_human(entry):
    """A user entry the operator typed (string content, or text blocks with no
    tool_result) and not CC's own meta injection. Starts a new window."""
    if entry.get("type") != "user" or entry.get("isMeta") or entry.get("isSidechain"):
        return False
    c = (entry.get("message") or {}).get("content")
    if isinstance(c, str):
        return True
    if isinstance(c, list):
        kinds = {b.get("type") for b in c if isinstance(b, dict)}
        return "text" in kinds and "tool_result" not in kinds
    return False


def assistant_blocks(entry):
    """Content blocks of a main-thread assistant entry, else []."""
    if entry.get("type") != "assistant" or entry.get("isSidechain"):
        return []
    c = (entry.get("message") or {}).get("content")
    return [b for b in c if isinstance(b, dict)] if isinstance(c, list) else []


def main(argv):
    if len(argv) >= 1 and argv[0] == "--register":
        session = os.environ.get("CLAUDE_CODE_SESSION_ID") or ""
        if len(argv) == 3 and argv[1] == "--session":
            session = argv[2]
        elif len(argv) != 1:
            print("usage: dhx_orphan_scan.py --register [--session <id>] < {\"sweep\": …, \"questions\": […]}")
            return 2
        rc, out = register(sys.stdin.read(), session)
        print(out)
        return rc
    print("usage: dhx_orphan_scan.py --register [--session <id>] < {\"sweep\": …, \"questions\": […]}")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
