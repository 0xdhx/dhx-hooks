'use strict';
// ident-numbering.js — first-appearance numbering for identifiers in a normalized code fingerprint.
//
// WHY. The CC drift monitors fingerprint minified JavaScript, whose names change every build, so
// the names cannot be kept. Erasing every name to one symbol hides real changes: `if(P===up)`
// becoming `if(P===P)`, or `r(B)` becoming `r(up)`, normalize identically. Numbering keeps WHICH
// name is the same name: inside one scope the first new identifier is `_0`, the next `_1`, and a
// repeat reuses its number, so a consistent rename still reads identical while a changed binding
// does not.
//
// SCOPE OF THIS FILE. It only allocates and assigns numbers. Each monitor keeps its own lexer and
// decides which tokens are identifiers and where a numbering scope starts (one per emitted
// function in scripts/lib/cc-managed-settings-fingerprint.js). A monitor that loads this file must
// include it in its cached-verdict key, since a change here changes every fingerprint.
//
// Usage: const num = createNumbering(); num('mTe') → '_0'; num('up') → '_1'; num('mTe') → '_0'.

function createNumbering(prefix = '_') {
  const seen = new Map();
  return (name) => {
    let n = seen.get(name);
    if (n === undefined) { n = prefix + seen.size; seen.set(name, n); }
    return n;
  };
}

module.exports = { createNumbering };
