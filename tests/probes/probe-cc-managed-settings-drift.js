#!/usr/bin/env node
// Probe: scripts/verify-cc-managed-settings.sh + scripts/lib/cc-managed-settings-fingerprint.js
// (2026-10-02) — the per-build drift monitor behind HP-070 and scripts/lib/mod-policy.js.
//
// Fixture "builds" are HAND-WRITTEN JavaScript that mimics the SHAPE of CC 2.1.287's
// managed-settings code (same anchors, same call structure), never an excerpt of it — this repo
// is mirrored publicly and carries no vendored CC source. Each arm writes one or more fixture
// builds into a temp versions dir, takes a baseline from the clean fixture with --print, and
// runs the verifier against it.
//
//   clean            the baseline build itself → 0
//   renamed          every minified identifier renamed → 0 (normalization is the point)
//   doubled          the bundle embedded twice, identical → 0
//   predicate flip   `!==!1` → `===!0` → 1, diff names the predicate line
//   filter           `.json` → `.jsonc` → 1
//   tier order       remote and file swapped → 1
//   override         the stubbed env override starts returning a value → 1
//   second copy      a doubled bundle whose second copy differs → 1
//   anchor gone      allowManagedModsOnly removed → 2 (EMPTY, never clean)
//   older build      a build older than the baseline is skipped; alone it is "nothing inspected" → 2
//   filetier         the file-tier wrapper (2.1.302's diskless guard + org-only restrict-only
//                    transform): its guard, its org gate and its held-only flag each drift → 1;
//                    renamed → 0; its `.file?.()??` caller gone → 2; an older build without the
//                    wrapper is skipped, the same build at or above the baseline → 2
//   no versions dir  → 2
//   no node on PATH  → 2 (nothing was inspected, never a pass)
//   cache            a clean verdict is cached; a drift is never cached
//   baseline missing → 3
//
// Run: node tests/probes/probe-cc-managed-settings-drift.js

// SAFE_FOR_LIVE: yes   (mkdtempSync versions dir, baseline and cache per arm; never reads ~/.local/share/claude or ~/.cache/dhx)
// LIVE_RUNTIME: no   (hand-written fixture bundles only; no CC binary is read)
'use strict';
const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const ROOT = path.resolve(__dirname, '..', '..');
const VERIFY = process.env.DHX_PROBE_MS_VERIFY || path.join(ROOT, 'scripts', 'verify-cc-managed-settings.sh');

let pass = 0;
let fail = 0;
function check(name, ok, detail = '') {
  if (ok) { pass++; console.log(`  PASS ${name}`); } else { fail++; console.log(`  FAIL ${name}${detail ? ' — ' + detail : ''}`); }
}

