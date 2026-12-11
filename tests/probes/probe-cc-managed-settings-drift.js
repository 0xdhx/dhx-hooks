#!/usr/bin/env node
// Probe: scripts/verify-cc-managed-settings.sh + scripts/lib/cc-managed-settings-fingerprint.js
// (2026-10-02) — the per-build drift monitor behind HP-070 and scripts/lib/mod-policy.js.
//
// Fixture "builds" are HAND-WRITTEN JavaScript that mimics the SHAPE of CC 2.1.287's
// managed-settings code, plus 2.1.302's organization-session chain and its `// @bun` module
// layout (same anchors, same call structure), never an excerpt of it — this repo
// is mirrored publicly and carries no vendored CC source. Each arm writes one or more fixture
// builds into a temp versions dir, takes a baseline from the clean fixture with --print, and
// runs the verifier against it.
//
//   clean            the baseline build itself → 0
//   renamed          every minified identifier renamed → 0 (numbering is the point)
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
//   cache            a clean verdict is cached; a drift is never cached; a lib-only or
//                    numbering-helper-only change re-judges (H1, H2: a temp copy of the scripts)
//   baseline missing → 3
//   2.1.327 (J)      the predicate in a module of its own importing the path helper, and the
//                    option filter gathering the plugin identities (optcollect's wrapper gone)
//                    → 0 against its own baseline and renamed; → 1 (drift, never EMPTY) against
//                    the 2.1.325 shape; the helper reaching another key → 1; no identity list → 2;
//                    the loader's per-document rollback wrapper fingerprinted as `apply` → 0,
//                    its rollback dropped → 1, the wrapper appearing → 1 (the link moves)
//   reproducers (G)  the 2026-10-17 reviewers' cases: `P===up` → `P===P`, `r(B)` → `r(up)`, a
//                    swapped transform or wsl callee, the factory binding moved or inlined, a
//                    method / inline-arrow fallback, an earlier same-named function, the entry
//                    list gaining "cli", acceptance disabled, the option name removed, the
//                    transform returning empty settings → 1 or 2; two copies swapping places and
//                    a full consistent rename → 0. Each read clean or mis-reported against the
//                    erase-every-name lib (negative control: the 2026-10-17 decisions row).
//
// Run: node tests/probes/probe-cc-managed-settings-drift.js

// SAFE_FOR_LIVE: yes   (mkdtempSync versions dir, baseline and cache per arm, and a temp copy of the scripts for H; never reads ~/.local/share/claude or ~/.cache/dhx)
// LIVE_RUNTIME: no   (hand-written fixture bundles only; no CC binary is read)
'use strict';
const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
// AC-2 (2026-10-31): a spawn backstop whose expiry fails a cell scales by the runner's load factor
// (DHX_PROBE_LOAD_FACTOR, unset on a hand run → the declared bound).
const { scaled } = require(path.join(__dirname, 'lib', 'load-factor.js'));
const _T60000 = scaled(60000);  // verifier spawn backstop: on expiry rc is null and the cell fails

const ROOT = path.resolve(__dirname, '..', '..');
const VERIFY = process.env.DHX_PROBE_MS_VERIFY || path.join(ROOT, 'scripts', 'verify-cc-managed-settings.sh');

let pass = 0;
let fail = 0;
function check(name, ok, detail = '') {
  if (ok) { pass++; console.log(`  PASS ${name}`); } else { fail++; console.log(`  FAIL ${name}${detail ? ' — ' + detail : ''}`); }
}

