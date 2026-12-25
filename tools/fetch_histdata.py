#!/usr/bin/env python3
"""Fetch HistData.com monthly tick zips; emit MT5-importable CSVs.

Same outputs as fetch_dukascopy.py (ticks.csv, bars.csv, meta.json).
HistData timestamps are EST (UTC-5) year-round, no DST. Converted here
to broker server time (UTC+2, UTC+3 during US DST): server = EST + 7h
or +8h. One zip per month, so far fewer requests than hourly feeds.

Stdlib only. Runs in CI; do not commit the CSVs.
"""
import argparse
import datetime as dt
import hashlib
import io
import json
import re
import sys
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/124.0 Safari/537.36")


def us_dst(year: int):
    def nth_sunday(month, n):
        d = dt.date(year, month, 1)
        return d + dt.timedelta(days=(6 - d.weekday()) % 7 + 7 * (n - 1))
    start = dt.datetime.combine(nth_sunday(3, 2), dt.time(7), tzinfo=dt.timezone.utc)
    end = dt.datetime.combine(nth_sunday(11, 1), dt.time(6), tzinfo=dt.timezone.utc)
    return start, end


def server_offset_hours(utc: dt.datetime) -> int:
    start, end = us_dst(utc.year)
    return 3 if start <= utc < end else 2


def digits_for(symbol: str) -> int:
    return 3 if symbol.endswith("JPY") or symbol in ("XAUUSD", "XAGUSD") else 5


def fetch_month(symbol: str, year: int, month: int) -> bytes:
    page = (f"https://www.histdata.com/download-free-forex-historical-data/"
            f"?/ascii/tick-data-quotes/{symbol.lower()}/{year}/{month}")
    req = urllib.request.Request(page, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=60) as resp:
        html = resp.read().decode("utf-8", errors="replace")
    form = re.search(r'<form[^>]*\bid="file_down"[^>]*>(.*?)</form>', html, re.S | re.I)
    if not form:
        raise RuntimeError(f"download form not found for {symbol} {year}-{month:02d}")
    fields = {}
    for name in ("tk", "date", "datemonth", "platform", "timeframe", "fxpair"):
        tag = re.search(rf'<input[^>]*\bname="{name}"[^>]*>', form.group(1), re.I)
        value = re.search(r'\bvalue="([^"]*)"', tag.group(0)) if tag else None
        if not value:
            raise RuntimeError(f"form field {name} missing")
        fields[name] = value.group(1)
    data = urllib.parse.urlencode(fields).encode()
    req = urllib.request.Request(
        "https://www.histdata.com/get.php", data=data,
        headers={"User-Agent": UA, "Referer": page})
    with urllib.request.urlopen(req, timeout=300) as resp:
        return resp.read()


def dukascopy_fallback(args) -> int:
    """HistData has no zip for a month inside the tester period (typically
    the current, unfinished month). Re-fetch the whole window from
    Dukascopy hourly ticks instead, which publishes with a short lag and
    writes the same ticks.csv/bars.csv/meta.json outputs."""
    import fetch_dukascopy
    print("WARN: falling back to Dukascopy ticks for the whole window",
          file=sys.stderr, flush=True)
    sys.argv = ["fetch_dukascopy.py", "--symbol", args.symbol,
                "--start", args.start, "--end", args.end,
                "--warmup-days", str(args.warmup_days),
                "--out", args.out]
    return fetch_dukascopy.main()


