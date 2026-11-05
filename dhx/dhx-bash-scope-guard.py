#!/usr/bin/env python3
"""dhx-bash-scope-guard.py — analyzer behind dhx-bash-scope-guard.sh (PreToolUse:Bash).
Patterns: HP-003, HP-009, HP-061, HP-069, HP-088, HP-091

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
     A file the command sources (`source F` / `. F`, before the rm) may set the
     name; the hook does not read it, so the deny stands and its reason names the
     file: `${VAR:?}` is right whether or not the file sets it.

  B  (opt-in: `recursive_rm` in the repo's `.claude/bash-scope-guard.json`)
     A recursive `rm` whose target resolves outside the scratch roots and is not
     a named build artifact inside the repo. Unresolvable targets are denied.
     A target at or below the dir a `$(mktemp …)` in this command made counts as
     scratch wherever that dir sits (it is new); a `..` out of it is judged on
     its real base, and denied when that base does not resolve.

  C  (opt-in: `push_main`) A `git push` that lands on the protected branch and
     carries any path outside `allow_paths`. Commits the same command creates
     before the push are predicted from its `git add` / `git commit` /
     `dhx-commit` pathspecs, because the hook runs before any of them.

Which commands are judged: the top-level simple commands come from this file's
own walk (dhx_shlex), which tracks assignments, loop variables and `cd` in
order. Every command bash runs INSIDE something (a `$( )` / backtick / `<( )`
substitution; a `bash -c` / `sh -c` / `eval` / `trap` / `env -S` / stdin-shell
body; an `xargs` or `find -exec` sub-command) comes from the shared extractor,
dhx/lib/shell-commands.js `--json` (one node spawn, after the wrapper's
pre-filter), and meets the same three rules. A commit made inside one counts
toward a later push. Inner commands replay `cd` per shell scope and see the
command's assignments without their order (class Inner). A scope may be in
several directories: the extractor's `joins` (brief 5, 2026-11-05) say it may
also be in the state a reading scope ended in (a pasted `cd` in an eval'd value),
and each inner command is judged in every candidate; past 64 candidates in one
scope an inner recursive `rm` or `git push` there is denied unjudged. A body built at run
time (`eval "$X"`) is not walked: under rule B or C a recursive rm or a
`git push` in its text is denied; rule A lets it through.

Config discovery: the repo of the command's effective directory (after literal
`cd` / `git -C`, falling back to stdin `.cwd`); for a linked worktree that lacks
the file, the main worktree's copy.

Rules B and C fail CLOSED (an analyzer error is a deny). Rule A fails OPEN.
A missing node or CLI, a non-zero exit or bad output leave the top-level verdicts
alone, as before the extractor was wired in.

DEADLINE (2026-10-15, decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)"
item 2). The whole analysis runs as a watched child of lib/guard_deadline.py,
cut at 3.5 s after the wrapper's first line. Every deny reason is relayed to
the parent the moment the analysis finds it, so a cut never loses one. On a cut
the INPUT caused (as guard_deadline.classify rules it), the guard also denies,
unjudged, a recursive `rm` in a command holding a wrapper (`$( )`, backticks,
`bash -c`, `eval`, `xargs`, `find -exec`, `trap`, a stdin shell …; or any recursive `rm` when the
top-level walk itself was cut) in every repo, and such a `git push` only where
`push_main` is configured. Any other cut is the HOST's and keeps only the
denies already found: fail-open, as a CC timeout is.

SIZE LANE (2026-11-01). Past guard_deadline.INPUT_BYTES the wrapper passes
`--bytes N` and this process never parses the payload: the watched child does,
and latches what the parent needs to rule on a cut (the cwd, then whether the
text holds a recursive `rm`, a `git push`, a wrapper). A fact not latched before
the cut counts as present, and a payload not read at all is denied whole. The
child applies the wrapper's pre-filter itself, so a large command holding neither
ends there.
Known residuals: an opaque script that commits and is followed by a push in the
same command is not predicted; `find -delete`, `git clean`, `rsync --delete` are
not `rm` and are not checked, nor are the run-time operands `xargs` and
`find -exec` hand an `rm`; a script read from a FILE (`bash x.sh`) is not read.
"""
import fnmatch
import json
import os
import re
import shutil
import subprocess
import sys
import time