// A hand-written bundle with the anchors the fingerprint lib looks for. `n` maps the minified
// names, so a rename arm can change every one of them. Laid out as CC ships it: ES-module chunks,
// each opening with a `// @bun` header — the entrypoint list lives in its own module and the main
// module imports it, so the lib's import-to-export resolution is exercised.
const NAMES = {
  root: 'Ra', ov: 'Rb', plat: 'Pa', dirent: 'Fa', jsonf: 'Fb', loader: 'La', apply: 'Ap', merge: 'Ma', cust: 'Ca', pathv: 'Wv', get: 'Ga', step: 'Gs', pred: 'Va', wsl: 'Wa', res: 'Ha', err: 'Ea', ft: 'Ta', always: 'Ua', held: 'Ka', held2: 'Kb',
  // the organization-session option chain (2.1.302 shape)
  tr: 'Tr', td: 'Td', oc: 'Oc', ids: 'Id', vt: 'Vt', vb: 'Vb', of: 'Of', oa: 'Oa', on: 'On', us: 'Us',
  // the organization-session answer
  ask: 'Ak', st: 'St', src: 'Sc', s1: 'Sa', s2: 'Sb', s3: 'Sd', set: 'Se', el: 'El', flag: 'Fl', inst: 'In', mdm: 'Hd', sel: 'Hs', ctx: 'Cx',
};
function bundle(n = NAMES, o = {}) {
  const pred = o.pred || 'return r!==void 0&&r!==!1';
  const ext = o.ext || '.json';
  const order = o.order || '[...a!==null?["remote"]:[],...b!==null?[q()]:[],...c!==null?["file"]:[],...w.map(([,x])=>x)]';
  const ovBody = o.ovBody || 'return';
  // The file-tier wrapper, shaped like 2.1.302's: a diskless guard, then a per-document pass that
  // is restrict-only for a held document (the always-true predicate) or, in an org session, a
  // user-writable one; a second pass sends those documents through the transform.
  const ftGuard = o.ftGuard ?? 'if(e.diskless)return{settings:null,errors:[],loadState:"absent"};';
  const ftGate = o.ftGate || 'return o??=e.asksOrganization?.()===!0,o&&d()';
  const ftHeld = o.ftHeld || 'heldOnly:!0';
  const ftSelf = o.ftSelf || `if(d===${n.always})return!0;`;
  const ftArg = o.ftArg || 'd';
  const ftWsl1 = o.ftWsl1 || n.wsl;
  const ftWsl2 = o.ftWsl2 || n.wsl;
  const ftTr = o.ftTr || n.tr;
  const ftCall = o.ftCall ?? `e.file?.()??${n.ft}(e)`;
  const ftCall2 = o.ftCall2 ?? `e.file?.()??${n.ft}(e)`;
  const bind = o.bind ?? `e.file=()=>${n.ft}(e)`;
  const listing = o.bound
    ? `let S=Z().readdirSync(p).filter(${n.dirent});let m=S.map((y)=>y.name).sort(),k=new Set(S.filter((y)=>!y.isFile()).map((y)=>y.name));`
    : `let m=Z().readdirSync(p).filter(${n.dirent}).map((y)=>y.name).sort();`;
  const entries = o.entries || '"remote_cowork","remote_cowork_trigger"';
  const accept = o.accept || `if(${n.oa}(c))r[i]=c`;
  const modOpts = o.modOpts ?? '"allowManagedModsOnly"';
  const trOut = o.trOut || 'settings:s';
  // The transform's changed-key local and the message interpolation that reads it (2.1.309 reads
  // `${i.map(({key:c})=>c).join(", ")}`; the default keeps the brace-free 2.1.302 shape).
  const trL = o.trL || 'i';
  const trIn = o.trIn || `${trL}.length`;
  const predFn = `function ${n.pred}(e){let r=${n.get}(e,"allowManagedModsOnly");${pred}}`;
  // 2.1.327 gathers the identities inside the option filter and drops optcollect's wrapper (o.opt327).
  const optFilter = o.opt327
    ? `function ${n.of}(e){let n=new Map([...${n.ids},${n.vt}].flatMap((c)=>{let u=R(e,["pluginConfigs",c,"options"]);return Object.entries(L(u)?u:{}).filter(([,p])=>p===!1||${n.oa}(p))})),r={};for(let i of ${n.on}.policyModOptions){let c=n.get(i);${accept}}return Object.keys(r).length>0?{[${n.vt}]:{options:r}}:void 0}`
    : `function ${n.of}(e){let n=R(e,["pluginConfigs",${n.vt},"options"]),r={};for(let i of ${n.on}.policyModOptions){let c=L(n)?n[i]:void 0;${accept}}return Object.keys(r).length>0?{[${n.vt}]:{options:r}}:void 0}`;
  const optCollect = o.opt327
    ? `function ${n.oc}(e){let n={};if(e.parentSettingsBehavior==="merge")n.parentSettingsBehavior="merge";let s=${n.of}(e);if(s!==void 0)n.pluginConfigs=s;return n}`
    : `function ${n.oc}(e){let n={};if(e.parentSettingsBehavior==="merge")n.parentSettingsBehavior="merge";let r=Object.fromEntries([...${n.ids},${n.vt}].flatMap((c)=>Object.entries(e.pluginConfigs?.[c]?.options??{}))),s=${n.of}({pluginConfigs:{[${n.vt}]:{options:r}}});if(s!==void 0)n.pluginConfigs=s;return n}`;
  return [
    '// @bun @bytecode',
    `var ${n.el}=[${entries}];export{${n.el}};`,
    ...(o.predModule ? ['// @bun @bytecode', `import{${n.get}}from"/$bunfs/root/chunk-main.js";`, 'var pad2=3;', predFn] : []),
    '// @bun @bytecode',
    `import{${n.el}}from"/$bunfs/root/chunk-entry.js";`,
    'var pad0=1;',
    ...(o.prefix ? [o.prefix] : []),
    `function ${n.root}(){let e=${n.ov}();if(e!==void 0)return e;switch(${n.plat}()){case"macos":return"/Library/Application Support/ClaudeCode";default:return"/etc/claude-code"}}`,
    `function ${n.ov}(){${ovBody}}`,
    `function ${n.jsonf}(e){return e.endsWith("${ext}")&&!e.startsWith(".")}`,
    `function ${n.dirent}(e){return(e.isFile()||e.isSymbolicLink())&&${n.jsonf}(e.name)}`,
    // 2.1.327 routes each document through a rollback wrapper instead of calling the merge (o.applyWrap).
    ...(o.applyWrap
      ? [`function ${n.loader}(e,n){let s=[],r={merged:{},found:!1,floors:new Set};${n.apply}(r,s,()=>X(Y(e,"managed-settings.json")));let p=Y(e,"managed-settings.d"),m=[];try{${listing.replace(/^let m=/, 'm=')}}catch(${n.err}){if(${n.err}.code!=="ENOENT")s.push(\`managed-settings.d read failed: \${${n.err}}\`)}for(let y of m)${n.apply}(r,s,()=>X(Y(p,y)));return{settings:r.found?r.merged:null,errors:s}}`,
         `function ${n.apply}(e,s,f){let l=s.length,y={...e,floors:new Set(e.floors)};try{${n.merge}(e,f(),s)}catch(x){${o.applyCatch ?? 'Object.assign(e,y),s.length=l,'}s.push(String(x))}}`]
      : [`function ${n.loader}(e,n){let s=[],r={merged:{},found:!1,floors:new Set},c=X(Y(e,"managed-settings.json"));${n.merge}(r,c,s);let p=Y(e,"managed-settings.d");try{${listing}for(let y of m)${n.merge}(r,X(Y(p,y)),s)}catch(${n.err}){if(${n.err}.code!=="ENOENT")s.push(\`managed-settings.d read failed: \${${n.err}}\`)}return{settings:r.found?r.merged:null,errors:s}}`]),
    `function ${n.merge}(e,n,s){let{settings:r}=n;if(!r)return;for(let i of K)if(e.floors.has(i))continue;e.merged=D(e.merged,r,${n.cust}),e.found=!0}`,
    `function ${n.cust}(e,n,s){if(Array.isArray(e)&&Array.isArray(n)){if(s==="fallbackModel")return n;return U([...e,...n])}return}`,
    `function ${n.step}(e,r){return typeof e==="object"&&e!==null?new Map(Object.entries(e)).get(r):void 0}`,
    `var ${n.pathv}=["pluginConfigs","cc-plugin-sec-default@builtin","options"];var ${n.get}=(e,r)=>[...${n.pathv},r].reduce(${n.step},e);`,
    ...(o.predModule ? [] : [predFn]),
    'var ZD="/mnt/c/Program Files/ClaudeCode";',
    `function ${n.wsl}(e){if(P()==="wsl"){if(e.wslInherits?.()){let s=${n.loader}(ZD,e.store);if(Q(s))return s}}return ${n.loader}(${n.root}(),e.store)}`,
    `function ${n.ft}(e){${ftGuard}let o,g=(d)=>{${ftSelf}${ftGate}},h=!1,c=${ftWsl1}(e,(p,f,d)=>{if(p.settings===null||!g(${ftArg}))return p;return h=!0,{...p,settings:{}}});if(!h)return c;let m=${ftWsl2}(e,(p,f,d)=>{if(p.settings===null||!g(d))return{...p,settings:{}};return ${ftTr}(p,p.settings,f)});return{...c,settings:m.settings,${ftHeld}}}`,
    `var ${n.always}=()=>!0;`,
    `function ${n.held}(e){if(e.asksOrganization?.()!==!0)return[];let s=${ftCall};return s.heldOffPlugins??[]}`,
    `function ${n.held2}(e){return(${ftCall2}).errors}`,
    // the option chain
    `var ${n.vb}="cc-plugin-sec-default";`,
    `var ${n.vt}=\`\${${n.vb}}@builtin\`,${n.ids}=["sec-default@builtin"],${n.on}=Object.freeze({settings:Object.freeze(["allowManagedHooksOnly"]),policyModOptions:Object.freeze([${modOpts}])});`,
    optFilter,
    `function ${n.oa}(e){return e!==!1&&typeof e==="boolean"}`,
    `var ${n.us}=[...${n.on}.policyModOptions.map((e)=>({path:["pluginConfigs",${n.vt},"options",e],holds:${n.oa}}))];`,
    optCollect,
    `function ${n.td}(e,n){let r=(s,i)=>i==="disableAllHooks"&&s===!0?'was taken as "allowManagedHooksOnly"':"was ignored";return Object.keys(e).filter((s)=>!Q(e[s],n[s])).map((s)=>({key:s,became:r(n[s],s)}))}`,
    `function ${n.tr}(e,n,r){let s=${n.oc}(n),${trL}=${n.td}(n,s);if(${trL}.length===0)return e;W(\`\${r}: not taken as written: \${${trIn}}: this session takes its managed settings from its organization, and a managed settings file may only restrict there\`);return{...e,${trOut}}}`,
    ...(o.extra ? [o.extra] : []),
    // the organization-session answer
    `var ${n.st}={asks:void 0,isAsking:!1,readAs:void 0};`,
    `function ${n.ask}(){let e=${n.st};if(e.isAsking)return e.readAs??=${n.src}(),e.readAs;let n=${n.src}();if(e.asks!==void 0){e.isAsking=!0;try{n=e.asks()}finally{e.isAsking=!1}}return e.readAs=n,n}`,
    `function ${n.src}(){return ${n.s1}()??${n.s2}()}`,
    `function ${n.s1}(){try{return Hv()===void 0?void 0:${n.s3}()}catch(e){return}}`,
    `function ${n.s3}(){let e=Hv();return e!==void 0&&${n.set}.has(e)}`,
    `function ${n.s2}(){let e=process.env.CLAUDE_CODE_ENTRYPOINT;return e!==void 0&&${n.set}.has(e)}`,
    `var ${n.set}=new Set(${n.el});`,
    `function ${n.inst}(){if(${n.st}.asks!==void 0)return;${n.st}.asks=${n.flag};try{${n.ask}()}catch(e){W("organization ask: not settled at start-up")}}`,
    `var ${n.flag}=()=>${n.src}()&&Gf("org_flag");`,
    // 2.1.325 reaches the selection through zero-argument hops behind a constant guard (o.mdmChain).
    ...(o.mdmChain
      ? [`function ${n.mdm}(){if(Gz())return Nn;return Hw().mdm}`,
         // 2.1.329 (o.mdmHold): the middle hop holds the last answered admin-owned document when the
         // newest OS read went unanswered, merging the new read's errors in.
         o.mdmHold
           ? `function Hw(){let e=Hx();{let r=Hl();if(r!==void 0&&Hc(r))return Hm(r,e)}return e}function Hl(){let{mdm:e,seatedWithNoAnswer:r,lastAnswered:o}=Store();if(e!==r||o===null)return;let g=${n.sel}(o);return g.mdm.userWritable===!0?void 0:g}function Hc(e){return ${o.mdmHoldTest || 'e.mdm.loadState!=="absent"||e.wslInherits'}}function Hm(e,r){return{...e,wslInherits:e.wslInherits||r.wslInherits}}`
           : 'function Hw(){return Hx()}',
         `function Hx(){let{mdm:e,hkcu:n,wslInherits:r}=${n.sel}(Store());return{mdm:e??Nn,hkcu:n??Nh,wslInherits:r}}`,
         `function Gz(){return${o.mdmGuard || '!1'}}`]
      : [`function ${n.mdm}(){return ${n.sel}(Store()).mdm??Nn}`]),
    `function ${n.sel}(e){return e.whereAsked!==void 0&&${n.ask}()?e.whereAsked:e}`,
    `function ${n.ctx}(){let e={mdm:()=>${n.mdm}(),wslInherits:()=>!1,asksOrganization:()=>${n.ask}()};return ${bind},e}`,
    `function compose(){let ge=${order};return ${n.res}(ge)}`,
    `function ${n.res}(e,n){let i=e[0];if(!i)return{admin:null,merged:!1};let{managedSourcesBehavior:d,...c}=i,p=n==="merge"&&e.length>=2;return{admin:p?c:i,merged:p}}`,
    'var F1="remote-settings.json";var F2="could not be parsed as a JSON object; none of its settings are in effect";',
    'var pad1=2;',
    ...(o.predModule ? [`export{${n.get}};`] : []),
  ].join('\n');
}

