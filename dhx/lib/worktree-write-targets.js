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
//   flag     '', 'multilink' (an in-place write to an existing file with a second hard link),
//            'unverified' (a recursive copy's existing destination could not be checked in full) or
//            'unplaced' (a copy mode that keeps source path prefixes or changes depth: cp --parents,
//            rsync -R / -d / --old-dirs / --files-from; landing is the destination, refused whole)
//   kind     'append' (a `>>` / `N>>` / `&>>` redirect, or tee -a), 'remove' (an entry mv /
//            rm / rmdir / unlink / rsync --remove-source-files takes away) or 'write' (everything
//            else) — 2026-10-13, so the guard can admit appends only to an append-only allowlist
//            entry and removals only where ruled
//   span     '<start>:<end>' byte offsets of the target word in the command as received, for a
//            redirect in the top-level string; '' otherwise. Emitted only when the slice
//            re-tokenizes to exactly that target and the input is valid UTF-8 (byte offsets are
//            what the guard's masking reads). The guard masks these bytes before re-running its
//            text rule — see the guard header's ALLOWLIST block.
// Exit 0 with no records = nothing judged; any other exit = analysis failed (the guard denies).
//
// WHAT IS A WRITE. Every output redirection at any depth the shared extractor unwraps (groups,
// subshells, loops, `exec`, bash -c / eval bodies, $( )), resolved in the shell that opens it; the
// file operands of tee, sed -i, dd of= and install; and since 2026-10-13 the landings of cp, mv,
// ln, link, rsync, rm, rmdir, unlink, mkdir, touch, truncate, chmod and perl -i (MODELLED — an
// enumerated set; see § COPY / MOVE below). Interpreters (python -c, node -e, …) stay with the
// guard's text rule. docs/decisions.md "The worktree Bash guard judges cp, mv, rsync and the other
// file-changing commands (2026-10-13)".
// WHERE IT LANDS. Redirects, tee and dd open the path and follow a final symlink; sed -i and
// install replace the directory entry, so a final symlink is replaced rather than written through
// (sed --follow-symlinks follows it). Measured 2026-10-13 on GNU sed / coreutils.
// WHICH DIRECTORY. deny-rules.js commandCwds: after a `cd`, both the new and the old directory
// count, since the cd may fail (operator ruling 2026-10-13: `cd missing; echo > ../x` writes from
// the old one). A directory known only at run time drops relative targets after it. A directory an
// isolated reading reaches (`eval "$X"`, a sourced stdin script) joins the shell that runs it: the
// extractor's DIRECTORY JOINS are put back into this file's own sequence of commands and redirects
// (`writes`), so `X='a; cd R'; eval "echo $X"; echo hi > f` is judged under R as well (2026-11-10;
// its 64-directory cap and what it over-refuses: `writes`). A top-level `$G` head that may be a cd
// (`H=cd; $H R; echo hi > f`) moves it too: `writes` passes commandCwds the string's own values
// (deny-rules.js headValues, RUN-TIME HEADS).
// NOT JUDGED (stated residuals): a target with any part completed at run time (`$VAR`, `$(…)`,
// `~user`, an xargs -I placeholder other than `{}`) — the guard header's load-bearing gap; a hard
// link inside a tree chmod -R or touch changes; a link created by this same command before it
// writes; a verb outside MODELLED.

'use strict';

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { extractCommands } = require('./shell-commands.js');
const { tokenize } = require('./shell-tokenize.js');
const { commandCwds, headValues, getopt, GRAMMAR, landings: copyLandings, optVal, hasOpt } = require('./deny-rules.js');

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

