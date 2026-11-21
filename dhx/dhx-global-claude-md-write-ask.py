#!/usr/bin/env python3
"""dhx-global-claude-md-write-ask.py — analyzer behind dhx-global-claude-md-write-ask.sh.
Patterns: HP-003, HP-009, HP-049, HP-061

Reads the PreToolUse:Bash payload on stdin; prints `ask` when the command WRITES
the global instructions, nothing otherwise. Per simple command (dhx_shlex), not per
command text: a write verb counts only when the global file is its own operand
(2026-10-01 rework — 8 of 9 asks over seven days were a verb and a path that
merely co-occurred in the text).

The global instructions are a SET, derived at run time (2026-10-13, after dotfiles
92abf1c moved the rules into agents/AGENTS.md and left this guard watching a shell): the
canonical ~/repos/dotfiles/claude/CLAUDE.md plus every file its `@`-imports reach,
recursively — the files Claude Code loads into every session. A hardcoded floor (that
file and ~/repos/dotfiles/agents/AGENTS.md) stays protected when the closure cannot be
read, so a garbled import fails toward ask. A path is global when it resolves (realpath)
into the set — so ~/.claude/CLAUDE.md, every ~/.ccs/instances/*/CLAUDE.md,
$CLAUDE_CONFIG_DIR/CLAUDE.md and ~/.codex/AGENTS.md count — with a lexical fallback for
spellings that do not resolve here. `cd`, same-command variables and `$(…)` that name a
global spelling are followed.

The .sh pre-filter passes a command only when its text names CLAUDE.md, AGENTS.md or a
name listed in NAMES_FILE. `--audit [--settings PATH]` writes that file: the basenames of
every closure file and of every link into the closure found under ~/.*/ and
~/.ccs/instances/*/ (so `~/.gemini/GEMINI.md -> AGENTS.md` asks from the next session start).
The settings `permissions.ask` Edit(path) rules cannot be derived; the audit prints one line
per closure file or found link without one, and one per name it could not write. Two callers
(2026-11-21): the session-start dispatcher runs it with `--quiet`, for the file write alone;
scripts/dhx-posture-watch.sh runs it hourly and sends those lines to the hub as one alert
(exit 0 and no output = covered; a crash, exit 1, = could not decide). A canon split made in
dotfiles therefore reaches the operator within the hour, not at the next hooks commit.

A write is:
  a write redirect (`>`, `>>`, `&>`, `>|`, `N>`) onto it;
  sed/perl in-place, tee, truncate, shred, rm, unlink, dd of=, with it as an operand;
  cp/install/rsync/ln with it as the destination; mv with it as either end;
  patch with it as the target, or a target-less patch run inside the dotfiles repo;
  git checkout|restore|mv|rm|reset|stash|clean|apply|am naming it, or run in the
    dotfiles repo;
  an interpreter (python/node/ruby/perl) handed it as an argument (an opaque script
    may write its argv — operator ruling 2026-10-01), or an inline script (-c/-e or
    heredoc body) that writes it. Python is parsed (dhx_pywrites.py): open(…,'w'),
    Path.write_text, shutil/os writers, and shell-outs count against the target they
    resolve to through literals, names, f-strings, os.path.join, Path / and expanduser;
    an unresolved write target asks only when the script names a global spelling.
    node/ruby/perl, and Python that does not parse, ask when the script names it AND
    makes a write call anywhere;
  bash/sh -c '…' — analyzed recursively.
Heredoc bodies of non-interpreters are data (a commit message is not a write).

Import parsing follows Claude Code's documented rules loosely: `@path` at line start or
after whitespace, outside code spans and fenced blocks; `~/`, absolute and relative
targets, relative to the importing file as named; at most IMPORT_DEPTH hops; a target
counts only when it is a regular file. Over-reading prose costs a possible extra ask,
never a miss.

KNOWN HOLES (structural): a path bound in an EARLIER Bash call and written through a
variable later carries no literal here. A target-less git or patch write counts only in
the dotfiles repo, not in a repo holding some other imported file. Errors fail open
(exit 0, no output); --audit errors exit 1, which the dispatcher surfaces once and the
posture watch reads as "could not decide".
"""
import fnmatch
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from dhx_shlex import (  # noqa: E402
    ASSIGN_RE, KEYWORDS, UNKNOWN, Env, split_heredocs, split_segments, words_redirects)
from dhx_pywrites import write_targets  # noqa: E402

