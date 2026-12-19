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
#   19-32 the personal address (2026-12-18): plan computes the private commit addresses from
#        history, keeps the fixture and GitHub identities, refuses an empty set and an address
#        too loose to hunt as text; the name and email callbacks rewrite every identity that
#        is not kept; the file callback and the leading message rule rewrite the address
#        itself; verify refuses it in a file, in a message, as an author and as a tagger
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
# Fixtures commit under a private-looking identity: plan derives the addresses to hunt from the
# commits themselves. gp commits under the identity the mirror publishes.
PRIV=dev.person@mail.example; PUB=20852323+0xdhx@users.noreply.github.com
g() { git -C "$1" -c user.email="$PRIV" -c user.name='Dev Person' "${@:2}"; }
gp() { git -C "$1" -c user.email="$PUB" -c user.name=0xdhx "${@:2}"; }

# Fixture: commit 1 carries every leak shape; commit 2 removes them from the tip except the bare
# extra_key_basenames name, so history-only and tip-only leaks are both present.
R="$WORK/repo"; mkdir -p "$R/config" "$R/dhx"
git init -q "$R"
printf '{"extra_key_basenames":["my_custom_key"],"note":"~/repos/personal/redacted"}\n' > "$R/config/key-read-guard.json"
printf '{"permissions":{"deny":["Read(~/.ssh/other-custom-key)","Read(~/.ssh/id_ed25519)","Read(~/.ssh/id_*)","Read(~/.ssh/id_ed25519_example)","Read(/mnt/c/Users/WINUSER/.ssh/config)"]}}\n' > "$R/config/settings.json"
printf '// example: my_custom_key\n' > "$R/dhx/guard.js"
printf '{"author":{"email":"%s"}}\n' "$PRIV" > "$R/dhx/plugin.json"
g "$R" add -A; g "$R" commit -qm "add ~/repos/personal/redacted" -m "deny /mnt/c/Users/WINUSER/.ssh and my_custom_key." -m "Reported-by: $PRIV"
git -C "$R" rm -q dhx/plugin.json
printf '{"extra_key_basenames":["my_custom_key"]}\n' > "$R/config/key-read-guard.json"
printf '{"permissions":{"deny":["Read(~/.ssh/id_ed25519)"]}}\n' > "$R/config/settings.json"
g "$R" add -A; g "$R" commit -qm "tidy"
git -C "$R" -c user.email=test@example.com -c user.name=test commit -q --allow-empty -m "a fixture identity"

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
out=$(python3 -I "$SUBJ" verify --repo "$R" --names "$P/keynames.json" --identities "$P/identities.json" 2>&1); rc=$?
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
gp "$C" add -A; gp "$C" commit -qm "clean ~/repos/personal/redacted"
git -C "$C" -c user.email=public-mirror@dhx.local -c user.name='dhx-hooks public mirror' commit -q --allow-empty -m "the sync's own commit"
git -C "$C" -c user.email=test@example.com -c user.name=test commit -q --allow-empty -m "a fixture identity"
gp "$C" tag -a v9 -m v9
out=$(python3 -I "$SUBJ" verify --repo "$C" --names "$P/keynames.json" --identities "$P/identities.json" 2>&1); rc=$?
[[ $rc -eq 0 && "$out" == *"clean"* ]] && ok "verify passes a scrubbed history" || bad "verify clean" "rc=$rc out=$out"

# --- 19-32. the personal address --------------------------------------------------------------
priv=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["private_emails"]))' "$P/identities.json" 2>/dev/null)
[[ "$priv" == "$PRIV" ]] && ok "plan lists the private commit address and keeps the fixture identity" || bad "plan identities" "got: $priv"
K="$WORK/kept"; mkdir -p "$K/config"; git init -q "$K"
printf '{"extra_key_basenames":["my_custom_key"]}\n' > "$K/config/key-read-guard.json"
git -C "$K" add -A; git -C "$K" -c user.email=test@example.com -c user.name=test commit -qm x
out=$(python3 -I "$SUBJ" plan --repo "$K" --out "$WORK/plan-k" 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"no private commit address"* ]] \
  && ok "plan refuses a history with no private commit address" || bad "plan address vacuity" "rc=$rc out=$out"