// ── COPY / MOVE / LINK / REMOVE / CREATE (2026-10-13, .planning/backlog/2026-10-13-worktree-bash-guard-misses-bare-cp-mv-rsync-into-main.md)
// cp / mv / ln / link / rsync reuse deny-rules.js's argv grammars and landings() (`-t DIR`, `-T`,
// DEST and DEST/<name>), so the two judges read those commands alike. Two properties per write,
// measured 2026-10-13 on GNU coreutils / rsync 3: `follow` — the path is opened through a final
// symlink (cp, touch, truncate, chmod) rather than the directory entry replaced (mv, ln, rsync,
// perl -i, mkdir, rm); `inplace` — an existing inode is changed, so a second hard link carries the
// change into the main checkout (cp, truncate, chmod; rsync even when content matches, through
// permissions). A path ending in `/` resolves through a final link whatever the verb
// (`rm -rf link/` emptied the main folder the link named).
const RM_G = { short: '', long: [], all: ['force', 'interactive', 'one-file-system', 'no-preserve-root', 'preserve-root', 'recursive', 'dir', 'verbose', 'help', 'version'] };
const RMDIR_G = { short: '', long: [], all: ['ignore-fail-on-non-empty', 'parents', 'verbose', 'help', 'version'] };
const MKDIR_G = { short: 'm', long: ['mode'], all: ['mode', 'parents', 'verbose', 'context', 'help', 'version'] };
const TOUCH_G = { short: 'rdt', long: ['reference', 'date'], all: ['no-create', 'date', 'no-dereference', 'reference', 'time', 'help', 'version'] };
const TRUNCATE_G = { short: 'sr', long: ['size', 'reference'], all: ['no-create', 'io-blocks', 'reference', 'size', 'help', 'version'] };
const REMOTE = /^[^/]*:/;   // rsync host:path / rsync:// — another host's file

// chmod: the first operand is the MODE, and a mode may itself look like an option (`chmod -x f`).
function chmodTargets(w) {
  const ops = [];
  let mode = false;
  let end = false;
  for (let k = 1; k < w.length; k++) {
    const a = w[k];
    if (!end && a === '--') { end = true; continue; }
    if (!end && a.startsWith('--')) {
      if (a.startsWith('--reference')) { mode = true; if (!a.includes('=')) k++; }
      continue;
    }
    if (!end && /^-[cfvR]+$/.test(a)) continue;
    if (!mode) { mode = true; continue; }
    ops.push(a);
  }
  return ops.map((v) => ({ v, follow: true, inplace: true }));
}

// perl -i[EXT]: rewrites its file operands by replacing them (a link or second hard link is left
// alone, measured). The program is the -e / -E value, else the first operand.
function perlTargets(w) {
  let inplace = false;
  let prog = false;
  const ops = [];
  for (let k = 1; k < w.length; k++) {
    const a = w[k];
    if (a === '--') { ops.push(...w.slice(k + 1)); break; }
    if (a.startsWith('-') && a.length > 1 && !a.startsWith('--')) {
      for (let j = 1; j < a.length; j++) {
        const c = a[j];
        if (c === 'i') { inplace = true; break; }                        // -i[EXT]: the rest is EXT
        if (c === 'e' || c === 'E') { prog = true; if (j === a.length - 1) k++; break; }
        if ('IMmxF0lCdD'.includes(c)) { if (j === a.length - 1 && 'IMm'.includes(c)) k++; break; }
      }
      continue;
    }
    if (a.startsWith('--')) continue;
    ops.push(a);
  }
  if (!inplace) return [];
  return (prog ? ops : ops.slice(1)).map((v) => ({ v, follow: false }));
}

