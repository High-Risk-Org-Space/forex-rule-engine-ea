#!/usr/bin/env python3
"""Fetch Dukascopy tick data and emit MT5-importable CSVs.

Output (in --out dir):
  ticks.csv  epoch_ms,bid,ask,bid_vol,ask_vol   (broker server time)
  bars.csv   epoch_sec,open,high,low,close,tick_volume,spread_points
  meta.json  counts, range, sha256 of ticks.csv

Timestamps are converted from UTC to broker server time
(UTC+2, UTC+3 during US daylight saving) so D1/H4 boundaries and
session filters match a typical MT5 broker clock.

Stdlib only. Runs in CI; do not commit the CSVs.
"""
import argparse
import concurrent.futures
import datetime as dt
import hashlib
import json
import lzma
import struct
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

BASE = "https://datafeed.dukascopy.com/datafeed"
REC = struct.Struct(">iiiff")  # ms offset, ask raw, bid raw, ask vol, bid vol
CANDLE = struct.Struct(">5if")  # sec offset, open, close, low, high, volume


def divisor(symbol: str) -> float:
    if symbol.endswith("JPY"):
        return 1_000.0
    if symbol in ("XAUUSD", "XAGUSD"):
        return 1_000.0
    return 100_000.0


def digits_for(symbol: str) -> int:
    return 3 if divisor(symbol) == 1_000.0 else 5


def us_dst(year: int) -> tuple[dt.datetime, dt.datetime]:
    """US DST: second Sunday of March 07:00 UTC to first Sunday of Nov 06:00 UTC."""
    def nth_sunday(month: int, n: int) -> dt.date:
        d = dt.date(year, month, 1)
        offset = (6 - d.weekday()) % 7  # days to first Sunday
        return d + dt.timedelta(days=offset + 7 * (n - 1))

    start = dt.datetime.combine(nth_sunday(3, 2), dt.time(7), tzinfo=dt.timezone.utc)
    end = dt.datetime.combine(nth_sunday(11, 1), dt.time(6), tzinfo=dt.timezone.utc)
    return start, end


def server_offset_hours(utc: dt.datetime) -> int:
    start, end = us_dst(utc.year)
    return 3 if start <= utc < end else 2


def fetch_bytes(url: str, attempts: int = 6):
    """GET with backoff. Returns bytes, or None on 404 (weekend/holiday).
    Raises after exhausting retries: Dukascopy 503-throttles some CI
    runner IPs, and silently treating 503 as 'no data' once produced a
    window with ticks for only ~20 of 384 hours."""
    last_err = None
    for attempt in range(attempts):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
            with urllib.request.urlopen(req, timeout=15) as resp:
                return resp.read()
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            last_err = e
        except Exception as e:  # noqa: BLE001 - retry any transient failure
            last_err = e
        if attempt + 1 < attempts:
            time.sleep(min(60, 2 ** attempt * 2) + (attempt * 0.37) % 1.0)
    raise RuntimeError(f"fetch failed after {attempts} attempts: {url}: {last_err}")


def fetch_hour(symbol: str, hour: dt.datetime):
    """Returns (ticks, failed). failed=True means the hour could not be
    fetched at all (throttling), distinct from a genuine 404/empty hour."""
    url = (f"{BASE}/{symbol}/{hour.year:04d}/{hour.month - 1:02d}/"
           f"{hour.day:02d}/{hour.hour:02d}h_ticks.bi5")
    try:
        raw = fetch_bytes(url)
    except RuntimeError as exc:
        print(f"WARN missing hour {hour.isoformat()}: {exc}", file=sys.stderr)
        return [], True
    if not raw:
        return [], False
    try:
        data = lzma.decompress(raw)
    except lzma.LZMAError:
        return [], True
    div = divisor(symbol)
    out = []
    base_ms = int(hour.timestamp() * 1000)
    for off in range(0, len(data) - REC.size + 1, REC.size):
        ms, ask_raw, bid_raw, ask_vol, bid_vol = REC.unpack_from(data, off)
        out.append((base_ms + ms, bid_raw / div, ask_raw / div, bid_vol, ask_vol))
    return out, False

