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
"""
import os
import re
import sys
from pathlib import Path

DUMMY = {
    "TREND_LONG": "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0;H4:MACD(12,26,9).MAIN@1>0",
    "TREND_SHORT": "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1<0;H4:MACD(12,26,9).MAIN@1<0",
    "ENTRY_LONG": "M15:RSI(14).VALUE@1<35;M15:BOLL(20,2).PCTB@1<15",
    "ENTRY_SHORT": "M15:RSI(14).VALUE@1>65;M15:BOLL(20,2).PCTB@1>85",
}

CONDITION_RE = re.compile(
    r"^(M1|M5|M15|M30|H1|H4|D1):(MACD|BOLL|RSI|EMA|ATR)\([\d.,]+\)\.[A-Z_]+(@\d+)?(<=|>=|<|>)-?\d+(\.\d+)?$"
)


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
    for key, dummy in DUMMY.items():
        if use_secret:
            value = os.environ.get(f"EA_{key}", "").strip()
            if not value:
                print(f"ERROR: secret EA_{key} is not set", file=sys.stderr)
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
        validate(key, values[key])

    out.parent.mkdir(parents=True, exist_ok=True)
    with out.open("w", newline="\n") as f:
        for key in DUMMY:
            f.write(f"{key}={values[key]}\n")
    mode = "secret" if use_secret else "dummy"
    print(f"Conditions file written ({mode} mode, values not shown).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