// rsync options that follow a source link (operator ruling F2, 2026-10-13: --copy-unsafe-links is
// treated as following every link), and the modes refused whole (F3). rsync 3.2.7 takes no
// abbreviated long option and has no --no-copy-links (both measured: "unknown option").
const RSYNC_DEREF = ['-L', '--copy-links', '-k', '--copy-dirlinks', '--copy-unsafe-links'];
const RSYNC_UNPLACED = ['-R', '--relative', '-d', '--dirs', '--old-dirs', '--old-d', '--files-from'];
// rsync: its own short options (-t is --times, -T DIR the temp dir). The destination is replaced
// (follow false) but any matching file with a second hard link is changed in place; --temp-dir,
// --backup-dir and --partial-dir (relative ones under the destination) and --log-file /
// --write-batch are files rsync writes; --remove-source-files removes its local sources even when
// the destination is another host's.
function rsyncTargets(w) {
  const g = GRAMMAR.rsync;
  const { ops, opts } = getopt(w.slice(1), g);
  const out = [];
  if (!ops.length) return out;
  const dest = ops[ops.length - 1].v;
  const remoteDest = REMOTE.test(dest);
  const srcs = ops.slice(0, -1).map((o) => o.v);
  if (ops.length >= 2 && hasOpt(opts, '--remove-source-files')) {
    for (const s of srcs) if (!REMOTE.test(s)) out.push({ v: s, follow: false, kind: 'remove' });
  }
  for (const [n, v] of opts) {
    if (v === undefined || v === '') continue;
    if (n === '--log-file' || n === '--write-batch' || n === '--only-write-batch') out.push({ v, follow: true });
    if (n === '-T' || n === '--temp-dir' || n === '--backup-dir' || n === '--partial-dir') {
      out.push({ v, follow: true });
      if (!remoteDest && !path.isAbsolute(v) && !v.startsWith('~')) out.push({ v: `${dest.replace(/\/+$/, '')}/${v}`, follow: true });
    }
  }
  if (remoteDest || ops.length < 2) return out;
  for (const l of copyLandings(ops, opts, g)) out.push({ v: l.v, follow: false, inplace: true, under: l.dir });
  // Path-keeping and depth-changing modes land where DEST/<name> does not say (operator ruling F3,
  // 2026-10-13: refused whole, not modelled).
  if (hasOpt(opts, ...RSYNC_UNPLACED)) out.push({ walk: { verb: 'rsync', root: dest, srcs: [], refuse: true } });
  else if (hasOpt(opts, '-r', '-a', '--recursive', '--archive')) {
    const full = hasOpt(opts, '-K', '--keep-dirlinks', '-f', '-F', '-C', '--filter', '--exclude', '--include', '--exclude-from',
      '--include-from', '--cvs-exclude') || opts.some(([n]) => n.startsWith('--delete') || n === '--del');
    out.push({ walk: { verb: 'rsync', root: dest, srcs: srcs.filter((s) => !REMOTE.test(s)), full, dirlinks: hasOpt(opts, '-K', '--keep-dirlinks'),
      deref: hasOpt(opts, ...RSYNC_DEREF) } });
  }
  return out;
}

const CP_NODEREF = new Set(['-P', '-H', '-d', '-a', '--no-dereference', '--archive']);
// cp / mv / ln / link.
function copyTargets(h, w) {
  const g = GRAMMAR[h];
  const { ops, opts } = getopt(w.slice(1), g);
  if (h === 'link') return ops.length === 2 ? [{ v: ops[1].v, follow: false }] : [];
  if (h === 'ln') {
    let lands = ops.length === 1 && optVal(opts, '-t', '--target-directory') === undefined
      ? [{ v: path.basename(ops[0].v) }] : copyLandings(ops, opts, g);
    // -n: a destination that is a link to a folder is replaced, not entered.
    if (hasOpt(opts, '-n', '--no-dereference')) lands = lands.filter((l) => l.dir === undefined || optVal(opts, '-t', '--target-directory') !== undefined);
    return lands.map((l) => ({ v: l.v, follow: false, under: l.dir }));
  }
  const out = [];
  const tdir = optVal(opts, '-t', '--target-directory');
  if (h === 'mv') {
    const srcs = tdir !== undefined ? ops : ops.slice(0, -1);
    if (tdir !== undefined || ops.length >= 2) for (const o of srcs) out.push({ v: o.v, follow: false, kind: 'remove' });
    for (const l of copyLandings(ops, opts, g)) out.push({ v: l.v, follow: false, under: l.dir });
    return out;
  }
  // cp: writes through a final link and into an existing inode, unless it replaces the entry.
  const replace = hasOpt(opts, '--remove-destination', '-l', '--link', '-s', '--symbolic-link');
  for (const l of copyLandings(ops, opts, g)) out.push({ v: l.v, follow: !replace, inplace: !replace, under: l.dir });
  if (tdir === undefined && ops.length < 2) return out;
  const root = tdir !== undefined ? tdir : ops[ops.length - 1].v;
  // --parents lands at DEST/<the source's whole path>, not DEST/<name>: refused whole (operator ruling F3, 2026-10-13).
  if (hasOpt(opts, '--parents')) { out.push({ walk: { verb: 'cp', root, srcs: [], refuse: true } }); return out; }
  if (hasOpt(opts, '-r', '-R', '-a', '--recursive', '--archive')) {
    // Links inside a source tree: the last of -L vs -P / -H / -d / -a wins (operator ruling F1;
    // GNU cp 9.4, 19 spellings measured 2026-10-13). -H follows command-line operands only.
    let deref = false;
    for (const [n] of opts) {
      if (n === '-L' || n === '--dereference') deref = true;
      else if (CP_NODEREF.has(n)) deref = false;
    }
    out.push({ walk: { verb: 'cp', root, srcs: (tdir !== undefined ? ops : ops.slice(0, -1)).map((o) => o.v),
      into: tdir !== undefined, noT: hasOpt(opts, '-T', '--no-target-directory'), replace, deref } });
  }
  return out;
}

