#!/usr/bin/env python3
"""guard_deadline.py — the whole-guard deadline every Bash guard that runs the extractor shares.
Patterns: HP-088 (no onFailure: a PreToolUse timeout lets the call run, so a guard must decide before 5 s),
          HP-091 (per-thread schedstat on-CPU time and the minor-fault count, frozen by SIGSTOP;
                  PR_SET_CHILD_SUBREAPER keeps orphans in reach)

Ruling: docs/decisions.md § "Brief 1's follow-ups ruled … (2026-10-14)" item 2 — a guard fails
closed on its own deadline, and only when the INPUT made it overrun; a host stall stays fail-open.
The classifier is the operator's 2026-10-15 ruling (decisions.md Post-Audit row of that date), with
the minor-fault term of 2026-10-29 (the row of that date). Its threshold, tests and wording were ruled
at the steer point this release records:
presteer-evidence: reports/2026-10-29-presteer-minflt-escape-evidence/presteer-release-1.json
The cut log (CUT LOG below) and its two steer-point choices (probes point XDG_STATE_HOME outside $HOME;
records carry the cutoff in force) are the 2026-10-30 row's:
presteer-evidence: reports/2026-10-30-presteer-guard-deadline-cut-log-evidence/presteer-release-1.json

The supervisor runs a guard's expensive part (everything after its prefilter) as a watched child
in its own process group, with two cutoffs measured from the guard script's first line
(DHX_GUARD_T0, an `$EPOCHREALTIME` the script exports):

  ANALYSIS  3.5 s  the watched group is stopped, sampled, then killed;
  VERDICT   4.5 s  the guard's fallback and its verdict must be out; nothing waits on a killed
                   process past it (CC kills the hook at 5 s and then ALLOWS the call).

INPUT OR HOST. At the analysis cutoff the supervisor SIGSTOPs the watched group, stamps the
window, and only then reads /proc, so every counter it reads is frozen at the window's end. For
each LIVE process of the group (a zombie or a reaped helper does not count) it sums the on-CPU
time of its threads (`/proc/<pid>/task/<tid>/schedstat` field 1). X is the largest such sum, the
process holding it the culprit. The cut is INPUT-caused iff X >= 1.5 s AND the culprit either spent
>= 80% of its CPU in user mode or took >= 50,000 minor page faults. Everything else is a HOST
stall: allow. The user-share test keeps memory reclaim on the stall side (reclaim charges the
faulting process system time), but an input that makes its process allocate heavily spends its
CPU in the kernel too, faulting in fresh pages: `git reset --hard HEAD~1; echo 'a'"b"` x36,000 read
X 1.73-1.98 s at 30% user and was allowed until the fault term (2026-10-29, load ~80). A minor
fault counts memory the process touched, which host contention barely moves where it moves time:
a benign extractor takes 4-5 K, still ~10 K squeezed into a few MB of cgroup memory (thrash shows as
major faults there), against 0.3-0.9 M for that input; the exception is the swap cache (below). Major faults, run-queue wait, pressure stall
information and the supervisor's own poll lateness are traced, never decide: a cold file read takes
major faults and then computes; on a saturated core a cheap command waits in the run queue as long
as a busy one does (2026-10-15 replay: `git rev-parse` 2.40 s window, 0.37 s CPU), and a window the
host shortened before the supervisor started cannot hold 1.5 s of CPU. A kernel without per-thread
schedstat (CONFIG_SCHED_INFO off) reads X = 0: every cut is a stall — fail-open, the side that
cannot refuse in error. Accepted residuals: a pathological input whose process gets under ~45% of a
CPU, and one spread over many short-lived children, read as stalls (2026-10-15 ruling); a process
whose working set the host keeps reclaiming refaults from the swap cache as MINOR faults (68 K in a
3.5 s window, 256 MB looped in a 64 MB cgroup), so one that also reached X >= 1.5 s would read as
input (2026-10-29 ruling).

SUBREAPER. The supervisor marks itself PR_SET_CHILD_SUBREAPER before it starts the child, so a
grandchild orphaned by the kill (node under the git guard's bash) is reparented here and reaped,
never left to init mid-verdict. A descendant that leaves the process group (setsid) escapes the
stop, the kill and the count: the count is a LOWER bound, which can only move a verdict toward
allow, the stall side.

BOUND TO THE SUPERVISOR. The watched group is a process group of its own, so a kill aimed at the
supervisor's group (a probe's `timeout`, CC's kill of a hook past 5 s) never reaches it. Its leader
holds PR_SET_PDEATHSIG = SIGTERM and kills its whole group on that signal (_bind_to_parent), so the
supervisor's death, SIGKILL included, takes the group with it. For the CLI the leader is a small fork
of this process that runs argv as its child and exits with argv's status: an exec'd guard could not
carry the handler.

BOUNDED. No wait is unbounded: after the kill, reaping stops at the verdict cutoff less a margin
and any straggler is abandoned (it is reparented to init when this process exits).

CUT LOG. Every cut (input or stall, never a finished run) appends one JSON line to
${XDG_STATE_HOME:-$HOME/.local/state}/dhx/guard-deadline-cuts.jsonl: the time, the guard, the outcome,
the window, the analysis cutoff in force, load1, and the culprit's comm, run, wait, utime, stime,
minflt and majflt. Never command text (it can carry secrets). It is written after classify() has fixed
the verdict, by a forked child the supervisor never waits for (it holds none of the supervisor's
descriptors), so no filesystem stall can delay the verdict; every error is swallowed. Bounded: past
CUTLOG_MAX the file moves to `.1` (one generation; a failed move skips the record; two cuts rotating
at once can lose one generation). Path-safe: both variables are environment a settings `env` entry can
plant, so the directory must lie under $HOME and is walked from $HOME one component at a time with
O_NOFOLLOW ($HOME itself included), every later step relative to that walk's fd; the file opens
O_APPEND | O_NOFOLLOW, is created 0600, and must be a regular file this user owns. Probes point
XDG_STATE_HOME outside $HOME, which this rule refuses, so a probe cut never reaches the operator's log.
The culprit is never the CLI's own group leader (BOUND TO THE SUPERVISOR) while another live process
remains: on a stall both sit near 0 s and the leader won the pick about a third of the time, naming the
guard as its own stall's culprit (2026-10-30). The leader's pid is classify()'s `exclude`, so it leaves
the verdict's pick too, which moves a verdict only when the leader itself ran >= X_MIN_S; its whole
work is a fork and a waitpid (~1 ms). Its CPU stays in the group's `cpu`.
When the leader is the group's last live process (the command exited, a zombie it has not yet reaped)
the record names the leader, the only process the stop found, never null. supervise_fork's leader IS
the watched work and stays in the pick.

Two entry points:
  supervise_fork(fn)   (Python, the scope analyzer) fork; the child runs fn(latch) in its own
                       group. latch(text) relays a deny reason to the parent the moment it is
                       found (one newline-terminated record, flushed, on a private pipe); the
                       parent keeps every complete record it reads, whatever the outcome.
  CLI `run -- argv…`   (bash guards) exec argv as the watched child, stdin / stdout / stderr
                       passed through. Exit status: the child's own when it finished; RC_INPUT
                       (97) on an input-caused overrun; RC_STALL (98) on a host stall.

Probe-only seams (CC sets neither; the agent's command cannot reach a hook's environment):
  DHX_GUARD_DEADLINE_S="<analysis>,<verdict>"  shorter cutoffs for stub-extractor cells, CLAMPED to
                           analysis 2.0-3.5 s (verdict >= analysis + 0.3 s): an environment CC
                           inherits is one a settings `env` entry can plant, and a cut too short
                           to hold X_MIN_S of CPU would read every overrun as a stall (allow). An
                           ordinary analysis finishes far inside 2.0 s (0 of 490,548 calls over
                           130 ms of extraction in 60 days), so the floor leaves only shortening
                           that ends a CPU-busy run — refused — never a skipped one;
  DHX_GUARD_TRACE=<file>   append one JSON line per supervised run (outcome, window, group CPU, and
                           at a cut the culprit, poll lateness and pressure deltas) to an EXISTING
                           regular file under the temp dir (no symlink followed), which the cost
                           cells and the corpus replay read.
"""
import ctypes
import json
import os
import re
import resource
import select
import signal
import stat
import sys
import tempfile
import time

