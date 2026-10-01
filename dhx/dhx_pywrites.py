"""dhx_pywrites.py — which files an inline Python script WRITES, by AST.

Used by dhx-global-claude-md-write-ask.py for `python -c '…'` and `python - <<EOF`
bodies. Text co-occurrence (a global path somewhere in the script AND a write call
somewhere else) asked on scripts that only quoted the path as data while writing
some other file — 2 of 5 prompts in the 2026-10-01 live sample. Here a write counts
against the file its TARGET expression resolves to.

write_targets(src, cwd, env_vars) -> list of (kind, value), or None when `src` does
not parse as Python (the caller falls back to text co-occurrence):
  ("path", str)    a write whose target resolved to this path string
  ("shell", str)   a shell command the script runs (os.system, subprocess, …)
  ("unknown", "")  a write or a shell-out whose target did not resolve

Resolution is flow-insensitive: a name bound more than once takes every value it was
bound to, and any unresolvable binding makes it unknown. Function parameters,
attributes, subscripts and computed strings are unknown. The caller decides what
unknown means; the hook asks when the script also names a global spelling.
"""
import ast
import os
import shlex

UNRES = object()
WRITE_MODE_CHARS = set("wax+")
PATH_CTORS = {"pathlib.Path", "pathlib.PosixPath", "pathlib.PurePath", "pathlib.PurePosixPath"}
OPEN_FUNCS = {"open", "io.open", "codecs.open", "builtins.open"}
# function -> indices of the positional args it writes (dest-side)
PATH_WRITERS = {
    "os.remove": (0,), "os.unlink": (0,), "os.truncate": (0,),
    "os.rename": (0, 1), "os.replace": (0, 1), "os.renames": (0, 1),
    "os.symlink": (1,), "os.link": (1,),
    "shutil.copy": (1,), "shutil.copy2": (1,), "shutil.copyfile": (1,), "shutil.copytree": (1,),
    "shutil.move": (0, 1), "shutil.rmtree": (0,),
    "os.open": (0,),
}
PATH_METHODS_SELF = {"write_text", "write_bytes", "unlink", "symlink_to", "hardlink_to"}
PATH_METHODS_BOTH = {"rename", "replace"}  # self and arg0 — Path's one-argument form only (str.replace takes two)
SHELL_FUNCS = {"os.system", "os.popen", "subprocess.run", "subprocess.call", "subprocess.check_call",
               "subprocess.check_output", "subprocess.Popen", "subprocess.getoutput",
               "subprocess.getstatusoutput", "os.execv", "os.execvp", "os.execl", "os.execlp",
               "os.spawnv", "os.spawnvp", "pty.spawn"}


def _lift1(xs, fn):
    return {fn(x) if isinstance(x, str) else UNRES for x in xs}


def _lift2(xs, ys, fn):
    return {fn(x, y) if isinstance(x, str) and isinstance(y, str) else UNRES for x in xs for y in ys}


def _join_all(base, parts):
    out = base
    for p in parts:
        out = _lift2(out, p, os.path.join)
    return out


