#!/usr/bin/env bash
# probe-cc-matcher-routing-inert.sh
# SUITE_TIMEOUT: 600  (221 s at load ~18, peak 1,700 MiB, 2026-10-24, 69 cells incl. A3's synthetic builds; 108 s at load ~3, 2026-10-21, 53 cells incl. the A2 oracle batch; was 83 s at load ~50 with 46; headroom for a 2-vCPU CI runner; see MEMORY below)
#
# SAFE_FOR_LIVE: yes   (reads the committed fixtures and config/cc-matcher-routing.tsv; writes only under
#   its own mktemp dir — mutated fixture copies, a scratch ledger, a synthetic versions dir)
# LIVE_RUNTIME: no     (no installed CC build is read: every cell runs on fixtures captured from
#   2.1.301 / 2.1.302 / 2.1.304, which stay valid after those builds are pruned)
# HERMETIC_TIER: no   (out of the per-commit gate 2026-10-21: ~9.5 GiB across four node workers on 5 MB modules
#   wedged the shared Claude memory group. Home: .github/workflows/inert-verdict-probe.yml, on changes to its own
#   files and by hand. The verdict code changes rarely and matters when /ccup records a build, not on every commit.)
#
# 1. Invariant: tests/probes/lib/cc-matcher-routing-inert.js calls a change to CC's hook-matcher
#    routing harmless ONLY when it can prove it, and probe-cc-matcher-routing-fingerprint.sh
#    --record-if-inert appends a ledger row ONLY on that verdict. The positive control (the
#    2.1.301 -> 2.1.302 change, accepted by hand on 2026-10-17) must read harmless with every
#    catalogued rewrite proved; every negative cell must read NOT harmless (exit 1, its hunk
#    named) or cannot-decide (exit 2), never harmless. Fail-closed is the property under test: a
#    wrong "not harmless" costs one hooks session, a wrong "harmless" lets BASH_MATCHER_FILTER
#    diverge from CC's routing silently. The verdict analyses only the statements it reads (partial
#    analysis); A2 runs every pair again through the whole-module analysis and requires identical output,
#    and the identity cell requires each module state and statement to be analysed once per verdict.
# 2. Backs: docs/decisions.md 2026-10-20 row "Matcher-routing inert verdict" (operator rulings F1-F5
#    plus the boundary correction, evidence reports/2026-10-20-presteer-matcher-inert-verdict-evidence/),
#    the 2026-10-24 section amending F5 for a linked bytecode payload (cells LINKED*, section A3),
#    the 2026-10-31 row adding the dispatch caller D, fingerprint v6 (cells DGATE, DNOCALL, DPIN; section B
#    checks each fixture under v5 and the current version; section C records under the current version),
#    and docs/prompts/done/2026-10-20-matcher-fingerprint-auto-record-inert-changes-prompt.md's
#    "Done when" and dependency-coverage cells.
# 3. Run: bash tests/probes/probe-cc-matcher-routing-inert.sh
#    Re-capture a fixture (only for a new build, never to make a cell pass):
#      node tests/probes/lib/cc-matcher-routing-inert.js --capture <binary> <ver> tests/probes/fixtures/cc-matcher-routing/inert/<ver>
#
# Every negative cell is ONE edit of a positive input, so each also proves the edit was applied
# (the mutator refuses a find string that does not occur exactly once).
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="$REPO/tests/probes/lib/cc-matcher-routing-inert.js"
FPLIB="$REPO/tests/probes/lib/cc-matcher-routing-fingerprint.py"
FPPROBE="$REPO/tests/probes/probe-cc-matcher-routing-fingerprint.sh"
ACORN="$REPO/tests/probes/lib/vendor/acorn"
FX="$REPO/tests/probes/fixtures/cc-matcher-routing/inert"
RAW281="$REPO/tests/probes/fixtures/cc-matcher-routing/2.1.281.raw.js"
LEDGER="$REPO/config/cc-matcher-routing.tsv"

# MEMORY (2026-10-21: four concurrent batch workers reached ~9.5 GiB and wedged the shared Claude memory
# group). Every node process this probe starts gets a V8 heap cap, so a runaway aborts instead of starving
# the machine; at most MAXJOBS mutant builders run at once; the verdicts run in WORKERS processes (one by
# default) and section C runs its record cells one at a time. The cap bounds the heap, not Buffers.
# Caps per workload (docs/decisions.md 2026-10-21 inert-verdict memory row), each about twice its lowest
# passing cap, measured alone 2026-10-21: parser parity 384 -> 768, verdict worker 128 -> 384, whole-module
# oracle 768 -> 1536, record runs 128 -> 384 (MiB; the two small ones 3x, since mutant builders and bundling
# share the verdict default). Whole run under a 6 GiB hard cgroup cap: peak 1,744 MiB (memory.peak), 53/0,
# 108 s; the oracle batch sets that peak. Before the partial analysis: 2,129 MiB at a 2 GiB cap, 46/0.
# One V8 heap cap per workload (operator ruling F4, 2026-10-21): the parser-parity cell (whole stock-acorn trees of
# 5 MB modules), the verdict worker and mutant builders (partial analysis), the whole-module oracle batch, and the
# section C record runs. INERT_HEAP_MB, when set, overrides every one of them.
HEAP_PARITY="${INERT_HEAP_MB:-${INERT_PARITY_HEAP_MB:-768}}"
HEAP_VERDICT="${INERT_HEAP_MB:-${INERT_VERDICT_HEAP_MB:-384}}"
HEAP_ORACLE="${INERT_HEAP_MB:-${INERT_ORACLE_HEAP_MB:-1536}}"
HEAP_RECORD="${INERT_HEAP_MB:-${INERT_RECORD_HEAP_MB:-384}}"
NODE_OPTIONS_BASE="${NODE_OPTIONS:-}"
export NODE_OPTIONS="${NODE_OPTIONS_BASE:+$NODE_OPTIONS_BASE }--max-old-space-size=$HEAP_VERDICT"  # the default: any node not named below
capped() { local mb=$1; shift; NODE_OPTIONS="${NODE_OPTIONS_BASE:+$NODE_OPTIONS_BASE }--max-old-space-size=$mb" "$@"; }
WORKERS="${INERT_WORKERS:-1}"
MAXJOBS=4
throttle() { while [ "$(jobs -rp | wc -l)" -ge "$MAXJOBS" ]; do wait -n; done; }

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
# Hermetic: the lib's pristine oracle (a linked bytecode payload) never reads this host's ~/.tweakcc or clodex
# patch state. Section A3 points these at its own synthetic builds.
export INERT_PRISTINE_DIR="$TMP/no-pristine-dir" INERT_PATCH_STATE="$TMP/no-patch-state.json"

# The fixtures are CC's own modules, so the public mirror drops them from its history and writes this
# sentinel in their place (scripts/sync-public-mirror.sh § 2b). There, and only there, the probe has
# nothing to run on. A missing fixture directory WITHOUT the sentinel still fails below.
if [ ! -e "$FX" ] && [ -f "$FX.EXCLUDED" ]; then
  echo "SKIP fixtures not published on this copy ($FX.EXCLUDED); nothing observed"
  exit 0
fi

echo "--- 0. harness ---"
command -v node >/dev/null 2>&1 && ok "node available" || bad "PROBE ERROR node missing — nothing below can run"
[ -r "$LIB" ] && ok "inert lib present" || bad "PROBE ERROR lib missing: $LIB"
# The vendored parser is pinned: a drifted copy is a different verdict engine.
[ "$(sha256sum "$ACORN/acorn.js" 2>/dev/null | cut -c1-64)" = fc3ed7b81e58464715d0291402892f22c3d86ea75302645a330390f85d8015c9 ] \
  && ok "vendored acorn.js is the pinned 8.18.0 bytes (see $ACORN/VENDOR.md)" || bad "vendored acorn.js does not match its pin"
for v in 2.1.301 2.1.302 2.1.304; do
  [ -r "$FX/$v/modules.json" ] && ok "fixture $v present" || bad "PROBE ERROR fixture missing: $FX/$v"