function removeTargets(h, w) {
  if (h === 'unlink') return w.length === 2 ? [{ v: w[1], follow: false, kind: 'remove' }] : [];
  const { ops, opts } = getopt(w.slice(1), h === 'rm' ? RM_G : RMDIR_G);
  const out = ops.map((o) => ({ v: o.v, follow: false, kind: 'remove' }));
  if (h === 'rmdir' && hasOpt(opts, '-p', '--parents')) {
    for (const o of ops) for (let p = path.dirname(o.v.replace(/\/+$/, '')); p !== '.' && p !== '/' && p !== ''; p = path.dirname(p)) out.push({ v: p, follow: false, kind: 'remove' });
  }
  return out;
}

const COPY_HEADS = new Set(['cp', 'mv', 'ln', 'link']);
const REMOVE_HEADS = new Set(['rm', 'rmdir', 'unlink']);
// Every head this analyser models — the guard's write-shaped gate lists the same names.
const MODELLED = ['tee', 'sed', 'dd', 'install', 'cp', 'mv', 'ln', 'link', 'rsync', 'rm', 'rmdir', 'unlink', 'mkdir', 'touch', 'truncate', 'chmod', 'perl'];

function commandTargets(c) {
  const w = c.words;
  const h = path.basename(w[0] || '');
  if (h === 'tee') return teeTargets(w);
  if (h === 'sed') return sedTargets(w);
  if (h === 'dd') return w.filter((a) => a.startsWith('of=')).map((a) => ({ v: a.slice(3), follow: true, inplace: true }));
  if (h === 'install') return installTargets(w);
  if (COPY_HEADS.has(h)) return copyTargets(h, w);
  if (h === 'rsync') return rsyncTargets(w);
  if (REMOVE_HEADS.has(h)) return removeTargets(h, w);
  if (h === 'mkdir') {
    const { ops, opts } = getopt(w.slice(1), MKDIR_G);
    const p = hasOpt(opts, '-p', '--parents');
    return ops.map((o) => ({ v: o.v, follow: false, mkdirp: p }));
  }
  if (h === 'touch') {
    const { ops, opts } = getopt(w.slice(1), TOUCH_G);
    return ops.map((o) => ({ v: o.v, follow: !hasOpt(opts, '-h', '--no-dereference') }));
  }
  if (h === 'truncate') return getopt(w.slice(1), TRUNCATE_G).ops.map((o) => ({ v: o.v, follow: true, inplace: true }));
  if (h === 'chmod') return chmodTargets(w);
  if (h === 'perl') return perlTargets(w);
  return [];
}

// A word whose value is completed at run time carries this mark, so every path built from it
// (DEST/<name>, -t DIR/<name>, a relative --temp-dir) is recognisably unknown and dropped. It
// keeps a leading `-`, so `-t$(x)` still parses as the option it is.
const MARK = '\u0000';
const marked = (v) => typeof v === 'string' && v.includes(MARK);