ANALYSIS_S = 3.5
VERDICT_S = 4.5
ANALYSIS_FLOOR_S = 2.0
X_MIN_S = 1.5
USER_MIN = 0.8
MINFLT_MIN = 50_000
REAP_MARGIN_S = 0.15
CUTLOG_NAME = "guard-deadline-cuts.jsonl"
CUTLOG_MAX = 1 << 20
RC_INPUT = 97
RC_STALL = 98
RECORD_MAX = 4096
TICK = os.sysconf("SC_CLK_TCK")


def _t0():
    try:
        return float(os.environ.get("DHX_GUARD_T0", ""))
    except ValueError:
        return time.time()


def _spans():
    """(analysis, verdict) seconds after DHX_GUARD_T0, the probe seam clamped."""
    a, v = ANALYSIS_S, VERDICT_S
    spec = os.environ.get("DHX_GUARD_DEADLINE_S", "")
    if spec:
        try:
            a, v = (float(x) for x in spec.split(",", 1))
        except ValueError:
            pass
    a = min(max(a, ANALYSIS_FLOOR_S), ANALYSIS_S)
    v = min(max(v, a + 0.3), VERDICT_S)
    return a, v


def cutoffs():
    """(analysis_at, verdict_at) as time.time() epochs, from DHX_GUARD_T0."""
    a, v = _spans()
    t0 = _t0()
    return t0 + a, t0 + v


