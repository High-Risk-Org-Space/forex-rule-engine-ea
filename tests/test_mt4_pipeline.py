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
import validate_hst  # noqa: E402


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
    timesign, last_sync = struct.unpack_from("<ii", raw, 88)
    assert timesign == last_sync == bars[-1][0]  # set, not zero
    assert raw[96:148] == b"\0" * 52  # unused[13]
    rec = conv.HST_RECORD.unpack_from(raw, 148)
    assert rec[0] == bars[0][0] and abs(rec[1] - bars[0][1]) < 1e-9
    assert rec[5] == 120  # tick volume in first H1 bar
    assert rec[6] in (12, 15)  # median spread points
    header, parsed = validate_hst.validate_hst(path)
    assert header["symbol"] == "GBPUSD" and len(parsed) == 3
    assert parsed[0][0] == bars[0][0]


def test_hst_validator_rejects(tmp):
    bars = [(1796774400, 1.34, 1.35, 1.33, 1.345, 10, 12),
            (1796778000, 1.345, 1.35, 1.34, 1.348, 10, 12)]
    good = Path(tmp) / "GBPUSD60.hst"
    conv.write_hst(good, "GBPUSD", 60, 5, bars)
    validate_hst.validate_hst(good)
    raw = bytearray(good.read_bytes())

    def expect_bad(mutant, name="GBPUSD60.hst"):
        path = Path(tmp) / name
        path.write_bytes(mutant)
        try:
            validate_hst.validate_hst(path)
        except validate_hst.HstError:
            return
        raise AssertionError(f"validator accepted bad file {name}")

    bad = bytearray(raw)
    struct.pack_into("<i", bad, 88, 0)  # zero timesign (run #6 form)
    expect_bad(bad)
    bad = bytearray(raw)
    struct.pack_into("<i", bad, 80, 15)  # header period != filename
    expect_bad(bad)
    expect_bad(raw, name="GBPUSD15.hst")  # filename period mismatch
    expect_bad(raw[:-10])  # truncated record
    bad = bytearray(raw)
    struct.pack_into("<q", bad, 148 + 60, bars[0][0])  # duplicate time
    expect_bad(bad)
    bad = bytearray(raw)
    struct.pack_into("<d", bad, 148 + 16, 1.20)  # high below open/close
    expect_bad(bad)


def test_read_bars_sanitises(tmp):
    csv = Path(tmp) / "bars.csv"
    csv.write_text("\n".join([
        "1796774400,1.34000,1.33990,1.34010,1.34005,0,-3",  # h/l inside o/c
        "1796774400,1.34000,1.34100,1.33900,1.34050,5,12",  # duplicate sec
        "1796774700,1.34050,1.34100,1.34000,1.34080,3,12",
    ]))
    bars = conv.read_bars(csv)
    assert len(bars) == 2  # duplicate collapsed, last wins
    assert bars[0][4] == 1.34050 and bars[0][5] == 5
    csv.write_text("1796774400,1.34000,1.33990,1.34010,1.34005,0,-3\n")
    (bar,) = conv.read_bars(csv)
    assert bar[2] >= max(bar[1], bar[4]) and bar[3] <= min(bar[1], bar[4])
    assert bar[5] == 1 and bar[6] == 0  # volume floored, spread clamped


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
    # Offline (no demo secrets): no login lines, autoconfig off.
    out2 = Path(tmp) / "cfg-offline"
    subprocess.run(
        [sys.executable, str(ROOT / "tools/mt4/make_tester_config.py"),
         "--symbol", "GBPUSD", "--direction", "sell", "--period", "H1",
         "--start", "2026-12-09", "--end", "2026-12-25",
         "--spread-points", "12", "--deposit", "10000",
         "--out", str(out2)], check=True, capture_output=True, text=True,
        env={"PATH": "/usr/bin:/bin"})
    ini2 = (out2 / "mt4-test.ini").read_bytes().decode("ascii")
    assert "Login=" not in ini2 and "Server=" not in ini2
    # Exact offline config text (flat key=value, no sections: that is
    # the documented MT4 startup-config format, unlike MT5's
    # [Common]/[Tester] sections).
    expected = "\r\n".join([
        "; MT4 strategy tester startup config (generated)",
        "AutoConfiguration=false",
        "EnableNews=false",
        "ExpertsEnable=true",
        "ExpertsDllImport=false",
        "ExpertsTrades=true",
        "ExpertsTradesConfirm=false",
        "TestExpert=Hourly_Rea",
        "TestExpertParameters=Hourly_Rea.set",
        "TestSymbol=GBPUSD",
        "TestPeriod=H1",
        "TestModel=0",
        "TestSpread=12",
        "TestOptimization=false",
        "TestVisualEnable=false",
        "TestDateEnable=true",
        "TestFromDate=2026.12.09",
        "TestToDate=2026.12.25",
        "TestReport=mt4-report",
        "TestReplaceReport=true",
        "TestShutdownTerminal=true",
        "",
    ])
    assert ini2 == expected, ini2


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
        test_hst_validator_rejects(tmp)
        test_read_bars_sanitises(tmp)
        test_fxt_structure(tmp)
        test_converter_cli(tmp)
        test_config_generation(tmp)
        test_report_parser(tmp)
    print("all MT4 pipeline tests passed")


if __name__ == "__main__":
    main()