// A hand-written bundle with the anchors the fingerprint lib looks for. `n` maps the minified
// names, so a rename arm can change every one of them.
const NAMES = { root: 'Ra', ov: 'Rb', plat: 'Pa', dirent: 'Fa', jsonf: 'Fb', loader: 'La', merge: 'Ma', cust: 'Ca', pathv: 'Wv', get: 'Ga', pred: 'Va', wsl: 'Wa', res: 'Ha', err: 'Ea', ft: 'Ta', always: 'Ua', held: 'Ka' };
function bundle(n = NAMES, o = {}) {
  const pred = o.pred || 'return r!==void 0&&r!==!1';
  const ext = o.ext || '.json';
  const order = o.order || '[...a!==null?["remote"]:[],...b!==null?[q()]:[],...c!==null?["file"]:[],...w.map(([,x])=>x)]';
  const ovBody = o.ovBody || 'return';
  // The file-tier wrapper, shaped like 2.1.302's: a diskless guard, then a per-document transform
  // that is restrict-only for a held document (the always-true predicate) or, in an org session,
  // a user-writable one; everything else passes through untouched.
  const ftGuard = o.ftGuard ?? 'if(e.diskless)return{settings:null,errors:[],loadState:"absent"};';
  const ftGate = o.ftGate || 'return o??=e.asksOrganization?.()===!0,o&&d()';
  const ftHeld = o.ftHeld || 'heldOnly:!0';
  const ftCall = o.ftCall ?? `e.file?.()??${n.ft}(e)`;
  const listing = o.bound
    ? `let S=Z().readdirSync(p).filter(${n.dirent});let m=S.map((y)=>y.name).sort(),k=new Set(S.filter((y)=>!y.isFile()).map((y)=>y.name));`
    : `let m=Z().readdirSync(p).filter(${n.dirent}).map((y)=>y.name).sort();`;
  return [
    'var pad0=1;',
    `function ${n.root}(){let e=${n.ov}();if(e!==void 0)return e;switch(${n.plat}()){case"macos":return"/Library/Application Support/ClaudeCode";default:return"/etc/claude-code"}}`,
    `function ${n.ov}(){${ovBody}}`,
    `function ${n.jsonf}(e){return e.endsWith("${ext}")&&!e.startsWith(".")}`,
    `function ${n.dirent}(e){return(e.isFile()||e.isSymbolicLink())&&${n.jsonf}(e.name)}`,
    `function ${n.loader}(e,n){let s=[],r={merged:{},found:!1,floors:new Set},c=X(Y(e,"managed-settings.json"));${n.merge}(r,c,s);let p=Y(e,"managed-settings.d");try{${listing}for(let y of m)${n.merge}(r,X(Y(p,y)),s)}catch(${n.err}){if(${n.err}.code!=="ENOENT")s.push(\`managed-settings.d read failed: \${${n.err}}\`)}return{settings:r.found?r.merged:null,errors:s}}`,
    `function ${n.merge}(e,n,s){let{settings:r}=n;if(!r)return;for(let i of K)if(e.floors.has(i))continue;e.merged=D(e.merged,r,${n.cust}),e.found=!0}`,
    `function ${n.cust}(e,n,s){if(Array.isArray(e)&&Array.isArray(n)){if(s==="fallbackModel")return n;return U([...e,...n])}return}`,
    `var ${n.pathv}=["pluginConfigs","cc-plugin-sec-default@builtin","options"];var ${n.get}=(e,r)=>[...${n.pathv},r].reduce(R,e);`,
    `function ${n.pred}(e){let r=${n.get}(e,"allowManagedModsOnly");${pred}}`,
    'var ZD="/mnt/c/Program Files/ClaudeCode";',
    `function ${n.wsl}(e){if(P()==="wsl"){if(e.wslInherits?.()){let s=${n.loader}(ZD,e.store);if(Q(s))return s}}return ${n.loader}(${n.root}(),e.store)}`,
    `function ${n.ft}(e){${ftGuard}let o,g=(d)=>{if(d===${n.always})return!0;${ftGate}},h=!1,c=${n.wsl}(e,(p,f,d)=>{if(p.settings===null||!g(d))return p;return h=!0,{...p,settings:{}}});if(!h)return c;return{...c,${ftHeld}}}`,
    `var ${n.always}=()=>!0;`,
    `function ${n.held}(e){if(e.asksOrganization?.()!==!0)return[];let s=${ftCall};return s.heldOffPlugins??[]}`,
    `function compose(){let ge=${order};return ${n.res}(ge)}`,
    `function ${n.res}(e,n){let i=e[0];if(!i)return{admin:null,merged:!1};let{managedSourcesBehavior:d,...c}=i,p=n==="merge"&&e.length>=2;return{admin:p?c:i,merged:p}}`,
    'var F1="remote-settings.json";var F2="could not be parsed as a JSON object; none of its settings are in effect";',
    'var pad1=2;',
  ].join('\n');
}

const renamed = Object.fromEntries(Object.entries(NAMES).map(([k, v]) => [k, `z${v}9`]));

function run(builds, { baselineFrom = 'clean', baselineVer = '2.1.287', baseline = null, env = {}, noVersionsDir = false } = {}) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-ccms-'));
  try {
    const vdir = path.join(tmp, 'versions');
    if (!noVersionsDir) fs.mkdirSync(vdir);
    for (const [ver, src] of Object.entries(builds)) if (!noVersionsDir) fs.writeFileSync(path.join(vdir, ver), src);
    const base = path.join(tmp, 'baseline.txt');
    if (baseline !== 'missing') {
      const srcFile = path.join(tmp, baselineVer);
      fs.writeFileSync(srcFile, baselineFrom === 'clean' ? bundle() : baselineFrom);
      const pr = spawnSync('bash', [VERIFY, '--print', srcFile], { encoding: 'utf8' });
      fs.writeFileSync(base, pr.stdout);
    }
    const cache = path.join(tmp, 'cache');
    const e = { ...process.env, CC_VERSIONS_DIR: vdir, CC_MS_BASELINE: base, CC_MS_CACHE_DIR: cache, ...env };
    const r1 = spawnSync('bash', [VERIFY], { env: e, encoding: 'utf8', timeout: 60000 });
    const cached = fs.existsSync(cache) ? fs.readdirSync(cache) : [];
    return { rc: r1.status, err: r1.stderr, cached, baselineText: baseline === 'missing' ? '' : fs.readFileSync(base, 'utf8') };
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}

