"""dhx_shlex — quote/substitution-aware shell lexing shared by dhx PreToolUse:Bash analyzers.
Patterns: HP-003, HP-061

Used by dhx-bash-scope-guard.py and dhx-global-claude-md-write-ask.py. Not a hook
itself: import it from the analyzer's real directory (the hooks are symlinked into
~/.claude/hooks, so resolve with os.path.realpath(__file__) first).

What it is NOT: a full bash parser. It splits a command into simple-command
segments (quote-, `$(…)`- and backtick-aware), tokenizes a segment with shlex
(keeping `$(…)` spans whole), separates redirections from words, peels heredoc
bodies off, and expands variables it can see — assignments in the same command
and the hook's own environment (each Bash call is a fresh shell, so nothing an
earlier call exported exists). Anything it cannot resolve comes back UNKNOWN;
callers decide whether UNKNOWN fails open or closed.
"""
import os
import re
import shlex

UNKNOWN = object()
SCRATCH = "\x00scratch"  # value of a `$(mktemp …)` substitution

SEPARATORS = ("&&", "||", ";;", ";", "|&", "|", "&", "\n", "(", ")")
KEYWORDS = {"do", "then", "else", "elif", "!", "{", "}", "time", "done", "fi", "esac"}
VAR_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9@*#!?$-])([^}]*)\}|\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#!?$-])")
ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.S)


# ── lexing ──────────────────────────────────────────────────────────────────

HEREDOC_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")


def split_heredocs(cmd):
    """(text with heredoc bodies removed, [(tag, body), …] in order of appearance)."""
    out, bodies, lines, i = [], [], cmd.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        for m in HEREDOC_RE.finditer(line):
            if line[max(0, m.start() - 1):m.start()] == "<":  # `<<<` here-string
                continue
            tag, body = m.group(2), []
            while i < len(lines) and lines[i].strip() != tag:
                body.append(lines[i])
                i += 1
            i += 1
            bodies.append((tag, "\n".join(body)))
    return "\n".join(out), bodies


def strip_heredocs(cmd):
    """Drop heredoc bodies; keep the line that opens them."""
    return split_heredocs(cmd)[0]


def split_segments(cmd):
    """Quote- and substitution-aware split into simple-command segments.

    Returns a list of (kind, text): kind is "cmd" or a separator token. `$(…)`
    and backtick spans stay inside the word they belong to.
    """
    segs, buf, i, n = [], [], 0, len(cmd)
    quote = None
    depth = 0  # $( nesting

    def flush():
        text = "".join(buf).strip()
        if text:
            segs.append(("cmd", text))
        buf.clear()

    while i < n:
        c = cmd[i]
        if quote == "'":
            buf.append(c)
            if c == "'":
                quote = None
            i += 1
            continue
        if c == "\\" and i + 1 < n:
            buf.append(cmd[i:i + 2])
            i += 2
            continue
        if quote == '"':
            buf.append(c)
            if c == '"':
                quote = None
            elif cmd.startswith("$(", i):
                depth += 1
                buf.append("(")
                i += 1
            elif c == ")" and depth:
                depth -= 1
            i += 1
            continue
        if c in "'\"":
            quote = c
            buf.append(c)
            i += 1
            continue
        if cmd.startswith("$(", i):
            depth += 1
            buf.append("$(")
            i += 2
            continue
        if depth:
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            buf.append(c)
            i += 1
            continue
        if c == "`":
            j = cmd.find("`", i + 1)
            j = n - 1 if j < 0 else j
            buf.append(cmd[i:j + 1])
            i = j + 1
            continue
        if c == "#" and (not buf or buf[-1][-1:].isspace()):
            while i < n and cmd[i] != "\n":
                i += 1
            continue
        sep = next((s for s in SEPARATORS if cmd.startswith(s, i)), None)
        # `(` opens a subshell only at the start of a command; inside one it is a
        # function definition (`mk()`), an array (`a=(…)`) or `<(…)`.
        if sep == "(" and "".join(buf).strip():
            sep = None
        if sep:
            flush()
            segs.append((sep, sep))
            i += len(sep)
            continue
        buf.append(c)
        i += 1
    flush()
    return segs


REDIR_RE = re.compile(r"^(?:[0-9]*|&)(?:>>?|<<?<?|>&|<&|&>>?)(.*)$")


def protect_substitutions(text):
    """Swap each `$(…)` span for a space-free placeholder so shlex keeps it whole."""
    spans, out, i, n = [], [], 0, len(text)
    quote = None
    while i < n:
        c = text[i]
        if quote == "'":
            out.append(c); quote = None if c == "'" else quote; i += 1; continue
        if c in "'\"" and quote is None:
            quote = c; out.append(c); i += 1; continue
        if c == '"' and quote == '"':
            quote = None; out.append(c); i += 1; continue
        if text.startswith("$(", i):
            j, depth = i + 2, 1
            while j < n and depth:
                depth += {"(": 1, ")": -1}.get(text[j], 0)
                j += 1
            spans.append(text[i:j])
            out.append(f"\x01{len(spans) - 1}\x01")
            i = j
            continue
        out.append(c); i += 1
    return "".join(out), spans


def restore_substitutions(word, spans):
    return re.sub("\x01([0-9]+)\x01", lambda m: spans[int(m.group(1))], word)