def _bind_to_parent(parent):
    """In the watched group's leader: take the whole group down when the supervisor dies, whatever
    killed it (a probe's `timeout`, CC's own kill of a hook past 5 s; SIGKILL included). The group is
    its own process group so the cut can stop and kill it, which also means a kill aimed at the
    supervisor's group never reaches it. PR_SET_PDEATHSIG turns the supervisor's death into a SIGTERM
    here; the handler kills the group. A supervisor already gone before the prctl took effect is
    caught by the getppid check."""
    def down(_sig, _frame):
        try:
            os.killpg(0, signal.SIGKILL)
        finally:
            os._exit(1)

    signal.signal(signal.SIGTERM, down)
    try:
        ctypes.CDLL(None, use_errno=True).prctl(1, signal.SIGTERM, 0, 0, 0)  # PR_SET_PDEATHSIG
    except (OSError, AttributeError):
        pass
    if os.getppid() != parent:
        down(None, None)


def _subreaper():
    try:
        ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER
    except (OSError, AttributeError):
        pass


def classify(procs, exclude=None):
    """The ruled rule, pure. procs: per-process samples {pid, run, utime, stime, minflt, …} of the live
    group. exclude: a pid out of the pick (the CLI's own leader) while any other live process remains.
    → (kind, culprit): "input" iff the process with the most on-CPU time ran >= X_MIN_S and either
    spent >= USER_MIN of its CPU in user mode or took >= MINFLT_MIN minor faults; else "stall".
    culprit is that process's sample, or None. A sample without minflt counts 0."""
    pool = [p for p in procs if p.get("pid") != exclude] if exclude is not None else procs
    culprit = max(pool or procs, key=lambda p: p["run"], default=None)
    if culprit is None or culprit["run"] < X_MIN_S:
        return "stall", culprit
    if culprit.get("minflt", 0) >= MINFLT_MIN:
        return "input", culprit
    cpu = culprit["utime"] + culprit["stime"]
    if cpu <= 0 or culprit["utime"] / cpu < USER_MIN - 1e-9:  # tick-derived floats: 2.4 / 3.0 < 0.8
        return "stall", culprit
    return "input", culprit