git -C "$K" -c user.email=p@x -c user.name=p commit -q --allow-empty -m y
out=$(python3 -I "$SUBJ" plan --repo "$K" --out "$WORK/plan-k" 2>&1); rc=$?
[[ $rc -ne 0 && "$out" == *"too loose to rewrite as text"*"p@x"* ]] \
  && ok "plan refuses a commit address too loose to hunt as text" || bad "plan loose address" "rc=$rc out=$out"

idcb() {  # idcb <name|email> <value> -> what filter-repo would write, the callback compiled its way
  python3 -I - "$P/$1-callback.py" "$1" "$2" <<'IDCB'
import sys
body = '\n  '.join(open(sys.argv[1]).read().splitlines())
ns = {}
exec('def callback(%s, _do_not_use_this_var = None):\n  %s' % (sys.argv[2], body), ns)
sys.stdout.write(ns['callback'](sys.argv[3].encode()).decode())
IDCB
}
[[ "$(idcb email "$PRIV")" == "$PUB" && "$(idcb email other@elsewhere.example)" == "$PUB" ]] \
  && ok "email callback: every address that is not kept becomes the public one" || bad "email callback" "got: $(idcb email "$PRIV")"
[[ "$(idcb email Test@Example.com)" == Test@Example.com && "$(idcb email noreply@github.com)" == noreply@github.com \
   && "$(idcb email "$PUB")" == "$PUB" ]] \
  && ok "email callback keeps the fixture, GitHub and public addresses" || bad "email keep" "got: $(idcb email Test@Example.com)"
[[ "$(idcb name 'Dev Person')" == 0xdhx && "$(idcb name GitHub)" == GitHub && "$(idcb name test)" == test ]] \
  && ok "name callback: a name that is not kept becomes the public one" || bad "name callback" "got: $(idcb name 'Dev Person')"
out=$(cb dhx/plugin.json "\"email\": \"$PRIV\" and DEV.PERSON@mail.example.")
[[ "$out" == "\"email\": \"$PUB\" and $PUB." ]] \
  && ok "the address is rewritten in any file, whatever its case, before a full stop" || bad "address rewrite" "got: $out"
out=$(cb dhx/a.md "x$PRIV $PRIV.au ${PRIV}s")
[[ "$out" == UNCHANGED ]] && ok "address match is bounded: a longer local part or domain is another address" || bad "address boundary" "got: $out"
[[ "$(cat "$P/replace-message-first.txt")" == "$PRIV==>$PUB" ]] \
  && ok "plan writes the address as a literal message rule, in the file that leads" || bad "message-first rule" "got: $(cat "$P/replace-message-first.txt" 2>&1)"

out=$(python3 -I "$SUBJ" verify --repo "$R" --names "$P/keynames.json" --identities "$P/identities.json" 2>&1)
[[ "$out" == *"private address(es) in file history: ...@mail.example"* ]] \
  && ok "verify refuses the address in a file deleted since" || bad "verify address file" "out=$out"
[[ "$out" == *"private address in a commit message"* ]] \
  && ok "verify refuses the address in a commit message" || bad "verify address message" "out=$out"
[[ "$out" == *"1 commit or tag identit(ies) not on the keep lists: Dev Person <...@mail.example>"* ]] \
  && ok "verify refuses an author that is not kept" || bad "verify author" "out=$out"
[[ "$out" != *"$PRIV"* ]] && ok "verify never prints the private address" || bad "verify masks" "out=$out"
g "$C" tag -a v10 -m v10
out=$(python3 -I "$SUBJ" verify --repo "$C" --names "$P/keynames.json" --identities "$P/identities.json" 2>&1); rc=$?
[[ $rc -eq 1 && "$out" == *"1 commit or tag identit(ies) not on the keep lists"* ]] \
  && ok "verify refuses a tagger that is not kept" || bad "verify tagger" "rc=$rc out=$out"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
