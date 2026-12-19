#!/usr/bin/env python3
"""dhx-goodnight-scope-guard.py — analyzer behind dhx-goodnight-scope-guard.sh (PreToolUse:Bash).
Patterns: HP-003, HP-061, HP-107, HP-108

While a /dhx:goodnight grant is live in the CALLING session, refuses an outward command that no
recorded scope item targets, and tells the lane to park the step. Outside a live grant it does
nothing: it is not a general outward guard. Brief: ~/repos/<skills-monorepo>/.planning/backlog/
2026-10-29-goodnight-outward-command-scope-guard.md; ruling DEC-2026-11-08-goodnight-revise-answer-
record-and-scope-guard (skills docs/decisions/). Row: docs/decisions.md 2026-11-09.

THE GRANT is read the way ~/repos/<skills-monorepo>/dhx/goodnight/scripts/goodnight_grant.py reads it, by
importing that file (DHX_GOODNIGHT_GRANT_PY overrides the path; never an environment flag for the
grant itself): read_grant() over the payload's transcript_path, invocation_id(session_id, grant),
scope_records(invocation) from the ledger (GOODNIGHT_LEDGER honoured by the script). Live means what
the script's `check` calls active: a grant line, not ended (an operator line after the 30-minute
grace, `/dhx:goodnight off|morning`), no unreadable line and no unrecognised record after it. A
subagent's call (payload `agent_id`, HP-003: the only subagent marker; its transcript_path is the
parent's) reads as no grant: a grant is never relayed to a subagent. The guard only READS the
ledger (DEC-2026-11-09-goodnight-answer-record-mechanics F2).

OUTWARD (the prompt's decided set; each command the shared extractor dhx/lib/shell-commands.js
`--scoped` finds, so `$( )`, `bash -c`, `eval` of literal text, loops and wrappers are read too;
the wrapper's word pre-filter reads a copy with backslashes and quotes removed, and any `$'…'`;
a git subcommand that is not a builtin is expanded through `alias.<name>` and a gh one through gh's
`aliases:`, and an alias that runs a shell command (`!…`) is refused):
  git push       every destination ref but `main` (pushing any repo's main is authorized by the
                 global rule, operator 2026-11-09); a deleted ref (`--delete`, `:ref`) is a target
                 too. `--dry-run` is not outward. No refspec / `HEAD` resolves to the current branch.
                 A `main` with no explicit destination is held when push config could send it
                 elsewhere: remote.<r>.push / mirror (repo, `-c`), GIT_CONFIG_* / GIT_DIR in the
                 command's environment, or push.default other than simple/current on a bare push.
  git branch -d/-D, -m/-M OLD, update-ref -d refs/heads/X  a local branch, unless this session made
                 it (Created.branch: its reflog begins inside the naming call).
  gh pr|issue    create/comment/edit/merge/review/close/reopen/ready/delete/lock/unlock/transfer.
  gh api         a non-GET method (explicit, or implied by -f/-F/--field/--raw-field/--input); a
                 graphql mutation.
  rm/rmdir/unlink  an existing path outside the session's worktree (the grant cwd's git toplevel;
                 the root itself is not inside it) that this session did not make, judged where the
                 kernel puts it (directory components resolved, symlinks then `..`; the last kept).
                 A path supplied at run time — no operand (xargs), `{}` (find -exec), `~user`, a
                 variable — is refused; a glob with no match is judged as the literal word.
TARGETS. A command's target is matched against the free-text `targets` of each recorded item plus
the `--target` events recorded for it: a branch, tag or endpoint as a whole token; a PR or issue
number as `#N`, `pull/N`, `issues/N`, `PR N`, `issue N`; a created issue's repository as its
`owner/repo` slug; a path when a path token in the targets is it or an ancestor of it (a shared root
such as /tmp or $HOME never counts as an ancestor). The item's work, limits and quote are not read.
A target known only at run time is refused with a request to spell it literally.

NOT JUDGED (recorded in the brief and dhx/goodnight/SKILL.md § Out of scope): a paid model dispatch
(whether a call spends is a property of its auth, not its text, and it names no target), a command
whose name is built at run time, deleters other than rm/rmdir/unlink (find -delete, git clean,
git worktree remove, a script's own unlink), gh verbs outside pr/issue/api (release, workflow,
repo, gist), an item's `limits`, a number shared by two repos, and a subagent's own outward
commands (a grant is never relayed, so a subagent runs ungranted and this guard stays silent for it),
and anything done inside a script or another program the command runs (curl, a helper, a `gh`
extension): only the command line is read.
"Created by this session" is read narrowly (class Created): only a creating command's own
arguments count, never a path or branch it merely names, and a call whose result was an error —
every call a hook refused included — vouches for nothing.

Failure: a live grant the guard cannot read, or an extractor failure under one, denies (the
transcript already holds a grant line when this file runs: the wrapper checks). Exit 0 always; the
decision rides `permissionDecision:"deny"` JSON (HP-061).
"""
import datetime
import glob
import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys
from typing import NoReturn

HOME = os.path.expanduser("~")
GG_DEFAULT = os.path.join(HOME, "repos/<skills-monorepo>/dhx/goodnight/scripts/goodnight_grant.py")
HERE = os.path.dirname(os.path.realpath(__file__))
EXTRACTOR = os.path.join(HERE, "lib", "shell-commands.js")
PARK = "~/repos/<skills-monorepo>/dhx/goodnight/SKILL.md § Park"
SHARED_ROOTS = {"/", "/tmp", "/var", "/var/tmp", "/home", "/dev/shm", "/run", "/opt", "/usr", HOME,
                os.path.join(HOME, "repos"), os.path.join(HOME, ".claude"), os.path.join(HOME, ".cache"),
                os.path.join(HOME, ".local"), os.path.join(HOME, ".local/state"), os.path.join(HOME, ".ccs")}
GH_VERBS = {"create", "comment", "edit", "merge", "review", "close", "reopen", "ready", "delete", "lock",
            "unlock", "transfer"}
GH_VALUE_FLAGS = {"-b", "--body", "-F", "--body-file", "-t", "--title", "-R", "--repo", "-H", "--head",
                  "-B", "--base", "-a", "--assignee", "-l", "--label", "-m", "--milestone", "-p", "--project",
                  "-r", "--reviewer", "--add-label", "--remove-label", "--add-assignee", "--remove-assignee",
                  "--add-reviewer", "--remove-reviewer", "--add-project", "--remove-project", "-T",
                  "--template", "--subject", "-c", "--comment", "--reason", "--match-head-commit", "-A",
                  "--author-email", "--duplicate-of", "--recover", "-q", "--jq"}
API_VALUE_FLAGS = {"-X", "--method", "-f", "-F", "--field", "--raw-field", "-H", "--header", "--input", "-q",
                   "--jq", "-t", "--template", "--hostname", "--cache", "-p", "--preview"}