// Every write the command makes: { v (as written), follow, inplace, kind, cwds } or { walk, cwds }.
function writes(cmd, cwd, home) {
  const ex = extractCommands(cmd, { writeInfo: true });
  // The extractor stopped short (its step budget): writes it never reached are unseen, so this is a parser
  // failure, which the guard denies (a containment guard does not go quiet when its analysis is down).
  if (ex.budget) throw new Error('step budget');
  // Replay each redirect in its own shell at its own place among the commands, so a `cd` before
  // it moves it and one after does not. Each DIRECTORY JOIN of the extractor (`joins: [{ at, scope,
  // from }]`, `at` counting the commands before it) goes back at its place too, ahead of the
  // redirects recorded at the same index, and commandCwds unions the directory the reading reached
  // into everything after it. A redirect at the join's index is usually the next command's, opened
  // after the reading ran: placing the join after it instead would miss `X='a; cd R'; eval "echo $X";
  // echo hi > f`. Two over-refusals follow from the extractor's places, as an in-place cd there
  // already gives (`{ cd R; } > f`, `f() { cd R; }; echo > f`): a redirect on a group or loop
  // enclosing the reading is recorded at the construct's end (at the join's index when the reading
  // is its last command), so it follows the join though bash opens it first; and a function body's
  // reading joins where the body is written, called or not.
  const seq = [];
  const reds = ex.redirects.filter((r) => r.target !== undefined);
  const joins = ex.joins || [];
  let ri = 0;
  let ji = 0;
  ex.commands.forEach((c, i) => {
    while (ji < joins.length && joins[ji].at <= i) seq.push({ join: joins[ji++] });
    while (ri < reds.length && reds[ri].at <= i) seq.push({ red: reds[ri++] });
    seq.push({ cmd: c });
  });
  while (ji < joins.length) seq.push({ join: joins[ji++] });
  while (ri < reds.length) seq.push({ red: reds[ri++] });
  const entry = (e) => e.cmd
    || (e.join ? { words: [], via: [], scope: e.join.scope, join: e.join.from } : { words: [':'], scope: e.red.scope, via: [] });
  // JOIN CAP. When a join would leave a scope more than 64 candidate directories (its own plus the
  // reading's), or more than 64 previous directories for a later `cd -`, commandCwds keeps the scope's
  // own and adds null (known only at run time), which drops relative targets here (candidates); the
  // extractor's contract is that consumers fail closed past the cap. So when commandCwds reports a
  // capped scope (in any shell, joined into the writer's or not) and the command writes anything, the
  // analysis fails, which the guard denies. Six relative cds that may fail already give a scope 64
  // directories, so a reading joined after them that adds a directory outside those 64 is refused (an
  // over-refusal; in-place cds are not capped).
  const capped = new Set();
  // A top-level `$G` head may be a cd (G=cd): commandCwds reads it both ways from the string's own values.
  const cwds = commandCwds(seq.map(entry), cwd, home, false, [], capped, headValues(cmd, ex.commands));
  const out = [];
  seq.forEach((e, k) => {
    if (e.join) return;
    if (e.red) {
      if (!e.red.unknown) out.push({ v: e.red.target, follow: true, inplace: true, append: e.red.append, span: e.red.span, cwds: cwds[k] });
      return;
    }
    const unknown = new Set([...(e.cmd.unknown || []), ...(e.cmd.subst || [])]);
    const via = (e.cmd.via || []).join(' ');
    // find -exec / xargs place their arguments at run time: a `{}` word is unknown, and xargs
    // without one appends them after the last written word, so that word is not the destination.
    const placeholder = /xargs|find/.test(via);
    const words = e.cmd.words.map((x, i) => (unknown.has(i) || (placeholder && x.includes('{}')) ? (x.startsWith('-') ? x : '') + MARK : x));
    if (/xargs/.test(via) && !e.cmd.words.some((x) => x.includes('{}'))) words.push(MARK);
    for (const t of commandTargets({ ...e.cmd, words })) {
      if (t.walk) { if (!marked(t.walk.root)) out.push({ ...t, cwds: cwds[k] }); continue; }
      if (!marked(t.v)) out.push({ ...t, cwds: cwds[k] });
    }
  });
  if (capped.size && out.length) throw new Error('a directory join past its 64-candidate cap');
  return out;
}

