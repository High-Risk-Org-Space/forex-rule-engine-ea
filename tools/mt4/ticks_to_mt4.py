#!/usr/bin/env python3
"""Convert Dukascopy ticks.csv to MT4 history files.

Input: the ticks.csv written by tools/fetch_dukascopy.py
(epoch_ms,bid,ask,bid_vol,ask_vol; epoch_ms already broker server time).

Outputs in --out:
  <SYMBOL><period>.hst   version-401 history for M1/M5/M15/M30/H1/H4/D1
                         (bid OHLC, tick volume, median spread points)
  <SYMBOL><period>_0.fxt optional (--fxt) every-tick file, version 405,
                         real bid ticks with running bar OHLC
  meta.json              tick count, range, median spread points, bars

MT4 stores bid bars only; the tester adds one fixed spread for ask.
The median Dukascopy spread is reported so the workflow can pass it as
TestSpread instead of silently using a live/weekend spread.

HST v401: 148-byte header, then 60-byte records
  <q dddd q i q  = time(sec), open, high, low, close,
                    tick_volume, spread(points), real_volume
FXT v405: 728-byte header (offsets per EA31337/MT-Formats and go-duka),
then 56-byte tick records
  <Q dddd Q I I  = bar_time(sec), open, high, low, close (running bar),
                    volume, tick_time(sec), launch_expert_flag
"""
import argparse
import json
import statistics
import struct
import sys
from pathlib import Path

PERIODS = [1, 5, 15, 30, 60, 240, 1440]
HST_HEADER = struct.Struct("<i64s12siiii52s")
HST_RECORD = struct.Struct("<qddddqiq")
FXT_TICK = struct.Struct("<QddddQII")
FXT_HEADER_SIZE = 728


def digits_for(symbol: str) -> int:
    return 3 if symbol.endswith("JPY") or symbol in ("XAUUSD", "XAGUSD") else 5


def read_ticks(path: Path):
    ticks = []
    for line in path.read_text().splitlines():
        parts = line.split(",")
        if len(parts) < 3:
            continue
        ms, bid, ask = int(parts[0]), float(parts[1]), float(parts[2])
        if bid <= 0 or ask < bid:
            continue
        ticks.append((ms, bid, ask))
    ticks.sort()
    if not ticks:
        raise SystemExit("ERROR: no ticks in input")
    return ticks


def read_bars(path: Path):
    """bars.csv from fetch_dukascopy --candles-only / fetch_bars_alt:
    epoch_sec,open,high,low,close,tick_volume,spread_points (server time).

    Sanitised for MT4's HistoryBase bar filter, which rejects files
    containing invalid bars: duplicate timestamps collapse (last wins),
    high/low are widened to include open/close (feed rounding can put
    them a point outside), volume is at least 1, spread at least 0.
    """
    by_sec = {}
    for line in path.read_text().splitlines():
        parts = line.split(",")
        if len(parts) < 7:
            continue
        sec, o, h, lo, c = int(parts[0]), *(float(x) for x in parts[1:5])
        vol, spread = int(float(parts[5])), int(float(parts[6]))
        if min(o, h, lo, c) <= 0:
            continue
        h = max(h, o, c)
        lo = min(lo, o, c)
        by_sec[sec] = (sec, o, h, lo, c, max(vol, 1), max(spread, 0))
    bars = [by_sec[sec] for sec in sorted(by_sec)]
    if not bars:
        raise SystemExit("ERROR: no bars in input")
    return bars


def aggregate_bars(m1_bars, period_min):
    span = period_min * 60
    agg = {}
    for sec, o, h, lo, c, vol, spread in m1_bars:
        start = sec - (sec % span)
        bar = agg.get(start)
        if bar is None:
            agg[start] = [o, h, lo, c, vol, [spread]]
        else:
            bar[1] = max(bar[1], h)
            bar[2] = min(bar[2], lo)
            bar[3] = c
            bar[4] += vol
            bar[5].append(spread)
    return [(start, o, h, lo, c, vol, int(statistics.median(spreads)))
            for start, (o, h, lo, c, vol, spreads) in sorted(agg.items())]