API_FIELD_FLAGS = {"-f", "-F", "--field", "--raw-field", "--input"}
PUSH_VALUE_FLAGS = {"--repo", "-o", "--push-option", "--receive-pack", "--exec"}
PUSH_ALL_FLAGS = {"--all", "--mirror", "--tags", "--branches"}
GIT_VALUE_GLOBALS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"}
# Git ignores an alias that shadows a builtin, so only other subcommands are looked up as aliases.
GIT_BUILTINS = set("""add am annotate apply archive bisect blame branch bundle cat-file check-attr check-ignore
check-ref-format checkout checkout-index cherry cherry-pick clean clone commit commit-graph commit-tree config
count-objects describe diff diff-files diff-index diff-tree difftool fetch fetch-pack for-each-ref format-patch fsck
gc grep hash-object help index-pack init log ls-files ls-remote ls-tree maintenance merge merge-base merge-file
mktag mktree mv name-rev notes pack-objects pack-refs prune pull push range-diff read-tree rebase reflog remote repack
replace reset restore rev-list rev-parse revert rm send-pack shortlog show show-branch show-ref sparse-checkout stash
status submodule switch symbolic-ref tag update-index update-ref var verify-commit verify-pack verify-tag version
whatchanged worktree write-tree""".split())
GH_BUILTINS = set("""agent-task alias api attestation auth browse cache co codespace completion config copilot extension
gist gpg-key help issue label org pr preview project release repo ruleset run search secret ssh-key status variable
workflow""".split())
SEP_CHARS = set(";&|()")
VAR_RE = re.compile(r"\$(?:\{(\w+)\}|(\w+))")
ASSIGN_RE = re.compile(r"^(\w+)=(.*)$", re.S)
X_RUN_RE = re.compile(r"X{3,}$")
PATH_TOK = re.compile(r"(?:~|\$HOME|\$\{HOME\}|/)[^\s,;'\"()<>|&`]*")


def deny(reason) -> NoReturn:
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                             "permissionDecisionReason": reason}}))
    sys.exit(0)