CONFIG_REL = os.path.join(".claude", "bash-scope-guard.json")
HERE = os.path.dirname(os.path.realpath(__file__))
sys.path.insert(0, HERE)
sys.path.insert(1, os.path.join(HERE, "lib"))
try:
    import guard_deadline  # noqa: E402 — lib/guard_deadline.py beside this file
except ImportError:
    guard_deadline = None
GIT_TIMEOUT = 4
# The deadline child's relay (guard_deadline.supervise_fork's latch); None outside it.
LATCH = None


class Reasons(list):
    """A reason list that relays each deny reason to the deadline parent as it is found."""

    def append(self, r):
        super().append(r)
        if LATCH:
            LATCH("R " + r)

    def __iadd__(self, more):
        for r in more:
            self.append(r)
        return self
from dhx_shlex import (  # noqa: E402 — the module sits beside this file's real path
    ANYDIR, ASSIGN_RE, KEYWORDS, SCRATCH, SEPARATORS, UNKNOWN, VAR_RE, Env,
    split_segments, strip_heredocs, strip_prefix_words, words)


# ── config ──────────────────────────────────────────────────────────────────

def git(cwd, *args):
    try:
        r = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, timeout=GIT_TIMEOUT)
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


def rm_target_words(ws):
    """[(index, word)] for the targets of an `rm` word list (options skipped)."""
    out, opts = [], True
    for i, w in enumerate(ws[1:], 1):
        if opts and w == "--":
            opts = False
        elif not (opts and w.startswith("-") and len(w) > 1):
            out.append((i, w))
    return out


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
            if env.sourced:
                files = ", ".join(f"`{f}`" for f in dict.fromkeys(env.sourced))
                return (f"`rm -r {raw}`: ${name} is not assigned in this command or set in the environment, but the "
                        f"command sources {files}, which may set it; the hook does not read sourced files. If it is "
                        f"unset, this removes `/…`. Write it as {guard}: right whether or not the file sets it.")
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
    if SCRATCH in path.split("/"):
        # At or below the dir this command's `$(mktemp …)` made, wherever that sits: it is new.
        # A `..` that steps out of it normalised the marker away and is judged on its real base.
        return None
    if path == ANYDIR or path.startswith(ANYDIR + "/"):
        return (f"`rm -r {raw}` steps out of the directory a `$(mktemp …)` made, and where that directory "
                "sits does not resolve here (its fallbacks disagree, or a variable in it is not set), so the "
                "target cannot be checked against the scratch roots. Remove the mktemp dir itself, or use a literal path.")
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


def note_commit_verbs(ws, cwd, top, pend, branch, env=None):
    """`env` (inner commands): parse `git -C` with its variables, from its cwd."""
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
    gw = git_words(ws, env if env is not None else Env(cwd)) if ws else None
    if not gw:
        return
    gcwd, rest = gw
    if env is not None and not isinstance(gcwd, str):
        pend.opaque.append("a commit in a directory the hook cannot resolve")
        return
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

SOURCE_VERBS = ("source", ".")

class Configs:
    def __init__(self):
        self.cache = {}

    def __call__(self, d):
        if d not in self.cache:
            self.cache[d] = load_config(d)
        return self.cache[d]


def walk(cmd, cwd, cfg_for, pend_by_top):
    """Rules A/B/C over the top-level simple commands, in order. → (reasons, env)."""
    env = Env(cwd if cwd else UNKNOWN)
    reasons = Reasons()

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
        if ws[0] in SOURCE_VERBS and len(ws) > 1:
            env.sourced.append(ws[1])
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
    return reasons, env


# ── inner commands: $( ), bash -c, eval, xargs, find -exec … ────────────────
#
# The walk above sees only the top-level simple commands. Everything bash runs
# INSIDE something comes from the shared extractor and meets the same rules.

