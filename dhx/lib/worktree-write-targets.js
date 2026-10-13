// worktree-write-targets.js — where a Bash command's writes land, for dhx/dhx-worktree-bash-guard.sh.
//
// The guard used to decide on the literal string "<main>/" in the command text, so a write spelled
// through a symlink, `~`, `..` or a `cd` landed in the main checkout unseen
// (.planning/backlog/2026-09-25-worktree-bash-guard-symlink-path-bypass.md). This CLI lists the
// files a command writes, resolved the way the kernel will open them; the guard compares them with
// its worktree. docs/decisions.md "The worktree Bash guard judges resolved write targets (2026-10-13)".
//
// Usage: node worktree-write-targets.js --cwd <session cwd> --home <HOME>   (command on stdin)
// Prints one record per landing, NUL-terminated fields: <landing>\0<written>\0<flag>\0<kind>\0<span>\0
//   landing  the resolved path (realpath -m: symlinks followed where they stand, `..` physical)
//   written  the target as the command spells it
//   flag     '' or 'multilink' (an in-place write to an existing file with a second hard link)
//   kind     'append' (a `>>` / `N>>` / `&>>` redirect, or tee -a) or 'write' (everything else:
//            `>`, `>|`, `<>`, sed -i, dd, install, a file a wrapper writes) — 2026-10-13, so the
//            guard can admit appends only to an append-only allowlist entry
//   span     '<start>:<end>' byte offsets of the target word in the command as received, for a
//            redirect in the top-level string; '' otherwise. Emitted only when the slice
//            re-tokenizes to exactly that target and the input is valid UTF-8 (byte offsets are
//            what the guard's masking reads). The guard masks these bytes before re-running its
//            text rule — see the guard header's ALLOWLIST block.
// Exit 0 with no records = nothing judged; any other exit = analysis failed (the guard denies).
//
// WHAT IS A WRITE. Every output redirection at any depth the shared extractor unwraps (groups,
// subshells, loops, `exec`, bash -c / eval bodies, $( )), resolved in the shell that opens it; and
// the file operands of tee, sed -i, dd of= and install. Other writers (cp, mv, python -c, …) stay
// with the guard's text rule, as before.
// WHERE IT LANDS. Redirects, tee and dd open the path and follow a final symlink; sed -i and
// install replace the directory entry, so a final symlink is replaced rather than written through
// (sed --follow-symlinks follows it). Measured 2026-10-13 on GNU sed / coreutils.
// WHICH DIRECTORY. deny-rules.js commandCwds: after a `cd`, both the new and the old directory
// count, since the cd may fail (operator ruling 2026-10-13: `cd missing; echo > ../x` writes from
// the old one). A directory known only at run time drops relative targets after it.
// NOT JUDGED (stated residuals): a target with any part completed at run time (`$VAR`, `$(…)`,
// `~user`) — the guard header's load-bearing gap; a hard link to a main file written by a tool
// other than redirect / tee / dd; a link created by this same command before it writes.

'use strict';

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { extractCommands } = require('./shell-commands.js');
const { tokenize } = require('./shell-tokenize.js');
const { commandCwds } = require('./deny-rules.js');

// sed's file operands when it edits in place: [] when it does not.
function sedTargets(w) {
  let inplace = false;
  let follow = false;
  let script = false;
  const ops = [];
  for (let k = 1; k < w.length; k++) {
    const a = w[k];
    if (a === '--') { ops.push(...w.slice(k + 1)); break; }
    if (a.startsWith('--')) {
      const name = a.split('=')[0];
      if (name === '--in-place') inplace = true;
      else if (name === '--follow-symlinks') follow = true;
      else if (name === '--expression' || name === '--file') { script = true; if (!a.includes('=')) k++; }
      else if (name === '--line-length' && !a.includes('=')) k++;
      continue;
    }
    if (a.startsWith('-') && a.length > 1) {
      for (let j = 1; j < a.length; j++) {
        const c = a[j];
        if (c === 'i') { inplace = true; break; }            // -i[SUFFIX]: the rest is the suffix
        if (c === 'e' || c === 'f' || c === 'l') {           // takes the rest, or the next word
          if (c !== 'l') script = true;
          if (j === a.length - 1) k++;
          break;
        }
      }
      continue;
    }
    ops.push(a);
  }
  if (!inplace) return [];
  return (script ? ops : ops.slice(1)).map((v) => ({ v, follow }));
}

