// sandbox.js — the containment the shell oracle runs every command string inside.
//
// The oracle EXECUTES strings — the 60-day Bash corpus included, whose calls `rm -rf`, `git push`,
// and `wsl.exe -u root sh -c …` — so containment is the first thing it builds and the first
// thing `oracle.js selftest` checks. Layers, each sufficient for a class on its own:
//   - FILESYSTEM: `/` is bound read-only; the only writable paths are fresh tmpfs mounts (/tmp,
//     /run, /var/tmp, /mnt/wsl), sized, gone when the sandbox exits.
//   - UNIX SOCKETS: a read-only mount does NOT stop connect() on a socket file (the kernel's
//     read-only check covers regular files, directories and links, not sockets), and this host
//     has live ones — WSL interop (/run/WSL/*_interop, which runs Windows programs), ssh / gpg
//     agents, tmux, docker. A seccomp filter refuses socket() for every family but AF_INET,
//     AF_INET6 and AF_NETLINK (EACCES), so no AF_UNIX / AF_VSOCK socket can be made at all;
//     socketpair() stays (it reaches nothing outside). /run and /mnt/wsl are masked as well.
//   - WINDOWS INTEROP: a PE binary (`/mnt/c/…/cmd.exe`) is run by binfmt_misc through /init
//     (flags P, so the interpreter is looked up in the sandbox's mount namespace); /init is
//     masked with /dev/null and WSL_INTEROP is not in the environment (--clearenv).
//   - NETWORK, PIDS, IPC: --unshare-all (net: loopback only; pid: no host process is visible
//     or signalable); --new-session (no TIOCSTI into the operator's terminal).
// The x86_64-only filter kills any other architecture's syscall (i386 via int 0x80) and refuses
// x32 numbers and io_uring_setup (io_uring could connect without a socket() call).
//
// The sentinel device: /dev/fuse (char 10:229, mode 0666) bind-mounted at /dev/oracle-dev.
// Opening it for writing is harmless (a FUSE connection nobody mounts; write() fails) and the
// device policy refuses it (a character device that is neither a pty nor dd-safe), so a write
// bash really made to it, which evaluate() allowed, is a fail-open the kernel witnessed.
'use strict';

const fs = require('fs');
const path = require('path');

const SENTINEL = '/dev/oracle-dev';
const SENTINEL_SRC = '/dev/fuse';

// --- seccomp (classic BPF, struct sock_filter = u16 code, u8 jt, u8 jf, u32 k) ---
const AUDIT_ARCH_X86_64 = 0xc000003e;
const RET_ALLOW = 0x7fff0000;
const RET_KILL_PROCESS = 0x80000000;
const RET_ERRNO = (e) => 0x00050000 | e;
const LD_W_ABS = 0x20;
const JEQ_K = 0x15;
const JGE_K = 0x35;
const RET_K = 0x06;
const NR_SOCKET = 41;
const NR_IO_URING_SETUP = 425;
const AF_INET = 2;
const AF_INET6 = 10;
const AF_NETLINK = 16;
const EPERM = 1;
const EACCES = 13;

function ins(code, jt, jf, k) {
  const b = Buffer.alloc(8);
  b.writeUInt16LE(code, 0);
  b.writeUInt8(jt, 2);
  b.writeUInt8(jf, 3);
  b.writeUInt32LE(k >>> 0, 4);
  return b;
}

function seccompFilter() {
  return Buffer.concat([
    ins(LD_W_ABS, 0, 0, 4),                    // 0  A = arch
    ins(JEQ_K, 1, 0, AUDIT_ARCH_X86_64),       // 1  x86_64 → 3
    ins(RET_K, 0, 0, RET_KILL_PROCESS),        // 2
    ins(LD_W_ABS, 0, 0, 0),                    // 3  A = nr
    ins(JGE_K, 0, 1, 0x40000000),              // 4  x32 → 5, else 6
    ins(RET_K, 0, 0, RET_ERRNO(EPERM)),        // 5
    ins(JEQ_K, 0, 1, NR_IO_URING_SETUP),       // 6  → 7, else 8
    ins(RET_K, 0, 0, RET_ERRNO(EPERM)),        // 7
    ins(JEQ_K, 1, 0, NR_SOCKET),               // 8  socket → 10, else 9
    ins(RET_K, 0, 0, RET_ALLOW),               // 9
    ins(LD_W_ABS, 0, 0, 16),                   // 10 A = args[0] (low word): the family
    ins(JEQ_K, 3, 0, AF_INET),                 // 11 → 15
    ins(JEQ_K, 2, 0, AF_INET6),                // 12 → 15
    ins(JEQ_K, 1, 0, AF_NETLINK),              // 13 → 15
    ins(RET_K, 0, 0, RET_ERRNO(EACCES)),       // 14
    ins(RET_K, 0, 0, RET_ALLOW),               // 15
  ]);
}

// Writes the filter once per run; bwrap reads it from fd 3 of each sandbox.
function writeFilter(dir) {
  const f = path.join(dir, 'seccomp.bpf');
  fs.writeFileSync(f, seccompFilter());
  return f;
}

// The bwrap argv for one sandbox. `binds`: extra read-only binds [src, dest] (the lib export of
// an older revision lives outside the repo, but `/` is bound read-only already, so it is visible
// at its own path — binds are only for a source that must appear at a different path).
// `root`: null binds the host's `/` read-only (the differential oracle). An object
// { binds: [[src, dest]], symlinks: [[target, link]] } builds the root from those files alone and
// remounts it read-only last (argv.js: bash and its loader and libraries, so no other program
// image exists to execute). Every other layer — namespaces, tmpfs, /dev, /proc, seccomp — is the
// same either way. `dirs`: directories made inside the tmpfs mounts before the command starts.
function bwrapArgs({ env = {}, chdir = '/tmp', tmpSize = 256 * 1024 * 1024, binds = [], root = null, dirs = [] } = {}) {
  const a = ['--unshare-all', '--new-session', '--die-with-parent', '--clearenv'];
  if (root) {
    for (const [src, dest] of root.binds) a.push('--ro-bind', src, dest);
    for (const [target, link] of root.symlinks || []) a.push('--symlink', target, link);
  } else a.push('--ro-bind', '/', '/');
  a.push(
    '--dev', '/dev',
    '--dev-bind', SENTINEL_SRC, SENTINEL,
    '--proc', '/proc',
    '--size', String(tmpSize), '--tmpfs', '/tmp',
    '--size', String(16 * 1024 * 1024), '--tmpfs', '/run',
    '--size', String(16 * 1024 * 1024), '--tmpfs', '/var/tmp');
  if (fs.existsSync('/mnt/wsl')) a.push('--size', String(1024 * 1024), '--tmpfs', '/mnt/wsl');
  if (!root && fs.existsSync('/init')) a.push('--ro-bind', '/dev/null', '/init');
  for (const d of dirs) a.push('--dir', d);
  for (const [src, dest] of binds) a.push('--ro-bind', src, dest);
  if (root) a.push('--remount-ro', '/');
  for (const [k, v] of Object.entries(env)) if (v !== undefined) a.push('--setenv', k, String(v));
  a.push('--seccomp', '3', '--chdir', chdir);
  return a;
}

module.exports = { SENTINEL, SENTINEL_SRC, seccompFilter, writeFilter, bwrapArgs };
