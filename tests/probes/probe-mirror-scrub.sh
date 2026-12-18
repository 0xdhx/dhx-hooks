#!/usr/bin/env bash
# probe-mirror-scrub.sh — assertions for scripts/mirror-scrub.py, the public mirror's
# history-wide disclosure scrub (2026-12-17).
#
# WHAT IT GUARDS: sync-public-mirror.sh keeps the whole history of every public path, and its
# Class K scrub rewrote only the tip, so the custom SSH key names it exists to hide were
# published in every earlier commit (and bare at the tip, in extra_key_basenames, past a gate
# that only knew `.ssh/<name>`). mirror-scrub.py's file-info callback rewrites every commit;
# its `verify` refuses a push that still carries one. Asserted here, with no git-filter-repo
# needed: the callback is compiled exactly as filter-repo compiles it and called with a
# stand-in for its `value` object.
#   1-3  plan: maps custom names from ALL history (a name deleted since is still mapped),
#        keeps ssh defaults and the old `id_*` stem, refuses an empty map (vacuity)
#   4-10 callback: key names rewritten in every file, except an algorithm-shaped one
#        (`id_ed25519_x`, a guard source's documented example) outside config/**/*.json;
#        word-bounded, a trailing `.` or `.old` included; personal paths and Windows users
#        rewritten in every file, binaries untouched
#   11   the commit-message rules plan writes, applied as filter-repo applies them
#   12-18 verify: refuses an unscrubbed history (a key name in config/ or in another file, a
#        personal path, a Windows user, all three in a commit message, a bare tip
#        extra_key_basenames name), passes the clean one
#
# Run: bash tests/probes/probe-mirror-scrub.sh
# SAFE_FOR_LIVE: yes   (fixture git repos in one mktemp dir removed on EXIT; reads no live state)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUBJ="${MIRROR_SCRUB:-$ROOT/scripts/mirror-scrub.py}"
PASS=0; FAIL=0
ok()  { printf 'OK   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf 'FAIL %s\n     %s\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/probe-mirror-scrub.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
g() { git -C "$1" -c user.email=p@x -c user.name=p "${@:2}"; }

# Fixture: commit 1 carries every leak shape; commit 2 removes them from the tip except the bare
# extra_key_basenames name, so history-only and tip-only leaks are both present.
R="$WORK/repo"; mkdir -p "$R/config" "$R/dhx"
git init -q "$R"
printf '{"extra_key_basenames":["my_custom_key"],"note":"~/repos/personal/redacted"}\n' > "$R/config/key-read-guard.json"
printf '{"permissions":{"deny":["Read(~/.ssh/other-custom-key)","Read(~/.ssh/id_ed25519)","Read(~/.ssh/id_*)","Read(~/.ssh/id_ed25519_example)","Read(/mnt/c/Users/WINUSER/.ssh/config)"]}}\n' > "$R/config/settings.json"
printf '// example: my_custom_key\n' > "$R/dhx/guard.js"
g "$R" add -A; g "$R" commit -qm "add ~/repos/personal/redacted" -m "deny /mnt/c/Users/WINUSER/.ssh and my_custom_key."
printf '{"extra_key_basenames":["my_custom_key"]}\n' > "$R/config/key-read-guard.json"
printf '{"permissions":{"deny":["Read(~/.ssh/id_ed25519)"]}}\n' > "$R/config/settings.json"
g "$R" add -A; g "$R" commit -qm "tidy"

# --- 1-3. plan ------------------------------------------------------------------------------
P="$WORK/plan"
python3 -I "$SUBJ" plan --repo "$R" --out "$P" >/dev/null 2>&1; rc=$?
keys=$(python3 -c 'import json,sys; print(" ".join(sorted(json.load(open(sys.argv[1])))))' "$P/keynames.json" 2>/dev/null)
[[ $rc -eq 0 && "$keys" == "id_ed25519_example my_custom_key other-custom-key" ]] \
  && ok "plan maps custom names from all history, a deleted one included" || bad "plan map" "rc=$rc keys=$keys"
[[ " $keys " != *" id_ed25519 "* && " $keys " != *" id_ "* ]] && ok "plan keeps ssh defaults and the old id_* stem" || bad "plan generic" "keys=$keys"
E="$WORK/empty"; mkdir -p "$E/config"; git init -q "$E"
printf '{"extra_key_basenames":[]}\n' > "$E/config/key-read-guard.json"; g "$E" add -A; g "$E" commit -qm x
out=$(python3 -I "$SUBJ" plan --repo "$E" --out "$WORK/plan-e" 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"refusing to publish unscrubbed"* ]] \
  && ok "plan refuses an empty key-name map" || bad "plan vacuity" "rc=$rc out=$out"

