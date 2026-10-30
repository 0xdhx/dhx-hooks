"""A cold file read, then compute: 160 major faults in ~0.05 s of CPU, then the busy stub's CPU.

    python3 -I stub-cold-busy.py <scratch-dir> <stub-busy.js>

From the 2026-10-29 size-limit round (seat 5's cold-busy.py, refuting a major-fault veto): a process
that takes major faults is not thereby a host stall. Each 4 KB page of a 512 KB file is dropped from
the page cache and faulted back in, then the process execs the eight-thread busy stub — the fault
counters survive the exec, and eight threads keep X above 1.5 s on a loaded host. Before the exec it
writes its own major-fault count to <scratch-dir>/majflt, so a cell can tell a filesystem that kept the
pages cached (count under 100: the cell cannot run) from a sampler that misread the field.
"""
import mmap
import os
import resource
import sys

fd = os.open(os.path.join(sys.argv[1], "cold.bin"), os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, b"x" * (512 * 1024))
os.fdatasync(fd)
for i in range(160):
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
    m = mmap.mmap(fd, 4096, offset=(i % 128) * 4096)
    m[0]
    m.close()
os.close(fd)
with open(os.path.join(sys.argv[1], "majflt"), "w") as f:
    f.write(str(resource.getrusage(resource.RUSAGE_SELF).ru_majflt))
os.execvp("node", ["node", sys.argv[2]])
