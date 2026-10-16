// Stub extractor for the whole-guard deadline cells: reads its input, then computes forever on four
// threads — an input-caused overrun. Four, so the busiest-process on-CPU time the classifier reads
// (guard_deadline.classify, >= 1.5 s) is reached inside the cells' 2.0 s cut even on a loaded host.
const { Worker } = require("worker_threads");
process.stdin.resume();
process.stdin.on("end", () => {
  for (let i = 0; i < 3; i++) new Worker("for (;;) {}", { eval: true });
  for (;;) {}
});