def _sample(pgid):
    """Per-process samples of group pgid's LIVE processes (zombies skipped) and the CPU their
    already-reaped children left. Call with the group stopped, so nothing read here still moves."""
    procs, kids = [], 0.0
    try:
        with open("/proc/uptime") as f:
            up = float(f.read().split()[0])
    except (OSError, ValueError, IndexError):
        up = 0.0
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            with open(f"/proc/{p}/stat") as f:
                st = f.read()
            fl = st[st.rindex(")") + 2:].split()
            if int(fl[2]) != pgid or fl[0] in ("Z", "X"):  # field 5 pgrp; field 3 state
                continue
            run = wait = 0.0
            for tid in os.listdir(f"/proc/{p}/task"):
                try:
                    with open(f"/proc/{p}/task/{tid}/schedstat") as f:
                        r, q, _ = f.read().split()
                except (OSError, ValueError):
                    continue  # a thread that exited mid-walk
                run += int(r) / 1e9
                wait += int(q) / 1e9
            kids += (int(fl[13]) + int(fl[14])) / TICK  # fields 16-17, cutime cstime
            procs.append({"pid": int(p), "comm": st[st.index("(") + 1:st.rindex(")")][:16],
                          "life": round(up - int(fl[19]) / TICK, 3) if up else None,
                          "run": run, "wait": wait,
                          "utime": int(fl[11]) / TICK, "stime": int(fl[12]) / TICK,  # fields 14-15
                          "minflt": int(fl[7]), "majflt": int(fl[9])})  # fields 10, 12
        except (OSError, ValueError, IndexError):
            continue
    return procs, kids


def _reaped_cpu():
    ru = resource.getrusage(resource.RUSAGE_CHILDREN)
    return ru.ru_utime + ru.ru_stime


PSI = (("cpu", "/proc/pressure/cpu"), ("memory", "/proc/pressure/memory"))


def _psi():
    """{"cpu_some": µs, …} pressure totals, host-wide; {} where PSI is off. Diagnosis only."""
    out = {}
    for name, path in PSI:
        try:
            with open(path) as f:
                for line in f:
                    kind, *kv = line.split()
                    out[f"{name}_{kind}"] = int(dict(x.split("=", 1) for x in kv)["total"])
        except (OSError, ValueError, KeyError):
            continue
    return out


def _pct(xs, q):
    xs = sorted(xs)
    return xs[int(q * (len(xs) - 1))] if xs else 0.0


def _reap(child, until):
    """Reap the child and any orphan reparented here, never past `until`. → child's status or None."""
    status = None
    while True:
        try:
            pid, st = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return status
        if pid == child:
            status = st
        if pid == 0:
            if time.time() >= until:
                return status
            time.sleep(0.005)


def _trace(rec):
    """Append rec to DHX_GUARD_TRACE — only an EXISTING regular file under the temp dir, never through
    a symlink: the variable is environment a settings `env` entry could plant, so it must not reach
    a file such as ~/.bashrc."""
    path = os.environ.get("DHX_GUARD_TRACE")
    if not path:
        return
    tmp = os.path.realpath(tempfile.gettempdir()) + os.sep
    if not os.path.realpath(path).startswith(tmp):
        return
    try:
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    except OSError:
        return
    try:
        if stat.S_ISREG(os.fstat(fd).st_mode):
            os.write(fd, (json.dumps(rec) + "\n").encode())
    except OSError:
        pass
    finally:
        os.close(fd)