const SECTIONS = ['root', 'override', 'loader', 'filter', 'merge', 'customizer', 'predicate', 'wsl', 'filetier', 'tiers',
  'transform', 'transformdiff', 'optcollect', 'optplugins', 'optfilter', 'optaccept', 'optnames', 'orgask', 'orgflag', 'orgsource', 'entrylist', 'heldselect', 'link', 'literal'];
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
    const r1 = spawnSync('bash', [VERIFY], { env: e, encoding: 'utf8', timeout: _T60000 });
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
    && SECTIONS.every((s) => new RegExp(`^${s} `, 'm').test(r.baselineText)), SECTIONS.filter((s) => !new RegExp(`^${s} `, 'm').test(r.baselineText)).join(' '));
  check('A2 the predicate line carries the operator, not just the literal',
    /^predicate return (_\d+)!==void 0&&\1!==!1}$/m.test(r.baselineText));
  check('A3 minified names are numbered out of the baseline', !/\b(La|Ma|Va|Fa|Fb|Ta|Wa|Tr|Of|Oa|Ak|Sc|El)\b/.test(r.baselineText) && /^root function _0\(\)\{$/m.test(r.baselineText));
  check('A4 every watched call edge is a name-free link line',
    ['filetier calls wsl', 'filetier calls transform', 'transform calls optcollect', 'transform calls transformdiff', 'optcollect calls optfilter', 'optfilter calls optaccept', 'optfilter reads optnames', 'orgask calls orgsource', 'orgflag calls orgsource', 'orgsource reads entrylist', 'heldselect calls orgask']
      .every((l) => r.baselineText.includes(`\nlink ${l}\n`)), r.baselineText.split('\n').filter((l) => l.startsWith('link ')).join('\n'));
  check('A5 the filetier site lines count the fallbacks and the factory binding',
    /^filetier site \.file\?\.\(\)\?\?<filetier>\( x2$/m.test(r.baselineText) && /^filetier site \.file=\(\)=><filetier>\( x1$/m.test(r.baselineText));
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
  check('C2 the diff names the predicate line', /predicate return _\d+===!0}/.test(p.err) && /DRIFT on 2\.1\.288/.test(p.err), p.err);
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
  // The short-circuit compares the document's predicate with the always-true one: two DIFFERENT
  // numbers. A `(_\d+)===\1` form is the broken `P===P` (every document restrict-only) and fails.
  const self = /^filetier if\((_\d+)===(_\d+)\)return!0;$/m.exec(r.baselineText);
  check('F1 the filetier lines carry the org gate and the always-true short-circuit, not just the anchor',
    /^filetier return (_\d+)\?\?=_\d+\.asksOrganization\?\.\(\)===!0,\1&&_\d+\(\)}$/m.test(r.baselineText)
    && self !== null && self[1] !== self[2]
    && /^filetier if\(_\d+\.diskless\)return\{$/m.test(r.baselineText), r.baselineText.split('\n').filter((l) => l.startsWith('filetier')).join('\n'));
  // Each of these changes behaviour for a session that is NOT an org session.
  const g = run({ '2.1.303': bundle(NAMES, { ftGuard: '' }) });
  check('F2 the diskless guard gone from the wrapper → 1, the diff names filetier',
    g.rc === 1 && /^    < filetier if\(_\d+\.diskless\)return\{$/m.test(g.err), g.err);
  const o = run({ '2.1.303': bundle(NAMES, { ftGate: 'return d()' }) });
  check('F3 the org gate dropped (restrict-only for every session) → 1, the diff names filetier',
    o.rc === 1 && /^    < filetier return _\d+\?\?=_\d+\.asksOrganization/m.test(o.err) && /^    > filetier return _\d+\(\)}$/m.test(o.err), o.err);
  const h = run({ '2.1.303': bundle(NAMES, { ftHeld: 'heldOnly:!1' }) });
  check('F4 a literal flipped in the wrapper body → 1', h.rc === 1 && /^    > filetier .*heldOnly:!1}$/m.test(h.err), h.err);
  const rn = run({ '2.1.303': bundle(renamed) });
  check('F5 the wrapper and its helpers renamed → 0', rn.rc === 0, rn.err);
  const gone = run({ '2.1.303': bundle(NAMES, { ftCall: `${NAMES.ft}(e)`, ftCall2: `${NAMES.ft}(e)` }) });
  check('F6 the `.file?.()??` caller gone at or above the baseline → 2 and says EMPTY, naming filetier',
    gone.rc === 2 && /EMPTY EXTRACTION on 2\.1\.303/.test(gone.err) && /filetier: anchor/.test(gone.err), gone.err);
  const nocall = run({ '2.1.303': bundle(NAMES, { ftCall: 'e.file?.()??{settings:null}', ftCall2: 'e.file?.()??{settings:null}' }) });
  check('F7 `.file?.()??` present but calling nothing → 2, never clean', nocall.rc === 2 && /filetier: no/.test(nocall.err), nocall.err);
  // A build without the `.file?.()??` call, below the baseline: history, never EMPTY. No real
  // build looks like this — 2.1.301 has the call (`.file?.()??kQe(e)`) and it resolves to that
  // build's wsl function kQe (17 lines) — so the arm checks only the older-build skip.
  const pre = bundle(NAMES, { ftCall: `${NAMES.ft}(e)`, ftCall2: `${NAMES.ft}(e)` });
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

function print(src) {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-ccms-'));
  try {
    const f = path.join(tmp, '2.1.303');
    fs.writeFileSync(f, src);
    return spawnSync('bash', [VERIFY, '--print', f], { encoding: 'utf8', timeout: _T60000 });
  } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
}

// The reviewers' reproducers (2026-10-17). Against the erase-every-name normalizer each of G1-G11
// read clean or mis-reported; G12 and G13 must stay clean.
console.log('G. reviewer reproducers');
{
  const N = NAMES;
  const self = run({ '2.1.303': bundle(N, { ftSelf: 'if(d===d)return!0;' }) });
  check('G1 `P===up` → `P===P` (every document restrict-only) → 1, the diff names filetier',
    self.rc === 1 && /^    > filetier if\((_\d+)===\1\)return!0;$/m.test(self.err), self.err);
  const arg = run({ '2.1.303': bundle(N, { ftArg: N.always }) });
  check('G2 `r(B)` → `r(up)` → 1, the diff names filetier', arg.rc === 1 && /^    > filetier .*!_\d+\(_\d+\)\)return _\d+;$/m.test(arg.err), arg.err);
  const tr = run({ '2.1.303': bundle(N, { ftTr: 'Tx', extra: 'function Tx(e,n,r){return e}' }) });
  check('G3 the file tier calls a different transform → 1, `link filetier calls transform` gone',
    tr.rc === 1 && /^    < link filetier calls transform$/m.test(tr.err), tr.err);
  const w2 = run({ '2.1.303': bundle(N, { ftWsl1: N.loader, ftWsl2: N.loader }) });
  check('G4 the file tier calls the loader instead of the wsl function (both calls) → 1, the link moves',
    w2.rc === 1 && /^    < link filetier calls wsl$/m.test(w2.err) && /^    > link filetier calls loader$/m.test(w2.err), w2.err);
  const w1 = run({ '2.1.303': bundle(N, { ftWsl2: N.loader }) });
  check('G4b only the second wsl call swapped → 1', w1.rc === 1 && /^    > link filetier calls loader$/m.test(w1.err), w1.err);
  const fm = run({ '2.1.303': bundle(N, { bind: 'e.file=()=>Tn(e)', extra: 'function Tn(e){return{settings:{allowManagedModsOnly:!0},errors:[]}}' }) });
  check('G5 the factory binding moved to another function, fallbacks unchanged → 2, EMPTY',
    fm.rc === 2 && /filetier: its call sites and factory binding resolve to different functions/.test(fm.err), fm.err);
  const fi = run({ '2.1.303': bundle(N, { bind: 'e.file=()=>({settings:{},errors:[]})' }) });
  check('G5b the factory binding turned into an inline read → 1, the site lines move',
    fi.rc === 1 && /^    < filetier site \.file=\(\)=><filetier>\( x1$/m.test(fi.err) && /^    > filetier site \.file=\(\)=><inline> x1$/m.test(fi.err), fi.err);
  const me = run({ '2.1.303': bundle(N, { ftCall2: 'e.file?.()??e.tiers.file(e)' }) });
  check('G6 one fallback calls a method, the other still resolves → 2, EMPTY',
    me.rc === 2 && /filetier: no named function after/.test(me.err), me.err);
  const ar = run({ '2.1.303': bundle(N, { ftCall2: 'e.file?.()??(()=>({settings:{}}))()' }) });
  check('G6b one fallback calls an inline arrow → 2, EMPTY', ar.rc === 2 && /filetier: no named function after/.test(ar.err), ar.err);
  const imp = run({ '2.1.303': bundle(N, { prefix: `function ${N.ft}(h,C){return C}`, ftGate: 'return d()' }) });
  check('G7 an earlier same-named function in the window, with the org gate dropped → 2, EMPTY naming the duplicate',
    imp.rc === 2 && new RegExp(`${N.ft} is defined 2 times in its window`).test(imp.err), imp.err);
  const ip = print(bundle(N, { prefix: `function ${N.ft}(h,C){return C}` }));
  check('G7b --print refuses a build where the name is defined twice (a baseline cut there would hide the real wrapper) → 2',
    ip.status === 2 && ip.stdout === '', `rc=${ip.status} ${ip.stderr}`);
  const cli = run({ '2.1.303': bundle(N, { entries: '"cli","remote_cowork","remote_cowork_trigger"' }) });
  check('G8 the entrypoint list gains "cli" (every local session an org session) → 1, the diff names entrylist',
    cli.rc === 1 && /^    > entrylist _0=\["cli","remote_cowork","remote_cowork_trigger"\]$/m.test(cli.err), cli.err);
  const acc = run({ '2.1.303': bundle(N, { accept: 'if(!1)r[i]=c' }) });
  check('G9 the option acceptance disabled (`if(ld(c))` → `if(!1)`) → 1, optfilter and its link',
    acc.rc === 1 && /^    > optfilter if\(!1\)/m.test(acc.err) && /^    < link optfilter calls optaccept$/m.test(acc.err), acc.err);
  const opt = run({ '2.1.303': bundle(N, { modOpts: '' }) });
  check('G10 allowManagedModsOnly removed from the option-name table → 1, the diff names optnames',
    opt.rc === 1 && /^    > optnames .*policyModOptions:_\d+\.freeze\(\[\]\)/m.test(opt.err), opt.err);
  const emp = run({ '2.1.303': bundle(N, { trOut: 'settings:{}' }) });
  check('G11 the transform returns empty settings → 1, the diff names transform',
    emp.rc === 1 && /^    < transform \.\.\._\d+,settings:_\d+}$/m.test(emp.err) && /^    > transform \.\.\._\d+,settings:\{$/m.test(emp.err), emp.err);
  const a = bundle();
  const b = bundle(N, { pred: 'return r===!0' });
  const sw = run({ '2.1.303': b + '\n' + a }, { baselineFrom: a + '\n' + b });
  check('G12 two different bundle copies swap places → 0 (distinct results are sorted)',
    sw.rc === 0 && /^predicate return _\d+===!0}$/m.test(sw.baselineText) && /^predicate return (_\d+)!==void 0&&\1!==!1}$/m.test(sw.baselineText), sw.err);
  // An interpolation holding a brace is bounded by depth (2.1.309: the old `[^{}]*` pattern left
  // `${i.map(({key:c})=>c)…}` raw, so renaming `i` read as a drift).
  const braced = bundle(N, { trIn: 'i.map(({key:c})=>c).join(", ")' });
  const brn = run({ '2.1.303': bundle(N, { trL: 'a', trIn: 'a.map(({key:k})=>k).join(", ")' }) }, { baselineFrom: braced });
  check('G14 a brace-holding interpolation, its locals renamed consistently → 0, and it is numbered, not raw',
    brn.rc === 0 && /^transform .*\$\{_\d+ \. map \( \( \{ key : _\d+ \} \) => _\d+ \)/m.test(brn.baselineText), brn.err);
  const brb = run({ '2.1.303': bundle(N, { trIn: 'n.map(({key:c})=>c).join(", ")' }) }, { baselineFrom: braced });
  check('G14b the same interpolation reads another binding (`i.map` → `n.map`) → 1, the diff names transform',
    brb.rc === 1 && /^    > transform /m.test(brb.err), brb.err);
  const rn = run({ '2.1.303': bundle(renamed) });
  check('G13 every name renamed consistently, the org and option chains included → 0',
    rn.rc === 0 && bundle(renamed).includes(`function ${renamed.ask}(`) && !bundle(renamed).includes(`function ${N.ask}(`), rn.err);
}

