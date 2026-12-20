#!/usr/bin/env python3
"""Write the EA conditions file from environment variables.

Secret mode (USE_SECRET_CONDITIONS=true): values come from
EA_TREND_LONG / EA_TREND_SHORT / EA_ENTRY_LONG / EA_ENTRY_SHORT
(GitHub Actions secrets). Each condition segment is registered with
::add-mask:: so accidental log output is redacted segment-by-segment,
not just as one exact-match string. Values are never printed.

Dummy mode: writes the public textbook example conditions.

Output format (read by SleeveEA via InpConditionsFile):
  TREND_LONG=<condition string>
  TREND_SHORT=...
  ENTRY_LONG=...
  ENTRY_SHORT=...
  BULLISH_WINDOWS=YYYY-MM-DD..YYYY-MM-DD,...   (optional)
  BEARISH_WINDOWS=YYYY-MM-DD..YYYY-MM-DD,...   (optional)

Windows come from EA_BULLISH_WINDOWS / EA_BEARISH_WINDOWS secrets when
set (either mode). Each range is masked individually. When windows are
present they are the authoritative trend regime in SleeveEA and the
trend condition secrets become optional in secret mode.
"""
import os
import re
import sys
from pathlib import Path

DUMMY = {
    "TREND_LONG": "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0;H4:MACD(12,26,9).MAIN@1>0",
    "TREND_SHORT": "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1<0;H4:MACD(12,26,9).MAIN@1<0",
    "ENTRY_LONG": "M5:EMA(20).CLOSE_MINUS_EMA_PIPS@1>0;M5:RSI(14).VALUE@1>52;M5:RSI(14).VALUE@1<72;M5:BOLL(20,2).PCTB@1>55;M5:BOLL(20,2).PCTB@1<90",
    "ENTRY_SHORT": "M5:EMA(20).CLOSE_MINUS_EMA_PIPS@1<0;M5:RSI(14).VALUE@1<48;M5:RSI(14).VALUE@1>28;M5:BOLL(20,2).PCTB@1<45;M5:BOLL(20,2).PCTB@1>10",
}

CONDITION_RE = re.compile(
    r"^(M1|M5|M15|M30|H1|H4|D1):(MACD|BOLL|RSI|EMA|ATR)\([\d.,]+\)\.[A-Z_]+(@\d+)?(<=|>=|<|>)-?\d+(\.\d+)?$"
)


WINDOW_RE = re.compile(
    r"^\d{4}-\d{2}-\d{2}(\.\.\d{4}-\d{2}-\d{2})?$"
)


def validate_windows(name: str, value: str) -> None:
    for seg in [x.strip() for x in value.split(",") if x.strip()]:
        if not WINDOW_RE.match(seg):
            raise SystemExit(f"ERROR: {name} contains a malformed date range")
        if ".." in seg:
            start, end = seg.split("..")
            if end < start:
                raise SystemExit(f"ERROR: {name} range ends before it starts")


def validate(name: str, value: str) -> None:
    segments = [s.strip() for s in value.split(";") if s.strip()]
    if not segments:
        raise SystemExit(f"ERROR: {name} is empty")
    for seg in segments:
        if not CONDITION_RE.match(seg.replace(" ", "")):
            # Do not echo the segment: it may be secret.
            raise SystemExit(f"ERROR: {name} contains a malformed condition segment")


def main() -> int:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else "conditions.txt")
    use_secret = os.environ.get("USE_SECRET_CONDITIONS", "false").lower() == "true"
    values = {}
    windows = {}
    for wkey in ("BULLISH_WINDOWS", "BEARISH_WINDOWS"):
        wval = os.environ.get(f"EA_{wkey}", "").strip()
        if wval:
            print(f"::add-mask::{wval}")
            for seg in wval.split(","):
                seg = seg.strip()
                if seg:
                    print(f"::add-mask::{seg}")
            validate_windows(wkey, wval)
            windows[wkey] = wval
    for key, dummy in DUMMY.items():
        if use_secret:
            value = os.environ.get(f"EA_{key}", "").strip()
            if not value:
                if windows and key in ("TREND_LONG", "TREND_SHORT"):
                    continue  # windows are the trend determination
                if key in ("ENTRY_LONG", "ENTRY_SHORT"):
                    # Strategy handles everything once trend is
                    # determined: built-in entry timing applies unless
                    # overridden by secret.
                    values[key] = dummy
                    print(f"EA_{key} not set: using built-in entry timing")
                    continue
                print(f"ERROR: secret EA_{key} is not set "
                      f"(set trend secrets or bullish/bearish windows)",
                      file=sys.stderr)
                return 1
            # Mask whole value and each segment before anything else runs.
            print(f"::add-mask::{value}")
            for seg in value.split(";"):
                seg = seg.strip()
                if seg:
                    print(f"::add-mask::{seg}")
            values[key] = value
        else:
            values[key] = dummy
        if key in values:
            validate(key, values[key])

    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("w", newline="\n") as f:
        for key in DUMMY:
            if key in values:
                f.write(f"{key}={values[key]}\n")
        for wkey, wval in windows.items():
            f.write(f"{wkey}={wval}\n")
    mode = "secret" if use_secret else "dummy"
    print(f"Conditions file written ({mode} mode, values not shown).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
