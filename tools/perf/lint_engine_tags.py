#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Check that every engine behaviour the fake world fakes names the contract it follows.

The functional suite runs the real mod over `tools/conservation/game_world.lua`, a fake world. A green
suite is only worth what that world's story is worth, and the engine contracts
(`ai-tools/engine-contracts`) are what check the story against the installed game. This lint is the
link between the two: each faked behaviour carries a tag, and the tag has to name a contract that exists.

    -- engine: <contract id>[, <id>]       the fake follows a fact a contract checks
    -- engine: differs (<id>): <how>       known NOT to be the game; the contract says what the game does
    -- engine: unchecked: <what>           assumed, no contract reads it yet

Rules, each a failure:
  * every `raise("<event>")` in the file is covered by a tag: in the comment block right above the
    top-level statement that holds it, or inside that statement above the raise;
  * every id a tag names is a contract of check_engine_contracts.py.

It also lists the `differs` and `unchecked` tags. They do not fail: they are the fake world's known
gaps, and the list is what to read before trusting a green test that leans on one.

    python lint_engine_tags.py [file ...]     # default: tools/conservation/game_world.lua

Limits: a tag covers every raise below it in the same top-level statement, so one tag at the top of
a long function covers all of it. Statements are found by indentation (a line at column 0 starts one).
"""

import io
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, os.pardir, os.pardir))
DEFAULT = [os.path.join(REPO, "tools", "conservation", "game_world.lua")]
CONTRACTS_DIR = os.path.abspath(os.path.join(REPO, os.pardir, "ai-tools", "engine-contracts"))

TAG = re.compile(r"^\s*--\s*engine:\s*(.*)$")
DIFFERS = re.compile(r"^differs\s*\(([^)]*)\)\s*:")
RAISE = re.compile(r'(?<![\w.])raise\(\s*"([A-Za-z_]\w*)"')


def contract_ids():
    sys.path.insert(0, CONTRACTS_DIR)
    try:
        import check_engine_contracts
    except ImportError as problem:
        sys.exit("cannot load the engine contracts from %s: %s" % (CONTRACTS_DIR, problem))
    return {contract.ident for contract in check_engine_contracts.CONTRACTS}


def parse_tag(text):
    """(kind, ids, note) for the text after `engine:`."""
    differs = DIFFERS.match(text)
    if differs:
        ids = [part.strip() for part in differs.group(1).split(",") if part.strip()]
        return "differs", ids, text[differs.end():].strip()
    if text.startswith("unchecked:"):
        return "unchecked", [], text[len("unchecked:"):].strip()
    return "contract", [part.strip() for part in text.split(",") if part.strip()], ""


def statement_start(lines, index):
    """The line where the top-level statement holding lines[index] begins."""
    for j in range(index, -1, -1):
        line = lines[j]
        if line and not line[0].isspace() and not line.startswith("--"):
            return j
    return 0


def covering_tags(lines, index, tags):
    """Tags in the comment block above the statement holding lines[index], or inside it above the raise."""
    start = statement_start(lines, index)
    above = start - 1
    while above >= 0 and lines[above].lstrip().startswith("--"):
        above -= 1
    return [tag for line_no, tag in tags if above < line_no <= index]


def lint(path, known):
    name = os.path.basename(path)
    with io.open(path, encoding="utf-8") as handle:
        lines = handle.read().split("\n")
    tags, problems, gaps = [], [], []
    for number, line in enumerate(lines):
        match = TAG.search(line)
        if not match:
            continue
        kind, ids, note = parse_tag(match.group(1).strip())
        follow = number + 1
        while follow < len(lines) and lines[follow].lstrip().startswith("--") and not TAG.search(lines[follow]):
            note += " " + lines[follow].lstrip()[2:].strip()
            follow += 1
        tags.append((number, kind))
        for ident in ids:
            if ident not in known:
                problems.append("%s:%d: no engine contract named '%s'" % (name, number + 1, ident))
        if kind == "contract" and not ids:
            problems.append("%s:%d: an engine tag that names nothing" % (name, number + 1))
        if kind != "contract":
            gaps.append((kind, number + 1, ", ".join(ids), note))
    raised = 0
    for number, line in enumerate(lines):
        stripped = line.lstrip()
        if stripped.startswith("--") or stripped.startswith("function raise("):
            continue
        for event in RAISE.findall(line):
            raised += 1
            if not covering_tags(lines, number, tags):
                problems.append("%s:%d: raises %s with no engine tag above it" % (name, number + 1, event))
    return problems, gaps, raised, len(tags)


def main(argv):
    paths = argv or DEFAULT
    known = contract_ids()
    failed = False
    for path in paths:
        problems, gaps, raised, tagged = lint(path, known)
        try:
            name = os.path.relpath(path, REPO)
        except ValueError:  # another drive
            name = path
        print("%s: %d engine tags, %d event raises" % (name, tagged, raised))
        for problem in problems:
            print("  FAIL " + problem)
        for kind, line_no, ids, note in gaps:
            print("  %-9s line %d%s: %s" % (kind, line_no, ids and " (" + ids + ")" or "", note))
        failed = failed or bool(problems)
    print("")
    print(failed and "FAILED: a faked engine behaviour names no contract, or names one that does not exist."
          or "Every faked engine event is tagged, and every tag names a real contract.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