RECURSIVE_RM_TEXT = re.compile(r"(^|[^A-Za-z0-9_.-])rm([ \t]+[^;&|\s]+)*[ \t]+(-[A-Za-z]*[rR][A-Za-z]*|--recursive)(\s|$)", re.M)
PUSH_TEXT = re.compile(r"(^|[^A-Za-z0-9_.-])git([ \t]+[^;&|\s]+)*[ \t]+push(\s|$)", re.M)
NAME = r"[A-Za-z_][A-Za-z0-9_]*"
ASSIGN_LEAD = r"(?:^|[\s;&|(`'\"{])(?:(?:export|local|declare|readonly|typeset)(?:\s+-\w+)*\s+)?"
ASSIGNED_RE = re.compile(ASSIGN_LEAD + rf"({NAME})\+?=")
# An assignment whose whole value is a plain literal or a `$(mktemp …)`.
ASSIGNED_VALUE_RE = re.compile(
    ASSIGN_LEAD + rf"({NAME})="
    r"(\"\$\(\s*mktemp\b[^)]*\)\"|\$\(\s*mktemp\b[^)]*\)|\"[^\"$`\\]*\"|'[^']*'|[^\s;&|()<>\"'$`\\]*)(?=[\s;&|)'\"]|$)")
LOOP_RE = re.compile(rf"\b(?:for|select)\s+({NAME})\s+(?:in\b|;|do\b)")
READ_RE = re.compile(r"\bread\b((?:[ \t]+[^\s;&|)]+)+)")
# Sub-commands whose operands arrive at run time (`{}`, stdin lines).
RUNTIME_OPERANDS = ("xargs", "find -exec", "find -execdir", "find -ok", "find -okdir")


def extract(cmd):
    """{commands, opaque} from the shared extractor, or None.

    None — node or the CLI missing, a non-zero exit, unreadable output — leaves
    the guard judging the top level only, as it did before the extractor was wired
    in. Under the deadline parent the run is not timed here: the parent cuts the
    whole analysis and judges the cut (DEADLINE in the header). Without the
    parent (lib/guard_deadline.py missing) the old 2 s timeout stands.
    """
    cli = os.environ.get("DHX_SHELL_COMMANDS_CLI") or os.path.join(HERE, "lib", "shell-commands.js")
    node = shutil.which("node")
    if not node or not os.path.isfile(cli):
        return None
    try:
        r = subprocess.run([node, cli, "--json"], input=cmd, capture_output=True, text=True,
                           timeout=None if LATCH else 2)
        ex = json.loads(r.stdout) if r.returncode == 0 else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    return ex if isinstance(ex, dict) and isinstance(ex.get("commands"), list) else None


def via_label(via):
    shown = [v for v in via if v != "expanded"]
    return " in ".join("`$( )`" if v == "$()" else f"`{v}`" for v in reversed(shown)) or "a wrapper"


# DIRECTORY JOINS (brief 5): past this many candidate directories in one scope, a join leaves the scope's
# own and marks it, and an inner recursive rm or push there is denied unjudged (fail closed).
JOIN_CAP = 64


