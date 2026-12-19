#!/usr/bin/env bash
# scripts/hooks/pre-commit.d/13-backlog-recurrence-link.sh
#
# Pre-commit check — a NEWLY ADDED backlog brief must carry the recorded result of
# /dhx:capture's recurrence-link search (2026-10-14).
# Canonical: ~/repos/<skills-monorepo>/scripts/hooks/pre-commit.d/13-backlog-recurrence-link.sh
# Contract:  ~/repos/<skills-monorepo>/dhx/capture/references/recurrence-link.md (R1–R5)
# Ruling:    ~/repos/<skills-monorepo>/docs/decisions/2026-10-14-defect-class-recurrence-revise-routing-and-gate.md
#
# Why: the 2026-09-23 defect-class trial found most briefs never pass through the
# search. Of 590 briefs added fleet-wide 2026-09-24..10-14, 412 never went through
# capture's commit fence, and 161 carried `recurs_with:` with no `## Recurrence`
# section — the key travels when a filer copies a sibling brief's frontmatter. A
# check on the key alone is satisfied by that copy, so this leaf checks the
# recorded search instead.
#
# What it checks, on each staged brief whose BASENAME is in none of the four
# buckets (open, shipped/, superseded/, rejected/) in any parent — HEAD and, during a
# merge, every MERGE_HEAD sha, or at a one-step merge's pre-merge-commit (no MERGE_HEAD
# yet) the GITHEAD_<oid> heads git exports — never under --ordinary-commit (see Mode):
#   - frontmatter parses; `recurs_with` is present and is a list;
#   - the body has a `## Recurrence` section outside any code fence; each of its
#     paragraphs that opens with an R4 shape ("Shares the invariant", "No brief
#     shares the invariant", "Not a defect — no causal invariant to match") is
#     checked on its own, so a cluster brief may carry one line per mechanism;
#   - any match line needs a non-empty recurs_with, none needs `[]`;
#   - each match and no-match line records the search, outside its quoted invariant: `searched <N> briefs`, `terms
#     searched:` and `Explore pass` / `no Explore pass`;
#   - a match line's fully spelled backlog brief paths are all in recurs_with;
#   - a brief that states an invariant (match or no-match) carries trigger_when.
#
# What it does NOT check, and cannot: that the search ran, or that the invariant
# and the not-a-defect call are right. A typed record passes. The scheduled
# re-read in the ruling samples those lines against the briefs' bodies.
#
# NEW is by basename, never `--diff-filter=A`: with --no-renames a close, reopen
# or supersede `git mv` shows as an add at the new path, and those briefs were
# filed before this gate existed. Briefs already filed in any parent are never
# re-checked. Every parent, not HEAD alone: on a merge HEAD is only the first
# parent, so a brief the merged-in side already filed read as new and refused the
# merge (.planning/backlog/2026-10-15-recurrence-link-gate-reads-merge-parent-briefs-as-new.md;
# the same mechanism as DEC-2026-08-05 in the ledger gate). A brief new to every
# parent is still judged.
#
# This leaf is REPO-NEUTRAL and is installed byte-identical across the fleet by
# ~/repos/<skills-monorepo>/scripts/recurrence-gate-install.sh. Do not add repo-local claims
# here; fix the canonical and re-run the installer.
#
# Fail-mode (mirrors 11-backlog-strict-yaml.sh):
#   - python3 or PyYAML absent -> warn + exit 0 (fail-OPEN; never brick the repo).
#   - a staged blob that cannot be read, or a violation -> exit 1 (fail-CLOSED).
# Escape hatch: `git commit --no-verify`.
#
# Mode: run with no argument by the pre-commit.d dispatcher, which assigns HOOK_EVENT from the
# hook name git invoked. A pre-commit-framework entry runs this leaf DIRECTLY, so HOOK_EVENT and
# GITHEAD_<oid> can only be inherited there, and an inherited pair on a plain commit widened the
# parents and passed a brief only another branch filed (reproduced on Statforge's wiring,
# 2026-11-25). The framework entry therefore passes the static argument --ordinary-commit: the
# leaf ignores HOOK_EVENT and the GITHEAD_<oid> fallback, and still reads a real MERGE_HEAD (a
# merge concluded with `git commit`). It is the same argument in 14-worth-verdict-rows.sh; the
# installer writes it. Any other argument exits 2 — a mistyped mode must not fall back silently.
# Limit: a framework repo that also installs the pre-merge-commit hook type runs this entry
# there too, still as an ordinary commit — a one-step merge of a filed brief is refused (loud).