def words_redirects(text):
    """(shlex words, [(operator, target), …]) — redirections split out of the words.

    `2>&1`-style fd duplications come back with target "&1"; a heredoc opener
    comes back as ("<<", TAG). Returns (None, None) on unbalanced quotes.
    """
    text, spans = protect_substitutions(text)
    try:
        lex = shlex.shlex(text, posix=True)
        lex.whitespace_split = True
        lex.commenters = ""
        raw = list(lex)
    except ValueError:
        return None, None
    out, redirs, pending = [], [], None
    for w in raw:
        w = restore_substitutions(w, spans)
        if pending is not None:
            redirs.append((pending, w))
            pending = None
            continue
        m = REDIR_RE.match(w)
        if m:
            op = w[:len(w) - len(m.group(1))] if m.group(1) else w
            if m.group(1):
                redirs.append((op, m.group(1)))
            else:
                pending = op  # `> file` — the target is the next word
            continue
        out.append(w)
    return out, redirs


def words(text):
    """shlex words with redirections (and their targets) removed."""
    return words_redirects(text)[0]


# ── expansion ───────────────────────────────────────────────────────────────

class Env:
    def __init__(self, cwd):
        self.vars = {}        # name -> str | UNKNOWN | SCRATCH-prefixed
        self.loop_vars = set()
        self.cwd = cwd        # str | UNKNOWN
        self.base_cwd = cwd   # stdin .cwd — config fallback when cwd is lost
        self.stack = []
        self.sourced = []     # files a `source` / `.` reads, as written (rule A's reason text)

    def lookup(self, name):
        if name in self.vars:
            return self.vars[name]
        if name in os.environ:
            return os.environ[name]
        return None

    def expand(self, raw):
        """Expand a word's variables and `~`. Returns str or UNKNOWN."""
        if "`" in raw:
            return UNKNOWN
        m = re.fullmatch(r"\$\(\s*mktemp\b([^)]*)\)", raw.strip())
        if m:
            base = self.mktemp_dir(m.group(1))
            if not isinstance(base, str):
                return UNKNOWN
            return base.rstrip("/") + "/" + SCRATCH
        if "$(" in raw:
            return UNKNOWN
        out, pos = [], 0
        for mm in VAR_RE.finditer(raw):
            out.append(raw[pos:mm.start()])
            name = mm.group(1) or mm.group(3)
            mod = mm.group(2) or ""
            val = self.lookup(name)
            if val is None and mod.startswith((":-", "-")):
                val = self.expand(mod.split("-", 1)[1])
            if val is None or val is UNKNOWN:
                return UNKNOWN
            out.append(val)
            pos = mm.end()
        out.append(raw[pos:])
        s = "".join(out)
        if s == "~" or s.startswith("~/"):
            s = os.path.expanduser("~") + s[1:]
        return s

    def mktemp_dir(self, body):
        """The directory `mktemp <body>` creates in: str or UNKNOWN.

        GNU's option walk over the shlex-split body, so a quoted operand loses
        its quotes and keeps its spaces: `-p DIR`, `-pDIR`, a cluster ending in
        p (`-dp DIR`), `--tmpdir=DIR` and its unambiguous prefixes (`--tmp=DIR`).
        `--tmpdir` without `=` takes no operand (its argument is optional), and
        `--suffix SUFF` does. An empty or absent DIR means $TMPDIR, else /tmp;
        with -t a set $TMPDIR wins over -p. A template without -p/-t/--tmpdir is
        created relative to the cwd, which this does not model (it answers
        $TMPDIR, as before).
        """
        ws = words(body)
        if ws is None:
            return UNKNOWN
        tmpdir = os.environ.get("TMPDIR", "")
        d, dash_t, i = "", False, 0
        while i < len(ws):
            w = ws[i]
            i += 1
            if w == "--":
                break
            if w.startswith("--"):
                name, eq, val = w[2:].partition("=")
                if name and "tmpdir".startswith(name):
                    d = val
                elif name and "suffix".startswith(name) and not eq:
                    i += 1
                continue
            if not w.startswith("-") or w == "-":
                continue  # the template; GNU permutes, so options may follow it
            for k, c in enumerate(w[1:], 2):
                if c == "t":
                    dash_t = True
                elif c == "p":
                    if w[k:]:
                        d = w[k:]
                    elif i < len(ws):
                        d, i = ws[i], i + 1
                    break
        if dash_t and tmpdir:
            return tmpdir
        base = self.expand(d) if d else ""
        return base if base is UNKNOWN or base else (tmpdir or "/tmp")

    def abspath(self, path):
        if path is UNKNOWN:
            return UNKNOWN
        if not path.startswith("/"):
            if self.cwd is UNKNOWN:
                return UNKNOWN
            path = os.path.join(self.cwd, path)
        return os.path.normpath(path)


def strip_prefix_words(ws, env):
    """Drop keywords, `export`, leading assignments; record assignments in env."""
    i = 0
    while i < len(ws):
        w = ws[i]
        if w in KEYWORDS:
            i += 1
            continue
        if w in ("export", "local", "declare", "readonly") and i + 1 < len(ws):
            i += 1
            continue
        m = ASSIGN_RE.match(w)
        if m:
            name, value = m.group(1), m.group(2)
            env.vars[name] = env.expand(value)
            for mm in VAR_RE.finditer(value):
                ref, mod = mm.group(1) or mm.group(3), mm.group(2) or ""
                if not mod.startswith(":?") and (ref in env.loop_vars or re.fullmatch(r"[0-9@*#!?$-]", ref)):
                    env.loop_vars.add(name)
            i += 1
            continue
        break
    return ws[i:]


