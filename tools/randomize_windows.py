#!/usr/bin/env python3
"""Randomised-baseline transform for bias windows in a conditions file.

Reads BULLISH_WINDOWS / BEARISH_WINDOWS lines, keeps each window's
duration and direction, and re-places them at seeded-random,
non-overlapping positions inside [start, end). This is the
trust-nobody baseline: same number/length/direction of calls, random
dates. If the real historical calls do not beat many random seeds,
the calls carry no demonstrated edge.

Values are never printed. Usage:
  randomize_windows.py <conditions.txt> <start YYYY-MM-DD> <end YYYY-MM-DD> <seed>
"""
import random
import sys
from datetime import date, timedelta
from pathlib import Path


def parse_ranges(value: str):
    out = []
    for seg in [x.strip() for x in value.split(",") if x.strip()]:
        if ".." in seg:
            a, b = seg.split("..")
        else:
            a = b = seg
        start = date.fromisoformat(a)
        end = date.fromisoformat(b)
        out.append((end - start).days + 1)  # inclusive duration
    return out


def main() -> int:
    path = Path(sys.argv[1])
    period_start = date.fromisoformat(sys.argv[2])
    period_end = date.fromisoformat(sys.argv[3])  # exclusive
    seed = int(sys.argv[4])
    rng = random.Random(seed)

    lines = path.read_text().splitlines()
    windows = []  # (key, duration_days)
    for line in lines:
        for key in ("BULLISH_WINDOWS", "BEARISH_WINDOWS"):
            if line.startswith(key + "="):
                for dur in parse_ranges(line.split("=", 1)[1]):
                    windows.append((key, dur))
    if not windows:
        print("No windows to randomise.")
        return 0

    total_days = (period_end - period_start).days
    placed = []  # (start_offset, end_offset_exclusive)
    result = {"BULLISH_WINDOWS": [], "BEARISH_WINDOWS": []}
    # Largest first: easier to fit without overlap.
    for key, dur in sorted(windows, key=lambda w: -w[1]):
        if dur > total_days:
            print("ERROR: window longer than test period", file=sys.stderr)
            return 1
        for _ in range(10000):
            offset = rng.randrange(0, total_days - dur + 1)
            if all(offset >= e or offset + dur <= s for s, e in placed):
                break
        else:
            print("ERROR: could not place windows without overlap",
                  file=sys.stderr)
            return 1
        placed.append((offset, offset + dur))
        start = period_start + timedelta(days=offset)
        end = start + timedelta(days=dur - 1)
        result[key].append(f"{start.isoformat()}..{end.isoformat()}")

    out_lines = []
    for line in lines:
        key = line.split("=", 1)[0]
        if key in result:
            if result[key]:
                out_lines.append(f"{key}={','.join(sorted(result[key]))}")
            # drop key entirely if it had no windows left
        else:
            out_lines.append(line)
    path.write_text("\n".join(out_lines) + "\n")
    print(f"Windows randomised (seed {seed}, values not shown).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
