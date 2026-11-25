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
     `scratch_dirs` (2026-11-15) lists repo-relative dirs (`["tmp"]`; paths, not
     fnmatch patterns: `src/tmp/x` is not under `tmp`) whose NAMED entries may go:
     a target strictly below `<top>/<d>`, lexically and by realpath (a symlink or
     `..` out of it is denied, a symlink entry pointing elsewhere too). The dir
     itself is denied (concurrent sessions share it), and so is a target word
     holding a glob, brace or extglob character, quoted or not (the words arrive
     dequoted). Absent or empty: the behaviour before it.

  C  (opt-in: `push_main`) A `git push` that lands on the protected branch and
     carries any path outside `allow_paths`. Commits the same command creates
     before the push are predicted from its `git add` / `git commit` /
     `dhx-commit` pathspecs, because the hook runs before any of them.

Which commands are judged: the top-level simple commands come from this file's
own walk (dhx_shlex), which tracks assignments, loop variables and the directory
state (CD MODEL below) in order. Every command bash runs INSIDE something (a `$( )` / backtick / `<( )`
substitution; a `bash -c` / `sh -c` / `eval` / `trap` / `env -S` / stdin-shell
body; an `xargs` or `find -exec` sub-command) comes from the shared extractor,
dhx/lib/shell-commands.js `--json` (one node spawn, after the wrapper's
pre-filter), and meets the same three rules. A commit made inside one counts
toward a later push. Inner commands replay the directory state per shell scope
and see the command's assignments without their order (class Inner). A scope
may be in several directories: the extractor's `joins` (brief 5, 2026-11-05) say
it may also be in the state a reading scope ended in (a pasted `cd` in an eval'd
value), and each command is judged in every candidate. A body built at run
time (`eval "$X"`) is not walked: under rule B or C a recursive rm or a
`git push` in its text is denied; rule A lets it through.
WRAPPER OPTIONS (2026-11-24, brief 2026-11-07-extractor-keeps-evals-double-dash-…). The walk strips five
wrappers, `command`, `builtin`, `nohup`, `exec` and `env`, and with each its own option words as bash and
coreutils read them: `command -p`, `exec -c` / `-l` / `-a NAME`, `env -i` / `-` / `-u NAME` / `--unset=NAME` and
env's `NAME=v` operands, then one `--` (`command -- rm -rf src` is judged as `rm -rf src`; env's `-` also right
after it, 2026-11-25). Any other option
word ends the strip and the command is judged from it (`command -v`, `env -C`: as before). A cd verb behind
`env` or `nohup` anywhere in the chain, with or without option words (`env cd`, `command -- env cd`, `nohup cd`),
is a program's cd, which cannot move this shell: it takes no step (a ruled departure from never-less-strict for the
shapes where bash runs the rest where the shell was before that cd, docs/decisions.md 2026-11-24, "A cd behind env
or nohup takes no step"). A cd verb reached past `command`, `builtin` or `exec` option words takes the step its form
without the option words takes (`builtin -- cd /tmp` moves as `builtin cd /tmp` does, Dirs.old included; past a
top-level `exec` bash runs nothing more unless `execfail` is set): a ruled departure from never-less-strict, so the
plain form's residuals (a cd in a pipe or in the background, a cd that fails, `execfail`) hold for these forms too
(docs/decisions.md 2026-11-24, "A cd past command / builtin / exec option words").
WRAPPED COMMANDS (2026-11-25, brief 2026-11-24-scope-guard-top-level-walk-misses-a-recursive-rm-behind-most-wrappers).
Every other wrapper (sudo, nice, timeout, setsid, `time -p`, `env -`, `env -v` … every one the shared extractor
unwraps, with its option words) is read from the extractor's top-level record (via [], `Tops`): the segment's own
words from where the record's words start are judged beside the walk's own reading, and the segment is refused if
either reading refuses (`sudo rm -rf src` is judged as `rm -rf src`; `timeout 5 rm -rf src` keeps its `-rf`). No
wrapper list is added here: `strip_wrappers` and the timeout arm stay the walk's own second reading, and every
other wrapper is the extractor's, except zsh's `noglob` / `nocorrect` (bash runs a command by that name: its
record is paired, never judged, unless the text defines the name). Pairing (`Tops`): records in order, each once; exact when the segment's words from
some position equal the record's (a word holding `$(` or a backtick stands for the spliced word); a record passed
over that itself ends in the matched words is the segment's own (its words expanded: `echo {a,b} rm -rf src`); a
segment holding a brace expansion or a `$` that matched nothing takes the next record when their words agree up to
that word (`sudo rm -rf src/{a,b}`, `sudo rm -rf $'src'`). A segment no record pairs is judged as before. Work:
only a command with a judged word (rm, git, dhx-commit, a cd verb) after another word of its simple command
(JUDGED_AFTER, a scan of the text; the name with its plain quotes and backslashes removed, a superset of bash's
reading, its last path component judged: `sudo \\rm`, `sudo r\\m`, `sudo 'rm'`, `sudo 'r'm`, `sudo '/bin/rm'`) pairs at all; the first
walk runs before the extractor, so such a command is
walked again with the records when one starts past a segment's first word with a judged word, and the walk is
latched as done to the deadline parent only after that; on an input-caused cut the same test counts as a wrapper
(`wrapper_text`), so a recursive rm there is refused unjudged. A cd verb a record shows behind a wrapper where the
walk's own word 0 is not a cd verb (`timeout 5 cd /tmp`, which the timeout arm reads as this shell's cd) is a
program's cd: bash runs it in a child (`timeout: failed to run command 'cd'`), so the model also keeps the
directories from before it, the step the live guard took staying a candidate beside them (never less strict: a
CDPATH or pushd-stack step the old model does not take may reach a repo), and Dirs.old keeps the pre-change
reading. A `time -p` prefix is no program (bash runs `time -p cd DIR` in this shell); the walk reads it as
before, taking no step for it (a stated residual, as on the pre-change guard; a bare `time cd DIR` steps). A record behind a word systemd-run is also judged from an
unknown directory (the unit runs in the service manager's directory unless an option names one), so a relative target
behind it is refused as unresolvable, under `-d` / `--same-dir` too (a stated over-refusal); a body behind it
(`systemd-run bash -c …`) is judged in the shell's directory only (a stated residual). Stated over-refusals: a record that
over-reads its wrapper refuses where bash runs no rm (`exec -x rm …`, `env X=1 -- rm …`, `sudo -l rm …`). Stated
residuals: a pairing that takes another segment's record, when the segment's own record differs inside the matched
words or when the walk reads a line no record stands for as a segment (a `<<\\EOF` heredoc body line): an
over-refusal or a missed wrapped rm, never a lost one; a wrapped command name in quotes or with a backslash inside it
(`sudo 'rm' …`, `sudo r\\m …`) when nothing else in the text passes the wrapper's pre-filter, which skips the command
(the bare `'rm' …` too); and a name spelled through an expansion: ANSI-C or locale quoting (`sudo $'rm' …`, `sudo
$"rm" …`) or a brace (`sudo r{m,} …`), the bare forms allowed too.

CD MODEL (2026-11-06, brief 2026-11-05-scope-guard-cd-model-…). Both walks keep,
per shell scope, candidate cwds, candidate OLDPWDs and the pushd stack (one
candidate tuple per level, 64 levels exact; empty at the start, each Bash call
being a fresh shell; OLDPWD unknown or the hook environment's), moved by
`dirs_step` as bash moves them: `cd -` (also `cd -- -`, `-P -`, an expanded `-`,
`pushd -`) to OLDPWD; `pushd DIR`, a bare `pushd` swap, `pushd ±N`, `popd`,
`popd ±N`, `-n` (a `pushd -n` word resolved where it is popped), `dirs -c` (one
option per word, as bash parses them); a relative OLDPWD resolves from the cwd; an
invalid option, an empty operand, too many arguments or an empty stack leave the
shell where it is. A relative target not starting `./` / `../` searches CDPATH as
bash does (the hook environment's, the command's own assignment, and the
directories of the extractor's flow-blind `cdpath` table; its unknown entry only
when the text writes CDPATH, as it also stands for any run-time body; an unknown
entry is UNKNOWN): each value on its own (a table directory no value holds is a
value of one entry), in order, the candidates up to and including the first that
is a directory now — never one list made of every value, where a value no longer
set would hide the target the live one finds (close review 1). OLDPWD, HOME and CDPATH
written anywhere in the text (a literal, an append, `${NAME:=v}`, element zero of
an array, a value holding references, expanded with every value the environment and the text
give them, a reference to the name being written reading its earlier value one
level deep; UNKNOWN for `read` and its kin) send `cd -`, `cd` / `cd ~…` and a
relative cd there too, flow-blind. The facts come from the command with its
heredoc bodies decided one by one: a body is removed when its own command is a
known data consumer (HEREDOC_DATA: git, gh, dhx-commit, cat, tee …), nothing on
its line may read shell code, nothing pipes after it, and it has a quoted
delimiter or no `$( )` / backtick for bash to run (a commit message);
every other body is kept, after the text and parsed apart from it (a consumer
the text defines as a function is code; a delimiter that runs on, as `<<E"X"`,
keeps every body in place; a `<<` inside a quoted string, a comment or an
arithmetic `(( ))` of the outer text opens nothing; a heredoc opened on a
continued line is code), plus each command the extractor read inside something, and
from every write site in it, quoted or not (a quoted string may be code): an
assignment, its value read at the site as a shell word, up to its first quote
or metacharacter, with `\\$` unescaped, and with every escape removed and an
escaped separator ending it (an eval'd or `bash -c` body); `$'…'` is
read as bash reads it (ANSI-C: a backslash escapes a quote) in every scan; `read`, `mapfile`, `printf -v`, `for`, a nameref at a command
start outside quoted strings and comments (inside a quoted body, through the
extractor's record of it; a `for` / `select` header also on the raw text, the
others also on the text with quote characters removed), all unknown; `unset`, empty. An unquoted assignment is dropped only when it sets the
environment of a program on a short allowlist (PRIVATE_HEADS: node, npm, python,
pytest, cargo, go, make, git, gh, jq, curl …; no package runner) named by a plain literal word the
text does not define as a function or alias: a prefix assignment leading a
command (breaks `; & | newline`) before it, or an operand of `env` (when the
text does not define env) before it.
Before anything else (a cd verb, a builtin, a function, a shell, a wrapper, a
quoted or expanded word, a value holding a backtick, `${` or `$(`) it is kept. A cd with no candidate that is a directory now,
or a popd or swap whose target may be missing, keeps OLDPWD and the stack as they
were beside the new ones; its own cwd is taken as run (stated residual). The model's lists are unioned per component at a join. The
scope is marked, and a recursive `rm` or `git push` there denied unjudged, when a
list passes 64, after a DIRSTACK write before a stack-reading popd / pushd, or
when a written value cannot be expanded within bounds (a chain past 8, 64 candidates, 512 steps), when one
name's written values pass 256 KB (VALUE_WORK), when the model's work for
the call passes MODEL_WORK (20,000 candidates and steps), or when the model
raises. `Dirs.old` keeps the directories the pre-change model gives the scope (its
own cd step, its own join cap), judged beside the model's and never feeding it.
TWO PASSES (analyze): the first runs the pre-change analysis alone (Dirs.old, no
cd model, no write facts), its reasons relayed to the deadline parent as found;
the second runs with the cd model, and is skipped when neither the text nor the
extractor's commands hold a cd verb. A cut or an error in the second can never lose
a reason of the first (on an input whose first pass takes most of the deadline,
the second's own reasons may be cut), so nothing the pre-change guard rejected is accepted. Stated over-rejections: a `bash -c` child
inherits the parent's stack (bash starts it empty); the per-component lists lose
the pairing of a cwd with its OLDPWD; the writes are read order-blind, and a
mention of one in a message or a comment is read as a write; the
fail-closed marks above (64 CDPATH entries none of which holds the target
already pass the cap; 65 cds to directories missing now each keep the cwd they
leave as an OLDPWD and pass it). Stated residuals: a piped or backgrounded cd at top level
moves the state (filed); an unknown directory (`cd "$(…)"`, `printf -v CDPATH`,
`read HOME`) is judged with the session directory's config (filed); a chain of self-appends (`D=$D/a; D=$D/b`) is read one
level deep; cd words and code the model does not read, as at HEAD (`~-`,
`$OLDPWD`, `${DIRSTACK[n]}`, `$PWD`; a popd in a loop or function body;
`cdable_vars`; `~user`; a write made from run-time text, as `eval "$X"`) are
filed.
presteer-evidence: reports/2026-11-06-presteer-scope-guard-cd-stack-evidence/presteer-release-1.json

Config discovery: the repo of each directory a command may run in (CD MODEL, and
`git -C`, falling back to stdin `.cwd` for an unknown one); for a linked worktree
that lacks the file, the main worktree's copy.

Rules B and C fail CLOSED (an analyzer error is a deny). Rule A fails OPEN.
A missing node or CLI, a non-zero exit or bad output leave the top-level verdicts
alone, as before the extractor was wired in.

DEADLINE (2026-10-15, decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)"
item 2). The whole analysis runs as a watched child of lib/guard_deadline.py,
cut at 3.5 s after the wrapper's first line. Every deny reason is relayed to
the parent the moment the analysis finds it, so a cut never loses one. On a cut
the INPUT caused (as guard_deadline.classify rules it), the guard also denies,
unjudged, a recursive `rm` in a command holding a wrapper (`$( )`, backticks,
`bash -c`, `eval`, `xargs`, `find -exec`, `trap`, a stdin shell …; a judged command after another word, read
from a top-level record (WRAPPED COMMANDS); or any recursive `rm` when the top-level walk itself was cut) in every repo, and such a `git push` only where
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
import bisect
import functools
import json
import shlex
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


# Characters that make bash turn one rm word into other paths: a glob (`*`, `?`, `[`), a brace
# expansion (`tmp/{,}` is `tmp/` itself), an extglob opener. The words reach rule B dequoted, so a
# quoted `'tmp/a*b'` cannot be told from an unquoted one: both are denied.
EXPANDS_RE = re.compile(r"[*?\[{]|[+@!]\(")


def scratch_dirs(cfg):
    """The configured in-repo scratch dirs, normalised and repo-relative ("tmp"). An entry that is
    not a relative path strictly inside the repo (absolute, "", ".", "..", "../x") is ignored."""
    out = []
    for d in cfg.get("scratch_dirs") or []:
        if not isinstance(d, str) or not d or d.startswith("/"):
            continue
        n = os.path.normpath(d)
        if n in (".", "..") or n.startswith("../"):
            continue
        out.append(n)
    return out


def scratch_dir_verdict(raw, val, path, env, top, d):
    """Rule B for a target inside the repo against one scratch dir d: None (allow), a deny
    reason, or False (the target is not at or below d)."""
    base = os.path.normpath(os.path.join(top, d))
    if path == base:
        return (f"`rm -r {raw}` resolves to {path}, the repo's scratch dir {d}/ itself, which concurrent "
                f"sessions share. Remove only the named entry you created ({d}/<name>).")
    if not path.startswith(base + "/"):
        return False
    if EXPANDS_RE.search(val):
        return (f"`rm -r {raw}`: a glob or brace expansion under the scratch dir {d}/ can match entries other "
                "sessions created. List the entries first, then remove each one you made by its literal name.")
    # The physical paths decide: a symlink (the entry itself, or a dir on the way) or a `..` that
    # leaves the scratch dir is denied. realpath resolves each symlink before the `..` after it, as
    # the kernel does, so it reads the joined path before normalisation.
    real = os.path.realpath(val if val.startswith("/") else os.path.join(env.cwd, val))
    if real.startswith(os.path.realpath(base).rstrip("/") + "/"):
        return None
    return (f"`rm -r {raw}` names an entry of the scratch dir {d}/ but resolves to {real}, outside it (a symlink "
            "or `..` leaves it). To drop a symlink entry itself, use `rm` without -r.")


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
        dirs = scratch_dirs(cfg)
        for d in dirs:
            why = scratch_dir_verdict(raw, val, path, env, top, d)
            if why is not False:
                return why
        where = (f" or a named entry under a scratch dir ({', '.join(d + '/' for d in dirs)}), where scratch belongs"
                 if dirs else "")
        return (f"`rm -r {raw}` resolves to {path}, inside the repo and not a build artifact "
                f"({', '.join(names) or 'none configured'}){where}. Deleting tracked or working files is the operator's to run.")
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


# ── the cd model ────────────────────────────────────────────────────────────

# DIRECTORY JOINS (brief 5): past this many candidate directories in one scope, a join leaves the scope's
# own and marks it, and an inner recursive rm or push there is denied unjudged (fail closed). The cd model
# bounds every list it builds the same way.
JOIN_CAP = 64
DIR_VERBS = ("cd", "pushd", "popd", "dirs")
NOSTACK = None  # in a stack level: the stack may end above it (stacks of different depths, joined)
CD_OPT = re.compile(r"-[LPe@]+")
STACK_IX = re.compile(r"[+-][0-9]+")


class Rel:
    """A `pushd -n` operand as written: bash keeps it unresolved and resolves it where it is popped."""
    __slots__ = ("word",)

    def __init__(self, word):
        self.word = word

    def __eq__(self, other):
        return isinstance(other, Rel) and other.word == self.word

    def __hash__(self):
        return hash(("Rel", self.word))


def _merge(*seqs):
    """The sequences' items in order, each once (linear: every item is hashable)."""
    return tuple(dict.fromkeys(x for seq in seqs for x in seq))


def _abs(d, v):
    """Env.abspath of the expanded word v from cwd d."""
    if not isinstance(v, str):
        return UNKNOWN
    if v.startswith("/"):
        return os.path.normpath(v)
    if not isinstance(d, str):
        return UNKNOWN
    return os.path.normpath(os.path.join(d, v))


STACK_DEPTH = 64  # levels kept exact; deeper ones fold into one level that may not exist


MANY = ("many",)  # a folded stack level with more candidates than JOIN_CAP: reading it raises Unmodelled


def _bounded(stack):
    """A stack kept to STACK_DEPTH levels: the levels past it fold into the last, which may not exist; a fold
    past JOIN_CAP candidates becomes MANY (only a popd or rotation that reaches it marks the scope)."""
    if len(stack) <= STACK_DEPTH:
        return tuple(stack)
    tail = _merge(*stack[STACK_DEPTH - 1:], (NOSTACK,))
    return tuple(stack[:STACK_DEPTH - 1]) + ((MANY, NOSTACK) if len(tail) > JOIN_CAP else tail,)


def _stack_union(a, b):
    """Two stacks as one, level by level; a level only one of them has may not exist (NOSTACK)."""
    pad = (NOSTACK,)
    return _bounded([_merge(a[i] if i < len(a) else pad, b[i] if i < len(b) else pad) for i in range(max(len(a), len(b)))])


class Dirs:
    """One shell scope's directory state (CD MODEL in the header). The model: candidate cwds, candidate
    OLDPWDs (where `cd -` goes; UNKNOWN until a cd in this command sets it) and the pushd stack below the
    cwd, top first, one candidate tuple per level (empty at the start: each Bash call is a fresh shell).
    `old`: the directories the pre-change guard's model gives this scope, moved by its own rules and judged
    beside the model's, never feeding it (so nothing the old guard rejected is accepted)."""
    __slots__ = ("cwds", "prevs", "stack", "old")

    def __init__(self, cwds, prevs=None, stack=(), old=None):
        # Before any cd here, OLDPWD is the shell's inherited one: unknown, or the hook environment's.
        if prevs is None:
            env_old = os.environ.get("OLDPWD", "")
            prevs = (UNKNOWN, env_old) if env_old else (UNKNOWN,)  # a relative one resolves where `cd -` runs
        self.cwds, self.prevs, self.stack = tuple(cwds), tuple(prevs), tuple(stack)
        self.old = self.cwds if old is None else tuple(old)

    def judged(self):
        """Every directory a command in this scope is judged in: the old model's first, then the model's."""
        return _merge(self.old, self.cwds)

    def too_many(self):
        return any(len(x) > JOIN_CAP for x in (self.cwds, self.prevs, *self.stack))


def cd_word(env, raw, cmd):
    """A cd / pushd / popd word expanded: Env.expand, with `~` read from this command's HOME when it writes one
    (_sites: a prefix `HOME=v make` the walk records lasts for that command only and is not read)."""
    if raw == "~" or raw.startswith("~/"):
        if "HOME" in env.vars and written(cmd, "HOME"):
            h = env.vars["HOME"]
            return h + raw[1:] if isinstance(h, str) else UNKNOWN
    return env.expand(raw)


class Ref(str):
    """A written value holding references: expanded where the cd model reads it, once per value the environment
    or the text gives each reference (flow-blind: `D=R; OLDPWD=$D; D=X` reaches R)."""


class Unmodelled(Exception):
    """A written value the cd model cannot expand within its bounds (a cycle, a chain past EXPAND_DEPTH, more
    than JOIN_CAP candidates, more than EXPAND_WORK steps): the scope is marked and a recursive rm or push
    there is denied unjudged (safe_step), never judged in a guessed directory."""


EXPAND_DEPTH, EXPAND_WORK = 8, 512
# The cd model's work per analysis (candidate directories built, references expanded): past it every further
# step raises Unmodelled, so the model can never spend the guard's deadline before the old lane's verdicts.
MODEL_WORK = 20000
WORK = [0]


def charge(n=1):
    WORK[0] += n
    if WORK[0] > MODEL_WORK:
        raise Unmodelled("work")
REF_PART = re.compile(r"(\$\{?[A-Za-z_][A-Za-z0-9_]*\}?)")


def expand_all(env, v, cmd, seen=(), work=None):
    """The candidates one written value gives (str | UNKNOWN): a Ref expanded with the environment, and with
    every reference in it replaced by each value the environment or the text gives that name, through chains
    of references. Raises Unmodelled past the bounds (Unmodelled's docstring)."""
    if not isinstance(v, Ref):
        return (v,)
    work = work if work is not None else [0]
    raw = v.strip('"')
    # A `${NAME<modifier>}` form the split below cannot read is expanded by Env.expand (its own rules).
    out = [env.expand(raw)] if re.search(r"\$\{[A-Za-z_][A-Za-z0-9_]*[^A-Za-z0-9_}]", raw) else []
    combos = [""]
    for part in REF_PART.split(raw):
        m = re.fullmatch(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", part)
        if not m:
            combos = [c + part if isinstance(c, str) else c for c in combos]
            continue
        name = m.group(1)
        work[0] += 1
        charge()
        if len(seen) >= EXPAND_DEPTH or work[0] > EXPAND_WORK:
            raise Unmodelled(name)
        cands = []
        val = env.lookup(name)
        if val is not None:
            cands.append(val if isinstance(val, str) else UNKNOWN)
        if name in seen:
            # A reference to a name being expanded (`X="$X:/y"`) reads its value before this write: the hook
            # environment's ("" when unset), or each plain literal the text gives it (one level; a chain of such
            # appends beyond that is a stated residual). The walk's value for it is this write's own result.
            cands = [os.environ.get(name, "")] + [w for w in written(cmd, name) if not isinstance(w, Ref)]
        else:
            for w in written(cmd, name):
                cands += expand_all(env, w, cmd, seen + (name,), work)
        cands = _merge(cands) or (UNKNOWN,)
        combos = list(_merge(c + x if isinstance(c, str) and isinstance(x, str) else UNKNOWN
                             for c in combos for x in cands))
        if len(combos) > JOIN_CAP:
            raise Unmodelled(name)
    return _merge(x if isinstance(x, str) else UNKNOWN for x in out + combos)


# An assignment value holding a reference (re.compile caches it; ASSIGN_LEAD is below).
REF_VALUE = r"=(\"?[^\s;&|()<>\"'`$]*\$\{?[A-Za-z_][A-Za-z0-9_]*\}?[^\s;&|()<>\"'`]*\"?)(?=[\s;&|)]|$)"
# An index bash may evaluate to zero: anything but a plain non-zero integer.
INDEX = r"\[([^\]]*)\]"
WORD_VALUE = r"('[^']*'|\"[^\"`\\]*\"|[^\s;&|()<>'\"`\\]*)"


# A command that writes a name other than by assignment, at a command start outside quoted strings (one inside a
# quoted body, as `eval "read HOME"`, counts through the extractor's record of that command, in facts_text):
# `unset` empties it; read / mapfile / readarray / getopts / printf -v / for / select / a nameref leave it unknown.
CMD_START = (r"(?:^|[;&|(`{\n])[ \t]*(?:(?:then|do|else|elif|if|while|until|!|time(?:[ \t]+-p)?|command|builtin"
             r"|[0-9]*(?:>>|<>|>&|<&|>\||<|>)[ \t]*[^\s;&|<>]+)[ \t]+)*")  # one parse per redirection: linear
OTHER_WRITE = CMD_START + (r"(unset|read|mapfile|readarray|getopts|(?:declare|local|typeset)\s+-[A-Za-z]*n[A-Za-z]*)\b"
                           r"[^;&|\n`(){}]{0,512}?(?<![$\w{-])@NAME@\b|" + CMD_START + r"(for|select)\s+@NAME@\b|"
                           + CMD_START + r"(printf)\s+-v\s*@NAME@\b")




def _defaults(cmd, name):
    """The values `${name:=v}` / `${name=v}` assign (when the name is unset, or empty for `:=`)."""
    return re.findall(r"\$\{" + name + r":?=([^}]*)\}", cmd)


def _other_writes(cmd, name):
    """The verbs of the text's non-assignment writes to `name` (OTHER_WRITE)."""
    found = ["".join(g) for g in re.findall(OTHER_WRITE.replace("@NAME@", name), _blank_quotes(cmd), re.M)]
    # A quoted name operand (`unset "OLDPWD"`, `printf -v 'DIRSTACK[1]'`): the non-loop forms on quote-free text.
    found += ["".join(g) for g in re.findall(OTHER_FLAT.replace("@NAME@", name), _flat_quotes(cmd), re.M)]
    # A loop header in a quoted body has no extractor record: matched on the raw text, needing `in`, `do` or `;`.
    return found + ["for" for _ in re.finditer(FOR_RAW.replace("@NAME@", name), cmd)]


# OTHER_WRITE without its loop branch (a quoted `for` word in prose would read as a loop once quotes go).
OTHER_FLAT = ("|" + CMD_START).join(part for part in OTHER_WRITE.split("|" + CMD_START)
                                    if not part.startswith("(for|select)"))


@functools.lru_cache(maxsize=16)
def _flat_quotes(text):
    """The text with quote characters and backslashes removed (a quoted name reads as the name)."""
    return re.sub(r"['\"\\]", "", text)


FOR_RAW = r"(?:^|[;&|(`{\n'\"])[ \t]*(?:for|select)[ \t]+@NAME@(?:[ \t]+(?:in|do)\b|[ \t]*;)"


@functools.lru_cache(maxsize=16)
def _blank_quotes(text):
    """The text with the inside of every quoted string, and every comment (a `#` starting a word), blanked, same
    length (OTHER_WRITE reads it: a spurious unknown write would refuse every later push, a missed one only leaves
    the known directories)."""
    return _bq_scan(text)[0]


BQ_START = (None, True, (), 0, "")


def _bq_scan(text, state=BQ_START):
    """_blank_quotes, resumable: (blanked text, the scan state after it), so _heredoc_facts can carry the quote
    state across the outer lines alone (a heredoc body's quotes pair only inside it)."""
    q, start, parens, braces, prev = state
    parens, out, i, prev2 = list(parens), [], 0, ""
    while i < len(text):
        ch = text[i]
        if ch == "\x00":  # a heredoc body appended by facts_text: parsed apart
            q, start, parens, braces = None, True, [], 0
            out.append(ch); prev = ch; i += 1; continue
        if q is None:
            if ch == "\\":
                out.append(text[i:i + 2]); prev = text[i + 1:i + 2] or ch; i += 2; start = False; continue
            if text.startswith("${", i):
                braces += 1
            elif ch == "}" and braces:
                braces -= 1
            if ch == "#" and start and not braces:  # a comment: an apostrophe in it opens no string
                j = text.find("\n", i)
                j = len(text) if j < 0 else j
                out.append(" " * (j - i)); prev = " "; i = j; continue
            if ch in "'\"":
                q = "a" if ch == "'" and prev == "$" and prev2 not in ("$", "\\") else ch  # `$'…'` (not `$$'`)
            out.append(ch)
            if ch == "(":
                parens.append(prev in ("$", "<", ">"))  # a substitution's paren
            start = ch in " \t\n;&|(" or ch == ")" and not (parens.pop() if parens else False)
        elif ch == (q if q != "a" else "'"):
            q, start = None, False
            out.append(ch)
        elif q in '"a' and ch == "\\":
            out.append("  "[:len(text[i:i + 2])]); prev = text[i + 1:i + 2] or ch; i += 2; continue
        else:
            out.append("\n" if ch == "\n" else " ")
        prev2, prev = prev, ch
        i += 1
    return "".join(out), (q, start, tuple(parens), braces, prev)


def _maybe_zero(ix):
    """Whether an array index may be element zero (bash evaluates it arithmetically)."""
    return not re.fullmatch(r"\s*\+?0*[1-9][0-9]*\s*", ix)


def _unquote(v):
    return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v


# A prefix assignment (`NAME=v prog`) or an operand of `env` (`env NAME=v prog`) is the program's environment,
# not this shell's. It is dropped only when that program is a plain literal word naming one of these, which do not
# hand their environment to a shell the guard models; before anything else (a cd verb, a builtin, a function, a
# shell, a wrapper such as nice or timeout, a quoted or expanded word, a value holding a backtick, `${` or `$(`)
# it is kept.
PRIVATE_HEADS = frozenset("node nodejs python python3 pytest pip pip3 cargo rustc go make cmake git gh jq curl wget "
                          "claude".split())  # no package runner (npx, uvx, npm exec …): those run any program
SEG_BREAK = re.compile(r"[;&|\n]")  # the drop's command breaks; a `(` `{` or backtick merges (fail-closed)
RESERVED_RUN = re.compile(r"[ \t]*(?:(?:if|then|elif|else|do|while|until|!|time(?:[ \t]+-p)?)[ \t]+)*")
ENV_RUN = re.compile(r"env(?:[ \t]+(?:-i|--ignore-environment|-u[ \t]*[A-Za-z_][A-Za-z0-9_]*|--))*(?=[ \t])")
LEAD_ASSIGN = re.compile(r"[ \t]*([A-Za-z_][A-Za-z0-9_]*(?:\[[^\]\n]*\])?\+?=)")
PRIVATE_HEAD = re.compile(r"[ \t]+([A-Za-z0-9_./+-]+)(?=[ \t\n;&|)]|$)")
ESC_VALUE = re.compile(r"(?:\\[^;&|\s]|[^\s;&|<>()'\"`\\])*")  # escapes kept for unescaping; an escaped separator ends it
INNER_VALUE = re.compile(r"[^\s;&|<>()'\"`]*")
VALUE_WORD = re.compile(r"(?:(?<![$\\])\$'(?:\\[\s\S]|[^'\\])*'|'[^']*'|\$?\"(?:\\[\s\S]|[^\"\\])*\"|\\[\s\S]|[^\s;&|<>()'\"])*")
VALUE_SPAN = 4096  # a value is read at most this far (PATH_MAX)
VALUE_WORK = 262144  # characters of value read for one name in one text; past it the facts are unmodelled


@functools.lru_cache(maxsize=16)
def _ansi_at(text, i):
    """Whether the quote at text[i] opens an ANSI-C `$'…'`: a `$` before it that is itself neither `$$` nor
    escaped (`$$'x'` is the PID then a plain string)."""
    return i > 0 and text[i - 1] == "$" and not (i > 1 and text[i - 2] in "$\\")


def _break_blank(text):
    """The text with every quoted string (newlines too) and every escaped character blanked, same length: what
    is left of `; & | newline` are command breaks (SEG_BREAK). A break inside a `$( )` or backtick only starts a
    segment there whose head is not an assignment, and `( ) { }` never break: a misread merges commands, and a
    merged command keeps its assignments (fail-closed)."""
    out, i, q, n, braces = [], 0, None, len(text), 0
    while i < n:
        ch = text[i]
        if ch == "\x00":  # a heredoc body appended by facts_text: parsed apart
            q, braces = None, 0
            out.append(ch); i += 1; continue
        if q is None:
            if ch == "\\":
                out.append("  "[:len(text[i:i + 2])]); i += 2; continue
            if text.startswith("${", i):
                braces += 1
            elif ch == "}" and braces:
                braces -= 1
            if ch in "'\"":
                q = "a" if ch == "'" and _ansi_at(text, i) else ch  # `$'…'`: escapes inside (ANSI-C)
            out.append(" " if braces and ch in ";&|\n" else ch)  # no break inside `${…}`
        elif ch == (q if q != "a" else "'"):
            q = None
            out.append(ch)
        elif q in '"a' and ch == "\\":
            out.append("  "[:len(text[i:i + 2])]); i += 2; continue
        else:
            out.append(" ")
        i += 1
    return "".join(out)


@functools.lru_cache(maxsize=16)
def _defined(cmd):
    """The names the text defines as functions (`f() …`, `f ( ) …`, `function f`) or aliases (`alias f=…`): a
    prefix assignment before one reaches this shell."""
    flat = re.sub(r"['\"\\]", "", cmd)  # a definition in a quoted eval body or a re-quoted record counts too
    names = []
    for m in re.finditer(r"[ \t]*\([ \t]*\)", flat):  # each `()`, then the name before it (bounded: linear)
        n = re.search(r"([^\s;&|()<>$`=]+)$", flat[max(0, m.start() - 256):m.start()])
        if n:
            names.append(n.group(1))
    return frozenset(names + re.findall(r"(?:^|[^\w.:-])function[ \t]+([^\s;&|()<>$`=]+)", flat)
                     + re.findall(r"(?:^|[^\w.:-])alias[ \t]+(?:-p[ \t]+)?([^\s;&|()<>$`=]+)=", flat))


def _segment(cmd, s0, s1, memo):
    """The simple command cmd[s0:s1] (memoised): the start positions of its assignments that only set the
    environment of a PRIVATE_HEADS program (its leading run, or `env`'s operands), else ()."""
    if s0 not in memo:
        at = RESERVED_RUN.match(cmd, s0, s1).end()
        e = ENV_RUN.match(cmd, at, s1) if "env" not in _defined(cmd) else None
        at, starts = e.end() if e else at, []
        while len(starts) <= 64:
            m = LEAD_ASSIGN.match(cmd, at, s1)
            if not m:
                break
            starts.append(m.start(1))
            v = VALUE_WORD.match(cmd, m.end(), min(s1, m.end() + VALUE_SPAN)).group(0)
            if "`" in v or "${" in v or "$(" in v:  # its real end may lie past a space: no drop (fail-closed)
                starts = [None] * 65
                break
            at = m.end() + len(v)
        h = PRIVATE_HEAD.match(cmd, at, s1)
        ok = starts and len(starts) <= 64 and h and os.path.basename(h.group(1)) in PRIVATE_HEADS \
            and h.group(1) not in _defined(cmd)
        memo[s0] = tuple(starts) if ok else ()
    return memo[s0]


def _sites(cmd, name):
    """Each assignment of `name` the shell may make, as (index or None, append?, raw value, compound?), found
    anywhere in the text, quoted or not (a quoted string may be code: a mention in a message or a comment is read
    as a write too, a stated over-rejection). A value is read as one shell word, and also up to the first quote
    or metacharacter when that differs (a write inside a quoted body ends there). An unquoted one that only sets
    a PRIVATE_HEADS program's environment (_segment) is skipped. May raise Unmodelled past VALUE_WORK."""
    blank = _break_blank(cmd)
    breaks = [m.start() for m in SEG_BREAK.finditer(blank)]
    out, memo, work = [], {}, 0
    word_end = inner_end = -1  # where the previous site's value ends: a site inside it ends there too
    for m in re.finditer(ASSIGN_LEAD + r"(?P<a>" + name + r"(?:\[(?P<ix>[^\]]*)\])?(?P<plus>\+?)=)", cmd):
        start, at = m.start("a"), m.end("a")
        if cmd[at:at + 1] == "(":
            close = cmd.find(")", at)
            value, compound = cmd[at + 1:len(cmd) if close < 0 else close], True
        elif at < word_end:
            value, compound = cmd[at:word_end], False
        else:
            value, compound = VALUE_WORD.match(cmd, at, at + VALUE_SPAN).group(0), False
            word_end = at + len(value)
        if blank[start] == cmd[start]:  # outside quotes and escapes
            k = bisect.bisect_right(breaks, start)
            s0 = breaks[k - 1] + 1 if k else 0
            if start in _segment(cmd, s0, breaks[k] if k < len(breaks) else len(cmd), memo):
                continue  # a PRIVATE_HEADS program's environment
        if at < inner_end:
            inner = cmd[at:inner_end]
        else:
            inner = INNER_VALUE.match(cmd, at, at + VALUE_SPAN).group(0)
            inner_end = at + len(inner)
        work += len(value) + len(inner)
        if work > VALUE_WORK:
            raise Unmodelled(name)
        if not compound and "\\" in cmd[at:at + VALUE_SPAN]:  # an eval'd or `bash -c` body: `HOME=\"R\"`, `HOME=R\;`
            esc = re.sub(r"\\(.)", r"\1", ESC_VALUE.match(cmd, at, at + VALUE_SPAN).group(0))
            work += len(esc)
            if esc and esc != value:
                out.append((m.group("ix"), bool(m.group("plus")), esc, False))
        if not compound and "\\$" in value:  # `eval "OLDPWD=\$H"`: the eval'd body reads `$H` (first: a Ref
            out.append((m.group("ix"), bool(m.group("plus")), value.replace("\\$", "$"), False))  # beats its twin)
        out.append((m.group("ix"), bool(m.group("plus")), value, compound))
        if not compound and inner and inner != value:
            out.append((m.group("ix"), bool(m.group("plus")), inner, False))
    return out


def _value(v):
    """A written value: a literal (quotes removed), a Ref (holds a reference), or UNKNOWN (a substitution)."""
    # `$'…'` (ANSI-C: `\\'` is a quote) read as its contents, re-escaped for the unquoting below; `$"…"` as "…".
    v = re.sub(r"\$'((?:\\[\s\S]|[^'\\])*)'", lambda m: re.sub(r"([\\'\"$`])", r"\\\1",
                                                        re.sub(r"\\([\s\S])", r"\1", m.group(1))), v)
    v = re.sub(r'\$"', '"', v)
    v = v.replace("\\\n", "")  # a line continuation
    if "$(" in v or "`" in v:
        return UNKNOWN
    if "$" in v.replace("\\$", ""):
        return Ref(v)
    return re.sub(r"\\(.)", r"\1", re.sub(r"'([^']*)'|\"((?:\\.|[^\"\\])*)\"", lambda q: q.group(1) or q.group(2) or "", v))


@functools.lru_cache(maxsize=64)
def written(cmd, name):
    """Values the whole text writes to `name`, flow-blind (_sites): a literal, what an indexed write or a compound
    array may put in element zero (an index that may be zero; `NAME=(v …)`, `NAME=([i]=v …)`), `${NAME:=v}`, an
    append to each other value, a value holding references kept as a Ref (expanded where it is read), "" for
    `unset`, and UNKNOWN for a substitution or a read / printf -v / for / mapfile / nameref write; () if never
    written."""
    sites, others = _sites(cmd, name), _other_writes(cmd, name)
    defaults = _defaults(cmd, name)
    if not sites and not others and not defaults:
        return ()
    vals, appends = [], []
    for ix, plus, raw, compound in sites:
        if compound:
            first = True
            for el in re.findall(r"(?:\[[^\]]*\]=)?(?:'[^']*'|\"[^\"]*\"|[^\s'\"]+)", raw):
                m = re.match(r"\[([^\]]*)\]=(.*)", el, re.S)
                eix, v = (m.group(1), m.group(2)) if m else (None, el)
                if (eix is None and first) or (eix is not None and _maybe_zero(eix)):
                    vals.append(_value(v))
                first = False
        elif ix is not None and not _maybe_zero(ix):
            continue  # not element zero
        elif plus:
            appends.append(_value(raw))
        else:
            vals.append(_value(raw))
    vals += [_value(v) for v in defaults]
    lits = [v for v in vals if isinstance(v, str) and not isinstance(v, Ref)]
    # `NAME+=v` appends to whatever NAME held: each literal it is given, the environment's value, or nothing.
    bases = _merge(lits, [os.environ[name]] if name in os.environ else [], [""])
    for a in appends:
        if isinstance(a, Ref):
            vals.append(a)
        elif a is UNKNOWN:
            vals.append(UNKNOWN)
        else:
            vals += [b + a for b in bases]
    vals += ["" if v == "unset" else UNKNOWN for v in others]
    return _merge(vals)


def facts_text(cmd, commands=()):
    """The text the flow-blind write facts read: the command with each heredoc body that is data removed
    (_heredoc_is_data: a commit message, a file's contents), each other body appended as its own chunk after a
    NUL (bash parses it apart from the outer text, so its quotes pair only inside it: the scanners reset at a NUL),
    plus each command the extractor read inside something (an eval'd value, a `bash -c` body), its words
    re-quoted."""
    return "\n".join([_heredoc_facts(cmd)] + [shlex.join(c.get("words") or []) for c in commands if c.get("via")])


HEREDOC_OPEN = re.compile(r"<<-?[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
# Programs a heredoc body is data for (a commit message, a file's contents).
HEREDOC_DATA = frozenset("git gh glab dhx-commit cat tee jq python python3 node curl wc grep sed awk mail".split())
# A word that may read a body as shell code, anywhere on the opening line (`source <(cat <<E`, `bash -c "$(cat <<E`).
HEREDOC_CODE = re.compile(r"(?<![\w.-])(?:bash|sh|dash|zsh|ksh|mksh|busybox|source|eval|xargs|exec|sudo|doas|su|"
                          r"pkexec|wsl|ssh|script|\.)(?![\w.-])")


def _heredoc_line_code(line, opens):
    """Whether every heredoc a line opens is code whatever its own command: the line is continued, names a word
    that may read shell code (flattened: quotes and backslashes removed), or opens more than 64 (fail-closed)."""
    return len(opens) > 64 or line.rstrip().endswith("\\") or bool(HEREDOC_CODE.search(re.sub(r"['\"\\]", "", line)))


def _heredoc_is_data(line, at, last_pipe, defined=frozenset()):
    """Whether the heredoc opened at line[at] is data: no pipe after it on the line (last_pipe, quotes ignored:
    fail-closed) and the plain command word owning it (after the last `$(`, `(`, backtick, `;`, `&` or `|` before
    it, past prefix assignments; quotes and backslashes removed) is in HEREDOC_DATA. Anything else is code."""
    if last_pipe > at:
        return False
    flat_before = re.sub(r"['\"\\]", "", line[:at])
    head = re.match(r"\s*(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*([^\s<>]+)", re.split(r"\$\(|[(`;&|]", flat_before)[-1])
    return bool(head) and os.path.basename(head.group(1)) in HEREDOC_DATA and head.group(1) not in defined


@functools.lru_cache(maxsize=16)
def _heredoc_facts(cmd):
    """The command with data heredoc bodies removed and code bodies moved after it, each behind a NUL. Linear."""
    if any(m.end() < len(line) and line[m.end()] not in " \t;&|)<>"
           for line in cmd.split("\n") for m in HEREDOC_OPEN.finditer(line)):
        return cmd  # a delimiter that goes on (`<<E"X"` is EX): bodies cannot be located, so none is removed
    out, code, lines, i, defined = [], [], cmd.split("\n"), 0, _defined(cmd)
    state = BQ_START  # the quote state of the outer text alone
    while i < len(lines):
        line = lines[i]
        out.append(line)
        i += 1
        continued = len(out) > 1 and out[-2].endswith("\\")
        blank, state = _bq_scan(line + "\n", state)
        # Not `<<<`, not inside a quoted string or a comment (`git log --grep "a <<E"`), not arithmetic (`$((1<<E))`).
        opens, cur, depth = [], 0, 0
        for m in HEREDOC_OPEN.finditer(line):
            depth += blank.count("((", cur, m.start()) - blank.count("))", cur, m.start())  # running: linear
            cur = m.start()
            if line[max(0, m.start() - 1):m.start()] != "<" and blank[m.start()] == "<" and depth <= 0:
                opens.append(m)
        all_code = bool(opens) and (continued or _heredoc_line_code(line, opens))  # a continued line: its start unseen
        pipes = [m.start() for m in re.finditer(r"(?<!\|)\|(?!\|)", line)] if opens else []
        for m in opens:
            body = []
            while i < len(lines) and lines[i].strip() != m.group(2):
                body.append(lines[i])
                i += 1
            i += 1
            expands = not m.group(1) and ("$(" in "".join(body) or "`" in "".join(body))  # unquoted: bash runs these
            if all_code or expands or not _heredoc_is_data(line, m.start(), pipes[-1] if pipes else -1, defined):
                code.append("\x00\n" + "\n".join(body))
    return "\n".join(out + code)


def text_facts(cmd):
    """(OLDPWD candidates, DIRSTACK written) — what the cd model reads from the whole text, flow-blind.

    A command that writes OLDPWD (an assignment, `read`, `unset`, `export`, `printf -v` …) may send `cd -`
    to each literal it assigns, to an unknown directory when any write is not a plain literal, or nowhere
    (`unset OLDPWD`: the cd fails and the shell stays). A write to DIRSTACK makes the stack's contents unknown.
    """
    return written(cmd, "OLDPWD"), bool(_sites(cmd, "DIRSTACK") or _defaults(cmd, "DIRSTACK") or _other_writes(cmd, "DIRSTACK"))


def oldpwd_of(env, text_oldpwd, cmd):
    """Where `cd -` may also go because this command writes OLDPWD: written()'s values, each reference
    expanded, and the value the walk (in order) or Inner holds for it. May raise Unmodelled."""
    if not text_oldpwd:
        return ()
    vals = [x for v in text_oldpwd for x in expand_all(env, v, cmd)]
    if "OLDPWD" in env.vars:
        vals.append(env.vars["OLDPWD"])
    return _merge(v if isinstance(v, str) else UNKNOWN for v in vals)


def homes_of(env, cmd):
    """Where a bare `cd` and `cd ~…` may go: the walk's or Inner's HOME, else the hook's, plus every value the
    text writes to HOME (UNKNOWN for `read HOME` and its kin). May raise Unmodelled."""
    out = [cd_word(env, "~", cmd)]
    out += [x for v in written(cmd, "HOME") for x in expand_all(env, v, cmd)]
    return _merge(v if isinstance(v, str) else UNKNOWN for v in out)


def cdpath_entries(env, table, cmd=""):
    """The CDPATH values a relative cd may search, each a tuple of entries (str | UNKNOWN) searched on its own:
    every value the text writes to it (written(), each reference expanded), the hook environment's, the value
    this command assigns (the walk's, else Inner's), and the extractor's table (`cdpath`, flow-blind), whose
    entries carry no value boundaries and so each count as a value of one entry. bash searches the one value
    CDPATH holds when the cd runs; searching the values apart (never one list made of all of them) keeps a value
    that is no longer set from hiding the target the live one finds (`CDPATH=X; CDPATH=P; cd R` with X/R a
    directory runs in P/R). May raise Unmodelled."""
    out = []
    for v in written(cmd, "CDPATH"):
        for x in expand_all(env, v, cmd):
            out.append(tuple(x.split(":")) if isinstance(x, str) else (UNKNOWN,))
    if os.environ.get("CDPATH"):
        out.append(tuple(os.environ["CDPATH"].split(":")))
    v = env.vars.get("CDPATH")
    if "CDPATH" in env.vars:
        out.append(tuple(v.split(":")) if isinstance(v, str) else (UNKNOWN,))
    # The table's directories always count (a write the text scan misses, `eval CD""PATH=…`), each one a value
    # of its own unless a value above already holds it (where it is searched in that value's order); its unknown
    # entry only when the text writes CDPATH, since it also stands for any run-time body (`eval "$(ssh-agent -s)"`).
    known = {e for value in out for e in value}
    out += [(e,) for e in (table or []) if isinstance(e, str) and e not in known]
    if written(cmd, "CDPATH") and any(e is None for e in (table or [])):
        out.append((UNKNOWN,))
    return _merge(out)


def _cd_targets(cwds, t, cdpath):
    """Where `cd t` may land from each cwd, and whether it may fail. bash tries, in order, each entry of the
    CDPATH value it holds (`""` / `.` meaning the cwd) for a relative t not starting `./` / `../`, then the
    plain directory, and takes the first that is a directory when the cd runs: so, for each value cdpath gives
    (searched apart), the candidates are the ones up to and including the first that is a directory now (one
    missing now may be made by then). When a value finds none that is a directory now the cd may fail (bash
    leaves the shell, OLDPWD and the stack as they were). cdpath is a callable, read only when a relative
    target needs it. → (candidates, may fail)."""
    out, fails = [], False
    rel = isinstance(t, str) and not t.startswith("/") and t not in (".", "..") and not t.startswith(("./", "../"))
    for d in cwds:
        for value in ((cdpath() or ((),)) if rel else ((),)):
            order = []
            for e in value:
                if e is UNKNOWN:
                    order.append(UNKNOWN)
                elif e in ("", "."):
                    order.append(_abs(d, t))
                else:
                    e = os.path.expanduser("~") + e[1:] if e == "~" or e.startswith("~/") else e
                    order.append(_abs(d, os.path.join(e, t)))
            order.append(_abs(d, t))
            charge(len(order))
            found = False
            for c in order:
                out.append(c)
                if isinstance(c, str) and os.path.isdir(c):
                    found = True
                    break
            fails = fails or not found
    return list(_merge(out)), fails


def _resolved(level, st, cdpath, oldpwd):
    """A stack level as the cwds it becomes from state st: a `pushd -n` word resolved where it is popped, as
    a cd would (`-` the OLDPWD then, a relative word through CDPATH then), NOSTACK as the cwds themselves
    (the stack was empty there: bash refuses and the shell stays)."""
    out = []
    for x in level:  # noqa: B007
        if x is MANY:
            raise Unmodelled("stack")
        if isinstance(x, Rel):
            out += (_merge(_rel_prevs(st.prevs, st.cwds), [_abs(d, v) for v in oldpwd() for d in st.cwds],
                           st.cwds if oldpwd() else ()) if x.word == "-" else _cd_targets(st.cwds, x.word, cdpath)[0])
        elif x is NOSTACK:
            out += list(st.cwds)
        else:
            out.append(x)
    return out


def _rel_prevs(prevs, cwds):
    """OLDPWD candidates as directories: a relative one (an inherited or written `../x`) resolves from each cwd."""
    return [p if not isinstance(p, str) or p.startswith("/") else q for p in prevs
            for q in ([p] if not isinstance(p, str) or p.startswith("/") else [_abs(d, p) for d in cwds])]


def _may_fail(dest):
    """Whether a cd to these candidates may fail (one is unknown or is not a directory now): bash then
    leaves the shell, its OLDPWD and its stack as they were."""
    return any(not isinstance(d, str) or not os.path.isdir(d) for d in dest)


def _stack_ix(v, n):
    """The list index `+N` / `-N` names in a dirs list of n entries, or None out of range."""
    if len(v) > 12:
        return None  # past any stack depth (and past Python's int-parsing limit)
    k = int(v[1:]) if v[0] == "+" else n - 1 - int(v[1:])
    return k if 0 <= k < n else None


def dirs_step(st, vals, live, cdpath_fn, home_fn, oldpwd_fn, stack_free):
    """The state after one cd / pushd / popd / dirs (CD MODEL in the header) → (Dirs, overflow).

    vals: the command's words expanded (vals[0] the verb; UNKNOWN for a word known only at run time).
    live(d): the pre-change guard's directory for this command from its directory d; it moves st.old and
    nothing else. overflow is "too many" (a model list past JOIN_CAP), "stack" (the command writes DIRSTACK
    and this form reads the stack) or None.
    """
    verb, n = vals[0], len(vals)
    cwds, prevs, stack = st.cwds, st.prevs, st.stack
    old = _merge([live(d) for d in st.old])
    memo = {}

    def cdpath():
        if "c" not in memo:
            memo["c"] = cdpath_fn()
        return memo["c"]

    def oldpwd():
        if "o" not in memo:
            memo["o"] = oldpwd_fn()
        return memo["o"]

    def out(c, p=prevs, s=stack, why=None):
        charge(1 + len(c))
        c, p, s = _merge(c), _merge(p), _bounded(s)
        if any(len(x) > JOIN_CAP for x in (c, p, *s)):
            c, p, s, why = c[:JOIN_CAP], p[:JOIN_CAP], tuple(lv[:JOIN_CAP] for lv in s), why or "too many"
        return Dirs(c, p, s, old), why

    def res(level):
        return _resolved(level, st, cdpath, oldpwd)  # the lookups run only for a saved `pushd -n` word

    def smear(moves=True):
        """The stack's depth or contents, or the operand, unknown: the cwd and each level may be any of them."""
        every = _merge(cwds, *(res(lv) for lv in stack))
        lv = tuple(_merge(every, (NOSTACK,)) for _ in stack)
        why = None if stack_free else "stack"
        return out(every, _merge(prevs, cwds), lv, why) if moves else out(cwds, prevs, lv, why)

    exact = stack_free and all(NOSTACK not in lv for lv in stack)
    if verb == "dirs":
        # `dirs -c` clears the stack; an invalid option changes nothing; nothing here moves the shell.
        flags = vals[1:]
        if any(v is UNKNOWN for v in flags):
            return out(cwds, prevs, tuple(_merge(lv, (NOSTACK,)) for lv in stack))
        opts = flags[:flags.index("--")] if "--" in flags else flags
        # bash takes -c, -l, -p, -v one per word (`-cp` is read as an index: invalid), and ±N.
        if any(not isinstance(v, str) or not (v in ("-c", "-l", "-p", "-v") or STACK_IX.fullmatch(v)) for v in opts):
            return out(cwds)
        if "--" in flags and flags[flags.index("--") + 1:]:
            return out(cwds)
        return out(cwds, prevs, ()) if "-c" in opts else out(cwds)
    i, noc, xattr, dashdash = 1, False, False, False
    if verb == "cd":
        while i < n and isinstance(vals[i], str) and CD_OPT.fullmatch(vals[i]):
            xattr, i = xattr or "@" in vals[i], i + 1
    else:
        while i < n and vals[i] == "-n":
            noc, i = True, i + 1
    if verb != "popd" and i < n and vals[i] == "--":
        dashdash, i = True, i + 1
    ops = vals[i:]
    if verb != "popd" and ops and isinstance(ops[0], str) and (
            ops[0] == "" or (not dashdash and ops[0].startswith("-") and ops[0] != "-"
                             and not (verb == "pushd" and STACK_IX.fullmatch(ops[0])))):
        return out(cwds)  # bash: an invalid option, or an empty directory; the shell stays
    if verb == "popd":
        if any(v is UNKNOWN for v in ops) or len(ops) > 1:
            return smear(moves=not noc)
        if ops and not (isinstance(ops[0], str) and STACK_IX.fullmatch(ops[0])):
            return out(cwds)  # bash: invalid argument; the shell stays
        if not exact:
            return smear(moves=not noc)
        L = [cwds] + list(stack)
        k = _stack_ix(ops[0], len(L)) if ops else 0
        if len(L) < 2 or k is None:
            return out(cwds)  # bash: the stack is empty, or the index is out of range; the shell stays
        if k == 0 and not noc:
            dest = res(stack[0])
            if _may_fail(dest):  # a failed popd leaves OLDPWD (and maybe the stack) as they were
                return out(dest, _merge(cwds, prevs), _stack_union(stack[1:], stack))
            return out(dest, cwds, stack[1:])
        k = k or 1  # `popd -n` drops the first stack entry; the shell stays
        return out(cwds, prevs, tuple(L[1:k] + L[k + 1:]))
    if len(ops) > 1:
        return out(cwds)  # bash: too many arguments; the shell stays
    t = ops[0] if ops else (home_fn() if verb == "cd" else None)
    from_home = not ops  # a bare cd goes to HOME as a directory, even one named `-`
    if isinstance(t, tuple) and len(t) == 1:
        t = t[0]
    if verb == "pushd" and (t is None or (isinstance(t, str) and STACK_IX.fullmatch(t))):
        # `pushd` swaps the top two entries; `pushd ±N` rotates the list to entry N.
        if noc or not exact:
            return smear(moves=not noc)
        L = [cwds] + list(stack)
        if t is None:
            if len(L) < 2:
                return out(cwds)  # bash: no other directory; the shell stays
            L = [L[1], L[0]] + L[2:]
        else:
            k = _stack_ix(t, len(L))
            if k is None:
                return out(cwds)
            L = L[k:] + L[:k]
        dest = res(L[0])
        if _may_fail(dest):  # a failed swap or rotation leaves OLDPWD and the stack as they were
            return out(dest, _merge(cwds, prevs), _stack_union(tuple(L[1:]), stack))
        return out(dest, cwds, tuple(L[1:]))
    alts = t if isinstance(t, tuple) else (t,)  # a `~` word or a bare cd: one candidate per HOME value
    if verb == "pushd" and noc:
        # bash keeps the operand as written and resolves it where it is popped (a relative word, `-`).
        lvl = tuple(Rel(a) if isinstance(a, str) and not a.startswith("/") else _abs("/", a) for a in alts)
        return out(cwds, prevs, (lvl,) + stack)
    if t == "-" and not from_home:
        # OLDPWD; a command that writes OLDPWD also sends it to what it writes, or leaves it (unset).
        dest = _merge(_rel_prevs(prevs, cwds), [_abs(d, v) for v in oldpwd() for d in cwds], cwds if oldpwd() else ())
        fails = _may_fail(dest)
    else:
        dest, fails = [], False
        for a in alts:
            d1, f1 = _cd_targets(cwds, a, cdpath)
            dest, fails = dest + d1, fails or f1
    if xattr:
        dest = _merge(dest, cwds)  # `cd -@` (extended attributes): `cd -@ -` stays where it is
    new_stack = ((cwds,) + stack) if verb == "pushd" else stack
    if fails:
        # A failed cd leaves OLDPWD and the stack as they were (the cwd too: a stated residual, as before).
        return out(dest, _merge(cwds, prevs), _stack_union(new_stack, stack) if verb == "pushd" else stack)
    return out(dest, cwds, new_stack)


def safe_step(st, vals, live, *rest):
    """dirs_step, with an error in the model kept from reaching the verdict: the old model's directories move as
    they always did, the model's stay, and the scope is marked (a recursive rm or push there is denied). vals
    may be a callable (a `~` word's HOME lookup can raise Unmodelled)."""
    try:
        return dirs_step(st, vals() if callable(vals) else vals, live, *rest)
    except Exception:  # noqa: BLE001 — the model's own error; HEAD's lane below is the pre-change code
        return Dirs(st.cwds, st.prevs, st.stack, _merge([live(d) for d in st.old])), "error"


def tilde_alts(w, v, homes_fn):
    """A cd operand's value: for a `~` / `~/…` word, one candidate per HOME value (a tuple)."""
    if w == "~" or w.startswith("~/"):
        return tuple(h + w[1:] if isinstance(h, str) else UNKNOWN for h in homes_fn())
    return v


# ── driver ──────────────────────────────────────────────────────────────────

SOURCE_VERBS = ("source", ".")

class Configs:
    def __init__(self):
        self.cache = {}

    def __call__(self, d):
        if d not in self.cache:
            self.cache[d] = load_config(d)
        return self.cache[d]


WRAPPERS = ("command", "builtin", "nohup", "exec", "env")
ENV_OPERAND = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=")


def strip_wrappers(ws):
    """Leading wrappers and their own option words (WRAPPER OPTIONS in the header) → (words, skipped, external):
    `skipped` when any option word or `--` was passed over, `external` when env or nohup was stripped (its cd is a program's)."""
    skipped = external = False
    while ws and ws[0] in WRAPPERS:
        w, ws, i, dash = ws[0], ws[1:], 0, False
        n = len(ws)
        if w == "command":
            while i < n and re.fullmatch(r"-p+", ws[i]):
                i += 1
        elif w == "exec":
            while i < n:
                m = re.fullmatch(r"-([cl]*)(a?)(.*)", ws[i], re.S)
                if not m or ws[i] == "-" or ws[i].startswith("--") or (m.group(3) and not m.group(2)):
                    break
                i += 2 if m.group(2) and not m.group(3) else 1
        elif w == "env":
            while i < n:
                if ws[i] in ("-i", "--ignore-environment"):
                    i += 1
                elif ws[i] == "-" and i + 1 < n:  # POSIX -i; GNU env reads no option after it
                    i, dash = i + 1, True
                    break
                elif ws[i] in ("-u", "--unset"):
                    i += 2
                elif re.fullmatch(r"-u.+|--unset=.+", ws[i], re.S):
                    i += 1
                else:
                    break
        if i < n and ws[i] == "--" and not dash:
            i += 1
            if w == "env" and i + 1 < n and ws[i] == "-":
                i += 1
        if w == "env":
            while i < n and ENV_OPERAND.match(ws[i]):
                i += 1
        skipped = skipped or i > 0
        external = external or w in ("env", "nohup")
        ws = ws[i:]
    return ws, skipped, external


SUBST_IN_WORD = re.compile(r"\$\(|`")
SPLICED = ("spliced",)  # a word holding a command substitution: the walk keeps its text, the extractor splices it
# A walk word whose record word may differ: brace expansion, or a `$` (a reference, or ANSI-C / locale quoting, which
# the walk's own reader leaves as `$NAME`).
EXPANDS = re.compile(r"\$|\{[^{}]*(?:,|\.\.)[^{}]*\}")
# The words whose command the walk judges (rm_targets, git_words, the cd model): a record starting with one of them
# behind a wrapper is the only kind that can change a verdict.
JUDGED_HEADS = ("rm", "git", "dhx-commit") + DIR_VERBS
# zsh-only precommand modifiers the extractor unwraps: bash runs a command by that name, so the record behind one is
# paired (keeping the order) but never judged (the brief's AC-2: recorded as not affected), unless the text defines
# the name as a function or alias (`noglob() { "$@"; }` runs the rm).
ZSH_ONLY = ("noglob", "nocorrect")
# One of them after another word of the same simple command: only then may a record start past a segment's first
# word with a command the walk judges (one C-speed scan of the text; no match, no pairing work).
_JUDGED_NAMES = ("rm", "git", "dhx-commit", "cd", "pushd", "popd", "dirs")
# A judged name as bash reads it: bare, after or with backslashes between its letters (`\rm`, `r\m`), or quoted whole
# (`'rm'`, `"rm"`).
_JUDGED_NAME = ("(?:\\\\?(?:" + "|".join(r"\\?".join(re.escape(c) for c in n) for n in _JUDGED_NAMES) + ")"
                + "|'(?:" + "|".join(map(re.escape, _JUDGED_NAMES)) + ")'"
                + "|\"(?:" + "|".join(map(re.escape, _JUDGED_NAMES)) + ")\")")
_JUDGED_AFTER_FAST = re.compile(r"[^\s;&|()<>](?:[ \t]|\\\n)+(?:[^\s;&|()<>]*/)?" + _JUDGED_NAME + r"(?=$|[\s;&|()<>])")
# Any other spelling bash reads as a judged name: a word after another word of a simple command whose unquoted text
# names one by its last path component (`'r'm`, `'/bin/rm'`, `"/my bin/"rm`, `r\<newline>m`). Words are read in one
# left-to-right pass that always consumes a whole word (a quote with no partner, or a trailing backslash, is a
# character of it), so the scan is linear in the text; a word holding such a lone quote (the end of a longer quoted
# string, `"… git"`) is never a name. The loose test (the name's letters with quotes, backslashes or newlines between)
# runs first, so most text never reaches the word scan.
_JUDGED_LOOSE = re.compile("|".join("['\"\\\\\n]*".join(re.escape(c) for c in n) for n in _JUDGED_NAMES))
_GATE_WORDS = re.compile(r"""(?:[^\s;&|()<>'"\\]|\\.|'[^']*'|"(?:[^"\\]|\\.)*"|['"\\])+""", re.S)
_GATE_PAIRED = re.compile(r"""(?:[^'"\\]|\\.|'[^']*'|"(?:[^"\\]|\\.)*")*""", re.S)
_GATE_GAP = re.compile(r"(?:[ \t]|\\\n)+")
_UNQUOTE = re.compile(r"\\\n|\\(.)|['\"]", re.S)


class _JudgedAfter:
    """JUDGED_AFTER (header § WRAPPED COMMANDS): whether the text holds a judged name after another word of a simple
    command, in any spelling bash reads as that name. A superset of the bare / backslashed / whole-quoted regex
    (_JUDGED_AFTER_FAST), which is tried first."""

    @staticmethod
    def search(cmd):
        m = _JUDGED_AFTER_FAST.search(cmd)
        if m or not _JUDGED_LOOSE.search(cmd):
            return m
        prev = -1
        for g in _GATE_WORDS.finditer(cmd):
            after = prev >= 0 and _GATE_GAP.fullmatch(cmd, prev, g.start()) is not None
            prev = g.end()
            w = g.group(0)
            if after and _GATE_PAIRED.fullmatch(w) and \
                    os.path.basename(_UNQUOTE.sub(lambda u: u.group(1) or "", w)) in _JUDGED_NAMES:
                return g
        return None


JUDGED_AFTER = _JudgedAfter()


class Tops:
    """WRAPPED COMMANDS (header): which tail of a walk segment's words the shared extractor's top-level record for
    it starts at. Records (via [], a keyword-only record dropped) are taken in order, each at most once.

    Exact: a segment's words from some position k on equal a record's, a word holding `$(` or a backtick standing
    for the record's spliced word; the smallest k wins (k = 0: the segment is the record itself, no wrapper). A
    record passed over on the way that itself ends in the matched words is the segment's own record (its words were
    expanded: `echo {a,b} rm -rf src`), so the segment takes that one instead. Expanded: a segment holding a word bash
    expands (EXPANDS) that matched nothing takes the next record when the record's first word is a word of the
    segment and the words agree from there up to the first expanding word (`sudo rm -rf src/{a,b}`).
    Cost: each tail hashed once (right to left), each record passed over checked once (a set of its tail hashes),
    one comparison per pairing: linear in the input."""

    def __init__(self, commands):
        self.recs, self.tails, self.at, self.p = [], [], {}, 0
        for c in commands or ():
            if c.get("via"):
                continue
            ws, subst = c.get("words") or [], set(c.get("subst") or ())
            if not ws or ws[0] in KEYWORDS:
                continue
            key = tuple(SPLICED if i in subst else w for i, w in enumerate(ws))
            hs = self._hashes(key)
            self.at.setdefault(hs[0], []).append(len(self.recs))
            self.recs.append(key)
            self.tails.append(frozenset(hs[1:-1]))

    @staticmethod
    def _hashes(key):
        h, out = 0, [0] * (len(key) + 1)
        for i in range(len(key) - 1, -1, -1):
            h = hash((key[i], h))
            out[i] = h
        return out

    def _own(self, ws, key, q):
        """k for the segment read against record q by its words up to the first expanding word, or None."""
        rec = self.recs[q]
        if rec[0] not in key:
            return None
        k = key.index(rec[0])
        j = 0
        while k + j < len(key) and j < len(rec) and key[k + j] == rec[j]:
            j += 1
        if (k + j == len(key) and j == len(rec)) or (k + j < len(key) and EXPANDS.search(ws[k + j])):
            return k
        return None

    def match(self, ws):
        """→ k (the record's first word in ws), or None; consumes the record it pairs."""
        if not self.recs or not ws or self.p >= len(self.recs):
            return None
        key = tuple(SPLICED if SUBST_IN_WORD.search(w) else w for w in ws)
        hs = self._hashes(key)
        for k in range(len(key)):
            idxs = self.at.get(hs[k])
            if not idxs:
                continue
            j = bisect.bisect_left(idxs, self.p)
            if j < len(idxs) and self.recs[idxs[j]] == key[k:]:
                q = idxs[j]
                for r in range(self.p, q):
                    if hs[k] in self.tails[r]:  # the segment's own record, its words expanded
                        self.p = r + 1
                        return self._own(ws, key, r)
                self.p = q + 1
                return k
        if any(EXPANDS.search(w) for w in ws):
            k = self._own(ws, key, self.p)
            if k is not None:
                self.p += 1
            return k
        return None


def walk(cmd, cwd, cfg_for, pend_by_top, cdpath=None, commands=(), tops=None):
    """Rules A/B/C over the top-level simple commands, in order, each judged in every directory the cd
    model leaves (CD MODEL in the header). `cdpath`: the extractor's CDPATH table, once it has run.
    `tops`: a Tops over the extractor's records, once it has run (WRAPPED COMMANDS in the header).
    → (reasons, env); env.heads: each segment's words as matched, in order."""
    env = Env(cwd if cwd else UNKNOWN)
    env.heads = []
    memo = []
    defined = lambda: memo[0] if memo else memo.append(_defined(cmd)) or memo[0]  # noqa: E731
    reasons = Reasons()
    dirs, over, frames = Dirs((env.cwd,)), None, []
    facts = facts_text(cmd, commands) if MODEL[0] else cmd
    oldpwd, dirstack = text_facts(facts) if MODEL[0] else ((), False)

    segs = split_segments(strip_heredocs(cmd))
    for kind, text in segs:
        if kind == "(":
            frames.append((dirs, over))
            continue
        if kind == ")":
            dirs, over = frames.pop() if frames else (dirs, over)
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
        env.heads.append(ws)
        k = tops.match(ws) if tops else None
        if k and ws[0] in ZSH_ONLY and ws[0] not in defined():
            k = None
        tail = ws[k:] if k else None  # the command the extractor reads behind a wrapper (WRAPPED COMMANDS)
        # A word systemd-run before the record: the unit may run in the service manager's directory, so the record is
        # also judged from an unknown one (beside the shell's: `-d` / `--same-dir` run it here).
        unit = bool(tail) and any(os.path.basename(w) == "systemd-run" for w in ws[:k])
        ws, skipped, external = strip_wrappers(ws)
        # The record starts with a cd verb the walk's own word 0 is not: a program's cd (WRAPPED COMMANDS).
        program_cd = bool(tail) and tail[0] in DIR_VERBS and not (ws and ws[0] in DIR_VERBS)
        if ws and ws[0] == "timeout":
            ws = [w for w in ws[1:] if not w.startswith("-")][1:]
        if tail is not None and (program_cd or tail == ws):
            tail = None
        if not ws:
            ws, tail = tail, None
            if not ws:
                continue
        if ws[0] in DIR_VERBS and external:
            continue  # a program's cd moves no directory of this shell (WRAPPER OPTIONS in the header)
        if ws[0] in DIR_VERBS:
            homes = lambda: homes_of(env, facts)  # noqa: E731
            vals = lambda: [ws[0]] + [tilde_alts(w, cd_word(env, w, facts), homes) for w in ws[1:]]  # noqa: E731
            if ws[0] in ("popd", "dirs"):
                # The pre-change walk judged these as ordinary commands (an unreadable config was reported there).
                for d in dirs.old:
                    env.cwd = d
                    top_one(ws, env, cfg_for, pend_by_top, reasons)
            if ws[0] in ("cd", "pushd"):
                # The pre-change reading, kept as a candidate (never less strict). Behind command / builtin
                # past an option word it is the reading of the form without it (WRAPPER OPTIONS in the header).
                tgt = ws[1] if len(ws) > 1 else "~"
                live = lambda d: _abs(d, env.expand(tgt)) if tgt != "-" else UNKNOWN
            else:
                live = lambda d: d
            if not MODEL[0]:  # the first pass: the pre-change model's step alone
                dirs = Dirs(_merge([live(d) for d in dirs.old]))
                continue
            before = dirs
            dirs, why = safe_step(dirs, vals, live, lambda: cdpath_entries(env, cdpath, facts), homes,
                                  lambda: oldpwd_of(env, oldpwd, facts), not dirstack)
            over = over or why
            if program_cd:
                # A program's cd moves nothing; the step the live guard took stays a candidate beside it
                # (WRAPPED COMMANDS in the header: never less strict).
                u = Dirs(_merge(before.cwds, dirs.cwds), _merge(before.prevs, dirs.prevs),
                         _stack_union(before.stack, dirs.stack), dirs.old)
                if u.too_many():
                    over = over or "too many"
                else:
                    dirs = u
            continue
        if ws[0] in SOURCE_VERBS and len(ws) > 1:
            env.sourced.append(ws[1])
            continue
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\(\)", ws[0]):
            ws = strip_prefix_words(ws[1:], env)
            if not ws:
                continue
        readings = [ws] if tail is None else [ws, tail]  # the walk's words and the record's, refused if either is
        found = reasons if tail is None else []  # two readings: each reason once
        for r in readings:
            rmt = rm_targets(r)
            gw = git_words(r, env)
            if over and ((rmt and rmt[0]) or (gw and gw[1] and gw[1][0] == "push")):
                found.append(OVER_TEXT[over].format(where=""))
                break
        for d in dirs.judged():
            env.cwd = d
            for r in readings:
                top_one(r, env, cfg_for, pend_by_top, found)
        if unit and tail is not None:
            env.cwd = UNKNOWN
            top_one(tail, env, cfg_for, pend_by_top, found)
        env.cwd = dirs.old[0]
        if found is not reasons:
            for r in dict.fromkeys(found):
                reasons.append(r)
    return reasons, env


def top_one(ws, env, cfg_for, pend_by_top, reasons):
    """Rules A/B/C for one top-level simple command in one candidate cwd (env.cwd)."""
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
        return
    gw = git_words(ws, env)
    cwd_here = gw[0] if gw else env.cwd
    if cwd_here is UNKNOWN:
        if gw and gw[1] and gw[1][0] == "push":
            reasons.append("`git push` runs in a directory the hook cannot resolve; cannot check where it lands.")
        return
    try:
        cfg, top = cfg_for(cwd_here)
    except RuntimeError as e:
        reasons.append(str(e))
        return
    if not (cfg and "push_main" in cfg):
        return
    pend = pend_by_top.setdefault(top, Pending())
    branch = cfg["push_main"].get("branch", "main")
    if gw and gw[1] and gw[1][0] == "push":
        why = rule_c(gw[1][1:], cwd_here, cfg, top, pend)
        if why:
            reasons.append(why)
    else:
        note_commit_verbs(ws, cwd_here, top, pend, branch)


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


OVER_TEXT = {
    "too many": "a recursive `rm` or a `git push` follows shell code whose possible directories are too many to "
                "judge one by one{where}. Run the cd and the command as separate calls.",
    "stack": "a recursive `rm` or a `git push` follows a `popd` or `pushd` after a write to DIRSTACK, so the "
             "directory it runs in is not known{where}. Run the cd and the command as separate calls.",
    "error": "a recursive `rm` or a `git push` follows a directory change the hook could not model{where}. Run "
             "the cd and the command as separate calls.",
}


class Inner:
    """Shell state for the inner commands: the candidate cwds per shell scope, and variables.

    Directories: each scope's state is a Dirs (CD MODEL in the header: candidate cwds, OLDPWDs and pushd
    stack, inherited by a scope from its parent as they stood when it began). A scope may be in several
    directories (DIRECTORY JOINS: the extractor's `joins` say a scope may also be in the state a reading scope
    ended in); every inner command is judged in each.

    Variables: a name assigned once in the whole command keeps the walk's value
    (a literal, a mktemp, or UNKNOWN); a name assigned more than once, or only
    inside a body or substitution, is known only when every assignment is the
    same plain literal. Loop and `read` variables are loop variables wherever
    they occur. Order is not modelled: an inner command sees every assignment,
    and every file a `source` / `.` reads anywhere in the command (`commands`,
    the extractor's list, top level included).
    """
    def __init__(self, cmd, env, commands=(), joins=(), cdpath=None):
        self.env = env
        self.dirs_of = {}
        self.joins = sorted(joins or (), key=lambda j: j.get("at", 0))
        self.next_join = 0
        self.over = {}
        self.cmd = facts_text(cmd, commands) if MODEL[0] else cmd
        oldpwd, dirstack = text_facts(self.cmd) if MODEL[0] else ((), False)
        self.oldpwd, self.stack_free = oldpwd, not dirstack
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
        self.table = cdpath
        self._cdpath = None

    @property
    def cdpath(self):
        if self._cdpath is None:
            self._cdpath = cdpath_entries(self.env_at(UNKNOWN), self.table, self.cmd)  # self.cmd: facts_text
        return self._cdpath

    def dirs(self, scope):
        """A scope's directory state: its own cds, else its parent's as they stood when the scope began."""
        if scope not in self.dirs_of:
            parent = scope.rsplit(".", 1)[0] if "." in scope else None
            self.dirs_of[scope] = self.dirs(parent) if parent else Dirs((self.env.base_cwd,))
        return self.dirs_of[scope]

    def advance(self, k):
        """Apply every join placed before command k (the extractor's `at`): the scope's state becomes the
        union of its own and each named scope's, the old model's directories and the model's each past
        JOIN_CAP keeping the scope's own and marking it."""
        while self.next_join < len(self.joins) and self.joins[self.next_join].get("at", 0) <= k:
            j = self.joins[self.next_join]
            self.next_join += 1
            sc = j.get("scope") or "0"
            own = self.dirs(sc)
            others = [self.dirs(f) for f in j.get("from") or []]
            old = _merge(own.old, *(o.old for o in others))
            if not MODEL[0]:  # the first pass: the pre-change join alone
                if len(old) > JOIN_CAP:
                    self.over.setdefault(sc, "too many")
                else:
                    self.dirs_of[sc] = Dirs(old)
                continue
            u = Dirs(_merge(own.cwds, *(o.cwds for o in others)), _merge(own.prevs, *(o.prevs for o in others)),
                     own.stack, old)
            for o in others:
                u.stack = _stack_union(u.stack, o.stack)
            if len(old) > JOIN_CAP or u.too_many():
                self.over.setdefault(sc, "too many")
            self.dirs_of[sc] = Dirs(own.cwds, own.prevs, own.stack, own.old if len(old) > JOIN_CAP else old) \
                if u.too_many() else Dirs(u.cwds, u.prevs, u.stack, own.old if len(old) > JOIN_CAP else old)

    def overflowed(self, scope):
        """The reason (OVER_TEXT's key) this scope or one above it is past judging, or None."""
        while True:
            if scope in self.over:
                return self.over[scope]
            if "." not in scope:
                return None
            scope = scope.rsplit(".", 1)[0]

    def env_at(self, d):
        e = Env(d)
        e.base_cwd, e.vars, e.loop_vars, e.sourced = self.env.base_cwd, self.vars, self.loop_vars, self.sourced
        return e

    def step(self, c):
        """Replay a cd / pushd / popd / dirs (CD MODEL); → [(Env, words)] (one per candidate cwd) for any
        other command, or None."""
        ws, scope = c.get("words") or [], c.get("scope") or "0"
        st = self.dirs(scope)
        if ws and ws[0] in DIR_VERBS:
            subst, unres = set(c.get("subst") or []), c.get("unresolvedAt")
            unknown = subst  # a substitution's word; any other word expands as the pre-change reading does
            spliced = 1 in subst or unres == 1
            e = self.env_at(UNKNOWN)
            homes = lambda: homes_of(e, self.cmd)  # noqa: E731

            def vals():
                v = [ws[0]] + [UNKNOWN if i in unknown or (unres is not None and i >= unres) else
                               tilde_alts(w, cd_word(e, w, self.cmd), homes) for i, w in enumerate(ws[1:], 1)]
                if unres is not None and unres >= len(ws):
                    v.append(UNKNOWN)  # an operand spliced out whole
                return v
            if ws[0] in ("cd", "pushd"):
                # The pre-change reading, kept as a candidate (never less strict).
                tgt = ws[1] if len(ws) > 1 else "~"
                live = lambda d: UNKNOWN if tgt == "-" or spliced else self.env_at(d).abspath(self.env_at(d).expand(tgt))
            else:
                live = lambda d: d
            if not MODEL[0]:  # the first pass: the pre-change model's step alone
                self.dirs_of[scope] = Dirs(_merge([live(d) for d in st.old]))
                return None
            new, why = safe_step(st, vals, live, lambda: self.cdpath, homes,
                                 lambda: oldpwd_of(e, self.oldpwd, self.cmd), self.stack_free)
            self.dirs_of[scope] = new
            if why:
                self.over.setdefault(scope, why)
            return None
        return [(self.env_at(d), ws) for d in st.judged()]


def inner_commits(ex, cmd, env, cfg_for):
    """{top: Pending} for the commits the inner commands make (none → {}), in every candidate cwd."""
    seed = {}
    inner = Inner(cmd, env, (), ex.get("joins"), ex.get("cdpath"))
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
    inner = Inner(cmd, env, ex["commands"], ex.get("joins"), ex.get("cdpath"))
    for k, c in enumerate(ex["commands"]):
        inner.advance(k)
        st = inner.step(c)
        if not st or not c.get("via"):
            continue
        found = []
        rmt = rm_targets(st[0][1])
        gw = git_words(st[0][1], st[0][0])
        why = inner.overflowed(c.get("scope") or "0")
        if why and ((rmt and rmt[0]) or (gw and gw[1] and gw[1][0] == "push")):
            found.append(OVER_TEXT[why].format(where=f" (inside {via_label(c['via'])})"))
        for e, ws in st:
            found += inner_one(c, e, ws, cfg_for, pend_by_top)
        for r in dict.fromkeys(found):
            reasons.append(r)
    # The extractor's step budget stopped it short: what it never reached is unjudged, as at a deadline cut.
    if any(o.get("reason") == STEP_BUDGET for o in ex.get("opaque") or []):
        reasons += overrun_text(RECURSIVE_RM_TEXT.search(cmd), PUSH_TEXT.search(cmd), wrapper_text(cmd),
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


# MODEL[0]: False while analyze() runs its first pass, the pre-change directory model alone (TWO PASSES).
MODEL = [True]
NOT_EXTRACTED = object()
DIR_TEXT = re.compile(r"(?:^|[^\w.-])(?:cd|pushd|popd|dirs)(?:$|[^\w.-])")


def analyze(cmd, cwd):
    """TWO PASSES. First the pre-change analysis alone (Dirs.old, no cd model), every reason relayed to the
    deadline parent as it is found; then the analysis with the cd model. A deadline cut or an error in the
    second pass can never lose a reason of the first. Then, only when the text may hold one, the same two passes
    again with the commands the extractor reads behind a wrapper (WRAPPED COMMANDS in the header): after every
    reason the passes before them find, so their work can never delay one past the deadline."""
    cfg_for = Configs()
    maybe = bool(JUDGED_AFTER.search(cmd))
    MODEL[0] = False
    try:
        head, ex, heads = analyze_once(cmd, cwd, cfg_for, NOT_EXTRACTED, True, maybe)
    finally:
        MODEL[0] = True
    cd = DIR_TEXT.search(cmd) or any((c.get("words") or [""])[0] in DIR_VERBS
                                     for c in ((ex or {}).get("commands") or ()))
    full = model_pass(cmd, cwd, cfg_for, ex, False) if cd else []
    extra = []
    if maybe and ex is not None:
        t = Tops(ex["commands"])
        if any(k and os.path.basename(h[k]) in JUDGED_HEADS for h in heads for k in (t.match(h),)):
            MODEL[0] = False
            try:
                extra, _, _ = analyze_once(cmd, cwd, cfg_for, ex, False, maybe, True)
            except Exception as e:  # noqa: BLE001 — the wrapped readings' own error; every reason above stands
                extra = [unanalyzed(cmd, e)] if RECURSIVE_RM_TEXT.search(cmd) or PUSH_TEXT.search(cmd) else []
            finally:
                MODEL[0] = True
            if LATCH:
                LATCH(WALKED)
            if cd:
                extra += model_pass(cmd, cwd, cfg_for, ex, True)
        elif LATCH:
            LATCH(WALKED)
    elif maybe and LATCH:
        LATCH(WALKED)
    return head + full + [r for r in dict.fromkeys(extra) if r not in head and r not in full]


def unanalyzed(cmd, e):
    return (f"dhx-bash-scope-guard could not analyze this command's directory changes ({type(e).__name__}: "
            f"{e}); split it into simpler calls.")


def model_pass(cmd, cwd, cfg_for, ex, wrapped):
    """The cd model's pass (MODEL[0] True): its error is classified, never lost."""
    WORK[0] = 0
    try:
        full, _, _ = analyze_once(cmd, cwd, cfg_for, ex, False, wrapped, wrapped)
    except Exception as e:  # noqa: BLE001 — the cd model's pass; the first pass's reasons stand
        full = [unanalyzed(cmd, e)] if RECURSIVE_RM_TEXT.search(cmd) or PUSH_TEXT.search(cmd) else []
    return full


def analyze_once(cmd, cwd, cfg_for, ex, first, maybe=False, wrapped=False):
    """One pass (MODEL[0] says which) → (reasons, the extractor's output, reused by later passes, the walk's
    segment heads). `wrapped`: the walks pair the extractor's records (WRAPPED COMMANDS in the header)."""
    pend_by_top = {}
    cmds = (ex.get("commands") or ()) if isinstance(ex, dict) else ()  # later passes have them already
    tops = (lambda: Tops(ex["commands"])) if wrapped else (lambda: None)  # noqa: E731
    reasons, env = walk(cmd, cwd, cfg_for, pend_by_top, None, cmds, tops())
    heads = env.heads
    # The walk counts as done for the deadline parent only once a wrapped command it may judge has been read
    # (analyze): a cut before that is the walk's own, and refuses a recursive rm unjudged.
    if first and LATCH and not maybe:
        LATCH(WALKED)
    if ex is NOT_EXTRACTED:
        ex = extract(cmd)
    if ex is None:
        return reasons, ex, heads
    seed = inner_commits(ex, cmd, env, cfg_for)
    if seed or (MODEL[0] and ex.get("cdpath") and (any(isinstance(e, str) for e in ex["cdpath"])
                                                    or written(facts_text(cmd, ex.get("commands") or ()), "CDPATH"))):
        # A commit made inside a wrapper lands before a later top-level push too, and the extractor's CDPATH
        # table may add directories to a top-level cd: walk again with both.
        pend_by_top = seed
        reasons, env = walk(cmd, cwd, cfg_for, pend_by_top, ex.get("cdpath") if MODEL[0] else None,
                            ex.get("commands") or (), tops())
    return reasons + inner_reasons(ex, cmd, env, cfg_for, pend_by_top), ex, heads

WALKED = "W"
STEP_BUDGET = "step budget"  # the reason on the extractor's opaque entry when its budget stops it
# A wrapper the extractor reads inside (or any word that may start one): over-approximated, read
# only on an input-caused cut.
WRAPPER_TEXT = re.compile(
    r"\$\(|`|[<>]\(|\$\{?(SHELL|BASH)\b|(^|[^A-Za-z0-9_.-])"
    r"(bash|sh|dash|zsh|ksh|mksh|busybox|eval|xargs|find|trap|env|exec|source|sudo|su|timeout|nohup|parallel)"
    r"($|[^A-Za-z0-9_.-])")


def wrapper_text(cmd):
    """A wrapper the extractor reads inside, or a command the walk judges after another word (JUDGED_AFTER: read
    from the extractor's top-level record, WRAPPED COMMANDS in the header): what a cut leaves unjudged."""
    return WRAPPER_TEXT.search(cmd) or JUDGED_AFTER.search(cmd)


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
    return overrun_text(RECURSIVE_RM_TEXT.search(cmd), PUSH_TEXT.search(cmd), wrapper_text(cmd),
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
    latch(f"T wrapper {1 if wrapper_text(cmd) else 0}")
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