class Inner:
    """Shell state for the inner commands: the candidate cwds per shell scope, and variables.

    Directories: a scope may be in several directories (DIRECTORY JOINS: the extractor's `joins` say a
    scope may also be in the state a reading scope ended in); every inner command is judged in each.

    Variables: a name assigned once in the whole command keeps the walk's value
    (a literal, a mktemp, or UNKNOWN); a name assigned more than once, or only
    inside a body or substitution, is known only when every assignment is the
    same plain literal. Loop and `read` variables are loop variables wherever
    they occur. Order is not modelled: an inner command sees every assignment,
    and every file a `source` / `.` reads anywhere in the command (`commands`,
    the extractor's list, top level included).
    """
    def __init__(self, cmd, env, commands=(), joins=()):
        self.env = env
        self.cwd_of = {}
        self.joins = sorted(joins or (), key=lambda j: j.get("at", 0))
        self.next_join = 0
        self.over = set()
        count = {}
        for name in ASSIGNED_RE.findall(cmd):
            count[name] = count.get(name, 0) + 1
        plain = {}
        for name, val in ASSIGNED_VALUE_RE.findall(cmd):
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "'\"":
                val = val[1:-1]
            plain.setdefault(name, []).append(val)
        self.vars = {n: v for n, v in env.vars.items() if count.get(n, 0) <= 1}
        for name, n in count.items():
            if name in self.vars:
                continue
            vals = plain.get(name, [])
            self.vars[name] = env.expand(vals[0]) if len(vals) == n and len(set(vals)) == 1 else UNKNOWN
        self.loop_vars = set(env.loop_vars) | set(LOOP_RE.findall(cmd))
        self.sourced = list(env.sourced) + [
            ws[1] for ws in (c.get("words") or [] for c in commands) if len(ws) > 1 and ws[0] in SOURCE_VERBS]
        for m in READ_RE.finditer(cmd):
            self.loop_vars |= {w for w in m.group(1).split() if re.fullmatch(NAME, w)}

    def cwds(self, scope):
        """A scope's candidate cwds: its own `cd`s, else its parent's as they stood when the scope began."""
        if scope not in self.cwd_of:
            parent = scope.rsplit(".", 1)[0] if "." in scope else None
            self.cwd_of[scope] = self.cwds(parent) if parent else (self.env.base_cwd,)
        return self.cwd_of[scope]

    def advance(self, k):
        """Apply every join placed before command k (the extractor's `at`)."""
        while self.next_join < len(self.joins) and self.joins[self.next_join].get("at", 0) <= k:
            j = self.joins[self.next_join]
            self.next_join += 1
            sc = j.get("scope") or "0"
            own = self.cwds(sc)
            u = list(own)
            for f in j.get("from") or []:
                u += [d for d in self.cwds(f) if d not in u]
            if len(u) > JOIN_CAP:
                self.over.add(sc)
            else:
                self.cwd_of[sc] = tuple(u)

    def overflowed(self, scope):
        while True:
            if scope in self.over:
                return True
            if "." not in scope:
                return False
            scope = scope.rsplit(".", 1)[0]

    def env_at(self, d):
        e = Env(d)
        e.base_cwd, e.vars, e.loop_vars, e.sourced = self.env.base_cwd, self.vars, self.loop_vars, self.sourced
        return e

    def step(self, c):
        """Replay a `cd`; → [(Env, words)] (one per candidate cwd) for any other command, or None."""
        ws, scope = c.get("words") or [], c.get("scope") or "0"
        cands = self.cwds(scope)
        if ws and ws[0] in ("cd", "pushd"):
            tgt = ws[1] if len(ws) > 1 else "~"
            spliced = 1 in (c.get("subst") or []) or c.get("unresolvedAt") == 1
            new = []
            for d in cands:
                n = UNKNOWN if tgt == "-" or spliced else self.env_at(d).abspath(self.env_at(d).expand(tgt))
                if n not in new:
                    new.append(n)
            self.cwd_of[scope] = tuple(new)
            return None
        return [(self.env_at(d), ws) for d in cands]


def inner_commits(ex, cmd, env, cfg_for):
    """{top: Pending} for the commits the inner commands make (none → {}), in every candidate cwd."""
    seed = {}
    inner = Inner(cmd, env, (), ex.get("joins"))
    for k, c in enumerate(ex["commands"]):
        inner.advance(k)
        st = inner.step(c)
        if not st or not c.get("via"):
            continue
        for e, ws in st:
            if not ws or os.path.basename(ws[0]) not in ("git", "dhx-commit"):
                continue
            gw = git_words(ws, e)
            if gw and gw[1] and gw[1][0] == "push":
                continue
            cwd_here = gw[0] if gw else e.cwd
            if not isinstance(cwd_here, str):
                continue
            cfg, top = cfg_for(cwd_here)
            if cfg and "push_main" in cfg:
                pend = seed.get(top) or Pending()
                note_commit_verbs(ws, e.cwd, top, pend, cfg["push_main"].get("branch", "main"), env=e)
                if pend.paths or pend.index or pend.tracked or pend.untracked or pend.opaque:
                    seed[top] = pend
    return seed


