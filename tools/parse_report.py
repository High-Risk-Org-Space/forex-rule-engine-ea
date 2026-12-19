#!/usr/bin/env python3
"""Parse an MT5 tester report (HTML or XML) and print aggregate metrics only.

Never prints the trade list. Safe for secret-condition runs: the output is
summary statistics, and the report file itself stays on the runner.
"""
import re
import sys
from pathlib import Path

FIELDS = [
    ("Total Net Profit", r"Total Net Profit"),
    ("Gross Profit", r"Gross Profit"),
    ("Gross Loss", r"Gross Loss"),
    ("Profit Factor", r"Profit Factor"),
    ("Expected Payoff", r"Expected Payoff"),
    ("Balance Drawdown Maximal", r"Balance Drawdown Maximal"),
    ("Equity Drawdown Maximal", r"Equity Drawdown Maximal"),
    ("Total Trades", r"Total Trades"),
    ("Profit Trades (% of total)", r"Profit Trades \(% of total\)"),
    ("Loss Trades (% of total)", r"Loss Trades \(% of total\)"),
    ("Largest Profit Trade", r"Largest profit trade"),
    ("Largest Loss Trade", r"Largest loss trade"),
    ("Maximum Consecutive Losses", r"Maximum consecutive losses"),
    ("Sharpe Ratio", r"Sharpe Ratio"),
    ("Recovery Factor", r"Recovery Factor"),
    ("Final Balance", r"(?:Final )?Balance"),
]


def clean(text: str) -> str:
    text = re.sub(r"<[^>]+>", " ", text)
    text = text.replace("&nbsp;", " ").replace("\xa0", " ")
    return re.sub(r"\s+", " ", text)


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: parse_report.py <report.htm|report.xml>", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    if not path.exists():
        print(f"ERROR: report not found: {path}", file=sys.stderr)
        return 1
    raw = path.read_bytes()
    for enc in ("utf-16", "utf-8", "cp1252"):
        try:
            text = raw.decode(enc)
            break
        except UnicodeDecodeError:
            continue
    else:
        text = raw.decode("utf-8", errors="replace")
    flat = clean(text)

    found = {}
    for label, pattern in FIELDS:
        m = re.search(pattern + r"\s*:?\s*(-?[\d\s]+(?:\.\d+)?(?:\s*\([\d.]+%\))?)", flat, re.I)
        if m:
            found[label] = m.group(1).strip()
    if not found:
        print("ERROR: no aggregate metrics found in report", file=sys.stderr)
        return 1
    print("=== Backtest aggregate (trade list withheld) ===")
    for label, _ in FIELDS:
        if label in found:
            print(f"{label}: {found[label]}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