HOME = os.path.expanduser("~")
DOTFILES = os.path.join(HOME, "repos", "dotfiles")
CANON = os.path.join(DOTFILES, "claude", "CLAUDE.md")
FLOOR = (CANON, os.path.join(DOTFILES, "agents", "AGENTS.md"))
# The basenames the .sh pre-filter always lets through (its static -e list). Every other
# name the set needs is derived by --audit into NAMES_FILE, which the .sh reads per call.
PREFILTER_NAMES = ("CLAUDE.md", "AGENTS.md")
NAMES_FILE = os.path.join(HOME, ".cache", "dhx", "hooks", "global-instructions-names")
NAME_OK = re.compile(r"[A-Za-z0-9._+-]+")
IMPORT_DEPTH = 5
IMPORT_RE = re.compile(r"(?:^|(?<=\s))@([^\s`'\"<>()\[\]]+)")
HOME_RE = r"(?:~|\$HOME|\$\{HOME\}|/home/[A-Za-z0-9_.-]+)"
STATIC_SPELLINGS = (
    r"dotfiles/claude/CLAUDE\.md", r"dotfiles/agents/AGENTS\.md",
    rf"{HOME_RE}/\.claude/CLAUDE\.md", rf"{HOME_RE}/\.ccs/instances/[^/\s\"']+/CLAUDE\.md",
    r"\$\{?CLAUDE_CONFIG_DIR\}?/CLAUDE\.md", rf"{HOME_RE}/\.codex/AGENTS\.md")


def imports_in(text):
    """The `@` import targets in a markdown file, outside fenced blocks and code spans."""
    out, fenced = [], False
    for line in text.splitlines():
        if line.lstrip().startswith(("```", "~~~")):
            fenced = not fenced
            continue
        if fenced:
            continue
        for m in IMPORT_RE.finditer(re.sub(r"`[^`]*`", " ", line)):
            out.append(m.group(1).rstrip(".,;:!?"))
    return out


def import_closure(root=CANON, depth=IMPORT_DEPTH):
    """Realpaths of `root` and every regular file its @-imports reach (cycle-safe)."""
    seen, frontier = set(), [(root, 0)]
    while frontier:
        path, hops = frontier.pop()
        real = os.path.realpath(path)
        if real in seen or not os.path.isfile(real):
            continue
        seen.add(real)
        if hops >= depth:
            continue
        try:
            with open(real, encoding="utf-8", errors="replace") as fh:
                text = fh.read(1 << 18)
        except OSError:
            continue
        for target in imports_in(text):
            target = os.path.expanduser(target) if target.startswith("~") else target
            frontier.append((os.path.normpath(os.path.join(os.path.dirname(path), target)), hops + 1))
    return seen


def cached_names():
    try:
        with open(NAMES_FILE, encoding="utf-8") as fh:
            return {n for n in fh.read(1 << 16).split() if NAME_OK.fullmatch(n)}
    except OSError:
        return set()


def closure_links(closure):
    """Links into `closure` one level under ~/.*/ and ~/.ccs/instances/*/ (sorted)."""
    import glob
    out = set()
    for d in glob.glob(os.path.join(HOME, ".*")) + glob.glob(os.path.join(HOME, ".ccs", "instances", "*")):
        try:
            for e in os.scandir(d):
                if e.is_symlink() and os.path.realpath(e.path) in closure:
                    out.add(e.path)
        except OSError:
            continue
    return sorted(out)


def _tilde_spelling(path):
    if path.startswith(HOME + "/"):
        return HOME_RE + re.escape(path[len(HOME):])
    return re.escape(path)


try:
    CLOSURE = import_closure()
except Exception:  # noqa: BLE001 — the floor below still protects
    CLOSURE = set()
FLOOR_REALS = {os.path.realpath(p) for p in FLOOR}
PROTECTED_REALS = CLOSURE | FLOOR_REALS
PROTECTED = PROTECTED_REALS | set(FLOOR)
NAMES = sorted({os.path.basename(p) for p in PROTECTED} | set(PREFILTER_NAMES) | cached_names())
# Relative spellings that count under an unknown cwd: `claude/CLAUDE.md`, `agents/AGENTS.md`.
TAILS = tuple("/".join(p.split("/")[-2:]) for p in FLOOR)
GLOBAL_TEXT = re.compile("(?:" + "|".join(
    STATIC_SPELLINGS + tuple(_tilde_spelling(p) for p in sorted(CLOSURE - FLOOR_REALS))) + ")")
