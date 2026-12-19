#!/usr/bin/env bash
# scripts/hooks/pre-commit.d/14-worth-verdict-rows.sh
#
# Pre-commit check — an ADDED backlog brief, pending todo or skills actionable must carry an
# evidenced worth verdict row, and an added worth-bar decline line must carry its row on one line
# (2026-11-23).
# Canonical: ~/repos/<skills-monorepo>/scripts/hooks/pre-commit.d/14-worth-verdict-rows.sh
# Contract:  ~/repos/<skills-monorepo>/dhx-shared/references/worth-bar.md (§ The row, § Recording a decline)
# Ruling:    ~/repos/<skills-monorepo>/docs/decisions/2026-11-23-worth-bar-required-verdict-rows.md
# Spec:      ~/repos/<skills-monorepo>/docs/research/2026-11-23-worth-bar-required-verdict-rows-spec.md § Enforcement
#
# Items: staged (added, copied or modified) .planning/backlog/*.md (top level, not BACKLOG.md),
# .planning/todos/pending/*.md and reports/skills/<skill>/actionable/*.md. An item is ADDED when its
# basename is absent from its class root — .planning/backlog/, .planning/todos/ or
# reports/skills/<skill>/, each searched recursively — in EVERY parent: HEAD and, during a merge,
# each MERGE_HEAD sha, or at a one-step merge's pre-merge-commit (no MERGE_HEAD yet) the heads
# git exports as GITHEAD_<oid> (gated on HOOK_EVENT, never under --ordinary-commit; see Mode and
# the parents block). Moves, closes, reopens
# and edits of filed items are therefore never judged, and a merge that brings in items the other
# parent already filed judges none of them.
#
# What it checks, on each added item:
#   - every `## Worth` section outside code fences (each is rows), and at least one: each holds one
#     or more `worth` fenced blocks before the next `## ` heading;
#   - each block's first line is the header `W<n> <finding id> as of <repo>@<short-sha|no-commit>`,
#     then `key: value` lines (an indented line continues the previous key);
#   - grounds, evidence, checked, path and origin are present; verdict too unless `intake` is a
#     carrier disposition (duplicate-of, already-resolved, false-positive), which carries none;
#   - verdict, grounds, intake and origin are inside their enumerations; never `verdict: marginal`
#     with the ground marginal-installs-cost; an unsure path names its reason token (as a word);
#   - the evidence floor: one `read`/`measured` line carrying an assertion (`→` or `->` outside its
#     code spans) that does not name the item's own slug as a whole token (a sibling such as
#     `<slug>-2.md` is not self-evidence); a `measured` line whose result is a zero
#     (0, 00, 0.0, none, also as `0` or (0)) carries `control: <something>` outside its code spans; an
#     absence ground (not-reachable, population-empty, need-unobserved) has such a control somewhere
#     in its evidence;
#   - the action agrees with the row: an item filed on a not-worth / marginal-installs-cost row
#     carries an `override:`;
#   - operator credit — `origin: operator-originated ("<words>" <8-hex> L<n>, typed)`,
#     `… insisted after the case against (…)`, or `override: "<words>" (<8-hex> L<n>, typed)` —
#     quotes at least 12 non-space characters, cites the source outside the quote, and ends with the
#     weight `typed` and no other weight word; where the transcript store exists, a session file
#     matching the 8-hex prefix holds, at line n, a human-typed user message or the operator-typed
#     part of an AskUserQuestion answer ("Other" text, or notes — never a picked option label, a
#     preview or the question) containing the quoted words.
# And on every staged .planning/**/*.md: each ADDED line holding `[declined: worth bar` (outside
# inline code spans) or opening `Declined (worth bar):`, outside fences, names a ground, a decisive
# `read … →` / `measured … →` assertion (a zero result with its control) and `reopen when`; a line
# naming an absence ground (not-reachable, population-empty, need-unobserved) carries `control:`. A line is
# added when, leading whitespace aside, it is absent in every parent from that path, from the path a
# rename detected it moved from, and from every same-basename file under the same class root — so
# moving, reopening, archiving or re-indenting a file holding a legacy decline line is not judged.
#
# What it does NOT check, and cannot: that a cited command was ever run or a read showed what the row
# says (truth — the scheduled re-sample and the next door's re-check own that); triage coverage;
# declines whose only home is the row log; whether quoted words address this item or postdate its
# row; and, where no transcript store exists, the transcript check itself (skipped). Known limits:
# a decline line written entirely inside backticks reads as prose quoting the marker, and is not
# judged; an actionable moved into ANOTHER skill's reports/skills/<skill>/ is judged as new there.
#
# This leaf is REPO-NEUTRAL and is installed byte-identical across the fleet by
# ~/repos/<skills-monorepo>/scripts/recurrence-gate-install.sh. Do not add repo-local claims here; fix the
# canonical and re-run the installer. The transcript root is
# ${DHX_WORTH_TRANSCRIPT_ROOT:-$HOME/.ccs/shared/context-groups/default/projects}.
#
# Fail-mode:
#   - python3 absent -> warn + exit 0 (fail-OPEN; never brick the repo).
#   - a staged blob that cannot be read, or a violation -> exit 1 (fail-CLOSED).
# Escape hatch: `git commit --no-verify`.
#
# Mode: run with no argument by the pre-commit.d dispatcher, which assigns HOOK_EVENT from the hook
# name git invoked. A pre-commit-framework entry runs this leaf DIRECTLY, so HOOK_EVENT and
# GITHEAD_<oid> can only be inherited there, and an inherited pair on a plain commit widened the
# parents and passed an item only another branch filed (reproduced on Statforge's wiring,
# 2026-11-25). The framework entry therefore passes the static argument --ordinary-commit: the leaf
# ignores HOOK_EVENT and the GITHEAD_<oid> fallback, and still reads a real MERGE_HEAD (a merge
# concluded with `git commit`). It is the same argument in 13-backlog-recurrence-link.sh; the
# installer writes it. Any other argument exits 2 — a mistyped mode must not fall back silently.
# Limit: a framework repo that also installs the pre-merge-commit hook type runs this entry there
# too, still as an ordinary commit — a one-step merge of a filed item is refused (loud).

