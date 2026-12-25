#!/usr/bin/env python3
"""Local synthetic tests for the MT4 pipeline scripts (no network, no MT4)."""
import json
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools" / "mt4"))
import ticks_to_mt4 as conv  # noqa: E402
import parse_mt4_report as parser  # noqa: E402


def synthetic_ticks():
    # 2026-12-09 00:00 server time = epoch sec for a fixed base.
    base_ms = 1796774400000  # arbitrary aligned ms
    ticks = []
    price = 1.34000
    for i in range(180):  # 3 hours, one tick per minute + intra-minute tick
        price += 0.00010 if i % 3 else -0.00005
        ticks.append((base_ms + i * 60000, round(price, 5),
                      round(price + 0.00012, 5)))
        ticks.append((base_ms + i * 60000 + 30000, round(price + 0.00003, 5),
                      round(price + 0.00015, 5)))
    return ticks


def test_hst_roundtrip(tmp):
    ticks = synthetic_ticks()
    bars = conv.build_bars(ticks, 60, 0.00001)
    assert len(bars) == 3, bars
    path = Path(tmp) / "GBPUSD60.hst"
    conv.write_hst(path, "GBPUSD", 60, 5, bars)
    raw = path.read_bytes()
    assert len(raw) == 148 + 3 * 60
    version, _copy, symbol, period, digits = struct.unpack_from(
        "<i64s12sii", raw, 0)
    assert (version, period, digits) == (401, 60, 5)
    assert symbol.rstrip(b"\0") == b"GBPUSD"
    rec = conv.HST_RECORD.unpack_from(raw, 148)
    assert rec[0] == bars[0][0] and abs(rec[1] - bars[0][1]) < 1e-9
    assert rec[5] == 120  # tick volume in first H1 bar
    assert rec[6] in (12, 15)  # median spread points


def test_fxt_structure(tmp):
    ticks = synthetic_ticks()
    path = Path(tmp) / "GBPUSD60_0.fxt"
    n = conv.write_fxt(path, "GBPUSD", 60, 5, ticks, 12, "TestServer")
    raw = path.read_bytes()
    assert n == len(ticks)
    assert len(raw) == 728 + n * 56
    assert struct.unpack_from("<I", raw, 0)[0] == 405
    assert raw[196:202] == b"GBPUSD"
    assert struct.unpack_from("<I", raw, 208)[0] == 60
    assert struct.unpack_from("<d", raw, 232)[0] == 99.9
    tick = conv.FXT_TICK.unpack_from(raw, 728)
    assert tick[6] == ticks[0][0] // 1000 and tick[7] == 1


def test_converter_cli(tmp):
    ticks = synthetic_ticks()
    csv = Path(tmp) / "ticks.csv"
    csv.write_text("\n".join(
        f"{ms},{bid:.5f},{ask:.5f},1.0,1.0" for ms, bid, ask in ticks))
    out = Path(tmp) / "mt4data"
    subprocess.run([sys.executable, str(ROOT / "tools/mt4/ticks_to_mt4.py"),
                    "--ticks", str(csv), "--symbol", "GBPUSD",
                    "--out", str(out), "--fxt"], check=True,
                   capture_output=True, text=True)
    meta = json.loads((out / "meta.json").read_text())
    assert meta["ticks"] == len(ticks)
    assert meta["median_spread_points"] in (12, 15)
    for period in (1, 5, 15, 30, 60, 240, 1440):
        assert (out / f"GBPUSD{period}.hst").exists()
    assert (out / "GBPUSD60_0.fxt").exists()