WRITE_CALL = re.compile(
    r"open\s*\([^)]*['\"][wax+][a-z+]*['\"]|mode\s*=\s*['\"][wax+]|\.open\s*\(\s*['\"][wax+]"
    r"|write_text|write_bytes|writeFile|appendFile|createWriteStream|copyFile|rename(?:Sync)?\s*\("
    r"|unlink|rmSync|shutil\.|os\.(?:replace|rename|remove|unlink|system)|subprocess|Popen|check_call|execSync|spawn"
    r"|File\.(?:write|open|delete|rename)|IO\.write|FileUtils|system\s*\(")
INTERPRETERS = {"python", "python3", "node", "ruby", "perl"}
SHELLS = {"bash", "sh", "zsh", "dash"}
WRITE_REDIRS = (">", ">>", ">|", "&>", "&>>")


def is_global(raw, env):
    """True when a word names a file of the global instructions."""
    if not raw:
        return False
    bare = raw.strip("\"'")
    m = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", bare)
    if m and env.vars.get(m.group(1)) in PROTECTED:
        return True
    if GLOBAL_TEXT.fullmatch(bare):
        return True  # a global spelling, whether or not it resolves on this machine
    val = env.expand(raw)
    if not isinstance(val, str):
        # Unresolvable: only a relative claude/CLAUDE.md or agents/AGENTS.md under an unknown cwd counts.
        return bare.endswith(TAILS) and env.cwd is UNKNOWN
    if not any(n in val for n in NAMES):
        return False
    path = env.abspath(val)
    if not isinstance(path, str):
        return val.endswith(TAILS)
    if path in PROTECTED or GLOBAL_TEXT.fullmatch(path):
        return True  # resolved to a global spelling (portable: no symlink needed)
    try:
        return os.path.realpath(path) in PROTECTED_REALS
    except OSError:
        return False


def env_in_dotfiles(env, unknown_ok=False):
    if env.cwd is UNKNOWN:
        return unknown_ok
    return (env.cwd + "/").startswith(DOTFILES + "/")


def operands(ws):
    out, opts = [], True
    for w in ws:
        if opts and w == "--":
            opts = False
            continue
        if opts and w.startswith("-") and len(w) > 1:
            continue
        out.append(w)
    return out


def note_assignments(ws, env):
    """Record `NAME=value` prefixes; a `$(…)` value that names a global spelling IS the global file."""
    i = 0
    while i < len(ws):
        w = ws[i]
        if w in KEYWORDS or w in ("export", "local", "declare", "readonly"):
            i += 1
            continue
        m = ASSIGN_RE.match(w)
        if not m:
            break
        name, value = m.group(1), m.group(2)
        if ("$(" in value or "`" in value) and GLOBAL_TEXT.search(value):
            env.vars[name] = CANON
        else:
            val = env.expand(value)
            env.vars[name] = val
            if isinstance(val, str):
                p = env.abspath(val)
                if isinstance(p, str) and os.path.exists(p) and os.path.realpath(p) in PROTECTED_REALS:
                    env.vars[name] = CANON
        i += 1
    return ws[i:]


def git_writes_worktree(sub, rest, flags):
    """True when this git subcommand can rewrite a worktree file (not just the index)."""
    if sub == "apply":
        return not flags & {"--check", "--stat", "--numstat", "--summary", "--cached"}
    if sub == "restore":
        return not ("--staged" in flags or "-S" in flags) or bool(flags & {"--worktree", "-W"})
    if sub == "reset":
        return bool(flags & {"--hard", "--merge", "--keep"})
    if sub == "stash":
        return not (rest and rest[0] in ("list", "show", "create"))
    if sub == "clean":
        return not flags & {"-n", "--dry-run"}
    if sub == "rm":
        return "--cached" not in flags
    return sub in ("checkout", "mv", "am", "pull", "merge", "switch", "rebase", "cherry-pick", "revert")


def inline_script_writes(text, base, env):
    """True when an inline interpreter script writes the global file.

    Python is parsed (dhx_pywrites): a write counts against the file its target
    resolves to, and a shell-out is analyzed as a command. A write or shell-out whose
    target does not resolve asks only if the script names a global spelling. Other
    interpreters, and Python that does not parse, keep text co-occurrence."""
    if base == "python":
        env_vars = {k: v for k, v in {**os.environ, **env.vars}.items() if isinstance(v, str)}
        targets = write_targets(text, env.cwd, env_vars)
        if targets is not None:
            unknown = False
            for kind, val in targets:
                if kind == "path" and is_global(val, env):
                    return True
                if kind == "shell":
                    sub = Env(env.cwd)
                    sub.vars = dict(env.vars)
                    if command_writes(val, sub):
                        return True
                unknown = unknown or kind == "unknown"
            return unknown and bool(GLOBAL_TEXT.search(text))
    return bool(GLOBAL_TEXT.search(text) and WRITE_CALL.search(text))


