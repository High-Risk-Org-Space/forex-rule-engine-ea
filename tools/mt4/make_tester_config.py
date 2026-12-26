#!/usr/bin/env python3
"""Generate MT4 startup config + EA parameter files for one backtest.

Writes into --out:
  mt4-test.ini     terminal startup config (pass as terminal.exe argument)
  Hourly_Rea.set   EA inputs for TestExpertParameters (tester/ folder)
  Hourly_Rea.ini   tester settings incl. deposit (tester/ folder)

MT4 timeframe constants are minutes: PERIOD_M15=15, PERIOD_H1=60
(not the MT5 values 15/16385). Direction enum: DIR_BUY=1, DIR_SELL=2.

Login/password/server come from the environment (MT4_DEMO_LOGIN,
MT4_DEMO_PASSWORD, MT4_DEMO_SERVER) and are written only into
mt4-test.ini; they are never printed.
"""
import argparse
import datetime as dt
import os
import sys
from pathlib import Path

PERIOD_MINUTES = {"M1": 1, "M5": 5, "M15": 15, "M30": 30,
                  "H1": 60, "H4": 240, "D1": 1440}


def ea_inputs(direction: str, period: str) -> dict:
    return {
        "Trade_Direction": 1 if direction == "buy" else 2,
        "Trade_Volumn": "0.01",
        "Order_Limit": 6,
        "BB_Deviation": "2.0",
        "Min_Step_Pips": 0,
        "Overall_Factor": 15,
        "Trade_Factor": PERIOD_MINUTES[period],
        "Empty_On_End_Of_Week": "false",
        "EOW_Factor": 5,
        "Close_Stale": "false",
        "Stale_Factor": 1440,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--symbol", default="GBPUSD")
    ap.add_argument("--direction", choices=["buy", "sell"], default="sell")
    ap.add_argument("--period", default="H1")
    ap.add_argument("--start", required=True, help="YYYY-MM-DD")
    ap.add_argument("--end", required=True, help="YYYY-MM-DD")
    ap.add_argument("--spread-points", type=int, default=0,
                    help="fixed tester spread in points; 0 = current")
    ap.add_argument("--deposit", type=int, default=10000)
    ap.add_argument("--leverage", type=int, default=100)
    ap.add_argument("--expert", default="Hourly_Rea")
    ap.add_argument("--out", default=".")
    args = ap.parse_args()

    start = dt.date.fromisoformat(args.start)
    end = dt.date.fromisoformat(args.end)
    if end <= start:
        print("ERROR: end must be after start", file=sys.stderr)
        return 1
    inputs = ea_inputs(args.direction, args.period)

    login = os.environ.get("MT4_DEMO_LOGIN", "")
    password = os.environ.get("MT4_DEMO_PASSWORD", "")
    server = os.environ.get("MT4_DEMO_SERVER", "")

    lines = ["; MT4 strategy tester startup config (generated)"]
    data_server = os.environ.get("MT4_DATA_SERVER", "")
    if login and server:
        lines += [f"Login={login}", f"Password={password}",
                  f"Server={server}"]
        if data_server:
            # Cheap .srv bypass experiment: official docs pair
            # AutoConfiguration=false with an explicit DataServer
            # host:port. Undocumented whether this lets the terminal
            # connect when config\<Server>.srv is missing; run #10
            # (no .srv, no DataServer) never attempted login.
            lines += ["AutoConfiguration=false",
                      f"DataServer={data_server}"]
    if not (login and server):
        # Offline: stop the terminal hunting for a data centre /
        # auto-configuring a server it does not have.
        lines += ["AutoConfiguration=false"]
    lines += [
        "EnableNews=false",
        "ExpertsEnable=true",
        "ExpertsDllImport=false",
        "ExpertsTrades=true",
        "ExpertsTradesConfirm=false",
        # No Symbol=/Period= chart-open keys: the official tester
        # example omits them, and run #7's window stayed on the
        # default profile chart (USDJPY,H4) anyway. Fewer variables.
        f"TestExpert={args.expert}",
        f"TestExpertParameters={args.expert}.set",
        f"TestSymbol={args.symbol}",
        f"TestPeriod={args.period}",
        "TestModel=0",
        f"TestSpread={args.spread_points}",
        "TestOptimization=false",
        "TestVisualEnable=false",
        "TestDateEnable=true",
        f"TestFromDate={start:%Y.%m.%d}",
        f"TestToDate={end:%Y.%m.%d}",
        "TestReport=mt4-report",
        "TestReplaceReport=true",
        "TestShutdownTerminal=true",
        "",
    ]

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    (out / "mt4-test.ini").write_text("\r\n".join(lines), encoding="ascii")
    set_lines = [f"{k}={v}" for k, v in inputs.items()]
    (out / f"{args.expert}.set").write_text(
        "\r\n".join(set_lines) + "\r\n", encoding="ascii")
    ini_lines = [
        "<common>",
        f"deposit={args.deposit}",
        "currency=USD",
        f"leverage={args.leverage}",
        "positions=2",
        "<inputs>",
        *set_lines,
        "",
    ]
    (out / f"{args.expert}.ini").write_text(
        "\r\n".join(ini_lines), encoding="ascii")
    print(f"STAGE config written: {args.symbol} {args.direction} {args.period} "
          f"{start}..{end} spread={args.spread_points} "
          f"demo_account={'set' if login and server else 'absent'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