console.log('A. baseline');
{
  const r = run({ '2.1.287': bundle() });
  check('A1 --print emits a baseline-build header and every section',
    /^# baseline-build: 2\.1\.287\n/.test(r.baselineText)
    && ['root', 'override', 'loader', 'filter', 'merge', 'customizer', 'predicate', 'wsl', 'filetier', 'tiers', 'literal']
      .every((s) => new RegExp(`^${s} `, 'm').test(r.baselineText)), r.baselineText.slice(0, 200));
  check('A2 the predicate line carries the operator, not just the literal',
    /^predicate return _!==void 0&&_!==!1}$/m.test(r.baselineText));
  check('A3 minified names are erased from the baseline', !/\b(La|Ma|Va|Fa|Fb)\b/.test(r.baselineText));
}

console.log('B. clean');
{
  const r = run({ '2.1.287': bundle() });
  check('B1 the baseline build itself → 0', r.rc === 0, r.err);
  check('B2 a clean verdict is cached', r.cached.length === 1, JSON.stringify(r.cached));
  const rn = run({ '2.1.288': bundle(renamed) });
  check('B3 every minified identifier renamed → still 0', rn.rc === 0, rn.err);
  const dbl = run({ '2.1.288': bundle() + '\n' + bundle() });
  check('B4 the bundle embedded twice, identical → 0', dbl.rc === 0, dbl.err);
}

console.log('C. drift');
{
  const p = run({ '2.1.288': bundle(NAMES, { pred: 'return r===!0' }) });
  check('C1 predicate flip → 1', p.rc === 1, p.err);
  check('C2 the diff names the predicate line', /predicate return _===!0}/.test(p.err) && /DRIFT on 2\.1\.288/.test(p.err), p.err);
  check('C3 a drift is never cached', p.cached.length === 0, JSON.stringify(p.cached));
  const f = run({ '2.1.288': bundle(NAMES, { ext: '.jsonc' }) });
  check('C4 drop-in filter .json → .jsonc → 1', f.rc === 1 && /\.jsonc/.test(f.err), f.err);
  const t = run({ '2.1.288': bundle(NAMES, { order: '[...c!==null?["file"]:[],...b!==null?[q()]:[],...a!==null?["remote"]:[],...w.map(([,x])=>x)]' }) });
  check('C5 tier order swapped → 1', t.rc === 1 && /tiers/.test(t.err), t.err);
  const o = run({ '2.1.288': bundle(NAMES, { ovBody: 'return process.env.CLAUDE_CODE_MANAGED_SETTINGS_PATH' }) });
  check('C6 the env override comes back to life → 1', o.rc === 1 && /override/.test(o.err), o.err);
  const two = run({ '2.1.288': bundle() + '\n' + bundle(NAMES, { pred: 'return r===!0' }) });
  check('C7 a doubled bundle whose second copy differs → 1', two.rc === 1, two.err);
}

console.log('E. loader shapes');
{
  // 2.1.292 binds the filtered listing to a local before .map (link-check bookkeeping); the
  // dirent-filter anchor must still resolve, and only the loader may move.
  const b = run({ '2.1.292': bundle(NAMES, { bound: true }) });
  check('E1 filtered listing bound to a local → extraction succeeds (no EMPTY)', (b.rc === 0 || b.rc === 1) && !/EMPTY EXTRACTION/.test(b.err), b.err);
  check('E2 …and reads as a loader-only drift → 1', b.rc === 1 && /^    > loader /m.test(b.err) && !/^    [<>] (filter|merge|customizer) /m.test(b.err), b.err);
  const br = run({ '2.1.292': bundle(renamed, { bound: true }) }, { baselineFrom: bundle(NAMES, { bound: true }) });
  check('E3 bound shape, renamed, against its own baseline → 0', br.rc === 0, br.err);
}

