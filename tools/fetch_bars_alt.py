#!/usr/bin/env python3
"""Alternative bar source: Yahoo Finance chart endpoint (keyless).

Why: Dukascopy's datafeed 503-throttles GitHub Actions runner IPs so
hard that M1 candle fetches for a ~4-week window repeatedly timed out
or breached the gap budget. Yahoo's unofficial chart endpoint serves
GBPUSD=X 5m bars for roughly the last 60 days (1m only ~7-30 days,
in <=8-day requests) in a single keyless GET, which covers a
current-month window plus warmup that HistData cannot (its monthly
zips appear only after the month ends).

Fidelity limits, stated plainly:
  * Prices are indicative mid, not bid. MT4 history is bid bars, so
    entries/exits shift by roughly half the spread versus a bid feed.
  * No spread in the feed: a fixed assumed spread (--spread-points,
    default 12 = 1.2 pip for GBPUSD) is written to every bar and the
    tester applies it as its fixed spread.
  * Volume is usually 0/null for FX; tick_volume is written as 1.
  * 5m bars fed to ticks_to_mt4.py --bars land in the M1 HST at
    5-minute spacing; H1 aggregation is exact, but the tester's
    generated ticks inside each H1 bar are bounded by 5m OHLC, not M1.
  * Unofficial endpoint: no SLA, personal use, can throttle (429) or
    change without notice. One request per run keeps that risk low.

Output (same contract as fetch_dukascopy.py --candles-only):
  bars.csv  epoch_sec,open,high,low,close,tick_volume,spread_points
            (broker server time: UTC+2, UTC+3 during US DST)
  meta.json source, interval, coverage, spread assumption

Stdlib only. Runs in CI; do not commit the CSVs.
"""
import argparse
import datetime as dt
import json
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

HOSTS = ["query1.finance.yahoo.com", "query2.finance.yahoo.com"]
INTERVAL_MINUTES = {"1m": 1, "2m": 2, "5m": 5, "15m": 15, "30m": 30,
                    "60m": 60, "1h": 60}
# Yahoo lookback caps (approx, observed): 1m ~30d in <=8d requests,
# other minute intervals ~60d, hourly ~730d.
CHUNK_DAYS = {"1m": 7}


def us_dst(year: int):
    def nth_sunday(month: int, n: int) -> dt.date:
        d = dt.date(year, month, 1)
        return d + dt.timedelta(days=(6 - d.weekday()) % 7 + 7 * (n - 1))
    start = dt.datetime.combine(nth_sunday(3, 2), dt.time(7),
                                tzinfo=dt.timezone.utc)
    end = dt.datetime.combine(nth_sunday(11, 1), dt.time(6),
                              tzinfo=dt.timezone.utc)
    return start, end


def server_offset_hours(utc: dt.datetime) -> int:
    start, end = us_dst(utc.year)
    return 3 if start <= utc < end else 2


def yahoo_symbol(symbol: str) -> str:
    symbol = symbol.upper()
    return symbol if "=" in symbol else f"{symbol}=X"


def chart_url(host: str, symbol: str, start: dt.datetime,
              end: dt.datetime, interval: str) -> str:
    params = urllib.parse.urlencode({
        "period1": int(start.timestamp()),
        "period2": int(end.timestamp()),
        "interval": interval,
        "includePrePost": "true",
    })
    sym = urllib.parse.quote(yahoo_symbol(symbol), safe="")
    return f"https://{host}/v8/finance/chart/{sym}?{params}"


def fetch_json(url: str, attempts: int = 4, opener=None):
    """GET JSON with backoff on 429/5xx. `opener` is injectable for tests:
    opener(request) -> bytes."""
    last_err = None
    for attempt in range(attempts):
        try:
            req = urllib.request.Request(url, headers={
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
                "Accept": "application/json",
            })
            if opener is not None:
                raw = opener(req)
            else:
                with urllib.request.urlopen(req, timeout=30) as resp:
                    raw = resp.read()
            return json.loads(raw.decode("utf-8", errors="replace"))
        except urllib.error.HTTPError as e:
            last_err = e
            if e.code not in (429, 500, 502, 503, 504):
                raise
        except Exception as e:  # noqa: BLE001 - retry transient failures
            last_err = e
        if attempt + 1 < attempts:
            time.sleep(min(30, 2 ** attempt * 2))
    raise RuntimeError(f"fetch failed after {attempts} attempts: {url}: {last_err}")


def parse_chart(payload: dict):
    """Yahoo chart JSON -> [(epoch_sec_utc, o, h, l, c, volume)].
    Null bars (market closed / missing) are dropped."""
    chart = payload.get("chart") or {}
    if chart.get("error"):
        raise RuntimeError(f"yahoo chart error: {chart['error']}")
    results = chart.get("result") or []
    if not results:
        return []
    result = results[0]
    stamps = result.get("timestamp") or []
    quote = ((result.get("indicators") or {}).get("quote") or [{}])[0]
    opens = quote.get("open") or []
    highs = quote.get("high") or []
    lows = quote.get("low") or []
    closes = quote.get("close") or []
    volumes = quote.get("volume") or []
    bars = []
    for i, ts in enumerate(stamps):
        try:
            o, h, lo, c = opens[i], highs[i], lows[i], closes[i]
        except IndexError:
            continue
        if None in (o, h, lo, c) or o <= 0 or h < lo:
            continue
        vol = volumes[i] if i < len(volumes) else None
        bars.append((int(ts), float(o), float(h), float(lo), float(c),
                     int(vol) if vol else 1))
    bars.sort()
    return bars


