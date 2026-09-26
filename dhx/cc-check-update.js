#!/usr/bin/env node
// RAT-06 (STATUSLINE-RAT-06): CC-version-drift check. SessionStart parent —
// TTL-gated spawn of cc-check-update-worker.js. Registered via the
// session-start.sh dispatcher (HP-017 + D-17), not settings.json.
//
// Clones the gsd-check-update.js parent shape with two RAT-06-specific
// additions:
//   1. A NET-NEW TTL freshness gate (gsd-check-update.js has NO TTL — it
//      spawns the worker on every SessionStart). The parent reads
//      cc-update-check.json.checked_at and skips the worker spawn when fresh.
//   2. A dedicated CC_CHECK_UPDATE_CACHE env override (D-17) so the TTL gate
//      is unit-testable without touching live ~/.cache/cc.
//
// No stdin parsing — dispatched with `< /dev/null`. Fire-and-forget: always
// exits 0, never blocks SessionStart.
//
// Patterns: HP-033

const fs = require('fs');
const path = require('path');
const os = require('os');
const { spawn } = require('child_process');

// Bounded mkdir -p — replaces fs.mkdirSync(dir, {recursive: true}), which NEVER
// RETURNS when an ancestor is a deleted-but-still-mounted directory (Node
// v24.14.1, reproduced 2026-09-25): mkdir(child) → ENOENT, mkdir(parent) →
// EEXIST, stat(parent) says directory, retry child, forever. 162 detached
// workers spun in that loop for 2h+ inside bwrap namespaces whose bind-mounted
// /tmp had been deleted (reports/2026-09-25-duplicate-launch-timeout-leaked-
// update-workers.md). This walk creates each missing ancestor once, retries the
// child ONCE, and lets a second ENOENT throw. EEXIST counts only when the path
// really is a directory — a file there throws ENOTDIR, as recursive mkdir did
// (WR-04). Duplicated in cc-check-update.js / cc-check-update-worker.js on
// purpose: each runs standalone from ~/.claude/hooks via symlink, and the two
// probes copy each file alone into a tmpdir.
// INVARIANT: keep the two copies byte-identical (probe-cc-check-update-worker.sh).
function mkdirBounded(dir, depth = 0) {
  try { fs.mkdirSync(dir); return; } catch (e) {
    if (e.code === 'EEXIST') {
      if (fs.statSync(dir).isDirectory()) return;
      const err = new Error('ENOTDIR: not a directory, mkdir \'' + dir + '\'');
      err.code = 'ENOTDIR';
      throw err;
    }
    if (e.code !== 'ENOENT' || depth >= 64) throw e;
  }
  const parent = path.dirname(dir);
  if (parent === dir) {
    const err = new Error('ENOENT: no such root, mkdir \'' + dir + '\'');
    err.code = 'ENOENT';
    throw err;
  }
  mkdirBounded(parent, depth + 1);
  try { fs.mkdirSync(dir); } catch (e) { if (e.code !== 'EEXIST') throw e; }
}
// END mkdirBounded

// Cache-path resolution with the D-17 test seam. CC_CHECK_UPDATE_CACHE is the
// PARENT's own cache-path override — it makes the TTL gate unit-testable
// without touching the live ~/.cache/cc. It is NOT CC_CACHE_FILE: per D-17,
// CC_CACHE_FILE is reserved solely for the parent->worker output-path handoff
// (set in the spawn env below) — no double duty.
const cacheFile = process.env.CC_CHECK_UPDATE_CACHE
  || path.join(os.homedir(), '.cache', 'cc', 'cc-update-check.json');
// Derive the cache dir FROM the resolved cacheFile so a test override
// relocates the directory too.
const cacheDir = path.dirname(cacheFile);

