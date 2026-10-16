// Stub extractor for the whole-guard deadline cells: reads its input, then computes forever on eight
// threads — an input-caused overrun. Eight, so the busiest-process on-CPU time the classifier reads
// (guard_deadline.classify, >= 1.5 s) is reached inside the cells' 2.0 s cut even on a saturated host:
// four read 1.48 s at load ~115 on 32 cores (2026-10-16); eight holds to roughly load 300.
const { Worker } = require("worker_threads");
process.stdin.resume();
process.stdin.on("end", () => {
  for (let i = 0; i < 7; i++) new Worker("for (;;) {}", { eval: true });
  for (;;) {}
});
