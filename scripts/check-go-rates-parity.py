#!/usr/bin/env python3
"""Guard GO_RATES parity; run: python3 scripts/check-go-rates-parity.py.

Compares the repo copies (scripts/morning_context.py,
scripts/token_usage_report.py) for byte-identical GO_RATES blocks, and --
when present -- the deployed copies cron actually runs
(~/.hermes/scripts/morning_context.py and
~/.hermes/scripts/token_usage_report.py), requiring every GO_RATES block
to be byte-identical.

If the deployed pair is absent (fresh clone / another machine) the check
prints a SKIP line and does not fail; pass --require-deployed to make
absence fatal (exit 2), for cron use where the deployed pair must exist.

A file containing more than one ``GO_RATES = {`` assignment is fatal
(exit 2): Python would silently use the last one while a first-match
search would validate a dead table.

Exit codes: 0 = all checks green, 1 = divergence, 2 = parse/usage error.
"""
import argparse
import ast
import difflib
from pathlib import Path
import os
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    ROOT / "scripts" / "morning_context.py",
    ROOT / "scripts" / "token_usage_report.py",
)
DEPLOYED_FILES = (
    Path(os.path.expanduser('~/.hermes/scripts/morning_context.py')),
    Path(os.path.expanduser('~/.hermes/scripts/token_usage_report.py')),
)
# Column-0 "}" invariant: BLOCK_RE uses "^GO_RATES\\s*=\\s*\\{(.*?)^\\}" with
# MULTILINE | DOTALL, so the closing brace must be at column 0. A violation
# (indented "}") makes the block unparseable and fails loud (exit 2), not open.
BLOCK_RE = re.compile(r"^GO_RATES\s*=\s*\{(.*?)^\}", re.MULTILINE | re.DOTALL)
ROW_RE = re.compile(
    r"""^\s*['"]([^'"]+)['"]\s*:\s*(\([^)]*\))\s*,?\s*(?:#.*)?$"""
)
MAX_DIFF_LINES = 30


def _single_block(source, path):
    """The sole GO_RATES block match in source; multiple definitions are fatal."""
    matches = list(BLOCK_RE.finditer(source))
    if len(matches) > 1:
        raise ValueError(
            f"multiple GO_RATES definitions in {path} ({len(matches)} found); "
            "expected exactly one GO_RATES = { assignment"
        )
    if not matches:
        raise ValueError("no parseable GO_RATES block")
    return matches[0]


def print_capped_diff(block_a, block_b, fromfile, tofile):
    diff = list(
        difflib.unified_diff(
            block_a.splitlines(),
            block_b.splitlines(),
            fromfile=fromfile,
            tofile=tofile,
            lineterm="",
        )
    )
    for line in diff[:MAX_DIFF_LINES]:
        print(line)
    if len(diff) > MAX_DIFF_LINES:
        print(f"... {len(diff) - MAX_DIFF_LINES} more diff line(s) omitted")


def read_block(path):
    """Raw GO_RATES block text: 'GO_RATES = {' through the matching closing '}'."""
    source = path.read_text(encoding="utf-8")
    return _single_block(source, path).group(0)


def parse_rates(path):
    source = path.read_text(encoding="utf-8")
    block = _single_block(source, path)
    rates = {}
    for line in block.group(1).splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = ROW_RE.match(line)
        if match is None:
            raise ValueError(f"unparseable GO_RATES row: {line}")
        model, literal = match.groups()
        values = ast.literal_eval(literal)
        if (
            not isinstance(values, tuple)
            or len(values) != 4
            or any(type(value) not in (int, float) for value in values)
        ):
            raise ValueError(f"invalid rate tuple for {model}: {literal}")
        if model in rates:
            raise ValueError(f"duplicate GO_RATES row: {model}")
        rates[model] = tuple(float(value) for value in values)
    if not rates:
        raise ValueError("no parseable GO_RATES block")
    return rates


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Guard GO_RATES parity between repo and deployed meters."
    )
    parser.add_argument(
        "--require-deployed",
        action="store_true",
        help=(
            "make absence of the deployed meters fatal (exit 2) instead of "
            "printing a SKIP line; for cron use where they must exist"
        ),
    )
    args = parser.parse_args(argv)

    tables = []
    for path in FILES:
        try:
            tables.append(parse_rates(path))
        except (OSError, ValueError, SyntaxError) as exc:
            print(f"ERROR {path.name}: {exc}")
            return 2
    rates_a, rates_b = tables
    problems = 0
    for model in sorted(rates_a.keys() | rates_b.keys()):
        if model not in rates_a:
            print(f"MISSING {model}: only in {FILES[1].name}")
            problems += 1
        elif model not in rates_b:
            print(f"MISSING {model}: only in {FILES[0].name}")
            problems += 1
        elif rates_a[model] != rates_b[model]:
            print(
                f"DIFF {model}: {FILES[0].name}={rates_a[model]} "
                f"{FILES[1].name}={rates_b[model]}"
            )
            problems += 1
    if problems:
        print(f"PARITY FAIL: {problems} difference(s)")
        return 1
    try:
        block_a, block_b = (read_block(path) for path in FILES)
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}")
        return 2
    if block_a != block_b:
        print(
            f"BLOCK TEXT DIFFERS: {FILES[0].name} and {FILES[1].name} "
            "GO_RATES blocks are not byte-identical"
        )
        print_capped_diff(block_a, block_b, FILES[0].name, FILES[1].name)
        return 1
    print(f"PARITY OK: {len(rates_a)} rate rows identical in both meters")
    print("GO_RATES blocks byte-identical")

    if not all(path.exists() for path in DEPLOYED_FILES):
        print("SKIP: deployed meters not found at ~/.hermes/scripts (repo-only check)")
        return 2 if args.require_deployed else 0
    try:
        deployed_blocks = [read_block(path) for path in DEPLOYED_FILES]
        for path in DEPLOYED_FILES:
            parse_rates(path)
    except (OSError, ValueError, SyntaxError) as exc:
        print(f"ERROR deployed GO_RATES: {exc}")
        return 2
    deployed_a, deployed_b = deployed_blocks
    if deployed_a != deployed_b:
        print(
            f"DEPLOYED PARITY FAIL: deployed GO_RATES blocks differ "
            f"({DEPLOYED_FILES[0]} vs {DEPLOYED_FILES[1]})"
        )
        print_capped_diff(
            deployed_a,
            deployed_b,
            f"deployed:{DEPLOYED_FILES[0]}",
            f"deployed:{DEPLOYED_FILES[1]}",
        )
        return 1
    if deployed_a != block_a:
        print(
            f"DEPLOYED PARITY FAIL: deployed GO_RATES differs from repo "
            f"GO_RATES ({DEPLOYED_FILES[0]} vs {FILES[0]})"
        )
        print_capped_diff(
            block_a,
            deployed_a,
            f"repo:{FILES[0]}",
            f"deployed:{DEPLOYED_FILES[0]}",
        )
        return 1
    print(
        f"DEPLOYED PARITY OK: repo and deployed GO_RATES identical "
        f"({len(rates_a)} rows)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