def build_bars(ticks, period_min, point):
    span = period_min * 60
    bars = {}
    for ms, bid, ask in ticks:
        sec = ms // 1000
        start = sec - (sec % span)
        spread = round((ask - bid) / point)
        bar = bars.get(start)
        if bar is None:
            bars[start] = [bid, bid, bid, bid, 1, [spread]]
        else:
            bar[1] = max(bar[1], bid)
            bar[2] = min(bar[2], bid)
            bar[3] = bid
            bar[4] += 1
            bar[5].append(spread)
    out = []
    for start in sorted(bars):
        o, h, lo, c, vol, spreads = bars[start]
        out.append((start, o, h, lo, c, vol,
                    int(statistics.median(spreads))))
    return out


def write_hst(path: Path, symbol: str, period: int, digits: int, bars):
    # Header: version, copyright[64], symbol[12], period, digits,
    # timesign, last_sync, unused[13] = 148 bytes. Terminal-written
    # files carry real timesign/last_sync values; some third-party
    # writers zero them. Run #6's tester never started and the log
    # that would say whether HistoryBase rejected the files was
    # garbled, so match the terminal: timesign = last_sync = last
    # bar time (in the past, never a future sync claim).
    if not bars:
        raise SystemExit(f"ERROR: no bars for {symbol}{period}.hst")
    times = [b[0] for b in bars]
    if times != sorted(set(times)):
        raise SystemExit(
            f"ERROR: {symbol}{period} bar times not strictly increasing")
    last_bar = times[-1]
    with path.open("wb") as f:
        f.write(HST_HEADER.pack(
            401, b"(C)opyright 2003, MetaQuotes Software Corp.",
            symbol.encode(), period, digits, last_bar, last_bar, b""))
        for start, o, h, lo, c, vol, spread in bars:
            f.write(HST_RECORD.pack(start, o, h, lo, c, vol, spread, 0))
    return len(bars)


def _put(buf: bytearray, offset: int, fmt: str, *values):
    struct.pack_into(fmt, buf, offset, *values)


def _put_str(buf: bytearray, offset: int, size: int, text: str):
    raw = text.encode()[:size - 1]
    buf[offset:offset + len(raw)] = raw