// FIXTURE-HOME SKIP (2026-09-25). A caller whose $HOME is not the passwd home
// is a probe, harness or sandbox with a throwaway HOME — never a place a real
// update check belongs. Two probes run the real SessionStart dispatcher under a
// fixture HOME, one probe launches real `claude` with HOME=$TMPROOT, and a
// bwrap mutation harness wrapped those probes: each run spawned a detached,
// networked worker into a directory about to be deleted. Skipping here covers
// every such caller without a per-probe flag. The explicit test seam wins: with
// CC_CHECK_UPDATE_CACHE set, the parent runs normally (probe-cc-check-update-ttl.sh).
// os.userInfo() can throw (no passwd entry for the uid) — that is treated as
// "cannot tell", i.e. no skip. Residual, accepted: a persistent real session
// launched with an overridden HOME silently loses the update-check segment.
if (!process.env.CC_CHECK_UPDATE_CACHE) {
  let pwHome = null;
  try { pwHome = os.userInfo().homedir; } catch { /* unmapped uid — cannot tell */ }
  if (pwHome && path.resolve(os.homedir()) !== path.resolve(pwHome)) process.exit(0);
}

// NET-NEW TTL gate — no equivalent in gsd-check-update.js (which spawns the
// worker every SessionStart). Placed BEFORE the spawn AND before the mkdir so
// a fresh-cache run never creates a directory.
const TTL_MS = 6 * 60 * 60 * 1000;  // ~6h per RAT-06 brief (D-07 Claude's Discretion)
try {
  const c = JSON.parse(fs.readFileSync(cacheFile, 'utf8'));
  // `age` can be three things: >=0 (normal), <0 (a FUTURE checked_at — clock
  // skew, a hand-edited cache, or a write made while the clock was wrong), or
  // NaN (malformed checked_at → Date.parse returns NaN). Only a non-negative
  // age under the TTL counts as fresh. The `age >= 0` guard is load-bearing:
  // without it a future stamp reads as permanently fresh (negative < TTL_MS)
  // and the parent process.exit(0)s before the spawn on EVERY subsequent
  // SessionStart, so the worker never re-runs to correct the bad stamp (WR-01,
  // stuck state). Both the future-stamp and NaN cases fall through to spawn,
  // which overwrites checked_at — treating a non-fresh cache as stale is safe.
  const age = Date.now() - Date.parse(c.checked_at);
  if (c.checked_at && age >= 0 && age < TTL_MS) {
    // Cache fresh — skip the worker spawn AND the mkdir.
    process.exit(0);
  }
} catch {
  // missing / malformed JSON — fall through to spawn (HP-015 silent-rebuild).
}

// Cache is stale, missing, or malformed — ensure the cache dir exists, then
// spawn the worker. Placed AFTER the TTL early-return so a fresh-cache run
// creates no directory. mkdirBounded (above) is already idempotent on
// an existing directory, so no existsSync pre-check is needed. Dropping the
// guard also means a path collision (a *file* sitting at cacheDir) throws
// ENOTDIR here and surfaces the bad state, instead of an existsSync==true skip
// that silently defers the failure to a swallowed worker write (WR-04).
mkdirBounded(cacheDir);

// Spawn the detached worker. CC_CACHE_FILE carries the resolved cacheFile to
// the worker as its OUTPUT path — this is the only role of CC_CACHE_FILE
// (D-17). child.unref() lets the hook return immediately so the 1-3s npm view
// network call never blocks SessionStart.
const workerPath = path.join(__dirname, 'cc-check-update-worker.js');
const child = spawn(process.execPath, [workerPath], {
  stdio: 'ignore',
  windowsHide: true,
  detached: true,  // Required on Windows for proper process detachment
  env: { ...process.env, CC_CACHE_FILE: cacheFile },
});
// spawn reports a failed launch asynchronously via the child's 'error' event —
// e.g. ENOENT if the worker is missing (a fragile install-time coupling: the
// parent and worker must BOTH be symlinked into ~/.claude/hooks/ and resolve
// into the same dhx/ dir). With no listener, that 'error' becomes an unhandled
// event that crashes the otherwise fire-and-forget parent. Swallow it — the
// renderer hides the segment when the cache is absent (IN-02). The worker's
// symlink is also checked at install time by scripts/verify-hooks.sh.
child.on('error', () => {});
child.unref();

process.exit(0);