// tee -a / --append (any short cluster holding `a`, before `--`) appends to every operand.
function teeTargets(w) {
  const ops = [];
  let append = false;
  for (let k = 1; k < w.length; k++) {
    const a = w[k];
    if (a === '--') { ops.push(...w.slice(k + 1)); break; }
    if (a.startsWith('--')) { if (a === '--append') append = true; continue; }
    if (a.startsWith('-') && a.length > 1) { if (a.includes('a')) append = true; continue; }
    ops.push(a);
  }
  return ops.map((v) => ({ v, follow: true, inplace: true, append }));
}

const INSTALL_ARG = new Set(['-m', '-o', '-g', '-S', '-t', '--mode', '--owner', '--group', '--suffix', '--target-directory', '--strip-program']);
function installTargets(w) {
  const ops = [];
  let dir = null;
  let dirs = false;
  for (let k = 1; k < w.length; k++) {
    const a = w[k];
    if (a === '--') { ops.push(...w.slice(k + 1)); break; }
    if (a === '-t' || a === '--target-directory') { dir = w[++k]; continue; }
    if (a.startsWith('--target-directory=')) { dir = a.slice(a.indexOf('=') + 1); continue; }
    if (a.startsWith('-t') && a.length > 2 && !a.startsWith('--')) { dir = a.slice(2); continue; }
    if (a === '-d' || a === '--directory') { dirs = true; continue; }
    if (INSTALL_ARG.has(a)) { k++; continue; }
    if (a.startsWith('-') && a.length > 1) {
      if (!a.startsWith('--') && /[mogSt]$/.test(a)) k++;   // a cluster ending in an arg-taking flag
      continue;
    }
    ops.push(a);
  }
  if (dirs) return ops.map((v) => ({ v, follow: true }));
  if (dir !== null) return ops.map((s) => ({ v: `${dir}/${path.basename(s)}`, follow: false }));
  if (ops.length < 2) return [];
  const dest = ops[ops.length - 1];
  // A destination directory receives DEST/<name>; judging DEST itself covers both readings.
  return [{ v: dest, follow: false }, ...ops.slice(0, -1).map((s) => ({ v: `${dest}/${path.basename(s)}`, follow: false }))];
}

function commandTargets(c) {
  const w = c.words;
  const h = path.basename(w[0] || '');
  if (h === 'tee') return teeTargets(w);
  if (h === 'sed') return sedTargets(w);
  if (h === 'dd') return w.filter((a) => a.startsWith('of=')).map((a) => ({ v: a.slice(3), follow: true, inplace: true }));
  if (h === 'install') return installTargets(w);
  return [];
}

// Every write the command makes: { v (as written), follow, inplace, cwds }.
function writes(cmd, cwd, home) {
  const ex = extractCommands(cmd, { writeInfo: true });
  // Replay each redirect in its own shell at its own place among the commands, so a `cd` before
  // it moves it and one after does not.
  const seq = [];
  const reds = ex.redirects.filter((r) => r.target !== undefined);
  let ri = 0;
  ex.commands.forEach((c, i) => {
    while (ri < reds.length && reds[ri].at <= i) seq.push({ red: reds[ri++] });
    seq.push({ cmd: c });
  });
  while (ri < reds.length) seq.push({ red: reds[ri++] });
  const cwds = commandCwds(seq.map((e) => e.cmd || { words: [':'], scope: e.red.scope, via: [] }), cwd, home);
  const out = [];
  seq.forEach((e, k) => {
    if (e.red) {
      if (!e.red.unknown) out.push({ v: e.red.target, follow: true, inplace: true, append: e.red.append, span: e.red.span, cwds: cwds[k] });
      return;
    }
    const unknown = new Set([...(e.cmd.unknown || []), ...(e.cmd.subst || [])].map((i) => e.cmd.words[i]));
    for (const t of commandTargets(e.cmd)) {
      if (!unknown.has(t.v) && !unknown.has(`of=${t.v}`)) out.push({ ...t, cwds: cwds[k] });
    }
  });
  return out;
}