set -uo pipefail

ordinary_commit=""
for arg in "$@"; do
  case "$arg" in
    --ordinary-commit) ordinary_commit=1 ;;
    *) echo "13-backlog-recurrence-link.sh: unknown argument '$arg' (known: --ordinary-commit)" >&2; exit 2 ;;
  esac
done

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
cd "$REPO_ROOT" || exit 0

mapfile -d '' -t all_staged < <(git diff -z --cached --name-only --diff-filter=ACM --no-renames -- .planning/backlog/)

# Bucket filter. PATTERN ORDER IS LOAD-BEARING: in a `case` glob `*` matches `/`,
# so the four bucket patterns come before the catch-all that drops everything else
# (archive/, ledgers, deeper nesting, the generated index).
candidates=()
for p in "${all_staged[@]}"; do
  case "$p" in
    .planning/backlog/BACKLOG.md|.planning/backlog/*/BACKLOG.md) : ;;
    .planning/backlog/shipped/*/*|.planning/backlog/superseded/*/*|.planning/backlog/rejected/*/*) : ;;
    .planning/backlog/shipped/*.md|.planning/backlog/superseded/*.md|.planning/backlog/rejected/*.md) candidates+=("$p") ;;
    .planning/backlog/*/*) : ;;
    .planning/backlog/*.md) candidates+=("$p") ;;
  esac
done
[ "${#candidates[@]}" -eq 0 ] && exit 0

# Basenames already filed in any bucket in any parent: HEAD plus, during a merge,
# every MERGE_HEAD sha (or, at pre-merge-commit, the block below). No HEAD (first
# commit) and no merge -> none.
parents=()
git rev-parse -q --verify HEAD >/dev/null 2>&1 && parents+=(HEAD)
merge_head="$(git rev-parse --git-path MERGE_HEAD 2>/dev/null)"
if [ -n "$merge_head" ] && [ -f "$merge_head" ]; then
  while read -r sha _; do [ -n "$sha" ] && parents+=("$sha"); done < "$merge_head"
fi

# A one-step `git merge` (and the merge a `git pull` runs) calls pre-merge-commit BEFORE git writes
# MERGE_HEAD (cross-repo gotchas § 101). There git exports GITHEAD_<oid> for each merged head and
# overwrites an inherited variable of that name; 20-backlog-freshness.sh reads the same signal. Any
# env var reaches every hook, so these are read ONLY when the dispatcher was invoked as
# pre-merge-commit: HOOK_EVENT is assigned from its $0, never inherited, and a dispatcher run by its
# own path reads pre-commit and fails closed. A framework entry has no dispatcher to assign it, so it
# runs with --ordinary-commit and this block never fires (see Mode). Not GIT_REFLOG_ACTION: git keeps
# an inherited value there, so a caller's stale "merge <x>" hides the real head, and a pull names no
# revision in it (measured, git 2.55). A name that does not resolve to a commit adds nothing; a
# MERGE_HEAD file, when present, wins. Residual: a GITHEAD_<oid> exported into a real merge widens
# that merge locally.
# (.planning/backlog/2026-11-24-recurrence-and-worth-leaves-refuse-a-one-step-merge-at-pre-merge-commit.md)
pmc_event="${HOOK_EVENT:-}"
[ -z "$ordinary_commit" ] || pmc_event=ordinary-commit
if [ "$pmc_event" = pre-merge-commit ] && ! { [ -n "$merge_head" ] && [ -f "$merge_head" ]; }; then
  for pmc_var in $(compgen -v GITHEAD_); do
    [[ $pmc_var =~ ^GITHEAD_([0-9a-f]{40}|[0-9a-f]{64})$ ]] || continue
    pmc_sha="$(git rev-parse --verify --quiet "${BASH_REMATCH[1]}^{commit}" 2>/dev/null)" && parents+=("$pmc_sha")
  done
fi
declare -A at_head=()
for parent in "${parents[@]}"; do
  while IFS= read -r -d '' q; do
    # Same ordered filter as the candidates: `*` matches `/` in a case glob, so
    # deeper paths and non-bucket dirs (archive/, ledgers) are peeled off first.
    case "$q" in
      .planning/backlog/shipped/*/*|.planning/backlog/superseded/*/*|.planning/backlog/rejected/*/*) : ;;
      .planning/backlog/shipped/*.md|.planning/backlog/superseded/*.md|.planning/backlog/rejected/*.md) at_head["${q##*/}"]=1 ;;
      .planning/backlog/*/*) : ;;
      .planning/backlog/*.md) at_head["${q##*/}"]=1 ;;
    esac
  done < <(git ls-tree -r -z --name-only "$parent" -- .planning/backlog/)