console.log('F. file-tier wrapper');
{
  const r = run({ '2.1.302': bundle() });
  check('F1 the filetier lines carry the org gate and the always-true short-circuit, not just the anchor',
    /^filetier return _\?\?=_\.asksOrganization\?\.\(\)===!0,_&&_\(\)}$/m.test(r.baselineText)
    && /^filetier if\(_===_\)return!0;$/m.test(r.baselineText)
    && /^filetier if\(_\.diskless\)return\{$/m.test(r.baselineText), r.baselineText.split('\n').filter((l) => l.startsWith('filetier')).join('\n'));
  // Each of these changes behaviour for a session that is NOT an org session.
  const g = run({ '2.1.303': bundle(NAMES, { ftGuard: '' }) });
  check('F2 the diskless guard gone from the wrapper → 1, the diff names filetier',
    g.rc === 1 && /^    < filetier if\(_\.diskless\)return\{$/m.test(g.err), g.err);
  const o = run({ '2.1.303': bundle(NAMES, { ftGate: 'return d()' }) });
  check('F3 the org gate dropped (restrict-only for every session) → 1, the diff names filetier',
    o.rc === 1 && /^    < filetier return _\?\?=_\.asksOrganization/m.test(o.err) && /^    > filetier return _\(\)}$/m.test(o.err), o.err);
  const h = run({ '2.1.303': bundle(NAMES, { ftHeld: 'heldOnly:!1' }) });
  check('F4 a literal flipped in the wrapper body → 1', h.rc === 1 && /^    > filetier \.\.\._,heldOnly:!1}$/m.test(h.err), h.err);
  const rn = run({ '2.1.303': bundle(renamed) });
  check('F5 the wrapper and its helpers renamed → 0', rn.rc === 0, rn.err);
  const gone = run({ '2.1.303': bundle(NAMES, { ftCall: `${NAMES.ft}(e)` }) });
  check('F6 the `.file?.()??` caller gone at or above the baseline → 2 and says EMPTY, naming filetier',
    gone.rc === 2 && /EMPTY EXTRACTION on 2\.1\.303/.test(gone.err) && /filetier: anchor/.test(gone.err), gone.err);
  const nocall = run({ '2.1.303': bundle(NAMES, { ftCall: 'e.file?.()??{settings:null}' }) });
  check('F7 `.file?.()??` present but calling nothing → 2, never clean', nocall.rc === 2 && /filetier: no/.test(nocall.err), nocall.err);
  // 2.1.301 shape: no wrapper of this kind. Below the baseline it is history, never EMPTY.
  const pre = bundle(NAMES, { ftCall: `${NAMES.ft}(e)` });
  const older = run({ '2.1.301': pre, '2.1.302': bundle() }, { baselineVer: '2.1.302' });
  check('F8 an older build lacking the anchor is skipped beside a clean baseline build → 0', older.rc === 0, older.err);
}

console.log('D. fail closed');
{
  const gone = run({ '2.1.288': bundle().replace(/allowManagedModsOnly/g, 'somethingElse') });
  check('D1 anchor gone → 2 and says EMPTY', gone.rc === 2 && /EMPTY EXTRACTION on 2\.1\.288/.test(gone.err), gone.err);
  check('D2 the EMPTY message names the missing anchor', /predicate: anchor/.test(gone.err), gone.err);
  const older = run({ '2.1.286': bundle(NAMES, { pred: 'return r===!0' }), '2.1.287': bundle() });
  check('D3 a build older than the baseline is skipped, even when it differs → 0', older.rc === 0, older.err);
  const onlyOlder = run({ '2.1.286': bundle() });
  check('D4 only older builds installed → 2 (nothing inspected, not a pass)', onlyOlder.rc === 2 && /nothing was inspected/.test(onlyOlder.err), onlyOlder.err);
  const nodir = run({}, { noVersionsDir: true });
  check('D5 no versions dir → 2', nodir.rc === 2, nodir.err);
  const nobase = run({ '2.1.287': bundle() }, { baseline: 'missing' });
  check('D6 baseline missing → 3', nobase.rc === 3, nobase.err);
  // A PATH holding every tool the verifier uses except node.
  const bin = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-ccms-bin-'));
  try {
    for (const t of ['bash', 'grep', 'sed', 'sort', 'head', 'stat', 'sha256sum', 'diff', 'mkdir', 'date', 'basename', 'cut', 'printf', 'dirname']) {
      const w = spawnSync('bash', ['-c', `command -v ${t}`], { encoding: 'utf8' }).stdout.trim();
      if (w.startsWith('/')) fs.symlinkSync(w, path.join(bin, t));
    }
    const nonode = run({ '2.1.287': bundle() }, { env: { PATH: bin } });
    check('D7 no node on PATH → 2, never a pass', nonode.rc === 2 && /node not on PATH/.test(nonode.err), nonode.err);
  } finally { fs.rmSync(bin, { recursive: true, force: true }); }
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
