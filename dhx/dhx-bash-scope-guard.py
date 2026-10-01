#!/usr/bin/env python3
"""dhx-bash-scope-guard.py — analyzer behind dhx-bash-scope-guard.sh (PreToolUse:Bash).
Patterns: HP-003, HP-009, HP-061, HP-069

Reads the PreToolUse payload on stdin. Prints a `permissionDecision:"deny"` JSON
object when the command breaks a rule, prints nothing otherwise. Exit 0 always —
the decision rides the JSON (HP-061: a hook deny short-circuits the pipeline,
ahead of CC's own rule engine and safety checks).

Three rules:

  A  (always on)  A recursive `rm` whose target CC's `dangerousRemoval` safety
     check would stop on — a loop or positional variable, or a command
     substitution — plus the one shape CC lets through that really can expand to
     `/<name>`: a variable neither assigned in this command nor set in the
     environment. Denied with the rewrite that clears it. Under
     `bypassPermissions` CC's version of this is an operator prompt that no rule
     can allow (HP-069), so an unattended run blocks on it; a deny costs one turn.

  B  (opt-in: `recursive_rm` in the repo's `.claude/bash-scope-guard.json`)
     A recursive `rm` whose target resolves outside the scratch roots and is not
     a named build artifact inside the repo. Unresolvable targets are denied.

  C  (opt-in: `push_main`) A `git push` that lands on the protected branch and
     carries any path outside `allow_paths`. Commits the same command creates
     before the push are predicted from its `git add` / `git commit` /
     `dhx-commit` pathspecs, because the hook runs before any of them.

Config discovery: the repo of the command's effective directory (after literal
`cd` / `git -C`, falling back to stdin `.cwd`); for a linked worktree that lacks
the file, the main worktree's copy.

Rules B and C fail CLOSED (an analyzer error is a deny). Rule A fails OPEN.
Known residuals: an opaque script that commits and is followed by a push in the
same command is not predicted; `find -delete`, `git clean`, `rsync --delete` are
not `rm` and are not checked.
"""
import fnmatch
import json
import os
import re
import shlex
import subprocess
import sys

CONFIG_REL = os.path.join(".claude", "bash-scope-guard.json")
UNKNOWN = object()
SCRATCH = "\x00scratch"  # value of a `$(mktemp …)` substitution

SEPARATORS = ("&&", "||", ";;", ";", "|&", "|", "&", "\n", "(", ")")
KEYWORDS = {"do", "then", "else", "elif", "!", "{", "}", "time", "done", "fi", "esac"}
VAR_RE = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9@*#!?$-])([^}]*)\}|\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#!?$-])")
ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", re.S)


# ── lexing ──────────────────────────────────────────────────────────────────

def strip_heredocs(cmd):
    """Drop heredoc bodies; keep the line that opens them."""
    out, lines, i = [], cmd.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        for tag in re.findall(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", line):
            while i < len(lines) and lines[i].strip() != tag:
                i += 1
            i += 1
    return "\n".join(out)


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


def words(text):
    """shlex words with redirections (and their targets) removed."""
    text, spans = protect_substitutions(text)
    try:
        lex = shlex.shlex(text, posix=True)
        lex.whitespace_split = True
        lex.commenters = ""
        raw = list(lex)
    except ValueError:
        return None
    out, skip = [], False
    for w in raw:
        if skip:
            skip = False
            continue
        m = REDIR_RE.match(w)
        if m:
            skip = m.group(1) == ""  # `> file` — the target is the next word
            continue
        out.append(restore_substitutions(w, spans))
    return out


# ── expansion ───────────────────────────────────────────────────────────────

class Env:
    def __init__(self, cwd):
        self.vars = {}        # name -> str | UNKNOWN | SCRATCH-prefixed
        self.loop_vars = set()
        self.cwd = cwd        # str | UNKNOWN
        self.base_cwd = cwd   # stdin .cwd — config fallback when cwd is lost
        self.stack = []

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
            p = re.search(r"(?:-p\s*|--tmpdir=)(\S+)", m.group(1))
            base = self.expand(p.group(1)) if p else os.environ.get("TMPDIR", "/tmp")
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


# ── config ──────────────────────────────────────────────────────────────────

def git(cwd, *args):
    try:
        r = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, timeout=4)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() if r.returncode == 0 else None