set -uo pipefail

ordinary_commit=""
for arg in "$@"; do
  case "$arg" in
    --ordinary-commit) ordinary_commit=1 ;;
    *) echo "14-worth-verdict-rows.sh: unknown argument '$arg' (known: --ordinary-commit)" >&2; exit 2 ;;
  esac
done

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
cd "$REPO_ROOT" || exit 0

mapfile -d '' -t staged < <(git diff -z --cached --name-only --diff-filter=ACM --no-renames -- .planning/ reports/skills/)
[ "${#staged[@]}" -eq 0 ] && exit 0

if ! command -v python3 >/dev/null 2>&1; then
  echo "pre-commit: python3 not found — skipping worth verdict-row check." >&2
  exit 0
fi

parents=()
git rev-parse -q --verify HEAD >/dev/null 2>&1 && parents+=("$(git rev-parse HEAD)")
MH="$(git rev-parse --git-path MERGE_HEAD 2>/dev/null)"
if [ -n "$MH" ] && [ -f "$MH" ]; then
  while read -r sha _; do [ -n "$sha" ] && parents+=("$sha"); done < "$MH"
fi

# A one-step `git merge` (and the merge a `git pull` runs) calls pre-merge-commit BEFORE git writes
# MERGE_HEAD (cross-repo gotchas § 101). There git exports GITHEAD_<oid> for each merged head and
# overwrites an inherited variable of that name; 20-backlog-freshness.sh reads the same signal. Any
# env var reaches every hook, so these are read ONLY when the dispatcher was invoked as
# pre-merge-commit: HOOK_EVENT is assigned from its $0, never inherited, and a dispatcher run by its
# own path reads pre-commit and fails closed. A framework entry has no dispatcher to assign it, so it
# runs with --ordinary-commit and this block never fires (see Mode). Not GIT_REFLOG_ACTION: git keeps
# an inherited value there, so a caller's stale "merge <x>" hides the real head, and a pull names no
# revision in it (measured, git 2.55). A name that does not resolve to a commit adds nothing; a
# MERGE_HEAD file, when present, wins. Residual: a GITHEAD_<oid> exported into a real merge widens
# that merge locally.
# (.planning/backlog/2026-11-24-recurrence-and-worth-leaves-refuse-a-one-step-merge-at-pre-merge-commit.md)
pmc_event="${HOOK_EVENT:-}"
[ -z "$ordinary_commit" ] || pmc_event=ordinary-commit
if [ "$pmc_event" = pre-merge-commit ] && ! { [ -n "$MH" ] && [ -f "$MH" ]; }; then
  for pmc_var in $(compgen -v GITHEAD_); do
    [[ $pmc_var =~ ^GITHEAD_([0-9a-f]{40}|[0-9a-f]{64})$ ]] || continue
    pmc_sha="$(git rev-parse --verify --quiet "${BASH_REMATCH[1]}^{commit}" 2>/dev/null)" && parents+=("$pmc_sha")
  done