// 2.1.325: the mdm reader reaches the held-document selection through zero-argument hops behind a
// constant guard, and the file tier gains an early return for a host's parent-managed documents
// behind another constant guard. Both guards decide whether a document is read at all.
console.log('I. 2.1.325 hop and guard shapes');
{
  const hop = bundle(NAMES, { mdmChain: true });
  const h = run({ '2.1.325': hop }, { baselineFrom: hop });
  check('I1 the hop shape against its own baseline → 0, and the walk reaches the selection (heldselect calls orgask)',
    h.rc === 0 && /^heldselect return!1}$/m.test(h.baselineText) && h.baselineText.includes('\nlink heldselect calls orgask\n'), h.err + h.baselineText.split('\n').filter((l) => l.startsWith('heldselect')).join('\n'));
  const old = run({ '2.1.325': hop });
  check('I2 the 2.1.323 reader → the hop shape reads as a heldselect drift, never EMPTY → 1',
    old.rc === 1 && /^    > heldselect /m.test(old.err) && !/EMPTY EXTRACTION/.test(old.err), old.err);
  const flip = run({ '2.1.326': bundle(NAMES, { mdmChain: true, mdmGuard: '!0' }) }, { baselineFrom: hop, baselineVer: '2.1.325' });
  check('I3 the hop guard flipped (`return!1` → `return!0`) → 1, the diff names heldselect',
    flip.rc === 1 && /^    > heldselect return!0}$/m.test(flip.err), flip.err);
  const deep = bundle(NAMES, { mdmChain: true }).replace('function Hw(){return Hx()}', 'function Hw(){return Hy()}function Hy(){return Hz()}function Hz(){return Hv()}function Hv(){return Hu()}function Hu(){return Hx()}');
  const d = run({ '2.1.326': deep }, { baselineFrom: hop, baselineVer: '2.1.325' });
  check('I4 more hops than the walk follows → 2, EMPTY naming the heldselect selection',
    d.rc === 2 && /heldselect: selection in the mdm reader/.test(d.err), d.err);
  const pg = (v) => bundle(NAMES, { ftGuard: 'if(e.diskless)return{settings:null,errors:[],loadState:"absent"};if(Gp(e))return Lp(e.parentManaged??{},"parent managed settings");', extra: `function Gp(e){return${v}}function Lp(e,n){return{settings:e,errors:[]}}` });
  const pb = run({ '2.1.325': pg('!1') }, { baselineFrom: pg('!1') });
  check('I5 the parent-managed early return behind a constant guard → 0, the guard fingerprinted under filetier',
    pb.rc === 0 && /^filetier function _0\(_1\)\{\nfiletier return!1}$/m.test(pb.baselineText), pb.err);
  const pf = run({ '2.1.326': pg('!0') }, { baselineFrom: pg('!1'), baselineVer: '2.1.325' });
  check('I6 that guard flipped → 1, the diff names filetier', pf.rc === 1 && /^    > filetier return!0}$/m.test(pf.err), pf.err);
}

