#!/usr/bin/env bash
# probe-cc-grep-operand-extractor-live.sh
#
# 1. Invariant: the grep/rg path-operand extractor lifted from an INSTALLED Claude Code build still
#    carries the retirement's load-bearing claims (a)–(c) of probe-cc-grep-operand-extractor.sh —
#    (a) a pipeline rg with no operand extracts ["."], (b) a non-recursive grep with no operand
#    extracts [], (c) a post-pattern -A12 is read as a path operand — and every other vector is a
#    DRIFT CENSUS against the committed 2.1.259 fixture (NOTE lines, never failures).
#    On a build compiled ahead of time (2.1.341 onward; scripts/lib/cc-build-kind.js says `aot`)
#    there is no JavaScript to lift: the probe prints a SKIP saying the census is UNMEASURED and
#    passes. `js-bundle` and `unknown` run the cells, so a moved anchor still reds.
# 2. Backs: docs/decisions.md 2026-12-10 row (this file split out of
#    probe-cc-grep-operand-extractor.sh § 2; operator pick "1 split"), the 2026-09-04
#    "dhx-cd-compound-read-allow — RETIRED" row, HP-060 and HP-063.
# 3. Run: bash tests/probes/probe-cc-grep-operand-extractor-live.sh
#         CC_BINARY=~/.local/share/claude/versions/2.1.337 bash tests/probes/probe-cc-grep-operand-extractor-live.sh
#    CC_BINARY names the executable (a bad path FAILS, it never falls back); otherwise the newest
#    build under ${CC_VERSIONS_DIR:-~/.local/share/claude/versions}.
#
# SAFE_FOR_LIVE: yes   (reads the installed executable with grep -aob + tail/head seeks, the
#                       vectors and the runner; writes only under mktemp)
# LIVE_RUNTIME: yes    (a Claude Code install flips it with the repo unchanged — measured
#                       2026-12-10: 2.1.341 reds 7 cells at the commit that is green on 2.1.337)
# LIVE_SUBJECT: tests/fixtures/cc/grep-operand-vectors.json tests/probes/lib/grep-operand-run.js scripts/lib/cc-build-kind.js
# CC-STDERR-EXEMPT: this probe never runs Claude Code — it reads the installed executable as
#   bytes (grep -aob, tail/head seeks, the node build-kind reader), which Claude Code never writes
#   to, so no settings-lint line can reach a classifier. Measured 2026-12-10: the file contains no
#   `claude` invocation. Convention: tests/probes/README.md § "A classifier's INPUT is a surface too".
# RUNTIME: ~2.5s on a JavaScript build (1.7 CPU-s, measured 2026-12-10 on 2.1.337), ~0.2s compiled
#
# Selection history, moved here with the code (it was the parent's LIVE oracle until 2026-12-10):
#   LIVE     the newest build under ~/.local/share/claude/versions/, resolved at run time and
#            named in the output. The functions are located by STRUCTURAL anchors — real flag
#            names in the option Sets, the stable `rg:(e)=>NAME(e,new Set([...]),["."])` call
#            site — never by minified identifiers, which churn every build. An anchor that
#            stops matching FAILS LOUDLY; a probe that extracts nothing and passes is how the
#            retired hook's premise survived 169 green cells.
#            2026-09-08: that claim was HALF TRUE and is now enforced. The anchor yielded the
#            extractor's minified NAME and the next line looked that name up with `head -1`,
#            globally — lookup by minified identifier, one line after the anchor did its job.
#            A name is not unique in a 200MB bundle (2.1.266: three `function vrt(`), so the
#            probe lifted the wrong one and a 5.7MB span, and died on "Cannot use import
#            statement outside a module" — a build-drift-shaped error for a selection bug.
#            Selection is now by NEAREST PRECEDING definition, bounded by a span ceiling, so
#            a future collision fails as a collision and says so.
#            2026-09-13: the "each anchor occurs EXACTLY once" cells were the same mistake one
#            level up — a COUNT asserted where a selection rule belongs (HP-063). 2.1.270 is
#            409MB, ~2x 2.1.269: a complete 2.1.269-shaped module blob ending in its own Bun
#            trailer at 223.9MB, then the outer blob, so the JS bundle is embedded TWICE at a
#            fixed +178,229,248 shift and the extractor's chunk a THIRD time in the outer
#            blob's tail. Three byte-identical copies of one function are not an ambiguous
#            anchor; three DIFFERENT functions under one anchor are. The cells now pair the
#            anchors per copy, lift every copy by the nearest-preceding rule, assert the lifted
#            spans are byte-identical, and evaluate the LAST copy (the outermost blob's — the
#            one Bun's trailer-at-end loader reads). Copy count is reported as a census.
#            Vectors that differ from the fixture are a DRIFT CENSUS (NOTE lines + one OK that
#            the census ran), not failures: the extractor is upstream's to change. Only the
#            retirement's load-bearing claims (a)–(c) are asserted on the live build.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSIONS_DIR="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
VECF="$REPO/tests/fixtures/cc/grep-operand-vectors.json"
RUNJS="$REPO/tests/probes/lib/grep-operand-run.js"
# shellcheck source=lib/resolve-cc-binary.sh
source "$REPO/tests/probes/lib/resolve-cc-binary.sh"

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
note(){ echo "NOTE $1"; }
ck()  { if [ "$1" -eq 0 ]; then ok "$2"; else bad "$2"; fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
[[ -n "$TMP" && -d "$TMP" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMP (TMPDIR='${TMPDIR-}')"; exit 1; }
command -v node >/dev/null 2>&1 || { bad "node is required (the live cells are JS)"; echo "---"; echo "$pass passed, $fail failed"; exit 1; }

echo "--- 2. LIVE drift extractor (CC_BINARY, else the newest installed build; structural anchors) ---"
LIVE=""; EXE=""
if [ -n "${CC_BINARY:-}" ]; then
  EXE=$(resolve_cc_binary "$CC_BINARY") || {
    bad "CC_BINARY=$CC_BINARY does not resolve to an executable — refusing to read another build in its place"
    echo "---"; echo "$pass passed, $fail failed"; exit 1; }
  LIVE=$(resolve_cc_version "$EXE" || basename -- "$EXE")  # mkdir-gate: prints a version string or nothing, never a path
elif [ -d "$VERSIONS_DIR" ]; then
  LIVE=$(for v in "$VERSIONS_DIR"/*; do v=${v##*/}; [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s\n' "$v"; done | sort -V | tail -1)
  [ -n "$LIVE" ] && [ -f "$VERSIONS_DIR/$LIVE" ] && EXE="$VERSIONS_DIR/$LIVE"
fi
# Only a POSITIVE `aot` verdict skips; `unknown` (or no node) falls through to the anchors, which red.
KIND=""
[ -n "$EXE" ] && KIND=$(node "$REPO/scripts/lib/cc-build-kind.js" "$EXE" 2>/dev/null | cut -f1)
if [ -z "$EXE" ]; then
  note "no installed build under $VERSIONS_DIR — live cells skipped (nothing was measured)"
elif [ "$KIND" = "aot" ]; then
  echo "SKIP cc-grep-operand-extractor-live: $LIVE ($EXE) is compiled ahead of time — no JavaScript extractor to lift, so the live census is UNMEASURED, not unchanged. No live replacement: no hook consumes Claude Code's grep operand rule, and the retirement rests on the committed 2.1.259 fixture (probe-cc-grep-operand-extractor.sh § 1)."
else
  echo "     oracle build: $LIVE ($(stat -c%s "$EXE" 2>/dev/null || echo ?) bytes)"
  # Anchors. Every structural anchor must be found, and every occurrence must be the SAME
  # extractor. "Occurs exactly once" held 2.1.259–2.1.269 and was a count where a rule belongs
  # (HP-063): 2.1.270 embeds the bundle more than once (header, 2026-09-13), so the count is a
  # census and the assertions are (i) the anchors pair up per copy, (ii) every copy lifts a
  # byte-identical span, (iii) the copy evaluated is the LAST — the outermost blob's, the one
  # Bun's trailer-at-end loader reads. (ii) is what makes (iii) safe; a copy that differed
  # would be an ambiguous anchor and FAILS here rather than feeding the census a coin toss.
  # Occurrences, not matching LINES (`grep -c`): copies that share a line would count as one.
  a1=$(command grep -ao '"--exclude-dir","--include-dir"' "$EXE" | wc -l)
  a2=$(command grep -ao '"-T","--type-not"' "$EXE" | wc -l)
  RGHITS=$(command grep -aob 'rg:(e)=>[A-Za-z0-9_$]*(e,new Set(\["-e","--regexp","-f","--file","-t"[^]]*\]),\["."\])' "$EXE")
  NRG=$(printf '%s\n' "$RGHITS" | grep -c .)
  [ "$NRG" -ge 1 ]; ck $? "anchor: rg call site \`rg:(e)=>NAME(e,new Set([...]),[\".\"])\` located ($NRG occurrence(s))"
  [ "$a1" -ge 1 ] && [ "$a1" -eq "$NRG" ]; ck $? "anchor: grep-family option set occurs once per rg call site (got $a1 for $NRG)"
  [ "$a2" -ge 1 ] && [ "$a2" -eq "$NRG" ]; ck $? "anchor: rg option set occurs once per rg call site (got $a2 for $NRG)"
  CALLEES=$(printf '%s\n' "$RGHITS" | sed -nE 's/^[0-9]+:rg:\(e\)=>([A-Za-z0-9_$]+)\(.*/\1/p' | sort -u)
  [ "$(printf '%s\n' "$CALLEES" | grep -c .)" -eq 1 ]; ck $? "anchor: every rg call site names the same callee ($(printf '%s' "$CALLEES" | tr '\n' ' '))"
  CALLEE=$(printf '%s\n' "$CALLEES" | tail -1)
  RGSET=$(printf '%s\n' "$RGHITS" | tail -1 | sed -E 's/^[^[]*(\[[^]]*\]).*/\1/')
  # SELECT BY POSITION, NOT BY FIRST HIT. The structural anchor above yields the extractor's
  # MINIFIED NAME, and a minified name is not unique across a ~200MB bundle: 2.1.266 carries
  # three `function vrt(` definitions (179156752 / 184847297 / 202497797) and only the middle
  # one is the operand extractor — it sits 4,637 bytes before the rg call site. A `head -1`
  # here took the first, 5.7MB adrift, and lifted a `backendView`/remote-settings function
  # plus 5.7MB of unrelated bundle; the span then failed to evaluate ("Cannot use import
  # statement outside a module") because that much of a modern build contains ESM. That is
  # the very lookup-by-minified-identifier this probe's header disclaims, reintroduced one
  # line after the structural anchor did its job. The definition we want is the NEAREST
  # PRECEDING one — a callee is defined before the call site in this bundle's layout — and,
  # with the bundle embedded more than once, it is resolved PER CALL SITE: each call site's
  # own nearest-preceding definition, and that definition's nearest-FOLLOWING grep anchor.
  ALLOFF=$(command grep -aob "function $CALLEE(" "$EXE" | cut -d: -f1)
  NDEF=$(printf '%s\n' "$ALLOFF" | grep -c .)
  GOFFS=$(command grep -aob '"--exclude-dir","--include-dir"' "$EXE" | cut -d: -f1)
  # A CEILING, because a wrong pick is not always a failed pick. The correct span is ~2.4KB
  # (2,380 bytes on 2.1.266 and 2.1.270). Anything approaching a megabyte means the anchors
  # have drifted apart and the extraction is not trustworthy, whether or not the result
  # happens to evaluate — refuse it LOUDLY rather than hand a plausible-looking wrong module
  # to the census. 64KB is ~27x the measured span and still nowhere near a mis-selection.
  SPAN_MAX=65536
  COPIES=""   # one line per lifted copy: <ROFF> <GOFF> <SPAN_LEN> <sha256/16> <k>
  k=0
  while IFS= read -r RGOFF; do
    [ -n "$RGOFF" ] || continue
    k=$((k+1))
    ROFF=$(printf '%s\n' "$ALLOFF" | awk -v r="$RGOFF" '$1 < r' | tail -1)
    GOFF=$(printf '%s\n' "$GOFFS" | awk -v r="${ROFF:-0}" '$1 > r' | head -1)
    if [ -z "$ROFF" ] || [ -z "$GOFF" ]; then
      bad "copy $k (call site $RGOFF): extractor head / grep anchor ordering unexpected (ROFF=${ROFF:-none} GOFF=${GOFF:-none})"
      continue
    fi
    SPAN_LEN=$((GOFF - ROFF + 1200))
    if [ "$SPAN_LEN" -gt "$SPAN_MAX" ]; then
      bad "copy $k (call site $RGOFF): span ${SPAN_LEN}B exceeds ceiling ${SPAN_MAX}B — the anchors drifted apart; refusing to lift it"
      continue
    fi
    tail -c +$((ROFF + 1)) "$EXE" | head -c "$SPAN_LEN" | tr -d '\000' > "$TMP/span.$k.raw"
    COPIES="$COPIES$ROFF $GOFF $SPAN_LEN $(sha256sum "$TMP/span.$k.raw" | cut -c1-16) $k"$'\n'
  done <<< "$(printf '%s\n' "$RGHITS" | cut -d: -f1)"
  NCOPY=$(printf '%s' "$COPIES" | grep -c .)
  [ "$NRG" -ge 1 ] && [ "$NCOPY" -eq "$NRG" ]
  ck $? "extractor function \`$CALLEE\` located by nearest-preceding definition at every rg call site ($NCOPY/$NRG copies lifted; $NDEF definition(s) of that name in the build)"
  [ "$NDEF" -gt 1 ] && note "\`$CALLEE\` is defined $NDEF times — selection is by nearest-preceding, not first-hit"
  NSHA=$(printf '%s' "$COPIES" | awk '{print $4}' | sort -u | grep -c .)
  [ "$NCOPY" -ge 1 ] && [ "$NSHA" -eq 1 ]
  ck $? "every lifted copy is byte-identical ($NCOPY copies, $NSHA distinct span(s) — >1 means the anchor selects DIFFERENT extractors)"
  [ "$NCOPY" -gt 1 ] && [ "$NSHA" -eq 1 ] && note "bundle embedded $NCOPY times — identical extractor copies at offsets $(printf '%s' "$COPIES" | awk '{printf "%s ", $1}')(census; evaluating the last, the outermost blob's)"
  SEL=$(printf '%s' "$COPIES" | tail -1)
  ROFF=${SEL%% *}; GOFF=$(printf '%s' "$SEL" | awk '{print $2}'); SPAN_LEN=$(printf '%s' "$SEL" | awk '{print $3}'); SELK=${SEL##* }
  if [ "$NCOPY" -ge 1 ] && [ "$NSHA" -eq 1 ]; then
    ok "span from extractor head to grep anchor is ${SPAN_LEN}B (ceiling ${SPAN_MAX}B — a larger span means the anchors drifted apart)"
    cp "$TMP/span.$SELK.raw" "$TMP/span.raw"
    NAMES=$(node - "$TMP/span.raw" "$CALLEE" "$RGSET" "$TMP/live.js" <<'EOF'
const fs = require("fs");
const [,, rawPath, callee, rgSet, outPath] = process.argv;
let raw = fs.readFileSync(rawPath, "utf8");
const anchor = raw.indexOf('"--exclude-dir","--include-dir"');
if (anchor < 0) { console.error("anchor lost inside span"); process.exit(2); }
// Walk back from the anchor to the `=(e)=>{` that opens the grep-family arrow, then to the
// identifier before it; walk forward to that arrow's balanced close.
const openIdx = raw.lastIndexOf("=(e)=>{", anchor);
if (openIdx < 0) { console.error("grep-family arrow head not found"); process.exit(2); }
const nameMatch = raw.slice(0, openIdx).match(/([A-Za-z0-9_$]+)$/);
if (!nameMatch) { console.error("grep-family arrow name not found"); process.exit(2); }
const astName = nameMatch[1];
let depth = 0, end = -1;
for (let i = openIdx + 6; i < raw.length; i++) {
  const c = raw[i];
  if (c === "{") depth++;
  else if (c === "}") { depth--; if (depth === 0) { end = i; break; } }
}
if (end < 0) { console.error("grep-family arrow not closed inside span"); process.exit(2); }
// The span must begin at the extractor head and end at the arrow's close. Rewrite the
// leading `var X=`/`,X=` so the whole thing is one statement list.
let span = raw.slice(0, end + 1);
span = span.replace(/(\}|^)(var |,)([A-Za-z0-9_$]+)=\(e\)=>\{/g, (m, pre, kw, nm) => `${pre}var ${nm}=(e)=>{`);
const src = `${span};\nvar __rg=(e)=>${callee}(e,new Set(${rgSet}),["."]);\nreturn {grepFamily:${astName}, rg:__rg, extractOperands:${callee}, names:{callee:"${callee}", ast:"${astName}"}};`;
let mod;
try { mod = new Function(src)(); }
catch (e) { console.error("span does not evaluate: " + e.message); process.exit(2); }
fs.writeFileSync(outPath, `module.exports = (${new Function(src).toString()})();\n`);
process.stdout.write(`${mod.names.callee}\t${mod.names.ast}\n`);
EOF
    ); rc=$?
    if [ $rc -eq 0 ] && [ -s "$TMP/live.js" ]; then
      ok "live extractor evaluates (callee=$CALLEE, grep-family arrow=${NAMES#*	})"
      LIVE_OUT=$(node "$RUNJS" "$TMP/live.js" "$VECF" 2>&1)
      drift=0; n=0
      while IFS= read -r _row; do
        mapfile -t -d $'\t' _f <<<"$_row"; _f[-1]=${_f[-1]%$'\n'}; idx=${_f[0]-} label=${_f[1]-} got=${_f[2]-}
        want=$(jq -c ".[$idx][3]" "$VECF")
        n=$((n+1))
        if [ "$got" = "$want" ]; then ok "live $LIVE agrees with fixture: $label -> $got"
        else drift=$((drift+1)); note "live $LIVE DIFFERS from 2.1.259 fixture: $label -> $got (fixture $want)"; fi
      done <<< "$LIVE_OUT"
      [ "$n" -eq 9 ]; ck $? "live: drift census ran over all 9 vectors ($drift differ from the 2.1.259 fixture)"
      # The load-bearing claims, asserted on the LIVE build regardless of the census. (a) is
      # deliberately NOT asserted live: measured 2026-09-04, 2.1.261's extractor already treats
      # a post-pattern marker differently from 2.1.259 (["--","-"] vs ["--","-","."]) — the
      # census line above records that, and the retirement rests on the fixture, where the
      # hook was built and claimed to work. What must still hold live is the default itself:
      printf '%s\n' "$LIVE_OUT" | awk -F'\t' '$1==0 && $3=="[\".\"]" {f=1} END{exit !f}'
      ck $? "live: (a) a pipeline rg with no operand still extracts [\".\"] — the default-operand mechanism is present"
      grep -q $'\t\[\]$' < <(printf '%s\n' "$LIVE_OUT" | awk -F'\t' '$1==2')
      ck $? "live: (b) non-recursive grep with no operand extracts [] — nothing for ARM 2 to suppress"
      grep -q '"-A12"' < <(printf '%s\n' "$LIVE_OUT" | awk -F'\t' '$1==5')
      ck $? "live: (c) post-pattern -A12 is still read as a path operand (upstream shape, hook-unfixable)"
    else
      bad "live extractor could not be evaluated from $LIVE (rc=$rc) — anchors need re-deriving; NOT a clean result"
    fi
  else
    bad "live: no trustworthy extractor copy to evaluate ($NCOPY lifted, $NSHA distinct) — anchors need re-deriving; NOT a clean result"
  fi
fi


echo "---"
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
