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
SCRATCH = "\x00scratch"  # last component of a `$(mktemp …)` substitution's value
ANYDIR = "/\x00mktemp-base"  # its directory when that is not known (fallbacks disagree, no expansion)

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
    and backtick spans stay inside the word they belong to. A backslash-newline
    outside single quotes is removed, as bash removes it before splitting words
    (inside double quotes and `$(…)` too); inside a comment it is text, as in
    bash. Not modelled: one inside a backtick span (kept; a backtick word
    expands to UNKNOWN anyway), one that splits an operator such as `&&` or
    `$(` (none in the 2026-10-08 corpus), and one after a heredoc opener, whose
    body strip_heredocs starts on the next physical line.

    The `&` of a redirection (`2>&1`, `>&2`, `<&0`, `>&-`, `&>f`, `&>>f`) stays
    in the segment; only a lone `&` is a separator (it backgrounds the command
    before it), and an escaped `\\>` is a word character, so `\\>&` separates.
    `|&` is a pipe separator.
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
        if cmd.startswith("\\\n", i):
            i += 2  # line continuation: bash removes it outside single quotes, "…" included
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
        if c == "&" and ((buf and buf[-1] in (">", "<")) or cmd.startswith("&>", i)):
            buf.append(c)  # a redirection's `&`: `>&`, `<&`, `&>`, `&>>`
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


NAME_TAIL_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
SIMPLE_BRACE_RE = re.compile(r"\{[A-Za-z_][A-Za-z0-9_]*\}")


def brace_quote_ended_names(text):
    """Write each `$NAME` that a quote or a backslash ends as `${NAME}`, outside single quotes.

    shlex dequotes a word into one string, so `"$H"x` arrives as `$Hx` and VAR_RE read
    the name `Hx`; bash ends the name at the quote (`H=/; rm -rf "$H"x` removes `/x`), and
    so at an opening quote or an escape (`$H"x"`, `$H''x`, `$H\\x`). `${NAME}` is bash's
    same word in every one of these places, so nothing else moves.

    Only what this pass can read whole moves; the rest keeps the old reading. A word holding
    a literal `$` (escaped, single-quoted, or followed by a quote or a backslash: `"$"G`) is
    left whole, since VAR_RE reads every `$` of the dequoted word as a reference, so
    `\\$G"$H"ld` would fill the literal `$G` beside the newly ended `$H` (bash: `$Gbuild`).
    A backquote or a `${…}` with an operator ends the pass for the rest of the text and
    leaves the word it sits in whole: VAR_RE reads such a body up to its first `}` and
    quotes inside it do not nest as they read here (`${A:-"}$H"ld}`) (2026-11-13, brief
    2026-10-13-extractor-quoted-reference-fused-with-following-text).
    """
    if "$" not in text:
        return text
    # One pass finds the names to brace and the words to leave whole (a word ends at an unquoted
    # blank or operator character, where shlex ends it); the second writes the braces.
    hits, whole, word = [], set(), 0
    i, n, quote = 0, len(text), None
    while i < n:
        c = text[i]
        if quote == "'":
            if c == "$":
                whole.add(word)
            quote = None if c == "'" else quote; i += 1; continue
        if c == "`":
            whole.add(word); break
        if c == "\\":
            if text[i + 1:i + 2] == "$":
                whole.add(word)
            i += 2; continue
        if quote is None and c in " \t\n;&|<>()":
            word += 1; i += 1; continue
        if c == "'" and quote is None:
            quote = "'"; i += 1; continue
        if c == '"':
            quote = None if quote == '"' else '"'; i += 1; continue
        if c == "$" and text.startswith("{", i + 1):
            m = SIMPLE_BRACE_RE.match(text, i + 1)
            if not m:
                whole.add(word); break
            i = m.end(); continue
        if c == "$":
            m = NAME_TAIL_RE.match(text, i + 1)
            if not m and text[i + 1:i + 2] in ("\"", "'", "\\"):
                whole.add(word)
            if m:
                j = m.end()
                if j < n and text[j] in "\"'\\":
                    # Only where a name character follows once the quotes are gone: elsewhere VAR_RE already
                    # ends the name there, and `"$H"` stays as written (its reason text included).
                    while j < n and text[j] in "\"'":
                        j += 1
                    if j < n and text[j] == "\\":
                        j += 1
                    if j < n and text[j].isascii() and (text[j].isalnum() or text[j] == "_"):
                        hits.append((i, m.end(), word))
                i = m.end(); continue
        i += 1
    out, last = [], 0
    for at, end, w in hits:
        if w in whole:
            continue
        out.append(text[last:at + 1] + "{" + text[at + 1:end] + "}")
        last = end
    out.append(text[last:])
    return "".join(out)