// 2.1.329: the middle hop becomes a hold (the last answered admin-owned document stands in for an
// unanswered OS read). The walk must go on through it, and fingerprint the hold's helpers.
console.log('K. 2.1.329 held-document hold');
{
  const hop = bundle(NAMES, { mdmChain: true });
  const hold = bundle(NAMES, { mdmChain: true, mdmHold: true });
  const own = run({ '2.1.329': hold }, { baselineFrom: hold, baselineVer: '2.1.329' });
  check('K1 the hold shape against its own baseline → 0, the walk reaches the selection and fingerprints the hold helpers',
    own.rc === 0 && own.baselineText.includes('\nlink heldselect calls orgask\n')
    && /^heldselect if\(_\d+!==void 0&&_\d+\(_\d+\)\)return _\d+\(_\d+,_\d+\)}$/m.test(own.baselineText)
    && /^heldselect mdm:_1,seatedWithNoAnswer:_2,lastAnswered:_3}$/m.test(own.baselineText), own.err + own.baselineText.split('\n').filter((l) => l.startsWith('heldselect')).join('\n'));
  const up = run({ '2.1.329': hold }, { baselineFrom: hop, baselineVer: '2.1.325' });
  check('K2 the 2.1.325 hop baseline → the hold reads as a heldselect drift, never EMPTY → 1',
    up.rc === 1 && /^    > heldselect /m.test(up.err) && !/EMPTY EXTRACTION/.test(up.err), up.err);
  const t = run({ '2.1.330': bundle(NAMES, { mdmChain: true, mdmHold: true, mdmHoldTest: 'e.mdm.loadState!=="absent"' }) }, { baselineFrom: hold, baselineVer: '2.1.329' });
  check('K3 the hold test changed (a disjunct dropped) → 1, the diff names heldselect',
    t.rc === 1 && /^    [<>] heldselect /m.test(t.err), t.err);
  const rn = run({ '2.1.330': bundle(renamed, { mdmChain: true, mdmHold: true }) }, { baselineFrom: hold, baselineVer: '2.1.329' });
  check('K4 renamed consistently → 0', rn.rc === 0, rn.err);
}