function candidates(list, home) {
  const res = [];
  for (const t of list) {
    if (t.walk) continue;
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

// ── RECURSIVE COPIES (operator ruling F4, 2026-10-13). A cp -r / rsync -r writes below its
// destination, where an entry already standing can carry the write out: cp writes through a link
// and into a file with a second hard link; rsync changes a hard-linked file's permissions and,
// with --keep-dirlinks, enters a link to a folder. Only the entries the copy can touch are checked
// — each source name mapped onto the destination — so an unrelated link elsewhere in it (a lane's
// node_modules pointing at main) is no veto. A source link the copy follows is walked as the folder
// it names (2026-10-13). A source not known here, an rsync filter, --delete or
// --keep-dirlinks walks the whole existing destination instead. The entry budget is spent only on
// destination entries that already stand (operator ruling F1, 2026-10-13: an entry the copy creates
// fresh cannot be a link, and counting source entries refused 5,001 files into an empty folder; a
// source too large to list ends in the analyser's own timeout, which the guard denies). Past the
// budget, or on a folder that cannot be read, the destination is reported 'unverified' and the guard
// denies wherever it lands (ruling F1 of the flagged-landings change).
const WALK_BUDGET = Number(process.env.DHX_WT_WALK_BUDGET) > 0 ? Number(process.env.DHX_WT_WALK_BUDGET) : 5000;
function lst(p) { try { return fs.lstatSync(p); } catch (e) { if (e.code === 'ENOENT' || e.code === 'ENOTDIR') return null; throw e; } }
function walkLandings(walks, home) {
  const out = [];
  const state = { n: 0 };
  for (const t of walks) {
    const wk = t.walk;
    const res = (v, d) => {
      if (v === '~' || v.startsWith('~/')) return home + v.slice(1);
      if (v.startsWith('~')) return null;
      return path.isAbsolute(v) ? v : d === null ? null : `${d}/${v}`;
    };
    for (const d of t.cwds || []) {
      const rootRaw = res(wk.root, d);
      if (rootRaw === null) continue;
      const root = realpaths([rootRaw])[0];
      if (wk.refuse) { out.push({ landing: root, written: wk.root, flag: 'unplaced', kind: 'write', span: '' }); continue; }
      try {
        walkOne(wk, root, wk.srcs.map((s) => (marked(s) ? null : res(s, d))), state, out);
      } catch (e) {
        out.push({ landing: root, written: wk.root, flag: 'unverified', kind: 'write', span: '' });
      }
    }
  }
  return out;
}
function walkOne(wk, root, srcs, state, out) {
  const rootSt = (() => { try { return fs.statSync(root); } catch { return null; } })();
  if (!rootSt || !rootSt.isDirectory()) return;              // a fresh destination: nothing stands there
  const tick = () => { if (++state.n > WALK_BUDGET) throw new Error('budget'); };
  // What one existing destination entry does to the copy: a landing to report, and whether to go on below it.
  const visit = (dst, srcIsDir) => {
    const st = lst(dst);
    if (!st) return null;
    tick();
    if (st.isSymbolicLink()) {
      const enter = wk.verb === 'cp' ? !(wk.replace && !srcIsDir) : wk.dirlinks && srcIsDir;
      if (!enter) return null;
      const to = realpaths([dst])[0];
      out.push({ landing: to, written: dst, flag: '', kind: 'write', span: '' });
      try { return fs.statSync(to).isDirectory() ? to : null; } catch { return null; }
    }
    if (st.isFile() && st.nlink > 1 && !(wk.verb === 'cp' && wk.replace)) out.push({ landing: dst, written: dst, flag: 'multilink', kind: 'write', span: '' });
    return st.isDirectory() ? dst : null;
  };
  const full = (dir) => {
    for (const name of fs.readdirSync(dir)) { const next = visit(`${dir}/${name}`, true); if (next) full(next); }
  };
  if (wk.full || srcs.some((s) => s === null || /[*?[]/.test(s))) { full(root); return; }
  // A source link the copy follows (cp -L, rsync -L / -k / --copy-unsafe-links) is walked as what it
  // names: a Dirent of a link is never a directory. One that names nothing or loops is skipped by
  // the copy itself (cp and rsync both, measured 2026-10-13); any other error is 'unverified'.
  const namesDir = (p) => {
    try { return fs.statSync(p).isDirectory(); } catch (e) { if (['ENOENT', 'ENOTDIR', 'ELOOP'].includes(e.code)) return false; throw e; }
  };
  const pair = (src, dst) => {
    for (const ent of fs.readdirSync(src, { withFileTypes: true })) {
      const isDir = ent.isDirectory() || (wk.deref === true && ent.isSymbolicLink() && namesDir(`${src}/${ent.name}`));
      const next = visit(`${dst}/${ent.name}`, isDir);
      if (isDir && next) pair(`${src}/${ent.name}`, next);
    }
  };
  for (const s of srcs) {
    let sst;
    try { sst = fs.statSync(s); } catch { full(root); return; }   // a source not readable here
    if (!sst.isDirectory()) continue;                            // one file: its landing is judged directly
    const base = path.basename(s.replace(/\/+$/, ''));
    // Where the source's own folder lands: rsync `src/` copies its contents into DEST; cp -r into
    // an existing folder (or -t DIR) makes DEST/<name>, and cp -T copies onto DEST itself.
    let top;
    if (wk.verb === 'rsync') top = s.endsWith('/') ? root : `${root}/${base}`;
    else top = wk.noT ? root : `${root}/${base}`;
    const next = top === root ? root : visit(top, true);
    if (next) pair(s, next);
  }
}

function landings(cmd, cwd, home, utf8ok = true) {
  const all = writes(cmd, cwd, home);
  const cands = candidates(all, home);
  // follow: resolve the whole path. Replace: resolve the directory, keep the name, since the
  // directory entry itself is what changes (a final `.`/`..` name is a directory, and a trailing
  // `/` makes the kernel follow a final link: resolve both).
  const asked = cands.map((c) => (c.follow || /(^|\/)\.\.?$/.test(c.raw) || c.raw.endsWith('/') ? c.raw : path.dirname(c.raw)));
  const got = realpaths(asked);
  const out = [];
  cands.forEach((c, i) => {
    const landing = asked[i] === c.raw ? got[i] : path.join(got[i], path.basename(c.raw));
    let flag = '';
    const stat = (f, p) => { try { return f(p); } catch { return null; } };
    // DEST/<name> is written only when DEST stands as a folder; otherwise the command writes DEST
    // itself (judged on its own) or fails.
    if (c.under !== undefined) { const d = stat(fs.statSync, path.dirname(c.raw)); if (!d || !d.isDirectory()) return; }
    // mkdir -p onto a folder that already stands changes nothing.
    if (c.mkdirp) { const d = stat(fs.statSync, landing); if (d && d.isDirectory()) return; }
    // The inode the write changes: the resolved file when it follows, else the entry itself (a
    // link that rsync replaces is not the file it names).
    const st = stat(c.follow ? fs.statSync : fs.lstatSync, landing);
    if (c.inplace && st && st.isFile() && st.nlink > 1) flag = 'multilink';
    out.push({ landing, written: c.v, flag, kind: c.append ? 'append' : c.kind || 'write', span: byteSpan(cmd, c.span, c.v, utf8ok) });
  });
  return out.concat(walkLandings(all.filter((t) => t.walk), home));
}

module.exports = { landings, writes, sedTargets, teeTargets, installTargets, MODELLED };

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