def _cutlog_dir_fd():
    """An O_DIRECTORY fd on the cut log's directory, or None. The path must lie under $HOME; it is walked
    from $HOME one component at a time with O_NOFOLLOW ($HOME itself included), each missing component
    made 0700 relative to its parent's fd, so no symlink at or below $HOME is followed and no component
    can be swapped between a check and its use. Raises on any refusal the walk meets."""
    home = os.environ.get("HOME", "")
    if not os.path.isabs(home):
        return None
    home = os.path.normpath(home)
    base = os.environ.get("XDG_STATE_HOME", "")
    if not os.path.isabs(base):  # the XDG spec ignores a relative value
        base = os.path.join(home, ".local", "state")
    rel = os.path.relpath(os.path.normpath(os.path.join(base, "dhx")), home)
    if rel in (os.curdir, os.pardir) or rel.startswith(os.pardir + os.sep):
        return None
    dflags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    fd = os.open(home, dflags)
    try:
        for part in rel.split(os.sep):
            try:
                nfd = os.open(part, dflags, dir_fd=fd)
            except FileNotFoundError:
                os.mkdir(part, 0o700, dir_fd=fd)
                nfd = os.open(part, dflags, dir_fd=fd)
            os.close(fd)
            fd = nfd
        return fd
    except BaseException:
        os.close(fd)
        raise


def _cutlog(fields, culprit):
    """Append one cut record (CUT LOG in the module docstring) from a forked child that nobody waits
    for, so no filesystem stall can reach the verdict; the reap loop collects it if it is done in time,
    init otherwise. The child holds none of the supervisor's descriptors (a pipe the hook's reader
    waits on would keep the hook open). Never raises."""
    try:
        if os.fork():
            return
    except OSError:
        return
    try:
        nul = os.open(os.devnull, os.O_RDWR)
        for f in (0, 1, 2):
            os.dup2(nul, f)
        os.closerange(3, os.sysconf("SC_OPEN_MAX"))
        rec = {"ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), **fields, "load1": _load1(),
               "x": None if culprit is None else {
                   k: (round(culprit[k], 3) if k in ("run", "wait") else culprit[k])
                   for k in ("comm", "run", "wait", "utime", "stime", "minflt", "majflt")}}
        line = (json.dumps(rec, separators=(",", ":")) + "\n").encode()
        dfd = _cutlog_dir_fd()
        if dfd is None:
            return
        flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
        for _ in range(2):
            fd = os.open(CUTLOG_NAME, flags, 0o600, dir_fd=dfd)
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
                    return
                if st.st_size + len(line) <= CUTLOG_MAX:
                    os.write(fd, line)
                    return
            finally:
                os.close(fd)
            # A failed move raises: the record is skipped and the bound holds.
            os.replace(CUTLOG_NAME, CUTLOG_NAME + ".1", src_dir_fd=dfd, dst_dir_fd=dfd)
    except BaseException:  # noqa: BLE001 — a log must never change or delay a verdict
        pass
    finally:
        os._exit(0)


def _load1():
    try:
        with open("/proc/loadavg") as f:
            return float(f.read().split()[0])
    except (OSError, ValueError, IndexError):
        return None


class Outcome:
    """kind: done | input | stall. status: the child's exit code when done. wall: the window (start
    to the stop, or to exit). cpu: the group's CPU. x: the culprit's on-CPU seconds at a cut."""

    def __init__(self, kind, status=None, records=(), out=b"", err=b"", wall=0.0, cpu=0.0, x=0.0):
        self.kind, self.status, self.records = kind, status, list(records)
        self.out, self.err, self.wall, self.cpu, self.x = out, err, wall, cpu, x