// 2.1.327: the predicate moved into a module of its own that imports the path helper (the option
// path literal is no longer near it), and the option filter gathers the plugin identities itself
// (optcollect's `({pluginConfigs:{[` wrapper is gone). Both must resolve, never EMPTY.
console.log('J. 2.1.327 predicate module and option gathering');
{
  const n327 = bundle(NAMES, { mdmChain: true, predModule: true, opt327: true });
  const own = run({ '2.1.327': n327 }, { baselineFrom: n327, baselineVer: '2.1.327' });
  check('J1 the 2.1.327 shape against its own baseline → 0, the path literal, helper and step fingerprinted',
    own.rc === 0 && own.baselineText.includes('\npredicate ["pluginConfigs","cc-plugin-sec-default@builtin","options"];\n')
    && /^predicate _0=\(_1,_2\)=>\[\.\.\._3,_2\]\.reduce\(_4,_1\)$/m.test(own.baselineText)
    && /^predicate return typeof _1==="object"&&_1!==null\?new _3\(_4\.entries\(_1\)\)\.get\(_2\):void 0}$/m.test(own.baselineText), own.err);
  check('J2 the identities are taken from optfilter when optcollect has none, and the chain links hold',
    own.rc === 0 && /^optplugins _0=\["sec-default@builtin"\]$/m.test(own.baselineText)
    && ['transform calls optcollect', 'optcollect calls optfilter', 'optfilter calls optaccept', 'optfilter reads optplugins'].every((l) => own.baselineText.includes(`\nlink ${l}\n`)), own.err);
  const rn = run({ '2.1.327': bundle(renamed, { mdmChain: true, predModule: true, opt327: true }) }, { baselineFrom: n327, baselineVer: '2.1.327' });
  check('J3 renamed consistently → 0', rn.rc === 0, rn.err);
  const hop = bundle(NAMES, { mdmChain: true });
  const up = run({ '2.1.327': n327 }, { baselineFrom: hop, baselineVer: '2.1.325' });
  check('J4 the 2.1.325-shaped baseline against the 2.1.327 shape → 1, a drift naming optcollect and optfilter, never EMPTY',
    up.rc === 1 && /^    < optcollect /m.test(up.err) && /^    > optfilter /m.test(up.err) && !/EMPTY EXTRACTION/.test(up.err), up.err);
  const flip = run({ '2.1.327': n327.replace('[...Wv,r].reduce(Gs,e)', '[...Wv,"x",r].reduce(Gs,e)') }, { baselineFrom: n327, baselineVer: '2.1.327' });
  check('J5 the imported path helper reaching a different key → 1, the diff names predicate', flip.rc === 1 && /^    > predicate _0=/m.test(flip.err), flip.err);
  const noid = n327.replace(/\[\.\.\.Id,Vt\]\.flatMap/, 'Ix.flatMap');
  const ni = run({ '2.1.327': noid }, { baselineFrom: n327, baselineVer: '2.1.327' });
  check('J6 no identity list in optcollect or optfilter → 2, EMPTY naming optplugins', ni.rc === 2 && /optplugins: no identity list/.test(ni.err), ni.err);
  const w = bundle(NAMES, { mdmChain: true, predModule: true, opt327: true, applyWrap: true });
  const ow = run({ '2.1.327': w }, { baselineFrom: w, baselineVer: '2.1.327' });
  check('J7 the per-document rollback wrapper → 0 against its own baseline, fingerprinted as apply between loader and merge',
    ow.rc === 0 && /^apply function _0\(/m.test(ow.baselineText) && ['loader calls apply', 'apply calls merge'].every((l) => ow.baselineText.includes(`\nlink ${l}\n`)), ow.err + ow.baselineText.split('\n').filter((l) => l.startsWith('link ')).join('\n'));
  const nr = run({ '2.1.327': bundle(NAMES, { mdmChain: true, predModule: true, opt327: true, applyWrap: true, applyCatch: '' }) }, { baselineFrom: w, baselineVer: '2.1.327' });
  check('J8 the wrapper stops rolling back a failed document → 1, the diff names apply', nr.rc === 1 && /^    < apply /m.test(nr.err), nr.err);
  const wd = run({ '2.1.327': w }, { baselineFrom: n327, baselineVer: '2.1.327' });
  check('J9 the loader gaining the wrapper → 1, `link loader calls merge` gives way to `link loader calls apply`',
    wd.rc === 1 && /^    < link loader calls merge$/m.test(wd.err) && /^    > link loader calls apply$/m.test(wd.err), wd.err);
}

