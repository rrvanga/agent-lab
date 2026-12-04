#!/usr/bin/env python3
"""Guard GO_RATES parity; run: python3 scripts/check-go-rates-parity.py."""
import ast
import difflib
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    ROOT / "scripts" / "morning_context.py",
    ROOT / "scripts" / "token_usage_report.py",
)
BLOCK_RE = re.compile(r"^GO_RATES\s*=\s*\{(.*?)^\}", re.MULTILINE | re.DOTALL)
ROW_RE = re.compile(
    r"""^\s*['"]([^'"]+)['"]\s*:\s*(\([^)]*\))\s*,?\s*(?:#.*)?$"""
)
MAX_DIFF_LINES = 30


def read_block(path):
    """Raw GO_RATES block text: 'GO_RATES = {' through the matching closing '}'."""
    source = path.read_text(encoding="utf-8")
    block = BLOCK_RE.search(source)
    if block is None:
        raise ValueError("no parseable GO_RATES block")
    return block.group(0)


def parse_rates(path):
    source = path.read_text(encoding="utf-8")
    block = BLOCK_RE.search(source)
    if block is None:
        raise ValueError("no parseable GO_RATES block")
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


def main():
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
        diff = list(
            difflib.unified_diff(
                block_a.splitlines(),
                block_b.splitlines(),
                fromfile=FILES[0].name,
                tofile=FILES[1].name,
                lineterm="",
            )
        )
        for line in diff[:MAX_DIFF_LINES]:
            print(line)
        if len(diff) > MAX_DIFF_LINES:
            print(f"... {len(diff) - MAX_DIFF_LINES} more diff line(s) omitted")
        return 1
    print(f"PARITY OK: {len(rates_a)} rate rows identical in both meters")
    print("GO_RATES blocks byte-identical")
    return 0


if __name__ == "__main__":
    sys.exit(main())