def fetch_candles_day(symbol: str, day: dt.datetime, side: str,
                      cache_dir: str = ""):
    """Daily M1 candle file: one request per day instead of 24 tick files.
    Successful downloads are cached (CI actions/cache) so repeated runs
    accumulate coverage instead of restarting against the throttle."""
    url = (f"{BASE}/{symbol}/{day.year:04d}/{day.month - 1:02d}/"
           f"{day.day:02d}/{side}_candles_min_1.bi5")
    cache_path = (Path(cache_dir) /
                  f"{symbol}-{day:%Y-%m-%d}-{side}.bi5" if cache_dir else None)
    if cache_path and cache_path.exists() and cache_path.stat().st_size > 0:
        raw = cache_path.read_bytes()
    else:
        try:
            raw = fetch_bytes(url)
        except RuntimeError:
            return {}
        if cache_path and raw:
            cache_path.parent.mkdir(parents=True, exist_ok=True)
            cache_path.write_bytes(raw)
    if not raw:
        return {}
    try:
        data = lzma.decompress(raw)
    except lzma.LZMAError:
        return {}
    div = divisor(symbol)
    out = {}
    base = int(day.timestamp())
    for off in range(0, len(data) - CANDLE.size + 1, CANDLE.size):
        sec, o, c, lo, hi, vol = CANDLE.unpack_from(data, off)
        utc = dt.datetime.fromtimestamp(base + sec, tz=dt.timezone.utc)
        server = base + sec + server_offset_hours(utc) * 3600
        out[server] = (o / div, hi / div, lo / div, c / div, vol)
    return out