def load_config(cwd):
    if cwd is UNKNOWN or not cwd or not os.path.isdir(cwd):
        return None, None
    top = git(cwd, "rev-parse", "--show-toplevel")
    if not top:
        return None, None
    for root in (top, main_worktree(top)):
        if root and os.path.isfile(os.path.join(root, CONFIG_REL)):
            try:
                with open(os.path.join(root, CONFIG_REL)) as f:
                    return json.load(f), top
            except (OSError, ValueError) as e:
                raise RuntimeError(f"unreadable {os.path.join(root, CONFIG_REL)}: {e}")
    return None, top


def main_worktree(top):
    common = git(top, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return os.path.dirname(common) if common and common.endswith("/.git") else None


# ── rule A + B: recursive rm ────────────────────────────────────────────────

def rm_targets(ws):
    """(recursive, [raw targets]) for an `rm` word list, or None."""
    if not ws or os.path.basename(ws[0]) != "rm":
        return None
    recursive, targets, opts = False, [], True
    for w in ws[1:]:
        if opts and w == "--":
            opts = False
            continue
        if opts and w.startswith("--"):
            recursive |= w == "--recursive"
            continue
        if opts and w.startswith("-") and len(w) > 1:
            recursive |= bool(re.search(r"[rR]", w))
            continue
        targets.append(w)
    return recursive, targets


def rule_a(raw, env):
    if "$(" in raw or "`" in raw:
        return (f"`rm -r {raw}`: the target is a command substitution, which CC cannot check before it runs. "
                "Run the substitution on its own first, then remove the literal path it printed.")
    for mm in VAR_RE.finditer(raw):
        name, mod = mm.group(1) or mm.group(3), mm.group(2) or ""
        if mod.startswith(":?"):
            continue
        guard = f'"${{{name}:?}}"'
        if re.fullmatch(r"[0-9@*#!?$-]", name):
            return (f"`rm -r {raw}`: ${name} is a positional/special parameter; empty, this removes `/…`. "
                    f"Bind it to a named variable and write the target as {guard}, or use a literal path.")
        if name in env.loop_vars:
            return (f"`rm -r {raw}`: ${name} is a loop variable (or is set from one, or from a positional); empty, this removes `/…`. "
                    f"Write each variable in the target as {guard} (e.g. \"${{DIR:?}}\"/{guard}), or use a literal path.")
        if name not in env.vars and name not in os.environ:
            return (f"`rm -r {raw}`: ${name} is not set in this command or the environment (each Bash call is a "
                    f"fresh shell), so this removes `/…`. Assign it in the same command, or write {guard}.")
    return None


def scratch_roots(cfg):
    roots = ["/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), os.environ.get("CLAUDE_JOB_DIR", ""),
             os.path.expanduser("~/.ccs/instances/*/jobs/*/tmp"), "/mnt/c/Users/WINUSER/AppData/Local/Temp"]
    roots += [os.path.expanduser(r) for r in cfg.get("scratch_roots", [])]
    return [r.rstrip("/") for r in roots if r]


def under(path, root_glob):
    parts = path.split("/")
    depth = root_glob.count("/") + 1
    return len(parts) > depth and fnmatch.fnmatchcase("/".join(parts[:depth]), root_glob)


def rule_b(raw, env, cfg, top):
    val = env.expand(raw)
    path = env.abspath(val)
    if path is UNKNOWN:
        return (f"`rm -r {raw}`: the target does not resolve to a literal path here, so it cannot be checked "
                "against the scratch roots. Use a literal path (or a variable assigned a literal in this command).")
    path = path.replace(SCRATCH, "mktemp")
    names = cfg.get("artifact_names", [])
    if top and (path + "/").startswith(top.rstrip("/") + "/"):
        # Inside the repo the artifact list decides, wherever the repo lives
        # (a checkout under /tmp is still a checkout).
        rel = os.path.relpath(path, top).split("/") if path != top else []
        if rel and any(fnmatch.fnmatchcase(part, pat) for part in rel for pat in names):
            return None
        return (f"`rm -r {raw}` resolves to {path}, inside the repo and not a build artifact "
                f"({', '.join(names) or 'none configured'}). Deleting tracked or working files is the operator's to run.")
    if any(under(path, r) for r in scratch_roots(cfg)):
        return None
    return (f"`rm -r {raw}` resolves to {path}, outside the scratch roots ({', '.join(scratch_roots(cfg)[:2])}, "
            "$CLAUDE_JOB_DIR, the job tmp dirs) and not a build artifact. Put scratch under /tmp or "
            "$CLAUDE_JOB_DIR/tmp. A real deletion outside scratch is the operator's to run.")


# ── rule C: push to the protected branch ────────────────────────────────────

def glob_re(pat):
    out, i = [], 0
    while i < len(pat):
        if pat.startswith("**/", i):
            out.append("(?:.*/)?"); i += 3
        elif pat.startswith("**", i):
            out.append(".*"); i += 2
        elif pat[i] == "*":
            out.append("[^/]*"); i += 1
        elif pat[i] == "?":
            out.append("[^/]"); i += 1
        else:
            out.append(re.escape(pat[i])); i += 1
    return re.compile("".join(out) + r"\Z")


def git_words(ws, env):
    """(cwd, args after `git` globals) for a git invocation, or None."""
    if not ws or os.path.basename(ws[0]) != "git":
        return None
    cwd, i = env.cwd, 1
    while i < len(ws) and ws[i].startswith("-"):
        if ws[i] == "-C" and i + 1 < len(ws):
            v = env.expand(ws[i + 1])
            cwd = (os.path.normpath(os.path.join(cwd, v))
                   if isinstance(v, str) and isinstance(cwd, str) else UNKNOWN)
            i += 2
        elif ws[i] == "-c" and i + 1 < len(ws):
            i += 2
        elif ws[i].startswith(("--git-dir", "--work-tree")):
            return UNKNOWN, ws[i:]
        else:
            i += 1
    return cwd, ws[i:]


class Pending:
    """Paths a command commits before its push (the hook runs before both).

    A commit's content is predicted by scope: named pathspecs; the index as it
    will be (`git commit` with none); every tracked change (`-a`); every change
    including untracked files (`git add -A`/`.`). Each scope reads the live tree,
    so a peer's unrelated dirt only counts when the command would really commit it.
    """
    def __init__(self):
        self.paths = set()        # repo-relative
        self.index = False        # `git commit` without a pathspec
        self.tracked = False      # `git commit -a` / `git add -u`
        self.untracked = False    # `git add -A` / `git add .`
        self.opaque = []          # verbs whose commits cannot be predicted


def note_commit_verbs(ws, cwd, top, pend, branch):
    gw = None
    if ws and os.path.basename(ws[0]) == "dhx-commit":
        args, i, rcwd = ws[1:], 0, cwd
        while i < len(args) and args[i] != "--":
            if args[i] == "-C" and i + 1 < len(args):
                rcwd = os.path.normpath(os.path.join(cwd, os.path.expanduser(args[i + 1])))
                i += 1
            i += 1
        if git(rcwd, "rev-parse", "--show-toplevel") != top:
            return
        rel_add(pend, rcwd, top, args[i + 1:])
        return
    gw = git_words(ws, Env(cwd)) if ws else None
    if not gw:
        return
    gcwd, rest = gw
    if not rest:
        return
    verb, args = rest[0], rest[1:]
    if verb == "add":
        files = [a for a in args if not a.startswith("-")]
        if any(a in ("-u", "--update") for a in args):
            pend.tracked = True
        elif any(a in ("-A", "--all") for a in args) or files in ([], ["."]):
            pend.untracked = True
        rel_add(pend, gcwd, top, files)
    elif verb == "commit":
        if "--" in args:
            rel_add(pend, gcwd, top, args[args.index("--") + 1:])
        elif any(a in ("-a", "--all") or re.fullmatch(r"-[A-Za-z]*a[A-Za-z]*", a) and not a.startswith("--") for a in args):
            pend.tracked = True
        else:
            pend.index = True
    elif verb in ("mv", "rm"):
        rel_add(pend, gcwd, top, [a for a in args if not a.startswith("-")])
    elif verb in ("merge", "rebase", "pull", "cherry-pick", "am", "revert"):
        target = [a for a in args if not a.startswith("-")]
        upstream_only = verb in ("merge", "rebase") and target and all(
            re.fullmatch(rf"[\w.-]+/{re.escape(branch)}|{re.escape(branch)}@\{{u\}}|@\{{u\}}", t) for t in target)
        if verb == "pull" and len(target) <= 2 and all(t in ("origin", branch) for t in target):
            upstream_only = True
        if not upstream_only:
            pend.opaque.append(f"`git {verb}`")


def rel_add(pend, cwd, top, paths):
    for p in paths:
        if "$" in p or "`" in p:
            pend.opaque.append(f"a commit whose paths come from `{p}`")
            continue
        if p.startswith(":"):
            pend.untracked = True
            continue
        ap = os.path.normpath(os.path.join(cwd, os.path.expanduser(p)))
        if (ap + "/").startswith(top.rstrip("/") + "/"):
            pend.paths.add(os.path.relpath(ap, top) if ap != top else ".")


def push_dests(args, gcwd, branch_cfg):
    """(remote, [(src, dst)]) for `git push` args; dst names are branch names."""
    flags, pos, i = set(), [], 0
    while i < len(args):
        a = args[i]
        if a in ("-o", "--push-option", "--repo", "--receive-pack", "--exec"):
            i += 2
            continue
        if a.startswith("-"):
            flags.add(a.split("=")[0])
        else:
            pos.append(a)
        i += 1
    if flags & {"-n", "--dry-run"}:
        return None, []
    current = git(gcwd, "rev-parse", "--abbrev-ref", "HEAD") or "HEAD"
    remote = pos[0] if pos else (git(gcwd, "config", f"branch.{current}.remote") or "origin")
    refspecs = pos[1:]
    if flags & {"--all", "--mirror", "--branches"}:
        return remote, [(branch_cfg, branch_cfg)]
    dests = []
    if not refspecs:
        up = git(gcwd, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}") or ""
        dst = up.split("/", 1)[1] if "/" in up else current
        dests.append(("HEAD", branch_cfg if branch_cfg in (current, dst) else dst))
    for spec in refspecs:
        spec = spec.lstrip("+")
        src, _, dst = spec.partition(":") if ":" in spec else (spec, "", spec)
        if src == "HEAD" and ":" not in spec:
            dst = current
        dst = re.sub(r"^refs/heads/", "", dst)
        if flags & {"-d", "--delete"}:
            src = ""
        dests.append((src, dst))
    return remote, dests


def rule_c(args, gcwd, cfg, top, pend):
    pm = cfg["push_main"]
    branch = pm.get("branch", "main")
    remote, dests = push_dests(args, gcwd, branch)
    hits = [(s, d) for s, d in dests if d == branch]
    if not hits:
        return None
    allow = [glob_re(p) for p in pm.get("allow_paths", [])]
    files = set()
    for src, _ in hits:
        if src == "":
            return f"`git push` deletes `{branch}` on {remote}. That is the operator's to run."
        base = f"refs/remotes/{remote}/{branch}"
        if git(gcwd, "rev-parse", "--verify", "-q", base) is None:
            return f"`git push` to {remote}/{branch}: no local `{base}` to compare against. Run `git fetch {remote}` in its own call, then push."
        src_ref = src or "HEAD"
        mb = git(gcwd, "merge-base", base, src_ref)
        if mb is None:
            return f"`git push` to {remote}/{branch}: `{src_ref}` shares no history with `{base}`; cannot verify what lands."
        out = git(gcwd, "diff", "--name-only", "--no-renames", mb, src_ref)
        if out is None:
            return f"`git push` to {remote}/{branch}: could not list the files `{src_ref}` brings."
        files |= {f for f in out.splitlines() if f}
    if pend.opaque:
        return (f"This command makes {', '.join(sorted(set(pend.opaque)))} before pushing to `{branch}`, so the hook cannot "
                "see what lands. Run that in its own Bash call, then push separately.")
    def lines(*args):
        return {f for f in (git(top, *args) or "").splitlines() if f}
    if pend.index or pend.tracked or pend.untracked:
        files |= lines("diff", "--cached", "--name-only", "--no-renames")
    if pend.tracked or pend.untracked:
        files |= lines("diff", "--name-only", "--no-renames")
    if pend.untracked:
        files |= lines("ls-files", "--others", "--exclude-standard")
    files |= pend.paths
    code = sorted(f for f in files if not any(r.match(f) or r.match(f.rstrip("/") + "/x") for r in allow))
    if not code:
        return None
    shown = ", ".join(code[:6]) + (f" (+{len(code) - 6} more)" if len(code) > 6 else "")
    return (f"This push lands code on `{branch}` ({shown}); only {', '.join(pm.get('allow_paths', []))} may go straight to "
            f"`{branch}` here. Push a branch and open a PR (`git push -u origin <branch>` then `gh pr create`). "
            "If the operator asked for a direct push, tell them; they can run it with `! git push …`.")


# ── driver ──────────────────────────────────────────────────────────────────

def analyze(cmd, cwd):
    env = Env(cwd if cwd else UNKNOWN)
    reasons = []
    cfg_cache = {}
    pend_by_top = {}

    def cfg_for(d):
        if d not in cfg_cache:
            cfg_cache[d] = load_config(d)
        return cfg_cache[d]

    segs = split_segments(strip_heredocs(cmd))
    for kind, text in segs:
        if kind == "(":
            env.stack.append(env.cwd)
            continue
        if kind == ")":
            env.cwd = env.stack.pop() if env.stack else env.cwd
            continue
        if kind != "cmd":
            continue
        ws = words(text)
        if ws is None:
            if re.search(r"\brm\b|\bgit\b.*\bpush\b", text):
                reasons.append(f"cannot parse `{text[:80]}` (unbalanced quotes), so it cannot be checked.")
            continue
        if len(ws) >= 3 and ws[0] in ("for", "select") and ws[2] in ("in", ";"):
            env.loop_vars.add(ws[1])
            continue
        if ws and ws[0] == "while" and "read" in ws:
            for w in ws[ws.index("read") + 1:]:
                if not w.startswith("-"):
                    env.loop_vars.add(w)
            continue
        ws = strip_prefix_words(ws, env)
        while ws and ws[0] in ("command", "builtin", "nohup", "exec", "env"):
            ws = ws[1:]
        if ws and ws[0] == "timeout":
            ws = [w for w in ws[1:] if not w.startswith("-")][1:]
        if not ws:
            continue
        if ws[0] in ("cd", "pushd"):
            tgt = ws[1] if len(ws) > 1 else "~"
            env.cwd = env.abspath(env.expand(tgt)) if tgt != "-" else UNKNOWN
            continue
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\(\)", ws[0]):
            ws = strip_prefix_words(ws[1:], env)
            if not ws:
                continue

        rmt = rm_targets(ws)
        if rmt and rmt[0]:
            cfg, top = None, None
            try:
                cfg, top = cfg_for(env.cwd if isinstance(env.cwd, str) else env.base_cwd)
            except RuntimeError as e:
                reasons.append(str(e))
            for raw in rmt[1]:
                why = rule_a(raw, env)
                if why:
                    reasons.append(why)
                    continue
                if cfg and "recursive_rm" in cfg:
                    why = rule_b(raw, env, cfg["recursive_rm"], top)
                    if why:
                        reasons.append(why)
            continue

        gw = git_words(ws, env)
        cwd_here = gw[0] if gw else env.cwd
        if cwd_here is UNKNOWN:
            if gw and gw[1] and gw[1][0] == "push":
                reasons.append("`git push` runs in a directory the hook cannot resolve; cannot check where it lands.")
            continue
        try:
            cfg, top = cfg_for(cwd_here)
        except RuntimeError as e:
            reasons.append(str(e))
            continue
        if not (cfg and "push_main" in cfg):
            continue
        pend = pend_by_top.setdefault(top, Pending())
        branch = cfg["push_main"].get("branch", "main")
        if gw and gw[1] and gw[1][0] == "push":
            why = rule_c(gw[1][1:], cwd_here, cfg, top, pend)
            if why:
                reasons.append(why)
        else:
            note_commit_verbs(ws, cwd_here, top, pend, branch)
    return reasons


def main():
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    if payload.get("tool_name", "Bash") != "Bash":
        return 0
    cmd = (payload.get("tool_input") or {}).get("command") or ""
    if not cmd:
        return 0
    try:
        reasons = analyze(cmd, payload.get("cwd") or os.getcwd())
    except Exception as e:  # noqa: BLE001 — classify below
        if re.search(r"\bgit\b[^\n;&|]*\bpush\b", cmd) or re.search(r"\brm\s+-\S*[rR]", cmd):
            reasons = [f"dhx-bash-scope-guard could not analyze this command ({type(e).__name__}: {e}); split it into simpler calls."]
        else:
            return 0
    if not reasons:
        return 0
    seen = []
    for r in reasons:
        if r not in seen:
            seen.append(r)
    msg = "dhx-bash-scope-guard: " + " | ".join(seen)
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                             "permissionDecision": "deny",
                                             "permissionDecisionReason": msg}}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