def words_redirects(text):
    """(shlex words, [(operator, target), …]) — redirections split out of the words.

    `2>&1`-style fd duplications come back with target "&1"; a heredoc opener
    comes back as ("<<", TAG). Returns (None, None) on unbalanced quotes.
    """
    text, spans = protect_substitutions(text)
    text = brace_quote_ended_names(text)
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
            base = self.mktemp_body_dir(m.group(1))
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

    def mktemp_body_dir(self, body):
        """The directory a `$(mktemp <body>)` makes its file or dir in: str (maybe
        relative), ANYDIR, or UNKNOWN.

        The body may chain fallbacks (`mktemp -d A 2>/dev/null || mktemp -d`,
        `… || { mkdir -p D; mktemp -d D/t.XXXX; }`): each `mktemp` in it is an
        alternative and a `mkdir` prints nothing. One directory across the
        alternatives GNU accepts is that directory (`mkdir`, `true` and `:` print
        nothing). Alternatives that disagree, or one whose directory does not
        expand, give ANYDIR: the dir is still new, only where it sits is not
        known. Any other command (`|| echo …` puts its own text in the value), a
        pipe or a background `&`, a redirection of stdout (`>f`, `>&2`, `&>f`;
        `2>&1` only adds stderr), unbalanced quoting, or no alternative GNU
        accepts is UNKNOWN.
        """
        dirs = []
        for kind, text in split_segments("mktemp" + body):
            if kind != "cmd":
                if kind not in ("||", "&&", ";", "\n"):
                    return UNKNOWN
                continue
            ws, redirs = words_redirects(text)
            if ws is None:
                return UNKNOWN
            ws = ws[next((j for j, w in enumerate(ws) if w not in KEYWORDS), len(ws)):]
            if ws and ws[0] in ("mkdir", "true", ":"):
                continue
            if any(op.lstrip("1")[:1] in (">", "&") for op, _ in redirs):
                return UNKNOWN  # stdout leaves the value (a `{ …; }` group's redirection too)
            if ws and ws[0] == "mktemp":
                dirs.append(self.mktemp_dir(ws[1:]))
            elif ws:
                return UNKNOWN
        dirs = [x for x in dirs if x is not None]
        if not dirs:
            return UNKNOWN
        if any(x is UNKNOWN for x in dirs) or len(set(dirs)) > 1:
            return ANYDIR
        return dirs[0]

    def mktemp_dir(self, ws):
        """The directory `mktemp <ws…>` creates in: str (maybe relative), UNKNOWN
        when it does not expand, or None when GNU refuses the arguments.

        GNU's option walk over the shlex-split words, so a quoted operand has lost
        its quotes and kept its spaces: `-p DIR`, `-pDIR`, a cluster ending in p
        (`-dp DIR`), `--tmpdir=DIR` and its unambiguous prefixes (`--tmp=DIR`).
        `--tmpdir` without `=` takes no operand (its argument is optional), and
        `--suffix SUFF` does. Then GNU's `use_dest_dir`: with -p/-t/--tmpdir, or
        no template at all, the name is DIR/TEMPLATE, where an empty or absent
        DIR means $TMPDIR, else /tmp, and with -t a set $TMPDIR wins over -p. A
        TEMPLATE given without any of them is the name as written: relative to
        the cwd, or absolute. The answer is that name's directory, relative when
        the name is (mktemp prints it so, and bash resolves it where it is
        used). $TMPDIR is this command's (`export TMPDIR=…` earlier in it), else
        the hook's environment. GNU refuses two templates, an absolute template
        under -p/--tmpdir, and a `/` in one under -t.
        """
        d, dest, dash_t, templates, i = "", False, False, [], 0
        while i < len(ws):
            w = ws[i]
            i += 1
            if w == "--":
                templates += ws[i:]
                break
            if w.startswith("--"):
                name, eq, val = w[2:].partition("=")
                if name and "tmpdir".startswith(name):
                    d, dest = val, True
                elif name and "suffix".startswith(name) and not eq:
                    i += 1
                continue
            if not w.startswith("-") or w == "-":
                templates.append(w)  # GNU permutes, so options may follow it
                continue
            for k, c in enumerate(w[1:], 2):
                if c == "t":
                    dash_t = dest = True
                elif c == "p":
                    if w[k:]:
                        d = w[k:]
                    elif i < len(ws):
                        d, i = ws[i], i + 1
                    dest = True
                    break
        if len(templates) > 1:
            return None
        template = self.expand(templates[0]) if templates else "tmp.XXXXXXXXXX"
        if template is UNKNOWN:
            return UNKNOWN
        if templates and not dest:
            return os.path.dirname(template) or "."
        if template.startswith("/") or (dash_t and "/" in template):
            return None
        tmpdir = self.lookup("TMPDIR")
        if tmpdir is UNKNOWN:
            return UNKNOWN
        if dash_t and tmpdir:
            base = tmpdir
        else:
            base = (self.expand(d) if d else "") or tmpdir or "/tmp"
        if base is UNKNOWN:
            return UNKNOWN
        sub = os.path.dirname(template)
        return base.rstrip("/") + "/" + sub if sub else base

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


