#!/usr/bin/env bash
# export-public-mods.sh — stage the public repository of one mod from ONE hooks commit.
#
# WHAT IT IS FOR. mods/ is where every mod is edited, gated and deployed from. A mod that is also
# published gets a public repository of its own (operator, 2026-12-10: "1. your rec", answering "hooks
# stays the one place of editing and each public mod gets its own repo"; docs/decisions.md 2026-12-12).
# This script writes that repository's tree: the mod's folder exactly as one named commit has it, under
# the public-only files (README, licence, marketplace manifest, CI job, pictures) kept in
# mods-public/<repo>/ at the same commit. Content comes from `git archive` of that commit, never from
# the working tree. It creates no remote repository and pushes nothing: the operator sees the staged
# tree and the local commit first, and the push is theirs to order.
#
# usage:
#   export-public-mods.sh list                               the targets in config/public-mods.json
#   export-public-mods.sh stage <mod> <out-dir> [<rev>] [--no-gate]
#   export-public-mods.sh commit <out-dir>
#
# stage   <rev> defaults to HEAD. Runs the private gate (scripts/check-mods.sh <mod>) first and refuses
#         on red; the gate reads the working tree, so stage refuses while mods/<mod> or its mutant list
#         differs from <rev>. Then writes <out-dir>/tree (replacing all of it but a .git folder, so a
#         clone of the public repository can be staged over for a later release), <out-dir>/commit-msg.txt
#         and <out-dir>/export.json, and checks the tree:
#           - the mod's folder holds the files of <rev>:mods/<mod>, same bytes, same modes, none extra;
#           - README.md, LICENSE and a marketplace manifest listing exactly this mod are there;
#           - no symlink, and nothing that reads as a personal identifier, a local path, a session id,
#             a key or a pointer into a private repository (the scan first proves on planted samples
#             that it finds each kind: a scan that cannot find a planted line refuses the export).
#         --no-gate skips the gate for a look at a draft; `commit` refuses a tree staged that way.
# commit  Commits <out-dir>/tree locally under the target's identity (author and committer both, no
#         hook, no template, no trailer), then reads the commit back and refuses unless its message,
#         author, committer and file list are what was staged. Never pushes.
#
# Exit 0 done · 1 refused (a check failed) · 2 usage or an unreadable input.
#
# The scan's identifier list is read from this machine at run time (the login, the git identity, the
# host, the Windows account folders); none of it is written here, so this file can be mirrored.
set -uo pipefail

: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-10-presteer-noise-next-steps-public-repo-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONF=config/public-mods.json
die() { echo "export-public-mods: $*" >&2; exit "${RC:-1}"; }
usage() { sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }

