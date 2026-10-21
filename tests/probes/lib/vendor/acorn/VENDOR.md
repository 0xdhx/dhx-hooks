# acorn 8.18.0 (vendored)

`acorn.js` and `LICENSE` are byte-for-byte the `dist/acorn.js` and `LICENSE` of the npm package
`acorn@8.18.0` (MIT). The repo has no package manifest, so the parser is vendored as one file with no
dependencies. Its one consumer is `tests/probes/lib/cc-matcher-routing-inert.js`.

Verified 2026-10-20: `npm pack acorn@8.18.0` produced a tarball whose sha512 equals the registry's
`dist.integrity` (`sha512-lGq+9yr1/GuAWaVYIHRjvvySG5/4VfKIvC8EWxStPdcDh/Ka7FG3twP6v4d5BkravUilhIAsG4Qj83t02LWUPQ==`).

    sha256  fc3ed7b81e58464715d0291402892f22c3d86ea75302645a330390f85d8015c9  acorn.js
    sha256  76a876cf886ff9be2a8b5e2e86514fed06223c8c9f0c1e9ee9606e93841e00b7  LICENSE

To upgrade, repeat that check for the new version, replace both files, and update this note and the
sha256 pins in `tests/probes/probe-cc-matcher-routing-inert.sh` (its harness cell refuses a drifted copy).
Never edit `acorn.js` in place.