def segment_writes(ws, redirs, env, bodies):
    """True when this simple command writes the global file."""
    for op, target in redirs:
        if op.lstrip("0123456789") in WRITE_REDIRS and not target.startswith("&") and is_global(target, env):
            return True
    if not ws:
        return False
    verb = os.path.basename(ws[0])
    args = ws[1:]
    while verb in ("sudo", "command", "nohup", "env", "time", "exec", "xargs") and args:
        verb, args = os.path.basename(args[0]), args[1:]
    if verb == "timeout" and args:
        rest = [a for a in args if not a.startswith("-")][1:]
        if rest:
            verb, args = os.path.basename(rest[0]), rest[1:]
    ops = operands(args)
    glob_ops = [o for o in ops if is_global(o, env)]

    if verb in ("sed", "perl") and any(re.fullmatch(r"-[A-Za-z]*i.*", a) or a.startswith("--in-place") for a in args):
        return bool(glob_ops)
    if verb in ("tee", "truncate", "shred", "rm", "unlink"):
        return bool(glob_ops)
    if verb == "dd":
        return any(a.startswith("of=") and is_global(a[3:], env) for a in args)
    if verb in ("cp", "install", "rsync", "ln"):
        tdir = next((args[i + 1] for i, a in enumerate(args[:-1]) if a in ("-t", "--target-directory")), None)
        if tdir is not None:
            d = env.abspath(env.expand(tdir)) if isinstance(env.expand(tdir), str) else UNKNOWN
            return isinstance(d, str) and any(
                os.path.realpath(os.path.join(d, os.path.basename(o))) in PROTECTED_REALS for o in ops)
        return bool(ops) and is_global(ops[-1], env)
    if verb == "mv":
        return bool(glob_ops)
    if verb == "patch":
        target = ops[0] if ops else None
        if target is None:
            return env_in_dotfiles(env)
        return is_global(target, env)
    if verb == "git":
        gcwd_in_dot, i = env_in_dotfiles(env), 0
        while i < len(args) and args[i].startswith("-"):
            if args[i] == "-C" and i + 1 < len(args):
                v = env.expand(args[i + 1])
                d = env.abspath(v) if isinstance(v, str) else UNKNOWN
                gcwd_in_dot = isinstance(d, str) and (d + "/").startswith(DOTFILES + "/")
                i += 2
                continue
            i += 2 if args[i] == "-c" else 1
        sub = args[i] if i < len(args) else ""
        rest = args[i + 1:]
        flags = {r.split("=")[0] for r in rest if r.startswith("-")}
        if not git_writes_worktree(sub, rest, flags):
            return False
        return gcwd_in_dot or any(is_global(o, env) for o in operands(rest))
    if verb in SHELLS:
        if "-c" in args and args.index("-c") + 1 < len(args):
            sub = Env(env.cwd)
            sub.vars = dict(env.vars)
            return command_writes(args[args.index("-c") + 1], sub)
        return False
    base = re.sub(r"[0-9.]+$", "", verb)
    if base in INTERPRETERS:
        script, argv, j = None, [], 0
        while j < len(args):
            a = args[j]
            if a in ("-c", "-e", "-E", "--eval", "-pe", "-ne", "-pi", "-i") and j + 1 < len(args):
                script = args[j + 1]
                j += 2
                continue
            if a.startswith("-") and a != "-":
                j += 1
                continue
            argv = args[j:]
            break
        texts = ([script] if script else []) + list(bodies)
        if any(inline_script_writes(t, base, env) for t in texts):
            return True
        script_file = argv[0] if argv and script is None else None
        passed = argv[1:] if script_file and script_file != "-" else argv
        if script_file == "-":
            passed = argv[1:]
        for a in passed:
            a2 = re.sub(r"^-{0,2}[A-Za-z0-9_.-]+=", "", a)
            if is_global(a2, env):
                return True
        return False
    return False