fi

python3 - "${parents[@]}" <<'PY'
import glob, json, os, re, subprocess, sys

PARENTS = sys.argv[1:]
STAGED = [p for p in subprocess.run(
    ["git", "diff", "-z", "--cached", "--name-only", "--diff-filter=ACM", "--no-renames", "--", ".planning/", "reports/skills/"],
    capture_output=True, check=True).stdout.decode("utf-8", "surrogateescape").split("\0") if p]

GROUNDS = {"observed", "reachable-unobserved", "not-reachable", "already-caught", "loud-harmless",
           "marginal-installs-cost", "need-observed", "need-unobserved", "need-confirmed",
           "population-empty", "not-measured"}
ABSENCE = {"not-reachable", "population-empty", "need-unobserved"}
VERDICTS = {"worth", "marginal", "not-worth", "unsure"}
UNSURE_WHY = ("awaits-dependency", "needs-live-run", "no-access", "plan-firmness", "over-budget")
OTHER_WEIGHTS = re.compile(r"\b(?:picked|model|batch|unverified)\b")
REQUIRED = ("grounds", "evidence", "checked", "path", "origin")
HEADER = re.compile(r"^W\d+\s+\S+\s+as of\s+[^@\s]+@(?:[0-9a-f]{7,40}|no-commit)\s*$")
INTAKE = re.compile(r"^(?:finding|false-positive|duplicate-of\s+\S.*|already-resolved\s+\S.*)$")
ORIGIN_FILER = ("filer, under the worth bar", "unrecorded (pre-2026-11-17)")
ORIGIN_CREDIT = ("operator-originated (", "operator insisted after the case against (")
QUOTED = r"(?:\"(?P<q1>[^\"]*)\"|“(?P<q2>[^”]*)”)"
ORIGIN_SHAPE = re.compile(r"^(?:operator-originated|operator insisted after the case against) \(\s*" + QUOTED + r"(?P<rest>[^()\"“”]*)\)$")
OVERRIDE_SHAPE = re.compile(r"^" + QUOTED + r"\s*\((?P<rest>[^()\"“”]*)\)$")
SOURCE = re.compile(r"^([0-9a-f]{8})\s+L([1-9]\d*)$")
QUOTE_MIN = 12   # non-space characters, the same floor as goodnight's quoted-words rule
FENCE_OPEN = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
H2 = re.compile(r"^##\s")
WORTH_H = re.compile(r"^##\s+Worth\s*$")
ARROW = re.compile(r"→|->")
ZERO = re.compile(r"^(?:0+(?:\.0+)?|none)\b(?![.,]?\d)", re.I)
CONTROL = re.compile(r"control:\s*(?!none\b)[^\s)]")
DECISIVE = re.compile(r"\b(?:read|measured)\s+\S.*?(?:→|->)")
INLINE_CODE = re.compile(r"`[^`]*`")
DECLINE_LIST = re.compile(r"^\s*(?:(?:[-*+]|\d+[.)])\s+)*Declined \(worth bar\):")
ANSWER_PREFIX = ("User has answered your questions:", "Your questions have been answered:", "The user answered:")
NOT_HUMAN_TEXT = ("<task-notification>", "<local-command-stdout>", "<local-command-caveat>", "<system-reminder>",
                  "<bash-stdout>", "<bash-stderr>", "<bash-input>", "[Request interrupted")