class _Resolver:
    def __init__(self, tree, cwd, env_vars):
        self.cwd = cwd if isinstance(cwd, str) else None
        self.env_vars = env_vars
        self.alias = {}
        self.binds = {}
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for a in node.names:
                    self.alias[a.asname or a.name.split(".")[0]] = a.name if a.asname else a.name.split(".")[0]
            elif isinstance(node, ast.ImportFrom) and node.module:
                for a in node.names:
                    self.alias[a.asname or a.name] = f"{node.module}.{a.name}"
        # Bindings in source order; a later pass sees earlier ones (and itself, unresolved).
        assigns = sorted((n for n in ast.walk(tree) if isinstance(n, (ast.Assign, ast.AnnAssign, ast.AugAssign,
                          ast.For, ast.With, ast.NamedExpr, ast.arguments))),
                         key=lambda n: (getattr(n, "lineno", 0), getattr(n, "col_offset", 0)))
        for n in assigns:
            if isinstance(n, ast.Assign):
                for t in n.targets:
                    self._bind(t, n.value)
            elif isinstance(n, ast.AnnAssign) and n.value is not None:
                self._bind(n.target, n.value)
            elif isinstance(n, ast.AugAssign):
                self._bind_vals(n.target, {UNRES})
            elif isinstance(n, ast.NamedExpr):
                self._bind(n.target, n.value)
            elif isinstance(n, ast.For):
                it = n.iter
                if isinstance(it, (ast.List, ast.Tuple, ast.Set)):
                    vals = set()
                    for e in it.elts:
                        vals |= self.values(e)
                    self._bind_vals(n.target, vals)
                else:
                    self._bind_vals(n.target, {UNRES})
            elif isinstance(n, ast.With):
                for item in n.items:
                    if item.optional_vars is not None:
                        self._bind_vals(item.optional_vars, {UNRES})
            elif isinstance(n, ast.arguments):
                for a in n.posonlyargs + n.args + n.kwonlyargs + [x for x in (n.vararg, n.kwarg) if x]:
                    self.binds.setdefault(a.arg, set()).add(UNRES)

    def _bind(self, target, value):
        if isinstance(target, (ast.Tuple, ast.List)) and isinstance(value, (ast.Tuple, ast.List)) \
                and len(target.elts) == len(value.elts):
            for t, v in zip(target.elts, value.elts):
                self._bind(t, v)
            return
        self._bind_vals(target, self.values(value) if isinstance(target, ast.Name) else {UNRES})

    def _bind_vals(self, target, vals):
        if isinstance(target, ast.Name):
            self.binds.setdefault(target.id, set()).update(vals or {UNRES})
        elif isinstance(target, (ast.Tuple, ast.List)):
            for t in target.elts:
                self._bind_vals(t, {UNRES})

    def dotted(self, node):
        parts = []
        while isinstance(node, ast.Attribute):
            parts.append(node.attr)
            node = node.value
        if not isinstance(node, ast.Name):
            return None
        head = self.alias.get(node.id, node.id)
        return ".".join([head] + parts[::-1])

    def values(self, node, depth=0):
        """Set of possible string values (UNRES for unknown)."""
        if depth > 12:
            return {UNRES}
        v = lambda n: self.values(n, depth + 1)  # noqa: E731
        if isinstance(node, ast.Constant):
            return {node.value} if isinstance(node.value, str) else {UNRES}
        if isinstance(node, ast.Name):
            return set(self.binds.get(node.id) or {UNRES})
        if isinstance(node, ast.JoinedStr):
            out = {""}
            for part in node.values:
                out = _lift2(out, v(part.value) if isinstance(part, ast.FormattedValue) else v(part),
                             lambda a, b: a + b)
            return out
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
            return _lift2(v(node.left), v(node.right), lambda a, b: a + b)
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            return _lift2(v(node.left), v(node.right), os.path.join)
        if isinstance(node, ast.Subscript) and self.dotted(node.value) == "os.environ":
            return self._env(node.slice)
        if isinstance(node, ast.Call):
            return self._call_values(node, v)
        return {UNRES}

    def _env(self, key_node):
        key = key_node.value if isinstance(key_node, ast.Constant) else None
        if key == "HOME":
            return {os.path.expanduser("~")}
        val = self.env_vars.get(key) if isinstance(key, str) else None
        return {val} if isinstance(val, str) else {UNRES}

    def _call_values(self, node, v):
        name = self.dotted(node.func) or ""
        args = node.args
        if name == "os.path.expanduser" and args:
            return _lift1(v(args[0]), os.path.expanduser)
        if name in ("os.path.join", "posixpath.join") and args:
            return _join_all({""}, [v(a) for a in args])
        if name in ("os.path.abspath", "os.path.realpath", "os.path.normpath") and args:
            return _lift1(v(args[0]), self._abs)
        if name in ("os.fspath", "str") and args:
            return v(args[0])
        if name in ("os.environ.get", "os.getenv") and args:
            return self._env(args[0])
        if name == "os.getcwd":
            return {self.cwd} if self.cwd else {UNRES}
        if name in PATH_CTORS or name in ("Path", "PosixPath"):
            return _join_all({""}, [v(a) for a in args]) if args else {"."}
        if name.endswith("Path.home"):
            return {os.path.expanduser("~")}
        if name.endswith("Path.cwd"):
            return {self.cwd} if self.cwd else {UNRES}
        if isinstance(node.func, ast.Attribute):
            recv, meth = node.func.value, node.func.attr
            if meth == "expanduser":
                return _lift1(v(recv), os.path.expanduser)
            if meth in ("resolve", "absolute"):
                return _lift1(v(recv), self._abs)
            if meth == "joinpath":
                return _join_all(v(recv), [v(a) for a in args])
            if meth == "with_name" and args:
                return _lift2(v(recv), v(args[0]), lambda x, y: os.path.join(os.path.dirname(x), y))
        return {UNRES}

    def _abs(self, p):
        if os.path.isabs(p):
            return os.path.normpath(p)
        return os.path.normpath(os.path.join(self.cwd, p)) if self.cwd else p