def fetch_bars(symbol: str, start: dt.datetime, end: dt.datetime,
               interval: str, opener=None):
    """Fetch [start, end) UTC, chunking 1m into <=7-day requests and
    falling back query1 -> query2 per chunk."""
    chunk_days = CHUNK_DAYS.get(interval)
    spans = []
    cur = start
    while cur < end:
        nxt = min(end, cur + dt.timedelta(days=chunk_days)) if chunk_days else end
        spans.append((cur, nxt))
        cur = nxt
    merged = {}
    for span_start, span_end in spans:
        last_err = None
        for host in HOSTS:
            try:
                payload = fetch_json(
                    chart_url(host, symbol, span_start, span_end, interval),
                    opener=opener)
                for bar in parse_chart(payload):
                    merged[bar[0]] = bar
                last_err = None
                break
            except Exception as e:  # noqa: BLE001 - try next host
                last_err = e
        if last_err is not None:
            raise RuntimeError(
                f"all Yahoo hosts failed for {span_start.date()}.."
                f"{span_end.date()}: {last_err}")
    return [merged[ts] for ts in sorted(merged)
            if int(start.timestamp()) <= ts < int(end.timestamp())]


def coverage(bars, start: dt.datetime, end: dt.datetime):
    """Weekdays in [start, end) with zero bars (UTC dates)."""
    have = {dt.datetime.fromtimestamp(b[0], tz=dt.timezone.utc).date()
            for b in bars}
    missing = []
    day = start.date()
    while day < end.date():
        if day.weekday() < 5 and day not in have:
            missing.append(day)
        day += dt.timedelta(days=1)
    weekdays = sum(1 for i in range((end.date() - start.date()).days)
                   if (start.date() + dt.timedelta(days=i)).weekday() < 5)
    return missing, weekdays


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--symbol", default="GBPUSD")
    ap.add_argument("--start", required=True, help="YYYY-MM-DD (UTC, inclusive)")
    ap.add_argument("--end", required=True, help="YYYY-MM-DD (UTC, exclusive)")
    ap.add_argument("--out", default="data")
    ap.add_argument("--interval", default="5m",
                    choices=sorted(INTERVAL_MINUTES))
    ap.add_argument("--spread-points", type=int, default=12,
                    help="assumed fixed spread written to every bar")
    ap.add_argument("--max-missing-weekdays", type=int, default=2,
                    help="gap budget: weekdays with zero bars")
    args = ap.parse_args()

    start = dt.datetime.fromisoformat(args.start).replace(
        tzinfo=dt.timezone.utc)
    end = dt.datetime.fromisoformat(args.end).replace(tzinfo=dt.timezone.utc)
    try:
        bars = fetch_bars(args.symbol, start, end, args.interval)
    except RuntimeError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    if not bars:
        print("ERROR: no bars downloaded", file=sys.stderr)
        return 1
    missing, weekdays = coverage(bars, start, end)
    first = dt.datetime.fromtimestamp(bars[0][0], tz=dt.timezone.utc)
    last = dt.datetime.fromtimestamp(bars[-1][0], tz=dt.timezone.utc)
    print(f"coverage bars={len(bars)} interval={args.interval} "
          f"first={first.isoformat()} last={last.isoformat()} "
          f"missing_weekdays={len(missing)}/{weekdays} "
          f"budget={args.max_missing_weekdays}", flush=True)
    if missing:
        print("missing weekdays: " + ",".join(str(d) for d in missing),
              file=sys.stderr)
    if len(missing) > args.max_missing_weekdays:
        print("ERROR: bar gap budget exceeded; refusing partial window",
              file=sys.stderr)
        return 1

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    with (out_dir / "bars.csv").open("w", newline="") as f:
        for ts, o, h, lo, c, vol in bars:
            utc = dt.datetime.fromtimestamp(ts, tz=dt.timezone.utc)
            server_sec = ts + server_offset_hours(utc) * 3600
            f.write(f"{server_sec},{o:.5f},{h:.5f},{lo:.5f},{c:.5f},"
                    f"{vol},{args.spread_points}\n")
    meta = {
        "symbol": args.symbol.upper(),
        "source": "yahoo-finance-chart",
        "interval": args.interval,
        "price_type": "indicative-mid",
        "spread_points_assumed": args.spread_points,
        "bars": len(bars),
        "first_utc": first.isoformat(),
        "last_utc": last.isoformat(),
        "missing_weekdays": [str(d) for d in missing],
    }
    (out_dir / "meta.json").write_text(json.dumps(meta, indent=2))
    print(json.dumps(meta))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