def inner_rm(c, e, ws, cfg, top):
    """Rules A and B for one inner recursive `rm`."""
    reasons, where = [], f" (inside {via_label(c['via'])})"
    subst, unresolved = set(c.get("subst") or []), c.get("unresolvedAt")
    runtime = c["via"][-1] in RUNTIME_OPERANDS
    targets = rm_target_words(ws)
    if not runtime and ((unresolved is not None and unresolved >= len(ws)) or not targets):
        # An operand was spliced out whole: a substitution's output (or a file's).
        targets.append((len(ws), ""))
    for i, raw in targets:
        spliced = i in subst or i >= len(ws) or (i == unresolved and "$" not in raw)
        why = rule_a("$(…)" if spliced else raw, e)
        if why:
            reasons.append(why + where)
            continue
        # xargs / find -exec operands arrive at run time; like `find -delete`, they are a
        # stated residual of rule B. Literal operands are judged.
        if cfg and "recursive_rm" in cfg and not (runtime and raw == "{}"):
            why = rule_b(raw, e, cfg["recursive_rm"], top)
            if why:
                reasons.append(why + where)
    return reasons


def inner_one(c, e, ws, cfg_for, pend_by_top):
    """Rules A, B and C for one inner command in one candidate cwd → its reasons."""
    reasons = []
    rmt = rm_targets(ws)
    if rmt and rmt[0]:
        cfg, top = None, None
        try:
            cfg, top = cfg_for(e.cwd if isinstance(e.cwd, str) else e.base_cwd)
        except RuntimeError as err:
            reasons.append(str(err))
        return reasons + inner_rm(c, e, ws, cfg, top)
    gw = git_words(ws, e)
    if not (gw and gw[1] and gw[1][0] == "push"):
        return reasons
    where = f" (inside {via_label(c['via'])})"
    if gw[0] is UNKNOWN:
        return ["`git push` runs in a directory the hook cannot resolve; cannot check where it lands." + where]
    try:
        cfg, top = cfg_for(gw[0])
    except RuntimeError as err:
        return [str(err)]
    if cfg and "push_main" in cfg:
        why = rule_c(gw[1][1:], gw[0], cfg, top, pend_by_top.setdefault(top, Pending()))
        if why:
            reasons.append(why + where)
    return reasons


def inner_reasons(ex, cmd, env, cfg_for, pend_by_top):
    reasons = Reasons()
    inner = Inner(cmd, env, ex["commands"], ex.get("joins"))
    for k, c in enumerate(ex["commands"]):
        inner.advance(k)
        st = inner.step(c)
        if not st or not c.get("via"):
            continue
        found = []
        rmt = rm_targets(st[0][1])
        gw = git_words(st[0][1], st[0][0])
        if inner.overflowed(c.get("scope") or "0") and ((rmt and rmt[0]) or (gw and gw[1] and gw[1][0] == "push")):
            found.append("a recursive `rm` or a `git push` follows shell code whose possible directories are too many to "
                         f"judge one by one (inside {via_label(c['via'])}). Run the cd and the command as separate calls.")
        for e, ws in st:
            found += inner_one(c, e, ws, cfg_for, pend_by_top)
        for r in dict.fromkeys(found):
            reasons.append(r)
    # The extractor's step budget stopped it short: what it never reached is unjudged, as at a deadline cut.
    if any(o.get("reason") == STEP_BUDGET for o in ex.get("opaque") or []):
        reasons += overrun_text(RECURSIVE_RM_TEXT.search(cmd), PUSH_TEXT.search(cmd), WRAPPER_TEXT.search(cmd),
                                env.base_cwd, True, "its analysis passed the extractor's step budget on this input")
    # A body built at run time (`eval "$X"`, a head from a substitution) is never walked.
    # Rules B and C fail closed on what they cannot see; rule A fails open.
    for o in ex.get("opaque") or []:
        if o.get("reason") == STEP_BUDGET:
            continue
        text, label = o.get("text") or "", via_label(o.get("via") or [])
        try:
            cfg, _ = cfg_for(env.base_cwd)
        except RuntimeError as err:
            reasons.append(str(err))
            continue
        if cfg and "recursive_rm" in cfg and RECURSIVE_RM_TEXT.search(text):
            reasons.append(f"a recursive `rm` sits in a body built at run time ({label}), so its target cannot be checked "
                           "against the scratch roots. Run the rm as its own command with a literal path.")
        if cfg and "push_main" in cfg and PUSH_TEXT.search(text):
            reasons.append(f"a `git push` sits in a body built at run time ({label}), so the hook cannot see where it "
                           "lands. Run the push as its own command.")
    return reasons