# The checks on a staged tree, and the digest that binds `commit` to what `stage` checked.
#   check  <tree> <folder> <mod> <repo root> <sha> <allow json>     exit 0 clean · 1 findings · 2 broken
#   digest <tree>                                                    one sha256 over path, mode, bytes
tree_py() {
  python3 -I - "$@" <<'PY'
import hashlib, json, os, re, socket, stat, subprocess, sys, tempfile

def files_of(tree):
    out = []
    for root, dirs, names in os.walk(tree):
        dirs[:] = sorted(d for d in dirs if not (root == tree and d == '.git'))
        for n in sorted(names):
            out.append(os.path.relpath(os.path.join(root, n), tree))
        for d in dirs:
            if os.path.islink(os.path.join(root, d)):
                out.append(os.path.relpath(os.path.join(root, d), tree))
    return sorted(out)

def digest(tree):
    h = hashlib.sha256()
    for rel in files_of(tree):
        p = os.path.join(tree, rel)
        if os.path.islink(p):
            h.update(f'{rel}\0link\0{os.readlink(p)}\0'.encode())
            continue
        x = 'x' if os.stat(p).st_mode & stat.S_IXUSR else '-'
        h.update(f'{rel}\0{x}\0'.encode() + hashlib.sha256(open(p, 'rb').read()).digest())
    return h.hexdigest()

GENERIC = [
    ('a home path', r'/home/[A-Za-z0-9_.-]+'),
    ('a mounted-drive path', r'/mnt/[a-z]/'),
    ('a user-folder path', r'(?:/Users/|[A-Za-z]:\\{1,2}Users\\{1,2})[A-Za-z0-9_.-]+'),
    ('a uuid (session id?)', r'\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b'),
    ('a session link', r'session_[0-9A-Za-z]{8,}'),
    ('an email address', r'[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'),
    ('a key or token', r'sk-ant-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}'
                       r'|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY'),
    ('a private-repo pointer', r'\bHP-[0-9]{2,}\b|/opt/dhx-mods|~/repos/|\brepos/(?:hooks|skills|cross-repo)\b|\.ccs/'),
]
SAMPLES = {
    'a home path': '/home/someone/x', 'a mounted-drive path': '/mnt/c/x', 'a user-folder path': 'C:\\Users\\someone',
    'a uuid (session id?)': '0f8fad5b-d9cb-469f-a165-70867728950e', 'a session link': 'session_01ABCdefGHIjkl',
    'an email address': 'someone@example.com', 'a key or token': 'ghp_' + 'a' * 24,
    'a private-repo pointer': 'see HP-115',
}

def identifiers(repo):
    ids = set()
    def add(v):
        v = (v or '').strip()
        if len(v) >= 3:
            ids.add(v.lower())
    add(os.environ.get('USER')); add(os.environ.get('LOGNAME')); add(os.path.basename(os.path.expanduser('~')))
    add(socket.gethostname().split('.')[0])
    for scope in (['-C', repo], ['-C', repo, '--global']):
        for key in ('user.name', 'user.email'):
            r = subprocess.run(['git', *scope[:2], 'config', *scope[2:], key], capture_output=True, text=True)
            v = r.stdout.strip()
            add(v)
            if '@' in v:
                add(v.split('@')[0])
    try:
        for n in os.listdir('/mnt/c/Users'):
            if n.lower() not in ('public', 'default', 'default user', 'all users', 'desktop.ini'):
                add(n)
    except OSError:
        pass
    return sorted(ids)

def scan_text(text, ids, allow, is_binary):
    hits = []
    for n, line in enumerate(text.split('\n'), 1):
        bare = line
        for a in allow:
            bare = bare.replace(a, ' ')
        for kind, rx in GENERIC:
            m = re.search(rx, bare)
            if m:
                hits.append((n, kind, m.group(0)[:60]))
        low = bare.lower()
        for i in ids:
            if is_binary and len(i) < 5:
                continue
            if i in low:
                hits.append((n, 'this machine\'s identity', i))
    return hits

def scan_file(path, ids, allow):
    raw = open(path, 'rb').read()
    if b'\0' in raw:
        runs = re.findall(rb'[\x20-\x7e]{8,}', raw)
        return scan_text('\n'.join(r.decode('ascii') for r in runs), ids, allow, True)
    return scan_text(raw.decode('utf-8', 'replace'), ids, allow, False)

def self_check(ids, allow):
    """The scan must find every planted kind and every identifier, and pass a line of allowed words."""
    d = tempfile.mkdtemp(prefix='export-scan-')
    try:
        missed = []
        for kind, sample in SAMPLES.items():
            p = os.path.join(d, 'plant'); open(p, 'w').write(f'x {sample} y\n')
            if kind not in [h[1] for h in scan_file(p, ids, allow)]:
                missed.append(kind)
        for i in ids:
            p = os.path.join(d, 'plant'); open(p, 'w').write(f'x {i.upper()} y\n')
            if not scan_file(p, ids, [])  :
                missed.append(f'identifier #{ids.index(i) + 1}')
        p = os.path.join(d, 'plant'); open(p, 'w').write(' '.join(allow) + '\n')
        if allow and scan_file(p, ids, allow):
            missed.append('the allowed words (flagged)')
        if not ids:
            missed.append('no identifier could be read from this machine')
        return missed
    finally:
        for n in os.listdir(d):
            os.unlink(os.path.join(d, n))
        os.rmdir(d)

def check(tree, folder, mod, repo, sha, allow):
    bad = []
    # 1. the mod's folder is the commit's, byte for byte.
    want = {}
    r = subprocess.run(['git', '-C', repo, 'ls-tree', '-r', '-z', sha, f'mods/{mod}/'], capture_output=True)
    if r.returncode != 0 or not r.stdout:
        print(f'cannot list mods/{mod} at {sha}', file=sys.stderr); return 2
    for ent in r.stdout.decode().split('\0'):
        if ent:
            meta, path = ent.split('\t', 1)
            mode, _, oid = meta.split()
            want[os.path.relpath(path, f'mods/{mod}')] = (mode, oid)
    have = [os.path.relpath(f, folder) for f in files_of(tree) if f == folder or f.startswith(folder + os.sep)]
    for rel in sorted(set(want) - set(have)):
        bad.append(f'{folder}/{rel}: in the commit, missing from the tree')
    for rel in sorted(set(have) - set(want)):
        bad.append(f'{folder}/{rel}: in the tree, not in the commit')
    for rel in sorted(set(want) & set(have)):
        p = os.path.join(tree, folder, rel)
        if os.path.islink(p):
            continue
        oid = subprocess.run(['git', '-C', repo, 'hash-object', '--no-filters', p], capture_output=True, text=True).stdout.strip()
        mode = '100755' if os.stat(p).st_mode & stat.S_IXUSR else '100644'
        if (mode, oid) != want[rel]:
            bad.append(f'{folder}/{rel}: bytes or mode differ from the commit')
    # 2. what a public repository of one mod holds.
    for need in ('README.md', 'LICENSE', '.claude-plugin/marketplace.json', f'{folder}/.claude-plugin/plugin.json'):
        if not os.path.isfile(os.path.join(tree, need)):
            bad.append(f'{need}: missing')
    try:
        mk = json.load(open(os.path.join(tree, '.claude-plugin/marketplace.json')))
        listed = [(p.get('name'), p.get('source')) for p in mk.get('plugins', [])]
        if listed != [(mod, f'./{folder}')]:
            bad.append(f'.claude-plugin/marketplace.json: lists {listed}, wanted exactly [({mod!r}, "./{folder}")]')
        if mk.get('name') == 'dhx-mods':
            bad.append('.claude-plugin/marketplace.json: named dhx-mods, which the managed marketplace already is on a machine that has both')
        pj = json.load(open(os.path.join(tree, folder, '.claude-plugin/plugin.json')))
        if pj.get('name') != mod:
            bad.append(f'{folder}/.claude-plugin/plugin.json: name {pj.get("name")!r}, wanted {mod!r}')
    except (OSError, ValueError) as e:
        bad.append(f'a manifest does not read: {e}')
    # 3. nothing that should not travel.
    ids = identifiers(repo)
    missed = self_check(ids, allow)
    if missed:
        print('the scan failed its own check, so it proves nothing here: ' + '; '.join(missed), file=sys.stderr)
        return 2
    for rel in files_of(tree):
        p = os.path.join(tree, rel)
        if os.path.islink(p):
            bad.append(f'{rel}: a symlink'); continue
        for n, kind, what in scan_file(p, ids, allow):
            shown = what if kind != "this machine's identity" else '(not printed)'
            bad.append(f'{rel}:{n}: {kind}: {shown}')
    for b in bad:
        print('  ' + b)
    print(f'  checked {len(files_of(tree))} files, {len(want)} of them the mod\'s; scan knew {len(GENERIC)} kinds and {len(ids)} identifiers')
    return 1 if bad else 0

if __name__ == '__main__':
    a = sys.argv[1:]
    if a[:1] == ['digest'] and len(a) == 2:
        print(digest(a[1])); sys.exit(0)
    if a[:1] == ['check'] and len(a) == 7:
        sys.exit(check(a[1], a[2], a[3], a[4], a[5], json.loads(a[6])))
    sys.exit(2)
PY
}