def test_config_generation(tmp):
    out = Path(tmp) / "cfg"
    env = {"MT4_DEMO_LOGIN": "12345", "MT4_DEMO_PASSWORD": "secret",
           "MT4_DEMO_SERVER": "Broker-Demo", "PATH": "/usr/bin:/bin"}
    result = subprocess.run(
        [sys.executable, str(ROOT / "tools/mt4/make_tester_config.py"),
         "--symbol", "GBPUSD", "--direction", "sell", "--period", "H1",
         "--start", "2026-12-09", "--end", "2026-12-25",
         "--spread-points", "12", "--deposit", "10000",
         "--out", str(out)], check=True, capture_output=True, text=True,
        env=env)
    assert "secret" not in result.stdout
    ini = (out / "mt4-test.ini").read_text()
    for needle in ("TestExpert=Hourly_Rea", "TestSymbol=GBPUSD",
                   "TestPeriod=H1", "TestModel=0", "TestSpread=12",
                   "TestFromDate=2026.12.09", "TestToDate=2026.12.25",
                   "TestShutdownTerminal=true", "Server=Broker-Demo"):
        assert needle in ini, needle
    set_text = (out / "Hourly_Rea.set").read_text()
    for needle in ("Trade_Direction=2", "Trade_Factor=60",
                   "Overall_Factor=15", "BB_Deviation=2.0",
                   "Order_Limit=6", "Min_Step_Pips=0",
                   "Empty_On_End_Of_Week=false", "Close_Stale=false"):
        assert needle in set_text, needle


SAMPLE_REPORT = """
<html><body><table>
<tr><td>Symbol</td><td>GBPUSD (Great Britain Pound vs US Dollar)</td></tr>
<tr><td>Period</td><td>1 Hour (H1) 2026.12.09 00:00 - 2026.12.25 00:00</td></tr>
<tr><td>Model</td><td>Every tick (the most precise method based on all available least timeframes)</td></tr>
<tr><td>Initial deposit</td><td>10000.00</td></tr>
<tr><td>Spread</td><td>12</td></tr>
<tr><td>Modelling quality</td><td>90.00%</td></tr>
<tr><td>Mismatched charts errors</td><td>0</td></tr>
<tr><td>Bars in test</td><td>384</td></tr>
<tr><td>Ticks modelled</td><td>123456</td></tr>
<tr><td>Total net profit</td><td>-123.45</td></tr>
<tr><td>Gross profit</td><td>456.78</td></tr>
<tr><td>Gross loss</td><td>-580.23</td></tr>
<tr><td>Profit factor</td><td>0.79</td></tr>
<tr><td>Expected payoff</td><td>-5.61</td></tr>
<tr><td>Absolute drawdown</td><td>200.00</td></tr>
<tr><td>Maximal drawdown</td><td>350.50 (3.50%)</td></tr>
<tr><td>Relative drawdown</td><td>3.50% (350.50)</td></tr>
<tr><td>Total trades</td><td>22</td></tr>
<tr><td>Short positions (won %)</td><td>22 (45.45%)</td></tr>
<tr><td>Long positions (won %)</td><td>0 (0.00%)</td></tr>
<tr><td>Profit trades (% of total)</td><td>10 (45.45%)</td></tr>
<tr><td>Loss trades (% of total)</td><td>12 (54.55%)</td></tr>
</table></body></html>
"""


def test_report_parser(tmp):
    result = parser.parse(SAMPLE_REPORT)
    assert result["initial_deposit"] == 10000.00
    assert result["final_balance"] == 9876.55
    assert result["total_trades"] == 22
    assert result["modelling_quality"] == 90.00
    assert result["maximal_drawdown"] == [350.50, 3.50]
    report = Path(tmp) / "mt4-report.htm"
    report.write_bytes(SAMPLE_REPORT.encode("utf-16"))
    subprocess.run([sys.executable,
                    str(ROOT / "tools/mt4/parse_mt4_report.py"),
                    "--report", str(report), "--expect-deposit", "10000"],
                   check=True, capture_output=True, text=True)
    bad = subprocess.run([sys.executable,
                          str(ROOT / "tools/mt4/parse_mt4_report.py"),
                          "--report", str(report),
                          "--expect-deposit", "5000"],
                         capture_output=True, text=True)
    assert bad.returncode == 2


def main():
    with tempfile.TemporaryDirectory() as tmp:
        test_hst_roundtrip(tmp)
        test_fxt_structure(tmp)
        test_converter_cli(tmp)
        test_config_generation(tmp)
        test_report_parser(tmp)
    print("all MT4 pipeline tests passed")


if __name__ == "__main__":
    main()