done
# The lib parses with an acorn extension that swaps acorn's quadratic Array.indexOf name bookkeeping for
# Sets. It must change speed only: identical ASTs to stock acorn on the fixtures' modules (every module
# under 1 MB, plus 2.1.302's 5 MB cluster module) and the same redeclaration / export errors.
eqout=$(capped "$HEAP_PARITY" node -e '
const { FastParser, acorn } = require(process.argv[1]); const zlib = require("zlib"), fs = require("fs"), path = require("path");
const opt = { ecmaVersion: "latest", sourceType: "module" }; const crypto = require("crypto");
// One tree at a time: each AST is serialized, hashed and dropped before the other is built.
const H = (x) => crypto.createHash("sha256").update(JSON.stringify(x, (k, v) => typeof v === "bigint" ? "n" + v : v)).digest("hex");
let n = 0, diff = 0;
for (const v of ["2.1.301", "2.1.302", "2.1.304"]) { const d = path.join(process.argv[2], v); const j = JSON.parse(fs.readFileSync(path.join(d, "modules.json"), "utf8"));
  for (const [name, m] of Object.entries(j.modules)) { const t = zlib.gunzipSync(fs.readFileSync(path.join(d, m.file))).toString();
    if (t.length > 1e6 && !(v === "2.1.302" && name.endsWith("chunk-8242685m.js"))) continue;
    n++; if (H(acorn.parse(t, opt)) !== H(FastParser.parse(t, opt))) { diff++; console.log("DIFF " + v + " " + name); } } }
const cases = ["let a;let a;", "var a;let a;", "function f(){} let f;", "export{zz};", "try{}catch(e){var e}", "{function g(){}function g(){}}", "function h(){var x;{let x}}"];
const r = (P, s) => { try { P.parse(s, opt); return "ok"; } catch (e) { return e.message; } };
for (const c of cases) if (r(acorn.Parser, c) !== r(FastParser, c)) { diff++; console.log("ERRDIFF " + c); }
console.log("compared " + n + " modules and " + cases.length + " error cases; differ " + diff);
' "$LIB" "$FX" 2>&1)
grep -qE '^compared [1-9][0-9]* modules and 7 error cases; differ 0$' <<<"$eqout" \
  && ok "the lib's parser extension equals stock acorn ($(tail -1 <<<"$eqout"))" || { bad "parser extension diverges from stock acorn:"; sed 's/^/     | /' <<<"$eqout" | head -8; }

# mutate.js <src-fixture> <out-fixture> <spec.json>: a fixture copy with ONE planned change.
#   edits:  [{mod:<name suffix>, find, replace}]  find must occur exactly once; both tables' source
#           hashes are re-recorded, as a vendor build would carry them
#   append: [{mod, text}]                         appended to that module (same hash handling)
#   add:    [{name, text}]                        a new module (both tables agree, non-zero hash)
#   importer: [{of, module, links}]               a captured importer entry for module <of> (with `add`)
#   linked: {pristine, file}                      the clodex >= 2.21.4 layout of a linked bytecode payload: both
#           tables flag bit 13, every first-table bytecode emptied; with pristine, a pristine record whose
#           metadata is the first table's as captured (`file` overrides its bound name)
#   meta:   [{mod, table, key, value}]            one metadata field of one table
#   pmeta:  [{mod, key, value}]                   one metadata field of the pristine record
#   tamper: {mod, find, replace}                  text changed WITHOUT re-recording its hash
cat >"$TMP/mutate.js" <<'JS'
const fs = require('fs'), path = require('path'), zlib = require('zlib'), crypto = require('crypto');
const [src, out, specFile] = process.argv.slice(2);
const spec = JSON.parse(fs.readFileSync(specFile, 'utf8'));
fs.cpSync(src, out, { recursive: true });
const jf = path.join(out, 'modules.json');
const j = JSON.parse(fs.readFileSync(jf, 'utf8'));
const sha = (b) => crypto.createHash('sha256').update(b).digest('hex');
const find = (suf) => { const k = Object.keys(j.modules).filter((n) => n.endsWith(suf)); if (k.length !== 1) { console.error(`mutate: ${k.length} modules end with ${suf}`); process.exit(3); } return k[0]; };
const read = (n) => zlib.gunzipSync(fs.readFileSync(path.join(out, j.modules[n].file))).toString('utf8');
const write = (n, t, rehash) => { fs.writeFileSync(path.join(out, j.modules[n].file), zlib.gzipSync(Buffer.from(t, 'utf8'))); if (rehash) for (const m of j.modules[n].meta) m.src = sha(Buffer.from(t, 'utf8')); };
const once = (t, f, r, what) => { const c = t.split(f).length - 1; if (c !== 1) { console.error(`mutate: ${what}: find occurs ${c} times`); process.exit(3); } return t.replace(f, () => r); };
for (const e of spec.edits || []) { const n = find(e.mod); write(n, once(read(n), e.find, e.replace, e.mod), true); }
for (const e of spec.append || []) { const n = find(e.mod); write(n, read(n) + e.text, true); }
for (const e of spec.add || []) {
  const file = `add${Object.keys(j.modules).length}.js.gz`;
  const meta = { src: sha(Buffer.from(e.text, 'utf8')), bc: '-', mi: '-', origin: '', flags: '00010100', sh: 1 };
  j.modules[e.name] = { file, meta: [meta, { ...meta }] };
  j.order.push(e.name);
  j.importers[e.name] = [];
  fs.writeFileSync(path.join(out, file), zlib.gzipSync(Buffer.from(e.text, 'utf8')));
}
for (const e of spec.importer || []) j.importers[find(e.of)].push({ module: e.module, links: e.links });
if (spec.linked) {
  j.tableFlags = j.tableFlags.map((f) => f | 0x2000);
  const sh = sha(Buffer.from(`pristine ${j.build}`, 'utf8'));
  const pr = { file: spec.linked.file || `claude-${j.build}-${sh.slice(0, 16)}.orig`, sha256: sh, tableFlags: [j.tableFlags[1]], modules: {} };
  for (const [n, m] of Object.entries(j.modules)) { pr.modules[n] = { ...m.meta[0] }; if (m.meta[0].bc !== '-') m.meta[0].bc = '-'; }
  if (spec.linked.pristine) j.pristine = pr;
}
for (const e of spec.meta || []) j.modules[find(e.mod)].meta[e.table][e.key] = e.value;
for (const e of spec.pmeta || []) j.pristine.modules[find(e.mod)][e.key] = e.value;
if (spec.tamper) { const n = find(spec.tamper.mod); write(n, once(read(n), spec.tamper.find, spec.tamper.replace, n), false); }
fs.writeFileSync(jf, JSON.stringify(j));
JS
PAIRS="$TMP/pairs.tsv"; : >"$PAIRS"
# mut <name> <base-version> <spec-json>: builds $TMP/m/<name>. It runs in the BACKGROUND (the mutants are
# built concurrently, at most MAXJOBS at a time via `throttle`), so it reports through a status file, never through ok/bad: a counter bumped in a
# background subshell is lost. The statuses are checked, and counted, after `wait`.
mut() {
  printf '%s' "$3" >"$TMP/spec-$1.json"
  if node "$TMP/mutate.js" "$FX/$2" "$TMP/m/$1" "$TMP/spec-$1.json" 2>"$TMP/mstat/$1.err"; then echo ok >"$TMP/mstat/$1"; else echo fail >"$TMP/mstat/$1"; fi
}
pair() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$PAIRS"; }
mkdir -p "$TMP/m" "$TMP/mstat"
MUTANTS=41

# --- the controls ----------------------------------------------------------------------------
pair NULL302 "$FX/2.1.302" "$FX/2.1.302"
pair POS "$FX/2.1.301" "$FX/2.1.302"
pair NEG "$FX/2.1.302" "$FX/2.1.304"
pair NULL304 "$FX/2.1.304" "$FX/2.1.304"
# D2: the fingerprint probe's one-token router mutant, on 2.1.302 and on the raw 2.1.281 fixture.
mut D2 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"function Gee(e,n,r,s,h,y){if(!n||n===\"*\")","replace":"function Gee(e,n,r,s,h,y){if(!n||n===\"?\")"}]}' &
throttle
pair D2 "$FX/2.1.302" "$TMP/m/D2"
sed 's/n==="\*"/n==="?"/' "$RAW281" >"$TMP/raw281-d2.js"
pair D2RAW "$RAW281" "$TMP/raw281-d2.js"
pair NULLRAW "$RAW281" "$RAW281"
# --- dependency coverage (operator ruling 2026-10-20, F3 of the 2.1.304 adoption arc) ---------
mut HELPER 2.1.304 '{"edits":[{"mod":"chunk-7fdn9j0a.js","find":"function w2o(e,n){return Object.hasOwn(e,n)?e[n]:n}","replace":"function w2o(e,n){return Object.hasOwn(e,n)?e[n]:n.toLowerCase()}"}]}' &
throttle
pair HELPER "$FX/2.1.304" "$TMP/m/HELPER"
mut TABLE 2.1.304 '{"edits":[{"mod":"chunk-rncrmfyt.js","find":"Nje={ArtifactComments:\"Artifact\",","replace":"Nje={ArtifactComments:\"Bash\","}]}' &
throttle
pair TABLE "$FX/2.1.304" "$TMP/m/TABLE"
mut REBOUND 2.1.304 '{"edits":[{"mod":"chunk-rncrmfyt.js","find":"var DG={legacyToolNames:MWr,familyParent:Nje,familyChildByVerb:qFt};","replace":"var DG={legacyToolNames:MWr,familyParent:Nje,familyChildByVerb:qFt},zzDX={legacyToolNames:MWr,familyParent:Nje,familyChildByVerb:{}};"},{"mod":"chunk-rncrmfyt.js","find":"function Pte(e,n,r,s,h,y,S=DG)","replace":"function Pte(e,n,r,s,h,y,S=zzDX)"}]}' &
throttle
pair REBOUND "$FX/2.1.304" "$TMP/m/REBOUND"
mut EXPLICIT 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfunction zzExplicit(e){return Pte(e,\"Bash\",!1,void 0,void 0,void 0,{legacyToolNames:{},familyParent:{},familyChildByVerb:{}})}\n"}]}' &
throttle
pair EXPLICIT "$FX/2.1.304" "$TMP/m/EXPLICIT"
# --- effects: a definition that never moves, written or leaked elsewhere ----------------------
mut REASSIGN 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfunction zzReassign(){Nje={}}\n"}]}' &
throttle
pair REASSIGN "$FX/2.1.304" "$TMP/m/REASSIGN"
mut MEMBER 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfunction zzMember(){qFt.Bash={run:\"Bash\"}}\n"}]}' &
throttle
pair MEMBER "$FX/2.1.304" "$TMP/m/MEMBER"
mut DELETE 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfunction zzDelete(){Mte.delete(\"PreToolUse\")}\n"}]}' &
throttle
pair DELETE "$FX/2.1.304" "$TMP/m/DELETE"
mut ESCAPE 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfunction zzEscape(e){return e(qFt)}\n"}]}' &
throttle
pair ESCAPE "$FX/2.1.304" "$TMP/m/ESCAPE"
# --- edges the comparison must see -----------------------------------------------------------
# a 4-argument call to the splitter spelled with a unicode escape (text search misses it)
mut ESCCALL 2.1.302 '{"append":[{"mod":"chunk-8242685m.js","text":"\nfunction zzEsc(){return V\\u0043n(\"a\",!0,void 0,!0)}\n"}]}' &
throttle
pair ESCCALL "$FX/2.1.301" "$TMP/m/ESCCALL"
# an import rebound to another module's same-named function
mut REBIND 2.1.302 '{"add":[{"name":"/$bunfs/root/chunk-zzrebind.js","text":"function Ene(e,n){return[e]}\nexport{Ene};\n"}],"edits":[{"mod":"chunk-8242685m.js","find":"import{hd,vne,Dze,Ene,P2,I2,tfn,zn,Sn,Eu}from\"/$bunfs/root/chunk-pzp6pr7k.js\"","replace":"import{hd,vne,Dze,P2,I2,tfn,zn,Sn,Eu}from\"/$bunfs/root/chunk-pzp6pr7k.js\";import{Ene}from\"/$bunfs/root/chunk-zzrebind.js\""}]}' &
throttle
pair REBIND "$FX/2.1.302" "$TMP/m/REBIND"
# the caller's accessor call swapped for another one-argument function (normalizes identically)
mut SWAP 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"let s=bnt(e);","replace":"let s=hd(e);"}]}' &
throttle
pair SWAP "$FX/2.1.302" "$TMP/m/SWAP"
# the 2.1.316 caller shape: a predicate factory `return(y)=>R(y,N(e.hook_event_name,n),…)` as the whole
# body, the tool-name accessor moved to its callers. It resolves (no accessor boundary), and against the
# 2.1.302 caller it is a change; a third shape (neither the accessor statement nor the factory) is UNRESOLVED.
mut FACTORY 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"function JSe(e,n,r){let s=bnt(e);if(s===void 0||!n)return!0;return((y)=>","replace":"function JSe(e,n,r){return(y)=>"},{"mod":"chunk-8242685m.js","find":"void 0))(s)||!1}","replace":"void 0)}"}]}' &
throttle
pair FACTORYSELF "$TMP/m/FACTORY" "$TMP/m/FACTORY"
pair FACTORYNEG "$FX/2.1.302" "$TMP/m/FACTORY"
mut OTHERSHAPE 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"function JSe(e,n,r){let s=bnt(e);if(s===void 0||!n)return!0;return((y)=>","replace":"function JSe(e,n,r){if(!n)return;return(y)=>"},{"mod":"chunk-8242685m.js","find":"void 0))(s)||!1}","replace":"void 0)}"}]}' &
throttle
pair OTHERSHAPE "$TMP/m/OTHERSHAPE" "$TMP/m/OTHERSHAPE"
# the dispatch caller D (fingerprint v6, docs/decisions.md 2026-10-31): the gate getMatchingHooks runs every hook's
# matcher through. DGATE: its `tool===void 0||` arm dropped (a call with no tool name stops matching every hook) -> a
# hunk in D. DNOCALL: getMatchingHooks no longer calls it -> D unresolved on the new side, never harmless. DPIN: D
# calls another function where it called the router -> the pin refuses it.
mut DGATE 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"function g6r(e,n,r,s,h){let y=s.hook_event_name;return n===void 0||!e||","replace":"function g6r(e,n,r,s,h){let y=s.hook_event_name;return!e||"}]}' &
throttle
pair DGATE "$FX/2.1.302" "$TMP/m/DGATE"
mut DNOCALL 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"return g6r(dn.matcher,on,qn,s,V)","replace":"return!0"}]}' &
throttle
pair DNOCALL "$FX/2.1.302" "$TMP/m/DNOCALL"
mut DPIN 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"return n===void 0||!e||Gee(n,vnt(y,e),","replace":"return n===void 0||!e||vne(n,vnt(y,e),"}]}' &
throttle
pair DPIN "$FX/2.1.302" "$TMP/m/DPIN"
# DPREFILTER (2026-11-21, the 2.1.330 shape): getMatchingHooks also calls a matcher function of its own that does not
# call the router (2.1.330 `wot`, a word test against REPL / Eval / Poll) -> D is still g6r, and the new callee is role
# P: one that appears reads not harmless (it can stop a hook matching); DPREFILTERSELF, the same build against itself,
# pairs P with P and reads harmless. DTWOPIN: both callees call the router -> D cannot be told apart.
mut DPREFILTER 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"return g6r(dn.matcher,on,qn,s,V)","replace":"return g6r(dn.matcher,on,qn,s,V)&&Pqz(dn.matcher,on)"},{"mod":"chunk-8242685m.js","find":"function g6r(e,n,r,s,h){","replace":"function Pqz(e,o){return String(e).split(/[^A-Za-z]+/).some((r)=>r===o)}function g6r(e,n,r,s,h){"}]}' &
throttle
pair DPREFILTER "$FX/2.1.302" "$TMP/m/DPREFILTER"
pair DPREFILTERSELF "$TMP/m/DPREFILTER" "$TMP/m/DPREFILTER"
mut DTWOPIN 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"return g6r(dn.matcher,on,qn,s,V)","replace":"return g6r(dn.matcher,on,qn,s,V)&&Pqz(dn.matcher,on)"},{"mod":"chunk-8242685m.js","find":"function g6r(e,n,r,s,h){","replace":"function Pqz(e,o){return Gee(o,e)}function g6r(e,n,r,s,h){"}]}' &
throttle
pair DTWOPIN "$FX/2.1.302" "$TMP/m/DTWOPIN"
# PRIMSELF (2026-11-21): a module constant holding a primitive literal, read by a closure function (2.1.330's `Ko="Poll"`,
# 2.1.325's work-budget numbers), compared with itself -> no effects hunk (a primitive is copied, never shared): harmless.
# PRIMW: the same constant also written by its own module -> its references are checked again: not harmless.
mut PRIMSELF 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"function g6r(e,n,r,s,h){let y=s.hook_event_name;return n===void 0||","replace":"function g6r(e,n,r,s,h){let y=s.hook_event_name;return Math.min(zzP,1)&&n===void 0||"}],"append":[{"mod":"chunk-8242685m.js","text":"\nvar zzP=512;\n"}]}' &
throttle
pair PRIMSELF "$TMP/m/PRIMSELF" "$TMP/m/PRIMSELF"
mut PRIMW 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"function g6r(e,n,r,s,h){let y=s.hook_event_name;return n===void 0||","replace":"function g6r(e,n,r,s,h){let y=s.hook_event_name;return Math.min(zzP,1)&&n===void 0||"}],"append":[{"mod":"chunk-8242685m.js","text":"\nvar zzP=512;zzP++;\n"}]}' &
throttle
pair PRIMW "$TMP/m/PRIMW" "$TMP/m/PRIMW"
# --- the two proofs a rewrite rests on ------------------------------------------------------
# R2 (`x||!1` vs `x`) holds only if x is never a falsy value other than false. R2POS: the caller's
# trailing `||!1` alone, over the real router (proved) -> harmless. R2NEG: the same, but the router's
# last return made `0` on BOTH sides, so x can be 0 -> the proof must fail.
mut R2POS_OLD 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"void 0))(s)||!1}","replace":"void 0))(s)}"}]}' &
throttle
pair R2POS "$TMP/m/R2POS_OLD" "$FX/2.1.302"
mut R2NEG_OLD 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"void 0))(s)||!1}","replace":"void 0))(s)}"},{"mod":"chunk-8242685m.js","find":"return!1}catch(H){if(H instanceof Ife)throw H;","replace":"return 0}catch(H){if(H instanceof Ife)throw H;"}]}' &
throttle
mut R2NEG_NEW 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"return!1}catch(H){if(H instanceof Ife)throw H;","replace":"return 0}catch(H){if(H instanceof Ife)throw H;"}]}' &
throttle
pair R2NEG "$TMP/m/R2NEG_OLD" "$TMP/m/R2NEG_NEW"
# R4 (`return a||b||c` vs `if(a||b)return!0;return c`) holds only if a and b are strictly boolean.
# R4NEG: the positive control with its operand `s===void 0` made the non-boolean `s` on both sides.
mut R4NEG_OLD 2.1.301 '{"edits":[{"mod":"chunk-38nf1dnm.js","find":"return s===void 0||!n||FZ(","replace":"return s||!n||FZ("}]}' &
throttle
mut R4NEG_NEW 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"if(s===void 0||!n)return!0;","replace":"if(s||!n)return!0;"}]}' &
throttle
pair R4NEG "$TMP/m/R4NEG_OLD" "$TMP/m/R4NEG_NEW"
# R3 (`((p)=>B)(x)` vs B[p:=x]) holds only if x is never reassigned. R3NEG: the positive control with
# an assignment to the caller's `s` folded into the call's last argument on both sides.
mut R3NEG_OLD 2.1.301 '{"edits":[{"mod":"chunk-38nf1dnm.js","find":"e.tool_input:void 0)}","replace":"e.tool_input:(s=void 0))}"}]}' &
throttle
mut R3NEG_NEW 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"e.tool_input:void 0))(s)||!1}","replace":"e.tool_input:(s=void 0)))(s)||!1}"}]}' &
throttle
pair R3NEG "$TMP/m/R3NEG_OLD" "$TMP/m/R3NEG_NEW"
# --- the pairing is one-to-one: REBOUND reds under "bijection off" only by its hunk text; these two red on the exit ---
# LOCALSWAP: the router's `S.includes(e)` reads `w` instead, a different local already paired with its own.
mut LOCALSWAP 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"if(S!==void 0)return S.includes(e)||!1","replace":"if(S!==void 0)return w.includes(e)||!1"}]}' &
throttle
pair LOCALSWAP "$FX/2.1.302" "$TMP/m/LOCALSWAP"
# DEFSWAP: the router's `P2(e,s)` call becomes `vne(e,s)`, a definition already paired with its own.
mut DEFSWAP 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"for(let K of P2(e,s))","replace":"for(let K of vne(e,s))"}]}' &
throttle
pair DEFSWAP "$FX/2.1.302" "$TMP/m/DEFSWAP"
# --- partial analysis (docs/decisions.md 2026-10-21 inert-verdict memory row): the pre-steer pass's two cases ---
# DECLW: a top-level statement that declares the table it writes (`var` hoists it to module level), so the
# table's name is not a FREE name of that statement; an index of free names only would never look there.
mut DECLW_OLD 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfor(var qFt;!1;)qFt.Bash;\n"}]}' &
throttle
mut DECLW_NEW 2.1.304 '{"append":[{"mod":"chunk-rncrmfyt.js","text":"\nfor(var qFt;!1;)qFt.Bash={};\n"}]}' &
throttle
pair DECLW "$TMP/m/DECLW_OLD" "$TMP/m/DECLW_NEW"
# DYNSCOPE: two functions in one new importer each destructure the exported closure literal f$r into `t` from a
# dynamic import; the second writes it. The dedup key carries the binding's scope id, so ids counted per
# statement instead of per module would collide and skip the write.
mut DYNSCOPE 2.1.304 '{"add":[{"name":"/$bunfs/root/chunk-zzdyn.js","text":"async function zzA(){const{f$r:t}=await import(\"/$bunfs/root/chunk-hpxmdpf2.js\");return t.length}\nasync function zzB(){const{f$r:t}=await import(\"/$bunfs/root/chunk-hpxmdpf2.js\");t.x=1}\nexport{zzA,zzB};\n"}],"importer":[{"of":"chunk-hpxmdpf2.js","module":"/$bunfs/root/chunk-zzdyn.js","links":{"imports":[],"namespace":false,"reexports":[],"star":false,"dynamic":2}}]}' &
throttle
pair DYNSCOPE "$FX/2.1.304" "$TMP/m/DYNSCOPE"
# --- bytes (F5) ------------------------------------------------------------------------------
mut COPIES 2.1.302 '{"meta":[{"mod":"chunk-8242685m.js","table":1,"key":"bc","value":"0000"}]}' &
throttle
pair COPIES "$FX/2.1.302" "$TMP/m/COPIES"
mut ZEROHASH 2.1.302 '{"meta":[{"mod":"chunk-8242685m.js","table":0,"key":"sh","value":0},{"mod":"chunk-8242685m.js","table":1,"key":"sh","value":0}]}' &
throttle
pair ZEROHASH "$FX/2.1.302" "$TMP/m/ZEROHASH"
mut TAMPER 2.1.302 '{"tamper":{"mod":"chunk-8242685m.js","find":"let s=bnt(e);","replace":"let s=bnt(e) ;"}}' &
throttle
pair TAMPER "$FX/2.1.302" "$TMP/m/TAMPER"
# --- bytes under a linked bytecode payload (docs/decisions.md 2026-10-24, F5 amended: the pristine oracle) ---
# LINKED: 2.1.302 in the clodex >= 2.21.4 layout (first-table bytecode emptied) with its pristine record -> harmless.
mut LINKED 2.1.302 '{"linked":{"pristine":true}}' &
throttle
pair LINKED "$FX/2.1.302" "$TMP/m/LINKED"
pair LINKEDSELF "$TMP/m/LINKED" "$TMP/m/LINKED"
# LINKEDPUB: the same, the published table's bytecode of the cluster module no longer the pristine's -> not harmless.
mut LINKEDPUB 2.1.302 '{"linked":{"pristine":true},"meta":[{"mod":"chunk-8242685m.js","table":1,"key":"bc","value":"0000"}]}' &
throttle
pair LINKEDPUB "$FX/2.1.302" "$TMP/m/LINKEDPUB"
# LINKEDNONE: no pristine record -> cannot decide (review by hand, as before the amendment).
mut LINKEDNONE 2.1.302 '{"linked":{"pristine":false}}' &
throttle
pair LINKEDNONE "$FX/2.1.302" "$TMP/m/LINKEDNONE"
# LINKEDBIND: a pristine record whose file name binds another build -> cannot decide.
mut LINKEDBIND 2.1.302 '{"linked":{"pristine":true,"file":"claude-2.1.301-0000000000000000.orig"}}' &
throttle
pair LINKEDBIND "$FX/2.1.302" "$TMP/m/LINKEDBIND"
pair ABSENT "$TMP/no-such-build" "$FX/2.1.302"
# F3's mutant for section C: the event set loses PreToolUse (an unhashed dependency moves)
mut DEPONLY 2.1.302 '{"edits":[{"mod":"chunk-8242685m.js","find":"Vee=new Set([\"PreToolUse\",","replace":"Vee=new Set(["}]}' &
throttle
wait
built=0
for f in "$TMP"/mstat/*; do
  case $f in *.err) continue ;; esac
  built=$((built+1))
  [ "$(cat "$f")" = ok ] || bad "PROBE ERROR mutant $(basename "$f") not built: $(cat "$f.err")"
done
[ "$built" = "$MUTANTS" ] && ok "all $MUTANTS mutants built (each one edit of a positive input)" || bad "PROBE ERROR $built mutant status(es), $MUTANTS expected"

echo "--- A. verdicts ($WORKERS batch worker(s)) ---"
awk -v d="$TMP" -v w="$WORKERS" '{print > (d "/pairs-" (NR % w) ".tsv")}' "$PAIRS"
pids=()
for k in $(seq 0 $((WORKERS - 1))); do
  [ -s "$TMP/pairs-$k.tsv" ] || continue
  INERT_STATS=1 node "$LIB" --batch "$TMP/pairs-$k.tsv" >"$TMP/batch-$k.out" 2>"$TMP/batch-$k.err" &
  pids+=("$!:$k")
done
brc=0; berr=""
for pk in "${pids[@]}"; do wait "${pk%%:*}" || { brc=$?; berr="$berr [worker ${pk#*:}] $(head -c 300 "$TMP/batch-${pk#*:}.err")"; }; done
cat "$TMP"/batch-*.out >"$TMP/batch.out" 2>/dev/null
npairs=$(wc -l <"$PAIRS"); nblocks=$(grep -c '^=== ' "$TMP/batch.out")
[ "$brc" = 0 ] && [ "$nblocks" = "$npairs" ] && ok "batch ran (every worker rc 0; $nblocks verdict blocks for $npairs pairs)" || bad "PROBE ERROR batch rc=$brc, $nblocks block(s) for $npairs pair(s):$berr"
block() { awk -v l="=== $1" '$0==l{on=1;next} /^=== /{on=0} on' "$TMP/batch.out"; }
# expect <cell> <exit> <grep-ERE that must match in the block> <what>
expect() {
  local b; b=$(block "$1")
  if [ -z "$b" ]; then bad "$1: no verdict block (cell not run)"; return; fi
  if grep -q "^EXIT $2\$" <<<"$b" && grep -qE -- "$3" <<<"$b"; then ok "$1 — $4"
  else bad "$1 — $4: want EXIT $2 and /$3/; got:"; sed 's/^/     | /' <<<"$b" | cut -c1-240 | head -12; fi
}
expect NULL302 0 '^VERDICT harmless$' "NULL: 2.1.302 against itself is harmless (the closure, effects and bytes checks all pass on real bytes)"
expect NULL304 0 '^VERDICT harmless$' "NULL: 2.1.304 against itself is harmless (options-object default flow resolves through every caller)"
b=$(block POS)
if grep -q '^EXIT 0$' <<<"$b" && grep -q '^VERDICT harmless$' <<<"$b" && [ "$(grep -oE '^RULE R[1-5]' <<<"$b" | sort -u | tr '\n' ' ')" = "RULE R1 RULE R2 RULE R3 RULE R4 RULE R5 " ] \
   && grep -q '^ASSUME Array.prototype.some is unmodified$' <<<"$b" && grep -q '^RESIDUAL readable-source' <<<"$b"; then
  ok "POS: 2.1.301 -> 2.1.302 (the hand-accepted change) reads harmless with all five rewrites proved, the intrinsic assumption and the residual printed"
else bad "POS: want harmless with RULE R1..R5:"; sed 's/^/     | /' <<<"$b" | cut -c1-240 | head -20; fi
expect NEG 1 '^HUNK .*DG' "NEG: 2.1.302 -> 2.1.304 (a real routing change) reads not harmless, naming the options-object parameter"
expect D2 1 '^HUNK .*literal differs.*"\?"' "D2: the one-token router mutant reads not harmless, the token named"
expect D2RAW 1 '^HUNK .*"\?"' "D2 on the raw 2.1.281 fixture reads not harmless with the hunk (a hunk outranks the bytes it cannot check)"
expect NULLRAW 2 '^UNRESOLVED bytes .*plain \.js' "NULL raw: identical raw input reads cannot-decide — no module table, so no byte checks — never harmless"
expect HELPER 1 '^HUNK w2o~w2o' "helper-only change (w2o's fallback) reads not harmless"
expect TABLE 1 '^HUNK Nje~Nje' "table-only change (one familyParent entry) reads not harmless"
expect REBOUND 1 '^HUNK .*zzDX' "rebound default (the router's options default re-pointed at another object) reads not harmless"
expect EXPLICIT 1 '^HUNK .*options default: a call passes argument 7 explicitly' "an explicit non-default options argument to the router reads not harmless"
expect REASSIGN 1 '^HUNK .*assigned inside a function' "a table reassigned inside a function reads not harmless"
expect MEMBER 1 '^HUNK effects .*qFt.*a member of it is assigned' "a table member written elsewhere reads not harmless"
expect DELETE 1 '^HUNK effects .*Mte.*a method other than a read .*delete' "the event set's .delete(\"PreToolUse\") reads not harmless"
expect ESCAPE 1 '^HUNK effects .*qFt.*passed to a function outside the closure' "a table passed to an unknown function reads not harmless"
expect ESCCALL 1 '^HUNK .*R5: a call passes 4 arguments' "a unicode-escaped 4-argument call to the splitter defeats the unused-parameter proof"
expect REBIND 1 '^HUNK Ene~Ene' "an import rebound to another module's Ene is compared as the other definition, and differs"
expect SWAP 1 '^HUNK ' "the accessor call swapped for another one-argument function reads not harmless"
expect FACTORYSELF 0 '^VERDICT harmless$' "the 2.1.316 predicate-factory caller resolves (no accessor boundary) and reads harmless against itself"
expect FACTORYNEG 1 '^HUNK .*VariableDeclaration vs ReturnStatement' "the 2.1.302 caller against its predicate-factory rewrite reads not harmless"
expect OTHERSHAPE 2 '^UNRESOLVED caller JSe: its first statement is not' "a caller that is neither the accessor statement nor the whole-body factory is UNRESOLVED"
expect DGATE 1 '^HUNK g6r~g6r' "the dispatch caller's tool===void 0 arm dropped reads not harmless, the dispatch caller named"
expect DNOCALL 1 '^UNRESOLVED new dispatch caller: getMatchingHooks has 0 distinct' "getMatchingHooks no longer calling the dispatch caller: D unresolved on the new side, not harmless"
expect DPIN 1 '^UNRESOLVED new dispatch caller g6r: does not call the resolved router Gee' "a dispatch caller that no longer calls the router is refused by the pin, not harmless"
expect DPREFILTER 1 '^HUNK role P: getMatchingHooks calls 0 old / 1 new matcher function\(s\) besides D \(Pqz\)' "a new getMatchingHooks matcher callee that does not call the router (the 2.1.330 pre-filter shape): D stays g6r, the new pre-filter reads not harmless"
expect DPREFILTERSELF 0 '^VERDICT harmless$' "the pre-filter shape against itself: D and the pre-filter P each paired, harmless"
expect DTWOPIN 1 '^UNRESOLVED new dispatch caller: getMatchingHooks has 2 distinct .* 2 of them calling the resolved router Gee' "two matcher callees both calling the router: D unresolved on the new side, not harmless"
expect PRIMSELF 0 '^VERDICT harmless$' "a primitive module constant read by the dispatch caller, against itself: no effects hunk, harmless"
expect PRIMW 1 '^HUNK effects .*zzP' "the same constant written by its own module: its references are checked, not harmless"
b=$(block R2POS)
grep -q '^EXIT 0$' <<<"$b" && grep -q '^RULE R2 ' <<<"$b" && ok "R2POS — the caller's trailing \`||!1\` alone, over the real router, is proved (falsy=>false) and harmless" || { bad "R2POS: want harmless with RULE R2:"; sed 's/^/     | /' <<<"$b" | cut -c1-240 | head -12; }
expect R2NEG 1 '^HUNK .*R2: .*not proved falsy=>false' "R2NEG — the same rewrite over a router that can return 0 is refused"
expect R4NEG 1 '^HUNK .*R4: an early-return operand is not strictly boolean' "R4NEG — an early return whose operand is not strictly boolean is refused"
expect R3NEG 1 '^HUNK .*R3: the argument binding is reassigned' "R3NEG — an immediately-invoked arrow over an argument that is reassigned is refused"
expect COPIES 1 '^HUNK bytes .*differ in bc' "the two embedded tables disagreeing on the cluster module's bytecode reads not harmless"
expect ZEROHASH 1 '^HUNK bytes .*zeroed per-module source hash' "a zeroed per-module source hash reads not harmless"
expect TAMPER 2 '^UNRESOLVED .*does not match the source hash' "a fixture whose text no longer matches its recorded hash reads cannot-decide"
expect LINKED 0 '^ORACLE new pristine claude-2\.1\.302-[0-9a-f]{16}\.orig .*matched the published table on [1-9]' "linked bytecode payload, first-table bytecode emptied: the published table matches the pristine record, harmless"
expect LINKEDSELF 0 '^ORACLE old pristine .*' "the same layout on both sides is harmless, each side matched against its pristine record"
expect LINKEDPUB 1 '^HUNK bytes new .*chunk-8242685m\.js: the published module table and the pristine build .* differ in bc' "linked layout, the published bytecode no longer the pristine's: not harmless"
expect LINKEDNONE 2 '^UNRESOLVED bytes new: [1-9][0-9]* module\(s\) carry bytecode only in the published table .*records no pristine build' "linked layout without a pristine record reads cannot-decide"
expect LINKEDBIND 2 '^UNRESOLVED bytes new: .*is not bound to build 2\.1\.302' "a pristine record bound to another build reads cannot-decide"
expect ABSENT 2 '^UNRESOLVED unreadable input' "an absent old build reads cannot-decide"
expect LOCALSWAP 1 '^HUNK .*a local reference is rebound' "a local reference re-pointed at another local, itself already paired, reads not harmless"
expect DEFSWAP 1 '^HUNK .*rebound: old .*P2' "a call re-pointed at a definition already paired with another reads not harmless"
expect DECLW 1 '^HUNK effects .*qFt.*a member of it is assigned' "a table written by a top-level statement that also declares it reads not harmless"
expect DYNSCOPE 1 '^HUNK effects .*f\$r.*a member of it is assigned' "the second of two functions destructuring the same name from a dynamic import, writing it, reads not harmless"
# No negative cell may ever read harmless (FACTORYSELF, DPREFILTERSELF and PRIMSELF are self-comparisons, positives) — said once more as a sweep, so a cell added later without
# its own expect line is still covered.
harmless=$(awk '/^=== /{c=$2} /^VERDICT harmless$/{print c}' "$TMP/batch.out" | grep -vxE 'NULL302|NULL304|POS|R2POS|LINKED|LINKEDSELF|FACTORYSELF|DPREFILTERSELF|PRIMSELF' | tr '\n' ' ')
[ -z "$harmless" ] && ok "sweep: only the NULL and positive cells read harmless" || bad "sweep: negative cell(s) read harmless: $harmless"
# Analysed once per verdict: each verdict's STATS line (stderr, INERT_STATS=1) counts module states and statement
# parses made twice; both must be 0, on every pair.
stats=$(cat "$TMP"/batch-*.err 2>/dev/null | grep '^STATS ')
nst=$(grep -c . <<<"$stats"); ndup=$(grep -vcE '^STATS states [0-9]+ dup 0 parses [0-9]+ dup 0$' <<<"$stats")
[ "$nst" = "$npairs" ] && [ "$ndup" = 0 ] && [ "$(grep -cE '^STATS states [1-9]' <<<"$stats")" -gt 0 ] \
  && ok "identity: every one of $nst verdicts analysed each module state and each statement once ($(awk '{s+=$7} END{print s}' <<<"$stats") statement parses in all)" \
  || { bad "identity: $nst STATS line(s) for $npairs pair(s), $ndup with a duplicate:"; grep -vE 'dup 0 parses [0-9]+ dup 0$' <<<"$stats" | head -4 | sed 's/^/     | /'; }

echo "--- A2. the whole-module analysis gives the same verdicts (the partial engine's oracle) ---"
capped "$HEAP_ORACLE" env INERT_ANALYSIS=whole node "$LIB" --batch "$PAIRS" >"$TMP/oracle.out" 2>"$TMP/oracle.err"; orc=$?
byblock() { awk '/^=== /{l=$2} {print l "\t" $0}' "$1" | sort -s -t "$(printf '\t')" -k1,1; }
if [ "$orc" = 0 ] && [ "$(grep -c '^=== ' "$TMP/oracle.out")" = "$npairs" ] && cmp -s <(byblock "$TMP/oracle.out") <(byblock "$TMP/batch.out"); then
  ok "A2 every one of $npairs pairs reads byte-identically under the whole-module analysis (INERT_ANALYSIS=whole)"
else bad "A2 oracle rc=$orc; first differing lines (whole <, partial >):"; diff <(byblock "$TMP/oracle.out") <(byblock "$TMP/batch.out") | head -8 | cut -c1-220 | sed 's/^/     | /'; fi

echo "--- A3. binary inputs under a linked bytecode payload: the pristine build's acceptance rules ---"
# Synthetic bun binaries built from the 2.1.302 fixture's modules (uncaptured ones empty): `patched` carries two
# tables, both flagging bit 13, the first with every bytecode range empty (clodex >= 2.21.4's repack candidate);
# `pristine` one table with the bytecode. A binary's version is its file name, so each cell is a symlink named by
# its own version; the pristine directory and the patch state are this section's own.
cat >"$TMP/synth.js" <<'JS'
const fs = require('fs'), path = require('path'), zlib = require('zlib');
const [fx, out, kind, tamper] = process.argv.slice(2);
const j = JSON.parse(fs.readFileSync(path.join(fx, 'modules.json'), 'utf8'));
const TRAILER = Buffer.from('\n---- Bun! ----\n');
const mods = j.order.map((name) => {
  const m = j.modules[name]; const meta = m ? m.meta[0] : null;
  return { name, text: m ? zlib.gunzipSync(fs.readFileSync(path.join(fx, m.file))) : Buffer.alloc(0), origin: meta ? meta.origin : name,
    flags: Buffer.from(meta ? meta.flags : '01010100', 'hex'), sh: meta && meta.sh ? meta.sh : 1 };
});
function table(withBc, flags, tamperBc) {
  const parts = []; let off = 0;
  const put = (b) => { const o = off; parts.push(b); off += b.length; return [o, b.length]; };
  const ents = mods.map((m) => {
    const nm = put(Buffer.from(m.name)); const src = put(m.text);
    const bc = withBc ? put(Buffer.from(`${tamperBc && m.name.endsWith(tamperBc) ? 'tampered' : 'bytecode'} of ${m.name}`)) : [0, 0];
    return [nm, src, bc, put(Buffer.from(m.origin)), m];
  });
  const ent = Buffer.alloc(52 * ents.length); const hs = Buffer.alloc(4 * ents.length);
  ents.forEach(([nm, src, bc, or, m], k) => {
    [nm[0], nm[1], src[0], src[1], 0, 0, bc[0], bc[1], 0, 0, or[0], or[1]].forEach((v, i) => ent.writeUInt32LE(v, 52 * k + 4 * i));
    m.flags.copy(ent, 52 * k + 48); hs.writeUInt32LE(m.sh, 4 * k);
  });
  const mo = off; put(ent); put(hs);
  const blob = Buffer.concat(parts); const offs = Buffer.alloc(32);
  offs.writeBigUInt64LE(BigInt(blob.length), 0); offs.writeUInt32LE(mo, 8); offs.writeUInt32LE(ent.length, 12); offs.writeUInt32LE(flags, 28);
  return Buffer.concat([blob, offs, TRAILER]);
}
const L = 0x2000;
const tabs = kind === 'pristine' ? [table(true, j.tableFlags[0] | L)] : [table(false, j.tableFlags[0] | L), table(true, j.tableFlags[1] | L, tamper)];
fs.writeFileSync(out, Buffer.concat(tabs));
JS
SY="$TMP/syn"; PD="$TMP/pristine"; mkdir -p "$SY" "$PD"
node "$TMP/synth.js" "$FX/2.1.302" "$TMP/patched.bin" patched && node "$TMP/synth.js" "$FX/2.1.302" "$TMP/patched-pub.bin" patched chunk-8242685m.js \
  && node "$TMP/synth.js" "$FX/2.1.302" "$TMP/pristine.bin" pristine && { cat "$TMP/pristine.bin"; printf 'x'; } >"$TMP/pristine2.bin" \
  && ok "A3 synthetic builds written (patched, patched with the published cluster bytecode changed, pristine, pristine plus one byte)" || bad "PROBE ERROR A3 synthetic builds not written"
h16() { sha256sum "$1" | cut -c1-16; }
PSHA=$(sha256sum "$TMP/pristine.bin" | cut -c1-64)
for v in 9.0.1 9.0.2 9.0.4 9.0.6 9.0.7 9.0.8; do ln -s "$TMP/patched.bin" "$SY/$v"; done
ln -s "$TMP/patched-pub.bin" "$SY/9.0.5"
for v in 9.0.1 9.0.5 9.0.6 9.0.7; do ln -s "$TMP/pristine.bin" "$PD/claude-$v-$(h16 "$TMP/pristine.bin").orig"; done
ln -s "$TMP/pristine.bin" "$PD/claude-9.0.2-0000000000000000.orig"
ln -s "$TMP/pristine2.bin" "$PD/claude-9.0.7-$(h16 "$TMP/pristine2.bin").orig"
ln -s "$TMP/patched.bin" "$PD/claude-9.0.8-$(h16 "$TMP/patched.bin").orig"
printf '{"claudeVersion":"9.0.1","pristineSha256":"%s"}\n' "$PSHA" >"$TMP/ps-good.json"
printf '{"claudeVersion":"9.0.1","pristineSha256":"%s"}\n' "$(printf '%064d' 0)" >"$TMP/ps-other.json"
: >"$TMP/syn1.tsv"
for c in SYNOK:9.0.1 SYNNAME:9.0.2 SYNNONE:9.0.4 SYNPUB:9.0.5 SYNFREE:9.0.6 SYNTWO:9.0.7 SYNTABLES:9.0.8; do
  printf '%s\t%s\t%s\n' "${c%%:*}" "$SY/${c#*:}" "$SY/${c#*:}" >>"$TMP/syn1.tsv"
done
printf 'SYNSTATE\t%s\t%s\n' "$SY/9.0.1" "$SY/9.0.1" >"$TMP/syn2.tsv"
INERT_PRISTINE_DIR="$PD" INERT_PATCH_STATE="$TMP/ps-good.json" node "$LIB" --batch "$TMP/syn1.tsv" >"$TMP/syn.out" 2>"$TMP/syn.err"; s1=$?
INERT_PRISTINE_DIR="$PD" INERT_PATCH_STATE="$TMP/ps-other.json" node "$LIB" --batch "$TMP/syn2.tsv" >>"$TMP/syn.out" 2>>"$TMP/syn.err"; s2=$?
[ "$s1$s2" = 00 ] && [ "$(grep -c '^=== ' "$TMP/syn.out")" = 8 ] && ok "A3 both batches ran (8 verdict blocks)" || bad "PROBE ERROR A3 batch rc=$s1/$s2: $(head -c 300 "$TMP/syn.err")"
sblock() { awk -v l="=== $1" '$0==l{on=1;next} /^=== /{on=0} on' "$TMP/syn.out"; }
sexpect() {
  local b; b=$(sblock "$1")
  if grep -q "^EXIT $2\$" <<<"$b" && grep -qE -- "$3" <<<"$b"; then ok "$1 — $4"
  else bad "$1 — $4: want EXIT $2 and /$3/; got:"; grep -E '^(HUNK|UNRESOLVED|ORACLE|VERDICT|EXIT)' <<<"$b" | sed 's/^/     | /' | cut -c1-240 | head -8; fi
}
sexpect SYNOK 0 '^ORACLE old pristine .*claude-9\.0\.1-[0-9a-f]{16}\.orig .*matched' "a pristine build whose hash its name and the patch state both bind is the oracle: harmless"
sexpect SYNFREE 0 '^ORACLE new pristine .*claude-9\.0\.6-' "a version the patch state does not name: the name-bound hash alone accepts its pristine build (an older patched build keeps its oracle)"
sexpect SYNNAME 2 "^UNRESOLVED bytes old: .*sha256 [0-9a-f]{16}… does not start with its name's 0000000000000000" "a pristine build whose hash is not the one its name carries is refused: cannot decide"
sexpect SYNSTATE 2 '^UNRESOLVED bytes old: .*is not the pristineSha256 0000000000000000… that .* records for 9\.0\.1' "a pristine build the patch state's pristineSha256 contradicts is refused: cannot decide"
sexpect SYNNONE 2 '^UNRESOLVED bytes old: .*no pristine build for 9\.0\.4 in .*: none present' "no pristine build for the version: cannot decide (review by hand)"
sexpect SYNTWO 2 '^UNRESOLVED bytes old: .*2 candidates pass .*ambiguous' "two acceptable pristine builds for one version: cannot decide"
sexpect SYNTABLES 2 '^UNRESOLVED bytes old: .*2 embedded module table\(s\), 1 expected' "a \"pristine\" build carrying two module tables (a patched build) is refused: cannot decide"
sexpect SYNPUB 1 '^HUNK bytes old .*chunk-8242685m\.js: the published module table and the pristine build .* differ in bc' "the published table's bytecode differing from an accepted pristine build: not harmless"

# NV: the fingerprint lib's current version, the one --record-if-inert (section C) records under.
NV=$(python3 "$FPLIB" --print-nv 2>/dev/null)
echo "--- B. fixtures reproduce the v5 and the current v$NV ledger ---"
for v in 2.1.301 2.1.302 2.1.304; do
  node "$LIB" --bundle "$FX/$v" "$TMP/bundle-$v.js" 2>/dev/null
  for n in 5 "$NV"; do
    want=$(awk -F'\t' -v v="$v" -v n="$n" '!/^#/ && $1==v && $5==n {print $2; exit}' "$LEDGER")
    got=$(python3 "$FPLIB" --nv "$n" "$TMP/bundle-$v.js" 2>/dev/null | sed -n 's/^sha256 //p')
    [ -n "$want" ] && [ "$got" = "$want" ] && ok "fixture $v bundles to its v$n ledger sha ${want:0:12}… (the fixture holds every module v$n resolves)" || bad "fixture $v: v$n sha '${got:0:12}' want '${want:0:12}'"
  done
done

echo "--- C. --record-if-inert end to end (synthetic versions dirs + scratch ledgers, one at a time) ---"
# A scratch ledger cut off at <ver>: the header and every current-version (v$NV) row up to and including <ver>.
cut_ledger() { awk -F'\t' -v nv="$NV" '/^#/ || $1=="version" {print; next} $5==nv {print}' "$LEDGER" \
  | awk -F'\t' -v top="$1" 'BEGIN{split(top,t,".")} /^#/ || $1=="version" {print; next} {split($1,a,"."); if (a[1]*1e6+a[2]*1e3+a[3] <= t[1]*1e6+t[2]*1e3+t[3]) print}' >"$2"; }
# recbg writes output and rc to files, read back by recget (it ran in the background before 2026-10-21).
recbg() { CC_VERSIONS_DIR="$2" CC_MRF_LEDGER="$3" capped "$HEAP_RECORD" bash "$FPPROBE" --record-if-inert >"$TMP/rec-$1.out" 2>&1; echo $? >"$TMP/rec-$1.rc"; }
recget() { R_OUT=$(cat "$TMP/rec-$1.out" 2>/dev/null); R_RC=$(cat "$TMP/rec-$1.rc" 2>/dev/null); }
mkdir -p "$TMP/v1" "$TMP/v2" "$TMP/v3" "$TMP/v4" "$TMP/v5"
ln -s "$FX/2.1.301" "$TMP/v1/2.1.301"; ln -s "$FX/2.1.302" "$TMP/v1/2.1.302"
ln -s "$FX/2.1.302" "$TMP/v2/2.1.302"; ln -s "$FX/2.1.304" "$TMP/v2/2.1.304"
ln -s "$FX/2.1.304" "$TMP/v3/2.1.304"
ln -s "$FX/2.1.302" "$TMP/v4/2.1.302"; ln -s "$FX/2.1.302" "$TMP/v4/2.1.303"
ln -s "$FX/2.1.302" "$TMP/v5/2.1.302"; ln -s "$TMP/m/DEPONLY" "$TMP/v5/2.1.303"
cut_ledger 2.1.301 "$TMP/l1.tsv"; cp "$TMP/l1.tsv" "$TMP/l1.orig"
cut_ledger 2.1.302 "$TMP/l2.orig"
for k in 2 3 4 5; do cp "$TMP/l2.orig" "$TMP/l$k.tsv"; done
node "$LIB" --bundle "$TMP/m/DEPONLY" "$TMP/b303.js" 2>/dev/null
s303=$(python3 "$FPLIB" --nv "$NV" "$TMP/b303.js" 2>/dev/null | sed -n 's/^sha256 //p')
recbg R1 "$TMP/v1" "$TMP/l1.tsv"
recbg R1b "$TMP/v1" "$TMP/l1.tsv"
recbg R2 "$TMP/v2" "$TMP/l2.tsv"
recbg R3 "$TMP/v3" "$TMP/l3.tsv"
recbg R4 "$TMP/v4" "$TMP/l4.tsv"
recbg R5 "$TMP/v5" "$TMP/l5.tsv"
# R6: the positive control's harmless pair into a READ-ONLY ledger (docs/decisions.md 2026-10-21 record-append row).
cp "$TMP/l1.orig" "$TMP/l6.tsv"; chmod 444 "$TMP/l6.tsv"
recbg R6 "$TMP/v1" "$TMP/l6.tsv"
# R7: the same pair, the ledger writable, but the row write itself fails (fault-injected through BASH_ENV: only the
# row-format printf runs under `ulimit -f 0`, SIGXFSZ ignored).
cat >"$TMP/rowfail.env" <<'ENV'
printf() { if [ "${1-}" = '%s\t%s\t%s\t%s\t%s\n' ]; then ( trap '' XFSZ; ulimit -f 0; builtin printf "$@" ); else builtin printf "$@"; fi; }
ENV
cp "$TMP/l1.orig" "$TMP/l7.tsv"
BASH_ENV="$TMP/rowfail.env" recbg R7 "$TMP/v1" "$TMP/l7.tsv"
nrc=$(ls "$TMP"/rec-*.rc 2>/dev/null | wc -l)
[ "$nrc" = 8 ] && ok "all 8 record runs finished" || bad "PROBE ERROR $nrc of 8 record runs left an exit code"
S302=$(awk -F'\t' -v nv="$NV" '$1=="2.1.302" && $5==nv{print $2}' "$LEDGER")
recget R1
row=$(awk -F'\t' '$1=="2.1.302"' "$TMP/l1.tsv")
if [ "$R_RC" = 0 ] && grep -q "^recorded 2.1.302 ${S302:0:8}" <<<"$R_OUT" && [ "$(cut -f2 <<<"$row")" = "$S302" ] \
   && grep -qE '^auto-record — inert vs 2\.1\.301: R1 R2 R3 R4 R5; inert-v1; mirror [0-9a-f]{12}$' <<<"$(cut -f4 <<<"$row")" && cmp -s <(head -n -1 "$TMP/l1.tsv") "$TMP/l1.orig"; then
  ok "R1 the positive control records 2.1.302 with its v$NV sha and an auto-record note naming the rules, the certificate version and the mirror blob; no other line touched"
else bad "R1 rc=$R_RC row='$row'"; sed 's/^/     | /' <<<"$R_OUT" | head -8; fi
recget R1b
[ "$R_RC" = 0 ] && grep -q '^already-recorded 2.1.302' <<<"$R_OUT" && [ "$(grep -c '^2.1.302' "$TMP/l1.tsv")" = 1 ] \
  && ok "R1b a second run is already-recorded (exit 0) and writes nothing" || { bad "R1b rc=$R_RC"; sed 's/^/     | /' <<<"$R_OUT" | head -4; }
recget R2
[ "$R_RC" = 1 ] && grep -q '^not-harmless: 2.1.304' <<<"$R_OUT" && grep -q '^  HUNK ' <<<"$R_OUT" && cmp -s "$TMP/l2.tsv" "$TMP/l2.orig" \
  && ok "R2 the negative control exits 1 with its hunks and writes nothing" || { bad "R2 rc=$R_RC"; sed 's/^/     | /' <<<"$R_OUT" | head -6; }
recget R3
[ "$R_RC" = 2 ] && grep -q '^cannot-decide: no comparison — the last accepted build 2.1.302 is not installed' <<<"$R_OUT" && cmp -s "$TMP/l3.tsv" "$TMP/l2.orig" \
  && ok "R3 the last accepted build pruned: exit 2 cannot-decide, saying so, nothing written" || { bad "R3 rc=$R_RC"; sed 's/^/     | /' <<<"$R_OUT" | head -4; }
recget R4
row=$(awk -F'\t' '$1=="2.1.303"' "$TMP/l4.tsv")
[ "$R_RC" = 0 ] && [ "$(cut -f2 <<<"$row")" = "$S302" ] && grep -qE '^auto-record — unchanged vs 2\.1\.302; inert-v1; mirror [0-9a-f]{12}$' <<<"$(cut -f4 <<<"$row")" \
  && ok "R4 an unmoved sha with unmoved dependencies records, noted 'unchanged' (dependencies were still compared)" || { bad "R4 rc=$R_RC row='$row'"; sed 's/^/     | /' <<<"$R_OUT" | head -4; }
# F3: the sha does not move but a dependency does (the event set loses PreToolUse, which decides comma
# splitting) — the fingerprint (v5, and v6: D names the set, never its members) cannot see it, the verdict must.
recget R5
[ -n "$s303" ] && [ "$s303" = "$S302" ] && [ "$R_RC" = 1 ] && grep -q '^  HUNK Vee~Vee' <<<"$R_OUT" && cmp -s "$TMP/l5.tsv" "$TMP/l2.orig" \
  && ok "R5 an unmoved v$NV sha over a moved event set reads not harmless (exit 1, Vee named) — the dependency-only change the fingerprint cannot see" \
  || { bad "R5 sha='${s303:0:12}' rc=$R_RC"; sed 's/^/     | /' <<<"$R_OUT" | head -6; }

recget R6
if [ -w "$TMP/l6.tsv" ]; then bad "PROBE ERROR R6 cannot make a read-only ledger (running as root?)"
elif [ "$R_RC" = 2 ] && grep -q '^cannot-decide: 2.1.302 vs 2.1.301 — harmless, but append to .* failed' <<<"$R_OUT" && ! grep -q '^recorded' <<<"$R_OUT" && cmp -s "$TMP/l6.tsv" "$TMP/l1.orig"; then
  ok "R6 a harmless verdict whose append fails (read-only ledger): exit 2 cannot-decide, no recorded line, ledger unchanged"
else bad "R6 rc=$R_RC"; sed 's/^/     | /' <<<"$R_OUT" | head -4; fi
recget R7
[ "$R_RC" = 2 ] && grep -q '^cannot-decide: 2.1.302 vs 2.1.301 — harmless, but append to .* failed' <<<"$R_OUT" && ! grep -q '^recorded' <<<"$R_OUT" && cmp -s "$TMP/l7.tsv" "$TMP/l1.orig" \
  && ok "R7 a harmless verdict whose row write fails (row printf under ulimit -f 0), ledger writable: exit 2 cannot-decide, no recorded line, ledger unchanged" \
  || { bad "R7 rc=$R_RC"; sed 's/^/     | /' <<<"$R_OUT" | head -4; }

echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