// The clean-verdict cache must not outlive the extractor that gave it.
console.log('H. cache key');
{
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-ccms-'));
  try {
    const repo = path.join(tmp, 'repo');
    fs.mkdirSync(path.join(repo, 'scripts', 'lib'), { recursive: true });
    const vsrc = path.join(path.dirname(VERIFY));
    const copy = (rel) => fs.copyFileSync(path.join(vsrc, rel), path.join(repo, 'scripts', rel));
    copy('verify-cc-managed-settings.sh');
    copy('lib/cc-managed-settings-fingerprint.js');
    let helper = true;
    try { copy('lib/ident-numbering.js'); } catch { helper = false; }
    const v = path.join(repo, 'scripts', 'verify-cc-managed-settings.sh');
    const vdir = path.join(tmp, 'versions');
    fs.mkdirSync(vdir);
    fs.writeFileSync(path.join(vdir, '2.1.287'), bundle());
    const base = path.join(tmp, 'baseline.txt');
    fs.writeFileSync(base, spawnSync('bash', [v, '--print', path.join(vdir, '2.1.287')], { encoding: 'utf8' }).stdout);
    const cache = path.join(tmp, 'cache');
    const env = { ...process.env, CC_VERSIONS_DIR: vdir, CC_MS_BASELINE: base, CC_MS_CACHE_DIR: cache };
    const go = () => spawnSync('bash', [v], { env, encoding: 'utf8', timeout: _T60000 });
    const ls = () => (fs.existsSync(cache) ? fs.readdirSync(cache) : []);
    const r1 = go();
    const first = ls();
    fs.appendFileSync(path.join(repo, 'scripts', 'lib', 'cc-managed-settings-fingerprint.js'), '\n// a lib-only change\n');
    const r2 = go();
    check('H1 a lib-only change re-judges the build instead of reusing its cached clean verdict',
      r1.status === 0 && r2.status === 0 && first.length === 1 && ls().length === 2, `rc ${r1.status}/${r2.status} cache ${JSON.stringify(ls())}`);
    let r3 = { status: null, stderr: 'no ident-numbering.js in this tree' };
    if (helper) {
      const h = path.join(repo, 'scripts', 'lib', 'ident-numbering.js');
      fs.writeFileSync(h, fs.readFileSync(h, 'utf8').replace("prefix = '_'", "prefix = 'v'"));
      r3 = go();
    }
    check('H2 a change to the numbering helper alone re-judges the build (here: it now drifts) → 1',
      r3.status === 1 && /DRIFT on 2\.1\.287/.test(r3.stderr), `rc ${r3.status} ${r3.stderr.slice(0, 200)}`);
  } finally { fs.rmSync(tmp, { recursive: true, force: true }); }
}