def analyze(cmd, cwd):
    cfg_for = Configs()
    pend_by_top = {}
    reasons, env = walk(cmd, cwd, cfg_for, pend_by_top)
    if LATCH:
        LATCH(WALKED)
    ex = extract(cmd)
    if ex is None:
        return reasons
    seed = inner_commits(ex, cmd, env, cfg_for)
    if seed:
        # A commit made inside a wrapper lands before a later top-level push too:
        # walk again with it already pending.
        pend_by_top = seed
        reasons, env = walk(cmd, cwd, cfg_for, pend_by_top)
    return reasons + inner_reasons(ex, cmd, env, cfg_for, pend_by_top)


WALKED = "W"
STEP_BUDGET = "step budget"  # the reason on the extractor's opaque entry when its budget stops it
# A wrapper the extractor reads inside (or any word that may start one): over-approximated, read
# only on an input-caused cut.
WRAPPER_TEXT = re.compile(
    r"\$\(|`|[<>]\(|\$\{?(SHELL|BASH)\b|(^|[^A-Za-z0-9_.-])"
    r"(bash|sh|dash|zsh|ksh|mksh|busybox|eval|xargs|find|trap|env|exec|source|sudo|su|timeout|nohup|parallel)"
    r"($|[^A-Za-z0-9_.-])")


def judge(cmd, cwd):
    """analyze(), with an analyzer error classified: a deny when rule B or C could apply."""
    try:
        return analyze(cmd, cwd)
    except Exception as e:  # noqa: BLE001 — classify below
        if re.search(r"\bgit\b[^\n;&|]*\bpush\b", cmd) or re.search(r"\brm\s+-\S*[rR]", cmd):
            return [f"dhx-bash-scope-guard could not analyze this command ({type(e).__name__}: {e}); split it into simpler calls."]
        return []


def _child(cmd, cwd, latch):
    global LATCH
    LATCH = latch
    for r in judge(cmd, cwd):
        latch("F " + r)
    latch("F")


def push_main_configured(cwd):
    """rule C is opt-in: the payload directory's repo (or its main worktree) configures push_main."""
    global GIT_TIMEOUT
    _, verdict_at = guard_deadline.cutoffs()
    GIT_TIMEOUT = max(0.05, verdict_at - time.time() - 0.2)
    try:
        cfg, _ = load_config(cwd)
    except RuntimeError:
        return True  # an unreadable config fails closed, as rules B and C do
    return bool(cfg and "push_main" in cfg)


def overrun_reasons(cmd, cwd, walked, oc):
    """The deny an input-caused cut adds (DEADLINE in the header)."""
    return overrun_text(RECURSIVE_RM_TEXT.search(cmd), PUSH_TEXT.search(cmd), WRAPPER_TEXT.search(cmd),
                        cwd, walked, cut_text(oc))


def cut_text(oc):
    return f"its analysis ran out of time on this input ({oc.x:.1f} s of CPU in {oc.wall:.1f} s)"


def overrun_text(rm, push, wrapper, cwd, walked, why):
    unjudged = not walked or wrapper
    out = []
    if rm and unjudged:
        out.append(f"{why}, so a recursive `rm` that may run inside a wrapper was not checked. Run the rm as "
                   "its own command, or split the call.")
    if push and unjudged and push_main_configured(cwd):
        out.append(f"{why}, so a `git push` that may run inside a wrapper was not checked against push_main. "
                   "Run the push as its own command.")
    return out