def command_writes(cmd, env):
    text, bodies = split_heredocs(cmd)
    body_iter = iter([b for _, b in bodies])
    for kind, seg in split_segments(text):
        if kind == "(":
            env.stack.append(env.cwd)
            continue
        if kind == ")":
            env.cwd = env.stack.pop() if env.stack else env.cwd
            continue
        if kind != "cmd":
            continue
        ws, redirs = words_redirects(seg)
        if ws is None:
            if GLOBAL_TEXT.search(seg):
                return True  # unparseable and names the file: ask (fail toward the operator)
            continue
        seg_bodies = [next(body_iter, "") for op, _ in redirs if op.lstrip("0123456789") in ("<<", "<<-")]
        ws = note_assignments(ws, env)
        if not ws and not redirs:
            continue
        if ws and ws[0] in ("cd", "pushd"):
            tgt = ws[1] if len(ws) > 1 else "~"
            v = env.expand(tgt)
            env.cwd = env.abspath(v) if isinstance(v, str) and tgt != "-" else UNKNOWN
            continue
        if segment_writes(ws, redirs, env, seg_bodies):
            return True
    return False


def _tilde(path):
    return "~" + path[len(HOME):] if path.startswith(HOME + "/") else path


def write_names(names):
    """Atomically replace NAMES_FILE with `names`; False when it cannot be written."""
    try:
        os.makedirs(os.path.dirname(NAMES_FILE), exist_ok=True)
        tmp = f"{NAMES_FILE}.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write("".join(n + "\n" for n in names))
        os.replace(tmp, NAMES_FILE)
        return True
    except OSError:
        return False


def audit(settings_path):
    """Derive NAMES_FILE, then name what the static surfaces miss; [] when covered.

    Every closure file and every link into the closure (closure_links) needs a
    `permissions.ask` Edit(path) rule; a basename outside PREFILTER_NAMES reaches the
    .sh pre-filter only through NAMES_FILE, so a failed write is named too."""
    import json
    tag = "⚠ global-instructions guard:"
    links = closure_links(CLOSURE)
    needed = sorted({os.path.basename(p) for p in list(CLOSURE) + links} - set(PREFILTER_NAMES))
    names_written = write_names([n for n in needed if NAME_OK.fullmatch(n)])
    with open(settings_path, encoding="utf-8") as fh:
        asks = (json.load(fh).get("permissions") or {}).get("ask") or []
    rules = []
    for r in asks:
        m = re.fullmatch(r"Edit\((.+)\)", r) if isinstance(r, str) else None
        if m and m.group(1).startswith("~/"):
            rules.append(HOME + m.group(1)[1:])
        elif m and m.group(1).startswith("//"):
            rules.append(m.group(1)[1:])
    lines = []
    if not os.path.isfile(CANON):
        lines.append(f"{tag} cannot read {_tilde(CANON)}; only the hardcoded floor is protected")
    for path in sorted(CLOSURE) + links:
        if not any(fnmatch.fnmatchcase(path, pat) for pat in rules):
            role = "links into" if path in links else "is in"
            lines.append(f"{tag} {_tilde(path)} {role} the global instructions but has no Edit ask rule"
                         f" — add \"Edit({_tilde(path)})\" to permissions.ask in {_tilde(settings_path)}"
                         " and ~/repos/hooks/config/settings.json")
    for name in needed:
        if not names_written or not NAME_OK.fullmatch(name):
            why = f"could not write {_tilde(NAMES_FILE)}" if names_written is False else "its name has characters the list refuses"
            lines.append(f"{tag} the Bash pre-filter drops {name} ({why}) — a write through that name"
                         " is not ask-gated")
    return lines


def main():
    import json
    if "--audit" in sys.argv:
        i = sys.argv.index("--settings") + 1 if "--settings" in sys.argv else 0
        cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")
        settings = sys.argv[i] if i else os.path.realpath(os.path.join(cfg, "settings.json"))
        lines = audit(settings)
        if "--quiet" not in sys.argv:  # --quiet: the dispatcher's call, for the NAMES_FILE write alone
            for line in lines:
                print(line)
        return 0  # a finding is not a broken child (HP-009); a crash exits 1 and surfaces once
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    cmd = (payload.get("tool_input") or {}).get("command") or ""
    cwd = payload.get("cwd") or os.getcwd()
    try:
        if command_writes(cmd, Env(cwd)):
            print("ask")
    except Exception:  # noqa: BLE001 — fail open; the Edit-tool ask rules still stand
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
