"""dhx_test_gate_observer — pytest plugin: a run record the test gate can trust.

Loaded by dhx/dhx-test-gate.sh on every pytest run (`-p dhx_test_gate_observer`,
this directory prepended to PYTHONPATH) with DHX_TEST_GATE_OBS naming a fresh
file in the gate's temp dir. Inert when that variable is unset. See the gate's
`# --- pytest: selected tests, then the sweep` block and the docs/decisions.md
2026-10-14 verification-outcomes row.

pytest's exit code cannot tell the gate three things it needs:
- a failure that happened BEFORE the resource budget killed the run (the kill's
  143/137 hides it, and the captured output loses its tail to buffering);
- whether any test body ran at all (an all-skipped or all-deselected run exits 0);
- whether the run finished (a run that never reached its end must not read as
  a pass).

So each event is appended to the record as it happens, one line each, the file
opened and closed per write so a SIGKILL loses nothing already written:

    start                    plugin configured
    collected <n>            items left after deselection
    item <nodeid>            one per item the run loop starts with, in one batch
    deselected <n>           items deselected (config -m/-k, --lf, …)
    begin <nodeid>           a test's setup phase reported (any outcome)
    ran                      a test's call phase executed (pass or fail)
    skip                     a test was skipped (incl. xfail)
    fail <nodeid>            a failed setup/call/teardown, or a collection error
    file <abs path>          a test file at least one of whose tests ran (once)
    done <nodeid>            a test's teardown phase reported (any outcome)
    end <exitstatus>         session finished

The gate treats a record with no `start` as "not verified", never as a pass,
reads every `item` against a `done` (and, where no `item` was recorded, every
`begin` against a `done` and `collected` against ran + skip) to tell a run that
stopped early with exit 0 — completion is by identity, never by counting: an
extra call report (pytest-subtests) inflates `ran`, a repeated nodeid shares a
name, and a `pytest.exit(returncode=0)` in a fixture's setup or teardown leaves
a test that never finished (2026-10-14 close review, rounds 2-4) — and reads the `file` lines to name a test file this turn wrote that never ran.

Inert inside a pytest-xdist worker (its config carries `workerinput`): the
controller receives every worker's reports through the same hooks, so a worker
writing too would record each test twice and add a `start` per worker, which
the gate reads as a nested session (measured 2026-10-14, xdist 3.8: `-n 2` →
3 starts, 12 `ran` for 6 tests).
Only stable hook names are used (pytest_runtest_logreport, pytest_collectreport,
pytest_deselected, pytest_collection_finish, pytest_runtestloop,
pytest_sessionfinish), all present with these argument names from pytest 6.0
through 8.x.

The `item` lines are written when the run loop starts, not at collection
finish: a conftest wrapper around pytest_collection_finish can still change
session.items after every implementation of that hook ran (2026-10-14 close
review, round 5). Code inside the pytest process can also write this record
directly, so it is trusted, not defended against: the record is a witness of
what pytest did, not a seal against the suite's own plugins.
"""

import os

import pytest

_path = os.environ.get("DHX_TEST_GATE_OBS") or None
_root = None
_files = set()


def _write(line):
    global _path
    if not _path:
        return
    try:
        with open(_path, "a", encoding="utf-8", errors="replace") as fh:
            fh.write(line.replace("\n", " ") + "\n")
    except OSError:
        # A record that stops mid-run reads as "not verified" at the gate;
        # never raise into the test session.
        _path = None


def _write_many(lines):
    # One open for the whole batch: a 10k-item suite must not cost 10k opens.
    global _path
    if not _path:
        return
    try:
        with open(_path, "a", encoding="utf-8", errors="replace") as fh:
            for line in lines:
                fh.write(line.replace("\n", " ") + "\n")
    except OSError:
        _path = None


def pytest_configure(config):
    global _path, _root
    if hasattr(config, "workerinput"):
        _path = None
        return
    _root = str(getattr(config, "rootpath", None) or config.rootdir)
    _write("start")


def pytest_deselected(items):
    _write("deselected %d" % len(items))


def pytest_collection_finish(session):
    _write("collected %d" % len(session.items))


@pytest.hookimpl(tryfirst=True)
def pytest_runtestloop(session):
    # The items the loop will run, after every collection hook (wrappers
    # included). An xdist controller's list is empty: nothing is written and
    # the gate falls back to counting there.
    if session.items:
        _write_many("item %s" % it.nodeid for it in session.items)


def pytest_collectreport(report):
    if report.failed:
        _write("fail %s" % (report.nodeid or "<collection>"))


def _ran_file(nodeid):
    part = (nodeid or "").split("::", 1)[0]
    if not part or not _root or part in _files:
        return
    _files.add(part)
    _write("file %s" % os.path.normpath(os.path.join(_root, part)))


def pytest_runtest_logreport(report):
    if report.when == "setup":
        _write("begin %s" % report.nodeid)
    if report.when == "call":
        if report.skipped:
            _write("skip")
            return
        _write("ran")
        _ran_file(report.nodeid)
        if report.failed:
            _write("fail %s" % report.nodeid)
        return
    if report.skipped and report.when == "setup":
        _write("skip")
    elif report.failed:
        _write("fail %s" % report.nodeid)
    if report.when == "teardown":
        _write("done %s" % report.nodeid)


def pytest_sessionfinish(session, exitstatus):
    _write("end %d" % int(exitstatus))
