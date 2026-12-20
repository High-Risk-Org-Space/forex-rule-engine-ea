#!/usr/bin/env python3
"""Per-pair median rollover swap (points/lot/night), auto-applied.

Medians across big brokers, snapshot 2026-06..12 (see
docs/backtest-and-secrets.md). Swap drifts with rate differentials;
override per run with numeric swap_long_points/swap_short_points.
Unknown pair -> 0/0 with a warning (never silently reuse EURUSD).
"""
import sys

# symbol: (long_points, short_points)
MEDIANS = {
    "EURUSD": (-7.30, 1.40),
    "GBPUSD": (-4.30, -1.82),
    "AUDUSD": (0.20, -2.80),
    "NZDUSD": (-3.54, 0.34),
    "USDCAD": (3.03, -10.47),
    "USDCHF": (5.42, -12.08),
    # USD medians +9.45/-18.40 converted at ~155 JPY/USD
    # (1 point/lot = 100 JPY ~ 0.645 USD); MT5 converts points at
    # the live rate, so this stays approximately right as price moves.
    "USDJPY": (14.6, -28.5),
    # 100oz contract, 0.01 point = $1/lot: points == USD.
    "XAUUSD": (-42.50, 20.75),
}

if __name__ == "__main__":
    symbol = sys.argv[1].upper()
    long_in, short_in = sys.argv[2], sys.argv[3]
    med_long, med_short = MEDIANS.get(symbol, (0.0, 0.0))
    if symbol not in MEDIANS:
        print(f"WARN: no swap median for {symbol}, using 0/0 "
              f"(override with numeric inputs)", file=sys.stderr)
    long_v = med_long if long_in == "auto" else float(long_in)
    short_v = med_short if short_in == "auto" else float(short_in)
    print(f"swap {symbol}: long={long_v} short={short_v} points/lot/night")
    print(f"SWAP_LONG={long_v}")
    print(f"SWAP_SHORT={short_v}")