# --- 4-9. the callback, compiled as filter-repo compiles it ---------------------------------
cb() {  # cb <filename> <contents> -> rewritten contents (or UNCHANGED)
  python3 -I - "$P/file-info-callback.py" "$1" "$2" <<'PY'
import sys, textwrap
body = open(sys.argv[1]).read()
ns = {}
exec('def file_info_callback(filename, mode, blob_id, value):\n' + textwrap.indent(body, '  '), ns)
class V:
    def __init__(s): s.data = {}; s.blobs = {b'b0': sys.argv[3].encode()}
    def get_contents_by_identifier(s, b): return s.blobs[b]
    def is_binary(s, c): return b'\0' in c[:8192]
    def insert_file_with_contents(s, c): s.blobs[b'new'] = c; return b'new'
v = V()
fn, mode, bid = ns['file_info_callback'](sys.argv[2].encode(), b'100644', b'b0', v)
sys.stdout.write('UNCHANGED' if bid == b'b0' else v.blobs[bid].decode())
PY
}
out=$(cb config/x.json '["my_custom_key",".ssh/other-custom-key.pub","id_ed25519"]')
[[ "$out" == '["redacted-key-2",".ssh/redacted-key-3.pub","id_ed25519"]' ]] \
  && ok "config JSON: custom names -> redacted-key-N, defaults kept" || bad "config rewrite" "got: $out"
out=$(cb config/managed-settings.d/70.json '"Read(~/.ssh/my_custom_key)"')
[[ "$out" == *redacted-key-2* ]] && ok "nested config/**/*.json rewritten" || bad "nested config" "got: $out"
out=$(cb dhx/guard.js '// cat my_custom_key. or other-custom-key.old')
[[ "$out" == '// cat redacted-key-2. or redacted-key-3.old' ]] \
  && ok "key names rewritten outside config/ too, before a period or suffix" || bad "any-file rewrite" "got: $out"
out=$(cb dhx/guard.js "'id_ed25519_example'")
[[ "$out" == UNCHANGED ]] && ok "algorithm-shaped name left alone outside config/ (documented example)" || bad "scope" "got: $out"
out=$(cb config/x.json '"my_custom_key2","xmy_custom_key"')
[[ "$out" == UNCHANGED ]] && ok "key-name match is word-bounded" || bad "boundary" "got: $out"
out=$(cb dhx/a.sh 'cd ~/repos/personal/redacted; ls /mnt/c/Users/WINUSER/.ssh; ~/repos/personal')
[[ "$out" == 'cd ~/repos/personal/redacted; ls /mnt/c/Users/WINUSER/.ssh; ~/repos/personal' ]] \
  && ok "personal paths and Windows users rewritten in any file" || bad "path rewrite" "got: $out"
out=$(cb dhx/blob.bin $'\x00~/repos/personal/redacted')
[[ "$out" == UNCHANGED ]] && ok "binary blob untouched" || bad "binary" "got: $out"

# --- 11. commit-message rules, parsed and applied as filter-repo does ------------------------
out=$(python3 -I - "$P/replace-message.txt" <<'PY'
import re, sys
msg = b'deny /mnt/c/Users/WINUSER/.ssh, my_custom_key. and id_ed25519_example; ~/repos/personal/redacted'
for line in open(sys.argv[1], 'rb'):
    line, repl = line.rstrip(b'\r\n').rsplit(b'==>', 1)
    assert line.startswith(b'regex:')
    msg = re.sub(line[6:], repl, msg)
sys.stdout.write(msg.decode())
PY
)
[[ "$out" == 'deny /mnt/c/Users/WINUSER/.ssh, redacted-key-2. and redacted-key-1; ~/repos/personal/redacted' ]] \
  && ok "message rules rewrite key names, Windows users and personal paths" || bad "message rules" "got: $out"

# --- 12-18. verify --------------------------------------------------------------------------
out=$(python3 -I "$SUBJ" verify --repo "$R" --names "$P/keynames.json" 2>&1); rc=$?
[[ $rc -eq 1 && "$out" == *"custom key name(s) in config/ history: id_ed25519_example, my_custom_key, other-custom-key"* ]] \
  && ok "verify refuses key names in config/ history" || bad "verify keys" "rc=$rc out=$out"
[[ "$out" == *"personal path(s) in history"* && "$out" == *"Windows account path(s)"* \
   && "$out" == *"personal path in a commit message"* ]] \
  && ok "verify refuses personal paths, Windows users and message leaks" || bad "verify paths" "out=$out"
[[ "$out" == *"custom key name(s) in file history: my_custom_key, other-custom-key"* ]] \
  && ok "verify refuses a key name in any file" || bad "verify any file" "out=$out"
[[ "$out" == *"Windows account path in a commit message"* ]] \
  && ok "verify refuses a Windows user in a commit message" || bad "verify message user" "out=$out"
[[ "$out" == *"custom key name(s) in a commit message: my_custom_key"* ]] \
  && ok "verify refuses a key name in a commit message" || bad "verify message key" "out=$out"
[[ "$out" == *"key-read-guard.json extra_key_basenames names 1 custom key(s)"* ]] \
  && ok "verify refuses a bare tip extra_key_basenames name" || bad "verify tip" "out=$out"
C="$WORK/clean"; mkdir -p "$C/config"; git init -q "$C"
printf '{"extra_key_basenames":["redacted-key-1"],"p":"~/repos/personal/redacted","w":"/mnt/c/Users/WINUSER/.ssh"}\n' > "$C/config/key-read-guard.json"
g "$C" add -A; g "$C" commit -qm "clean ~/repos/personal/redacted"
out=$(python3 -I "$SUBJ" verify --repo "$C" --names "$P/keynames.json" 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == *"clean"* ]] && ok "verify passes a scrubbed history" || bad "verify clean" "rc=$rc out=$out"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
