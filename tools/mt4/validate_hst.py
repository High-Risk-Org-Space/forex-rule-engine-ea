#!/usr/bin/env python3
"""Validate MT4 .hst history files before the tester sees them.

Checks the v401 contract MT4's HistoryBase enforces: 148-byte header
(version, copyright, symbol, period, digits, timesign, last_sync,
unused), file size a whole number of 60-byte records, header
symbol/period matching the <SYMBOL><period>.hst filename, bar times
strictly increasing and aligned to the period, OHLC sanity
(low <= open/close <= high, all positive), volume >= 1, spread >= 0.

Prints one aggregate line per file (STAGE/MT4DIAG prefixed so the CI
job summary captures it) and exits nonzero on the first bad file.
"""
import argparse
import re
import struct
import sys
from pathlib import Path

HEADER = struct.Struct("<i64s12siiii52s")   # 148 bytes
RECORD = struct.Struct("<qddddqiq")          # 60 bytes, v401
NAME_RE = re.compile(r"^([A-Za-z0-9._]+?)(\d+)\.hst$")


class HstError(ValueError):
    pass


def parse_hst(path: Path):
    raw = path.read_bytes()
    if len(raw) < HEADER.size:
        raise HstError(f"{path.name}: {len(raw)} bytes < 148-byte header")
    version, copyright_, symbol_b, period, digits, timesign, \
        last_sync, unused = HEADER.unpack_from(raw, 0)
    symbol = symbol_b.split(b"\0", 1)[0].decode("ascii", "replace")
    body = len(raw) - HEADER.size
    if body % RECORD.size:
        raise HstError(
            f"{path.name}: body {body} bytes not a multiple of "
            f"{RECORD.size}-byte records")
    bars = [RECORD.unpack_from(raw, HEADER.size + i * RECORD.size)
            for i in range(body // RECORD.size)]
    header = {
        "version": version,
        "copyright": copyright_.split(b"\0", 1)[0].decode(
            "ascii", "replace"),
        "symbol": symbol,
        "period": period,
        "digits": digits,
        "timesign": timesign,
        "last_sync": last_sync,
        "unused_zero": unused == b"\0" * 52,
    }
    return header, bars


def validate_hst(path: Path):
    header, bars = parse_hst(path)
    name = path.name
    m = NAME_RE.match(name)
    if not m:
        raise HstError(f"{name}: filename is not <SYMBOL><period>.hst")
    file_symbol, file_period = m.group(1), int(m.group(2))
    if header["version"] != 401:
        raise HstError(f"{name}: version {header['version']} != 401")
    if header["symbol"] != file_symbol:
        raise HstError(
            f"{name}: header symbol {header['symbol']!r} != filename")
    if header["period"] != file_period:
        raise HstError(
            f"{name}: header period {header['period']} != filename")
    if not 0 <= header["digits"] <= 8:
        raise HstError(f"{name}: implausible digits {header['digits']}")
    if header["timesign"] <= 0 or header["last_sync"] <= 0:
        raise HstError(
            f"{name}: timesign/last_sync must be set "
            f"({header['timesign']}/{header['last_sync']})")
    if not bars:
        raise HstError(f"{name}: no bar records")
    span = header["period"] * 60
    prev = None
    for start, o, h, lo, c, vol, spread, _real in bars:
        if prev is not None and start <= prev:
            raise HstError(
                f"{name}: bar time {start} not after {prev}")
        if start % span:
            raise HstError(
                f"{name}: bar time {start} not aligned to "
                f"{header['period']}m period")
        if min(o, h, lo, c) <= 0 or lo > min(o, c) or h < max(o, c):
            raise HstError(
                f"{name}: invalid OHLC at {start}: "
                f"o={o} h={h} l={lo} c={c}")
        if vol < 1 or spread < 0:
            raise HstError(
                f"{name}: volume/spread {vol}/{spread} at {start}")
        prev = start
    return header, bars


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+", help=".hst files to validate")
    args = ap.parse_args()
    for name in args.files:
        path = Path(name)
        try:
            header, bars = validate_hst(path)
        except (HstError, OSError) as exc:
            print(f"MT4DIAG hst-invalid {exc}", file=sys.stderr)
            return 1
        print(f"STAGE hst-valid file={path.name} bars={len(bars)} "
              f"first={bars[0][0]} last={bars[-1][0]} "
              f"digits={header['digits']} "
              f"timesign={header['timesign']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
