// Stub extractor for the run-queue cell: runs the REAL extractor pinned to one core under SCHED_IDLE
// (DHX_PROBE_CORE, `taskset` + `chrt --idle 0`), so beside that core's busy loops a cheap command waits
// runnable for its whole window while barely running — a host stall, never the input's. SCHED_IDLE, not
// `nice -n 19`: a session already at nice 5 left nice 19 ~20 ms of a 2 s window, enough for a cheap
// extraction to finish on a quiet host (2026-10-16, the cell read `done`); SCHED_IDLE beside 8 loops ~6 ms.
const { spawnSync } = require("child_process");
const path = require("path");
const cli = path.join(__dirname, "..", "..", "..", "dhx", "lib", "shell-commands.js");
const r = spawnSync("taskset", ["-c", process.env.DHX_PROBE_CORE || "0", "chrt", "--idle", "0",
  process.execPath, cli, ...process.argv.slice(2)], { stdio: "inherit" });
process.exit(r.status === null ? 1 : r.status);
