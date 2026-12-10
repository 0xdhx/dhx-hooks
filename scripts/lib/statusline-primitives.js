'use strict';
// scripts/lib/statusline-primitives.js
//
// Harness-agnostic statusline building blocks shared across statusline
// renderers (starting with agy/statusline.js; compatible with
// dhx/statusline-wrapper.js contracts).
//
// Pure & lazy: no module-load reads of $HOME or ~/.claude/, so require()
// works identically in live runs, clean checkouts, and sandboxed probes.

const { execFile } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

// --- Defensive terminal text cleaning ---------------------------------------

// Strip ASCII control characters (including bare ESC) and collapse whitespace
// runs so untrusted prompt/title strings cannot inject ANSI sequences or break
// single-line layout.
function cleanTerminalText(str) {
  if (typeof str !== 'string') return '';
  return str.replace(/[\x00-\x1f\x7f]/g, ' ').replace(/\s+/g, ' ').trim();
}

// --- Git branch & status segment --------------------------------------------

const BRANCH_NAME_MAX = 20;

// Compact & color a git branch name:
//   - main / master → calm cyan
//   - any other branch → bright magenta (off-default-branch cue)
//   - gsd/phase-NN[.M]-<slug> → drop slug (phase name renders on line 2)
//   - other long names → truncate at BRANCH_NAME_MAX with `…`
function formatBranchSegment(branch) {
  if (!branch) return '';
  const gsd = branch.match(/^(gsd\/phase-\d+(?:\.\d+)?)/);
  const display = gsd
    ? gsd[1]
    : (branch.length > BRANCH_NAME_MAX ? branch.slice(0, BRANCH_NAME_MAX - 1) + '…' : branch);
  const onDefault = branch === 'main' || branch === 'master';
  const color = onDefault ? '\x1b[36m' : '\x1b[35m';
  return `${color}${display}\x1b[0m`;
}

// Fast parallel git summary: branch, dirty file count, ahead/behind.
// Returns '' outside a git repo or on detached HEAD.
function getGitInfo(cwd) {
  const gitOpts = { cwd, timeout: 2000 };
  const git = (args) => new Promise((resolve) => {
    execFile('git', ['--no-optional-locks', ...args], gitOpts, (err, stdout) => {
      resolve(err ? '' : stdout.trim());
    });
  });

  return Promise.all([
    git(['branch', '--show-current']),
    git(['status', '--porcelain']),
    git(['rev-list', '--left-right', '--count', 'HEAD...@{upstream}']),
  ]).then(([branch, porcelain, counts]) => {
    if (!branch) return '';
    const parts = [formatBranchSegment(branch)];
    const dirty = porcelain ? porcelain.split('\n').filter(Boolean).length : 0;
    if (dirty > 0) parts.push(`\x1b[33m${dirty}\x1b[0m`);
    if (counts) {
      const [ahead, behind] = counts.split(/\s+/).map(Number);
      if (ahead > 0) parts.push(`\x1b[32m↑${ahead}\x1b[0m`);
      if (behind > 0) parts.push(`\x1b[31m↓${behind}\x1b[0m`);
    }
    return parts.join(' ');
  }).catch(() => '');
}

// --- Quota / burn-rate pace, palettes, and duration -------------------------

const CCBURN_PALETTES = {
  default:    { behind: '\x1b[36m',      on: '\x1b[2m',        ahead: '\x1b[31m' },
  'ice-fire': { behind: '\x1b[36m',      on: '\x1b[2m',        ahead: '\x1b[38;5;208m' },
  traffic:    { behind: '\x1b[32m',      on: '\x1b[33m',       ahead: '\x1b[31m' },
  quiet:      { behind: '\x1b[2;32m',    on: '\x1b[2m',        ahead: '\x1b[31m' },
  gradient:   { behind: '\x1b[38;5;75m', on: '\x1b[38;5;179m', ahead: '\x1b[38;5;203m' },
  'bold-hot': { behind: '\x1b[32m',      on: '\x1b[2m',        ahead: '\x1b[1;31m' },
};