done

new=()
for p in "${candidates[@]}"; do
  [ -n "${at_head[${p##*/}]:-}" ] || new+=("$p")
done
[ "${#new[@]}" -eq 0 ] && exit 0

if ! command -v python3 >/dev/null 2>&1 || ! python3 -c 'import yaml' >/dev/null 2>&1; then
  echo "pre-commit: python3+PyYAML not found — skipping backlog recurrence-link check." >&2
  exit 0
fi

# Validate the STAGED blob, never the working tree (TOCTOU), mirrored into a temp
# tree at its repo-relative path so messages report the real path.
STAGED_TREE="$(mktemp -d)" || exit 0
trap 'rm -rf "$STAGED_TREE"' EXIT
for p in "${new[@]}"; do
  mkdir -p "$STAGED_TREE/$(dirname "$p")"
  git show ":$p" > "$STAGED_TREE/$p" 2>/dev/null || {
    echo "pre-commit: cannot read staged blob for $p — blocking." >&2
    exit 1
  }
done

( cd "$STAGED_TREE" && python3 - "${new[@]}" <<'PY'
import os, re, sys, yaml

FENCE = re.compile(r"^\s*(```|~~~)")
HEADING = re.compile(r"^##\s+Recurrence\s*:?\s*$")
BRIEF = re.compile(r"(?:~/repos/[^\s`'\"()\[\],;]+/)?\.planning/backlog/(?:(?:shipped|superseded|rejected)/)?[^\s`'\"()\[\],;]+?\.md")
SEARCHED = re.compile(r"searched\s+\d+\s+briefs")
TERMS = re.compile(r"terms searched:\s*\S")
EXPLORE = re.compile(r"\b(?:no\s+)?Explore pass\b")
QUOTED = re.compile(r"\"[^\"]*\"|“[^”]*”")
NOT_A_DEFECT = "Not a defect — no causal invariant to match"
OPENERS = ("Shares the invariant", "No brief shares the invariant", "Not a defect")

def frontmatter(text):
    lines = text.lstrip("\ufeff").split("\n")
    if not lines or lines[0].rstrip("\r") != "---":
        return None, None
    for i in range(1, len(lines)):
        if lines[i].rstrip("\r") == "---":
            return "\n".join(l.rstrip("\r") for l in lines[1:i]), "\n".join(lines[i + 1:])
    return None, None

def recurrence_paragraphs(body):
    """Paragraphs of the first `## Recurrence` section outside code fences, each
    joined onto one line; None when there is no such section."""
    paras, cur, inside, found, fenced = [], [], False, False, False
    for line in body.split("\n"):
        line = line.rstrip("\r")
        if FENCE.match(line):
            fenced = not fenced
            continue
        if fenced: continue
        if re.match(r"^##\s", line):
            if inside: break
            inside = bool(HEADING.match(line)); found = found or inside
            continue
        if not inside: continue
        if line.strip(): cur.append(line.strip())
        elif cur: paras.append(" ".join(cur)); cur = []
    if cur: paras.append(" ".join(cur))
    return paras if found else None

violations = {}
def bad(p, msg): violations.setdefault(p, []).append(msg)

for p in sys.argv[1:]:
    text = open(p, encoding="utf-8", errors="replace").read()
    block, body = frontmatter(text)
    if block is None:
        bad(p, "no '---' frontmatter block, so recurs_with cannot be read"); continue
    try:
        fm = yaml.safe_load(block)
    except yaml.YAMLError:
        bad(p, "frontmatter is not valid YAML, so recurs_with cannot be read"); continue
    if not isinstance(fm, dict):
        bad(p, "frontmatter is not a mapping"); continue
    links = None
    if "recurs_with" not in fm:
        bad(p, "recurs_with: is missing — write matched brief paths, or [] when none matched")
    else:
        v = fm["recurs_with"]
        if v is None: v = []
        if not isinstance(v, list) or not all(isinstance(x, str) and x.strip() for x in v):
            bad(p, "recurs_with must be a YAML list of brief paths, or []")
        else:
            links = [x.strip() for x in v]
    paras = recurrence_paragraphs(body)
    if paras is None:
        bad(p, "no '## Recurrence' section (outside code fences)"); continue
    # A section may hold one R4 line per distinct mechanism (quality and triage clusters),
    # plus explanatory prose; each paragraph that opens with an R4 shape is checked alone.
    shaped = [x for x in paras if x.startswith(OPENERS)]
    if not shaped:
        bad(p, "the Recurrence section has no line opening with 'Shares the invariant', 'No brief shares the invariant' or 'Not a defect — no causal invariant to match'"); continue
    kinds = set()
    for line in shaped:
        if line.startswith("Not a defect"):
            if not line.startswith(NOT_A_DEFECT):
                bad(p, f"a not-a-defect line reads exactly '{NOT_A_DEFECT}.'")
            kinds.add("none"); continue
        kind = "match" if line.startswith("Shares the invariant") else "no-match"
        kinds.add(kind)
        record = QUOTED.sub("", line)   # the record never counts inside the quoted invariant
        for rx, what in ((SEARCHED, "'searched <N> briefs'"), (TERMS, "'terms searched: <terms>'"), (EXPLORE, "'Explore pass' or 'no Explore pass: <why>'")):
            if not rx.search(record): bad(p, f"a {kind} line does not record {what}")
        if kind == "match" and links is not None:
            linked = {os.path.basename(x) for x in links}
            spelled = record.split("cited, not same invariant:")[0]
            for b in sorted({os.path.basename(x) for x in BRIEF.findall(spelled)} - linked - {os.path.basename(p)}):
                bad(p, f"a match line names {b} but recurs_with does not")
    if links is not None:
        if "match" in kinds and not links:
            bad(p, "a 'Shares the invariant' line needs at least one recurs_with path")
        if "match" not in kinds and links:
            bad(p, "no line shares an invariant, so recurs_with must be []")
    if kinds & {"match", "no-match"}:
        tw = fm.get("trigger_when")
        ok = (isinstance(tw, str) and tw.strip()) or (isinstance(tw, list) and any(isinstance(x, str) and x.strip() for x in tw))
        if not ok:
            bad(p, "a brief that states an invariant needs trigger_when naming its defect class (recurrence-link.md R5)")

if violations:
    w = sys.stderr.write
    w("pre-commit: new backlog brief(s) lack a recorded recurrence-link search — blocking.\n")
    for p, msgs in violations.items():
        for m in msgs: w(f"  {p}: {m}\n")
    w("\n"
      "Every new brief records /dhx:capture's search for an earlier brief with the same\n"
      "failure mechanism. Run the search, then fix the brief and commit again:\n"
      "  read ~/repos/<skills-monorepo>/dhx/capture/references/recurrence-link.md (R1–R5) — no\n"
      "  need to invoke the capture skill. State the invariant from the brief's body,\n"
      "  search all four buckets, then write recurs_with: and one of:\n"
      "    Shares the invariant \"<s>\" with <path> (searched <N> briefs; terms searched: <t>; Explore pass)\n"
      "    No brief shares the invariant \"<s>\" (searched <N> briefs across open, shipped,\n"
      "      superseded, rejected; terms searched: <t>; no Explore pass: N ≤ 150, shortlist ≤ 8)\n"
      "    Not a defect — no causal invariant to match.\n"
      "  `git add` the brief and commit again.\n"
      "\n"
      "Only briefs new to every bucket in every parent are checked; moves of filed briefs are not.\n"
      "Escape hatch: git commit --no-verify\n")
    sys.exit(1)
sys.exit(0)
PY
)
