#!/usr/bin/env bash
# Fails if a system file holds a function that is not an entry point, the constructor or a port's implementation
# (docs/architecture/contracts-v2.md, section 6: a system file holds the assembly only; rules live in components).
#
# Usage: scripts/check-system-files.sh [<root>]      (root: a copy of the repository, default this one)
#
# Method: static, no build. For every contracts/src/systems/*.cairo, after removing comments and strings, each `fn`
# with a body must be one of:
#   * a function of an impl marked `#[abi(embed_v0)]` (an entry point, or an embedded ABI),
#   * a function marked `#[external(v0)]`, `#[constructor]` or `#[l1_handler]`,
#   * a function of an impl `of <Name>Port<ContractState>` (a port, local or remote).
# A function declared without a body (a trait's declaration) is not counted. A rule written inside an entry point's
# body is not seen: the review sees it.
#
# LEGACY lists the system files written before the rule, with the issue of #1178 that thins each. A listed file is
# not checked, and the check fails if a listed file passes, so the list only shrinks: remove its line in the pull
# request that thins it.
set -euo pipefail

root="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" && pwd)"

python3 -I - "$root" <<'PY'
import os
import re
import sys

LEGACY = {
    "arena.cairo": "the attack v2, #1190 (B6)",
    "avatar.cairo": "not yet planned",
    "challenge.cairo": "not yet planned",
    "collection.cairo": "unchanged by #1178",
    "economy.cairo": "unchanged by #1178",
    "matchmaker.cairo": "not yet planned",
    "rewards.cairo": "goes with the v1 rewards (#1178)",
    "setup.cairo": "Setup's logic into components, #1181 (A3)",
    "story.cairo": "not yet planned",
    "vault.cairo": "unchanged by #1178",
    "village.cairo": "the village v2, #1189 (B5)",
}
ENTRY_ATTRIBUTES = ("#[external(v0)]", "#[constructor]", "#[l1_handler]")
# Any visibility (`pub`, `pub(crate)`, `pub(super)`, ...) and the qualifiers Cairo puts before `fn`.
VISIBILITY = r"(?:pub\s*(?:\([^)]*\))?\s+)?"
IMPL = re.compile(VISIBILITY + r"impl\s")
FN = re.compile(VISIBILITY + r"(?:(?:const|extern|unsafe)\s+)*fn\s")
PORT_IMPL = re.compile(r"\bimpl\s+\w+\s+of\s+(?:\w+::)*\w+Port\s*<\s*ContractState\s*>")


def strip(text):
    """Comments and string literals removed, newlines kept (line numbers stay right)."""
    out = []
    i = 0
    n = len(text)
    while i < n:
        if text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text[i] == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
            i += 1
            out.append('""')
        elif text[i] == "'":
            i += 1
            while i < n and text[i] != "'":
                i += 2 if text[i] == "\\" else 1
            i += 1
            out.append("''")
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def offenders(text):
    lines = strip(text).split("\n")
    bad = []
    depth = 0
    impls = []  # (depth before the impl's brace, allowed)
    attributes = []
    for number, line in enumerate(lines, 1):
        code = line.strip()
        if code.startswith("#["):
            attributes.append(code)
        elif IMPL.match(code) and "{" in code:
            allowed = any("abi(embed_v0)" in a for a in attributes) or bool(PORT_IMPL.search(code))
            impls.append((depth, allowed))
        elif FN.match(code) and has_body(lines, number - 1):
            in_allowed_impl = bool(impls) and impls[-1][1]
            entry = any(a.replace(" ", "") in ENTRY_ATTRIBUTES for a in attributes)
            if not (in_allowed_impl or entry):
                bad.append((number, "fn " + re.search(r"\bfn\s+(\w+)", code).group(1)))
        if code and not code.startswith("#["):
            attributes = []
        depth += line.count("{") - line.count("}")
        while impls and depth <= impls[-1][0]:
            impls.pop()
    return bad


def has_body(lines, start):
    """A `fn` has a body when a `{` comes before a `;` (its signature may span lines)."""
    for line in lines[start:start + 20]:
        for char in line:
            if char == "{":
                return True
            if char == ";":
                return False
    return False


root = sys.argv[1]
directory = os.path.join(root, "contracts", "src", "systems")
if not os.path.isdir(directory):
    print(f"check-system-files.sh: no {directory}", file=sys.stderr)
    sys.exit(1)
failed = False
for name in sorted(os.listdir(directory)):
    if not name.endswith(".cairo"):
        continue
    with open(os.path.join(directory, name)) as f:
        bad = offenders(f.read())
    if name in LEGACY:
        if not bad:
            print(f"check-system-files.sh: {name} passes now; remove it from LEGACY", file=sys.stderr)
            failed = True
        continue
    for number, code in bad:
        print(
            f"contracts/src/systems/{name}:{number}: `{code}` is not an entry point, the constructor or a port;"
            " move it into a component",
            file=sys.stderr,
        )
        failed = True
for name in sorted(LEGACY):
    if not os.path.isfile(os.path.join(directory, name)):
        print(f"check-system-files.sh: {name} is in LEGACY but not in contracts/src/systems; remove it", file=sys.stderr)
        failed = True
if failed:
    sys.exit(1)
print("check-system-files.sh: every system file holds entry points, constructors and ports only (legacy files apart)")
PY
