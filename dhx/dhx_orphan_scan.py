"""dhx_orphan_scan — finds mini-widget fork ids that the brief's sweep never routed.
Patterns: HP-009, HP-061, HP-090

Shared by dhx-mini-orphan-guard.py (PreToolUse:AskUserQuestion) and
scripts/orphan-scan-replay.py (the corpus replay). Not a hook itself: import it
from the caller's real directory (hooks are symlinked into ~/.claude/hooks, so
resolve os.path.realpath(__file__) first).

The contract it checks is `/dhx:discuss mini`'s, in
~/repos/skills/dhx/discuss/references/discuss-mini.md: every fork row on the
DECIDE widget traces to a row of the brief's assumption sweep. The sweep is a
block of rows `premise`, `lever`, `generalization`, `trigger`, `topic-scope`;
each settles its class or routes a residue to fork ids (`→ F2`,
`residual → F2, F5`). A widget question opening `F<n>` whose id no row names is
an ORPHAN.

What it reads:
  - the widget: questions whose text opens `F<n>`. A widget with none (CONFIRM
    briefs, every non-mini widget) is not checked.
  - the window: assistant text blocks from the last human message up to the
    widget, across assistant messages and tool results (14 of 55 measured
    widgets had their sweep in an earlier message than the widget). Tool-result
    text is NOT a sweep source: a turn that reads discuss-mini.md would
    otherwise take the reference's own example sweep for the brief's.
  - the sweep: the LATEST text block holding a line that matches SWEEP_START,
    read as a region from that line to the first blank line or code-fence line.
    Rows wrap, so the region is split into rows by their leading label and a
    continuation line belongs to the row above it; a row names `F<n>` anywhere
    in it. The `orphan-scan` line is a self-report, not a row, so it never
    routes a fork.

Verdicts (`check()`): `skip` (no F-questions), `nosweep`, `unparseable`, `ok`,
`orphans`. Callers fail open on everything but `orphans`; whether `nosweep` on
a mini-shaped widget is refused is the hook's decision, not this module's.
"""
import json
import os
import re

SWEEP_START = re.compile(r"^[ \t]*premise\s+(settled|confirmed|corrected|refuted|REFUTED|→)", re.M)
QID = re.compile(r"^\s*F(\d+)\b")
FREF = re.compile(r"\bF(\d+)\b")
ROW_LABEL = re.compile(r"^\s*(premise|lever|generalization|trigger|topic-scope)\b")
# The self-report line in every spelling the corpus shows (`orphan-scan  …`, `- orphan-scan: …`,
# `**orphan-scan** …`): it starts its own segment, so it is never read as a wrapped row's tail.
SCAN_LINE = re.compile(r"^[\s>*_`-]*orphan-scan\b", re.I)
FENCE = re.compile(r"^\s*(```|~~~)")
# Every spelling of the self-report seen in the corpus: `orphan-scan  0`,
# `- orphan-scan: 0.`, `**orphan-scan** 0`, inline `orphan-scan 0 ·`.
SCAN_ZERO = re.compile(r"orphan-scan[*:`\s]*0(?!\d)")

SKIP, NOSWEEP, UNPARSEABLE, OK, ORPHANS = "skip", "nosweep", "unparseable", "ok", "orphans"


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


def sweep_region(text):
    """The region of the LAST sweep start in `text`: that line through the line
    before the first blank or fence line. None when `text` holds no sweep."""
    starts = list(SWEEP_START.finditer(text))
    if not starts:
        return None
    lines = text[starts[-1].start():].split("\n")
    out = [lines[0]]
    for line in lines[1:]:
        if line.strip() == "" or FENCE.match(line):
            break
        out.append(line)
    return out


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
        labels = {label for label, _ in rows}
        if "topic-scope" not in labels:
            return Result(UNPARSEABLE, fids, detail="sweep region has no topic-scope row")
        routed = set()
        for label, text in rows:
            if label != "orphan-scan":
                routed.update(int(n) for n in FREF.findall(text))
        orphans = []
        for n in fids:
            if n not in routed and n not in orphans:
                orphans.append(n)
        scan_zero = bool(SCAN_ZERO.search(block[list(SWEEP_START.finditer(block))[-1].start():]))
        if orphans:
            return Result(ORPHANS, fids, routed, orphans, scan_zero)
        return Result(OK, fids, routed, (), scan_zero)
    except Exception as exc:  # the hook fails open on anything this module cannot read
        return Result(UNPARSEABLE, detail="%s: %s" % (type(exc).__name__, exc))


# ── transcript entries ──────────────────────────────────────────────────────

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


def _reverse_lines(path, chunk=1 << 16):
    """Yield the file's lines last-first without loading the file."""
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        pos = f.tell()
        tail = b""
        while pos > 0:
            step = min(chunk, pos)
            pos -= step
            f.seek(pos)
            buf = f.read(step) + tail
            parts = buf.split(b"\n")
            tail = parts[0]
            for line in reversed(parts[1:]):
                if line:
                    yield line
        if tail:
            yield tail


def wait_for_entry(path, needle, timeout=2.0, tail=1 << 20, step=0.02):
    """Block until `needle` (the widget's tool_use_id) is in the transcript's last
    `tail` bytes, or `timeout` passes. Returns True when seen.

    HP-090: when a PreToolUse hook is entered, the transcript on disk may not yet
    hold the assistant message being executed — neither its text blocks nor the
    tool_use (measured CC 2.1.296: absent at entry, present ~30 ms later). The
    writer keeps flushing while the hook runs, and entries land in order, so
    once the tool_use is on disk the text before it is too."""
    import time
    needle = needle.encode() if isinstance(needle, str) else needle
    end = time.monotonic() + timeout
    while True:
        try:
            with open(path, "rb") as f:
                f.seek(0, os.SEEK_END)
                size = f.tell()
                f.seek(max(0, size - tail))
                if needle in f.read():
                    return True
        except OSError:
            pass
        if time.monotonic() >= end:
            return False
        time.sleep(step)


def window_texts(path, max_bytes=64 << 20):
    """Assistant text blocks from the transcript's last human message to its end,
    oldest first. Reads backwards and stops at the human message, so a
    several-MB transcript costs only its last turn. Returns (texts, turn): turn
    is the human message's uuid ("" if it has none), or None when no human
    message was found within max_bytes."""
    texts = []
    read = 0
    for raw in _reverse_lines(path):
        read += len(raw)
        if read > max_bytes:
            break
        try:
            entry = json.loads(raw)
        except ValueError:
            continue  # a torn last line mid-flush, or a non-JSON line
        if not isinstance(entry, dict):
            continue
        if is_human(entry):
            texts.reverse()
            return texts, entry.get("uuid") or ""
        for b in reversed(assistant_blocks(entry)):
            if b.get("type") == "text" and isinstance(b.get("text"), str):
                texts.append(b["text"])
    texts.reverse()
    return texts, None