def _mode_writes(node):
    if node is None:
        return False
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return bool(WRITE_MODE_CHARS & set(node.value))
    return True  # computed mode: assume it can write


def _kw(call, name):
    return next((k.value for k in call.keywords if k.arg == name), None)


def write_targets(src, cwd, env_vars):
    try:
        tree = ast.parse(src)
    except (SyntaxError, ValueError):
        return None
    r = _Resolver(tree, cwd, env_vars)
    out = []

    def add(kind, vals):
        for val in vals:
            out.append(("unknown", "") if val is UNRES else (kind, val))

    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        name = r.dotted(node.func)
        args = node.args
        if name in OPEN_FUNCS:
            mode = args[1] if len(args) > 1 else _kw(node, "mode")
            target = args[0] if args else _kw(node, "file")
            if _mode_writes(mode) and target is not None:
                add("path", r.values(target))
            continue
        if name == "fileinput.input":
            inplace = _kw(node, "inplace")
            if isinstance(inplace, ast.Constant) and inplace.value:
                target = args[0] if args else _kw(node, "files")
                add("path", r.values(target) if target is not None else {UNRES})
            continue
        if name in PATH_WRITERS:
            for i in PATH_WRITERS[name]:
                if i < len(args):
                    add("path", r.values(args[i]))
                elif not args:
                    add("path", {UNRES})
            continue
        if name in SHELL_FUNCS:
            cmd = args[0] if args else _kw(node, "args")
            if isinstance(cmd, (ast.List, ast.Tuple)):
                words = [next(iter(p)) for p in (r.values(e) for e in cmd.elts) if len(p) == 1]
                strs = [w for w in words if isinstance(w, str)]
                if len(strs) == len(cmd.elts):
                    out.append(("shell", shlex.join(strs)))
                else:
                    out.append(("unknown", ""))
            elif cmd is not None:
                add("shell", r.values(cmd))
            else:
                out.append(("unknown", ""))
            continue
        if isinstance(node.func, ast.Attribute):
            meth, recv = node.func.attr, node.func.value
            if meth == "open" and name not in OPEN_FUNCS:
                mode = args[0] if args else _kw(node, "mode")
                if _mode_writes(mode) if mode is not None else False:
                    add("path", r.values(recv))
            elif meth in PATH_METHODS_SELF:
                add("path", r.values(recv))
            elif meth in PATH_METHODS_BOTH and len(args) == 1 and not node.keywords:
                add("path", r.values(recv))
                if args:
                    add("path", r.values(args[0]))
    return out
