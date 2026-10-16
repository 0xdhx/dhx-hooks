// Stub extractor for the whole-guard deadline cells: reads its input, then waits forever without
// computing — a host stall (the watched process is neither running nor runnable).
process.stdin.resume();
process.stdin.on("end", () => { setTimeout(() => {}, 1e9); });
