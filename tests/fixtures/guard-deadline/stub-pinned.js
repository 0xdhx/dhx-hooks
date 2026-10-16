// Stub extractor for the run-queue cell: runs the REAL extractor pinned to one core at the lowest
// priority (DHX_PROBE_CORE, `taskset` + `nice -n 19`), so beside that core's busy loops a cheap
// command waits runnable for its whole window while barely running — a host stall, never the input's.
const { spawnSync } = require("child_process");
const path = require("path");
const cli = path.join(__dirname, "..", "..", "..", "dhx", "lib", "shell-commands.js");
const r = spawnSync("taskset", ["-c", process.env.DHX_PROBE_CORE || "0", "nice", "-n", "19",
  process.execPath, cli, ...process.argv.slice(2)], { stdio: "inherit" });
process.exit(r.status === null ? 1 : r.status);