target_of() {  # <sha> <mod> → the target object, compact
  local conf
  conf=$(git -C "$REPO" show "$1:$CONF" 2>/dev/null) || RC=2 die "no $CONF at $1"
  jq -ce --arg m "$2" '.targets[] | select(.mod == $m)' <<<"$conf" || RC=2 die "no target for mod '$2' in $CONF at $1"
}

cmd_list() {
  jq -r '.targets[] | "\(.mod)\t\(.repo)\t\(.overlay)\tas \(.identity.name) <\(.identity.email)>"' "$REPO/$CONF"
}

cmd_stage() {
  local gate=1 args=() a
  for a in "$@"; do [[ $a == --no-gate ]] && gate=0 || args+=("$a"); done
  [[ ${#args[@]} -ge 2 && ${#args[@]} -le 3 ]] || usage
  local mod=${args[0]} out=${args[1]} rev=${args[2]:-HEAD} sha t folder overlay repo allow version cc=""
  sha=$(git -C "$REPO" rev-parse --verify -q "$rev^{commit}") || RC=2 die "not a commit: $rev"
  t=$(target_of "$sha" "$mod") || exit $?
  folder=$(jq -r .folder <<<"$t"); overlay=$(jq -r .overlay <<<"$t"); repo=$(jq -r .repo <<<"$t")
  allow=$(jq -c '.scan_allow // []' <<<"$t")
  [[ $folder =~ ^[a-z0-9][a-z0-9-]*$ && $overlay =~ ^mods-public/[a-z0-9][a-z0-9-]*$ ]] || RC=2 die "target for '$mod' has a folder or overlay this script will not write"
  [[ ! -e $out || -f $out/export.json ]] || die "$out exists and is not an export of this script; name a new folder"
  git -C "$REPO" cat-file -e "$sha:mods/$mod/.claude-plugin/plugin.json" 2>/dev/null || RC=2 die "no mods/$mod at $sha"
  git -C "$REPO" cat-file -e "$sha:$overlay/README.md" 2>/dev/null || RC=2 die "no $overlay/README.md at $sha"

  if [[ $gate -eq 1 ]]; then
    local gated=("mods/$mod" "tests/mod-mutants/$mod.json") dirty log
    git -C "$REPO" diff --quiet "$sha" -- "${gated[@]}" || die "mods/$mod or its mutant list differs from $sha in the working tree, and the gate reads the working tree: commit or restore it first"
    dirty=$(git -C "$REPO" status --porcelain --untracked-files=all -- "${gated[@]}")
    [[ -z $dirty ]] || die "untracked or changed files under mods/$mod: the gate would judge them, the export would not carry them"
    echo "gate: scripts/check-mods.sh $mod (a few minutes)"
    log=$(bash "$REPO/scripts/check-mods.sh" "$mod" 2>&1) || { echo "$log" >&2; die "the gate is red for $mod: nothing staged"; }
    echo "$log" | sed 's/^/  /'
    cc=$(sed -n 's/^== .* (CC \(.*\))$/\1/p' <<<"$log")
  fi

  local tmp; tmp=$(mktemp -d) || RC=2 die "mktemp failed"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  mkdir -p "$tmp/ov" "$tmp/src" "$tmp/tree"
  git -C "$REPO" archive "$sha" "$overlay" | tar -x -C "$tmp/ov" || RC=2 die "cannot archive $overlay at $sha"
  git -C "$REPO" archive "$sha" "mods/$mod" | tar -x -C "$tmp/src" || RC=2 die "cannot archive mods/$mod at $sha"
  cp -a "$tmp/ov/$overlay/." "$tmp/tree/" || RC=2 die "cannot lay the public files"
  [[ ! -e $tmp/tree/$folder ]] || die "$overlay holds a '$folder' of its own: the mod's folder comes from mods/$mod alone"
  [[ ! -e $tmp/tree/.git ]] || die "$overlay holds a .git"
  mv "$tmp/src/mods/$mod" "$tmp/tree/$folder" || RC=2 die "cannot lay the mod's folder"

  echo "check: the tree against $sha"
  tree_py check "$tmp/tree" "$folder" "$mod" "$REPO" "$sha" "$allow"; local rc=$?
  [[ $rc -eq 0 ]] || RC=$rc die "the staged tree failed its checks (above): nothing written to $out"

  version=$(jq -r .version "$tmp/tree/$folder/.claude-plugin/plugin.json")
  mkdir -p "$out/tree" || RC=2 die "cannot make $out/tree"
  find "$out/tree" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} + || RC=2 die "cannot clear $out/tree"
  cp -a "$tmp/tree/." "$out/tree/" || RC=2 die "cannot write $out/tree"
  printf '%s %s\n\nExported from the source repository at commit %s; the %s/ folder is that commit'"'"'s, byte for byte.\n' \
    "$mod" "$version" "${sha:0:12}" "$folder" > "$out/commit-msg.txt"
  jq -n --arg mod "$mod" --arg version "$version" --arg repo "$repo" --arg sha "$sha" --arg cc "$cc" \
        --arg digest "$(tree_py digest "$out/tree")" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --argjson gated "$gate" --argjson identity "$(jq -c .identity <<<"$t")" \
        '{mod: $mod, version: $version, repo: $repo, source_commit: $sha, gated: ($gated == 1), gate_cc: $cc,
          tree_digest: $digest, staged_at: $at, identity: $identity}' > "$out/export.json" || RC=2 die "cannot write $out/export.json"
  echo "staged: $out/tree  ($mod $version from ${sha:0:12}, $([[ $gate -eq 1 ]] && echo "gated on CC $cc" || echo "NOT gated: commit will refuse it"))"
  echo "message: $out/commit-msg.txt"
}

cmd_commit() {
  [[ $# -eq 1 ]] || usage
  local out=$1 tree=$1/tree meta=$1/export.json name email want got n
  [[ -f $meta && -d $tree && -f $out/commit-msg.txt ]] || RC=2 die "$out is not a staged export"
  [[ $(jq -r .gated "$meta") == true ]] || die "this tree was staged with --no-gate: stage it again without the flag"
  [[ $(tree_py digest "$tree") == "$(jq -r .tree_digest "$meta")" ]] || die "$tree changed since it was staged and checked: stage it again"
  name=$(jq -r .identity.name "$meta"); email=$(jq -r .identity.email "$meta")
  [[ -n $name && $email == *@users.noreply.github.com ]] || die "the target's identity is not a GitHub no-reply address"
  [[ -d $tree/.git ]] || git init -q -b main --template= "$tree" || RC=2 die "git init failed"
  git -C "$tree" config user.name "$name" && git -C "$tree" config user.email "$email" || RC=2 die "cannot set the repository's identity"
  local g=(git -C "$tree" -c core.hooksPath=/dev/null -c commit.gpgsign=false -c core.excludesFile=/dev/null -c commit.template=)
  "${g[@]}" add -A || RC=2 die "git add failed"
  ! "${g[@]}" diff --cached --quiet || die "nothing to commit: the tree is what the repository already holds"
  GIT_AUTHOR_NAME=$name GIT_AUTHOR_EMAIL=$email GIT_COMMITTER_NAME=$name GIT_COMMITTER_EMAIL=$email \
    "${g[@]}" commit -q --cleanup=verbatim -F "$out/commit-msg.txt" || RC=2 die "git commit failed"
  # Read it back: what landed is what was staged, or this is a refusal.
  want=$(cat "$out/commit-msg.txt"); got=$(git -C "$tree" log -1 --format=%B)
  [[ "$got" == "$want" ]] || die "the commit's message is not the staged one (a hook or a template wrote to it)"
  [[ $(git -C "$tree" log -1 --format='%an <%ae>|%cn <%ce>') == "$name <$email>|$name <$email>" ]] || die "the commit's author or committer is not the target's identity"
  [[ -z $(git -C "$tree" status --porcelain --ignored) ]] || die "files in the tree are not in the commit (ignored or left out)"
  n=$(git -C "$tree" ls-tree -r --name-only HEAD | wc -l)
  git -C "$tree" log -1 --format='commit %H%nAuthor:    %an <%ae>%nCommitter: %cn <%ce>%nDate:      %ad%n%n%B'
  echo "$n files committed in $tree. Not pushed: nothing here creates or pushes a repository."
}

case "${1:-}" in
  list)   shift; [[ $# -eq 0 ]] || usage; cmd_list ;;
  stage)  shift; cmd_stage "$@" ;;
  commit) shift; cmd_commit "$@" ;;
  *)      usage ;;
esac