const CCBURN_PACE_TOL = 0.05;

function ccburnThresholds(env = process.env) {
  const redRaw = Number(env.DHX_CCBURN_RED_AT);
  const blueRaw = Number(env.DHX_CCBURN_BLUE_AT);
  return {
    redAt: Number.isFinite(redRaw) && redRaw > 0 && redRaw <= 100 ? redRaw / 100 : 0.90,
    blueAt: Number.isFinite(blueRaw) && blueRaw >= 0 && blueRaw <= 100 ? blueRaw / 100 : 0.05,
  };
}

// Live palette resolution: override file (~/.config/dhx/ccburn-palette) →
// DHX_CCBURN_PALETTE env → default.
function resolveCcburnPalette(env = process.env) {
  const file = env.DHX_CCBURN_PALETTE_FILE
    || path.join(env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config'), 'dhx', 'ccburn-palette');
  try {
    const name = fs.readFileSync(file, 'utf8').trim();
    if (Object.prototype.hasOwnProperty.call(CCBURN_PALETTES, name)) {
      return CCBURN_PALETTES[name];
    }
  } catch { /* absent/unreadable — fall through */ }
  const envName = env.DHX_CCBURN_PALETTE;
  if (envName && Object.prototype.hasOwnProperty.call(CCBURN_PALETTES, envName)) {
    return CCBURN_PALETTES[envName];
  }
  return CCBURN_PALETTES.default;
}

// Epoch seconds or ISO-8601 string → epoch seconds (or null).
function parseResetSecs(v) {
  if (typeof v === 'number' && Number.isFinite(v)) return v;
  if (typeof v === 'string') {
    const t = Date.parse(v);
    if (!Number.isNaN(t)) return Math.floor(t / 1000);
  }
  return null;
}

// Classify burn pace from utilization (0..1) vs elapsed window fraction.
// Symmetric floor overrides: ≥ redAt → 'ahead', ≤ blueAt → 'behind'.
function ccburnPace(util, secsToReset, windowSecs, opts) {
  const { redAt, blueAt } = opts || ccburnThresholds();
  if (util >= redAt) return 'ahead';
  if (util <= blueAt) return 'behind';
  if (!Number.isFinite(windowSecs) || windowSecs <= 0) return 'on';
  const budgetPace = 1 - secsToReset / windowSecs;
  if (util > budgetPace + CCBURN_PACE_TOL) return 'ahead';
  if (util < budgetPace - CCBURN_PACE_TOL) return 'behind';
  return 'on';
}

// Compact duration formatter (matches statusline-wrapper.js bands exactly):
//   <1m   → "<1m"
//   <60m  → "Xm"
//   <6h   → "XhXXm" (zero-padded minutes)
//   <24h  → "Xh"
//   ≥24h  → "Nd"
function formatBurnDuration(minutes) {
  if (minutes == null || !Number.isFinite(minutes) || minutes < 0) return '';
  if (minutes < 1) return '<1m';
  if (minutes < 60) return `${Math.floor(minutes)}m`;
  if (minutes < 360) {
    const h = Math.floor(minutes / 60);
    const m = Math.floor(minutes % 60);
    return `${h}h${String(m).padStart(2, '0')}m`;
  }
  if (minutes < 1440) return `${Math.floor(minutes / 60)}h`;
  return `${Math.floor(minutes / 1440)}d`;
}

// --- 5-segment context progress bar -----------------------------------------

// Format 5-seg context bar + % + optional dim absolute token label.
// Color ramp mirrors dhx-statusline.js: <50 green, <65 yellow, <80 orange 208,
// ≥80 blinking red with skull.
function renderContextBar(usedPct, formattedTokens, estimated = false) {
  if (!Number.isFinite(usedPct)) return '';
  const used = Math.max(0, Math.min(100, Math.floor(usedPct)));
  const filled = Math.min(5, Math.round(used / 20));
  const bar = '█'.repeat(filled) + '░'.repeat(5 - filled);
  const est = estimated ? '~' : '';
  let out;
  if (used < 50) {
    out = `\x1b[32m${bar} ${est}${used}%\x1b[0m`;
  } else if (used < 65) {
    out = `\x1b[33m${bar} ${est}${used}%\x1b[0m`;
  } else if (used < 80) {
    out = `\x1b[38;5;208m${bar} ${est}${used}%\x1b[0m`;
  } else {
    out = `\x1b[5;31m💀 ${bar} ${est}${used}%\x1b[0m`;
  }
  if (formattedTokens) out += ` \x1b[2m${est}${formattedTokens}\x1b[0m`;
  return out;
}

// --- Meta-glyph & per-segment self-diagnosis --------------------------------

// Dim green ∙ when session + telemetry are healthy; bright yellow ⌃ on any
// current fault, tail advisory, or segment crash.
function computeMetaGlyph(currentFaults, healthTail, sigilCount) {
  const warn = (currentFaults || []).some(Boolean) || !!healthTail || sigilCount > 0;
  return warn ? '\x1b[38;5;220m⌃\x1b[0m' : '\x1b[2;38;5;70m∙\x1b[0m';
}

function withSegmentDiag(segmentName, promise) {
  return Promise.resolve(promise).then(
    (value) => ({ value, error: null, segmentName }),
    (error) => ({ value: null, error, segmentName })
  );
}

function computeSegmentSigil(segmentName) {
  return `\x1b[31m⚠ ${segmentName}?\x1b[0m`;
}

const STATUSLINE_ERROR_MAX_BYTES = 1_000_000;

function appendStatuslineError(entry, errorFile) {
  try {
    const target = errorFile
      || path.join(os.homedir(), '.cache', 'dhx', 'statusline-errors.jsonl');
    const line = JSON.stringify(entry) + '\n';
    try {
      fs.mkdirSync(path.dirname(target), { recursive: true });
    } catch { /* ignore */ }
    try {
      const st = fs.statSync(target);
      if (st.size + line.length > STATUSLINE_ERROR_MAX_BYTES) {
        fs.renameSync(target, target + '.prev');
      }
    } catch { /* absent — nothing to rotate */ }
    fs.appendFile(target, line, () => {});
  } catch { /* writer failure must never block rendering */ }
}

// --- Process ancestry helper (Linux /proc) ----------------------------------

const SHELL_NAMES = new Set(['sh', 'bash', 'zsh', 'dash', 'fish', 'tcsh', 'ksh']);

// Walk up to `maxHops` ancestors past ephemeral shells and return field 22
// (start_ticks) of the first non-shell parent (e.g. `agy` or `claude`).
// Returns '' on non-Linux or if walk fails.
function findHostProcessTicks(startPid = process.ppid, maxHops = 5) {
  let pid = startPid;
  for (let i = 0; i < maxHops && pid > 1; i++) {
    let stat;
    try {
      stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
    } catch {
      return '';
    }
    const open = stat.indexOf('(');
    const close = stat.lastIndexOf(')');
    if (open === -1 || close === -1 || close <= open) return '';
    const comm = stat.slice(open + 1, close);
    const rest = stat.slice(close + 2).trim().split(/\s+/);
    // rest[0] = state (field 3), rest[1] = ppid (field 4), rest[19] = starttime (field 22)
    const ppid = Number(rest[1]);
    const ticks = rest[19] || '';
    if (!SHELL_NAMES.has(comm)) return ticks;
    if (!Number.isFinite(ppid) || ppid <= 1) return '';
    pid = ppid;
  }
  return '';
}

module.exports = {
  cleanTerminalText,
  BRANCH_NAME_MAX,
  formatBranchSegment,
  getGitInfo,
  CCBURN_PALETTES,
  CCBURN_PACE_TOL,
  ccburnThresholds,
  resolveCcburnPalette,
  parseResetSecs,
  ccburnPace,
  formatBurnDuration,
  renderContextBar,
  computeMetaGlyph,
  withSegmentDiag,
  computeSegmentSigil,
  appendStatuslineError,
  findHostProcessTicks,
};
