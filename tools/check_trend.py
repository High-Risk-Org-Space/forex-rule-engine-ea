#!/usr/bin/env python3
"""Check supplied trend windows against actual price path.

Reads bars.csv (epoch_sec,open,high,low,close,vol,spread; server time)
and conditions.txt (BULLISH_WINDOWS/BEARISH_WINDOWS). Prints aggregates
only: no dates, no window values.
"""
import csv
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path


def parse_windows(text):
    out = []
    for seg in text.split(","):
        seg = seg.strip()
        if not seg:
            continue
        if ".." in seg:
            a, b = seg.split("..")
        else:
            a = b = seg
        start = int(datetime.strptime(a.strip(), "%Y-%m-%d")
                    .replace(tzinfo=timezone.utc).timestamp())
        end = int(datetime.strptime(b.strip(), "%Y-%m-%d")
                  .replace(tzinfo=timezone.utc).timestamp()) + 86400
        out.append((start, end))
    return out


def main():
    bars_path, cond_path = sys.argv[1], sys.argv[2]
    bars = []
    with open(bars_path, newline="") as f:
        for row in csv.reader(f):
            bars.append((int(row[0]), float(row[4])))  # epoch, close
    bars.sort()
    cond = {}
    for line in Path(cond_path).read_text().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            cond[k.strip()] = v.strip()

    for key, sign, label in (("BULLISH_WINDOWS", 1, "bullish"),
                             ("BEARISH_WINDOWS", -1, "bearish")):
        if key not in cond:
            continue
        returns, correct, in_profit, mfe, mae = [], 0, [], [], []
        for start, end in parse_windows(cond[key]):
            seg = [c for t, c in bars if start <= t < end]
            if len(seg) < 2:
                continue
            ret = sign * (seg[-1] / seg[0] - 1.0) * 100.0
            returns.append(ret)
            correct += ret > 0
            in_profit.append(
                sum(1 for c in seg if sign * (c - seg[0]) > 0) / len(seg) * 100)
            mfe.append(sign * (max(seg) / seg[0] - 1.0) * 100 if sign > 0
                       else sign * (min(seg) / seg[0] - 1.0) * 100)
            mae.append(sign * (min(seg) / seg[0] - 1.0) * 100 if sign > 0
                       else sign * (max(seg) / seg[0] - 1.0) * 100)
        if not returns:
            print(f"TRENDCHECK {label}: no windows inside test period")
            continue
        bh = 1.0
        for r in returns:
            bh *= 1.0 + r / 100.0
        print(f"TRENDCHECK {label}: windows={len(returns)} "
              f"directionCorrect={correct}/{len(returns)} "
              f"medianReturn={statistics.median(returns):.2f}% "
              f"buyHoldCompounded={(bh - 1) * 100:.2f}% "
              f"medianTimeInProfit={statistics.median(in_profit):.0f}% "
              f"medianMFE={statistics.median(mfe):.2f}% "
              f"medianMAE={statistics.median(mae):.2f}%")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
