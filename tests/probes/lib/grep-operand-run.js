// tests/probes/lib/grep-operand-run.js — evaluate a grep/rg operand-extractor module against the
// committed vectors (tests/fixtures/cc/grep-operand-vectors.json). Shared by
// probe-cc-grep-operand-extractor.sh (the committed 2.1.259 copy) and
// probe-cc-grep-operand-extractor-live.sh (a copy lifted from an installed build).
// Usage: node grep-operand-run.js <module.js> <vectors.json> → one line per vector: <idx>\t<label>\t<got-json>
const [,, modPath, vecPath] = process.argv;
const m = require(modPath);
const vectors = JSON.parse(require("fs").readFileSync(vecPath, "utf8"));
vectors.forEach(([label, fam, argv], i) => {
  let got;
  try { got = JSON.stringify(fam === "rg" ? m.rg(argv) : m.grepFamily(argv)); }
  catch (e) { got = "THREW:" + e.message; }
  process.stdout.write(`${i}\t${label}\t${got}\n`);
});