def _watch(pid, fds, start, label, feed=None, ru0=0.0, psi0=None, leader=None):
    """Drain fds (and feed the child's stdin) until the child exits or the analysis cutoff,
    then classify. feed: (fd, bytes) written without blocking, closed when done. ru0 / psi0: this
    process's reaped-children CPU and the pressure totals when the child started. leader: the CLI's
    own group leader, kept out of the culprit pick (CUT LOG). → Outcome."""
    analysis_at, verdict_at = cutoffs()
    cut_s = _spans()[0]  # the analysis cutoff in force, for the cut log
    bufs = {fd: bytearray() for fd in fds.values()}
    open_fds = set(bufs)
    wfd, pending = (feed[0], memoryview(feed[1])) if feed else (None, None)
    if wfd is not None:
        os.set_blocking(wfd, False)
        if not pending:
            os.close(wfd)
            wfd = None
    status = None
    late = []  # how far past its timeout each idle poll woke (traced, never decides)
    while True:
        if status is None:
            try:
                got, st = os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                got, st = pid, 0
            if got == pid:
                status = st
        if status is not None and not open_fds:
            break
        now = time.time()
        if now >= analysis_at:
            break
        timeout = min(0.05, analysis_at - now)
        wset = [wfd] if wfd is not None else []
        due = now + timeout
        if not open_fds and not wset:
            time.sleep(timeout)
            late.append(max(0.0, time.time() - due))
            continue
        try:
            ready, writable, _ = select.select(list(open_fds), wset, [], timeout)
        except InterruptedError:
            continue
        if not ready and not writable:
            late.append(max(0.0, time.time() - due))
        if writable:
            try:
                n = os.write(wfd, pending)
                pending = pending[n:]
            except BlockingIOError:
                pass
            except OSError:
                pending = pending[:0]
            if not pending:
                os.close(wfd)
                wfd = None
        for fd in ready:
            try:
                chunk = os.read(fd, 65536)
            except OSError:
                chunk = b""
            if chunk:
                bufs[fd] += chunk
            else:
                open_fds.discard(fd)
    if wfd is not None:
        os.close(wfd)
    kind = "done"
    x = 0.0
    extra = {}
    if status is None:
        # Stop first, stamp the window, then read: every counter below is frozen at the window's end
        # (the walk's own CPU is this process's, never the group's).
        try:
            os.killpg(pid, signal.SIGSTOP)
        except OSError:
            pass
        wall = time.time() - start
        procs, kids = _sample(pid)
        psi1 = _psi()
        cpu = sum(p["run"] for p in procs) + kids + (_reaped_cpu() - ru0)
        kind, culprit = classify(procs, exclude=leader)
        if culprit:
            x = culprit["run"]
        extra = {"x": None if culprit is None else {
                     "comm": culprit["comm"], "life": culprit["life"], "run": round(culprit["run"], 3),
                     "wait": round(culprit["wait"], 3), "utime": culprit["utime"], "stime": culprit["stime"],
                     "minflt": culprit["minflt"], "majflt": culprit["majflt"]},
                 "procs": len(procs),
                 "late_p95": round(_pct(late, 0.95), 4), "late_max": round(max(late, default=0.0), 4),
                 "polls": len(late),
                 "psi": {k: v - (psi0 or {}).get(k, v) for k, v in psi1.items()}}
        try:
            os.killpg(pid, signal.SIGKILL)
        except OSError:
            pass
        # The verdict is fixed; a forked child writes the record, so the verdict never waits on it.
        _cutlog({"guard": label, "outcome": kind, "wall": round(wall, 3), "cut": round(cut_s, 3)}, culprit)
        status = _reap(pid, verdict_at - REAP_MARGIN_S)
        # Whatever the child wrote before the kill is still readable.
        for fd in list(open_fds):
            try:
                while select.select([fd], [], [], 0)[0]:
                    chunk = os.read(fd, 65536)
                    if not chunk:
                        break
                    bufs[fd] += chunk
            except OSError:
                pass
    else:
        wall = time.time() - start
        _reap(pid, time.time())
        cpu = _reaped_cpu() - ru0
    for fd in bufs:
        try:
            os.close(fd)
        except OSError:
            pass
    code = None
    if kind == "done" and status is not None:
        code = os.waitstatus_to_exitcode(status)
    _trace({"guard": label, "outcome": kind, "status": code, "wall": round(wall, 3),
            "cpu": round(cpu, 3), **extra})
    return Outcome(kind, code, (), bytes(bufs.get(fds.get("out"), b"")), bytes(bufs.get(fds.get("err"), b"")),
                   wall, cpu, x), bytes(bufs.get(fds.get("latch"), b""))