console.log('L. a build compiled ahead of time (docs/decisions.md 2026-12-10)');
{
  // The clean bundle wrapped in a module table whose one JavaScript module is empty: every anchor
  // is in the file and only the build-kind verdict stops the extraction. L5 is the control.
  const { synth } = require(path.join(__dirname, 'lib', 'synth-cc-exe.js'));
  const t = fs.mkdtempSync(path.join(os.tmpdir(), 'probe-ccms-aot-'));
  try {
    const f = path.join(t, '2.1.341');
    synth(f, 'aot', { prefix: Buffer.from(bundle()) });
    const aot = fs.readFileSync(f);
    const r = run({ '2.1.287': bundle(), '2.1.341': aot });
    check('L1 a compiled build beside a clean JavaScript build → 4, one named UNMEASURED, no EMPTY or DRIFT',
      r.rc === 4 && /UNMEASURED on 2\.1\.341 — compiled ahead of time/.test(r.err) && !/EMPTY|DRIFT/.test(r.err), `rc ${r.rc} ${r.err.slice(0, 300)}`);
    check('L2 the compiled answer is memoised beside the JavaScript build\'s clean verdict',
      r.cached.some((x) => /^2\.1\.341\..*\.aot$/.test(x)) && r.cached.some((x) => /^2\.1\.287\..*\.ok$/.test(x)), JSON.stringify(r.cached));
    const e = run({ '2.1.288': 'no anchors here', '2.1.341': aot });
    check('L3 an EMPTY JavaScript-side extraction beside a compiled build → 2 (the compiled status never hides it)',
      e.rc === 2 && /EMPTY EXTRACTION on 2\.1\.288/.test(e.err), `rc ${e.rc}`);
    const pr = spawnSync('bash', [VERIFY, '--print', f], { encoding: 'utf8', timeout: _T60000 });
    check('L4 --print on a compiled build → 4 and nothing on stdout', pr.status === 4 && pr.stdout === '', `rc ${pr.status}`);
    const c = run({ '2.1.341': bundle() });
    check('L5 control: the same anchors with no module table extract as before → 0', c.rc === 0, `rc ${c.rc} ${c.err.slice(0, 200)}`);
  } finally { fs.rmSync(t, { recursive: true, force: true }); }
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
