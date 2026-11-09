# Superseded canonical reviewer-shell blocks

Every version of the block in `docs/reviewer-shell-reproduction.md` that was once canonical stays accepted by
`scripts/reviewer-shell-routing.js`, so a review whose payloads were pasted from an earlier version is not stranded
when the block is reworded. Each entry is the block's text byte-identical between its markers, as committed at the
named revision. When the doc's block changes, append the old one here in the same commit. Never edit an entry.

## bbec5a5a (unchanged through c360d083; superseded by 025dd266)

<!-- reviewer-shell-block:start -->
**Shell reproductions.** Every bash reproduction goes through the shell oracle's argv-only mode, never a real shell:
put each shape in its own file and run `node /home/dhx/repos/hooks/scripts/shell-oracle/oracle.js argv --file SHAPE.sh`
(or `--lines FILE` for one shape per line, `--json` for machine output). It prints the argv of every simple command
bash runs, after expansion, from a sandbox whose only program is bash: no external command can execute, by name or by
path, nothing outside tmpfs is writable, and it refuses to start if its containment selftest fails. A case it marks
anything but `containment: clean` is a finding to report. Its limit: an external command exits 127 there, so a
`cmd && next` chain stops at the first external command and `$(cmd)` is empty; to see what runs past a real program,
use `node /home/dhx/repos/hooks/scripts/shell-oracle/oracle.js run --c 'STRING' --debug`, which runs the programs
inside the full sandbox and keeps the raw trace in the `results.jsonl` it names. Do not shadow command names with argv-printing functions, a stub directory first on PATH,
`PATH=/nonexistent` or a `command_not_found_handle`: none of them is containment (an absolute path, a name not on the
list, `exec` and redirections all reach the machine). Parsing a string without running it (`bash -n`, the extractor's
`--json`, a guard fed JSON on stdin) needs no sandbox. If the oracle cannot run where you are, report the shape as
unreproduced; never fall back to a real shell.
<!-- reviewer-shell-block:end -->