def months_between(start: dt.date, end: dt.date):
    y, m = start.year, start.month
    while (y, m) <= (end.year, end.month):
        yield y, m
        m += 1
        if m == 13:
            y, m = y + 1, 1


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--symbol", default="EURUSD")
    ap.add_argument("--start", required=True, help="tester start YYYY-MM-DD")
    ap.add_argument("--end", required=True, help="tester end YYYY-MM-DD (exclusive)")
    ap.add_argument("--warmup-days", type=int, default=30)
    ap.add_argument("--out", default="data")
    ap.add_argument("--cache-dir", default="",
                    help="reuse/store monthly zips here (public data only)")
    args = ap.parse_args()

    start = dt.date.fromisoformat(args.start)
    end = dt.date.fromisoformat(args.end)
    warm_start = start - dt.timedelta(days=args.warmup_days)
    dig = digits_for(args.symbol)
    point = 10 ** -dig

    # Server-time bounds for tick filtering (ticks only in tester period;
    # bars cover warmup + period).
    start_ms = int(dt.datetime.combine(start, dt.time(), tzinfo=dt.timezone.utc).timestamp() * 1000)
    end_ms = int(dt.datetime.combine(end, dt.time(), tzinfo=dt.timezone.utc).timestamp() * 1000)

    ticks = []
    bars = {}
    for year, month in months_between(warm_start, end):
        cache_path = (Path(args.cache_dir) /
                      f"{args.symbol}-{year}-{month:02d}.zip"
                      if args.cache_dir else None)
        if cache_path and cache_path.exists() and cache_path.stat().st_size > 0:
            print(f"cache hit {args.symbol} {year}-{month:02d}", flush=True)
            blob = cache_path.read_bytes()
        else:
            print(f"fetching {args.symbol} {year}-{month:02d}", flush=True)
            try:
                blob = fetch_month(args.symbol, year, month)
            except Exception as exc:  # noqa: BLE001 - treated as no zip
                print(f"WARN: fetch failed {year}-{month:02d}: {exc}",
                      file=sys.stderr)
                blob = None
            if cache_path and blob and zipfile.is_zipfile(io.BytesIO(blob)):
                cache_path.parent.mkdir(parents=True, exist_ok=True)
                cache_path.write_bytes(blob)
        if not blob or not zipfile.is_zipfile(io.BytesIO(blob)):
            print(f"WARN: no zip for {year}-{month:02d}", file=sys.stderr)
            month_start = dt.date(year, month, 1)
            month_end = (dt.date(year + 1, 1, 1) if month == 12
                         else dt.date(year, month + 1, 1))
            if month_start < end and month_end > start:
                return dukascopy_fallback(args)
            continue
        with zipfile.ZipFile(io.BytesIO(blob)) as zf:
            csv_name = [n for n in zf.namelist() if n.lower().endswith(".csv")][0]
            text = zf.read(csv_name).decode("utf-8", errors="replace")
        for line in text.splitlines():
            parts = line.split(",")
            if len(parts) < 3:
                continue
            stamp, bid_s, ask_s = parts[0], parts[1], parts[2]
            # YYYYMMDD HHMMSSmmm in EST (UTC-5)
            naive = dt.datetime.strptime(stamp, "%Y%m%d %H%M%S%f")
            utc = naive.replace(tzinfo=dt.timezone(dt.timedelta(hours=-5))).astimezone(dt.timezone.utc)
            server_ms = int(utc.timestamp() * 1000) + server_offset_hours(utc) * 3600_000
            bid, ask = float(bid_s), float(ask_s)
            if bid <= 0 or ask < bid:
                continue
            minute = (server_ms // 60_000) * 60
            spread = round((ask - bid) / point)
            bar = bars.get(minute)
            if bar is None:
                bars[minute] = [bid, bid, bid, bid, 1, spread]
            else:
                bar[1] = max(bar[1], bid)
                bar[2] = min(bar[2], bid)
                bar[3] = bid
                bar[4] += 1
                bar[5] = spread
            if start_ms <= server_ms < end_ms:
                ticks.append((server_ms, bid, ask))
    ticks.sort()
    if not ticks:
        print("ERROR: no ticks in tester period", file=sys.stderr)
        return 1

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    ticks_path = out_dir / "ticks.csv"
    with ticks_path.open("w", newline="") as f:
        for epoch_ms, bid, ask in ticks:
            f.write(f"{epoch_ms},{bid:.{dig}f},{ask:.{dig}f},0,0\n")
    with (out_dir / "bars.csv").open("w", newline="") as f:
        for minute in sorted(bars):
            o, hi, lo, c, vol, spread = bars[minute]
            f.write(f"{minute},{o:.{dig}f},{hi:.{dig}f},{lo:.{dig}f},{c:.{dig}f},{vol},{spread}\n")
    meta = {
        "symbol": args.symbol,
        "digits": dig,
        "source": "histdata",
        "ticks": len(ticks),
        "bars_m1": len(bars),
        "first_server_ms": ticks[0][0],
        "last_server_ms": ticks[-1][0],
        "ticks_sha256": hashlib.sha256(ticks_path.read_bytes()).hexdigest(),
    }
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2))
    print(json.dumps(meta))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