def write_fxt(path: Path, symbol: str, period: int, digits: int,
              ticks, spread_points: int, server: str = ""):
    """Experimental real-tick FXT. Header field offsets follow the
    community-documented v405 layout; MT4 regenerates FXT on Start, so
    the workflow marks this file read-only (Tickstory-style)."""
    point = 10 ** -digits
    span = period * 60
    records = []
    bar_start = None
    o = h = lo = c = 0.0
    vol = 0
    bar_count = 0
    first_bar = None
    for ms, bid, _ask in ticks:
        sec = ms // 1000
        start = sec - (sec % span)
        if start != bar_start:
            bar_start = start
            o = h = lo = c = bid
            vol = 0
            bar_count += 1
            if first_bar is None:
                first_bar = start
        h = max(h, bid)
        lo = min(lo, bid)
        c = bid
        vol += 1
        records.append(FXT_TICK.pack(bar_start, o, h, lo, c, vol, sec, 1))
    last_bar = bar_start

    buf = bytearray(FXT_HEADER_SIZE)
    _put(buf, 0, "<I", 405)
    _put_str(buf, 4, 64, "(C)opyright 2001-2026, MetaQuotes Software Corp.")
    _put_str(buf, 68, 128, server)
    _put_str(buf, 196, 12, symbol)
    _put(buf, 208, "<I", period)
    _put(buf, 212, "<I", 0)               # model: every tick
    _put(buf, 216, "<I", bar_count)
    _put(buf, 220, "<I", first_bar)
    _put(buf, 224, "<I", last_bar)
    _put(buf, 228, "<I", len(records))    # total ticks
    _put(buf, 232, "<d", 99.9)            # modelling quality
    _put_str(buf, 240, 12, symbol[:3])
    _put(buf, 252, "<I", spread_points)
    _put(buf, 256, "<I", digits)
    _put(buf, 264, "<d", point)
    _put(buf, 272, "<I", 1)               # min lot, centi-lots
    _put(buf, 276, "<I", 5000)            # max lot, centi-lots
    _put(buf, 280, "<I", 1)               # lot step, centi-lots
    _put(buf, 284, "<I", 0)               # stops level
    _put(buf, 288, "<I", 1)               # GTC pendings
    _put(buf, 296, "<d", 100000.0)        # contract size
    _put(buf, 304, "<d", 1.0)             # tick value (USD per point/lot)
    _put(buf, 312, "<d", point)           # tick size
    _put(buf, 320, "<I", 0)               # profit calc: forex
    _put(buf, 324, "<I", 1)               # swap enabled
    _put(buf, 328, "<i", 0)               # swap calc: points
    _put(buf, 336, "<d", 0.0)             # swap long (set by server if known)
    _put(buf, 344, "<d", 0.0)             # swap short
    _put(buf, 352, "<I", 3)               # triple rollover Wednesday
    _put(buf, 356, "<I", 100)             # leverage placeholder
    _put_str(buf, 408, 12, "USD")         # margin currency
    _put(buf, 472, "<I", first_bar)       # tester setting from
    _put(buf, 476, "<I", last_bar)        # tester setting to
    with path.open("wb") as f:
        f.write(buf)
        for rec in records:
            f.write(rec)
    return len(records)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--ticks", default="", help="fetch_dukascopy ticks.csv")
    ap.add_argument("--bars", default="",
                    help="fetch_dukascopy --candles-only bars.csv (M1)")
    ap.add_argument("--symbol", default="GBPUSD")
    ap.add_argument("--out", default="mt4data")
    ap.add_argument("--fxt", action="store_true",
                    help="also write experimental real-tick .fxt (H1)")
    ap.add_argument("--fxt-period", type=int, default=60)
    ap.add_argument("--server", default="",
                    help="server name for the FXT header")
    args = ap.parse_args()

    symbol = args.symbol.upper()
    digits = digits_for(symbol)
    point = 10 ** -digits
    if bool(args.ticks) == bool(args.bars):
        raise SystemExit("ERROR: pass exactly one of --ticks / --bars")
    ticks = read_ticks(Path(args.ticks)) if args.ticks else []
    m1_bars = read_bars(Path(args.bars)) if args.bars else []
    if ticks:
        spreads = [round((ask - bid) / point) for _ms, bid, ask in ticks]
        first_ms, last_ms = ticks[0][0], ticks[-1][0]
    else:
        spreads = [b[6] for b in m1_bars]
        first_ms, last_ms = m1_bars[0][0] * 1000, m1_bars[-1][0] * 1000
    median_spread = int(statistics.median(spreads))

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    bar_counts = {}
    for period in PERIODS:
        bars = (build_bars(ticks, period, point) if ticks
                else aggregate_bars(m1_bars, period))
        bar_counts[str(period)] = write_hst(
            out / f"{symbol}{period}.hst", symbol, period, digits, bars)
    fxt_ticks = None
    if args.fxt:
        if not ticks:
            raise SystemExit("ERROR: --fxt needs --ticks")
        fxt_ticks = write_fxt(
            out / f"{symbol}{args.fxt_period}_0.fxt", symbol,
            args.fxt_period, digits, ticks, median_spread, args.server)
    meta = {
        "symbol": symbol,
        "digits": digits,
        "ticks": len(ticks),
        "bars_m1_input": len(m1_bars),
        "first_server_ms": first_ms,
        "last_server_ms": last_ms,
        "median_spread_points": median_spread,
        "bars": bar_counts,
        "fxt_ticks": fxt_ticks,
    }
    (out / "meta.json").write_text(json.dumps(meta, indent=2))
    print(json.dumps(meta))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