STORE = os.environ.get("DHX_WORTH_TRANSCRIPT_ROOT") or os.path.join(
    os.path.expanduser("~"), ".ccs/shared/context-groups/default/projects")


class Blobs:
    """One `git cat-file --batch` for every blob read: `:path` is the staged blob."""
    def __init__(self):
        self.p = subprocess.Popen(["git", "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def get(self, spec):
        self.p.stdin.write(spec.encode("utf-8", "surrogateescape") + b"\n"); self.p.stdin.flush()
        head = self.p.stdout.readline().decode()
        if head.endswith(" missing\n") or not head.strip():
            return None
        size = int(head.split()[2]); data = self.p.stdout.read(size); self.p.stdout.read(1)
        return data.decode("utf-8", "replace")


blobs = Blobs()


def staged_text(p):
    t = blobs.get(":" + p)
    if t is None:
        sys.stderr.write(f"pre-commit: cannot read staged blob for {p} — blocking.\n"); sys.exit(1)
    return t


def fenced_lines(text):
    """Yield (line, fence_event, info) per line: fence_event is None outside a fence, "open" on an
    opener, "close" on a closer, "in" inside. CommonMark-shaped: an opener of 3+ backticks or tildes
    (indent ≤ 3; a backtick opener's info string holds no backtick) closes only on the same
    character, at least as long, with nothing after it."""
    fence = None
    for line in text.split("\n"):
        line = line.rstrip("\r")
        m = FENCE_OPEN.match(line)
        if fence is None:
            if m and not (m.group(1)[0] == "`" and "`" in m.group(2)):
                fence = m.group(1)
                yield line, "open", (m.group(2).strip().split() or [""])[0]
            else:
                yield line, None, ""
        elif m and m.group(1)[0] == fence[0] and len(m.group(1)) >= len(fence) and not m.group(2).strip():
            fence = None
            yield line, "close", ""
        else:
            yield line, "in", ""


def worth_blocks(text):
    """Bodies of the `worth` blocks in every `## Worth` section; None when there is no such heading."""
    cur, blocks, inside, found = None, [], False, False
    for line, ev, info in fenced_lines(text):
        if ev is None:
            if H2.match(line):
                inside = bool(WORTH_H.match(line)); found = found or inside
        elif ev == "open":
            cur = [] if (inside and info == "worth") else None
        elif ev == "close":
            if cur is not None: blocks.append(cur)
            cur = None
        elif cur is not None:
            cur.append(line)
    return blocks if found else None


def parse_block(lines):
    while lines and not lines[0].strip(): lines = lines[1:]
    header = lines[0] if lines else ""
    keys, last = {}, None
    for l in lines[1:]:
        if not l.strip(): continue
        if l[:1] in (" ", "\t"):
            if last is not None: keys[last].append(l.strip())
            continue
        m = re.match(r"^([A-Za-z_-]+):\s*(.*)$", l)
        if m:
            last = m.group(1).lower(); keys.setdefault(last, []).append(m.group(2).strip())
        else:
            last = None
    return header, keys


def norm(s):
    return " ".join(s.split())


def mask_code(s):
    """The line with every inline code span blanked to the same length, so positions still align."""
    return INLINE_CODE.sub(lambda m: " " * len(m.group(0)), s)


def zero_result(l):
    """True when the result after the line's first arrow (outside code spans) is a zero."""
    a = ARROW.search(mask_code(l))
    if not a: return False
    res = l[a.end():].strip()
    res = res[1:] if res[:1] in ("`", "(") else res
    return bool(ZERO.match(res))


def has_control(l):
    return bool(CONTROL.search(mask_code(l)))


def word_in(token, s):
    return re.search(r"(?<![\w-])" + re.escape(token) + r"(?![\w-])", s) is not None


# ── the transcript store ────────────────────────────────────────────────────
def store_lookup(sess, n):
    """Every operator-typed text at line n of any session file matching the prefix (any match
    counts), or a reason string when there is none."""
    files = sorted(glob.glob(os.path.join(glob.escape(STORE), "*", sess + "*.jsonl")))
    if not files:
        return "cited session not in the transcript store"
    texts, reason = [], f"L{n} of session {sess} is not a human-typed message or AskUserQuestion answer"
    for f in files:
        asks, rec = {}, None
        try:
            with open(f, encoding="utf-8", errors="replace") as fh:
                for i, line in enumerate(fh, 1):
                    if i < n:
                        if '"AskUserQuestion"' in line: note_asks(line, asks)
                        continue
                    rec = line; break
        except OSError:
            continue
        if rec is None:
            reason = f"session {sess} has no line {n}"; continue
        try:
            d = json.loads(rec)
        except ValueError:
            continue
        human = human_texts(d, asks)
        if human is not None: texts += human
    return texts if texts else reason


def note_asks(line, asks):
    """Record each AskUserQuestion tool_use on the line: id -> the option labels it offered."""
    try:
        for b in (json.loads(line).get("message") or {}).get("content") or []:
            if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") == "AskUserQuestion":
                labels = set()
                for q in ((b.get("input") or {}).get("questions") or []):
                    for o in (q.get("options") or []) if isinstance(q, dict) else []:
                        if isinstance(o, dict) and isinstance(o.get("label"), str): labels.add(o["label"])
                asks[b.get("id")] = labels
    except (ValueError, AttributeError, TypeError):
        pass


def typed_part(answer, labels):
    """The operator-typed remainder of an answer: picked labels (multi-select joins them with ', ')
    are the model's words and are dropped."""
    keep = [x for x in answer.split(", ") if x not in labels]
    return ", ".join(keep)


def human_texts(d, asks):
    """The operator-typed text of a transcript record, as a list; None when it is not human-origin."""
    if not isinstance(d, dict) or d.get("type") != "user": return None
    if d.get("isMeta") or d.get("isCompactSummary") or d.get("isSidechain") or d.get("toolDenialKind"): return None
    o = d.get("origin")
    if o is not None and not (isinstance(o, dict) and o.get("kind") == "human"): return None
    c = (d.get("message") or {}).get("content")
    if isinstance(c, str) or (isinstance(c, list) and not any(isinstance(b, dict) and b.get("type") == "tool_result" for b in c)):
        if d.get("promptSource") not in (None, "typed"): return None
        text = c if isinstance(c, str) else "\n".join(b.get("text", "") for b in c if isinstance(b, dict) and b.get("type") == "text")
        if text.lstrip().startswith(NOT_HUMAN_TEXT): return None
        return [text]
    if not isinstance(c, list): return None
    res = [b for b in c if isinstance(b, dict) and b.get("type") == "tool_result"]
    if len(res) != 1 or res[0].get("tool_use_id") not in asks: return None
    labels = asks[res[0].get("tool_use_id")]
    body = res[0].get("content")
    if isinstance(body, list):
        body = "\n".join(b.get("text", "") for b in body if isinstance(b, dict))
    if not isinstance(body, str) or not body.startswith(ANSWER_PREFIX): return None
    tur = d.get("toolUseResult")
    if isinstance(tur, dict) and isinstance(tur.get("answers"), dict):
        out = [typed_part(v, labels) for v in tur["answers"].values() if isinstance(v, str)]
        for a in (tur.get("annotations") or {}).values() if isinstance(tur.get("annotations"), dict) else []:
            if isinstance(a, dict) and isinstance(a.get("notes"), str): out.append(a["notes"])
        return [x for x in out if x.strip()]
    return [x for x in (typed_part(v, labels) for v in re.findall(r"=\"([^\"]*)\"", body)) if x.strip()]


_lookups = {}


def credit_problem(value, what):
    """None when the operator credit is well-formed and (store present) resolves; else the reason."""
    m = (ORIGIN_SHAPE if what == "origin" else OVERRIDE_SHAPE).match(value)
    if not m:
        form = ('operator-originated ("<words>" <8-char session> L<line>, typed)' if what == "origin"
                else '"<words>" (<8-char session> L<line>, typed)')
        return f"{what} is operator credit but is not of the form {form}"
    words = norm(m.group("q1") if m.group("q1") is not None else m.group("q2"))
    fields = [x.strip() for x in m.group("rest").split(",")]
    probs = []
    if len(words.replace(" ", "")) < QUOTE_MIN:
        probs.append(f"its quote has fewer than {QUOTE_MIN} non-space characters")
    if fields[-1] != "typed":
        probs.append(f"its weight is '{fields[-1]}', not typed — any other weight is not operator credit")
    if any(OTHER_WEIGHTS.search(x) for x in fields[:-1]):
        probs.append("it names a weight other than typed")
    src = next((SOURCE.match(x) for x in fields[:-1] if SOURCE.match(x)), None)
    if not src:
        probs.append("it cites no source '<8-char session> L<line>' outside the quote")
    if probs:
        return f"{what}: " + "; ".join(probs)
    if not os.path.isdir(STORE):
        return None
    sess, n = src.group(1), int(src.group(2))
    if (sess, n) not in _lookups: _lookups[(sess, n)] = store_lookup(sess, n)
    got = _lookups[(sess, n)]
    if isinstance(got, str):
        return f"{what} cites {sess} L{n}: {got}"
    if not any(words in norm(t) for t in got):
        return f"{what} cites {sess} L{n}, but the operator-typed text there does not contain the quoted words \"{words}\""
    return None


violations = {}
def bad(p, msg): violations.setdefault(p, []).append(msg)


def check_row(p, stem, idx, lines):
    tag = f"worth row {idx}"
    header, k = parse_block(lines)
    if not HEADER.match(header.strip()):
        bad(p, f"{tag}: first line must be the header 'W<n> <finding id> as of <repo>@<short-sha>' (got '{header.strip()[:60]}')")
    val = {key: " ".join(v) for key, v in k.items()}
    for key in REQUIRED:
        if not val.get(key, "").strip(): bad(p, f"{tag}: '{key}:' is missing or empty")
    intake = val.get("intake", "finding").strip() or "finding"
    if not INTAKE.match(intake):
        bad(p, f"{tag}: intake '{intake}' is not finding | duplicate-of <id> | already-resolved <sha or id> | false-positive")
    is_finding = intake == "finding"
    verdict = val.get("verdict", "").strip()
    if is_finding:
        if not verdict: bad(p, f"{tag}: 'verdict:' is missing (intake finding)")
        elif verdict not in VERDICTS: bad(p, f"{tag}: verdict '{verdict}' is not worth | marginal | not-worth | unsure")
    elif "verdict" in val:
        bad(p, f"{tag}: intake '{intake}' is a carrier disposition and carries no verdict")
    grounds = [g.strip() for g in re.split(r"[·,]", val.get("grounds", "")) if g.strip()]
    for g in grounds:
        if g not in GROUNDS: bad(p, f"{tag}: ground '{g}' is not in the grounds enumeration")
    if "grounds" in val and not grounds: bad(p, f"{tag}: 'grounds:' names no ground")
    if verdict == "marginal" and "marginal-installs-cost" in grounds:
        bad(p, f"{tag}: verdict marginal is never paired with marginal-installs-cost — that ground is not-worth")
    if verdict == "unsure" and not any(word_in(w, val.get("path", "")) for w in UNSURE_WHY):
        bad(p, f"{tag}: an unsure path names its reason: one of {', '.join(UNSURE_WHY)}")
    origin = norm(val.get("origin", ""))
    if origin:
        if origin.startswith(ORIGIN_CREDIT):
            prob = credit_problem(origin, "origin")
            if prob: bad(p, f"{tag}: {prob}")
        elif origin not in ORIGIN_FILER:
            bad(p, f"{tag}: origin '{origin[:60]}' is not 'filer, under the worth bar' | 'operator-originated (\"<words>\" <source>, typed)' | "
                   "'operator insisted after the case against (\"<words>\" <source>, typed)' | 'unrecorded (pre-2026-11-17)'")
    if "override" in val:
        prob = credit_problem(norm(val["override"]), "override")
        if prob: bad(p, f"{tag}: {prob}")
    ev = [l.lstrip(" \t-").strip() for l in k.get("evidence", [])]
    kinds = [l for l in ev if l.startswith(("read ", "measured ")) and ARROW.search(mask_code(l))]
    if not [l for l in kinds if not word_in(stem, l)]:
        bad(p, f"{tag}: the evidence floor needs one 'read <path>::<symbol> → <what it showed>' or 'measured `<cmd>` → <result>' "
               "assertion that does not contain this item's own slug")
    for l in kinds:
        if l.startswith("measured ") and zero_result(l) and not has_control(l):
            bad(p, f"{tag}: a zero-result measured line names its control on the same line: '{l[:70]}'")
    if set(grounds) & ABSENCE and not any(has_control(l) for l in ev):
        bad(p, f"{tag}: an absence ground ({', '.join(sorted(set(grounds) & ABSENCE))}) needs a 'control:' in its evidence")
    return is_finding and (verdict == "not-worth" or "marginal-installs-cost" in grounds) and "override" not in val


# ── parents' trees ──────────────────────────────────────────────────────────
def class_root(q):
    if q.startswith(".planning/backlog/"): return ".planning/backlog/"
    if q.startswith(".planning/todos/"): return ".planning/todos/"
    parts = q.split("/")
    if len(parts) > 3 and parts[:2] == ["reports", "skills"]: return f"reports/skills/{parts[2]}/"
    return None


FILED = {}   # (class root, basename) -> [(parent sha, path)] in every parent tree
for sha in PARENTS:
    out = subprocess.run(["git", "ls-tree", "-r", "-z", "--name-only", sha, "--", ".planning/backlog/", ".planning/todos/", "reports/skills/"],
                         capture_output=True, check=True).stdout.decode("utf-8", "surrogateescape")
    for q in out.split("\0"):
        r = class_root(q) if q else None
        if r: FILED.setdefault((r, q.rsplit("/", 1)[-1]), []).append((sha, q))


def item_root(p):
    parts = p.split("/")
    if not p.endswith(".md"): return None
    if len(parts) == 3 and parts[:2] == [".planning", "backlog"] and parts[2] != "BACKLOG.md": return ".planning/backlog/"
    if len(parts) == 4 and parts[:3] == [".planning", "todos", "pending"]: return ".planning/todos/"
    if len(parts) == 5 and parts[:2] == ["reports", "skills"] and parts[3] == "actionable": return f"reports/skills/{parts[2]}/"
    return None


for p in STAGED:
    root = item_root(p)
    if root is None: continue
    base = p.rsplit("/", 1)[-1]
    if (root, base) in FILED: continue
    blocks = worth_blocks(staged_text(p))
    if blocks is None:
        bad(p, "no '## Worth' section (outside code fences) — every added item carries its worth row"); continue
    if not blocks:
        bad(p, "the '## Worth' section holds no `worth` fenced block"); continue
    contradicts = [check_row(p, base[:-3], i, b) for i, b in enumerate(blocks, 1)]
    if any(contradicts):
        bad(p, "filed on a not-worth / marginal-installs-cost row with no 'override:' — the action contradicts the row "
               "(record a decline instead, or quote the operator's override)")


# ── decline lines ───────────────────────────────────────────────────────────
_renames = {}
def renamed_from(sha, p):
    """Paths the staged p was detected as renamed or copied from, relative to parent sha."""
    if sha not in _renames:
        out = subprocess.run(["git", "diff", "--cached", "-z", "--name-status", "-M", "-C", sha, "--", ".planning/"],
                             capture_output=True, check=False).stdout.decode("utf-8", "surrogateescape").split("\0")
        m, i = {}, 0
        while i < len(out) and out[i]:
            st = out[i]
            if st[:1] in ("R", "C") and i + 2 < len(out):
                m.setdefault(out[i + 2], set()).add(out[i + 1]); i += 3
            else:
                i += 2
        _renames[sha] = m
    return _renames[sha].get(p, set())


def prior_lines(p):
    """Every line (leading whitespace aside) any parent holds for p: at p, at a path rename detection
    traced p to, and at every same-basename path under p's class root."""
    seen, lines = set(), set()
    root = class_root(p)
    for sha in PARENTS:
        paths = {p} | renamed_from(sha, p)
        if root:
            paths |= {q for s, q in FILED.get((root, p.rsplit("/", 1)[-1]), []) if s == sha}
        for q in paths:
            if (sha, q) in seen: continue
            seen.add((sha, q))
            lines |= {l.strip() for l in (blobs.get(f"{sha}:{q}") or "").split("\n")}
    return lines


for p in STAGED:
    if not (p.startswith(".planning/") and p.endswith(".md")): continue
    text = staged_text(p)
    if "[declined: worth bar" not in text and "Declined (worth bar):" not in text: continue
    # A marker inside an inline code span is the form quoted in prose (a plan naming the marker),
    # not a decline; the requirements are then read on the whole line.
    cands = [l for l, ev, _ in fenced_lines(text)
             if ev is None and ("[declined: worth bar" in INLINE_CODE.sub("", l) or DECLINE_LIST.match(l))]
    if not cands: continue
    prior = prior_lines(p)
    for l in cands:
        if l.strip() in prior: continue
        miss = []
        if not any(word_in(g, l) for g in GROUNDS): miss.append("a ground")
        m = DECISIVE.search(l)
        if not m: miss.append("a decisive 'read … →' or 'measured … →' assertion")
        elif l[m.start():].startswith("measured") and zero_result(l[m.start():]) and not has_control(l):
            miss.append("the control of its zero result")
        elif any(word_in(g, l) for g in ABSENCE) and not has_control(l):
            miss.append("the 'control:' its absence ground needs")
        if "reopen when" not in l: miss.append("'reopen when <x>'")
        if miss: bad(p, f"decline line lacks {', '.join(miss)}: '{l.strip()[:90]}'")

if violations:
    w = sys.stderr.write
    w("pre-commit: added item(s) or decline line(s) lack a well-formed worth row — blocking.\n")
    for p, msgs in violations.items():
        for m in msgs: w(f"  {p}: {m}\n")
    w("\n"
      "Every added brief, pending todo and skills actionable carries its worth verdict row, and every\n"
      "added decline line carries the whole row on one line. Fix the item and commit again:\n"
      "  read ~/repos/<skills-monorepo>/dhx-shared/references/worth-bar.md § The row (the `worth` fenced block under\n"
      "  '## Worth': header, verdict, grounds, evidence, checked, path, origin) and § Recording a decline\n"
      "  ([declined: worth bar — <ground> — <decisive assertion> — checked <population> — reopen when <x>]).\n"
      "  `git add` the item and commit again.\n"
      "\n"
      "Only items new to every parent are checked; moves and edits of filed items are not.\n"
      "Escape hatch: git commit --no-verify\n")
    sys.exit(1)
sys.exit(0)
PY