def candles_only(args, start, end) -> int:
    """M1 bid/ask candles only: 2 requests per day instead of 24 hourly
    tick files. MT4's tester generates ticks inside M1 bars anyway, so
    this is the right granularity there and far less throttle-prone."""
    days = []
    d = start
    while d < end:
        days.append(d)
        d += dt.timedelta(days=1)
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        bid_days = list(pool.map(
            lambda dd: fetch_candles_day(args.symbol, dd, "BID", args.cache_dir), days))
        ask_days = list(pool.map(
            lambda dd: fetch_candles_day(args.symbol, dd, "ASK", args.cache_dir), days))
    dig = digits_for(args.symbol)
    point = 10 ** -dig
    bars = {}
    missing_weekdays = 0
    for day, bid_day, ask_day in zip(days, bid_days, ask_days):
        if not bid_day and day.weekday() < 5:
            missing_weekdays += 1
        for minute, (o, hi, lo, c, vol) in bid_day.items():
            spread = 10
            if minute in ask_day:
                spread = max(0, round((ask_day[minute][3] - c) / point))
            bars[minute] = [o, hi, lo, c, max(1, int(vol)), spread]
    if not bars:
        print("ERROR: no M1 candles downloaded", file=sys.stderr)
        return 1
    first = dt.datetime.fromtimestamp(min(bars), tz=dt.timezone.utc)
    last = dt.datetime.fromtimestamp(max(bars), tz=dt.timezone.utc)
    print(f"coverage bars_m1={len(bars)} first={first.isoformat()} "
          f"last={last.isoformat()} missing_weekdays={missing_weekdays}/"
          f"{sum(1 for dd in days if dd.weekday() < 5)}", flush=True)
    if missing_weekdays > 2:
        print("ERROR: candle gap budget exceeded; refusing partial window",
              file=sys.stderr)
        return 1
    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    with (out_dir / "bars.csv").open("w", newline="") as f:
        for minute in sorted(bars):
            o, hi, lo, c, vol, spread = bars[minute]
            f.write(f"{minute},{o:.{dig}f},{hi:.{dig}f},{lo:.{dig}f},"
                    f"{c:.{dig}f},{vol},{spread}\n")
    meta = {"symbol": args.symbol, "digits": dig, "source": "dukascopy-m1",
            "bars_m1": len(bars), "first_server_sec": min(bars),
            "last_server_sec": max(bars)}
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2))
    print(json.dumps(meta))
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--symbol", default="EURUSD")
    ap.add_argument("--start", required=True, help="YYYY-MM-DD (UTC, inclusive)")
    ap.add_argument("--end", required=True, help="YYYY-MM-DD (UTC, exclusive)")
    ap.add_argument("--out", default="data")
    ap.add_argument("--workers", type=int, default=4)
    ap.add_argument("--max-missing-weekday-hours", type=int, default=-1,
                    help="gap budget; -1 = max(4, 2%% of weekday hours)")
    ap.add_argument("--warmup-days", type=int, default=0,
                    help="M1 candle warmup before start (bars only, no ticks)")
    ap.add_argument("--cache-dir", default="",
                    help="cache daily candle files here (CI cache)")
    ap.add_argument("--candles-only", action="store_true",
                    help="M1 bid/ask candles only (bars.csv); for MT4")
    args = ap.parse_args()

    start = dt.datetime.fromisoformat(args.start).replace(tzinfo=dt.timezone.utc)
    end = dt.datetime.fromisoformat(args.end).replace(tzinfo=dt.timezone.utc)
    if args.candles_only:
        return candles_only(args, start, end)
    hours = []
    h = start
    while h < end:
        hours.append(h)
        h += dt.timedelta(hours=1)

    ticks: list[tuple[int, float, float, float, float]] = []
    done = 0
    missing_weekday = 0
    weekday_hours = sum(1 for hh in hours if hh.weekday() < 5)
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        results = pool.map(lambda hh: (hh, *fetch_hour(args.symbol, hh)), hours)
        for hh, chunk, failed in results:
            ticks.extend(chunk)
            if failed and hh.weekday() < 5:
                missing_weekday += 1
            done += 1
            if done % 24 == 0:
                print(f"fetched {done}/{len(hours)} hours, {len(ticks)} ticks", flush=True)
    ticks.sort(key=lambda t: t[0])
    if not ticks:
        print("ERROR: no ticks downloaded", file=sys.stderr)
        return 1
    budget = (args.max_missing_weekday_hours
              if args.max_missing_weekday_hours >= 0
              else max(4, int(0.02 * weekday_hours)))
    first = dt.datetime.fromtimestamp(ticks[0][0] / 1000, tz=dt.timezone.utc)
    last = dt.datetime.fromtimestamp(ticks[-1][0] / 1000, tz=dt.timezone.utc)
    print(f"coverage ticks={len(ticks)} first={first.isoformat()} "
          f"last={last.isoformat()} missing_weekday_hours={missing_weekday}/"
          f"{weekday_hours} budget={budget}", flush=True)
    if missing_weekday > budget:
        print("ERROR: data gap budget exceeded; refusing partial window",
              file=sys.stderr)
        return 1

    # Convert to broker server time; drop crossed/zero quotes.
    converted = []
    for epoch_ms, bid, ask, bid_vol, ask_vol in ticks:
        if bid <= 0 or ask <= 0 or ask < bid:
            continue
        utc = dt.datetime.fromtimestamp(epoch_ms / 1000, tz=dt.timezone.utc)
        server_ms = epoch_ms + server_offset_hours(utc) * 3600_000
        converted.append((server_ms, bid, ask, bid_vol, ask_vol))
    converted.sort(key=lambda t: t[0])

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    dig = digits_for(args.symbol)
    point = 10 ** -dig

    ticks_path = out_dir / "ticks.csv"
    with ticks_path.open("w", newline="") as f:
        for epoch_ms, bid, ask, bid_vol, ask_vol in converted:
            f.write(f"{epoch_ms},{bid:.{dig}f},{ask:.{dig}f},{bid_vol:.4f},{ask_vol:.4f}\n")

    # M1 bid bars consistent with the tick stream (tester validates ticks
    # against M1 OHLC; inconsistent bars cause fallback to generated ticks).
    bars: dict[int, list] = {}
    for epoch_ms, bid, ask, _bv, _av in converted:
        minute = (epoch_ms // 60_000) * 60
        spread_points = round((ask - bid) / point)
        bar = bars.get(minute)
        if bar is None:
            bars[minute] = [bid, bid, bid, bid, 1, spread_points]
        else:
            bar[1] = max(bar[1], bid)
            bar[2] = min(bar[2], bid)
            bar[3] = bid
            bar[4] += 1
            bar[5] = spread_points
    if args.warmup_days > 0:
        warm_start = start - dt.timedelta(days=args.warmup_days)
        days = [warm_start + dt.timedelta(days=i) for i in range(args.warmup_days)]
        with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
            bid_days = list(pool.map(lambda d: fetch_candles_day(args.symbol, d, "BID"), days))
            ask_days = list(pool.map(lambda d: fetch_candles_day(args.symbol, d, "ASK"), days))
        for bid_day, ask_day in zip(bid_days, ask_days):
            for minute, (o, hi, lo, c, vol) in bid_day.items():
                if minute in bars:
                    continue
                spread = 10
                if minute in ask_day:
                    spread = max(0, round((ask_day[minute][3] - c) / point))
                bars[minute] = [o, hi, lo, c, max(1, int(vol)), spread]
    bars_path = out_dir / "bars.csv"
    with bars_path.open("w", newline="") as f:
        for minute in sorted(bars):
            o, hi, lo, c, vol, spread = bars[minute]
            f.write(f"{minute},{o:.{dig}f},{hi:.{dig}f},{lo:.{dig}f},{c:.{dig}f},{vol},{spread}\n")

    meta = {
        "symbol": args.symbol,
        "digits": dig,
        "ticks": len(converted),
        "bars_m1": len(bars),
        "first_server_ms": converted[0][0],
        "last_server_ms": converted[-1][0],
        "ticks_sha256": hashlib.sha256(ticks_path.read_bytes()).hexdigest(),
    }
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2))
    print(json.dumps(meta))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
