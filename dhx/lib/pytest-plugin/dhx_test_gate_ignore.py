"""dhx_test_gate_ignore — pytest plugin: skip what git ignores in a config-less run.

Loaded only by dhx/dhx-test-gate.sh (`-p dhx_test_gate_ignore`, this directory
prepended to PYTHONPATH), and only for its ambient branch: no pytest config the
gate can see, no `target`, inside a git work tree. See the gate's
`# --- Ambient pytest` block and the docs/decisions.md 2026-10-14 row.

With no config, pytest walks every directory its default norecursedirs does not
name, so a gitignored scratch, fixture or plugin-cache tree holding one
unparseable file interrupts collection and blocks the stop. This plugin asks git
once for the ignored entries under the invocation directory (`git ls-files
--others --ignored --exclude-standard --directory`, NUL-delimited) and answers
pytest_ignore_collect from a set:

- O(1) per visited path. pytest's own `--ignore` re-resolves every value on every
  path it visits (cost = visited paths x entries: 156 entries took forgefinder's
  collection from 1.3 s to 8.6 s), and a long list overflows the exec limit.
- Every entry counts, whatever its extension: a tracked conftest.py may collect
  non-.py files, and git prints an ignored directory SYMLINK without a slash.
- Tracked files are never in git's listing (a file force-added under an ignored
  directory makes git list that directory's ignored entries one by one), and an
  untracked file that is not ignored is never in it either.
- A nested repository or submodule is opaque to the parent's listing; its own
  ignored entries are read when collection first reaches it.
- Inert when pytest resolved a config file anyway (an ancestor pytest.ini, a
  tox.ini): a repo with a config owns its collection scope.
- Fails open: if git fails, nothing is excluded (the pre-2026-10-14 behaviour)
  and one line goes to stderr, where a blocking run's tail will show it.
- pytest < 7 lacks the `collection_path` hook argument; there the hook takes the
  legacy py.path `path` argument instead (an argument the spec does not name
  would fail registration, and a load error would block). Probed under pytest
  6.0.2, 6.2.5, 7.0.1 and 8.4.2 (2026-10-14).

Residual: an ignored conftest.py inside a directory pytest does collect may still
load, because pytest loads initial conftests before it asks this hook.
"""

import os
import subprocess
import sys

import pytest

_ignored = set()
_scanned = set()
_active = False


def _scan(repo_dir):
    """Add repo_dir's git-ignored entries (absolute, lexical) to the set."""
    if repo_dir in _scanned:
        return
    _scanned.add(repo_dir)
    try:
        out = subprocess.run(
            ["git", "-C", repo_dir, "ls-files", "-z", "--others", "--ignored",
             "--exclude-standard", "--directory"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=60, check=True,
        ).stdout
    except (OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write(
            "dhx-test-gate: git ignored-path listing failed in %s (%s); "
            "nothing excluded there\n" % (repo_dir, exc.__class__.__name__))
        return
    root = os.path.normpath(repo_dir)
    for raw in out.split(b"\0"):
        if not raw:
            continue
        path = os.path.normpath(os.path.join(root, os.fsdecode(raw)))
        # Never the scanned directory itself or anything above it: `./` would
        # exclude the whole run and turn every failure into "no tests ran".
        if path == root or not path.startswith(root + os.sep):
            continue
        _ignored.add(path)


def pytest_configure(config):
    global _active
    # config.inipath arrived in pytest 6.1; 6.0 names it config.inifile. Read the
    # old name only when the new one is absent: pytest 7 deprecates `inifile`.
    if hasattr(config, "inipath"):
        inifile = config.inipath
    else:
        inifile = getattr(config, "inifile", None)
    if inifile is not None:
        return
    _active = True
    _scan(str(config.invocation_params.dir))


def _decide(path):
    if not _active:
        return None
    if path in _ignored:
        return True
    # A nested repository is opaque to its parent's listing: read its own
    # ignored entries before pytest recurses into it.
    if path not in _scanned and os.path.lexists(os.path.join(path, ".git")):
        _scan(path)
    return None


if int(pytest.__version__.split(".")[0]) >= 7:

    def pytest_ignore_collect(collection_path):
        return _decide(str(collection_path))

else:

    def pytest_ignore_collect(path):
        return _decide(str(path))