def _records(raw):
    """Complete, size-bounded latch records; a partial last line is dropped, never half-read."""
    out = []
    for line in raw.split(b"\n")[:-1]:
        if 0 < len(line) <= RECORD_MAX:
            out.append(line.decode("utf-8", "replace"))
    return out


def supervise_fork(fn, label="scope"):
    """Run fn(latch) in a forked child of its own group. → Outcome; .records are the latched texts."""
    _subreaper()
    r, w = os.pipe()
    ru0, psi0 = _reaped_cpu(), _psi()
    parent = os.getpid()
    start = time.time()
    pid = os.fork()
    if pid == 0:
        os.close(r)
        try:
            os.setpgid(0, 0)
            _bind_to_parent(parent)
            os.environ["DHX_GUARD_SUPERVISED"] = "1"

            def latch(text):
                rec = text.replace("\n", " ").encode("utf-8", "replace")[:RECORD_MAX] + b"\n"
                os.write(w, rec)

            fn(latch)
            os._exit(0)
        except BaseException:  # noqa: BLE001 — the parent judges a crashed child by its records
            os._exit(70)
    os.close(w)
    try:
        os.setpgid(pid, pid)
    except OSError:
        pass
    oc, raw = _watch(pid, {"latch": r}, start, label, ru0=ru0, psi0=psi0)
    oc.records = _records(raw)
    return oc


def main(argv):
    if len(argv) < 3 or argv[0] != "run" or argv[1] != "--":
        print("usage: guard_deadline.py run -- <argv…>", file=sys.stderr)
        return 2
    label = re.sub(r"[^a-z-]", "", os.environ.get("DHX_GUARD_LABEL", "") or os.path.basename(argv[2]))[:32]
    _subreaper()
    data = sys.stdin.buffer.read()
    ir, iw = os.pipe()
    orr, ow = os.pipe()
    er, ew = os.pipe()
    ru0, psi0 = _reaped_cpu(), _psi()
    parent = os.getpid()
    start = time.time()
    pid = os.fork()
    if pid == 0:
        # The group's leader stays this small process (_bind_to_parent needs a handler, which an
        # exec'd guard cannot carry); argv runs as its child in the same group, and the leader
        # exits with argv's status.
        try:
            os.setpgid(0, 0)
            _bind_to_parent(parent)
            os.dup2(ir, 0)
            os.dup2(ow, 1)
            os.dup2(ew, 2)
            for fd in (ir, iw, orr, ow, er, ew):
                os.close(fd)
            os.environ["DHX_GUARD_SUPERVISED"] = "1"
            run = os.fork()
            if run == 0:
                try:
                    # Python ignores SIGPIPE and SIGXFSZ at startup and exec keeps an ignore; reset
                    # them as subprocess does, or the guard's pipelines see EPIPE instead of 141.
                    for sig in (signal.SIGTERM, signal.SIGPIPE, signal.SIGXFSZ):
                        signal.signal(sig, signal.SIG_DFL)
                    os.execvp(argv[2], argv[2:])
                except BaseException:  # noqa: BLE001
                    os._exit(127)
            for fd in (0, 1, 2):
                os.close(fd)
            while True:
                try:
                    _, st = os.waitpid(run, 0)
                    break
                except InterruptedError:
                    continue
            code = os.waitstatus_to_exitcode(st)
            os._exit(code if code >= 0 else 128 - code)
        except BaseException:  # noqa: BLE001
            os._exit(127)
    for fd in (ir, ow, ew):
        os.close(fd)
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    try:
        os.setpgid(pid, pid)
    except OSError:
        pass
    oc, _ = _watch(pid, {"out": orr, "err": er}, start, label, feed=(iw, data), ru0=ru0, psi0=psi0,
                   leader=pid)
    sys.stdout.buffer.write(oc.out)
    sys.stdout.buffer.flush()
    sys.stderr.buffer.write(oc.err)
    sys.stderr.buffer.flush()
    if oc.kind == "input":
        return RC_INPUT
    if oc.kind == "stall":
        return RC_STALL
    return oc.status if oc.status is not None else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
