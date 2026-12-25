#!/usr/bin/env python3
"""Parse an MT4 Strategy Tester HTML report into aggregate JSON.

MT4 reports are HTML tables (often UTF-16). Extracts the headline
fields and fails loudly if the initial deposit does not match the
expected value, so a silently-ignored deposit setting cannot pass
as a valid 10,000-deposit result.
"""
import argparse
import json
import re
import sys
from pathlib import Path

FIELDS = {
    "symbol": r"Symbol</td>\s*<td[^>]*>([^<]+)</td>",
    "period": r"Period</td>\s*<td[^>]*>([^<]+)</td>",
    "model": r"Model</td>\s*<td[^>]*>([^<]+)</td>",
    "initial_deposit": r"Initial deposit</td>\s*<td[^>]*>([\d\s.,]+)</td>",
    "spread": r"Spread</td>\s*<td[^>]*>([^<]+)</td>",
    "modelling_quality": r"Modelling quality</td>\s*<td[^>]*>([\d.,]+)%</td>",
    "mismatched_charts_errors":
        r"Mismatched charts errors</td>\s*<td[^>]*>(\d+)</td>",
    "bars_in_test": r"Bars in test</td>\s*<td[^>]*>(\d+)</td>",
    "ticks_modelled": r"Ticks modelled</td>\s*<td[^>]*>(\d+)</td>",
    "total_net_profit": r"Total net profit</td>\s*<td[^>]*>(-?[\d\s.,]+)</td>",
    "gross_profit": r"Gross profit</td>\s*<td[^>]*>([\d\s.,]+)</td>",
    "gross_loss": r"Gross loss</td>\s*<td[^>]*>(-?[\d\s.,]+)</td>",
    "profit_factor": r"Profit factor</td>\s*<td[^>]*>([\d.,]+)</td>",
    "expected_payoff": r"Expected payoff</td>\s*<td[^>]*>(-?[\d.,]+)</td>",
    "absolute_drawdown": r"Absolute drawdown</td>\s*<td[^>]*>([\d\s.,]+)</td>",
    "maximal_drawdown":
        r"Maximal drawdown</td>\s*<td[^>]*>([\d\s.,]+)\s*\(([\d.,]+)%\)</td>",
    "relative_drawdown":
        r"Relative drawdown</td>\s*<td[^>]*>([\d.,]+)%\s*\(([\d\s.,]+)\)</td>",
    "total_trades": r"Total trades</td>\s*<td[^>]*>(\d+)</td>",
    "short_positions":
        r"Short positions \(won %\)</td>\s*<td[^>]*>(\d+)\s*\(([\d.,]+)%\)</td>",
    "long_positions":
        r"Long positions \(won %\)</td>\s*<td[^>]*>(\d+)\s*\(([\d.,]+)%\)</td>",
    "profit_trades":
        r"Profit trades \(% of total\)</td>\s*<td[^>]*>(\d+)\s*\(([\d.,]+)%\)</td>",
    "loss_trades":
        r"Loss trades \(% of total\)</td>\s*<td[^>]*>(\d+)\s*\(([\d.,]+)%\)</td>",
}


def read_report(path: Path) -> str:
    raw = path.read_bytes()
    for enc in ("utf-16", "utf-8-sig", "cp1252"):
        try:
            text = raw.decode(enc)
        except UnicodeDecodeError:
            continue
        if "Initial deposit" in text:
            return text
    return raw.decode("cp1252", errors="replace")


def num(text: str) -> float:
    return float(text.replace("\xa0", "").replace(" ", "").replace(",", ""))


def parse(text: str) -> dict:
    out = {}
    for key, pattern in FIELDS.items():
        m = re.search(pattern, text, re.I | re.S)
        if not m:
            continue
        groups = [g.strip() for g in m.groups()]
        if key in ("symbol", "period", "model", "spread"):
            out[key] = groups[0]
        elif len(groups) == 1:
            out[key] = num(groups[0])
        else:
            out[key] = [num(g) for g in groups]
    if "initial_deposit" in out and "total_net_profit" in out:
        out["final_balance"] = round(
            out["initial_deposit"] + out["total_net_profit"], 2)
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--report", required=True)
    ap.add_argument("--expect-deposit", type=float, default=10000)
    args = ap.parse_args()

    path = Path(args.report)
    if not path.exists():
        print(f"ERROR: report not found: {path}", file=sys.stderr)
        return 1
    result = parse(read_report(path))
    if "initial_deposit" not in result:
        print("ERROR: could not parse initial deposit from report",
              file=sys.stderr)
        return 1
    print("MT4_RESULT " + json.dumps(result, sort_keys=True))
    if abs(result["initial_deposit"] - args.expect_deposit) > 0.01:
        print(f"ERROR: initial deposit {result['initial_deposit']} "
              f"!= expected {args.expect_deposit}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
