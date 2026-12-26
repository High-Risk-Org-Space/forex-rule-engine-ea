#!/usr/bin/env python3
"""Synthetic/mocked tests for fetch_bars_alt (no network)."""
import datetime as dt
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import fetch_bars_alt as alt  # noqa: E402

UTC = dt.timezone.utc


def payload(stamps, closes):
    n = len(stamps)
    return {"chart": {"error": None, "result": [{
        "timestamp": stamps,
        "indicators": {"quote": [{
            "open": closes,
            "high": [c + 0.001 if c is not None else None for c in closes],
            "low": [c - 0.001 if c is not None else None for c in closes],
            "close": closes,
            "volume": [None] * n,
        }]},
    }]}}


def test_parse_drops_nulls():
    bars = alt.parse_chart(payload([1000, 1300, 1600], [1.34, None, 1.35]))
    assert [b[0] for b in bars] == [1000, 1600], bars
    assert bars[0][5] == 1  # null volume -> tick_volume 1


def test_parse_error_raises():
    try:
        alt.parse_chart({"chart": {"error": {"code": "Not Found"},
                                   "result": None}})
    except RuntimeError:
        return
    raise AssertionError("expected RuntimeError")


def test_server_offset_winter_summer():
    assert alt.server_offset_hours(dt.datetime(2026, 12, 9, tzinfo=UTC)) == 2
    assert alt.server_offset_hours(dt.datetime(2026, 7, 9, tzinfo=UTC)) == 3


def test_fetch_bars_chunks_1m_and_host_fallback():
    calls = []

    def opener(req):
        url = req.full_url
        calls.append(url)
        if "query1" in url and len(calls) == 1:
            raise RuntimeError("boom")  # first chunk: query1 down
        # echo one bar at period1
        import urllib.parse
        q = urllib.parse.parse_qs(urllib.parse.urlparse(url).query)
        ts = int(q["period1"][0])
        return json.dumps(payload([ts], [1.34])).encode()

    start = dt.datetime(2026, 12, 9, tzinfo=UTC)
    end = dt.datetime(2026, 12, 25, tzinfo=UTC)
    bars = alt.fetch_bars("GBPUSD", start, end, "1m", opener=opener)
    # 16 days / 7-day chunks = 3 chunks; first chunk needed 2 hosts.
    assert len(bars) == 3, bars
    assert len(calls) == 4, calls
    assert all("GBPUSD%3DX" in c for c in calls)


def test_coverage_missing_weekdays():
    # Mon 2026-12-07 .. Mon 2026-12-14; bars Mon/Wed/Fri only.
    def ts(day):
        return int(dt.datetime(2026, 12, day, 12, tzinfo=UTC).timestamp())
    bars = [(ts(d), 1.34, 1.341, 1.339, 1.34, 1) for d in (7, 9, 11)]
    missing, weekdays = alt.coverage(
        bars, dt.datetime(2026, 12, 7, tzinfo=UTC),
        dt.datetime(2026, 12, 14, tzinfo=UTC))
    assert weekdays == 5
    assert [str(d) for d in missing] == ["2026-12-08", "2026-12-10"]


def test_main_writes_bars_csv(tmp_path=None):
    import tempfile
    start = dt.datetime(2026, 12, 9, tzinfo=UTC)
    stamps = [int((start + dt.timedelta(days=d, hours=12)).timestamp())
              for d in range(16)
              if (start + dt.timedelta(days=d)).weekday() < 5]
    body = json.dumps(payload(stamps, [1.34] * len(stamps))).encode()
    orig = alt.fetch_json
    alt.fetch_json = lambda url, attempts=4, opener=None: json.loads(body)
    try:
        with tempfile.TemporaryDirectory() as td:
            sys.argv = ["fetch_bars_alt.py", "--symbol", "GBPUSD",
                        "--start", "2026-12-09", "--end", "2026-12-25",
                        "--out", td]
            assert alt.main() == 0
            lines = Path(td, "bars.csv").read_text().splitlines()
            assert len(lines) == len(stamps)
            sec, o, h, lo, c, vol, spread = lines[0].split(",")
            # server time = UTC+2 in December
            assert int(sec) == stamps[0] + 7200
            assert spread == "12"
            meta = json.loads(Path(td, "meta.json").read_text())
            assert meta["source"] == "yahoo-finance-chart"
            assert meta["price_type"] == "indicative-mid"
    finally:
        alt.fetch_json = orig


if __name__ == "__main__":
    test_parse_drops_nulls()
    test_parse_error_raises()
    test_server_offset_winter_summer()
    test_fetch_bars_chunks_1m_and_host_fallback()
    test_coverage_missing_weekdays()
    test_main_writes_bars_csv()
    print("all fetch_bars_alt tests passed")
