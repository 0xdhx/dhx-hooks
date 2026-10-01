#!/usr/bin/env python3
"""dhx-global-claude-md-write-ask.py — analyzer behind dhx-global-claude-md-write-ask.sh.
Patterns: HP-003, HP-009, HP-049, HP-061

Reads the PreToolUse:Bash payload on stdin; prints `ask` when the command WRITES
the global CLAUDE.md, nothing otherwise. Per simple command (dhx_shlex), not per
command text: a write verb counts only when the global file is its own operand
(2026-10-01 rework — 8 of 9 asks over seven days were a verb and a path that
merely co-occurred in the text).

The global file is whatever resolves (realpath) to the canonical
~/repos/dotfiles/claude/CLAUDE.md — so ~/.claude/CLAUDE.md, every
~/.ccs/instances/*/CLAUDE.md and $CLAUDE_CONFIG_DIR/CLAUDE.md are the same file —
with a lexical fallback for spellings that do not resolve here. `cd`, same-command
variables and `$(…)` that name a global spelling are followed.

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

KNOWN HOLE (structural): a path bound in an EARLIER Bash call and written through a
variable later carries no literal here. Errors fail open (exit 0, no output).
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
from dhx_shlex import (  # noqa: E402
    ASSIGN_RE, KEYWORDS, UNKNOWN, Env, split_heredocs, split_segments, words_redirects)
from dhx_pywrites import write_targets  # noqa: E402

HOME = os.path.expanduser("~")
CANON = os.path.join(HOME, "repos", "dotfiles", "claude", "CLAUDE.md")
DOTFILES = os.path.join(HOME, "repos", "dotfiles")
HOME_RE = r"(?:~|\$HOME|\$\{HOME\}|/home/[A-Za-z0-9_.-]+)"
GLOBAL_TEXT = re.compile(
    rf"(?:dotfiles/claude/CLAUDE\.md|{HOME_RE}/\.claude/CLAUDE\.md|{HOME_RE}/\.ccs/instances/[^/\s\"']+/CLAUDE\.md"
    r"|\$\{?CLAUDE_CONFIG_DIR\}?/CLAUDE\.md)")
WRITE_CALL = re.compile(
    r"open\s*\([^)]*['\"][wax+][a-z+]*['\"]|mode\s*=\s*['\"][wax+]|\.open\s*\(\s*['\"][wax+]"
    r"|write_text|write_bytes|writeFile|appendFile|createWriteStream|copyFile|rename(?:Sync)?\s*\("
    r"|unlink|rmSync|shutil\.|os\.(?:replace|rename|remove|unlink|system)|subprocess|Popen|check_call|execSync|spawn"
    r"|File\.(?:write|open|delete|rename)|IO\.write|FileUtils|system\s*\(")
INTERPRETERS = {"python", "python3", "node", "ruby", "perl"}
SHELLS = {"bash", "sh", "zsh", "dash"}
WRITE_REDIRS = (">", ">>", ">|", "&>", "&>>")

CANON_REAL = os.path.realpath(CANON) if os.path.exists(CANON) else CANON


def is_global(raw, env):
    """True when a word names the global CLAUDE.md."""
    if not raw:
        return False
    bare = raw.strip("\"'")
    m = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", bare)
    if m and env.vars.get(m.group(1)) == CANON:
        return True
    if GLOBAL_TEXT.fullmatch(bare):
        return True  # a global spelling, whether or not it resolves on this machine
    val = env.expand(raw)
    if not isinstance(val, str):
        # Unresolvable: only a relative claude/CLAUDE.md under an unknown cwd counts.
        return bare.endswith("claude/CLAUDE.md") and env.cwd is UNKNOWN
    if "CLAUDE.md" not in val:
        return False
    path = env.abspath(val)
    if not isinstance(path, str):
        return val.endswith("claude/CLAUDE.md")
    if path == CANON or GLOBAL_TEXT.fullmatch(path):
        return True  # resolved to a global spelling (portable: no symlink needed)
    try:
        return os.path.realpath(path) == CANON_REAL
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
                if isinstance(p, str) and os.path.exists(p) and os.path.realpath(p) == CANON_REAL:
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
            return isinstance(d, str) and os.path.realpath(os.path.join(d, "CLAUDE.md")) == CANON_REAL and any(
                os.path.basename(o) == "CLAUDE.md" for o in ops)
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


def main():
    import json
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