def supervised(cmd, cwd):
    """judge() under the whole-guard deadline (DEADLINE in the header)."""
    oc = guard_deadline.supervise_fork(lambda latch: _child(cmd, cwd, latch), label="scope")
    found, final, walked, done = [], [], False, False
    for rec in oc.records:
        if rec == WALKED:
            walked = True
        elif rec.startswith("R "):
            found.append(rec[2:])
        elif rec == "F":
            done = True
        elif rec.startswith("F "):
            final.append(rec[2:])
    if oc.kind == "done":
        if done:
            return final
        # The child died without a verdict: an analyzer error, classified as judge() does.
        return found or judge_error(cmd)
    if oc.kind == "input":
        return found + overrun_reasons(cmd, cwd, walked, oc)
    return found


def _large_child(latch):
    """The size lane's watched run: parse here, latch the facts a cut needs, then judge (header)."""
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        latch("F")
        return
    cmd = (payload.get("tool_input") or {}).get("command") or ""
    if payload.get("tool_name", "Bash") != "Bash" or not cmd:
        latch("F")
        return
    cwd = payload.get("cwd") or os.getcwd()
    latch("P " + cwd)
    joined = cmd.replace("\\\n", "")  # the wrapper's pre-filter joins continuations first
    rm, push = RECURSIVE_RM_TEXT.search(joined), PUSH_TEXT.search(joined)
    latch(f"T rm {1 if rm else 0}")
    latch(f"T push {1 if push else 0}")
    if not rm and not push:
        latch("F")
        return
    latch(f"T wrapper {1 if WRAPPER_TEXT.search(cmd) else 0}")
    _child(cmd, cwd, latch)


def supervised_large(size):
    """The size lane (header): nothing about the payload is known here but what the child latched."""
    oc = guard_deadline.supervise_fork(_large_child, label="scope", size=size)
    found, final, walked, done, cwd, facts = [], [], False, False, None, {}
    for rec in oc.records:
        if rec == WALKED:
            walked = True
        elif rec.startswith("R "):
            found.append(rec[2:])
        elif rec == "F":
            done = True
        elif rec.startswith("F "):
            final.append(rec[2:])
        elif rec.startswith("P "):
            cwd = rec[2:]
        elif rec.startswith("T "):
            name, value = rec[2:].split(" ", 1)
            facts[name] = value == "1"
    if oc.kind == "done" and done:
        return final
    if cwd is None:
        return found + ["this command, over 512 KiB, was not read before the guard's deadline, so a recursive "
                        "`rm` or a `git push` in it was not checked. Split the call into smaller commands."]
    rm, push, wrapper = (facts.get(k, True) for k in ("rm", "push", "wrapper"))
    if oc.kind == "done":  # the child died without a verdict
        return found or (["dhx-bash-scope-guard could not analyze this command (the analysis ended without a "
                          "verdict); split it into simpler calls."] if rm or push else [])
    if oc.kind == "input":
        return found + overrun_text(rm, push, wrapper, cwd, walked, cut_text(oc))
    return found


def judge_error(cmd):
    if re.search(r"\bgit\b[^\n;&|]*\bpush\b", cmd) or re.search(r"\brm\s+-\S*[rR]", cmd):
        return ["dhx-bash-scope-guard could not analyze this command (the analysis ended without a verdict); "
                "split it into simpler calls."]
    return []


def size_arg(argv):
    """N from `--bytes N` (the wrapper's size lane), else None."""
    if len(argv) == 2 and argv[0] == "--bytes" and argv[1].isascii() and argv[1].isdigit():
        return int(argv[1])
    return None


def verdict(argv):
    """The deny reasons for the payload on stdin (the size lane passes --bytes and parses in its child)."""
    size = size_arg(argv)
    supervising = guard_deadline is not None and not os.environ.get("DHX_GUARD_SUPERVISED")
    if size is not None and supervising:
        return supervised_large(size)
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return []
    if payload.get("tool_name", "Bash") != "Bash":
        return []
    cmd = (payload.get("tool_input") or {}).get("command") or ""
    if not cmd:
        return []
    cwd = payload.get("cwd") or os.getcwd()
    return supervised(cmd, cwd) if supervising else judge(cmd, cwd)


def main():
    reasons = verdict(sys.argv[1:])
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