def load_grant_reader():
    path = os.environ.get("DHX_GOODNIGHT_GRANT_PY") or GG_DEFAULT
    spec = importlib.util.spec_from_file_location("goodnight_grant", path)
    if spec is None or spec.loader is None:
        raise ImportError("no goodnight_grant.py at %s" % path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def live_grant(gg, payload):
    """(invocation, grant) when the calling session holds a live grant, else None — the script's `check`
    rule (active), less the nonce: the hook knows its caller from the payload."""
    if payload.get("agent_id"):
        return None  # a subagent's call: a grant is never relayed (HP-003: agent_id is the only marker)
    st = gg.read_grant(payload["transcript_path"])
    g = st["grant"]
    if not g or st["ended"] or st["bad"] or st["unknown"]:
        return None
    return gg.invocation_id(payload.get("session_id", ""), g), g


# ---------------------------------------------------------------- the command, via the shared extractor

def extract(cmd):
    r = subprocess.run(["node", EXTRACTOR, "--scoped"], input=cmd.encode("utf-8", "surrogateescape"),
                       capture_output=True, timeout=4)
    if r.returncode != 0:
        raise RuntimeError("extractor exit %d: %s" % (r.returncode, r.stderr.decode(errors="replace")[:200]))
    toks = r.stdout.decode("utf-8", "surrogateescape").split("\0")
    out, i = [], 0
    while i < len(toks) - 1:
        argc = int(toks[i])
        field, words = toks[i + 1], toks[i + 2:i + 2 + argc]
        i += 2 + argc
        out.append((field, words))
    return out


def parse_field(field):
    """scope, alt, unknown indices, hints by index; or a marker: 'overflow' / 'meta'."""
    if field.startswith("^") or "<" in field:
        return "meta", None
    if field.endswith("!"):
        return "overflow", None
    head, _, rest = field.partition("@")
    scope = head.rstrip("+")
    unknown, hints, globs = set(), {}, set()
    for part in rest.split(",") if rest else []:
        if part.isdigit():
            unknown.add(int(part))
        elif part.startswith("g") and part[1:].isdigit():
            globs.add(int(part[1:]))
        elif part.startswith("%"):
            try:
                import base64
                for h in json.loads(base64.b64decode(part[1:]).decode()):
                    hints[h.get("i")] = h
            except (ValueError, TypeError):
                pass
    # PATHNAME EXPANSION (2026-11-24): a word the extractor lists unknown only because bash may glob it
    # (`,g<i>`) is returned apart (`globs`) for judge() to match against the command's directory.
    return "cmd", (scope, unknown - globs, hints, globs)


class PatternUnknown(Exception):
    """A bash pattern holding a bracket form this guard does not model."""


# Set by judge() when the command itself may change how bash expands a pattern (`shopt`, `set -f`,
# `set -o noglob`, GLOBIGNORE): bash_glob then models nothing. The Bash tool's shell runs with bash's
# defaults (dotglob, extglob, failglob, nocaseglob, nullglob, globstar off; globasciiranges and
# globskipdots on), the only state bash_glob models.
GLOB_STATE = {"changed": False}
GLOB_STATE_RE = re.compile(r"\bshopt\b|\bset\s+[-+][A-Za-z]*f|\bset\s+[-+]o\s+noglob\b|\bGLOBIGNORE\b")


def _bracket(p, i):
    """p[i] is `[`: the regex of bash's bracket expression there and the index after it, or None when
    no `]` closes it (bash then reads the `[` literally). `!` or `^` first negates; a `]` first is
    literal; `a-z` is a range (code-point order, bash's globasciiranges default); a backslash quotes
    the next character. A POSIX class `[:x:]`, equivalence class `[=x=]` or collating symbol `[.x.]`,
    and a reversed range, raise PatternUnknown: they are refused, never half-modelled."""
    j, neg, items, first = i + 1, False, [], True
    if j < len(p) and p[j] in "!^":
        neg, j = True, j + 1
    while j < len(p):
        c = p[j]
        if c == "]" and not first:
            body = "".join(items)
            return ("[^%s]" % body if neg else "[%s]" % body), j + 1
        first = False
        if c == "[" and j + 1 < len(p) and p[j + 1] in ":=.":
            raise PatternUnknown("a %r bracket form" % ("[" + p[j + 1]))
        if c == "\\" and j + 1 < len(p):
            c, j = p[j + 1], j + 2
        else:
            j += 1
        if j + 1 < len(p) and p[j] == "-" and p[j + 1] != "]":
            hi, k = p[j + 1], j + 2
            if hi == "\\" and k < len(p):
                hi, k = p[k], k + 1
            elif hi == "[" and k < len(p) and p[k] in ":=.":
                raise PatternUnknown("a %r bracket form" % ("[" + p[k]))
            if ord(hi) < ord(c):
                raise PatternUnknown("a reversed range %s-%s" % (c, hi))
            items.append(re.escape(c) + "-" + re.escape(hi))
            j = k
            continue
        items.append(re.escape(c))
    return None


def _component_re(p):
    """One path component of a bash pattern as an anchored regex: `*`, `?`, brackets, `\\x`."""
    out, i = [], 0
    while i < len(p):
        c = p[i]
        if c == "*":
            out.append(".*")
        elif c == "?":
            out.append(".")
        elif c == "[":
            b = _bracket(p, i)
            if b:
                out.append(b[0])
                i = b[1]
                continue
            out.append(re.escape(c))
        elif c == "\\" and i + 1 < len(p):
            out.append(re.escape(p[i + 1]))
            i += 2
            continue
        else:
            out.append(re.escape(c))
        i += 1
    return re.compile("(?s)" + "".join(out) + r"\Z")


def bash_glob(w, cwd):
    """PATHNAME EXPANSION, the one matcher every site uses: the absolute names bash, run in cwd, puts in
    place of the pattern word w (bash defaults: no dotglob, nullglob, failglob, nocaseglob or extglob;
    `.` and `..` skipped), sorted; [] when none matches (bash then passes w as written); None when w is
    relative and cwd unknown. Raises PatternUnknown for a bracket form it does not model, and for any
    pattern in a command that may change bash's pathname-expansion options (GLOB_STATE)."""
    if GLOB_STATE["changed"]:
        raise PatternUnknown("pathname expansion under a shell option the command sets")
    if w == "~" or w.startswith("~/"):
        prefix, rest = HOME, w[2:]
    elif w.startswith("/"):
        prefix, rest = "/", w[1:]
    elif cwd is None:
        return None
    else:
        prefix, rest = cwd, w
    paths = [prefix]
    for comp in rest.split("/"):
        if not comp:
            continue
        if not any(ch in comp for ch in "*?["):
            paths = [os.path.join(d, comp) for d in paths]
            continue
        rx, dot = _component_re(comp), comp.startswith((".", "\\."))
        nxt = []
        for d in paths:
            try:
                names = sorted(os.listdir(d))
            except OSError:
                continue
            nxt += [os.path.join(d, n) for n in names if (dot or not n.startswith(".")) and rx.match(n)]
        paths = nxt
        if not paths:
            return []
    return [q for q in paths if os.path.lexists(q) and (not w.endswith("/") or os.path.isdir(q))]


def glob_matches(w, cwd):
    """Whether bash would replace the pattern word w by names it matches (bash_glob). True (the word is
    then unknown) when it does, when the directory is unknown, or when the pattern is not modelled."""
    try:
        r = bash_glob(w, cwd)
    except PatternUnknown:
        return True
    return r is None or bool(r)


def git_out(d, *args):
    try:
        r = subprocess.run(["git", "-C", d, *args], capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else None


def expand(w, cwd):
    if w == "~" or w.startswith("~/"):
        w = HOME + w[1:]
    elif w == "$HOME" or w.startswith("$HOME/"):
        w = HOME + w[5:]
    elif w.startswith("${HOME}"):
        w = HOME + w[7:]
    if not w.startswith("/"):
        if cwd is None:
            return None
        w = os.path.join(cwd, w)
    return os.path.normpath(w)


def raw_abs(w, cwd):
    """`expand` without normalising: the kernel resolves `..` AFTER following symlinks, so a
    lexical normpath of `link/../x` can name a different place than a deletion reaches."""
    if w == "~" or w.startswith("~/"):
        w = HOME + w[1:]
    elif w == "$HOME" or w.startswith("$HOME/"):
        w = HOME + w[5:]
    elif w.startswith("${HOME}"):
        w = HOME + w[7:]
    if not w.startswith("/"):
        if cwd is None:
            return None
        w = os.path.join(cwd, w)
    return w


def effective(raw):
    """Where a deletion of `raw` lands: every directory component resolved (symlinks, then `..`),
    the last component kept as named, since rm removes a symlink itself and not its target — unless
    the path ends in `/` or is `.`/`..`, which resolve too."""
    base = os.path.basename(raw)
    if raw.endswith("/") or base in (".", "..", ""):
        return os.path.realpath(raw)
    return os.path.join(os.path.realpath(os.path.dirname(raw)), base)


def git_cfg(cwd, gopts, *args):
    """Run `git config …` as the judged command's own git would see it: from its directory, with its
    global options (-C, -c, --git-dir, …) in front."""
    if cwd is None and not any(o == "-C" for o in gopts):
        return None
    try:
        r = subprocess.run(["git"] + (["-C", cwd] if cwd else []) + list(gopts) + ["config"] + list(args),
                           capture_output=True, text=True, timeout=3)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() if r.returncode == 0 else ""


def push_remap(cwd, gopts, gunknown, raw, bare):
    """Why a push spelled as `main` (no explicit destination) may not land on `main`, or None. Git maps
    a refspec with no destination through remote.<name>.push, a remote with mirror set pushes every
    ref, and a push with no refspec follows push.default; config can come from the command's own -c,
    from GIT_CONFIG_* / GIT_DIR in its environment, or from the repository."""
    if gunknown:
        return "a git option of this push is filled in at run time"
    if re.search(r"\bGIT_CONFIG_(?:COUNT|PARAMETERS|GLOBAL|SYSTEM|NOSYSTEM)\b|\bGIT_CONFIG=|\bGIT_DIR=", raw):
        return "the command sets git configuration or the repository through its environment"
    got = git_cfg(cwd, gopts, "--get-regexp", r"^remote\..*\.(push|mirror)$")
    if got is None:
        return "the repository is named at run time, so its push configuration cannot be read"
    if got:
        return "push mapping or mirroring is configured (%s)" % got.splitlines()[0][:80]
    if bare:
        pd = (git_cfg(cwd, gopts, "push.default") or "simple").lower()
        if pd not in ("simple", "current"):
            return "push.default is %s" % pd
    return None


def gh_aliases():
    """gh's own aliases (`aliases:` in its config.yml), as {name: expansion}."""
    base = os.environ.get("GH_CONFIG_DIR") or os.path.join(
        os.environ.get("XDG_CONFIG_HOME") or os.path.join(HOME, ".config"), "gh")
    out, inside = {}, False
    try:
        lines = open(os.path.join(base, "config.yml"), encoding="utf-8").read().splitlines()
    except OSError:
        return out
    for line in lines:
        if re.match(r"^aliases:\s*$", line):
            inside = True
            continue
        if inside:
            if line and not line[0].isspace():
                break
            m = re.match(r"^\s+([^:#\s][^:]*):\s*(.*)$", line)
            if m:
                v = m.group(2).strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
                    v = v[1:-1]
                out[m.group(1).strip()] = v
    return out


def slug_of(d):
    url = git_out(d, "remote", "get-url", "origin") if d else None
    m = re.search(r"github\.com[:/]+([^/\s]+/[^/\s]+?)(?:\.git)?/?$", url or "")
    return m.group(1) if m else None


# ---------------------------------------------------------------- session evidence: what it created

def epoch(ts):
    """A transcript timestamp (ISO 8601, `Z`) as epoch seconds, or None."""
    if not isinstance(ts, str):
        return None
    try:
        return datetime.datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def segments(cmd):
    """The simple commands of a Bash string as word lists, by a light lexer (shlex): split at newlines
    and at ; & | ( ). Only what the lexer reads as plain words counts; a line it cannot lex (an open
    quote, a heredoc body) yields nothing, so it vouches for nothing."""
    out = []
    for line in cmd.replace("\\\n", " ").split("\n"):
        try:
            lx = shlex.shlex(line, posix=True, punctuation_chars=";&|()")
            lx.whitespace_split = True
            toks = list(lx)
        except ValueError:
            continue
        cur = []
        for t in toks:
            if t and set(t) <= SEP_CHARS:
                if cur:
                    out.append(cur)
                cur = []
            else:
                cur.append(t)
        if cur:
            out.append(cur)
    return out


class Created:
    """What this session's own tool calls (main thread and its subagents) created, read as narrowly
    as the text allows, because everything vouched for here may be deleted without a scope item:
      - a path that is an ARGUMENT of a creating command: `mkdir` (and, for `mkdir -p X/Y`, its
        ancestors below a shared root), the entries `cp -r|-a SRC… DEST` makes under DEST (DEST itself only with -T),
        `git worktree add PATH`, `git clone URL [DIR]`; words are expanded from assignments made
        earlier in the same command and from `cd`; a word still holding `$`, a backtick or a glob
        vouches for nothing;
      - a file a Write call wrote;
      - a line of a mktemp command's output that is exactly one path whose name fits that mktemp's
        template (default `tmp.XXXXXXXXXX`);
      - a branch that is the NAME argument of `checkout -b`, `switch -c`, `branch NAME`,
        `branch -m|-c OLD NEW`, `worktree add -b NAME`.
    Text alone cannot prove creation (`mkdir -p` of a path that already exists, or a `mkdir` behind a
    failed `&&`, names a path and creates nothing), so a named path also needs filesystem evidence:
    its birth time (`stat %W`) must fall inside the naming call's window — from that call's tool_use
    timestamp (written before the command runs) to its tool_result timestamp (written after) plus
    1 s. A path that existed before the call cannot be born inside it. An unknown birth time vouches
    for nothing. A call whose result is an error vouches for nothing — that includes every call a
    hook refused (HP-107: stored `is_error` with `PreToolUse:` text), so retrying a refused deletion
    is refused again. The current call is excluded. A path that is a repo root (holds `.git`) or a
    shared root is never vouched for. Residual: another process creating that same named path
    inside the naming call's own window."""

    def __init__(self, transcript, current_id):
        self.cands, self.bcands = {}, {}   # path / branch name -> [(start, end)] windows of the calls naming it
        self.branches = set()              # branch names gathered for the call being read
        self.paths = set()                       # names gathered for the call being read
        calls, errored, mk_out, ended = {}, set(), {}, {}
        files = [transcript] + glob.glob(transcript[:-len(".jsonl")] + "/subagents/*.jsonl")
        for f in files:
            try:
                fh = open(f, "rb")
            except OSError:
                continue
            with fh:
                for raw in fh:
                    if b"tool_use" not in raw and b"tool_result" not in raw:
                        continue
                    try:
                        d = json.loads(raw)
                    except ValueError:
                        continue
                    content = (d.get("message") or {}).get("content") if isinstance(d, dict) else None
                    for b in content if isinstance(content, list) else []:
                        if not isinstance(b, dict):
                            continue
                        if b.get("type") == "tool_use" and b.get("id") != current_id:
                            inp = b.get("input") or {}
                            t0 = epoch(d.get("timestamp"))
                            if b.get("name") == "Bash" and isinstance(inp.get("command"), str):
                                calls[b.get("id")] = ("bash", inp["command"], d.get("cwd"), t0)
                            elif b.get("name") == "Write" and isinstance(inp.get("file_path"), str):
                                calls[b.get("id")] = ("write", inp["file_path"], None, t0)
                        elif b.get("type") == "tool_result":
                            ended[b.get("tool_use_id")] = epoch(d.get("timestamp"))
                            if b.get("is_error"):
                                errored.add(b.get("tool_use_id"))
                                continue
                            text = b.get("content")
                            if isinstance(text, list):
                                text = " ".join(x.get("text", "") for x in text if isinstance(x, dict))
                            mk_out[b.get("tool_use_id")] = text if isinstance(text, str) else ""
        for cid, (kind, val, cwd, t0) in calls.items():
            t1 = ended.get(cid)
            if cid in errored or t0 is None or t1 is None:
                continue  # failed, refused, unfinished, or untimed: it vouches for nothing
            self.paths, self.branches = set(), set()
            if kind == "write":
                self.paths.add(os.path.normpath(val))
            else:
                self._read_command(val, cwd if isinstance(cwd, str) else None, mk_out.get(cid, ""))
            for q in self.paths:
                self.cands.setdefault(q, []).append((t0, t1 + 1.0))
            for n in self.branches:
                self.bcands.setdefault(n, []).append((t0, t1 + 1.0))
        self._born = {}

    def _read_command(self, cmd, cwd, output):
        env, templates = {}, []

        def word(w, cwd_):
            def sub(m):
                n = m.group(1) or m.group(2)
                if n == "HOME":
                    return HOME
                if n in env:
                    return env[n]
                raise KeyError(n)
            try:
                w = VAR_RE.sub(sub, w)
            except KeyError:
                return None
            if "$" in w or "`" in w or any(ch in w for ch in "*?["):
                return None
            return expand(w, cwd_)

        for words in segments(cmd):
            if words[0] in ("export", "local", "declare", "readonly") and len(words) > 1:
                words = words[1:]
            if all(ASSIGN_RE.match(w) for w in words):
                for w in words:
                    n, v = ASSIGN_RE.match(w).groups()
                    try:
                        env[n] = VAR_RE.sub(lambda m: HOME if (m.group(1) or m.group(2)) == "HOME"
                                            else env[m.group(1) or m.group(2)], v)
                    except KeyError:
                        env.pop(n, None)
                continue
            head, args = os.path.basename(words[0]), words[1:]
            plain = [a for a in args if not a.startswith("-")]
            if head in ("cd", "pushd"):
                cwd = word(plain[0], cwd) if plain else HOME
            elif head == "mkdir":
                parents = any(a == "-p" or a == "--parents" or (re.fullmatch(r"-[a-zA-Z]+", a) and "p" in a)
                              for a in args)
                for a in plain:
                    p = word(a, cwd)
                    if not p:
                        continue
                    self.paths.add(p)
                    if parents:  # an ancestor counts only if born inside the call (birth-time check)
                        anc = os.path.dirname(p)
                        while anc and anc != "/" and anc not in SHARED_ROOTS:
                            self.paths.add(anc)
                            anc = os.path.dirname(anc)
            elif head == "cp" and any(a in ("--recursive", "--archive") or
                                      (re.fullmatch(r"-[a-zA-Z]+", a) and set(a[1:]) & set("rRa")) for a in args):
                if len(plain) >= 2:
                    dest = word(plain[-1], cwd)
                    if dest:
                        if any(a in ("-T", "--no-target-directory") for a in args):
                            self.paths.add(dest)
                        else:
                            for src in plain[:-1]:
                                self.paths.add(os.path.join(dest, os.path.basename(src.rstrip("/"))))
            elif head == "mktemp":
                vals = [a for a in plain]
                templates.append(vals[-1] if vals else "tmp.XXXXXXXXXX")
            elif head == "git":
                i, gcwd = 1, cwd
                while i < len(words) and words[i].startswith("-"):
                    if words[i] == "-C" and i + 1 < len(words):
                        gcwd = word(words[i + 1], gcwd)
                        i += 2
                    elif words[i] in GIT_VALUE_GLOBALS:
                        i += 2
                    else:
                        i += 1
                sub_, rest = (words[i], words[i + 1:]) if i < len(words) else ("", [])
                self._read_git(sub_, rest, gcwd, word)
        self._read_mktemp_output(templates, output)

    def _read_git(self, sub_, rest, gcwd, word):
        def after(flags):
            for k, a in enumerate(rest[:-1]):
                if a in flags:
                    return rest[k + 1]
            return None
        if sub_ == "checkout":
            b = after(("-b", "-B", "--orphan"))
            if b:
                self.branches.add(b)
        elif sub_ == "switch":
            b = after(("-c", "-C", "--create", "--force-create"))
            if b:
                self.branches.add(b)
        elif sub_ == "branch":
            opts = [a for a in rest if a.startswith("-")]
            names = [a for a in rest if not a.startswith("-")]
            if any(o in ("-m", "-M", "-c", "-C", "--move", "--copy") for o in opts):
                if len(names) >= 2:
                    self.branches.add(names[1])
            elif names and all(o in ("-f", "--force", "-t", "--track", "--no-track", "-q", "--quiet")
                               or o.startswith("--track=") for o in opts):
                self.branches.add(names[0])
        elif sub_ == "worktree" and rest[:1] == ["add"]:
            b = after(("-b", "-B"))
            if b:
                self.branches.add(b)
            args, k = rest[1:], 0
            while k < len(args):
                if args[k] in ("-b", "-B", "--reason"):
                    k += 2
                    continue
                if not args[k].startswith("-"):
                    p = word(args[k], gcwd)
                    if p:
                        self.paths.add(p)
                    break
                k += 1
        elif sub_ == "clone":
            names = [a for a in rest if not a.startswith("-")]
            if len(names) >= 2:
                p = word(names[1], gcwd)
            elif names:
                base = os.path.basename(names[0].rstrip("/"))
                p = word(base[:-4] if base.endswith(".git") else base, gcwd)
            else:
                p = None
            if p:
                self.paths.add(p)

    def _read_mktemp_output(self, templates, output):
        if not templates or not output:
            return
        pats = []
        for t in templates:
            base = os.path.basename(t)
            m = X_RUN_RE.search(base)
            if not m:
                continue
            pats.append(re.compile(re.escape(base[:m.start()]) + "[A-Za-z0-9]{%d}$" % len(m.group(0))))
        for line in output.splitlines():
            line = line.strip()
            if line.startswith("/") and " " not in line and any(pt.match(os.path.basename(line)) for pt in pats):
                self.paths.add(os.path.normpath(line))

    def born(self, t):
        if t not in self._born:
            try:
                r = subprocess.run(["stat", "-c", "%.9W", "--", t], capture_output=True, text=True, timeout=3)
                v = float(r.stdout.strip()) if r.returncode == 0 else 0.0
            except (OSError, ValueError, subprocess.SubprocessError):
                v = 0.0
            self._born[t] = v if v > 0 else None  # 0 = the filesystem keeps no birth time
        return self._born[t]

    def path(self, p):
        for t0_, windows in self.cands.items():
            t = effective(t0_)
            if not (p == t or p.startswith(t.rstrip("/") + "/")) or t in SHARED_ROOTS \
                    or os.path.exists(os.path.join(t, ".git")):
                continue
            b = self.born(t)
            if b is not None and any(t0 <= b <= t1 for t0, t1 in windows):
                return True
        return False

    def branch(self, name, gdir):
        """A branch counts as made by this session only if a successful call named it as a creating
        command's NAME argument and the branch's reflog in `gdir` begins with a `branch: Created`
        entry inside that call's window — a reset of an existing branch (`-B`, `-C`, `-f`) or a
        creation that failed behind `|| true` leaves no such entry. No reflog, no evidence."""
        windows = self.bcands.get(name)
        if not windows or gdir is None:
            return False
        log = git_out(gdir, "reflog", "show", "--date=unix", "--format=%gd\t%gs", "refs/heads/" + name)
        if not log:
            return False
        oldest = log.splitlines()[-1]
        m = re.search(r"@\{(\d+)\}\t(.*)$", oldest)
        if not m or not m.group(2).startswith("branch: Created"):
            return False
        born = int(m.group(1))
        return any(int(t0) <= born <= t1 for t0, t1 in windows)


# ---------------------------------------------------------------- matching a target against the record

def token_re(s):
    return re.compile(r"(?<![\w./-])" + re.escape(s) + r"(?![\w/-]|\.\w)")


def number_re(n):
    return re.compile(r"(?i)(?:#|\bpulls?/|\bissues/|\b(?:pr|issue|pull request)\s*#?\s*)" + re.escape(n) + r"(?!\d)")


def matches(kind, cand, text):
    if kind == "number":
        return bool(number_re(cand).search(text))
    if kind == "repo":
        return bool(re.search(r"(?i)(?<![\w.-])" + re.escape(cand) + r"(?![\w.-])", text))
    if kind == "path":
        for t in PATH_TOK.findall(text):
            p = expand(t.rstrip(".:"), "/")
            if p and (cand == p or (cand.startswith(p.rstrip("/") + "/") and p not in SHARED_ROOTS)):
                return True
        return False
    return bool(token_re(cand).search(text))


class Finding:
    def __init__(self, step, kind=None, cand=None, label=None, unknown=None):
        self.step, self.kind, self.cand, self.label, self.unknown = step, kind, cand, label, unknown

    def line(self):
        if self.unknown:
            return "%s -> target known only at run time (%s)" % (self.step, self.unknown)
        return "%s -> %s" % (self.step, self.label or self.cand)


# ---------------------------------------------------------------- the judges

def judge_push(args, gdir, unknown_at, step, gopts=(), gunknown=False, raw="", cwd=None):
    if any(a in ("-n", "--dry-run") for a in args):
        return []
    pos, delete, i = [], False, 0
    while i < len(args):
        a = args[i]
        if a in PUSH_VALUE_FLAGS:
            i += 2
            continue
        if a in PUSH_ALL_FLAGS:
            return [Finding(step, unknown="%s pushes every matching ref, no single target" % a)]
        if a in ("-d", "--delete"):
            delete = True
        elif not a.startswith("-") or a == "-":
            if unknown_at(i):
                return [Finding(step, unknown="a destination word is filled in at run time")]
            pos.append(a)
        i += 1
    specs, bare = pos[1:], not pos[1:]
    if not specs:
        if delete:
            return []
        specs = ["HEAD"]
    out = []
    for s in specs:
        s = s.lstrip("+")
        removing, explicit = delete, ":" in s
        if delete:
            dst = s
        elif ":" in s:
            src, dst = s.split(":", 1)
            removing = not src
            dst = dst or src
        else:
            dst = s
        if dst == "HEAD":
            cur = git_out(gdir, "symbolic-ref", "--short", "-q", "HEAD") if gdir else None
            if not cur:
                out.append(Finding(step, unknown="HEAD names no branch the guard can read in %s" % (gdir or "an unknown directory")))
                continue
            dst = cur
        if dst.startswith("refs/heads/"):
            dst = dst[len("refs/heads/"):]
        elif dst.startswith("refs/tags/"):
            dst = dst[len("refs/tags/"):]
        if dst == "main" and not removing:
            why = None if explicit else push_remap(cwd, gopts, gunknown, raw, bare)
            if why:
                out.append(Finding(step, unknown="a push spelled as main may land elsewhere: %s" % why))
            continue  # pushing any repo's main: authorized by the global rule, never held
        out.append(Finding(step, "ref", dst, ("delete remote ref %s" if removing else "ref %s") % dst))
    return out


def judge_branch_delete(args, created, gdir, unknown_at, step):
    """`git branch -d/-D NAME…` deletes NAME; `git branch -m/-M OLD NEW` (or `-m NEW`, the current
    branch) takes OLD's name away. Either is judged as removing that local branch."""
    short = lambda a, ch: a.startswith("-") and not a.startswith("--") and ch in a[1:]
    deleting = any(a == "--delete" or short(a, "d") or short(a, "D") for a in args)
    renaming = not deleting and any(a == "--move" or short(a, "m") or short(a, "M") for a in args)
    names = [(i, a) for i, a in enumerate(args) if not a.startswith("-")]
    if deleting:
        targets = names
    elif renaming:
        if len(names) >= 2:
            targets = names[:1]
        else:
            cur = git_out(gdir, "symbolic-ref", "--short", "-q", "HEAD") if gdir else None
            if not cur:
                return [Finding(step, unknown="the branch being renamed is the current one, which the guard cannot read")]
            targets = [(-1, cur)]
    else:
        return []
    out = []
    for i, a in targets:
        if i >= 0 and unknown_at(i):
            out.append(Finding(step, unknown="a branch name is filled in at run time"))
        elif not created.branch(a, gdir):
            out.append(Finding(step, "ref", a, "local branch %s (no record of this session creating it)" % a))
    return out


def judge_update_ref(args, created, gdir, unknown_at, step):
    """`git update-ref -d refs/heads/NAME` deletes local branch NAME."""
    if "-d" not in args:
        return []
    out = []
    for i, a in enumerate(args):
        if a.startswith("-"):
            continue
        if unknown_at(i):
            return [Finding(step, unknown="the ref is filled in at run time")]
        if a.startswith("refs/heads/") and not created.branch(a[len("refs/heads/"):], gdir):
            n = a[len("refs/heads/"):]
            out.append(Finding(step, "ref", n, "local branch %s (no record of this session creating it)" % n))
        break  # the first operand is the ref; a second is its old value
    return out


def gh_repo(args, raw, cwd):
    for i, a in enumerate(args):
        if a in ("-R", "--repo") and i + 1 < len(args):
            return args[i + 1]
        if a.startswith("--repo="):
            return a.split("=", 1)[1]
    m = re.search(r"\bGH_REPO=['\"]?([\w.-]+/[\w.-]+)", raw)
    return m.group(1) if m else slug_of(cwd)


def judge_gh_item(sub, args, raw, cwd, unknown_at, step):
    verb = args[0] if args else ""
    if verb not in GH_VERBS:
        return []
    pos, i = [], 1
    while i < len(args):
        a = args[i]
        if a in GH_VALUE_FLAGS:
            i += 2
            continue
        if not a.startswith("-"):
            if unknown_at(i):
                return [Finding(step, unknown="the %s selector is filled in at run time" % sub)]
            pos.append(a)
        i += 1
    if verb == "create":
        if sub == "pr":
            head = next((args[k + 1] for k, a in enumerate(args[:-1]) if a in ("-H", "--head")), None) \
                or (git_out(cwd, "symbolic-ref", "--short", "-q", "HEAD") if cwd else None)
            if not head:
                return [Finding(step, unknown="the PR's head branch cannot be read")]
            return [Finding(step, "ref", head.split(":")[-1], "new PR from branch %s" % head)]
        repo = gh_repo(args, raw, cwd)
        if not repo:
            return [Finding(step, unknown="the issue's repository cannot be read")]
        return [Finding(step, "repo", repo, "new issue in %s" % repo)]
    sel = pos[0] if pos else None
    if sel:
        m = re.search(r"/(?:pull|issues)/(\d+)", sel)
        n = m.group(1) if m else sel.lstrip("#")
        if n.isdigit():
            return [Finding(step, "number", n, "%s #%s" % (sub, n))]
        if sub == "pr":
            return [Finding(step, "ref", sel, "PR of branch %s" % sel)]
        return [Finding(step, unknown="issue selector %r is not a number" % sel)]
    if sub == "pr":
        cur = git_out(cwd, "symbolic-ref", "--short", "-q", "HEAD") if cwd else None
        if cur:
            return [Finding(step, "ref", cur, "PR of the current branch %s" % cur)]
    return [Finding(step, unknown="no %s selector, and none the guard can read" % sub)]


def judge_gh_api(args, raw, cwd, unknown_at, step):
    method, fields, endpoint, i, field_unknown, has_input = None, [], None, 0, False, False
    while i < len(args):
        a = args[i]
        if a in API_VALUE_FLAGS:
            v = args[i + 1] if i + 1 < len(args) else ""
            if a in ("-X", "--method"):
                method = v
            if a in API_FIELD_FLAGS:
                fields.append(v)
                field_unknown = field_unknown or unknown_at(i + 1)
                has_input = has_input or a == "--input"
            i += 2
            continue
        if a.startswith("--method="):
            method = a.split("=", 1)[1]
        elif re.fullmatch(r"-X[A-Za-z]+", a):
            method = a[2:]
        elif re.match(r"--(?:field|raw-field|input)=", a):
            fields.append(a.split("=", 1)[1])
            field_unknown = field_unknown or unknown_at(i)
            has_input = has_input or a.startswith("--input=")
        elif not a.startswith("-") and endpoint is None:
            if unknown_at(i):
                return [Finding(step, unknown="the endpoint is filled in at run time")]
            endpoint = a
        i += 1
    method = (method or ("POST" if fields else "GET")).upper()
    endpoint = (endpoint or "").lstrip("/")
    if endpoint == "graphql":
        q = " ".join(f.split("=", 1)[1] for f in fields if f.startswith("query="))
        if has_input or field_unknown or q.startswith("@") or re.search(r"(?i)\bmutation\b", q):
            return [Finding(step, unknown="a graphql mutation names no target the guard can read")]
        return []
    if method == "GET":
        return []
    if "{owner}" in endpoint or "{repo}" in endpoint:
        slug = slug_of(cwd) or "{owner}/{repo}"
        endpoint = endpoint.replace("{owner}/{repo}", slug)
    m = re.match(r"repos/[^/]+/[^/]+/(?:issues|pulls)/(\d+)(?:/|$)", endpoint)
    if m:
        return [Finding(step, "number", m.group(1), "%s %s (#%s)" % (method, endpoint, m.group(1)))]
    m = re.match(r"repos/[^/]+/[^/]+/git/refs/heads/(.+)$", endpoint)
    if m:
        return [Finding(step, "ref", m.group(1), "%s ref %s" % (method, m.group(1)))]
    return [Finding(step, "endpoint", endpoint, "%s %s" % (method, endpoint))]


def judge_delete(args, cwd, worktree, created, unknown_at, hints, step, globbed=lambda i: False):
    out, opts, operands = [], True, 0
    for i, a in enumerate(args):
        if opts and a == "--":
            opts = False
            continue
        if opts and a.startswith("-") and a != "-":
            continue
        operands += 1
        if unknown_at(i):
            h = hints.get(i + 1) or {}
            if h.get("mk") is not None or h.get("env") == "CLAUDE_JOB_DIR":
                if ".." not in (h.get("sfx") or h.get("text") or ""):
                    continue  # a fresh mktemp dir, or this session's job dir
            out.append(Finding(step, unknown="the path %r is filled in at run time" % a))
            continue
        if a == "{}":
            out.append(Finding(step, unknown="the path is supplied at run time (find -exec)"))
            continue
        if a.startswith("~") and not (a == "~" or a.startswith("~/")):
            out.append(Finding(step, unknown="%r is another user's home, resolved at run time" % a))
            continue
        r = raw_abs(a, cwd)
        if r is None:
            out.append(Finding(step, unknown="relative path %r after a directory change the guard cannot follow" % a))
            continue
        # Only a word the extractor marks `,g` is a pattern bash expands (`globbed`); a quoted one (`'x*'`) is the
        # literal name, a partly quoted one (`item'*'?`) is unknown (above).
        hits = [r]
        if globbed(i):
            try:
                hits = bash_glob(a, cwd) or [r]  # no match: bash passes it literally
            except PatternUnknown as e:
                out.append(Finding(step, unknown="the pattern %r uses %s, which the guard does not read" % (a, e)))
                continue
        for h in hits:
            q = effective(h)
            if not os.path.lexists(q):
                continue  # nothing there to delete
            if worktree and q.startswith(worktree + "/"):
                continue  # inside the grant's worktree (the worktree root itself is not)
            if created.path(q):
                continue
            out.append(Finding(step, "path", q, q))
    if operands == 0:
        out.append(Finding(step, unknown="no path in the command: it is supplied at run time (xargs, a pipe)"))
    return out


def judge(payload, inv, grant):
    raw = (payload.get("tool_input") or {}).get("command") or ""
    GLOB_STATE["changed"] = bool(GLOB_STATE_RE.search(raw))
    base = payload.get("cwd") or grant.get("cwd") or None
    worktree = git_out(grant.get("cwd") or base or "/", "rev-parse", "--show-toplevel")
    worktree = os.path.realpath(worktree) if worktree else None
    created = None
    cwds, findings = {}, []

    def cwd_of(scope):
        s = scope
        while True:
            if s in cwds:
                return cwds[s]
            if "." not in s:
                return base
            s = s.rsplit(".", 1)[0]

    for field, words in extract(raw):
        kind, info = parse_field(field)
        if kind == "overflow":
            findings.append(Finding("the command", unknown="the extractor could not read all of it"))
            continue
        if kind != "cmd" or not words:
            continue
        scope, unknown, hints, globs = info
        if 0 in unknown:
            continue  # a name built at run time: not judged (stated residual)
        head = os.path.basename(words[0])
        cwd = cwd_of(scope)
        # PATHNAME EXPANSION (2026-11-24, docs/decisions.md row of that date): a `,g<i>` word is matched
        # against this command's directory. A match leaves it unknown (refused wherever a run-time word is);
        # none reads it as the literal word bash passes. A delete operand is matched by judge_delete itself,
        # which judges each name it matches. A word with pattern characters and no `,g` is either quoted (the
        # literal word) or partly quoted (unknown: MIXED QUOTING in shell-commands.js).
        if globs and head not in ("rm", "rmdir", "unlink"):
            unknown = unknown | {g for g in globs if g < len(words) and glob_matches(words[g], cwd)}
        if head in ("cd", "pushd", "popd"):
            # Track the PHYSICAL directory, which is what the kernel resolves a later relative path
            # against: `cd -P X` (or under `set -P`) follows X's symlinks before its `..`; a logical
            # `cd X` normalises X by spelling first and then enters it. A relative X under CDPATH,
            # `cd -`, `popd` and a run-time X leave the directory unknown.
            flags = [w for w in words[1:] if w.startswith("-") and w != "-"]
            tgt = [w for k, w in enumerate(words[1:], 1) if not w.startswith("-") or w == "-"]
            if head == "popd" or (tgt and (tgt[0] == "-" or (words.index(tgt[0]) in unknown))):
                cwds[scope] = None
            elif not tgt:
                cwds[scope] = HOME
            elif (os.environ.get("CDPATH") or re.search(r"\bCDPATH=", raw)) and \
                    not tgt[0].startswith(("/", "./", "../", "~")) and tgt[0] not in (".", ".."):
                cwds[scope] = None
            else:
                r = raw_abs(tgt[0], cwd)
                physical = any("P" in f[1:] for f in flags if not f.startswith("--")) or \
                    re.search(r"\bset\s+(?:-[a-zA-Z]*P|-o\s+physical)", raw)
                cwds[scope] = None if r is None else os.path.realpath(r if physical else os.path.normpath(r))
            continue
        step = " ".join(words)[:160]
        if head == "git":
            i, gdir = 1, cwd
            while i < len(words) and words[i].startswith("-"):
                w = words[i]
                if w in GIT_VALUE_GLOBALS:
                    if w == "-C" and i + 1 < len(words):
                        r = None if (i + 1) in unknown else raw_abs(words[i + 1], gdir)
                        gdir = os.path.realpath(r) if r else None  # git chdir()s: the kernel resolves it
                    i += 2
                    continue
                i += 1
            gopts, gunknown = words[1:i], any(k in unknown for k in range(1, i))
            if i >= len(words):
                continue
            sub, args, off = words[i], words[i + 1:], i + 1
            ua = lambda k, off=off, unknown=unknown: (k + off) in unknown
            depth, alias_bad = 0, None
            while sub not in GIT_BUILTINS and depth < 5:
                if (i in unknown):
                    alias_bad = "the git subcommand is filled in at run time"
                    break
                al = git_cfg(cwd, gopts, "--get", "alias." + sub)
                if al is None:
                    alias_bad = "git alias %r cannot be looked up (repository named at run time)" % sub
                    break
                if not al:
                    break  # not an alias: an external git-<sub> program, not judged
                if al.startswith("!"):
                    alias_bad = "git alias %r runs a shell command" % sub
                    break
                try:
                    aw = shlex.split(al)
                except ValueError:
                    alias_bad = "git alias %r cannot be read" % sub
                    break
                if not aw or aw[0].startswith("-"):
                    alias_bad = "git alias %r sets options the guard does not follow" % sub
                    break
                n_extra = len(aw) - 1
                sub, args = aw[0], aw[1:] + args
                ua = lambda k, ua=ua, n_extra=n_extra: k >= n_extra and ua(k - n_extra)
                depth += 1
            if alias_bad:
                findings.append(Finding(step, unknown=alias_bad))
                continue
            if sub == "update-ref":
                created = created or Created(payload["transcript_path"], payload.get("tool_use_id"))
                findings += judge_update_ref(args, created, gdir, ua, step)
            if sub == "push":
                findings += judge_push(args, gdir, ua, step, gopts, gunknown, raw, cwd)
            elif sub == "branch":
                created = created or Created(payload["transcript_path"], payload.get("tool_use_id"))
                findings += judge_branch_delete(args, created, gdir, ua, step)
        elif head == "gh":
            i = 1
            while i < len(words) and words[i].startswith("-"):
                i += 2 if words[i] in ("-R", "--repo") else 1
            if i >= len(words):
                continue
            sub, args, off = words[i], words[i + 1:], i + 1
            ua = lambda k, off=off, unknown=unknown: (k + off) in unknown
            if sub not in GH_BUILTINS:
                al = gh_aliases().get(sub)
                if al is not None:
                    if al.startswith("!"):
                        findings.append(Finding(step, unknown="gh alias %r runs a shell command" % sub))
                        continue
                    try:
                        aw = shlex.split(al)
                    except ValueError:
                        aw = []
                    if not aw:
                        findings.append(Finding(step, unknown="gh alias %r cannot be read" % sub))
                        continue
                    n_extra = len(aw) - 1
                    sub, args = aw[0], aw[1:] + args
                    ua = lambda k, ua=ua, n_extra=n_extra: k >= n_extra and ua(k - n_extra)
            if sub in ("pr", "issue"):
                findings += judge_gh_item(sub, args, raw, cwd, ua, step)
            elif sub == "api":
                findings += judge_gh_api(args, raw, cwd, ua, step)
        elif head in ("rm", "rmdir", "unlink"):
            created = created or Created(payload["transcript_path"], payload.get("tool_use_id"))
            ua = lambda k, unknown=unknown: (k + 1) in unknown
            gb = lambda k, globs=globs: (k + 1) in globs
            verb = " ".join([words[0]] + [w for w in words[1:] if w.startswith("-") and w != "--"][:3])
            findings += judge_delete(words[1:], cwd, worktree, created, ua, hints, verb, gb)
    return findings


def refusal(inv, grant, bad, items):
    lines = ["GOODNIGHT SCOPE GUARD: refused under the /dhx:goodnight grant %s (granted %s)." % (inv, grant.get("at")),
             "No recorded scope item targets:"]
    seen = set()
    for f in bad:
        if f.line() not in seen:
            seen.add(f.line())
            lines.append("  - " + f.line())
    lines.append("Under a goodnight grant an outward step is granted only when a recorded SCOPE= item's targets "
                 "(or a --target recorded for it) name it; pushing a repo's main is always allowed.")
    lines.append("Park this step per %s: write it into this session's handoff prompt (the step, its evidence, the "
                 "options with prices, your lean, what it blocks), run `GN checkpoint`, and continue with work that "
                 "does not depend on it." % PARK)
    lines.append("Never record a new scope item after the paste, or a --target the recorded work did not create, "
                 "to get past this refusal.")
    if any(f.unknown for f in bad):
        lines.append("A target known only at run time can be spelled literally in the command so the guard can judge it.")
    if items:
        lines.append("Recorded targets: " + " | ".join("%d. %s" % (n, t or "none named") for n, t in items))
    else:
        lines.append("Recorded targets: none (no scope item recorded for this grant).")
    return "\n".join(lines)


def main():
    try:
        payload = json.loads(sys.stdin.read())
    except ValueError:
        return
    if not isinstance(payload, dict) or payload.get("agent_id") or not payload.get("transcript_path"):
        return
    try:
        gg = load_grant_reader()
        live = live_grant(gg, payload)
    except Exception as e:  # a grant line is in the transcript (the wrapper checked) and cannot be read
        # Held only when the command holds an outward step: the reader is imported from the shared skills
        # tree, so a peer's half-finished edit to it must not refuse every `git status` in every session
        # that once typed /dhx:goodnight. If the command cannot be judged either, it is held.
        try:
            outward = judge(payload, None, {})
        except Exception:
            outward = True
        if outward:
            deny("GOODNIGHT SCOPE GUARD: this session's transcript holds a /dhx:goodnight grant and the guard "
                 "cannot read it (%s: %s). An outward step is held until the reader works: park it per %s."
                 % (type(e).__name__, str(e)[:200], PARK))
        return
    if not live:
        return
    inv, grant = live
    try:
        recs = gg.scope_records(inv)
        items = []
        for n, r in enumerate([r for r in recs if r.get("kind") == "item"], 1):
            t = [str(r.get("targets") or "")] + [str(x.get("target") or "") for x in recs
                                                 if x.get("kind") == "target" and str(x.get("for")) == str(n)]
            items.append((n, " ; ".join(x for x in t if x)))
        findings = judge(payload, inv, grant)
        bad = [f for f in findings if f.unknown or not any(matches(f.kind, f.cand, t) for _, t in items)]
    except Exception as e:
        deny("GOODNIGHT SCOPE GUARD: the guard failed while judging this command under a live /dhx:goodnight grant "
             "(%s: %s). Park the step per %s." % (type(e).__name__, str(e)[:200], PARK))
    if bad:
        deny(refusal(inv, grant, bad, items))


if __name__ == "__main__":
    main()