function candidates(list, home) {
  const res = [];
  for (const t of list) {
    let v = t.v;
    // Run-time targets were dropped in writes() on the parser's own flags. A `$` or backtick
    // left here is a literal character ('link/$x', link/\$x), and that file is written.
    if (!v) continue;
    if (v === '~' || v.startsWith('~/')) v = home + v.slice(1);
    else if (v.startsWith('~')) continue;                       // ~user: known only at run time
    if (path.isAbsolute(v)) { res.push({ ...t, raw: v }); continue; }
    // Joined raw, never path.join: `..` after a link is physical, and realpath -m walks it so.
    for (const d of t.cwds || []) if (d !== null) res.push({ ...t, raw: `${d}/${v}` });
  }
  return res;
}

function realpaths(list) {
  if (!list.length) return [];
  const out = execFileSync('realpath', ['-m', '-z', '--', ...list], { encoding: 'utf8', maxBuffer: 64 << 20 });
  const r = out.split('\0');
  r.pop();
  if (r.length !== list.length) throw new Error('realpath returned a different count');
  return r;
}

// '<start>:<end>' in bytes, or '' when the span cannot be trusted to be that target's own text.
function byteSpan(cmd, span, target, utf8ok) {
  if (!utf8ok || !span) return '';
  const [s, e] = span;
  let toks;
  try { toks = tokenize(cmd.slice(s, e)).tokens; } catch { return ''; }
  if (toks.length !== 1 || toks[0].kind !== 'word' || toks[0].text !== target) return '';
  return `${Buffer.byteLength(cmd.slice(0, s))}:${Buffer.byteLength(cmd.slice(0, e))}`;
}

function landings(cmd, cwd, home, utf8ok = true) {
  const cands = candidates(writes(cmd, cwd, home), home);
  // follow: resolve the whole path. Replace: resolve the directory, keep the name, since the
  // directory entry itself is what changes (a final `.`/`..` name is a directory: resolve it).
  const asked = cands.map((c) => (c.follow || /(^|\/)\.\.?$/.test(c.raw) ? c.raw : path.dirname(c.raw)));
  const got = realpaths(asked);
  return cands.map((c, i) => {
    const landing = asked[i] === c.raw ? got[i] : path.join(got[i], path.basename(c.raw));
    let flag = '';
    if (c.inplace) {
      try { const st = fs.statSync(landing); if (st.isFile() && st.nlink > 1) flag = 'multilink'; } catch { /* absent: no link */ }
    }
    return { landing, written: c.v, flag, kind: c.append ? 'append' : 'write', span: byteSpan(cmd, c.span, c.v, utf8ok) };
  });
}

module.exports = { landings, writes, sedTargets, teeTargets, installTargets };

if (require.main === module) {
  const arg = (n) => { const i = process.argv.indexOf(n); return i > 0 ? process.argv[i + 1] : undefined; };
  const cwd = arg('--cwd');
  const home = arg('--home');
  const chunks = [];
  process.stdin.on('data', (c) => { chunks.push(c); });
  process.stdin.on('end', () => {
    try {
      if (!cwd || !path.isAbsolute(cwd) || !home) throw new Error('usage: --cwd <abs> --home <dir>');
      const raw = Buffer.concat(chunks);
      const input = raw.toString('utf8');
      // Byte offsets are only honest when decoding lost nothing.
      const utf8ok = Buffer.from(input, 'utf8').equals(raw);
      process.stdout.write(landings(input, cwd, home, utf8ok).map((l) => `${l.landing}\0${l.written}\0${l.flag}\0${l.kind}\0${l.span}\0`).join(''));
    } catch (e) {
      process.stderr.write(`worktree-write-targets: ${e && e.message}\n`);
      process.exit(3);
    }
  });
}
